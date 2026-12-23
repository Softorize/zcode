//! The gateway hint headers: per-request routing facts a gateway, router or
//! metering layer can use to schedule, cache, or attribute a request.
//!
//! Two decisions live here and nowhere else, because getting either one wrong
//! in isolation produces a plausible-looking header set that is either useless
//! or a disclosure:
//!
//!   1. **What kind of request this is** (`RequestClass`), which the caller
//!      that owns the conversation decides -- a value the provider adapter
//!      cannot work out from a `ModelRequest` alone, since a subagent turn and
//!      a main-loop turn are the same shape on the wire.
//!   2. **Whether the hints may be sent at all** (`headersEnabled`), which
//!      only the layer holding the endpoint can decide.
//!
//! The gate is deliberately fail-closed. Per the gateway compatibility guide
//! (code.claude.com/docs/en/llm-gateway-protocol, "Gateway hint headers"):
//!
//!   * direct connection to the Anthropic API: sent by default;
//!   * custom base URL: **off** by default, "because a proxy that rejects
//!     unknown headers would fail the request", and an operator opts in with
//!     `CLAUDE_CODE_GATEWAY_HINT_HEADERS=1`;
//!   * any other backend: sent only under that same opt-in;
//!   * `CLAUDE_CODE_GATEWAY_HINT_HEADERS=0` "stops the headers on every
//!     connection", a direct one included.
//!
//! So the gate is NOT "is the variable unset". A default-on implementation
//! would tell an arbitrary third-party proxy which class of work a request
//! belongs to -- a fact about the session the operator never agreed to share
//! with that endpoint. The off-by-default arm is the point, not an oversight,
//! and `custom-base-url-sends-no-gateway-hint-headers-by-default` in the
//! parity benchmark pins it against exactly that regression.
//!
//! The values carry "fixed vocabularies, tool names, durations, and a random
//! prompt identifier, never prompt text or file contents", and every value is
//! printable ASCII. Nothing here may ever carry conversation content.
//!
//! Only `providers/anthropic.zig` emits them, because the hints are part of
//! the Anthropic Messages-format gateway protocol: on an OpenAI-shaped or
//! Gemini endpoint an `x-claude-code-*` header is a header nothing on the far
//! side reads, and this file deliberately has no opinion that would put one
//! there.
//!
//! Of the six documented hint headers, zcode sends one:
//! `x-claude-code-request-class`. The rest (`x-claude-code-agent-type`,
//! `-compaction`, `-context-compacted`, `-prev-tool-durations`, `-prompt-id`)
//! each need a fact that does not reach the request today -- the compaction
//! trigger, for instance, is decided in `core/compaction.zig`'s caller and is
//! not threaded down to the call that summarises. A header invented for one of
//! them would be worse than its absence: a gateway cannot tell a hint zcode
//! guessed at from one it measured. Each belongs with the plumbing that makes
//! it true.

const std = @import("std");
const env = @import("env.zig");

/// The operator switch. `1` sends the hint headers on every connection, `0`
/// stops them on every connection, and anything else leaves the per-endpoint
/// default in `headersEnabled` in charge.
pub const HINT_HEADERS_ENV = "CLAUDE_CODE_GATEWAY_HINT_HEADERS";

/// The host of Anthropic's own Messages API -- the one endpoint that counts as
/// "a direct connection to the Anthropic API" for the default-on arm.
pub const anthropic_api_host = "api.anthropic.com";

