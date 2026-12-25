const std = @import("std");
const std_io = @import("core/std_io.zig");
const rt = @import("zcode_runtime");
const rng = @import("core/rng.zig");
const clock = @import("core/clock.zig");
const paths = @import("core/paths.zig");
const session_bundles = @import("session/bundles.zig");
const session_store = @import("session/store.zig");
const rate_limit = @import("core/rate_limit.zig");
const metrics_mod = @import("core/metrics.zig");
const otel_mod = @import("core/otel.zig");
const rbac = @import("policy/rbac.zig");
const websocket = @import("mcp/websocket.zig");
const sdk_message = @import("core/sdk_message.zig");
const session_index = @import("core/server_session_index.zig");

// Rate limiters live at module scope so the per-connection worker threads
// can reference them without per-handler plumbing. Initialized once in
// `serve()` (`initLimiters`); the daemon process owns them for its lifetime.
//
// Requests are charged AFTER the credential is checked, to one of two
// budgets. An unauthenticated request (no credential, or a wrong one) draws
// from `anon_limiter` and its peer's `anon_ip_limiter` bucket; a request
// carrying the daemon token or a valid handoff token draws from
// `auth_limiter`. Both used to come out of one shared bucket charged before
// the request was even read, so any local process could keep the token
// holder at 429 with one `/status` every two seconds.
var auth_limiter: rate_limit.RateLimiter = undefined;
var anon_limiter: rate_limit.RateLimiter = undefined;
var anon_ip_limiter: rate_limit.RateLimiterMap = undefined;
// core/rate_limit.zig documents both limiter types as NOT thread-safe: every
// acquisition mutates a token float, and a first-seen key inserts into a
// StringHashMap. The daemon runs a thread per connection, so the workers
// serialize on this lock themselves. Acquired uncancelably: dropping out of
// the rate-limit check on cancellation would let a request through
// unmetered, and the limiter is a security control.
var limiter_lock: std.Io.Mutex = .init;

fn initLimiters(allocator: std.mem.Allocator) void {
    auth_limiter = rate_limit.RateLimiter.init(60.0, 1.0);
    anon_limiter = rate_limit.RateLimiter.init(30.0, 0.5);
    anon_ip_limiter = rate_limit.RateLimiterMap.init(allocator, 30.0, 0.5, 256);
}

fn deinitLimiters() void {
    anon_ip_limiter.deinit();
}

/// Connections being served right now. One worker thread each; past
/// `max_concurrent_connections` a new connection is answered 503 and closed
/// instead of getting another thread.
var active_connections = std.atomic.Value(u32).init(0);
const max_concurrent_connections: u32 = 32;

/// Wall-clock budget for reading one request, headers and body together.
/// `SO_RCVTIMEO` alone bounds each `recv`, so a client sending a byte every
/// nine seconds could hold a worker for hours; the socket timeout is now
/// re-armed with whatever is left of this budget before every read.
const request_read_budget_ns: u64 = 10 * std.time.ns_per_s;

/// `serve` refuses a shorter daemon token; `start` mints 32 hex characters.
/// An empty token used to compare equal to a request with no credential.
pub const min_token_len: usize = 32;

/// How long the links `handoff` prints keep working.
pub const handoff_token_ttl_seconds: i64 = 15 * 60;

// Phase 12 Task 19: direct-connect server.
//
// ServerConfig captures the operator-tunable surface of the direct-connect
// server. Mirrors the reference `server/types.ts:13` ServerConfig. The
// idle-timeout / max-sessions enforcement and on-disk persistence land in
// Task 20 (server_session_index); here the config is consumed for defaults
// and the workspace fallback when a /sessions request omits `cwd`.
pub const ServerConfig = struct {
    /// Default workspace used when a /sessions request omits an explicit cwd.
    workspace: []const u8 = "",
    /// 0 means "never time out" (matches the reference convention).
    idle_timeout_ms: u64 = 0,
    /// 0 means "unlimited sessions" (matches the reference convention).
    max_sessions: usize = 0,
};

// In-memory direct-connect session registry. Task 20 persists this to disk;
// for Task 19 we keep a process-local map so the WS stream route can resolve a
// session id allocated by POST /sessions. Guarded by a mutex because the
// per-connection worker threads touch it concurrently.
const DirectSession = struct {
    session_id: []u8,
    work_dir: []u8,
    skip_permissions: bool,
    created_ts: i64,
};

var sessions_lock: std.Io.Mutex = .init;
var sessions_map: ?std.StringHashMap(DirectSession) = null;

// Task 20: operator-tunable limits, read by handleCreateSession (max-sessions
// refusal) and the idle sweep. Defaults to "unlimited / never time out" so the
// behavior is unchanged until an operator configures it. Installed once in
// `serve()`.
var server_config: ServerConfig = .{};

fn sessionsMap(allocator: std.mem.Allocator) *std.StringHashMap(DirectSession) {
    if (sessions_map == null) {
        sessions_map = std.StringHashMap(DirectSession).init(allocator);
    }
    return &sessions_map.?;
}

/// Register a freshly created direct-connect session. Takes ownership of the
/// duplicated id/work_dir slices. Caller holds no lock; this acquires it.
fn registerSession(allocator: std.mem.Allocator, session: DirectSession) !void {
    try sessions_lock.lock(rt.io);
    defer sessions_lock.unlock(rt.io);
    const map = sessionsMap(allocator);
    try map.put(session.session_id, session);
}

/// Look up a session by id under the lock; returns a snapshot copy of the
/// scalar fields the caller needs (work_dir is borrowed and stays valid while
/// the entry lives, which it does for the daemon's lifetime).
fn lookupSession(allocator: std.mem.Allocator, session_id: []const u8) ?DirectSession {
    sessions_lock.lock(rt.io) catch return null;
    defer sessions_lock.unlock(rt.io);
    const map = sessionsMap(allocator);
    return map.get(session_id);
}

pub const State = struct {
    pid: i32,
    port: u16,
    token: []u8,
    started_ts: i64,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        allocator.free(self.token);
    }
};

pub fn start(allocator: std.mem.Allocator) ![]u8 {
    // The child refuses an unknown role, and its stderr goes to a log the
    // caller may never open, so say it here before spawning anything.
    _ = daemonRoleFromEnvironment() catch |err| {
        reportBadRole();
        return err;
    };

    if (try loadState(allocator)) |loaded_state| {
        var state = loaded_state;
        defer state.deinit(allocator);
        if (isPidRunning(state.pid)) {
            return std.fmt.allocPrint(allocator, "daemon already running\tpid={d}\tport={d}", .{ state.pid, state.port });
        }
    }
    // Clear any stale state file from a previous crashed run so the poll
    // loop below doesn't read a ghost record.
    deleteState(allocator) catch {};

    const exe = try std.process.executablePathAlloc(rt.io, allocator);
    defer allocator.free(exe);

    const token = try randomHex(allocator, 16);
    defer allocator.free(token);

    // The child gets this process's whole environment plus the token. Passing
    // only the token (`environ_map` REPLACES the child environment) left it
    // without HOME, so it ran from `/tmp/.zcode`, wrote its state where this
    // process never looked, and lost ZCODE_DAEMON_ROLE, ZCODE_SESSIONS_DIR,
    // XDG_CONFIG_HOME and the proxy/CA variables.
    //
    // The token travels in the environment, not argv, so it is not in `ps`.
    // Port `0` makes the child bind an ephemeral port the kernel picks, so
    // nobody can pre-bind a well-known one and harvest tokens.
    var env_map = try buildChildEnv(allocator, token);
    defer env_map.deinit();

    const log_path = try daemonLogPath(allocator);
    defer allocator.free(log_path);
    if (std.fs.path.dirname(log_path)) |dir| try paths.ensureDir(dir);
    const log_file = try std.Io.Dir.cwd().createFile(rt.io, log_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });

    const child = std.process.spawn(rt.io, .{
        .argv = &.{ exe, "daemon", "serve", "0" },
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .{ .file = log_file },
        .stderr = .{ .file = log_file },
    }) catch |err| {
        log_file.close(rt.io);
        return err;
    };
    log_file.close(rt.io);
    const pid: i32 = @intCast(child.id orelse 0);

    // Ready means the child wrote its state file AND answers `/status` on
    // the port it recorded, not merely that the file appeared.
    const deadline_ns = clock.monotonicNanos() + 5 * std.time.ns_per_s;
    while (clock.monotonicNanos() < deadline_ns) {
        clock.sleepNanos(50 * std.time.ns_per_ms);
        const loaded_state = (try loadState(allocator)) orelse continue;
        var state = loaded_state;
        defer state.deinit(allocator);
        if (state.pid != pid) continue;
        if (!probeStatus(state.port)) continue;
        const state_path = try statePath(allocator);
        defer allocator.free(state_path);
        // The token itself stays in the 0600 state file; printing it put it
        // in terminal scrollback and CI logs.
        return std.fmt.allocPrint(
            allocator,
            "started daemon\tpid={d}\tport={d}\ttoken_file={s}",
            .{ state.pid, state.port, state_path },
        );
    }
    // The child never became ready. Kill it and remove whatever state it
    // wrote (SIGTERM skips its own cleanup), so no token is left behind.
    std.posix.kill(pid, std.posix.SIG.TERM) catch {};
    if (loadState(allocator) catch null) |loaded_state| {
        var state = loaded_state;
        defer state.deinit(allocator);
        if (state.pid == pid) deleteState(allocator) catch {};
    }
    std_io.stderrWriter().print("error: daemon start: the daemon did not answer within 5 seconds; its log is {s}\n", .{log_path}) catch {};
    return error.DaemonStartTimeout;
}

/// The daemon child's environment: a copy of this process's environment
/// with `ZCODE_DAEMON_TOKEN` set.
fn buildChildEnv(allocator: std.mem.Allocator, token: []const u8) !std.process.Environ.Map {
    var env_map = try @import("core/env.zig").parentEnvMap(allocator);
    errdefer env_map.deinit();
    try env_map.put("ZCODE_DAEMON_TOKEN", token);
    return env_map;
}

/// Where the daemon's stdout and stderr go: `<zcode_home>/daemon/daemon.log`.
fn daemonLogPath(allocator: std.mem.Allocator) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "daemon", "daemon.log" });
}

/// True when something on 127.0.0.1:`port` answers `GET /status` the way
/// this daemon does. The connection stays open after the request, as a real
/// client's would (`std_io.streamRead` is a true short read, so the server
/// answers without waiting for EOF); the reply is read until the daemon
/// closes, the buffer fills, or two seconds pass.
fn probeStatus(port: u16) bool {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    const conn = addr.connect(rt.io, .{ .mode = .stream }) catch return false;
    defer conn.close(rt.io);
    var req_buf: [128]u8 = undefined;
    const req = std.fmt.bufPrint(&req_buf, "GET /status HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{port}) catch return false;
    std_io.streamWriteAll(conn, req) catch return false;
    const deadline = clock.monotonicNanos() + 2 * std.time.ns_per_s;
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        armReadDeadline(conn.socket.handle, deadline) catch break;
        const n = std_io.streamRead(conn, buf[len..]) catch break;
        if (n == 0) break;
        len += n;
    }
    const reply = buf[0..len];
    return std.mem.startsWith(u8, reply, "HTTP/1.1 200") and
        std.mem.indexOf(u8, reply, "zcode-share-daemon") != null;
}

pub fn status(allocator: std.mem.Allocator) ![]u8 {
    if (try loadState(allocator)) |loaded_state| {
        var state = loaded_state;
        defer state.deinit(allocator);
        // Sanitize the redacted token prefix so a state file with
        // hostile bytes in the first 8 chars cannot smuggle an
        // ANSI escape into `daemon status` output. The prefix is
        // already truncated to 8 chars; we additionally escape any
        // C0 byte to \xHH.
        const display_safe = @import("core/display_safe.zig");
        const redacted = redactTokenForStatus(state.token);
        const safe_token = try display_safe.sanitize(allocator, redacted);
        defer allocator.free(safe_token);
        return std.fmt.allocPrint(
            allocator,
            "daemon\trunning={}\tpid={d}\tport={d}\ttoken={s}\tstarted={d}\n",
            .{ isPidRunning(state.pid), state.pid, state.port, safe_token, state.started_ts },
        );
    }
    return allocator.dupe(u8, "daemon\trunning=false\n");
}

pub fn stop(allocator: std.mem.Allocator) ![]u8 {
    var state = (try loadState(allocator)) orelse return allocator.dupe(u8, "daemon not running");
    defer state.deinit(allocator);

    if (isPidRunning(state.pid)) {
        std.posix.kill(state.pid, std.posix.SIG.TERM) catch {};
    }
    try deleteState(allocator);
    return std.fmt.allocPrint(allocator, "stopped daemon\tpid={d}", .{state.pid});
}

