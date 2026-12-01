//! Operator-set budgets an environment variable puts on a whole run.
//!
//! Two documented environment variables bound how much work one run may do:
//!
//!   - `CLAUDE_CODE_MAX_RETRIES` -- "Override the number of times to retry
//!     failed API requests (default: 10)."
//!   - `CLAUDE_CODE_MAX_TURNS` -- "Cap the number of agentic turns when no
//!     explicit limit is passed. Equivalent to passing `--max-turns`, which
//!     takes precedence when both are set."
//!
//! `core/wire_limits.zig` is the sibling module for the knobs that name a
//! parameter of the request BODY; these two name a count of requests instead,
//! so they are resolved where the counting happens -- the retry split at the
//! two retry loops, the turn cap at the one place the `--max-turns` flag is
//! read into the headless run's caps.
//!
//! Both are resolved by pure functions (`splitRetryBudget`,
//! `effectiveRetrySplit`, `resolveMaxTurns`) so the arithmetic and the
//! precedence are unit-testable without a process environment; the `*Override`
//! readers are the thin env layer on top.

const std = @import("std");
const env = @import("env.zig");
const backoff = @import("backoff.zig");
const wire_limits = @import("wire_limits.zig");

/// `CLAUDE_CODE_MAX_RETRIES`: one retry budget for a failing API request.
pub const MAX_RETRIES_ENV: []const u8 = "CLAUDE_CODE_MAX_RETRIES";

/// `CLAUDE_CODE_MAX_TURNS`: the agentic-turn cap when no flag was passed.
pub const MAX_TURNS_ENV: []const u8 = "CLAUDE_CODE_MAX_TURNS";

/// How one operator retry budget is divided between the two nested layers
/// that retry a model request.
///
///   `adapter` -- each provider adapter's own `send` retry loop, fed through
///               `providers.AdapterOverrides.retry_count`.
///   `turn`    -- `agent_history.callWithAdapter`'s turn-level loop, which
///               wraps both the streaming and the non-streaming branch.
pub const RetrySplit = struct {
    adapter: u8,
    turn: u8,
};

/// Integer square root. `total` is a `u8`, so the naive loop runs at most 16
/// times and keeps the arithmetic obviously overflow-free.
fn isqrt(n: u32) u32 {
    var r: u32 = 0;
    while ((r + 1) * (r + 1) <= n) r += 1;
    return r;
}

/// Divide one operator budget of `total` retries across the two nested retry
/// layers so that a request can never cost more than `total + 1` attempts.
///
/// The two layers NEST: the adapter makes `adapter + 1` attempts inside each
/// of the turn-level loop's `turn + 1` attempts, so their budgets multiply
/// rather than add (which is exactly what `backoff.overloadRetryBudget`
/// documents from the other direction). Handing the operator's number to both
/// layers would therefore spend it twice over -- `CLAUDE_CODE_MAX_RETRIES=1`
/// would still cost four requests -- so the budget has to be FACTORISED, not
/// copied.
///
/// `adapter + 1` is the largest factor at or below the square root of the
/// attempt budget and `turn + 1` is what is left after it, which keeps both
/// layers alive whenever the budget is big enough to split (`total >= 3`) and
/// gives the whole of a smaller budget to the turn-level layer -- the one that
/// covers BOTH adapter branches, since a streaming `streamLive` failure has no
/// adapter-level retry loop to spend an inner budget on.
///
/// The guarantee is one-sided on purpose: the product is at or below the
/// operator's number, never above it. A team metering a gateway asked for a
/// ceiling.
pub fn splitRetryBudget(total: u8) RetrySplit {
    const max_attempts: u32 = @as(u32, total) + 1;
    const inner: u32 = @max(1, isqrt(max_attempts));
    const outer: u32 = max_attempts / inner;
    return .{
        .adapter = @intCast(inner - 1),
        .turn = @intCast(outer - 1),
    };
}

/// The two layers' retry budgets: the operator's pinned number factorised
/// across them, or -- when nothing is pinned -- `configured`
/// (`Config.provider_retry_count`) for each layer, exactly as before this
/// variable was read.
pub fn effectiveRetrySplit(configured: u8, pinned: ?u8) RetrySplit {
    const total = pinned orelse return .{ .adapter = configured, .turn = configured };
    return splitRetryBudget(total);
}

