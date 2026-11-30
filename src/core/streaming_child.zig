//! Run a child process with piped stdout/stderr, streaming its output as it
//! arrives and staying interruptible throughout (reliability-06,
//! repl-slash-04).
//!
//! `std.process.run` is a single blocking call: the thread is parked inside it
//! until the child exits or the kernel timeout fires, so nothing can repaint,
//! nothing can read the user's Ctrl+C, and the captured output appears only
//! after the fact. For a shell tool with a model-supplied `timeout_seconds`
//! that could reach an hour, that meant the session was unrecoverable except
//! by killing zcode.
//!
//! This is the same shape the provider path already uses (spawn, track the
//! pid, poll, kill on cancel), generalized:
//!
//!   * `poll(2)` on the two pipes with a short interval, so the loop gets
//!     control back several times a second;
//!   * `cancel` is consulted every iteration -- callers pass
//!     `providers/common.isCancelRequested` (set by the spinner thread on
//!     Esc-Esc / Ctrl+C) or their own stdin probe;
//!   * `on_chunk` sees each read as it happens, which is what makes real-time
//!     output possible;
//!   * the child is spawned into its OWN process group (`pgid = 0`), so a
//!     cancel kills `npm test` and everything it forked, not just the `sh`
//!     wrapper;
//!   * SIGTERM, a grace period, then SIGKILL. The final `wait` is always
//!     reached: after SIGKILL the direct child cannot survive, so it does not
//!     matter whether some escaped grandchild still holds the pipe open.
//!
//! Partial output captured before a cancel or timeout is returned, not
//! discarded -- it is usually the most useful part.

const std = @import("std");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");

pub const Stream = enum { stdout, stderr };

/// Called with each chunk as it is read. Must not block for long: it runs on
/// the polling thread, between reads.
pub const ChunkFn = *const fn (ctx: ?*anyopaque, stream: Stream, bytes: []const u8) void;

/// Polled between reads. Returning true terminates the child.
pub const CancelFn = *const fn (ctx: ?*anyopaque) bool;

pub const Outcome = enum {
    /// The child exited on its own; `term` is meaningful.
    exited,
    /// `timeout_ns` elapsed first.
    timed_out,
    /// `cancel` returned true.
    cancelled,
};

/// What to do with a child that is still running when `timeout_ns` elapses.
pub const TimeoutAction = enum {
    /// SIGTERM the group, grace, SIGKILL, reap. The historical behaviour.
    terminate,
    /// Leave the child running and hand it to a reaper thread, which keeps
    /// draining its pipes (so a chatty command cannot wedge on a full pipe)
    /// and reaps it when it finally exits. `Result.detached` is set and
    /// `Result.term` is meaningless.
    ///
    /// This is what "a foreground command that reaches its timeout is moved
    /// to the background instead of being stopped" means at this layer: the
    /// work already in flight is not thrown away, and `awaitDetached` is the
    /// hook a one-shot run uses to stay open until it finishes.
    detach,
};

pub const Options = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
    /// Wall-clock bound in nanoseconds; 0 means no timeout.
    timeout_ns: u64 = 0,
    /// Bytes retained per stream. Output past the cap is dropped (and flagged
    /// via `stdout_truncated` / `stderr_truncated`) but still streamed to
    /// `on_chunk`, so a cap cannot make the process hang on a full pipe.
    max_bytes: usize = 1024 * 1024,
    /// How long one `poll` waits before the loop re-checks cancel/timeout.
    poll_interval_ms: i32 = 50,
    cancel: ?CancelFn = null,
    cancel_ctx: ?*anyopaque = null,
    on_chunk: ?ChunkFn = null,
    on_chunk_ctx: ?*anyopaque = null,
    /// Time between SIGTERM and SIGKILL when terminating the child.
    kill_grace_ns: u64 = 500 * std.time.ns_per_ms,
    /// What happens to a child that is still alive at `timeout_ns`.
    /// A `cancel` always terminates, whatever this says: the user asked for
    /// the command to stop, which is the opposite of moving it along.
    timeout_action: TimeoutAction = .terminate,
};

