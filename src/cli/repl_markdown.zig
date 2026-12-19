const std = @import("std");
const std_io = @import("../core/std_io.zig");
const ui_theme = @import("../core/ui_theme.zig");
const wcwidth = @import("../core/wcwidth.zig");
const format_mod = @import("../core/format.zig");

pub const ANSI_RESET = "\x1b[0m";
pub const ANSI_BOLD = "\x1b[1m";
pub const ANSI_ITALIC = "\x1b[3m";
pub const ANSI_BOLD_ITALIC = "\x1b[1;3m";
pub const ANSI_DIM = "\x1b[2m";
pub const ANSI_UNDERLINE = "\x1b[4m";
// Dark-palette copies of a few theme roles, for the handful of call sites
// that have no options to resolve a theme from. They hold the brand's dark
// tokens (see `core/ui_theme.zig`); anything that has options should call
// the role accessors below instead so the light, daltonized and 16-colour
// themes apply.
pub const ANSI_BRAND_ACCENT = "\x1b[38;2;95;212;160m"; // #5FD4A0 mint
pub const ANSI_BRAND_ACCENT_BOLD = "\x1b[1;38;2;95;212;160m";
pub const ANSI_BRAND_ACCENT_DIM = "\x1b[38;2;58;128;98m"; // #3A8062 mint-dim, for rules
pub const ANSI_LINK = "\x1b[38;5;75m\x1b[4m"; // sky, links only
pub const ANSI_PATH = "\x1b[38;5;114m"; // leaf
pub const ANSI_LIST = "\x1b[38;2;138;154;165m"; // muted
pub const ANSI_CODE_FENCE = "\x1b[38;2;42;57;66m"; // border
pub const ANSI_CODE_COMMENT = "\x1b[38;2;138;154;165m"; // muted
pub const ANSI_CODE_KEYWORD = "\x1b[38;5;176m"; // orchid, code keywords only
pub const ANSI_CODE_STRING = "\x1b[38;5;114m"; // leaf
pub const ANSI_CODE_NUMBER = "\x1b[38;5;180m"; // sand
pub const ANSI_STATUS_BG = "\x1b[48;2;26;38;46m\x1b[38;2;230;237;241m"; // raised bar, text
pub const ANSI_ERROR_PREFIX = "\x1b[38;2;217;95;114m"; // rose: failure, denial
pub const ANSI_PROMPT = "\x1b[38;2;95;212;160m\x1b[1m"; // mint, bold
pub const ANSI_HEADING_RULE = "\x1b[38;2;42;57;66m"; // border
pub const ANSI_APPROVE_HL = "\x1b[38;2;95;212;160m\x1b[1m"; // mint, bold
pub const ANSI_DENY_HL = "\x1b[38;2;217;95;114m\x1b[1m"; // rose, bold

pub fn themeAnsi(options: anytype, comptime role: ui_theme.Role) []const u8 {
    return ui_theme.ansiForOptions(options, role);
}

pub fn brandAccentAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .brand_accent);
}

pub fn brandAccentBoldAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .brand_accent_bold);
}

pub fn brandAccentDimAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .brand_accent_dim);
}

pub fn linkAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .link);
}

pub fn pathAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .path);
}

pub fn listAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .list);
}

pub fn codeFenceAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .code_fence);
}

pub fn codeCommentAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .code_comment);
}

pub fn codeKeywordAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .code_keyword);
}

pub fn codeStringAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .code_string);
}

pub fn codeNumberAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .code_number);
}

pub fn statusBgAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .status_bg);
}

pub fn errorPrefixAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .error_prefix);
}

pub fn promptAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .prompt);
}

pub fn headingRuleAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .heading_rule);
}

pub fn approveHighlightAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .approve_hl);
}

pub fn denyHighlightAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .deny_hl);
}

pub fn warningAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .warning);
}

/// Inline `code` in prose.
pub fn inlineCodeAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .inline_code);
}

/// Rules and borders that are not the composer: table borders, the quote
/// bar, horizontal rules.
pub fn borderAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .border);
}

pub fn raisedBgAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .raised_bg);
}

pub fn surfaceBgAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .surface_bg);
}

pub fn mutedAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .muted);
}

pub fn decisionAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .decision);
}

pub fn addedAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .added);
}

pub fn removedAnsi(options: anytype) []const u8 {
    return themeAnsi(options, .removed);
}

/// Headings are bold plain text in every theme, never coloured: H1 is also
/// underlined, H3 and below are muted.
pub fn headingAnsi(options: anytype, level: u8) []const u8 {
    _ = options;
    return switch (level) {
        1 => "\x1b[1;4m",
        2 => ANSI_BOLD,
        else => "\x1b[1;2m",
    };
}

// Unicode box-drawing characters for professional borders.
pub const BOX_H = "\xe2\x94\x80"; // horizontal line
pub const BOX_V = "\xe2\x94\x82"; // vertical line
pub const BOX_TL = "\xe2\x95\xad"; // top-left corner
pub const BOX_TR = "\xe2\x95\xae"; // top-right corner
pub const BOX_BL = "\xe2\x95\xb0"; // bottom-left corner
pub const BOX_BR = "\xe2\x95\xaf"; // bottom-right corner
pub const TABLE_MAX_COLUMNS = 12;

pub const CodeLang = enum {
    plain,
    zig,
    go,
    javascript,
    typescript,
    json,
    bash,
    python,
    yaml,
    toml,
};

/// Line-by-line state for `writeStyledLine` callers that cannot look ahead:
/// whether a code block is open, and the column widths of the table being
/// streamed so far.
pub const MarkdownRenderState = struct {
    in_code_block: bool = false,
    code_lang: CodeLang = .plain,
    table_active: bool = false,
    table_col_count: usize = 0,
    table_widths: [TABLE_MAX_COLUMNS]usize = @splat(0),
};

// Use a generic Options type that accepts any struct with the right fields
// This avoids circular dependencies
pub fn shouldUseColor(options: anytype) bool {
    if (!options.color_enabled) return false;
    if (color_on_any_output) return true;
    // The session-wide switch (NO_COLOR, FORCE_COLOR=0, TERM=dumb,
    // `ui_color_enabled = false`), so every surface agrees with the
    // theme roles, which resolve to "" while it is off.
    if (!ui_theme.colorEnabled()) return false;
    // Honour the NO_COLOR informal standard (https://no-color.org).
    // Any non-empty value disables colour, regardless of the
    // --color CLI flag or config, so users relying on NO_COLOR in
    // their shell environment aren't second-guessed.
    if (@import("../core/env.zig").getenv("NO_COLOR")) |v| {
        if (v.len > 0) return false;
    }
    // A dumb terminal cannot show SGR at all.
    if (@import("../core/env.zig").getenv("TERM")) |term| {
        if (std.mem.eql(u8, term, "dumb")) return false;
    }
    return std.c.isatty(std.Io.File.stdout().handle) != 0;
}

/// Tests only: colour whenever the options ask for it, whatever stdout and
/// the environment are, so a test can see what the styled painters paint.
pub var color_on_any_output: bool = false;

/// Copy `src` into `dest` with ANSI escape sequences stripped. Tool
/// output, agent turn text, and task notifications pass through the
/// markdown renderer; any CSI / OSC / Fe-Fs escape embedded in that
/// content would otherwise reach the user's terminal unchanged (the
/// markdown renderer adds its own styling on top, but passes the
/// source bytes through via writer.writeAll). Kept local to this
/// module so repl_markdown stays importable from repl_spinner
/// without a circular dependency on any shared util module.
pub fn stripAnsiInto(dest: []u8, src: []const u8) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < src.len and o < dest.len) {
        const ch = src[i];
        if (ch == 0x1b) {
            i += ansiSkipLength(src[i..]);
            continue;
        }
        // Keep tab and printable bytes; drop other control bytes. Newlines
        // are handled at the caller: writeStyledLine operates on a single
        // line so its input should not contain newlines.
        if (ch == '\t' or (ch >= 0x20 and ch != 0x7f)) {
            dest[o] = ch;
            o += 1;
        }
        i += 1;
    }
    return dest[0..o];
}

fn ansiSkipLength(text: []const u8) usize {
    if (text.len == 0 or text[0] != 0x1b) return 1;
    if (text.len == 1) return 1;

    const second = text[1];
    if (second == '[') {
        var i: usize = 2;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (ch >= 0x40 and ch <= 0x7e) return i + 1;
        }
        return text.len;
    }
    if (second == ']') {
        var i: usize = 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }
    return @min(text.len, @as(usize, 2));
}

