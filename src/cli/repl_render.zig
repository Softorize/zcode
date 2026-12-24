const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("../core/std_io.zig");
const repl_spinner = @import("repl_spinner.zig");
const repl_markdown = @import("repl_markdown.zig");
const repl_input = @import("repl_input.zig");
const repl_attachments = @import("repl_attachments.zig");
const repl_help = @import("repl_help.zig");
const repl_footer = @import("repl_footer.zig");
const repl_selection = @import("repl_selection.zig");
const figures = @import("../core/figures.zig");
const format_mod = @import("../core/format.zig");
const ui_theme = @import("../core/ui_theme.zig");
const sandbox_mod = @import("../core/sandbox.zig");
const terminal_caps = @import("../core/terminal_caps.zig");
const permission_decision = @import("../core/permission_decision.zig");
const answer_text = @import("../core/answer_text.zig");

const UiTranscript = repl_spinner.UiTranscript;
const TRANSCRIPT_DIVIDER_PREFIX = "[[divider:";
const TRANSCRIPT_DIVIDER_SUFFIX = "]]";
const TRANSCRIPT_ASSISTANT_BLOCK_START = "[[assistant_block:start]]";
const TRANSCRIPT_ASSISTANT_BLOCK_END = "[[assistant_block:end]]";
// r4-transcript-01: mirrors the assistant-block markers above, but for the
// user's own echoed prompt. Only emitted by appendInputLine when
// `!options.ui_legacy_transcript`, so the render loop's `in_user_block`
// state (and the hanging-indent renderer it enables) never activates for
// legacy transcripts -- a legacy caller simply never appends this marker.
const TRANSCRIPT_USER_BLOCK_START = "[[user_block:start]]";
const TRANSCRIPT_USER_BLOCK_END = "[[user_block:end]]";
pub const PROMPT_PLACEHOLDER = "Type a task, or / for commands";
/// The brand composer's continuation rows start under the text, past the
/// two-cell "❯ " prompt.
const COMPOSER_HANGING_INDENT = "  ";

/// Brand prompt glyph (U+276F). The configured label stays a one-byte ">"
/// internally, because wrapping and cursor math count its bytes; only the
/// painted glyph changes, and both are one cell wide.
const PROMPT_GLYPH = "\xe2\x9d\xaf";

fn paintedPromptLabel(label: []const u8) []const u8 {
    return if (std.mem.eql(u8, label, ">")) PROMPT_GLYPH else label;
}

/// What the input's first character makes of it: "!" runs the line in the
/// shell and "#" saves it as a memory, the same characters repl.zig's submit
/// path keys off ("!!" is an ordinary prompt). In the brand composer that
/// character becomes the prompt glyph, painted in sand; the legacy composer
/// keeps the text as typed.
const ComposerInputMode = enum { prompt, shell, memory };

fn composerInputMode(input_text: []const u8, options: anytype) ComposerInputMode {
    if (composerUsesLegacyChrome(options) or input_text.len == 0) return .prompt;
    return switch (input_text[0]) {
        '!' => if (input_text.len >= 2 and input_text[1] == '!') .prompt else .shell,
        '#' => .memory,
        else => .prompt,
    };
}

/// Bytes of the input the mode glyph stands for: the mode character and one
/// space after it ("! ls" paints as `! ls`, not `!  ls`).
fn composerModePrefixLen(input_text: []const u8, mode: ComposerInputMode) usize {
    if (mode == .prompt) return 0;
    return if (input_text.len > 1 and input_text[1] == ' ') 2 else 1;
}

fn isModePromptLabel(label: []const u8) bool {
    return std.mem.eql(u8, label, "!") or std.mem.eql(u8, label, "#");
}
const FOOTER_SEGMENT_SEPARATOR = " \xe2\x88\x99 ";
const BRIEF_ASSISTANT_BODY_ROWS: usize = 6;

/// The number of body rows a collapsed (brief) assistant block shows before the
/// "hidden N more rows" notice. Configurable via `ui_brief_body_rows` so the
/// collapse can be gentler than the historic hard 6 (e.g. 24 for a small local
/// model whose answers are long but worth a longer preview). Falls back to the 6
/// default when the option is absent (the many anonymous option literals in the
/// render tests) or set to 0, so existing behavior/tests are unchanged.
fn briefBodyRows(options: anytype) usize {
    if (@hasField(@TypeOf(options), "ui_brief_body_rows") and options.ui_brief_body_rows > 0)
        return options.ui_brief_body_rows;
    return BRIEF_ASSISTANT_BODY_ROWS;
}

const DividerTone = enum {
    neutral,
    warning,
    failure,
};

const TranscriptDecorState = struct {
    in_assistant_block: bool = false,
    assistant_brief_rows_used: usize = 0,
    assistant_brief_hidden_rows: usize = 0,
    /// r4-transcript-02: 0-based index of the content line currently being
    /// rendered within the assistant block (reset at block start). Row 0
    /// of line index 0 gets the "⏺ " bullet; every other row gets the
    /// plain 2-space hanging indent.
    assistant_line_index: usize = 0,
    /// r4-transcript-01: same idea as `in_assistant_block` for the user's
    /// own echoed prompt.
    in_user_block: bool = false,
    /// r4-transcript-01: 0-based index of the content line currently being
    /// rendered within the user block (reset at block start). Row 0 of
    /// line index 0 gets the "> " pointer; every other row gets the plain
    /// 2-space hanging indent (multi-line prompts).
    user_line_index: usize = 0,
    /// What the reply's earlier lines opened (a code block, a table) and
    /// whether its bullet row is painted yet. Row counts depend on it.
    reply: repl_markdown.ReplyBlockState = .{},
};

/// The transcript lines after a given one, for the reply layout's look-ahead
/// at a table (`repl_markdown.prepareReplyTable`).
const TranscriptLinesAfter = struct {
    lines: []const []u8,
    pos: usize,

    pub fn next(self: *TranscriptLinesAfter) ?[]const u8 {
        if (self.pos >= self.lines.len) return null;
        defer self.pos += 1;
        return self.lines[self.pos];
    }
};

fn transcriptLinesAfter(transcript: *const UiTranscript, idx: usize) TranscriptLinesAfter {
    return .{ .lines = transcript.lines.items, .pos = idx + 1 };
}

// repl-ux-07: shared "Settings"-style sectioned panel for /status and
// /config, mirroring the reference's Settings dialog (edualc
// src/components/Settings/Status.tsx: named property groups like
// `label:'Version'`, `buildAccountProperties()`, `buildMcpProperties()`,
// rendered as Title-Case "Label: value" rows) instead of a raw
// snake_case `key={value}` dump.
pub const StatusField = struct {
    label: []const u8,
    value: []const u8,
};

pub const StatusSection = struct {
    title: []const u8,
    fields: []const StatusField,
};

/// Render `sections` as a slash-command report (`core/text_report.zig`): the
/// title, then one label per group followed by its key/value rows, every
/// value on one column. A group with an empty title has its rows straight
/// under the panel title. The transcript paints the title and labels bold,
/// the keys muted and the values plain. Used by both `/status` and
/// `/config` (no args) so the two commands share one panel surface, per the
/// reference's single Settings dialog on two different default tabs.
/// `hint` (may be empty) ends the report, muted.
pub fn renderStatusPanel(allocator: std.mem.Allocator, writer: *std.Io.Writer, title: []const u8, sections: []const StatusSection, hint: []const u8) !void {
    var report = text_report.Report.init(allocator);
    defer report.deinit();
    try report.title(title);
    for (sections) |section| {
        if (section.fields.len == 0) continue;
        if (section.title.len > 0) try report.section(section.title);
        for (section.fields) |field| try report.row(field.label, field.value);
    }
    if (hint.len > 0) try report.hint(hint);
    try report.write(writer);
}

pub fn formatTranscriptDivider(out: []u8, label: []const u8) []const u8 {
    var pos: usize = 0;
    appendLiteral(out, &pos, TRANSCRIPT_DIVIDER_PREFIX);
    const remaining = if (out.len > pos + TRANSCRIPT_DIVIDER_SUFFIX.len) out.len - pos - TRANSCRIPT_DIVIDER_SUFFIX.len else 0;
    const take = @min(label.len, remaining);
    appendLiteral(out, &pos, label[0..take]);
    appendLiteral(out, &pos, TRANSCRIPT_DIVIDER_SUFFIX);
    return out[0..pos];
}

pub fn transcriptAssistantBlockStartMarker() []const u8 {
    return TRANSCRIPT_ASSISTANT_BLOCK_START;
}

pub fn transcriptAssistantBlockEndMarker() []const u8 {
    return TRANSCRIPT_ASSISTANT_BLOCK_END;
}

pub fn transcriptUserBlockStartMarker() []const u8 {
    return TRANSCRIPT_USER_BLOCK_START;
}

pub fn transcriptUserBlockEndMarker() []const u8 {
    return TRANSCRIPT_USER_BLOCK_END;
}

fn parseTranscriptDividerLabel(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, TRANSCRIPT_DIVIDER_PREFIX)) return null;
    if (!std.mem.endsWith(u8, line, TRANSCRIPT_DIVIDER_SUFFIX)) return null;
    const start = TRANSCRIPT_DIVIDER_PREFIX.len;
    const end = line.len - TRANSCRIPT_DIVIDER_SUFFIX.len;
    if (end < start) return null;
    return line[start..end];
}

fn isTranscriptAssistantBlockStart(line: []const u8) bool {
    return std.mem.eql(u8, line, TRANSCRIPT_ASSISTANT_BLOCK_START);
}

fn isTranscriptAssistantBlockEnd(line: []const u8) bool {
    return std.mem.eql(u8, line, TRANSCRIPT_ASSISTANT_BLOCK_END);
}

fn isTranscriptUserBlockStart(line: []const u8) bool {
    return std.mem.eql(u8, line, TRANSCRIPT_USER_BLOCK_START);
}

fn isTranscriptUserBlockEnd(line: []const u8) bool {
    return std.mem.eql(u8, line, TRANSCRIPT_USER_BLOCK_END);
}

pub fn inputContentRows(input_text: []const u8, cols: usize) usize {
    if (input_text.len == 0) return 1;
    const content_max: usize = if (cols > 4) cols - 4 else 1;
    var content_buf: [16 * 1024]u8 = undefined;
    const content = repl_input.formatInputPreview(">", input_text, &content_buf);
    // Count rows considering both newlines and line wrapping
    var rows: usize = 1;
    var col: usize = 0;
    for (content) |ch| {
        if (ch == '\n') {
            rows += 1;
            col = 0;
        } else {
            col += 1;
            if (col >= content_max) {
                rows += 1;
                col = 0;
            }
        }
    }
    return @min(@max(rows, 1), 3); // 1-3 rows
}

/// commands-16: /focus caps how many transcript rows are visible, so the
/// bottom-anchored scroll window naturally shows mostly just the latest
/// exchange (with "... N earlier rows above ..." standing in for the
/// reference's one-line prior-turns summary) instead of the full
/// scrollback -- reusing the existing scroll/window machinery rather than
/// a bespoke turn-boundary content filter.
const FOCUS_MODE_MAX_WINDOW_ROWS: usize = 12;

/// Rows a dialog painted over the composer area takes, while one is open
/// mid-turn (0 otherwise). The transcript window ends a blank row above the
/// dialog, so the newest rows -- the context for the question -- stay in
/// view, rather than the window keeping its usual size and the dialog
/// covering its tail.
var dialog_reserved_rows = std.atomic.Value(usize).init(0);

pub fn setDialogReservedRows(rows: usize) void {
    dialog_reserved_rows.store(rows, .release);
}

pub fn transcriptWindowRows(total_rows: usize, options: anytype) usize {
    const margin = repl_spinner.boundedBottomMarginRows(total_rows, options.bottom_margin_rows);
    const panel_gap = inputPanelGapRows(total_rows);
    const chrome_gaps = bottomChromeGutterRows(total_rows) * 2;
    const compact_chrome = @hasField(@TypeOf(options), "legacy_footer") and !options.legacy_footer;
    // Compact brand chrome: two rules, one input row, the status line and
    // one row of air above the composer.
    const chrome_reserved = if (compact_chrome)
        5 + margin + topContextBarRows(options)
    else
        7 + chrome_gaps + panel_gap + margin + topContextBarRows(options); // input panel + footer + status + gutters + top bar + margin
    // An open dialog: its rows, the status line under it, a blank row above it.
    const dialog_rows = dialog_reserved_rows.load(.acquire);
    const dialog_reserved = if (dialog_rows > 0) dialog_rows + 2 + margin + topContextBarRows(options) else 0;
    const reserved = @max(chrome_reserved, dialog_reserved);
    const available = if (total_rows <= reserved) 1 else total_rows - reserved;
    if (@hasField(@TypeOf(options), "focus_mode") and options.focus_mode) {
        return @min(available, FOCUS_MODE_MAX_WINDOW_ROWS);
    }
    return available;
}

pub fn inputPanelGapRows(total_rows: usize) usize {
    return if (total_rows >= 10) 1 else 0;
}

pub fn bottomChromeGutterRows(total_rows: usize) usize {
    return if (total_rows >= 14) 1 else 0;
}

fn topContextBarRows(options: anytype) usize {
    if (!@hasField(@TypeOf(options), "show_top_bar")) return 0;
    return if (options.show_top_bar) 1 else 0;
}

/// Given a byte position and a cell width, return the byte index where
/// `width` terminal cells have been consumed. Malformed UTF-8 advances
/// one byte per step so the walker cannot get stuck. CJK, emoji, and
/// other East Asian wide characters count as two cells; everything else
/// counts as one. This is a conservative approximation of Unicode EAW
/// (Narrow/Halfwide are 1 cell, Fullwide/Wide are 2 cells) covering the
/// ranges that matter in real terminals.
fn utf8RowBoundary(line: []const u8, start_byte: usize, width: usize) struct { end_byte: usize, cells: usize } {
    var byte_idx = start_byte;
    var cells: usize = 0;
    while (byte_idx < line.len and cells < width) {
        const b = line[byte_idx];
        const seq_len: usize = blk: {
            if (b < 0x80) break :blk 1;
            if ((b & 0xE0) == 0xC0) break :blk 2;
            if ((b & 0xF0) == 0xE0) break :blk 3;
            if ((b & 0xF8) == 0xF0) break :blk 4;
            break :blk 1;
        };
        const end_of_seq = @min(byte_idx + seq_len, line.len);

        // Decode the codepoint for width classification. Malformed
        // sequences are charged one cell so we don't loop forever.
        var codepoint: u21 = 0;
        switch (seq_len) {
            1 => codepoint = b,
            2 => if (end_of_seq - byte_idx == 2) {
                codepoint = (@as(u21, b & 0x1F) << 6) | @as(u21, line[byte_idx + 1] & 0x3F);
            },
            3 => if (end_of_seq - byte_idx == 3) {
                codepoint = (@as(u21, b & 0x0F) << 12) |
                    (@as(u21, line[byte_idx + 1] & 0x3F) << 6) |
                    @as(u21, line[byte_idx + 2] & 0x3F);
            },
            4 => if (end_of_seq - byte_idx == 4) {
                codepoint = (@as(u21, b & 0x07) << 18) |
                    (@as(u21, line[byte_idx + 1] & 0x3F) << 12) |
                    (@as(u21, line[byte_idx + 2] & 0x3F) << 6) |
                    @as(u21, line[byte_idx + 3] & 0x3F);
            },
            else => {},
        }

        const cell_cost: usize = if (isWideCodepoint(codepoint)) 2 else 1;
        // Don't start a 2-wide character if only 1 cell is left in the
        // row — that would produce a broken visible cell. Break and let
        // the next row start with this codepoint.
        if (cell_cost > width - cells and cells > 0) break;

        byte_idx = end_of_seq;
        cells += cell_cost;
    }
    return .{ .end_byte = byte_idx, .cells = cells };
}

/// Conservative East Asian Width check. Returns true for codepoints that
/// typical terminals render as two cells: CJK ideographs, Hangul syllables,
/// Hiragana/Katakana, Fullwidth forms, and the common emoji ranges. This
/// is a small hand-rolled table rather than the full Unicode EAW database.
pub fn isWideCodepoint(cp: u21) bool {
    if (cp < 0x1100) return false;
    return switch (cp) {
        // Hangul Jamo
        0x1100...0x115F => true,
        // CJK Radicals Supplement, Kangxi Radicals, Ideographic Description Characters
        0x2E80...0x303E => true,
        // Hiragana, Katakana, Bopomofo, Hangul Compatibility Jamo, Kanbun, Bopomofo Ext
        0x3041...0x33FF => true,
        // CJK Unified Ideographs Extension A
        0x3400...0x4DBF => true,
        // CJK Unified Ideographs
        0x4E00...0x9FFF => true,
        // Yi Syllables, Yi Radicals
        0xA000...0xA4CF => true,
        // Hangul Syllables
        0xAC00...0xD7A3 => true,
        // CJK Compatibility Ideographs
        0xF900...0xFAFF => true,
        // Vertical Forms, CJK Compatibility Forms, Small Form Variants
        0xFE30...0xFE4F => true,
        // Halfwidth and Fullwidth Forms (the fullwidth range)
        0xFF00...0xFF60 => true,
        0xFFE0...0xFFE6 => true,
        // Emoticons, Miscellaneous Symbols and Pictographs, Transport, Supplemental Symbols
        0x1F300...0x1F64F => true,
        0x1F680...0x1F6FF => true,
        0x1F900...0x1F9FF => true,
        0x1FA70...0x1FAFF => true,
        // CJK Unified Ideographs Extension B–G
        0x20000...0x2FFFD => true,
        0x30000...0x3FFFD => true,
        else => false,
    };
}

/// Where one word-wrapped row of `line` ends (`end`) and the next begins
/// (`next`), from `start` at `width` cells. A row breaks after the last space
/// that fits, and that space is not carried to the next row; a word longer
/// than the row is cut where the row is full.
fn wordWrapRow(line: []const u8, start: usize, width: usize) struct { end: usize, next: usize } {
    const info = utf8RowBoundary(line, start, width);
    if (info.end_byte >= line.len) return .{ .end = line.len, .next = line.len };
    if (info.end_byte <= start) return .{ .end = start + 1, .next = start + 1 };
    if (line[info.end_byte] == ' ') {
        var next = info.end_byte;
        while (next < line.len and line[next] == ' ') next += 1;
        return .{ .end = info.end_byte, .next = next };
    }
    var k = info.end_byte;
    while (k > start + 1) {
        k -= 1;
        if (line[k] == ' ') {
            var end = k;
            while (end > start and line[end - 1] == ' ') end -= 1;
            if (end == start) break;
            return .{ .end = end, .next = k + 1 };
        }
    }
    return .{ .end = info.end_byte, .next = info.end_byte };
}

/// Rows `line` takes word-wrapped at `width` cells.
fn wordWrappedRowCount(line: []const u8, width: usize) usize {
    if (line.len == 0) return 1;
    var rows: usize = 0;
    var at: usize = 0;
    while (at < line.len) : (rows += 1) {
        const row = wordWrapRow(line, at, @max(width, 1));
        if (row.next <= at) break;
        at = row.next;
    }
    return @max(rows, 1);
}

/// A transcript row outside a reply (a slash command's output, a notice),
/// word-wrapped to the terminal: rows break after the last space that fits
/// (the spaces at the break are dropped), a word longer than a row is cut
/// where the row is full, and every row after the first hangs under the
/// line's own leading indent so a wrapped row lines up with its first.
/// `transcriptLineRows` counts these rows and `renderWrappedLineRows` paints
/// them, from this one iterator, so the scroll math and the screen agree.
const PlainWrap = struct {
    line: []const u8,
    width: usize,
    hang: usize,
    at: usize = 0,
    row: usize = 0,

    fn init(line: []const u8, cols: usize) PlainWrap {
        const width = @max(cols, 1);
        return .{ .line = line, .width = width, .hang = plainWrapHang(line, width) };
    }

    /// The next row's text, without its hang; null past the last row. An
    /// empty line is one empty row.
    fn next(self: *PlainWrap) ?[]const u8 {
        if (self.at >= self.line.len) {
            if (self.row > 0) return null;
            self.row = 1;
            return self.line[0..0];
        }
        const avail = if (self.row == 0) self.width else self.width - self.hang;
        const r = wordWrapRow(self.line, self.at, @max(avail, 1));
        const text = self.line[self.at..r.end];
        self.at = if (r.next > self.at) r.next else self.line.len;
        self.row += 1;
        return text;
    }

    fn count(line: []const u8, cols: usize) usize {
        var wrap = PlainWrap.init(line, cols);
        var rows: usize = 0;
        while (wrap.next() != null) rows += 1;
        return @max(rows, 1);
    }
};

/// Cells a plain row's continuation rows are indented by: the line's own
/// leading indent, unless that leaves too little room to read.
fn plainWrapHang(line: []const u8, width: usize) usize {
    var lead: usize = 0;
    while (lead < line.len and line[lead] == ' ') lead += 1;
    if (lead == line.len or lead + 8 > width) return 0;
    return lead;
}

/// Write `text` word-wrapped to `cols`, every row `indent` cells in and
/// wrapped in `style` (an SGR sequence, or "" for none).
pub fn writeWrappedRows(writer: anytype, text: []const u8, cols: usize, indent: usize, style: []const u8) !void {
    const width = if (cols > indent + 1) cols - indent else 1;
    var at: usize = 0;
    while (true) {
        const r = wordWrapRow(text, at, width);
        try writer.splatByteAll(' ', indent);
        if (style.len > 0) try writer.writeAll(style);
        try writer.writeAll(text[at..r.end]);
        if (style.len > 0) try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeByte('\n');
        if (r.next >= text.len or r.next <= at) break;
        at = r.next;
    }
}

test "a plain transcript row word-wraps under its own indent" {
    var wrap = PlainWrap.init("  usage: zcode trust allow <dir> records the folder", 20);
    try testing.expectEqualStrings("  usage: zcode trust", wrap.next().?);
    try testing.expectEqualStrings("allow <dir>", wrap.next().?);
    try testing.expectEqualStrings("records the folder", wrap.next().?);
    try testing.expect(wrap.next() == null);
    try testing.expectEqual(@as(usize, 2), wrap.hang);
    try testing.expectEqual(@as(usize, 3), PlainWrap.count("  usage: zcode trust allow <dir> records the folder", 20));
    // An empty line is one row; a word longer than a row is cut.
    try testing.expectEqual(@as(usize, 1), PlainWrap.count("", 20));
    try testing.expectEqual(@as(usize, 2), PlainWrap.count("abcdefghijkl", 8));
    // An indent that would leave no room to read is not kept.
    try testing.expectEqual(@as(usize, 0), PlainWrap.init("            deep", 12).hang);
}

/// The `row_idx`-th word-wrapped row of `line` at `width` cells.
fn wordWrappedRowSlice(line: []const u8, row_idx: usize, width: usize) []const u8 {
    var at: usize = 0;
    var r: usize = 0;
    while (at < line.len) : (r += 1) {
        const row = wordWrapRow(line, at, @max(width, 1));
        if (r == row_idx) return line[at..row.end];
        if (row.next <= at) break;
        at = row.next;
    }
    return "";
}

test "a result appended straight under the user bar still gets its blank row" {
    const end = transcriptUserBlockEndMarker();
    try testing.expectEqual(@as(usize, 1), transcriptSpacingRows(end, "model unchanged: m", 0, .{}, 0, 1));
    try testing.expectEqual(@as(usize, 0), transcriptSpacingRows(end, "", 0, .{}, 0, 1));
    try testing.expectEqual(@as(usize, 0), transcriptSpacingRows(end, null, 0, .{}, 0, null));
    try testing.expectEqual(@as(usize, 0), transcriptSpacingRows("plain", "next", 0, .{}, 1, 1));
    // A result row hangs off the bar it answers.
    try testing.expectEqual(@as(usize, 0), transcriptSpacingRows(end, "  " ++ figures.CONNECTOR ++ "  Interrupted", 0, .{}, 0, 1));
}

test "a user message wraps at word boundaries" {
    const line = "word word word wordy";
    try testing.expectEqual(@as(usize, 2), wordWrappedRowCount(line, 12));
    try testing.expectEqualStrings("word word", wordWrappedRowSlice(line, 0, 12));
    try testing.expectEqualStrings("word wordy", wordWrappedRowSlice(line, 1, 12));
    // A word longer than the row is cut where the row is full.
    try testing.expectEqual(@as(usize, 2), wordWrappedRowCount("abcdefghij", 6));
    try testing.expectEqualStrings("ghij", wordWrappedRowSlice("abcdefghij", 1, 6));
    try testing.expectEqual(@as(usize, 1), wordWrappedRowCount("", 6));
}

fn assistantCardInnerWidth(cols: usize) usize {
    return if (cols > 2) cols - 2 else 1;
}

fn isBriefMode(options: anytype) bool {
    return if (@hasField(@TypeOf(options), "brief_mode")) options.brief_mode else false;
}

fn isCleanDensity(options: anytype) bool {
    return @hasField(@TypeOf(options), "ui_density") and options.ui_density == .clean;
}

/// r4-transcript-01/02: gates the reference's plain "> text" / "⏺ text"
/// transcript rendering against zcode's older bordered "You"/"Assistant"
/// card look. Mirrors `composerUsesLegacyChrome`'s convention: a missing
/// field (the many anonymous option literals in this file's older tests)
/// defaults to legacy=true so those tests keep asserting the pre-existing
/// output, while the real `Options` struct defaults the field to false
/// (config `ui_legacy_transcript`, default off) so a fresh session gets
/// the new look without every caller opting in.
fn isLegacyTranscript(options: anytype) bool {
    return !@hasField(@TypeOf(options), "ui_legacy_transcript") or options.ui_legacy_transcript;
}

/// The assistant card's top/bottom border (and the old always-BOX_V rail)
/// disappear whenever either the existing "clean" density opted out of
/// them, or the new (non-legacy) transcript look is active.
fn suppressAssistantBorder(options: anytype) bool {
    return isCleanDensity(options) or !isLegacyTranscript(options);
}

/// Whether to wrap the full-screen redraw in DEC 2026 BSU/ESU. The REPL sets
/// `enable_synchronized_output` once from `terminal_caps.isSynchronizedOutputSupported`
/// so this hot render path does not re-read env per frame. Defaults to false
/// when the field is absent (e.g. focused render tests), which keeps the
/// frame starting with the bare clear-screen sequence.
fn synchronizedOutputEnabled(options: anytype) bool {
    return @hasField(@TypeOf(options), "enable_synchronized_output") and options.enable_synchronized_output;
}

fn assistantInnerWidthForOptions(cols: usize, options: anytype) usize {
    // r4-transcript-02: the new (non-legacy) hanging-indent layout uses a
    // fixed 2-column left gutter on every row (the "⏺ " bullet on the
    // first, a plain 2-space indent on every other), so the wrappable
    // text width is `cols - 2` regardless of ui_density. Legacy mode
    // keeps its pre-existing full-width-in-clean-density / cols-2-in-a-
    // bordered-card split.
    if (!isLegacyTranscript(options)) return if (cols > 2) cols - 2 else 1;
    return if (isCleanDensity(options)) @max(@as(usize, 1), cols) else assistantCardInnerWidth(cols);
}

/// r4-transcript-01: matching width helper for the user's own echoed
/// prompt block. Always `cols - 2` in the new layout (the "> " pointer on
/// the first row, a plain 2-space indent otherwise) -- there is no legacy
/// counterpart because `appendInputLine` only ever emits the user-block
/// markers this width feeds when `!ui_legacy_transcript`.
fn userInnerWidthForOptions(cols: usize) usize {
    return if (cols > 2) cols - 2 else 1;
}

/// Rows a reply line paints: its markdown laid out and word-wrapped to the
/// reply's text width, exactly as `renderAssistantWrappedLineRows` paints it.
fn assistantFullRowsForLine(line: []const u8, cols: usize, decor_state: TranscriptDecorState, options: anytype) usize {
    return repl_markdown.replyLineRowCount(line, &decor_state.reply, assistantInnerWidthForOptions(cols, options));
}

fn assistantVisibleRowsForLine(line: []const u8, cols: usize, decor_state: TranscriptDecorState, options: anytype) usize {
    const full_rows = assistantFullRowsForLine(line, cols, decor_state, options);
    if (!decor_state.in_assistant_block or !isBriefMode(options)) return full_rows;
    const cap = briefBodyRows(options);
    if (decor_state.assistant_brief_rows_used >= cap) return 0;
    return @min(full_rows, cap - decor_state.assistant_brief_rows_used);
}

fn assistantHiddenRowsForLine(line: []const u8, cols: usize, decor_state: TranscriptDecorState, options: anytype) usize {
    const full_rows = assistantFullRowsForLine(line, cols, decor_state, options);
    const visible_rows = assistantVisibleRowsForLine(line, cols, decor_state, options);
    return full_rows - visible_rows;
}

fn visualRowsForTranscriptLineWithState(line: []const u8, cols: usize, decor_state: TranscriptDecorState, options: anytype) usize {
    if (parseTranscriptDividerLabel(line) != null) return 1;
    const suppress_card = suppressAssistantBorder(options);
    if (isTranscriptAssistantBlockStart(line)) return if (suppress_card) 0 else 1;
    if (isTranscriptAssistantBlockEnd(line)) {
        if (suppress_card) {
            return if (isBriefMode(options) and decor_state.assistant_brief_hidden_rows > 0) 1 else 0;
        }
        if (isBriefMode(options) and decor_state.assistant_brief_hidden_rows > 0) return 2;
        return 1;
    }
    // r4-transcript-01: the user-block markers never carry a border in
    // either mode -- legacy callers simply never emit them (see
    // appendInputLine), so there is no legacy-preserving branch to guard.
    if (isTranscriptUserBlockStart(line) or isTranscriptUserBlockEnd(line)) return 0;
    if (decor_state.in_assistant_block) return assistantVisibleRowsForLine(line, cols, decor_state, options);
    if (decor_state.in_user_block) return wordWrappedRowCount(line, userInnerWidthForOptions(cols));
    if (bulletHangs(line, cols)) return bulletWrappedRows(line, cols);
    return PlainWrap.count(line, cols);
}

// ── A report bullet ("  · text") wraps under its text ──
//
// A slash command's bullet used to be cut at the terminal edge like any
// other plain line, so its second row started at column 0 (or 1), under the
// bullet. It is word-wrapped instead, every later row indented to line up
// with the text after "· ".

const BULLET_HANG = "    ";

fn bulletHangs(line: []const u8, cols: usize) bool {
    return cols > BULLET_HANG.len + 8 and repl_report.isBulletRow(line) and footerCells(line) > cols;
}

/// Where the row of `text` that starts at `start` ends when `text` is
/// word-wrapped to `width` cells, and where the next row starts: after the
/// last space that fits (the spaces are dropped), or a hard cut inside a
/// word too long for a row.
fn wordRowEnd(text: []const u8, start: usize, width: usize) struct { end: usize, next: usize } {
    const info = utf8RowBoundary(text, start, width);
    if (info.end_byte >= text.len) return .{ .end = text.len, .next = text.len };
    var cut = info.end_byte;
    if (text[cut] != ' ') {
        if (std.mem.lastIndexOfScalar(u8, text[start..info.end_byte], ' ')) |space| {
            if (space > 0) cut = start + space;
        }
    }
    var next = cut;
    while (next < text.len and text[next] == ' ') next += 1;
    if (next == start) next = info.end_byte;
    return .{ .end = cut, .next = next };
}

fn bulletWrappedRows(line: []const u8, cols: usize) usize {
    const text = line[repl_report.BULLET_PREFIX.len..];
    const width = cols - BULLET_HANG.len;
    var rows: usize = 0;
    var at: usize = 0;
    while (at < text.len and rows < 512) : (rows += 1) {
        const row = wordRowEnd(text, at, width);
        if (row.next <= at) break;
        at = row.next;
    }
    return @max(rows, 1);
}

fn renderBulletWrappedRows(
    writer: anytype,
    line: []const u8,
    cols: usize,
    row_from: usize,
    row_to: usize,
    state: *repl_markdown.MarkdownRenderState,
    options: anytype,
) !void {
    const prefix = line[0..repl_report.BULLET_PREFIX.len];
    const text = line[prefix.len..];
    const width = cols - BULLET_HANG.len;
    var at: usize = 0;
    var row_idx: usize = 0;
    while (row_idx < row_to and at < text.len) : (row_idx += 1) {
        const row = wordRowEnd(text, at, width);
        if (row_idx >= row_from) {
            try writer.writeAll(if (row_idx == 0) prefix else BULLET_HANG);
            try repl_markdown.writeStyledLine(writer, text[at..row.end], options, state);
            try writer.writeByte('\n');
        }
        if (row.next <= at) break;
        at = row.next;
    }
}

pub fn visualRowsForTranscriptLine(line: []const u8, cols: usize) usize {
    return visualRowsForTranscriptLineWithState(line, cols, .{}, .{});
}

/// `following` yields the transcript lines after `line` (see
/// `transcriptLinesAfter`); a reply reads ahead through it when a table
/// starts, to size the table's columns.
fn advanceTranscriptDecorState(line: []const u8, cols: usize, decor_state: *TranscriptDecorState, options: anytype, following: TranscriptLinesAfter) void {
    if (isTranscriptAssistantBlockStart(line)) {
        decor_state.in_assistant_block = true;
        decor_state.assistant_brief_rows_used = 0;
        decor_state.assistant_brief_hidden_rows = 0;
        decor_state.assistant_line_index = 0;
        decor_state.reply = .{};
        repl_markdown.prepareReplyTable(&decor_state.reply, following, assistantInnerWidthForOptions(cols, options));
        return;
    }
    if (isTranscriptAssistantBlockEnd(line)) {
        decor_state.in_assistant_block = false;
        decor_state.assistant_brief_rows_used = 0;
        decor_state.assistant_brief_hidden_rows = 0;
        decor_state.assistant_line_index = 0;
        decor_state.reply = .{};
        return;
    }
    if (isTranscriptUserBlockStart(line)) {
        decor_state.in_user_block = true;
        decor_state.user_line_index = 0;
        return;
    }
    if (isTranscriptUserBlockEnd(line)) {
        decor_state.in_user_block = false;
        decor_state.user_line_index = 0;
        return;
    }
    if (decor_state.in_assistant_block) {
        if (isBriefMode(options)) {
            decor_state.assistant_brief_hidden_rows += assistantHiddenRowsForLine(line, cols, decor_state.*, options);
            decor_state.assistant_brief_rows_used += assistantVisibleRowsForLine(line, cols, decor_state.*, options);
        }
        decor_state.assistant_line_index += 1;
        repl_markdown.advanceReplyBlockState(&decor_state.reply, line);
        repl_markdown.prepareReplyTable(&decor_state.reply, following, assistantInnerWidthForOptions(cols, options));
    }
    if (decor_state.in_user_block) {
        decor_state.user_line_index += 1;
    }
}

fn isTranscriptCardLine(line: []const u8) bool {
    if (line.len == 0) return false;
    return std.mem.startsWith(u8, line, repl_markdown.BOX_TL) or
        std.mem.startsWith(u8, line, repl_markdown.BOX_V) or
        std.mem.startsWith(u8, line, repl_markdown.BOX_BL);
}

fn transcriptSpacingRows(current: []const u8, next: ?[]const u8, line_spacing: usize, decor_state_after_current: TranscriptDecorState, current_line_rows: usize, next_line_rows: ?usize) usize {
    // One blank row between blocks: whatever answers a user message (a
    // command's result, a notice) starts one row below its bar, even when
    // it was appended straight after it. A `  └` result row is the
    // exception: it hangs off the bar as its parent ("Interrupted" when the
    // turn left nothing else).
    if (next) |next_line| {
        if (isTranscriptUserBlockEnd(current) and next_line.len > 0 and (next_line_rows orelse 0) > 0 and
            parseTranscriptDividerLabel(next_line) == null and !isTranscriptUserBlockStart(next_line) and
            !isTranscriptAssistantBlockStart(next_line) and !std.mem.startsWith(u8, next_line, "  " ++ figures.CONNECTOR))
        {
            return 1;
        }
    }
    if (line_spacing == 0 or next == null) return 0;
    if (current_line_rows == 0 or (next_line_rows orelse 0) == 0) return 0;
    const next_line = next.?;
    if (parseTranscriptDividerLabel(current) != null or parseTranscriptDividerLabel(next_line) != null) return 0;
    if (isTranscriptAssistantBlockStart(current) or isTranscriptAssistantBlockEnd(current)) return 0;
    if (isTranscriptAssistantBlockStart(next_line) or isTranscriptAssistantBlockEnd(next_line)) return 0;
    if (decor_state_after_current.in_assistant_block) return 0;
    if (isTranscriptCardLine(current) and isTranscriptCardLine(next_line)) return 0;
    return line_spacing;
}

fn dividerToneFromLabel(label: []const u8) DividerTone {
    if (repl_markdown.containsIgnoreCase(label, "error") or repl_markdown.containsIgnoreCase(label, "failed")) {
        return .failure;
    }
    if (repl_markdown.containsIgnoreCase(label, "warning")) {
        return .warning;
    }
    return .neutral;
}

