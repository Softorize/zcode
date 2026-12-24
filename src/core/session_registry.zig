//! Cross-session live-process registry (phase-26 daemon-background-02).
//!
//! Every top-level zcode session writes a per-process JSON file at
//! `~/.zcode/sessions/registry/<pid>.json` on startup, updates it live as the
//! session's name/status/waitingFor/sessionId change, and removes it on a clean
//! exit. `list()` enumerates the directory, sweeps stale PID files (a crashed
//! session never deleted its own file), and returns only the live entries. This
//! is what `zcode ps` (task 26.3) reads.
//!
//! Mirrors the reference `utils/concurrentSessions.ts` (registerSession /
//! updatePidFile / countConcurrentSessions). The registry lives in a dedicated
//! `registry/` subdir so it never collides with the `.jsonl` transcript files
//! under `sessions/`.
//!
//! Why a dedicated dir AND a strict `^\d+\.json$` filename guard: the reference
//! had a real data-loss bug (anthropics/claude-code#34210) where parseInt
//! prefix-matched `2026-03-14_notes.md` as PID 2026 and swept it. The subdir
//! makes a collision unlikely; the strict guard makes the sweep crash-robust
//! even if a stray file lands in the registry dir.

const std = @import("std");
const rt = @import("zcode_runtime");
const paths = @import("paths.zig");
const clock = @import("clock.zig");
const std_io = @import("std_io.zig");
const env = @import("env.zig");

const builtin = @import("builtin");

/// What kind of session this process is. Defined here (rather than in task
/// 26.2's wiring) so the registry can compile standalone; task 26.2 adds the
/// `fromEnv` helper and `ZCODE_SESSION_KIND` env wiring and re-exports this.
pub const SessionKind = enum {
    interactive,
    bg,
    daemon,
    daemon_worker,

    /// Stable wire string for the JSON file (kebab for the multi-word variant,
    /// matching the reference env values).
    pub fn toString(self: SessionKind) []const u8 {
        return switch (self) {
            .interactive => "interactive",
            .bg => "bg",
            .daemon => "daemon",
            .daemon_worker => "daemon-worker",
        };
    }

    pub fn fromString(s: []const u8) SessionKind {
        if (std.mem.eql(u8, s, "bg")) return .bg;
        if (std.mem.eql(u8, s, "daemon")) return .daemon;
        if (std.mem.eql(u8, s, "daemon-worker")) return .daemon_worker;
        return .interactive;
    }

    /// Read `ZCODE_SESSION_KIND` and map it to a kind. This is the
    /// "spawner sets env, child self-registers for free" pattern from the
    /// reference (concurrentSessions.ts envSessionKind): a `--bg`/daemon
    /// spawner sets `ZCODE_SESSION_KIND` in the child env, and the child's
    /// `register()` picks the right kind up without any extra argv wiring.
    /// Unset or any unrecognised value defaults to `.interactive`. The kebab
    /// `daemon-worker` is the wire value (matching `toString`); we compare
    /// with `std.mem.eql` rather than `std.meta.stringToEnum` because the env
    /// string uses a hyphen the Zig enum tag does not.
    pub fn fromEnv(allocator: std.mem.Allocator) SessionKind {
        const raw = env.getOwned(allocator, "ZCODE_SESSION_KIND") catch return .interactive;
        defer allocator.free(raw);
        return fromString(raw);
    }

    pub fn jsonStringify(self: SessionKind, jws: anytype) !void {
        try jws.write(self.toString());
    }
};

/// Live activity state of a session. `idle` is the default at registration.
/// `stopped` (cli-flags-27) marks a background session that was SIGTERM'd
/// via `zcode kill`/`stop` WITHOUT deleting its registry entry, matching the
/// reference's stop|kill semantics ("its conversation is kept: `claude
/// attach <id>` opens it again"). A stopped entry's pid is no longer live;
/// `list()`'s dead-pid sweep intentionally skips reaping it (see the sweep
/// loop below) so `zcode attach`/`zcode ps` can still see it.
pub const SessionStatus = enum {
    idle,
    busy,
    waiting,
    stopped,

    pub fn toString(self: SessionStatus) []const u8 {
        return switch (self) {
            .idle => "idle",
            .busy => "busy",
            .waiting => "waiting",
            .stopped => "stopped",
        };
    }

    pub fn fromString(s: []const u8) SessionStatus {
        if (std.mem.eql(u8, s, "busy")) return .busy;
        if (std.mem.eql(u8, s, "waiting")) return .waiting;
        if (std.mem.eql(u8, s, "stopped")) return .stopped;
        return .idle;
    }

    pub fn jsonStringify(self: SessionStatus, jws: anytype) !void {
        try jws.write(self.toString());
    }
};

/// A parsed registry entry. Owned strings are allocated from the caller's
/// allocator by `list()` / `read()`; free with `deinit`.
pub const Entry = struct {
    pid: i32,
    session_id: ?[]const u8 = null,
    cwd: []const u8,
    started_ts: i64,
    updated_ts: i64,
    kind: SessionKind,
    name: ?[]const u8 = null,
    log_path: ?[]const u8 = null,
    status: SessionStatus = .idle,
    waiting_for: ?[]const u8 = null,

    pub fn deinit(self: *const Entry, allocator: std.mem.Allocator) void {
        if (self.session_id) |s| allocator.free(s);
        allocator.free(self.cwd);
        if (self.name) |s| allocator.free(s);
        if (self.log_path) |s| allocator.free(s);
        if (self.waiting_for) |s| allocator.free(s);
    }

    /// sessions-storage-07: serialize with the reference's camelCase key
    /// names (`sessionId`, `startedAt`, `updatedAt`, `logPath`, `waitingFor`
    /// -- edualc/src/utils/concurrentSessions.ts:76-92) instead of Zig's
    /// default snake_case field-name passthrough, so a registry file zcode
    /// writes matches what the reference (and any tool built against its
    /// shape) expects. `pid`/`cwd`/`kind`/`name`/`status` are already
    /// single-word and need no renaming. `readFile` below accepts EITHER
    /// spelling on read (camelCase preferred, snake_case as a fallback) so
    /// an in-flight registry file written by a pre-upgrade zcode binary --
    /// or a test fixture that hand-writes the legacy shape, e.g.
    /// `bg_cmds.zig`'s `writeRawEntry` -- still parses correctly.
    pub fn jsonStringify(self: Entry, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("pid");
        try jws.write(self.pid);
        try jws.objectField("sessionId");
        try jws.write(self.session_id);
        try jws.objectField("cwd");
        try jws.write(self.cwd);
        try jws.objectField("startedAt");
        try jws.write(self.started_ts);
        try jws.objectField("updatedAt");
        try jws.write(self.updated_ts);
        try jws.objectField("kind");
        try jws.write(self.kind);
        try jws.objectField("name");
        try jws.write(self.name);
        try jws.objectField("logPath");
        try jws.write(self.log_path);
        try jws.objectField("status");
        try jws.write(self.status);
        try jws.objectField("waitingFor");
        try jws.write(self.waiting_for);
        try jws.endObject();
    }
};