/// Render markdown `text` for output that is not the fullscreen transcript
/// (inline mode, one-shot replies, slash-command output). Same look as a reply
/// in the transcript: headings bold, code blocks indented under a muted
/// language label, tables boxed, links as "label (url)". Lines wrap on word
/// boundaries at the terminal width when stdout is a terminal.
pub fn writeStyledText(writer: anytype, text: []const u8, options: anytype) !void {
    const flags = renderFlags(options);
    const width = inlineOutputWidth();
    var state = ReplyBlockState{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    prepareReplyTable(&state, lines, width);
    var layout: ReplyLayout = undefined;
    while (lines.next()) |line| {
        const more = lines.peek() != null;
        layout.build(line, &state, width, flags);
        var r: usize = 0;
        while (r < layout.row_count) : (r += 1) {
            try layout.writeRow(writer, r, options);
            if (r + 1 < layout.row_count or more) try writer.writeByte('\n');
        }
        advanceReplyBlockState(&state, line);
        prepareReplyTable(&state, lines, width);
    }
}

/// Inline mode's live stream: complete lines laid out exactly as the final
/// reply is (`writeStyledText`) -- word-wrapped to the terminal with hanging
/// indents, code and tables boxed -- so the terminal never hard-wraps a row
/// mid-word. `state` carries the reply's state from chunk to chunk. Every
/// line that ends in a newline in `text` ends its rows with one; a last line
/// with none (the stream's end) does not. A table is sized from its rows in
/// `text`, so the caller holds a table back until it has ended
/// (`streamHoldBack`).
///
/// With `gutter`, the reply sits behind the transcript's 2-column gutter: a
/// bold bullet on its first row, two spaces on every other.
pub fn writeStyledChunk(writer: anytype, text: []const u8, options: anytype, state: *ReplyBlockState, gutter: bool) !void {
    const flags = renderFlags(options);
    const full_width = inlineOutputWidth();
    const width = if (gutter and full_width > 4) full_width - 2 else full_width;
    var lines = std.mem.splitScalar(u8, text, '\n');
    prepareReplyTable(state, lines, width);
    var layout: ReplyLayout = undefined;
    while (lines.next()) |line| {
        const last = lines.peek() == null;
        if (last and line.len == 0) break;
        layout.build(line, state, width, flags);
        var r: usize = 0;
        while (r < layout.row_count) : (r += 1) {
            if (gutter) {
                if (!state.body_started and r == 0) {
                    if (flags.color) try writer.writeAll(ANSI_BOLD);
                    try writer.writeAll(@import("../core/figures.zig").toolCallGlyph());
                    if (flags.color) try writer.writeAll(ANSI_RESET);
                    try writer.writeByte(' ');
                } else {
                    try writer.writeAll("  ");
                }
            }
            try layout.writeRow(writer, r, options);
            if (r + 1 < layout.row_count or !last) try writer.writeByte('\n');
        }
        advanceReplyBlockState(state, line);
        prepareReplyTable(state, lines, width);
    }
}

/// How much of `text` (complete lines) the live stream may lay out now: all
/// of it, except a table still arriving at its end, whose column widths
/// depend on rows not streamed yet. `state` is the reply's state before
/// `text`.
pub fn streamHoldBack(text: []const u8, state: *const ReplyBlockState) usize {
    var in_code = state.in_code;
    var run_start: ?usize = null;
    var at: usize = 0;
    while (at < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        const line = std.mem.trimEnd(u8, text[at..nl], "\r");
        if (parseCodeFence(line) != null) {
            in_code = !in_code;
            run_start = null;
        } else if (!in_code and isReplyTableRow(line)) {
            if (run_start == null) run_start = at;
        } else {
            run_start = null;
        }
        at = nl + 1;
    }
    return run_start orelse text.len;
}

/// Style one markdown line without wrapping it, for callers that paint line
/// by line and cannot look ahead (the live stream, transcript rows outside a
/// reply). Always paints exactly one row. A streaming caller advances `state`
/// over a fence before painting it, so a fence seen here with the block open
/// is the opening one; any other caller never passes a fence line.
pub fn writeStyledLine(writer: anytype, line_raw: []const u8, options: anytype, state: *MarkdownRenderState) !void {
    var line_buf: [8 * 1024]u8 = undefined;
    const line = stripAnsiInto(&line_buf, line_raw);
    if (line.len == 0) return;

    const flags = renderFlags(options);
    var rs = ReplyBlockState{};
    if (parseCodeFence(line) != null) {
        // Opening fence: its language label. Closing fence: nothing.
        if (!state.in_code_block) return;
    } else if (state.in_code_block) {
        rs.in_code = true;
        rs.code_lang = state.code_lang;
    } else if (isReplyTableRow(line)) {
        streamTableRow(line, state, &rs);
    } else {
        if (state.table_active) resetTableState(state);
    }

    var layout: ReplyLayout = undefined;
    layout.buildClean(line, &rs, WIDTH_UNBOUNDED, flags);
    if (layout.row_count == 0) return;
    // A streamed table row never carries a top or bottom border, so this is
    // the row itself.
    try layout.writeRow(writer, 0, options);
}

/// Per-line table layout for `writeStyledLine`: column widths grow as wider
/// rows arrive, and no row is first or last, so no row draws an outer border.
fn streamTableRow(line: []const u8, state: *MarkdownRenderState, rs: *ReplyBlockState) void {
    var cells: [TABLE_MAX_COLUMNS][]const u8 = undefined;
    var count: usize = 0;
    _ = parseMarkdownTableRow(line, &cells, &count);
    if (!state.table_active or state.table_col_count != count) {
        resetTableState(state);
        state.table_active = true;
        state.table_col_count = count;
    }
    if (!isMarkdownTableSeparator(cells[0..count])) {
        for (cells[0..count], 0..) |cell, k| {
            state.table_widths[k] = @max(state.table_widths[k], inlineCells(cell));
        }
    }
    var table = ReplyTable{ .active = true, .col_count = @intCast(count), .row = 1, .rows = 3 };
    for (0..count) |k| {
        table.widths[k] = @intCast(@min(@max(state.table_widths[k], 1), std.math.maxInt(u16)));
    }
    rs.table = table;
}

// ── Reply layout ─────────────────────────────────────────────────────────
//
// A reply is markdown source, stored one source line per transcript line.
// Each line is laid out on its own, given what the lines before it opened (a
// code block, a table), into terminal rows: the visible text with the
// markdown syntax taken out, one style byte per text byte, and the rows that
// text wraps into at a given width. Counting a line's rows and painting them
// go through the same layout, so the scroll math and the painted screen
// cannot disagree, and no row is ever wider than the width it was laid out
// for.

/// The most visible text one source line lays out; anything past it is cut.
pub const LAYOUT_TEXT_MAX = 16 * 1024;
/// The most rows one source line lays out into; anything past it is cut.
pub const LAYOUT_ROWS_MAX = 512;
/// Width that means "never wrap" (output that is not a terminal).
pub const WIDTH_UNBOUNDED: usize = 1 << 20;

const LAYOUT_LINKS_MAX = 32;
const LAYOUT_URL_BYTES = 4096;
const TABLE_CELL_ROWS_MAX = 64;
const TABLE_MIN_COLUMN = 3;
const TAB_STOP = 4;
const INLINE_MAX_DEPTH = 6;
/// A rule in output that is not a terminal has no width to fill.
const RULE_CELLS_UNBOUNDED = 48;
const CODE_INDENT = "  ";

const GLYPH_RULE = "\xe2\x94\x80"; // ─
const GLYPH_BAR = "\xe2\x94\x82"; // │
/// A task list's boxes, the same marks the todo checklist uses.
pub const GLYPH_TASK_OPEN = "\xe2\x96\xa1"; // □
pub const GLYPH_TASK_DONE = "\xe2\x9c\x93"; // ✓

/// "[ ] " / "[x] " at the start of a list item's text: whether it is
/// ticked, and how many bytes the box takes (with the space after it).
fn taskItemBox(body: []const u8) ?struct { done: bool, skip: usize } {
    if (body.len < 3 or body[0] != '[' or body[2] != ']') return null;
    const done = switch (body[1]) {
        ' ' => false,
        'x', 'X' => true,
        else => return null,
    };
    if (body.len == 3) return .{ .done = done, .skip = 3 };
    if (body[3] != ' ') return null;
    return .{ .done = done, .skip = 4 };
}
const TABLE_TOP = [3][]const u8{ "\xe2\x94\x8c", "\xe2\x94\xac", "\xe2\x94\x90" }; // ┌ ┬ ┐
const TABLE_MID = [3][]const u8{ "\xe2\x94\x9c", "\xe2\x94\xbc", "\xe2\x94\xa4" }; // ├ ┼ ┤
const TABLE_BOTTOM = [3][]const u8{ "\xe2\x94\x94", "\xe2\x94\xb4", "\xe2\x94\x98" }; // └ ┴ ┘

// One style byte per text byte: five attribute bits, then a three-bit tint
// naming the theme role that colours the byte.
const ATTR_BOLD: u8 = 0x01;
const ATTR_ITALIC: u8 = 0x02;
const ATTR_UNDERLINE: u8 = 0x04;
const ATTR_DIM: u8 = 0x08;
const ATTR_STRIKE: u8 = 0x10;
const ATTR_MASK: u8 = 0x1f;
const TINT_SHIFT = 5;
const TINT_INLINE_CODE: u8 = 1;
const TINT_LINK: u8 = 2;
const TINT_KEYWORD: u8 = 3;
const TINT_STRING: u8 = 4;
const TINT_COMMENT: u8 = 5;
const TINT_BORDER: u8 = 6;
const TINT_PATH: u8 = 7;

fn withTint(style: u8, tint: u8) u8 {
    return (style & ATTR_MASK) | (tint << TINT_SHIFT);
}

/// Which styling a layout records. Styling never changes the text or the
/// rows, so a layout built only to count rows uses `none`.
pub const RenderFlags = struct {
    color: bool = false,
    code: bool = false,
    links: bool = false,
    paths: bool = false,
    lists: bool = false,

    pub const none: RenderFlags = .{};
};

pub fn renderFlags(options: anytype) RenderFlags {
    const color = shouldUseColor(options);
    return .{
        .color = color,
        .code = color and options.highlight_code_blocks,
        .links = color and options.highlight_links,
        .paths = color and options.highlight_paths,
        .lists = color and options.color_lists,
    };
}

/// Terminal width for `writeStyledText`, or `WIDTH_UNBOUNDED` when stdout is
/// not a terminal (a pipe, a file, a test).
fn inlineOutputWidth() usize {
    const handle = std.Io.File.stdout().handle;
    if (std.c.isatty(handle) == 0) return WIDTH_UNBOUNDED;
    var winsize: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const rc = std.posix.system.ioctl(handle, std.posix.T.IOCGWINSZ, @intFromPtr(&winsize));
    if (std.posix.errno(rc) == .SUCCESS and winsize.col > 0) return winsize.col;
    return WIDTH_UNBOUNDED;
}

pub const TableAlign = enum { left, center, right };

/// The layout of the table a reply line belongs to, worked out once from the
/// whole table when its first line comes up (see `prepareReplyTable`).
pub const ReplyTable = struct {
    /// The line this state is for is a row of the table.
    active: bool = false,
    /// Drawn as a box. False when even the narrowest columns cannot fit the
    /// width: the rows are then written out as plain text.
    boxed: bool = true,
    col_count: u8 = 0,
    /// Index of this line within the table, and the table's line count.
    row: u16 = 0,
    rows: u16 = 0,
    /// Lines before the separator row: the header, drawn bold.
    header_rows: u16 = 0,
    /// Column content widths in cells, already fitted to the layout width.
    widths: [TABLE_MAX_COLUMNS]u16 = @splat(0),
    aligns: [TABLE_MAX_COLUMNS]TableAlign = @splat(.left),
};

/// What the lines of a reply before the current one opened.
pub const ReplyBlockState = struct {
    in_code: bool = false,
    code_lang: CodeLang = .plain,
    /// Some earlier line painted a row, so the reply's bullet is placed.
    body_started: bool = false,
    table: ReplyTable = .{},
};

pub const ReplyLineKind = enum {
    hidden,
    fence_open,
    fence_close,
    code,
    table,
    blank,
    heading,
    quote,
    rule,
    list,
    auto_code,
    paragraph,
};

pub fn classifyReplyLine(line: []const u8, state: *const ReplyBlockState) ReplyLineKind {
    if (isLikelyToolWrapperLine(line)) return .hidden;
    if (parseCodeFence(line) != null) return if (state.in_code) .fence_close else .fence_open;
    if (state.in_code) return .code;
    if (state.table.active) return .table;
    const idx = leadingSpaceEnd(line);
    if (idx >= line.len) return .blank;
    if (parseMarkdownHeading(line, idx) != null) return .heading;
    if (parseMarkdownQuote(line, idx) != null) return .quote;
    if (looksLikeHorizontalRule(line[idx..])) return .rule;
    if (parseMarkdownListMarker(line) != null) return .list;
    if (looksLikeStandaloneCodeLine(line)) return .auto_code;
    return .paragraph;
}

fn kindHasRows(kind: ReplyLineKind, line: []const u8) bool {
    return switch (kind) {
        .hidden, .fence_close => false,
        .fence_open => fenceLabel(line).len > 0,
        else => true,
    };
}

/// The language a fence names, for its label row: the first word after the
/// backticks.
fn fenceLabel(line: []const u8) []const u8 {
    const tag = parseCodeFence(line) orelse return "";
    const end = std.mem.findAny(u8, tag, " \t{") orelse tag.len;
    return tag[0..end];
}

fn leadingSpaceEnd(line: []const u8) usize {
    var idx: usize = 0;
    while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
    return idx;
}

/// A line that can be a row of a table: not a fence, heading, quote or rule,
/// and split by pipes into at least two cells.
pub fn isReplyTableRow(line: []const u8) bool {
    if (isLikelyToolWrapperLine(line) or parseCodeFence(line) != null) return false;
    const idx = leadingSpaceEnd(line);
    if (idx >= line.len) return false;
    if (parseMarkdownHeading(line, idx) != null) return false;
    if (parseMarkdownQuote(line, idx) != null) return false;
    if (looksLikeHorizontalRule(line[idx..])) return false;
    var cells: [TABLE_MAX_COLUMNS][]const u8 = undefined;
    var count: usize = 0;
    return parseMarkdownTableRow(line, &cells, &count);
}

/// Copy `src` without terminal escapes and with tabs expanded to spaces, so
/// that every byte left is one the layout can measure. Returns `src` itself
/// when there is nothing to change.
fn cleanLine(dest: []u8, src: []const u8) []const u8 {
    for (src) |b| {
        if (b < 0x20 or b == 0x7f) break;
    } else return src[0..@min(src.len, dest.len)];

    var stripped_buf: [LAYOUT_TEXT_MAX]u8 = undefined;
    const stripped = stripAnsiInto(&stripped_buf, src);
    var o: usize = 0;
    var col: usize = 0;
    for (stripped) |b| {
        if (b == '\t') {
            const spaces = TAB_STOP - (col % TAB_STOP);
            var k: usize = 0;
            while (k < spaces and o < dest.len) : (k += 1) {
                dest[o] = ' ';
                o += 1;
            }
            col += spaces;
            continue;
        }
        if (o >= dest.len) break;
        dest[o] = b;
        o += 1;
        // Columns only matter for the tab stops, which are counted per byte:
        // a tab after wide text lands a cell early, never past the width.
        if ((b & 0xC0) != 0x80) col += 1;
    }
    return dest[0..o];
}

/// Move `state` past `line`, the line it was laid out for.
pub fn advanceReplyBlockState(state: *ReplyBlockState, line_raw: []const u8) void {
    var clean_buf: [LAYOUT_TEXT_MAX]u8 = undefined;
    const line = cleanLine(&clean_buf, line_raw);
    const kind = classifyReplyLine(line, state);
    if (kindHasRows(kind, line)) state.body_started = true;
    switch (kind) {
        .fence_open => {
            state.in_code = true;
            state.code_lang = parseCodeLang(parseCodeFence(line) orelse "");
        },
        .fence_close => {
            state.in_code = false;
            state.code_lang = .plain;
        },
        else => {},
    }
    if (state.table.active) {
        state.table.row += 1;
        if (state.table.row >= state.table.rows) state.table = .{};
    }
}

/// When the next line starts a table, lay the whole table out now: column
/// widths come from the widest cell of every row, fitted to `width`. The
/// first and last rows draw the table's top and bottom borders. `following`
/// is an iterator (by value) whose `next()` yields the lines after the one
/// `state` was just advanced past.
pub fn prepareReplyTable(state: *ReplyBlockState, following: anytype, width: usize) void {
    if (state.in_code or state.table.active) return;
    var it = following;
    var clean_buf: [LAYOUT_TEXT_MAX]u8 = undefined;
    const head = cleanLine(&clean_buf, it.next() orelse return);
    if (!isReplyTableRow(head)) return;

    var table = ReplyTable{ .active = true };
    var natural: [TABLE_MAX_COLUMNS]usize = @splat(0);
    var separator_at: ?usize = null;
    var rows: usize = 0;
    var next_line: ?[]const u8 = head;
    while (next_line) |line| : (next_line = if (it.next()) |raw| cleanLine(&clean_buf, raw) else null) {
        if (rows > 0 and !isReplyTableRow(line)) break;
        var cells: [TABLE_MAX_COLUMNS][]const u8 = undefined;
        var count: usize = 0;
        _ = parseMarkdownTableRow(line, &cells, &count);
        if (isMarkdownTableSeparator(cells[0..count])) {
            if (separator_at == null) {
                separator_at = rows;
                for (cells[0..count], 0..) |cell, k| table.aligns[k] = separatorAlign(cell);
            }
        } else {
            for (cells[0..count], 0..) |cell, k| natural[k] = @max(natural[k], inlineCells(cell));
        }
        table.col_count = @max(table.col_count, @as(u8, @intCast(count)));
        rows += 1;
        if (rows >= std.math.maxInt(u16)) break;
    }
    table.rows = @intCast(rows);
    table.header_rows = @intCast(separator_at orelse 0);
    fitTableWidths(&table, natural, width);
    state.table = table;
}

fn separatorAlign(cell: []const u8) TableAlign {
    const t = std.mem.trim(u8, cell, " \t");
    if (t.len == 0) return .left;
    const left = t[0] == ':';
    const right = t[t.len - 1] == ':';
    if (left and right) return .center;
    if (right) return .right;
    return .left;
}

/// Natural column widths when the table fits; otherwise the narrow columns
/// keep their width and the wide ones share what is left. A table that
/// cannot give every column a few cells is written out as plain rows.
fn fitTableWidths(table: *ReplyTable, natural_in: [TABLE_MAX_COLUMNS]usize, width: usize) void {
    const n: usize = table.col_count;
    if (n == 0) {
        table.boxed = false;
        return;
    }
    var natural = natural_in;
    var sum: usize = 0;
    for (natural[0..n]) |*w| {
        w.* = @max(w.*, 1);
        sum += w.*;
    }
    const overhead = 3 * n + 1;
    var fitted: [TABLE_MAX_COLUMNS]usize = natural;
    if (overhead + sum > width) {
        if (width < overhead + n * TABLE_MIN_COLUMN) {
            table.boxed = false;
            return;
        }
        var avail = width - overhead;
        var done: [TABLE_MAX_COLUMNS]bool = @splat(false);
        var left = n;
        while (left > 0) {
            const share = avail / left;
            var placed = false;
            for (0..n) |k| {
                if (done[k] or natural[k] > share) continue;
                fitted[k] = natural[k];
                avail -= natural[k];
                done[k] = true;
                left -= 1;
                placed = true;
            }
            if (placed) continue;
            // Every column left is wider than its share: split what is left.
            var extra = avail - share * left;
            for (0..n) |k| {
                if (done[k]) continue;
                fitted[k] = share + @as(usize, if (extra > 0) 1 else 0);
                if (extra > 0) extra -= 1;
                done[k] = true;
            }
            left = 0;
        }
    }
    for (0..n) |k| table.widths[k] = @intCast(@min(fitted[k], std.math.maxInt(u16)));
}

/// Cells `text` takes once its inline markdown is rendered.
fn inlineCells(text: []const u8) usize {
    var scratch: StyledBuf(2048) = .{};
    buildInline(&scratch, null, text, 0, .none, 0);
    return displayCells(scratch.text[0..scratch.len]);
}

/// Rows `line` lays out into at `width`, given what the reply's earlier lines
/// opened. Zero for a line that paints nothing (a closing fence, a fence
/// without a language, a hidden tool wrapper).
pub fn replyLineRowCount(line: []const u8, state: *const ReplyBlockState, width: usize) usize {
    // Fast path for the common line: rendering a paragraph or a heading only
    // ever removes markup, so one that fits as source fits as one row. The
    // scroll math counts every line of the transcript several times a frame.
    if (std.mem.findScalar(u8, line, '\t') == null and std.mem.findScalar(u8, line, 0x1b) == null) {
        switch (classifyReplyLine(line, state)) {
            .blank => return 1,
            .paragraph, .heading => if (displayCells(line) <= width) return 1,
            else => {},
        }
    }
    var layout: ReplyLayout = undefined;
    layout.build(line, state, width, .none);
    return layout.row_count;
}

const Span = struct {
    start: u16 = 0,
    end: u16 = 0,

    fn of(start: usize, end: usize) Span {
        return .{ .start = @intCast(start), .end = @intCast(end) };
    }
};

fn StyledBuf(comptime cap: usize) type {
    return struct {
        text: [cap]u8 = undefined,
        style: [cap]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        /// Append `bytes` in `style`, cutting at the capacity but never in
        /// the middle of a UTF-8 sequence.
        fn put(self: *Self, bytes: []const u8, style: u8) void {
            var n = @min(bytes.len, cap - self.len);
            if (n < bytes.len) {
                while (n > 0 and (bytes[n] & 0xC0) == 0x80) n -= 1;
            }
            @memcpy(self.text[self.len..][0..n], bytes[0..n]);
            @memset(self.style[self.len..][0..n], style);
            self.len += n;
        }

        fn putRepeat(self: *Self, bytes: []const u8, count: usize, style: u8) void {
            var k: usize = 0;
            while (k < count and cap - self.len >= bytes.len) : (k += 1) self.put(bytes, style);
        }

        /// Append a copy of an earlier part of this buffer, styles and all.
        fn putCopy(self: *Self, span: Span) void {
            const n = @min(@as(usize, span.end - span.start), cap - self.len);
            var k: usize = 0;
            while (k < n) : (k += 1) {
                self.text[self.len + k] = self.text[span.start + k];
                self.style[self.len + k] = self.style[span.start + k];
            }
            self.len += n;
        }
    };
}

const LinkSpan = struct {
    start: u16,
    end: u16,
    url_start: u16,
    url_end: u16,
};

/// Hyperlink targets for the parts of the text that are links.
const LinkTable = struct {
    spans: [LAYOUT_LINKS_MAX]LinkSpan = undefined,
    count: usize = 0,
    urls: [LAYOUT_URL_BYTES]u8 = undefined,
    urls_len: usize = 0,

    fn add(self: *LinkTable, start: usize, end: usize, url: []const u8) void {
        if (self.count >= LAYOUT_LINKS_MAX or end <= start) return;
        if (url.len == 0 or url.len > self.urls.len - self.urls_len) return;
        @memcpy(self.urls[self.urls_len..][0..url.len], url);
        self.spans[self.count] = .{
            .start = @intCast(start),
            .end = @intCast(end),
            .url_start = @intCast(self.urls_len),
            .url_end = @intCast(self.urls_len + url.len),
        };
        self.urls_len += url.len;
        self.count += 1;
    }

    /// Index of the link covering `pos`, or `NONE`.
    fn at(self: *const LinkTable, pos: usize) usize {
        for (self.spans[0..self.count], 0..) |span, k| {
            if (pos >= span.start and pos < span.end) return k;
        }
        return NONE;
    }

    const NONE = std.math.maxInt(usize);
};

const Glyph = struct { len: usize, cells: usize };

fn glyphAt(text: []const u8, i: usize) Glyph {
    const b = text[i];
    if (b < 0x80) return .{ .len = 1, .cells = 1 };
    const seq: usize = std.unicode.utf8ByteSequenceLength(b) catch return .{ .len = 1, .cells = 1 };
    if (i + seq > text.len) return .{ .len = 1, .cells = 1 };
    const cp = std.unicode.utf8Decode(text[i .. i + seq]) catch return .{ .len = 1, .cells = 1 };
    return .{ .len = seq, .cells = codepointCells(cp) };
}

/// Cells a codepoint takes. `wcwidth` counts every symbol and dingbat as
/// wide; terminals draw only the ones that default to emoji presentation that
/// way, and a table padded for the wrong width loses its right border.
fn codepointCells(cp: u21) usize {
    if ((cp >= 0x2600 and cp <= 0x27BF) or (cp >= 0x2300 and cp <= 0x2BFF)) {
        return if (isEmojiPresentation(cp)) 2 else 1;
    }
    return wcwidth.codepointWidth(cp);
}

fn isEmojiPresentation(cp: u21) bool {
    return switch (cp) {
        0x231A...0x231B, 0x23E9...0x23EC, 0x23F0, 0x23F3, 0x25FD...0x25FE => true,
        0x2614...0x2615, 0x2648...0x2653, 0x267F, 0x2693, 0x26A1, 0x26AA...0x26AB => true,
        0x26BD...0x26BE, 0x26C4...0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2...0x26F3 => true,
        0x26F5, 0x26FA, 0x26FD, 0x2705, 0x270A...0x270B, 0x2728, 0x274C, 0x274E => true,
        0x2753...0x2755, 0x2757, 0x2795...0x2797, 0x27B0, 0x27BF => true,
        0x2B1B...0x2B1C, 0x2B50, 0x2B55 => true,
        else => false,
    };
}

/// Terminal cells `text` takes.
pub fn displayCells(text: []const u8) usize {
    var cells: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const g = glyphAt(text, i);
        cells += g.cells;
        i += g.len;
    }
    return cells;
}

