//! Which MODELS get the task-tracking tools by default.
//!
//! tools-reference, "Task tool availability": "The task-tracking tools,
//! `TaskCreate`, `TaskGet`, `TaskUpdate`, `TaskList`, and `TodoWrite`, are
//! available by default only on Opus 4.7, Sonnet 4.6, Haiku 4.5, and earlier
//! models. Wherever the tools are available, you get the four Task tools, or
//! `TodoWrite` instead when you set `CLAUDE_CODE_ENABLE_TASKS=0`." And then:
//! "On every other model, Claude Code leaves the tools out unless you opt in.
//! The same applies to a model ID Claude Code doesn't recognize, such as a
//! custom model name served through an LLM gateway. On newer models, Claude
//! keeps track of multi-step work without a written checklist, and the tools'
//! definitions and reminders take up context."
//!
//! So this file answers ONE question -- "does this model id name a model at or
//! below its family's documented ceiling?" -- and the answer is a byte budget:
//! measured on a kept bench capture of a default `-p` turn, the five schemas
//! are 2,949 B of the 17,123 B `tools` array, re-sent on every round, plus the
//! reminders. `CLAUDE_CODE_ENABLE_TASKS` (`tools/tool_schemas.zig`) picks WHICH
//! arm a session that has them gets; this picks whether it has them at all.
//!
//! The decision is deliberately a pure function of the id string. The served
//! model is not interrogated for it: there is no documented endpoint that
//! reports a model's generation, a gateway is free to serve anything under any
//! name, and the documented fallback for a name Claude Code cannot place is
//! "leaves the tools out" -- which is exactly what an unparseable id gets here.
//!
//! What counts as "recognised" is the published id shape, in either segment
//! order, because both are live: `claude-sonnet-4-5-20250929` puts the version
//! after the family and `claude-3-5-sonnet-20241022` puts it before. Platform
//! spellings (`anthropic.claude-opus-4-5-20251101-v1:0` on Bedrock,
//! `claude-sonnet-4-5@20250929` on Vertex) parse the same way because the
//! tokenizer splits on every non-alphanumeric byte, not just `-`.
//!
//! An id that names a family but carries no version (`my-sonnet-proxy`) is NOT
//! recognised: a gateway alias is the documented example of a name that gets
//! nothing. The three bare family aliases are the one exception -- `opus`,
//! `sonnet` and `haiku` are documented model selectors, so they resolve through
//! `model_alias`'s per-family default (which `ANTHROPIC_DEFAULT_*_MODEL` may
//! have pinned) and the resolved id is judged instead.

const std = @import("std");
const env = @import("env.zig");
const model_alias = @import("model_alias.zig");

/// "Export `CLAUDE_CODE_ENABLE_TODO_TOOLS=1` before you start Claude Code ...
/// Claude Code then provides the same tools on every model and every provider."
/// (tools-reference, "Task tool availability".) The first of the three
/// documented opt-ins; the other two are `--allowedTools` and `--tools`, which
/// are flags and so are resolved next to the other flag-driven tool arms in
/// `agent_tools.resolveTaskTrackingTools`.
pub const ENABLE_TODO_TOOLS_ENV = "CLAUDE_CODE_ENABLE_TODO_TOOLS";

/// Is the env opt-in in effect? Truthy only -- an explicitly falsy value
/// ("0"/"false"/"no"/"off") is not an opt-in, and an unset variable leaves the
/// model's own default in charge. Read per call rather than cached for the same
/// reason `taskToolsEnabled` is: the SDK's `update_environment_variables` moves
/// `core/env.zig`'s in-process override map mid-run.
pub fn forcedOnByEnv() bool {
    return env.isTruthy(env.getenv(ENABLE_TODO_TOOLS_ENV));
}

pub const Family = enum { opus, sonnet, haiku };

/// A model id this file could place: its family and the version the id spells
/// out, with an omitted minor reading as `.0` (`claude-sonnet-4-20250514` is
/// Sonnet 4.0).
pub const Recognised = struct {
    family: Family,
    major: u32,
    minor: u32,

    /// Is this at or below `other`? Plain lexicographic on (major, minor).
    fn atOrBelow(self: Recognised, major: u32, minor: u32) bool {
        if (self.major != major) return self.major < major;
        return self.minor <= minor;
    }
};

