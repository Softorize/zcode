//! The provider retry table and the request-body validity contract, driven
//! against a real HTTP stand-in on 127.0.0.1 through the real curl transport.
//!
//! They live in their own file, beside `transport_timeout_tests.zig` and for
//! the same reason: what they pin is only observable from the far side of the
//! socket. Two questions no Zig-boundary test can answer:
//!
//!   * How MANY requests did one failure cost? The live fault was a 400 that
//!     zcode replayed twice byte-identically -- three 92 KiB POSTs for a
//!     deterministic schema rejection -- and the only witness is a server that
//!     counts what arrived.
//!   * Is the body zcode sends actually acceptable? A mock that accepts any
//!     bytes cannot tell. `BodyValidatingStandIn` parses every request body as
//!     strict JSON and rejects a body that is not valid UTF-8, exactly as the
//!     OpenAI-shaped server that produced the live 400 does.

const std = @import("std");
const testing = std.testing;
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const common = @import("common.zig");
const extractors = @import("extractors.zig");
const wire_protocol = @import("../core/wire_protocol.zig");
const types = @import("../core/types.zig");
const std_io = @import("../core/std_io.zig");
const backoff = @import("../core/backoff.zig");
const env_mod = @import("../core/env.zig");
const providers = @import("mod.zig");

