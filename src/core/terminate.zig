//! Cooperative process termination, for the one signal whose documented
//! behaviour a signal handler cannot implement by itself.
//!
//! headless.md, "Stop a run with SIGTERM": "If you stop a `claude -p` run with
//! SIGTERM, for example with `kill` or from a process supervisor, Claude Code
//! exits with code 143. Claude Code leaves the turn that was in progress
//! unfinished and records no result for it. ... On SIGTERM, Claude Code
//! terminates the process tree of any Bash command that is still running.
//! Claude Code then runs `SessionEnd` hooks and exits. While exiting, Claude
//! Code starts no new tool call, sends no new model request, and runs no hook
//! other than `SessionEnd`."
//!
//! Three of those four clauses are things a handler CAN do: `kill(-pgid)` and
//! `tcsetattr` are async-signal-safe, and `_exit(143)` is the conventional
//! status. Running a `SessionEnd` hook is not: it spawns a child, allocates a
//! payload, reads settings files and takes the hook registry's mutex -- none of
//! which may happen on a signal stack, and the mutex in particular can already
//! be held by the thread the signal interrupted. So the handler cannot be the
//! thing that honours the clause, and `std.process.exit` from the handler --
//! which is what zcode used to do -- never unwinds to the teardown that would.
//!
//! The split this module encodes: the handler RECORDS the request (two atomic
//! stores) and the agent loop OBSERVES it at a round boundary, unwinding
//! through the ordinary `AgentRuntime.deinit` that already fires `SessionEnd`,
//! after which `main`'s first-registered defer exits 143. Same shape as the SDK
//! `interrupt` control request and the Escape-key cancel, and the same safe
//! point.
//!
//! Note what this module deliberately does NOT own: the exit itself. There is
//! exactly one `std.process.exit` for a terminated run, and it lives in
//! `main`'s first-registered (therefore last-to-run) defer alongside
//! `requested_exit_code`. An `exitIfRequested()` helper called from inside
//! `dispatch` is the one shape that cannot work here: it would skip every
//! teardown defer `main` registered before the call -- `mcp.deinit()` (the only
//! non-error path that kills a spawned stdio MCP server), the OTLP exporter's
//! final flush, the audit logger -- which is exactly the regression
//! `requested_exit_code` was introduced to undo, and it would jump over the
//! `SessionEnd` the whole mechanism exists to run.
//!
//! `arm`/`disarm` exist because "return from the handler and let the loop
//! notice" is only safe while a loop is in fact looking. A SIGTERM that lands
//! during startup, or while an interactive REPL is blocked reading a line, has
//! nobody to notice it, and returning there would turn `kill` into a no-op --
//! strictly worse than the hard exit. So a run arms the observer around the
//! span it polls and the handler falls back to the hard exit everywhere else.
//! A SECOND SIGTERM also takes the hard exit: a supervisor that escalates has
//! to be able to.
//!
//! `enterUninterruptibleWait`/`leaveUninterruptibleWait` are the second half of
//! that honesty. An armed span is not uniformly pollable: inside it the agent
//! can be parked in a blocking wait that nothing the handler can reach will
//! end, and the next poll is only after the wait returns. A synchronous
//! `command` hook is the worst case -- `std.process.run` with the 10-minute
//! `command` default and no pid the handler can see -- and an `mcp_tool` hook
//! served by a stdio server is the same shape. Deferring the exit there turns
//! one `kill -TERM` into a ten-minute hang for a supervisor that sends one
//! signal and waits, where the old handler exited at once. So those waits
//! declare themselves and the handler keeps the hard exit for their duration.
//! (The other blocking waits inside an armed span ARE reachable: a provider
//! request, an `http`/`prompt`/`agent` hook and an HTTP MCP server all run
//! through `providers/common`'s curl child, which `killActiveChild` ends, and a
//! Bash tool call runs in a process group `killActiveGroup` ends.)

const std = @import("std");

/// Set once, by the signal handler, when termination has been requested.
/// Loaded at every round boundary of the agent loop (see
/// `agent_runtime.handlePromptDetailedWithReporter`), by the hook funnel that
/// refuses every hook but `SessionEnd` while exiting, and by `main`'s single
/// exit defer.
var requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// The signal number that asked for the exit, so the status is
/// `128 + signo` per POSIX convention rather than a hard-coded 143.
var exit_signo: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

/// How many nested spans have armed the cooperative path. A counter rather
/// than a bool so a nested arm (a sub-agent turn inside a turn) cannot disarm
/// the outer span on its way out.
var armed: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// Declare that the caller is in a loop that polls `isRequested` and will
/// unwind to a teardown that runs `SessionEnd`. Pair with `disarm`.
pub fn arm() void {
    _ = armed.fetchAdd(1, .acq_rel);
}

pub fn disarm() void {
    _ = armed.fetchSub(1, .acq_rel);
}

/// True while at least one span has armed the cooperative path.
pub fn isArmed() bool {
    return armed.load(.acquire) > 0;
}

/// How many nested blocking waits are in flight that no signal-reachable kill
/// can unblock, so the next `isRequested` poll is an unbounded time away. A
/// counter for the same reason `armed` is one: hook dispatches nest (a
/// `SessionEnd` hook runs while a turn's span is still armed).
var uninterruptible: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// Declare that the caller is about to block for up to its own timeout with no
/// handle the signal handler can use to cut the wait short. Pair with
/// `leaveUninterruptibleWait`. While one of these is in flight the handler
/// takes the hard exit, because the cooperative path's promise -- "the loop
/// notices promptly" -- is not true here. See this file's header.
pub fn enterUninterruptibleWait() void {
    _ = uninterruptible.fetchAdd(1, .acq_rel);
}

