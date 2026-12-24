//! Converts zcode's internal tool-args mini-format into a JSON object, for
//! embedding in SDK wire messages (`tool_use.input`, `can_use_tool.input`,
//! `result.permission_denials[].tool_input`) that require a real JSON value,
//! and for the one TOOL whose arguments ARE a JSON document in their own
//! right (`StructuredOutput`).
//!
//! Lives in `core/` rather than `sdk/` for that second caller: the kv format
//! is a core concern (`core/parse_json.zig` creates it, `core/arg_parse.zig`
//! reads it), so the inverse belongs beside them and not inside one
//! particular consumer.
//!
//! `ToolCall`/`ToolTrace.args` is deliberately NEVER JSON internally: when a
//! provider's native tool call carries JSON input, `core/parse_json.zig`
//! (parseNativeToolCallsJson, ~line 50: "Native tool call args come as a JSON
//! string ... Parse the JSON and convert to key=value format that tool
//! dispatch expects") converts it to `key=value;key2=value2` (see
//! `core/parse_helpers.argsToKvText` / `core/arg_parse.getArg`) so tool
//! dispatch has one grammar regardless of provider. Every SDK serialization
//! boundary that needs to hand a tool's input to a host as JSON must convert
//! back -- this module is that one conversion point (found the hard way: an
//! early cut of headless-sdk-01/missed-182 embedded `args` verbatim as if it
//! were already JSON and produced invalid lines like `"input":command=ls`).
//!
//! Best-effort, not a byte-perfect inverse: a value that is itself valid JSON
//! (a nested object/array, a number, true/false/null -- exactly what
//! `argsToKvText`'s non-string branches produce) round-trips structurally;
//! anything else is embedded as a JSON string. Malformed input degrades
//! gracefully (an unparseable segment is skipped) rather than failing the
//! whole line.
//!
//! The one place the inverse IS exact is the length-prefixed pair: there the
//! encoder has already decided the bytes matter, so a scalar-LOOKING string
//! stays a string (`"49\n"` comes back as `"49\n"`, not the number 49) and a
//! structural value is re-serialized rather than echoed. See
//! `writeArgValueExact`. Nothing this module emits may contain a raw newline:
//! every caller splices the result into one NDJSON line.

const std = @import("std");
const std_io = @import("std_io.zig");
const arg_parse = @import("../tools/arg_parse.zig");

/// True when `bytes` parses as a JSON object -- the rare case where `args` is
/// already JSON (e.g. an empty/placeholder value some path already stores as
/// `"{}"`) rather than the kv mini-format.
fn isJsonObject(allocator: std.mem.Allocator, bytes: []const u8) bool {
    var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return false;
    defer parsed.deinit();
    return parsed.value == .object;
}

/// Convert zcode's internal tool-args text into a JSON object string. Caller
/// owns the returned slice. Empty/whitespace-only input yields `"{}"`.
pub fn toJsonObject(allocator: std.mem.Allocator, args: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, args, " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, "{}");
    if (isJsonObject(allocator, trimmed)) return allocator.dupe(u8, trimmed);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();
    try w.writeByte('{');

    var wrote = false;
    var i: usize = 0;
    // Top-level `;`/`,`/`\n`-separated segment scan, mirroring
    // core/arg_parse.getArgDepth's separator/quote/nesting rules exactly so
    // a value containing a comma inside quotes or brackets is not split.
    while (i < trimmed.len) {
        while (i < trimmed.len and (trimmed[i] == ';' or trimmed[i] == ',' or trimmed[i] == '\n' or std.ascii.isWhitespace(trimmed[i]))) : (i += 1) {}
        if (i >= trimmed.len) break;
        // The lossless length-prefixed pair `key#<len>=<len raw bytes>` that
        // `core/parse_helpers.writeKvPair` emits for any value the separator
        // scanner below would truncate. Checked first, exactly as
        // `tools/arg_parse.getArgDepth` checks it first, and through the same
        // scanner so the two cannot drift: splitting such a segment on its
        // own `=` produced the key `summary#8` and the value `one` for a
        // payload of `one, two`, which for `StructuredOutput` meant the
        // caller's required property was missing and a correct model answer
        // was rejected.
        if (arg_parse.scanLengthPrefixedPair(trimmed, i)) |pair| {
            if (wrote) try w.writeByte(',');
            wrote = true;
            try w.print("{f}:", .{std.json.fmt(pair.key, .{})});
            // Exact, not trimmed: the encoder reaches for this form precisely
            // when the bytes matter (a leading space is one of its triggers).
            try writeArgValueExact(w, allocator, pair.value);
            i = pair.end;
            if (i < trimmed.len and (trimmed[i] == ';' or trimmed[i] == ',' or trimmed[i] == '\n')) i += 1;
            continue;
        }
        const seg_start = i;
        var nesting: usize = 0;
        var in_string = false;
        var quote: u8 = 0;
        while (i < trimmed.len) : (i += 1) {
            const ch = trimmed[i];
            if (in_string) {
                if (ch == '\\' and i + 1 < trimmed.len) {
                    i += 1;
                    continue;
                }
                if (ch == quote) {
                    in_string = false;
                    quote = 0;
                }
                continue;
            }
            switch (ch) {
                '"', '\'' => {
                    in_string = true;
                    quote = ch;
                },
                '[', '{', '(' => nesting += 1,
                ']', '}', ')' => {
                    if (nesting > 0) nesting -= 1;
                },
                ';', ',', '\n' => {
                    if (nesting == 0) break;
                },
                else => {},
            }
        }
        const segment = trimmed[seg_start..i];
        const eq = std.mem.indexOfScalar(u8, segment, '=') orelse continue; // no key=value shape: skip
        const key = segment[0..eq];
        var value = segment[eq + 1 ..];
        // Strip one layer of matching quotes the mini-format may carry.
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) {
            value = value[1 .. value.len - 1];
        }

        if (wrote) try w.writeByte(',');
        wrote = true;
        try w.print("{f}:", .{std.json.fmt(key, .{})});
        try writeArgValue(w, allocator, value);
    }
    try w.writeByte('}');
    return out.toOwnedSlice();
}

