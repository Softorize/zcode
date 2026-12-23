//! Why a turn cancel fired. The global cancel signal in `providers/common.zig`
//! pairs the hot-path `cancel_requested: bool` with a parallel reason tag so
//! downstream abort paths can tell a user-typed submit-interrupt apart from a
//! hard Esc-Esc / Ctrl+C interrupt.
//!
//! Reference parity: `query.ts:1044-1050` and `:1499-1505` skip
//! `createUserInterruptionMessage` when `signal.reason === 'interrupt'`;
//! `StreamingToolExecutor.ts:219-229` `getAbortReason` branches the same way.
//! Here `.submit_interrupt` mirrors that `'interrupt'` reason: the queued
//! message becomes the next turn, so the standalone interruption turn is
//! suppressed. `.hard` mirrors a real abort that should record the
//! interruption phrasing.

const std = @import("std");

pub const CancelReason = enum(u8) {
    /// No cancel pending. Baseline value stored on reset.
    none = 0,
    /// Hard interrupt: Esc-Esc or Ctrl+C. Record the interruption message.
    hard = 1,
    /// Submit-interrupt: the user typed and submitted a new message mid-turn.
    /// The queued message provides context, so suppress the standalone
    /// interruption turn (but still record per-tool cancelled outcomes).
    submit_interrupt = 2,

    /// Decode a stored enum tag (e.g. from an atomic u8) into a CancelReason.
    /// Unknown tags fall back to `.hard` so an unrecognized value never
    /// silently suppresses the interruption message.
    pub fn fromTag(tag: u8) CancelReason {
        return switch (tag) {
            @backingInt(CancelReason.none) => .none,
            @backingInt(CancelReason.submit_interrupt) => .submit_interrupt,
            else => .hard,
        };
    }
};

/// True when the standalone interruption turn should be suppressed because the
/// user-submitted queued message already supplies the next-turn context.
/// Only a submit-interrupt suppresses it; a hard interrupt (and the `.none`
/// baseline) still records the interruption.
pub fn suppressInterruptionMessage(r: CancelReason) bool {
    return r == .submit_interrupt;
}

/// Whether a cancelled turn records the standalone interruption turn at all --
/// the `[Request interrupted...]` assistant message appended to the history and
/// handed out as the turn's final text.
///
/// bench-r26: the cancel reason is not the only input. headless.md, "Stop a run
/// with SIGTERM": "Claude Code leaves the turn that was in progress unfinished
/// and **records no result for it**." A SIGTERM'd run reaches the cancel path
/// almost every time rather than the agent loop's round-boundary check, because
/// the signal handler calls `killActiveChild`, which latches the provider cancel
/// flag -- so a request in flight is guaranteed to fail into this branch. With
/// the reason alone deciding, a stopped process synthesized an assistant turn
/// that the `SessionEnd` hook then read out of the transcript as the turn's
/// result: precisely the "no result" the docs rule out.
///
/// `process_terminating` is `terminate.isRequested()` at the call site. It wins
/// over the reason, which for a headless run (no reporter) is always `.hard`.
pub fn recordsInterruption(r: CancelReason, process_terminating: bool) bool {
    if (process_terminating) return false;
    return !suppressInterruptionMessage(r);
}

test "bench-r26: a terminating process records no interruption turn, whatever the reason" {
    // A headless run has no reporter, so `reporterCancelReason` is `.hard` --
    // the one reason that otherwise always records the message.
    try std.testing.expect(!recordsInterruption(.hard, true));
    try std.testing.expect(!recordsInterruption(.submit_interrupt, true));
    try std.testing.expect(!recordsInterruption(.none, true));

    // An ordinary cancel is unchanged: Esc-Esc / Ctrl+C still records the turn
    // the model is trained to recognise, and a submit-interrupt still suppresses
    // it because the queued message supplies the context.
    try std.testing.expect(recordsInterruption(.hard, false));
    try std.testing.expect(recordsInterruption(.none, false));
    try std.testing.expect(!recordsInterruption(.submit_interrupt, false));
}

test "suppressInterruptionMessage only true for submit_interrupt" {
    try std.testing.expect(suppressInterruptionMessage(.submit_interrupt));
    try std.testing.expect(!suppressInterruptionMessage(.hard));
    try std.testing.expect(!suppressInterruptionMessage(.none));
}

test "CancelReason.fromTag round-trips known tags and defaults unknown to hard" {
    try std.testing.expectEqual(CancelReason.none, CancelReason.fromTag(@backingInt(CancelReason.none)));
    try std.testing.expectEqual(CancelReason.hard, CancelReason.fromTag(@backingInt(CancelReason.hard)));
    try std.testing.expectEqual(CancelReason.submit_interrupt, CancelReason.fromTag(@backingInt(CancelReason.submit_interrupt)));
    // Unknown tag falls back to hard so we never accidentally suppress.
    try std.testing.expectEqual(CancelReason.hard, CancelReason.fromTag(99));
}
