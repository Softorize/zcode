//! A tiny loopback HTTP server for transport tests: it answers each request
//! with the next canned response and records what it was sent. Two of them --
//! one on `127.0.0.1`, one reached as `localhost` -- are two ORIGINS on one
//! machine, which is how the redirect tests prove a request never crossed
//! from one to the other without touching any network.
//!
//! Test-only. Nothing in a production path imports this file.

const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("../core/std_io.zig");

pub const max_responses = 4;

pub const Stub = struct {
    server: std.Io.net.Server,
    port: u16,
    hits: std.atomic.Value(u32) = .init(0),
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    responses: [max_responses][]const u8 = @splat(""),
    response_count: usize = 0,
    /// Every request received, concatenated (headers and body), capped.
    seen: [32 * 1024]u8 = undefined,
    seen_len: usize = 0,
    closed: bool = false,

    /// Bind 127.0.0.1 on a kernel-chosen port. Responses are added with
    /// `respond` (formatted, so they can name another stub's port) before
    /// `start`; past the last one, the last is repeated.
    pub fn init(self: *Stub) !void {
        const any: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
        self.* = .{ .server = try any.listen(rt.io, .{ .reuse_address = true }), .port = 0 };
        self.port = self.server.socket.address.ip4.port;
        if (self.port == 0) return error.EphemeralPortNotResolved;
    }

    pub fn respond(self: *Stub, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        if (self.response_count == max_responses) return error.TooManyResponses;
        self.responses[self.response_count] = try std.fmt.allocPrint(allocator, fmt, args);
        self.response_count += 1;
    }

    pub fn start(self: *Stub) !void {
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    /// Stop the thread and close the socket. After this, `hits` and `seenText`
    /// are stable. Idempotent, so a test can `defer` it and still call it
    /// before reading what the stub saw.
    pub fn deinit(self: *Stub, allocator: std.mem.Allocator) void {
        if (self.closed) return;
        self.closed = true;
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        self.server.deinit(rt.io);
        for (self.responses[0..self.response_count]) |r| allocator.free(r);
    }

    pub fn hitCount(self: *Stub) u32 {
        return self.hits.load(.acquire);
    }

    pub fn seenText(self: *const Stub) []const u8 {
        return self.seen[0..self.seen_len];
    }

    fn serve(self: *Stub) void {
        while (!self.stop_flag.load(.acquire)) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 50) catch return;
            if (ready == 0) continue;
            const stream = self.server.accept(rt.io) catch continue;
            defer stream.close(rt.io);
            self.handle(stream);
        }
    }

    fn handle(self: *Stub, stream: std.Io.net.Stream) void {
        var buf: [16 * 1024]u8 = undefined;
        var len: usize = 0;
        var deadline: u32 = 40; // x 50ms
        while (len < buf.len and deadline > 0) {
            var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 50) catch break;
            if (ready == 0) {
                deadline -= 1;
                continue;
            }
            const n = std.posix.read(stream.socket.handle, buf[len..]) catch break;
            if (n == 0) break;
            len += n;
            if (requestComplete(buf[0..len])) break;
        }
        const index = self.hits.fetchAdd(1, .acq_rel);
        const room = self.seen.len - self.seen_len;
        const take = @min(room, len);
        @memcpy(self.seen[self.seen_len..][0..take], buf[0..take]);
        self.seen_len += take;
        if (self.response_count == 0) return;
        const response = self.responses[@min(index, self.response_count - 1)];
        std_io.streamWriteAll(stream, response) catch {};
    }
};

fn requestComplete(bytes: []const u8) bool {
    const head_end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return false;
    const head = bytes[0..head_end];
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
            const n = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t"), 10) catch return true;
            return bytes.len >= head_end + 4 + n;
        }
    }
    return true;
}
