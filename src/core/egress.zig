//! Central chokepoint for every outbound network call zcode makes.
//!
//! Today, providers, the MCP client, and the web-fetch tool each do
//! their own URL parse + SSRF check before calling `curl` or
//! `std.http.Client`. A central chokepoint has two benefits:
//!   1. One code path to audit and keep consistent.
//!   2. Enforcement of a managed-config egress allowlist so fleet
//!      admins can restrict zcode to specific provider endpoints
//!      (air-gapped / regulated environments).
//!
//! This module implements the policy decision only; the transport
//! (curl or std.http) stays with each caller. Call-site migration is
//! incremental: sites that want the new check call `checkUrl` before
//! initiating the connection.
//!
//! One decision is not purely advisory. When plaintext http:// is
//! permitted because a host NAME resolves onto the user's own network,
//! `checkUrlVerdict` also returns the address that was classified, and a
//! transport that honours the grant must connect to that address and no
//! other (`Verdict.pin`, curl `--resolve`). Call `checkUrl` when the
//! transport connects to the URL as given; call `checkUrlVerdict` when
//! it can be pinned. `core/private_net.zig` has the reasoning.

const std = @import("std");
const ssrf_guard = @import("ssrf_guard.zig");
const private_net = @import("private_net.zig");

pub const Decision = enum {
    allow,
    deny_scheme,
    deny_ssrf,
    deny_allowlist,
    deny_denylist,
};

/// Enough for `<host>:<port>:<address>`: a DNS name, a port, and an
/// uncompressed IPv6 literal in brackets, plus the two separators.
const max_pin_len = private_net.max_host_len + 1 + 5 + 1 + private_net.max_address_text + 2;

/// A decision, plus the address the caller must connect to when the
/// decision depended on which address a NAME resolves to.
///
/// The second half exists because a host can legitimately answer with
/// both a LAN address and a globally routable one -- an ordinary home or
/// office IPv6 network does exactly that. Allowing plaintext on the
/// strength of the LAN record while the transport connects to whichever
/// address it prefers would authorise a connection nobody classified, so
/// when `pin` is set the transport must use it and nothing else. For an
/// IP literal, and for every https:// URL, there is nothing to pin and
/// `pin` is null.
pub const Verdict = struct {
    decision: Decision,
    pin_buf: [max_pin_len]u8 = @splat(0),
    pin_len: usize = 0,
    /// Set when the grant was "plaintext, because this address is on the
    /// operator's own LAN". A transport that follows redirects must stop
    /// following them for such a request: see `refuseRedirects`.
    refuse_redirects: bool = false,

    /// `<host>:<port>:<address>`, the argument shape curl's `--resolve`
    /// takes, or null when the connection needs no redirection.
    pub fn pin(self: *const Verdict) ?[]const u8 {
        if (self.pin_len == 0) return null;
        return self.pin_buf[0..self.pin_len];
    }

    /// True when the transport must not follow a redirect for this
    /// request.
    ///
    /// A 3xx is the one way out of everything decided here: the address
    /// was classified, the connection was pinned to it, and then the
    /// server answers "go to http://elsewhere.example" and curl obeys,
    /// resolving a host nobody checked and sending the next request --
    /// Authorization header and all -- in clear to a public address. The
    /// chat-completions endpoints this grant exists for do not redirect,
    /// so refusing is free.
    ///
    /// Scoped to the private-LAN grant on purpose. Plaintext loopback
    /// predates it and is used by local MCP servers, which do emit
    /// same-host redirects (`/mcp` to `/mcp/`); those keep working
    /// exactly as before, and a redirect off 127.0.0.1 is a far smaller
    /// problem than one off a LAN address, because reaching loopback at
    /// all already means running on this machine.
    pub fn refuseRedirects(self: *const Verdict) bool {
        return self.refuse_redirects;
    }
};

