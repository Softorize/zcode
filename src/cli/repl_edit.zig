const std = @import("std");
const rt = @import("zcode_runtime");
const repl_spinner = @import("repl_spinner.zig");
const repl_markdown = @import("repl_markdown.zig");
const parse_helpers = @import("../core/parse_helpers.zig");
const word_diff = @import("../core/word_diff.zig");
const env = @import("../core/env.zig");
const figures = @import("../core/figures.zig");
const ui_theme = @import("../core/ui_theme.zig");
const wcwidth = @import("../core/wcwidth.zig");
const ask_presentation = @import("../core/ask_presentation.zig");

/// Whether diff-content syntax highlighting is enabled, gated by
/// CLAUDE_CODE_SYNTAX_HIGHLIGHT (parity with the reference's
/// StructuredDiff/colorDiff.ts toggle).
///
/// Default-on to preserve zcode's existing behaviour (context and solo
/// +/- diff lines have always been highlighted); the env var is the
/// override. CLAUDE_CODE_SYNTAX_HIGHLIGHT=0/false/no/off turns it OFF;
/// any other value -- including =1/true and unset -- keeps it ON. This
/// is the documented deliberate deviation from the reference, which
/// gates the feature OFF by default; matching their default would be a
/// visible regression for zcode users who already get highlighted diffs.
///
/// Read once per diff block and threaded down to writeDiffCodeLine so
/// the per-line render path never touches the environment.
pub fn syntaxHighlightEnabled() bool {
    return !env.isEnvDefinedFalsy("CLAUDE_CODE_SYNTAX_HIGHLIGHT");
}

const render_options = .{
    .color_enabled = true,
    .highlight_code_blocks = true,
};

const MAX_DIFF_FILES: usize = 3;
const MAX_HUNKS_PER_FILE: usize = 3;
const MAX_LINES_PER_HUNK: usize = 12;

const Tone = enum {
    neutral,
    warning,
    failure,
    accent,
    /// An added line of a diff.
    added,
    /// A removed line of a diff.
    removed,
};

const DiffStats = struct {
    added: usize = 0,
    removed: usize = 0,
    hunks: usize = 0,
    new_file: bool = false,
    deleted_file: bool = false,
};

const ToolSections = struct {
    command: ?[]const u8 = null,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    footer: []const u8 = "",
    exit_code: ?i32 = null,
    is_error: bool = false,
};

// ── Brand transcript shapes ──
//
// A tool call reaches the transcript as plain rows: colour is stripped when a
// block is persisted, and `repl_render.renderBrandTranscriptRow` paints the
// rows again from their shape on every full repaint. These constants are that
// shared shape, so the formatter here and the painter there cannot drift:
//
//   ● Name(args)                         the call: bullet, name, muted args
//     └  412 lines                       one result row that says something
//        more output                     later rows line up under its text
//        … +9 lines (ctrl+o to expand)   what was left out
//
// A failed call's first result row opens with `FAILED_MARK`; the painter
// turns the call's bullet rose for it. A call that waits for approval ends
// its call row with `APPROVAL_PENDING_SUFFIX` and gets a sand bullet.

/// The first result row hangs off the connector.
pub const RESULT_FIRST_PREFIX = "  " ++ figures.CONNECTOR ++ "  ";
/// Every later result row lines up under the first one's text.
pub const RESULT_NEXT_PREFIX = "     ";
/// Opens the first result row of a call that failed. U+2717.
pub const FAILED_MARK = "\xe2\x9c\x97";
/// Opens the row that counts what a block left out.
pub const MORE_PREFIX = figures.ELLIPSIS ++ " +";
/// Stands between two hunks of one change, under the line numbers. U+22EE.
pub const GAP_ROW = "\xe2\x8b\xae";
/// What an older build wrote there; still painted as a gap.
pub const GAP_ROW_ASCII = "...";

/// The gap row's text for a line-number column `width` digits wide: the
/// mark under the numbers' last digit.
fn gapRowText(buf: []u8, width: usize) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    w.splatByteAll(' ', width -| 1) catch return GAP_ROW;
    w.writeAll(GAP_ROW) catch return GAP_ROW;
    return w.buffered();
}
/// The minus in an edit's "+3 −1" result row. U+2212.
pub const MINUS_SIGN = "\xe2\x88\x92";
/// Ends the call row of a call that is waiting for the user's decision.
pub const APPROVAL_PENDING_SUFFIX = "  needs approval";
/// Checklist marks: open, in progress, done. U+25A1, U+25A0, U+2713. Done
/// is a tick: an "x" reads as the failure mark.
pub const TODO_PENDING_MARK = "\xe2\x96\xa1";
pub const TODO_ACTIVE_MARK = "\xe2\x96\xa0";
pub const TODO_DONE_MARK = "\xe2\x9c\x93";

const TOOL_ERROR_MARKER = "[tool_error=true]";

/// Blocks whose later rows are numbered changed lines.
pub fn isDiffBlockName(name: []const u8) bool {
    return std.mem.eql(u8, name, "Edit") or std.mem.eql(u8, name, "Write") or std.mem.eql(u8, name, "Diff");
}

/// Blocks whose rows are a checklist.
pub fn isChecklistBlockName(name: []const u8) bool {
    return std.mem.eql(u8, name, "Todos") or std.mem.eql(u8, name, "TaskList");
}

/// The call row of a tool call that is waiting for approval:
/// "● Name(args)  needs approval". The painter gives it a sand bullet.
pub fn formatPendingToolCall(out: []u8, tool_name: []const u8, tool_detail: []const u8) []const u8 {
    var fbs = std.Io.Writer.fixed(out);
    const name = canonicalToolDisplayName(tool_name);
    const cols = repl_spinner.terminalCols();
    const room = if (cols > APPROVAL_PENDING_SUFFIX.len + 20) cols - APPROVAL_PENDING_SUFFIX.len else 20;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const is_path = tool_detail.len > 0 and tool_detail[0] == '/';
    const args = if (is_path) displayPathInto(&path_buf, tool_detail) else tool_detail;
    writeCallRowNoNewline(&fbs, name, args, room, if (is_path) .middle else .end, .pending) catch return out[0..fbs.end];
    fbs.writeAll(toneColor(.warning)) catch {};
    fbs.writeAll(APPROVAL_PENDING_SUFFIX) catch {};
    fbs.writeAll(sgr(.reset)) catch {};
    return out[0..fbs.end];
}

/// A call that never ran -- the user said no, a rule or a guard refused it,
/// or its arguments were rejected before it started: "● Name(args)" with a
/// rose bullet, then one "✗ <why>" row. Without it such a call left no trace
/// in the transcript at all.
pub fn formatRefusedToolBlock(out: *[8192]u8, tool_name: []const u8, tool_detail: []const u8, output: []const u8) []const u8 {
    var fbs = std.Io.Writer.fixed(out);
    writeRefusedToolBlock(&fbs, tool_name, tool_detail, output, repl_spinner.terminalCols()) catch {};
    return wholeRows(out[0..fbs.end]);
}

fn writeRefusedToolBlock(w: *std.Io.Writer, tool_name: []const u8, tool_detail: []const u8, output: []const u8, cols: usize) !void {
    const name = canonicalToolDisplayName(tool_name);
    var args_buf: [512]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const is_path = tool_detail.len > 0 and tool_detail[0] == '/';
    const args = if (std.mem.eql(u8, name, "Bash"))
        bashCallArgs(&args_buf, tool_detail)
    else if (is_path)
        displayPathInto(&path_buf, tool_detail)
    else
        tool_detail;
    try writeCallRow(w, name, args, cols, if (is_path) .middle else .end, .failed);
    var r: Results = .{ .w = w, .cols = cols };
    var reason_buf: [256]u8 = undefined;
    try r.failure(refusalReason(&reason_buf, output));
}

/// Why a call did not run, in a few plain words, from what the refusal
/// said to the model: "denied" when the user said no, "not run: <why>" for
/// a dispatch guard, otherwise the first sentence of the message.
pub fn refusalReason(buf: []u8, output: []const u8) []const u8 {
    const text = std.mem.trim(u8, withoutToolErrorMarker(output), " \t\r\n");
    if (text.len == 0) return "not run";
    if (repl_markdown.startsWithIgnoreCase(text, "denied by user")) return "denied";
    if (std.mem.startsWith(u8, text, "[BLOCKED]")) {
        const marker = "cannot run: ";
        const at = std.mem.indexOf(u8, text, marker) orelse return "not run";
        const why = firstSentence(firstLine(text[at + marker.len ..]));
        if (why.len == 0) return "not run";
        return std.fmt.bufPrint(buf, "not run: {s}", .{why}) catch "not run";
    }
    // ExitPlanMode outside plan mode.
    if (std.mem.indexOf(u8, text, "only valid while planning") != null) return "not in planning mode";
    // An AskUserQuestion question dismissed with esc: its `question=` line
    // comes right before the note, and is what was left unanswered.
    if (std.mem.indexOf(u8, text, ask_presentation.DECLINED_NOTE)) |at| {
        const marker = "question=";
        if (std.mem.lastIndexOf(u8, text[0..at], marker)) |q_at| {
            const question = firstLine(text[q_at + marker.len .. at]);
            if (question.len > 0) return std.fmt.bufPrint(buf, "not answered: {s}", .{question}) catch "not answered";
        }
        return "not answered";
    }
    var line = firstLine(text);
    if (repl_markdown.startsWithIgnoreCase(line, "error: ")) line = line["error: ".len..];
    const sentence = firstSentence(line);
    return if (sentence.len > 0) sentence else "not run";
}

/// `text` up to the end of its first sentence, without the full stop.
fn firstSentence(text: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, text, ". ") orelse text.len;
    return std.mem.trimEnd(u8, std.mem.trim(u8, text[0..end], " \t"), ".");
}

const MAX_EDIT_ROWS: usize = 16;
const MAX_WRITE_ROWS: usize = 10;
const EDIT_CONTEXT_LINES: usize = 2;
const MAX_EDIT_LINES: usize = 256;
/// Most lines a side `lineDiff` diffs exactly (see there).
pub const LCS_MAX_LINES: usize = 96;

pub fn formatEditBlock(out: *[8192]u8, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize, success: bool) []const u8 {
    var fbs = std.Io.Writer.fixed(out);
    writeEditBlock(&fbs, path, old_text, new_text, start_line, success, repl_spinner.terminalCols()) catch {};
    return wholeRows(out[0..fbs.end]);
}

/// The block an edit WILL produce, for the approval dialog, before the file
/// is changed: the same rows, numbers and context the transcript shows once
/// it is applied (the lines around the change are read from the file as it
/// is now, around the old text). `path` must open from the working
/// directory.
pub fn formatEditPreview(out: *[8192]u8, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize) []const u8 {
    var fbs = std.Io.Writer.fixed(out);
    writeEditBlockFor(&fbs, path, old_text, new_text, start_line, true, repl_spinner.terminalCols(), .before) catch {};
    return wholeRows(out[0..fbs.end]);
}

/// Whether the file on disk holds an edit's text before or after it.
const FileState = enum { before, after };

fn writeEditBlock(w: *std.Io.Writer, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize, success: bool, cols: usize) !void {
    return writeEditBlockFor(w, path, old_text, new_text, start_line, success, cols, .after);
}

fn writeEditBlockFor(w: *std.Io.Writer, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize, success: bool, cols: usize, file_state: FileState) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const display_path = displayPathInto(&path_buf, path);
    // A write replaces nothing, so it has no removed side. It used to be
    // recognised only when BOTH sides were empty, which meant a Write the
    // model made could not show what it had written -- the card said "new
    // file created" and the content never appeared on screen at all, so the
    // only way to see what a tool call had put in a file was to open the
    // file. An edit shows its new lines; a write has to as well.
    const is_write = old_text.len == 0;
    try writeCallRow(w, if (is_write) "Write" else "Edit", display_path, cols, .middle, if (success) .ok else .failed);

    var r: Results = .{ .w = w, .cols = cols };
    if (!success) return r.failure(if (is_write) "not written" else "not applied");

    const lang = detectLangFromPath(path);
    const syntax_on = syntaxHighlightEnabled();
    if (is_write) return writeWriteRows(&r, new_text, lang, syntax_on);
    return writeEditRows(&r, path, old_text, new_text, start_line, lang, syntax_on, file_state);
}

/// A write: how many lines it put in the file, then the first of them.
fn writeWriteRows(r: *Results, content: []const u8, lang: repl_markdown.CodeLang, syntax_on: bool) !void {
    const body = withoutFinalNewline(content);
    if (body.len == 0) return r.row("wrote an empty file", .neutral);
    const total = countLogicalLines(body);
    var summary_buf: [64]u8 = undefined;
    try r.rowClean(std.fmt.bufPrint(&summary_buf, "wrote {d} {s}", .{ total, parse_helpers.plural(total, "line", "lines") }) catch "wrote the file", .neutral);

    const show = rowsToShow(total, MAX_WRITE_ROWS);
    const width = digitCount(show);
    var it = std.mem.splitScalar(u8, body, '\n');
    var num: usize = 1;
    while (it.next()) |line| : (num += 1) {
        if (num > show) break;
        try writeDiffCodeLine(r, .add, num, width, line, lang, syntax_on);
    }
    try r.more(total - show, false);
}

const DiffOp = enum(u2) { equal, remove, add };

const EditRow = struct {
    kind: DiffLineKind,
    num: usize,
    text: []const u8,
};

/// An edit: "+N −M", then the changed lines with a little context around
/// them, numbered as they are in the file.
fn writeEditRows(
    r: *Results,
    path: []const u8,
    old_text: []const u8,
    new_text: []const u8,
    start_line: usize,
    lang: repl_markdown.CodeLang,
    syntax_on: bool,
    file_state: FileState,
) !void {
    var old_buf: [MAX_EDIT_LINES][]const u8 = undefined;
    var new_buf: [MAX_EDIT_LINES][]const u8 = undefined;
    const old_lines = splitLinesInto(&old_buf, withoutFinalNewline(old_text));
    const new_lines = splitLinesInto(&new_buf, withoutFinalNewline(new_text));

    var ops_buf: [2 * MAX_EDIT_LINES]DiffOp = undefined;
    const ops = lineDiff(&ops_buf, old_lines.lines, new_lines.lines);

    var added: usize = new_lines.total - new_lines.lines.len;
    var removed: usize = old_lines.total - old_lines.lines.len;
    for (ops) |op| switch (op) {
        .add => added += 1,
        .remove => removed += 1,
        .equal => {},
    };
    var summary_buf: [64]u8 = undefined;
    try r.rowClean(std.fmt.bufPrint(&summary_buf, "+{d} " ++ MINUS_SIGN ++ "{d}", .{ added, removed }) catch "changed", .neutral);

    // The lines around the change come from the file itself, which holds
    // the new text once the edit is applied (the old text before, for the
    // approval preview). They are used only when the file really has that
    // text at `start_line`; otherwise the numbers would be a guess.
    const first_line = @max(start_line, 1);
    const on_disk = switch (file_state) {
        .after => new_lines,
        .before => old_lines,
    };
    var file_bytes: ?[]u8 = null;
    defer if (file_bytes) |bytes| rt.gpa.free(bytes);
    if (on_disk.lines.len > 0 and on_disk.total == on_disk.lines.len) {
        file_bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, rt.gpa, .limited(4 << 20)) catch null;
    }
    const around: FileContext = if (file_bytes) |bytes| fileContext(bytes, first_line, on_disk.lines) else .{};

    var rows_buf: [2 * MAX_EDIT_LINES + 2 * EDIT_CONTEXT_LINES]EditRow = undefined;
    var n: usize = 0;
    for (around.before[0..around.before_len], 0..) |line, i| {
        rows_buf[n] = .{ .kind = .context, .num = first_line - around.before_len + i, .text = line };
        n += 1;
    }
    // One number column, in the new file's numbering: a removed line is
    // numbered where it stood among the lines around it (a run of removals
    // counts on from the line the run replaces), so the column never runs
    // backwards or repeats a context line's number after an earlier hunk
    // has shifted the file.
    var new_num = first_line;
    var removed_in_run: usize = 0;
    var oi: usize = 0;
    var ni: usize = 0;
    for (ops) |op| {
        if (op != .remove) removed_in_run = 0;
        switch (op) {
            .equal => {
                rows_buf[n] = .{ .kind = .context, .num = new_num, .text = new_lines.lines[ni] };
                oi += 1;
                ni += 1;
                new_num += 1;
            },
            .remove => {
                rows_buf[n] = .{ .kind = .remove, .num = new_num + removed_in_run, .text = old_lines.lines[oi] };
                oi += 1;
                removed_in_run += 1;
            },
            .add => {
                rows_buf[n] = .{ .kind = .add, .num = new_num, .text = new_lines.lines[ni] };
                ni += 1;
                new_num += 1;
            },
        }
        n += 1;
    }
    for (around.after[0..around.after_len], 0..) |line, i| {
        rows_buf[n] = .{ .kind = .context, .num = new_num + i, .text = line };
        n += 1;
    }
    const rows = rows_buf[0..n];

    // Keep every changed line and the context within EDIT_CONTEXT_LINES of
    // one; a longer unchanged stretch between two changes becomes a gap.
    var keep: [rows_buf.len]bool = @splat(false);
    for (rows, 0..) |row, i| {
        if (row.kind == .context) continue;
        const lo = i -| EDIT_CONTEXT_LINES;
        const hi = @min(rows.len, i + EDIT_CONTEXT_LINES + 1);
        for (lo..hi) |k| keep[k] = true;
    }

    var widest: usize = 1;
    for (rows, 0..) |row, i| {
        if (keep[i]) widest = @max(widest, row.num);
    }
    const width = digitCount(widest);

    var shown: usize = 0;
    var hidden: usize = 0;
    var skipped = false;
    for (rows, 0..) |row, i| {
        if (!keep[i]) {
            skipped = true;
            continue;
        }
        if (shown >= MAX_EDIT_ROWS) {
            hidden += 1;
            continue;
        }
        if (skipped and shown > 0) {
            var gap_buf: [32]u8 = undefined;
            try r.rowClean(gapRowText(&gap_buf, width), .neutral);
            shown += 1;
        }
        skipped = false;
        try writeDiffCodeLine(r, row.kind, row.num, width, row.text, lang, syntax_on);
        shown += 1;
    }
    try r.more(hidden, false);
}

