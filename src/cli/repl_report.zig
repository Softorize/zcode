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

/// A line that continues the value of the row above it: indented exactly to
/// that row's value column (`text_report` writes a multi-line value that
/// way). Returns the value column, or null. What such a line carries is a
/// note on the value -- what to do about a warning, what a setting means --
/// so it is painted muted.
pub fn continuationColumn(lines: []const []const u8, idx: usize) ?usize {
    const line = lines[idx];
    const indent = line.len - std.mem.trimStart(u8, line, " ").len;
    if (indent < 4 or indent >= line.len) return null;
    var k = idx;
    var steps: usize = 0;
    while (k > 0 and steps < 64) : (steps += 1) {
        k -= 1;
        const above = lines[k];
        if (splitRow(above)) |split| return if (split.value_start == indent) indent else null;
        const above_indent = above.len - std.mem.trimStart(u8, above, " ").len;
        if (above_indent != indent or above_indent >= above.len) return null;
    }
    return null;
}

/// The marks a value can open with: `warn · ` (sand) and `fail · ` (rose).
const WARN_LEAD = "warn \xc2\xb7 ";
const FAIL_LEAD = "fail \xc2\xb7 ";
const SEP = " \xc2\xb7 ";
const MINUS_SIGN = "\xe2\x88\x92";

/// Paint a row's value: plain text, except for the parts that carry a
/// meaning the brand gives a colour -- a `warn` mark in sand, a `fail` mark
/// in rose, the warn and fail counts of a `N pass · N warn · N fail` tally
/// when they are not zero, an edit's `+N −M` in leaf and rose, and a path at
/// the start of the value in leaf.
pub fn paintValue(writer: anytype, value: []const u8, options: anytype) !void {
    // A last column that is a path (where a rule or a hook comes from) is
    // painted as a path, apart from the columns before it.
    if (std.mem.lastIndexOf(u8, value, "  ")) |last_gap| {
        var last_at = last_gap;
        while (last_at < value.len and value[last_at] == ' ') last_at += 1;
        const last = value[last_at..];
        var head_end = last_gap;
        while (head_end > 0 and value[head_end - 1] == ' ') head_end -= 1;
        if (head_end > 0 and last.len > 0 and std.mem.indexOfScalar(u8, last, ' ') == null and isPathToken(last)) {
            try paintValue(writer, value[0..head_end], options);
            try writer.writeAll(value[head_end..last_at]);
            try paintRun(writer, repl_markdown.pathAnsi(options), last);
            return;
        }
    }
    if (std.mem.startsWith(u8, value, WARN_LEAD) or std.mem.startsWith(u8, value, FAIL_LEAD)) {
        const ansi = if (value[0] == 'w') repl_markdown.warningAnsi(options) else repl_markdown.errorPrefixAnsi(options);
        try paintRun(writer, ansi, value[0..4]);
        try writer.writeAll(SEP);
        return paintValue(writer, value[WARN_LEAD.len..], options);
    }
    if (tallySplit(value)) |t| {
        try writer.writeAll(value[0..t.warn_start]);
        try paintCount(writer, value[t.warn_start..t.warn_end], t.warn_nonzero, repl_markdown.warningAnsi(options));
        try writer.writeAll(value[t.warn_end..t.fail_start]);
        try paintCount(writer, value[t.fail_start..], t.fail_nonzero, repl_markdown.errorPrefixAnsi(options));
        return;
    }
    if (changeSummarySplit(value)) |split| {
        try paintRun(writer, repl_markdown.addedAnsi(options), value[0..split]);
        try writer.writeByte(' ');
        try paintRun(writer, repl_markdown.removedAnsi(options), value[split + 1 ..]);
        return;
    }
    const token_end = std.mem.indexOfScalar(u8, value, ' ') orelse value.len;
    if (isPathToken(value[0..token_end])) {
        try paintRun(writer, repl_markdown.pathAnsi(options), value[0..token_end]);
        try writer.writeAll(value[token_end..]);
        return;
    }
    try writer.writeAll(value);
}

/// The text of a line that continues a value: muted, or -- when it is a
/// meter (`━━━───`, what is used then what is left) -- the used part mint
/// and the track in the border colour.
pub fn paintNote(writer: anytype, text: []const u8, options: anytype) !void {
    if (meterSplit(text)) |split| {
        if (split > 0) try paintRun(writer, repl_markdown.brandAccentAnsi(options), text[0..split]);
        if (split < text.len) try paintRun(writer, repl_markdown.borderAnsi(options), text[split..]);
        return;
    }
    try paintRun(writer, repl_markdown.ANSI_DIM, text);
}