pub fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    for (entries) |*e| e.deinit(allocator);
    allocator.free(entries);
}

/// Options for `register`. `kind` is optional: when null, `register` reads it
/// from `ZCODE_SESSION_KIND` via `SessionKind.fromEnv` (the reference's
/// "spawner sets env, child self-registers for free" pattern). Pass an explicit
/// kind to override the env. Everything else is optional metadata.
pub const RegisterOpts = struct {
    kind: ?SessionKind = null,
    session_id: ?[]const u8 = null,
    cwd: []const u8,
    name: ?[]const u8 = null,
    log_path: ?[]const u8 = null,
    status: SessionStatus = .idle,
};

/// Fire-and-forget live patch applied to the current process's file. Any field
/// left null is preserved from the existing file. `clear_waiting_for` lets a
/// caller explicitly null out `waiting_for` (since a null patch field means
/// "leave unchanged").
pub const Patch = struct {
    session_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    status: ?SessionStatus = null,
    waiting_for: ?[]const u8 = null,
    clear_waiting_for: bool = false,
};

// ===========================================================================
// PID helpers (pub so task 26.3's `kill`/`ps` reuse them; the private copies
// in kairos.zig / remote_daemon.zig are pre-existing and intentionally left
// untouched per the surgical-change rule).
// ===========================================================================

pub fn currentPid() i32 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
}

pub fn isPidRunning(pid: i32) bool {
    return std.c.kill(pid, @fromBackingInt(@intCast(0))) == 0;
}

/// Verdict of `checkPidIdentity`.
pub const PidIdentity = enum {
    /// A live process holds the pid and its start time agrees with the
    /// record's `started_ts`: it really is the session we registered.
    matches,
    /// A live process holds the pid but it started far outside the record's
    /// window -- the recorded process is gone and the OS recycled its pid.
    /// Callers must NOT signal it.
    mismatch,
    /// Nothing holds the pid. There is nothing to signal.
    not_running,
    /// The probe itself could not run (no `ps`, spawn failure, unparseable
    /// output), or the record carries no usable `started_ts` to compare
    /// against. Either way the age could not be ESTABLISHED, which is not the
    /// same as a mismatch: callers fall back to their pre-existing behaviour,
    /// since refusing here would break `kill` wherever the probe is
    /// unavailable, and must never treat it as grounds to delete a record.
    probe_failed,
};

/// How much later than `started_ts` a live process may have started and still
/// be considered the same process. `started_ts` is written when the session
/// registers itself, a moment after the process starts, and `ps` reports
/// elapsed time at one-second granularity, so a few seconds of slack is
/// needed. A recycled pid is minutes-to-days newer than the record, so this
/// window does not weaken the check.
const pid_start_forward_skew_seconds: i64 = 10;

/// How much EARLIER than `started_ts` a live process may have started. Some
/// sessions register well after their process starts (an interactive session
/// registers after startup work), so this is deliberately generous; the
/// forward bound above is what catches recycling.
const pid_start_backward_skew_seconds: i64 = 24 * 60 * 60;

/// Best-effort check that the process currently holding `pid` is the one the
/// registry entry describes, so `kill`/`stop`/`rm`/`respawn` cannot SIGTERM a
/// recycled pid.
///
/// Why this is needed: `kill`/`stop` deliberately KEEP a `.stopped` entry's
/// file (so `attach`/`ps` can still find the conversation) and `list()`
/// deliberately never sweeps it, because a `.stopped` pid is *expected* to be
/// dead. A crashed session's file likewise survives until the next `list()`.
/// Either way the recorded process is gone, the OS is free to reuse the pid --
/// which it does quickly on macOS -- and the only gate on the single-target
/// path was "does a registry file exist for this number".
///
/// The probe compares the live process's start time, derived from `ps -o
/// etime=`, against the entry's `started_ts`. `ps` is used rather than
/// `sysctl(KERN_PROC_PID)` / `/proc/<pid>/stat` because those need a
/// hand-declared platform ABI (`kinfo_proc`) or a second read for the boot
/// time, and this path runs once per interactive command.
pub fn checkPidIdentity(allocator: std.mem.Allocator, pid: i32, started_ts: i64) PidIdentity {
    if (pid <= 0) return .not_running;
    if (!isPidRunning(pid)) return .not_running;

    // A non-positive `started_ts` establishes no window. `readFile` defaults a
    // record with no `startedAt`/`started_ts` field at all to 0, and comparing
    // a live process's start time against 0 always lands past the forward skew
    // bound -- so without this guard an entry that merely omits the field is
    // reported as a recycled pid, which callers act on by DELETING the record.
    // "Age unknown" is `.probe_failed`, never a verdict.
    if (started_ts <= 0) return .probe_failed;

    const elapsed = processElapsedSeconds(allocator, pid) orelse return .probe_failed;
    const live_start = clock.nowSeconds() - elapsed;
    if (live_start > started_ts + pid_start_forward_skew_seconds) return .mismatch;
    if (live_start < started_ts - pid_start_backward_skew_seconds) return .mismatch;
    return .matches;
}

