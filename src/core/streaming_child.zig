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
const builtin = @import("builtin");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");
const std_io = @import("std_io.zig");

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
    /// Somebody asked for the command to be moved to the background while it
    /// was still running -- Ctrl+B at the prompt: "Press Ctrl+B to move a
    /// regular Bash tool invocation to the background ... Claude Code can
    /// respond to new prompts while the command continues executing"
    /// (code.claude.com/docs/en/interactive-mode).
    ///
    /// Treated exactly like a timeout under `.detach`: the child is handed to
    /// a reaper and keeps running, the output captured so far is returned,
    /// and `Result.detached` is set. The difference is only in who decided
    /// and what the caller says about it -- which is why it is its own
    /// outcome rather than a forged `timed_out`.
    backgrounded,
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
    /// A directory the child still needs that the CALLER would otherwise
    /// delete the moment this call returns -- the sandbox scratch dir bound
    /// in as the child's `TMPDIR`.
    ///
    /// When the child is moved to the background the reaper takes the
    /// deletion over and `Result.cleanup_dir_adopted` says so, because
    /// "deleted when the command has finished" and "deleted when the tool
    /// call returns" are the same instant for every command EXCEPT one that
    /// outlives its call -- and for that one the caller's `defer` pulled the
    /// writable scratch space out from under a sandbox that was still
    /// running. The path is copied, so the caller keeps ownership of its own
    /// string either way.
    detached_cleanup_dir: ?[]const u8 = null,
    /// Where to keep the output of a child that is MOVED to the background,
    /// so there is something for the model to read afterwards.
    ///
    /// The reaper has to keep draining the pipes anyway (a chatty command
    /// would otherwise wedge on a full one), and it used to read those bytes
    /// into a scratch buffer and drop them -- so everything the command
    /// printed after its timeout was destroyed by the very loop that read it,
    /// and the result the model got had no file to offer. The path named here
    /// is the moved-along command's equivalent of the `[background_output=]`
    /// log a `run_in_background` command gets.
    ///
    /// Created (truncated) only if the child really is detached, and seeded
    /// with what was captured before the timeout, so the file is the WHOLE
    /// log rather than just its tail. The path is copied. A null keeps the
    /// old behaviour: the post-timeout output is dropped.
    detached_output_path: ?[]const u8 = null,
    /// May an explicit "move this to the background" request (see
    /// `requestBackground`) detach this child?
    ///
    /// The POLICY lives with the caller, not here: `tools/shell.zig` knows
    /// whether `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS` is set and whether
    /// this particular command is one that may outlive its call. This flag
    /// is the answer it hands down, so a run that must never leave a child
    /// behind cannot be made to by a keypress.
    allow_background_request: bool = false,
};

/// Set when the user asks for the running command to be moved to the
/// background, and consumed by the next `run` loop that is allowed to honour
/// it.
///
/// A flag rather than a callback because of who sets it: while a tool call is
/// in flight the only thing reading the keyboard is the spinner's poll (see
/// `cli/repl_spinner.pollInputDuringThinking`), which runs on its own thread
/// and has no handle on the child. One atomic between them is the whole
/// mechanism.
var background_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Ask for the command currently running to be moved to the background.
/// Harmless when nothing is running: the next `run` consumes the flag at its
/// first poll, and `run` clears it on entry so a request made while nothing
/// was running cannot background an unrelated later command.
pub fn requestBackground() void {
    background_requested.store(true, .release);
}

/// True when a background request is pending. Does not consume it.
pub fn backgroundRequestPending() bool {
    return background_requested.load(.acquire);
}

/// Drop any pending request. Called on entry to `run` so a stale press
/// cannot background the next command, and once a request has been honoured.
pub fn clearBackgroundRequest() void {
    background_requested.store(false, .release);
}

/// How much of a moved-to-background command's output `detached_output_path`
/// keeps. Bounded because the reaper may run for as long as the command does
/// and an unbounded log of a runaway `yes` would fill the disk; generous
/// enough to hold any plausible build log.
pub const detached_log_cap_bytes: usize = 4 * 1024 * 1024;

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
    /// True when `Options.detached_cleanup_dir` was handed to the reaper: the
    /// caller must NOT delete that directory, because the command still
    /// running inside it is using it.
    cleanup_dir_adopted: bool = false,
    /// True when `Options.detached_output_path` exists and is being written
    /// to. Only then may the caller point anybody at that path: a detach the
    /// slot table refused, or a log that could not be created, leaves no file
    /// there, and naming a path that is not on disk is worse than naming none.
    detached_output_ready: bool = false,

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

