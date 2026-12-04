//! Reasoning-effort level resolution + persistence helpers (commands-sweep-08).
//!
//! Ports the precedence and messaging that claude-code-main/src/utils/effort.ts
//! and src/commands/effort/effort.tsx implement around `effortLevel`:
//!
//!   - getEffortEnvOverride()  reads CLAUDE_CODE_EFFORT_LEVEL; "unset"/"auto"
//!                             means "force no override" (env clears any
//!                             persisted level), a valid level overrides, and
//!                             an unset/invalid env var means "no env opinion".
//!   - resolveAppliedEffort()  env override -> persisted setting -> default,
//!                             with env winning over everything.
//!   - toPersistableEffort()   which levels are written to userSettings vs
//!                             session-only ("auto" is session-only: selecting
//!                             it clears the persisted setting).
//!
//! This module is the pure decision/text layer so the precedence and the
//! "(this session only)" / env-conflict messaging can be unit-tested without a
//! live runtime. The side effects (mutating runtime.reasoning_effort, writing
//! the user config) live in repl_commands.zig and config_parse.zig.
//!
//! zcode has no "ant" subscriber concept, so `max` is treated as a persistable
//! level like low/medium/high (the reference makes `max` session-only for
//! non-ant users; that subscription gate does not exist locally). `auto` is the
//! only session-only level here, mirroring the reference clearing the setting
//! on `/effort auto`.

const std = @import("std");
const env = @import("env.zig");
const types = @import("types.zig");

const ReasoningEffort = types.ReasoningEffort;

/// Environment variable that overrides the reasoning-effort level. Mirrors the
/// reference's CLAUDE_CODE_EFFORT_LEVEL.
pub const ENV_VAR: []const u8 = "CLAUDE_CODE_EFFORT_LEVEL";

/// The outcome of reading CLAUDE_CODE_EFFORT_LEVEL, mirroring the reference's
/// `EffortValue | null | undefined` tri-state from getEffortEnvOverride():
///   - .none    : env var is unset or holds an unrecognised value (undefined).
///                The env has no opinion; fall through to the persisted/default.
///   - .force_auto : env var is "auto"/"unset" (null). The env explicitly says
///                "no override" and clears any persisted level for the session.
///   - .level   : env var is a valid level; it wins over everything.
pub const EnvOverride = union(enum) {
    none,
    force_auto,
    level: ReasoningEffort,
};

/// Read CLAUDE_CODE_EFFORT_LEVEL and classify it. Pure-ish: reads the env via
/// core/env.zig (which consults the in-process override map first, so tests can
/// inject a value with env.setOverride without touching the real environment).
pub fn envOverride() EnvOverride {
    const raw = env.getenv(ENV_VAR) orelse return .none;
    return classifyEnv(raw);
}

/// Pure classification of a raw env-var string. Split out so tests can exercise
/// every branch without going through process env at all.
pub fn classifyEnv(raw: []const u8) EnvOverride {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .none;
    if (std.ascii.eqlIgnoreCase(trimmed, "auto") or std.ascii.eqlIgnoreCase(trimmed, "unset")) {
        return .force_auto;
    }
    if (ReasoningEffort.fromString(trimmed)) |eff| {
        // fromString maps "auto"/"unset" to .auto, but we already handled those
        // above as force_auto; anything that resolves to .auto here would be a
        // spelling we want to treat as no-override, so guard it.
        if (eff == .auto) return .force_auto;
        return .{ .level = eff };
    }
    return .none;
}

/// Whether a level is persisted to the user settings (vs session-only). low,
/// medium, high, xhigh, max persist; auto is session-only (selecting it clears
/// the persisted setting). Mirrors toPersistableEffort, minus the ant `max`
/// gate.
///
/// `ultracode` is session-only too, and for a different reason than `auto`:
/// the `effortLevel` setting's documented type is one of low/medium/high/xhigh,
/// so there is no spelling for "ultracode" to be written back as, and
/// `--effort ultracode` is documented not to persist either.
pub fn isPersistable(level: ReasoningEffort) bool {
    return switch (level) {
        .auto, .ultracode => false,
        .low, .medium, .high, .xhigh, .max => true,
    };
}

