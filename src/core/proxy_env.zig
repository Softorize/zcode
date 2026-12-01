//! `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` / `NO_PROXY`: resolving the
//! operator's proxy configuration for one URL, so the transport can state it
//! instead of hoping the child picked it up.
//!
//! The documented contract (public docs, the environment-variables reference)
//! is short -- "`HTTP_PROXY` | HTTP proxy server for network connections",
//! "`HTTPS_PROXY` | HTTPS proxy server for network connections", "`NO_PROXY` |
//! List of domains and IPs to which requests will be directly issued,
//! bypassing proxy" -- and zcode has to honour it for the *same* requests the
//! docs mean: the model API call, a `WebFetch`, an HTTP MCP server.
//!
//! **Why this module exists rather than "curl inherits the environment".**
//! Every one of those requests is made by a curl child that does inherit the
//! whole environment (`providers/common.zig` passes no `environ_map`), so the
//! obvious answer is to do nothing. It is wrong, in a way that is invisible
//! until something is behind a proxy, because curl documents one exception to
//! its own rule:
//!
//! > The environment variables can be specified in lower case or upper case.
//! > The lower case version has precedence. `http_proxy` is an exception as it
//! > is only available in lower case.
//!
//! So an operator who exports `HTTP_PROXY` -- the spelling, and the only
//! spelling, that Claude Code's documentation gives -- gets a curl child that
//! ignores it for every `http://` URL and connects directly. That is not a
//! cosmetic difference: the whole point of naming a proxy is often that the
//! direct route is blocked, audited, or does not exist, and the failure mode
//! here is a request quietly going the wrong way rather than an error. Only
//! `http://` is affected; `HTTPS_PROXY` curl reads in either case.
//!
//! Resolving it here also means the decision is one testable function instead
//! of a property of whichever child happens to make the call, and that
//! `providers/common.zig` can write `proxy` / `noproxy` into the curl config
//! file it already builds -- where it sits next to the one case that must
//! override the environment (`egress.Verdict.bypassProxy`'s private-LAN
//! plaintext clamp) and is therefore resolved in one place with it.
//!
//! **What is NOT reimplemented here.** `NO_PROXY`'s matching rules (suffix
//! matching, leading dots, ports, `*`, IP literals) stay curl's: this module
//! only finds the list and hands it over unparsed. Re-deriving that matching
//! would be a second, divergent implementation of a documented behaviour that
//! the transport already has a correct one of.
//!
//! "Unparsed" is not "unchecked". Both fields are refused outright when they
//! carry a control byte, because both are interpolated into the curl config
//! file as quoted strings and a config file's quoting cannot span lines --
//! see `valueIsUsable`. Every value that survives reaches curl byte for byte.

const std = @import("std");
const env = @import("env.zig");

/// The proxy configuration that applies to one URL. Both fields borrow from
/// `core/env.zig`'s override map or the process environment, which outlive any
/// request built from them.
pub const Resolution = struct {
    /// The proxy to send this URL through, or null for a direct connection.
    /// Null covers three cases that need no distinguishing downstream: no
    /// variable set, a variable set to the empty string (curl's own "no proxy"
    /// spelling), and a value refused by `valueIsUsable`.
    proxy: ?[]const u8 = null,
    /// `NO_PROXY`'s list, unparsed, for the transport to pass on to curl --
    /// whose matching rules it is. Null when unset, empty, or refused by
    /// `valueIsUsable`. Carried even when `proxy` is null, because a proxy can
    /// also arrive from `~/.curlrc`, and the exemption has to reach that one
    /// too; that is also why its guard matters on every request and not only
    /// on the proxied ones.
    no_proxy: ?[]const u8 = null,
};

