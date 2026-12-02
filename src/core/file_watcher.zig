//! The `FileChanged` filesystem watcher.
//!
//! Documented contract (public hooks docs, `FileChanged`): "Runs when a
//! watched file changes on disk. Claude Code detects changes with a
//! filesystem watcher, **not by inspecting tool calls**, so it runs the hook
//! no matter what changed the file: an `Edit` or `Write` tool call, a script
//! Claude runs with `Bash`, or a process outside Claude Code entirely."
//!
//! That sentence is the whole reason this module exists. Deriving the event
//! from the dispatched tool call -- which is what `agent_tools` used to do --
//! structurally cannot see a `Bash` command, a build step or an editor
//! rewriting the file, and the docs call that out twice more: "Claude Code
//! doesn't run a `PostToolUse` hook matching `Edit|Write` when a Bash command
//! or an outside process rewrites the same file. FileChanged covers those
//! cases."
//!
//! The watch list comes from the event's `matcher`, which "serves two roles":
//!   * **Build the watch list**: "the value is split on `|` and each segment
//!     is registered as a literal filename in the working directory, so
//!     `\".envrc|.env\"` watches exactly those two files." A segment that is a
//!     glob pattern is not a filename, so it adds nothing -- see
//!     `addWatchName`.
//!   * **Filter which hooks run**: the same value is matched against the
//!     changed file when the watcher reports a change. That half lives in
//!     `hooks.zig` (`matchesFileChanged`), not here: this module decides WHAT
//!     to watch, the hook engine decides which groups run.
//!
//! The two halves have to agree about what a segment means, and they are
//! written to: a bare filename is compared to the changed file's basename, a
//! segment with a directory component is resolved against the working
//! directory on this side and compared to the cwd-relative path on that one,
//! and a glob is a filter on that side and nothing on this one. A session
//! whose only matcher is a glob therefore starts no watcher at all, which is
//! what keeps `agent_tools`' tool-call fallback alive for it.
//!
//! "Claude Code starts the watcher only when something names a file to
//! watch", so a session with no FileChanged matcher naming a file never
//! spawns a thread at all -- `start` is a no-op on an empty watch list.
//!
//! Detection is **polling**, not a kernel notification API. zcode targets
//! macOS and Linux and the two have nothing in common here (FSEvents vs
//! inotify), while the documented watch list is a handful of named files in
//! one directory -- so a `statFile` per watched file every
//! `DEFAULT_POLL_MS` is the whole mechanism. An entry's identity is
//! `(exists, size, mtime, inode)`: size and mtime catch an in-place write,
//! and the inode catches the write-to-temp-then-rename shape (`perl -i`,
//! `sed -i`, most editors) that can leave size and mtime looking unchanged.
//!
//! Honest, documented scope limit: a change is noticed on the next poll, so
//! `event` reports what the file looks like when the poll runs rather than
//! every intermediate state -- two writes inside one interval are one
//! `change`. The hook's own runtime counts as part of that interval: the
//! entry is re-snapshotted once the hook returns, so a hook that rewrites the
//! file it watches (normalize an `.env`, sort a CSV) is not an unbounded
//! subprocess loop. `stopAndJoin` runs a final poll before the thread is joined
//! (the same final-flush discipline `otel_export.PushLoop` uses), so a change
//! made right before the session ends still fires its hook instead of being
//! dropped.
//!
//! Not yet wired: the dynamic `watchPaths` list a `SessionStart`, `CwdChanged`
//! or `FileChanged` hook may return. `hook_io` parses it (see
//! `hook_io.Output.watch_paths`), `setDynamicPaths` here is ready to receive
//! it, and nothing feeds the two together yet -- a hook that returns
//! `watchPaths` is therefore still a no-op, while every path named by a
//! `matcher` is watched.

const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");
const hooks = @import("hooks.zig");
const hook_matcher = @import("hook_matcher.zig");

/// How often the poll loop stats the watch list.
pub const DEFAULT_POLL_MS: u64 = 150;

/// The longest the loop sleeps before re-checking the stop flag, so shutdown
/// stays responsive even if a caller asks for a long poll interval.
const SLEEP_SLICE_MS: u64 = 50;

/// What happened to a watched file. The documented `event` field values:
/// "`\"change\"` for a modified file, `\"add\"` for a created file, or
/// `\"unlink\"` for a deleted file".
pub const ChangeKind = enum { change, add, unlink };

pub fn kindName(kind: ChangeKind) []const u8 {
    return switch (kind) {
        .change => "change",
        .add => "add",
        .unlink => "unlink",
    };
}

