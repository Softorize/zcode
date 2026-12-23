//! The brand dialog panel: the chrome every fullscreen dialog, menu and
//! picker shares (zcode brand book, page 06, "Dialogs, menus, pickers").
//!
//! A panel replaces the composer area while it is open. It sits on the
//! composer's lower rule and grows upwards; the status line below it is never
//! touched, so it stays on the last row:
//!
//!     ──────────────────────────  rule(.accent)      mint
//!     Bash command                title(.decision)   bold, sand when it asks for a decision
//!     Create a marker file        subject()          muted, one line
//!                                 blank()
//!       mkdir -p out              text() / wrapped() plain content, or painted() rows
//!                                 blank()
//!     Do you want to proceed?     text()
//!     ❯ 1. Yes                    option()           selected: mint pointer and label
//!       2. No                     option()           others: two-space indent, plain
//!                                 blank()
//!     enter to confirm · esc …    hint()             muted
//!     ──────────────────────────  rule(.accent_dim)  mint-dim
//!     <status line>               (not part of the panel)
//!
//! No box, no side rails, no bracket tags. Every escape comes from a
//! `ui_theme` role through a `Style`, so every theme keeps working, and with
//! colour off (NO_COLOR) the rows keep their bold, dim and inverse while a
//! dumb terminal gets plain text.
//!
//! Usage: build the rows into a `Panel`, then show them with a `Surface`,
//! which remembers how many rows it painted so a shorter repaint or `clear`
//! wipes exactly what is on screen:
//!
//!     var surface = repl_panel.Surface{ .bottom_margin_rows = margin };
//!     var panel = repl_panel.Panel.init(repl_panel.activeStyle(), cols);
//!     panel.rule(.accent);
//!     panel.title("Bash command", .decision);
//!     panel.option(.{ .label = "Yes", .number = 1, .selected = true });
//!     panel.hint("enter to confirm" ++ repl_panel.HINT_SEP ++ "esc to cancel");
//!     panel.rule(.accent_dim);
//!     surface.paint(&panel);
//!     ...
//!     surface.clear();
//!
//! Every row helper clips to the panel's width (one cell short of the
//! terminal, so the last column never triggers an autowrap) and strips
//! control bytes and ANSI escapes from the text it is given. `painted()` is
//! the one exception: it takes a row the caller has already styled and
//! measured.

const std = @import("std");
const ui_theme = @import("../core/ui_theme.zig");
const wcwidth = @import("../core/wcwidth.zig");
const repl_spinner = @import("repl_spinner.zig");
const repl_markdown = @import("repl_markdown.zig");
const repl_input = @import("repl_input.zig");

/// `❯` -- the prompt glyph, reused as the selected-option pointer.
pub const POINTER = "\xe2\x9d\xaf";
/// `─` -- the one rule glyph.
pub const RULE = "\xe2\x94\x80";
/// `…` -- marks text cut at the panel edge.
pub const ELLIPSIS = "\xe2\x80\xa6";
/// ` · ` -- separates the parts of a hint row.
pub const HINT_SEP = " \xc2\xb7 ";

/// Most rows one panel holds. More than any terminal is tall in practice;
/// rows past it are dropped.
pub const MAX_ROWS: usize = 96;

/// The narrowest a description column may be before a wrapped option puts
/// its description under the label instead of beside it.
const DESCRIPTION_MIN_CELLS: usize = 24;

/// The theme and the styling a panel paints with: `ui_theme.Style`, which
/// knows whether colour and text attributes may be emitted (NO_COLOR keeps
/// the attributes, TERM=dumb drops everything).
pub const Style = ui_theme.Style;

/// The style dialogs paint with when the code drawing them has no options
/// value at hand (overlay loops are called with a bottom margin, not the
/// REPL's options): the session's active style. The REPL sets it at startup
/// and whenever the theme changes.
pub fn setActiveStyle(style: Style) void {
    ui_theme.setActiveStyle(style);
}

pub fn activeStyle() Style {
    return ui_theme.activeStyle();
}

pub const RuleTone = enum {
    /// Mint: the rule that opens a panel (the composer's upper rule).
    accent,
    /// Mint-dim: the rule that closes a panel (the composer's lower rule).
    accent_dim,
    /// Border colour: a divider inside a panel.
    border,
};

pub const TitleTone = enum {
    /// Bold, default colour.
    plain,
    /// Bold sand: the panel asks for a decision (an approval, a question).
    decision,
};

pub const TextTone = enum {
    plain,
    /// Secondary text: hints, arguments, explanations.
    muted,
    /// Sand: a warning the person should read before deciding.
    warning,
};