const RowCut = struct { end: usize, next: usize };

/// Where the row that starts at `start` ends: the last word boundary that
/// fits `avail` cells (`word`), or the last glyph that fits (code, and any
/// word longer than the row).
fn cutRow(text: []const u8, start: usize, end: usize, avail: usize, word: bool) RowCut {
    var i = start;
    var used: usize = 0;
    var space: ?usize = null;
    while (i < end) {
        const g = glyphAt(text[0..end], i);
        if (text[i] == ' ' and i > start) space = i;
        if (used + g.cells > avail) break;
        used += g.cells;
        i += g.len;
    }
    if (i >= end) return .{ .end = if (word) trimSpacesEnd(text, start, end) else end, .next = end };
    if (word) {
        if (text[i] == ' ') return .{ .end = trimSpacesEnd(text, start, i), .next = i + 1 };
        if (space) |s| return .{ .end = trimSpacesEnd(text, start, s), .next = s + 1 };
    }
    if (i == start) {
        // A glyph wider than the whole row: it goes on a row of its own.
        const g = glyphAt(text[0..end], start);
        return .{ .end = start + g.len, .next = start + g.len };
    }
    return .{ .end = i, .next = i };
}

fn trimSpacesEnd(text: []const u8, start: usize, end: usize) usize {
    var e = end;
    while (e > start and text[e - 1] == ' ') e -= 1;
    return e;
}

/// Split `body` into rows of at most `first_avail` cells (the first row) and
/// `rest_avail` cells (every row after it). Always at least one row.
fn wrapSpan(text: []const u8, body: Span, first_avail: usize, rest_avail: usize, word: bool, out: []Span) usize {
    if (out.len == 0) return 0;
    var count: usize = 0;
    var pos: usize = body.start;
    const end: usize = body.end;
    while (pos < end and count < out.len) {
        if (count > 0 and word) {
            while (pos < end and text[pos] == ' ') pos += 1;
            if (pos >= end) break;
        }
        const cut = cutRow(text, pos, end, @max(if (count == 0) first_avail else rest_avail, 1), word);
        out[count] = Span.of(pos, cut.end);
        count += 1;
        pos = cut.next;
    }
    if (count == 0) {
        out[0] = Span.of(body.start, body.start);
        count = 1;
    }
    return count;
}

