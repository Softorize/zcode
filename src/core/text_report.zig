//! The shape a slash command's text answer takes in the transcript (zcode
//! brand book, page 06: "Lists/tables in slash-command screens: bold title
//! line, muted key column, plain value column, muted hints").
//!
//! The transcript stores plain text, so the answer carries no colour of its
//! own; `cli/repl_report.zig` recognises the shape below and paints it:
//!
//!     Usage                                title     bold
//!       model          claude-sonnet-4-5   row       muted key, plain value
//!       context        200k tokens
//!
//!     Session                              section   bold (a title further down)
//!       input          913 tokens
//!
//!     /compact shrinks the history         hint      muted
//!
//! Rules the painter relies on:
//!   - a row is two spaces, a key that starts with a letter or digit and
//!     holds no double space, at least two spaces, then the value;
//!   - a title or section sits at column 0 and is followed by a row;
//!   - a hint sits at column 0 after a blank line that follows a row.
//! Every row's value starts on the same column.

const std = @import("std");
const std_io = @import("std_io.zig");
const wcwidth = @import("wcwidth.zig");

/// The key column never grows past this; a longer key pushes only its own
/// value to the right.
pub const KEY_COLUMN_MAX: usize = 24;

const Kind = enum { title, section, row, text, hint, blank, bullet };

const Item = struct {
    kind: Kind,
    key: []const u8 = "",
    value: []const u8 = "",
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    items: std.array_list.Managed(Item),

    pub fn init(allocator: std.mem.Allocator) Report {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .items = std.array_list.Managed(Item).init(allocator),
        };
    }

    pub fn deinit(self: *Report) void {
        self.items.deinit();
        self.arena.deinit();
    }

    fn own(self: *Report, text_in: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, text_in);
    }

    /// The bold first line.
    pub fn title(self: *Report, text_in: []const u8) !void {
        try self.items.append(.{ .kind = .title, .value = try self.own(text_in) });
    }

    /// A bold label further down, after a blank line.
    pub fn section(self: *Report, text_in: []const u8) !void {
        try self.items.append(.{ .kind = .section, .value = try self.own(text_in) });
    }

    /// One key/value row. Newlines in the value continue on the value
    /// column.
    pub fn row(self: *Report, key: []const u8, value: []const u8) !void {
        try self.items.append(.{ .kind = .row, .key = try self.own(key), .value = try self.own(value) });
    }

    pub fn rowFmt(self: *Report, key: []const u8, comptime fmt: []const u8, args: anytype) !void {
        const value = try std.fmt.allocPrint(self.arena.allocator(), fmt, args);
        try self.items.append(.{ .kind = .row, .key = try self.own(key), .value = value });
    }

    /// A plain line indented like a row, with no key (an empty state, a
    /// note that belongs to the section above).
    pub fn text(self: *Report, text_in: []const u8) !void {
        try self.items.append(.{ .kind = .text, .value = try self.own(text_in) });
    }

    pub fn textFmt(self: *Report, comptime fmt: []const u8, args: anytype) !void {
        const value = try std.fmt.allocPrint(self.arena.allocator(), fmt, args);
        try self.items.append(.{ .kind = .text, .value = value });
    }

    /// A `"  · text"` row: one item of a list under a title or section.
    pub fn bullet(self: *Report, text_in: []const u8) !void {
        try self.items.append(.{ .kind = .bullet, .value = try self.own(text_in) });
    }

    /// A muted line at the end: what to do next. Consecutive hints share
    /// one blank line above them.
    pub fn hint(self: *Report, text_in: []const u8) !void {
        try self.items.append(.{ .kind = .hint, .value = try self.own(text_in) });
    }

    pub fn hintFmt(self: *Report, comptime fmt: []const u8, args: anytype) !void {
        const value = try std.fmt.allocPrint(self.arena.allocator(), fmt, args);
        try self.items.append(.{ .kind = .hint, .value = value });
    }

    pub fn blank(self: *Report) !void {
        try self.items.append(.{ .kind = .blank });
    }

    /// The cells the key column takes.
    fn keyColumn(self: *const Report) usize {
        var widest: usize = 0;
        for (self.items.items) |item| {
            if (item.kind != .row) continue;
            const cells = wcwidth.displayWidth(item.key);
            if (cells <= KEY_COLUMN_MAX) widest = @max(widest, cells);
        }
        return widest;
    }

    /// Write the report, one line per item, ending with a newline.
    pub fn write(self: *const Report, w: *std.Io.Writer) !void {
        const key_cells = self.keyColumn();
        var prev: ?Kind = null;
        for (self.items.items) |item| {
            switch (item.kind) {
                .title => {
                    if (prev != null) try w.writeByte('\n');
                    try w.print("{s}\n", .{item.value});
                },
                .section => {
                    if (prev != null and prev.? != .blank) try w.writeByte('\n');
                    try w.print("{s}\n", .{item.value});
                },
                .row => {
                    try w.writeAll("  ");
                    try w.writeAll(item.key);
                    const cells = wcwidth.displayWidth(item.key);
                    const pad = if (cells < key_cells) key_cells - cells else 0;
                    try w.splatByteAll(' ', pad + 2);
                    var lines = std.mem.splitScalar(u8, item.value, '\n');
                    var first = true;
                    while (lines.next()) |value_line| {
                        if (!first) try w.splatByteAll(' ', 2 + @max(key_cells, cells) + 2);
                        try w.print("{s}\n", .{value_line});
                        first = false;
                    }
                },
                .text => try w.print("  {s}\n", .{item.value}),
                .bullet => try w.print("  \xc2\xb7 {s}\n", .{item.value}),
                .hint => {
                    if (prev != null and prev.? != .hint and prev.? != .blank) try w.writeByte('\n');
                    try w.print("{s}\n", .{item.value});
                },
                .blank => try w.writeByte('\n'),
            }
            prev = item.kind;
        }
    }

    /// The report as an owned string (no trailing newline, like the other
    /// command answers).
    pub fn toOwnedText(self: *const Report, allocator: std.mem.Allocator) ![]u8 {
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        try self.write(out.writer());
        while (out.items().len > 0 and out.items()[out.items().len - 1] == '\n') _ = out.pop();
        return out.toOwnedSlice();
    }
};

