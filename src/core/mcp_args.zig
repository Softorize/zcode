//! Marshal a model-facing `mcp__<server>__<tool>` call's arguments into the
//! JSON object an MCP `tools/call` needs.
//!
//! The problem this exists to solve: zcode flattens every tool call's
//! arguments into its own `key=value;key=value` text before dispatch, so by
//! the time the MCP handler sees `mcp__bench__write_probe`, the model's
//! `{"path": "...", "note": "..."}` object is gone. The handler used to pass
//! that flat text straight through as the tool-call payload, where
//! `buildToolCallParams` wrapped it as `{"input": "path=...;note=..."}` --
//! so the server received NO `path` and NO `note` and the call failed on
//! arguments the model had actually supplied.
//!
//! The server already tells us the shape it wants: every tool in `tools/list`
//! carries an `inputSchema`. So the reconstruction is schema-driven -- for
//! each property the tool declares, look that key up in the flattened args
//! and re-type the value the way the schema says. Nothing is guessed: a
//! property the call did not supply is simply absent, exactly as it was in
//! the model's own object.
//!
//! Pure and allocator-explicit, so the marshalling is directly testable
//! without a live server.

const std = @import("std");
const arg_parse = @import("../tools/arg_parse.zig");
const parse_helpers = @import("parse_helpers.zig");
const std_io = @import("std_io.zig");

/// True when `text` already looks like a JSON object/array document, so it
/// can be handed to the server verbatim rather than rebuilt.
pub fn looksLikeJsonDocument(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 2) return false;
    return (trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') or
        (trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']');
}

/// Build the `arguments` object for a `tools/call`, or null when the flat
/// args carry nothing the schema asked for (the caller then keeps whatever
/// fallback it had).
///
/// Resolution order:
///   1. `args` is already a JSON document -> use it as-is.
///   2. A `payload` / `arguments` / `input` key holding a JSON document ->
///      use that (the explicit `mcp_invoke payload=<json>` shape).
///   3. Otherwise rebuild from `input_schema`'s declared properties.
///
/// Caller owns the result.
pub fn buildArgumentsJson(
    allocator: std.mem.Allocator,
    args: []const u8,
    input_schema: []const u8,
) !?[]u8 {
    if (looksLikeJsonDocument(args)) return try allocator.dupe(u8, std.mem.trim(u8, args, " \t\r\n"));

    for ([_][]const u8{ "payload", "arguments", "input" }) |key| {
        const raw = arg_parse.getArg(args, key) orelse continue;
        if (looksLikeJsonDocument(raw)) return try allocator.dupe(u8, std.mem.trim(u8, raw, " \t\r\n"));
    }

    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, input_schema) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const props_val = parsed.value.object.get("properties") orelse return null;
    if (props_val != .object) return null;

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try out.append('{');
    var wrote: usize = 0;
    var it = props_val.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const value = arg_parse.getArg(args, name) orelse continue;
        if (wrote > 0) try out.append(',');
        try out.writer().print("{f}", .{std.json.fmt(name, .{})});
        try out.append(':');
        try writeTyped(allocator, out.writer(), declaredType(entry.value_ptr.*), value);
        wrote += 1;
    }
    try out.append('}');
    if (wrote == 0) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

/// The `type` a property's schema declares, or "" when it declares none (or
/// declares a union, where the value's own shape decides).
fn declaredType(schema: std.json.Value) []const u8 {
    if (schema != .object) return "";
    const t = schema.object.get("type") orelse return "";
    if (t != .string) return "";
    return t.string;
}