/// The documented ceiling per family: "available by default only on Opus 4.7,
/// Sonnet 4.6, Haiku 4.5, and earlier models".
fn ceilingFor(family: Family) struct { major: u32, minor: u32 } {
    return switch (family) {
        .opus => .{ .major = 4, .minor = 7 },
        .sonnet => .{ .major = 4, .minor = 6 },
        .haiku => .{ .major = 4, .minor = 5 },
    };
}

/// Does `model_id` get the task-tracking tools by default?
///
/// False for every id this file cannot place, which is the documented
/// behaviour for "a model ID Claude Code doesn't recognize". False is also the
/// answer for an empty id: a session with no model named has no model whose
/// default this could be.
pub fn availableByDefault(model_id: []const u8) bool {
    const found = recognise(model_id) orelse return false;
    const ceiling = ceilingFor(found.family);
    return found.atOrBelow(ceiling.major, ceiling.minor);
}

/// Place `model_id` in a family and a version, or null when it names no family
/// or no version. Pure; no allocation (the bare-alias arm reads
/// `model_alias`'s defaults, which borrow static or env storage).
pub fn recognise(model_id: []const u8) ?Recognised {
    return recogniseDepth(model_id, 0);
}

/// `recognise` with the one-step alias expansion guarded. A family default
/// pinned by `ANTHROPIC_DEFAULT_SONNET_MODEL=sonnet` would otherwise expand
/// forever.
fn recogniseDepth(model_id: []const u8, depth: u8) ?Recognised {
    const trimmed = std.mem.trim(u8, model_id, " \t\r\n");
    if (trimmed.len == 0) return null;
    const base = model_alias.stripOneM(trimmed);
    if (base.len == 0) return null;

    if (depth == 0) {
        if (bareAliasFamily(base)) |family| {
            const concrete = switch (family) {
                .opus => model_alias.getDefaultOpusModel(),
                .sonnet => model_alias.getDefaultSonnetModel(),
                .haiku => model_alias.getDefaultHaikuModel(),
            };
            return recogniseDepth(concrete, depth + 1);
        }
    }

    var tokens: [max_tokens][]const u8 = undefined;
    const count = tokenize(base, &tokens);
    const family_at = familyTokenIndex(tokens[0..count]) orelse return null;
    const family = familyOfToken(tokens[family_at]).?;
    const version = versionAround(tokens[0..count], family_at) orelse return null;
    return .{ .family = family, .major = version.major, .minor = version.minor };
}

/// The bare model selectors that resolve to a family's current default:
/// `model_alias.MODEL_FAMILY_ALIASES`, plus the two documented compounds
/// (`best` picks the best available model, which is the Opus family;
/// `opusplan` runs the Sonnet default outside plan mode).
fn bareAliasFamily(base: []const u8) ?Family {
    if (std.ascii.eqlIgnoreCase(base, "opus")) return .opus;
    if (std.ascii.eqlIgnoreCase(base, "sonnet")) return .sonnet;
    if (std.ascii.eqlIgnoreCase(base, "haiku")) return .haiku;
    if (std.ascii.eqlIgnoreCase(base, "best")) return .opus;
    if (std.ascii.eqlIgnoreCase(base, "opusplan")) return .sonnet;
    return null;
}

/// Enough for every published id shape plus a platform's prefix and suffix
/// (`us.anthropic.claude-opus-4-5-20251101-v1:0` is eight). A longer id keeps
/// its first `max_tokens` segments, which is where a family and a version live
/// in every shape that has them.
const max_tokens: usize = 16;