/// One source line of a reply, laid out into rows. Build it with `build`,
/// then paint any row with `writeRow`.
pub const ReplyLayout = struct {
    buf: StyledBuf(LAYOUT_TEXT_MAX),
    links: LinkTable,
    rows: [LAYOUT_ROWS_MAX]Row,
    row_count: usize,
    flags: RenderFlags,

    const Row = struct { prefix: Span, body: Span };

    pub fn build(self: *ReplyLayout, line_raw: []const u8, state: *const ReplyBlockState, width: usize, flags: RenderFlags) void {
        var clean_buf: [LAYOUT_TEXT_MAX]u8 = undefined;
        self.buildClean(cleanLine(&clean_buf, line_raw), state, width, flags);
    }

    fn buildClean(self: *ReplyLayout, line: []const u8, state: *const ReplyBlockState, width_in: usize, flags: RenderFlags) void {
        self.buf.len = 0;
        self.links.count = 0;
        self.links.urls_len = 0;
        self.row_count = 0;
        self.flags = flags;
        const width = @max(width_in, 1);
        const muted: u8 = if (flags.color) ATTR_DIM else 0;

        switch (classifyReplyLine(line, state)) {
            .hidden, .fence_close => {},
            .fence_open => {
                const label = fenceLabel(line);
                if (label.len == 0) return;
                const start = self.buf.len;
                self.buf.put(label, muted);
                self.wrapRows(.{}, .{}, Span.of(start, self.buf.len), width, false);
            },
            .code => self.codeRows(line, state.code_lang, CODE_INDENT, width, flags),
            .auto_code => self.codeRows(line, detectStandaloneCodeLang(line), "", width, flags),
            .table => self.tableRows(line, &state.table, width, flags),
            .blank => self.addRow(.{}, .{}),
            .heading => {
                const idx = leadingSpaceEnd(line);
                const heading = parseMarkdownHeading(line, idx).?;
                const indent = self.putIndent(idx);
                const style: u8 = switch (heading.level) {
                    1 => ATTR_BOLD | ATTR_UNDERLINE,
                    2 => ATTR_BOLD,
                    else => ATTR_BOLD | ATTR_DIM,
                };
                const start = self.buf.len;
                buildInline(&self.buf, &self.links, headingText(line[heading.text_start..]), style, flags, 0);
                self.wrapRows(indent, indent, Span.of(start, self.buf.len), width, true);
            },
            .quote => {
                const idx = leadingSpaceEnd(line);
                const bar_style: u8 = if (flags.color) withTint(0, TINT_BORDER) else 0;
                const prefix_start = self.buf.len;
                self.buf.putRepeat(" ", idx, 0);
                var pos = idx;
                while (pos < line.len and line[pos] == '>') {
                    self.buf.put(GLYPH_BAR ++ " ", bar_style);
                    pos += 1;
                    if (pos < line.len and line[pos] == ' ') pos += 1;
                }
                const prefix = Span.of(prefix_start, self.buf.len);
                const start = self.buf.len;
                buildInline(&self.buf, &self.links, line[pos..], ATTR_ITALIC, flags, 0);
                self.wrapRows(prefix, prefix, Span.of(start, self.buf.len), width, true);
            },
            .rule => {
                const idx = leadingSpaceEnd(line);
                const indent = self.putIndent(idx);
                // With no width to fill, the rule is as long as its source.
                const room = if (width >= WIDTH_UNBOUNDED)
                    std.math.clamp(line.len - idx, 3, RULE_CELLS_UNBOUNDED)
                else
                    width -| idx;
                const start = self.buf.len;
                self.buf.putRepeat(GLYPH_RULE, @max(room, 1), if (flags.color) withTint(0, TINT_BORDER) else 0);
                self.addRow(indent, Span.of(start, self.buf.len));
            },
            .list => {
                const info = parseMarkdownListMarker(line).?;
                const prefix_start = self.buf.len;
                self.buf.putRepeat(" ", info.normalized_indent, 0);
                const marker = line[info.marker_start..info.marker_end];
                const ordered = std.ascii.isDigit(marker[0]);
                // A GFM task item ("- [ ] text", "- [x] text") shows a box
                // in place of the bullet: open, or ticked.
                const body_raw = if (info.body_start < line.len) line[info.body_start..] else "";
                const task = if (ordered) null else taskItemBox(body_raw);
                const glyph = if (task) |t| (if (t.done) GLYPH_TASK_DONE else GLYPH_TASK_OPEN) else if (ordered) marker else "-";
                self.buf.put(glyph, if (flags.lists) ATTR_DIM else 0);
                self.buf.put(" ", 0);
                const first = Span.of(prefix_start, self.buf.len);
                const hang_start = self.buf.len;
                self.buf.putRepeat(" ", displayCells(self.buf.text[first.start..first.end]), 0);
                const hang = Span.of(hang_start, self.buf.len);
                const start = self.buf.len;
                const body = if (task) |t| body_raw[t.skip..] else body_raw;
                if (body.len > 0) {
                    buildInline(&self.buf, &self.links, body, 0, flags, 0);
                }
                self.wrapRows(first, hang, Span.of(start, self.buf.len), width, true);
            },
            .paragraph => {
                const idx = leadingSpaceEnd(line);
                const indent = self.putIndent(idx);
                const start = self.buf.len;
                buildInline(&self.buf, &self.links, line[idx..], 0, flags, 0);
                self.wrapRows(indent, indent, Span.of(start, self.buf.len), width, true);
            },
        }
    }

    fn putIndent(self: *ReplyLayout, cells: usize) Span {
        const start = self.buf.len;
        self.buf.putRepeat(" ", cells, 0);
        return Span.of(start, self.buf.len);
    }

    fn addRow(self: *ReplyLayout, prefix: Span, body: Span) void {
        if (self.row_count >= LAYOUT_ROWS_MAX) return;
        self.rows[self.row_count] = .{ .prefix = prefix, .body = body };
        self.row_count += 1;
    }

    fn spanCells(self: *const ReplyLayout, span: Span) usize {
        return displayCells(self.buf.text[span.start..span.end]);
    }

    /// Wrap `body` to `width`, with `first_prefix` in front of the first row
    /// and `rest_prefix` (the hanging indent) in front of every other one. A
    /// prefix that leaves no room for text is dropped.
    fn wrapRows(self: *ReplyLayout, first_prefix_in: Span, rest_prefix_in: Span, body: Span, width: usize, word: bool) void {
        var first_prefix = first_prefix_in;
        var rest_prefix = rest_prefix_in;
        if (self.spanCells(first_prefix) >= width) first_prefix = .{};
        if (self.spanCells(rest_prefix) >= width) rest_prefix = .{};
        const room = LAYOUT_ROWS_MAX - self.row_count;
        if (room == 0) return;
        var spans: [LAYOUT_ROWS_MAX]Span = undefined;
        const count = wrapSpan(
            self.buf.text[0..self.buf.len],
            body,
            width - self.spanCells(first_prefix),
            width - self.spanCells(rest_prefix),
            word,
            spans[0..room],
        );
        for (spans[0..count], 0..) |span, r| self.addRow(if (r == 0) first_prefix else rest_prefix, span);
    }

    fn codeRows(self: *ReplyLayout, line: []const u8, lang: CodeLang, indent: []const u8, width: usize, flags: RenderFlags) void {
        const prefix_start = self.buf.len;
        self.buf.put(indent, 0);
        const prefix = Span.of(prefix_start, self.buf.len);
        const start = self.buf.len;
        buildCode(&self.buf, line, lang, flags);
        self.wrapRows(prefix, prefix, Span.of(start, self.buf.len), width, false);
    }

    fn tableRows(self: *ReplyLayout, line: []const u8, table: *const ReplyTable, width: usize, flags: RenderFlags) void {
        var cells: [TABLE_MAX_COLUMNS][]const u8 = undefined;
        var count: usize = 0;
        _ = parseMarkdownTableRow(line, &cells, &count);
        const separator = isMarkdownTableSeparator(cells[0..count]);
        const first = table.row == 0;
        const last = table.row + 1 >= table.rows;
        const border: u8 = if (flags.color) withTint(0, TINT_BORDER) else 0;
        const header = table.row < table.header_rows;

        if (!table.boxed) {
            // Too narrow for a box: a rule for the separator, and each row as
            // its cells split by a bar.
            const start = self.buf.len;
            if (separator) {
                const room = if (width >= WIDTH_UNBOUNDED) RULE_CELLS_UNBOUNDED else width;
                self.buf.putRepeat(GLYPH_RULE, room, border);
                self.addRow(.{}, Span.of(start, self.buf.len));
                return;
            }
            for (cells[0..count], 0..) |cell, k| {
                if (k > 0) self.buf.put(" " ++ GLYPH_BAR ++ " ", border);
                buildInline(&self.buf, &self.links, cell, if (header) ATTR_BOLD else 0, flags, 0);
            }
            self.wrapRows(.{}, .{}, Span.of(start, self.buf.len), width, true);
            return;
        }

        if (separator) {
            self.tableBorder(table, if (first) TABLE_TOP else if (last) TABLE_BOTTOM else TABLE_MID, border);
            return;
        }
        if (first) self.tableBorder(table, TABLE_TOP, border);
        self.tableCells(table, cells[0..count], header, border, flags);
        if (last) self.tableBorder(table, TABLE_BOTTOM, border);
    }

    fn tableBorder(self: *ReplyLayout, table: *const ReplyTable, glyphs: [3][]const u8, border: u8) void {
        const start = self.buf.len;
        self.buf.put(glyphs[0], border);
        for (0..table.col_count) |k| {
            self.buf.putRepeat(GLYPH_RULE, @as(usize, table.widths[k]) + 2, border);
            self.buf.put(if (k + 1 < table.col_count) glyphs[1] else glyphs[2], border);
        }
        self.addRow(.{}, Span.of(start, self.buf.len));
    }

    fn tableCells(self: *ReplyLayout, table: *const ReplyTable, cells: []const []const u8, header: bool, border: u8, flags: RenderFlags) void {
        const n: usize = table.col_count;
        var cell_rows: [TABLE_MAX_COLUMNS][TABLE_CELL_ROWS_MAX]Span = undefined;
        var cell_row_count: [TABLE_MAX_COLUMNS]usize = @splat(0);
        var height: usize = 1;
        for (0..n) |k| {
            const start = self.buf.len;
            if (k < cells.len) buildInline(&self.buf, null, cells[k], if (header) ATTR_BOLD else 0, flags, 0);
            const w: usize = table.widths[k];
            cell_row_count[k] = wrapSpan(self.buf.text[0..self.buf.len], Span.of(start, self.buf.len), w, w, true, &cell_rows[k]);
            height = @max(height, cell_row_count[k]);
        }
        var v: usize = 0;
        while (v < height and self.row_count < LAYOUT_ROWS_MAX) : (v += 1) {
            const start = self.buf.len;
            for (0..n) |k| {
                self.buf.put(GLYPH_BAR ++ " ", border);
                const seg: Span = if (v < cell_row_count[k]) cell_rows[k][v] else .{};
                const pad = @as(usize, table.widths[k]) -| self.spanCells(seg);
                const before: usize = switch (table.aligns[k]) {
                    .left => 0,
                    .right => pad,
                    .center => pad / 2,
                };
                self.buf.putRepeat(" ", before, 0);
                self.buf.putCopy(seg);
                self.buf.putRepeat(" ", pad - before + 1, 0);
            }
            self.buf.put(GLYPH_BAR, border);
            self.addRow(.{}, Span.of(start, self.buf.len));
        }
    }

    /// Paint row `r`: its prefix, then its text, each style run in the
    /// theme's colours, ending with every attribute reset.
    pub fn writeRow(self: *const ReplyLayout, writer: anytype, r: usize, options: anytype) !void {
        const row = self.rows[r];
        try self.paint(writer, row.prefix, options);
        try self.paint(writer, row.body, options);
    }

    fn paint(self: *const ReplyLayout, writer: anytype, span: Span, options: anytype) !void {
        const start: usize = span.start;
        const end: usize = span.end;
        if (start >= end) return;
        const text = self.buf.text[0..self.buf.len];
        if (!self.flags.color) return writer.writeAll(text[start..end]);

        const style = self.buf.style[0..self.buf.len];
        const hyperlinks = self.links.count > 0 and format_mod.supportsOsc8Hyperlinks();
        var current: u8 = 0;
        var open_link: usize = LinkTable.NONE;
        var i = start;
        while (i < end) {
            const link = if (hyperlinks) self.links.at(i) else LinkTable.NONE;
            if (link != open_link) {
                if (open_link != LinkTable.NONE) try writer.writeAll(format_mod.OSC8_LINK_END);
                if (link != LinkTable.NONE) {
                    const s = self.links.spans[link];
                    try writer.writeAll(format_mod.OSC8_LINK_START);
                    try writer.writeAll(self.links.urls[s.url_start..s.url_end]);
                    try writer.writeAll(format_mod.OSC8_LINK_BEL);
                }
                open_link = link;
            }
            if (style[i] != current) {
                if (current != 0) try writer.writeAll(ANSI_RESET);
                current = style[i];
                if (current != 0) try writeStyleAnsi(writer, current, options);
            }
            var j = i + 1;
            while (j < end and style[j] == current and (!hyperlinks or self.links.at(j) == open_link)) j += 1;
            try writer.writeAll(text[i..j]);
            i = j;
        }
        if (current != 0) try writer.writeAll(ANSI_RESET);
        if (open_link != LinkTable.NONE) try writer.writeAll(format_mod.OSC8_LINK_END);
    }
};

