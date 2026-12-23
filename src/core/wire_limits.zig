//! Operator-set request limits that belong to the wire body, not to config.
//!
//! Three documented environment variables decide two numeric parameters on the
//! Anthropic Messages request:
//!
//!   - `CLAUDE_CODE_MAX_OUTPUT_TOKENS` -- "Set the maximum number of output
//!     tokens for most requests. ... Claude Code lowers a value above a model's
//!     cap to the cap."
//!   - `MAX_THINKING_TOKENS` -- "Fixed token budget for extended thinking.
//!     Claude Code caps it at one token below the request's max output tokens
//!     and never below 1,024. ... Set to `0` to disable thinking."
//!   - `CLAUDE_CODE_DISABLE_THINKING` -- "Set to `1` to omit the `thinking`
//!     parameter from the API requests ... a compatibility option for proxies
//!     and gateways that reject the parameter."
//!
//! One settings.json key decides the same `thinking` parameter from the other
//! side:
//!
//!   - `alwaysThinkingEnabled` -- "Turn extended thinking off for every session
//!     by setting this to `false`. Thinking is on by default, so `true` changes
//!     nothing." It sends the Messages API's documented off position,
//!     `thinking.type = "disabled"` with no budget -- NOT the same wire shape
//!     as `CLAUDE_CODE_DISABLE_THINKING`, which removes the key entirely. See
//!     `ThinkingParam`.
//!
//! All of them are named for what reaches the wire ("the request's max_tokens",
//! "omit the parameter"), so they are applied where the request body is
//! written rather than folded into `Config` at load time. That placement also
//! means every request gets them -- main-loop turns, subagent turns and the
//! compaction summary all go through the same body writer, whereas the config
//! seam is only read by the main loop's cap resolution.
//!
//! The arithmetic is pure and lives in `resolveThinkingBudget` /
//! `clampMaxOutputTokens` so the clamping rules are unit-testable without a
//! process environment; the `*Override` readers are the thin env layer on top.

const std = @import("std");
const env = @import("env.zig");

/// `CLAUDE_CODE_MAX_OUTPUT_TOKENS`: the operator's value for the request's
/// `max_tokens`.
pub const MAX_OUTPUT_ENV: []const u8 = "CLAUDE_CODE_MAX_OUTPUT_TOKENS";

/// `MAX_THINKING_TOKENS`: a fixed extended-thinking budget, `0` to disable.
pub const THINKING_BUDGET_ENV: []const u8 = "MAX_THINKING_TOKENS";

/// `CLAUDE_CODE_DISABLE_THINKING`: truthy omits the `thinking` parameter.
pub const DISABLE_THINKING_ENV: []const u8 = "CLAUDE_CODE_DISABLE_THINKING";

/// Documented floor on a fixed thinking budget: "never below 1,024".
pub const MIN_THINKING_BUDGET: u32 = 1024;

/// Documented ceiling on `CLAUDE_CODE_MAX_OUTPUT_TOKENS` for a model id the
/// CLI cannot resolve to a known model ("the default is 32000 and the cap is
/// 128000"). zcode keeps no per-model output-cap table -- it serves many
/// providers and gateway ids it has never seen -- so every model is the
/// unresolved case and this is the one cap that applies. It is above every
/// current Claude model's own output cap, so it never lowers a value the
/// provider would have accepted; it only stops an absurd value (a typo, a
/// stray `e9`) from going out as `max_tokens`.
pub const UNRESOLVED_MODEL_OUTPUT_CAP: u32 = 128_000;

