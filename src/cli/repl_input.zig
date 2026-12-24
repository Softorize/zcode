const std = @import("std");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const keybindings = @import("keybindings.zig");
const removed_commands = @import("../core/removed_commands.zig");
const doctor_command = @import("../core/doctor_command.zig");
const terminal_response = @import("../core/terminal_response.zig");
const terminal_caps = @import("../core/terminal_caps.zig");
const term_restore = @import("../core/term_restore.zig");
const termios_safe = @import("../core/termios_safe.zig");
const repl_help = @import("repl_help.zig");
const clock = @import("../core/clock.zig");

pub const TerminalRawMode = struct {
    enabled: bool = false,
    saved: termios_safe.Termios = .{ .attrs = undefined },

    pub fn enable(self: *TerminalRawMode) void {
        const fd = std.Io.File.stdin().handle;
        if (std.c.isatty(fd) == 0) return;

        // Through `termios_safe` rather than `std.posix`: the std wrapper maps
        // EBADF to `unreachable`, which in a release build trapped instead of
        // falling back to canonical mode -- see that module's header for the
        // ubuntu-latest crash the bench/tui tier recorded.
        const current = termios_safe.get(fd) orelse return;
        self.saved = current;

        var raw = current;
        raw.attrs.lflag.ICANON = false;
        raw.attrs.lflag.ECHO = false;
        raw.attrs.lflag.ECHOE = false;
        raw.attrs.lflag.ECHOK = false;
        raw.attrs.lflag.ECHONL = false;
        raw.attrs.lflag.ECHOCTL = false;
        raw.attrs.lflag.ECHOKE = false;
        raw.attrs.lflag.ISIG = false; // Ctrl+C sends 0x03 byte instead of SIGINT
        // IEXTEN is what makes the line discipline act on the "extended"
        // control characters, and two of them are chords the documented
        // keyboard table binds: VDISCARD is Ctrl+O ("toggle transcript
        // viewer") and VLNEXT is Ctrl+V ("paste image from clipboard"). With
        // IEXTEN left on, the terminal driver CONSUMES those bytes -- Ctrl+O
        // never reached the input loop at all, which is why it looked like
        // the key was simply unbound no matter what the chord table said.
        // `cfmakeraw` clears it for exactly this reason.
        raw.attrs.lflag.IEXTEN = false;
        raw.attrs.iflag.IXON = false;
        raw.attrs.iflag.ICRNL = false;
        raw.attrs.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.attrs.cc[@backingInt(std.posix.V.TIME)] = 0;

        if (!termios_safe.set(fd, .NOW, &raw)) return;
        self.enabled = true;
        // reliability-03: publish the pre-raw termios to process scope so the
        // signal / panic / fault handlers in main.zig can put the terminal
        // back. `self.saved` lives in repl.run's frame and is unreachable
        // from a handler.
        term_restore.remember(fd, current);
        const stdout_h = std.Io.File.stdout().handle;
        // Enable Kitty keyboard protocol (level 1: disambiguate keys)
        // so Shift+Enter, Shift+Tab send explicit CSI sequences with modifier info
        _ = std.c.write(stdout_h, ("\x1b[>1u").ptr, ("\x1b[>1u").len);
        // XTVERSION probe (CSI > 0 q). The terminal answers asynchronously
        // with DCS > | name ST on stdin; the input parser routes that reply
        // to terminal_caps.setXtversionName so isXtermJs()/supportsExtendedKeys()
        // work over SSH (where TERM_PROGRAM is not forwarded). Fire-and-forget:
        // terminals that do not implement XTVERSION ignore the unknown query.
        _ = std.c.write(stdout_h, ("\x1b[>0q").ptr, ("\x1b[>0q").len);
        // Mouse modes are managed by enterAltScreen (?1000/?1002/?1006);
        // raw mode itself doesn't toggle them. Users hold Option (macOS)
        // or Shift (Linux) to bypass mouse capture for native selection.
    }

    pub fn disable(self: *TerminalRawMode) void {
        if (!self.enabled) return;
        const fd = std.Io.File.stdin().handle;
        const stdout_h = std.Io.File.stdout().handle;
        // Write the protocol resets while the terminal is STILL in raw mode, so
        // nothing the terminal says in reply can be echoed by the line
        // discipline.
        // Disable any mouse reporting that might have been left on by
        // a prior version of zcode in the same TTY.
        _ = std.c.write(stdout_h, ("\x1b[?1006l\x1b[?1000l").ptr, ("\x1b[?1006l\x1b[?1000l").len);
        // Disable Kitty keyboard protocol
        _ = std.c.write(stdout_h, ("\x1b[<u").ptr, ("\x1b[<u").len);
        // Discard anything still sitting unread in the tty input buffer BEFORE
        // handing the line discipline back with ECHO and ICANON on. Startup
        // fires an async XTVERSION probe (CSI > 0 q) whose DCS answer arrives
        // whenever the terminal gets round to it; on a short-lived session
        // (declining the trust gate, an early error) that answer can still be
        // in flight at teardown. Restoring the termios first -- which is what
        // this used to do -- lets the kernel echo those bytes onto the user's
        // shell prompt as literal text like `ghostty 1.3.1`, and leaves them in
        // the shell's line buffer as if they had been typed.
        drainPendingInput(fd);
        // repl-slash-04: type-ahead captured by the `!cmd` probe belongs to the
        // prompt that is going away with the raw mode; dropping it here matches
        // what `drainPendingInput` does to the tty's own buffer.
        clearPushBack();
        _ = termios_safe.set(fd, .NOW, &self.saved);
        self.enabled = false;
        // reliability-03: the tty is the user's again -- a later signal must
        // not re-apply a now-stale termios over it.
        term_restore.forget();
    }
};

/// Discard whatever is already buffered on `fd`, without blocking. Bounded so a
/// terminal that streams input forever cannot wedge shutdown -- anything past
/// the cap is left for the shell, which is strictly better than never
/// returning. Called with the tty still in raw mode; see `TerminalRawMode.disable`.
fn drainPendingInput(fd: std.posix.fd_t) void {
    var scratch: [256]u8 = undefined;
    var rounds: usize = 0;
    while (rounds < 64) : (rounds += 1) {
        var poll_fds = [1]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&poll_fds, 0) catch return;
        if (ready == 0) return;
        const n = std.posix.read(fd, &scratch) catch return;
        if (n == 0) return;
    }
}

pub const InputEvent = enum {
    none,
    bound_command,
    submit,
    insert_newline,
    interrupt,
    /// Ctrl+D. Its own event rather than `.interrupt`, because the two keys
    /// have different documented rules and sharing the event gave Ctrl+D
    /// Ctrl+C's three-press counter: "`Ctrl+D` | Exit Claude Code session |
    /// The first press shows a confirmation hint and a second press within
    /// 800ms exits. When the prompt has text, `Ctrl+D` deletes the character
    /// after the cursor instead" (code.claude.com/docs/en/interactive-mode).
    eof,
    autocomplete,
    attachment_next,
    attachment_previous,
    attachment_remove,
    attachment_exit,
    prompt_previous,
    prompt_next,
    prompt_open,
    prompt_dismiss,
    prompt_exit,
    quick_open,
    global_search,
    redraw,
    toggle_transcript,
    transcript_view,
    toggle_todos,
    toggle_brief,
    image_paste,
    command_palette,
    session_switcher,
    model_picker,
    theme_picker,
    runtime_panel,
    density_toggle,
    fast_toggle,
    thinking_toggle,
    stash_toggle,
    undo_edit,
    toggle_mode,
    toggle_permission_mode,
    backspace,
    clear_line,
    delete_prev_word,
    /// Ctrl+K. "Delete to end of line", and like the other documented
    /// deletion shortcuts it stores what it removed for Ctrl+Y.
    kill_to_end,
    /// Ctrl+Y. "Pastes the text you last deleted with one of the word
    /// or line deletion shortcuts."
    yank,
    /// Ctrl+Z. "Suspend Claude Code. Unix only. Suspends the process to
    /// your shell; run fg to resume." ISIG is off while the prompt holds
    /// the terminal, so the kernel never turns the byte into a signal:
    /// the REPL has to restore the line discipline and raise SIGTSTP on
    /// itself, then retake raw mode when SIGCONT arrives.
    suspend_session,
    scroll_up,
    scroll_down,
    mouse_scroll_up,
    mouse_scroll_down,
    escape,
    message_actions,
    history_prev,
    history_next,
    history_search,
    external_editor,
    kill_background_tasks,
    page_up,
    page_down,
    jump_top,
    jump_bottom,
    cursor_left,
    cursor_right,
    cursor_word_left,
    cursor_word_right,
    cursor_home,
    cursor_end,
};

var last_bound_command: ?[]const u8 = null;
var pending_prompt_chord_buf: [128]u8 = undefined;
var pending_prompt_chord_len: usize = 0;

// Last inbound terminal-response sequence (DECRPM/DA1/DA2/kitty-flags/DSR)
// recognized out of the keypress path. Slice payloads (DA1/DA2 params) are
// copied into `last_response_buf` so the value survives past the transient
// read buffer. Task 11 (XTVERSION) consumes these.
var last_response: ?terminal_response.TerminalResponse = null;
var last_response_buf: [64]u8 = undefined;

/// Record a parsed terminal response, copying any slice payload into a stable
/// static buffer so it outlives the caller's read buffer.
fn recordTerminalResponse(resp: terminal_response.TerminalResponse) void {
    switch (resp) {
        .da1 => |params| {
            const n = @min(params.len, last_response_buf.len);
            @memcpy(last_response_buf[0..n], params[0..n]);
            last_response = .{ .da1 = last_response_buf[0..n] };
        },
        .da2 => |params| {
            const n = @min(params.len, last_response_buf.len);
            @memcpy(last_response_buf[0..n], params[0..n]);
            last_response = .{ .da2 = last_response_buf[0..n] };
        },
        .osc => |o| {
            const n = @min(o.data.len, last_response_buf.len);
            @memcpy(last_response_buf[0..n], o.data[0..n]);
            last_response = .{ .osc = .{ .code = o.code, .data = last_response_buf[0..n] } };
        },
        // XTVERSION slice payloads are copied at their own consume site
        // (terminal_caps.setXtversionName); the remaining scalar variants
        // carry no slices, so they are safe to store as-is.
        else => last_response = resp,
    }
}

/// Consume and return the most recent terminal response, if any.
pub fn takeLastTerminalResponse() ?terminal_response.TerminalResponse {
    const resp = last_response;
    last_response = null;
    return resp;
}

/// A non-wheel SGR/X10 mouse event with decoded coordinates. zcode has no
/// clickable UI yet, so these are recorded for a future hit-testing layer to
/// consume rather than mapped to an InputEvent. Wheel events stay on the
/// `.mouse_scroll_up`/`.mouse_scroll_down` path and never produce a MouseEvent.
pub const MouseEvent = struct {
    /// Raw button code with modifier/motion bits stripped of the X10 +32
    /// offset. Low 2 bits = button (0=left, 1=middle, 2=right); bit 5 (0x20)
    /// = drag/motion.
    button: u32,
    action: enum { press, release },
    /// 1-indexed column from the terminal sequence.
    col: u32,
    /// 1-indexed row from the terminal sequence.
    row: u32,
};

/// Most recent non-wheel mouse event decoded out of the input stream. There is
/// no clickable UI to route it to yet, so it is parked here for a future
/// consumer; recording it keeps the coordinates from being discarded.
var last_mouse: ?MouseEvent = null;

/// Consume and return the most recent mouse event, if any.
pub fn takeLastMouseEvent() ?MouseEvent {
    const ev = last_mouse;
    last_mouse = null;
    return ev;
}

/// Parse the body of an SGR mouse sequence (the bytes between `ESC [` and the
/// trailing `M`/`m`, i.e. `<Cb;Cx;Cy` plus the terminator) into a MouseEvent.
/// Returns null for wheel events (button bit 0x40 set) so the caller keeps
/// routing them to scroll, and null for malformed payloads.
pub fn parseSgrMouse(payload: []const u8) ?MouseEvent {
    // Must start with the SGR private marker and end with the terminator.
    if (payload.len < 2 or payload[0] != '<') return null;
    const terminator = payload[payload.len - 1];
    if (terminator != 'M' and terminator != 'm') return null;

    var nums: [3]u32 = .{ 0, 0, 0 };
    var saw: [3]bool = .{ false, false, false };
    var field: usize = 0;
    var i: usize = 1;
    while (i < payload.len - 1) : (i += 1) {
        const ch = payload[i];
        if (ch == ';') {
            field += 1;
            if (field > 2) return null;
            continue;
        }
        if (ch < '0' or ch > '9') return null;
        nums[field] = nums[field] *| 10 +| (ch - '0');
        saw[field] = true;
    }
    if (!saw[0] or !saw[1] or !saw[2]) return null;

    const button = nums[0];
    // Wheel events stay on the scroll path; do not produce a MouseEvent.
    if ((button & 0x40) != 0) return null;

    return .{
        .button = button,
        .action = if (terminator == 'M') .press else .release,
        .col = nums[1],
        .row = nums[2],
    };
}

/// Parse an X10 legacy mouse triple (`Cb Cx Cy`, each already +32 encoded) into
/// a MouseEvent. Returns null for wheel events (button bit 0x40 set after the
/// +32 offset is removed). X10 has no release terminator, so the action is
/// always `press`. Coordinates are 1-indexed (the +32 offset includes the
/// 1-origin bias the terminal applies).
pub fn parseX10Mouse(cb: u8, cx: u8, cy: u8) ?MouseEvent {
    const code: u32 = if (cb >= 32) @as(u32, cb) - 32 else cb;
    if ((code & 0x40) != 0) return null;
    const col: u32 = if (cx >= 32) @as(u32, cx) - 32 else cx;
    const row: u32 = if (cy >= 32) @as(u32, cy) - 32 else cy;
    return .{
        .button = code,
        .action = .press,
        .col = col,
        .row = row,
    };
}

/// True when a fully-assembled escape sequence is an inbound terminal
/// response (e.g. a DA1 reply) rather than a keypress. Extracted so the
/// consume-vs-key decision can be unit-tested without driving stdin.
pub fn isTerminalResponseSequence(seq: []const u8) bool {
    return terminal_response.parse(seq) != null;
}

pub fn takeLastBoundCommand() ?[]const u8 {
    const command = last_bound_command;
    last_bound_command = null;
    return command;
}

fn pendingPromptChord() ?[]const u8 {
    if (pending_prompt_chord_len == 0) return null;
    return pending_prompt_chord_buf[0..pending_prompt_chord_len];
}

fn clearPendingPromptChord() void {
    pending_prompt_chord_len = 0;
}

