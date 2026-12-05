//! P4 (PRD #534) retry backoff schedule. Mirrors Claude Code's persistent
//! retry: exponential delay from a base, capped at a max, with a separate cap on
//! consecutive 529 (overloaded) responses. Pure: no allocation, no IO, no clock.

const std = @import("std");

pub const BASE_DELAY_MS: u64 = 500;
pub const MAX_DELAY_MS: u64 = 5 * 60 * 1000; // 5 minutes
pub const MAX_CONSECUTIVE_529: u32 = 3;

/// Upper bound on the computed exponential backoff in persistent/unattended
/// retry mode (Task 7.8). Mirrors the reference's PERSISTENT_MAX_BACKOFF_MS (5
/// min). Aliased to MAX_DELAY_MS since the existing schedule already caps there;
/// named separately so the persistent path reads intent-first.
pub const PERSISTENT_MAX_BACKOFF_MS: u64 = MAX_DELAY_MS; // 5 minutes

/// Upper bound on how long a single rate-limit reset header can ask us to wait.
/// Mirrors the reference's PERSISTENT_RESET_CAP_MS (6 hours): a hostile or buggy
/// `anthropic-ratelimit-unified-reset` value cannot stall a retry indefinitely.
pub const PERSISTENT_RESET_CAP_MS: u64 = 6 * 60 * 60 * 1000; // 6 hours

/// In persistent mode a single wait can be up to PERSISTENT_RESET_CAP_MS (6 hr).
/// Sleeping that long in one call would make ESC unresponsive, so the persistent
/// retry loop chunks the wait into HEARTBEAT_INTERVAL_MS pieces and checks for
/// cancellation between chunks. Mirrors the reference's HEARTBEAT_INTERVAL_MS
/// (30 s). Pure constant; the chunking loop lives at the call site.
pub const HEARTBEAT_INTERVAL_MS: u64 = 30 * 1000; // 30 seconds

/// Delay before retry `attempt` (0-based: attempt 0 is the first retry). Doubles
/// per attempt from `base_ms`, capped at `max_ms`. Deterministic (no jitter) so
/// it is testable; callers may add jitter at the call site.
pub fn delayMs(attempt: u32, base_ms: u64, max_ms: u64) u64 {
    if (attempt >= 63) return max_ms;
    const shifted = std.math.shl(u64, base_ms, attempt);
    // shl saturates poorly on overflow; guard explicitly.
    if (attempt >= 40 or shifted > max_ms or shifted < base_ms) return max_ms;
    return @min(shifted, max_ms);
}

/// How much of a computed backoff may be added back as jitter, as a divisor:
/// the wait becomes `delay + rand(0, delay / JITTER_DIVISOR)`, i.e. up to
/// +25%. Chosen rather than full jitter (`rand(0, delay)`) because the lower
/// bound is what makes a schedule *a* schedule: an exponential backoff whose
/// waits can collapse to zero is no longer a backoff, and the existing
/// schedule tests would have nothing left to assert.
pub const JITTER_DIVISOR: u64 = 4;

/// Spread a computed backoff so that N clients that failed on the same
/// provider hiccup do not all come back on the same millisecond.
///
/// Pure: the randomness is an ARGUMENT, not a call into `core/rng.zig`, so the
/// arithmetic is testable and the one impure call stays at the retry loop.
///
/// Only ever applied to a wait this client COMPUTED. A wait the server asked
/// for -- `retry-after`, `anthropic-ratelimit-unified-reset` -- is an
/// instruction ("the SDK waits as long as the header says"), so padding it
/// would be disobeying it and shortening it would be hammering the server
/// before it said to come back.
pub fn withJitter(delay_ms: u64, randomness: u64) u64 {
    if (delay_ms == 0) return 0;
    const span = delay_ms / JITTER_DIVISOR;
    if (span == 0) return delay_ms;
    // `span + 1` so the top of the range is reachable; saturating add so a
    // delay already at the u64 ceiling cannot wrap to a zero wait.
    return delay_ms +| (randomness % (span + 1));
}

/// Base / cap of the overload (529, 503) retry schedule owned by the
/// turn-level loop. Same numbers the provider adapter's own loop used
/// (`circuit_breaker.backoffDelayMs(retries, 100, 30_000)`) before overload
/// retries were consolidated into one layer, so an overload burst is ridden
/// out on the schedule it always was: 100ms doubling to 30s.
pub const OVERLOAD_BASE_DELAY_MS: u64 = 100;
pub const OVERLOAD_MAX_DELAY_MS: u64 = 30 * 1000;

/// How many times the turn-level retry loop may retry an overload.
///
/// An overload is the ONE error class the provider adapter hands straight up
/// instead of absorbing, because the run of consecutive overloads is counted
/// at the turn level and that count is what arms the configured
/// `--fallback-model` swap. That makes the turn-level loop the only layer
/// retrying overloads, so it has to carry what the two nested layers spent
/// between them -- otherwise arming the swap would have been paid for with the
/// default configuration's resilience, where no fallback is configured at all
/// and an overload burst is simply a burst to ride out.
///
/// The adapter made `n + 1` attempts inside each of the turn-level loop's
/// `n + 1` attempts, so the single-layer equivalent is `(n + 1)^2 - 1` retries
/// after the first request. Every other error class still retries in both
/// layers, so this is also what keeps the most transient class there is from
/// being the least resilient one.
pub fn overloadRetryBudget(provider_retry_count: u8) u32 {
    const per_layer: u32 = @as(u32, provider_retry_count) + 1;
    return per_layer * per_layer - 1;
}

