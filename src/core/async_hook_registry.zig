//! Task 12 (hooks-06): pending registry for background (`async` / `asyncRewake`)
//! hooks. An async hook is spawned and registered here instead of being awaited
//! inline, so the turn is never blocked on it. The agent loop later polls
//! `checkResponses` at turn boundaries to drain any that have finished, and
//! `finalizeAll` at session end to flush the rest.
//!
//! Mirrors the reference `AsyncHookRegistry` (AsyncHookRegistry.ts:30/113/281):
//!   - registerPendingAsyncHook  -> register
//!   - checkForAsyncHookResponses -> checkResponses
//!   - finalizePendingAsyncHooks  -> finalizeAll
//!
//! `asyncRewake` hooks wake the model on exit code 2 (the reference's rewake
//! contract): a finalized rewake hook that exited 2 surfaces `.rewake == true`
//! with its parsed reason so the caller can inject a continuation.
//!
//! A process-global instance guarded by a mutex, since a background spawn may
//! complete on another thread and `checkResponses` runs on the main loop.

const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");
const hook_io = @import("hook_io.zig");
const hook_event = @import("hook_event.zig");

/// One in-flight background hook. `command` and `event_name` are owned copies
/// (the def that spawned it does not outlive the turn), freed when the entry is
/// drained. `child` carries the live OS handle + stdout pipe.
pub const PendingAsyncHook = struct {
    id: u64,
    child: std.process.Child,
    /// The child's pid, which `spawnAsyncCommand`'s `pgid = 0` also makes its
    /// process-GROUP id. Kept here as well as in `child.id` because `child.id`
    /// is nulled the moment the child is reaped -- `collect` calls
    /// `child.wait` before it releases the entry -- and the signal-safe mirror
    /// (`tracked_groups`) must be cleaned up with the pid it was filed under.
    /// Reading it from `child.id` leaked a slot per drained hook, so a long
    /// session filled the table with stale numbers the emergency sweep would
    /// then signal, pid reuse and all.
    group_pid: i32 = 0,
    event: hook_event.Event,
    /// async_rewake: this hook wakes the model on exit code 2.
    rewake: bool,
    command: []u8,
    start_ns: i128,
    /// Wall-clock budget for the whole hook, measured from `start_ns`. 0 means
    /// "no explicit timeout". `collect` enforces it: once the budget is spent
    /// the child is killed, the entry is drained from whatever was already
    /// buffered and the response comes back with `timed_out = true`. Without
    /// that enforcement a hook that consumes its payload and then never exits
    /// (or leaves a grandchild holding its stdout open) blocked `finalizeAll`,
    /// and therefore the agent at turn end, forever.
    timeout_ns: u64,
    response_sent: bool = false,
    /// Bytes read from stdout by `childLikelyDone`'s probe before the child
    /// finished. Prepended by `drainStdout` so a partial read is never lost.
    /// Backed by `global_alloc`; freed alongside `command`.
    prefetched: std.ArrayList(u8) = .empty,
    /// Temp file the hook's stdin was redirected from, owned by the registry
    /// and unlinked when the entry is drained. The async path delivers the
    /// event payload this way rather than writing it into a stdin pipe:
    /// writing the whole payload before reading a byte of the child's stdout
    /// deadlocks once the payload exceeds the pipe buffer, and at that point
    /// no timeout is armed yet, so the agent hangs forever. A file has no
    /// such ordering hazard. Null when the caller used no temp file.
    stdin_path: ?[]u8 = null,
    /// Temp file the hook's STDERR was redirected into, owned by the registry
    /// and unlinked when the entry is drained. Null when the caller captured no
    /// stderr.
    ///
    /// A file and not a second pipe: see the comment at the spawn in
    /// `hooks.spawnAsyncCommand`. Draining two pipes with one reader deadlocks
    /// as soon as a hook writes more than a pipe buffer to the one nobody is
    /// reading; a file never blocks its writer.
    stderr_path: ?[]u8 = null,
};

/// A finalized background hook's parsed outcome, handed back from
/// `checkResponses` / `finalizeAll`. Owned slices are freed by `deinit`.
pub const AsyncResponse = struct {
    id: u64,
    event: hook_event.Event,
    exit_code: u8,
    /// True when this was an `asyncRewake` hook that exited 2 (wake the model).
    rewake: bool,
    /// `hookSpecificOutput.additionalContext` from the hook's first sync JSON
    /// line, if any. Injected into the next turn by the caller.
    additional_context: ?[]u8 = null,
    /// `systemMessage` from the same line. A BACKGROUND hook's goes to the
    /// model, not to the operator: "Claude Code delivers the
    /// `additionalContext` and `systemMessage` fields from the hook's JSON
    /// response to Claude on the next conversation turn ... Unlike a
    /// synchronous hook's `systemMessage`, neither field is shown to you."
    /// That is the exact opposite of the synchronous rule, which is why this
    /// field exists here and why `core/hook_notice.zig` is never fed from the
    /// background path.
    system_message: ?[]u8 = null,
    /// A reason/stopReason the hook supplied (used for the rewake continuation).
    reason: ?[]u8 = null,
    /// The hook outran its `timeout_ns` budget and was killed. Its exit code is
    /// synthetic (1), so `rewake` is never set from a timed-out hook.
    timed_out: bool = false,

    pub fn deinit(self: *AsyncResponse, allocator: std.mem.Allocator) void {
        if (self.additional_context) |v| allocator.free(v);
        if (self.system_message) |v| allocator.free(v);
        if (self.reason) |v| allocator.free(v);
    }
};

pub fn freeResponses(allocator: std.mem.Allocator, responses: []AsyncResponse) void {
    for (responses) |*r| r.deinit(allocator);
    allocator.free(responses);
}