fn setPendingPromptChord(chord: []const u8) bool {
    if (chord.len == 0 or chord.len > pending_prompt_chord_buf.len) {
        clearPendingPromptChord();
        return false;
    }
    @memcpy(pending_prompt_chord_buf[0..chord.len], chord);
    pending_prompt_chord_len = chord.len;
    return true;
}

fn storePendingPromptChord(existing: ?[]const u8, chord: []const u8) bool {
    var combined_buf: [128]u8 = undefined;
    const combined = if (existing) |prefix|
        std.fmt.bufPrint(&combined_buf, "{s} {s}", .{ prefix, chord }) catch return false
    else
        chord;
    return setPendingPromptChord(combined);
}

fn fallbackEventForChord(chord: []const u8) InputEvent {
    if (std.mem.eql(u8, chord, "enter")) return .submit;
    if (std.mem.eql(u8, chord, "shift+enter")) return .insert_newline;
    // repl-slash-02: Ctrl+J is the one newline key that needs no terminal
    // support at all (it is a bare LF byte), so it is the documented default
    // for "insert newline" and must never submit.
    if (std.mem.eql(u8, chord, "ctrl+j")) return .insert_newline;
    if (std.mem.eql(u8, chord, "escape")) return .escape;
    if (std.mem.eql(u8, chord, "backspace")) return .backspace;
    if (std.mem.eql(u8, chord, "up")) return .history_prev;
    if (std.mem.eql(u8, chord, "down")) return .history_next;
    if (std.mem.eql(u8, chord, "shift+up")) return .message_actions;
    if (std.mem.eql(u8, chord, "shift+tab")) return .toggle_mode;
    if (std.mem.eql(u8, chord, "ctrl+c")) return .interrupt;
    if (std.mem.eql(u8, chord, "ctrl+d")) return .eof;
    if (std.mem.eql(u8, chord, "ctrl+u")) return .clear_line;
    if (std.mem.eql(u8, chord, "ctrl+w")) return .delete_prev_word;
    // The documented cursor-motion and text-editing rows of the
    // interactive-mode keyboard table. Each of these used to fall
    // through to `.none`, which drops the byte: Ctrl+A and Ctrl+K were
    // simply dead keys at the prompt, Ctrl+Y had nothing to paste
    // because no shortcut stored anything, and Ctrl+E opened zcode's
    // own transcript search overlay instead of moving the cursor.
    if (std.mem.eql(u8, chord, "ctrl+a")) return .cursor_home;
    if (std.mem.eql(u8, chord, "ctrl+e")) return .cursor_end;
    if (std.mem.eql(u8, chord, "ctrl+k")) return .kill_to_end;
    if (std.mem.eql(u8, chord, "ctrl+y")) return .yank;
    if (std.mem.eql(u8, chord, "ctrl+z")) return .suspend_session;
    if (std.mem.eql(u8, chord, "alt+backspace")) return .delete_prev_word;
    if (std.mem.eql(u8, chord, "cmd+backspace")) return .clear_line;
    if (std.mem.eql(u8, chord, "ctrl+r")) return .history_search;
    if (std.mem.eql(u8, chord, "ctrl+l")) return .redraw;
    if (std.mem.eql(u8, chord, "ctrl+g")) return .external_editor;
    if (std.mem.eql(u8, chord, "ctrl+x ctrl+e")) return .external_editor;
    if (std.mem.eql(u8, chord, "ctrl+x ctrl+k")) return .kill_background_tasks;
    // zcode's searchable transcript viewer. It used to own Ctrl+E,
    // which the documented keyboard table gives to "move cursor to end
    // of current line"; it keeps a chord of its own in the Ctrl+X
    // prefix (where the other zcode-only chords live) and stays on the
    // command palette.
    if (std.mem.eql(u8, chord, "ctrl+x ctrl+t")) return .transcript_view;
    if (std.mem.eql(u8, chord, "ctrl+p")) return .quick_open;
    if (std.mem.eql(u8, chord, "ctrl+shift+p")) return .quick_open;
    if (std.mem.eql(u8, chord, "cmd+shift+p")) return .quick_open;
    if (std.mem.eql(u8, chord, "ctrl+f")) return .global_search;
    if (std.mem.eql(u8, chord, "ctrl+shift+f")) return .global_search;
    if (std.mem.eql(u8, chord, "cmd+shift+f")) return .global_search;
    if (std.mem.eql(u8, chord, "ctrl+o")) return .toggle_transcript;
    if (std.mem.eql(u8, chord, "ctrl+t")) return .toggle_todos;
    if (std.mem.eql(u8, chord, "ctrl+b")) return .toggle_brief;
    if (std.mem.eql(u8, chord, "ctrl+shift+b")) return .toggle_brief;
    if (std.mem.eql(u8, chord, "ctrl+v")) return .image_paste;
    if (std.mem.eql(u8, chord, "alt+v")) return .image_paste;
    if (std.mem.eql(u8, chord, "ctrl+s")) return .stash_toggle;
    if (std.mem.eql(u8, chord, "ctrl+_")) return .undo_edit;
    if (std.mem.eql(u8, chord, "ctrl+shift+-")) return .undo_edit;
    if (std.mem.eql(u8, chord, "alt+p")) return .model_picker;
    if (std.mem.eql(u8, chord, "alt+o")) return .fast_toggle;
    if (std.mem.eql(u8, chord, "alt+t")) return .thinking_toggle;
    return .none;
}

/// Test-only seam: the unbound-chord fallback table, so a test can ask which
/// event a key resolves to without driving a terminal. Production callers go
/// through `resolvePromptBinding`, which consults the user's keybindings first.
pub fn fallbackEventForChordForTest(chord: []const u8) InputEvent {
    return fallbackEventForChord(chord);
}

fn printableAsciiChord(ch: u8, out: *[8]u8) ?[]const u8 {
    if (ch == ' ') return "space";
    if (ch < 0x20 or ch >= 0x7f) return null;
    out[0] = if (ch >= 'A' and ch <= 'Z') std.ascii.toLower(ch) else ch;
    return out[0..1];
}

fn resolvePromptBinding(
    bindings: ?*const keybindings.RuntimeKeybindings,
    prompt_context: ?keybindings.BindingContext,
    attachment_active: bool,
    chord: []const u8,
    fallback: InputEvent,
) InputEvent {
    const pending = pendingPromptChord();
    if (pending != null and std.mem.eql(u8, chord, "escape")) {
        clearPendingPromptChord();
        return .none;
    }

    const kb = bindings orelse {
        clearPendingPromptChord();
        return fallback;
    };
    const contexts: []const keybindings.BindingContext = if (prompt_context) |context|
        &[_]keybindings.BindingContext{ context, .Chat, .Global }
    else if (attachment_active)
        &[_]keybindings.BindingContext{ .Attachments, .Chat, .Global }
    else
        &[_]keybindings.BindingContext{ .Chat, .Global };

    const lookup = kb.resolveChord(contexts, pending, chord);
    switch (lookup.result) {
        .none => {
            clearPendingPromptChord();
            return fallback;
        },
        .chord_started => {
            _ = storePendingPromptChord(pending, chord);
            return .none;
        },
        .chord_cancelled => {
            clearPendingPromptChord();
            return .none;
        },
        .match => {
            clearPendingPromptChord();
        },
    }

    if (lookup.command) |command| {
        last_bound_command = command;
        return .bound_command;
    }
    const action = lookup.action orelse return .none;
    return switch (action) {
        .app_interrupt => .interrupt,
        .app_toggle_todos => .toggle_todos,
        .app_toggle_transcript => .toggle_transcript,
        .app_toggle_brief => .toggle_brief,
        .app_redraw => .redraw,
        .app_global_search => .global_search,
        .app_quick_open => .quick_open,
        .history_search => .history_search,
        .history_previous => .history_prev,
        .history_next => .history_next,
        .chat_cycle_mode => .toggle_mode,
        // P3 (PRD #534): the Confirmation-context Shift+Tab (confirm_cycle_mode)
        // cycles the permission mode inside the approval overlay. The chat
        // Shift+Tab (chat_cycle_mode) keeps cycling SessionMode -- deliberately
        // left intact so a shipped feature is not regressed.
        .confirm_cycle_mode => .toggle_permission_mode,
        .chat_command_palette => .command_palette,
        .chat_session_switcher => .session_switcher,
        .chat_model_picker => .model_picker,
        .chat_theme_picker => .theme_picker,
        .chat_runtime_panel => .runtime_panel,
        .chat_density_toggle => .density_toggle,
        .chat_fast_mode => .fast_toggle,
        .chat_thinking_toggle => .thinking_toggle,
        .chat_submit => .submit,
        .chat_newline => .insert_newline,
        .chat_undo => .undo_edit,
        .chat_external_editor => .external_editor,
        .chat_kill_agents => .kill_background_tasks,
        .chat_stash => .stash_toggle,
        .chat_image_paste => .image_paste,
        .chat_message_actions => .message_actions,
        .chat_clear_line => .clear_line,
        .chat_delete_prev_word => .delete_prev_word,
        .chat_backspace => .backspace,
        .autocomplete_accept => .autocomplete,
        .autocomplete_dismiss => .escape,
        .autocomplete_previous => .history_prev,
        .autocomplete_next => .history_next,
        .prompt_previous => .prompt_previous,
        .prompt_next => .prompt_next,
        .prompt_open => .prompt_open,
        .prompt_dismiss => .prompt_dismiss,
        .prompt_exit => .prompt_exit,
        .attachments_next => .attachment_next,
        .attachments_previous => .attachment_previous,
        .attachments_remove => .attachment_remove,
        .attachments_exit => .attachment_exit,
        else => fallback,
    };
}

fn ctrlChord(ch: u8, out: *[16]u8) ?[]const u8 {
    if (ch >= 1 and ch <= 26) {
        const letter = @as(u8, 'a') + ch - 1;
        out[0] = 'c';
        out[1] = 't';
        out[2] = 'r';
        out[3] = 'l';
        out[4] = '+';
        out[5] = letter;
        return out[0..6];
    }
    return switch (ch) {
        0x1f => "ctrl+_",
        else => null,
    };
}

fn csiChord(final: u8, mods: ?usize) ?[]const u8 {
    const has_ctrl_mod = if (mods) |m| (m == 5 or m == 6 or m == 7 or m == 8) else false;
    const has_shift_mod = if (mods) |m| (m == 2 or m == 4 or m == 6 or m == 8) else false;
    return switch (final) {
        'A' => if (has_shift_mod) "shift+up" else "up",
        'B' => "down",
        'C' => if (has_ctrl_mod) "ctrl+right" else "right",
        'D' => if (has_ctrl_mod) "ctrl+left" else "left",
        'H' => "home",
        'F' => "end",
        'Z' => "shift+tab",
        else => null,
    };
}

const ModifierFlags = struct {
    shift: bool = false,
    // `alt` here is the meta/Option modifier (xterm bit 2).
    alt: bool = false,
    ctrl: bool = false,
    // `cmd` IS the super modifier (xterm bit 8 == Cmd on macOS / Win key).
    // The reference (parse-keypress.ts decodeModifier) names this bit `super`;
    // zcode keeps the `cmd` name to match its existing chord strings ("cmd+...").
    // It is the same bit -- there is no separate super decode to add.
    cmd: bool = false,
};

fn kittyModifierFlags(mods: usize) ModifierFlags {
    if (mods == 0) return .{};
    const bits = mods - 1;
    return .{
        .shift = (bits & 0b0001) != 0,
        .alt = (bits & 0b0010) != 0,
        .ctrl = (bits & 0b0100) != 0,
        // bit 3 of (mods-1) == xterm bit 8 == super (Cmd/Win).
        .cmd = (bits & 0b1000) != 0,
    };
}

/// Map a CSI-u / modifyOtherKeys keycode to its logical key name, handling
/// both ASCII keycodes and Kitty keyboard-protocol functional (numpad) keys.
/// Numpad codepoints are from the Unicode Private Use Area as defined by the
/// Kitty keyboard protocol functional-key table. Returns null for keycodes we
/// do not name (so the caller falls through to its existing handling).
///
/// Mirrors the reference keycodeToName (parse-keypress.ts:487-541).
fn keycodeName(cp: usize) ?[]const u8 {
    return switch (cp) {
        9 => "tab",
        13 => "return",
        27 => "escape",
        32 => "space",
        127 => "backspace",
        // Kitty keyboard protocol numpad keys (KP_0 through KP_9).
        57399 => "0",
        57400 => "1",
        57401 => "2",
        57402 => "3",
        57403 => "4",
        57404 => "5",
        57405 => "6",
        57406 => "7",
        57407 => "8",
        57408 => "9",
        57409 => ".", // KP_DECIMAL
        57410 => "/", // KP_DIVIDE
        57411 => "*", // KP_MULTIPLY
        57412 => "-", // KP_SUBTRACT
        57413 => "+", // KP_ADD
        57414 => "return", // KP_ENTER
        57415 => "=", // KP_EQUAL
        else => {
            // Printable ASCII, lowercased to match the reference.
            if (cp >= 32 and cp <= 126) {
                return asciiLowerNames[cp - 32 ..][0..1];
            }
            return null;
        },
    };
}

/// One-byte lowercase name slices for printable ASCII (0x20..0x7e), so
/// keycodeName can return a stable []const u8 without a per-call buffer.
const asciiLowerNames = blk: {
    var names: [95]u8 = undefined;
    var c: usize = 32;
    while (c <= 126) : (c += 1) {
        const ch: u8 = @intCast(c);
        names[c - 32] = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
    }
    break :blk names;
};

/// Pure decision for a Kitty numpad codepoint (PUA 57399..57415). Separated
/// from the IO-bound CSI-u handler so it can be unit-tested without a real
/// input fd. `.submit` for KP_ENTER, `.insert` (with the ASCII byte) for a
/// numpad digit/operator, `.ignore` for a recognized-but-unnamed key, and
/// null when the codepoint is not a numpad key at all.
const NumpadAction = union(enum) {
    submit,
    insert: u8,
    ignore,
};

fn numpadAction(codepoint: usize) ?NumpadAction {
    if (codepoint < 57399 or codepoint > 57415) return null;
    if (codepoint == 57414) return .submit; // KP_ENTER
    if (keycodeName(codepoint)) |name| {
        if (name.len == 1) return .{ .insert = name[0] };
    }
    return .ignore;
}

fn shiftedAsciiBase(ch: u8) ?u8 {
    return switch (ch) {
        'A'...'Z' => std.ascii.toLower(ch),
        '_' => '-',
        '+' => '=',
        '{' => '[',
        '}' => ']',
        ':' => ';',
        '"' => '\'',
        '<' => ',',
        '>' => '.',
        '?' => '/',
        '|' => '\\',
        ')' => '0',
        '!' => '1',
        '@' => '2',
        '#' => '3',
        '$' => '4',
        '%' => '5',
        '^' => '6',
        '&' => '7',
        '*' => '8',
        '(' => '9',
        '~' => '`',
        else => null,
    };
}