/// Write one arg value: verbatim when it is itself valid JSON (a nested
/// object/array, a number, true/false/null -- exactly what argsToKvText's
/// non-string branches produce), else as an escaped JSON string.
fn writeArgValue(w: *std.Io.Writer, allocator: std.mem.Allocator, value: []const u8) !void {
    // The bare form cannot carry significant leading/trailing whitespace
    // anyway (the scanner trims it on the way in, which is one of the reasons
    // `writeKvPair` escapes to the length-prefixed form), so trimming here
    // loses nothing and keeps `limit= 42` a number.
    try writeArgValueExact(w, allocator, std.mem.trim(u8, value, " \t\r\n"));
}

/// `writeArgValue` without the trim: the value's bytes are the payload, so a
/// leading or trailing space is significant. Used for the length-prefixed
/// form, which `writeKvPair` reaches for precisely when the exact bytes
/// matter.
///
/// Two rules keep that promise, both learned from a stream-json corruption:
/// a `"49\n"` string argument used to come out as the bare token `49` plus a
/// raw newline, which split the NDJSON line in half and cost the host the
/// whole `tool_use` event (its `tool_result` then had nothing to pair with).
///
///  1. Surrounding whitespace means the value is a STRING. The producers of
///     the non-string branches (`parse_helpers.valueToString` /
///     `stringifyJsonValueAlloc`) never pad a number, bool, null, object or
///     array, so padding can only have come from a JSON string the model
///     sent -- and JSON's own tolerance of trailing whitespace must not be
///     allowed to retype it.
///  2. A structural value is RE-SERIALIZED from the parse, never echoed.
///     Echoing let any byte JSON permits between tokens -- a newline inside
///     `[1,\n2]` above all -- escape into a line-oriented format.
fn writeArgValueExact(w: *std.Io.Writer, allocator: std.mem.Allocator, value: []const u8) !void {
    if (value.len == 0) {
        try w.writeAll("\"\"");
        return;
    }
    if (std.mem.trim(u8, value, " \t\r\n").len != value.len) {
        try w.print("{f}", .{std.json.fmt(value, .{})});
        return;
    }
    var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, value, .{}) catch {
        try w.print("{f}", .{std.json.fmt(value, .{})});
        return;
    };
    defer parsed.deinit();
    switch (parsed.value) {
        .object, .array, .integer, .float, .bool, .null => try w.print("{f}", .{std.json.fmt(parsed.value, .{})}),
        else => try w.print("{f}", .{std.json.fmt(value, .{})}),
    }
}

const testing = std.testing;

test "toJsonObject: empty input yields {}" {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "");
    defer allocator.free(out);
    try testing.expectEqualStrings("{}", out);
}

test "toJsonObject: already-JSON input passes through verbatim" {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "{\"command\":\"ls\"}");
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("ls", parsed.value.object.get("command").?.string);
}

test "toJsonObject: a single kv pair with a spaced string value" {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "command=echo hi");
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("echo hi", parsed.value.object.get("command").?.string);
}

test "toJsonObject: multiple kv pairs separated by ; and ," {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "path=/tmp/x.txt;content=hello world");
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/tmp/x.txt", parsed.value.object.get("path").?.string);
    try testing.expectEqualStrings("hello world", parsed.value.object.get("content").?.string);
}

test "toJsonObject: numeric and boolean values round-trip as real JSON types" {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "limit=42;recursive=true");
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 42), parsed.value.object.get("limit").?.integer);
    try testing.expectEqual(true, parsed.value.object.get("recursive").?.bool);
}

test "toJsonObject: a nested JSON object value embeds structurally" {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "options={\"a\":1,\"b\":[1,2]}");
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    const opts = parsed.value.object.get("options").?.object;
    try testing.expectEqual(@as(i64, 1), opts.get("a").?.integer);
    try testing.expectEqual(@as(usize, 2), opts.get("b").?.array.items.len);
}

test "toJsonObject: a value containing a comma inside brackets is not split" {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "items=[1,2,3];name=x");
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 3), parsed.value.object.get("items").?.array.items.len);
    try testing.expectEqualStrings("x", parsed.value.object.get("name").?.string);
}