pub fn handoff(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    session_id: []const u8,
    label: ?[]const u8,
) ![]u8 {
    var saved = try session_bundles.shareSession(allocator, store, session_id, label);
    defer saved.deinit(allocator);

    var state = (try loadState(allocator)) orelse return std.fmt.allocPrint(
        allocator,
        "share bundle saved\tid={s}\tlabel={s}\tpath={s}\nstart the daemon to get a web handoff URL",
        .{ saved.id, saved.label, saved.path },
    );
    defer state.deinit(allocator);

    // The links carry a handoff token for this one bundle that expires in
    // `handoff_token_ttl_seconds`, never the daemon's own token. That one
    // opens every share plus /metrics, /otel and POST /sessions for the
    // daemon's whole life, and used to land in shell and browser history
    // and, through `session import <url>`, in `ps`.
    const file_name = std.fs.path.basename(saved.path);
    var token_buf: [handoff_token_max_len]u8 = undefined;
    const link_token = mintHandoffToken(&token_buf, state.token, file_name, clock.nowSeconds() + handoff_token_ttl_seconds);
    // The `import=` line carries no token: on this machine
    // `zcode session import` mints its own from the 0600 state file
    // (`localShareFetch`) and sends it as a header, so a copied command line
    // puts no credential in shell history or `ps`.
    return std.fmt.allocPrint(
        allocator,
        "share bundle saved\tid={s}\tlabel={s}\tpath={s}\nurl=http://127.0.0.1:{d}/share/{s}?token={s}\nweb=http://127.0.0.1:{d}/view/{s}?token={s}\nimport=zcode session import http://127.0.0.1:{d}/share/{s}\nexpires_in={d}m (these links open this bundle only; run `zcode daemon handoff` again for new ones)",
        .{ saved.id, saved.label, saved.path, state.port, file_name, link_token, state.port, file_name, link_token, state.port, file_name, @divTrunc(handoff_token_ttl_seconds, 60) },
    );
}

/// What `zcode session import <url>` should fetch when `url` is a share link
/// of this user's running daemon: the URL without its `token` query
/// parameter, and the bearer credential to send in an `Authorization`
/// header instead (the link's own handoff token, or a fresh one minted from
/// the 0600 state file when the link has none). Sending it as a header keeps
/// it out of curl's argv. Null for any other URL, or when no daemon state is
/// readable.
pub const LocalShareFetch = struct {
    url: []u8,
    bearer: []u8,

    pub fn deinit(self: *LocalShareFetch, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        allocator.free(self.bearer);
    }
};

pub fn localShareFetch(allocator: std.mem.Allocator, url: []const u8) !?LocalShareFetch {
    var state = (loadState(allocator) catch return null) orelse return null;
    defer state.deinit(allocator);
    return localShareFetchFor(allocator, url, state.port, state.token, clock.nowSeconds());
}

fn localShareFetchFor(allocator: std.mem.Allocator, url: []const u8, port: u16, master: []const u8, now: i64) !?LocalShareFetch {
    const scheme = "http://";
    if (!std.mem.startsWith(u8, url, scheme)) return null;
    const rest = url[scheme.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (!isLoopbackAuthority(rest[0..slash], port)) return null;
    const target = rest[slash..];
    const query_idx = std.mem.indexOfScalar(u8, target, '?');
    const path_only = if (query_idx) |i| target[0..i] else target;
    if (!std.mem.startsWith(u8, path_only, "/share/")) return null;
    const file_name = shareFileName(path_only) orelse return null;
    const query_text = if (query_idx) |i| target[i + 1 ..] else "";

    const bearer = if (getQueryParam(query_text, "token")) |presented|
        try allocator.dupe(u8, presented)
    else blk: {
        var buf: [handoff_token_max_len]u8 = undefined;
        break :blk try allocator.dupe(u8, mintHandoffToken(&buf, master, file_name, now + handoff_token_ttl_seconds));
    };
    errdefer allocator.free(bearer);
    const bare = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ scheme, rest[0..slash], path_only });
    return .{ .url = bare, .bearer = bearer };
}

/// `zcode daemon serve <port>`: the internal entry point `start` spawns.
/// The token comes from `ZCODE_DAEMON_TOKEN` only. The old fallback to a
/// token after the port on the command line put it in `ps` for every local
/// user, so it is refused with a message rather than honoured.
pub fn serveFromCli(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    port_arg: ?[]const u8,
    argv_token: ?[]const u8,
) !void {
    const stderr = std_io.stderrWriter();
    if (argv_token != null) {
        try stderr.writeAll("error: daemon serve: a token on the command line is visible to every local user in `ps`; pass it in ZCODE_DAEMON_TOKEN instead\n");
        return error.DaemonTokenOnCommandLine;
    }
    const port_str = port_arg orelse return error.MissingToolArg;
    const port = try std.fmt.parseInt(u16, port_str, 10);
    const token = std.mem.trim(u8, @import("core/env.zig").getenv("ZCODE_DAEMON_TOKEN") orelse "", " \t\r\n");
    if (token.len < min_token_len) {
        try stderr.print("error: daemon serve: ZCODE_DAEMON_TOKEN must hold at least {d} characters (use `zcode daemon start`, which makes one)\n", .{min_token_len});
        return error.DaemonTokenTooShort;
    }
    const owned = try allocator.dupe(u8, token);
    defer allocator.free(owned);
    try serve(allocator, store, port, owned);
}

pub fn serve(allocator: std.mem.Allocator, store: *session_store.Store, port: u16, token: []const u8) !void {
    // Fail closed on the two settings that decide who gets in, before
    // binding anything. An unknown role used to become `owner`, and an
    // empty token matched a request that sent none.
    if (token.len < min_token_len) return error.DaemonTokenTooShort;
    const principal_role = daemonRoleFromEnvironment() catch |err| {
        reportBadRole();
        return err;
    };

    const shares_dir = try sharesDir(allocator, store);
    defer allocator.free(shares_dir);

    initLimiters(allocator);
    defer deinitLimiters();

    // Bind to 127.0.0.1:port; when port is 0 the kernel picks an ephemeral
    // free port (the parent's `start` always passes 0 nowadays). After
    // listen() returns, `server.listen_address` holds the real bound port.
    // Reuse_address is intentionally false so two concurrent daemons cannot
    // share the socket -- the earlier hijack vector where a crashed daemon
    // left the port available for another local user to grab no longer
    // applies because the port is unpredictable.
    const _addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    var server = try _addr.listen(rt.io, .{ .reuse_address = false });
    defer server.deinit(rt.io);

    const bound_port = boundPort(server.socket.handle) orelse return error.DaemonBindFailed;
    // The child is now authoritative for state.json: it writes its own PID,
    // the kernel-assigned port, and the token it received via environment.
    // The parent `start()` polls for this file to appear.
    const self_pid: i32 = switch (@import("builtin").os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
    try writeStateFields(allocator, self_pid, bound_port, token, clock.nowSeconds());
    defer deleteState(allocator) catch {};

    // Task 20: install operator limits (defaults = unlimited / never time out)
    // and reconcile the persisted session index on start. Any session that was
    // running/starting when the previous daemon exited is now orphaned, so mark
    // it detached -- it can be resumed but is no longer attached to a live WS.
    server_config = .{};
    reconcileSessionIndexOnStart(allocator);

    // Accept connections and spawn one thread per client so a slow client
    // cannot block subsequent ones, up to `max_concurrent_connections`.
    while (true) {
        const accepted = try server.accept(rt.io);

        // Matching send timeout so a client that stops reading halfway
        // through our response can't wedge the writer. The read side gets
        // an absolute per-request deadline in `readRequest`.
        setSocketReadTimeout(accepted.socket.handle, 10) catch {};
        setSocketWriteTimeout(accepted.socket.handle, 10) catch {};

        if (active_connections.fetchAdd(1, .acq_rel) >= max_concurrent_connections) {
            _ = active_connections.fetchSub(1, .acq_rel);
            // A few hundred bytes into an empty socket buffer: this does not
            // block the accept loop.
            writeResponse(accepted, 503, "too many connections", "text/plain") catch {};
            accepted.close(rt.io);
            continue;
        }

        const ctx_ptr = allocator.create(ClientContext) catch {
            _ = active_connections.fetchSub(1, .acq_rel);
            accepted.close(rt.io);
            continue;
        };
        ctx_ptr.* = .{
            .allocator = allocator,
            .stream = accepted,
            .shares_dir = shares_dir,
            .token = token,
            .principal_role = principal_role,
            .bound_port = bound_port,
        };

        const thread = std.Thread.spawn(.{}, clientWorker, .{ctx_ptr}) catch {
            // If we cannot spawn a thread, fall back to handling this
            // connection inline rather than dropping it silently.
            clientWorker(ctx_ptr);
            continue;
        };
        thread.detach();
    }
}

fn boundPort(handle: std.posix.socket_t) ?u16 {
    var addr_buf: std.posix.sockaddr.storage = undefined;
    var addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    if (std.c.getsockname(handle, @ptrCast(&addr_buf), &addr_len) != 0) return null;
    const sin = @as(*const std.posix.sockaddr.in, @ptrCast(@alignCast(&addr_buf)));
    return std.mem.bigToNative(u16, sin.port);
}

const ClientContext = struct {
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    shares_dir: []const u8,
    token: []const u8,
    principal_role: rbac.Role,
    /// The port this daemon listens on; the only port a valid `Host` or
    /// `Origin` may name.
    bound_port: u16,
};

/// Serves one connection. The caller has counted it in `active_connections`.
fn clientWorker(ctx: *ClientContext) void {
    // Copy what the deferred cleanup needs before `destroy(ctx)` runs.
    // Defers run last-first, so the old `defer ctx.stream.close` placed
    // above `defer ctx.allocator.destroy(ctx)` read the socket out of freed
    // memory, and closed whatever descriptor the freed bytes held.
    const stream = ctx.stream;
    defer _ = active_connections.fetchSub(1, .acq_rel);
    defer stream.close(rt.io);
    defer ctx.allocator.destroy(ctx);

    const request = readRequest(ctx.allocator, ctx.stream, clock.monotonicNanos() + request_read_budget_ns) catch |err| {
        switch (err) {
            error.HttpHeaderTooLarge, error.HttpBodyTooLarge => writeResponse(ctx.stream, 413, "request too large", "text/plain") catch {},
            error.RequestTimeout => writeResponse(ctx.stream, 408, "request timeout", "text/plain") catch {},
            else => {},
        }
        return;
    };
    defer ctx.allocator.free(request);

    const credential = classifyCredential(request, ctx.token, clock.nowSeconds());

    // Per-IP keys: in the default deployment every peer is 127.0.0.1, so the
    // per-IP half matters only behind a proxy or with a configurable bind,
    // which is exactly when a silent constant is most expensive to find.
    var peer_buf: [64]u8 = undefined;
    const peer_key = if (peerAddress(ctx.stream.socket.handle)) |addr|
        formatPeerKey(addr, &peer_buf)
    else
        "unknown";
    if (chargeRateLimit(credential != .none, peer_key)) |retry| {
        writeRateLimitResponse(ctx.stream, retry) catch {};
        return;
    }

    handleRequest(ctx.allocator, ctx.stream, request, ctx.shares_dir, ctx.token, ctx.principal_role, ctx.bound_port, credential) catch {};
}

/// Charges one request to the budget its credential selects. Returns the
/// Retry-After seconds when that budget is empty, else null.
fn chargeRateLimit(authenticated: bool, peer_key: []const u8) ?u32 {
    limiter_lock.lockUncancelable(rt.io);
    defer limiter_lock.unlock(rt.io);
    if (authenticated) {
        if (auth_limiter.tryAcquire()) return null;
        return @max(1, auth_limiter.retryAfterSeconds());
    }
    if (anon_limiter.tryAcquire() and anon_ip_limiter.tryAcquire(peer_key)) return null;
    return @max(1, @max(anon_limiter.retryAfterSeconds(), anon_ip_limiter.retryAfterSeconds(peer_key)));
}

/// Apply SO_RCVTIMEO to the socket so blocking reads return after `seconds`.
fn setSocketReadTimeout(fd: std.posix.socket_t, seconds: u32) !void {
    if (@import("builtin").os.tag == .windows) return; // skip on windows
    const tv = std.posix.timeval{ .sec = @intCast(seconds), .usec = 0 };
    try std.posix.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&tv),
    );
}

/// Apply SO_SNDTIMEO so a stalled-reader client can't wedge the
/// single-threaded accept loop during response write.
fn setSocketWriteTimeout(fd: std.posix.socket_t, seconds: u32) !void {
    if (@import("builtin").os.tag == .windows) return;
    const tv = std.posix.timeval{ .sec = @intCast(seconds), .usec = 0 };
    try std.posix.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        std.mem.asBytes(&tv),
    );
}

/// Resolve the remote address of an accepted connection.
///
/// `std.Io.net.Server.accept` hands back a bare `Stream` with no peer address
/// attached, so ask the kernel directly -- the same `std.c` round trip the
/// accept loop already makes with `getsockname` to learn its own
/// kernel-assigned port. Returns null when the syscall fails or the address
/// family is neither INET nor INET6, and the caller then falls back to one
/// shared bucket, which is no worse than the constant key this replaced.
fn peerAddress(handle: std.posix.socket_t) ?std.Io.net.IpAddress {
    var storage: std.posix.sockaddr.storage = undefined;
    var storage_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    if (std.c.getpeername(handle, @ptrCast(&storage), &storage_len) != 0) return null;
    return switch (storage.family) {
        std.posix.AF.INET => blk: {
            const sin: *const std.posix.sockaddr.in = @ptrCast(@alignCast(&storage));
            break :blk .{ .ip4 = .{
                .bytes = @bitCast(sin.addr),
                .port = std.mem.bigToNative(u16, sin.port),
            } };
        },
        std.posix.AF.INET6 => blk: {
            const sin6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(&storage));
            break :blk .{ .ip6 = .{
                .bytes = sin6.addr,
                .port = std.mem.bigToNative(u16, sin6.port),
            } };
        },
        else => null,
    };
}

