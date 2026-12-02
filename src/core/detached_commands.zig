//! Commands that are documented to OUTLIVE the tool call that started them,
//! and the one place a headless run waits for them before this process goes
//! away.
//!
//! zcode backgrounds a command two different ways, and the documented
//! behaviour is the same for both: a background task "keeps running" while
//! the model works on, and "a run in non-interactive mode with the `-p` flag
//! stays open after its result until that command exits".
//!
//!   * A foreground command that reaches its timeout is MOVED to the
//!     background. It is still this process's child and we hold its pipes, so
//!     `core/streaming_child.zig` keeps a reaper thread on it and
//!     `streaming_child.detachedCount()` is the pending count.
//!
//!   * `Bash(run_in_background: true)` is double-forked away through `nohup`
//!     (`tools/task.zig: spawnDetachedScript`). The pid that comes back is
//!     NOT our child: the launcher shell that started it has already exited
//!     and the command is reparented to init. There is no handle to wait on
//!     and no SIGCHLD to hear, so liveness is `kill(pid, 0)` and nothing
//!     else.
//!
//! The second kind had no registry at all, so only one of the two ways a
//! command gets backgrounded was ever waited for. For the other, "the run
//! stays open until the command exits" was a pure race between the command
//! and the process exiting: it won on an idle machine and lost on a loaded
//! two-core CI runner, in both directions and on the same commit.
//!
//! This module is the registry the adopted kind was missing. `pending()` and
//! `awaitAll` are the COMBINED view on purpose: a caller that asked one
//! registry for its count was the original defect, and there is now no way to
//! wait for one kind of backgrounded command and silently forget the other.
//!
//! Everything here is lock-free atomics plus `kill`, so it is safe to call
//! from a reaper thread and from the exit path.

const std = @import("std");
const builtin = @import("builtin");
const clock = @import("clock.zig");
const env_mod = @import("env.zig");
const std_io = @import("std_io.zig");
const streaming_child = @import("streaming_child.zig");

/// How many double-forked background commands are tracked at once. Past this
/// the command still runs -- it is already spawned and `nohup`ed by the time
/// we hear about it -- but the end-of-run wait cannot account for it, which
/// `adopt` reports so the gap is never silent.
pub const max_adopted = 32;

var adopted: [max_adopted]std.atomic.Value(i32) = @splat(std.atomic.Value(i32).init(0));

