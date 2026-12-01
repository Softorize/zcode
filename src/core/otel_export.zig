//! Configurable OTLP push exporter (analytics-03 / phase-16.18).
//!
//! Reference: claude-code-main `instrumentation.ts:121` wires the OTEL
//! exporter from the standard `OTEL_EXPORTER_OTLP_*` environment
//! variables and periodically pushes metrics to a remote collector.
//!
//! Our pull-based `/otel` endpoint (remote_daemon.zig) and the
//! `renderOtlpJson` renderer (core/otel.zig) already exist; this module
//! adds the missing PUSH side: read the env config, POST the rendered
//! OTLP JSON to `<endpoint>/v1/metrics`, and optionally run a background
//! flush loop.
//!
//! Design notes:
//!   - Pushing metrics to an arbitrary remote is opt-in: the loop only
//!     runs when the endpoint env var is set AND `cloud_telemetry_opt_in`
//!     is true. A misconfigured collector cannot silently exfiltrate
//!     telemetry.
//!   - The actual POST is routed through `providers/common.callHttpJson`,
//!     which already runs every URL through the central egress chokepoint
//!     (core/egress.zig). So the endpoint must pass the egress allowlist /
//!     SSRF guard just like any provider call.
//!   - Only `http/json` protocol is supported initially -- our renderer
//!     emits OTLP JSON and that is the simplest interoperable path.
//!   - `exportOnce` takes an injectable transport function so the request
//!     construction (endpoint, headers, body) is testable without a live
//!     network round-trip. Production callers pass `defaultTransport`.

const std = @import("std");
const env_mod = @import("env.zig");
const otel = @import("otel.zig");
const http_common = @import("../providers/common.zig");
const clock = @import("clock.zig");

/// Default flush interval when `OTEL_METRIC_EXPORT_INTERVAL` is unset (ms).
pub const DEFAULT_EXPORT_INTERVAL_MS: u64 = 60_000;

/// Smallest interval the push loop will honor, in ms. Anything below it --
/// `0` above all -- falls back to `DEFAULT_EXPORT_INTERVAL_MS`.
///
/// One second is the floor because the loop cannot usefully go faster than
/// that: it polls its stop flag in `SLEEP_SLICE_MS` (250 ms) slices, so a
/// sub-second interval is already below the loop's own granularity, and every
/// iteration snapshots the metrics, renders an OTLP document and SPAWNS A
/// CURL (`defaultTransport` -> the HTTP chokepoint). `OTEL_METRIC_EXPORT_INTERVAL=0`
/// used to parse cleanly to zero, which made the inner sleep guard false on
/// entry, so nothing slept and `exportOnce` ran back-to-back for the life of
/// the process -- a pegged core and a flooded collector from one env var.
///
/// Note `0` is NOT the OTel way to turn the exporter off (that is
/// `OTEL_SDK_DISABLED` / `OTEL_METRICS_EXPORTER=none`, and `shouldPush`
/// already requires an endpoint plus consent), so treating it as "use the
/// default" is the reading that cannot surprise anyone.
pub const MIN_EXPORT_INTERVAL_MS: u64 = 1_000;

/// How long the loop sleeps between stop-flag polls.
const SLEEP_SLICE_MS: u64 = 250;

/// Per-request timeout for the one best-effort batch pushed on shutdown.
///
/// Separate from `DEFAULT_TIMEOUT_MS` because this one is on the process's
/// exit path: `main`'s `defer ... stopAndFlush()` joins the exporter thread,
/// so a collector that black-holes traffic made every invocation hang for the
/// full steady-state timeout before exiting. A shutdown flush is best-effort
/// by definition -- it gets a short window, not the full one.
pub const SHUTDOWN_TIMEOUT_MS: u32 = 500;

/// Default per-request timeout for a push, in ms.
pub const DEFAULT_TIMEOUT_MS: u32 = 5_000;

pub const Protocol = enum {
    http_json,

    pub fn fromEnv(value: []const u8) Protocol {
        // The reference accepts http/protobuf and grpc as well; we only
        // emit OTLP JSON so we map everything to http_json. An explicit
        // "http/json" obviously maps here too.
        _ = value;
        return .http_json;
    }
};

pub const Header = struct {
    key: []const u8,
    value: []const u8,
};