pub const Policy = struct {
    /// Optional exact-host allowlist. If non-empty, only hosts that
    /// match one of the entries are allowed. Set via managed config
    /// (E18) for fleet-locked egress. An entry can be a bare host
    /// ("api.anthropic.com"), or a wildcard-suffix marker
    /// ("*.anthropic.com" - matches api.anthropic.com and
    /// console.anthropic.com but not anthropic.com itself).
    allowlist: []const []const u8 = &.{},
    /// Comma-separated managed-config allowlist using the same entry
    /// syntax as `allowlist`. This avoids per-call allocations when
    /// fleet policy is carried as a config string.
    allowlist_csv: []const u8 = "",
    /// Optional explicit deny list. Hosts matching any entry are
    /// denied REGARDLESS of the allowlist (deny wins, consistent with
    /// the permission-rule deny-always-wins precedence). Entry syntax
    /// is identical to `allowlist` (bare host or "*.example.com"
    /// wildcard-suffix). Mirrors the reference sandbox config's
    /// network.deniedDomains.
    denylist: []const []const u8 = &.{},
    /// Comma-separated managed-config deny list using the same entry
    /// syntax as `denylist`. Evaluated before the allowlist so a
    /// denied host can never be re-allowed by a broad allowlist.
    denylist_csv: []const u8 = "",
    /// When true, the SSRF block-list is applied (RFC1918, link-local,
    /// loopback, etc.). Defaults to true; disable only for explicit
    /// test harnesses.
    ssrf_blocklist_enabled: bool = true,
    /// Allow plaintext HTTP/WS to private LAN hosts (RFC1918 / IPv6 ULA).
    /// This is intentionally opt-in so cloud provider base URLs still
    /// require HTTPS. Use only for explicitly configured local-provider
    /// endpoints such as Ollama on another machine in the user's LAN.
    allow_private_network_plaintext: bool = false,
};

var runtime_allowlist_csv: []const u8 = "";
var runtime_denylist_csv: []const u8 = "";
var runtime_allow_private_network_plaintext: bool = false;

/// Configure process-wide managed egress policy. The slices must live at
/// least as long as zcode runs; main passes fields owned by the loaded config.
pub fn configureRuntimePolicy(
    allowlist_csv: []const u8,
    denylist_csv: []const u8,
    allow_private_network_plaintext: bool,
) void {
    runtime_allowlist_csv = allowlist_csv;
    runtime_denylist_csv = denylist_csv;
    runtime_allow_private_network_plaintext = allow_private_network_plaintext;
}

pub fn resetRuntimePolicyForTesting() void {
    runtime_allowlist_csv = "";
    runtime_denylist_csv = "";
    runtime_allow_private_network_plaintext = false;
}

/// The allow/deny half of `checkUrlVerdict`, for the many call sites
/// whose transport connects to the URL as given.
pub fn checkUrl(allocator: std.mem.Allocator, url: []const u8, policy: Policy) Decision {
    return checkUrlVerdict(allocator, url, policy).decision;
}

pub fn checkUrlVerdict(allocator: std.mem.Allocator, url: []const u8, policy: Policy) Verdict {
    const allow_private_network_plaintext =
        policy.allow_private_network_plaintext or runtime_allow_private_network_plaintext;

    const scheme = checkPlaintextScheme(url, allow_private_network_plaintext);
    if (!scheme.ok) return .{ .decision = .deny_scheme };

    const decision = decideAfterScheme(allocator, url, policy, allow_private_network_plaintext);
    if (decision != .allow) return .{ .decision = decision };

    var verdict = Verdict{ .decision = .allow };
    if (scheme.target) |target| {
        verdict.refuse_redirects = target.class == .private;
        if (target.pinnedAddress()) |address| {
            if (formatPin(&verdict.pin_buf, url, address)) |pin_len| verdict.pin_len = pin_len;
        }
    }
    return verdict;
}

