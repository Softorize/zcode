const std = @import("std");
const testing = std.testing;

const json_normalize = @import("json_normalize.zig");
const json_text = @import("json_text.zig");
const parse_helpers = @import("parse_helpers.zig");
const parse_json = @import("parse_json.zig");
const parse_xml = @import("parse_xml.zig");
const parse_blocks = @import("parse_blocks.zig");
const wire_protocol = @import("wire_protocol.zig");

// -- JSON normalization fuzzing --

test "fuzz parseJsonLenient" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            var result = json_normalize.parseJsonLenient(testing.allocator, input) catch return;
            if (result) |*r| r.deinit(testing.allocator);
        }
    }.run, .{ .corpus = &.{ "{}", "[]", "{\"key\":\"value\"}", "{'key': 'value'}", "{key: 123}", "" } });
}

test "fuzz normalizeJsLikeJson" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            if (json_normalize.normalizeJsLikeJson(testing.allocator, input) catch null) |result| {
                testing.allocator.free(result);
            }
        }
    }.run, .{ .corpus = &.{ "{a: 1}", "{'b': 'c'}", "{\"d\": \"e\"}", "" } });
}

// -- Parse helpers fuzzing --

test "fuzz extractFirstJsonObject" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            if (parse_helpers.extractFirstJsonObject(testing.allocator, input)) |result| {
                testing.allocator.free(result);
            }
        }
    }.run, .{ .corpus = &.{ "text {\"key\": \"val\"} more", "{}", "no json here", "{unclosed", "" } });
}

test "fuzz extractFencedJson" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            if (parse_helpers.extractFencedJson(testing.allocator, input)) |result| {
                testing.allocator.free(result);
            }
        }
    }.run, .{ .corpus = &.{ "```json\n{}\n```", "```\n[]\n```", "no fence", "```unclosed" } });
}

test "fuzz decodeEscapedText" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            const result = parse_helpers.decodeEscapedText(testing.allocator, input) catch return;
            testing.allocator.free(result);
        }
    }.run, .{ .corpus = &.{ "hello\\nworld", "\\t\\r\\n", "no escapes", "trailing\\", "" } });
}

test "fuzz decodeXmlEntities" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            const result = parse_helpers.decodeXmlEntities(testing.allocator, input) catch return;
            testing.allocator.free(result);
        }
    }.run, .{ .corpus = &.{ "&amp;", "&lt;&gt;", "&quot;test&quot;", "no entities", "&#39;" } });
}

// -- JSON tool call parsing fuzzing --

test "fuzz parseCandidateJson" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            var result = parse_json.parseCandidateJson(testing.allocator, input, "") catch return;
            if (result) |*r| r.deinit(testing.allocator);
        }
    }.run, .{ .corpus = &.{
        "{\"role\":\"assistant\",\"content\":\"hello\"}",
        "{\"tool_calls\":[{\"function\":{\"name\":\"test\",\"arguments\":\"{}\"}}]}",
        "not json",
        "",
    } });
}

// -- XML tool call parsing fuzzing --

test "fuzz parseXmlToolCallTags" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            var result = parse_xml.parseXmlToolCallTags(testing.allocator, input) catch return;
            if (result) |*r| r.deinit(testing.allocator);
        }
    }.run, .{ .corpus = &.{
        "<tool name=\"test\">args</tool>",
        "<tool>no name</tool>",
        "no tags here",
        "<unclosed",
        "",
    } });
}

// -- Block format parsing fuzzing --

test "fuzz parseTaggedToolCallBlocks" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            var result = parse_blocks.parseTaggedToolCallBlocks(testing.allocator, input) catch return;
            if (result) |*r| r.deinit(testing.allocator);
        }
    }.run, .{ .corpus = &.{
        "[tool_call]\nname=test\nargs={}\n[/tool_call]",
        "no blocks",
        "[tool_call]unclosed",
        "",
    } });
}

test "fuzz parseToolCallsEnvelopeBlocks" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];
            var result = parse_blocks.parseToolCallsEnvelopeBlocks(testing.allocator, input) catch return;
            if (result) |*r| r.deinit(testing.allocator);
        }
    }.run, .{ .corpus = &.{
        "<tool_calls><invoke name=\"test\"><parameter name=\"arg\">val</parameter></invoke></tool_calls>",
        "no envelope",
        "<tool_calls>unclosed",
        "",
    } });
}