/// Parsed `OTEL_EXPORTER_OTLP_*` configuration. All owned slices are
/// allocated from the allocator passed to `parseFromEnvMap` and freed by
/// `deinit`.
pub const ExporterConfig = struct {
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    headers: []Header,
    protocol: Protocol,
    interval_ms: u64,

    pub fn deinit(self: *ExporterConfig) void {
        self.allocator.free(self.endpoint);
        for (self.headers) |h| {
            self.allocator.free(h.key);
            self.allocator.free(h.value);
        }
        self.allocator.free(self.headers);
    }

    /// The full metrics push URL: `<endpoint>/v1/metrics`, trimming a
    /// trailing slash on the endpoint so we never emit `//v1/metrics`.
    pub fn metricsUrl(self: *const ExporterConfig, allocator: std.mem.Allocator) ![]u8 {
        return buildMetricsUrl(allocator, self.endpoint);
    }
};

pub fn buildMetricsUrl(allocator: std.mem.Allocator, endpoint: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, endpoint, "/");
    return std.fmt.allocPrint(allocator, "{s}/v1/metrics", .{trimmed});
}

/// Parse the `OTEL_EXPORTER_OTLP_*` env vars from an explicit getter.
/// `getter` returns the raw value for a name, or null when unset. This
/// indirection lets tests inject values without touching the process
/// environment. Returns null when no endpoint is configured (the export
/// path is inert in that case).
pub fn parseFromGetter(
    allocator: std.mem.Allocator,
    getter: *const fn (name: []const u8) ?[]const u8,
) !?ExporterConfig {
    // Per the OTEL spec the metrics-specific override takes precedence
    // over the generic OTLP endpoint.
    const raw_endpoint = getter("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT") orelse
        getter("OTEL_EXPORTER_OTLP_ENDPOINT") orelse return null;
    const endpoint_trimmed = std.mem.trim(u8, raw_endpoint, " \t\r\n");
    if (endpoint_trimmed.len == 0) return null;

    const endpoint = try allocator.dupe(u8, endpoint_trimmed);
    errdefer allocator.free(endpoint);

    const headers_csv = getter("OTEL_EXPORTER_OTLP_METRICS_HEADERS") orelse
        getter("OTEL_EXPORTER_OTLP_HEADERS") orelse "";
    const headers = try parseHeadersCsv(allocator, headers_csv);
    errdefer freeHeaders(allocator, headers);

    const protocol = if (getter("OTEL_EXPORTER_OTLP_PROTOCOL")) |p|
        Protocol.fromEnv(std.mem.trim(u8, p, " \t\r\n"))
    else
        Protocol.http_json;

    const interval_ms = if (getter("OTEL_METRIC_EXPORT_INTERVAL")) |iv|
        parseIntervalMs(std.mem.trim(u8, iv, " \t\r\n"))
    else
        DEFAULT_EXPORT_INTERVAL_MS;

    return ExporterConfig{
        .allocator = allocator,
        .endpoint = endpoint,
        .headers = headers,
        .protocol = protocol,
        .interval_ms = interval_ms,
    };
}

/// Parse from the real process environment via core/env.zig.
pub fn parseFromEnv(allocator: std.mem.Allocator) !?ExporterConfig {
    return parseFromGetter(allocator, &env_mod.getenv);
}

fn parseIntervalMs(value: []const u8) u64 {
    if (value.len == 0) return DEFAULT_EXPORT_INTERVAL_MS;
    const parsed = std.fmt.parseInt(u64, value, 10) catch return DEFAULT_EXPORT_INTERVAL_MS;
    return clampIntervalMs(parsed);
}

/// Floor an interval at `MIN_EXPORT_INTERVAL_MS`, falling back to the default.
///
/// Applied both here and again in `loopMain`, deliberately: a future caller
/// that builds an `ExporterConfig` by hand (tests already do) must not be able
/// to produce a hot loop just by skipping the parser.
pub fn clampIntervalMs(interval_ms: u64) u64 {
    if (interval_ms < MIN_EXPORT_INTERVAL_MS) return DEFAULT_EXPORT_INTERVAL_MS;
    return interval_ms;
}

fn freeHeaders(allocator: std.mem.Allocator, headers: []Header) void {
    for (headers) |h| {
        allocator.free(h.key);
        allocator.free(h.value);
    }
    allocator.free(headers);
}

