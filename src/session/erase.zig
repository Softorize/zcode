//! Erasure of conversation data: `zcode session delete`, `zcode project
//! purge`, and the global half of the retention sweep.
//!
//! The inventory is one list, here, so the three paths cannot drift apart.
//! For one session id, zcode keeps:
//!
//!   * the transcript `<bucket>/<id>.jsonl` (in its project bucket, the
//!     legacy flat `sessions/` dir, or a `subagents/` folder) and every
//!     `Store.SIDECAR_SUFFIXES` file beside it;
//!   * checkpoint bundles and workspace captures, `checkpoints/<id>/`;
//!   * large tool output, `sessions/<id>.artifacts/` (tool artifacts, WebFetch
//!     binaries, and Bash spill files written while the session ran);
//!   * the session-memory notes, `sessions/session-memory/<id>.md`;
//!   * the cost sidecar, `session_cost/<id>.json`;
//!   * share bundles made from it, `shares/*.json` naming it as source;
//!   * its prompt-history lines in `history.jsonl` -- lines typed in the
//!     session's project that match one of its prompts or fall inside the
//!     span of its turns;
//!   * Bash spill files written by 0.12.117 and earlier, which were not kept
//!     per session: `tool-results/shell-<unix-time>-*.txt` inside that span.
//!
//! What is NOT erased here, by design: the HMAC-chained audit log
//! (`logs/audit-*.jsonl`), which has its own retention (`audit_retention_days`)
//! and cannot be edited without breaking the chain; and the aggregate
//! `cost_log.jsonl`, which holds no content (timestamps, model names, token
//! counts) and is cleared by `--all` and by retention.

const std = @import("std");
const rt = @import("zcode_runtime");
const store_mod = @import("store.zig");
const at_rest = @import("at_rest.zig");
const repl_history = @import("../cli/repl_history.zig");
const kairos_lock = @import("../core/kairos_lock.zig");
const clock = @import("../core/clock.zig");

const Store = store_mod.Store;

pub const Report = struct {
    sessions: usize = 0,
    files: usize = 0,
    history_entries: usize = 0,
    spared_live: usize = 0,
    errors: usize = 0,
    /// A transcript could not be read, so its prompt-history lines could not
    /// be told apart from others typed in the same project.
    unattributed_history: usize = 0,
};

/// Slack around a session's first and last turn when attributing history
/// lines and legacy spill files to it. A prompt is logged a moment before its
/// turn is recorded.
const window_slack_secs: i64 = 5;

fn deleteFileCounted(path: []const u8, report: *Report) void {
    std.Io.Dir.cwd().deleteFile(rt.io, path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            report.errors += 1;
            return;
        },
    };
    report.files += 1;
}

fn deleteTreeCounted(path: []const u8, report: *Report) void {
    if (std.Io.Dir.cwd().access(rt.io, path, .{})) |_| {} else |_| return;
    std.Io.Dir.cwd().deleteTree(rt.io, path) catch {
        report.errors += 1;
        return;
    };
    report.files += 1;
}

/// What a session's own transcript says about where and when it ran.
const Span = struct {
    project: ?[]u8 = null,
    prompts: std.ArrayListUnmanaged([]u8) = .empty,
    first_ts: ?i64 = null,
    last_ts: ?i64 = null,
    readable: bool = false,

    fn deinit(self: *Span, allocator: std.mem.Allocator) void {
        if (self.project) |p| allocator.free(p);
        for (self.prompts.items) |p| allocator.free(p);
        self.prompts.deinit(allocator);
    }

    fn covers(self: *const Span, ts: i64) bool {
        const a = self.first_ts orelse return false;
        const b = self.last_ts orelse return false;
        return ts >= a - window_slack_secs and ts <= b + window_slack_secs;
    }
};