/// Test seam: when a watcher has a sink installed, reported changes go here
/// instead of firing the real hook. Nothing in production installs one -- it
/// exists so the detection logic can be driven synchronously (see
/// `pollOnce`) without spawning hook subprocesses.
pub const Sink = struct {
    ctx: ?*anyopaque,
    onChange: *const fn (?*anyopaque, []const u8, ChangeKind) void,
};

/// How many watchers are running in this process. Atomic because the poll
/// thread is what clears it, and read without the registry lock as a fast
/// "nothing is watching at all" answer.
var g_active = std.atomic.Value(u32).init(0);

/// How many live watchers `isWatchedPath` can see at once. One root runtime
/// watches per session, so this is slack, not a budget; a watcher that does
/// not fit simply is not consulted, which makes the tool-call fallback fire
/// as well (a duplicated hook run, never a missing one).
const MAX_LIVE_WATCHERS = 16;

var g_live_lock: std.Io.Mutex = .init;
var g_live: [MAX_LIVE_WATCHERS]?*Watcher = @splat(null);

/// True while at least one watcher is running.
///
/// This is NOT the question a second source of `FileChanged` should ask --
/// use `isWatchedPath`. "Some watcher is live" says nothing about whether the
/// file that just changed is one of the files it watches, and gating on it
/// meant a single literal matcher could silence the tool-call fallback for
/// every other path in the session.
pub fn isWatching() bool {
    return g_active.load(.acquire) > 0;
}

/// Does a live watcher in this process watch `path` (resolved against `cwd`
/// when relative)?
///
/// This is the gate for a second source of the event. The documented detector
/// is the filesystem watcher, so for a path the watcher covers it owns the
/// event outright and the tool-call fallback must stand down -- firing both
/// would run the hook twice for one `Write`, and would report the tool's
/// relative `file_path` where the watcher reports the documented absolute one.
/// For every path it does NOT cover -- which is every path when the only
/// configured matchers are globs, and every non-matching path otherwise --
/// the fallback is all there is, so it has to stay alive.
pub fn isWatchedPath(cwd: []const u8, path: []const u8) bool {
    if (path.len == 0) return false;
    if (g_active.load(.acquire) == 0) return false;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = normalizeInto(&buf, cwd, path) orelse return false;

    g_live_lock.lock(rt.io) catch {};
    defer g_live_lock.unlock(rt.io);
    for (g_live) |maybe| {
        const w = maybe orelse continue;
        if (w.watches(abs)) return true;
    }
    return false;
}

/// Add `self` to the set `isWatchedPath` consults. Called once the poll loop
/// is actually running, so the set means "watchers that will report".
fn registerLive(self: *Watcher) void {
    g_live_lock.lock(rt.io) catch {};
    defer g_live_lock.unlock(rt.io);
    for (&g_live) |*slot| {
        if (slot.* == null) {
            slot.* = self;
            return;
        }
    }
}

fn unregisterLive(self: *Watcher) void {
    g_live_lock.lock(rt.io) catch {};
    defer g_live_lock.unlock(rt.io);
    for (&g_live) |*slot| {
        if (slot.* == self) slot.* = null;
    }
}

/// Resolve `path` against `cwd` (when relative) into `buf`, collapsing `.`
/// and `..` segments and duplicated separators. Null when `buf` is too small
/// or neither path gives an absolute root.
///
/// Non-allocating on purpose: it runs on the tool-dispatch path for every
/// file-mutating call, and both sides of the comparison -- the stored watch
/// entry and the tool call's `file_path` -- have to be canonicalised the same
/// way or a `./notes.txt` spelling would miss the watch on `<cwd>/notes.txt`
/// and fire the hook twice. Purely lexical: it never touches the filesystem,
/// so it does not resolve symlinks.
fn normalizeInto(buf: []u8, cwd: []const u8, path: []const u8) ?[]const u8 {
    var n: usize = 0;
    var rest = path;
    if (std.fs.path.isAbsolute(path)) {
        if (buf.len < 1) return null;
        buf[0] = '/';
        n = 1;
        rest = path[1..];
    } else {
        if (!std.fs.path.isAbsolute(cwd)) return null;
        if (cwd.len > buf.len) return null;
        @memcpy(buf[0..cwd.len], cwd);
        n = cwd.len;
        while (n > 1 and buf[n - 1] == '/') n -= 1;
    }

    var it = std.mem.splitScalar(u8, rest, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            // Up one segment. The root is its own parent, as every path
            // library has it.
            while (n > 1 and buf[n - 1] != '/') n -= 1;
            while (n > 1 and buf[n - 1] == '/') n -= 1;
            continue;
        }
        if (n + 1 + seg.len > buf.len) return null;
        if (n == 0 or buf[n - 1] != '/') {
            buf[n] = '/';
            n += 1;
        }
        @memcpy(buf[n..][0..seg.len], seg);
        n += seg.len;
    }
    return buf[0..n];
}

