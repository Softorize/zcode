const std = @import("std");
const rt = @import("zcode_runtime");
const builtin = @import("builtin");
const build_options = @import("build_options");
const std_io = @import("std_io.zig");
const env_mod = @import("env.zig");
const metrics_mod = @import("metrics.zig");

/// Session id for the OTLP resource block, set once the session is known.
/// A fixed buffer rather than an allocation: the renderer is called from
/// the daemon's request path and from the push exporter's thread, and
/// neither should have to own this.
///
/// ops-mcp-5: the buffer and its length are genuinely shared, so they are
/// guarded. `setSessionId` runs on the agent thread (AgentRuntime.init) and
/// on every background-agent thread; the readers are the push exporter's
/// thread and the daemon's `/otel` worker. Unguarded, a reader landing
/// mid-`memcpy` emitted a `session.id` spliced from two UUIDs and
/// mis-attributed a whole metrics batch. Same discipline as
/// `renderMetricsOtlpJson`'s locked metrics snapshot below: copy under the
/// lock, render outside it.
var session_id_mutex: std.Io.Mutex = .init;
var session_id_storage: [128]u8 = undefined;
var session_id_len: usize = 0;

pub fn setSessionId(id: []const u8) void {
    const n = @min(id.len, session_id_storage.len);
    session_id_mutex.lockUncancelable(rt.io);
    defer session_id_mutex.unlock(rt.io);
    @memcpy(session_id_storage[0..n], id[0..n]);
    session_id_len = n;
}

/// Copy the session id into caller-owned storage, so the render walks a
/// private snapshot that no `setSessionId` can move under it.
///
/// ONE read per render, deliberately: `writeResourceAttributes` used to call
/// the old `sessionId()` twice -- once for the length test, once for the
/// value -- which is two independent chances to observe two different
/// sessions.
fn sessionIdSnapshot(buf: *[session_id_storage.len]u8) []const u8 {
    session_id_mutex.lockUncancelable(rt.io);
    defer session_id_mutex.unlock(rt.io);
    const n = session_id_len;
    @memcpy(buf[0..n], session_id_storage[0..n]);
    return buf[0..n];
}

/// Render all global metrics in simplified OTLP JSON format.
pub fn renderOtlpJson(allocator: std.mem.Allocator) ![]u8 {
    const m = metrics_mod.globalMetrics();
    return renderMetricsOtlpJson(allocator, m);
}

/// Render a specific Metrics instance as OTLP JSON.
///
/// Takes a locked snapshot first and renders from that. This used to walk
/// `m.counters` / `m.gauges` straight off a `*const Metrics` -- which made
/// locking impossible -- from two background threads (the OTLP push
/// exporter and the daemon's `/otel` worker) while the main thread's
/// `incrementBy` rehashed and freed the very backing storage the iterator
/// held `key_ptr` into. `renderPrometheus` always locked; this is the same
/// discipline, expressed as a copy so the mutex is not held across the
/// whole render.
pub fn renderMetricsOtlpJson(allocator: std.mem.Allocator, m: *metrics_mod.Metrics) ![]u8 {
    var snap = try m.snapshot(allocator);
    defer snap.deinit();
    return renderSnapshotOtlpJson(allocator, snap);
}

/// Render an already-taken metrics snapshot as OTLP JSON.
pub fn renderSnapshotOtlpJson(allocator: std.mem.Allocator, snap: metrics_mod.Metrics.Snapshot) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"resourceMetrics\":[{");
    try w.writeAll("\"resource\":{\"attributes\":[");
    try writeResourceAttributes(w);
    try w.writeAll("]},");
    try w.writeAll("\"scopeMetrics\":[{");
    try w.writeAll("\"scope\":{\"name\":\"zcode\"},");
    try w.writeAll("\"metrics\":[");

    var first = true;
    for (snap.counters) |entry| {
        if (!first) try w.writeByte(',');
        first = false;
        try writeCounter(w, entry.name, entry.value);
        // Emit the same counter a second time under its documented
        // OTel name, so a collector/dashboard built on the published
        // metric schema sees it without zcode renaming its own
        // Prometheus series (which /metrics consumers depend on).
        if (claudeCodeAlias(entry.name)) |alias| {
            try w.writeByte(',');
            try writeAliasCounter(w, alias, entry.value);
        }
    }
    for (snap.gauges) |entry| {
        if (!first) try w.writeByte(',');
        first = false;
        try writeGauge(w, entry.name, entry.value);
    }

    try w.writeAll("]}]}]}");
    return out.toOwnedSlice();
}