/// Parse the comma-separated `key=value` header list defined by the OTEL
/// spec, e.g. `api-key=secret,x-tenant=acme`. Whitespace around keys and
/// values is trimmed. Entries without an `=` or with an empty key are
/// skipped. The returned slice and its strings are owned by the caller.
pub fn parseHeadersCsv(allocator: std.mem.Allocator, csv: []const u8) ![]Header {
    var list = std.array_list.Managed(Header).init(allocator);
    errdefer {
        for (list.items) |h| {
            allocator.free(h.key);
            allocator.free(h.value);
        }
        list.deinit();
    }

    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw_pair| {
        const pair = std.mem.trim(u8, raw_pair, " \t\r\n");
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = std.mem.trim(u8, pair[0..eq], " \t\r\n");
        const value = std.mem.trim(u8, pair[eq + 1 ..], " \t\r\n");
        if (key.len == 0) continue;

        const owned_key = try allocator.dupe(u8, key);
        errdefer allocator.free(owned_key);
        const owned_value = try allocator.dupe(u8, value);
        try list.append(.{ .key = owned_key, .value = owned_value });
    }

    return list.toOwnedSlice();
}

/// A transport POSTs `body` (JSON) to `url` with the given `Header: value`
/// header lines (already formatted), returning the response body owned by
/// the allocator. The production transport is `defaultTransport`; tests
/// inject a capturing fake.
pub const Transport = *const fn (
    allocator: std.mem.Allocator,
    url: []const u8,
    headers: []const []const u8,
    body: []const u8,
    timeout_ms: u32,
) anyerror![]u8;

/// Production transport: POST through the central HTTP chokepoint, which
/// applies the egress allowlist / SSRF guard before any bytes leave.
pub fn defaultTransport(
    allocator: std.mem.Allocator,
    url: []const u8,
    headers: []const []const u8,
    body: []const u8,
    timeout_ms: u32,
) anyerror![]u8 {
    return http_common.callHttpJson(allocator, url, headers, body, timeout_ms);
}

/// Render the current global metrics as OTLP JSON and POST them once to
/// `<config.endpoint>/v1/metrics` using `transport`. Best-effort: any
/// transport error is returned to the caller, which decides whether to
/// log-and-continue (the push loop does).
pub fn exportOnce(
    allocator: std.mem.Allocator,
    config: *const ExporterConfig,
    transport: Transport,
) !void {
    _ = try exportBatch(allocator, config, transport, DEFAULT_TIMEOUT_MS, null);
}

/// `exportOnce` plus the two knobs the shutdown flush needs.
///
/// `timeout_ms` bounds the request. `skip_if`, when non-null, suppresses the
/// POST entirely if the freshly rendered body digests to the same value --
/// which is how the final flush avoids spending a whole timeout re-delivering
/// a batch the steady-state loop already sent. Returns the digest of the body
/// it considered, sent or skipped.
fn exportBatch(
    allocator: std.mem.Allocator,
    config: *const ExporterConfig,
    transport: Transport,
    timeout_ms: u32,
    skip_if: ?u64,
) !u64 {
    const body = try otel.renderOtlpJson(allocator);
    defer allocator.free(body);

    // The rendered document carries no timestamp (see otel.writeCounter /
    // writeGauge), so an identical digest really does mean "no counter moved".
    const digest = std.hash.Wyhash.hash(0, body);
    if (skip_if) |already_sent| {
        if (already_sent == digest) return digest;
    }

    const url = try config.metricsUrl(allocator);
    defer allocator.free(url);

    // Always send Content-Type plus any user-configured headers. Format
    // each as a `Key: value` line for the curl/http chokepoint.
    var header_lines = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (header_lines.items) |line| allocator.free(line);
        header_lines.deinit();
    }
    try header_lines.append(try allocator.dupe(u8, "Content-Type: application/json"));
    for (config.headers) |h| {
        const line = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ h.key, h.value });
        try header_lines.append(line);
    }

    const resp = try transport(allocator, url, header_lines.items, body, timeout_ms);
    allocator.free(resp);
    return digest;
}

/// Decide whether the background push loop should run. Requires both an
/// endpoint to be configured AND the user to have opted into cloud
/// telemetry. Mirrors the reference's opt-in gating so metrics are never
/// pushed to a remote without explicit consent.
pub fn isPushEnabled(config: ?*const ExporterConfig, cloud_telemetry_opt_in: bool) bool {
    const cfg = config orelse return false;
    if (cfg.endpoint.len == 0) return false;
    return cloud_telemetry_opt_in;
}

