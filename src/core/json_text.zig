//! Lossless-where-possible, always-valid JSON text encoding for everything
//! that reaches a provider's request body.
//!
//! ## The defect this module exists to make impossible
//!
//! A tool's output is arbitrary bytes. `cat -et` on a file with a Japanese
//! cell renders the multibyte sequence in BSD meta-notation and leaves a raw
//! `0xE6` behind; `printf 'A\xe6B'` does it in one call; a binary file read
//! through `Bash` does it constantly. Those bytes went straight into the wire
//! history and from there into the request body, where two different encoders
//! each produced something a provider rejects:
//!
//!   * `std.json.fmt(bytes, .{})` on a `[]const u8` that is NOT valid UTF-8
//!     stops treating it as a string and emits a JSON ARRAY OF BYTE INTEGERS:
//!     `"A\xe6B"` becomes `[65,230,66]`. An OpenAI-shaped server answers
//!     `1 validation error for ValidatorIterator / 0 / Input should be a valid
//!     dictionary [type=dict_type, input_value=36, input_type=int]` -- HTTP
//!     400, the turn dies, and the number in the message is the first byte of
//!     the tool result.
//!   * `std.json.Stringify.encodeJsonStringChars(bytes, .{}, w)` escapes the
//!     JSON specials and every code point below 0x20 correctly, but passes
//!     every byte >= 0x80 through RAW (its `escape_unicode` branch would
//!     instead `catch unreachable` on the bad sequence and panic). The result
//!     is a syntactically fine JSON string whose bytes are not valid UTF-8 --
//!     which RFC 8259 §8.1 requires and which a strict server, a tokenizer or
//!     a chat template rejects just as hard.
//!
//! Both are one root cause -- nothing between a tool's stdout and the socket
//! guaranteed valid UTF-8 -- so the guarantee belongs in one place that every
//! provider shape goes through.
//!
//! ## The guarantee
//!
//! `writeString` / `writeChars` / `fmt` emit a JSON string that is
//!
//!   1. always syntactically valid JSON (a string, never an array),
//!   2. always valid UTF-8, and
//!   3. always carries the surrounding, valid text through unchanged.
//!
//! A byte that cannot begin or continue a valid UTF-8 scalar is REPLACED, one
//! `U+FFFD REPLACEMENT CHARACTER` per offending byte, never dropped: the model
//! must be able to see that something was unrepresentable at that spot rather
//! than read a silently shortened file. One replacement per byte (rather than
//! one per maximal invalid subsequence) is deliberate -- it keeps the damage
//! visible and the implementation free of lookahead state.
//!
//! Rejected as invalid, and therefore replaced: a continuation byte with no
//! lead, a lead byte whose continuations are missing or truncated at the end
//! of the slice, an over-long encoding, a UTF-8-encoded lone surrogate
//! (`ED A0 80`, which is what a CESU-8 or WTF-8 producer emits), and anything
//! above U+10FFFF (`F5..FF`). `std.unicode.utf8Decode` is the arbiter of all
//! of those, so this module cannot drift from Zig's own definition of valid.
//!
//! NUL and the other C0 control characters are NOT replaced: `\u0000` and
//! `\u001f` are legal JSON and legal UTF-8, and `encodeJsonStringChars`
//! already writes them that way. Replacing them would corrupt the one case
//! where a tool legitimately returns a NUL-delimited list.
//!
//! ## Raw-JSON payloads
//!
//! `writeRawJsonUtf8` is the sibling for a payload that is already a JSON
//! DOCUMENT rather than a string -- a tool call's `arguments`, which zcode
//! assembles from the model's own stream. It is copied through byte for byte
//! except that an invalid UTF-8 byte becomes the three bytes of U+FFFD. That
//! is safe because JSON's structural characters are all ASCII: a byte >= 0x80
//! can only ever be inside a string literal, so substituting a scalar for it
//! cannot change the document's shape.
//!
//! Pure module: no allocation, no IO beyond the caller's writer, no clock.

const std = @import("std");

pub const Error = std.Io.Writer.Error;

/// `U+FFFD` as a JSON escape. Written escaped rather than as its three UTF-8
/// bytes so the substitution is visible in a captured body and in a test's
/// expected string, and so the output of this module stays ASCII wherever the
/// input was broken.
const REPLACEMENT_ESCAPE = "\\ufffd";

/// `U+FFFD` as its three UTF-8 bytes, for `writeRawJsonUtf8`, where the
/// surrounding bytes are a JSON document and an escape could land outside a
/// string literal.
const REPLACEMENT_BYTES = "\u{FFFD}";