pub fn leaveUninterruptibleWait() void {
    _ = uninterruptible.fetchSub(1, .acq_rel);
}

/// True while at least one such wait is in flight.
pub fn inUninterruptibleWait() bool {
    return uninterruptible.load(.acquire) > 0;
}

/// Record a termination request from a signal handler, and say whether the
/// handler may RETURN and leave the exit to the agent loop.
///
/// Async-signal-safe: two atomic stores and three atomic loads, no allocation,
/// no locks, no reentrant library calls. False means "exit from the handler, as
/// before" -- nothing is watching the flag, or the watcher is parked in a wait
/// the handler cannot cut short, or this is the second signal and the first was
/// not acted on fast enough.
pub fn request(signo: u8) bool {
    // Store the signal number before the flag so an observer that sees the
    // flag set also sees the status it should exit with.
    exit_signo.store(signo, .release);
    const was_already_requested = requested.swap(true, .acq_rel);
    if (was_already_requested) return false;
    // An armed span that is parked in a wait nothing here can end would not
    // notice for up to that wait's whole timeout -- ten minutes for a
    // synchronous `command` hook. A supervisor that sends one SIGTERM and waits
    // has to see the process go away, so that case keeps the hard exit.
    if (inUninterruptibleWait()) return false;
    return isArmed();
}

/// True once a cooperative termination has been requested.
pub fn isRequested() bool {
    return requested.load(.acquire);
}

/// The exit status for the recorded signal: `128 + signo`, i.e. 143 for
/// SIGTERM. Zero signo (never requested) maps to 128, which no caller reaches
/// because every one of them checks `isRequested` first.
pub fn exitCode() u8 {
    return 128 +% exit_signo.load(.acquire);
}

/// Tests only: put the module back to its start-of-process state. The four
/// cells are process-global, so a test that sets them has to clear them or the
/// next test in the same binary inherits a terminating process.
pub fn resetForTest() void {
    requested.store(false, .release);
    exit_signo.store(0, .release);
    armed.store(0, .release);
    uninterruptible.store(0, .release);
}

const testing = std.testing;

test "a SIGTERM with nothing armed tells the handler to exit itself" {
    resetForTest();
    defer resetForTest();

    try testing.expect(!isRequested());
    try testing.expect(!isArmed());
    // Nobody is polling, so deferring the exit would turn `kill` into a no-op.
    try testing.expect(!request(15));
    // The request is still recorded: a loop that arms later still sees it.
    try testing.expect(isRequested());
    try testing.expectEqual(@as(u8, 143), exitCode());
}

test "a SIGTERM with an armed observer defers the exit to the loop" {
    resetForTest();
    defer resetForTest();

    arm();
    defer disarm();
    try testing.expect(request(15));
    try testing.expect(isRequested());
    try testing.expectEqual(@as(u8, 143), exitCode());
}

test "a second SIGTERM takes the hard exit even with an observer armed" {
    resetForTest();
    defer resetForTest();

    arm();
    defer disarm();
    try testing.expect(request(15));
    // A supervisor that escalates has to be able to; the cooperative path gets
    // exactly one chance.
    try testing.expect(!request(15));
    try testing.expect(!request(15));
}

test "the exit status is 128 + signo, not a hard-coded 143" {
    resetForTest();
    defer resetForTest();

    try testing.expect(!request(1)); // SIGHUP
    try testing.expectEqual(@as(u8, 129), exitCode());
}

test "a SIGTERM inside an uninterruptible wait takes the hard exit" {
    resetForTest();
    defer resetForTest();

    arm();
    defer disarm();
    // A synchronous `command` hook is in flight: `std.process.run` with the
    // 10-minute `command` default and no pid the handler can reach. Deferring
    // the exit here would make one `kill -TERM` a ten-minute hang for a
    // supervisor that sends one signal and waits, where the old handler exited
    // at once.
    enterUninterruptibleWait();
    try testing.expect(inUninterruptibleWait());
    try testing.expect(!request(15));
    leaveUninterruptibleWait();
    try testing.expect(!inUninterruptibleWait());
}

test "an uninterruptible wait that has finished is back on the cooperative path" {
    resetForTest();
    defer resetForTest();

    arm();
    defer disarm();
    enterUninterruptibleWait();
    leaveUninterruptibleWait();
    try testing.expect(request(15));
}

test "uninterruptible waits nest: an inner leave does not clear the outer one" {
    resetForTest();
    defer resetForTest();

    // A `SessionEnd` hook dispatch runs while the turn's own span is still
    // marked, so these have to count rather than latch.
    enterUninterruptibleWait();
    {
        enterUninterruptibleWait();
        leaveUninterruptibleWait();
    }
    try testing.expect(inUninterruptibleWait());
    leaveUninterruptibleWait();
    try testing.expect(!inUninterruptibleWait());
}

test "arming nests: an inner span's disarm does not disarm the outer one" {
    resetForTest();
    defer resetForTest();

    arm();
    {
        arm();
        disarm();
    }
    try testing.expect(isArmed());
    disarm();
    try testing.expect(!isArmed());
}
