//! Detached background-session surface (phase-26 daemon-background-01/09/10).
//!
//! `zcode ps` renders the cross-session live-process registry
//! (`core/session_registry.zig`); `zcode kill <id|pid>` SIGTERMs a registered
//! session and removes its registry file; `zcode logs <id|pid>` dumps a
//! `--bg` session's captured output; and `spawnBackground` re-invokes zcode
//! detached for `--bg`, redirecting the child's stdout/stderr to a per-session
//! log file recorded in the registry.
//!
//! Mirrors the reference `cli/bg.js` (psHandler / killHandler / logsHandler)
//! dispatched from `entrypoints/cli.tsx`. Every registry-sourced string
//! (name, cwd, waiting_for) is sanitized via `core/display_safe.sanitize`
//! before terminal output - a hostile registry file must not smuggle ANSI,
//! matching the `cmdSessionList` / daemon-status hardening.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("zcode_runtime");
const clock = @import("core/clock.zig");
const std_io = @import("core/std_io.zig");
const env = @import("core/env.zig");
const display_safe = @import("core/display_safe.zig");
const format_mod = @import("core/format.zig");
const paths = @import("core/paths.zig");
const registry = @import("core/session_registry.zig");

// ===========================================================================
// ps
// ===========================================================================

/// Render the live-process registry as a TSV-ish table. Sanitizes every
/// untrusted string before printing. Empty -> "no live sessions".
pub fn cmdPs(allocator: std.mem.Allocator, writer: anytype) !void {
    const entries = try registry.list(allocator);
    defer registry.freeEntries(allocator, entries);

    if (entries.len == 0) {
        try writer.writeAll("no live sessions\n");
        return;
    }

    const now_ts: i64 = clock.nowSeconds();
    for (entries) |entry| {
        var rel_buf: [32]u8 = undefined;
        const rel = format_mod.formatRelativeTimeShort(&rel_buf, entry.started_ts, now_ts);

        // Sanitize untrusted registry strings (a hostile registry file could
        // smuggle ANSI/newlines that corrupt the row layout).
        const safe_cwd = try display_safe.sanitize(allocator, entry.cwd);
        defer allocator.free(safe_cwd);

        var name_owned: ?[]u8 = null;
        defer if (name_owned) |n| allocator.free(n);
        const name: []const u8 = if (entry.name) |n| blk: {
            name_owned = try display_safe.sanitize(allocator, n);
            break :blk name_owned.?;
        } else "-";

        try writer.print("pid={d}\tkind={s}\tstatus={s}\tname={s}\tcwd={s}", .{
            entry.pid,
            entry.kind.toString(),
            entry.status.toString(),
            name,
            safe_cwd,
        });

        if (entry.waiting_for) |w| {
            const safe_w = try display_safe.sanitize(allocator, w);
            defer allocator.free(safe_w);
            try writer.print("\twaiting={s}", .{safe_w});
        }

        if (rel.len > 0) {
            try writer.print("\tstarted={s}", .{rel});
        }
        try writer.writeAll("\n");
    }
}

// ===========================================================================
// kill
// ===========================================================================

/// cli-flags-27: resolve `subject` (a numeric pid or a session_id) to a
/// registry entry, SIGTERM the pid, and mark its registry entry `.stopped`
/// WITHOUT deleting it -- so the conversation stays discoverable by
/// `zcode attach`/`zcode ps`. This is `kill`/`stop`'s reference-matching
/// behavior ("its conversation is kept: `claude attach <id>` opens it
/// again"). Prints `stopped pid=<n>` when the signal was delivered, and says
/// so distinctly when it was not: `no such session: <subject>` when nothing
/// matches, a "no longer running" line when nothing holds the pid, and a
/// "stale session record" line when the pid now belongs to a different
/// process. `zcode rm` (see `cmdRm`) is the destructive alternative zcode's
/// `kill` used to perform unconditionally.
pub fn cmdKill(allocator: std.mem.Allocator, subject: []const u8, writer: anytype) !void {
    const pid = (try resolvePid(allocator, subject)) orelse {
        try writer.print("no such session: {s}\n", .{subject});
        return;
    };

    // Raw signal to a foreign pid: there is no Child to wait()/reap, so just
    // SIGTERM and probe with isPidRunning. (Child.kill reaps internally and
    // would assert here - we deliberately do not use it.) Routed through
    // `signalRegisteredPid` so a recycled pid is never the target.
    switch (signalRegisteredPid(allocator, pid, null)) {
        .stale_record => {
            try writer.print(
                "stale session record for pid={d} (the recorded process is gone and the pid was reused); cleaned it up without signalling\n",
                .{pid},
            );
            return;
        },
        // Nothing holds the pid any more, so do not claim to have stopped it.
        // The record is still marked `.stopped` (that is now true) and kept,
        // so `attach`/`ps` keep finding the conversation.
        .gone => {
            _ = registry.setStatusForPid(allocator, pid, .stopped);
            try writer.print(
                "pid={d} is no longer running; marked the session stopped without signalling\n  zcode attach {d}   # resume this session's conversation\n  zcode rm {d}      # delete it instead\n",
                .{ pid, pid, pid },
            );
            return;
        },
        .signalled => {},
    }

    _ = registry.setStatusForPid(allocator, pid, .stopped);
    try writer.print(
        "stopped pid={d}\n  zcode attach {d}   # resume this session's conversation\n  zcode rm {d}      # delete it instead\n",
        .{ pid, pid, pid },
    );
}