/// One entry of an option list.
pub const Option = struct {
    label: []const u8,
    selected: bool = false,
    /// When set, a muted `N. ` precedes the label.
    number: ?usize = null,
    /// Muted text after the label, two spaces after it (or after the
    /// `label_cells` column when that is wider).
    description: []const u8 = "",
    /// Pad the label to this many cells so a list's descriptions line up.
    /// 0 = no padding.
    label_cells: usize = 0,
    /// Wrap a label too long for the row onto more rows, hanging under its
    /// first word, instead of cutting it with `…` (at most
    /// `OPTION_WRAP_MAX_ROWS` rows; the last is cut). A description goes on
    /// the description column and wraps there, or under the label when the
    /// column has no room. For a short list whose labels are the answer (a
    /// dialog's options); a scrolled picker keeps one row per entry.
    wrap: bool = false,
};

/// Most rows a wrapping option's label takes: a "don't ask again" row
/// naming two rules needs a third on a 50-column terminal.
pub const OPTION_WRAP_MAX_ROWS: usize = 3;

/// A panel's rows, painted and clipped, in top-to-bottom order.
pub const Panel = struct {
    style: Style,
    /// Cells a row of text may use: one short of the terminal width.
    width: usize,
    /// The terminal width. Rules run across all of it, like the composer's.
    cols: usize,
    buf: [16 * 1024]u8 = undefined,
    len: usize = 0,
    starts: [MAX_ROWS]usize = undefined,
    ends: [MAX_ROWS]usize = undefined,
    count: usize = 0,
    // Scratch state for the row being built.
    row_start: usize = 0,
    row_cells: usize = 0,
    row_styled: bool = false,

    pub fn init(style: Style, cols: usize) Panel {
        return .{ .style = style, .width = if (cols > 1) cols - 1 else 1, .cols = @max(cols, 1) };
    }

    pub fn rowCount(self: *const Panel) usize {
        return self.count;
    }

    pub fn row(self: *const Panel, index: usize) []const u8 {
        return self.buf[self.starts[index]..self.ends[index]];
    }

    /// A rule across the whole terminal width, like the composer's.
    pub fn rule(self: *Panel, tone: RuleTone) void {
        if (!self.begin()) return;
        self.styleOn(switch (tone) {
            .accent => self.style.sgr(.brand_accent),
            .accent_dim => self.style.sgr(.brand_accent_dim),
            .border => self.style.sgr(.border),
        });
        var i: usize = 0;
        while (i < self.cols) : (i += 1) self.raw(RULE);
        self.row_cells = self.cols;
        self.end();
    }

    /// The panel's title: bold, and sand when it asks for a decision.
    pub fn title(self: *Panel, text_in: []const u8, tone: TitleTone) void {
        if (!self.begin()) return;
        self.styleOn(self.style.sgr(.bold));
        if (tone == .decision) self.styleOn(self.style.sgr(.decision));
        self.clipped(text_in);
        self.end();
    }

    /// A muted one-line subject under the title.
    pub fn subject(self: *Panel, text_in: []const u8) void {
        self.line(0, text_in, .muted);
    }

    /// One row of content, `indent` cells in, cut with `…` at the edge.
    pub fn text(self: *Panel, indent: usize, text_in: []const u8) void {
        self.line(indent, text_in, .plain);
    }

    /// One row of content in a tone.
    pub fn line(self: *Panel, indent: usize, text_in: []const u8, tone: TextTone) void {
        if (!self.begin()) return;
        self.pad(indent);
        self.toneOn(tone);
        self.clipped(text_in);
        self.end();
    }

    /// `text_in` wrapped at word boundaries onto at most `max_rows` rows,
    /// `indent` cells in; newlines in it start new rows. When it does not
    /// fit, the last row ends with `…`. Returns the rows added.
    pub fn wrapped(self: *Panel, indent: usize, text_in: []const u8, tone: TextTone, max_rows: usize) usize {
        if (max_rows == 0) return 0;
        var clean_buf: [8 * 1024]u8 = undefined;
        const clean = sanitize(text_in, &clean_buf, true);
        const avail = if (self.width > indent) self.width - indent else 1;
        var added: usize = 0;
        var rest = std.mem.trimEnd(u8, clean, " \n");
        while (rest.len > 0 and added < max_rows) {
            const piece = nextWrapPiece(rest, avail);
            const remaining = std.mem.trimStart(u8, rest[piece.next..], " ");
            const last_row = added + 1 == max_rows;
            if (last_row and remaining.len > 0) {
                // Cut here and say so.
                if (!self.begin()) return added;
                self.pad(indent);
                self.toneOn(tone);
                const room = if (avail > 1) avail - 1 else 0;
                const shown = wcwidth.truncateToWidth(std.mem.trimEnd(u8, rest[0..piece.end], " "), room);
                self.raw(shown);
                self.raw(ELLIPSIS);
                self.row_cells += wcwidth.displayWidth(shown) + 1;
                self.end();
                return added + 1;
            }
            if (!self.begin()) return added;
            self.pad(indent);
            self.toneOn(tone);
            const shown = wcwidth.truncateToWidth(rest[0..piece.end], avail);
            self.raw(shown);
            self.row_cells += wcwidth.displayWidth(shown);
            self.end();
            added += 1;
            rest = remaining;
            if (rest.len > 0 and rest[0] == '\n') rest = rest[1..];
        }
        return added;
    }

    /// An empty row.
    pub fn blank(self: *Panel) void {
        if (!self.begin()) return;
        self.end();
    }

    /// A row the caller has already styled. It must fit `width` cells and
    /// hold no cursor movement or newline.
    pub fn painted(self: *Panel, bytes: []const u8) void {
        if (!self.begin()) return;
        self.raw(bytes);
        self.row_styled = std.mem.indexOfScalar(u8, bytes, 0x1b) != null;
        self.end();
    }

    /// One option: `❯ ` and a mint label when selected, two spaces and a
    /// plain label otherwise; a muted `N. ` before the label when numbered
    /// and a muted description after it.
    pub fn option(self: *Panel, opt: Option) void {
        if (opt.wrap) return self.optionWrapped(opt);
        if (!self.begin()) return;
        if (opt.selected) {
            self.styleOn(self.style.sgr(.brand_accent));
            self.raw(POINTER);
            self.raw(" ");
            self.row_cells += 2;
            self.styleOff();
        } else {
            self.pad(2);
        }
        if (opt.number) |n| {
            var num_buf: [24]u8 = undefined;
            const num = std.fmt.bufPrint(&num_buf, "{d}. ", .{n}) catch "";
            self.styleOn(self.style.sgr(.dim));
            self.clipped(num);
            self.styleOff();
        }
        const label_start = self.row_cells;
        if (opt.selected) self.styleOn(self.style.sgr(.brand_accent));
        self.clipped(opt.label);
        if (opt.selected) self.styleOff();
        if (opt.description.len > 0 and self.row_cells + 2 < self.width) {
            const label_end = label_start + opt.label_cells;
            const gap: usize = if (opt.label_cells > 0 and label_end > self.row_cells) label_end - self.row_cells + 2 else 2;
            self.pad(@min(gap, self.width - self.row_cells));
            self.styleOn(self.style.sgr(.dim));
            self.clipped(opt.description);
        }
        self.end();
    }

    /// How many rows `option(opt)` adds: one, or more for a wrapping option
    /// that does not fit its row. Counted by painting it, so the count and
    /// the paint cannot disagree.
    pub fn optionRows(self: *const Panel, opt: Option) usize {
        if (!opt.wrap) return 1;
        var scratch = Panel.init(self.style, self.cols);
        scratch.optionWrapped(opt);
        return @max(scratch.rowCount(), 1);
    }

    /// `option` with the label wrapped at word boundaries: every row after
    /// the first starts under the label's first word, so a long option reads
    /// whole. After `OPTION_WRAP_MAX_ROWS` rows the rest of the label is cut
    /// with `…`. A description goes on the list's description column (or two
    /// cells after the label) and wraps on that column; when the column has
    /// no room left it goes on rows of its own under the label. Muted, as on
    /// one row.
    fn optionWrapped(self: *Panel, opt: Option) void {
        var num_buf: [24]u8 = undefined;
        const num = if (opt.number) |n| (std.fmt.bufPrint(&num_buf, "{d}. ", .{n}) catch "") else "";
        const hang = 2 + num.len;
        const avail = if (self.width > hang + 4) self.width - hang else 4;
        var clean_buf: [4 * 1024]u8 = undefined;
        var rest = std.mem.trim(u8, sanitize(opt.label, &clean_buf, false), " ");
        var desc_buf: [4 * 1024]u8 = undefined;
        var desc = std.mem.trim(u8, sanitize(opt.description, &desc_buf, false), " ");
        var first = true;
        var label_rows: usize = 0;
        while (first or rest.len > 0) {
            if (!self.begin()) return;
            if (first) {
                if (opt.selected) {
                    self.styleOn(self.style.sgr(.brand_accent));
                    self.raw(POINTER);
                    self.raw(" ");
                    self.row_cells += 2;
                    self.styleOff();
                } else {
                    self.pad(2);
                }
                if (num.len > 0) {
                    self.styleOn(self.style.sgr(.dim));
                    self.raw(num);
                    self.row_cells += num.len;
                    self.styleOff();
                }
            } else {
                self.pad(hang);
            }
            first = false;
            label_rows += 1;
            const piece = nextWrapPiece(rest, avail);
            const remaining = std.mem.trimStart(u8, rest[piece.next..], " ");
            if (opt.selected) self.styleOn(self.style.sgr(.brand_accent));
            if (label_rows == OPTION_WRAP_MAX_ROWS and remaining.len > 0) {
                // The last row the label may take: the rest, cut.
                self.clipped(rest);
                rest = "";
            } else {
                const shown = wcwidth.truncateToWidth(rest[0..piece.end], avail);
                self.raw(shown);
                self.row_cells += wcwidth.displayWidth(shown);
                rest = remaining;
            }
            if (opt.selected) self.styleOff();
            if (rest.len > 0 or desc.len == 0) {
                self.end();
                continue;
            }
            // The description, on its column: the list's when the label took
            // one row, else two cells after the label.
            const column = 2 + (if (label_rows == 1 and opt.label_cells > 0) @max(hang + opt.label_cells, self.row_cells) else self.row_cells);
            if (column + DESCRIPTION_MIN_CELLS > self.width and column + wcwidth.displayWidth(desc) > self.width) break;
            const desc_avail = self.width - column;
            var desc_first = true;
            while (desc.len > 0) {
                if (!desc_first) {
                    self.end();
                    if (!self.begin()) return;
                }
                self.pad(column - self.row_cells);
                desc_first = false;
                const d = nextWrapPiece(desc, desc_avail);
                const d_shown = wcwidth.truncateToWidth(desc[0..d.end], desc_avail);
                self.styleOn(self.style.sgr(.dim));
                self.raw(d_shown);
                self.row_cells += wcwidth.displayWidth(d_shown);
                desc = std.mem.trimStart(u8, desc[d.next..], " ");
            }
            self.end();
            return;
        }
        // No room beside the label: the description under it.
        if (desc.len > 0) {
            self.end();
            _ = self.wrapped(hang + 2, desc, .muted, 4);
        }
    }

    /// The muted hint row: the keys the panel answers to.
    pub fn hint(self: *Panel, text_in: []const u8) void {
        self.line(0, text_in, .muted);
    }

    /// One row of a key/value list, two cells in: the key muted and padded
    /// to `key_cells` (the widest key of the list, so the values line up),
    /// two spaces, then the value plain.
    pub fn keyValue(self: *Panel, key: []const u8, key_cells: usize, value: []const u8) void {
        if (!self.begin()) return;
        self.pad(2);
        self.styleOn(self.style.sgr(.dim));
        const key_start = self.row_cells;
        self.clipped(key);
        self.pad((key_start + key_cells) -| self.row_cells);
        self.styleOff();
        self.pad(2);
        self.clipped(value);
        self.end();
    }

    // ── row building ──

    fn begin(self: *Panel) bool {
        if (self.count >= MAX_ROWS) return false;
        self.row_start = self.len;
        self.row_cells = 0;
        self.row_styled = false;
        return true;
    }

    fn end(self: *Panel) void {
        if (self.row_styled) self.raw(self.style.sgr(.reset));
        self.starts[self.count] = self.row_start;
        self.ends[self.count] = self.len;
        self.count += 1;
    }

    fn raw(self: *Panel, bytes: []const u8) void {
        const take = @min(bytes.len, self.buf.len - self.len);
        @memcpy(self.buf[self.len..][0..take], bytes[0..take]);
        self.len += take;
    }

    fn styleOn(self: *Panel, seq: []const u8) void {
        if (seq.len == 0) return;
        self.raw(seq);
        self.row_styled = true;
    }

    fn styleOff(self: *Panel) void {
        if (!self.row_styled) return;
        self.raw(self.style.sgr(.reset));
    }

    fn toneOn(self: *Panel, tone: TextTone) void {
        switch (tone) {
            .plain => {},
            .muted => self.styleOn(self.style.sgr(.dim)),
            .warning => self.styleOn(self.style.sgr(.warning)),
        }
    }

    fn pad(self: *Panel, cells: usize) void {
        var i: usize = 0;
        while (i < cells and self.row_cells < self.width) : (i += 1) {
            self.raw(" ");
            self.row_cells += 1;
        }
    }

    /// Sanitize `text_in` onto one line and append as much as fits, ending
    /// with `…` when it was cut.
    fn clipped(self: *Panel, text_in: []const u8) void {
        var clean_buf: [4 * 1024]u8 = undefined;
        const clean = sanitize(text_in, &clean_buf, false);
        const room = if (self.width > self.row_cells) self.width - self.row_cells else 0;
        if (room == 0) return;
        if (wcwidth.displayWidth(clean) <= room) {
            self.raw(clean);
            self.row_cells += wcwidth.displayWidth(clean);
            return;
        }
        // No space left in front of the ellipsis.
        const shown = std.mem.trimEnd(u8, wcwidth.truncateToWidth(clean, room - 1), " ");
        self.raw(shown);
        self.raw(ELLIPSIS);
        self.row_cells += wcwidth.displayWidth(shown) + 1;
    }
};

