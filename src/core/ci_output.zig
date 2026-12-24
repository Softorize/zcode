const std = @import("std");
const std_io = @import("std_io.zig");

pub const ToolCall = struct {
    name: []const u8,
    args: []const u8,
    risk: []const u8,
    approval_state: []const u8,
    executed: bool,
    duration_ms: i64,
    output: []const u8,
};

pub fn encodeExecJson(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    provider: []const u8,
    model: []const u8,
    rounds: usize,
    compaction_applied: bool,
    strict_violation: bool,
    /// cli-headless-01: true when the turn ended in a failure rather than an
    /// answer (hard provider error, max-turns, max-budget, abort). Without
    /// it this blob had no error channel at all, so `exec --json` reported a
    /// "Model error: MissingApiKey ..." string as an ordinary `response` and
    /// a consumer had no field to branch on.
    is_error: bool,
    /// The machine-readable reason the turn ended (`TurnResult.terminal_reason`
    /// as a tag name): "completed", "api_error", "max_turns", ...
    terminal_reason: []const u8,
    response: []const u8,
    tool_calls: []const ToolCall,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("{f}", .{std.json.fmt(.{
        .session_id = session_id,
        .provider = provider,
        .model = model,
        .rounds = rounds,
        .compaction_applied = compaction_applied,
        .strict_violation = strict_violation,
        .is_error = is_error,
        .terminal_reason = terminal_reason,
        .response = response,
        .tool_calls = tool_calls,
    }, .{})});
    try out.append('\n');
    return out.toOwnedSlice();
}

const testing = std.testing;

test "encode exec json contract keys" {
    const allocator = testing.allocator;
    const payload = try encodeExecJson(
        allocator,
        "s1",
        "mock",
        "mock-agent",
        1,
        false,
        false,
        false,
        "completed",
        "ok",
        &[_]ToolCall{
            .{
                .name = "git_status",
                .args = "",
                .risk = "LOW",
                .approval_state = "auto_approved",
                .executed = true,
                .duration_ms = 3,
                .output = "clean",
            },
        },
    );
    defer allocator.free(payload);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();

    try testing.expect(parsed.value == .object);
    try testing.expect(parsed.value.object.get("session_id") != null);
    try testing.expect(parsed.value.object.get("provider") != null);
    try testing.expect(parsed.value.object.get("model") != null);
    try testing.expect(parsed.value.object.get("rounds") != null);
    try testing.expect(parsed.value.object.get("compaction_applied") != null);
    try testing.expect(parsed.value.object.get("response") != null);
    try testing.expect(parsed.value.object.get("tool_calls") != null);
    // cli-headless-01: the error channel a `exec --json` consumer branches on.
    try testing.expectEqual(false, parsed.value.object.get("is_error").?.bool);
    try testing.expectEqualStrings("completed", parsed.value.object.get("terminal_reason").?.string);
}

test "cli-headless-01: exec json carries is_error/terminal_reason for a failed turn" {
    const allocator = testing.allocator;
    const payload = try encodeExecJson(
        allocator,
        "s1",
        "anthropic",
        "claude-x",
        0,
        false,
        false,
        true,
        "api_error",
        "Model error: MissingApiKey (provider=anthropic, model=claude-x)",
        &[_]ToolCall{},
    );
    defer allocator.free(payload);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    try testing.expectEqual(true, parsed.value.object.get("is_error").?.bool);
    try testing.expectEqualStrings("api_error", parsed.value.object.get("terminal_reason").?.string);
}