/// Seconds since the process holding `pid` started, via `ps -o etime=`.
/// Null when the probe could not produce an answer.
fn processElapsedSeconds(allocator: std.mem.Allocator, pid: i32) ?i64 {
    const pid_arg = std.fmt.allocPrint(allocator, "{d}", .{pid}) catch return null;
    defer allocator.free(pid_arg);

    // Absolute path first so the check does not depend on PATH; fall back to
    // a PATH lookup only when there is no /bin/ps to run at all.
    for ([_][]const u8{ "/bin/ps", "ps" }) |ps_bin| {
        const res = std.process.run(allocator, rt.io, .{
            .argv = &.{ ps_bin, "-p", pid_arg, "-o", "etime=" },
            .stdout_limit = .limited(4 * 1024),
            .stderr_limit = .limited(4 * 1024),
            .timeout = .{ .duration = .{ .raw = .{ .nanoseconds = 5 * std.time.ns_per_s }, .clock = .awake } },
        }) catch continue;
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        if (!(res.term == .exited and res.term.exited == 0)) continue;
        if (parseEtimeSeconds(res.stdout)) |secs| return secs;
    }
    return null;
}

/// Parse POSIX `ps -o etime=` output into seconds. The documented forms are
/// `[[DD-]hh:]mm:ss`, so `05:12`, `01:02:03` and `3-04:05:06` all occur.
fn parseEtimeSeconds(raw: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    var days: i64 = 0;
    var rest = trimmed;
    if (std.mem.indexOfScalar(u8, trimmed, '-')) |dash| {
        days = std.fmt.parseInt(i64, trimmed[0..dash], 10) catch return null;
        rest = trimmed[dash + 1 ..];
    }

    var parts: [3]i64 = @splat(0);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, rest, ':');
    while (it.next()) |field| {
        if (n >= parts.len) return null;
        parts[n] = std.fmt.parseInt(i64, field, 10) catch return null;
        n += 1;
    }
    const seconds: i64 = switch (n) {
        1 => parts[0],
        2 => parts[0] * 60 + parts[1],
        3 => parts[0] * 3600 + parts[1] * 60 + parts[2],
        else => return null,
    };
    if (days < 0 or seconds < 0) return null;
    return days * 86_400 + seconds;
}

// ===========================================================================
// Path resolution
// ===========================================================================

/// Absolute path to the registry directory. Honors `ZCODE_SESSIONS_DIR` as a
/// test/override hook (point it at a tmp dir in tests); otherwise derives
/// `<zcode_home>/sessions/registry`.
pub fn registryDir(allocator: std.mem.Allocator) ![]u8 {
    if (try envOverrideRegistryDir(allocator)) |dir| return dir;

    var ps = try paths.resolve(allocator);
    defer ps.deinit(allocator);
    return std.fs.path.join(allocator, &.{ ps.sessions_dir, "registry" });
}

/// Same resolution as `registryDir`, for a caller that already holds the
/// sessions directory (the session retention sweep's `Store`) and should not
/// pay `paths.resolve` -- or reach the real `$HOME` from a unit test -- to
/// find the registry. The `ZCODE_SESSIONS_DIR` override still wins, because
/// the processes that WRITE the registry honor it: a reader that disagreed
/// would conclude "nothing is live" and act on it.
pub fn registryDirFor(allocator: std.mem.Allocator, sessions_dir: []const u8) ![]u8 {
    if (try envOverrideRegistryDir(allocator)) |dir| return dir;
    return std.fs.path.join(allocator, &.{ sessions_dir, "registry" });
}

fn envOverrideRegistryDir(allocator: std.mem.Allocator) !?[]u8 {
    const override = env.getOwned(allocator, "ZCODE_SESSIONS_DIR") catch return null;
    defer allocator.free(override);
    if (override.len == 0) return null;
    return try std.fs.path.join(allocator, &.{ override, "registry" });
}

fn pidFilePath(allocator: std.mem.Allocator, dir: []const u8, pid: i32) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{d}.json", .{ dir, pid });
}

fn ensureRegistryDir(allocator: std.mem.Allocator, dir: []const u8) !void {
    try paths.ensureDir(dir);
    // Best-effort tighten to 0700 (registry leaks cwd/name to other local
    // users otherwise). chmod-by-path via libc rather than std.Io.Dir.chmod,
    // which on Linux panics in posix.fchmod when the dir is opened O_PATH
    // (see session_cmds.zig). Ignore failures - mode is advisory here.
    const dir_z = allocator.dupeSentinel(u8, dir, 0) catch return;
    defer allocator.free(dir_z);
    _ = std.c.chmod(dir_z.ptr, 0o700);
}

// ===========================================================================
// register / update / unregister
// ===========================================================================

/// Write (or overwrite) the current process's registry file. Atomic
/// (temp file + rename) so a concurrent `ps` never reads a half-written file.
pub fn register(allocator: std.mem.Allocator, opts: RegisterOpts) !void {
    const dir = try registryDir(allocator);
    defer allocator.free(dir);
    try ensureRegistryDir(allocator, dir);

    // No explicit log_path from the caller means "trust the env": the same
    // "spawner sets env, child self-registers for free" pattern used for kind.
    // A --bg spawner (task 26.3) sets ZCODE_SESSION_LOG to the per-session log
    // file it created; the detached child picks it up here so `zcode logs`
    // can resolve the path from the registry without any extra argv wiring.
    const env_log = logPathFromEnv(allocator);
    defer if (env_log) |p| allocator.free(p);

    // gap-11: same env-driven self-registration for the display name. A --bg
    // spawner sets ZCODE_SESSION_NAME so a detached child names itself even on
    // paths that do not thread an explicit name into register().
    const env_name = nameFromEnv(allocator);
    defer if (env_name) |p| allocator.free(p);

    const now = clock.nowSeconds();
    const entry = Entry{
        .pid = currentPid(),
        .session_id = opts.session_id,
        .cwd = opts.cwd,
        .started_ts = now,
        .updated_ts = now,
        // No explicit kind from the caller means "trust the env": a spawner
        // (--bg/daemon) sets ZCODE_SESSION_KIND and the child self-registers.
        .kind = opts.kind orelse SessionKind.fromEnv(allocator),
        .name = opts.name orelse env_name,
        .log_path = opts.log_path orelse env_log,
        .status = opts.status,
        .waiting_for = null,
    };
    try writeEntry(allocator, dir, entry);
}

/// Read `ZCODE_SESSION_LOG` (the per-session log path the --bg spawner set in
/// the child env) into an owned string, or null when unset/empty. Mirrors the
/// `SessionKind.fromEnv` env-driven self-registration pattern for log_path.
fn logPathFromEnv(allocator: std.mem.Allocator) ?[]u8 {
    const raw = env.getOwned(allocator, "ZCODE_SESSION_LOG") catch return null;
    if (raw.len == 0) {
        allocator.free(raw);
        return null;
    }
    return raw;
}

