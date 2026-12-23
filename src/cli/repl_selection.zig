//! Drag-to-select and copy for the fullscreen transcript.
//!
//! The wheel only reaches zcode when the terminal reports the mouse to it,
//! and a terminal that does so stops selecting text itself. So zcode does
//! both jobs: the wheel scrolls, and a left-button drag selects transcript
//! text, which is copied when the button is released.
//!
//! A selection is held in transcript rows, not screen rows, so it stays on
//! its text while the transcript scrolls or a running turn repaints it. The
//! renderer owns the text: it records which rows it painted (`setView`),
//! highlights the selected cells, and, once a drag has ended, extracts the
//! text for whoever handled the mouse to pick up (`takeCopied`).
//!
//! At the prompt the REPL thread handles the mouse; during a turn the spinner
//! thread does. Everything here is behind one mutex.

const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("../core/std_io.zig");
const wcwidth = @import("../core/wcwidth.zig");
const clipboard = @import("../core/clipboard.zig");
const repl_render = @import("repl_render.zig");
const MouseEvent = @import("repl_input.zig").MouseEvent;

/// A cell of the transcript: a row counted from its top, a 0-based column.
pub const Point = struct {
    row: usize,
    col: usize,

    fn before(a: Point, b: Point) bool {
        return a.row < b.row or (a.row == b.row and a.col < b.col);
    }
};

/// The selected cells, both ends included, `start` first.
pub const Range = struct {
    start: Point,
    end: Point,

    /// The selected columns of `row`, end excluded, or null when the row is
    /// outside the selection.
    pub fn columns(self: Range, row: usize) ?struct { from: usize, to: usize } {
        if (row < self.start.row or row > self.end.row) return null;
        return .{
            .from = if (row == self.start.row) self.start.col else 0,
            .to = if (row == self.end.row) self.end.col + 1 else std.math.maxInt(usize),
        };
    }
};

/// Where the last frame put the transcript.
pub const View = struct {
    /// The screen row (1-based) of the first transcript row painted.
    screen_top: usize = 1,
    /// That row, counted from the top of the transcript.
    first_row: usize = 0,
    /// How many transcript rows were painted.
    rows: usize = 0,
};

/// What the caller has to do after a mouse event.
pub const Action = struct {
    /// Paint the frame again.
    repaint: bool = false,
    /// Rows to scroll: positive towards older text. Set while a drag is held
    /// against the top or bottom edge.
    scroll: i32 = 0,
};

const State = struct {
    view: View = .{},
    anchor: ?Point = null,
    head: Point = .{ .row = 0, .col = 0 },
    dragged: bool = false,
    copy_wanted: bool = false,
    copied: ?[]u8 = null,
};

var mutex: std.Io.Mutex = .init;
var state: State = .{};

fn lock() void {
    mutex.lockUncancelable(rt.io);
}

fn unlock() void {
    mutex.unlock(rt.io);
}

pub fn setView(view: View) void {
    lock();
    defer unlock();
    state.view = view;
}

/// The current selection, or null when nothing is selected.
pub fn range() ?Range {
    lock();
    defer unlock();
    return rangeLocked();
}

fn rangeLocked() ?Range {
    const anchor = state.anchor orelse return null;
    if (!state.dragged) return null;
    return if (state.head.before(anchor))
        .{ .start = state.head, .end = anchor }
    else
        .{ .start = anchor, .end = state.head };
}

/// Drop the selection. Returns whether there was one to unpaint.
pub fn clear() bool {
    lock();
    defer unlock();
    const had = rangeLocked() != null;
    state.anchor = null;
    state.dragged = false;
    state.copy_wanted = false;
    return had;
}

const BUTTON_MASK: u32 = 0x03;
const MOTION_BIT: u32 = 0x20;

/// Take one mouse event (never a wheel event).
pub fn handleMouse(ev: MouseEvent) Action {
    lock();
    defer unlock();
    // The left button only; a plain click or a drag with another one is the
    // terminal's or nobody's.
    if ((ev.button & BUTTON_MASK) != 0) return .{};
    const view = state.view;
    const row: usize = ev.row;
    const col: usize = @as(usize, ev.col) -| 1;

    if (ev.action == .release) {
        const selected = rangeLocked() != null;
        if (!selected) state.anchor = null;
        state.copy_wanted = selected;
        return .{ .repaint = selected };
    }

    if ((ev.button & MOTION_BIT) == 0) {
        const had = rangeLocked() != null;
        state.dragged = false;
        state.copy_wanted = false;
        const inside = view.rows > 0 and row >= view.screen_top and row < view.screen_top + view.rows;
        state.anchor = if (inside) .{ .row = view.first_row + (row - view.screen_top), .col = col } else null;
        return .{ .repaint = had };
    }

    const anchor = state.anchor orelse return .{};
    if (view.rows == 0) return .{};
    const last = view.rows - 1;
    const above = row < view.screen_top;
    const below = row > view.screen_top + last;
    const head: Point = .{
        .row = view.first_row + @min(row -| view.screen_top, last),
        .col = if (above) 0 else if (below) std.math.maxInt(u32) else col,
    };
    if (!state.dragged and std.meta.eql(head, anchor)) return .{};
    const moved = !state.dragged or !std.meta.eql(head, state.head);
    state.dragged = true;
    state.head = head;
    const scroll: i32 = if (row <= view.screen_top and view.first_row > 0) 1 else if (below) -1 else 0;
    return .{ .repaint = moved or scroll != 0, .scroll = scroll };
}