/// Process-global pending registry. A single instance is fine: background hooks
/// are session-scoped and there is one agent loop.
pub const Registry = struct {
    mutex: std.Io.Mutex = .init,
    pending: std.ArrayList(PendingAsyncHook) = .empty,
    next_id: u64 = 1,

    /// Take ownership of a spawned child and track it. `command` and the event
    /// are copied so the caller's def can be freed immediately. Returns the
    /// assigned id (so a caller could correlate, though most callers ignore it).
    /// On OOM the child is killed (we cannot track it, so do not leak the OS
    /// process) and the error is propagated.
    ///
    /// `stdin_path`, when non-null, is an allocator-owned temp-file path the
    /// child's stdin was redirected from. The registry takes ownership and
    /// unlinks it when the entry is drained; on an OOM here it is unlinked
    /// and freed before the error propagates, so no caller has to.
    ///
    /// `stderr_path` is the same contract for the file the child's stderr was
    /// redirected INTO -- it is read once the hook finishes, because stderr is
    /// the documented delivery for an `asyncRewake` failure.
    pub fn register(
        self: *Registry,
        allocator: std.mem.Allocator,
        child: std.process.Child,
        event: hook_event.Event,
        rewake: bool,
        command: []const u8,
        timeout_ns: u64,
        stdin_path: ?[]u8,
        stderr_path: ?[]u8,
    ) !u64 {
        errdefer if (stdin_path) |p| {
            std.Io.Dir.cwd().deleteFile(rt.io, p) catch {};
            allocator.free(p);
        };
        errdefer if (stderr_path) |p| {
            std.Io.Dir.cwd().deleteFile(rt.io, p) catch {};
            allocator.free(p);
        };
        const cmd_copy = try allocator.dupe(u8, command);
        errdefer allocator.free(cmd_copy);

        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);

        const id = self.next_id;
        self.next_id += 1;
        // Mirror the pid where a signal handler can reach it, BEFORE the
        // append can fail: on OOM the `errdefer` path below kills the child
        // anyway, and an entry left in the mirror for a dead pid is harmless
        // (the sweep's `kill` just fails), while a tracked hook missing from
        // the mirror is the orphan.
        const group_pid: i32 = if (child.id) |pid| @intCast(pid) else 0;
        trackGroup(group_pid);
        try self.pending.append(allocator, .{
            .id = id,
            .child = child,
            .group_pid = group_pid,
            .event = event,
            .rewake = rewake,
            .command = cmd_copy,
            .start_ns = clock.nowNanos(),
            .timeout_ns = timeout_ns,
            .stdin_path = stdin_path,
            .stderr_path = stderr_path,
        });
        return id;
    }

    /// Number of hooks still in flight (test/observability aid).
    pub fn count(self: *Registry) usize {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        return self.pending.items.len;
    }

    /// Drain every finished background hook and return their parsed outcomes,
    /// removing them from the registry. A child that has not yet exited is left
    /// in place (its stdout pipe is still open). The acceptance contract: after
    /// the spawned child has terminated, one `checkResponses` call yields its
    /// response and empties the registry.
    ///
    /// "Finished" is detected by draining stdout to EOF: a child closes its
    /// stdout end on exit, so a `readStreaming` returning 0 means the writer is
    /// gone. We only `wait()` (which blocks) once EOF is observed, so a still-
    /// running child does not stall the poll. CLAUDE.md: pipes use
    /// `readStreaming` (pread is ESPIPE on pipes) and offsets are not tracked
    /// here because each `readStreaming` advances the stream.
    pub fn checkResponses(self: *Registry, allocator: std.mem.Allocator) ![]AsyncResponse {
        return self.collect(allocator, false);
    }

    /// Flush every remaining background hook at session end, blocking on each
    /// until it finishes (the session is ending, so a short block is fine).
    /// Same parse/return contract as `checkResponses`; the registry is emptied.
    pub fn finalizeAll(self: *Registry, allocator: std.mem.Allocator) ![]AsyncResponse {
        const responses = try self.collect(allocator, true);
        // `collect` removes each entry but keeps the list's backing store, so
        // a session that ran any background hook leaked it for the rest of
        // the process -- which a debug run reports as a SafeAllocator leak on
        // stderr at exit. The session is over and `collect(.., true)` drained
        // everything, so hand the store back here; `clear` is the only other
        // path that does, and it is the hard-reset one.
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        self.pending.clearAndFree(allocator);
        return responses;
    }

    /// Kill and drop any remaining background hooks without parsing their
    /// output. Used on a hard reset; CLAUDE.md: `kill` reaps internally, so do
    /// NOT `wait()` after.
    pub fn clear(self: *Registry, allocator: std.mem.Allocator) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        for (self.pending.items) |*p| {
            if (p.child.stdin) |f| {
                f.close(rt.io);
                p.child.stdin = null;
            }
            if (p.child.stdout) |f| {
                f.close(rt.io);
                p.child.stdout = null;
            }
            stopEntry(p);
            releaseEntry(allocator, p);
        }
        self.pending.clearAndFree(allocator);
    }

    /// Release everything an entry owns: its command copy, its prefetch
    /// buffer, and the two temp files it was wired to (unlinked, not just
    /// freed -- the stdin file is 0600 and carries the whole event payload, and
    /// the stderr file carries whatever the hook said about it).
    /// Stop a hook and drop it from the signal-safe mirror.
    ///
    /// Three steps, in this order and for these reasons: untrack first (a
    /// concurrent sweep must not aim at a pid we are about to reap), then
    /// SIGTERM the GROUP so whatever the hook body forked goes with it -- the
    /// grandchild `collect`'s timeout comment already names as a real shape --
    /// and SIGKILL it if it has not gone after a short grace period
    /// (`child_stop.stop`, which also reaps, so no `wait()` follows).
    fn stopEntry(p: *PendingAsyncHook) void {
        untrackGroup(p.group_pid);
        if (p.child.id != null) {
            @import("child_stop.zig").stop(&p.child);
        } else if (p.group_pid > 0) {
            std.posix.kill(-@as(std.posix.pid_t, @intCast(p.group_pid)), std.posix.SIG.TERM) catch {};
        }
    }

    fn releaseEntry(allocator: std.mem.Allocator, p: *PendingAsyncHook) void {
        // Every path that stops tracking an entry comes through here, so this
        // is the backstop that keeps the signal-safe mirror honest even when
        // the entry was drained rather than killed. By `group_pid`, not
        // `child.id`: `collect` reaps the child (which nulls `child.id`)
        // before it releases the entry, so reading the pid from the child
        // here untracked nothing at all.
        untrackGroup(p.group_pid);
        allocator.free(p.command);
        p.prefetched.deinit(allocator);
        if (p.stdin_path) |path| {
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
            allocator.free(path);
            p.stdin_path = null;
        }
        if (p.stderr_path) |path| {
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
            allocator.free(path);
            p.stderr_path = null;
        }
    }

    fn collect(self: *Registry, allocator: std.mem.Allocator, block_until_done: bool) ![]AsyncResponse {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);

        var out: std.ArrayList(AsyncResponse) = .empty;
        errdefer {
            for (out.items) |*r| r.deinit(allocator);
            out.deinit(allocator);
        }

        var i: usize = 0;
        while (i < self.pending.items.len) {
            var p = &self.pending.items[i];

            // The hook's own wall-clock budget, enforced here. Nothing else in
            // the tree reads `timeout_ns`, so without this a hook that keeps
            // its stdout open forever (it blocks after consuming the payload,
            // or leaves a grandchild holding the pipe) pinned `finalizeAll`
            // -- and the agent at turn end -- indefinitely.
            var timed_out = budgetExhausted(p);
            // `force` also covers the runaway-output cap: in both cases the
            // child must be killed rather than `wait()`ed on.
            var force = timed_out;

            if (!force) {
                // Drain stdout. On a non-blocking poll, a still-open pipe with
                // no data would otherwise make the read block; we only commit
                // to draining-to-completion when block_until_done is set or
                // the child's writer end has already closed (which
                // `childLikelyDone` detects via a zero-length read).
                if (!block_until_done and !childLikelyDone(allocator, p)) {
                    i += 1;
                    continue;
                }
            }

            // When the budget is already spent, skip the drain entirely: the
            // bytes we would wait for are exactly the ones that never arrive.
            const drained: ?[]u8 = if (force) null else blk: {
                const r = drainStdout(allocator, p) catch {
                    // Allocation failure mid-drain: how much is still coming
                    // is unknowable, and `wait()` would be the unbounded
                    // block again. Treat it like the budget running out.
                    force = true;
                    break :blk null;
                };
                switch (r.status) {
                    .eof => {},
                    .timed_out => {
                        timed_out = true;
                        force = true;
                    },
                    .overflow => force = true,
                }
                break :blk r.bytes;
            };
            defer if (drained) |d| allocator.free(d);

            const exit_code: u8 = if (force) blk: {
                // Kill before touching the pipe or reaping: a hook that
                // outran its budget is not going to exit on its own, and
                // `wait()` would be the same unbounded block. CLAUDE.md:
                // `kill` reaps internally, so no `wait()` afterwards.
                forceStop(p);
                break :blk 1;
            } else blk: {
                // Reap the child. wait() is safe now: stdout reached EOF, so
                // the process has closed its descriptors / is exiting.
                const term: std.process.Child.Term = if (p.child.id != null)
                    (p.child.wait(rt.io) catch std.process.Child.Term{ .unknown = 1 })
                else
                    std.process.Child.Term{ .exited = 0 };
                break :blk switch (term) {
                    .exited => |c| c,
                    else => 1,
                };
            };

            // When the drain was skipped, the only output we have is whatever
            // a previous probe already buffered; parse that rather than
            // discarding it.
            const parse_src: ?[]const u8 = drained orelse
                (if (p.prefetched.items.len > 0) p.prefetched.items else null);

            var response = buildResponse(allocator, p, parse_src, exit_code) catch AsyncResponse{
                .id = p.id,
                .event = p.event,
                .exit_code = exit_code,
                .rewake = p.rewake and exit_code == 2,
            };
            response.timed_out = timed_out;
            try out.append(allocator, response);

            releaseEntry(allocator, p);
            _ = self.pending.orderedRemove(i);
            // Do not advance i: the next item shifted into this slot.
        }

        return out.toOwnedSlice(allocator);
    }

    /// True once the entry has spent its `timeout_ns` budget. 0 means "no
    /// explicit timeout", in which case nothing is enforced here.
    fn budgetExhausted(p: *const PendingAsyncHook) bool {
        if (p.timeout_ns == 0) return false;
        const elapsed = clock.nowNanos() - p.start_ns;
        if (elapsed < 0) return false; // clock stepped backwards; give it the benefit
        return @as(u128, @intCast(elapsed)) >= p.timeout_ns;
    }

    /// Nanoseconds left in the entry's budget, or null when it has none.
    fn budgetRemainingNs(p: *const PendingAsyncHook) ?u64 {
        if (p.timeout_ns == 0) return null;
        const elapsed = clock.nowNanos() - p.start_ns;
        if (elapsed < 0) return p.timeout_ns;
        const spent: u128 = @intCast(elapsed);
        if (spent >= p.timeout_ns) return 0;
        return @intCast(p.timeout_ns - spent);
    }

    /// Kill a hook that outran its budget and close our ends of its pipes.
    /// The read end is closed WITHOUT another drain: a grandchild may still
    /// hold the write end open, and waiting on that is the hang being closed.
    fn forceStop(p: *PendingAsyncHook) void {
        stopEntry(p);
        if (p.child.stdout) |f| {
            f.close(rt.io);
            p.child.stdout = null;
        }
        if (p.child.stdin) |f| {
            f.close(rt.io);
            p.child.stdin = null;
        }
    }

    /// Heuristic for "the child has finished" without a non-blocking waitpid
    /// (the Io abstraction does not expose WNOHANG). We read what is there,
    /// bounded; a zero-length read means the writer end closed, i.e. the child
    /// exited. Any bytes read are stashed on the entry so the later full drain
    /// does not lose them. A child that has exited reads 0 promptly.
    ///
    /// Each read is bounded by `probe_slice_ns` so a child that is RUNNING AND
    /// SILENT -- which an unbounded read would sit on until it finally wrote
    /// or exited -- does not stall the turn-boundary poll.
    ///
    /// It LOOPS, and that is the whole point of the function: the common
    /// async hook writes its JSON line and exits, so the very first read
    /// returns bytes and the EOF is one read further on. A single probe
    /// therefore reported "not done" for a hook that had already finished,
    /// and only the NEXT poll could see it -- so delivery cost one extra turn
    /// boundary per 4096 bytes of output. In a `claude -p` run that is fatal
    /// rather than merely late: the boundaries are the rounds of one turn, a
    /// short run has two or three, and the hook was still "pending" when
    /// teardown finalized it as cancelled. Its `additionalContext` was then
    /// never delivered to anything, which is the documented behaviour
    /// ("Claude Code delivers the `additionalContext` ... on the next
    /// conversation turn") failing closed and silent.
    ///
    /// Still bounded, two ways: any read that finds nothing within the slice
    /// ends the poll with "not done" (a child that is streaming steadily is
    /// read while it has bytes and left alone the moment it pauses), and the
    /// buffer stops growing at `max_stdout_bytes`, the runaway-output cap.
    /// Hitting the cap also reports "done" -- the entry is then retired by
    /// `collect`, whose drain returns `.overflow` on the already-over-cap
    /// buffer without reading again and force-stops the child. "Done" here
    /// therefore means "`collect` can finish with this entry now", not
    /// "the child exited".
    ///
    /// Implementation note: to keep the registry simple and the acceptance
    /// tests deterministic, partial reads are buffered into `prefetched`.
    fn childLikelyDone(allocator: std.mem.Allocator, p: *PendingAsyncHook) bool {
        const out_file = p.child.stdout orelse return true; // no pipe -> reap now
        var buf: [4096]u8 = undefined;
        while (p.prefetched.items.len < max_stdout_bytes) {
            const n = readStreamingTimeout(out_file, &buf, probe_slice_ns) catch |err| switch (err) {
                // Still running with nothing to say: not done, and we did not
                // block on it.
                error.Timeout => return false,
                error.ReadFailed => return true,
            };
            if (n == 0) {
                // EOF: writer closed -> child is done.
                return true;
            }
            // Keep what was read and look for the EOF behind it.
            p.prefetched.appendSlice(allocator, buf[0..n]) catch return true;
        }
        // Past the runaway cap: report it as ready, because the handling it
        // needs is `collect`'s. The drain there sees a buffer already at the
        // cap, stops with `.overflow` WITHOUT a single further read, and
        // `collect` force-stops the child on that status -- so the entry is
        // retired on this poll with whatever it had written, instead of being
        // reported "not done" forever (which is what used to happen, one
        // extra poll per 4096 bytes).
        return true;
    }
};

