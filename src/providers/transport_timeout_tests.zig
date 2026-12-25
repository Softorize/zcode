//! Regression tests for the provider transport's TIME budget, driven against a
//! real HTTP stand-in on 127.0.0.1 with the real curl transport.
//!
//! They live in their own file, and they spawn a socket and a child process,
//! because the bug they pin was entirely in the argv handed to curl and so
//! invisible to any test that stops at the Zig boundary. Two peer shapes, the
//! two that `provider_timeout_ms` used to confuse:
//!
//!   * SLOW but healthy -- it keeps producing bytes, just for longer than
//!     `provider_timeout_ms`. This MUST succeed. It used to fail: the knob
//!     went straight to curl's `--max-time` as a total-transfer cap, so the
//!     request was killed and re-sent in full, which is how one 36s model turn
//!     became 109s of duplicated work on a local model.
//!
//!   * QUIET -- connected, request accepted, not a byte back. This MUST fail,
//!     promptly, with a transport error the retry stack recognises, because
//!     nothing is being produced and there is nothing to salvage.
//!
//! Both HTTP paths are driven, and the streaming one with both wire shapes
//! (Anthropic `content_block_delta` frames and OpenAI `choices[].delta` ones),
//! since a headless run now streams whatever the provider is.

const std = @import("std");
const testing = std.testing;
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const common = @import("common.zig");

/// A loopback HTTP server that answers exactly one request in one of the two
/// shapes above. It writes through an UNBUFFERED `std.Io` stream writer on
/// purpose: the point is byte-level control over *when* each piece of the
/// response leaves the socket, and a buffered writer would coalesce the
/// trickle into one send and hide precisely that.
const TransferStandIn = struct {
    const Mode = enum {
        /// Status line and headers, then `copies` complete copies of `body`,
        /// written `slice_bytes` at a time with `gap_ms` between writes -- so
        /// the transfer lasts far longer than the idle budget while never once
        /// being idle for that long.
        trickle,
        /// Accept, read the request, then write nothing at all until `hold_ms`
        /// is up. The peer is reachable, and silent.
        silent,
    };

    mode: Mode,
    /// Response body. Trickled out whole, repeatedly, so what the client
    /// parses is always well-formed. Ignored in `.silent` mode.
    body: []const u8 = "",
    content_type: []const u8 = "application/json",
    slice_bytes: usize = 8,
    copies: usize = 2,
    gap_ms: u64 = 250,
    /// How long `.silent` mode holds the connection open. Must outlast the
    /// idle budget plus libcurl's speed-sample warm-up, or the test would be
    /// measuring the server hanging up rather than the timeout firing.
    hold_ms: u64 = 25_000,

    server: std.Io.net.Server = undefined,
    port: u16 = 0,
    thread: ?std.Thread = null,

    fn start(self: *TransferStandIn) !void {
        const loopback_any_port: std.Io.net.IpAddress = .{
            .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 },
        };
        self.server = try loopback_any_port.listen(rt.io, .{ .reuse_address = true });
        // Port 0 asks the kernel to pick one; `listen` writes the resolved
        // port back into the socket's address. A fixed port would make these
        // tests collide with each other and with whatever else is running on
        // the machine.
        self.port = self.server.socket.address.ip4.port;
        if (self.port == 0) return error.EphemeralPortNotResolved;
        self.thread = try std.Thread.spawn(.{}, serveOne, .{self});
    }

    fn stop(self: *TransferStandIn) void {
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.server.deinit(rt.io);
    }

    /// Total milliseconds the `.trickle` shape spends on the wire, so a test can
    /// state the relationship it depends on instead of hard-coding a number
    /// that drifts when the knobs above change.
    fn trickleMillis(self: *const TransferStandIn) u64 {
        const slices_per_copy = (self.body.len + self.slice_bytes - 1) / self.slice_bytes;
        return self.gap_ms * slices_per_copy * self.copies;
    }

    fn serveOne(self: *TransferStandIn) void {
        const conn = self.server.accept(rt.io) catch return;
        defer conn.close(rt.io);

        // Drain the request. Only the fact that it arrived matters here, and
        // the bodies these tests send are a few bytes, so one read suffices
        // and curl never adds `Expect: 100-continue` to them.
        var scratch: [8192]u8 = undefined;
        var request_data: [1][]u8 = .{&scratch};
        _ = conn.read(rt.io, &request_data) catch {};

        if (self.mode == .silent) {
            clock.sleepNanos(self.hold_ms * std.time.ns_per_ms);
            return;
        }

        // An EMPTY writer buffer, deliberately: every `writeAll` below then
        // goes straight to the socket. A buffered writer would coalesce the
        // trickle into one send and destroy the only thing this stand-in is
        // for.
        var unbuffered: [0]u8 = undefined;
        var sw = conn.writer(rt.io, &unbuffered);
        const w = &sw.interface;

        w.print(
            "HTTP/1.1 200 OK\r\ncontent-type: {s}\r\nconnection: close\r\n\r\n",
            .{self.content_type},
        ) catch return;

        var copy: usize = 0;
        while (copy < self.copies) : (copy += 1) {
            var off: usize = 0;
            while (off < self.body.len) {
                const end = @min(off + self.slice_bytes, self.body.len);
                w.writeAll(self.body[off..end]) catch return;
                off = end;
                clock.sleepNanos(self.gap_ms * std.time.ns_per_ms);
            }
        }
    }

    fn url(self: *const TransferStandIn, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}{s}", .{ self.port, path });
    }
};