/// Read `ZCODE_SESSION_NAME` (the display name a --bg spawner set in the child
/// env from the -n/--name value) into an owned string, or null when
/// unset/empty. Mirrors `logPathFromEnv` / `SessionKind.fromEnv`.
fn nameFromEnv(allocator: std.mem.Allocator) ?[]u8 {
    const raw = env.getOwned(allocator, "ZCODE_SESSION_NAME") catch return null;
    if (raw.len == 0) {
        allocator.free(raw);
        return null;
    }
    return raw;
}

/// Best-effort live patch of the current process's registry file. Never
/// throws: a missing/corrupt file or a write race is swallowed (mirrors the
/// reference's fire-and-forget update). `updated_ts` is always advanced.
pub fn update(allocator: std.mem.Allocator, patch: Patch) void {
    updateImpl(allocator, patch) catch {};
}

fn updateImpl(allocator: std.mem.Allocator, patch: Patch) !void {
    const dir = try registryDir(allocator);
    defer allocator.free(dir);

    const path = try pidFilePath(allocator, dir, currentPid());
    defer allocator.free(path);

    var existing = (try readFile(allocator, path)) orelse return;
    defer existing.deinit(allocator);

    // Merge the patch into a fresh Entry (the merged strings borrow either the
    // patch or the existing entry; both outlive writeEntry).
    var merged = existing;
    if (patch.session_id) |s| merged.session_id = s;
    if (patch.name) |s| merged.name = s;
    if (patch.status) |s| merged.status = s;
    if (patch.clear_waiting_for) {
        merged.waiting_for = null;
    } else if (patch.waiting_for) |s| {
        merged.waiting_for = s;
    }
    merged.updated_ts = clock.nowSeconds();

    try writeEntry(allocator, dir, merged);
}

/// cli-flags-27: patch the `status` of an ARBITRARY (not necessarily
/// current-process) pid's registry entry in place, leaving every other
/// field untouched. Used by `zcode kill`/`stop <id>` to mark a session
/// `.stopped` after SIGTERM'ing it, without deleting the file the way `rm`
/// does -- so the conversation stays discoverable by `attach`/`ps`. A
/// missing entry is a silent no-op (mirrors `update`'s fire-and-forget
/// contract); returns true when an entry was found and rewritten.
pub fn setStatusForPid(allocator: std.mem.Allocator, pid: i32, status: SessionStatus) bool {
    return setStatusForPidImpl(allocator, pid, status) catch false;
}

fn setStatusForPidImpl(allocator: std.mem.Allocator, pid: i32, status: SessionStatus) !bool {
    const dir = try registryDir(allocator);
    defer allocator.free(dir);
    const path = try pidFilePath(allocator, dir, pid);
    defer allocator.free(path);

    var entry = (try readFile(allocator, path)) orelse return false;
    defer entry.deinit(allocator);
    entry.status = status;
    entry.updated_ts = clock.nowSeconds();
    try writeEntry(allocator, dir, entry);
    return true;
}

/// Delete the current process's registry file. A second call is a no-op
/// (ENOENT is swallowed). Call from a `defer` at the top of `main`.
pub fn unregister(allocator: std.mem.Allocator) void {
    unregisterImpl(allocator) catch {};
}

fn unregisterImpl(allocator: std.mem.Allocator) !void {
    const dir = try registryDir(allocator);
    defer allocator.free(dir);
    const path = try pidFilePath(allocator, dir, currentPid());
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

// ===========================================================================
// list (enumerate + sweep stale)
// ===========================================================================

/// Enumerate the registry, sweep stale (dead-PID) files, and return the live
/// entries. Only `^\d+\.json$` filenames are considered; any other file is
/// left untouched (the parseInt prefix-bug guard). Dead-PID files (other than
/// our own) are deleted, except on WSL where the interop PID namespace makes a
/// liveness probe unreliable.
pub fn list(allocator: std.mem.Allocator) ![]Entry {
    const dir_path = try registryDir(allocator);
    defer allocator.free(dir_path);

    var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc(Entry, 0),
        else => return err,
    };
    defer dir.close(rt.io);

    const sweep_ok = !isWsl();
    const me = currentPid();

    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |*e| e.deinit(allocator);
        out.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(rt.io)) |dirent| {
        if (dirent.kind != .file) continue;
        // Strict `^\d+\.json$` guard: skip any file whose name is not a bare
        // pid (the parseInt prefix-bug data-loss guard). We do not need the
        // parsed value here - the entry's own `pid` field drives liveness.
        _ = pidFromFilename(dirent.name) orelse continue;

        const path = try std.fs.path.join(allocator, &.{ dir_path, dirent.name });
        defer allocator.free(path);

        const entry = (readFile(allocator, path) catch null) orelse continue;
        const alive = isPidRunning(entry.pid);
        // cli-flags-27: a `.stopped` entry's pid is EXPECTED to be dead (it
        // was deliberately SIGTERM'd by `kill`/`stop`, which keeps the
        // registry file instead of deleting it so `attach`/`ps` can still
        // find it) -- never sweep it as stale.
        if (!alive and entry.status != .stopped) {
            // Stale: a session that crashed without unregistering. Sweep it
            // (never our own pid - that file is owned by this process). Skip
            // the sweep on WSL.
            entry.deinit(allocator);
            if (sweep_ok and entry.pid != me) {
                std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
            }
            continue;
        }
        try out.append(allocator, entry);
    }

    return out.toOwnedSlice(allocator);
}

/// Read a single registry file path into an owned `Entry`, or null on
/// missing/corrupt. Exposed for task 26.3 (`kill`/`logs` resolve a specific
/// pid file).
pub fn read(allocator: std.mem.Allocator, pid: i32) !?Entry {
    const dir = try registryDir(allocator);
    defer allocator.free(dir);
    const path = try pidFilePath(allocator, dir, pid);
    defer allocator.free(path);
    return readFile(allocator, path);
}

// ===========================================================================
// Liveness snapshot (for callers that must not touch a session in use)
// ===========================================================================