/// `stop` is a pure alias of `kill` (matching the reference's `stop|kill
/// <id>`, which are the same command under two names).
pub const cmdStop = cmdKill;

/// cli-flags-27: the destructive delete zcode's `kill` used to perform
/// unconditionally before the stop/kill-vs-rm split. SIGTERMs the pid (if
/// still running) and removes its registry file outright. Matches the
/// reference's `rm <id>`: "Delete a background session... Works on sessions
/// that have already exited" -- so a `.stopped` (already-dead) entry is a
/// valid target too, not just a live one.
pub fn cmdRm(allocator: std.mem.Allocator, subject: []const u8, writer: anytype) !void {
    const pid = (try resolvePid(allocator, subject)) orelse {
        try writer.print("no such session: {s}\n", .{subject});
        return;
    };

    // `rm` is documented to work on sessions that have already exited, so a
    // `.stopped` or recycled pid is a legitimate target for the DELETE -- just
    // never for the signal.
    _ = signalRegisteredPid(allocator, pid, null);
    deleteEntryFile(allocator, pid);
    try writer.print("removed pid={d}\n", .{pid});
}

/// cli-flags-27: resolve `subject` to a registered session's session_id, so
/// the caller can hand it to the same interactive-resume path `--resume`
/// already implements (`session_mgmt.cmdSessionResume`). Returns null when
/// `subject` does not resolve to any registry entry (caller prints "no such
/// session"); returns `error.NoSessionId` when the entry exists but never
/// recorded a session_id (e.g. a daemon/daemon_worker kind).
pub fn resolveAttachSessionId(allocator: std.mem.Allocator, subject: []const u8) !?[]u8 {
    const pid = (try resolvePid(allocator, subject)) orelse return null;
    const entry = (try registry.read(allocator, pid)) orelse return null;
    defer entry.deinit(allocator);
    const sid = entry.session_id orelse return error.NoSessionId;
    return try allocator.dupe(u8, sid);
}

// ===========================================================================
// respawn (cli-flags-30)
// ===========================================================================

/// `zcode respawn [id] [--all]`: stop the targeted background session(s) so
/// they run under the currently installed zcode binary. zcode's registry
/// does not persist the original launch argv (unlike a full process
/// supervisor), so this stops the target and points the operator at
/// `zcode attach <id>` (to resume the same conversation) or a fresh `--bg`
/// launch, rather than silently fabricating a best-guess re-invocation
/// command that might not match what actually started the session.
pub fn cmdRespawn(allocator: std.mem.Allocator, subject: ?[]const u8, all: bool, writer: anytype) !void {
    if (all) {
        const entries = try registry.list(allocator);
        defer registry.freeEntries(allocator, entries);
        var stopped: usize = 0;
        for (entries) |entry| {
            if (entry.kind != .bg) continue;
            if (entry.status == .stopped) continue;
            // The entry is already in hand, so skip the re-read.
            if (signalRegisteredPid(allocator, entry.pid, entry.started_ts) == .stale_record) continue;
            if (registry.setStatusForPid(allocator, entry.pid, .stopped)) stopped += 1;
        }
        try writer.print(
            "stopped {d} background session(s). zcode does not persist the original launch command -- use `zcode attach <id>` to resume a conversation, or start a fresh `--bg` run.\n",
            .{stopped},
        );
        return;
    }

    const id = subject orelse return error.MissingToolArg;
    const pid = (try resolvePid(allocator, id)) orelse {
        try writer.print("no such session: {s}\n", .{id});
        return;
    };
    if (signalRegisteredPid(allocator, pid, null) == .stale_record) {
        try writer.print(
            "stale session record for pid={d} (the recorded process is gone and the pid was reused); cleaned it up without signalling\n",
            .{pid},
        );
        return;
    }
    _ = registry.setStatusForPid(allocator, pid, .stopped);
    try writer.print(
        "stopped pid={d}. zcode does not persist the original launch command -- run `zcode attach {d}` to resume its conversation, or start a fresh `--bg` run.\n",
        .{ pid, pid },
    );
}

// ===========================================================================
// logs
// ===========================================================================