/// The documented number format for numeric Claude Code env vars, read as a
/// plain magnitude.
///
/// The format accepts "scientific notation and digit separators (for example,
/// `2e3` or `64_000`)", and an environment variable arrives with whatever
/// whitespace the thing that set it left on -- a trailing newline from
/// `$(cat …)`, a stray space from a configmap -- so the text is trimmed and
/// the separators stripped before the parse. Returns null for anything
/// unparseable, non-finite or negative, which every caller reads as "the
/// operator has no opinion".
///
/// The magnitude is deliberately NOT narrowed to an integer type here. A
/// caller whose window is smaller than the value's needs to tell "a number
/// larger than my window" from "not a number at all", because the two have
/// opposite readings: the first clamps (the operator asked for more than the
/// variable can express), the second is no opinion at all. This is the ONE
/// number parser for these variables -- a second, stricter one in a single
/// variable's reader is how a value an operator plausibly set ends up
/// silently discarded.
pub fn parseEnvMagnitude(raw: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    // Strip the documented digit separators before the parse; neither
    // std.fmt parser accepts `_` in this position.
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    for (trimmed) |c| {
        if (c == '_') continue;
        if (n == buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    const clean = buf[0..n];
    if (clean.len == 0) return null;

    const f = std.fmt.parseFloat(f64, clean) catch return null;
    if (!std.math.isFinite(f)) return null;
    if (f < 0) return null;
    return f;
}

/// Parse a token count out of an environment variable.
///
/// `parseEnvMagnitude` for the format; a fractional result is floored, since
/// there is no such thing as half a token. Returns null for anything
/// unparseable, negative, or beyond `u32`, which every caller reads as "the
/// operator has no opinion" -- a typo'd value must not silently become a cap
/// of 0.
pub fn parseTokenCount(raw: []const u8) ?u32 {
    const f = parseEnvMagnitude(raw) orelse return null;
    if (f > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return null;
    return @intFromFloat(@floor(f));
}

/// Pure half of `maxOutputOverride`: lower an operator value above the cap to
/// the cap, and treat 0 (and anything unparseable, already null here) as "no
/// opinion" rather than as a request for a zero-token response.
pub fn clampMaxOutputTokens(parsed: ?u32) ?u32 {
    const value = parsed orelse return null;
    if (value == 0) return null;
    return @min(value, UNRESOLVED_MODEL_OUTPUT_CAP);
}

/// The operator's `max_tokens` ceiling for every request, or null when unset.
///
/// Also read by the max-output escalation path: a pinned cap is a ceiling the
/// escalation must not raise past, so `max_output_escalation.nextCapUnderCeiling`
/// takes this value and clamps the cap it escalates to.
pub fn maxOutputOverride() ?u32 {
    const raw = env.getenv(MAX_OUTPUT_ENV) orelse return null;
    return clampMaxOutputTokens(parseTokenCount(raw));
}

/// Whether `provider_name`'s request builder reads these knobs at all.
///
/// They name parameters of the Anthropic Messages body, and
/// `providers/anthropic.zig` is the only builder that writes them (`git grep
/// wire_limits -- src/providers/`). Every recovery path that changes its
/// behaviour because a value was pinned has to ask this first: an openai /
/// gemini / openrouter / local / ollama user who exports
/// `CLAUDE_CODE_MAX_OUTPUT_TOKENS` must not lose a recovery over a pin their
/// request body never carried.
pub fn honouredByProvider(provider_name: []const u8) bool {
    return std.mem.eql(u8, provider_name, "anthropic");
}

/// `maxOutputOverride` as it will actually reach `provider_name`'s wire: null
/// for every provider whose body writer ignores the variable.
pub fn maxOutputOverrideFor(provider_name: []const u8) ?u32 {
    if (!honouredByProvider(provider_name)) return null;
    return maxOutputOverride();
}

/// Pure half of `wireMaxOutputTokens`: the `max_tokens` a request whose caller
/// asked for `requested` carries under an operator `ceiling` (null: unpinned).
///
/// The pin is a CEILING, never a floor. "Set the maximum number of output
/// tokens" is a cap, and two things go wrong if it is read as the value
/// instead:
///
///   - internal utility requests have deliberately tiny caps (a 64-token
///     session title, a 300-token preprocessor pass). Handing them the
///     operator's 32k pin raises what the turn may spend rather than lowering
///     it, which is backwards for a cost knob.
///   - the prompt window is sized by `Config.reserved_output_tokens` (see
///     `core/benchmark.zig`'s `BudgetPlan`), which knows nothing about this
///     variable. A pin above it would put a `max_tokens` on the wire that the
///     history window never budgeted for, and "input length and `max_tokens`
///     exceed context limit" is a 400 on every turn.
///
/// So the ceiling can only lower the cap a caller asked for, and raising the
/// main loop's cap stays `reserved_output_tokens`' job -- that setting sizes
/// the prompt window too, so the two cannot disagree.
pub fn applyMaxOutputCeiling(requested: usize, ceiling: ?u32) u32 {
    const want = std.math.cast(u32, requested) orelse std.math.maxInt(u32);
    const pinned = ceiling orelse return want;
    return @min(pinned, want);
}

/// The `max_tokens` to write for a request whose caller asked for `requested`,
/// with the operator's ceiling applied. The env layer over
/// `applyMaxOutputCeiling`.
pub fn wireMaxOutputTokens(requested: usize) u32 {
    return applyMaxOutputCeiling(requested, maxOutputOverride());
}

/// Whether `CLAUDE_CODE_DISABLE_THINKING` asks for the `thinking` parameter to
/// be left off the request entirely.
pub fn thinkingDisabled() bool {
    return env.isEnvTruthy(DISABLE_THINKING_ENV);
}

/// settings.json `alwaysThinkingEnabled`, as a tri-state: null when the key is
/// absent (the documented default, "thinking is on by default"), false when an
/// operator wrote `false`, true when they wrote the no-op `true`.
///
/// Process-wide rather than a `ModelRequest` field for the same reason the
/// three environment knobs above are: the setting is documented as "turn
/// extended thinking off for every session", so it has to reach EVERY request
/// the run emits -- main-loop turns, subagent turns and the compaction summary
/// -- and those bodies are built from a dozen different `ModelRequest`
/// literals scattered across `agent_runtime.zig`. One install at startup
/// covers all of them; a field would have to be remembered at each site, and a
/// site that forgot it would silently send thinking back on.
///
/// Installed from `main.zig` once the settings layers have been folded into
/// `Config`. Tests install and clear it directly.
var always_thinking_setting: ?bool = null;

/// Install (or clear, with null) the run's `alwaysThinkingEnabled` value.
pub fn installAlwaysThinkingSetting(value: ?bool) void {
    always_thinking_setting = value;
}

/// The installed `alwaysThinkingEnabled` value, or null when the key is absent.
pub fn alwaysThinkingSetting() ?bool {
    return always_thinking_setting;
}

/// What a request's `thinking` parameter is, as three distinct wire outcomes.
///
/// The distinction between the first two is the whole point of the type: they
/// used to be one `null` and the two switches that produce them are NOT the
/// same on the wire.
///
///   `omit`     -- no `thinking` key at all. What
///                 `CLAUDE_CODE_DISABLE_THINKING` asks for, documented as
///                 "omit the `thinking` parameter from the API requests ... a
///                 compatibility option for proxies and gateways that reject
///                 the parameter". A gateway that 400s on an unknown key must
///                 not see the key in any form, so "off" cannot be spelled as
///                 an object here.
///   `disabled` -- `"thinking":{"type":"disabled"}`, the Messages API's own
///                 documented off position, with no `budget_tokens`. What
///                 settings.json's `alwaysThinkingEnabled: false` asks for:
///                 that operator wants thinking off, not the parameter gone.
///   `enabled`  -- `"thinking":{"type":"enabled","budget_tokens":N}`.
pub const ThinkingParam = union(enum) {
    omit,
    disabled,
    enabled: u32,

    /// The budget when thinking is actually on, else null. Used by everything
    /// that only cares whether reasoning is running (the temperature=1.0
    /// clamp, the interleaved-thinking beta token).
    pub fn budget(self: ThinkingParam) ?u32 {
        return switch (self) {
            .enabled => |n| n,
            .omit, .disabled => null,
        };
    }
};

/// The operator's fixed thinking budget, or null when `MAX_THINKING_TOKENS` is
/// unset or unparseable. `0` is a meaningful value here (the documented
/// "disable thinking" switch), so it is returned as 0 rather than folded into
/// null the way a 0 output cap is.
pub fn thinkingBudgetOverride() ?u32 {
    const raw = env.getenv(THINKING_BUDGET_ENV) orelse return null;
    return parseTokenCount(raw);
}

/// Decide the `thinking.budget_tokens` to put on a request, or null when the
/// `thinking` parameter must be omitted. Pure: every input is passed in so the
/// precedence and the clamps are testable without a process environment.
///
///   `disabled`      -- `CLAUDE_CODE_DISABLE_THINKING` is truthy.
///   `env_budget`    -- `MAX_THINKING_TOKENS`, null when unset.
///   `effort_budget` -- what the `/effort` band asks for; 0 for `.auto`.
///   `max_output`    -- the request's `max_tokens` as it will be written.
///
/// Precedence, and why:
///   - `disabled` wins over everything: the gateway that cannot parse the
///     parameter does not care why it was sent.
///   - `MAX_THINKING_TOKENS=0` is the documented way to turn thinking off on
///     the API, so it outranks an `/effort` band the same way.
///   - Otherwise an operator-set budget wins over the band, and an unset one
///     leaves the band exactly as it was -- the documented clamp is attached to
///     `MAX_THINKING_TOKENS`, so it is not retrofitted onto `/effort`.
pub fn resolveThinkingBudget(
    disabled: bool,
    env_budget: ?u32,
    effort_budget: u32,
    max_output: u32,
) ?u32 {
    if (disabled) return null;

    if (env_budget) |requested| {
        if (requested == 0) return null;
        // "caps it at one token below the request's max output tokens and
        // never below 1,024". When those two cannot both hold -- a max_tokens
        // at or under the floor -- no valid budget exists and the API would
        // reject `budget_tokens >= max_tokens`, so omit the parameter.
        if (max_output <= MIN_THINKING_BUDGET) return null;
        return @max(@min(requested, max_output - 1), MIN_THINKING_BUDGET);
    }

    if (effort_budget == 0) return null;
    return effort_budget;
}

/// What the active model will accept in a `thinking` parameter. Two
/// independent facts, because a model can accept one of them and not the
/// other -- the adaptive-reasoning families take the off position but have no
/// fixed budget to be given, and the oldest ids take neither.
///
///   `fixed_budget` -- the model accepts `{"type":"enabled","budget_tokens"}`.
///   `can_turn_off` -- the model accepts `{"type":"disabled"}`. False for the
///                     models documented as refusing it: "You can't turn
///                     thinking off on Opus 5.5, Sonnet 5.5, Haiku 5.5, or the
///                     Fable models ... a saved `alwaysThinkingEnabled: false`
///                     or `MAX_THINKING_TOKENS=0` has no effect there."
///                     See `core/effort_level.zig`'s `modelAllowsThinkingOff`.
pub const ThinkingSupport = struct {
    fixed_budget: bool,
    can_turn_off: bool,
};

/// The whole `thinking` parameter decision for one request. Pure: every input
/// is passed in, so the precedence between the "off" switches is testable
/// without a process environment.
///
///   `env_disabled`    -- `CLAUDE_CODE_DISABLE_THINKING` is truthy.
///   `always_thinking` -- settings.json `alwaysThinkingEnabled`, null when the
///                        key is absent.
///   `support`         -- what the model accepts, see `ThinkingSupport`.
///   the rest          -- exactly `resolveThinkingBudget`'s inputs.
///
/// Precedence, and why:
///   - `env_disabled` wins over everything, including the settings key: it is
///     the knob for a gateway that cannot parse the parameter at all, and
///     answering it with an object would defeat the only escape hatch such an
///     operator has.
///   - `alwaysThinkingEnabled: false` then wins over `MAX_THINKING_TOKENS` and
///     over the `/effort` band. "Turn extended thinking off for every session"
///     is unconditional; a budget is a size for thinking that is on.
///   - `MAX_THINKING_TOKENS=0` is the other spelling of the same instruction:
///     "Set to `0` to disable thinking on the Anthropic API". It reaches the
///     wire as the API's off position, NOT as a missing parameter -- the two
///     are different requests, and the one this value asks for is the one that
///     stops the model thinking. (Omitting instead is documented only for
///     third-party providers, which have their own adapters, and for the
///     gateway knob above.) Getting this wrong cost more than a parameter:
///     with thinking never observably off, the documented effort repair for
///     the combination Opus 5 rejects had no state to fire on.
///   - Either off switch on a model that refuses to turn thinking off is a
///     no-op, which on the wire means `omit`: an object the model rejects is
///     not a safer way to honour a setting it is documented to ignore.
///   - `true` is documented as changing nothing ("Thinking is on by default, so
///     `true` changes nothing"), so it is NOT a floor that forces the parameter
///     on at `.auto` effort -- it falls through to the budget resolution
///     untouched.
///   - A model with no fixed budget mode carries no parameter once the off
///     switches have had their say: there is no `budget_tokens` for it to
///     accept, and "on these models, the model decides per step how much to
///     think based on the effort level".
pub fn resolveThinkingParam(
    env_disabled: bool,
    always_thinking: ?bool,
    env_budget: ?u32,
    effort_budget: u32,
    max_output: u32,
    support: ThinkingSupport,
) ThinkingParam {
    if (env_disabled) return .omit;
    if (thinkingTurnedOff(always_thinking, env_budget)) {
        return if (support.can_turn_off) .disabled else .omit;
    }
    if (!support.fixed_budget) return .omit;
    const resolved = resolveThinkingBudget(false, env_budget, effort_budget, max_output);
    return if (resolved) |n| .{ .enabled = n } else .omit;
}

/// Whether the operator asked for thinking to be OFF, as opposed to sized.
/// The two spellings of that instruction, in precedence order: the settings
/// key's `false` arm, then `MAX_THINKING_TOKENS=0`.
///
/// Split out of `resolveThinkingParam` so "off was asked for" has one
/// definition. It is deliberately not "no budget resolved": an `.auto`
/// session with nothing set asks for no thinking parameter, which is not the
/// same as asking for thinking to stop.
pub fn thinkingTurnedOff(always_thinking: ?bool, env_budget: ?u32) bool {
    if (always_thinking) |on| {
        if (!on) return true;
    }
    if (env_budget) |requested| {
        if (requested == 0) return true;
    }
    return false;
}

const testing = std.testing;

/// The common case in these tests: a model that takes both a fixed budget and
/// the off position (the 4.x family the benchmark's default model is in).
const both: ThinkingSupport = .{ .fixed_budget = true, .can_turn_off = true };

/// An adaptive-reasoning model that accepts the off position but has no fixed
/// budget mode -- Opus 5 and the other `-5` ids.
const off_only: ThinkingSupport = .{ .fixed_budget = false, .can_turn_off = true };

/// The newest point releases, where "a saved `alwaysThinkingEnabled: false` or
/// `MAX_THINKING_TOKENS=0` has no effect".
const neither: ThinkingSupport = .{ .fixed_budget = false, .can_turn_off = false };

test "resolveThinkingParam: the gateway switch omits the parameter, the off switches disable it" {
    // The two are not the same on the wire. A gateway that rejects the key
    // must not see it in any form; an operator who turned thinking off gets
    // the API's own off position.
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(true, null, 4096, 0, 16000, both));
    try testing.expectEqual(ThinkingParam.disabled, resolveThinkingParam(false, false, null, 0, 16000, both));
}

test "resolveThinkingParam: the env switch outranks the settings key" {
    // Both off at once: the compatibility knob wins, because an object is
    // still the parameter the gateway cannot parse.
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(true, false, null, 16000, 32000, both));
}

test "resolveThinkingParam: alwaysThinkingEnabled false outranks a budget and a band" {
    try testing.expectEqual(ThinkingParam.disabled, resolveThinkingParam(false, false, 4096, 16000, 32000, both));
}

test "resolveThinkingParam: an absent key leaves the budget resolution alone" {
    try testing.expectEqual(ThinkingParam{ .enabled = 4096 }, resolveThinkingParam(false, null, 4096, 0, 16000, both));
    try testing.expectEqual(ThinkingParam{ .enabled = 16000 }, resolveThinkingParam(false, null, null, 16000, 32000, both));
    // Nothing asking for thinking at all: no parameter, as before.
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(false, null, null, 0, 32000, both));
}