const FileContext = struct {
    before: [EDIT_CONTEXT_LINES][]const u8 = undefined,
    before_len: usize = 0,
    after: [EDIT_CONTEXT_LINES][]const u8 = undefined,
    after_len: usize = 0,
};

/// The file's lines just before and just after an edit that put `new_lines`
/// at `start_line`, or nothing when the file does not hold them there.
fn fileContext(bytes: []const u8, start_line: usize, new_lines: []const []const u8) FileContext {
    var ctx: FileContext = .{};
    const first_idx = start_line - 1;
    const end_idx = first_idx + new_lines.len;
    var ring: [EDIT_CONTEXT_LINES][]const u8 = undefined;
    var seen: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    var idx: usize = 0;
    while (it.next()) |raw| : (idx += 1) {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (idx < first_idx) {
            ring[idx % EDIT_CONTEXT_LINES] = line;
            seen += 1;
            continue;
        }
        if (idx < end_idx) {
            if (!std.mem.eql(u8, line, std.mem.trimEnd(u8, new_lines[idx - first_idx], "\r"))) return .{};
            continue;
        }
        // A file ending in a newline yields one empty piece past its last line.
        if (it.peek() == null and line.len == 0) break;
        if (ctx.after_len >= EDIT_CONTEXT_LINES) break;
        ctx.after[ctx.after_len] = line;
        ctx.after_len += 1;
    }
    if (idx < end_idx) return .{};
    const take = @min(seen, EDIT_CONTEXT_LINES);
    for (0..take) |i| {
        const line_idx = first_idx - take + i;
        ctx.before[i] = ring[line_idx % EDIT_CONTEXT_LINES];
    }
    ctx.before_len = take;
    return ctx;
}

const SplitLines = struct {
    lines: []const []const u8,
    total: usize,
};

fn splitLinesInto(buf: [][]const u8, text: []const u8) SplitLines {
    if (text.len == 0) return .{ .lines = buf[0..0], .total = 0 };
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    var total: usize = 0;
    while (it.next()) |line| {
        total += 1;
        if (n < buf.len) {
            buf[n] = line;
            n += 1;
        }
    }
    return .{ .lines = buf[0..n], .total = total };
}

/// A line diff of `a` against `b`: unchanged lines, then within each change
/// the removed lines before the added ones. Exact (longest common
/// subsequence) for changes up to LCS_MAX_LINES lines a side; a larger
/// change keeps its common first and last lines and replaces the rest.
fn lineDiff(out: []DiffOp, a: []const []const u8, b: []const []const u8) []DiffOp {
    var n: usize = 0;
    var pre: usize = 0;
    while (pre < a.len and pre < b.len and std.mem.eql(u8, a[pre], b[pre])) pre += 1;
    var suf: usize = 0;
    while (suf < a.len - pre and suf < b.len - pre and std.mem.eql(u8, a[a.len - 1 - suf], b[b.len - 1 - suf])) suf += 1;
    const am = a[pre .. a.len - suf];
    const bm = b[pre .. b.len - suf];

    for (0..pre) |_| {
        out[n] = .equal;
        n += 1;
    }
    if (am.len > 0 and bm.len > 0 and am.len <= LCS_MAX_LINES and bm.len <= LCS_MAX_LINES) {
        // table[i * stride + j] = length of the longest common subsequence
        // of am[i..] and bm[j..].
        var table: [(LCS_MAX_LINES + 1) * (LCS_MAX_LINES + 1)]u8 = undefined;
        const stride = bm.len + 1;
        var i: usize = am.len + 1;
        while (i > 0) {
            i -= 1;
            var j: usize = bm.len + 1;
            while (j > 0) {
                j -= 1;
                table[i * stride + j] = if (i == am.len or j == bm.len)
                    0
                else if (std.mem.eql(u8, am[i], bm[j]))
                    table[(i + 1) * stride + j + 1] + 1
                else
                    @max(table[(i + 1) * stride + j], table[i * stride + j + 1]);
            }
        }
        i = 0;
        var j: usize = 0;
        while (i < am.len and j < bm.len) {
            if (std.mem.eql(u8, am[i], bm[j])) {
                out[n] = .equal;
                i += 1;
                j += 1;
            } else if (table[(i + 1) * stride + j] >= table[i * stride + j + 1]) {
                out[n] = .remove;
                i += 1;
            } else {
                out[n] = .add;
                j += 1;
            }
            n += 1;
        }
        while (i < am.len) : (i += 1) {
            out[n] = .remove;
            n += 1;
        }
        while (j < bm.len) : (j += 1) {
            out[n] = .add;
            n += 1;
        }
    } else {
        for (am) |_| {
            out[n] = .remove;
            n += 1;
        }
        for (bm) |_| {
            out[n] = .add;
            n += 1;
        }
    }
    for (0..suf) |_| {
        out[n] = .equal;
        n += 1;
    }
    return out[0..n];
}

pub fn clipPathForDisplay(path: []const u8, max_cols: usize) []const u8 {
    const budget = if (max_cols > 26) max_cols - 26 else 48;
    if (path.len <= budget) return path;
    return path[path.len - budget ..];
}

pub fn formatDiffBlock(out: *[8192]u8, diff_text: []const u8) []const u8 {
    var fbs = std.Io.Writer.fixed(out);
    const w = &fbs;

    const cols = repl_spinner.terminalCols();
    var cursor: usize = 0;
    var rendered_files: usize = 0;
    var omitted_files: usize = 0;
    var found_sections = false;

    while (std.mem.indexOfPos(u8, diff_text, cursor, "diff --git ")) |start| {
        found_sections = true;
        const next = std.mem.indexOfPos(u8, diff_text, start + 1, "\ndiff --git ");
        const section_end = if (next) |idx| idx + 1 else diff_text.len;
        const section = diff_text[start..section_end];
        cursor = section_end;

        if (rendered_files >= MAX_DIFF_FILES) {
            omitted_files += 1;
            continue;
        }

        renderDiffSection(w, section, cols) catch return wholeRows(out[0..fbs.end]);
        rendered_files += 1;
    }

    if (!found_sections) {
        renderFallbackDiff(w, diff_text, cols) catch {};
        return wholeRows(out[0..fbs.end]);
    }

    if (omitted_files > 0) {
        var omitted_buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&omitted_buf, "{s} +{d} more {s}", .{ figures.ELLIPSIS, omitted_files, parse_helpers.plural(omitted_files, "file", "files") }) catch GAP_ROW;
        var r: Results = .{ .w = w, .cols = cols, .rows = 1 };
        r.rowClean(line, .neutral) catch {};
    }

    return wholeRows(out[0..fbs.end]);
}

pub fn formatToolOutputBlock(out: *[8192]u8, tool_name: []const u8, tool_detail: []const u8, output: []const u8) []const u8 {
    var fbs = std.Io.Writer.fixed(out);
    writeToolOutputBlock(&fbs, tool_name, tool_detail, output, repl_spinner.terminalCols()) catch {};
    return wholeRows(out[0..fbs.end]);
}

fn writeToolOutputBlock(w: *std.Io.Writer, tool_name: []const u8, tool_detail: []const u8, output: []const u8, cols: usize) !void {
    const name = canonicalToolDisplayName(tool_name);
    if (std.mem.eql(u8, name, "Bash")) {
        // Only Bash's `tool_detail` IS a command. Every other tool's detail
        // is a path or a pattern, and handing it to `parseToolSections` would
        // make it read a command into a `Read`.
        const sections = parseToolSections(output, tool_detail);
        return writeBashBlock(w, tool_detail, &sections, cols);
    }
    if (std.mem.eql(u8, name, "Read")) return writeReadBlock(w, tool_detail, output, cols);
    if (std.mem.eql(u8, name, "Glob")) return writeGlobBlock(w, tool_detail, output, cols);
    if (std.mem.eql(u8, name, "Grep")) return writeGrepBlock(w, tool_detail, output, cols);
    if (std.mem.eql(u8, name, "Write")) return writeWriteBlock(w, tool_detail, output, cols);
    // An edit that applied is drawn by `formatEditBlock`; one that reaches
    // this block did not, and what the tool said is why.
    if (std.mem.eql(u8, name, "Edit")) return writeFailedEditBlock(w, tool_detail, output, cols);
    if (std.mem.eql(u8, name, "Agent")) return writeAgentBlock(w, tool_detail, output, cols);
    if (std.mem.eql(u8, name, "Todos")) return writeTodoBlock(w, tool_detail, output, cols);
    if (std.mem.eql(u8, name, "AskUserQuestion")) {
        if (try writeAskAnswersBlock(w, output, cols)) return;
    }
    if (std.mem.eql(u8, name, "TaskList")) {
        if (try writeTaskListBlock(w, output, cols)) return;
    }
    if (std.mem.startsWith(u8, tool_name, "mcp__")) {
        // "mcp__server__tool" reads as "server · tool", and a JSON object
        // of arguments as "key: value, ...".
        const rest = tool_name["mcp__".len..];
        var name_buf: [160]u8 = undefined;
        const display = if (std.mem.indexOf(u8, rest, "__")) |sep|
            std.fmt.bufPrint(&name_buf, "{s} \xc2\xb7 {s}", .{ rest[0..sep], rest[sep + 2 ..] }) catch tool_name
        else
            rest;
        var args_buf: [512]u8 = undefined;
        return writeGenericBlock(w, display, jsonArgsInline(&args_buf, tool_detail), output, cols);
    }
    return writeGenericBlock(w, name, tool_detail, output, cols);
}

/// A JSON object of arguments as `key: value, ...` (strings quoted); other
/// text with its lines joined by ", ", so `k=v` lines stay apart on one row.
fn jsonArgsInline(out: []u8, text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') {
        if (std.mem.indexOfScalar(u8, trimmed, '\n') == null) return trimmed;
        var lines_out = std.Io.Writer.fixed(out);
        var it = std.mem.splitScalar(u8, trimmed, '\n');
        var first = true;
        while (it.next()) |line| {
            const piece = std.mem.trim(u8, line, " \t\r");
            if (piece.len == 0) continue;
            if (!first) lines_out.writeAll(", ") catch break;
            first = false;
            lines_out.writeAll(piece) catch break;
        }
        return out[0..lines_out.end];
    }
    var arena_buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
    const parsed = rt.json_safe.parseFromSlice(std.json.Value, fba.allocator(), trimmed, .{}) catch return text;
    if (parsed.value != .object) return text;
    var fbs = std.Io.Writer.fixed(out);
    var it = parsed.value.object.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first) fbs.writeAll(", ") catch break;
        first = false;
        fbs.print("{s}: ", .{entry.key_ptr.*}) catch break;
        switch (entry.value_ptr.*) {
            .string => |v| fbs.print("\"{s}\"", .{v}) catch break,
            .integer => |v| fbs.print("{d}", .{v}) catch break,
            .bool => |v| fbs.writeAll(if (v) "true" else "false") catch break,
            .null => fbs.writeAll("null") catch break,
            else => fbs.writeAll(figures.ELLIPSIS) catch break,
        }
    }
    return out[0..fbs.end];
}

const MAX_BASH_LINES_SUCCESS: usize = 3;
const MAX_BASH_LINES_ERROR: usize = 5;
const MAX_GENERIC_LINES: usize = 3;
const MAX_HITS: usize = 5;

/// Bash: the command; then its output, plain and muted, with a connector
/// on the first line only. A failure says how it ended ("✗ exit 1") and
/// shows what the command said on the way out.
fn writeBashBlock(w: *std.Io.Writer, detail: []const u8, sections: *const ToolSections, cols: usize) !void {
    var args_buf: [512]u8 = undefined;
    const command = sections.command orelse detail;
    try writeCallRow(w, "Bash", bashCallArgs(&args_buf, command), cols, .end, if (sections.is_error) .failed else .ok);

    var r: Results = .{ .w = w, .cols = cols };
    const stdout = sections.stdout;
    const stderr = sections.stderr;

    if (std.mem.startsWith(u8, std.mem.trimStart(u8, stdout, " \t\r\n"), "[backgrounded]")) {
        var bg_buf: [96]u8 = undefined;
        const text = if (bracketValue(stdout, "[pid=")) |pid|
            std.fmt.bufPrint(&bg_buf, "running in the background \xc2\xb7 pid {s}", .{pid}) catch "running in the background"
        else
            "running in the background";
        return r.row(text, .neutral);
    }

    if (sections.is_error) {
        var label_buf: [64]u8 = undefined;
        try r.failure(bashFailureLabel(&label_buf, sections));
        const said = if (stderr.len > 0) stderr else stdout;
        return r.lines(&.{said}, .failure, MAX_BASH_LINES_ERROR);
    }

    if (std.mem.trim(u8, stdout, " \t\r\n").len == 0 and std.mem.trim(u8, stderr, " \t\r\n").len == 0) {
        return r.row("no output", .neutral);
    }
    try r.lines(&.{ stdout, stderr }, .neutral, MAX_BASH_LINES_SUCCESS);
}

fn bashFailureLabel(buf: []u8, sections: *const ToolSections) []const u8 {
    if (sections.exit_code) |code| {
        if (code != 0) return std.fmt.bufPrint(buf, "exit {d}", .{code}) catch "failed";
    }
    if (std.mem.indexOf(u8, sections.footer, "[timeout=")) |idx| {
        const after = sections.footer[idx + "[timeout=".len ..];
        const end = std.mem.indexOfScalar(u8, after, ']') orelse after.len;
        return std.fmt.bufPrint(buf, "timed out after {s}", .{after[0..end]}) catch "timed out";
    }
    if (std.mem.indexOf(u8, sections.footer, "cancelled") != null) return "interrupted";
    return "failed";
}

/// The command as the call row shows it: a leading `# label` when the
/// command has one, otherwise its first line.
fn bashCallArgs(buf: []u8, command: []const u8) []const u8 {
    if (parse_helpers.extractBashCommentLabel(command)) |label| return label;
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    const first = std.mem.trimEnd(u8, std.mem.sliceTo(trimmed, '\n'), " \t\r");
    if (first.len == trimmed.len) return first;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ first, figures.ELLIPSIS }) catch first;
}

/// The value of a `[key=value]` line, e.g. `[pid=123]`.
fn bracketValue(text: []const u8, key: []const u8) ?[]const u8 {
    const idx = std.mem.indexOf(u8, text, key) orelse return null;
    const after = text[idx + key.len ..];
    const end = std.mem.indexOfScalar(u8, after, ']') orelse return null;
    return after[0..end];
}

/// Read: the path, and how many lines came back. Nothing else.
fn writeReadBlock(w: *std.Io.Writer, path: []const u8, output: []const u8, cols: usize) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const numbered = countNumberedLines(output);
    const failed = numbered == 0 and toolOutputLooksFailed(output);
    try writeCallRow(w, "Read", displayPathInto(&path_buf, path), cols, .middle, if (failed) .failed else .ok);
    var r: Results = .{ .w = w, .cols = cols };

    var count_buf: [48]u8 = undefined;
    if (numbered > 0) {
        return r.rowClean(std.fmt.bufPrint(&count_buf, "{d} {s}", .{ numbered, parse_helpers.plural(numbered, "line", "lines") }) catch "read", .neutral);
    }
    if (std.mem.indexOf(u8, output, "exists but is empty") != null) return r.row("empty file", .neutral);
    if (std.mem.indexOf(u8, output, "unchanged since your earlier Read") != null) return r.row("unchanged since the last read", .neutral);
    if (failed) return r.failure(firstLine(withoutToolErrorMarker(output)));
    const plain = countNonEmptyLines(output);
    if (plain == 0) return r.row("empty file", .neutral);
    try r.rowClean(std.fmt.bufPrint(&count_buf, "{d} {s}", .{ plain, parse_helpers.plural(plain, "line", "lines") }) catch "read", .neutral);
}