fn formatPeerKey(address: std.Io.net.IpAddress, buf: *[64]u8) []const u8 {
    // Key the per-IP limiter on the source IP. The previous version keyed
    // on the ephemeral source port, which changes every TCP connection and
    // defeated the per-IP limit entirely.
    return switch (address) {
        .ip4 => |ip4| blk: {
            const octets = ip4.bytes;
            const written = std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ octets[0], octets[1], octets[2], octets[3] }) catch break :blk "unknown";
            break :blk written;
        },
        .ip6 => |ip6| blk: {
            const words = ip6.bytes;
            const written = std.fmt.bufPrint(buf, "v6:{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
                (@as(u16, words[0]) << 8) | words[1],
                (@as(u16, words[2]) << 8) | words[3],
                (@as(u16, words[4]) << 8) | words[5],
                (@as(u16, words[6]) << 8) | words[7],
                (@as(u16, words[8]) << 8) | words[9],
                (@as(u16, words[10]) << 8) | words[11],
                (@as(u16, words[12]) << 8) | words[13],
                (@as(u16, words[14]) << 8) | words[15],
            }) catch break :blk "unknown";
            break :blk written;
        },
    };
}

fn writeRateLimitResponse(stream: std.Io.net.Stream, retry_after: u32) !void {
    var buf: [256]u8 = undefined;
    const body = "rate limited";
    const header = std.fmt.bufPrint(&buf, "HTTP/1.1 429 Too Many Requests\r\nRetry-After: {d}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ retry_after, body.len }) catch return;
    try std_io.streamWriteAll(stream, header);
    try std_io.streamWriteAll(stream, body);
}

fn handleRequest(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    request: []const u8,
    shares_dir: []const u8,
    token: []const u8,
    principal_role: rbac.Role,
    bound_port: u16,
    credential: Credential,
) !void {
    const target = requestTarget(request) orelse {
        try writeResponse(stream, 400, "bad request", "text/plain");
        return;
    };

    // DNS rebinding: a page on attacker.example whose name now resolves to
    // 127.0.0.1 can make the browser talk to this port, but the browser
    // still sends `Host: attacker.example:<port>`. Only a loopback name with
    // this daemon's port is served. A cross-site `Origin` (a page's fetch,
    // or a WebSocket opened from another site) is refused the same way.
    if (!hostAllowed(request, bound_port)) {
        try writeResponse(stream, 421, "unexpected Host header; use http://127.0.0.1:<port>/", "text/plain");
        return;
    }
    if (!originAllowed(request, bound_port)) {
        try writeResponse(stream, 403, "cross-origin request refused", "text/plain");
        return;
    }

    const query = std.mem.indexOfScalar(u8, target, '?');
    const path_only = if (query) |idx| target[0..idx] else target;

    if (std.mem.eql(u8, path_only, "/status")) {
        try writeResponse(stream, 200, "{\"ok\":true,\"service\":\"zcode-share-daemon\"}", "application/json");
        return;
    }

    if (std.mem.eql(u8, path_only, "/")) {
        try writeResponse(stream, 200, handoffLandingHtml, "text/html; charset=utf-8");
        return;
    }

    // Direct-connect session creation. POST /sessions allocates a session,
    // registers it, and returns the {session_id, ws_url, work_dir} contract.
    // It registers an agent session at a cwd of the caller's choosing, so it
    // needs the daemon token and the editor role (a viewer used to be
    // enough), and a session that bypasses permission prompts needs owner.
    if (std.mem.eql(u8, path_only, "/sessions")) {
        const method = requestMethod(request) orelse "";
        if (!std.mem.eql(u8, method, "POST")) {
            try writeResponse(stream, 405, "method not allowed", "text/plain");
            return;
        }
        if (credential != .master or !rbac.authorize(principal_role, .session_write)) {
            try writeResponse(stream, 403, "forbidden", "text/plain");
            return;
        }
        const body = requestBody(request);
        if (bodySkipsPermissions(allocator, body) and !rbac.authorize(principal_role, .session_bypass)) {
            try writeResponse(stream, 403, "sessions that skip permission prompts need the owner role", "text/plain");
            return;
        }
        try handleCreateSession(allocator, stream, body, bound_port);
        return;
    }

    // WebSocket stream for a created session. The framing primitives live
    // in mcp/websocket.zig (server mode). The stream carries user input into
    // the session, so it is gated like creating one.
    if (std.mem.startsWith(u8, path_only, "/sessions/") and std.mem.endsWith(u8, path_only, "/stream")) {
        if (credential != .master or !rbac.authorize(principal_role, .session_write)) {
            try writeResponse(stream, 403, "forbidden", "text/plain");
            return;
        }
        const id = sessionIdFromStreamTarget(target) orelse {
            try writeResponse(stream, 400, "bad session path", "text/plain");
            return;
        };
        const session = lookupSession(allocator, id) orelse {
            try writeResponse(stream, 404, "session not found", "text/plain");
            return;
        };
        try handleSessionStream(allocator, stream, request, session);
        return;
    }

    if (std.mem.eql(u8, path_only, "/metrics")) {
        if (credential != .master or !rbac.authorize(principal_role, .audit_read)) {
            try writeResponse(stream, 403, "forbidden", "text/plain");
            return;
        }
        const metrics_body = metrics_mod.globalMetrics().renderPrometheus(allocator) catch {
            try writeResponse(stream, 500, "metrics error", "text/plain");
            return;
        };
        defer allocator.free(metrics_body);
        try writeResponse(stream, 200, metrics_body, "text/plain; version=0.0.4; charset=utf-8");
        return;
    }

    if (std.mem.eql(u8, path_only, "/otel")) {
        if (credential != .master or !rbac.authorize(principal_role, .audit_read)) {
            try writeResponse(stream, 403, "forbidden", "text/plain");
            return;
        }
        const otel_body = otel_mod.renderOtlpJson(allocator) catch {
            try writeResponse(stream, 500, "otel export error", "text/plain");
            return;
        };
        defer allocator.free(otel_body);
        try writeResponse(stream, 200, otel_body, "application/json");
        return;
    }

    if (!(std.mem.startsWith(u8, path_only, "/share/") or std.mem.startsWith(u8, path_only, "/view/"))) {
        try writeResponse(stream, 404, "not found", "text/plain");
        return;
    }

    const is_view = std.mem.startsWith(u8, path_only, "/view/");
    const file_name = shareFileName(path_only) orelse {
        // Reject anything that isn't a simple file name (no slashes, no
        // parent-directory references, no null bytes). An attacker who can
        // plant a symlink under shares_dir could otherwise make the daemon
        // serve /etc/passwd.
        try writeResponse(stream, 400, "bad share name", "text/plain");
        return;
    };

    // The daemon token (as a header) opens every share; a handoff token
    // opens only the bundle it was minted for, until it expires.
    const allowed = switch (credential) {
        .master => true,
        .handoff => |covered| std.mem.eql(u8, covered.file_name, file_name),
        .none => false,
    };
    if (!allowed) {
        try writeResponse(stream, 403, "forbidden", "text/plain");
        return;
    }

    const endpoint: rbac.Endpoint = if (is_view) .view_render else .share_read;
    if (!rbac.authorize(principal_role, endpoint)) {
        try writeResponse(stream, 403, "forbidden", "text/plain");
        return;
    }

    const share_path = try std.fs.path.join(allocator, &.{ shares_dir, file_name });
    defer allocator.free(share_path);
    // Realpath-contain: resolve symlinks and verify the resolved path
    // still lives under shares_dir. A symlink planted inside shares_dir
    // that points at /etc/passwd would otherwise return the target
    // file's contents.
    //
    // The RESOLVED path is what we then read (via O_NOFOLLOW), so the check
    // and the open name the same inode. Re-reading `share_path` here instead
    // would re-walk the unresolved name and reopen the symlink race the
    // check exists to close.
    const resolved = resolveWithin(allocator, share_path, shares_dir) orelse {
        // A name that does not resolve at all simply is not there, and the
        // caller is already past the token check -- so keep answering a typo
        // with 404 as before, and reserve 403 for a name that exists but
        // escapes the shares dir.
        const exists = blk: {
            std.Io.Dir.cwd().access(rt.io, share_path, .{}) catch break :blk false;
            break :blk true;
        };
        try writeResponse(
            stream,
            if (exists) 403 else 404,
            if (exists) "forbidden" else "share not found",
            "text/plain",
        );
        return;
    };
    defer allocator.free(resolved);
    const body = openShareNoFollow(allocator, resolved, 8 * 1024 * 1024) catch {
        try writeResponse(stream, 404, "share not found", "text/plain");
        return;
    };
    defer allocator.free(body);
    if (is_view) {
        // The page's links carry a handoff token, never the daemon token:
        // the one the visitor came with, or a fresh one when they came with
        // the daemon token in a header.
        var token_buf: [handoff_token_max_len]u8 = undefined;
        const link_token = switch (credential) {
            .handoff => |covered| covered.token,
            else => mintHandoffToken(&token_buf, token, file_name, clock.nowSeconds() + handoff_token_ttl_seconds),
        };
        const json_url = try std.fmt.allocPrint(allocator, "/share/{s}?token={s}", .{ file_name, link_token });
        defer allocator.free(json_url);
        const html = try renderShareHtml(allocator, file_name, json_url, body, bound_port);
        defer allocator.free(html);
        try writeResponse(stream, 200, html, "text/html; charset=utf-8");
        return;
    }

    try writeResponse(stream, 200, body, "application/json");
}

/// The share file a `/share/<name>` or `/view/<name>` path names, or null
/// when it is not one plain file name.
fn shareFileName(path_only: []const u8) ?[]const u8 {
    const route_prefix = if (std.mem.startsWith(u8, path_only, "/view/")) "/view/" else if (std.mem.startsWith(u8, path_only, "/share/")) "/share/" else return null;
    const file_name = std.fs.path.basename(path_only[route_prefix.len..]);
    if (file_name.len == 0 or
        std.mem.indexOfScalar(u8, file_name, '/') != null or
        std.mem.indexOfScalar(u8, file_name, 0) != null or
        std.mem.eql(u8, file_name, "..") or
        std.mem.eql(u8, file_name, "."))
    {
        return null;
    }
    return file_name;
}

/// What a request proved about its sender.
const Credential = union(enum) {
    none,
    /// `Authorization: Bearer <daemon token>`. Header only: the daemon token
    /// in a query string is not accepted on any route.
    master,
    /// A handoff token (query `?token=` or bearer header) that is valid for
    /// the share file the request names. Both slices borrow the request.
    handoff: struct { file_name: []const u8, token: []const u8 },
};

fn classifyCredential(request: []const u8, master: []const u8, now: i64) Credential {
    const bearer = extractBearerToken(request);
    if (bearer) |presented| {
        if (master.len >= min_token_len and constantTimeTokenEquals(presented, master)) return .master;
    }
    const target = requestTarget(request) orelse return .none;
    const query_idx = std.mem.indexOfScalar(u8, target, '?');
    const path_only = if (query_idx) |i| target[0..i] else target;
    const file_name = shareFileName(path_only) orelse return .none;
    const query_text = if (query_idx) |i| target[i + 1 ..] else "";
    const presented = bearer orelse getQueryParam(query_text, "token") orelse return .none;
    if (!verifyHandoffToken(presented, master, file_name, now)) return .none;
    return .{ .handoff = .{ .file_name = file_name, .token = presented } };
}

// --- Handoff tokens -----------------------------------------------------
//
// `zh1.<expires-unix>.<hex HMAC-SHA256>`, keyed with the daemon token over
// the share file name and the expiry. `zcode daemon handoff` mints them in
// its own process from the token in the 0600 state file; the daemon checks
// them with the same key, so nothing has to be stored. A link opens one
// bundle and stops working after `handoff_token_ttl_seconds`.

const handoff_token_prefix = "zh1.";
const handoff_mac_hex_len = 64;
/// Prefix, up to 19 expiry digits, the dot, and the MAC.
pub const handoff_token_max_len = handoff_token_prefix.len + 19 + 1 + handoff_mac_hex_len;

fn handoffMac(master: []const u8, file_name: []const u8, expires: i64) [32]u8 {
    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac = HmacSha256.init(master);
    mac.update("zcode-share-handoff-v1\x00");
    mac.update(file_name);
    mac.update("\x00");
    var num_buf: [24]u8 = undefined;
    mac.update(std.fmt.bufPrint(&num_buf, "{d}", .{expires}) catch unreachable);
    var out: [32]u8 = undefined;
    mac.final(&out);
    return out;
}

pub fn mintHandoffToken(buf: *[handoff_token_max_len]u8, master: []const u8, file_name: []const u8, expires: i64) []const u8 {
    const mac_hex = std.fmt.bytesToHex(handoffMac(master, file_name, expires), .lower);
    return std.fmt.bufPrint(buf, "{s}{d}.{s}", .{ handoff_token_prefix, expires, &mac_hex }) catch unreachable;
}

fn verifyHandoffToken(presented: []const u8, master: []const u8, file_name: []const u8, now: i64) bool {
    if (master.len < min_token_len) return false;
    if (!std.mem.startsWith(u8, presented, handoff_token_prefix)) return false;
    const rest = presented[handoff_token_prefix.len..];
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return false;
    const expiry_text = rest[0..dot];
    const mac_hex = rest[dot + 1 ..];
    if (expiry_text.len == 0 or expiry_text.len > 19 or mac_hex.len != handoff_mac_hex_len) return false;
    for (expiry_text) |c| if (!std.ascii.isDigit(c)) return false;
    const expires = std.fmt.parseInt(i64, expiry_text, 10) catch return false;
    if (now > expires) return false;
    // A key holder minting a year-long link is not a handoff; refuse any
    // expiry further out than one lifetime (plus a minute of clock drift).
    if (expires - now > handoff_token_ttl_seconds + 60) return false;
    var presented_mac: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&presented_mac, mac_hex) catch return false;
    const expected = handoffMac(master, file_name, expires);
    return std.crypto.timing_safe.eql([32]u8, presented_mac, expected);
}