/// A zcode counter re-exported under the documented OTel metric name,
/// with the data-point attribute that schema expects.
const MetricAlias = struct {
    name: []const u8,
    attr_key: []const u8,
    attr_value: []const u8,
};

/// Map a zcode metric name to its documented OTel equivalent, for the
/// series whose meaning is identical. Deliberately narrow: a metric is
/// only aliased when zcode measures exactly the same thing, so a
/// dashboard reading the alias is not quietly reading something else.
///
/// Labelled series (`name{...}`) are not aliased: the alias carries its
/// own data-point attribute and merging the two attribute sets here
/// would need an allocator the renderer does not have.
fn claudeCodeAlias(name: []const u8) ?MetricAlias {
    if (std.mem.eql(u8, name, metrics_mod.Names.lines_added_total)) {
        return .{ .name = "claude_code.lines_of_code.count", .attr_key = "type", .attr_value = "added" };
    }
    if (std.mem.eql(u8, name, metrics_mod.Names.lines_removed_total)) {
        return .{ .name = "claude_code.lines_of_code.count", .attr_key = "type", .attr_value = "removed" };
    }
    return null;
}

fn writeAliasCounter(w: anytype, alias: MetricAlias, value: u64) !void {
    try w.writeAll("{\"name\":");
    try w.print("{f}", .{std.json.fmt(alias.name, .{})});
    try w.writeAll(",\"sum\":{\"dataPoints\":[{\"asInt\":");
    try w.print("{d}", .{value});
    try w.writeAll(",\"attributes\":[{\"key\":");
    try w.print("{f}", .{std.json.fmt(alias.attr_key, .{})});
    try w.writeAll(",\"value\":{\"stringValue\":");
    try w.print("{f}", .{std.json.fmt(alias.attr_value, .{})});
    try w.writeAll("}}]}],\"aggregationTemporality\":2,\"isMonotonic\":true}}");
}

/// The OTLP resource block.
///
/// This used to be the single hardcoded pair `service.name=zcode`, so
/// exported metrics could not be sliced by version, host, OS or session
/// even in principle, and `OTEL_RESOURCE_ATTRIBUTES` -- the standard way
/// an operator adds `organization.id` / `user.id` -- was read nowhere in
/// the tree.
///
/// Operator-supplied attributes are written first and win: a builtin key
/// is skipped when `OTEL_RESOURCE_ATTRIBUTES` already carries it, so the
/// resource never contains the same key twice.
fn writeResourceAttributes(w: anytype) !void {
    var first = true;
    const operator_attrs = env_mod.getenv("OTEL_RESOURCE_ATTRIBUTES") orelse "";
    try writeOperatorResourceAttributes(w, &first, operator_attrs);

    try writeResourceAttr(w, &first, operator_attrs, "service.name", "zcode");
    try writeResourceAttr(w, &first, operator_attrs, "service.version", build_options.app_version);
    try writeResourceAttr(w, &first, operator_attrs, "app.version", build_options.app_version);
    try writeResourceAttr(w, &first, operator_attrs, "os.type", @tagName(builtin.os.tag));
    try writeResourceAttr(w, &first, operator_attrs, "host.arch", @tagName(builtin.cpu.arch));
    var session_buf: [session_id_storage.len]u8 = undefined;
    const session_id = sessionIdSnapshot(&session_buf);
    if (session_id.len > 0) {
        try writeResourceAttr(w, &first, operator_attrs, "session.id", session_id);
    }
    // Hostname is identifying, so it follows the documented opt-in
    // rather than being exported by default.
    if (envTruthy("OTEL_RESOURCE_INCLUDE_HOST")) {
        var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        if (std.posix.gethostname(&host_buf)) |host| {
            try writeResourceAttr(w, &first, operator_attrs, "host.name", host);
        } else |_| {}
    }
}