/// Lines in the Read tool's "   N→text" (or "N<TAB>text") gutter. The tool
/// numbers the empty piece after a file's final newline too ("10→" under a
/// nine-line file); that is not a line of the file, so a last numbered row
/// with nothing after its gutter is not counted.
fn countNumberedLines(output: []const u8) usize {
    var count: usize = 0;
    var last_empty = false;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |line| {
        const rest = std.mem.trimStart(u8, line, " ");
        var i: usize = 0;
        while (i < rest.len and std.ascii.isDigit(rest[i])) i += 1;
        if (i == 0) continue;
        const arrow = "\xe2\x86\x92";
        const gutter: usize = if (std.mem.startsWith(u8, rest[i..], arrow)) arrow.len else if (std.mem.startsWith(u8, rest[i..], "\t")) 1 else continue;
        count += 1;
        last_empty = std.mem.trimEnd(u8, rest[i + gutter ..], "\r").len == 0;
    }
    return if (last_empty and count > 1) count - 1 else count;
}

/// Glob: the pattern, how many files matched, then the first few.
fn writeGlobBlock(w: *std.Io.Writer, pattern: []const u8, output: []const u8, cols: usize) !void {
    var pattern_buf: [std.fs.max_path_bytes]u8 = undefined;
    try writeCallRow(w, "Glob", displayPathInto(&pattern_buf, pattern), cols, .middle, if (searchOutputFailed(output)) .failed else .ok);
    var r: Results = .{ .w = w, .cols = cols };
    if (searchOutputFailed(output)) return r.failure(firstLine(withoutToolErrorMarker(output)));
    if (startsWithAnyIgnoreCase(output, &.{ "no matches", "no files" })) return r.row("no files found", .neutral);

    var total: ?usize = null;
    var listed: usize = 0;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "Found ") and std.mem.indexOf(u8, line, " matching file") != null) {
            total = parseLeadingNumber(line["Found ".len..]);
            continue;
        }
        if (isNoteLine(line)) continue;
        listed += 1;
    }
    const count = total orelse listed;
    if (count == 0) return r.row("no files found", .neutral);

    var summary_buf: [48]u8 = undefined;
    try r.rowClean(std.fmt.bufPrint(&summary_buf, "{d} {s}", .{ count, parse_helpers.plural(count, "file", "files") }) catch "files", .neutral);
    var shown: usize = 0;
    const show = rowsToShow(count, MAX_HITS);
    it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        if (shown >= show) break;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or isNoteLine(line)) continue;
        if (std.mem.startsWith(u8, line, "Found ") and std.mem.indexOf(u8, line, " matching file") != null) continue;
        try r.path(line);
        shown += 1;
    }
    try r.more(count - shown, true);
}

/// A line a search tool adds about its result rather than a hit in it.
fn isNoteLine(line: []const u8) bool {
    return line[0] == '[' or std.mem.startsWith(u8, line, "...") or std.mem.startsWith(u8, line, "Total: ") or std.mem.eql(u8, line, "--");
}

const GrepStats = struct {
    matches: usize = 0,
    files: usize = 0,
    hits: usize = 0,
    has_counts: bool = false,
    paths_only: bool = true,
};

/// Count a Grep result in any of its output modes: "path:line:text"
/// (content), "path:count" (count) or "path" (files with matches).
fn grepStats(body: []const u8) GrepStats {
    var stats: GrepStats = .{};
    var last_file: []const u8 = "";
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0 or isNoteLine(line)) continue;
        stats.hits += 1;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
            stats.files += 1;
            continue;
        };
        stats.paths_only = false;
        const file = line[0..colon];
        const rest = line[colon + 1 ..];
        var digits: usize = 0;
        while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
        if (digits > 0 and digits == rest.len) {
            // "path:count"
            stats.has_counts = true;
            stats.matches += std.fmt.parseInt(usize, rest, 10) catch 1;
            stats.files += 1;
            continue;
        }
        stats.matches += 1;
        const all_digits = for (file) |ch| {
            if (!std.ascii.isDigit(ch)) break false;
        } else file.len > 0;
        // "N:text" from a search of one file names no file.
        const file_key = if (all_digits) "" else file;
        if (stats.files == 0 or !std.mem.eql(u8, file_key, last_file)) {
            stats.files += 1;
            last_file = file_key;
        }
    }
    return stats;
}

/// Grep: the pattern, how many matches in how many files, then the first
/// few hits.
fn writeGrepBlock(w: *std.Io.Writer, pattern: []const u8, output: []const u8, cols: usize) !void {
    try writeCallRow(w, "Grep", pattern, cols, .end, if (searchOutputFailed(output)) .failed else .ok);
    var r: Results = .{ .w = w, .cols = cols };
    const body = std.mem.trim(u8, withoutToolErrorMarker(output), " \t\r\n");
    if (searchOutputFailed(output)) {
        try r.failure(firstLine(body));
        return r.lines(&.{afterFirstLine(body)}, .failure, MAX_BASH_LINES_ERROR - 1);
    }
    if (body.len == 0 or startsWithAnyIgnoreCase(body, &.{"no matches"})) return r.row("no matches", .neutral);

    const stats = grepStats(body);
    if (stats.hits == 0) return r.row("no matches", .neutral);
    var summary_buf: [80]u8 = undefined;
    const summary = if (stats.paths_only)
        std.fmt.bufPrint(&summary_buf, "{d} {s}", .{ stats.files, parse_helpers.plural(stats.files, "file", "files") })
    else
        std.fmt.bufPrint(&summary_buf, "{d} {s} in {d} {s}", .{
            stats.matches,
            parse_helpers.plural(stats.matches, "match", "matches"),
            stats.files,
            parse_helpers.plural(stats.files, "file", "files"),
        });
    try r.rowClean(summary catch "matches", .neutral);

    var shown: usize = 0;
    const show = rowsToShow(stats.hits, MAX_HITS);
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        if (shown >= show) break;
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0 or isNoteLine(line)) continue;
        try r.hit(line);
        shown += 1;
    }
    try r.more(stats.hits - shown, true);
}

/// Write, when the call carried no content to show: the tool's own line.
fn writeWriteBlock(w: *std.Io.Writer, path: []const u8, output: []const u8, cols: usize) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try writeCallRow(w, "Write", displayPathInto(&path_buf, path), cols, .middle, if (toolOutputLooksFailed(output)) .failed else .ok);
    var r: Results = .{ .w = w, .cols = cols };
    if (toolOutputLooksFailed(output)) return r.failure(firstLine(withoutToolErrorMarker(output)));
    const first = firstLine(std.mem.trim(u8, output, " \t\r\n"));
    if (first.len == 0) return r.row("written", .neutral);
    try r.row(first, .neutral);
}

fn writeFailedEditBlock(w: *std.Io.Writer, path: []const u8, output: []const u8, cols: usize) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try writeCallRow(w, "Edit", displayPathInto(&path_buf, path), cols, .middle, .failed);
    var r: Results = .{ .w = w, .cols = cols };
    const body = std.mem.trim(u8, withoutToolErrorMarker(output), " \t\r\n");
    if (body.len == 0) return r.failure("not applied");
    try r.failure(firstLine(body));
    try r.lines(&.{afterFirstLine(body)}, .failure, MAX_BASH_LINES_ERROR - 1);
}

/// A sub-agent: its description, how it finished, then the start of its
/// answer.
fn writeAgentBlock(w: *std.Io.Writer, description: []const u8, output: []const u8, cols: usize) !void {
    const body = std.mem.trim(u8, withoutToolErrorMarker(output), " \t\r\n");
    const finished = std.mem.indexOf(u8, body, "subagent_rounds=") != null;
    try writeCallRow(w, "Agent", description, cols, .end, if (!finished and toolOutputLooksFailed(output)) .failed else .ok);
    var r: Results = .{ .w = w, .cols = cols };
    // The run's own header comes first: the answer under it may well open
    // with "Error ..." and still be an answer.
    if (std.mem.indexOf(u8, body, "subagent_rounds=")) |idx| {
        const rounds = parseLeadingNumber(body[idx + "subagent_rounds=".len ..]) orelse 0;
        const answer = if (std.mem.indexOf(u8, body[idx..], "---\n")) |sep| body[idx + sep + 4 ..] else "";
        var done_buf: [48]u8 = undefined;
        const done = if (rounds > 0)
            std.fmt.bufPrint(&done_buf, "done in {d} {s}", .{ rounds, parse_helpers.plural(rounds, "round", "rounds") }) catch "done"
        else
            "done";
        try r.rowClean(done, .neutral);
        return r.lines(&.{answer}, .neutral, MAX_GENERIC_LINES);
    }
    if (toolOutputLooksFailed(output)) {
        try r.failure(firstLine(body));
        return r.lines(&.{afterFirstLine(body)}, .failure, MAX_BASH_LINES_ERROR - 1);
    }
    if (body.len == 0) return r.row("no output", .neutral);
    try r.lines(&.{body}, .neutral, MAX_GENERIC_LINES);
}

const TodoStatus = enum { pending, active, done };

fn todoStatusFromText(text: []const u8) TodoStatus {
    const s = std.mem.trim(u8, text, " \t");
    if (std.ascii.eqlIgnoreCase(s, "completed") or std.ascii.eqlIgnoreCase(s, "done")) return .done;
    if (std.ascii.eqlIgnoreCase(s, "in_progress") or std.ascii.eqlIgnoreCase(s, "in-progress") or
        std.ascii.eqlIgnoreCase(s, "active") or std.ascii.eqlIgnoreCase(s, "doing")) return .active;
    return .pending;
}

/// The todo list as a checklist. `items_json` is the call's own `items`
/// argument when the caller passed it, which is the only place the items
/// already done are still named; without it the rows come from the tool's
/// output, which lists the open items only.
fn writeTodoBlock(w: *std.Io.Writer, items_json: []const u8, output: []const u8, cols: usize) !void {
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    const updated = std.mem.startsWith(u8, trimmed, "todos updated") or
        std.mem.startsWith(u8, trimmed, "todos (") or
        std.mem.startsWith(u8, trimmed, "todos: none");
    const failed = !updated and (toolOutputLooksFailed(output) or std.mem.startsWith(u8, trimmed, "todo write rejected"));
    try writeCallRow(w, "Todos", "", cols, .end, if (failed) .failed else .ok);
    var r: Results = .{ .w = w, .cols = cols };
    if (!updated) {
        if (failed) return r.failure(firstLine(withoutToolErrorMarker(trimmed)));
        if (trimmed.len == 0) return r.row("no output", .neutral);
        return r.lines(&.{trimmed}, .neutral, MAX_GENERIC_LINES);
    }

    if (items_json.len > 0 and try writeChecklistFromJson(&r, items_json)) return;

    var it = std.mem.splitScalar(u8, trimmed, '\n');
    var done_count: usize = 0;
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "completed_omitted=")) {
            done_count = parseLeadingNumber(line["completed_omitted=".len..]) orelse 0;
            continue;
        }
        if (line.len < 6 or !std.mem.startsWith(u8, line, "- [") or line[4] != ']' or line[5] != ' ') continue;
        const status: TodoStatus = switch (line[3]) {
            'x', 'X' => .done,
            '-', '~' => .active,
            else => .pending,
        };
        try r.checklist(status, line[6..]);
    }
    if (done_count > 0) {
        var done_buf: [48]u8 = undefined;
        try r.checklist(.done, std.fmt.bufPrint(&done_buf, "{d} completed", .{done_count}) catch "completed");
    }
    if (r.rows == 0) try r.row("no open items", .neutral);
}

/// AskUserQuestion's answers, one row per question: the question, then
/// what was picked. False when the output is not a list of answered
/// questions (a refusal, a dismissed question), so the caller shows it as
/// it is.
fn writeAskAnswersBlock(w: *std.Io.Writer, output: []const u8, cols: usize) !bool {
    var pairs: [8]struct { question: []const u8, answer: []const u8 } = undefined;
    var count: usize = 0;
    var pending_question: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, output, " \t\r\n"), '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "question=")) {
            if (pending_question != null) return false;
            pending_question = line["question=".len..];
        } else if (std.mem.startsWith(u8, line, "answer=")) {
            const question = pending_question orelse return false;
            if (count == pairs.len) return false;
            pairs[count] = .{ .question = question, .answer = line["answer=".len..] };
            count += 1;
            pending_question = null;
        } else return false;
    }
    if (count == 0 or pending_question != null) return false;
    try writeCallRow(w, "AskUserQuestion", "", cols, .end, .ok);
    var r: Results = .{ .w = w, .cols = cols };
    for (pairs[0..count]) |pair| {
        var row_buf: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&row_buf, "{s} " ++ figures.ARROW_RIGHT ++ " {s}", .{ pair.question, pair.answer }) catch pair.answer;
        try r.row(text, .neutral);
    }
    return true;
}

/// Checklist rows from a TodoWrite `todos` (or older `items`) argument: an array of strings or
/// of objects with content/text/title and a status. False when it is not
/// one, so the caller can fall back to the tool's output.
fn writeChecklistFromJson(r: *Results, items_json: []const u8) !bool {
    var arena_buf: [32 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
    const parsed = rt.json_safe.parseFromSlice(std.json.Value, fba.allocator(), items_json, .{}) catch return false;
    if (parsed.value != .array or parsed.value.array.items.len == 0) return false;
    const start_rows = r.rows;
    for (parsed.value.array.items) |item| {
        switch (item) {
            .string => |text| try r.checklist(.pending, text),
            .object => |obj| {
                const text = jsonString(obj, "content") orelse jsonString(obj, "text") orelse jsonString(obj, "title") orelse continue;
                const status = todoStatusFromText(jsonString(obj, "status") orelse "pending");
                try r.checklist(status, text);
            },
            else => {},
        }
    }
    return r.rows > start_rows;
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// TaskList's "- <id> [<status>] <title> (...)" rows as a checklist. False
/// when the output has none, so the caller renders it as it is.
fn writeTaskListBlock(w: *std.Io.Writer, output: []const u8, cols: usize) !bool {
    const Parsed = struct { status: TodoStatus, title: []const u8 };
    const parse = struct {
        fn row(line: []const u8) ?Parsed {
            if (!std.mem.startsWith(u8, line, "- ")) return null;
            const open = std.mem.indexOf(u8, line, " [") orelse return null;
            const close = std.mem.indexOfScalarPos(u8, line, open, ']') orelse return null;
            var title = std.mem.trim(u8, line[close + 1 ..], " ");
            if (std.mem.lastIndexOf(u8, title, " (")) |paren| {
                if (std.mem.endsWith(u8, title, ")")) title = title[0..paren];
            }
            return .{ .status = todoStatusFromText(line[open + 2 .. close]), .title = title };
        }
    };
    var any = false;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        if (parse.row(std.mem.trim(u8, raw, " \t\r")) != null) any = true;
    }
    if (!any) return false;
    try writeCallRow(w, "TaskList", "", cols, .end, .ok);
    var r: Results = .{ .w = w, .cols = cols };
    it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |raw| {
        const parsed = parse.row(std.mem.trim(u8, raw, " \t\r")) orelse continue;
        try r.checklist(parsed.status, parsed.title);
    }
    return true;
}

/// Every other tool: the call, then the first few lines of what it said.
fn writeGenericBlock(w: *std.Io.Writer, name: []const u8, detail: []const u8, output: []const u8, cols: usize) !void {
    var detail_buf: [std.fs.max_path_bytes]u8 = undefined;
    const is_path = detail.len > 0 and detail[0] == '/';
    try writeCallRow(w, name, if (is_path) displayPathInto(&detail_buf, detail) else detail, cols, if (is_path) .middle else .end, if (toolOutputLooksFailed(output)) .failed else .ok);
    var r: Results = .{ .w = w, .cols = cols };
    const body = std.mem.trim(u8, withoutToolErrorMarker(output), " \t\r\n");
    if (toolOutputLooksFailed(output)) {
        try r.failure(firstLine(body));
        return r.lines(&.{afterFirstLine(body)}, .failure, MAX_BASH_LINES_ERROR - 1);
    }
    if (body.len == 0) return r.row("no output", .neutral);
    try r.lines(&.{body}, .neutral, MAX_GENERIC_LINES);
}

/// Whether a tool's output reads as a failure. Only its opening line is
/// judged: a search hit or a file line further down that mentions "failed"
/// is content, not a verdict on the call.
fn toolOutputLooksFailed(output: []const u8) bool {
    if (std.mem.startsWith(u8, output, TOOL_ERROR_MARKER)) return true;
    const trimmed = std.mem.trimStart(u8, output, " \t\r\n");
    if (startsWithAnyWordIgnoreCase(trimmed, &.{
        "error",                "failed",             "blocked",           "timeout",
        "timed out",            "denied",             "permission denied", "tool blocked",
        "tool execution error", "tool call rejected", "approval required",
    })) return true;
    // "<tool> failed: ..." / "<tool> error: ...": one word, then the verdict.
    const first = firstLine(trimmed);
    const space = std.mem.indexOfScalar(u8, first, ' ') orelse return false;
    return startsWithAnyWordIgnoreCase(first[space + 1 ..], &.{ "failed", "error" });
}

/// A search result's own failure: its marker line, or the search tool
/// naming its error first. A hit is never judged by its text -- a file
/// called `errors.go` or a matched line reading "x failed" is an answer.
fn searchOutputFailed(output: []const u8) bool {
    if (std.mem.startsWith(u8, output, TOOL_ERROR_MARKER)) return true;
    return startsWithAnyWordIgnoreCase(std.mem.trimStart(u8, output, " \t\r\n"), &.{
        "grep error", "grep failed", "glob error", "glob failed", "error", "tool blocked", "blocked by",
    });
}

/// Like `startsWithAnyIgnoreCase`, but a needle has to end a word: "error"
/// opens "error: x" and "Error running" but not "errors.go" or "error.zig".
fn startsWithAnyWordIgnoreCase(text: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (!repl_markdown.startsWithIgnoreCase(text, needle)) continue;
        if (text.len == needle.len) return true;
        switch (text[needle.len]) {
            ' ', ':', ',', ';', '!', '\t', '\r', '\n' => return true,
            else => {},
        }
    }
    return false;
}

