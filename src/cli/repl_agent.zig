const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const repl_spinner_mod = @import("repl_spinner.zig");
const repl_render_mod = @import("repl_render.zig");
const repl_edit_mod = @import("repl_edit.zig");
const repl_markdown = @import("repl_markdown.zig");
const repl_tool_detail = @import("repl_tool_detail.zig");
const repl_panel = @import("repl_panel.zig");
const figures = @import("../core/figures.zig");
const messages = @import("../core/messages.zig");
const wcwidth = @import("../core/wcwidth.zig");
const repl_inline = @import("repl_inline.zig");

const streaming_md_options = .{
    .color_enabled = true,
    .highlight_links = true,
    .highlight_paths = true,
    .highlight_code_blocks = true,
    .color_lists = true,
};

// ── Agent execution glue ──
// Extracted from repl.zig: progress reporter callbacks, approval/ask-user
// UI context wiring, and spinner-to-transcript bridge functions.

pub const SpinnerState = repl_spinner_mod.SpinnerState;
pub const UiTranscript = repl_spinner_mod.UiTranscript;

fn formatEditBlock(out: *[8192]u8, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize, success: bool) []const u8 {
    return repl_edit_mod.formatEditBlock(out, path, old_text, new_text, start_line, success);
}

fn formatToolOutputBlock(out: *[8192]u8, tool_name: []const u8, tool_detail: []const u8, output: []const u8) []const u8 {
    return repl_edit_mod.formatToolOutputBlock(out, tool_name, tool_detail, output);
}

fn formatDiffBlock(out: *[8192]u8, diff_text: []const u8) []const u8 {
    return repl_edit_mod.formatDiffBlock(out, diff_text);
}

// ── Progress reporter callbacks ──

pub fn replProgressUpdate(ctx: *anyopaque, summary: []const u8) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    if (std.mem.startsWith(u8, summary, "running tool ")) {
        state.incrementToolCount();
    }
    state.update(summary);
}

pub fn replEmitEditBlock(ctx: *anyopaque, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize, success: bool) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    var block_buf: [8192]u8 = undefined;
    const block = formatEditBlock(&block_buf, path, old_text, new_text, start_line, success);
    if (block.len == 0) return;

    persistCallBlock(state, block, "");
    paintBlock(state, "", block);
}

/// Show a block that was just persisted to the transcript.
///
/// Fullscreen repaints the frame through the REPL's renderer, so the block
/// appears where the transcript puts it and looks exactly as it will once
/// the turn ends. It used to be written straight to the terminal at the
/// bottom of a scroll region, styled by the block formatter rather than the
/// renderer, which made every block jump and change once the turn's final
/// frame was painted.
///
/// Inline mode writes it at the cursor, over the indicator's line, which
/// the next indicator frame paints again under it.
fn paintBlock(state: *SpinnerState, preface: []const u8, block: []const u8) void {
    if (state.use_fullscreen) {
        repaintTurnFrame(state);
        return;
    }
    const stdout_handle = std.Io.File.stdout().handle;
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    // Text after this block is a reply of its own.
    state.inline_streamed_text = false;
    state.inline_reply_line_start = true;
    // The indicator's line, and the typed-ahead draft under it, if they
    // are on screen.
    if (inlineCursorControl()) _ = std.c.write(stdout_handle, INLINE_CLEAR_INDICATOR.ptr, INLINE_CLEAR_INDICATOR.len);
    repl_inline.beginBlock();
    if (preface.len > 0) _ = std.c.write(stdout_handle, preface.ptr, preface.len);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    if (inlineBlockRows(arena.allocator(), &out.writer, block)) {
        const painted = out.written();
        _ = std.c.write(stdout_handle, painted.ptr, painted.len);
    } else |_| {
        _ = std.c.write(stdout_handle, block.ptr, block.len);
        _ = std.c.write(stdout_handle, ("\n").ptr, ("\n").len);
    }
    repl_inline.endBlock();
    // What streams after the block is a reply of its own: it gets its bullet.
    state.stream_reply_state = .{};
}

/// Whether the inline view may move the cursor about: only on a terminal. A
/// pipe gets the text and the newlines, nothing else.
fn inlineCursorControl() bool {
    return std.c.isatty(std.Io.File.stdout().handle) != 0;
}

/// Takes the inline working indicator off the screen: its row, and the row
/// under it where it shows what is typed during the turn
/// (`repl_spinner.paintIndicatorLocked`). Nothing else is ever below the
/// cursor in the inline view.
const INLINE_CLEAR_INDICATOR = "\r\x1b[J";

/// The options the inline view paints a block with: the session's colour and
/// theme, the brand transcript.
fn inlinePaintOptions() InlinePaintOptions {
    const style = repl_panel.activeStyle();
    return .{ .color_enabled = style.color, .theme = style.theme };
}

const InlinePaintOptions = struct {
    color_enabled: bool,
    theme: @import("../core/ui_theme.zig").ThemeName,
    ui_legacy_transcript: bool = false,
    highlight_links: bool = true,
    highlight_paths: bool = true,
    color_lists: bool = true,
    highlight_code_blocks: bool = true,
    transcript_line_spacing: usize = 0,
};

/// Inline view: a tool block's rows, painted the way the fullscreen
/// transcript paints them (`repl_render.paintTranscriptRows`): bold tool
/// name, muted arguments and results, a diff's colours, and a row wider
/// than the terminal wrapped under its text with its style kept.
fn inlineBlockRows(alloc: std.mem.Allocator, w: *std.Io.Writer, block: []const u8) !void {
    var t = UiTranscript.init(alloc, 0);
    defer t.deinit(alloc);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, block, "\n"), '\n');
    while (it.next()) |raw| {
        const plain = try alloc.alloc(u8, raw.len);
        try t.appendLine(alloc, repl_markdown.stripAnsiInto(plain, raw));
    }
    try repl_render_mod.writeTranscriptTail(w, &t, 0, inlineCols(), inlinePaintOptions());
}

/// The width the inline view lays a block out at: the terminal's, or
/// unbounded for output that is not a terminal.
pub fn inlineCols() usize {
    return if (inlineCursorControl()) repl_spinner_mod.terminalCols() else 4096;
}

/// Inline view, once the turn is over: a line the stream left unfinished --
/// cut short by an interrupt, shown until now as a one-row preview -- is
/// written whole, and the reply's block ends.
pub fn finishInlineStream(state: *SpinnerState) void {
    if (state.use_fullscreen) return;
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    const open = state.inline_stream_open or state.stream_buf_len > 0;
    if (state.stream_buf_len > 0) {
        // Lines already whole (a table held back until it ended) end in
        // their own newline; only a cut line needs one.
        const ends_line = state.stream_buf[state.stream_buf_len - 1] == '\n';
        flushStreamImpl(state, true);
        if (!ends_line) _ = std.c.write(std.Io.File.stdout().handle, ("\n").ptr, ("\n").len);
    }
    state.inline_stream_open = false;
    state.stream_reply_state = .{};
    if (open) repl_inline.endBlock();
}

pub fn replEmitStreamChunk(ctx: *anyopaque, chunk: []const u8) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    if (chunk.len == 0) return;

    state.mutex.lockUncancelable(rt.io);
    if (!state.streaming_active) {
        state.streaming_active = true;
    }
    state.stream_token_count += 1;
    state.mutex.unlock(rt.io);

    var repaint_now = false;
    {
        // Acquire write_mutex for the entire filter+buffer operation. This
        // protects stream_filter (mutated by filterStreamChunk), the stream
        // buffers and stream_md_state from any concurrent flush or reset.
        state.write_mutex.lockUncancelable(rt.io);
        defer state.write_mutex.unlock(rt.io);

        // Filter out raw JSON model output, only show assistant text
        var filter_out: [4096]u8 = undefined;
        const filtered = repl_spinner_mod.filterStreamChunk(&state.stream_filter, chunk, &filter_out);
        if (filtered.len == 0) return;

        if (!state.use_fullscreen) {
            // Inline: drain filtered into stream_buf in as many passes as
            // needed. If the incoming chunk is larger than the remaining
            // room, flush what we have first and then continue copying, so
            // nothing is dropped mid-word on a fast provider.
            var drain_offset: usize = 0;
            while (drain_offset < filtered.len) {
                const remaining_room = state.stream_buf.len - state.stream_buf_len;
                if (remaining_room == 0) {
                    flushStreamToScreen(state);
                    // If nothing could be flushed (no full line yet) we
                    // cannot make progress; fall back to a hard flush that
                    // emits what we have regardless of newline boundaries.
                    if (state.stream_buf.len - state.stream_buf_len == 0) {
                        flushStreamImpl(state, true);
                    }
                    continue;
                }
                const take = @min(filtered.len - drain_offset, remaining_room);
                @memcpy(
                    state.stream_buf[state.stream_buf_len..][0..take],
                    filtered[drain_offset..][0..take],
                );
                state.stream_buf_len += take;
                drain_offset += take;
                if (state.stream_buf_len > state.stream_buf.len - 256) {
                    flushStreamToScreen(state);
                }
            }
        }

        state.stream_last_chunk_ns = clock.nowNanos();

        // Everything streamed so far. In fullscreen this is the reply block
        // the transcript shows while it streams (`syncLiveStreamBlockLocked`).
        const t_remaining = state.stream_transcript_buf.len - state.stream_transcript_len;
        const t_copy = @min(filtered.len, t_remaining);
        if (t_copy > 0) {
            @memcpy(state.stream_transcript_buf[state.stream_transcript_len..][0..t_copy], filtered[0..t_copy]);
            state.stream_transcript_len += t_copy;
        }

        if (state.use_fullscreen and t_copy > 0) {
            state.stream_dirty = true;
            // The indicator thread repaints on its own clock. Without it
            // (spinner off, or no tty to animate) the stream has to.
            repaint_now = !state.indicator_active.load(.acquire) and
                streamRepaintDueAt(true, state.last_repaint_ns, state.stream_last_chunk_ns);
        }
    }
    if (repaint_now) repaintTurnFrame(state);
}

