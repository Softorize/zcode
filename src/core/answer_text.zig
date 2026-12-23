//! The plain-text shape of a slash command's answer (zcode brand book, page
//! 06: "Lists/tables in slash-command screens: bold title line, muted key
//! column, plain value column, muted hints").
//!
//!     Conversation exported              title()   what happened
//!       file    notes.md                 row()     muted key, plain value
//!       turns   4
//!       ctrl+o shows the full history    note()    muted: a hint, what to do next
//!
//!     Newline keys                       title()   a later section, after blank()
//!       ctrl+j   always works
//!
//! The answer stays plain text -- print mode, `/copy` and exports read it as
//! written -- and the fullscreen transcript styles it from its shape: under
//! a slash-command echo, `repl_render.renderBrandTranscriptRow` paints a
//! title bold and a row's key column and a note muted (`classify` is the
//! one reading of the shape both sides share).
//!
//! A row is two spaces in, then the key, then two or more spaces, then the
//! value. A key never holds two spaces in a row; a note never holds a gap of
//! two spaces (that would make it a row). A title is any line that is not
//! indented and has a row or note right under it.

const std = @import("std");
const wcwidth = @import("wcwidth.zig");
const figures = @import("figures.zig");

pub const INDENT = "  ";
/// The least space between a key column and its value.
pub const GAP = "  ";

pub fn title(w: anytype, text: []const u8) !void {
    try writeOneLine(w, text);
    try w.writeByte('\n');
}

/// One row: the key padded to `key_cells` (use `keyCells` over every key of
/// the list so the values line up), then the value.
pub fn row(w: anytype, key: []const u8, key_cells: usize, value: []const u8) !void {
    try w.writeAll(INDENT);
    try writeOneLine(w, key);
    var pad = key_cells -| wcwidth.displayWidth(key);
    while (pad > 0) : (pad -= 1) try w.writeByte(' ');
    try w.writeAll(GAP);
    try writeOneLine(w, if (std.mem.trim(u8, value, " \t").len == 0) "-" else value);
    try w.writeByte('\n');
}

/// A muted line under the title: a hint, or what to do next.
pub fn note(w: anytype, text: []const u8) !void {
    try w.writeAll(INDENT);
    try writeOneLine(w, text);
    try w.writeByte('\n');
}

/// The blank line between two sections of one answer.
pub fn blank(w: anytype) !void {
    try w.writeByte('\n');
}

/// The widest of `keys`, in cells: the key column's width.
pub fn keyCells(keys: []const []const u8) usize {
    var widest: usize = 0;
    for (keys) |key| widest = @max(widest, wcwidth.displayWidth(key));
    return widest;
}

/// `text` on one line: newlines and tabs become spaces, and a run of spaces
/// inside it collapses to one so a key or a note never reads as a row.
fn writeOneLine(w: anytype, text: []const u8) !void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var last_space = false;
    for (trimmed) |ch| {
        const c: u8 = if (ch == '\n' or ch == '\r' or ch == '\t') ' ' else ch;
        if (c == ' ' and last_space) continue;
        last_space = c == ' ';
        try w.writeByte(c);
    }
}

pub const Shape = union(enum) {
    /// Not indented: a title when a row or note is right under it.
    title,
    /// `key_end` is where the key stops, `value_start` where the value starts.
    row: struct { key_end: usize, value_start: usize },
    note,
};

/// How a stored line reads as part of an answer, or null when it cannot be
/// part of one (an empty line, deeper indentation, a tool result's
/// connector, a transcript marker).
pub fn classify(line: []const u8) ?Shape {
    if (line.len == 0) return null;
    if (line[0] != ' ') {
        if (std.mem.startsWith(u8, line, "[[")) return null;
        return .title;
    }
    if (line.len <= INDENT.len or !std.mem.startsWith(u8, line, INDENT) or line[INDENT.len] == ' ') return null;
    const body = line[INDENT.len..];
    if (std.mem.startsWith(u8, body, figures.CONNECTOR)) return null;
    const gap = std.mem.indexOf(u8, body, GAP) orelse return .note;
    var value_start = gap;
    while (value_start < body.len and body[value_start] == ' ') value_start += 1;
    if (value_start >= body.len) return .note;
    return .{ .row = .{ .key_end = INDENT.len + gap, .value_start = INDENT.len + value_start } };
}

// ── tests ──

const testing = std.testing;

fn build(buf: []u8) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    try title(&w, "Conversation exported");
    const keys = [_][]const u8{ "file", "turns" };
    const cells = keyCells(&keys);
    try row(&w, "file", cells, "notes.md");
    try row(&w, "turns", cells, "4");
    try note(&w, "ctrl+o shows  the\nfull history");
    return w.buffered();
}

test "an answer is a title, aligned rows and a note" {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "Conversation exported\n" ++
            "  file   notes.md\n" ++
            "  turns  4\n" ++
            "  ctrl+o shows the full history\n",
        try build(&buf),
    );
}

test "classify reads back what the writers wrote" {
    var buf: [512]u8 = undefined;
    var it = std.mem.splitScalar(u8, try build(&buf), '\n');
    try testing.expect(classify(it.next().?).? == .title);
    const file_row = it.next().?;
    const shape = classify(file_row).?;
    try testing.expect(shape == .row);
    try testing.expectEqualStrings("file", file_row[INDENT.len..shape.row.key_end]);
    try testing.expectEqualStrings("notes.md", file_row[shape.row.value_start..]);
    try testing.expect(classify(it.next().?).? == .row);
    try testing.expect(classify(it.next().?).? == .note);
}

test "classify leaves out what cannot be part of an answer" {
    try testing.expect(classify("") == null);
    try testing.expect(classify("    deeper") == null);
    try testing.expect(classify("  " ++ figures.CONNECTOR ++ "  Read 3 lines") == null);
    try testing.expect(classify("[[user_block:end]]") == null);
    try testing.expect(classify("  trailing gap  ").? == .note);
}

test "an empty value still makes a row" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try row(&w, "owner", 5, "");
    try testing.expectEqualStrings("  owner  -\n", w.buffered());
    try testing.expect(classify(std.mem.trimEnd(u8, w.buffered(), "\n")).? == .row);
}