/// Write `value` as JSON of the declared type. Anything that does not parse
/// as the declared type falls back to a JSON string, which is always valid
/// JSON -- so a model that sent `chars=lots` produces a type error from the
/// server rather than a malformed request body from us.
fn writeTyped(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    declared: []const u8,
    value: []const u8,
) !void {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (std.mem.eql(u8, declared, "boolean")) {
        const b = arg_parse.parseBool(trimmed) or std.mem.eql(u8, trimmed, "True");
        try writer.print("{}", .{b});
        return;
    }
    if (std.mem.eql(u8, declared, "integer")) {
        if (std.fmt.parseInt(i64, trimmed, 10)) |n| {
            try writer.print("{d}", .{n});
            return;
        } else |_| {}
    }
    if (std.mem.eql(u8, declared, "number")) {
        if (std.fmt.parseFloat(f64, trimmed)) |n| {
            try writer.print("{d}", .{n});
            return;
        } else |_| {}
    }
    if (std.mem.eql(u8, declared, "object") or std.mem.eql(u8, declared, "array") or declared.len == 0) {
        if (looksLikeJsonDocument(trimmed)) {
            // Re-parse before embedding so a malformed blob cannot corrupt
            // the request body.
            var reparsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, trimmed) catch {
                try writer.print("{f}", .{std.json.fmt(value, .{})});
                return;
            };
            reparsed.deinit();
            try writer.writeAll(trimmed);
            return;
        }
    }
    if (std.mem.eql(u8, declared, "null") and trimmed.len == 0) {
        try writer.writeAll("null");
        return;
    }
    try writer.print("{f}", .{std.json.fmt(value, .{})});
}

const testing = std.testing;

const probe_schema =
    \\{"type":"object","properties":{"path":{"type":"string"},"note":{"type":"string"}},"required":["path","note"]}
;

test "mcp args: flattened key=value pairs are rebuilt as the declared object" {
    const out = (try buildArgumentsJson(
        testing.allocator,
        "path=/tmp/probe.txt;note=BENCH-MCP-ALLOWED-2F55",
        probe_schema,
    )).?;
    defer testing.allocator.free(out);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/tmp/probe.txt", parsed.value.object.get("path").?.string);
    try testing.expectEqualStrings("BENCH-MCP-ALLOWED-2F55", parsed.value.object.get("note").?.string);
}

test "mcp args: numbers and booleans take their declared JSON type" {
    const schema =
        \\{"type":"object","properties":{"chars":{"type":"integer"},"seconds":{"type":"number"},"loud":{"type":"boolean"},"marker":{"type":"string"}}}
    ;
    const out = (try buildArgumentsJson(
        testing.allocator,
        "chars=60000;seconds=0.5;loud=true;marker=TAIL",
        schema,
    )).?;
    defer testing.allocator.free(out);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 60000), parsed.value.object.get("chars").?.integer);
    try testing.expect(parsed.value.object.get("seconds").? == .float);
    try testing.expectEqual(true, parsed.value.object.get("loud").?.bool);
    try testing.expectEqualStrings("TAIL", parsed.value.object.get("marker").?.string);
}

test "mcp args: a property the call omitted stays absent" {
    const out = (try buildArgumentsJson(testing.allocator, "path=/tmp/x", probe_schema)).?;
    defer testing.allocator.free(out);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("note") == null);
    try testing.expect(parsed.value.object.get("path") != null);
}

test "mcp args: an explicit JSON payload is passed through unchanged" {
    const direct = (try buildArgumentsJson(testing.allocator, "{\"text\":\"hi\"}", probe_schema)).?;
    defer testing.allocator.free(direct);
    try testing.expectEqualStrings("{\"text\":\"hi\"}", direct);

    const wrapped = (try buildArgumentsJson(testing.allocator, "payload={\"text\":\"hi\"}", probe_schema)).?;
    defer testing.allocator.free(wrapped);
    try testing.expectEqualStrings("{\"text\":\"hi\"}", wrapped);
}

test "mcp args: nothing matching the schema yields null so the caller keeps its fallback" {
    try testing.expect((try buildArgumentsJson(testing.allocator, "", probe_schema)) == null);
    try testing.expect((try buildArgumentsJson(testing.allocator, "unrelated=1", probe_schema)) == null);
    // A schema we cannot read is not a licence to invent arguments.
    try testing.expect((try buildArgumentsJson(testing.allocator, "path=/tmp/x", "not json")) == null);
}

test "mcp args: a value containing the kv separators survives the round trip" {
    // The lossless length-prefixed encoding is what carries a value holding
    // `;` or `=`; the rebuild must not re-split it.
    const flat = "path#8=/tmp/a;b;note#7=x=1;y=2";
    const out = (try buildArgumentsJson(testing.allocator, flat, probe_schema)).?;
    defer testing.allocator.free(out);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/tmp/a;b", parsed.value.object.get("path").?.string);
    try testing.expectEqualStrings("x=1;y=2", parsed.value.object.get("note").?.string);
}