fn writeStyleAnsi(writer: anytype, style: u8, options: anytype) !void {
    switch (style >> TINT_SHIFT) {
        TINT_INLINE_CODE => try writer.writeAll(inlineCodeAnsi(options)),
        TINT_LINK => try writer.writeAll(linkAnsi(options)),
        TINT_KEYWORD => try writer.writeAll(codeKeywordAnsi(options)),
        TINT_STRING => try writer.writeAll(codeStringAnsi(options)),
        TINT_COMMENT => try writer.writeAll(codeCommentAnsi(options)),
        TINT_BORDER => try writer.writeAll(borderAnsi(options)),
        TINT_PATH => try writer.writeAll(pathAnsi(options)),
        else => {},
    }
    if ((style & ATTR_BOLD) != 0) try writer.writeAll(ANSI_BOLD);
    if ((style & ATTR_DIM) != 0) try writer.writeAll(ANSI_DIM);
    if ((style & ATTR_ITALIC) != 0) try writer.writeAll(ANSI_ITALIC);
    if ((style & ATTR_UNDERLINE) != 0) try writer.writeAll(ANSI_UNDERLINE);
    if ((style & ATTR_STRIKE) != 0) try writer.writeAll("\x1b[9m");
}

/// A heading's text without an ATX closing sequence ("## Title ##").
fn headingText(text: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, " ");
    const without = std.mem.trimEnd(u8, trimmed, "#");
    if (without.len == trimmed.len) return trimmed;
    if (without.len == 0) return "";
    if (without[without.len - 1] != ' ') return trimmed;
    return std.mem.trimEnd(u8, without, " ");
}

/// Append `text` with its inline markdown rendered: emphasis as attributes,
/// code spans in the inline-code role, links as their label followed by the
/// muted URL in parentheses, bare URLs and paths tinted. `base` is the style
/// of the text around it (a heading, a header cell, a quote).
fn buildInline(buf: anytype, links: ?*LinkTable, text: []const u8, base: u8, flags: RenderFlags, depth: u8) void {
    if (depth > INLINE_MAX_DEPTH) return buf.put(text, base);
    var i: usize = 0;
    var plain_start: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\\' and i + 1 < text.len and isMarkdownEscapeTarget(text[i + 1])) {
            buildPlain(buf, links, text[plain_start..i], base, flags);
            buf.put(text[i + 1 .. i + 2], base);
            i += 2;
            plain_start = i;
            continue;
        }

        if (c == '`') {
            if (parseCodeSpan(text, i)) |span| {
                buildPlain(buf, links, text[plain_start..i], base, flags);
                buf.put(span.inner, if (flags.code) withTint(base, TINT_INLINE_CODE) else base);
                i = span.next;
                plain_start = i;
                continue;
            }
            // An unmatched run of backticks is literal: skip all of it, so
            // a later backtick does not pair with part of it.
            while (i < text.len and text[i] == '`') i += 1;
            continue;
        }

        if (c == '[' or (c == '!' and i + 1 < text.len and text[i + 1] == '[')) {
            if (parseInlineLink(text, if (c == '!') i + 1 else i)) |link| {
                buildPlain(buf, links, text[plain_start..i], base, flags);
                const label = if (link.label.len > 0) link.label else link.url;
                const label_start = buf.len;
                buildInline(buf, null, label, if (flags.links) withTint(base, TINT_LINK) else base, flags, depth + 1);
                if (links) |table| table.add(label_start, buf.len, link.url);
                if (link.url.len > 0 and !std.mem.eql(u8, link.url, label)) {
                    const muted: u8 = if (flags.color) ATTR_DIM else 0;
                    buf.put(" (", muted);
                    buf.put(link.url, muted);
                    buf.put(")", muted);
                }
                i = link.next;
                plain_start = i;
                continue;
            }
        }

        if (c == '<') {
            if (std.mem.findScalarPos(u8, text, i + 1, '>')) |close| {
                const inner = text[i + 1 .. close];
                if (looksLikeLink(inner) and std.mem.findAny(u8, inner, " \t<") == null) {
                    buildPlain(buf, links, text[plain_start..i], base, flags);
                    const start = buf.len;
                    buf.put(inner, if (flags.links) withTint(base, TINT_LINK) else base);
                    if (links) |table| table.add(start, buf.len, inner);
                    i = close + 1;
                    plain_start = i;
                    continue;
                }
            }
        }

        if (i + 3 <= text.len and (std.mem.eql(u8, text[i .. i + 3], "***") or std.mem.eql(u8, text[i .. i + 3], "___"))) {
            if (findClosingDelimiter(text, i + 3, text[i .. i + 3])) |end| {
                if (end > i + 3) {
                    buildPlain(buf, links, text[plain_start..i], base, flags);
                    buildInline(buf, links, text[i + 3 .. end], base | ATTR_BOLD | ATTR_ITALIC, flags, depth + 1);
                    i = end + 3;
                    plain_start = i;
                    continue;
                }
            }
        }

        if (i + 2 <= text.len and (std.mem.eql(u8, text[i .. i + 2], "**") or std.mem.eql(u8, text[i .. i + 2], "__"))) {
            if (findClosingDelimiter(text, i + 2, text[i .. i + 2])) |end| {
                if (end > i + 2) {
                    buildPlain(buf, links, text[plain_start..i], base, flags);
                    buildInline(buf, links, text[i + 2 .. end], base | ATTR_BOLD, flags, depth + 1);
                    i = end + 2;
                    plain_start = i;
                    continue;
                }
            }
        }

        if (i + 2 <= text.len and std.mem.eql(u8, text[i .. i + 2], "~~")) {
            if (findClosingDelimiter(text, i + 2, "~~")) |end| {
                if (end > i + 2) {
                    buildPlain(buf, links, text[plain_start..i], base, flags);
                    buildInline(buf, links, text[i + 2 .. end], base | ATTR_STRIKE, flags, depth + 1);
                    i = end + 2;
                    plain_start = i;
                    continue;
                }
            }
        }

        if ((c == '*' or c == '_') and isSingleDelimiterBoundary(text, i)) {
            if (findClosingSingleDelimiter(text, i + 1, c)) |end| {
                if (end > i + 1) {
                    buildPlain(buf, links, text[plain_start..i], base, flags);
                    buildInline(buf, links, text[i + 1 .. end], base | ATTR_ITALIC, flags, depth + 1);
                    i = end + 1;
                    plain_start = i;
                    continue;
                }
            }
        }

        i += 1;
    }
    buildPlain(buf, links, text[plain_start..], base, flags);
}

/// Plain text between inline markup: bare URLs and paths are tinted when
/// their highlighting is on, everything else keeps `base`.
fn buildPlain(buf: anytype, links: ?*LinkTable, text: []const u8, base: u8, flags: RenderFlags) void {
    if (text.len == 0) return;
    if (!flags.links and !flags.paths) return buf.put(text, base);
    var i: usize = 0;
    while (i < text.len) {
        if (std.ascii.isWhitespace(text[i])) {
            buf.put(text[i .. i + 1], base);
            i += 1;
            continue;
        }
        const start = i;
        while (i < text.len and !std.ascii.isWhitespace(text[i])) : (i += 1) {}
        const token = text[start..i];
        const core = trimTokenCore(token);
        const body = token[core.core_start..core.core_end];
        buf.put(token[0..core.core_start], base);
        if (body.len > 0 and flags.links and looksLikeLink(body)) {
            const link_start = buf.len;
            buf.put(body, withTint(base, TINT_LINK));
            if (links) |table| table.add(link_start, buf.len, body);
        } else if (body.len > 0 and flags.paths and looksLikePath(body)) {
            buf.put(body, withTint(base, TINT_PATH));
        } else {
            buf.put(body, base);
        }
        buf.put(token[core.core_end..], base);
    }
}

const CodeSpan = struct { inner: []const u8, next: usize };

/// A code span opened by the run of backticks at `start`: it closes at the
/// next run of the same length. One space either side of the code is padding.
fn parseCodeSpan(text: []const u8, start: usize) ?CodeSpan {
    var run_end = start;
    while (run_end < text.len and text[run_end] == '`') run_end += 1;
    const run = run_end - start;
    var pos = run_end;
    while (std.mem.findScalarPos(u8, text, pos, '`')) |close| {
        var close_end = close;
        while (close_end < text.len and text[close_end] == '`') close_end += 1;
        if (close_end - close == run) {
            var inner = text[run_end..close];
            if (inner.len >= 2 and inner[0] == ' ' and inner[inner.len - 1] == ' ' and
                std.mem.trim(u8, inner, " ").len > 0)
            {
                inner = inner[1 .. inner.len - 1];
            }
            if (inner.len == 0) return null;
            return .{ .inner = inner, .next = close_end };
        }
        pos = close_end;
    }
    return null;
}

const InlineLink = struct { label: []const u8, url: []const u8, next: usize };

/// `[label](url "title")` with the bracket at `start`.
fn parseInlineLink(text: []const u8, start: usize) ?InlineLink {
    var i = start + 1;
    var depth: usize = 1;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\\' => i += 1,
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) break;
            },
            else => {},
        }
    }
    if (i >= text.len or i + 1 >= text.len or text[i + 1] != '(') return null;
    const label = text[start + 1 .. i];
    var j = i + 2;
    var parens: usize = 1;
    while (j < text.len) : (j += 1) {
        switch (text[j]) {
            '\\' => j += 1,
            '(' => parens += 1,
            ')' => {
                parens -= 1;
                if (parens == 0) break;
            },
            else => {},
        }
    }
    if (j >= text.len) return null;
    var dest = std.mem.trim(u8, text[i + 2 .. j], " \t");
    if (dest.len > 0 and dest[0] == '<') {
        const close = std.mem.findScalar(u8, dest, '>') orelse dest.len;
        dest = dest[1..close];
    } else if (std.mem.findAny(u8, dest, " \t")) |space| {
        dest = dest[0..space];
    }
    return .{ .label = label, .url = dest, .next = j + 1 };
}

/// Append one line of code, highlighted for `lang`: keywords, strings and
/// comments in their roles, everything else (numbers too) plain. Code with
/// no known language is not highlighted at all.
fn buildCode(buf: anytype, line: []const u8, lang: CodeLang, flags: RenderFlags) void {
    if (!flags.code or lang == .plain) return buf.put(line, 0);
    var i: usize = 0;
    while (i < line.len) {
        if (commentPrefixLen(line, i, lang) != null) return buf.put(line[i..], withTint(0, TINT_COMMENT));
        const ch = line[i];
        if (ch == '"' or ch == '\'' or ch == '`') {
            const end = scanStringEnd(line, i + 1, ch);
            buf.put(line[i..end], withTint(0, TINT_STRING));
            i = end;
            continue;
        }
        if (std.ascii.isDigit(ch)) {
            const end = scanNumberEnd(line, i);
            buf.put(line[i..end], 0);
            i = end;
            continue;
        }
        if (isIdentStart(ch)) {
            const end = scanIdentEnd(line, i);
            const ident = line[i..end];
            buf.put(ident, if (isCodeKeyword(lang, ident)) withTint(0, TINT_KEYWORD) else 0);
            i = end;
            continue;
        }
        buf.put(line[i .. i + 1], 0);
        i += 1;
    }
}

pub const HeadingInfo = struct {
    level: u8,
    text_start: usize,
};

pub const ListMarkerInfo = struct {
    marker_start: usize,
    marker_end: usize,
    body_start: usize,
    normalized_indent: usize,
};

pub fn resetTableState(state: *MarkdownRenderState) void {
    state.table_active = false;
    state.table_col_count = 0;
    state.table_widths = @splat(0);
}

pub fn parseMarkdownTableRow(line: []const u8, cells_out: *[TABLE_MAX_COLUMNS][]const u8, count_out: *usize) bool {
    count_out.* = 0;
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len == 0) return false;
    if (std.mem.indexOfScalar(u8, trimmed, '|') == null) return false;
    if (trimmed[0] != '|' and trimmed[trimmed.len - 1] != '|') return false;

    var start: usize = 0;
    var end = trimmed.len;
    if (trimmed[0] == '|') start = 1;
    if (end > start and trimmed[end - 1] == '|') end -= 1;
    if (end <= start) return false;

    const body = trimmed[start..end];
    var seg_start: usize = 0;
    var i: usize = 0;
    while (true) {
        if (i == body.len or body[i] == '|') {
            if (count_out.* >= cells_out.len) return false;
            const cell = std.mem.trim(u8, body[seg_start..i], " \t");
            cells_out[count_out.*] = cell;
            count_out.* += 1;
            if (i == body.len) break;
            seg_start = i + 1;
        }
        i += 1;
    }

    return count_out.* >= 2;
}

pub fn isMarkdownTableSeparator(cells: []const []const u8) bool {
    if (cells.len == 0) return false;
    for (cells) |cell| {
        if (!tableCellIsSeparator(cell)) return false;
    }
    return true;
}