/// One watched absolute path plus the last state the poll loop saw.
const Entry = struct {
    path: []u8,
    /// False for a path named by a `matcher`, true for one that arrived
    /// through `setDynamicPaths` (`watchPaths`): "Paths from your `matcher`
    /// configuration are always watched", so only the dynamic half is
    /// replaceable.
    dynamic: bool,
    present: bool,
    size: u64,
    mtime_ns: i128,
    inode: u64,
};

/// The session fields the hook payload needs, snapshotted by value when the
/// watcher is built.
///
/// Deliberately owned copies rather than borrows from the live
/// `AgentRuntime`: the poll loop fires from its own thread, and reading
/// strings the main thread may be reallocating would be a data race for no
/// benefit. All four are fixed for the life of a session.
pub const SessionInfo = struct {
    cwd: []const u8,
    session_id: []const u8 = "",
    transcript_path: []const u8 = "",
    permission_mode: []const u8 = "",
    /// The live MCP client registry, so an `mcp_tool`-type FileChanged hook
    /// can reach its server. Opaque here for the same reason
    /// `hooks.HookContext.mcp_ctx` is.
    mcp_ctx: ?*anyopaque = null,
};

pub const Watcher = struct {
    allocator: std.mem.Allocator,
    cwd: []u8,
    session_id: []u8,
    transcript_path: []u8,
    permission_mode: []u8,
    mcp_ctx: ?*anyopaque,
    entries: std.ArrayList(Entry) = .empty,
    /// Guards `entries`. The poll loop reads and rewrites it while the main
    /// thread can still be adding paths.
    lock: std.Io.Mutex = .init,
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    poll_ms: u64 = DEFAULT_POLL_MS,
    sink: ?Sink = null,

    pub fn init(allocator: std.mem.Allocator, info: SessionInfo) !Watcher {
        const cwd = try allocator.dupe(u8, info.cwd);
        errdefer allocator.free(cwd);
        const session_id = try allocator.dupe(u8, info.session_id);
        errdefer allocator.free(session_id);
        const transcript_path = try allocator.dupe(u8, info.transcript_path);
        errdefer allocator.free(transcript_path);
        const permission_mode = try allocator.dupe(u8, info.permission_mode);
        return .{
            .allocator = allocator,
            .cwd = cwd,
            .session_id = session_id,
            .transcript_path = transcript_path,
            .permission_mode = permission_mode,
            .mcp_ctx = info.mcp_ctx,
        };
    }

    /// Stop the loop (if running) and free everything. Safe on a watcher that
    /// never started.
    pub fn deinit(self: *Watcher) void {
        self.stopAndJoin();
        for (self.entries.items) |e| self.allocator.free(e.path);
        self.entries.deinit(self.allocator);
        self.allocator.free(self.cwd);
        self.allocator.free(self.session_id);
        self.allocator.free(self.transcript_path);
        self.allocator.free(self.permission_mode);
    }

    /// Register one `matcher` segment as "a literal filename in the working
    /// directory". A segment that is empty, or that is a glob PATTERN rather
    /// than a name, adds nothing.
    ///
    /// Dropping patterns is the point: a pattern cannot be a filename, so
    /// `*.zig` resolved to `<cwd>/*.zig`, a path no `statFile` will ever find
    /// -- and the entry still counted, so the poll thread spawned, the
    /// process-wide "a watcher is live" flag went up, and the tool-call
    /// fallback in `agent_tools` stood down for the rest of the session. A
    /// session whose only FileChanged matcher was a glob lost the event
    /// entirely. `hook_matcher.isGlobPattern` is the shared decision, so the
    /// two halves of the matcher's "two roles" agree on which segments are
    /// names.
    ///
    /// `*` falls out of the same rule, which is also what the docs' own
    /// dynamic-path recipe needs -- a matcher that "matches every watched file
    /// and adds nothing to the watch list" -- and zcode's hook config cannot
    /// tell an omitted matcher from a literal `"*"` (it defaults the key to
    /// `"*"`). A watch on a file literally named `*` is the cost.
    ///
    /// The name is resolved to a NORMALIZED absolute path, so the spelling an
    /// entry is stored under is the one `isWatchedPath` reconstructs from a
    /// tool call's `file_path`.
    pub fn addWatchName(self: *Watcher, name: []const u8) !void {
        const trimmed = std.mem.trim(u8, name, " \t");
        if (trimmed.len == 0) return;
        if (hook_matcher.isGlobPattern(trimmed)) return;
        // Ownership of `abs` passes to `addAbsolute`, which frees it on every
        // path that does not keep it (duplicate, or a failed append). An
        // `errdefer` here would free it a second time on OOM.
        const abs = blk: {
            var norm_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (normalizeInto(&norm_buf, self.cwd, trimmed)) |norm| {
                break :blk try self.allocator.dupe(u8, norm);
            }
            break :blk if (std.fs.path.isAbsolute(trimmed))
                try self.allocator.dupe(u8, trimmed)
            else
                try std.fs.path.join(self.allocator, &.{ self.cwd, trimmed });
        };
        try self.addAbsolute(abs, false);
    }

    /// Replace the dynamic (`watchPaths`) half of the watch list. Paths from
    /// a `matcher` are untouched: "Paths from your `matcher` configuration
    /// are always watched."
    pub fn setDynamicPaths(self: *Watcher, abs_paths: []const []const u8) !void {
        {
            self.lock.lock(rt.io) catch {};
            defer self.lock.unlock(rt.io);
            var i: usize = 0;
            while (i < self.entries.items.len) {
                if (self.entries.items[i].dynamic) {
                    const removed = self.entries.swapRemove(i);
                    self.allocator.free(removed.path);
                } else {
                    i += 1;
                }
            }
        }
        for (abs_paths) |p| {
            if (p.len == 0) continue;
            // As in `addWatchName`: `addAbsolute` owns `owned` from here on
            // and frees it itself on every failure path, so an `errdefer`
            // would be a double free on OOM.
            const owned = try self.allocator.dupe(u8, p);
            try self.addAbsolute(owned, true);
        }
    }

    /// Take ownership of `abs` and add it, snapshotting its current state so
    /// a file that already exists is not reported as a change. A duplicate
    /// path is dropped (and freed) rather than watched twice.
    ///
    /// Ownership is unconditional: this function frees `abs` on every path
    /// that does not store it, including the error path, so a CALLER must not
    /// also free it. Both callers used to install an `errdefer` doing exactly
    /// that, which was a double free the moment `entries.append` hit OOM --
    /// and `agent_runtime` swallows the error, so the corruption would have
    /// surfaced somewhere else entirely.
    fn addAbsolute(self: *Watcher, abs: []u8, dynamic: bool) !void {
        self.lock.lock(rt.io) catch {};
        defer self.lock.unlock(rt.io);
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.path, abs)) {
                self.allocator.free(abs);
                return;
            }
        }
        var entry: Entry = .{
            .path = abs,
            .dynamic = dynamic,
            .present = false,
            .size = 0,
            .mtime_ns = 0,
            .inode = 0,
        };
        snapshot(&entry);
        self.entries.append(self.allocator, entry) catch |err| {
            self.allocator.free(abs);
            return err;
        };
    }

    /// Is `abs` -- an already-normalized absolute path -- in this watcher's
    /// watch list? The per-path half of `isWatchedPath`.
    fn watches(self: *Watcher, abs: []const u8) bool {
        self.lock.lock(rt.io) catch {};
        defer self.lock.unlock(rt.io);
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.path, abs)) return true;
        }
        return false;
    }

    /// How many paths are watched. Zero means `start` will not spawn a
    /// thread ("Claude Code starts the watcher only when something names a
    /// file to watch").
    pub fn count(self: *Watcher) usize {
        self.lock.lock(rt.io) catch {};
        defer self.lock.unlock(rt.io);
        return self.entries.items.len;
    }

    /// Spawn the poll loop. A no-op when nothing is watched, when the loop is
    /// already running, or when the thread cannot be spawned (the session
    /// continues without FileChanged rather than failing).
    pub fn start(self: *Watcher) void {
        if (self.thread != null) return;
        if (self.count() == 0) return;
        self.stop_flag.store(false, .release);
        self.thread = std.Thread.spawn(.{}, loopMain, .{self}) catch null;
        if (self.thread != null) {
            _ = g_active.fetchAdd(1, .acq_rel);
            registerLive(self);
        }
    }

    /// Signal the loop, run one final poll so a change made just before
    /// shutdown is still reported, and join. Safe when the loop never
    /// started.
    pub fn stopAndJoin(self: *Watcher) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
            unregisterLive(self);
            _ = g_active.fetchSub(1, .acq_rel);
            // The loop exits as soon as the flag is set, which can be in the
            // middle of its sleep -- so the last interval's changes have not
            // been looked at yet. This is that look.
            _ = self.pollOnce();
        }
    }

    fn loopMain(self: *Watcher) void {
        while (!self.stop_flag.load(.acquire)) {
            var slept: u64 = 0;
            while (slept < self.poll_ms and !self.stop_flag.load(.acquire)) {
                const slice_ms: u64 = @max(1, @min(SLEEP_SLICE_MS, self.poll_ms - slept));
                clock.sleepNanos(slice_ms * std.time.ns_per_ms);
                slept += slice_ms;
            }
            if (self.stop_flag.load(.acquire)) break;
            _ = self.pollOnce();
        }
    }

    /// Stat every watched path, report what moved, and return how many
    /// changes were reported.
    ///
    /// Public and synchronous on purpose: it is the whole detection rule, and
    /// a test drives it directly rather than racing a background thread.
    pub fn pollOnce(self: *Watcher) usize {
        var reported: usize = 0;
        // The hook run below can take as long as the hook does, so the lock
        // is released around it: the entry's new state is committed first,
        // then the path is copied out and the hook fires unlocked. Firing
        // under the lock would block `addWatchName` for the hook's whole
        // runtime.
        var idx: usize = 0;
        while (true) {
            var fire_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            var fire_len: usize = 0;
            var fire_kind: ChangeKind = .change;

            {
                self.lock.lock(rt.io) catch {};
                defer self.lock.unlock(rt.io);
                if (idx >= self.entries.items.len) return reported;
                const entry = &self.entries.items[idx];
                idx += 1;

                var fresh: Entry = .{
                    .path = entry.path,
                    .dynamic = entry.dynamic,
                    .present = false,
                    .size = 0,
                    .mtime_ns = 0,
                    .inode = 0,
                };
                snapshot(&fresh);

                const kind: ?ChangeKind = if (!entry.present and fresh.present)
                    .add
                else if (entry.present and !fresh.present)
                    .unlink
                else if (entry.present and fresh.present and
                    (entry.size != fresh.size or
                        entry.mtime_ns != fresh.mtime_ns or
                        entry.inode != fresh.inode))
                    .change
                else
                    null;

                entry.present = fresh.present;
                entry.size = fresh.size;
                entry.mtime_ns = fresh.mtime_ns;
                entry.inode = fresh.inode;

                if (kind) |k| {
                    if (entry.path.len <= fire_path_buf.len) {
                        @memcpy(fire_path_buf[0..entry.path.len], entry.path);
                        fire_len = entry.path.len;
                        fire_kind = k;
                    }
                }
            }

            if (fire_len > 0) {
                const fired = fire_path_buf[0..fire_len];
                self.report(fired, fire_kind);
                reported += 1;
                // Absorb whatever the hook itself did to the file it was told
                // about. Rewrite-the-watched-file is the common shape for
                // this event -- normalize an `.env`, sort a CSV, reformat an
                // `.envrc` -- and `report` runs synchronously on this thread
                // AFTER the entry's new state was committed, so the hook's own
                // write looked like a brand new `change` on the very next
                // poll, which fired the hook again, every DEFAULT_POLL_MS,
                // for the rest of the session (and `stopAndJoin`'s final poll
                // fired one more at teardown). Re-snapshotting here is the
                // same coalescing this module already documents -- "two
                // writes inside one interval are one `change`" -- extended
                // over the hook's own runtime, during which no poll could
                // have run anyway.
                self.resnapshot(fired);
            }
        }
    }

    /// Re-read the on-disk state of the entry for `path`, discarding whatever
    /// changed since it was last snapshotted. Looked up by path rather than by
    /// index because `setDynamicPaths` can have reordered `entries` while the
    /// lock was released for the hook.
    fn resnapshot(self: *Watcher, path: []const u8) void {
        self.lock.lock(rt.io) catch {};
        defer self.lock.unlock(rt.io);
        for (self.entries.items) |*e| {
            if (!std.mem.eql(u8, e.path, path)) continue;
            snapshot(e);
            return;
        }
    }

    /// Deliver one change: to the test sink when one is installed, otherwise
    /// to the real `FileChanged` hook engine.
    ///
    /// Best-effort by construction. FileChanged "hooks have no decision
    /// control. They can't block the file change from occurring", so there is
    /// no outcome to honour, and a failing hook must not be able to break the
    /// session that observes it.
    fn report(self: *Watcher, path: []const u8, kind: ChangeKind) void {
        if (self.sink) |s| {
            s.onChange(s.ctx, path, kind);
            return;
        }
        var result = hooks.runEvent(self.allocator, .{
            .event = .file_changed,
            .cwd = self.cwd,
            .file_path = path,
            .file_change_event = kindName(kind),
            .session_id = self.session_id,
            .transcript_path = self.transcript_path,
            .permission_mode = self.permission_mode,
            .mcp_ctx = self.mcp_ctx,
        }) catch return;
        // `additionalContext` is deliberately dropped: "Claude Code reads
        // `watchPaths` and `systemMessage` from their JSON output and
        // discards `continue`", and the systemMessage "doesn't reach the SDK
        // message stream" -- so a FileChanged hook's stdout is not history,
        // unlike every event `AgentRuntime.fireLifecycleHook` handles.
        result.deinit(self.allocator);
    }
};