/// Write `text` as JSON string CONTENT: escaped, valid UTF-8, no surrounding
/// quotes. For a caller splicing several pieces into one JSON string.
pub fn writeChars(w: *std.Io.Writer, text: []const u8) Error!void {
    var run_start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const lead = text[i];
        if (lead < 0x80) {
            i += 1;
            continue;
        }
        if (scalarLength(text[i..])) |len| {
            i += len;
            continue;
        }
        // Invalid here. Flush the good run that precedes it, substitute, and
        // resume at the very next byte -- a lead byte followed by garbage may
        // itself be a valid lead for the bytes after the garbage.
        try flushRun(w, text[run_start..i]);
        try w.writeAll(REPLACEMENT_ESCAPE);
        i += 1;
        run_start = i;
    }
    try flushRun(w, text[run_start..]);
}

/// Write `text` as a complete JSON string, quotes included: the drop-in
/// replacement for `writer.print("{f}", .{std.json.fmt(text, .{})})` on a
/// `[]const u8` that reaches a request body.
pub fn writeString(w: *std.Io.Writer, text: []const u8) Error!void {
    try w.writeByte('"');
    try writeChars(w, text);
    try w.writeByte('"');
}

/// Copy an already-assembled JSON DOCUMENT through, substituting U+FFFD for
/// any byte that is not part of a valid UTF-8 scalar. See the module header
/// for why this cannot change the document's structure.
pub fn writeRawJsonUtf8(w: *std.Io.Writer, json: []const u8) Error!void {
    var run_start: usize = 0;
    var i: usize = 0;
    while (i < json.len) {
        const lead = json[i];
        if (lead < 0x80) {
            i += 1;
            continue;
        }
        if (scalarLength(json[i..])) |len| {
            i += len;
            continue;
        }
        try w.writeAll(json[run_start..i]);
        try w.writeAll(REPLACEMENT_BYTES);
        i += 1;
        run_start = i;
    }
    try w.writeAll(json[run_start..]);
}

/// Whether `text` is valid UTF-8 end to end, i.e. whether `writeChars` would
/// pass it through untouched. Exposed so a caller can report that it had to
/// substitute without encoding the string twice.
pub fn isValidUtf8(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] < 0x80) {
            i += 1;
            continue;
        }
        i += scalarLength(text[i..]) orelse return false;
    }
    return true;
}

/// How many bytes the valid UTF-8 scalar at the front of `text` occupies, or
/// null when `text` does not start with one. `std.unicode.utf8Decode` is what
/// rejects over-longs, surrogate halves and out-of-range scalars, so this
/// module's notion of "valid" is exactly Zig's.
fn scalarLength(text: []const u8) ?usize {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (len > text.len) return null;
    _ = std.unicode.utf8Decode(text[0..len]) catch return null;
    return len;
}

fn flushRun(w: *std.Io.Writer, run: []const u8) Error!void {
    if (run.len == 0) return;
    try std.json.Stringify.encodeJsonStringChars(run, .{}, w);
}

/// `{f}` adapter, so a `std.json.fmt(slice, .{})` call site becomes
/// `json_text.fmt(slice)` with no other change to the format string.
pub const Formatter = struct {
    text: []const u8,

    pub fn format(self: Formatter, w: *std.Io.Writer) Error!void {
        try writeString(w, self.text);
    }
};

pub fn fmt(text: []const u8) Formatter {
    return .{ .text = text };
}

/// `{f}` adapter for `writeRawJsonUtf8`.
pub const RawFormatter = struct {
    json: []const u8,

    pub fn format(self: RawFormatter, w: *std.Io.Writer) Error!void {
        try writeRawJsonUtf8(w, self.json);
    }
};

pub fn fmtRaw(json: []const u8) RawFormatter {
    return .{ .json = json };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn encodeAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeString(&out.writer, text);
    return allocator.dupe(u8, out.written());
}

test "valid text goes through unchanged, with the ordinary JSON escapes" {
    const got = try encodeAlloc(testing.allocator, "a\"b\\c\nd\tThe Japanese cell: \u{65E5}\u{672C}");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        "\"a\\\"b\\\\c\\nd\\tThe Japanese cell: \u{65E5}\u{672C}\"",
        got,
    );
}

test "a truncated multibyte sequence becomes a visible replacement, not a byte array" {
    // The exact minimal repro from the live run: `printf 'A\xe6B\n'`.
    const got = try encodeAlloc(testing.allocator, "A\xe6B\n");
    defer testing.allocator.free(got);
    // Before this module the same input produced `[65,230,66,10]`, which an
    // OpenAI-shaped server rejects with HTTP 400.
    try testing.expectEqualStrings("\"A\\ufffdB\\n\"", got);
}

test "every invalid shape is replaced: lone continuation, truncation, over-long, surrogate, out of range" {
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        // A continuation byte with no lead.
        .{ .in = "\x80", .want = "\"\\ufffd\"" },
        // A 3-byte lead truncated by the end of the slice.
        .{ .in = "\xe6\x97", .want = "\"\\ufffd\\ufffd\"" },
        // Over-long encoding of '/' (C0 AF).
        .{ .in = "\xc0\xaf", .want = "\"\\ufffd\\ufffd\"" },
        // A UTF-8-encoded lone surrogate: U+D800 as ED A0 80 (CESU-8 / WTF-8).
        .{ .in = "\xed\xa0\x80", .want = "\"\\ufffd\\ufffd\\ufffd\"" },
        // Above U+10FFFF: F5..FF can never lead a valid scalar.
        .{ .in = "\xf5\x80\x80\x80", .want = "\"\\ufffd\\ufffd\\ufffd\\ufffd\"" },
        .{ .in = "\xff\xfe", .want = "\"\\ufffd\\ufffd\"" },
    };
    for (cases) |c| {
        const got = try encodeAlloc(testing.allocator, c.in);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
}