/// Copy the process groups `killActiveGroup` would signal into `out` and
/// return how many were written. Atomic loads only, so the signal handler can
/// take this snapshot before it sends SIGTERM and still know whom to SIGKILL
/// once the grace runs out (`core/exit_children.zig`).
pub fn snapshotGroups(out: []i32) usize {
    var n: usize = 0;
    const active = active_pgid.load(.acquire);
    if (active > 0 and n < out.len) {
        out[n] = active;
        n += 1;
    }
    for (&detached_pgids) |*slot| {
        const pid = slot.load(.acquire);
        if (pid > 0 and n < out.len) {
            out[n] = pid;
            n += 1;
        }
    }
    return n;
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

/// Set while `terminateDetached` is taking the background commands down.
///
/// The ordinary reaper is parked in `wait` and is released by the SIGTERM
/// itself. The fallback reaper is in a poll loop instead (`awaitChildGone`),
/// and a child that ignores SIGTERM would keep it there until the ceiling ran
/// out -- holding the thread and the slot past the only moment anything wants
/// them back. This is how that hold is recoverable.
var detached_shutdown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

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
    // Raised before the signal and dropped after the wait, so a fallback
    // reaper polling a child that will not die stops polling and gives its
    // thread and slot back instead of sitting out the ceiling.
    detached_shutdown.store(true, .release);
    defer detached_shutdown.store(false, .release);
    killDetachedGroups();
    _ = awaitDetached(2 * std.time.ns_per_s);
}

/// What one read from a child's pipe actually said.
///
/// `std.Io.File.readStreaming` documents BOTH halves of this and the old code
/// collapsed them: "May return fewer bytes than buffer space available,
/// INCLUDING 0" and "End-of-stream is indicated by `error.EndOfStream`". So a
/// `catch 0` followed by `if (n == 0) closed = true` was wrong twice over --
/// it ended the stream on a legal short read that said nothing, and it ended
/// the stream on a transient read FAILURE as if the child had closed its
/// output. The second one is the dangerous half: in the reaper it stops
/// draining a pipe that the child is still writing to, so a chatty command
/// wedges on a full pipe buffer and "moved to the background" quietly becomes
/// "frozen forever"; and it is indistinguishable, from the outside, from the
/// command having finished.
const ReadStep = union(enum) {
    /// Bytes arrived.
    data: usize,
    /// Nothing to read right now, and the stream is still open: a legal
    /// zero-byte read, or `EAGAIN` after `poll` said the fd was ready (which
    /// a second reader, or a short-lived readiness, can produce).
    idle,
    /// `error.EndOfStream`: every writer closed this pipe.
    ended,
    /// The read failed. The stream cannot be drained any more, but that is
    /// OUR problem and says nothing about whether the child is still running.
    failed: []const u8,
};

fn readStep(file: std.Io.File, buf: []u8) ReadStep {
    const n = file.readStreaming(rt.io, &.{buf}) catch |err| switch (err) {
        error.EndOfStream => return .ended,
        // Readiness that evaporated before the read. Not an end, and not a
        // failure -- poll again.
        error.WouldBlock => return .idle,
        else => return .{ .failed = @errorName(err) },
    };
    if (n == 0) return .idle;
    return .{ .data = n };
}

/// Why a reaper stopped accounting for a detached child. Anything other than
/// `.reaped` means the kernel never confirmed the child had exited, which is
/// the one way a command that is still running can be reported as finished --
/// so none of them is silent (see `reportDetachedFinish`).
const FinishReason = union(enum) {
    /// `wait` reaped the child: it is genuinely gone.
    reaped,
    /// `wait` failed, and the non-blocking reap below finished the job it did
    /// not: the child had exited (or was no longer ours to wait for).
    wait_failed_process_gone: []const u8,
    /// `wait` failed and the child outlived the liveness ceiling below. The
    /// command may still be running; we stop claiming otherwise.
    wait_failed_still_alive: []const u8,
};

/// How long a reaper keeps probing a child that `wait` would not reap before
/// it gives the slot up anyway.
///
/// It bounds ONE case: `wait` failed and the child is genuinely still running.
/// A child that has exited is reaped by the first probe (see `probeOwnChild`),
/// so no part of this ceiling is ever spent on a finished command.
///
/// Long, and deliberately not shortened: the slot this holds is also the only
/// handle `killDetachedGroups` has on the child, so releasing it early does
/// not "recover" anything -- it orphans a running command AND stops the
/// end-of-run wait accounting for it. The ordinary path has no bound at all
/// here (it is parked in `wait` for as long as the child lives), and
/// `detached_shutdown` cuts this short the moment the session tears the
/// background commands down, which is what makes the hold recoverable.
const orphan_probe_ceiling_ns: u64 = 10 * std.time.ns_per_min;

