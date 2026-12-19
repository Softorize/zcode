const std = @import("std");
const builtin = @import("builtin");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const http_common = @import("../providers/common.zig");
const repl_markdown = @import("repl_markdown.zig");
const spinner_glyph = @import("../core/spinner_glyph.zig");
const streaming_child = @import("../core/streaming_child.zig");
const ui_theme = @import("../core/ui_theme.zig");
const wcwidth = @import("../core/wcwidth.zig");

const SPINNER_FRAME_INTERVAL_NS: u64 = 120 * std.time.ns_per_ms;
/// How often, at most, the frame is repainted while a reply streams in. Every
/// repaint goes through the REPL's own renderer, so it is a whole frame; this
/// keeps a fast stream at a few frames a second.
pub const STREAM_REPAINT_INTERVAL_NS: i128 = 200 * std.time.ns_per_ms;
const THINKING_INPUT_POLL_INTERVAL_NS: u64 = 8 * std.time.ns_per_ms;

/// Gate the animated morph-glyph cycle. The reference cycles a 6-glyph
/// `·✢✳✶✻✽` set forward then reversed; a prior zcode simplification
/// collapsed the leading glyph to a single static ● because the old
/// breathing cycle "felt like the text was moving". This reintroduces a
/// controlled glyph animation (matching the reference) behind a flag so it
/// can be reverted to the static dot if the same feedback recurs. Default
/// on; set ZCODE_STATIC_SPINNER_GLYPH=1 to fall back to the static ●.
fn animatedGlyphEnabled() bool {
    if (@import("../core/env.zig").getenv("ZCODE_STATIC_SPINNER_GLYPH")) |v| {
        if (v.len > 0) return false;
    }
    return true;
}

/// The morph-glyph set for this terminal, selected once per spinner run
/// from $TERM and the host platform per the reference's
/// getDefaultCharacters().
fn currentGlyphSet() [spinner_glyph.SET_LEN][]const u8 {
    const term = @import("../core/env.zig").getenv("TERM") orelse "";
    const is_darwin = builtin.os.tag == .macos;
    return spinner_glyph.defaultCharacters(term, is_darwin);
}

/// A block of lines appended as one unit, named so it can be taken back
/// later -- Ctrl+O's expanded tool detail.
///
/// It is a pair of positions in the transcript's LIFETIME, not indices and
/// not a count from either end, because neither of those survives the two
/// things that happen between appending a block and collapsing it: the front
/// evicts once `max_lines` is reached (so a saved `lines.items.len`, and the
/// difference between two of them, name different rows afterwards -- when the
/// transcript is already full the difference is a flat zero), and a turn can
/// append under the block (so "the last N lines" is somebody else's content).
pub const LineSpan = struct {
    /// Lifetime position of the first line in the block.
    start: usize = 0,
    /// One past the lifetime position of the last line.
    end: usize = 0,

    pub const none: LineSpan = .{ .start = 0, .end = 0 };

    pub fn isEmpty(self: LineSpan) bool {
        return self.end <= self.start;
    }
};

pub const UiTranscript = struct {
    lines: std.array_list.Managed([]u8),
    max_lines: usize,
    /// How many lines have left the transcript from the front over its
    /// lifetime (front eviction, plus `clear`). `evicted + index` is a line's
    /// lifetime position, which is what a `LineSpan` records.
    evicted: usize = 0,

    pub fn init(allocator: std.mem.Allocator, max_lines: usize) UiTranscript {
        return .{
            .lines = std.array_list.Managed([]u8).init(allocator),
            .max_lines = max_lines,
        };
    }

    pub fn deinit(self: *UiTranscript, allocator: std.mem.Allocator) void {
        for (self.lines.items) |line| allocator.free(line);
        self.lines.deinit();
    }

    /// Drop every line. Used to clear the welcome screen the first
    /// time the user submits input — that way the conversation
    /// doesn't share screen space with the cheat-sheet banner.
    pub fn clear(self: *UiTranscript, allocator: std.mem.Allocator) void {
        for (self.lines.items) |line| allocator.free(line);
        // Everything that was here left from the front as far as lifetime
        // positions are concerned, so `end()` stays monotonic and any span
        // recorded before the clear now names rows that are gone -- which is
        // the truth, and makes `removeSpan` on a stale span a no-op.
        self.evicted += self.lines.items.len;
        self.lines.clearRetainingCapacity();
    }

    /// One past the lifetime position of the last line: the `start` a block
    /// appended next would get.
    pub fn end(self: *const UiTranscript) usize {
        return self.evicted + self.lines.items.len;
    }

    /// Drop every line at or after absolute position `mark` (a value
    /// `end()` returned earlier). A mark that has already been evicted
    /// from the front leaves the transcript alone.
    pub fn truncateTo(self: *UiTranscript, allocator: std.mem.Allocator, mark: usize) void {
        if (mark < self.evicted) return;
        const keep = mark - self.evicted;
        while (self.lines.items.len > keep) {
            const line = self.lines.pop() orelse break;
            allocator.free(line);
        }
    }

    pub fn appendLine(self: *UiTranscript, allocator: std.mem.Allocator, line: []const u8) !void {
        const owned = try ownLine(allocator, line);
        errdefer allocator.free(owned);
        try self.lines.append(owned);
        self.evictOverflow(allocator);
    }

    /// `line` as the transcript keeps it: sanitized, in memory of its own.
    fn ownLine(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        // Dynamically size the sanitization buffer to avoid overflow on long lines.
        const buf_len = @max(@as(usize, 2048), trimmed.len + 1);
        const clean_buf = try allocator.alloc(u8, buf_len);
        defer allocator.free(clean_buf);
        const clean = sanitizeText(trimmed, clean_buf);
        return allocator.dupe(u8, clean);
    }

    fn evictOverflow(self: *UiTranscript, allocator: std.mem.Allocator) void {
        if (self.max_lines > 0 and self.lines.items.len > self.max_lines) {
            const overflow = self.lines.items.len - self.max_lines;
            var i: usize = 0;
            while (i < overflow) : (i += 1) {
                const dropped = self.lines.orderedRemove(0);
                allocator.free(dropped);
            }
            self.evicted += overflow;
        }
    }

    /// The line at lifetime position `pos`, or null once it has left.
    pub fn lineAt(self: *const UiTranscript, pos: usize) ?[]const u8 {
        if (pos < self.evicted or pos - self.evicted >= self.lines.items.len) return null;
        return self.lines.items[pos - self.evicted];
    }

    /// Replace the `remove` lines from lifetime position `pos` on with
    /// `new_lines` (kept the way `appendLine` keeps a line). Every line after
    /// them moves by the difference, so a position recorded past `pos` has
    /// to be moved with it. False, with nothing changed, when the range is
    /// no longer (or not yet) all in the transcript.
    pub fn spliceLines(self: *UiTranscript, allocator: std.mem.Allocator, pos: usize, remove: usize, new_lines: []const []const u8) !bool {
        if (pos < self.evicted) return false;
        const at = pos - self.evicted;
        if (at + remove > self.lines.items.len) return false;
        const owned = try allocator.alloc([]u8, new_lines.len);
        defer allocator.free(owned);
        var made: usize = 0;
        errdefer for (owned[0..made]) |line| allocator.free(line);
        for (new_lines) |line| {
            owned[made] = try ownLine(allocator, line);
            made += 1;
        }
        if (new_lines.len > remove) try self.lines.ensureUnusedCapacity(new_lines.len - remove);
        for (self.lines.items[at .. at + remove]) |line| allocator.free(line);
        self.lines.replaceRangeAssumeCapacity(at, remove, owned);
        self.evictOverflow(allocator);
        return true;
    }

    /// Drop the lines a `LineSpan` names, and report how many were still
    /// there to drop. Whatever of the span has already been evicted from the
    /// front is simply not there to remove, and a span from before a `clear`
    /// removes nothing.
    ///
    /// The span is CONSUMED -- reset to `.none` -- because removing lines
    /// from the middle shifts the lifetime positions of every line after
    /// them. A span recorded before this call would therefore name the wrong
    /// rows, including this span itself on a second call, so only one span
    /// may be live at a time: record a span, remove it, record the next. A
    /// span recorded AFTER this call is unaffected, since `end()` moves down
    /// with the lines.
    pub fn removeSpan(self: *UiTranscript, allocator: std.mem.Allocator, span_ref: *LineSpan) usize {
        const span = span_ref.*;
        span_ref.* = .none;
        if (span.isEmpty()) return 0;
        const lo_pos = @max(span.start, self.evicted);
        const hi_pos = @min(span.end, self.end());
        if (hi_pos <= lo_pos) return 0;
        const lo = lo_pos - self.evicted;
        const hi = hi_pos - self.evicted;
        var i = hi;
        while (i > lo) : (i -= 1) {
            const dropped = self.lines.orderedRemove(i - 1);
            allocator.free(dropped);
        }
        return hi - lo;
    }

    pub fn appendText(self: *UiTranscript, allocator: std.mem.Allocator, text: []const u8) !void {
        var it = std.mem.splitScalar(u8, text, '\n');
        var added = false;
        while (it.next()) |line| {
            try self.appendLine(allocator, line);
            added = true;
        }
        if (!added) {
            try self.appendLine(allocator, text);
        }
    }
};

/// Callback invoked from the spinner thread when a scroll event
/// arrives during thinking and the main thread has registered a
/// live-redraw handler. `delta` is the signed row delta (positive
/// = user scrolled UP, negative = scrolled DOWN). The handler owns
/// applying the delta to its scroll_offset variable and redrawing
/// the transcript window -- the spinner side just fires the event.
pub const LiveRedrawCallback = *const fn (ctx: *anyopaque, delta: i32) void;

