//! How much room is left in the session's context window, in tokens.
//!
//! One number, published by the prompt builder once per turn and read by the
//! tools whose RESULT has to fit in the space the prompt did not use. Read is
//! the one that needs it today: `allow_large: true` is documented as a read
//! "sized against the room left in the session's context window instead of
//! the default limits", and a tool cannot size itself against a window it
//! cannot see.
//!
//! Why a process global rather than a field on the tool request. The
//! measurement belongs to the TURN -- it is the same number for every tool
//! call in it -- and the tool-request struct is threaded through a dozen call
//! sites that have no business knowing about token budgets (the API server,
//! the parallel read-only batch, every test). A single publisher and a single
//! reader keep the knowledge in the two places that have it.
//!
//! `remainingTokens` returns null until something publishes, and that is a
//! real state, not a bug: a tool driven directly from `tool_dispatch`
//! (`zcode tool ...`, the API server, a unit test) runs with no prompt behind
//! it, so there is no window to measure. The caller decides what to do with
//! "unknown"; it must not read it as "unlimited".

const std = @import("std");

/// Sentinel for "nothing has published a measurement yet". Zero is not usable
/// as that sentinel: a genuinely full context window measures zero room, and
/// conflating the two would hand a full session the fallback budget.
const UNPUBLISHED: usize = std.math.maxInt(usize);

/// Atomic because the publisher (the turn's prompt build) and the readers
/// (tool handlers, which run on their own fibers) are not ordered against each
/// other, and a torn read of a `usize` would be a budget nobody computed.
var room_tokens: std.atomic.Value(usize) = .init(UNPUBLISHED);

/// Record the room left for this turn's tool results, in tokens.
///
/// Called once per prompt build with the input budget less everything the
/// request already spends. A later publish replaces an earlier one: the newest
/// measurement is the only one that describes the window a tool result is
/// about to land in.
pub fn publish(tokens: usize) void {
    room_tokens.store(@min(tokens, UNPUBLISHED - 1), .monotonic);
}

/// The room left for this turn's tool results, or null when no turn has
/// measured one.
pub fn remainingTokens() ?usize {
    const value = room_tokens.load(.monotonic);
    if (value == UNPUBLISHED) return null;
    return value;
}

/// Drop the published measurement. Test-only: the global outlives a single
/// test, so a case that asserts the unknown-room behaviour has to be able to
/// get back to it.
pub fn resetForTest() void {
    room_tokens.store(UNPUBLISHED, .monotonic);
}

const testing = std.testing;

test "nothing published reads as unknown, not as zero room" {
    resetForTest();
    try testing.expectEqual(@as(?usize, null), remainingTokens());
}

test "a published measurement reads back, including a full window" {
    defer resetForTest();

    publish(12_345);
    try testing.expectEqual(@as(?usize, 12_345), remainingTokens());

    // Zero room is a measurement, not an absence of one.
    publish(0);
    try testing.expectEqual(@as(?usize, 0), remainingTokens());

    // The newest measurement wins.
    publish(99);
    try testing.expectEqual(@as(?usize, 99), remainingTokens());
}