/// The log a moved-to-background command's output keeps going into, open for
/// as long as its reaper runs.
///
/// Every failure here is swallowed: the command is already running and its
/// own work is not this file's business, so a full disk or a vanished
/// directory loses the log and nothing else. `written` is what bounds it
/// against `detached_log_cap_bytes`.
const DetachedLog = struct {
    file: std.Io.File,
    written: usize = 0,
    capped: bool = false,

    /// Create (truncating) the log for a child that is being detached, and
    /// seed it with the output captured before the timeout so the file holds
    /// the whole run. Returns null when it cannot be created, which simply
    /// means there is no log.
    fn create(path: []const u8, head: []const []const u8) ?DetachedLog {
        const file = createFile(path) orelse return null;
        var log: DetachedLog = .{ .file = file };
        for (head) |chunk| log.append(chunk);
        return log;
    }

    /// The log's directory is made here, on the one path that needs it,
    /// rather than by the caller before every command: only a command that
    /// really is moved to the background gets a log, so pre-creating the
    /// directory would leave an empty one in every workspace where any shell
    /// command ever ran.
    fn createFile(path: []const u8) ?std.Io.File {
        const flags: std.Io.Dir.CreateFileOptions = .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        };
        if (std.Io.Dir.cwd().createFile(rt.io, path, flags)) |file| return file else |_| {}
        const parent = std.fs.path.dirname(path) orelse return null;
        std.Io.Dir.cwd().createDirPath(rt.io, parent) catch return null;
        return std.Io.Dir.cwd().createFile(rt.io, path, flags) catch null;
    }

    fn append(self: *DetachedLog, bytes: []const u8) void {
        if (bytes.len == 0 or self.capped) return;
        if (self.written >= detached_log_cap_bytes) {
            self.capped = true;
            self.file.writeStreamingAll(rt.io, "\n[log truncated: the background command passed this log's size cap]\n") catch {};
            return;
        }
        const room = detached_log_cap_bytes - self.written;
        const slice = bytes[0..@min(bytes.len, room)];
        self.file.writeStreamingAll(rt.io, slice) catch {};
        self.written += slice.len;
    }

    fn close(self: *DetachedLog) void {
        self.file.close(rt.io);
    }
};

const ReapCtx = struct {
    allocator: std.mem.Allocator,
    child: std.process.Child,
    /// The child's pid, kept separately because `wait` clears `child.id` --
    /// so reading it back afterwards would never free the registry slot.
    pgid: std.posix.pid_t,
    /// The scratch directory the detached child is still using, owned here
    /// (see `Options.detached_cleanup_dir`) and removed once it is gone.
    cleanup_dir: ?[]u8 = null,
    /// The log everything this child prints from here on is appended to
    /// (`Options.detached_output_path`), owned here and closed when the
    /// child is gone. Null when the caller asked for no log.
    log: ?DetachedLog = null,
};

fn reapDetached(ctx: *ReapCtx) void {
    var read_failure: ?[]const u8 = null;
    var finish: FinishReason = .reaped;
    defer {
        const allocator = ctx.allocator;
        const pgid = ctx.pgid;
        reportDetachedFinish(pgid, finish, read_failure);
        if (ctx.log) |*log| log.close();
        if (ctx.cleanup_dir) |dir| {
            std.Io.Dir.cwd().deleteTree(rt.io, dir) catch {};
            allocator.free(dir);
        }
        allocator.destroy(ctx);
        // The slot and the live count are released LAST, and only after the
        // child's fate is settled above: `detachedCount()` reaching 0 is what
        // tells a headless run it may exit, so releasing it early is exactly
        // how a still-running command gets left behind.
        releaseDetachedSlot(pgid);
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
        // The drained bytes go to the log when there is one. Reading them and
        // dropping them was what made a moved-to-background command's output
        // unrecoverable: this loop is the only reader the pipes have left.
        if (out_slot) |slot| if (fds[slot].revents != 0) {
            switch (readStep(ctx.child.stdout.?, &scratch)) {
                .data => |n| if (ctx.log) |*log| log.append(scratch[0..n]),
                .idle => {},
                .ended => out_open = false,
                .failed => |name| {
                    out_open = false;
                    read_failure = name;
                },
            }
        };
        if (err_slot) |slot| if (fds[slot].revents != 0) {
            switch (readStep(ctx.child.stderr.?, &scratch)) {
                .data => |n| if (ctx.log) |*log| log.append(scratch[0..n]),
                .idle => {},
                .ended => err_open = false,
                .failed => |name| {
                    err_open = false;
                    read_failure = name;
                },
            }
        };
    }

    // Both pipes are done with, so the child is on its way out: `wait` reaps
    // it and that is the end of it.
    //
    // When `wait` FAILS, its silence says nothing about the child. The old
    // code swallowed the error and fell straight into releasing the slot, so
    // a wait that could not reap turned a live command into a finished one,
    // the end-of-run wait saw nothing pending, and the process exited while
    // the command was still working. Reap it without blocking instead, and
    // keep the slot only for as long as it has not exited -- `probeOwnChild`
    // is the whole of why that is not `kill(pid, 0)`.
    if (ctx.child.wait(rt.io)) |_| {
        finish = .reaped;
    } else |err| {
        const name = @errorName(err);
        finish = if (awaitChildGone(ctx.pgid, orphan_probe_ceiling_ns))
            .{ .wait_failed_process_gone = name }
        else
            .{ .wait_failed_still_alive = name };
    }
}