pub const SpinnerState = struct {
    mutex: std.Io.Mutex = .init,
    write_mutex: std.Io.Mutex = .init,
    /// Sized for the longest progress line the agent can emit
    /// (`agent_history.emitProgressFmt` formats into 192 bytes), so a
    /// "running tool Read: read <path>" line keeps the file name the
    /// indicator shows.
    latest: [192]u8 = @splat(0),
    latest_len: usize = 0,
    started_ns: i128 = 0,
    summary_items: [6][80]u8 = @splat(@splat(0)),
    summary_lens: [6]u8 = @splat(0),
    summary_count: usize = 0,
    use_fullscreen: bool = false,
    bottom_margin: usize = 0,
    transcript: ?*UiTranscript = null,
    transcript_allocator: ?std.mem.Allocator = null,
    streaming_active: bool = false,
    tool_use_count: usize = 0,
    /// Set to true when the user presses Escape during agent work.
    /// The agent loop checks this between rounds and tool calls.
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Count of consecutive Escape presses during agent work.
    escape_press_count: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Timestamp of last Escape press (seconds) for triple-press timeout.
    last_escape_ts: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    stream_buf: [4096]u8 = undefined,
    stream_buf_len: usize = 0,
    stream_last_flush_ns: i128 = 0,
    /// When the last streamed chunk was appended to `stream_buf`. Read by
    /// `repl_agent.repaintStalledStreamLine` to tell "the model is still
    /// producing this line" from "this line is all there is going to be for
    /// a while".
    stream_last_chunk_ns: i128 = 0,
    /// How many bytes of an UNSTYLED preview of the unfinished line are on
    /// screen; 0 when none is. The real flush erases the preview before
    /// emitting the styled line, so it never survives into the transcript.
    stream_partial_painted_len: usize = 0,
    stream_transcript_buf: [32768]u8 = undefined,
    stream_transcript_len: usize = 0,
    /// Absolute transcript position (`UiTranscript.end()`) of the first
    /// streamed-text block persisted since the last tool block, or null.
    /// The turn's final answer is appended separately, so the copy that
    /// streaming left behind from this position on is removed first.
    stream_persist_mark: ?usize = null,
    /// Scroll offset adjusted by arrow keys during agent work (for fullscreen)
    scroll_offset_delta: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
    stream_token_count: usize = 0,
    /// Queued user input typed during thinking. Protected by mutex.
    queued_input: [4096]u8 = undefined,
    queued_input_len: usize = 0,
    /// Set to true when user submits queued input (Enter during thinking).
    /// Retained as a wake-up signal for the main loop even though the
    /// actual prompts now live in prompt_queue below.
    queued_input_submitted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Multi-slot prompt queue, ported in spirit from claude-code-main/
    /// src/utils/messageQueueManager.ts. When the user presses Enter
    /// while the agent is still working, the current queued_input
    /// buffer is copied into the next free slot and the buffer is
    /// cleared so another prompt can be typed on top. The main loop
    /// drains the queue FIFO between turns via dequeuePromptLocked.
    ///
    /// Fixed-size storage keeps the allocator out of the spinner-thread
    /// hot path. 8 slots @ 4 KB each = 32 KB, plenty for interactive
    /// use. Overflow rejects the new prompt rather than overwriting
    /// earlier entries so typing too fast never silently loses work.
    prompt_queue: [MAX_QUEUED_PROMPTS][QUEUED_PROMPT_CAP]u8 = undefined,
    prompt_queue_lens: [MAX_QUEUED_PROMPTS]usize = @splat(0),
    prompt_queue_count: usize = 0,
    /// Set to true when a scroll event occurs and a re-render is needed
    scroll_render_needed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Current absolute scroll offset for live rendering during thinking
    live_scroll_offset: usize = 0,
    /// Live-redraw callback invoked from the spinner thread when a
    /// scroll event fires during thinking. The main thread wires
    /// this up with a closure over the transcript, options, and the
    /// caller-owned scroll_offset variable -- the spinner thread is
    /// then free to trigger a full transcript re-render without
    /// needing to know how the REPL lays out its buffers. When the
    /// callback is null (e.g. during non-interactive runs or early
    /// startup), the scroll delta is still accumulated but the
    /// re-render is deferred until after the turn completes.
    live_redraw_ctx: ?*anyopaque = null,
    live_redraw_fn: ?LiveRedrawCallback = null,
    /// Last wall-clock ns the live redraw callback fired. Rapid wheel
    /// bursts can produce more events than the terminal can paint.
    /// We still poll input every few milliseconds, but cap actual
    /// redraws at the display-friendly cadence below.
    last_live_redraw_ns: i128 = 0,
    /// Markdown render state for streaming output formatting
    stream_md_state: repl_markdown.MarkdownRenderState = .{},
    /// Inline mode: the streamed reply's layout state (code block, table),
    /// carried from one flushed chunk to the next.
    stream_reply_state: repl_markdown.ReplyBlockState = .{},

    /// Hash of the last tool block written to the terminal. Used by
    /// replEmitToolOutput to fold consecutive identical blocks (e.g.
    /// repeated "MCP invoke failed: McpResponseTimeout" cards from a
    /// dead MCP server) into a single "(repeated N more times)" line
    /// instead of bloating the transcript with N copies of the same
    /// error. 0 sentinel = no previous block / cache cleared.
    last_tool_block_hash: u64 = 0,
    /// Number of consecutive duplicate tool blocks that have been
    /// suppressed since the last unique block was emitted. Flushed
    /// just before the next non-duplicate block (or end of turn) so
    /// the user can see how many repeats actually happened.
    last_tool_block_repeats: usize = 0,

    // Stream JSON filter state: filters raw JSON model output to only show assistant text
    stream_filter: StreamFilterState = .{},

    /// Passive "tip on the spinner" line (Phase 14.13). Set once at turn start
    /// by the main thread (via setTip) from the longest-since-shown relevant
    /// tip; rendered on its own row below the spinner status. Empty = no tip.
    /// The main thread is also responsible for recording the tip as shown
    /// exactly once per turn so the spinner thread's frequent re-renders never
    /// double-count it.
    tip_buf: [200]u8 = @splat(0),
    tip_len: usize = 0,

    /// How the working indicator paints itself, copied from the REPL's
    /// options at turn start (`applyUiOptions`): the spinner thread has no
    /// options of its own.
    theme: ui_theme.ThemeName = .dark,
    styled: bool = true,
    /// The legacy footer keeps two gutters and a separate status row, which
    /// moves the composer up. See `composerTopRowFor`.
    legacy_chrome: bool = false,
    /// Transcript position (`UiTranscript.end()`) where the reply streaming
    /// right now begins, or null between streams. Fullscreen only: the
    /// streamed text lives in the transcript as an ordinary reply block from
    /// its first byte, and `repl_agent.syncLiveStreamBlockLocked` rewrites
    /// that block as the text grows. Guarded by `write_mutex`.
    live_block_start: ?usize = null,
    /// Streamed text has arrived that the screen does not show yet. Guarded
    /// by `write_mutex`.
    stream_dirty: bool = false,
    /// When the frame was last repainted (`repl_agent.repaintTurnFrame`).
    last_repaint_ns: i128 = 0,
    /// The indicator glyph's frame counter.
    indicator_frame: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// True while the spinner thread owns the indicator row.
    indicator_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The composer's input row shows something the spinner painted there
    /// (typed-ahead text or the queued-messages hint) and has to be cleared
    /// once there is nothing to show.
    input_row_painted: bool = false,
    /// Inline mode: the reply has started writing on the indicator's line,
    /// which was cleared for it first. Guarded by `write_mutex`.
    inline_stream_open: bool = false,
    /// Inline mode: reply text reached the screen since the turn started or
    /// since the last tool block, so the turn's closing answer is already
    /// there and must not be printed a second time. Guarded by `write_mutex`.
    inline_streamed_text: bool = false,
    /// Inline mode: the next streamed byte starts a screen line, so it gets
    /// the reply's gutter. Guarded by `write_mutex`.
    inline_reply_line_start: bool = true,
    /// A short-lived phrase that replaces the indicator's verb phrase until
    /// `notice_until_ns` (Ctrl+B's "moving the command to the background").
    notice_buf: [96]u8 = @splat(0),
    notice_len: usize = 0,
    notice_until_ns: i128 = 0,
    /// Fullscreen: the tool calls whose call row is in the transcript while
    /// they run (`repl_agent.replBeginToolCall`), oldest first. A call's
    /// block takes its row's place when it finishes. Guarded by
    /// `write_mutex`.
    running_calls: [MAX_RUNNING_CALLS]RunningCall = undefined,
    running_call_count: usize = 0,

    pub const MAX_RUNNING_CALLS: usize = 16;

    /// One running call's row in the transcript.
    pub const RunningCall = struct {
        /// Lifetime position (`UiTranscript.end()` terms) of the call row.
        pos: usize,
        /// Which call this is: the name and detail its begin was given
        /// (`repl_agent.runningCallKey`). Its end is matched by this, not by
        /// the row, which is laid out for the terminal's width at the time
        /// and comes out different after a resize.
        key: u64 = 0,
        /// A blank row was added above the call row for it, and goes with it.
        separated: bool,
        /// The call's block has taken the row's place (or the row is gone).
        done: bool = false,
        row_buf: [512]u8 = undefined,
        row_len: usize = 0,

        pub fn row(self: *const RunningCall) []const u8 {
            return self.row_buf[0..self.row_len];
        }
    };

    pub const StreamFilterState = struct {
        mode: enum { unknown, json, passthrough, skip_json_block } = .unknown,
        phase: enum { scanning, in_value, done } = .scanning,
        // Small lookahead buffer to detect JSON start and find "assistant" key
        peek_buf: [512]u8 = undefined,
        peek_len: usize = 0,
        in_escape: bool = false,
        // For skip_json_block mode: track brace depth and string state
        skip_depth: u8 = 0,
        skip_in_string: bool = false,
        skip_esc: bool = false,
        // Mid-stream re-entry: lets us climb back OUT of passthrough mode
        // when a local model emits prose, then drops a raw tool-call JSON
        // or fenced code block mid-turn. The earlier filter design assumed
        // a turn was either all-prose or all-JSON, which let envelopes
        // like `{"tool_calls":[...]}` leak into the user-visible transcript
        // after an initial non-JSON token (see passcase screenshot 2026-04).
        reentry_active: bool = false,
        reentry_buf: [256]u8 = undefined,
        reentry_len: usize = 0,
        // Last byte we actually emitted in passthrough mode. Tracked so
        // the re-entry heuristic only fires at the start of a fresh line
        // ("\n{" / "\n`"), not on every stray `{` that happens to appear
        // inside prose.
        last_passthrough_byte: u8 = '\n',
    };

    /// Max concurrently-queued prompts in the multi-slot queue.
    /// See prompt_queue above for the storage layout.
    pub const MAX_QUEUED_PROMPTS: usize = 8;
    pub const QUEUED_PROMPT_CAP: usize = 4096;

    /// Push the current queued_input buffer onto the prompt_queue as
    /// a new slot and clear the buffer. Caller MUST hold self.mutex.
    /// Returns true when a slot was claimed, false when the queue is
    /// full or the buffer is empty (in which case the caller should
    /// surface a "queue full" hint to the user).
    pub fn enqueuePromptFromBufferLocked(self: *SpinnerState) bool {
        if (self.queued_input_len == 0) return false;
        if (self.prompt_queue_count >= MAX_QUEUED_PROMPTS) return false;
        const idx = self.prompt_queue_count;
        const take = @min(self.queued_input_len, QUEUED_PROMPT_CAP);
        @memcpy(self.prompt_queue[idx][0..take], self.queued_input[0..take]);
        self.prompt_queue_lens[idx] = take;
        self.prompt_queue_count += 1;
        // Clear the buffer so the user can start typing another prompt
        // on top of the one we just queued.
        self.queued_input_len = 0;
        return true;
    }

    /// Take every pending prompt back OUT of the queue and into the input
    /// buffer. Caller MUST hold self.mutex. Returns false when nothing was
    /// queued, in which case the caller should let the key keep its other
    /// meaning.
    ///
    /// Documented under "Take back what you queued": "Press `Up` from the
    /// first line of the input box to take back the queued messages and
    /// commands. Claude Code removes them from the queue and puts them in the
    /// input box ... Edit the text and press `Enter` to queue it again as one
    /// entry, or clear the input box to drop it."
    /// (code.claude.com/docs/en/interactive-mode)
    ///
    /// This lives on the spinner rather than in the composer's key loop
    /// because a message queued MID-TURN never reaches that loop: the
    /// composer is blocked inside `handler.call` for the whole turn and
    /// `pollInputDuringThinking` is then the only keyboard reader, so both
    /// the entries to take back and the Up that asks for it arrive here.
    /// `src/cli/repl.zig`'s `.history_prev` arm records the same thing from
    /// the other side.
    ///
    /// Everything pending comes back as ONE input-box text, newline
    /// separated, which is what "press Enter to queue it again as one entry"
    /// describes. A draft already half-typed in the box is kept after the
    /// taken-back text instead of being overwritten, so a take-back can
    /// never destroy work. "From the first line" needs no test here: Enter
    /// in this buffer enqueues rather than inserting a newline, so a draft
    /// typed during a turn can only ever be one line.
    ///
    /// This is the one thing that puts a newline in `queued_input`, and it
    /// retires the "no newline in there" assumption everything reading that
    /// buffer used to be able to make. The two that cared: the in-turn
    /// preview on the composer row goes through `buildOneRowPreview`, and
    /// Ctrl+U through `deleteToLineStartLocked`.
    pub fn takeBackQueuedPromptsLocked(self: *SpinnerState) bool {
        if (self.prompt_queue_count == 0) return false;

        // Copied out first: the rebuild below writes over queued_input.
        var draft: [QUEUED_PROMPT_CAP]u8 = undefined;
        const draft_len = @min(self.queued_input_len, draft.len);
        @memcpy(draft[0..draft_len], self.queued_input[0..draft_len]);

        var out_len: usize = 0;
        var i: usize = 0;
        while (i < self.prompt_queue_count) : (i += 1) {
            if (out_len > 0 and out_len < self.queued_input.len) {
                self.queued_input[out_len] = '\n';
                out_len += 1;
            }
            const entry = self.prompt_queue[i][0..self.prompt_queue_lens[i]];
            const take = @min(self.queued_input.len - out_len, entry.len);
            @memcpy(self.queued_input[out_len..][0..take], entry[0..take]);
            out_len += take;
        }
        if (draft_len > 0) {
            if (out_len > 0 and out_len < self.queued_input.len) {
                self.queued_input[out_len] = '\n';
                out_len += 1;
            }
            const take = @min(self.queued_input.len - out_len, draft_len);
            @memcpy(self.queued_input[out_len..][0..take], draft[0..take]);
            out_len += take;
        }
        self.queued_input_len = out_len;

        i = 0;
        while (i < self.prompt_queue_count) : (i += 1) self.prompt_queue_lens[i] = 0;
        self.prompt_queue_count = 0;
        return true;
    }

    /// "`Ctrl+U` | Delete from cursor to line start"
    /// (code.claude.com/docs/en/interactive-mode), applied to the buffer the
    /// spinner keeps while a turn is running. Caller MUST hold self.mutex.
    ///
    /// That buffer is append-only -- it has no cursor -- so the cursor is its
    /// end and "to line start" is everything after the last newline. Until
    /// `takeBackQueuedPromptsLocked` existed it could not contain one (Enter
    /// enqueues instead of inserting a newline, and only bytes >= 0x20 are
    /// appended), and for a single-line draft this still clears the whole
    /// box, which is what "clear the input box to drop it" asks for. When the
    /// box already ends on a line start, the newline before it goes too, so
    /// repeated presses always reach an empty box instead of stalling on a
    /// bare separator and leaving a taken-back message impossible to drop.
    pub fn deleteToLineStartLocked(self: *SpinnerState) void {
        const buf = self.queued_input[0..self.queued_input_len];
        if (buf.len == 0) return;
        if (std.mem.findScalarLast(u8, buf, '\n')) |nl| {
            self.queued_input_len = if (nl + 1 == buf.len) nl else nl + 1;
        } else {
            self.queued_input_len = 0;
        }
    }

    /// Pop the front-of-queue prompt, shift the rest forward, and
    /// return an owned copy of the popped bytes. Returns null when
    /// the queue is empty. Caller owns the returned slice.
    pub fn dequeuePromptOwned(self: *SpinnerState, allocator: std.mem.Allocator) !?[]u8 {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        if (self.prompt_queue_count == 0) return null;
        const first_len = self.prompt_queue_lens[0];
        const out = try allocator.dupe(u8, self.prompt_queue[0][0..first_len]);

        // Shift remaining slots forward by one. Simple memcpy of the
        // active bytes; unused trailing space is left as-is.
        var i: usize = 1;
        while (i < self.prompt_queue_count) : (i += 1) {
            const len = self.prompt_queue_lens[i];
            if (len > 0) {
                @memcpy(self.prompt_queue[i - 1][0..len], self.prompt_queue[i][0..len]);
            }
            self.prompt_queue_lens[i - 1] = len;
        }
        self.prompt_queue_count -= 1;
        self.prompt_queue_lens[self.prompt_queue_count] = 0;
        return out;
    }

    /// Snapshot the current queue depth. Used by the status line
    /// builder to show a "| N queued" indicator.
    pub fn queuedPromptCount(self: *SpinnerState) usize {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        return self.prompt_queue_count;
    }

    /// Clear every queued prompt and the in-flight buffer. Called on
    /// ESC so a cancel drops all pending work, matching the reference
    /// behaviour where cancelling the current turn discards queued
    /// notifications (see clearCommandQueue in messageQueueManager.ts).
    pub fn clearPromptQueueLocked(self: *SpinnerState) void {
        var i: usize = 0;
        while (i < self.prompt_queue_count) : (i += 1) {
            self.prompt_queue_lens[i] = 0;
        }
        self.prompt_queue_count = 0;
        self.queued_input_len = 0;
    }

    pub fn resetStreamFilter(self: *SpinnerState) void {
        self.stream_filter = .{};
    }

    pub fn reset(self: *SpinnerState) void {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        self.latest_len = 0;
        self.summary_count = 0;
        self.tool_use_count = 0;
        self.stream_transcript_len = 0;
        self.stream_token_count = 0;
        self.inline_streamed_text = false;
        self.inline_reply_line_start = true;
        self.live_scroll_offset = 0;
        self.queued_input_len = 0;
        // NOTE: prompt_queue is INTENTIONALLY not cleared here.
        // reset() runs at the start of every new turn but the main
        // loop only dequeues ONE prompt per turn -- any remaining
        // slots still belong to the user and must survive across
        // turn boundaries. clearPromptQueueLocked is only called
        // on explicit cancel (ESC) below.
        self.started_ns = clock.nowNanos();
        self.cancel_requested.store(false, .release);
        self.escape_press_count.store(0, .release);
        self.scroll_offset_delta.store(0, .release);
        self.scroll_render_needed.store(false, .release);
        self.last_live_redraw_ns = 0;
        self.queued_input_submitted.store(false, .release);
        self.stream_md_state = repl_markdown.MarkdownRenderState{};
        self.stream_reply_state = .{};
        self.stream_filter = .{};
        self.stream_last_chunk_ns = 0;
        // No preview of the previous turn's line can be outstanding once this
        // turn starts, so the next real flush must not try to erase one.
        self.stream_partial_painted_len = 0;
        self.last_tool_block_hash = 0;
        self.last_tool_block_repeats = 0;
        // Clear the previous turn's spinner tip; the main thread sets a fresh
        // one (if any) right after reset() via setTip.
        self.tip_len = 0;
        self.live_block_start = null;
        self.stream_dirty = false;
        self.input_row_painted = false;
        self.inline_stream_open = false;
        self.notice_len = 0;
        self.running_call_count = 0;
    }

    /// Copy what the indicator needs from the REPL's options: the theme, the
    /// colour switch and which composer layout the renderer draws.
    pub fn applyUiOptions(self: *SpinnerState, options: anytype) void {
        self.theme = ui_theme.themeFromOptions(options);
        self.styled = repl_markdown.shouldStyle(options);
        // Mirrors repl_render's `compact_chrome` test.
        const compact = @hasField(@TypeOf(options), "legacy_footer") and !options.legacy_footer;
        self.legacy_chrome = !compact;
    }

    /// Show `text` in place of the indicator's verb phrase for `duration_ms`.
    pub fn setNotice(self: *SpinnerState, text: []const u8, duration_ms: u64) void {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        const take = @min(text.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..take], text[0..take]);
        self.notice_len = take;
        self.notice_until_ns = clock.nowNanos() + @as(i128, duration_ms) * std.time.ns_per_ms;
    }

    pub fn incrementToolCount(self: *SpinnerState) void {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        self.tool_use_count += 1;
    }

    /// repl-ux-04: sink for `http_common.RetryStatusCallback`. Routes the
    /// formatted "Waiting for API response \xc2\xb7 next try in {d}s \xc2\xb7
    /// attempt {d} \xc2\xb7 esc to interrupt" line through the same `update`
    /// path a normal progress verb uses, so it replaces the spinner's usual
    /// thinking verb for the duration of a retry backoff instead of a
    /// separate rendering path.
    fn retryStatusSink(ctx: ?*anyopaque, status: []const u8) void {
        const self: *SpinnerState = @ptrCast(@alignCast(ctx orelse return));
        self.update(status);
    }

    /// Build a retry-status callback bound to this spinner state, ready to
    /// pass as `callHttpWithResilienceAndRetryStatus`'s `retry_status`
    /// argument so a provider's retry loop can drive the spinner line.
    pub fn retryStatusCallback(self: *SpinnerState) http_common.RetryStatusCallback {
        return .{ .ctx = self, .on_retry = retryStatusSink };
    }

    pub fn update(self: *SpinnerState, message: []const u8) void {
        var latest_buf: [192]u8 = undefined;
        const latest = normalizeSummaryInto(message, &latest_buf);
        var normalized_buf: [80]u8 = undefined;
        const normalized = normalizeSummary(message, &normalized_buf);
        if (normalized.len == 0) return;

        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);

        self.latest_len = latest.len;
        @memcpy(self.latest[0..latest.len], latest);

        // Dedupe by ACTION PREFIX across all current slots. The action
        // prefix is the text up to the first '|' (or the whole string
        // when there is no pipe). This lets ticks like "calling model X
        // | 9 tools | 47.5s" and "calling model X | 9 tools | 65.2s"
        // overwrite the SAME slot instead of appending a new one each
        // time the timing number changes. Without this, a long turn
        // with many model calls fills the activity timeline with N
        // copies of the same "calling model" line that only differ in
        // the seconds counter, drowning out genuinely new activity.
        const new_prefix = actionPrefix(normalized);
        var found: ?usize = null;
        var scan: usize = 0;
        while (scan < self.summary_count) : (scan += 1) {
            const slot_len: usize = self.summary_lens[scan];
            const slot = self.summary_items[scan][0..slot_len];
            if (std.mem.eql(u8, actionPrefix(slot), new_prefix)) {
                found = scan;
                break;
            }
        }
        if (found) |idx| {
            self.summary_lens[idx] = @intCast(normalized.len);
            @memcpy(self.summary_items[idx][0..normalized.len], normalized);
            return;
        }

        const idx: usize = if (self.summary_count < self.summary_items.len) blk: {
            const slot = self.summary_count;
            self.summary_count += 1;
            break :blk slot;
        } else blk: {
            var i: usize = 1;
            while (i < self.summary_items.len) : (i += 1) {
                const src_len: usize = self.summary_lens[i];
                self.summary_lens[i - 1] = self.summary_lens[i];
                if (src_len > 0) {
                    @memcpy(self.summary_items[i - 1][0..src_len], self.summary_items[i][0..src_len]);
                }
            }
            break :blk self.summary_items.len - 1;
        };

        self.summary_lens[idx] = @intCast(normalized.len);
        @memcpy(self.summary_items[idx][0..normalized.len], normalized);
    }

    pub fn latestText(self: *SpinnerState, out: *[192]u8) []const u8 {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);

        if (self.latest_len == 0) return "working";
        @memcpy(out[0..self.latest_len], self.latest[0..self.latest_len]);
        return out[0..self.latest_len];
    }

    /// Set the passive spinner tip for the current turn (Phase 14.13). Called
    /// once at turn start by the main thread; empty `text` clears the tip.
    /// Sanitized via normalizeSummary's escape-stripping so an LLM-derived
    /// custom tip cannot smuggle control sequences onto the spinner row.
    pub fn setTip(self: *SpinnerState, text: []const u8) void {
        var clean_buf: [80]u8 = undefined;
        const clean = normalizeSummary(text, &clean_buf);
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        const take = @min(clean.len, self.tip_buf.len);
        if (take > 0) @memcpy(self.tip_buf[0..take], clean[0..take]);
        self.tip_len = take;
    }

    /// Copy the current spinner tip into `out`, returning the slice (empty when
    /// no tip is set). Used by the spinner thread to render the tip row.
    pub fn tipText(self: *SpinnerState, out: *[200]u8) []const u8 {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        if (self.tip_len == 0) return "";
        @memcpy(out[0..self.tip_len], self.tip_buf[0..self.tip_len]);
        return out[0..self.tip_len];
    }

    pub fn startedTimestampNs(self: *SpinnerState) i128 {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        return self.started_ns;
    }

    pub fn topicTitle(self: *SpinnerState, out: *[96]u8) []const u8 {
        var latest_buf: [192]u8 = undefined;
        const latest = self.latestText(&latest_buf);
        // Seed the spinner-verb picker with started_ns so the colourful
        // fallback verb stays stable for the whole turn but rotates on
        // the next turn. When there's a structured progress phase
        // ("Running Tools", "Calling Model", etc) the seed is unused.
        return deriveThinkingTopicTitleWithSeed(latest, self.startedTimestampNs(), out);
    }

    pub fn summaryText(self: *SpinnerState, out: *[640]u8) []const u8 {
        var local_items: [6][80]u8 = undefined;
        var local_lens: [6]u8 = @splat(0);
        var count: usize = 0;

        self.mutex.lock(rt.io) catch {};
        count = self.summary_count;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            local_lens[i] = self.summary_lens[i];
            const len: usize = local_lens[i];
            if (len > 0) {
                @memcpy(local_items[i][0..len], self.summary_items[i][0..len]);
            }
        }
        self.mutex.unlock(rt.io);

        if (count == 0) return "";

        var out_len: usize = 0;
        var idx: usize = 0;
        while (idx < count) : (idx += 1) {
            const len: usize = local_lens[idx];
            if (len > 0 and out_len < out.len) {
                const take = @min(len, out.len - out_len);
                @memcpy(out[out_len .. out_len + take], local_items[idx][0..take]);
                out_len += take;
            }

            if (idx + 1 < count and out_len < out.len) {
                const sep = " -> ";
                const take_sep = @min(sep.len, out.len - out_len);
                @memcpy(out[out_len .. out_len + take_sep], sep[0..take_sep]);
                out_len += take_sep;
            }
        }

        return out[0..out_len];
    }

    pub fn isStreaming(self: *SpinnerState) bool {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        return self.streaming_active;
    }

    pub fn flushStreamBuf(self: *SpinnerState) void {
        const repl_agent = @import("repl_agent.zig");
        repl_agent.flushStreamToScreen(self);
    }

    pub fn repaintStalledStreamLine(self: *SpinnerState) void {
        const repl_agent = @import("repl_agent.zig");
        repl_agent.repaintStalledStreamLine(self);
    }
};

pub const ThinkingSpinner = struct {
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    active: bool = false,
    fixed_input_border: bool = false,
    bottom_margin_rows: usize = 0,
    state: ?*SpinnerState = null,

    pub fn start(self: *ThinkingSpinner, state: *SpinnerState, fixed_input_border: bool, bottom_margin_rows: usize, enabled: bool) void {
        self.state = state;
        self.fixed_input_border = fixed_input_border;
        self.bottom_margin_rows = bottom_margin_rows;
        if (!enabled or !canAnimateThinking()) return;
        self.done.store(false, .release);
        state.indicator_active.store(true, .release);
        self.thread = std.Thread.spawn(.{}, spinnerMain, .{ &self.done, state, fixed_input_border, bottom_margin_rows }) catch {
            state.indicator_active.store(false, .release);
            return;
        };
        self.active = true;
    }

    pub fn stop(self: *ThinkingSpinner) void {
        if (!self.active) return;
        self.done.store(true, .release);
        if (self.thread) |thread| {
            thread.join();
        }
        self.thread = null;
        self.active = false;
        const legacy = if (self.state) |s| blk: {
            s.indicator_active.store(false, .release);
            s.input_row_painted = false;
            break :blk s.legacy_chrome;
        } else false;
        clearSpinnerLine(self.fixed_input_border, self.bottom_margin_rows, legacy);
    }
};

pub fn canAnimateThinking() bool {
    if (std.c.isatty(std.Io.File.stdout().handle) == 0) return false;
    // Reduced-motion preference: terminal-analog of the web
    // `prefers-reduced-motion` query. The reference does NOT suppress the
    // spinner under reduced motion -- it shows a calm 2s-cycle flashing
    // dot. So the thread still runs; the loop renders that flashing dot
    // (see reducedMotionRequested + reducedMotionDim) instead of the morph
    // cycle. A stricter `ZCODE_REDUCE_MOTION=hard` fully suppresses the
    // thread for users who want zero animation, without also disabling
    // token accounting + spinner-gated cancel hints.
    if (@import("../core/env.zig").getenv("ZCODE_REDUCE_MOTION")) |v| {
        if (std.mem.eql(u8, v, "hard")) return false;
    }
    return true;
}

/// True when the user has requested reduced motion via ZCODE_REDUCE_MOTION
/// or the community-standard REDUCE_MOTION env var (any non-empty value).
/// In this state the spinner renders a calm flashing dot rather than the
/// animated morph-glyph cycle, matching the reference's SpinnerGlyph.
pub fn reducedMotionRequested() bool {
    if (@import("../core/env.zig").getenv("ZCODE_REDUCE_MOTION")) |v| {
        if (v.len > 0) return true;
    }
    if (@import("../core/env.zig").getenv("REDUCE_MOTION")) |v| {
        if (v.len > 0) return true;
    }
    return false;
}

pub fn canUseFullScreenUi() bool {
    return std.c.isatty(std.Io.File.stdin().handle) != 0 and std.c.isatty(std.Io.File.stdout().handle) != 0;
}

pub fn boundedBottomMarginRows(total_rows: usize, requested: usize) usize {
    const hard_limit = if (total_rows > 5) total_rows - 5 else 0;
    return @min(requested, hard_limit);
}

pub fn boundedLineSpacingRows(requested: usize) usize {
    return @min(requested, 2);
}

