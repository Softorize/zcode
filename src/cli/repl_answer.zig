//! A slash command's text answer, in the brand's shape (zcode brand book,
//! page 06, "Lists/tables in slash-command screens"):
//!
//!     Hooks                                          title    bold
//!       PreToolUse  Write  benchtuihookmarker73      row      muted key, plain value
//!       Stop        *      echo done
//!     edit them in .claude/settings.json             note     muted
//!
//!     Instruction files                              section  bold, like the title
//!       project  CLAUDE.md
//!
//! An answer is plain text, so it reads the same in the fullscreen
//! transcript, in inline mode, in a test and in an export. `Answer` builds
//! it; `paintRow` is how the fullscreen transcript paints it, from nothing
//! but the shape of the rows (transcript lines are stored plain and cannot
//! carry their own colour):
//!
//!   - the answer is the text right under the echo of a slash command the
//!     user typed, and only when its first line starts with a letter or a
//!     digit and its second line is an indented row -- a one-line answer
//!     ("theme set to dark") stays plain;
//!   - a row is indented two cells; its first column (up to the first run of
//!     two spaces) is the key, and everything after it the value;
//!   - an unindented line with rows right under it is a heading; any other
//!     unindented line is a note.
//!
//! No colours beyond bold and SGR dim (the brand's `muted`), so every theme
//! keeps working.

const std = @import("std");
const std_io = @import("../core/std_io.zig");
const wcwidth = @import("../core/wcwidth.zig");
const repl_markdown = @import("repl_markdown.zig");
const repl_render = @import("repl_render.zig");
const repl_report = @import("repl_report.zig");

/// How far a row is indented.
pub const ROW_INDENT = "  ";
/// The least space between two columns of a row.
pub const COLUMN_GAP: usize = 2;
/// ` · ` -- separates the parts of a note.
pub const SEP = " \xc2\xb7 ";
/// `…` -- marks text that was cut.
pub const ELLIPSIS = "\xe2\x80\xa6";

/// Most columns one row has; anything past it joins the last.
pub const MAX_CELLS = 4;

const Kind = enum { title, section, row, item, note, blank };

const Entry = struct {
    kind: Kind,
    cells: [MAX_CELLS][]const u8 = .{ "", "", "", "" },
    count: usize = 0,
};

