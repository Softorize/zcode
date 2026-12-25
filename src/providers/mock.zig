const std = @import("std");
const rt = @import("zcode_runtime");
const types = @import("../core/types.zig");
const common = @import("common.zig");
const std_io = @import("../core/std_io.zig");
const tokenizer = @import("../core/tokenizer.zig");

const MockAdapter = struct {
    scripted_responses: [][]u8,
    scripted_hash: u64,
};

const ScriptedResponseSet = struct {
    responses: [][]u8,
    hash: u64,
};

const ScriptedState = struct {
    lock: std.Io.Mutex = .init,
    last_hash: u64 = 0,
    next_index: usize = 0,
};

var scripted_state = ScriptedState{};

/// Test-only seam: the text of the `wire_messages` the mock was last asked to
/// answer, as one string with a `\n` between blocks, and how many requests it
/// has answered since the last `resetWireRecordForTest`.
///
/// Mock answers are scripted, so a test can prove what zcode SENDS only by
/// looking at the request. Nothing else could: `ZCODE_MOCK_RESPONSES` is a
/// fixed list, the adapter's return value is just text, and the one existing
/// request-shaped assertion (`usage_input_tokens`) is a token count. The
/// specific thing this was added for is a retry whose whole mechanism is "ask
/// again with something the first request did not carry" -- without a record
/// of the request, a retry that re-sent a byte-identical body passed every
/// test in the tree while being structurally incapable of a different answer.
///
/// A fixed buffer, so recording cannot fail or allocate on the adapter's path.
/// A request bigger than the buffer keeps its TAIL, not its head: the blocks a
/// round appends -- the mid-turn directives, the newly selected context, the
/// per-round guidance -- all sit at the end of the message list, which is the
/// half a test has anything to assert about. Dropping the tail instead would
/// make an over-long packet look exactly like a missing block.
const WireRecord = struct {
    var buf: [64 * 1024]u8 = undefined;
    var len: usize = 0;
    var requests: usize = 0;

    fn push(part: []const u8) void {
        if (part.len >= buf.len) {
            @memcpy(&buf, part[part.len - buf.len ..]);
            len = buf.len;
            return;
        }
        if (len + part.len > buf.len) {
            const drop = len + part.len - buf.len;
            std.mem.copyForwards(u8, buf[0 .. len - drop], buf[drop..len]);
            len -= drop;
        }
        @memcpy(buf[len..][0..part.len], part);
        len += part.len;
    }

    fn record(request: types.ModelRequest) void {
        requests += 1;
        len = 0;
        for (request.wire_messages) |message| {
            for (message.content) |block| {
                switch (block) {
                    .text => |t| {
                        push(t.text);
                        push("\n");
                    },
                    else => {},
                }
            }
        }
    }
};

/// Test-only seam: the SYSTEM PROMPT of the mock's most recent request.
///
/// `WireRecord` covers the message array and `ToolRecord` the tool block;
/// `ModelRequest.system_prompt` is the third part of a request and was in
/// neither, so nothing a test could reach proved what a turn's system prompt
/// carried. That is the only observable for the whole output-style axis -- a
/// selected style's body is rendered into the system policy and nowhere else
/// -- and it is the half that decides what a SPAWNED child's prompt says,
/// which no unit test on a scope helper can pin.
///
/// Recorded on its own buffer so no existing `lastWireTextForTest` assertion
/// changes meaning. Keeps the HEAD of an over-long prompt and reports the
/// truncation through `lastSystemPromptCompleteForTest`, so a test asserting
/// a marker is ABSENT can first require that it saw the whole thing.
const SystemRecord = struct {
    var buf: [128 * 1024]u8 = undefined;
    var len: usize = 0;
    var complete: bool = true;

    fn record(system_prompt: []const u8) void {
        const take = @min(system_prompt.len, buf.len);
        @memcpy(buf[0..take], system_prompt[0..take]);
        len = take;
        complete = take == system_prompt.len;
    }

    fn reset() void {
        len = 0;
        complete = true;
    }
};

/// The recorded system prompt of the mock's most recent request (see
/// `SystemRecord`).
pub fn lastSystemPromptForTest() []const u8 {
    return SystemRecord.buf[0..SystemRecord.len];
}