/// Strip ANSI escapes and control bytes; tabs become spaces. Newlines are
/// kept when `keep_newlines`, otherwise they become spaces.
fn sanitize(input: []const u8, out: []u8, keep_newlines: bool) []const u8 {
    const clean = repl_spinner.sanitizeTextInternal(input, out, true, false);
    if (keep_newlines) return clean;
    const n = clean.len;
    for (out[0..n]) |*ch| {
        if (ch.* == '\n') ch.* = ' ';
    }
    return out[0..n];
}

const WrapPiece = struct {
    /// End of the text shown on this row.
    end: usize,
    /// Where the next row starts.
    next: usize,
};

/// The longest prefix of `text_in` that fits `width` cells, broken after a
/// space when there is one, and never past a newline.
fn nextWrapPiece(text_in: []const u8, width: usize) WrapPiece {
    const line_end = std.mem.indexOfScalar(u8, text_in, '\n') orelse text_in.len;
    const line_text = text_in[0..line_end];
    const fit = wcwidth.truncateToWidth(line_text, width);
    if (fit.len == line_text.len) return .{ .end = line_end, .next = line_end };
    // The row is full right before a space: the break is there.
    if (fit.len > 0 and line_text[fit.len] == ' ') return .{ .end = fit.len, .next = fit.len + 1 };
    if (std.mem.lastIndexOfScalar(u8, fit, ' ')) |space| {
        if (space > 0) return .{ .end = space, .next = space + 1 };
    }
    // One word longer than the row: break inside it.
    const end = if (fit.len == 0) @min(line_text.len, std.unicode.utf8ByteSequenceLength(line_text[0]) catch 1) else fit.len;
    return .{ .end = end, .next = end };
}

