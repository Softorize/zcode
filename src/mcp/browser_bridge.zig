const std = @import("std");
const clock = @import("../core/clock.zig");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const build_options = @import("build_options");
const websocket = @import("websocket.zig");
const mcp_client = @import("client.zig");
const rng = @import("../core/rng.zig");
const paths = @import("../core/paths.zig");
const comptime_str = @import("../core/comptime_str.zig");

const WS_RESPONSE_TIMEOUT_MS: i32 = 30_000;
const UPGRADE_BUF_SIZE: usize = 4096;
/// How long a new connection may take to send its upgrade request. A peer
/// that connects and says nothing is dropped after this, so it cannot wedge
/// the accept loop.
const UPGRADE_READ_TIMEOUT_MS: i32 = 5_000;
/// Pins the one extension allowed to connect, as `chrome-extension://<id>`.
pub const extension_id_env = "ZCODE_CHROME_EXTENSION_ID";
/// The per-run credential file, under the zcode home, while the bridge runs.
pub const token_file_name = "chrome-bridge.json";

pub const BrowserBridge = struct {
    allocator: std.mem.Allocator,
    port: u16,
    server: ?std.Io.net.Server,
    conn: ?std.Io.net.Stream,
    conn_mutex: std.Io.Mutex,
    accept_thread: ?std.Thread,
    shutdown: std.atomic.Value(bool),
    initialized: bool,
    next_id: i64,
    /// Per-run secret an extension must present (`?token=` on the upgrade
    /// request). Hex of 32 bytes from the OS CSPRNG.
    token: [64]u8,
    /// Where `start` published the port and token (0600), removed by `stop`.
    token_path: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, port: u16) BrowserBridge {
        var raw: [32]u8 = undefined;
        rng.secureBytes(&raw);
        var token: [64]u8 = undefined;
        _ = std.fmt.bufPrint(&token, "{x}", .{&raw}) catch unreachable;
        return .{
            .allocator = allocator,
            .port = port,
            .server = null,
            .conn = null,
            .conn_mutex = .init,
            .accept_thread = null,
            .shutdown = std.atomic.Value(bool).init(false),
            .initialized = false,
            .next_id = 10,
            .token = token,
        };
    }

    pub fn deinit(self: *BrowserBridge) void {
        self.stop();
    }

    /// Bind TCP on 127.0.0.1:port and spawn the accept thread.
    pub fn start(self: *BrowserBridge) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port } };
        self.server = address.listen(rt.io, .{ .reuse_address = true }) catch |err| {
            std.log.err("Chrome bridge: failed to listen on port {d}: {s}", .{ self.port, @errorName(err) });
            return err;
        };
        self.publishToken() catch |err| {
            // Without the file no extension can learn the token, so nothing can
            // connect: fail closed, and say why.
            std.log.warn("Chrome bridge: could not write {s} ({s}); no extension will be able to connect", .{ token_file_name, @errorName(err) });
        };
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    /// Write `{"port":N,"token":"..."}` to `<zcode home>/chrome-bridge.json`,
    /// 0600, atomically: the one place a companion (a native-messaging host)
    /// can read the per-run credential from. Another local user cannot read
    /// it, and a web page cannot read files at all.
    fn publishToken(self: *BrowserBridge) !void {
        var path_set = try paths.resolve(self.allocator);
        defer path_set.deinit(self.allocator);
        try paths.ensureDir(path_set.zcode_home);
        const target = try std.fs.path.join(self.allocator, &.{ path_set.zcode_home, token_file_name });
        errdefer self.allocator.free(target);
        const body = try std.fmt.allocPrint(self.allocator, "{{\"port\":{d},\"token\":\"{s}\"}}\n", .{ self.port, &self.token });
        defer self.allocator.free(body);
        const tmp = try std.fmt.allocPrint(self.allocator, "{s}.tmp.{d}", .{ target, clock.nowNanos() });
        defer self.allocator.free(tmp);
        {
            const file = try std.Io.Dir.createFileAbsolute(rt.io, tmp, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
            defer file.close(rt.io);
            try file.writeStreamingAll(rt.io, body);
        }
        try std.Io.Dir.renameAbsolute(tmp, target, rt.io);
        self.token_path = target;
    }

    /// Signal shutdown, close server socket, join accept thread.
    pub fn stop(self: *BrowserBridge) void {
        self.shutdown.store(true, .release);

        // Close any active connection
        self.conn_mutex.lockUncancelable(rt.io);
        if (self.conn) |conn| {
            websocket.writeCloseFrame(conn) catch {};
            conn.close(rt.io);
            self.conn = null;
            self.initialized = false;
        }
        self.conn_mutex.unlock(rt.io);

        self.wakeAcceptLoop();

        // Join the accept thread
        if (self.accept_thread) |thread| {
            thread.join();
            self.accept_thread = null;
        }

        if (self.server) |*server| {
            server.deinit(rt.io);
            self.server = null;
        }

        if (self.token_path) |path| {
            std.Io.Dir.deleteFileAbsolute(rt.io, path) catch {};
            self.allocator.free(path);
            self.token_path = null;
        }
    }

    pub fn isConnected(self: *BrowserBridge) bool {
        self.conn_mutex.lockUncancelable(rt.io);
        defer self.conn_mutex.unlock(rt.io);
        return self.conn != null and self.initialized;
    }

    /// Discover tools from the Chrome extension via MCP tools/list.
    pub fn listTools(self: *BrowserBridge) ![]mcp_client.ToolInfo {
        self.conn_mutex.lockUncancelable(rt.io);
        defer self.conn_mutex.unlock(rt.io);

        const conn = self.conn orelse return error.NotConnected;
        if (!self.initialized) return error.NotInitialized;

        const id = self.nextId();
        const req_json = try mcp_client.encodeJsonAlloc(self.allocator, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "tools/list",
            .params = .{},
        });
        defer self.allocator.free(req_json);

        websocket.writeTextFrame(conn, req_json) catch |err| {
            self.resetConnection();
            return err;
        };

        const resp = self.readJsonResponse(conn, id) catch |err| {
            self.resetConnection();
            return err;
        };
        defer self.allocator.free(resp);

        return mcp_client.parseToolsResponse(self.allocator, resp);
    }

    /// Invoke a tool on the Chrome extension via MCP tools/call.
    pub fn invoke(self: *BrowserBridge, tool_name: []const u8, args_json: []const u8) ![]u8 {
        self.conn_mutex.lockUncancelable(rt.io);
        defer self.conn_mutex.unlock(rt.io);

        const conn = self.conn orelse return self.allocator.dupe(u8, "Chrome bridge: not connected");
        if (!self.initialized) return self.allocator.dupe(u8, "Chrome bridge: not initialized");

        const id = self.nextId();

        // Build the JSON-RPC request with raw arguments
        var buf = std_io.StringBuilder.init(self.allocator);
        defer buf.deinit();
        const writer = buf.writer();
        try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writer.print("{d}", .{id});
        try writer.writeAll(",\"method\":\"tools/call\",\"params\":{\"name\":\"");
        try writer.writeAll(tool_name);
        try writer.writeAll("\",\"arguments\":");
        if (args_json.len > 0 and args_json[0] == '{') {
            try writer.writeAll(args_json);
        } else {
            try writer.writeAll("{}");
        }
        try writer.writeAll("}}");

        websocket.writeTextFrame(conn, buf.items()) catch |err| {
            self.resetConnection();
            return std.fmt.allocPrint(self.allocator, "Chrome bridge: write error: {s}", .{@errorName(err)});
        };

        const resp = self.readJsonResponse(conn, id) catch |err| {
            self.resetConnection();
            return std.fmt.allocPrint(self.allocator, "Chrome bridge: read error: {s}", .{@errorName(err)});
        };
        defer self.allocator.free(resp);

        return mcp_client.extractToolCallResultText(self.allocator, resp);
    }

    // --- Private methods ---

    fn nextId(self: *BrowserBridge) i64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    /// Reset connection state (caller must hold conn_mutex).
    fn resetConnection(self: *BrowserBridge) void {
        if (self.conn) |conn| {
            conn.close(rt.io);
        }
        self.conn = null;
        self.initialized = false;
    }

    fn wakeAcceptLoop(self: *BrowserBridge) void {
        if (self.server == null or self.accept_thread == null) return;
        const address: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port } };
        const stream = std.Io.net.IpAddress.connect(&address, rt.io, .{ .mode = .stream }) catch return;
        stream.close(rt.io);
    }

    /// Read one complete WebSocket text message from a connected client, handling
    /// fragmentation per RFC 6455 §5.4 and interleaved control frames. Caller owns
    /// the returned buffer. The full reassembled payload is validated as UTF-8
    /// per RFC 6455 §8.1; invalid sequences fail the read with InvalidUtf8.
    fn readTextMessage(self: *BrowserBridge, conn: std.Io.net.Stream, timeout_ms: i32) ![]u8 {
        var out = std_io.StringBuilder.init(self.allocator);
        errdefer out.deinit();
        var saw_text = false;

        while (true) {
            var frame = try websocket.readFrame(self.allocator, conn, timeout_ms, .server);
            defer frame.deinit(self.allocator);

            switch (frame.opcode) {
                .ping => {
                    websocket.writePongFrame(conn, frame.payload) catch {};
                    continue;
                },
                .pong => continue,
                .close => return error.ConnectionClosed,
                .text => {
                    if (saw_text) return error.InterleavedDataFrame;
                    saw_text = true;
                    try out.appendSlice(frame.payload);
                    if (frame.fin) {
                        if (!std.unicode.utf8ValidateSlice(out.items())) return error.InvalidUtf8;
                        return out.toOwnedSlice();
                    }
                },
                .binary => {
                    // We don't consume binary messages here; drain and ignore.
                    if (frame.fin) continue;
                    // Enter "dropping" mode until FIN arrives.
                    while (true) {
                        var next = try websocket.readFrame(self.allocator, conn, timeout_ms, .server);
                        defer next.deinit(self.allocator);
                        if (next.opcode == .continuation and next.fin) break;
                        if (next.opcode == .close) return error.ConnectionClosed;
                    }
                    continue;
                },
                .continuation => {
                    if (!saw_text) return error.UnexpectedContinuationFrame;
                    try out.appendSlice(frame.payload);
                    if (frame.fin) {
                        if (!std.unicode.utf8ValidateSlice(out.items())) return error.InvalidUtf8;
                        return out.toOwnedSlice();
                    }
                },
                else => return error.InvalidOpcode,
            }
        }
    }

    /// Read WebSocket frames until we find a JSON-RPC response with the expected ID.
    /// Handles ping frames and fragmented messages automatically.
    fn readJsonResponse(self: *BrowserBridge, conn: std.Io.net.Stream, expected_id: i64) ![]u8 {
        var attempts: usize = 0;
        while (attempts < 32) : (attempts += 1) {
            const payload = try self.readTextMessage(conn, WS_RESPONSE_TIMEOUT_MS);
            var release = true;
            defer if (release) self.allocator.free(payload);

            var parsed = rt.json_safe.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch continue;
            defer parsed.deinit();

            if (parsed.value == .object) {
                if (parsed.value.object.get("id")) |idv| {
                    if (idv == .integer and idv.integer == expected_id) {
                        release = false;
                        return payload;
                    }
                }
            }
        }

        return error.ResponseTimeout;
    }

    /// Background thread: accept incoming connections and perform WS + MCP handshake.
    fn acceptLoop(self: *BrowserBridge) void {
        while (!self.shutdown.load(.acquire)) {
            var server = self.server orelse break;

            var poll_fds = [_]std.posix.pollfd{.{
                .fd = server.socket.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&poll_fds, 250) catch |err| {
                if (self.shutdown.load(.acquire)) break;
                std.log.warn("Chrome bridge: poll error: {s}", .{@errorName(err)});
                clock.sleepNanos(250 * std.time.ns_per_ms);
                continue;
            };
            if (ready == 0) continue;

            const conn_result = server.accept(rt.io);
            const accepted = conn_result catch |err| {
                if (self.shutdown.load(.acquire)) break;
                std.log.warn("Chrome bridge: accept error: {s}", .{@errorName(err)});
                // Backoff to prevent spinning on persistent errors
                clock.sleepNanos(500 * std.time.ns_per_ms);
                continue;
            };

            if (self.shutdown.load(.acquire)) {
                accepted.close(rt.io);
                break;
            }

            // The current connection stays up until the new one has proved
            // itself: an unauthenticated peer used to evict the real extension
            // on accept, before a byte was read.
            const stream = accepted;
            if (!self.authenticateUpgrade(stream)) {
                stream.close(rt.io);
                continue;
            }

            // Perform MCP initialize handshake over WebSocket
            if (!self.performMcpHandshake(stream)) {
                stream.close(rt.io);
                std.log.warn("Chrome bridge: MCP handshake failed", .{});
                continue;
            }

            self.conn_mutex.lockUncancelable(rt.io);
            if (self.conn) |old_conn| {
                websocket.writeCloseFrame(old_conn) catch {};
                old_conn.close(rt.io);
            }
            self.conn = stream;
            self.initialized = true;
            self.conn_mutex.unlock(rt.io);
        }
    }

    /// Read the upgrade request (bounded by `UPGRADE_READ_TIMEOUT_MS`), check
    /// its Origin and token, and answer 101 or 403.
    fn authenticateUpgrade(self: *BrowserBridge, stream: std.Io.net.Stream) bool {
        var upgrade_buf: [UPGRADE_BUF_SIZE]u8 = undefined;
        var total: usize = 0;
        const deadline_ns = clock.monotonicNanos() + @as(u64, UPGRADE_READ_TIMEOUT_MS) * std.time.ns_per_ms;
        while (total < UPGRADE_BUF_SIZE) {
            const now = clock.monotonicNanos();
            if (now >= deadline_ns) return false;
            const remaining: i32 = @intCast((deadline_ns - now) / std.time.ns_per_ms + 1);
            const n = std_io.streamReadTimeout(stream, upgrade_buf[total..], remaining) catch return false;
            if (n == 0) return false;
            total += n;
            if (std.mem.indexOf(u8, upgrade_buf[0..total], "\r\n\r\n") != null) break;
        } else return false;

        const request = upgrade_buf[0..total];
        if (!upgradeAuthorized(request, &self.token, @import("../core/env.zig").getenv(extension_id_env))) {
            std_io.streamWriteAll(stream, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
            std.log.warn("Chrome bridge: refused a connection without the bridge token or a chrome-extension:// Origin", .{});
            return false;
        }
        const ws_key = websocket.parseUpgradeRequest(request) orelse return false;
        websocket.sendUpgradeResponse(stream, ws_key) catch return false;
        return true;
    }

    /// Send MCP initialize request and read the response, then send initialized notification.
    fn performMcpHandshake(self: *BrowserBridge, stream: std.Io.net.Stream) bool {
        const init_req = mcp_client.encodeJsonAlloc(self.allocator, .{
            .jsonrpc = "2.0",
            .id = 1,
            .method = "initialize",
            .params = .{
                .protocolVersion = "2024-11-05",
                .capabilities = .{},
                .clientInfo = .{ .name = "zcode", .version = build_options.app_version },
            },
        }) catch return false;
        defer self.allocator.free(init_req);

        websocket.writeTextFrame(stream, init_req) catch return false;

        // Read response (with shorter timeout for handshake)
        var attempts: usize = 0;
        while (attempts < 8) : (attempts += 1) {
            const payload = self.readTextMessage(stream, 10_000) catch return false;
            defer self.allocator.free(payload);

            var parsed = rt.json_safe.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch continue;
            defer parsed.deinit();

            if (parsed.value == .object) {
                if (parsed.value.object.get("id")) |idv| {
                    if (idv == .integer and idv.integer == 1) {
                        // Got initialize response, send initialized notification
                        const notif = mcp_client.encodeJsonAlloc(self.allocator, .{
                            .jsonrpc = "2.0",
                            .method = "notifications/initialized",
                            .params = .{},
                        }) catch return false;
                        defer self.allocator.free(notif);
                        websocket.writeTextFrame(stream, notif) catch return false;
                        return true;
                    }
                }
            }
        }

        return false;
    }
};

/// May this upgrade request become the bridge's peer?
///
/// Two things, both required. The `Origin` must be a Chrome extension -- a
/// browser always sends it on a WebSocket upgrade and a web page cannot forge
/// it, so `https://evil.example` is out -- and, when `pinned_id` is set
/// (`ZCODE_CHROME_EXTENSION_ID`), exactly that extension. And the request
/// target must carry `token=<the per-run token>`, which only a process that
/// can read the 0600 `chrome-bridge.json` knows: a local process can forge
/// an Origin, it cannot guess the token. Compared in constant time.
pub fn upgradeAuthorized(request: []const u8, token: []const u8, pinned_id: ?[]const u8) bool {
    const line_end = std.mem.indexOf(u8, request, "\r\n") orelse return false;
    const line = request[0..line_end];
    const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse return false;
    const last_space = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return false;
    if (last_space <= first_space) return false;
    const target = line[first_space + 1 .. last_space];
    const query = target[(std.mem.indexOfScalar(u8, target, '?') orelse return false) + 1 ..];
    var presented: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "token=")) presented = pair["token=".len..];
    }
    const got = presented orelse return false;
    if (got.len != token.len) return false;
    var diff: u8 = 0;
    for (got, token) |a, b| diff |= a ^ b;
    if (diff != 0) return false;

    const origin = headerValue(request, "Origin") orelse return false;
    const prefix = "chrome-extension://";
    if (origin.len <= prefix.len or !std.ascii.eqlIgnoreCase(origin[0..prefix.len], prefix)) return false;
    if (pinned_id) |id_raw| {
        const id = std.mem.trim(u8, id_raw, " \t\r\n");
        if (id.len > 0) {
            const host = std.mem.trimEnd(u8, origin[prefix.len..], "/");
            if (!std.mem.eql(u8, host, id)) return false;
        }
    }
    return true;
}