/// What kind of request a call is, for `x-claude-code-request-class`.
///
/// The documented vocabulary is `main`, `subagent`, `workflow`, `compaction`
/// and `auxiliary`. `workflow` ("an agent running inside a workflow") has no
/// variant here: zcode has no workflow runner, so nothing could select it, and
/// a variant nothing produces is a value a gateway would be told to expect and
/// never see. Add it with the runner that earns it.
///
/// `auxiliary` is the struct default on `types.ModelRequest` because it is the
/// honest answer for the many one-shot internal callers -- session titles,
/// classifiers, summaries, the web-fetch summariser, hook prompts -- which is
/// exactly what the docs define it as. A caller whose request is something
/// else has to say so, and only two do: the agent loop (`main`, or `subagent`
/// at depth > 0) and `core/compaction.zig` (`compaction`).
pub const RequestClass = enum {
    /// A turn of the main conversation.
    main,
    /// A turn of a subagent.
    subagent,
    /// The summarization request that compacts a conversation.
    compaction,
    /// A side request: session titles, classifiers, summaries.
    auxiliary,

    /// The exact token this class puts on the wire.
    ///
    /// Spelled out rather than taken from `@tagName`, because these strings
    /// are the operator-facing contract a gateway's router matches on: a
    /// rename of a variant for internal clarity must not silently become a
    /// protocol change that stops routing somebody's traffic.
    pub fn wireValue(self: RequestClass) []const u8 {
        return switch (self) {
            .main => "main",
            .subagent => "subagent",
            .compaction => "compaction",
            .auxiliary => "auxiliary",
        };
    }
};

/// The class a conversation turn belongs to, given the runtime depth that is
/// issuing it.
///
/// The agent loop is shared by the main conversation and every subagent, so
/// depth is the only thing that separates them -- the same signal the loop
/// already uses for every other "is this the main conversation" decision. It
/// lives here rather than inline at the one call site so the rule itself has a
/// test, and so a second caller cannot invent a different answer.
pub fn classForDepth(depth: u8) RequestClass {
    return if (depth == 0) .main else .subagent;
}

/// Whether `base_url` is Anthropic's own API rather than a proxy, a gateway or
/// a third-party provider.
///
/// Strict on purpose, since every "maybe" answers in the direction of sending
/// a header to somebody who did not ask for it:
///   * the scheme must be `https` (a cleartext hop to that host is not the
///     direct API, whatever the hostname says);
///   * the authority must not carry userinfo -- `https://api.anthropic.com@
///     proxy.example/` has host `proxy.example`, and refusing the shape
///     outright is safer than re-deriving the URL parser's split here;
///   * the host must equal `api.anthropic.com`, case-insensitively, with no
///     subdomain and no trailing dot;
///   * an explicit port is allowed only when it is `443`.
pub fn directAnthropicEndpoint(base_url: []const u8) bool {
    const scheme = "https://";
    if (!std.ascii.startsWithIgnoreCase(base_url, scheme)) return false;
    const rest = base_url[scheme.len..];

    // The authority ends at the first path, query or fragment delimiter.
    var authority = rest;
    for (rest, 0..) |c, i| {
        if (c == '/' or c == '?' or c == '#') {
            authority = rest[0..i];
            break;
        }
    }

    if (std.mem.indexOfScalar(u8, authority, '@') != null) return false;

    var host = authority;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        const port = authority[colon + 1 ..];
        if (!std.mem.eql(u8, port, "443")) return false;
    }

    return std.ascii.eqlIgnoreCase(host, anthropic_api_host);
}

/// Whether the gateway hint headers may ride on a request going to `base_url`.
///
/// `CLAUDE_CODE_GATEWAY_HINT_HEADERS` overrides the endpoint default in both
/// directions; a value that is neither affirmative nor negative (`maybe`, a
/// typo) is not an instruction, so the endpoint default stands -- the same
/// reading every other tri-state switch in the tree gives an unrecognised
/// value.
pub fn headersEnabled(base_url: []const u8) bool {
    const raw = env.getenv(HINT_HEADERS_ENV);
    if (env.isTruthy(raw)) return true;
    if (env.isDefinedFalsy(raw)) return false;
    return directAnthropicEndpoint(base_url);
}

const testing = std.testing;

test "wireValue spells the documented vocabulary" {
    try testing.expectEqualStrings("main", RequestClass.main.wireValue());
    try testing.expectEqualStrings("subagent", RequestClass.subagent.wireValue());
    try testing.expectEqualStrings("compaction", RequestClass.compaction.wireValue());
    try testing.expectEqualStrings("auxiliary", RequestClass.auxiliary.wireValue());
}