/// Parse the standard `key=value,key=value` resource-attribute string.
fn writeOperatorResourceAttributes(w: anytype, first: *bool, raw: []const u8) !void {
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |raw_pair| {
        const pair = std.mem.trim(u8, raw_pair, " \t\r\n");
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = std.mem.trim(u8, pair[0..eq], " \t\r\n");
        const value = std.mem.trim(u8, pair[eq + 1 ..], " \t\r\n");
        if (key.len == 0) continue;
        try writeResourceAttrRaw(w, first, key, value);
    }
}

fn writeResourceAttr(w: anytype, first: *bool, operator_attrs: []const u8, key: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    if (operatorAttrsHaveKey(operator_attrs, key)) return;
    try writeResourceAttrRaw(w, first, key, value);
}

fn writeResourceAttrRaw(w: anytype, first: *bool, key: []const u8, value: []const u8) !void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
    try w.writeAll("{\"key\":");
    try w.print("{f}", .{std.json.fmt(key, .{})});
    try w.writeAll(",\"value\":{\"stringValue\":");
    try w.print("{f}", .{std.json.fmt(value, .{})});
    try w.writeAll("}}");
}

fn operatorAttrsHaveKey(raw: []const u8, key: []const u8) bool {
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |raw_pair| {
        const pair = std.mem.trim(u8, raw_pair, " \t\r\n");
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, pair[0..eq], " \t\r\n"), key)) return true;
    }
    return false;
}

fn envTruthy(name: []const u8) bool {
    const raw = env_mod.getenv(name) orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.mem.eql(u8, trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

fn writeCounter(w: anytype, name: []const u8, value: u64) !void {
    const metric_name = stripLabels(name);
    try w.writeAll("{\"name\":");
    try w.print("{f}", .{std.json.fmt(metric_name, .{})});
    try w.writeAll(",\"sum\":{\"dataPoints\":[{\"asInt\":");
    try w.print("{d}", .{value});
    const labels = extractLabels(name);
    if (labels.len > 0) {
        try w.writeAll(",\"attributes\":[");
        try writeLabelsAsAttributes(w, labels);
        try w.writeByte(']');
    }
    try w.writeAll("}],\"aggregationTemporality\":2,\"isMonotonic\":true}}");
}

fn writeGauge(w: anytype, name: []const u8, value: f64) !void {
    const metric_name = stripLabels(name);
    try w.writeAll("{\"name\":");
    try w.print("{f}", .{std.json.fmt(metric_name, .{})});
    try w.writeAll(",\"gauge\":{\"dataPoints\":[{\"asDouble\":");
    try w.print("{d:.6}", .{value});
    const labels = extractLabels(name);
    if (labels.len > 0) {
        try w.writeAll(",\"attributes\":[");
        try writeLabelsAsAttributes(w, labels);
        try w.writeByte(']');
    }
    try w.writeAll("}]}}");
}

fn stripLabels(name: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, name, '{')) |idx| return name[0..idx];
    return name;
}

fn extractLabels(name: []const u8) []const u8 {
    const open = std.mem.indexOfScalar(u8, name, '{') orelse return "";
    const close = std.mem.lastIndexOfScalar(u8, name, '}') orelse return "";
    if (close <= open + 1) return "";
    return name[open + 1 .. close];
}