/// How long one bounded read waits before handing control back to the
/// deadline check. Short enough that the turn-boundary poll is effectively
/// non-blocking; long enough not to spin on a chatty child.
const probe_slice_ns: u64 = 50 * std.time.ns_per_ms;

/// Cap on buffered hook stdout. Hitting it ends the drain and force-stops the
/// child, because the alternative (close the pipe, then `wait()`) is itself an
/// unbounded block.
const max_stdout_bytes: usize = 256 * 1024;

/// One read from `file`, bounded by `timeout_ns`. Returns the byte count, 0 at
/// end of stream, `error.Timeout` when the window closed with nothing to read,
/// or `error.ReadFailed` when no bounded read is available at all.
///
/// `std.Io.operateTimeout` is deliberately not used: when its timeout fires it
/// returns with the operation still in flight, pointing at its own stack
/// buffer. `Io.Batch` documents that a `cancel` may be deferred
/// unconditionally, which is what makes a deadline safe here.
fn readStreamingTimeout(file: std.Io.File, buf: []u8, timeout_ns: u64) error{ Timeout, ReadFailed }!usize {
    var storage: [1]std.Io.Operation.Storage = undefined;
    var batch: std.Io.Batch = .init(&storage);
    defer batch.cancel(rt.io);

    var vec: [1][]u8 = .{buf};
    batch.addAt(0, .{ .file_read_streaming = .{ .file = file, .data = &vec } });
    batch.awaitConcurrent(rt.io, .{ .duration = .{
        .raw = .{ .nanoseconds = @intCast(timeout_ns) },
        .clock = .awake,
    } }) catch |err| switch (err) {
        error.Timeout => return error.Timeout,
        // Cancellation, or an Io backend that cannot poll. There is no
        // bounded read to be had, and falling back to an unbounded one is the
        // hang this exists to prevent, so report failure and let the caller
        // stop reading.
        else => return error.ReadFailed,
    };
    const completion = batch.next() orelse return error.Timeout;
    // End of stream (and any read error) is reported as EOF, matching what the
    // previous unbounded loop did with its `catch break`.
    return completion.result.file_read_streaming catch 0;
}

