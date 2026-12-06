//! Absolute-token buffer threshold model for auto-compaction.
//!
//! Port of the reference's `services/compact/autoCompact.ts` math
//! (getEffectiveContextWindowSize / getAutoCompactThreshold /
//! calculateTokenWarningState). Pure threshold arithmetic only -- this
//! module reads no global state except, via small explicit overloads,
//! the three documented env overrides. The pure functions take all
//! overrides as parameters so tests stay hermetic; the `*FromEnv`
//! wrappers read the env vars through the runtime `env` helper.
//!
//! These buffers coexist with `types.BudgetPlan.CompactionThresholds`:
//! the percentage bands gate the cheap per-turn rule-based snapshot,
//! while this buffer model gates the expensive LLM summary at the
//! compaction boundary and drives the warning UI in
//! `context_suggestions.zig`.

const std = @import("std");
const types = @import("types.zig");
const env = @import("env.zig");

/// Reserve this many tokens for the compaction summary output.
/// Based on p99.99 of compact summary output being ~17,387 tokens
/// (autoCompact.ts:28-30).
pub const MAX_OUTPUT_TOKENS_FOR_SUMMARY: usize = types.MAX_OUTPUT_TOKENS_FOR_SUMMARY;
pub const AUTOCOMPACT_BUFFER_TOKENS: usize = types.AUTOCOMPACT_BUFFER_TOKENS;
pub const WARNING_THRESHOLD_BUFFER_TOKENS: usize = types.WARNING_THRESHOLD_BUFFER_TOKENS;
pub const ERROR_THRESHOLD_BUFFER_TOKENS: usize = types.ERROR_THRESHOLD_BUFFER_TOKENS;
pub const MANUAL_COMPACT_BUFFER_TOKENS: usize = types.MANUAL_COMPACT_BUFFER_TOKENS;

/// Env var names (registered in env_registry.zig).
pub const ENV_AUTO_COMPACT_WINDOW = "CLAUDE_CODE_AUTO_COMPACT_WINDOW";
pub const ENV_AUTOCOMPACT_PCT_OVERRIDE = "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE";
pub const ENV_BLOCKING_LIMIT_OVERRIDE = "CLAUDE_CODE_BLOCKING_LIMIT_OVERRIDE";

/// "Set to 1 to disable automatic compaction, which the context window
/// otherwise triggers. Overrides the `autoCompactEnabled` setting."
/// (code.claude.com/docs/en/env-vars)
pub const ENV_DISABLE_AUTO_COMPACT = "DISABLE_AUTO_COMPACT";

/// "Set to 1 to disable all compaction, including `/compact` and the rewind
/// menu's summarize options." (code.claude.com/docs/en/env-vars)
///
/// The broadest of the three documented compaction switches, and the only one
/// not confined to the AUTOMATIC kind: `DISABLE_AUTO_COMPACT` and the
/// `autoCompactEnabled` setting both leave `/compact` and a model-requested
/// compaction working, while this one stops every compaction the session could
/// run. "All compaction" also has to include the automatic kind, or the
/// broadest switch would be the weakest of the three.
///
/// "Compaction" is the summarization feature: the summary snapshot, the
/// `compact_boundary` marker and the PreCompact/PostCompact events that
/// announce one. It is NOT the prompt-view shaping that happens on the way to
/// every request -- the token-budget history window, microcompaction's
/// one-lining of old tool-result bodies, and the reactive reduction that keeps
/// a prompt-too-long rejection from failing the turn. Those produce no summary
/// and fire no compaction event, and switching them off would not give the
/// operator fewer compactions, only requests the upstream refuses.
///
/// Lives here, beside its narrower sibling, because this module is where the
/// compaction env precedence is resolved once -- `compactionDisabledByEnv` is
/// read both by the auto path (folded in below) and by the one function that
/// runs an explicit compaction (`agent_runtime.forceCompactionWithInstructions`).
pub const ENV_DISABLE_COMPACT = "DISABLE_COMPACT";

/// Effective context window = contextWindow - reservedSummary, where the
/// reserved summary budget is min(model max output, MAX_OUTPUT_TOKENS).
/// `env_window_override` clamps the context window down (never up) and is
/// ignored when null, zero, or larger than the real window.
/// Saturating throughout so `window < reserved` returns 0, never
/// underflows usize. Mirrors getEffectiveContextWindowSize
/// (autoCompact.ts:33-49).
pub fn effectiveContextWindow(
    ctx_window: usize,
    max_output_tokens_for_model: usize,
    env_window_override: ?usize,
) usize {
    const reserved = @min(max_output_tokens_for_model, MAX_OUTPUT_TOKENS_FOR_SUMMARY);
    var window = ctx_window;
    if (env_window_override) |parsed| {
        if (parsed > 0) window = @min(window, parsed);
    }
    return window -| reserved;
}

