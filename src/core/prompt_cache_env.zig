//! `DISABLE_PROMPT_CACHING` and its per-model arms: the operator's off switch
//! for prompt caching.
//!
//! Documented as five rows (code.claude.com/docs/en/env-vars):
//!
//!   - `DISABLE_PROMPT_CACHING` -- "Set to `1` to disable prompt caching for
//!     all models (takes precedence over per-model settings)"
//!   - `DISABLE_PROMPT_CACHING_SONNET` / `_OPUS` -- "for the default Sonnet /
//!     Opus model"
//!   - `DISABLE_PROMPT_CACHING_HAIKU` -- "for the default Haiku model,
//!     wherever it runs"
//!   - `DISABLE_PROMPT_CACHING_FABLE` -- "for Fable models"
//!
//! Three things in those rows decide where the check belongs:
//!
//!   - **"for all models"** -- the blanket row is not a per-provider knob, so
//!     it is read at the one seam every provider adapter funnels through:
//!     `prompt_helpers.buildCacheHints`. An empty hint set is already how
//!     zcode says "place no breakpoints this turn" (`/clear`'s
//!     `skip_next_cache` uses the same route), and every adapter's
//!     `cache_control` emission is gated on it. Implementing the switch inside
//!     one adapter would leave the others caching.
//!   - **"takes precedence over per-model settings"** -- a truthy value wins
//!     over configuration, so the env check is OR-ed with
//!     `cfg.prompt_cache_hints_enabled` rather than being a default that
//!     configuration can override. It also wins over the per-model arms here:
//!     the blanket row is tested first and short-circuits.
//!   - **the per-model rows name a model, not a provider** -- so they are read
//!     at the same seam, against the model the request is actually going out
//!     on: the session's live model (`AgentRuntime.active_model`), threaded
//!     into `buildCacheHints` as its `wire_model`. NOT `cfg.default_model`:
//!     that is the model the session was *configured* with, and nothing in a
//!     session writes a switch back to it -- `/model`, an `/agent` activation,
//!     an SDK `setActiveModel`, a skill or subagent `model:` override and a
//!     mid-turn fallback swap all move `active_model` alone -- so deciding on
//!     it consults the wrong family in both directions. An operator reaches
//!     for one of these when ONE model's cache behaviour is the problem -- a
//!     gateway that rejects `cache_control` on its Sonnet deployment but not
//!     its Opus one -- and both a CLI that reads only the blanket name and one
//!     that reads the arms against a stale model either keep paying for the
//!     broken writes or lose caching on a model the operator never named.
//!
//!     A fallback swap changes the model after the packet is built, which is
//!     the one place the turn's hints outlive the model they were decided
//!     for; `hintsForModel` re-decides them there.
//!
//! These variables only ever turn caching OFF. Setting one to `0` does not
//! force caching back on over a `prompt_cache_hints_enabled = false` in
//! settings, a `prompt_cache_hints` kill switch, or a truthy sibling: those are
//! the operator's own decision taken by another route, and "disable" has no
//! enabling direction.

const std = @import("std");
const env = @import("env.zig");
const model_alias = @import("model_alias.zig");
const types = @import("types.zig");

/// `DISABLE_PROMPT_CACHING`: truthy disables prompt caching everywhere.
pub const DISABLE_PROMPT_CACHING_ENV: []const u8 = "DISABLE_PROMPT_CACHING";

