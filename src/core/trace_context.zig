//! W3C trace context: the one place that mints this run's trace id and the
//! span ids hanging off it, and the one place that decides whether that
//! context may leave the process.
//!
//! Three seams hand the same trace context out, and each of them is a
//! different kind of outgoing channel:
//!
//!   * the `traceparent` header on a model request (`providers/anthropic.zig`);
//!   * `TRACEPARENT` in a Bash tool child's environment (`tools/shell.zig`);
//!   * `TRACEPARENT` in a hook command's environment (`core/hooks.zig`).
//!
//! Per monitoring-usage.md, "Traces (beta)": "When tracing is active, Bash and
//! PowerShell subprocesses automatically inherit a `TRACEPARENT` environment
//! variable containing the W3C trace context of the active tool execution
//! span", and "When tracing is active and Claude Code is connected directly to
//! the Anthropic API, each model request carries a W3C `traceparent` header".
//! A build script can only attach its spans to the session's trace if the
//! value actually arrives, which is why this is a module and not three
//! open-coded `std.fmt` calls: three spellings of a 55-byte string is three
//! chances to emit a context that parses on one channel and not another.
//!
//! ## Two gates, in this order
//!
//! **Is tracing on at all?** `tracingEnabled`. "Tracing is off by default. To
//! enable it, set both `CLAUDE_CODE_ENABLE_TELEMETRY=1` and
//! `CLAUDE_CODE_ENHANCED_TELEMETRY_BETA=1`, then set `OTEL_TRACES_EXPORTER` to
//! choose where spans are sent." All three, because a trace id with no
//! exporter behind it is a correlation handle nobody can resolve: it tells a
//! proxy that these requests belong together and buys the operator nothing.
//! `OTEL_TRACES_EXPORTER=none` is documented as the off switch, so a value
//! whose every comma-separated entry is `none` does not count as an exporter.
//!
//! **May the context leave the process?** `propagationEnabled`. "By default,
//! the `traceparent` header on model and HTTP MCP requests is sent only when
//! `ANTHROPIC_BASE_URL` is unset or points at the Anthropic API, since some
//! proxies reject unrecognized headers. The subprocess `TRACEPARENT` variable
//! is controlled by the same switch for consistency. If you run Claude Code
//! through a custom `ANTHROPIC_BASE_URL` proxy and want trace context
//! propagated, set `CLAUDE_CODE_PROPAGATE_TRACEPARENT=1`."
//!
//! The endpoint arm is `gateway_hints.directAnthropicEndpoint`, read-only and
//! unchanged: it is already exactly the predicate "is this a direct connection
//! to Anthropic's own Messages API", and the gateway hint headers answer the
//! same default-off question about the same endpoint. Two predicates for one
//! question would drift, and the half that drifted would be the half that
//! leaks -- "The header is not sent to third-party providers" is the rule a
//! second copy would eventually break.
//!
//! So the default is NOT "the variable is unset": an unset variable on a
//! custom base URL means no propagation, and
//! `CLAUDE_CODE_PROPAGATE_TRACEPARENT=0` stops it on a direct connection too.
//! The parity scenario `traceparent-header-is-absent-on-a-custom-base-url-by-default`
//! pins the default arm against exactly that regression.
//!
//! ## What the ids are
//!
//! `00-<32 hex trace id>-<16 hex span id>-01`, the W3C version-0 form. The
//! trace id is minted once per process, lazily, and the span id is minted per
//! outgoing context, so each request and each subprocess gets its own parent
//! span under one trace -- which is the shape the documented hierarchy
//! describes (`claude_code.llm_request`, `claude_code.tool.execution` and
//! `claude_code.hook` are siblings under one root).
//!
//! zcode has no span EMITTER yet (`core/otel.zig` and `core/otel_export.zig`
//! are metrics-only), so the ids here are not yet also written to a span
//! exporter, and one process is one trace rather than one per
//! `claude_code.interaction` root span. Both are honest about what zcode
//! knows: a child handed this context parents its spans under a trace whose
//! other end is whatever the operator's proxy records. The per-interaction
//! root belongs with the interaction span that creates it.
//!
//! Ids come from `core/rng.zig`'s secure source, like every other
//! correlation handle in the tree (`x-client-request-id`). A guessable trace
//! id would let anyone who can reach the collector join a trace they were
//! never given, which is the same reason session ids are not counters. The
//! all-zero id is invalid per the spec, so a draw of all zeroes is nudged
//! rather than emitted.
//!
//! Storage is fixed module buffers, not allocations: the values live for the
//! whole process, and a never-freed heap string is indistinguishable from a
//! leak to the test allocator.
//!
//! ## Not yet propagated
//!
//! "Outbound HTTP MCP requests carry `traceparent` the same way." zcode's HTTP
//! MCP transport does not call in here yet, so that fourth channel is still
//! silent. It is a missing CALLER, not a missing decision: `traceparentFor`
//! takes the endpoint it would need, and the gate it would ask is the one
//! above.