fn spinnerMain(done: *std.atomic.Value(bool), state: *SpinnerState, fixed_input_border: bool, bottom_margin_rows: usize) void {
    // The state carries the same margin (`SpinnerState.bottom_margin`), and
    // the indicator reads it from there so every painter agrees.
    _ = bottom_margin_rows;
    const repl_agent = @import("repl_agent.zig");

    // A whole frame first. The spinner also restarts when an approval or a
    // question dialog closes, and whatever the dialog drew over the composer
    // has to go before the indicator comes back.
    if (fixed_input_border) repl_agent.repaintTurnFrame(state);
    var resize_generation = @import("repl_input.zig").resizeGeneration();

    while (!done.load(.acquire)) {
        // Keys first: Esc and Ctrl+C must work in every state of the turn.
        _ = drainInputDuringThinking(state);
        // A scroll is applied by the live redraw callback itself.
        _ = state.scroll_render_needed.swap(false, .acquire);

        if (fixed_input_border) {
            // Fullscreen: the streamed reply is part of the transcript, so
            // new text means a repaint of the frame through the renderer,
            // and the indicator keeps its own row above the composer. A
            // resize does too: the frame was laid out for the old size.
            const now_generation = @import("repl_input.zig").resizeGeneration();
            if (now_generation != resize_generation) {
                resize_generation = now_generation;
                repl_agent.repaintTurnFrame(state);
            } else if (repl_agent.streamRepaintDue(state, clock.nowNanos())) repl_agent.repaintTurnFrame(state);
            state.write_mutex.lock(rt.io) catch {};
            paintIndicatorLocked(state);
            state.write_mutex.unlock(rt.io);
        } else if (state.isStreaming()) {
            // Inline: the reply is written at the cursor, on the line the
            // indicator would use. Flush it in readable batches and leave
            // the line to the text until the stream ends.
            if (state.indicator_frame.load(.monotonic) % 4 == 0) {
                state.write_mutex.lock(rt.io) catch {};
                if (state.stream_buf_len > 0) {
                    state.flushStreamBuf();
                    // flushStreamBuf stops at the last newline, so a reply
                    // that has not produced one yet would leave the screen
                    // empty. Show it anyway once the stream goes quiet.
                    state.repaintStalledStreamLine();
                }
                state.write_mutex.unlock(rt.io);
            }
        } else {
            state.write_mutex.lock(rt.io) catch {};
            paintIndicatorLocked(state);
            state.write_mutex.unlock(rt.io);
        }

        _ = state.indicator_frame.fetchAdd(1, .monotonic);
        sleepWithInputPolling(done, state, SPINNER_FRAME_INTERVAL_NS);
    }
}

/// The working indicator's glyph for this frame: the platform's morph set
/// cycling forward and back, a single dot when the cycle is switched off
/// (`ZCODE_STATIC_SPINNER_GLYPH`), and a dot that dims every other second
/// under reduced motion.
const IndicatorGlyph = struct { text: []const u8, dim: bool = false };

fn indicatorGlyph(frame_idx: usize, elapsed_ms: u64) IndicatorGlyph {
    if (reducedMotionRequested()) {
        return .{
            .text = spinner_glyph.REDUCED_MOTION_DOT,
            .dim = spinner_glyph.reducedMotionDim(@intCast(@min(elapsed_ms, std.math.maxInt(u32)))),
        };
    }
    if (!animatedGlyphEnabled()) return .{ .text = spinner_glyph.REDUCED_MOTION_DOT };
    return .{ .text = spinner_glyph.frameGlyph(frame_idx, currentGlyphSet()) };
}

/// Paint the working indicator: one row directly above the composer in
/// fullscreen, the current line inline. In fullscreen the composer's input
/// row also shows what the user is typing ahead, or that messages are
/// queued, because the composer itself is not reading keys while a turn
/// runs, and the cursor is left after that text. Caller holds `write_mutex`.
pub fn paintIndicatorLocked(state: *SpinnerState) void {
    var seq_buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&seq_buf);
    writeIndicatorLocked(state, &w) catch return;
    const seq = w.buffered();
    _ = std.c.write(std.Io.File.stdout().handle, seq.ptr, seq.len);
}

/// Hide and show the terminal cursor around a paint, so it never shows on a
/// row the paint passes through on its way to the composer.
pub const CURSOR_HIDE = "\x1b[?25l";
pub const CURSOR_SHOW = "\x1b[?25h";

/// The column (1-based) the terminal cursor takes on the composer's input
/// row while a turn runs: after the typed-ahead text, which starts in
/// column 3, right of the prompt glyph and its space.
pub fn composerCursorCol(draft_preview: []const u8) usize {
    return 3 + wcwidth.displayWidth(draft_preview);
}

/// `paintIndicatorLocked`'s bytes, written to `w` rather than the terminal:
/// the live redraw puts them inside the frame it has just rendered, so the
/// frame lands with the indicator, the typed-ahead text and the cursor in
/// place instead of an empty composer for a moment. Caller holds
/// `write_mutex`.
pub fn writeIndicatorLocked(state: *SpinnerState, w: *std.Io.Writer) !void {
    const now_ns = clock.nowNanos();
    const started_ns = state.startedTimestampNs();
    const elapsed_ms: u64 = if (now_ns > started_ns)
        @intCast(@divTrunc(now_ns - started_ns, std.time.ns_per_ms))
    else
        0;

    var latest_buf: [192]u8 = undefined;
    const latest = state.latestText(&latest_buf);

    // Snapshot what the user typed and queued under the lock; everything
    // after this is pure.
    var draft_buf: [512]u8 = undefined;
    var notice_buf: [96]u8 = undefined;
    state.mutex.lock(rt.io) catch {};
    const queued_count = state.prompt_queue_count;
    // The end of what was typed, when there is more than the copy holds:
    // the composer row shows the end, where the newest key landed.
    var draft_from = state.queued_input_len -| draft_buf.len;
    while (draft_from < state.queued_input_len and (state.queued_input[draft_from] & 0xC0) == 0x80) draft_from += 1;
    const draft_len = state.queued_input_len - draft_from;
    @memcpy(draft_buf[0..draft_len], state.queued_input[draft_from..state.queued_input_len]);
    const notice_len: usize = if (state.notice_len > 0 and now_ns < state.notice_until_ns) state.notice_len else 0;
    @memcpy(notice_buf[0..notice_len], state.notice_buf[0..notice_len]);
    state.mutex.unlock(rt.io);

    const cancelling = state.cancel_requested.load(.acquire);
    var phrase_buf: [128]u8 = undefined;
    var phrase = indicatorPhrase(latest, &phrase_buf);
    if (notice_len > 0) phrase = .{ .text = notice_buf[0..notice_len] };
    if (cancelling) phrase = .{ .text = "Interrupting" ++ PREVIEW_ELLIPSIS };

    const glyph = indicatorGlyph(state.indicator_frame.load(.monotonic), elapsed_ms);
    const cols = terminalCols();
    var row_buf: [768]u8 = undefined;
    const row = buildIndicatorRow(&row_buf, cols, .{
        .glyph = glyph.text,
        .glyph_dim = glyph.dim,
        .phrase = phrase.text,
        .detail = phrase.detail,
        .elapsed_ms = elapsed_ms,
        .queued = queued_count,
        .queue_full = queued_count >= SpinnerState.MAX_QUEUED_PROMPTS and draft_len > 0,
        .hint = if (cancelling) "ctrl+c to force quit" else "esc to interrupt",
    }, state.theme, state.styled);

    if (!state.use_fullscreen) {
        // One blank row under the block above, as a block would have.
        @import("repl_inline.zig").beginTransient();
        // `\x1b[J`, not `\x1b[K`: the row under the indicator may still hold
        // the draft painted by the last frame.
        try w.print("\r{s}\x1b[J", .{row});
        if (draft_len > 0) {
            // What is typed while zcode works: the terminal does not echo
            // it (`repl_inline.beginTurn`) and there is no composer, so it
            // goes on the row under the indicator, after the prompt glyph,
            // where the next prompt will show it. The end of the text when
            // it is wider than the row, so the key just typed shows. The
            // cursor goes back up to the indicator's row, where whatever
            // replaces the indicator starts by clearing to the end of the
            // screen.
            var preview_buf: [384]u8 = undefined;
            const preview = buildOneRowTailPreview(&preview_buf, draft_buf[0..draft_len], queuedPreviewCols(cols));
            const accent = if (state.styled) ui_theme.ansi(state.theme, .brand_accent_bold) else "";
            const reset = if (state.styled) ui_theme.ansi(state.theme, .reset) else "";
            try w.print("\n\r{s}{s}{s} {s}\x1b[K\x1b[A", .{ accent, INLINE_DRAFT_POINTER, reset, preview });
        }
        return;
    }

    const top = composerTopRowFor(terminalRows(), state.bottom_margin, state.legacy_chrome);
    try w.writeAll(CURSOR_HIDE);
    try w.print("\x1b[{d};1H\x1b[2K{s}", .{ indicatorRowFor(top), row });

    // The input row: typed-ahead text first (a take-back puts several
    // newline-joined messages there, so it is flattened to one row), then
    // the queued hint, else take back whatever was painted there before.
    const input_row = top + 1;
    var cursor_col: usize = composerCursorCol("");
    if (draft_len > 0) {
        // The end of the text when it is wider than the row: every key typed
        // shows up, and the cursor after it is where the next one goes.
        var preview_buf: [384]u8 = undefined;
        const preview = buildOneRowTailPreview(&preview_buf, draft_buf[0..draft_len], queuedPreviewCols(cols));
        try w.print("\x1b[{d};3H\x1b[K{s}", .{ input_row, preview });
        cursor_col = composerCursorCol(preview);
        state.input_row_painted = true;
    } else if (queued_count > 0) {
        var hint_buf: [96]u8 = undefined;
        const hint = queuedMessagesHint(&hint_buf, queued_count);
        const dim = if (state.styled) ui_theme.ansi(state.theme, .dim) else "";
        const reset = if (state.styled) ui_theme.ansi(state.theme, .reset) else "";
        try w.print("\x1b[{d};3H\x1b[K{s}{s}{s}", .{ input_row, dim, hint, reset });
        state.input_row_painted = true;
    } else if (state.input_row_painted) {
        try w.print("\x1b[{d};3H\x1b[K", .{input_row});
        state.input_row_painted = false;
    }
    // The cursor belongs in the composer, after what has been typed: never
    // on the indicator row or at the end of the status line, where the
    // frame's last write leaves it.
    try w.print("\x1b[{d};{d}H", .{ input_row, cursor_col });
    try w.writeAll(CURSOR_SHOW);
}

/// Wait out one indicator frame, answering keys the moment they arrive.
///
/// The wait is on stdin itself (`poll(2)` with the step as its timeout), not
/// a sleep followed by a look: a key wakes the thread at once, and its echo
/// is painted before the frame is over (`drainInputDuringThinking`). It used
/// to sleep first and then echo only with the next indicator frame, so a key
/// typed during a turn reached the composer up to 155 ms late, by a delay
/// that changed from key to key. The step bounds how long `done` can go
/// unnoticed.
fn sleepWithInputPolling(done: *std.atomic.Value(bool), state: *SpinnerState, duration_ns: u64) void {
    const started = clock.nowNanos();
    while (!done.load(.acquire)) {
        const elapsed: u64 = @intCast(@max(0, clock.nowNanos() - started));
        if (elapsed >= duration_ns) break;
        const step = @min(THINKING_INPUT_POLL_INTERVAL_NS, duration_ns - elapsed);
        if (!stdinReadableWithin(step)) continue;
        // Readable but nothing to read: end of input, or a hangup. Sleep the
        // step instead of spinning on a descriptor that stays readable.
        if (drainInputDuringThinking(state) == 0) clock.sleepNanos(step);
    }
}