/// Fill in the on-disk state of `entry.path`. An unreadable or missing path
/// is "not present", which is also what a path under a directory that does
/// not exist reports -- the watch list is a list of names, and a name that
/// cannot be statted is simply not there yet.
fn snapshot(entry: *Entry) void {
    const st = std.Io.Dir.cwd().statFile(rt.io, entry.path, .{}) catch {
        entry.present = false;
        entry.size = 0;
        entry.mtime_ns = 0;
        entry.inode = 0;
        return;
    };
    entry.present = true;
    entry.size = st.size;
    entry.mtime_ns = st.mtime.toNanoseconds();
    entry.inode = @intCast(st.inode);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Collects what a watcher reported, so the detection rule can be asserted
/// without running a hook subprocess.
const Recorder = struct {
    allocator: std.mem.Allocator,
    paths: std.ArrayList([]u8) = .empty,
    kinds: std.ArrayList(ChangeKind) = .empty,

    fn deinit(self: *Recorder) void {
        for (self.paths.items) |p| self.allocator.free(p);
        self.paths.deinit(self.allocator);
        self.kinds.deinit(self.allocator);
    }

    fn onChange(ctx: ?*anyopaque, path: []const u8, kind: ChangeKind) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        const owned = self.allocator.dupe(u8, path) catch return;
        self.paths.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return;
        };
        self.kinds.append(self.allocator, kind) catch {};
    }

    fn sink(self: *Recorder) Sink {
        return .{ .ctx = @ptrCast(self), .onChange = onChange };
    }
};