/// `CLAUDE_CODE_MAX_RETRIES` as a retry count, or null when unset or
/// unparseable. `0` is meaningful here (an operator asking for no retries at
/// all), unlike a `0` output-token cap, so it is returned as `0`. A value
/// beyond `u8` is clamped rather than dropped: a budget of 255 retries is
/// already effectively "keep trying", and silently falling back to the
/// configured default would be the surprising reading of a huge number.
pub fn maxRetriesOverride() ?u8 {
    const raw = env.getenv(MAX_RETRIES_ENV) orelse return null;
    const parsed = wire_limits.parseTokenCount(raw) orelse return null;
    return @intCast(@min(parsed, std.math.maxInt(u8)));
}

/// `effectiveRetrySplit` with the environment read for the pin.
pub fn retrySplit(configured: u8) RetrySplit {
    return effectiveRetrySplit(configured, maxRetriesOverride());
}

/// The turn-level loop's budget for OVERLOAD (529/503) retries.
///
/// Overloads are the one class the adapter hands straight up so the
/// consecutive-overload run can arm the configured fallback swap, which leaves
/// the turn-level loop as their only retry layer -- and therefore carrying
/// what both layers used to spend between them
/// (`backoff.overloadRetryBudget`). That escalation is a property of the
/// DEFAULT configuration, which has no operator opinion to respect; once
/// `CLAUDE_CODE_MAX_RETRIES` is pinned the operator's number is the bound on
/// retrying a failing request whatever status it failed with, so the
/// escalation gives way to it.
pub fn effectiveOverloadBudget(configured: u8, pinned: ?u8) u32 {
    const total = pinned orelse return backoff.overloadRetryBudget(configured);
    return total;
}

/// `effectiveOverloadBudget` with the environment read for the pin.
pub fn overloadBudget(configured: u8) u32 {
    return effectiveOverloadBudget(configured, maxRetriesOverride());
}

/// `CLAUDE_CODE_MAX_TURNS` as a turn cap, or null when unset or unparseable.
pub fn maxTurnsOverride() ?u32 {
    const raw = env.getenv(MAX_TURNS_ENV) orelse return null;
    return wire_limits.parseTokenCount(raw);
}

/// The agentic-turn cap for this run: the `--max-turns` flag when it was
/// passed, otherwise the environment's.
///
/// "Equivalent to passing `--max-turns`, which takes precedence when both are
/// set", so the flag is checked first and the environment is never consulted
/// once it is present. A pinned `0` is dropped rather than honoured: the flag
/// rejects `--max-turns 0` as a fat-fingered value and the runtime clamps a 0
/// override back to 1 anyway, so reading it as "cap at zero turns" would be a
/// cap the flag form cannot express.
pub fn resolveMaxTurns(flag: ?usize, pinned: ?u32) ?usize {
    if (flag) |explicit| return explicit;
    const value = pinned orelse return null;
    if (value == 0) return null;
    return @as(usize, value);
}

/// `resolveMaxTurns` with the environment read for the pin.
pub fn maxTurns(flag: ?usize) ?usize {
    return resolveMaxTurns(flag, maxTurnsOverride());
}

const testing = std.testing;

test "splitRetryBudget never lets the two layers cost more than the budget" {
    // The invariant that matters: attempts = (adapter + 1) * (turn + 1) must
    // stay at or below total + 1 for every value an operator can set.
    var total: u16 = 0;
    while (total <= std.math.maxInt(u8)) : (total += 1) {
        const split = splitRetryBudget(@intCast(total));
        const attempts = (@as(u32, split.adapter) + 1) * (@as(u32, split.turn) + 1);
        try testing.expect(attempts <= @as(u32, total) + 1);
        // And the larger half goes to the layer that covers both branches.
        try testing.expect(split.turn >= split.adapter);
    }
}

test "splitRetryBudget gives a small budget to the turn-level layer alone" {
    // CLAUDE_CODE_MAX_RETRIES=1 is the case that used to cost 9 requests: the
    // default 2-per-layer budget spent twice over, plus the circuit breaker
    // tripping at 5. One retry now means exactly two attempts.
    try testing.expectEqual(RetrySplit{ .adapter = 0, .turn = 1 }, splitRetryBudget(1));
    try testing.expectEqual(RetrySplit{ .adapter = 0, .turn = 2 }, splitRetryBudget(2));
    // 0 is an operator asking for no retry at all, which both layers honour.
    try testing.expectEqual(RetrySplit{ .adapter = 0, .turn = 0 }, splitRetryBudget(0));
}