/// Whether stdin has something to read (or has hung up) within `timeout_ns`.
fn stdinReadableWithin(timeout_ns: u64) bool {
    var fds = [1]std.posix.pollfd{.{
        .fd = std.Io.File.stdin().handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const timeout_ms: i32 = @intCast(@max(1, @min(timeout_ns / std.time.ns_per_ms, 1000)));
    const ready = std.posix.poll(&fds, timeout_ms) catch {
        clock.sleepNanos(timeout_ns);
        return false;
    };
    return ready != 0;
}

/// The most keys one drain handles before the indicator gets its turn: a
/// paste is a few kilobytes, and Esc must not wait behind all of it.
const MAX_KEYS_PER_DRAIN: usize = 512;

/// Handle every key already waiting, then paint the composer row once if any
/// of them changed what it shows. Returns how many keys were handled.
///
/// Echo is painted here, as soon as the keys are read, and not left to the
/// next indicator frame: what the user types reaches the screen in the time
/// it takes to read it, whatever the turn is doing.
fn drainInputDuringThinking(state: *SpinnerState) usize {
    var handled: usize = 0;
    var repaint = false;
    while (handled < MAX_KEYS_PER_DRAIN) {
        switch (pollInputDuringThinking(state)) {
            .idle, .eof => break,
            .handled => handled += 1,
            .repaint => {
                handled += 1;
                repaint = true;
            },
        }
    }
    if (repaint and state.use_fullscreen and state.indicator_active.load(.acquire)) {
        state.write_mutex.lock(rt.io) catch {};
        paintIndicatorLocked(state);
        state.write_mutex.unlock(rt.io);
    }
    return handled;
}

/// What one look at stdin found.
const InputPoll = enum {
    /// Nothing to read.
    idle,
    /// End of input: stdin is readable and gives nothing.
    eof,
    /// A key was read and dealt with.
    handled,
    /// A key changed what the composer row or the indicator shows.
    repaint,
};

/// Does this key, pressed while the agent is working, abort the in-flight
/// turn?
///
/// Documented, and both halves are single-press:
///   * "`Esc` | Interrupt Claude, or close a dialog | Stop the current
///     response or tool call mid-turn so you can redirect."
///   * "`Ctrl+C` | Interrupt, or clear input | Interrupts a running
///     operation."
/// (code.claude.com/docs/en/interactive-mode, General controls.)
///
/// The press count is deliberately not an input. A bare Esc used to need
/// `count >= 2`, so the first press only printed "press Esc or Ctrl+C again to
/// cancel" and the turn ran to completion -- the reply it was told to abandon
/// still arrived, was still billed and still landed in the transcript. The
/// second Esc has its own documented job ("`Esc` + `Esc` | Clear input draft,
/// or rewind"), so it was never a confirmation of the first.
///
/// Pure: the caller owns the counter, the write and the cancel.
fn thinkingKeyInterruptsTurn(is_cancel_key: bool, is_bare_escape: bool) bool {
    return is_cancel_key or is_bare_escape;
}

/// How long `pollInputDuringThinking` waits for the rest of an escape
/// sequence before concluding the Escape byte was BARE, split into rounds.
///
/// A single 30 ms window was good enough while a bare Esc merely printed
/// "[press Esc or Ctrl+C again to cancel]" and the cancel needed a second
/// press: a false positive cost one stray hint line. One Esc now cancels the
/// turn outright -- `cancel_requested` plus `http_common.requestCancel(.hard)`,
/// which kills the provider's curl child -- so the same false positive
/// silently destroys a reply nobody asked to abandon. Any CSI sequence whose
/// bytes straggle across the window reads as a bare Escape: an arrow key, a
/// mouse-wheel event or a Kitty-encoded key over ssh, tmux or a loaded pty.
///
/// So the predicate is made as strong as the action it feeds: the wait is
/// re-polled until the whole budget is spent, and only an entirely empty
/// budget counts as bare. A sequence that arrives on time still costs just
/// the first round, and a genuinely bare Esc costs the full budget once --
/// imperceptible next to the turn it is cancelling. The single-press
/// semantics are unchanged (`thinkingKeyInterruptsTurn`); this tightens only
/// what gets to call itself a press.
const ESC_FOLLOWUP_ROUND_MS: i32 = 30;
const ESC_FOLLOWUP_ROUNDS: usize = 5;

/// Is stdin still silent after the whole follow-up budget, i.e. was the
/// Escape really bare?
///
/// `poll_once` answers "did a byte become ready within `timeout_ms`?" and is
/// a parameter so the budget logic is testable without a pty. It is polled at
/// most `ESC_FOLLOWUP_ROUNDS` times and stops at the first ready round, so an
/// ordinary escape sequence pays nothing for the longer budget.
fn bareEscapeConfirmed(
    ctx: *anyopaque,
    poll_once: *const fn (ctx: *anyopaque, timeout_ms: i32) bool,
) bool {
    var round: usize = 0;
    while (round < ESC_FOLLOWUP_ROUNDS) : (round += 1) {
        if (poll_once(ctx, ESC_FOLLOWUP_ROUND_MS)) return false;
    }
    return true;
}

/// `bareEscapeConfirmed`'s real poll: one `poll(2)` on stdin for `timeout_ms`.
/// `ctx` is unused (the fd is process-global); it exists so the fake in the
/// test can carry state through the same signature.
fn pollStdinReadable(ctx: *anyopaque, timeout_ms: i32) bool {
    _ = ctx;
    var fds = [1]std.posix.pollfd{.{
        .fd = std.Io.File.stdin().handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    return (std.posix.poll(&fds, timeout_ms) catch 0) != 0;
}

/// Non-blocking poll of stdin for ESC, Ctrl+C, arrow keys, and typed text
/// while the agent is working. Called from both the idle (spinner) path
/// and the streaming path so interrupts work in all thinking states.
fn pollInputDuringThinking(state: *SpinnerState) InputPoll {
    var poll_fds = [1]std.posix.pollfd{.{
        .fd = std.Io.File.stdin().handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = std.posix.poll(&poll_fds, 0) catch 0;
    if (ready == 0) return .idle;

    var byte: [1]u8 = undefined;
    const n = std.posix.read(std.Io.File.stdin().handle, &byte) catch 0;
    if (n == 0) return .eof;
    logSpinnerByte("spinner", byte[0]);

    var is_cancel_key = byte[0] == 0x03; // Ctrl+C (raw)
    const is_escape = byte[0] == 0x1b;
    var is_bare_escape = false;

    // Ctrl+B: "Press Ctrl+B to move a regular Bash tool invocation to the
    // background ... Claude Code can respond to new prompts while the command
    // continues executing" (code.claude.com/docs/en/interactive-mode).
    //
    // It has to be handled HERE and nowhere else: while a tool call is in
    // flight this poll is the only thing reading the keyboard, so a chord the
    // prompt's own input loop owns is simply never seen. `requestBackground`
    // is read by the `streaming_child.run` loop that is driving the command.
    if (byte[0] == 0x02) {
        streaming_child.requestBackground();
        // Said on the indicator row, which is the one place a turn's status
        // lives: a line written at the cursor lands wherever the last paint
        // left it, over the composer or the status line.
        state.setNotice("Moving the command to the background" ++ PREVIEW_ELLIPSIS, 2_000);
        return .repaint;
    }

    if (is_escape) {
        // Bare Escape only when the WHOLE follow-up budget stayed empty --
        // see `ESC_FOLLOWUP_ROUND_MS` for why one 30 ms window is no longer
        // enough now that a single press cancels the turn.
        var poll_token: u8 = 0;
        if (bareEscapeConfirmed(@ptrCast(&poll_token), pollStdinReadable)) {
            is_bare_escape = true;
        } else {
            // Read the rest of the escape sequence (arrow keys, mouse, Kitty keys).
            // Read byte-by-byte until we hit a CSI final byte (0x40-0x7E). Some terminals
            // deliver the sequence in multiple chunks, so a single read() can get partial data.
            var seq_buf: [32]u8 = undefined;
            var seq_n: usize = 0;
            var read_guard: usize = 0;
            while (seq_n < seq_buf.len and read_guard < 64) : (read_guard += 1) {
                var rpoll = [1]std.posix.pollfd{.{
                    .fd = std.Io.File.stdin().handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rready = std.posix.poll(&rpoll, 20) catch 0;
                if (rready == 0) break;
                var rb: [1]u8 = undefined;
                const rn = std.posix.read(std.Io.File.stdin().handle, &rb) catch 0;
                if (rn == 0) break;
                logSpinnerByte("spinner-seq", rb[0]);
                seq_buf[seq_n] = rb[0];
                seq_n += 1;
                if (seq_n >= 2 and rb[0] >= 0x40 and rb[0] <= 0x7E) break;
            }
            // Detect Kitty-encoded Ctrl+C: ESC [ 99 ; 5 u or ESC [ 3 ; 5 u
            if (seq_n >= 4 and seq_buf[0] == '[' and seq_buf[seq_n - 1] == 'u') {
                // Parse codepoint;mods
                var cp: usize = 0;
                var mods: usize = 0;
                var i: usize = 1;
                var in_mods = false;
                while (i < seq_n - 1) : (i += 1) {
                    const c = seq_buf[i];
                    if (c == ';') {
                        in_mods = true;
                        continue;
                    }
                    if (c < '0' or c > '9') break;
                    if (in_mods) {
                        mods = mods * 10 + (c - '0');
                    } else {
                        cp = cp * 10 + (c - '0');
                    }
                }
                const has_ctrl = mods >= 5 and (((mods - 1) & 4) != 0);
                // Ctrl+C via Kitty: cp=99 ('c') or cp=67 ('C') with ctrl, or cp=3 raw
                if ((has_ctrl and (cp == 99 or cp == 67)) or cp == 3) {
                    is_cancel_key = true;
                }
                // Kitty bare Escape: cp=27
                if (cp == 27) {
                    is_bare_escape = true;
                }
            }
            if (seq_n >= 2 and seq_buf[0] == '[' and seq_buf[1] == 'A') {
                // Up takes the queue back before it means "scroll". See
                // `takeBackQueuedPromptsLocked` for the documented
                // behaviour and for why the answer has to be given here.
                // With nothing queued Up falls through to the scroll
                // handling below, which is its other documented job.
                state.mutex.lock(rt.io) catch {};
                const took_back = state.takeBackQueuedPromptsLocked();
                state.mutex.unlock(rt.io);
                if (took_back) {
                    // Nothing is pending any more, so the main loop must
                    // not be told a queued prompt is waiting for it. The
                    // text is back on the composer's input row, which the
                    // indicator repaints on its next frame; that is the
                    // whole notice.
                    state.queued_input_submitted.store(false, .release);
                    return .repaint;
                }
            }
            if (seq_n >= 2 and seq_buf[0] == '[') {
                // Scroll step sizes. Matches the reference's
                // src/utils/keyboard.ts: arrow keys move 1 row at a
                // time for fine-grained "smooth" control, Page Up/
                // Down jump 10 rows, mouse wheel is 3 (the OS
                // standard). We were previously using 3 for arrows,
                // which felt coarse and jumpy.
                const ARROW_STEP: i32 = 1;
                const PAGE_STEP: i32 = 10;
                const WHEEL_STEP: i32 = 3;

                var scroll_change: i32 = 0;
                if (seq_buf[1] == 'A') {
                    scroll_change = ARROW_STEP;
                } else if (seq_buf[1] == 'B') {
                    scroll_change = -ARROW_STEP;
                } else if (seq_n >= 3 and seq_buf[1] == '5' and seq_buf[2] == '~') {
                    // Page Up: ESC [ 5 ~
                    scroll_change = PAGE_STEP;
                } else if (seq_n >= 3 and seq_buf[1] == '6' and seq_buf[2] == '~') {
                    // Page Down: ESC [ 6 ~
                    scroll_change = -PAGE_STEP;
                } else if (seq_buf[1] == '<' and seq_n >= 4) {
                    // SGR mouse: ESC [ < Cb ; Cx ; Cy M/m
                    var btn: usize = 0;
                    var i: usize = 2;
                    while (i < seq_n and seq_buf[i] >= '0' and seq_buf[i] <= '9') : (i += 1) {
                        btn = btn * 10 + (seq_buf[i] - '0');
                    }
                    if (btn == 64) scroll_change = WHEEL_STEP;
                    if (btn == 65) scroll_change = -WHEEL_STEP;
                } else if (seq_buf[1] == 'M' and seq_n >= 4) {
                    // X10 mouse: ESC [ M Cb Cx Cy
                    const code: u8 = if (seq_buf[2] >= 32) seq_buf[2] - 32 else seq_buf[2];
                    if ((code & 0x7f) == 64) scroll_change = WHEEL_STEP;
                    if ((code & 0x7f) == 65) scroll_change = -WHEEL_STEP;
                }
                if (scroll_change != 0) {
                    _ = if (scroll_change > 0)
                        state.scroll_offset_delta.fetchAdd(scroll_change, .release)
                    else
                        state.scroll_offset_delta.fetchSub(-scroll_change, .release);
                    state.mutex.lock(rt.io) catch {};
                    if (scroll_change > 0) {
                        state.live_scroll_offset +|= @intCast(scroll_change);
                    } else {
                        state.live_scroll_offset -|= @as(usize, @intCast(-scroll_change));
                    }
                    // Rate-limit the synchronous live redraw callback
                    // to ~60 fps. A fast wheel burst can fire 50+
                    // events/second; firing redraw_fn per event used
                    // to stall the spinner thread against main-thread
                    // work and made zcode appear unresponsive after
                    // a scroll. The cumulative delta is already in
                    // scroll_offset_delta, so coalesced events still
                    // produce the correct final scroll position --
                    // we just skip drawing each intermediate step.
                    const now_ns = clock.nowNanos();
                    const since_last_ns = now_ns - state.last_live_redraw_ns;
                    const allow_redraw = since_last_ns >= 16 * std.time.ns_per_ms;
                    var redraw_ctx: ?*anyopaque = null;
                    var redraw_fn: ?LiveRedrawCallback = null;
                    if (allow_redraw) {
                        state.last_live_redraw_ns = now_ns;
                        redraw_ctx = state.live_redraw_ctx;
                        redraw_fn = state.live_redraw_fn;
                    }
                    state.mutex.unlock(rt.io);
                    state.scroll_render_needed.store(true, .release);
                    if (redraw_ctx != null and redraw_fn != null) {
                        redraw_fn.?(redraw_ctx.?, scroll_change);
                        // The redraw is a whole frame: put the indicator
                        // back at once rather than a frame later.
                        if (state.indicator_active.load(.acquire)) {
                            state.write_mutex.lock(rt.io) catch {};
                            paintIndicatorLocked(state);
                            state.write_mutex.unlock(rt.io);
                        }
                    }
                }
            }
        }
    }

    // If cancel already requested, Ctrl+C forces immediate exit
    if (state.cancel_requested.load(.acquire)) {
        if (is_cancel_key) {
            // Leave the alternate screen first, so the one line that says
            // what happened is written where it stays readable.
            state.write_mutex.lock(rt.io) catch {};
            const stdout_h = std.Io.File.stdout().handle;
            _ = std.c.write(stdout_h, ("\x1b[?1049l").ptr, ("\x1b[?1049l").len);
            const msg = "\r\x1b[J\x1b[0mzcode quit before the turn ended\n";
            _ = std.c.write(stdout_h, msg.ptr, msg.len);
            state.write_mutex.unlock(rt.io);
            _ = std.process.run(std.heap.page_allocator, rt.io, .{
                .argv = &.{ "stty", "sane" },
                .stdout_limit = .limited(64),
                .stderr_limit = .limited(64),
            }) catch {};
            std.process.exit(130);
        }
        return .handled;
    }

    if (thinkingKeyInterruptsTurn(is_cancel_key, is_bare_escape)) {
        // ONE Esc interrupts the turn. Documented: "`Esc` | Interrupt Claude,
        // or close a dialog | Stop the current response or tool call mid-turn
        // so you can redirect. Claude keeps the work done so far."
        // (code.claude.com/docs/en/interactive-mode). The second press is what
        // the docs give its own row to, and it does something else entirely --
        // "`Esc` + `Esc` | Clear input draft, or rewind" -- so it was never a
        // confirmation of the first.
        //
        // This used to need `count >= 2` for a bare Esc, so a single press
        // only printed "press Esc or Ctrl+C again to cancel" and the turn ran
        // to completion. That is not a cosmetic difference: the reply it was
        // asked to abandon still arrives, is still billed, and still lands in
        // the transcript. `requestCancel` kills the in-flight curl child
        // (`providers/common.killActiveChild`), so the bytes after the
        // interrupt never reach the client at all.
        //
        // The press count is still tracked, because the force-exit path above
        // reads `cancel_requested` and a second Ctrl+C there is the hard exit.
        const now_s = clock.nowSeconds();
        const last = state.last_escape_ts.load(.acquire);
        if (now_s - last > 3) {
            state.escape_press_count.store(1, .release);
        } else {
            _ = state.escape_press_count.fetchAdd(1, .release);
        }
        state.last_escape_ts.store(now_s, .release);

        state.cancel_requested.store(true, .release);
        // Esc / Ctrl+C is a hard interrupt: record the reason so the agent
        // loop's abort path emits the interruption message (task 22.1).
        http_common.requestCancel(.hard);
        // The indicator says "Interrupting…" and offers the force quit from
        // its next frame on (`paintIndicatorLocked` reads the flag); paint
        // it now so the key is answered at once. Inline, a streaming reply
        // owns the current line, so it waits for the next frame there.
        if (state.indicator_active.load(.acquire) and (state.use_fullscreen or !state.isStreaming())) {
            state.write_mutex.lock(rt.io) catch {};
            paintIndicatorLocked(state);
            state.write_mutex.unlock(rt.io);
        }
        return .handled;
    }

    if (byte[0] == '\r' or byte[0] == '\n') {
        // Enter during thinking: push the typed buffer onto the
        // multi-slot prompt queue and clear the buffer so the user
        // can immediately type ANOTHER queued prompt on top. Ported
        // from claude-code-main's messageQueueManager.ts FIFO model
        // -- stack up as many messages as they want, the agent
        // drains them in order after the current turn completes.
        state.mutex.lock(rt.io) catch {};
        const pushed = state.enqueuePromptFromBufferLocked();
        state.mutex.unlock(rt.io);

        if (pushed) {
            state.queued_input_submitted.store(true, .release);
            // Record the submit-interrupt reason (task 22.1). zcode's prompt
            // queue is between-turns FIFO: enqueuing here does NOT kill the
            // in-flight request, so we set the reason tag WITHOUT calling
            // requestCancel (which would kill the curl and change the existing
            // queueing UX). isCancelRequested() stays false and the current
            // turn finishes normally; the reason is only consulted by the
            // abort path if a hard interrupt later sets the bool flag.
            http_common.cancel_reason.store(
                @backingInt(http_common.CancelReason.submit_interrupt),
                .release,
            );
        }
        // No line of its own for either outcome: the indicator counts the
        // queue ("1 queued", "8 queued, full" while a rejected message is
        // still in the box) and the composer row says a message is waiting,
        // from the next frame on.
    } else if (byte[0] == 0x15) {
        // "`Ctrl+U` | Delete from cursor to line start"
        // (code.claude.com/docs/en/interactive-mode). It has to work while a
        // turn is running, not only at an idle prompt: with a taken-back
        // queue sitting in the input box this is the documented way to
        // "clear the input box to drop it", so without it a message can be
        // taken back out of the queue but never actually dropped. See
        // `deleteToLineStartLocked` for what "to line start" means in a
        // buffer that may now be several lines deep.
        state.mutex.lock(rt.io) catch {};
        state.deleteToLineStartLocked();
        state.mutex.unlock(rt.io);
    } else if (byte[0] == 0x7f or byte[0] == 0x08) {
        state.mutex.lock(rt.io) catch {};
        if (state.queued_input_len > 0) state.queued_input_len -= 1;
        state.mutex.unlock(rt.io);
    } else if (byte[0] >= 0x20 and byte[0] != 0x7f) {
        state.mutex.lock(rt.io) catch {};
        if (state.queued_input_len < state.queued_input.len) {
            state.queued_input[state.queued_input_len] = byte[0];
            state.queued_input_len += 1;
        }
        state.mutex.unlock(rt.io);
    } else {
        return .handled;
    }
    // Enter, Ctrl+U, Backspace or a typed byte: the composer row changed.
    return .repaint;
}

/// `❯`, the prompt glyph (`repl_panel.POINTER`), in front of the draft the
/// inline indicator shows under itself.
const INLINE_DRAFT_POINTER = "\xe2\x9d\xaf";

pub fn clearSpinnerLine(fixed_input_border: bool, bottom_margin_rows: usize, legacy_chrome: bool) void {
    if (!fixed_input_border) {
        // The indicator's row and the typed-ahead draft under it.
        const clear_seq = "\r\x1b[J\r";
        _ = std.c.write(std.Io.File.stdout().handle, (clear_seq).ptr, (clear_seq).len);
        return;
    }

    // The indicator row, and whatever the indicator painted on the
    // composer's input row (from column 3, so the prompt glyph stays).
    const top = composerTopRowFor(terminalRows(), bottom_margin_rows, legacy_chrome);
    var seq_buf: [96]u8 = undefined;
    const clear_seq = std.fmt.bufPrint(&seq_buf, "\x1b7\x1b[{d};1H\x1b[2K\x1b[{d};3H\x1b[K\x1b8", .{ indicatorRowFor(top), top + 1 }) catch return;
    _ = std.c.write(std.Io.File.stdout().handle, (clear_seq).ptr, (clear_seq).len);
}

/// Row of the composer's top rule, mirroring the renderer's layout
/// (`repl_render.renderFullScreenInternal`) for the one-row composer a turn
/// leaves behind. The brand chrome is the rule, the input row, the lower
/// rule and the status line on the last usable row; the legacy footer adds a
/// gutter above and below its footer and a separate status row.
pub fn composerTopRowFor(rows: usize, bottom_margin_rows: usize, legacy_chrome: bool) usize {
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    if (!legacy_chrome) return if (status_row > 3) status_row - 3 else 1;
    const chrome_gutter: usize = if (rows >= 14) 1 else 0;
    const footer_row = if (status_row > chrome_gutter + 1) status_row - chrome_gutter - 1 else 1;
    const input_bottom_row = if (footer_row > chrome_gutter + 1) footer_row - chrome_gutter - 1 else 1;
    // input_bottom_row -> input row -> top border == 2 rows up.
    return if (input_bottom_row > 2) input_bottom_row - 2 else 1;
}

/// The working indicator's row: directly above the composer's top rule,
/// which is the row of air the renderer leaves under the transcript.
pub fn indicatorRowFor(composer_top_row: usize) usize {
    return @max(@as(usize, 1), composer_top_row -| 1);
}

/// What the working indicator says.
pub const IndicatorPhrase = struct {
    /// A short verb phrase in plain text: "Working…", "Reading calc.py…".
    text: []const u8,
    /// More about it, shown inside the muted parenthesis after the time.
    detail: []const u8 = "",
};

const ELLIPSIS = PREVIEW_ELLIPSIS;
const MIDDOT_SEP = " \xc2\xb7 ";

/// Turn the agent's latest progress line into the indicator's phrase. It
/// names what is happening when the progress line says so (a tool call, a
/// retry wait) and is "Working…" otherwise. Never a provider or a model name:
/// those belong to the status line. `out` backs the returned text.
pub fn indicatorPhrase(latest: []const u8, out: []u8) IndicatorPhrase {
    const tool_prefix = "running tool ";
    if (std.mem.startsWith(u8, latest, tool_prefix)) {
        const rest = latest[tool_prefix.len..];
        const sep = std.mem.find(u8, rest, ": ");
        const name = std.mem.trim(u8, if (sep) |i| rest[0..i] else rest, " ");
        const summary = if (sep) |i| rest[i + 2 ..] else "";
        return .{ .text = toolPhrase(out, name, summary) };
    }
    const parallel_suffix = " read-only tools in parallel";
    if (std.mem.startsWith(u8, latest, "running ") and std.mem.endsWith(u8, latest, parallel_suffix)) {
        const count = latest["running ".len .. latest.len - parallel_suffix.len];
        return .{ .text = std.fmt.bufPrint(out, "Running {s} tools" ++ ELLIPSIS, .{count}) catch "Working" ++ ELLIPSIS };
    }
    // The provider's retry line: "Waiting for API response · next try in 3s
    // · attempt 2 · esc to interrupt". The countdown and the attempt go in
    // the parenthesis; the indicator adds its own "esc to interrupt".
    const retry_prefix = "Waiting for API response";
    if (std.mem.startsWith(u8, latest, retry_prefix)) {
        var detail = latest[retry_prefix.len..];
        if (std.mem.startsWith(u8, detail, MIDDOT_SEP)) detail = detail[MIDDOT_SEP.len..];
        if (std.mem.endsWith(u8, detail, "esc to interrupt")) detail = detail[0 .. detail.len - "esc to interrupt".len];
        if (std.mem.endsWith(u8, detail, MIDDOT_SEP)) detail = detail[0 .. detail.len - MIDDOT_SEP.len];
        return .{ .text = "Waiting for the API" ++ ELLIPSIS, .detail = std.mem.trim(u8, detail, " ") };
    }
    if (std.mem.startsWith(u8, latest, "unattended retry")) return .{ .text = "Waiting for the API" ++ ELLIPSIS };
    if (std.mem.startsWith(u8, latest, "waiting for ") and std.mem.find(u8, latest, "background command") != null) {
        return .{ .text = "Waiting for background commands" ++ ELLIPSIS };
    }
    if (std.mem.endsWith(u8, latest, "memories...")) return .{ .text = "Updating memory" ++ ELLIPSIS };
    // The reply is on screen; what is left is bookkeeping, not the answer.
    if (std.mem.startsWith(u8, latest, "saving session state")) return .{ .text = "Saving the session" ++ ELLIPSIS };
    if (std.mem.find(u8, latest, "switching to fallback") != null) return .{ .text = "Switching to the fallback model" ++ ELLIPSIS };
    return .{ .text = "Working" ++ ELLIPSIS };
}

fn isToolNamed(name: []const u8, comptime names: []const []const u8) bool {
    inline for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// The phrase for a tool call. `summary` is what
/// `agent_tools.summarizeToolCallForProgress` made of the call ("read
/// /src/calc.py", "fetch https://...", a shell description).
fn toolPhrase(out: []u8, name: []const u8, summary: []const u8) []const u8 {
    if (isToolNamed(name, &.{ "Read", "file_read", "read" })) return verbOn(out, "Reading", baseName(argAfter(summary, "read ")));
    if (isToolNamed(name, &.{ "Write", "file_write", "write" })) return verbOn(out, "Writing", baseName(argAfter(summary, "write ")));
    if (isToolNamed(name, &.{ "Edit", "file_edit", "edit", "MultiEdit", "multi_edit" })) return verbOn(out, "Editing", baseName(argAfter(summary, "edit ")));
    if (isToolNamed(name, &.{ "Glob", "glob", "Grep", "grep" })) return "Searching" ++ ELLIPSIS;
    if (isToolNamed(name, &.{ "WebSearch", "web_search" })) return "Searching the web" ++ ELLIPSIS;
    if (isToolNamed(name, &.{ "WebFetch", "web_fetch", "HttpRequest", "http_request" })) return verbOn(out, "Fetching", hostOf(argAfter(summary, "fetch ")));
    if (isToolNamed(name, &.{ "TodoWrite", "todo_write" })) return "Updating the todo list" ++ ELLIPSIS;
    if (name.len == 0) return "Working" ++ ELLIPSIS;
    return std.fmt.bufPrint(out, "Running {s}" ++ ELLIPSIS, .{name}) catch "Working" ++ ELLIPSIS;
}

/// "Reading calc.py…", or "Reading…" when the object is unknown.
fn verbOn(out: []u8, verb: []const u8, object: []const u8) []const u8 {
    if (object.len == 0) return std.fmt.bufPrint(out, "{s}" ++ ELLIPSIS, .{verb}) catch verb;
    return std.fmt.bufPrint(out, "{s} {s}" ++ ELLIPSIS, .{ verb, object }) catch verb;
}

/// The argument after `prefix` in a progress summary, or "" when the summary
/// is not that shape. The summarizer's no-path fallbacks ("read file",
/// "write file", "edit file") name no file either.
fn argAfter(summary: []const u8, prefix: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, summary, prefix)) return "";
    const arg = std.mem.trim(u8, summary[prefix.len..], " ");
    return if (std.mem.eql(u8, arg, "file")) "" else arg;
}

fn baseName(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

fn hostOf(url: []const u8) []const u8 {
    var rest = url;
    if (std.mem.find(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    return rest[0..end];
}

/// Elapsed turn time as the indicator shows it: "12s", "3m 4s", "1h 2m".
pub fn formatElapsed(out: []u8, elapsed_ms: u64) []const u8 {
    const secs = elapsed_ms / 1000;
    if (secs < 60) return std.fmt.bufPrint(out, "{d}s", .{secs}) catch "";
    if (secs < 3600) return std.fmt.bufPrint(out, "{d}m {d}s", .{ secs / 60, secs % 60 }) catch "";
    return std.fmt.bufPrint(out, "{d}h {d}m", .{ secs / 3600, (secs % 3600) / 60 }) catch "";
}

/// The composer row's note while messages wait in the queue and nothing is
/// being typed: "1 message queued · ↑ to edit".
pub fn queuedMessagesHint(out: []u8, count: usize) []const u8 {
    return std.fmt.bufPrint(out, "{d} message{s} queued" ++ MIDDOT_SEP ++ "\xe2\x86\x91 to edit", .{
        count,
        if (count == 1) "" else "s",
    }) catch "";
}

/// Everything one indicator row shows.
pub const IndicatorRow = struct {
    glyph: []const u8,
    /// The reduced-motion dot's dim half-cycle.
    glyph_dim: bool = false,
    phrase: []const u8,
    detail: []const u8 = "",
    elapsed_ms: u64 = 0,
    queued: usize = 0,
    queue_full: bool = false,
    hint: []const u8 = "esc to interrupt",
};

/// The working indicator, styled: a mint glyph, the verb phrase in plain
/// text, then a muted "(12s · esc to interrupt)". Cut to `cols - 1` cells so
/// the last column is never written: what does not fit goes in order of
/// importance -- the detail and the queue count, then the hint, then the
/// end of the phrase. Colour comes from the theme roles only.
pub fn buildIndicatorRow(out: []u8, cols: usize, row: IndicatorRow, theme: ui_theme.ThemeName, styled: bool) []const u8 {
    const max_cells = if (cols > 1) cols - 1 else cols;
    var time_buf: [32]u8 = undefined;
    const time = formatElapsed(&time_buf, row.elapsed_ms);
    var queued_buf: [32]u8 = undefined;
    const queued: []const u8 = if (row.queued == 0)
        ""
    else
        std.fmt.bufPrint(&queued_buf, "{d} queued{s}", .{ row.queued, if (row.queue_full) ", full" else "" }) catch "";

    var paren_buf: [256]u8 = undefined;
    var paren: []const u8 = "";
    var level: usize = 0;
    while (level <= 2) : (level += 1) {
        paren = joinIndicatorDetail(&paren_buf, &.{
            time,
            if (level == 0) row.detail else "",
            if (level == 0) queued else "",
            if (level <= 1) row.hint else "",
        });
        if (3 + wcwidth.displayWidth(row.phrase) + 1 + wcwidth.displayWidth(paren) <= max_cells) break;
    }
    var paren_cells = wcwidth.displayWidth(paren);
    // glyph + space, phrase, space + parenthesis.
    if (2 + 1 + paren_cells > max_cells) {
        paren = "";
        paren_cells = 0;
    }
    const phrase_room = max_cells -| (2 + (if (paren.len > 0) paren_cells + 1 else 0));
    var phrase_buf: [256]u8 = undefined;
    const phrase = if (wcwidth.displayWidth(row.phrase) > phrase_room)
        buildOneRowPreview(&phrase_buf, row.phrase, phrase_room)
    else
        row.phrase;

    const accent = if (styled) ui_theme.ansi(theme, .brand_accent) else "";
    const dim = if (styled) ui_theme.ansi(theme, .dim) else "";
    const reset = if (styled) ui_theme.ansi(theme, .reset) else "";
    var w = std.Io.Writer.fixed(out);
    w.writeAll(accent) catch return w.buffered();
    if (row.glyph_dim) w.writeAll(dim) catch return w.buffered();
    w.writeAll(row.glyph) catch return w.buffered();
    w.writeAll(reset) catch return w.buffered();
    if (max_cells < 3) return w.buffered();
    w.writeByte(' ') catch return w.buffered();
    w.writeAll(phrase) catch return w.buffered();
    if (paren.len > 0) {
        w.writeByte(' ') catch return w.buffered();
        w.writeAll(dim) catch return w.buffered();
        w.writeAll(paren) catch return w.buffered();
        w.writeAll(reset) catch return w.buffered();
    }
    return w.buffered();
}

/// "(a · b · c)" from the non-empty parts, "" when there are none.
fn joinIndicatorDetail(out: []u8, parts: []const []const u8) []const u8 {
    var w = std.Io.Writer.fixed(out);
    var any = false;
    for (parts) |part| {
        if (part.len == 0) continue;
        w.writeAll(if (any) MIDDOT_SEP else "(") catch return "";
        w.writeAll(part) catch return "";
        any = true;
    }
    if (!any) return "";
    w.writeByte(')') catch return "";
    return w.buffered();
}

/// Extract the "action prefix" of a progress message for dedupe.
/// The prefix is everything up to the first '|' separator, trimmed of
/// trailing whitespace. When the message has no pipe, the whole
/// message is the prefix. Used by SpinnerState.update to collapse
/// repeated "calling model X | ... | Nm Ns" ticks into a single slot
/// that updates in place.
pub fn actionPrefix(text: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, text, '|')) |idx| {
        return std.mem.trimEnd(u8, text[0..idx], " \t");
    }
    return text;
}

pub fn normalizeSummary(input: []const u8, out: *[80]u8) []const u8 {
    return normalizeSummaryInto(input, out);
}

/// `normalizeSummary` into a buffer of any size.
pub fn normalizeSummaryInto(input: []const u8, out: []u8) []const u8 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return "";

    // Strip ANSI escape sequences so a tool argument or progress
    // message containing a hostile CSI / OSC payload cannot reach the
    // user's terminal unchanged. Progress text is formatted from
    // LLM-controlled tool arguments (paths, commands, URLs) and gets
    // rendered by the spinner thread directly via posix write; without
    // this filter, the same class of escape injection that pass 37
    // closed in the card UI would still be live on the spinner line.
    var o: usize = 0;
    var i: usize = 0;
    while (i < trimmed.len and o < out.len) {
        const ch = trimmed[i];
        if (ch == 0x1b) {
            i += ansiEscapeSkipLength(trimmed[i..]);
            continue;
        }
        if (ch == '\t' or (ch >= 0x20 and ch != 0x7f)) {
            out[o] = ch;
            o += 1;
        }
        i += 1;
    }
    return out[0..o];
}

/// Return how many bytes of `text` form the ANSI escape sequence
/// beginning at `text[0]` (which must be 0x1b). Mirrors the same
/// CSI / OSC / Fe-Fs handling used by the card sanitizer in
/// repl_edit.zig so a single fix keeps both surfaces in step.
fn ansiEscapeSkipLength(text: []const u8) usize {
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

/// Colourful fallback verbs for the spinner header when there's no
/// structured phase label ("Running Tools", "Calling Model", etc) to
/// show. Ported verbatim from Claude Code's
/// src/constants/spinnerVerbs.ts SPINNER_VERBS list. The reference
/// picks one verb per turn and holds it for the duration; zcode does
/// the same by seeding the pick off the turn's started_ns timestamp.
/// Single-call deriveThinkingTopicTitle paths that don't have a seed
/// available still get a deterministic "Thinking" -- the variety is
/// strictly additive.
pub const SPINNER_VERBS = [_][]const u8{
    "Accomplishing",   "Actioning",         "Actualizing",        "Architecting",       "Baking",
    "Beaming",         "Beboppin'",         "Befuddling",         "Billowing",          "Blanching",
    "Bloviating",      "Boogieing",         "Boondoggling",       "Booping",            "Bootstrapping",
    "Brewing",         "Bunning",           "Burrowing",          "Calculating",        "Canoodling",
    "Caramelizing",    "Cascading",         "Catapulting",        "Cerebrating",        "Channeling",
    "Channelling",     "Choreographing",    "Churning",           "Clauding",           "Coalescing",
    "Cogitating",      "Combobulating",     "Composing",          "Computing",          "Concocting",
    "Considering",     "Contemplating",     "Cooking",            "Crafting",           "Creating",
    "Crunching",       "Crystallizing",     "Cultivating",        "Deciphering",        "Deliberating",
    "Determining",     "Dilly-dallying",    "Discombobulating",   "Doing",              "Doodling",
    "Drizzling",       "Ebbing",            "Effecting",          "Elucidating",        "Embellishing",
    "Enchanting",      "Envisioning",       "Evaporating",        "Fermenting",         "Fiddle-faddling",
    "Finagling",       "Flamb\xc3\xa9ing",  "Flibbertigibbeting", "Flowing",            "Flummoxing",
    "Fluttering",      "Forging",           "Forming",            "Frolicking",         "Frosting",
    "Gallivanting",    "Galloping",         "Garnishing",         "Generating",         "Gesticulating",
    "Germinating",     "Gitifying",         "Grooving",           "Gusting",            "Harmonizing",
    "Hashing",         "Hatching",          "Herding",            "Honking",            "Hullaballooing",
    "Hyperspacing",    "Ideating",          "Imagining",          "Improvising",        "Incubating",
    "Inferring",       "Infusing",          "Ionizing",           "Jitterbugging",      "Julienning",
    "Kneading",        "Leavening",         "Levitating",         "Lollygagging",       "Manifesting",
    "Marinating",      "Meandering",        "Metamorphosing",     "Misting",            "Moonwalking",
    "Moseying",        "Mulling",           "Mustering",          "Musing",             "Nebulizing",
    "Nesting",         "Newspapering",      "Noodling",           "Nucleating",         "Orbiting",
    "Orchestrating",   "Osmosing",          "Perambulating",      "Percolating",        "Perusing",
    "Philosophising",  "Photosynthesizing", "Pollinating",        "Pondering",          "Pontificating",
    "Pouncing",        "Precipitating",     "Prestidigitating",   "Processing",         "Proofing",
    "Propagating",     "Puttering",         "Puzzling",           "Quantumizing",       "Razzle-dazzling",
    "Razzmatazzing",   "Recombobulating",   "Reticulating",       "Roosting",           "Ruminating",
    "Saut\xc3\xa9ing", "Scampering",        "Schlepping",         "Scurrying",          "Seasoning",
    "Shenaniganing",   "Shimmying",         "Simmering",          "Skedaddling",        "Sketching",
    "Slithering",      "Smooshing",         "Sock-hopping",       "Spelunking",         "Spinning",
    "Sprouting",       "Stewing",           "Sublimating",        "Swirling",           "Swooping",
    "Symbioting",      "Synthesizing",      "Tempering",          "Thinking",           "Thundering",
    "Tinkering",       "Tomfoolering",      "Topsy-turvying",     "Transfiguring",      "Transmuting",
    "Twisting",        "Undulating",        "Unfurling",          "Unravelling",        "Vibing",
    "Waddling",        "Wandering",         "Warping",            "Whatchamacalliting", "Whirlpooling",
    "Whirring",        "Whisking",          "Wibbling",           "Working",            "Wrangling",
    "Zesting",         "Zigzagging",
};

/// Past-tense verbs used when a turn finishes. Reads naturally as
/// "Worked for 5s" / "Brewed for 12s". Ported verbatim from
/// claude-code-main/src/constants/turnCompletionVerbs.ts. The
/// reference picks one per turn-completion message; we do the same
/// via getTurnCompletionVerb, seeded off the turn's start timestamp.
pub const TURN_COMPLETION_VERBS = [_][]const u8{
    "Baked",  "Brewed",   "Churned",        "Cogitated",
    "Cooked", "Crunched", "Saut\xc3\xa9ed", "Worked",
};

/// Deterministically pick a past-tense completion verb for the given
/// seed. Uses the same hash as getSpinnerVerb so callers can reuse
/// the turn's started_ns timestamp. Seed 0 returns a stable default.
pub fn getTurnCompletionVerb(seed: i128) []const u8 {
    if (TURN_COMPLETION_VERBS.len == 0) return "Worked";
    if (seed == 0) return "Worked";
    var h: u64 = @bitCast(@as(i64, @truncate(seed)));
    h ^= h >> 33;
    h *%= 0xff51afd7ed558ccd;
    h ^= h >> 33;
    h *%= 0xc4ceb9fe1a85ec53;
    h ^= h >> 33;
    return TURN_COMPLETION_VERBS[h % TURN_COMPLETION_VERBS.len];
}

/// Pick a spinner verb deterministically from a seed (usually the
/// turn's started_ns timestamp). A seed of 0 picks index 0 ("Accomplishing").
/// Deterministic-per-seed means the chosen verb stays stable while the
/// spinner ticks through a single turn; advancing to the next turn
/// (which updates started_ns) rolls a fresh verb.
pub fn getSpinnerVerb(seed: i128) []const u8 {
    if (SPINNER_VERBS.len == 0) return "Thinking";
    // Hash the seed with a simple xor-fold so tiny deltas in started_ns
    // give noticeably different indices. We don't need cryptographic
    // quality -- we just want a stable index that varies between turns.
    var h: u64 = @bitCast(@as(i64, @truncate(seed)));
    h ^= h >> 33;
    h *%= 0xff51afd7ed558ccd;
    h ^= h >> 33;
    h *%= 0xc4ceb9fe1a85ec53;
    h ^= h >> 33;
    return SPINNER_VERBS[h % SPINNER_VERBS.len];
}

pub fn deriveThinkingTopicTitle(summary: []const u8, out: *[96]u8) []const u8 {
    return deriveThinkingTopicTitleWithSeed(summary, 0, out);
}

pub fn deriveThinkingTopicTitleWithSeed(summary: []const u8, seed: i128, out: *[96]u8) []const u8 {
    if (std.mem.indexOf(u8, summary, "capturing user request") != null) return "Understanding Request";
    if (std.mem.indexOf(u8, summary, "planning request") != null) return "Planning";
    if (std.mem.indexOf(u8, summary, "gathering context") != null) return "Gathering Context";
    if (std.mem.indexOf(u8, summary, "executing") != null and std.mem.indexOf(u8, summary, "tool") != null) return "Running Tools";
    if (std.mem.indexOf(u8, summary, "running tool") != null) return "Running Tools";
    if (std.mem.indexOf(u8, summary, "calling model") != null) return "Calling Model";
    if (std.mem.indexOf(u8, summary, "preparing final response") != null) return "Preparing Response";
    if (std.mem.indexOf(u8, summary, "saving session state") != null) return "Saving Session";
    if (std.mem.indexOf(u8, summary, "done") != null) return "Completing Turn";

    var clip = summary;
    if (std.mem.indexOf(u8, summary, "->")) |idx| {
        clip = std.mem.trim(u8, summary[0..idx], " \t");
    }
    if (clip.len == 0) {
        // No structured phase and no latest progress line -- fall back
        // to a Claude-Code-style colourful verb keyed off the turn's
        // started_ns seed. If seed == 0 (older callers), return a
        // stable default so existing tests stay deterministic.
        return if (seed == 0) "Thinking" else getSpinnerVerb(seed);
    }

    const take = @min(clip.len, out.len);
    @memcpy(out[0..take], clip[0..take]);
    return out[0..take];
}

/// Filters streaming chunks to extract only the assistant text from JSON model output.
/// For non-JSON output (plain text), passes through unchanged.
/// For JSON output like {"assistant": "text here", "tool_calls": [...]}, only emits
/// the content of the "assistant" value string with JSON escapes decoded.
fn flushPeekToOut(
    filter: *SpinnerState.StreamFilterState,
    out: *[4096]u8,
    out_len: *usize,
) void {
    // Append the accumulated peek buffer to `out` without stomping the
    // bytes we've already emitted. The earlier code wrote from out[0..]
    // and clobbered prose that had been streamed before a tool-call
    // envelope caused mode to cycle unknown -> passthrough -> skip ->
    // unknown -> passthrough.
    const room = out.len - out_len.*;
    const copy = @min(filter.peek_len, room);
    if (copy > 0) {
        @memcpy(out[out_len.*..][0..copy], filter.peek_buf[0..copy]);
        out_len.* += copy;
        filter.last_passthrough_byte = filter.peek_buf[copy - 1];
    }
    // Reset the peek window so the next unknown->X transition starts
    // from a clean slate instead of reusing stale bytes.
    filter.peek_len = 0;
}

pub fn filterStreamChunk(filter: *SpinnerState.StreamFilterState, chunk: []const u8, out: *[4096]u8) []const u8 {
    var out_len: usize = 0;

    for (chunk) |ch| {
        switch (filter.mode) {
            .unknown => {
                // Accumulate until we can determine if it's JSON or plain text
                if (filter.peek_len < filter.peek_buf.len) {
                    filter.peek_buf[filter.peek_len] = ch;
                    filter.peek_len += 1;
                }
                // Skip leading whitespace when determining mode
                const trimmed = std.mem.trimStart(u8, filter.peek_buf[0..filter.peek_len], " \t\r\n");
                if (trimmed.len == 0) continue;

                if (trimmed[0] == '{') {
                    // Looks like JSON -- check if we have enough to find "assistant"
                    if (std.mem.indexOf(u8, trimmed, "\"assistant\"")) |_| {
                        // Find the value start: skip `"assistant"` then `:` then whitespace then `"`
                        if (findAssistantValueStart(trimmed)) |val_start| {
                            filter.mode = .json;
                            filter.phase = .in_value;
                            filter.in_escape = false;
                            // Process remaining bytes in peek buffer after the value start
                            const remaining = trimmed[val_start..];
                            for (remaining) |vch| {
                                if (extractAssistantChar(filter, vch)) |decoded| {
                                    if (out_len < out.len) {
                                        out[out_len] = decoded;
                                        out_len += 1;
                                    }
                                }
                                if (filter.phase == .done) break;
                            }
                        }
                        // If we found "assistant" but not the value start yet, keep accumulating
                    } else if (looksLikeToolCallJson(trimmed)) {
                        // Function-call JSON like {"type":"function",...} or {"name":"shell",...}
                        // Switch to skip_json_block mode and consume the entire object.
                        filter.mode = .skip_json_block;
                        filter.skip_depth = 0;
                        filter.skip_in_string = false;
                        filter.skip_esc = false;
                        // Process the peek buffer through the skip logic
                        for (filter.peek_buf[0..filter.peek_len]) |sch| {
                            advanceSkipState(filter, sch);
                            if (filter.skip_depth == 0 and filter.mode == .unknown) break;
                        }
                        // If block already closed, fall through to re-evaluate
                    }
                    // Keep accumulating in unknown mode until we find the key+value or overflow
                    if (filter.peek_len >= filter.peek_buf.len and filter.mode == .unknown) {
                        // Buffer full without finding "assistant" value -- treat as passthrough
                        filter.mode = .passthrough;
                        flushPeekToOut(filter, out, &out_len);
                    }
                } else {
                    // Not JSON -- passthrough mode, flush accumulated peek buffer
                    filter.mode = .passthrough;
                    flushPeekToOut(filter, out, &out_len);
                }
            },
            .passthrough => {
                // Mid-stream re-entry into skip_json_block. When the
                // model has been narrating and suddenly emits a tool-
                // call envelope (common with local Qwen/Minimax builds
                // that don't split tool_use from text), we need to
                // swallow the envelope instead of letting it paint the
                // user's transcript.
                if (filter.reentry_active) {
                    if (filter.reentry_len < filter.reentry_buf.len) {
                        filter.reentry_buf[filter.reentry_len] = ch;
                        filter.reentry_len += 1;
                    }

                    const peek = filter.reentry_buf[0..filter.reentry_len];
                    const is_envelope = looksLikeMidStreamEnvelope(peek);
                    const buffer_full = filter.reentry_len >= filter.reentry_buf.len;

                    // Early "looks like prose" commit. Once we have ~16
                    // bytes we can tell apart a tool-call envelope (key
                    // names like "tool_calls", "name", "function",
                    // "assistant" show up in the first handful of
                    // bytes) from a benign snippet that happens to
                    // begin a line with `{` or backtick. Flushing early
                    // in the benign case keeps streaming latency low.
                    var prose_confident = false;
                    if (filter.reentry_len >= 16 and !is_envelope) {
                        const starts_with_backtick = peek.len > 0 and peek[0] == '`';
                        if (starts_with_backtick) {
                            const has_json_opener = std.mem.indexOf(u8, peek, "{") != null or
                                std.mem.indexOf(u8, peek, "[") != null or
                                std.mem.indexOf(u8, peek, "json") != null or
                                std.mem.indexOf(u8, peek, "tool") != null;
                            if (!has_json_opener) prose_confident = true;
                        } else {
                            // Also treat "control" as an envelope hint.
                            // Qwen / minimax local models emit shapes
                            // like `{"tool_calls":[],"control":{"continue":true}}`
                            // when they want to signal "keep going" with
                            // no new tool calls -- the tool_calls array
                            // is empty, so my original probe for "\"tool"
                            // is technically satisfied but the short
                            // empty-array form `"tool_calls":[]` slips
                            // past before it appears in the peek window.
                            // "control" is the disambiguating second key.
                            const has_envelope_hint = std.mem.indexOf(u8, peek, "\"tool") != null or
                                std.mem.indexOf(u8, peek, "\"name") != null or
                                std.mem.indexOf(u8, peek, "\"function") != null or
                                std.mem.indexOf(u8, peek, "\"assistant") != null or
                                std.mem.indexOf(u8, peek, "\"args") != null or
                                std.mem.indexOf(u8, peek, "\"parameters") != null or
                                std.mem.indexOf(u8, peek, "\"control") != null;
                            if (!has_envelope_hint) prose_confident = true;
                        }
                    }

                    const decided = is_envelope or buffer_full or prose_confident;

                    if (decided) {
                        if (is_envelope) {
                            // Fence prefix (backtick + language tag) is
                            // discarded entirely. Locate the first '{'
                            // or '[' and replay only the JSON bytes
                            // through the skip-state machine so the
                            // depth counter lines up with reality.
                            const json_start = firstJsonStart(peek) orelse 0;
                            filter.mode = .skip_json_block;
                            filter.skip_depth = 0;
                            filter.skip_in_string = false;
                            filter.skip_esc = false;
                            for (peek[json_start..]) |pch| {
                                advanceSkipState(filter, pch);
                            }
                        } else {
                            // Not an envelope after all. Flush the
                            // buffered bytes back to the output so the
                            // user sees the original prose verbatim.
                            const room = out.len - out_len;
                            const copy = @min(peek.len, room);
                            @memcpy(out[out_len..][0..copy], peek[0..copy]);
                            out_len += copy;
                            if (peek.len > 0) {
                                filter.last_passthrough_byte = peek[peek.len - 1];
                            }
                        }
                        filter.reentry_active = false;
                        filter.reentry_len = 0;
                    }
                    continue;
                }

                const at_line_start = filter.last_passthrough_byte == '\n';
                if (at_line_start and (ch == '{' or ch == '`')) {
                    filter.reentry_active = true;
                    filter.reentry_buf[0] = ch;
                    filter.reentry_len = 1;
                    continue;
                }

                if (out_len < out.len) {
                    out[out_len] = ch;
                    out_len += 1;
                    filter.last_passthrough_byte = ch;
                }
            },
            .skip_json_block => {
                advanceSkipState(filter, ch);
                // When block closes, reset to unknown so we can detect the next block
                if (filter.skip_depth == 0 and !filter.skip_in_string and filter.mode == .unknown) {
                    // Already reset by advanceSkipState
                }
            },
            .json => {
                switch (filter.phase) {
                    .scanning => {
                        // Still looking for the assistant value -- shouldn't happen
                        // since we transition to json only after finding it
                    },
                    .in_value => {
                        if (extractAssistantChar(filter, ch)) |decoded| {
                            if (out_len < out.len) {
                                out[out_len] = decoded;
                                out_len += 1;
                            }
                        }
                    },
                    .done => {
                        // Ignore everything after assistant value ends
                    },
                }
            },
        }
    }
    return out[0..out_len];
}

/// Find the byte offset where the assistant string value content starts
/// (after `"assistant"`, `:`, optional whitespace, and opening `"`)
pub fn findAssistantValueStart(text: []const u8) ?usize {
    const key = "\"assistant\"";
    const key_pos = std.mem.indexOf(u8, text, key) orelse return null;
    var i = key_pos + key.len;
    // Skip whitespace and colon
    while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r' or text[i] == '\n' or text[i] == ':')) : (i += 1) {}
    // Expect opening quote
    if (i < text.len and text[i] == '"') {
        return i + 1; // position after the opening quote
    }
    return null;
}

/// Extract a decoded character from inside the assistant JSON string value.
/// Returns null if the character is consumed (escape sequence prefix) or if the string ends.
pub fn extractAssistantChar(filter: *SpinnerState.StreamFilterState, ch: u8) ?u8 {
    if (filter.in_escape) {
        filter.in_escape = false;
        return switch (ch) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            '\\' => '\\',
            '"' => '"',
            '/' => '/',
            else => ch, // unknown escape, pass through
        };
    }
    if (ch == '\\') {
        filter.in_escape = true;
        return null;
    }
    if (ch == '"') {
        // End of assistant value string
        filter.phase = .done;
        return null;
    }
    return ch;
}

/// Heuristic: does the accumulated buffer look like a tool-call JSON object?
/// Matches patterns like {"type":"function",...} or {"name":"shell",...}
fn looksLikeToolCallJson(text: []const u8) bool {
    // Must contain "type":"function" or ("name":".." + "parameters":...)
    if (std.mem.indexOf(u8, text, "\"type\":\"function\"") != null) return true;
    if (std.mem.indexOf(u8, text, "\"type\": \"function\"") != null) return true;
    if (std.mem.indexOf(u8, text, "\"parameters\"") != null and
        std.mem.indexOf(u8, text, "\"name\"") != null) return true;
    if (std.mem.indexOf(u8, text, "\"tool_call\"") != null) return true;
    // Plural form: Qwen / minimax style `{"tool_calls":[{...}]}`. The
    // earlier check only matched `"tool_call"` (without the trailing s)
    // so the plural variant slipped through and reached the user.
    if (std.mem.indexOf(u8, text, "\"tool_calls\"") != null) return true;
    // Empty tool_calls plus a `"control"` continuation object --
    // Qwen emits `{"tool_calls":[],"control":{"continue":true}}`
    // as a "keep going" signal when it wants another round without
    // calling a tool. Treat as protocol bytes; do not surface.
    if (std.mem.indexOf(u8, text, "\"control\"") != null and
        (std.mem.indexOf(u8, text, "\"continue\"") != null or
            std.mem.indexOf(u8, text, "\"tool_calls\"") != null)) return true;
    if (std.mem.indexOf(u8, text, "\"function\":") != null and
        std.mem.indexOf(u8, text, "\"name\"") != null) return true;
    if (std.mem.indexOf(u8, text, "\"name\"") != null and
        std.mem.indexOf(u8, text, "\"args\"") != null) return true;
    return false;
}

/// Sibling heuristic to `looksLikeToolCallJson` but tuned for the
/// mid-stream re-entry path in the passthrough branch. Accepts either
/// a bare JSON object/array at the start of the buffer, or a markdown
/// fence prefix (backtick + optional `json` / `tool_call` tag) that
/// the model uses to wrap the envelope.
fn looksLikeMidStreamEnvelope(peek: []const u8) bool {
    if (peek.len == 0) return false;
    const trimmed = std.mem.trimStart(u8, peek, " \t\r\n");
    if (trimmed.len == 0) return false;

    if (trimmed[0] == '`') {
        // Fence prefix. Commit to skipping when the tag looks like it
        // could introduce a JSON payload (or when a recognizable tool-
        // call signature shows up in the buffered body).
        const after = std.mem.trimStart(u8, trimmed[1..], "`");
        if (std.mem.startsWith(u8, after, "json")) return true;
        if (std.mem.startsWith(u8, after, "tool_call")) return true;
        if (std.mem.startsWith(u8, after, "tool")) return true;
        return looksLikeToolCallJson(peek);
    }

    if (trimmed[0] != '{' and trimmed[0] != '[') return false;
    return looksLikeToolCallJson(peek);
}

/// Return the offset of the first `{` or `[` in `peek`, or null if
/// neither appears. Used to line up the skip-block depth counter with
/// the actual JSON start when a fence prefix precedes the envelope.
fn firstJsonStart(peek: []const u8) ?usize {
    for (peek, 0..) |c, i| {
        if (c == '{' or c == '[') return i;
    }
    return null;
}

/// Advance the skip-block state machine by one character.
/// When the outer object closes, resets mode to .unknown so subsequent
/// text (or another JSON block) can be detected.
fn advanceSkipState(filter: *SpinnerState.StreamFilterState, ch: u8) void {
    if (filter.skip_esc) {
        filter.skip_esc = false;
        return;
    }
    if (filter.skip_in_string) {
        if (ch == '\\') {
            filter.skip_esc = true;
        } else if (ch == '"') {
            filter.skip_in_string = false;
        }
        return;
    }
    switch (ch) {
        '"' => filter.skip_in_string = true,
        '{', '[' => filter.skip_depth +|= 1,
        '}', ']' => {
            if (filter.skip_depth > 0) filter.skip_depth -= 1;
            if (filter.skip_depth == 0) {
                // Block closed -- reset to detect next chunk
                filter.mode = .unknown;
                filter.peek_len = 0;
            }
        },
        else => {},
    }
}

pub fn terminalRows() usize {
    var winsize: std.posix.winsize = .{
        .row = 0,
        .col = 0,
        .xpixel = 0,
        .ypixel = 0,
    };
    const rc = std.posix.system.ioctl(std.Io.File.stdout().handle, std.posix.T.IOCGWINSZ, @intFromPtr(&winsize));
    if (std.posix.errno(rc) == .SUCCESS and winsize.row > 0) {
        return @as(usize, winsize.row);
    }
    return 25;
}

pub fn terminalCols() usize {
    var winsize: std.posix.winsize = .{
        .row = 0,
        .col = 0,
        .xpixel = 0,
        .ypixel = 0,
    };
    const rc = std.posix.system.ioctl(std.Io.File.stdout().handle, std.posix.T.IOCGWINSZ, @intFromPtr(&winsize));
    if (std.posix.errno(rc) == .SUCCESS and winsize.col > 0) {
        return @as(usize, winsize.col);
    }
    return 100;
}

/// What a newline becomes in a one-row preview: a visible return mark, so
/// two taken-back entries read as two entries instead of running together.
pub const PREVIEW_NEWLINE_MARK = " \xe2\x8f\x8e "; // " <U+23CE> "
/// What marks a preview that had to drop something.
pub const PREVIEW_ELLIPSIS = "\xe2\x80\xa6"; // "<U+2026>"

/// Flatten `input` into the ONE terminal row a live preview is allowed to
/// occupy: every line break becomes `PREVIEW_NEWLINE_MARK`, and the result is
/// cut to `max_cols` display columns -- on a codepoint boundary -- with
/// `PREVIEW_ELLIPSIS` appended when anything had to be dropped.
///
/// Both callers write their preview at an ABSOLUTE cursor position
/// (`\x1b[row;colH`) on a row that belongs to something else: the composer's
/// input row under the spinner, and the stream's content row. Neither sets a
/// scroll region, so a literal LF or an over-wide line does not merely look
/// wrong -- it puts the rest of the text on the row below, over the chrome
/// that lives there, once per spinner frame for the rest of the turn. And
/// neither input is safe by construction any more: `queued_input` holds
/// newline-joined text once `takeBackQueuedPromptsLocked` has run, and a
/// stalled stream line is a whole prose paragraph.
pub fn buildOneRowPreview(out: []u8, input: []const u8, max_cols: usize) []const u8 {
    const whole = flattenToOneRow(out, input, max_cols);
    if (!whole.truncated) return out[0..whole.len];
    if (out.len <= PREVIEW_ELLIPSIS.len or max_cols < 2) return out[0..0];
    // Re-flatten with the ellipsis's room reserved rather than walking back
    // over the last piece, which may be several bytes and two columns wide.
    const fitted = flattenToOneRow(out[0 .. out.len - PREVIEW_ELLIPSIS.len], input, max_cols - 1);
    @memcpy(out[fitted.len..][0..PREVIEW_ELLIPSIS.len], PREVIEW_ELLIPSIS);
    return out[0 .. fitted.len + PREVIEW_ELLIPSIS.len];
}

/// `buildOneRowPreview` for text that is being typed: when it is wider than
/// `max_cols`, the END of it is kept, after `PREVIEW_ELLIPSIS`, instead of
/// the start. The composer row shows what is typed during a turn this way,
/// so the key just pressed is always on screen; cutting the end off, as
/// `buildOneRowPreview` does, stopped echoing anything past the width.
pub fn buildOneRowTailPreview(out: []u8, input: []const u8, max_cols: usize) []const u8 {
    const whole = flattenToOneRow(out, input, max_cols);
    if (!whole.truncated) return out[0..whole.len];
    if (out.len <= PREVIEW_ELLIPSIS.len or max_cols < 2) return out[0..0];
    const room = out[PREVIEW_ELLIPSIS.len..];
    // Grow the tail a codepoint at a time from the end while it still fits
    // in the cells left after the ellipsis.
    var from = input.len;
    var at = input.len;
    while (at > 0) {
        at -= 1;
        while (at > 0 and (input[at] & 0xC0) == 0x80) at -= 1;
        if (flattenToOneRow(room, input[at..], max_cols - 1).truncated) break;
        from = at;
    }
    @memcpy(out[0..PREVIEW_ELLIPSIS.len], PREVIEW_ELLIPSIS);
    const tail = flattenToOneRow(room, input[from..], max_cols - 1);
    return out[0 .. PREVIEW_ELLIPSIS.len + tail.len];
}

/// How much of `input` fitted, and whether anything was left over. Both
/// bounds matter: zero-width codepoints (combining marks, variation
/// selectors) consume bytes without consuming columns, so `out` is what stops
/// those and `max_cols` is what stops everything else.
fn flattenToOneRow(out: []u8, input: []const u8, max_cols: usize) struct { len: usize, truncated: bool } {
    var written: usize = 0;
    var cols: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        var piece: []const u8 = undefined;
        var next: usize = undefined;
        if (input[i] == '\n' or input[i] == '\r') {
            piece = PREVIEW_NEWLINE_MARK;
            next = i + 1;
            // A CRLF pair, or a blank line, is one break and not two marks.
            while (next < input.len and (input[next] == '\n' or input[next] == '\r')) next += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch 1;
            next = @min(input.len, i + seq_len);
            piece = input[i..next];
        }
        const w = wcwidth.displayWidth(piece);
        if (cols + w > max_cols or written + piece.len > out.len) {
            return .{ .len = written, .truncated = true };
        }
        @memcpy(out[written..][0..piece.len], piece);
        written += piece.len;
        cols += w;
        i = next;
    }
    return .{ .len = written, .truncated = false };
}

/// Columns the in-turn queued-input preview may use on a `cols`-wide
/// terminal. It starts at column 3 (inside the composer's left border) and
/// leaves the last column clear, and it never grows past
/// `QUEUED_PREVIEW_MAX_COLS` so a wide terminal does not turn the composer
/// row into a wall of pending text.
pub fn queuedPreviewCols(cols: usize) usize {
    return @min(QUEUED_PREVIEW_MAX_COLS, cols -| 4);
}

const QUEUED_PREVIEW_MAX_COLS: usize = 80;

pub const TAB_WIDTH: usize = 4;

pub fn sanitizeText(input: []const u8, out: []u8) []const u8 {
    return sanitizeTextInternal(input, out, false, false);
}

pub fn sanitizePromptText(input: []const u8, out: []u8) []const u8 {
    var tmp: [16 * 1024]u8 = undefined;
    const clean = sanitizeTextInternal(input, tmp[0..], true, true);
    return normalizeFileUriTokens(clean, out);
}

/// `sanitizePromptText` with no length ceiling.
///
/// The fixed-buffer form above silently truncates at 16 KiB -- both its own
/// `tmp` and whatever `out` the caller supplied -- because `sanitizeTextInternal`
/// and `normalizeFileUriTokens` both stop when the output is full. For the hint
/// lines and labels that is fine, and for the prompt the user is about to SEND
/// it is not: a large pasted log would be cut off with nothing said. The
/// submit path uses this variant so what the model gets is what the user
/// typed.
///
/// Sizing is exact rather than guessed: `sanitizeTextInternal` only ever drops
/// bytes or expands one tab into `TAB_WIDTH` spaces, and
/// `normalizeFileUriTokens` only ever drops bytes (a percent escape shrinks
/// three bytes to one).
pub fn sanitizePromptTextAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const tmp = try allocator.alloc(u8, input.len * TAB_WIDTH + 1);
    defer allocator.free(tmp);
    const clean = sanitizeTextInternal(input, tmp, true, true);

    const scratch = try allocator.alloc(u8, clean.len + 1);
    defer allocator.free(scratch);
    const normalized = normalizeFileUriTokens(clean, scratch);

    return allocator.dupe(u8, normalized);
}

pub fn sanitizeTextInternal(input: []const u8, out: []u8, keep_newlines: bool, trim_edges: bool) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < input.len and o < out.len) : (i += 1) {
        const ch = input[i];

        if (ch == 0x1b) {
            if (i + 1 < input.len and input[i + 1] == '[') {
                i += 2;
                while (i < input.len) : (i += 1) {
                    const c = input[i];
                    if (c >= 0x40 and c <= 0x7E) break;
                }
            }
            continue;
        }

        if (keep_newlines and (ch == '\n' or ch == '\r')) {
            if (ch == '\r' and i + 1 < input.len and input[i + 1] == '\n') continue;
            out[o] = '\n';
            o += 1;
            continue;
        }

        if (ch == '\t') {
            var tab_i: usize = 0;
            while (tab_i < TAB_WIDTH and o < out.len) : (tab_i += 1) {
                out[o] = ' ';
                o += 1;
            }
            continue;
        }

        if (ch < 0x20 or ch == 0x7f) {
            continue;
        }

        out[o] = ch;
        o += 1;
    }

    if (trim_edges) return std.mem.trim(u8, out[0..o], " \t\r\n");
    return out[0..o];
}

pub fn normalizeFileUriTokens(input: []const u8, out: []u8) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < input.len and o < out.len) {
        if (std.mem.startsWith(u8, input[i..], "file://")) {
            var j = i;
            while (j < input.len and !std.ascii.isWhitespace(input[j])) : (j += 1) {}
            o += decodeFileUri(input[i..j], out[o..]);
            i = j;
            continue;
        }

        out[o] = input[i];
        o += 1;
        i += 1;
    }
    return std.mem.trim(u8, out[0..o], " \t\r\n");
}

pub fn decodeFileUri(uri: []const u8, out: []u8) usize {
    if (!std.mem.startsWith(u8, uri, "file://")) return 0;

    var path = uri["file://".len..];
    if (std.mem.startsWith(u8, path, "localhost/")) {
        path = path["localhost".len..];
    }

    var o: usize = 0;
    var i: usize = 0;
    while (i < path.len and o < out.len) : (i += 1) {
        if (path[i] == '%' and i + 2 < path.len) {
            if (hexNibble(path[i + 1])) |hi| {
                if (hexNibble(path[i + 2])) |lo| {
                    out[o] = @as(u8, @intCast((@as(u16, hi) << 4) | lo));
                    o += 1;
                    i += 2;
                    continue;
                }
            }
        }
        out[o] = if (path[i] == '+') ' ' else path[i];
        o += 1;
    }
    return o;
}

pub fn hexNibble(ch: u8) ?u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'a' and ch <= 'f') return 10 + (ch - 'a');
    if (ch >= 'A' and ch <= 'F') return 10 + (ch - 'A');
    return null;
}

