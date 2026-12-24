const std = @import("std");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const rng = @import("rng.zig");
const clock = @import("clock.zig");
const egress = @import("egress.zig");
const ssrf_guard = @import("ssrf_guard.zig");
const url_host = @import("url_host.zig");
const logger_mod = @import("logger.zig");
const http_common = @import("../providers/common.zig");

/// True when a bearer token may be attached to a request for this URL.
///
/// The token is safe on TLS, or on a plaintext connection that genuinely
/// terminates on this machine. The previous implementation prefix-matched
/// "http://localhost" / "http://127.0.0.1", so `http://localhost.evil.com/`
/// and `http://127.0.0.1.evil.com/` both passed and shipped
/// `Authorization: Bearer <token>` in cleartext to a public host. Parse the
/// authority and compare the host exactly instead -- the same rule
/// `egress.zig` already applies to plaintext schemes (see its
/// "loopback-looking hostnames are not treated as loopback" test).
fn tokenTransportAllowed(control_plane_url: []const u8) bool {
    const scheme = url_host.extractScheme(control_plane_url) orelse return false;
    if (std.mem.eql(u8, scheme, "https")) return true;
    if (!std.mem.eql(u8, scheme, "http")) return false;
    const host = ssrf_guard.extractHost(control_plane_url) orelse return false;
    return hostIsLoopback(host);
}

/// Exact loopback-host test. Mirrors the identically-named private helper in
/// `egress.zig`; the parse-then-compare shape is what makes
/// `localhost.evil.com` (and a `127.0.0.1@evil.com` userinfo smuggle) fail
/// where a prefix match let them through.
fn hostIsLoopback(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.Io.net.IpAddress.parse(host, 0)) |addr| {
        switch (addr) {
            .ip4 => |ip4| return ip4.bytes[0] == 127,
            .ip6 => |ip6| return std.mem.eql(u8, &ip6.bytes, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
        }
    } else |_| {}
    return false;
}

/// Route a control-plane request through the central egress chokepoint before
/// it is issued. The policy-bundle and managed-settings fetches write the
/// highest-authority config in the product, yet they were the only outbound
/// paths in zcode with no SSRF/allowlist check at all: a `control_plane_url`
/// of `http://169.254.169.254/...`, or any host outside a fleet-configured
/// egress allowlist, was fetched and applied verbatim.
fn ensureEgressAllowed(allocator: std.mem.Allocator, endpoint: []const u8) !void {
    switch (egress.checkUrl(allocator, endpoint, .{})) {
        .allow => {},
        .deny_scheme, .deny_ssrf, .deny_allowlist, .deny_denylist => return error.ControlPlaneEgressDenied,
    }
}

/// Ship one audit entry to the control plane.
///
/// Takes the `logger.Entry` the local write produced rather than the
/// event/payload the caller passed to the logger. That is deliberate and
/// load-bearing:
///
///   - the payload is the redacted one (both redactSecrets and, under
///     privacy mode, the prompt-body redactor run inside AuditLogger.log,
///     so the caller's copy still holds secrets the local line removed);
///   - `ts` is the timestamp of the local line, not a second clock read,
///     so the documented `(ts, event, hmac)` dedupe tuple matches;
///   - `hmac` is forwarded, so an auditor can re-verify the chain after
///     ingest -- which docs/security/AUDIT_LOG.md promises and is the
///     whole point of shipping to a SIEM: the local copy sits on the
///     endpoint an attacker controls.
pub fn syncAuditEntry(
    allocator: std.mem.Allocator,
    control_plane_url: []const u8,
    token: []const u8,
    entry: *const logger_mod.Entry,
) !void {
    if (control_plane_url.len == 0) return;

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/audit/events", .{control_plane_url});
    defer allocator.free(endpoint);

    // Audit sync is best-effort: a policy denial is logged and dropped so a
    // misconfigured control plane cannot break the tool call that emitted it.
    ensureEgressAllowed(allocator, endpoint) catch {
        std.log.warn("control_plane: audit sync blocked by egress policy", .{});
        return;
    };

    var headers = std.array_list.Managed([]const u8).init(allocator);
    defer headers.deinit();

    if (token.len > 0) {
        if (!tokenTransportAllowed(control_plane_url)) {
            std.log.warn("control_plane: refusing to send auth token over insecure connection", .{});
            return;
        }
        const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{token});
        try headers.append(auth);
    }
    defer {
        for (headers.items) |h| allocator.free(h);
    }

    const body = try buildAuditEventBody(allocator, entry);
    defer allocator.free(body);

    const response = http_common.callHttpJson(
        allocator,
        endpoint,
        headers.items,
        body,
        2_000,
    ) catch |err| {
        std.log.warn("control_plane: audit sync failed: {s}", .{@errorName(err)});
        return;
    };
    allocator.free(response);
}