const std = @import("std");
const comptime_str = @import("comptime_str.zig");
const env = @import("env.zig");
const gateway_hints = @import("gateway_hints.zig");
const otel_export = @import("otel_export.zig");
const rng = @import("rng.zig");
const rt = @import("zcode_runtime");

/// The only `traceparent` version this mints and the only one the format
/// below describes. A future version is a different grammar, not a different
/// number.
pub const VERSION = "00";

/// Trace flags: `01` is "sampled". zcode has no sampler -- a context it
/// propagates at all is one it is asking the far side to record, so the
/// unsampled form would tell a collector to drop the very spans the operator
/// turned tracing on to see.
pub const SAMPLED_FLAGS = "01";

pub const TRACE_ID_HEX_LEN = 32;
pub const SPAN_ID_HEX_LEN = 16;

/// `00-<32>-<16>-01` = 55 bytes. Spelled as a sum so a change to either id
/// width cannot leave a buffer one byte short.
pub const TRACEPARENT_LEN =
    VERSION.len + 1 + TRACE_ID_HEX_LEN + 1 + SPAN_ID_HEX_LEN + 1 + SAMPLED_FLAGS.len;

/// The name a subprocess reads it under (Bash tool children, hook commands).
pub const ENV_NAME = "TRACEPARENT";

/// The name a request carries it under. Lowercase, as the W3C spec spells it.
pub const HEADER_NAME = "traceparent";

/// The operator opt-in for a custom base URL, and the opt-OUT for a direct
/// connection.
pub const PROPAGATE_ENV = "CLAUDE_CODE_PROPAGATE_TRACEPARENT";

/// The documented "turn telemetry on" switch. `otel_export` is what actually
/// reads it (and zcode's own `ZCODE_ENABLE_TELEMETRY` alongside it); the name
/// is spelled here only so the test helpers below can pin it.
pub const TELEMETRY_ENV = "CLAUDE_CODE_ENABLE_TELEMETRY";

/// "Enable span tracing (required). `ENABLE_ENHANCED_TELEMETRY_BETA` is also
/// accepted" (monitoring-usage, Traces (beta)). Both spellings, because a
/// fleet that rolled out the short one is as opted-in as one that rolled out
/// the long one.
pub const ENHANCED_BETA_ENV = "CLAUDE_CODE_ENHANCED_TELEMETRY_BETA";
pub const ENHANCED_BETA_ENV_ALIAS = "ENABLE_ENHANCED_TELEMETRY_BETA";

/// "Traces exporter types, comma-separated. Use `none` to disable."
pub const TRACES_EXPORTER_ENV = "OTEL_TRACES_EXPORTER";

// --- The gates --------------------------------------------------------

/// Whether a traces exporter is configured: `OTEL_TRACES_EXPORTER` names at
/// least one entry that is not `none`.
///
/// Comma-separated per the docs, so `otlp,none` is an exporter and `none` (or
/// `none,none`, or an empty value) is not.
fn tracesExporterConfigured() bool {
    const raw = env.getenv(TRACES_EXPORTER_ENV) orelse return false;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const token = std.mem.trim(u8, part, " \t\r\n");
        if (token.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(token, "none")) continue;
        return true;
    }
    return false;
}

/// Whether span tracing is on for this process: the telemetry switch, the
/// enhanced-telemetry beta switch, and a traces exporter, all three.
///
/// The telemetry arm reuses `otel_export.telemetryEnabledByEnv`, which is the
/// tree's existing answer to "did the operator turn telemetry on" and accepts
/// zcode's own `ZCODE_ENABLE_TELEMETRY` alongside the documented
/// `CLAUDE_CODE_ENABLE_TELEMETRY`. One gate, so turning telemetry off cannot
/// leave tracing on behind it.
pub fn tracingEnabled() bool {
    if (!otel_export.telemetryEnabledByEnv()) return false;
    if (!env.isEnvTruthy(ENHANCED_BETA_ENV) and !env.isEnvTruthy(ENHANCED_BETA_ENV_ALIAS)) return false;
    return tracesExporterConfigured();
}