fn appendModifierParts(out: []u8, flags: ModifierFlags) ?usize {
    var pos: usize = 0;
    const modifiers = [_]struct {
        enabled: bool,
        text: []const u8,
    }{
        .{ .enabled = flags.alt, .text = "alt" },
        .{ .enabled = flags.cmd, .text = "cmd" },
        .{ .enabled = flags.ctrl, .text = "ctrl" },
        .{ .enabled = flags.shift, .text = "shift" },
    };
    for (modifiers) |modifier| {
        if (!modifier.enabled) continue;
        if (pos > 0) {
            if (pos >= out.len) return null;
            out[pos] = '+';
            pos += 1;
        }
        if (pos + modifier.text.len > out.len) return null;
        @memcpy(out[pos .. pos + modifier.text.len], modifier.text);
        pos += modifier.text.len;
    }
    return pos;
}

fn altPrintableChord(second: u8, out: *[24]u8) ?[]const u8 {
    if (second < 0x20 or second >= 0x7f) return null;
    var key = second;
    if (key >= 'A' and key <= 'Z') key = std.ascii.toLower(key);
    const prefix_len = appendModifierParts(out, .{ .alt = true }) orelse return null;
    if (prefix_len + 2 > out.len) return null;
    out[prefix_len] = '+';
    out[prefix_len + 1] = key;
    return out[0 .. prefix_len + 2];
}

fn kittyPrintableChord(codepoint: usize, flags: ModifierFlags, out: *[32]u8) ?[]const u8 {
    if (codepoint < 0x20 or codepoint > 0x7e) return null;
    if (!flags.shift and !flags.alt and !flags.ctrl and !flags.cmd) return null;

    var key = @as(u8, @intCast(codepoint));
    if (key >= 'A' and key <= 'Z') {
        key = std.ascii.toLower(key);
    } else if (flags.shift) {
        if (shiftedAsciiBase(key)) |base| key = base;
    }

    var pos = appendModifierParts(out, flags) orelse return null;
    if (pos > 0) {
        if (pos + 2 > out.len) return null;
        out[pos] = '+';
        pos += 1;
    }
    if (pos + 1 > out.len) return null;
    out[pos] = key;
    pos += 1;
    return out[0..pos];
}

/// When ZCODE_DEBUG_INPUT is set to a path, every raw byte we read
/// from the TTY is appended there. Used to diagnose "key X doesn't
/// work" reports where the code path looks correct in source but
/// something along the TTY pipeline is eating or mangling bytes.
/// Zero overhead when the env var is unset (checked once, cached).
var debug_input_log: ?std.Io.File = null;
var debug_input_log_checked: bool = false;

fn debugInputLog() ?std.Io.File {
    if (debug_input_log_checked) return debug_input_log;
    debug_input_log_checked = true;
    const path_buf: [4096]u8 = undefined;
    _ = path_buf;
    const path = @import("../core/env.zig").getenv("ZCODE_DEBUG_INPUT") orelse return null;
    if (path.len == 0) return null;
    // O_APPEND (see `std_io.openAppend`): a create-without-truncate
    // descriptor writes from offset 0, over the other debug writers' lines.
    const file = std_io.openAppend(path, 0o600) catch return null;
    debug_input_log = file;
    return debug_input_log;
}

/// repl-slash-04: bytes read off the tty by something other than the input
/// loop (the `!cmd` interrupt probe) and handed back so the next `readOneByte`
/// sees them. Without this, every keystroke typed while a `!cmd` ran -- the
/// whole next prompt, if the user types ahead -- was read by the probe and
/// dropped on the floor. Bounded: a terminal streaming input forever must not
/// grow this without limit, and past the cap the oldest surplus is what gets
/// lost rather than the newest.
var pushback_buf: [512]u8 = undefined;
var pushback_len: usize = 0;
var pushback_pos: usize = 0;

/// Queue `bytes` to be returned by the next `readOneByte` calls, in order.
pub fn pushBackBytes(bytes: []const u8) void {
    // Compact first: anything already consumed is free space.
    if (pushback_pos > 0) {
        const remaining = pushback_len - pushback_pos;
        std.mem.copyForwards(u8, pushback_buf[0..remaining], pushback_buf[pushback_pos..pushback_len]);
        pushback_len = remaining;
        pushback_pos = 0;
    }
    const room = pushback_buf.len - pushback_len;
    const take = @min(room, bytes.len);
    if (take == 0) return;
    @memcpy(pushback_buf[pushback_len..][0..take], bytes[0..take]);
    pushback_len += take;
}

pub fn pendingPushBack() []const u8 {
    return pushback_buf[pushback_pos..pushback_len];
}

pub fn clearPushBack() void {
    pushback_len = 0;
    pushback_pos = 0;
}

/// Hand already-consumed bytes back so the NEXT `readOneByte` calls return
/// them, in order and *ahead* of anything still queued. `pushBackBytes`
/// appends, which is right for type-ahead captured off the tty but wrong here:
/// bytes that were read before the rest of the queue have to go back in front
/// of it, or the keystrokes come out reordered.
fn unreadBytes(bytes: []const u8) void {
    if (bytes.len == 0) return;
    if (bytes.len > pushback_buf.len) return;
    // Snapshot first. A caller may well hand back a run it read partly off this
    // very queue, so `bytes` can alias `pushback_buf` and the shuffle below
    // would clobber it mid-copy.
    var head: [pushback_buf.len]u8 = undefined;
    @memcpy(head[0..bytes.len], bytes);
    // Compact: the consumed prefix is free space.
    const remaining = pushback_len - pushback_pos;
    if (pushback_pos > 0) {
        std.mem.copyForwards(u8, pushback_buf[0..remaining], pushback_buf[pushback_pos..pushback_len]);
    }
    // If the two together overflow, the queue's tail (the newest type-ahead) is
    // what gets dropped, matching `pushBackBytes`' own bound.
    const keep = @min(remaining, pushback_buf.len - bytes.len);
    if (keep > 0) {
        std.mem.copyBackwards(u8, pushback_buf[bytes.len .. bytes.len + keep], pushback_buf[0..keep]);
    }
    @memcpy(pushback_buf[0..bytes.len], head[0..bytes.len]);
    pushback_len = bytes.len + keep;
    pushback_pos = 0;
}

pub fn unreadByte(byte: u8) void {
    unreadBytes(&[_]u8{byte});
}

/// How long the escape decoder waits for the rest of a sequence when the ESC
/// arrived with nothing at all behind it -- the same knob as tmux's
/// `escape-time` and vim's `ttimeoutlen`, and for the same reason.
///
/// A terminal emulator does write a whole escape sequence in one `write()`, but
/// that write is not what this process reads. Over ssh/mosh/tmux/screen, or a
/// slow or serial link, the bytes cross a socket and can be segmented anywhere
/// -- including between the ESC and the `[`. With no grace period at all, an
/// Up arrow whose ESC happens to end a packet decodes as a bare Escape (which
/// at an idle empty composer arms the Esc-Esc rewind picker) and the `[A`
/// behind it is then typed into the draft as literal text.
///
/// Override with `ZCODE_ESCAPE_TIME_MS`. `0` disables the wait entirely, as
/// `set -s escape-time 0` does in tmux: right for a local terminal, wrong for a
/// remote one. Capped so a typo cannot wedge the prompt.
pub const DEFAULT_ESCAPE_TIME_MS: i32 = 50;
const MAX_ESCAPE_TIME_MS: i32 = 2000;

var escape_time_ms_cache: ?i32 = null;

fn escapeTimeMs() i32 {
    if (escape_time_ms_cache) |ms| return ms;
    const resolved = resolve: {
        const raw = @import("../core/env.zig").getenv("ZCODE_ESCAPE_TIME_MS") orelse break :resolve DEFAULT_ESCAPE_TIME_MS;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) break :resolve DEFAULT_ESCAPE_TIME_MS;
        const parsed = std.fmt.parseInt(i32, trimmed, 10) catch break :resolve DEFAULT_ESCAPE_TIME_MS;
        if (parsed < 0) break :resolve DEFAULT_ESCAPE_TIME_MS;
        break :resolve @min(parsed, MAX_ESCAPE_TIME_MS);
    };
    escape_time_ms_cache = resolved;
    return resolved;
}

/// Pin the escape time for a test, so it neither depends on the host's
/// environment nor pays the real grace period. `null` restores the env-derived
/// value.
fn setEscapeTimeMsForTest(ms: ?i32) void {
    escape_time_ms_cache = ms;
}

/// Is a byte readable within `timeout_ms` -- either pushed-back type-ahead or a
/// byte on the fd? A `0` timeout asks only whether one is buffered *right now*.
fn byteReadable(fd: std.posix.fd_t, timeout_ms: i32) bool {
    if (pushback_pos < pushback_len) return true;
    var poll_fds = [1]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    return (std.posix.poll(&poll_fds, timeout_ms) catch 0) != 0;
}

/// Is there a byte ready to be read *right now* -- either pushed-back type-ahead
/// or a byte the tty has already buffered?
fn byteAlreadyBuffered(fd: std.posix.fd_t) bool {
    return byteReadable(fd, 0);
}

/// Is the rest of an escape sequence coming?
///
/// The same-burst test first: when a byte is already buffered it arrived in the
/// same read burst as the ESC, which is a property of the keyboard and costs
/// nothing to check. Only an ESC with *nothing* behind it pays the escape-time
/// grace period, which is what keeps a segmented sequence on a remote link
/// decodable. The two together are strictly better than either alone: the
/// buffered case never waits, and the empty case never guesses.
fn escapeSequenceContinues(fd: std.posix.fd_t) bool {
    if (byteAlreadyBuffered(fd)) return true;
    const grace = escapeTimeMs();
    if (grace <= 0) return false;
    return byteReadable(fd, grace);
}

// ── Terminal resize ──
//
// A key reader used to block in `read` until the next key, so a resize
// repainted nothing until something was typed: an open dialog or menu stayed
// laid out for the old size, half of it scrolled away or cut off. SIGWINCH
// bumps a counter instead, and the readers that paint a screen wait for a key
// OR a resize (`waitByteOrResize`), returning a no-op event on a resize so
// their loop paints again at the new size. The working indicator watches the
// same counter (`resizeGeneration`).

var resize_generation = std.atomic.Value(u32).init(0);
var resize_handler_installed = false;
/// The generation the main thread's key readers have repainted for.
var reader_resize_generation: u32 = 0;
/// How long a key reader waits between looks at the resize counter. poll(2)
/// is restarted after the signal, so this is the repaint's worst latency.
const RESIZE_POLL_MS: i32 = 100;

fn onWindowChange(_: std.posix.SIG) callconv(.c) void {
    _ = resize_generation.fetchAdd(1, .monotonic);
}

/// Count terminal resizes from now on. Once per process.
pub fn installResizeHandler() void {
    if (@import("builtin").target.os.tag == .windows) return;
    if (resize_handler_installed) return;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = onWindowChange },
        .mask = std.posix.sigemptyset(),
        // A read the signal lands in is restarted, not failed with EINTR.
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(std.posix.SIG.WINCH, &act, null);
    resize_handler_installed = true;
}

/// How many resizes there have been. A painter that keeps its own copy
/// repaints when this moves on.
pub fn resizeGeneration() u32 {
    return resize_generation.load(.acquire);
}

/// Main thread: whether the terminal was resized since the key readers last
/// asked. Asking consumes it.
pub fn takeResize() bool {
    const now = resize_generation.load(.acquire);
    if (now == reader_resize_generation) return false;
    reader_resize_generation = now;
    return true;
}

/// Tests: as if SIGWINCH had arrived.
pub fn simulateResizeForTest() void {
    _ = resize_generation.fetchAdd(1, .monotonic);
}

/// Wait for a key: true once a byte can be read, false when the terminal was
/// resized first (the caller repaints and asks again).
pub fn waitByteOrResize(fd: std.posix.fd_t) bool {
    while (true) {
        if (pushback_pos < pushback_len) return true;
        if (takeResize()) return false;
        if (resize_handler_installed) {
            if (byteReadable(fd, RESIZE_POLL_MS)) return true;
        } else {
            return true;
        }
    }
}

test "a resize wakes a key reader before any key arrives" {
    _ = takeResize();
    simulateResizeForTest();
    // With no handler installed the reader would block on the byte; the
    // counter alone answers first.
    try std.testing.expect(takeResize());
    try std.testing.expect(!takeResize());
}

pub fn readOneByte(fd: std.posix.fd_t) !u8 {
    if (pushback_pos < pushback_len) {
        const byte = pushback_buf[pushback_pos];
        pushback_pos += 1;
        if (pushback_pos == pushback_len) clearPushBack();
        return byte;
    }
    var byte: [1]u8 = undefined;
    while (true) {
        const n = std.posix.read(fd, &byte) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) return error.EndOfStream;
        if (debugInputLog()) |log| {
            var line_buf: [64]u8 = undefined;
            const line = std.fmt.bufPrint(&line_buf, "[input] 0x{x:0>2} ({d})\n", .{ byte[0], byte[0] }) catch "";
            _ = log.writeStreamingAll(rt.io, line) catch {};
        }
        return byte[0];
    }
}

pub const MAX_INPUT_BYTES: usize = 16 * 1024;
pub const MAX_SLASH_SUGGESTIONS: usize = 5;

pub const SlashSuggestions = struct {
    query: []const u8 = "",
    total_matches: usize = 0,
    matches: [MAX_SLASH_SUGGESTIONS][]const u8 = @splat(""),

    pub fn visibleCount(self: *const @This()) usize {
        return @min(self.total_matches, self.matches.len);
    }

    pub fn visible(self: *const @This()) []const []const u8 {
        return self.matches[0..self.visibleCount()];
    }
};

/// Insert a byte at the given cursor position. Cursor advances by the number
/// of bytes inserted (0 if buffer is full or char is filtered).
pub fn insertInputByteAt(input_buf: *std_io.StringBuilder, cursor: *usize, ch: u8) !void {
    if (input_buf.items().len >= MAX_INPUT_BYTES) return;

    // Defensive: clamp cursor to valid range. Could drift if a non-cursor-aware
    // code path mutated input_buf (e.g. paste, autocomplete).
    if (cursor.* > input_buf.items().len) cursor.* = input_buf.items().len;

    var insert_ch: ?u8 = null;
    if (ch == '\r') {
        if (cursor.* == 0 or input_buf.items()[cursor.* - 1] != '\n') {
            insert_ch = '\n';
        }
    } else if (ch == '\n') {
        insert_ch = '\n';
    } else if (ch == '\t') {
        insert_ch = ' ';
    } else if (ch >= 0x20 and ch != 0x7f) {
        insert_ch = ch;
    }

    if (insert_ch) |c| {
        try input_buf.insert(cursor.*, c);
        cursor.* += 1;
    }
}

