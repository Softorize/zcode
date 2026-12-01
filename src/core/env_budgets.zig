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
//! `effectiveRetrySplit`, `effectiveTurnBudget`, `resolveMaxTurns`) so the
//! arithmetic and the precedence are unit-testable without a process
//! environment; the `*Override` readers are the thin env layer on top.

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
///   `turn`    -- `agent_history.callWithAdapter`'s turn-level loop, on the
///               NON-streaming branch, the one that nests the adapter's loop
///               inside each of its attempts. The streaming branch nests
///               nothing and gets the whole budget instead; `CallShape` and
///               `effectiveTurnBudget` own that distinction.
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
/// gives the whole of a smaller budget to the turn-level layer.
///
/// This is the split for a call that NESTS -- `adapter.send`, the
/// non-streaming branch. The streaming branch does not nest (`streamLive`, and
/// the `stream` vtable fallback behind it, has no retry loop at all), so
/// factorising its budget would just throw a square root of it away:
/// `CallShape` and `effectiveTurnBudget` are where that distinction lives, and
/// only the `adapter` field of this split is read shape-independently (the
/// adapter is built once per session, before any one call's shape is known,
/// and its budget is only ever SPENT on the nested branch).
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
///
/// `.adapter` is what `agent_history.providerAdapterOverrides` hands the
/// adapter's own `send` loop; `.turn` is the turn-level loop's share on the
/// nested branch only, which is why the turn-level loop reads
/// `effectiveTurnBudget` (shape-aware, and per error class) rather than this.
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

/// Which retry layers one model request will actually pass through, i.e.
/// whether the turn-level loop's attempt wraps an adapter retry loop.
///
/// `agent_history.callWithAdapterOnce` picks its branch from the run's mode
/// and this turn's reporter, both fixed for the whole turn, so the turn-level
/// loop can decide the shape once before its first attempt.
pub const CallShape = enum {
    /// `adapter.send`: the adapter's own `send` retry loop runs INSIDE each of
    /// the turn-level loop's attempts, so the two budgets multiply and the
    /// turn-level layer may only spend its factor of the operator's number.
    nested,
    /// `adapter.streamLive`: no adapter-level retry loop exists on this path
    /// (every in-tree adapter's streaming entrypoint goes straight to the
    /// transport, and the `stream` vtable fallback does too), so the
    /// turn-level loop is the only layer and spends the operator's number
    /// whole.
    streaming,
};

/// What the turn-level loop may spend on one request, per error class.
pub const TurnBudget = struct {
    /// Retries for the generic retriable classes
    /// (`agent_history.isRetriableProviderError`).
    generic: u8,
    /// Retries for the OVERLOAD class (529 / 503 -> `error.ServerOverloaded`),
    /// which the turn-level loop counts separately because it also arms the
    /// configured fallback swap.
    overload: u32,
};

/// The turn-level loop's budgets for a call of this shape.
///
/// Unpinned, both classes keep exactly what they had before this variable was
/// read: `configured` (`Config.provider_retry_count`) for the generic classes
/// and the escalated `backoff.overloadRetryBudget(configured)` for overloads.
/// That escalation exists because `providers/anthropic.zig` hands the first
/// overload straight up -- so the consecutive-overload run can arm the
/// configured fallback swap -- and arming the swap must not cost the DEFAULT
/// configuration, which has no fallback model, the resilience it had.
///
/// Pinned, the operator's number is the ceiling on retrying a failing request
/// whatever status it failed with, so the escalation gives way to it -- but it
/// gives way to the operator's number FACTORISED, not copied, because for
/// every adapter but Anthropic's the overload class nests exactly like the
/// generic one: `providers/common.zig`'s `shouldRetryHttpError` lists
/// `error.ServerOverloaded` as retriable, so an openai / azure / gemini / groq
/// / deepseek / local / openrouter `send` retries overloads in its own loop
/// first. Handing the whole pin to this layer let the two multiply again on
/// the one class the module claims to bound: pinned at 10, the adapter's share
/// of 2 inside an overload budget of 10 was up to 33 requests for a single
/// turn -- 32 retries against a declared ceiling of 10, failing open.
///
/// On the `.streaming` shape nothing nests, so both classes get the whole pin.
/// That is the shape the larger factor existed for in the first place: a
/// `--output-format stream-json --include-partial-messages` run has no adapter
/// retry loop, and a factorised share of the documented default of 10 is 2 --
/// byte-identical to the unpinned `provider_retry_count`, i.e. no change at
/// all for the operator who raised the knob to get more resilience.
pub fn effectiveTurnBudget(configured: u8, pinned: ?u8, shape: CallShape) TurnBudget {
    const total = pinned orelse return .{
        .generic = configured,
        .overload = backoff.overloadRetryBudget(configured),
    };
    const share: u8 = switch (shape) {
        .nested => splitRetryBudget(total).turn,
        .streaming => total,
    };
    return .{ .generic = share, .overload = share };
}