fn withoutToolErrorMarker(output: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, output, TOOL_ERROR_MARKER)) return output;
    return std.mem.trimStart(u8, output[TOOL_ERROR_MARKER.len..], "\r\n");
}

fn firstLine(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, std.mem.sliceTo(std.mem.trimStart(u8, text, " \t\r\n"), '\n'), " \t\r");
}

fn afterFirstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    const nl = std.mem.indexOfScalar(u8, trimmed, '\n') orelse return "";
    return trimmed[nl + 1 ..];
}

fn parseLeadingNumber(text: []const u8) ?usize {
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == 0) return null;
    return std.fmt.parseInt(usize, text[0..i], 10) catch null;
}

/// How many of `total` lines to show when `max` fit: never hide a single
/// line behind a "+1 lines" row that takes the same space.
fn rowsToShow(total: usize, max: usize) usize {
    return if (total <= max + 1) total else max;
}

fn digitCount(value: usize) usize {
    var n: usize = 1;
    var v = value;
    while (v >= 10) : (v /= 10) n += 1;
    return n;
}

fn withoutFinalNewline(text: []const u8) []const u8 {
    if (std.mem.endsWith(u8, text, "\r\n")) return text[0 .. text.len - 2];
    if (std.mem.endsWith(u8, text, "\n")) return text[0 .. text.len - 1];
    return text;
}

/// A block cut short by its buffer must not end in half a row.
fn wholeRows(block: []const u8) []const u8 {
    if (block.len == 0 or block[block.len - 1] == '\n') return block;
    const last = std.mem.lastIndexOfScalar(u8, block, '\n') orelse return block[0..0];
    return block[0 .. last + 1];
}

fn countNonEmptyLines(text: []const u8) usize {
    var count: usize = 0;
    var iter = std.mem.splitScalar(u8, text, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r \t");
        if (trimmed.len > 0) count += 1;
    }
    return count;
}

/// `path` as the transcript shows it: relative to the working directory
/// when it is inside it, `~/...` when it is under the home directory, and
/// as given otherwise. A leading "./" is dropped.
pub fn displayPathInto(out: []u8, path: []const u8) []const u8 {
    const p = std.mem.trim(u8, path, " \t\r\n");
    if (p.len == 0) return p;
    if (p[0] != '/') return if (std.mem.startsWith(u8, p, "./") and p.len > 2) p[2..] else p;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.process.currentPath(rt.io, &cwd_buf)) |len| {
        if (relativeTo(p, cwd_buf[0..len])) |rel| return rel;
    } else |_| {}
    if (env.getenv("PWD")) |pwd| {
        if (relativeTo(p, pwd)) |rel| return rel;
    }
    if (env.getenv("HOME")) |home| {
        if (underDir(p, home)) |rest| {
            if (rest.len == 0) return "~";
            return std.fmt.bufPrint(out, "~/{s}", .{rest}) catch p;
        }
    }
    return p;
}

/// `text` with every "<working directory>/" in it dropped, so a message
/// that names a file by its absolute path names it the way the call row does.
fn relativizeInText(out: []u8, text: []const u8) []const u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.process.currentPath(rt.io, &cwd_buf) catch return text;
    const cwd = std.mem.trimEnd(u8, cwd_buf[0..len], "/");
    if (cwd.len < 2) return text;
    var prefix_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const private = "/private";
    // The working directory under both of its names on macOS.
    const names = [_][]const u8{
        cwd,
        if (std.mem.startsWith(u8, cwd, private ++ "/")) cwd[private.len..] else std.fmt.bufPrint(&prefix_buf, private ++ "{s}", .{cwd}) catch cwd,
    };
    var n: usize = 0;
    var i: usize = 0;
    outer: while (i < text.len) {
        const starts_path = i == 0 or std.mem.indexOfScalar(u8, " \t'\"`(=:,[<", text[i - 1]) != null;
        if (starts_path) {
            for (names) |name| {
                if (std.mem.startsWith(u8, text[i..], name) and i + name.len < text.len and text[i + name.len] == '/') {
                    i += name.len + 1;
                    continue :outer;
                }
            }
        }
        if (n >= out.len) break;
        out[n] = text[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

fn relativeTo(path: []const u8, dir: []const u8) ?[]const u8 {
    if (underDir(path, dir)) |rest| return if (rest.len == 0) "." else rest;
    // macOS: /private/var and /var (and /private/tmp and /tmp) are one place
    // under two names, and the working directory comes back resolved.
    const private = "/private";
    if (std.mem.startsWith(u8, dir, private ++ "/")) {
        if (underDir(path, dir[private.len..])) |rest| return if (rest.len == 0) "." else rest;
    } else if (std.mem.startsWith(u8, path, private ++ "/")) {
        if (underDir(path[private.len..], dir)) |rest| return if (rest.len == 0) "." else rest;
    }
    return null;
}

fn underDir(path: []const u8, dir_raw: []const u8) ?[]const u8 {
    const dir = std.mem.trimEnd(u8, dir_raw, "/");
    if (dir.len == 0 or !std.mem.startsWith(u8, path, dir)) return null;
    if (path.len == dir.len) return "";
    if (path[dir.len] != '/') return null;
    return std.mem.trimStart(u8, path[dir.len + 1 ..], "/");
}

// ── Row writers ──

const ClipSide = enum { end, middle };

/// How a call went, which is the colour of its bullet: mint while zcode is
/// acting, rose when the call failed, sand while it waits for a decision.
const CallState = enum { ok, failed, pending };

/// "● Name(args)", cut so the row fits the terminal. Its colour is for the
/// mid-turn write only: the transcript keeps the row plain, and the painter
/// reads the same state back from the block's shape.
fn writeCallRow(w: *std.Io.Writer, name: []const u8, args: []const u8, cols: usize, clip: ClipSide, state: CallState) !void {
    try writeCallRowNoNewline(w, name, args, cols, clip, state);
    try w.writeByte('\n');
}

fn writeCallRowNoNewline(w: *std.Io.Writer, name_raw: []const u8, args: []const u8, cols: usize, clip: ClipSide, state: CallState) !void {
    var name_buf: [128]u8 = undefined;
    const name = displayLine(&name_buf, name_raw, 48);
    // Start from a clean slate: whatever was written before this row may
    // have left an attribute on.
    try w.writeAll(sgr(.reset));
    try w.writeAll(toneColor(switch (state) {
        .ok => .accent,
        .failed => .failure,
        .pending => .warning,
    }));
    try w.writeAll(figures.toolCallGlyph());
    try w.writeAll(sgr(.reset));
    // "Name(args)" stays one run of plain text, so it can be found as it
    // reads; the repaint gives the name and arguments their weights.
    try w.writeByte(' ');
    try w.writeAll(name);
    if (args.len == 0) return;
    const used = 2 + wcwidth.displayWidth(name) + 2;
    const room = if (cols > used + 9) cols - used - 1 else 8;
    var args_buf: [1024]u8 = undefined;
    const shown = switch (clip) {
        .end => displayLine(&args_buf, args, room),
        .middle => clipMiddleCells(&args_buf, args, room),
    };
    if (shown.len == 0) return;
    try w.writeByte('(');
    try w.writeAll(shown);
    try w.writeByte(')');
}

/// The result rows under a call row. Every piece of tool-derived text goes
/// through `displayLine` here, which strips escape sequences and control
/// bytes: tool output never reaches the terminal raw.
const Results = struct {
    w: *std.Io.Writer,
    cols: usize,
    rows: usize = 0,

    fn textCells(self: *const Results) usize {
        return if (self.cols > RESULT_NEXT_PREFIX.len + 10) self.cols - RESULT_NEXT_PREFIX.len - 1 else 8;
    }

    /// Room for a changed line's text after its "<n> + " gutter.
    fn diffTextCells(self: *const Results, width: usize) usize {
        return @max(self.textCells() -| (width + 3), 8);
    }

    fn prefix(self: *Results) !void {
        try self.w.writeAll(sgr(.dim));
        try self.w.writeAll(if (self.rows == 0) RESULT_FIRST_PREFIX else RESULT_NEXT_PREFIX);
        try self.w.writeAll(sgr(.reset));
    }

    /// One row of tool-derived text: sanitised and cut to the row.
    fn row(self: *Results, text: []const u8, tone: Tone) !void {
        var buf: [1024]u8 = undefined;
        try self.rowClean(displayLine(&buf, text, self.textCells()), tone);
    }

    /// One row of text that is already clean and short.
    fn rowClean(self: *Results, clean: []const u8, tone: Tone) !void {
        try self.prefix();
        try self.w.writeAll(if (tone == .neutral) sgr(.dim) else toneColor(tone));
        try self.w.writeAll(clean);
        try self.w.writeAll(sgr(.reset));
        try self.w.writeByte('\n');
        self.rows += 1;
    }

    /// The failure row: "✗ <what happened>". Paths inside the working
    /// directory are named relative to it, as everywhere else.
    fn failure(self: *Results, text: []const u8) !void {
        var rel_buf: [2048]u8 = undefined;
        var buf: [1024]u8 = undefined;
        const clean = displayLine(&buf, relativizeInText(&rel_buf, text), self.textCells() -| 2);
        var row_buf: [1100]u8 = undefined;
        const line = std.fmt.bufPrint(&row_buf, FAILED_MARK ++ " {s}", .{clean}) catch FAILED_MARK;
        try self.rowClean(line, .failure);
    }

    /// A path from a tool's output, shown relative and cut in the middle.
    fn path(self: *Results, raw: []const u8) !void {
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        var buf: [1024]u8 = undefined;
        try self.rowClean(clipMiddleCells(&buf, displayPathInto(&rel_buf, raw), self.textCells()), .neutral);
    }

    /// A search hit, "path:line:text", with its path shown relative.
    fn hit(self: *Results, raw: []const u8) !void {
        const colon = std.mem.indexOfScalar(u8, raw, ':') orelse return self.path(raw);
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = displayPathInto(&rel_buf, raw[0..colon]);
        var joined_buf: [2048]u8 = undefined;
        const joined = std.fmt.bufPrint(&joined_buf, "{s}{s}", .{ rel, raw[colon..] }) catch raw;
        try self.row(joined, .neutral);
    }

    fn checklist(self: *Results, status: TodoStatus, text: []const u8) !void {
        var buf: [1024]u8 = undefined;
        const clean = displayLine(&buf, text, self.textCells() -| 2);
        try self.prefix();
        switch (status) {
            .done => {
                try self.w.writeAll(sgr(.dim));
                try self.w.writeAll(TODO_DONE_MARK ++ " ");
            },
            .active => {
                try self.w.writeAll(toneColor(.accent));
                try self.w.writeAll(TODO_ACTIVE_MARK);
                try self.w.writeAll(sgr(.reset));
                try self.w.writeByte(' ');
            },
            .pending => try self.w.writeAll(TODO_PENDING_MARK ++ " "),
        }
        try self.w.writeAll(clean);
        try self.w.writeAll(sgr(.reset));
        try self.w.writeByte('\n');
        self.rows += 1;
    }

    /// "… +N lines", and the key that shows them when Ctrl+O can.
    fn more(self: *Results, hidden: usize, expandable: bool) !void {
        if (hidden == 0) return;
        var buf: [96]u8 = undefined;
        const text = if (expandable)
            std.fmt.bufPrint(&buf, MORE_PREFIX ++ "{d} {s} (ctrl+o to expand)", .{ hidden, parse_helpers.plural(hidden, "line", "lines") }) catch MORE_PREFIX
        else
            std.fmt.bufPrint(&buf, MORE_PREFIX ++ "{d} {s}", .{ hidden, parse_helpers.plural(hidden, "line", "lines") }) catch MORE_PREFIX;
        try self.rowClean(text, .neutral);
    }

    /// Up to `max` lines from `parts` in order (blank lines at either end
    /// of each part dropped), then a row counting the rest.
    fn lines(self: *Results, parts: []const []const u8, tone: Tone, max: usize) !void {
        var total: usize = 0;
        for (parts) |part| total += lineCount(trimBlankEdges(part));
        if (total == 0) return;
        const show = rowsToShow(total, max);
        var shown: usize = 0;
        outer: for (parts) |part| {
            const body = trimBlankEdges(part);
            if (body.len == 0) continue;
            var it = std.mem.splitScalar(u8, body, '\n');
            while (it.next()) |line| {
                if (shown >= show) break :outer;
                try self.row(std.mem.trimEnd(u8, line, "\r"), tone);
                shown += 1;
            }
        }
        try self.more(total - shown, true);
    }
};

/// `text` without its leading blank lines and trailing whitespace.
fn trimBlankEdges(text: []const u8) []const u8 {
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\n') {
            start = i + 1;
        } else if (text[i] != ' ' and text[i] != '\t' and text[i] != '\r') {
            break;
        }
    }
    if (i == text.len) return "";
    return std.mem.trimEnd(u8, text[start..], " \t\r\n");
}

fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    return std.mem.count(u8, text, "\n") + 1;
}

/// One row's worth of `text`: escape sequences and control bytes removed,
/// tabs opened to four spaces, cut at `max_cells` with an ellipsis.
fn displayLine(out: []u8, text: []const u8, max_cells: usize) []const u8 {
    var clean_buf: [2048]u8 = undefined;
    const clean = sanitizeTextInto(&clean_buf, text);
    var open_buf: [2048]u8 = undefined;
    var n: usize = 0;
    for (clean) |ch| {
        if (ch == '\t') {
            for (0..4) |_| {
                if (n < open_buf.len) {
                    open_buf[n] = ' ';
                    n += 1;
                }
            }
        } else if (n < open_buf.len) {
            open_buf[n] = ch;
            n += 1;
        }
    }
    return clipEndCells(out, open_buf[0..n], max_cells);
}