/// Resolve the proxy configuration for `url`.
///
/// Variable precedence follows curl's, so a shell already configured for curl
/// behaves identically, with the single documented addition that the uppercase
/// `HTTP_PROXY` is honoured for `http://` as well:
///
///   1. the scheme-specific name, lower case then upper case
///   2. `all_proxy`, then `ALL_PROXY`
///
/// The first name that is *defined* decides, even when its value is empty:
/// `http_proxy=` in front of a command is how a caller turns a proxy off for
/// that one command, and falling through to `ALL_PROXY` would undo it.
pub fn resolve(url: []const u8) Resolution {
    var out = Resolution{ .no_proxy = firstDefined(&.{ "no_proxy", "NO_PROXY" }) };
    if (out.no_proxy) |list| {
        // The same guard as `proxy`, for the same reason and then some: the
        // `noproxy` line is written whenever the list is set, even when no
        // proxy resolved, so it reaches every request rather than only the
        // proxied ones. `valueIsUsable` also folds in the emptiness check --
        // an empty `NO_PROXY` exempts nothing.
        if (!valueIsUsable(list, "NO_PROXY")) out.no_proxy = null;
    }

    out.proxy = switch (schemeFamily(url)) {
        .https => firstDefined(&.{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }),
        .http => firstDefined(&.{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" }),
        .other => null,
    };
    if (out.proxy) |value| {
        if (!valueIsUsable(value, "proxy")) out.proxy = null;
    }
    return out;
}

const SchemeFamily = enum { http, https, other };

/// Which proxy variable family covers `url`. `ws://` and `wss://` ride the
/// `http`/`https` families, which is both what curl does and what the
/// WebSocket handshake actually is.
fn schemeFamily(url: []const u8) SchemeFamily {
    if (startsWithIgnoreCase(url, "https://") or startsWithIgnoreCase(url, "wss://")) return .https;
    if (startsWithIgnoreCase(url, "http://") or startsWithIgnoreCase(url, "ws://")) return .http;
    return .other;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

/// The value of the first name in `names` that is defined, trimmed. An empty
/// result means "defined, and empty" -- the caller distinguishes that from
/// "not defined" by whether this returned null at all.
fn firstDefined(names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        const raw = env.getenv(name) orelse continue;
        return std.mem.trim(u8, raw, " \t\r\n");
    }
    return null;
}

/// Is this value safe to state to the transport? Applied to both fields.
///
/// Empty means "no proxy" / "exempt nothing" rather than a proxy called
/// nothing. A control byte is refused outright: the value is interpolated into
/// a curl `-K` config file as a quoted string, and a config file's quoting
/// cannot span lines, so a newline in the value would end the `proxy` /
/// `noproxy` directive and turn whatever followed it into further curl options
/// in a file curl is about to obey -- `output = /path` for an arbitrary local
/// write, or a second `url =` which curl then fetches with this request's
/// `Authorization` header, already set in the same config. Neither payload
/// needs a quote of its own, so the escaping is no answer on its own.
///
/// `providers/common.zig`'s `escapeCurlConfigQuoted` makes every value in that
/// file line-safe by construction, and this is the fail-closed half of the
/// pair: nothing legitimate puts a control character in a proxy URL or a
/// no-proxy list, and refusing means a connection the operator can see go the
/// wrong way rather than one carrying a directive someone else chose. It also
/// matches the convention the rest of the tree states for untrusted input
/// (`config_parse.zig`'s config-value check, `args.zig`'s
/// `rejectControlChars`).
///
/// `which` names the variable family for the warning only.
fn valueIsUsable(value: []const u8, which: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| {
        if (c < 0x20 or c == 0x7f) {
            std.log.warn(
                "ignoring the {s} environment variable: its value contains a control character",
                .{which},
            );
            return false;
        }
    }
    return true;
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "proxy_env: an http:// URL honours the UPPERCASE HTTP_PROXY curl ignores" {
    defer env.clearOverrides();
    env.clearOverrides();

    // The regression this pins. curl documents `http_proxy` as "only
    // available in lower case", so a child that merely inherits the
    // environment connects DIRECTLY for every `http://` URL when the operator
    // exported `HTTP_PROXY` -- which is the one spelling the public docs give.
    try env.setOverride("HTTP_PROXY", "http://proxy.internal:3128");
    const r = resolve("http://127.0.0.1:11434/v1/chat/completions");
    try testing.expectEqualStrings("http://proxy.internal:3128", r.proxy.?);
    try testing.expect(r.no_proxy == null);
}

test "proxy_env: lower case wins, and the scheme picks the family" {
    defer env.clearOverrides();

    env.clearOverrides();
    try env.setOverride("http_proxy", "http://lower:1");
    try env.setOverride("HTTP_PROXY", "http://upper:2");
    try testing.expectEqualStrings("http://lower:1", resolve("http://h/x").proxy.?);

    // An https:// URL reads the https family and never the http one.
    env.clearOverrides();
    try env.setOverride("HTTP_PROXY", "http://http-only:1");
    try testing.expect(resolve("https://api.anthropic.com/v1/messages").proxy == null);
    try env.setOverride("HTTPS_PROXY", "http://tls:2");
    try testing.expectEqualStrings("http://tls:2", resolve("https://api.anthropic.com/v1/messages").proxy.?);

    // WebSocket schemes ride the matching family.
    try testing.expectEqualStrings("http://tls:2", resolve("wss://h/x").proxy.?);
    try testing.expectEqualStrings("http://http-only:1", resolve("ws://h/x").proxy.?);
}

test "proxy_env: ALL_PROXY is the fallback, and an empty value turns the proxy off" {
    defer env.clearOverrides();

    env.clearOverrides();
    try env.setOverride("ALL_PROXY", "socks5://box:1080");
    try testing.expectEqualStrings("socks5://box:1080", resolve("http://h/x").proxy.?);
    try testing.expectEqualStrings("socks5://box:1080", resolve("https://h/x").proxy.?);

    // `http_proxy=` in front of one command is how a proxy is turned off for
    // that command. The scheme-specific name being DEFINED has to settle it,
    // or the fallback would quietly put the proxy back.
    try env.setOverride("http_proxy", "");
    try testing.expect(resolve("http://h/x").proxy == null);
    try testing.expectEqualStrings("socks5://box:1080", resolve("https://h/x").proxy.?);
}

test "proxy_env: NO_PROXY is carried verbatim, in either case" {
    defer env.clearOverrides();

    env.clearOverrides();
    try env.setOverride("NO_PROXY", "127.0.0.1,localhost,.internal");
    try testing.expectEqualStrings("127.0.0.1,localhost,.internal", resolve("http://h/x").no_proxy.?);

    // Lower case has precedence here too, and the list is NOT matched or
    // rewritten here -- curl already implements the documented matching.
    try env.setOverride("no_proxy", "*");
    try testing.expectEqualStrings("*", resolve("http://h/x").no_proxy.?);

    env.clearOverrides();
    try env.setOverride("NO_PROXY", "   ");
    try testing.expect(resolve("http://h/x").no_proxy == null);
}

test "proxy_env: a value carrying a control character is refused, not forwarded" {
    defer env.clearOverrides();
    env.clearOverrides();

    // The value lands in a curl `-K` config file as a quoted string, and that
    // quoting cannot span lines: a newline would close the `proxy` directive
    // and make the rest of the value further curl options. Refusing leaves a
    // direct connection the operator can see fail.
    try env.setOverride("HTTP_PROXY", "http://p:1\noutput = \"/tmp/zcode-proxy-injection\"");
    try testing.expect(resolve("http://h/x").proxy == null);

    env.clearOverrides();
    try env.setOverride("HTTPS_PROXY", "http://p:1\ttrailing");
    try testing.expect(resolve("https://h/x").proxy == null);

    // `NO_PROXY` reaches the same config file through the same quoting, so it
    // needs the same guard. It used to get only an emptiness check, which left
    // `noproxy = "<value>"` as a second injection sink on every request --
    // including one that resolves no proxy at all, because the list is written
    // whenever it is set.
    env.clearOverrides();
    try env.setOverride("NO_PROXY", "localhost\noutput = \"/tmp/zcode-noproxy-injection\"");
    try testing.expect(resolve("http://h/x").no_proxy == null);
    try testing.expect(resolve("https://h/x").no_proxy == null);

    env.clearOverrides();
    try env.setOverride("no_proxy", "localhost\x7f");
    try testing.expect(resolve("http://h/x").no_proxy == null);
}

test "proxy_env: a non-http scheme has no proxy family" {
    defer env.clearOverrides();
    env.clearOverrides();
    try env.setOverride("ALL_PROXY", "socks5://box:1080");
    try testing.expect(resolve("file:///etc/hosts").proxy == null);
    try testing.expect(resolve("/not/a/url").proxy == null);
}