/// A loopback HTTP server that answers a scripted sequence of responses and
/// records what it was asked. One connection per request (`connection: close`),
/// served sequentially on one thread, so the recorded order is the wire order.
const RetryStandIn = struct {
    /// One scripted response.
    const Reply = struct {
        status: u16,
        /// Extra response headers, each a full `name: value` line without CRLF.
        headers: []const []const u8 = &.{},
        body: []const u8 = "{}",
    };

    /// Replies in order. The LAST one repeats once the script runs out, so a
    /// test never has to guess how many attempts to script.
    script: []const Reply,
    /// How many connections to accept before the thread returns. Must exceed
    /// the attempts any test expects, or the server would stop early and the
    /// client would see a connection error instead of the scripted status.
    max_requests: usize = 8,
    /// Stop LISTENING once this many requests have been served, so every later
    /// attempt gets `ECONNREFUSED` -- curl exit 7, which the transport maps to
    /// `error.ConnectionRefused`: a real attempt that got no HTTP response and
    /// therefore no header of its own. Instant, where a peer that merely goes
    /// quiet costs curl's whole idle budget per attempt.
    ///
    /// Such an attempt never reaches `bodies`, so a test that scripts one
    /// counts the retries through `common.setGlobalRetryEventCallback`
    /// instead -- which is also where "this attempt had no HTTP response" is
    /// legible, as `error_status: 0`.
    listen_until: ?usize = null,

    server: std.Io.net.Server = undefined,
    port: u16 = 0,
    thread: ?std.Thread = null,
    /// Whether the listener has been closed, so `stop()` and the serving
    /// thread cannot close the same socket twice (which would shut an fd this
    /// process has since reused for something else). Guarded by `mutex`.
    listener_closed: bool = false,
    /// Set by `stop()` before it wakes the serving thread, so the connection
    /// that wake-up costs is dropped instead of being recorded and answered.
    /// Guarded by `mutex`.
    stopping: bool = false,

    /// Request bodies, in arrival order. Owned by the stand-in.
    bodies: std.ArrayList([]u8) = .empty,
    /// Guards `bodies` between the serving thread and the asserting one. Only
    /// ever contended at `stop()`, which joins first, but the list is appended
    /// from the other thread so the lock is not decoration.
    mutex: std.Io.Mutex = .init,

    fn start(self: *RetryStandIn) !void {
        const loopback_any_port: std.Io.net.IpAddress = .{
            .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 },
        };
        self.server = try loopback_any_port.listen(rt.io, .{ .reuse_address = true });
        self.port = self.server.socket.address.ip4.port;
        if (self.port == 0) return error.EphemeralPortNotResolved;
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    /// Close the listener once, whoever gets there first.
    fn closeListener(self: *RetryStandIn) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        if (self.listener_closed) return;
        self.listener_closed = true;
        self.server.deinit(rt.io);
    }

    /// Whether `stop()` has asked the serving thread to return.
    fn isStopping(self: *RetryStandIn) bool {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        return self.stopping;
    }

    /// Wake a serving thread parked in `accept` by giving it one connection to
    /// accept, which `serve` then drops because `stopping` is set.
    ///
    /// Closing the listener out from under a blocked `accept` is NOT a portable
    /// way to wake it: on macOS the blocked call returns an error, but on Linux
    /// `close(2)` on an fd another thread is parked in leaves that thread
    /// parked -- which is exactly how the ubuntu `zig build test` job hung here
    /// for 16 minutes until the runner cancelled it. A real connection is the
    /// one wake-up both kernels agree on. A `connect` that fails means nothing
    /// is listening any more (a `listen_until` script, or `max_requests`
    /// reached and the thread already returned), so the join is immediate
    /// either way and the error is the answer, not a problem.
    fn wakeServingThread(self: *RetryStandIn) void {
        const loopback: std.Io.net.IpAddress = .{
            .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port },
        };
        const poke = loopback.connect(rt.io, .{ .mode = .stream }) catch return;
        poke.close(rt.io);
    }

    fn stop(self: *RetryStandIn) void {
        // The serving thread blocks in `accept` until `max_requests` have
        // arrived, so a test that made fewer requests than the cap has to wake
        // it before joining. It is woken with a connection rather than by
        // closing the listener, for the portability reason spelt out on
        // `wakeServingThread`, and the listener is closed only once that
        // thread -- which is the one that owns it -- has returned.
        self.mutex.lockUncancelable(rt.io);
        self.stopping = true;
        self.mutex.unlock(rt.io);

        self.wakeServingThread();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.closeListener();

        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        for (self.bodies.items) |b| testing.allocator.free(b);
        self.bodies.deinit(testing.allocator);
        self.bodies = .empty;
    }

    fn serve(self: *RetryStandIn) void {
        var served: usize = 0;
        while (served < self.max_requests) : (served += 1) {
            const conn = self.server.accept(rt.io) catch return;
            defer conn.close(rt.io);

            // The wake-up connection `stop()` makes is not a request: drop it
            // without recording a body or scripting a reply, so a test's
            // `requestCount` counts only what the client actually sent.
            if (self.isStopping()) return;

            // Read until the headers are complete, then until content-length
            // bytes of body have arrived. curl sends the body right behind the
            // headers for these sizes, but not necessarily in one segment.
            var buf: [1 << 20]u8 = undefined;
            var len: usize = 0;
            var body_start: ?usize = null;
            var content_length: usize = 0;
            while (len < buf.len) {
                if (body_start) |bs| {
                    if (len - bs >= content_length) break;
                } else if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |at| {
                    body_start = at + 4;
                    content_length = parseContentLength(buf[0..at]) orelse 0;
                    if (len - (at + 4) >= content_length) break;
                }
                var into: [1][]u8 = .{buf[len..]};
                const n = conn.read(rt.io, &into) catch break;
                if (n == 0) break;
                len += n;
            }

            const body = if (body_start) |bs|
                buf[bs..@min(len, bs + content_length)]
            else
                buf[0..0];
            self.record(body);

            writeReply(conn, self.replyFor(served));

            // A `listen_until` script stops listening here rather than at
            // `max_requests`, so the NEXT attempt is refused by the kernel
            // instead of answered.
            if (self.listen_until) |n| {
                if (served + 1 >= n) {
                    self.closeListener();
                    return;
                }
            }
        }
    }

    fn writeReply(conn: std.Io.net.Stream, reply: Reply) void {
        var unbuffered: [0]u8 = undefined;
        var sw = conn.writer(rt.io, &unbuffered);
        const w = &sw.interface;
        w.print("HTTP/1.1 {d} Scripted\r\n", .{reply.status}) catch return;
        w.print("content-type: application/json\r\ncontent-length: {d}\r\n", .{reply.body.len}) catch return;
        for (reply.headers) |h| w.print("{s}\r\n", .{h}) catch return;
        w.writeAll("connection: close\r\n\r\n") catch return;
        w.writeAll(reply.body) catch return;
    }

    fn replyFor(self: *const RetryStandIn, index: usize) Reply {
        if (self.script.len == 0) return .{ .status = 200 };
        return self.script[@min(index, self.script.len - 1)];
    }

    fn record(self: *RetryStandIn, body: []const u8) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        const copy = testing.allocator.dupe(u8, body) catch return;
        self.bodies.append(testing.allocator, copy) catch testing.allocator.free(copy);
    }

    fn requestCount(self: *RetryStandIn) usize {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        return self.bodies.items.len;
    }

    /// Whether every request carried the same bytes -- the signature of a
    /// retry that could not possibly have succeeded.
    fn allBodiesIdentical(self: *RetryStandIn) bool {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        if (self.bodies.items.len < 2) return true;
        for (self.bodies.items[1..]) |b| {
            if (!std.mem.eql(u8, b, self.bodies.items[0])) return false;
        }
        return true;
    }

    fn url(self: *const RetryStandIn, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}{s}", .{ self.port, path });
    }

    fn parseContentLength(headers: []const u8) ?usize {
        var it = std.mem.splitSequence(u8, headers, "\r\n");
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) continue;
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch null;
        }
        return null;
    }
};

