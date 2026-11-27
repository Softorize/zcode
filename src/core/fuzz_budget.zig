//! Fuzz budget arithmetic for the custom test runner.
//!
//! `.github/workflows/fuzz.yml` advertises a wall-clock budget for the
//! nightly fuzz run via `ZCODE_FUZZ_DURATION_SECONDS`. Before this module
//! existed nothing in the tree read that variable, so the "15 minutes per
//! parser" the workflow promised was really "replay the seed corpus once and
//! exit in 20 seconds". `tools/test_runner.zig` now resolves the budget
//! through here and keeps generating inputs until it is spent.
//!
//! The parsing and slicing live in `src/core/` rather than in the runner
//! itself for two reasons: the runner is the root of the test binary, so
//! nothing can import it to test it, and `src/core/` files are reachable from
//! `zcode_runtime`, which the runner already imports.
//!
//! Everything here is pure: callers hand in the raw environment string, so
//! the unit tests below do not have to mutate the process environment.

const std = @import("std");

/// Total wall-clock budget, in seconds, for the generated-input phase of a
/// whole test binary. Unset / empty / unparseable means "corpus only".
pub const duration_env_var = "ZCODE_FUZZ_DURATION_SECONDS";

/// Optional PRNG seed, so a crash found in CI can be replayed locally.
pub const seed_env_var = "ZCODE_FUZZ_SEED";

/// Upper bound on the accepted budget (24h). A fat-fingered
/// `ZCODE_FUZZ_DURATION_SECONDS=9000000` should not wedge a runner until the
/// job timeout kills it with no output, so clamp rather than honour it.
pub const max_duration_seconds: u64 = 24 * 60 * 60;

/// Parse `ZCODE_FUZZ_DURATION_SECONDS`.
///
/// Fails *open* (returns 0 = corpus only) on anything unparseable, which is
/// deliberate: this controls how long a test run spends looking for crashes,
/// not whether a security check happens. A typo must not silently turn into a
/// multi-hour job, and must not fail the build either -- the seed corpus
/// still runs and still catches regressions.
pub fn parseDurationSeconds(raw: ?[]const u8) u64 {
    const text = std.mem.trim(u8, raw orelse return 0, " \t\r\n");
    if (text.len == 0) return 0;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return 0;
    return @min(parsed, max_duration_seconds);
}

/// Parse `ZCODE_FUZZ_SEED`. Null means "derive one from the clock and print
/// it", so an unseeded run still explores new inputs every night.
pub fn parseSeed(raw: ?[]const u8) ?u64 {
    const text = std.mem.trim(u8, raw orelse return null, " \t\r\n");
    if (text.len == 0) return null;
    return std.fmt.parseInt(u64, text, 10) catch null;
}

/// How much of the remaining budget the next test may spend.
///
/// The runner calls this before every test with the time left until the
/// global deadline and the number of tests still to run (including the one
/// about to start). Dividing this way means the run can never overshoot the
/// requested budget no matter how the fuzz tests are distributed through the
/// binary, while a binary that is *all* fuzz tests still uses essentially the
/// whole budget.
pub fn sliceNanos(remaining_nanos: u64, tests_remaining: usize) u64 {
    if (tests_remaining == 0) return 0;
    return remaining_nanos / tests_remaining;
}