pub fn flushStreamToScreen(state: *SpinnerState) void {
    // Like Claude Code: only display complete lines (truncate at last \n).
    // Incomplete final line stays in buffer until more tokens arrive.
    flushStreamImpl(state, false);
}

/// How long the stream has to be quiet mid-line before the unfinished line is
/// painted anyway. Short enough that a stalled reply shows up while the user
/// is still waiting for it, long enough that a stream arriving token by token
/// is still painted a whole styled line at a time.
pub const STREAM_PARTIAL_REPAINT_STALL_NS: i128 = 250 * std.time.ns_per_ms;

/// Whether `repaintStalledStreamLine` has anything to do at `now_ns`. Split
/// out from the writing so the rule is testable without a terminal.
pub fn shouldRepaintStalledStreamLine(state: *const SpinnerState, now_ns: i128) bool {
    if (state.stream_buf_len == 0) return false;
    const content = state.stream_buf[0..state.stream_buf_len];
    // A complete line is the real flush's job; it styles it properly.
    if (std.mem.findScalar(u8, content, '\n') != null) return false;
    // Already on screen, unchanged: the stall condition stays true for as
    // long as the stream is quiet, so without this the same bytes would be
    // rewritten on every frame tick.
    if (state.stream_partial_painted_len == content.len) return false;
    return now_ns - state.stream_last_chunk_ns >= STREAM_PARTIAL_REPAINT_STALL_NS;
}

/// The stalled line, cut to the single row `repaintStalledStreamLine` paints
/// it on. `cols` is the terminal width; the preview stops one column short of
/// it so no terminal is left holding a pending wrap. A wrapped preview would
/// leave its earlier rows in the scrollback for the `\r\x1b[2K` erase to
/// miss, and the styled flush would then duplicate the text below them.
pub fn buildStalledStreamPreview(out: []u8, content: []const u8, cols: usize) []const u8 {
    return repl_spinner_mod.buildOneRowPreview(out, content, cols -| 1);
}

/// Inline mode: paint the newline-less tail of the stream buffer, so a reply
/// that has not produced a `\n` yet is visible while the turn is still
/// running.
///
/// `flushStreamImpl` deliberately emits only up to the last newline: markdown
/// styling is decided per line, so emitting half a line would commit to a
/// style run before the line that determines it exists. The compromise is to
/// keep the bytes in the buffer and repaint them in place, unstyled, only
/// once the stream has gone quiet. Nothing is consumed, so the eventual real
/// flush still emits the whole line with its styling and overwrites this
/// preview; and because a fast stream never stalls, it keeps paying nothing.
///
/// Fullscreen has no use for this: the streamed reply is part of the
/// transcript there and every repaint renders all of it, the unfinished line
/// included.
pub fn repaintStalledStreamLine(state: *SpinnerState) void {
    if (state.use_fullscreen) return;
    if (!shouldRepaintStalledStreamLine(state, clock.nowNanos())) return;
    const content = state.stream_buf[0..state.stream_buf_len];

    // Cut to the row it is painted on: see `buildStalledStreamPreview`. The
    // buffer is `stream_buf`-sized plus the ellipsis the cut appends.
    var preview_buf: [
        @typeInfo(@TypeOf(state.stream_buf)).array.len +
            repl_spinner_mod.PREVIEW_ELLIPSIS.len
    ]u8 = undefined;
    // The reply's gutter goes in front, as it will once the line is whole.
    var gutter_buf: [32]u8 = undefined;
    var gutter_w = std.Io.Writer.fixed(&gutter_buf);
    var bullet_pending = !state.stream_reply_state.body_started;
    writeInlineReplyGutter(&gutter_w, state, content, &bullet_pending);
    const gutter = gutter_buf[0..gutter_w.end];
    const gutter_cells: usize = if (gutter.len > 0) 2 else 0;
    const cols = repl_spinner_mod.terminalCols();
    const preview = buildStalledStreamPreview(&preview_buf, content, if (cols > gutter_cells) cols - gutter_cells else cols);
    if (preview.len == 0) return;

    // The partial line is the last thing written: rewind to its start
    // (which also takes the indicator off the line the first time).
    openInlineStreamLine(state);
    const stdout_handle = std.Io.File.stdout().handle;
    _ = std.c.write(stdout_handle, ("\r\x1b[2K").ptr, ("\r\x1b[2K").len);
    if (gutter.len > 0) _ = std.c.write(stdout_handle, gutter.ptr, gutter.len);
    _ = std.c.write(stdout_handle, (preview).ptr, (preview).len);
    // The SOURCE length, not the painted length: it is what
    // `shouldRepaintStalledStreamLine` compares to spot a line that has grown
    // since the last repaint.
    state.stream_partial_painted_len = content.len;
}

/// The reply's first bytes go where the indicator was painted: clear that
/// line once, or the text is appended to "Working… (3s · esc to
/// interrupt)".
fn openInlineStreamLine(state: *SpinnerState) void {
    if (state.inline_stream_open) return;
    state.inline_stream_open = true;
    const stdout_handle = std.Io.File.stdout().handle;
    if (inlineCursorControl()) _ = std.c.write(stdout_handle, INLINE_CLEAR_INDICATOR.ptr, INLINE_CLEAR_INDICATOR.len);
    // A reply is a block: one blank row above it.
    repl_inline.beginBlock();
}

/// Undo `repaintStalledStreamLine`'s preview. No-op when none is showing.
fn eraseStalledStreamLine(state: *SpinnerState) void {
    if (state.stream_partial_painted_len == 0) return;
    state.stream_partial_painted_len = 0;
    const stdout_handle = std.Io.File.stdout().handle;
    _ = std.c.write(stdout_handle, ("\r\x1b[2K").ptr, ("\r\x1b[2K").len);
}

/// Inline mode: the stalled-line preview's left gutter, matching what
/// `repl_markdown.writeStyledChunk` will put in front of the finished line --
/// `● ` (bold) on the reply's first line, two spaces on the others, nothing
/// on a blank line or in the middle of a line already started.
fn writeInlineReplyGutter(w: *std.Io.Writer, state: *SpinnerState, line: []const u8, bullet_pending: *bool) void {
    if (!state.inline_reply_line_start) return;
    if (std.mem.trim(u8, line, " \t\r").len == 0) return;
    if (bullet_pending.*) {
        bullet_pending.* = false;
        const style = repl_panel.activeStyle();
        w.writeAll(style.sgr(.bold)) catch {};
        w.writeAll(figures.toolCallGlyph()) catch {};
        w.writeAll(style.sgr(.reset)) catch {};
        w.writeByte(' ') catch {};
    } else {
        w.writeAll("  ") catch {};
    }
}

/// Inline mode: write the buffered stream up to its last newline (all of it
/// with `flush_all`), styled line by line.
fn flushStreamImpl(state: *SpinnerState, flush_all: bool) void {
    if (state.stream_buf_len == 0) return;
    const stdout_handle = std.Io.File.stdout().handle;
    const buf = state.stream_buf[0..state.stream_buf_len];

    // Find last newline - only flush up to there (line-by-line display)
    const complete_end = if (flush_all) state.stream_buf_len else blk: {
        var i: usize = state.stream_buf_len;
        while (i > 0) {
            i -= 1;
            if (buf[i] == '\n') break :blk i + 1;
        }
        break :blk @as(usize, 0); // No complete line yet
    };
    // A table still arriving waits until it has ended: its columns are
    // sized from all of its rows.
    const display_end = if (flush_all) complete_end else repl_markdown.streamHoldBack(buf[0..complete_end], &state.stream_reply_state);
    if (display_end == 0) return;

    const content = buf[0..display_end];

    // Render through markdown formatter for styled streaming output. The
    // styled buffer is 4x the stream buffer because ANSI color escapes
    // inflate each byte of source; the previous 8 KiB was too small for a
    // full 4 KiB flush of code-fence / bold / link content and caused
    // silent mid-line truncation once writeStyledLine hit NoSpaceLeft.
    var styled_buf: [16 * 1024]u8 = undefined;
    var styled_stream = std.Io.Writer.fixed(&styled_buf);
    const styled_writer = &styled_stream;
    const styled_output = blk: {
        // Laid out the way the final reply is: wrapped to the terminal with
        // hanging indents, so the terminal never cuts a word in two.
        repl_markdown.writeStyledChunk(styled_writer, content, streaming_md_options, &state.stream_reply_state, true) catch {};
        // A hard flush can stop mid-line: the stalled-line preview then
        // continues that row instead of starting a new one with a gutter.
        state.inline_reply_line_start = content[content.len - 1] == '\n';
        break :blk styled_buf[0..styled_stream.end];
    };

    // Erase the unstyled stall preview, if one is showing, BEFORE the styled
    // emit below, or the styled line lands after the preview instead of
    // over it.
    eraseStalledStreamLine(state);
    openInlineStreamLine(state);
    _ = std.c.write(stdout_handle, (styled_output).ptr, (styled_output).len);
    if (std.mem.trim(u8, content, " \t\r\n").len > 0) state.inline_streamed_text = true;

    // Keep incomplete line in buffer
    if (display_end < state.stream_buf_len) {
        const remaining = state.stream_buf_len - display_end;
        std.mem.copyForwards(u8, state.stream_buf[0..remaining], state.stream_buf[display_end..state.stream_buf_len]);
        state.stream_buf_len = remaining;
    } else {
        state.stream_buf_len = 0;
    }
    state.stream_last_flush_ns = clock.nowNanos();
}