const METER_USED = "\xe2\x94\x81"; // ━
const METER_TRACK = "\xe2\x94\x80"; // ─

/// Where the used part of a meter ends: `text` is some `━` then some `─`
/// and nothing else. Null for any other text.
fn meterSplit(text: []const u8) ?usize {
    if (text.len < 3 * METER_USED.len) return null;
    var i: usize = 0;
    while (std.mem.startsWith(u8, text[i..], METER_USED)) i += METER_USED.len;
    const split = i;
    while (std.mem.startsWith(u8, text[i..], METER_TRACK)) i += METER_TRACK.len;
    return if (i == text.len) split else null;
}

fn paintRun(writer: anytype, ansi: []const u8, text: []const u8) !void {
    try writer.writeAll(ansi);
    try writer.writeAll(text);
    try writer.writeAll(repl_markdown.ANSI_RESET);
}

fn paintCount(writer: anytype, text: []const u8, nonzero: bool, ansi: []const u8) !void {
    if (nonzero) return paintRun(writer, ansi, text);
    try writer.writeAll(text);
}

const Tally = struct { warn_start: usize, warn_end: usize, fail_start: usize, warn_nonzero: bool, fail_nonzero: bool };

/// `"<n> pass · <n> warn · <n> fail"`, exactly.
fn tallySplit(value: []const u8) ?Tally {
    var pos: usize = 0;
    const pass = countThen(value, &pos, " pass") orelse return null;
    _ = pass;
    if (!std.mem.startsWith(u8, value[pos..], SEP)) return null;
    pos += SEP.len;
    const warn_start = pos;
    const warn = countThen(value, &pos, " warn") orelse return null;
    const warn_end = pos;
    if (!std.mem.startsWith(u8, value[pos..], SEP)) return null;
    pos += SEP.len;
    const fail_start = pos;
    const fail = countThen(value, &pos, " fail") orelse return null;
    if (pos != value.len) return null;
    return .{ .warn_start = warn_start, .warn_end = warn_end, .fail_start = fail_start, .warn_nonzero = warn > 0, .fail_nonzero = fail > 0 };
}

fn countThen(value: []const u8, pos: *usize, word: []const u8) ?usize {
    const start = pos.*;
    var i = start;
    while (i < value.len and std.ascii.isDigit(value[i])) i += 1;
    if (i == start or !std.mem.startsWith(u8, value[i..], word)) return null;
    const n = std.fmt.parseInt(usize, value[start..i], 10) catch return null;
    pos.* = i + word.len;
    return n;
}

/// Where the space is in an edit's `"+N −M"`, or null.
fn changeSummarySplit(text: []const u8) ?usize {
    if (text.len < 2 or text[0] != '+') return null;
    var i: usize = 1;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == 1) return null;
    const minus = " " ++ MINUS_SIGN;
    if (!std.mem.startsWith(u8, text[i..], minus)) return null;
    var j = i + minus.len;
    const digits_start = j;
    while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
    if (j == digits_start or j != text.len) return null;
    return i;
}

/// A file or directory path: absolute with more than one segment
/// (`/Users/me/x`, never a `/command`), home- or dot-relative, or a bare
/// file name with an extension people keep notes and settings in.
pub fn isPathToken(token: []const u8) bool {
    if (token.len < 2) return false;
    if (std.mem.startsWith(u8, token, "~/") or std.mem.startsWith(u8, token, "./") or std.mem.startsWith(u8, token, "../")) return true;
    if (token[0] == '/') return std.mem.indexOfScalarPos(u8, token, 1, '/') != null;
    // A dot-directory path (`.claude/settings.json`, `.zcode/agents/`).
    if (token[0] == '.' and token.len > 2 and std.ascii.isAlphabetic(token[1]) and std.mem.indexOfScalar(u8, token, '/') != null) return true;
    // Otherwise a relative name counts only with a file extension, so
    // `provider/model` and `allow/deny/ask` stay words.
    const exts = [_][]const u8{ ".md", ".json", ".jsonl", ".toml", ".txt", ".yaml", ".yml", ".log", ".zig" };
    for (exts) |ext| {
        if (token.len > ext.len and std.mem.endsWith(u8, token, ext)) return true;
    }
    return false;
}

