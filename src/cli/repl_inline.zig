//! The inline view's terminal: the keyboard and the spacing between blocks.
//!
//! The inline view (a terminal smaller than the fullscreen frame, fullscreen
//! switched off in the config, output that is not a terminal) prints the
//! conversation at the cursor instead of painting a frame. It used to read
//! the prompt in the terminal's canonical mode, which let the line
//! discipline echo every control key it does not edit with: Escape showed as
//! `^[`, an arrow as `^[[A`, and during a turn Escape could not interrupt at
//! all, since canonical mode hands nothing over before Enter. Keys are read
//! here instead, one at a time, with the terminal's echo off: printable text
//! is echoed by `readLine`, every other key is acted on or dropped, and
//! nothing is echoed during a turn (`beginTurn`), so Escape and Ctrl+C reach
//! the working indicator's key poll at once.
//!
//! Blocks (the user's message, a reply, a tool call, a command's answer, the
//! prompt) are separated by one blank row, as in the fullscreen transcript.
//! A block that ends asks for the row (`endBlock`) and whatever is written
//! next decides what to do with it: another block writes it
//! (`beginBlock`), the working indicator writes it and leaves it to the
//! block that replaces the indicator (`beginTransient`), and a notice that
//! belongs to the block above -- "Interrupted" under a reply -- takes it
//! back (`hangUnder`).

const std = @import("std");
const termios_safe = @import("../core/termios_safe.zig");
const term_restore = @import("../core/term_restore.zig");
const wcwidth = @import("../core/wcwidth.zig");
const std_io = @import("../core/std_io.zig");
const repl_suspend = @import("repl_suspend.zig");

// ── Keys without echo ──

/// The terminal with canonical input, echo and the signal keys off, and
/// output processing left alone (a newline still returns the carriage), so
/// what the inline view prints is unchanged while keys arrive one at a time.
pub const KeyMode = struct {
    saved: termios_safe.Termios = .{ .attrs = undefined },
    enabled: bool = false,

    pub fn enable(self: *KeyMode) void {
        if (self.enabled) return;
        const fd = std.Io.File.stdin().handle;
        if (std.c.isatty(fd) == 0) return;
        const current = termios_safe.get(fd) orelse return;
        var keys = current;
        keys.attrs.lflag.ICANON = false;
        keys.attrs.lflag.ECHO = false;
        keys.attrs.lflag.ECHOE = false;
        keys.attrs.lflag.ECHOK = false;
        keys.attrs.lflag.ECHONL = false;
        keys.attrs.lflag.ECHOCTL = false;
        keys.attrs.lflag.ECHOKE = false;
        // Ctrl+C, Ctrl+Z and Ctrl+\ arrive as bytes, so the prompt and the
        // turn act on them the way the fullscreen view does.
        keys.attrs.lflag.ISIG = false;
        keys.attrs.lflag.IEXTEN = false;
        keys.attrs.iflag.IXON = false;
        keys.attrs.iflag.ICRNL = false;
        keys.attrs.cc[@backingInt(std.posix.V.MIN)] = 1;
        keys.attrs.cc[@backingInt(std.posix.V.TIME)] = 0;
        if (!termios_safe.set(fd, .NOW, &keys)) return;
        self.saved = current;
        self.enabled = true;
        // A signal or a crash while keys are read puts the echo back.
        term_restore.remember(fd, current);
    }

    pub fn disable(self: *KeyMode) void {
        if (!self.enabled) return;
        _ = termios_safe.set(std.Io.File.stdin().handle, .NOW, &self.saved);
        self.enabled = false;
        term_restore.forget();
    }
};

/// The terminal during a turn: no echo, so a key pressed while zcode works
/// is read by the working indicator (Escape interrupts, Ctrl+C too) and
/// never printed into the reply.
var turn_keys: KeyMode = .{};
var turn_active = false;

pub fn beginTurn() void {
    turn_active = true;
    turn_keys.enable();
}

pub fn endTurn() void {
    turn_keys.disable();
    turn_active = false;
}