test "resolveThinkingParam: MAX_THINKING_TOKENS=0 sends the API's off position" {
    // "Set to `0` to disable thinking on the Anthropic API" -- the same
    // instruction `alwaysThinkingEnabled: false` gives, so the same request.
    // It also outranks an `/effort` band, like the settings key does.
    try testing.expectEqual(ThinkingParam.disabled, resolveThinkingParam(false, null, 0, 16000, 32000, both));
    try testing.expectEqual(ThinkingParam.disabled, resolveThinkingParam(false, null, 0, 0, 32000, both));
    // An adaptive model has no fixed budget to send but still turns off.
    try testing.expectEqual(ThinkingParam.disabled, resolveThinkingParam(false, null, 0, 24000, 64000, off_only));
    // The gateway knob still outranks it in both directions.
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(true, null, 0, 0, 32000, both));
}

test "resolveThinkingParam: a model that cannot turn thinking off sends no parameter" {
    // "A saved `alwaysThinkingEnabled: false` or `MAX_THINKING_TOKENS=0` has
    // no effect there" -- so neither switch may put an object the model
    // rejects on the wire.
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(false, false, null, 0, 32000, neither));
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(false, null, 0, 24000, 64000, neither));
}

test "resolveThinkingParam: a model with no fixed budget mode carries no budget" {
    // The band and an operator's number both have nothing to size on an
    // adaptive-reasoning model: "on these models, the model decides per step
    // how much to think based on the effort level".
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(false, null, 4096, 0, 16000, off_only));
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(false, null, null, 24000, 64000, off_only));
}