fn dividerToneAnsi(options: anytype, tone: DividerTone) []const u8 {
    return switch (tone) {
        .neutral => "",
        .warning => repl_markdown.warningAnsi(options),
        .failure => repl_markdown.errorPrefixAnsi(options),
    };
}

pub fn transcriptVisualRows(transcript: *const UiTranscript, cols: usize, options: anytype) usize {
    const line_spacing = repl_spinner.boundedLineSpacingRows(if (isBriefMode(options) or isCleanDensity(options)) 0 else options.transcript_line_spacing);
    var total: usize = 0;
    var decor_state: TranscriptDecorState = .{};
    for (transcript.lines.items, 0..) |line, idx| {
        const line_rows = transcriptLineRows(transcript.lines.items, idx, cols, decor_state, options);
        total += line_rows;
        var next_state = decor_state;
        advanceTranscriptDecorState(line, cols, &next_state, options, transcriptLinesAfter(transcript, idx));
        const next = if (idx + 1 < transcript.lines.items.len) transcript.lines.items[idx + 1] else null;
        const next_line_rows = if (next != null) transcriptLineRows(transcript.lines.items, idx + 1, cols, next_state, options) else null;
        total += transcriptSpacingRows(line, next, line_spacing, next_state, line_rows, next_line_rows);
        decor_state = next_state;
    }
    return total;
}

pub fn maxScrollOffset(transcript: *const UiTranscript, rows: usize, cols: usize, options: anytype) usize {
    const window_rows = transcriptWindowRows(rows, options);
    const total_rows = transcriptVisualRows(transcript, cols, options);
    return if (total_rows > window_rows) total_rows - window_rows else 0;
}

pub fn clampScrollOffset(offset: usize, transcript: *const UiTranscript, rows: usize, cols: usize, options: anytype) usize {
    return @min(offset, maxScrollOffset(transcript, rows, cols, options));
}

pub fn renderWrappedLineRows(
    writer: anytype,
    line: []const u8,
    cols: usize,
    row_from: usize,
    row_to: usize,
    kind: repl_markdown.LineRenderKind,
    state: *repl_markdown.MarkdownRenderState,
    options: anytype,
) !void {
    if (row_from >= row_to) return;

    // Word-wrapped with a hanging indent (`PlainWrap`), the rows
    // `visualRowsForTranscriptLineWithState` counts. Rows are cut on UTF-8
    // codepoint boundaries, so a wide or multi-byte character is never
    // split.
    var wrap = PlainWrap.init(line, cols);
    var skipped: usize = 0;
    while (skipped < row_from) : (skipped += 1) {
        if (wrap.next() == null) break;
    }
    var row_idx = row_from;
    while (row_idx < row_to) : (row_idx += 1) {
        const chunk = wrap.next() orelse "";
        if (row_idx > 0 and chunk.len > 0 and kind != .hidden and kind != .fence) try writer.splatByteAll(' ', wrap.hang);

        switch (kind) {
            .plain => try repl_markdown.writeStyledLine(writer, chunk, options, state),
            .code => try repl_markdown.writeCodeLine(writer, chunk, state.code_lang, options),
            .auto_code => try repl_markdown.writeCodeLine(writer, chunk, repl_markdown.detectStandaloneCodeLang(line), options),
            .hidden => {},
            .fence => {
                if (row_idx == row_from) {
                    const fence_tag = repl_markdown.parseCodeFence(line) orelse "";
                    const entering = !state.in_code_block;
                    try repl_markdown.writeCodeFenceMarker(writer, fence_tag, entering, options);
                }
            },
        }

        try writer.writeByte('\n');
    }
}

/// Paint rows `row_from..row_to` of one reply line: the line's markdown laid
/// out by `repl_markdown.ReplyLayout` (headings, lists, code, tables, links,
/// word-wrapped with a hanging indent) behind the reply's 2-column gutter.
/// The row count it paints is `assistantFullRowsForLine`'s, from the same
/// layout, so nothing is painted past `cols`.
fn renderAssistantWrappedLineRows(
    writer: anytype,
    line: []const u8,
    cols: usize,
    row_from: usize,
    row_to: usize,
    decor_state: TranscriptDecorState,
    options: anytype,
) !void {
    const use_color = repl_markdown.shouldStyle(options);
    const width = assistantInnerWidthForOptions(cols, options);
    if (row_from >= row_to) return;
    const hanging_indent = !isLegacyTranscript(options);
    // The bullet goes on the first row the reply paints at all: a closing
    // fence or a hidden tool wrapper line paints none.
    const is_first_line = !decor_state.reply.body_started;

    var layout: repl_markdown.ReplyLayout = undefined;
    layout.build(line, &decor_state.reply, width, repl_markdown.renderFlags(options));

    var row_idx = row_from;
    while (row_idx < row_to) : (row_idx += 1) {
        if (hanging_indent) {
            // r4-transcript-02: AssistantTextMessage.tsx's layout -- a
            // 2-column gutter holding the "⏺ " bullet only on the very
            // first visible row of the whole block, a plain indent on
            // every other row (wrapped continuations and later lines
            // alike) so the markdown body reads as one hanging paragraph.
            if (is_first_line and row_idx == 0) {
                // Brand transcript: the reply's bullet is plain bold, so
                // mint stays reserved for actions and for the prompt.
                if (use_color) try writer.writeAll(repl_markdown.ANSI_BOLD);
                try writer.writeAll(figures.toolCallGlyph());
                if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
                try writer.writeByte(' ');
            } else {
                try writer.writeAll("  ");
            }
        } else if (!isCleanDensity(options)) {
            if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
            try writer.writeAll(repl_markdown.BOX_V);
            if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
            try writer.writeByte(' ');
        }

        if (row_idx < layout.row_count) try layout.writeRow(writer, row_idx, options);
        try writer.writeByte('\n');
    }
}

const repl_edit = @import("repl_edit.zig");
const repl_report = @import("repl_report.zig");
const text_report = @import("../core/text_report.zig");
const repl_answer = @import("repl_answer.zig");

/// Brand styling for the plain transcript rows that can be told apart by
/// shape: the startup banner (mint mark, bold name, muted details) and a
/// tool block, whose shapes `repl_edit` defines. A tool block is a call row
/// ("\xe2\x97\x8f Name(args)": bold name, muted arguments, and a bullet that is
/// mint, rose when the call failed, sand while it waits for approval) and
/// the result rows hanging under it: muted, rose for a failure, an edit's
/// "+N \xe2\x88\x92M" and changed lines green and red, a checklist's marks.
/// Transcript text is sanitised before it is painted, so these rows cannot
/// carry their own colour; `lines` and `idx` give the row's neighbours, which
/// say what block it belongs to and how that block went.
/// Returns false, having written nothing, for any other row and for a row
/// that would wrap (`RowWrap` paints those). With colour off (NO_COLOR) the
/// rows keep their bold, dim and inverse; with no styling at all (a dumb
/// terminal) only the shapes that would show raw scaffolding are claimed
/// (`paintUnstyledRow`).
pub fn renderBrandTranscriptRow(writer: anytype, lines: []const []const u8, idx: usize, cols: usize, options: anytype) !bool {
    const line_raw = lines[idx];
    var line_buf: [2 * 1024]u8 = undefined;
    if (line_raw.len > line_buf.len) return false;
    const line = repl_markdown.stripAnsiInto(&line_buf, line_raw);
    if (line.len == 0) return false;
    if (bannerRowOf(line)) |row| {
        try paintBannerRow(writer, line, row, cols, options);
        return true;
    }
    if (footerCells(line) > cols) return false;
    if (!repl_markdown.shouldStyle(options)) return paintUnstyledRow(writer, line);
    return (try paintBrandRow(writer, lines, idx, line, options)) != null;
}

/// One of the banner's three rows: which, and where its text starts (after
/// the mark).
const BannerRow = struct { index: usize, text_at: usize };

fn bannerRowOf(line: []const u8) ?BannerRow {
    if (line.len < 2 or line[0] != ' ') return null;
    for (figures.CONDENSED_LOGO_ROWS, 0..) |logo_row, i| {
        if (!std.mem.startsWith(u8, line[1..], logo_row)) continue;
        const text_at = 1 + logo_row.len;
        if (text_at < line.len and line[text_at] != ' ') continue;
        return .{ .index = i, .text_at = text_at };
    }
    return null;
}

/// A banner row, fitted to `cols` when it is painted, so it stays one row at
/// any width and the transcript can keep the whole text: the name and the
/// model rows cut at the end with `…`, the working directory in the middle,
/// so the project's own folder -- the part that says where zcode is -- is
/// the part that survives. The mark is mint, `zcode` bold and the rest
/// muted; without colour the mark loses its mint, and with no styling at
/// all the same text is plain.
fn paintBannerRow(writer: anytype, line: []const u8, row: BannerRow, cols: usize, options: anytype) !void {
    // Bold and dim are attributes: they stay under NO_COLOR.
    const color = repl_markdown.shouldStyle(options);
    const logo = line[1..row.text_at];
    const text = line[row.text_at..];
    const lead = text.len - std.mem.trimStart(u8, text, " ").len;
    const body = text[lead..];
    const used = 1 + footerCells(logo) + lead;
    const room = if (cols > used) cols - used else 0;
    var clip_buf: [1024]u8 = undefined;
    const shown = if (footerCells(body) <= room)
        body
    else if (row.index == 2)
        truncatePathMiddleCells(&clip_buf, body, room)
    else
        clipEndEllipsisInto(&clip_buf, body, room);
    const name_len: usize = if (row.index == 0) (std.mem.indexOfScalar(u8, shown, ' ') orelse shown.len) else 0;
    try writer.writeByte(' ');
    if (color) try writer.writeAll(repl_markdown.brandAccentAnsi(options));
    try writer.writeAll(logo);
    if (color) try writer.writeAll(repl_markdown.ANSI_RESET);
    try writer.writeAll(text[0..lead]);
    if (color) try writer.writeAll(repl_markdown.ANSI_BOLD);
    try writer.writeAll(shown[0..name_len]);
    if (color) try writer.writeAll(repl_markdown.ANSI_RESET);
    if (name_len < shown.len) {
        if (color) try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(shown[name_len..]);
        if (color) try writer.writeAll(repl_markdown.ANSI_RESET);
    }
    try writer.writeByte('\n');
}

/// One of the banner's three rows (`" " ++ logo row ++ "  " ++ text`),
/// fitted to `cols` and painted the way the fullscreen transcript paints it,
/// so the inline view's banner cuts the same text the same way.
pub fn writeBannerRow(writer: anytype, line: []const u8, cols: usize, options: anytype) !void {
    if (bannerRowOf(line)) |row| return paintBannerRow(writer, line, row, cols, options);
    try writer.writeAll(line);
    try writer.writeByte('\n');
}

/// `format.truncatePathMiddle` fitted to `cells` columns. Its budget is in
/// bytes, and its ellipsis alone is three bytes for one cell, so a budget of
/// `cells` bytes leaves the row two columns short -- more for a path with
/// non-ASCII names. The largest byte budget whose result fits is used.
fn truncatePathMiddleCells(buf: []u8, path: []const u8, cells: usize) []const u8 {
    if (footerCells(path) <= cells) return path;
    if (cells == 0) return "";
    var budget = @min(path.len - 1, 3 * cells + figures.ELLIPSIS.len);
    while (budget > 0) : (budget -= 1) {
        const fit = format_mod.truncatePathMiddle(buf, path, budget);
        if (footerCells(fit) <= cells) return fit;
    }
    return "";
}

test "a middle-cut path fills the columns it is given, counted in cells" {
    var buf: [256]u8 = undefined;
    const path = "/Users/someone/projects/clients/acme/zcode-brand-site";
    for ([_]usize{ 20, 25, 30, 40 }) |cells| {
        const fit = truncatePathMiddleCells(&buf, path, cells);
        try testing.expectEqual(cells, footerCells(fit));
        try testing.expect(std.mem.endsWith(u8, fit, "/zcode-brand-site"));
    }
    // A name of two-cell characters still fits, and is never cut mid-character.
    const wide = "/Users/someone/\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e/\xe3\x83\x86\xe3\x82\xb9\xe3\x83\x88";
    const fit = truncatePathMiddleCells(&buf, wide, 16);
    try testing.expect(footerCells(fit) <= 16);
    try testing.expect(std.unicode.utf8ValidateSlice(fit));
    try testing.expectEqualStrings("", truncatePathMiddleCells(&buf, path, 0));
}

test "the banner fits any width: the cwd keeps its project folder" {
    const options = .{ .color_enabled = false };
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    const cwd_row = " " ++ figures.CONDENSED_LOGO_ROWS[2] ++ "  /Users/someone/projects/clients/acme/zcode-brand-site";
    const row = bannerRowOf(cwd_row).?;
    try testing.expectEqual(@as(usize, 2), row.index);
    try paintBannerRow(buf.writer(), cwd_row, row, 40, options);
    const painted = std.mem.trimEnd(u8, buf.items(), "\n");
    try testing.expect(footerCells(painted) <= 40);
    try testing.expect(std.mem.endsWith(u8, painted, "/zcode-brand-site"));
    // Wide enough: the whole path.
    buf.clearRetainingCapacity();
    try paintBannerRow(buf.writer(), cwd_row, row, 120, options);
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, buf.items(), "\n"), "/Users/someone/projects/clients/acme/zcode-brand-site"));
    // A banner row is one transcript row at any width.
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, cwd_row);
    try testing.expectEqual(@as(usize, 1), transcriptVisualRows(&transcript, 30, .{ .color_enabled = false, .transcript_line_spacing = @as(usize, 0) }));
}

/// Paint `line` (`lines[idx]` without escapes) as one unbroken row with the
/// first of the brand painters that claims its shape. Returns where its
/// continuation rows hang when it is wrapped -- a byte offset into the
/// painted text, which is `line` except where noted -- or null, having
/// written nothing, when no painter claims it.
fn paintBrandRow(writer: anytype, lines: []const []const u8, idx: usize, line: []const u8, options: anytype) !?usize {
    if (line.len == 0) return null;
    if (line[0] == ' ') {
        for (figures.CONDENSED_LOGO_ROWS, 0..) |logo_row, i| {
            if (!std.mem.startsWith(u8, line[1..], logo_row)) continue;
            const text = line[1 + logo_row.len ..];
            const lead = text.len - std.mem.trimStart(u8, text, " ").len;
            const body = text[lead..];
            const name_len: usize = if (i == 0) (std.mem.indexOfScalar(u8, body, ' ') orelse body.len) else 0;
            try writer.writeByte(' ');
            try writer.writeAll(repl_markdown.brandAccentAnsi(options));
            try writer.writeAll(logo_row);
            try writer.writeAll(repl_markdown.ANSI_RESET);
            try writer.writeAll(text[0..lead]);
            try writer.writeAll(repl_markdown.ANSI_BOLD);
            try writer.writeAll(body[0..name_len]);
            try writer.writeAll(repl_markdown.ANSI_RESET);
            try writer.writeAll(repl_markdown.ANSI_DIM);
            try writer.writeAll(body[name_len..]);
            try writer.writeAll(repl_markdown.ANSI_RESET);
            try writer.writeByte('\n');
            // Under the details, past the mark.
            return 1 + logo_row.len + lead;
        }
    }

    if (toolCallRowName(line) != null) {
        try paintToolCallRow(writer, line, lines, idx, options);
        // Under the tool's name.
        return figures.toolCallGlyph().len + 1;
    }

    // A changed line from an older build's edit block:
    // "\xe2\x94\x82 <old no> <new no> <sign> <text>". Line numbers are muted, an
    // added line is green, a removed one red.
    if (legacyDiffSignAt(line)) |sign_at| {
        try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeByte(' ');
        try writer.writeAll(line[repl_markdown.BOX_V.len..sign_at]);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeAll(if (line[sign_at] == '+') repl_markdown.addedAnsi(options) else repl_markdown.removedAnsi(options));
        try writer.writeAll(line[sign_at..]);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeByte('\n');
        // The painted row starts with one space where the bar was; a
        // wrapped changed line goes on under its text, past the sign.
        return @min(1 + (sign_at - repl_markdown.BOX_V.len) + 2, 1 + line.len - repl_markdown.BOX_V.len);
    }

    // A request that failed ("× API error 400: ..."): the mark in rose, the
    // message plain. What to do about it hangs under it as "  └" rows.
    if (std.mem.startsWith(u8, line, figures.FAILED_MARK ++ " ")) {
        try writer.writeAll(repl_markdown.errorPrefixAnsi(options));
        try writer.writeAll(figures.FAILED_MARK);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeAll(line[figures.FAILED_MARK.len..]);
        try writer.writeByte('\n');
        return figures.FAILED_MARK.len + 1;
    }

    // A thinking block: its title and the reasoning under it are secondary
    // text, muted and italic where the terminal has it.
    if (isThinkingBlockRow(lines, idx)) {
        try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(repl_markdown.themeAnsi(options, .italic));
        try writer.writeAll(line);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeByte('\n');
        return line.len - std.mem.trimStart(u8, line, " ").len;
    }

    // The collapsed thinking line ("∴ Thinking · ctrl+o to expand"): muted,
    // and italic where the terminal has it.
    if (std.mem.startsWith(u8, line, figures.THEREFORE ++ " ")) {
        try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(repl_markdown.themeAnsi(options, .italic));
        try writer.writeAll(line);
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeByte('\n');
        return figures.THEREFORE.len + 1;
    }

    if (try paintReportRow(writer, lines, idx, line, options)) {
        // Under the value column of a key/value row, else under the row's
        // own indent.
        if (answer_text.classify(line)) |shape| switch (shape) {
            .row => |r| return r.value_start,
            else => {},
        };
        return line.len - std.mem.trimStart(u8, line, " ").len;
    }

    // A result row: the first hangs off the connector, the rest line up
    // under its text. A first row is styled on its own; a later one only
    // inside a tool block, since an indented row elsewhere is someone
    // else's text.
    const connector = "  " ++ figures.CONNECTOR;
    const first_row = std.mem.startsWith(u8, line, connector);
    if (!first_row and !std.mem.startsWith(u8, line, repl_edit.RESULT_NEXT_PREFIX)) return null;
    const block = toolBlockOf(lines, idx);
    if (block == null and !first_row) return null;
    const name = if (block) |b| toolCallRowName(lines[b]) orelse "" else "";
    const failed = if (block) |b| toolBlockFailed(lines, b) else false;
    var prefix_len: usize = if (first_row) connector.len else repl_edit.RESULT_NEXT_PREFIX.len;
    if (first_row) {
        var spaces: usize = 0;
        while (spaces < 2 and prefix_len < line.len and line[prefix_len] == ' ') : (spaces += 1) prefix_len += 1;
    }
    try paintRun(writer, repl_markdown.ANSI_DIM, line[0..prefix_len]);
    try paintToolResultText(writer, line[prefix_len..], name, failed, first_row, options);
    try writer.writeByte('\n');
    // Under the result's text.
    return prefix_len;
}

/// Where the `+`/`-` sign is in a changed line from an older build's edit
/// block ("\xe2\x94\x82 <old no> <new no> <sign> <text>"), or null for any
/// other row.
fn legacyDiffSignAt(line: []const u8) ?usize {
    if (!std.mem.startsWith(u8, line, repl_markdown.BOX_V)) return null;
    var sign_at: usize = repl_markdown.BOX_V.len;
    while (sign_at < line.len and (line[sign_at] == ' ' or std.ascii.isDigit(line[sign_at]))) : (sign_at += 1) {}
    if (sign_at < line.len and (line[sign_at] == '+' or line[sign_at] == '-') and
        (sign_at + 1 == line.len or line[sign_at + 1] == ' '))
    {
        return sign_at;
    }
    return null;
}

/// A transcript row on a terminal that shows no styling: the rows whose
/// stored text carries scaffolding the styled painter hides. A changed line
/// from an older build's edit block loses its "\xe2\x94\x82" gutter, as it does
/// with styling on, so it reads like a changed line from this build's.
/// Everything else is left to the caller, unstyled.
fn paintUnstyledRow(writer: anytype, line: []const u8) !bool {
    if (legacyDiffSignAt(line) == null) return false;
    try writer.writeByte(' ');
    try writer.writeAll(line[repl_markdown.BOX_V.len..]);
    try writer.writeByte('\n');
    return true;
}

test "a legacy diff row loses its gutter on a terminal with no styling" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const rows = [_][]const u8{repl_markdown.BOX_V ++ "   12 + added line"};
    // Tests run without a terminal on stdout: no styling at all.
    try testing.expect(try renderBrandTranscriptRow(&w, &rows, 0, 80, .{ .color_enabled = true }));
    try testing.expectEqualStrings("    12 + added line\n", w.buffered());
    try testing.expect(std.mem.indexOf(u8, w.buffered(), repl_markdown.BOX_V) == null);
    try testing.expect(std.mem.indexOfScalar(u8, w.buffered(), 0x1b) == null);
    // Any other row is left to the caller.
    w = std.Io.Writer.fixed(&buf);
    const other = [_][]const u8{"plain text"};
    try testing.expect(!try renderBrandTranscriptRow(&w, &other, 0, 80, .{ .color_enabled = true }));
    try testing.expectEqual(@as(usize, 0), w.buffered().len);
}

/// The title row of a thinking block whose reasoning is shown under it.
pub const THINKING_HEADER = "Thinking";

/// Whether `lines[idx]` belongs to a thinking block: its title row (right
/// after a blank row) or an indented reasoning row under that title.
fn isThinkingBlockRow(lines: []const []const u8, idx: usize) bool {
    const line = lines[idx];
    if (std.mem.eql(u8, line, THINKING_HEADER)) return idx == 0 or lines[idx - 1].len == 0;
    if (!std.mem.startsWith(u8, line, "  ")) return false;
    var k = idx;
    var steps: usize = 0;
    while (k > 0 and steps < 4096) : (steps += 1) {
        k -= 1;
        const above = lines[k];
        if (std.mem.eql(u8, above, THINKING_HEADER)) return k == 0 or lines[k - 1].len == 0;
        if (above.len != 0 and !std.mem.startsWith(u8, above, "  ")) return false;
    }
    return false;
}

// ── A thinking block's reasoning: muted italic, word-wrapped, two cells in ──
//
// The reasoning under a thinking block's title (the full text, shown with
// the transcript) gets the treatment of the collapsed "∴ Thinking" line:
// muted and italic. A line wider than the terminal used to be cut at the
// edge, mid-word, and its later rows started at column 0; it is word-wrapped
// now, every row two cells in like the first. Layout, not colour: with
// colour off the rows are the same, only unstyled, so the row count the
// transcript keeps (`transcriptLineRows`) is the one painted.

/// Every reasoning row starts this far in.
pub const THINKING_INDENT = "  ";

/// Whether `lines[idx]` is reasoning text under a thinking block's title
/// that this terminal is wide enough to wrap under its indent.
fn thinkingBodyWraps(lines: []const []const u8, idx: usize, cols: usize) bool {
    const line = lines[idx];
    return cols > THINKING_INDENT.len + 8 and line.len > THINKING_INDENT.len and
        std.mem.startsWith(u8, line, THINKING_INDENT) and isThinkingBlockRow(lines, idx);
}

fn thinkingWrappedRows(line: []const u8, cols: usize) usize {
    return wordWrappedRowCount(line[THINKING_INDENT.len..], cols - THINKING_INDENT.len);
}

/// Rows `row_from..row_to` of a reasoning line, each ending in a newline.
fn renderThinkingWrappedRows(writer: anytype, line: []const u8, cols: usize, row_from: usize, row_to: usize, options: anytype) !void {
    // Muted italic is attributes, not colour: it stays under NO_COLOR.
    const styled = repl_markdown.shouldStyle(options);
    try writeThinkingRows(writer, line, cols, row_from, row_to, if (styled) repl_markdown.themeAnsi(options, .italic) else null);
}

/// `renderThinkingWrappedRows` with the style decided: muted plus `italic`
/// (the theme's italic, which may be empty), or no escapes at all for null.
fn writeThinkingRows(writer: anytype, line: []const u8, cols: usize, row_from: usize, row_to: usize, italic: ?[]const u8) !void {
    const text = line[THINKING_INDENT.len..];
    const width = cols - THINKING_INDENT.len;
    var at: usize = 0;
    var r: usize = 0;
    while (at < text.len and r < row_to) : (r += 1) {
        const row = wordWrapRow(text, at, width);
        if (r >= row_from) {
            try writer.writeAll(THINKING_INDENT);
            if (italic) |it| {
                try writer.writeAll(repl_markdown.ANSI_DIM);
                try writer.writeAll(it);
            }
            try writer.writeAll(text[at..row.end]);
            if (italic != null) try writer.writeAll(repl_markdown.ANSI_RESET);
            try writer.writeByte('\n');
        }
        if (row.next <= at) break;
        at = row.next;
    }
}

test "reasoning wider than the terminal wraps at words, every row two cells in, muted italic" {
    const lines = [_][]const u8{
        "",
        THINKING_HEADER,
        "  The failing case is a nested list inside a block quote, which closes too early.",
    };
    try testing.expect(thinkingBodyWraps(&lines, 2, 40));
    try testing.expect(!thinkingBodyWraps(&lines, 1, 40));
    const rows = thinkingWrappedRows(lines[2], 40);
    try testing.expectEqual(@as(usize, 3), rows);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try renderThinkingWrappedRows(buf.writer(), lines[2], 40, 0, rows, .{ .color_enabled = false });
    try testing.expectEqualStrings(
        "  The failing case is a nested list\n" ++
            "  inside a block quote, which closes too\n" ++
            "  early.\n",
        buf.items(),
    );

    var styled = std_io.StringBuilder.init(testing.allocator);
    defer styled.deinit();
    try writeThinkingRows(styled.writer(), lines[2], 40, 1, 2, "\x1b[3m");
    try testing.expect(std.mem.startsWith(u8, styled.items(), THINKING_INDENT ++ repl_markdown.ANSI_DIM ++ "\x1b[3m"));
    try testing.expect(std.mem.find(u8, styled.items(), "inside a block quote, which closes too") != null);
    try testing.expect(std.mem.endsWith(u8, styled.items(), repl_markdown.ANSI_RESET ++ "\n"));

    // The transcript counts the rows the painter draws.
    try testing.expectEqual(rows, transcriptLineRows(&lines, 2, 40, .{}, .{ .color_enabled = false }));
}

test "a thinking block's title and reasoning rows are recognised" {
    const lines = [_][]const u8{ "", THINKING_HEADER, "  first thought", "", "  second thought", "plain", "  indented" };
    try testing.expect(isThinkingBlockRow(&lines, 1));
    try testing.expect(isThinkingBlockRow(&lines, 2));
    try testing.expect(isThinkingBlockRow(&lines, 4));
    try testing.expect(!isThinkingBlockRow(&lines, 5));
    try testing.expect(!isThinkingBlockRow(&lines, 6));
}

/// A slash command's text answer: bold title, muted key column, muted
/// notes. Three builders write that shape and each has its painter; the
/// first that claims the row paints it. `core/answer_text.zig` answers go
/// first (only right under a slash-command echo), then `repl_answer.zig`'s
/// (also only under an echo), then `core/text_report.zig`'s reports wherever
/// they are. A report's bullet ("  \xc2\xb7 text") may carry inline markup, so
/// it is left to the markdown painter. `line` is `lines[idx]` without
/// escapes; it may be wider than the terminal (see `RowWrap`).
fn paintReportRow(writer: anytype, lines: []const []const u8, idx: usize, line: []const u8, options: anytype) !bool {
    if (!repl_report.isBulletRow(line)) {
        if (try paintSlashAnswerRow(writer, lines, idx, line, options)) return true;
        if (try repl_answer.paintRow(writer, lines, idx, line, options)) return true;
    }
    return repl_report.paintRow(writer, line, lines, idx, options);
}

/// A brand row that is wider than the terminal -- a slash command's answer
/// row, a tool call or its result, an error notice, a thinking row --
/// painted by the same painter as one that fits (`paintBrandRow`) and then
/// broken at spaces. Every row after the first hangs where that painter
/// says: under a report's value column or a note's own indent, under a
/// tool's name, under a result's text. The style a break falls inside is
/// closed at the end of the row and opened again on the next, so a muted
/// result stays muted on its continuation rows. `rows()` is what the
/// transcript counts for the line (`transcriptLineRows`), and `paint` draws
/// exactly that many, so the frame and its scroll maths agree. With no
/// styling at all nothing claims the row and it is word-wrapped plain
/// (`PlainWrap`).
const RowWrap = struct {
    styled_buf: [6 * 1024]u8 = undefined,
    styled: []const u8 = "",
    plain_buf: [6 * 1024]u8 = undefined,
    plain: []const u8 = "",
    /// Where each byte of `plain` sits in `styled`.
    at: [6 * 1024]u16 = undefined,
    cols: usize = 0,
    /// Cells of indent on every row after the first.
    hang: usize = 0,
    /// The first byte of `plain` a first-row break may follow: nothing
    /// breaks inside the indent, the key or the gap.
    text_start: usize = 0,

    /// Lay out `lines[idx]`. False, with nothing to paint, unless it is a
    /// brand row wider than `cols`.
    fn build(self: *RowWrap, lines: []const []const u8, idx: usize, cols: usize, options: anytype) bool {
        // The painters only run with styling on; an options value without
        // the colour switch (a test's, a caller's that only sizes the transcript)
        // means off -- decided at compile time, so the painters are not
        // even instantiated for it.
        if (comptime !hasColorSwitch(@TypeOf(options))) return false;
        if (cols < 8 or !repl_markdown.shouldStyle(options)) return false;
        const raw = lines[idx];
        var line_buf: [2 * 1024]u8 = undefined;
        if (raw.len > line_buf.len) return false;
        const line = repl_markdown.stripAnsiInto(&line_buf, raw);
        if (line.len == 0 or footerCells(line) <= cols) return false;

        var w = std.Io.Writer.fixed(&self.styled_buf);
        const hang_at = (paintBrandRow(&w, lines, idx, line, options) catch return false) orelse return false;
        self.styled = std.mem.trimEnd(u8, w.buffered(), "\n");

        // The visible text, and where each of its bytes is in `styled`.
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.styled.len) {
            if (self.styled[i] == 0x1b) {
                i = escapeEnd(self.styled, i);
                continue;
            }
            self.plain_buf[n] = self.styled[i];
            self.at[n] = @intCast(i);
            n += 1;
            i += 1;
        }
        self.plain = self.plain_buf[0..n];
        self.cols = cols;

        self.text_start = @min(hang_at, self.plain.len);
        self.hang = @min(footerCells(self.plain[0..self.text_start]), cols / 2);
        return true;
    }

    /// The next row after the one starting at `start`: where it ends (spaces
    /// at the break dropped) and where the following row starts.
    fn nextBreak(self: *const RowWrap, start: usize, first: bool) struct { end: usize, next: usize } {
        const avail = if (first) self.cols else self.cols - self.hang;
        const fit = utf8RowBoundary(self.plain, start, avail).end_byte;
        if (fit >= self.plain.len) return .{ .end = self.plain.len, .next = self.plain.len };
        const floor = if (first) self.text_start else start;
        var end = fit;
        var sp = fit;
        var at_space = false;
        while (sp > floor) : (sp -= 1) {
            if (self.plain[sp] == ' ') {
                end = sp;
                at_space = true;
                break;
            }
        }
        // A path longer than the row breaks after one of its slashes rather
        // than inside a name.
        if (!at_space) {
            var sl = fit;
            while (sl > floor + 1) {
                sl -= 1;
                if (self.plain[sl] == '/') {
                    if (sl + 1 > start) end = sl + 1;
                    break;
                }
            }
        }
        if (end <= start) end = @max(fit, start + 1);
        var next = end;
        while (next < self.plain.len and self.plain[next] == ' ') next += 1;
        while (end > start and self.plain[end - 1] == ' ') end -= 1;
        return .{ .end = end, .next = next };
    }

    fn rows(self: *const RowWrap) usize {
        var count: usize = 0;
        var start: usize = 0;
        while (start < self.plain.len) {
            const b = self.nextBreak(start, count == 0);
            count += 1;
            start = b.next;
        }
        return @max(count, 1);
    }

    /// Paint rows `row_from..row_to`, each ending in a newline. Styles that
    /// span a break are closed at the end of a row and reopened after the
    /// hang on the next.
    fn paint(self: *const RowWrap, writer: anytype, row_from: usize, row_to: usize) !void {
        var active_buf: [96]u8 = undefined;
        var active: usize = 0;
        var p: usize = 0;
        var start: usize = 0;
        var row: usize = 0;
        while (start < self.plain.len and row < row_to) : (row += 1) {
            const b = self.nextBreak(start, row == 0);
            const from = self.at[start];
            const to = if (b.end < self.plain.len) self.at[b.end] else self.styled.len;
            // Bytes skipped since the last row (the spaces at the break and
            // any escape among them) only move the style along.
            trackStyles(self.styled[p..from], &active_buf, &active);
            const visible = row >= row_from;
            if (visible) {
                if (row > 0) try writer.splatByteAll(' ', self.hang);
                try writer.writeAll(active_buf[0..active]);
                try writer.writeAll(self.styled[from..to]);
            }
            trackStyles(self.styled[from..to], &active_buf, &active);
            if (visible) {
                if (active > 0) try writer.writeAll(repl_markdown.ANSI_RESET);
                try writer.writeByte('\n');
            }
            p = to;
            start = b.next;
        }
    }

    fn hasColorSwitch(comptime T: type) bool {
        return @typeInfo(T) == .@"struct" and @hasField(T, "color_enabled");
    }

    fn escapeEnd(text: []const u8, i: usize) usize {
        var j = i + 1;
        if (j < text.len and text[j] == '[') {
            j += 1;
            while (j < text.len and (text[j] < 0x40 or text[j] > 0x7e)) j += 1;
            if (j < text.len) j += 1;
        }
        return j;
    }

    /// Follow the SGR sequences in `bytes`: a reset clears what is active,
    /// anything else is added to it.
    fn trackStyles(bytes: []const u8, buf: *[96]u8, len: *usize) void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (bytes[i] != 0x1b) {
                i += 1;
                continue;
            }
            const end = escapeEnd(bytes, i);
            const seq = bytes[i..end];
            if (std.mem.eql(u8, seq, "\x1b[0m") or std.mem.eql(u8, seq, "\x1b[m")) {
                len.* = 0;
            } else if (seq.len > 0 and seq[seq.len - 1] == 'm') {
                if (len.* + seq.len <= buf.len) {
                    @memcpy(buf[len.*..][0..seq.len], seq);
                    len.* += seq.len;
                }
            }
            i = end;
        }
    }
};

/// The rows `lines[idx]` takes in the transcript: a wrapped report row's
/// own count, otherwise the line's ordinary one.
fn transcriptLineRows(lines: []const []const u8, idx: usize, cols: usize, decor_state: TranscriptDecorState, options: anytype) usize {
    if (!decor_state.in_assistant_block and !decor_state.in_user_block) {
        // The banner is fitted to the width, never wrapped.
        if (bannerRowOf(lines[idx]) != null) return 1;
        // Reasoning under a thinking block's title: word-wrapped two in.
        if (thinkingBodyWraps(lines, idx, cols)) return thinkingWrappedRows(lines[idx], cols);
        var wrap: RowWrap = .{};
        if (wrap.build(lines, idx, cols, options)) return wrap.rows();
    }
    return visualRowsForTranscriptLineWithState(lines[idx], cols, decor_state, options);
}

/// The tool name on a call row ("\xe2\x97\x8f Name(args)"), or null for any other row.
fn toolCallRowName(line: []const u8) ?[]const u8 {
    const bullet = figures.toolCallGlyph();
    if (!std.mem.startsWith(u8, line, bullet) or line.len <= bullet.len or line[bullet.len] != ' ') return null;
    const rest = line[bullet.len + 1 ..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '(') orelse rest.len];
}

fn isToolResultRow(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "  " ++ figures.CONNECTOR) or
        std.mem.startsWith(u8, line, repl_edit.RESULT_NEXT_PREFIX) or
        std.mem.startsWith(u8, line, repl_markdown.BOX_V);
}

/// The call row a result row hangs from, found by walking up through the
/// block's rows; null when the row is not under one.
fn toolBlockOf(lines: []const []const u8, idx: usize) ?usize {
    var k = idx;
    var steps: usize = 0;
    while (k > 0 and steps < 512) : (steps += 1) {
        k -= 1;
        if (toolCallRowName(lines[k]) != null) return k;
        if (!isToolResultRow(lines[k])) return null;
    }
    return null;
}

/// Whether the call at `call_idx` failed: its first result row opens with
/// the failure mark.
fn toolBlockFailed(lines: []const []const u8, call_idx: usize) bool {
    if (call_idx + 1 >= lines.len) return false;
    const first = lines[call_idx + 1];
    return std.mem.startsWith(u8, first, repl_edit.RESULT_FIRST_PREFIX ++ repl_edit.FAILED_MARK);
}

