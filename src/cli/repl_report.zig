//! Paints a slash command's text answer -- the shape `core/text_report.zig`
//! writes -- in the brand's terms: a bold title, a muted key column, a plain
//! value column and muted hints (zcode brand book, page 06).
//!
//! The transcript stores plain text, so the shape is recognised from the
//! rows themselves. `repl_render.renderBrandTranscriptRow` asks `paintRow`
//! about every row outside a reply; a row that is not part of a report is
//! left to the markdown painter.

const std = @import("std");
const repl_markdown = @import("repl_markdown.zig");
const wcwidth = @import("../core/wcwidth.zig");

/// A key longer than this is not a key: the row is prose.
const KEY_MAX_BYTES: usize = 40;
/// A title longer than this is a sentence, not a title.
const TITLE_MAX_CELLS: usize = 64;

pub const RowSplit = struct {
    /// End of the key (start of the gap).
    key_end: usize,
    /// Start of the value.
    value_start: usize,
};

/// `"  key<2+ spaces>value"`, with a key that starts with a letter or digit
/// and holds no double space; null for any other row.
pub fn splitRow(line: []const u8) ?RowSplit {
    if (line.len < 6 or line[0] != ' ' or line[1] != ' ') return null;
    if (!std.ascii.isAlphanumeric(line[2])) return null;
    const gap = std.mem.indexOfPos(u8, line, 2, "  ") orelse return null;
    if (gap - 2 > KEY_MAX_BYTES) return null;
    var value_start = gap;
    while (value_start < line.len and line[value_start] == ' ') value_start += 1;
    if (value_start >= line.len) return null;
    return .{ .key_end = gap, .value_start = value_start };
}

/// The marker of a bullet row: `"  · text"`. A bullet row is left to the
/// markdown painter (its text may carry inline markup); it only tells a
/// title above it, and a hint below its block, what they are.
pub const BULLET_PREFIX = "  \xc2\xb7 ";

pub fn isBulletRow(line: []const u8) bool {
    return line.len > BULLET_PREFIX.len and std.mem.startsWith(u8, line, BULLET_PREFIX);
}

fn startsLikeLabel(line: []const u8) bool {
    return line.len > 0 and (std.ascii.isAlphanumeric(line[0]) or line[0] == '/');
}

/// A title or section label: column 0, short, and followed by a row or a
/// bullet row.
pub fn isTitleRow(lines: []const []const u8, idx: usize) bool {
    const line = lines[idx];
    if (!startsLikeLabel(line)) return false;
    if (std.mem.indexOf(u8, line, "  ") != null) return false;
    if (wcwidth.displayWidth(line) > TITLE_MAX_CELLS) return false;
    if (idx + 1 >= lines.len) return false;
    return splitRow(lines[idx + 1]) != null or isBulletRow(lines[idx + 1]);
}

/// A hint: column 0, after a blank line that follows a row (or right after
/// another hint), and not itself the title of a block of rows.
pub fn isHintRow(lines: []const []const u8, idx: usize) bool {
    return isHintRowDepth(lines, idx, 0);
}

fn isHintRowDepth(lines: []const []const u8, idx: usize, depth: usize) bool {
    const line = lines[idx];
    if (!startsLikeLabel(line)) return false;
    if (idx + 1 < lines.len and (splitRow(lines[idx + 1]) != null or isBulletRow(lines[idx + 1]))) return false;
    if (idx < 2) return false;
    const prev = lines[idx - 1];
    if (prev.len == 0) return blockAboveHasRow(lines, idx - 2);
    return depth < 4 and isHintRowDepth(lines, idx - 1, depth + 1);
}

/// Whether the indented block ending at `last` (rows, notes under them,
/// blank lines between) holds a key/value row: a report's body.
fn blockAboveHasRow(lines: []const []const u8, last: usize) bool {
    var j = last + 1;
    var steps: usize = 0;
    while (j > 0 and steps < 64) : (steps += 1) {
        j -= 1;
        const l = lines[j];
        if (l.len == 0) continue;
        if (l[0] != ' ') return false;
        if (splitRow(l) != null or isBulletRow(l)) return true;
    }
    return false;
}