/// What the kernel says about one of OUR OWN direct children.
const ChildState = enum {
    /// It has exited. Either this probe reaped it, or the kernel has no
    /// unwaited child of ours by that pid any more.
    gone,
    /// It has not exited yet.
    running,
};

/// Non-blocking reap of a direct child: `waitpid(pid, &status, WNOHANG)`.
///
/// This must NOT be `kill(pid, 0)`. The pid handed to the fallback is this
/// process's own child, and the reason the fallback runs at all is that `wait`
/// failed -- which leaves the child UNREAPED. So the moment it exits it is a
/// zombie of ours, and a zombie is a live process entry: it answers
/// `kill(pid, 0)` with success for as long as nobody reaps it, and nothing
/// else ever will. Probing with `kill` therefore reported an exited command as
/// running, and kept reporting that until the ceiling above ran out -- ten
/// minutes of an OS thread, one of `max_detached` slots and a non-zero
/// `detachedCount()`, which is the single thing that keeps a headless run from
/// exiting, all spent on a command that had already finished. `terminateDetached`
/// could not recover it either: SIGTERM does nothing to a zombie.
///
/// `waitpid` answers the question `kill` cannot, and finishes the job the
/// failed `wait` left undone -- the zombie is reaped right here.
///
/// `kill(pid, 0)` stays the correct probe in `core/detached_commands.zig`,
/// where the pid belongs to a double-forked command that is NOT our child:
/// `waitpid` could only ever answer `ECHILD` for it, and its zombie is init's
/// to reap.
///
/// Why the raw syscall: `std.posix` has no `waitpid` wrapper in 0.17 (reaping
/// moved behind `Io`), and `Child.wait` cannot simply be retried --
/// `Io.Threaded.childWaitPosix` nulls `child.id` from a `defer` even on the
/// path that failed, and `Child.wait` asserts it is non-null.
fn probeOwnChild(pid: std.posix.pid_t) ChildState {
    if (pid <= 0) return .gone;
    // Every build of this tree links libc (`build.zig` sets `link_libc` on
    // each artifact, and `core/clock.zig` calls `std.c.nanosleep` outright),
    // so `std.posix.system` is `std.c` and the status out-parameter is
    // `?*c_int`. Stated as an assertion rather than branched on: a `*i32`
    // branch for raw Linux syscalls would be code no build ever analyses.
    comptime std.debug.assert(builtin.link_libc);
    while (true) {
        var status: c_int = undefined;
        const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
        switch (std.posix.errno(rc)) {
            // 0 means "exists and has not exited". Anything else is the pid,
            // which we have just reaped.
            .SUCCESS => return if (rc == 0) .running else .gone,
            .INTR => continue,
            // ECHILD: no unwaited child of ours by that pid -- already reaped,
            // or never ours. Nothing is left for this process to account for.
            .CHILD => return .gone,
            // Only EINVAL remains, and the flags are a compile-time constant.
            // Give the slot up rather than hold a thread on a question this
            // process cannot answer.
            else => return .gone,
        }
    }
}