/// Drive a REAL adapter's own `send` retry loop against the stand-in.
///
/// Deliberately not `common.callHttpWithResilience`: that wrapper has no
/// production caller left, so a table asserted through it would be asserting
/// dead code. `openai-compatible` is the flavour every OpenAI-shaped provider
/// shares (and the one the owner's local vLLM endpoint is reached through), it
/// needs no API key, and it permits plaintext http:// on loopback.
fn driveAdapterSend(allocator: std.mem.Allocator, base_url: []const u8, retry_count: u8) anyerror!void {
    var adapter = try providers.createAdapterWithOverrides(allocator, "openai-compatible", .{
        .base_url = base_url,
        .timeout_ms = 5000,
        .retry_count = retry_count,
    });
    defer adapter.deinit(allocator);

    common.beginNewRequest();
    const response = adapter.send(allocator, .{
        .model = "test-model",
        .prompt = "hi",
        .system_prompt = "you are a test",
        .max_output_tokens = 64,
    }) catch |e| return e;
    allocator.free(response.raw);
    allocator.free(response.text);
}

// ---------------------------------------------------------------------------
// (b) The retry table, one row at a time.
// ---------------------------------------------------------------------------

test "retry table: a 400 is surfaced on the first response, never replayed" {
    // THE live fault. A tool result with one stray byte made the body invalid,
    // and the 400 that came back was retried twice with a byte-identical body
    // -- three identical 92 KiB POSTs and ~0.9s of backoff for a rejection
    // that can never succeed on replay -- before the turn died of the same
    // 400 it started with.
    const alloc = testing.allocator;
    var stand_in: RetryStandIn = .{ .script = &.{.{
        .status = 400,
        .body = "{\"object\":\"error\",\"message\":\"1 validation error for ValidatorIterator\"," ++
            "\"type\":\"BadRequestError\",\"code\":400}",
    }} };
    try stand_in.start();
    defer stand_in.stop();

    const base = try stand_in.url(alloc, "");
    defer alloc.free(base);

    // A generous budget, precisely so that "it did not retry" is a decision
    // rather than an exhausted allowance.
    try testing.expectError(error.HttpStatusCode, driveAdapterSend(alloc, base, 5));
    try testing.expectEqual(@as(usize, 1), stand_in.requestCount());

    // And the server's own explanation survives for the caller to print: the
    // mapped Zig error is a classification, not a diagnosis.
    try testing.expectEqual(@as(u16, 400), common.lastErrorStatus());
    try testing.expect(std.mem.indexOf(u8, common.lastErrorBody(), "1 validation error") != null);
}

test "retry table: 408, 409 and 5xx are retried; 401, 402, 403, 404, 422 are not" {
    const alloc = testing.allocator;
    const Row = struct {
        status: u16,
        expect_retried: bool,
        expect_error: anyerror,
        body: []const u8 = "{\"error\":{\"message\":\"scripted\"}}",
    };
    // Every row is the documented behaviour of a status CLASS, not of one
    // provider: 408 Request Timeout and 409 Conflict are transient and are
    // retried; 429 is the rate-limit class the turn-level loop owns (it arms
    // provider fallback rather than waiting twice over); a 4xx that is none of
    // those is a deterministic client-side rejection and is surfaced.
    const rows = [_]Row{
        .{ .status = 408, .expect_retried = true, .expect_error = error.ConnectionTimeout },
        .{ .status = 409, .expect_retried = true, .expect_error = error.HttpTransport },
        .{ .status = 500, .expect_retried = true, .expect_error = error.HttpTransport },
        .{ .status = 502, .expect_retried = true, .expect_error = error.HttpTransport },
        .{ .status = 503, .expect_retried = true, .expect_error = error.ServerOverloaded },
        .{ .status = 529, .expect_retried = true, .expect_error = error.ServerOverloaded },
        .{ .status = 400, .expect_retried = false, .expect_error = error.HttpStatusCode },
        .{ .status = 401, .expect_retried = false, .expect_error = error.AuthenticationFailed },
        .{ .status = 402, .expect_retried = false, .expect_error = error.InsufficientBalance },
        .{ .status = 403, .expect_retried = false, .expect_error = error.AuthenticationFailed },
        .{
            .status = 404,
            .expect_retried = false,
            .expect_error = error.ModelNotFound,
            .body = "{\"error\":{\"message\":\"model not found\"}}",
        },
        .{ .status = 413, .expect_retried = false, .expect_error = error.RequestTooLarge },
        .{ .status = 422, .expect_retried = false, .expect_error = error.HttpStatusCode },
        .{ .status = 429, .expect_retried = false, .expect_error = error.RateLimited },
    };

    for (rows) |row| {
        var stand_in: RetryStandIn = .{
            .script = &.{.{ .status = row.status, .body = row.body }},
            .max_requests = 4,
        };
        try stand_in.start();
        defer stand_in.stop();
        const base = try stand_in.url(alloc, "");
        defer alloc.free(base);

        // Budget 2 -> at most three attempts. A retried row must spend them;
        // a surfaced row must stop at one.
        const result = driveAdapterSend(alloc, base, 2);
        if (result) |_| {
            std.log.err("status {d} unexpectedly succeeded", .{row.status});
            return error.TestUnexpectedResult;
        } else |err| {
            if (err != row.expect_error) {
                std.log.err("status {d}: expected {t}, got {t}", .{ row.status, row.expect_error, err });
                return error.TestUnexpectedResult;
            }
        }
        const n = stand_in.requestCount();
        if (row.expect_retried) {
            if (n != 3) {
                std.log.err("status {d}: expected 3 attempts, saw {d}", .{ row.status, n });
                return error.TestUnexpectedResult;
            }
            // A retry is only legitimate because the FAILURE is transient, not
            // because the request changed -- so an identical body is expected
            // here, and is exactly what makes the 400 row above a defect.
            try testing.expect(stand_in.allBodiesIdentical());
        } else if (n != 1) {
            std.log.err("status {d}: expected 1 attempt, saw {d}", .{ row.status, n });
            return error.TestUnexpectedResult;
        }
    }
}