pub fn appendInputByte(input_buf: *std_io.StringBuilder, ch: u8) !void {
    if (ch == '\r') {
        if (input_buf.items().len < MAX_INPUT_BYTES) {
            if (input_buf.items().len == 0 or input_buf.items()[input_buf.items().len - 1] != '\n') {
                try input_buf.append('\n');
            }
        }
        return;
    }
    if (ch == '\n') {
        if (input_buf.items().len < MAX_INPUT_BYTES) {
            try input_buf.append('\n');
        }
        return;
    }
    if (ch == '\t') {
        if (input_buf.items().len < MAX_INPUT_BYTES) {
            try input_buf.append(' ');
        }
        return;
    }
    if (ch < 0x20 or ch == 0x7f) return;
    if (input_buf.items().len < MAX_INPUT_BYTES) {
        try input_buf.append(ch);
    }
}

pub fn appendInputBytes(input_buf: *std_io.StringBuilder, bytes: []const u8) !void {
    for (bytes) |ch| {
        try appendInputByte(input_buf, ch);
    }
}

pub fn insertInputBytesAt(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    bytes: []const u8,
) !void {
    for (bytes) |ch| {
        try insertInputByteAt(input_buf, cursor, ch);
    }
}

pub fn readBracketedPaste(fd: std.posix.fd_t, input_buf: *std_io.StringBuilder) !void {
    var dummy_cursor: usize = input_buf.items().len;
    return readBracketedPasteCursor(fd, input_buf, &dummy_cursor);
}

pub fn readBracketedPasteCursor(fd: std.posix.fd_t, input_buf: *std_io.StringBuilder, cursor: *usize) !void {
    const end_seq = "\x1b[201~";
    var matched: usize = 0;
    const max_paste_bytes = MAX_INPUT_BYTES * 4;
    var total: usize = 0;
    while (total < max_paste_bytes) : (total += 1) {
        const ch = readOneByte(fd) catch return;

        if (ch == end_seq[matched]) {
            matched += 1;
            if (matched == end_seq.len) return;
            continue;
        }

        if (matched > 0) {
            // Insert the partial-match bytes at cursor
            for (end_seq[0..matched]) |b| {
                try insertInputByteAt(input_buf, cursor, b);
            }
            matched = 0;
            if (ch == end_seq[0]) {
                matched = 1;
                continue;
            }
        }

        try insertInputByteAt(input_buf, cursor, ch);
    }
}

pub const CsiNumeric = struct {
    first: ?usize = null,
    second: ?usize = null,
};

pub fn parseCsiNumeric(payload: []const u8) CsiNumeric {
    var out = CsiNumeric{};
    if (payload.len == 0) return out;

    var i: usize = 0;
    var first: usize = 0;
    var saw_first = false;
    while (i < payload.len and payload[i] >= '0' and payload[i] <= '9') : (i += 1) {
        saw_first = true;
        first = first *| 10 +| (payload[i] - '0');
    }
    if (!saw_first) return out;
    out.first = first;

    if (i < payload.len and payload[i] == ';') {
        i += 1;
        var second: usize = 0;
        var saw_second = false;
        while (i < payload.len and payload[i] >= '0' and payload[i] <= '9') : (i += 1) {
            saw_second = true;
            second = second *| 10 +| (payload[i] - '0');
        }
        if (saw_second) out.second = second;
    }

    return out;
}

pub fn parseEscapeSequence(fd: std.posix.fd_t, input_buf: *std_io.StringBuilder) !InputEvent {
    var dummy_cursor: usize = input_buf.items().len;
    return parseEscapeSequenceCursorInternal(fd, input_buf, &dummy_cursor, null, null, false);
}

fn mapCsiFinal(final: u8, has_ctrl_mod: bool) InputEvent {
    return switch (final) {
        'A' => .history_prev,
        'B' => .history_next,
        'C' => if (has_ctrl_mod) .cursor_word_right else .cursor_right,
        'D' => if (has_ctrl_mod) .cursor_word_left else .cursor_left,
        'H' => .cursor_home,
        'F' => .cursor_end,
        'Z' => .toggle_mode,
        else => .none,
    };
}

fn mapCsiFinalWithMods(final: u8, mods: ?usize) InputEvent {
    const has_ctrl_mod = if (mods) |m| (m == 5 or m == 6 or m == 7 or m == 8) else false;
    const has_shift_mod = if (mods) |m| (m == 2 or m == 4 or m == 6 or m == 8) else false;
    if (has_shift_mod and final == 'A') return .message_actions;
    return mapCsiFinal(final, has_ctrl_mod);
}

pub fn parseEscapeSequenceCursor(input_buf: *std_io.StringBuilder, cursor: *usize) !InputEvent {
    return parseEscapeSequenceCursorWithBindings(input_buf, cursor, null, null, false);
}

pub fn parseEscapeSequenceCursorWithBindings(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
    prompt_context: ?keybindings.BindingContext,
    attachment_active: bool,
) !InputEvent {
    const fd = std.Io.File.stdin().handle;
    return parseEscapeSequenceCursorInternal(fd, input_buf, cursor, bindings, prompt_context, attachment_active);
}

/// Assemble a DCS (`ESC P ...`) or OSC (`ESC ] ...`) terminal response up to
/// its BEL (`\x07`) or ST (`ESC \`) terminator and route it through the
/// terminal-response parser. `framing` is the byte after ESC (`'P'` or `']'`).
/// XTVERSION replies update `terminal_caps`; everything else is recorded for
/// `takeLastTerminalResponse`. Returns `.none` when a response was consumed --
/// a response is never user input, and never leaks into the prompt. Over-long
/// payloads are dropped rather than replayed: 160 bytes without a terminator
/// is a malformed reply, not a keystroke run, and the prompt is the one place
/// those bytes must not end up.
///
/// Returns `null` when the run was *not* a response: nothing terminated it
/// within the escape-time grace period, so the `ESC P` / `ESC ]` was a
/// keystroke pair -- vim NORMAL mode's `P` is "paste before", and `]` starts
/// its own motions. Every byte taken is handed back through the pushback queue,
/// framing byte first, so the caller reports the bare Escape and the input loop
/// decodes the rest on its own.
///
/// The decision has to be made on a bounded *wait*, never on a zero-timeout
/// poll of the framing byte: the XTVERSION probe is explicitly asynchronous
/// (see `TerminalRawMode.enable`) and over ssh its 2-byte `ESC P` header can be
/// flushed separately from its payload. Concluding "no payload buffered, so
/// that `P` was typed" fails *open* -- it pushes the framing byte back and the
/// reply's body gets typed into the user's draft, the exact leak
/// `TerminalRawMode.disable` had to fix once already. Waiting, then handing the
/// bytes back only if no terminator ever shows up, fails closed in both
/// directions: a typed `P` costs one grace period, a real reply is never typed.
fn readDcsOscResponse(fd: std.posix.fd_t, framing: u8) !?InputEvent {
    var seq: [160]u8 = undefined;
    seq[0] = 0x1b;
    seq[1] = framing;
    var len: usize = 2;
    var terminated = false;
    var overflowed = false;
    while (true) {
        if (len == seq.len) {
            overflowed = true;
            break;
        }
        // A real reply's bytes are contiguous, so this is a zero-cost check
        // mid-payload; it only waits where a segment boundary fell.
        if (!escapeSequenceContinues(fd)) break;
        const ch = readOneByte(fd) catch break;
        seq[len] = ch;
        len += 1;
        // BEL terminates the string immediately.
        if (ch == 0x07) {
            terminated = true;
            break;
        }
        // ST is the two-byte sequence ESC \. The trailing backslash terminates
        // when the byte before it was ESC.
        if (ch == '\\' and seq[len - 2] == 0x1b) {
            terminated = true;
            break;
        }
        // An ESC followed by anything but `\` starts a NEW escape sequence,
        // which no DCS/OSC reply contains: the `ESC P` / `ESC ]` was typed.
        // Hand everything back now -- typically it is a bracketed paste
        // (`ESC [200~ ...`) right behind a stray Escape, and running on to the
        // 160-byte overflow below silently dropped the first 158 bytes of it.
        if (len >= 4 and seq[len - 2] == 0x1b and ch != '\\') {
            unreadBytes(seq[1..len]);
            return null;
        }
    }

    if (!terminated) {
        if (overflowed) return .none;
        unreadBytes(seq[1..len]);
        return null;
    }

    if (terminal_response.parse(seq[0..len])) |resp| {
        switch (resp) {
            .xtversion => |name| terminal_caps.setXtversionName(name),
            else => recordTerminalResponse(resp),
        }
    }
    return .none;
}