/// The JSON body POSTed to `<control_plane>/v1/audit/events`, built from
/// the written entry. Separated out so the wire contract is testable
/// without a live collector.
fn buildAuditEventBody(allocator: std.mem.Allocator, entry: *const logger_mod.Entry) ![]u8 {
    var body_buf = std_io.StringBuilder.init(allocator);
    defer body_buf.deinit();
    try body_buf.writer().print("{f}", .{std.json.fmt(.{
        .event = entry.event,
        .payload = entry.payload,
        .ts = entry.ts,
        .hmac = entry.hmac,
        // The attribution envelope is part of the HMAC input, so the
        // remote record has to carry it or the ingest cannot recompute
        // the MAC.
        .actor = .{
            .host = entry.actor.host,
            .user = entry.actor.user,
            .pid = entry.actor.pid,
            .version = entry.actor.version,
            .session = entry.actor.session_id,
        },
        // Where the entry sits in the endpoint's chain, and the sealed head
        // right after it. `seq` gaps are dropped deliveries; `prev_hash`
        // not equal to the previous event's `hash` is a re-chained or
        // inserted line; and a later local log that ends before the last
        // `seq` the collector holds was cut on the endpoint.
        .chain = .{
            .day = entry.chain.day,
            .line = entry.chain.line,
            .seq = entry.chain.seq,
            .prev_hash = entry.chain.prev_hash,
            .hash = entry.chain.hash,
            .anchor_mac = entry.chain.anchor_mac,
        },
    }, .{})});
    return allocator.dupe(u8, body_buf.items());
}

pub fn syncPolicyBundle(
    allocator: std.mem.Allocator,
    control_plane_url: []const u8,
    token: []const u8,
    policy_path: []const u8,
    verify_hash: bool,
) !bool {
    if (control_plane_url.len == 0) return false;

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/policy/bundle", .{control_plane_url});
    defer allocator.free(endpoint);
    try ensureEgressAllowed(allocator, endpoint);

    var headers = std.array_list.Managed([]const u8).init(allocator);
    defer headers.deinit();

    if (token.len > 0) {
        if (!tokenTransportAllowed(control_plane_url)) {
            return error.InsecureControlPlaneTokenTransport;
        }
        const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{token});
        try headers.append(auth);
    }
    defer {
        for (headers.items) |h| allocator.free(h);
    }

    const raw = try http_common.callHttp(allocator, .GET, endpoint, headers.items, null, 5_000);
    defer allocator.free(raw);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return error.InvalidPolicyBundle;
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidPolicyBundle;
    const obj = parsed.value.object;

    const policy_val = obj.get("policy_toml") orelse obj.get("policy") orelse return error.MissingPolicyText;
    if (policy_val != .string) return error.InvalidPolicyBundle;
    const policy_text = policy_val.string;

    if (verify_hash) {
        const hash_val = obj.get("sha256") orelse return error.MissingPolicyHash;
        if (hash_val != .string) return error.InvalidPolicyBundle;
        const expected = std.mem.trim(u8, hash_val.string, " \t\r\n");

        const digest = sha256Hex(allocator, policy_text) catch return error.PolicyHashMismatch;
        defer allocator.free(digest);

        // Constant-time, case-insensitive compare. The previous
        // std.ascii.eqlIgnoreCase call short-circuits on the first
        // byte mismatch, which is a timing side-channel for an
        // attacker who can measure server response times and forge
        // policy bundles byte-by-byte.
        if (!constantTimeHexEqlIgnoreCase(digest, expected)) {
            return error.PolicyHashMismatch;
        }
    }

    const dir = std.fs.path.dirname(policy_path) orelse return error.InvalidPolicyPath;
    std.Io.Dir.cwd().createDirPath(rt.io, dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    // Atomic write: a SIGINT/crash between createFile (which
    // truncates to 0 bytes) and writeAll would discard the
    // SHA256-verified trusted policy we just authenticated, leaving
    // an empty policy file. Next start would fail to parse it (or
    // read as empty -> no policies enforced), turning a network
    // hiccup into a security-control regression. Same discipline as
    // src/core/keychain.zig (pass 64) and src/core/logger.zig (pass 65).
    try writePolicyFileAtomic(allocator, policy_path, policy_text);
    logger_mod.recordEventFields("policy_sync", .{ .kind = "policy_bundle", .path = policy_path, .sha256 = logger_mod.sha256Hex(policy_text), .hash_verified = verify_hash });
    return true;
}