/// Paint `lines[idx]` when it is part of a report. Returns false, having
/// written nothing, for any other row. `line` is the row with escapes
/// removed; the caller has checked it fits the terminal width.
pub fn paintRow(writer: anytype, line: []const u8, lines: []const []const u8, idx: usize) !bool {
    if (splitRow(line)) |split| {
        try writer.writeAll("  ");
        try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(line[2..split.key_end]);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeAll(line[split.key_end..split.value_start]);
        try writer.writeAll(line[split.value_start..]);
        try writer.writeByte('\n');
        return true;
    }
    if (isTitleRow(lines, idx)) {
        try writer.writeAll(repl_markdown.ANSI_BOLD);
        try writer.writeAll(line);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeByte('\n');
        return true;
    }
    if (isHintRow(lines, idx)) {
        try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(line);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeByte('\n');
        return true;
    }
    return false;
}

const testing = std.testing;

test "a row is two spaces, a key, a gap of two or more, a value" {
    const split = splitRow("  context window  200k tokens").?;
    try testing.expectEqual(@as(usize, 16), split.key_end);
    try testing.expectEqual(@as(usize, 18), split.value_start);
    try testing.expect(splitRow("  model claude") == null); // no gap
    try testing.expect(splitRow("    indented  more") == null); // not a key
    try testing.expect(splitRow("  - item  text") == null); // a list item
    try testing.expect(splitRow("  \xe2\x94\x94  result") == null); // a tool result
    try testing.expect(splitRow("  key  ") == null); // no value
    try testing.expect(splitRow("key  value") == null); // not indented
}

test "a title is followed by a row, a hint follows a row and a blank line" {
    const lines = [_][]const u8{
        "Usage",
        "  model    claude",
        "  context  200k",
        "",
        "Session",
        "  input    913",
        "",
        "/compact shrinks the history",
        "/clear starts over",
        "",
        "Plain prose that follows nothing",
    };
    try testing.expect(isTitleRow(&lines, 0));
    try testing.expect(isTitleRow(&lines, 4));
    try testing.expect(!isHintRow(&lines, 4));
    try testing.expect(isHintRow(&lines, 7));
    try testing.expect(isHintRow(&lines, 8));
    try testing.expect(!isTitleRow(&lines, 7));
    try testing.expect(!isHintRow(&lines, 10));
    try testing.expect(!isTitleRow(&lines, 10));

    // A note under the rows does not stop the hint below it being a hint;
    // a block with no row at all is not a report.
    const with_note = [_][]const u8{ "Effort", "  low  fast", "", "  a note about the cap", "", "/effort <low> to change it" };
    try testing.expect(isHintRow(&with_note, 5));
    const no_rows = [_][]const u8{ "section:", "  item one", "", "next section:" };
    try testing.expect(!isHintRow(&no_rows, 3));

    // A label over bullets is a title too, and a hint can follow bullets.
    const bullets = [_][]const u8{ "0.6.30", "  \xc2\xb7 Minor maintenance", "", "CHANGELOG.md has every version" };
    try testing.expect(isTitleRow(&bullets, 0));
    try testing.expect(isHintRow(&bullets, 3));
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expect(!try paintRow(&w, bullets[1], &bullets, 1)); // left to markdown
}

test "paintRow mutes the key, bolds the title, mutes the hint" {
    const lines = [_][]const u8{ "Cost", "  input  913", "", "/cost resets with the session" };
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expect(try paintRow(&w, lines[0], &lines, 0));
    try testing.expect(try paintRow(&w, lines[1], &lines, 1));
    try testing.expect(try paintRow(&w, lines[3], &lines, 3));
    try testing.expectEqualStrings(
        "\x1b[1mCost\x1b[0m\n" ++
            "  \x1b[2minput\x1b[0m  913\n" ++
            "\x1b[2m/cost resets with the session\x1b[0m\n",
        w.buffered(),
    );
    var w2 = std.Io.Writer.fixed(&buf);
    try testing.expect(!try paintRow(&w2, lines[2], &lines, 2));
    try testing.expectEqual(@as(usize, 0), w2.buffered().len);
}