fn headerValue(request: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, request, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

const testing = std.testing;

test "NET-08: an upgrade needs the token AND a chrome-extension Origin" {
    const token = comptime_str.repeat("a", 64);
    const good = "GET /?token=" ++ token ++ " HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: chrome-extension://abcdefghijklmnop\r\nSec-WebSocket-Key: x\r\n\r\n";
    try testing.expect(upgradeAuthorized(good, token, null));
    try testing.expect(upgradeAuthorized(good, token, "abcdefghijklmnop"));
    // A pinned id that differs.
    try testing.expect(!upgradeAuthorized(good, token, "zzzzzzzzzzzzzzzz"));
    // A web page: right token is impossible for it, but even with one, the Origin is wrong.
    const page = "GET /?token=" ++ token ++ " HTTP/1.1\r\nOrigin: https://evil.example\r\n\r\n";
    try testing.expect(!upgradeAuthorized(page, token, null));
    // No Origin at all.
    try testing.expect(!upgradeAuthorized("GET /?token=" ++ token ++ " HTTP/1.1\r\nHost: x\r\n\r\n", token, null));
    // Missing or wrong token.
    try testing.expect(!upgradeAuthorized("GET / HTTP/1.1\r\nOrigin: chrome-extension://abc\r\n\r\n", token, null));
    try testing.expect(!upgradeAuthorized("GET /?token=" ++ comptime_str.repeat("b", 64) ++ " HTTP/1.1\r\nOrigin: chrome-extension://abc\r\n\r\n", token, null));
    try testing.expect(!upgradeAuthorized("GET /?token=aaa HTTP/1.1\r\nOrigin: chrome-extension://abc\r\n\r\n", token, null));
}

test "NET-08: a foreign connection is refused and the current peer stays" {
    var bridge = BrowserBridge.init(testing.allocator, 0);
    defer bridge.deinit();
    // Port 0 is not usable with this bridge's fixed-port listen; pick one.
    bridge.port = 19341;
    try bridge.start();
    const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 19341 } };

    // The token was published 0600 for a companion to read.
    // `stop` frees the bridge's own copy.
    const path = try testing.allocator.dupe(u8, bridge.token_path orelse return error.TestUnexpectedResult);
    defer testing.allocator.free(path);
    const published = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(published);
    try testing.expect(std.mem.indexOf(u8, published, &bridge.token) != null);

    // The real extension connects first and completes the MCP handshake.
    const good = try std.Io.net.IpAddress.connect(&addr, rt.io, .{ .mode = .stream });
    defer good.close(rt.io);
    var req_buf: [512]u8 = undefined;
    const upgrade = try std.fmt.bufPrint(&req_buf, "GET /?token={s} HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: chrome-extension://abcdefghijklmnop\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", .{&bridge.token});
    try std_io.streamWriteAll(good, upgrade);
    var head: [512]u8 = undefined;
    var head_len: usize = 0;
    while (std.mem.indexOf(u8, head[0..head_len], "\r\n\r\n") == null) {
        // One byte at a time: the first frame may arrive with the headers,
        // and what this read swallows, readFrame below waits for in vain.
        head_len += try std_io.streamReadTimeout(good, head[head_len..][0..1], 5_000);
    }
    try testing.expect(std.mem.startsWith(u8, head[0..head_len], "HTTP/1.1 101"));
    // RFC 6455's accept for that key: the bridge's 101 is one a browser accepts.
    try testing.expect(std.mem.indexOf(u8, head[0..head_len], "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != null);
    var init_frame = try websocket.readFrame(testing.allocator, good, 5_000, .client);
    init_frame.deinit(testing.allocator);
    var wbuf: [512]u8 = undefined;
    var gw = good.writer(rt.io, &wbuf);
    try websocket.writeClientTextFrame(&gw.interface, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    try gw.interface.flush();
    var waited: usize = 0;
    while (!bridge.isConnected() and waited < 100) : (waited += 1) clock.sleepNanos(50 * std.time.ns_per_ms);
    try testing.expect(bridge.isConnected());

    const evil = try std.Io.net.IpAddress.connect(&addr, rt.io, .{ .mode = .stream });
    defer evil.close(rt.io);
    try std_io.streamWriteAll(evil, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://evil.example\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n");
    var buf: [256]u8 = undefined;
    const n = try std_io.streamReadTimeout(evil, &buf, 5_000);
    try testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 403"));
    // The extension is still the peer.
    try testing.expect(bridge.isConnected());

    // A peer that connects and sends nothing does not wedge the loop: a
    // second refused attempt is still answered.
    const silent = try std.Io.net.IpAddress.connect(&addr, rt.io, .{ .mode = .stream });
    defer silent.close(rt.io);
    const evil2 = try std.Io.net.IpAddress.connect(&addr, rt.io, .{ .mode = .stream });
    defer evil2.close(rt.io);
    try std_io.streamWriteAll(evil2, "GET / HTTP/1.1\r\nOrigin: https://evil.example\r\n\r\n");
    const n2 = try std_io.streamReadTimeout(evil2, &buf, 15_000);
    try testing.expect(std.mem.startsWith(u8, buf[0..n2], "HTTP/1.1 403"));
    try testing.expect(bridge.isConnected());

    bridge.stop();
    // The credential file goes with the bridge.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, path, .{}));
}

test "BrowserBridge init and deinit" {
    var bridge = BrowserBridge.init(testing.allocator, 19333);
    bridge.deinit();
}

test "BrowserBridge start and stop" {
    var bridge = BrowserBridge.init(testing.allocator, 19335);
    try bridge.start();
    bridge.stop();
}

test "BrowserBridge not connected returns error" {
    var bridge = BrowserBridge.init(testing.allocator, 19334);
    defer bridge.deinit();

    try testing.expect(!bridge.isConnected());
    try testing.expectError(error.NotConnected, bridge.listTools());
}
