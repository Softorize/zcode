//! Operator configuration that applies to the NESTED agent loop only.
//!
//! Three documented knobs are scoped to a spawned subagent rather than to the
//! conversation that spawned it, and each one is wrong if it leaks into the
//! main loop:
//!
//!   - `CLAUDE_CODE_SUBAGENT_MODEL` -- "The default model for subagents ...
//!     that aren't assigned a model another way. Accepts an alias such as
//!     `haiku` or a full model name. Two sources take precedence over it: a
//!     model Claude passes when it spawns the agent, and a `model` field in
//!     the agent's definition, including `inherit`. ... Setting it to
//!     `inherit` is the same as leaving it unset."
//!   - `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH` -- "Number of subagent layers
//!     allowed below the main conversation (default: 3). At the default,
//!     subagents can spawn their own subagents, and a subagent at the third
//!     layer can't spawn further; set `1` to turn nesting off. ... Accepts a
//!     positive whole number in plain digits; anything else is ignored, so
//!     the limit can be adjusted but not removed."
//!   - `--append-subagent-system-prompt` / `-file` -- "Append custom text to
//!     the end of every subagent's system prompt, nested subagents included,
//!     apart from a forked subagent, which reuses the conversation's own
//!     prompt." That one arrives as a flag, so it lives on `Config`
//!     (`append_subagent_system_prompt`) and only the spawn site reads it;
//!     `joinSystemPrompt` below is the shared assembly rule.
//!
//! The parsing/arithmetic here is pure so the rules are unit-testable without
//! a process environment; the `*FromEnv` readers are the thin env layer.

const std = @import("std");
const env = @import("env.zig");

/// `CLAUDE_CODE_SUBAGENT_MODEL`: the fleet-wide default model for a subagent
/// that is not assigned one another way.
pub const MODEL_ENV: []const u8 = "CLAUDE_CODE_SUBAGENT_MODEL";

/// `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`: how many subagent layers may exist
/// below the main conversation.
pub const MAX_SPAWN_DEPTH_ENV: []const u8 = "CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH";

/// Documented default: "(default: 3). At the default, subagents can spawn
/// their own subagents, and a subagent at the third layer can't spawn
/// further."
pub const DEFAULT_MAX_SPAWN_DEPTH: u8 = 3;

/// Parse `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`.
///
/// "Accepts a positive whole number in plain digits; anything else is
/// ignored, so the limit can be adjusted but not removed." So: digits only
/// (no `2e3`/`64_000` leniency, unlike the token-count variables), and `0` is
/// not a positive number -- both return null, which every caller reads as
/// "the operator has no usable opinion, keep the default". A value past the
/// `u8` range saturates rather than being ignored: the operator asked for a
/// ceiling deeper than any real run reaches, and honouring that is closer to
/// their intent than silently reverting to 3.
pub fn parseMaxSpawnDepth(raw: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |c| {
        if (c < '0' or c > '9') return null;
    }
    const parsed = std.fmt.parseInt(u64, trimmed, 10) catch {
        // Only reachable for a digit string too long for u64, which is still
        // "a positive whole number in plain digits" -- saturate.
        return std.math.maxInt(u8);
    };
    if (parsed == 0) return null;
    if (parsed > std.math.maxInt(u8)) return std.math.maxInt(u8);
    return @intCast(parsed);
}

/// The effective ceiling on subagent nesting depth.
pub fn maxSpawnDepthFromEnv() u8 {
    const raw = env.getenv(MAX_SPAWN_DEPTH_ENV) orelse return DEFAULT_MAX_SPAWN_DEPTH;
    return parseMaxSpawnDepth(raw) orelse DEFAULT_MAX_SPAWN_DEPTH;
}

/// Would a child one layer below `parent_depth` be deeper than `max_depth`
/// allows? `parent_depth` is the spawning runtime's own depth (0 for the main
/// conversation), so the first subagent layer is depth 1 and `max_depth == 1`
/// permits exactly that one layer.
pub fn spawnExceedsDepth(parent_depth: u8, max_depth: u8) bool {
    return @as(u16, parent_depth) + 1 > @as(u16, max_depth);
}

/// `CLAUDE_CODE_SUBAGENT_MODEL`'s value, or null when the operator has no
/// opinion. Unset, blank and the literal `inherit` ("the same as leaving it
/// unset") all read as "no opinion". Borrows env storage like every other
/// `env.getenv` result.
pub fn defaultModelFromEnv() ?[]const u8 {
    const raw = env.getenv(MODEL_ENV) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) return null;
    return trimmed;
}