/// Standard "turn telemetry on" switch. `ZCODE_ENABLE_TELEMETRY` is ours;
/// `CLAUDE_CODE_ENABLE_TELEMETRY` is accepted so a fleet that already sets
/// the documented variable for its collector gets the same behaviour
/// without a second rollout.
pub fn telemetryEnabledByEnv() bool {
    return envTruthy("ZCODE_ENABLE_TELEMETRY") or envTruthy("CLAUDE_CODE_ENABLE_TELEMETRY");
}

fn envTruthy(name: []const u8) bool {
    const raw = env_mod.getenv(name) orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.mem.eql(u8, trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

/// Whether this process should run the push exporter.
///
/// An endpoint alone is not enough -- pushing telemetry to a remote needs
/// explicit consent, from either `cloud_telemetry_opt_in` in config or
/// the enable-telemetry environment switch. Without an endpoint the
/// exporter stays inert, which is the default.
///
/// This is the gate `main` uses. `isPushEnabled` remains the
/// config-only form.
pub fn shouldPush(
    config: ?*const ExporterConfig,
    cloud_telemetry_opt_in: bool,
    env_enabled: bool,
) bool {
    const cfg = config orelse return false;
    if (cfg.endpoint.len == 0) return false;
    return cloud_telemetry_opt_in or env_enabled;
}

// --- Background push loop --------------------------------------------
//
// Spawned only when isPushEnabled() returns true. Pushes one batch every
// `config.interval_ms`, polling a stop flag frequently so shutdown is
// responsive, and flushes one final batch on stop. The thread is
// joinable so a short one-shot run still pushes a final batch on exit.

pub const PushLoop = struct {
    config: *const ExporterConfig,
    transport: Transport,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn start(self: *PushLoop) void {
        if (self.thread != null) return;
        self.stop.store(false, .release);
        self.thread = std.Thread.spawn(.{}, loopMain, .{self}) catch null;
    }

    /// Signal stop, push a final batch, and join. Safe to call when the
    /// loop never started.
    pub fn stopAndFlush(self: *PushLoop) void {
        self.stop.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn loopMain(self: *PushLoop) void {
        const gpa = self.config.allocator;
        // Second, independent clamp (see `clampIntervalMs`). The inner guard
        // below is `slept < interval_ms`, which is FALSE ON ENTRY at zero --
        // so an unclamped zero meant no sleep at all and one render + one
        // curl per iteration, forever.
        const interval_ms = clampIntervalMs(self.config.interval_ms);
        var last_digest: ?u64 = null;
        while (!self.stop.load(.acquire)) {
            // Sleep in small slices so a stop request is honored within
            // ~250ms rather than waiting a full interval.
            var slept: u64 = 0;
            while (slept < interval_ms and !self.stop.load(.acquire)) {
                // `@max(1, ...)`: belt and braces, so the loop can never
                // iterate without sleeping even if the clamp above is ever
                // weakened.
                const slice_ms: u64 = @max(1, @min(SLEEP_SLICE_MS, interval_ms - slept));
                // std.Thread.sleep is gone in 0.17; core/clock.zig routes
                // via libc nanosleep. (This loop had never been started by
                // anything, so the dead call survived the migration.)
                clock.sleepNanos(slice_ms * std.time.ns_per_ms);
                slept += slice_ms;
            }
            if (self.stop.load(.acquire)) break;
            if (exportBatch(gpa, self.config, self.transport, DEFAULT_TIMEOUT_MS, null)) |digest| {
                last_digest = digest;
            } else |err| {
                std.log.warn("otel_export: push failed: {s}", .{@errorName(err)});
            }
        }
        // Final flush on shutdown so a short run still delivers a batch --
        // but bounded, because `main` joins this thread from a defer on the
        // way out: with a black-holed collector the full DEFAULT_TIMEOUT_MS
        // turned every invocation into a ~5s hang after its output was
        // already printed. A short timeout plus "skip it when no counter has
        // moved since the last push" keeps the one-shot delivery that matters
        // without gating exit on an unreachable remote. The thread is still
        // JOINED rather than abandoned past a deadline: it borrows
        // `self.config`, which the caller frees right after.
        if (exportBatch(gpa, self.config, self.transport, SHUTDOWN_TIMEOUT_MS, last_digest)) |_| {} else |err| {
            std.log.warn("otel_export: final push failed: {s}", .{@errorName(err)});
        }
    }
};

// --- Tests ------------------------------------------------------------

const testing = std.testing;

// A getter backed by a fixed map, for deterministic env parsing tests.
const TestEnv = struct {
    var pairs: []const [2][]const u8 = &.{};

    fn get(name: []const u8) ?[]const u8 {
        for (pairs) |p| {
            if (std.mem.eql(u8, p[0], name)) return p[1];
        }
        return null;
    }
};

test "shouldPush gates the exporter on an endpoint plus explicit consent" {
    // Regression: nothing in the tree ever started the push loop, so the
    // standard OTEL_EXPORTER_OTLP_ENDPOINT was inert for every CLI run.
    // main.zig starts it through this gate, which must stay closed
    // unless an endpoint AND consent are present.
    const pairs = [_][2][]const u8{
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "https://collector.example.com" },
    };
    TestEnv.pairs = &pairs;
    var cfg = (try parseFromGetter(testing.allocator, &TestEnv.get)).?;
    defer cfg.deinit();

    // No endpoint at all: inert regardless of consent.
    try testing.expect(!shouldPush(null, true, true));
    // Endpoint but no consent: still inert.
    try testing.expect(!shouldPush(&cfg, false, false));
    // Either form of consent is enough.
    try testing.expect(shouldPush(&cfg, true, false));
    try testing.expect(shouldPush(&cfg, false, true));
}

test "parseFromGetter returns null when no endpoint configured" {
    TestEnv.pairs = &.{};
    const cfg = try parseFromGetter(testing.allocator, &TestEnv.get);
    try testing.expect(cfg == null);
}

test "parseFromGetter reads endpoint and comma-separated headers" {
    const pairs = [_][2][]const u8{
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "https://collector.example.com" },
        .{ "OTEL_EXPORTER_OTLP_HEADERS", " api-key=secret , x-tenant = acme " },
        .{ "OTEL_METRIC_EXPORT_INTERVAL", "1500" },
    };
    TestEnv.pairs = &pairs;

    var cfg = (try parseFromGetter(testing.allocator, &TestEnv.get)).?;
    defer cfg.deinit();

    try testing.expectEqualStrings("https://collector.example.com", cfg.endpoint);
    try testing.expectEqual(@as(usize, 2), cfg.headers.len);
    try testing.expectEqualStrings("api-key", cfg.headers[0].key);
    try testing.expectEqualStrings("secret", cfg.headers[0].value);
    try testing.expectEqualStrings("x-tenant", cfg.headers[1].key);
    try testing.expectEqualStrings("acme", cfg.headers[1].value);
    try testing.expectEqual(@as(u64, 1500), cfg.interval_ms);
    try testing.expectEqual(Protocol.http_json, cfg.protocol);
}

test "metrics-specific endpoint overrides the generic OTLP endpoint" {
    const pairs = [_][2][]const u8{
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "https://generic.example.com" },
        .{ "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "https://metrics.example.com" },
    };
    TestEnv.pairs = &pairs;

    var cfg = (try parseFromGetter(testing.allocator, &TestEnv.get)).?;
    defer cfg.deinit();
    try testing.expectEqualStrings("https://metrics.example.com", cfg.endpoint);
    // No interval override -> default.
    try testing.expectEqual(DEFAULT_EXPORT_INTERVAL_MS, cfg.interval_ms);
}

test "parseHeadersCsv skips malformed entries" {
    const headers = try parseHeadersCsv(testing.allocator, "a=1,,no-equals,=novalue,b=2");
    defer freeHeaders(testing.allocator, headers);
    try testing.expectEqual(@as(usize, 2), headers.len);
    try testing.expectEqualStrings("a", headers[0].key);
    try testing.expectEqualStrings("1", headers[0].value);
    try testing.expectEqualStrings("b", headers[1].key);
    try testing.expectEqualStrings("2", headers[1].value);
}

test "buildMetricsUrl trims a trailing slash" {
    const a = try buildMetricsUrl(testing.allocator, "https://c.example.com");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("https://c.example.com/v1/metrics", a);

    const b = try buildMetricsUrl(testing.allocator, "https://c.example.com/");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("https://c.example.com/v1/metrics", b);
}

test "isPushEnabled requires endpoint and opt-in" {
    // No config -> disabled.
    try testing.expect(!isPushEnabled(null, true));

    var cfg = ExporterConfig{
        .allocator = testing.allocator,
        .endpoint = try testing.allocator.dupe(u8, "https://c.example.com"),
        .headers = try testing.allocator.alloc(Header, 0),
        .protocol = .http_json,
        .interval_ms = DEFAULT_EXPORT_INTERVAL_MS,
    };
    defer cfg.deinit();

    // Endpoint present but opt-out -> disabled.
    try testing.expect(!isPushEnabled(&cfg, false));
    // Endpoint present and opted-in -> enabled.
    try testing.expect(isPushEnabled(&cfg, true));
}

// Capturing fake transport: records the last POST so exportOnce can be
// asserted without a real network round-trip.
const CaptureTransport = struct {
    // Sized well clear of a real OTLP document rather than snugly, and the
    // copy below CLAMPS rather than asserting. The old 4096 was a handful of
    // bytes under the rendered body, so `zig build test` aborted with
    // `index out of bounds: index 4108, len 4096` for anyone whose working
    // tree was dirty: `computeVersionString` appends `.dirty`, and the
    // resource block carries the version twice (`service.version` and
    // `app.version`), so six uncommitted bytes became twelve on the wire and
    // tipped the buffer over. The same edge waits for every counter added to
    // the global registry, since the body renders all of them -- so the fix
    // is a buffer the body cannot outgrow plus a clamp that truncates the
    // capture instead of killing the test process.
    var last_url: [512]u8 = undefined;
    var last_url_len: usize = 0;
    var last_body: [64 * 1024]u8 = undefined;
    var last_body_len: usize = 0;
    /// The body's true length, which `last_body_len` is the captured prefix of.
    var last_body_total: usize = 0;
    var header_count: usize = 0;
    var saw_content_type: bool = false;
    var saw_api_key: bool = false;

    fn reset() void {
        last_url_len = 0;
        last_body_len = 0;
        last_body_total = 0;
        header_count = 0;
        saw_content_type = false;
        saw_api_key = false;
    }

    fn post(
        allocator: std.mem.Allocator,
        req_url: []const u8,
        headers: []const []const u8,
        body: []const u8,
        timeout_ms: u32,
    ) anyerror![]u8 {
        _ = timeout_ms;
        const url_n = @min(req_url.len, last_url.len);
        @memcpy(last_url[0..url_n], req_url[0..url_n]);
        last_url_len = url_n;
        const body_n = @min(body.len, last_body.len);
        @memcpy(last_body[0..body_n], body[0..body_n]);
        last_body_len = body_n;
        last_body_total = body.len;
        header_count = headers.len;
        for (headers) |h| {
            if (std.mem.startsWith(u8, h, "Content-Type:")) saw_content_type = true;
            if (std.mem.startsWith(u8, h, "api-key:")) saw_api_key = true;
        }
        // Return an owned empty response (exportOnce frees it).
        return allocator.dupe(u8, "");
    }

    fn url() []const u8 {
        return last_url[0..last_url_len];
    }
    fn bodyText() []const u8 {
        return last_body[0..last_body_len];
    }
};

// A transport that only counts, so the push LOOP can be observed (how many
// batches it sent, and with which timeout) without a network round-trip.
// Atomics because the loop runs on its own thread.
const CountingTransport = struct {
    var calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
    var last_timeout: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

    fn reset() void {
        calls.store(0, .release);
        last_timeout.store(0, .release);
    }

    fn post(
        allocator: std.mem.Allocator,
        req_url: []const u8,
        headers: []const []const u8,
        body: []const u8,
        timeout_ms: u32,
    ) anyerror![]u8 {
        _ = req_url;
        _ = headers;
        _ = body;
        _ = calls.fetchAdd(1, .acq_rel);
        last_timeout.store(timeout_ms, .release);
        return allocator.dupe(u8, "");
    }
};

/// A config owned by the page allocator: the push loop renders and frees on
/// its own thread, which must not share `testing.allocator` with the thread
/// driving the test.
fn threadSafeConfig(interval_ms: u64) !ExporterConfig {
    const alloc = std.heap.page_allocator;
    return ExporterConfig{
        .allocator = alloc,
        .endpoint = try alloc.dupe(u8, "https://collector.example.com"),
        .headers = try alloc.alloc(Header, 0),
        .protocol = .http_json,
        .interval_ms = interval_ms,
    };
}

test "ops-mcp-2: a zero or sub-second export interval falls back to the default" {
    // `OTEL_METRIC_EXPORT_INTERVAL=0` parsed cleanly to zero, and zero makes
    // `loopMain`'s inner sleep guard false on entry -- so nothing slept and
    // the loop rendered OTLP JSON and spawned a curl back-to-back for the
    // life of the process. 0 is not the OTel "off" switch (that is
    // OTEL_SDK_DISABLED / OTEL_METRICS_EXPORTER=none), so it means "default".
    const zero = [_][2][]const u8{
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "https://collector.example.com" },
        .{ "OTEL_METRIC_EXPORT_INTERVAL", "0" },
    };
    TestEnv.pairs = &zero;
    var cfg_zero = (try parseFromGetter(testing.allocator, &TestEnv.get)).?;
    defer cfg_zero.deinit();
    try testing.expectEqual(DEFAULT_EXPORT_INTERVAL_MS, cfg_zero.interval_ms);

    // `1` is the same mistake with a different number: ~1000 renders and curl
    // spawns a second.
    const tiny = [_][2][]const u8{
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "https://collector.example.com" },
        .{ "OTEL_METRIC_EXPORT_INTERVAL", "1" },
    };
    TestEnv.pairs = &tiny;
    var cfg_tiny = (try parseFromGetter(testing.allocator, &TestEnv.get)).?;
    defer cfg_tiny.deinit();
    try testing.expectEqual(DEFAULT_EXPORT_INTERVAL_MS, cfg_tiny.interval_ms);

    // A deliberate, achievable interval is still honored exactly.
    const explicit = [_][2][]const u8{
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "https://collector.example.com" },
        .{ "OTEL_METRIC_EXPORT_INTERVAL", "1500" },
    };
    TestEnv.pairs = &explicit;
    var cfg_explicit = (try parseFromGetter(testing.allocator, &TestEnv.get)).?;
    defer cfg_explicit.deinit();
    try testing.expectEqual(@as(u64, 1500), cfg_explicit.interval_ms);

    // And the clamp exists independently of the parser, so a hand-built
    // ExporterConfig cannot reintroduce the hot loop.
    try testing.expectEqual(DEFAULT_EXPORT_INTERVAL_MS, clampIntervalMs(0));
    try testing.expectEqual(DEFAULT_EXPORT_INTERVAL_MS, clampIntervalMs(1));
    try testing.expectEqual(DEFAULT_EXPORT_INTERVAL_MS, clampIntervalMs(MIN_EXPORT_INTERVAL_MS - 1));
    try testing.expectEqual(MIN_EXPORT_INTERVAL_MS, clampIntervalMs(MIN_EXPORT_INTERVAL_MS));
}