/// A row of a slash command's answer (`core/answer_text.zig`), painted:
/// the title bold, a row's key column muted and its value plain, a note
/// muted. Only rows under a slash-command echo are answers; anything else
/// is left to the caller. `line` is `lines[idx]` with escapes stripped.
fn paintSlashAnswerRow(writer: anytype, lines: []const []const u8, idx: usize, line: []const u8, options: anytype) !bool {
    const shape = answer_text.classify(line) orelse return false;
    switch (shape) {
        .title => {
            if (!slashAnswerTitleAt(lines, idx)) return false;
            try paintRun(writer, repl_markdown.ANSI_BOLD, line);
        },
        .row, .note => {
            const head = slashAnswerHeadOf(lines, idx) orelse return false;
            if (!slashAnswerTitleAt(lines, head)) return false;
            try writer.writeAll(answer_text.INDENT);
            switch (shape) {
                .row => |r| {
                    try paintRun(writer, repl_markdown.ANSI_DIM, line[answer_text.INDENT.len..r.value_start]);
                    // "+12 −3" in leaf and rose, a warning's mark in sand,
                    // a path in leaf; the rest plain.
                    try repl_report.paintValue(writer, line[r.value_start..], options);
                },
                else => try paintRun(writer, repl_markdown.ANSI_DIM, line[answer_text.INDENT.len..]),
            }
        },
    }
    try writer.writeByte('\n');
    return true;
}

/// The line a run of answer rows hangs from: the nearest line above `idx`
/// that is not a row or a note.
fn slashAnswerHeadOf(lines: []const []const u8, idx: usize) ?usize {
    var k = idx;
    var steps: usize = 0;
    while (k > 0 and steps < 256) : (steps += 1) {
        k -= 1;
        const shape = answer_text.classify(lines[k]) orelse return null;
        if (shape == .title) return k;
    }
    return null;
}

/// Whether `lines[i]` is an answer's title: not indented, a row or note
/// right under it, first in the answer or after a blank line, and the
/// answer is to a slash command.
fn slashAnswerTitleAt(lines: []const []const u8, i: usize) bool {
    const shape = answer_text.classify(lines[i]) orelse return false;
    if (shape != .title) return false;
    if (i + 1 >= lines.len) return false;
    const below = answer_text.classify(lines[i + 1]) orelse return false;
    if (below == .title) return false;
    const start = slashAnswerStart(lines, i) orelse return false;
    return i == start or lines[i - 1].len == 0;
}

/// The first line after the slash-command echo `lines[i]` answers, or null
/// when `lines[i]` is not in the answer to one.
fn slashAnswerStart(lines: []const []const u8, i: usize) ?usize {
    var k = i;
    var steps: usize = 0;
    while (k > 0 and steps < 512) : (steps += 1) {
        k -= 1;
        const above = lines[k];
        if (isTranscriptUserBlockEnd(above)) {
            // The echo is the user block's text: a slash command.
            var s = k;
            var up: usize = 0;
            while (s > 0 and up < 64) : (up += 1) {
                s -= 1;
                if (isTranscriptUserBlockStart(lines[s])) {
                    if (s + 1 >= k or !std.mem.startsWith(u8, lines[s + 1], "/")) return null;
                    return k + 1;
                }
            }
            return null;
        }
        if (isTranscriptUserBlockStart(above) or isTranscriptAssistantBlockStart(above) or
            isTranscriptAssistantBlockEnd(above) or parseTranscriptDividerLabel(above) != null) return null;
    }
    return null;
}

fn paintToolCallRow(writer: anytype, line: []const u8, lines: []const []const u8, idx: usize, options: anytype) !void {
    const bullet = figures.toolCallGlyph();
    var rest = line[bullet.len + 1 ..];
    const pending = std.mem.endsWith(u8, rest, repl_edit.APPROVAL_PENDING_SUFFIX);
    if (pending) rest = rest[0 .. rest.len - repl_edit.APPROVAL_PENDING_SUFFIX.len];
    const paren = std.mem.indexOfScalar(u8, rest, '(') orelse rest.len;
    // Mint: zcode is acting. Rose: it failed. Sand: a decision is needed.
    const bullet_ansi = if (pending)
        repl_markdown.decisionAnsi(options)
    else if (toolBlockFailed(lines, idx))
        repl_markdown.errorPrefixAnsi(options)
    else
        repl_markdown.brandAccentAnsi(options);
    try paintRun(writer, bullet_ansi, bullet);
    try writer.writeByte(' ');
    try paintRun(writer, repl_markdown.ANSI_BOLD, rest[0..paren]);
    if (paren < rest.len) try paintRun(writer, repl_markdown.ANSI_DIM, rest[paren..]);
    if (pending) {
        try writer.writeAll("  ");
        try paintRun(writer, repl_markdown.decisionAnsi(options), repl_edit.APPROVAL_PENDING_SUFFIX[2..]);
    }
    try writer.writeByte('\n');
}

fn paintRun(writer: anytype, ansi: []const u8, text: []const u8) !void {
    try writer.writeAll(ansi);
    try writer.writeAll(text);
    try writer.writeAll(repl_markdown.ANSI_RESET);
}

/// The text of one result row, after its connector or indent.
fn paintToolResultText(writer: anytype, text: []const u8, name: []const u8, failed: bool, first_row: bool, options: anytype) !void {
    const rose = repl_markdown.errorPrefixAnsi(options);
    // A diff's own pair: leaf and rose in the brand palette, blue and orange
    // in the daltonized ones.
    const added = repl_markdown.addedAnsi(options);
    const removed = repl_markdown.removedAnsi(options);
    const muted = repl_markdown.ANSI_DIM;
    if (std.mem.startsWith(u8, text, repl_edit.FAILED_MARK)) return paintRun(writer, rose, text);
    const gap = std.mem.trimStart(u8, text, " ");
    if (std.mem.startsWith(u8, text, repl_edit.MORE_PREFIX) or std.mem.eql(u8, gap, repl_edit.GAP_ROW) or std.mem.eql(u8, gap, repl_edit.GAP_ROW_ASCII)) return paintRun(writer, muted, text);

    // "+3 \xe2\x88\x921": what was added green, what was removed red.
    if (first_row) {
        if (changeSummarySplit(text)) |split| {
            try paintRun(writer, added, text[0..split]);
            try writer.writeByte(' ');
            return paintRun(writer, removed, text[split + 1 ..]);
        }
    }

    if (repl_edit.isChecklistBlockName(name)) {
        const active = repl_edit.TODO_ACTIVE_MARK ++ " ";
        const open = repl_edit.TODO_PENDING_MARK ++ " ";
        if (std.mem.startsWith(u8, text, active)) {
            try paintRun(writer, repl_markdown.brandAccentAnsi(options), repl_edit.TODO_ACTIVE_MARK);
            return writer.writeAll(text[repl_edit.TODO_ACTIVE_MARK.len..]);
        }
        if (std.mem.startsWith(u8, text, open)) {
            try paintRun(writer, muted, repl_edit.TODO_PENDING_MARK);
            return writer.writeAll(text[repl_edit.TODO_PENDING_MARK.len..]);
        }
        return paintRun(writer, muted, text);
    }

    // A changed line: muted number, then the sign and text green or red.
    if (!first_row and repl_edit.isDiffBlockName(name)) {
        if (diffRowSign(text)) |sign_at| {
            try paintRun(writer, muted, text[0..sign_at]);
            return switch (text[sign_at]) {
                '+' => paintRun(writer, added, text[sign_at..]),
                '-' => paintRun(writer, removed, text[sign_at..]),
                else => paintRun(writer, muted, text[sign_at..]),
            };
        }
        if (text.len > 0 and text[0] == '+') return paintRun(writer, added, text);
        if (text.len > 0 and text[0] == '-') return paintRun(writer, removed, text);
    }

    // Under a failed call, what the tool said on the way out.
    if (failed and !first_row) return paintRun(writer, rose, text);
    return paintRun(writer, muted, text);
}

/// Where the space before the minus is in an edit's "+N \xe2\x88\x92M" row.
fn changeSummarySplit(text: []const u8) ?usize {
    if (text.len < 2 or text[0] != '+') return null;
    var i: usize = 1;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == 1) return null;
    const minus = " " ++ repl_edit.MINUS_SIGN;
    if (!std.mem.startsWith(u8, text[i..], minus)) return null;
    var j = i + minus.len;
    const digits_start = j;
    while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
    if (j == digits_start or j != text.len) return null;
    return i;
}

/// Where the sign is in a numbered changed line "<n> <sign> <text>".
fn diffRowSign(text: []const u8) ?usize {
    var i: usize = 0;
    while (i < text.len and text[i] == ' ') i += 1;
    const digits_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == digits_start or i + 1 >= text.len or text[i] != ' ') return null;
    const sign = text[i + 1];
    if (sign != '+' and sign != '-' and sign != ' ') return null;
    if (i + 2 < text.len and text[i + 2] != ' ') return null;
    return i + 1;
}

test "brand rows: a call's bullet is mint, rose when the call failed, sand while it waits" {
    const bullet = comptime figures.toolCallGlyph();
    const opts = .{ .color_enabled = true };
    const lines = [_][]const u8{
        bullet ++ " Bash(ls /x)",
        repl_edit.RESULT_FIRST_PREFIX ++ repl_edit.FAILED_MARK ++ " exit 1",
        "",
        bullet ++ " Read(a.zig)",
        repl_edit.RESULT_FIRST_PREFIX ++ "3 lines",
        "",
        bullet ++ " Bash(zig build test)" ++ repl_edit.APPROVAL_PENDING_SUFFIX,
    };
    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try paintToolCallRow(&fbs, lines[0], &lines, 0, opts);
    try testing.expect(std.mem.startsWith(u8, buf[0..fbs.end], (comptime repl_markdown.errorPrefixAnsi(opts)) ++ bullet));
    fbs = std.Io.Writer.fixed(&buf);
    try paintToolCallRow(&fbs, lines[3], &lines, 3, opts);
    try testing.expect(std.mem.startsWith(u8, buf[0..fbs.end], (comptime repl_markdown.brandAccentAnsi(opts)) ++ bullet));
    fbs = std.Io.Writer.fixed(&buf);
    try paintToolCallRow(&fbs, lines[6], &lines, 6, opts);
    const pending = buf[0..fbs.end];
    try testing.expect(std.mem.startsWith(u8, pending, (comptime repl_markdown.decisionAnsi(opts)) ++ bullet));
    try testing.expect(std.mem.indexOf(u8, pending, (comptime repl_markdown.decisionAnsi(opts)) ++ "needs approval") != null);
}

test "brand rows: a tool block's rows are never taken for a command's report" {
    // The report painter runs before the result-row painter, so a result
    // row must not have a report row's shape.
    try testing.expect(repl_report.splitRow(repl_edit.RESULT_FIRST_PREFIX ++ "3 lines  read") == null);
    try testing.expect(repl_report.splitRow(repl_edit.RESULT_NEXT_PREFIX ++ "more  text") == null);
    try testing.expect(repl_report.splitRow(repl_markdown.BOX_V ++ "   12 + added  line") == null);
    const bullet = comptime figures.toolCallGlyph();
    const lines = [_][]const u8{ bullet ++ " Read(a.zig)", repl_edit.RESULT_FIRST_PREFIX ++ "3 lines" };
    try testing.expect(!repl_report.isTitleRow(&lines, 0));
}

test "brand rows: a slash command's answer has a bold title, a muted key column and muted notes" {
    const opts = .{ .color_enabled = true };
    const minus = "\xe2\x88\x92";
    const answer = [_][]const u8{
        TRANSCRIPT_USER_BLOCK_START,
        "/diff",
        TRANSCRIPT_USER_BLOCK_END,
        "",
        "Unstaged changes",
        "  src/main.zig  +3 " ++ minus ++ "1",
        "  /diff <path> shows the changed lines",
    };
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expect(try paintSlashAnswerRow(&w, &answer, 4, answer[4], opts));
    try testing.expectEqualStrings(repl_markdown.ANSI_BOLD ++ "Unstaged changes" ++ repl_markdown.ANSI_RESET ++ "\n", w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try testing.expect(try paintSlashAnswerRow(&w, &answer, 5, answer[5], opts));
    try testing.expectEqualStrings(
        "  " ++ repl_markdown.ANSI_DIM ++ "src/main.zig  " ++ repl_markdown.ANSI_RESET ++
            (comptime repl_markdown.addedAnsi(opts)) ++ "+3" ++ repl_markdown.ANSI_RESET ++ " " ++
            (comptime repl_markdown.removedAnsi(opts)) ++ minus ++ "1" ++ repl_markdown.ANSI_RESET ++ "\n",
        w.buffered(),
    );

    w = std.Io.Writer.fixed(&buf);
    try testing.expect(try paintSlashAnswerRow(&w, &answer, 6, answer[6], opts));
    try testing.expectEqualStrings("  " ++ repl_markdown.ANSI_DIM ++ "/diff <path> shows the changed lines" ++ repl_markdown.ANSI_RESET ++ "\n", w.buffered());
}

test "brand rows: the same shape under a prompt that is not a slash command is left alone" {
    const opts = .{ .color_enabled = true };
    const lines = [_][]const u8{
        TRANSCRIPT_USER_BLOCK_START,
        "show me the files",
        TRANSCRIPT_USER_BLOCK_END,
        "",
        "Files",
        "  a.zig  12 lines",
    };
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expect(!try paintSlashAnswerRow(&w, &lines, 4, lines[4], opts));
    try testing.expect(!try paintSlashAnswerRow(&w, &lines, 5, lines[5], opts));
    // A slash answer's later section needs a blank line above its title.
    const sections = [_][]const u8{
        TRANSCRIPT_USER_BLOCK_START,
        "/terminal-setup",
        TRANSCRIPT_USER_BLOCK_END,
        "Terminal setup",
        "  TERM  xterm",
        "",
        "Newline keys",
        "  Ctrl+J  always works",
        "not a title",
        "  orphan row",
    };
    try testing.expect(try paintSlashAnswerRow(&w, &sections, 3, sections[3], opts));
    try testing.expect(try paintSlashAnswerRow(&w, &sections, 6, sections[6], opts));
    try testing.expect(try paintSlashAnswerRow(&w, &sections, 7, sections[7], opts));
    try testing.expect(!try paintSlashAnswerRow(&w, &sections, 8, sections[8], opts));
    try testing.expect(!try paintSlashAnswerRow(&w, &sections, 9, sections[9], opts));
}

test "brand rows: an indented row is a result only under a call" {
    const bullet = comptime figures.toolCallGlyph();
    const lines = [_][]const u8{
        bullet ++ " Bash(seq 5)",
        repl_edit.RESULT_FIRST_PREFIX ++ "1",
        repl_edit.RESULT_NEXT_PREFIX ++ "2",
        "",
        repl_edit.RESULT_NEXT_PREFIX ++ "someone else's indented text",
    };
    try testing.expectEqual(@as(?usize, 0), toolBlockOf(&lines, 2));
    try testing.expectEqual(@as(?usize, null), toolBlockOf(&lines, 4));
    try testing.expect(!toolBlockFailed(&lines, 0));
}

test "brand rows: an edit's counts and changed lines take leaf and rose" {
    const opts = .{ .color_enabled = true };
    const leaf = comptime repl_markdown.addedAnsi(opts);
    const rose = comptime repl_markdown.removedAnsi(opts);
    const failure = comptime repl_markdown.errorPrefixAnsi(opts);
    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try paintToolResultText(&fbs, "+3 " ++ repl_edit.MINUS_SIGN ++ "1", "Edit", false, true, opts);
    try testing.expectEqualStrings(leaf ++ "+3" ++ repl_markdown.ANSI_RESET ++ " " ++ rose ++ repl_edit.MINUS_SIGN ++ "1" ++ repl_markdown.ANSI_RESET, buf[0..fbs.end]);

    fbs = std.Io.Writer.fixed(&buf);
    try paintToolResultText(&fbs, "12 + x = 1;", "Edit", false, false, opts);
    try testing.expect(std.mem.endsWith(u8, buf[0..fbs.end], leaf ++ "+ x = 1;" ++ repl_markdown.ANSI_RESET));
    fbs = std.Io.Writer.fixed(&buf);
    try paintToolResultText(&fbs, " 9 - y", "Edit", false, false, opts);
    try testing.expect(std.mem.endsWith(u8, buf[0..fbs.end], rose ++ "- y" ++ repl_markdown.ANSI_RESET));

    // The same digits under a Bash call are just output.
    fbs = std.Io.Writer.fixed(&buf);
    try paintToolResultText(&fbs, "12 + x = 1;", "Bash", false, false, opts);
    try testing.expectEqualStrings(repl_markdown.ANSI_DIM ++ "12 + x = 1;" ++ repl_markdown.ANSI_RESET, buf[0..fbs.end]);
    // Under a failed call, what the tool said is rose; its tail stays muted.
    fbs = std.Io.Writer.fixed(&buf);
    try paintToolResultText(&fbs, "No such file", "Bash", true, false, opts);
    try testing.expect(std.mem.startsWith(u8, buf[0..fbs.end], failure));
    fbs = std.Io.Writer.fixed(&buf);
    try paintToolResultText(&fbs, repl_edit.MORE_PREFIX ++ "4 lines (ctrl+o to expand)", "Bash", true, false, opts);
    try testing.expect(std.mem.startsWith(u8, buf[0..fbs.end], repl_markdown.ANSI_DIM));
}

test "brand rows: a checklist's in-progress mark is mint and a done item muted" {
    const opts = .{ .color_enabled = true };
    var buf: [256]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try paintToolResultText(&fbs, repl_edit.TODO_ACTIVE_MARK ++ " Fix the bug", "Todos", false, false, opts);
    try testing.expectEqualStrings((comptime repl_markdown.brandAccentAnsi(opts)) ++ repl_edit.TODO_ACTIVE_MARK ++ repl_markdown.ANSI_RESET ++ " Fix the bug", buf[0..fbs.end]);
    fbs = std.Io.Writer.fixed(&buf);
    try paintToolResultText(&fbs, "x Read the code", "Todos", false, true, opts);
    try testing.expectEqualStrings(repl_markdown.ANSI_DIM ++ "x Read the code" ++ repl_markdown.ANSI_RESET, buf[0..fbs.end]);
}

/// r4-transcript-01: the user-turn counterpart of
/// `renderAssistantWrappedLineRows` -- UserPromptMessage.tsx's "{pointer}
/// {text}" line, with the same 2-column hanging-indent gutter (pointer on
/// the very first row, a plain indent on every wrapped/continuation row).
/// Deliberately bypasses `repl_markdown.writeStyledLine`'s markdown
/// parsing: the raw echoed prompt is not markdown, and running it through
/// the parser is what made a prompt starting with "> " misrender as a
/// blockquote in the old renderer (the exact bug this gap replaces).
/// The user's message as the transcript shows it -- the full-width raised
/// bar with a muted `❯` -- written at the cursor. Inline mode puts it over
/// the line the terminal echoed while the prompt was typed.
pub fn writeUserMessageBar(writer: anytype, text: []const u8, cols: usize, options: anytype) !void {
    const rows = wordWrappedRowCount(text, userInnerWidthForOptions(cols));
    return renderUserWrappedLineRows(writer, text, cols, 0, rows, options, true);
}

/// `writeUserMessageBar` for a message of one or more lines: each line on
/// the bar, word-wrapped, the prompt glyph on the first row only.
pub fn writeUserMessageBarLines(writer: anytype, text: []const u8, cols: usize, options: anytype) !void {
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
    var first = true;
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const rows = wordWrappedRowCount(line, userInnerWidthForOptions(cols));
        try renderUserWrappedLineRows(writer, line, cols, 0, rows, options, first);
        first = false;
    }
}

/// Inline mode's prompt: the mint `❯` and a space.
pub fn writeInlinePrompt(writer: anytype, prompt_label: []const u8, options: anytype) !void {
    const use_color = repl_markdown.shouldStyle(options);
    if (use_color) try writer.writeAll(repl_markdown.brandAccentBoldAnsi(options));
    try writer.writeAll(paintedPromptLabel(prompt_label));
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
    try writer.writeByte(' ');
}

fn renderUserWrappedLineRows(
    writer: anytype,
    line: []const u8,
    cols: usize,
    row_from: usize,
    row_to: usize,
    options: anytype,
    is_first_line: bool,
) !void {
    if (row_from >= row_to) return;
    const use_color = repl_markdown.shouldStyle(options);
    const width = userInnerWidthForOptions(cols);
    const prompt_label: []const u8 = if (@hasField(@TypeOf(options), "prompt_label")) options.prompt_label else ">";

    // Brand transcript: the user's message sits on a raised bar that runs
    // the full width of the terminal, with a muted prompt glyph in front.
    var row_idx = row_from;
    while (row_idx < row_to) : (row_idx += 1) {
        const chunk = wordWrappedRowSlice(line, row_idx, width);
        var clean_buf: [8 * 1024]u8 = undefined;
        const clean = repl_markdown.stripAnsiInto(&clean_buf, chunk);

        if (use_color) try writer.writeAll(repl_markdown.statusBgAnsi(options));
        if (is_first_line and row_idx == 0) {
            if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
            try writer.writeAll(paintedPromptLabel(prompt_label));
            if (use_color) try writer.writeAll("\x1b[22m");
            try writer.writeByte(' ');
        } else {
            try writer.writeAll("  ");
        }
        try writer.writeAll(clean);
        if (use_color) {
            var used: usize = 2 + utf8RowBoundary(clean, 0, std.math.maxInt(usize)).cells;
            while (used < cols) : (used += 1) try writer.writeByte(' ');
            try writer.writeAll(repl_markdown.ANSI_RESET);
        }
        try writer.writeByte('\n');
    }
}

fn writeAssistantCardBorder(writer: anytype, cols: usize, top: bool, options: anytype) !void {
    if (suppressAssistantBorder(options)) return;
    const use_color = repl_markdown.shouldStyle(options);
    if (cols <= 1) {
        if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(if (top) repl_markdown.BOX_TL else repl_markdown.BOX_BL);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
        return;
    }

    if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
    try writer.writeAll(if (top) repl_markdown.BOX_TL else repl_markdown.BOX_BL);
    var i: usize = 1;
    while (i + 1 < cols) : (i += 1) {
        try writer.writeAll(repl_markdown.BOX_H);
    }
    try writer.writeAll(if (top) repl_markdown.BOX_TR else repl_markdown.BOX_BR);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
}

fn writeAssistantBriefNotice(writer: anytype, cols: usize, hidden_rows: usize, options: anytype) !void {
    const use_color = repl_markdown.shouldStyle(options);
    const width = assistantInnerWidthForOptions(cols, options);

    if (!suppressAssistantBorder(options)) {
        if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(repl_markdown.BOX_V);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeByte(' ');
    }

    var msg_buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &msg_buf,
        "{s} brief view hidden {d} more row{s} \xe2\x88\x99 Ctrl+Shift+B full",
        .{ figures.ELLIPSIS, hidden_rows, if (hidden_rows == 1) "" else "s" },
    ) catch "brief view hidden";
    var clipped_buf: [160]u8 = undefined;
    const clipped = clipEndInto(clipped_buf[0..], msg, width);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
    try writer.writeAll(clipped);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
}

fn renderAssistantEndRows(writer: anytype, cols: usize, row_from: usize, row_to: usize, decor_state: TranscriptDecorState, options: anytype) !void {
    if (row_from >= row_to) return;

    if (isBriefMode(options) and decor_state.assistant_brief_hidden_rows > 0) {
        if (row_from == 0) {
            try writeAssistantBriefNotice(writer, cols, decor_state.assistant_brief_hidden_rows, options);
            try writer.writeByte('\n');
        }
        if (!suppressAssistantBorder(options) and row_to > 1) {
            try writeAssistantCardBorder(writer, cols, false, options);
            try writer.writeByte('\n');
        }
        return;
    }

    if (suppressAssistantBorder(options)) return;
    try writeAssistantCardBorder(writer, cols, false, options);
    try writer.writeByte('\n');
}

pub fn renderFullScreenWithCursor(
    writer: anytype,
    transcript: *const UiTranscript,
    show_prompt: bool,
    input_text: []const u8,
    input_cursor: usize,
    scroll_offset: usize,
    hint: []const u8,
    mode: anytype,
    options: anytype,
) !void {
    return renderFullScreenWithCursorSelection(writer, transcript, show_prompt, input_text, input_cursor, scroll_offset, hint, 0, mode, options);
}

pub fn renderFullScreenWithCursorSelection(
    writer: anytype,
    transcript: *const UiTranscript,
    show_prompt: bool,
    input_text: []const u8,
    input_cursor: usize,
    scroll_offset: usize,
    hint: []const u8,
    slash_suggestion_selection: usize,
    mode: anytype,
    options: anytype,
) !void {
    return renderFullScreenInternal(writer, transcript, show_prompt, input_text, input_cursor, scroll_offset, hint, slash_suggestion_selection, mode, options);
}

pub fn renderFullScreen(
    writer: anytype,
    transcript: *const UiTranscript,
    show_prompt: bool,
    input_text: []const u8,
    scroll_offset: usize,
    hint: []const u8,
    mode: anytype,
    options: anytype,
) !void {
    return renderFullScreenInternal(writer, transcript, show_prompt, input_text, input_text.len, scroll_offset, hint, 0, mode, options);
}

/// The row that stands in for transcript scrolled off the top: a muted hint,
/// not transcript text.
fn writeEarlierIndicator(writer: anytype, hidden: usize, cols: usize, options: anytype) !void {
    var buf: [80]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, figures.ELLIPSIS ++ " {d} earlier {s} above", .{ hidden, if (hidden == 1) "line" else "lines" }) catch "";
    const fit = utf8RowBoundary(text, 0, cols);
    const use_color = repl_markdown.shouldStyle(options);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
    try writer.writeAll(text[0..fit.end_byte]);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
    try writer.writeByte('\n');
}

test "the earlier-lines indicator is a hint, not transcript text" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // Plain here (no terminal under the test); on a terminal it is muted.
    try writeEarlierIndicator(&w, 7, 80, .{ .color_enabled = false });
    try testing.expectEqualStrings(figures.ELLIPSIS ++ " 7 earlier lines above\n", buf[0..w.end]);
    w = std.Io.Writer.fixed(&buf);
    try writeEarlierIndicator(&w, 1, 80, .{ .color_enabled = false });
    try testing.expectEqualStrings(figures.ELLIPSIS ++ " 1 earlier line above\n", buf[0..w.end]);
}

/// Paint rows `start_row..end_row` of the transcript laid out at `cols`,
/// every row ending in a newline: the transcript part of the fullscreen
/// frame, and what the inline view prints for a block it shows (a reply, a
/// tool call, a command's answer), so both views paint the same rows.
pub fn paintTranscriptRows(writer: anytype, transcript: *const UiTranscript, cols: usize, start_row: usize, end_row: usize, options: anytype) !void {
    const line_spacing = repl_spinner.boundedLineSpacingRows(if (isBriefMode(options) or isCleanDensity(options)) 0 else options.transcript_line_spacing);
    var md_state = repl_markdown.MarkdownRenderState{};
    var decor_state: TranscriptDecorState = .{};
    var row_cursor: usize = 0;
    for (transcript.lines.items, 0..) |line, line_idx| {
        const divider_label = parseTranscriptDividerLabel(line);
        const assistant_start = isTranscriptAssistantBlockStart(line);
        const assistant_end = isTranscriptAssistantBlockEnd(line);
        const user_start = isTranscriptUserBlockStart(line);
        const user_end = isTranscriptUserBlockEnd(line);
        const is_structural = divider_label != null or assistant_start or assistant_end or user_start or user_end;
        const line_rows = transcriptLineRows(transcript.lines.items, line_idx, cols, decor_state, options);
        const line_start = row_cursor;
        const line_end = row_cursor + line_rows;
        var next_decor_state = decor_state;
        advanceTranscriptDecorState(line, cols, &next_decor_state, options, transcriptLinesAfter(transcript, line_idx));
        const next = if (line_idx + 1 < transcript.lines.items.len) transcript.lines.items[line_idx + 1] else null;
        const next_line_rows = if (next != null) transcriptLineRows(transcript.lines.items, line_idx + 1, cols, next_decor_state, options) else null;
        const spacing_rows = transcriptSpacingRows(line, next, line_spacing, next_decor_state, line_rows, next_line_rows);
        const block_end = line_end + spacing_rows;

        if (block_end <= start_row) {
            // r4-transcript-01: also skip markdown-state tracking for
            // the raw user-block content itself (not just its
            // start/end markers) -- `renderUserWrappedLineRows` never
            // parses it as markdown, so nothing should update
            // `md_state` on its account either, matching how the
            // structural marker lines are already excluded below.
            if (!is_structural and !decor_state.in_user_block) {
                repl_markdown.advanceMarkdownStateForLine(line, &md_state);
            }
            decor_state = next_decor_state;
            row_cursor = block_end;
            continue;
        }
        if (line_start >= end_row) break;

        if (line_end > start_row and line_start < end_row) {
            const row_from = if (start_row > line_start) start_row - line_start else 0;
            const row_to = if (end_row < line_end) end_row - line_start else line_rows;
            if (divider_label) |label| {
                if (row_from == 0 and row_to > 0) {
                    try writeTranscriptDivider(writer, label, cols, options);
                    try writer.writeByte('\n');
                }
            } else if (assistant_start) {
                if (row_from == 0 and row_to > 0) {
                    try writeAssistantCardBorder(writer, cols, true, options);
                    try writer.writeByte('\n');
                }
            } else if (assistant_end) {
                try renderAssistantEndRows(writer, cols, row_from, row_to, decor_state, options);
            } else if (user_start or user_end) {
                // r4-transcript-01: never a border in either mode
                // (see visualRowsForTranscriptLineWithState) -- these
                // markers only exist to flip in_user_block.
            } else if (decor_state.in_user_block) {
                try renderUserWrappedLineRows(writer, line, cols, row_from, row_to, options, decor_state.user_line_index == 0);
            } else {
                const render_kind = repl_markdown.classifyLineRenderKind(line, &md_state);
                var row_wrap: RowWrap = .{};
                const banner_row = if (decor_state.in_assistant_block) null else bannerRowOf(line);
                if (banner_row) |b| {
                    if (row_from == 0) try paintBannerRow(writer, line, b, cols, options);
                } else if (!decor_state.in_assistant_block and thinkingBodyWraps(transcript.lines.items, line_idx, cols)) {
                    // Reasoning under a thinking block's title.
                    try renderThinkingWrappedRows(writer, line, cols, row_from, row_to, options);
                } else if (!decor_state.in_assistant_block and row_wrap.build(transcript.lines.items, line_idx, cols, options)) {
                    // A brand row wider than the terminal, wrapped with
                    // its style carried onto the continuation rows.
                    try row_wrap.paint(writer, row_from, row_to);
                } else if (!decor_state.in_assistant_block and row_from == 0 and try renderBrandTranscriptRow(writer, transcript.lines.items, line_idx, cols, options)) {
                    // Painted whole by the brand row painter.
                } else if (decor_state.in_assistant_block) {
                    try renderAssistantWrappedLineRows(writer, line, cols, row_from, row_to, decor_state, options);
                } else if (render_kind == .plain and bulletHangs(line, cols)) {
                    try renderBulletWrappedRows(writer, line, cols, row_from, row_to, &md_state, options);
                } else {
                    try renderWrappedLineRows(writer, line, cols, row_from, row_to, render_kind, &md_state, options);
                }
            }
        }

        if (!is_structural and !decor_state.in_user_block) {
            repl_markdown.advanceMarkdownStateForLine(line, &md_state);
        }
        decor_state = next_decor_state;

        if (spacing_rows > 0 and line_end < end_row and block_end > start_row) {
            const blank_start = if (start_row > line_end) start_row else line_end;
            const blank_end = if (end_row < block_end) end_row else block_end;
            var blank_row = blank_start;
            while (blank_row < blank_end) : (blank_row += 1) {
                try writer.writeByte('\n');
            }
        }

        row_cursor = block_end;
    }
}

/// The transcript row `lines[line_idx]` starts on at `cols`: the rows of every
/// line above it and the blank rows between them.
pub fn transcriptRowOfLine(transcript: *const UiTranscript, line_idx: usize, cols: usize, options: anytype) usize {
    const line_spacing = repl_spinner.boundedLineSpacingRows(if (isBriefMode(options) or isCleanDensity(options)) 0 else options.transcript_line_spacing);
    var total: usize = 0;
    var decor_state: TranscriptDecorState = .{};
    const lines = transcript.lines.items;
    for (lines[0..@min(line_idx, lines.len)], 0..) |line, idx| {
        const line_rows = transcriptLineRows(lines, idx, cols, decor_state, options);
        total += line_rows;
        var next_state = decor_state;
        advanceTranscriptDecorState(line, cols, &next_state, options, transcriptLinesAfter(transcript, idx));
        const next = if (idx + 1 < lines.len) lines[idx + 1] else null;
        const next_line_rows = if (next != null) transcriptLineRows(lines, idx + 1, cols, next_state, options) else null;
        total += transcriptSpacingRows(line, next, line_spacing, next_state, line_rows, next_line_rows);
        decor_state = next_state;
    }
    return total;
}

/// Inline view: paint the transcript's lines from `first_line` on, the rows
/// the fullscreen frame would show for them, with the lines above as their
/// context (a command's answer is only styled under its echo, a result row
/// only under its call). `cols` is the terminal's width.
pub fn writeTranscriptTail(writer: anytype, transcript: *const UiTranscript, first_line: usize, cols: usize, options: anytype) !void {
    const width = @max(cols, 1);
    const start_row = transcriptRowOfLine(transcript, first_line, width, options);
    const end_row = transcriptVisualRows(transcript, width, options);
    if (end_row <= start_row) return;
    try paintTranscriptRows(writer, transcript, width, start_row, end_row, options);
}

/// `paintTranscriptRows` with the selected cells in inverse video.
fn paintSelectedTranscriptRows(writer: anytype, transcript: *const UiTranscript, cols: usize, start_row: usize, end_row: usize, range: repl_selection.Range, options: anytype) !void {
    var painted = std_io.StringBuilder.init(rt.gpa);
    defer painted.deinit();
    try paintTranscriptRows(painted.writer(), transcript, cols, start_row, end_row, options);
    var it = std.mem.splitScalar(u8, painted.items(), '\n');
    var row = start_row;
    while (it.next()) |bytes| : (row += 1) {
        if (range.columns(row)) |c| {
            try repl_selection.writeHighlightedRow(writer, bytes, c.from, c.to);
        } else {
            try writer.writeAll(bytes);
        }
        if (it.peek() != null) try writer.writeByte('\n');
    }
}

/// Hand the selected text over to be copied, off-screen rows included.
fn extractSelection(transcript: *const UiTranscript, cols: usize, total_rows: usize, range: repl_selection.Range, options: anytype) !void {
    if (range.start.row >= total_rows) return;
    const end_row = @min(range.end.row + 1, total_rows);
    var painted = std_io.StringBuilder.init(rt.gpa);
    defer painted.deinit();
    try paintTranscriptRows(painted.writer(), transcript, cols, range.start.row, end_row, options);
    var text = std_io.StringBuilder.init(rt.gpa);
    defer text.deinit();
    var it = std.mem.splitScalar(u8, painted.items(), '\n');
    var row = range.start.row;
    while (it.next()) |bytes| : (row += 1) {
        const c = range.columns(row) orelse break;
        if (row >= end_row) break;
        if (row > range.start.row) try text.appendSlice("\n");
        try repl_selection.appendRowText(&text, bytes, c.from, c.to);
    }
    repl_selection.setCopied(try rt.gpa.dupe(u8, std.mem.trim(u8, text.items(), "\n")));
}

