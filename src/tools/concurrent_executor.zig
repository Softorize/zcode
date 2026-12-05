const std = @import("std");
const clock = @import("../core/clock.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_registry = @import("registry.zig");
const tool_schemas = @import("tool_schemas.zig");
const mcp_client = @import("../mcp/client.zig");

/// Maximum number of concurrent threads for parallel tool execution.
const MAX_CONCURRENT_THREADS: usize = 6;

/// Context passed to each tool execution thread.
const ThreadContext = struct {
    name: []const u8,
    args: []const u8,
    cwd: []const u8,
    sandbox_profile: []const u8,
    mcp: ?*mcp_client.Client,
    /// Which tool names `ToolSearch` may disclose (see
    /// `tool_dispatch.ToolVisibilityFilter`). `ToolSearch` is read-only, so it
    /// is parallel-eligible and reaches dispatch through this path too --
    /// without the filter here, emitting it beside any second read-only call
    /// was a way around the session's tool set. Read-only on the worker
    /// threads; the main thread owns the value it points at.
    tool_visibility: ?tool_dispatch.ToolVisibilityFilter = null,
    /// bench-r15: where a `ToolSearch` on this thread records the schema it
    /// disclosed, so the promotion into the next request's `tools` array
    /// happens on this path too. `ToolSearch` is parallel-eligible, so
    /// without it a disclosure made beside a second read-only call was
    /// silently dropped and the tool stayed uncallable. The set guards itself
    /// with a mutex; the main thread owns it.
    disclosed_tools: ?*tool_schemas.DisclosedToolSet = null,
    arena: std.heap.ArenaAllocator,
    // Results (written by thread, read after join)
    output: ?[]u8 = null,
    err_msg: ?[]u8 = null,
    duration_ms: i64 = 0,
    /// False when an execution gate refused the call, so the synthetic block
    /// text is the output rather than a real tool result. The caller needs the
    /// distinction for the trace's `executed` flag and the audit exit status.
    executed: bool = false,
};

/// Result of a concurrent tool batch execution.
pub const BatchResult = struct {
    outputs: []ToolOutput,

    pub const ToolOutput = struct {
        name: []const u8,
        args: []const u8,
        output: []u8,
        duration_ms: i64,
        success: bool,
        /// True only when dispatch actually ran. An execution-gate block or a
        /// dispatch error leaves this false.
        executed: bool,
    };

    pub fn deinit(self: *BatchResult, allocator: std.mem.Allocator) void {
        for (self.outputs) |o| {
            allocator.free(o.output);
        }
        allocator.free(self.outputs);
    }
};

/// Execute multiple read-only tool calls in parallel using a rolling
/// thread pool. Each task gets its own ArenaAllocator to avoid contention,
/// and the pool keeps up to MAX_CONCURRENT_THREADS tasks in flight at any
/// time. A slow task does NOT block the next wave: as soon as any pool
/// worker becomes free it picks up the next queued job.
///
/// AUTHORIZATION CONTRACT: this function authorizes nothing. Every call in
/// `calls` must already have been approved by `agent_tools.executeToolCall` in
/// `decide_only` mode on the main thread -- approval prompts talk to the
/// terminal and hooks fork processes, so they cannot run here.
pub fn executeParallel(
    allocator: std.mem.Allocator,
    calls: []const ToolCall,
    cwd: []const u8,
    sandbox_profile: []const u8,
    mcp: ?*mcp_client.Client,
    tool_visibility: ?tool_dispatch.ToolVisibilityFilter,
    disclosed_tools: ?*tool_schemas.DisclosedToolSet,
) !BatchResult {
    if (calls.len == 0) {
        return .{ .outputs = try allocator.alloc(BatchResult.ToolOutput, 0) };
    }

    // Cap parallelism at both the call count and the configured maximum.
    const thread_count = @min(calls.len, MAX_CONCURRENT_THREADS);

    // Per-call contexts with their own arena allocators.
    var contexts = try allocator.alloc(ThreadContext, calls.len);
    defer allocator.free(contexts);

    for (calls, 0..) |call, i| {
        contexts[i] = .{
            .name = call.name,
            .args = call.args,
            .cwd = cwd,
            .sandbox_profile = sandbox_profile,
            .mcp = mcp,
            .tool_visibility = tool_visibility,
            .disclosed_tools = disclosed_tools,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }
    defer for (contexts) |*ctx| ctx.arena.deinit();

    // Stage 5g (Zig 0.16): drive each call on its own std.Thread, capped at
    // MAX_CONCURRENT_THREADS by waiting in chunks. We dropped std.Thread.Pool
    // because Zig 0.16 retired Pool/WaitGroup; spawning per call avoids
    // re-introducing pool state and keeps cleanup linear.
    var threads = try allocator.alloc(?std.Thread, calls.len);
    defer allocator.free(threads);
    @memset(threads, null);

    var batch_start: usize = 0;
    while (batch_start < contexts.len) {
        const batch_end = @min(batch_start + thread_count, contexts.len);
        var k: usize = batch_start;
        while (k < batch_end) : (k += 1) {
            threads[k] = std.Thread.spawn(.{}, executeToolThread, .{&contexts[k]}) catch null;
            if (threads[k] == null) executeToolThread(&contexts[k]);
        }
        var j: usize = batch_start;
        while (j < batch_end) : (j += 1) {
            if (threads[j]) |t| t.join();
        }
        batch_start = batch_end;
    }

    // Collect results after all workers have finished.
    var outputs = try allocator.alloc(BatchResult.ToolOutput, calls.len);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) allocator.free(outputs[i].output);
        allocator.free(outputs);
    }
    for (contexts, 0..) |ctx, i| {
        const output_text = if (ctx.output) |o|
            try allocator.dupe(u8, o)
        else if (ctx.err_msg) |e|
            try allocator.dupe(u8, e)
        else
            try allocator.dupe(u8, "tool returned no output");

        outputs[i] = .{
            .name = calls[i].name,
            .args = calls[i].args,
            .output = output_text,
            .duration_ms = ctx.duration_ms,
            .success = ctx.output != null,
            .executed = ctx.executed,
        };
        filled = i + 1;
    }

    return .{ .outputs = outputs };
}