// -- Provider request-body validity fuzzing --
//
// A tool's output is arbitrary bytes and it reaches the wire twice over: once
// as the `tool_result` block and again inside the regenerated user packet that
// quotes it. The body that carries it has to be valid JSON and valid UTF-8 no
// matter what came back, because the alternative -- what `std.json.fmt` used
// to do with a slice that is not valid UTF-8 -- is a JSON array of byte
// integers and an HTTP 400 that kills the turn. See `core/json_text.zig`.

test "fuzz tool output encodes to a valid provider request body" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            try json_text.assertEncodesToAValidBody(fuzz_buf[0..fuzz_n]);
        }
    }.run, .{ .corpus = &.{
        "A\xe6B",
        "\x00\x01\x1f\x7f\x80\xff",
        "\xed\xa0\x80",
        "\xc0\xaf",
        "quotes \" commas , semis ; \xe6\x97\xa5\xe6\x9c\xac",
        "\xf0\x9f\x98",
        "",
    } });
}

test "fuzz an Anthropic-shaped message with arbitrary tool output stays parseable" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..fuzz_n];

            // The Anthropic path renders its blocks through
            // `wire_protocol.ContentBlock.toJson`, not the OpenAI renderer, so
            // it needs its own coverage of the same guarantee. Both carriers
            // of the bad bytes are present: the tool_result and the text block
            // that quotes it back.
            const msg = wire_protocol.Message{
                .role = "user",
                .content = &.{
                    .{ .tool_result = .{ .tool_use_id = "c1", .content = input, .is_error = false } },
                    .{ .text = .{ .text = input } },
                },
            };
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            try msg.toJson(&out.writer);
            const body = out.written();

            try testing.expect(std.unicode.utf8ValidateSlice(body));
            var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, body, .{}) catch |e| {
                std.debug.print("unparseable Anthropic message for {any}: {t}\n", .{ input, e });
                return e;
            };
            defer parsed.deinit();
            const blocks = parsed.value.object.get("content").?.array.items;
            try testing.expect(blocks[0].object.get("content").? == .string);
            try testing.expect(blocks[1].object.get("text").? == .string);
        }
    }.run, .{ .corpus = &.{
        "A\xe6B",
        "\xed\xa0\x80\x00",
        "\xff",
        "plain text",
        "",
    } });
}

// -- Nesting depth (OPS-15) --
//
// A generated input is used as a recipe, not as the document: its first two
// bytes pick a nesting depth up to 64k, the rest is the text placed at the
// bottom. The model-output parser must never overflow the stack, whatever
// the depth (60k `[` used to SIGSEGV it).

fn deepDocument(allocator: std.mem.Allocator, recipe: []const u8) ![]u8 {
    const depth: usize = if (recipe.len >= 2) (@as(usize, recipe[0]) << 8 | recipe[1]) else 70_000;
    const middle = if (recipe.len > 2) recipe[2..] else "1";
    const opener: u8 = if (recipe.len > 0 and recipe[0] & 1 == 1) '{' else '[';
    const out = try allocator.alloc(u8, depth * 2 + middle.len);
    @memset(out[0..depth], opener);
    @memcpy(out[depth..][0..middle.len], middle);
    @memset(out[depth + middle.len ..], if (opener == '{') '}' else ']');
    return out;
}

test "fuzz model output nesting depth" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [64]u8 = undefined;
            const fuzz_n = smith.slice(&fuzz_buf);
            const doc = try deepDocument(testing.allocator, fuzz_buf[0..fuzz_n]);
            defer testing.allocator.free(doc);
            var out = @import("model_output.zig").parse(testing.allocator, doc) catch return;
            out.deinit(testing.allocator);
            var lenient = json_normalize.parseJsonLenient(testing.allocator, doc) catch return;
            if (lenient) |*r| r.deinit(testing.allocator);
        }
    }.run, .{ .corpus = &.{ "", "\xea\x60", "\xff\xff\"x\"", "\x01\x00{\"tool_calls\":[]}", "\x00\x05" } });
}