/// Auto-compact threshold = effective - AUTOCOMPACT_BUFFER. A percent
/// override in (0,100] returns min(floor(effective * pct/100), threshold)
/// so the override can only lower (never raise) the trigger point.
/// Mirrors getAutoCompactThreshold (autoCompact.ts:69-91).
pub fn autoCompactThreshold(effective: usize, pct_override: ?f32) usize {
    const threshold = effective -| AUTOCOMPACT_BUFFER_TOKENS;
    if (pct_override) |pct| {
        if (pct > 0 and pct <= 100) {
            const eff_f: f64 = @floatFromInt(effective);
            const pct_threshold: usize = @intFromFloat(@floor(eff_f * (@as(f64, pct) / 100.0)));
            return @min(pct_threshold, threshold);
        }
    }
    return threshold;
}

/// Compute the warning tiers for a given usage. `auto_enabled` selects
/// the active threshold: the auto-compact threshold when auto-compaction
/// is on, else the full effective window (matching the reference's
/// `isAutoCompactEnabled() ? autoCompactThreshold : effective`).
/// `blocking_override`, when > 0, replaces the default blocking limit of
/// `effective - MANUAL_COMPACT_BUFFER`. Mirrors calculateTokenWarningState
/// (autoCompact.ts:93-145).
pub fn warningState(
    token_usage: usize,
    effective: usize,
    auto_threshold: usize,
    auto_enabled: bool,
    blocking_override: ?usize,
) types.TokenWarningState {
    const threshold = if (auto_enabled) auto_threshold else effective;

    // percentLeft = max(0, round((threshold - usage)/threshold*100)).
    var percent_left: u8 = 0;
    if (threshold > 0 and token_usage < threshold) {
        const remaining: f64 = @floatFromInt(threshold - token_usage);
        const thr: f64 = @floatFromInt(threshold);
        const raw = @round((remaining / thr) * 100.0);
        const clamped = std.math.clamp(raw, 0.0, 100.0);
        percent_left = @intFromFloat(clamped);
    }

    const warning_threshold = threshold -| WARNING_THRESHOLD_BUFFER_TOKENS;
    const error_threshold = threshold -| ERROR_THRESHOLD_BUFFER_TOKENS;

    const default_blocking = effective -| MANUAL_COMPACT_BUFFER_TOKENS;
    var blocking_limit = default_blocking;
    if (blocking_override) |ovr| {
        if (ovr > 0) blocking_limit = ovr;
    }

    return .{
        .percent_left = percent_left,
        .is_above_warning = token_usage >= warning_threshold,
        .is_above_error = token_usage >= error_threshold,
        .is_above_autocompact = auto_enabled and token_usage >= auto_threshold,
        .is_at_blocking_limit = token_usage >= blocking_limit,
    };
}

// ── Env-reading wrappers ──────────────────────────────────────────────
//
// Read the three documented overrides through `env.getenv` (borrowing
// libc storage; no allocation, no free needed). Invalid or unset values
// fall back to null so the pure functions use their defaults.

/// Parse `CLAUDE_CODE_AUTO_COMPACT_WINDOW` (positive integer) or null.
pub fn windowOverrideFromEnv() ?usize {
    return parseUsizeEnv(ENV_AUTO_COMPACT_WINDOW);
}

/// Parse `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` (float in (0,100]) or null.
pub fn pctOverrideFromEnv() ?f32 {
    const raw = env.getenv(ENV_AUTOCOMPACT_PCT_OVERRIDE) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const parsed = std.fmt.parseFloat(f32, trimmed) catch return null;
    if (!(parsed > 0 and parsed <= 100)) return null;
    return parsed;
}

/// Parse `CLAUDE_CODE_BLOCKING_LIMIT_OVERRIDE` (positive integer) or null.
pub fn blockingOverrideFromEnv() ?usize {
    return parseUsizeEnv(ENV_BLOCKING_LIMIT_OVERRIDE);
}

/// Is automatic compaction switched off for this run by `DISABLE_AUTO_COMPACT`?
///
/// Documented as an OVERRIDE of `autoCompactEnabled`, not as an agreement with
/// it, so it has to beat a settings file that sets the key explicitly true --
/// which is why the gate cannot live behind `Config.auto_compact_enabled`.
/// `sessionAutoCompactEnabled` is where the two are combined.
pub fn autoCompactDisabledByEnv() bool {
    return env.isEnvTruthy(ENV_DISABLE_AUTO_COMPACT);
}