fn renderFullScreenInternal(
    writer: anytype,
    transcript: *const UiTranscript,
    show_prompt: bool,
    input_text: []const u8,
    input_cursor: usize,
    scroll_offset: usize,
    hint: []const u8,
    slash_suggestion_selection: usize,
    mode: anytype,
    options: anytype,
) !void {
    // DEC 2026: open a synchronized update so the whole frame lands
    // atomically (no flicker) on capable terminals. Closed at the tail.
    const sync_output = synchronizedOutputEnabled(options);
    if (sync_output) try writer.writeAll(terminal_caps.BSU);

    try writer.writeAll("\x1b[2J\x1b[H");

    const rows = repl_spinner.terminalRows();
    const cols = repl_spinner.terminalCols();
    const margin = repl_spinner.boundedBottomMarginRows(rows, options.bottom_margin_rows);
    const window_rows = transcriptWindowRows(rows, options);
    const show_transcript = shouldShowTranscript(options);
    const total_rows = if (show_transcript) transcriptVisualRows(transcript, cols, options) else 1;
    const max_off = if (show_transcript) maxScrollOffset(transcript, rows, cols, options) else 0;
    const offset = if (show_transcript) clampScrollOffset(scroll_offset, transcript, rows, cols, options) else 0;

    if (topContextBarRows(options) > 0) {
        try renderTopContextBar(writer, options, mode, cols);
        try writer.writeByte('\n');
    }

    const end_row = total_rows - offset;
    var content_rows = window_rows;
    var start_row = if (end_row > content_rows) end_row - content_rows else 0;
    // While a dialog is open the few rows above it are context for the
    // question; they are not given up to the "earlier rows" line.
    var show_earlier_indicator = show_transcript and start_row > 0 and window_rows > 1 and dialog_reserved_rows.load(.acquire) == 0;

    if (show_earlier_indicator) {
        content_rows = window_rows - 1;
        start_row = if (end_row > content_rows) end_row - content_rows else 0;
        show_earlier_indicator = start_row > 0;
    }

    if (show_earlier_indicator) try writeEarlierIndicator(writer, start_row, cols, options);

    if (show_transcript) {
        const screen_top = 1 + topContextBarRows(options) + @as(usize, @intFromBool(show_earlier_indicator));
        repl_selection.setView(.{ .screen_top = screen_top, .first_row = start_row, .rows = end_row - start_row });
        if (repl_selection.takeCopyRequest()) |range| extractSelection(transcript, cols, total_rows, range, options) catch {};
        if (repl_selection.range()) |range| {
            try paintSelectedTranscriptRows(writer, transcript, cols, start_row, end_row, range, options);
        } else {
            try paintTranscriptRows(writer, transcript, cols, start_row, end_row, options);
        }
    } else {
        repl_selection.setView(.{});
        try renderCollapsedTranscriptPlaceholder(writer, transcript, cols, options);
    }

    const actual_input = if (show_prompt) input_text else "";
    // Shell ("!") and memory ("#") input: the mode character becomes the
    // prompt glyph, so the composer paints that label and the text after it.
    const input_mode = composerInputMode(actual_input, options);
    const composer_label: []const u8 = switch (input_mode) {
        .shell => "!",
        .memory => "#",
        .prompt => options.prompt_label,
    };
    const mode_prefix = composerModePrefixLen(actual_input, input_mode);
    const composer_text = actual_input[mode_prefix..];
    const composer_cursor = input_cursor -| mode_prefix;
    const input_rows = inputContentRows(composer_text, cols);
    const chrome_gutter_rows = bottomChromeGutterRows(rows);
    const status_row = if (rows > margin) rows - margin else 1;
    // Brand chrome: the status line sits directly under the composer's
    // lower rule, on the last usable row. The legacy footer keeps its
    // gutters and its separate status row.
    const compact_chrome = @hasField(@TypeOf(options), "legacy_footer") and !options.legacy_footer;
    const footer_row = if (compact_chrome) status_row else if (status_row > chrome_gutter_rows + 1) status_row - chrome_gutter_rows - 1 else 1;
    const input_bottom_row = if (compact_chrome)
        (if (footer_row > 1) footer_row - 1 else 1)
    else if (footer_row > chrome_gutter_rows + 1) footer_row - chrome_gutter_rows - 1 else 1;
    // Reserve rows for multi-line input
    const input_first_row = if (input_bottom_row > input_rows) input_bottom_row - input_rows else 1;
    const input_top_row = if (input_first_row > 1) input_first_row - 1 else 1;

    var clear_row = input_top_row;
    while (clear_row <= rows) : (clear_row += 1) {
        try writer.print("\x1b[{d};1H\x1b[2K", .{clear_row});
    }

    try writer.print("\x1b[{d};1H\x1b[2K", .{input_top_row});
    try renderComposerBorder(writer, cols, true, mode, options);

    if (show_prompt) {
        const shortcut_rows = try renderShortcutsPanelOverlay(writer, cols, input_top_row, options);
        if (shortcut_rows == 0) {
            const strip_rows = try renderPromptStripOverlay(writer, cols, input_top_row, options);
            const overlay_top_row = input_top_row -| strip_rows;
            const rendered_footer_overlay = try renderFooterRowsOverlay(writer, cols, overlay_top_row, options);
            if (!rendered_footer_overlay) {
                const rendered_reference_overlay = try renderReferenceSuggestionOverlay(writer, cols, overlay_top_row, options);
                if (!rendered_reference_overlay) {
                    try renderSlashSuggestionOverlay(writer, actual_input, cols, overlay_top_row, slash_suggestion_selection, options);
                }
            }
        }
    }

    try renderMultiLineInput(writer, composer_label, composer_text, cols, input_first_row, input_rows, show_prompt and actual_input.len == 0, options);

    try writer.print("\x1b[{d};1H\x1b[2K", .{input_bottom_row});
    try renderComposerBorder(writer, cols, false, mode, options);

    try writer.print("\x1b[{d};1H\x1b[2K", .{footer_row});
    try renderPromptFooter(writer, options, mode, cols, actual_input);

    // The compact brand chrome has no second row: clearing `status_row`
    // here would wipe the status line that was just painted on it.
    if (!compact_chrome) {
        try writer.print("\x1b[{d};1H\x1b[2K", .{status_row});
        try renderStatusLine(writer, options, mode, offset, max_off, hint, cols);
    }

    // Place cursor at the input_cursor position within the rendered input.
    // While a turn runs (no prompt) the composer is empty and the cursor
    // still belongs in it, not after the status line text, which is where
    // the last write above leaves it; the working indicator then moves it
    // after whatever has been typed ahead.
    const cursor_pos = computeMultilineCursorPosition(composer_label, composer_text, if (show_prompt) composer_cursor else 0, cols, input_rows, composerUsesLegacyChrome(options));
    const target_row = input_first_row + cursor_pos.row;
    try writer.print("\x1b[{d};{d}H", .{ target_row, cursor_pos.col });

    // DEC 2026: close the synchronized update so the terminal flushes the
    // assembled frame in one shot.
    if (sync_output) try writer.writeAll(terminal_caps.ESU);
}

fn tryAppendFooterSegment(buf: []u8, pos: *usize, cols: usize, text: []const u8) bool {
    if (text.len == 0) return false;
    const limit = @min(cols, buf.len);
    const sep = if (pos.* > 0) FOOTER_SEGMENT_SEPARATOR else "";
    if (pos.* + sep.len + text.len > limit) return false;
    if (sep.len > 0) appendLiteral(buf, pos, sep);
    appendLiteral(buf, pos, text);
    return true;
}

fn forceAppendFooterSegment(buf: []u8, pos: *usize, cols: usize, text: []const u8) void {
    if (text.len == 0) return;
    const limit = @min(cols, buf.len);
    if (limit <= pos.*) return;
    if (pos.* > 0) {
        if (pos.* + FOOTER_SEGMENT_SEPARATOR.len > limit) return;
        appendLiteral(buf, pos, FOOTER_SEGMENT_SEPARATOR);
    }
    if (limit <= pos.*) return;
    const take = @min(text.len, limit - pos.*);
    appendLiteral(buf, pos, text[0..take]);
}

fn appendBestFooterSegment(buf: []u8, pos: *usize, cols: usize, candidates: []const []const u8, required: bool) void {
    for (candidates) |candidate| {
        if (tryAppendFooterSegment(buf, pos, cols, candidate)) return;
    }
    if (required and candidates.len > 0) {
        forceAppendFooterSegment(buf, pos, cols, candidates[candidates.len - 1]);
    }
}

const FooterSegmentTone = enum {
    accent,
    selected,
    dim,
    plain,
    danger,
};

fn writeFooterSegment(writer: anytype, used_cols: *usize, cols: usize, text: []const u8, tone: FooterSegmentTone, options: anytype) !bool {
    if (text.len == 0) return false;
    const sep = if (used_cols.* > 0) FOOTER_SEGMENT_SEPARATOR else "";
    if (used_cols.* + sep.len + text.len > cols) return false;

    if (sep.len > 0) {
        if (repl_markdown.shouldStyle(options)) try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(sep);
        if (repl_markdown.shouldStyle(options)) try writer.writeAll(repl_markdown.ANSI_RESET);
    }

    if (repl_markdown.shouldStyle(options)) {
        switch (tone) {
            .accent => try writer.writeAll(repl_markdown.promptAnsi(options)),
            .selected => {
                try writer.writeAll(repl_markdown.promptAnsi(options));
                try writer.writeAll(repl_markdown.ANSI_BOLD);
            },
            .dim => try writer.writeAll(repl_markdown.ANSI_DIM),
            .plain => {},
            .danger => {
                try writer.writeAll(repl_markdown.ANSI_BOLD);
                try writer.writeAll(repl_markdown.errorPrefixAnsi(options));
            },
        }
    }
    try writer.writeAll(text);
    if (repl_markdown.shouldStyle(options) and tone != .plain) {
        try writer.writeAll(repl_markdown.ANSI_RESET);
    }

    used_cols.* += sep.len + text.len;
    return true;
}

fn writeBestFooterSegment(writer: anytype, used_cols: *usize, cols: usize, candidates: []const []const u8, tone: FooterSegmentTone, options: anytype) !void {
    for (candidates) |candidate| {
        if (try writeFooterSegment(writer, used_cols, cols, candidate, tone, options)) return;
    }
}

fn promptLineCount(input_text: []const u8) usize {
    if (input_text.len == 0) return 0;
    var lines: usize = 1;
    for (input_text) |ch| {
        if (ch == '\n') lines += 1;
    }
    return lines;
}

fn promptCharCount(input_text: []const u8) usize {
    var count: usize = 0;
    for (input_text) |ch| {
        if ((ch & 0xC0) != 0x80) count += 1;
    }
    return count;
}

fn renderDraftMeter(writer: anytype, used_cols: *usize, cols: usize, input_text: []const u8, options: anytype) !void {
    if (input_text.len == 0) return;

    const chars = promptCharCount(input_text);
    const lines = promptLineCount(input_text);
    var full_buf: [96]u8 = undefined;
    var compact_buf: [48]u8 = undefined;
    var min_buf: [24]u8 = undefined;

    const full = if (lines > 1)
        std.fmt.bufPrint(&full_buf, "draft {d} chars / {d} lines", .{ chars, lines }) catch ""
    else
        std.fmt.bufPrint(&full_buf, "draft {d} chars", .{chars}) catch "";
    const compact = if (lines > 1)
        std.fmt.bufPrint(&compact_buf, "draft {d}c/{d}l", .{ chars, lines }) catch ""
    else
        std.fmt.bufPrint(&compact_buf, "draft {d}c", .{chars}) catch "";
    const minimal = std.fmt.bufPrint(&min_buf, "{d}c", .{chars}) catch "";

    const candidates = [_][]const u8{ full, compact, minimal };
    try writeBestFooterSegment(writer, used_cols, cols, &candidates, .dim, options);
}

/// repl-ux-01: the reference `getNextPermissionMode` footer chip table
/// (cc_strings.txt `var W=[{label:"default",...},{label:"accept edits
/// on",symbol:xke,color:"autoAccept"},{label:"plan mode
/// on",symbol:dkt,color:"planMode"},{label:"auto mode
/// on",symbol:xke,color:"warning"}]` where `dkt="⏸"` and
/// `xke="⏵⏵"`). `.default` and `.dontAsk` render no chip at all,
/// matching the reference (dontAsk never appears in the Shift+Tab cycle).
fn permissionModeChipText(buf: []u8, live_mode: permission_decision.Mode) []const u8 {
    return switch (live_mode) {
        .default, .dontAsk => "",
        .acceptEdits => std.fmt.bufPrint(buf, "\xe2\x96\xb8\xe2\x96\xb8 accept edits on", .{}) catch "accept edits on",
        // Brand glyph set: every mode reads `▸▸`.
        .plan => std.fmt.bufPrint(buf, "\xe2\x96\xb8\xe2\x96\xb8 plan mode on", .{}) catch "plan mode on",
        .bypassPermissions => std.fmt.bufPrint(buf, "\xe2\x96\xb8\xe2\x96\xb8 auto mode on", .{}) catch "auto mode on",
        // hooks-permissions-05: the reference's sixth mode, distinct from the
        // `bypassPermissions` chip above (whose text predates `.auto` and
        // reuses "auto mode on" for an unrelated concept). Reference
        // mode-metadata: `auto:{indicator:"auto mode",color:"warning"}` --
        // used verbatim (no "on" suffix) so the two chips never read as the
        // same mode.
        .auto => std.fmt.bufPrint(buf, "\xe2\x96\xb8\xe2\x96\xb8 auto mode", .{}) catch "auto mode",
    };
}

fn permissionModeChipTone(live_mode: permission_decision.Mode) FooterSegmentTone {
    return switch (live_mode) {
        .default, .dontAsk => .plain,
        .acceptEdits => .accent,
        .plan => .accent,
        .bypassPermissions => .danger,
        // hooks-permissions-05: reference color "warning" -- `.danger` is the
        // closest existing footer tone (also used for bypassPermissions' own
        // warning-colored chip).
        .auto => .danger,
    };
}

fn renderPermissionModeChip(writer: anytype, used_cols: *usize, cols: usize, options: anytype) !void {
    if (!@hasField(@TypeOf(options), "live_permission_mode")) return;
    var chip_buf: [48]u8 = undefined;
    const chip = permissionModeChipText(&chip_buf, options.live_permission_mode);
    if (chip.len == 0) return;
    _ = try writeFooterSegment(writer, used_cols, cols, chip, permissionModeChipTone(options.live_permission_mode), options);
}

/// repl-ux-missed-128 / repl-ux-missed-130: once context usage crosses
/// this percent-used threshold, show the proactive footer warning below
/// -- well before compaction is actually forced, mirroring the
/// reference's live, escalating notice (as opposed to zcode's prior
/// only-after-the-fact compact-boundary marker in the transcript).
const CONTEXT_LOW_WARNING_USED_PCT: usize = 90;

/// Tokens currently occupying the context window, for the status meter. Prefer
/// the provider's REAL reported prompt-token count (e.g. Ollama's
/// prompt_eval_count, surfaced as last_input_tokens) once a response has come
/// back; fall back to the pre-send estimate only before the first response.
/// The estimate heavily overcounts -- it charges roughly one token per
/// punctuation character across every tool's JSON schema -- so a fresh session
/// used to read ~100% used and flash "Context low (0% remaining)" right after a
/// one-word "hi". Using the real count keeps the meter honest.
///
/// The real count is the WHOLE prompt: billable input plus the cached prefix.
/// Anthropic reports a cache hit outside `input_tokens`, and zcode's cache
/// breakpoint puts the history and the tool schemas inside the cached prefix,
/// so `last_input_tokens` alone is just the volatile tail -- a few hundred
/// tokens however long the session runs. Reading only that made the meter sit
/// near 0% and silenced the near-capacity warning entirely.
fn contextUsedTokens(metrics: anytype) usize {
    const M = @TypeOf(metrics);
    const cache_read = if (@hasField(M, "last_cache_read_tokens")) metrics.last_cache_read_tokens else @as(usize, 0);
    const cache_creation = if (@hasField(M, "last_cache_creation_tokens")) metrics.last_cache_creation_tokens else @as(usize, 0);
    const reported = metrics.last_input_tokens +| cache_read +| cache_creation;
    if (reported > 0) return reported;
    return metrics.last_prompt_tokens;
}

/// Denominator for the context meter: the full model context window, so the
/// meter reads "share of the window consumed" (Claude-Code style). Falls back
/// to the input budget only when the window is unknown. Dividing by the input
/// budget (window minus reserved output) made the meter read materially higher
/// than the intuitive "% of the window used".
fn contextWindowBase(metrics: anytype, options: anytype) usize {
    if (@hasField(@TypeOf(options), "status_model_context_window") and options.status_model_context_window > 0)
        return options.status_model_context_window;
    if (metrics.last_budget_input > 0) return metrics.last_budget_input;
    return 0;
}

/// Compute the reference's "Context low (N% remaining) \xc2\xb7 Run
/// /compact to compact & continue" line (cc_strings.txt: `` `Context low
/// (${pctLeft}% remaining) \xB7 ${...}` ``, "Run /compact to compact &
/// continue"), or its off-variant "Context low (N% remaining) \xc2\xb7
/// auto-compact is off \xc2\xb7 /config to turn it on" when
/// `options.autocompact_enabled` is present and false -- the reference
/// does not suggest a command that will not self-trigger. Reuses the
/// same percent-used inputs `buildTokenStatusVariants` already computes
/// from the status-metrics provider and the model's context window -- no
/// new plumbing needed. Returns "" when there is no metrics provider, no
/// usage data yet, or usage is still comfortably below the threshold.
/// A caller that does not carry `autocompact_enabled` at all (existing
/// call sites/tests) gets the normal "/compact" variant, matching prior
/// behavior exactly.
fn computeContextLowWarning(buf: []u8, options: anytype) []const u8 {
    if (!@hasField(@TypeOf(options), "status_metrics_provider")) return "";
    const provider = options.status_metrics_provider orelse return "";
    const metrics = provider.get(provider.ctx);

    const ctx_base = contextWindowBase(metrics, options);
    const used_tokens = contextUsedTokens(metrics);
    if (ctx_base == 0 or used_tokens == 0) return "";

    const used_pct = @min(@as(usize, 100), (used_tokens * 100) / ctx_base);
    if (used_pct < CONTEXT_LOW_WARNING_USED_PCT) return "";

    const percent_left = 100 -| used_pct;
    const autocompact_enabled = if (@hasField(@TypeOf(options), "autocompact_enabled")) options.autocompact_enabled else true;
    if (!autocompact_enabled) {
        return std.fmt.bufPrint(
            buf,
            "Context low ({d}% remaining) \xc2\xb7 auto-compact is off \xc2\xb7 /config to turn it on",
            .{percent_left},
        ) catch "";
    }
    return std.fmt.bufPrint(buf, "Context low ({d}% remaining) \xc2\xb7 Run /compact to compact & continue", .{percent_left}) catch "";
}

fn renderContextLowWarning(writer: anytype, used_cols: *usize, cols: usize, options: anytype) !void {
    var warning_buf: [96]u8 = undefined;
    const warning = computeContextLowWarning(&warning_buf, options);
    if (warning.len == 0) return;
    _ = try writeFooterSegment(writer, used_cols, cols, warning, .danger, options);
}

/// r3-chrome-04: the reference default footer (edualc
/// PromptInputFooterLeftSide.tsx:411, "? for shortcuts" -- hidden only
/// when a custom `statusLine` command is configured (config-layout-16:
/// `options.status_line_text`, refreshed by the REPL's own footer-state
/// tick from a spawned `statusLine.command` in settings.json)) paired with
/// the persistent permission-mode chip from PromptInputFooter,
/// right-aligned on the same row. The context-low warning and the
/// queued-message notice keep the same priority they had in the legacy
/// multi-segment footer: both are more urgent than either the configured
/// statusLine text or the static "? for shortcuts" hint, so they replace
/// it on the left when present.
fn footerCells(text: []const u8) usize {
    return utf8RowBoundary(text, 0, std.math.maxInt(usize)).cells;
}

/// One piece of the status line: a middle-dot separator when something is
/// already on the row, then `text` in `ansi`. A piece that does not fit is
/// cut at the right edge rather than dropped, so a warning is never lost.
fn writeStatusPiece(writer: anytype, used: *usize, cols: usize, text: []const u8, ansi: []const u8, use_color: bool) !void {
    if (text.len == 0 or used.* >= cols) return;
    const sep = "  \xc2\xb7  ";
    const sep_cells: usize = if (used.* > 0) 5 else 0;
    if (used.* + sep_cells >= cols) return;
    if (sep_cells > 0) {
        if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(sep);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
        used.* += sep_cells;
    }
    const fit = utf8RowBoundary(text, 0, cols - used.*);
    if (use_color and ansi.len > 0) try writer.writeAll(ansi);
    try writer.writeAll(text[0..fit.end_byte]);
    if (use_color and ansi.len > 0) try writer.writeAll(repl_markdown.ANSI_RESET);
    used.* += fit.cells;
}

fn footerContextText(buf: []u8, options: anytype) []const u8 {
    if (!@hasField(@TypeOf(options), "status_metrics_provider")) return "";
    const provider = options.status_metrics_provider orelse return "";
    const metrics = provider.get(provider.ctx);
    const ctx_base = contextWindowBase(metrics, options);
    const used_tokens = contextUsedTokens(metrics);
    if (ctx_base == 0 or used_tokens == 0) return "";
    const used_pct = @min(@as(usize, 100), (used_tokens * 100) / ctx_base);
    if (used_pct == 0) return "";
    return std.fmt.bufPrint(buf, "{d}% context", .{used_pct}) catch "";
}

/// The `▸▸` chip the status line shows for the composer's shell and memory
/// modes (a draft that starts with `!` or `#`), or null for a plain prompt.
fn composerModeChip(input_text: []const u8, options: anytype) ?[]const u8 {
    return switch (composerInputMode(input_text, options)) {
        .shell => "\xe2\x96\xb8\xe2\x96\xb8 shell mode",
        .memory => "\xe2\x96\xb8\xe2\x96\xb8 memory mode",
        .prompt => null,
    };
}

/// The `▸▸` chip for a session mode other than the default (`/mode
/// planning`, ...); empty for execution or when no mode is known.
fn sessionModeChip(mode: anytype) []const u8 {
    const M = @TypeOf(mode);
    if (M == void) return "";
    if (@typeInfo(M) != .@"enum") return "";
    if (!@hasField(M, "planning")) return "";
    return switch (mode) {
        .planning => "\xe2\x96\xb8\xe2\x96\xb8 planning",
        .brainstorm => "\xe2\x96\xb8\xe2\x96\xb8 brainstorm",
        .review => "\xe2\x96\xb8\xe2\x96\xb8 review",
        else => "",
    };
}

fn renderDefaultFooterLine(writer: anytype, options: anytype, cols: usize) !void {
    return renderBrandStatusLine(writer, options, cols, "");
}

/// The colour of whatever stands in for the status line's details: rose for
/// the context-low warning and for a notice that opens with the failed mark
/// (an editor that would not start or exited non-zero), muted for every
/// other notice.
fn statusOverrideAnsi(options: anytype, override: []const u8, warning: []const u8, notice: []const u8) []const u8 {
    const is_warning = warning.len > 0 and override.ptr == warning.ptr;
    const is_failure = notice.len > 0 and override.ptr == notice.ptr and std.mem.startsWith(u8, notice, figures.FAILED_MARK ++ " ");
    return if (is_warning or is_failure) repl_markdown.errorPrefixAnsi(options) else repl_markdown.ANSI_DIM;
}

fn renderBrandStatusLine(writer: anytype, options: anytype, cols: usize, input_text: []const u8) !void {
    return renderBrandStatusLineWithMode(writer, options, cols, input_text, {});
}

/// The brand status line, directly under the composer: the modes first as
/// mint `▸▸` chips (the permission mode when it is not the default, the
/// session mode, the composer's shell or memory mode), then model, branch
/// and context use, with the shortcuts hint at the right edge. A transient
/// notice (such as "press ctrl+c again to exit"), a context-low warning, a
/// queued-prompt notice or a custom status line replaces the model/branch
/// details, never a mode.
fn renderBrandStatusLineWithMode(writer: anytype, options: anytype, cols: usize, input_text: []const u8, mode: anytype) !void {
    if (cols == 0) return;
    const use_color = repl_markdown.shouldStyle(options);
    const O = @TypeOf(options);

    var warning_buf: [96]u8 = undefined;
    const warning = computeContextLowWarning(&warning_buf, options);
    const notice: []const u8 = if (@hasField(O, "status_notice")) options.status_notice else "";
    var custom_buf: [1024]u8 = undefined;
    const custom: []const u8 = if (@hasField(O, "status_line_text")) statusLineRowText(&custom_buf, options.status_line_text) else "";
    const override: []const u8 = if (notice.len > 0)
        notice
    else if (warning.len > 0)
        warning
    else if (@hasField(O, "queued_prompt_notice") and options.queued_prompt_notice.len > 0)
        options.queued_prompt_notice
    else
        "";

    var chip_buf: [48]u8 = undefined;
    const chip = if (@hasField(O, "live_permission_mode")) permissionModeChipText(&chip_buf, options.live_permission_mode) else "";
    const chip_tone: FooterSegmentTone = if (@hasField(O, "live_permission_mode")) permissionModeChipTone(options.live_permission_mode) else .plain;
    const chip_ansi: []const u8 = switch (chip_tone) {
        .accent, .selected => repl_markdown.brandAccentAnsi(options),
        .dim => repl_markdown.ANSI_DIM,
        .danger => repl_markdown.errorPrefixAnsi(options),
        .plain => "",
    };

    var used: usize = 0;
    try writeStatusPiece(writer, &used, cols, chip, chip_ansi, use_color);
    try writeStatusPiece(writer, &used, cols, sessionModeChip(mode), repl_markdown.brandAccentAnsi(options), use_color);
    try writeStatusPiece(writer, &used, cols, composerModeChip(input_text, options) orelse "", repl_markdown.brandAccentAnsi(options), use_color);

    if (override.len > 0) {
        try writeStatusPiece(writer, &used, cols, override, statusOverrideAnsi(options, override, warning, notice), use_color);
        return;
    }

    const panel_open = @hasField(O, "shortcuts_panel_visible") and options.shortcuts_panel_visible;
    const hint = if (panel_open) "? to close" else "? for shortcuts";

    // A status line command's output takes the place of the details, after
    // the mode: muted, cut to the row, and the hint only when there is room
    // left for it.
    if (custom.len > 0) {
        // Cut with an ellipsis rather than mid-word at the last column.
        const room = cols -| (used + @as(usize, if (used > 0) 5 else 0));
        var cut_buf: [1024]u8 = undefined;
        const shown = if (footerCells(custom) > room and room > 1) blk: {
            const fit = utf8RowBoundary(custom, 0, room - 1);
            // No dangling separator before the ellipsis.
            var head = std.mem.trimEnd(u8, custom[0..fit.end_byte], " ");
            if (std.mem.endsWith(u8, head, "\xc2\xb7")) head = std.mem.trimEnd(u8, head[0 .. head.len - 2], " ");
            break :blk std.fmt.bufPrint(&cut_buf, "{s}" ++ figures.ELLIPSIS, .{head}) catch custom;
        } else custom;
        try writeStatusPiece(writer, &used, cols, shown, repl_markdown.ANSI_DIM, use_color);
        return writeStatusHint(writer, used, cols, hint, use_color);
    }
    // Keep room for the hint plus a two-cell gap; a detail that would
    // crowd it out is left off.
    const detail_limit = if (cols > hint.len + 2) cols - hint.len - 2 else cols;
    var ctx_buf: [24]u8 = undefined;
    const model: []const u8 = if (@hasField(O, "status_model") and !std.mem.eql(u8, options.status_model, "unknown")) options.status_model else "";
    const branch: []const u8 = if (@hasField(O, "status_branch")) options.status_branch else "";
    const details = [_][]const u8{ model, branch, footerContextText(&ctx_buf, options) };
    for (details) |detail| {
        if (detail.len == 0) continue;
        const need = footerCells(detail) + @as(usize, if (used > 0) 5 else 0);
        if (used + need > detail_limit) continue;
        try writeStatusPiece(writer, &used, cols, detail, repl_markdown.ANSI_DIM, use_color);
    }

    try writeStatusHint(writer, used, cols, hint, use_color);
}

/// The shortcuts hint, right-aligned, when it fits after `used` cells with a
/// two-cell gap; on an otherwise empty row, as much of it as fits.
fn writeStatusHint(writer: anytype, used: usize, cols: usize, hint: []const u8, use_color: bool) !void {
    if (used + 2 + hint.len <= cols) {
        var pad = cols - used - hint.len;
        while (pad > 0) : (pad -= 1) try writer.writeByte(' ');
        if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(hint);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
    } else if (used == 0) {
        if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
        try writer.writeAll(hint[0..@min(hint.len, cols)]);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
    }
}

/// A status line command's output as the status row shows it: its first
/// line, with the script's escape sequences and control bytes taken out.
/// The status row is the terminal's last row, so a newline written there
/// scrolls the whole frame up a row, and an escape sequence would be
/// counted as cells (and cut the text short) and paint colours that are not
/// the theme's.
pub fn statusLineRowText(out: []u8, raw: []const u8) []const u8 {
    const first = std.mem.sliceTo(std.mem.trim(u8, raw, " \t\r\n"), '\n');
    var plain_buf: [1024]u8 = undefined;
    const plain = repl_markdown.stripAnsiInto(&plain_buf, first);
    var n: usize = 0;
    for (plain) |ch| {
        if (n >= out.len) break;
        if (ch == '\t') {
            out[n] = ' ';
        } else if (ch < 0x20 or ch == 0x7f) {
            continue;
        } else {
            out[n] = ch;
        }
        n += 1;
    }
    return std.mem.trim(u8, out[0..n], " ");
}

test "a status line command's output is one plain row" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "~/projects/guests \xc2\xb7 main \xc2\xb7 glm-5.3-flash",
        statusLineRowText(&buf, "\x1b[36m~/projects/guests\x1b[0m \xc2\xb7 main \xc2\xb7 glm-5.3-flash\nsecond line\n"),
    );
    try testing.expectEqualStrings("a b", statusLineRowText(&buf, "a\tb\x07\r\n"));
    try testing.expectEqualStrings("", statusLineRowText(&buf, "\n\n"));
}

fn renderPromptFooter(writer: anytype, options: anytype, mode: anytype, cols: usize, input_text: []const u8) !void {
    if (cols == 0) return;

    // r3-chrome-04: the reference's single-line default footer replaces
    // this whole multi-segment "actions" bar (and renderStatusLine's
    // "ready" row below it). `legacy_footer` is a new field on the real
    // Options struct (default false); anonymous option literals from
    // older tests that don't declare it fall through to the untouched
    // legacy path below via `!@hasField`.
    if (@hasField(@TypeOf(options), "legacy_footer") and !options.legacy_footer) {
        return renderBrandStatusLineWithMode(writer, options, cols, input_text, mode);
    }

    var used_cols: usize = 0;

    _ = try writeFooterSegment(writer, &used_cols, cols, "actions", .accent, options);
    try renderPermissionModeChip(writer, &used_cols, cols, options);

    if (@hasField(@TypeOf(options), "input_mode_label")) {
        if (options.input_mode_label.len > 0) {
            _ = try writeFooterSegment(writer, &used_cols, cols, options.input_mode_label, .dim, options);
        }
    }

    try renderDraftMeter(writer, &used_cols, cols, input_text, options);

    if (options.yolo_mode) {
        var yolo_full_buf: [32]u8 = undefined;
        var yolo_short_buf: [20]u8 = undefined;
        const yolo_full = std.fmt.bufPrint(&yolo_full_buf, "{s} auto-approve", .{figures.LIGHTNING_BOLT}) catch "";
        const yolo_short = std.fmt.bufPrint(&yolo_short_buf, "{s} yolo", .{figures.LIGHTNING_BOLT}) catch "";
        _ = try writeFooterSegment(writer, &used_cols, cols, if (yolo_full.len <= cols) yolo_full else if (yolo_short.len <= cols) yolo_short else "yolo", .danger, options);
    }

    if (options.status_show_safety) {
        const safety_tone: FooterSegmentTone = if (sandbox_mod.isDangerProfile(options.status_sandbox)) .danger else .dim;
        if (options.yolo_mode) {
            if (options.status_sandbox.len > 0) {
                _ = try writeFooterSegment(writer, &used_cols, cols, options.status_sandbox, safety_tone, options);
            }
        } else if (options.status_approval_mode.len > 0 and options.status_sandbox.len > 0) {
            var safety_full_buf: [96]u8 = undefined;
            var safety_short_buf: [72]u8 = undefined;
            const safety_full = std.fmt.bufPrint(&safety_full_buf, "{s} / {s}", .{ options.status_approval_mode, options.status_sandbox }) catch "";
            const safety_short = std.fmt.bufPrint(&safety_short_buf, "{s}/{s}", .{ options.status_approval_mode, options.status_sandbox }) catch "";
            const safety = if (safety_full.len <= cols) safety_full else if (safety_short.len <= cols) safety_short else if (options.status_sandbox.len > 0) options.status_sandbox else options.status_approval_mode;
            _ = try writeFooterSegment(writer, &used_cols, cols, safety, safety_tone, options);
        } else if (options.status_sandbox.len > 0 or options.status_approval_mode.len > 0) {
            const safety_single = if (options.status_sandbox.len > 0) options.status_sandbox else options.status_approval_mode;
            _ = try writeFooterSegment(writer, &used_cols, cols, safety_single, safety_tone, options);
        }
    }

    try renderContextLowWarning(writer, &used_cols, cols, options);

    if (@hasField(@TypeOf(options), "footer_tmux_state")) {
        if (options.footer_tmux_state.len > 0) {
            _ = try writeFooterSegment(writer, &used_cols, cols, options.footer_tmux_state, .dim, options);
        }
    }
    if (@hasField(@TypeOf(options), "footer_worktree_state")) {
        if (options.footer_worktree_state.len > 0) {
            _ = try writeFooterSegment(writer, &used_cols, cols, options.footer_worktree_state, .dim, options);
        }
    }
    if (@hasField(@TypeOf(options), "footer_agent_state")) {
        if (options.footer_agent_state.len > 0) {
            _ = try writeFooterSegment(writer, &used_cols, cols, options.footer_agent_state, .dim, options);
        }
    }

    if (!footerRowsContainKind(options, .queue) and !promptStripContainsKind(options, .queue) and @hasField(@TypeOf(options), "queued_prompt_notice")) {
        if (options.queued_prompt_notice.len > 0) {
            _ = try writeFooterSegment(writer, &used_cols, cols, options.queued_prompt_notice, .accent, options);
        }
    }

    if (!footerRowsContainKind(options, .stash) and !promptStripContainsKind(options, .stash) and @hasField(@TypeOf(options), "stashed_prompt_available")) {
        if (options.stashed_prompt_available) {
            _ = try writeFooterSegment(writer, &used_cols, cols, "stash ready", .plain, options);
        }
    }

    // The redundant `? shortcuts`, palette/model/session hints, and
    // Tab Tab density toggle live in the prompt-hint row directly above
    // this footer (see the "Enter submit · Shift+Enter newline ·
    // ? shortcuts · ctrl+x h palette" line). Repeating them in the
    // actions bar made the bottom 3 rows visually dense for no extra
    // information; the prompt-hint row is the canonical place for
    // keyboard hints and the actions bar now sticks to status
    // (auto-approve, safety, queue, stash, etc.).
}

fn footerRowsContainKind(options: anytype, kind: repl_footer.RowKind) bool {
    if (!@hasField(@TypeOf(options), "footer_rows")) return false;
    for (options.footer_rows) |row| {
        if (row.kind == kind) return true;
    }
    return false;
}

fn promptStripContainsKind(options: anytype, kind: repl_footer.StripKind) bool {
    if (!@hasField(@TypeOf(options), "prompt_strip_items")) return false;
    for (options.prompt_strip_items) |item| {
        if (item.kind == kind) return true;
    }
    return false;
}

// ── Prompt menus ──
// Brand spec "Menus": a row is `❯ name` in mint when selected or `  name`
// otherwise, then a muted description in a column aligned across the menu.
// No tags, no " - " separators, and nothing ever runs past the last column.

const MENU_MARKER_CELLS: usize = 2;
const MENU_GAP_CELLS: usize = 2;
/// A description gets at least this many cells, or is left off.
const MENU_MIN_DESC_CELLS: usize = 12;
/// The most rows one menu paints; a longer list scrolls with the selection.
const MENU_MAX_ROWS: usize = 16;
const MENU_NAME_BYTES: usize = 160;

const MenuRow = struct {
    name: []const u8,
    description: []const u8 = "",
    muted: bool = false,
};

/// Write `text` in at most `max_cells` cells; a cut is marked with an
/// ellipsis inside the budget. Returns the cells written.
fn writeCellsClipped(writer: anytype, text: []const u8, max_cells: usize) !usize {
    if (max_cells == 0 or text.len == 0) return 0;
    const whole = utf8RowBoundary(text, 0, max_cells);
    if (whole.end_byte >= text.len) {
        try writer.writeAll(text);
        return whole.cells;
    }
    const cut = utf8RowBoundary(text, 0, max_cells - 1);
    try writer.writeAll(text[0..cut.end_byte]);
    try writer.writeAll(figures.ELLIPSIS);
    return cut.cells + 1;
}

/// The first line of a description; a menu row never wraps.
fn menuFirstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n\t") orelse trimmed.len;
    return std.mem.trimEnd(u8, trimmed[0..end], " ");
}

/// A command offered with a trailing space takes arguments ("/model ");
/// the menu shows it as "/model …".
fn menuCommandName(command: []const u8, out: []u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, command, " ");
    if (trimmed.len == command.len) return command;
    const suffix = " " ++ figures.ELLIPSIS;
    if (trimmed.len + suffix.len > out.len) return trimmed;
    @memcpy(out[0..trimmed.len], trimmed);
    @memcpy(out[trimmed.len..][0..suffix.len], suffix);
    return out[0 .. trimmed.len + suffix.len];
}

/// The column descriptions start at: two cells past the longest name, but
/// never so far right that fewer than MENU_MIN_DESC_CELLS remain. A name
/// longer than that pushes only its own description along.
fn menuDescriptionColumn(rows: []const MenuRow, cols: usize) usize {
    var longest: usize = 0;
    for (rows) |row| longest = @max(longest, footerCells(row.name));
    const natural = MENU_MARKER_CELLS + longest + MENU_GAP_CELLS;
    const cap = if (cols > MENU_MIN_DESC_CELLS) cols - MENU_MIN_DESC_CELLS else cols;
    return @max(@min(natural, cap), MENU_MARKER_CELLS + MENU_GAP_CELLS);
}

