//! How long the prompt cache holds the main conversation.
//!
//! Prompt caching has two orthogonal operator decisions: *whether* to place
//! `cache_control` breakpoints at all (`core/prompt_cache_env.zig`'s
//! `DISABLE_PROMPT_CACHING`) and *how long* the entries those breakpoints
//! create should live. This module owns the second one. It is a billing
//! decision, not a correctness one -- the API charges a one-hour cache write
//! at a higher rate than a five-minute one -- which is why it has a precedence
//! chain of its own rather than riding on the on/off switch.
//!
//! The documented chain, highest authority first:
//!
//!   1. `FORCE_PROMPT_CACHING_5M` -- "force the 5-minute prompt cache TTL even
//!      when 1-hour TTL would otherwise apply. Overrides
//!      `CLAUDE_CODE_PROMPT_CACHE_TTL` ... and the `promptCacheTtl` ...
//!      settings". The one direction that can only ever make a request
//!      cheaper, so it sits on top.
//!   2. `CLAUDE_CODE_PROMPT_CACHE_TTL` -- `5m` or `1h`, "the only values
//!      Claude Code accepts". "Takes precedence over the `promptCacheTtl`
//!      setting and over `ENABLE_PROMPT_CACHING_1H`".
//!   3. the `promptCacheTtl` setting, same two values, from merged
//!      settings.json (`Config.prompt_cache_ttl`).
//!   4. `ENABLE_PROMPT_CACHING_1H` -- the older boolean form, "set to 1 to
//!      request a 1-hour prompt cache TTL instead of the default 5 minutes",
//!      explicitly outranked by the two variables above.
//!
//! Unset at every level means the five-minute lifetime, which is the API's own
//! default for an API-key request. A value outside the two-item enum (`30m`,
//! `3600`, prose) is ignored rather than guessed at: the field is a protocol
//! enum, and inventing a lifetime from a typo would silently change what the
//! operator is billed.
//!
//! `wireTtl` is deliberately empty for the five-minute lifetime. Omitting the
//! field asks for exactly the lifetime an explicit `"ttl":"5m"` would, so the
//! default path's request body stays byte-identical to what it was before this
//! knob existed -- nothing to re-baseline, and no new field for a gateway that
//! only speaks the older shape to choke on.

const std = @import("std");
const env = @import("env.zig");

/// `5m` or `1h`, "the only values Claude Code accepts".
pub const Ttl = enum {
    five_minutes,
    one_hour,

    /// The Messages API `cache_control.ttl` spelling, or null when the
    /// lifetime is the API's own default and the field is better left off.
    /// See the module comment for why five minutes is a null rather than
    /// `"5m"`.
    pub fn wireValue(self: Ttl) ?[]const u8 {
        return switch (self) {
            .five_minutes => null,
            .one_hour => "1h",
        };
    }
};

/// `CLAUDE_CODE_PROMPT_CACHE_TTL`: the main conversation's lifetime, above the
/// setting and above `ENABLE_PROMPT_CACHING_1H`.
pub const TTL_ENV: []const u8 = "CLAUDE_CODE_PROMPT_CACHE_TTL";

/// `FORCE_PROMPT_CACHING_5M`: truthy pins five minutes over everything else.
pub const FORCE_5M_ENV: []const u8 = "FORCE_PROMPT_CACHING_5M";

/// `ENABLE_PROMPT_CACHING_1H`: the older boolean form of "ask for the hour",
/// outranked by both the variable and the setting above it.
pub const ENABLE_1H_ENV: []const u8 = "ENABLE_PROMPT_CACHING_1H";

/// The beta token a one-hour cache write needs on the `anthropic-beta` header.
/// A `ttl` of `1h` without it is a 400 from the Messages API, so the two are
/// decided from the same resolved lifetime (see `providers/anthropic.zig`'s
/// `betaValueForRequest`) and can never disagree.
pub const EXTENDED_TTL_BETA: []const u8 = "extended-cache-ttl-2025-04-11";

/// Parse one `5m` / `1h` spelling. Case- and whitespace-insensitive; null for
/// anything else, including an empty value.
pub fn parse(raw: []const u8) ?Ttl {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "5m")) return .five_minutes;
    if (std.ascii.eqlIgnoreCase(trimmed, "1h")) return .one_hour;
    return null;
}