/// Is EVERY compaction switched off for this run by `DISABLE_COMPACT`?
///
/// The one reader of the broadest switch. It sits ABOVE
/// `autoCompactDisabledByEnv` and above `autoCompactEnabled` -- a `1` here
/// beats a settings file that turns the key explicitly on, exactly as
/// `DISABLE_AUTO_COMPACT` does -- and unlike either of them it also covers the
/// compactions a user or the model asks for by name: `/compact`, a
/// model-emitted `control.compact`, and the summarize options a rewind offers.
/// `agent_runtime.forceCompactionWithInstructions` is the single choke point
/// for those three, so it consults this directly.
pub fn compactionDisabledByEnv() bool {
    return env.isEnvTruthy(ENV_DISABLE_COMPACT);
}

/// Is AUTOMATIC compaction switched off for this run by either env switch?
///
/// The fold of the two variables, so no caller has to remember that there are
/// two: `DISABLE_AUTO_COMPACT` names the automatic kind and `DISABLE_COMPACT`
/// names all of it, which includes the automatic kind. A call site that
/// consulted only the narrower name would still auto-compact for an operator
/// who asked for no compaction at all.
pub fn autoCompactSuppressedByEnv() bool {
    return compactionDisabledByEnv() or autoCompactDisabledByEnv();
}

/// Is auto-compaction allowed to fire at all this run, given the settings
/// file's `autoCompactEnabled` (`Config.auto_compact_enabled`)?
///
/// One resolver for the documented precedence so no reader of the setting has
/// to remember the variables: `main` folds the answer back into the Config once
/// the settings `env` block has been applied, so every downstream consumer --
/// the per-turn path, the reported-usage trigger, the "Context low" footer and
/// `/context` -- sees the same decision.
pub fn sessionAutoCompactEnabled(settings_enabled: bool) bool {
    if (autoCompactSuppressedByEnv()) return false;
    return settings_enabled;
}

/// The per-run window asked for by `--autocompact <N>` or `/autocompact <N>`,
/// in tokens. Null means neither has spoken this run.
///
/// Process-wide mutable state in the house `install*` style (cf.
/// `core/wire_limits.installAlwaysThinkingSetting`) rather than an entry in
/// `core/env.zig`'s override map under `ENV_AUTO_COMPACT_WINDOW`, which is
/// where the flag and the command used to park their value. That shortcut
/// inverted the documented precedence: `env.getenv` consults the override map
/// before libc, so the flag's value *was* the variable and a real
/// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` could never be seen. The docs put the
/// variable on top -- "the variable takes precedence over the command, the
/// flag, and the `autoCompactWindow` setting"
/// (code.claude.com/docs/en/model-config#set-the-auto-compact-window) -- so
/// the flag and the slash command need a key of their own, below it.
var session_window_request: ?usize = null;

/// Record (or, with null, forget) the per-run window `--autocompact <N>` or
/// `/autocompact <N>` asked for. `auto` forgets it, which leaves a real
/// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` in force rather than clearing it: the
/// variable is not this session's to reset.
pub fn setSessionWindowRequest(tokens: ?usize) void {
    session_window_request = tokens;
}

/// What `--autocompact` / `/autocompact` asked for, before precedence.
pub fn sessionWindowRequest() ?usize {
    return session_window_request;
}

/// The window override the session is actually running with, resolving the
/// documented precedence once so every consumer agrees.
///
/// Top to bottom: `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, then `--autocompact` /
/// `/autocompact`, then settings.json `autoCompactWindow` ("how full the
/// context window gets before Claude Code compacts automatically"). The
/// variable on top is the documented order for this one override and is the
/// reverse of zcode's usual "an explicit flag beats ambient environment" --
/// the docs sell the variable as the way scripts and cloud environments pin a
/// window for a command line they do not own, which only works if it outranks
/// that command line. `settings_window` is `Config.auto_compact_window`, where
/// 0 means "unset". Null means "no override": the model's own context window
/// stands.
pub fn sessionWindowOverride(settings_window: u32) ?usize {
    if (windowOverrideFromEnv()) |env_window| return env_window;
    if (session_window_request) |flag_window| return flag_window;
    if (settings_window > 0) return @as(usize, settings_window);
    return null;
}

/// The absolute token count at which this session's auto-compaction is due,
/// with every override the session carries already folded in.
///
/// This is the number a PROVIDER-REPORTED context usage is compared against.
/// The percentage bands in `types.BudgetPlan.CompactionThresholds` gate the
/// cheap per-turn rule-based snapshot off locally ESTIMATED history tokens;
/// that estimate is not the context the provider says the request occupied,
/// so a session whose reported usage is past the window would never have
/// tripped it. Zero means "no usable threshold" (a context window smaller
/// than the reserved summary budget), which callers must read as "do not
/// compact" rather than as "compact always".
///
/// Either env switch (`autoCompactSuppressedByEnv`) collapses the threshold to
/// that same zero rather than being checked separately by each caller: "no
/// threshold" and "do not compact" are the same instruction, and a call site
/// that forgot a variable would otherwise still compact.
pub fn sessionAutoCompactThreshold(
    ctx_window: usize,
    max_output_tokens_for_model: usize,
    settings_window: u32,
) usize {
    if (autoCompactSuppressedByEnv()) return 0;
    const effective = effectiveContextWindow(
        ctx_window,
        max_output_tokens_for_model,
        sessionWindowOverride(settings_window),
    );
    return autoCompactThreshold(effective, pctOverrideFromEnv());
}