/// The value of the `n`th (0-based) row keyed `key` in report text, or null.
/// For tests and callers that read a report back without depending on how
/// wide its key column came out.
pub fn rowValue(text_in: []const u8, key: []const u8, n: usize) ?[]const u8 {
    var seen: usize = 0;
    var lines = std.mem.splitScalar(u8, text_in, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  ")) continue;
        const rest = line[2..];
        if (!std.mem.startsWith(u8, rest, key)) continue;
        const after = rest[key.len..];
        if (!std.mem.startsWith(u8, after, "  ")) continue;
        if (seen == n) return std.mem.trim(u8, after, " ");
        seen += 1;
    }
    return null;
}

const testing = std.testing;

test "rowValue reads a row back whatever the key column's width" {
    const text_in = "T\n  a         1\n  bb  2\n\nS\n  a  3";
    try testing.expectEqualStrings("1", rowValue(text_in, "a", 0).?);
    try testing.expectEqualStrings("3", rowValue(text_in, "a", 1).?);
    try testing.expectEqualStrings("2", rowValue(text_in, "bb", 0).?);
    try testing.expect(rowValue(text_in, "a", 2) == null);
    try testing.expect(rowValue(text_in, "b", 0) == null);
}

test "rows line their values up on one column" {
    var r = Report.init(testing.allocator);
    defer r.deinit();
    try r.title("Usage");
    try r.row("model", "claude");
    try r.row("context window", "200k");
    try r.section("Session");
    try r.rowFmt("input", "{d} tokens", .{913});
    try r.hint("/compact shrinks the history");
    const out = try r.toOwnedText(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "Usage\n" ++
            "  model           claude\n" ++
            "  context window  200k\n" ++
            "\n" ++
            "Session\n" ++
            "  input           913 tokens\n" ++
            "\n" ++
            "/compact shrinks the history",
        out,
    );
}

test "a multi-line value continues on the value column" {
    var r = Report.init(testing.allocator);
    defer r.deinit();
    try r.title("T");
    try r.row("key", "one\ntwo");
    const out = try r.toOwnedText(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("T\n  key  one\n       two", out);
}

test "a key wider than the column cap only pushes its own value" {
    var r = Report.init(testing.allocator);
    defer r.deinit();
    try r.row("a", "1");
    try r.row("a-very-long-key-that-is-way-too-wide", "2");
    const out = try r.toOwnedText(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("  a  1\n  a-very-long-key-that-is-way-too-wide  2", out);
}

test "consecutive hints share one blank line" {
    var r = Report.init(testing.allocator);
    defer r.deinit();
    try r.row("k", "v");
    try r.hint("first");
    try r.hint("second");
    try r.text("note");
    const out = try r.toOwnedText(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("  k  v\n\nfirst\nsecond\n  note", out);
}