test "resolveThinkingParam: alwaysThinkingEnabled true changes nothing" {
    // Documented: "Thinking is on by default, so true changes nothing."
    try testing.expectEqual(ThinkingParam.omit, resolveThinkingParam(false, true, null, 0, 32000, both));
    try testing.expectEqual(ThinkingParam{ .enabled = 8192 }, resolveThinkingParam(false, true, null, 8192, 32000, both));
}

test "thinkingTurnedOff is the two spellings of off and nothing else" {
    try testing.expect(thinkingTurnedOff(false, null));
    try testing.expect(thinkingTurnedOff(null, 0));
    try testing.expect(thinkingTurnedOff(true, 0));
    // "No budget" is not "off": an unconfigured session asks for neither.
    try testing.expect(!thinkingTurnedOff(null, null));
    try testing.expect(!thinkingTurnedOff(true, null));
    try testing.expect(!thinkingTurnedOff(null, 4096));
}

test "installAlwaysThinkingSetting round-trips and clears" {
    defer installAlwaysThinkingSetting(null);
    try testing.expectEqual(@as(?bool, null), alwaysThinkingSetting());
    installAlwaysThinkingSetting(false);
    try testing.expectEqual(@as(?bool, false), alwaysThinkingSetting());
    installAlwaysThinkingSetting(null);
    try testing.expectEqual(@as(?bool, null), alwaysThinkingSetting());
}