/// Is `reported_context_tokens` -- the provider's own count of what the last
/// request occupied, cache included -- at or past `threshold`?
///
/// A separate predicate rather than a bare `>=` at each call site so the
/// zero-threshold guard above cannot be forgotten by one of them.
pub fn reportedUsagePastThreshold(reported_context_tokens: usize, threshold: usize) bool {
    if (threshold == 0) return false;
    return reported_context_tokens >= threshold;
}

/// The between-responses state of the reported-usage auto-compaction trigger.
/// Two separate jobs, which is why this is a struct and not a bare predicate:
///
///   * `decided_response` is the one-decision-per-response latch. The provider's
///     reading is fixed until the next response comes back, so re-deciding on
///     every round of the same turn would compact again over a number already
///     judged -- and re-ask a PreCompact hook whose veto was already honoured.
///
///   * `fired_occupancy` is the runaway breaker, and it is the reason the
///     threshold comparison alone is not enough. A compaction does NOT truncate
///     the durable history: it records a summary snapshot and a
///     `compact_boundary` marker, while the prompt VIEW is what the token-budget
///     history window shapes. So the provider's reported occupancy need not come
///     down after one at all -- a session whose non-history prompt (system
///     prompt, tool definitions, CLAUDE.md, restored files) already sits past the
///     window, or whose history has nothing left to collapse, reports the same
///     number again. Without the breaker EVERY later response would re-fire
///     PreCompact, spend another summarizer model call, re-fire PostCompact and
///     discard the conversation's whole prompt-cache prefix, for the rest of the
///     session, and never get back under the window. The compaction circuit
///     breaker does not catch this, because it counts summarizer *failures*, not
///     compactions that freed nothing.
pub const AutoCompactLatch = struct {
    /// Which response (`TokenStatus.responses`) has already been judged. Zero
    /// means "none yet", which is correct for a fresh runtime because
    /// `responses` starts at 0 and the trigger only runs after a response.
    decided_response: usize = 0,

    /// The reported occupancy the last compaction this trigger asked for was
    /// decided on. Zero means "no compaction outstanding", and is never a real
    /// reading here: a fired decision is always past a non-zero threshold.
    fired_occupancy: usize = 0,

    /// Is an auto-compaction due for response `responses` at reported
    /// `occupancy`, against `threshold`? Consuming (not merely reading) the
    /// latch is why this takes `*AutoCompactLatch`: asking commits the answer,
    /// so a caller must not poll it.
    ///
    /// `responses == 0` is always false -- a turn's first request has no
    /// reported usage, and the pre-send estimate is not what the window
    /// measures.
    pub fn decide(
        self: *AutoCompactLatch,
        responses: usize,
        occupancy: usize,
        threshold: usize,
    ) bool {
        if (responses == 0) return false;
        if (self.decided_response == responses) return false;
        self.decided_response = responses;

        if (!reportedUsagePastThreshold(occupancy, threshold)) {
            // Back inside the window: the session has headroom again, so the
            // next crossing is a fresh question and must be free to fire even
            // at a reading no lower than the last one that did.
            self.fired_occupancy = 0;
            return false;
        }

        // A compaction was already asked for on a reading no higher than this
        // one, and the provider's number has not come down since. Another one
        // would cost the same -- two hook fires, a summarizer call and the
        // prompt cache -- and free the same nothing.
        if (self.fired_occupancy != 0 and occupancy >= self.fired_occupancy) return false;

        self.fired_occupancy = occupancy;
        return true;
    }

    /// Forget everything: a different conversation is starting (`/clear`).
    ///
    /// Needed because `token_status` is NOT reset there, so the breaker would
    /// otherwise carry the discarded conversation's armed reading into the new
    /// one and refuse its first compaction -- a fresh conversation that starts
    /// out past the window is entitled to ask once.
    pub fn reset(self: *AutoCompactLatch) void {
        self.* = .{};
    }
};

fn parseUsizeEnv(name: []const u8) ?usize {
    const raw = env.getenv(name) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const parsed = std.fmt.parseInt(usize, trimmed, 10) catch return null;
    if (parsed == 0) return null;
    return parsed;
}

const testing = std.testing;

test "effectiveContextWindow reserves min(model output, cap)" {
    // 200k window, model output 64k -> reserve capped at 20k -> 180k.
    try testing.expectEqual(@as(usize, 180_000), effectiveContextWindow(200_000, 64_000, null));
    // Model output below the cap reserves the smaller amount.
    try testing.expectEqual(@as(usize, 195_000), effectiveContextWindow(200_000, 5_000, null));
}