fn tableCellIsSeparator(cell: []const u8) bool {
    const trimmed = std.mem.trim(u8, cell, " \t");
    if (trimmed.len == 0) return false;
    var has_dash = false;
    for (trimmed) |ch| {
        switch (ch) {
            '-' => has_dash = true,
            ':' => {},
            else => return false,
        }
    }
    return has_dash;
}

pub fn parseMarkdownListMarker(line: []const u8) ?ListMarkerInfo {
    var i: usize = 0;
    var indent_cols: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {
        indent_cols += if (line[i] == '\t') 4 else 1;
    }
    if (i >= line.len) return null;

    var marker_end: usize = 0;
    if (line[i] == '-' or line[i] == '*' or line[i] == '+') {
        marker_end = i + 1;
    } else {
        var j = i;
        while (j < line.len and std.ascii.isDigit(line[j])) : (j += 1) {}
        if (j == i or j >= line.len or (line[j] != '.' and line[j] != ')')) return null;
        marker_end = j + 1;
    }

    if (marker_end >= line.len or (line[marker_end] != ' ' and line[marker_end] != '\t')) return null;

    var body_start = marker_end;
    while (body_start < line.len and (line[body_start] == ' ' or line[body_start] == '\t')) : (body_start += 1) {}

    const normalized_indent = if (indent_cols == 0) 0 else @max(@as(usize, 2), @as(usize, @divFloor(indent_cols + 1, 2) * 2));
    return .{
        .marker_start = i,
        .marker_end = marker_end,
        .body_start = body_start,
        .normalized_indent = normalized_indent,
    };
}

/// A fence line painted on its own (transcript rows outside a reply). Code
/// blocks have no rules around them: the opening fence shows its language as
/// a muted label, the closing fence nothing.
pub fn writeCodeFenceMarker(writer: anytype, fence_tag: []const u8, entering: bool, options: anytype) !void {
    if (!entering) return;
    const tag = std.mem.trim(u8, fence_tag, " \t");
    const label = tag[0 .. std.mem.findAny(u8, tag, " \t{") orelse tag.len];
    if (label.len == 0) return;
    const use_color = shouldUseColor(options);
    if (use_color) try writer.writeAll(ANSI_DIM);
    try writer.writeAll(label);
    if (use_color) try writer.writeAll(ANSI_RESET);
}

pub fn parseMarkdownHeading(line: []const u8, start: usize) ?HeadingInfo {
    if (start >= line.len) return null;
    var i = start;
    var level: u8 = 0;
    while (i < line.len and line[i] == '#' and level < 6) : (i += 1) {
        level += 1;
    }
    if (level == 0) return null;
    if (i >= line.len) return null;
    if (line[i] == ' ') {
        return .{
            .level = level,
            .text_start = i + 1,
        };
    }
    if (line[i] == '#') return null;
    return .{
        .level = level,
        .text_start = i,
    };
}

pub fn parseMarkdownQuote(line: []const u8, start: usize) ?usize {
    if (start >= line.len) return null;
    if (line[start] != '>') return null;

    var i = start;
    while (i < line.len and line[i] == '>') : (i += 1) {}
    if (i < line.len and line[i] == ' ') i += 1;
    return i;
}

pub fn looksLikeHorizontalRule(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len < 3) return false;

    const ch = trimmed[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    for (trimmed) |c| {
        if (c != ch) return false;
    }
    return true;
}

pub fn isMarkdownEscapeTarget(ch: u8) bool {
    return ch == '\\' or ch == '`' or ch == '*' or ch == '_' or ch == '~' or ch == '[' or ch == ']' or ch == '(' or ch == ')' or ch == '#';
}

pub fn findClosingDelimiter(text: []const u8, start: usize, delimiter: []const u8) ?usize {
    var pos = start;
    while (std.mem.indexOfPos(u8, text, pos, delimiter)) |idx| {
        // Skip matches that are backslash-escaped. Previously `**foo\**bar**`
        // closed at the escaped `\**` and rendered as `foo\` + loose `bar**`.
        // A leading `\` counts as an escape only when itself not escaped, so
        // we walk backwards to count consecutive backslashes and treat the
        // match as escaped iff the count is odd.
        if (isEscapedAt(text, idx)) {
            pos = idx + 1;
            continue;
        }
        if (idx > start) return idx;
        pos = idx + delimiter.len;
    }
    return null;
}

pub fn findClosingSingleDelimiter(text: []const u8, start: usize, delimiter: u8) ?usize {
    var pos = start;
    while (std.mem.indexOfScalarPos(u8, text, pos, delimiter)) |idx| {
        if (isEscapedAt(text, idx)) {
            pos = idx + 1;
            continue;
        }
        if (idx > start and isSingleDelimiterBoundary(text, idx)) return idx;
        pos = idx + 1;
    }
    return null;
}

/// Return true if the byte at `idx` is preceded by an odd number of
/// contiguous backslashes, meaning it is markdown-escaped. Even counts
/// (or zero) mean the character is literal and the closing delimiter
/// should match.
fn isEscapedAt(text: []const u8, idx: usize) bool {
    var backslashes: usize = 0;
    var i = idx;
    while (i > 0 and text[i - 1] == '\\') : (i -= 1) backslashes += 1;
    return (backslashes & 1) == 1;
}

pub fn isSingleDelimiterBoundary(text: []const u8, idx: usize) bool {
    const prev = if (idx == 0) 0 else text[idx - 1];
    const next = if (idx + 1 >= text.len) 0 else text[idx + 1];

    const prev_word = prev != 0 and (std.ascii.isAlphanumeric(prev) or prev == '_');
    const next_word = next != 0 and (std.ascii.isAlphanumeric(next) or next == '_');
    return !(prev_word and next_word);
}

pub fn parseCodeFence(line: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i + 3 > line.len) return null;
    if (!std.mem.startsWith(u8, line[i..], "```")) return null;
    return std.mem.trim(u8, line[i + 3 ..], " \t");
}

pub fn parseCodeLang(tag: []const u8) CodeLang {
    const clean = std.mem.trim(u8, tag, " \t");
    if (clean.len == 0) return .plain;
    if (startsWithIgnoreCase(clean, "zig")) return .zig;
    if (startsWithIgnoreCase(clean, "go")) return .go;
    if (startsWithIgnoreCase(clean, "ts") or startsWithIgnoreCase(clean, "typescript")) return .typescript;
    if (startsWithIgnoreCase(clean, "js") or startsWithIgnoreCase(clean, "javascript")) return .javascript;
    if (startsWithIgnoreCase(clean, "json")) return .json;
    if (startsWithIgnoreCase(clean, "bash") or startsWithIgnoreCase(clean, "sh") or startsWithIgnoreCase(clean, "zsh")) return .bash;
    if (startsWithIgnoreCase(clean, "py") or startsWithIgnoreCase(clean, "python")) return .python;
    if (startsWithIgnoreCase(clean, "yaml") or startsWithIgnoreCase(clean, "yml")) return .yaml;
    if (startsWithIgnoreCase(clean, "toml")) return .toml;
    return .plain;
}

pub fn looksLikeStandaloneCodeLine(line: []const u8) bool {
    var idx: usize = 0;
    while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {}
    if (idx >= line.len) return false;

    if (parseCodeFence(line) != null) return false;
    if (parseMarkdownHeading(line, idx) != null) return false;
    if (parseMarkdownQuote(line, idx) != null) return false;
    if (parseMarkdownListMarker(line) != null) return false;
    if (looksLikeHorizontalRule(line[idx..])) return false;

    var table_cells: [TABLE_MAX_COLUMNS][]const u8 = undefined;
    var table_cell_count: usize = 0;
    if (parseMarkdownTableRow(line, &table_cells, &table_cell_count)) return false;

    const text = std.mem.trim(u8, line[idx..], " \t");
    if (text.len < 2) return false;

    if (isLikelyToolWrapperLine(text)) return false;

    var score: usize = 0;
    if (startsWithIgnoreCase(text, "const ") or
        startsWithIgnoreCase(text, "let ") or
        startsWithIgnoreCase(text, "var ") or
        startsWithIgnoreCase(text, "package ") or
        startsWithIgnoreCase(text, "func ") or
        startsWithIgnoreCase(text, "import ") or
        startsWithIgnoreCase(text, "export ") or
        startsWithIgnoreCase(text, "function ") or
        startsWithIgnoreCase(text, "class ") or
        startsWithIgnoreCase(text, "interface ") or
        startsWithIgnoreCase(text, "type ") or
        startsWithIgnoreCase(text, "return ") or
        startsWithIgnoreCase(text, "if (") or
        startsWithIgnoreCase(text, "for (") or
        startsWithIgnoreCase(text, "while (") or
        startsWithIgnoreCase(text, "catch ") or
        startsWithIgnoreCase(text, "throw ") or
        startsWithIgnoreCase(text, "pub fn ") or
        startsWithIgnoreCase(text, "fn "))
    {
        score += 2;
    }

    if (std.mem.indexOf(u8, text, "=>") != null) score += 2;
    if (std.mem.indexOf(u8, text, "::") != null) score += 1;
    if (hasLineComment(text)) score += 2;
    if (std.mem.indexOf(u8, text, "/*") != null) score += 2;
    if (std.mem.indexOf(u8, text, " = ") != null) score += 1;
    if (std.mem.indexOfScalar(u8, text, '{') != null or std.mem.indexOfScalar(u8, text, '}') != null) score += 1;
    if (std.mem.indexOfScalar(u8, text, '(') != null and std.mem.indexOfScalar(u8, text, ')') != null) score += 1;

    if (std.mem.endsWith(u8, text, ";") or
        std.mem.endsWith(u8, text, "{") or
        std.mem.endsWith(u8, text, "}") or
        std.mem.endsWith(u8, text, "},") or
        std.mem.endsWith(u8, text, ");"))
    {
        score += 1;
    }

    return score >= 2;
}

/// A `//` comment marker. The `//` of a URL ("https://") is not one: prose
/// with a link in it is not code.
fn hasLineComment(text: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, "//")) |idx| {
        if (idx == 0 or text[idx - 1] != ':') return true;
        pos = idx + 2;
    }
    return false;
}

pub fn detectStandaloneCodeLang(line: []const u8) CodeLang {
    const text = std.mem.trim(u8, line, " \t");
    if (text.len == 0) return .plain;

    if (std.mem.startsWith(u8, text, "#!") or std.mem.startsWith(u8, text, "$ ")) return .bash;

    const json_like = (std.mem.startsWith(u8, text, "{") or std.mem.startsWith(u8, text, "[")) and
        std.mem.indexOfScalar(u8, text, ':') != null and
        std.mem.indexOfScalar(u8, text, '"') != null;
    if (json_like) return .json;

    if (startsWithIgnoreCase(text, "package ") or
        startsWithIgnoreCase(text, "func ") or
        startsWithIgnoreCase(text, "type ") or
        std.mem.indexOf(u8, text, " := ") != null)
    {
        return .go;
    }

    if (std.mem.indexOf(u8, text, "@import") != null or
        startsWithIgnoreCase(text, "pub fn ") or
        startsWithIgnoreCase(text, "fn ") or
        startsWithIgnoreCase(text, "comptime "))
    {
        return .zig;
    }

    if (std.mem.indexOf(u8, text, "interface ") != null or
        std.mem.indexOf(u8, text, ": string") != null or
        std.mem.indexOf(u8, text, ": number") != null or
        std.mem.indexOf(u8, text, ": boolean") != null or
        std.mem.indexOf(u8, text, " as const") != null or
        std.mem.indexOf(u8, text, "=>") != null)
    {
        return .typescript;
    }

    if (startsWithIgnoreCase(text, "import ") or
        startsWithIgnoreCase(text, "export ") or
        startsWithIgnoreCase(text, "const ") or
        startsWithIgnoreCase(text, "let ") or
        startsWithIgnoreCase(text, "var "))
    {
        return .javascript;
    }

    return .plain;
}

pub fn isLikelyToolWrapperLine(text: []const u8) bool {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len == 0) return false;
    if (startsWithIgnoreCase(t, "<tool_call")) return true;
    if (startsWithIgnoreCase(t, "</tool_call")) return true;
    if (startsWithIgnoreCase(t, "<tool_calls")) return true;
    if (startsWithIgnoreCase(t, "</tool_calls")) return true;
    if (startsWithIgnoreCase(t, "[tool_call")) return true;
    if (startsWithIgnoreCase(t, "[/tool_call")) return true;
    return false;
}

pub fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    if (prefix.len > text.len) return false;
    var i: usize = 0;
    while (i < prefix.len) : (i += 1) {
        if (std.ascii.toLower(text[i]) != std.ascii.toLower(prefix[i])) return false;
    }
    return true;
}