test "retry table: the server's x-should-retry overrides this client's table, both ways" {
    const alloc = testing.allocator;
    // "If the response has an `x-should-retry` header (true or false), the SDK
    // follows it." A 400 the server says to retry IS retried...
    {
        var stand_in: RetryStandIn = .{
            .script = &.{.{ .status = 400, .headers = &.{"x-should-retry: true"} }},
            .max_requests = 4,
        };
        try stand_in.start();
        defer stand_in.stop();
        const base = try stand_in.url(alloc, "");
        defer alloc.free(base);
        try testing.expectError(error.HttpStatusCode, driveAdapterSend(alloc, base, 2));
        try testing.expectEqual(@as(usize, 3), stand_in.requestCount());
    }

    // ...and a 408, which the row test above proves IS retried by default, is
    // stopped dead by the same header. That direction needs a class the client
    // would otherwise have retried, or the header would be doing nothing:
    // `shouldRetryHttpErrorWithHeaders` keeps one carve-out on `false` (a
    // genuine overload or transport fault still retries), and 408 is outside
    // it.
    {
        var stand_in: RetryStandIn = .{
            .script = &.{.{ .status = 408, .headers = &.{"x-should-retry: false"} }},
            .max_requests = 4,
        };
        try stand_in.start();
        defer stand_in.stop();
        const base = try stand_in.url(alloc, "");
        defer alloc.free(base);
        try testing.expectError(error.ConnectionTimeout, driveAdapterSend(alloc, base, 2));
        try testing.expectEqual(@as(usize, 1), stand_in.requestCount());
    }
}

test "retry table: an attempt with no response is not judged by the previous one's headers" {
    const alloc = testing.allocator;
    // The header stash is what `x-should-retry` and `retry-after` are read
    // from, and it is filled only by a >= 400 RESPONSE. An attempt that never
    // got one -- connection refused, connection timed out, curl itself failed
    // -- therefore has to be judged on an EMPTY header set, or the PREVIOUS
    // attempt's verdict silently decides it.
    //
    // Scripted as the real sequence: a 503 whose `x-should-retry: false` is
    // obeyed-with-the-overload-carve-out (so the loop does come back), then a
    // peer that is simply gone. The `false` carve-out covers
    // `ServerOverloaded` / `HttpTransport` and NOT the connection errors, so a
    // surviving header aborted the loop on the very class the header-less
    // table retries unconditionally -- one retry instead of two, and a
    // transport blip reported as a hard failure.
    //
    // The TIMING half of the same staleness (a `retry-after: 60` from the 503
    // applied to the later transport fault, turning a 100-200ms backoff into
    // the one-minute ceiling) is pinned by `providers/common.zig`'s "the
    // error-response header stash is per attempt" test: scripting it here
    // would make this test PAY the minute.
    const Sink = struct {
        var count: usize = 0;
        var statuses: [8]u16 = @splat(0);
        fn onRetry(_: ?*anyopaque, event: common.RetryEvent) void {
            if (count < statuses.len) statuses[count] = event.error_status;
            count += 1;
        }
    };
    Sink.count = 0;
    Sink.statuses = @splat(0);
    common.setGlobalRetryEventCallback(.{ .ctx = null, .on_retry = Sink.onRetry });
    defer common.setGlobalRetryEventCallback(null);

    var stand_in: RetryStandIn = .{
        .script = &.{.{ .status = 503, .headers = &.{"x-should-retry: false"} }},
        // One answered request, then the listener goes away: attempts 2 and 3
        // are refused by the kernel, which is curl exit 7 ->
        // `error.ConnectionRefused` and costs no wall time at all.
        .listen_until = 1,
        .max_requests = 4,
    };
    try stand_in.start();
    defer stand_in.stop();

    const base = try stand_in.url(alloc, "");
    defer alloc.free(base);

    try testing.expectError(error.ConnectionRefused, driveAdapterSend(alloc, base, 2));
    // One request reached the server; the two refused attempts never did, so
    // the witness is the retry the adapter announced for each.
    try testing.expectEqual(@as(usize, 1), stand_in.requestCount());
    try testing.expectEqual(@as(usize, 2), Sink.count);
    // And each retry event names the status of the attempt behind IT: the 503,
    // then 0 for "this attempt got no HTTP response" -- the same per-attempt
    // fact the headers now have to agree with.
    try testing.expectEqual(@as(u16, 503), Sink.statuses[0]);
    try testing.expectEqual(@as(u16, 0), Sink.statuses[1]);
}