/// Builds an answer. Every string handed in is copied and put on one line
/// (control bytes become spaces, runs of spaces collapse), so a value can
/// never break the row shape the painter reads.
pub const Answer = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Answer {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Answer) void {
        self.arena.deinit();
    }

    /// The first line: what the answer is about ("Hooks").
    pub fn title(self: *Answer, text: []const u8) !void {
        try self.add(.title, &.{text});
    }

    /// A heading for the rows under it. A blank line goes before it unless
    /// it is the first line.
    pub fn section(self: *Answer, text: []const u8) !void {
        if (self.entries.items.len > 0) try self.blank();
        try self.add(.section, &.{text});
    }

    /// A row of a key and its value.
    pub fn row(self: *Answer, key: []const u8, value: []const u8) !void {
        try self.add(.row, &.{ key, value });
    }

    /// A row of up to `MAX_CELLS` columns; the first is the key. Columns line
    /// up with the rows next to it. Empty trailing cells are left out.
    pub fn cells(self: *Answer, parts: []const []const u8) !void {
        try self.add(.row, parts);
    }

    /// An indented row with no key column ("none configured").
    pub fn item(self: *Answer, text: []const u8) !void {
        try self.add(.item, &.{text});
    }

    /// An unindented line under the rows: what to do next, where it comes
    /// from.
    pub fn note(self: *Answer, text: []const u8) !void {
        try self.add(.note, &.{text});
    }

    /// A note too long for one row, broken at spaces into lines of at most
    /// `max_cells`.
    pub fn noteWrapped(self: *Answer, text: []const u8, max_cells: usize) !void {
        const clean = try oneLine(self.arena.allocator(), text);
        var rest = clean;
        while (rest.len > 0) {
            var end = rest.len;
            if (wcwidth.displayWidth(rest) > max_cells) {
                const fit = wcwidth.truncateToWidth(rest, max_cells);
                end = if (std.mem.lastIndexOfScalar(u8, fit, ' ')) |space| (if (space > 0) space else fit.len) else fit.len;
                if (end == 0) end = rest.len;
            }
            try self.note(rest[0..end]);
            rest = std.mem.trimStart(u8, rest[end..], " ");
        }
    }

    pub fn blank(self: *Answer) !void {
        try self.entries.append(self.arena.allocator(), .{ .kind = .blank });
    }

    fn add(self: *Answer, kind: Kind, parts: []const []const u8) !void {
        const a = self.arena.allocator();
        var entry = Entry{ .kind = kind };
        for (parts, 0..) |part, i| {
            const clean = try oneLine(a, part);
            if (i < MAX_CELLS) {
                entry.cells[i] = clean;
            } else {
                entry.cells[MAX_CELLS - 1] = try std.fmt.allocPrint(a, "{s} {s}", .{ entry.cells[MAX_CELLS - 1], clean });
            }
        }
        var count = @min(parts.len, MAX_CELLS);
        while (count > 1 and entry.cells[count - 1].len == 0) count -= 1;
        entry.count = count;
        try self.entries.append(a, entry);
    }

    /// The answer as text, one line per row, with no trailing newline.
    /// Caller owns it.
    pub fn finish(self: *Answer, allocator: std.mem.Allocator) ![]u8 {
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        const w = out.writer();
        const items = self.entries.items;
        var i: usize = 0;
        while (i < items.len) {
            if (items[i].kind != .row) {
                const e = items[i];
                if (i > 0) try w.writeByte('\n');
                // A note after the rows is a hint about the whole list: it
                // sits at column 0 after a blank row, like a report's hint,
                // not flush under indented rows where it reads as a
                // misaligned row.
                if (e.kind == .note and i > 0 and (items[i - 1].kind == .row or items[i - 1].kind == .item)) try w.writeByte('\n');
                switch (e.kind) {
                    .item => {
                        try w.writeAll(ROW_INDENT);
                        try w.writeAll(e.cells[0]);
                    },
                    .blank => {},
                    else => try w.writeAll(e.cells[0]),
                }
                i += 1;
                continue;
            }
            // A run of rows: every column but the last is padded to the
            // widest cell in that column, so the run reads as a table.
            var end = i;
            while (end < items.len and items[end].kind == .row) end += 1;
            var widths: [MAX_CELLS]usize = @splat(0);
            for (items[i..end]) |e| {
                for (e.cells[0..e.count], 0..) |cell, c| {
                    if (c + 1 < e.count) widths[c] = @max(widths[c], wcwidth.displayWidth(cell));
                }
            }
            for (items[i..end], i..) |e, k| {
                if (k > 0) try w.writeByte('\n');
                try w.writeAll(ROW_INDENT);
                for (e.cells[0..e.count], 0..) |cell, c| {
                    try w.writeAll(cell);
                    if (c + 1 < e.count) {
                        const pad = widths[c] - wcwidth.displayWidth(cell) + COLUMN_GAP;
                        try w.splatByteAll(' ', pad);
                    }
                }
            }
            i = end;
        }
        return out.toOwnedSlice();
    }
};

/// `text` on one line: control bytes become spaces, runs of spaces collapse
/// to one, and the ends are trimmed.
fn oneLine(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, text.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        var ch = text[i];
        // Skip an ANSI escape sequence whole.
        if (ch == 0x1b) {
            i += 1;
            if (i < text.len and text[i] == '[') {
                i += 1;
                while (i < text.len and (text[i] < 0x40 or text[i] > 0x7e)) : (i += 1) {}
            }
            continue;
        }
        if (ch < 0x20 or ch == 0x7f) ch = ' ';
        if (ch == ' ' and (n == 0 or out[n - 1] == ' ')) continue;
        out[n] = ch;
        n += 1;
    }
    while (n > 0 and out[n - 1] == ' ') n -= 1;
    return out[0..n];
}