/// Whether `lastSystemPromptForTest` is the WHOLE system prompt of that
/// request rather than its head. An absence assertion is only sound when this
/// is true.
pub fn lastSystemPromptCompleteForTest() bool {
    return SystemRecord.complete;
}

/// Test-only seam: the ADVERTISED tool block of every request the mock has
/// answered since the last reset -- the `tool_schemas` array in the request
/// body -- recorded per request as `,Name,Name,`.
///
/// bench-r22 r2. `WireRecord` covers the message array, which is the other
/// half of a request; the tool block is not in it, and it is the half whose
/// byte-stability across the rounds of a turn decides whether the server's
/// prefix cache can be reused at all. A per-round restriction that quietly
/// dropped one schema was therefore invisible to every test in the tree.
///
/// Fixed buffers, like `WireRecord`: recording cannot fail or allocate on the
/// adapter's path. A turn with more rounds than `spans.len` stops recording
/// rather than wrapping, so an index that exists is always the request with
/// that number.
const ToolRecord = struct {
    const Span = struct { from: usize, to: usize };

    var buf: [16 * 1024]u8 = undefined;
    var len: usize = 0;
    var spans: [64]Span = undefined;
    var count: usize = 0;

    fn record(schemas: []const types.ToolSchema) void {
        if (count >= spans.len) return;
        const from = len;
        if (len < buf.len) {
            buf[len] = ',';
            len += 1;
        }
        for (schemas) |schema| {
            if (len + schema.name.len + 1 > buf.len) break;
            @memcpy(buf[len..][0..schema.name.len], schema.name);
            len += schema.name.len;
            buf[len] = ',';
            len += 1;
        }
        spans[count] = .{ .from = from, .to = len };
        count += 1;
    }

    fn reset() void {
        len = 0;
        count = 0;
    }
};

/// The advertised tool names of request `request_index` (0-based), as
/// `,Name,Name,`, or "" when the mock has not answered that many requests.
pub fn advertisedToolsForTest(request_index: usize) []const u8 {
    if (request_index >= ToolRecord.count) return "";
    const span = ToolRecord.spans[request_index];
    return ToolRecord.buf[span.from..span.to];
}

/// How many tool schemas request `request_index` advertised.
pub fn advertisedToolCountForTest(request_index: usize) usize {
    const names = advertisedToolsForTest(request_index);
    if (names.len == 0) return 0;
    return std.mem.count(u8, names, ",") - 1;
}

/// Whether request `request_index` advertised `name`.
pub fn advertisesToolForTest(request_index: usize, name: []const u8) bool {
    const names = advertisedToolsForTest(request_index);
    if (names.len == 0) return false;
    var needle_buf: [128]u8 = undefined;
    if (name.len + 2 > needle_buf.len) return false;
    needle_buf[0] = ',';
    @memcpy(needle_buf[1..][0..name.len], name);
    needle_buf[name.len + 1] = ',';
    return std.mem.indexOf(u8, names, needle_buf[0 .. name.len + 2]) != null;
}

/// The recorded text of the mock's most recent request (see `WireRecord`).
pub fn lastWireTextForTest() []const u8 {
    return WireRecord.buf[0..WireRecord.len];
}

/// How many requests the mock has answered since the last reset.
pub fn requestCountForTest() usize {
    return WireRecord.requests;
}

/// Drop the record. Tests call this before driving a turn, because the mock's
/// state is process-global across the test binary.
pub fn resetWireRecordForTest() void {
    WireRecord.len = 0;
    WireRecord.requests = 0;
    ToolRecord.reset();
    SystemRecord.reset();
}

pub fn create(allocator: std.mem.Allocator, cfg: types.ProviderConfig) !types.ProviderAdapter {
    _ = cfg;
    const adapter = try allocator.create(MockAdapter);
    const scripted = try loadScriptedResponses(allocator);
    adapter.* = .{
        .scripted_responses = scripted.responses,
        .scripted_hash = scripted.hash,
    };

    return .{
        .name = "mock",
        .ctx = adapter,
        .vtable = &vtable,
    };
}

const vtable = types.ProviderAdapter.VTable{
    .deinit = deinit,
    .listModels = listModels,
    .send = send,
    .stream = stream,
    .healthcheck = healthcheck,
    .stream_live = streamLive,
};