fn clipEndCells(out: []u8, text: []const u8, max_cells: usize) []const u8 {
    if (wcwidth.displayWidth(text) <= max_cells and text.len <= out.len) {
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    const room = out.len -| figures.ELLIPSIS.len;
    var keep = wcwidth.truncateToWidth(text, max_cells -| 1);
    if (keep.len > room) keep = wcwidth.truncateToWidth(keep[0..room], max_cells);
    keep = std.mem.trimEnd(u8, keep, " ");
    @memcpy(out[0..keep.len], keep);
    @memcpy(out[keep.len .. keep.len + figures.ELLIPSIS.len], figures.ELLIPSIS);
    return out[0 .. keep.len + figures.ELLIPSIS.len];
}

/// Sanitise `text` and cut it in the middle to `max_cells`, so both ends
/// of a long path stay readable.
fn clipMiddleCells(out: []u8, text: []const u8, max_cells: usize) []const u8 {
    var clean_buf: [2048]u8 = undefined;
    const clean = sanitizeTextInto(&clean_buf, text);
    const width = wcwidth.displayWidth(clean);
    if (width <= max_cells and clean.len <= out.len) {
        @memcpy(out[0..clean.len], clean);
        return out[0..clean.len];
    }
    if (max_cells < 4) return clipEndCells(out, clean, max_cells);
    const left_cells = (max_cells - 1) / 2;
    const right_cells = max_cells - 1 - left_cells;
    const left = wcwidth.truncateToWidth(clean, left_cells);
    var right_start: usize = 0;
    var remaining = width;
    while (right_start < clean.len and remaining > right_cells) {
        const seq_len = std.unicode.utf8ByteSequenceLength(clean[right_start]) catch 1;
        const end = @min(clean.len, right_start + seq_len);
        const cp_width = if (std.unicode.utf8Decode(clean[right_start..end])) |cp| wcwidth.codepointWidth(cp) else |_| 1;
        remaining -|= cp_width;
        right_start = end;
    }
    const right = clean[right_start..];
    if (left.len + figures.ELLIPSIS.len + right.len > out.len) return clipEndCells(out, clean, max_cells);
    var n: usize = 0;
    @memcpy(out[n .. n + left.len], left);
    n += left.len;
    @memcpy(out[n .. n + figures.ELLIPSIS.len], figures.ELLIPSIS);
    n += figures.ELLIPSIS.len;
    @memcpy(out[n .. n + right.len], right);
    n += right.len;
    return out[0..n];
}

pub fn canonicalToolDisplayName(tool_name: []const u8) []const u8 {
    const name_map = .{
        .{ &.{ "shell", "Bash", "bash" }, "Bash" },
        .{ &.{ "file_read", "Read", "read" }, "Read" },
        .{ &.{ "file_write", "Write", "write" }, "Write" },
        .{ &.{ "file_edit", "Edit", "edit" }, "Edit" },
        .{ &.{ "Glob", "glob" }, "Glob" },
        .{ &.{ "Grep", "grep" }, "Grep" },
        .{ &.{ "WebFetch", "web_fetch", "HttpRequest", "http_request" }, "Fetch" },
        .{ &.{ "WebSearch", "web_search" }, "Search" },
        .{ &.{ "Task", "task" }, "Task" },
        .{ &.{ "TaskRun", "task_run" }, "TaskRun" },
        .{ &.{ "task_poll", "TaskGet", "task_get" }, "TaskGet" },
        .{ &.{ "GitDiff", "git_diff" }, "GitDiff" },
        .{ &.{"git_status"}, "GitStatus" },
        .{ &.{ "Agent", "AgentRun", "agent_run" }, "Agent" },
        .{ &.{ "TodoWrite", "todo_write", "TodoRead", "todo_read" }, "Todos" },
    };

    inline for (name_map) |entry| {
        const candidates = entry[0];
        inline for (candidates) |candidate| {
            if (std.mem.eql(u8, tool_name, candidate)) return entry[1];
        }
    }
    return tool_name;
}

const DiffLineKind = enum {
    add,
    remove,
    context,
};

fn renderDiffSection(w: *std.Io.Writer, section: []const u8, cols: usize) !void {
    const path = extractDiffPath(section) orelse "diff";
    const stats = countDiffStats(section);
    const lang = detectLangFromPath(path);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try writeCallRow(w, "Diff", displayPathInto(&path_buf, path), cols, .middle, .ok);

    var r: Results = .{ .w = w, .cols = cols };
    var summary_buf: [64]u8 = undefined;
    try r.rowClean(std.fmt.bufPrint(&summary_buf, "+{d} " ++ MINUS_SIGN ++ "{d}", .{ stats.added, stats.removed }) catch "changed", .neutral);

    const width = digitCount(widestHunkLine(section));
    var old_line: usize = 0;
    var new_line: usize = 0;
    var in_hunk = false;
    var hunk_lines_shown: usize = 0;
    var hunks_shown: usize = 0;
    var omitted: usize = 0;
    const content_max = r.diffTextCells(width);
    const syntax_on = syntaxHighlightEnabled();

    // One-line look-ahead for the pair detector below: when a `-`
    // line is immediately followed by a `+` line, we render them as
    // a word-diff pair so only the changed substring is highlighted.
    const PendingRemove = struct {
        old_line: usize,
        content: []const u8,
    };
    var pending_remove: ?PendingRemove = null;

    var line_iter = std.mem.splitScalar(u8, section, '\n');
    while (line_iter.next()) |line| {
        if (std.mem.startsWith(u8, line, "diff --git ") or
            std.mem.startsWith(u8, line, "index ") or
            std.mem.startsWith(u8, line, "--- ") or
            std.mem.startsWith(u8, line, "+++ "))
        {
            continue;
        }

        if (std.mem.eql(u8, line, "new file mode") or std.mem.eql(u8, line, "deleted file mode")) continue;
        if (std.mem.startsWith(u8, line, "new file mode ") or std.mem.startsWith(u8, line, "deleted file mode ")) continue;

        if (std.mem.startsWith(u8, line, "@@")) {
            if (pending_remove) |pending| {
                try writeDiffCodeLine(&r, .remove, pending.old_line, width, pending.content, lang, syntax_on);
                pending_remove = null;
            }
            if (hunks_shown >= MAX_HUNKS_PER_FILE) {
                in_hunk = false;
                continue;
            }
            // The numbers say where a hunk is; between two hunks, a gap.
            if (hunks_shown > 0) {
                var gap_buf: [32]u8 = undefined;
                try r.rowClean(gapRowText(&gap_buf, width), .neutral);
            }
            hunks_shown += 1;
            in_hunk = true;
            hunk_lines_shown = 0;
            parseHunkHeader(line, &old_line, &new_line);
            continue;
        }

        const kind = parseDiffLineKind(line) orelse continue;
        if (!in_hunk) {
            omitted += 1;
            continue;
        }
        if (hunk_lines_shown >= MAX_LINES_PER_HUNK) {
            // Flush any pending remove before omitting.
            if (pending_remove) |pending| {
                try writeDiffCodeLine(&r, .remove, pending.old_line, width, pending.content, lang, syntax_on);
                hunk_lines_shown += 1;
                pending_remove = null;
            }
            adjustLineCounters(kind, &old_line, &new_line);
            omitted += 1;
            continue;
        }

        const content = if (line.len > 0) line[1..] else "";

        // Pair adjacent -/+ lines into a word-level highlighted pair
        // when both fit. The look-ahead keeps the pending `-` line in
        // a small local stash; on a matching `+` we call writeDiffPair
        // which uses word_diff.commonAffixes to colour only the
        // differing middle. Any other line flushes the pending remove
        // as a solo diff line.
        switch (kind) {
            .remove => {
                if (pending_remove) |pending| {
                    try writeDiffCodeLine(&r, .remove, pending.old_line, width, pending.content, lang, syntax_on);
                    hunk_lines_shown += 1;
                }
                pending_remove = .{ .old_line = old_line, .content = content };
            },
            .add => {
                if (pending_remove) |pending| {
                    // Clip once so the change-ratio decision is computed on the
                    // same bytes that get rendered. If too much of the line
                    // changed (ratio over CHANGE_THRESHOLD_PERCENT), highlighting
                    // only a word span is noise -- fall back to two solo lines.
                    var old_buf: [1024]u8 = undefined;
                    var new_buf: [1024]u8 = undefined;
                    const old_display = displayLine(&old_buf, pending.content, content_max);
                    const new_display = displayLine(&new_buf, content, content_max);
                    if (word_diff.changeRatioPercent(old_display, new_display) > word_diff.CHANGE_THRESHOLD_PERCENT) {
                        try writeDiffCodeLine(&r, .remove, pending.old_line, width, pending.content, lang, syntax_on);
                        try writeDiffCodeLine(&r, .add, new_line, width, content, lang, syntax_on);
                    } else {
                        try writeDiffCodePair(&r, pending.old_line, new_line, width, old_display, new_display);
                    }
                    hunk_lines_shown += 2;
                    pending_remove = null;
                } else {
                    try writeDiffCodeLine(&r, .add, new_line, width, content, lang, syntax_on);
                    hunk_lines_shown += 1;
                }
            },
            .context => {
                if (pending_remove) |pending| {
                    try writeDiffCodeLine(&r, .remove, pending.old_line, width, pending.content, lang, syntax_on);
                    hunk_lines_shown += 1;
                    pending_remove = null;
                }
                try writeDiffCodeLine(&r, .context, new_line, width, content, lang, syntax_on);
                hunk_lines_shown += 1;
            },
        }
        adjustLineCounters(kind, &old_line, &new_line);
    }

    // Flush a trailing remove that had no add to pair with.
    if (pending_remove) |pending| {
        try writeDiffCodeLine(&r, .remove, pending.old_line, width, pending.content, lang, syntax_on);
    }
    try r.more(omitted, false);
}

/// The largest line number any hunk of `section` reaches, so every row's
/// number can be padded to one width.
fn widestHunkLine(section: []const u8) usize {
    var widest: usize = 1;
    var it = std.mem.splitScalar(u8, section, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "@@")) continue;
        for ([_]u8{ '-', '+' }) |side| {
            const idx = std.mem.indexOfScalar(u8, line, side) orelse continue;
            const start = parseLeadingNumber(line[idx + 1 ..]) orelse continue;
            var span: usize = 1;
            const after = line[idx + 1 ..];
            var digits: usize = 0;
            while (digits < after.len and std.ascii.isDigit(after[digits])) digits += 1;
            if (digits < after.len and after[digits] == ',') span = parseLeadingNumber(after[digits + 1 ..]) orelse 1;
            widest = @max(widest, start + span);
        }
    }
    return widest;
}

fn renderFallbackDiff(w: *std.Io.Writer, diff_text: []const u8, cols: usize) !void {
    try writeCallRow(w, "Diff", "", cols, .end, .ok);
    var r: Results = .{ .w = w, .cols = cols };
    var added: usize = 0;
    var removed: usize = 0;
    var total: usize = 0;
    var line_iter = std.mem.splitScalar(u8, diff_text, '\n');
    while (line_iter.next()) |line| {
        if (line.len == 0) continue;
        total += 1;
        if (parseDiffLineKind(line)) |kind| switch (kind) {
            .add => added += 1,
            .remove => removed += 1,
            .context => {},
        };
    }
    var summary_buf: [64]u8 = undefined;
    try r.rowClean(std.fmt.bufPrint(&summary_buf, "+{d} " ++ MINUS_SIGN ++ "{d}", .{ added, removed }) catch "changed", .neutral);
    const show = rowsToShow(total, MAX_LINES_PER_HUNK);
    var shown: usize = 0;
    line_iter = std.mem.splitScalar(u8, diff_text, '\n');
    while (line_iter.next()) |line| {
        if (shown >= show) break;
        if (line.len == 0) continue;
        const tone: Tone = if (line[0] == '+') .added else if (line[0] == '-') .removed else .neutral;
        try r.row(line, tone);
        shown += 1;
    }
    try r.more(total - shown, false);
}

fn countLogicalLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var count: usize = 1;
    for (text) |ch| {
        if (ch == '\n') count += 1;
    }
    return count;
}

fn countDiffStats(section: []const u8) DiffStats {
    var stats: DiffStats = .{};
    var line_iter = std.mem.splitScalar(u8, section, '\n');
    while (line_iter.next()) |line| {
        if (std.mem.startsWith(u8, line, "@@")) {
            stats.hunks += 1;
        } else if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++")) {
            stats.added += 1;
        } else if (std.mem.startsWith(u8, line, "-") and !std.mem.startsWith(u8, line, "---")) {
            stats.removed += 1;
        } else if (std.mem.startsWith(u8, line, "new file mode ")) {
            stats.new_file = true;
        } else if (std.mem.startsWith(u8, line, "deleted file mode ")) {
            stats.deleted_file = true;
        }
    }
    return stats;
}

fn extractDiffPath(section: []const u8) ?[]const u8 {
    const first_line = std.mem.sliceTo(section, '\n');
    if (!std.mem.startsWith(u8, first_line, "diff --git ")) return null;

    var it = std.mem.tokenizeScalar(u8, first_line, ' ');
    _ = it.next();
    _ = it.next();
    const a_path = it.next() orelse return null;
    const b_path = it.next() orelse a_path;

    if (std.mem.startsWith(u8, b_path, "b/")) return b_path[2..];
    if (std.mem.startsWith(u8, a_path, "a/")) return a_path[2..];
    return b_path;
}

fn parseDiffLineKind(line: []const u8) ?DiffLineKind {
    if (line.len == 0) return null;
    return switch (line[0]) {
        '+' => if (std.mem.startsWith(u8, line, "+++")) null else .add,
        '-' => if (std.mem.startsWith(u8, line, "---")) null else .remove,
        ' ' => .context,
        else => null,
    };
}

fn adjustLineCounters(kind: DiffLineKind, old_line: *usize, new_line: *usize) void {
    switch (kind) {
        .remove => old_line.* += 1,
        .add => new_line.* += 1,
        .context => {
            old_line.* += 1;
            new_line.* += 1;
        },
    }
}

fn parseHunkHeader(line: []const u8, old_line: *usize, new_line: *usize) void {
    old_line.* = parseHunkStart(line, '-') orelse old_line.*;
    new_line.* = parseHunkStart(line, '+') orelse new_line.*;
}

fn parseHunkStart(line: []const u8, needle: u8) ?usize {
    const idx = std.mem.indexOfScalar(u8, line, needle) orelse return null;
    const start = idx + 1;
    var end = start;
    while (end < line.len and std.ascii.isDigit(line[end])) : (end += 1) {}
    if (end == start) return null;
    return std.fmt.parseInt(usize, line[start..end], 10) catch null;
}

fn detectLangFromPath(path: []const u8) repl_markdown.CodeLang {
    if (std.mem.endsWith(u8, path, ".zig")) return .zig;
    if (std.mem.endsWith(u8, path, ".go")) return .go;
    if (std.mem.endsWith(u8, path, ".js")) return .javascript;
    if (std.mem.endsWith(u8, path, ".jsx")) return .javascript;
    if (std.mem.endsWith(u8, path, ".ts")) return .typescript;
    if (std.mem.endsWith(u8, path, ".tsx")) return .typescript;
    if (std.mem.endsWith(u8, path, ".json")) return .json;
    if (std.mem.endsWith(u8, path, ".py")) return .python;
    if (std.mem.endsWith(u8, path, ".sh")) return .bash;
    if (std.mem.endsWith(u8, path, ".bash")) return .bash;
    if (std.mem.endsWith(u8, path, ".yml")) return .yaml;
    if (std.mem.endsWith(u8, path, ".yaml")) return .yaml;
    if (std.mem.endsWith(u8, path, ".toml")) return .toml;
    return .plain;
}

/// One numbered changed line: "<n> + text" under a result row, the number
/// muted and padded to `width`, an added line green, a removed line red.
/// The number is the line's own: the old file's for a removed line, the new
/// file's for an added or unchanged one.
fn writeDiffCodeLine(
    r: *Results,
    kind: DiffLineKind,
    num: ?usize,
    width: usize,
    content: []const u8,
    lang: repl_markdown.CodeLang,
    syntax_on: bool,
) !void {
    const w = r.w;
    try writeDiffGutter(w, num, width, kind);
    var display_buf: [1024]u8 = undefined;
    const display = displayLine(&display_buf, content, r.diffTextCells(width));
    switch (kind) {
        // Unchanged lines keep their syntax colours (when on); a changed
        // line is one colour end to end, as the repaint draws it.
        .context => if (syntax_on) {
            try writeCodeContent(w, display, lang, true);
        } else {
            try w.writeAll(sgr(.dim));
            try w.writeAll(display);
        },
        .add, .remove => {
            try w.writeAll(toneColor(diffTone(kind)));
            try w.writeAll(display);
        },
    }
    try w.writeAll(sgr(.reset));
    try w.writeByte('\n');
    r.rows += 1;
}

fn diffTone(kind: DiffLineKind) Tone {
    return switch (kind) {
        .add => .added,
        .remove => .removed,
        .context => .neutral,
    };
}

/// "     <n> <sign> ": the indent every later result row has, the line
/// number, then the sign in the line's colour (left set for the text).
fn writeDiffGutter(w: *std.Io.Writer, num: ?usize, width: usize, kind: DiffLineKind) !void {
    try w.writeAll(sgr(.dim));
    try w.writeAll(RESULT_NEXT_PREFIX);
    var num_buf: [24]u8 = undefined;
    const digits = if (num) |n| std.fmt.bufPrint(&num_buf, "{d}", .{n}) catch "" else "";
    var pad = digits.len;
    while (pad < width) : (pad += 1) try w.writeByte(' ');
    try w.writeAll(digits);
    try w.writeAll(sgr(.reset));
    try w.writeByte(' ');
    try w.writeAll(toneColor(diffTone(kind)));
    try w.writeByte(switch (kind) {
        .add => '+',
        .remove => '-',
        .context => ' ',
    });
    try w.writeByte(' ');
    if (kind == .context) try w.writeAll(sgr(.reset));
}

/// Emit one line of diff content, applying language syntax highlighting
/// only when `syntax_on`. When off, the raw (already clipped) text is
/// written verbatim so the surrounding tone colour (set by the caller)
/// is the sole colour, matching the reference's
/// CLAUDE_CODE_SYNTAX_HIGHLIGHT=off path.
fn writeCodeContent(writer: anytype, display: []const u8, lang: repl_markdown.CodeLang, syntax_on: bool) !void {
    if (syntax_on) {
        try repl_markdown.writeCodeLine(writer, display, lang, render_options);
    } else {
        try writer.writeAll(display);
    }
}