/// Whether this run's trace context may be propagated to `base_url` and to
/// the subprocesses of a session talking to it.
///
/// Tracing first: there is no context worth propagating when no exporter will
/// ever resolve it. Then the explicit switch in both directions, and only then
/// the endpoint default.
pub fn propagationEnabled(base_url: []const u8) bool {
    if (!tracingEnabled()) return false;
    const raw = env.getenv(PROPAGATE_ENV);
    if (env.isTruthy(raw)) return true;
    if (env.isDefinedFalsy(raw)) return false;
    return gateway_hints.directAnthropicEndpoint(base_url);
}

/// `propagationEnabled` for the seams that have no provider adapter in hand:
/// the Bash tool and the hook runners, which are handed a command and a
/// directory and know nothing about the model endpoint.
///
/// Evaluates a private snapshot of the endpoint, not the module storage: a
/// Bash tool call and a subagent's adapter construction run on different
/// threads, and a URL spliced from two installs is not an input a disclosure
/// decision may be made on. Same discipline as `core/otel.zig`'s session id.
pub fn propagationEnabledForSession() bool {
    var buf: [endpoint_buf.len]u8 = undefined;
    return propagationEnabled(endpointSnapshot(&buf));
}

// --- The model endpoint this session talks to -------------------------

/// Guards every piece of process-wide state in this file -- the endpoint and
/// the trace id. One mutex rather than two: neither is contended (an install
/// at startup, a mint per outgoing context), and a second lock is a second
/// lock order.
var state_mutex: std.Io.Mutex = .init;

var endpoint_buf: [1024]u8 = undefined;
var endpoint_len: usize = 0;

/// Record the Messages endpoint this session is actually using, so the
/// subprocess seams can ask the same endpoint question the header seam asks.
///
/// Called from `providers/anthropic.zig`'s `create`, which is where the
/// default (`https://api.anthropic.com`) has already been substituted for an
/// absent `ANTHROPIC_BASE_URL` -- the one place that knows the resolved URL
/// rather than the configured one. A second install replaces the first: a
/// session talks to one endpoint at a time, and a subagent's adapter resolves
/// the same URL as the main one.
///
/// Only the Anthropic adapter installs. On an OpenAI-shaped, Gemini or local
/// endpoint there is no direct Anthropic connection to default to, and "The
/// header is not sent to third-party providers" -- so leaving the endpoint
/// uninstalled is the correct answer for those sessions, not a gap. An
/// over-long URL records nothing for the same reason: a truncated host must
/// never be the input to a disclosure decision.
pub fn installEndpoint(base_url: []const u8) void {
    if (base_url.len == 0 or base_url.len > endpoint_buf.len) return;
    state_mutex.lockUncancelable(rt.io);
    defer state_mutex.unlock(rt.io);
    @memcpy(endpoint_buf[0..base_url.len], base_url);
    endpoint_len = base_url.len;
}

/// Copy the endpoint into caller-owned storage, so whoever walks it walks a
/// private snapshot no `installEndpoint` can move under them. `""` when none
/// was installed -- which `directAnthropicEndpoint` reads as "not a direct
/// connection", so the default arm stays closed until something resolved an
/// endpoint.
pub fn endpointSnapshot(buf: *[endpoint_buf.len]u8) []const u8 {
    state_mutex.lockUncancelable(rt.io);
    defer state_mutex.unlock(rt.io);
    const n = endpoint_len;
    @memcpy(buf[0..n], endpoint_buf[0..n]);
    return buf[0..n];
}

// --- The ids ----------------------------------------------------------

var trace_id_buf: [TRACE_ID_HEX_LEN]u8 = undefined;
var trace_id_ready: bool = false;

/// This process's trace id, minted on first use.
///
/// Borrows module storage: the bytes are written once and never rewritten, so
/// the slice is valid for the rest of the process. The mutex is for the first
/// call only -- async hooks and the Bash tool run on their own threads, and
/// two of them racing in here must not produce two different traces.
/// `lockUncancelable`, not `lock`: a cancelled lock would leave the `defer`
/// unlocking a mutex it never held, which `std.Io.Mutex.unlock` calls
/// `unreachable` on, and minting an id is not a cancellation point worth
/// having.
pub fn traceId() []const u8 {
    state_mutex.lockUncancelable(rt.io);
    defer state_mutex.unlock(rt.io);
    if (!trace_id_ready) {
        randomIdHex(&trace_id_buf);
        trace_id_ready = true;
    }
    return trace_id_buf[0..];
}