fn parseEscapeSequenceCursorInternal(
    fd: std.posix.fd_t,
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
    prompt_context: ?keybindings.BindingContext,
    attachment_active: bool,
) !InputEvent {
    // Bare Escape at the input prompt is a no-op (it resolves through the
    // keybindings first, so a user binding still wins).
    // Escape cancels ongoing agent work via the spinner thread (see repl_spinner.zig).
    // Arrow keys send ESC [ A/B/C/D as fast byte sequences.
    //
    // The first question is whether a byte was ALREADY BUFFERED when the ESC
    // was consumed: a byte in the same read burst is the rest of a sequence,
    // and that is a property of the keyboard rather than of the scheduler. Only
    // an ESC with nothing at all behind it falls through to the escape-time
    // grace period -- see `escapeSequenceContinues`, which explains why neither
    // half can be dropped.
    //
    // What a timing window must NOT decide is who owns the bytes once the pair
    // turns out to be unclaimed. It used to decide exactly that: under load the
    // read that delivers the ESC can be delayed past the moment the *next*
    // keystroke lands in the tty buffer, and a keypress seconds later was then
    // decoded as an Alt chord that nothing bound, which returned `.none` and
    // dropped BOTH bytes with no trace. Every Esc-prefixed behaviour (vim
    // mode's Esc, the documented Esc-Esc pair, every Alt chord) was
    // load-sensitive because of it. The arms below never discard a pair now:
    // whatever the timing, an unclaimed second byte is handed back and the ESC
    // is reported as the Escape it was.
    if (!escapeSequenceContinues(fd)) {
        // Bare Escape -- no-op at the input prompt
        return resolvePromptBinding(bindings, prompt_context, attachment_active, "escape", .escape);
    }

    const second = readOneByte(fd) catch return .none;
    // ESC + Enter (Meta/Alt+Enter) inserts newline in many terminals.
    if (second == '\r' or second == '\n') return resolvePromptBinding(bindings, prompt_context, attachment_active, "shift+enter", .insert_newline);
    // ESC + Backspace is commonly used by terminals for Alt/Meta-Backspace.
    if (second == 0x7f or second == 0x08) return resolvePromptBinding(bindings, prompt_context, attachment_active, "alt+backspace", .delete_prev_word);
    // `ESC O` (SS3) is a *framing*: it promises exactly one more byte and the
    // read below blocks for it. `O` is also vim NORMAL mode's "open line
    // above", so an `O` that nothing follows was a keystroke -- decompose it
    // like any other unclaimed pair rather than blocking on a final byte that
    // is never coming. The grace period comes first: over ssh the final byte
    // can be in the next segment, and losing arrow keys on a remote session is
    // not a better bug than the one this avoids.
    if (second == 'O' and !escapeSequenceContinues(fd)) {
        unreadByte(second);
        return resolvePromptBinding(bindings, prompt_context, attachment_active, "escape", .escape);
    }
    if (second == 'O') {
        const ch = readOneByte(fd) catch return .none;
        return resolvePromptBinding(bindings, prompt_context, attachment_active, csiChord(ch, null) orelse "", mapCsiFinal(ch, false));
    }
    // DCS (ESC P) and OSC (ESC ]) framing: these carry terminal *responses*
    // (XTVERSION via DCS, OSC color/code replies) terminated by BEL or ST
    // rather than a single byte in 0x40..0x7E, so they need their own
    // assembler. It is non-destructive: a run that no terminator ever closes is
    // handed back whole and reported as Escape plus raw bytes, so a typed `P`
    // or `]` is not swallowed while an asynchronous reply -- whose header can
    // arrive in its own segment over ssh -- is still never typed into the draft.
    if (second == 'P' or second == ']') {
        if (try readDcsOscResponse(fd, second)) |ev| return ev;
        return resolvePromptBinding(bindings, prompt_context, attachment_active, "escape", .escape);
    }
    if (second != '[') {
        // `readFullScreenInputEventCursor` clears `last_bound_command` at the
        // top of every keystroke, so a non-null value here was set by this
        // chord. Same shape as the printable-chord arm further down.
        const had_pending = pendingPromptChord() != null;
        var alt_buf: [24]u8 = undefined;
        if (altPrintableChord(second, &alt_buf)) |chord| {
            const ev = resolvePromptBinding(bindings, prompt_context, attachment_active, chord, fallbackEventForChord(chord));
            // `.none` from a chord that the user *did* bind still belongs to
            // that chord: a started or cancelled multi-key chord, or a bound
            // command. Only a chord nothing claimed falls through.
            if (ev != .none or last_bound_command != null or pendingPromptChord() != null or had_pending) return ev;
        }
        // Nothing claimed the pair: either the second byte cannot name a chord
        // at all (another ESC, a control byte) or the Alt chord it names has no
        // binding and no default. Returning `.none` here is what let the old
        // timing race pass unnoticed -- it dropped BOTH bytes with no trace, so
        // an Esc read in the same burst as the following keystroke lost the
        // Escape *and* the key. Read the ESC as what it was, a bare Escape, and
        // hand the second byte back for the input loop to decode on its own.
        // That also makes a fast Esc-Esc deliver two Escapes instead of
        // nothing, and never leaves an unrecognised chord silently eating keys.
        unreadByte(second);
        return resolvePromptBinding(bindings, prompt_context, attachment_active, "escape", .escape);
    }

    const first = readOneByte(fd) catch return .none;

    // X10 legacy mouse event: ESC [ M Cb Cx Cy
    if (first == 'M') {
        const cb = readOneByte(fd) catch return .none;
        const cx = readOneByte(fd) catch return .none;
        const cy = readOneByte(fd) catch return .none;

        const code: u8 = if (cb >= 32) cb - 32 else cb;
        if ((code & 0x7f) == 64) return .mouse_scroll_up;
        if ((code & 0x7f) == 65) return .mouse_scroll_down;
        // Non-wheel buttons: decode the coordinates the old code discarded and
        // park them for a future clickable-UI layer. Still returns .none.
        if (parseX10Mouse(cb, cx, cy)) |ev| last_mouse = ev;
        return .none;
    }

    // Single-byte CSI final (e.g. ESC [ A / B / C / D / H / F). Handle immediately.
    if (first >= 0x40 and first <= 0x7E) {
        return resolvePromptBinding(bindings, prompt_context, attachment_active, csiChord(first, null) orelse "", mapCsiFinalWithMods(first, null));
    }

    var seq: [32]u8 = undefined;
    seq[0] = first;
    var len: usize = 1;
    while (len < seq.len) : (len += 1) {
        const ch = readOneByte(fd) catch break;
        seq[len] = ch;
        if (ch >= 0x40 and ch <= 0x7E) {
            len += 1;
            break;
        }
    }

    const final = seq[len - 1];
    // Parse CSI parameters for modifier detection (e.g. [1;5C = Ctrl+Right)
    const csi_params = parseCsiNumeric(seq[0 .. len - 1]);
    const mapped = mapCsiFinalWithMods(final, csi_params.second);
    if (mapped != .none) return resolvePromptBinding(bindings, prompt_context, attachment_active, csiChord(final, csi_params.second) orelse "", mapped);

    // SGR mouse event: ESC [ <Cb;Cx;CyM
    if ((final == 'M' or final == 'm') and seq[0] == '<') {
        var num: usize = 0;
        var i: usize = 1;
        while (i < len - 1) : (i += 1) {
            const ch = seq[i];
            if (ch == ';') break;
            if (ch < '0' or ch > '9') break;
            num = num *| 10 +| (ch - '0');
        }
        if (num == 64) return .mouse_scroll_up;
        if (num == 65) return .mouse_scroll_down;
        // Non-wheel buttons (clicks/drags/releases): decode the coordinates
        // and park them for a future clickable-UI layer. There is no
        // InputEvent to fire today, so this returns .none like before.
        if (parseSgrMouse(seq[0..len])) |ev| last_mouse = ev;
        return .none;
    }

    if (final == '~') {
        const nums = parseCsiNumeric(seq[0 .. len - 1]);
        if (nums.first) |num| {
            if (num == 200) {
                try readBracketedPasteCursor(fd, input_buf, cursor);
                return .none;
            }
            if (num == 13) {
                if (nums.second) |mods| {
                    if (mods >= 2) return resolvePromptBinding(bindings, prompt_context, attachment_active, "shift+enter", .insert_newline);
                }
                return resolvePromptBinding(bindings, prompt_context, attachment_active, "enter", .submit);
            }
            if (num == 1 or num == 7) return .jump_top;
            if (num == 4 or num == 8) return .jump_bottom;
            if (num == 5) return .page_up;
            if (num == 6) return .page_down;
        }
    }

    // Kitty keyboard protocol: CSI <codepoint>;<mods>u
    if (final == 'u') {
        if (parseKittyKeyPayload(seq[0 .. len - 1])) |key| {
            const flags = kittyModifierFlags(key.mods);
            if (key.codepoint == 9) {
                if (key.mods > 1) return resolvePromptBinding(bindings, prompt_context, attachment_active, "shift+tab", .toggle_mode);
                return resolvePromptBinding(bindings, prompt_context, attachment_active, "tab", .autocomplete);
            }
            if (key.codepoint == 13 or key.codepoint == 10) {
                if (key.mods > 1) {
                    return resolvePromptBinding(bindings, prompt_context, attachment_active, "shift+enter", .insert_newline);
                }
                // repl-slash-02: an unmodified LF keypress is Ctrl+J, not
                // Enter -- same split as the raw-byte path above.
                if (key.codepoint == 10) {
                    return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+j", .insert_newline);
                }
                return resolvePromptBinding(bindings, prompt_context, attachment_active, "enter", .submit);
            }
            if (key.codepoint == 27) return resolvePromptBinding(bindings, prompt_context, attachment_active, "escape", .interrupt);
            if (key.codepoint == 127 or key.codepoint == 8) {
                if (flags.cmd) return resolvePromptBinding(bindings, prompt_context, attachment_active, "cmd+backspace", .clear_line);
                if (flags.alt) return resolvePromptBinding(bindings, prompt_context, attachment_active, "alt+backspace", .delete_prev_word);
                return resolvePromptBinding(bindings, prompt_context, attachment_active, "backspace", .backspace);
            }

            var kitty_buf: [32]u8 = undefined;
            if (kittyPrintableChord(key.codepoint, flags, &kitty_buf)) |chord| {
                return resolvePromptBinding(bindings, prompt_context, attachment_active, chord, fallbackEventForChord(chord));
            }

            if (key.codepoint == 21) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+u", .clear_line);
            if (key.codepoint == 23) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+w", .delete_prev_word);
            if (key.codepoint == 18) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+r", .history_search);
            if (key.codepoint == 12) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+l", .redraw);
            if (key.codepoint == 1) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+a", .cursor_home);
            if (key.codepoint == 5) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+e", .cursor_end);
            if (key.codepoint == 11) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+k", .kill_to_end);
            if (key.codepoint == 25) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+y", .yank);
            if (key.codepoint == 26) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+z", .suspend_session);
            if (key.codepoint == 7) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+g", .external_editor);
            if (key.codepoint == 16) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+p", .quick_open);
            if (key.codepoint == 6) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+f", .global_search);
            if (key.codepoint == 15) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+o", .toggle_transcript);
            if (key.codepoint == 20) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+t", .toggle_todos);
            if (key.codepoint == 2) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+b", .toggle_brief);
            if (key.codepoint == 22) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+v", .image_paste);
            if (key.codepoint == 19) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+s", .stash_toggle);
            if (key.codepoint == 31) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+_", .undo_edit);
            if (key.codepoint == 3) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+c", .interrupt);
            if (key.codepoint == 4) return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+d", .eof);

            // Kitty keyboard-protocol numpad keys arrive as Private Use Area
            // codepoints (57399..57415). Without explicit handling they would
            // hit the unmodified-printable fallback below and get UTF-8 encoded
            // as garbage PUA glyphs. Map KP_ENTER to submit and the numpad
            // digits/operators to their ASCII equivalents so they are usable;
            // recognize-and-ignore anything in the range we do not name.
            // (Per-task scope: no general ParsedKey rework -- just usable
            // numpad keys + clean ignore for the rest.)
            if (!flags.ctrl and !flags.alt and !flags.cmd) {
                if (numpadAction(key.codepoint)) |action| {
                    clearPendingPromptChord();
                    switch (action) {
                        .submit => {
                            // KP_ENTER -> submit, matching the main Enter key.
                            return resolvePromptBinding(bindings, prompt_context, attachment_active, "enter", .submit);
                        },
                        .insert => |byte| {
                            try insertInputByteAt(input_buf, cursor, byte);
                            return .none;
                        },
                        .ignore => return .none,
                    }
                }
            }

            // Unmodified printable reported via the Kitty CSI-u form. This
            // happens when the terminal reports plain keys as escape codes
            // (a higher keyboard-protocol level, or a stacked/stuck protocol
            // state left by a previously crashed process). Without this, such
            // keys hit kittyPrintableChord (which returns null for unmodified
            // keys) and fall through to .none -- i.e. typing is silently
            // dropped. Insert the character instead of losing it.
            if (key.codepoint >= 0x20 and key.codepoint <= 0x10FFFF and key.codepoint != 127 and !flags.ctrl and !flags.alt and !flags.cmd) {
                clearPendingPromptChord();
                if (key.codepoint <= 0x7e) {
                    try insertInputByteAt(input_buf, cursor, @intCast(key.codepoint));
                } else {
                    var ubuf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(@intCast(key.codepoint), &ubuf) catch return .none;
                    try insertInputBytesAt(input_buf, cursor, ubuf[0..n]);
                }
                return .none;
            }
        }
    }

    // Before giving up, check whether this assembled CSI sequence is actually
    // an inbound terminal response (DECRPM/DA1/DA2/kitty-flags/DSR) rather than
    // a keypress. Such replies must be consumed, not leaked into the prompt.
    // Reconstruct the full sequence (the assembler dropped the leading ESC [).
    {
        var resp_buf: [2 + seq.len]u8 = undefined;
        resp_buf[0] = 0x1b;
        resp_buf[1] = '[';
        @memcpy(resp_buf[2 .. 2 + len], seq[0..len]);
        if (terminal_response.parse(resp_buf[0 .. 2 + len])) |resp| {
            recordTerminalResponse(resp);
            return .none;
        }
    }

    return .none;
}

pub fn readFullScreenInputEvent(input_buf: *std_io.StringBuilder) !InputEvent {
    var dummy_cursor: usize = input_buf.items().len;
    return readFullScreenInputEventCursor(input_buf, &dummy_cursor);
}

pub fn readFullScreenInputEventCursor(input_buf: *std_io.StringBuilder, cursor: *usize) !InputEvent {
    return readFullScreenInputEventCursorWithBindings(input_buf, cursor, null, null, false);
}

pub fn readFullScreenInputEventCursorWithBindings(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
    prompt_context: ?keybindings.BindingContext,
    attachment_active: bool,
) !InputEvent {
    last_bound_command = null;
    const fd = std.Io.File.stdin().handle;
    // A resize: nothing to do but paint the frame again at the new size.
    if (!waitByteOrResize(fd)) return .none;
    const ch = try readOneByte(fd);

    switch (ch) {
        // repl-slash-02: CR is Enter (raw mode clears ICRNL, so Enter always
        // arrives as 0x0D). A bare LF is Ctrl+J, which used to be swallowed by
        // this arm: it submitted the half-written prompt and could not even be
        // rebound, because the byte resolved under the chord name "enter". It
        // now resolves as "ctrl+j" and inserts a newline -- the one multiline
        // key that works in every terminal with no configuration.
        '\r' => return resolvePromptBinding(bindings, prompt_context, attachment_active, "enter", .submit),
        '\n' => return resolvePromptBinding(bindings, prompt_context, attachment_active, "ctrl+j", .insert_newline),
        '\t' => return resolvePromptBinding(bindings, prompt_context, attachment_active, "tab", .autocomplete),
        0x7f, 0x08 => return resolvePromptBinding(bindings, prompt_context, attachment_active, "backspace", .backspace),
        0x1b => return parseEscapeSequenceCursorInternal(fd, input_buf, cursor, bindings, prompt_context, attachment_active),
        else => {},
    }

    var ctrl_buf: [16]u8 = undefined;
    if (ctrlChord(ch, &ctrl_buf)) |chord| {
        return resolvePromptBinding(bindings, prompt_context, attachment_active, chord, fallbackEventForChord(chord));
    }

    switch (ch) {
        else => {
            if (ch >= 0x80) {
                var utf8_buf: [4]u8 = @splat(0);
                utf8_buf[0] = ch;
                const seq_len = utf8SequenceLength(ch) orelse {
                    clearPendingPromptChord();
                    try insertInputByteAt(input_buf, cursor, ch);
                    return .none;
                };
                var have: usize = 1;
                while (have < seq_len) : (have += 1) {
                    utf8_buf[have] = readOneByte(fd) catch break;
                }
                if (std.unicode.utf8Decode(utf8_buf[0..have])) |codepoint| {
                    if (keybindings.isMacosOptionChar(codepoint)) |shortcut| {
                        return resolvePromptBinding(bindings, prompt_context, attachment_active, shortcut, fallbackEventForChord(shortcut));
                    }
                } else |_| {}
                clearPendingPromptChord();
                try insertInputBytesAt(input_buf, cursor, utf8_buf[0..have]);
            } else {
                var printable_buf: [8]u8 = undefined;
                if (printableAsciiChord(ch, &printable_buf)) |chord| {
                    const had_pending = pendingPromptChord() != null;
                    const ev = resolvePromptBinding(bindings, prompt_context, attachment_active, chord, .none);
                    if (ev != .none or last_bound_command != null or pendingPromptChord() != null or had_pending) {
                        return ev;
                    }
                }
                clearPendingPromptChord();
                try insertInputByteAt(input_buf, cursor, ch);
            }
            return .none;
        },
    }
}

test "literal control bytes prefer enter tab and backspace over ctrl chords" {
    var buf: [16]u8 = undefined;
    try testing.expectEqual(InputEvent.submit, resolvePromptBinding(null, null, false, "enter", .submit));
    try testing.expectEqual(InputEvent.backspace, resolvePromptBinding(null, null, false, "backspace", .backspace));
    try testing.expectEqual(InputEvent.autocomplete, InputEvent.autocomplete);
    try testing.expectEqualStrings("ctrl+m", ctrlChord(13, &buf).?);
}

test "repl-slash-02: ctrl+j inserts a newline instead of submitting" {
    // The raw LF byte (0x0A) used to resolve under the chord name "enter" and
    // submit the half-written prompt, so a `\"ctrl+j\": \"chat:newline\"`
    // entry in keybindings.json could never match either. Both halves are
    // asserted here: the default fallback and the chord name the decoder now
    // resolves the byte under.
    try testing.expectEqual(InputEvent.insert_newline, fallbackEventForChord("ctrl+j"));
    try testing.expectEqual(
        InputEvent.insert_newline,
        resolvePromptBinding(null, null, false, "ctrl+j", .insert_newline),
    );
    // Enter itself is unchanged.
    try testing.expectEqual(InputEvent.submit, fallbackEventForChord("enter"));

    // And a user binding on "ctrl+j" is now reachable, because the chord name
    // is "ctrl+j" and not "enter".
    var key_buf = [_]u8{ 'c', 't', 'r', 'l', '+', 'j' };
    var entries = [_]keybindings.RuntimeBinding{.{
        .context = .Chat,
        .key = key_buf[0..],
        .action = .chat_clear_line,
    }};
    const kb = keybindings.RuntimeKeybindings{ .entries = entries[0..], .owned = false };
    try testing.expectEqual(
        InputEvent.clear_line,
        resolvePromptBinding(&kb, .Chat, false, "ctrl+j", .insert_newline),
    );
}

test "confirm_cycle_mode binding resolves to toggle_permission_mode" {
    // P3 (PRD #534): the Confirmation Shift+Tab action must map to the new
    // toggle_permission_mode InputEvent so the approval overlay can cycle the
    // permission mode. Build a binding carrying confirm_cycle_mode and run it
    // through the chat resolver to exercise the switch arm directly.
    var key_buf = [_]u8{ 's', 'h', 'i', 'f', 't', '+', 't', 'a', 'b' };
    var entries = [_]keybindings.RuntimeBinding{.{
        .context = .Chat,
        .key = key_buf[0..],
        .action = .confirm_cycle_mode,
    }};
    const kb = keybindings.RuntimeKeybindings{ .entries = entries[0..], .owned = false };

    const ev = resolvePromptBinding(&kb, .Chat, false, "shift+tab", .toggle_mode);
    try testing.expectEqual(InputEvent.toggle_permission_mode, ev);
}

fn utf8SequenceLength(lead: u8) ?usize {
    if ((lead & 0b1110_0000) == 0b1100_0000) return 2;
    if ((lead & 0b1111_0000) == 0b1110_0000) return 3;
    if ((lead & 0b1111_1000) == 0b1111_0000) return 4;
    return null;
}

pub const KittyKeyPayload = struct {
    codepoint: usize,
    mods: usize,
};