const testing = std.testing;

// Bench tui `ctrl-o-toggles-the-transcript-and-returns`: Ctrl+O appends the
// expanded tool detail and a second press has to take back exactly what it
// appended -- no more, and nothing that was there before.
test "removeSpan drops only the block it names" {
    const allocator = std.testing.allocator;
    var t = UiTranscript.init(allocator, 0);
    defer t.deinit(allocator);

    try t.appendLine(allocator, "kept one");
    try t.appendLine(allocator, "kept two");
    const start = t.end();
    try t.appendLine(allocator, "detail a");
    try t.appendLine(allocator, "detail b");
    try t.appendLine(allocator, "detail c");

    var span: LineSpan = .{ .start = start, .end = t.end() };
    try std.testing.expectEqual(@as(usize, 3), t.removeSpan(allocator, &span));
    try std.testing.expect(span.isEmpty());
    try std.testing.expectEqual(@as(usize, 2), t.lines.items.len);
    try std.testing.expectEqualStrings("kept one", t.lines.items[0]);
    try std.testing.expectEqualStrings("kept two", t.lines.items[1]);
}

// The Ctrl+O accounting used to measure the block it appended as
// `lines.items.len` after minus before. A FULL transcript evicts one line
// from the front for every line appended, so that difference is a flat zero:
// the second press collapsed nothing and appended a second copy of the whole
// detail store instead, pushing the real transcript out the front.
test "a detail block appended to a full transcript is taken back exactly" {
    const allocator = std.testing.allocator;
    var t = UiTranscript.init(allocator, 4);
    defer t.deinit(allocator);

    try t.appendLine(allocator, "turn one");
    try t.appendLine(allocator, "turn two");
    try t.appendLine(allocator, "turn three");
    try t.appendLine(allocator, "turn four");

    const start = t.end();
    try t.appendLine(allocator, "detail a");
    try t.appendLine(allocator, "detail b");
    var span: LineSpan = .{ .start = start, .end = t.end() };
    // The transcript was already at its cap, so the append freed nothing up:
    // the two detail lines are there and two turns were evicted for them.
    try std.testing.expectEqual(@as(usize, 4), t.lines.items.len);

    try std.testing.expectEqual(@as(usize, 2), t.removeSpan(allocator, &span));
    for (t.lines.items) |line| {
        try std.testing.expect(std.mem.indexOf(u8, line, "detail ") == null);
    }
    try std.testing.expectEqualStrings("turn three", t.lines.items[0]);
    try std.testing.expectEqualStrings("turn four", t.lines.items[1]);
}