fn deinit(ctx: *anyopaque, allocator: std.mem.Allocator) void {
    const self: *MockAdapter = @ptrCast(@alignCast(ctx));
    for (self.scripted_responses) |response| allocator.free(response);
    allocator.free(self.scripted_responses);
    allocator.destroy(self);
}

fn listModels(ctx: *anyopaque, allocator: std.mem.Allocator) ![]types.ModelInfo {
    _ = ctx;
    const out = try allocator.alloc(types.ModelInfo, 1);
    out[0] = .{ .id = try allocator.dupe(u8, "mock-agent"), .provider = try allocator.dupe(u8, "mock"), .context_window = 32_000 };
    return out;
}

/// headless-sdk-missed-184: `ZCODE_MOCK_THINKING`, when set, becomes this
/// response's `reasoning_text`. Lets a real, CLI-observable end-to-end run
/// exercise the stream-json `thinking` content-block pipeline
/// (sdk/output.zig's `.thinking` block, agent_runtime.zig's
/// `thinkingForFinalText`) -- which, before this, could only be reached by
/// an isolated agent_runtime unit test with a hand-built history, since NO
/// provider adapter (mock included) had any way to inject mock thinking
/// text at all. Absent -> "" (unchanged default behavior for every existing
/// test/run that doesn't set it). Owned when non-empty, matching every
/// `ModelResponse.reasoning_text` producer's ownership contract (callers
/// `allocator.free` it when `.len > 0`).
fn mockReasoningText(allocator: std.mem.Allocator) []const u8 {
    return @import("../core/env.zig").getOwned(allocator, "ZCODE_MOCK_THINKING") catch "";
}

/// cli-headless-01: `ZCODE_MOCK_ERROR`, when it names one of the provider
/// error kinds `common.describeProviderError` recognises, makes this adapter
/// fail the call instead of answering it. Without it there is no way at all
/// to exercise a HARD provider failure end to end (every other adapter needs
/// a real endpoint or real credentials to fail in a realistic way), which is
/// exactly why the "a failed turn still reports success" bug could ship.
/// An unset or unrecognised value changes nothing.
fn injectedProviderError(allocator: std.mem.Allocator) ?anyerror {
    const name = @import("../core/env.zig").getOwned(allocator, "ZCODE_MOCK_ERROR") catch return null;
    defer allocator.free(name);
    const table = [_]struct { name: []const u8, err: anyerror }{
        .{ .name = "MissingApiKey", .err = error.MissingApiKey },
        .{ .name = "AuthenticationFailed", .err = error.AuthenticationFailed },
        .{ .name = "ConnectionRefused", .err = error.ConnectionRefused },
        .{ .name = "RateLimited", .err = error.RateLimited },
        .{ .name = "InsufficientBalance", .err = error.InsufficientBalance },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.err;
    }
    return null;
}

fn send(ctx: *anyopaque, allocator: std.mem.Allocator, request: types.ModelRequest) !types.ModelResponse {
    const self: *MockAdapter = @ptrCast(@alignCast(ctx));

    WireRecord.record(request);
    ToolRecord.record(request.tool_schemas);
    SystemRecord.record(request.system_prompt);

    if (injectedProviderError(allocator)) |err| return err;

    if (self.scripted_responses.len > 0) {
        const idx = nextScriptedResponseIndex(self.scripted_hash, self.scripted_responses.len);
        const response_text = self.scripted_responses[idx];
        return .{
            .raw = try allocator.dupe(u8, response_text),
            .text = try allocator.dupe(u8, response_text),
            .usage_input_tokens = tokenizer.estimateText("mock", request.model, request.prompt),
            .usage_output_tokens = tokenizer.estimateText("mock", request.model, response_text),
            .reasoning_text = mockReasoningText(allocator),
        };
    }

    if (@import("../core/env.zig").getOwned(allocator, "ZCODE_MOCK_RESPONSE")) |env_response| {
        return .{
            .raw = env_response,
            .text = try allocator.dupe(u8, env_response),
            .usage_input_tokens = tokenizer.estimateText("mock", request.model, request.prompt),
            .usage_output_tokens = tokenizer.estimateText("mock", request.model, env_response),
            .reasoning_text = mockReasoningText(allocator),
        };
    } else |_| {}

    const response_text = if (std.mem.indexOf(u8, request.prompt, "tool=git_status") != null)
        "{\"assistant\":\"Git status collected. No further tools needed.\",\"tool_calls\":[]}"
    else
        "{\"assistant\":\"Collecting git status before final answer.\",\"tool_calls\":[{\"name\":\"git_status\",\"args\":{}}]}";

    return .{
        .raw = try allocator.dupe(u8, response_text),
        .text = try allocator.dupe(u8, response_text),
        .usage_input_tokens = tokenizer.estimateText("mock", request.model, request.prompt),
        .usage_output_tokens = tokenizer.estimateText("mock", request.model, response_text),
        .reasoning_text = mockReasoningText(allocator),
    };
}