fn spanOf(allocator: std.mem.Allocator, store: *Store, session_id: []const u8) Span {
    var span: Span = .{};
    if (store.readOrigin(session_id) catch null) |o| span.project = o;

    const saved_partial = store.allow_partial;
    const saved_quiet = store.integrity_quiet;
    store.allow_partial = true;
    store.integrity_quiet = true;
    defer {
        store.allow_partial = saved_partial;
        store.integrity_quiet = saved_quiet;
    }
    var loaded = store.load(session_id) catch return span;
    defer loaded.deinit(allocator);
    span.readable = loaded.history.len > 0 or loaded.integrity.undecryptable == 0;
    if (span.project == null and loaded.origin_cwd.len > 0) span.project = allocator.dupe(u8, loaded.origin_cwd) catch null;
    for (loaded.history) |turn| {
        span.first_ts = if (span.first_ts) |f| @min(f, turn.timestamp) else turn.timestamp;
        span.last_ts = if (span.last_ts) |l| @max(l, turn.timestamp) else turn.timestamp;
        if (turn.role != .user) continue;
        const t = std.mem.trim(u8, turn.content, " \t\r\n");
        if (t.len == 0) continue;
        const copy = allocator.dupe(u8, t) catch continue;
        span.prompts.append(allocator, copy) catch allocator.free(copy);
    }
    return span;
}

/// Every directory a session's transcript can live in: the legacy flat dir
/// and each project bucket (each with its `subagents/` folder).
fn bucketDirs(allocator: std.mem.Allocator, store: *Store) !std.ArrayListUnmanaged([]u8) {
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |d| allocator.free(d);
        out.deinit(allocator);
    }
    try out.append(allocator, try allocator.dupe(u8, store.sessions_dir));
    try out.append(allocator, try std.fs.path.join(allocator, &.{ store.sessions_dir, Store.SUBAGENT_DIR_NAME }));
    const projects = try std.fs.path.join(allocator, &.{ store.zcode_home, "projects" });
    defer allocator.free(projects);
    var dir = std.Io.Dir.cwd().openDir(rt.io, projects, .{ .iterate = true }) catch return out;
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (it.next(rt.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        try out.append(allocator, try std.fs.path.join(allocator, &.{ projects, entry.name }));
        try out.append(allocator, try std.fs.path.join(allocator, &.{ projects, entry.name, Store.SUBAGENT_DIR_NAME }));
    }
    return out;
}

fn freeDirs(allocator: std.mem.Allocator, dirs: *std.ArrayListUnmanaged([]u8)) void {
    for (dirs.items) |d| allocator.free(d);
    dirs.deinit(allocator);
}

/// Does anything of `session_id` exist on disk?
pub fn sessionExists(allocator: std.mem.Allocator, store: *Store, session_id: []const u8) bool {
    store_mod.validateSessionId(session_id) catch return false;
    var dirs = bucketDirs(allocator, store) catch return false;
    defer freeDirs(allocator, &dirs);
    for (dirs.items) |d| {
        const p = std.fmt.allocPrint(allocator, "{s}/{s}.jsonl", .{ d, session_id }) catch return false;
        defer allocator.free(p);
        if (std.Io.Dir.cwd().access(rt.io, p, .{})) |_| return true else |_| {}
    }
    const cp = std.fs.path.join(allocator, &.{ store.zcode_home, "checkpoints", session_id }) catch return false;
    defer allocator.free(cp);
    if (std.Io.Dir.cwd().access(rt.io, cp, .{})) |_| return true else |_| {}
    return false;
}