pub fn syncManagedSettings(
    allocator: std.mem.Allocator,
    control_plane_url: []const u8,
    token: []const u8,
    managed_config_path: []const u8,
    verify_hash: bool,
) !bool {
    if (control_plane_url.len == 0) return false;

    const endpoint = try std.fmt.allocPrint(allocator, "{s}/v1/settings/managed", .{control_plane_url});
    defer allocator.free(endpoint);
    try ensureEgressAllowed(allocator, endpoint);

    var headers = std.array_list.Managed([]const u8).init(allocator);
    defer headers.deinit();

    if (token.len > 0) {
        if (!tokenTransportAllowed(control_plane_url)) {
            return error.InsecureControlPlaneTokenTransport;
        }
        const auth = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{token});
        try headers.append(auth);
    }
    defer {
        for (headers.items) |h| allocator.free(h);
    }

    const raw = try http_common.callHttp(allocator, .GET, endpoint, headers.items, null, 5_000);
    defer allocator.free(raw);

    try applyManagedSettingsBundle(allocator, raw, managed_config_path, verify_hash);
    return true;
}

fn applyManagedSettingsBundle(
    allocator: std.mem.Allocator,
    raw: []const u8,
    managed_config_path: []const u8,
    verify_hash: bool,
) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return error.InvalidManagedSettingsBundle;
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidManagedSettingsBundle;
    const obj = parsed.value.object;

    const settings_val = obj.get("managed_toml") orelse obj.get("settings_toml") orelse obj.get("config_toml") orelse return error.MissingManagedSettingsText;
    if (settings_val != .string) return error.InvalidManagedSettingsBundle;
    const settings_text = settings_val.string;

    var digest: ?[]u8 = null;
    defer if (digest) |d| allocator.free(d);

    if (verify_hash) {
        const hash_val = obj.get("sha256") orelse return error.MissingManagedSettingsHash;
        if (hash_val != .string) return error.InvalidManagedSettingsBundle;
        const expected = std.mem.trim(u8, hash_val.string, " \t\r\n");

        digest = sha256Hex(allocator, settings_text) catch return error.ManagedSettingsHashMismatch;
        if (!constantTimeHexEqlIgnoreCase(digest.?, expected)) {
            return error.ManagedSettingsHashMismatch;
        }
    } else {
        digest = try sha256Hex(allocator, settings_text);
    }

    const dir = std.fs.path.dirname(managed_config_path) orelse return error.InvalidManagedSettingsPath;
    std.Io.Dir.cwd().createDirPath(rt.io, dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    try writePolicyFileAtomic(allocator, managed_config_path, settings_text);
    logger_mod.recordEventFields("policy_sync", .{ .kind = "managed_settings", .path = managed_config_path, .sha256 = digest.?, .hash_verified = verify_hash });

    const meta_path = try std.fmt.allocPrint(allocator, "{s}.meta.json", .{managed_config_path});
    defer allocator.free(meta_path);
    const meta = try std.fmt.allocPrint(
        allocator,
        "{f}\n",
        .{std.json.fmt(.{
            .schema_version = @as(u8, 1),
            .fetched_at = clock.nowSeconds(),
            .sha256 = digest orelse "",
        }, .{})},
    );
    defer allocator.free(meta);
    try writePolicyFileAtomic(allocator, meta_path, meta);
}