fn stream(ctx: *anyopaque, allocator: std.mem.Allocator, request: types.ModelRequest) ![]const u8 {
    const response = try send(ctx, allocator, request);
    allocator.free(response.raw);
    response.freeReasoning(allocator);
    return response.text;
}

/// cli-headless-07: the live-streaming variant. Emits the canned reply to
/// `chunk_cb` in two halves before returning it, so a chunk consumer (the
/// `--include-partial-messages` collector) sees real, ordered deltas whose
/// concatenation is exactly the response text. Without this the mock adapter
/// fell back to `stream`, which never calls the callback at all and left the
/// whole streaming path untestable without a live provider.
fn streamLive(
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
    request: types.ModelRequest,
    chunk_cb: ?common.StreamChunkCallback,
) ![]const u8 {
    const response = try send(ctx, allocator, request);
    defer allocator.free(response.raw);
    defer response.freeReasoning(allocator);

    // A streaming turn's reasoning does not travel in the return value -- the
    // vtable hands back `[]const u8` and nothing else -- so the agent loop
    // reads it back out of the raw frames the transport stashed
    // (`common.lastStreamRaw`, run through the same thinking extractors a
    // live Anthropic stream goes through). A `send`-only mock therefore made
    // `ZCODE_MOCK_THINKING` invisible on this path, and since a headless run
    // now streams like an interactive one, that meant no mock-driven test
    // could observe reasoning at all. Stash the frames a real provider would
    // have sent instead.
    //
    // Only when there IS reasoning: with no thinking to carry, an empty stash
    // is what tells the agent loop "this adapter never reached the curl
    // transport", and the canned reply is then read as plain text exactly as
    // before.
    if (response.reasoning_text.len > 0) {
        var frames = std_io.StringBuilder.init(allocator);
        defer frames.deinit();
        const w = frames.writer();
        try w.writeAll("data: {\"type\":\"content_block_delta\",\"index\":0," ++
            "\"delta\":{\"type\":\"thinking_delta\",\"thinking\":");
        try w.print("{f}", .{std.json.fmt(response.reasoning_text, .{})});
        try w.writeAll("}}\n\n");
        common.setLastStreamRawForTest(frames.items());
    }

    const text = response.text;
    if (chunk_cb) |cb| {
        if (text.len > 0) {
            const split = text.len / 2;
            if (split > 0) cb.emit(text[0..split]);
            cb.emit(text[split..]);
        }
    }
    return text;
}

fn healthcheck(ctx: *anyopaque, allocator: std.mem.Allocator) !void {
    const models = try listModels(ctx, allocator);
    defer freeModelInfos(allocator, models);
}

fn loadScriptedResponses(allocator: std.mem.Allocator) !ScriptedResponseSet {
    const env_responses = @import("../core/env.zig").getOwned(allocator, "ZCODE_MOCK_RESPONSES") catch {
        return .{
            .responses = try allocator.alloc([]u8, 0),
            .hash = 0,
        };
    };
    defer allocator.free(env_responses);

    return .{
        .responses = try parseScriptedResponses(allocator, env_responses),
        .hash = std.hash.Wyhash.hash(0, env_responses),
    };
}

fn nextScriptedResponseIndex(script_hash: u64, response_count: usize) usize {
    scripted_state.lock.lockUncancelable(rt.io);
    defer scripted_state.lock.unlock(rt.io);

    if (scripted_state.last_hash != script_hash) {
        scripted_state.last_hash = script_hash;
        scripted_state.next_index = 0;
    }

    const idx = @min(scripted_state.next_index, response_count - 1);
    if (scripted_state.next_index + 1 < response_count) {
        scripted_state.next_index += 1;
    }
    return idx;
}

