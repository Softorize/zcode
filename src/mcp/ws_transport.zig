//! The byte stream under the `ws://` / `wss://` MCP transport: a TCP
//! connection -- direct, or through an HTTP proxy's CONNECT tunnel -- with
//! TLS on top for `wss://`, verified against the same CA settings curl uses.
//!
//! Why not `std.http.Client.connectTcp`, which this replaced: it ignored the
//! operator's proxy (a ws/wss server behind a mandatory proxy was
//! unreachable), never loaded a CA bundle (`connectTcp` skips the rescan
//! `request()` does, so every `wss://` handshake failed verification), and
//! gave the reader no way to bound a read, so a silent server held the call
//! forever. Owning the socket fixes all three: `waitReadable` polls it with
//! the RPC budget before every read.
//!
//! CA: `CURL_CA_BUNDLE`, else `SSL_CERT_FILE` -- the file REPLACES the trust
//! store, exactly as curl treats it -- else the system store. Proxy: the
//! `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` / `NO_PROXY` resolution every
//! other transport uses (`core/proxy_env.zig`), for the `http://` / `https://`
//! spelling of the WebSocket URL. Only an `http://` proxy that speaks CONNECT
//! is supported; anything else fails with a message that says so.

const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("../core/std_io.zig");
const proxy_env = @import("../core/proxy_env.zig");
const env = @import("../core/env.zig");

/// How long the proxy may take to answer a CONNECT.
pub const connect_timeout_ms: u64 = 10_000;
const proxy_head_max = 16 * 1024;
const plain_read_buffer_len = 64 * 1024;
const plain_write_buffer_len = 16 * 1024;

pub const Conn = struct {
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    stream_reader: std.Io.net.Stream.Reader,
    stream_writer: std.Io.net.Stream.Writer,
    tls: ?std.crypto.tls.Client = null,
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    ca_lock: std.Io.RwLock = .init,
    socket_read_buf: []u8,
    socket_write_buf: []u8,
    tls_read_buf: []u8 = &.{},
    tls_write_buf: []u8 = &.{},
    /// True once the tunnel went through a proxy (for diagnostics).
    proxied: bool = false,

    pub fn reader(self: *Conn) *std.Io.Reader {
        if (self.tls) |*t| return &t.reader;
        return &self.stream_reader.interface;
    }

    pub fn writer(self: *Conn) *std.Io.Writer {
        if (self.tls) |*t| return &t.writer;
        return &self.stream_writer.interface;
    }

    pub fn flush(self: *Conn) !void {
        if (self.tls) |*t| try t.writer.flush();
        try self.stream_writer.interface.flush();
    }

    /// Bytes are already waiting in a buffer, so a read will not touch the
    /// socket first.
    pub fn hasBuffered(self: *Conn) bool {
        if (self.reader().buffered().len > 0) return true;
        if (self.tls != null and self.stream_reader.interface.buffered().len > 0) return true;
        return false;
    }

    /// Wait up to `timeout_ms` for something to read. True when a read can
    /// proceed (buffered bytes, or the socket is readable or closed).
    pub fn waitReadable(self: *Conn, timeout_ms: i32) bool {
        if (self.hasBuffered()) return true;
        var fds = [_]std.posix.pollfd{.{ .fd = self.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, timeout_ms) catch return true;
        return ready > 0;
    }

    pub fn destroy(self: *Conn) void {
        if (self.tls) |*t| t.end() catch {};
        self.flush() catch {};
        self.stream.close(rt.io);
        self.ca_bundle.deinit(self.allocator);
        const allocator = self.allocator;
        allocator.free(self.socket_read_buf);
        allocator.free(self.socket_write_buf);
        if (self.tls_read_buf.len > 0) allocator.free(self.tls_read_buf);
        if (self.tls_write_buf.len > 0) allocator.free(self.tls_write_buf);
        allocator.destroy(self);
    }
};

pub const Target = struct {
    host: []const u8,
    port: u16,
    tls: bool,
};

/// Host, port and TLS-ness of a `ws://` / `wss://` URL. The host borrows from
/// `buf`.
pub fn targetOf(url: []const u8, buf: *[std.Io.net.HostName.max_len]u8) !Target {
    const uri = std.Uri.parse(url) catch return error.InvalidMcpTransportUrl;
    const tls = if (std.ascii.eqlIgnoreCase(uri.scheme, "wss"))
        true
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "ws"))
        false
    else
        return error.UnsupportedMcpTransport;
    const host = try std.Io.net.HostName.fromUri(uri, buf);
    return .{ .host = host.bytes, .port = uri.port orelse (if (tls) @as(u16, 443) else 80), .tls = tls };
}