/// The first of `visible` rows to show of a `count`-long list so the
/// `selected` row stays in view, centred when it can be.
pub fn windowStart(count: usize, selected: usize, visible: usize) usize {
    if (visible == 0 or count <= visible) return 0;
    const half = visible / 2;
    var start: usize = if (selected > half) selected - half else 0;
    if (start + visible > count) start = count - visible;
    return start;
}

// ── placement ──

/// The status line's row for a terminal `term_rows` tall.
pub fn statusRow(term_rows: usize, bottom_margin_rows: usize) usize {
    const margin = repl_spinner.boundedBottomMarginRows(term_rows, bottom_margin_rows);
    return if (term_rows > margin) term_rows - margin else 1;
}

/// How many rows a panel may use: everything above the status line.
pub fn capacity(term_rows: usize, bottom_margin_rows: usize) usize {
    return statusRow(term_rows, bottom_margin_rows) -| 1;
}

/// Write the escape sequence that paints `panel` bottom-anchored on the row
/// above the status line, blanking the rows of a taller earlier paint
/// (`previous_rows`) above it. When the panel is taller than the room, its
/// top rows are the ones left out. Returns the rows painted.
pub fn writeFrame(writer: anytype, panel: *const Panel, term_rows: usize, bottom_margin_rows: usize, previous_rows: usize) !usize {
    const status_row = statusRow(term_rows, bottom_margin_rows);
    const room = status_row -| 1;
    const shown = @min(panel.rowCount(), room);
    const skip = panel.rowCount() - shown;
    try writer.writeAll("\x1b7");
    // Rows a taller earlier paint used and this one does not.
    var r: usize = @min(previous_rows, room);
    while (r > shown) : (r -= 1) {
        try writer.print("\x1b[{d};1H\x1b[2K", .{status_row - r});
    }
    var i: usize = 0;
    while (i < shown) : (i += 1) {
        try writer.print("\x1b[{d};1H\x1b[2K", .{status_row - shown + i});
        try writer.writeAll(panel.row(skip + i));
    }
    try writer.writeAll("\x1b8");
    return shown;
}