/// A fresh span id, for the one outgoing context about to be handed out.
pub fn newSpanId(buf: *[SPAN_ID_HEX_LEN]u8) []const u8 {
    randomIdHex(buf);
    return buf[0..];
}

/// Write `00-<trace id>-<span id>-01` into `buf`.
///
/// Takes both ids so the format has a test that does not depend on the RNG:
/// the string a proxy has to parse is pinned by value, not by shape.
pub fn formatTraceparent(
    buf: *[TRACEPARENT_LEN]u8,
    trace_id_hex: []const u8,
    span_id_hex: []const u8,
) []const u8 {
    std.debug.assert(trace_id_hex.len == TRACE_ID_HEX_LEN);
    std.debug.assert(span_id_hex.len == SPAN_ID_HEX_LEN);
    return std.fmt.bufPrint(buf, "{s}-{s}-{s}-{s}", .{
        VERSION,
        trace_id_hex,
        span_id_hex,
        SAMPLED_FLAGS,
    }) catch unreachable;
}

/// This process's trace id with a fresh span id: the context one outgoing
/// request or one spawned child gets.
pub fn newTraceparent(buf: *[TRACEPARENT_LEN]u8) []const u8 {
    var span: [SPAN_ID_HEX_LEN]u8 = undefined;
    return formatTraceparent(buf, traceId(), newSpanId(&span));
}

/// The context for a request to `base_url`, or null when propagation is off
/// for it. The caller owns `buf`; nothing is allocated.
pub fn traceparentFor(base_url: []const u8, buf: *[TRACEPARENT_LEN]u8) ?[]const u8 {
    if (!propagationEnabled(base_url)) return null;
    return newTraceparent(buf);
}

/// Put `TRACEPARENT` on a child env map when propagation is on for this
/// session, and do nothing when it is not.
///
/// The one obvious thing for a spawn site to call, for the same reason
/// `env.putSubprocessMarker` is: a variable scripts branch on is worse when it
/// reaches one spawn path and not another. It overwrites whatever was
/// inherited or configured under that name -- the value describes the span
/// this child's work hangs off, so a stale ambient `TRACEPARENT` from CI must
/// not survive into it, and `config_parse.isPrivilegedEnvFamily` lists the
/// name so a repo-supplied settings `env` block cannot supply one either.
///
/// When propagation is OFF the inherited name is left alone rather than
/// removed: `buildSandboxedEnvMap` and the settings layers already decide what
/// a child inherits, and a tracing-disabled zcode has no opinion about a
/// variable its operator set for something else.
pub fn putSubprocessTraceparent(map: *std.process.Environ.Map) std.mem.Allocator.Error!void {
    if (!propagationEnabledForSession()) return;
    var buf: [TRACEPARENT_LEN]u8 = undefined;
    return map.put(ENV_NAME, newTraceparent(&buf));
}

/// Lowercase hex of `dst.len / 2` random bytes, never all zeroes.
///
/// The spec makes an all-zero trace id and an all-zero span id invalid, and a
/// collector is entitled to drop a context carrying one. The odds are
/// astronomical, but "astronomically rare invalid output" is still a bug a
/// one-line guard removes.
fn randomIdHex(dst: []u8) void {
    std.debug.assert(dst.len % 2 == 0);
    std.debug.assert(dst.len / 2 <= 16);
    var raw: [16]u8 = @splat(0);
    const n = dst.len / 2;
    rng.secureBytes(raw[0..n]);
    var all_zero = true;
    for (raw[0..n]) |b| {
        if (b != 0) {
            all_zero = false;
            break;
        }
    }
    if (all_zero) raw[n - 1] = 1;
    const hex = "0123456789abcdef";
    for (raw[0..n], 0..) |b, i| {
        dst[i * 2] = hex[b >> 4];
        dst[i * 2 + 1] = hex[b & 0x0f];
    }
}

/// Drop the process-wide state so a test can assert on a fresh one. Test-only:
/// nothing in a running session re-mints a trace id or forgets its endpoint.
pub fn resetForTest() void {
    state_mutex.lockUncancelable(rt.io);
    defer state_mutex.unlock(rt.io);
    trace_id_ready = false;
    endpoint_len = 0;
}