/// Whether to keep retrying given the attempt count and the run of consecutive
/// 529 responses. Stops once `consecutive_529` reaches its cap or `attempt`
/// reaches `max_attempts`.
pub fn shouldRetry(attempt: u32, max_attempts: u32, consecutive_529: u32) bool {
    if (consecutive_529 >= MAX_CONSECUTIVE_529) return false;
    return attempt < max_attempts;
}

const testing = std.testing;

test "delayMs doubles then caps" {
    try testing.expectEqual(@as(u64, 500), delayMs(0, BASE_DELAY_MS, MAX_DELAY_MS));
    try testing.expectEqual(@as(u64, 1000), delayMs(1, BASE_DELAY_MS, MAX_DELAY_MS));
    try testing.expectEqual(@as(u64, 2000), delayMs(2, BASE_DELAY_MS, MAX_DELAY_MS));
    try testing.expectEqual(@as(u64, 4000), delayMs(3, BASE_DELAY_MS, MAX_DELAY_MS));
    // far out, must be capped, never overflow
    try testing.expectEqual(MAX_DELAY_MS, delayMs(50, BASE_DELAY_MS, MAX_DELAY_MS));
    try testing.expectEqual(MAX_DELAY_MS, delayMs(1000, BASE_DELAY_MS, MAX_DELAY_MS));
}

test "overloadRetryBudget covers both layers' old nested budget" {
    // Default config: provider_retry_count 2 -> the adapter's 3 attempts
    // inside the turn loop's 3 attempts were 9 requests, i.e. 8 retries.
    try testing.expectEqual(@as(u32, 8), overloadRetryBudget(2));
    try testing.expectEqual(@as(u32, 3), overloadRetryBudget(1));
    try testing.expectEqual(@as(u32, 15), overloadRetryBudget(3));
    // A zero budget (config rejects it, but the arithmetic must not wrap) is
    // the one-request case: no retries.
    try testing.expectEqual(@as(u32, 0), overloadRetryBudget(0));
    // And the widest configured value stays in range.
    try testing.expectEqual(@as(u32, 65_535), overloadRetryBudget(255));
}

test "overload schedule is the adapter's old exponential one" {
    try testing.expectEqual(@as(u64, 100), delayMs(0, OVERLOAD_BASE_DELAY_MS, OVERLOAD_MAX_DELAY_MS));
    try testing.expectEqual(@as(u64, 200), delayMs(1, OVERLOAD_BASE_DELAY_MS, OVERLOAD_MAX_DELAY_MS));
    try testing.expectEqual(@as(u64, 1600), delayMs(4, OVERLOAD_BASE_DELAY_MS, OVERLOAD_MAX_DELAY_MS));
    // ...capped, never linear: the collapsed budget must not also mean a
    // collapsed backoff.
    try testing.expectEqual(OVERLOAD_MAX_DELAY_MS, delayMs(20, OVERLOAD_BASE_DELAY_MS, OVERLOAD_MAX_DELAY_MS));
}

test "withJitter never shortens a wait and never exceeds +25%" {
    // The invariant that matters: the computed schedule is the FLOOR, so an
    // exponential backoff stays exponential however the randomness lands.
    for ([_]u64{ 0, 1, 3, 4, 100, 500, 30_000, 300_000 }) |base| {
        for ([_]u64{ 0, 1, 7, 12_345, std.math.maxInt(u64) }) |r| {
            const got = withJitter(base, r);
            try testing.expect(got >= base);
            try testing.expect(got <= base + base / JITTER_DIVISOR);
        }
    }
    // A zero wait stays zero (nothing to spread), and a wait too small to
    // divide is returned unchanged rather than rounded up.
    try testing.expectEqual(@as(u64, 0), withJitter(0, 999));
    try testing.expectEqual(@as(u64, 3), withJitter(3, 999));
    // The whole jitter range is reachable at both ends.
    try testing.expectEqual(@as(u64, 500), withJitter(500, 0));
    try testing.expectEqual(@as(u64, 625), withJitter(500, 125));
    // A delay at the u64 ceiling must saturate, not wrap to a zero wait.
    try testing.expect(withJitter(std.math.maxInt(u64), std.math.maxInt(u64)) == std.math.maxInt(u64));
}

test "shouldRetry honors attempt and 529 caps" {
    try testing.expect(shouldRetry(0, 5, 0));
    try testing.expect(shouldRetry(4, 5, 2));
    try testing.expect(!shouldRetry(5, 5, 0)); // attempts exhausted
    try testing.expect(!shouldRetry(0, 5, MAX_CONSECUTIVE_529)); // 529 cap hit
}

test "delayMs caps at PERSISTENT_MAX_BACKOFF_MS in persistent schedule" {
    // The persistent/unattended retry path (Task 7.8) uses BASE_DELAY_MS doubled
    // per attempt but never exceeding PERSISTENT_MAX_BACKOFF_MS (5 min). Early
    // attempts grow; late attempts saturate at the 5-minute cap.
    try testing.expectEqual(@as(u64, 500), delayMs(0, BASE_DELAY_MS, PERSISTENT_MAX_BACKOFF_MS));
    try testing.expectEqual(@as(u64, 64_000), delayMs(7, BASE_DELAY_MS, PERSISTENT_MAX_BACKOFF_MS));
    // Attempt 10 -> 500 << 10 = 512000 which exceeds the 5-minute (300000) cap.
    try testing.expectEqual(PERSISTENT_MAX_BACKOFF_MS, delayMs(10, BASE_DELAY_MS, PERSISTENT_MAX_BACKOFF_MS));
    try testing.expectEqual(PERSISTENT_MAX_BACKOFF_MS, delayMs(100, BASE_DELAY_MS, PERSISTENT_MAX_BACKOFF_MS));
    // The cap really is 5 minutes.
    try testing.expectEqual(@as(u64, 5 * 60 * 1000), PERSISTENT_MAX_BACKOFF_MS);
}
