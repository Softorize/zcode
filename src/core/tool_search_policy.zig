//! MCP tool-search policy: whether a connected server's tool is advertised
//! upfront or deferred behind `ToolSearch`, and how long a description or a
//! server-instructions block may be before it is cut.
//!
//! Pure except for the three environment reads, which go through
//! `core/env.zig` so tests can install overrides. Nothing here connects to a
//! server or allocates.
//!
//! Documented behaviour (code.claude.com/docs/en/mcp, "Scale with MCP tool
//! search"):
//!
//!   * "Tool search keeps MCP context usage low by deferring tool definitions
//!     until Claude needs them. Only tool names and server instructions load
//!     at session start."
//!   * "Tool search is enabled by default: MCP tools are deferred and
//!     discovered on demand."
//!   * The `ENABLE_TOOL_SEARCH` table: (unset) and `true` defer every MCP
//!     tool; `false` loads them all upfront with no deferral; `auto` is
//!     "threshold mode -- tools that would otherwise be deferred load upfront
//!     while their definitions total under 10% of the context window", and
//!     `auto:N` is the same with a custom percentage, `N` in 0-100.
//!   * "Setting `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS` keeps tool search
//!     off. You can't override it by setting `ENABLE_TOOL_SEARCH` yourself."
//!   * `alwaysLoad: true` on a server: "The server's tools then load into
//!     context regardless of the `ENABLE_TOOL_SEARCH` setting."
//!   * `alwaysLoad: false` on a server: "To keep all of a server's tools
//!     behind tool search ... That includes tools that the server's author
//!     has marked to load upfront."
//!   * A tool's own `_meta["anthropic/alwaysLoad"]`: `true` means "the tool
//!     loads upfront"; `false` means "the tool stays deferred when their
//!     configuration sets `alwaysLoad: true` ... On other servers the tool
//!     loads upfront" -- and "if you leave `alwaysLoad` out, those marked
//!     tools load upfront".
//!   * The description limits: "Server instructions, and the description of a
//!     tool that loads upfront: 4,096 characters" and "the description of a
//!     tool that Claude loads through tool search: 16,384 characters", both
//!     replaced by `CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH` when it is set
//!     ("Claude Code uses that number for both limits").

const std = @import("std");
const env_mod = @import("env.zig");
const token_count = @import("token_count.zig");

/// `ENABLE_TOOL_SEARCH`. Had no reader at all before this module existed.
pub const ENABLE_TOOL_SEARCH_ENV = "ENABLE_TOOL_SEARCH";

/// `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS` keeps tool search off and
/// `ENABLE_TOOL_SEARCH` cannot override it.
pub const DISABLE_EXPERIMENTAL_BETAS_ENV = "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS";

/// `CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH`: one number that replaces BOTH
/// documented description limits.
pub const MAX_MCP_DESCRIPTION_LENGTH_ENV = "CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH";

/// "Server instructions, and the description of a tool that loads upfront:
/// 4,096 characters."
pub const DEFAULT_UPFRONT_DESC_LIMIT: usize = 4096;

/// "The description of a tool that Claude loads through tool search: 16,384
/// characters."
pub const DEFAULT_DEFERRED_DESC_LIMIT: usize = 16384;

/// The `auto` mode's default threshold, as a percentage of the context
/// window: "load upfront while their definitions total under 10% of the
/// context window".
pub const DEFAULT_AUTO_PERCENT: u8 = 10;

/// What `ENABLE_TOOL_SEARCH` asked for.
pub const Mode = union(enum) {
    /// Tool search on: every MCP tool that is not exempted is deferred.
    /// This is the documented default, for both (unset) and `true`.
    deferred,
    /// `false`: "All MCP tools loaded upfront, no deferral."
    upfront,
    /// `auto` / `auto:N`: threshold mode, `N` percent of the context window.
    auto: u8,

    pub fn eql(self: Mode, other: Mode) bool {
        return switch (self) {
            .deferred => other == .deferred,
            .upfront => other == .upfront,
            .auto => |p| switch (other) {
                .auto => |q| p == q,
                else => false,
            },
        };
    }
};