/// Turn every documented tracing precondition on. Test-only, and `pub` so the
/// three reader seams (`providers/anthropic.zig`, `tools/shell.zig`,
/// `core/hooks.zig`) assert against the same switches this file gates on
/// rather than each re-spelling the variable names. The caller clears the
/// overrides afterwards (`env.clearOverrides`).
pub fn enableTracingForTest() !void {
    try env.setOverride(TELEMETRY_ENV, "1");
    try env.setOverride(ENHANCED_BETA_ENV, "1");
    try env.setOverride(TRACES_EXPORTER_ENV, "otlp");
}

/// Pin every tracing precondition to a value that is neither truthy nor
/// falsy, so a test asserting the OFF arm says something about the code and
/// not about whether the machine running it happens to export
/// `CLAUDE_CODE_ENABLE_TELEMETRY`. Test-only.
pub fn disableTracingForTest() !void {
    for ([_][]const u8{
        TELEMETRY_ENV,
        "ZCODE_ENABLE_TELEMETRY",
        ENHANCED_BETA_ENV,
        ENHANCED_BETA_ENV_ALIAS,
        TRACES_EXPORTER_ENV,
        PROPAGATE_ENV,
    }) |name| {
        try env.setOverride(name, "");
    }
}

const testing = std.testing;

test "formatTraceparent spells the W3C version-0 form" {
    var buf: [TRACEPARENT_LEN]u8 = undefined;
    const out = formatTraceparent(
        &buf,
        "0af7651916cd43dd8448eb211c80319c",
        "b7ad6b7169203331",
    );
    try testing.expectEqualStrings(
        "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
        out,
    );
    try testing.expectEqual(@as(usize, 55), out.len);
}

test "newTraceparent keeps one trace id and mints a new span id each time" {
    resetForTest();
    defer resetForTest();

    var a_buf: [TRACEPARENT_LEN]u8 = undefined;
    var b_buf: [TRACEPARENT_LEN]u8 = undefined;
    const a = newTraceparent(&a_buf);
    const b = newTraceparent(&b_buf);

    // `00-` version prefix and the dash structure.
    try testing.expect(std.mem.startsWith(u8, a, "00-"));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, a, "-"));
    try testing.expectEqual(TRACEPARENT_LEN, a.len);

    const trace_a = a[3 .. 3 + TRACE_ID_HEX_LEN];
    const trace_b = b[3 .. 3 + TRACE_ID_HEX_LEN];
    try testing.expectEqualStrings(trace_a, trace_b);

    const span_a = a[4 + TRACE_ID_HEX_LEN ..][0..SPAN_ID_HEX_LEN];
    const span_b = b[4 + TRACE_ID_HEX_LEN ..][0..SPAN_ID_HEX_LEN];
    try testing.expect(!std.mem.eql(u8, span_a, span_b));

    for (a[3..]) |c| try testing.expect(c == '-' or std.ascii.isHex(c));
    try testing.expectEqualStrings("01", a[a.len - 2 ..]);
}

test "trace ids and span ids are never all zero" {
    resetForTest();
    defer resetForTest();
    var trace: [TRACE_ID_HEX_LEN]u8 = undefined;
    randomIdHex(&trace);
    try testing.expect(!std.mem.allEqual(u8, &trace, '0'));
    var span: [SPAN_ID_HEX_LEN]u8 = undefined;
    randomIdHex(&span);
    try testing.expect(!std.mem.allEqual(u8, &span, '0'));
}

test "tracingEnabled needs telemetry, the beta switch and an exporter" {
    env.clearOverrides();
    defer env.clearOverrides();
    try disableTracingForTest();

    try testing.expect(!tracingEnabled());

    try env.setOverride(TELEMETRY_ENV, "1");
    try testing.expect(!tracingEnabled());

    try env.setOverride(ENHANCED_BETA_ENV, "1");
    try testing.expect(!tracingEnabled());

    try env.setOverride(TRACES_EXPORTER_ENV, "otlp");
    try testing.expect(tracingEnabled());

    // "Use `none` to disable."
    try env.setOverride(TRACES_EXPORTER_ENV, "none");
    try testing.expect(!tracingEnabled());
    try env.setOverride(TRACES_EXPORTER_ENV, "none,otlp");
    try testing.expect(tracingEnabled());
    try env.setOverride(TRACES_EXPORTER_ENV, "");
    try testing.expect(!tracingEnabled());
}