test "retry table: a retried row stops once the budget is spent, and a later 200 wins" {
    const alloc = testing.allocator;
    // The budget is a ceiling on ATTEMPTS, not a suggestion: budget 1 means
    // two requests and then the error, whatever the status.
    {
        var stand_in: RetryStandIn = .{ .script = &.{.{ .status = 503 }}, .max_requests = 4 };
        try stand_in.start();
        defer stand_in.stop();
        const base = try stand_in.url(alloc, "");
        defer alloc.free(base);
        try testing.expectError(error.ServerOverloaded, driveAdapterSend(alloc, base, 1));
        try testing.expectEqual(@as(usize, 2), stand_in.requestCount());
    }

    // And a transient failure really does recover: 503, 503, 200.
    {
        var stand_in: RetryStandIn = .{ .script = &.{
            .{ .status = 503 },
            .{ .status = 503 },
            .{ .status = 200, .body = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}" },
        }, .max_requests = 4 };
        try stand_in.start();
        defer stand_in.stop();
        const base = try stand_in.url(alloc, "");
        defer alloc.free(base);
        try driveAdapterSend(alloc, base, 3);
        try testing.expectEqual(@as(usize, 3), stand_in.requestCount());
    }
}

test "retry table: a server-supplied retry-after is obeyed and a hostile one is clamped" {
    const alloc = testing.allocator;
    // The header the client must obey rather than guess over. Asserted on the
    // DECISION rather than by sleeping: the wait itself is the one thing a
    // test must not pay for, and `adapterRetryDelayMs` is the single place
    // every adapter's loop now computes it.
    const retry_after_2s = [_]common.HeaderPair{.{ .name = "retry-after", .value = "2" }};
    try testing.expectEqual(@as(u64, 2000), common.adapterRetryDelayMs(&retry_after_2s, 0, null));
    // ...on every attempt, not just the first: the header outranks the whole
    // computed schedule, so it does not drift upward with the attempt count.
    try testing.expectEqual(@as(u64, 2000), common.adapterRetryDelayMs(&retry_after_2s, 5, null));

    // A day-long retry-after must not be able to park the turn.
    const hostile = [_]common.HeaderPair{.{ .name = "retry-after", .value = "86400" }};
    try testing.expectEqual(
        common.ADAPTER_RETRY_DELAY_CEILING_MS,
        common.adapterRetryDelayMs(&hostile, 0, null),
    );

    // With no timing header the client's own exponential schedule applies,
    // and it is SPREAD: the computed value is the floor and +25% of it the
    // ceiling, so a fleet of clients that failed on the same provider hiccup
    // does not come back on the same millisecond. Asserted as a RANGE, because
    // the jitter is real randomness -- an exact-value assertion here would be
    // asserting that it is absent. (`core/backoff.zig` has the exhaustive test
    // of the arithmetic itself.)
    for (0..24) |attempt| {
        const doubled = std.math.shl(u64, common.ADAPTER_RETRY_BASE_MS, @min(attempt, 20));
        const floor = @min(doubled, common.ADAPTER_RETRY_MAX_MS);
        const ceiling = floor + floor / backoff.JITTER_DIVISOR;
        const got = common.adapterRetryDelayMs(&.{}, @intCast(attempt), null);
        if (got < floor or got > ceiling) {
            std.log.err("attempt {d}: {d}ms outside [{d}, {d}]", .{ attempt, got, floor, ceiling });
            return error.TestUnexpectedResult;
        }
    }
    // And it really is exponential and really is capped -- not linear, not
    // unbounded. The doubling has to be visible past the jitter band.
    try testing.expect(common.adapterRetryDelayMs(&.{}, 6, null) > common.adapterRetryDelayMs(&.{}, 0, null) * 8);
    try testing.expect(common.adapterRetryDelayMs(&.{}, 30, null) <= common.ADAPTER_RETRY_MAX_MS * 5 / 4);
    _ = &alloc;
}