test "ops-mcp-2: the push loop cannot iterate without sleeping, even at interval 0" {
    // The end-to-end property, on a real thread: with interval_ms == 0 the
    // loop used to send thousands of batches in the ~120ms this test runs.
    // It must now send exactly the one shutdown flush.
    CountingTransport.reset();
    var cfg = try threadSafeConfig(0);
    defer cfg.deinit();

    var loop = PushLoop{ .config = &cfg, .transport = &CountingTransport.post };
    loop.start();
    clock.sleepNanos(120 * std.time.ns_per_ms);
    loop.stopAndFlush();

    try testing.expectEqual(@as(u32, 1), CountingTransport.calls.load(.acquire));
    // ops-mcp-4: and that one flush is bounded by the SHUTDOWN timeout, not
    // the 5s steady-state one -- `main` joins this thread from a defer, so a
    // black-holed collector would otherwise hang every invocation on exit.
    try testing.expectEqual(SHUTDOWN_TIMEOUT_MS, CountingTransport.last_timeout.load(.acquire));
}

test "ops-mcp-4: the shutdown flush is skipped when no counter moved since the last push" {
    // The final `exportOnce` was unconditional, so a one-shot run that had
    // already pushed its batch still paid a full timeout against the
    // collector on the way out.
    CountingTransport.reset();
    var cfg = try threadSafeConfig(DEFAULT_EXPORT_INTERVAL_MS);
    defer cfg.deinit();
    const alloc = std.heap.page_allocator;

    const first = try exportBatch(alloc, &cfg, &CountingTransport.post, DEFAULT_TIMEOUT_MS, null);
    try testing.expectEqual(@as(u32, 1), CountingTransport.calls.load(.acquire));
    try testing.expectEqual(DEFAULT_TIMEOUT_MS, CountingTransport.last_timeout.load(.acquire));

    // Same numbers: no POST at all.
    const second = try exportBatch(alloc, &cfg, &CountingTransport.post, SHUTDOWN_TIMEOUT_MS, first);
    try testing.expectEqual(first, second);
    try testing.expectEqual(@as(u32, 1), CountingTransport.calls.load(.acquire));

    // A counter moved: the flush must still deliver it. Dropping a batch to
    // save exit latency would defeat the whole point of flushing on exit.
    @import("metrics.zig").globalMetrics().increment("zcode_ops_mcp_4_probe");
    const third = try exportBatch(alloc, &cfg, &CountingTransport.post, SHUTDOWN_TIMEOUT_MS, second);
    try testing.expect(third != second);
    try testing.expectEqual(@as(u32, 2), CountingTransport.calls.load(.acquire));
    try testing.expectEqual(SHUTDOWN_TIMEOUT_MS, CountingTransport.last_timeout.load(.acquire));
}