// --- Host / Origin ------------------------------------------------------

/// The value of the first `name:` header line, trimmed, or null.
fn headerValue(request: []const u8, name: []const u8) ?[]const u8 {
    const first_eol = std.mem.indexOf(u8, request, "\r\n") orelse return null;
    var remaining = request[first_eol + 2 ..];
    while (remaining.len > 0) {
        const line_end = std.mem.indexOf(u8, remaining, "\r\n") orelse remaining.len;
        const line = remaining[0..line_end];
        if (line.len == 0) return null; // end of headers
        if (line.len > name.len and line[name.len] == ':' and std.ascii.startsWithIgnoreCase(line, name)) {
            return std.mem.trim(u8, line[name.len + 1 ..], " \t");
        }
        if (line_end == remaining.len) return null;
        remaining = remaining[line_end + 2 ..];
    }
    return null;
}

/// `127.0.0.1:<port>`, `localhost:<port>` or `[::1]:<port>`, nothing else.
fn isLoopbackAuthority(authority: []const u8, port: u16) bool {
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return false;
    const host = authority[0..colon];
    const port_text = authority[colon + 1 ..];
    const parsed_port = std.fmt.parseInt(u16, port_text, 10) catch return false;
    if (parsed_port != port) return false;
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
}

fn hostAllowed(request: []const u8, port: u16) bool {
    const host = headerValue(request, "Host") orelse return false;
    return isLoopbackAuthority(host, port);
}

/// No `Origin` (curl, zcode, a top-level navigation) is fine; a present one
/// must be this daemon's own loopback origin.
fn originAllowed(request: []const u8, port: u16) bool {
    const origin = headerValue(request, "Origin") orelse return true;
    const scheme = "http://";
    if (!std.ascii.startsWithIgnoreCase(origin, scheme)) return false;
    return isLoopbackAuthority(origin[scheme.len..], port);
}

/// Extract `<id>` from a `/sessions/<id>/stream` target (query stripped).
/// Rejects ids containing path separators or empty ids.
fn sessionIdFromStreamTarget(target: []const u8) ?[]const u8 {
    const query = std.mem.indexOfScalar(u8, target, '?');
    const path_only = if (query) |idx| target[0..idx] else target;
    const prefix = "/sessions/";
    const suffix = "/stream";
    if (!std.mem.startsWith(u8, path_only, prefix)) return null;
    if (!std.mem.endsWith(u8, path_only, suffix)) return null;
    const id = path_only[prefix.len .. path_only.len - suffix.len];
    if (id.len == 0) return null;
    if (std.mem.indexOfScalar(u8, id, '/') != null) return null;
    if (std.mem.indexOfScalar(u8, id, 0) != null) return null;
    return id;
}

/// Build the JSON body for a POST /sessions response. Pure (no IO) so the
/// response contract is unit-testable without a socket. The reference returns
/// `{session_id, ws_url, work_dir}` (createDirectConnectSession.ts:26).
fn buildSessionResponseBody(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    work_dir: []const u8,
    port: u16,
) ![]u8 {
    const ws_url = try std.fmt.allocPrint(allocator, "ws://127.0.0.1:{d}/sessions/{s}/stream", .{ port, session_id });
    defer allocator.free(ws_url);
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("{f}", .{std.json.fmt(.{
        .session_id = session_id,
        .ws_url = ws_url,
        .work_dir = work_dir,
    }, .{})});
    return out.toOwnedSlice();
}

/// Resolve the workspace for a new session: the request body's `cwd` when
/// present and absolute, else the daemon's configured workspace, else the
/// process cwd. Returns an owned slice.
fn resolveWorkDir(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    if (body.len > 0) {
        var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, body, .{}) catch null;
        if (parsed) |*p| {
            defer p.deinit();
            if (p.value == .object) {
                const obj = &p.value.object;
                if (getString(obj.*, "cwd")) |cwd| {
                    if (cwd.len > 0 and std.fs.path.isAbsolute(cwd)) {
                        return allocator.dupe(u8, cwd);
                    }
                }
            }
        }
    }
    // Fall back to the daemon's current working directory.
    return std.process.currentPathAlloc(rt.io, allocator);
}

/// Whether the request body asks to skip permission prompts.
fn bodySkipsPermissions(allocator: std.mem.Allocator, body: []const u8) bool {
    if (body.len == 0) return false;
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, body, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const v = parsed.value.object.get("dangerously_skip_permissions") orelse return false;
    return switch (v) {
        .bool => |b| b,
        else => false,
    };
}

fn handleCreateSession(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    body: []const u8,
    port: u16,
) !void {
    // Task 20: refuse beyond the configured max-sessions limit (0 = unlimited).
    if (sessionIndexAtCapacity(allocator)) {
        try writeResponse(stream, 429, "max sessions reached", "text/plain");
        return;
    }

    const hex = randomHex(allocator, 12) catch {
        try writeResponse(stream, 500, "session id error", "text/plain");
        return;
    };
    defer allocator.free(hex);
    const session_id = try std.fmt.allocPrint(allocator, "dc-{s}", .{hex});
    defer allocator.free(session_id);

    const work_dir = resolveWorkDir(allocator, body) catch {
        try writeResponse(stream, 500, "workdir error", "text/plain");
        return;
    };
    // Duplicate for the registry; the response body borrows the local copies.
    // `registerSession` owns both once it succeeds, so nothing after it may
    // free them: a client that hung up before the response was written used to
    // leave the registry holding freed memory.
    const reg_id = allocator.dupe(u8, session_id) catch |err| {
        allocator.free(work_dir);
        return err;
    };
    const skip = bodySkipsPermissions(allocator, body);

    registerSession(allocator, .{
        .session_id = reg_id,
        .work_dir = work_dir,
        .skip_permissions = skip,
        .created_ts = clock.nowSeconds(),
    }) catch {
        allocator.free(reg_id);
        allocator.free(work_dir);
        try writeResponse(stream, 500, "session register error", "text/plain");
        return;
    };

    // Task 20: persist the session so a detached one survives a daemon restart.
    // Best-effort; failure does not abort creation (in-memory map is live-auth).
    if (!persistSessionToIndex(allocator, session_id, work_dir, skip)) {
        std.log.warn("daemon: failed to persist session {s} to index", .{session_id});
    }

    const resp = try buildSessionResponseBody(allocator, session_id, work_dir, port);
    defer allocator.free(resp);
    try writeResponse(stream, 200, resp, "application/json");
}

/// Drive the WebSocket session stream. Completes the RFC 6455 handshake, emits
/// an initial `system`/`init` SDK frame, then reads inbound frames (user input
/// / control_request interrupt) and echoes a terminal `result` frame.
///
/// The live AgentRuntime execution is the Task 19 integration piece deferred
/// per the plan ("land the route + handshake + message envelope first, then the
/// live agent streaming"). This wires the handshake + SDK-message envelope so
/// the framing contract is exercised end-to-end; running a full agent loop in
/// the daemon worker is left to the integration follow-up.
fn handleSessionStream(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    request: []const u8,
    session: DirectSession,
) !void {
    const client_key = websocket.parseUpgradeRequest(request) orelse {
        try writeResponse(stream, 400, "expected websocket upgrade", "text/plain");
        return;
    };
    try websocket.sendUpgradeResponse(stream, client_key);

    // Emit the init system frame announcing the session + work dir.
    {
        const init_payload = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
            .work_dir = session.work_dir,
            .skip_permissions = session.skip_permissions,
        }, .{})});
        defer allocator.free(init_payload);
        const init_msg = sdk_message.SdkMessage{
            .msg_type = .system,
            .session_id = session.session_id,
            .subtype = "init",
            .payload_json = init_payload,
        };
        try writeSdkFrame(allocator, stream, init_msg);
    }

    // Read inbound frames until the client closes or interrupts. Inbound
    // frames are masked (client -> server). An interrupt control_request or a
    // close frame ends the stream.
    while (true) {
        var frame = websocket.readFrame(allocator, stream, 60_000, .server) catch break;
        defer frame.deinit(allocator);
        switch (frame.opcode) {
            .close => break,
            .ping => {
                websocket.writePongFrame(stream, frame.payload) catch break;
            },
            .text => {
                // Parse the inbound SDK frame; an interrupt control_request
                // terminates the stream with a result.
                var parsed = sdk_message.parse(allocator, frame.payload) catch continue;
                defer parsed.deinit();
                if (parsed.message.msg_type == .control_request and
                    std.mem.eql(u8, parsed.message.subtype, "interrupt"))
                {
                    break;
                }
            },
            else => {},
        }
    }

    // Terminal result frame, then a clean close.
    const result_msg = sdk_message.SdkMessage{
        .msg_type = .result,
        .session_id = session.session_id,
        .subtype = "success",
        .text = "session stream closed",
    };
    writeSdkFrame(allocator, stream, result_msg) catch {};
    websocket.writeCloseFrame(stream) catch {};
}

/// Serialize an SDK message and write it as a single WebSocket text frame
/// (newline-delimited JSON per directConnectManager.ts:64-67).
fn writeSdkFrame(allocator: std.mem.Allocator, stream: std.Io.net.Stream, msg: sdk_message.SdkMessage) !void {
    const json = try msg.serialize(allocator);
    defer allocator.free(json);
    const framed = try std.fmt.allocPrint(allocator, "{s}\n", .{json});
    defer allocator.free(framed);
    try websocket.writeTextFrame(stream, framed);
}

/// The role every authenticated request runs as: `ZCODE_DAEMON_ROLE`, or
/// `owner` when it is unset (a local bearer-token daemon's historic role).
/// A value that names no role is an error, never `owner`: a typo such as
/// `veiwer` used to grant full rights.
fn daemonRoleFromEnvironment() error{InvalidDaemonRole}!rbac.Role {
    const raw = @import("core/env.zig").getenv("ZCODE_DAEMON_ROLE") orelse return .owner;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return .owner;
    return parseDaemonRole(raw) orelse error.InvalidDaemonRole;
}

fn reportBadRole() void {
    const raw = @import("core/env.zig").getenv("ZCODE_DAEMON_ROLE") orelse "";
    const display_safe = @import("core/display_safe.zig");
    const safe = display_safe.sanitize(rt.gpa, raw[0..@min(raw.len, 64)]) catch return;
    defer rt.gpa.free(safe);
    std_io.stderrWriter().print(
        "error: ZCODE_DAEMON_ROLE '{s}' is not a role; use one of {s}, or unset it for owner\n",
        .{ safe, rbac.Role.names },
    ) catch {};
}

fn parseDaemonRole(raw: []const u8) ?rbac.Role {
    return rbac.Role.parse(raw);
}

/// Read one request: headers up to 16 KiB, then a body up to 64 KiB when
/// `Content-Length` announces one. `deadline_ns` (on `clock.monotonicNanos`)
/// bounds the whole read: before every read the socket timeout is set to
/// what is left, and `error.RequestTimeout` ends it once nothing is.
fn readRequest(allocator: std.mem.Allocator, stream: std.Io.net.Stream, deadline_ns: u64) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    var buf: [1024]u8 = undefined;
    while (true) {
        try armReadDeadline(stream.socket.handle, deadline_ns);
        const n = try std_io.streamRead(stream, &buf);
        if (n == 0) break;
        try out.appendSlice(buf[0..n]);
        if (std.mem.indexOf(u8, out.items(), "\r\n\r\n") != null) break;
        if (out.items().len > 16 * 1024) return error.HttpHeaderTooLarge;
    }

    // If the request carries a body (POST /sessions), keep reading until we
    // have Content-Length bytes past the header terminator. Bodies are capped
    // so a hostile client cannot exhaust memory.
    const header_end = std.mem.indexOf(u8, out.items(), "\r\n\r\n") orelse return out.toOwnedSlice();
    const body_start = header_end + 4;
    const content_length = parseContentLength(out.items()) orelse return out.toOwnedSlice();
    const max_body: usize = 64 * 1024;
    if (content_length > max_body) return error.HttpBodyTooLarge;
    while (out.items().len - body_start < content_length) {
        try armReadDeadline(stream.socket.handle, deadline_ns);
        const n = try std_io.streamRead(stream, &buf);
        if (n == 0) break;
        try out.appendSlice(buf[0..n]);
        if (out.items().len > 16 * 1024 + max_body) return error.HttpBodyTooLarge;
    }
    return out.toOwnedSlice();
}