pub fn replEndStream(ctx: *anyopaque) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));

    if (state.use_fullscreen) {
        // The reply is already in the transcript as a reply block (it was
        // put there with its first byte); finish it, and remember where the
        // first such block since the last tool block starts. If no tool call
        // follows, the turn's final answer is appended as its own block and
        // this copy is dropped (see `stream_persist_mark`).
        state.write_mutex.lockUncancelable(rt.io);
        const repaint = state.stream_dirty;
        finishLiveStreamBlockLocked(state);
        state.write_mutex.unlock(rt.io);

        state.mutex.lockUncancelable(rt.io);
        state.streaming_active = false;
        state.mutex.unlock(rt.io);

        // Whatever arrived since the last frame. No newline, no "streamed N
        // tokens" line: the frame is whole and the indicator owns its row.
        if (repaint) repaintTurnFrame(state);
        return;
    }

    // Inline: flush ALL remaining content including the incomplete line.
    state.write_mutex.lockUncancelable(rt.io);
    flushStreamImpl(state, true);
    state.stream_transcript_len = 0;
    state.inline_stream_open = false;
    // The next streamed text is a new reply, with its own bullet.
    state.stream_reply_state = .{};
    state.write_mutex.unlock(rt.io);

    state.mutex.lockUncancelable(rt.io);
    const was_streaming = state.streaming_active;
    state.streaming_active = false;
    state.mutex.unlock(rt.io);

    // End the reply's line so the indicator does not write over it, and
    // the reply's block.
    if (was_streaming) {
        const stdout_handle = std.Io.File.stdout().handle;
        _ = std.c.write(stdout_handle, ("\n").ptr, ("\n").len);
        repl_inline.endBlock();
    }
}

pub fn replEmitToolOutput(ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8, output: []const u8) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    var block_buf: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&block_buf, tool_name, tool_detail, output);
    if (block.len == 0) return;

    // Keep the UNCLIPPED output so Ctrl+O can show it. The card below is
    // clipped to a handful of lines and used to offer "... +N lines (ctrl+o
    // to expand)" with nothing behind the offer: the transcript stores
    // rendered lines, so everything the card dropped was gone.
    {
        var label_buf: [256]u8 = undefined;
        // A todo call's detail is its items list, not something to title by.
        const titled = tool_detail.len > 0 and !std.mem.eql(u8, repl_edit_mod.canonicalToolDisplayName(tool_name), "Todos");
        const label = if (titled)
            std.fmt.bufPrint(&label_buf, "{s}({s})", .{ tool_name, tool_detail }) catch tool_name
        else
            tool_name;
        repl_tool_detail.record(label, output);
    }

    persistToolBlockDeduped(state, tool_name, output, block);
}

/// A tool call that never ran: denied, refused by a guard, or rejected
/// before it started. It gets a block of its own (a rose call row and why),
/// so the transcript says what the model tried and what came of it.
pub fn replEmitToolRefusal(ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8, output: []const u8) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    var block_buf: [8192]u8 = undefined;
    const block = repl_edit_mod.formatRefusedToolBlock(&block_buf, tool_name, tool_detail, output);
    if (block.len == 0) return;
    persistToolBlockDeduped(state, tool_name, output, block);
}

/// Where `showPendingToolCall` put the pending row.
pub const PendingToolRow = struct {
    /// The pending row's position: the transcript mark to truncate back to,
    /// or, when `running`, the running call row it stands in for.
    mark: usize,
    running: bool = false,
};

/// Fullscreen: show the call the approval dialog is about as a call row
/// with a sand bullet ("● Name(args)  needs approval"). A call that already
/// shows its running row (`replBeginToolCall`) is that row, so the row
/// itself turns sand; otherwise the pending row goes under what the turn
/// has shown so far. Returns what `dropPendingToolCall` takes once the
/// decision is made, or null when nothing was shown. The call's real block
/// (its result, or why it did not run) replaces the row.
pub fn showPendingToolCall(state: *SpinnerState, tool_name: []const u8, tool_detail: []const u8) ?PendingToolRow {
    if (!state.use_fullscreen or tool_name.len == 0) return null;
    var row_buf: [1024]u8 = undefined;
    const row = repl_edit_mod.formatPendingToolCall(&row_buf, tool_name, tool_detail);
    if (row.len == 0) return null;
    in_place: {
        const t = state.transcript orelse break :in_place;
        const alloc = state.transcript_allocator orelse break :in_place;
        state.write_mutex.lockUncancelable(rt.io);
        defer state.write_mutex.unlock(rt.io);
        const idx = newestOpenRunningCallLocked(state) orelse break :in_place;
        const call = &state.running_calls[idx];
        // A sub-agent's calls ask while its Agent row runs: that row is not
        // the call being asked about.
        if (std.mem.eql(u8, callRowName(call.row()) orelse "", "Agent")) break :in_place;
        var clean_buf: [512]u8 = undefined;
        const clean = stripAnsiStackBuf(row, &clean_buf);
        if (t.spliceLines(alloc, call.pos, 1, &.{clean}) catch false) return .{ .mark = call.pos, .running = true };
    }
    const mark = persistBlockMarked(state, row) orelse return null;
    return .{ .mark = mark };
}

/// Take the pending row `showPendingToolCall` showed back out: the running
/// row comes back in its place, or the appended row goes.
pub fn dropPendingToolCall(state: *SpinnerState, pending: PendingToolRow) void {
    const t = state.transcript orelse return;
    const alloc = state.transcript_allocator orelse return;
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    if (!pending.running) return t.truncateTo(alloc, pending.mark);
    for (state.running_calls[0..state.running_call_count]) |*call| {
        if (call.pos != pending.mark or call.done) continue;
        _ = t.spliceLines(alloc, call.pos, 1, &.{call.row()}) catch false;
        return;
    }
}

// ── A tool call's row while it runs (fullscreen) ──
//
// The moment a call starts, its row "● Name(args)" is in the transcript with
// a mint bullet; when it finishes, its block takes the row's place, so the
// same row gets its result rows under it (and a rose bullet and a "✗ why"
// row when it failed or was refused). Before, a call that ran without asking
// had no row at all until it was over.

/// The call row the block of a call to `tool_name` with `tool_detail` opens
/// with, plain, the way the transcript keeps it: what the call shows while it
/// runs is the row its block will keep.
pub fn runningCallRow(out: *[512]u8, tool_name: []const u8, tool_detail: []const u8) []const u8 {
    var block_buf: [8192]u8 = undefined;
    const block = formatToolOutputBlock(&block_buf, tool_name, tool_detail, "");
    const first = block[0 .. std.mem.findScalar(u8, block, '\n') orelse block.len];
    return stripAnsiStackBuf(first, out);
}

/// `ProgressReporter.begin_tool_call`: show the call's row now.
pub fn replBeginToolCall(ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    if (beginRunningCall(state, tool_name, tool_detail)) repaintTurnFrame(state);
}

/// `ProgressReporter.end_tool_call`: the call is over. Its block normally
/// took its row's place already; a call that produced no block loses the
/// row, which would otherwise claim it is still running.
pub fn replEndToolCall(ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    if (endRunningCall(state, tool_name, tool_detail)) repaintTurnFrame(state);
}

/// Put the running row of a call at the end of the transcript and remember
/// where it is. False when nothing was added.
pub fn beginRunningCall(state: *SpinnerState, tool_name: []const u8, tool_detail: []const u8) bool {
    if (!state.use_fullscreen or tool_name.len == 0) return false;
    var row_buf: [512]u8 = undefined;
    const row = runningCallRow(&row_buf, tool_name, tool_detail);
    if (row.len == 0) return false;
    const t = state.transcript orelse return false;
    const alloc = state.transcript_allocator orelse return false;
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    if (state.running_call_count >= SpinnerState.MAX_RUNNING_CALLS) return false;
    // Like any block: a reply streaming now ends above it, and survives.
    if (state.live_block_start != null) finishLiveStreamBlockLocked(state);
    state.stream_persist_mark = null;
    const before = t.end();
    separateTranscriptBlock(t, alloc);
    const pos = t.end();
    t.appendLine(alloc, row) catch return false;
    var call: SpinnerState.RunningCall = .{ .pos = pos, .separated = pos != before, .key = runningCallKey(tool_name, tool_detail) };
    const stored = t.lineAt(pos) orelse row;
    call.row_len = @min(stored.len, call.row_buf.len);
    @memcpy(call.row_buf[0..call.row_len], stored[0..call.row_len]);
    state.running_calls[state.running_call_count] = call;
    state.running_call_count += 1;
    return true;
}