/// Render a paired -/+ diff line with word-level highlighting.
/// Uses word_diff.wordDiffSegments to compute a real multi-segment
/// token diff so several disjoint changed words on one line are each
/// highlighted while shared interior words stay plain. Falls back to
/// the single-affix word_diff.commonAffixes path when the token count
/// exceeds the cap (e.g. very long / minified lines).
/// The two lines keep their numbers and `-`/`+` signs, so the rows read
/// exactly like solo changed lines apart from the highlighted words.
/// Skips language syntax highlighting on purpose -- layering the
/// fzf-style intra-line accent on top of syntax colours is
/// visually noisy and the word-level signal is task-relevant.
/// `old_display`/`new_display` are already clipped by the caller so the
/// change-ratio decision and the rendered bytes agree.
fn writeDiffCodePair(
    r: *Results,
    old_line: usize,
    new_line: usize,
    width: usize,
    old_display: []const u8,
    new_display: []const u8,
) !void {
    // 2 * cap is enough headroom even when no merging happens: every
    // token becomes at most one segment, and there are at most cap tokens
    // per side.
    var seg_buf: [2 * word_diff.WORD_DIFF_TOKEN_CAP]word_diff.Seg = undefined;
    const maybe_segs = word_diff.wordDiffSegments(old_display, new_display, &seg_buf);

    if (maybe_segs) |segs| {
        try writeDiffCodePairSegments(r, old_line, new_line, width, segs);
    } else {
        try writeDiffCodePairAffix(r, old_line, new_line, width, old_display, new_display);
    }
}

/// Multi-segment renderer: walk the ordered token-diff segments, emitting
/// the removed line (common + removed runs) and the added line (common +
/// added runs). Each removed run is wrapped in the bright red span and
/// each added run in the bright green span; the tone colour is restored
/// after every span so trailing common text keeps its colour.
fn writeDiffCodePairSegments(
    r: *Results,
    old_line: usize,
    new_line: usize,
    width: usize,
    segs: []const word_diff.Seg,
) !void {
    const w = r.w;
    // Old (removed) line: common + removed segments.
    try writeDiffGutter(w, old_line, width, .remove);
    for (segs) |seg| {
        switch (seg.tag) {
            .common => try w.writeAll(seg.text),
            .removed => {
                // The changed words, filled in the line's own colour.
                try w.writeAll(sgr(.removed_word));
                try w.writeAll(seg.text);
                try w.writeAll(sgr(.reset));
                try w.writeAll(toneColor(.removed));
            },
            .added => {},
        }
    }
    try w.writeAll(sgr(.reset));
    try w.writeByte('\n');
    r.rows += 1;

    // New (added) line: common + added segments.
    try writeDiffGutter(w, new_line, width, .add);
    for (segs) |seg| {
        switch (seg.tag) {
            .common => try w.writeAll(seg.text),
            .added => {
                try w.writeAll(sgr(.added_word));
                try w.writeAll(seg.text);
                try w.writeAll(sgr(.reset));
                try w.writeAll(toneColor(.added));
            },
            .removed => {},
        }
    }
    try w.writeAll(sgr(.reset));
    try w.writeByte('\n');
    r.rows += 1;
}

/// Single-affix fallback renderer used when the token diff exceeds the
/// cap. Wraps only the one contiguous shared-prefix/suffix middle.
fn writeDiffCodePairAffix(
    r: *Results,
    old_line: usize,
    new_line: usize,
    width: usize,
    old_display: []const u8,
    new_display: []const u8,
) !void {
    const w = r.w;
    const af = word_diff.commonAffixes(old_display, new_display);

    // Old (removed) line.
    try writeDiffGutter(w, old_line, width, .remove);
    try w.writeAll(old_display[0..af.prefix]);
    const old_middle_end = old_display.len - af.suffix;
    if (old_middle_end > af.prefix) {
        // The changed run, filled in the line's own colour.
        try w.writeAll(sgr(.removed_word));
        try w.writeAll(old_display[af.prefix..old_middle_end]);
        try w.writeAll(sgr(.reset));
        try w.writeAll(toneColor(.removed));
    }
    try w.writeAll(old_display[old_middle_end..]);
    try w.writeAll(sgr(.reset));
    try w.writeByte('\n');
    r.rows += 1;

    // New (added) line.
    try writeDiffGutter(w, new_line, width, .add);
    try w.writeAll(new_display[0..af.prefix]);
    const new_middle_end = new_display.len - af.suffix;
    if (new_middle_end > af.prefix) {
        try w.writeAll(sgr(.added_word));
        try w.writeAll(new_display[af.prefix..new_middle_end]);
        try w.writeAll(sgr(.reset));
        try w.writeAll(toneColor(.added));
    }
    try w.writeAll(new_display[new_middle_end..]);
    try w.writeAll(sgr(.reset));
    try w.writeByte('\n');
    r.rows += 1;
}

/// Split a tool result into the parts the card renderer draws.
///
/// `command` is the Bash call's own command text, which the CALLER has and the
/// output no longer carries. The Bash tool result used to open with a `$
/// <command>` echo and does not any more -- the reference's result is the
/// command's output alone, and the echo made the command's own text part of
/// what the model read back, so a command mentioning a string could satisfy
/// an assertion about its output. The echo is still STRIPPED when it is there,
/// because a resumed session's transcript holds results written by an older
/// build, and `command` supplies what it used to carry otherwise. The command
/// matters here beyond display: `command_semantics.interpret` is what stops a
/// `grep` that found nothing rendering as a red failure card.
fn parseToolSections(output: []const u8, command: []const u8) ToolSections {
    var sections: ToolSections = .{};
    if (command.len > 0) sections.command = command;
    var body = std.mem.trim(u8, output, " \t\r\n");
    if (body.len == 0) return sections;

    const first_line = std.mem.sliceTo(body, '\n');
    if (std.mem.startsWith(u8, first_line, "$ ")) {
        sections.command = first_line[2..];
        body = std.mem.trimStart(u8, body[first_line.len..], "\r\n");
    }

    var footer_start = body.len;
    var cursor = body.len;
    while (cursor > 0) {
        const line_start = (std.mem.lastIndexOfScalar(u8, body[0..cursor], '\n') orelse 0);
        const actual_start = if (line_start == 0) 0 else line_start + 1;
        const line = std.mem.trim(u8, body[actual_start..cursor], " \t\r");
        if (line.len == 0) {
            if (actual_start == 0) break;
            cursor = actual_start - 1;
            continue;
        }
        if (!isFooterLine(line)) break;
        footer_start = actual_start;
        if (actual_start == 0) break;
        cursor = actual_start - 1;
    }

    if (footer_start < body.len) {
        sections.footer = std.mem.trim(u8, body[footer_start..], " \t\r\n");
        body = std.mem.trimEnd(u8, body[0..footer_start], " \t\r\n");
    }

    if (std.mem.indexOf(u8, body, "\n[stderr]\n")) |idx| {
        sections.stdout = std.mem.trim(u8, body[0..idx], " \t\r\n");
        sections.stderr = std.mem.trim(u8, body[idx + "\n[stderr]\n".len ..], " \t\r\n");
    } else if (std.mem.startsWith(u8, body, "[stderr]\n")) {
        sections.stderr = std.mem.trim(u8, body["[stderr]\n".len..], " \t\r\n");
    } else {
        sections.stdout = body;
    }

    // Pull the exit code out of the footer and run the per-command
    // semantic interpreter, so that grep/rg/find/diff/test exit 1 is not
    // misclassified as a failure. Without this, a successful "no matches"
    // search renders as a red failure and the model is told its tool failed.
    //
    // The semantic override only kicks in when stderr is EMPTY -- a
    // command that wrote to stderr and exited non-zero still flags as an
    // error even when its exit code is informational, because the user
    // almost certainly wants to see that warning surfaced.
    //
    // A known exit code is the verdict. The text heuristics below are for
    // results without one (an older transcript, another tool): output that
    // merely mentions "failed" -- a test runner's "0 failed" -- is not one.
    if (sections.footer.len > 0) {
        if (std.mem.indexOf(u8, sections.footer, "exit_code=")) |idx| {
            const after = sections.footer[idx + "exit_code=".len ..];
            const end_pos = std.mem.indexOfAny(u8, after, "] \t\r\n") orelse after.len;
            sections.exit_code = std.fmt.parseInt(i32, after[0..end_pos], 10) catch null;
        }
    }

    var is_error = false;
    if (sections.exit_code) |exit_code| {
        if (exit_code != 0) {
            is_error = true;
            if (sections.stderr.len == 0) {
                if (sections.command) |cmd| {
                    const semantic = command_semantics.interpret(cmd, exit_code);
                    if (!semantic.is_error) is_error = false;
                }
            }
        }
    } else {
        is_error = sections.stderr.len > 0 or
            toolOutputLooksFailed(output) or
            std.mem.indexOf(u8, sections.footer, "[timeout=") != null or
            std.mem.indexOf(u8, sections.footer, "cancelled") != null or
            std.mem.indexOf(u8, sections.footer, "exit=nonstandard") != null;
    }

    sections.is_error = is_error;
    return sections;
}

const command_semantics = @import("../core/command_semantics.zig");

/// The machine-readable lines a shell result ends with: the exit status,
/// `[noOutputExpected=...]`, the `[shell_result] {...}` contract and the
/// note that the shell's directory was reset. None of them is output.
fn isFooterLine(line: []const u8) bool {
    if (std.mem.startsWith(u8, line, "[shell_result]")) return true;
    // Advice addressed to the model ("prefer the Read tool over `tail`").
    if (std.mem.startsWith(u8, line, "[tool_advice]")) return true;
    if (std.mem.startsWith(u8, line, "Shell cwd was reset to ")) return true;
    if (line.len < 2) return false;
    if (!(line[0] == '[' and line[line.len - 1] == ']')) return false;
    return std.mem.indexOf(u8, line, "exit") != null or
        std.mem.indexOf(u8, line, "timeout") != null or
        std.mem.indexOf(u8, line, "status") != null or
        std.mem.indexOf(u8, line, "cancelled") != null or
        std.mem.startsWith(u8, line, "[noOutputExpected=");
}

fn startsWithAnyIgnoreCase(text: []const u8, needles: []const []const u8) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    for (needles) |needle| {
        if (repl_markdown.startsWithIgnoreCase(trimmed, needle)) return true;
    }
    return false;
}

fn clipMiddleInto(out: []u8, text: []const u8, max_len: usize) []const u8 {
    if (out.len == 0 or max_len == 0) return "";

    // Strip ANSI escapes and other control bytes on the fly. Tool
    // output (bash stdout, file content, HTTP response bodies) is
    // arbitrary and may contain CSI / OSC sequences that, if written
    // straight to the user's terminal, can set window titles, clear
    // the screen, toggle bracketed paste, or (on some emulators like
    // iTerm2 with OSC 1337) execute remote commands. Tool content
    // rendered in the card UI is untrusted -- sanitize it here at the
    // single chokepoint that every card label, value, and line runs
    // through so the terminal never sees raw escapes.
    var sanitized_buf: [2048]u8 = undefined;
    const clean = sanitizeTextInto(&sanitized_buf, text);

    const safe_max = @min(max_len, out.len);
    if (clean.len <= safe_max or safe_max < 4) {
        const take = @min(clean.len, safe_max);
        @memcpy(out[0..take], clean[0..take]);
        return out[0..take];
    }

    const keep = safe_max - 3;
    const left = keep / 2;
    const right = keep - left;
    @memcpy(out[0..left], clean[0..left]);
    @memcpy(out[left .. left + 3], "...");
    @memcpy(out[left + 3 .. left + 3 + right], clean[clean.len - right ..]);
    return out[0 .. left + 3 + right];
}

/// Copy `text` into `dest` with ANSI escape sequences, OSC strings,
/// and other control bytes removed. Tab and regular printable bytes
/// pass through unchanged. Returns the used slice of `dest`; if
/// `text` is longer than `dest` the tail is dropped (the caller then
/// clips the sanitized result further if needed).
fn sanitizeTextInto(dest: []u8, text: []const u8) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < text.len and o < dest.len) {
        const ch = text[i];
        if (ch == 0x1b) {
            i += ansiEscapeByteLength(text[i..]);
            continue;
        }
        if (ch == '\t' or ch >= 0x20 and ch != 0x7f) {
            dest[o] = ch;
            o += 1;
        }
        i += 1;
    }
    return dest[0..o];
}