/// Why a drain stopped.
const DrainStatus = enum {
    /// The writer end closed: the child is done and its output is complete.
    eof,
    /// The entry's `timeout_ns` budget ran out first. The child is still
    /// holding its stdout open and must be force-stopped, not waited on.
    timed_out,
    /// `max_stdout_bytes` of output was buffered. Same handling as a timeout.
    overflow,
};

const DrainResult = struct {
    /// Owned slice (caller frees), or null when nothing was read.
    bytes: ?[]u8,
    status: DrainStatus,
};

/// Read the rest of the child's stdout, prepending any bytes already
/// prefetched by `childLikelyDone`, and report why it stopped.
///
/// Each read is bounded by what is left of the entry's `timeout_ns` budget, so
/// a hook that keeps its stdout open forever -- it blocks after consuming the
/// payload, or it exits leaving a grandchild that inherited the pipe -- ends
/// the drain at its deadline instead of pinning the caller. An entry with no
/// explicit timeout (`timeout_ns == 0`) keeps the plain read-to-EOF loop.
/// CLAUDE.md: pipes use `readStreaming`, never `pread`.
fn drainStdout(allocator: std.mem.Allocator, p: *PendingAsyncHook) !DrainResult {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var status: DrainStatus = .eof;

    if (p.prefetched.items.len > 0) {
        try buf.appendSlice(allocator, p.prefetched.items);
    }

    if (p.child.stdout) |out_file| {
        var read_buf: [4096]u8 = undefined;
        while (true) {
            // The runaway cap is checked BEFORE each read, not after, and it
            // counts the bytes `childLikelyDone` prefetched. Checking it only
            // after a successful read made it unreachable on the two paths
            // that matter: the `error.Timeout => continue` branch below jumps
            // back over a check at the bottom of the loop, so a hook that had
            // already written its cap's worth and then went silent WITHOUT
            // exiting -- which is exactly the state `childLikelyDone` reports
            // "done" for -- span here until its whole `timeout_ns` was spent
            // (600 s for a command hook, with the registry mutex held), and an
            // entry with no budget at all fell into the unbounded read below
            // with the cap already blown. `>=` because `childLikelyDone` stops
            // prefetching at `>= max_stdout_bytes`, so an exact hit is over
            // the cap too, not one byte short of it.
            if (buf.items.len >= max_stdout_bytes) {
                status = .overflow;
                break;
            }
            if (Registry.budgetRemainingNs(p)) |remaining| {
                if (remaining == 0) {
                    status = .timed_out;
                    break;
                }
                const n = readStreamingTimeout(out_file, &read_buf, @min(remaining, probe_slice_ns)) catch |err| switch (err) {
                    // Nothing yet; loop so the budget and the cap get
                    // re-checked.
                    error.Timeout => continue,
                    error.ReadFailed => break,
                };
                if (n == 0) break;
                try buf.appendSlice(allocator, read_buf[0..n]);
            } else {
                const n = out_file.readStreaming(rt.io, &.{&read_buf}) catch break;
                if (n == 0) break;
                try buf.appendSlice(allocator, read_buf[0..n]);
            }
        }
        if (status == .eof) {
            out_file.close(rt.io);
            p.child.stdout = null;
        }
    }
    if (status == .eof) {
        if (p.child.stdin) |in_file| {
            in_file.close(rt.io);
            p.child.stdin = null;
        }
    }

    if (buf.items.len == 0) {
        buf.deinit(allocator);
        return .{ .bytes = null, .status = status };
    }
    return .{ .bytes = try buf.toOwnedSlice(allocator), .status = status };
}