/// What identifies a running call between its begin and its end: the name and
/// detail both are given.
fn runningCallKey(tool_name: []const u8, tool_detail: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(tool_name);
    hasher.update("\x1f");
    hasher.update(tool_detail);
    return hasher.final();
}

/// Forget the running call `tool_name`/`tool_detail` began, removing its row
/// when no block took its place. True when the transcript changed. An end
/// whose begin left no row (too many calls at once, nothing to show) matches
/// nothing and changes nothing: it must not take another call's row away.
pub fn endRunningCall(state: *SpinnerState, tool_name: []const u8, tool_detail: []const u8) bool {
    if (!state.use_fullscreen) return false;
    const key = runningCallKey(tool_name, tool_detail);
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    const calls = state.running_calls[0..state.running_call_count];
    const idx = for (calls, 0..) |*call, i| {
        if (call.key == key) break i;
    } else return false;
    const removed = !calls[idx].done and removeRunningRowLocked(state, idx);
    std.mem.copyForwards(SpinnerState.RunningCall, state.running_calls[idx .. state.running_call_count - 1], state.running_calls[idx + 1 .. state.running_call_count]);
    state.running_call_count -= 1;
    return removed;
}

/// End of the turn: a call row still claiming to run belongs to a call that
/// never finished (the turn failed under it); take it out.
pub fn finishRunningCalls(state: *SpinnerState) void {
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    var i = state.running_call_count;
    while (i > 0) {
        i -= 1;
        if (!state.running_calls[i].done) _ = removeRunningRowLocked(state, i);
    }
    state.running_call_count = 0;
}

/// The name on a call row ("● Name(args)" -> "Name"), or null.
fn callRowName(line: []const u8) ?[]const u8 {
    const bullet = figures.toolCallGlyph();
    if (!std.mem.startsWith(u8, line, bullet) or line.len <= bullet.len + 1 or line[bullet.len] != ' ') return null;
    const rest = line[bullet.len + 1 ..];
    return rest[0 .. std.mem.findScalar(u8, rest, '(') orelse rest.len];
}

/// `line` the way `UiTranscript.appendLine` keeps it.
fn storedLine(out: *[512]u8, line: []const u8) []const u8 {
    return repl_spinner_mod.sanitizeText(std.mem.trimEnd(u8, line, "\r"), out);
}

fn newestOpenRunningCallLocked(state: *SpinnerState) ?usize {
    var i = state.running_call_count;
    while (i > 0) {
        i -= 1;
        if (!state.running_calls[i].done) return i;
    }
    return null;
}

/// The running call a block with first row `first_line` belongs to: the
/// oldest open one showing that very row, else the newest open one of the
/// same tool (a hook may have rewritten the arguments), else none.
fn matchRunningCallLocked(state: *SpinnerState, first_line: []const u8) ?usize {
    var clean_buf: [512]u8 = undefined;
    const row = storedLine(&clean_buf, first_line);
    const calls = state.running_calls[0..state.running_call_count];
    for (calls, 0..) |*call, i| {
        if (!call.done and std.mem.eql(u8, call.row(), row)) return i;
    }
    const name = callRowName(row) orelse return null;
    var i = calls.len;
    while (i > 0) {
        i -= 1;
        if (calls[i].done) continue;
        if (std.mem.eql(u8, callRowName(calls[i].row()) orelse continue, name)) return i;
    }
    return null;
}

/// Move every transcript position recorded after `pos` by `delta` rows:
/// the running calls', and the streamed reply's marks.
fn shiftRunningCallsLocked(state: *SpinnerState, pos: usize, delta: isize) void {
    for (state.running_calls[0..state.running_call_count]) |*call| {
        if (call.pos > pos) call.pos = shifted(call.pos, delta);
    }
    if (state.stream_persist_mark) |mark| {
        if (mark > pos) state.stream_persist_mark = shifted(mark, delta);
    }
    if (state.live_block_start) |start| {
        if (start > pos) state.live_block_start = shifted(start, delta);
    }
}

fn shifted(at: usize, delta: isize) usize {
    return @intCast(@max(0, @as(isize, @intCast(at)) + delta));
}

/// Take running call `idx`'s row out of the transcript, with the blank row
/// that was added above it; when the row was the one between two blank rows,
/// one of them goes too, so the blocks around it keep one blank row between
/// them. Caller holds `write_mutex`.
fn removeRunningRowLocked(state: *SpinnerState, idx: usize) bool {
    const t = state.transcript orelse return false;
    const alloc = state.transcript_allocator orelse return false;
    const call = &state.running_calls[idx];
    call.done = true;
    var start = call.pos;
    var count: usize = 1;
    if (call.separated) {
        start -= 1;
        count += 1;
    } else if (t.lineAt(call.pos + 1)) |after| {
        if (after.len == 0) count += 1;
    }
    if (!(t.spliceLines(alloc, start, count, &.{}) catch false)) return false;
    // A call whose separator was the blank row just removed now sits right
    // under the blank row above the one that went.
    for (state.running_calls[0..state.running_call_count]) |*other| {
        if (other.pos == start + count and count == 2 and !call.separated) other.separated = false;
    }
    shiftRunningCallsLocked(state, call.pos, -@as(isize, @intCast(count)));
    return true;
}

/// A call's block, into the transcript. A call that showed its running row
/// gets the block in that row's place -- the row stays, its result rows come
/// under it, and nothing is drawn twice; any other block is appended. The
/// `preface` (how often the block before it repeated) goes above the block,
/// as a block of its own.
fn persistCallBlock(state: *SpinnerState, block: []const u8, preface: []const u8) void {
    if (!state.use_fullscreen) {
        state.stream_persist_mark = null;
        return;
    }
    const t = state.transcript orelse return;
    const alloc = state.transcript_allocator orelse return;

    var store: [16 * 1024]u8 = undefined;
    var used: usize = 0;
    var lines: [256][]const u8 = undefined;
    var count: usize = 0;
    collectPlainLines(preface, &store, &used, &lines, &count);
    const preface_rows = count;
    if (preface_rows > 0 and count < lines.len) {
        lines[count] = "";
        count += 1;
    }
    const block_start = count;
    collectPlainLines(block, &store, &used, &lines, &count);

    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    if (state.live_block_start != null) finishLiveStreamBlockLocked(state);
    state.stream_persist_mark = null;

    if (count > block_start) {
        if (matchRunningCallLocked(state, lines[block_start])) |idx| {
            const call = &state.running_calls[idx];
            call.done = true;
            if (t.spliceLines(alloc, call.pos, 1, lines[0..count]) catch false) {
                shiftRunningCallsLocked(state, call.pos, @as(isize, @intCast(count)) - 1);
                return;
            }
        }
    }
    if (preface_rows > 0) {
        separateTranscriptBlock(t, alloc);
        for (lines[0..preface_rows]) |line| t.appendLine(alloc, line) catch {};
    }
    separateTranscriptBlock(t, alloc);
    for (lines[block_start..count]) |line| t.appendLine(alloc, line) catch {};
}

/// The non-empty lines of `text` without escape sequences, into `lines`.
fn collectPlainLines(text: []const u8, store: []u8, used: *usize, lines: [][]const u8, count: *usize) void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (count.* >= lines.len or store.len - used.* < 512) return;
        var clean_buf: [512]u8 = undefined;
        const clean = stripAnsiStackBuf(line, &clean_buf);
        @memcpy(store[used.*..][0..clean.len], clean);
        lines[count.*] = store[used.*..][0..clean.len];
        used.* += clean.len;
        count.* += 1;
    }
}

/// A duplicate block is not shown: the call it belongs to loses its row.
fn dropRunningCallForBlock(state: *SpinnerState, block: []const u8) bool {
    if (!state.use_fullscreen) return false;
    const first = block[0 .. std.mem.findScalar(u8, block, '\n') orelse block.len];
    var clean_buf: [512]u8 = undefined;
    const plain = stripAnsiStackBuf(first, &clean_buf);
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    const idx = matchRunningCallLocked(state, plain) orelse return false;
    return removeRunningRowLocked(state, idx);
}

