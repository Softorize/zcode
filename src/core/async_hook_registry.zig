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
    pub fn register(
        self: *Registry,
        allocator: std.mem.Allocator,
        child: std.process.Child,
        event: hook_event.Event,
        rewake: bool,
        command: []const u8,
        timeout_ns: u64,
        stdin_path: ?[]u8,
    ) !u64 {
        errdefer if (stdin_path) |p| {
            std.Io.Dir.cwd().deleteFile(rt.io, p) catch {};
            allocator.free(p);
        };
        const cmd_copy = try allocator.dupe(u8, command);
        errdefer allocator.free(cmd_copy);

        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);

        const id = self.next_id;
        self.next_id += 1;
        try self.pending.append(allocator, .{
            .id = id,
            .child = child,
            .event = event,
            .rewake = rewake,
            .command = cmd_copy,
            .start_ns = clock.nowNanos(),
            .timeout_ns = timeout_ns,
            .stdin_path = stdin_path,
        });
        return id;
    }

    /// Number of hooks still in flight (test/observability aid).
    pub fn count(self: *Registry) usize {
        self.mutex.lock(rt.io) catch {};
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
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        self.pending.clearAndFree(allocator);
        return responses;
    }

    /// Kill and drop any remaining background hooks without parsing their
    /// output. Used on a hard reset; CLAUDE.md: `kill` reaps internally, so do
    /// NOT `wait()` after.
    pub fn clear(self: *Registry, allocator: std.mem.Allocator) void {
        self.mutex.lock(rt.io) catch {};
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
            if (p.child.id != null) p.child.kill(rt.io);
            releaseEntry(allocator, p);
        }
        self.pending.clearAndFree(allocator);
    }

    /// Release everything an entry owns: its command copy, its prefetch
    /// buffer, and the stdin temp file it was fed from (unlinked, not just
    /// freed -- the file is 0600 and carries the whole event payload).
    fn releaseEntry(allocator: std.mem.Allocator, p: *PendingAsyncHook) void {
        allocator.free(p.command);
        p.prefetched.deinit(allocator);
        if (p.stdin_path) |path| {
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
            allocator.free(path);
            p.stdin_path = null;
        }
    }

    fn collect(self: *Registry, allocator: std.mem.Allocator, block_until_done: bool) ![]AsyncResponse {
        self.mutex.lock(rt.io) catch {};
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
        if (p.child.id != null) p.child.kill(rt.io);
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

/// Parse a finished hook's stdout (first sync JSON line) into an AsyncResponse.
fn buildResponse(allocator: std.mem.Allocator, p: *PendingAsyncHook, drained: ?[]const u8, exit_code: u8) !AsyncResponse {
    var response = AsyncResponse{
        .id = p.id,
        .event = p.event,
        .exit_code = exit_code,
        .rewake = p.rewake and exit_code == 2,
    };

    const bytes = drained orelse return response;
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
    const reason = parsed.output.stop_reason orelse parsed.output.reason orelse parsed.output.permission_decision_reason;
    if (reason) |r| {
        response.reason = try allocator.dupe(u8, r);
    }
    return response;
}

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
    _ = try reg.register(alloc, child, .post_tool_use, false, "echo", 0, null);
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
    _ = try reg.register(alloc, child, .stop, false, "echo", 0, null);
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
    });
    // A 200 ms budget stands in for the real per-hook timeout.
    _ = try reg.register(alloc, child, .post_tool_use, true, "sleep", 200 * std.time.ns_per_ms, null);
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
    });
    _ = try reg.register(alloc, child, .post_tool_use, false, "sleep", 60 * std.time.ns_per_s, null);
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
    });
    // A 20 s budget stands in for the 600 s default: long enough that burning
    // it is unmistakable, short enough that a regression fails rather than
    // hangs the suite.
    _ = try reg.register(alloc, child, .post_tool_use, false, "runaway", 20 * std.time.ns_per_s, null);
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
    _ = try reg.register(alloc, child, .stop, true, "echo", 0, null);
    child = undefined;

    const responses = try reg.finalizeAll(alloc);
    defer freeResponses(alloc, responses);
    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expect(responses[0].rewake);
    try testing.expectEqual(@as(u8, 2), responses[0].exit_code);
    try testing.expect(responses[0].reason != null);
    try testing.expectEqualStrings("wake up", responses[0].reason.?);
}