/// One line of code highlighted for `lang`, without wrapping: keywords,
/// strings and comments in their theme roles, numbers and everything else
/// plain. Code in no known language is written as it is.
pub fn writeCodeLine(writer: anytype, line: []const u8, lang: CodeLang, options: anytype) !void {
    const color = shouldUseColor(options);
    const flags = RenderFlags{ .color = color, .code = color and options.highlight_code_blocks };
    if (!flags.code or lang == .plain or line.len == 0) return writer.writeAll(line);
    var buf: StyledBuf(8 * 1024) = .{};
    buildCode(&buf, line, lang, flags);
    if (buf.len < line.len) return writer.writeAll(line);
    try paintRuns(writer, buf.text[0..buf.len], buf.style[0..buf.len], options);
}

/// Write `text`, switching styles wherever `style` changes and resetting at
/// the end.
fn paintRuns(writer: anytype, text: []const u8, style: []const u8, options: anytype) !void {
    var current: u8 = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (style[i] != current) {
            if (current != 0) try writer.writeAll(ANSI_RESET);
            current = style[i];
            if (current != 0) try writeStyleAnsi(writer, current, options);
        }
        var j = i + 1;
        while (j < text.len and style[j] == current) j += 1;
        try writer.writeAll(text[i..j]);
        i = j;
    }
    if (current != 0) try writer.writeAll(ANSI_RESET);
}

fn commentPrefixLen(line: []const u8, idx: usize, lang: CodeLang) ?usize {
    if (idx >= line.len) return null;
    // Python's `//` is floor division; these languages comment with `#`.
    if (lang == .bash or lang == .python or lang == .yaml or lang == .toml) {
        return if (line[idx] == '#') 1 else null;
    }
    if (idx + 1 < line.len and line[idx] == '/' and line[idx + 1] == '/') return 2;
    return null;
}

fn scanStringEnd(line: []const u8, start: usize, quote: u8) usize {
    var i = start;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == quote) {
            return i + 1;
        }
    }
    return line.len;
}

fn scanNumberEnd(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (!std.ascii.isDigit(ch) and ch != '.' and ch != '_' and ch != 'x' and ch != 'X' and ch != 'a' and ch != 'b' and ch != 'c' and ch != 'd' and ch != 'e' and ch != 'f' and ch != 'A' and ch != 'B' and ch != 'C' and ch != 'D' and ch != 'E' and ch != 'F') {
            break;
        }
    }
    return i;
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentContinue(ch: u8) bool {
    return isIdentStart(ch) or std.ascii.isDigit(ch);
}

fn scanIdentEnd(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len and isIdentContinue(line[i])) : (i += 1) {}
    return i;
}

fn isCodeKeyword(lang: CodeLang, ident: []const u8) bool {
    return switch (lang) {
        .zig => inKeywordSet(ident, &[_][]const u8{
            "const", "var",   "fn",       "pub",       "struct",  "enum",   "union",
            "if",    "else",  "switch",   "for",       "while",   "return", "try",
            "catch", "defer", "errdefer", "comptime",  "asm",     "break",  "continue",
            "true",  "false", "null",     "undefined", "anytype",
        }),
        .go => inKeywordSet(ident, &[_][]const u8{
            "package", "import", "func",   "var",   "const",    "type",        "struct", "interface",
            "map",     "chan",   "go",     "defer", "if",       "else",        "switch", "case",
            "for",     "range",  "return", "break", "continue", "fallthrough", "select", "true",
            "false",   "nil",
        }),
        .typescript, .javascript => inKeywordSet(ident, &[_][]const u8{
            "const",     "let",        "var",   "function", "class",  "interface", "type",
            "extends",   "implements", "if",    "else",     "switch", "case",      "for",
            "while",     "return",     "try",   "catch",    "throw",  "new",       "import",
            "from",      "export",     "async", "await",    "true",   "false",     "null",
            "undefined",
        }),
        .json => inKeywordSet(ident, &[_][]const u8{ "true", "false", "null" }),
        .bash => inKeywordSet(ident, &[_][]const u8{
            "if", "then", "else", "fi", "for", "in", "do", "done", "case", "esac", "function",
        }),
        .python => inKeywordSet(ident, &[_][]const u8{
            "def",   "class",  "if",      "elif",   "else", "for", "while", "return",
            "try",   "except", "finally", "import", "from", "as",  "with",  "True",
            "False", "None",   "async",   "await",
        }),
        .yaml, .toml => inKeywordSet(ident, &[_][]const u8{ "true", "false", "null" }),
        .plain => false,
    };
}

fn inKeywordSet(ident: []const u8, set: []const []const u8) bool {
    for (set) |keyword| {
        if (std.mem.eql(u8, ident, keyword)) return true;
    }
    return false;
}

const TokenCore = struct {
    core_start: usize,
    core_end: usize,
};

pub fn writeColored(writer: anytype, text: []const u8, color: []const u8) !void {
    try writer.writeAll(color);
    try writer.writeAll(text);
    try writer.writeAll(ANSI_RESET);
}

fn trimTokenCore(token: []const u8) TokenCore {
    var start: usize = 0;
    var end: usize = token.len;

    while (start < end and isLeadingWrapper(token[start])) : (start += 1) {}
    while (end > start and isTrailingWrapper(token[end - 1])) : (end -= 1) {}

    return .{ .core_start = start, .core_end = end };
}

fn isLeadingWrapper(ch: u8) bool {
    return ch == '(' or ch == '[' or ch == '{' or ch == '"' or ch == '\'' or ch == '`' or ch == '<';
}

fn isTrailingWrapper(ch: u8) bool {
    return ch == ')' or ch == ']' or ch == '}' or ch == '"' or ch == '\'' or ch == '`' or ch == '>' or ch == ',' or ch == '.' or ch == ';' or ch == ':' or ch == '!' or ch == '?';
}

pub fn looksLikeLink(token: []const u8) bool {
    if (std.mem.startsWith(u8, token, "http://")) return true;
    if (std.mem.startsWith(u8, token, "https://")) return true;
    if (std.mem.startsWith(u8, token, "www.")) return true;
    return false;
}

pub fn looksLikePath(token: []const u8) bool {
    if (token.len == 0) return false;
    if (looksLikeLink(token)) return false;
    // A path names something: a lone "/" between two code spans
    // ("`config`/`hooks`") or a "--/--" is punctuation, not a path.
    const names_something = for (token) |ch| {
        if (std.ascii.isAlphanumeric(ch)) break true;
    } else false;
    if (!names_something) return false;
    if (std.mem.startsWith(u8, token, "/")) return true;
    if (std.mem.startsWith(u8, token, "./")) return true;
    if (std.mem.startsWith(u8, token, "../")) return true;
    if (std.mem.startsWith(u8, token, "~/")) return true;
    if (std.mem.indexOfScalar(u8, token, '/') != null) return true;
    if (std.mem.indexOfScalar(u8, token, '\\') != null) return true;
    return false;
}

pub const LineRenderKind = enum {
    plain,
    code,
    fence,
    auto_code,
    hidden,
};

pub fn classifyLineRenderKind(line: []const u8, state: *const MarkdownRenderState) LineRenderKind {
    if (isLikelyToolWrapperLine(line)) return .hidden;
    if (parseCodeFence(line) != null) return .fence;
    if (state.in_code_block) return .code;
    if (looksLikeStandaloneCodeLine(line)) return .auto_code;
    return .plain;
}

pub fn advanceMarkdownStateForLine(line: []const u8, state: *MarkdownRenderState) void {
    const fence = parseCodeFence(line) orelse return;
    if (state.in_code_block) {
        state.in_code_block = false;
        state.code_lang = .plain;
    } else {
        state.in_code_block = true;
        state.code_lang = parseCodeLang(fence);
    }
}

pub const containsIgnoreCase = @import("../core/parse_helpers.zig").containsIgnoreCase;

const testing = std.testing;

test "parseCodeFence and parseCodeLang detect zig fences" {
    const fence = parseCodeFence("```zig");
    try testing.expect(fence != null);
    try testing.expect(parseCodeLang(fence.?) == .zig);
}

test "parseCodeLang detects go fences" {
    try testing.expect(parseCodeLang("go") == .go);
}

test "looksLikeStandaloneCodeLine detects common code and skips prose" {
    try testing.expect(looksLikeStandaloneCodeLine("const providerPlan = buildProviderPlan({"));
    try testing.expect(looksLikeStandaloneCodeLine("package config"));
    try testing.expect(looksLikeStandaloneCodeLine("throw new Error(\"No providers\");"));
    try testing.expect(!looksLikeStandaloneCodeLine("What would you like to do?"));
    try testing.expect(!looksLikeStandaloneCodeLine("- Run tests"));
}

test "classifyLineRenderKind marks auto code lines outside fences" {
    var state = MarkdownRenderState{};
    try testing.expectEqual(LineRenderKind.auto_code, classifyLineRenderKind("import { x } from \"./x\";", &state));
    try testing.expectEqual(LineRenderKind.plain, classifyLineRenderKind("General explanation line", &state));
}

test "parseMarkdownHeading accepts heading without separating space" {
    const parsed = parseMarkdownHeading("###Heading", 0);
    try testing.expect(parsed != null);
    try testing.expectEqual(@as(u8, 3), parsed.?.level);
    try testing.expectEqual(@as(usize, 3), parsed.?.text_start);
}

test "parseMarkdownListMarker recognizes ordered items" {
    const parsed = parseMarkdownListMarker("   12. do task");
    try testing.expect(parsed != null);
    try testing.expectEqual(@as(usize, 3), parsed.?.marker_start);
    try testing.expectEqual(@as(usize, 6), parsed.?.marker_end);
    try testing.expectEqual(@as(usize, 4), parsed.?.normalized_indent);
}

test "writeStyledText strips markdown emphasis markers" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    const options = .{
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
    };
    try writeStyledText(out.writer(), "**bold** *italic* ~~strike~~", options);

    try testing.expect(std.mem.indexOf(u8, out.items(), "**") == null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "*italic*") == null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "~~") == null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "bold") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "italic") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "strike") != null);
}

test "stripAnsiInto removes CSI SGR and OSC title sequences" {
    var buf: [128]u8 = undefined;
    const input = "plain\x1b[31mred\x1b[0m tail\x1b]0;window\x07end";
    const out = stripAnsiInto(&buf, input);
    try testing.expectEqualStrings("plainred tailend", out);
}

test "writeStyledText strips ANSI escapes from input and does not leak OSC title" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    const options = .{
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
    };
    try writeStyledText(out.writer(), "hello\x1b]0;OWNED\x07 world\x1b[31m!", options);

    // With color disabled the output should contain the plain text and
    // no 0x1b bytes at all.
    try testing.expect(std.mem.indexOf(u8, out.items(), "hello") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "world") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "\x1b") == null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "OWNED") == null);
}

test "writeStyledText renders markdown table separator as ascii border" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    const options = .{
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
    };
    try writeStyledText(
        out.writer(),
        "| Name | Score |\n| --- | --- |\n| Bob | 10 |",
        options,
    );

    try testing.expect(std.mem.indexOf(u8, out.items(), "\xe2\x94\xbc") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "Bob") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "10") != null);
}

test "writeStyledText normalizes uneven nested list indentation" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    const options = .{
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
    };
    try writeStyledText(out.writer(), "   - parent\n\t- child", options);

    try testing.expect(std.mem.indexOf(u8, out.items(), "    - parent") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "    - child") != null);
}

test "writeStyledText aligns table columns when later rows are wider than header" {
    // Regression: user reported misaligned tool-listing table. The header
    // row was narrower than wide data rows, causing columns to drift.
    // precomputeTables + the two-pass render must now line every row up
    // against the widest cell in each column.
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    const options = .{
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
    };
    try writeStyledText(
        out.writer(),
        "| Cat | Tool | Desc |\n" ++
            "|-----|------|------|\n" ++
            "| Network Scanning | nmap_scan | Port and service scanning |\n" ++
            "| Network Scanning | gobuster_scan | Directory brute-forcing |\n",
        options,
    );

    // Count the number of vertical bars at each row start to verify alignment.
    var lines = std.mem.splitScalar(u8, out.items(), '\n');
    var bar_line_count: usize = 0;
    var bar_line_widths: [8]usize = undefined;
    while (lines.next()) |l| {
        if (std.mem.indexOf(u8, l, "\xe2\x94\x82")) |_| {
            // Count characters between first and last box-drawing vertical
            // marker on this row as a proxy for row display width. Because
            // they should all be equal after our fix.
            if (bar_line_count < bar_line_widths.len) {
                bar_line_widths[bar_line_count] = l.len;
                bar_line_count += 1;
            }
        }
    }
    try testing.expect(bar_line_count >= 3);
    var max_w: usize = 0;
    var min_w: usize = std.math.maxInt(usize);
    var idx: usize = 0;
    while (idx < bar_line_count) : (idx += 1) {
        if (bar_line_widths[idx] > max_w) max_w = bar_line_widths[idx];
        if (bar_line_widths[idx] < min_w) min_w = bar_line_widths[idx];
    }
    // Every row must be the same visible width -- zero variance between
    // rows means the columns align across header and body.
    try testing.expectEqual(min_w, max_w);
}