fn executeToolThread(ctx: *ThreadContext) void {
    // Use millisecond-resolution timing. The previous version used
    // clock.nowSeconds() which returns whole seconds, so every sub-second
    // tool reported duration_ms == 0 and anything crossing a second boundary
    // jumped to 1000, making the "concurrent execution is faster" telemetry
    // meaningless.
    const start = clock.nowMillis();
    const thread_allocator = ctx.arena.allocator();

    const req = tool_dispatch.ToolExecutionRequest{
        .name = ctx.name,
        .args = ctx.args,
        .cwd = ctx.cwd,
        .sandbox_profile = ctx.sandbox_profile,
        .tool_visibility = ctx.tool_visibility,
        .disclosed_tools = ctx.disclosed_tools,
    };

    // The dispatch-adjacent execution gates (empty-workspace guard, shell
    // command validation) run here too, so a batched call goes through exactly
    // the gates a sequential one does. Everything upstream of these -- policy,
    // sandbox, permission rules, approval, hooks -- was already evaluated on
    // the main thread in `decide_only` mode; this thread only runs a call that
    // was explicitly approved.
    const gated = tool_registry.applyExecutionGates(thread_allocator, req) catch |err| {
        ctx.err_msg = std.fmt.allocPrint(thread_allocator, "tool error: {s}", .{@errorName(err)}) catch null;
        ctx.duration_ms = @intCast(@max(@as(i64, 0), clock.nowMillis() - start));
        return;
    };
    if (gated) |blocked| {
        ctx.output = blocked;
        ctx.duration_ms = @intCast(@max(@as(i64, 0), clock.nowMillis() - start));
        return;
    }

    const result = tool_dispatch.dispatch(thread_allocator, ctx.mcp, req) catch |err| {
        ctx.err_msg = std.fmt.allocPrint(thread_allocator, "tool error: {s}", .{@errorName(err)}) catch null;
        ctx.duration_ms = @intCast(@max(@as(i64, 0), clock.nowMillis() - start));
        return;
    };

    ctx.output = result;
    ctx.executed = true;
    ctx.duration_ms = @intCast(@max(@as(i64, 0), clock.nowMillis() - start));
}

pub const ToolCall = struct {
    name: []const u8,
    args: []const u8,
};

// --- Tests ---

const testing = std.testing;

test "executeParallel handles empty call list" {
    var result = try executeParallel(testing.allocator, &.{}, ".", "danger-full-access", null, null, null);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), result.outputs.len);
}

test "executeParallel applies the dispatch-adjacent execution gates" {
    // The batched path used to call tool_dispatch directly, so the gates the
    // sequential path runs just before dispatch (empty-workspace guard, shell
    // command validation) were skipped for every batched call. An empty
    // workspace is the cheapest observable one: Read is refused there, and the
    // refusal must be reported as NOT executed so the caller's trace and audit
    // record say so.
    const test_helpers = @import("../core/test_helpers.zig");
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const calls = [_]ToolCall{
        .{ .name = "Read", .args = "path=nothing.txt" },
        .{ .name = "Grep", .args = "pattern=x" },
    };
    var result = try executeParallel(alloc, &calls, cwd, "danger-full-access", null, null, null);
    defer result.deinit(alloc);

    try testing.expectEqual(@as(usize, 2), result.outputs.len);
    for (result.outputs) |o| {
        try testing.expect(!o.executed);
        try testing.expect(std.mem.indexOf(u8, o.output, "[BLOCKED]") != null);
    }
}

test "bench-r9: a batched ToolSearch honours the session's tool set" {
    // `ToolSearch` is read-only, so it is parallel-eligible: emitted beside a
    // second read-only call it runs HERE, not through the sequential gate. The
    // visibility filter has to travel with it, or that is a way around the
    // tool set -- the schema of a tool `--disallowedTools`/`permissions.deny`
    // removed comes back from the batch.
    const test_helpers = @import("../core/test_helpers.zig");
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const Hidden = struct {
        fn allows(_: *const anyopaque, name: []const u8) bool {
            return !std.mem.eql(u8, name, "WebFetch");
        }
    };
    const anchor: u8 = 0;
    const filter = tool_dispatch.ToolVisibilityFilter{
        .ctx = @ptrCast(&anchor),
        .allows_fn = Hidden.allows,
    };

    const calls = [_]ToolCall{
        .{ .name = "ToolSearch", .args = "\"query\":\"select:WebFetch,Grep\"" },
        .{ .name = "ToolSearch", .args = "\"query\":\"WebFetch\"" },
    };
    var result = try executeParallel(alloc, &calls, cwd, "danger-full-access", null, filter, null);
    defer result.deinit(alloc);

    try testing.expectEqual(@as(usize, 2), result.outputs.len);
    for (result.outputs) |o| {
        try testing.expect(std.mem.indexOf(u8, o.output, "\"name\":\"WebFetch\"") == null);
    }
    // The tools the session DOES have still come back, so the filter is not
    // just emptying the pool.
    try testing.expect(std.mem.indexOf(u8, result.outputs[0].output, "\"name\":\"Grep\"") != null);
}