/// A sink standing in for the common FileChanged hook shape: one that rewrites
/// the very file it was told about (normalize an `.env`, sort a CSV, reformat
/// an `.envrc`). Used to pin that such a hook is not a subprocess loop.
const Reformatter = struct {
    runs: usize = 0,

    fn onChange(ctx: ?*anyopaque, path: []const u8, kind: ChangeKind) void {
        const self: *Reformatter = @ptrCast(@alignCast(ctx.?));
        self.runs += 1;
        if (kind == .unlink) return;
        std.Io.Dir.cwd().writeFile(rt.io, .{
            .sub_path = path,
            .data = "A=1\nB=2\n",
        }) catch {};
    }

    fn sink(self: *Reformatter) Sink {
        return .{ .ctx = @ptrCast(self), .onChange = onChange };
    }
};

test "file_watcher: a rewrite by anything at all is reported as change" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "watched.csv", .data = "a,b\n" });

    var rec = Recorder{ .allocator = alloc };
    defer rec.deinit();

    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();
    w.sink = rec.sink();
    try w.addWatchName("watched.csv");
    try testing.expectEqual(@as(usize, 1), w.count());

    // The file was already there when the watch was registered, so nothing
    // has changed yet.
    try testing.expectEqual(@as(usize, 0), w.pollOnce());
    try testing.expectEqual(@as(usize, 0), rec.paths.items.len);

    // A rewrite that no tool call of zcode's is responsible for -- the exact
    // case tool-call inspection cannot see.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "watched.csv", .data = "a,b\nc,d\n" });
    try testing.expectEqual(@as(usize, 1), w.pollOnce());
    try testing.expectEqual(@as(usize, 1), rec.paths.items.len);
    try testing.expectEqual(ChangeKind.change, rec.kinds.items[0]);
    // The documented payload field is an ABSOLUTE path.
    try testing.expect(std.fs.path.isAbsolute(rec.paths.items[0]));
    try testing.expectEqualStrings("watched.csv", std.fs.path.basename(rec.paths.items[0]));

    // And a poll that finds nothing new reports nothing.
    try testing.expectEqual(@as(usize, 0), w.pollOnce());
    try testing.expectEqual(@as(usize, 1), rec.paths.items.len);
}

