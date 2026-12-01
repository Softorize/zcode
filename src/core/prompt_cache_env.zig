//! `DISABLE_PROMPT_CACHING`: the operator's off switch for prompt caching.
//!
//! Documented as "Set to `1` to disable prompt caching for all models (takes
//! precedence over per-model settings)". Two things in that sentence decide
//! where the check belongs:
//!
//!   - **"for all models"** -- it is not a per-provider or per-model knob, so
//!     it is read at the one seam every provider adapter funnels through:
//!     `prompt_helpers.buildCacheHints`. An empty hint set is already how
//!     zcode says "place no breakpoints this turn" (`/clear`'s
//!     `skip_next_cache` uses the same route), and every adapter's
//!     `cache_control` emission is gated on it. Implementing the switch inside
//!     one adapter would leave the others caching.
//!   - **"takes precedence over per-model settings"** -- a truthy value wins
//!     over configuration, so the env check is OR-ed with
//!     `cfg.prompt_cache_hints_enabled` rather than being a default that
//!     configuration can override.
//!
//! The variable only ever turns caching OFF. Setting it to `0` does not force
//! caching back on over a `prompt_cache_hints_enabled = false` in settings or
//! a `prompt_cache_hints` kill switch: those are the operator's own decision
//! taken by another route, and "disable" has no enabling direction.

const std = @import("std");
const env = @import("env.zig");

/// `DISABLE_PROMPT_CACHING`: truthy disables prompt caching everywhere.
pub const DISABLE_PROMPT_CACHING_ENV: []const u8 = "DISABLE_PROMPT_CACHING";

/// True when the operator has turned prompt caching off from the environment.
pub fn cachingDisabledByEnv() bool {
    return env.isEnvTruthy(DISABLE_PROMPT_CACHING_ENV);
}

const testing = std.testing;

test "DISABLE_PROMPT_CACHING is off unless explicitly set truthy" {
    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expect(!cachingDisabledByEnv());

    try env.setOverride(DISABLE_PROMPT_CACHING_ENV, "1");
    try testing.expect(cachingDisabledByEnv());
}

test "DISABLE_PROMPT_CACHING accepts the documented word forms and ignores the rest" {
    env.clearOverrides();
    defer env.clearOverrides();

    for ([_][]const u8{ "1", "true", "TRUE", "yes", "on" }) |truthy| {
        try env.setOverride(DISABLE_PROMPT_CACHING_ENV, truthy);
        try testing.expect(cachingDisabledByEnv());
    }

    // A falsy or unparseable value leaves caching to configuration -- the
    // switch has no "force caching on" direction.
    for ([_][]const u8{ "0", "false", "off", "", "maybe" }) |not_truthy| {
        try env.setOverride(DISABLE_PROMPT_CACHING_ENV, not_truthy);
        try testing.expect(!cachingDisabledByEnv());
    }
}