fn writeLabelsAsAttributes(w: anytype, labels: []const u8) !void {
    // Walk `key1="val1",key2="val2",key3=val3` pairs. Handles:
    //   - Quoted values that contain commas ("a, b")
    //   - Backslash-escaped quotes inside quoted values (\")
    //   - Unquoted values
    // The old implementation stopped quoted-value scanning at the first
    // comma, which cut a label like `provider="one,two"` in half and left
    // the remainder as an unparsable tail.
    var first = true;
    var rest = labels;
    while (rest.len > 0) {
        // Trim leading whitespace (benign noise if anyone added spaces).
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
        if (rest.len == 0) break;

        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse break;
        const key = rest[0..eq];
        var pos = eq + 1;

        var val_start: usize = pos;
        var val_end: usize = pos;
        if (pos < rest.len and rest[pos] == '"') {
            // Quoted value: scan until the matching closing quote, honoring
            // backslash escapes.
            val_start = pos + 1;
            var j = val_start;
            while (j < rest.len) : (j += 1) {
                if (rest[j] == '\\' and j + 1 < rest.len) {
                    j += 1;
                    continue;
                }
                if (rest[j] == '"') break;
            }
            if (j >= rest.len) break; // unterminated quote — stop parsing
            val_end = j;
            pos = j + 1;
        } else {
            // Unquoted value: runs to the next comma or end-of-string.
            var j = pos;
            while (j < rest.len and rest[j] != ',') : (j += 1) {}
            val_end = j;
            pos = j;
        }
        const val = rest[val_start..val_end];

        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"key\":");
        try w.print("{f}", .{std.json.fmt(key, .{})});
        try w.writeAll(",\"value\":{\"stringValue\":");
        try w.print("{f}", .{std.json.fmt(val, .{})});
        try w.writeAll("}}");

        if (pos < rest.len and rest[pos] == ',') pos += 1;
        rest = rest[pos..];
    }
}

const testing = std.testing;

test "enterprise-ops-003: the OTLP renderer does not race a concurrent writer" {
    // Regression: `renderMetricsOtlpJson` took a `*const Metrics` -- so it
    // could not take `Metrics.mutex` -- and iterated `counters` / `gauges`
    // directly from the OTLP push exporter's background thread. Meanwhile
    // `incrementBy` on the main thread does `counters.put(...)` under the
    // mutex, which rehashes and frees the old backing storage out from under
    // the iterator's `entry.key_ptr`: a use-after-free read producing garbage
    // metric names or a crash. `renderPrometheus` always locked.
    //
    // The writer thread inserts a few thousand DISTINCT names, so the maps
    // rehash (and free their old storage) many times over while the renderer
    // runs. Every render must produce parseable JSON with intact names.
    const Writer = struct {
        fn run(m: *metrics_mod.Metrics, stop: *std.atomic.Value(bool)) void {
            var i: usize = 0;
            while (!stop.load(.acquire) and i < 4000) : (i += 1) {
                var buf: [64]u8 = undefined;
                const name = std.fmt.bufPrint(&buf, "zcode_race_counter_{d}", .{i}) catch continue;
                m.incrementBy(name, 1);
                const gauge = std.fmt.bufPrint(&buf, "zcode_race_gauge_{d}", .{i}) catch continue;
                m.setGauge(gauge, @floatFromInt(i));
            }
        }
    };

    var m = metrics_mod.Metrics.init(testing.allocator);
    defer m.deinit();

    var stop: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Writer.run, .{ &m, &stop });
    defer {
        stop.store(true, .release);
        thread.join();
    }

    var round: usize = 0;
    while (round < 200) : (round += 1) {
        const json = try renderMetricsOtlpJson(testing.allocator, &m);
        defer testing.allocator.free(json);
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, json, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value == .object);
        try testing.expect(parsed.value.object.get("resourceMetrics") != null);
        // Any name that survived the copy must still look like one of ours;
        // a torn key_ptr read shows up as a truncated or garbage name.
        try testing.expect(std.mem.indexOf(u8, json, "zcode_race_counter_") != null or
            std.mem.indexOf(u8, json, "\"metrics\":[]") != null);
    }
}