/// Poll `probeOwnChild` until the child has exited, the session starts tearing
/// the background commands down, or the bound runs out. Used only when `wait`
/// could not reap -- the ordinary path never gets here.
fn awaitChildGone(pid: std.posix.pid_t, timeout_ns: u64) bool {
    const start = clock.nowNanos();
    while (probeOwnChild(pid) == .running) {
        if (detached_shutdown.load(.acquire)) return false;
        if (clock.nowNanos() - start >= @as(i128, @intCast(timeout_ns))) return false;
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    return true;
}

/// Say on stderr why a detached child stopped being accounted for, whenever
/// that was anything but "the kernel reaped it".
///
/// This is permanent, not scaffolding. A command moved to the background has
/// no task id, no log file and no handle of its own: if the reaper writes it
/// off early the only observable is that the process exited and the command's
/// effects never landed -- which looks exactly like the command having failed.
/// One line on stderr is the difference between a reproducible diagnosis and a
/// coin-flip bug report. The ordinary path prints nothing.
fn reportDetachedFinish(pid: std.posix.pid_t, finish: FinishReason, read_failure: ?[]const u8) void {
    if (read_failure) |name| {
        std_io.stderrWriter().print(
            "[zcode] background command pid={d}: stopped draining its output after a read error ({s}); its output is incomplete from here on\n",
            .{ pid, name },
        ) catch {};
    }
    switch (finish) {
        .reaped => {},
        .wait_failed_process_gone => |name| std_io.stderrWriter().print(
            "[zcode] background command pid={d} considered finished: wait failed ({s}), but the child had exited and was reaped\n",
            .{ pid, name },
        ) catch {},
        .wait_failed_still_alive => |name| std_io.stderrWriter().print(
            "[zcode] background command pid={d} considered finished WITHOUT having exited: wait failed ({s}) and the child was still running after {d}s (or the session shut down first); nothing waits for it any more\n",
            .{ pid, name, orphan_probe_ceiling_ns / std.time.ns_per_s },
        ) catch {},
    }
}

/// Say on stderr that a command which should have been moved to the
/// background was stopped instead. Permanent for the same reason as
/// `reportDetachedFinish`: from the outside, "we had no slot/thread for it" is
/// indistinguishable from "the command was moved along and then died".
fn reportDetachRefused(pid: std.posix.pid_t, reason: []const u8) void {
    std_io.stderrWriter().print(
        "[zcode] command pid={d} reached its timeout but could NOT be moved to the background ({s}); it was stopped instead\n",
        .{ pid, reason },
    ) catch {};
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
    // A press that landed while nothing was running must not background the
    // next command the session happens to start.
    clearBackgroundRequest();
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
    // Set when a pipe stopped being readable because the READ failed rather
    // than because the child closed it. The two look identical from the loop
    // condition and mean opposite things about whether the child is done.
    var drain_failure: ?[]const u8 = null;

    const start_ns = clock.nowNanos();
    while (out_open or err_open) {
        if (opts.cancel) |cancelled| {
            if (cancelled(opts.cancel_ctx)) {
                outcome = .cancelled;
                break;
            }
        }
        // Checked after cancel on purpose: a user who asked for the command
        // to STOP must not have it kept alive by a background request that
        // arrived in the same poll interval.
        if (opts.allow_background_request and backgroundRequestPending()) {
            clearBackgroundRequest();
            outcome = .backgrounded;
            break;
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
                switch (try drainOnce(allocator, child.stdout.?, .stdout, &out_capture, opts)) {
                    .open => {},
                    .ended => out_open = false,
                    .failed => |name| {
                        out_open = false;
                        drain_failure = name;
                    },
                }
            }
        }
        if (err_slot) |slot| {
            if (fds[slot].revents != 0) {
                switch (try drainOnce(allocator, child.stderr.?, .stderr, &err_capture, opts)) {
                    .open => {},
                    .ended => err_open = false,
                    .failed => |name| {
                        err_open = false;
                        drain_failure = name;
                    },
                }
            }
        }
    }

    // A read FAILURE is not the child closing its output. Left as `.exited`
    // it would mean "the command is done" -- and `wait` below would then park
    // this call for as long as the command runs, past `timeout_ns` and past
    // everything else, because the deadline is only checked by the loop we
    // just left.
    //
    // What actually happened is that we stopped being able to follow the
    // command, which is the same situation as it overrunning its deadline, so
    // it takes the same route: under `.detach` it is MOVED to the background
    // and still finishes its work (the reaper keeps it, and a one-shot run
    // stays open for it); under `.terminate` it is stopped. Either way this
    // call comes back instead of hanging, and the reason is on the record.
    if (drain_failure) |name| {
        if (outcome == .exited) outcome = .timed_out;
        std_io.stderrWriter().print(
            "[zcode] could not read the command's output ({s}); its output is incomplete and it is being handled as if it had reached its timeout\n",
            .{name},
        ) catch {};
    }

    // A timeout under `.detach` hands the still-running child to a reaper
    // thread instead of killing it. The partial output captured so far is
    // still returned -- it is what the model is told about the command it
    // started -- but the command itself carries on.
    //
    // A full slot table means `max_detached` commands are already in the
    // background: fall through and stop this one, so the thread and process
    // cost of "moved to the background" stays bounded.
    const detach_now = switch (outcome) {
        // A timeout only detaches when the caller asked for that.
        .timed_out => opts.timeout_action == .detach,
        // An explicit request is its own authorisation, gated by the caller's
        // `allow_background_request` (which is how the disable switch and the
        // never-outlive-the-call commands say no).
        .backgrounded => true,
        else => false,
    };
    if (detach_now and child.id != null) {
        const pid = child.id.?;
        if (reserveDetachedSlot(pid) == null) {
            reportDetachRefused(pid, "all background slots are in use");
        } else {
            // Copied, so the caller's own string stays the caller's.
            const adopted_dir: ?[]u8 = if (opts.detached_cleanup_dir) |dir|
                allocator.dupe(u8, dir) catch null
            else
                null;
            // Seeded with what the command printed BEFORE the deadline, so
            // the log the model is pointed at is the whole run and not just
            // the part that happened to arrive after it.
            const log: ?DetachedLog = if (opts.detached_output_path) |path|
                DetachedLog.create(path, &.{ out_capture.buf.items, err_capture.buf.items })
            else
                null;
            const ctx = try allocator.create(ReapCtx);
            ctx.* = .{
                .allocator = allocator,
                .child = child,
                .pgid = pid,
                .cleanup_dir = adopted_dir,
                .log = log,
            };
            _ = detached_live.fetchAdd(1, .release);
            if (std.Thread.spawn(.{}, reapDetached, .{ctx})) |thread| {
                thread.detach();
                // `ctx` belongs to the reaper from here on -- it may already
                // have been freed, so nothing below may read through it.
                return .{
                    .stdout = try out_capture.buf.toOwnedSlice(allocator),
                    .stderr = try err_capture.buf.toOwnedSlice(allocator),
                    .term = .{ .unknown = 0 },
                    // Keep the reason: "the deadline moved it along" and "the
                    // user moved it along" produce different results for the
                    // model, and the caller can only tell them apart from
                    // here.
                    .outcome = outcome,
                    .stdout_truncated = out_capture.truncated,
                    .stderr_truncated = err_capture.truncated,
                    .detached = true,
                    .cleanup_dir_adopted = adopted_dir != null,
                    .detached_output_ready = log != null,
                };
            } else |err| {
                // No thread to hand it to: undo the bookkeeping and fall
                // through to the terminate path rather than leaking an
                // undrained child.
                _ = detached_live.fetchSub(1, .release);
                releaseDetachedSlot(pid);
                if (adopted_dir) |dir| allocator.free(dir);
                if (ctx.log) |*open_log| open_log.close();
                allocator.destroy(ctx);
                reportDetachRefused(pid, @errorName(err));
            }
        }
    }

    if (outcome != .exited or drain_failure != null) {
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
                    switch (try drainOnce(allocator, child.stdout.?, .stdout, &out_capture, opts)) {
                        .open => {},
                        .ended, .failed => out_open = false,
                    }
                };
                if (err_slot) |slot| if (fds[slot].revents != 0) {
                    switch (try drainOnce(allocator, child.stderr.?, .stderr, &err_capture, opts)) {
                        .open => {},
                        .ended, .failed => err_open = false,
                    }
                };
            }
            // SIGKILL cannot be ignored, so the direct child is guaranteed
            // dead (or already was) by the time `wait` runs below -- which is
            // what keeps this function from ever hanging.
            // A drain failure closed both pipes without the child having
            // ended them, so the grace loop above could not run and SIGTERM
            // alone is not enough to guarantee `wait` returns.
            if (out_open or err_open or drain_failure != null) signalGroup(pid, std.posix.SIG.KILL);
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