/// The model families that have a `DISABLE_PROMPT_CACHING_*` arm of their own.
pub const Family = enum {
    fable,
    opus,
    sonnet,
    haiku,

    /// The token that names this family inside a model id. Matched as a whole
    /// hyphen-delimited segment, which is how `sonnet` is found in
    /// `claude-sonnet-4-6` and in a gateway's `gateway-sonnet` without also
    /// matching a model that merely has the letters in it.
    pub fn token(self: Family) []const u8 {
        return switch (self) {
            .fable => "fable",
            .opus => "opus",
            .sonnet => "sonnet",
            .haiku => "haiku",
        };
    }

    /// This family's environment variable.
    pub fn envName(self: Family) []const u8 {
        return switch (self) {
            .fable => "DISABLE_PROMPT_CACHING_FABLE",
            .opus => "DISABLE_PROMPT_CACHING_OPUS",
            .sonnet => "DISABLE_PROMPT_CACHING_SONNET",
            .haiku => "DISABLE_PROMPT_CACHING_HAIKU",
        };
    }

    /// The id this family's alias resolves to, honouring an operator's
    /// `ANTHROPIC_DEFAULT_<FAMILY>_MODEL` / `ZCODE_DEFAULT_<FAMILY>_MODEL`
    /// pin -- `model_alias` is the single owner of those strings.
    ///
    /// Fable has none: its row is documented family-wide ("for Fable models"),
    /// there is no `ANTHROPIC_DEFAULT_FABLE_MODEL`, and so there is no "default
    /// Fable model" id to compare an unrecognised name against.
    fn defaultModel(self: Family) ?[]const u8 {
        return switch (self) {
            .fable => null,
            .opus => model_alias.getDefaultOpusModel(),
            .sonnet => model_alias.getDefaultSonnetModel(),
            .haiku => model_alias.getDefaultHaikuModel(),
        };
    }
};

/// Every arm, in the order a model id is tested against them. The order only
/// matters for an id that carries two family tokens, which no published id
/// does; it is fixed rather than incidental so the answer is stable.
pub const families = [_]Family{ .fable, .opus, .sonnet, .haiku };

/// True when `needle` occurs in `haystack` as a whole `-`-delimited segment,
/// case-insensitively: `sonnet` inside `claude-sonnet-4-6`, `gateway-sonnet`
/// and the bare alias `sonnet`, but not inside `sonnetto-1` or `supersonnet`.
///
/// Case-insensitive because a deployment id may be spelled in any case (see
/// `model_alias`'s note on case-sensitive deployment names); the comparison is
/// what is relaxed, never the model string itself.
fn hasSegment(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) continue;
        const starts_segment = i == 0 or haystack[i - 1] == '-';
        const end = i + needle.len;
        const ends_segment = end == haystack.len or haystack[end] == '-';
        if (starts_segment and ends_segment) return true;
    }
    return false;
}

/// Which family's arm covers `model`, or null when none does (a custom name,
/// a local model, another vendor's id).
///
/// Two passes, in this order:
///
///  1. The family token as a whole segment of the id. Every published id in a
///     family carries it, and so does a sensibly named gateway deployment, so
///     this is the pass that answers for an ordinary run. It also means a
///     sibling build of the family (`claude-sonnet-4-5-20250929` while the
///     default Sonnet is `claude-sonnet-4-6`) is covered: an operator setting
///     the Sonnet arm is describing a model, and the only effect of the switch
///     is to stop asking for cache writes.
///  2. Exact equality with the id the family's alias resolves to. An operator
///     pin need not carry the family token at all
///     (`ANTHROPIC_DEFAULT_SONNET_MODEL=prod-deployment-7`), and that pinned id
///     IS "the default Sonnet model" the docs name. Second, so an unpinned
///     family's built-in default can never shadow a pinned one.
///
/// The `[1m]` long-context suffix is a zcode-side session modifier rather than
/// part of any id, so it is stripped before either pass -- `sonnet[1m]` is the
/// same model as far as this switch is concerned.
pub fn familyOf(model: []const u8) ?Family {
    const base = model_alias.stripOneM(model);
    if (base.len == 0) return null;
    for (families) |family| {
        if (hasSegment(base, family.token())) return family;
    }
    for (families) |family| {
        const default_id = family.defaultModel() orelse continue;
        if (std.ascii.eqlIgnoreCase(base, model_alias.stripOneM(default_id))) return family;
    }
    return null;
}

/// True when the operator has turned prompt caching off from the environment
/// for `model`: the blanket switch, or the arm for `model`'s family.
pub fn cachingDisabledForModel(model: []const u8) bool {
    // "takes precedence over per-model settings": tested first, and a falsy
    // blanket value falls through to the arms rather than overriding them.
    if (env.isEnvTruthy(DISABLE_PROMPT_CACHING_ENV)) return true;
    const family = familyOf(model) orelse return false;
    return env.isEnvTruthy(family.envName());
}