test "tracingEnabled accepts the short enhanced-telemetry spelling" {
    env.clearOverrides();
    defer env.clearOverrides();
    try disableTracingForTest();
    try env.setOverride(TELEMETRY_ENV, "1");
    try env.setOverride(TRACES_EXPORTER_ENV, "otlp");
    try env.setOverride(ENHANCED_BETA_ENV_ALIAS, "1");
    try testing.expect(tracingEnabled());
}

test "propagation is off on a custom base URL by default and on with the opt-in" {
    env.clearOverrides();
    defer env.clearOverrides();
    try enableTracingForTest();

    const proxy = "https://gateway.internal.example/anthropic";
    try testing.expect(!propagationEnabled(proxy));

    try env.setOverride(PROPAGATE_ENV, "1");
    try testing.expect(propagationEnabled(proxy));
}

test "propagation is on by default for the direct Anthropic API, and off when refused" {
    env.clearOverrides();
    defer env.clearOverrides();
    try enableTracingForTest();

    try testing.expect(propagationEnabled("https://api.anthropic.com"));

    // "0 stops it on every connection" is the same reading every other
    // tri-state switch in the tree gives.
    try env.setOverride(PROPAGATE_ENV, "0");
    try testing.expect(!propagationEnabled("https://api.anthropic.com"));

    // An unrecognised word is not an instruction: the endpoint default stands.
    try env.setOverride(PROPAGATE_ENV, "maybe");
    try testing.expect(propagationEnabled("https://api.anthropic.com"));
}

test "no propagation while tracing is off, even with the opt-in set" {
    env.clearOverrides();
    defer env.clearOverrides();
    try disableTracingForTest();
    try env.setOverride(PROPAGATE_ENV, "1");
    try testing.expect(!propagationEnabled("https://api.anthropic.com"));
    try testing.expect(!propagationEnabledForSession());
}

test "the session endpoint defaults closed until an adapter resolved one" {
    resetForTest();
    defer resetForTest();
    env.clearOverrides();
    defer env.clearOverrides();
    try enableTracingForTest();

    var buf: [endpoint_buf.len]u8 = undefined;
    try testing.expectEqualStrings("", endpointSnapshot(&buf));
    try testing.expect(!propagationEnabledForSession());

    installEndpoint("https://api.anthropic.com");
    try testing.expectEqualStrings("https://api.anthropic.com", endpointSnapshot(&buf));
    try testing.expect(propagationEnabledForSession());

    installEndpoint("https://gateway.internal.example");
    try testing.expect(!propagationEnabledForSession());
}

test "installEndpoint refuses an over-long URL rather than truncating a host" {
    resetForTest();
    defer resetForTest();
    const long = "https://api.anthropic.com/" ++ comptime_str.repeat("x", 2048);
    installEndpoint(long);
    var buf: [endpoint_buf.len]u8 = undefined;
    try testing.expectEqualStrings("", endpointSnapshot(&buf));
}

test "putSubprocessTraceparent puts the variable only when propagation is on" {
    resetForTest();
    defer resetForTest();
    env.clearOverrides();
    defer env.clearOverrides();
    try disableTracingForTest();

    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();

    // Tracing off: nothing put, and an inherited value left alone.
    try map.put(ENV_NAME, "00-inherited-from-ci");
    try putSubprocessTraceparent(&map);
    try testing.expectEqualStrings("00-inherited-from-ci", map.get(ENV_NAME).?);

    try enableTracingForTest();
    try env.setOverride(PROPAGATE_ENV, "1");
    try putSubprocessTraceparent(&map);
    const value = map.get(ENV_NAME).?;
    try testing.expectEqual(TRACEPARENT_LEN, value.len);
    try testing.expect(std.mem.startsWith(u8, value, "00-"));
    try testing.expect(std.mem.endsWith(u8, value, "-01"));
}

test "traceparentFor answers null on the arm that may not be propagated to" {
    env.clearOverrides();
    defer env.clearOverrides();
    try enableTracingForTest();

    var buf: [TRACEPARENT_LEN]u8 = undefined;
    try testing.expect(traceparentFor("http://127.0.0.1:4010", &buf) == null);
    try testing.expect(traceparentFor("https://api.anthropic.com", &buf) != null);
}