/// Paint `rows` on consecutive screen rows starting at `first_row`.
fn paintMenuRows(writer: anytype, cols: usize, first_row: usize, rows: []const MenuRow, selected: ?usize, options: anytype) !void {
    const use_color = repl_markdown.shouldStyle(options);
    const desc_col = menuDescriptionColumn(rows, cols);
    for (rows, 0..) |row, idx| {
        const is_selected = selected != null and selected.? == idx;
        try writer.print("\x1b[{d};1H\x1b[2K", .{first_row + idx});
        if (cols <= MENU_MARKER_CELLS) continue;

        const name_ansi: []const u8 = if (!use_color)
            ""
        else if (is_selected)
            repl_markdown.brandAccentAnsi(options)
        else if (row.muted)
            repl_markdown.ANSI_DIM
        else
            "";
        if (name_ansi.len > 0) try writer.writeAll(name_ansi);
        try writer.writeAll(if (is_selected) PROMPT_GLYPH ++ " " else "  ");
        var used: usize = MENU_MARKER_CELLS + try writeCellsClipped(writer, row.name, cols - MENU_MARKER_CELLS);
        if (name_ansi.len > 0) try writer.writeAll(repl_markdown.ANSI_RESET);

        const description = menuFirstLine(row.description);
        if (description.len == 0) continue;
        const start = @max(desc_col, used + MENU_GAP_CELLS);
        if (start + MENU_MIN_DESC_CELLS / 2 > cols) continue;
        while (used < start) : (used += 1) try writer.writeByte(' ');
        if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
        _ = try writeCellsClipped(writer, description, cols - start);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
    }
}

const ShortcutEntry = struct {
    key: []const u8,
    action: []const u8,
};

const SHORTCUT_COLUMN_GAP: usize = 4;

/// Cells one shortcuts column needs: its widest key, two cells, its widest
/// action.
fn shortcutColumnCells(entries: []const ShortcutEntry, key_cells: *usize) usize {
    var key_w: usize = 0;
    var action_w: usize = 0;
    for (entries) |entry| {
        key_w = @max(key_w, footerCells(entry.key));
        action_w = @max(action_w, footerCells(entry.action));
    }
    key_cells.* = key_w;
    return key_w + 2 + action_w;
}

/// The "?" panel: a bold "Shortcuts" title, then the keys in two or three
/// columns of `key  action` pairs with the actions muted, sitting directly
/// above the composer. On a narrow terminal it drops to fewer columns rather
/// than wrap.
fn renderShortcutsPanelOverlay(writer: anytype, cols: usize, input_top_row: usize, options: anytype) !usize {
    if (cols == 0 or input_top_row <= 1) return 0;
    if (!@hasField(@TypeOf(options), "shortcuts_panel_visible")) return 0;
    if (!@hasField(@TypeOf(options), "shortcuts_panel_enabled")) return 0;
    if (!options.shortcuts_panel_enabled or !options.shortcuts_panel_visible) return 0;

    const available_rows = input_top_row - 1;
    if (available_rows < 2) return 0;

    const leader: []const u8 = if (@hasField(@TypeOf(options), "ui_leader_key")) options.ui_leader_key else "ctrl+x";
    var palette_key_buf: [48]u8 = undefined;
    const palette_key = std.fmt.bufPrint(&palette_key_buf, "{s} h", .{leader}) catch "ctrl+x h";
    const entries = [_]ShortcutEntry{
        .{ .key = "!", .action = "shell mode" },
        .{ .key = "/", .action = "commands" },
        .{ .key = "@", .action = "file paths" },
        .{ .key = "#", .action = "save a memory" },
        .{ .key = "shift+enter", .action = "new line" },
        .{ .key = "shift+tab", .action = "cycle modes" },
        .{ .key = "esc esc", .action = "clear input" },
        .{ .key = "ctrl+r", .action = "search history" },
        .{ .key = "ctrl+o", .action = "tool output" },
        .{ .key = "ctrl+t", .action = "task list" },
        .{ .key = "ctrl+s", .action = "stash prompt" },
        .{ .key = "ctrl+g", .action = "edit in $EDITOR" },
        .{ .key = "ctrl+v", .action = "paste image" },
        .{ .key = "alt+p", .action = "switch model" },
        .{ .key = palette_key, .action = "command palette" },
    };

    // The widest layout that fits: three columns, then two, then one.
    var column_count: usize = 3;
    var per_column: usize = 0;
    while (column_count > 0) : (column_count -= 1) {
        per_column = (entries.len + column_count - 1) / column_count;
        var total: usize = MENU_MARKER_CELLS + SHORTCUT_COLUMN_GAP * (column_count - 1);
        var c: usize = 0;
        while (c < column_count) : (c += 1) {
            const lo = @min(c * per_column, entries.len);
            const hi = @min(lo + per_column, entries.len);
            var key_w: usize = 0;
            total += shortcutColumnCells(entries[lo..hi], &key_w);
        }
        if (total <= cols or column_count == 1) break;
    }
    if (column_count == 0) column_count = 1;

    const list_rows = @min(per_column, available_rows - 1);
    const used_rows = list_rows + 1;
    const top_row = input_top_row - used_rows;
    const use_color = repl_markdown.shouldStyle(options);

    try writer.print("\x1b[{d};1H\x1b[2K", .{top_row});
    if (use_color) try writer.writeAll(repl_markdown.ANSI_BOLD);
    try writer.writeAll("  ");
    _ = try writeCellsClipped(writer, "Shortcuts", cols -| MENU_MARKER_CELLS);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);

    var r: usize = 0;
    while (r < list_rows) : (r += 1) {
        try writer.print("\x1b[{d};1H\x1b[2K", .{top_row + 1 + r});
        if (cols <= MENU_MARKER_CELLS) continue;
        try writer.writeAll("  ");
        var used: usize = MENU_MARKER_CELLS;
        var c: usize = 0;
        while (c < column_count) : (c += 1) {
            const lo = @min(c * per_column, entries.len);
            const hi = @min(lo + per_column, entries.len);
            var key_w: usize = 0;
            const column_cells = shortcutColumnCells(entries[lo..hi], &key_w);
            const idx = lo + r;
            if (idx >= hi or used >= cols) break;
            const column_start = used;
            const entry = entries[idx];
            used += try writeCellsClipped(writer, entry.key, cols - used);
            const action_col = column_start + key_w + 2;
            if (action_col + 1 >= cols) break;
            while (used < action_col) : (used += 1) try writer.writeByte(' ');
            if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
            used += try writeCellsClipped(writer, entry.action, cols - used);
            if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
            const next_col = column_start + column_cells + SHORTCUT_COLUMN_GAP;
            if (c + 1 < column_count) {
                if (next_col >= cols) break;
                while (used < next_col) : (used += 1) try writer.writeByte(' ');
            }
        }
    }

    return used_rows;
}

fn renderPromptStripOverlay(writer: anytype, cols: usize, input_top_row: usize, options: anytype) !usize {
    if (cols == 0 or input_top_row <= 1) return 0;
    if (!@hasField(@TypeOf(options), "prompt_strip_items")) return 0;

    const items = options.prompt_strip_items;
    if (items.len == 0) return 0;

    // One row per notice, painted like a menu row: the title, then its
    // detail muted in an aligned column. The newest notices are the ones
    // kept when the screen is short.
    const available_rows = @min(input_top_row - 1, MENU_MAX_ROWS);
    const used_rows = @min(items.len, available_rows);
    if (used_rows == 0) return 0;
    const start_index = items.len - used_rows;

    const selection: ?usize = if (@hasField(@TypeOf(options), "prompt_strip_selection"))
        options.prompt_strip_selection
    else
        null;
    var menu: [MENU_MAX_ROWS]MenuRow = undefined;
    var selected_on_screen: ?usize = null;
    for (items[start_index..], 0..) |item, idx| {
        if (selection != null and selection.? == start_index + idx) selected_on_screen = idx;
        menu[idx] = .{
            .name = menuFirstLine(item.title),
            .description = item.body,
            .muted = item.tone == .dim,
        };
    }
    try paintMenuRows(writer, cols, input_top_row - used_rows, menu[0..used_rows], selected_on_screen, options);
    return used_rows;
}

fn renderFooterRowsOverlay(writer: anytype, cols: usize, input_top_row: usize, options: anytype) !bool {
    if (cols == 0 or input_top_row <= 1) return false;
    if (!@hasField(@TypeOf(options), "footer_rows")) return false;

    const rows = options.footer_rows;
    if (rows.len == 0) return false;

    const available_rows = input_top_row - 1;
    const row_count = @min(@min(rows.len, available_rows), MENU_MAX_ROWS);
    if (row_count == 0) return false;

    const selection: ?usize = if (@hasField(@TypeOf(options), "footer_row_selection"))
        options.footer_row_selection
    else
        null;
    const focus_index: usize = if (selection) |selected|
        @min(selected, rows.len - 1)
    else
        rows.len - 1;

    var first_index: usize = if (rows.len > row_count) rows.len - row_count else 0;
    if (focus_index + 1 > row_count) {
        first_index = focus_index + 1 - row_count;
    }
    if (first_index + row_count > rows.len) {
        first_index = rows.len - row_count;
    }

    var name_bufs: [MENU_MAX_ROWS][MENU_NAME_BYTES]u8 = undefined;
    var menu: [MENU_MAX_ROWS]MenuRow = undefined;
    var selected_on_screen: ?usize = null;
    var idx: usize = 0;
    while (idx < row_count) : (idx += 1) {
        const row_index = first_index + idx;
        const row = rows[row_index];
        if (selection != null and row_index == selection.?) selected_on_screen = idx;
        menu[idx] = .{
            .name = if (row.source == .command) menuCommandName(row.primary, name_bufs[idx][0..]) else menuFirstLine(row.primary),
            .description = row.secondary,
            .muted = row.tone == .dim,
        };
    }
    try paintMenuRows(writer, cols, input_top_row - row_count, menu[0..row_count], selected_on_screen, options);
    return true;
}

fn shouldShowTranscript(options: anytype) bool {
    return if (@hasField(@TypeOf(options), "show_transcript")) options.show_transcript else true;
}

fn renderCollapsedTranscriptPlaceholder(writer: anytype, transcript: *const UiTranscript, cols: usize, options: anytype) !void {
    if (cols == 0) return;

    var line1_buf: [160]u8 = undefined;
    var line2_buf: [128]u8 = undefined;
    const line1 = std.fmt.bufPrint(
        &line1_buf,
        "transcript hidden · {d} lines in scrollback · Ctrl+O to expand",
        .{transcript.lines.items.len},
    ) catch "transcript hidden · Ctrl+O to expand";
    const line2 = std.fmt.bufPrint(
        &line2_buf,
        "Ctrl+T tasks · Ctrl+P files · Ctrl+Shift+F search",
        .{},
    ) catch "Ctrl+T tasks";

    const use_color = repl_markdown.shouldStyle(options);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
    try writer.writeAll(line1[0..@min(line1.len, cols)]);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
    try writer.writeByte('\n');

    if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
    try writer.writeAll(line2[0..@min(line2.len, cols)]);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
    try writer.writeByte('\n');
}

fn renderSlashSuggestionOverlay(writer: anytype, input_text: []const u8, cols: usize, input_top_row: usize, selected_index: usize, options: anytype) !void {
    if (cols == 0 or input_top_row <= 1) return;
    if (@hasField(@TypeOf(options), "suggestion_menu_dismissed") and options.suggestion_menu_dismissed) return;

    const suggestions = repl_input.collectSlashSuggestions(input_text);
    if (suggestions.total_matches == 0) return;

    const available_rows = input_top_row - 1;
    const row_count = @min(@min(@min(repl_input.MAX_SLASH_SUGGESTIONS, suggestions.total_matches), available_rows), MENU_MAX_ROWS);
    if (row_count == 0) return;

    const clamped_selected = @min(selected_index, suggestions.total_matches - 1);
    var first_match_index: usize = 0;
    if (clamped_selected + 1 > row_count) {
        first_match_index = clamped_selected + 1 - row_count;
    }
    if (first_match_index + row_count > suggestions.total_matches) {
        first_match_index = suggestions.total_matches - row_count;
    }

    var name_bufs: [MENU_MAX_ROWS][MENU_NAME_BYTES]u8 = undefined;
    var menu: [MENU_MAX_ROWS]MenuRow = undefined;
    var count: usize = 0;
    var selected_on_screen: ?usize = null;
    var idx: usize = 0;
    while (idx < row_count) : (idx += 1) {
        const match_index = first_match_index + idx;
        const command_full = repl_input.slashSuggestionAt(input_text, match_index) orelse continue;
        if (match_index == clamped_selected) selected_on_screen = count;
        menu[count] = .{
            .name = menuCommandName(command_full, name_bufs[count][0..]),
            .description = repl_help.descriptionForUsagePrefix(command_full) orelse "",
        };
        count += 1;
    }
    if (count == 0) return;
    try paintMenuRows(writer, cols, input_top_row - count, menu[0..count], selected_on_screen, options);
}

/// The "@" menu: each row is the path itself (a directory keeps its
/// trailing "/"), with a muted detail only when the entry has one.
fn renderReferenceSuggestionOverlay(writer: anytype, cols: usize, input_top_row: usize, options: anytype) !bool {
    if (cols == 0 or input_top_row <= 1) return false;
    if (!@hasField(@TypeOf(options), "reference_suggestions")) return false;

    const suggestions = options.reference_suggestions;
    if (suggestions.len == 0) return false;

    const available_rows = input_top_row - 1;
    const row_count = @min(@min(suggestions.len, available_rows), MENU_MAX_ROWS);
    if (row_count == 0) return false;

    const selection: usize = if (@hasField(@TypeOf(options), "reference_suggestion_selection"))
        @min(@as(usize, options.reference_suggestion_selection), suggestions.len - 1)
    else
        0;

    var first_match_index: usize = 0;
    if (selection + 1 > row_count) {
        first_match_index = selection + 1 - row_count;
    }
    if (first_match_index + row_count > suggestions.len) {
        first_match_index = suggestions.len - row_count;
    }

    var menu: [MENU_MAX_ROWS]MenuRow = undefined;
    var idx: usize = 0;
    while (idx < row_count) : (idx += 1) {
        const suggestion = suggestions[first_match_index + idx];
        menu[idx] = .{
            .name = menuFirstLine(suggestion.primary),
            .description = if (@hasField(@TypeOf(suggestion), "secondary")) suggestion.secondary else "",
        };
    }
    try paintMenuRows(writer, cols, input_top_row - row_count, menu[0..row_count], selection - first_match_index, options);
    return true;
}

const CursorPos = struct {
    row: usize,
    col: usize,
};

fn computeMultilineCursorPosition(prompt_label: []const u8, input_text: []const u8, cursor_byte: usize, cols: usize, num_rows: usize, legacy_chrome: bool) CursorPos {
    if (cols <= 4) return .{ .row = 0, .col = 1 };
    const content_max = cols - 4;
    var content_buf: [16 * 1024]u8 = undefined;
    const content = repl_input.formatInputPreview(prompt_label, input_text, &content_buf);

    // Cursor maps from byte position in input_text to byte position in content (after prompt label + space)
    const prefix_len = prompt_label.len + 1;
    const cursor_in_content = @min(cursor_byte + prefix_len, content.len);

    // Walk through content counting visual rows up to cursor position
    var row: usize = 0;
    var col: usize = 0;
    var row_start: usize = 0;
    var i: usize = 0;
    while (i < cursor_in_content) : (i += 1) {
        if (content[i] == '\n') {
            row += 1;
            col = 0;
            row_start = i + 1;
        } else {
            col += 1;
            if (col >= content_max) {
                row += 1;
                col = 0;
                row_start = i + 1;
            }
        }
    }

    // Compute total rows in content for tail-view offset
    var total_rows: usize = 1;
    var tcol: usize = 0;
    for (content) |ch| {
        if (ch == '\n') {
            total_rows += 1;
            tcol = 0;
        } else {
            tcol += 1;
            if (tcol >= content_max) {
                total_rows += 1;
                tcol = 0;
            }
        }
    }
    const skip = if (total_rows > num_rows) total_rows - num_rows else 0;
    const visible_row = if (row >= skip) row - skip else 0;
    // r4-prompt-01: the legacy composer reserves 2 leading columns for
    // "│ " before the content starts (1-indexed column 3); the reference
    // layout has no left border, just the unconditional pad space
    // renderMultiLineInput still writes before the content, so the
    // content starts at column 1. The brand composer indents every row
    // after the first by COMPOSER_HANGING_INDENT.
    const hang: usize = if (composerRowStartsOnWrapSpace(content, row_start)) COMPOSER_HANGING_INDENT.len - 1 else COMPOSER_HANGING_INDENT.len;
    const col_offset: usize = if (legacy_chrome) 3 else if (row > 0) 1 + hang else 1;
    return .{ .row = visible_row, .col = col_offset + col };
}

/// Whether the composer row starting at `start` was wrapped (not started by
/// a newline) right before a space. The renderer and the cursor both give
/// such a row one cell less of indent, so its text lines up with the rest.
fn composerRowStartsOnWrapSpace(content: []const u8, start: usize) bool {
    return start > 0 and start < content.len and content[start] == ' ' and content[start - 1] != '\n';
}

test "a composer row wrapped at a space lines up with the others" {
    // cols 14 -> 10 content bytes per row: "> aaaa bbb" then " cc".
    const pos_space = computeMultilineCursorPosition(">", "aaaa bbb cc", "aaaa bbb".len, 14, 3, false);
    try testing.expectEqual(@as(usize, 1), pos_space.row);
    // The space sits in the indent's second cell (column 2), the "cc" after
    // it at column 3, as on every other continuation row.
    try testing.expectEqual(@as(usize, 2), pos_space.col);
    const pos_c = computeMultilineCursorPosition(">", "aaaa bbb cc", "aaaa bbb ".len, 14, 3, false);
    try testing.expectEqual(@as(usize, 3), pos_c.col);
    // A row started by a newline keeps the full indent.
    const pos_nl = computeMultilineCursorPosition(">", "a\n b", 3, 80, 3, false);
    try testing.expectEqual(@as(usize, 4), pos_nl.col);
}

fn renderTopContextBar(writer: anytype, options: anytype, mode: anytype, cols: usize) !void {
    if (cols == 0) return;

    const ident_result = if (options.status_identity_provider) |provider|
        provider.get(provider.ctx)
    else
        null;
    const identity_provider = if (ident_result) |r| r.provider else options.status_provider;
    const identity_model = if (ident_result) |r| r.model else options.status_model;
    const use_color = repl_markdown.shouldStyle(options);
    const density_clean = @hasField(@TypeOf(options), "ui_density") and options.ui_density == .clean;

    var line_buf: [1400]u8 = undefined;
    var pos: usize = 0;

    appendBestStatusSegment(&line_buf, &pos, cols, &[_][]const u8{ "zcode", "zc" }, true);

    var mode_buf: [40]u8 = undefined;
    const mode_text = std.fmt.bufPrint(&mode_buf, "{s} {s}", .{ shortModeLabel(mode), if (density_clean) "clean" else "full" }) catch shortModeLabel(mode);
    const mode_candidates = [_][]const u8{ mode_text, shortModeLabel(mode) };
    appendBestStatusSegment(&line_buf, &pos, cols, &mode_candidates, true);

    if (options.status_workspace.len > 0) {
        const workspace_leaf = std.fs.path.basename(options.status_workspace);
        var workspace_buf: [128]u8 = undefined;
        const workspace = if (options.status_branch.len > 0)
            std.fmt.bufPrint(&workspace_buf, "repo {s}@{s}", .{ workspace_leaf, options.status_branch }) catch workspace_leaf
        else
            std.fmt.bufPrint(&workspace_buf, "repo {s}", .{workspace_leaf}) catch workspace_leaf;
        const workspace_candidates = [_][]const u8{ workspace, workspace_leaf };
        appendBestStatusSegment(&line_buf, &pos, cols, &workspace_candidates, false);
    }

    if (identity_model.len > 0) {
        var model_buf: [144]u8 = undefined;
        const model_full = std.fmt.bufPrint(&model_buf, "model {s}/{s}", .{ identity_provider, identity_model }) catch identity_model;
        var model_short_buf: [64]u8 = undefined;
        const model_short = clipMiddleInto(model_short_buf[0..], model_full, if (density_clean) 28 else 40);
        const model_candidates = [_][]const u8{ model_full, model_short, identity_model };
        appendBestStatusSegment(&line_buf, &pos, cols, &model_candidates, true);
    }

    const dynamic = if (@hasField(@TypeOf(options), "status_dynamic_provider")) options.status_dynamic_provider else null;
    const agent_name: []const u8 = blk: {
        if (dynamic) |provider| break :blk provider.get(provider.ctx).agent_name;
        if (@hasField(@TypeOf(options), "status_agent_name")) break :blk options.status_agent_name;
        break :blk "";
    };
    if (agent_name.len > 0) {
        var agent_buf: [64]u8 = undefined;
        const agent_text = std.fmt.bufPrint(&agent_buf, "@{s}", .{agent_name}) catch agent_name;
        appendBestStatusSegment(&line_buf, &pos, cols, &[_][]const u8{ agent_text, agent_name }, false);
    }

    if (!density_clean and options.status_show_safety) {
        var safety_buf: [96]u8 = undefined;
        const safety = std.fmt.bufPrint(&safety_buf, "safety {s}/{s}", .{ options.status_approval_mode, options.status_sandbox }) catch options.status_sandbox;
        appendBestStatusSegment(&line_buf, &pos, cols, &[_][]const u8{ safety, options.status_sandbox }, false);
    }

    if (!density_clean and options.status_show_tokens) {
        var token_wide_buf: [320]u8 = undefined;
        var token_compact_buf: [192]u8 = undefined;
        var token_min_buf: [96]u8 = undefined;
        const token_variants = buildTokenStatusVariants(options, token_wide_buf[0..], token_compact_buf[0..], token_min_buf[0..]);
        appendBestStatusSegment(&line_buf, &pos, cols, &[_][]const u8{token_variants.minimal}, false);
    }

    if (@hasField(@TypeOf(options), "ui_leader_key") and !density_clean) {
        var leader_buf: [48]u8 = undefined;
        const leader = std.fmt.bufPrint(&leader_buf, "palette {s} h", .{options.ui_leader_key}) catch options.ui_leader_key;
        appendBestStatusSegment(&line_buf, &pos, cols, &[_][]const u8{ leader, options.ui_leader_key }, false);
    }

    const line = line_buf[0..pos];
    if (use_color) try writer.writeAll(repl_markdown.statusBgAnsi(options));
    const take = @min(line.len, cols);
    try writer.writeAll(line[0..take]);
    if (cols > take) {
        var i: usize = 0;
        while (i < cols - take) : (i += 1) try writer.writeByte(' ');
    }
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
}

pub fn renderStatusLine(writer: anytype, options: anytype, mode: anytype, offset: usize, max_off: usize, hint: []const u8, cols: usize) !void {
    // r3-chrome-04: this whole "\xe2\x97\x8f ready \xe2\x88\x99 zcode vX
    // \xe2\x88\x99 \xe2\x96\xb6 execution \xe2\x88\x99 cwd \xe2\x88\x99 model"
    // row is legacy chrome -- the reference has no second footer row, only
    // renderPromptFooter's single "? for shortcuts" + mode-chip line above.
    // See that function's matching guard for the new default.
    if (@hasField(@TypeOf(options), "legacy_footer") and !options.legacy_footer) return;

    const use_color = repl_markdown.shouldStyle(options);
    const ident_result = if (options.status_identity_provider) |provider|
        provider.get(provider.ctx)
    else
        null;
    const identity_provider = if (ident_result) |r| r.provider else options.status_provider;
    const identity_model = if (ident_result) |r| r.model else options.status_model;
    const runtime_state = deriveRuntimeState(hint);
    const mode_icon = switch (mode) {
        .execution => "\xe2\x96\xb6", // filled right triangle
        .planning => "\xe2\x97\x86", // filled diamond
        .brainstorm => "\xe2\x9c\xa7", // sparkle
        .review => "\xe2\x9a\xa0", // warning sign
    };

    var status_line_buf: [1400]u8 = undefined;
    var status_pos: usize = 0;

    const runtime_full = switch (runtime_state) {
        .running => "\xe2\x97\x8f running",
        .attention => "\xe2\x97\x8f input-needed",
        .waiting => "\xe2\x97\x8f ready",
    };
    const runtime_short = switch (runtime_state) {
        .running => "\xe2\x97\x8f run",
        .attention => "\xe2\x97\x8f input",
        .waiting => "\xe2\x97\x8f ready",
    };
    const runtime_candidates = [_][]const u8{ runtime_full, runtime_short, "\xe2\x97\x8f" };
    appendBestStatusSegment(&status_line_buf, &status_pos, cols, &runtime_candidates, true);

    var version_raw_wide_buf: [48]u8 = undefined;
    var version_raw_compact_buf: [48]u8 = undefined;
    var version_raw_min_buf: [48]u8 = undefined;
    const version_wide = compactVersionForStatus(options.app_version, cols, &version_raw_wide_buf);
    const version_compact = compactVersionForStatus(options.app_version, 84, &version_raw_compact_buf);
    const version_min = compactVersionForStatus(options.app_version, 64, &version_raw_min_buf);
    var version_full_buf: [80]u8 = undefined;
    var version_short_buf: [64]u8 = undefined;
    var version_min_buf: [56]u8 = undefined;
    const version_full = std.fmt.bufPrint(&version_full_buf, "zcode v{s}", .{version_wide}) catch "";
    const version_short = std.fmt.bufPrint(&version_short_buf, "zc v{s}", .{version_compact}) catch "";
    const version_tight = std.fmt.bufPrint(&version_min_buf, "v{s}", .{version_min}) catch "";
    const version_candidates = [_][]const u8{ version_full, version_short, version_tight };
    appendBestStatusSegment(&status_line_buf, &status_pos, cols, &version_candidates, true);

    var mode_full_buf: [40]u8 = undefined;
    var mode_short_buf: [24]u8 = undefined;
    const mode_full = std.fmt.bufPrint(&mode_full_buf, "{s} {s}", .{ mode_icon, modeLabel(mode) }) catch "";
    const mode_short = std.fmt.bufPrint(&mode_short_buf, "{s} {s}", .{ mode_icon, shortModeLabel(mode) }) catch "";
    const mode_candidates = [_][]const u8{ mode_full, mode_short, mode_icon };
    appendBestStatusSegment(&status_line_buf, &status_pos, cols, &mode_candidates, true);

    if (options.status_show_workspace and options.status_workspace.len > 0) {
        var ws_full_buf: [40]u8 = undefined;
        var ws_mid_buf: [24]u8 = undefined;
        const ws_full = formatWorkspaceForStatus(options.status_workspace, ws_full_buf[0..]);
        const ws_mid = formatWorkspaceForStatus(options.status_workspace, ws_mid_buf[0..]);
        const ws_leaf = std.fs.path.basename(options.status_workspace);

        var workspace_full_buf: [96]u8 = undefined;
        var workspace_compact_buf: [72]u8 = undefined;
        const workspace_full = if (options.status_branch.len > 0)
            std.fmt.bufPrint(&workspace_full_buf, "{s} ({s})", .{ ws_full, options.status_branch }) catch ws_full
        else
            ws_full;
        const workspace_compact = if (options.status_branch.len > 0)
            std.fmt.bufPrint(&workspace_compact_buf, "{s} ({s})", .{ ws_leaf, options.status_branch }) catch ws_leaf
        else
            ws_leaf;
        const workspace_candidates = [_][]const u8{ workspace_full, ws_mid, workspace_compact, ws_leaf };
        appendBestStatusSegment(&status_line_buf, &status_pos, cols, &workspace_candidates, false);
    }

    if (options.status_show_model and identity_model.len > 0) {
        var provider_model_buf: [128]u8 = undefined;
        const provider_model = std.fmt.bufPrint(&provider_model_buf, "{s}/{s}", .{ identity_provider, identity_model }) catch identity_model;
        var provider_model_compact_buf: [56]u8 = undefined;
        var model_compact_buf: [40]u8 = undefined;
        const provider_model_compact = clipMiddleInto(provider_model_compact_buf[0..], provider_model, 36);
        const model_compact = clipMiddleInto(model_compact_buf[0..], identity_model, 28);
        const model_candidates = [_][]const u8{ provider_model, identity_model, provider_model_compact, model_compact };
        appendBestStatusSegment(&status_line_buf, &status_pos, cols, &model_candidates, false);
    }

    if (options.status_show_safety) {
        var safety_full_buf: [120]u8 = undefined;
        var safety_compact_buf: [96]u8 = undefined;
        const safety_full = std.fmt.bufPrint(&safety_full_buf, "{s} \xe2\x80\xa2 {s}", .{ options.status_approval_mode, options.status_sandbox }) catch "";
        const safety_compact = std.fmt.bufPrint(&safety_compact_buf, "{s}/{s}", .{ options.status_approval_mode, options.status_sandbox }) catch "";
        const safety_candidates = [_][]const u8{ safety_full, safety_compact, options.status_sandbox, options.status_approval_mode };
        appendBestStatusSegment(&status_line_buf, &status_pos, cols, &safety_candidates, false);
    }

    if (options.status_show_tokens) {
        var token_wide_buf: [320]u8 = undefined;
        var token_compact_buf: [192]u8 = undefined;
        var token_min_buf: [96]u8 = undefined;
        const token_variants = buildTokenStatusVariants(options, token_wide_buf[0..], token_compact_buf[0..], token_min_buf[0..]);
        const token_candidates = [_][]const u8{ token_variants.wide, token_variants.compact, token_variants.minimal };
        appendBestStatusSegment(&status_line_buf, &status_pos, cols, &token_candidates, false);
    }

    // Resolve the dynamic chips. Prefer a live provider callback
    // when set so values reflect the current turn's state; fall back
    // to the static fields on the options struct so tests and
    // one-shots that know the values at construction time still work.
    const cb_state: []const u8 = blk: {
        if (@hasField(@TypeOf(options), "status_dynamic_provider")) {
            if (options.status_dynamic_provider) |p| break :blk p.get(p.ctx).circuit_state;
        }
        if (@hasField(@TypeOf(options), "status_circuit_state")) break :blk options.status_circuit_state;
        break :blk "";
    };
    const agent_name: []const u8 = blk: {
        if (@hasField(@TypeOf(options), "status_dynamic_provider")) {
            if (options.status_dynamic_provider) |p| break :blk p.get(p.ctx).agent_name;
        }
        if (@hasField(@TypeOf(options), "status_agent_name")) break :blk options.status_agent_name;
        break :blk "";
    };

    if (cb_state.len > 0 and !std.mem.eql(u8, cb_state, "closed")) {
        var cb_full_buf: [32]u8 = undefined;
        var cb_short_buf: [20]u8 = undefined;
        const cb_full = std.fmt.bufPrint(&cb_full_buf, "cb {s}", .{cb_state}) catch cb_state;
        const cb_short = std.fmt.bufPrint(&cb_short_buf, "cb:{s}", .{cb_state}) catch cb_state;
        const cb_candidates = [_][]const u8{ cb_full, cb_short, cb_state };
        appendBestStatusSegment(&status_line_buf, &status_pos, cols, &cb_candidates, false);
    }
    if (agent_name.len > 0) {
        var agent_full_buf: [48]u8 = undefined;
        const agent_full = std.fmt.bufPrint(&agent_full_buf, "@{s}", .{agent_name}) catch agent_name;
        const agent_candidates = [_][]const u8{ agent_full, agent_name };
        appendBestStatusSegment(&status_line_buf, &status_pos, cols, &agent_candidates, false);
    }

    if (options.show_scroll_hint and offset > 0) {
        var scroll_full_buf: [32]u8 = undefined;
        var scroll_short_buf: [20]u8 = undefined;
        const scroll_full = std.fmt.bufPrint(&scroll_full_buf, "\xe2\x86\x95 {d}/{d}", .{ offset, max_off }) catch "";
        const scroll_short = std.fmt.bufPrint(&scroll_short_buf, "\xe2\x86\x95 {d}", .{offset}) catch "";
        const scroll_candidates = [_][]const u8{ scroll_full, scroll_short, "\xe2\x86\x95" };
        appendBestStatusSegment(&status_line_buf, &status_pos, cols, &scroll_candidates, false);
    }

    if (options.status_show_hint and hint.len > 0) {
        var hint_compact_buf: [96]u8 = undefined;
        var hint_min_buf: [56]u8 = undefined;
        const hint_compact = clipEndInto(hint_compact_buf[0..], hint, 72);
        const hint_min = clipEndInto(hint_min_buf[0..], hint, 40);
        const hint_candidates = [_][]const u8{ hint, hint_compact, hint_min };
        appendBestStatusSegment(&status_line_buf, &status_pos, cols, &hint_candidates, false);
    }

    const status = status_line_buf[0..status_pos];

    // Render with inverted background if color is enabled.
    if (use_color) try writer.writeAll(repl_markdown.statusBgAnsi(options));
    const take = @min(status.len, cols);
    try writer.writeAll(status[0..take]);
    if (cols > take) {
        const pad = cols - take;
        var i: usize = 0;
        while (i < pad) : (i += 1) {
            try writer.writeByte(' ');
        }
    }
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
}

fn writeTranscriptDivider(writer: anytype, label: []const u8, cols: usize, options: anytype) !void {
    const is_you = repl_markdown.containsIgnoreCase(label, "You");
    const is_assistant = repl_markdown.containsIgnoreCase(label, "Assistant");

    // r4-transcript-01/02: the reference has no divider/label row at all
    // for the user's or the assistant's turn -- UserPromptMessage.tsx
    // renders one "{pointer} {text}" line and AssistantTextMessage.tsx a
    // "{bullet} {markdown}" line, neither with a role-name heading. This
    // row still occupies its one visual row (see
    // visualRowsForTranscriptLineWithState), which becomes the
    // reference's `marginTop 1` blank line ahead of the turn.
    if (!isLegacyTranscript(options) and (is_you or is_assistant)) return;
    // Any other section in the brand transcript is a bold title row, not a
    // box header.
    if (!isLegacyTranscript(options)) {
        const fit = utf8RowBoundary(label, 0, cols);
        if (repl_markdown.shouldStyle(options)) try writer.writeAll(repl_markdown.ANSI_BOLD);
        try writer.writeAll(label[0..fit.end_byte]);
        if (repl_markdown.shouldStyle(options)) try writer.writeAll(repl_markdown.ANSI_RESET);
        return;
    }

    const use_color = repl_markdown.shouldStyle(options);
    const tone = dividerToneFromLabel(label);

    // Role-specific icons: keep the transcript scannable without
    // repeating the role name in noisy chrome.
    const role_icon = if (is_you)
        "\xe2\x9d\xaf " // ❯
    else if (is_assistant)
        figures.BLACK_DIAMOND ++ " "
    else
        "";

    var label_buf: [80]u8 = undefined;
    const display_label = clipEndInto(label_buf[0..], if (label.len > 0) label else "Section", if (cols > 10) cols - 6 else 4);

    if (isCleanDensity(options)) {
        if (use_color) try writer.writeAll(if (tone == .neutral) repl_markdown.ANSI_DIM else dividerToneAnsi(options, tone));
        if (role_icon.len > 0) {
            try writer.writeAll(role_icon);
        } else {
            try writer.writeAll("\xe2\x80\xa2 ");
        }
        if (use_color) try writer.writeAll(repl_markdown.ANSI_BOLD);
        try writer.writeAll(display_label);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
        return;
    }

    const icon_width: usize = if (role_icon.len > 0) 2 else 0; // visible icon + space
    const used_cols: usize = 5 + icon_width + display_label.len;
    const fill_cols: usize = if (cols > used_cols) cols - used_cols else 0;

    if (use_color) try writer.writeAll(if (tone == .neutral) repl_markdown.ANSI_DIM else dividerToneAnsi(options, tone));
    try writer.writeAll(repl_markdown.BOX_TL);
    try writer.writeAll(repl_markdown.BOX_H);
    try writer.writeByte(' ');
    if (use_color) {
        try writer.writeAll(repl_markdown.ANSI_RESET);
        if (tone != .neutral) try writer.writeAll(dividerToneAnsi(options, tone));
    }
    if (role_icon.len > 0) try writer.writeAll(role_icon);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_BOLD);
    try writer.writeAll(display_label);
    if (use_color) {
        try writer.writeAll(repl_markdown.ANSI_RESET);
        try writer.writeAll(if (tone == .neutral) repl_markdown.ANSI_DIM else dividerToneAnsi(options, tone));
    }
    try writer.writeByte(' ');
    var i: usize = 0;
    while (i < fill_cols) : (i += 1) {
        try writer.writeAll(repl_markdown.BOX_H);
    }
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
}

const STATUS_SEGMENT_SEPARATOR = "  " ++ figures.BULLET_OPERATOR ++ "  ";

const TokenStatusVariants = struct {
    wide: []const u8 = "",
    compact: []const u8 = "",
    minimal: []const u8 = "",
};