test "exportOnce posts OTLP body to the metrics endpoint with headers" {
    CaptureTransport.reset();

    var headers = try testing.allocator.alloc(Header, 1);
    headers[0] = .{
        .key = try testing.allocator.dupe(u8, "api-key"),
        .value = try testing.allocator.dupe(u8, "secret"),
    };
    var cfg = ExporterConfig{
        .allocator = testing.allocator,
        .endpoint = try testing.allocator.dupe(u8, "https://collector.example.com"),
        .headers = headers,
        .protocol = .http_json,
        .interval_ms = DEFAULT_EXPORT_INTERVAL_MS,
    };
    defer cfg.deinit();

    try exportOnce(testing.allocator, &cfg, &CaptureTransport.post);

    try testing.expectEqualStrings("https://collector.example.com/v1/metrics", CaptureTransport.url());
    // The body is the rendered OTLP JSON document.
    try testing.expect(std.mem.indexOf(u8, CaptureTransport.bodyText(), "resourceMetrics") != null);
    // Content-Type plus the one configured header.
    try testing.expectEqual(@as(usize, 2), CaptureTransport.header_count);
    try testing.expect(CaptureTransport.saw_content_type);
    try testing.expect(CaptureTransport.saw_api_key);
    // The capture is the WHOLE body, not a truncated prefix -- if this ever
    // trips, the buffer is too small again rather than the export being wrong.
    try testing.expectEqual(CaptureTransport.last_body_total, CaptureTransport.bodyText().len);
}