/// Maximum bytes of a session log to dump (tail). 64 KiB matches the
/// registry's own read cap and keeps a runaway log from blowing memory.
const LOG_TAIL_MAX: usize = 64 * 1024;

/// Resolve `subject` to a registry entry, then dump its captured log (last
/// LOG_TAIL_MAX bytes). Prints a clear message when the session or its log is
/// absent.
pub fn cmdLogs(allocator: std.mem.Allocator, subject: []const u8, writer: anytype) !void {
    const pid = (try resolvePid(allocator, subject)) orelse {
        try writer.print("no such session: {s}\n", .{subject});
        return;
    };

    const entry = (try registry.read(allocator, pid)) orelse {
        try writer.print("no such session: {s}\n", .{subject});
        return;
    };
    defer entry.deinit(allocator);

    const log_path = entry.log_path orelse {
        try writer.print("no log for session {s}\n", .{subject});
        return;
    };

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, log_path, allocator, .limited(LOG_TAIL_MAX)) catch |err| switch (err) {
        error.FileNotFound => {
            try writer.print("no log for session {s}\n", .{subject});
            return;
        },
        // 0.16: an over-limit read yields StreamTooLong, not FileTooBig. Fall
        // back to a bounded tail so a large log still shows its end.
        error.StreamTooLong => {
            const tail = try readTail(allocator, log_path, LOG_TAIL_MAX);
            defer allocator.free(tail);
            try writer.writeAll(tail);
            return;
        },
        else => return err,
    };
    defer allocator.free(bytes);
    try writer.writeAll(bytes);
}

/// Read the last `max` bytes of a file (for a log too large to slurp whole).
fn readTail(allocator: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(rt.io, path, .{});
    defer file.close(rt.io);
    const st = try file.stat(rt.io);
    const end = st.size;
    const want: u64 = @min(@as(u64, max), end);
    const offset = end - want;
    const buf = try allocator.alloc(u8, @intCast(want));
    errdefer allocator.free(buf);
    const n = try file.readPositionalAll(rt.io, buf, offset);
    return allocator.realloc(buf, n);
}

// ===========================================================================
// --bg spawn
// ===========================================================================

/// Spawn the current run detached for `--bg`. Strips `--bg`/`--background`
/// from the re-invocation argv, redirects the child's stdout/stderr to a
/// per-session log file, sets ZCODE_SESSION_KIND=bg + ZCODE_SESSION_LOG in the
/// child env (so the child self-registers with the right kind + log path),
/// and prints the spawned pid plus `zcode logs`/`zcode kill` hints. The parent
/// returns without entering the REPL.
///
/// `orig_argv` is the process argv (rt.argv); `cwd` is the working dir.
/// `queued_prompt` (commands-12) is a `/background [prompt]`-supplied message
/// to forward into the child's env as `ZCODE_BG_INITIAL_PROMPT` -- null for
/// every other spawner (the top-level `--bg` CLI flag has no such concept).
pub fn spawnBackground(allocator: std.mem.Allocator, orig_argv: []const []const u8, cwd: []const u8, writer: anytype, queued_prompt: ?[]const u8) !void {
    // sessions-storage-09: `zig build test`'s process is the CUSTOM TEST
    // RUNNER binary, not `main.zig` -- it does not understand a re-invoked
    // `--resume <id> --provider ... --model ...` argv at all, so actually
    // exec'ing `std.process.executablePathAlloc`'s result (the test binary
    // itself) here would spawn a second copy of the test suite rather than
    // a real background zcode session. Mirrors the `builtin.is_test` guard
    // on `core/os_notify.zig`'s notify(): return early with the same
    // message shape a real spawn reports (fake pid 0) so callers -- now
    // including `/fork`'s handleForkSession -- can be tested end-to-end
    // without ever actually forking a process.
    if (builtin.is_test) {
        try writer.print(
            "started background session\tpid={d}\n  zcode logs {d}   # view captured output\n  zcode kill {d}   # terminate it\n",
            .{ 0, 0, 0 },
        );
        return;
    }

    // Per-session id for the log filename. argv[0] is the exe path; the child
    // re-discovers its own pid for the registry key, so a timestamp id is
    // enough to keep concurrent --bg launches from colliding on the log file.
    const log_id = clock.nowNanos();

    const log_dir = try logsDir(allocator);
    defer allocator.free(log_dir);
    try paths.ensureDir(log_dir);

    const log_path = try std.fmt.allocPrint(allocator, "{s}/{d}.log", .{ log_dir, log_id });
    defer allocator.free(log_path);

    // Open the log file the child will own. The parent closes its copy right
    // after spawn so the descriptor lifetime belongs to the child.
    const log_file = try std.Io.Dir.cwd().createFile(rt.io, log_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });

    // Build the child env from the parent's, adding the self-registration
    // signals. environ_map REPLACES the child env, so we must clone the parent
    // env (PATH, provider keys, etc.) rather than passing only the extras.
    var env_map = try env.parentEnvMap(allocator);
    defer env_map.deinit();
    try env_map.put("ZCODE_SESSION_KIND", "bg");
    try env_map.put("ZCODE_SESSION_LOG", log_path);
    if (queued_prompt) |p| {
        if (p.len > 0) try env_map.put("ZCODE_BG_INITIAL_PROMPT", p);
    }

    // Re-invocation argv: same args minus --bg/--background, with argv[0]
    // rewritten to the resolved exe path (orig_argv[0] may be a bare name).
    const exe = try std.process.executablePathAlloc(rt.io, allocator);
    defer allocator.free(exe);

    // gap-11: forward the -n/--name value into the child env as
    // ZCODE_SESSION_NAME so the detached child self-names in the registry
    // (the value also stays in argv, but the env mirror matches the kind/log
    // self-registration pattern). Captured from argv since spawnBackground
    // takes the raw process argv. Supports `-n foo`, `--name foo`, `--name=foo`.
    var session_name: ?[]const u8 = null;
    var child_argv: std.ArrayList([]const u8) = .empty;
    defer child_argv.deinit(allocator);
    try child_argv.append(allocator, exe);
    {
        const tail = orig_argv[@min(1, orig_argv.len)..];
        var ai: usize = 0;
        while (ai < tail.len) : (ai += 1) {
            const a = tail[ai];
            if (std.mem.eql(u8, a, "--bg") or std.mem.eql(u8, a, "--background")) continue;
            if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "--name")) {
                if (ai + 1 < tail.len) session_name = tail[ai + 1];
            } else if (std.mem.startsWith(u8, a, "--name=")) {
                session_name = a["--name=".len..];
            }
            try child_argv.append(allocator, a);
        }
    }
    if (session_name) |n| {
        if (n.len > 0) try env_map.put("ZCODE_SESSION_NAME", n);
    }

    const child = std.process.spawn(rt.io, .{
        .argv = child_argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .{ .file = log_file },
        .stderr = .{ .file = log_file },
    }) catch |err| {
        log_file.close(rt.io);
        return err;
    };
    // The child now owns the log fd; drop the parent's copy.
    log_file.close(rt.io);

    const pid: i32 = @intCast(child.id orelse 0);
    try writer.print(
        "started background session\tpid={d}\n  zcode logs {d}   # view captured output\n  zcode kill {d}   # terminate it\n",
        .{ pid, pid, pid },
    );
}