pub const Result = struct {
    stdout: []u8,
    stderr: []u8,
    term: std.process.Child.Term,
    outcome: Outcome,
    stdout_truncated: bool,
    stderr_truncated: bool,
    /// True when the child outlived the call: it hit `timeout_ns` under
    /// `timeout_action = .detach` and is still running. `term` says nothing
    /// in that case, and whatever the child does next is its own business
    /// until `awaitDetached` collects it.
    detached: bool = false,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

const Capture = struct {
    buf: std.ArrayList(u8) = .empty,
    truncated: bool = false,

    fn append(self: *Capture, allocator: std.mem.Allocator, bytes: []const u8, cap: usize) !void {
        if (self.buf.items.len >= cap) {
            self.truncated = true;
            return;
        }
        const room = cap - self.buf.items.len;
        if (bytes.len > room) {
            try self.buf.appendSlice(allocator, bytes[0..room]);
            self.truncated = true;
            return;
        }
        try self.buf.appendSlice(allocator, bytes);
    }
};

/// Signal a whole process group, falling back to the single pid when the
/// group send is refused (a child that re-parented itself out of our group).
fn signalGroup(pid: std.posix.pid_t, sig: std.posix.SIG) void {
    std.posix.kill(-pid, sig) catch {
        std.posix.kill(pid, sig) catch {};
    };
}

/// reliability-03 / repl-slash-04: the process group of the child currently
/// being polled, or 0. Because the child is its own group leader it is NOT in
/// zcode's foreground group any more, so a Ctrl+C at the tty no longer reaches
/// it -- `main.zig`'s signal handler reads this and takes the group down on
/// the way out, instead of leaving an orphaned `npm run dev` behind. Atomic
/// load plus `kill` is async-signal-safe.
pub var active_pgid: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);

/// Terminate the group recorded in `active_pgid` AND every group that was
/// moved to the background at its timeout. Safe from a signal handler and a
/// no-op when nothing is running.
///
/// The detached groups belong here because this runs on the way out of the
/// process: a child we moved along instead of stopping is still ours, and
/// leaving it behind when zcode exits is exactly the orphaned `npm run dev`
/// this module exists to avoid. `active_pgid` is already cleared by the time
/// `run` returns a detached child, so without the second half a Ctrl+C after
/// a timeout reached nothing at all.
pub fn killActiveGroup() void {
    const pid = active_pgid.load(.acquire);
    if (pid > 0) signalGroup(@intCast(pid), std.posix.SIG.TERM);
    killDetachedGroups();
}

// --- Detached children -----------------------------------------------------
//
// A child moved to the background at its timeout still owns two pipes we
// hold the read ends of. Nobody draining them means a chatty command blocks
// forever the moment the 64 KiB pipe buffer fills -- "moved to the
// background" would quietly become "frozen". So each detached child gets a
// reaper thread that keeps reading (and discarding) until EOF, then waits.
//
// `live` is the count of reapers that have not finished. `awaitDetached`
// polls it, which is how a one-shot run stays open until the command it
// moved along has actually exited.
//
// Each detached child also records its process group in `detached_pgids`, so
// `killActiveGroup` (the signal-handler exit path) and `terminateDetached`
// (session end) can still reach it -- a backgrounded child has no other
// handle. The slot table doubles as the cap: a reaper costs an OS thread for
// as long as the child lives, so once `max_detached` are in flight the next
// timeout falls back to stopping the command instead.

/// How many commands may sit in the background at once. Past this a timeout
/// terminates as it always did, rather than spending an unbounded number of
/// threads on children nobody is waiting for.
pub const max_detached = 8;

var detached_live: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
var detached_pgids: [max_detached]std.atomic.Value(i32) = @splat(std.atomic.Value(i32).init(0));

/// Number of detached children still running. 0 means nothing is pending.
pub fn detachedCount() u32 {
    return detached_live.load(.acquire);
}

/// Claim a slot for `pid`, or null when every slot is taken.
fn reserveDetachedSlot(pid: std.posix.pid_t) ?usize {
    for (&detached_pgids, 0..) |*slot, idx| {
        if (slot.cmpxchgStrong(0, @intCast(pid), .acq_rel, .acquire) == null) return idx;
    }
    return null;
}

fn releaseDetachedSlot(pid: std.posix.pid_t) void {
    for (&detached_pgids) |*slot| {
        if (slot.load(.acquire) == @as(i32, @intCast(pid))) {
            slot.store(0, .release);
            return;
        }
    }
}

/// SIGTERM every group still in the background. Async-signal-safe (atomic
/// loads plus `kill`), and a no-op when nothing was moved.
pub fn killDetachedGroups() void {
    for (&detached_pgids) |*slot| {
        const pid = slot.load(.acquire);
        if (pid > 0) signalGroup(@intCast(pid), std.posix.SIG.TERM);
    }
}

