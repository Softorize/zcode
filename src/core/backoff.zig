//! P4 (PRD #534) retry backoff schedule. Mirrors Claude Code's persistent
//! retry: exponential delay from a base, capped at a max, with a separate cap on
//! consecutive 529 (overloaded) responses.
//!
//! The schedule itself is pure: no allocation, no IO, no clock. The one
//! exception is `overloadBasePinMs` (and the two readers over it), the thin
//! environment layer over the pure `clampOverloadBaseDelayMs`; the arithmetic
//! and the parse are unit-testable without a process environment, as in
//! `core/env_budgets.zig`.

const std = @import("std");
const env = @import("env.zig");
const wire_limits = @import("wire_limits.zig");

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

/// `CLAUDE_CODE_OVERLOADED_RETRY_BASE_DELAY_MS`: "Starting delay in
/// milliseconds of the backoff between retries of a request that the API
/// rejects with a 529 overloaded error (default: 500). Raise it to spread the
/// retries over a longer window when the API is at capacity. Give whole
/// milliseconds from 500 to 32000 in plain digits."
pub const OVERLOAD_BASE_DELAY_ENV: []const u8 = "CLAUDE_CODE_OVERLOADED_RETRY_BASE_DELAY_MS";

/// The documented window an operator value is read in. A value outside it is
/// pulled to the nearest end rather than dropped: an operator who asked for a
/// longer window than the variable can express still gets the longest one it
/// can, which is the unsurprising reading of a too-big number -- the same call
/// `env_budgets.maxRetriesOverride` makes for a budget beyond `u8`.
pub const OVERLOAD_BASE_DELAY_MIN_MS: u64 = 500;
pub const OVERLOAD_BASE_DELAY_MAX_MS: u64 = 32_000;

/// Pure half of `overloadBasePinMs`: the operator's raw value (or null when
/// the variable is unset) to the base delay they PINNED, or null for "no
/// operator opinion".
///
/// The number format is the tree's one reading of a numeric Claude Code
/// variable (`wire_limits.parseEnvMagnitude`): surrounding whitespace trimmed,
/// `_` digit separators stripped, scientific notation accepted. An env var
/// arrives with whatever the thing that set it left on -- a trailing newline
/// from `$(cat /etc/zcode/delay)`, a stray space from a configmap -- and a
/// second, stricter parser here would read exactly those as unset and drop a
/// fleet that believes it is spread over 10 s back onto the built-in base,
/// silently.
///
/// Anything that is not a number at all ("ten-seconds", `${BACKOFF_MS}`,
/// `10s`) still reads as no opinion, which is the documented treatment of
/// "any other value" and keeps a templating accident a fast retry rather than
/// a long stall. A number OUTSIDE the window clamps instead, because the two
/// say different things: an operator who wrote 600000 asked for the longest
/// window the variable has, and one who wrote `${BACKOFF_MS}` asked for
/// nothing. `env_budgets.maxRetriesOverride` splits the same two cases the
/// same way.
///
/// Null is "no opinion", not a delay, because each retry layer has its own
/// built-in base to fall back to (see `baseDelayMsFor`): the turn-level
/// overload schedule starts at `OVERLOAD_BASE_DELAY_MS` (100 ms), an
/// adapter's own `send` loop at `common.ADAPTER_RETRY_BASE_MS`, and the
/// unattended/persistent loop at `BASE_DELAY_MS`. Resolving the fallback here
/// would have handed all three the same number and quietly changed two of
/// them.
///
/// NOTE: the unpinned turn-level base is 100 ms, BELOW
/// `OVERLOAD_BASE_DELAY_MIN_MS` and below the documented default of 500 ms.
/// The window bounds what an operator may *pin*; the unpinned default is
/// still the schedule the two nested retry layers always spent between them
/// (see the constants above). Raising it to 500 ms is a separate change --
/// every other retry timing in the tree, and the retry scenarios that pin
/// them, is measured against 100 ms -- so it is deliberately NOT folded in
/// here.
pub fn clampOverloadBaseDelayMs(raw: ?[]const u8) ?u64 {
    const text = raw orelse return null;
    const magnitude = wire_limits.parseEnvMagnitude(text) orelse return null;
    // Compared as floats: the parse deliberately does not narrow, so a value
    // far beyond `u64` (`1e30`) has to clamp to the top of the window rather
    // than trap on the conversion.
    if (magnitude <= @as(f64, @floatFromInt(OVERLOAD_BASE_DELAY_MIN_MS))) return OVERLOAD_BASE_DELAY_MIN_MS;
    if (magnitude >= @as(f64, @floatFromInt(OVERLOAD_BASE_DELAY_MAX_MS))) return OVERLOAD_BASE_DELAY_MAX_MS;
    return @intFromFloat(@floor(magnitude));
}

/// The base delay the operator pinned for the overload class, or null when
/// they pinned nothing readable. Thin environment layer over
/// `clampOverloadBaseDelayMs`.
pub fn overloadBasePinMs() ?u64 {
    return clampOverloadBaseDelayMs(env.getenv(OVERLOAD_BASE_DELAY_ENV));
}