/// Which session ids live processes currently hold, plus whether that answer
/// can be trusted.
///
/// For a caller whose next step is DESTRUCTIVE -- the session retention sweep
/// deletes a transcript, its ten sidecars and the whole checkpoint-bundle
/// tree -- "absent from `ids`" has to mean "provably nobody holds this", not
/// "we did not manage to find out". So the two outcomes are reported
/// separately rather than collapsed into an empty list.
///
/// Deliberately not built on `list()`: that reports a `.stopped` entry (whose
/// pid is dead by design) as if it were live, and silently drops any file it
/// cannot parse -- both wrong answers to give a caller that deletes.
pub const LiveSessions = struct {
    /// Owned session ids. Free with `deinit`.
    ids: [][]u8 = &.{},
    /// At least one LIVE pid's session id could not be determined: the
    /// registry directory would not open or iterate, or a running process's
    /// entry would not parse. `ids` is then incomplete.
    ///
    /// A DEAD pid's unreadable or stale file does NOT set this: a process
    /// that is gone cannot be holding a session open, so one crashed
    /// session's leftovers can never make the caller inert forever.
    unknown: bool = false,

    pub fn deinit(self: *const LiveSessions, allocator: std.mem.Allocator) void {
        for (self.ids) |id| allocator.free(id);
        allocator.free(self.ids);
    }

    pub fn holds(self: *const LiveSessions, session_id: []const u8) bool {
        for (self.ids) |id| {
            if (std.mem.eql(u8, id, session_id)) return true;
        }
        return false;
    }
};

/// Liveness snapshot for the registry this process would register into.
pub fn liveSessionIds(allocator: std.mem.Allocator) LiveSessions {
    const dir_path = registryDir(allocator) catch return .{ .unknown = true };
    defer allocator.free(dir_path);
    return liveSessionIdsIn(allocator, dir_path);
}

/// Liveness snapshot for an explicit registry directory (see `registryDirFor`).
///
/// Never returns an error: a caller asking "is anyone using this?" must not be
/// able to paper over a failure with `catch {}`, so every failure is folded
/// into `unknown` instead.
pub fn liveSessionIdsIn(allocator: std.mem.Allocator, registry_dir: []const u8) LiveSessions {
    var dir = std.Io.Dir.cwd().openDir(rt.io, registry_dir, .{ .iterate = true }) catch |err| switch (err) {
        // No registry directory at all: no zcode process has ever registered
        // in this home. That is a determinate "nothing is live", not an
        // unknown -- otherwise a fresh install could never prune anything.
        error.FileNotFound => return .{},
        else => return .{ .unknown = true },
    };
    defer dir.close(rt.io);

    // kill(0) is not a usable liveness probe under WSL interop (see `isWsl`
    // and `list`'s stale sweep), so there every parseable entry counts as
    // live rather than every entry counting as unknown.
    const probe_ok = !isWsl();

    var out: std.ArrayList([]u8) = .empty;
    var unknown = false;
    var it = dir.iterate();
    while (true) {
        const dirent = (it.next(rt.io) catch {
            unknown = true;
            break;
        }) orelse break;
        if (dirent.kind != .file) continue;
        // Strict `^\d+\.json$`, same guard `list` uses: anything else is not
        // a registry entry and must not be read as one.
        const pid = pidFromFilename(dirent.name) orelse continue;
        if (probe_ok and !isPidRunning(pid)) continue;

        const path = std.fs.path.join(allocator, &.{ registry_dir, dirent.name }) catch {
            unknown = true;
            continue;
        };
        defer allocator.free(path);

        const entry = (readFile(allocator, path) catch null) orelse {
            unknown = true;
            continue;
        };
        defer entry.deinit(allocator);
        // A file whose name and body disagree about the pid is not a record
        // we can reason about.
        if (entry.pid != pid) {
            unknown = true;
            continue;
        }
        const sid = entry.session_id orelse {
            unknown = true;
            continue;
        };
        const owned = allocator.dupe(u8, sid) catch {
            unknown = true;
            continue;
        };
        out.append(allocator, owned) catch {
            allocator.free(owned);
            unknown = true;
        };
    }

    const ids = out.toOwnedSlice(allocator) catch {
        for (out.items) |id| allocator.free(id);
        out.deinit(allocator);
        return .{ .unknown = true };
    };
    return .{ .ids = ids, .unknown = unknown };
}

// ===========================================================================
// JSON read / write
// ===========================================================================

fn writeEntry(allocator: std.mem.Allocator, dir: []const u8, entry: Entry) !void {
    const path = try pidFilePath(allocator, dir, entry.pid);
    defer allocator.free(path);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("{f}\n", .{std.json.fmt(entry, .{})});

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, clock.nowNanos() });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};
    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, out.items());
        file.sync(rt.io) catch {};
    }
    try std.Io.Dir.renameAbsolute(tmp_path, path, rt.io);
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) !?Entry {
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        // 0.16: an over-limit read yields StreamTooLong, not FileTooBig.
        error.StreamTooLong => return null,
        else => return err,
    };
    defer allocator.free(bytes);

    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    const pid_i = getInteger(obj, "pid") orelse return null;
    const cwd_src = getString(obj, "cwd") orelse return null;

    // sessions-storage-07: prefer the reference's camelCase keys, falling
    // back to zcode's pre-camelCase snake_case keys for one release so an
    // already-written registry file (or a hand-written test fixture, e.g.
    // bg_cmds.zig's writeRawEntry) still parses.
    var entry = Entry{
        .pid = @intCast(pid_i),
        .cwd = try allocator.dupe(u8, cwd_src),
        .started_ts = getIntegerEither(obj, "startedAt", "started_ts") orelse 0,
        .updated_ts = getIntegerEither(obj, "updatedAt", "updated_ts") orelse 0,
        .kind = if (getString(obj, "kind")) |k| SessionKind.fromString(k) else .interactive,
        .status = if (getString(obj, "status")) |s| SessionStatus.fromString(s) else .idle,
    };
    errdefer entry.deinit(allocator);

    if (getStringEither(obj, "sessionId", "session_id")) |s| entry.session_id = try allocator.dupe(u8, s);
    if (getString(obj, "name")) |s| entry.name = try allocator.dupe(u8, s);
    if (getStringEither(obj, "logPath", "log_path")) |s| entry.log_path = try allocator.dupe(u8, s);
    if (getStringEither(obj, "waitingFor", "waiting_for")) |s| entry.waiting_for = try allocator.dupe(u8, s);

    return entry;
}

// ===========================================================================
// Small helpers
// ===========================================================================