/// Connect to `url` (`ws://` or `wss://`), through the operator's proxy when
/// one applies, with TLS for `wss://`.
pub fn connect(allocator: std.mem.Allocator, url: []const u8) !*Conn {
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const target = try targetOf(url, &host_buf);

    // The proxy that applies to the http(s) spelling of this URL.
    var http_url_buf: [2048]u8 = undefined;
    const http_url = std.fmt.bufPrint(&http_url_buf, "{s}://{s}", .{
        if (target.tls) "https" else "http",
        url[(std.mem.indexOf(u8, url, "://") orelse return error.InvalidMcpTransportUrl) + 3 ..],
    }) catch return error.InvalidMcpTransportUrl;
    const resolution = proxy_env.resolve(http_url);
    const proxy: ?Proxy = if (resolution.proxy) |raw| blk: {
        if (noProxyMatches(resolution.no_proxy, target.host)) break :blk null;
        break :blk try parseProxy(raw);
    } else null;

    // No connect timeout: std's threaded `Io` does not implement one
    // (`netConnectIpPosix` panics on a non-`.none` timeout), so the OS's own
    // connect timeout applies. Every READ below is bounded.
    const stream = if (proxy) |p| s: {
        const proxy_host = try std.Io.net.HostName.init(p.host);
        const s = try proxy_host.connect(rt.io, p.port, .{ .mode = .stream });
        errdefer s.close(rt.io);
        try openTunnel(s, target, p);
        break :s s;
    } else s: {
        const host_name = try std.Io.net.HostName.init(target.host);
        break :s try host_name.connect(rt.io, target.port, .{ .mode = .stream });
    };
    errdefer stream.close(rt.io);

    const conn = try allocator.create(Conn);
    errdefer allocator.destroy(conn);
    const tls_len = std.crypto.tls.Client.min_buffer_len;
    const socket_read_buf = try allocator.alloc(u8, if (target.tls) tls_len else plain_read_buffer_len);
    errdefer allocator.free(socket_read_buf);
    const socket_write_buf = try allocator.alloc(u8, if (target.tls) tls_len else plain_write_buffer_len);
    errdefer allocator.free(socket_write_buf);
    conn.* = .{
        .allocator = allocator,
        .stream = stream,
        .stream_reader = stream.reader(rt.io, socket_read_buf),
        .stream_writer = stream.writer(rt.io, socket_write_buf),
        .socket_read_buf = socket_read_buf,
        .socket_write_buf = socket_write_buf,
        .proxied = proxy != null,
    };
    if (!target.tls) return conn;

    errdefer conn.ca_bundle.deinit(allocator);
    const now = std.Io.Clock.real.now(rt.io);
    try loadCaBundle(allocator, &conn.ca_bundle, now);
    conn.tls_read_buf = try allocator.alloc(u8, tls_len + 8192);
    errdefer allocator.free(conn.tls_read_buf);
    conn.tls_write_buf = try allocator.alloc(u8, 1024);
    errdefer allocator.free(conn.tls_write_buf);
    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    rt.io.random(&entropy);
    conn.tls = std.crypto.tls.Client.init(&conn.stream_reader.interface, &conn.stream_writer.interface, .{
        .host = .{ .explicit = target.host },
        .ca = .{ .bundle = .{
            .gpa = allocator,
            .io = rt.io,
            .lock = &conn.ca_lock,
            .bundle = &conn.ca_bundle,
        } },
        .read_buffer = conn.tls_read_buf,
        .write_buffer = conn.tls_write_buf,
        .entropy = &entropy,
        .realtime_now = now,
    }) catch |err| {
        std.log.warn("mcp: TLS handshake with {s}:{d} failed ({s}); set CURL_CA_BUNDLE or SSL_CERT_FILE to a bundle holding the CA that signed it", .{ target.host, target.port, @errorName(err) });
        return error.TlsInitializationFailed;
    };
    return conn;
}

/// The CA settings every other transport honours, applied to this one: a
/// bundle file named by `CURL_CA_BUNDLE` (then `SSL_CERT_FILE`) replaces the
/// trust store, as curl treats it; otherwise the system store.
fn loadCaBundle(allocator: std.mem.Allocator, bundle: *std.crypto.Certificate.Bundle, now: std.Io.Timestamp) !void {
    for ([_][]const u8{ "CURL_CA_BUNDLE", "SSL_CERT_FILE" }) |name| {
        const raw = env.getenv(name) orelse continue;
        const path = std.mem.trim(u8, raw, " \t\r\n");
        if (path.len == 0) continue;
        bundle.addCertsFromFilePathAbsolute(allocator, rt.io, now, path) catch |err| {
            std.log.warn("mcp: could not load the CA bundle {s}={s} ({s})", .{ name, path, @errorName(err) });
            return error.CertificateBundleLoadFailure;
        };
        return;
    }
    bundle.rescan(allocator, rt.io, now) catch return error.CertificateBundleLoadFailure;
}