fn shortModeLabel(mode: anytype) []const u8 {
    return switch (mode) {
        .execution => "exec",
        .planning => "plan",
        .brainstorm => "ideas",
        .review => "review",
    };
}

/// The composer mode's word on the top border. Every mode is the brand's
/// mint: the word names the mode, and the brand's signal colours carry
/// meaning only (sand would say a decision is pending, orchid that it is
/// code), so none of them stands in for a mode.
fn modeColorAnsi(mode: anytype, options: anytype) []const u8 {
    _ = mode;
    return repl_markdown.brandAccentAnsi(options);
}

fn tryAppendStatusSegment(buf: []u8, pos: *usize, cols: usize, text: []const u8) bool {
    if (text.len == 0) return false;
    const limit = @min(cols, buf.len);
    const sep = if (pos.* > 0) STATUS_SEGMENT_SEPARATOR else "";
    if (pos.* + sep.len + text.len > limit) return false;
    if (sep.len > 0) appendLiteral(buf, pos, sep);
    appendLiteral(buf, pos, text);
    return true;
}

fn forceAppendStatusSegment(buf: []u8, pos: *usize, cols: usize, text: []const u8) void {
    if (text.len == 0) return;
    const limit = @min(cols, buf.len);
    if (limit <= pos.*) return;
    if (pos.* > 0) {
        if (pos.* + STATUS_SEGMENT_SEPARATOR.len > limit) return;
        appendLiteral(buf, pos, STATUS_SEGMENT_SEPARATOR);
    }
    if (limit <= pos.*) return;
    const take = @min(text.len, limit - pos.*);
    appendLiteral(buf, pos, text[0..take]);
}

fn appendBestStatusSegment(buf: []u8, pos: *usize, cols: usize, candidates: []const []const u8, required: bool) void {
    for (candidates) |candidate| {
        if (tryAppendStatusSegment(buf, pos, cols, candidate)) return;
    }
    if (required and candidates.len > 0) {
        forceAppendStatusSegment(buf, pos, cols, candidates[candidates.len - 1]);
    }
}

fn clipMiddleInto(out: []u8, text: []const u8, max_len: usize) []const u8 {
    if (out.len == 0 or max_len == 0) return "";
    const safe_max = @min(max_len, out.len);
    if (text.len <= safe_max or safe_max < 4) {
        const take = @min(text.len, safe_max);
        @memcpy(out[0..take], text[0..take]);
        return out[0..take];
    }

    const keep = safe_max - 3;
    const left = keep / 2;
    const right = keep - left;
    @memcpy(out[0..left], text[0..left]);
    @memcpy(out[left .. left + 3], "...");
    @memcpy(out[left + 3 .. left + 3 + right], text[text.len - right ..]);
    return out[0 .. left + 3 + right];
}

/// `text` cut to `max_cells` cells, ending in the brand ellipsis `…` when
/// anything was cut (the cwd row's `…`, not three dots).
fn clipEndEllipsisInto(out: []u8, text: []const u8, max_cells: usize) []const u8 {
    if (out.len == 0 or max_cells == 0) return "";
    const whole = utf8RowBoundary(text, 0, std.math.maxInt(usize));
    if (whole.cells <= max_cells and text.len <= out.len) {
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    const ellipsis = figures.ELLIPSIS;
    var keep = utf8RowBoundary(text, 0, max_cells - 1).end_byte;
    if (keep + ellipsis.len > out.len) keep = out.len -| ellipsis.len;
    while (keep > 0 and (text[keep] & 0xC0) == 0x80) keep -= 1;
    const trimmed = std.mem.trimEnd(u8, text[0..keep], " ");
    @memcpy(out[0..trimmed.len], trimmed);
    @memcpy(out[trimmed.len .. trimmed.len + ellipsis.len], ellipsis);
    return out[0 .. trimmed.len + ellipsis.len];
}

test "the banner cuts a long model line with the brand ellipsis" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("claude-sonnet \xc2\xb7 an" ++ figures.ELLIPSIS, clipEndEllipsisInto(&buf, "claude-sonnet \xc2\xb7 anthropic", 19));
    try testing.expectEqualStrings("short", clipEndEllipsisInto(&buf, "short", 19));
    // No space is left in front of the ellipsis.
    try testing.expectEqualStrings("a b" ++ figures.ELLIPSIS, clipEndEllipsisInto(&buf, "a b cd", 5));
}

fn clipEndInto(out: []u8, text: []const u8, max_len: usize) []const u8 {
    if (out.len == 0 or max_len == 0) return "";
    const safe_max = @min(max_len, out.len);
    if (text.len <= safe_max or safe_max < 4) {
        const take = @min(text.len, safe_max);
        @memcpy(out[0..take], text[0..take]);
        return out[0..take];
    }

    const keep = safe_max - 3;
    @memcpy(out[0..keep], text[0..keep]);
    @memcpy(out[keep .. keep + 3], "...");
    return out[0..safe_max];
}

/// r3-chrome-01: the three text lines shown beside `figures.CONDENSED_LOGO_ROWS`
/// in the 2.1.261-style condensed startup banner -- "<product> v<version>",
/// "<model> \xc2\xb7 <provider>", and the cwd. Ported from edualc's
/// CondensedLogo.tsx + logoV2Utils.formatModelAndBilling: `cols` bounds the
/// available text width the same way the reference derives `textWidth` as
/// `max(columns - 15, 20)` (15 cells reserved for the glyph column + gap),
/// and the model/provider pairing degrades to a single truncated string
/// instead of the reference's two-line split when it doesn't fit (zcode's
/// banner is a fixed three-row layout; see the r3a-repl-chrome package notes
/// for the rationale). Reuses the existing `format.truncatePathMiddle` for
/// the cwd line so long paths keep their leading and trailing segments
/// rather than losing the project directory name to a plain end-clip.
///
/// Caller owns the three returned slices (free each with `allocator.free`).
pub fn buildCondensedHeaderLines(
    allocator: std.mem.Allocator,
    app_version: []const u8,
    model: []const u8,
    provider: []const u8,
    cwd: []const u8,
    cols: usize,
) ![3][]u8 {
    const text_width: usize = if (cols > 15) cols - 15 else 20;

    var version_raw_buf: [96]u8 = undefined;
    const version_raw = std.fmt.bufPrint(&version_raw_buf, "zcode v{s}", .{app_version}) catch "zcode";
    var version_clip_buf: [96]u8 = undefined;
    const line0 = try allocator.dupe(u8, clipEndEllipsisInto(&version_clip_buf, version_raw, @max(text_width, 6)));

    var combined_buf: [192]u8 = undefined;
    const combined = std.fmt.bufPrint(&combined_buf, "{s} \xc2\xb7 {s}", .{ model, provider }) catch model;
    var combined_clip_buf: [192]u8 = undefined;
    const line1 = try allocator.dupe(u8, clipEndEllipsisInto(&combined_clip_buf, combined, @max(text_width, 10)));

    var cwd_buf: [768]u8 = undefined;
    const line2 = try allocator.dupe(u8, format_mod.truncatePathMiddle(&cwd_buf, cwd, @max(text_width, 10)));

    return .{ line0, line1, line2 };
}

fn buildTokenStatusVariants(options: anytype, wide_out: []u8, compact_out: []u8, minimal_out: []u8) TokenStatusVariants {
    const provider = options.status_metrics_provider orelse return .{};
    const metrics = provider.get(provider.ctx);

    var prompt_buf: [16]u8 = undefined;
    var in_buf: [16]u8 = undefined;
    var out_buf: [16]u8 = undefined;
    var total_in_buf: [16]u8 = undefined;
    var total_out_buf: [16]u8 = undefined;
    var cost_buf: [16]u8 = undefined;
    var ctx_pct_buf: [12]u8 = undefined;

    const ctx_base = contextWindowBase(metrics, options);
    const used_tokens = contextUsedTokens(metrics);
    const ctx_pct = if (ctx_base > 0 and used_tokens > 0)
        @min(@as(usize, 999), (used_tokens * 100) / ctx_base)
    else
        0;
    const ctx_segment = if (ctx_pct > 0)
        std.fmt.bufPrint(&ctx_pct_buf, "ctx {d}%", .{ctx_pct}) catch ""
    else
        "";
    const cost_str = if (metrics.estimated_session_cost_cents > 0)
        formatCostCompact(&cost_buf, metrics.estimated_session_cost_cents)
    else
        "";

    const last_in = formatCountCompact(&in_buf, metrics.last_input_tokens);
    const last_out = formatCountCompact(&out_buf, metrics.last_output_tokens);
    const total_in = formatCountCompact(&total_in_buf, metrics.total_input_tokens);
    const total_out = formatCountCompact(&total_out_buf, metrics.total_output_tokens);
    const prompt = formatCountCompact(&prompt_buf, metrics.last_prompt_tokens);

    const wide = if (cost_str.len > 0)
        if (ctx_segment.len > 0)
            std.fmt.bufPrint(wide_out, "{s}  \xe2\x96\xb2 {s}/{s}  \xe2\x88\x91 {s}/{s}  p~{s}  {s}", .{
                ctx_segment,
                last_in,
                last_out,
                total_in,
                total_out,
                prompt,
                cost_str,
            }) catch ""
        else
            std.fmt.bufPrint(wide_out, "\xe2\x96\xb2 {s}/{s}  \xe2\x88\x91 {s}/{s}  p~{s}  {s}", .{
                last_in,
                last_out,
                total_in,
                total_out,
                prompt,
                cost_str,
            }) catch ""
    else if (ctx_segment.len > 0)
        std.fmt.bufPrint(wide_out, "{s}  \xe2\x96\xb2 {s}/{s}  \xe2\x88\x91 {s}/{s}  p~{s}", .{
            ctx_segment,
            last_in,
            last_out,
            total_in,
            total_out,
            prompt,
        }) catch ""
    else
        std.fmt.bufPrint(wide_out, "\xe2\x96\xb2 {s}/{s}  \xe2\x88\x91 {s}/{s}  p~{s}", .{
            last_in,
            last_out,
            total_in,
            total_out,
            prompt,
        }) catch "";

    const compact = if (cost_str.len > 0)
        if (ctx_segment.len > 0)
            std.fmt.bufPrint(compact_out, "{s}  \xe2\x96\xb2 {s}/{s}  \xe2\x88\x91 {s}/{s}  {s}", .{
                ctx_segment,
                last_in,
                last_out,
                total_in,
                total_out,
                cost_str,
            }) catch ""
        else
            std.fmt.bufPrint(compact_out, "\xe2\x96\xb2 {s}/{s}  \xe2\x88\x91 {s}/{s}  {s}", .{
                last_in,
                last_out,
                total_in,
                total_out,
                cost_str,
            }) catch ""
    else if (ctx_segment.len > 0)
        std.fmt.bufPrint(compact_out, "{s}  \xe2\x88\x91 {s}/{s}", .{
            ctx_segment,
            total_in,
            total_out,
        }) catch ""
    else
        std.fmt.bufPrint(compact_out, "\xe2\x88\x91 {s}/{s}", .{
            total_in,
            total_out,
        }) catch "";

    const minimal = if (cost_str.len > 0)
        std.fmt.bufPrint(minimal_out, "\xe2\x88\x91 {s}/{s} {s}", .{ total_in, total_out, cost_str }) catch ""
    else if (ctx_segment.len > 0)
        std.fmt.bufPrint(minimal_out, "\xe2\x88\x91 {s}/{s} {s}", .{ total_in, total_out, ctx_segment }) catch ""
    else
        std.fmt.bufPrint(minimal_out, "\xe2\x88\x91 {s}/{s}", .{ total_in, total_out }) catch "";

    return .{
        .wide = wide,
        .compact = compact,
        .minimal = minimal,
    };
}

pub fn compactVersionForStatus(version: []const u8, cols: usize, out_raw: []u8) []const u8 {
    var v = version;
    if (cols < 100 and std.mem.endsWith(u8, v, ".dirty")) {
        v = v[0 .. v.len - ".dirty".len];
    }
    if (cols < 84) {
        if (std.mem.indexOfScalar(u8, v, '+')) |plus_idx| {
            const hash_len = v.len - (plus_idx + 1);
            if (hash_len > 8) {
                const keep = plus_idx + 1 + 8;
                v = v[0..keep];
            }
        }
    }
    const take = @min(v.len, out_raw.len);
    if (take > 0) {
        @memcpy(out_raw[0..take], v[0..take]);
    }
    return out_raw[0..take];
}

pub const RuntimeState = enum {
    running,
    waiting,
    attention,
};

pub fn deriveRuntimeState(hint: []const u8) RuntimeState {
    if (hint.len == 0) return .waiting;
    if (std.mem.indexOf(u8, hint, "running:") != null) return .running;
    if (std.mem.indexOf(u8, hint, "input") != null) return .attention;
    if (std.mem.indexOf(u8, hint, "awaiting") != null) return .attention;
    return .waiting;
}

pub fn formatWorkspaceForStatus(path: []const u8, out: []u8) []const u8 {
    if (path.len == 0 or out.len == 0) return "";
    const max_cols = out.len;
    if (path.len <= max_cols) {
        const take = @min(path.len, out.len);
        @memcpy(out[0..take], path[0..take]);
        return out[0..take];
    }

    const lead = "...";
    if (out.len <= lead.len) {
        const take = @min(path.len, out.len);
        @memcpy(out[0..take], path[path.len - take ..]);
        return out[0..take];
    }

    const tail_len = out.len - lead.len;
    @memcpy(out[0..lead.len], lead);
    @memcpy(out[lead.len .. lead.len + tail_len], path[path.len - tail_len ..]);
    return out[0 .. lead.len + tail_len];
}

pub fn formatCountCompact(out: []u8, value: usize) []const u8 {
    if (value < 1_000) {
        return std.fmt.bufPrint(out, "{d}", .{value}) catch "0";
    }
    if (value < 1_000_000) {
        const whole = value / 1_000;
        const tenth = (value % 1_000) / 100;
        return std.fmt.bufPrint(out, "{d}.{d}k", .{ whole, tenth }) catch "0";
    }
    const whole_m = value / 1_000_000;
    const tenth_m = (value % 1_000_000) / 100_000;
    return std.fmt.bufPrint(out, "{d}.{d}m", .{ whole_m, tenth_m }) catch "0";
}

pub fn formatCostCompact(out: []u8, cents: usize) []const u8 {
    if (cents == 0) return "";
    if (cents < 100) {
        return std.fmt.bufPrint(out, "${d}.{d:0>2}", .{ cents / 100, cents % 100 }) catch "$0";
    }
    const dollars = cents / 100;
    const remainder = cents % 100;
    return std.fmt.bufPrint(out, "${d}.{d:0>2}", .{ dollars, remainder }) catch "$0";
}

pub fn renderHorizontalBorder(writer: anytype, cols: usize) !void {
    if (cols < 2) {
        try writer.writeAll(repl_markdown.BOX_H);
        return;
    }

    try writer.writeAll(repl_markdown.ANSI_DIM);
    try writer.writeAll(repl_markdown.BOX_H);
    var i: usize = 1;
    while (i + 1 < cols) : (i += 1) {
        try writer.writeAll(repl_markdown.BOX_H);
    }
    try writer.writeAll(repl_markdown.BOX_H);
    try writer.writeAll(repl_markdown.ANSI_RESET);
}

// r3-chrome-03: the reference's PromptInput border (edualc
// PromptInput.tsx:2291, `borderStyle="round" borderLeft={false}
// borderRight={false} borderBottom`) carries no title, no keyboard hints,
// and no left/right border glyphs -- it is a plain top rule, the "> "
// prompt content with no vertical bars around it, and a plain bottom rule.
// The mode/permission indicator and hint text live in the footer row below
// instead (renderPromptFooter). `legacy_footer` (default false on the real
// Options struct; absent -- and therefore also legacy -- on the many
// anonymous option literals throughout this file's older tests) opts back
// into zcode's previous embedded-label, left/right-bordered composer for
// anyone who preferred that density. Shared by renderComposerBorder (the
// top/bottom rule) and renderMultiLineInput (the content rows) so both
// halves of the composer box switch together.
fn composerUsesLegacyChrome(options: anytype) bool {
    return !@hasField(@TypeOf(options), "legacy_footer") or options.legacy_footer;
}

fn renderComposerBorder(writer: anytype, cols: usize, top: bool, mode: anytype, options: anytype) !void {
    if (cols == 0) return;
    if (cols < 4) return renderHorizontalBorder(writer, cols);

    const use_color = repl_markdown.shouldStyle(options);
    const use_legacy_labels = composerUsesLegacyChrome(options);

    // r4-prompt-01: the reference's PromptInput draws `borderStyle="round"
    // borderLeft={false} borderRight={false}` -- a full-width "─" rule
    // with no corner glyphs, since there is no left/right edge left to
    // connect them to. zcode's default (non-legacy) composer used to keep
    // the rounded BOX_TL/BOX_TR corners at both ends even after dropping
    // the embedded title/hint text, which still read as "a box" instead
    // of "two plain rules". Render a bare BOX_H run instead.
    if (!use_legacy_labels) {
        if (use_color) try writer.writeAll(if (top) repl_markdown.brandAccentAnsi(options) else repl_markdown.brandAccentDimAnsi(options));
        var plain_i: usize = 0;
        while (plain_i < cols) : (plain_i += 1) try writer.writeAll(repl_markdown.BOX_H);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
        return;
    }

    const left = if (top) repl_markdown.BOX_TL else repl_markdown.BOX_BL;
    const right = if (top) repl_markdown.BOX_TR else repl_markdown.BOX_BR;

    var label_buf: [160]u8 = undefined;
    const mode_word = shortModeLabel(mode);
    // use_legacy_labels is always true past this point (see the early
    // return above), so the label is always the legacy title/hint text.
    const label = if (top)
        std.fmt.bufPrint(&label_buf, " ask zcode  {s} ", .{mode_word}) catch " ask zcode "
    else if (@hasField(@TypeOf(options), "ui_leader_key"))
        std.fmt.bufPrint(&label_buf, " Enter submit  Shift+Enter newline  ? shortcuts  {s} h palette ", .{options.ui_leader_key}) catch " Enter submit "
    else
        " Enter submit  Shift+Enter newline  ? shortcuts ";

    const show_label = label.len > 0 and cols > label.len + 4;
    const label_cols = if (show_label) label.len else 0;
    const fill_cols = cols - 2 - label_cols;
    const label_pad: usize = @min(@as(usize, 2), fill_cols);
    const left_fill = if (!show_label) fill_cols else if (top) label_pad else fill_cols - label_pad;
    const right_fill = fill_cols - left_fill;

    // Width math above used the plain label, so emitting ANSI here
    // doesn't shift the border fill.
    const mode_at: ?usize = if (top and use_color) std.mem.indexOf(u8, label, mode_word) else null;

    if (use_color) try writer.writeAll(if (top) repl_markdown.promptAnsi(options) else repl_markdown.ANSI_DIM);
    try writer.writeAll(left);
    var i: usize = 0;
    while (i < left_fill) : (i += 1) try writer.writeAll(repl_markdown.BOX_H);
    if (show_label) {
        if (use_color) {
            try writer.writeAll(repl_markdown.ANSI_RESET);
            try writer.writeAll(if (top) repl_markdown.promptAnsi(options) else repl_markdown.ANSI_DIM);
        }
        if (mode_at) |at| {
            try writer.writeAll(label[0..at]);
            try writer.writeAll(repl_markdown.ANSI_BOLD);
            try writer.writeAll(modeColorAnsi(mode, options));
            try writer.writeAll(mode_word);
            try writer.writeAll(repl_markdown.ANSI_RESET);
            try writer.writeAll(repl_markdown.promptAnsi(options));
            try writer.writeAll(label[at + mode_word.len ..]);
        } else {
            try writer.writeAll(label);
        }
        if (use_color) try writer.writeAll(if (top) repl_markdown.promptAnsi(options) else repl_markdown.ANSI_DIM);
    }
    i = 0;
    while (i < right_fill) : (i += 1) try writer.writeAll(repl_markdown.BOX_H);
    try writer.writeAll(right);
    if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
}

const InputHighlightKind = enum {
    plain,
    prompt,
    slash,
    mention,
    attachment,
};

const VisibleInputRow = struct {
    chunk: []const u8,
    start_offset: usize,
};

fn inputLineDataStart(content: []const u8, prompt_label_len: usize, idx: usize) usize {
    if (content.len == 0) return 0;
    var start = @min(idx, content.len);
    while (start > 0 and content[start - 1] != '\n') : (start -= 1) {}
    if (start == 0) return @min(prompt_label_len + 1, content.len);
    return start;
}

fn tokenStart(content: []const u8, idx: usize) usize {
    var start = @min(idx, content.len);
    while (start > 0 and content[start - 1] != '\n' and !std.ascii.isWhitespace(content[start - 1])) : (start -= 1) {}
    return start;
}

fn tokenEnd(content: []const u8, idx: usize) usize {
    var end = @min(idx, content.len);
    while (end < content.len and content[end] != '\n' and !std.ascii.isWhitespace(content[end])) : (end += 1) {}
    return end;
}

fn classifyInputHighlightByte(content: []const u8, idx: usize, prompt_label_len: usize) InputHighlightKind {
    if (idx >= content.len) return .plain;
    if (idx < prompt_label_len) return .prompt;

    const start = tokenStart(content, idx);
    const end = tokenEnd(content, start);
    if (repl_attachments.tokenAt(content, idx)) |_| {
        if (idx < end) return .attachment;
    }
    if (end > start + 1 and content[start] == '@' and idx < end) return .mention;

    // A shell or memory line is not a slash command, whatever it starts with.
    if (isModePromptLabel(content[0..@min(prompt_label_len, content.len)])) return .plain;

    const line_start = inputLineDataStart(content, prompt_label_len, idx);
    const slash_end = tokenEnd(content, line_start);
    if (slash_end > line_start and line_start < content.len and content[line_start] == '/' and idx >= line_start and idx < slash_end) {
        return .slash;
    }

    return .plain;
}

fn renderAttachmentDisplayChunk(
    writer: anytype,
    content: []const u8,
    start_offset: usize,
    chunk: []const u8,
    options: anytype,
) !void {
    if (chunk.len == 0) return;

    const use_color = repl_markdown.shouldStyle(options);
    var consumed: usize = 0;
    while (consumed < chunk.len) {
        const absolute_idx = start_offset + consumed;
        const token = repl_attachments.tokenAt(content, absolute_idx) orelse {
            try writer.writeAll(chunk[consumed .. consumed + 1]);
            consumed += 1;
            continue;
        };

        var display_buf: [256]u8 = undefined;
        const ordinal = repl_attachments.ordinalForToken(content, token.start, token.kind);
        const attachment_store = if (@hasField(@TypeOf(options), "attachment_store")) options.attachment_store else null;
        const display = repl_attachments.formatDisplayToken(content[token.start..token.end], token, attachment_store, ordinal, display_buf[0..]);
        const local_start = absolute_idx - token.start;
        const available = @min(chunk.len - consumed, token.end - absolute_idx);
        const local_end = @min(local_start + available, display.len);

        // The chip sits on the raised background, plain text: leaf is for
        // paths and added lines, not for a paste.
        if (use_color) try writer.writeAll(repl_markdown.inlineCodeAnsi(options));
        try writer.writeAll(display[local_start..local_end]);
        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
        consumed += local_end - local_start;
    }
}

fn renderStyledInputChunk(
    writer: anytype,
    content: []const u8,
    start_offset: usize,
    chunk: []const u8,
    prompt_label_len: usize,
    options: anytype,
) !void {
    if (chunk.len == 0) return;
    const use_color = repl_markdown.shouldStyle(options);

    var i: usize = 0;
    while (i < chunk.len) {
        const kind = classifyInputHighlightByte(content, start_offset + i, prompt_label_len);
        var end = i + 1;
        while (end < chunk.len and classifyInputHighlightByte(content, start_offset + end, prompt_label_len) == kind) : (end += 1) {}

        if (use_color) switch (kind) {
            // `!` and `#` stand where the prompt does and take its mint:
            // sand means a decision is needed, not a mode.
            .prompt => try writer.writeAll(repl_markdown.brandAccentBoldAnsi(options)),
            .slash => {
                try writer.writeAll(repl_markdown.promptAnsi(options));
                try writer.writeAll(repl_markdown.ANSI_BOLD);
            },
            .mention => {
                try writer.writeAll(repl_markdown.pathAnsi(options));
                try writer.writeAll(repl_markdown.ANSI_BOLD);
            },
            .attachment => {},
            .plain => {},
        };
        if (kind == .attachment) {
            try renderAttachmentDisplayChunk(writer, content, start_offset + i, chunk[i..end], options);
        } else {
            try writer.writeAll(if (kind == .prompt) paintedPromptLabel(chunk[i..end]) else chunk[i..end]);
            if (use_color and kind != .plain) try writer.writeAll(repl_markdown.ANSI_RESET);
        }
        i = end;
    }
}

fn renderMultiLineInput(writer: anytype, prompt_label: []const u8, input_text: []const u8, cols: usize, first_row: usize, num_rows: usize, show_placeholder: bool, options: anytype) !void {
    // r3-chrome-03: match renderComposerBorder's default/legacy_footer
    // switch so the composer's content rows drop the left/right BOX_V
    // pipes in lockstep with the top/bottom rule dropping its embedded
    // title and hint text -- otherwise the default composer still reads
    // as a full rounded box instead of the reference's borderLeft={false}
    // borderRight={false} plain-rule look.
    const use_legacy_labels = composerUsesLegacyChrome(options);
    // NO_COLOR / dumb terminal: the placeholder, ghost text and rails go out
    // as plain text, with no escape sequence at all.
    const use_color = repl_markdown.shouldStyle(options);
    const content_max: usize = if (cols > 4) cols - 4 else 1;
    var content_buf: [16 * 1024]u8 = undefined;
    const content = repl_input.formatInputPreview(prompt_label, input_text, &content_buf);

    // Build visual rows from content: split on newlines and wrap long
    // lines. The previous implementation used a fixed [64]slice buffer
    // and silently dropped any visual row past the 64th, which truncated
    // large pastes in the input panel. Now we do a first pass to count
    // rows, compute skip = total - num_rows, and a second pass to render
    // only the tail. No fixed cap on how much content we accept.

    // --- Pass 1: count visual rows ---
    var visual_count: usize = 0;
    {
        var line_start: usize = 0;
        var i: usize = 0;
        while (i <= content.len) {
            if (i == content.len or content[i] == '\n') {
                const segment = content[line_start..i];
                if (segment.len == 0) {
                    visual_count += 1;
                } else {
                    var seg_pos: usize = 0;
                    while (seg_pos < segment.len) {
                        const end = @min(seg_pos + content_max, segment.len);
                        visual_count += 1;
                        seg_pos = end;
                    }
                }
                line_start = i + 1;
            }
            i += 1;
        }
        if (visual_count == 0) visual_count = 1;
    }

    // Show the last num_rows visual rows (tail view)
    const skip = if (visual_count > num_rows) visual_count - num_rows else 0;

    // --- Pass 2: build only the visible window into a bounded buffer ---
    // The visible window is `num_rows` (typically 3-6), so a small fixed
    // buffer is safe here regardless of input length.
    var visual_rows: [64]VisibleInputRow = undefined;
    const window_cap = @min(num_rows, visual_rows.len);
    var visible_count: usize = 0;
    {
        var row_index: usize = 0;
        var line_start: usize = 0;
        var i: usize = 0;
        while (i <= content.len and visible_count < window_cap) {
            if (i == content.len or content[i] == '\n') {
                const segment = content[line_start..i];
                if (segment.len == 0) {
                    if (row_index >= skip) {
                        visual_rows[visible_count] = .{ .chunk = "", .start_offset = i };
                        visible_count += 1;
                    }
                    row_index += 1;
                } else {
                    var seg_pos: usize = 0;
                    while (seg_pos < segment.len and visible_count < window_cap) {
                        const end = @min(seg_pos + content_max, segment.len);
                        if (row_index >= skip) {
                            visual_rows[visible_count] = .{
                                .chunk = segment[seg_pos..end],
                                .start_offset = line_start + seg_pos,
                            };
                            visible_count += 1;
                        }
                        row_index += 1;
                        seg_pos = end;
                    }
                }
                line_start = i + 1;
            }
            i += 1;
        }
        if (visible_count == 0) {
            visual_rows[0] = .{ .chunk = "", .start_offset = 0 };
            visible_count = 1;
        }
    }

    var row: usize = 0;
    const suggestion_text = if (@hasField(@TypeOf(options), "prompt_suggestion") and options.prompt_suggestion.len > 0)
        options.prompt_suggestion
    else
        "";
    const placeholder_text = if (suggestion_text.len > 0)
        suggestion_text
    else if (@hasField(@TypeOf(options), "prompt_placeholder") and options.prompt_placeholder.len > 0)
        options.prompt_placeholder
    else
        PROMPT_PLACEHOLDER;
    const inline_ghost_text = if (@hasField(@TypeOf(options), "inline_ghost_text") and options.inline_ghost_text.len > 0)
        options.inline_ghost_text
    else
        "";
    while (row < num_rows) : (row += 1) {
        try writer.print("\x1b[{d};1H\x1b[2K", .{first_row + row});
        if (use_legacy_labels) {
            if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
            try writer.writeAll(repl_markdown.BOX_V);
            if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
            try writer.writeByte(' ');
        } else if (skip + row > 0) {
            // Brand composer: a second line, or a wrapped one, hangs under
            // the text rather than under the prompt glyph. A wrapped row
            // that starts on the space it was wrapped at lets that space
            // take the indent's second cell, so every row's text lines up.
            const leading_space = row < visible_count and composerRowStartsOnWrapSpace(content, visual_rows[row].start_offset);
            try writer.writeAll(if (leading_space) COMPOSER_HANGING_INDENT[1..] else COMPOSER_HANGING_INDENT);
        }

        if (row < visible_count) {
            const row_info = visual_rows[row];
            const chunk = row_info.chunk;
            var rendered_len = chunk.len;
            if (row == 0 and skip == 0 and chunk.len >= prompt_label.len) {
                try renderStyledInputChunk(writer, content, row_info.start_offset, chunk, prompt_label.len, options);
                if (show_placeholder and input_text.len == 0) {
                    const room = content_max -| chunk.len;
                    if (room > 0) {
                        var placeholder_buf: [96]u8 = undefined;
                        const placeholder = clipEndInto(placeholder_buf[0..], placeholder_text, room);
                        if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
                        try writer.writeAll(placeholder);
                        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
                        rendered_len += placeholder.len;
                    }
                }
            } else if (row == 0 and skip > 0) {
                if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
                try writer.writeAll(figures.ELLIPSIS);
                if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
                if (chunk.len > 1) try renderStyledInputChunk(writer, content, row_info.start_offset + 1, chunk[1..], prompt_label.len, options);
                rendered_len = chunk.len;
            } else {
                try renderStyledInputChunk(writer, content, row_info.start_offset, chunk, prompt_label.len, options);
                rendered_len = chunk.len;
            }
            if (inline_ghost_text.len > 0 and row + 1 == visible_count and input_text.len > 0) {
                const room = content_max -| rendered_len;
                if (room > 0) {
                    var ghost_buf: [128]u8 = undefined;
                    const ghost = clipEndInto(ghost_buf[0..], inline_ghost_text, room);
                    if (ghost.len > 0) {
                        if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
                        try writer.writeAll(ghost);
                        if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
                        rendered_len += ghost.len;
                    }
                }
            }
            var pad = content_max -| rendered_len;
            while (pad > 0) : (pad -= 1) try writer.writeByte(' ');
        } else {
            var pad = content_max;
            while (pad > 0) : (pad -= 1) try writer.writeByte(' ');
        }

        try writer.writeByte(' ');
        if (use_legacy_labels) {
            if (use_color) try writer.writeAll(repl_markdown.ANSI_DIM);
            try writer.writeAll(repl_markdown.BOX_V);
            if (use_color) try writer.writeAll(repl_markdown.ANSI_RESET);
        }
    }
}

fn inputCursorColumnMultiLine(prompt_label: []const u8, input_text: []const u8, cols: usize) usize {
    if (cols <= 4) return 1;
    const content_max = cols - 4;
    var content_buf: [16 * 1024]u8 = undefined;
    const content = repl_input.formatInputPreview(prompt_label, input_text, &content_buf);
    // Find the last line (after last newline) and compute cursor column within it
    var last_line_start: usize = 0;
    for (content, 0..) |ch, idx| {
        if (ch == '\n') last_line_start = idx + 1;
    }
    const last_line_len = content.len - last_line_start;
    const col_in_line = last_line_len % content_max;
    const pos = if (col_in_line == 0 and last_line_len > 0) content_max else col_in_line;
    return 3 + pos;
}

pub fn modeLabel(mode: anytype) []const u8 {
    return switch (mode) {
        .execution => "execution",
        .planning => "planning",
        .brainstorm => "brainstorm",
        .review => "review",
    };
}

/// Whether the fullscreen session asks the terminal to report the mouse
/// (config `ui_mouse_capture`, on by default, set once by `repl.run`). With
/// it on the wheel scrolls the transcript and a drag selects text that zcode
/// copies itself (`repl_selection`); most terminals still do their own
/// selection with a modifier held. Off, the terminal keeps the mouse and
/// only the keyboard scrolls.
pub var mouse_capture: bool = false;

pub fn enterAltScreen(writer: anytype) !void {
    // Always start from a known state: every mouse mode off, bracketed
    // paste on (so multi-line clipboard content arrives as one event), the
    // alternate screen entered and cleared.
    try writer.writeAll("\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1015l\x1b[?1007l\x1b[?2004h\x1b[?1049h\x1b[2J\x1b[H");
    // Opt-in mouse tracking: 1000 (button press/release/wheel) + 1002 (drag
    // motion) + 1006 (SGR encoding). 1003 (all motion) is never enabled: it
    // streams an event for every cursor move. Wheel events arrive as
    // SGR-mouse btn=64/65 and feed the spinner-thread scroll handler.
    if (mouse_capture) try writer.writeAll("\x1b[?1000h\x1b[?1002h\x1b[?1006h");
}

pub fn leaveAltScreen(writer: anytype) !void {
    // After `?1049l` the cursor is wherever the terminal put it back. A
    // terminal that restores the cursor saved on entry leaves it at the
    // start of an empty line, and `\r\x1b[K` changes nothing there. One that
    // does not (or has no alternate screen at all) leaves it where the frame
    // last drew -- the end of the status line -- and whatever is written
    // next (the farewell, a command's output) would start in the last
    // column and wrap. Column 0 of a cleared line is the only safe start.
    try writer.writeAll("\x1b[?1006l\x1b[?1002l\x1b[?1000l\x1b[?2004l\x1b[?1007l\x1b[?1049l\r\x1b[K");
}

pub fn renderFriendlyError(out: []u8, err: anyerror, options: anytype) []const u8 {
    const prefix = "\xe2\x9c\x97 "; // cross mark
    return switch (err) {
        error.HttpTransport => std.fmt.bufPrint(
            out,
            "{s}Network error while calling {s}/{s}. Check internet/VPN and provider availability.",
            .{ prefix, options.status_provider, options.status_model },
        ) catch "network transport error",
        error.HttpStatusCode => std.fmt.bufPrint(
            out,
            "{s}HTTP error from {s}/{s}. Check model name and provider status. Run with --verbose (or ZCODE_VERBOSE=1) for details.",
            .{ prefix, options.status_provider, options.status_model },
        ) catch "provider returned HTTP error",
        error.InsufficientBalance => std.fmt.bufPrint(
            out,
            "{s}Insufficient balance for {s}. Top up credits and retry.",
            .{ prefix, options.status_provider },
        ) catch "provider account has insufficient balance",
        error.RateLimited => std.fmt.bufPrint(
            out,
            "{s}Rate limit reached for {s}. Wait briefly and retry.",
            .{ prefix, options.status_provider },
        ) catch "provider rate limit reached",
        error.AuthenticationFailed => std.fmt.bufPrint(
            out,
            "{s}Authentication failed for {s}. Verify API key and base URL.",
            .{ prefix, options.status_provider },
        ) catch "provider authentication failed",
        error.MissingApiKey => std.fmt.bufPrint(
            out,
            "{s}Missing API key for {s}. Configure in ~/.zcode/config.toml or set environment variable.",
            .{ prefix, options.status_provider },
        ) catch "missing API key",
        else => std.fmt.bufPrint(out, "{s}{s}", .{ prefix, @errorName(err) }) catch "error",
    };
}

// Overlay helper functions
pub fn appendLiteral(buf: []u8, pos: *usize, literal: []const u8) void {
    const end = pos.* + literal.len;
    if (end > buf.len) return;
    @memcpy(buf[pos.*..end], literal);
    pos.* = end;
}

pub fn appendRepeatByte(buf: []u8, pos: *usize, unit: []const u8, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        appendLiteral(buf, pos, unit);
    }
}

pub fn appendCursorTo(buf: []u8, pos: *usize, row: usize) void {
    var tmp: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "\x1b[{d};1H", .{row}) catch return;
    appendLiteral(buf, pos, s);
}

const testing = std.testing;