/// Whether the renderer should extract the selected text now. True once per
/// finished drag.
pub fn takeCopyRequest() ?Range {
    lock();
    defer unlock();
    if (!state.copy_wanted) return null;
    state.copy_wanted = false;
    return rangeLocked();
}

/// Hand over extracted text, allocated with `rt.gpa`.
pub fn setCopied(text: []u8) void {
    lock();
    defer unlock();
    if (state.copied) |old| rt.gpa.free(old);
    state.copied = text;
}

fn takeCopied() ?[]u8 {
    lock();
    defer unlock();
    defer state.copied = null;
    return state.copied;
}

/// Put text a finished drag selected on the clipboard. Returns the notice to
/// show, written into `buf`, or null when there was nothing to copy.
pub fn copyPending(buf: []u8) ?[]const u8 {
    const text = takeCopied() orelse return null;
    defer rt.gpa.free(text);
    if (text.len == 0) return null;
    // Over ssh the clipboard that matters is the terminal's, not this
    // machine's: OSC 52 asks the terminal to set it.
    const env = @import("../core/env.zig");
    if (env.getenv("SSH_CONNECTION") != null or env.getenv("SSH_TTY") != null) {
        writeOsc52(text) catch return "Could not copy the selection";
        return std.fmt.bufPrint(buf, "Copied {d} characters", .{charCount(text)}) catch "Copied";
    }
    const status = clipboard.copyText(rt.gpa, text) catch return "Could not copy the selection";
    defer rt.gpa.free(status);
    if (!std.mem.startsWith(u8, status, "copied")) return "Could not copy: no clipboard command found";
    return std.fmt.bufPrint(buf, "Copied {d} characters", .{charCount(text)}) catch "Copied";
}

fn writeOsc52(text: []const u8) !void {
    const encoder = std.base64.standard.Encoder;
    const encoded = try rt.gpa.alloc(u8, encoder.calcSize(text.len));
    defer rt.gpa.free(encoded);
    _ = encoder.encode(encoded, text);
    const seq = try std.fmt.allocPrint(rt.gpa, "\x1b]52;c;{s}\x07", .{encoded});
    defer rt.gpa.free(seq);
    var sent: usize = 0;
    while (sent < seq.len) {
        const n = std.c.write(std.Io.File.stdout().handle, seq.ptr + sent, seq.len - sent);
        if (n <= 0) return error.WriteFailed;
        sent += @intCast(n);
    }
}

