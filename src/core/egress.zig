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
const proxy_env = @import("proxy_env.zig");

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

pub const RuntimePolicy = struct {
    allowlist_csv: []const u8,
    denylist_csv: []const u8,
    allow_private_network_plaintext: bool,
};

/// Put `next` in force and return what was, for a request made before the
/// session's own policy is configured. The caller puts the old one back.
pub fn swapRuntimePolicy(next: RuntimePolicy) RuntimePolicy {
    const previous: RuntimePolicy = .{
        .allowlist_csv = runtime_allowlist_csv,
        .denylist_csv = runtime_denylist_csv,
        .allow_private_network_plaintext = runtime_allow_private_network_plaintext,
    };
    configureRuntimePolicy(next.allowlist_csv, next.denylist_csv, next.allow_private_network_plaintext);
    return previous;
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

    return listsDecision(ssrf_guard.extractHost(url), policy);
}

/// The managed allow/deny lists alone, for a connection zcode starts that is
/// not an http(s)/ws(s) URL -- a `git fetch` of the repository's `origin`
/// over ssh, say -- and so has no scheme gate or SSRF classification to go
/// through, but must still be one the operator's lists decide. `host` is a
/// bare host (no port, no brackets).
pub fn checkHostLists(host: []const u8, policy: Policy) Decision {
    return listsDecision(host, policy);
}

/// The host the `gh` CLI would contact that the managed lists refuse, or null
/// when it may run. `gh` opens its own connections, so the only place to hold
/// it to the lists is before it starts: github.com and its API host, or the
/// GitHub Enterprise host `GH_HOST` names.
pub fn ghRefusedHost() ?[]const u8 {
    if (@import("env.zig").getenv("GH_HOST")) |raw| {
        const host = std.mem.trim(u8, raw, " \t\r\n");
        if (host.len > 0 and !std.ascii.eqlIgnoreCase(host, "github.com")) {
            return if (checkHostLists(host, .{}) == .allow) null else host;
        }
    }
    for ([_][]const u8{ "github.com", "api.github.com" }) |host| {
        if (checkHostLists(host, .{}) != .allow) return host;
    }
    return null;
}

test "ghRefusedHost holds gh to the managed lists, GH_HOST included" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    defer resetRuntimePolicyForTesting();
    try env_mod.setOverride("GH_HOST", "");
    try testing.expect(ghRefusedHost() == null);
    configureRuntimePolicy("api.anthropic.com,github.com", "", false);
    try testing.expectEqualStrings("api.github.com", ghRefusedHost().?);
    configureRuntimePolicy("github.com,*.github.com", "", false);
    try testing.expect(ghRefusedHost() == null);
    try env_mod.setOverride("GH_HOST", "ghe.corp.example");
    try testing.expectEqualStrings("ghe.corp.example", ghRefusedHost().?);
}