test "wireValue is printable ASCII for every class" {
    // "Every value is printable ASCII" -- a header value with a control byte
    // in it is a malformed request, not a mislabelled one.
    inline for (@typeInfo(RequestClass).@"enum".field_values) |v| {
        const value = @as(RequestClass, @fromBackingInt(@intCast(v))).wireValue();
        try testing.expect(value.len > 0);
        for (value) |c| try testing.expect(std.ascii.isPrint(c));
    }
}

test "classForDepth: only the root runtime is the main conversation" {
    try testing.expectEqual(RequestClass.main, classForDepth(0));
    try testing.expectEqual(RequestClass.subagent, classForDepth(1));
    try testing.expectEqual(RequestClass.subagent, classForDepth(3));
    try testing.expectEqual(RequestClass.subagent, classForDepth(255));
}

test "directAnthropicEndpoint accepts the real API, with or without a trailing path" {
    try testing.expect(directAnthropicEndpoint("https://api.anthropic.com"));
    try testing.expect(directAnthropicEndpoint("https://api.anthropic.com/"));
    try testing.expect(directAnthropicEndpoint("https://API.Anthropic.COM"));
    try testing.expect(directAnthropicEndpoint("https://api.anthropic.com:443"));
    try testing.expect(directAnthropicEndpoint("https://api.anthropic.com/v1"));
}

test "directAnthropicEndpoint refuses anything that is not the direct API" {
    // A loopback mock, a proxy, a gateway: the custom-base-URL case.
    try testing.expect(!directAnthropicEndpoint("http://127.0.0.1:8080"));
    try testing.expect(!directAnthropicEndpoint("https://gateway.example.com"));
    // Cleartext to the right hostname is not the direct API.
    try testing.expect(!directAnthropicEndpoint("http://api.anthropic.com"));
    // Subdomain and suffix lookalikes.
    try testing.expect(!directAnthropicEndpoint("https://evil.api.anthropic.com"));
    try testing.expect(!directAnthropicEndpoint("https://api.anthropic.com.evil.test"));
    try testing.expect(!directAnthropicEndpoint("https://api.anthropic.com."));
    // Userinfo that makes the host something else entirely.
    try testing.expect(!directAnthropicEndpoint("https://api.anthropic.com@proxy.example"));
    // A non-443 port is a local interception, not the API.
    try testing.expect(!directAnthropicEndpoint("https://api.anthropic.com:8443"));
    try testing.expect(!directAnthropicEndpoint(""));
}

test "headersEnabled is off for a custom base URL and on for the direct API" {
    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expect(!headersEnabled("http://127.0.0.1:4010"));
    try testing.expect(headersEnabled("https://api.anthropic.com"));
}

test "headersEnabled: the variable overrides the endpoint default both ways" {
    env.clearOverrides();
    defer env.clearOverrides();

    try env.setOverride(HINT_HEADERS_ENV, "1");
    try testing.expect(headersEnabled("http://127.0.0.1:4010"));
    try testing.expect(headersEnabled("https://api.anthropic.com"));

    // "Set to 0 to stop sending them on every connection, including a direct
    // connection to the Anthropic API, where Claude Code sends them by
    // default."
    try env.setOverride(HINT_HEADERS_ENV, "0");
    try testing.expect(!headersEnabled("http://127.0.0.1:4010"));
    try testing.expect(!headersEnabled("https://api.anthropic.com"));
}

test "headersEnabled: an unrecognised value leaves the endpoint default in charge" {
    env.clearOverrides();
    defer env.clearOverrides();

    try env.setOverride(HINT_HEADERS_ENV, "maybe");
    try testing.expect(!headersEnabled("http://127.0.0.1:4010"));
    try testing.expect(headersEnabled("https://api.anthropic.com"));
}