fn charCount(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// The length of the escape sequence at the start of `bytes`.
fn escapeLen(bytes: []const u8) usize {
    if (bytes.len < 2) return bytes.len;
    switch (bytes[1]) {
        '[' => {
            var i: usize = 2;
            while (i < bytes.len) : (i += 1) {
                if (bytes[i] >= 0x40 and bytes[i] <= 0x7e) return i + 1;
            }
            return bytes.len;
        },
        ']' => {
            var i: usize = 2;
            while (i < bytes.len) : (i += 1) {
                if (bytes[i] == 0x07) return i + 1;
                if (bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') return i + 2;
            }
            return bytes.len;
        },
        else => return 2,
    }
}

fn charLen(bytes: []const u8) usize {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch 1;
    return @min(n, bytes.len);
}

/// The cells one character takes, by the rule the transcript was laid out
/// with. `wcwidth` alone counts dingbats such as the prompt glyph as two,
/// which would put every selection on such a row one column off.
fn cellsOf(char: []const u8) usize {
    const cp = std.unicode.utf8Decode(char) catch return 1;
    if (repl_render.isWideCodepoint(cp)) return 2;
    return @min(1, wcwidth.displayWidth(char));
}

const INVERSE_ON = "\x1b[7m";
const INVERSE_OFF = "\x1b[27m";

/// Write one painted row with the cells `from..to` in inverse video. The
/// row's own styling is kept; since a style reset inside the selection would
/// end the inverse too, it is switched on again after every one.
pub fn writeHighlightedRow(writer: anytype, row: []const u8, from: usize, to: usize) !void {
    var i: usize = 0;
    var cell: usize = 0;
    var on = false;
    while (i < row.len) {
        if (row[i] == 0x1b) {
            const n = escapeLen(row[i..]);
            try writer.writeAll(row[i .. i + n]);
            if (on and row[i + n - 1] == 'm') try writer.writeAll(INVERSE_ON);
            i += n;
            continue;
        }
        const n = charLen(row[i..]);
        const want = cell >= from and cell < to;
        if (want != on) {
            try writer.writeAll(if (want) INVERSE_ON else INVERSE_OFF);
            on = want;
        }
        try writer.writeAll(row[i .. i + n]);
        cell += cellsOf(row[i .. i + n]);
        i += n;
    }
    if (on) try writer.writeAll(INVERSE_OFF);
}

/// Append the text of the cells `from..to` of one painted row: no escape
/// sequences, no padding at the end.
pub fn appendRowText(out: *std_io.StringBuilder, row: []const u8, from: usize, to: usize) !void {
    const start = out.items().len;
    var i: usize = 0;
    var cell: usize = 0;
    while (i < row.len and cell < to) {
        if (row[i] == 0x1b) {
            i += escapeLen(row[i..]);
            continue;
        }
        const n = charLen(row[i..]);
        if (cell >= from and row[i] >= 0x20) try out.appendSlice(row[i .. i + n]);
        cell += cellsOf(row[i .. i + n]);
        i += n;
    }
    const kept = std.mem.trimEnd(u8, out.items()[start..], " ").len;
    out.shrinkRetainingCapacity(start + kept);
}

const testing = std.testing;

fn resetForTest(view: View) void {
    _ = clear();
    if (takeCopied()) |old| rt.gpa.free(old);
    setView(view);
}

fn mouse(button: u32, action: @TypeOf(@as(MouseEvent, undefined).action), col: u32, row: u32) MouseEvent {
    return .{ .button = button, .action = action, .col = col, .row = row };
}

test "a drag selects transcript cells and asks for a copy once, on release" {
    resetForTest(.{ .screen_top = 2, .first_row = 10, .rows = 5 });
    defer _ = clear();
    _ = handleMouse(mouse(0, .press, 3, 3));
    try testing.expect(range() == null);
    try testing.expect(handleMouse(mouse(32, .press, 6, 4)).repaint);
    const r = range().?;
    try testing.expectEqual(Point{ .row = 11, .col = 2 }, r.start);
    try testing.expectEqual(Point{ .row = 12, .col = 5 }, r.end);
    try testing.expect(takeCopyRequest() == null);
    try testing.expect(handleMouse(mouse(0, .release, 6, 4)).repaint);
    try testing.expect(takeCopyRequest() != null);
    try testing.expect(takeCopyRequest() == null);
    // The highlight stays until the next click.
    try testing.expect(range() != null);
    try testing.expect(handleMouse(mouse(0, .press, 1, 2)).repaint);
    try testing.expect(range() == null);
}

test "a click without a drag, and other buttons, select nothing" {
    resetForTest(.{ .screen_top = 1, .first_row = 0, .rows = 5 });
    _ = handleMouse(mouse(0, .press, 3, 3));
    _ = handleMouse(mouse(32, .press, 3, 3));
    _ = handleMouse(mouse(0, .release, 3, 3));
    try testing.expect(range() == null and takeCopyRequest() == null);
    _ = handleMouse(mouse(2, .press, 1, 1));
    _ = handleMouse(mouse(34, .press, 4, 4));
    try testing.expect(range() == null);
    // A press below the transcript (the composer) starts nothing.
    _ = handleMouse(mouse(0, .press, 3, 20));
    _ = handleMouse(mouse(32, .press, 3, 2));
    try testing.expect(range() == null);
}

test "a drag backwards is ordered, and one held at an edge scrolls" {
    resetForTest(.{ .screen_top = 2, .first_row = 10, .rows = 5 });
    defer _ = clear();
    _ = handleMouse(mouse(0, .press, 5, 5));
    try testing.expectEqual(@as(i32, 1), handleMouse(mouse(32, .press, 2, 1)).scroll);
    const r = range().?;
    try testing.expectEqual(@as(usize, 10), r.start.row);
    try testing.expectEqual(@as(usize, 13), r.end.row);
    try testing.expectEqual(@as(i32, -1), handleMouse(mouse(32, .press, 2, 9)).scroll);
    try testing.expectEqual(@as(usize, 14), range().?.end.row);
}

test "the highlight survives a style reset inside it and counts cells, not bytes" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try writeHighlightedRow(out.writer(), "\x1b[1m\xe2\x97\x8f\x1b[0m abc", 0, 3);
    try testing.expectEqualStrings("\x1b[1m\x1b[7m\xe2\x97\x8f\x1b[0m\x1b[7m a\x1b[27mbc", out.items());
}

test "copied text has no escapes and no padding" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try appendRowText(&out, "\x1b[2m\xe2\x9d\xaf\x1b[22m hi there      \x1b[0m", 2, std.math.maxInt(usize));
    try testing.expectEqualStrings("hi there", out.items());
}
