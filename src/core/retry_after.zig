//! P4 (PRD #534) response-header-aware retry delay. Mirrors Claude Code's
//! `getRetryDelay` / `getRateLimitResetDelayMs`: when the provider tells us how
//! long to wait (via the `retry-after` header or the
//! `anthropic-ratelimit-unified-reset` header), honor that instead of guessing
//! with client-computed exponential/linear backoff.
//!
//! Pure: no allocation, no IO, no wall clock. The caller passes "now" (unix ms,
//! from `core/clock.zig`'s `nowMillis`) so these functions stay unit-testable
//! without sleeping or touching the clock.
//!
//! Reference: withRetry.ts:530-548 (`getRetryDelay`), :814-822
//! (`getRateLimitResetDelayMs`).

const std = @import("std");
const extractors = @import("../providers/extractors.zig");
const backoff = @import("backoff.zig");

pub const HeaderPair = extractors.HeaderPair;

/// `retry-after: <seconds>`. The reference only handles the integer-seconds
/// form (not the HTTP-date form); match that exactly. Returns the delay in
/// milliseconds, or null when the header is absent or not an integer.
///
/// Clamped to `PERSISTENT_RESET_CAP_MS` (6 hr), the same ceiling the reset
/// header gets. The normal retry path clamps further (60 s), but the
/// unattended one took the server's word as given, so `retry-after: 31536000`
/// parked a CI job for a year -- the documented "up to 6 hr" did not hold.
pub fn parseRetryAfterMs(headers: []const HeaderPair) ?u64 {
    const raw = extractors.findHeader(headers, "retry-after") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;
    const seconds = std.fmt.parseInt(u64, trimmed, 10) catch return null;
    const cap_seconds: u64 = backoff.PERSISTENT_RESET_CAP_MS / 1000;
    // Typed: `@min` against a comptime-known bound narrows to a tiny type.
    const capped: u64 = @min(seconds, cap_seconds);
    return capped * 1000;
}

test "NET-19: retry-after is capped at the six-hour ceiling" {
    const year = [_]HeaderPair{hp("retry-after", "31536000")};
    try testing.expectEqual(@as(?u64, backoff.PERSISTENT_RESET_CAP_MS), parseRetryAfterMs(&year));
    const huge = [_]HeaderPair{hp("retry-after", "1000000000")};
    try testing.expectEqual(@as(?u64, backoff.PERSISTENT_RESET_CAP_MS), serverRequestedDelayMs(&huge, 0));
    // Overflow-sized values are capped too, not dropped to "no header".
    const max = [_]HeaderPair{hp("retry-after", "18446744073709551615")};
    try testing.expectEqual(@as(?u64, backoff.PERSISTENT_RESET_CAP_MS), parseRetryAfterMs(&max));
    const ok = [_]HeaderPair{hp("retry-after", "75")};
    try testing.expectEqual(@as(?u64, 75_000), parseRetryAfterMs(&ok));
}

/// `anthropic-ratelimit-unified-reset: <unix-seconds>`. The reference parses it
/// with `Number(...)`, so tolerate a fractional value (e.g. "1717000000.5") by
/// reading the integer part. Returns `reset*1000 - now_unix_ms`, or null when:
///   - the header is absent or unparseable,
///   - the computed delay is <= 0 (reset is in the past / now).
/// A delay far in the future is clamped to `PERSISTENT_RESET_CAP_MS` (6 hr).
pub fn parseRateLimitResetMs(headers: []const HeaderPair, now_unix_ms: i64) ?u64 {
    const raw = extractors.findHeader(headers, "anthropic-ratelimit-unified-reset") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;

    // Float-tolerant: take the integer part before any '.'.
    const int_part = blk: {
        if (std.mem.indexOfScalar(u8, trimmed, '.')) |dot| break :blk trimmed[0..dot];
        break :blk trimmed;
    };
    if (int_part.len == 0) return null;
    const reset_seconds = std.fmt.parseInt(i64, int_part, 10) catch return null;

    // reset is unix *seconds*; convert to ms before subtracting now (which is
    // already ms). Guard the multiply against overflow.
    // A negative reset (a past or hostile header) is "no reset hint", and
    // checking it before the multiply also keeps `reset_ms - now` from
    // overflowing for values near minInt (a panic in ReleaseSafe).
    if (reset_seconds <= 0) return null;
    if (reset_seconds > std.math.maxInt(i64) / 1000) return null;
    const reset_ms = reset_seconds * 1000;
    const delta = reset_ms -| now_unix_ms;
    if (delta <= 0) return null;

    const delta_u: u64 = @intCast(delta);
    return @min(delta_u, backoff.PERSISTENT_RESET_CAP_MS);
}

/// Pick the delay to wait before the next retry. Precedence mirrors the
/// reference: the rate-limit reset header wins, then `retry-after`, then the
/// caller's client-computed fallback (e.g. `attempt*300` or exponential
/// backoff). This lets a provider that tells us exactly when to come back
/// override our guess, while preserving the existing behavior when no timing
/// header is present.
pub fn effectiveDelayMs(headers: []const HeaderPair, now_unix_ms: i64, computed_fallback_ms: u64) u64 {
    return serverRequestedDelayMs(headers, now_unix_ms) orelse computed_fallback_ms;
}