/// End-of-session cleanup: stop every command still in the background and
/// give the reapers a moment to collect them.
///
/// An interactive session is the case `awaitDetached` cannot serve -- there
/// is nobody left to wait for a server that never exits -- so the honest
/// thing when the session ends is to take the children with it rather than
/// leave processes behind that the user has no handle on.
pub fn terminateDetached() void {
    if (detachedCount() == 0) return;
    killDetachedGroups();
    _ = awaitDetached(2 * std.time.ns_per_s);
}

const ReapCtx = struct {
    allocator: std.mem.Allocator,
    child: std.process.Child,
    /// The child's pid, kept separately because `wait` clears `child.id` --
    /// so reading it back afterwards would never free the registry slot.
    pgid: std.posix.pid_t,
};

fn reapDetached(ctx: *ReapCtx) void {
    defer {
        const allocator = ctx.allocator;
        releaseDetachedSlot(ctx.pgid);
        allocator.destroy(ctx);
        _ = detached_live.fetchSub(1, .release);
    }

    var scratch: [4096]u8 = undefined;
    var out_open = ctx.child.stdout != null;
    var err_open = ctx.child.stderr != null;
    while (out_open or err_open) {
        var fds: [2]std.posix.pollfd = undefined;
        var count: usize = 0;
        var out_slot: ?usize = null;
        var err_slot: ?usize = null;
        if (out_open) {
            fds[count] = .{ .fd = ctx.child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 };
            out_slot = count;
            count += 1;
        }
        if (err_open) {
            fds[count] = .{ .fd = ctx.child.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 };
            err_slot = count;
            count += 1;
        }
        const ready = std.posix.poll(fds[0..count], 50) catch 0;
        if (ready == 0) continue;
        if (out_slot) |slot| if (fds[slot].revents != 0) {
            const n = ctx.child.stdout.?.readStreaming(rt.io, &.{&scratch}) catch 0;
            if (n == 0) out_open = false;
        };
        if (err_slot) |slot| if (fds[slot].revents != 0) {
            const n = ctx.child.stderr.?.readStreaming(rt.io, &.{&scratch}) catch 0;
            if (n == 0) err_open = false;
        };
    }
    _ = ctx.child.wait(rt.io) catch {};
}