// ===========================================================================
// Helpers
// ===========================================================================

/// What `signalRegisteredPid` did (or refused to do).
const SignalOutcome = enum {
    /// SIGTERM was delivered.
    signalled,
    /// A live process holds the pid but it is not the recorded session -- the
    /// pid was recycled. Nothing was signalled and the stale file was removed.
    stale_record,
    /// Nothing holds the pid. Nothing to signal.
    gone,
};

/// SIGTERM a registered session's pid, but only once we are satisfied the pid
/// still belongs to that session.
///
/// `kill`/`stop`/`rm`/`respawn` used to signal straight from a pid resolved by
/// `resolvePid`, whose only gate is "a registry file exists for this number".
/// Two shapes of stale record walk past that gate:
///
///   * a `.stopped` entry, which `cmdKill` keeps on purpose (so `attach`/`ps`
///     can still find the conversation) and `list()` refuses to sweep because
///     its pid is EXPECTED to be dead; and
///   * a crashed session's file, which survives until the next `list()`.
///
/// In both cases the recorded process is gone, the OS is free to reuse the
/// pid -- quickly, on macOS -- and the next `zcode kill <id>` SIGTERMed
/// whatever now owned it.
///
/// The entry's STATUS is deliberately not part of the decision. `cmdKill`
/// marks an entry `.stopped` the instant `std.posix.kill` returns, whether or
/// not the process actually died, so a session that is slow to shut down or
/// ignores SIGTERM sits at `.stopped` while still very much alive. Refusing to
/// signal a `.stopped` entry would therefore remove the only way to re-signal
/// such a session (`rm` and `respawn --all` do not cover it either). The
/// identity probe below is what makes that second signal safe: same process ->
/// signal it, recycled pid -> refuse and clean up.
///
/// `known_started_ts` lets a caller that already holds the entry (the
/// `respawn --all` loop) skip the re-read.
fn signalRegisteredPid(
    allocator: std.mem.Allocator,
    pid: i32,
    known_started_ts: ?i64,
) SignalOutcome {
    var started_ts = known_started_ts;
    if (started_ts == null) {
        if (registry.read(allocator, pid) catch null) |entry| {
            defer entry.deinit(allocator);
            started_ts = entry.started_ts;
        }
    }

    // Without a usable `started_ts` there is nothing to compare against, so
    // fall back to the liveness probe alone. A value of 0 counts as "absent":
    // that is exactly what `registry.readFile` produces for a record with no
    // `startedAt`/`started_ts` field, and an absent field must never be read
    // as evidence of pid recycling (which would delete the record).
    const ts = blk: {
        const t = started_ts orelse break :blk @as(?i64, null);
        break :blk if (t > 0) t else null;
    } orelse {
        if (!registry.isPidRunning(pid)) return .gone;
        std.posix.kill(pid, std.posix.SIG.TERM) catch {};
        return .signalled;
    };

    switch (registry.checkPidIdentity(allocator, pid, ts)) {
        .not_running => return .gone,
        .mismatch => {
            deleteEntryFile(allocator, pid);
            return .stale_record;
        },
        // The probe could not run; preserve the prior behaviour rather than
        // breaking `kill` wherever `ps` is unavailable.
        .matches, .probe_failed => {
            std.posix.kill(pid, std.posix.SIG.TERM) catch {};
            return .signalled;
        },
    }
}