fn writePolicyFileAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    var nonce: [8]u8 = undefined;
    rng.bytes(&nonce);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{x}{x}{x}{x}{x}{x}{x}{x}", .{
        target, nonce[0], nonce[1], nonce[2], nonce[3], nonce[4], nonce[5], nonce[6], nonce[7],
    });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {};
        file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch |err| {
            std.log.warn("control_plane: chmod failed for policy tmp file: {s}", .{@errorName(err)});
        };
    }
    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

fn sha256Hex(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});

    const out = try allocator.alloc(u8, digest.len * 2);
    for (digest, 0..) |byte, idx| {
        out[idx * 2] = nibbleToHex(@intCast((byte >> 4) & 0x0f));
        out[idx * 2 + 1] = nibbleToHex(@intCast(byte & 0x0f));
    }
    return out;
}

fn nibbleToHex(n: u4) u8 {
    return if (n < 10) @as(u8, '0') + n else @as(u8, 'a') + (n - 10);
}

/// Case-insensitive byte-by-byte compare in constant time. Does not
/// short-circuit on mismatch, so timing cannot reveal where the two
/// strings diverge. Used for SHA-256 hex compare of policy bundles.
fn constantTimeHexEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |ac, bc| {
        const an: u8 = if (ac >= 'A' and ac <= 'Z') ac + 32 else ac;
        const bn: u8 = if (bc >= 'A' and bc <= 'Z') bc + 32 else bc;
        diff |= an ^ bn;
    }
    return diff == 0;
}

const testing = std.testing;

test "shipped audit record carries the hmac, the local ts and the redacted payload" {
    // Regression: the POST body was exactly {event, payload, ts} with a
    // second clock read for ts and the caller's *un-redacted* payload, so
    // the SIEM copy was unauthenticated, un-chainable and could contain
    // secrets the local line had removed.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try logger_mod.AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();
    audit.setSessionId("sess-body");

    var entry = try audit.logEntry("tool_invocation",
        \\{"tool_name":"shell","token":"ghp_0123456789012345678901234567890123456789"}
    );
    defer entry.deinit();

    const body = try buildAuditEventBody(testing.allocator, &entry);
    defer testing.allocator.free(body);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings(entry.hmac, obj.get("hmac").?.string);
    try testing.expectEqual(entry.ts, obj.get("ts").?.integer);
    try testing.expectEqualStrings(entry.payload, obj.get("payload").?.string);
    try testing.expect(std.mem.indexOf(u8, body, "ghp_") == null);
    try testing.expectEqualStrings("sess-body", obj.get("actor").?.object.get("session").?.string);
    // The chain position and the sealed head travel with it.
    const chain = obj.get("chain").?.object;
    try testing.expectEqual(@as(i64, @intCast(entry.chain.seq)), chain.get("seq").?.integer);
    try testing.expectEqualStrings(&entry.chain.hash, chain.get("hash").?.string);
    try testing.expectEqualStrings(&entry.chain.prev_hash, chain.get("prev_hash").?.string);
    try testing.expectEqual(@as(usize, 64), chain.get("anchor_mac").?.string.len);
}