/// Return the byte length of the ANSI escape sequence beginning at
/// `text[0]` (which must be 0x1b). Recognises CSI (ESC [...), OSC
/// (ESC ]... BEL or ESC ]... ESC \\), and short two-byte escapes.
/// Returns 1 if `text[0]` is not ESC (defensive).
fn ansiEscapeByteLength(text: []const u8) usize {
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

/// An escape for text written straight to the terminal mid-turn. The
/// formatter has no session options, so it paints in the session's active
/// style: its theme, attributes only under NO_COLOR, nothing on a dumb
/// terminal. The next full repaint paints the same rows again from their
/// shape (`repl_render.renderBrandTranscriptRow`).
fn sgr(comptime role: ui_theme.Role) []const u8 {
    return ui_theme.activeAnsi(role);
}

/// The colour of a tone, in the active style.
fn toneColor(tone: Tone) []const u8 {
    return switch (tone) {
        .neutral => "",
        .warning => sgr(.warning),
        .failure => sgr(.error_prefix),
        .accent => sgr(.brand_accent),
        .added => sgr(.added),
        .removed => sgr(.removed),
    };
}

const testing = std.testing;
const removed_word_sgr = ui_theme.ansi(.dark, .removed_word);
const added_word_sgr = ui_theme.ansi(.dark, .added_word);

test "extractDiffPath prefers b path" {
    const path = extractDiffPath("diff --git a/src/old.zig b/src/new.zig\n@@ -1 +1 @@\n").?;
    try testing.expectEqualStrings("src/new.zig", path);
}

test "parseToolSections splits command stderr and footer" {
    const sections = parseToolSections(
        "$ rg foo src\nhit\n[stderr]\nwarning\n[exit_code=1]\n",
        "",
    );
    try testing.expectEqualStrings("rg foo src", sections.command.?);
    try testing.expectEqualStrings("hit", sections.stdout);
    try testing.expectEqualStrings("warning", sections.stderr);
    try testing.expectEqualStrings("[exit_code=1]", sections.footer);
    try testing.expect(sections.is_error);
}

test "parseToolSections rg exit 1 with no stderr is not an error" {
    // Regression: rg returns exit 1 when there are no matches. zcode
    // used to render this as a red error card. command_semantics now
    // overrides the classification when stderr is empty.
    const sections = parseToolSections(
        "$ rg nonexistent src\n[exit_code=1]\n",
        "",
    );
    try testing.expectEqualStrings("rg nonexistent src", sections.command.?);
    try testing.expect(!sections.is_error);
}

test "parseToolSections grep exit 1 with no stderr is not an error" {
    const sections = parseToolSections(
        "$ grep foo *.zig\n[exit_code=1]\n",
        "",
    );
    try testing.expect(!sections.is_error);
}

test "parseToolSections diff exit 1 (files differ) is not an error" {
    const sections = parseToolSections(
        "$ diff a.txt b.txt\n< old\n---\n> new\n[exit_code=1]\n",
        "",
    );
    try testing.expect(!sections.is_error);
}

test "parseToolSections grep exit 2 IS an error even with no stderr" {
    const sections = parseToolSections(
        "$ grep foo missing.txt\n[exit_code=2]\n",
        "",
    );
    try testing.expect(sections.is_error);
}

test "bench-r26: the caller's command drives the semantics with no echo in the output" {
    // The Bash tool result no longer opens with `$ <command>`, so the only
    // place the command can come from is the caller. Without this the
    // `grep`-found-nothing override had nothing to interpret and every such
    // call rendered as a red failure card again.
    const sections = parseToolSections("[exit_code=1]\n", "grep nonexistent src");
    try testing.expectEqualStrings("grep nonexistent src", sections.command.?);
    try testing.expect(!sections.is_error);
}

test "bench-r26: an echo in an older transcript still outranks the caller's command" {
    // A resumed session's transcript holds results an older build wrote. The
    // strip has to keep working, and the echoed text is the command that
    // result really belongs to -- not whatever the current call carries.
    const sections = parseToolSections("$ grep foo src\n[exit_code=1]\n", "ls");
    try testing.expectEqualStrings("grep foo src", sections.command.?);
    try testing.expect(!sections.is_error);
}

test "bench-r26: only Bash's tool_detail becomes a command line on the card" {
    var buf: [8192]u8 = undefined;
    // A non-Bash tool's detail is a path, a pattern or a URL -- not a command
    // -- so the GENERIC card must not grow a `command` line now that
    // `parseToolSections` takes one from the caller.
    const generic = formatToolOutputBlock(&buf, "WebFetch", "https://example.com/doc", "fetched 3 KiB\n");
    try testing.expect(std.mem.indexOf(u8, generic, "command") == null);
    try testing.expect(std.mem.indexOf(u8, generic, "fetched 3 KiB") != null);
}

test "sanitizeTextInto strips CSI colour and OSC title" {
    var buf: [128]u8 = undefined;
    const input = "plain\x1b[31mred\x1b[0m tail\x1b]0;window\x07end";
    const out = sanitizeTextInto(&buf, input);
    try testing.expectEqualStrings("plainred tail" ++ "end", out);
}

test "sanitizeTextInto drops bare ESC and control bytes" {
    var buf: [128]u8 = undefined;
    // ESC followed by a non-[ / non-] byte is a 2-byte Fe/Fs escape;
    // both bytes are dropped. 0x01 is a lone control byte (dropped).
    // Tab is preserved.
    const input = "a\x1bXb\x01c\td";
    const out = sanitizeTextInto(&buf, input);
    try testing.expectEqualStrings("abc\td", out);
}

test "clipMiddleInto sanitizes then clips middle" {
    var buf: [64]u8 = undefined;
    const input = "abcdef\x1b[1;31mHIGHLIGHTED\x1b[0mghijkl";
    const clipped = clipMiddleInto(&buf, input, 10);
    // Sanitized text is "abcdefHIGHLIGHTEDghijkl" (23 chars). Clip to 10 with 3-char ellipsis.
    // Result: "abc" + "..." + "jkl" (left=3, right=4) = "abc...ijkl" (10 chars).
    try testing.expectEqual(@as(usize, 10), clipped.len);
    try testing.expect(std.mem.indexOf(u8, clipped, "\x1b") == null);
    try testing.expect(std.mem.indexOf(u8, clipped, "...") != null);
}

// Bench tui `rewind-restores-a-file-the-model-edited`: a Write was the one
// file-changing tool whose effect never reached the screen. The card said
// "new file created" and the content the model had written appeared nowhere,
// so the only way to see what a tool call had put in a file was to open it.
test "formatEditBlock shows the content a write added" {
    var out: [8192]u8 = undefined;
    const block = formatEditBlock(&out, "seed.txt", "", "BENCHTUI-CLOBBERED-SEED-13\n", 1, true);
    try testing.expect(std.mem.indexOf(u8, block, "Write(seed.txt)") != null);
    try testing.expect(std.mem.indexOf(u8, block, "BENCHTUI-CLOBBERED-SEED-13") != null);
    // No closing marker: the changed lines are the result.
    try testing.expect(std.mem.indexOf(u8, block, "written") == null);
}

test "formatEditBlock still reports an empty write" {
    var out: [8192]u8 = undefined;
    const block = formatEditBlock(&out, "empty.txt", "", "", 1, true);
    try testing.expect(std.mem.indexOf(u8, block, "Write(empty.txt)") != null);
    try testing.expect(std.mem.indexOf(u8, block, "wrote an empty file") != null);
}

test "formatEditBlock caps how many lines a large write prints" {
    var out: [8192]u8 = undefined;
    const many = @import("../core/comptime_str.zig").repeat("line\n", 200);
    const block = formatEditBlock(&out, "big.txt", "", many, 1, true);
    var plain_buf: [8192]u8 = undefined;
    const plain = testPlainRows(&plain_buf, block);
    try testing.expect(std.mem.indexOf(u8, plain, RESULT_FIRST_PREFIX ++ "wrote 200 lines\n") != null);
    try testing.expect(std.mem.indexOf(u8, plain, RESULT_NEXT_PREFIX ++ MORE_PREFIX ++ "190 lines\n") != null);
    // A write's rows are numbered from the top of the file.
    try testing.expect(std.mem.indexOf(u8, plain, RESULT_NEXT_PREFIX ++ " 1 + line\n") != null);
    try testing.expect(std.mem.indexOf(u8, plain, RESULT_NEXT_PREFIX ++ "10 + line\n") != null);
}

test "formatDiffBlock word-highlights a small-change -/+ pair" {
    var out: [8192]u8 = undefined;
    // A -/+ pair differing in only a few chars: shared prefix/suffix,
    // small middle -> change ratio under 0.4 -> word-diff pair path.
    const diff =
        "diff --git a/x.txt b/x.txt\n" ++
        "@@ -1,1 +1,1 @@\n" ++
        "-the quick brown fox\n" ++
        "+the quick brave fox\n";
    const rendered = formatDiffBlock(&out, diff);
    // Bright remove + add word-span SGR codes are present.
    try testing.expect(std.mem.indexOf(u8, rendered, removed_word_sgr) != null);
    try testing.expect(std.mem.indexOf(u8, rendered, added_word_sgr) != null);
}

test "formatDiffBlock falls back to solo lines on near-total rewrite" {
    var out: [8192]u8 = undefined;
    // A -/+ pair that differs almost entirely -> change ratio over 0.4
    // -> two solo lines, no bright word-span.
    const diff =
        "diff --git a/x.txt b/x.txt\n" ++
        "@@ -1,1 +1,1 @@\n" ++
        "-old line text\n" ++
        "+totally different content here\n";
    const rendered = formatDiffBlock(&out, diff);
    try testing.expect(std.mem.indexOf(u8, rendered, removed_word_sgr) == null);
    try testing.expect(std.mem.indexOf(u8, rendered, added_word_sgr) == null);
}

test "formatDiffBlock highlights two separated edits with the middle plain" {
    var out: [8192]u8 = undefined;
    // Two disjoint changed words ("foo"->"baz", "bar"->"qux") with the
    // shared interior " to " unchanged. A single-affix diff would
    // highlight "foo to bar" vs "baz to qux" wholesale; the token diff
    // emits two distinct bright spans per side and leaves " to " plain.
    const diff =
        "diff --git a/x.txt b/x.txt\n" ++
        "@@ -1,1 +1,1 @@\n" ++
        "-rename foo to bar\n" ++
        "+rename baz to qux\n";
    const rendered = formatDiffBlock(&out, diff);
    // Two bright remove spans (foo, bar) and two bright add spans (baz, qux).
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, removed_word_sgr));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, added_word_sgr));
    // The shared interior " to " must appear plain (not inside a span):
    // there is no bright-span opener immediately preceding the literal
    // " to " run on either line.
    try testing.expect(std.mem.indexOf(u8, rendered, removed_word_sgr ++ " to ") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, added_word_sgr ++ " to ") == null);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "syntaxHighlightEnabled defaults on and only a falsy env value turns it off" {
    // Default (unset): highlighting stays on, matching zcode's existing
    // behaviour where context + solo diff lines have always been coloured.
    _ = unsetenv("CLAUDE_CODE_SYNTAX_HIGHLIGHT");
    try testing.expect(syntaxHighlightEnabled());

    // A falsy value (0/false/no/off) is the only thing that turns it off.
    _ = setenv("CLAUDE_CODE_SYNTAX_HIGHLIGHT", "0", 1);
    try testing.expect(!syntaxHighlightEnabled());
    _ = setenv("CLAUDE_CODE_SYNTAX_HIGHLIGHT", "off", 1);
    try testing.expect(!syntaxHighlightEnabled());

    // A truthy value keeps it on.
    _ = setenv("CLAUDE_CODE_SYNTAX_HIGHLIGHT", "1", 1);
    try testing.expect(syntaxHighlightEnabled());

    // An unrecognised value is neither truthy nor falsy -> stays on (default).
    _ = setenv("CLAUDE_CODE_SYNTAX_HIGHLIGHT", "maybe", 1);
    try testing.expect(syntaxHighlightEnabled());

    _ = unsetenv("CLAUDE_CODE_SYNTAX_HIGHLIGHT");
}

test "writeCodeContent with syntax off writes the raw line and no keyword SGR" {
    // When the gate is off, a recognised zig keyword like `const` must
    // NOT pick up the keyword SGR (\x1b[38;5;176m) -- the content is
    // written verbatim and the caller's tone colour is the only colour.
    var buf: [256]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    const line = "const x = 1;";
    try writeCodeContent(&fbs, line, .zig, false);
    const out = buf[0..fbs.end];
    try testing.expectEqualStrings(line, out);
    try testing.expect(std.mem.indexOf(u8, out, (comptime ui_theme.ansi(.dark, .code_keyword))) == null);
}

test "writeDiffCodeLine context line with syntax off emits no keyword SGR" {
    // End-to-end through the diff-line renderer: a context line carrying
    // a zig keyword renders without the keyword highlight when the gate
    // is off. (With the gate on, highlighting still depends on the
    // shouldStyle isatty check, so the on-path SGR is not asserted
    // here -- it is exercised in the existing render tests on a TTY.)
    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    var r: Results = .{ .w = &fbs, .cols = 100, .rows = 1 };
    try writeDiffCodeLine(&r, .context, 1, 1, "const x = 1;", .zig, false);
    const out = buf[0..fbs.end];
    try testing.expect(std.mem.indexOf(u8, out, "const x = 1;") != null);
    try testing.expect(std.mem.indexOf(u8, out, (comptime ui_theme.ansi(.dark, .code_keyword))) == null);
}

test "formatToolOutputBlock renders a flat bullet-and-connector transcript, not a bordered card" {
    // repl-ux-02: the reference renders every tool call as a plain
    // "⏺ Tool(args)" bullet line followed by dim "  ⎿  <result>" lines,
    // never a bordered card (toneRail's "▎" bar + check/X/warning icon).
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Bash", "npm test", "$ npm test\nall tests passed\n[exit_code=0]\n");

    var glyph_line_buf: [64]u8 = undefined;
    const glyph_line = std.fmt.bufPrint(&glyph_line_buf, "{s} Bash(", .{figures.toolCallGlyph()}) catch unreachable;
    var plain_buf: [8192]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, testPlainRows(&plain_buf, block), glyph_line));
    try testing.expect(std.mem.indexOf(u8, block, "Bash(npm test)") != null);
    try testing.expect(std.mem.indexOf(u8, block, figures.CONNECTOR) != null);
    // No leftover card chrome: the old rail bar and check/X/warning icons.
    try testing.expect(std.mem.indexOf(u8, block, "\xe2\x96\x8e") == null);
    try testing.expect(std.mem.indexOf(u8, block, "\xe2\x9c\x93") == null);
    try testing.expect(std.mem.indexOf(u8, block, "\xe2\x9c\x97") == null);
}

/// The call-row bullet, known at compile time so tests can splice it.
const test_bullet = figures.toolCallGlyph();

/// `block` as the transcript stores it: escape sequences gone, rows kept.
fn testPlainRows(out: []u8, block: []const u8) []const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, block, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first and n < out.len) {
            out[n] = '\n';
            n += 1;
        }
        first = false;
        n += sanitizeTextInto(out[n..], line).len;
    }
    return out[0..n];
}

test "a result row hangs off the connector and later rows line up under its text" {
    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    var r: Results = .{ .w = &fbs, .cols = 80 };
    try r.row("412 lines", .neutral);
    try r.row("second", .neutral);
    var plain_buf: [512]u8 = undefined;
    try testing.expectEqualStrings(
        RESULT_FIRST_PREFIX ++ "412 lines\n" ++ RESULT_NEXT_PREFIX ++ "second\n",
        testPlainRows(&plain_buf, buf[0..fbs.end]),
    );
}

test "Bash: output under the call, a connector on its first line only, and a tail for the rest" {
    var out: [8192]u8 = undefined;
    const output =
        "line 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8\nline 9\nline 10\nline 11\nline 12\n" ++
        "\n[exit_code=0]\n[shell_result] {\"schema_version\":1,\"exit_code\":0}\n";
    const block = formatToolOutputBlock(&out, "Bash", "for i in 1 2 3; do echo line $i; done", output);
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Bash(for i in 1 2 3; do echo line $i; done)\n" ++
            RESULT_FIRST_PREFIX ++ "line 1\n" ++
            RESULT_NEXT_PREFIX ++ "line 2\n" ++
            RESULT_NEXT_PREFIX ++ "line 3\n" ++
            RESULT_NEXT_PREFIX ++ MORE_PREFIX ++ "9 lines (ctrl+o to expand)\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Bash: a command with no output says so, and the shell's trailers never show" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Bash", "touch x", "\n[exit_code=0]\n[noOutputExpected=true]\n[shell_result] {\"schema_version\":1}\n");
    try testing.expect(std.mem.indexOf(u8, block, "no output") != null);
    try testing.expect(std.mem.indexOf(u8, block, "exit_code") == null);
    try testing.expect(std.mem.indexOf(u8, block, "shell_result") == null);
    try testing.expect(std.mem.indexOf(u8, block, "noOutputExpected") == null);
}

test "Bash: a failure says how it ended and shows what the command said" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(
        &out,
        "Bash",
        "ls /nonexistent-dir-xyz",
        "\n[stderr]\nls: /nonexistent-dir-xyz: No such file or directory\n[exit_code=1]\n[shell_result] {\"schema_version\":1}\n",
    );
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Bash(ls /nonexistent-dir-xyz)\n" ++
            RESULT_FIRST_PREFIX ++ FAILED_MARK ++ " exit 1\n" ++
            RESULT_NEXT_PREFIX ++ "ls: /nonexistent-dir-xyz: No such file or directory\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Bash: output that mentions a failure is not one when the command exited 0" {
    const sections = parseToolSections("tests: 12 passed, 0 failed\n[exit_code=0]\n[shell_result] {}\n", "zig build test");
    try testing.expect(!sections.is_error);
    try testing.expectEqual(@as(?i32, 0), sections.exit_code);
    try testing.expectEqualStrings("tests: 12 passed, 0 failed", sections.stdout);
}

test "Bash: tool output cannot reach the terminal with its own escape sequences" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Bash", "cat evil", "\x1b]0;pwned\x07\x1b[2Jhello \x1b[31mred\x1b[0m\n[exit_code=0]\n");
    try testing.expect(std.mem.indexOf(u8, block, "\x1b]") == null);
    try testing.expect(std.mem.indexOf(u8, block, "\x1b[2J") == null);
    try testing.expect(std.mem.indexOf(u8, block, "\x1b[31m") == null);
    try testing.expect(std.mem.indexOf(u8, block, "hello red") != null);
}

test "Read: the path and how many lines came back, nothing else" {
    var out: [8192]u8 = undefined;
    // A two-line file ending in a newline: the tool numbers the empty piece
    // after that newline as line 3, which is not a line of the file.
    const block = formatToolOutputBlock(&out, "Read", "notes/calc.py", "     1\xe2\x86\x92def add(a, b):\n     2\xe2\x86\x92    return a + b\n     3\xe2\x86\x92\n");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Read(notes/calc.py)\n" ++ RESULT_FIRST_PREFIX ++ "2 lines\n",
        testPlainRows(&plain_buf, block),
    );
    // An empty line inside the file still counts.
    const inner = formatToolOutputBlock(&out, "Read", "a.txt", "     1\xe2\x86\x92a\n     2\xe2\x86\x92\n     3\xe2\x86\x92b\n     4\xe2\x86\x92");
    try testing.expectEqualStrings(
        test_bullet ++ " Read(a.txt)\n" ++ RESULT_FIRST_PREFIX ++ "3 lines\n",
        testPlainRows(&plain_buf, inner),
    );
}

test "Read: a path inside the working directory is shown relative to it" {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.process.currentPath(rt.io, &cwd_buf);
    var path_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const abs = try std.fmt.bufPrint(&path_buf, "{s}/src/main.zig", .{cwd_buf[0..len]});
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Read", abs, "     1\xe2\x86\x92x\n");
    var plain_buf: [8192]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, testPlainRows(&plain_buf, block), test_bullet ++ " Read(src/main.zig)\n"));
}

test "displayPathInto keeps a relative path and drops a leading ./" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("src/a.zig", displayPathInto(&buf, "./src/a.zig"));
    try testing.expectEqualStrings("src/a.zig", displayPathInto(&buf, "src/a.zig"));
    try testing.expectEqualStrings("**/*.js", displayPathInto(&buf, "**/*.js"));
}

test "Glob: the count, then the first hits, never stuffed into the call's arguments" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Glob", "**/*.js", "Found 2 matching files (sorted by mtime, newest first):\n./src/util.js\n./src/app.js");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Glob(**/*.js)\n" ++
            RESULT_FIRST_PREFIX ++ "2 files\n" ++
            RESULT_NEXT_PREFIX ++ "src/util.js\n" ++
            RESULT_NEXT_PREFIX ++ "src/app.js\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Glob: a search that found nothing says so" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Glob", "**/*.nothing", "no matches found");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Glob(**/*.nothing)\n" ++ RESULT_FIRST_PREFIX ++ "no files found\n",
        testPlainRows(&plain_buf, block),
    );
}