test "snapshot copies names so a later rehash cannot invalidate them" {
    var m = metrics_mod.Metrics.init(testing.allocator);
    defer m.deinit();
    m.incrementBy("zcode_snap_a", 3);
    m.setGauge("zcode_snap_g", 1.5);

    var snap = try m.snapshot(testing.allocator);
    defer snap.deinit();

    // Force many rehashes of the live maps; the snapshot must be unaffected.
    var i: usize = 0;
    while (i < 512) : (i += 1) {
        var buf: [64]u8 = undefined;
        m.increment(std.fmt.bufPrint(&buf, "zcode_snap_filler_{d}", .{i}) catch unreachable);
    }

    try testing.expectEqual(@as(usize, 1), snap.counters.len);
    try testing.expectEqualStrings("zcode_snap_a", snap.counters[0].name);
    try testing.expectEqual(@as(u64, 3), snap.counters[0].value);
    try testing.expectEqual(@as(usize, 1), snap.gauges.len);
    try testing.expectEqualStrings("zcode_snap_g", snap.gauges[0].name);

    const json = try renderSnapshotOtlpJson(testing.allocator, snap);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"zcode_snap_a\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "zcode_snap_filler_") == null);
}

test "render empty metrics produces valid JSON" {
    var m = metrics_mod.Metrics.init(testing.allocator);
    defer m.deinit();
    const json = try renderMetricsOtlpJson(testing.allocator, &m);
    defer testing.allocator.free(json);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    try testing.expect(parsed.value.object.get("resourceMetrics") != null);
}

test "render counter appears in OTLP output" {
    var m = metrics_mod.Metrics.init(testing.allocator);
    defer m.deinit();
    m.increment("zcode_test_counter");
    m.increment("zcode_test_counter");
    const json = try renderMetricsOtlpJson(testing.allocator, &m);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"zcode_test_counter\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"asInt\":2") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"isMonotonic\":true") != null);
}

test "render gauge appears in OTLP output" {
    var m = metrics_mod.Metrics.init(testing.allocator);
    defer m.deinit();
    m.setGauge("zcode_test_gauge", 42.5);
    const json = try renderMetricsOtlpJson(testing.allocator, &m);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"zcode_test_gauge\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"asDouble\":42.5") != null);
}

test "OTLP output is valid JSON with mixed metrics" {
    var m = metrics_mod.Metrics.init(testing.allocator);
    defer m.deinit();
    m.increment("zcode_requests_total");
    m.setGauge("zcode_latency_ms", 123.456);
    const json = try renderMetricsOtlpJson(testing.allocator, &m);
    defer testing.allocator.free(json);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    try testing.expect(std.mem.indexOf(u8, json, "\"service.name\"") != null);
}

test "OTLP resource block carries version, os, arch and session id" {
    // Regression: the resource block was exactly one hardcoded pair
    // (service.name=zcode), so exported metrics could not be sliced by
    // version, host or session.
    setSessionId("sess-otel-1");
    defer setSessionId("");

    var m = metrics_mod.Metrics.init(testing.allocator);
    defer m.deinit();
    m.increment("zcode_test_counter");
    const json = try renderMetricsOtlpJson(testing.allocator, &m);
    defer testing.allocator.free(json);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    try testing.expect(std.mem.indexOf(u8, json, "\"service.name\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"service.version\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"os.type\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"host.arch\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "sess-otel-1") != null);
}

test "operator resource attributes are parsed and win over builtins" {
    var first = true;
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    const raw = "organization.id=acme, user.id=alice ,service.name=my-zcode,=skipme,novalue";
    try writeOperatorResourceAttributes(buf.writer(), &first, raw);

    try testing.expect(std.mem.indexOf(u8, buf.items(), "\"organization.id\"") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\"alice\"") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "skipme") == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "novalue") == null);

    // A builtin key the operator already supplied is not emitted twice.
    try testing.expect(operatorAttrsHaveKey(raw, "service.name"));
    try testing.expect(!operatorAttrsHaveKey(raw, "host.arch"));
    const before = buf.items().len;
    try writeResourceAttr(buf.writer(), &first, raw, "service.name", "zcode");
    try testing.expectEqual(before, buf.items().len);
}