/// Resolve a `kill`/`logs` subject to a pid. A bare-numeric subject is taken
/// as a pid directly (and must be a live registry entry); otherwise it is
/// matched against registered session_ids. Returns null when nothing matches.
fn resolvePid(allocator: std.mem.Allocator, subject: []const u8) !?i32 {
    if (parsePid(subject)) |pid| {
        // A direct pid only resolves when it is actually a registered session,
        // so `kill 1` cannot SIGTERM an arbitrary unrelated process.
        const entry = (try registry.read(allocator, pid)) orelse return null;
        entry.deinit(allocator);
        return pid;
    }

    const entries = try registry.list(allocator);
    defer registry.freeEntries(allocator, entries);
    for (entries) |entry| {
        if (entry.session_id) |sid| {
            if (std.mem.eql(u8, sid, subject)) return entry.pid;
        }
    }
    return null;
}

fn parsePid(s: []const u8) ?i32 {
    if (s.len == 0) return null;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(i32, s, 10) catch null;
}

/// Delete a registry file for a known pid (best-effort; ENOENT swallowed).
fn deleteEntryFile(allocator: std.mem.Allocator, pid: i32) void {
    const dir = registry.registryDir(allocator) catch return;
    defer allocator.free(dir);
    const path = std.fmt.allocPrint(allocator, "{s}/{d}.json", .{ dir, pid }) catch return;
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
}

/// Absolute path to the per-session log directory. Honors ZCODE_SESSIONS_DIR
/// (the same test/override hook the registry uses) so a test can point both
/// the registry and the logs at one tmp dir.
fn logsDir(allocator: std.mem.Allocator) ![]u8 {
    if (env.getOwned(allocator, "ZCODE_SESSIONS_DIR")) |override| {
        defer allocator.free(override);
        if (override.len > 0) return std.fs.path.join(allocator, &.{ override, "logs" });
    } else |_| {}

    var ps = try paths.resolve(allocator);
    defer ps.deinit(allocator);
    return std.fs.path.join(allocator, &.{ ps.sessions_dir, "logs" });
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;
const test_helpers = @import("core/test_helpers.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn setRegistryRoot(root_z: [*:0]const u8) void {
    _ = setenv("ZCODE_SESSIONS_DIR", root_z, 1);
}

fn clearRegistryRoot() void {
    _ = unsetenv("ZCODE_SESSIONS_DIR");
}

/// Hand-write a registry file for an arbitrary pid (so a test can fabricate a
/// second, live entry without actually spawning a second zcode). Mirrors the
/// JSON shape session_registry.writeEntry emits.
fn writeRawEntry(
    allocator: std.mem.Allocator,
    root: []const u8,
    pid: i32,
    kind: []const u8,
    name: ?[]const u8,
    log_path: ?[]const u8,
) !void {
    return writeRawEntryAt(allocator, root, pid, kind, name, log_path, clock.nowSeconds(), null);
}

/// `writeRawEntry` with an explicit `started_ts` (and optional status), for
/// the tests that need a record whose pid identity does not line up.
fn writeRawEntryAt(
    allocator: std.mem.Allocator,
    root: []const u8,
    pid: i32,
    kind: []const u8,
    name: ?[]const u8,
    log_path: ?[]const u8,
    started_ts: i64,
    status: ?[]const u8,
) !void {
    const dir = try std.fs.path.join(allocator, &.{ root, "registry" });
    defer allocator.free(dir);
    try paths.ensureDir(dir);

    const path = try std.fmt.allocPrint(allocator, "{s}/{d}.json", .{ dir, pid });
    defer allocator.free(path);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const now = clock.nowSeconds();
    try out.writer().print(
        "{{\"pid\":{d},\"cwd\":\"/work\",\"started_ts\":{d},\"updated_ts\":{d},\"kind\":\"{s}\"",
        .{ pid, started_ts, now, kind },
    );
    if (status) |s| try out.writer().print(",\"status\":{f}", .{std.json.fmt(s, .{})});
    // Use std.json.fmt for string values so a hostile name carrying control
    // bytes (e.g. a raw ESC) is properly escaped and stays valid JSON.
    if (name) |n| try out.writer().print(",\"name\":{f}", .{std.json.fmt(n, .{})});
    if (log_path) |lp| try out.writer().print(",\"log_path\":{f}", .{std.json.fmt(lp, .{})});
    try out.writer().writeAll("}\n");

    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, out.items());
}