/// Parse a finished hook's output into an AsyncResponse: the first sync JSON
/// line of stdout for the contract carriers, and stderr for the reason.
///
/// The reason's precedence is the documented one, stderr FIRST: "The hook's
/// stderr, or stdout if stderr is empty, is shown to Claude as a system
/// reminder so it can react to a long-running background failure." Before
/// stderr was captured at all, a plain `echo why >&2; exit 2` rewake hook
/// produced a null reason, and the wake the model received said only that a
/// background hook had asked it to continue -- the mechanism worked and
/// delivered nothing, which is the worst of the two failure modes because
/// nothing looks broken.
///
/// The JSON carriers sit between the two: a hook that printed a `reason` /
/// `stopReason` on stdout said it deliberately, so that still beats the raw
/// stdout bytes. Raw stdout is the last resort and only when it is not the
/// contract JSON object itself -- handing the model `{"systemMessage":"..."}`
/// as the reason would just be reciting field names at it.
fn buildResponse(allocator: std.mem.Allocator, p: *PendingAsyncHook, drained: ?[]const u8, exit_code: u8) !AsyncResponse {
    var response = AsyncResponse{
        .id = p.id,
        .event = p.event,
        .exit_code = exit_code,
        .rewake = p.rewake and exit_code == 2,
    };

    const stderr_bytes: ?[]u8 = readStderrFile(allocator, p);
    defer if (stderr_bytes) |b| allocator.free(b);
    const stderr_text: []const u8 = if (stderr_bytes) |b| std.mem.trim(u8, b, " \t\r\n") else "";

    const bytes = drained orelse {
        if (stderr_text.len > 0) response.reason = try allocator.dupe(u8, stderr_text);
        return response;
    };
    // The first JSON line is the sync contract line; parse it the same way a
    // synchronous hook's stdout is parsed.
    const first_line = firstJsonLine(bytes);
    var parsed = hook_io.parseOutput(allocator, first_line);
    defer parsed.deinit();

    if (parsed.output.additional_context) |ac| {
        response.additional_context = try allocator.dupe(u8, ac);
    }
    if (parsed.output.system_message) |sm| {
        response.system_message = try allocator.dupe(u8, sm);
    }
    const json_reason = parsed.output.stop_reason orelse parsed.output.reason orelse parsed.output.permission_decision_reason;
    const plain_stdout: []const u8 = if (parsed.isJsonObject()) "" else std.mem.trim(u8, bytes, " \t\r\n");
    const reason: ?[]const u8 = if (stderr_text.len > 0)
        stderr_text
    else if (json_reason) |r|
        r
    else if (plain_stdout.len > 0)
        plain_stdout
    else
        null;
    if (reason) |r| {
        response.reason = try allocator.dupe(u8, r);
    }
    return response;
}

/// Read the entry's stderr capture file, or null when it has none, is empty, or
/// cannot be read. Never an error: a missing capture file just means the hook
/// said nothing on stderr.
///
/// Only the first `max_stderr_bytes` are read, and a longer capture is
/// TRUNCATED rather than rejected. A size limit that errors instead would turn
/// a chatty hook's failure into no reason at all -- the same silent delivery
/// failure this whole capture exists to close -- and the text's destination is
/// a system reminder, where the first few kilobytes are what a reader of it
/// will act on anyway.
fn readStderrFile(allocator: std.mem.Allocator, p: *const PendingAsyncHook) ?[]u8 {
    const path = p.stderr_path orelse return null;
    const file = std.Io.Dir.cwd().openFile(rt.io, path, .{}) catch return null;
    defer file.close(rt.io);

    const buf = allocator.alloc(u8, max_stderr_bytes) catch return null;
    defer allocator.free(buf);
    var filled: usize = 0;
    while (filled < buf.len) {
        // CLAUDE.md: the offset has to advance across iterations -- a fixed 0
        // re-reads the first bytes forever.
        const n = file.readPositionalAll(rt.io, buf[filled..], filled) catch break;
        if (n == 0) break;
        filled += n;
    }
    if (filled == 0) return null;
    // Duped rather than returned as a prefix of `buf`: the caller frees what it
    // gets, and freeing a short prefix of a longer allocation is not the same
    // free the allocator made.
    return allocator.dupe(u8, buf[0..filled]) catch null;
}

/// How much of a background hook's stderr is read back as its reason. The
/// destination is a system reminder, and the hooks contract caps every such
/// string at 10,000 characters ("A hook's `additionalContext`, `systemMessage`,
/// and `initialUserMessage` strings, and its plain stdout, are capped at 10,000
/// characters"), so reading more would only be discarded downstream.
const max_stderr_bytes: usize = 10 * 1024;

/// Return the first non-empty line of `bytes` (the reference reads the first
/// JSON line of an async hook's stdout). Falls back to the whole buffer trimmed.
fn firstJsonLine(bytes: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return std.mem.trim(u8, bytes, " \t\r\n");
}

/// The single process-global registry instance.
pub var instance: Registry = .{};

// --- The signal-safe pid mirror (bench-r22 run-termination-and-orphans) ----
//
// `Registry.pending` is behind a mutex and its entries own allocations, so it
// cannot be touched from a signal handler or from an `atexit` sweep. That left
// an async hook that was still running when zcode went away with nothing to
// end it: `clear` is called from one test and nowhere in production, and the
// agent loop's `finalizeAll` only drains hooks that have FINISHED. A
// `SessionEnd` hook that starts a watcher, or any async hook that simply
// outlives the turn, survived the session.
//
// This mirror is the handle those paths can use: a fixed table of atomics,
// written under the registry mutex and read with nothing but atomic loads plus
// `kill`. It holds each hook's process-GROUP id, which is also its pid --
// `spawnAsyncCommand` now spawns with `pgid = 0` so the hook leads its own
// group and one send reaches whatever the hook body forked. Signalling the bare
// pid would take `sh -c '<body>'` down and leave the body's own children, which
// `collect`'s timeout path already names as a real shape ("it leaves a
// grandchild holding the pipe").

/// How many in-flight async hooks the mirror can hold. Past this the hook still
/// runs and is still drained normally; only the emergency sweep cannot reach
/// it. Async hooks are rare and short-lived, so the table is small.
pub const max_tracked_groups = 32;

var tracked_groups: [max_tracked_groups]std.atomic.Value(i32) = @splat(std.atomic.Value(i32).init(0));

fn trackGroup(pid: i32) void {
    if (pid <= 0) return;
    for (&tracked_groups) |*slot| {
        if (slot.cmpxchgStrong(0, pid, .acq_rel, .acquire) == null) return;
    }
}

fn untrackGroup(pid: i32) void {
    if (pid <= 0) return;
    for (&tracked_groups) |*slot| {
        if (slot.load(.acquire) == pid) {
            slot.store(0, .release);
            return;
        }
    }
}