fn parseScriptedResponses(allocator: std.mem.Allocator, json_text: []const u8) ![][]u8 {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, json_text, .{});
    defer parsed.deinit();

    if (parsed.value != .array) return error.InvalidMockResponses;

    var out = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (out.items) |item| allocator.free(item);
        out.deinit();
    }

    for (parsed.value.array.items) |item| {
        if (item != .string) return error.InvalidMockResponses;
        const duped = try allocator.dupe(u8, item.string);
        out.append(duped) catch |err| {
            allocator.free(duped);
            return err;
        };
    }

    const owned = try out.toOwnedSlice();
    out = .init(allocator);
    return owned;
}

const freeModelInfos = common.freeModelInfos;

const testing = std.testing;
const env = @import("../core/env.zig");

test "mock send proposes a tool call, then answers once the tool result is in the prompt" {
    const alloc = testing.allocator;
    var p = try create(alloc, .{ .name = "mock", .api_key = null, .base_url = null });
    defer p.deinit(alloc);

    // Round 1: nothing about git_status in the prompt yet -- the mock
    // proposes calling it, mirroring a real provider's first tool-use turn.
    const round1 = try p.send(alloc, .{
        .model = "mock-agent",
        .prompt = "please check the repo status",
        .max_output_tokens = 256,
    });
    defer alloc.free(round1.raw);
    defer alloc.free(round1.text);
    try testing.expect(std.mem.indexOf(u8, round1.text, "\"name\":\"git_status\"") != null);
    try testing.expect(round1.usage_input_tokens > 0);
    try testing.expect(round1.usage_output_tokens > 0);

    // Round 2: the agent loop appended the tool result to the prompt --
    // the mock now gives its final answer with no further tool calls.
    const round2 = try p.send(alloc, .{
        .model = "mock-agent",
        .prompt = "please check the repo status\n\ntool=git_status result: clean",
        .max_output_tokens = 256,
    });
    defer alloc.free(round2.raw);
    defer alloc.free(round2.text);
    try testing.expect(std.mem.indexOf(u8, round2.text, "\"tool_calls\":[]") != null);
}

test "mock stream returns the same text send would (REPL interactive_streaming path)" {
    // r3-mock-01: agent_history.callWithAdapterOnce routes every interactive
    // REPL turn through adapter.streamLive (falling back to adapter.stream
    // when a provider has no stream_live, which is the mock provider's
    // case) rather than adapter.send. Before this test existed, only
    // adapter.send was ever exercised for mock -- the REPL's actual code
    // path was untested, which is exactly how the EndOfStream regression
    // (see std_io.zig's streamUntilDelimiter) went unnoticed: the bug was
    // never in the mock provider itself, but nothing proved the interactive
    // path even reached it.
    const alloc = testing.allocator;
    var p = try create(alloc, .{ .name = "mock", .api_key = null, .base_url = null });
    defer p.deinit(alloc);

    const request = types.ModelRequest{
        .model = "mock-agent",
        .prompt = "hello",
        .max_output_tokens = 256,
    };

    const sent = try p.send(alloc, request);
    defer alloc.free(sent.raw);
    defer alloc.free(sent.text);

    const streamed_via_streamLive = try p.streamLive(alloc, request, null);
    defer alloc.free(streamed_via_streamLive);
    try testing.expectEqualStrings(sent.text, streamed_via_streamLive);

    const streamed_direct = try p.stream(alloc, request);
    defer alloc.free(streamed_direct);
    try testing.expectEqualStrings(sent.text, streamed_direct);
}

test "mock send honors ZCODE_MOCK_RESPONSE for a fixed canned reply" {
    env.setOverride("ZCODE_MOCK_RESPONSE", "canned reply for a deterministic test") catch unreachable;
    defer env.clearOverrides();

    const alloc = testing.allocator;
    var p = try create(alloc, .{ .name = "mock", .api_key = null, .base_url = null });
    defer p.deinit(alloc);

    const response = try p.send(alloc, .{
        .model = "mock-agent",
        .prompt = "anything at all",
        .max_output_tokens = 64,
    });
    defer alloc.free(response.raw);
    defer alloc.free(response.text);
    try testing.expectEqualStrings("canned reply for a deterministic test", response.text);
}