/// Parse one `ENABLE_TOOL_SEARCH` value. `null` (unset) and an unrecognised
/// value both mean the documented default, `.deferred`: a typo must not
/// silently turn a context-saving default off.
pub fn parseMode(raw: ?[]const u8) Mode {
    const value = std.mem.trim(u8, raw orelse return .deferred, " \t\r\n");
    if (value.len == 0) return .deferred;
    if (env_mod.isDefinedFalsy(value)) return .upfront;
    if (env_mod.isTruthy(value)) return .deferred;
    if (std.ascii.eqlIgnoreCase(value, "auto")) return .{ .auto = DEFAULT_AUTO_PERCENT };
    if (value.len > "auto:".len and std.ascii.startsWithIgnoreCase(value, "auto:")) {
        const digits = std.mem.trim(u8, value["auto:".len..], " \t");
        const percent = std.fmt.parseInt(u8, digits, 10) catch return .{ .auto = DEFAULT_AUTO_PERCENT };
        // "where `N` is 0-100": a value outside the range is not a threshold,
        // so it falls back to the documented 10% rather than being clamped
        // into a number the operator never asked for.
        if (percent > 100) return .{ .auto = DEFAULT_AUTO_PERCENT };
        return .{ .auto = percent };
    }
    return .deferred;
}

/// The session's mode, read from the environment. `CLAUDE_CODE_DISABLE_`
/// `EXPERIMENTAL_BETAS` wins outright: "You can't override it by setting
/// `ENABLE_TOOL_SEARCH` yourself."
pub fn modeFromEnv() Mode {
    if (env_mod.isEnvTruthy(DISABLE_EXPERIMENTAL_BETAS_ENV)) return .upfront;
    return parseMode(env_mod.getenv(ENABLE_TOOL_SEARCH_ENV));
}

/// How one server was configured, as far as deferral is concerned.
pub const ServerPolicy = struct {
    /// The server entry's `alwaysLoad`. `null` is "the field is absent".
    always_load: ?bool = null,
    /// True for a server this invocation supplied inline -- `--mcp-config`,
    /// an Agent SDK application, or a plugin. The per-tool `alwaysLoad:
    /// false` marking is only honoured on those ("This applies when your
    /// server is passed with `--mcp-config`, supplied by an Agent SDK
    /// application, or provided by a plugin").
    inline_config: bool = false,
};

/// Whether `auto` mode's threshold has been crossed, given the total
/// estimated token weight of the definitions that would otherwise be
/// deferred. `context_window_tokens == 0` means the window is unknown; the
/// documented default (tool search on) then applies, since guessing "under
/// the threshold" would silently load every MCP tool upfront.
pub fn autoThresholdCrossed(
    definition_tokens: usize,
    context_window_tokens: usize,
    percent: u8,
) bool {
    if (context_window_tokens == 0) return true;
    // "load upfront while their definitions total under 10% of the context
    // window. At 10% or more, tool search turns on" -- so the comparison is
    // >=, and a 0% threshold defers everything.
    //
    // Saturating multiplication: a caller that could not measure the
    // candidates passes a very large token count to mean "assume the
    // threshold is crossed", and `*%`/`*` on that would wrap or panic.
    const weighted = std.math.mul(usize, definition_tokens, 100) catch return true;
    const budget = std.math.mul(usize, context_window_tokens, @as(usize, percent)) catch
        return false;
    return weighted >= budget;
}

/// The estimated token weight one advertised tool definition would cost: its
/// name, its description and its input schema. Used for the `auto` threshold
/// only, where the docs speak of what the "definitions total".
pub fn definitionTokens(name: []const u8, description: []const u8, input_schema: []const u8) usize {
    return token_count.estimateTextTokens(name) +
        token_count.estimateTextTokens(description) +
        token_count.estimateTextTokens(input_schema);
}