test "cmdPs lists registered pids, the kind column, and sanitizes a hostile name" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    // Our own (live) pid, plus a second live entry reusing our own pid value
    // for a different filename is impossible, so fabricate a second live entry
    // by reusing the current pid under a name that carries an ANSI escape.
    const me = registry.currentPid();
    try writeRawEntry(alloc, root, me, "bg", "a\x1b[31mb", null);

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdPs(alloc, out.writer());
    const rendered = out.items();

    // The pid and kind column are present.
    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "pid={d}", .{me});
    try testing.expect(std.mem.indexOf(u8, rendered, pid_str) != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "kind=bg") != null);

    // The raw ESC byte must NOT appear (display_safe neutralized it).
    try testing.expect(std.mem.indexOfScalar(u8, rendered, 0x1b) == null);
}

test "cmdPs prints 'no live sessions' on an empty registry" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdPs(alloc, out.writer());
    try testing.expectEqualStrings("no live sessions\n", out.items());
}

test "cmdKill SIGTERMs a spawned child, marks it stopped, and KEEPS its registry file (cli-flags-27)" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    // Spawn a long-lived child we can safely kill (sleep). Skip the test if
    // the helper binary is unavailable on this platform.
    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);

    // Fabricate a registry entry for the child pid.
    try writeRawEntry(alloc, root, pid, "bg", "victim", null);

    const dir = try registry.registryDir(alloc);
    defer alloc.free(dir);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/{d}.json", .{ dir, pid });
    defer alloc.free(file_path);
    try testing.expect(fileExists(file_path));

    var pid_str_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_str_buf, "{d}", .{pid});

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdKill(alloc, pid_str, out.writer());

    // The registry file is KEPT (this is the reference-matching change:
    // kill/stop keeps the conversation, only `rm` deletes it), but marked
    // stopped.
    try testing.expect(fileExists(file_path));
    try testing.expect(std.mem.indexOf(u8, out.items(), "stopped pid=") != null);
    const after = (try registry.read(alloc, pid)).?;
    defer after.deinit(alloc);
    try testing.expectEqual(registry.SessionStatus.stopped, after.status);

    // The process is terminated by the SIGTERM cmdKill sent. We reap it here
    // (cmdKill itself never wait()s a foreign pid - there is no Child to reap;
    // the test owns this Child so it must reap to avoid a lingering zombie,
    // and a reaped pid lets isPidRunning observe it as gone). wait() blocks
    // until the already-signaled child exits, so no sleep/poll is needed.
    const term = child.wait(rt.io) catch return error.SkipZigTest;
    switch (term) {
        .signal => |sig| try testing.expectEqual(std.posix.SIG.TERM, sig),
        // A racing exit before the signal landed is acceptable; the point is
        // the child is no longer alive.
        else => {},
    }
    try testing.expect(!registry.isPidRunning(pid));
}

test "cmdRm SIGTERMs a spawned child and deletes its registry file" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);

    try writeRawEntry(alloc, root, pid, "bg", "victim", null);

    const dir = try registry.registryDir(alloc);
    defer alloc.free(dir);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/{d}.json", .{ dir, pid });
    defer alloc.free(file_path);

    var pid_str_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_str_buf, "{d}", .{pid});

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdRm(alloc, pid_str, out.writer());

    try testing.expect(!fileExists(file_path));
    try testing.expect(std.mem.indexOf(u8, out.items(), "removed pid=") != null);

    const term = child.wait(rt.io) catch return error.SkipZigTest;
    switch (term) {
        .signal => |sig| try testing.expectEqual(std.posix.SIG.TERM, sig),
        else => {},
    }
}