/// Parse a `maxEffortLevel` value into the cap it sets, or null for "no cap".
///
/// The cap vocabulary is narrower than the level vocabulary. The documented
/// type is `"low"`, `"medium"`, `"high"`, `"xhigh"` or `"max"`, and `"max"` is
/// spelled out as the value that "sets no cap" -- which is why it comes back
/// as null here rather than as `.max`. An empty, unset or unrecognised value
/// is no cap either: a cap is a narrowing policy and a typo must not be able
/// to invent one.
pub fn parseCap(raw: []const u8) ?ReasoningEffort {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const level = ReasoningEffort.fromString(trimmed) orelse return null;
    return switch (level) {
        // "A `max` value sets no cap".
        .max => null,
        // Neither is a position on the dial a cap can sit at.
        .auto, .ultracode => null,
        .low, .medium, .high, .xhigh => level,
    };
}

/// Lower `level` to `cap` when it sits above it. This is the whole of
/// `maxEffortLevel`: "Any higher level runs at the cap instead, including one
/// from `/effort`, the `/model` picker, `--effort`, `CLAUDE_CODE_EFFORT_LEVEL`,
/// a skill's or subagent's `effort` frontmatter, or the model's own default."
/// So the cap is applied AFTER the precedence chain has picked a winner, not
/// as another contender inside it -- every one of those sources loses to it.
///
/// `.auto` under a cap resolves to the cap rather than staying `.auto`:
/// `.auto` means "say nothing and let the model's default stand", and that
/// default can be above the cap, which is exactly the case the documentation
/// covers with "Claude Code sends its own default for the model, lowered to
/// that cap". `parseCap` has already turned the no-cap spellings into null, so
/// an unconfigured session still sends nothing.
pub fn applyCap(level: ReasoningEffort, cap: ?ReasoningEffort) ReasoningEffort {
    const ceiling = cap orelse return level;
    const ceiling_rank = ceiling.rank() orelse return level;
    const level_rank = level.rank() orelse return ceiling;
    return if (level_rank <= ceiling_rank) level else ceiling;
}

/// Whether `level` is still a choice under `cap`: "Levels above the cap aren't
/// offered in the `/effort` picker". Only levels strictly above the cap drop
/// out. `auto` survives any cap -- it is not a level above it but the
/// "clear my override and take the model's default (lowered to the cap)"
/// choice, and removing it would leave a capped session no way back.
pub fn isOfferedUnderCap(level: ReasoningEffort, cap: ?ReasoningEffort) bool {
    const ceiling = cap orelse return true;
    const ceiling_rank = ceiling.rank() orelse return true;
    const level_rank = level.rank() orelse return true;
    return level_rank <= ceiling_rank;
}

/// Which effort levels a model offers. "The available effort levels depend on
/// the model. Models not listed here do not support effort."
pub const ModelLevels = enum {
    /// The model has no effort levels at all, so the request carries no effort
    /// parameter whatever the session asked for.
    none,
    /// low, medium, high, max -- the Opus 4.6 / Sonnet 4.6 set, which has no
    /// `xhigh` in it.
    no_xhigh,
    /// low, medium, high, xhigh, max.
    all,
};