/// Wait until `fd` is readable, or fail with `error.RequestTimeout` once
/// `deadline_ns` has passed.
///
/// This is a `poll`, not a socket timeout: in Zig 0.17 a socket read that
/// comes back with EAGAIN (which is what `SO_RCVTIMEO` produces) is treated
/// as a programmer error, a panic in Debug builds and `error.Unexpected`
/// otherwise. Waiting first means the read only runs once there is
/// something to read. (`SO_RCVTIMEO`, set at accept, stays as a backstop for
/// a read that keeps waiting after its first bytes.)
fn armReadDeadline(fd: std.posix.socket_t, deadline_ns: u64) !void {
    if (@import("builtin").os.tag == .windows) return;
    while (true) {
        const now = clock.monotonicNanos();
        if (now >= deadline_ns) return error.RequestTimeout;
        const left_ms: i32 = @intCast(@min(@as(u64, std.math.maxInt(i32)), (deadline_ns - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms));
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, left_ms) catch |err| switch (err) {
            else => return err,
        };
        if (ready > 0) return; // readable, at EOF, or in error: let the read say which
    }
}

/// Parse a `Content-Length:` header value (case-insensitive header name) from
/// the request text. Returns null when absent or unparseable.
fn parseContentLength(request: []const u8) ?usize {
    const first_eol = std.mem.indexOf(u8, request, "\r\n") orelse return null;
    var remaining = request[first_eol + 2 ..];
    while (remaining.len > 0) {
        const line_end = std.mem.indexOf(u8, remaining, "\r\n") orelse remaining.len;
        const line = remaining[0..line_end];
        if (line.len == 0) return null;
        if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
            const value = std.mem.trim(u8, line["Content-Length:".len..], " \t");
            return std.fmt.parseInt(usize, value, 10) catch null;
        }
        if (line_end == remaining.len) return null;
        remaining = remaining[line_end + 2 ..];
    }
    return null;
}

/// Extract the HTTP method token from the request line ("POST /x HTTP/1.1").
fn requestMethod(request: []const u8) ?[]const u8 {
    const line_end = std.mem.indexOf(u8, request, "\r\n") orelse request.len;
    const line = request[0..line_end];
    const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    return line[0..first_space];
}

/// Return the request body (everything after the header terminator), or empty.
fn requestBody(request: []const u8) []const u8 {
    const header_end = std.mem.indexOf(u8, request, "\r\n\r\n") orelse return "";
    return request[header_end + 4 ..];
}

fn requestTarget(request: []const u8) ?[]const u8 {
    const line_end = std.mem.indexOf(u8, request, "\r\n") orelse request.len;
    const line = request[0..line_end];
    const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const second_space = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return null;
    if (second_space <= first_space) return null;
    return line[first_space + 1 .. second_space];
}

fn getQueryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

fn writeResponse(stream: std.Io.net.Stream, status_code: u16, body: []const u8, content_type: []const u8) !void {
    var prefix_buf: [1024]u8 = undefined;
    const prefix = try std.fmt.bufPrint(
        &prefix_buf,
        "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'\r\nConnection: close\r\n\r\n",
        .{ status_code, reasonPhrase(status_code), content_type, body.len },
    );
    try std_io.streamWriteAll(stream, prefix);
    try std_io.streamWriteAll(stream, body);
}

fn renderShareHtml(allocator: std.mem.Allocator, file_name: []const u8, json_url: []const u8, body: []const u8, port: u16) ![]u8 {
    const escaped_preview = try htmlEscapeAlloc(allocator, body);
    defer allocator.free(escaped_preview);
    const import_command = try std.fmt.allocPrint(allocator, "zcode session import http://127.0.0.1:{d}{s}", .{ port, json_url });
    defer allocator.free(import_command);
    const escaped_command = try htmlEscapeAlloc(allocator, import_command);
    defer allocator.free(escaped_command);
    const escaped_name = try htmlEscapeAlloc(allocator, file_name);
    defer allocator.free(escaped_name);
    const escaped_url = try htmlEscapeAlloc(allocator, json_url);
    defer allocator.free(escaped_url);
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();

    try w.writeAll(
        \\<!doctype html>
        \\<html lang="en">
        \\<head>
        \\  <meta charset="utf-8">
        \\  <meta name="viewport" content="width=device-width, initial-scale=1">
        \\  <title>zcode Session Handoff</title>
        \\  <style>
        \\    :root { color-scheme: light; --ink:#11203a; --muted:#5e6b80; --line:#d6dce7; --bg:#f6f8fb; --card:#ffffff; --accent:#0d6efd; }
        \\    body { margin:0; padding:32px 20px; font:15px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif; background:linear-gradient(180deg,#f6f8fb 0,#eef3fa 100%); color:var(--ink); }
        \\    .shell { max-width:960px; margin:0 auto; }
        \\    .card { background:var(--card); border:1px solid var(--line); border-radius:16px; padding:20px 22px; box-shadow:0 10px 28px rgba(17,32,58,0.08); }
        \\    h1 { margin:0 0 10px; font-size:28px; }
        \\    p { margin:0 0 14px; color:var(--muted); }
        \\    .row { display:flex; gap:12px; flex-wrap:wrap; margin:18px 0; }
        \\    a.button { display:inline-block; padding:10px 14px; border-radius:10px; background:var(--accent); color:white; text-decoration:none; font-weight:600; }
        \\    a.link { color:var(--accent); text-decoration:none; font-weight:600; }
        \\    pre { margin:0; padding:14px; background:#0f172a; color:#e5edf8; border-radius:12px; overflow:auto; white-space:pre-wrap; word-break:break-word; }
        \\    code.inline { font-family:ui-monospace,SFMono-Regular,Menlo,monospace; background:#eef3fa; border:1px solid var(--line); border-radius:6px; padding:2px 6px; color:var(--ink); }
        \\    .meta { margin-top:18px; font-size:13px; color:var(--muted); }
        \\  </style>
        \\</head>
        \\<body>
        \\  <div class="shell">
        \\    <div class="card">
        \\      <h1>Session Handoff</h1>
        \\      <p>Bundle <code class="inline">
    );
    try w.writeAll(escaped_name);
    try w.writeAll(
        \\</code> is ready. Import it from another machine or inspect the raw JSON.</p>
        \\      <div class="row">
        \\        <a class="button" href="
    );
    try w.writeAll(escaped_url);
    try w.writeAll(
        \\">Open Raw Bundle</a>
        \\        <a class="link" href="
    );
    try w.writeAll(escaped_url);
    try w.writeAll(
        \\">Copyable Import URL</a>
        \\      </div>
        \\      <p>CLI import command</p>
        \\      <pre>
    );
    try w.writeAll(escaped_command);
    try w.writeAll(
        \\</pre>
        \\      <p class="meta">Bundle preview</p>
        \\      <pre>
    );
    try w.writeAll(escaped_preview);
    try w.writeAll(
        \\</pre>
        \\    </div>
        \\  </div>
        \\</body>
        \\</html>
    );
    return out.toOwnedSlice();
}

/// HTML escape used by the daemon's handoff landing page. Delegates
/// to the shared parse_helpers.escapeXmlAttr helper which escapes
/// &, <, >, ", and ' -- the attribute-safe superset of escapeXml.
/// The daemon's inline HTML sometimes puts values inside attributes,
/// so the attribute variant is the right choice.
fn htmlEscapeAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return @import("core/parse_helpers.zig").escapeXmlAttr(allocator, input);
}

const handoffLandingHtml =
    \\<!doctype html>
    \\<html lang="en">
    \\<head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>zcode Share Daemon</title></head>
    \\<body style="font:15px/1.5 -apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;padding:32px;background:#f6f8fb;color:#11203a;">
    \\  <h1>zcode Share Daemon</h1>
    \\  <p>This daemon serves shared session bundles. Open a handoff URL from <code>zcode daemon handoff</code> to view or import a specific bundle.</p>
    \\</body>
    \\</html>
;

fn sharesDir(allocator: std.mem.Allocator, store: *session_store.Store) ![]u8 {
    const base = std.fs.path.dirname(store.sessions_dir) orelse return error.InvalidPath;
    return std.fs.path.join(allocator, &.{ base, "shares" });
}

fn statePath(allocator: std.mem.Allocator) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "daemon", "state.json" });
}

/// Task 20: the persisted server-session index lives next to the daemon state
/// file (`~/.zcode/daemon/server-sessions.json`).
fn serverSessionIndexPath(allocator: std.mem.Allocator) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "daemon", "server-sessions.json" });
}

/// Persist a freshly created direct-connect session to the on-disk index so it
/// survives a daemon restart. Best-effort: a persistence failure must not abort
/// session creation (the in-memory registry is still authoritative for the live
/// daemon). Returns true on success.
fn persistSessionToIndex(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    work_dir: []const u8,
    skip_permissions: bool,
) bool {
    const path = serverSessionIndexPath(allocator) catch return false;
    defer allocator.free(path);
    var index = session_index.load(allocator, path) catch return false;
    defer index.deinit();
    const now_ms = clock.nowMillis();
    const permission_mode: []const u8 = if (skip_permissions) "bypassPermissions" else "default";
    index.upsert(session_id, "", work_dir, permission_mode, now_ms, now_ms, .running) catch return false;
    session_index.save(allocator, path, &index) catch return false;
    return true;
}

/// Task 20: on daemon start, mark any session that the previous instance left
/// in a live state (running/starting) as detached, since its WebSocket no
/// longer exists. Best-effort; a missing or unreadable index is a no-op.
fn reconcileSessionIndexOnStart(allocator: std.mem.Allocator) void {
    const path = serverSessionIndexPath(allocator) catch return;
    defer allocator.free(path);
    var index = session_index.load(allocator, path) catch return;
    defer index.deinit();
    var changed = false;
    const now_ms = clock.nowMillis();
    for (index.entries.items) |*entry| {
        if (entry.state == .running or entry.state == .starting or entry.state == .stopping) {
            entry.state = .detached;
            entry.last_active_ts = now_ms;
            changed = true;
        }
    }
    if (changed) session_index.save(allocator, path, &index) catch {};
}

/// Task 20: true when creating one more session would exceed the configured
/// `max_sessions`. Reads the on-disk index so the count survives a restart.
fn sessionIndexAtCapacity(allocator: std.mem.Allocator) bool {
    if (server_config.max_sessions == 0) return false;
    const path = serverSessionIndexPath(allocator) catch return false;
    defer allocator.free(path);
    var index = session_index.load(allocator, path) catch return false;
    defer index.deinit();
    return session_index.atCapacity(&index, server_config.max_sessions);
}

fn writeState(allocator: std.mem.Allocator, state: State) !void {
    return writeStateFields(allocator, state.pid, state.port, state.token, state.started_ts);
}

fn writeStateFields(
    allocator: std.mem.Allocator,
    pid: i32,
    port: u16,
    token: []const u8,
    started_ts: i64,
) !void {
    const path = try statePath(allocator);
    defer allocator.free(path);
    const parent = std.fs.path.dirname(path) orelse return error.InvalidPath;
    try paths.ensureDir(parent);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("{f}\n", .{std.json.fmt(.{
        .pid = pid,
        .port = port,
        .token = token,
        .started_ts = started_ts,
    }, .{})});

    // Atomic write so the parent's polling loop never reads a half-written
    // state file during a child restart.
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, clock.nowNanos() });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, out.items());
        file.sync(rt.io) catch {};
        file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch {};
    }
    try std.Io.Dir.renameAbsolute(tmp_path, path, rt.io);
}

fn loadState(allocator: std.mem.Allocator) !?State {
    const path = try statePath(allocator);
    defer allocator.free(path);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return null;

    const pid = getInteger(parsed.value.object, "pid") orelse return null;
    const port = getInteger(parsed.value.object, "port") orelse return null;
    const token = getString(parsed.value.object, "token") orelse return null;
    const started_ts = getInteger(parsed.value.object, "started_ts") orelse 0;

    return .{
        .pid = @intCast(pid),
        .port = @intCast(port),
        .token = try allocator.dupe(u8, token),
        .started_ts = started_ts,
    };
}