/// One session's resolved deferral policy for MCP tools. Built once per tool
/// round: `auto_crossed` is a whole-session answer (it depends on the total
/// weight of every candidate), so it cannot be decided per tool.
pub const Plan = struct {
    mode: Mode = .deferred,
    /// In `auto` mode, whether the candidates' definitions reached the
    /// threshold. Meaningless (and ignored) in the other two modes.
    auto_crossed: bool = true,

    /// The plan a session with no tool search at all uses.
    pub const upfront_only: Plan = .{ .mode = .upfront, .auto_crossed = false };

    pub fn fromMode(mode: Mode, definition_tokens: usize, context_window_tokens: usize) Plan {
        return .{
            .mode = mode,
            .auto_crossed = switch (mode) {
                .auto => |percent| autoThresholdCrossed(definition_tokens, context_window_tokens, percent),
                else => true,
            },
        };
    }

    /// Whether one tool of one server is deferred behind `ToolSearch`.
    ///
    /// The order matters and is the documented one:
    ///
    ///   1. A server configured `alwaysLoad: false` keeps ALL of its tools
    ///      behind tool search, "including tools that the server's author has
    ///      marked to load upfront", and regardless of the mode.
    ///   2. A server configured `alwaysLoad: true` loads its tools upfront
    ///      "regardless of the `ENABLE_TOOL_SEARCH` setting" -- except a tool
    ///      the author marked `alwaysLoad: false`, on an inline-configured
    ///      server, which "stays deferred".
    ///   3. With the server field absent, an author-marked `alwaysLoad: true`
    ///      loads that tool upfront: "if you leave `alwaysLoad` out, those
    ///      marked tools load upfront".
    ///   4. Otherwise the session mode decides.
    pub fn shouldDefer(self: Plan, server: ServerPolicy, tool_always_load: ?bool) bool {
        if (server.always_load) |always| {
            if (!always) return true;
            if (tool_always_load == false and server.inline_config) return true;
            return false;
        }
        if (tool_always_load == true) return false;
        return switch (self.mode) {
            .upfront => false,
            .deferred => true,
            .auto => self.auto_crossed,
        };
    }
};

/// The documented limit for one description, honouring
/// `CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH`: "Claude Code uses that number
/// for both limits." A non-numeric or zero value is not a limit, so the
/// defaults stay -- an operator typo must not erase every description.
pub fn descriptionLimitFor(deferred: bool) usize {
    if (maxDescriptionLengthOverride()) |limit| return limit;
    return if (deferred) DEFAULT_DEFERRED_DESC_LIMIT else DEFAULT_UPFRONT_DESC_LIMIT;
}

/// The limit for a server's `initialize` instructions block. The docs list it
/// with the upfront-tool description limit ("Server instructions, and the
/// description of a tool that loads upfront: 4,096 characters"), so it never
/// takes the longer tool-search limit.
pub fn instructionsLimit() usize {
    if (maxDescriptionLengthOverride()) |limit| return limit;
    return DEFAULT_UPFRONT_DESC_LIMIT;
}

/// The parsed `CLAUDE_CODE_MAX_MCP_DESCRIPTION_LENGTH`, or null when it is
/// unset or unusable.
pub fn maxDescriptionLengthOverride() ?usize {
    const raw = env_mod.getenv(MAX_MCP_DESCRIPTION_LENGTH_ENV) orelse return null;
    return parseMaxDescriptionLength(raw);
}

/// Pure half of `maxDescriptionLengthOverride`, so the parse is testable
/// without touching the environment.
pub fn parseMaxDescriptionLength(raw: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const n = std.fmt.parseInt(usize, trimmed, 10) catch return null;
    if (n == 0) return null;
    return n;
}

