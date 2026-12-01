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
//!
//! That is not a style preference, it is what the two entry points MEAN,
//! and the gate enforces it. Resolving a name and allowing plaintext on
//! the strength of the answer is only sound if the connection then goes
//! to that same answer: a caller who hands the URL to curl or
//! `std.http.Client` unchanged makes a SECOND, independent lookup at
//! connect time, which an attacker who controls the name can point
//! wherever they like (classic DNS rebinding -- the first answer passes
//! the check, the second one is where the Authorization header and the
//! prompt body actually go). So `checkUrl`, the decision-only form, does
//! not resolve names at all: a plaintext host must be an IP literal we
//! classified ourselves, or `localhost`, whose meaning RFC 6761 fixes.
//! Only `checkUrlVerdict` -- whose caller takes the pin with it -- gets
//! the name-resolution grant.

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
    /// Set when the grant was "plaintext, because this address is on the
    /// operator's own LAN". A transport must keep such a request off every
    /// proxy: see `bypassProxy`. Set from the same condition as
    /// `refuse_redirects`, and for the same reason -- they are the two ways out
    /// of a classified address -- but kept a separate field so each clamp is
    /// documented and tested on its own terms.
    bypass_proxy: bool = false,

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

    /// True when the transport must keep this request off every proxy.
    ///
    /// The whole plaintext grant is "the address that was classified is
    /// the address connected to", and a proxy throws that away: curl
    /// hands an absolute-URI request to the proxy, which does its own
    /// resolution, so `--resolve` is not even consulted. On an on-prem
    /// enterprise machine -- exactly the environment this grant exists
    /// for -- `http_proxy` / `ALL_PROXY` is the normal state of the
    /// shell, and the child curl inherits it. The Authorization header
    /// and the whole prompt body would then cross whatever network the
    /// proxy sits on, which may be a public one, and nothing classified
    /// the proxy host.
    ///
    /// Scoped to the private-LAN plaintext grant, exactly as
    /// `refuseRedirects` is, and for the reason stated there: a proxy is the
    /// other way out of the one classified address, and the LAN body it would
    /// carry in clear across an unclassified network is what this clamp
    /// protects. Two cases are deliberately left alone.
    ///
    /// An https:// request is confidential and authenticated end to end
    /// whoever forwards it, so the operator's proxy keeps working.
    ///
    /// Plaintext loopback predates the grant, and the argument is the one
    /// `refuseRedirects` already makes: reaching loopback at all already means
    /// running on this machine, so there is no network boundary left for a
    /// proxy to leak across. Overriding the proxy configuration there cost
    /// more than it bought, because `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY`
    /// are documented as honoured and the whole point of pointing zcode at
    /// `http://127.0.0.1:<port>` is a local gateway, model server or recording
    /// proxy the operator put there -- and `noproxy = "*"` made every one of
    /// those unreachable, with nothing on screen to say a variable had been
    /// discarded. A proxy an operator configures for loopback is a proxy they
    /// can only have configured deliberately; `NO_PROXY` remains the documented
    /// way to exempt a host, and curl applies it for us.
    pub fn bypassProxy(self: *const Verdict) bool {
        return self.bypass_proxy;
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

/// Can the CALLER hold the connection to the address that was
/// classified? `checkUrlVerdict` carries a pin and a redirect clamp back
/// to a transport that applies them (curl `--resolve` + `max-redirs`);
/// `checkUrl` returns a bare decision to a transport that then connects
/// to the URL as written. Only the first may trust a name's resolution,
/// because only the first makes the connection go where the check
/// looked. See the module comment.
const Pinning = enum { cannot_pin, can_pin };

/// The allow/deny half of `checkUrlVerdict`, for the many call sites
/// whose transport connects to the URL as given.
///
/// Because such a transport resolves the host itself, a plaintext host
/// here must be something this process classified without the resolver:
/// an IP literal, or `localhost`.
pub fn checkUrl(allocator: std.mem.Allocator, url: []const u8, policy: Policy) Decision {
    return checkUrlInternal(allocator, url, policy, .cannot_pin).decision;
}

/// The full verdict, for a transport that applies `pin()` and
/// `refuseRedirects()` / `bypassProxy()`.
///
/// A transport that reads only `.decision` from this and then connects
/// to the URL as written has the bug the module comment describes: it
/// should call `checkUrl`, which gates names accordingly. (A caller that
/// makes no connection at all -- `enterprise_doctor`'s
/// `provider_base_url` check, reporting what the provider transport will
/// decide -- is the one legitimate `.decision`-only reader.)
pub fn checkUrlVerdict(allocator: std.mem.Allocator, url: []const u8, policy: Policy) Verdict {
    return checkUrlInternal(allocator, url, policy, .can_pin);
}

fn checkUrlInternal(
    allocator: std.mem.Allocator,
    url: []const u8,
    policy: Policy,
    pinning: Pinning,
) Verdict {
    const allow_private_network_plaintext =
        policy.allow_private_network_plaintext or runtime_allow_private_network_plaintext;

    const scheme = checkPlaintextScheme(url, allow_private_network_plaintext, pinning);
    if (!scheme.ok) return .{ .decision = .deny_scheme };

    const decision = decideAfterScheme(allocator, url, policy, allow_private_network_plaintext);
    if (decision != .allow) return .{ .decision = decision };

    var verdict = Verdict{ .decision = .allow };
    if (scheme.plaintext_class) |class| {
        // Both clamps belong to the private-LAN grant alone. A loopback
        // destination is already on this machine, so neither a redirect off it
        // nor a proxy in front of it crosses a network boundary the
        // classification was protecting -- see `refuseRedirects` and
        // `bypassProxy`.
        verdict.refuse_redirects = class == .private;
        verdict.bypass_proxy = class == .private;
    }
    if (scheme.target) |target| {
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
    /// For a permitted PLAINTEXT URL, the class its destination address
    /// was judged to be. Null for https / wss, which carry no plaintext
    /// grant to protect.
    plaintext_class: ?private_net.Class = null,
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
///
/// `pinning` decides whether a host NAME may be resolved for this
/// answer. A name's resolution is only evidence about the connection if
/// the connection is pinned to it; otherwise the transport looks the
/// name up again and the two answers need not agree. So an unpinnable
/// caller gets the narrow grant -- literals, plus `localhost` -- and
/// nothing that depends on a lookup it is going to repeat.
fn checkPlaintextScheme(
    url: []const u8,
    allow_private_network_plaintext: bool,
    pinning: Pinning,
) SchemeCheck {
    if (startsWithIgnoreCase(url, "https://")) return .{ .ok = true };
    if (startsWithIgnoreCase(url, "wss://")) return .{ .ok = true };
    if (!isHttpOrWs(url)) return .{ .ok = false };

    const host = ssrf_guard.extractHost(url) orelse return .{ .ok = false };

    // An IP literal needs neither the resolver nor a pin: the transport
    // connects to exactly the address classified here.
    if (private_net.classifyLiteral(host)) |class| {
        return plaintextForClass(class, allow_private_network_plaintext, null);
    }

    if (pinning == .cannot_pin) {
        // `localhost` is the one name whose meaning does not rest on a
        // lookup this process would have to trust twice: RFC 6761
        // reserves it for loopback. Every other name is refused here --
        // not because it cannot be local, but because this caller cannot
        // hold the connection to whatever address said it was.
        if (private_net.isLocalhostName(host)) return .{ .ok = true, .plaintext_class = .loopback };
        return .{ .ok = false };
    }

    const target = private_net.resolveTarget(host);
    return plaintextForClass(target.class, allow_private_network_plaintext, target);
}

fn plaintextForClass(
    class: private_net.Class,
    allow_private_network_plaintext: bool,
    target: ?private_net.Target,
) SchemeCheck {
    return switch (class) {
        .loopback => .{ .ok = true, .plaintext_class = .loopback, .target = target },
        .private => if (allow_private_network_plaintext)
            .{ .ok = true, .plaintext_class = .private, .target = target }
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

test "the decision-only gate refuses a plaintext host NAME, whatever it resolves to" {
    // `2130706433` and `127.1` are both 127.0.0.1 to libc's resolver,
    // and neither is an IP literal `std.Io.net.IpAddress.parse` accepts,
    // so they exercise the NAME path with no DNS and no network at all.
    //
    // The hole this pins: `checkUrl`'s caller connects to the URL as
    // written, which means it resolves the host a SECOND time at connect
    // time. Allowing plaintext on the strength of the first answer hands
    // whoever controls the name the second one -- `mcp/ide_client.zig`
    // carries the private-LAN grant on this very path and sends the IDE
    // auth token over it, and `tools/http.zig` takes its URL from the
    // model. So a name is refused here; only `checkUrlVerdict`, whose
    // caller takes the pin with it, may resolve one.
    const urls = [_][]const u8{
        "http://2130706433:8080/v1",
        "http://127.1:8080/v1",
    };
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    for (urls) |url| {
        try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, url, .{}));
        try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, url, opt_in));
    }

    // The pinnable form does take them, which is what makes the lines
    // above a restriction rather than a tautology: same URL, same
    // resolver answer, different caller contract. Guarded on the probe
    // so a resolver that rejects the short spelling does not fail the
    // half of the test that is not the security assertion.
    for (urls) |url| {
        const host = ssrf_guard.extractHost(url).?;
        if (private_net.classifyLiteral(host) != null) return error.TestUnexpectedResult;
        if (private_net.classifyHost(host) != .loopback) continue;
        const verdict = checkUrlVerdict(testing.allocator, url, .{});
        try testing.expectEqual(Decision.allow, verdict.decision);
        try testing.expect(verdict.pin() != null);
    }
}

test "localhost is the one plaintext name the decision-only gate still accepts" {
    // RFC 6761 fixes its meaning, so it does not rest on a lookup that
    // would have to be trusted twice. This is the pre-existing grant the
    // loopback MCP transports and the zcode daemon rely on.
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://localhost:3000/mcp", .{}));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "ws://LocalHost:17890/", .{}));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://localhost.:3000/mcp", .{}));
    // Literals keep working too: they need no resolver and no pin.
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://127.0.0.1:8080/x", .{}));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://[::1]:8080/x", .{}));
    try testing.expectEqual(
        Decision.allow,
        checkUrl(testing.allocator, "http://192.168.1.50:8080/v1", .{ .allow_private_network_plaintext = true }),
    );
}

test "a private-LAN plaintext grant tells the transport to keep off every proxy" {
    // The grant's whole content is "the address that was classified is
    // the address connected to". A proxy ends that: curl sends the
    // absolute URI to the proxy, which resolves the host itself, so the
    // pin is never consulted and the Authorization header plus the
    // prompt body cross whatever network the proxy sits on. Nothing
    // classified the proxy host.
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    try testing.expect(checkUrlVerdict(testing.allocator, "http://192.168.1.50:8080/v1", opt_in).bypassProxy());
    try testing.expect(checkUrlVerdict(testing.allocator, "http://[fd12:3456::1]:8080/v1", opt_in).bypassProxy());

    // https:// is confidential and authenticated end to end whoever
    // forwards it, so the operator's proxy keeps working.
    try testing.expect(!checkUrlVerdict(testing.allocator, "https://api.openai.com/v1", .{}).bypassProxy());
    try testing.expect(!checkUrlVerdict(testing.allocator, "https://192.168.1.50:8443/v1", opt_in).bypassProxy());
}

test "loopback plaintext does not override the operator's proxy configuration" {
    // The regression this pins: the clamp was scoped to "plaintext was
    // permitted because of the address", which is true of loopback too, so
    // every `http://127.0.0.1:<port>` base URL wrote `noproxy = "*"` into the
    // curl config -- a line curl documents as overriding BOTH the environment
    // and `~/.curlrc`. `HTTP_PROXY` / `HTTPS_PROXY` are documented as honoured
    // for network connections, and pointing zcode at loopback is precisely how
    // a local gateway, model server or recording proxy is used, so the
    // variables were being discarded exactly where they were most likely to be
    // meant, with nothing on screen to say so.
    //
    // Scoping both clamps to `.private` is what `refuseRedirects` already
    // argued for itself: reaching loopback at all already means running on
    // this machine, so there is no network boundary left for a proxy to leak
    // the plaintext body across. `NO_PROXY` stays the documented way to exempt
    // a host, and curl applies it without this process guessing.
    try testing.expect(!checkUrlVerdict(testing.allocator, "http://127.0.0.1:11434/v1", .{}).bypassProxy());
    try testing.expect(!checkUrlVerdict(testing.allocator, "http://[::1]:11434/v1", .{}).bypassProxy());
    try testing.expect(!checkUrlVerdict(testing.allocator, "http://localhost:11434/v1", .{}).bypassProxy());

    // The grant itself is untouched -- only the proxy clamp narrowed.
    try testing.expectEqual(
        Decision.allow,
        checkUrlVerdict(testing.allocator, "http://127.0.0.1:11434/v1", .{}).decision,
    );

    // And the LAN case the clamp exists for still keeps its body off every
    // proxy, which is the half that must not weaken.
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    try testing.expect(checkUrlVerdict(testing.allocator, "http://192.168.1.50:8080/v1", opt_in).bypassProxy());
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