/// The lifetime this run's main-conversation requests ask for, given the
/// merged `promptCacheTtl` setting (`""` when unset). Reads the three
/// environment arms itself, because every one of them outranks or is outranked
/// by the setting and splitting the chain across two call sites is how a
/// precedence bug gets in.
pub fn resolve(setting: []const u8) Ttl {
    if (env.isEnvTruthy(FORCE_5M_ENV)) return .five_minutes;
    if (env.getenv(TTL_ENV)) |raw| {
        if (parse(raw)) |ttl| return ttl;
    }
    if (parse(setting)) |ttl| return ttl;
    if (env.isEnvTruthy(ENABLE_1H_ENV)) return .one_hour;
    return .five_minutes;
}

/// `resolve` collapsed to what a request body carries: the `ttl` string, or
/// `""` when the field is omitted. The shape `types.ModelRequest` holds, so a
/// provider adapter never has to know the precedence chain.
pub fn wireTtl(setting: []const u8) []const u8 {
    return resolve(setting).wireValue() orelse "";
}

const testing = std.testing;

test "parse accepts only the two documented spellings" {
    try testing.expectEqual(Ttl.five_minutes, parse("5m").?);
    try testing.expectEqual(Ttl.one_hour, parse("1h").?);
    // Case and surrounding whitespace are not the operator's mistake to pay for.
    try testing.expectEqual(Ttl.one_hour, parse(" 1H \n").?);
    try testing.expectEqual(Ttl.five_minutes, parse("5M").?);

    // Everything else is "no choice made", never a guess.
    for ([_][]const u8{ "", "   ", "30m", "2h", "3600", "1 h", "one hour", "default" }) |bad| {
        try testing.expect(parse(bad) == null);
    }
}

test "resolve defaults to five minutes with nothing set" {
    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expectEqual(Ttl.five_minutes, resolve(""));
    try testing.expectEqualStrings("", wireTtl(""));
}

test "CLAUDE_CODE_PROMPT_CACHE_TTL asks for the hour" {
    env.clearOverrides();
    defer env.clearOverrides();

    try env.setOverride(TTL_ENV, "1h");
    try testing.expectEqual(Ttl.one_hour, resolve(""));
    try testing.expectEqualStrings("1h", wireTtl(""));
}

test "the promptCacheTtl setting asks for the hour when no variable is set" {
    env.clearOverrides();
    defer env.clearOverrides();

    try testing.expectEqual(Ttl.one_hour, resolve("1h"));
    try testing.expectEqualStrings("1h", wireTtl("1h"));
    try testing.expectEqual(Ttl.five_minutes, resolve("5m"));
    try testing.expectEqualStrings("", wireTtl("5m"));
}

test "the variable outranks the setting in both directions" {
    env.clearOverrides();
    defer env.clearOverrides();

    try env.setOverride(TTL_ENV, "5m");
    try testing.expectEqual(Ttl.five_minutes, resolve("1h"));

    try env.setOverride(TTL_ENV, "1h");
    try testing.expectEqual(Ttl.one_hour, resolve("5m"));
}

test "an unparseable variable falls through to the setting rather than resetting it" {
    env.clearOverrides();
    defer env.clearOverrides();

    // A typo'd variable is not an instruction to bill at the default rate:
    // the next authority down still speaks.
    try env.setOverride(TTL_ENV, "30m");
    try testing.expectEqual(Ttl.one_hour, resolve("1h"));
}

test "FORCE_PROMPT_CACHING_5M overrides the variable and the setting" {
    env.clearOverrides();
    defer env.clearOverrides();

    try env.setOverride(FORCE_5M_ENV, "1");
    try env.setOverride(TTL_ENV, "1h");
    try testing.expectEqual(Ttl.five_minutes, resolve("1h"));

    try env.setOverride(ENABLE_1H_ENV, "1");
    try testing.expectEqual(Ttl.five_minutes, resolve("1h"));
}

test "ENABLE_PROMPT_CACHING_1H is the lowest authority" {
    env.clearOverrides();
    defer env.clearOverrides();

    try env.setOverride(ENABLE_1H_ENV, "1");
    try testing.expectEqual(Ttl.one_hour, resolve(""));

    // Both of the two newer, more specific arms outrank it.
    try testing.expectEqual(Ttl.five_minutes, resolve("5m"));
    try env.setOverride(TTL_ENV, "5m");
    try testing.expectEqual(Ttl.five_minutes, resolve(""));
}