// Eviction can take part of the block, or all of it, before the second press
// arrives. What is gone is not removed twice, and the lines that outlived it
// are left alone.
test "removeSpan survives the block itself being partly evicted" {
    const allocator = std.testing.allocator;
    var t = UiTranscript.init(allocator, 3);
    defer t.deinit(allocator);

    const start = t.end();
    try t.appendLine(allocator, "detail a");
    try t.appendLine(allocator, "detail b");
    var span: LineSpan = .{ .start = start, .end = t.end() };
    try t.appendLine(allocator, "turn after one");
    try t.appendLine(allocator, "turn after two");

    // "detail a" was evicted to make room; only "detail b" is left of the
    // block, and the two later lines must survive.
    try std.testing.expectEqual(@as(usize, 1), t.removeSpan(allocator, &span));
    try std.testing.expectEqual(@as(usize, 2), t.lines.items.len);
    try std.testing.expectEqualStrings("turn after one", t.lines.items[0]);
    try std.testing.expectEqualStrings("turn after two", t.lines.items[1]);

    // Asking again removes nothing rather than eating the survivors: the
    // span was consumed by the call that removed it.
    try std.testing.expectEqual(@as(usize, 0), t.removeSpan(allocator, &span));
    try std.testing.expectEqual(@as(usize, 2), t.lines.items.len);
}