/// The first sentence of `text`, cut to `max_cells` with an ellipsis: a
/// description shown as one row of a list. Returns a slice of `text` or of
/// `buf`.
pub fn summary(buf: []u8, text_in: []const u8, max_cells: usize) []const u8 {
    var text = std.mem.trim(u8, text_in, " \t\r\n");
    if (std.mem.indexOfScalar(u8, text, '\n')) |nl| text = std.mem.trimEnd(u8, text[0..nl], " \t\r");
    if (std.mem.indexOf(u8, text, ". ")) |dot| text = text[0 .. dot + 1];
    return clip(buf, text, max_cells);
}

/// `text` cut to `max_cells` with an ellipsis when it is longer. Returns a
/// slice of `text` or of `buf`.
pub fn clip(buf: []u8, text: []const u8, max_cells: usize) []const u8 {
    if (wcwidth.displayWidth(text) <= max_cells) return text;
    const room = if (max_cells > 1) max_cells - 1 else 0;
    // Trailing punctuation goes before the ellipsis, dots included, so
    // "Can zcode..." never ends in "...…".
    const shown = std.mem.trimEnd(u8, wcwidth.truncateToWidth(text, room), " ,;:.");
    if (shown.len + ELLIPSIS.len > buf.len) return shown;
    @memcpy(buf[0..shown.len], shown);
    @memcpy(buf[shown.len..][0..ELLIPSIS.len], ELLIPSIS);
    return buf[0 .. shown.len + ELLIPSIS.len];
}

// ── painting ──

const MAX_ANSWER_LINES: usize = 400;

fn isMarker(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "[[") and std.mem.endsWith(u8, line, "]]");
}

fn isRowLine(line: []const u8) bool {
    return line.len > ROW_INDENT.len and std.mem.startsWith(u8, line, ROW_INDENT) and line[ROW_INDENT.len] != ' ';
}

/// The index of the first line of the answer `lines[idx]` belongs to, or
/// null when it is not in one.
fn answerStart(lines: []const []const u8, idx: usize) ?usize {
    var k = idx;
    var steps: usize = 0;
    while (steps < MAX_ANSWER_LINES) : (steps += 1) {
        if (isMarker(lines[k])) {
            if (k == idx) return null;
            if (!std.mem.eql(u8, lines[k], repl_render.transcriptUserBlockEndMarker())) return null;
            // The echo of what the user typed: it has to be a slash command.
            var j = k;
            var back: usize = 0;
            while (j > 0 and back < 64) : (back += 1) {
                j -= 1;
                if (std.mem.eql(u8, lines[j], repl_render.transcriptUserBlockStartMarker())) {
                    if (j + 1 >= k) return null;
                    const typed = std.mem.trimStart(u8, lines[j + 1], " ");
                    if (typed.len < 2 or typed[0] != '/') return null;
                    // The answer is its own block: a blank row may sit
                    // between the echo and its first line.
                    var start = k + 1;
                    while (start < idx and lines[start].len == 0) start += 1;
                    return start;
                }
            }
            return null;
        }
        if (k == 0) return null;
        k -= 1;
    }
    return null;
}

fn hasMarkdown(line: []const u8) bool {
    return std.mem.indexOfScalar(u8, line, '`') != null or std.mem.indexOf(u8, line, "**") != null;
}

/// Paint `line` (`lines[idx]`, already stripped of escapes and known to fit
/// the row) as a row of a slash command's answer, followed by a newline.
/// Returns false, having written nothing, when it is not one.
pub fn paintRow(writer: anytype, lines: []const []const u8, idx: usize, line: []const u8, options: anytype) !bool {
    if (!repl_markdown.shouldUseColor(options)) return false;
    return paintStyledRow(writer, lines, idx, line, options);
}