/// Write the escape sequence that blanks the `rows` rows above the status
/// line.
pub fn writeClear(writer: anytype, rows: usize, term_rows: usize, bottom_margin_rows: usize) !void {
    const status_row = statusRow(term_rows, bottom_margin_rows);
    const n = @min(rows, status_row -| 1);
    try writer.writeAll("\x1b7");
    var r: usize = n;
    while (r > 0) : (r -= 1) {
        try writer.print("\x1b[{d};1H\x1b[2K", .{status_row - r});
    }
    try writer.writeAll("\x1b8");
}

/// What paints the fullscreen frame a panel sits on (the transcript, the
/// status line), so a panel open when the terminal is resized can have the
/// frame painted again at the new size before it paints itself. Set by the
/// REPL while its frame is on screen; `panel_rows` is how tall the panel is
/// at the new size, so the frame can leave that many rows to it.
pub const FrameRepaint = struct {
    ctx: *anyopaque,
    repaint: *const fn (ctx: *anyopaque, panel_rows: usize) void,
};

var frame_repaint: ?FrameRepaint = null;

/// Install `repaint` (null: none), returning what was installed before so a
/// caller can put it back.
pub fn setFrameRepaint(repaint: ?FrameRepaint) ?FrameRepaint {
    const previous = frame_repaint;
    frame_repaint = repaint;
    return previous;
}