fn persistToolBlockDeduped(state: *SpinnerState, tool_name: []const u8, output: []const u8, block: []const u8) void {
    // Dedupe consecutive identical tool blocks. A dead MCP server
    // returning the same "McpResponseTimeout" error N times in a row
    // used to flood the transcript with N near-identical cards;
    // collapse those into a single card followed by a "(repeated N
    // times)" line on the next non-matching block.
    //
    // Hash uses the RAW output + tool name, NOT the formatted block.
    // Two reasons:
    //
    //  1. The formatted block includes ANSI escape sequences, truncation
    //     markers ("... N more lines omitted"), and detail subtitles
    //     that can drift between rendered calls even when the semantic
    //     output is identical. Hashing the raw output bytes avoids
    //     false misses on legitimate duplicates.
    //  2. TodoWrite is the motivating case: the model occasionally
    //     re-submits the same todo list across rounds. Both calls
    //     produce the same textual output, but renderer truncation
    //     differs slightly based on terminal width / detail length,
    //     producing different block hashes. Raw-output hashing catches
    //     these reliably.
    //
    // The tool_name prefix prevents two different tools from
    // accidentally colliding when they happen to emit the same body
    // (e.g. an empty output).
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(tool_name);
    hasher.update("\x1f"); // separator byte
    hasher.update(output);
    const block_hash = hasher.final();
    if (block_hash == state.last_tool_block_hash and state.last_tool_block_hash != 0) {
        state.last_tool_block_repeats += 1;
        if (dropRunningCallForBlock(state, block)) repaintTurnFrame(state);
        return;
    }

    // The new block differs from the cached one. If we suppressed any
    // duplicates of the previous block, surface the count to the user
    // before printing the new block. Persist the marker into the
    // transcript too so /export and /resume preserve the same view.
    var dedupe_marker_buf: [128]u8 = undefined;
    var dedupe_marker_len: usize = 0;
    if (state.last_tool_block_repeats > 0) {
        const marker = std.fmt.bufPrint(
            &dedupe_marker_buf,
            "  (previous tool result repeated {d} more time{s})\n",
            .{
                state.last_tool_block_repeats,
                if (state.last_tool_block_repeats == 1) @as([]const u8, "") else @as([]const u8, "s"),
            },
        ) catch "";
        dedupe_marker_len = marker.len;
    }
    state.last_tool_block_hash = block_hash;
    state.last_tool_block_repeats = 0;

    persistCallBlock(state, block, dedupe_marker_buf[0..dedupe_marker_len]);
    paintBlock(state, dedupe_marker_buf[0..dedupe_marker_len], block);
}

pub fn replIsCancelled(ctx: *anyopaque) bool {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    return state.cancel_requested.load(.acquire);
}

pub fn replEmitDiffBlock(ctx: *anyopaque, diff_text: []const u8) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    var block_buf: [8192]u8 = undefined;
    const block = formatDiffBlock(&block_buf, diff_text);
    if (block.len == 0) return;

    persistCallBlock(state, block, "");
    paintBlock(state, "", block);
}

// ── The frame while a turn runs (fullscreen) ──

/// Whether streamed text is waiting and the last repaint is far enough back.
pub fn streamRepaintDueAt(dirty: bool, last_repaint_ns: i128, now_ns: i128) bool {
    return dirty and now_ns - last_repaint_ns >= repl_spinner_mod.STREAM_REPAINT_INTERVAL_NS;
}

pub fn streamRepaintDue(state: *SpinnerState, now_ns: i128) bool {
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    return streamRepaintDueAt(state.stream_dirty, state.last_repaint_ns, now_ns);
}

/// Repaint the whole frame while a turn runs: bring the streaming reply's
/// block in the transcript up to date, render through the REPL's own
/// renderer (the live redraw callback; it takes `write_mutex` itself), then
/// put the working indicator back on its row. What is on screen during the
/// turn is therefore exactly what the transcript will show after it: the
/// reply's bullet and hanging indent, the tool calls where they belong, the
/// composer with both rules and the status line on the last row.
pub fn repaintTurnFrame(state: *SpinnerState) void {
    if (!state.use_fullscreen) return;
    const redraw_fn = state.live_redraw_fn orelse return;
    const redraw_ctx = state.live_redraw_ctx orelse return;

    state.write_mutex.lockUncancelable(rt.io);
    syncLiveStreamBlockLocked(state);
    state.stream_dirty = false;
    state.last_repaint_ns = clock.nowNanos();
    state.write_mutex.unlock(rt.io);

    // The redraw applies its delta to the REPL's scroll offset and zeroes the
    // spinner's accumulator, so hand it whatever scrolling is still pending
    // (a wheel event the rate limit did not redraw for) rather than 0, which
    // would drop it.
    redraw_fn(redraw_ctx, state.scroll_offset_delta.swap(0, .acq_rel));

    if (state.indicator_active.load(.acquire)) {
        state.write_mutex.lockUncancelable(rt.io);
        repl_spinner_mod.paintIndicatorLocked(state);
        state.write_mutex.unlock(rt.io);
    }
}

/// The streamed text the way a reply block shows it: no leading blank lines,
/// nothing trailing.
fn streamBlockText(raw: []const u8) []const u8 {
    return std.mem.trimEnd(u8, std.mem.trimStart(u8, raw, "\r\n"), "\r\n \t");
}

/// Append `text` as a reply block, built exactly the way the turn's final
/// answer is (`repl.appendAssistantTranscriptOutput`): the Assistant divider,
/// which the renderer paints as the blank row between blocks, then the text
/// between the block markers. The same lines make the same rows, so a reply
/// looks the same while it streams as after the turn.
fn appendReplyBlock(t: *UiTranscript, alloc: std.mem.Allocator, text: []const u8) void {
    var divider_buf: [96]u8 = undefined;
    const divider = repl_render_mod.formatTranscriptDivider(&divider_buf, "Assistant");
    const items = t.lines.items;
    const repeats_divider = items.len > 0 and std.mem.eql(u8, items[items.len - 1], divider);
    if (divider.len > 0 and !repeats_divider) t.appendLine(alloc, divider) catch {};
    t.appendLine(alloc, repl_render_mod.transcriptAssistantBlockStartMarker()) catch {};
    var line_iter = std.mem.splitScalar(u8, text, '\n');
    while (line_iter.next()) |line| t.appendLine(alloc, line) catch {};
    t.appendLine(alloc, repl_render_mod.transcriptAssistantBlockEndMarker()) catch {};
}

/// Rewrite the streaming reply's block from everything streamed so far.
/// The block is opened by the first non-blank text. Caller holds
/// `write_mutex`.
pub fn syncLiveStreamBlockLocked(state: *SpinnerState) void {
    if (!state.use_fullscreen) return;
    const t = state.transcript orelse return;
    const alloc = state.transcript_allocator orelse return;
    const text = streamBlockText(state.stream_transcript_buf[0..state.stream_transcript_len]);
    if (state.live_block_start) |start| {
        // A block longer than the transcript's capacity has lost its start
        // to eviction: everything left is the block.
        t.truncateTo(alloc, @max(start, t.evicted));
    } else {
        if (text.len == 0) return;
        state.live_block_start = t.end();
    }
    if (text.len > 0) appendReplyBlock(t, alloc, text);
}

/// Close the streaming reply's block: bring it up to date, record where it
/// starts for the end-of-turn replacement, and start the next stream afresh.
/// Caller holds `write_mutex`.
fn finishLiveStreamBlockLocked(state: *SpinnerState) void {
    syncLiveStreamBlockLocked(state);
    if (state.live_block_start) |start| {
        if (state.stream_persist_mark == null) state.stream_persist_mark = start;
    }
    state.live_block_start = null;
    state.stream_transcript_len = 0;
}

// ── How a turn's end reads in the transcript ──

/// What a turn's output is, when it is not an answer.
pub const TurnNotice = enum { none, interrupted, api_error };

/// "Interrupted", hanging under what the turn left behind: the user's
/// message, or the part of the reply that arrived first.
pub const INTERRUPTED_NOTICE = "  " ++ figures.CONNECTOR ++ "  Interrupted \xc2\xb7 tell zcode what to do instead";

pub fn turnNoticeKind(output: []const u8) TurnNotice {
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    if (std.mem.eql(u8, trimmed, messages.INTERRUPT_MESSAGE) or
        std.mem.eql(u8, trimmed, messages.INTERRUPT_MESSAGE_FOR_TOOL_USE)) return .interrupted;
    if (std.mem.startsWith(u8, trimmed, "Model error:")) return .api_error;
    return .none;
}

/// Show a turn that ended on an interrupt or an API error as a notice rather
/// than as a reply. The texts stay what they are in the conversation (the
/// model is trained on the interrupt marker, and headless runs print the
/// error); only how the transcript shows them changes. Returns false, having
/// added nothing, for an ordinary answer.
pub fn appendTurnNotice(alloc: std.mem.Allocator, t: *UiTranscript, output: []const u8) !bool {
    switch (turnNoticeKind(output)) {
        .none => return false,
        .interrupted => try t.appendLine(alloc, INTERRUPTED_NOTICE),
        .api_error => try appendModelErrorNotice(alloc, t, std.mem.trim(u8, output, " \t\r\n")),
    }
    return true;
}