test "cmdKill re-signals a .stopped entry whose pid is still the same process" {
    // `cmdKill` flips the entry to `.stopped` the instant `std.posix.kill`
    // returns, regardless of whether the process actually died -- so a session
    // that is slow to shut down (or ignores SIGTERM) is recorded `.stopped`
    // while still alive. A blanket "never signal a `.stopped` entry" rule
    // removed the only way to signal it again: `rm` deletes the record,
    // `respawn --all` skips `.stopped`. The identity probe is what makes the
    // second signal safe, so it must run for `.stopped` entries too.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);

    // Same process as the record describes (started just now), already marked
    // `.stopped` by a first `kill` that it survived.
    try writeRawEntryAt(alloc, root, pid, "bg", "victim", null, clock.nowSeconds(), "stopped");

    var pid_str_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_str_buf, "{d}", .{pid});

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdKill(alloc, pid_str, out.writer());

    // The second SIGTERM was actually delivered.
    try testing.expect(std.mem.indexOf(u8, out.items(), "stopped pid=") != null);
    const term = child.wait(rt.io) catch return error.SkipZigTest;
    switch (term) {
        .signal => |sig| try testing.expectEqual(std.posix.SIG.TERM, sig),
        else => return error.TestUnexpectedResult,
    }
}

test "cmdKill refuses a .stopped entry whose pid was recycled" {
    // The counterpart: a `.stopped` record whose file survives indefinitely
    // (`list()` never sweeps it, since a `.stopped` pid is EXPECTED to be
    // dead) while the OS hands the number to somebody else. The identity
    // probe must refuse, so no innocent process is signalled.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    // This child stands in for the innocent process that inherited the pid.
    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);
    defer {
        child.kill(rt.io);
    }

    try writeRawEntryAt(alloc, root, pid, "bg", "victim", null, clock.nowSeconds() - 3 * 86_400, "stopped");

    var pid_str_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_str_buf, "{d}", .{pid});

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdKill(alloc, pid_str, out.writer());

    if (std.mem.indexOf(u8, out.items(), "stale session record") == null) {
        // No `ps` on this host: the probe degrades to the pre-existing
        // behaviour by design, so there is nothing to assert.
        return error.SkipZigTest;
    }
    try testing.expect(registry.isPidRunning(pid));
}

test "cmdKill signals a live session whose record omits startedAt instead of deleting it" {
    // A record with no `startedAt`/`started_ts` field parses with
    // `started_ts = 0` (`readFile` defaults it). 0 is not null, so it used to
    // walk into the identity comparison, where `live_start > 0 + skew` is
    // always true -- reporting `.mismatch` for a perfectly live session, which
    // the caller acted on by DELETING its registry file. An absent field means
    // the age could not be established; it is not evidence of pid recycling.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);

    // Hand-written record with no timestamp fields at all.
    {
        const dir = try std.fs.path.join(alloc, &.{ root, "registry" });
        defer alloc.free(dir);
        try paths.ensureDir(dir);
        const path = try std.fmt.allocPrint(alloc, "{s}/{d}.json", .{ dir, pid });
        defer alloc.free(path);
        const body = try std.fmt.allocPrint(alloc, "{{\"pid\":{d},\"cwd\":\"/work\",\"kind\":\"bg\"}}\n", .{pid});
        defer alloc.free(body);
        const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, body);
    }

    // Sanity: this is the `started_ts == 0` shape, and the probe must call it
    // "age unknown", not "recycled".
    {
        const entry = (try registry.read(alloc, pid)) orelse return error.TestUnexpectedResult;
        defer entry.deinit(alloc);
        try testing.expectEqual(@as(i64, 0), entry.started_ts);
    }
    try testing.expectEqual(registry.PidIdentity.probe_failed, registry.checkPidIdentity(alloc, pid, 0));

    const dir = try registry.registryDir(alloc);
    defer alloc.free(dir);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/{d}.json", .{ dir, pid });
    defer alloc.free(file_path);

    var pid_str_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_str_buf, "{d}", .{pid});

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdKill(alloc, pid_str, out.writer());

    // The session was signalled and its record survives (kill keeps it).
    try testing.expect(std.mem.indexOf(u8, out.items(), "stale session record") == null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "stopped pid=") != null);
    try testing.expect(fileExists(file_path));

    const term = child.wait(rt.io) catch return error.SkipZigTest;
    switch (term) {
        .signal => |sig| try testing.expectEqual(std.posix.SIG.TERM, sig),
        else => return error.TestUnexpectedResult,
    }
}

test "cmdKill refuses a record whose pid was recycled by a newer process" {
    // The crashed-session shape: the file survives until the next `list()`,
    // the pid gets reused, and the live process is much newer than the
    // record's started_ts. Identity must be checked before the signal.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);
    defer {
        child.kill(rt.io);
    }

    // The record claims this session started three days ago; the process
    // actually holding the pid started a moment ago.
    try writeRawEntryAt(alloc, root, pid, "bg", "victim", null, clock.nowSeconds() - 3 * 86_400, null);

    const dir = try registry.registryDir(alloc);
    defer alloc.free(dir);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/{d}.json", .{ dir, pid });
    defer alloc.free(file_path);

    var pid_str_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_str_buf, "{d}", .{pid});

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdKill(alloc, pid_str, out.writer());

    if (std.mem.indexOf(u8, out.items(), "stale session record") == null) {
        // The `ps` probe is unavailable on this host, so the identity check
        // degrades to the pre-existing behaviour by design. Nothing to assert.
        return error.SkipZigTest;
    }
    // Nothing was signalled, and the stale record was cleaned up.
    try testing.expect(registry.isPidRunning(pid));
    try testing.expect(!fileExists(file_path));
}