/// Where a panel is shown on the real terminal. Remembers how many rows it
/// painted so the next paint and `clear` wipe exactly those.
pub const Surface = struct {
    bottom_margin_rows: usize = 0,
    painted_rows: usize = 0,
    /// The terminal size generation the last paint was for
    /// (`repl_input.resizeGeneration`); null before the first paint.
    painted_generation: ?u32 = null,

    pub fn paint(self: *Surface, panel: *const Panel) void {
        const generation = repl_input.resizeGeneration();
        if (self.painted_generation) |painted| {
            if (painted != generation) {
                // Resized since the last paint: the rows painted for the old
                // size are not where they were. The whole screen is painted
                // again -- the frame under the panel by its owner, or just
                // cleared -- and the panel on top of it.
                if (frame_repaint) |r| r.repaint(r.ctx, panel.rowCount()) else writeAllStdout("\x1b[2J");
                self.painted_rows = 0;
            }
        }
        self.painted_generation = generation;
        var buf: [32 * 1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        const shown = writeFrame(&w, panel, repl_spinner.terminalRows(), self.bottom_margin_rows, self.painted_rows) catch return;
        self.painted_rows = shown;
        writeAllStdout(w.buffered());
    }

    pub fn clear(self: *Surface) void {
        if (self.painted_rows == 0) return;
        var buf: [2048]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        writeClear(&w, self.painted_rows, repl_spinner.terminalRows(), self.bottom_margin_rows) catch return;
        self.painted_rows = 0;
        writeAllStdout(w.buffered());
    }
};

fn writeAllStdout(bytes: []const u8) void {
    const fd = std.Io.File.stdout().handle;
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

// ── tests ──

const testing = std.testing;
const comptime_str = @import("../core/comptime_str.zig");

/// The row with its SGR sequences removed.
fn plain(out: []u8, row_bytes: []const u8) []const u8 {
    return repl_markdown.stripAnsiInto(out, row_bytes);
}

test "a rule runs across the whole terminal in the tone's colour" {
    var p = Panel.init(.{}, 11);
    p.rule(.accent);
    p.rule(.accent_dim);
    p.rule(.border);
    try testing.expectEqual(@as(usize, 3), p.rowCount());
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(comptime_str.repeat(RULE, 11), plain(&buf, p.row(0)));
    try testing.expect(std.mem.startsWith(u8, p.row(0), ui_theme.ansi(.dark, .brand_accent)));
    try testing.expect(std.mem.startsWith(u8, p.row(1), ui_theme.ansi(.dark, .brand_accent_dim)));
    try testing.expect(std.mem.startsWith(u8, p.row(2), ui_theme.ansi(.dark, .border)));
}

test "a decision title is bold sand, a plain title only bold" {
    var p = Panel.init(.{}, 80);
    p.title("Bash command", .decision);
    p.title("Settings", .plain);
    try testing.expect(std.mem.indexOf(u8, p.row(0), ui_theme.ansi(.dark, .decision)) != null);
    try testing.expect(std.mem.indexOf(u8, p.row(0), "\x1b[1m") != null);
    try testing.expect(std.mem.indexOf(u8, p.row(1), ui_theme.ansi(.dark, .decision)) == null);
    try testing.expect(std.mem.indexOf(u8, p.row(1), "\x1b[1m") != null);
}

test "the selected option carries the mint pointer and label, the others a plain indent" {
    var p = Panel.init(.{}, 80);
    p.option(.{ .label = "Yes", .number = 1, .selected = true });
    p.option(.{ .label = "No", .number = 2 });
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(POINTER ++ " 1. Yes", plain(&buf, p.row(0)));
    try testing.expectEqualStrings("  2. No", plain(&buf, p.row(1)));
    const mint = comptime ui_theme.ansi(.dark, .brand_accent);
    try testing.expect(std.mem.startsWith(u8, p.row(0), mint ++ POINTER));
    try testing.expect(std.mem.indexOf(u8, p.row(0), mint ++ "Yes") != null);
    try testing.expect(std.mem.indexOf(u8, p.row(1), mint) == null);
    // The number is muted in both rows.
    try testing.expect(std.mem.indexOf(u8, p.row(1), "\x1b[2m2. ") != null);
}

test "option descriptions line up on the label column" {
    var p = Panel.init(.{}, 80);
    p.option(.{ .label = "/help", .description = "show help", .label_cells = 8, .selected = true });
    p.option(.{ .label = "/model", .description = "switch model", .label_cells = 8 });
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    const row0 = plain(&a, p.row(0));
    const row1 = plain(&b, p.row(1));
    // Terminals draw the pointer one cell wide (the wcwidth table counts
    // the Dingbats block as two), so count it as one byte-for-cell here.
    try testing.expect(std.mem.startsWith(u8, row0, POINTER));
    const col0 = 1 + (std.mem.indexOf(u8, row0, "show").? - POINTER.len);
    const col1 = std.mem.indexOf(u8, row1, "switch").?;
    try testing.expectEqual(col0, col1);
    try testing.expectEqual(@as(usize, 2 + 8 + 2), col0);
}

test "rows are clipped one cell short of the terminal with an ellipsis" {
    var p = Panel.init(.{}, 12);
    p.subject("abcdefghijklmnopqrstuvwxyz");
    var buf: [256]u8 = undefined;
    const shown = plain(&buf, p.row(0));
    try testing.expectEqual(@as(usize, 11), wcwidth.displayWidth(shown));
    try testing.expect(std.mem.endsWith(u8, shown, ELLIPSIS));
}

test "text is stripped of escapes and control bytes" {
    var p = Panel.init(Style.plain, 80);
    p.text(2, "rm\x1b[31m -rf\x07 x");
    try testing.expectEqualStrings("  rm -rf x", p.row(0));
}

test "no styling (a dumb terminal) means no escape sequences at all" {
    var p = Panel.init(Style.plain, 40);
    p.rule(.accent);
    p.title("Edit file", .decision);
    p.subject("calc.py");
    p.option(.{ .label = "Yes", .number = 1, .selected = true, .description = "go" });
    p.hint("enter to confirm");
    var i: usize = 0;
    while (i < p.rowCount()) : (i += 1) {
        try testing.expect(std.mem.indexOfScalar(u8, p.row(i), 0x1b) == null);
    }
    // The selected option is still the one behind the pointer.
    var buf: [256]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, plain(&buf, p.row(3)), POINTER ++ " 1. Yes"));
}