/// The idle budget these tests run under: one second, so a quiet peer is
/// caught in seconds rather than the default sixty.
const idle_budget_ms: u32 = 1000;

/// Upper bound on how long a quiet peer may take to be abandoned. libcurl
/// averages transfer speed over a rolling sample window before the
/// `--speed-limit` check can fire at all, so the real give-up point is the
/// idle budget PLUS that warm-up (~6s, measured on curl 8.7). These tests do
/// not pretend the warm-up is absent; what they pin is that the give-up point
/// tracks the IDLE budget and not the half-hour ceiling.
const quiet_peer_ceiling_ms: u64 = 45_000;

test "transport: a slow but producing peer outlives the old total-transfer cap (non-streaming)" {
    const alloc = testing.allocator;

    var stand_in: TransferStandIn = .{
        .mode = .trickle,
        .body = "{\"content\":[{\"type\":\"text\",\"text\":\"slow but alive\"}]}",
        .slice_bytes = 8,
        .copies = 2,
        .gap_ms = 250,
    };
    try stand_in.start();
    defer stand_in.stop();

    // The stand-in must really outlast the knob, or this test would pass even
    // with the total-transfer cap still in place.
    try testing.expect(stand_in.trickleMillis() > idle_budget_ms * 2);

    const url = try stand_in.url(alloc, "/v1/messages");
    defer alloc.free(url);

    const started_ms = clock.nowMillis();
    // The `.generation` entry point, because that is what a provider
    // adapter's non-streaming `send` uses and this is its budget under test.
    // The default (`.bounded`) one deliberately still caps the whole
    // transfer -- see the test below.
    const result = try common.callHttpWithHeadersForGeneration(alloc, .POST, url, &.{}, "{\"m\":1}", idle_budget_ms);
    defer result.deinit(alloc);
    const elapsed_ms = clock.nowMillis() - started_ms;

    try testing.expect(elapsed_ms > idle_budget_ms);
    try testing.expectEqual(@as(u16, 200), result.status_code);
    try testing.expect(std.mem.indexOf(u8, result.body, "slow but alive") != null);
}