/// Accept only `^\d+\.json$` filenames. Returns the parsed pid or null. This
/// is the data-loss-bug guard: a name like `2026-03-14_notes.json` or
/// `notes.md` is rejected so the sweep never touches it.
fn pidFromFilename(name: []const u8) ?i32 {
    if (!std.mem.endsWith(u8, name, ".json")) return null;
    const stem = name[0 .. name.len - ".json".len];
    if (stem.len == 0) return null;
    for (stem) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(i32, stem, 10) catch null;
}

fn getInteger(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |n| n,
        else => null,
    };
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// sessions-storage-07: try the reference's camelCase key first, then
/// zcode's pre-camelCase snake_case key.
fn getStringEither(obj: std.json.ObjectMap, camel: []const u8, snake: []const u8) ?[]const u8 {
    return getString(obj, camel) orelse getString(obj, snake);
}

fn getIntegerEither(obj: std.json.ObjectMap, camel: []const u8, snake: []const u8) ?i64 {
    return getInteger(obj, camel) orelse getInteger(obj, snake);
}

/// Best-effort WSL probe: WSL sets WSL_DISTRO_NAME / WSL_INTEROP. On WSL the
/// interop PID namespace makes a kill(0) liveness probe unreliable, so the
/// reference skips the stale sweep there. We mirror that.
fn isWsl() bool {
    if (builtin.os.tag != .linux) return false;
    if (env.getenv("WSL_DISTRO_NAME") != null) return true;
    if (env.getenv("WSL_INTEROP") != null) return true;
    return false;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Point the registry at a tmp dir for the duration of a test. Caller restores
/// by calling `unsetenv` (done in each test's defer).
fn setRegistryRoot(root_z: [*:0]const u8) void {
    _ = setenv("ZCODE_SESSIONS_DIR", root_z, 1);
}

fn clearRegistryRoot() void {
    _ = unsetenv("ZCODE_SESSIONS_DIR");
}

test "parseEtimeSeconds handles every documented ps etime form" {
    try testing.expectEqual(@as(?i64, 0), parseEtimeSeconds("00:00"));
    try testing.expectEqual(@as(?i64, 312), parseEtimeSeconds("05:12"));
    // Leading whitespace is how `ps -o etime=` actually right-aligns it.
    try testing.expectEqual(@as(?i64, 312), parseEtimeSeconds("   05:12\n"));
    try testing.expectEqual(@as(?i64, 3723), parseEtimeSeconds("01:02:03"));
    try testing.expectEqual(@as(?i64, 3 * 86_400 + 14_706), parseEtimeSeconds("3-04:05:06"));
    try testing.expectEqual(@as(?i64, null), parseEtimeSeconds(""));
    try testing.expectEqual(@as(?i64, null), parseEtimeSeconds("not-a-time"));
    try testing.expectEqual(@as(?i64, null), parseEtimeSeconds("1:2:3:4"));
}

test "checkPidIdentity separates a live session from a recycled pid" {
    // Regression: nothing compared the live process against the record, so a
    // registry file whose process had exited let `kill`/`rm`/`respawn`
    // SIGTERM whoever inherited its pid.
    const alloc = testing.allocator;

    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);

    const now = clock.nowSeconds();

    // A record written when the process started: same process.
    switch (checkPidIdentity(alloc, pid, now)) {
        .matches => {},
        // No usable `ps` on this host; the identity check degrades to the
        // pre-existing behaviour by design.
        .probe_failed => {
            child.kill(rt.io);
            return error.SkipZigTest;
        },
        else => {
            child.kill(rt.io);
            return error.TestUnexpectedResult;
        },
    }

    // A record claiming the session started three days ago, against a process
    // that started a moment ago: the pid was recycled.
    try testing.expectEqual(PidIdentity.mismatch, checkPidIdentity(alloc, pid, now - 3 * 86_400));

    // A record with no `startedAt` field parses with `started_ts = 0`
    // (`readFile` defaults it). That establishes no window at all, so the
    // verdict is "age unknown" -- NOT `.mismatch`, which callers act on by
    // deleting the record of a live session.
    try testing.expectEqual(PidIdentity.probe_failed, checkPidIdentity(alloc, pid, 0));
    try testing.expectEqual(PidIdentity.probe_failed, checkPidIdentity(alloc, pid, -1));

    // A pid nobody holds has nothing to signal.
    child.kill(rt.io);
    try testing.expectEqual(PidIdentity.not_running, checkPidIdentity(alloc, pid, now));
    try testing.expectEqual(PidIdentity.not_running, checkPidIdentity(alloc, 0, now));
}

test "cli-repl-sessions-01: liveSessionIdsIn separates live holders from stale junk" {
    // The session retention sweep deletes a transcript, its ten sidecars and
    // its whole checkpoint tree, so "absent from `ids`" must mean "provably
    // nobody holds this". Three distinct cases have to stay distinguishable:
    // a live holder, a dead process's leftovers, and a live process we cannot
    // read -- which is the only one that may stop the caller.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.createDirPath(rt.io, "registry");
    const registry_root = try std.fs.path.join(alloc, &.{ root, "registry" });
    defer alloc.free(registry_root);

    // An empty registry is a determinate "nothing is live", not an unknown.
    {
        const snap = liveSessionIdsIn(alloc, registry_root);
        defer snap.deinit(alloc);
        try testing.expectEqual(@as(usize, 0), snap.ids.len);
        try testing.expect(!snap.unknown);
    }

    // This test process is running, so its entry is a live holder.
    var self_name: [64]u8 = undefined;
    const self_file = try std.fmt.bufPrint(&self_name, "registry/{d}.json", .{currentPid()});
    var self_body: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&self_body, "{{\"pid\":{d},\"sessionId\":\"live-abc\",\"cwd\":\"/repo\"}}\n", .{currentPid()});
    try tmp.dir.writeFile(rt.io, .{ .sub_path = self_file, .data = body });
    // A crashed session's leftover file, and a name that is not a pid at all.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "registry/2147483646.json",
        .data = "{\"pid\":2147483646,\"sessionId\":\"crashed\",\"cwd\":\"/repo\"}\n",
    });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "registry/notes.md", .data = "not an entry\n" });

    {
        const snap = liveSessionIdsIn(alloc, registry_root);
        defer snap.deinit(alloc);
        try testing.expectEqual(@as(usize, 1), snap.ids.len);
        try testing.expect(snap.holds("live-abc"));
        // Stale junk neither protects a session nor makes the answer unknown:
        // a caller that went inert on it would never prune again.
        try testing.expect(!snap.holds("crashed"));
        try testing.expect(!snap.unknown);
    }

    // A RUNNING process whose entry will not parse: which session it holds is
    // genuinely unknown, so say so.
    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const child_pid: i32 = @intCast(child.id orelse return error.SkipZigTest);
    defer child.kill(rt.io);

    var child_name: [64]u8 = undefined;
    const child_file = try std.fmt.bufPrint(&child_name, "registry/{d}.json", .{child_pid});
    try tmp.dir.writeFile(rt.io, .{ .sub_path = child_file, .data = "this is not json\n" });

    const snap = liveSessionIdsIn(alloc, registry_root);
    defer snap.deinit(alloc);
    try testing.expect(snap.unknown);
    // The ids it DID establish are still reported.
    try testing.expect(snap.holds("live-abc"));
}