/// A loopback audit collector: answers every POST with 200 and keeps the
/// bodies. Woken by a connection on stop (see providers/retry_policy_tests).
const AuditCollector = struct {
    server: std.Io.net.Server = undefined,
    port: u16 = 0,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    bodies: std.ArrayList([]u8) = .empty,

    fn start(self: *AuditCollector) !void {
        const any_port: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
        self.server = try any_port.listen(rt.io, .{ .reuse_address = true });
        self.port = self.server.socket.address.ip4.port;
        if (self.port == 0) return error.EphemeralPortNotResolved;
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *AuditCollector) void {
        self.stopping.store(true, .release);
        const here: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port } };
        if (here.connect(rt.io, .{ .mode = .stream })) |poke| poke.close(rt.io) else |_| {}
        if (self.thread) |t| t.join();
        self.thread = null;
        self.server.deinit(rt.io);
        for (self.bodies.items) |b| testing.allocator.free(b);
        self.bodies.deinit(testing.allocator);
    }

    fn serve(self: *AuditCollector) void {
        while (true) {
            const conn = self.server.accept(rt.io) catch return;
            defer conn.close(rt.io);
            if (self.stopping.load(.acquire)) return;
            var buf: [256 * 1024]u8 = undefined;
            var len: usize = 0;
            var body_start: ?usize = null;
            var content_length: usize = 0;
            while (len < buf.len) {
                if (body_start) |bs| {
                    if (len - bs >= content_length) break;
                } else if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |at| {
                    body_start = at + 4;
                    content_length = contentLength(buf[0..at]) orelse 0;
                    if (len - (at + 4) >= content_length) break;
                }
                var into: [1][]u8 = .{buf[len..]};
                const n = conn.read(rt.io, &into) catch break;
                if (n == 0) break;
                len += n;
            }
            if (body_start) |bs| {
                const copy = testing.allocator.dupe(u8, buf[bs..@min(len, bs + content_length)]) catch return;
                self.mutex.lockUncancelable(rt.io);
                self.bodies.append(testing.allocator, copy) catch testing.allocator.free(copy);
                self.mutex.unlock(rt.io);
            }
            var unbuffered: [0]u8 = undefined;
            var sw = conn.writer(rt.io, &unbuffered);
            sw.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}") catch {};
        }
    }

    fn contentLength(headers: []const u8) ?usize {
        var it = std.mem.splitSequence(u8, headers, "\r\n");
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) continue;
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch null;
        }
        return null;
    }
};

test "DATA-06: every audit line, session and chain records included, reaches the collector" {
    // Regression: `session_start`/`session_resume`, `api.auth.denied` and
    // `permission_update` were written with `audit.log` only and never
    // shipped, so the collector's chain started at line 2 and could never be
    // re-verified. Every event now goes through the logger, which ships what
    // it writes -- chain records too.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var collector: AuditCollector = .{};
    try collector.start();
    defer collector.stop();
    const url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}", .{collector.port});
    defer testing.allocator.free(url);

    var audit = try logger_mod.AuditLogger.initWithRetention(testing.allocator, log_dir, 90);
    defer audit.deinit();
    try audit.setRemote(url, "");
    try audit.log("session_start", "{\"session\":\"s1\"}");
    try audit.log("api.auth.denied", "{\"method\":\"run\"}");
    try audit.log("permission_update", "{\"rules\":1}");
    try audit.log("tool_invocation", "{\"tool_name\":\"shell\"}");

    const bucket = @divFloor(clock.nowSeconds(), 86_400);
    const log_path = try logger_mod.dayFilePath(testing.allocator, log_dir, bucket);
    defer testing.allocator.free(log_path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(rt.io, log_path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(raw);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |l| {
        if (l.len > 0) lines += 1;
    }
    try testing.expectEqual(@as(usize, 5), lines); // the day's link + 4 events

    collector.mutex.lockUncancelable(rt.io);
    defer collector.mutex.unlock(rt.io);
    try testing.expectEqual(lines, collector.bodies.items.len);
    // In order, with consecutive sequence numbers: nothing dropped.
    for (collector.bodies.items, 0..) |body, k| {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, body, .{});
        defer parsed.deinit();
        const seq = parsed.value.object.get("chain").?.object.get("seq").?.integer;
        try testing.expectEqual(@as(i64, @intCast(k + 1)), seq);
    }
}

test "control plane token transport requires https or loopback" {
    try testing.expect(tokenTransportAllowed("https://control.example.com"));
    try testing.expect(tokenTransportAllowed("http://localhost:8080"));
    try testing.expect(tokenTransportAllowed("http://127.0.0.1:8080"));
    try testing.expect(tokenTransportAllowed("http://127.9.9.9:8080"));
    try testing.expect(tokenTransportAllowed("http://[::1]:8080"));
    try testing.expect(!tokenTransportAllowed("http://control.example.com"));
}