test "file_watcher: a created then deleted watched file reports add then unlink" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var rec = Recorder{ .allocator = alloc };
    defer rec.deinit();

    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();
    w.sink = rec.sink();
    // Watching a name that does not exist yet is the documented shape: the
    // matcher names files, not existing files.
    try w.addWatchName(".envrc");
    try testing.expectEqual(@as(usize, 0), w.pollOnce());

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".envrc", .data = "export A=1\n" });
    try testing.expectEqual(@as(usize, 1), w.pollOnce());
    try testing.expectEqual(ChangeKind.add, rec.kinds.items[0]);

    try tmp.dir.deleteFile(rt.io, ".envrc");
    try testing.expectEqual(@as(usize, 1), w.pollOnce());
    try testing.expectEqual(ChangeKind.unlink, rec.kinds.items[1]);

    // Back again: an `add`, not a `change`.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".envrc", .data = "export A=2\n" });
    try testing.expectEqual(@as(usize, 1), w.pollOnce());
    try testing.expectEqual(ChangeKind.add, rec.kinds.items[2]);
}

test "file_watcher: the matcher is split on | and each segment is one literal filename" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();

    // The docs' own example value.
    var it = std.mem.splitScalar(u8, ".envrc|.env", '|');
    while (it.next()) |seg| try w.addWatchName(seg);
    try testing.expectEqual(@as(usize, 2), w.count());

    // A duplicate name is watched once, not twice.
    try w.addWatchName(".env");
    try testing.expectEqual(@as(usize, 2), w.count());

    // `*` matches every watched file and adds nothing to the watch list.
    try w.addWatchName("*");
    try testing.expectEqual(@as(usize, 2), w.count());

    // And an empty segment (a trailing `|`) adds nothing either.
    try w.addWatchName("");
    try testing.expectEqual(@as(usize, 2), w.count());
}