pub const Proxy = struct {
    host: []const u8,
    port: u16,
    /// `user:pass` from the proxy URL, sent as `Proxy-Authorization: Basic`.
    userinfo: ?[]const u8 = null,
};

/// An `http://[user:pass@]host[:port]` proxy URL, or a bare `host:port`.
/// `https://` and `socks*://` proxies are refused with an error naming them.
pub fn parseProxy(raw: []const u8) !Proxy {
    var rest = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOf(u8, rest, "://")) |sep| {
        const scheme = rest[0..sep];
        if (!std.ascii.eqlIgnoreCase(scheme, "http")) {
            std.log.warn("mcp: the ws/wss transport supports only an http:// proxy that speaks CONNECT; {s}:// is not supported", .{scheme});
            return error.UnsupportedProxyScheme;
        }
        rest = rest[sep + 3 ..];
    }
    rest = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    var userinfo: ?[]const u8 = null;
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| {
        userinfo = rest[0..at];
        rest = rest[at + 1 ..];
    }
    var host = rest;
    var port: u16 = 80;
    if (rest.len > 0 and rest[0] == '[') {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return error.InvalidProxy;
        host = rest[1..close];
        if (close + 1 < rest.len) {
            if (rest[close + 1] != ':') return error.InvalidProxy;
            port = std.fmt.parseInt(u16, rest[close + 2 ..], 10) catch return error.InvalidProxy;
        }
    } else if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| {
        host = rest[0..colon];
        port = std.fmt.parseInt(u16, rest[colon + 1 ..], 10) catch return error.InvalidProxy;
    }
    if (host.len == 0) return error.InvalidProxy;
    return .{ .host = host, .port = port, .userinfo = userinfo };
}

/// `NO_PROXY` for this transport: `*`, or comma-separated host names matched
/// exactly or as a domain suffix (`.corp.example` and `corp.example` both
/// cover `mcp.corp.example`), case-insensitively. Ports and CIDR ranges are
/// not interpreted here (curl's own matcher, used by every curl transport,
/// does more).
pub fn noProxyMatches(no_proxy: ?[]const u8, host: []const u8) bool {
    const list = no_proxy orelse return false;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |raw| {
        var entry = std.mem.trim(u8, raw, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (entry[0] == '.') entry = entry[1..];
        if (std.mem.indexOfScalar(u8, entry, ':')) |colon| {
            // `host:port` -- the port is not interpreted; an IPv6 literal
            // (more than one colon) is kept whole.
            if (std.mem.indexOfScalarPos(u8, entry, colon + 1, ':') == null) entry = entry[0..colon];
        }
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
        if (host.len > entry.len and host[host.len - entry.len - 1] == '.' and
            std.ascii.endsWithIgnoreCase(host, entry)) return true;
    }
    return false;
}

/// Ask the proxy for a tunnel to `target` and wait for its 200.
fn openTunnel(stream: std.Io.net.Stream, target: Target, proxy: Proxy) !void {
    var head_buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&head_buf);
    const bracket = std.mem.indexOfScalar(u8, target.host, ':') != null;
    if (bracket) {
        w.print("CONNECT [{s}]:{d} HTTP/1.1\r\nHost: [{s}]:{d}\r\n", .{ target.host, target.port, target.host, target.port }) catch return error.InvalidProxy;
    } else {
        w.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{ target.host, target.port, target.host, target.port }) catch return error.InvalidProxy;
    }
    if (proxy.userinfo) |ui| {
        var enc_buf: [1024]u8 = undefined;
        if (std.base64.standard.Encoder.calcSize(ui.len) > enc_buf.len) return error.InvalidProxy;
        const encoded = std.base64.standard.Encoder.encode(&enc_buf, ui);
        w.print("Proxy-Authorization: Basic {s}\r\n", .{encoded}) catch return error.InvalidProxy;
    }
    w.writeAll("\r\n") catch return error.InvalidProxy;
    try std_io.streamWriteAll(stream, w.buffered());

    // Read the proxy's answer head ONE byte at a time, so nothing the target
    // sends after the tunnel opens is consumed here.
    var head: [proxy_head_max]u8 = undefined;
    var len: usize = 0;
    while (len < head.len) {
        const n = std_io.streamReadTimeout(stream, head[len .. len + 1], @intCast(connect_timeout_ms)) catch |err| switch (err) {
            error.Timeout => return error.ProxyTimeout,
            else => |e| return e,
        };
        if (n == 0) return error.ProxyClosed;
        len += 1;
        if (len >= 4 and std.mem.eql(u8, head[len - 4 .. len], "\r\n\r\n")) break;
    } else return error.ProxyResponseTooLarge;
    const status_line = head[0 .. std.mem.indexOf(u8, head[0..len], "\r\n") orelse len];
    var parts = std.mem.splitScalar(u8, status_line, ' ');
    const version = parts.next() orelse return error.ProxyRefusedTunnel;
    if (!std.mem.startsWith(u8, version, "HTTP/1.")) return error.ProxyRefusedTunnel;
    const code = parts.next() orelse return error.ProxyRefusedTunnel;
    if (!std.mem.eql(u8, code, "200")) {
        std.log.warn("mcp: the proxy refused a tunnel to {s}:{d}: {s}", .{ target.host, target.port, status_line });
        return error.ProxyRefusedTunnel;
    }
}