/// Split on every non-alphanumeric byte, so one tokenizer covers `-`
/// (the published ids), `.` (Bedrock's `anthropic.` prefix), `@` (Vertex's
/// date separator), `:` (Bedrock's `-v1:0` suffix) and `/` (a gateway route
/// key). Empty runs collapse. Returns the token count.
fn tokenize(base: []const u8, out: *[max_tokens][]const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < base.len and count < max_tokens) {
        if (!std.ascii.isAlphanumeric(base[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < base.len and std.ascii.isAlphanumeric(base[i])) i += 1;
        out[count] = base[start..i];
        count += 1;
    }
    return count;
}

fn familyOfToken(token: []const u8) ?Family {
    if (std.ascii.eqlIgnoreCase(token, "opus")) return .opus;
    if (std.ascii.eqlIgnoreCase(token, "sonnet")) return .sonnet;
    if (std.ascii.eqlIgnoreCase(token, "haiku")) return .haiku;
    return null;
}

fn familyTokenIndex(tokens: []const []const u8) ?usize {
    for (tokens, 0..) |token, idx| {
        if (familyOfToken(token) != null) return idx;
    }
    return null;
}

/// Is `token` all digits and short enough to be a version component rather
/// than a release date? Published ids date-stamp with eight digits
/// (`20250929`) and version with one or two (`4`, `5`, `7`), so the cut is at
/// three: no family has reached version 100, and no date is shorter than a
/// year.
fn isVersionComponent(token: []const u8) bool {
    if (token.len == 0 or token.len > 2) return false;
    for (token) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

const Version = struct { major: u32, minor: u32 };

/// The version the id spells out next to its family token, looking AFTER the
/// family first (`claude-sonnet-4-5-20250929`) and BEFORE it second
/// (`claude-3-5-sonnet-20241022`). Null when neither side carries one, which is
/// the gateway-alias case (`my-sonnet-proxy`).
fn versionAround(tokens: []const []const u8, family_at: usize) ?Version {
    // After: the first run of version components immediately following the
    // family token. A date or a word (`latest`) ends the run.
    {
        var major: ?u32 = null;
        var minor: u32 = 0;
        var idx = family_at + 1;
        while (idx < tokens.len and isVersionComponent(tokens[idx])) : (idx += 1) {
            const value = std.fmt.parseInt(u32, tokens[idx], 10) catch break;
            if (major == null) {
                major = value;
            } else {
                minor = value;
                break;
            }
        }
        if (major) |m| return .{ .major = m, .minor = minor };
    }

    // Before: the run of version components immediately preceding the family
    // token, read left to right (`claude`, `3`, `5`, `sonnet` -> 3.5).
    if (family_at > 0) {
        var first = family_at;
        while (first > 0 and isVersionComponent(tokens[first - 1])) first -= 1;
        if (first < family_at) {
            const major = std.fmt.parseInt(u32, tokens[first], 10) catch return null;
            var minor: u32 = 0;
            if (first + 1 < family_at) {
                minor = std.fmt.parseInt(u32, tokens[first + 1], 10) catch 0;
            }
            return .{ .major = major, .minor = minor };
        }
    }

    return null;
}

const testing = std.testing;

test "task_tool_models: the documented ceilings and everything earlier" {
    // "available by default only on Opus 4.7, Sonnet 4.6, Haiku 4.5, and
    // earlier models" -- the three ceilings themselves.
    try testing.expect(availableByDefault("claude-opus-4-7"));
    try testing.expect(availableByDefault("claude-sonnet-4-6"));
    try testing.expect(availableByDefault("claude-haiku-4-5"));

    // Earlier, in both published segment orders and with a date stamp.
    try testing.expect(availableByDefault("claude-opus-4-6"));
    try testing.expect(availableByDefault("claude-sonnet-4-5-20250929"));
    try testing.expect(availableByDefault("claude-sonnet-4-20250514"));
    try testing.expect(availableByDefault("claude-opus-4-1-20250805"));
    try testing.expect(availableByDefault("claude-3-5-sonnet-20241022"));
    try testing.expect(availableByDefault("claude-3-7-sonnet-20250219"));
    try testing.expect(availableByDefault("claude-3-opus-20240229"));
    try testing.expect(availableByDefault("claude-3-5-haiku-latest"));
}

test "task_tool_models: newer than the family ceiling gets nothing" {
    try testing.expect(!availableByDefault("claude-opus-4-8"));
    try testing.expect(!availableByDefault("claude-opus-5"));
    try testing.expect(!availableByDefault("claude-opus-5-5"));
    try testing.expect(!availableByDefault("claude-sonnet-4-7"));
    try testing.expect(!availableByDefault("claude-sonnet-5-0"));
    try testing.expect(!availableByDefault("claude-haiku-4-6"));
    try testing.expect(!availableByDefault("claude-haiku-5"));
}

test "task_tool_models: an id Claude Code cannot place gets nothing" {
    // The documented example: "a custom model name served through an LLM
    // gateway". Naming no family, or a family with no version, is the same
    // answer.
    try testing.expect(!availableByDefault("bench-gateway-model-v1"));
    try testing.expect(!availableByDefault("my-sonnet-proxy"));
    try testing.expect(!availableByDefault("gpt-4o"));
    try testing.expect(!availableByDefault("glm-4-plus"));
    try testing.expect(!availableByDefault("llama-3-70b-instruct"));
    try testing.expect(!availableByDefault(""));
    try testing.expect(!availableByDefault("   "));
    try testing.expect(recognise("bench-gateway-model-v1") == null);
}

test "task_tool_models: platform id spellings parse like the published ones" {
    try testing.expect(availableByDefault("anthropic.claude-sonnet-4-5-20250929-v1:0"));
    try testing.expect(availableByDefault("us.anthropic.claude-opus-4-5-20251101-v1:0"));
    try testing.expect(availableByDefault("claude-sonnet-4-5@20250929"));
    try testing.expect(!availableByDefault("us.anthropic.claude-opus-5-20260401-v1:0"));
}

test "task_tool_models: the [1m] suffix is not part of the id" {
    try testing.expect(availableByDefault("claude-sonnet-4-5[1m]"));
    try testing.expect(!availableByDefault("claude-sonnet-5-0[1m]"));
}

test "task_tool_models: a bare family alias is judged on what it resolves to" {
    env.clearOverrides();
    defer env.clearOverrides();

    // The three documented selectors plus the two compounds. zcode's own
    // per-family defaults are all at or below their ceiling, so every one of
    // these is the available arm.
    try testing.expect(availableByDefault("opus"));
    try testing.expect(availableByDefault("sonnet"));
    try testing.expect(availableByDefault("haiku"));
    try testing.expect(availableByDefault("best"));
    try testing.expect(availableByDefault("opusplan"));
    try testing.expect(availableByDefault("sonnet[1m]"));

    // And on what the alias was PINNED to, not on the alias text: an operator
    // who points `sonnet` at a gateway deployment id gets the gateway answer.
    try env.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "bench-gateway-model-v1");
    try testing.expect(!availableByDefault("sonnet"));
    try env.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "claude-sonnet-4-5-20250929");
    try testing.expect(availableByDefault("sonnet"));
}