test "retry table: an operator's 529 base reaches an adapter's own send loop" {
    // Seven of the eight adapters retry `error.ServerOverloaded` inside their
    // own `send` loop -- `shouldRetryHttpError` lists it as retriable and only
    // `anthropic.zig` hands the first one straight up -- so on an openai /
    // azure / gemini / groq / deepseek / openrouter / local backend THIS is
    // the loop that rides out a capacity burst. An operator who sets
    // CLAUDE_CODE_OVERLOADED_RETRY_BASE_DELAY_MS to 10s and still gets a
    // retry ~100ms later has exactly the failure the variable exists to stop.
    //
    // Asserted on the computed wait rather than by sleeping: the wait is the
    // one thing a test must not pay for, and `adapterRetryDelayMs` is the
    // single place all eight loops compute it.
    try env_mod.setOverride(backoff.OVERLOAD_BASE_DELAY_ENV, "10000");
    defer env_mod.clearOverrides();

    // A range, not an exact value: the computed wait is spread by up to +25%,
    // and an exact assertion here would be asserting the jitter is absent.
    const pinned = common.adapterRetryDelayMs(&.{}, 0, error.ServerOverloaded);
    try testing.expect(pinned >= 10_000);
    try testing.expect(pinned <= 10_000 + 10_000 / backoff.JITTER_DIVISOR);

    // The pin is the base of a schedule, not a flat wait: it still doubles.
    const second = common.adapterRetryDelayMs(&.{}, 1, error.ServerOverloaded);
    try testing.expect(second >= 20_000);

    // The top of the operator window (32s) is above this loop's own 30s cap,
    // and a cap under the base would come back SHORTER than what was asked
    // for. It must also stay under the single-wait ceiling.
    try env_mod.setOverride(backoff.OVERLOAD_BASE_DELAY_ENV, "32000");
    const top = common.adapterRetryDelayMs(&.{}, 0, error.ServerOverloaded);
    try testing.expect(top >= backoff.OVERLOAD_BASE_DELAY_MAX_MS);
    try testing.expect(top <= common.ADAPTER_RETRY_DELAY_CEILING_MS);

    // Only the overload class moves. The variable is named for the 529, and a
    // 500 or a transport fault is not what the operator slowed down.
    for ([_]anyerror{ error.HttpTransport, error.ConnectionTimeout, error.RateLimited }) |other| {
        const got = common.adapterRetryDelayMs(&.{}, 0, other);
        try testing.expect(got <= common.ADAPTER_RETRY_BASE_MS + common.ADAPTER_RETRY_BASE_MS / backoff.JITTER_DIVISOR);
    }

    // And a server-supplied wait still outranks the pin: `retry-after` is an
    // instruction, the pin is this client's own guess at one.
    const retry_after_2s = [_]common.HeaderPair{.{ .name = "retry-after", .value = "2" }};
    try testing.expectEqual(
        @as(u64, 2000),
        common.adapterRetryDelayMs(&retry_after_2s, 0, error.ServerOverloaded),
    );
}

test "retry table: a stream that already produced output is never re-sent" {
    // The idempotence row. A model request is NOT idempotent once the
    // generation has started: re-POSTing it pays for the whole completion a
    // second time and throws away what the user can already see. So a stream
    // that stalled AFTER producing bytes takes a different path from every
    // other failure -- `classifyStreamResult`'s `.partial` branch keeps the
    // bytes, marks the turn truncated, and returns SUCCESS so no layer above
    // can retry it. A stream that produced NOTHING has nothing to salvage and
    // is an ordinary transport error (pinned in `transport_timeout_tests`).
    //
    // Asserted on the classifier, because that is where the decision is: a
    // test that stalled a real socket would be asserting curl's timing.
    const partial = "data: {\"choices\":[{\"delta\":{\"content\":\"half an ans\"}}]}\n\n";
    switch (common.classifyStreamResult(28, partial)) {
        .partial => |body| try testing.expectEqualStrings(partial, body),
        else => {
            std.log.err("a stalled stream WITH output must be salvaged, not re-sent", .{});
            return error.TestUnexpectedResult;
        },
    }
    // Nothing produced: a retry duplicates no work, so it stays an error the
    // retry table may act on.
    switch (common.classifyStreamResult(28, "")) {
        .transport => |err| try testing.expectEqual(error.ConnectionTimeout, err),
        else => {
            std.log.err("a stalled stream with NO output must stay a transport error", .{});
            return error.TestUnexpectedResult;
        },
    }
}