fn decideAfterScheme(
    allocator: std.mem.Allocator,
    url: []const u8,
    policy: Policy,
    allow_private_network_plaintext: bool,
) Decision {
    if (policy.ssrf_blocklist_enabled and ssrf_guard.urlIsBlockedWithOptions(allocator, url, .{
        .allow_private_networks = allow_private_network_plaintext,
    })) {
        return .deny_ssrf;
    }

    const have_denylist = policy.denylist.len > 0 or policy.denylist_csv.len > 0 or runtime_denylist_csv.len > 0;
    const have_allowlist = policy.allowlist.len > 0 or policy.allowlist_csv.len > 0 or runtime_allowlist_csv.len > 0;

    if (have_denylist or have_allowlist) {
        const host = ssrf_guard.extractHost(url) orelse {
            // No parseable host. A configured allowlist defaults to
            // deny (existing behavior); a denylist alone cannot match,
            // so fall through to allow when no allowlist is set.
            if (have_allowlist) return .deny_allowlist;
            return .allow;
        };

        // Deny list wins: evaluate it BEFORE the allowlist so a denied
        // host can never be re-allowed by a broad allowlist entry.
        if (policy.denylist.len > 0 and hostMatchesList(host, policy.denylist)) return .deny_denylist;
        if (policy.denylist_csv.len > 0 and hostMatchesCsv(host, policy.denylist_csv)) return .deny_denylist;
        if (runtime_denylist_csv.len > 0 and hostMatchesCsv(host, runtime_denylist_csv)) return .deny_denylist;

        if (policy.allowlist.len > 0 and !hostMatchesList(host, policy.allowlist)) return .deny_allowlist;
        if (policy.allowlist_csv.len > 0 and !hostMatchesCsv(host, policy.allowlist_csv)) return .deny_allowlist;
        if (runtime_allowlist_csv.len > 0 and !hostMatchesCsv(host, runtime_allowlist_csv)) return .deny_allowlist;
    }

    return .allow;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn isHttpOrWs(url: []const u8) bool {
    return startsWithIgnoreCase(url, "http://") or startsWithIgnoreCase(url, "ws://");
}

const SchemeCheck = struct {
    ok: bool,
    /// Set only for a permitted plaintext URL whose host is a NAME: it
    /// carries the address the connection has to use. See `Verdict.pin`.
    target: ?private_net.Target = null,
};

/// The scheme gate. TLS-protected schemes (https / wss) pass on the
/// scheme alone; the SSRF guard downstream still rejects metadata and
/// (absent the opt-in) private destinations.
///
/// Plaintext http:// / ws:// passes only when the host is where it
/// claims to be, judged on the resolved address rather than its
/// spelling — see `core/private_net.zig` for why that distinction is the
/// whole check. Loopback always passes: Ollama, local dev servers, the
/// zcode daemon and stdio-bridged-to-WS MCP servers live there and the
/// bytes never reach a wire. A private LAN address passes only with the
/// opt-in, because sending an Authorization header and a prompt body in
/// clear over someone's office network has to be a deliberate choice.
fn checkPlaintextScheme(url: []const u8, allow_private_network_plaintext: bool) SchemeCheck {
    if (startsWithIgnoreCase(url, "https://")) return .{ .ok = true };
    if (startsWithIgnoreCase(url, "wss://")) return .{ .ok = true };
    if (!isHttpOrWs(url)) return .{ .ok = false };

    const host = ssrf_guard.extractHost(url) orelse return .{ .ok = false };
    const target = private_net.resolveTarget(host);
    return switch (target.class) {
        .loopback => .{ .ok = true, .target = target },
        .private => if (allow_private_network_plaintext)
            .{ .ok = true, .target = target }
        else
            .{ .ok = false },
        .public, .blocked, .unresolved => .{ .ok = false },
    };
}

/// Render `<host>:<port>:<address>` for curl's `--resolve`. Returns null
/// when the URL has no host to key the entry on, which leaves the
/// connection unpinned rather than pinned to the wrong thing.
fn formatPin(buf: []u8, url: []const u8, address: []const u8) ?usize {
    const host = ssrf_guard.extractHost(url) orelse return null;
    const port = portForUrl(url) orelse return null;
    // curl wants an IPv6 target in brackets; the host key never is,
    // because a bracketed literal would not have needed resolving.
    const bracketed = std.mem.indexOfScalar(u8, address, ':') != null;
    const written = if (bracketed)
        std.fmt.bufPrint(buf, "{s}:{d}:[{s}]", .{ host, port, address }) catch return null
    else
        std.fmt.bufPrint(buf, "{s}:{d}:{s}", .{ host, port, address }) catch return null;
    return written.len;
}

/// The port the transport will connect to: the explicit one in the
/// authority, else the scheme's default.
fn portForUrl(url: []const u8) ?u16 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const after = url[scheme_end + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
    var authority = after[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];

    // Skip over a bracketed IPv6 literal before looking for the port, so
    // the colons inside it are not mistaken for one.
    const search_from = if (authority.len > 0 and authority[0] == '[')
        (std.mem.indexOfScalar(u8, authority, ']') orelse return null) + 1
    else
        0;
    if (search_from < authority.len) {
        if (std.mem.indexOfScalarPos(u8, authority, search_from, ':')) |colon| {
            const digits = authority[colon + 1 ..];
            if (digits.len == 0) return defaultPort(url);
            return std.fmt.parseInt(u16, digits, 10) catch null;
        }
    }
    return defaultPort(url);
}

fn defaultPort(url: []const u8) ?u16 {
    if (startsWithIgnoreCase(url, "https://") or startsWithIgnoreCase(url, "wss://")) return 443;
    if (startsWithIgnoreCase(url, "http://") or startsWithIgnoreCase(url, "ws://")) return 80;
    return null;
}

// Returns true when `host` matches any entry in `list`. Used for both
// the allow list (match => allowed) and the deny list (match => denied),
// since both share the bare-host / wildcard-suffix entry syntax.
fn hostMatchesList(host: []const u8, list: []const []const u8) bool {
    const bare = bareHost(host);
    for (list) |entry| {
        if (hostMatchesEntry(bare, std.mem.trim(u8, entry, " \t\r\n"))) return true;
    }
    return false;
}

fn hostMatchesCsv(host: []const u8, list_csv: []const u8) bool {
    const bare = bareHost(host);
    var it = std.mem.splitScalar(u8, list_csv, ',');
    while (it.next()) |raw_entry| {
        const entry = std.mem.trim(u8, raw_entry, " \t\r\n");
        if (entry.len == 0) continue;
        if (hostMatchesEntry(bare, entry)) return true;
    }
    return false;
}

fn bareHost(host: []const u8) []const u8 {
    // Strip optional port suffix from host.
    const colon = std.mem.lastIndexOfScalar(u8, host, ':');
    const bracket = std.mem.lastIndexOfScalar(u8, host, ']');
    const bare_end = if (colon) |c| blk: {
        if (bracket) |b| {
            // Ambiguous: IPv6 bracketed form with port. Trim nothing
            // (host still embeds the bracketed IPv6 representation).
            if (c < b) break :blk host.len;
            break :blk c;
        }
        break :blk c;
    } else host.len;
    return host[0..bare_end];
}

fn hostMatchesEntry(bare: []const u8, entry: []const u8) bool {
    if (entry.len == 0) return false;
    if (std.mem.startsWith(u8, entry, "*.")) {
        const suffix = entry[1..]; // includes leading '.'
        return std.mem.endsWith(u8, bare, suffix) and bare.len > suffix.len;
    }
    return std.mem.eql(u8, bare, entry);
}

// --- Tests ------------------------------------------------------------

const testing = std.testing;

test "https scheme allowed" {
    const d = checkUrl(testing.allocator, "https://api.example.com/x", .{});
    try testing.expectEqual(Decision.allow, d);
}

test "http non-loopback denied" {
    const d = checkUrl(testing.allocator, "http://example.com/x", .{});
    try testing.expectEqual(Decision.deny_scheme, d);
}

test "loopback http allowed" {
    const d = checkUrl(testing.allocator, "http://127.0.0.1:8080/x", .{});
    try testing.expectEqual(Decision.allow, d);
}

test "loopback-looking hostnames are not treated as loopback" {
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://127.0.0.1.evil.test/x", .{}));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://localhost.evil.test/x", .{}));
}

// --- Plaintext to a private LAN: the forms that must and must not pass.
//
// These are the assertions that matter for an on-prem OpenAI-compatible
// endpoint. Every one of them is about an ADDRESS, never about the
// spelling of a host, which is why a userinfo trick and a
// `localhost.`-prefixed public name are in the same list as a plain
// RFC1918 literal.

test "plaintext to a private LAN host needs the opt-in and then passes" {
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://192.168.1.50:8080/v1", .{}));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://192.168.1.50:8080/v1", .{ .allow_private_network_plaintext = true }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://10.1.2.3:8080/v1", .{ .allow_private_network_plaintext = true }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://172.20.0.9:8080/v1", .{ .allow_private_network_plaintext = true }));
    // IPv6 unique-local and link-local are LAN too.
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://[fd12:3456::1]:8080/v1", .{ .allow_private_network_plaintext = true }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://[fe80::1]:8080/v1", .{ .allow_private_network_plaintext = true }));
}

test "the opt-in never reaches a public address" {
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://8.8.8.8/v1", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://[2606:4700::1111]/v1", opt_in));
    // 192.169/16 and 172.32/12 sit just outside RFC1918 and are public.
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://192.169.1.50:8080/v1", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://172.32.0.1:8080/v1", opt_in));
    // A name reserved by RFC 2606 for documentation: it resolves
    // publicly on a networked machine and not at all on an isolated one,
    // and plaintext is refused either way.
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://example.com/v1", opt_in));
}

test "the opt-in never reaches the cloud metadata services" {
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://169.254.169.254/latest/meta-data/", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://169.254.170.2/v2/credentials/role", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://100.100.100.200/latest/meta-data/", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://0.0.0.0:8080/v1", opt_in));
    // AWS's IPv6 metadata address, which sits inside the unique-local
    // range the opt-in otherwise permits.
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://[fd00:ec2::254]/latest/meta-data/", opt_in));
}

test "a private-looking host string cannot smuggle a different authority past the opt-in" {
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    // userinfo: the authority is example.com, not the RFC1918 literal.
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://192.168.1.50@example.com/v1", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://user:192.168.1.50@example.com/v1", opt_in));
    // A name that merely starts or ends with a private-looking label.
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://192.168.1.50.example.com/v1", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://localhost.example.com/v1", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://127.0.0.1.example.com/v1", opt_in));
    // A name that does not resolve at all is not a private name.
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://vllm.no-such-tld.invalid:8080/v1", opt_in));
}

test "a root-anchored private literal is accepted, matching what libc resolves" {
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://192.168.1.50.:8080/v1", opt_in));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://127.0.0.1.:8080/v1", .{}));
}

test "an IPv4-mapped IPv6 literal is classified by the address it maps to" {
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://[::ffff:192.168.1.50]:8080/v1", opt_in));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://[::ffff:127.0.0.1]:8080/v1", .{}));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://[::ffff:8.8.8.8]:8080/v1", opt_in));
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://[::ffff:169.254.169.254]/x", opt_in));
}

test "an IP literal URL is allowed without a pin" {
    const verdict = checkUrlVerdict(testing.allocator, "http://192.168.1.50:8080/v1", .{ .allow_private_network_plaintext = true });
    try testing.expectEqual(Decision.allow, verdict.decision);
    try testing.expect(verdict.pin() == null);
    // https never needs one either.
    const tls = checkUrlVerdict(testing.allocator, "https://api.example.com/v1", .{});
    try testing.expectEqual(Decision.allow, tls.decision);
    try testing.expect(tls.pin() == null);
}

test "a resolved name is allowed with a pin naming the address that was checked" {
    const verdict = checkUrlVerdict(testing.allocator, "http://localhost:8080/v1", .{});
    try testing.expectEqual(Decision.allow, verdict.decision);
    // A machine whose resolver cannot answer for localhost falls back to
    // the RFC 6761 meaning and has nothing to pin; where it can answer,
    // the pin names the host, the port and a loopback address.
    if (verdict.pin()) |pin| {
        try testing.expect(std.mem.startsWith(u8, pin, "localhost:8080:"));
        const address = pin["localhost:8080:".len..];
        try testing.expectEqual(private_net.Class.loopback, private_net.classifyHost(std.mem.trim(u8, address, "[]")));
    }
}

test "portForUrl reads the authority's port and otherwise the scheme default" {
    try testing.expectEqual(@as(u16, 8080), portForUrl("http://vllm.local:8080/v1").?);
    try testing.expectEqual(@as(u16, 80), portForUrl("http://vllm.local/v1").?);
    try testing.expectEqual(@as(u16, 443), portForUrl("https://api.example.com/v1").?);
    try testing.expectEqual(@as(u16, 80), portForUrl("ws://localhost/socket").?);
    try testing.expectEqual(@as(u16, 443), portForUrl("wss://example.com/socket").?);
    // userinfo is not the host, and its colon is not a port separator.
    try testing.expectEqual(@as(u16, 9000), portForUrl("http://user:pass@vllm.local:9000/v1").?);
    try testing.expectEqual(@as(u16, 80), portForUrl("http://user:pass@vllm.local/v1").?);
    // A bracketed IPv6 literal's internal colons are not a port.
    try testing.expectEqual(@as(u16, 8080), portForUrl("http://[fd12::1]:8080/v1").?);
    try testing.expectEqual(@as(u16, 80), portForUrl("http://[fd12::1]/v1").?);
    // A trailing colon with no digits means "the default".
    try testing.expectEqual(@as(u16, 80), portForUrl("http://vllm.local:/v1").?);
    // Not a port at all.
    try testing.expect(portForUrl("http://vllm.local:99999/v1") == null);
    try testing.expect(portForUrl("http://vllm.local:abc/v1") == null);
}

test "a private-LAN plaintext grant refuses redirects; loopback and TLS do not" {
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    // The grant is for one classified address. A 3xx is the way out of
    // it, so it is refused.
    try testing.expect(checkUrlVerdict(testing.allocator, "http://192.168.1.50:8080/v1", opt_in).refuseRedirects());
    try testing.expect(checkUrlVerdict(testing.allocator, "http://[fd12:3456::1]:8080/v1", opt_in).refuseRedirects());

    // Plaintext loopback predates the grant and local MCP servers emit
    // same-host redirects, so it is left exactly as it was.
    try testing.expect(!checkUrlVerdict(testing.allocator, "http://127.0.0.1:8080/v1", .{}).refuseRedirects());
    try testing.expect(!checkUrlVerdict(testing.allocator, "http://localhost:3000/mcp", .{}).refuseRedirects());

    // HTTPS carries no plaintext grant to protect.
    try testing.expect(!checkUrlVerdict(testing.allocator, "https://api.openai.com/v1", .{}).refuseRedirects());
    try testing.expect(!checkUrlVerdict(testing.allocator, "https://192.168.1.50:8080/v1", opt_in).refuseRedirects());
}

test "formatPin brackets an IPv6 target and leaves IPv4 bare" {
    var buf: [512]u8 = undefined;
    const v4 = formatPin(&buf, "http://vllm.local:8080/v1", "192.168.1.50").?;
    try testing.expectEqualStrings("vllm.local:8080:192.168.1.50", buf[0..v4]);
    const v6 = formatPin(&buf, "http://vllm.local/v1", "fd12:0:0:0:0:0:0:1").?;
    try testing.expectEqualStrings("vllm.local:80:[fd12:0:0:0:0:0:0:1]", buf[0..v6]);
}

test "private lan http denied by default" {
    const d = checkUrl(testing.allocator, "http://192.168.1.124:11434/api/chat", .{});
    try testing.expectEqual(Decision.deny_scheme, d);
}

test "private lan http allowed when explicitly enabled" {
    const d = checkUrl(testing.allocator, "http://192.168.1.124:11434/api/chat", .{ .allow_private_network_plaintext = true });
    try testing.expectEqual(Decision.allow, d);
}

test "metadata http stays denied when private lan is enabled" {
    const d = checkUrl(testing.allocator, "http://169.254.169.254/latest/meta-data/", .{ .allow_private_network_plaintext = true });
    try testing.expectEqual(Decision.deny_scheme, d);
}

test "allowlist exact match" {
    const list = [_][]const u8{"api.anthropic.com"};
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://api.anthropic.com/v1", .{ .allowlist = &list }));
    try testing.expectEqual(Decision.deny_allowlist, checkUrl(testing.allocator, "https://api.openai.com/v1", .{ .allowlist = &list }));
}

test "allowlist wildcard suffix" {
    const list = [_][]const u8{"*.anthropic.com"};
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://api.anthropic.com/v1", .{ .allowlist = &list }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://console.anthropic.com/v1", .{ .allowlist = &list }));
    // The suffix form should NOT match the bare parent domain.
    try testing.expectEqual(Decision.deny_allowlist, checkUrl(testing.allocator, "https://anthropic.com/v1", .{ .allowlist = &list }));
}

test "allowlist csv trims entries and matches wildcard suffix" {
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://api.anthropic.com/v1", .{ .allowlist_csv = " api.openai.com, *.anthropic.com " }));
    try testing.expectEqual(Decision.deny_allowlist, checkUrl(testing.allocator, "https://api.groq.com/v1", .{ .allowlist_csv = "api.openai.com,*.anthropic.com" }));
}

test "runtime allowlist is enforced by default policy" {
    configureRuntimePolicy("api.openai.com", "", false);
    defer resetRuntimePolicyForTesting();

    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://api.openai.com/v1", .{}));
    try testing.expectEqual(Decision.deny_allowlist, checkUrl(testing.allocator, "https://api.anthropic.com/v1", .{}));
}

test "runtime private lan plaintext opt-in" {
    configureRuntimePolicy("", "", true);
    defer resetRuntimePolicyForTesting();

    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://192.168.1.124:11434/api/chat", .{}));
}

test "denylist denies even with empty allowlist" {
    const deny = [_][]const u8{"evil.com"};
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "https://evil.com/x", .{ .denylist = &deny }));
    // A host not on the deny list, with no allowlist set, is allowed.
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://good.com/x", .{ .denylist = &deny }));
}