test "toJsonObject: a quoted value strips one layer of quotes" {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "command=\"echo hi\"");
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("echo hi", parsed.value.object.get("command").?.string);
}

test "toJsonObject: a length-prefixed pair round-trips key and payload verbatim" {
    const allocator = testing.allocator;
    // `core/parse_helpers.writeKvPair` emits `key#<len>=value;` for any value
    // the bare scanner would truncate -- a comma, a newline or a quote is
    // enough. Re-splitting such a segment on the first '=' produced the key
    // `summary#8` and the value `one` (cut at the comma), which for
    // `StructuredOutput` meant the required property was missing and the
    // caller's schema rejected a payload the model had got right.
    const encoded = try encodeKv(allocator, &.{
        .{ "summary", "one, two" },
        .{ "detail", "first line\nsecond \"line\"" },
    });
    defer allocator.free(encoded);
    // Guard the premise: both values really did take the length-prefixed form.
    try testing.expect(std.mem.indexOf(u8, encoded, "summary#8=") != null);

    const out = try toJsonObject(allocator, encoded);
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("one, two", parsed.value.object.get("summary").?.string);
    try testing.expectEqualStrings("first line\nsecond \"line\"", parsed.value.object.get("detail").?.string);
}

test "toJsonObject: length-prefixed and bare pairs mix in one blob" {
    const allocator = testing.allocator;
    const encoded = try encodeKv(allocator, &.{
        .{ "path", "/tmp/x.txt" },
        .{ "content", "a;b,c" },
        .{ "limit", "42" },
    });
    defer allocator.free(encoded);

    const out = try toJsonObject(allocator, encoded);
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/tmp/x.txt", parsed.value.object.get("path").?.string);
    try testing.expectEqualStrings("a;b,c", parsed.value.object.get("content").?.string);
    try testing.expectEqual(@as(i64, 42), parsed.value.object.get("limit").?.integer);
}

/// Encode kv pairs exactly the way the producer does, so the tests above
/// cannot drift from the real encoding by hand-writing it.
fn encodeKv(allocator: std.mem.Allocator, pairs: []const struct { []const u8, []const u8 }) ![]u8 {
    const parse_helpers = @import("parse_helpers.zig");
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    var needs_sep = false;
    for (pairs) |pair| {
        if (needs_sep) try out.writer().writeByte(';');
        needs_sep = !try parse_helpers.writeKvPair(allocator, out.writer(), pair[0], pair[1]);
    }
    return out.toOwnedSlice();
}

test "toJsonObject: a scalar-looking string with a trailing newline stays that string" {
    const allocator = testing.allocator;
    // The stream-json corruption this guards: `writeKvPair` escapes `"49\n"`
    // to the length-prefixed form (the bare scanner breaks on `\n`), and the
    // decoder used to hand the payload to `std.json.parseFromSlice`, which
    // tolerates trailing whitespace -- so `49\n` parsed as the integer 49 and
    // the ORIGINAL bytes were echoed verbatim. That cost the value its string
    // type AND put a raw newline in an NDJSON line, splitting the host's
    // `tool_use` event in two so its `tool_result` had nothing to pair with.
    // `READY\n` never parsed, so it was always safe -- which is exactly why
    // the fault only showed up for scalar-looking values.
    const cases = [_][]const u8{ "49\n", "144\n", "true\n", "1.5\n", "null\n", "READY\n", " 49", "49 " };
    for (cases) |raw| {
        const encoded = try encodeKv(allocator, &.{.{ "content", raw }});
        defer allocator.free(encoded);

        const out = try toJsonObject(allocator, encoded);
        defer allocator.free(out);
        // No raw newline may survive into the JSON: the callers splice this
        // into a single NDJSON line.
        try testing.expect(std.mem.indexOfScalar(u8, out, '\n') == null);

        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
        defer parsed.deinit();
        const got = parsed.value.object.get("content").?;
        try testing.expect(got == .string);
        try testing.expectEqualStrings(raw, got.string);
    }
}

test "toJsonObject: a length-prefixed structural value is re-serialized, newlines and all" {
    const allocator = testing.allocator;
    // A JSON array with a newline between its tokens is valid JSON, so the
    // old echo-the-bytes branch passed the newline straight through into the
    // NDJSON line. Re-serializing from the parse cannot.
    const encoded = try encodeKv(allocator, &.{.{ "items", "[1,\n2]" }});
    defer allocator.free(encoded);

    const out = try toJsonObject(allocator, encoded);
    defer allocator.free(out);
    try testing.expect(std.mem.indexOfScalar(u8, out, '\n') == null);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?.array;
    try testing.expectEqual(@as(usize, 2), items.items.len);
    try testing.expectEqual(@as(i64, 1), items.items[0].integer);
    try testing.expectEqual(@as(i64, 2), items.items[1].integer);
}

test "toJsonObject: an unparseable segment (no '=') is skipped, not fatal" {
    const allocator = testing.allocator;
    const out = try toJsonObject(allocator, "bare_positional;key=value");
    defer allocator.free(out);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("value", parsed.value.object.get("key").?.string);
}