/// Paint `lines[idx]` when it is part of a report. Returns false, having
/// written nothing, for any other row. `line` is the row with escapes
/// removed; the caller wraps it when it is wider than the terminal.
pub fn paintRow(writer: anytype, line: []const u8, lines: []const []const u8, idx: usize, options: anytype) !bool {
    if (splitRow(line)) |split| {
        try writer.writeAll("  ");
        try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(line[2..split.key_end]);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeAll(line[split.key_end..split.value_start]);
        try paintValue(writer, line[split.value_start..], options);
        try writer.writeByte('\n');
        return true;
    }
    if (continuationColumn(lines, idx)) |column| {
        try writer.writeAll(line[0..column]);
        try paintNote(writer, line[column..], options);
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
    try testing.expect(!try paintRow(&w, bullets[1], &bullets, 1, .{})); // left to markdown
}

test "paintRow mutes the key, bolds the title, mutes the hint" {
    const lines = [_][]const u8{ "Cost", "  input  913", "", "/cost resets with the session" };
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expect(try paintRow(&w, lines[0], &lines, 0, .{}));
    try testing.expect(try paintRow(&w, lines[1], &lines, 1, .{}));
    try testing.expect(try paintRow(&w, lines[3], &lines, 3, .{}));
    try testing.expectEqualStrings(
        "\x1b[1mCost\x1b[0m\n" ++
            "  \x1b[2minput\x1b[0m  913\n" ++
            "\x1b[2m/cost resets with the session\x1b[0m\n",
        w.buffered(),
    );
    var w2 = std.Io.Writer.fixed(&buf);
    try testing.expect(!try paintRow(&w2, lines[2], &lines, 2, .{}));
    try testing.expectEqual(@as(usize, 0), w2.buffered().len);
}

test "a line on the value column under a row continues it, muted" {
    const lines = [_][]const u8{
        "Checks",
        "  retention    warn \xc2\xb7 sessions never expire",
        "               set session_retention_days to prune them",
        "               and again",
        "  git          available",
        "      not on the value column",
    };
    try testing.expectEqual(@as(?usize, 15), continuationColumn(&lines, 2));
    try testing.expectEqual(@as(?usize, 15), continuationColumn(&lines, 3));
    try testing.expect(continuationColumn(&lines, 5) == null);
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expect(try paintRow(&w, lines[2], &lines, 2, .{}));
    try testing.expectEqualStrings("               \x1b[2mset session_retention_days to prune them\x1b[0m\n", w.buffered());
}

test "a value paints its warn mark sand, its fail mark rose and a leading path leaf" {
    const ui_theme = @import("../core/ui_theme.zig");
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try paintValue(&w, "warn \xc2\xb7 sessions never expire", .{});
    try testing.expectEqualStrings(comptime ui_theme.ansi(.dark, .warning) ++ "warn\x1b[0m \xc2\xb7 sessions never expire", w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try paintValue(&w, "4 pass \xc2\xb7 5 warn \xc2\xb7 0 fail", .{});
    try testing.expectEqualStrings("4 pass \xc2\xb7 " ++ comptime ui_theme.ansi(.dark, .warning) ++ "5 warn\x1b[0m \xc2\xb7 0 fail", w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try paintValue(&w, "/Users/me/.zcode/config.toml \xc2\xb7 found", .{});
    try testing.expectEqualStrings(comptime ui_theme.ansi(.dark, .path) ++ "/Users/me/.zcode/config.toml\x1b[0m \xc2\xb7 found", w.buffered());

    // A command, a provider/model pair and prose are not paths.
    try testing.expect(!isPathToken("/model"));
    try testing.expect(!isPathToken("anthropic/claude-sonnet-4-5"));
    try testing.expect(!isPathToken("allow/deny/ask"));
    try testing.expect(isPathToken("CLAUDE.md"));
    try testing.expect(isPathToken(".claude/settings.json"));
    try testing.expect(isPathToken("src/main.zig"));

    // A rule's source in its last column is a path; the rule is not.
    w = std.Io.Writer.fixed(&buf);
    try paintValue(&w, "Bash(npm:*)  .claude/settings.json", .{});
    try testing.expectEqualStrings("Bash(npm:*)  " ++ comptime ui_theme.ansi(.dark, .path) ++ ".claude/settings.json\x1b[0m", w.buffered());
    try testing.expect(isPathToken("~/.zcode/config.toml"));
}

test "a meter row paints what is used mint and the track in the border colour" {
    const ui_theme = @import("../core/ui_theme.zig");
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try paintNote(&w, METER_USED ++ METER_USED ++ METER_TRACK ++ METER_TRACK ++ METER_TRACK, .{});
    const expected = comptime ui_theme.ansi(.dark, .brand_accent) ++ METER_USED ++ METER_USED ++ "\x1b[0m" ++
        ui_theme.ansi(.dark, .border) ++ METER_TRACK ++ METER_TRACK ++ METER_TRACK ++ "\x1b[0m";
    try testing.expectEqualStrings(expected, w.buffered());
    try testing.expect(meterSplit("not a meter") == null);
}