/// The base a retry schedule starts from for `err`, given the built-in base
/// of the layer that is about to wait.
///
/// `CLAUDE_CODE_OVERLOADED_RETRY_BASE_DELAY_MS` is the one knob an operator
/// has on a capacity burst, and a 529 is retried by THREE loops in this tree,
/// not one: the turn-level overload branch, the unattended/persistent branch
/// ahead of it, and -- for every provider but Anthropic, whose adapter hands
/// the first overload straight up -- the adapter's own `send` loop, which
/// `common.shouldRetryHttpError` lists `error.ServerOverloaded` as retriable
/// for. A pin wired into only one of them leaves the other two re-hammering
/// the at-capacity endpoint on their built-in base, which is exactly the
/// failure the variable exists to stop. Every loop that waits for an overload
/// resolves its base through here.
///
/// The pin is read for the OVERLOAD class only: it is named for the 529 and
/// the other retriable classes (a 500, a transport hiccup, a rate limit with
/// its own `retry-after`) are not what the operator slowed down.
pub fn baseDelayMsFor(err: anyerror, builtin_base_ms: u64) u64 {
    if (err != error.ServerOverloaded) return builtin_base_ms;
    return overloadBasePinMs() orelse builtin_base_ms;
}

/// The base the turn-level 529 retry schedule starts from for this run: the
/// operator's pin when one is set and readable, otherwise
/// `OVERLOAD_BASE_DELAY_MS`.
pub fn overloadBaseDelayMsFromEnv() u64 {
    return baseDelayMsFor(error.ServerOverloaded, OVERLOAD_BASE_DELAY_MS);
}

/// A layer's own cap, raised if need be to the base it is starting from.
///
/// The top of the operator window (32 s) is ABOVE both 30 s caps in the tree
/// (`OVERLOAD_MAX_DELAY_MS` and `common.ADAPTER_RETRY_MAX_MS`), and a cap
/// below the base would silently hand back a shorter first wait than the one
/// that was asked for -- `delayMs` and `circuit_breaker.backoffDelayMs` both
/// return `max_ms` as soon as the shifted base exceeds it, including at
/// attempt 0. A pin is a floor on the first wait, not a suggestion, so every
/// layer that starts from a pinned base passes its cap through here.
pub fn capAtLeastBase(max_ms: u64, base_ms: u64) u64 {
    return @max(max_ms, base_ms);
}

/// The cap the turn-level 529 schedule doubles toward, given the base it
/// starts from. `OVERLOAD_MAX_DELAY_MS` (30 s) unless a pin is above it; see
/// `capAtLeastBase`.
pub fn overloadMaxDelayMs(base_ms: u64) u64 {
    return capAtLeastBase(OVERLOAD_MAX_DELAY_MS, base_ms);
}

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

test "clampOverloadBaseDelayMs reads the documented number format" {
    // Unset is no opinion, so each layer keeps its own built-in base.
    try testing.expectEqual(@as(?u64, null), clampOverloadBaseDelayMs(null));
    try testing.expectEqual(@as(?u64, null), clampOverloadBaseDelayMs(""));

    // In-window values pass through verbatim, including both ends.
    try testing.expectEqual(@as(?u64, 10_000), clampOverloadBaseDelayMs("10000"));
    try testing.expectEqual(@as(?u64, 500), clampOverloadBaseDelayMs("500"));
    try testing.expectEqual(@as(?u64, 32_000), clampOverloadBaseDelayMs("32000"));

    // The format every numeric Claude Code variable is read in, because a
    // value arrives with whatever the thing that set it left on: a `$(cat
    // /etc/zcode/delay)` newline, a configmap's stray space, the documented
    // `_` separators and scientific notation. Reading these as unset would
    // drop a fleet that believes it is spread over 10 s back to the built-in
    // base without a word.
    for ([_][]const u8{
        "10000\n",
        " 10000",
        "\t10000 \r\n",
        "10_000",
        "1e4",
        "10000.0",
        "+10000",
        // Hex lands in the window as 10000 too: `wire_limits.parseEnvMagnitude`
        // is the ONE parser for these variables, and a stricter second one
        // here is the defect this replaced.
        "0x2710",
    }) |good| {
        try testing.expectEqual(@as(?u64, 10_000), clampOverloadBaseDelayMs(good));
    }

    // Out-of-window NUMBERS clamp to the nearest end rather than dropping:
    // 600000 asked for the longest window the variable has.
    try testing.expectEqual(@as(?u64, OVERLOAD_BASE_DELAY_MIN_MS), clampOverloadBaseDelayMs("1"));
    try testing.expectEqual(@as(?u64, OVERLOAD_BASE_DELAY_MIN_MS), clampOverloadBaseDelayMs("0"));
    try testing.expectEqual(@as(?u64, OVERLOAD_BASE_DELAY_MAX_MS), clampOverloadBaseDelayMs("600000"));
    // Still a number an operator wrote, just one no u64 holds.
    try testing.expectEqual(
        @as(?u64, OVERLOAD_BASE_DELAY_MAX_MS),
        clampOverloadBaseDelayMs("99999999999999999999999999"),
    );
    try testing.expectEqual(@as(?u64, OVERLOAD_BASE_DELAY_MAX_MS), clampOverloadBaseDelayMs("1e30"));

    // What is not a NUMBER is no opinion -- a fast retry, never a long stall.
    for ([_][]const u8{
        "ten-seconds",
        "10s",
        "10 000",
        "-10000",
        "1e400", // overflows to inf, which is not a wait anyone asked for
        "${BACKOFF_MS}",
        "0b101",
    }) |bad| {
        try testing.expectEqual(@as(?u64, null), clampOverloadBaseDelayMs(bad));
    }
}