test "file_watcher: nothing named means no watcher runs" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();

    // "Claude Code starts the watcher only when something names a file to
    // watch" -- and until one runs, the legacy tool-call trigger is the only
    // source of the event, so `isWatching` must stay false.
    try testing.expectEqual(@as(usize, 0), w.count());
    try testing.expect(!isWatching());
    w.start();
    try testing.expect(w.thread == null);
    try testing.expect(!isWatching());
}

test "file_watcher: the background loop reports a change and the final poll catches the last one" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "log.txt", .data = "one\n" });

    var rec = Recorder{ .allocator = alloc };
    defer rec.deinit();

    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();
    w.sink = rec.sink();
    w.poll_ms = 10;
    try w.addWatchName("log.txt");

    w.start();
    try testing.expect(w.thread != null);
    try testing.expect(isWatching());

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "log.txt", .data = "one\ntwo\n" });
    // Give the loop a few intervals to notice, without making the test
    // depend on hitting a particular one.
    var waited: usize = 0;
    while (waited < 200 and rec.paths.items.len == 0) : (waited += 1) {
        clock.sleepNanos(10 * std.time.ns_per_ms);
    }

    // A write that lands after the stop flag is set is still delivered,
    // because `stopAndJoin` polls once more before returning.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "log.txt", .data = "one\ntwo\nthree\n" });
    w.stopAndJoin();
    try testing.expect(!isWatching());
    try testing.expect(rec.paths.items.len >= 1);
    for (rec.kinds.items) |k| try testing.expectEqual(ChangeKind.change, k);

    // Idempotent: stopping twice must not double-decrement the live count.
    w.stopAndJoin();
    try testing.expect(!isWatching());
}

test "file_watcher: a glob matcher segment is a filter, not a watch name" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();

    // A pattern is not "a literal filename in the working directory".
    // Registering one watched `<cwd>/*.zig`, a path that can never exist --
    // and because the entry still COUNTED, `start` spawned the poll thread
    // and the process-wide live flag went up, which stood the tool-call
    // fallback down for the whole session. A session whose only FileChanged
    // matcher was a glob lost the event outright.
    for ([_][]const u8{ "*.zig", "*.env", "**/*.ts", "?.txt", "src/*.zig" }) |pattern| {
        try w.addWatchName(pattern);
        try testing.expectEqual(@as(usize, 0), w.count());
    }

    // `[` is NOT a metacharacter: zcode's glob implements only `*` and `?`,
    // so the filtering half compares those bytes literally and the watch half
    // has to agree.
    try w.addWatchName("[abc].txt");
    try testing.expectEqual(@as(usize, 1), w.count());

    // A literal name -- including one with a directory component -- still
    // registers.
    try w.addWatchName("data.csv");
    try w.addWatchName("src/config.ts");
    try testing.expectEqual(@as(usize, 3), w.count());

    // And nothing named means no thread, so `agent_tools`' fallback is the
    // only source of the event and must stay unblocked.
    var glob_only = try Watcher.init(alloc, .{ .cwd = root });
    defer glob_only.deinit();
    try glob_only.addWatchName("*.zig");
    glob_only.start();
    try testing.expect(glob_only.thread == null);
}