/// The blanket switch on its own, for a caller with no model in hand.
pub fn cachingDisabledByEnv() bool {
    return env.isEnvTruthy(DISABLE_PROMPT_CACHING_ENV);
}

/// `hints` as they may be sent to `model`: the set itself, or none when the
/// operator has turned caching off for that model.
///
/// For the one seam that learns the model AFTER the hints were decided -- a
/// mid-turn fallback swap, which moves `active_model` on while the request
/// already carries the hints built for the overloaded model. Only the
/// turning-off direction can be honoured here (an already-empty set has
/// nothing to restore, and the next turn rebuilds against the new model), and
/// that is the direction with an upstream consequence: a request must never
/// carry `cache_control` to a model whose operator disabled it.
pub fn hintsForModel(hints: []const types.CacheHint, model: []const u8) []const types.CacheHint {
    if (cachingDisabledForModel(model)) return &.{};
    return hints;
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

test "familyOf finds the family token as a whole hyphen-delimited segment" {
    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expectEqual(@as(?Family, .sonnet), familyOf("claude-sonnet-4-5-20250929"));
    try testing.expectEqual(@as(?Family, .opus), familyOf("claude-opus-4-6"));
    try testing.expectEqual(@as(?Family, .haiku), familyOf("claude-haiku-4-5"));
    try testing.expectEqual(@as(?Family, .fable), familyOf("claude-fable-5"));
    // A bare alias is itself a whole segment.
    try testing.expectEqual(@as(?Family, .sonnet), familyOf("sonnet"));
    // A gateway deployment that names the family still matches.
    try testing.expectEqual(@as(?Family, .sonnet), familyOf("gateway-sonnet"));
    // Case does not matter for the comparison.
    try testing.expectEqual(@as(?Family, .opus), familyOf("Claude-OPUS-4-6"));
    // The `[1m]` session modifier is not part of the id.
    try testing.expectEqual(@as(?Family, .sonnet), familyOf("claude-sonnet-4-6[1m]"));

    // Substring hits that are not whole segments are not a family.
    try testing.expectEqual(@as(?Family, null), familyOf("sonnetto-1"));
    try testing.expectEqual(@as(?Family, null), familyOf("supersonnet"));
    try testing.expectEqual(@as(?Family, null), familyOf("qwen3:32b"));
    try testing.expectEqual(@as(?Family, null), familyOf(""));
}

test "familyOf recognises a pinned default model that carries no family token" {
    env.clearOverrides();
    defer env.clearOverrides();

    // The id `sonnet` resolves to IS "the default Sonnet model" the docs name,
    // even when the operator pinned it to something with no `sonnet` in it.
    try testing.expectEqual(@as(?Family, null), familyOf("prod-deployment-7"));
    try env.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "prod-deployment-7");
    try testing.expectEqual(@as(?Family, .sonnet), familyOf("prod-deployment-7"));

    // The token pass runs first, so a pin cannot make an Opus id Sonnet.
    try env.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "claude-opus-4-6");
    try testing.expectEqual(@as(?Family, .opus), familyOf("claude-opus-4-6"));
}

test "DISABLE_PROMPT_CACHING_SONNET turns caching off for Sonnet only" {
    env.clearOverrides();
    defer env.clearOverrides();

    try env.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "claude-sonnet-4-5-20250929");
    try env.setOverride("DISABLE_PROMPT_CACHING_SONNET", "1");

    try testing.expect(cachingDisabledForModel("claude-sonnet-4-5-20250929"));
    // The other families keep caching -- the point of a per-model arm.
    try testing.expect(!cachingDisabledForModel("claude-opus-4-6"));
    try testing.expect(!cachingDisabledForModel("claude-haiku-4-5"));
    try testing.expect(!cachingDisabledForModel("qwen3:32b"));
    // And the blanket name is untouched by the arm.
    try testing.expect(!cachingDisabledByEnv());
}