/// Classify `model` against the documented per-model level table. Matching is
/// on the version segment rather than on a full id, because the same version
/// arrives spelled several ways (`claude-opus-5`, a dated
/// `claude-opus-5-20260401`, a `claude-opus-5[1m]` session modifier, a
/// gateway's `anthropic/claude-opus-5`), and dots are folded to dashes so the
/// `claude-opus-4.6` spelling classifies with `claude-opus-4-6`.
pub fn modelLevels(model: []const u8) ModelLevels {
    var buf: [128]u8 = undefined;
    const take = @min(model.len, buf.len);
    for (model[0..take], 0..) |c, i| {
        buf[i] = if (c == '.') '-' else std.ascii.toLower(c);
    }
    const id = buf[0..take];

    const has = struct {
        fn f(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    }.f;

    // "Fable models | low, medium, high, xhigh, max"
    if (has(id, "fable")) return .all;
    // "Opus 5.5, Sonnet 5.5, Haiku 5.5, Opus 5, Sonnet 5, Opus 4.8, and Opus
    // 4.7 | low, medium, high, xhigh, max". The `-5` families are matched by
    // their major so a 5.x point release lands here without an edit; 4.7 and
    // 4.8 are named because 4.x is otherwise the row below (or no row at all).
    if (has(id, "opus-5") or has(id, "sonnet-5") or has(id, "haiku-5")) return .all;
    if (has(id, "opus-4-7") or has(id, "opus-4-8")) return .all;
    // "Opus 4.6 and Sonnet 4.6 | low, medium, high, max"
    if (has(id, "opus-4-6") or has(id, "sonnet-4-6")) return .no_xhigh;
    // Everything else, including Opus 4.5 and the whole 3.x family.
    return .none;
}

/// The level `model` actually runs `level` at, or null when the model has no
/// effort levels and the request must carry no effort parameter at all.
///
/// "If you set a level the active model does not support, Claude Code falls
/// back to the highest supported level at or below the one you set. For
/// example, `xhigh` runs as `high` on Opus 4.6."
pub fn clampToModel(level: ReasoningEffort, model: []const u8) ?ReasoningEffort {
    return switch (modelLevels(model)) {
        .none => null,
        .all => level,
        .no_xhigh => switch (level) {
            .xhigh, .ultracode => .high,
            else => level,
        },
    };
}

/// Resolve the effort level that should actually be applied, following the full
/// precedence chain env override -> persisted setting -> default. Mirrors
/// resolveAppliedEffort. `persisted` is the level loaded from config (`.auto`
/// when nothing is persisted). The default is `.auto` (let the provider pick).
pub fn resolveApplied(override: EnvOverride, persisted: ReasoningEffort) ReasoningEffort {
    switch (override) {
        .level => |lvl| return lvl,
        .force_auto => return .auto,
        .none => return persisted,
    }
}

/// Convenience: resolve the startup effort from the persisted config string,
/// honoring CLAUDE_CODE_EFFORT_LEVEL. `persisted_str` is cfg.reasoning_effort.
/// An unparseable persisted string is treated as `.auto`.
pub fn resolveStartup(persisted_str: []const u8) ReasoningEffort {
    const persisted = ReasoningEffort.fromString(persisted_str) orelse .auto;
    return resolveApplied(envOverride(), persisted);
}

/// `resolveStartup` with the `maxEffortLevel` cap applied on top, which is the
/// form every live session wants: the cap binds the whole precedence chain
/// (env var, persisted setting, and the `--effort` flag, which main.zig has
/// already written into `cfg.reasoning_effort` by the time this runs), so it
/// has to be the last word rather than one more contender.
///
/// `cap_str` is `cfg.max_effort_level` -- `""` when nothing set one.
pub fn resolveStartupCapped(persisted_str: []const u8, cap_str: []const u8) ReasoningEffort {
    return applyCap(resolveStartup(persisted_str), parseCap(cap_str));
}

/// Build the user-facing message for `/effort <level>`, mirroring the
/// reference's setEffortValue / unsetEffortLevel messaging (effort.tsx:15-110):
///
///   - When the env override conflicts with the chosen level (env set to a
///     DIFFERENT level, or env pins a level while the user chose auto), report
///     that the env wins this session. The not-persistable case (auto) gets a
///     "session-only (nothing saved)" phrasing; the persistable case gets the
///     "clear it and X takes over" phrasing.
///   - Otherwise report "Set effort level to X[ (this session only)]: desc",
///     where the suffix appears only when the level is not persistable.
///
/// `env_raw` is the literal CLAUDE_CODE_EFFORT_LEVEL value (for the message);
/// pass null when the env is unset. Caller owns the returned slice.
pub fn buildSetMessage(
    allocator: std.mem.Allocator,
    chosen: ReasoningEffort,
    override: EnvOverride,
    env_raw: ?[]const u8,
) ![]u8 {
    const persistable = isPersistable(chosen);

    // Does the env override actually conflict with what the user asked for? The
    // env only "wins" visibly when its effective level differs from `chosen`.
    const conflict = switch (override) {
        .none => false,
        .force_auto => chosen != .auto,
        .level => |lvl| lvl != chosen,
    };

    if (conflict) {
        const raw = env_raw orelse ENV_VAR;
        if (!persistable) {
            return std.fmt.allocPrint(
                allocator,
                "Not applied: {s}={s} overrides effort this session, and {s} is session-only (nothing saved)",
                .{ ENV_VAR, raw, chosen.toString() },
            );
        }
        return std.fmt.allocPrint(
            allocator,
            "{s}={s} overrides this session - clear it and {s} takes over",
            .{ ENV_VAR, raw, chosen.toString() },
        );
    }

    const suffix: []const u8 = if (persistable) "" else " (this session only)";
    return std.fmt.allocPrint(
        allocator,
        "Set effort level to {s}{s}: {s}",
        .{ chosen.toString(), suffix, chosen.description() },
    );
}

const testing = std.testing;

test "buildSetMessage: persistable, no env conflict -> no suffix, no env note" {
    const msg = try buildSetMessage(testing.allocator, .medium, .none, null);
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "Set effort level to medium") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "(this session only)") == null);
    try testing.expect(std.mem.indexOf(u8, msg, ENV_VAR) == null);
}