/// `paintRow` once colour is known to be on.
fn paintStyledRow(writer: anytype, lines: []const []const u8, idx: usize, line: []const u8, options: anytype) !bool {
    if (line.len == 0 or hasMarkdown(line)) return false;
    const start = answerStart(lines, idx) orelse return false;
    if (start + 1 >= lines.len) return false;
    const head = lines[start];
    if (head.len == 0 or !std.ascii.isAlphanumeric(head[0]) or hasMarkdown(head)) return false;
    if (!isRowLine(lines[start + 1])) return false;

    if (idx == start) return paintWhole(writer, repl_markdown.ANSI_BOLD, line);
    if (line[0] != ' ') {
        const heading = idx + 1 < lines.len and isRowLine(lines[idx + 1]);
        return paintWhole(writer, if (heading) repl_markdown.ANSI_BOLD else repl_markdown.ANSI_DIM, line);
    }
    if (!isRowLine(line)) {
        // A deeper indent continues the value above it: a note on that
        // value (what to do about it, what it means), so it is muted.
        const indent = line.len - std.mem.trimStart(u8, line, " ").len;
        try writer.writeAll(line[0..indent]);
        try repl_report.paintNote(writer, line[indent..], options);
        try writer.writeByte('\n');
        return true;
    }
    const body = line[ROW_INDENT.len..];
    try writer.writeAll(ROW_INDENT);
    if (std.mem.indexOf(u8, body, "  ")) |gap| {
        var value_at = gap;
        while (value_at < body.len and body[value_at] == ' ') value_at += 1;
        try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(body[0..gap]);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeAll(body[gap..value_at]);
        try repl_report.paintValue(writer, body[value_at..], options);
    } else {
        try writer.writeAll(body);
    }
    try writer.writeByte('\n');
    return true;
}

fn paintWhole(writer: anytype, sgr: []const u8, line: []const u8) !bool {
    try writer.writeAll(sgr);
    try writer.writeAll(line);
    try writer.writeAll(repl_markdown.ANSI_RESET);
    try writer.writeByte('\n');
    return true;
}

// ── tests ──

const testing = std.testing;

fn build(answer: *Answer) ![]u8 {
    return answer.finish(testing.allocator);
}

test "rows line up their columns and the answer reads title, rows, note" {
    var a = Answer.init(testing.allocator);
    defer a.deinit();
    try a.title("Hooks");
    try a.cells(&.{ "PreToolUse", "Write", "benchtuihookmarker73 --noop" });
    try a.cells(&.{ "Stop", "*", "echo done" });
    try a.note("edit them in .claude/settings.json");
    const text = try build(&a);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "Hooks\n" ++
            "  PreToolUse  Write  benchtuihookmarker73 --noop\n" ++
            "  Stop        *      echo done\n" ++
            "\n" ++
            "edit them in .claude/settings.json",
        text,
    );
}

test "a section starts after a blank line and its rows align on their own" {
    var a = Answer.init(testing.allocator);
    defer a.deinit();
    try a.title("Memory");
    try a.item("none saved");
    try a.section("Instruction files");
    try a.row("project", "CLAUDE.md");
    try a.row("user", "none");
    const text = try build(&a);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "Memory\n  none saved\n\nInstruction files\n  project  CLAUDE.md\n  user     none",
        text,
    );
}

test "values are put on one line and cannot fake a column gap" {
    var a = Answer.init(testing.allocator);
    defer a.deinit();
    try a.title("T");
    try a.row("key  with  gaps", "line one\nline\x1b[31m two\t end");
    try a.cells(&.{ "k", "", "" });
    const text = try build(&a);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("T\n  key with gaps  line one line two end\n  k", text);
}

test "a long note breaks at spaces" {
    var a = Answer.init(testing.allocator);
    defer a.deinit();
    try a.title("T");
    try a.item("x");
    try a.noteWrapped("one two three four five", 9);
    const text = try build(&a);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("T\n  x\n\none two\nthree\nfour five", text);
}

test "summary keeps the first sentence and cuts it with an ellipsis" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Read-only codebase investigation.", summary(&buf, "Read-only codebase investigation. Use for: finding", 60));
    try testing.expectEqualStrings("abcdefghi" ++ ELLIPSIS, summary(&buf, "abcdefghijklmnop", 10));
    try testing.expectEqualStrings("short", summary(&buf, "  short\nsecond line", 10));
}

const answer_lines = [_][]const u8{
    "[[divider:You]]",
    "[[user_block:start]]",
    "/hooks",
    "[[user_block:end]]",
    "Hooks",
    "  PreToolUse  Write  marker --noop",
    "  plain row",
    "      continued value",
    "edit them in .claude/settings.json",
    "",
    "Files",
    "  project  CLAUDE.md",
};

fn paintedRow(buf: []u8, lines: []const []const u8, idx: usize) !?[]const u8 {
    var w = std.Io.Writer.fixed(buf);
    if (!try paintStyledRow(&w, lines, idx, lines[idx], .{})) return null;
    return w.buffered();
}