test "no colour (NO_COLOR) keeps bold and dim but emits no colour" {
    var p = Panel.init(.{ .color = false }, 40);
    p.rule(.accent);
    p.title("Edit file", .decision);
    p.subject("calc.py");
    p.option(.{ .label = "Yes", .number = 1, .selected = true, .description = "go" });
    p.option(.{ .label = "No", .number = 2 });
    p.hint("enter to confirm");
    p.rule(.accent_dim);
    var i: usize = 0;
    while (i < p.rowCount()) : (i += 1) {
        var it = std.mem.splitSequence(u8, p.row(i), "\x1b[");
        _ = it.first();
        while (it.next()) |part| {
            const end_at = std.mem.indexOfScalar(u8, part, 'm').?;
            var params = std.mem.splitScalar(u8, part[0..end_at], ';');
            while (params.next()) |piece| {
                const v = std.fmt.parseInt(u16, piece, 10) catch continue;
                try testing.expect(!((v >= 30 and v <= 49) or (v >= 90 and v <= 107)));
            }
        }
    }
    // The title is bold (a decision title too), the subject, numbers and
    // hint dim, the lower rule dim.
    try testing.expect(std.mem.indexOf(u8, p.row(1), "\x1b[1mEdit file") != null);
    try testing.expect(std.mem.indexOf(u8, p.row(2), "\x1b[2mcalc.py") != null);
    try testing.expect(std.mem.indexOf(u8, p.row(3), "\x1b[2m1. ") != null);
    try testing.expect(std.mem.indexOf(u8, p.row(5), "\x1b[2menter to confirm") != null);
    try testing.expect(std.mem.startsWith(u8, p.row(6), "\x1b[2m" ++ RULE));
    // The selected option is the one behind the pointer; the other is not.
    var buf: [256]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, plain(&buf, p.row(3)), POINTER ++ " 1. Yes"));
    try testing.expect(std.mem.startsWith(u8, plain(&buf, p.row(4)), "  2. No"));
}

test "wrapped breaks at spaces, honours newlines and marks a cut" {
    var p = Panel.init(Style.plain, 13); // 12 usable cells
    const added = p.wrapped(0, "one two three four\nfive six seven eight nine", .plain, 3);
    try testing.expectEqual(@as(usize, 3), added);
    try testing.expectEqualStrings("one two", p.row(0));
    try testing.expectEqualStrings("three four", p.row(1));
    try testing.expect(std.mem.endsWith(u8, p.row(2), ELLIPSIS));
    try testing.expect(std.mem.startsWith(u8, p.row(2), "five"));
}

test "wrapped breaks a word longer than the row" {
    var p = Panel.init(Style.plain, 6);
    const added = p.wrapped(1, "abcdefghij", .plain, 4);
    try testing.expectEqual(@as(usize, 3), added);
    try testing.expectEqualStrings(" abcd", p.row(0));
    try testing.expectEqualStrings(" efgh", p.row(1));
    try testing.expectEqualStrings(" ij", p.row(2));
}