test "transport: a peer that goes quiet times out on the idle budget (non-streaming)" {
    const alloc = testing.allocator;

    var stand_in: TransferStandIn = .{ .mode = .silent };
    try stand_in.start();
    defer stand_in.stop();

    const url = try stand_in.url(alloc, "/v1/messages");
    defer alloc.free(url);

    const started_ms = clock.nowMillis();
    const result = common.callHttpWithHeadersForGeneration(alloc, .POST, url, &.{}, "{\"m\":1}", idle_budget_ms);
    const elapsed_ms = clock.nowMillis() - started_ms;

    // A named transport error, not a hang and not a bare HttpTransport: both
    // the retry stack and `core/error_hints.zig` key off this one.
    try testing.expectError(error.ConnectionTimeout, result);
    // Bounded by the IDLE budget, nowhere near the half-hour ceiling. The
    // stand-in holds for 25s, so anything at or past that would mean the
    // ceiling -- or the server hanging up -- ended the call instead.
    try testing.expect(elapsed_ms < quiet_peer_ceiling_ms);
    try testing.expect(elapsed_ms < stand_in.hold_ms);
}

test "transport: a non-generation caller keeps its timeout as a total cap" {
    // The other half of the split, and the regression it has to not cause.
    // `callHttpWithHeaders` and friends are the chokepoint for every caller
    // that is NOT carrying a model completion: the best-effort audit POST (2s),
    // the startup control-plane GETs and the JWKS fetch (5s), an HTTP hook
    // blocking a tool call with the user's own `timeout:`. Those numbers are
    // the wall time the caller is prepared to block for, and a peer that
    // trickles one byte a second must not be able to hold them past it. When
    // the generous ceiling was applied to every caller alike, this exact
    // request succeeded after seconds instead of being abandoned at the
    // one-second mark.
    const alloc = testing.allocator;

    var stand_in: TransferStandIn = .{
        .mode = .trickle,
        .body = "{\"ok\":true}",
        .slice_bytes = 4,
        .copies = 6,
        .gap_ms = 250,
    };
    try stand_in.start();
    defer stand_in.stop();

    // The peer must outlast the caller's budget several times over, or a
    // total cap and a generous ceiling would be indistinguishable here.
    try testing.expect(stand_in.trickleMillis() > idle_budget_ms * 3);

    const url = try stand_in.url(alloc, "/v1/audit");
    defer alloc.free(url);

    const started_ms = clock.nowMillis();
    const result = common.callHttpWithHeaders(alloc, .POST, url, &.{}, "{\"m\":1}", idle_budget_ms);
    const elapsed_ms = clock.nowMillis() - started_ms;
    if (result) |ok| {
        ok.deinit(alloc);
        return error.TotalCapNotEnforced;
    } else |err| try testing.expectEqual(error.ConnectionTimeout, err);

    // Abandoned on the caller's own budget, not after the whole trickle (and
    // nowhere near the half-hour ceiling the generation profile grants).
    try testing.expect(elapsed_ms < stand_in.trickleMillis());
}

test "transport: a slow but producing peer outlives the old cap (streaming, anthropic-shaped)" {
    const alloc = testing.allocator;

    var stand_in: TransferStandIn = .{
        .mode = .trickle,
        .content_type = "text/event-stream",
        .body = "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"tick\"}}\n\n",
        .slice_bytes = 13,
        .copies = 2,
        .gap_ms = 250,
    };
    try stand_in.start();
    defer stand_in.stop();
    try testing.expect(stand_in.trickleMillis() > idle_budget_ms * 2);

    const url = try stand_in.url(alloc, "/v1/messages");
    defer alloc.free(url);

    var sink: ChunkSink = .{};
    const started_ms = clock.nowMillis();
    const raw = try common.callHttpStreaming(alloc, url, &.{}, "{\"m\":1}", idle_budget_ms, sink.callback());
    defer alloc.free(raw);
    const elapsed_ms = clock.nowMillis() - started_ms;

    try testing.expect(elapsed_ms > idle_budget_ms);
    try testing.expect(std.mem.indexOf(u8, raw, "content_block_delta") != null);
    // Frames reached the chunk callback as they arrived, which is what makes
    // `--output-format stream-json --include-partial-messages` emit real
    // deltas instead of one lump at the end.
    try testing.expect(sink.pieces > 0);
    try testing.expect(std.mem.indexOf(u8, sink.text(), "tick") != null);
    // A real completed stream, not a salvaged stall: a stall would mark the
    // turn truncated and refuse its tool calls.
    try testing.expect(!common.lastStreamStalled());
}