/// SIGTERM every in-flight async hook's process group, without waiting and
/// without allocating. Safe from a signal handler, and what `main.zig` calls on
/// SIGINT / SIGTERM / SIGHUP / SIGQUIT and from its `atexit` sweep.
pub fn killTrackedGroups() void {
    for (&tracked_groups) |*slot| {
        const pid = slot.swap(0, .acq_rel);
        if (pid <= 0) continue;
        const pid_t: std.posix.pid_t = @intCast(pid);
        // Group first; the bare pid only as a fallback for a child that is not
        // a group leader after all.
        std.posix.kill(-pid_t, std.posix.SIG.TERM) catch {
            std.posix.kill(pid_t, std.posix.SIG.TERM) catch {};
        };
    }
}

/// Copy every tracked async hook's process group into `out` without clearing
/// the mirror, and return how many were written. Atomic loads only; see
/// `core/exit_children.zig` for why the exit paths need it before
/// `killTrackedGroups` empties the table.
pub fn snapshotGroups(out: []i32) usize {
    var n: usize = 0;
    for (&tracked_groups) |*slot| {
        const pid = slot.load(.acquire);
        if (pid > 0 and n < out.len) {
            out[n] = pid;
            n += 1;
        }
    }
    return n;
}

/// How many async hooks the emergency sweep can currently reach. Observability
/// for the tests; the registry's own `count` is the authority on what is
/// pending.
pub fn trackedGroupCount() usize {
    var n: usize = 0;
    for (&tracked_groups) |*slot| {
        if (slot.load(.acquire) > 0) n += 1;
    }
    return n;
}

/// Test-only: empty the mirror. It is process-global, so an entry left behind
/// would change what the next test measures.
pub fn resetTrackedGroupsForTest() void {
    for (&tracked_groups) |*slot| slot.store(0, .release);
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "register then checkResponses drains a finished async hook and empties the registry" {
    const alloc = testing.allocator;
    var reg: Registry = .{};
    defer reg.clear(alloc);

    // A fast async hook: print a JSON contract line, then exit 0.
    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "echo '{\"hookSpecificOutput\":{\"additionalContext\":\"ASYNC_CTX\"}}'; exit 0" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    _ = try reg.register(alloc, child, .post_tool_use, false, "echo", 0, null, null);
    child = undefined; // ownership moved into the registry

    try testing.expectEqual(@as(usize, 1), reg.count());

    // Give the child a beat to finish, then poll until it is drained.
    var responses: []AsyncResponse = &.{};
    var attempt: usize = 0;
    while (attempt < 200) : (attempt += 1) {
        clock.sleepNanos(10 * std.time.ns_per_ms);
        responses = try reg.checkResponses(alloc);
        if (responses.len > 0) break;
        alloc.free(responses);
        responses = &.{};
    }
    defer freeResponses(alloc, responses);

    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expectEqual(@as(usize, 0), reg.count());
    try testing.expect(responses[0].additional_context != null);
    try testing.expectEqualStrings("ASYNC_CTX", responses[0].additional_context.?);
    try testing.expectEqual(@as(u8, 0), responses[0].exit_code);
}

test "finalizeAll flushes a still-pending async hook by blocking on it" {
    const alloc = testing.allocator;
    var reg: Registry = .{};
    defer reg.clear(alloc);

    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "echo '{}'; exit 0" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    _ = try reg.register(alloc, child, .stop, false, "echo", 0, null, null);
    child = undefined;

    const responses = try reg.finalizeAll(alloc);
    defer freeResponses(alloc, responses);
    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expectEqual(@as(usize, 0), reg.count());
}

test "finalizeAll enforces timeout_ns on a hook that never exits" {
    // Regression: `timeout_ns` was stored and never read, so `finalizeAll`
    // sat in `drainStdout`'s read-to-EOF loop with no deadline. A hook that
    // consumes its payload and then blocks forever -- or that exits leaving a
    // grandchild holding its stdout open, which is why the pipe never reaches
    // EOF here -- hung the agent at turn end indefinitely.
    const alloc = testing.allocator;
    var reg: Registry = .{};
    defer reg.clear(alloc);

    // `sh` forks for a multi-command list, so the inner `sleep` inherits the
    // stdout pipe: killing the shell alone would NOT close the writer end.
    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "echo '{\"hookSpecificOutput\":{\"additionalContext\":\"PARTIAL\"}}'; sleep 600; :" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        // Its own process group, as the production spawn in hooks.zig asks
        // for: without it the registry's group kill misses, only `sh` dies,
        // and the `sleep 600` it forked outlived the test binary.
        .pgid = 0,
    });
    // A 200 ms budget stands in for the real per-hook timeout.
    _ = try reg.register(alloc, child, .post_tool_use, true, "sleep", 200 * std.time.ns_per_ms, null, null);
    child = undefined;

    const started = clock.nowNanos();
    const responses = try reg.finalizeAll(alloc);
    defer freeResponses(alloc, responses);
    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);

    // Bounded: the pre-fix code never returned from this call at all.
    try testing.expect(elapsed_ms < 30_000);
    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expect(responses[0].timed_out);
    // A synthetic exit code, so a rewake hook is NOT woken by a timeout.
    try testing.expectEqual(@as(u8, 1), responses[0].exit_code);
    try testing.expect(!responses[0].rewake);
    // Whatever the hook managed to emit before it hung is still parsed.
    try testing.expect(responses[0].additional_context != null);
    try testing.expectEqualStrings("PARTIAL", responses[0].additional_context.?);
    // The entry is released, not left pending.
    try testing.expectEqual(@as(usize, 0), reg.count());
}

test "checkResponses does not block on a running but silent hook" {
    // The turn-boundary poll used a single unbounded read as its "is it done"
    // probe, which parks on a child that is alive and has written nothing.
    const alloc = testing.allocator;
    var reg: Registry = .{};
    defer reg.clear(alloc);

    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "sleep 600" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        // Its own process group, as the production spawn in hooks.zig asks
        // for: without it the registry's group kill misses, only `sh` dies,
        // and the `sleep 600` it forked outlived the test binary.
        .pgid = 0,
    });
    _ = try reg.register(alloc, child, .post_tool_use, false, "sleep", 60 * std.time.ns_per_s, null, null);
    child = undefined;

    const started = clock.nowNanos();
    const responses = try reg.checkResponses(alloc);
    defer freeResponses(alloc, responses);
    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);

    try testing.expect(elapsed_ms < 5_000);
    // Still running, so nothing is drained and the entry stays pending.
    try testing.expectEqual(@as(usize, 0), responses.len);
    try testing.expectEqual(@as(usize, 1), reg.count());
}

