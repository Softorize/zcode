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
//! All three are named for what reaches the wire ("the request's max_tokens",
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

/// Parse a token count out of an environment variable.
///
/// The documented number format for numeric Claude Code env vars accepts
/// "scientific notation and digit separators (for example, `2e3` or
/// `64_000`)", so plain digits are tried first and anything else goes through
/// a float parse. A fractional result is floored: there is no such thing as
/// half a token. Returns null for anything unparseable, negative, or beyond
/// `u32`, which every caller reads as "the operator has no opinion" -- a
/// typo'd value must not silently become a cap of 0.
pub fn parseTokenCount(raw: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    // Strip the documented digit separators before either parse; neither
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

    if (std.fmt.parseInt(u32, clean, 10)) |v| {
        return v;
    } else |_| {}

    const f = std.fmt.parseFloat(f64, clean) catch return null;
    if (!std.math.isFinite(f)) return null;
    if (f < 0) return null;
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

/// The operator's `max_tokens` for every request, or null when unset.
///
/// Also read by the max-output escalation path: a pinned cap is a ceiling the
/// escalation must not raise past, so `max_output_escalation.nextCapUnderCeiling`
/// takes this value and declines to escalate while it is set.
pub fn maxOutputOverride() ?u32 {
    const raw = env.getenv(MAX_OUTPUT_ENV) orelse return null;
    return clampMaxOutputTokens(parseTokenCount(raw));
}

/// The `max_tokens` to write for a request whose caller asked for `requested`.
/// The operator's value wins outright -- that is what "set the maximum number
/// of output tokens for most requests" means -- which is also what keeps the
/// 8k->64k truncation escalation from putting a larger cap on the wire than
/// the operator allowed.
pub fn wireMaxOutputTokens(requested: usize) u32 {
    if (maxOutputOverride()) |pinned| return pinned;
    return std.math.cast(u32, requested) orelse std.math.maxInt(u32);
}

/// Whether `CLAUDE_CODE_DISABLE_THINKING` asks for the `thinking` parameter to
/// be left off the request entirely.
pub fn thinkingDisabled() bool {
    return env.isEnvTruthy(DISABLE_THINKING_ENV);
}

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

const testing = std.testing;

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