/// The API error, the brand way: a rose "× <what happened>" row, then what to
/// do about it as muted rows hanging under it. `text` is the agent's
/// "Model error: <Name> (provider=…, model=…, http_status=N)\n\n<description,
/// with '- ' hints>\n\nAPI said: <detail>". The provider and model are left
/// out: the status line already names them.
pub fn appendModelErrorNotice(alloc: std.mem.Allocator, t: *UiTranscript, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.first();

    var status: []const u8 = "";
    if (std.mem.find(u8, header, "http_status=")) |i| {
        const rest = header[i + "http_status=".len ..];
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        status = rest[0..end];
    }

    var api_said: []const u8 = "";
    var description: []const u8 = "";
    var hints: [8][]const u8 = undefined;
    var hint_count: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "API said:")) {
            api_said = std.mem.trim(u8, line["API said:".len..], " ");
        } else if (std.mem.startsWith(u8, line, "- ")) {
            if (hint_count < hints.len) {
                hints[hint_count] = line[2..];
                hint_count += 1;
            }
        } else if (description.len == 0) {
            description = line;
        } else if (hint_count < hints.len) {
            hints[hint_count] = line;
            hint_count += 1;
        }
    }

    // The generic hints for an unclassified HTTP status ("check server logs",
    // "may be overloaded") are wrong for most statuses and the user cannot act
    // on the first. Say what to do for the status that came back instead.
    if (std.mem.eql(u8, description, GENERIC_HTTP_ERROR)) {
        if (hintForHttpStatus(status)) |hint| {
            hints[0] = hint;
            hint_count = 1;
        }
    }

    var headline_buf: [1024]u8 = undefined;
    const headline = if (api_said.len > 0 and status.len > 0)
        std.fmt.bufPrint(&headline_buf, "API error {s}: {s}", .{ status, api_said }) catch api_said
    else if (api_said.len > 0)
        std.fmt.bufPrint(&headline_buf, "API error: {s}", .{api_said}) catch api_said
    else if (description.len > 0)
        description
    else
        "The request to the model failed.";

    try appendErrorNotice(alloc, t, headline, hints[0..hint_count]);
}

/// `describeProviderError`'s headline for an HTTP status it has no class for.
const GENERIC_HTTP_ERROR = "The model server returned an unexpected error.";

/// What to do about an unclassified HTTP status: a 4xx is a request the API
/// would not take as sent, a 5xx a failure on the provider's side.
fn hintForHttpStatus(status: []const u8) ?[]const u8 {
    if (status.len != 3) return null;
    return switch (status[0]) {
        '4' => "try again; if it keeps failing, /clear starts a fresh conversation",
        '5' => "the provider failed on its side \xc2\xb7 try again shortly",
        else => null,
    };
}

/// A turn that failed outright (`repl_render.renderFriendlyError`'s "✗ What
/// happened. What to do."), shown like any other error notice: the first
/// sentence on the rose row, the rest hanging under it.
pub fn appendFriendlyErrorNotice(alloc: std.mem.Allocator, t: *UiTranscript, message: []const u8) !void {
    const cross = "\xe2\x9c\x97 ";
    const text = std.mem.trim(u8, if (std.mem.startsWith(u8, message, cross)) message[cross.len..] else message, " ");
    if (std.mem.find(u8, text, ". ")) |i| {
        const rest = std.mem.trim(u8, text[i + 2 ..], " ");
        if (rest.len > 0) return appendErrorNotice(alloc, t, text[0 .. i + 1], &.{rest});
    }
    return appendErrorNotice(alloc, t, text, &.{});
}

/// "× <headline>" then one "  └  <hint>" row per hint, as its own block.
pub fn appendErrorNotice(alloc: std.mem.Allocator, t: *UiTranscript, headline: []const u8, hints: []const []const u8) !void {
    separateTranscriptBlock(t, alloc);
    var row_buf: [1100]u8 = undefined;
    try t.appendLine(alloc, std.fmt.bufPrint(&row_buf, figures.FAILED_MARK ++ " {s}", .{headline}) catch headline);
    for (hints) |hint| {
        try t.appendLine(alloc, std.fmt.bufPrint(&row_buf, "  " ++ figures.CONNECTOR ++ "  {s}", .{hint}) catch hint);
    }
}

// ── Tests ──

const testing = std.testing;

// -- Shared helpers --

/// One blank row between transcript blocks (a reply, a tool call), unless
/// the transcript is empty or already ends on a blank row.
pub fn separateTranscriptBlock(t: *repl_spinner_mod.UiTranscript, alloc: std.mem.Allocator) void {
    const items = t.lines.items;
    if (items.len == 0 or items[items.len - 1].len == 0) return;
    t.appendLine(alloc, "") catch {};
}

fn persistBlockToTranscript(state: *SpinnerState, block: []const u8) void {
    _ = persistBlockMarked(state, block);
}

/// `persistBlockToTranscript`, returning where the block (with the blank
/// row before it) starts in the transcript: the mark `truncateTo` takes to
/// remove it again. Null when nothing was added.
fn persistBlockMarked(state: *SpinnerState, block: []const u8) ?usize {
    if (!state.use_fullscreen) {
        state.stream_persist_mark = null;
        return null;
    }
    // The transcript is read by the frame repaint on the indicator thread.
    state.write_mutex.lockUncancelable(rt.io);
    defer state.write_mutex.unlock(rt.io);
    // A block that lands while a reply is still streaming closes the reply
    // where it stands: what streams after it is a reply of its own, below
    // the block.
    if (state.live_block_start != null) finishLiveStreamBlockLocked(state);
    // A tool block after streamed text makes that text part of the story:
    // it must survive the end of the turn.
    state.stream_persist_mark = null;
    const t = state.transcript orelse return null;
    const alloc = state.transcript_allocator orelse return null;
    const mark = t.end();
    separateTranscriptBlock(t, alloc);
    var line_iter = std.mem.splitScalar(u8, block, '\n');
    while (line_iter.next()) |line| {
        if (line.len == 0) continue;
        var clean_buf: [512]u8 = undefined;
        const clean = stripAnsiStackBuf(line, &clean_buf);
        t.appendLine(alloc, clean) catch {};
    }
    return mark;
}

fn stripAnsiStackBuf(text: []const u8, out: *[512]u8) []const u8 {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            // Skip CSI sequence: ESC [ ... final_byte
            i += 2;
            while (i < text.len and text[i] >= 0x20 and text[i] <= 0x3f) : (i += 1) {}
            if (i < text.len) i += 1; // skip final byte
        } else {
            if (pos < out.len) {
                out[pos] = text[i];
                pos += 1;
            }
            i += 1;
        }
    }
    return out[0..pos];
}

test "repl_agent progress callbacks are reachable" {
    // Compile-time reachability test
    try testing.expect(@TypeOf(replProgressUpdate) == @TypeOf(replProgressUpdate));
    try testing.expect(@TypeOf(replEmitEditBlock) == @TypeOf(replEmitEditBlock));
    try testing.expect(@TypeOf(replEmitStreamChunk) == @TypeOf(replEmitStreamChunk));
    try testing.expect(@TypeOf(replEndStream) == @TypeOf(replEndStream));
    try testing.expect(@TypeOf(replEmitToolOutput) == @TypeOf(replEmitToolOutput));
    try testing.expect(@TypeOf(replEmitDiffBlock) == @TypeOf(replEmitDiffBlock));
}

// bench-r26: a reply with no newline in it was held in `stream_buf` for the
// whole turn, because `flushStreamImpl` emits only up to the last `\n`. The
// user watched a spinner while the answer sat in a buffer, and anything that
// waits to SEE the reply before acting had no window left.
test "a stalled newline-less line is painted, a live one is left to the real flush" {
    var state: SpinnerState = .{};
    const text = "a one line answer";
    @memcpy(state.stream_buf[0..text.len], text);
    state.stream_buf_len = text.len;
    state.stream_last_chunk_ns = 1_000_000_000;

    // Still arriving: leave it alone so the line is painted once, styled.
    try testing.expect(!shouldRepaintStalledStreamLine(&state, 1_000_000_000));
    try testing.expect(!shouldRepaintStalledStreamLine(
        &state,
        1_000_000_000 + STREAM_PARTIAL_REPAINT_STALL_NS - 1,
    ));

    // Gone quiet mid-line: show what arrived.
    const stalled_at = 1_000_000_000 + STREAM_PARTIAL_REPAINT_STALL_NS;
    try testing.expect(shouldRepaintStalledStreamLine(&state, stalled_at));

    // Once painted, the same bytes are not rewritten every frame...
    state.stream_partial_painted_len = text.len;
    try testing.expect(!shouldRepaintStalledStreamLine(&state, stalled_at));
    // ...but a longer line that then stalls again is.
    const more = " plus more";
    @memcpy(state.stream_buf[text.len..][0..more.len], more);
    state.stream_buf_len += more.len;
    try testing.expect(shouldRepaintStalledStreamLine(&state, stalled_at));
}

test "a complete line is never previewed unstyled" {
    var state: SpinnerState = .{};
    const text = "line one\npartial";
    @memcpy(state.stream_buf[0..text.len], text);
    state.stream_buf_len = text.len;
    state.stream_last_chunk_ns = 0;
    // There is a `\n` in the buffer, so flushStreamImpl has styled output to
    // emit and owns the screen; previewing here would duplicate it.
    try testing.expect(!shouldRepaintStalledStreamLine(&state, STREAM_PARTIAL_REPAINT_STALL_NS * 10));
}