test "checkResponses does not block on a hook that ran away and then went silent" {
    // Regression (bench-r17 r2): `childLikelyDone` reports "done" the moment
    // `prefetched` reaches `max_stdout_bytes`, but `collect` sets `force` only
    // from `budgetExhausted` -- so an over-cap entry went on to `drainStdout`
    // anyway. There the read loop's `error.Timeout => continue` branch jumped
    // straight back over the overflow check at the bottom, so a hook that had
    // written its cap's worth of output and then went silent WITHOUT exiting
    // span in that loop until its whole `timeout_ns` was spent. A command
    // hook's default budget is `COMMAND_HOOK_TIMEOUT_MS` = 600_000, so the
    // supposedly non-blocking round-boundary poll could hold the registry
    // mutex -- and the agent -- for ten minutes.
    //
    // The child writes EXACTLY `max_stdout_bytes` and then sleeps: that is the
    // state the bug needs, because it leaves nothing behind in the pipe for
    // the drain's first read to find.
    const alloc = testing.allocator;
    var reg: Registry = .{};
    defer reg.clear(alloc);

    const json_line = "{\"hookSpecificOutput\":{\"additionalContext\":\"OVERCAP\"}}";
    const pad = max_stdout_bytes - (json_line.len + 1);
    const script = try std.fmt.allocPrint(
        alloc,
        "printf '%s\\n' '{s}'; head -c {d} /dev/zero | tr '\\0' x; sleep 600",
        .{ json_line, pad },
    );
    defer alloc.free(script);

    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", script },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        // Its own process group, as the production spawn in hooks.zig asks
        // for: without it the registry's group kill misses, only `sh` dies,
        // and the `sleep 600` it forked outlived the test binary.
        .pgid = 0,
    });
    // A 20 s budget stands in for the 600 s default: long enough that burning
    // it is unmistakable, short enough that a regression fails rather than
    // hangs the suite.
    _ = try reg.register(alloc, child, .post_tool_use, false, "runaway", 20 * std.time.ns_per_s, null, null);
    child = undefined;

    // Poll the way a turn does. Every INDIVIDUAL poll must come back promptly;
    // the loop exists only because the child may still be mid-write when the
    // first one runs.
    var responses: []AsyncResponse = &.{};
    const loop_started = clock.nowNanos();
    var attempt: usize = 0;
    while (attempt < 300) : (attempt += 1) {
        const started = clock.nowNanos();
        responses = try reg.checkResponses(alloc);
        const poll_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
        try testing.expect(poll_ms < 5_000);
        if (responses.len > 0) break;
        alloc.free(responses);
        responses = &.{};
        clock.sleepNanos(10 * std.time.ns_per_ms);
    }
    defer freeResponses(alloc, responses);
    const total_ms = @divTrunc(clock.nowNanos() - loop_started, std.time.ns_per_ms);

    // The over-cap entry is dealt with, not left pending, and the budget was
    // not burned to deal with it.
    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expectEqual(@as(usize, 0), reg.count());
    try testing.expect(total_ms < 15_000);
    // Cut off at the cap, not timed out: the hook was stopped for writing too
    // much, which is a distinct outcome from outliving its budget.
    try testing.expect(!responses[0].timed_out);
    try testing.expectEqual(@as(u8, 1), responses[0].exit_code);
    // And the bytes it had already written are still parsed, so a runaway hook
    // whose contract line came first is not silently discarded.
    try testing.expect(responses[0].additional_context != null);
    try testing.expectEqualStrings("OVERCAP", responses[0].additional_context.?);
}

test "asyncRewake hook exiting 2 surfaces rewake with its reason" {
    const alloc = testing.allocator;
    var reg: Registry = .{};
    defer reg.clear(alloc);

    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "echo '{\"stopReason\":\"wake up\"}'; exit 2" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    _ = try reg.register(alloc, child, .stop, true, "echo", 0, null, null);
    child = undefined;

    const responses = try reg.finalizeAll(alloc);
    defer freeResponses(alloc, responses);
    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expect(responses[0].rewake);
    try testing.expectEqual(@as(u8, 2), responses[0].exit_code);
    try testing.expect(responses[0].reason != null);
    try testing.expectEqualStrings("wake up", responses[0].reason.?);
}

/// Spawn `script` with its stderr captured into a temp file, hand both to
/// `reg`, and finalize -- the shape `hooks.spawnAsyncCommand` builds, reduced to
/// what these tests need.
fn registerWithCapturedStderr(
    alloc: std.mem.Allocator,
    reg: *Registry,
    script: []const u8,
    rewake: bool,
) ![]AsyncResponse {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(dir);
    const err_path = try std.fmt.allocPrint(alloc, "{s}/stderr.txt", .{dir});
    // Ownership moves to the registry, which unlinks and frees it when drained.
    errdefer alloc.free(err_path);

    const full = try std.fmt.allocPrint(alloc, "{{ {s} ; }} 2> '{s}'", .{ script, err_path });
    defer alloc.free(full);

    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", full },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    _ = try reg.register(alloc, child, .post_tool_use, rewake, "hook", 0, null, err_path);
    child = undefined;
    return reg.finalizeAll(alloc);
}

test "a background hook's stderr becomes its reason (the asyncRewake delivery)" {
    const alloc = testing.allocator;
    var reg: Registry = .{};
    defer reg.clear(alloc);

    // The documented delivery: "The hook's stderr, or stdout if stderr is
    // empty, is shown to Claude as a system reminder so it can react to a
    // long-running background failure." Stderr used to be `.ignore`d at the
    // spawn, so the canonical `echo why >&2; exit 2` rewake hook woke the model
    // with a null reason -- the wake fired and carried nothing.
    const responses = try registerWithCapturedStderr(alloc, &reg, "printf 'the background check failed\\n' >&2; exit 2", true);
    defer freeResponses(alloc, responses);

    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expect(responses[0].rewake);
    try testing.expectEqual(@as(u8, 2), responses[0].exit_code);
    try testing.expect(responses[0].reason != null);
    try testing.expectEqualStrings("the background check failed", responses[0].reason.?);
}

test "a background hook's stderr beats its stdout, and stdout is the fallback" {
    const alloc = testing.allocator;

    {
        // "The hook's stderr, OR stdout if stderr is empty" -- stderr first.
        var reg: Registry = .{};
        defer reg.clear(alloc);
        const responses = try registerWithCapturedStderr(alloc, &reg, "echo FROM_STDOUT; printf 'FROM_STDERR\\n' >&2; exit 2", true);
        defer freeResponses(alloc, responses);
        try testing.expectEqualStrings("FROM_STDERR", responses[0].reason.?);
    }
    {
        // Silent on stderr: the plain stdout is what the model is told.
        var reg: Registry = .{};
        defer reg.clear(alloc);
        const responses = try registerWithCapturedStderr(alloc, &reg, "echo FROM_STDOUT; exit 2", true);
        defer freeResponses(alloc, responses);
        try testing.expectEqualStrings("FROM_STDOUT", responses[0].reason.?);
    }
    {
        // A hook whose stdout IS the contract JSON still speaks through the
        // contract, not through its own field names.
        var reg: Registry = .{};
        defer reg.clear(alloc);
        const responses = try registerWithCapturedStderr(alloc, &reg, "echo '{\"stopReason\":\"from json\"}'; exit 2", true);
        defer freeResponses(alloc, responses);
        try testing.expectEqualStrings("from json", responses[0].reason.?);
    }
}