// ---------------------------------------------------------------------------
// (a) Request-body validity, against a server that actually checks.
// ---------------------------------------------------------------------------

/// A loopback server that validates what it is sent the way the OpenAI-shaped
/// server behind the live 400 does: the body must be valid UTF-8 and must parse
/// as JSON, and `messages[].content` must be a STRING or an array of objects --
/// never the array of byte integers `std.json.fmt` produced for a slice that
/// was not valid UTF-8. Anything else gets a 400 with the reason, so the test
/// reads like the server's own complaint rather than a Zig assertion.
const BodyValidatingStandIn = struct {
    server: std.Io.net.Server = undefined,
    port: u16 = 0,
    thread: ?std.Thread = null,
    rejected: ?[]u8 = null,
    accepted: usize = 0,
    /// Set by `stop()` before it wakes the serving thread; see
    /// `RetryStandIn.wakeServingThread` for why the wake-up is a connection
    /// and not a close.
    stopping: std.atomic.Value(bool) = .init(false),

    fn start(self: *BodyValidatingStandIn) !void {
        const loopback_any_port: std.Io.net.IpAddress = .{
            .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 },
        };
        self.server = try loopback_any_port.listen(rt.io, .{ .reuse_address = true });
        self.port = self.server.socket.address.ip4.port;
        if (self.port == 0) return error.EphemeralPortNotResolved;
        self.thread = try std.Thread.spawn(.{}, serveOne, .{self});
    }

    fn stop(self: *BodyValidatingStandIn) void {
        // Wake, join, then close -- the serving thread owns the listener while
        // it runs, and a close is not a portable wake-up for a blocked
        // `accept`.
        self.stopping.store(true, .release);
        const loopback: std.Io.net.IpAddress = .{
            .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port },
        };
        if (loopback.connect(rt.io, .{ .mode = .stream })) |poke| poke.close(rt.io) else |_| {}
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.server.deinit(rt.io);
        if (self.rejected) |r| testing.allocator.free(r);
        self.rejected = null;
    }

    fn serveOne(self: *BodyValidatingStandIn) void {
        const conn = self.server.accept(rt.io) catch return;
        defer conn.close(rt.io);
        // `stop()`'s wake-up connection is not a request, so it must not be
        // validated or counted.
        if (self.stopping.load(.acquire)) return;

        var buf: [1 << 20]u8 = undefined;
        var len: usize = 0;
        var body_start: ?usize = null;
        var content_length: usize = 0;
        while (len < buf.len) {
            if (body_start) |bs| {
                if (len - bs >= content_length) break;
            } else if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |at| {
                body_start = at + 4;
                content_length = RetryStandIn.parseContentLength(buf[0..at]) orelse 0;
                if (len - (at + 4) >= content_length) break;
            }
            var into: [1][]u8 = .{buf[len..]};
            const n = conn.read(rt.io, &into) catch break;
            if (n == 0) break;
            len += n;
        }
        const body = if (body_start) |bs| buf[bs..@min(len, bs + content_length)] else buf[0..0];

        const complaint = validate(body);
        if (complaint) |why| {
            self.rejected = testing.allocator.dupe(u8, why) catch null;
        } else {
            self.accepted += 1;
        }

        var unbuffered: [0]u8 = undefined;
        var sw = conn.writer(rt.io, &unbuffered);
        const w = &sw.interface;
        const payload = if (complaint != null)
            "{\"object\":\"error\",\"message\":\"invalid request body\"}"
        else
            "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}";
        w.print(
            "HTTP/1.1 {d} Scripted\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
            .{ @as(u16, if (complaint != null) 400 else 200), payload.len, payload },
        ) catch {};
    }

    /// null when the body is acceptable, else the reason.
    fn validate(body: []const u8) ?[]const u8 {
        if (body.len == 0) return "empty body";
        if (!std.unicode.utf8ValidateSlice(body)) return "body is not valid UTF-8";
        var parsed = rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, body, .{}) catch
            return "body is not valid JSON";
        defer parsed.deinit();
        if (parsed.value != .object) return "body is not a JSON object";
        const messages = parsed.value.object.get("messages") orelse return null;
        if (messages != .array) return "messages is not an array";
        for (messages.array.items) |m| {
            if (m != .object) return "a message is not an object";
            const content = m.object.get("content") orelse continue;
            switch (content) {
                .string, .null => {},
                // The live rejection, in the server's own words: "Input should
                // be a valid dictionary [type=dict_type, input_value=36,
                // input_type=int]" -- 36 being the first byte of the tool
                // result that had been serialised as a byte array.
                .array => |parts| for (parts.items) |p| {
                    if (p != .object) return "message content is an array of non-objects";
                },
                else => return "message content is neither a string nor an array",
            }
        }
        return null;
    }

    fn url(self: *const BodyValidatingStandIn, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}{s}", .{ self.port, path });
    }
};