test "denylist wins over a permissive allowlist" {
    const deny = [_][]const u8{"evil.com"};
    // The allowlist explicitly lists evil.com, but the deny list is
    // evaluated first, so evil.com is denied while good.com is allowed.
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "https://evil.com/x", .{ .allowlist_csv = "evil.com,good.com", .denylist = &deny }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://good.com/x", .{ .allowlist_csv = "evil.com,good.com", .denylist = &deny }));
}

test "denylist wildcard suffix" {
    const deny = [_][]const u8{"*.evil.com"};
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "https://a.evil.com/x", .{ .denylist = &deny }));
    // The suffix form should NOT match the bare parent domain.
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://evil.com/x", .{ .denylist = &deny }));
}

test "denylist csv trims entries and matches wildcard suffix" {
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "https://api.evil.com/x", .{ .denylist_csv = " good.com, *.evil.com " }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://api.fine.com/x", .{ .denylist_csv = "good.com,*.evil.com" }));
}

test "runtime denylist is enforced by default policy and wins over allowlist" {
    configureRuntimePolicy("*.anthropic.com,evil.com", "evil.com", false);
    defer resetRuntimePolicyForTesting();

    // Allowed via the runtime allowlist suffix.
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://api.anthropic.com/v1", .{}));
    // On the allowlist AND the denylist -> deny wins.
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "https://evil.com/v1", .{}));
}