test "effectiveContextWindow env window override clamps down" {
    // CLAUDE_CODE_AUTO_COMPACT_WINDOW=100000 -> 100k - 20k = 80k.
    try testing.expectEqual(@as(usize, 80_000), effectiveContextWindow(200_000, 64_000, 100_000));
    // An override larger than the real window is ignored.
    try testing.expectEqual(@as(usize, 180_000), effectiveContextWindow(200_000, 64_000, 500_000));
}

test "effectiveContextWindow saturates when reserved exceeds window" {
    try testing.expectEqual(@as(usize, 0), effectiveContextWindow(10_000, 64_000, null));
}

test "autoCompactThreshold default subtracts the buffer" {
    // effective 180k -> 180k - 13k = 167k.
    try testing.expectEqual(@as(usize, 167_000), autoCompactThreshold(180_000, null));
}

test "autoCompactThreshold pct override yields min(floor(pct), default)" {
    const effective: usize = 180_000;
    const default_thr = autoCompactThreshold(effective, null); // 167_000
    // 50% of 180k = 90k, which is below default -> use 90k.
    const got = autoCompactThreshold(effective, 50);
    try testing.expectEqual(@as(usize, 90_000), got);
    try testing.expect(got <= default_thr);
    // 99% of 180k = 178,200 > default 167k -> clamp to default.
    try testing.expectEqual(default_thr, autoCompactThreshold(effective, 99));
    // Out-of-range pct (0 or >100) ignored -> default.
    try testing.expectEqual(default_thr, autoCompactThreshold(effective, 0));
    try testing.expectEqual(default_thr, autoCompactThreshold(effective, 150));
}

test "warningState percentLeft is zero at or above threshold" {
    const effective: usize = 180_000;
    const auto_thr = autoCompactThreshold(effective, null); // 167_000
    // Usage equal to threshold -> 0 percent left.
    const at = warningState(auto_thr, effective, auto_thr, true, null);
    try testing.expectEqual(@as(u8, 0), at.percent_left);
    // Usage above threshold -> still 0, never negative.
    const above = warningState(auto_thr + 5_000, effective, auto_thr, true, null);
    try testing.expectEqual(@as(u8, 0), above.percent_left);
    // Zero usage -> 100 percent left.
    const fresh = warningState(0, effective, auto_thr, true, null);
    try testing.expectEqual(@as(u8, 100), fresh.percent_left);
}

test "warningState blocking limit uses effective - manual buffer" {
    const effective: usize = 180_000;
    const auto_thr = autoCompactThreshold(effective, null);
    const blocking_point = effective - MANUAL_COMPACT_BUFFER_TOKENS; // 177_000
    const below = warningState(blocking_point - 1, effective, auto_thr, true, null);
    try testing.expect(!below.is_at_blocking_limit);
    const at = warningState(blocking_point, effective, auto_thr, true, null);
    try testing.expect(at.is_at_blocking_limit);
}

test "warningState blocking override forces the limit" {
    const effective: usize = 180_000;
    const auto_thr = autoCompactThreshold(effective, null);
    // CLAUDE_CODE_BLOCKING_LIMIT_OVERRIDE=50000 -> blocking at 50k.
    const below = warningState(49_999, effective, auto_thr, true, 50_000);
    try testing.expect(!below.is_at_blocking_limit);
    const at = warningState(50_000, effective, auto_thr, true, 50_000);
    try testing.expect(at.is_at_blocking_limit);
}

/// Pin every environment input this module reads to "unset" and forget any
/// `--autocompact`/`/autocompact` request, so a test's precedence assertions
/// do not depend on the environment the test runner inherited (or on what an
/// earlier test in the same process left behind).
fn pinEnvUnsetForTest() !void {
    try env.setOverride(ENV_AUTO_COMPACT_WINDOW, "");
    try env.setOverride(ENV_AUTOCOMPACT_PCT_OVERRIDE, "");
    try env.setOverride(ENV_DISABLE_AUTO_COMPACT, "");
    try env.setOverride(ENV_DISABLE_COMPACT, "");
    setSessionWindowRequest(null);
}

test "sessionWindowOverride prefers the env/CLI override over settings.json" {
    // Hermetic: the override env vars are pinned empty, which every
    // *FromEnv parser reads as "unset" (trim -> len 0 -> null).
    try pinEnvUnsetForTest();
    defer env.clearOverrides();
    defer setSessionWindowRequest(null);

    // Nothing set anywhere -> no override, the model's own window stands.
    try testing.expectEqual(@as(?usize, null), sessionWindowOverride(0));
    // settings.json autoCompactWindow alone.
    try testing.expectEqual(@as(?usize, 100_000), sessionWindowOverride(100_000));
    // `--autocompact` / CLAUDE_CODE_AUTO_COMPACT_WINDOW outranks it: a per-run
    // override of a persisted preference.
    try env.setOverride(ENV_AUTO_COMPACT_WINDOW, "60000");
    try testing.expectEqual(@as(?usize, 60_000), sessionWindowOverride(100_000));
    try testing.expectEqual(@as(?usize, 60_000), sessionWindowOverride(0));
}

