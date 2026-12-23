//! Process-global terminal-restore state (reliability-03).
//!
//! The REPL puts the tty into raw mode (`ICANON`/`ECHO`/`ISIG` off), turns on
//! the Kitty keyboard protocol, the alt screen, bracketed paste and three
//! mouse-reporting modes. The saved `termios` used to live only in the
//! stack-local `TerminalRawMode` owned by `repl.run`'s frame, so a signal
//! handler -- or a panic, or a SIGSEGV -- could not reach it and did not try.
//! The restore emitted on SIGTERM/SIGHUP was therefore partial (cursor,
//! attributes, alt screen) and the shell that inherited the tty was left with
//! echo and line editing off, mouse clicks emitting escape garbage, and the
//! Kitty protocol still on. `stty sane; reset`, typed blind, was the only
//! recovery.
//!
//! This module is that state, hoisted to process scope so any abnormal-exit
//! path can undo it. Everything `restore` does is async-signal-safe: a
//! `tcsetattr` and a `write`, no allocation, no locks, no formatting.
//!
//! The termios copy is written exactly once per raw-mode enter and read only
//! under `raw_active`, which is released/acquired, so a handler that observes
//! the flag also observes the saved struct.

const std = @import("std");
const termios_safe = @import("termios_safe.zig");

/// True while the tty is in raw mode and `saved_termios` holds the state to
/// put back. Atomic because the reader is a signal handler.
var raw_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// The termios captured by the last `remember` call. Only valid while
/// `raw_active` is set.
var saved_termios: termios_safe.Termios = .{ .attrs = undefined };

/// The stdin fd raw mode was applied to (normally `STDIN_FILENO`).
var raw_fd: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);

/// Every mode the REPL turns on, turned back off, in the reverse order it
/// enables them:
///   ?1006/?1002/?1000  SGR + button-event + X10 mouse reporting
///   ?2004              bracketed paste
///   ?1007              alternate scroll
///   ?1049              alt screen
///   ?25                cursor visibility
///   [0m                SGR attributes
///   [<u                Kitty keyboard protocol pop
/// Kept as one literal so the signal path issues a single `write`.
pub const reset_sequence =
    "\x1b[?1006l" ++
    "\x1b[?1002l" ++
    "\x1b[?1000l" ++
    "\x1b[?2004l" ++
    "\x1b[?1007l" ++
    "\x1b[?1049l" ++
    "\x1b[?25h" ++
    "\x1b[0m" ++
    "\x1b[<u";

/// Record the pre-raw termios so an abnormal exit can put it back. Called by
/// `TerminalRawMode.enable` right after its own `tcsetattr` succeeds.
pub fn remember(fd: std.posix.fd_t, saved: termios_safe.Termios) void {
    saved_termios = saved;
    raw_fd.store(@intCast(fd), .release);
    raw_active.store(true, .release);
}

/// Drop the recorded state after a normal `TerminalRawMode.disable`, so a
/// later signal does not re-apply a stale termios over a terminal that has
/// already been handed back.
pub fn forget() void {
    raw_active.store(false, .release);
}

pub fn isRawActive() bool {
    return raw_active.load(.acquire);
}

/// Put the terminal back. Safe to call from a signal handler, from a panic
/// handler, more than once, and when raw mode was never entered.
pub fn restore() void {
    if (@import("builtin").os.tag == .windows) return;

    if (raw_active.load(.acquire)) {
        const fd: std.posix.fd_t = @intCast(raw_fd.load(.acquire));
        // Best-effort: if this fails the write below still un-does the
        // terminal's own modes, which is the larger half of the damage.
        _ = termios_safe.set(fd, .NOW, &saved_termios);
        raw_active.store(false, .release);
    }

    // Prefer stderr (what the existing handler used); fall back to stdout so a
    // `2>log` session still gets its terminal back.
    const fd: i32 = if (std.c.isatty(std.posix.STDERR_FILENO) != 0)
        std.posix.STDERR_FILENO
    else if (std.c.isatty(std.posix.STDOUT_FILENO) != 0)
        std.posix.STDOUT_FILENO
    else
        return;
    _ = std.c.write(fd, reset_sequence.ptr, reset_sequence.len);
}

const testing = std.testing;

test "reset_sequence disables every mode the REPL enables" {
    // Mouse reporting, bracketed paste, alt screen, cursor, SGR, Kitty.
    for ([_][]const u8{
        "\x1b[?1006l",
        "\x1b[?1002l",
        "\x1b[?1000l",
        "\x1b[?2004l",
        "\x1b[?1007l",
        "\x1b[?1049l",
        "\x1b[?25h",
        "\x1b[0m",
        "\x1b[<u",
    }) |needle| {
        try testing.expect(std.mem.indexOf(u8, reset_sequence, needle) != null);
    }
}

test "remember then forget clears the raw-active flag" {
    try testing.expect(!isRawActive());
    const current: termios_safe.Termios = .{ .attrs = undefined };
    remember(std.posix.STDIN_FILENO, current);
    try testing.expect(isRawActive());
    forget();
    try testing.expect(!isRawActive());
}

test "restore is a no-op and does not fault when raw mode was never entered" {
    forget();
    restore();
    try testing.expect(!isRawActive());
}