test "parseTokenCount reads plain digits" {
    try testing.expectEqual(@as(?u32, 9000), parseTokenCount("9000"));
    try testing.expectEqual(@as(?u32, 0), parseTokenCount("0"));
    try testing.expectEqual(@as(?u32, 4096), parseTokenCount("  4096\n"));
}

test "parseTokenCount accepts the documented digit separators" {
    try testing.expectEqual(@as(?u32, 64000), parseTokenCount("64_000"));
    try testing.expectEqual(@as(?u32, 1024), parseTokenCount("1_0_2_4"));
}

test "parseTokenCount accepts the documented scientific notation" {
    try testing.expectEqual(@as(?u32, 2000), parseTokenCount("2e3"));
    try testing.expectEqual(@as(?u32, 16000), parseTokenCount("1.6e4"));
    try testing.expectEqual(@as(?u32, 9000), parseTokenCount("9000.0"));
}

test "parseTokenCount rejects junk, negatives and out-of-range values" {
    try testing.expectEqual(@as(?u32, null), parseTokenCount(""));
    try testing.expectEqual(@as(?u32, null), parseTokenCount("   "));
    try testing.expectEqual(@as(?u32, null), parseTokenCount("lots"));
    try testing.expectEqual(@as(?u32, null), parseTokenCount("-500"));
    try testing.expectEqual(@as(?u32, null), parseTokenCount("1e30"));
    try testing.expectEqual(@as(?u32, null), parseTokenCount("9000tokens"));
}