test "an empty stream buffer has nothing to preview" {
    var state: SpinnerState = .{};
    try testing.expect(!shouldRepaintStalledStreamLine(&state, STREAM_PARTIAL_REPAINT_STALL_NS * 10));
}

// bench-r26 fix-up: the preview is written at an absolute cursor position
// with no scroll region, so it MUST fit the row it is given. A paragraph is
// one logical line until the model emits `\n\n`, and a >=250ms gap mid
// paragraph is ordinary, so the unclamped write wrapped from the content row
// down over the spinner, the composer border and the footer -- and scrolled
// the whole screen once it reached the last row -- while the single-row erase
// left the overflow behind as a stale duplicate of the line the real styled
// flush was about to emit.
test "a stalled preview of a long paragraph stays inside one row" {
    const paragraph: [600]u8 = @splat('p');
    var out: [1024]u8 = undefined;
    const preview = buildStalledStreamPreview(&out, &paragraph, 80);
    // One spare column: writing the last cell of a row leaves some terminals
    // with a pending wrap that the next byte written would act on.
    try testing.expect(wcwidth.displayWidth(preview) <= 79);
    try testing.expect(std.mem.findScalar(u8, preview, '\n') == null);
}

test "a stalled preview short enough for the row is painted whole" {
    var out: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "a one line answer",
        buildStalledStreamPreview(&out, "a one line answer", 80),
    );
}

fn testFullscreenState(t: *UiTranscript) SpinnerState {
    var state: SpinnerState = .{};
    state.use_fullscreen = true;
    state.transcript = t;
    state.transcript_allocator = testing.allocator;
    return state;
}

fn testStream(state: *SpinnerState, text: []const u8) void {
    @memcpy(state.stream_transcript_buf[state.stream_transcript_len..][0..text.len], text);
    state.stream_transcript_len += text.len;
}

fn expectTranscriptLines(t: *const UiTranscript, want: []const []const u8) !void {
    try testing.expectEqual(want.len, t.lines.items.len);
    for (want, t.lines.items) |w, got| try testing.expectEqualStrings(w, got);
}

// The streamed reply is the transcript's own reply block from its first byte,
// built like the final answer's, so the frame painted mid-stream and the one
// painted after the turn are the same rows.
test "a streaming reply is a reply block from its first byte and is rewritten as it grows" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    try t.appendLine(testing.allocator, "user line");
    var state = testFullscreenState(&t);

    var divider_buf: [96]u8 = undefined;
    const divider = repl_render_mod.formatTranscriptDivider(&divider_buf, "Assistant");
    const start = repl_render_mod.transcriptAssistantBlockStartMarker();
    const end = repl_render_mod.transcriptAssistantBlockEndMarker();

    // Blank text opens nothing.
    testStream(&state, "\n\n");
    syncLiveStreamBlockLocked(&state);
    try testing.expect(state.live_block_start == null);
    try expectTranscriptLines(&t, &.{"user line"});

    testStream(&state, "Hello");
    syncLiveStreamBlockLocked(&state);
    try testing.expectEqual(@as(?usize, 1), state.live_block_start);
    try expectTranscriptLines(&t, &.{ "user line", divider, start, "Hello", end });

    testStream(&state, " world\nline two\n");
    syncLiveStreamBlockLocked(&state);
    try expectTranscriptLines(&t, &.{ "user line", divider, start, "Hello world", "line two", end });

    finishLiveStreamBlockLocked(&state);
    try testing.expectEqual(@as(?usize, 1), state.stream_persist_mark);
    try testing.expect(state.live_block_start == null);
    try testing.expectEqual(@as(usize, 0), state.stream_transcript_len);
    try expectTranscriptLines(&t, &.{ "user line", divider, start, "Hello world", "line two", end });
}

test "a block that lands while a reply streams closes the reply above it" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    var state = testFullscreenState(&t);

    testStream(&state, "Before the tool.");
    syncLiveStreamBlockLocked(&state);
    persistBlockToTranscript(&state, "\xe2\x97\x8f Bash(ls)");
    // The reply stays where it was and survives the end of the turn.
    try testing.expect(state.live_block_start == null);
    try testing.expect(state.stream_persist_mark == null);
    try testing.expectEqualStrings("\xe2\x97\x8f Bash(ls)", t.lines.items[t.lines.items.len - 1]);
    try testing.expect(std.mem.find(u8, t.lines.items[2], "Before the tool.") != null);

    // What streams next is a reply of its own, below the block.
    testStream(&state, "After.");
    syncLiveStreamBlockLocked(&state);
    try testing.expectEqualStrings("After.", t.lines.items[t.lines.items.len - 2]);
    try testing.expect(std.mem.find(u8, t.lines.items[2], "Before the tool.") != null);
}

test "a reply longer than the transcript keeps one copy when its start was evicted" {
    var t = UiTranscript.init(testing.allocator, 4);
    defer t.deinit(testing.allocator);
    var state = testFullscreenState(&t);
    testStream(&state, "a\nb\nc\nd\ne");
    syncLiveStreamBlockLocked(&state);
    syncLiveStreamBlockLocked(&state);
    try testing.expectEqual(@as(usize, 4), t.lines.items.len);
    var count: usize = 0;
    for (t.lines.items) |line| {
        if (std.mem.eql(u8, line, "e")) count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "the frame repaints for streamed text at most every interval" {
    const interval = repl_spinner_mod.STREAM_REPAINT_INTERVAL_NS;
    try testing.expect(!streamRepaintDueAt(false, 0, interval * 10));
    try testing.expect(!streamRepaintDueAt(true, 1_000, 1_000 + interval - 1));
    try testing.expect(streamRepaintDueAt(true, 1_000, 1_000 + interval));
}

test "an interrupted turn reads as a muted notice under what it left, not as a reply" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    try testing.expect(try appendTurnNotice(testing.allocator, &t, messages.INTERRUPT_MESSAGE));
    try testing.expect(try appendTurnNotice(testing.allocator, &t, messages.INTERRUPT_MESSAGE_FOR_TOOL_USE ++ "\n"));
    try expectTranscriptLines(&t, &.{ INTERRUPTED_NOTICE, INTERRUPTED_NOTICE });
    try testing.expect(std.mem.startsWith(u8, INTERRUPTED_NOTICE, "  " ++ figures.CONNECTOR ++ "  "));

    // An answer is left to the caller.
    try testing.expect(!try appendTurnNotice(testing.allocator, &t, "Here is the answer."));
    try testing.expectEqual(@as(usize, 2), t.lines.items.len);
}

test "an API error is a rose mark with the API's own words, and what to do hangs under it" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    try t.appendLine(testing.allocator, "user line");
    const output =
        "Model error: HttpStatusCode (provider=anthropic, model=claude-sonnet-4-5-20250929, http_status=400)\n\n" ++
        "The model server returned an unexpected error.\n" ++
        "  - Check server logs for details\n" ++
        "  - The model may be overloaded; try again shortly\n\n" ++
        "API said: messages: something is wrong with this request";
    try testing.expectEqual(TurnNotice.api_error, turnNoticeKind(output));
    try testing.expect(try appendTurnNotice(testing.allocator, &t, output));
    try expectTranscriptLines(&t, &.{
        "user line",
        "",
        figures.FAILED_MARK ++ " API error 400: messages: something is wrong with this request",
        // A 400 is a request the API would not take: not overload, and not
        // something the server's logs would help the user with.
        "  " ++ figures.CONNECTOR ++ "  try again; if it keeps failing, /clear starts a fresh conversation",
    });
    for (t.lines.items) |line| {
        try testing.expect(std.mem.find(u8, line, "claude-sonnet") == null);
        try testing.expect(std.mem.find(u8, line, "provider=") == null);
    }
}

test "an API error without the API's words leads with what happened" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    try appendModelErrorNotice(testing.allocator, &t, "Model error: ConnectionRefused (provider=ollama, model=qwen)\n\n" ++
        "Connection refused. The model server is not running.\n" ++
        "  - For Ollama: run 'ollama serve' in another terminal");
    try expectTranscriptLines(&t, &.{
        figures.FAILED_MARK ++ " Connection refused. The model server is not running.",
        "  " ++ figures.CONNECTOR ++ "  For Ollama: run 'ollama serve' in another terminal",
    });
}

test "a failed turn's friendly error splits into what happened and what to do" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    try appendFriendlyErrorNotice(testing.allocator, &t, "\xe2\x9c\x97 Rate limit reached for anthropic. Wait briefly and retry.");
    try expectTranscriptLines(&t, &.{
        figures.FAILED_MARK ++ " Rate limit reached for anthropic.",
        "  " ++ figures.CONNECTOR ++ "  Wait briefly and retry.",
    });
}

// ── A tool call's row while it runs ──

fn testCallRow(name: []const u8, detail: []const u8) ![]const u8 {
    const S = struct {
        var buf: [4][512]u8 = undefined;
        var next: usize = 0;
    };
    const slot = &S.buf[S.next % S.buf.len];
    S.next += 1;
    return runningCallRow(slot, name, detail);
}