test "splitRetryBudget keeps both layers alive once the budget can split" {
    try testing.expectEqual(RetrySplit{ .adapter = 1, .turn = 1 }, splitRetryBudget(3));
    try testing.expectEqual(RetrySplit{ .adapter = 1, .turn = 2 }, splitRetryBudget(5));
    // The documented default of 10 factorises to 3 x 3 attempts: nine of the
    // eleven it is allowed, with both layers retrying.
    try testing.expectEqual(RetrySplit{ .adapter = 2, .turn = 2 }, splitRetryBudget(10));
}

test "effectiveRetrySplit leaves the configured budget alone when unpinned" {
    try testing.expectEqual(RetrySplit{ .adapter = 2, .turn = 2 }, effectiveRetrySplit(2, null));
    try testing.expectEqual(RetrySplit{ .adapter = 5, .turn = 5 }, effectiveRetrySplit(5, null));
    // A pin replaces both, it does not combine with them.
    try testing.expectEqual(RetrySplit{ .adapter = 0, .turn = 1 }, effectiveRetrySplit(5, 1));
}

test "maxRetriesOverride reads the documented number format" {
    env.clearOverrides();
    defer env.clearOverrides();
    try testing.expectEqual(@as(?u8, null), maxRetriesOverride());
    try env.setOverride(MAX_RETRIES_ENV, "1");
    try testing.expectEqual(@as(?u8, 1), maxRetriesOverride());
    try env.setOverride(MAX_RETRIES_ENV, "0");
    try testing.expectEqual(@as(?u8, 0), maxRetriesOverride());
    // Digit separators and scientific notation, like every other numeric knob.
    try env.setOverride(MAX_RETRIES_ENV, "1_0");
    try testing.expectEqual(@as(?u8, 10), maxRetriesOverride());
    // Clamped, not dropped.
    try env.setOverride(MAX_RETRIES_ENV, "100000");
    try testing.expectEqual(@as(?u8, 255), maxRetriesOverride());
    // Junk is no opinion, so the configured budget survives.
    try env.setOverride(MAX_RETRIES_ENV, "lots");
    try testing.expectEqual(@as(?u8, null), maxRetriesOverride());
    try testing.expectEqual(RetrySplit{ .adapter = 2, .turn = 2 }, retrySplit(2));
}

test "effectiveOverloadBudget keeps the escalated default and yields to a pin" {
    // Unpinned: the 529 path keeps the budget both layers used to share.
    try testing.expectEqual(backoff.overloadRetryBudget(2), effectiveOverloadBudget(2, null));
    try testing.expectEqual(@as(u32, 8), effectiveOverloadBudget(2, null));
    // Pinned: the operator's number bounds overloads too.
    try testing.expectEqual(@as(u32, 1), effectiveOverloadBudget(2, 1));
    try testing.expectEqual(@as(u32, 0), effectiveOverloadBudget(10, 0));
}

test "resolveMaxTurns lets the flag win over the environment" {
    // The documented precedence, which the sibling scenario pins.
    try testing.expectEqual(@as(?usize, 3), resolveMaxTurns(3, 2));
    try testing.expectEqual(@as(?usize, 3), resolveMaxTurns(3, null));
}

test "resolveMaxTurns reads the environment when no flag was passed" {
    try testing.expectEqual(@as(?usize, 2), resolveMaxTurns(null, 2));
    try testing.expectEqual(@as(?usize, null), resolveMaxTurns(null, null));
    // 0 is not a cap the flag form can express, so it is no opinion here too.
    try testing.expectEqual(@as(?usize, null), resolveMaxTurns(null, 0));
}

test "maxTurns reads CLAUDE_CODE_MAX_TURNS only in the flag's absence" {
    env.clearOverrides();
    defer env.clearOverrides();
    try testing.expectEqual(@as(?usize, null), maxTurns(null));
    try env.setOverride(MAX_TURNS_ENV, "2");
    try testing.expectEqual(@as(?usize, 2), maxTurns(null));
    try testing.expectEqual(@as(?usize, 7), maxTurns(7));
    try env.setOverride(MAX_TURNS_ENV, "not a number");
    try testing.expectEqual(@as(?usize, null), maxTurns(null));
}