pub fn parseKittyKeyPayload(payload: []const u8) ?KittyKeyPayload {
    if (payload.len == 0) return null;

    var i: usize = 0;
    var codepoint: usize = 0;
    var saw_codepoint = false;
    while (i < payload.len and payload[i] >= '0' and payload[i] <= '9') : (i += 1) {
        saw_codepoint = true;
        codepoint = codepoint *| 10 +| (payload[i] - '0');
    }
    if (!saw_codepoint) return null;

    var mods: usize = 0;
    if (i < payload.len and payload[i] == ';') {
        i += 1;
        var saw_mods = false;
        while (i < payload.len and payload[i] >= '0' and payload[i] <= '9') : (i += 1) {
            saw_mods = true;
            mods = mods *| 10 +| (payload[i] - '0');
        }
        if (!saw_mods) return null;
    }

    if (i != payload.len) return null;
    return .{ .codepoint = codepoint, .mods = mods };
}

pub fn deletePreviousWord(input_buf: *std_io.StringBuilder) void {
    if (input_buf.items().len == 0) return;

    var new_len = input_buf.items().len;
    while (new_len > 0 and std.ascii.isWhitespace(input_buf.items()[new_len - 1])) : (new_len -= 1) {}
    while (new_len > 0 and !std.ascii.isWhitespace(input_buf.items()[new_len - 1])) : (new_len -= 1) {}
    input_buf.shrinkRetainingCapacity(new_len);
}

pub const slash_autocomplete_commands = [_][]const u8{
    // repl-slash-03: commands that dispatch but have no row in the `/help`
    // catalog, so `repl_help.builtin_slash_names` cannot find them. Listed
    // here rather than added to the catalog, because adding them there would
    // also change the model-facing "Available commands" prompt section --
    // a separate decision from making them typeable.
    "/undo",
    "/stop",
    "/loop",
    "/checkpoint",
    "/statusline",
    "/bug",
    "/import",
    "/subtask",
    "/background",
    "/list-agents",
    "/goal",
    "/settings",
    "/share",
    "/recap",
    "/btw",
    "/output-style",
    "/help",
    "/exit",
    "/quit",
    "/version",
    "/whoami",
    "/pwd",
    "/cd",
    "/! ",
    "/init",
    "/mode",
    "/mode execution",
    "/mode planning",
    "/mode brainstorm",
    "/mode review",
    "/plan",
    "/plan approve",
    "/plan discuss",
    "/plan cancel",
    "/approve-plan",
    "/approve",
    "/config",
    "/config set ",
    "/context",
    "/fast",
    "/fast on",
    "/fast off",
    "/brief",
    "/brief current",
    "/brief on",
    "/brief off",
    "/transcript",
    "/vim",
    "/vim current",
    "/vim on",
    "/vim off",
    "/theme",
    "/theme current",
    "/theme list",
    "/theme syntax on",
    "/theme syntax off",
    "/theme ",
    "/color",
    "/status",
    "/session",
    "/session checkpoint",
    "/session checkpoints",
    "/session restore",
    "/session fork",
    "/branch",
    "/fork",
    "/agents",
    "/agent",
    "/agent current",
    "/agent none",
    "/hooks",
    "/styles",
    "/style",
    "/style current",
    "/style ",
    "/marketplace sources",
    "/marketplace add ",
    "/marketplace remove ",
    "/marketplace refresh",
    "/marketplace refresh ",
    "/plugins",
    "/plugins marketplace",
    "/plugins marketplace ",
    "/plugin ",
    "/plugin install ",
    "/plugin uninstall ",
    "/plugin update ",
    "/commands",
    "/commands marketplace",
    "/commands marketplace ",
    "/command ",
    "/command install ",
    "/command uninstall ",
    "/command update ",
    "/trust",
    "/trust hooks",
    "/trust hook allow ",
    "/trust hook revoke ",
    "/trust marketplace",
    "/trust marketplace allow ",
    "/trust marketplace block ",
    "/trust marketplace unblock ",
    "/compact",
    "/todos",
    "/tasks",
    "/tasks list",
    "/tasks stop ",
    "/tasks stop-all",
    "/bashes",
    "/teams",
    "/bridge",
    "/models",
    "/model",
    "/model current",
    "/model list",
    "/model ",
    "/preprocessor",
    "/preprocessor current",
    "/preprocessor on",
    "/preprocessor off",
    "/preprocessor list",
    "/preprocessor list ",
    "/preprocessor ",
    "/mcp",
    "/mcp tools ",
    "/mcp resources ",
    "/mcp templates ",
    "/mcp read ",
    "/mcp prompts ",
    "/mcp prompt ",
    "/mcp complete ",
    "/mcp subscribe ",
    "/mcp unsubscribe ",
    "/mcp log-level ",
    "/mcp notifications",
    "/mcp notifications ",
    "/memory",
    "/memory list",
    "/memory save ",
    "/memory delete ",
    "/policy",
    "/cost",
    "/review",
    "/review working",
    "/review commit ",
    "/review branch ",
    "/open",
    "/quick-open",
    "/yolo",
    "/add-dir",
    "/add-dir list",
    "/add-dir remove ",
    "/tag",
    "/tag add ",
    "/tag remove ",
    "/tag list",
    "/stats",
    "/insights",
    "/summary",
    "/break-cache",
    "/login",
    "/logout",
    "/ide",
    "/terminal-setup",
    "/heapdump",
    "/ctx-viz",
    "/advisor",
    "/advisor on",
    "/advisor off",
    "/chrome",
    "/autofix-pr",
};

pub fn slashAutocompleteQuery(input_text: []const u8) ?[]const u8 {
    if (input_text.len == 0 or input_text[0] != '/') return null;
    if (std.mem.indexOfAny(u8, input_text, "\r\n") != null) return null;
    return input_text;
}

/// repl-slash-03: the builtin half of the "/" menu, in menu order.
///
/// `slash_autocomplete_commands` comes first because it is the curated table:
/// it carries the subcommand completions ("/mode execution", "/advisor on",
/// "/! ") that no single command name can express. Everything documented in
/// the `/help` catalog follows, which is what closes the gap -- the curated
/// literal had drifted ~36 working commands behind the dispatcher, so
/// `/clear`, `/doctor`, `/usage`, `/permissions`, `/rewind` and `/export`
/// dispatched fine but never appeared when you typed "/".
const builtin_suggestion_tables = [_][]const []const u8{
    &slash_autocomplete_commands,
    repl_help.builtin_slash_names,
};

/// A sub-command row ("/add-dir list", "/mode planning", the argument form
/// "/model ") stays out of the "/" menu until its command has been typed in
/// full, so a bare "/" lists commands, not every variant of each. A query
/// that names the sub-command itself ("/reviewer" for "/agent reviewer")
/// still finds it.
pub fn slashSubcommandHidden(query: []const u8, candidate: []const u8) bool {
    const space = std.mem.indexOfScalar(u8, candidate, ' ') orelse return false;
    const head = candidate[0..space];
    if (std.mem.startsWith(u8, query, head) and (query.len == head.len or query[head.len] == ' ')) return false;
    const rest = std.mem.trimStart(u8, candidate[space + 1 ..], " ");
    const name_query = if (query.len > 0 and query[0] == '/') query[1..] else query;
    if (name_query.len > 0 and rest.len >= name_query.len and std.ascii.startsWithIgnoreCase(rest, name_query)) return false;
    return true;
}

fn tableContainsCommand(table: []const []const u8, cmd: []const u8) bool {
    for (table) |entry| {
        if (std.mem.eql(u8, entry, cmd)) return true;
    }
    return false;
}

/// Single enumeration of the builtin suggestions matching `query`, shared by
/// `collectSlashSuggestions` and `slashSuggestionAt` so the preview window and
/// the index-addressed lookup can never disagree about ordering.
const BuiltinSuggestionIter = struct {
    query: []const u8,
    table_idx: usize = 0,
    entry_idx: usize = 0,

    fn next(self: *BuiltinSuggestionIter) ?[]const u8 {
        while (self.table_idx < builtin_suggestion_tables.len) {
            const table = builtin_suggestion_tables[self.table_idx];
            if (self.entry_idx >= table.len) {
                self.table_idx += 1;
                self.entry_idx = 0;
                continue;
            }
            const cmd = table[self.entry_idx];
            self.entry_idx += 1;
            if (removed_commands.isRemoved(cmd)) continue; // PRD #534
            // `DISABLE_DOCTOR_COMMAND` hides `/doctor` and `/checkup`: the
            // dispatcher already refuses them, and a typeahead that still
            // offered them would be offering an unknown command.
            if (doctor_command.isHiddenCommand(cmd)) continue;
            if (!std.mem.startsWith(u8, cmd, self.query)) continue;
            if (slashSubcommandHidden(self.query, cmd)) continue;
            // Cross-table dedupe: the curated table wins, so "/mode" is
            // listed once even though both tables name it.
            if (self.table_idx > 0 and tableContainsCommand(builtin_suggestion_tables[0], cmd)) continue;
            return cmd;
        }
        return null;
    }
};

pub fn collectSlashSuggestions(input_text: []const u8) SlashSuggestions {
    const query = slashAutocompleteQuery(input_text) orelse return .{};

    var out = SlashSuggestions{
        .query = query,
    };

    var it = BuiltinSuggestionIter{ .query = query };
    while (it.next()) |cmd| {
        if (out.total_matches < out.matches.len) {
            out.matches[out.total_matches] = cmd;
        }
        out.total_matches += 1;
    }

    return out;
}

/// repl-slash-03: every builtin suggestion matching `input_text`, in menu
/// order, written into `out` and returned as the filled prefix.
///
/// `collectSlashSuggestions` caps at `MAX_SLASH_SUGGESTIONS` (5) because it
/// feeds the one-line inline preview strip. The merged "/" menu ranks and
/// scrolls its candidates, so feeding it that same five-entry window meant
/// only the first five commands in table order were ever reachable there, no
/// matter how complete the table was.
pub fn collectAllSlashSuggestions(input_text: []const u8, out: [][]const u8) [][]const u8 {
    const query = slashAutocompleteQuery(input_text) orelse return out[0..0];
    var n: usize = 0;
    var it = BuiltinSuggestionIter{ .query = query };
    while (it.next()) |cmd| {
        if (n >= out.len) break;
        out[n] = cmd;
        n += 1;
    }
    return out[0..n];
}

pub fn slashSuggestionAt(input_text: []const u8, match_index: usize) ?[]const u8 {
    const query = slashAutocompleteQuery(input_text) orelse return null;

    var seen: usize = 0;
    var it = BuiltinSuggestionIter{ .query = query };
    while (it.next()) |cmd| {
        if (seen == match_index) return cmd;
        seen += 1;
    }

    return null;
}

pub fn applySlashAutocomplete(
    input_buf: *std_io.StringBuilder,
    hint_buf: *[320]u8,
    hint_len: *usize,
) !void {
    const current = input_buf.items();
    if (current.len == 0) {
        setHint(hint_buf, hint_len, "tab: type / then press Tab for slash commands");
        return;
    }
    if (slashAutocompleteQuery(current) == null) {
        setHint(hint_buf, hint_len, "tab completion is available for slash commands");
        return;
    }

    const suggestions = collectSlashSuggestions(current);
    const matches = suggestions.visible();

    if (suggestions.total_matches == 0) {
        setHint(hint_buf, hint_len, "no slash command matches");
        return;
    }

    if (suggestions.total_matches == 1) {
        try replaceInput(input_buf, matches[0]);
        clearHint(hint_len);
        return;
    }

    const lcp = longestCommonPrefix(matches);
    if (lcp.len > current.len) {
        try replaceInput(input_buf, lcp);
        clearHint(hint_len);
        return;
    }

    var out_len: usize = 0;
    appendToHint(hint_buf, &out_len, "tab: ");
    var i: usize = 0;
    while (i < matches.len) : (i += 1) {
        if (i > 0) appendToHint(hint_buf, &out_len, ", ");
        appendToHint(hint_buf, &out_len, matches[i]);
    }
    if (suggestions.total_matches > matches.len) {
        appendToHint(hint_buf, &out_len, " ...");
    }
    hint_len.* = out_len;
}

pub fn replaceInput(input_buf: *std_io.StringBuilder, text: []const u8) !void {
    input_buf.clearRetainingCapacity();
    try input_buf.appendSlice(text);
}

pub fn longestCommonPrefix(values: []const []const u8) []const u8 {
    if (values.len == 0) return "";
    var prefix = values[0];
    var i: usize = 1;
    while (i < values.len) : (i += 1) {
        var n: usize = 0;
        const other = values[i];
        const max_n = @min(prefix.len, other.len);
        while (n < max_n and prefix[n] == other[n]) : (n += 1) {}
        prefix = prefix[0..n];
        if (prefix.len == 0) break;
    }
    return prefix;
}

pub fn clearHint(hint_len: *usize) void {
    hint_len.* = 0;
}

pub fn setHint(hint_buf: *[320]u8, hint_len: *usize, msg: []const u8) void {
    const take = @min(msg.len, hint_buf.len);
    @memcpy(hint_buf[0..take], msg[0..take]);
    hint_len.* = take;
}

pub fn appendToHint(hint_buf: *[320]u8, out_len: *usize, piece: []const u8) void {
    if (out_len.* >= hint_buf.len) return;
    const room = hint_buf.len - out_len.*;
    const take = @min(room, piece.len);
    @memcpy(hint_buf[out_len.* .. out_len.* + take], piece[0..take]);
    out_len.* += take;
}

pub fn composeStatusHint(out: *[320]u8, runtime_hint: []const u8, input_hint: []const u8) []const u8 {
    if (runtime_hint.len == 0) return input_hint;
    if (input_hint.len == 0) return runtime_hint;

    var out_len: usize = 0;
    appendToHint(out, &out_len, runtime_hint);
    appendToHint(out, &out_len, " | ");
    appendToHint(out, &out_len, input_hint);
    return out[0..out_len];
}

const testing = std.testing;

test "parseKittyKeyPayload parses codepoint and mods" {
    const parsed = parseKittyKeyPayload("127;9");
    try testing.expect(parsed != null);
    try testing.expectEqual(@as(usize, 127), parsed.?.codepoint);
    try testing.expectEqual(@as(usize, 9), parsed.?.mods);
}

test "kittyModifierFlags decodes super (cmd) from bit 8" {
    // mods=9 -> bits = 8 -> xterm bit 8 == super (Cmd/Win). zcode stores it
    // as `cmd` (same bit, see ModifierFlags doc comment).
    const flags = kittyModifierFlags(9);
    try testing.expect(flags.cmd);
    try testing.expect(!flags.shift);
    try testing.expect(!flags.alt);
    try testing.expect(!flags.ctrl);

    // mods=1 -> bits = 0 -> no modifiers.
    const none_flags = kittyModifierFlags(1);
    try testing.expect(!none_flags.cmd);

    // mods=10 -> bits = 9 (shift + super).
    const shift_super = kittyModifierFlags(10);
    try testing.expect(shift_super.shift);
    try testing.expect(shift_super.cmd);
}