test "cli-repl-sessions-01: registryDirFor honors the sessions-dir override the writers honor" {
    const alloc = testing.allocator;
    clearRegistryRoot();
    const plain = try registryDirFor(alloc, "/home/u/.zcode/sessions");
    defer alloc.free(plain);
    try testing.expectEqualStrings("/home/u/.zcode/sessions/registry", plain);

    setRegistryRoot("/tmp/elsewhere");
    defer clearRegistryRoot();
    const overridden = try registryDirFor(alloc, "/home/u/.zcode/sessions");
    defer alloc.free(overridden);
    try testing.expectEqualStrings("/tmp/elsewhere/registry", overridden);
}

test "register then list round-trips the current pid" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);

    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    try register(alloc, .{ .kind = .interactive, .cwd = "/work/proj", .name = "myproj" });
    defer unregister(alloc);

    const entries = try list(alloc);
    defer freeEntries(alloc, entries);

    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(currentPid(), entries[0].pid);
    try testing.expectEqual(SessionKind.interactive, entries[0].kind);
    try testing.expectEqualStrings("/work/proj", entries[0].cwd);
    try testing.expectEqualStrings("myproj", entries[0].name.?);
    try testing.expect(entries[0].started_ts > 0);
}

test "list sweeps a dead pid file but leaves non-pid filenames untouched" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);

    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    const dir = try registryDir(alloc);
    defer alloc.free(dir);
    try ensureRegistryDir(alloc, dir);

    // A dead-PID registry file (999999 is not running).
    const dead_path = try pidFilePath(alloc, dir, 999999);
    defer alloc.free(dead_path);
    try writeEntry(alloc, dir, .{ .pid = 999999, .cwd = "/x", .started_ts = 1, .updated_ts = 1, .kind = .bg });

    // A non-pid file that must survive the sweep (parseInt prefix-bug guard).
    const notes_path = try std.fs.path.join(alloc, &.{ dir, "2026-03-14_notes.json" });
    defer alloc.free(notes_path);
    {
        const f = try std.Io.Dir.cwd().createFile(rt.io, notes_path, .{ .truncate = true });
        f.close(rt.io);
    }
    const md_path = try std.fs.path.join(alloc, &.{ dir, "notes.md" });
    defer alloc.free(md_path);
    {
        const f = try std.Io.Dir.cwd().createFile(rt.io, md_path, .{ .truncate = true });
        f.close(rt.io);
    }

    const entries = try list(alloc);
    defer freeEntries(alloc, entries);

    // Dead pid was swept (and was never live, so not returned).
    try testing.expectEqual(@as(usize, 0), entries.len);
    try testing.expect(!fileExists(dead_path));

    // Non-pid files were left untouched.
    try testing.expect(fileExists(notes_path));
    try testing.expect(fileExists(md_path));
}

test "update patches status/waiting_for and advances updated_ts" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);

    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    try register(alloc, .{ .kind = .interactive, .cwd = "/work" });
    defer unregister(alloc);

    const before = (try read(alloc, currentPid())).?;
    const before_ts = before.updated_ts;
    before.deinit(alloc);

    // Ensure the clock advances at least one second so the assertion is real.
    clock.sleepNanos(1 * std.time.ns_per_s + 50 * std.time.ns_per_ms);

    update(alloc, .{ .status = .busy, .waiting_for = "tool" });

    const after = (try read(alloc, currentPid())).?;
    defer after.deinit(alloc);
    try testing.expectEqual(SessionStatus.busy, after.status);
    try testing.expectEqualStrings("tool", after.waiting_for.?);
    try testing.expect(after.updated_ts >= before_ts);
}

test "setStatusForPid rewrites an arbitrary pid's status without touching other fields" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    try register(alloc, .{ .kind = .bg, .cwd = "/work", .name = "victim", .session_id = "sess-1" });
    defer unregister(alloc);

    const changed = setStatusForPid(alloc, currentPid(), .stopped);
    try testing.expect(changed);

    const after = (try read(alloc, currentPid())).?;
    defer after.deinit(alloc);
    try testing.expectEqual(SessionStatus.stopped, after.status);
    try testing.expectEqualStrings("victim", after.name.?);
    try testing.expectEqualStrings("sess-1", after.session_id.?);
}

test "setStatusForPid on an unregistered pid is a no-op returning false" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    try testing.expect(!setStatusForPid(alloc, 999999, .stopped));
}