fn testToolBlock(state: *SpinnerState, name: []const u8, detail: []const u8, output: []const u8) void {
    replEmitToolOutput(@ptrCast(state), name, detail, output);
}

test "a call's row is in the transcript the moment it starts, and its block takes that row's place" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    try t.appendLine(testing.allocator, "user line");
    var state = testFullscreenState(&t);

    const row = try testCallRow("Bash", "sleep 4; echo checked");
    try testing.expectEqualStrings(figures.BLACK_CIRCLE ++ " Bash(sleep 4; echo checked)", row);

    replBeginToolCall(@ptrCast(&state), "Bash", "sleep 4; echo checked");
    try expectTranscriptLines(&t, &.{ "user line", "", row });

    testToolBlock(&state, "Bash", "sleep 4; echo checked", "checked\n[exit_code=0]");
    replEndToolCall(@ptrCast(&state), "Bash", "sleep 4; echo checked");
    // One call row, with its result under it: not a second row.
    try expectTranscriptLines(&t, &.{ "user line", "", row, "  " ++ figures.CONNECTOR ++ "  checked" });
    try testing.expectEqual(@as(usize, 0), state.running_call_count);
}

test "a refused call's row becomes the failed block: the same row, then why" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    var state = testFullscreenState(&t);

    replBeginToolCall(@ptrCast(&state), "Bash", "rm -rf build");
    replEmitToolRefusal(@ptrCast(&state), "Bash", "rm -rf build", "denied by user");
    replEndToolCall(@ptrCast(&state), "Bash", "rm -rf build");
    try expectTranscriptLines(&t, &.{
        figures.BLACK_CIRCLE ++ " Bash(rm -rf build)",
        "  " ++ figures.CONNECTOR ++ "  " ++ repl_edit_mod.FAILED_MARK ++ " denied",
    });
}

test "calls that run together keep their own rows and each block lands on its own" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    var state = testFullscreenState(&t);

    replBeginToolCall(@ptrCast(&state), "Grep", "alpha");
    replBeginToolCall(@ptrCast(&state), "Grep", "beta");
    const alpha = try testCallRow("Grep", "alpha");
    const beta = try testCallRow("Grep", "beta");
    try expectTranscriptLines(&t, &.{ alpha, "", beta });

    testToolBlock(&state, "Grep", "alpha", "a.zig:1:alpha\n");
    replEndToolCall(@ptrCast(&state), "Grep", "alpha");
    testToolBlock(&state, "Grep", "beta", "b.zig:2:beta\nc.zig:5:beta\n");
    replEndToolCall(@ptrCast(&state), "Grep", "beta");

    // alpha's result is under alpha, beta's under beta, and nothing twice:
    // the transcript is exactly the one the two blocks make when they are
    // simply appended one after the other.
    var appended = UiTranscript.init(testing.allocator, 0);
    defer appended.deinit(testing.allocator);
    var appended_state = testFullscreenState(&appended);
    testToolBlock(&appended_state, "Grep", "alpha", "a.zig:1:alpha\n");
    testToolBlock(&appended_state, "Grep", "beta", "b.zig:2:beta\nc.zig:5:beta\n");
    try testing.expectEqualStrings(alpha, appended.lines.items[0]);
    try expectTranscriptLines(&t, appended.lines.items);
    try testing.expectEqual(@as(usize, 0), state.running_call_count);
}

test "the approval question turns the running row sand and gives it back" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    var state = testFullscreenState(&t);

    replBeginToolCall(@ptrCast(&state), "Bash", "make install");
    const row = try testCallRow("Bash", "make install");
    const pending = showPendingToolCall(&state, "Bash", "make install").?;
    try testing.expect(pending.running);
    // Still one row: the call's own, now waiting for a decision.
    try testing.expectEqual(@as(usize, 1), t.lines.items.len);
    try testing.expect(std.mem.endsWith(u8, t.lines.items[0], repl_edit_mod.APPROVAL_PENDING_SUFFIX));

    dropPendingToolCall(&state, pending);
    try expectTranscriptLines(&t, &.{row});

    // Without a running row, the pending row is appended and taken out again.
    var t2 = UiTranscript.init(testing.allocator, 0);
    defer t2.deinit(testing.allocator);
    try t2.appendLine(testing.allocator, "user line");
    var state2 = testFullscreenState(&t2);
    const appended = showPendingToolCall(&state2, "Bash", "make install").?;
    try testing.expect(!appended.running);
    try testing.expectEqual(@as(usize, 3), t2.lines.items.len);
    dropPendingToolCall(&state2, appended);
    try expectTranscriptLines(&t2, &.{"user line"});
}

test "a call that leaves no block loses its row; so does one the turn never finished" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    try t.appendLine(testing.allocator, "user line");
    var state = testFullscreenState(&t);

    replBeginToolCall(@ptrCast(&state), "Bash", "true");
    replEndToolCall(@ptrCast(&state), "Bash", "true");
    try expectTranscriptLines(&t, &.{"user line"});

    replBeginToolCall(@ptrCast(&state), "Bash", "sleep 100");
    replBeginToolCall(@ptrCast(&state), "Read", "src/main.zig");
    finishRunningCalls(&state);
    try expectTranscriptLines(&t, &.{"user line"});
    try testing.expectEqual(@as(usize, 0), state.running_call_count);
}

test "a call that got no row ends without taking another call's row away" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    var state = testFullscreenState(&t);

    // A sub-agent's row, then as many calls as there are slots for.
    replBeginToolCall(@ptrCast(&state), "Agent", "Count the files");
    var detail_bufs: [SpinnerState.MAX_RUNNING_CALLS][24]u8 = undefined;
    var i: usize = 1;
    while (i < SpinnerState.MAX_RUNNING_CALLS) : (i += 1) {
        replBeginToolCall(@ptrCast(&state), "Read", try std.fmt.bufPrint(&detail_bufs[i], "file{d}.zig", .{i}));
    }
    try testing.expectEqual(SpinnerState.MAX_RUNNING_CALLS, state.running_call_count);
    const rows_before = t.lines.items.len;
    const newest_before = try testing.allocator.dupe(u8, t.lines.items[rows_before - 1]);
    defer testing.allocator.free(newest_before);

    // One call too many gets no row; its end must leave every other row,
    // the newest (another call, still running) included, where it is.
    replBeginToolCall(@ptrCast(&state), "Read", "one-too-many.zig");
    replEndToolCall(@ptrCast(&state), "Read", "one-too-many.zig");
    // So must the end of a call that had nothing to show.
    replEndToolCall(@ptrCast(&state), "", "");
    try testing.expectEqual(rows_before, t.lines.items.len);
    try testing.expectEqual(SpinnerState.MAX_RUNNING_CALLS, state.running_call_count);
    try testing.expectEqualStrings(newest_before, t.lines.items[rows_before - 1]);
    try testing.expectEqualStrings(try testCallRow("Agent", "Count the files"), t.lines.items[0]);

    // The calls that did get a row still end as theirs.
    replEndToolCall(@ptrCast(&state), "Agent", "Count the files");
    try testing.expectEqual(SpinnerState.MAX_RUNNING_CALLS - 1, state.running_call_count);
    try testing.expect(!std.mem.eql(u8, t.lines.items[0], try testCallRow("Agent", "Count the files")));
    finishRunningCalls(&state);
}

test "a block of another kind arriving mid-call does not take the call's row" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    var state = testFullscreenState(&t);

    replBeginToolCall(@ptrCast(&state), "mcp__docs__search", "{\"q\":\"x\"}");
    const row = t.lines.items[0];
    var row_copy: [512]u8 = undefined;
    @memcpy(row_copy[0..row.len], row);
    // A server notification while the call runs: a block of its own.
    testToolBlock(&state, "MCP", "notifications/progress", "{}");
    try testing.expectEqualStrings(row_copy[0..row.len], t.lines.items[0]);
    try testing.expectEqual(@as(usize, 1), state.running_call_count);
    try testing.expect(!state.running_calls[0].done);
}

test "inline mode keeps no running rows" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    var state = testFullscreenState(&t);
    state.use_fullscreen = false;
    try testing.expect(!beginRunningCall(&state, "Bash", "ls"));
    try testing.expectEqual(@as(usize, 0), t.lines.items.len);
}

test "UiTranscript.spliceLines replaces a range by lifetime position" {
    var t = UiTranscript.init(testing.allocator, 0);
    defer t.deinit(testing.allocator);
    for ([_][]const u8{ "a", "b", "c" }) |line| try t.appendLine(testing.allocator, line);
    try testing.expect(try t.spliceLines(testing.allocator, 1, 1, &.{ "b1", "b2" }));
    try expectTranscriptLines(&t, &.{ "a", "b1", "b2", "c" });
    try testing.expect(try t.spliceLines(testing.allocator, 0, 2, &.{}));
    try expectTranscriptLines(&t, &.{ "b2", "c" });
    try testing.expect(!try t.spliceLines(testing.allocator, 1, 5, &.{"x"}));
    // A position that has left from the front is not there to replace.
    t.clear(testing.allocator);
    try testing.expect(!try t.spliceLines(testing.allocator, 0, 1, &.{"x"}));
}