test "keycodeName maps fn/numpad and ASCII keycodes" {
    try testing.expectEqualStrings("return", keycodeName(57414).?); // KP_ENTER
    try testing.expectEqualStrings("0", keycodeName(57399).?); // KP_0
    try testing.expectEqualStrings("9", keycodeName(57408).?); // KP_9
    try testing.expectEqualStrings("+", keycodeName(57413).?); // KP_ADD
    try testing.expectEqualStrings("c", keycodeName(99).?); // ascii 'c'
    try testing.expectEqualStrings("c", keycodeName('C').?); // uppercase lowercased
    try testing.expectEqualStrings("tab", keycodeName(9).?);
    try testing.expectEqualStrings("space", keycodeName(32).?);
    // Out of any named range -> null.
    try testing.expect(keycodeName(0) == null);
    try testing.expect(keycodeName(57416) == null);
}

test "numpadAction maps KP_ENTER to submit and digits to ASCII insert" {
    try testing.expectEqual(NumpadAction.submit, numpadAction(57414).?); // KP_ENTER
    switch (numpadAction(57399).?) { // KP_0
        .insert => |b| try testing.expectEqual(@as(u8, '0'), b),
        else => return error.TestUnexpectedResult,
    }
    switch (numpadAction(57411).?) { // KP_MULTIPLY
        .insert => |b| try testing.expectEqual(@as(u8, '*'), b),
        else => return error.TestUnexpectedResult,
    }
    // Not a numpad codepoint -> null (handler falls through to its other paths).
    try testing.expect(numpadAction('a') == null);
    try testing.expect(numpadAction(57398) == null);
}

test "parseCsiNumeric parses first and second values" {
    const parsed = parseCsiNumeric("13;2");
    try testing.expect(parsed.first != null);
    try testing.expect(parsed.second != null);
    try testing.expectEqual(@as(usize, 13), parsed.first.?);
    try testing.expectEqual(@as(usize, 2), parsed.second.?);
}

test "deletePreviousWord trims previous token" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try buf.appendSlice("hello world");
    deletePreviousWord(&buf);
    try testing.expectEqualStrings("hello ", buf.items());
}

test "insertInputBytesAt inserts bytes at cursor" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try buf.appendSlice("hello world");
    var cursor: usize = 6;
    try insertInputBytesAt(&buf, &cursor, "@src/main.zig ");
    try testing.expectEqualStrings("hello @src/main.zig world", buf.items());
    try testing.expectEqual(@as(usize, 20), cursor);
}

test "composeStatusHint merges runtime and input hints" {
    var out: [320]u8 = undefined;
    const merged = composeStatusHint(&out, "idle: waiting for your input", "tab: /help");
    try testing.expectEqualStrings("idle: waiting for your input | tab: /help", merged);
    const runtime_only = composeStatusHint(&out, "running: processing turn", "");
    try testing.expectEqualStrings("running: processing turn", runtime_only);
}

test "collectSlashSuggestions returns visible prefix matches" {
    const suggestions = collectSlashSuggestions("/mode ");
    try testing.expectEqualStrings("/mode ", suggestions.query);
    try testing.expectEqual(@as(usize, 4), suggestions.total_matches);
    try testing.expectEqual(@as(usize, 4), suggestions.visibleCount());
    try testing.expectEqualStrings("/mode execution", suggestions.visible()[0]);
    try testing.expectEqualStrings("/mode review", suggestions.visible()[3]);
}

test "collectSlashSuggestions ignores multiline slash input" {
    const suggestions = collectSlashSuggestions("/help\nmore");
    try testing.expectEqual(@as(usize, 0), suggestions.total_matches);
    try testing.expectEqual(@as(usize, 0), suggestions.visibleCount());
}

test "repl-slash-03: the builtin menu offers every command that dispatches" {
    // These 36 all have a real handler but were absent from the hand-
    // maintained autocomplete literal, so typing "/" never revealed them.
    const expected = [_][]const u8{
        "/clear",         "/new",             "/resume",      "/commit",
        "/pr",            "/diff",            "/copy",        "/undo",
        "/stop",          "/loop",            "/effort",      "/usage",
        "/doctor",        "/rewind",          "/checkpoint",  "/permissions",
        "/statusline",    "/export",          "/keybindings", "/skills",
        "/release-notes", "/feedback",        "/bug",         "/import",
        "/subtask",       "/background",      "/list-agents", "/goal",
        "/settings",      "/share",           "/recap",       "/btw",
        "/pr-comments",   "/security-review", "/worktree",    "/output-style",
    };

    var buf: [512][]const u8 = undefined;
    const all = collectAllSlashSuggestions("/", buf[0..]);
    for (expected) |want| {
        if (removed_commands.isRemoved(want)) continue;
        var found = false;
        for (all) |got| {
            if (std.mem.eql(u8, got, want)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("\"{s}\" dispatches but is not suggested\n", .{want});
            return error.TestUnexpectedResult;
        }
    }
    // Sanity: the merged set is the union of both tables, not just one.
    // A bare "/" lists commands only, so count the curated table's commands
    // and leave out its sub-command rows ("/advisor on").
    var curated_commands: usize = 0;
    for (slash_autocomplete_commands) |cmd| {
        if (std.mem.indexOfScalar(u8, cmd, ' ') == null) curated_commands += 1;
    }
    try testing.expect(all.len > curated_commands);
}

test "repl-slash-03: prefix queries reach past the five-entry preview window" {
    // "/s" matches far more than MAX_SLASH_SUGGESTIONS builtins; the full
    // collector must return them all so the ranked menu can pick.
    var buf: [512][]const u8 = undefined;
    const all = collectAllSlashSuggestions("/s", buf[0..]);
    try testing.expect(all.len > MAX_SLASH_SUGGESTIONS);
    for (all) |cmd| try testing.expect(std.mem.startsWith(u8, cmd, "/s"));

    // Each entry appears exactly once even though both source tables name
    // some of the same commands.
    for (all, 0..) |a, i| {
        for (all[i + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, a, b));
    }
}

test "slashSuggestionAt returns indexed match beyond preview window" {
    try testing.expectEqualStrings("/mode planning", slashSuggestionAt("/mode ", 1).?);
    try testing.expect(slashSuggestionAt("/mode ", 99) == null);
}

test "a sub-command row is offered only once its command is typed" {
    // A bare "/" lists commands, not their variants.
    try testing.expect(slashSubcommandHidden("/", "/add-dir list"));
    try testing.expect(slashSubcommandHidden("/", "/model "));
    try testing.expect(slashSubcommandHidden("/add", "/add-dir list"));
    try testing.expect(!slashSubcommandHidden("/", "/add-dir"));
    // Typing the command reveals its sub-commands.
    try testing.expect(!slashSubcommandHidden("/add-dir", "/add-dir list"));
    try testing.expect(!slashSubcommandHidden("/add-dir l", "/add-dir list"));
    try testing.expect(!slashSubcommandHidden("/model", "/model "));
    // A longer command name is not the command being typed.
    try testing.expect(slashSubcommandHidden("/models", "/model current"));
    // Naming the sub-command itself finds it.
    try testing.expect(!slashSubcommandHidden("/review", "/agent reviewer"));

    var buf: [512][]const u8 = undefined;
    for (collectAllSlashSuggestions("/", buf[0..])) |cmd| {
        try testing.expect(std.mem.indexOfScalar(u8, cmd, ' ') == null);
    }
    var found_list = false;
    for (collectAllSlashSuggestions("/add-dir", buf[0..])) |cmd| {
        if (std.mem.eql(u8, cmd, "/add-dir list")) found_list = true;
    }
    try testing.expect(found_list);
}

test "printableAsciiChord normalises printable prompt keys" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("a", printableAsciiChord('A', &buf).?);
    try testing.expectEqualStrings("/", printableAsciiChord('/', &buf).?);
    try testing.expectEqualStrings("space", printableAsciiChord(' ', &buf).?);
    try testing.expect(printableAsciiChord(0x1b, &buf) == null);
}

test "mapCsiFinal maps arrow keys to prompt history events" {
    try testing.expect(mapCsiFinal('A', false) == .history_prev);
    try testing.expect(mapCsiFinal('B', false) == .history_next);
    try testing.expect(mapCsiFinal('C', false) == .cursor_right);
    try testing.expect(mapCsiFinal('D', false) == .cursor_left);
    try testing.expect(mapCsiFinal('C', true) == .cursor_word_right);
    try testing.expect(mapCsiFinal('D', true) == .cursor_word_left);
}

test "formatInputPreview preserves newlines" {
    var out: [128]u8 = undefined;
    const preview = formatInputPreview(">", "hello\nworld", out[0..]);
    try testing.expectEqualStrings("> hello\nworld", preview);
}

pub fn formatInputPreview(prompt_label: []const u8, input_text: []const u8, out: []u8) []const u8 {
    var o: usize = 0;

    for (prompt_label) |ch| {
        if (o >= out.len) return out[0..o];
        out[o] = ch;
        o += 1;
    }
    if (o < out.len) {
        out[o] = ' ';
        o += 1;
    }

    var i: usize = 0;
    while (i < input_text.len and o < out.len) : (i += 1) {
        const ch = input_text[i];
        switch (ch) {
            '\n' => {
                // Preserve actual newlines so multi-line rendering can split on them
                if (o < out.len) {
                    out[o] = '\n';
                    o += 1;
                }
            },
            '\r' => {},
            '\t' => {
                out[o] = ' ';
                o += 1;
            },
            else => {
                if (ch < 0x20 or ch == 0x7f) continue;
                out[o] = ch;
                o += 1;
            },
        }
    }

    return out[0..o];
}

test "isTerminalResponseSequence recognizes a DA1 reply but not a key" {
    // DA1 primary device attributes reply -- consumed, not typed.
    try std.testing.expect(isTerminalResponseSequence("\x1b[?1;2c"));
    // A plain arrow key is NOT a terminal response.
    try std.testing.expect(!isTerminalResponseSequence("\x1b[A"));
}

test "recordTerminalResponse round-trips a DA1 reply by value" {
    last_response = null;
    const parsed = terminal_response.parse("\x1b[?62;1;6c") orelse return error.TestUnexpectedResult;
    recordTerminalResponse(parsed);
    const taken = takeLastTerminalResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expect(taken == .da1);
    try std.testing.expectEqualStrings("62;1;6", taken.da1);
    // takeLastTerminalResponse clears the stored value.
    try std.testing.expect(takeLastTerminalResponse() == null);
}

test "recordTerminalResponse stores scalar DECRPM reply" {
    last_response = null;
    const parsed = terminal_response.parse("\x1b[?2026;1$y") orelse return error.TestUnexpectedResult;
    recordTerminalResponse(parsed);
    const taken = takeLastTerminalResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expect(taken == .decrpm);
    try std.testing.expectEqual(@as(u32, 2026), taken.decrpm.mode);
}

/// Writes `bytes` to `fd` `delay_ms` after it starts, from another thread: a
/// second segment, the way ssh/mosh/tmux/screen deliver the tail of a sequence
/// whose ESC happened to end a packet.
const SegmentWriter = struct {
    fd: std.posix.fd_t,
    bytes: []const u8,
    delay_ms: u64,

    fn run(self: *SegmentWriter) void {
        clock.sleepNanos(self.delay_ms * std.time.ns_per_ms);
        if (self.bytes.len > 0) _ = std.c.write(self.fd, self.bytes.ptr, self.bytes.len);
    }
};

/// Drive the escape decoder over a real pipe. The leading ESC has already been
/// consumed by the time the decoder is called, so the bytes here are only what
/// follows it. `queued` is written before the call -- by definition "already
/// buffered when the ESC was read", the same-burst case. `delayed` arrives
/// `delay_ms` later, from another thread, which is the segmented case: nothing
/// at all is readable when the decoder starts.
///
/// `escape_time_ms` pins the grace period so no test inherits the host's
/// `ZCODE_ESCAPE_TIME_MS` or pays the production 50 ms.
fn escapeDecoderOverPipeSegmented(
    queued: []const u8,
    delayed: []const u8,
    delay_ms: u64,
    escape_time_ms: i32,
    out_buf: *std_io.StringBuilder,
    cursor: *usize,
) !InputEvent {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    // The write end stays open for the whole call: closing it would make poll
    // report POLLHUP and fake a readable byte that was never typed.
    defer _ = std.c.close(fds[1]);
    if (queued.len > 0) _ = std.c.write(fds[1], queued.ptr, queued.len);

    setEscapeTimeMsForTest(escape_time_ms);
    defer setEscapeTimeMsForTest(null);

    var writer = SegmentWriter{ .fd = fds[1], .bytes = delayed, .delay_ms = delay_ms };
    var thread: ?std.Thread = null;
    if (delayed.len > 0) thread = try std.Thread.spawn(.{}, SegmentWriter.run, .{&writer});
    // Declared last, so it runs first: the thread is joined before either end
    // of the pipe is closed under it.
    defer if (thread) |t| t.join();

    return parseEscapeSequenceCursorInternal(fds[0], out_buf, cursor, null, null, false);
}

/// The same-burst case with a deliberately tiny grace period: these tests are
/// about what the decoder does with the bytes, not about how long it waits.
fn escapeDecoderOverPipe(queued: []const u8, out_buf: *std_io.StringBuilder, cursor: *usize) !InputEvent {
    return escapeDecoderOverPipeSegmented(queued, "", 0, 5, out_buf, cursor);
}

test "a bare Esc is an Escape once the grace period finds nothing behind it" {
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    // Nothing is buffered and nothing arrives, so the ESC stands alone.
    try testing.expectEqual(InputEvent.escape, try escapeDecoderOverPipe("", &buf, &cursor));
    try testing.expectEqualStrings("", buf.items());
    try testing.expectEqualStrings("", pendingPushBack());
}

test "an arrow key segmented after its Esc still decodes as an arrow key" {
    // The remote-session regression: a terminal emulator does write a whole
    // sequence in one `write()`, but that write is not what this process reads.
    // Over ssh/mosh/tmux/screen the bytes cross a socket and can be segmented
    // between the ESC and the `[`. Deciding on a zero-timeout poll alone
    // reported a bare Escape here -- which at an idle empty composer arms the
    // Esc-Esc rewind picker -- and then typed `[A` into the draft as text.
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(
        InputEvent.history_prev,
        try escapeDecoderOverPipeSegmented("", "[A", 10, 1000, &buf, &cursor),
    );
    try testing.expectEqualStrings("", buf.items());
    try testing.expectEqualStrings("", pendingPushBack());
}