test "CLAUDE_CODE_AUTO_COMPACT_WINDOW outranks the --autocompact flag and the slash command" {
    // THE REGRESSION (bench-r16, auto-compact-window-env-outranks-the-autocompact-flag).
    // `--autocompact 100k` used to be shipped by writing the flag's value into
    // the in-process override map UNDER `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, and
    // `env.getenv` reads that map before libc -- so the flag impersonated the
    // variable and the operator's real 190,000 was unreachable. The documented
    // order is the other way round: "the variable takes precedence over the
    // command, the flag, and the autoCompactWindow setting".
    try pinEnvUnsetForTest();
    defer env.clearOverrides();
    defer setSessionWindowRequest(null);

    // The flag alone still wins over the settings key.
    setSessionWindowRequest(100_000);
    try testing.expectEqual(@as(?usize, 100_000), sessionWindowOverride(190_000));

    // With the variable set, the variable wins -- flag and settings key both lose.
    try env.setOverride(ENV_AUTO_COMPACT_WINDOW, "190000");
    try testing.expectEqual(@as(?usize, 190_000), sessionWindowOverride(50_000));

    // At the benchmark's reported usage the two windows disagree about whether
    // a compaction is due, which is the whole point of the precedence.
    const by_env = sessionAutoCompactThreshold(200_000, 16_384, 0);
    try testing.expect(!reportedUsagePastThreshold(110_000, by_env));
    setSessionWindowRequest(null);
    try env.setOverride(ENV_AUTO_COMPACT_WINDOW, "");
    setSessionWindowRequest(100_000);
    const by_flag = sessionAutoCompactThreshold(200_000, 16_384, 0);
    try testing.expect(reportedUsagePastThreshold(110_000, by_flag));
}

test "--autocompact auto forgets the flag's window without clearing a real variable" {
    // `auto` is this session's way of dropping its own request. It must not
    // reach the operator's environment: the variable outranks the flag, so a
    // flag value of "auto" cannot be allowed to act as a veto on it.
    try pinEnvUnsetForTest();
    defer env.clearOverrides();
    defer setSessionWindowRequest(null);

    try env.setOverride(ENV_AUTO_COMPACT_WINDOW, "190000");
    setSessionWindowRequest(100_000);
    try testing.expectEqual(@as(?usize, 190_000), sessionWindowOverride(0));

    setSessionWindowRequest(null); // `--autocompact auto` / `/autocompact auto`
    try testing.expectEqual(@as(?usize, 190_000), sessionWindowOverride(0));
    try testing.expectEqual(@as(?usize, null), sessionWindowRequest());
}

test "DISABLE_AUTO_COMPACT overrides an explicitly true autoCompactEnabled" {
    // THE REGRESSION (bench-r16, disable-auto-compact-env-skips-the-automatic-compaction).
    // The variable had no reader at all, so a settings file that set
    // `autoCompactEnabled: true` compacted anyway.
    try pinEnvUnsetForTest();
    defer env.clearOverrides();
    defer setSessionWindowRequest(null);

    try testing.expect(!autoCompactDisabledByEnv());
    try testing.expect(sessionAutoCompactEnabled(true));
    try testing.expect(!sessionAutoCompactEnabled(false));

    try env.setOverride(ENV_DISABLE_AUTO_COMPACT, "1");
    try testing.expect(autoCompactDisabledByEnv());
    // Overrides the setting, rather than merely agreeing with a false one.
    try testing.expect(!sessionAutoCompactEnabled(true));
    try testing.expect(!sessionAutoCompactEnabled(false));

    // And the threshold itself collapses to the "do not compact" zero, so a
    // reported usage far past the window is not due.
    const thr = sessionAutoCompactThreshold(200_000, 16_384, 100_000);
    try testing.expectEqual(@as(usize, 0), thr);
    try testing.expect(!reportedUsagePastThreshold(150_000, thr));
    var latch: AutoCompactLatch = .{};
    try testing.expect(!latch.decide(1, 150_000, thr));

    // A defined-falsy value is not "set to 1": the setting decides again.
    try env.setOverride(ENV_DISABLE_AUTO_COMPACT, "0");
    try testing.expect(!autoCompactDisabledByEnv());
    try testing.expect(sessionAutoCompactEnabled(true));
    try testing.expect(reportedUsagePastThreshold(
        150_000,
        sessionAutoCompactThreshold(200_000, 16_384, 100_000),
    ));
}