fn listsDecision(host_opt: ?[]const u8, policy: Policy) Decision {
    const have_denylist = policy.denylist.len > 0 or policy.denylist_csv.len > 0 or runtime_denylist_csv.len > 0;
    const have_allowlist = policy.allowlist.len > 0 or policy.allowlist_csv.len > 0 or runtime_allowlist_csv.len > 0;

    if (have_denylist or have_allowlist) {
        const host = host_opt orelse {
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
// since both share the bare-host / wildcard-suffix entry syntax. `host` is
// what `ssrf_guard.extractHost` returns: no port, no brackets.
fn hostMatchesList(host: []const u8, list: []const []const u8) bool {
    for (list) |entry| {
        if (hostMatchesEntry(host, std.mem.trim(u8, entry, " \t\r\n"))) return true;
    }
    return false;
}

fn hostMatchesCsv(host: []const u8, list_csv: []const u8) bool {
    var it = std.mem.splitScalar(u8, list_csv, ',');
    while (it.next()) |raw_entry| {
        const entry = std.mem.trim(u8, raw_entry, " \t\r\n");
        if (entry.len == 0) continue;
        if (hostMatchesEntry(host, entry)) return true;
    }
    return false;
}

/// The form a host and a list entry are compared in. DNS names are
/// case-insensitive and `evil.example.` (root-anchored) is the same host as
/// `evil.example`, so both are folded away; brackets around an IPv6 entry
/// are dropped because `extractHost` never returns them.
///
/// Matching exactly on the spelling made every deny-list entry bypassable:
/// `LOCALHOST`, `localhost.` and `EVIL.example` each reached a host the list
/// named, while curl connected to the same place. (The allowlist failed
/// closed on the same bug, so there it only caused spurious denials.)
fn listHostForm(raw: []const u8) []const u8 {
    var host = raw;
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    if (host.len > 1 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
    return host;
}

fn hostMatchesEntry(host_raw: []const u8, entry_raw: []const u8) bool {
    if (entry_raw.len == 0) return false;
    const host = listHostForm(host_raw);
    if (std.mem.startsWith(u8, entry_raw, "*.")) {
        const suffix = listHostForm(entry_raw[1..]); // keeps the leading '.'
        if (suffix.len < 2) return false;
        return host.len > suffix.len and std.ascii.endsWithIgnoreCase(host, suffix);
    }
    const entry = listHostForm(entry_raw);
    // IP literals compare as ADDRESSES: `10.1.2.3` on the deny list also
    // refuses `0x0a010203`, `167838211` and `[::ffff:10.1.2.3]`, which curl
    // connects to as the same address.
    if (private_net.parseLiteral(host)) |host_addr| {
        const entry_addr = private_net.parseLiteral(entry) orelse return false;
        return sameAddress(host_addr, entry_addr);
    }
    return std.ascii.eqlIgnoreCase(host, entry);
}

fn sameAddress(a: std.Io.net.IpAddress, b: std.Io.net.IpAddress) bool {
    const a16 = addressBytes16(a);
    const b16 = addressBytes16(b);
    return std.mem.eql(u8, &a16, &b16);
}

/// An address as 16 bytes, IPv4 in its IPv4-mapped form, so `10.1.2.3` and
/// `::ffff:10.1.2.3` compare equal.
fn addressBytes16(addr: std.Io.net.IpAddress) [16]u8 {
    return switch (addr) {
        .ip4 => |ip4| .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3] },
        .ip6 => |ip6| ip6.bytes,
    };
}

// --- Model-chosen URLs -------------------------------------------------

/// `<host>:<port>:` plus up to `private_net.max_pinned_addresses` bracketed
/// IPv6 addresses and their separators, twice (a root-anchored host is pinned
/// under both spellings).
const max_model_pin_len = 2 * (private_net.max_host_len + 1 + 5 + 1 +
    private_net.max_pinned_addresses * (private_net.max_address_text + 3)) + 1;

/// What `checkModelUrl` decided, plus what the transport must do to keep the
/// connection on the addresses that were checked.
pub const ModelUrlVerdict = struct {
    decision: Decision,
    /// The host is a NAME the resolver could not answer for. There is no
    /// address to check, so the caller must not connect: a second lookup by
    /// curl is exactly the answer this check did not see.
    unresolved: bool = false,
    /// A proxy applies to this URL, so the proxy resolves the name and this
    /// process never sees the address. Only the literal and metadata-name
    /// checks applied. See `checkModelUrl`.
    via_proxy: bool = false,
    pin_buf: [max_model_pin_len]u8 = undefined,
    pin_len: usize = 0,

    /// One or two curl `--resolve` entries (`host:port:addr[,addr...]`),
    /// newline-separated when there are two, or null when nothing needs
    /// pinning (an IP literal, a proxied request, a refusal).
    pub fn pins(self: *const ModelUrlVerdict) ?[]const u8 {
        if (self.pin_len == 0) return null;
        return self.pin_buf[0..self.pin_len];
    }
};

/// The egress check for a URL the MODEL chose (WebFetch, HttpRequest): the
/// whole `checkUrl` decision, and then, for a host NAME, a real resolution
/// in which EVERY address must pass the SSRF classification, with the
/// connection pinned to exactly those addresses.
///
/// `checkUrl` alone judges a name from its spelling, so over https any
/// internal DNS name -- or a public name an attacker points at 10.0.0.5 or at
/// 169.254.169.254 -- reached the transport. Resolving here without pinning
/// would not help either: curl would look the name up a second time and DNS
/// rebinding decides that answer. So the addresses checked here are handed
/// to curl as `--resolve`, and curl connects to nothing else.
///
/// Plaintext keeps `checkUrl`'s narrow grant (an IP literal or `localhost`);
/// this function adds refusals, never permissions.
///
/// THE PROXY LIMIT. When `HTTPS_PROXY` / `HTTP_PROXY` / `ALL_PROXY` applies to
/// the URL, the proxy resolves the name, `--resolve` is not consulted, and no
/// address is ever seen here; resolving anyway would also refuse every name
/// on a network where only the proxy can resolve public names. So a proxied
/// request gets the literal and metadata-name checks only, and the proxy is
/// where an operator enforces destination policy. A proxy configured only in
/// `~/.curlrc` is invisible to this process and behaves the same way.
pub fn checkModelUrl(allocator: std.mem.Allocator, url: []const u8, policy: Policy) ModelUrlVerdict {
    const decision = checkUrl(allocator, url, policy);
    if (decision != .allow) return .{ .decision = decision };

    const host = ssrf_guard.extractHost(url) orelse return .{ .decision = .allow };
    if (private_net.parseLiteral(host) != null) return .{ .decision = .allow };
    if (proxy_env.resolve(url).proxy != null) return .{ .decision = .allow, .via_proxy = true };

    const set = private_net.resolveAll(host);
    const allow_private = policy.allow_private_network_plaintext or runtime_allow_private_network_plaintext;
    switch (set.class) {
        .unresolved => return .{ .decision = .allow, .unresolved = true },
        .blocked => return .{ .decision = .deny_ssrf },
        .private => if (!allow_private) return .{ .decision = .deny_ssrf },
        .loopback, .public => {},
    }

    var verdict = ModelUrlVerdict{ .decision = .allow };
    if (set.count == 0) return verdict; // localhost with a silent resolver
    const port = portForUrl(url) orelse return .{ .decision = .deny_scheme };
    verdict.pin_len = formatModelPins(&verdict.pin_buf, host, port, &set) orelse return .{ .decision = .deny_ssrf };
    return verdict;
}

fn formatModelPins(buf: []u8, host: []const u8, port: u16, set: *const private_net.AddressSet) ?usize {
    var w: std.Io.Writer = .fixed(buf);
    writeOnePin(&w, host, port, set) catch return null;
    // curl keys its DNS cache on the host as written; pin the root-anchored
    // spelling and the bare one so neither falls through to a fresh lookup.
    if (host.len > 1 and host[host.len - 1] == '.') {
        w.writeByte('\n') catch return null;
        writeOnePin(&w, host[0 .. host.len - 1], port, set) catch return null;
    }
    return w.end;
}

fn writeOnePin(w: *std.Io.Writer, host: []const u8, port: u16, set: *const private_net.AddressSet) !void {
    try w.print("{s}:{d}:", .{ host, port });
    var i: usize = 0;
    while (i < set.count) : (i += 1) {
        if (i > 0) try w.writeByte(',');
        const addr = set.address(i);
        if (std.mem.indexOfScalar(u8, addr, ':') != null) {
            try w.print("[{s}]", .{addr});
        } else {
            try w.writeAll(addr);
        }
    }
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
    // The hole this pins: `checkUrl`'s caller connects to the URL as
    // written, which means it resolves the host a SECOND time at connect
    // time. Allowing plaintext on the strength of the first answer hands
    // whoever controls the name the second one -- `mcp/ide_client.zig`
    // carries the private-LAN grant on this very path and sends the IDE
    // auth token over it, and `tools/http.zig` takes its URL from the
    // model. So a name is refused here; only `checkUrlVerdict`, whose
    // caller takes the pin with it, may resolve one.
    const urls = [_][]const u8{
        "http://vllm.no-such-tld.invalid:8080/v1",
        "http://my-nas.invalid/v1",
    };
    const opt_in: Policy = .{ .allow_private_network_plaintext = true };
    for (urls) |url| {
        try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, url, .{}));
        try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, url, opt_in));
    }
}