/// One read from a ready pipe. Returns false when this stream is finished
/// with -- either it ended or it can no longer be read.
/// CLAUDE.md: pipes use `readStreaming` -- `pread` is ESPIPE on a pipe -- and
/// the stream position advances itself, so no offset is tracked.
///
/// A zero-byte read keeps the stream open: `readStreaming` is documented to
/// return fewer bytes than asked for "including 0", and signals end-of-stream
/// with `error.EndOfStream` instead. Treating a short read as EOF ended the
/// capture while the command was still talking.
fn drainOnce(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    stream: Stream,
    capture: *Capture,
    opts: Options,
) !DrainState {
    var buf: [4096]u8 = undefined;
    const n = switch (readStep(file, &buf)) {
        .data => |n| n,
        .idle => return .open,
        .ended => return .ended,
        .failed => |name| return .{ .failed = name },
    };
    const bytes = buf[0..n];
    if (opts.on_chunk) |emit| emit(opts.on_chunk_ctx, stream, bytes);
    try capture.append(allocator, bytes, opts.max_bytes);
    return .open;
}

const DrainState = union(enum) {
    /// Still readable; keep polling it.
    open,
    /// Every writer closed it.
    ended,
    /// We can no longer read it, which says nothing about the child.
    failed: []const u8,
};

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