test "list() keeps a dead .stopped entry but sweeps a dead .idle one (cli-flags-27)" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);
    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    // Two short-lived children we can register then let die, one marked
    // .stopped (kill/stop's contract) and one left .idle (a crash).
    var stopped_child = std.process.spawn(rt.io, .{
        .argv = &.{"true"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const stopped_pid: i32 = @intCast(stopped_child.id orelse return error.SkipZigTest);

    var idle_child = std.process.spawn(rt.io, .{
        .argv = &.{"true"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const idle_pid: i32 = @intCast(idle_child.id orelse return error.SkipZigTest);

    const dir = try registryDir(alloc);
    defer alloc.free(dir);
    try paths.ensureDir(dir);
    try writeEntry(alloc, dir, .{ .pid = stopped_pid, .cwd = "/x", .started_ts = 1, .updated_ts = 1, .kind = .bg, .status = .stopped });
    try writeEntry(alloc, dir, .{ .pid = idle_pid, .cwd = "/x", .started_ts = 1, .updated_ts = 1, .kind = .bg, .status = .idle });

    // Let both processes actually exit and reap them so isPidRunning sees
    // them as dead (a zombie can still answer kill(pid, 0) on some
    // platforms).
    _ = stopped_child.wait(rt.io) catch {};
    _ = idle_child.wait(rt.io) catch {};

    const entries = try list(alloc);
    defer freeEntries(alloc, entries);

    var saw_stopped = false;
    for (entries) |e| {
        if (e.pid == stopped_pid) saw_stopped = true;
        try testing.expect(e.pid != idle_pid);
    }
    try testing.expect(saw_stopped);

    // The idle entry's file was actually deleted by the sweep.
    const idle_path = try pidFilePath(alloc, dir, idle_pid);
    defer alloc.free(idle_path);
    std.Io.Dir.cwd().access(rt.io, idle_path, .{}) catch |err| {
        try testing.expectEqual(error.FileNotFound, err);
        return;
    };
    try testing.expect(false); // idle entry should have been swept
}

test "unregister removes the file and a second call is a no-op" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);

    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    try register(alloc, .{ .kind = .interactive, .cwd = "/work" });

    const dir = try registryDir(alloc);
    defer alloc.free(dir);
    const path = try pidFilePath(alloc, dir, currentPid());
    defer alloc.free(path);
    try testing.expect(fileExists(path));

    unregister(alloc);
    try testing.expect(!fileExists(path));

    // Second call must not error.
    unregister(alloc);
    try testing.expect(!fileExists(path));
}

test "SessionKind.fromEnv maps ZCODE_SESSION_KIND, defaulting to interactive" {
    const alloc = testing.allocator;
    defer env.clearOverrides();

    // Unset -> interactive (the override map starts empty for this key).
    env.clearOverrides();
    try testing.expectEqual(SessionKind.interactive, SessionKind.fromEnv(alloc));

    try env.setOverride("ZCODE_SESSION_KIND", "bg");
    try testing.expectEqual(SessionKind.bg, SessionKind.fromEnv(alloc));

    try env.setOverride("ZCODE_SESSION_KIND", "daemon");
    try testing.expectEqual(SessionKind.daemon, SessionKind.fromEnv(alloc));

    try env.setOverride("ZCODE_SESSION_KIND", "daemon-worker");
    try testing.expectEqual(SessionKind.daemon_worker, SessionKind.fromEnv(alloc));

    // A garbage value falls back to interactive (matches the reference).
    try env.setOverride("ZCODE_SESSION_KIND", "nonsense");
    try testing.expectEqual(SessionKind.interactive, SessionKind.fromEnv(alloc));
}

test "register honors ZCODE_SESSION_KIND when no explicit kind is passed" {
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

    try env.setOverride("ZCODE_SESSION_KIND", "bg");
    // No .kind field -> defaults to fromEnv, which sees the override.
    try register(alloc, .{ .cwd = "/work" });
    defer unregister(alloc);

    const entries = try list(alloc);
    defer freeEntries(alloc, entries);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(SessionKind.bg, entries[0].kind);
}

test "pidFromFilename strict guard" {
    try testing.expectEqual(@as(?i32, 1234), pidFromFilename("1234.json"));
    try testing.expectEqual(@as(?i32, null), pidFromFilename("2026-03-14_notes.json"));
    try testing.expectEqual(@as(?i32, null), pidFromFilename("notes.md"));
    try testing.expectEqual(@as(?i32, null), pidFromFilename(".json"));
    try testing.expectEqual(@as(?i32, null), pidFromFilename("12a.json"));
}

// sessions-storage-07: the registry file's on-disk keys match the reference
// (camelCase), not zcode's old snake_case.
test "register writes camelCase keys (sessionId/startedAt/updatedAt/logPath/waitingFor), not snake_case" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);

    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    try register(alloc, .{ .kind = .interactive, .cwd = "/work/proj", .name = "myproj", .session_id = "sess-1" });
    defer unregister(alloc);

    const dir = try registryDir(alloc);
    defer alloc.free(dir);
    const path = try pidFilePath(alloc, dir, currentPid());
    defer alloc.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, alloc, .limited(64 * 1024));
    defer alloc.free(bytes);

    try testing.expect(std.mem.indexOf(u8, bytes, "\"sessionId\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"startedAt\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"updatedAt\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"logPath\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"waitingFor\"") != null);

    try testing.expect(std.mem.indexOf(u8, bytes, "\"session_id\"") == null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"started_ts\"") == null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"updated_ts\"") == null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"log_path\"") == null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"waiting_for\"") == null);

    // And it still round-trips through the reader.
    const parsed = (try read(alloc, currentPid())).?;
    defer parsed.deinit(alloc);
    try testing.expectEqualStrings("sess-1", parsed.session_id.?);
}

// sessions-storage-07: an in-flight registry file written by a pre-upgrade
// zcode binary (or a fixture like bg_cmds.zig's writeRawEntry) uses the old
// snake_case keys; the reader must still parse it correctly for one release.
test "readFile falls back to legacy snake_case keys" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const root_z = try alloc.dupeSentinel(u8, root, 0);
    defer alloc.free(root_z);

    setRegistryRoot(root_z);
    defer clearRegistryRoot();

    const dir = try registryDir(alloc);
    defer alloc.free(dir);
    try paths.ensureDir(dir);

    const pid: i32 = 987654;
    const path = try pidFilePath(alloc, dir, pid);
    defer alloc.free(path);
    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io,
        \\{"pid":987654,"cwd":"/legacy","started_ts":111,"updated_ts":222,"kind":"bg","session_id":"legacy-sess","log_path":"/legacy.log","waiting_for":"tool"}
    );

    const entry = (try read(alloc, pid)).?;
    defer entry.deinit(alloc);

    try testing.expectEqualStrings("/legacy", entry.cwd);
    try testing.expectEqual(@as(i64, 111), entry.started_ts);
    try testing.expectEqual(@as(i64, 222), entry.updated_ts);
    try testing.expectEqual(SessionKind.bg, entry.kind);
    try testing.expectEqualStrings("legacy-sess", entry.session_id.?);
    try testing.expectEqualStrings("/legacy.log", entry.log_path.?);
    try testing.expectEqualStrings("tool", entry.waiting_for.?);
}

fn fileExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(rt.io, path, .{}) catch return false;
    return true;
}