test "file_watcher: the tool-call fallback stands down only for a path this watcher covers" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var rec = Recorder{ .allocator = alloc };
    defer rec.deinit();

    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();
    w.sink = rec.sink();
    w.poll_ms = 10;
    try w.addWatchName(".env");
    w.start();
    try testing.expect(w.thread != null);

    const watched_abs = try std.fs.path.join(alloc, &.{ root, ".env" });
    defer alloc.free(watched_abs);

    // The watcher reports this one, so the fallback must not fire it too.
    try testing.expect(isWatchedPath(root, ".env"));
    try testing.expect(isWatchedPath(root, watched_abs));
    // Spellings that resolve to the same file are the same file.
    try testing.expect(isWatchedPath(root, "./.env"));
    try testing.expect(isWatchedPath(root, "sub/../.env"));

    // Nothing watches these, so the fallback is the ONLY source of the event
    // for them and has to stay alive. A watcher IS live -- that is exactly the
    // condition the old process-global gate tripped on, suppressing the
    // fallback for every path in the session, watched or not.
    try testing.expect(isWatching());
    try testing.expect(!isWatchedPath(root, "src/a.zig"));
    try testing.expect(!isWatchedPath(root, ".envrc"));
    try testing.expect(!isWatchedPath(root, "sub/.env"));

    w.stopAndJoin();
    // Once the watcher is gone it covers nothing again.
    try testing.expect(!isWatchedPath(root, ".env"));
}

test "file_watcher: a hook that rewrites the watched file does not re-trigger itself" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".env", .data = "B=2\nA=1\n" });

    var reformatter = Reformatter{};
    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();
    w.sink = reformatter.sink();
    try w.addWatchName(".env");
    try testing.expectEqual(@as(usize, 0), w.pollOnce());

    // Something outside zcode rewrites the file.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".env", .data = "B=2\nA=1\nC=3\nD=4\n" });
    try testing.expectEqual(@as(usize, 1), w.pollOnce());
    try testing.expectEqual(@as(usize, 1), reformatter.runs);

    // The hook normalized the file it was told about -- the common shape for
    // this event. Its own write must NOT look like a fresh change, or the
    // hook fires again every poll interval for the rest of the session.
    try testing.expectEqual(@as(usize, 0), w.pollOnce());
    try testing.expectEqual(@as(usize, 1), reformatter.runs);
    try testing.expectEqual(@as(usize, 0), w.pollOnce());
    try testing.expectEqual(@as(usize, 1), reformatter.runs);

    // A genuine later change is still reported.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".env", .data = "A=1\nB=2\nC=3\nE=5\nF=6\n" });
    try testing.expectEqual(@as(usize, 1), w.pollOnce());
    try testing.expectEqual(@as(usize, 2), reformatter.runs);
}

test "file_watcher: an allocation failure adding a watch path frees it exactly once" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    const dyn = try std.fs.path.join(alloc, &.{ root, "dyn.txt" });
    defer alloc.free(dyn);

    // Both add paths used to free the path buffer in an `errdefer` AND hand
    // it to `addAbsolute`, which frees it itself before propagating an
    // `entries.append` failure. Walking the failure index over both of them
    // hits that append, and the testing allocator catches the second free.
    var fail_index: usize = 0;
    while (fail_index < 24) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const fa = failing.allocator();
        var w = Watcher.init(fa, .{ .cwd = root }) catch continue;
        defer w.deinit();
        w.addWatchName("a.txt") catch {};
        w.addWatchName("b.txt") catch {};
        w.setDynamicPaths(&.{dyn}) catch {};
    }
}

test "file_watcher: setDynamicPaths replaces only the watchPaths half" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var w = try Watcher.init(alloc, .{ .cwd = root });
    defer w.deinit();
    try w.addWatchName("from-matcher.txt");

    const dyn_a = try std.fs.path.join(alloc, &.{ root, "dyn-a.txt" });
    defer alloc.free(dyn_a);
    const dyn_b = try std.fs.path.join(alloc, &.{ root, "dyn-b.txt" });
    defer alloc.free(dyn_b);

    try w.setDynamicPaths(&.{ dyn_a, dyn_b });
    try testing.expectEqual(@as(usize, 3), w.count());

    // "Replaces the current dynamic watch list. Paths from your `matcher`
    // configuration are always watched."
    try w.setDynamicPaths(&.{dyn_a});
    try testing.expectEqual(@as(usize, 2), w.count());

    try w.setDynamicPaths(&.{});
    try testing.expectEqual(@as(usize, 1), w.count());
}