test "bench-r22: DISABLE_COMPACT stops the automatic compaction too" {
    // THE REGRESSION (bench-r22,
    // disable-compact-env-skips-the-automatic-compaction). The broadest of the
    // three documented compaction switches had no reader at all -- only
    // `DISABLE_AUTO_COMPACT` and `autoCompactEnabled` were consulted -- so a
    // settings file with `autoCompactEnabled: true` and a 100,000-token
    // `autoCompactWindow` compacted a 150,000-token turn anyway, and the
    // PreCompact(auto) hook ran, for an operator who had asked for no
    // compaction at all. "Disable all compaction" has to include the automatic
    // kind or the broadest switch is the weakest of the three.
    try pinEnvUnsetForTest();
    defer env.clearOverrides();
    defer setSessionWindowRequest(null);

    try testing.expect(!compactionDisabledByEnv());
    try testing.expect(!autoCompactSuppressedByEnv());
    try testing.expect(sessionAutoCompactEnabled(true));

    try env.setOverride(ENV_DISABLE_COMPACT, "1");
    try testing.expect(compactionDisabledByEnv());
    try testing.expect(autoCompactSuppressedByEnv());
    // It beats an explicitly true setting, exactly as DISABLE_AUTO_COMPACT
    // does -- and it does so WITHOUT setting the narrower variable, which must
    // stay a separate reading of its own name.
    try testing.expect(!autoCompactDisabledByEnv());
    try testing.expect(!sessionAutoCompactEnabled(true));

    // The scenario's own numbers: a 100,000-token window and a turn the
    // provider reports at 150,000 tokens. Compaction is due on every other
    // setting and must not happen here.
    const thr = sessionAutoCompactThreshold(200_000, 16_384, 100_000);
    try testing.expectEqual(@as(usize, 0), thr);
    try testing.expect(!reportedUsagePastThreshold(150_000, thr));
    var latch: AutoCompactLatch = .{};
    try testing.expect(!latch.decide(1, 150_000, thr));

    // A defined-falsy value is not "set to 1".
    try env.setOverride(ENV_DISABLE_COMPACT, "0");
    try testing.expect(!compactionDisabledByEnv());
    try testing.expect(sessionAutoCompactEnabled(true));
    try testing.expect(reportedUsagePastThreshold(
        150_000,
        sessionAutoCompactThreshold(200_000, 16_384, 100_000),
    ));
}

test "bench-r22: the two compaction switches are separate readings" {
    // Each variable must answer for its own name: the narrower one is
    // documented to leave `/compact` and the model-requested compaction
    // working, so folding them into one predicate would silently widen it.
    try pinEnvUnsetForTest();
    defer env.clearOverrides();
    defer setSessionWindowRequest(null);

    try env.setOverride(ENV_DISABLE_AUTO_COMPACT, "1");
    try testing.expect(autoCompactDisabledByEnv());
    try testing.expect(autoCompactSuppressedByEnv());
    // ...and it does NOT claim the broad switch, which is what
    // `forceCompactionWithInstructions` keys off.
    try testing.expect(!compactionDisabledByEnv());
}

test "sessionAutoCompactThreshold folds autoCompactWindow into the buffer model" {
    try pinEnvUnsetForTest();
    defer env.clearOverrides();
    defer setSessionWindowRequest(null);

    // zcode's defaults: a 200k window reserving 16,384 output tokens.
    // 200k - 16,384 = 183,616 effective; minus the 13k auto-compact buffer.
    try testing.expectEqual(
        @as(usize, 183_616 - AUTOCOMPACT_BUFFER_TOKENS),
        sessionAutoCompactThreshold(200_000, 16_384, 0),
    );
    // settings.json `autoCompactWindow: 100000` -- the documented minimum --
    // clamps the window down: 100,000 - 16,384 - 13,000.
    const windowed = sessionAutoCompactThreshold(200_000, 16_384, 100_000);
    try testing.expectEqual(@as(usize, 100_000 - 16_384 - AUTOCOMPACT_BUFFER_TOKENS), windowed);
    // The reported usages the compaction-hook scenarios report are both past
    // that point, and a fresh session is not.
    try testing.expect(reportedUsagePastThreshold(150_000, windowed));
    try testing.expect(reportedUsagePastThreshold(400_000, windowed));
    try testing.expect(!reportedUsagePastThreshold(0, windowed));
    try testing.expect(!reportedUsagePastThreshold(windowed - 1, windowed));
    try testing.expect(reportedUsagePastThreshold(windowed, windowed));
}

test "AutoCompactLatch decides at most once per response" {
    const threshold: usize = 100_000;
    var latch: AutoCompactLatch = .{};
    // No response recorded yet: a turn's first request has no reported usage.
    try testing.expect(!latch.decide(0, 400_000, threshold));
    // The first response past the window is due.
    try testing.expect(latch.decide(1, 150_000, threshold));
    // A later round of the SAME turn reads the same number, already judged.
    try testing.expect(!latch.decide(1, 150_000, threshold));
    try testing.expect(!latch.decide(1, 400_000, threshold));
}