test "removeSpan on a span from before a clear removes nothing" {
    const allocator = std.testing.allocator;
    var t = UiTranscript.init(allocator, 0);
    defer t.deinit(allocator);

    const start = t.end();
    try t.appendLine(allocator, "detail a");
    var span: LineSpan = .{ .start = start, .end = t.end() };
    t.clear(allocator);
    try t.appendLine(allocator, "fresh session line");

    try std.testing.expectEqual(@as(usize, 0), t.removeSpan(allocator, &span));
    try std.testing.expectEqual(@as(usize, 1), t.lines.items.len);
    try std.testing.expectEqualStrings("fresh session line", t.lines.items[0]);
}

test "deriveThinkingTopicTitle maps common progress text" {
    var out: [96]u8 = undefined;
    const topic = deriveThinkingTopicTitle("calling model deepseek/deepseek-chat", &out);
    try testing.expectEqualStrings("Calling Model", topic);
}

test "the indicator is one mint glyph, a plain phrase and a muted time with the interrupt hint" {
    var out: [512]u8 = undefined;
    const row = buildIndicatorRow(&out, 100, .{
        .glyph = "\xe2\x9c\xb6",
        .phrase = "Working\xe2\x80\xa6",
        .elapsed_ms = 12_400,
    }, .dark, true);
    try testing.expectEqualStrings(
        "\x1b[38;2;95;212;160m\xe2\x9c\xb6\x1b[0m Working\xe2\x80\xa6 \x1b[2m(12s \xc2\xb7 esc to interrupt)\x1b[0m",
        row,
    );
    // The mint is the theme's accent role, not a colour of its own.
    try testing.expect(std.mem.startsWith(u8, row, ui_theme.ansi(.dark, .brand_accent)));
}

test "the indicator without colour is the same text with no escapes" {
    var out: [512]u8 = undefined;
    const row = buildIndicatorRow(&out, 100, .{
        .glyph = "\xc2\xb7",
        .phrase = "Reading calc.py\xe2\x80\xa6",
        .elapsed_ms = 75_000,
        .queued = 2,
    }, .dark, false);
    try testing.expectEqualStrings("\xc2\xb7 Reading calc.py\xe2\x80\xa6 (1m 15s \xc2\xb7 2 queued \xc2\xb7 esc to interrupt)", row);
}

test "a narrow indicator drops the detail first, then the hint, and never reaches the last column" {
    var out: [512]u8 = undefined;
    const parts: IndicatorRow = .{
        .glyph = "*",
        .phrase = "Waiting for the API\xe2\x80\xa6",
        .detail = "next try in 3s \xc2\xb7 attempt 2",
        .elapsed_ms = 4_000,
        .queued = 1,
    };
    const wide = buildIndicatorRow(&out, 120, parts, .dark, false);
    try testing.expect(std.mem.find(u8, wide, "attempt 2") != null);

    var out2: [512]u8 = undefined;
    const mid = buildIndicatorRow(&out2, 50, parts, .dark, false);
    try testing.expect(std.mem.find(u8, mid, "attempt 2") == null);
    try testing.expect(std.mem.find(u8, mid, "esc to interrupt") != null);
    try testing.expect(wcwidth.displayWidth(mid) <= 49);

    var out3: [512]u8 = undefined;
    const narrow = buildIndicatorRow(&out3, 30, parts, .dark, false);
    try testing.expect(std.mem.find(u8, narrow, "esc to interrupt") == null);
    try testing.expect(std.mem.find(u8, narrow, "(4s)") != null);
    try testing.expect(wcwidth.displayWidth(narrow) <= 29);

    var out4: [512]u8 = undefined;
    const tiny = buildIndicatorRow(&out4, 12, parts, .dark, false);
    try testing.expect(wcwidth.displayWidth(tiny) <= 11);
}

test "the indicator phrase names what is happening and never a model" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("Working\xe2\x80\xa6", indicatorPhrase("calling model anthropic/claude-sonnet-4-5-20250929", &buf).text);
    try testing.expectEqualStrings("Working\xe2\x80\xa6", indicatorPhrase("capturing user request", &buf).text);
    try testing.expectEqualStrings("Saving the session\xe2\x80\xa6", indicatorPhrase("saving session state", &buf).text);
    try testing.expectEqualStrings("Working\xe2\x80\xa6", indicatorPhrase("working", &buf).text);
    try testing.expectEqualStrings("Reading calc.py\xe2\x80\xa6", indicatorPhrase("running tool Read: read /tmp/work/src/calc.py", &buf).text);
    try testing.expectEqualStrings("Reading\xe2\x80\xa6", indicatorPhrase("running tool Read: read file", &buf).text);
    try testing.expectEqualStrings("Editing main.zig\xe2\x80\xa6", indicatorPhrase("running tool Edit: edit src/main.zig", &buf).text);
    try testing.expectEqualStrings("Writing notes.md\xe2\x80\xa6", indicatorPhrase("running tool Write: write notes.md", &buf).text);
    try testing.expectEqualStrings("Running Bash\xe2\x80\xa6", indicatorPhrase("running tool Bash: read the log -- cat log.txt", &buf).text);
    try testing.expectEqualStrings("Searching\xe2\x80\xa6", indicatorPhrase("running tool Grep: grep TODO", &buf).text);
    try testing.expectEqualStrings("Fetching example.com\xe2\x80\xa6", indicatorPhrase("running tool WebFetch: fetch https://example.com/a?b", &buf).text);
    try testing.expectEqualStrings("Running 3 tools\xe2\x80\xa6", indicatorPhrase("running 3 read-only tools in parallel", &buf).text);
    try testing.expectEqualStrings("Switching to the fallback model\xe2\x80\xa6", indicatorPhrase("model a overloaded after 3 attempts; switching to fallback b", &buf).text);
}

test "a provider retry line becomes a wait with its countdown in the detail" {
    var status_buf: [96]u8 = undefined;
    const status = http_common.formatRetryStatus(&status_buf, 3_000, 2);
    var buf: [128]u8 = undefined;
    const phrase = indicatorPhrase(status, &buf);
    try testing.expectEqualStrings("Waiting for the API\xe2\x80\xa6", phrase.text);
    try testing.expect(std.mem.find(u8, phrase.detail, "attempt 2") != null);
    try testing.expect(std.mem.find(u8, phrase.detail, "esc to interrupt") == null);
    try testing.expect(std.mem.find(u8, phrase.detail, "Waiting") == null);
}

test "elapsed time reads seconds, then minutes, then hours" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0s", formatElapsed(&buf, 400));
    try testing.expectEqualStrings("59s", formatElapsed(&buf, 59_999));
    try testing.expectEqualStrings("1m 0s", formatElapsed(&buf, 60_000));
    try testing.expectEqualStrings("2h 5m", formatElapsed(&buf, (2 * 3600 + 5 * 60 + 7) * 1000));
}

test "the queued hint counts messages and says how to get them back" {
    var buf: [96]u8 = undefined;
    try testing.expectEqualStrings("1 message queued \xc2\xb7 \xe2\x86\x91 to edit", queuedMessagesHint(&buf, 1));
    try testing.expectEqualStrings("3 messages queued \xc2\xb7 \xe2\x86\x91 to edit", queuedMessagesHint(&buf, 3));
}

test "the indicator sits on the row of air above the composer the renderer draws" {
    // Brand chrome on 40 rows: rule 37, input 38, rule 39, status line 40.
    try testing.expectEqual(@as(usize, 37), composerTopRowFor(40, 0, false));
    try testing.expectEqual(@as(usize, 36), indicatorRowFor(composerTopRowFor(40, 0, false)));
    // A bottom margin lifts all of it.
    try testing.expectEqual(@as(usize, 35), composerTopRowFor(40, 2, false));
    // The legacy footer keeps its gutters and its own status row.
    try testing.expectEqual(@as(usize, 34), composerTopRowFor(40, 0, true));
    // Never row 0.
    try testing.expectEqual(@as(usize, 1), indicatorRowFor(composerTopRowFor(3, 0, false)));
}

test "while a turn runs the cursor is left in the composer, after what was typed ahead" {
    var state: SpinnerState = .{};
    state.use_fullscreen = true;
    state.styled = false;
    const typed = "fix the l\xc3\xa9xer";
    @memcpy(state.queued_input[0..typed.len], typed);
    state.queued_input_len = typed.len;

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeIndicatorLocked(&state, &w);
    const seq = w.buffered();

    const input_row = composerTopRowFor(terminalRows(), state.bottom_margin, state.legacy_chrome) + 1;
    var want_buf: [64]u8 = undefined;
    // Column 3 is where the text starts; 13 cells of it ("é" is one cell).
    const want = try std.fmt.bufPrint(&want_buf, "\x1b[{d};{d}H" ++ CURSOR_SHOW, .{ input_row, 3 + 13 });
    try testing.expect(std.mem.endsWith(u8, seq, want));
    // Hidden while the paint passes the indicator row, so it never shows there.
    try testing.expect(std.mem.startsWith(u8, seq, CURSOR_HIDE));
    // No save/restore: that put it back wherever the frame had left it, the
    // end of the status line.
    try testing.expect(std.mem.find(u8, seq, "\x1b8") == null);
    try testing.expect(state.input_row_painted);
}

test "with nothing typed the cursor waits at the start of the composer's input row" {
    var state: SpinnerState = .{};
    state.use_fullscreen = true;
    state.styled = false;
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeIndicatorLocked(&state, &w);
    const input_row = composerTopRowFor(terminalRows(), state.bottom_margin, state.legacy_chrome) + 1;
    var want_buf: [64]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "\x1b[{d};3H" ++ CURSOR_SHOW, .{input_row});
    try testing.expect(std.mem.endsWith(u8, w.buffered(), want));
    try testing.expectEqual(@as(usize, 3), composerCursorCol(""));
}

test "inline mode's indicator stays on the current line and leaves the cursor alone" {
    var state: SpinnerState = .{};
    state.use_fullscreen = false;
    state.styled = false;
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeIndicatorLocked(&state, &w);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "\r"));
    try testing.expect(std.mem.find(u8, w.buffered(), CURSOR_SHOW) == null);
}

test "sanitizePromptText keeps multiline content" {
    var out: [128]u8 = undefined;
    const clean = sanitizePromptText("first line\nsecond line", out[0..]);
    try testing.expect(std.mem.indexOf(u8, clean, "\n") != null);
    try testing.expect(std.mem.indexOf(u8, clean, "first line") != null);
    try testing.expect(std.mem.indexOf(u8, clean, "second line") != null);
}

test "sanitizePromptText decodes file uri tokens" {
    var out: [256]u8 = undefined;
    const clean = sanitizePromptText("image file:///Users/example/Pictures/Shot%201.png", out[0..]);
    try testing.expect(std.mem.indexOf(u8, clean, "/Users/example/Pictures/Shot 1.png") != null);
}

test "normalizeSummary strips ANSI CSI and OSC sequences" {
    var out: [80]u8 = undefined;
    const clean = normalizeSummary("read \x1b[31mred\x1b[0m /tmp/file\x1b]0;PWNED\x07", &out);
    try testing.expect(std.mem.indexOf(u8, clean, "\x1b") == null);
    try testing.expect(std.mem.indexOf(u8, clean, "read red /tmp/file") != null);
}

test "normalizeSummary drops lone control bytes but keeps tab" {
    var out: [80]u8 = undefined;
    const clean = normalizeSummary("tool\x01name\tdetail", &out);
    try testing.expectEqualStrings("toolname\tdetail", clean);
}

test "actionPrefix strips trailing pipe-separated numbers and timers" {
    try testing.expectEqualStrings(
        "calling model openai-compatible/kimi-k2.5",
        actionPrefix("calling model openai-compatible/kimi-k2.5 | 9 tools | 47.5s"),
    );
    // No pipe -> whole string
    try testing.expectEqualStrings(
        "running tool mcp_invoke: executing",
        actionPrefix("running tool mcp_invoke: executing"),
    );
    try testing.expectEqualStrings(
        "gathering context (round 4)",
        actionPrefix("gathering context (round 4)"),
    );
}

test "SpinnerState.update dedupes progressive timing ticks into a single slot" {
    var state = SpinnerState{};
    // Three "calling model" ticks with different timings should collapse
    // into a single slot holding the latest text.
    state.update("calling model openai-compatible/kimi-k2.5 | 9 tools | 47.5s");
    state.update("calling model openai-compatible/kimi-k2.5 | 9 tools | 65.2s");
    state.update("calling model openai-compatible/kimi-k2.5 | 9 tools | 88.1s");
    try testing.expectEqual(@as(usize, 1), state.summary_count);
    // The stored text should be the most recent one.
    const stored_len: usize = state.summary_lens[0];
    const stored = state.summary_items[0][0..stored_len];
    try testing.expect(std.mem.indexOf(u8, stored, "88.1s") != null);
}

test "SpinnerState.update keeps distinct actions as separate slots" {
    var state = SpinnerState{};
    state.update("gathering context (round 1)");
    state.update("calling model openai-compatible/kimi-k2.5 | 9 tools | 4.0s");
    state.update("saving state");
    try testing.expectEqual(@as(usize, 3), state.summary_count);
}

test "SpinnerState.update merges interleaved progressive updates" {
    var state = SpinnerState{};
    state.update("gathering context (round 1)");
    state.update("calling model openai-compatible/kimi-k2.5 | 9 tools | 4.0s");
    state.update("calling model openai-compatible/kimi-k2.5 | 9 tools | 12.5s");
    state.update("saving state");
    state.update("calling model openai-compatible/kimi-k2.5 | 9 tools | 33.8s");
    // The three "calling model" ticks collapse into ONE slot (updated in place).
    // Slots should end up: gathering context, calling model (at 33.8s), saving state.
    try testing.expectEqual(@as(usize, 3), state.summary_count);
    const calling_len: usize = state.summary_lens[1];
    const calling = state.summary_items[1][0..calling_len];
    try testing.expect(std.mem.indexOf(u8, calling, "33.8s") != null);
}

test "SPINNER_VERBS contains colourful fallbacks" {
    try testing.expect(SPINNER_VERBS.len > 100);
    // Spot-check a few entries to catch accidental truncation.
    var has_thinking = false;
    var has_actioning = false;
    var has_perambulating = false;
    for (SPINNER_VERBS) |v| {
        if (std.mem.eql(u8, v, "Thinking")) has_thinking = true;
        if (std.mem.eql(u8, v, "Actioning")) has_actioning = true;
        if (std.mem.eql(u8, v, "Perambulating")) has_perambulating = true;
    }
    try testing.expect(has_thinking);
    try testing.expect(has_actioning);
    try testing.expect(has_perambulating);
}

test "getSpinnerVerb is deterministic per seed and varies between seeds" {
    const a1 = getSpinnerVerb(12345);
    const a2 = getSpinnerVerb(12345);
    try testing.expectEqualStrings(a1, a2);

    // Different seeds should usually produce different verbs. Try a
    // few and assert at least one differs.
    var differs = false;
    var seed: i128 = 1;
    while (seed < 10) : (seed += 1) {
        if (!std.mem.eql(u8, getSpinnerVerb(seed), a1)) {
            differs = true;
            break;
        }
    }
    try testing.expect(differs);
}