test "each per-model arm covers its own family and nothing else" {
    env.clearOverrides();
    defer env.clearOverrides();

    const probe = [_]struct { family: Family, model: []const u8 }{
        .{ .family = .sonnet, .model = "claude-sonnet-4-6" },
        .{ .family = .opus, .model = "claude-opus-4-6" },
        .{ .family = .haiku, .model = "claude-haiku-4-5" },
        .{ .family = .fable, .model = "claude-fable-5" },
    };

    for (probe) |on| {
        env.clearOverrides();
        try env.setOverride(on.family.envName(), "1");
        for (probe) |target| {
            const expect_off = target.family == on.family;
            try testing.expectEqual(expect_off, cachingDisabledForModel(target.model));
        }
    }
}

test "the blanket switch takes precedence over the per-model arms" {
    env.clearOverrides();
    defer env.clearOverrides();

    // Truthy blanket: every model loses its breakpoints, whatever the arms say.
    try env.setOverride(DISABLE_PROMPT_CACHING_ENV, "1");
    try env.setOverride("DISABLE_PROMPT_CACHING_SONNET", "0");
    try testing.expect(cachingDisabledForModel("claude-sonnet-4-6"));
    try testing.expect(cachingDisabledForModel("claude-opus-4-6"));

    // Falsy blanket: it has no enabling direction, so a truthy arm still wins.
    try env.setOverride(DISABLE_PROMPT_CACHING_ENV, "0");
    try env.setOverride("DISABLE_PROMPT_CACHING_SONNET", "1");
    try testing.expect(cachingDisabledForModel("claude-sonnet-4-6"));
    try testing.expect(!cachingDisabledForModel("claude-opus-4-6"));
}

test "a per-model arm accepts the documented word forms and ignores the rest" {
    env.clearOverrides();
    defer env.clearOverrides();

    for ([_][]const u8{ "1", "true", "TRUE", "yes", "on" }) |truthy| {
        try env.setOverride("DISABLE_PROMPT_CACHING_HAIKU", truthy);
        try testing.expect(cachingDisabledForModel("claude-haiku-4-5"));
    }
    for ([_][]const u8{ "0", "false", "off", "", "maybe" }) |not_truthy| {
        try env.setOverride("DISABLE_PROMPT_CACHING_HAIKU", not_truthy);
        try testing.expect(!cachingDisabledForModel("claude-haiku-4-5"));
    }
}

test "no arm set leaves every model caching" {
    env.clearOverrides();
    defer env.clearOverrides();

    for ([_][]const u8{
        "claude-sonnet-4-6",
        "claude-opus-4-6",
        "claude-haiku-4-5",
        "claude-fable-5",
        "gpt-4o",
        "",
    }) |model| {
        try testing.expect(!cachingDisabledForModel(model));
    }
}

test "hintsForModel drops a mid-turn swap's inherited hints when the new model's arm is set" {
    // The fallback path reaches this holding the hints built for the model
    // that went overloaded. A swap into a family the operator disabled must
    // not carry them onto the wire.
    env.clearOverrides();
    defer env.clearOverrides();

    const built = [_]types.CacheHint{
        .{ .key = "prefix:anthropic:claude-sonnet-4-6:1", .ttl_seconds = 3600 },
        .{ .key = "history:2", .ttl_seconds = 1200 },
    };

    // Nothing set: the swap keeps the breakpoints it was given.
    try testing.expectEqual(@as(usize, 2), hintsForModel(&built, "claude-opus-4-6").len);

    try env.setOverride("DISABLE_PROMPT_CACHING_OPUS", "1");
    try testing.expectEqual(@as(usize, 0), hintsForModel(&built, "claude-opus-4-6").len);
    // The arm names Opus, so a swap into Haiku is unaffected by it.
    try testing.expectEqual(@as(usize, 2), hintsForModel(&built, "claude-haiku-4-5").len);

    // The blanket switch covers whatever the swap landed on.
    env.clearOverrides();
    try env.setOverride(DISABLE_PROMPT_CACHING_ENV, "1");
    try testing.expectEqual(@as(usize, 0), hintsForModel(&built, "claude-haiku-4-5").len);

    // No enabling direction: an empty set stays empty, so a `/break-cache`
    // bust or a blanket-disabled build cannot come back through this seam.
    env.clearOverrides();
    try testing.expectEqual(@as(usize, 0), hintsForModel(&.{}, "claude-opus-4-6").len);
}