test "transcriptWindowRows accounts for bottom margin" {
    const options = .{
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
    };
    try testing.expectEqual(@as(usize, 18), transcriptWindowRows(30, options));
}

test "transcriptWindowRows caps the visible window when focus_mode is on" {
    const options = .{
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .focus_mode = true,
    };
    try testing.expectEqual(@as(usize, FOCUS_MODE_MAX_WINDOW_ROWS), transcriptWindowRows(30, options));

    // A terminal already smaller than the cap is unaffected either way.
    const small_options = .{
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .focus_mode = true,
    };
    try testing.expectEqual(transcriptWindowRows(14, .{ .bottom_margin_rows = @as(usize, 2), .transcript_line_spacing = @as(usize, 1) }), transcriptWindowRows(14, small_options));
}

test "transcriptVisualRows applies configured line spacing" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, "alpha");
    try transcript.appendLine(testing.allocator, "beta");

    const options = .{
        .transcript_line_spacing = @as(usize, 1),
    };
    try testing.expectEqual(@as(usize, 3), transcriptVisualRows(&transcript, 80, options));
}

test "brief mode collapses long assistant blocks in transcript math" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockStartMarker());
    try transcript.appendLine(testing.allocator, "first assistant line");
    try transcript.appendLine(testing.allocator, "second assistant line");
    try transcript.appendLine(testing.allocator, "third assistant line");
    try transcript.appendLine(testing.allocator, "fourth assistant line");
    try transcript.appendLine(testing.allocator, "fifth assistant line");
    try transcript.appendLine(testing.allocator, "sixth assistant line");
    try transcript.appendLine(testing.allocator, "seventh assistant line");
    try transcript.appendLine(testing.allocator, "eighth assistant line");
    try transcript.appendLine(testing.allocator, "ninth assistant line");
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockEndMarker());

    const full_rows = transcriptVisualRows(&transcript, 40, .{
        .transcript_line_spacing = @as(usize, 1),
    });
    const brief_rows = transcriptVisualRows(&transcript, 40, .{
        .transcript_line_spacing = @as(usize, 1),
        .brief_mode = true,
    });

    try testing.expect(brief_rows < full_rows);
}

test "ui_brief_body_rows makes the collapse cap configurable" {
    var transcript = UiTranscript.init(testing.allocator, 20);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockStartMarker());
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        try transcript.appendLine(testing.allocator, "assistant body line");
    }
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockEndMarker());

    // Default brief cap (6) hides more than a gentler cap (10), which in turn
    // hides more than no collapse -- so a larger ui_brief_body_rows shows more.
    const cap6 = transcriptVisualRows(&transcript, 40, .{
        .transcript_line_spacing = @as(usize, 1),
        .brief_mode = true,
    });
    const cap10 = transcriptVisualRows(&transcript, 40, .{
        .transcript_line_spacing = @as(usize, 1),
        .brief_mode = true,
        .ui_brief_body_rows = @as(usize, 10),
    });
    const full = transcriptVisualRows(&transcript, 40, .{
        .transcript_line_spacing = @as(usize, 1),
    });
    try testing.expect(cap6 < cap10);
    try testing.expect(cap10 < full);

    // A cap larger than the block collapses nothing (equals the full height).
    const cap_big = transcriptVisualRows(&transcript, 40, .{
        .transcript_line_spacing = @as(usize, 1),
        .brief_mode = true,
        .ui_brief_body_rows = @as(usize, 100),
    });
    try testing.expectEqual(full, cap_big);
}

test "renderFullScreen writes to an ArrayList.Managed writer" {
    // Pin the exact path the live-scroll callback takes: build a
    // transcript, render into a std_io.StringBuilder via its
    // .writer(), and assert the buffer is non-empty and contains
    // recognisable content. If this test ever goes red, the live-
    // scroll path is broken at the writer layer and no amount of
    // downstream debugging will save us.
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, "first line of transcript");
    try transcript.appendLine(testing.allocator, "second line of transcript");
    try transcript.appendLine(testing.allocator, "third line with DISTINCTIVE_MARKER_XYZ");

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .ui_density = @as(enum { full, clean }, .full),
        .show_top_bar = true,
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        false,
        "",
        0,
        "idle",
        TestMode.execution,
        options,
    );

    try testing.expect(buf.items().len > 0);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "DISTINCTIVE_MARKER_XYZ") != null);
    // The clear-screen sequence should appear at the start.
    try testing.expect(std.mem.startsWith(u8, buf.items(), "\x1b[2J"));
    // No sync-output field => frame is NOT wrapped in BSU/ESU.
    try testing.expect(std.mem.indexOf(u8, buf.items(), terminal_caps.BSU) == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), terminal_caps.ESU) == null);

    // Mid-turn (no prompt) the frame still ends with the cursor in the
    // composer, right of the prompt glyph -- not after the status line text,
    // where its last write leaves it.
    // This layout (no `legacy_footer` field): status row, a gutter, the
    // footer, a gutter, the lower rule, then the one input row above it.
    const rows = repl_spinner.terminalRows();
    const gutter = bottomChromeGutterRows(rows);
    const status_row = rows - repl_spinner.boundedBottomMarginRows(rows, 2);
    const footer_row = status_row - gutter - 1;
    const input_row = footer_row - gutter - 1 - 1;
    // The last write is a cursor move to that row; the column is right of
    // the label, which this legacy layout draws inside a rail.
    const frame = buf.items();
    const last_csi = std.mem.findLast(u8, frame, "\x1b[").?;
    var want_buf: [32]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, frame[last_csi..], try std.fmt.bufPrint(&want_buf, "\x1b[{d};", .{input_row})));
    try testing.expect(std.mem.endsWith(u8, frame, "H"));
}

test "renderFullScreen wraps frame in BSU/ESU when synchronized output enabled" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, "first line of transcript");

    const TestMode = enum { execution, planning, brainstorm, review };

    // Same option shape as the writer test above, plus the sync flag. Inline
    // anonymous structs keep status_identity_provider/metrics_provider typed as
    // untyped null so their provider.get branch stays comptime-dead.
    const opts_on = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_synchronized_output = true,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .ui_density = @as(enum { full, clean }, .full),
        .show_top_bar = true,
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };
    const opts_off = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_synchronized_output = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .ui_density = @as(enum { full, clean }, .full),
        .show_top_bar = true,
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    // Enabled: frame opens with BSU (before the clear-screen) and closes with ESU.
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderFullScreen(buf.writer(), &transcript, false, "", 0, "idle", TestMode.execution, opts_on);
        try testing.expect(std.mem.startsWith(u8, buf.items(), terminal_caps.BSU));
        try testing.expect(std.mem.endsWith(u8, buf.items(), terminal_caps.ESU));
        // The clear-screen still follows BSU.
        try testing.expect(std.mem.indexOf(u8, buf.items(), "\x1b[2J") != null);
    }

    // Disabled: neither sequence present.
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderFullScreen(buf.writer(), &transcript, false, "", 0, "idle", TestMode.execution, opts_off);
        try testing.expect(std.mem.indexOf(u8, buf.items(), terminal_caps.BSU) == null);
        try testing.expect(std.mem.indexOf(u8, buf.items(), terminal_caps.ESU) == null);
    }
}

test "renderFullScreen shows slash suggestions" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, "transcript row");

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "/m",
        0,
        "",
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), "transcript row") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "/mode") != null);
}

test "renderTopContextBar shows session identity and leader hint" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp/project"),
        .status_branch = @as([]const u8, "main"),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_identity_provider = null,
        .status_dynamic_provider = null,
        .show_top_bar = true,
        .ui_density = @as(enum { full, clean }, .full),
        .ui_leader_key = @as([]const u8, "ctrl+x"),
        .color_enabled = false,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderTopContextBar(buf.writer(), options, TestMode.execution, 200);

    try testing.expect(std.mem.indexOf(u8, buf.items(), "zcode") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "exec full") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "repo project@main") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "model test-provider/test-model") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "palette ctrl+x h") != null);
}

test "renderFullScreenWithCursorSelection highlights selected slash suggestion" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreenWithCursorSelection(
        buf.writer(),
        &transcript,
        true,
        "/mode ",
        "/mode ".len,
        0,
        "",
        1,
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), PROMPT_GLYPH ++ " /mode planning") != null);
}

test "renderFullScreen shows @file suggestion overlay" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .reference_suggestions = &[_]struct {
            primary: []const u8,
        }{
            .{ .primary = "src/main.zig" },
            .{ .primary = "src/repl.zig" },
        },
        .reference_suggestion_selection = @as(usize, 1),
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "@sr",
        0,
        "",
        TestMode.execution,
        options,
    );

    // A file row is the path itself: no "@", no tag.
    try testing.expect(std.mem.indexOf(u8, buf.items(), "  src/main.zig") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), PROMPT_GLYPH ++ " src/repl.zig") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "@src/") == null);
}

test "renderFullScreen shows empty-input placeholder" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "",
        0,
        "",
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), PROMPT_PLACEHOLDER) != null);
}

test "renderFullScreen prefers dynamic prompt placeholder when provided" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .prompt_placeholder = @as([]const u8, "explain src/main.zig"),
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "",
        0,
        "",
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), "explain src/main.zig") != null);
}

test "renderFullScreen prefers prompt suggestion over fallback placeholder" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .prompt_placeholder = @as([]const u8, "fallback"),
        .prompt_suggestion = @as([]const u8, "suggested prompt"),
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "",
        0,
        "",
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), "suggested prompt") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "fallback") == null);
}

test "renderFullScreen shows inline ghost text suffix" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .inline_ghost_text = @as([]const u8, "odel"),
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "/m",
        0,
        "",
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), "odel") != null);
}

test "renderFullScreen footer shows queued and stashed notices" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .queued_prompt_notice = @as([]const u8, "queued: summarize latest diff"),
        .stashed_prompt_available = true,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "",
        0,
        "",
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), "queued: summarize latest diff") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "stash ready") != null);
}

test "renderFullScreen footer rows overlay shows structured suggestions and notices" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const rows = [_]repl_footer.Row{
        .{
            .kind = .stash,
            .primary = "Stashed draft ready",
            .secondary = "Ctrl+S restores it into the composer",
            .tag = "stash",
            .source = .notice,
            .tone = .plain,
        },
        .{
            .kind = .suggestion,
            .primary = "summarize latest diff",
            .secondary = "recent workspace prompt",
            .tag = "recent",
            .source = .history,
            .tone = .plain,
            .selectable = true,
        },
    };

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .footer_rows = rows[0..],
        .footer_row_selection = @as(?usize, 1),
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "",
        0,
        "",
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), "Stashed draft ready") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "summarize latest diff") != null);
    // Brand menu rows: `❯ name` on the selected row, the description in
    // an aligned column, no "[tag]" and no " - " separator.
    try testing.expect(std.mem.indexOf(u8, buf.items(), PROMPT_GLYPH ++ " summarize latest diff  ") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "recent workspace prompt") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "[recent]") == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "[stash]") == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), " - ") == null);
    const stash_at = std.mem.indexOf(u8, buf.items(), "Ctrl+S restores").?;
    const recent_at = std.mem.indexOf(u8, buf.items(), "recent workspace prompt").?;
    const stash_line_start = std.mem.lastIndexOf(u8, buf.items()[0..stash_at], "H").? + 1;
    const recent_line_start = std.mem.lastIndexOf(u8, buf.items()[0..recent_at], "H").? + 1;
    // Same column on both rows; the selected row's "❯" is one cell but
    // three bytes.
    try testing.expectEqual(stash_at - stash_line_start + (PROMPT_GLYPH.len - 1), recent_at - recent_line_start);
}

test "renderPromptFooter shows compact shortcuts in the redesigned footer" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .yolo_mode = false,
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_safety = false,
        .status_show_workspace = false,
        .status_show_model = false,
        .status_show_tokens = false,
        .status_show_hint = false,
        .color_enabled = false,
        .enable_thinking_summary = false,
        .ui_density = @as(enum { full, clean }, .full),
        .ui_leader_key = @as([]const u8, "ctrl+x"),
        .shortcuts_panel_enabled = true,
        .theme = ui_theme.ThemeName.dark,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderPromptFooter(buf.writer(), options, TestMode.execution, 160, "make a tui change\nverify narrow width");

    try testing.expect(std.mem.indexOf(u8, buf.items(), "actions") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "draft") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "2 lines") != null);
    // Keyboard hints (? shortcuts, ctrl+x h palette, Tab Tab clean UI) moved
    // to the prompt-hint row above this footer to reduce visual density on
    // the bottom bar. They are exercised by the prompt-hint test.
    try testing.expect(std.mem.indexOf(u8, buf.items(), "? shortcuts") == null);
}

const TestFooterOptions = struct {
    yolo_mode: bool,
    status_approval_mode: []const u8,
    status_sandbox: []const u8,
    status_show_safety: bool,
    status_show_workspace: bool,
    status_show_model: bool,
    status_show_tokens: bool,
    status_show_hint: bool,
    color_enabled: bool,
    enable_thinking_summary: bool,
    live_permission_mode: permission_decision.Mode,
};

fn testFooterOptionsWithMode(live_mode: permission_decision.Mode) TestFooterOptions {
    return .{
        .yolo_mode = false,
        .status_approval_mode = @as([]const u8, "acceptEdits"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_safety = false,
        .status_show_workspace = false,
        .status_show_model = false,
        .status_show_tokens = false,
        .status_show_hint = false,
        .color_enabled = false,
        .enable_thinking_summary = false,
        .live_permission_mode = live_mode,
    };
}

test "renderPromptFooter shows a persistent permission-mode chip for reference modes and stays silent on default" {
    const TestMode = enum { execution, planning, brainstorm, review };

    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderPromptFooter(buf.writer(), testFooterOptionsWithMode(.acceptEdits), TestMode.execution, 160, "");
        try testing.expect(std.mem.indexOf(u8, buf.items(), "accept edits on") != null);
    }
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderPromptFooter(buf.writer(), testFooterOptionsWithMode(.plan), TestMode.execution, 160, "");
        try testing.expect(std.mem.indexOf(u8, buf.items(), "plan mode on") != null);
    }
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderPromptFooter(buf.writer(), testFooterOptionsWithMode(.bypassPermissions), TestMode.execution, 160, "");
        try testing.expect(std.mem.indexOf(u8, buf.items(), "auto mode on") != null);
    }
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderPromptFooter(buf.writer(), testFooterOptionsWithMode(.default), TestMode.execution, 160, "");
        try testing.expect(std.mem.indexOf(u8, buf.items(), "accept edits on") == null);
        try testing.expect(std.mem.indexOf(u8, buf.items(), "plan mode on") == null);
        try testing.expect(std.mem.indexOf(u8, buf.items(), "auto mode on") == null);
    }
}

test "renderStatusPanel is a report: title, labels, aligned key/value rows, hint" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const version_fields = [_]StatusField{
        .{ .label = "Version", .value = "0.12.50" },
    };
    const provider_fields = [_]StatusField{
        .{ .label = "Provider", .value = "anthropic" },
        .{ .label = "Model", .value = "claude-sonnet-5" },
    };
    const sections = [_]StatusSection{
        .{ .title = "", .fields = version_fields[0..] },
        .{ .title = "Provider", .fields = provider_fields[0..] },
    };
    try renderStatusPanel(testing.allocator, buf.writer(), "Status", sections[0..], "/status raw prints every field");

    try testing.expectEqualStrings(
        "Status\n" ++
            "  Version   0.12.50\n" ++
            "\n" ++
            "Provider\n" ++
            "  Provider  anthropic\n" ++
            "  Model     claude-sonnet-5\n" ++
            "\n" ++
            "/status raw prints every field\n",
        buf.items(),
    );
    // Painted as a report: bold title, muted keys, muted hint.
    var lines_buf: [8][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
    while (it.next()) |l| : (n += 1) lines_buf[n] = l;
    const lines = lines_buf[0..n];
    try testing.expect(repl_report.isTitleRow(lines, 0));
    try testing.expect(repl_report.isTitleRow(lines, 3));
    try testing.expect(repl_report.splitRow(lines[4]) != null);
    try testing.expect(repl_report.isHintRow(lines, 7));
}

test "renderStatusPanel skips empty sections" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    const empty_fields = [_]StatusField{};
    const filled_fields = [_]StatusField{.{ .label = "Sandbox", .value = "workspace-write" }};
    const sections = [_]StatusSection{
        .{ .title = "Empty Section", .fields = empty_fields[0..] },
        .{ .title = "Safety", .fields = filled_fields[0..] },
    };
    try renderStatusPanel(testing.allocator, buf.writer(), "Status", sections[0..], "");
    try testing.expect(std.mem.indexOf(u8, buf.items(), "Empty Section") == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "  Sandbox  workspace-write") != null);
}

const TestContextMetrics = struct {
    last_budget_input: usize = 0,
    last_prompt_tokens: usize = 0,
    last_input_tokens: usize = 0,
};
const TestContextMetricsProvider = struct {
    ctx: ?*anyopaque = null,
    get: *const fn (ctx: ?*anyopaque) TestContextMetrics,
};

fn testContextMetricsGet(ctx: ?*anyopaque) TestContextMetrics {
    const m: *const TestContextMetrics = @ptrCast(@alignCast(ctx.?));
    return m.*;
}

test "computeContextLowWarning fires once usage crosses the threshold and reports percent remaining" {
    var metrics = TestContextMetrics{ .last_budget_input = 100_000, .last_prompt_tokens = 92_000 };
    const options = .{
        .status_metrics_provider = @as(?TestContextMetricsProvider, .{ .ctx = &metrics, .get = testContextMetricsGet }),
        .status_model_context_window = @as(usize, 0),
    };
    var buf: [80]u8 = undefined;
    const warning = computeContextLowWarning(&buf, options);
    try testing.expect(std.mem.startsWith(u8, warning, "Context low (8% remaining)"));
    try testing.expect(std.mem.indexOf(u8, warning, "Run /compact to compact & continue") != null);
}

test "computeContextLowWarning stays silent comfortably below the threshold" {
    var metrics = TestContextMetrics{ .last_budget_input = 100_000, .last_prompt_tokens = 40_000 };
    const options = .{
        .status_metrics_provider = @as(?TestContextMetricsProvider, .{ .ctx = &metrics, .get = testContextMetricsGet }),
        .status_model_context_window = @as(usize, 0),
    };
    var buf: [80]u8 = undefined;
    try testing.expectEqualStrings("", computeContextLowWarning(&buf, options));
}

test "computeContextLowWarning falls back to status_model_context_window when last_budget_input is unset" {
    var metrics = TestContextMetrics{ .last_budget_input = 0, .last_prompt_tokens = 95_000 };
    const options = .{
        .status_metrics_provider = @as(?TestContextMetricsProvider, .{ .ctx = &metrics, .get = testContextMetricsGet }),
        .status_model_context_window = @as(usize, 100_000),
    };
    var buf: [80]u8 = undefined;
    const warning = computeContextLowWarning(&buf, options);
    try testing.expect(std.mem.startsWith(u8, warning, "Context low (5% remaining)"));
}

// repl-ux-missed-128/130: when auto-compaction is disabled, the reference
// does not suggest a command that will not self-trigger -- it tells the
// user auto-compact is off and where to turn it back on.
test "computeContextLowWarning shows the auto-compact-off variant when autocompact_enabled is false" {
    var metrics = TestContextMetrics{ .last_budget_input = 100_000, .last_prompt_tokens = 92_000 };
    const options = .{
        .status_metrics_provider = @as(?TestContextMetricsProvider, .{ .ctx = &metrics, .get = testContextMetricsGet }),
        .status_model_context_window = @as(usize, 0),
        .autocompact_enabled = false,
    };
    var buf: [96]u8 = undefined;
    const warning = computeContextLowWarning(&buf, options);
    try testing.expect(std.mem.startsWith(u8, warning, "Context low (8% remaining)"));
    try testing.expect(std.mem.indexOf(u8, warning, "auto-compact is off") != null);
    try testing.expect(std.mem.indexOf(u8, warning, "/config to turn it on") != null);
    // Must not ALSO suggest /compact -- that would not self-trigger.
    try testing.expect(std.mem.indexOf(u8, warning, "Run /compact") == null);
}

// A caller with no `autocompact_enabled` field at all (every pre-existing
// call site/test) keeps the original "/compact" wording unchanged.
test "computeContextLowWarning defaults to the /compact wording when autocompact_enabled is absent" {
    var metrics = TestContextMetrics{ .last_budget_input = 100_000, .last_prompt_tokens = 92_000 };
    const options = .{
        .status_metrics_provider = @as(?TestContextMetricsProvider, .{ .ctx = &metrics, .get = testContextMetricsGet }),
        .status_model_context_window = @as(usize, 0),
    };
    var buf: [96]u8 = undefined;
    const warning = computeContextLowWarning(&buf, options);
    try testing.expect(std.mem.indexOf(u8, warning, "Run /compact to compact & continue") != null);
    try testing.expect(std.mem.indexOf(u8, warning, "auto-compact is off") == null);
}

test "computeContextLowWarning prefers real provider usage over the estimate" {
    // A large pre-send estimate (last_prompt_tokens) would cross the threshold,
    // but the provider's real reported usage (last_input_tokens) is small. The
    // meter must trust the real number and stay silent. This is the regression
    // for "Context low (0% remaining)" flashing after a one-word prompt.
    var metrics = TestContextMetrics{
        .last_budget_input = 100_000,
        .last_prompt_tokens = 99_000,
        .last_input_tokens = 1_200,
    };
    const options = .{
        .status_metrics_provider = @as(?TestContextMetricsProvider, .{ .ctx = &metrics, .get = testContextMetricsGet }),
        .status_model_context_window = @as(usize, 0),
    };
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("", computeContextLowWarning(&buf, options));
}

test "provider-4: contextUsedTokens counts the cached prompt prefix, not just the billable tail" {
    // A cache-warm Anthropic turn: the provider reports input_tokens=900, with
    // 148k read back from the cache and 1.1k freshly written into it. All three
    // occupy the context window, so the meter must read 150k -- not the 900
    // tokens Anthropic happens to bill as input.
    const metrics = .{
        .last_budget_input = @as(usize, 200_000),
        .last_prompt_tokens = @as(usize, 0),
        .last_input_tokens = @as(usize, 900),
        .last_cache_read_tokens = @as(usize, 148_000),
        .last_cache_creation_tokens = @as(usize, 1_100),
    };
    try testing.expectEqual(@as(usize, 150_000), contextUsedTokens(metrics));
}

test "provider-4: the near-capacity warning fires when the cached prefix fills the window" {
    // 185k of a 200k window sits in the cached prefix and only a 900-token tail
    // is billed as input. Reading the tail alone put the meter at 0% and the
    // warning never fired, however close to the wall the session got.
    const CacheMetrics = struct {
        last_budget_input: usize = 0,
        last_prompt_tokens: usize = 0,
        last_input_tokens: usize = 0,
        last_cache_read_tokens: usize = 0,
        last_cache_creation_tokens: usize = 0,
    };
    const CacheProvider = struct {
        ctx: ?*anyopaque = null,
        get: *const fn (ctx: ?*anyopaque) CacheMetrics,

        fn fetch(ctx: ?*anyopaque) CacheMetrics {
            const m: *const CacheMetrics = @ptrCast(@alignCast(ctx.?));
            return m.*;
        }
    };
    var metrics = CacheMetrics{ .last_input_tokens = 900, .last_cache_read_tokens = 185_000 };
    const options = .{
        .status_metrics_provider = @as(?CacheProvider, .{ .ctx = &metrics, .get = CacheProvider.fetch }),
        .status_model_context_window = @as(usize, 200_000),
    };
    var buf: [96]u8 = undefined;
    const warning = computeContextLowWarning(&buf, options);
    try testing.expect(std.mem.startsWith(u8, warning, "Context low (8% remaining)"));
}

test "computeContextLowWarning: small hi prompt against a 32k window shows no warning" {
    // The reported "hi" scenario: 32768-token window, a tiny real prompt.
    var metrics = TestContextMetrics{
        .last_budget_input = 24_576,
        .last_prompt_tokens = 0,
        .last_input_tokens = 300,
    };
    const options = .{
        .status_metrics_provider = @as(?TestContextMetricsProvider, .{ .ctx = &metrics, .get = testContextMetricsGet }),
        .status_model_context_window = @as(usize, 32_768),
    };
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("", computeContextLowWarning(&buf, options));
}

test "computeContextLowWarning uses the full window as the denominator" {
    // Real usage 30000 against a 32768 window is ~91% used -> fires. If the
    // denominator were the smaller input budget the percentage would differ,
    // so this pins the window-based denominator.
    var metrics = TestContextMetrics{
        .last_budget_input = 24_576,
        .last_input_tokens = 30_000,
    };
    const options = .{
        .status_metrics_provider = @as(?TestContextMetricsProvider, .{ .ctx = &metrics, .get = testContextMetricsGet }),
        .status_model_context_window = @as(usize, 32_768),
    };
    var buf: [96]u8 = undefined;
    const warning = computeContextLowWarning(&buf, options);
    try testing.expect(std.mem.startsWith(u8, warning, "Context low (9% remaining)"));
}

test "classifyInputHighlightByte marks slash commands and @references" {
    var preview_buf: [256]u8 = undefined;
    const content = repl_input.formatInputPreview(">", "/model @src/main.zig", &preview_buf);

    const slash_idx = std.mem.indexOf(u8, content, "/model").?;
    try testing.expect(classifyInputHighlightByte(content, slash_idx, 1) == .slash);
    try testing.expect(classifyInputHighlightByte(content, slash_idx + 3, 1) == .slash);

    const mention_idx = std.mem.indexOf(u8, content, "@src/main.zig").?;
    try testing.expect(classifyInputHighlightByte(content, mention_idx, 1) == .mention);
    try testing.expect(classifyInputHighlightByte(content, mention_idx + 4, 1) == .mention);
}

test "classifyInputHighlightByte leaves ordinary prompt text plain" {
    var preview_buf: [256]u8 = undefined;
    const content = repl_input.formatInputPreview(">", "explain src/main.zig", &preview_buf);
    const text_idx = std.mem.indexOf(u8, content, "explain").?;
    try testing.expect(classifyInputHighlightByte(content, text_idx, 1) == .plain);
}

test "renderFullScreen brief mode shows collapse notice for assistant block" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockStartMarker());
    try transcript.appendLine(testing.allocator, "alpha");
    try transcript.appendLine(testing.allocator, "beta");
    try transcript.appendLine(testing.allocator, "gamma");
    try transcript.appendLine(testing.allocator, "delta");
    try transcript.appendLine(testing.allocator, "epsilon");
    try transcript.appendLine(testing.allocator, "zeta");
    try transcript.appendLine(testing.allocator, "eta");
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockEndMarker());

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .brief_mode = true,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(
        buf.writer(),
        &transcript,
        true,
        "",
        0,
        "",
        TestMode.execution,
        options,
    );

    try testing.expect(std.mem.indexOf(u8, buf.items(), "brief view hidden") != null);
}

test "visualRowsForTranscriptLine keeps divider to one row" {
    var divider_buf: [64]u8 = undefined;
    const divider = formatTranscriptDivider(divider_buf[0..], "Assistant");
    try testing.expectEqual(@as(usize, 1), visualRowsForTranscriptLine(divider, 8));
}

test "assistant transcript block suppresses inner spacing" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockStartMarker());
    try transcript.appendLine(testing.allocator, "alpha");
    try transcript.appendLine(testing.allocator, "beta");
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockEndMarker());

    const options = .{
        .transcript_line_spacing = @as(usize, 1),
    };
    try testing.expectEqual(@as(usize, 4), transcriptVisualRows(&transcript, 80, options));
}

test "buildCondensedHeaderLines formats the product/version, model/provider, and cwd lines" {
    const lines = try buildCondensedHeaderLines(testing.allocator, "0.12.50", "mock-agent", "mock", "/Users/zero/projects/zcode", 120);
    defer for (lines) |line| testing.allocator.free(line);

    try testing.expectEqualStrings("zcode v0.12.50", lines[0]);
    try testing.expectEqualStrings("mock-agent \xc2\xb7 mock", lines[1]);
    try testing.expectEqualStrings("/Users/zero/projects/zcode", lines[2]);
}

test "buildCondensedHeaderLines truncates the model/provider line to the available width" {
    const lines = try buildCondensedHeaderLines(testing.allocator, "0.12.50", "a-very-long-model-identifier-that-does-not-fit", "some-provider", "/tmp", 30);
    defer for (lines) |line| testing.allocator.free(line);

    // text_width = max(30-15, 20) = 20; the combined "model · provider"
    // string is far longer than that, so it must have been clipped.
    try testing.expect(utf8RowBoundary(lines[1], 0, std.math.maxInt(usize)).cells <= 20);
    // Cut with the brand ellipsis, like the cwd row.
    try testing.expect(std.mem.endsWith(u8, lines[1], figures.ELLIPSIS));
}

test "buildCondensedHeaderLines middle-truncates a long cwd, keeping the leading and trailing segments" {
    const lines = try buildCondensedHeaderLines(testing.allocator, "0.12.50", "m", "p", "/Users/zero/projects/very/deeply/nested/workspace/zcode", 40);
    defer for (lines) |line| testing.allocator.free(line);

    try testing.expect(lines[2].len < "/Users/zero/projects/very/deeply/nested/workspace/zcode".len);
    try testing.expect(std.mem.startsWith(u8, lines[2], "/Users"));
    try testing.expect(std.mem.endsWith(u8, lines[2], "zcode"));
}

test "renderComposerBorder (default) draws a plain rule with no title or hint text" {
    var top_buf = std_io.StringBuilder.init(testing.allocator);
    defer top_buf.deinit();
    var bottom_buf = std_io.StringBuilder.init(testing.allocator);
    defer bottom_buf.deinit();

    const options = .{
        .legacy_footer = false,
        .color_enabled = false,
        .ui_leader_key = @as([]const u8, "ctrl+x"),
    };
    const TestMode = enum { execution, planning, brainstorm, review };
    try renderComposerBorder(top_buf.writer(), 60, true, TestMode.execution, options);
    try renderComposerBorder(bottom_buf.writer(), 60, false, TestMode.execution, options);

    try testing.expect(std.mem.indexOf(u8, top_buf.items(), "ask zcode") == null);
    try testing.expect(std.mem.indexOf(u8, bottom_buf.items(), "Enter submit") == null);
    try testing.expect(std.mem.indexOf(u8, bottom_buf.items(), "? shortcuts") == null);
}

test "renderComposerBorder (default) draws a full-width rule with no corner glyphs (r4-prompt-01)" {
    // Reference: PromptInput.tsx borderStyle="round" borderLeft={false}
    // borderRight={false} -- with both side borders off there is no edge
    // left to anchor a rounded corner to, so the rule is bare BOX_H run
    // to run, not BOX_TL/.../BOX_TR.
    var top_buf = std_io.StringBuilder.init(testing.allocator);
    defer top_buf.deinit();
    var bottom_buf = std_io.StringBuilder.init(testing.allocator);
    defer bottom_buf.deinit();

    const options = .{
        .legacy_footer = false,
        .color_enabled = false,
        .ui_leader_key = @as([]const u8, "ctrl+x"),
    };
    const TestMode = enum { execution, planning, brainstorm, review };
    try renderComposerBorder(top_buf.writer(), 60, true, TestMode.execution, options);
    try renderComposerBorder(bottom_buf.writer(), 60, false, TestMode.execution, options);

    try testing.expect(std.mem.indexOf(u8, top_buf.items(), repl_markdown.BOX_TL) == null);
    try testing.expect(std.mem.indexOf(u8, top_buf.items(), repl_markdown.BOX_TR) == null);
    try testing.expect(std.mem.indexOf(u8, bottom_buf.items(), repl_markdown.BOX_BL) == null);
    try testing.expect(std.mem.indexOf(u8, bottom_buf.items(), repl_markdown.BOX_BR) == null);
    try testing.expectEqual(@as(usize, 60), std.mem.count(u8, top_buf.items(), repl_markdown.BOX_H));
    try testing.expectEqual(@as(usize, 60), std.mem.count(u8, bottom_buf.items(), repl_markdown.BOX_H));
}

test "renderMultiLineInput (default) omits the left/right BOX_V pipes around the prompt content" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .legacy_footer = false,
        .color_enabled = false,
    };
    try renderMultiLineInput(buf.writer(), ">", "", 60, 1, 1, true, options);

    const out = buf.items();
    try testing.expect(std.mem.indexOf(u8, out, repl_markdown.BOX_V) == null);
    try testing.expect(std.mem.indexOf(u8, out, PROMPT_GLYPH) != null);
    try testing.expect(std.mem.indexOf(u8, out, PROMPT_PLACEHOLDER) != null);
}

test "renderMultiLineInput (default) places the prompt at column 1, no leading pad space (r4-prompt-01)" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .legacy_footer = false,
        .color_enabled = false,
    };
    try renderMultiLineInput(buf.writer(), ">", "hello", 60, 1, 1, false, options);

    const out = buf.items();
    const marker = "\x1b[2K";
    const start = (std.mem.indexOf(u8, out, marker) orelse return error.TestUnexpectedResult) + marker.len;
    // Directly after the clear-line escape comes the prompt glyph itself
    // -- no pad space pushing it to column 2.
    try testing.expectEqualStrings(PROMPT_GLYPH, out[start .. start + PROMPT_GLYPH.len]);
}

test "renderMultiLineInput (legacy_footer=true) keeps the left/right BOX_V pipes" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .legacy_footer = true,
        .color_enabled = false,
    };
    try renderMultiLineInput(buf.writer(), ">", "", 60, 1, 1, true, options);

    const out = buf.items();
    const first_pipe = std.mem.indexOf(u8, out, repl_markdown.BOX_V) orelse return error.TestUnexpectedResult;
    const last_pipe = std.mem.lastIndexOf(u8, out, repl_markdown.BOX_V) orelse return error.TestUnexpectedResult;
    try testing.expect(first_pipe != last_pipe);
}

test "renderComposerBorder (legacy_footer=true) keeps the embedded title and hint text" {
    var top_buf = std_io.StringBuilder.init(testing.allocator);
    defer top_buf.deinit();

    const options = .{
        .legacy_footer = true,
        .color_enabled = false,
        .ui_leader_key = @as([]const u8, "ctrl+x"),
    };
    const TestMode = enum { execution, planning, brainstorm, review };
    try renderComposerBorder(top_buf.writer(), 60, true, TestMode.execution, options);

    try testing.expect(std.mem.indexOf(u8, top_buf.items(), "ask zcode") != null);
}

test "renderPromptFooter (default) shows only the shortcuts hint, not the legacy actions row" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .legacy_footer = false,
        .color_enabled = false,
        .live_permission_mode = permission_decision.Mode.default,
        .queued_prompt_notice = @as([]const u8, ""),
    };
    const TestMode = enum { execution, planning, brainstorm, review };
    try renderPromptFooter(buf.writer(), options, TestMode.execution, 160, "a draft the user is typing");

    const out = buf.items();
    try testing.expect(std.mem.indexOf(u8, out, "? for shortcuts") != null);
    try testing.expect(std.mem.indexOf(u8, out, "actions") == null);
    try testing.expect(std.mem.indexOf(u8, out, "draft") == null);
}

test "renderPromptFooter (default) leads the status line with the permission mode" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .legacy_footer = false,
        .color_enabled = false,
        .live_permission_mode = permission_decision.Mode.acceptEdits,
        .queued_prompt_notice = @as([]const u8, ""),
    };
    const TestMode = enum { execution, planning, brainstorm, review };
    const cols: usize = 60;
    try renderPromptFooter(buf.writer(), options, TestMode.execution, cols, "");

    const out = buf.items();
    const chip = "\xe2\x96\xb8\xe2\x96\xb8 accept edits on";
    // The mode comes first; the shortcuts hint is pushed to the right edge.
    try testing.expect(std.mem.startsWith(u8, out, chip));
    try testing.expect(std.mem.endsWith(u8, out, "? for shortcuts"));
    try testing.expectEqual(cols, footerCells(out));
}

test "renderPromptFooter (legacy_footer=true) preserves the old actions row" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .legacy_footer = true,
        .yolo_mode = false,
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_safety = true,
        .color_enabled = false,
        .live_permission_mode = permission_decision.Mode.default,
    };
    const TestMode = enum { execution, planning, brainstorm, review };
    try renderPromptFooter(buf.writer(), options, TestMode.execution, 160, "");

    try testing.expect(std.mem.indexOf(u8, buf.items(), "actions") != null);
}

test "renderStatusLine is a no-op by default (folded into renderPromptFooter)" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{ .legacy_footer = false };
    const TestMode = enum { execution, planning, brainstorm, review };
    try renderStatusLine(buf.writer(), options, TestMode.execution, 0, 0, "", 80);
    try testing.expectEqual(@as(usize, 0), buf.items().len);
}