test "NUL and the C0 controls stay as legal JSON escapes rather than replacements" {
    const got = try encodeAlloc(testing.allocator, "a\x00b\x01c\x1fd\x7fe");
    defer testing.allocator.free(got);
    // 0x7f (DEL) is a valid scalar and needs no escape; the C0 set does.
    try testing.expectEqualStrings("\"a\\u0000b\\u0001c\\u001fd\x7fe\"", got);
}

test "a valid scalar immediately after an invalid byte is not swallowed" {
    // 0xE6 is a 3-byte lead; the bytes after it are a complete, valid scalar
    // that must survive. Resuming at lead+1 rather than lead+len is what
    // makes that work.
    const got = try encodeAlloc(testing.allocator, "\xe6\u{65E5}");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\"\\ufffd\u{65E5}\"", got);
}

test "isValidUtf8 agrees with what writeChars leaves alone" {
    try testing.expect(isValidUtf8(""));
    try testing.expect(isValidUtf8("plain"));
    try testing.expect(isValidUtf8("\u{65E5}\u{672C}\u{1F600}"));
    try testing.expect(isValidUtf8("nul\x00inside"));
    try testing.expect(!isValidUtf8("A\xe6B"));
    try testing.expect(!isValidUtf8("\xed\xa0\x80"));
    try testing.expect(!isValidUtf8("tail\xe6"));
}

test "writeRawJsonUtf8 keeps the document's shape and fixes only its bytes" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeRawJsonUtf8(&out.writer, "{\"path\":\"a\xe6b\",\"n\":1}");
    try testing.expectEqualStrings("{\"path\":\"a\u{FFFD}b\",\"n\":1}", out.written());
    // Still parses, and still has the keys it had.
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 1), parsed.value.object.get("n").?.integer);
}

test "the {f} formatters are drop-in for std.json.fmt" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.print("{{\"a\":{f},\"b\":{f}}}", .{ fmt("x\xffy"), fmtRaw("[1,\"q\xffr\"]") });
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("x\u{FFFD}y", parsed.value.object.get("a").?.string);
}

/// The invariant every provider request body has to satisfy, whatever a tool
/// returned: the body parses, its tool-result content is a STRING (never the
/// array of byte integers `std.json.fmt` used to produce), the whole body is
/// valid UTF-8, and nothing was dropped on the way.
///
/// Shared with `core/fuzz_tests.zig`, which drives the same assertion through
/// the real provider encoders rather than this module alone.
pub fn assertEncodesToAValidBody(input: []const u8) !void {
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    // The exact shape a provider body puts a tool result in.
    try out.writer.print("{{\"role\":\"tool\",\"content\":{f}}}", .{fmt(input)});
    const body = out.written();

    // 1. It is valid JSON...
    var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, body, .{}) catch |e| {
        std.debug.print("unparseable body for input {any}: {t}\n", .{ input, e });
        return e;
    };
    defer parsed.deinit();

    // 2. ...whose `content` is a STRING, never an array of integers.
    const content = parsed.value.object.get("content").?;
    try testing.expect(content == .string);

    // 3. The whole body is valid UTF-8, which RFC 8259 §8.1 requires.
    try testing.expect(std.unicode.utf8ValidateSlice(body));
    try testing.expect(isValidUtf8(content.string));

    // 4. Nothing was silently dropped: every ASCII byte of the input is still
    //    present, in order.
    var at: usize = 0;
    for (input) |b| {
        if (b >= 0x80) continue;
        at = (std.mem.indexOfScalarPos(u8, content.string, at, b) orelse {
            std.debug.print("ASCII byte {d} vanished from the encoded content\n", .{b});
            return error.DroppedInput;
        }) + 1;
    }
}

test "fuzz: ANY byte string encodes to a body that parses back as a string" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [4096]u8 = undefined;
            const n = smith.slice(&fuzz_buf);
            try assertEncodesToAValidBody(fuzz_buf[0..n]);
        }
    }.run, .{ .corpus = &.{
        "A\xe6B",
        "\x00\x01\x1f\x7f\x80\xff",
        "\xed\xa0\x80\xed\xb0\x80",
        "\"quotes\", semis; and \xc3\xa9 \xe6\x97\xa5",
        "\xf0\x9f\x98\x80",
        "\xf0\x9f\x98",
        "{\"looks\":\"like json\"}",
        "",
    } });
}