test "clampMaxOutputTokens lowers a value above the cap and ignores zero" {
    try testing.expectEqual(@as(?u32, 9000), clampMaxOutputTokens(9000));
    try testing.expectEqual(@as(?u32, UNRESOLVED_MODEL_OUTPUT_CAP), clampMaxOutputTokens(500_000));
    // 0 is not "no output": an unusable value must not become the cap.
    try testing.expectEqual(@as(?u32, null), clampMaxOutputTokens(0));
    try testing.expectEqual(@as(?u32, null), clampMaxOutputTokens(null));
}

test "wireMaxOutputTokens passes the caller's cap through when unset" {
    env.clearOverrides();
    defer env.clearOverrides();
    try testing.expectEqual(@as(u32, 16384), wireMaxOutputTokens(16384));
}

test "wireMaxOutputTokens applies the operator's value over the caller's cap" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride(MAX_OUTPUT_ENV, "9000");
    try testing.expectEqual(@as(u32, 9000), wireMaxOutputTokens(16384));
    // The operator's value is a ceiling, not a floor: an escalated 64k cap
    // must not get past it.
    try testing.expectEqual(@as(u32, 9000), wireMaxOutputTokens(65536));
}

test "applyMaxOutputCeiling never raises a caller's smaller cap" {
    // The regression: a 64-token session-title request, a 300-token
    // preprocessor pass and a 4096-token compaction summary all asked for
    // less than the operator's pin, and a pin that "wins outright" raised
    // every one of them -- a cost ceiling that increased spend.
    try testing.expectEqual(@as(u32, 64), applyMaxOutputCeiling(64, 32_000));
    try testing.expectEqual(@as(u32, 300), applyMaxOutputCeiling(300, 32_000));
    try testing.expectEqual(@as(u32, 4096), applyMaxOutputCeiling(4096, 32_000));
    // And it still lowers a caller that asked for more than the pin.
    try testing.expectEqual(@as(u32, 9000), applyMaxOutputCeiling(65536, 9000));
    // Unpinned passes the caller's value through, saturating at u32.
    try testing.expectEqual(@as(u32, 16384), applyMaxOutputCeiling(16384, null));
    try testing.expectEqual(std.math.maxInt(u32), applyMaxOutputCeiling(std.math.maxInt(usize), null));
}