test "renderStatusLine (legacy_footer=true) keeps rendering the old ready/version row" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .legacy_footer = true,
        .color_enabled = false,
        .status_provider = @as([]const u8, "mock"),
        .status_model = @as([]const u8, "mock-agent"),
        .status_workspace = @as([]const u8, ""),
        .status_branch = @as([]const u8, ""),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = false,
        .status_show_model = true,
        .status_show_safety = false,
        .status_show_tokens = false,
        .status_show_hint = false,
        .show_scroll_hint = false,
        .app_version = @as([]const u8, "test"),
        .status_identity_provider = null,
        .status_dynamic_provider = null,
        .status_circuit_state = @as([]const u8, ""),
        .status_agent_name = @as([]const u8, ""),
    };
    const TestMode = enum { execution, planning, brainstorm, review };
    try renderStatusLine(buf.writer(), options, TestMode.execution, 0, 0, "", 120);

    try testing.expect(std.mem.indexOf(u8, buf.items(), "ready") != null);
}

test "config-layout-16: a configured statusLine command's output is shown, and the '? for shortcuts' hint only with room" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    // The brand status row: the output takes the details' place, and the
    // hint stays when the row has room for it.
    try renderDefaultFooterLine(buf.writer(), .{
        .status_line_text = @as([]const u8, "hi"),
        .color_enabled = false,
    }, 80);

    try testing.expect(std.mem.startsWith(u8, buf.items(), "hi"));
    try testing.expect(std.mem.endsWith(u8, buf.items(), "? for shortcuts"));

    // No room: the output keeps the row, the hint goes.
    buf.clearRetainingCapacity();
    try renderDefaultFooterLine(buf.writer(), .{
        .status_line_text = @as([]const u8, "a status line as wide as the row"),
        .color_enabled = false,
    }, 40);
    try testing.expect(std.mem.startsWith(u8, buf.items(), "a status line as wide as the row"));
    try testing.expect(std.mem.indexOf(u8, buf.items(), "? for shortcuts") == null);
}

test "config-layout-16: '? for shortcuts' still shows when no statusLine is configured" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    try renderDefaultFooterLine(buf.writer(), .{
        .status_line_text = @as([]const u8, ""),
        .color_enabled = false,
    }, 80);

    try testing.expect(std.mem.indexOf(u8, buf.items(), "? for shortcuts") != null);
}

test "config-layout-16: the context-low warning still outranks a configured statusLine" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const StatusMetrics = @import("repl.zig").StatusMetrics;
    const StatusMetricsProvider = @import("repl.zig").StatusMetricsProvider;
    const Ctx = struct {
        fn get(_: *anyopaque) StatusMetrics {
            return .{ .last_prompt_tokens = 95, .last_budget_input = 100 };
        }
    };
    var dummy: u8 = 0;
    const provider = StatusMetricsProvider{ .ctx = @ptrCast(&dummy), .get = Ctx.get };

    try renderDefaultFooterLine(buf.writer(), .{
        .status_line_text = @as([]const u8, "hi"),
        .color_enabled = false,
        .status_metrics_provider = @as(?StatusMetricsProvider, provider),
        .status_model_context_window = @as(usize, 0),
    }, 80);

    try testing.expect(std.mem.indexOf(u8, buf.items(), "Context low") != null);
}

test "config-layout-16: end to end -- a trusted ~/.zcode/settings.json statusLine command's rendered output reaches the footer" {
    const rt_test = @import("zcode_runtime");
    const status_line_mod = @import("../core/status_line.zig");
    const env_mod = @import("../core/env.zig");
    const test_helpers = @import("../core/test_helpers.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt_test.io, ".zcode");
    try tmp.dir.writeFile(rt_test.io, .{
        .sub_path = ".zcode/settings.json",
        .data = "{\"statusLine\":{\"type\":\"command\",\"command\":\"echo hi\"}}",
    });

    var cfg = (try status_line_mod.readConfig(testing.allocator, cwd)).?;
    defer cfg.deinit(testing.allocator);
    try testing.expectEqualStrings("echo hi", cfg.command);

    const rendered = try status_line_mod.run(testing.allocator, cfg, cwd, cwd, .{
        .cwd = cwd,
        .current_dir = cwd,
        .project_dir = cwd,
    }, 5000);
    defer if (rendered) |r| testing.allocator.free(r);
    try testing.expect(rendered != null);

    var footer_buf = std_io.StringBuilder.init(testing.allocator);
    defer footer_buf.deinit();
    try renderDefaultFooterLine(footer_buf.writer(), .{
        .status_line_text = rendered.?,
        .color_enabled = false,
    }, 80);

    try testing.expect(std.mem.indexOf(u8, footer_buf.items(), "hi") != null);
}

test "assistant transcript block wraps to inner width" {
    var transcript = UiTranscript.init(testing.allocator, 10);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockStartMarker());
    try transcript.appendLine(testing.allocator, "abcdef");
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockEndMarker());

    const options = .{
        .transcript_line_spacing = @as(usize, 0),
    };
    try testing.expectEqual(@as(usize, 5), transcriptVisualRows(&transcript, 4, options));
}

// ── r4-transcript-01/02: reference-style transcript rendering ──

test "renderFullScreen (r4-transcript-01) draws the user turn as one '> text' line, no card" {
    var transcript = UiTranscript.init(testing.allocator, 100);
    defer transcript.deinit(testing.allocator);

    var divider_buf: [96]u8 = undefined;
    try transcript.appendLine(testing.allocator, formatTranscriptDivider(divider_buf[0..], "You"));
    try transcript.appendLine(testing.allocator, transcriptUserBlockStartMarker());
    try transcript.appendLine(testing.allocator, "hello");
    try transcript.appendLine(testing.allocator, transcriptUserBlockEndMarker());

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
        .ui_legacy_transcript = false,
        // Also opt the composer into its own non-legacy look (r4-prompt-01)
        // so its border doesn't contribute a stray BOX_V/BOX_TL of its own
        // to the assertions below -- this test is about the transcript,
        // not the composer.
        .legacy_footer = false,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(buf.writer(), &transcript, false, "", 0, "", TestMode.execution, options);

    const out = buf.items();
    try testing.expect(std.mem.indexOf(u8, out, PROMPT_GLYPH ++ " hello") != null);
    // No card rail (U+2502/U+2503) and no role-name heading.
    try testing.expect(std.mem.indexOf(u8, out, repl_markdown.BOX_V) == null);
    try testing.expect(std.mem.indexOf(u8, out, "\xe2\x94\x83") == null);
    try testing.expect(std.mem.indexOf(u8, out, "You") == null);
}

test "renderFullScreen (r4-transcript-01, legacy) keeps the bordered 'You' card" {
    var transcript = UiTranscript.init(testing.allocator, 100);
    defer transcript.deinit(testing.allocator);

    var divider_buf: [96]u8 = undefined;
    try transcript.appendLine(testing.allocator, formatTranscriptDivider(divider_buf[0..], "You"));
    try transcript.appendLine(testing.allocator, "> hello");

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
        .ui_legacy_transcript = true,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(buf.writer(), &transcript, false, "", 0, "", TestMode.execution, options);

    const out = buf.items();
    try testing.expect(std.mem.indexOf(u8, out, "You") != null);
}

test "renderFullScreen (r4-transcript-02) draws the assistant turn as '<bullet> text', no box" {
    var transcript = UiTranscript.init(testing.allocator, 100);
    defer transcript.deinit(testing.allocator);

    var divider_buf: [96]u8 = undefined;
    try transcript.appendLine(testing.allocator, formatTranscriptDivider(divider_buf[0..], "Assistant"));
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockStartMarker());
    try transcript.appendLine(testing.allocator, "Git status collected. No further tools needed.");
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockEndMarker());

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .prompt_label = @as([]const u8, ">"),
        .app_version = @as([]const u8, "test"),
        .status_provider = @as([]const u8, "test-provider"),
        .status_model = @as([]const u8, "test-model"),
        .status_workspace = @as([]const u8, "/tmp"),
        .status_branch = @as([]const u8, "main"),
        .status_model_context_window = @as(usize, 100_000),
        .status_approval_mode = @as([]const u8, "tiered-auto"),
        .status_sandbox = @as([]const u8, "workspace-write"),
        .status_show_workspace = true,
        .status_show_model = true,
        .status_show_safety = true,
        .status_show_tokens = false,
        .status_show_hint = true,
        .yolo_mode = false,
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .enable_fullscreen = true,
        .enable_alt_screen = false,
        .enable_spinner = false,
        .enable_thinking_summary = false,
        .transcript_max_lines = @as(usize, 20_000),
        .show_scroll_hint = true,
        .bottom_margin_rows = @as(usize, 2),
        .transcript_line_spacing = @as(usize, 1),
        .status_metrics_provider = null,
        .status_identity_provider = null,
        .initial_prompt = null,
        .ui_legacy_transcript = false,
        // See the r4-transcript-01 test above: keep the composer out of
        // its own legacy look so its border glyphs can't contaminate the
        // BOX_TL/BOX_BL absence assertions below.
        .legacy_footer = false,
    };

    const TestMode = enum { execution, planning, brainstorm, review };
    try renderFullScreen(buf.writer(), &transcript, false, "", 0, "", TestMode.execution, options);

    const out = buf.items();
    var expected_buf: [96]u8 = undefined;
    const expected = std.fmt.bufPrint(&expected_buf, "{s} Git status collected. No further tools needed.", .{figures.toolCallGlyph()}) catch unreachable;
    try testing.expect(std.mem.indexOf(u8, out, expected) != null);
    try testing.expect(std.mem.indexOf(u8, out, repl_markdown.BOX_TL) == null);
    try testing.expect(std.mem.indexOf(u8, out, repl_markdown.BOX_BL) == null);
    try testing.expect(std.mem.indexOf(u8, out, "Assistant") == null);
}

test "renderAssistantWrappedLineRows (r4-transcript-02) indents a wrapped continuation by 2 spaces" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .color_enabled = false,
        .ui_legacy_transcript = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
    };
    // cols=9 -> inner width 7 ("cols - 2"): row0 "one two", row1 "three".
    try renderAssistantWrappedLineRows(buf.writer(), "one two three", 9, 0, 2, .{ .in_assistant_block = true }, options);

    const out = buf.items();
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    const first = lines.next() orelse return error.TestUnexpectedResult;
    const second = lines.next() orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.startsWith(u8, first, figures.toolCallGlyph()));
    try testing.expect(std.mem.startsWith(u8, second, "  "));
    try testing.expect(!std.mem.startsWith(u8, second, figures.toolCallGlyph()));
}

test "a reply paints exactly the rows the scroll math counts, none wider than the terminal" {
    var transcript = UiTranscript.init(testing.allocator, 200);
    defer transcript.deinit(testing.allocator);
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockStartMarker());
    try transcript.appendText(testing.allocator, "# Heading one\n\n" ++
        "Some **bold text**, some *italic text*, and `inline code` in a sentence that is long enough to wrap around the edge of a one hundred column terminal for sure.\n\n" ++
        "- first bullet\n  - nested bullet that is long enough to wrap at fifty columns and keep its hanging indent\n\n" ++
        "```python\ndef greet(name):\n    return f\"hello {name}\" + \"a long string that runs past the edge of fifty columns\"\n```\n\n" ++
        "> a block quote line\n\n" ++
        "| Name | Value | Notes |\n|------|-------|-------|\n| alpha | 1 | a note long enough that fifty columns must wrap it inside its cell |\n| beta | 22 | short |\n\n" ++
        "See [the docs](https://example.com/docs) for more.");
    try transcript.appendLine(testing.allocator, transcriptAssistantBlockEndMarker());

    const options = .{
        .color_enabled = false,
        .ui_legacy_transcript = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
        .transcript_line_spacing = @as(usize, 0),
    };
    for ([_]usize{ 50, 100, 200 }) |cols| {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        var decor: TranscriptDecorState = .{};
        var counted: usize = 0;
        for (transcript.lines.items, 0..) |line, idx| {
            const rows = visualRowsForTranscriptLineWithState(line, cols, decor, options);
            counted += rows;
            if (decor.in_assistant_block and !isTranscriptAssistantBlockEnd(line)) {
                try renderAssistantWrappedLineRows(buf.writer(), line, cols, 0, rows, decor, options);
            }
            advanceTranscriptDecorState(line, cols, &decor, options, transcriptLinesAfter(&transcript, idx));
        }
        try testing.expectEqual(counted, transcriptVisualRows(&transcript, cols, options));
        try testing.expectEqual(counted, std.mem.count(u8, buf.items(), "\n"));

        var rows_it = std.mem.splitScalar(u8, buf.items(), '\n');
        while (rows_it.next()) |row| try testing.expect(repl_markdown.displayCells(row) <= cols);
        const out = buf.items();
        // The bullet leads the reply, the table is boxed, the link is not
        // its markdown source, and no row breaks inside a word.
        try testing.expect(std.mem.startsWith(u8, out, figures.toolCallGlyph()));
        try testing.expect(std.mem.startsWith(u8, out[figures.toolCallGlyph().len..], " Heading one\n"));
        try testing.expect(std.mem.indexOf(u8, out, "\xe2\x94\x8c") != null);
        try testing.expect(std.mem.indexOf(u8, out, "\xe2\x94\x94") != null);
        try testing.expect(std.mem.indexOf(u8, out, "[the docs]") == null);
        try testing.expect(std.mem.indexOf(u8, out, "the docs (https://example.com/docs)") != null or cols < 60);
        try testing.expect(std.mem.indexOf(u8, out, "wra\n") == null);
        try testing.expect(std.mem.indexOf(u8, out, "```") == null);
    }
}

/// The transcript rows every kind of line outside a reply makes, for the
/// paint-versus-count tests below.
fn testMixedTranscript(transcript: *UiTranscript) !void {
    const a = testing.allocator;
    const bullet = comptime figures.toolCallGlyph();
    try transcript.appendLine(a, " " ++ figures.CONDENSED_LOGO_ROWS[0] ++ "  zcode v0.12.112+0ce58230 with a version string long enough to wrap");
    try transcript.appendLine(a, "");
    try transcript.appendLine(a, transcriptUserBlockStartMarker());
    try transcript.appendLine(a, "/doctor");
    try transcript.appendLine(a, transcriptUserBlockEndMarker());
    try transcript.appendLine(a, "Doctor");
    try transcript.appendLine(a, "  version            0.12.112");
    try transcript.appendLine(a, "  config             /Users/someone/.zcode/config.toml is a long value that runs past the edge");
    try transcript.appendLine(a, "  a note under the answer that is long enough to wrap at narrow widths and hangs under its own indent");
    try transcript.appendLine(a, "");
    try transcript.appendLine(a, bullet ++ " Bash(git log --oneline --decorate --graph --all with a long tail of arguments that wraps)");
    try transcript.appendLine(a, repl_edit.RESULT_FIRST_PREFIX ++ "first line of output that is long enough to wrap at forty columns for sure");
    try transcript.appendLine(a, repl_edit.RESULT_NEXT_PREFIX ++ "second line of output, also long enough to run past a narrow terminal's edge");
    try transcript.appendLine(a, "");
    try transcript.appendLine(a, figures.FAILED_MARK ++ " API error 400: the request was not accepted as sent because of something long");
    try transcript.appendLine(a, "  " ++ figures.CONNECTOR ++ "  try again; if it keeps failing, /clear starts a fresh conversation");
    try transcript.appendLine(a, "");
    try transcript.appendLine(a, THINKING_HEADER);
    try transcript.appendLine(a, "  The user wants me to think about a long thing that wraps at narrow widths as well.");
    try transcript.appendLine(a, "");
    try transcript.appendLine(a, "zcode: a plain notice line that is long enough to wrap and has no indent at all to hang under");
    try transcript.appendLine(a, "    an indented plain line that is long enough to wrap and should hang under its four spaces");
    try transcript.appendLine(a, "averyveryveryveryveryveryveryveryverylongwordthatnorowcanholdwhole and a tail");
    try transcript.appendLine(a, "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\xe3\x81\xae \xe3\x83\x86\xe3\x82\xad\xe3\x82\xb9\xe3\x83\x88\xe3\x81\xaf \xe5\xb9\x85\xe3\x81\x8c\xe4\xba\x8c\xe3\x81\xa4\xe3\x81\xae \xe3\x82\xbb\xe3\x83\xab\xe3\x82\x92\xe4\xbd\xbf\xe3\x81\x84\xe3\x81\xbe\xe3\x81\x99 \xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\xe3\x81\xae \xe3\x83\x86\xe3\x82\xad\xe3\x82\xb9\xe3\x83\x88");
    try transcript.appendLine(a, "");
    try transcript.appendLine(a, transcriptAssistantBlockStartMarker());
    try transcript.appendText(a, "A reply that is long enough to wrap more than once at forty columns, with a `code span`.");
    try transcript.appendLine(a, transcriptAssistantBlockEndMarker());
}

test "transcript rows outside a reply paint exactly the rows the scroll math counts, at every width" {
    var transcript = UiTranscript.init(testing.allocator, 200);
    defer transcript.deinit(testing.allocator);
    try testMixedTranscript(&transcript);

    repl_markdown.color_on_any_output = true;
    defer repl_markdown.color_on_any_output = false;
    inline for (.{ false, true }) |color| {
        const options = .{
            .color_enabled = color,
            .theme = ui_theme.ThemeName.dark,
            .ui_legacy_transcript = false,
            .highlight_links = true,
            .highlight_paths = true,
            .color_lists = true,
            .highlight_code_blocks = true,
            .transcript_line_spacing = @as(usize, 0),
        };
        for ([_]usize{ 20, 33, 40, 50, 60, 80, 120 }) |cols| {
            var buf = std_io.StringBuilder.init(testing.allocator);
            defer buf.deinit();
            const total = transcriptVisualRows(&transcript, cols, options);
            try paintTranscriptRows(buf.writer(), &transcript, cols, 0, total, options);
            const out = buf.items();
            // As many rows painted as counted, so a scrolled frame paints
            // the rows the scroll offset says it does.
            try testing.expectEqual(total, std.mem.count(u8, out, "\n"));
            // A scrolled window paints exactly the rows the whole paint has
            // at those positions, wherever it starts or ends -- inside a
            // wrapped line included -- so the scroll offset and the screen
            // agree row for row.
            var full_rows: std.ArrayList([]const u8) = .empty;
            defer full_rows.deinit(testing.allocator);
            var full_it = std.mem.splitScalar(u8, out, '\n');
            while (full_it.next()) |row| try full_rows.append(testing.allocator, row);
            var cut: usize = 0;
            while (cut <= total) : (cut += 1) {
                var head = std_io.StringBuilder.init(testing.allocator);
                defer head.deinit();
                try paintTranscriptRows(head.writer(), &transcript, cols, 0, cut, options);
                var tail = std_io.StringBuilder.init(testing.allocator);
                defer tail.deinit();
                try paintTranscriptRows(tail.writer(), &transcript, cols, cut, total, options);
                try testing.expectEqual(cut, std.mem.count(u8, head.items(), "\n"));
                try testing.expectEqual(total - cut, std.mem.count(u8, tail.items(), "\n"));
                var tail_it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, tail.items(), "\n"), '\n');
                var r = cut;
                while (tail_it.next()) |row| : (r += 1) {
                    if (r >= total) break;
                    try testing.expectEqualStrings(full_rows.items[r], row);
                }
            }
            // The row each line starts on (what the inline view paints a
            // block from) only grows, and past the last line it is the total.
            var line_idx: usize = 0;
            var previous_start: usize = 0;
            while (line_idx < transcript.lines.items.len) : (line_idx += 1) {
                const start = transcriptRowOfLine(&transcript, line_idx, cols, options);
                try testing.expect(start >= previous_start);
                try testing.expect(start <= total);
                previous_start = start;
            }
            try testing.expectEqual(total, transcriptRowOfLine(&transcript, transcript.lines.items.len, cols, options));

            var rows_it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
            var plain_buf: [4096]u8 = undefined;
            var hung_rows: usize = 0;
            while (rows_it.next()) |row| {
                const visible = repl_markdown.stripAnsiInto(&plain_buf, row);
                try testing.expect(repl_markdown.displayCells(visible) <= cols);
                // A continuation row of the four-space line, under its indent.
                if (std.mem.startsWith(u8, visible, "    ") and visible.len > 4 and std.ascii.isLower(visible[4])) hung_rows += 1;
            }
            if (cols >= 20 and cols < 80) try testing.expect(hung_rows > 0);
        }
    }
}

test "a plain notice breaks between words, never inside one" {
    const notice = "zcode: a plain notice line that is long enough to wrap and has no indent at all to hang under";
    for ([_]usize{ 12, 20, 33, 40, 50 }) |cols| {
        var transcript = UiTranscript.init(testing.allocator, 10);
        defer transcript.deinit(testing.allocator);
        try transcript.appendLine(testing.allocator, notice);
        const options = .{
            .color_enabled = false,
            .highlight_links = false,
            .highlight_paths = false,
            .color_lists = false,
            .highlight_code_blocks = false,
            .transcript_line_spacing = @as(usize, 0),
        };
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        const total = transcriptVisualRows(&transcript, cols, options);
        try paintTranscriptRows(buf.writer(), &transcript, cols, 0, total, options);
        // The rows joined with a space are the notice again.
        var joined = std_io.StringBuilder.init(testing.allocator);
        defer joined.deinit();
        var rows_it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
        var first = true;
        while (rows_it.next()) |row| {
            if (!first) try joined.writer().writeByte(' ');
            first = false;
            try joined.writer().writeAll(row);
        }
        try testing.expectEqualStrings(notice, joined.items());
    }
}

test "a brand row wider than the terminal keeps its style on every row" {
    repl_markdown.color_on_any_output = true;
    defer repl_markdown.color_on_any_output = false;
    var transcript = UiTranscript.init(testing.allocator, 50);
    defer transcript.deinit(testing.allocator);
    const bullet = comptime figures.toolCallGlyph();
    try transcript.appendLine(testing.allocator, bullet ++ " Bash(ls)");
    try transcript.appendLine(testing.allocator, repl_edit.RESULT_FIRST_PREFIX ++ "first line of output that is long enough to wrap at forty columns");
    const options = .{
        .color_enabled = true,
        .theme = ui_theme.ThemeName.dark,
        .highlight_links = true,
        .highlight_paths = true,
        .color_lists = true,
        .highlight_code_blocks = true,
        .transcript_line_spacing = @as(usize, 0),
    };
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    const total = transcriptVisualRows(&transcript, 40, options);
    try testing.expect(total >= 3);
    try paintTranscriptRows(buf.writer(), &transcript, 40, 0, total, options);
    var rows_it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
    _ = rows_it.next();
    var result_rows: usize = 0;
    while (rows_it.next()) |row| : (result_rows += 1) {
        // Every row of the result is muted, and the rows after the first
        // hang under its text, past the connector.
        try testing.expect(std.mem.indexOf(u8, row, repl_markdown.ANSI_DIM) != null);
        if (result_rows > 0) try testing.expect(std.mem.startsWith(u8, row, "     " ++ repl_markdown.ANSI_DIM));
    }
    try testing.expectEqual(total - 1, result_rows);
}

test "renderUserWrappedLineRows (r4-transcript-01) draws the pointer only on the very first row" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = .{
        .color_enabled = false,
        .ui_legacy_transcript = false,
        .prompt_label = @as([]const u8, ">"),
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
    };
    // cols=9 -> inner width 7: the message wraps at the space, never inside
    // a word: row0 "hello", row1 "world".
    try renderUserWrappedLineRows(buf.writer(), "hello world", 9, 0, 2, options, true);

    const out = buf.items();
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    const first = lines.next() orelse return error.TestUnexpectedResult;
    const second = lines.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(PROMPT_GLYPH ++ " hello", first);
    try testing.expectEqualStrings("  world", second);
}

test "reliability-03: term_restore.reset_sequence turns off every mode enterAltScreen turns on" {
    const term_restore = @import("../core/term_restore.zig");

    // With mouse capture on, so the mouse modes are part of what is checked.
    mouse_capture = true;
    defer mouse_capture = false;
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try enterAltScreen(buf.writer());
    const entered = buf.items();

    // Walk every `ESC [ ? <digits> h` in the enter sequence and require the
    // matching `ESC [ ? <digits> l` in the signal/panic reset string. This is
    // the drift guard: adding a new private mode to enterAltScreen without
    // teaching term_restore to undo it fails here instead of in the user's
    // shell after a `kill -TERM`.
    var checked: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, entered, idx, "\x1b[?")) |start| {
        var end = start + 3;
        while (end < entered.len and std.ascii.isDigit(entered[end])) end += 1;
        if (end >= entered.len or entered[end] != 'h') {
            idx = start + 3;
            continue;
        }
        const digits = entered[start + 3 .. end];
        var needle_buf: [16]u8 = undefined;
        const needle = try std.fmt.bufPrint(&needle_buf, "\x1b[?{s}l", .{digits});
        if (std.mem.indexOf(u8, term_restore.reset_sequence, needle) == null) {
            std.debug.print("mode ?{s}h is enabled but never reset\n", .{digits});
            return error.TestUnexpectedResult;
        }
        checked += 1;
        idx = end;
    }
    // Sanity: the scan actually found modes (2004, 1049, 1000, 1002, 1006).
    try testing.expect(checked >= 5);
}

test "enterAltScreen leaves the mouse to the terminal unless capture is switched on" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    mouse_capture = false;
    try enterAltScreen(buf.writer());
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\x1b[?1000h") == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\x1b[?1002h") == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\x1b[?2004h") != null);

    buf.clearRetainingCapacity();
    mouse_capture = true;
    defer mouse_capture = false;
    try enterAltScreen(buf.writer());
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\x1b[?1000h") != null);
}

/// The painted rows of an overlay rendered with colour off: the text after
/// each clear-line, up to the next escape.
fn testPaintedRows(out: []const u8, rows: *std.array_list.Managed([]const u8)) !void {
    var it = std.mem.splitSequence(u8, out, "\x1b[2K");
    _ = it.next();
    while (it.next()) |chunk| {
        const end = std.mem.indexOfScalar(u8, chunk, 0x1b) orelse chunk.len;
        try rows.append(chunk[0..end]);
    }
}

test "brand menu: aligned muted descriptions, no tags, never wider than the terminal" {
    const rows = [_]repl_footer.Row{
        .{ .kind = .suggestion, .primary = "/add-dir", .secondary = "Add a directory to the workspace scope", .tag = "cmd", .source = .command, .selectable = true },
        .{ .kind = .suggestion, .primary = "/model ", .secondary = "Open model picker (fullscreen)", .tag = "cmd", .source = .command, .selectable = true },
        .{ .kind = .suggestion, .primary = "/x", .tag = "cmd", .source = .command, .selectable = true },
    };
    inline for (.{ @as(usize, 100), @as(usize, 30) }) |cols| {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        const options = .{
            .color_enabled = false,
            .footer_rows = rows[0..],
            .footer_row_selection = @as(?usize, 0),
        };
        try testing.expect(try renderFooterRowsOverlay(buf.writer(), cols, 10, options));

        var painted = std.array_list.Managed([]const u8).init(testing.allocator);
        defer painted.deinit();
        try testPaintedRows(buf.items(), &painted);
        try testing.expectEqual(@as(usize, 3), painted.items.len);
        try testing.expect(std.mem.startsWith(u8, painted.items[0], PROMPT_GLYPH ++ " /add-dir  "));
        // A command that takes arguments reads "/model …".
        try testing.expect(std.mem.startsWith(u8, painted.items[1], "  /model " ++ figures.ELLIPSIS));
        try testing.expectEqualStrings("  /x", painted.items[2]);
        for (painted.items) |row| {
            try testing.expect(footerCells(row) <= cols);
            try testing.expect(std.mem.indexOf(u8, row, "[cmd]") == null);
            try testing.expect(std.mem.indexOf(u8, row, " - ") == null);
        }
        // Both descriptions start in the same column.
        const a = std.mem.indexOf(u8, painted.items[0], "Add").?;
        const b = std.mem.indexOf(u8, painted.items[1], "Open").?;
        try testing.expectEqual(utf8RowBoundary(painted.items[0][0..a], 0, 1000).cells, utf8RowBoundary(painted.items[1][0..b], 0, 1000).cells);
    }
}

test "shortcuts panel: bold title, key/action columns, fewer columns when narrow" {
    inline for (.{ @as(usize, 100), @as(usize, 50) }) |cols| {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        const options = .{
            .color_enabled = false,
            .shortcuts_panel_enabled = true,
            .shortcuts_panel_visible = true,
            .ui_leader_key = @as([]const u8, "ctrl+x"),
        };
        const used = try renderShortcutsPanelOverlay(buf.writer(), cols, 30, options);
        try testing.expect(used > 1);

        var painted = std.array_list.Managed([]const u8).init(testing.allocator);
        defer painted.deinit();
        try testPaintedRows(buf.items(), &painted);
        try testing.expectEqualStrings("  Shortcuts", painted.items[0]);
        try testing.expect(std.mem.indexOf(u8, buf.items(), "ctrl+r") != null);
        try testing.expect(std.mem.indexOf(u8, buf.items(), "search history") != null);
        try testing.expect(std.mem.indexOf(u8, buf.items(), "ctrl+x h") != null);
        for (painted.items) |row| try testing.expect(footerCells(row) <= cols);
        const first = painted.items[1];
        try testing.expect(std.mem.startsWith(u8, first, "  !"));
        if (cols == 100) {
            // Three columns: the first row reaches across to the third.
            try testing.expect(std.mem.indexOf(u8, first, "shift+tab") != null);
            try testing.expect(std.mem.indexOf(u8, first, "ctrl+s") != null);
        } else {
            try testing.expect(std.mem.indexOf(u8, first, "shift+tab") == null);
        }
    }
}

test "composer: shell and memory input take the mode glyph, ordinary input does not" {
    const brand = .{ .legacy_footer = false };
    const legacy = .{ .legacy_footer = true };
    try testing.expectEqual(ComposerInputMode.shell, composerInputMode("!ls", brand));
    try testing.expectEqual(ComposerInputMode.shell, composerInputMode("!", brand));
    try testing.expectEqual(ComposerInputMode.prompt, composerInputMode("!!", brand));
    try testing.expectEqual(ComposerInputMode.memory, composerInputMode("# use tabs", brand));
    try testing.expectEqual(ComposerInputMode.prompt, composerInputMode("fix it", brand));
    try testing.expectEqual(ComposerInputMode.prompt, composerInputMode("!ls", legacy));
    try testing.expectEqual(@as(usize, 2), composerModePrefixLen("! ls", .shell));
    try testing.expectEqual(@as(usize, 1), composerModePrefixLen("!ls", .shell));

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try renderMultiLineInput(buf.writer(), "!", "echo hi", 60, 1, 1, false, .{ .legacy_footer = false, .color_enabled = false });
    try testing.expect(std.mem.indexOf(u8, buf.items(), "! echo hi") != null);
    // "!/bin/ls" is a shell line, not a slash command.
    try testing.expectEqual(InputHighlightKind.plain, classifyInputHighlightByte("! /bin/ls", 2, 1));
}

test "composer: continuation rows hang under the text, and the cursor follows" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try renderMultiLineInput(buf.writer(), ">", "first\nsecond", 60, 1, 2, false, .{ .legacy_footer = false, .color_enabled = false });
    var painted = std.array_list.Managed([]const u8).init(testing.allocator);
    defer painted.deinit();
    try testPaintedRows(buf.items(), &painted);
    try testing.expect(std.mem.startsWith(u8, painted.items[0], PROMPT_GLYPH ++ " first"));
    try testing.expect(std.mem.startsWith(u8, painted.items[1], "  second"));

    // After "b" on the second line: two cells of indent, then "b".
    const pos = computeMultilineCursorPosition(">", "a\nb", 3, 80, 3, false);
    try testing.expectEqual(@as(usize, 1), pos.row);
    try testing.expectEqual(@as(usize, 4), pos.col);
    // The legacy composer keeps its own geometry.
    const legacy_pos = computeMultilineCursorPosition(">", "a\nb", 3, 80, 3, true);
    try testing.expectEqual(@as(usize, 4), legacy_pos.col);
}

test "status line: a status line command's output follows the mode, is cut to the row, and keeps the hint only with room" {
    const out = "\x1b[36m~/projects/guests\x1b[0m \xc2\xb7 main \xc2\xb7 glm-5.3-flash\nsecond line\n";
    const chip = "\xe2\x96\xb8\xe2\x96\xb8 accept edits on";
    const opts = .{ .color_enabled = false, .legacy_footer = false, .status_line_text = @as([]const u8, out), .live_permission_mode = permission_decision.Mode.acceptEdits };
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    // Wide: the mode, the script's first line, plain, and the hint.
    try renderBrandStatusLine(buf.writer(), opts, 100, "");
    try testing.expect(std.mem.startsWith(u8, buf.items(), chip ++ "  \xc2\xb7  ~/projects/guests \xc2\xb7 main \xc2\xb7 glm-5.3-flash"));
    try testing.expect(std.mem.endsWith(u8, buf.items(), "? for shortcuts"));
    try testing.expectEqual(@as(usize, 100), footerCells(buf.items()));
    try testing.expect(std.mem.indexOfScalar(u8, buf.items(), '\n') == null);
    try testing.expect(std.mem.indexOfScalar(u8, buf.items(), 0x1b) == null);

    // Narrow: no room for the hint; the output is cut with an ellipsis and
    // never runs past the row.
    buf.clearRetainingCapacity();
    try renderBrandStatusLine(buf.writer(), opts, 50, "");
    try testing.expect(std.mem.startsWith(u8, buf.items(), chip));
    try testing.expect(std.mem.endsWith(u8, buf.items(), figures.ELLIPSIS));
    try testing.expect(std.mem.indexOf(u8, buf.items(), "shortcuts") == null);
    try testing.expect(footerCells(buf.items()) <= 50);

    // A notice still takes the row over.
    buf.clearRetainingCapacity();
    try renderBrandStatusLine(buf.writer(), .{ .color_enabled = false, .legacy_footer = false, .status_line_text = @as([]const u8, out), .status_notice = @as([]const u8, "press ctrl+c again to exit") }, 100, "");
    try testing.expectEqualStrings("press ctrl+c again to exit", buf.items());
}

test "status line: exit notices, shell and memory modes, and the open shortcuts panel" {
    const cols: usize = 60;
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderBrandStatusLine(buf.writer(), .{ .color_enabled = false, .status_notice = @as([]const u8, "press ctrl+c again to exit") }, cols, "");
        try testing.expectEqualStrings("press ctrl+c again to exit", buf.items());
    }
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        // Shell mode is a `▸▸` chip; the model and the hint stay.
        try renderBrandStatusLine(buf.writer(), .{ .color_enabled = false, .legacy_footer = false, .status_model = @as([]const u8, "m1") }, cols, "!ls");
        try testing.expect(std.mem.startsWith(u8, buf.items(), "\xe2\x96\xb8\xe2\x96\xb8 shell mode  \xc2\xb7  m1"));
        try testing.expect(std.mem.endsWith(u8, buf.items(), "? for shortcuts"));
    }
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderBrandStatusLine(buf.writer(), .{ .color_enabled = false, .legacy_footer = false }, 30, "#note");
        try testing.expect(std.mem.startsWith(u8, buf.items(), "\xe2\x96\xb8\xe2\x96\xb8 memory mode"));
    }
    {
        // A session mode other than execution shows as a chip too.
        const Mode = enum { execution, planning, brainstorm, review };
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderBrandStatusLineWithMode(buf.writer(), .{ .color_enabled = false, .legacy_footer = false }, cols, "", Mode.planning);
        try testing.expect(std.mem.startsWith(u8, buf.items(), "\xe2\x96\xb8\xe2\x96\xb8 planning"));
        buf.clearRetainingCapacity();
        try renderBrandStatusLineWithMode(buf.writer(), .{ .color_enabled = false, .legacy_footer = false }, cols, "", Mode.execution);
        try testing.expect(std.mem.indexOf(u8, buf.items(), "\xe2\x96\xb8") == null);
    }
    {
        var buf = std_io.StringBuilder.init(testing.allocator);
        defer buf.deinit();
        try renderBrandStatusLine(buf.writer(), .{ .color_enabled = false, .shortcuts_panel_visible = true }, cols, "");
        try testing.expect(std.mem.endsWith(u8, buf.items(), "? to close"));
    }
}

test "status line: a failure notice is rose, an ordinary notice muted" {
    const opts = .{ .color_enabled = true };
    const failed = figures.FAILED_MARK ++ " vim exited with code 1  \xc2\xb7  your draft is unchanged";
    try testing.expectEqualStrings(comptime repl_markdown.errorPrefixAnsi(opts), statusOverrideAnsi(opts, failed, "", failed));
    const edited = "edited in vim";
    try testing.expectEqualStrings(repl_markdown.ANSI_DIM, statusOverrideAnsi(opts, edited, "", edited));
    const warning = "context low";
    try testing.expectEqualStrings(comptime repl_markdown.errorPrefixAnsi(opts), statusOverrideAnsi(opts, warning, warning, ""));
    // A custom status line is not a notice, whatever it starts with.
    try testing.expectEqualStrings(repl_markdown.ANSI_DIM, statusOverrideAnsi(opts, failed, "", ""));

    // The notice itself is shown whole.
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try renderBrandStatusLine(buf.writer(), .{ .color_enabled = false, .status_notice = @as([]const u8, failed) }, 80, "");
    try testing.expectEqualStrings(failed, buf.items());
}