/// The wait the SERVER asked for, or null when it asked for none -- the same
/// precedence as `effectiveDelayMs` without folding in the caller's guess.
///
/// Split out so a caller can tell the two apart, which matters for jitter: a
/// client-computed backoff SHOULD be spread so simultaneous failures do not
/// retry in lockstep (`backoff.withJitter`), while a server-supplied wait is
/// an instruction to obey exactly -- "if the response has a `retry-after`
/// header, the SDK waits as long as the header says".
pub fn serverRequestedDelayMs(headers: []const HeaderPair, now_unix_ms: i64) ?u64 {
    if (parseRateLimitResetMs(headers, now_unix_ms)) |reset| return reset;
    if (parseRetryAfterMs(headers)) |ra| return ra;
    return null;
}

// --- Tests ---

const testing = std.testing;

fn hp(name: []const u8, value: []const u8) HeaderPair {
    return .{ .name = name, .value = value };
}

test "parseRetryAfterMs integer seconds" {
    const headers = [_]HeaderPair{hp("retry-after", "5")};
    try testing.expectEqual(@as(?u64, 5000), parseRetryAfterMs(&headers));
}

test "parseRetryAfterMs non-numeric returns null" {
    const headers = [_]HeaderPair{hp("retry-after", "notanumber")};
    try testing.expectEqual(@as(?u64, null), parseRetryAfterMs(&headers));
}

test "parseRetryAfterMs absent returns null" {
    const headers = [_]HeaderPair{hp("content-type", "application/json")};
    try testing.expectEqual(@as(?u64, null), parseRetryAfterMs(&headers));
}

test "parseRateLimitResetMs future reset gives positive delay" {
    const now: i64 = 1_717_000_000_000; // ms
    // reset 10s in the future (unix seconds form)
    const headers = [_]HeaderPair{hp("anthropic-ratelimit-unified-reset", "1717000010")};
    try testing.expectEqual(@as(?u64, 10_000), parseRateLimitResetMs(&headers, now));
}

test "parseRateLimitResetMs float-tolerant" {
    const now: i64 = 1_717_000_000_000;
    const headers = [_]HeaderPair{hp("anthropic-ratelimit-unified-reset", "1717000010.75")};
    // integer part used -> 10s
    try testing.expectEqual(@as(?u64, 10_000), parseRateLimitResetMs(&headers, now));
}

test "parseRateLimitResetMs past reset returns null" {
    const now: i64 = 1_717_000_000_000;
    const headers = [_]HeaderPair{hp("anthropic-ratelimit-unified-reset", "1716999990")};
    try testing.expectEqual(@as(?u64, null), parseRateLimitResetMs(&headers, now));
}

test "parseRateLimitResetMs equal-to-now returns null" {
    const now: i64 = 1_717_000_000_000;
    const headers = [_]HeaderPair{hp("anthropic-ratelimit-unified-reset", "1717000000")};
    try testing.expectEqual(@as(?u64, null), parseRateLimitResetMs(&headers, now));
}

test "parseRateLimitResetMs far future clamps to 6hr cap" {
    const now: i64 = 1_717_000_000_000;
    // reset ~1 year out -> clamped to PERSISTENT_RESET_CAP_MS
    const headers = [_]HeaderPair{hp("anthropic-ratelimit-unified-reset", "1748536000")};
    try testing.expectEqual(@as(?u64, backoff.PERSISTENT_RESET_CAP_MS), parseRateLimitResetMs(&headers, now));
}

test "effectiveDelayMs prefers header over computed fallback" {
    const now: i64 = 1_717_000_000_000;
    const headers = [_]HeaderPair{hp("retry-after", "7")};
    try testing.expectEqual(@as(u64, 7000), effectiveDelayMs(&headers, now, 300));
}

test "effectiveDelayMs reset header beats retry-after when both present" {
    const now: i64 = 1_717_000_000_000;
    const headers = [_]HeaderPair{
        hp("retry-after", "5"),
        hp("anthropic-ratelimit-unified-reset", "1717000020"), // 20s
    };
    // reset (20000) wins over retry-after (5000) and the fallback (300)
    try testing.expectEqual(@as(u64, 20_000), effectiveDelayMs(&headers, now, 300));
}

test "effectiveDelayMs falls back to computed when no timing headers" {
    const now: i64 = 1_717_000_000_000;
    const headers = [_]HeaderPair{hp("content-type", "application/json")};
    try testing.expectEqual(@as(u64, 900), effectiveDelayMs(&headers, now, 900));
}

test "effectiveDelayMs falls back when reset is in the past but retry-after absent" {
    const now: i64 = 1_717_000_000_000;
    const headers = [_]HeaderPair{hp("anthropic-ratelimit-unified-reset", "1716999990")};
    try testing.expectEqual(@as(u64, 450), effectiveDelayMs(&headers, now, 450));
}

test "a negative or huge rate-limit reset header is ignored, not an overflow" {
    const now: i64 = 1_700_000_000_000;
    try testing.expect(parseRateLimitResetMs(&.{hp("anthropic-ratelimit-unified-reset", "-9223372036854776")}, now) == null);
    try testing.expect(parseRateLimitResetMs(&.{hp("anthropic-ratelimit-unified-reset", "-9223372036854775808")}, now) == null);
    try testing.expect(parseRateLimitResetMs(&.{hp("anthropic-ratelimit-unified-reset", "9223372036854775807")}, now) == null);
    try testing.expect(parseRateLimitResetMs(&.{hp("anthropic-ratelimit-unified-reset", "1700000060")}, std.math.minInt(i64)) != null);
}
