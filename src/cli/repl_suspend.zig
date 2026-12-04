//! Ctrl+Z at the prompt: "Suspend Claude Code. Unix only. Suspends the
//! process to your shell; run `fg` to resume"
//! (code.claude.com/docs/en/interactive-mode).
//!
//! The reason this needs code at all is that the prompt holds the terminal
//! with `ISIG` off, so the kernel never turns the 0x1a byte into a signal --
//! it arrives as an ordinary byte like every other chord. The REPL therefore
//! has to do by hand everything the kernel would have done: hand the line
//! discipline back (echo, canonical mode and signal generation all on, so the
//! shell the user lands in is usable), raise SIGTSTP on itself, and retake raw
//! mode only once it has been continued.
//!
//! "Only once it has been continued" is the part that cannot be left to
//! `raise` returning. POSIX has the kernel DISCARD a stop signal sent to a
//! member of an ORPHANED process group, and that is not an exotic case: it is
//! what a session leader whose parent lives in another session always is --
//! including every child of `pty.fork()`, which is how the interactive
//! benchmark drives a CLI. There, `raise(SIGTSTP)` returns immediately without
//! stopping anything, and a caller that treated the return as "we were just
//! resumed" would snap straight back into raw mode, leaving the user looking
//! at a session that claims to be suspended while still eating their
//! keystrokes.
//!
//! So the wait is on SIGCONT itself, which is the signal `fg` delivers and the
//! only unambiguous evidence of a resume. A handler records its arrival and
//! `waitForContinue` blocks until it has. In the ordinary case the process is
//! genuinely stopped, the shell sends SIGCONT, the handler runs and the wait
//! ends at once; in the orphaned case nothing stopped, the terminal is in
//! cooked mode, and the session sits there -- with ISIG restored, so Ctrl+C
//! and Ctrl+\ still work -- until something continues it. Both are a faithful
//! "suspended to your shell".

const std = @import("std");
const clock = @import("../core/clock.zig");

/// Set from the SIGCONT handler, read by `waitForContinue`. `u32` rather
/// than `bool` because that is what `std.atomic.Value` supports on every
/// target, and the handler must do nothing but one relaxed store.
var continued = std.atomic.Value(u32).init(0);
var handler_installed: bool = false;

fn onContinue(_: std.posix.SIG) callconv(.c) void {
    continued.store(1, .monotonic);
}

/// Install the SIGCONT handler, once. SIGCONT's default action already
/// resumes a stopped process, so this adds only the bookkeeping -- it never
/// changes whether a resume happens.
pub fn installContinueHandler() void {
    if (@import("builtin").target.os.tag == .windows) return;
    if (handler_installed) return;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = onContinue },
        .mask = std.posix.sigemptyset(),
        // SA_RESTART so a blocking read the handler interrupts is restarted
        // rather than failing with EINTR: a resume must not look like a read
        // error to the input loop.
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(std.posix.SIG.CONT, &act, null);
    handler_installed = true;
}

/// True when this platform can suspend at all. Windows has no SIGTSTP, which
/// is exactly what the documentation's "Unix only" means.
pub fn supported() bool {
    return @import("builtin").target.os.tag != .windows;
}

/// Arm the wait, then raise SIGTSTP on this process. Returns once the signal
/// has been raised, which may or may not have stopped us; the caller must
/// call `waitForContinue` next.
pub fn raiseStop() void {
    if (!supported()) return;
    installContinueHandler();
    continued.store(0, .monotonic);
    std.posix.raise(std.posix.SIG.TSTP) catch {};
}

/// Block until SIGCONT has been seen. The poll interval is short enough that
/// a resume is imperceptible and long enough that a session parked here costs
/// no measurable CPU.
pub fn waitForContinue() void {
    if (!supported()) return;
    while (continued.load(.monotonic) == 0) {
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    continued.store(0, .monotonic);
}

/// Test-only seam: pretend a SIGCONT arrived, so a test can prove
/// `waitForContinue` returns on it without stopping the test runner.
pub fn markContinuedForTest() void {
    continued.store(1, .monotonic);
}

const testing = std.testing;

test "waitForContinue returns once a continue has been recorded" {
    if (!supported()) return;
    installContinueHandler();
    markContinuedForTest();
    waitForContinue();
    // The flag is consumed, so a second suspend cannot be satisfied by the
    // previous resume.
    try testing.expectEqual(@as(u32, 0), continued.load(.monotonic));
}

test "a real SIGCONT releases the wait" {
    if (!supported()) return;
    installContinueHandler();
    continued.store(0, .monotonic);
    // SIGCONT to a running process is a no-op apart from the handler, so this
    // is safe to send to the test runner itself.
    try std.posix.raise(std.posix.SIG.CONT);
    waitForContinue();
    try testing.expectEqual(@as(u32, 0), continued.load(.monotonic));
}