test "writeFrame anchors the panel on the row above the status line" {
    var p = Panel.init(Style.plain, 20);
    p.rule(.accent);
    p.title("T", .plain);
    p.rule(.accent_dim);
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const shown = try writeFrame(&w, &p, 24, 0, 0);
    try testing.expectEqual(@as(usize, 3), shown);
    const out = w.buffered();
    // Status line on row 24: the panel takes rows 21..23 and nothing else.
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[21;1H\x1b[2K" ++ RULE) != null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[22;1H\x1b[2KT") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[23;1H\x1b[2K" ++ RULE) != null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[24;") == null);
    try testing.expect(std.mem.startsWith(u8, out, "\x1b7"));
    try testing.expect(std.mem.endsWith(u8, out, "\x1b8"));
}

test "writeFrame blanks the rows of a taller earlier paint" {
    var p = Panel.init(Style.plain, 20);
    p.title("T", .plain);
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    _ = try writeFrame(&w, &p, 24, 0, 3);
    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[21;1H\x1b[2K") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[22;1H\x1b[2K") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[23;1H\x1b[2KT") != null);
}

test "writeFrame keeps the bottom rows when the panel is taller than the room" {
    var p = Panel.init(Style.plain, 20);
    p.text(0, "top");
    p.text(0, "middle");
    p.text(0, "bottom");
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // 3 rows tall, status on row 3: room for 2.
    const shown = try writeFrame(&w, &p, 3, 0, 0);
    try testing.expectEqual(@as(usize, 2), shown);
    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "top") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[1;1H\x1b[2Kmiddle") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[2;1H\x1b[2Kbottom") != null);
}

test "writeClear blanks exactly the painted rows" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeClear(&w, 2, 24, 0);
    const out = w.buffered();
    try testing.expectEqualStrings("\x1b7\x1b[22;1H\x1b[2K\x1b[23;1H\x1b[2K\x1b8", out);
}

test "keyValue rows line their values up behind a muted key column" {
    var p = Panel.init(.{}, 80);
    p.keyValue("status", 8, "running");
    p.keyValue("priority", 8, "high");
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("  status    running", plain(&a, p.row(0)));
    try testing.expectEqualStrings("  priority  high", plain(&b, p.row(1)));
    // The key is muted, the value is not.
    try testing.expect(std.mem.indexOf(u8, p.row(0), "\x1b[2mstatus") != null);
    const value_at = std.mem.indexOf(u8, p.row(0), "running").?;
    try testing.expect(std.mem.lastIndexOf(u8, p.row(0)[0..value_at], "\x1b[0m") != null);
}

test "windowStart keeps the selected row in view" {
    try testing.expectEqual(@as(usize, 0), windowStart(5, 4, 8));
    try testing.expectEqual(@as(usize, 0), windowStart(20, 2, 8));
    try testing.expectEqual(@as(usize, 6), windowStart(20, 10, 8));
    try testing.expectEqual(@as(usize, 12), windowStart(20, 19, 8));
}

test "capacity is every row above the status line" {
    try testing.expectEqual(@as(usize, 39), capacity(40, 0));
    try testing.expectEqual(@as(usize, 38), capacity(40, 1));
}

test "every theme resolves the roles a panel paints with" {
    const themes = [_]ui_theme.ThemeName{ .dark, .light, .dark_daltonized, .light_daltonized, .dark_ansi, .light_ansi };
    for (themes) |theme| {
        const style = Style{ .theme = theme };
        try testing.expect(style.sgr(.brand_accent).len > 0);
        try testing.expect(style.sgr(.brand_accent_dim).len > 0);
        try testing.expect(style.sgr(.border).len > 0);
        try testing.expect(style.sgr(.warning).len > 0);
    }
}

test "a dialog option too long for the row wraps under its label instead of being cut" {
    var p = Panel.init(Style.plain, 30);
    p.option(.{ .label = "Yes, and don't ask again for commands like this one", .number = 2, .wrap = true });
    try std.testing.expectEqual(@as(usize, 3), p.rowCount());
    try std.testing.expectEqualStrings("  2. Yes, and don't ask again", p.row(0));
    try std.testing.expectEqualStrings("     for commands like this", p.row(1));
    try std.testing.expectEqualStrings("     one", p.row(2));
    // Nothing is cut.
    var i: usize = 0;
    while (i < p.rowCount()) : (i += 1) try std.testing.expect(std.mem.indexOf(u8, p.row(i), ELLIPSIS) == null);
    // A label that fits is one row, as before.
    var q = Panel.init(Style.plain, 30);
    q.option(.{ .label = "Yes", .number = 1, .selected = true, .wrap = true });
    try std.testing.expectEqual(@as(usize, 1), q.rowCount());
    try std.testing.expectEqualStrings(POINTER ++ " 1. Yes", q.row(0));
}

test "a wrapped option's description wraps on its column, or goes under the label" {
    var p = Panel.init(Style.plain, 41);
    p.option(.{ .label = "/compact", .description = "summarise the conversation so far to free context", .label_cells = 10, .wrap = true });
    try std.testing.expectEqualStrings("  /compact    summarise the conversation", p.row(0));
    try std.testing.expectEqualStrings("              so far to free context", p.row(1));
    try std.testing.expectEqual(@as(usize, 2), p.rowCount());
    // Too narrow for a column: under the label.
    var q = Panel.init(Style.plain, 25);
    q.option(.{ .label = "/compact", .description = "summarise the conversation", .label_cells = 10, .wrap = true });
    try std.testing.expectEqualStrings("  /compact", q.row(0));
    try std.testing.expectEqualStrings("    summarise the", q.row(1));
}