test "writeStyledText renders code blocks indented under a muted language label, without fence rules" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    const options = .{
        .color_enabled = false,
        .highlight_links = false,
        .highlight_paths = false,
        .color_lists = false,
        .highlight_code_blocks = false,
    };
    try writeStyledText(out.writer(), "```typescript\nconst x = 1;\n```", options);

    try testing.expect(std.mem.indexOf(u8, out.items(), "```") == null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "\xe2\x94\x80") == null);
    try testing.expectEqualStrings("typescript\n  const x = 1;\n", out.items());
}

const test_plain_options = .{
    .color_enabled = false,
    .highlight_links = false,
    .highlight_paths = false,
    .color_lists = false,
    .highlight_code_blocks = false,
};

/// Lay `text` out the way a reply is, at `width`, one painted row per line.
fn testLayoutText(text: []const u8, width: usize, out: *std_io.StringBuilder) !void {
    var state = ReplyBlockState{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    prepareReplyTable(&state, lines, width);
    var layout: ReplyLayout = undefined;
    while (lines.next()) |line| {
        layout.build(line, &state, width, .none);
        var r: usize = 0;
        while (r < layout.row_count) : (r += 1) {
            try layout.writeRow(out.writer(), r, test_plain_options);
            try out.writer().writeByte('\n');
        }
        advanceReplyBlockState(&state, line);
        prepareReplyTable(&state, lines, width);
    }
}

fn expectRowsFit(rendered: []const u8, width: usize) !void {
    var rows = std.mem.splitScalar(u8, rendered, '\n');
    while (rows.next()) |row| {
        if (displayCells(row) > width) {
            std.debug.print("row wider than {d}: '{s}'\n", .{ width, row });
            return error.TestUnexpectedResult;
        }
    }
}

test "reply layout wraps a paragraph on word boundaries" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    const source = "Some **bold text**, some *italic text*, and `inline code` in a sentence that is long enough to wrap around the edge.";
    try testLayoutText(source, 30, &out);
    try expectRowsFit(out.items(), 30);

    // The words survive whole, in order: no row ends inside a word.
    const plain = "Some bold text, some italic text, and inline code in a sentence that is long enough to wrap around the edge.";
    var want = std.mem.tokenizeAny(u8, plain, " \n");
    var got = std.mem.tokenizeAny(u8, out.items(), " \n");
    while (want.next()) |word| try testing.expectEqualStrings(word, got.next() orelse return error.TestUnexpectedResult);
    try testing.expect(got.next() == null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "wra\n") == null);
}

test "reply layout hangs a wrapped list item under its text" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try testLayoutText("- first item that wraps onto a second row\n  - nested item", 20, &out);
    try testing.expectEqualStrings(
        "- first item that\n  wraps onto a\n  second row\n  - nested item\n",
        out.items(),
    );
}

test "reply layout shows a link as its label and the URL in parentheses" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try testLayoutText("See [the docs](https://example.com/docs) for more, or <https://example.com>.", 200, &out);
    try testing.expectEqualStrings("See the docs (https://example.com/docs) for more, or https://example.com.\n", out.items());
}

test "reply layout strips heading markers, quote markers and draws rules" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try testLayoutText("# Heading one\n## Heading two ##\n> a block quote line\n---", 10, &out);
    try testing.expectEqualStrings(
        "Heading\none\nHeading\ntwo\n\xe2\x94\x82 a block\n\xe2\x94\x82 quote\n\xe2\x94\x82 line\n" ++
            "\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\n",
        out.items(),
    );
}

test "reply layout draws a table as a box sized to its widest cells" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try testLayoutText("| Name | Value |\n|------|------:|\n| **alpha** | 1 |\n| beta | 22 |\n\nafter", 80, &out);
    try testing.expectEqualStrings(
        "\xe2\x94\x8c\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\xac\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x90\n" ++
            "\xe2\x94\x82 Name  \xe2\x94\x82 Value \xe2\x94\x82\n" ++
            "\xe2\x94\x9c\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\xbc\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\xa4\n" ++
            "\xe2\x94\x82 alpha \xe2\x94\x82     1 \xe2\x94\x82\n" ++
            "\xe2\x94\x82 beta  \xe2\x94\x82    22 \xe2\x94\x82\n" ++
            "\xe2\x94\x94\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\xb4\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x98\n" ++
            "\nafter\n",
        out.items(),
    );
}

test "reply layout fits a wide table to the width by wrapping its cells" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    const source =
        "| Cat | Tool | Desc |\n" ++
        "|-----|------|------|\n" ++
        "| Network Scanning | nmap_scan | Port and service scanning across the whole subnet |\n" ++
        "| Network Scanning | gobuster_scan | Directory brute-forcing |\n";
    try testLayoutText(source, 40, &out);
    try expectRowsFit(out.items(), 40);
    // Every row of the box is the same width, so its right border lines up.
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.items(), "\n"), '\n');
    const first = displayCells(rows.next().?);
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        try testing.expectEqual(first, displayCells(row));
    }
    try testing.expect(std.mem.indexOf(u8, out.items(), "Port and") != null);
}

test "reply layout keeps a table inside a code block as code" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try testLayoutText("```markdown\n| A | B |\n|---|---|\n```", 40, &out);
    try testing.expectEqualStrings("markdown\n  | A | B |\n  |---|---|\n", out.items());
}

test "reply layout lays two tables out on their own" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try testLayoutText("| A | B |\n|---|---|\n| yyyy | z |\n\nprose\n\n| P | Q | R |\n|---|---|---|\n| 1 | 2 | 3 |", 80, &out);
    try testing.expect(std.mem.indexOf(u8, out.items(), "\xe2\x94\x82 yyyy \xe2\x94\x82 z \xe2\x94\x82\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "\xe2\x94\x82 1 \xe2\x94\x82 2 \xe2\x94\x82 3 \xe2\x94\x82\n") != null);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, out.items(), "\xe2\x94\x8c") + std.mem.count(u8, out.items(), "\xe2\x94\x98"));
}

test "no reply row is painted past the width at 48, 98 and 198 cells" {
    const source =
        "# Heading one\n\nSome **bold text**, some *italic text*, and `inline code` in a sentence that is long enough to wrap around the edge of a one hundred column terminal for sure, and then some more words so it wraps at two hundred columns as well, because the widest terminal deserves a paragraph that is longer than itself.\n\n" ++
        "- first bullet with a long tail of words that keeps going past the edge of a narrow terminal and further still\n  - nested bullet\n\n1. numbered one\n\n" ++
        "```python\ndef greet(name):\n    return f\"hello {name}\" + \"a string that is long enough to run past the edge of a fifty column terminal and wrap\"\n```\n\n" ++
        "> a block quote line that is long enough to wrap at fifty columns and keep its bar on every row\n\n" ++
        "| Name | Value | Notes |\n|------|-------|-------|\n| alpha | 1 | a note long enough that the table cannot fit fifty columns without wrapping it inside the cell |\n| beta | 22 | short |\n\n" ++
        "See [the docs](https://example.com/docs/with/a/rather/long/path/that/goes/on) for more.\n\n---";
    for ([_]usize{ 48, 98, 198 }) |width| {
        var out = std_io.StringBuilder.init(testing.allocator);
        defer out.deinit();
        try testLayoutText(source, width, &out);
        try expectRowsFit(out.items(), width);
    }
}

test "a closing fence and a fence without a language paint no row" {
    var state = ReplyBlockState{};
    try testing.expectEqual(@as(usize, 0), replyLineRowCount("```", &state, 40));
    advanceReplyBlockState(&state, "```");
    try testing.expect(state.in_code);
    try testing.expect(!state.body_started);
    try testing.expectEqual(@as(usize, 1), replyLineRowCount("npm install", &state, 40));
    advanceReplyBlockState(&state, "npm install");
    try testing.expect(state.body_started);
    try testing.expectEqual(@as(usize, 0), replyLineRowCount("```", &state, 40));
    advanceReplyBlockState(&state, "```");
    try testing.expect(!state.in_code);
}

test "a header cell is bold and a table border takes the border role" {
    var state = ReplyBlockState{};
    var lines = std.mem.splitScalar(u8, "| Name | Value |\n|---|---|\n| a | b |", '\n');
    prepareReplyTable(&state, lines, 80);
    var layout: ReplyLayout = undefined;
    const flags = RenderFlags{ .color = true, .code = true, .links = true, .paths = true, .lists = true };
    layout.build(lines.next().?, &state, 80, flags);
    try testing.expectEqual(@as(usize, 2), layout.row_count);
    const text = layout.buf.text[0..layout.buf.len];
    const name_at = std.mem.indexOf(u8, text, "Name").?;
    try testing.expect((layout.buf.style[name_at] & ATTR_BOLD) != 0);
    const border_at = std.mem.indexOf(u8, text, "\xe2\x94\x8c").?;
    try testing.expectEqual(TINT_BORDER, layout.buf.style[border_at] >> TINT_SHIFT);
}

test "inline code, links and list markers take their roles" {
    var state = ReplyBlockState{};
    var layout: ReplyLayout = undefined;
    const flags = RenderFlags{ .color = true, .code = true, .links = true, .paths = true, .lists = true };
    layout.build("- use `zig build` and [docs](https://x.dev)", &state, 80, flags);
    const text = layout.buf.text[0..layout.buf.len];
    const code_at = std.mem.indexOf(u8, text, "zig build").?;
    try testing.expectEqual(TINT_INLINE_CODE, layout.buf.style[code_at] >> TINT_SHIFT);
    const label_at = std.mem.indexOf(u8, text, "docs").?;
    try testing.expectEqual(TINT_LINK, layout.buf.style[label_at] >> TINT_SHIFT);
    const url_at = std.mem.indexOf(u8, text, "https://x.dev").?;
    try testing.expectEqual(ATTR_DIM, layout.buf.style[url_at]);
    const marker_at = std.mem.indexOf(u8, text, "-").?;
    try testing.expectEqual(ATTR_DIM, layout.buf.style[marker_at]);
}

test "code is highlighted only in the signal roles: numbers stay plain" {
    var buf: StyledBuf(256) = .{};
    const flags = RenderFlags{ .color = true, .code = true };
    buildCode(&buf, "x = 42 # note \"q\"", .python, flags);
    const text = buf.text[0..buf.len];
    try testing.expectEqual(@as(u8, 0), buf.style[std.mem.indexOf(u8, text, "42").?]);
    try testing.expectEqual(TINT_COMMENT, buf.style[std.mem.indexOf(u8, text, "# note").?] >> TINT_SHIFT);
    // `//` is floor division in Python, not a comment.
    buf.len = 0;
    buildCode(&buf, "def f(): return a // b", .python, flags);
    try testing.expectEqual(TINT_KEYWORD, buf.style[0] >> TINT_SHIFT);
    try testing.expectEqual(@as(u8, 0), buf.style[std.mem.indexOf(u8, buf.text[0..buf.len], "//").?]);
}

test "prose with a URL in it is not mistaken for code" {
    try testing.expect(!looksLikeStandaloneCodeLine("See [the docs](https://example.com/docs) for more."));
    try testing.expect(looksLikeStandaloneCodeLine("let x = 1; // note"));
}

test "writeStyledLine paints a streamed fence as its label and closes it with nothing" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    var state = MarkdownRenderState{};
    advanceMarkdownStateForLine("```zig", &state);
    try writeStyledLine(out.writer(), "```zig", test_plain_options, &state);
    try testing.expectEqualStrings("zig", out.items());
    out.clearRetainingCapacity();
    try writeStyledLine(out.writer(), "const x = 1;", test_plain_options, &state);
    try testing.expectEqualStrings("  const x = 1;", out.items());
    out.clearRetainingCapacity();
    advanceMarkdownStateForLine("```", &state);
    try writeStyledLine(out.writer(), "```", test_plain_options, &state);
    try testing.expectEqualStrings("", out.items());
}

test "a code span may hold a backtick when fenced by two" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try testLayoutText("use ``a ` b`` here", 80, &out);
    try testing.expectEqualStrings("use a ` b here\n", out.items());
}