test "the body a tool result with a stray byte produces is accepted by a strict server" {
    // End to end through the real transport: build the request the way the
    // OpenAI-shaped adapters do, POST it, and let a server that checks the
    // body decide. Before the encoder fix the same call came back 400 with
    // "message content is an array of non-objects" -- which is the local
    // spelling of the vLLM validator's `dict_type / input_value=36` error.
    const alloc = testing.allocator;

    const tool_output = "A\xe6B\n\"quoted\", semi; \xe6\x97\xa5\xe6\x9c\xac\x00\x1b\xed\xa0\x80";
    const msgs = [_]wire_protocol.Message{
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "cat the file" } }} },
        .{ .role = "assistant", .content = &.{
            .{ .tool_use = .{ .id = "call_1", .name = "Bash", .input = "{\"command\":\"cat -et f\"}" } },
        } },
        .{ .role = "user", .content = &.{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = tool_output, .is_error = false } },
            .{ .text = .{ .text = tool_output } },
        } },
    };

    var body = std_io.StringBuilder.init(alloc);
    defer body.deinit();
    // `writeMultiTurnMessages` writes the ARRAY only, exactly as each adapter
    // splices it in behind its own `"messages":` key.
    try body.writer().writeAll("{\"model\":\"m\",\"messages\":");
    try common.writeMultiTurnMessages(body.writer(), &types.ModelRequest{
        .model = "m",
        .prompt = "go",
        .system_prompt = "you are a test",
        .max_output_tokens = 64,
        .wire_messages = &msgs,
    });
    try body.writer().writeAll("}");

    var stand_in: BodyValidatingStandIn = .{};
    try stand_in.start();
    defer stand_in.stop();
    const url = try stand_in.url(alloc, "/v1/chat/completions");
    defer alloc.free(url);

    const result = common.callHttpWithHeadersForGeneration(alloc, .POST, url, &.{}, body.items(), 5000);
    if (result) |ok| {
        defer ok.deinit(alloc);
        if (stand_in.rejected) |why| {
            std.log.err("strict server rejected the body: {s}", .{why});
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(@as(u16, 200), ok.status_code);
    } else |err| {
        std.log.err("request failed: {t} (server said: {s})", .{ err, stand_in.rejected orelse "nothing" });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(usize, 1), stand_in.accepted);
}

test "the strict stand-in really would have caught the old encoder" {
    // A test whose stand-in cannot fail proves nothing, so this feeds it the
    // exact shape the old `std.json.fmt` produced -- `"content":[65,230,66]`
    // -- and requires a complaint. This is the one place the defective output
    // is written down, as a literal, rather than produced.
    const bad = "{\"model\":\"m\",\"messages\":[{\"role\":\"tool\",\"content\":[65,230,66]}]}";
    const why = BodyValidatingStandIn.validate(bad) orelse {
        std.log.err("the strict stand-in accepted a byte-integer content array", .{});
        return error.TestUnexpectedResult;
    };
    try testing.expect(std.mem.indexOf(u8, why, "non-objects") != null);

    // And a body that is merely not valid UTF-8 inside an otherwise fine JSON
    // string -- the failure mode `encodeJsonStringChars` produced -- is caught
    // too, since RFC 8259 §8.1 requires the document to be valid UTF-8.
    const bad_utf8 = "{\"model\":\"m\",\"messages\":[{\"role\":\"tool\",\"content\":\"A\xe6B\"}]}";
    const why2 = BodyValidatingStandIn.validate(bad_utf8) orelse {
        std.log.err("the strict stand-in accepted an invalid-UTF-8 body", .{});
        return error.TestUnexpectedResult;
    };
    try testing.expect(std.mem.indexOf(u8, why2, "UTF-8") != null);

    // Sanity: the good shapes pass, so the validator is not just always angry.
    try testing.expect(BodyValidatingStandIn.validate(
        "{\"model\":\"m\",\"messages\":[{\"role\":\"tool\",\"content\":\"A\\ufffdB\"}]}",
    ) == null);
    try testing.expect(BodyValidatingStandIn.validate(
        "{\"model\":\"m\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}]}",
    ) == null);
    _ = extractors;
}