test "transport: a slow but producing peer outlives the old cap (streaming, openai-shaped)" {
    const alloc = testing.allocator;

    var stand_in: TransferStandIn = .{
        .mode = .trickle,
        .content_type = "text/event-stream",
        .body = "data: {\"choices\":[{\"delta\":{\"content\":\"tock\"}}]}\n\n",
        .slice_bytes = 10,
        .copies = 2,
        .gap_ms = 250,
    };
    try stand_in.start();
    defer stand_in.stop();
    try testing.expect(stand_in.trickleMillis() > idle_budget_ms * 2);

    const url = try stand_in.url(alloc, "/v1/chat/completions");
    defer alloc.free(url);

    var sink: ChunkSink = .{};
    const started_ms = clock.nowMillis();
    const raw = try common.callHttpStreaming(alloc, url, &.{}, "{\"m\":1}", idle_budget_ms, sink.callback());
    defer alloc.free(raw);
    const elapsed_ms = clock.nowMillis() - started_ms;

    try testing.expect(elapsed_ms > idle_budget_ms);
    try testing.expect(sink.pieces > 0);
    try testing.expect(std.mem.indexOf(u8, sink.text(), "tock") != null);
    try testing.expect(!common.lastStreamStalled());
}

test "transport: a peer that goes quiet times out on the idle budget (streaming)" {
    const alloc = testing.allocator;

    var stand_in: TransferStandIn = .{ .mode = .silent };
    try stand_in.start();
    defer stand_in.stop();

    const url = try stand_in.url(alloc, "/v1/messages");
    defer alloc.free(url);

    var sink: ChunkSink = .{};
    const started_ms = clock.nowMillis();
    const result = common.callHttpStreaming(alloc, url, &.{}, "{\"m\":1}", idle_budget_ms, sink.callback());
    const elapsed_ms = clock.nowMillis() - started_ms;

    try testing.expectError(error.ConnectionTimeout, result);
    try testing.expect(elapsed_ms < quiet_peer_ceiling_ms);
    try testing.expect(elapsed_ms < stand_in.hold_ms);
    // Nothing was produced, so there is nothing to salvage and nothing a
    // retry could be re-sending over the top of. A stream that HAD produced
    // bytes takes `classifyStreamResult`'s `.partial` branch instead, which
    // keeps what arrived and never re-sends the request.
    try testing.expectEqual(@as(usize, 0), sink.pieces);
    try testing.expect(!common.lastStreamStalled());
}

test "a vLLM OpenAI-compatible stream keeps its tool call and its usage" {
    const alloc = testing.allocator;

    // The frame shape an OpenAI-compatible vLLM server actually sends,
    // reduced from one observed response. It matters now that a headless run
    // streams: everything a `-p` turn does with tools goes through these
    // frames rather than through one buffered response object. Three things
    // here are easy to get wrong and would silently drop a tool call --
    //   * the FIRST tool_calls delta carries the name AND the first slice of
    //     `arguments`, so a parser that treats a named frame as name-only
    //     loses that slice and the JSON never closes;
    //   * the follow-up delta identifies itself by `index` alone, with no id
    //     and no name;
    //   * the final chunk carries `usage` with an EMPTY `choices` array, so a
    //     reader that assumes a chunk has a choice skips the only authoritative
    //     token counts in the stream.
    const frames =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"},\"finish_reason\":null}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"id\":\"chatcmpl-tool-bac8\",\"type\":\"function\",\"index\":0," ++
        "\"function\":{\"name\":\"Read\",\"arguments\":\"{\\\"file_path\\\": \\\"notes\"}}]},\"finish_reason\":null}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0," ++
        "\"function\":{\"arguments\":\".txt\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":166,\"total_tokens\":179,\"completion_tokens\":13}}\n\n" ++
        "data: [DONE]\n\n";

    const calls = common.parseSseToolCalls(alloc, frames);
    defer alloc.free(calls);

    // One call, named, with both argument fragments joined into valid JSON.
    try testing.expect(std.mem.indexOf(u8, calls, "\"Read\"") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "notes.txt") != null);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, calls, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);

    // Real counts, not the tokenizer estimate the response falls back to.
    const usage = common.extractStreamUsage(alloc, frames);
    try testing.expectEqual(@as(?usize, 166), usage.input_tokens);
    try testing.expectEqual(@as(?usize, 13), usage.output_tokens);
}