test "buildSetMessage: auto is session-only -> suffix present" {
    const msg = try buildSetMessage(testing.allocator, .auto, .none, null);
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "(this session only)") != null);
}

test "buildSetMessage: persistable level with conflicting env -> override note" {
    const msg = try buildSetMessage(testing.allocator, .low, .{ .level = .high }, "high");
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, ENV_VAR) != null);
    try testing.expect(std.mem.indexOf(u8, msg, "takes over") != null);
}

test "buildSetMessage: matching env is not a conflict" {
    // env=medium and the user picks medium -> the outcome is the same, so no note.
    const msg = try buildSetMessage(testing.allocator, .medium, .{ .level = .medium }, "medium");
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, ENV_VAR) == null);
    try testing.expect(std.mem.indexOf(u8, msg, "Set effort level to medium") != null);
}

test "buildSetMessage: auto with conflicting pinned env -> session-only note" {
    const msg = try buildSetMessage(testing.allocator, .auto, .{ .level = .high }, "high");
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "session-only") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "Not applied") != null);
}

test "buildSetMessage has no long dashes" {
    const msg = try buildSetMessage(testing.allocator, .low, .{ .level = .high }, "high");
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "\u{2014}") == null);
    try testing.expect(std.mem.indexOf(u8, msg, "\u{2013}") == null);
}

test "classifyEnv: unset / empty / unknown -> none" {
    try testing.expect(classifyEnv("") == .none);
    try testing.expect(classifyEnv("   ") == .none);
    try testing.expect(classifyEnv("bogus") == .none);
}

test "classifyEnv: auto/unset -> force_auto" {
    try testing.expect(classifyEnv("auto") == .force_auto);
    try testing.expect(classifyEnv("AUTO") == .force_auto);
    try testing.expect(classifyEnv(" unset ") == .force_auto);
}

test "classifyEnv: valid levels -> level" {
    try testing.expectEqual(ReasoningEffort.low, classifyEnv("low").level);
    try testing.expectEqual(ReasoningEffort.medium, classifyEnv("MEDIUM").level);
    try testing.expectEqual(ReasoningEffort.high, classifyEnv("high").level);
    try testing.expectEqual(ReasoningEffort.max, classifyEnv("max").level);
}

test "isPersistable: auto and ultracode are session-only, the rest persist" {
    try testing.expect(!isPersistable(.auto));
    try testing.expect(!isPersistable(.ultracode));
    try testing.expect(isPersistable(.low));
    try testing.expect(isPersistable(.medium));
    try testing.expect(isPersistable(.high));
    try testing.expect(isPersistable(.xhigh));
    try testing.expect(isPersistable(.max));
}

test "classifyEnv: xhigh is its own level, not a synonym for max" {
    try testing.expectEqual(ReasoningEffort.xhigh, classifyEnv("xhigh").level);
    try testing.expectEqual(ReasoningEffort.ultracode, classifyEnv("ultracode").level);
}

test "parseCap: max and the non-levels set no cap" {
    // "A `max` value sets no cap".
    try testing.expect(parseCap("max") == null);
    try testing.expect(parseCap("") == null);
    try testing.expect(parseCap("   ") == null);
    try testing.expect(parseCap("auto") == null);
    try testing.expect(parseCap("ultracode") == null);
    try testing.expect(parseCap("nonsense") == null);
}

test "parseCap: the documented cap values" {
    try testing.expectEqual(ReasoningEffort.low, parseCap("low").?);
    try testing.expectEqual(ReasoningEffort.medium, parseCap(" MEDIUM ").?);
    try testing.expectEqual(ReasoningEffort.high, parseCap("high").?);
    try testing.expectEqual(ReasoningEffort.xhigh, parseCap("xhigh").?);
}

test "applyCap: a higher level runs at the cap" {
    try testing.expectEqual(ReasoningEffort.low, applyCap(.xhigh, .low));
    try testing.expectEqual(ReasoningEffort.low, applyCap(.max, .low));
    try testing.expectEqual(ReasoningEffort.low, applyCap(.ultracode, .low));
    try testing.expectEqual(ReasoningEffort.high, applyCap(.max, .high));
}

test "applyCap: a level at or below the cap is untouched" {
    try testing.expectEqual(ReasoningEffort.low, applyCap(.low, .high));
    try testing.expectEqual(ReasoningEffort.high, applyCap(.high, .high));
    // ultracode shares xhigh's rank, so an xhigh cap has nothing to lower.
    try testing.expectEqual(ReasoningEffort.ultracode, applyCap(.ultracode, .xhigh));
}