// Bench tui `ctrl-b-backgrounds-a-running-bash-command`. "Press Ctrl+B to
// move a regular Bash tool invocation to the background ... Claude Code can
// respond to new prompts while the command continues executing." The press
// has to come back from the call at once and leave the command finishing.
test "a background request moves a running child along and the call returns at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const marker = try std.fs.path.join(testing.allocator, &.{ dir, "finished.txt" });
    defer testing.allocator.free(marker);
    const script = try std.fmt.allocPrint(
        testing.allocator,
        "echo started; sleep 0.6; echo done > {s}",
        .{marker},
    );
    defer testing.allocator.free(script);

    // The request is made BEFORE the run, which is the race a keypress wins
    // in practice: `run` clears the flag on entry, so this one has to be
    // made from a thread while the child is alive.
    const Requester = struct {
        fn go() void {
            clock.sleepNanos(120 * std.time.ns_per_ms);
            requestBackground();
        }
    };
    var thread = try std.Thread.spawn(.{}, Requester.go, .{});

    const started = clock.nowNanos();
    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", script },
        // No timeout at all: the only thing that can end this call early is
        // the request.
        .timeout_ns = 0,
        .timeout_action = .detach,
        .allow_background_request = true,
        .poll_interval_ms = 20,
    });
    defer result.deinit(testing.allocator);
    thread.join();

    try testing.expectEqual(Outcome.backgrounded, result.outcome);
    try testing.expect(result.detached);
    // Back long before the child's own sleep is over.
    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 450);
    // What it printed before the move still reached us.
    try testing.expectEqualStrings("started\n", result.stdout);

    // And it really does carry on to completion.
    try testing.expect(awaitDetached(20 * std.time.ns_per_s));
    const done_exists = if (tmp.dir.access(rt.io, "finished.txt", .{})) |_| true else |_| false;
    try testing.expect(done_exists);
    // The request was consumed, so it cannot background the next command.
    try testing.expect(!backgroundRequestPending());
}

test "a background request is ignored by a run that did not opt into it" {
    requestBackground();
    defer clearBackgroundRequest();
    const started = clock.nowNanos();
    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "echo quick" },
        .timeout_ns = 5 * std.time.ns_per_s,
        .poll_interval_ms = 20,
    });
    defer result.deinit(testing.allocator);

    // `run` clears the flag on entry, so a press made while nothing was
    // running cannot background an unrelated later command -- and a run with
    // `allow_background_request = false` would not honour it anyway.
    try testing.expectEqual(Outcome.exited, result.outcome);
    try testing.expect(!result.detached);
    try testing.expectEqualStrings("quick\n", result.stdout);
    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 5_000);
}

test "readStep tells end-of-stream, a short read and a failed read apart" {
    // `readStreaming` signals EOF with `error.EndOfStream` and is explicitly
    // allowed to return 0 bytes without meaning EOF, so `catch 0` followed by
    // `if (n == 0)` collapsed three different answers into one. The reaper then
    // stopped draining a live pipe on a transient read error, which is how a
    // command moved to the background became a command frozen on a full pipe.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const file = try tmp.dir.createFile(rt.io, "payload.txt", .{ .truncate = true });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, "hello");
    }

    var buf: [16]u8 = undefined;

    // Bytes available -> data; at the end -> ended, NOT failed.
    {
        const file = try tmp.dir.openFile(rt.io, "payload.txt", .{});
        defer file.close(rt.io);
        try testing.expectEqual(@as(usize, 5), readStep(file, &buf).data);
        try testing.expectEqual(ReadStep.ended, readStep(file, &buf));
    }

    // A handle that cannot be read at all -> failed, and the error is named so
    // the diagnostics can say which one it was.
    {
        const file = try tmp.dir.createFile(rt.io, "writeonly.txt", .{ .truncate = true, .read = false });
        defer file.close(rt.io);
        switch (readStep(file, &buf)) {
            .failed => |name| try testing.expect(name.len > 0),
            else => |other| {
                std.debug.print("expected a read failure, got {s}\n", .{@tagName(other)});
                return error.ReadFailureNotReported;
            },
        }
    }
}

test "a child that exited while wait could not reap it is finished at once" {
    // RED against `kill(pid, 0)`: the pid the reaper's fallback is handed is
    // this process's OWN child, and the dominant reason `wait` fails leaves
    // that child UNREAPED -- so the instant it exits it is a zombie of ours,
    // and a zombie is a live process entry that answers `kill(pid, 0)` with
    // success for as long as nobody reaps it. Nothing else ever does.
    const child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pid = child.id.?;
    // Deliberately never waited for: this IS the state a failed `wait` leaves
    // the child in, and the reaper has no second `wait` to spend on it
    // (`childWaitPosix` nulls `child.id` from a `defer` even when it fails,
    // and `Child.wait` asserts on it).

    // `kill(pid, 0)` cannot answer this question. Whether the child is still
    // running or is already a zombie, it reports "alive" -- which is why the
    // old fallback sat out its whole ceiling on a command that had finished.
    try testing.expect(@import("detached_commands.zig").pidAlive(pid));

    // Gone within milliseconds, not ten minutes -- and the zombie is reaped
    // here rather than left behind for the life of the process.
    const start = clock.nowNanos();
    try testing.expect(awaitChildGone(pid, 10 * std.time.ns_per_s));
    try testing.expect(clock.nowNanos() - start < 5 * std.time.ns_per_s);

    // The same answer for a pid that is no longer an unwaited child of ours:
    // the probe above reaped it, so this one gets ECHILD.
    try testing.expectEqual(ChildState.gone, probeOwnChild(pid));

    try testing.expectEqual(ChildState.gone, probeOwnChild(0));
    try testing.expectEqual(ChildState.gone, probeOwnChild(-1));
}