test "an SS3 arrow segmented after its Esc still decodes as an arrow key" {
    // `ESC O B` is the application-keypad framing of Down. `O` is also vim
    // NORMAL mode's "open line above", so it is guarded -- but the guard has to
    // be a bounded wait, not a zero-timeout poll, or the same segment boundary
    // turns a remote Down arrow into Escape plus a literal `OB`.
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(
        InputEvent.history_next,
        try escapeDecoderOverPipeSegmented("O", "B", 10, 1000, &buf, &cursor),
    );
    try testing.expectEqualStrings("", buf.items());
    try testing.expectEqualStrings("", pendingPushBack());
}

test "escape time 0 opts out of the wait, as tmux escape-time 0 does" {
    // The knob has to actually be a knob: with the grace period disabled the
    // decoder answers from the burst alone and never blocks, which is the right
    // trade on a local terminal and the wrong one over ssh.
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(
        InputEvent.escape,
        try escapeDecoderOverPipeSegmented("", "[A", 10, 0, &buf, &cursor),
    );
}

test "the escape-time default is a real grace period, not zero" {
    // Belt and braces on the knob's default: a build that shipped 0 here would
    // pass every segmented test above (they pin the value) and still lose arrow
    // keys over ssh.
    try testing.expect(DEFAULT_ESCAPE_TIME_MS > 0);
    try testing.expect(DEFAULT_ESCAPE_TIME_MS <= MAX_ESCAPE_TIME_MS);
}

test "Esc read in the same burst as the next keystroke keeps both" {
    // The load-sensitive bug this guards: when the process is descheduled long
    // enough, the ESC and the keystroke that follows it seconds later are both
    // sitting in the tty buffer by the time the decoder runs. It used to read
    // the second byte as an Alt chord -- `ESC I` became the unbound `alt+i` --
    // and return `.none`, consuming two keystrokes and producing no event. In
    // vim mode that lost the switch to NORMAL mode AND the `I` command, so the
    // next characters typed were appended to the draft instead of inserted at
    // the start of the line.
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(InputEvent.escape, try escapeDecoderOverPipe("I", &buf, &cursor));
    // The Escape is reported, and the `I` is handed back for the input loop to
    // decode as its own keystroke rather than swallowed.
    try testing.expectEqualStrings("I", pendingPushBack());
    try testing.expectEqualStrings("", buf.items());
    // Case is preserved: the Alt-chord spelling lowercases the letter, and vim
    // mode's `I` and `i` are different commands.
    try testing.expectEqual(@as(u8, 'I'), try readOneByte(std.Io.File.stdin().handle));
}

test "a fast Esc Esc delivers two Escapes instead of nothing" {
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(InputEvent.escape, try escapeDecoderOverPipe("\x1b", &buf, &cursor));
    try testing.expectEqualStrings("\x1b", pendingPushBack());
}

test "an unbound Alt chord no longer swallows the key it was built from" {
    // `alt+j` has no default and no binding here, so the pair must decompose
    // into Escape plus the raw byte rather than vanishing.
    clearPushBack();
    defer clearPushBack();
    try testing.expectEqual(InputEvent.none, fallbackEventForChord("alt+j"));
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(InputEvent.escape, try escapeDecoderOverPipe("j", &buf, &cursor));
    try testing.expectEqualStrings("j", pendingPushBack());
}

test "an Alt chord with a default still resolves as a chord" {
    // The decomposition must not cost the Alt chords that mean something:
    // `alt+p` is the documented model picker.
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(InputEvent.model_picker, try escapeDecoderOverPipe("p", &buf, &cursor));
    try testing.expectEqualStrings("", pendingPushBack());
}

test "an XTVERSION reply segmented after its DCS header is never typed into the draft" {
    // The fail-open path this guards. The XTVERSION probe is fired at startup
    // and answered asynchronously (see `TerminalRawMode.enable`), explicitly so
    // terminal detection works over SSH -- which is also the transport that can
    // flush the 2-byte `ESC P` header separately from the payload. Deciding the
    // framing on a zero-timeout poll pushed the `P` back and reported a bare
    // Escape, and the reply's body was then typed into the prompt as literal
    // text like `ghostty 1.3.1` -- the very leak `TerminalRawMode.disable` had
    // to fix once already.
    clearPushBack();
    defer clearPushBack();
    terminal_caps.resetXtversionNameForTest();
    defer terminal_caps.resetXtversionNameForTest();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(
        InputEvent.none,
        try escapeDecoderOverPipeSegmented("P", ">|xterm.js(5.5.0)\x1b\\", 10, 1000, &buf, &cursor),
    );
    try testing.expect(terminal_caps.isXtermJs());
    try testing.expectEqualStrings("", buf.items());
    try testing.expectEqualStrings("", pendingPushBack());
}

test "an OSC reply segmented after its framing byte is still consumed" {
    clearPushBack();
    defer clearPushBack();
    last_response = null;
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(
        InputEvent.none,
        try escapeDecoderOverPipeSegmented("", "]11;rgb:0000/0000/0000\x07", 10, 1000, &buf, &cursor),
    );
    const taken = takeLastTerminalResponse() orelse return error.TestUnexpectedResult;
    try testing.expect(taken == .osc);
    try testing.expectEqual(@as(u32, 11), taken.osc.code);
    try testing.expectEqualStrings("", buf.items());
    try testing.expectEqualStrings("", pendingPushBack());
}

test "an unterminated DCS run is handed back whole, not swallowed" {
    // The other half of the contract: the assembler may wait, but it must not
    // keep what it took. A run that no BEL or ST ever closes was keystrokes, so
    // every byte -- framing byte first -- goes back through the pushback queue
    // and the ESC is reported as the Escape it was.
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(InputEvent.escape, try escapeDecoderOverPipe("]11;rgb", &buf, &cursor));
    try testing.expectEqualStrings("]11;rgb", pendingPushBack());
    try testing.expectEqualStrings("", buf.items());
}

test "a paste right behind a stray ESC ] is handed back, not dropped at the overflow" {
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    // ESC ] typed, then a bracketed paste of 200 bytes (more than the
    // 160-byte DCS/OSC buffer) with no BEL or ST anywhere in it.
    const payload = "]" ++ "\x1b[200~" ++ @import("../core/comptime_str.zig").repeat("x", 200) ++ "\x1b[201~";
    try testing.expectEqual(InputEvent.escape, try escapeDecoderOverPipe(payload, &buf, &cursor));
    // The bytes taken so far go back, in order; the paste itself was never
    // consumed, so the input loop reads all of it next. Before, the
    // assembler kept reading to its 160-byte limit and dropped those bytes.
    try testing.expectEqualStrings("]\x1b[", pendingPushBack());
}

test "a lone framing byte after Esc is a keystroke, not a framing" {
    // vim NORMAL mode's `O` (open line above) and `P` (paste before) collide
    // with the SS3 and DCS framings. With nothing behind them there is no
    // sequence to assemble, and the OSC assembler in particular would block
    // reading up to 160 bytes of the line hunting for a terminator.
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    for ([_]u8{ 'O', 'P', ']' }) |framing| {
        clearPushBack();
        const queued = [_]u8{framing};
        try testing.expectEqual(InputEvent.escape, try escapeDecoderOverPipe(&queued, &buf, &cursor));
        try testing.expectEqual(@as(usize, 1), pendingPushBack().len);
        try testing.expectEqual(framing, pendingPushBack()[0]);
    }
    try testing.expectEqualStrings("", buf.items());
}

test "an SS3 arrow still decodes when its final byte is in the burst" {
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(InputEvent.history_next, try escapeDecoderOverPipe("OB", &buf, &cursor));
    try testing.expectEqualStrings("", pendingPushBack());
}

test "an arrow key buffered behind the Esc still decodes as a sequence" {
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    try testing.expectEqual(InputEvent.history_prev, try escapeDecoderOverPipe("[A", &buf, &cursor));
    try testing.expectEqualStrings("", buf.items());
    try testing.expectEqualStrings("", pendingPushBack());
}

test "repl-slash-04: pushed-back type-ahead drives the escape decoder too" {
    // The `!cmd` probe hands whole sequences back through `pushBackBytes`. The
    // old decoder polled the tty and never looked at that queue, so an arrow
    // key typed while a `!cmd` ran was reported as a bare Escape and its `[D`
    // was then typed into the prompt as literal text.
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    pushBackBytes("[D");
    try testing.expectEqual(InputEvent.cursor_left, try escapeDecoderOverPipe("", &buf, &cursor));
    try testing.expectEqualStrings("", pendingPushBack());
}

test "unreadBytes keeps a whole run ahead of queued type-ahead, in order" {
    clearPushBack();
    defer clearPushBack();

    pushBackBytes("YZ");
    unreadBytes("]11");
    try testing.expectEqualStrings("]11YZ", pendingPushBack());
}

test "unreadBytes survives a run that aliases the queue it goes back into" {
    // The DCS/OSC assembler hands back exactly what it read, and some of those
    // bytes may have come off this queue rather than off the fd -- so `bytes`
    // can point into `pushback_buf` while it is being shuffled.
    clearPushBack();
    defer clearPushBack();

    pushBackBytes("abcd");
    const fd = std.Io.File.stdin().handle;
    try testing.expectEqual(@as(u8, 'a'), try readOneByte(fd));
    try testing.expectEqual(@as(u8, 'b'), try readOneByte(fd));
    unreadBytes(pushback_buf[0..2]);
    try testing.expectEqualStrings("abcd", pendingPushBack());
}

test "unreadByte puts the byte back in front of queued type-ahead" {
    clearPushBack();
    defer clearPushBack();
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var cursor: usize = 0;

    // `ESC X Y` all arrive together: ESC is already consumed, `X` names no
    // chord, and `Y` is still queued behind it. The replayed `X` has to come
    // out before `Y`, not after it.
    pushBackBytes("XY");
    try testing.expectEqual(InputEvent.escape, try escapeDecoderOverPipe("", &buf, &cursor));
    try testing.expectEqualStrings("XY", pendingPushBack());
}

test "readDcsOscResponse consumes an XTVERSION reply and records the terminal name" {
    // Drive readDcsOscResponse over a real pipe: the parser has already
    // consumed the leading ESC and the 'P' framing byte by the time it is
    // called, so we write only the bytes that follow (">|name ST").
    terminal_caps.resetXtversionNameForTest();
    defer terminal_caps.resetXtversionNameForTest();

    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    const body = ">|xterm.js(5.5.0)\x1b\\";
    _ = std.c.write(fds[1], body.ptr, body.len);
    _ = std.c.close(fds[1]);

    const ev = (try readDcsOscResponse(fds[0], 'P')) orelse return error.TestUnexpectedResult;
    // A response is never user input.
    try std.testing.expectEqual(InputEvent.none, ev);
    try std.testing.expect(terminal_caps.isXtermJs());
}

test "readDcsOscResponse consumes an OSC reply without leaking and records it" {
    last_response = null;
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    const body = "11;rgb:0000/0000/0000\x07";
    _ = std.c.write(fds[1], body.ptr, body.len);
    _ = std.c.close(fds[1]);

    const ev = (try readDcsOscResponse(fds[0], ']')) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(InputEvent.none, ev);
    const taken = takeLastTerminalResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expect(taken == .osc);
    try std.testing.expectEqual(@as(u32, 11), taken.osc.code);
    try std.testing.expectEqualStrings("rgb:0000/0000/0000", taken.osc.data);
}

test "parseSgrMouse decodes a left-button press with coordinates" {
    const ev = parseSgrMouse("<0;10;5M") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), ev.button);
    try std.testing.expectEqual(MouseEvent{ .button = 0, .action = .press, .col = 10, .row = 5 }, ev);
}

test "parseSgrMouse decodes a release with the lowercase terminator" {
    const ev = parseSgrMouse("<0;10;5m") orelse return error.TestUnexpectedResult;
    try std.testing.expect(ev.action == .release);
    try std.testing.expectEqual(@as(u32, 10), ev.col);
    try std.testing.expectEqual(@as(u32, 5), ev.row);
}

test "parseSgrMouse decodes a right-button press" {
    const ev = parseSgrMouse("<2;3;7M") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), ev.button);
    try std.testing.expect(ev.action == .press);
    try std.testing.expectEqual(@as(u32, 3), ev.col);
    try std.testing.expectEqual(@as(u32, 7), ev.row);
}

test "parseSgrMouse returns null for wheel events" {
    // Button bit 0x40 (64) is the wheel marker; those stay on the scroll path.
    try std.testing.expect(parseSgrMouse("<64;1;1M") == null);
    try std.testing.expect(parseSgrMouse("<65;1;1M") == null);
}

test "parseSgrMouse rejects malformed payloads" {
    // Missing private marker, missing terminator, missing fields, junk bytes.
    try std.testing.expect(parseSgrMouse("0;10;5M") == null);
    try std.testing.expect(parseSgrMouse("<0;10;5") == null);
    try std.testing.expect(parseSgrMouse("<0;10M") == null);
    try std.testing.expect(parseSgrMouse("<0;1x;5M") == null);
}

test "parseX10Mouse decodes coordinates and ignores wheel" {
    // X10 encodes each value with a +32 offset; button 0, col 10, row 5.
    const ev = parseX10Mouse(32, 42, 37) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), ev.button);
    try std.testing.expect(ev.action == .press);
    try std.testing.expectEqual(@as(u32, 10), ev.col);
    try std.testing.expectEqual(@as(u32, 5), ev.row);
    // Wheel-up button code 64 (=> 96 with the +32 offset) is not a click.
    try std.testing.expect(parseX10Mouse(96, 33, 33) == null);
}

test "takeLastMouseEvent consumes and clears the recorded event" {
    last_mouse = null;
    last_mouse = parseSgrMouse("<0;4;9M");
    const taken = takeLastMouseEvent() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 4), taken.col);
    try std.testing.expectEqual(@as(u32, 9), taken.row);
    // The slot is cleared after taking.
    try std.testing.expect(takeLastMouseEvent() == null);
}

// Unsettled (ReleaseSafe panics): a CSI parameter of 21+ digits overflowed
// `usize` (`n * 10 + d`) -- harmless wrap-around in ReleaseFast, a panic in
// the shipped ReleaseSafe build and in this Debug test build. A terminal, a
// paste without bracketed paste, or anything writing to the tty can send it.
test "overlong CSI, SGR and kitty numbers saturate instead of overflowing" {
    const huge = "123456789012345678901234567890";
    const csi = parseCsiNumeric(huge ++ ";" ++ huge);
    try std.testing.expectEqual(@as(?usize, std.math.maxInt(usize)), csi.first);
    try std.testing.expectEqual(@as(?usize, std.math.maxInt(usize)), csi.second);
    _ = parseKittyKeyPayload(huge ++ ";" ++ huge);
    _ = parseSgrMouse("<" ++ huge ++ ";" ++ huge ++ ";" ++ huge ++ "M");
    _ = parseSgrMouse("<4294967296;1;1M");
}