/// A prompt inside the turn that reads a whole line with the terminal's own
/// editing (the inline question prompt) gets the echo back while it runs.
pub fn pauseTurnKeys() void {
    turn_keys.disable();
}

pub fn resumeTurnKeys() void {
    if (turn_active) turn_keys.enable();
}

// ── The prompt line ──

pub const ReadResult = enum {
    /// Enter: `line` holds what was typed.
    line,
    /// Ctrl+C. The draft, if any, is gone; the prompt is erased.
    interrupt,
    /// Ctrl+D on an empty prompt, or the end of input. The prompt is erased.
    eof,
};

/// What `readLine` paints at the cursor: the prompt (already styled), its
/// width in cells, and a muted hint shown while nothing is typed.
pub const Prompt = struct {
    painted: []const u8,
    cells: usize,
    hint: []const u8 = "",
    color: bool = true,
};

/// The rows `prompt_cells` and `text` take at `cols`, counting from 0: the
/// row the cursor is on after writing them. A character too wide for what
/// is left of a row starts the next one, as the terminal does; a row filled
/// exactly keeps the cursor on it (the terminal's pending wrap).
pub fn cursorRow(prompt_cells: usize, text: []const u8, cols: usize) usize {
    const width = @max(cols, 1);
    var row: usize = 0;
    var col: usize = prompt_cells;
    while (col > width) {
        col -= width;
        row += 1;
    }
    var i: usize = 0;
    while (i < text.len) {
        const end = wcwidth.nextClusterEnd(text, i);
        const w = wcwidth.displayWidth(text[i..end]);
        i = if (end > i) end else i + 1;
        if (w == 0) continue;
        if (col + w > width) {
            row += 1;
            col = 0;
        }
        col += w;
    }
    return row;
}

test "the cursor's row counts the prompt, the wrap and a wide character at the edge" {
    try std.testing.expectEqual(@as(usize, 0), cursorRow(2, "hi", 10));
    // Exactly full: the cursor waits on the same row.
    try std.testing.expectEqual(@as(usize, 0), cursorRow(2, "abcdefgh", 10));
    try std.testing.expectEqual(@as(usize, 1), cursorRow(2, "abcdefghi", 10));
    // One cell left and a two-cell character: it starts the next row.
    try std.testing.expectEqual(@as(usize, 1), cursorRow(2, "abcdefg\xe6\x97\xa5", 10));
}

/// Read one line at the inline prompt. The caller has written nothing; the
/// prompt and `prefill` (text typed ahead during the last turn) are painted
/// here, and repainted after every edit, so the screen always shows exactly
/// the prompt and the draft. Printable text is inserted at the end;
/// Backspace, Ctrl+U and Ctrl+W delete; Enter submits; Escape and every
/// other control key or sequence is dropped without a trace. On `.line` the
/// cursor is left at the start of the row under the draft.
///
/// When stdin is not a terminal the line is read as it comes, and the end of
/// the input is `.eof`.
pub fn readLine(writer: anytype, line: *std_io.StringBuilder, prompt: Prompt, prefill: []const u8) !ReadResult {
    line.clearRetainingCapacity();
    const fd = std.Io.File.stdin().handle;
    // Keys are read one at a time only when what is typed can be painted
    // back: with the output going to a pipe or a file, the terminal's own
    // echo is the only thing that shows the user what they type.
    var keys: KeyMode = .{};
    if (stdoutIsTty()) keys.enable();
    defer keys.disable();
    if (!keys.enabled) return readPipedLine(writer, line, prompt, std.c.isatty(fd) != 0);

    try line.appendSlice(prefill);
    var rows_above: usize = 0;
    try repaint(writer, line.items(), prompt, &rows_above);
    while (true) {
        const b = readByte(fd) orelse {
            try erase(writer, &rows_above);
            return .eof;
        };
        switch (b) {
            '\r', '\n' => {
                // Enter on an empty prompt sends nothing, as in the
                // fullscreen composer.
                if (std.mem.trim(u8, line.items(), " ").len == 0) continue;
                try writer.writeAll("\r\n");
                return .line;
            },
            0x7f, 0x08 => {
                const items = line.items();
                if (items.len > 0) line.shrinkRetainingCapacity(wcwidth.previousClusterStart(items, items.len));
            },
            // Ctrl+U: the whole draft.
            0x15 => line.clearRetainingCapacity(),
            // Ctrl+W: back to the previous whitespace.
            0x17 => {
                const items = line.items();
                var end = items.len;
                while (end > 0 and items[end - 1] == ' ') end -= 1;
                while (end > 0 and items[end - 1] != ' ') end -= 1;
                line.shrinkRetainingCapacity(end);
            },
            0x03 => {
                line.clearRetainingCapacity();
                try erase(writer, &rows_above);
                return .interrupt;
            },
            0x04 => {
                if (line.items().len == 0) {
                    try erase(writer, &rows_above);
                    return .eof;
                }
            },
            // Ctrl+Z: hand the terminal back to the shell until `fg`.
            0x1a => if (repl_suspend.supported()) {
                try erase(writer, &rows_above);
                keys.disable();
                repl_suspend.raiseStop();
                _ = repl_suspend.waitForContinue();
                keys.enable();
            },
            0x1b => dropEscapeSequence(fd),
            else => {
                if (b < 0x20) continue;
                try line.appendSlice(&.{b});
            },
        }
        // A paste arrives as one burst: paint once it is all in.
        if (inputPending(fd)) continue;
        try repaint(writer, line.items(), prompt, &rows_above);
    }
}