/// Erase every trace of `session_id` listed in the module comment. A session
/// another zcode process holds open is left alone and counted in
/// `spared_live`. Fails with `error.SessionNotFound` when nothing of it
/// exists.
pub fn eraseSession(allocator: std.mem.Allocator, store: *Store, session_id: []const u8, report: *Report) !void {
    try store_mod.validateSessionId(session_id);
    if (!sessionExists(allocator, store, session_id)) return error.SessionNotFound;
    if (store.isSessionLive(session_id)) {
        report.spared_live += 1;
        return;
    }

    // Learn where and when it ran BEFORE the transcript goes: that is what
    // attributes prompt-history lines and legacy spill files to it.
    var span = spanOf(allocator, store, session_id);
    defer span.deinit(allocator);

    var dirs = try bucketDirs(allocator, store);
    defer freeDirs(allocator, &dirs);
    for (dirs.items) |d| {
        const base = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ d, session_id });
        defer allocator.free(base);
        const extra = [_][]const u8{ ".jsonl", ".jsonl.rewrite.tmp" };
        for (extra ++ Store.SIDECAR_SUFFIXES) |suffix| {
            const p = try std.mem.concat(allocator, u8, &.{ base, suffix });
            defer allocator.free(p);
            deleteFileCounted(p, report);
        }
    }
    try erasePerSessionDirs(allocator, store, session_id, report);
    eraseSharesOf(allocator, store, session_id, report);

    // Prompt history.
    if (span.project) |project| {
        const Ctx = struct { span: *const Span, project: []const u8 };
        const dropped = repl_history.rewriteEntries(allocator, store.zcode_home, at_rest.active(), Ctx{ .span = &span, .project = project }, struct {
            fn f(c: Ctx, obj: std.json.ObjectMap) repl_history.EntryAction {
                const proj = obj.get("project") orelse return .keep;
                if (proj != .string or !std.mem.eql(u8, proj.string, c.project)) return .keep;
                if (obj.get("display")) |d| if (d == .string) {
                    const t = std.mem.trim(u8, d.string, " \t\r\n");
                    for (c.span.prompts.items) |p| if (std.mem.eql(u8, p, t)) return .drop;
                };
                if (obj.get("timestamp")) |v| if (v == .integer and c.span.covers(v.integer)) return .drop;
                return .keep;
            }
        }.f) catch blk: {
            report.errors += 1;
            break :blk 0;
        };
        report.history_entries += dropped;
    }
    if (!span.readable) report.unattributed_history += 1;

    // Bash spill files from before they were kept per session.
    if (span.first_ts != null) eraseLegacySpillIn(allocator, store, &span, report);

    report.sessions += 1;
}

/// The per-session directories and files outside the bucket, for the
/// retention sweep (which removes the transcript and sidecars itself).
pub fn erasePerSessionDirsFor(store: *Store, session_id: []const u8, report: *Report) void {
    erasePerSessionDirs(store.allocator, store, session_id, report) catch {
        report.errors += 1;
    };
}

/// The per-session directories and files outside the bucket.
fn erasePerSessionDirs(allocator: std.mem.Allocator, store: *Store, session_id: []const u8, report: *Report) !void {
    const checkpoints = try std.fs.path.join(allocator, &.{ store.zcode_home, "checkpoints", session_id });
    defer allocator.free(checkpoints);
    deleteTreeCounted(checkpoints, report);

    const artifacts_name = try std.fmt.allocPrint(allocator, "{s}.artifacts", .{session_id});
    defer allocator.free(artifacts_name);
    const artifacts = try std.fs.path.join(allocator, &.{ store.sessions_dir, artifacts_name });
    defer allocator.free(artifacts);
    deleteTreeCounted(artifacts, report);

    const notes_name = try std.fmt.allocPrint(allocator, "{s}.md", .{session_id});
    defer allocator.free(notes_name);
    const notes = try std.fs.path.join(allocator, &.{ store.sessions_dir, "session-memory", notes_name });
    defer allocator.free(notes);
    deleteFileCounted(notes, report);

    const cost_name = try std.fmt.allocPrint(allocator, "{s}.json", .{session_id});
    defer allocator.free(cost_name);
    const cost = try std.fs.path.join(allocator, &.{ store.zcode_home, "session_cost", cost_name });
    defer allocator.free(cost);
    deleteFileCounted(cost, report);
    // `core/cost.zig` roots its files at `$HOME/.zcode`, which differs from
    // the zcode home on an XDG-first install.
    if (@import("../core/env.zig").getenv("HOME")) |home| {
        const alt = try std.fs.path.join(allocator, &.{ home, ".zcode", "session_cost", cost_name });
        defer allocator.free(alt);
        if (!std.mem.eql(u8, alt, cost)) deleteFileCounted(alt, report);
    }
}

fn eraseSharesOf(allocator: std.mem.Allocator, store: *Store, session_id: []const u8, report: *Report) void {
    const shares = std.fs.path.join(allocator, &.{ store.zcode_home, "shares" }) catch return;
    defer allocator.free(shares);
    var victims: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (victims.items) |v| allocator.free(v);
        victims.deinit(allocator);
    }
    {
        var dir = std.Io.Dir.cwd().openDir(rt.io, shares, .{ .iterate = true }) catch return;
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (it.next(rt.io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const p = std.fs.path.join(allocator, &.{ shares, entry.name }) catch continue;
            if (!bundleNamesSource(allocator, p, session_id)) {
                allocator.free(p);
                continue;
            }
            victims.append(allocator, p) catch allocator.free(p);
        }
    }
    for (victims.items) |v| deleteFileCounted(v, report);
}