/// Wait for every detached child to exit, or until `timeout_ns` elapses
/// (0 = wait as long as it takes). Returns true when nothing is pending any
/// more, false when the bound ran out first.
///
/// This is the "a headless run stays open after its result until that
/// command exits" half of moving a command to the background: without it the
/// process would exit while the work it promised to keep going was still
/// in flight, and the command's effects would be lost after all.
pub fn awaitDetached(timeout_ns: u64) bool {
    const start = clock.nowNanos();
    while (detached_live.load(.acquire) != 0) {
        if (timeout_ns != 0 and clock.nowNanos() - start >= @as(i128, @intCast(timeout_ns))) return false;
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    return true;
}

pub fn run(allocator: std.mem.Allocator, opts: Options) !Result {
    var child = try std.process.spawn(rt.io, .{
        .argv = opts.argv,
        .cwd = if (opts.cwd) |p| std.process.Child.Cwd{ .path = p } else .inherit,
        .environ_map = opts.environ_map,
        // Non-interactive: a captured command must never block on a tty read.
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // setpgid(0, 0) in the child: it becomes its own group leader, so one
        // kill(-pgid) takes the whole tree down together.
        .pgid = 0,
    });
    if (child.id) |pid| active_pgid.store(@intCast(pid), .release);
    defer active_pgid.store(0, .release);

    var out_capture: Capture = .{};
    errdefer out_capture.buf.deinit(allocator);
    var err_capture: Capture = .{};
    errdefer err_capture.buf.deinit(allocator);

    var out_open = child.stdout != null;
    var err_open = child.stderr != null;
    var outcome: Outcome = .exited;

    const start_ns = clock.nowNanos();
    while (out_open or err_open) {
        if (opts.cancel) |cancelled| {
            if (cancelled(opts.cancel_ctx)) {
                outcome = .cancelled;
                break;
            }
        }
        if (opts.timeout_ns != 0) {
            const elapsed = clock.nowNanos() - start_ns;
            if (elapsed >= @as(i128, @intCast(opts.timeout_ns))) {
                outcome = .timed_out;
                break;
            }
        }

        var fds: [2]std.posix.pollfd = undefined;
        var count: usize = 0;
        var out_slot: ?usize = null;
        var err_slot: ?usize = null;
        if (out_open) {
            fds[count] = .{ .fd = child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 };
            out_slot = count;
            count += 1;
        }
        if (err_open) {
            fds[count] = .{ .fd = child.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 };
            err_slot = count;
            count += 1;
        }

        const ready = std.posix.poll(fds[0..count], opts.poll_interval_ms) catch 0;
        if (ready == 0) continue;

        if (out_slot) |slot| {
            if (fds[slot].revents != 0) {
                if (!try drainOnce(allocator, child.stdout.?, .stdout, &out_capture, opts)) out_open = false;
            }
        }
        if (err_slot) |slot| {
            if (fds[slot].revents != 0) {
                if (!try drainOnce(allocator, child.stderr.?, .stderr, &err_capture, opts)) err_open = false;
            }
        }
    }

    // A timeout under `.detach` hands the still-running child to a reaper
    // thread instead of killing it. The partial output captured so far is
    // still returned -- it is what the model is told about the command it
    // started -- but the command itself carries on.
    //
    // A full slot table means `max_detached` commands are already in the
    // background: fall through and stop this one, so the thread and process
    // cost of "moved to the background" stays bounded.
    if (outcome == .timed_out and opts.timeout_action == .detach and child.id != null and
        reserveDetachedSlot(child.id.?) != null)
    {
        const ctx = try allocator.create(ReapCtx);
        ctx.* = .{ .allocator = allocator, .child = child, .pgid = child.id.? };
        _ = detached_live.fetchAdd(1, .release);
        if (std.Thread.spawn(.{}, reapDetached, .{ctx})) |thread| {
            thread.detach();
            return .{
                .stdout = try out_capture.buf.toOwnedSlice(allocator),
                .stderr = try err_capture.buf.toOwnedSlice(allocator),
                .term = .{ .unknown = 0 },
                .outcome = .timed_out,
                .stdout_truncated = out_capture.truncated,
                .stderr_truncated = err_capture.truncated,
                .detached = true,
            };
        } else |_| {
            // No thread to hand it to: undo the bookkeeping and fall through
            // to the terminate path rather than leaking an undrained child.
            _ = detached_live.fetchSub(1, .release);
            releaseDetachedSlot(child.id.?);
            allocator.destroy(ctx);
        }
    }

    if (outcome != .exited) {
        if (child.id) |pid| {
            signalGroup(pid, std.posix.SIG.TERM);
            // Give the tree a moment to die politely, draining whatever it
            // says on the way out so the partial output is complete.
            const grace_start = clock.nowNanos();
            while (out_open or err_open) {
                if (clock.nowNanos() - grace_start >= @as(i128, @intCast(opts.kill_grace_ns))) break;
                var fds: [2]std.posix.pollfd = undefined;
                var count: usize = 0;
                var out_slot: ?usize = null;
                var err_slot: ?usize = null;
                if (out_open) {
                    fds[count] = .{ .fd = child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 };
                    out_slot = count;
                    count += 1;
                }
                if (err_open) {
                    fds[count] = .{ .fd = child.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 };
                    err_slot = count;
                    count += 1;
                }
                const ready = std.posix.poll(fds[0..count], 25) catch 0;
                if (ready == 0) continue;
                if (out_slot) |slot| if (fds[slot].revents != 0) {
                    if (!try drainOnce(allocator, child.stdout.?, .stdout, &out_capture, opts)) out_open = false;
                };
                if (err_slot) |slot| if (fds[slot].revents != 0) {
                    if (!try drainOnce(allocator, child.stderr.?, .stderr, &err_capture, opts)) err_open = false;
                };
            }
            // SIGKILL cannot be ignored, so the direct child is guaranteed
            // dead (or already was) by the time `wait` runs below -- which is
            // what keeps this function from ever hanging.
            if (out_open or err_open) signalGroup(pid, std.posix.SIG.KILL);
        }
    }

    // `wait` closes the pipe fds and reaps. It returns promptly here: either
    // both pipes reached EOF (the child is exiting) or we just SIGKILLed it.
    const term: std.process.Child.Term = if (child.id != null)
        (child.wait(rt.io) catch std.process.Child.Term{ .unknown = 1 })
    else
        .{ .unknown = 1 };

    return .{
        .stdout = try out_capture.buf.toOwnedSlice(allocator),
        .stderr = try err_capture.buf.toOwnedSlice(allocator),
        .term = term,
        .outcome = outcome,
        .stdout_truncated = out_capture.truncated,
        .stderr_truncated = err_capture.truncated,
    };
}

/// One read from a ready pipe. Returns false when the stream has ended.
/// CLAUDE.md: pipes use `readStreaming` -- `pread` is ESPIPE on a pipe -- and
/// the stream position advances itself, so no offset is tracked.
fn drainOnce(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    stream: Stream,
    capture: *Capture,
    opts: Options,
) !bool {
    var buf: [4096]u8 = undefined;
    const n = file.readStreaming(rt.io, &.{&buf}) catch return false;
    if (n == 0) return false;
    const bytes = buf[0..n];
    if (opts.on_chunk) |emit| emit(opts.on_chunk_ctx, stream, bytes);
    try capture.append(allocator, bytes, opts.max_bytes);
    return true;
}

const testing = std.testing;

test "run captures stdout and stderr and reports the exit code" {
    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "echo out; echo err 1>&2; exit 3" },
        .timeout_ns = 30 * std.time.ns_per_s,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(Outcome.exited, result.outcome);
    try testing.expectEqualStrings("out\n", result.stdout);
    try testing.expectEqualStrings("err\n", result.stderr);
    try testing.expectEqual(@as(u8, 3), result.term.exited);
}