fn deleteState(allocator: std.mem.Allocator) !void {
    const path = try statePath(allocator);
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn randomHex(allocator: std.mem.Allocator, byte_len: usize) ![]u8 {
    const bytes = try allocator.alloc(u8, byte_len);
    defer allocator.free(bytes);
    // Daemon tokens and session ids are secrets: OS entropy, not the
    // process-seeded generator.
    rng.secureBytes(bytes);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    for (bytes) |byte| {
        try out.writer().print("{x:0>2}", .{byte});
    }
    return out.toOwnedSlice();
}

fn isPidRunning(pid: i32) bool {
    if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return false;
    return true;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn getInteger(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |n| n,
        else => null,
    };
}

/// Extract an `Authorization: Bearer <token>` header value, matching only on
/// header lines (not substring-anywhere). Previously used `indexOf` against the
/// whole request, which matched `X-Authorization:`, `X-My-Authorization:`, or
/// even bytes inside the body.
fn extractBearerToken(request: []const u8) ?[]const u8 {
    // Skip the request line.
    const first_eol = std.mem.indexOf(u8, request, "\r\n") orelse return null;
    var remaining = request[first_eol + 2 ..];
    while (remaining.len > 0) {
        const line_end = std.mem.indexOf(u8, remaining, "\r\n") orelse remaining.len;
        const line = remaining[0..line_end];
        if (line.len == 0) return null; // end of headers
        if (std.ascii.startsWithIgnoreCase(line, "Authorization:")) {
            const value = std.mem.trim(u8, line["Authorization:".len..], " \t");
            if (std.ascii.startsWithIgnoreCase(value, "Bearer ")) {
                return std.mem.trim(u8, value["Bearer ".len..], " \t");
            }
        }
        if (line_end == remaining.len) return null;
        remaining = remaining[line_end + 2 ..];
    }
    return null;
}

/// Constant-time comparison for bearer tokens: the SHA-256 digests of both
/// sides are compared with `timing_safe.eql`, so neither the first differing
/// byte nor the length shows in the timing.
fn constantTimeTokenEquals(a: []const u8, b: []const u8) bool {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var da: [Sha256.digest_length]u8 = undefined;
    var db: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(a, &da, .{});
    Sha256.hash(b, &db, .{});
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, da, db);
}

fn reasonPhrase(status_code: u16) []const u8 {
    return switch (status_code) {
        200 => "OK",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        413 => "Content Too Large",
        421 => "Misdirected Request",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        else => "Unknown",
    };
}

fn redactTokenForStatus(token: []const u8) []const u8 {
    if (token.len <= 8) return "<redacted>";
    return token[0..8];
}

fn realPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(rt.io, path, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

/// Resolve symlinks on `candidate` and, when the resolved absolute path is a
/// child of `root` (also resolved), return that resolved path owned by the
/// caller. Returns null on any realpath error so a missing file fails closed
/// rather than opening the symlink escape. Root's trailing separator is
/// normalized so `/a/b` does not accidentally match `/a/bar/x`.
///
/// This function used to `dupe` both paths and compare the copies, i.e.
/// perform no resolution at all despite its own doc comment -- so the guard
/// the share handler relied on was decorative and a planted symlink walked
/// straight past on the FIRST request, no race required. Anything that could
/// write into `~/.zcode/shares` (the agent itself under a prompt injection,
/// an imported session bundle) could point `share.json` at `~/.ssh/id_rsa`
/// and have the daemon serve it.
///
/// It RETURNS the resolved path (rather than just a bool) because the caller
/// must read the very path this validated. Returning only "yes/no" leaves the
/// caller re-resolving the unresolved `share_path` at open time, so validation
/// and open refer to two different name lookups and an attacker who can swap
/// the entry in between still wins. See `openShareNoFollow`.
fn resolveWithin(allocator: std.mem.Allocator, candidate: []const u8, root: []const u8) ?[]u8 {
    const cand_real = realPathAlloc(allocator, candidate) catch return null;
    const root_real = realPathAlloc(allocator, root) catch {
        allocator.free(cand_real);
        return null;
    };
    defer allocator.free(root_real);
    // Normalize a trailing separator on the root so "/a/b/" and "/a/b"
    // behave alike and neither matches "/a/bar/x".
    const root_trimmed = std.mem.trimEnd(u8, root_real, std.fs.path.sep_str);
    const ok = root_trimmed.len > 0 and
        std.mem.startsWith(u8, cand_real, root_trimmed) and
        cand_real.len > root_trimmed.len and
        cand_real[root_trimmed.len] == std.fs.path.sep;
    if (!ok) {
        allocator.free(cand_real);
        return null;
    }
    return cand_real;
}

/// Boolean face of `resolveWithin`, kept as the single containment predicate
/// so no second copy of the prefix arithmetic can drift from it.
fn resolvedPathWithin(allocator: std.mem.Allocator, candidate: []const u8, root: []const u8) bool {
    const p = resolveWithin(allocator, candidate, root) orelse return false;
    allocator.free(p);
    return true;
}

/// Read an already-resolved share path without ever following a symlink, and
/// only when it is a regular file.
///
/// `resolveWithin` proves a path was inside the shares directory AT THAT
/// INSTANT. Handing that verdict to `readFileAlloc(share_path)` re-walks the
/// *unresolved* name, so between the two lookups anything that can write into
/// `~/.zcode/shares` can replace `demo.json` with a symlink to `~/.ssh/id_rsa`
/// and the daemon serves the secret -- the classic TOCTOU that makes a
/// containment check decorative. Two things close it:
///
///   * we open `resolved` (the realpath output, which by construction contains
///     no symlink components) rather than the caller's name, and
///   * `O_NOFOLLOW` makes the open FAIL if the final component became a
///     symlink after the resolve, instead of silently following it.
///
/// `O_NONBLOCK` + the `.file` kind check are for the other entry types an
/// attacker can plant: opening a FIFO read-only blocks until a writer appears,
/// which would wedge the connection worker forever, and a directory produced
/// an opaque EISDIR from inside the reader.
///
/// Reads use pread (`FileReader`), which is unaffected by `O_NONBLOCK` on a
/// regular file, so the flag costs nothing once the kind check has passed.
fn openShareNoFollow(allocator: std.mem.Allocator, resolved: []const u8, limit: usize) ![]u8 {
    const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true };
    const fd = try std_io.openFlagsAlloc(allocator, resolved, flags, 0);
    const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(rt.io);

    const st = try file.stat(rt.io);
    // Directories, FIFOs, devices and sockets are not shares.
    if (st.kind != .file) return error.NotAShareFile;
    if (st.size > limit) return error.StreamTooLong;

    const size: usize = @intCast(st.size);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);
    var reader = std_io.fileReader(file);
    var got: usize = 0;
    // The reader can short-read; loop until EOF or full. It tracks the
    // offset across calls (a fresh pread at 0 would spin forever -- see
    // CLAUDE.md's 0.16 gotchas).
    while (got < buf.len) {
        const n = try reader.read(buf[got..]);
        if (n == 0) break;
        got += n;
    }
    if (got == buf.len) return buf;
    return allocator.realloc(buf, got);
}

const testing = std.testing;
const test_helpers = @import("core/test_helpers.zig");

test "peerAddress reports the real peer, not the hardcoded 0.0.0.0" {
    // Regression: `clientWorker` built the per-IP bucket key from a literal
    // 0.0.0.0, so every client shared one bucket and the "per IP" half of
    // the limiter was indistinguishable from the global one. The key must
    // come from the kernel.
    rt.installForTest();

    const listen_addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    var server = listen_addr.listen(rt.io, .{ .reuse_address = true }) catch return;
    defer server.deinit(rt.io);

    var addr_buf: std.posix.sockaddr.storage = undefined;
    var addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    if (std.c.getsockname(server.socket.handle, @ptrCast(&addr_buf), &addr_len) != 0) return;
    const sin: *const std.posix.sockaddr.in = @ptrCast(@alignCast(&addr_buf));
    const bound_port: u16 = std.mem.bigToNative(u16, sin.port);

    const connect_addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = bound_port } };
    var client = connect_addr.connect(rt.io, .{ .mode = .stream }) catch return;
    defer client.close(rt.io);

    const accepted = try server.accept(rt.io);
    defer accepted.close(rt.io);

    const peer = peerAddress(accepted.socket.handle) orelse return error.TestFailed;
    var peer_buf: [64]u8 = undefined;
    const key = formatPeerKey(peer, &peer_buf);
    try testing.expectEqualStrings("127.0.0.1", key);
    // The old constant produced this for every client on earth.
    try testing.expect(!std.mem.eql(u8, "0.0.0.0", key));
}

test "the per-IP limiter keeps distinct peers in distinct buckets" {
    // The companion to the test above: with a constant key this assertion
    // held trivially for one bucket and the second peer inherited the
    // first's drained tokens.
    var limiter = rate_limit.RateLimiterMap.init(testing.allocator, 2.0, 0.0, 8);
    defer limiter.deinit();

    try testing.expect(limiter.tryAcquire("10.0.0.1"));
    try testing.expect(limiter.tryAcquire("10.0.0.1"));
    // First peer is drained...
    try testing.expect(!limiter.tryAcquire("10.0.0.1"));
    // ...and must not have spent the second peer's budget.
    try testing.expect(limiter.tryAcquire("10.0.0.2"));
}

test "resolvedPathWithin rejects a symlink that escapes the shares dir" {
    // Regression: the containment check duped both paths and compared the
    // copies, resolving nothing. A symlink planted in the shares dir was
    // therefore served on the FIRST request -- no race needed.
    rt.installForTest();
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "good.json", .data = "{}" });
    const good = try std.fs.path.join(allocator, &.{ root, "good.json" });
    defer allocator.free(good);
    try testing.expect(resolvedPathWithin(allocator, good, root));

    // A missing file fails closed.
    const missing = try std.fs.path.join(allocator, &.{ root, "nope.json" });
    defer allocator.free(missing);
    try testing.expect(!resolvedPathWithin(allocator, missing, root));

    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    const outside_dir = try test_helpers.tmpDirCwd(allocator, &outside);
    defer allocator.free(outside_dir);
    try outside.dir.writeFile(rt.io, .{ .sub_path = "secret", .data = "id_rsa" });
    const secret = try std.fs.path.join(allocator, &.{ outside_dir, "secret" });
    defer allocator.free(secret);

    tmp.dir.symLink(rt.io, secret, "escape.json", .{}) catch |err| switch (err) {
        // A filesystem without symlinks cannot host the attack either.
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return,
        else => return err,
    };
    const escape = try std.fs.path.join(allocator, &.{ root, "escape.json" });
    defer allocator.free(escape);
    try testing.expect(!resolvedPathWithin(allocator, escape, root));
}

test "openShareNoFollow refuses symlinks and non-files, reads real shares" {
    rt.installForTest();
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "good.json", .data = "{\"ok\":true}" });
    const good = try std.fs.path.join(allocator, &.{ root, "good.json" });
    defer allocator.free(good);

    // The happy path still returns the exact bytes readFileAlloc used to.
    const body = try openShareNoFollow(allocator, good, 8 * 1024 * 1024);
    defer allocator.free(body);
    try testing.expectEqualStrings("{\"ok\":true}", body);

    // Oversized shares are rejected before the allocation, not after.
    try testing.expectError(error.StreamTooLong, openShareNoFollow(allocator, good, 4));

    // A zero-byte share is a real (if useless) file, not an error: the
    // alloc(0) / no-read / realloc-to-0 path must not trip the allocator.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "empty.json", .data = "" });
    const empty = try std.fs.path.join(allocator, &.{ root, "empty.json" });
    defer allocator.free(empty);
    const empty_body = try openShareNoFollow(allocator, empty, 8 * 1024 * 1024);
    defer allocator.free(empty_body);
    try testing.expectEqual(@as(usize, 0), empty_body.len);

    // A directory inside the shares dir passes `resolveWithin` (it really is
    // contained) but is not a share; without the kind check the read would
    // surface an opaque EISDIR from deep inside the reader.
    try tmp.dir.createDirPath(rt.io, "adir");
    const dir_path = try std.fs.path.join(allocator, &.{ root, "adir" });
    defer allocator.free(dir_path);
    try testing.expectError(error.NotAShareFile, openShareNoFollow(allocator, dir_path, 8 * 1024 * 1024));

    // The TOCTOU case: the name resolved fine a moment ago, and only then
    // was it swapped for a symlink pointing outside. O_NOFOLLOW must fail
    // the open rather than serve the target.
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    const outside_dir = try test_helpers.tmpDirCwd(allocator, &outside);
    defer allocator.free(outside_dir);
    try outside.dir.writeFile(rt.io, .{ .sub_path = "secret", .data = "id_rsa" });
    const secret = try std.fs.path.join(allocator, &.{ outside_dir, "secret" });
    defer allocator.free(secret);

    tmp.dir.symLink(rt.io, secret, "swapped.json", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return,
        else => return err,
    };
    const swapped = try std.fs.path.join(allocator, &.{ root, "swapped.json" });
    defer allocator.free(swapped);
    // Note the argument: this is the *pre-resolution* name, i.e. exactly
    // what the old code passed to readFileAlloc after the check had passed
    // on a then-regular file. It must not resolve through the symlink.
    try testing.expectError(error.SymLinkLoop, openShareNoFollow(allocator, swapped, 8 * 1024 * 1024));
}

test "requestTarget parses target" {
    const target = requestTarget("GET /share/demo.json?token=abc HTTP/1.1\r\nHost: localhost\r\n\r\n") orelse return error.TestFailed;
    try testing.expectEqualStrings("/share/demo.json?token=abc", target);
}

test "reasonPhrase maps common status codes" {
    try testing.expectEqualStrings("OK", reasonPhrase(200));
    try testing.expectEqualStrings("Bad Request", reasonPhrase(400));
    try testing.expectEqualStrings("Forbidden", reasonPhrase(403));
    try testing.expectEqualStrings("Not Found", reasonPhrase(404));
    try testing.expectEqualStrings("Too Many Requests", reasonPhrase(429));
}