fn bundleNamesSource(allocator: std.mem.Allocator, path: []const u8, session_id: []const u8) bool {
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024 * 1024)) catch return false;
    defer allocator.free(bytes);
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const v = parsed.value.object.get("source_session_id") orelse return false;
    return v == .string and std.mem.eql(u8, v.string, session_id);
}

/// `tool-results/shell-<unix-seconds>-<hex>.txt`: the time is in the name.
fn spillFileTime(name: []const u8) ?i64 {
    if (!std.mem.startsWith(u8, name, "shell-") or !std.mem.endsWith(u8, name, ".txt")) return null;
    const rest = name["shell-".len..];
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    return std.fmt.parseInt(i64, rest[0..dash], 10) catch null;
}

fn eraseLegacySpillIn(allocator: std.mem.Allocator, store: *Store, span: *const Span, report: *Report) void {
    const dir_path = std.fs.path.join(allocator, &.{ store.zcode_home, "tool-results" }) catch return;
    defer allocator.free(dir_path);
    eraseFilesWhere(allocator, dir_path, span, struct {
        fn f(s: *const Span, name: []const u8, _: i64) bool {
            const ts = spillFileTime(name) orelse return false;
            return s.covers(ts);
        }
    }.f, report);
}

fn eraseFilesWhere(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    ctx: anytype,
    comptime pred: fn (@TypeOf(ctx), []const u8, i64) bool,
    report: *Report,
) void {
    var victims: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (victims.items) |v| allocator.free(v);
        victims.deinit(allocator);
    }
    {
        var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (it.next(rt.io) catch null) |entry| {
            const p = std.fs.path.join(allocator, &.{ dir_path, entry.name }) catch continue;
            const st = std.Io.Dir.cwd().statFile(rt.io, p, .{ .follow_symlinks = false }) catch {
                allocator.free(p);
                continue;
            };
            const mtime_s: i64 = @intCast(@divTrunc(st.mtime.toNanoseconds(), std.time.ns_per_s));
            if (!pred(ctx, entry.name, mtime_s)) {
                allocator.free(p);
                continue;
            }
            victims.append(allocator, p) catch allocator.free(p);
        }
    }
    for (victims.items) |v| {
        const st = std.Io.Dir.cwd().statFile(rt.io, v, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .directory) deleteTreeCounted(v, report) else deleteFileCounted(v, report);
    }
}

/// Every session id zcode holds a transcript for, across all buckets.
fn allSessionIds(allocator: std.mem.Allocator, store: *Store) !std.ArrayListUnmanaged([]u8) {
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |d| allocator.free(d);
        out.deinit(allocator);
    }
    var dirs = try bucketDirs(allocator, store);
    defer freeDirs(allocator, &dirs);
    for (dirs.items) |d| {
        var dir = std.Io.Dir.cwd().openDir(rt.io, d, .{ .iterate = true }) catch continue;
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (it.next(rt.io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const id = entry.name[0 .. entry.name.len - ".jsonl".len];
            store_mod.validateSessionId(id) catch continue;
            var dup = false;
            for (out.items) |o| if (std.mem.eql(u8, o, id)) {
                dup = true;
                break;
            };
            if (!dup) try out.append(allocator, try allocator.dupe(u8, id));
        }
    }
    return out;
}

/// `session delete --all`: every session, and every global file that holds
/// conversation data. Refused while any session is open in another zcode
/// process (`error.SessionsLive`), so nothing is half-erased under a running
/// REPL.
pub fn eraseAll(allocator: std.mem.Allocator, store: *Store, report: *Report) !void {
    var ids = try allSessionIds(allocator, store);
    defer {
        for (ids.items) |d| allocator.free(d);
        ids.deinit(allocator);
    }
    for (ids.items) |id| if (store.isSessionLive(id)) {
        report.spared_live += 1;
    };
    if (report.spared_live > 0) return error.SessionsLive;
    for (ids.items) |id| eraseSession(allocator, store, id, report) catch {
        report.errors += 1;
    };
    // Global files and every leftover per-session directory.
    const home = store.zcode_home;
    for ([_][]const []const u8{
        &.{"history.jsonl"},
        &.{"cost_log.jsonl"},
    }) |rel| {
        const p = try std.fs.path.join(allocator, &.{ home, rel[0] });
        defer allocator.free(p);
        deleteFileCounted(p, report);
    }
    for ([_][]const u8{ "tool-results", "shares", "session_cost", "checkpoints" }) |name| {
        const p = try std.fs.path.join(allocator, &.{ home, name });
        defer allocator.free(p);
        deleteTreeCounted(p, report);
    }
    const memory = try std.fs.path.join(allocator, &.{ store.sessions_dir, "session-memory" });
    defer allocator.free(memory);
    deleteTreeCounted(memory, report);
    eraseFilesWhere(allocator, store.sessions_dir, {}, struct {
        fn f(_: void, name: []const u8, _: i64) bool {
            return std.mem.endsWith(u8, name, ".artifacts");
        }
    }.f, report);
}