test "every loop that waits out a 529 resolves its base through the pin" {
    // `baseDelayMsFor` is the seam the three retry loops share. Unpinned,
    // each keeps the base it had: 100ms turn-level, 500ms persistent, and
    // whatever an adapter's `send` loop passes in.
    try env.setOverride(OVERLOAD_BASE_DELAY_ENV, "");
    defer env.clearOverrides();
    try testing.expectEqual(OVERLOAD_BASE_DELAY_MS, baseDelayMsFor(error.ServerOverloaded, OVERLOAD_BASE_DELAY_MS));
    try testing.expectEqual(BASE_DELAY_MS, baseDelayMsFor(error.ServerOverloaded, BASE_DELAY_MS));
    try testing.expectEqual(@as(u64, 100), baseDelayMsFor(error.ServerOverloaded, 100));

    // Pinned, all three start from the pin -- the variable is useless if it
    // reaches only the one loop that happens to be on the Anthropic path.
    try env.setOverride(OVERLOAD_BASE_DELAY_ENV, "10000");
    try testing.expectEqual(@as(u64, 10_000), baseDelayMsFor(error.ServerOverloaded, OVERLOAD_BASE_DELAY_MS));
    try testing.expectEqual(@as(u64, 10_000), baseDelayMsFor(error.ServerOverloaded, BASE_DELAY_MS));
    try testing.expectEqual(@as(u64, 10_000), baseDelayMsFor(error.ServerOverloaded, 100));
    try testing.expectEqual(@as(u64, 10_000), overloadBaseDelayMsFromEnv());

    // ...and only for the overload class. The variable is named for the 529;
    // a 500, a transport hiccup or a rate limit is not what was slowed down.
    for ([_]anyerror{
        error.RateLimited,
        error.HttpTransport,
        error.ConnectionTimeout,
        error.HttpStatusCode,
    }) |other| {
        try testing.expectEqual(@as(u64, 100), baseDelayMsFor(other, 100));
        try testing.expectEqual(BASE_DELAY_MS, baseDelayMsFor(other, BASE_DELAY_MS));
    }
}

test "a pinned base never shortens a wait by outrunning its layer's cap" {
    // Both 30s caps in the tree are BELOW the top of the operator window, and
    // a cap under the base hands back `max_ms` even at attempt 0.
    const top = OVERLOAD_BASE_DELAY_MAX_MS;
    try testing.expectEqual(top, capAtLeastBase(OVERLOAD_MAX_DELAY_MS, top));
    try testing.expectEqual(top, delayMs(0, top, capAtLeastBase(OVERLOAD_MAX_DELAY_MS, top)));
    // Unpinned, every cap is untouched.
    try testing.expectEqual(OVERLOAD_MAX_DELAY_MS, capAtLeastBase(OVERLOAD_MAX_DELAY_MS, OVERLOAD_BASE_DELAY_MS));
    try testing.expectEqual(PERSISTENT_MAX_BACKOFF_MS, capAtLeastBase(PERSISTENT_MAX_BACKOFF_MS, top));
}

test "a pinned overload base is the floor on the first 529 wait" {
    // The point of the variable: attempt 0 waits the pinned base, and the
    // schedule still doubles out of it toward its cap.
    const base = clampOverloadBaseDelayMs("10000").?;
    const cap = overloadMaxDelayMs(base);
    try testing.expectEqual(@as(u64, 10_000), delayMs(0, base, cap));
    try testing.expectEqual(@as(u64, 20_000), delayMs(1, base, cap));
    try testing.expectEqual(cap, delayMs(2, base, cap));

    // The top of the window is above OVERLOAD_MAX_DELAY_MS, so the cap has to
    // rise with it or the first wait would come back shorter than the pin.
    const top = clampOverloadBaseDelayMs("32000").?;
    try testing.expectEqual(@as(u64, 32_000), delayMs(0, top, overloadMaxDelayMs(top)));
    // Unpinned, the cap is unchanged.
    try testing.expectEqual(OVERLOAD_MAX_DELAY_MS, overloadMaxDelayMs(OVERLOAD_BASE_DELAY_MS));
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