/// The line as the terminal's line discipline hands it over. Stdin is a
/// pipe or a file: nothing is echoed, so once a line is read it is written
/// after the prompt, to keep the transcript readable, and at the end of the
/// input nothing is written, so no prompt is left dangling. Stdin is a
/// terminal whose output goes elsewhere (`echo_on`): the prompt goes first
/// and the terminal echoes what is typed, as before keys were read here.
fn readPipedLine(writer: anytype, line: *std_io.StringBuilder, prompt: Prompt, echo_on: bool) !ReadResult {
    if (echo_on) try writer.writeAll(prompt.painted);
    std_io.streamUntilDelimiter(line.writer(), '\n', 16 * 1024) catch |err| switch (err) {
        error.EndOfStream => if (line.items().len == 0) return .eof,
        else => return err,
    };
    if (echo_on) return .line;
    try writer.writeAll(prompt.painted);
    try writer.writeAll(std.mem.trimEnd(u8, line.items(), "\r\n"));
    try writer.writeByte('\n');
    return .line;
}

fn readByte(fd: std.posix.fd_t) ?u8 {
    var buf: [1]u8 = undefined;
    const n = std.posix.read(fd, &buf) catch return null;
    if (n == 0) return null;
    return buf[0];
}

fn inputPending(fd: std.posix.fd_t) bool {
    return waitReadable(fd, 0);
}

fn waitReadable(fd: std.posix.fd_t, timeout_ms: i32) bool {
    var fds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, timeout_ms) catch return false;
    return ready > 0;
}

/// After an Escape byte: the rest of a CSI or SS3 sequence (an arrow, a
/// function key, a keypad key), or nothing for a bare Escape. Read and
/// dropped, so no part of it lands in the draft.
fn dropEscapeSequence(fd: std.posix.fd_t) void {
    if (!waitReadable(fd, 30)) return;
    const intro = readByte(fd) orelse return;
    if (intro != '[' and intro != 'O') return;
    var guard: usize = 0;
    while (guard < 32) : (guard += 1) {
        if (!waitReadable(fd, 30)) return;
        const c = readByte(fd) orelse return;
        if (c >= 0x40 and c <= 0x7e) return;
    }
}