test "line counters are also exported under the documented OTel name" {
    var m = metrics_mod.Metrics.init(testing.allocator);
    defer m.deinit();
    m.incrementBy(metrics_mod.Names.lines_added_total, 7);
    m.incrementBy(metrics_mod.Names.lines_removed_total, 3);

    const json = try renderMetricsOtlpJson(testing.allocator, &m);
    defer testing.allocator.free(json);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();

    // The zcode Prometheus names stay, so /metrics consumers are unaffected.
    try testing.expect(std.mem.indexOf(u8, json, "\"zcode_lines_added_total\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"zcode_lines_removed_total\"") != null);
    // ... and the documented name appears with its type attribute.
    try testing.expect(std.mem.indexOf(u8, json, "\"claude_code.lines_of_code.count\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"added\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"removed\"") != null);
    try testing.expect(claudeCodeAlias("zcode_provider_requests_total") == null);
}

test "stripLabels extracts base name" {
    try testing.expectEqualStrings("zcode_requests", stripLabels("zcode_requests{provider=\"openai\"}"));
    try testing.expectEqualStrings("zcode_requests", stripLabels("zcode_requests"));
}

test "extractLabels gets label content" {
    try testing.expectEqualStrings("provider=\"openai\"", extractLabels("zcode_requests{provider=\"openai\"}"));
    try testing.expectEqualStrings("", extractLabels("zcode_requests"));
}

test "writeLabelsAsAttributes handles quoted value containing commas" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    // `provider="one,two"` would have split at the inner comma under the
    // old parser and dropped everything after. Both labels should now
    // survive the round trip.
    try writeLabelsAsAttributes(buf.writer(), "provider=\"one,two\",model=\"gpt\"");

    try testing.expect(std.mem.indexOf(u8, buf.items(), "\"one,two\"") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\"model\"") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\"gpt\"") != null);
}

// ops-mcp-5: a writer that flips the session id between two fixed-length,
// byte-disjoint ids as fast as it can, so a reader that observes a splice of
// the two is observing a torn `setSessionId`.
const SessionIdFlipper = struct {
    const a: [96]u8 = @splat('a');
    const b: [96]u8 = @splat('b');
    var stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

    fn run() void {
        while (!stop.load(.acquire)) {
            setSessionId(&a);
            setSessionId(&b);
        }
    }
};

test "ops-mcp-5: the session id is never read half-written" {
    // The pair was a plain unlocked global written from the agent thread (and
    // every background-agent thread) while the push exporter's thread and the
    // daemon's `/otel` worker read it. A reader landing mid-memcpy emitted a
    // `session.id` resource attribute spliced from two UUIDs, silently
    // mis-attributing an entire metrics batch in the collector.
    SessionIdFlipper.stop.store(false, .release);
    // Start from one of the two ids: a runtime test that ran earlier leaves
    // its own (whole) UUID here, which the check below would call torn.
    setSessionId(&SessionIdFlipper.a);
    const writer_thread = try std.Thread.spawn(.{}, SessionIdFlipper.run, .{});
    defer {
        SessionIdFlipper.stop.store(true, .release);
        writer_thread.join();
        setSessionId("");
    }

    var buf: [session_id_storage.len]u8 = undefined;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        const snapshot = sessionIdSnapshot(&buf);
        // Either id, never a mix. The empty string is fine too: the writer
        // may not have run yet.
        if (snapshot.len == 0) continue;
        const head = snapshot[0];
        for (snapshot) |c| {
            if (c != head) {
                std.debug.print(
                    "torn session id after {d} reads: {s}\n",
                    .{ i, snapshot },
                );
                return error.TornSessionId;
            }
        }
    }
}