/// `session delete --older-than <days>`: what the retention sweep would
/// remove at that age, now.
pub fn eraseOlderThan(allocator: std.mem.Allocator, store: *Store, days: u32, report: *Report) !void {
    const cutoff_s: i64 = clock.nowSeconds() - @as(i64, days) * 24 * 60 * 60;
    var dirs = try bucketDirs(allocator, store);
    defer freeDirs(allocator, &dirs);
    var ids: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (ids.items) |d| allocator.free(d);
        ids.deinit(allocator);
    }
    for (dirs.items) |d| {
        var dir = std.Io.Dir.cwd().openDir(rt.io, d, .{ .iterate = true }) catch continue;
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (it.next(rt.io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const id = entry.name[0 .. entry.name.len - ".jsonl".len];
            store_mod.validateSessionId(id) catch continue;
            const st = dir.statFile(rt.io, entry.name, .{}) catch continue;
            const mtime_s: i64 = @intCast(@divTrunc(st.mtime.toNanoseconds(), std.time.ns_per_s));
            if (mtime_s >= cutoff_s) continue;
            try ids.append(allocator, try allocator.dupe(u8, id));
        }
    }
    for (ids.items) |id| eraseSession(allocator, store, id, report) catch |err| switch (err) {
        error.SessionNotFound => {},
        else => report.errors += 1,
    };
    pruneGlobal(allocator, store, cutoff_s, report);
}

/// The global half of retention: prompt-history lines, cost-log lines, spill
/// files, share bundles and orphaned per-session leftovers older than
/// `cutoff_s`. Each step is a single stat or a first-line read when there is
/// nothing to prune, so the startup sweep stays cheap.
pub fn pruneGlobal(allocator: std.mem.Allocator, store: *Store, cutoff_s: i64, report: *Report) void {
    report.history_entries += repl_history.pruneOlderThan(allocator, store.zcode_home, at_rest.active(), cutoff_s) catch blk: {
        report.errors += 1;
        break :blk 0;
    };
    pruneCostLog(allocator, store.zcode_home, cutoff_s, report);
    if (@import("../core/env.zig").getenv("HOME")) |home| {
        const alt = std.fs.path.join(allocator, &.{ home, ".zcode" }) catch return;
        defer allocator.free(alt);
        if (!std.mem.eql(u8, alt, store.zcode_home)) pruneCostLog(allocator, alt, cutoff_s, report);
    }

    const Older = struct { cutoff: i64 };
    const older = struct {
        fn f(c: Older, _: []const u8, mtime_s: i64) bool {
            return mtime_s < c.cutoff;
        }
    }.f;
    for ([_][]const u8{ "tool-results", "shares" }) |name| {
        const p = std.fs.path.join(allocator, &.{ store.zcode_home, name }) catch continue;
        defer allocator.free(p);
        eraseFilesWhere(allocator, p, Older{ .cutoff = cutoff_s }, older, report);
    }

    // Per-session leftovers whose session is gone: artifacts, notes, cost.
    const Orphan = struct { store: *Store, cutoff: i64, suffix: []const u8 };
    const orphan = struct {
        fn f(c: Orphan, name: []const u8, mtime_s: i64) bool {
            if (mtime_s >= c.cutoff or !std.mem.endsWith(u8, name, c.suffix)) return false;
            const id = name[0 .. name.len - c.suffix.len];
            store_mod.validateSessionId(id) catch return false;
            return !sessionExists(c.store.allocator, c.store, id);
        }
    }.f;
    eraseFilesWhere(allocator, store.sessions_dir, Orphan{ .store = store, .cutoff = cutoff_s, .suffix = ".artifacts" }, orphan, report);
    const memory = std.fs.path.join(allocator, &.{ store.sessions_dir, "session-memory" }) catch return;
    defer allocator.free(memory);
    eraseFilesWhere(allocator, memory, Orphan{ .store = store, .cutoff = cutoff_s, .suffix = ".md" }, orphan, report);
    const cost = std.fs.path.join(allocator, &.{ store.zcode_home, "session_cost" }) catch return;
    defer allocator.free(cost);
    eraseFilesWhere(allocator, cost, Orphan{ .store = store, .cutoff = cutoff_s, .suffix = ".json" }, orphan, report);
}