/// Put the cursor back at the prompt's first row and paint the prompt and
/// the draft (or the hint) again.
fn repaint(writer: anytype, text: []const u8, prompt: Prompt, rows_above: *usize) !void {
    try erase(writer, rows_above);
    try writer.writeAll(prompt.painted);
    const cols = terminalCols();
    if (text.len == 0 and prompt.hint.len > 0 and cols > prompt.cells + 1) {
        const shown = wcwidth.truncateToWidth(prompt.hint, cols - prompt.cells - 1);
        if (prompt.color) try writer.writeAll("\x1b[2m");
        try writer.writeAll(shown);
        if (prompt.color) try writer.writeAll("\x1b[0m");
        // Back to where typing goes.
        try writer.writeAll("\r");
        if (prompt.cells > 0) try writer.print("\x1b[{d}C", .{prompt.cells});
        rows_above.* = 0;
        return;
    }
    try writer.writeAll(text);
    rows_above.* = cursorRow(prompt.cells, text, cols);
}

/// Take the prompt and the draft off the screen, leaving the cursor where
/// the prompt started.
fn erase(writer: anytype, rows_above: *usize) !void {
    if (rows_above.* > 0) try writer.print("\x1b[{d}A", .{rows_above.*});
    try writer.writeAll("\r\x1b[J");
    rows_above.* = 0;
}

fn terminalCols() usize {
    var winsize: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const rc = std.posix.system.ioctl(std.Io.File.stdout().handle, std.posix.T.IOCGWINSZ, @intFromPtr(&winsize));
    if (std.posix.errno(rc) == .SUCCESS and winsize.col > 0) return winsize.col;
    return 80;
}

// ── One blank row between blocks ──

const Gap = enum(u8) {
    /// The cursor is on the row right under the last thing printed.
    none,
    /// A block ended: the next block starts one blank row further down.
    pending,
    /// The blank row is on screen and the cursor is on the row under it,
    /// holding at most something transient (the working indicator).
    open,
};

var gap = std.atomic.Value(u8).init(@backingInt(Gap.none));

fn loadGap() Gap {
    return @fromBackingInt(@intCast(gap.load(.acquire)));
}

fn storeGap(g: Gap) void {
    gap.store(@backingInt(g), .release);
}

/// Whether output goes to a terminal; a pipe gets the same blank rows but no
/// cursor movement.
fn stdoutIsTty() bool {
    return std.c.isatty(std.Io.File.stdout().handle) != 0;
}

fn rawWrite(bytes: []const u8) void {
    _ = std.c.write(std.Io.File.stdout().handle, bytes.ptr, bytes.len);
}

/// A block (or the user's message) has just been printed, ending in a
/// newline.
pub fn endBlock() void {
    storeGap(.pending);
}

/// A block is about to be printed at the start of the cursor's row: write
/// the blank row the last block asked for, unless it is there already.
pub fn beginBlock() void {
    switch (loadGap()) {
        .pending => rawWrite("\n"),
        .none, .open => {},
    }
    storeGap(.none);
}

/// Something that is taken away again (the working indicator, a dialog) is
/// about to be painted: it goes under the blank row too, and the block
/// that replaces it finds the row already written.
pub fn beginTransient() void {
    if (loadGap() == .pending) {
        rawWrite("\n");
        storeGap(.open);
    }
}

/// A notice that belongs to the block above it ("Interrupted" under a
/// reply): no blank row in between. When the blank row is already on screen
/// the cursor goes back up onto it.
pub fn hangUnder() void {
    if (loadGap() == .open and stdoutIsTty()) rawWrite("\x1b[A\r\x1b[2K");
    storeGap(.none);
}

/// The next thing printed hangs straight under the block just printed (a
/// command's output under its call row): no blank row in between.
pub fn dropGap() void {
    storeGap(.none);
}

/// Start over: the screen was cleared, or a full-screen view took over.
pub fn resetGap() void {
    storeGap(.none);
}

test "blocks are one blank row apart, and a notice hangs under its block" {
    resetGap();
    endBlock();
    try std.testing.expectEqual(Gap.pending, loadGap());
    beginTransient();
    try std.testing.expectEqual(Gap.open, loadGap());
    beginTransient();
    try std.testing.expectEqual(Gap.open, loadGap());
    beginBlock();
    try std.testing.expectEqual(Gap.none, loadGap());
    endBlock();
    hangUnder();
    try std.testing.expectEqual(Gap.none, loadGap());
    resetGap();
}
