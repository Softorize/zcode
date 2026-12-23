//! P5 (PRD #534) MCP output limits. Claude Code caps MCP tool descriptions and
//! spills oversized tool results to disk so they don't blow up the context. The
//! size and truncation decisions live here; the actual disk spill is wired by
//! the MCP client.
//!
//! Every decision is a pure function of its arguments except the pair that
//! resolve `MAX_MCP_OUTPUT_TOKENS` (`maxOutputTokens`, and `textResultThreshold`
//! through it). Each of those has a `*With` sibling that takes the ceiling as an
//! argument, so the rule itself stays testable without an environment.

const std = @import("std");
const env = @import("env.zig");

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

/// `MAX_MCP_OUTPUT_TOKENS`: "Maximum number of tokens allowed in MCP tool
/// responses (default: 25000)", and "when a successful result with no image
/// content exceeds the token limit, Claude Code saves it to a file and replaces
/// it in the conversation with a message that names the file path".
pub const MAX_MCP_OUTPUT_TOKENS_ENV: []const u8 = "MAX_MCP_OUTPUT_TOKENS";

/// The documented default token ceiling on one MCP tool result.
pub const DEFAULT_MAX_MCP_OUTPUT_TOKENS: usize = 25_000;

/// Characters per token for turning the token ceiling into a character count.
/// `types.estimateTokens` is the tree's shared estimator and divides by 4, so
/// the inverse multiplies by 4 -- the same ratio the context accounting uses,
/// kept local so this module stays dependency-light.
///
/// At the default ceiling that is 100,000 characters, which is above the
/// 50,000-character rule below, so an unset variable never changes what a
/// result does: the character rule bites first, exactly as documented
/// ("whatever its token count").
const CHARS_PER_TOKEN: usize = 4;

/// Pure half of `maxOutputTokens`, so the parse is testable without touching
/// the environment. Returns null for anything that is not a usable ceiling.
///
/// A zero or non-numeric value is ignored and the documented default applies.
/// That direction is deliberate: a typo must not make every MCP result spill
/// to disk, and the docs give the variable no "no limit" spelling.
///
/// "Plain digits" is taken literally, so `25_000` and `+100` are rejected
/// rather than silently read as numbers: `std.fmt.parseInt` accepts `_` as a
/// digit separator and a leading sign, neither of which an operator writing a
/// token count means.
pub fn parseMaxOutputTokens(raw: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(usize, trimmed, 10) catch return null;
    if (n == 0) return null;
    return n;
}

/// The token ceiling in force: `MAX_MCP_OUTPUT_TOKENS` when it is a positive
/// whole number, otherwise the documented default.
pub fn maxOutputTokens() usize {
    const raw = env.getenv(MAX_MCP_OUTPUT_TOKENS_ENV) orelse return DEFAULT_MAX_MCP_OUTPUT_TOKENS;
    return parseMaxOutputTokens(raw) orelse DEFAULT_MAX_MCP_OUTPUT_TOKENS;
}

/// `token_limit` expressed as a character count, saturating so a huge ceiling
/// cannot wrap into a tiny one.
pub fn tokenCharBudget(token_limit: usize) usize {
    return token_limit *| CHARS_PER_TOKEN;
}

/// Pure core of `textResultThreshold`: the same decision with the token
/// ceiling passed in rather than read from the environment.
pub fn textResultThresholdWith(annotated: ?usize, token_limit: usize) usize {
    if (annotated) |declared| {
        // A declared tool limit "use[s] that value instead for text content,
        // regardless of what MAX_MCP_OUTPUT_TOKENS is set to", so the token
        // ceiling is not applied to it at all -- "users don't need to raise
        // the environment variable for tools that declare it".
        const raised = @max(declared, MAX_TEXT_RESULT_CHARS);
        return @min(raised, MAX_TEXT_RESULT_CHARS_CEILING);
    }
    // Unannotated: both rules hold at once, so whichever bites first wins.
    // The 50,000-character rule applies "whatever its token count" and
    // "Setting MAX_MCP_OUTPUT_TOKENS doesn't change this threshold", which is
    // why the variable can only ever LOWER the effective threshold.
    return @min(MAX_TEXT_RESULT_CHARS, tokenCharBudget(token_limit));
}

/// Resolve the persist threshold for one tool result. `annotated` is the
/// tool's own `_meta["anthropic/maxResultSizeChars"]` when it declared one;
/// it raises the default and is clamped to the documented ceiling. A value
/// below the default does not lower it -- the annotation exists to "allow
/// individual tools to return results larger than the default".
///
/// For a tool with no annotation the `MAX_MCP_OUTPUT_TOKENS` ceiling also
/// applies, which is the only thing that can lower the threshold.
pub fn textResultThreshold(annotated: ?usize) usize {
    return textResultThresholdWith(annotated, maxOutputTokens());
}

/// Whether a successful text result of `len` characters must be persisted to
/// a file and replaced by a reference to it.
pub fn shouldPersistTextResult(len: usize, annotated: ?usize) bool {
    return len > textResultThreshold(annotated);
}