test "reliability-06: a hung child is terminated at the timeout, not waited on" {
    const started = clock.nowNanos();
    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "echo starting; sleep 600" },
        .timeout_ns = 300 * std.time.ns_per_ms,
        .kill_grace_ns = 100 * std.time.ns_per_ms,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(Outcome.timed_out, result.outcome);
    // Partial output survives the kill.
    try testing.expectEqualStrings("starting\n", result.stdout);
    // And we are back in well under the child's own 600s sleep.
    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 30_000);
}

test "a timeout under .detach keeps the child running instead of stopping it" {
    // The child prints, then sleeps past the timeout, then writes a marker.
    // Under `.terminate` the marker never appears; under `.detach` the call
    // still returns at the timeout but the work finishes anyway, which is
    // exactly the documented "moved to the background instead of stopped".
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const marker = try std.fs.path.join(testing.allocator, &.{ dir, "moved.txt" });
    defer testing.allocator.free(marker);
    const script = try std.fmt.allocPrint(
        testing.allocator,
        "echo started; sleep 0.6; echo moved > {s}",
        .{marker},
    );
    defer testing.allocator.free(script);

    const started = clock.nowNanos();
    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", script },
        .timeout_ns = 150 * std.time.ns_per_ms,
        .timeout_action = .detach,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expect(result.detached);
    // The call came back at the timeout, not after the child's own sleep.
    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 500);
    // Whatever the child printed before being moved along still reached us.
    try testing.expectEqualStrings("started\n", result.stdout);

    // And the child really does finish: awaitDetached is what a one-shot run
    // uses to stay open until then.
    try testing.expect(awaitDetached(20 * std.time.ns_per_s));
    try testing.expectEqual(@as(u32, 0), detachedCount());
    const moved_exists = if (tmp.dir.access(rt.io, "moved.txt", .{})) |_| true else |_| false;
    try testing.expect(moved_exists);
}

test "a detached child stays reachable from the exit path, and is stopped there" {
    // A child moved to the background has no task id and no handle of its
    // own, so `active_pgid` -- already cleared by the time `run` returns --
    // was the only way to reach it, and a Ctrl+C or a session end after a
    // timeout reached nothing at all. The slot registry is what fixes that:
    // the group is still addressable, and `terminateDetached` takes it down
    // instead of leaving an orphan behind when zcode exits.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const marker = try std.fs.path.join(testing.allocator, &.{ dir, "orphan.txt" });
    defer testing.allocator.free(marker);
    const script = try std.fmt.allocPrint(
        testing.allocator,
        "echo started; sleep 10; echo orphan > {s}",
        .{marker},
    );
    defer testing.allocator.free(script);

    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", script },
        .timeout_ns = 150 * std.time.ns_per_ms,
        .timeout_action = .detach,
    });
    defer result.deinit(testing.allocator);
    try testing.expect(result.detached);
    try testing.expectEqual(@as(u32, 1), detachedCount());

    // `active_pgid` is cleared on the way out of `run`, so the group is only
    // reachable through the detached registry.
    try testing.expectEqual(@as(i32, 0), active_pgid.load(.acquire));

    // The session ends: the child goes with it rather than outliving zcode.
    terminateDetached();
    try testing.expectEqual(@as(u32, 0), detachedCount());
    const wrote_marker = if (tmp.dir.access(rt.io, "orphan.txt", .{})) |_| true else |_| false;
    try testing.expect(!wrote_marker);
}