test "a failure message names files the way the call row does" {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.process.currentPath(rt.io, &cwd_buf);
    const cwd = cwd_buf[0..len];
    var msg_buf: [2 * std.fs.max_path_bytes + 64]u8 = undefined;
    const msg = try std.fmt.bufPrint(&msg_buf, "error: file not found '{s}/missing.txt' (cwd {s})", .{ cwd, cwd });
    var out: [2 * std.fs.max_path_bytes + 64]u8 = undefined;
    const rel = relativizeInText(&out, msg);
    try testing.expect(std.mem.startsWith(u8, rel, "error: file not found 'missing.txt' (cwd "));
    // The directory itself, with nothing under it, is left as it is.
    try testing.expect(std.mem.endsWith(u8, rel, ")"));
    try testing.expect(std.mem.indexOf(u8, rel, cwd) != null);
    // Only a path that starts there is shortened, not one that merely contains it.
    const inner = try std.fmt.bufPrint(&msg_buf, "/elsewhere{s}/x", .{cwd});
    try testing.expectEqualStrings(inner, relativizeInText(&out, inner));
}

test "Grep: matches and files counted, then up to five hits" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Grep", "def ", "./calc.py:1:def add(a, b):\n./calc.py:5:def sub(a, b):\n");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Grep(def )\n" ++
            RESULT_FIRST_PREFIX ++ "2 matches in 1 file\n" ++
            RESULT_NEXT_PREFIX ++ "calc.py:1:def add(a, b):\n" ++
            RESULT_NEXT_PREFIX ++ "calc.py:5:def sub(a, b):\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Grep: a hit that reads like an error is still a hit" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Grep", "fail", "errors.go:3:deploy failed: timeout\nerror.zig:9: failed\n");
    try testing.expect(std.mem.indexOf(u8, block, FAILED_MARK) == null);
    try testing.expect(std.mem.indexOf(u8, block, "2 matches in 2 files") != null);
}

test "Grep: files-with-matches and count modes are counted in their own terms" {
    try testing.expectEqual(@as(usize, 3), grepStats("a.zig\nb.zig\nc.zig\n").files);
    try testing.expect(grepStats("a.zig\nb.zig\n").paths_only);
    const counts = grepStats("./a.txt:5\n./b.txt:6\nTotal: 11 matches across 2 files\n");
    try testing.expectEqual(@as(usize, 11), counts.matches);
    try testing.expectEqual(@as(usize, 2), counts.files);
}

test "a search tool's own error is a failure" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Grep", "x", TOOL_ERROR_MARKER ++ "\ngrep error: regex parse error\n");
    try testing.expect(std.mem.indexOf(u8, block, FAILED_MARK ++ " grep error: regex parse error") != null);
}

test "Edit: +N -M counts changed lines, and unchanged lines inside the change are context" {
    var out: [8192]u8 = undefined;
    const block = formatEditBlock(
        &out,
        "calc.py",
        "def sub(a, b):\n    return a - b",
        "def subtract(a, b):\n    \"\"\"Subtract b from a.\"\"\"\n    return a - b",
        5,
        true,
    );
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Edit(calc.py)\n" ++
            RESULT_FIRST_PREFIX ++ "+2 " ++ MINUS_SIGN ++ "1\n" ++
            RESULT_NEXT_PREFIX ++ "5 - def sub(a, b):\n" ++
            RESULT_NEXT_PREFIX ++ "5 + def subtract(a, b):\n" ++
            RESULT_NEXT_PREFIX ++ "6 +     \"\"\"Subtract b from a.\"\"\"\n" ++
            RESULT_NEXT_PREFIX ++ "7       return a - b\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Edit: two changes far apart become two hunks with a gap between them" {
    var out: [8192]u8 = undefined;
    const old_text = "a\nb\nc\nd\ne\nf\ng\nh";
    const new_text = "A\nb\nc\nd\ne\nf\ng\nH";
    const block = formatEditBlock(&out, "x.txt", old_text, new_text, 10, true);
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Edit(x.txt)\n" ++
            RESULT_FIRST_PREFIX ++ "+2 " ++ MINUS_SIGN ++ "2\n" ++
            RESULT_NEXT_PREFIX ++ "10 - a\n" ++
            RESULT_NEXT_PREFIX ++ "10 + A\n" ++
            RESULT_NEXT_PREFIX ++ "11   b\n" ++
            RESULT_NEXT_PREFIX ++ "12   c\n" ++
            RESULT_NEXT_PREFIX ++ " " ++ GAP_ROW ++ "\n" ++
            RESULT_NEXT_PREFIX ++ "15   f\n" ++
            RESULT_NEXT_PREFIX ++ "16   g\n" ++
            RESULT_NEXT_PREFIX ++ "17 - h\n" ++
            RESULT_NEXT_PREFIX ++ "17 + H\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Edit: after a hunk that adds a line, later rows keep one numbering and never repeat a number" {
    var out: [8192]u8 = undefined;
    const old_text = "a\nb\nc\nd\ne\nf\ng\nh";
    const new_text = "a\nX\nb\nc\nd\ne\nf\ng\nH";
    const block = formatEditBlock(&out, "x.txt", old_text, new_text, 10, true);
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Edit(x.txt)\n" ++
            RESULT_FIRST_PREFIX ++ "+2 " ++ MINUS_SIGN ++ "1\n" ++
            RESULT_NEXT_PREFIX ++ "10   a\n" ++
            RESULT_NEXT_PREFIX ++ "11 + X\n" ++
            RESULT_NEXT_PREFIX ++ "12   b\n" ++
            RESULT_NEXT_PREFIX ++ "13   c\n" ++
            RESULT_NEXT_PREFIX ++ " " ++ GAP_ROW ++ "\n" ++
            RESULT_NEXT_PREFIX ++ "16   f\n" ++
            RESULT_NEXT_PREFIX ++ "17   g\n" ++
            RESULT_NEXT_PREFIX ++ "18 - h\n" ++
            RESULT_NEXT_PREFIX ++ "18 + H\n",
        testPlainRows(&plain_buf, block),
    );
}

test "a refused call: rose call row and why it did not run" {
    var out: [8192]u8 = undefined;
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Bash(rm -rf build)\n" ++ RESULT_FIRST_PREFIX ++ FAILED_MARK ++ " denied\n",
        testPlainRows(&plain_buf, formatRefusedToolBlock(&out, "Bash", "rm -rf build", "denied by user")),
    );
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("not run: the workspace has no source files", refusalReason(&buf, "[BLOCKED] tool=Bash cannot run: the workspace has no source files. Exploration tools are blocked."));
    try testing.expectEqualStrings("missing required 'todos' argument for TodoWrite", refusalReason(&buf, "Error: missing required 'todos' argument for TodoWrite"));
    try testing.expectEqualStrings("not in planning mode", refusalReason(&buf, "ExitPlanMode is only valid while planning. Enter planning mode first."));
    try testing.expectEqualStrings("not run", refusalReason(&buf, "  "));
}

test "a dismissed AskUserQuestion reads as the question not answered, not as the tool's raw lines" {
    var out: [8192]u8 = undefined;
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " AskUserQuestion\n" ++ RESULT_FIRST_PREFIX ++ FAILED_MARK ++ " not answered: Which library should we use?\n",
        testPlainRows(&plain_buf, formatRefusedToolBlock(&out, "AskUserQuestion", "", "question=Which library should we use?\nerror=" ++ ask_presentation.DECLINED_NOTE)),
    );
    // Dismissed at the second question: that one is named.
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "not answered: Which features should ship?",
        refusalReason(&buf, "question=Which library should we use?\nanswer=Beta\nquestion=Which features should ship?\nerror=" ++ ask_presentation.DECLINED_NOTE),
    );
}

test "Edit: the lines around the change come from the file, numbered as in the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "calc.py", .data = "one\ntwo\nthree\nNEW\nfive\nsix\nseven\n" });
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/calc.py", .{dir});

    var out: [8192]u8 = undefined;
    const block = formatEditBlock(&out, path, "four", "NEW", 4, true);
    var plain_buf: [8192]u8 = undefined;
    const plain = testPlainRows(&plain_buf, block);
    try testing.expect(std.mem.indexOf(u8, plain, RESULT_FIRST_PREFIX ++ "+1 " ++ MINUS_SIGN ++ "1\n" ++
        RESULT_NEXT_PREFIX ++ "2   two\n" ++
        RESULT_NEXT_PREFIX ++ "3   three\n" ++
        RESULT_NEXT_PREFIX ++ "4 - four\n" ++
        RESULT_NEXT_PREFIX ++ "4 + NEW\n" ++
        RESULT_NEXT_PREFIX ++ "5   five\n" ++
        RESULT_NEXT_PREFIX ++ "6   six\n") != null);

    // When the file does not hold the new text where the edit says, its
    // lines are not borrowed: the numbers would be a guess.
    const misplaced = formatEditBlock(&out, path, "x", "NEW", 2, true);
    try testing.expect(std.mem.indexOf(u8, misplaced, "three") == null);
}

test "Edit: a failed edit is a failure row" {
    var out: [8192]u8 = undefined;
    const block = formatEditBlock(&out, "a.txt", "x", "y", 1, false);
    var plain_buf: [8192]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, testPlainRows(&plain_buf, block), RESULT_FIRST_PREFIX ++ FAILED_MARK ++ " not applied\n"));
}

test "Diff: one block per file, numbered rows, a gap between hunks" {
    var out: [8192]u8 = undefined;
    const diff =
        "diff --git a/x.txt b/x.txt\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        "-alpha\n" ++
        "+ALPHA PLUS SOMETHING ELSE\n" ++
        " beta\n" ++
        "@@ -20,1 +20,1 @@\n" ++
        "-omega\n" ++
        "+OMEGA AND A LOT MORE TEXT\n";
    const block = formatDiffBlock(&out, diff);
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Diff(x.txt)\n" ++
            RESULT_FIRST_PREFIX ++ "+2 " ++ MINUS_SIGN ++ "2\n" ++
            RESULT_NEXT_PREFIX ++ " 1 - alpha\n" ++
            RESULT_NEXT_PREFIX ++ " 1 + ALPHA PLUS SOMETHING ELSE\n" ++
            RESULT_NEXT_PREFIX ++ " 2   beta\n" ++
            RESULT_NEXT_PREFIX ++ " " ++ GAP_ROW ++ "\n" ++
            RESULT_NEXT_PREFIX ++ "20 - omega\n" ++
            RESULT_NEXT_PREFIX ++ "20 + OMEGA AND A LOT MORE TEXT\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Todos: the call's items render as a checklist, done ones included" {
    var out: [8192]u8 = undefined;
    const items =
        \\[{"content":"Read the code","status":"completed"},{"content":"Fix the bug","status":"in_progress","activeForm":"Fixing the bug"},{"content":"Run the tests","status":"pending"}]
    ;
    const block = formatToolOutputBlock(&out, "TodoWrite", items, "todos updated\nopen_count=2\ncompleted_omitted=1\ntodos:\n- [-] Fixing the bug\n- [ ] Run the tests\n");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Todos\n" ++
            RESULT_FIRST_PREFIX ++ TODO_DONE_MARK ++ " Read the code\n" ++
            RESULT_NEXT_PREFIX ++ TODO_ACTIVE_MARK ++ " Fix the bug\n" ++
            RESULT_NEXT_PREFIX ++ TODO_PENDING_MARK ++ " Run the tests\n",
        testPlainRows(&plain_buf, block),
    );
}

test "AskUserQuestion: each answered question is one row, question then answer" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "AskUserQuestion", "", "question=Which library should we use?\nanswer=Beta\nquestion=Which features should ship?\nanswer=Auth, Search");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " AskUserQuestion\n" ++
            RESULT_FIRST_PREFIX ++ "Which library should we use? " ++ figures.ARROW_RIGHT ++ " Beta\n" ++
            RESULT_NEXT_PREFIX ++ "Which features should ship? " ++ figures.ARROW_RIGHT ++ " Auth, Search\n",
        testPlainRows(&plain_buf, block),
    );
    // A dismissed question is not an answer: shown as the tool said it.
    const declined = formatToolOutputBlock(&out, "AskUserQuestion", "", "question=Which library?\nerror=the user declined to answer; do not assume an answer");
    try testing.expect(std.mem.indexOf(u8, declined, figures.ARROW_RIGHT) == null);
}

test "Todos: without the call's items the tool's open list still reads as a checklist" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "TodoWrite", "", "todos updated\nopen_count=2\ncompleted_omitted=1\ntodos:\n- [-] Fixing the bug\n- [ ] Run the tests\n");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Todos\n" ++
            RESULT_FIRST_PREFIX ++ TODO_ACTIVE_MARK ++ " Fixing the bug\n" ++
            RESULT_NEXT_PREFIX ++ TODO_PENDING_MARK ++ " Run the tests\n" ++
            RESULT_NEXT_PREFIX ++ TODO_DONE_MARK ++ " 1 completed\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Edit: an edit the tool refused says why" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Edit", "calc.py", "edit: no match for the text to replace in calc.py\nRead the file again.");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Edit(calc.py)\n" ++
            RESULT_FIRST_PREFIX ++ FAILED_MARK ++ " edit: no match for the text to replace in calc.py\n" ++
            RESULT_NEXT_PREFIX ++ "Read the file again.\n",
        testPlainRows(&plain_buf, block),
    );
}

test "Agent: the description, how the run finished, then the start of its answer" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Agent", "Count the files", "subagent_rounds=1\n---\nThere are 12 files.");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " Agent(Count the files)\n" ++
            RESULT_FIRST_PREFIX ++ "done in 1 round\n" ++
            RESULT_NEXT_PREFIX ++ "There are 12 files.\n",
        testPlainRows(&plain_buf, block),
    );
}

test "a tool that reports an error gets a failure row" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "WebFetch", "https://example.com", "fetch failed: connection refused\n");
    try testing.expect(std.mem.indexOf(u8, block, FAILED_MARK ++ " fetch failed: connection refused") != null);
    // ...and prose that merely mentions a failure does not.
    const prose = formatToolOutputBlock(&out, "WebFetch", "https://example.com", "The page says the build failed twice.\n");
    try testing.expect(std.mem.indexOf(u8, prose, FAILED_MARK) == null);
}

test "an MCP call reads as server and tool, with its arguments laid out" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "mcp__benchtuisrv__echo", "{\"text\":\"hi\",\"n\":2}", "echo:hi");
    var plain_buf: [8192]u8 = undefined;
    try testing.expectEqualStrings(
        test_bullet ++ " benchtuisrv \xc2\xb7 echo(text: \"hi\", n: 2)\n" ++ RESULT_FIRST_PREFIX ++ "echo:hi\n",
        testPlainRows(&plain_buf, block),
    );
    var args_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("text=hi, n=2", jsonArgsInline(&args_buf, "text=hi\nn=2\n"));
}

test "a call row never wraps: its arguments are cut to the terminal" {
    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeCallRow(&fbs, "Bash", @import("../core/comptime_str.zig").repeat("x", 300), 60, .end, .ok);
    var plain_buf: [512]u8 = undefined;
    const row = std.mem.trimEnd(u8, testPlainRows(&plain_buf, buf[0..fbs.end]), "\n");
    try testing.expect(wcwidth.displayWidth(row) < 60);
    try testing.expect(std.mem.endsWith(u8, row, figures.ELLIPSIS ++ ")"));
}

test "a call waiting for approval ends its row with the pending suffix" {
    var buf: [256]u8 = undefined;
    const row = formatPendingToolCall(&buf, "shell", "zig build test");
    var plain_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(test_bullet ++ " Bash(zig build test)" ++ APPROVAL_PENDING_SUFFIX, testPlainRows(&plain_buf, row));
    // Sand: a decision is needed.
    try testing.expect(std.mem.startsWith(u8, row, repl_markdown.ANSI_RESET ++ (comptime ui_theme.ansi(.dark, .warning)) ++ test_bullet));
}

test "lineDiff keeps removed lines ahead of added ones within a change" {
    var ops_buf: [16]DiffOp = undefined;
    const a = [_][]const u8{ "x", "same", "y" };
    const b = [_][]const u8{ "X", "same", "Y" };
    const ops = lineDiff(&ops_buf, &a, &b);
    try testing.expectEqualSlices(DiffOp, &.{ .remove, .add, .equal, .remove, .add }, ops);
}

test "env_registry lists CLAUDE_CODE_SYNTAX_HIGHLIGHT" {
    const env_registry = @import("../core/env_registry.zig");
    var found = false;
    for (env_registry.entries) |e| {
        if (std.mem.eql(u8, e.name, "CLAUDE_CODE_SYNTAX_HIGHLIGHT")) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "advice addressed to the model is not shown as a Bash result" {
    var out: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&out, "Bash", "tail -5 app.log", "last line\n[exit_code=0]\n[tool_advice] prefer the Read tool with `offset=N` over `tail`.\n");
    try testing.expect(std.mem.indexOf(u8, block, "tool_advice") == null);
    try testing.expect(std.mem.indexOf(u8, block, "prefer the Read tool") == null);
    try testing.expect(std.mem.indexOf(u8, block, "last line") != null);
}