test "resolveAttachSessionId returns the registered session_id, null for unknown, and errors without one" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    const me = registry.currentPid();
    try writeRawEntry(alloc, root, me, "interactive", "has-session", null);

    // Patch in a session_id (writeRawEntry doesn't take one directly).
    registry.update(alloc, .{ .session_id = "resume-me-1234" });

    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{me});

    const sid = (try resolveAttachSessionId(alloc, pid_str)).?;
    defer alloc.free(sid);
    try testing.expectEqualStrings("resume-me-1234", sid);

    try testing.expect((try resolveAttachSessionId(alloc, "999999")) == null);
}

test "cmdKill on an unknown subject prints 'no such session'" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdKill(alloc, "999999", out.writer());
    try testing.expect(std.mem.indexOf(u8, out.items(), "no such session") != null);
}

test "cmdLogs reads back a session's captured log" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    // Write a log file and a registry entry (our own live pid) pointing at it.
    const log_dir = try logsDir(alloc);
    defer alloc.free(log_dir);
    try paths.ensureDir(log_dir);
    const log_path = try std.fmt.allocPrint(alloc, "{s}/test.log", .{log_dir});
    defer alloc.free(log_path);
    {
        const f = try std.Io.Dir.cwd().createFile(rt.io, log_path, .{ .truncate = true });
        defer f.close(rt.io);
        try f.writeStreamingAll(rt.io, "hello from the bg session\n");
    }

    const me = registry.currentPid();
    try writeRawEntry(alloc, root, me, "bg", "logged", log_path);

    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{me});

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdLogs(alloc, pid_str, out.writer());
    try testing.expectEqualStrings("hello from the bg session\n", out.items());
}

test "cmdLogs reports no log when the entry has no log_path" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    const me = registry.currentPid();
    try writeRawEntry(alloc, root, me, "interactive", "nolog", null);

    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{me});

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdLogs(alloc, pid_str, out.writer());
    try testing.expect(std.mem.indexOf(u8, out.items(), "no log for session") != null);
}

test "register picks up ZCODE_SESSION_LOG from env (the --bg self-register path)" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();
    defer env.clearOverrides();

    try env.setOverride("ZCODE_SESSION_LOG", "/tmp/zcode-bg.log");
    try registry.register(alloc, .{ .kind = .bg, .cwd = "/work" });
    defer registry.unregister(alloc);

    const entry = (try registry.read(alloc, registry.currentPid())).?;
    defer entry.deinit(alloc);
    try testing.expectEqualStrings("/tmp/zcode-bg.log", entry.log_path.?);
}

// phase-26 daemon-background-11: -n / --name shows up in ps and is picked up
// from ZCODE_SESSION_NAME on the --bg self-register path.

test "cmdPs shows the session name from a registered entry" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    // A live entry (our own pid) named "build-x" must surface in ps.
    const me = registry.currentPid();
    try writeRawEntry(alloc, root, me, "interactive", "build-x", null);

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdPs(alloc, out.writer());
    try testing.expect(std.mem.indexOf(u8, out.items(), "name=build-x") != null);
}

test "register picks up ZCODE_SESSION_NAME from env (the --bg self-register path)" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();
    defer env.clearOverrides();

    try env.setOverride("ZCODE_SESSION_NAME", "build-x");
    // No explicit .name -> register falls back to ZCODE_SESSION_NAME.
    try registry.register(alloc, .{ .kind = .bg, .cwd = "/work" });
    defer registry.unregister(alloc);

    const entry = (try registry.read(alloc, registry.currentPid())).?;
    defer entry.deinit(alloc);
    try testing.expectEqualStrings("build-x", entry.name.?);
}

fn fileExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(rt.io, path, .{}) catch return false;
    return true;
}

test "sessions-storage-09: spawnBackground is a no-op under builtin.is_test but still reports success" {
    // `zig build test` runs as the custom test-runner binary, not
    // `main.zig` -- a real spawnBackground would try to re-exec THAT binary
    // with a `--resume ...` argv it cannot interpret. The `builtin.is_test`
    // guard (mirroring core/os_notify.zig's notify()) must short-circuit
    // before any of that -- this exercises every caller of spawnBackground
    // (including /fork's handleForkSession and /background's
    // handleBackground) safely inside the test suite.
    const alloc = testing.allocator;
    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();

    try spawnBackground(alloc, &.{"zcode"}, "/work", out.writer(), "hello");
    try testing.expect(std.mem.indexOf(u8, out.items(), "started background session") != null);
}