test "deriveThinkingTopicTitleWithSeed uses colourful verb for empty summary" {
    var out: [96]u8 = undefined;
    const verb = deriveThinkingTopicTitleWithSeed("", 42, &out);
    // Should not be the structural default "Thinking" fallback path
    // when a non-zero seed is supplied.
    try testing.expect(verb.len > 0);
    // Should be one of the SPINNER_VERBS.
    var found = false;
    for (SPINNER_VERBS) |v| {
        if (std.mem.eql(u8, v, verb)) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "getTurnCompletionVerb is deterministic and in the completion list" {
    const seed: i128 = 98765;
    const a = getTurnCompletionVerb(seed);
    const b = getTurnCompletionVerb(seed);
    try testing.expectEqualStrings(a, b);
    var found = false;
    for (TURN_COMPLETION_VERBS) |v| {
        if (std.mem.eql(u8, v, a)) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "getTurnCompletionVerb zero seed returns stable Worked" {
    try testing.expectEqualStrings("Worked", getTurnCompletionVerb(0));
}

test "retryStatusCallback routes a provider retry-status line into the spinner's latest text" {
    var state: SpinnerState = .{};
    const cb = state.retryStatusCallback();
    var status_buf: [96]u8 = undefined;
    cb.on_retry(cb.ctx, http_common.formatRetryStatus(&status_buf, 4_000, 3));

    state.mutex.lock(rt.io) catch {};
    const latest = state.latest[0..state.latest_len];
    state.mutex.unlock(rt.io);
    try testing.expect(std.mem.indexOf(u8, latest, "attempt 3") != null);
    try testing.expect(std.mem.indexOf(u8, latest, "esc to interrupt") != null);
}

test "prompt queue enqueues the buffered input as a new slot" {
    var state: SpinnerState = .{};
    // Simulate the user typing "first prompt" during thinking.
    const first = "first prompt";
    @memcpy(state.queued_input[0..first.len], first);
    state.queued_input_len = first.len;
    state.mutex.lock(rt.io) catch {};
    const pushed = state.enqueuePromptFromBufferLocked();
    state.mutex.unlock(rt.io);
    try testing.expect(pushed);
    try testing.expectEqual(@as(usize, 1), state.queuedPromptCount());
    // Buffer is cleared so the user can start typing another prompt.
    try testing.expectEqual(@as(usize, 0), state.queued_input_len);
}

test "prompt queue supports multiple FIFO slots" {
    var state: SpinnerState = .{};
    const prompts = [_][]const u8{ "first", "second", "third" };
    for (prompts) |p| {
        @memcpy(state.queued_input[0..p.len], p);
        state.queued_input_len = p.len;
        state.mutex.lock(rt.io) catch {};
        const pushed = state.enqueuePromptFromBufferLocked();
        state.mutex.unlock(rt.io);
        try testing.expect(pushed);
    }
    try testing.expectEqual(@as(usize, 3), state.queuedPromptCount());

    // Dequeue FIFO order.
    const a = (try state.dequeuePromptOwned(testing.allocator)).?;
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("first", a);

    const b = (try state.dequeuePromptOwned(testing.allocator)).?;
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("second", b);

    const c = (try state.dequeuePromptOwned(testing.allocator)).?;
    defer testing.allocator.free(c);
    try testing.expectEqualStrings("third", c);

    // Queue is drained.
    try testing.expect((try state.dequeuePromptOwned(testing.allocator)) == null);
    try testing.expectEqual(@as(usize, 0), state.queuedPromptCount());
}

// bench-r26 `up-takes-back-a-queued-message-so-it-is-never-sent`: "Press `Up`
// from the first line of the input box to take back the queued messages and
// commands. Claude Code removes them from the queue and puts them in the input
// box ... Edit the text and press `Enter` to queue it again as one entry, or
// clear the input box to drop it."  (code.claude.com/docs/en/interactive-mode)
test "Up takes every queued prompt back into the input box as one entry" {
    var state: SpinnerState = .{};
    for ([_][]const u8{ "first", "second" }) |p| {
        @memcpy(state.queued_input[0..p.len], p);
        state.queued_input_len = p.len;
        state.mutex.lock(rt.io) catch {};
        try testing.expect(state.enqueuePromptFromBufferLocked());
        state.mutex.unlock(rt.io);
    }
    try testing.expectEqual(@as(usize, 2), state.queuedPromptCount());

    state.mutex.lock(rt.io) catch {};
    const took_back = state.takeBackQueuedPromptsLocked();
    state.mutex.unlock(rt.io);

    try testing.expect(took_back);
    // Removed from the queue...
    try testing.expectEqual(@as(usize, 0), state.queuedPromptCount());
    try testing.expect((try state.dequeuePromptOwned(testing.allocator)) == null);
    // ...and put in the input box, as ONE entry.
    try testing.expectEqualStrings("first\nsecond", state.queued_input[0..state.queued_input_len]);
}

test "a take-back keeps a draft already in the input box" {
    var state: SpinnerState = .{};
    const queued = "queued line";
    @memcpy(state.queued_input[0..queued.len], queued);
    state.queued_input_len = queued.len;
    state.mutex.lock(rt.io) catch {};
    try testing.expect(state.enqueuePromptFromBufferLocked());
    state.mutex.unlock(rt.io);

    // The user started typing something new on top of the queued entry.
    const draft = "half typed";
    @memcpy(state.queued_input[0..draft.len], draft);
    state.queued_input_len = draft.len;

    state.mutex.lock(rt.io) catch {};
    try testing.expect(state.takeBackQueuedPromptsLocked());
    state.mutex.unlock(rt.io);

    // The taken-back entry comes first (it was typed first) and the draft
    // survives: a take-back must never destroy work.
    try testing.expectEqualStrings(
        "queued line\nhalf typed",
        state.queued_input[0..state.queued_input_len],
    );
}

test "a take-back with nothing queued leaves Up free to mean scroll" {
    var state: SpinnerState = .{};
    const draft = "untouched";
    @memcpy(state.queued_input[0..draft.len], draft);
    state.queued_input_len = draft.len;

    state.mutex.lock(rt.io) catch {};
    const took_back = state.takeBackQueuedPromptsLocked();
    state.mutex.unlock(rt.io);

    try testing.expect(!took_back);
    try testing.expectEqualStrings("untouched", state.queued_input[0..state.queued_input_len]);
}

// bench-r26 fix-up. `takeBackQueuedPromptsLocked` broke the invariant the
// in-turn previews were relying on: `queued_input` used to be newline-free by
// construction (Enter enqueues, and only bytes >= 0x20 are appended), and a
// take-back of two entries -- or one entry plus a half-typed draft -- now puts
// a literal LF in it. Both previews that show such text are written at an
// ABSOLUTE cursor position on a row that belongs to something else (the
// composer's input row, the stream's content row), so an LF moves the cursor
// one row down and the rest of the preview overwrites the chrome there, with
// the trailing `\x1b[K` erasing what was left of it -- once per spinner frame
// for the rest of the turn. An over-wide line does the same by wrapping.
test "a one-row preview turns a newline into a visible mark, never an LF" {
    var buf: [128]u8 = undefined;
    const preview = buildOneRowPreview(&buf, "first entry\nsecond entry", 80);
    try testing.expect(std.mem.findScalar(u8, preview, '\n') == null);
    try testing.expect(std.mem.findScalar(u8, preview, '\r') == null);
    try testing.expectEqualStrings("first entry \xe2\x8f\x8e second entry", preview);
}

test "a one-row preview treats CRLF and a blank line as one break" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("a \xe2\x8f\x8e b", buildOneRowPreview(&buf, "a\r\nb", 80));
    try testing.expectEqualStrings("a \xe2\x8f\x8e b", buildOneRowPreview(&buf, "a\n\n\nb", 80));
}

test "a one-row preview is cut to the width it is given" {
    var buf: [256]u8 = undefined;
    const long: [200]u8 = @splat('x');
    const preview = buildOneRowPreview(&buf, &long, 20);
    try testing.expectEqual(@as(usize, 20), wcwidth.displayWidth(preview));
    try testing.expect(std.mem.endsWith(u8, preview, PREVIEW_ELLIPSIS));
    // Nothing is added when it already fits.
    try testing.expectEqualStrings("short", buildOneRowPreview(&buf, "short", 20));
    // A degenerate width yields nothing rather than one stray byte.
    try testing.expectEqualStrings("", buildOneRowPreview(&buf, &long, 0));
}

test "a typed-ahead preview wider than the row keeps its end, where the newest key is" {
    var buf: [256]u8 = undefined;
    const typed = "the first words scroll away " ++ "and the last ones stay";
    const preview = buildOneRowTailPreview(&buf, typed, 20);
    try testing.expectEqualStrings(PREVIEW_ELLIPSIS ++ "and the last ones stay"[3..], preview);
    try testing.expectEqual(@as(usize, 20), wcwidth.displayWidth(preview));
    // Text that fits is shown whole, as `buildOneRowPreview` shows it.
    try testing.expectEqualStrings("short", buildOneRowTailPreview(&buf, "short", 20));
    // A multibyte tail is cut on a codepoint boundary, and a newline is a mark.
    const wide = buildOneRowTailPreview(&buf, "\u{4e2d}\u{4e2d}\u{4e2d}\u{4e2d}", 6);
    try testing.expect(std.unicode.utf8ValidateSlice(wide));
    try testing.expectEqualStrings(PREVIEW_ELLIPSIS ++ "\u{4e2d}\u{4e2d}", wide);
    try testing.expect(std.mem.findScalar(u8, buildOneRowTailPreview(&buf, "one\ntwo three four", 10), '\n') == null);
    try testing.expectEqualStrings("", buildOneRowTailPreview(&buf, typed, 1));
}

test "a long typed-ahead draft shows its end on the composer row, with the cursor after it" {
    var state: SpinnerState = .{};
    state.use_fullscreen = true;
    state.styled = false;
    // Longer than the row and than the indicator's copy of the draft.
    var typed: [600]u8 = undefined;
    for (&typed, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    @memcpy(state.queued_input[0..typed.len], &typed);
    state.queued_input_len = typed.len;

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeIndicatorLocked(&state, &w);
    const seq = w.buffered();

    const cols = queuedPreviewCols(terminalCols());
    if (cols < 2) return error.SkipZigTest;
    var want_buf: [384]u8 = undefined;
    const want_text = try std.fmt.bufPrint(&want_buf, PREVIEW_ELLIPSIS ++ "{s}\x1b[", .{typed[typed.len - (cols - 1) ..]});
    try testing.expect(std.mem.find(u8, seq, want_text) != null);
    const input_row = composerTopRowFor(terminalRows(), state.bottom_margin, state.legacy_chrome) + 1;
    var cursor_buf: [64]u8 = undefined;
    const want_cursor = try std.fmt.bufPrint(&cursor_buf, "\x1b[{d};{d}H" ++ CURSOR_SHOW, .{ input_row, 3 + cols });
    try testing.expect(std.mem.endsWith(u8, seq, want_cursor));
}

test "the queued preview's width leaves the composer's border and last column alone" {
    // Column 3 is where it starts, and the last column stays clear.
    try testing.expectEqual(@as(usize, 80), queuedPreviewCols(200));
    try testing.expectEqual(@as(usize, 36), queuedPreviewCols(40));
    // A terminal too narrow to hold anything asks for nothing.
    try testing.expectEqual(@as(usize, 0), queuedPreviewCols(4));
    try testing.expectEqual(@as(usize, 0), queuedPreviewCols(0));
}

test "a one-row preview never splits a multibyte codepoint" {
    var buf: [64]u8 = undefined;
    // Three double-width CJK codepoints into a four-cell row: one fits, and
    // the cut must land on a codepoint boundary.
    const preview = buildOneRowPreview(&buf, "\u{4e2d}\u{4e2d}\u{4e2d}", 4);
    try testing.expect(std.unicode.utf8ValidateSlice(preview));
    try testing.expect(wcwidth.displayWidth(preview) <= 4);
    try testing.expect(std.mem.endsWith(u8, preview, PREVIEW_ELLIPSIS));
}

// The same broken invariant also reached Ctrl+U, whose comment claimed the
// buffer could not contain a newline. "`Ctrl+U` | Delete from cursor to line
// start" (code.claude.com/docs/en/interactive-mode): with the cursor at the
// end of an append-only buffer that is everything after the last newline.
test "Ctrl+U deletes to the start of the line, and always reaches an empty box" {
    var state: SpinnerState = .{};
    const text = "first\nsecond";
    @memcpy(state.queued_input[0..text.len], text);
    state.queued_input_len = text.len;

    state.mutex.lock(rt.io) catch {};
    state.deleteToLineStartLocked();
    state.mutex.unlock(rt.io);
    try testing.expectEqualStrings("first\n", state.queued_input[0..state.queued_input_len]);

    // The box now ends on a bare separator, so this press takes that too --
    // otherwise "clear the input box to drop it" would never terminate.
    state.mutex.lock(rt.io) catch {};
    state.deleteToLineStartLocked();
    state.mutex.unlock(rt.io);
    try testing.expectEqualStrings("first", state.queued_input[0..state.queued_input_len]);

    state.mutex.lock(rt.io) catch {};
    state.deleteToLineStartLocked();
    state.mutex.unlock(rt.io);
    try testing.expectEqual(@as(usize, 0), state.queued_input_len);
}

test "Ctrl+U clears a single-line draft in one press" {
    var state: SpinnerState = .{};
    const text = "a queued line taken back";
    @memcpy(state.queued_input[0..text.len], text);
    state.queued_input_len = text.len;

    state.mutex.lock(rt.io) catch {};
    state.deleteToLineStartLocked();
    state.mutex.unlock(rt.io);

    try testing.expectEqual(@as(usize, 0), state.queued_input_len);
}

test "prompt queue enqueue returns false when buffer is empty" {
    var state: SpinnerState = .{};
    state.mutex.lock(rt.io) catch {};
    const pushed = state.enqueuePromptFromBufferLocked();
    state.mutex.unlock(rt.io);
    try testing.expect(!pushed);
    try testing.expectEqual(@as(usize, 0), state.queuedPromptCount());
}

test "prompt queue enqueue returns false when queue is full" {
    var state: SpinnerState = .{};
    // Fill every slot.
    var i: usize = 0;
    while (i < SpinnerState.MAX_QUEUED_PROMPTS) : (i += 1) {
        const body = "filler";
        @memcpy(state.queued_input[0..body.len], body);
        state.queued_input_len = body.len;
        state.mutex.lock(rt.io) catch {};
        const ok = state.enqueuePromptFromBufferLocked();
        state.mutex.unlock(rt.io);
        try testing.expect(ok);
    }
    try testing.expectEqual(SpinnerState.MAX_QUEUED_PROMPTS, state.queuedPromptCount());

    // One more should be rejected.
    const extra = "overflow";
    @memcpy(state.queued_input[0..extra.len], extra);
    state.queued_input_len = extra.len;
    state.mutex.lock(rt.io) catch {};
    const overflow = state.enqueuePromptFromBufferLocked();
    state.mutex.unlock(rt.io);
    try testing.expect(!overflow);
    // Buffer is NOT cleared on rejection so the caller can surface the
    // overflow warning without losing what the user typed.
    try testing.expectEqual(extra.len, state.queued_input_len);
}

test "filterStreamChunk strips tool_calls envelope dropped after prose" {
    var state = SpinnerState.StreamFilterState{};
    var out: [4096]u8 = undefined;

    const prose = "I see that nmcli is missing. Let me try another approach.\n";
    const fenced_envelope =
        "`json\n" ++
        "{\"tool_calls\":[{\"name\":\"mcp_invoke\",\"args\":{\"server\":\"kali-tools\"}}]}\n";
    const tail = "Done.\n";

    // Feed everything through a single chunk first.
    const chunk = prose ++ fenced_envelope ++ tail;
    const got = filterStreamChunk(&state, chunk, &out);
    try testing.expect(std.mem.indexOf(u8, got, "tool_calls") == null);
    try testing.expect(std.mem.indexOf(u8, got, "mcp_invoke") == null);
    try testing.expect(std.mem.indexOf(u8, got, "I see that nmcli is missing.") != null);
    try testing.expect(std.mem.indexOf(u8, got, "Done.") != null);
}

test "filterStreamChunk survives byte-at-a-time delivery of envelope" {
    var state = SpinnerState.StreamFilterState{};
    var collected: [4096]u8 = undefined;
    var collected_len: usize = 0;

    const chunk =
        "hello\n" ++
        "{\"tool_calls\":[{\"name\":\"run\"}]}\n" ++
        "world\n";

    for (chunk) |byte| {
        var buf: [4096]u8 = undefined;
        const got = filterStreamChunk(&state, &[_]u8{byte}, &buf);
        if (got.len > 0) {
            @memcpy(collected[collected_len..][0..got.len], got);
            collected_len += got.len;
        }
    }

    const visible = collected[0..collected_len];
    try testing.expect(std.mem.indexOf(u8, visible, "tool_calls") == null);
    try testing.expect(std.mem.indexOf(u8, visible, "hello") != null);
    try testing.expect(std.mem.indexOf(u8, visible, "world") != null);
}

test "filterStreamChunk strips Qwen 'control':{'continue':true} continuation shape" {
    var state = SpinnerState.StreamFilterState{};
    var out: [4096]u8 = undefined;

    // Qwen / minimax local models emit this shape as a "keep going"
    // signal when they want another round without emitting a tool
    // call. The tool_calls array is empty so it's easy to miss in a
    // 16-byte peek window; `"control":{"continue":true}` is the
    // disambiguating marker.
    const chunk =
        "Analyzing the available WiFi networks.\n" ++
        "{\"tool_calls\":[],\"control\":{\"continue\":true}}\n" ++
        "Done.\n";
    const got = filterStreamChunk(&state, chunk, &out);
    try testing.expect(std.mem.indexOf(u8, got, "tool_calls") == null);
    try testing.expect(std.mem.indexOf(u8, got, "control") == null);
    try testing.expect(std.mem.indexOf(u8, got, "continue") == null);
    try testing.expect(std.mem.indexOf(u8, got, "Analyzing") != null);
    try testing.expect(std.mem.indexOf(u8, got, "Done.") != null);
}

test "filterStreamChunk leaves benign line-start braces alone" {
    var state = SpinnerState.StreamFilterState{};
    var out: [4096]u8 = undefined;

    // Python snippet with a line that starts with `{` but isn't an envelope.
    const chunk = "Example:\n{ \"normal\": \"data\" }\nDone.\n";
    const got = filterStreamChunk(&state, chunk, &out);
    try testing.expect(std.mem.indexOf(u8, got, "normal") != null);
    try testing.expect(std.mem.indexOf(u8, got, "Done.") != null);
}

test "clearPromptQueueLocked drops everything" {
    var state: SpinnerState = .{};
    const p = "item";
    @memcpy(state.queued_input[0..p.len], p);
    state.queued_input_len = p.len;
    state.mutex.lock(rt.io) catch {};
    _ = state.enqueuePromptFromBufferLocked();
    state.mutex.unlock(rt.io);
    try testing.expectEqual(@as(usize, 1), state.queuedPromptCount());

    state.mutex.lock(rt.io) catch {};
    state.clearPromptQueueLocked();
    state.mutex.unlock(rt.io);
    try testing.expectEqual(@as(usize, 0), state.queuedPromptCount());
}

test "bench-r14: one Esc interrupts a streaming reply" {
    // "`Esc` | Interrupt Claude, or close a dialog | Stop the current response
    // or tool call mid-turn so you can redirect."
    // (code.claude.com/docs/en/interactive-mode)
    //
    // The regression: a bare Esc needed a SECOND press, so the first one only
    // printed "press Esc or Ctrl+C again to cancel" and the turn ran to
    // completion -- the reply arrived, was billed, and landed in the
    // transcript, which is the opposite of what the key is for.
    try testing.expect(thinkingKeyInterruptsTurn(false, true));
    // Ctrl+C was always single-press and stays so.
    try testing.expect(thinkingKeyInterruptsTurn(true, false));
    // Anything that is neither key is typed text, not an interrupt.
    try testing.expect(!thinkingKeyInterruptsTurn(false, false));
}

test "bench-r14: a straggling escape sequence is not a bare Escape" {
    // Now that ONE Esc cancels the turn (killing the provider's curl child),
    // mis-reading an arrow key / mouse wheel / Kitty key whose bytes arrive
    // split across the follow-up window destroys a reply nobody asked to
    // abandon. The old detector was a single 30 ms poll: one empty window and
    // it committed. So the budget has to outlast a straggling sequence.
    const Fake = struct {
        rounds: usize = 0,
        ready_on_round: usize,
        last_timeout_ms: i32 = -1,

        fn poll(ctx: *anyopaque, timeout_ms: i32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.rounds += 1;
            self.last_timeout_ms = timeout_ms;
            return self.rounds == self.ready_on_round;
        }
    };

    // The regression itself: the sequence's next byte lands in the third
    // window. One 30 ms poll called this bare and cancelled the turn.
    var late = Fake{ .ready_on_round = 3 };
    try testing.expect(!bareEscapeConfirmed(@ptrCast(&late), Fake.poll));
    try testing.expectEqual(@as(usize, 3), late.rounds);

    // A prompt sequence costs exactly one round, so the longer budget is free
    // for every well-behaved terminal.
    var prompt_seq = Fake{ .ready_on_round = 1 };
    try testing.expect(!bareEscapeConfirmed(@ptrCast(&prompt_seq), Fake.poll));
    try testing.expectEqual(@as(usize, 1), prompt_seq.rounds);

    // Nothing ever arrives: a genuine bare Escape, after the whole budget.
    var never = Fake{ .ready_on_round = 0 };
    try testing.expect(bareEscapeConfirmed(@ptrCast(&never), Fake.poll));
    try testing.expectEqual(ESC_FOLLOWUP_ROUNDS, never.rounds);
    try testing.expectEqual(ESC_FOLLOWUP_ROUND_MS, never.last_timeout_ms);

    // The budget must be strictly longer than the single window it replaced,
    // or this is the old detector with extra steps.
    try testing.expect(ESC_FOLLOWUP_ROUNDS > 1);

    // And the single-press semantics the budget feeds are untouched.
    try testing.expect(thinkingKeyInterruptsTurn(false, true));
}

test "bench-r14: the allocating prompt sanitizer does not truncate at 16 KiB" {
    const allocator = testing.allocator;
    // The fixed-buffer form silently stops at 16 KiB, which for the prompt
    // about to be SENT means a large pasted block is cut off with nothing
    // said. Build one comfortably past that and check it survives whole.
    const line = "filler line with enough text to matter\n";
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(allocator);
    try big.appendSlice(allocator, "HEAD-MARKER\n");
    var i: usize = 0;
    while (i < 2000) : (i += 1) try big.appendSlice(allocator, line);
    try big.appendSlice(allocator, "TAIL-MARKER");

    const cleaned = try sanitizePromptTextAlloc(allocator, big.items);
    defer allocator.free(cleaned);

    try testing.expect(cleaned.len > 16 * 1024);
    try testing.expect(std.mem.startsWith(u8, cleaned, "HEAD-MARKER\n"));
    try testing.expect(std.mem.endsWith(u8, cleaned, "TAIL-MARKER"));

    // The fixed-buffer form is what loses the tail -- kept here so the
    // difference is a fact rather than a claim.
    var small: [16 * 1024]u8 = undefined;
    const truncated = sanitizePromptText(big.items, small[0..]);
    try testing.expect(!std.mem.endsWith(u8, truncated, "TAIL-MARKER"));
}

var debug_log_spinner: ?std.Io.File = null;
var debug_log_spinner_checked: bool = false;

fn logSpinnerByte(tag: []const u8, byte: u8) void {
    if (!debug_log_spinner_checked) {
        debug_log_spinner_checked = true;
        const path = @import("../core/env.zig").getenv("ZCODE_DEBUG_INPUT") orelse return;
        if (path.len == 0) return;
        const f = std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = false }) catch return;
        // 0.16: no seek; writes go positional
        debug_log_spinner = f;
    }
    const log = debug_log_spinner orelse return;
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[{s}] 0x{x:0>2} ({d})\n", .{ tag, byte, byte }) catch return;
    _ = log.writeStreamingAll(rt.io, line) catch {};
}