test "AutoCompactLatch does not re-fire while the reported occupancy has not come down" {
    // THE REGRESSION. A compaction leaves the durable history in place, so a
    // session whose reported occupancy stays past the window reports the same
    // number on the next response. Without the breaker that re-fires
    // PreCompact, the summarizer model call and PostCompact, and throws the
    // prompt-cache prefix away, on EVERY response for the rest of the session.
    const threshold: usize = 100_000;
    var latch: AutoCompactLatch = .{};
    try testing.expect(latch.decide(1, 150_000, threshold));

    // Unmoved, then higher: both refused.
    try testing.expect(!latch.decide(2, 150_000, threshold));
    try testing.expect(!latch.decide(3, 180_000, threshold));

    // Ten more responses still past the window: still not one more compaction.
    var r: usize = 4;
    while (r <= 13) : (r += 1) {
        try testing.expect(!latch.decide(r, 160_000, threshold));
    }

    // A reading that actually came down (while still past the window) is
    // progress, so the next compaction is worth what it costs.
    try testing.expect(latch.decide(14, 120_000, threshold));
}

test "AutoCompactLatch re-arms once the session is back inside the window" {
    const threshold: usize = 100_000;
    var latch: AutoCompactLatch = .{};
    try testing.expect(latch.decide(1, 150_000, threshold));
    try testing.expect(!latch.decide(2, 150_000, threshold));

    // Headroom restored: nothing due, and the breaker disarms.
    try testing.expect(!latch.decide(3, 40_000, threshold));

    // The conversation grows past the window again. That is a fresh crossing
    // and must fire, even though the reading is no lower than the one the
    // earlier compaction was decided on.
    try testing.expect(latch.decide(4, 150_000, threshold));
}

test "AutoCompactLatch reset lets a fresh conversation ask once" {
    // `/clear` does not reset the reported-usage counters, so a breaker left
    // armed by the discarded conversation would refuse the new one's first
    // compaction at the same or a higher reading.
    const threshold: usize = 100_000;
    var latch: AutoCompactLatch = .{};
    try testing.expect(latch.decide(1, 150_000, threshold));
    try testing.expect(!latch.decide(2, 160_000, threshold));
    latch.reset();
    try testing.expect(latch.decide(2, 160_000, threshold));
}

test "AutoCompactLatch never fires on a zero threshold" {
    // A context window smaller than the reserved summary budget saturates the
    // threshold to 0, which must read as "do not compact", not "always".
    var latch: AutoCompactLatch = .{};
    try testing.expect(!latch.decide(1, 999_999, 0));
    try testing.expect(!latch.decide(2, 999_999, 0));
}

test "reportedUsagePastThreshold never fires on a zero threshold" {
    // A context window smaller than the reserved summary budget saturates the
    // effective window to 0, and `autoCompactThreshold` with it. Read as a
    // bare `usage >= 0` that would compact on every single request.
    const degenerate = sessionAutoCompactThreshold(10_000, 64_000, 0);
    try testing.expectEqual(@as(usize, 0), degenerate);
    try testing.expect(!reportedUsagePastThreshold(0, degenerate));
    try testing.expect(!reportedUsagePastThreshold(999_999, degenerate));
}

test "warningState warning and error tiers and auto-disabled threshold" {
    const effective: usize = 180_000;
    const auto_thr = autoCompactThreshold(effective, null); // 167_000

    // Auto-enabled: threshold = auto_thr. warning/error = auto_thr - 20k = 147k.
    const warn_point = auto_thr - WARNING_THRESHOLD_BUFFER_TOKENS; // 147_000
    const below_warn = warningState(warn_point - 1, effective, auto_thr, true, null);
    try testing.expect(!below_warn.is_above_warning);
    try testing.expect(!below_warn.is_above_error);
    const at_warn = warningState(warn_point, effective, auto_thr, true, null);
    try testing.expect(at_warn.is_above_warning);
    try testing.expect(at_warn.is_above_error);
    try testing.expect(!at_warn.is_above_autocompact);

    // is_above_autocompact only when auto-enabled and usage >= auto_thr.
    const at_auto = warningState(auto_thr, effective, auto_thr, true, null);
    try testing.expect(at_auto.is_above_autocompact);

    // Auto-disabled: threshold = effective (180k); is_above_autocompact never set.
    const disabled = warningState(auto_thr, effective, auto_thr, false, null);
    try testing.expect(!disabled.is_above_autocompact);
    // At auto_thr (167k) against the larger effective threshold, more headroom remains.
    try testing.expect(disabled.percent_left > at_auto.percent_left);
}