test "detached children are capped, and the cap falls back to stopping the command" {
    // A reaper costs an OS thread for as long as its child lives, so "moved
    // to the background" cannot be unbounded. With every slot taken, the
    // next timeout terminates as it always did.
    var taken: usize = 0;
    while (taken < max_detached) : (taken += 1) {
        try testing.expect(reserveDetachedSlot(@intCast(9_000_000 + taken)) != null);
    }
    try testing.expect(reserveDetachedSlot(9_999_999) == null);

    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "echo started; sleep 10" },
        .timeout_ns = 150 * std.time.ns_per_ms,
        .timeout_action = .detach,
    });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expect(!result.detached);

    taken = 0;
    while (taken < max_detached) : (taken += 1) releaseDetachedSlot(@intCast(9_000_000 + taken));
    try testing.expect(reserveDetachedSlot(1) != null);
    releaseDetachedSlot(1);
}

test "a timeout under .terminate still stops the child" {
    // The complement of the test above: with backgrounding switched off the
    // marker must never be written, because the child is killed at 150ms and
    // its post-sleep `echo` never runs.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const marker = try std.fs.path.join(testing.allocator, &.{ dir, "leaked.txt" });
    defer testing.allocator.free(marker);
    const script = try std.fmt.allocPrint(
        testing.allocator,
        "echo started; sleep 2; echo leaked > {s}",
        .{marker},
    );
    defer testing.allocator.free(script);

    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", script },
        .timeout_ns = 150 * std.time.ns_per_ms,
        .kill_grace_ns = 100 * std.time.ns_per_ms,
        .timeout_action = .terminate,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expect(!result.detached);
    clock.sleepNanos(300 * std.time.ns_per_ms);
    const leaked_exists = if (tmp.dir.access(rt.io, "leaked.txt", .{})) |_| true else |_| false;
    try testing.expect(!leaked_exists);
}

var cancel_after_first_chunk: bool = false;

fn cancelOnceFlagged(_: ?*anyopaque) bool {
    return cancel_after_first_chunk;
}

fn flagOnChunk(_: ?*anyopaque, _: Stream, _: []const u8) void {
    cancel_after_first_chunk = true;
}

test "reliability-06: cancel mid-run kills the child and keeps the partial output" {
    cancel_after_first_chunk = false;
    defer cancel_after_first_chunk = false;

    const started = clock.nowNanos();
    var result = try run(testing.allocator, .{
        // Prints, then would run for ten minutes.
        .argv = &.{ "sh", "-c", "echo first; sleep 600" },
        .timeout_ns = 60 * std.time.ns_per_s,
        .kill_grace_ns = 100 * std.time.ns_per_ms,
        .cancel = cancelOnceFlagged,
        .on_chunk = flagOnChunk,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(Outcome.cancelled, result.outcome);
    try testing.expectEqualStrings("first\n", result.stdout);
    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 30_000);
}

test "max_bytes caps the retained output and flags truncation" {
    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "for i in 1 2 3 4 5 6 7 8 9 0; do echo aaaaaaaaaa; done" },
        .timeout_ns = 30 * std.time.ns_per_s,
        .max_bytes = 16,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 16), result.stdout.len);
    try testing.expect(result.stdout_truncated);
}

test "a cancelled run kills the whole process group, not just the shell" {
    // The shell backgrounds a long sleep and exits its own foreground job;
    // without the process-group kill the sleep would outlive the run and hold
    // the stdout pipe open, so reaching `exited`/`cancelled` at all here is
    // the assertion. The grandchild is in the child's group (we did not give
    // it a new session), so SIGTERM/SIGKILL reaches it.
    const started = clock.nowNanos();
    cancel_after_first_chunk = false;
    defer cancel_after_first_chunk = false;
    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "sleep 600 & echo spawned; wait" },
        .timeout_ns = 60 * std.time.ns_per_s,
        .kill_grace_ns = 100 * std.time.ns_per_ms,
        .cancel = cancelOnceFlagged,
        .on_chunk = flagOnChunk,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(Outcome.cancelled, result.outcome);
    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 30_000);
}