test "extractBearerToken parses authorization header" {
    const request = "GET /share/demo HTTP/1.1\r\nHost: 127.0.0.1:8766\r\nAuthorization: Bearer my-secret-token\r\n\r\n";
    const token = extractBearerToken(request) orelse return error.TestFailed;
    try testing.expectEqualStrings("my-secret-token", token);
}

test "extractBearerToken returns null when missing" {
    const request = "GET /share/demo HTTP/1.1\r\nHost: 127.0.0.1:8766\r\n\r\n";
    try testing.expect(extractBearerToken(request) == null);
}

test "parseDaemonRole accepts known roles and rejects unknown values" {
    try testing.expectEqual(rbac.Role.viewer, parseDaemonRole("viewer").?);
    try testing.expectEqual(rbac.Role.auditor, parseDaemonRole("AUDITOR").?);
    try testing.expectEqual(rbac.Role.none, parseDaemonRole("none").?);
    try testing.expect(parseDaemonRole("superuser") == null);
    try testing.expect(parseDaemonRole("   ") == null);
}

test "requestMethod parses method token" {
    try testing.expectEqualStrings("POST", requestMethod("POST /sessions HTTP/1.1\r\n\r\n").?);
    try testing.expectEqualStrings("GET", requestMethod("GET / HTTP/1.1\r\n\r\n").?);
}

test "parseContentLength reads header value" {
    const req = "POST /sessions HTTP/1.1\r\nHost: x\r\nContent-Length: 42\r\n\r\n";
    try testing.expectEqual(@as(usize, 42), parseContentLength(req).?);
    try testing.expect(parseContentLength("GET / HTTP/1.1\r\nHost: x\r\n\r\n") == null);
}

test "requestBody returns bytes past the header terminator" {
    const req = "POST /sessions HTTP/1.1\r\nContent-Length: 7\r\n\r\n{\"a\":1}";
    try testing.expectEqualStrings("{\"a\":1}", requestBody(req));
    try testing.expectEqualStrings("", requestBody("GET / HTTP/1.1\r\nHost: x\r\n\r\n"));
}

test "sessionIdFromStreamTarget extracts id and rejects traversal" {
    try testing.expectEqualStrings("dc-abc", sessionIdFromStreamTarget("/sessions/dc-abc/stream").?);
    try testing.expectEqualStrings("dc-abc", sessionIdFromStreamTarget("/sessions/dc-abc/stream?token=x").?);
    try testing.expect(sessionIdFromStreamTarget("/sessions//stream") == null);
    try testing.expect(sessionIdFromStreamTarget("/sessions/a/b/stream") == null);
    try testing.expect(sessionIdFromStreamTarget("/sessions/dc-abc") == null);
    try testing.expect(sessionIdFromStreamTarget("/other/dc-abc/stream") == null);
}

test "buildSessionResponseBody contains the direct-connect contract" {
    const allocator = testing.allocator;
    const body = try buildSessionResponseBody(allocator, "dc-123", "/work/dir", 9123);
    defer allocator.free(body);

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    const obj = parsed.value.object;
    try testing.expectEqualStrings("dc-123", obj.get("session_id").?.string);
    try testing.expectEqualStrings("/work/dir", obj.get("work_dir").?.string);
    try testing.expectEqualStrings("ws://127.0.0.1:9123/sessions/dc-123/stream", obj.get("ws_url").?.string);
}

test "bodySkipsPermissions reads the flag" {
    const allocator = testing.allocator;
    try testing.expect(bodySkipsPermissions(allocator, "{\"dangerously_skip_permissions\":true}"));
    try testing.expect(!bodySkipsPermissions(allocator, "{\"dangerously_skip_permissions\":false}"));
    try testing.expect(!bodySkipsPermissions(allocator, "{}"));
    try testing.expect(!bodySkipsPermissions(allocator, ""));
}

// --- NET-07 / NET-15 / NET-16 / NET-17 regression tests -------------------

const test_master_token = "0123456789abcdef0123456789abcdef"; // sast: allow - test fixture, not a real credential

/// A loopback listener plus a helper that runs one request through
/// `clientWorker` and returns the raw reply. The client half-closes after
/// writing so the worker's read ends at EOF, independent of how
/// `std_io.streamRead` treats a short read.
const TestDaemon = struct {
    server: std.Io.net.Server,
    port: u16,
    shares_dir: []const u8 = "",
    role: rbac.Role = .owner,

    fn init() !TestDaemon {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
        var server = try addr.listen(rt.io, .{ .reuse_address = true });
        errdefer server.deinit(rt.io);
        return .{ .server = server, .port = boundPort(server.socket.handle) orelse return error.TestUnexpectedResult };
    }

    fn deinit(self: *TestDaemon) void {
        self.server.deinit(rt.io);
    }

    fn exchange(self: *TestDaemon, allocator: std.mem.Allocator, request: []const u8) ![]u8 {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port } };
        const client = try addr.connect(rt.io, .{ .mode = .stream });
        defer client.close(rt.io);
        // No half-close: the worker reads the request head as a real client
        // sends it, with the connection left open.
        try std_io.streamWriteAll(client, request);

        const accepted = try self.server.accept(rt.io);
        const ctx = try allocator.create(ClientContext);
        ctx.* = .{
            .allocator = allocator,
            .stream = accepted,
            .shares_dir = self.shares_dir,
            .token = test_master_token,
            .principal_role = self.role,
            .bound_port = self.port,
        };
        _ = active_connections.fetchAdd(1, .acq_rel);
        clientWorker(ctx);

        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = std.c.read(client.socket.handle, &buf, buf.len);
            if (n <= 0) break;
            try out.appendSlice(buf[0..@intCast(n)]);
        }
        return out.toOwnedSlice();
    }

    fn get(self: *TestDaemon, allocator: std.mem.Allocator, path: []const u8, extra_headers: []const u8) ![]u8 {
        const req = try std.fmt.allocPrint(allocator, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n{s}\r\n", .{ path, self.port, extra_headers });
        defer allocator.free(req);
        return self.exchange(allocator, req);
    }
};

fn expectStatus(reply: []const u8, code: []const u8) !void {
    const prefix = "HTTP/1.1 ";
    if (!std.mem.startsWith(u8, reply, prefix) or !std.mem.startsWith(u8, reply[prefix.len..], code)) {
        std.debug.print("unexpected reply (wanted {s}): {s}\n", .{ code, reply[0..@min(reply.len, 200)] });
        return error.TestUnexpectedResult;
    }
}

test "handoff tokens open one bundle, expire, and cannot be forged" {
    var buf: [handoff_token_max_len]u8 = undefined;
    const now: i64 = 1_800_000_000;
    const tok = mintHandoffToken(&buf, test_master_token, "a-share.json", now + handoff_token_ttl_seconds);
    try testing.expect(std.mem.startsWith(u8, tok, "zh1."));
    // The daemon token is not in it.
    try testing.expect(std.mem.indexOf(u8, tok, test_master_token) == null);

    try testing.expect(verifyHandoffToken(tok, test_master_token, "a-share.json", now));
    try testing.expect(verifyHandoffToken(tok, test_master_token, "a-share.json", now + handoff_token_ttl_seconds));
    // Another bundle, after expiry, under another daemon token: refused.
    try testing.expect(!verifyHandoffToken(tok, test_master_token, "b-share.json", now));
    try testing.expect(!verifyHandoffToken(tok, test_master_token, "a-share.json", now + handoff_token_ttl_seconds + 1));
    try testing.expect(!verifyHandoffToken(tok, "fedcba9876543210fedcba9876543210", "a-share.json", now));
    // A token minted to live for a year is not a handoff link.
    var long_buf: [handoff_token_max_len]u8 = undefined;
    const long = mintHandoffToken(&long_buf, test_master_token, "a-share.json", now + 365 * 86_400);
    try testing.expect(!verifyHandoffToken(long, test_master_token, "a-share.json", now));
    // Tampering with the expiry or the MAC breaks it.
    var tampered: [handoff_token_max_len]u8 = undefined;
    @memcpy(tampered[0..tok.len], tok);
    tampered[tok.len - 1] = if (tok[tok.len - 1] == '0') '1' else '0';
    try testing.expect(!verifyHandoffToken(tampered[0..tok.len], test_master_token, "a-share.json", now));
    for ([_][]const u8{ "", "zh1.", "zh1..", "zh1.x.00", "zh1.1800000900.zz", test_master_token }) |junk| {
        try testing.expect(!verifyHandoffToken(junk, test_master_token, "a-share.json", now));
    }
    // An empty or short daemon token never validates anything.
    try testing.expect(!verifyHandoffToken(tok, "", "a-share.json", now));
}

test "the daemon token is accepted only as a header, never in a query string" {
    const now: i64 = 1_800_000_000;
    const header_req = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1:1\r\nAuthorization: Bearer " ++ test_master_token ++ "\r\n\r\n";
    try testing.expect(classifyCredential(header_req, test_master_token, now) == .master);
    const query_req = "GET /share/a.json?token=" ++ test_master_token ++ " HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n";
    try testing.expect(classifyCredential(query_req, test_master_token, now) == .none);
    // An empty daemon token is never matched by an empty credential.
    try testing.expect(classifyCredential("GET /metrics HTTP/1.1\r\nAuthorization: Bearer \r\n\r\n", "", now) == .none);

    var buf: [handoff_token_max_len]u8 = undefined;
    const tok = mintHandoffToken(&buf, test_master_token, "a.json", now + 60);
    const share_req = try std.fmt.allocPrint(testing.allocator, "GET /view/a.json?token={s} HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n", .{tok});
    defer testing.allocator.free(share_req);
    const cred = classifyCredential(share_req, test_master_token, now);
    try testing.expect(cred == .handoff);
    try testing.expectEqualStrings("a.json", cred.handoff.file_name);
    // The same token on another route is nothing.
    const metrics_req = try std.fmt.allocPrint(testing.allocator, "GET /metrics?token={s} HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n", .{tok});
    defer testing.allocator.free(metrics_req);
    try testing.expect(classifyCredential(metrics_req, test_master_token, now) == .none);
}

test "Host and Origin must be this daemon's loopback origin (DNS rebinding)" {
    try testing.expect(isLoopbackAuthority("127.0.0.1:8123", 8123));
    try testing.expect(isLoopbackAuthority("LOCALHOST:8123", 8123));
    try testing.expect(isLoopbackAuthority("[::1]:8123", 8123));
    try testing.expect(!isLoopbackAuthority("127.0.0.1:8124", 8123));
    try testing.expect(!isLoopbackAuthority("127.0.0.1", 8123));
    try testing.expect(!isLoopbackAuthority("attacker.example:8123", 8123));
    try testing.expect(!isLoopbackAuthority("127.0.0.1.attacker.example:8123", 8123));
    try testing.expect(!isLoopbackAuthority("localhost.:8123", 8123));
    try testing.expect(!hostAllowed("GET / HTTP/1.1\r\n\r\n", 8123));
    try testing.expect(hostAllowed("GET / HTTP/1.1\r\nhost: 127.0.0.1:8123\r\n\r\n", 8123));
    try testing.expect(!hostAllowed("GET / HTTP/1.1\r\nX-Host: 127.0.0.1:8123\r\n\r\n", 8123));
    try testing.expect(originAllowed("GET / HTTP/1.1\r\nHost: 127.0.0.1:8123\r\n\r\n", 8123));
    try testing.expect(originAllowed("GET / HTTP/1.1\r\nOrigin: http://localhost:8123\r\n\r\n", 8123));
    try testing.expect(!originAllowed("GET / HTTP/1.1\r\nOrigin: https://evil.example\r\n\r\n", 8123));
    try testing.expect(!originAllowed("GET / HTTP/1.1\r\nOrigin: null\r\n\r\n", 8123));
    try testing.expect(!originAllowed("GET / HTTP/1.1\r\nOrigin: http://127.0.0.1:9999\r\n\r\n", 8123));

    rt.installForTest();
    const allocator = testing.allocator;
    initLimiters(allocator);
    defer deinitLimiters();
    var d = try TestDaemon.init();
    defer d.deinit();

    const rebound = try std.fmt.allocPrint(allocator, "GET /status HTTP/1.1\r\nHost: attacker.example:{d}\r\n\r\n", .{d.port});
    defer allocator.free(rebound);
    const r1 = try d.exchange(allocator, rebound);
    defer allocator.free(r1);
    try expectStatus(r1, "421");

    const r2 = try d.get(allocator, "/status", "Origin: https://evil.example\r\n");
    defer allocator.free(r2);
    try expectStatus(r2, "403");

    const r3 = try d.get(allocator, "/status", "");
    defer allocator.free(r3);
    try expectStatus(r3, "200");
}

