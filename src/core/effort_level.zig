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
/// `.auto` is NOT lowered to the cap here, because it is not a position on the
/// dial that could be above one: it is the "send no level" choice. A cap that
/// rewrote it into an explicit level would take that choice away -- and the
/// two places it would be taken away are the two that matter most. `/effort
/// auto` is documented as "clear your saved level for the active model", so a
/// capped session would save the cap as its new permanent level by asking to
/// clear one; and the effort band budgets 0 for `.auto` but 2048 for `.low`,
/// so a cap alone would switch extended thinking ON for every session that
/// had none, raising what a turn costs through the key whose only job is to
/// lower it.
///
/// A capped `auto` session does still put a level on the wire -- "if a
/// `maxEffortLevel` setting below `max` applies to the active model, Claude
/// Code sends its own default for the model, lowered to that cap", while
/// `/effort status` keeps reporting `auto`. That substitution belongs to the
/// request, not to the session level, and lives in `resolveWireEffort`.
pub fn applyCap(level: ReasoningEffort, cap: ?ReasoningEffort) ReasoningEffort {
    const ceiling = cap orelse return level;
    const ceiling_rank = ceiling.rank() orelse return level;
    const level_rank = level.rank() orelse return level;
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

/// Lower-case `model` and fold dots to dashes into `buf`, so the several
/// spellings of one version (`claude-opus-4.6`, `claude-opus-4-6`, a dated id,
/// a `[1m]` session modifier, a gateway prefix) all match one needle. Shared
/// by every per-model table below.
fn normalizedId(model: []const u8, buf: *[128]u8) []const u8 {
    const take = @min(model.len, buf.len);
    for (model[0..take], 0..) |c, i| {
        buf[i] = if (c == '.') '-' else std.ascii.toLower(c);
    }
    return buf[0..take];
}

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// Classify `model` against the documented per-model level table. Matching is
/// on the version segment rather than on a full id, because the same version
/// arrives spelled several ways (`claude-opus-5`, a dated
/// `claude-opus-5-20260401`, a `claude-opus-5[1m]` session modifier, a
/// gateway's `anthropic/claude-opus-5`), and dots are folded to dashes so the
/// `claude-opus-4.6` spelling classifies with `claude-opus-4-6`.
pub fn modelLevels(model: []const u8) ModelLevels {
    var buf: [128]u8 = undefined;
    const id = normalizedId(model, &buf);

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

/// The level `model` runs at when nothing in the session asked for one, or
/// null when the model has no effort levels at all.
///
/// "The model's default effort: Fable 5.2, Opus 5.5, Sonnet 5.5, and Haiku 5.5
/// default to `medium`, and Opus 4.7 defaults to `xhigh`. Other models in the
/// effort levels table default to `high`."
///
/// This is step 5 of the documented resolution chain -- the step that applies
/// when nothing above it did -- so it is what an otherwise unconfigured
/// session puts on the wire, not merely what a cap lowers. See
/// `resolveWireEffort` and `sendsNoEffortLevel` for the one state in which no
/// parameter is sent at all.
pub fn modelDefaultEffort(model: []const u8) ?ReasoningEffort {
    if (modelLevels(model) == .none) return null;
    var buf: [128]u8 = undefined;
    const id = normalizedId(model, &buf);

    // The point releases that default to `medium`. Matched before the bare
    // major families below, which default to `high`.
    if (has(id, "fable-5-2") or has(id, "opus-5-5") or
        has(id, "sonnet-5-5") or has(id, "haiku-5-5")) return .medium;
    // "Opus 4.7 defaults to `xhigh`."
    if (has(id, "opus-4-7")) return .xhigh;
    return .high;
}

/// Whether this session sends no effort level at all.
///
/// There is exactly one documented way to ask for that, and it is not "leave
/// everything unconfigured": "To have Claude Code send none, start `claude`
/// from a shell that exports `CLAUDE_CODE_EFFORT_LEVEL` with the value `auto`
/// or the value `unset`, which do the same thing." Those two spellings are
/// precisely what `classifyEnv` already folds into `.force_auto`, so the
/// switch is read off the same classification the rest of the chain uses
/// rather than re-parsed here.
///
/// An unconfigured session is NOT this state: step 5 of the chain is "the
/// model's default effort", so the parameter is present and carries that
/// default. Reading "or unset" in the variable's row as "or leave the
/// variable unset" is what made zcode send no effort parameter for every
/// session that had not named a level -- a whole documented resolution step
/// that never reached the wire.
pub fn sendsNoEffortLevel() bool {
    return envOverride() == .force_auto;
}

/// The value this request's `output_config.effort` carries, or null when the
/// request carries no effort parameter at all.
///
/// The whole of what a cap does on the wire, in one place, because "Claude
/// Code applies the cap itself before each request, so it holds on every
/// provider". Four rules compose here:
///
///   1. A model with no effort levels carries no parameter, whatever the
///      session asked for ("models not listed here do not support effort").
///   2. `send_none` -- the explicit `CLAUDE_CODE_EFFORT_LEVEL=auto`/`unset`
///      choice, see `sendsNoEffortLevel` -- carries no parameter either, "so
///      that the API applies its own default for the model".
///   3. A level the session chose goes out capped, then clamped to what the
///      model has: "naming a higher level with `--effort` or `/effort` runs at
///      the cap instead", and "`xhigh` runs as `high` on Opus 4.6".
///   4. `.auto` with nothing suppressing the parameter sends step 5 of the
///      resolution chain, "the model's default effort", capped and clamped the
///      same way -- which is also how a cap binds "the model's own default".
///      The session level stays `.auto` throughout (see `applyCap`), so the
///      thinking band, which budgets from the session level, is untouched: a
///      capped or defaulted `auto` session never turns extended thinking on.
pub fn resolveWireEffort(
    level: ReasoningEffort,
    cap: ?ReasoningEffort,
    model: []const u8,
    send_none: bool,
) ?ReasoningEffort {
    if (modelLevels(model) == .none) return null;
    if (level == .auto) {
        if (send_none) return null;
        const model_default = modelDefaultEffort(model) orelse return null;
        return clampToModel(applyCap(model_default, cap), model);
    }
    return clampToModel(applyCap(level, cap), model);
}

/// `level` lowered to `high` when extended thinking is turned off on this
/// request.
///
/// "With thinking turned off on the Anthropic API, Claude Code sends effort
/// `high` instead of a higher level to models it knows don't accept that
/// combination, such as Opus 5" -- the client-side repair for the error
/// "Effort '<level>' isn't available with thinking turned off on this model".
///
/// Takes the already-resolved wire level (so null, "no parameter", stays
/// null) and asks nothing about the model, because the only models that can
/// reach a level above `high` are the ones with such a level in the first
/// place, and the only way a request gets here is that it carries the API's
/// `{"type":"disabled"}` off position -- which the models that refuse to turn
/// thinking off never do (see `modelAllowsThinkingOff`). Lowering a level the
/// combination would in fact have accepted costs a little reasoning depth;
/// not lowering one it rejects costs the whole request.
pub fn loweredForThinkingOff(level: ?ReasoningEffort) ?ReasoningEffort {
    const resolved = level orelse return null;
    return switch (resolved) {
        .xhigh, .ultracode, .max => .high,
        .auto, .low, .medium, .high => resolved,
    };
}

/// Whether `model` accepts the Messages API's `{"type":"disabled"}` thinking
/// parameter at all.
///
/// "You can't turn thinking off on Opus 5.5, Sonnet 5.5, Haiku 5.5, or the
/// Fable models. ... a saved `alwaysThinkingEnabled: false` or
/// `MAX_THINKING_TOKENS=0` has no effect there. On these models, the model
/// decides per step how much to think based on the effort level."
///
/// It lives beside `modelLevels` because it asks the same question of the
/// same id in the same spellings (and so shares `normalizedId`): the models
/// that refuse to turn thinking off are exactly the newest adaptive-reasoning
/// point releases, where the effort level IS the thinking control.
pub fn modelAllowsThinkingOff(model: []const u8) bool {
    var buf: [128]u8 = undefined;
    const id = normalizedId(model, &buf);
    if (has(id, "fable")) return false;
    if (has(id, "opus-5-5") or has(id, "sonnet-5-5") or has(id, "haiku-5-5")) return false;
    return true;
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
/// What it does NOT do is invent a level for a session that chose none: an
/// `auto` session stays `auto` whatever the cap (see `applyCap`), and the
/// level such a session puts on the wire is resolved per request by
/// `resolveWireEffort`, which is also the only thing that reads the cap again.
///
/// `cap_str` is `cfg.max_effort_level` -- `""` when nothing set one.
pub fn resolveStartupCapped(persisted_str: []const u8, cap_str: []const u8) ReasoningEffort {
    return applyCap(resolveStartup(persisted_str), parseCap(cap_str));
}

/// The session's effort level, for the one reader that has no session object to
/// ask: `${CLAUDE_EFFORT}`.
///
/// Public docs, skills.md "Available string substitutions": "`${CLAUDE_EFFORT}`
/// | The current effort level: `low`, `medium`, `high`, `xhigh`, or `max`. Use
/// this to adapt skill instructions to the active effort setting."
///
/// A session-scoped holder, rather than a parameter threaded down to
/// `skills.PathVars`, because the substitution happens inside skill rendering,
/// which is reached from six call sites in three modules (the `/name`
/// expander, the `/skill` built-in, and the `Skill` tool) -- and from
/// `expandAllowedToolVars`, which renders a skill's `allowed-tools` rules with
/// no prompt in hand at all. One holder, read from both, is what keeps the
/// body and the rules agreeing on the level -- the same reason
/// `skills.PathVars` resolves the path variables from one place.
///
/// Mutable, not install-once: `/effort <level>` changes the setting
/// mid-session, and a skill invoked after that has to see the new one. Its two
/// writers are therefore `main.zig` at startup and `repl_commands`' `/effort`
/// handler -- and only those two. A skill's or subagent's `effort:`
/// frontmatter, which goes through `AgentRuntime.setReasoningEffort` like
/// `/effort` does, is scoped to that one invocation rather than being the
/// session's setting, and a forked child writing a process-wide holder would
/// redefine the main session's answer.
///
/// `null` means "no level to name" -- see `resolveVarLevel`.
var session_var_level: ?ReasoningEffort = null;

/// Record the level `${CLAUDE_EFFORT}` reports. The value is what
/// `resolveVarLevel` returned, so the holder stores no model and borrows no
/// string: it is an enum whose lifetime is the process.
pub fn installSessionVarLevel(level: ?ReasoningEffort) void {
    session_var_level = level;
}

/// The string `${CLAUDE_EFFORT}` expands to, or `null` when there is no level
/// to name. `PathVars` leaves the variable literal on `null`, the same
/// fail-closed outcome an unresolved `${CLAUDE_SKILL_DIR}` gets.
pub fn sessionVarValue() ?[]const u8 {
    const level = session_var_level orelse return null;
    return level.toString();
}

/// Which of the five documented levels a session running at `level` on `model`
/// reports through `${CLAUDE_EFFORT}`.
///
/// `auto` is not one of those five, because it is not a level: it means
/// "nothing named one". The documented resolution chain already says what such
/// a session runs at -- step 5, "the model's default effort" -- so that is what
/// the variable reports, resolved through the same `modelDefaultEffort` the
/// wire format uses rather than a second guess at the default. `ultracode`
/// reports `xhigh`, the effort it asks for, matching `wireName`.
///
/// What it deliberately does NOT do is clamp to the model the way
/// `resolveWireEffort` does: the docs call this "the active effort setting",
/// which is the level the session is set to, not the one a particular request
/// was lowered to. A skill adapting its instructions wants the setting the
/// user chose; `xhigh` running as `high` on a model without `xhigh` is a
/// per-request detail of that one call.
///
/// `null` when there is genuinely no level: a model with no effort levels at
/// all, where the request carries no effort parameter either.
pub fn resolveVarLevel(level: ReasoningEffort, model: []const u8) ?ReasoningEffort {
    return switch (level) {
        .auto => modelDefaultEffort(model),
        .ultracode => .xhigh,
        else => level,
    };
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

test "applyCap: auto stays auto under any cap" {
    // bench-r15-r2: a cap must not rewrite the "send no level" choice into an
    // explicit one. `/effort auto` is "clear your saved level", and the
    // thinking band budgets 0 for `.auto` against 2048 for `.low`, so the one
    // rewrite would both persist a level the user asked to drop and turn
    // extended thinking on for a session that had none. What a capped `auto`
    // session puts on the WIRE is `resolveWireEffort`'s job.
    for ([_]?ReasoningEffort{ null, .low, .medium, .high, .xhigh, parseCap("max") }) |cap| {
        try testing.expectEqual(ReasoningEffort.auto, applyCap(.auto, cap));
    }
}

test "resolveVarLevel names the level ${CLAUDE_EFFORT} reports" {
    // skills.md, "Available string substitutions": "`${CLAUDE_EFFORT}` | The
    // current effort level: `low`, `medium`, `high`, `xhigh`, or `max`."
    const model = "claude-opus-5";
    try testing.expectEqual(ReasoningEffort.high, resolveVarLevel(.high, model).?);
    try testing.expectEqual(ReasoningEffort.low, resolveVarLevel(.low, model).?);
    try testing.expectEqual(ReasoningEffort.max, resolveVarLevel(.max, model).?);
    // `ultracode` asks for `xhigh` effort, so that is the level it reports --
    // matching `wireName`.
    try testing.expectEqual(ReasoningEffort.xhigh, resolveVarLevel(.ultracode, model).?);
    // `auto` is not one of the five: it means "nothing named a level", so the
    // variable reports step 5 of the documented chain, the model's default.
    try testing.expectEqual(modelDefaultEffort(model).?, resolveVarLevel(.auto, model).?);
    // A model with no effort levels has no level to name at all.
    try testing.expect(resolveVarLevel(.auto, "gpt-4o-mini") == null);
}

test "installSessionVarLevel is what sessionVarValue reports" {
    defer installSessionVarLevel(null);
    installSessionVarLevel(.xhigh);
    try testing.expectEqualStrings("xhigh", sessionVarValue().?);
    installSessionVarLevel(.medium);
    try testing.expectEqualStrings("medium", sessionVarValue().?);
    installSessionVarLevel(null);
    try testing.expect(sessionVarValue() == null);
}

test "bench-r15-r2: a capped session's startup level keeps the user's auto" {
    defer env.clearOverrides();
    try testing.expectEqual(ReasoningEffort.auto, resolveStartupCapped("", "low"));
    try testing.expectEqual(ReasoningEffort.auto, resolveStartupCapped("auto", "low"));
    // The env's explicit "send nothing" is not a level for the cap to raise
    // either.
    try env.setOverride(ENV_VAR, "unset");
    try testing.expectEqual(ReasoningEffort.auto, resolveStartupCapped("high", "low"));
}

test "modelDefaultEffort: the documented per-model defaults" {
    // "Fable 5.2, Opus 5.5, Sonnet 5.5, and Haiku 5.5 default to `medium`".
    for ([_][]const u8{
        "claude-fable-5-2",
        "claude-opus-5-5",
        "claude-sonnet-5-5-20260601",
        "claude-haiku-5-5",
        "anthropic/claude-opus-5-5[1m]",
    }) |id| {
        try testing.expectEqual(ReasoningEffort.medium, modelDefaultEffort(id).?);
    }
    // "Opus 4.7 defaults to `xhigh`."
    try testing.expectEqual(ReasoningEffort.xhigh, modelDefaultEffort("claude-opus-4-7").?);
    // "Other models in the effort levels table default to `high`."
    for ([_][]const u8{
        "claude-opus-5",
        "claude-sonnet-5",
        "claude-opus-4-6",
        "claude-sonnet-4.6",
        "claude-opus-4-8",
        "claude-fable-5-1",
    }) |id| {
        try testing.expectEqual(ReasoningEffort.high, modelDefaultEffort(id).?);
    }
    // A model with no levels has no default to lower.
    try testing.expect(modelDefaultEffort("claude-3-7-sonnet") == null);
    try testing.expect(modelDefaultEffort("") == null);
}

test "resolveWireEffort: auto sends the model's own default effort" {
    // Step 5 of the chain, "the model's default effort", is a step that
    // reaches the wire: an unconfigured opus-5 session carries `high`, not
    // nothing. Sending nothing is a separate, explicit choice (below).
    try testing.expectEqual(ReasoningEffort.high, resolveWireEffort(.auto, null, "claude-opus-5", false).?);
    try testing.expectEqual(ReasoningEffort.high, resolveWireEffort(.auto, parseCap("max"), "claude-opus-5", false).?);
    // opus-5-5 defaults to medium rather than high.
    try testing.expectEqual(ReasoningEffort.medium, resolveWireEffort(.auto, null, "claude-opus-5-5", false).?);
    // "Opus 4.7 defaults to `xhigh`."
    try testing.expectEqual(ReasoningEffort.xhigh, resolveWireEffort(.auto, null, "claude-opus-4-7", false).?);
    // "Claude Code sends its own default for the model, lowered to that cap":
    // opus-5 defaults to high, so a low cap sends low...
    try testing.expectEqual(ReasoningEffort.low, resolveWireEffort(.auto, .low, "claude-opus-5", false).?);
    // ... and a cap the default already sits under sends that default.
    try testing.expectEqual(ReasoningEffort.high, resolveWireEffort(.auto, .xhigh, "claude-opus-5", false).?);
    // opus-5-5 defaults to medium, so the same xhigh cap sends medium there.
    try testing.expectEqual(ReasoningEffort.medium, resolveWireEffort(.auto, .xhigh, "claude-opus-5-5", false).?);
    // "Models not listed here do not support effort" -- cap or no cap.
    try testing.expect(resolveWireEffort(.auto, .low, "claude-3-opus", false) == null);
    try testing.expect(resolveWireEffort(.auto, null, "claude-3-opus", false) == null);
}

test "resolveWireEffort: the explicit send-none choice removes the parameter" {
    // "Set it to `auto` or `unset` to have Claude Code send no effort level,
    // so that the API applies its own default for the model." Only this state
    // removes the parameter -- a cap cannot bring it back, because a cap only
    // ever lowers a level that is being sent.
    try testing.expect(resolveWireEffort(.auto, null, "claude-opus-5", true) == null);
    try testing.expect(resolveWireEffort(.auto, .low, "claude-opus-5", true) == null);
    // It is the `auto` level's own state, so it cannot silently swallow a
    // level some other source named: the variable that sets it IS the top of
    // the precedence chain, and when it names a level that level is sent.
    try testing.expectEqual(ReasoningEffort.low, resolveWireEffort(.low, null, "claude-opus-5", true).?);
}

test "sendsNoEffortLevel is exactly the auto/unset spellings of the variable" {
    defer env.clearOverrides();
    env.clearOverrides();
    // An unconfigured session is not the send-none state.
    try testing.expect(!sendsNoEffortLevel());
    try env.setOverride(ENV_VAR, "auto");
    try testing.expect(sendsNoEffortLevel());
    try env.setOverride(ENV_VAR, "UNSET");
    try testing.expect(sendsNoEffortLevel());
    // A level, or a value the variable cannot have, is not it either.
    try env.setOverride(ENV_VAR, "low");
    try testing.expect(!sendsNoEffortLevel());
    try env.setOverride(ENV_VAR, "banana");
    try testing.expect(!sendsNoEffortLevel());
}

test "resolveWireEffort: an explicit level is capped, then clamped to the model" {
    try testing.expectEqual(ReasoningEffort.low, resolveWireEffort(.max, .low, "claude-opus-5", false).?);
    try testing.expectEqual(ReasoningEffort.xhigh, resolveWireEffort(.xhigh, null, "claude-opus-5", false).?);
    // "`xhigh` runs as `high` on Opus 4.6", after the cap has had its say.
    try testing.expectEqual(ReasoningEffort.high, resolveWireEffort(.max, .xhigh, "claude-opus-4-6", false).?);
    try testing.expect(resolveWireEffort(.max, .low, "claude-3-opus", false) == null);
}

test "loweredForThinkingOff lowers only what sits above high" {
    // "Claude Code sends effort `high` instead of a higher level."
    try testing.expectEqual(ReasoningEffort.high, loweredForThinkingOff(.xhigh).?);
    try testing.expectEqual(ReasoningEffort.high, loweredForThinkingOff(.max).?);
    try testing.expectEqual(ReasoningEffort.high, loweredForThinkingOff(.ultracode).?);
    // Everything at or below `high` is the combination the model accepts.
    try testing.expectEqual(ReasoningEffort.high, loweredForThinkingOff(.high).?);
    try testing.expectEqual(ReasoningEffort.low, loweredForThinkingOff(.low).?);
    try testing.expectEqual(ReasoningEffort.medium, loweredForThinkingOff(.medium).?);
    // A request with no effort parameter does not gain one from the repair.
    try testing.expect(loweredForThinkingOff(null) == null);
}

test "modelAllowsThinkingOff refuses the newest adaptive point releases" {
    // "You can't turn thinking off on Opus 5.5, Sonnet 5.5, Haiku 5.5, or the
    // Fable models."
    for ([_][]const u8{
        "claude-opus-5-5",
        "claude-opus-5.5",
        "claude-sonnet-5-5-20260101",
        "claude-haiku-5-5",
        "claude-fable-5-2",
        "anthropic/claude-fable-5-1[1m]",
    }) |id| {
        try testing.expect(!modelAllowsThinkingOff(id));
    }
    // "You can turn thinking off on models such as `claude-opus-5`,
    // `claude-sonnet-5`, and `claude-haiku-4-5`."
    for ([_][]const u8{
        "claude-opus-5",
        "claude-sonnet-5",
        "claude-haiku-4-5",
        "claude-opus-4-6",
        "claude-sonnet-4-5-20250929",
    }) |id| {
        try testing.expect(modelAllowsThinkingOff(id));
    }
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