fn pruneCostLog(allocator: std.mem.Allocator, home: []const u8, cutoff_s: i64, report: *Report) void {
    const path = std.fs.path.join(allocator, &.{ home, "cost_log.jsonl" }) catch return;
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024 * 1024)) catch return;
    defer allocator.free(bytes);
    // The log is append-only, so its first line is its oldest.
    const first_end = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
    if (lineTs(allocator, bytes[0..first_end])) |ts| {
        if (ts >= cutoff_s) return;
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    var dropped: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (lineTs(allocator, line)) |ts| if (ts < cutoff_s) {
            dropped += 1;
            continue;
        };
        out.appendSlice(allocator, line) catch return;
        out.append(allocator, '\n') catch return;
    }
    if (dropped == 0) return;
    at_rest.writeFileAtomicPrivate(allocator, path, out.items) catch {
        report.errors += 1;
        return;
    };
}

fn lineTs(allocator: std.mem.Allocator, line: []const u8) ?i64 {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, line, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const v = parsed.value.object.get("ts") orelse return null;
    return if (v == .integer) v.integer else null;
}

/// `project purge`: every session recorded for `project_path` (its bucket,
/// and legacy-layout sessions whose origin is that path), the project's
/// prompt-history lines, and its kairos state.
pub fn eraseProject(allocator: std.mem.Allocator, store: *Store, project_path: []const u8, report: *Report) !void {
    const bucket = try store.projectDirFor(project_path);
    defer allocator.free(bucket);

    var ids: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (ids.items) |d| allocator.free(d);
        ids.deinit(allocator);
    }
    for ([_][]const u8{ bucket, store.sessions_dir }) |d| {
        var dir = std.Io.Dir.cwd().openDir(rt.io, d, .{ .iterate = true }) catch continue;
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (it.next(rt.io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const id = entry.name[0 .. entry.name.len - ".jsonl".len];
            store_mod.validateSessionId(id) catch continue;
            if (d.ptr == store.sessions_dir.ptr) {
                // A legacy flat-layout session belongs to the project only if
                // its origin says so.
                const origin = (store.readOrigin(id) catch null) orelse continue;
                defer allocator.free(origin);
                if (!std.mem.eql(u8, origin, project_path)) continue;
            }
            try ids.append(allocator, try allocator.dupe(u8, id));
        }
    }
    for (ids.items) |id| if (store.isSessionLive(id)) {
        report.spared_live += 1;
    };
    if (report.spared_live > 0) return error.SessionsLive;
    for (ids.items) |id| eraseSession(allocator, store, id, report) catch |err| switch (err) {
        error.SessionNotFound => {},
        else => report.errors += 1,
    };
    deleteTreeCounted(bucket, report);

    const Ctx = struct { project: []const u8 };
    report.history_entries += repl_history.rewriteEntries(allocator, store.zcode_home, at_rest.active(), Ctx{ .project = project_path }, struct {
        fn f(c: Ctx, obj: std.json.ObjectMap) repl_history.EntryAction {
            const proj = obj.get("project") orelse return .keep;
            return if (proj == .string and std.mem.eql(u8, proj.string, c.project)) .drop else .keep;
        }
    }.f) catch blk: {
        report.errors += 1;
        break :blk 0;
    };

    const key = kairos_lock.projectKey(allocator, project_path) catch return;
    defer allocator.free(key);
    const kairos = try std.fs.path.join(allocator, &.{ store.zcode_home, "kairos", key });
    defer allocator.free(kairos);
    deleteTreeCounted(kairos, report);
}