test "headless-sdk-missed-184: mock send honors ZCODE_MOCK_THINKING as reasoning_text" {
    env.setOverride("ZCODE_MOCK_RESPONSE", "canned reply for a deterministic test") catch unreachable;
    env.setOverride("ZCODE_MOCK_THINKING", "reasoning through the deterministic test") catch unreachable;
    defer env.clearOverrides();

    const alloc = testing.allocator;
    var p = try create(alloc, .{ .name = "mock", .api_key = null, .base_url = null });
    defer p.deinit(alloc);

    const response = try p.send(alloc, .{
        .model = "mock-agent",
        .prompt = "anything at all",
        .max_output_tokens = 64,
    });
    defer alloc.free(response.raw);
    defer alloc.free(response.text);
    defer response.freeReasoning(alloc);
    try testing.expectEqualStrings("canned reply for a deterministic test", response.text);
    try testing.expectEqualStrings("reasoning through the deterministic test", response.reasoning_text);
}

test "headless-sdk-missed-184: mock send reasoning_text is empty when ZCODE_MOCK_THINKING is unset" {
    env.setOverride("ZCODE_MOCK_RESPONSE", "canned reply, no thinking") catch unreachable;
    defer env.clearOverrides();

    const alloc = testing.allocator;
    var p = try create(alloc, .{ .name = "mock", .api_key = null, .base_url = null });
    defer p.deinit(alloc);

    const response = try p.send(alloc, .{
        .model = "mock-agent",
        .prompt = "anything at all",
        .max_output_tokens = 64,
    });
    defer alloc.free(response.raw);
    defer alloc.free(response.text);
    try testing.expectEqual(@as(usize, 0), response.reasoning_text.len);
}

test "mock send cycles through ZCODE_MOCK_RESPONSES and holds the last entry" {
    // Use content unique to this test so its hash never collides with
    // scripted_state left over from another test in the same binary.
    env.setOverride("ZCODE_MOCK_RESPONSES", "[\"r3-mock-01 first\",\"r3-mock-01 second\"]") catch unreachable;
    defer env.clearOverrides();

    const alloc = testing.allocator;
    // Scripted responses are parsed once in create(), so a fresh adapter
    // starts this script's cycle from index 0 (nextScriptedResponseIndex
    // resets next_index whenever the script's content hash changes).
    var p = try create(alloc, .{ .name = "mock", .api_key = null, .base_url = null });
    defer p.deinit(alloc);

    const request = types.ModelRequest{ .model = "mock-agent", .prompt = "x", .max_output_tokens = 16 };

    const first = try p.send(alloc, request);
    defer alloc.free(first.raw);
    defer alloc.free(first.text);
    try testing.expectEqualStrings("r3-mock-01 first", first.text);

    const second = try p.send(alloc, request);
    defer alloc.free(second.raw);
    defer alloc.free(second.text);
    try testing.expectEqualStrings("r3-mock-01 second", second.text);

    // The script is exhausted -- subsequent calls hold the last entry
    // rather than erroring, so a REPL session that keeps chatting never
    // crashes just because the scripted fixture ran out.
    const third = try p.send(alloc, request);
    defer alloc.free(third.raw);
    defer alloc.free(third.text);
    try testing.expectEqualStrings("r3-mock-01 second", third.text);
}

test "mock listModels" {
    const alloc = testing.allocator;
    const a = try create(alloc, .{ .name = "mock", .api_key = null, .base_url = null });
    var p = a;
    defer p.deinit(alloc);
    const m = try p.listModels(alloc);
    defer freeModelInfos(alloc, m);
    try testing.expectEqualStrings("mock-agent", m[0].id);
}
test "parse scripted responses" {
    const responses = try parseScriptedResponses(testing.allocator, "[\"one\",\"two\"]");
    defer {
        for (responses) |response| testing.allocator.free(response);
        testing.allocator.free(responses);
    }
    try testing.expectEqual(@as(usize, 2), responses.len);
    try testing.expectEqualStrings("one", responses[0]);
    try testing.expectEqualStrings("two", responses[1]);
}