test "a child that is still running keeps the reaper waiting, up to the bound" {
    // The other half: `wait` failing must not turn a LIVE command into a
    // finished one. That was the original defect -- the error was swallowed
    // and the slot released anyway, so the end-of-run wait saw nothing
    // pending and the process exited mid-command.
    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pid = child.id.?;

    // A bound that expires while the child runs is reported, not waited
    // through.
    try testing.expectEqual(ChildState.running, probeOwnChild(pid));
    try testing.expect(!awaitChildGone(pid, 100 * std.time.ns_per_ms));

    // And the honest answer arrives once it has actually exited.
    std.posix.kill(pid, std.posix.SIG.KILL) catch {};
    try testing.expect(awaitChildGone(pid, 30 * std.time.ns_per_s));
    child.id = null; // reaped by the probe above, not by `wait`
}

test "a reaper polling a child it could not reap stops when the session shuts down" {
    // The bound is ten minutes, which is right for a command that is still
    // working but wrong for the one moment something wants the thread and the
    // slot back. `terminateDetached` raises this flag before it signals, so
    // the poll loop lets go immediately -- it does not depend on the child
    // having died, which is the case a SIGTERM the child ignores leaves open.
    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", "sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pid = child.id.?;
    defer {
        std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        _ = awaitChildGone(pid, 30 * std.time.ns_per_s);
        child.id = null;
    }

    detached_shutdown.store(true, .release);
    defer detached_shutdown.store(false, .release);

    const start = clock.nowNanos();
    try testing.expect(!awaitChildGone(pid, orphan_probe_ceiling_ns));
    try testing.expect(clock.nowNanos() - start < 5 * std.time.ns_per_s);
}

test "a detached child's scratch directory outlives the call and is removed after it" {
    // `ExecutionPlan.deinit` deletes the sandbox scratch dir -- the child's
    // writable TMPDIR -- the instant the tool call returns. For a command moved
    // to the background that instant is in the MIDDLE of the command, so the
    // directory the sandbox had been handed as scratch space vanished under a
    // process that was still running. The reaper takes the deletion over.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const scratch = try std.fs.path.join(testing.allocator, &.{ dir, "scratch" });
    defer testing.allocator.free(scratch);
    try tmp.dir.createDir(rt.io, "scratch", .default_dir);

    var result = try run(testing.allocator, .{
        .argv = &.{ "sh", "-c", "echo started; sleep 0.6" },
        .timeout_ns = 150 * std.time.ns_per_ms,
        .timeout_action = .detach,
        .detached_cleanup_dir = scratch,
    });
    defer result.deinit(testing.allocator);

    try testing.expect(result.detached);
    // The caller is told not to delete it, because the command is still using
    // it.
    try testing.expect(result.cleanup_dir_adopted);
    try testing.expect(if (tmp.dir.access(rt.io, "scratch", .{})) |_| true else |_| false);

    // And it is not leaked either: the reaper removes it once the child is
    // gone.
    try testing.expect(awaitDetached(20 * std.time.ns_per_s));
    try testing.expect(if (tmp.dir.access(rt.io, "scratch", .{})) |_| false else |_| true);
}

test "a detached child's slot is held until the child is gone, not until the drain ends" {
    // `detachedCount()` reaching 0 is the signal a headless run uses to decide
    // it may exit, so it has to mean "the command finished" and nothing else.
    // This child holds its pipes open past the timeout (so it really is MOVED
    // to the background), then closes them (`exec 1>&- 2>&-`) and only then
    // does its work -- so the reaper's drain loop ends long before the command
    // does, which is exactly the shape that used to release the slot early.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const marker = try std.fs.path.join(testing.allocator, &.{ dir, "after-eof.txt" });
    defer testing.allocator.free(marker);
    const script = try std.fmt.allocPrint(
        testing.allocator,
        "echo started; sleep 0.4; exec 1>&- 2>&-; sleep 1.2; echo done > {s}",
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

    // Both pipes are at EOF by now, but the command is not finished, so the
    // registry must still say so.
    clock.sleepNanos(700 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1), detachedCount());
    try testing.expect(if (tmp.dir.access(rt.io, "after-eof.txt", .{})) |_| false else |_| true);

    try testing.expect(awaitDetached(20 * std.time.ns_per_s));
    try testing.expect(if (tmp.dir.access(rt.io, "after-eof.txt", .{})) |_| true else |_| false);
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
