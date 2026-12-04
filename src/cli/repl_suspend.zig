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
//! `waitForContinue` waits for it. In the ordinary case the process is
//! genuinely stopped, the shell sends SIGCONT, the handler runs and the wait
//! ends at once.
//!
//! In the orphaned case nothing stopped, and the wait cannot be only on
//! SIGCONT: there is no shell in the foreground to type `fg` into, so no
//! SIGCONT is ever coming, and a wait on it alone parks the REPL forever with
//! the terminal in cooked mode -- a documented keypress that makes the
//! session unrecoverable except by killing it. The second thing waited on is
//! therefore the terminal itself. A process that is genuinely stopped cannot
//! read, so a byte arriving on stdin is proof that the stop did not take, and
//! it is also the only way left for the user to say "come back": the wait
//! ends, raw mode is retaken, and the caller says there is no job control
//! here. The byte that said so is consumed, so it is not then also read as a
//! keystroke.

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

/// How the suspension ended, which is not the same question as whether it
/// began. See the file header.
pub const Resume = enum {
    /// SIGCONT arrived: the stop took effect and something -- `fg`, or an
    /// explicit signal -- brought the session back.
    continued,
    /// The stop never took effect (an orphaned process group has its stop
    /// signal discarded) and the user typed at the terminal we had just
    /// handed back. There is no shell holding the foreground in that case, so
    /// no `fg` is possible and no SIGCONT is coming; a keypress is the only
    /// thing left that can mean "come back". The caller has to retake the
    /// terminal and say so.
    no_job_control,
};

/// Which descriptor counts as "the terminal we handed back". Overridden by
/// tests, which cannot use the real stdin of a test runner.
var wait_fd: std.posix.fd_t = std.posix.STDIN_FILENO;

/// Wait for SIGCONT, or for a keypress proving no stop ever happened.
///
/// The poll interval is short enough that a resume is imperceptible and long
/// enough that a session parked here costs no measurable CPU. Reached on a
/// genuine stop only after the kernel has already continued us, in which case
/// the flag is set and the first check returns.
pub fn waitForContinue() Resume {
    if (!supported()) return .continued;
    while (true) {
        if (continued.load(.monotonic) != 0) {
            continued.store(0, .monotonic);
            return .continued;
        }
        if (terminalSpoke()) {
            drainTerminal();
            return .no_job_control;
        }
    }
}

/// True when there is input waiting on the handed-back terminal. Sleeps for
/// the poll interval otherwise, so this is also the wait's pacing.
///
/// A descriptor that cannot be waited on at all (closed, or POLLNVAL) is not
/// a reason to spin: sleep out the interval by hand, which leaves the SIGCONT
/// wait as the only way out -- the old behaviour, for a session that has no
/// terminal to be rescued through anyway.
fn terminalSpoke() bool {
    const interval_ms: i32 = 20;
    var fds = [_]std.posix.pollfd{.{
        .fd = wait_fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const interval_ns = @as(u64, @intCast(interval_ms)) * std.time.ns_per_ms;
    const ready = std.posix.poll(&fds, interval_ms) catch {
        clock.sleepNanos(interval_ns);
        return false;
    };
    // A timeout has already spent the interval; a ready descriptor has not.
    if (ready == 0) return false;
    // POLLHUP counts: the terminal went away, which is not a resume but is
    // certainly the end of the wait -- the input loop reads EOF next and
    // shuts the session down in order.
    if ((fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) return true;
    // POLLNVAL and anything else we cannot wait on: poll returned at once, so
    // pace the loop by hand rather than burn a core on it.
    clock.sleepNanos(interval_ns);
    return false;
}

/// Eat what is waiting, so the keypress that ended the wait is not also read
/// as a chord once raw mode is back. Bounded: it drains what is there now and
/// never blocks for more.
fn drainTerminal() void {
    var buf: [256]u8 = undefined;
    var rounds: usize = 0;
    while (rounds < 16) : (rounds += 1) {
        var fds = [_]std.posix.pollfd{.{
            .fd = wait_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 0) catch return;
        if (ready == 0 or (fds[0].revents & std.posix.POLL.IN) == 0) return;
        const n = std.posix.read(wait_fd, &buf) catch return;
        if (n == 0) return;
    }
}

/// Test-only seam: pretend a SIGCONT arrived, so a test can prove
/// `waitForContinue` returns on it without stopping the test runner.
pub fn markContinuedForTest() void {
    continued.store(1, .monotonic);
}

/// Test-only seam: wait on `fd` instead of the real stdin, so a test can
/// prove the no-job-control exit without a terminal.
pub fn setWaitFdForTest(fd: std.posix.fd_t) void {
    wait_fd = fd;
}

pub fn resetWaitFdForTest() void {
    wait_fd = std.posix.STDIN_FILENO;
}

const testing = std.testing;

test "waitForContinue returns once a continue has been recorded" {
    if (!supported()) return;
    installContinueHandler();
    markContinuedForTest();
    try testing.expectEqual(Resume.continued, waitForContinue());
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
    try testing.expectEqual(Resume.continued, waitForContinue());
    try testing.expectEqual(@as(u32, 0), continued.load(.monotonic));
}

// The wait used to be on SIGCONT alone, and in an orphaned process group --
// which is what every `pty.fork()` child is, and what the file header
// describes -- no stop happens and no SIGCONT is ever sent, so that wait
// never ended: the REPL was parked with the terminal in cooked mode and no
// shell to type `fg` into, which made a documented keypress a way to lose the
// session. A byte on the terminal we handed back proves the stop did not take
// (a stopped process cannot read) and ends the wait.
test "a keypress ends a suspension that never stopped anything" {
    if (!supported()) return;
    installContinueHandler();
    continued.store(0, .monotonic);

    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    setWaitFdForTest(fds[0]);
    defer resetWaitFdForTest();

    // The user, finding no shell on the other side, presses a key.
    _ = std.c.write(fds[1], "\r", 1);

    try testing.expectEqual(Resume.no_job_control, waitForContinue());
    // The keypress was consumed rather than left to be read as a chord once
    // raw mode is back.
    var fds_check = [_]std.posix.pollfd{.{ .fd = fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds_check, 0));
    // A resume was not claimed, so the SIGCONT flag is still unset.
    try testing.expectEqual(@as(u32, 0), continued.load(.monotonic));
}

// The two exits race in principle; a SIGCONT that has already been recorded
// wins, because it is the only one of the two that means the session really
// was suspended.
test "a recorded SIGCONT wins over waiting input" {
    if (!supported()) return;
    installContinueHandler();

    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    setWaitFdForTest(fds[0]);
    defer resetWaitFdForTest();

    _ = std.c.write(fds[1], "x", 1);
    markContinuedForTest();
    try testing.expectEqual(Resume.continued, waitForContinue());
}