test "the OTLP capture buffer survives a body the dirty-tree version string grew" {
    // Regression: `zig build test` used to abort with
    // `index out of bounds: index 4108, len 4096` whenever the working tree
    // was dirty. `computeVersionString` appends `.dirty`, the resource block
    // carries the version twice, and the capture buffer was sized a few bytes
    // under the real document -- so six uncommitted bytes crashed the suite,
    // and every counter added to the global registry pushed it closer anyway.
    //
    // The transport must clamp, never assert. Asserted with a body far larger
    // than any OTLP document this process will render, so the check does not
    // quietly become vacuous the way the buffer did.
    CaptureTransport.reset();
    const oversized = try testing.allocator.alloc(u8, CaptureTransport.last_body.len + 4096);
    defer testing.allocator.free(oversized);
    @memset(oversized, 'x');

    const resp = try CaptureTransport.post(testing.allocator, "https://c.example/v1/metrics", &.{}, oversized, 1);
    testing.allocator.free(resp);

    try testing.expectEqual(oversized.len, CaptureTransport.last_body_total);
    try testing.expectEqual(CaptureTransport.last_body.len, CaptureTransport.bodyText().len);

    // And an over-long URL clamps the same way, for the same reason.
    CaptureTransport.reset();
    const long_url = try testing.allocator.alloc(u8, CaptureTransport.last_url.len + 64);
    defer testing.allocator.free(long_url);
    @memset(long_url, 'u');
    const resp2 = try CaptureTransport.post(testing.allocator, long_url, &.{}, "{}", 1);
    testing.allocator.free(resp2);
    try testing.expectEqual(CaptureTransport.last_url.len, CaptureTransport.url().len);
}