// --- Tests ------------------------------------------------------------

const testing = std.testing;

test "parseProxy reads the forms operators write" {
    const a = try parseProxy("http://proxy.corp:3128");
    try testing.expectEqualStrings("proxy.corp", a.host);
    try testing.expectEqual(@as(u16, 3128), a.port);
    try testing.expect(a.userinfo == null);
    const b = try parseProxy("http://user:p%40ss@10.0.0.1:8080/");
    try testing.expectEqualStrings("10.0.0.1", b.host);
    try testing.expectEqualStrings("user:p%40ss", b.userinfo.?);
    const c = try parseProxy("proxy.corp:8080");
    try testing.expectEqualStrings("proxy.corp", c.host);
    const d = try parseProxy("http://[fd00::1]:3128");
    try testing.expectEqualStrings("fd00::1", d.host);
    try testing.expectEqual(@as(u16, 80), (try parseProxy("http://proxy.corp")).port);
    try testing.expectError(error.UnsupportedProxyScheme, parseProxy("https://proxy.corp:443"));
    try testing.expectError(error.UnsupportedProxyScheme, parseProxy("socks5://proxy.corp:1080"));
}

test "noProxyMatches handles *, exact names and domain suffixes" {
    try testing.expect(noProxyMatches("*", "anything.example"));
    try testing.expect(noProxyMatches("localhost,.corp.example", "mcp.corp.example"));
    try testing.expect(noProxyMatches("corp.example", "MCP.Corp.Example"));
    try testing.expect(noProxyMatches("127.0.0.1:8080", "127.0.0.1"));
    try testing.expect(!noProxyMatches("corp.example", "evilcorp.example"));
    try testing.expect(!noProxyMatches(null, "a.example"));
    try testing.expect(!noProxyMatches("", "a.example"));
}

test "EXEC-11: a ws:// connection goes through the configured proxy's CONNECT tunnel" {
    const Stub = @import("../providers/loopback_stub.zig").Stub;
    // The "proxy" answers the CONNECT with 200; then whatever the client sends
    // through the tunnel lands on the same socket and is recorded.
    var proxy: Stub = undefined;
    try proxy.init();
    defer proxy.deinit(testing.allocator);
    try proxy.respond(testing.allocator, "HTTP/1.1 200 Connection established\r\n\r\n", .{});
    try proxy.start();

    defer env.clearOverrides();
    const proxy_url = try std.fmt.allocPrint(testing.allocator, "http://u:pw@127.0.0.1:{d}", .{proxy.port});
    defer testing.allocator.free(proxy_url);
    try env.setOverride("http_proxy", proxy_url);

    const conn = try connect(testing.allocator, "ws://mcp.internal.example:9000/mcp");
    defer conn.destroy();
    try testing.expect(conn.proxied);

    proxy.deinit(testing.allocator);
    const seen = proxy.seenText();
    try testing.expect(std.mem.startsWith(u8, seen, "CONNECT mcp.internal.example:9000 HTTP/1.1\r\n"));
    // user:pw, base64.
    try testing.expect(std.mem.indexOf(u8, seen, "Proxy-Authorization: Basic dTpwdw==\r\n") != null);
}

test "EXEC-11: NO_PROXY keeps a ws:// connection direct" {
    const Stub = @import("../providers/loopback_stub.zig").Stub;
    var server: Stub = undefined;
    try server.init();
    defer server.deinit(testing.allocator);
    try server.start();
    defer env.clearOverrides();
    try env.setOverride("http_proxy", "http://127.0.0.1:9");
    try env.setOverride("NO_PROXY", "127.0.0.1");
    const url = try std.fmt.allocPrint(testing.allocator, "ws://127.0.0.1:{d}/mcp", .{server.port});
    defer testing.allocator.free(url);
    const conn = try connect(testing.allocator, url);
    defer conn.destroy();
    try testing.expect(!conn.proxied);
}

test "EXEC-11: a CA bundle named by CURL_CA_BUNDLE that cannot be loaded fails closed" {
    defer env.clearOverrides();
    try env.setOverride("CURL_CA_BUNDLE", "/nonexistent/zcode-test-ca.pem");
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    try testing.expectError(error.CertificateBundleLoadFailure, loadCaBundle(testing.allocator, &bundle, std.Io.Clock.real.now(rt.io)));
}