test "unauthenticated traffic cannot rate-limit the token holder" {
    // NET-17: 40 unauthenticated /status requests drained the one bucket
    // every request shared, and the next request with the valid bearer got
    // 429 too.
    rt.installForTest();
    const allocator = testing.allocator;
    initLimiters(allocator);
    defer deinitLimiters();
    var d = try TestDaemon.init();
    defer d.deinit();

    var limited: usize = 0;
    for (0..40) |_| {
        const r = try d.get(allocator, "/status", "");
        defer allocator.free(r);
        if (std.mem.startsWith(u8, r, "HTTP/1.1 429")) limited += 1;
    }
    try testing.expect(limited > 0);

    const authed = try d.get(allocator, "/metrics", "Authorization: Bearer " ++ test_master_token ++ "\r\n");
    defer allocator.free(authed);
    try expectStatus(authed, "200");

    // A wrong token is unauthenticated, so it is still limited.
    const wrong = try d.get(allocator, "/metrics", "Authorization: Bearer ffffffffffffffffffffffffffffffff\r\n");
    defer allocator.free(wrong);
    try expectStatus(wrong, "429");
}

test "the daemon token in a URL is refused on every route" {
    rt.installForTest();
    const allocator = testing.allocator;
    initLimiters(allocator);
    defer deinitLimiters();
    var d = try TestDaemon.init();
    defer d.deinit();

    const r1 = try d.get(allocator, "/metrics?token=" ++ test_master_token, "");
    defer allocator.free(r1);
    try expectStatus(r1, "403");
    const r2 = try d.get(allocator, "/share/x.json?token=" ++ test_master_token, "");
    defer allocator.free(r2);
    try expectStatus(r2, "403");
}

test "a handoff link serves its bundle and its page never carries the daemon token" {
    rt.installForTest();
    const allocator = testing.allocator;
    initLimiters(allocator);
    defer deinitLimiters();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const shares = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(shares);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "b1-share.json", .data = "{\"session\":\"s\"}" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "b2-share.json", .data = "{\"session\":\"other\"}" });

    var d = try TestDaemon.init();
    defer d.deinit();
    d.shares_dir = shares;

    var buf: [handoff_token_max_len]u8 = undefined;
    const tok = mintHandoffToken(&buf, test_master_token, "b1-share.json", clock.nowSeconds() + handoff_token_ttl_seconds);

    const view_path = try std.fmt.allocPrint(allocator, "/view/b1-share.json?token={s}", .{tok});
    defer allocator.free(view_path);
    const view = try d.get(allocator, view_path, "");
    defer allocator.free(view);
    try expectStatus(view, "200");
    try testing.expect(std.mem.indexOf(u8, view, test_master_token) == null);
    try testing.expect(std.mem.indexOf(u8, view, tok) != null);

    const share_path = try std.fmt.allocPrint(allocator, "/share/b1-share.json?token={s}", .{tok});
    defer allocator.free(share_path);
    const share = try d.get(allocator, share_path, "");
    defer allocator.free(share);
    try expectStatus(share, "200");
    try testing.expect(std.mem.endsWith(u8, share, "{\"session\":\"s\"}"));

    // The same token does not open the other bundle.
    const other_path = try std.fmt.allocPrint(allocator, "/share/b2-share.json?token={s}", .{tok});
    defer allocator.free(other_path);
    const other = try d.get(allocator, other_path, "");
    defer allocator.free(other);
    try expectStatus(other, "403");

    // The daemon token as a header still opens any bundle, and the page it
    // renders links with a fresh handoff token rather than echoing it.
    const by_header = try d.get(allocator, "/view/b2-share.json", "Authorization: Bearer " ++ test_master_token ++ "\r\n");
    defer allocator.free(by_header);
    try expectStatus(by_header, "200");
    try testing.expect(std.mem.indexOf(u8, by_header, test_master_token) == null);
    try testing.expect(std.mem.indexOf(u8, by_header, "token=zh1.") != null);
}

test "POST /sessions needs editor, and skipping permissions needs owner" {
    // NET-15: a viewer could register a session at cwd "/" with permission
    // prompts bypassed.
    rt.installForTest();
    // The session registry is process-global and lives for the daemon's
    // lifetime, so this test allocates from an allocator that does not
    // report it as a leak.
    const allocator = std.heap.page_allocator;
    const env = @import("core/env.zig");
    defer env.clearOverrides();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(home);
    try tmp.dir.createDirPath(rt.io, ".zcode");
    try env.setOverride("HOME", home);

    initLimiters(allocator);
    defer deinitLimiters();
    var d = try TestDaemon.init();
    defer d.deinit();

    const post = struct {
        fn send(dd: *TestDaemon, alloc: std.mem.Allocator, body: []const u8) ![]u8 {
            const req = try std.fmt.allocPrint(alloc, "POST /sessions HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer " ++ test_master_token ++ "\r\nContent-Length: {d}\r\n\r\n{s}", .{ dd.port, body.len, body });
            defer alloc.free(req);
            return dd.exchange(alloc, req);
        }
    };
    const bypass = "{\"cwd\":\"/\",\"dangerously_skip_permissions\":true}";
    const plain = "{\"cwd\":\"/\"}";

    d.role = .viewer;
    const as_viewer = try post.send(&d, allocator, plain);
    try expectStatus(as_viewer, "403");

    d.role = .editor;
    const editor_bypass = try post.send(&d, allocator, bypass);
    try expectStatus(editor_bypass, "403");
    try testing.expect(std.mem.indexOf(u8, editor_bypass, "owner role") != null);
    const editor_plain = try post.send(&d, allocator, plain);
    try expectStatus(editor_plain, "200");

    d.role = .owner;
    const owner_bypass = try post.send(&d, allocator, bypass);
    try expectStatus(owner_bypass, "200");
}

test "an unknown ZCODE_DAEMON_ROLE or a short token stops serve before it binds" {
    rt.installForTest();
    const allocator = testing.allocator;
    const env = @import("core/env.zig");
    defer env.clearOverrides();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    const sessions = try std.fs.path.join(allocator, &.{ root, "sessions" });
    defer allocator.free(sessions);
    var store = try session_store.Store.init(allocator, sessions, false);
    defer store.deinit();

    try testing.expectError(error.DaemonTokenTooShort, serve(allocator, &store, 0, ""));
    try testing.expectError(error.DaemonTokenTooShort, serve(allocator, &store, 0, "abc"));

    try env.setOverride("ZCODE_DAEMON_ROLE", "veiwer");
    try testing.expectError(error.InvalidDaemonRole, daemonRoleFromEnvironment());
    try testing.expectError(error.InvalidDaemonRole, serve(allocator, &store, 0, test_master_token));
    try env.setOverride("ZCODE_DAEMON_ROLE", "viewer");
    try testing.expectEqual(rbac.Role.viewer, try daemonRoleFromEnvironment());
    try env.setOverride("ZCODE_DAEMON_ROLE", "");
    try testing.expectEqual(rbac.Role.owner, try daemonRoleFromEnvironment());
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "the daemon child inherits the environment, not just the token" {
    // NET-07: the child got an environment holding only ZCODE_DAEMON_TOKEN,
    // so it had no HOME (and ran from /tmp/.zcode) and never saw
    // ZCODE_DAEMON_ROLE.
    const allocator = testing.allocator;
    const had_role = @import("core/env.zig").getenv("ZCODE_DAEMON_ROLE") != null;
    if (had_role) return error.SkipZigTest;
    _ = setenv("ZCODE_DAEMON_ROLE", "viewer", 1);
    defer _ = unsetenv("ZCODE_DAEMON_ROLE");

    var env_map = try buildChildEnv(allocator, test_master_token);
    defer env_map.deinit();
    try testing.expectEqualStrings(test_master_token, env_map.get("ZCODE_DAEMON_TOKEN").?);
    try testing.expectEqualStrings("viewer", env_map.get("ZCODE_DAEMON_ROLE").?);
    if (@import("core/env.zig").getenv("HOME")) |home| {
        if (@import("core/env.zig").getOverride("HOME") == null) try testing.expectEqualStrings(home, env_map.get("HOME").?);
    }
    try testing.expect(env_map.count() > 1);
}

test "readiness means /status answers, not that a file appeared" {
    rt.installForTest();
    const allocator = testing.allocator;
    initLimiters(allocator);
    defer deinitLimiters();
    var d = try TestDaemon.init();
    defer d.deinit();

    const Server = struct {
        fn one(dd: *TestDaemon) void {
            const accepted = dd.server.accept(rt.io) catch return;
            const ctx = std.heap.page_allocator.create(ClientContext) catch return;
            ctx.* = .{
                .allocator = std.heap.page_allocator,
                .stream = accepted,
                .shares_dir = "",
                .token = test_master_token,
                .principal_role = .owner,
                .bound_port = dd.port,
            };
            _ = active_connections.fetchAdd(1, .acq_rel);
            clientWorker(ctx);
        }
    };
    const thread = try std.Thread.spawn(.{}, Server.one, .{&d});
    try testing.expect(probeStatus(d.port));
    thread.join();

    // Nothing listening: not ready.
    var closed = try TestDaemon.init();
    const dead_port = closed.port;
    closed.deinit();
    try testing.expect(!probeStatus(dead_port));
}

test "a request read stops at its deadline, not at the next byte" {
    rt.installForTest();
    var d = try TestDaemon.init();
    defer d.deinit();
    const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = d.port } };
    const client = try addr.connect(rt.io, .{ .mode = .stream });
    defer client.close(rt.io);
    // A client that connects and then says nothing (no half-close). The old
    // read had no deadline of its own: it waited for the next byte forever
    // unless the accept loop's per-recv timeout happened to be set.
    //
    // A client that sends half a request and then stalls is bounded the same
    // way once `std_io.streamRead` returns short reads (the transport fix);
    // until then the read after the first bytes waits for 1024 bytes or EOF,
    // with only the accept-time `SO_RCVTIMEO` behind it, so this test sends
    // nothing rather than hang on that.
    const accepted = try d.server.accept(rt.io);
    defer accepted.close(rt.io);

    const started = clock.monotonicNanos();
    const result = readRequest(testing.allocator, accepted, started + 300 * std.time.ns_per_ms);
    if (result) |bytes| {
        testing.allocator.free(bytes);
        return error.TestUnexpectedResult;
    } else |_| {}
    try testing.expect(clock.monotonicNanos() - started < 3 * std.time.ns_per_s);
}

test "fuzz the daemon's pre-auth request parsing" {
    // Everything here runs on bytes from an unauthenticated peer before any
    // credential is checked: it must never panic, and it must never grant a
    // credential the bytes do not carry.
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var fuzz_buf: [2048]u8 = undefined;
            const n = smith.slice(&fuzz_buf);
            const input = fuzz_buf[0..n];
            const now: i64 = 1_800_000_000;
            _ = requestTarget(input);
            _ = requestMethod(input);
            _ = requestBody(input);
            _ = parseContentLength(input);
            _ = headerValue(input, "Host");
            _ = hostAllowed(input, 8123);
            _ = originAllowed(input, 8123);
            if (requestTarget(input)) |target| {
                _ = sessionIdFromStreamTarget(target);
                _ = shareFileName(target);
            }
            _ = verifyHandoffToken(input, test_master_token, "a.json", now);
            switch (classifyCredential(input, test_master_token, now)) {
                .none => {},
                .master => try testing.expect(std.mem.indexOf(u8, input, test_master_token) != null),
                .handoff => |h| try testing.expect(verifyHandoffToken(h.token, test_master_token, h.file_name, now)),
            }
        }
    }.run, .{ .corpus = &.{
        "GET /status HTTP/1.1\r\nHost: 127.0.0.1:8123\r\n\r\n",
        "GET /share/a.json?token=zh1.1800000600.00 HTTP/1.1\r\nHost: localhost:8123\r\n\r\n",
        "POST /sessions HTTP/1.1\r\nHost: [::1]:8123\r\nContent-Length: 99999999999999999999\r\n\r\n{}",
        "GET /metrics HTTP/1.1\r\nAuthorization: Bearer " ++ test_master_token ++ "\r\nOrigin: null\r\n\r\n",
        "GET /sessions//stream?token= HTTP/1.1\r\n\r\n",
        "GET  HTTP/1.1\r\n",
        "\r\n\r\n",
        "",
    } });
}

test "a local share link becomes a bare URL plus a header credential for import" {
    const allocator = testing.allocator;
    const now: i64 = 1_800_000_000;
    {
        var fetch = (try localShareFetchFor(allocator, "http://127.0.0.1:8123/share/a.json?token=zh1.1.ab", 8123, test_master_token, now)).?;
        defer fetch.deinit(allocator);
        try testing.expectEqualStrings("http://127.0.0.1:8123/share/a.json", fetch.url);
        try testing.expectEqualStrings("zh1.1.ab", fetch.bearer);
    }
    {
        // No token in the link: mint a scoped one, never hand out the
        // daemon token.
        var fetch = (try localShareFetchFor(allocator, "http://localhost:8123/share/a.json", 8123, test_master_token, now)).?;
        defer fetch.deinit(allocator);
        try testing.expect(verifyHandoffToken(fetch.bearer, test_master_token, "a.json", now));
        try testing.expect(std.mem.indexOf(u8, fetch.bearer, test_master_token) == null);
    }
    // Anything that is not this daemon's share route is left alone.
    for ([_][]const u8{
        "https://127.0.0.1:8123/share/a.json",
        "http://127.0.0.1:9999/share/a.json",
        "http://evil.example:8123/share/a.json",
        "http://127.0.0.1:8123/metrics",
        "http://127.0.0.1:8123/share/",
        "/path/to/bundle.json",
    }) |url| {
        try testing.expect((try localShareFetchFor(allocator, url, 8123, test_master_token, now)) == null);
    }
}