test "numeric IPv4 spellings are literals: classified by address, no resolver, no pin" {
    // `2130706433` and `127.1` are 127.0.0.1 to curl's URL parser, which
    // connects there without a lookup, so they are judged as that address
    // and need nothing pinned.
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://2130706433:8080/v1", .{}));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://127.1:8080/v1", .{}));
    const v = checkUrlVerdict(testing.allocator, "http://127.1:8080/v1", .{});
    try testing.expectEqual(Decision.allow, v.decision);
    try testing.expect(v.pin() == null);
    // 3232235777 is 192.168.1.1: LAN plaintext needs the opt-in like any
    // other spelling of it.
    try testing.expectEqual(Decision.deny_scheme, checkUrl(testing.allocator, "http://3232235777/v1", .{}));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://3232235777/v1", .{ .allow_private_network_plaintext = true }));
    // and the metadata address in hex is refused over https, opt-in or not.
    try testing.expectEqual(Decision.deny_ssrf, checkUrl(testing.allocator, "https://0xa9fea9fe/latest/meta-data/", .{ .allow_private_network_plaintext = true }));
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

test "EXEC-08: list entries match whatever the case and a trailing dot, on both lists" {
    const deny = "localhost,evil.example,*.bad.example";
    const urls_denied = [_][]const u8{
        "http://localhost:47102/x",
        "http://LOCALHOST:47102/x",
        "http://localhost.:47102/x",
        "http://LocalHost.:47102/x",
        "https://evil.example/x",
        "https://EVIL.example/x",
        "https://evil.example./x",
        "https://a.BAD.example./x",
    };
    for (urls_denied) |url| {
        try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, url, .{ .denylist_csv = deny }));
    }
    // Entries are folded too, so an operator's capitalised or root-anchored
    // entry still matches.
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "https://evil.example/x", .{ .denylist_csv = "EVIL.Example." }));
    const list = [_][]const u8{" Evil.Example. "};
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "https://evil.example/x", .{ .denylist = &list }));
    // The allowlist no longer refuses the same host spelled differently.
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://API.Anthropic.com./v1", .{ .allowlist_csv = "api.anthropic.com" }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://api.anthropic.com/v1", .{ .allowlist_csv = "*.ANTHROPIC.COM." }));
    // and still refuses a different host.
    try testing.expectEqual(Decision.deny_allowlist, checkUrl(testing.allocator, "https://api.anthropic.com.evil.example/v1", .{ .allowlist_csv = "api.anthropic.com" }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "https://good.example/x", .{ .denylist_csv = deny }));
}