/// Assemble a subagent's session-level system prompt: the agent definition's
/// own prompt (empty for a general-purpose subagent) with the operator's
/// `--append-subagent-system-prompt` text at the end, per "Append custom text
/// to the end of every subagent's system prompt". Returns an owned slice;
/// returns a copy of `base` when there is nothing to append, so the caller
/// has one ownership rule either way.
pub fn joinSystemPrompt(
    allocator: std.mem.Allocator,
    base: []const u8,
    append: []const u8,
) ![]u8 {
    if (append.len == 0) return allocator.dupe(u8, base);
    if (base.len == 0) return allocator.dupe(u8, append);
    return std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ base, append });
}

const testing = std.testing;

test "parseMaxSpawnDepth takes positive plain digits and ignores everything else" {
    try testing.expectEqual(@as(?u8, 1), parseMaxSpawnDepth("1"));
    try testing.expectEqual(@as(?u8, 3), parseMaxSpawnDepth(" 3 "));
    try testing.expectEqual(@as(?u8, 12), parseMaxSpawnDepth("12"));
    // "anything else is ignored": no scientific notation, no separators, no
    // sign, no zero, no prose.
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("0"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("-1"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("2e3"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("1_0"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth("unlimited"));
    try testing.expectEqual(@as(?u8, null), parseMaxSpawnDepth(""));
    // Past u8: saturate, never silently fall back to the default.
    try testing.expectEqual(@as(?u8, 255), parseMaxSpawnDepth("9999"));
    try testing.expectEqual(@as(?u8, 255), parseMaxSpawnDepth("99999999999999999999999"));
}

test "spawnExceedsDepth draws the boundary at the layer, not the parent" {
    // Depth 1 turns nesting off: the main conversation may still spawn.
    try testing.expect(!spawnExceedsDepth(0, 1));
    try testing.expect(spawnExceedsDepth(1, 1));
    // The documented default: three layers, the third cannot spawn further.
    try testing.expect(!spawnExceedsDepth(0, 3));
    try testing.expect(!spawnExceedsDepth(1, 3));
    try testing.expect(!spawnExceedsDepth(2, 3));
    try testing.expect(spawnExceedsDepth(3, 3));
    // No overflow at the saturated ceiling.
    try testing.expect(!spawnExceedsDepth(254, 255));
    try testing.expect(spawnExceedsDepth(255, 255));
}

test "defaultModelFromEnv treats unset, blank and inherit alike" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride(MODEL_ENV, "");
    try testing.expectEqual(@as(?[]const u8, null), defaultModelFromEnv());
    try env.setOverride(MODEL_ENV, "inherit");
    try testing.expectEqual(@as(?[]const u8, null), defaultModelFromEnv());
    try env.setOverride(MODEL_ENV, "INHERIT");
    try testing.expectEqual(@as(?[]const u8, null), defaultModelFromEnv());
    try env.setOverride(MODEL_ENV, "  haiku ");
    try testing.expectEqualStrings("haiku", defaultModelFromEnv().?);
}

test "maxSpawnDepthFromEnv falls back to the documented default" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride(MAX_SPAWN_DEPTH_ENV, "1");
    try testing.expectEqual(@as(u8, 1), maxSpawnDepthFromEnv());
    try env.setOverride(MAX_SPAWN_DEPTH_ENV, "garbage");
    try testing.expectEqual(DEFAULT_MAX_SPAWN_DEPTH, maxSpawnDepthFromEnv());
    try env.setOverride(MAX_SPAWN_DEPTH_ENV, "0");
    try testing.expectEqual(DEFAULT_MAX_SPAWN_DEPTH, maxSpawnDepthFromEnv());
}

test "joinSystemPrompt appends at the end and copies either way" {
    const both = try joinSystemPrompt(testing.allocator, "agent prompt", "operator rule");
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("agent prompt\n\noperator rule", both);

    const only_append = try joinSystemPrompt(testing.allocator, "", "operator rule");
    defer testing.allocator.free(only_append);
    try testing.expectEqualStrings("operator rule", only_append);

    const only_base = try joinSystemPrompt(testing.allocator, "agent prompt", "");
    defer testing.allocator.free(only_base);
    try testing.expectEqualStrings("agent prompt", only_base);
}