test "applyCap: no cap leaves every level alone" {
    for ([_]ReasoningEffort{ .auto, .low, .medium, .high, .xhigh, .max, .ultracode }) |lvl| {
        try testing.expectEqual(lvl, applyCap(lvl, null));
    }
}

test "applyCap: auto under a cap sends the cap, not nothing" {
    // "Claude Code sends its own default for the model, lowered to that cap."
    try testing.expectEqual(ReasoningEffort.low, applyCap(.auto, .low));
    // ... and with no cap configured, auto still means "say nothing".
    try testing.expectEqual(ReasoningEffort.auto, applyCap(.auto, parseCap("max")));
}

test "resolveStartupCapped: the cap outranks the env var and the persisted level" {
    defer env.clearOverrides();
    try testing.expectEqual(ReasoningEffort.low, resolveStartupCapped("xhigh", "low"));
    try env.setOverride(ENV_VAR, "max");
    try testing.expectEqual(ReasoningEffort.medium, resolveStartupCapped("low", "medium"));
    // An uncapped session is byte-for-byte the old behaviour.
    try testing.expectEqual(ReasoningEffort.max, resolveStartupCapped("low", ""));
}

test "modelLevels: the documented per-model table" {
    // low, medium, high, xhigh, max
    for ([_][]const u8{
        "claude-opus-5",
        "claude-opus-5-20260401",
        "claude-opus-5[1m]",
        "anthropic/claude-sonnet-5",
        "claude-haiku-5-5",
        "claude-opus-5-5",
        "claude-fable-5",
        "claude-opus-4-7",
        "claude-opus-4-8",
        "claude-opus-4.7",
    }) |id| {
        try testing.expectEqual(ModelLevels.all, modelLevels(id));
    }
    // low, medium, high, max
    for ([_][]const u8{ "claude-opus-4-6", "claude-sonnet-4-6", "claude-opus-4.6" }) |id| {
        try testing.expectEqual(ModelLevels.no_xhigh, modelLevels(id));
    }
    // "Models not listed here do not support effort."
    for ([_][]const u8{
        "claude-opus-4-5-20251101",
        "claude-haiku-4-5",
        "claude-sonnet-4-5",
        "claude-3-opus",
        "claude-3-7-sonnet",
        "gpt-5",
        "",
    }) |id| {
        try testing.expectEqual(ModelLevels.none, modelLevels(id));
    }
}

test "modelLevels: a dated 4.50 id is not read as the 5 family" {
    try testing.expectEqual(ModelLevels.none, modelLevels("claude-opus-4-50-20251101"));
}

test "clampToModel: a model with no levels carries no effort at all" {
    try testing.expect(clampToModel(.max, "claude-3-opus") == null);
    try testing.expect(clampToModel(.auto, "claude-3-opus") == null);
}

test "clampToModel: xhigh runs as high on a model without it" {
    try testing.expectEqual(ReasoningEffort.high, clampToModel(.xhigh, "claude-opus-4-6").?);
    try testing.expectEqual(ReasoningEffort.high, clampToModel(.ultracode, "claude-opus-4-6").?);
    try testing.expectEqual(ReasoningEffort.max, clampToModel(.max, "claude-opus-4-6").?);
    try testing.expectEqual(ReasoningEffort.xhigh, clampToModel(.xhigh, "claude-opus-5").?);
}

test "resolveApplied: env level wins over persisted" {
    try testing.expectEqual(ReasoningEffort.high, resolveApplied(.{ .level = .high }, .low));
}

test "resolveApplied: force_auto wins over persisted" {
    try testing.expectEqual(ReasoningEffort.auto, resolveApplied(.force_auto, .high));
}

test "resolveApplied: no env opinion falls through to persisted" {
    try testing.expectEqual(ReasoningEffort.medium, resolveApplied(.none, .medium));
    try testing.expectEqual(ReasoningEffort.auto, resolveApplied(.none, .auto));
}

test "resolveStartup reads CLAUDE_CODE_EFFORT_LEVEL via the override map" {
    defer env.clearOverrides();

    // No env opinion: persisted wins.
    try testing.expectEqual(ReasoningEffort.medium, resolveStartup("medium"));

    // Env pins high: overrides the persisted low.
    try env.setOverride(ENV_VAR, "high");
    try testing.expectEqual(ReasoningEffort.high, resolveStartup("low"));

    // Env says auto/unset: clears the persisted high.
    try env.setOverride(ENV_VAR, "unset");
    try testing.expectEqual(ReasoningEffort.auto, resolveStartup("high"));
}