test "control plane token transport rejects loopback-looking hostnames" {
    // The old prefix match sent `Authorization: Bearer <token>` in cleartext
    // to these public hosts.
    try testing.expect(!tokenTransportAllowed("http://localhost.evil.com/"));
    try testing.expect(!tokenTransportAllowed("http://127.0.0.1.evil.com/"));
    try testing.expect(!tokenTransportAllowed("http://localhost-evil.com/"));
    // Userinfo smuggling: the real host is evil.com, not 127.0.0.1.
    try testing.expect(!tokenTransportAllowed("http://127.0.0.1@evil.com/"));
    // Non-http(s) schemes carry no transport guarantee at all.
    try testing.expect(!tokenTransportAllowed("ftp://localhost/"));
    try testing.expect(!tokenTransportAllowed("localhost:8080"));
}

test "control plane egress gate denies SSRF targets and allows https" {
    // Cloud metadata over plaintext: denied by scheme before any request.
    try testing.expectError(
        error.ControlPlaneEgressDenied,
        ensureEgressAllowed(testing.allocator, "http://169.254.169.254/v1/policy/bundle"),
    );
    // A loopback-looking public host is denied here too.
    try testing.expectError(
        error.ControlPlaneEgressDenied,
        ensureEgressAllowed(testing.allocator, "http://localhost.evil.com/v1/policy/bundle"),
    );
    // Legitimate control planes still pass.
    try ensureEgressAllowed(testing.allocator, "https://control.example.com/v1/policy/bundle");
    try ensureEgressAllowed(testing.allocator, "http://127.0.0.1:8080/v1/policy/bundle");
}

test "syncPolicyBundle refuses an SSRF control-plane URL before fetching" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir_path);
    const policy_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "policy.toml" });
    defer testing.allocator.free(policy_path);

    try testing.expectError(
        error.ControlPlaneEgressDenied,
        syncPolicyBundle(testing.allocator, "http://169.254.169.254", "", policy_path, true),
    );
    try testing.expectError(
        error.ControlPlaneEgressDenied,
        syncManagedSettings(testing.allocator, "http://localhost.evil.com", "", policy_path, true),
    );
    // Nothing was written: the bundle never reached the filesystem.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, policy_path, .{}));
}

test "sha256 hex helper stable" {
    const allocator = testing.allocator;
    const digest = try sha256Hex(allocator, "abc");
    defer allocator.free(digest);
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", digest);
}

test "constantTimeHexEqlIgnoreCase handles case and mismatch" {
    try testing.expect(constantTimeHexEqlIgnoreCase("abc123", "ABC123"));
    try testing.expect(constantTimeHexEqlIgnoreCase("ba7816bf", "BA7816BF"));
    try testing.expect(!constantTimeHexEqlIgnoreCase("abc123", "abc124"));
    try testing.expect(!constantTimeHexEqlIgnoreCase("abc", "abcd"));
    try testing.expect(constantTimeHexEqlIgnoreCase("", ""));
}

test "applyManagedSettingsBundle verifies hash and writes metadata" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir_path);
    const managed_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "managed.toml" });
    defer testing.allocator.free(managed_path);

    const body = "default_provider = \"openai\"\n";
    const digest = try sha256Hex(testing.allocator, body);
    defer testing.allocator.free(digest);
    const bundle = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"managed_toml\":\"default_provider = \\\"openai\\\"\\n\",\"sha256\":\"{s}\"}}",
        .{digest},
    );
    defer testing.allocator.free(bundle);

    try applyManagedSettingsBundle(testing.allocator, bundle, managed_path, true);

    const loaded = try std.Io.Dir.cwd().readFileAlloc(rt.io, managed_path, testing.allocator, .limited(1024));
    defer testing.allocator.free(loaded);
    try testing.expectEqualStrings(body, loaded);

    const meta_path = try std.fmt.allocPrint(testing.allocator, "{s}.meta.json", .{managed_path});
    defer testing.allocator.free(meta_path);
    const meta = try std.Io.Dir.cwd().readFileAlloc(rt.io, meta_path, testing.allocator, .limited(1024));
    defer testing.allocator.free(meta);
    try testing.expect(std.mem.indexOf(u8, meta, digest) != null);
}