/// Back off `n` to the start of a UTF-8 code point so a cut never splits a
/// rune. Mirrors `core/mcp_output_limits`'s own helper; duplicated rather
/// than cross-imported so this module stays dependency-light.
fn utf8SafeLen(bytes: []const u8, n: usize) usize {
    var i = @min(n, bytes.len);
    while (i > 0 and (bytes[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

/// The part of `text` that survives a `limit`-character cut: "Claude Code
/// cuts a tool description or server instructions that run past these
/// default limits, and Claude sees only the text before the cut." Returns a
/// sub-slice of `text` -- no allocation, so a renderer can apply the cut
/// without owning a copy. A `limit` of 0 means "no limit" (nothing configured
/// it), not "cut everything".
pub fn cutToLimit(text: []const u8, limit: usize) []const u8 {
    if (limit == 0 or text.len <= limit) return text;
    return text[0..utf8SafeLen(text, limit)];
}

const testing = std.testing;

test "tool search: cutToLimit keeps the head and never splits a rune" {
    try testing.expectEqualStrings("abc", cutToLimit("abc", 10));
    try testing.expectEqualStrings("abc", cutToLimit("abcdef", 3));
    try testing.expectEqualStrings("abcdef", cutToLimit("abcdef", 0));
    // "éé" is four bytes; a three-byte cut must back off to two.
    try testing.expectEqualStrings("\xc3\xa9", cutToLimit("\xc3\xa9\xc3\xa9", 3));
    try testing.expect(std.unicode.utf8ValidateSlice(cutToLimit("\xc3\xa9\xc3\xa9", 3)));
}

test "tool search: the documented ENABLE_TOOL_SEARCH grammar" {
    // (unset) and `true` both defer.
    try testing.expect(parseMode(null).eql(.deferred));
    try testing.expect(parseMode("").eql(.deferred));
    try testing.expect(parseMode("true").eql(.deferred));
    try testing.expect(parseMode("1").eql(.deferred));
    // `false` loads everything upfront.
    try testing.expect(parseMode("false").eql(.upfront));
    try testing.expect(parseMode("0").eql(.upfront));
    try testing.expect(parseMode("off").eql(.upfront));
    // `auto` and `auto:N`.
    try testing.expect(parseMode("auto").eql(.{ .auto = 10 }));
    try testing.expect(parseMode("auto:5").eql(.{ .auto = 5 }));
    try testing.expect(parseMode("AUTO:0").eql(.{ .auto = 0 }));
    try testing.expect(parseMode("auto:100").eql(.{ .auto = 100 }));
    // Out of range or unparseable falls back to the documented 10%.
    try testing.expect(parseMode("auto:101").eql(.{ .auto = 10 }));
    try testing.expect(parseMode("auto:x").eql(.{ .auto = 10 }));
    // An unrecognised value must not turn the default off.
    try testing.expect(parseMode("yes-please").eql(.deferred));
}

test "tool search: CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS keeps tool search off" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    try env_mod.setOverride(ENABLE_TOOL_SEARCH_ENV, "true");
    try testing.expect(modeFromEnv().eql(.deferred));

    try env_mod.setOverride(DISABLE_EXPERIMENTAL_BETAS_ENV, "1");
    try testing.expect(modeFromEnv().eql(.upfront));
}

test "tool search: the default plan defers an ordinary server's tool" {
    const plan = Plan.fromMode(.deferred, 0, 200_000);
    try testing.expect(plan.shouldDefer(.{}, null));
    // ENABLE_TOOL_SEARCH=false loads it upfront instead.
    try testing.expect(!Plan.upfront_only.shouldDefer(.{}, null));
}

test "tool search: alwaysLoad on the server entry outranks the mode" {
    const deferring = Plan.fromMode(.deferred, 0, 200_000);
    // `alwaysLoad: true` exempts the server "regardless of the
    // ENABLE_TOOL_SEARCH setting".
    try testing.expect(!deferring.shouldDefer(.{ .always_load = true }, null));
    // `alwaysLoad: false` keeps every tool behind tool search, including one
    // the author marked to load upfront -- and even with tool search off.
    try testing.expect(deferring.shouldDefer(.{ .always_load = false }, true));
    try testing.expect(Plan.upfront_only.shouldDefer(.{ .always_load = false }, true));
}

test "tool search: a tool's own anthropic/alwaysLoad marking" {
    const deferring = Plan.fromMode(.deferred, 0, 200_000);
    // "If you leave alwaysLoad out, those marked tools load upfront."
    try testing.expect(!deferring.shouldDefer(.{}, true));
    // A tool marked `false` stays deferred when the configuration says
    // `alwaysLoad: true` AND the server was supplied inline.
    try testing.expect(deferring.shouldDefer(
        .{ .always_load = true, .inline_config = true },
        false,
    ));
    // "On other servers the tool loads upfront."
    try testing.expect(!deferring.shouldDefer(
        .{ .always_load = true, .inline_config = false },
        false,
    ));
    // With no server-level setting a `false` marking adds nothing: the mode
    // already defers it.
    try testing.expect(deferring.shouldDefer(.{}, false));
    try testing.expect(!Plan.upfront_only.shouldDefer(.{}, false));
}

test "tool search: auto mode loads upfront under the threshold and defers at it" {
    // 10% of a 100,000-token window is 10,000 tokens.
    try testing.expect(!autoThresholdCrossed(9_999, 100_000, 10));
    try testing.expect(autoThresholdCrossed(10_000, 100_000, 10));
    try testing.expect(autoThresholdCrossed(10_001, 100_000, 10));
    // auto:5 halves it.
    try testing.expect(!autoThresholdCrossed(4_999, 100_000, 5));
    try testing.expect(autoThresholdCrossed(5_000, 100_000, 5));
    // auto:0 defers everything; auto:100 effectively never defers.
    try testing.expect(autoThresholdCrossed(0, 100_000, 0));
    try testing.expect(!autoThresholdCrossed(99_999, 100_000, 100));
    // An unknown context window keeps the documented default (deferred).
    try testing.expect(autoThresholdCrossed(1, 0, 10));
    // A caller that could not measure the candidates says so with a huge
    // token count: that must defer, not overflow.
    try testing.expect(autoThresholdCrossed(std.math.maxInt(usize), 200_000, 10));

    const light = Plan.fromMode(.{ .auto = 10 }, 9_999, 100_000);
    try testing.expect(!light.shouldDefer(.{}, null));
    const heavy = Plan.fromMode(.{ .auto = 10 }, 10_000, 100_000);
    try testing.expect(heavy.shouldDefer(.{}, null));
    // `alwaysLoad: true` still exempts the server in auto mode.
    try testing.expect(!heavy.shouldDefer(.{ .always_load = true }, null));
}

test "tool search: the two documented description limits and the env override" {
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    try testing.expectEqual(DEFAULT_UPFRONT_DESC_LIMIT, descriptionLimitFor(false));
    try testing.expectEqual(DEFAULT_DEFERRED_DESC_LIMIT, descriptionLimitFor(true));
    try testing.expectEqual(DEFAULT_UPFRONT_DESC_LIMIT, instructionsLimit());

    // "Claude Code uses that number for both limits."
    try env_mod.setOverride(MAX_MCP_DESCRIPTION_LENGTH_ENV, "8192");
    try testing.expectEqual(@as(usize, 8192), descriptionLimitFor(false));
    try testing.expectEqual(@as(usize, 8192), descriptionLimitFor(true));
    try testing.expectEqual(@as(usize, 8192), instructionsLimit());

    // A junk or zero value is not a limit: the defaults stay rather than
    // every description being erased.
    try env_mod.setOverride(MAX_MCP_DESCRIPTION_LENGTH_ENV, "banana");
    try testing.expectEqual(DEFAULT_UPFRONT_DESC_LIMIT, descriptionLimitFor(false));
    try env_mod.setOverride(MAX_MCP_DESCRIPTION_LENGTH_ENV, "0");
    try testing.expectEqual(DEFAULT_DEFERRED_DESC_LIMIT, descriptionLimitFor(true));
}

test "tool search: parseMaxDescriptionLength is pure" {
    try testing.expectEqual(@as(?usize, 200), parseMaxDescriptionLength("200"));
    try testing.expectEqual(@as(?usize, 200), parseMaxDescriptionLength("  200 \n"));
    try testing.expectEqual(@as(?usize, null), parseMaxDescriptionLength(""));
    try testing.expectEqual(@as(?usize, null), parseMaxDescriptionLength("0"));
    try testing.expectEqual(@as(?usize, null), parseMaxDescriptionLength("-5"));
    try testing.expectEqual(@as(?usize, null), parseMaxDescriptionLength("4k"));
}

test "tool search: definitionTokens counts name, description and schema" {
    const n = definitionTokens("mcp__bench__echo", "Echoes text.", "{\"type\":\"object\"}");
    try testing.expect(n > 0);
    try testing.expectEqual(
        token_count.estimateTextTokens("mcp__bench__echo") +
            token_count.estimateTextTokens("Echoes text.") +
            token_count.estimateTextTokens("{\"type\":\"object\"}"),
        n,
    );
}