test "the painter styles a slash command's answer by the shape of its rows" {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("\x1b[1mHooks\x1b[0m\n", (try paintedRow(&buf, &answer_lines, 4)).?);
    try testing.expectEqualStrings("  \x1b[2mPreToolUse\x1b[0m  Write  marker --noop\n", (try paintedRow(&buf, &answer_lines, 5)).?);
    try testing.expectEqualStrings("  plain row\n", (try paintedRow(&buf, &answer_lines, 6)).?);
    try testing.expectEqualStrings("      \x1b[2mcontinued value\x1b[0m\n", (try paintedRow(&buf, &answer_lines, 7)).?);
    try testing.expectEqualStrings("\x1b[2medit them in .claude/settings.json\x1b[0m\n", (try paintedRow(&buf, &answer_lines, 8)).?);
    try testing.expectEqualStrings("\x1b[1mFiles\x1b[0m\n", (try paintedRow(&buf, &answer_lines, 10)).?);
    // A file name is a path, painted as one.
    try testing.expectEqualStrings("  \x1b[2mproject\x1b[0m  " ++ comptime @import("../core/ui_theme.zig").ansi(.dark, .path) ++ "CLAUDE.md\x1b[0m\n", (try paintedRow(&buf, &answer_lines, 11)).?);
    // The echo itself and the markers are not answer rows.
    try testing.expect((try paintedRow(&buf, &answer_lines, 2)) == null);
    try testing.expect((try paintedRow(&buf, &answer_lines, 3)) == null);
}

test "the painter finds the answer past the blank row under the echo" {
    var buf: [512]u8 = undefined;
    const spaced = [_][]const u8{ "[[user_block:start]]", "/hooks", "[[user_block:end]]", "", "Hooks", "  Stop  echo done", "edit them in .claude/settings.json" };
    try testing.expect((try paintedRow(&buf, &spaced, 3)) == null);
    try testing.expectEqualStrings("\x1b[1mHooks\x1b[0m\n", (try paintedRow(&buf, &spaced, 4)).?);
    try testing.expectEqualStrings("  \x1b[2mStop\x1b[0m  echo done\n", (try paintedRow(&buf, &spaced, 5)).?);
    try testing.expectEqualStrings("\x1b[2medit them in .claude/settings.json\x1b[0m\n", (try paintedRow(&buf, &spaced, 6)).?);
}

test "the painter leaves alone what is not a titled answer under a slash command" {
    var buf: [512]u8 = undefined;
    // A prompt, not a slash command.
    const prompt = [_][]const u8{ "[[user_block:start]]", "fix it", "[[user_block:end]]", "Title", "  key  value" };
    try testing.expect((try paintedRow(&buf, &prompt, 3)) == null);
    try testing.expect((try paintedRow(&buf, &prompt, 4)) == null);
    // A one-line answer.
    const one = [_][]const u8{ "[[user_block:start]]", "/theme dark", "[[user_block:end]]", "theme set to dark" };
    try testing.expect((try paintedRow(&buf, &one, 3)) == null);
    // A tool block under a slash command that ran a turn.
    const tool = [_][]const u8{ "[[user_block:start]]", "/review", "[[user_block:end]]", "\xe2\x97\x8f Bash(git diff)", "  \xe2\x94\x94  no output" };
    try testing.expect((try paintedRow(&buf, &tool, 3)) == null);
    try testing.expect((try paintedRow(&buf, &tool, 4)) == null);
    // Markdown the command meant to be rendered as markdown.
    const md = [_][]const u8{ "[[user_block:start]]", "/x", "[[user_block:end]]", "**Title**", "  key  value" };
    try testing.expect((try paintedRow(&buf, &md, 3)) == null);
    // Text under a divider (help, sections) is someone else's.
    const divided = [_][]const u8{ "[[user_block:start]]", "/help", "[[user_block:end]]", "[[divider:Help]]", "Commands", "  /help  show help" };
    try testing.expect((try paintedRow(&buf, &divided, 5)) == null);
}

test "no colour, no painting" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expect(!try paintRow(&w, &answer_lines, 4, answer_lines[4], .{ .color_enabled = false }));
}