test "wireMaxOutputTokens keeps a tiny caller cap under a large pin" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride(MAX_OUTPUT_ENV, "32000");
    try testing.expectEqual(@as(u32, 64), wireMaxOutputTokens(64));
}

test "maxOutputOverrideFor reports the pin only for the provider that writes it" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride(MAX_OUTPUT_ENV, "9000");
    try testing.expectEqual(@as(?u32, 9000), maxOutputOverrideFor("anthropic"));
    // Every other provider's body writer ignores the variable, so no recovery
    // may change its behaviour on their behalf.
    try testing.expectEqual(@as(?u32, null), maxOutputOverrideFor("openai"));
    try testing.expectEqual(@as(?u32, null), maxOutputOverrideFor("gemini"));
    try testing.expectEqual(@as(?u32, null), maxOutputOverrideFor("openrouter"));
    try testing.expectEqual(@as(?u32, null), maxOutputOverrideFor("local"));
    try testing.expectEqual(@as(?u32, null), maxOutputOverrideFor("ollama"));
    try testing.expect(honouredByProvider("anthropic"));
    try testing.expect(!honouredByProvider("azure"));
}

test "wireMaxOutputTokens ignores an unparseable operator value" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride(MAX_OUTPUT_ENV, "quite a lot");
    try testing.expectEqual(@as(u32, 16384), wireMaxOutputTokens(16384));
}

