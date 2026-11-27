//! Unit tests for `src/core/fuzz_budget.zig`.
//!
//! The module itself belongs to the `zcode_runtime` module (that is the only
//! module `tools/test_runner.zig` can import), and a file may belong to
//! exactly one module -- so the tests live here, in the root module, and
//! reach the logic through `zcode_runtime`.

const std = @import("std");
const rt = @import("zcode_runtime");

const parseDurationSeconds = rt.fuzz_budget.parseDurationSeconds;
const parseSeed = rt.fuzz_budget.parseSeed;
const sliceNanos = rt.fuzz_budget.sliceNanos;
const max_duration_seconds = rt.fuzz_budget.max_duration_seconds;

const testing = std.testing;

test "fuzz budget: an unset or blank duration means corpus-only" {
    try testing.expectEqual(@as(u64, 0), parseDurationSeconds(null));
    try testing.expectEqual(@as(u64, 0), parseDurationSeconds(""));
    try testing.expectEqual(@as(u64, 0), parseDurationSeconds("   \t\n"));
}

test "fuzz budget: the workflow's advertised 900s budget is honoured" {
    // Regression guard for enterprise-ops-006: fuzz.yml set
    // ZCODE_FUZZ_DURATION_SECONDS=900 and nothing in the tree read it.
    try testing.expectEqual(@as(u64, 900), parseDurationSeconds("900"));
    try testing.expectEqual(@as(u64, 900), parseDurationSeconds(" 900\n"));
}

test "fuzz budget: a garbage duration falls back to corpus-only, not a crash" {
    try testing.expectEqual(@as(u64, 0), parseDurationSeconds("abc"));
    try testing.expectEqual(@as(u64, 0), parseDurationSeconds("-5"));
    try testing.expectEqual(@as(u64, 0), parseDurationSeconds("900s"));
    try testing.expectEqual(@as(u64, 0), parseDurationSeconds("1e3"));
}

test "fuzz budget: an absurd duration is clamped instead of honoured" {
    try testing.expectEqual(max_duration_seconds, parseDurationSeconds("9000000"));
    try testing.expectEqual(max_duration_seconds, parseDurationSeconds("18446744073709551615"));
}

test "fuzz budget: seed parsing round-trips and tolerates junk" {
    try testing.expectEqual(@as(?u64, null), parseSeed(null));
    try testing.expectEqual(@as(?u64, null), parseSeed(""));
    try testing.expectEqual(@as(?u64, null), parseSeed("not-a-seed"));
    try testing.expectEqual(@as(?u64, 42), parseSeed("42"));
    try testing.expectEqual(@as(?u64, 42), parseSeed(" 42 "));
}

test "fuzz budget: slicing never overshoots the remaining budget" {
    // Ten tests left, 10s of budget: 1s each.
    try testing.expectEqual(@as(u64, 1_000_000_000), sliceNanos(10_000_000_000, 10));
    // Last test gets whatever is left.
    try testing.expectEqual(@as(u64, 10_000_000_000), sliceNanos(10_000_000_000, 1));
    // Budget already spent.
    try testing.expectEqual(@as(u64, 0), sliceNanos(0, 7));
    // No tests left: nothing to hand out, and no division by zero.
    try testing.expectEqual(@as(u64, 0), sliceNanos(10_000_000_000, 0));

    // Summing the slices over a whole run stays inside the budget.
    const budget_ns: u64 = 900 * std.time.ns_per_s;
    var remaining = budget_ns;
    var left: usize = 13;
    var spent: u64 = 0;
    while (left > 0) : (left -= 1) {
        const slice = sliceNanos(remaining, left);
        spent += slice;
        remaining -= slice;
    }
    try testing.expect(spent <= budget_ns);
}