test "the OpenAI-shaped streaming body asks for the usage chunk" {
    // Appended to a body that is still open, so it has to close the object
    // itself -- and it has to ask for usage, or a streamed turn reports the
    // tokenizer estimate where the provider's own counts belong.
    const tail = common.openai_stream_body_tail;
    try testing.expect(std.mem.endsWith(u8, tail, "}"));
    try testing.expect(std.mem.startsWith(u8, tail, ",\"stream\":true"));

    var buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&buf, "{{\"model\":\"m\"{s}", .{tail});
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, body, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("stream").?.bool);
    try testing.expect(parsed.value.object.get("stream_options").?.object.get("include_usage").?.bool);
}

/// Collects the pieces a streaming call hands its chunk callback, so a test
/// can assert text really arrived incrementally rather than in one lump at the
/// end.
const ChunkSink = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,
    pieces: usize = 0,

    fn callback(self: *ChunkSink) common.StreamChunkCallback {
        return .{ .ctx = @ptrCast(self), .cb = dispatch };
    }

    fn dispatch(ctx: *anyopaque, piece: []const u8) void {
        const self: *ChunkSink = @ptrCast(@alignCast(ctx));
        self.pieces += 1;
        const n = @min(self.buf.len - self.len, piece.len);
        @memcpy(self.buf[self.len..][0..n], piece[0..n]);
        self.len += n;
    }

    fn text(self: *const ChunkSink) []const u8 {
        return self.buf[0..self.len];
    }
};

test "both curl argv builders spend the operator's timeout the same way" {
    // The invariant the split exists for: NEITHER path may hand the
    // operator's timeout to `--max-time`, because that turns an idle budget
    // into a total-transfer cap. Both must hand it to `--speed-time` (with
    // the one-byte-per-second `--speed-limit` floor under it) and give
    // `--max-time` the ceiling instead.
    const streaming = common.streamingCurlArgv("/tmp/conf", "/tmp/hdr", "10", "60", "1800");
    const non_streaming = common.nonStreamingCurlArgv("/tmp/conf", "/tmp/hdr", "10", "60", "1800");

    for ([_][]const []const u8{ &streaming, &non_streaming }) |argv| {
        const speed_time = indexOfArg(argv, "--speed-time") orelse return error.MissingSpeedTime;
        const speed_limit = indexOfArg(argv, "--speed-limit") orelse return error.MissingSpeedLimit;
        const max_time = indexOfArg(argv, "--max-time") orelse return error.MissingMaxTime;
        try testing.expectEqualStrings("60", argv[speed_time + 1]);
        try testing.expectEqualStrings("1", argv[speed_limit + 1]);
        try testing.expectEqualStrings("1800", argv[max_time + 1]);
        try testing.expectEqualStrings("10", argv[
            (indexOfArg(argv, "--connect-timeout") orelse
                return error.MissingConnectTimeout) + 1
        ]);
    }
}

fn indexOfArg(argv: []const []const u8, needle: []const u8) ?usize {
    for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, needle)) return i;
    }
    return null;
}