/// Count of commands we could not track because every slot was taken. Read by
/// the diagnostics so "the run did not wait for it" has a visible reason.
var untracked: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// PID liveness via `kill(pid, 0)`: signal 0 posts nothing but probes
/// existence. Success -> alive. EPERM -> alive (it exists, it is just not ours
/// to signal). ESRCH / anything else -> gone.
///
/// A zombie reads as alive, which is the right answer for the only pid shape
/// that reaches here: an adopted command is reparented to init, so init reaps
/// it promptly and the zombie window is not ours to observe.
pub fn pidAlive(pid: i32) bool {
    if (pid <= 0) return false;
    const pid_t: std.posix.pid_t = @intCast(pid);
    std.posix.kill(pid_t, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return true;
}

/// Start tracking a double-forked background command. Returns false when
/// every slot is taken, in which case the command runs untracked and the
/// end-of-run wait will say so.
///
/// A pid that is already dead (the command crashed on startup) is not
/// tracked: there is nothing to wait for, and holding the slot would make the
/// next real background command untrackable.
pub fn adopt(pid: i64) bool {
    if (pid <= 0 or pid > std.math.maxInt(i32)) return false;
    const narrow: i32 = @intCast(pid);
    if (!pidAlive(narrow)) return false;
    for (&adopted) |*slot| {
        if (slot.cmpxchgStrong(0, narrow, .acq_rel, .acquire) == null) return true;
    }
    _ = untracked.fetchAdd(1, .release);
    return false;
}

/// Stop tracking `pid` (it was stopped deliberately, or it is gone).
pub fn forget(pid: i64) void {
    if (pid <= 0 or pid > std.math.maxInt(i32)) return;
    const narrow: i32 = @intCast(pid);
    for (&adopted) |*slot| {
        if (slot.load(.acquire) == narrow) {
            slot.store(0, .release);
            return;
        }
    }
}

/// How many backgrounded commands this process is still accountable for,
/// split by how they were backgrounded. Dead adopted pids are pruned as a
/// side effect, so the count is live rather than historical.
pub const Pending = struct {
    /// Foreground commands moved to the background at their timeout.
    moved: u32 = 0,
    /// `run_in_background: true` commands, double-forked away.
    adopted: u32 = 0,
    /// Background commands that could not be tracked at all (slots full).
    untracked: u32 = 0,

    pub fn total(self: Pending) u32 {
        return self.moved + self.adopted;
    }
};

pub fn pending() Pending {
    var live: u32 = 0;
    for (&adopted) |*slot| {
        const pid = slot.load(.acquire);
        if (pid == 0) continue;
        if (pidAlive(pid)) {
            live += 1;
        } else {
            // Compare-and-clear rather than a blind store: another thread may
            // have reused the slot for a different command between the load
            // and here.
            _ = slot.cmpxchgStrong(pid, 0, .acq_rel, .acquire);
        }
    }
    return .{
        .moved = streaming_child.detachedCount(),
        .adopted = live,
        .untracked = untracked.load(.acquire),
    };
}

/// Wait until no backgrounded command is pending any more, or until
/// `timeout_ns` elapses (0 = wait as long as it takes). Returns true when
/// everything finished, false when the bound ran out first.
pub fn awaitAll(timeout_ns: u64) bool {
    const start = clock.nowNanos();
    while (pending().total() != 0) {
        if (timeout_ns != 0 and clock.nowNanos() - start >= @as(i128, @intCast(timeout_ns))) return false;
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    return true;
}

/// Write "pid=N pid=M" for every adopted command still pending, so a run that
/// gave up waiting names what it gave up on.
pub fn formatAdoptedPids(buf: []u8) []const u8 {
    var used: usize = 0;
    for (&adopted) |*slot| {
        const pid = slot.load(.acquire);
        if (pid == 0 or !pidAlive(pid)) continue;
        const written = std.fmt.bufPrint(buf[used..], "{s}pid={d}", .{
            if (used == 0) "" else " ",
            pid,
        }) catch break;
        used += written.len;
    }
    return buf[0..used];
}

// --- The end-of-run wait ---------------------------------------------------

/// How long a one-shot run stays open for the commands it backgrounded.
/// Documented behaviour: the run stays open after its result until that
/// command exits -- otherwise the process goes away while the work it
/// promised to keep going is still in flight, and backgrounding it rather
/// than stopping it bought nothing.
///
/// Ten seconds, not minutes. The wait happens AFTER the result is computed,
/// with nothing left to print, so every second of it looks to the caller like
/// a hang; and the command that most often reaches a timeout without
/// finishing is a server, which would hold the run open until the bound ran
/// out whatever it was. Ten seconds covers the ordinary case -- a build or
/// test run that was nearly done -- and a caller who needs longer raises
/// `ZCODE_BACKGROUND_WAIT_TIMEOUT_MS` (0 waits as long as it takes).
pub const wait_default_ns: u64 = 10 * std.time.ns_per_s;

pub fn waitTimeoutNs() u64 {
    const raw = env_mod.getenv("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS") orelse return wait_default_ns;
    const ms = std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return wait_default_ns;
    return ms * std.time.ns_per_ms;
}

/// Block until every command this run put in the background has exited, or
/// the bound above runs out. A no-op when nothing was backgrounded, which is
/// the overwhelmingly common case.
///
/// This lives HERE, and not in the command-line layer, because it has to be
/// reachable from every one-shot entry point. It was previously a private
/// helper in `session_mgmt.zig`, so the SDK-shaped headless path
/// (`sdk/headless.zig`, which serves every `--output-format` other than
/// `text` -- including the plain `--print --output-format json` a script is
/// most likely to use) never waited at all: it exited straight after printing
/// its result, while the command it had told the model was "still running and
/// this session stays open for it" was mid-flight. On an idle machine the
/// command won that race and everything looked right; on a loaded two-core
/// runner it lost, and the same commit passed and failed on consecutive runs.
///
/// Says on stderr that it is waiting, and why: silence here is
/// indistinguishable from a hang, and the caller cannot otherwise know that
/// the result it is waiting on has in fact already been produced.
///
/// What happens at the bound differs by kind, and deliberately. A moved
/// command is stopped: it is still our child, nothing else holds a handle on
/// it, and leaving it behind when this process exits is the orphaned
/// `npm run dev` that `streaming_child` exists to avoid. A `run_in_background`
/// command was `nohup`ed on purpose, its output is already going to a log file
/// and its task id is in the transcript, so it is left running and NAMED
/// rather than killed by a bound it never asked for.
pub fn awaitBeforeExit() void {
    const start = pending();
    if (start.total() == 0) {
        reportUntracked(start);
        return;
    }

    const bound_ns = waitTimeoutNs();
    std_io.stderrWriter().print(
        "[zcode] waiting up to {d}s for {d} background command(s) ({d} moved at a timeout, {d} started with run_in_background); raise ZCODE_BACKGROUND_WAIT_TIMEOUT_MS to wait longer\n",
        .{ bound_ns / std.time.ns_per_s, start.total(), start.moved, start.adopted },
    ) catch {};

    if (awaitAll(bound_ns)) {
        reportUntracked(start);
        return;
    }

    const left = pending();
    if (left.moved > 0) {
        std_io.stderrWriter().print(
            "[zcode] {d} command(s) moved to the background are still running after {d}s; stopping them before exit\n",
            .{ left.moved, bound_ns / std.time.ns_per_s },
        ) catch {};
        streaming_child.terminateDetached();
    }
    if (left.adopted > 0) {
        var buf: [512]u8 = undefined;
        std_io.stderrWriter().print(
            "[zcode] {d} run_in_background command(s) are still running after {d}s and are left running: {s}\n",
            .{ left.adopted, bound_ns / std.time.ns_per_s, formatAdoptedPids(&buf) },
        ) catch {};
    }
    reportUntracked(left);
}

/// A background command the registry had no room for is one this run did NOT
/// wait for. Say so rather than let it look like a command that finished.
fn reportUntracked(counts: Pending) void {
    if (counts.untracked == 0) return;
    std_io.stderrWriter().print(
        "[zcode] {d} background command(s) could not be tracked (more than {d} at once), so this run did not wait for them\n",
        .{ counts.untracked, max_adopted },
    ) catch {};
}

/// Test-only: drop every tracked pid. The registry is process-global, so a
/// test that leaves entries behind would change what the next one measures.
pub fn resetForTest() void {
    for (&adopted) |*slot| slot.store(0, .release);
    untracked.store(0, .release);
}

const testing = std.testing;

test "pidAlive sees this process and not a pid that cannot exist" {
    const me: i32 = switch (builtin.target.os.tag) {
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    try testing.expect(pidAlive(me));
    try testing.expect(!pidAlive(0));
    try testing.expect(!pidAlive(-1));
    // pid_max is 4194304 at the very most on Linux and far lower on macOS, so
    // this one cannot be a live process.
    try testing.expect(!pidAlive(0x7fff_fff0));
}

test "an adopted command is pending until it exits" {
    resetForTest();
    defer resetForTest();

    // A real double-forked child: `sh -c '... &'` exits at once, so the inner
    // sleep is reparented and is NOT our child -- exactly the shape
    // `spawnDetachedScript` produces, and the shape `wait` cannot serve.
    //
    // The `>/dev/null 2>&1` is load-bearing, and for the same reason
    // `spawnDetachedScript` redirects into a log file: a backgrounded job
    // inherits the captured pipes and `std.process.run` reads them to EOF, so
    // without it this call would not return until the sleep was already over.
    const spawned = try std.process.run(testing.allocator, @import("zcode_runtime").io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 1 >/dev/null 2>&1 & echo $!" },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer testing.allocator.free(spawned.stdout);
    defer testing.allocator.free(spawned.stderr);
    const pid = try std.fmt.parseInt(i64, std.mem.trim(u8, spawned.stdout, " \t\r\n"), 10);

    try testing.expect(adopt(pid));
    try testing.expectEqual(@as(u32, 1), pending().adopted);
    try testing.expectEqual(@as(u32, 1), pending().total());

    // And the wait really is a wait: it comes back only once the command is
    // gone, which is the whole point -- the process may not exit first.
    try testing.expect(awaitAll(30 * std.time.ns_per_s));
    try testing.expectEqual(@as(u32, 0), pending().total());
    try testing.expect(!pidAlive(@intCast(pid)));
}

test "awaitAll reports the bound running out rather than hanging" {
    resetForTest();
    defer resetForTest();

    const spawned = try std.process.run(testing.allocator, @import("zcode_runtime").io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 >/dev/null 2>&1 & echo $!" },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer testing.allocator.free(spawned.stdout);
    defer testing.allocator.free(spawned.stderr);
    const pid = try std.fmt.parseInt(i64, std.mem.trim(u8, spawned.stdout, " \t\r\n"), 10);
    defer {
        std.posix.kill(@intCast(pid), std.posix.SIG.KILL) catch {};
        forget(pid);
    }

    try testing.expect(adopt(pid));
    try testing.expect(!awaitAll(150 * std.time.ns_per_ms));

    var buf: [128]u8 = undefined;
    const named = formatAdoptedPids(&buf);
    var expected: [32]u8 = undefined;
    try testing.expectEqualStrings(
        try std.fmt.bufPrint(&expected, "pid={d}", .{pid}),
        named,
    );
}

test "a command that died before we heard about it is not waited for" {
    resetForTest();
    defer resetForTest();

    // `adopt` is called after the spawn reports a pid, and that pid may
    // already be gone (the command crashed on startup). Tracking it would
    // hold a slot for a wait that can never end early.
    try testing.expect(!adopt(0x7fff_fff0));
    try testing.expectEqual(@as(u32, 0), pending().adopted);
    try testing.expectEqual(@as(u32, 0), pending().untracked);
}

test "every one-shot entry point waits for the commands it backgrounded" {
    // The defect this module exists to fix was not a wrong wait, it was a
    // MISSING one: `--print --output-format text` waited and
    // `--print --output-format json` did not, because the wait was a private
    // helper of the module that serves the first and the second is served by
    // `sdk/headless.zig`. Nothing in the type system connects a `defer` to the
    // function that needs it, and a behavioural test needs a provider, so this
    // is the guard: each file that drives a run to completion and then lets the
    // process exit has to call the wait.
    //
    // If an entry point moves, point this at the file it moved to -- do not
    // delete the case. An entry point that stops waiting is the whole bug.
    const entry_points = [_]struct { name: []const u8, source: []const u8 }{
        // --output-format json / stream-json, and the stream-json session.
        .{ .name = "sdk/headless.zig", .source = @embedFile("../sdk/headless.zig") },
        // --output-format text, `run`/`exec`, and --resume/--continue.
        .{ .name = "session_mgmt.zig", .source = @embedFile("../session_mgmt.zig") },
    };
    for (entry_points) |entry| {
        if (std.mem.indexOf(u8, entry.source, "awaitBeforeExit") == null) {
            std.debug.print("{s} no longer waits for backgrounded commands before exiting\n", .{entry.name});
            return error.EntryPointDoesNotWait;
        }
    }
}

test "the adopted registry is capped, and says so instead of losing the command" {
    resetForTest();
    defer resetForTest();

    const me: i64 = switch (builtin.target.os.tag) {
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    // This process is alive, so it stands in for a live background command.
    var taken: usize = 0;
    while (taken < max_adopted) : (taken += 1) {
        try testing.expect(adopt(me));
    }
    try testing.expectEqual(@as(u32, max_adopted), pending().adopted);

    // One past the cap: the command is not lost silently, it is COUNTED as
    // untracked so the end-of-run diagnostics can say the wait did not cover
    // it.
    try testing.expect(!adopt(me));
    try testing.expectEqual(@as(u32, 1), pending().untracked);
}