test "thinkingBudgetOverride reads MAX_THINKING_TOKENS including zero" {
    env.clearOverrides();
    defer env.clearOverrides();
    try testing.expectEqual(@as(?u32, null), thinkingBudgetOverride());
    try env.setOverride(THINKING_BUDGET_ENV, "4096");
    try testing.expectEqual(@as(?u32, 4096), thinkingBudgetOverride());
    try env.setOverride(THINKING_BUDGET_ENV, "0");
    try testing.expectEqual(@as(?u32, 0), thinkingBudgetOverride());
}

test "thinkingDisabled follows the truthy vocabulary" {
    env.clearOverrides();
    defer env.clearOverrides();
    try testing.expect(!thinkingDisabled());
    try env.setOverride(DISABLE_THINKING_ENV, "1");
    try testing.expect(thinkingDisabled());
    try env.setOverride(DISABLE_THINKING_ENV, "0");
    try testing.expect(!thinkingDisabled());
}

test "resolveThinkingBudget uses the operator budget even at the default effort" {
    // The whole point of MAX_THINKING_TOKENS: no /effort, still a budget.
    try testing.expectEqual(@as(?u32, 4096), resolveThinkingBudget(false, 4096, 0, 16000));
}

test "resolveThinkingBudget omits the parameter with no budget and no effort" {
    try testing.expectEqual(@as(?u32, null), resolveThinkingBudget(false, null, 0, 16384));
}

test "resolveThinkingBudget keeps the effort band when MAX_THINKING_TOKENS is unset" {
    // Unset env must not retrofit the documented MAX_THINKING_TOKENS clamp
    // onto an /effort band.
    try testing.expectEqual(@as(?u32, 16000), resolveThinkingBudget(false, null, 16000, 4096));
}

test "resolveThinkingBudget lets the operator budget beat the effort band" {
    try testing.expectEqual(@as(?u32, 2048), resolveThinkingBudget(false, 2048, 32000, 16000));
}

test "resolveThinkingBudget caps one token below max output and floors at 1024" {
    try testing.expectEqual(@as(?u32, 7999), resolveThinkingBudget(false, 20000, 0, 8000));
    try testing.expectEqual(@as(?u32, MIN_THINKING_BUDGET), resolveThinkingBudget(false, 16, 0, 16000));
    // max_output one above the floor: the cap and the floor meet at 1024.
    try testing.expectEqual(@as(?u32, MIN_THINKING_BUDGET), resolveThinkingBudget(false, 4096, 0, 1025));
}

test "resolveThinkingBudget omits the parameter when no valid budget fits" {
    // Both documented rules cannot hold under a 1024-token output cap, and
    // budget_tokens >= max_tokens is a 400; omit rather than send an invalid
    // request.
    try testing.expectEqual(@as(?u32, null), resolveThinkingBudget(false, 4096, 0, 1024));
    try testing.expectEqual(@as(?u32, null), resolveThinkingBudget(false, 4096, 0, 64));
}

test "resolveThinkingBudget treats MAX_THINKING_TOKENS=0 as thinking off" {
    try testing.expectEqual(@as(?u32, null), resolveThinkingBudget(false, 0, 0, 16000));
    // and it outranks an explicit /effort band.
    try testing.expectEqual(@as(?u32, null), resolveThinkingBudget(false, 0, 32000, 16000));
}

test "resolveThinkingBudget omits the parameter when thinking is disabled" {
    try testing.expectEqual(@as(?u32, null), resolveThinkingBudget(true, 4096, 32000, 16000));
    try testing.expectEqual(@as(?u32, null), resolveThinkingBudget(true, null, 16000, 16000));
}