test "a drained background hook's stderr capture file is unlinked" {
    const alloc = testing.allocator;
    var reg: Registry = .{};
    defer reg.clear(alloc);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(dir);
    const err_path = try std.fmt.allocPrint(alloc, "{s}/stderr.txt", .{dir});
    errdefer alloc.free(err_path);
    const probe = try alloc.dupe(u8, err_path);
    defer alloc.free(probe);

    const full = try std.fmt.allocPrint(alloc, "printf 'x\\n' >&2 2> '{s}'; exit 0", .{err_path});
    defer alloc.free(full);
    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", full },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    _ = try reg.register(alloc, child, .post_tool_use, false, "hook", 0, null, err_path);
    child = undefined;

    const responses = try reg.finalizeAll(alloc);
    freeResponses(alloc, responses);

    // The capture carries whatever the hook said about its own failure, so it
    // does not get to outlive the entry any more than the stdin payload does.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(rt.io, probe, .{}),
    );
}

test "bench-r22: the emergency sweep ends an async hook and everything it forked" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    const test_helpers = @import("test_helpers.zig");
    resetTrackedGroupsForTest();
    defer resetTrackedGroupsForTest();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(dir);

    var reg: Registry = .{};
    defer reg.clear(alloc);

    // A hook that never exits and whose real work is a SEPARATE process: the
    // outer `sh` backgrounds an inner `sh` and then `wait`s, so both are alive
    // and both are in the group. The inner one is the whole point. Before this
    // lane nothing in production ended either of them -- the agent loop drains
    // only hooks that have FINISHED and `Registry.clear` is called from a
    // single test -- so an async hook still in flight at session end outlived
    // the session, and a fix that reaped just the `sh -c` wrapper would have
    // left the inner process exactly as orphaned as before.
    //
    // The inner process records its own pid, because that is the pid the
    // assertion needs. This cannot be asserted by process GROUP: the outer
    // `sh` is this test's direct child and the sweep deliberately does not
    // reap (it has to be safe from a signal handler), so it becomes a zombie
    // -- and a zombie is still a member of its process group, which would make
    // a `kill(-pgid, 0)` probe answer "alive" forever. The inner process is a
    // GRANDchild, so when it dies init reaps it and the probe is honest.
    const body = try std.fmt.allocPrint(
        alloc,
        "sh -c 'echo $$ > {s}/inner.pid; while :; do sleep 0.2; done' & wait",
        .{dir},
    );
    defer alloc.free(body);

    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", body },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        // `spawnAsyncCommand` spawns with this, so the test has to as well:
        // the sweep aims at a process GROUP, and a child that merely inherited
        // the test runner's group would make `kill(-pid)` either a no-op or an
        // attack on the test runner.
        .pgid = 0,
    });
    const outer: std.posix.pid_t = child.id.?;
    errdefer std.posix.kill(-outer, std.posix.SIG.KILL) catch {};

    _ = try reg.register(alloc, child, .post_tool_use, false, "watcher", 0, null, null);
    child = undefined; // ownership moved into the registry

    // The mirror the signal handler reads is populated by `register` itself,
    // not by a separate call a future caller could forget.
    try testing.expectEqual(@as(usize, 1), trackedGroupCount());

    const inner = try awaitInnerPid(alloc, &tmp);
    try testing.expect(inner > 0);
    try testing.expect(pidStillAlive(inner));

    // Exactly what `main.zig`'s signal handler and its `atexit` sweep call:
    // atomic loads plus `kill`, no mutex, no allocation, no waiting.
    killTrackedGroups();

    var n: usize = 0;
    while (n < 250 and pidStillAlive(inner)) : (n += 1) {
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    if (pidStillAlive(inner)) {
        std.debug.print("async hook grandchild {d} survived the sweep (group {d})\n", .{ inner, outer });
        return error.AsyncHookOrphaned;
    }
    // And the mirror is empty again, so a second sweep cannot aim at a pid the
    // OS may have reused.
    try testing.expectEqual(@as(usize, 0), trackedGroupCount());
}

/// Poll for the pid the hook's inner process wrote, so the assertion is about
/// a process that demonstrably existed rather than one that may never have
/// started.
fn awaitInnerPid(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) !std.posix.pid_t {
    var n: usize = 0;
    while (n < 300) : (n += 1) {
        if (tmp.dir.readFileAlloc(rt.io, "inner.pid", allocator, .limited(32))) |bytes| {
            defer allocator.free(bytes);
            const text = std.mem.trim(u8, bytes, " \t\r\n");
            if (text.len > 0) {
                if (std.fmt.parseInt(i32, text, 10)) |pid| return @intCast(pid) else |_| {}
            }
        } else |_| {}
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    return error.InnerProcessNeverStarted;
}

/// `kill(pid, 0)`: does this process still exist? EPERM counts as alive.
fn pidStillAlive(pid: std.posix.pid_t) bool {
    if (pid <= 0) return false;
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return true;
}

test "bench-r22: draining a finished async hook also clears the sweep mirror" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    resetTrackedGroupsForTest();
    defer resetTrackedGroupsForTest();

    var reg: Registry = .{};
    defer reg.clear(alloc);

    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "echo '{\"hookSpecificOutput\":{\"additionalContext\":\"DONE\"}}'; exit 0" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    _ = try reg.register(alloc, child, .post_tool_use, false, "echo", 0, null, null);
    child = undefined;
    try testing.expectEqual(@as(usize, 1), trackedGroupCount());

    // A hook that finishes normally leaves the mirror on the ordinary drain
    // path, not only on the kill path. Otherwise the mirror fills up with dead
    // pids over a long session and the sweep ends up signalling whatever the
    // OS reused those numbers for.
    var responses: []AsyncResponse = &.{};
    var attempt: usize = 0;
    while (attempt < 300) : (attempt += 1) {
        clock.sleepNanos(10 * std.time.ns_per_ms);
        responses = try reg.checkResponses(alloc);
        if (responses.len > 0) break;
        alloc.free(responses);
        responses = &.{};
    }
    defer freeResponses(alloc, responses);
    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expectEqual(@as(usize, 0), reg.count());
    try testing.expectEqual(@as(usize, 0), trackedGroupCount());
}