test "task_tool_models: recognise reports the family and the version it read" {
    const sonnet = recognise("claude-sonnet-4-5-20250929").?;
    try testing.expectEqual(Family.sonnet, sonnet.family);
    try testing.expectEqual(@as(u32, 4), sonnet.major);
    try testing.expectEqual(@as(u32, 5), sonnet.minor);

    // An omitted minor reads as .0, not as "unknown".
    const sonnet4 = recognise("claude-sonnet-4-20250514").?;
    try testing.expectEqual(@as(u32, 4), sonnet4.major);
    try testing.expectEqual(@as(u32, 0), sonnet4.minor);

    const legacy = recognise("claude-3-5-haiku-20241022").?;
    try testing.expectEqual(Family.haiku, legacy.family);
    try testing.expectEqual(@as(u32, 3), legacy.major);
    try testing.expectEqual(@as(u32, 5), legacy.minor);
}

test "task_tool_models: CLAUDE_CODE_ENABLE_TODO_TOOLS is a truthy-only opt-in" {
    env.clearOverrides();
    defer env.clearOverrides();
    try testing.expect(!forcedOnByEnv());
    try env.setOverride(ENABLE_TODO_TOOLS_ENV, "1");
    try testing.expect(forcedOnByEnv());
    try env.setOverride(ENABLE_TODO_TOOLS_ENV, "true");
    try testing.expect(forcedOnByEnv());
    try env.setOverride(ENABLE_TODO_TOOLS_ENV, "0");
    try testing.expect(!forcedOnByEnv());
    try env.setOverride(ENABLE_TODO_TOOLS_ENV, "");
    try testing.expect(!forcedOnByEnv());
}