/// Pure core of `shouldPersistTextResult`, with the token ceiling passed in.
pub fn shouldPersistTextResultWith(len: usize, annotated: ?usize, token_limit: usize) bool {
    return len > textResultThresholdWith(annotated, token_limit);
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
    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expect(!shouldPersistTextResult(49_999, null));
    try testing.expect(!shouldPersistTextResult(MAX_TEXT_RESULT_CHARS, null));
    try testing.expect(shouldPersistTextResult(MAX_TEXT_RESULT_CHARS + 1, null));
    // 60,000 characters -- the shape the parity scenario exercises -- is over.
    try testing.expect(shouldPersistTextResult(60_000, null));
}

test "mcp: maxResultSizeChars raises the threshold, clamped to the ceiling" {
    env.clearOverrides();
    defer env.clearOverrides();

    // An annotation raises it...
    try testing.expect(!shouldPersistTextResult(60_000, 200_000));
    try testing.expectEqual(@as(usize, 200_000), textResultThreshold(200_000));
    // ...never lowers it below the default...
    try testing.expectEqual(MAX_TEXT_RESULT_CHARS, textResultThreshold(10));
    // ...and never past the documented hard ceiling.
    try testing.expectEqual(MAX_TEXT_RESULT_CHARS_CEILING, textResultThreshold(9_000_000));
}

test "mcp: the default token ceiling leaves the character rule in charge" {
    // 25,000 tokens is ~100,000 characters, above the 50,000-character rule,
    // so an unset MAX_MCP_OUTPUT_TOKENS changes nothing: a result is persisted
    // "once it's longer than 50,000 characters, whatever its token count".
    try testing.expectEqual(
        MAX_TEXT_RESULT_CHARS,
        textResultThresholdWith(null, DEFAULT_MAX_MCP_OUTPUT_TOKENS),
    );
    // And raising the variable cannot raise it: "Setting MAX_MCP_OUTPUT_TOKENS
    // doesn't change this threshold".
    try testing.expectEqual(MAX_TEXT_RESULT_CHARS, textResultThresholdWith(null, 1_000_000));
}

test "mcp: a lowered MAX_MCP_OUTPUT_TOKENS persists a result under 50,000 characters" {
    // 100 tokens is ~400 characters, so the 4,000-character result the parity
    // scenario returns is over the token ceiling while being comfortably under
    // the character rule -- only the lowered ceiling can push it out of line.
    try testing.expectEqual(@as(usize, 400), textResultThresholdWith(null, 100));
    try testing.expect(!shouldPersistTextResultWith(400, null, 100));
    try testing.expect(shouldPersistTextResultWith(401, null, 100));
    try testing.expect(shouldPersistTextResultWith(4_000, null, 100));

    // A tool that declares its own limit is exempt for text content: "Tools
    // that set anthropic/maxResultSizeChars use that value instead for text
    // content, regardless of what MAX_MCP_OUTPUT_TOKENS is set to".
    try testing.expect(!shouldPersistTextResultWith(4_000, 200_000, 100));
    try testing.expectEqual(@as(usize, 200_000), textResultThresholdWith(200_000, 100));
}

test "mcp: MAX_MCP_OUTPUT_TOKENS is read from the environment" {
    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expectEqual(DEFAULT_MAX_MCP_OUTPUT_TOKENS, maxOutputTokens());
    try testing.expect(!shouldPersistTextResult(4_000, null));

    try env.setOverride(MAX_MCP_OUTPUT_TOKENS_ENV, "100");
    try testing.expectEqual(@as(usize, 100), maxOutputTokens());
    try testing.expect(shouldPersistTextResult(4_000, null));

    // An operator RAISING it still cannot lift the 50,000-character rule.
    try env.setOverride(MAX_MCP_OUTPUT_TOKENS_ENV, "50000");
    try testing.expectEqual(MAX_TEXT_RESULT_CHARS, textResultThreshold(null));
}

test "mcp: an unusable MAX_MCP_OUTPUT_TOKENS leaves the documented default" {
    env.clearOverrides();
    defer env.clearOverrides();

    // A typo must not make every MCP result spill to disk, so anything that is
    // not a positive whole number is ignored.
    for ([_][]const u8{ "0", "", "   ", "abc", "-5", "+100", "25_000", "1e4", "12.5", "100 200" }) |bad| {
        try testing.expectEqual(@as(?usize, null), parseMaxOutputTokens(bad));
        try env.setOverride(MAX_MCP_OUTPUT_TOKENS_ENV, bad);
        try testing.expectEqual(DEFAULT_MAX_MCP_OUTPUT_TOKENS, maxOutputTokens());
    }

    // Surrounding whitespace is trimmed rather than rejected.
    try env.setOverride(MAX_MCP_OUTPUT_TOKENS_ENV, " 1000\n");
    try testing.expectEqual(@as(usize, 1_000), maxOutputTokens());

    // A ceiling large enough to overflow the character conversion saturates
    // instead of wrapping into a tiny threshold.
    try testing.expectEqual(MAX_TEXT_RESULT_CHARS, textResultThresholdWith(null, std.math.maxInt(usize)));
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