/// `effectiveTurnBudget` with the environment read for the pin.
pub fn turnBudget(configured: u8, shape: CallShape) TurnBudget {
    return effectiveTurnBudget(configured, maxRetriesOverride(), shape);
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
        // And the larger half goes to the turn-level layer, the one that also
        // covers the streaming branch (where it spends the whole budget
        // instead -- see effectiveTurnBudget).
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

test "effectiveTurnBudget keeps the escalated default when nothing is pinned" {
    // Unpinned, in both shapes: the 529 path keeps the budget both layers used
    // to share and the generic path keeps provider_retry_count, exactly as
    // before this variable was read.
    for ([_]CallShape{ .nested, .streaming }) |shape| {
        const budget = effectiveTurnBudget(2, null, shape);
        try testing.expectEqual(@as(u8, 2), budget.generic);
        try testing.expectEqual(backoff.overloadRetryBudget(2), budget.overload);
        try testing.expectEqual(@as(u32, 8), budget.overload);
    }
}

test "a pin bounds the nested layers on the overload class too" {
    // The invariant the module claims, now checked for BOTH error classes and
    // for every value an operator can set. The overload class nests exactly
    // like the generic one for every adapter but Anthropic's (common.zig's
    // shouldRetryHttpError lists error.ServerOverloaded), so handing it the
    // unfactorised pin let the two layers multiply again on the one class the
    // module bounds: pinned at 10 that was 3 adapter attempts x 11 overload
    // attempts = 33 requests for one turn, 32 retries against a ceiling of 10.
    var total: u16 = 0;
    while (total <= std.math.maxInt(u8)) : (total += 1) {
        const pin: u8 = @intCast(total);
        // What agent_history.providerAdapterOverrides hands the adapter's own
        // send loop, which runs inside each nested turn-level attempt.
        const adapter = effectiveRetrySplit(2, pin).adapter;
        const budget = effectiveTurnBudget(2, pin, .nested);
        const generic_attempts = (@as(u32, adapter) + 1) * (@as(u32, budget.generic) + 1);
        const overload_attempts = (@as(u32, adapter) + 1) * (budget.overload + 1);
        try testing.expect(generic_attempts <= @as(u32, pin) + 1);
        try testing.expect(overload_attempts <= @as(u32, pin) + 1);
    }
    // A pin of 0 is an operator asking for exactly one request, whatever it
    // fails with.
    try testing.expectEqual(@as(u8, 0), effectiveTurnBudget(10, 0, .nested).generic);
    try testing.expectEqual(@as(u32, 0), effectiveTurnBudget(10, 0, .nested).overload);
}

test "a pin reaches the streaming path in full" {
    // streamLive has no retry loop of its own, so nothing multiplies under the
    // turn-level loop and a factorised share would just throw a square root of
    // the operator's number away. At the documented default of 10 the share is
    // 2 -- byte-identical to the unpinned provider_retry_count, so an operator
    // raising the knob for a `--include-partial-messages` run got no change at
    // all; at 255 the streaming path got 15 of the 255 asked for.
    const ten = effectiveTurnBudget(2, 10, .streaming);
    try testing.expectEqual(@as(u8, 10), ten.generic);
    try testing.expectEqual(@as(u32, 10), ten.overload);
    const most = effectiveTurnBudget(2, 255, .streaming);
    try testing.expectEqual(@as(u8, 255), most.generic);
    try testing.expectEqual(@as(u32, 255), most.overload);
    // Still a ceiling, not a floor: nothing nests under it, so the whole
    // number is also the whole cost.
    var total: u16 = 0;
    while (total <= std.math.maxInt(u8)) : (total += 1) {
        const pin: u8 = @intCast(total);
        const budget = effectiveTurnBudget(2, pin, .streaming);
        try testing.expect(@as(u32, budget.generic) + 1 <= @as(u32, pin) + 1);
        try testing.expect(budget.overload + 1 <= @as(u32, pin) + 1);
    }
}

test "turnBudget reads CLAUDE_CODE_MAX_RETRIES for both shapes" {
    env.clearOverrides();
    defer env.clearOverrides();
    // Unset: the configured budget and the escalated overload default.
    try testing.expectEqual(@as(u8, 2), turnBudget(2, .nested).generic);
    try testing.expectEqual(@as(u32, 8), turnBudget(2, .streaming).overload);
    try env.setOverride(MAX_RETRIES_ENV, "10");
    try testing.expectEqual(@as(u8, 2), turnBudget(2, .nested).generic);
    try testing.expectEqual(@as(u32, 2), turnBudget(2, .nested).overload);
    try testing.expectEqual(@as(u8, 10), turnBudget(2, .streaming).generic);
    try testing.expectEqual(@as(u32, 10), turnBudget(2, .streaming).overload);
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