test "EXEC-08: IP-literal list entries match every spelling of the same address" {
    const deny = "127.0.0.1,::1";
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "http://127.0.0.1:1/x", .{ .denylist_csv = deny }));
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "http://2130706433:1/x", .{ .denylist_csv = deny }));
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "http://127.1:1/x", .{ .denylist_csv = deny }));
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "http://[::ffff:127.0.0.1]:1/x", .{ .denylist_csv = deny }));
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "http://[0:0:0:0:0:0:0:1]:1/x", .{ .denylist_csv = deny }));
    try testing.expectEqual(Decision.deny_denylist, checkUrl(testing.allocator, "http://[::1]:1/x", .{ .denylist_csv = "[::1]" }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://127.0.0.2:1/x", .{ .denylist_csv = deny }));
    try testing.expectEqual(Decision.allow, checkUrl(testing.allocator, "http://127.1:1/x", .{ .allowlist_csv = "127.0.0.1" }));
}

test "checkModelUrl pins a resolved name to every address it checked" {
    const v = checkModelUrl(testing.allocator, "http://localhost:47102/x", .{});
    try testing.expectEqual(Decision.allow, v.decision);
    try testing.expect(!v.unresolved);
    if (v.pins()) |pins| {
        try testing.expect(std.mem.startsWith(u8, pins, "localhost:47102:"));
        var it = std.mem.splitScalar(u8, pins["localhost:47102:".len..], ',');
        while (it.next()) |addr| {
            try testing.expectEqual(private_net.Class.loopback, private_net.classifyHost(std.mem.trim(u8, addr, "[]")));
        }
    }
    // A root-anchored name is pinned under both spellings.
    const dotted = checkModelUrl(testing.allocator, "http://localhost.:47102/x", .{});
    if (dotted.pins()) |pins| {
        try testing.expect(std.mem.indexOf(u8, pins, "localhost.:47102:") != null);
        try testing.expect(std.mem.indexOf(u8, pins, "\nlocalhost:47102:") != null);
    }
}

test "checkModelUrl refuses what checkUrl refuses and reports a name that does not resolve" {
    try testing.expectEqual(Decision.deny_ssrf, checkModelUrl(testing.allocator, "https://169.254.169.254/x", .{}).decision);
    try testing.expectEqual(Decision.deny_ssrf, checkModelUrl(testing.allocator, "https://metadata.google.internal/x", .{}).decision);
    try testing.expectEqual(Decision.deny_scheme, checkModelUrl(testing.allocator, "http://example.com/x", .{}).decision);
    const literal = checkModelUrl(testing.allocator, "https://8.8.8.8/x", .{});
    try testing.expectEqual(Decision.allow, literal.decision);
    try testing.expect(literal.pins() == null);
    const nx = checkModelUrl(testing.allocator, "https://no-such-host.invalid/x", .{});
    try testing.expectEqual(Decision.allow, nx.decision);
    try testing.expect(nx.unresolved);
}

test "checkModelUrl leaves name resolution to a configured proxy, keeping the literal and metadata checks" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HTTPS_PROXY", "http://127.0.0.1:3128");
    const v = checkModelUrl(testing.allocator, "https://no-such-host.invalid/x", .{});
    try testing.expectEqual(Decision.allow, v.decision);
    try testing.expect(v.via_proxy);
    try testing.expect(!v.unresolved);
    try testing.expect(v.pins() == null);
    try testing.expectEqual(Decision.deny_ssrf, checkModelUrl(testing.allocator, "https://metadata.google.internal/x", .{}).decision);
    try testing.expectEqual(Decision.deny_ssrf, checkModelUrl(testing.allocator, "https://0xa9fea9fe/x", .{}).decision);
}

test "checkHostLists applies only the managed lists" {
    configureRuntimePolicy("github.com,*.corp.example", "evil.example", false);
    defer resetRuntimePolicyForTesting();
    try testing.expectEqual(Decision.allow, checkHostLists("github.com", .{}));
    try testing.expectEqual(Decision.allow, checkHostLists("git.corp.example", .{}));
    try testing.expectEqual(Decision.deny_allowlist, checkHostLists("gitlab.com", .{}));
    try testing.expectEqual(Decision.deny_denylist, checkHostLists("EVIL.example.", .{}));
    // No scheme gate or SSRF classification: a LAN git server is the lists' call.
    try testing.expectEqual(Decision.deny_allowlist, checkHostLists("10.0.0.5", .{}));
    resetRuntimePolicyForTesting();
    try testing.expectEqual(Decision.allow, checkHostLists("10.0.0.5", .{}));
}
