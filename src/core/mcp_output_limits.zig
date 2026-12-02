//! P5 (PRD #534) MCP output limits. Claude Code caps MCP tool descriptions and
//! spills oversized tool results to disk so they don't blow up the context. Pure
//! transforms: the truncation logic here; the actual disk spill is wired by the
//! MCP client.

const std = @import("std");

/// Tool results larger than this are spilled to disk rather than inlined.
pub const MAX_RESULT_INLINE: usize = 100 * 1024;

/// Back off `n` to the start of a UTF-8 code point so we never cut mid-rune.
fn utf8SafeLen(bytes: []const u8, n: usize) usize {
    var i = @min(n, bytes.len);
    while (i > 0 and (bytes[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

/// Whether `desc` exceeds `max_len`.
pub fn descNeedsTruncate(desc: []const u8, max_len: usize) bool {
    return desc.len > max_len;
}

/// Truncate `desc` to `max_len` at a UTF-8 boundary, appending a marker.
/// Returns `desc` unchanged (a dupe) when already within the limit. Caller
/// frees.
///
/// bench-r9: `max_len` is now a parameter. It used to be a module-local
/// `MAX_DESC_LEN = 2048`, which was a SECOND, unrelated description cap: the
/// MCP client applied it to every `tools/list` description before the tool
/// set was built, so it silently won over the documented advertise limits
/// (4,096 characters for a tool that loads upfront, 16,384 for one loaded
/// through tool search) and over `CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH`.
/// The caller now passes the limit `core/tool_search_policy` resolved, so the
/// tree has one cap instead of two.
pub fn truncateDescription(allocator: std.mem.Allocator, desc: []const u8, max_len: usize) ![]u8 {
    if (!descNeedsTruncate(desc, max_len)) return allocator.dupe(u8, desc);
    const marker = "... [truncated]";
    if (max_len <= marker.len) return allocator.dupe(u8, desc[0..utf8SafeLen(desc, max_len)]);
    const keep = utf8SafeLen(desc, max_len - marker.len);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ desc[0..keep], marker });
}

/// Whether a result of `len` bytes should be spilled to disk instead of inlined.
pub fn shouldSpill(len: usize) bool {
    return len > MAX_RESULT_INLINE;
}

/// Default persist-to-disk threshold for a SUCCESSFUL text result, in
/// characters: "for a tool that doesn't declare `anthropic/maxResultSizeChars`,
/// Claude Code saves a successful result with no image content to a file once
/// it's longer than 50,000 characters, whatever its token count".
pub const MAX_TEXT_RESULT_CHARS: usize = 50_000;

/// Hard ceiling an `anthropic/maxResultSizeChars` annotation can raise the
/// per-tool threshold to: "up to a hard ceiling of 500,000 characters".
pub const MAX_TEXT_RESULT_CHARS_CEILING: usize = 500_000;

/// Above this, an ERROR result's text is elided in the middle rather than
/// persisted: "Error text longer than about 11,000 characters keeps only its
/// first 5,000 and last 5,000 characters, with a marker between them that says
/// how many characters were removed".
pub const MAX_ERROR_TEXT_CHARS: usize = 11_000;
pub const ERROR_TEXT_HEAD_CHARS: usize = 5_000;
pub const ERROR_TEXT_TAIL_CHARS: usize = 5_000;

/// Resolve the persist threshold for one tool result. `annotated` is the
/// tool's own `_meta["anthropic/maxResultSizeChars"]` when it declared one;
/// it raises the default and is clamped to the documented ceiling. A value
/// below the default does not lower it -- the annotation exists to "allow
/// individual tools to return results larger than the default".
pub fn textResultThreshold(annotated: ?usize) usize {
    const declared = annotated orelse return MAX_TEXT_RESULT_CHARS;
    const raised = @max(declared, MAX_TEXT_RESULT_CHARS);
    return @min(raised, MAX_TEXT_RESULT_CHARS_CEILING);
}

/// Whether a successful text result of `len` characters must be persisted to
/// a file and replaced by a reference to it.
pub fn shouldPersistTextResult(len: usize, annotated: ?usize) bool {
    return len > textResultThreshold(annotated);
}

/// Apply the error-text middle elision. Returns `text` unchanged (a dupe)
/// when it is within the cap. Caller frees.
pub fn elideErrorText(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len <= MAX_ERROR_TEXT_CHARS) return allocator.dupe(u8, text);
    const head = utf8SafeLen(text, ERROR_TEXT_HEAD_CHARS);
    // Back the tail start forward to a code-point boundary so neither half
    // is cut mid-rune.
    var tail_start = text.len - @min(text.len, ERROR_TEXT_TAIL_CHARS);
    while (tail_start < text.len and (text[tail_start] & 0xC0) == 0x80) tail_start += 1;
    const removed = tail_start - head;
    return std.fmt.allocPrint(
        allocator,
        "{s}\n\n... [{d} characters removed] ...\n\n{s}",
        .{ text[0..head], removed, text[tail_start..] },
    );
}

const testing = std.testing;

/// The documented default for a tool description loaded through tool search,
/// used as the limit in this file's own tests.
const TEST_DESC_LEN: usize = 16_384;

test "short descriptions pass through unchanged" {
    const d = try truncateDescription(testing.allocator, "a short description", TEST_DESC_LEN);
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("a short description", d);
    try testing.expect(!descNeedsTruncate("short", TEST_DESC_LEN));
}

test "long descriptions are capped with a marker at a safe length" {
    const big = try testing.allocator.alloc(u8, TEST_DESC_LEN + 500);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try testing.expect(descNeedsTruncate(big, TEST_DESC_LEN));
    const d = try truncateDescription(testing.allocator, big, TEST_DESC_LEN);
    defer testing.allocator.free(d);
    try testing.expect(d.len <= TEST_DESC_LEN);
    try testing.expect(std.mem.endsWith(u8, d, "[truncated]"));
}

test "utf8 truncation does not split a multibyte rune" {
    // Build a string of 2-byte runes that lands the cut mid-rune.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var i: usize = 0;
    while (i < TEST_DESC_LEN + 100) : (i += 1) try buf.appendSlice(testing.allocator, "\xc3\xa9"); // é
    const d = try truncateDescription(testing.allocator, buf.items, TEST_DESC_LEN);
    defer testing.allocator.free(d);
    // The kept prefix (before the ASCII marker) must be valid UTF-8.
    const marker = "... [truncated]";
    try testing.expect(std.unicode.utf8ValidateSlice(d[0 .. d.len - marker.len]));
}

test "bench-r9: the caller's limit is what truncateDescription applies" {
    const long = "HEAD0123456789012345678901234567890123456789TAIL";
    // A 2,048-character module constant used to decide this. Now a caller
    // that resolved a 20-character limit gets a 20-character cut.
    const d = try truncateDescription(testing.allocator, long, 20);
    defer testing.allocator.free(d);
    try testing.expect(std.mem.startsWith(u8, d, "HEAD"));
    try testing.expect(std.mem.indexOf(u8, d, "TAIL") == null);
    try testing.expect(d.len <= 20 + "... [truncated]".len);
    // A limit shorter than the marker itself still cuts rather than
    // overflowing: the marker is dropped, not the cut.
    const tiny = try truncateDescription(testing.allocator, long, 4);
    defer testing.allocator.free(tiny);
    try testing.expectEqualStrings("HEAD", tiny);
}

test "shouldSpill threshold" {
    try testing.expect(!shouldSpill(1024));
    try testing.expect(!shouldSpill(MAX_RESULT_INLINE));
    try testing.expect(shouldSpill(MAX_RESULT_INLINE + 1));
}

test "mcp: a successful text result persists past 50,000 characters" {
    try testing.expect(!shouldPersistTextResult(49_999, null));
    try testing.expect(!shouldPersistTextResult(MAX_TEXT_RESULT_CHARS, null));
    try testing.expect(shouldPersistTextResult(MAX_TEXT_RESULT_CHARS + 1, null));
    // 60,000 characters -- the shape the parity scenario exercises -- is over.
    try testing.expect(shouldPersistTextResult(60_000, null));
}

test "mcp: maxResultSizeChars raises the threshold, clamped to the ceiling" {
    // An annotation raises it...
    try testing.expect(!shouldPersistTextResult(60_000, 200_000));
    try testing.expectEqual(@as(usize, 200_000), textResultThreshold(200_000));
    // ...never lowers it below the default...
    try testing.expectEqual(MAX_TEXT_RESULT_CHARS, textResultThreshold(10));
    // ...and never past the documented hard ceiling.
    try testing.expectEqual(MAX_TEXT_RESULT_CHARS_CEILING, textResultThreshold(9_000_000));
}

test "mcp: error text over the cap keeps its head and tail with a count" {
    const short = try elideErrorText(testing.allocator, "boom");
    defer testing.allocator.free(short);
    try testing.expectEqualStrings("boom", short);

    const big = try testing.allocator.alloc(u8, 30_000);
    defer testing.allocator.free(big);
    @memset(big, 'e');
    @memcpy(big[0..5], "HEAD!");
    @memcpy(big[big.len - 5 ..], "TAIL!");
    const elided = try elideErrorText(testing.allocator, big);
    defer testing.allocator.free(elided);
    try testing.expect(elided.len < big.len);
    try testing.expect(std.mem.startsWith(u8, elided, "HEAD!"));
    try testing.expect(std.mem.endsWith(u8, elided, "TAIL!"));
    try testing.expect(std.mem.indexOf(u8, elided, "characters removed") != null);
    try testing.expect(std.mem.indexOf(u8, elided, "20000 characters removed") != null);
}
