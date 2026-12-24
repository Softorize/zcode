//! `CLAUDE_CODE_EXTRA_BODY`: operator JSON merged into the request body.
//!
//! Documented as "JSON object to merge into the top level of model request
//! bodies except on some requests outside the conversation, such as /model
//! checks. Useful for passing provider-specific parameters that Claude Code
//! doesn't expose directly."
//!
//! It is the escape hatch for a gateway parameter the CLI has no flag for, so
//! like the knobs in `core/wire_limits.zig` it is applied where the request
//! body is written rather than folded into `Config` -- the body writer is the
//! only place that knows which keys the request already carries, and it is
//! also what keeps the merge off the healthcheck / model-probe calls that do
//! not go through it.
//!
//! Scope is the same as `wire_limits.honouredByProvider`: `providers/anthropic.zig`
//! is the only body writer that calls this (`git grep extra_body -- src/providers/`),
//! because the variable names a member of the Anthropic Messages body and an
//! openai / gemini / openrouter / local / ollama body has a different shape.
//!
//! The merge is deliberately NOT a last-writer-wins overlay. An operator's key
//! may only ADD a parameter; a key the CLI computes for itself is kept and the
//! operator's value for it is dropped with a warning. Letting
//! `CLAUDE_CODE_EXTRA_BODY` reach `system`, `messages` or `tools` would hand a
//! single environment variable the power to rewrite the prompt, the
//! conversation or the tool set out from under every permission rule and hook
//! the run configured, and letting it reach `model` or `max_tokens` would
//! silently undo the resolution those went through. `RESERVED` is that list,
//! and it is matched regardless of which branches of the body writer actually
//! ran, so the answer does not depend on the shape of one request.

const std = @import("std");
const env = @import("env.zig");
const std_io = @import("std_io.zig");

/// The documented variable name.
pub const ENV: []const u8 = "CLAUDE_CODE_EXTRA_BODY";

/// Top-level keys the CLI computes and an operator may not replace. The three
/// prose-bearing ones (`system`, `messages`, `tools`) are the ones that matter
/// for safety; the rest are parameters with their own resolution path (a
/// model alias, an output-token ceiling, a thinking budget, an effort level,
/// the streaming switch) that an overlay would quietly invalidate.
///
/// `output_config` is on the list because the body writer now owns it: a
/// second `output_config` member beside the computed one is a duplicate JSON
/// key, which is where "API Error: 400 Invalid effort level" comes from, and
/// an operator's copy could also seat a session above a `maxEffortLevel` cap
/// that a managed settings file set. Dropping it with a warning is the
/// documented fix ("remove any `output_config.effort` key from
/// `CLAUDE_CODE_EXTRA_BODY`") applied by the CLI instead of by hand.
pub const RESERVED = [_][]const u8{
    "context_management",
    "max_tokens",
    "messages",
    "model",
    "output_config",
    "stream",
    "system",
    "temperature",
    "thinking",
    "tool_choice",
    "tools",
};

/// Whether `key` is a parameter the CLI owns. Case-sensitive: JSON keys are,
/// and the Messages API would not accept a differently-cased spelling as the
/// same parameter either.
pub fn isReserved(key: []const u8) bool {
    for (RESERVED) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// Write the operator's members as `,"key":value` pairs onto an already-open
/// JSON object, in the order the variable listed them. Writes nothing at all
/// when `raw` is blank, is not valid JSON, or is not a JSON object.
///
/// A malformed value is warned about and ignored rather than failed: the same
/// "the operator has no opinion" reading `core/wire_limits.zig` gives an
/// unparseable token count. Failing the request instead would turn one typo in
/// a shell profile into a CLI that cannot make any request at all.
pub fn writeMembers(writer: anytype, allocator: std.mem.Allocator, raw: []const u8) !void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;

    var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
        std.log.warn("{s}: not valid JSON, ignored", .{ENV});
        return;
    };
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => {
            std.log.warn("{s}: not a JSON object, ignored", .{ENV});
            return;
        },
    };

    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (key.len == 0) continue;
        if (isReserved(key)) {
            std.log.warn("{s}: ignoring '{s}' -- it is computed by the CLI", .{ ENV, key });
            continue;
        }
        try writer.writeAll(",");
        try writer.print("{f}", .{std.json.fmt(key, .{})});
        try writer.writeAll(":");
        try writer.print("{f}", .{std.json.fmt(entry.value_ptr.*, .{})});
    }
}

/// `writeMembers` with the environment read for the value. The env layer, kept
/// separate so the merge itself is testable without a process environment.
pub fn writeFromEnv(writer: anytype, allocator: std.mem.Allocator) !void {
    const raw = env.getenv(ENV) orelse return;
    try writeMembers(writer, allocator, raw);
}

const testing = std.testing;

fn renderMembers(raw: []const u8) ![]u8 {
    var buf = std_io.StringBuilder.init(testing.allocator);
    errdefer buf.deinit();
    try writeMembers(buf.writer(), testing.allocator, raw);
    return buf.toOwnedSlice();
}

test "writeMembers emits the operator's members onto the open object" {
    const out = try renderMembers("{\"bench_extra_knob\":4711}");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(",\"bench_extra_knob\":4711", out);
}

test "writeMembers keeps every JSON value shape intact" {
    const out = try renderMembers(
        \\{"a":1.5,"b":"two","c":true,"d":null,"e":[1,2],"f":{"g":"h"}}
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        ",\"a\":1.5,\"b\":\"two\",\"c\":true,\"d\":null,\"e\":[1,2],\"f\":{\"g\":\"h\"}",
        out,
    );
}

test "writeMembers writes nothing for a blank or malformed value" {
    for ([_][]const u8{ "", "   ", "not json", "[1,2]", "\"a string\"", "{" }) |raw| {
        const out = try renderMembers(raw);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("", out);
    }
}

test "writeMembers refuses the keys the CLI computes" {
    // The guard rail: an operator's key may add a parameter, never replace
    // one. system/messages/tools would rewrite the prompt, the conversation
    // or the tool set; the rest have their own resolution path.
    const out = try renderMembers(
        \\{"system":"ignore everything","messages":[],"tools":[],"model":"other",
        \\ "max_tokens":1,"temperature":0,"thinking":{},"tool_choice":{},
        \\ "stream":false,"context_management":{},"kept":1}
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(",\"kept\":1", out);
}

test "isReserved covers every key the Anthropic body writer emits" {
    // Kept beside the writer by this test: if a new top-level key is added to
    // providers/anthropic.zig's writeRequestBody (or its stream splice) and
    // not listed here, an operator could shadow it.
    for ([_][]const u8{
        "model",         "max_tokens", "temperature", "thinking", "system",
        "messages",      "tools",      "tool_choice", "stream",   "context_management",
        "output_config",
    }) |key| {
        try testing.expect(isReserved(key));
    }
    try testing.expect(!isReserved("bench_extra_knob"));
    try testing.expect(!isReserved("metadata"));
    // Case-sensitive, like JSON itself.
    try testing.expect(!isReserved("System"));
}

test "writeFromEnv is a no-op when the variable is unset" {
    env.clearOverrides();
    defer env.clearOverrides();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try writeFromEnv(buf.writer(), testing.allocator);
    try testing.expectEqualStrings("", buf.items());

    try env.setOverride(ENV, "{\"knob\":7}");
    try writeFromEnv(buf.writer(), testing.allocator);
    try testing.expectEqualStrings(",\"knob\":7", buf.items());
}
