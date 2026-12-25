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

/// This process's own pid, and its own process group, as a signal target that
/// must never be hit.
///
/// `stopAdopted` / `killAdoptedGroups` send `kill(-pid)` and then `kill(pid)`,
/// and a registry entry is only ever as trustworthy as the pid that was handed
/// to `adopt`. A slot holding this process's pid -- a bug, or a unit test that
/// stands this process in for a live command because it is conveniently
/// known-alive -- would make the orphan sweep SIGTERM zcode itself, turning a
/// cleanup into a self-kill. Checked on every send rather than only at `adopt`
/// time, because that is the one place where being wrong is unrecoverable.
fn isSelf(pid: i32) bool {
    if (pid <= 0) return true;
    if (builtin.target.os.tag == .windows) return false;
    const me: i32 = switch (builtin.target.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
    if (pid == me) return true;
    // Our own process group, too: `kill(-pgid)` on it reaches this process.
    return pid == @as(i32, @intCast(c_getpgrp()));
}

/// `getpgrp(2)`. Not re-exported by `std.c`, and `std.posix` has no wrapper.
extern "c" fn getpgrp() std.c.pid_t;
fn c_getpgrp() std.c.pid_t {
    return getpgrp();
}

/// `getpgid(2)`. Not re-exported by `std.c` either. A bare syscall with no
/// internal state, which is what makes it usable from the signal handler --
/// POSIX's async-signal-safe list names `getpgrp` and not `getpgid`, but the
/// difference is the argument, not the mechanism.
extern "c" fn getpgid(pid: std.c.pid_t) std.c.pid_t;

/// Does `pid` still lead a process group of its own -- i.e. is `getpgid(pid)`
/// equal to `pid`?
///
/// This is the question that makes a group send safe, and the registry is the
/// reason it has to be asked. Every pid that legitimately reaches a slot was
/// spawned by `task.spawnDetachedScript` through `setsid` (or `set -m` where
/// there is no `setsid`), so it is its own process-group leader by
/// construction -- see that function for why the two mechanisms are not
/// interchangeable; a slot holding a pid that is NOT a
/// group leader is holding a pid that is no longer the command it was
/// registered for. The ordinary way that happens is pid reuse: the command
/// exits, nothing clears the slot, and the kernel hands the number to an
/// unrelated process -- after which `kill(-pid, TERM)` and the SIGKILL 500ms
/// behind it land on a stranger's process group.
///
/// Fail CLOSED: a pid whose group cannot be confirmed is not signalled at all,
/// not even on the bare pid. The bare-pid fallback used to be here for "a
/// command adopted through some other route", but no such route exists -- and
/// a fallback that cannot tell a non-leader command from a reused pid is a
/// fallback that signals strangers. A background command zcode cannot prove it
/// still owns is a command zcode does not stop.
pub fn leadsOwnGroup(pid: i32) bool {
    if (pid <= 0) return false;
    if (builtin.target.os.tag == .windows) return false;
    const pid_t: std.c.pid_t = @intCast(pid);
    const pgid = getpgid(pid_t);
    if (pgid < 0) return false; // ESRCH (gone) or EPERM (not in our session)
    return pgid == pid_t;
}

/// Wait until the kernel agrees `pid` leads a process group of its own, up to
/// a short bound. Returns whether it does.
///
/// There is a window between a detached command's pid being KNOWN and its group
/// being established, and every sweep in this module is built on the predicate
/// that closes it. `set -m` had no such window: the shell calls `setpgid` on
/// both sides of the fork, before the exec, so `$!` and the pgid become true
/// together. `setsid` -- which is what `spawnDetachedScript` uses, because
/// `set -m` needs a controlling terminal and so does nothing under dash in a
/// `--print` run -- establishes the group in the CHILD, partway down an
/// exec chain of `nohup` then `setsid` then the wrapper. So `$!` is reported
/// first and `getpgid(pid) == pid` becomes true microseconds later.
///
/// Microseconds are enough to matter, because the sweeps fail CLOSED: a pid
/// registered before its group has settled is a pid `signalCommandGroup` will
/// refuse, and the command then runs for ever. Observed as five tests failing
/// on ubuntu-latest with `getpgid` still reporting the launcher's group.
///
/// Polls rather than blocking on anything, because there is nothing to block
/// on: the command is not our child and its grouping is not an event we can
/// wait for. One poll is the normal case, including every `set -m` platform
/// where it is already true.
pub fn awaitGroupLeadership(pid: i32, tries: usize) bool {
    var n: usize = 0;
    while (n < tries) : (n += 1) {
        if (leadsOwnGroup(pid)) return true;
        // A command that has already exited will never lead a group, and
        // waiting out the bound for it would just slow every caller down.
        if (!pidAlive(pid)) return false;
        sleepNs(std.time.ns_per_ms);
    }
    return leadsOwnGroup(pid);
}

/// The bound every production caller uses. The exec chain is three `execve`s
/// and no I/O, so this is orders of magnitude more than it needs; it is sized
/// to survive a loaded two-core CI runner, which is where the window was first
/// seen at all.
pub const group_leadership_tries = 500;

/// May this process aim `kill(-pid, sig)` at `pid`?
///
/// The two questions that have to be answered yes before any sweep in this
/// process signals a process group, exported so the other registries that
/// sweep by group -- `core/stdio_servers.zig` -- ask them in exactly the same
/// words rather than growing their own almost-right copy.
pub fn mayBeSignalled(pid: i32) bool {
    return !isSelf(pid) and leadsOwnGroup(pid);
}

/// Drop every slot whose command has exited.
///
/// Called at the top of BOTH sweeps, and that is the point: a slot was only
/// ever cleared as a side effect of `pending()`, which is called by the
/// headless wait and by the agent loop -- and by neither of the two sweeps
/// that signal. An interactive session whose model backgrounded a handful of
/// commands over an hour, all of them long finished, reached its session-end
/// `defer` with every one of those pids still in the table, and signalled each
/// one by number.
///
/// Async-signal-safe: `kill(pid, 0)` plus a compare-and-swap. The swap rather
/// than a blind store is because `adopt` may have reused the slot between the
/// load and here.
fn pruneDead() void {
    for (&adopted) |*slot| {
        const pid = slot.load(.acquire);
        if (pid == 0) continue;
        if (pidAlive(pid)) continue;
        _ = slot.cmpxchgStrong(pid, 0, .acq_rel, .acquire);
    }
}

/// How many signals the sweeps have actually aimed at a process group, for the
/// tests. "Did not kill the bystander" is only half the assertion that matters
/// here; "never aimed at it in the first place" is the other half, and a live
/// bystander cannot distinguish a refused send from one that was sent and
/// ignored.
var sends_for_test: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

pub fn signalSendCountForTest() u32 {
    return sends_for_test.load(.acquire);
}

pub fn resetSignalSendCountForTest() void {
    sends_for_test.store(0, .release);
}

/// `nanosleep(2)`. Used instead of the `clock` shim where `rt.io` may already
/// be gone -- see `stopAdopted`.
extern "c" fn nanosleep(rqtp: *const std.c.timespec, rmtp: ?*std.c.timespec) c_int;
fn sleepNs(ns: u64) void {
    var req: std.c.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    _ = nanosleep(&req, null);
    req = undefined;
}

/// SIGTERM (or SIGKILL) a background command's whole process group.
///
/// `spawnDetachedScript` launches every `run_in_background` command as its own
/// process-group leader, so the pid it reports back is ALSO that command's
/// process-group id: the group holds the wrapper `/bin/sh
/// .zcode/state/task-runs/N.sh`, the
/// shell-snapshot shim it sources, and whatever the command itself forked.
/// `kill(-pid)` is therefore the only send that reaches the actual work --
/// signalling the bare pid takes the wrapper down and leaves the
/// `until [ -f build.out ]; do sleep 2; done` grandchild spinning, reparented
/// to init, which is exactly the 18-hour orphan this exists to prevent.
///
/// There is no bare-pid fallback, deliberately -- see `leadsOwnGroup`. A pid
/// that does not lead its own group is not the command the slot was registered
/// for, and the one thing worse than failing to stop a background command is
/// stopping something else. Returns whether a signal was actually sent, so a
/// caller can tell "stopped it" from "would not aim at it".
/// Async-signal-safe: atomic loads, `getpgid` and `kill`.
fn signalCommandGroup(pid: i32, sig: std.posix.SIG) bool {
    if (isSelf(pid)) return false;
    if (!leadsOwnGroup(pid)) return false;
    const pid_t: std.posix.pid_t = @intCast(pid);
    _ = sends_for_test.fetchAdd(1, .release);
    std.posix.kill(-pid_t, sig) catch return false;
    return true;
}

/// How `signalUntilGone` repeats a signal: this many sends at most, this far
/// apart.
const resend_passes: usize = 6;
const resend_gap_ns: u64 = 4 * std.time.ns_per_ms;

/// Send `sig` to every group in `pids` until it has no members left, a bounded
/// number of times. Entries are zeroed as their groups empty.
///
/// One `kill(-pgid, sig)` is not enough, because it can miss a process that is
/// being forked: on macOS the kernel's walk of the group can pass it by, and on
/// Linux a libc that blocks signals around `fork` lets the parent finish the
/// fork with the signal still pending, which a child does not inherit. The
/// wrapper leading the group dies of the signal, `leadsOwnGroup` then refuses
/// any later attempt, and the child runs for ever under pid 1.
///
/// Freezing the group with SIGSTOP first, so that one send would do, was tried
/// and lost MORE groups on Linux: a parent frozen inside that blocked window
/// completes its fork on SIGCONT, after the signal has been and gone.
///
/// Async-signal-safe: `kill` and `nanosleep`. Bounded in total, not per group,
/// and it returns as soon as every group is empty.
fn signalUntilGone(pids: *[max_adopted]i32, sig: std.posix.SIG) void {
    var pass: usize = 0;
    while (pass < resend_passes) : (pass += 1) {
        if (pass > 0) sleepNs(resend_gap_ns);
        var any_alive = false;
        for (pids) |*pid| {
            if (pid.* == 0) continue;
            if (!groupHasMembers(pid.*)) {
                pid.* = 0;
                continue;
            }
            any_alive = true;
            signalKnownGroup(pid.*, sig);
        }
        if (!any_alive) return;
    }
}

/// SIGTERM, once, the process group of every pid in `pids`, zeroing the entries
/// it will not aim at. Returns how many groups were signalled.
fn terminateGroups(pids: *[max_adopted]i32) u32 {
    var aimed: u32 = 0;
    for (pids) |*pid| {
        if (pid.* == 0) continue;
        if (signalCommandGroup(pid.*, std.posix.SIG.TERM)) aimed += 1 else pid.* = 0;
    }
    return aimed;
}

/// Signal a group this sweep has ALREADY proved it owns, without asking
/// `leadsOwnGroup` again: the leader may have died since, and the members it
/// left behind are exactly who the signal is for. Sound only for a group seen
/// alive moments ago, because a pid is not reissued while a group of that
/// number still has members.
fn signalKnownGroup(pid: i32, sig: std.posix.SIG) void {
    if (pid <= 0 or isSelf(pid)) return;
    std.posix.kill(-@as(std.posix.pid_t, @intCast(pid)), sig) catch {};
}

/// Does process group `pgid` still have a member? The leader exiting does not
/// make this false, which is the difference from `pidAlive`.
fn groupHasMembers(pgid: i32) bool {
    if (pgid <= 0) return false;
    std.posix.kill(-@as(std.posix.pid_t, @intCast(pgid)), @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return true;
}

/// Copy every tracked `run_in_background` group into `out` and return how
/// many were written. Atomic loads only (`core/exit_children.zig`).
pub fn snapshotGroups(out: []i32) usize {
    var n: usize = 0;
    for (&adopted) |*slot| {
        const pid = slot.load(.acquire);
        if (pid > 0 and n < out.len) {
            out[n] = pid;
            n += 1;
        }
    }
    return n;
}

fn adoptedSnapshot() [max_adopted]i32 {
    var pids: [max_adopted]i32 = @splat(0);
    for (&adopted, &pids) |*slot, *pid| pid.* = slot.load(.acquire);
    return pids;
}

/// SIGTERM every `run_in_background` command still tracked, resending for a few
/// milliseconds to whatever is left (see `signalUntilGone`). It does not wait
/// out a graceful shutdown. The resend is for this path only: the process is
/// about to exit, so nothing else will ever stop a child the first send missed.
///
/// Async-signal-safe (see `signalUntilGone`), so this is what the
/// SIGINT/SIGTERM/SIGHUP/SIGQUIT handler in `main.zig` calls. Deliberately
/// does NOT clear the slots of the commands it signals: a signal handler exits
/// the process straight afterwards, and a non-handler caller wants
/// `stopAdopted`, which escalates and then clears.
///
/// It DOES prune the dead ones first. Nothing else on this path ever did, and
/// a slot holding a pid that exited an hour ago is a pid the kernel may have
/// reissued to somebody else.
pub fn killAdoptedGroups() void {
    pruneDead();
    var pids = adoptedSnapshot();
    if (terminateGroups(&pids) == 0) return;
    sleepNs(resend_gap_ns);
    signalUntilGone(&pids, std.posix.SIG.TERM);
}

/// Stop every `run_in_background` command still tracked: SIGTERM the group,
/// a grace period, SIGKILL whatever is left, then drop the slots.
///
/// This is the non-signal-handler counterpart of `killAdoptedGroups` and the
/// mirror of `streaming_child.terminateDetached` for the other kind of
/// backgrounded command. Returns how many commands were still alive when it
/// started, so a caller can report what it took down.
pub fn stopAdopted() u32 {
    // Prune BEFORE signalling, not as a side effect of somebody else calling
    // `pending()`. See `pruneDead`: the interactive session-end `defer` and the
    // `atexit` backstop both reach here, and neither of them had ever asked
    // whether the pids in the table were still the commands they were
    // registered for.
    pruneDead();
    // A slot `terminateGroups` will not aim at -- this process, its own group,
    // or a pid that no longer leads a group of its own -- comes back zeroed. It
    // is not a command this can stop, and counting it would spend the whole
    // grace period polling a process that is alive by definition.
    var pids = adoptedSnapshot();
    const stopped = terminateGroups(&pids);
    if (stopped == 0) {
        for (&adopted) |*slot| slot.store(0, .release);
        return 0;
    }

    // Grace, then escalate. A command that installed a SIGTERM handler and
    // uses it to finish writing a file gets the same courtesy
    // `streaming_child` gives a foreground child; one that ignores SIGTERM
    // does not get to outlive the session because of it.
    //
    // A fixed number of short `nanosleep`s rather than `clock`: this also
    // runs from the `atexit` sweep registered in `main.zig`, i.e. after main
    // has returned, and nothing there may depend on `rt.io` still being a
    // working `std.Io` -- a cleanup that hangs is worse than the orphan it
    // was cleaning up.
    //
    // By GROUP, not by the wrapper's pid: the wrapper is a plain `/bin/sh` that
    // dies of the SIGTERM at once, and asking about it alone skipped the
    // SIGKILL for a grandchild that ignored the signal. A group seen empty is
    // dropped on the spot so its number is never aimed at again.
    var waited: usize = 0;
    while (waited < grace_polls) : (waited += 1) {
        var any_alive = false;
        for (&pids) |*pid| {
            if (pid.* == 0) continue;
            if (groupHasMembers(pid.*)) any_alive = true else pid.* = 0;
        }
        if (!any_alive) break;
        sleepNs(grace_poll_ns);
    }
    signalUntilGone(&pids, std.posix.SIG.KILL);
    // Released only now, so a signal landing during the grace period above
    // still finds these commands in the registry.
    for (&adopted) |*slot| slot.store(0, .release);
    return stopped;
}

/// Time between SIGTERM and SIGKILL in `stopAdopted`. Matches
/// `streaming_child`'s own grace for the other kind of backgrounded command.
pub const kill_grace_ns: u64 = 500 * std.time.ns_per_ms;

/// `kill_grace_ns` as a poll count and a poll interval, so the grace loop
/// needs no clock. See `stopAdopted` for why it may not have one.
const grace_poll_ns: u64 = 20 * std.time.ns_per_ms;
const grace_polls: usize = kill_grace_ns / grace_poll_ns;

/// Stop everything this process put in the background, both kinds, and say
/// how many `run_in_background` commands that took.
///
/// This is what "the session is over" means for background work. An
/// interactive session reaches it from its `defer`; a headless run reaches it
/// from `awaitBeforeExit` once the documented background time limit is spent.
/// The two kinds are stopped TOGETHER on purpose: the defect this closes was
/// one kind being swept and the other left behind, and a caller that has to
/// remember to call two functions is how that happened.
pub fn stopAllBackgroundWork() u32 {
    streaming_child.terminateDetached();
    return stopAdopted();
}

/// PID liveness via `kill(pid, 0)`: signal 0 posts nothing but probes
/// existence. Success -> alive. EPERM -> alive (it exists, it is just not ours
/// to signal). ESRCH / anything else -> gone.
///
/// A zombie is gone. An adopted command is reparented to pid 1, and a real init
/// reaps it at once -- but a container's pid 1 is often a plain command that
/// never does, and there a finished command answered signal 0 forever.
pub fn pidAlive(pid: i32) bool {
    if (pid <= 0) return false;
    const pid_t: std.posix.pid_t = @intCast(pid);
    std.posix.kill(pid_t, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return !isZombie(pid);
}

/// Linux only: does /proc say this pid has exited and is waiting to be reaped?
/// Async-signal-safe -- three raw syscalls and a stack buffer.
fn isZombie(pid: i32) bool {
    if (comptime builtin.target.os.tag != .linux) return false;
    const linux = std.os.linux;
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return false;
    const opened = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return false;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    var buf: [128]u8 = undefined;
    const got = linux.read(fd, &buf, buf.len);
    if (linux.errno(got) != .SUCCESS) return false;
    return statStateIsZombie(buf[0..got]);
}

/// `/proc/<pid>/stat` is "pid (comm) state ...", and comm may itself hold
/// parentheses, so the state is what follows the LAST one.
fn statStateIsZombie(stat: []const u8) bool {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    if (close + 2 >= stat.len) return false;
    return stat[close + 2] == 'Z' or stat[close + 2] == 'X';
}

test "a zombie's /proc stat line reads as gone, whatever its name holds" {
    try testing.expect(statStateIsZombie("42 (sh) Z 1 42 42 0"));
    try testing.expect(statStateIsZombie("42 (a) S (b) Z 1 42"));
    try testing.expect(!statStateIsZombie("42 (Z) S 1 42 42 0"));
    try testing.expect(!statStateIsZombie("42 (sh"));
}

test "pidAlive: an exited child that nobody has reaped is gone" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const rt = @import("zcode_runtime");
    var child = try std.process.spawn(rt.io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" } });
    const pid: i32 = @intCast(child.id.?);
    defer _ = child.wait(rt.io) catch {};
    var tries: usize = 0;
    while (pidAlive(pid) and tries < 200) : (tries += 1) clock.sleepNanos(10 * std.time.ns_per_ms);
    try testing.expect(!pidAlive(pid));
    // Still in the table: signal 0 alone would have said alive.
    try std.posix.kill(pid, @fromBackingInt(@intCast(0)));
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
///
/// Called from every place `tools/task.zig` moves a shell-backed task out of
/// `running` -- `taskStop` once the process tree is down, and
/// `refreshTaskRuntimeState` / `markTaskVanished` when the wrapper's exit code
/// shows up or the pid is found gone. That matters because the sweeps SIGNAL
/// these pids: a slot released when the command actually ends can never be a
/// pid the kernel has since reissued to somebody else. `pruneDead` is the
/// backstop for the commands no poll ever looked at again, not the plan.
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
        .moved = movedCount(),
        .adopted = live,
        .untracked = untracked.load(.acquire),
    };
}

/// Test-only injection for the `moved` count. Negative means "ask
/// `streaming_child`", which is every non-test caller.
///
/// The detached set can only be grown by a real foreground command that
/// reached its timeout and was moved along with its pipes still held, which a
/// unit test cannot stage. Without this, the exit path's per-kind bounds -- the
/// thing that regressed -- had no behavioural test at all.
var moved_override_for_test: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1);

pub fn setMovedCountForTest(n: ?u32) void {
    moved_override_for_test.store(if (n) |v| @intCast(v) else -1, .release);
}

fn movedCount() u32 {
    const override = moved_override_for_test.load(.acquire);
    if (override >= 0) return @intCast(override);
    return streaming_child.detachedCount();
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

/// `awaitAll` for the `run_in_background` kind alone.
///
/// The two kinds are waited for together at exit, but not before the final
/// answer: a command the MODEL asked to background is work it means to collect
/// (a build, a watch, a test run), while a foreground command that merely
/// reached its timeout is most often a server that will never exit, and holding
/// a turn open for one of those would buy nothing. The exit path still accounts
/// for both -- see `awaitBeforeExit`.
pub fn awaitAdopted(timeout_ns: u64) bool {
    const start = clock.nowNanos();
    while (pending().adopted != 0) {
        if (timeout_ns != 0 and clock.nowNanos() - start >= @as(i128, @intCast(timeout_ns))) return false;
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    return true;
}

/// `awaitAll` for the `moved` kind alone -- foreground commands carried past
/// their timeout, which the exit path STOPS when their bound runs out.
pub fn awaitMoved(timeout_ns: u64) bool {
    const start = clock.nowNanos();
    while (pending().moved != 0) {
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

/// How long a one-shot run stays open for a command it ADOPTED
/// (`run_in_background`). The moved kind has its own, much shorter bound --
/// see `moved_wait_default_ns` -- because it is killed at the end of the wait
/// rather than collected.
///
/// Documented behaviour, from headless "Background tasks at exit": "for a
/// command that the main conversation started, for example a dev server or a
/// watch build, the run waits until the command exits or reaches its time
/// limit ... While the command runs, the 10-minute cap doesn't end the wait."
/// The cap it names is `CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS`, and that one
/// bounds *idle* waiting (subagents, workflows, wakeups) -- not a command that
/// is still running. What bounds a running command is the separate background
/// command time limit (tools reference, "Time limit for background commands"):
/// 30 minutes, "In a run with the `-p` flag whose prompt you pass as text
/// rather than with `--input-format stream-json`, both defaults are 10 minutes
/// instead of 30", raisable through `BASH_DEFAULT_TIMEOUT_MS` and never
/// shortenable by it ("neither can shorten a limit").
///
/// This used to be TEN SECONDS, and that is a whole order of magnitude short
/// of any of those numbers. bench-r19 background-process is what it cost: a
/// 24-second build started with `run_in_background` in a `--print` run, and
/// whether the artifact it wrote was on disk when the process exited was a
/// stopwatch race against this constant -- the same commit passed at 31.0s and
/// failed at 29.4s, with "build.out does not exist; the build never finished"
/// as the verdict. Ten seconds is not a bound on a background command, it is a
/// bound on *nearly finished* background commands, and nothing documents one.
///
/// Ten minutes, then: the documented default for the shape that reaches here
/// most often, a `-p` run whose prompt came in as text. The wait is not a hang
/// -- `awaitBeforeExit` says on stderr that it is waiting and what for, and the
/// commands it waits for are ones the model deliberately backgrounded.
///
/// This bound IS the documented background time limit, and that identity is
/// what `awaitBeforeExit` acts on: "In a session that runs unattended, such as
/// a run with the `-p` flag, an Agent SDK application, a CI job, or a cloud
/// session, background Bash and PowerShell commands have a time limit ... When
/// a background command reaches its time limit, Claude Code stops it and tells
/// Claude why" (tools reference, "Time limit for background commands"). Every
/// caller of `awaitBeforeExit` is one of those unattended shapes, so reaching
/// this bound is reaching the limit, and reaching the limit means the command
/// is STOPPED -- not left behind.
pub const wait_default_ns: u64 = 10 * std.time.ns_per_min;

/// How long the exit path waits for a command that was MOVED to the
/// background at its foreground timeout -- short, and deliberately nothing
/// like `wait_default_ns`.
///
/// The two kinds end differently, and that is the whole reason they get
/// different bounds. An adopted (`run_in_background`) command was `nohup`ed on
/// purpose, has its own log file and its own task id, so waiting the documented
/// command time limit for it costs nothing but patience and may collect the
/// result. A moved command is still this process's child and nothing else
/// holds a handle on it, so every second of its bound is spent waiting for a
/// command that is about to be stopped regardless. `awaitAdopted`'s own comment
/// names what a moved command usually is: "a foreground command that merely
/// reached its timeout is most often a server that will never exit".
///
/// Both kinds are STOPPED when their bound runs out. The adopted kind used to
/// be left running and merely named, and that is the 18-hour orphan this lane
/// closes: the process that reported the pid was gone, so nothing was ever
/// going to enforce the documented time limit on it, and the command outlived
/// its own sandbox scratch directory by most of a day.
///
/// Waiting for both kinds on the adopted kind's ten-minute bound is what this
/// fixes: a run that never used `run_in_background` at all -- just one
/// foreground command that hit its timeout -- held the process open for ten
/// minutes after printing its result and only then killed the command.
pub const moved_wait_default_ns: u64 = 10 * std.time.ns_per_s;

/// How long the AGENT LOOP may hold a final answer back waiting for a command
/// the model backgrounded. Seconds, and not the command time limit.
///
/// `wait_default_ns` bounds how long a background command may RUN before the
/// run gives up on it. This bounds how long one TURN is held back for it, and
/// those are paid by different people: the first is paid after the result is
/// printed, by a caller who has what it asked for, and the second is paid
/// before anything is printed, by a caller staring at silence.
///
/// Spending the command limit here regressed the canonical use of
/// `run_in_background`. `zcode -p "start the dev server and tell me the port"`
/// backgrounds a command that is MEANT never to exit, so the hold ran to its
/// bound every time, twice over (`agent_tools.max_background_holds`), and a
/// run that used to answer in about ten seconds answered in about twenty
/// minutes. A hold is a safety net for a command the model is waiting to
/// collect; a net that costs minutes is not one.
pub const hold_default_ns: u64 = 45 * std.time.ns_per_s;

/// How long `awaitBeforeExit` waits in silence before it says it is waiting.
pub const notice_after_ns: u64 = 5 * std.time.ns_per_s;

/// The documented background-command time limit, as nanoseconds.
///
/// `ZCODE_BACKGROUND_WAIT_TIMEOUT_MS` is the explicit local override and wins
/// outright (0 = wait as long as it takes), because it is this implementation's
/// own knob and a caller who sets it means it. `BASH_DEFAULT_TIMEOUT_MS` is the
/// documented one and may only RAISE the limit: "neither can shorten a limit: a
/// lower value leaves the defaults and the 2-hour maximum in place."
pub fn waitTimeoutNs() u64 {
    if (env_mod.getenv("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS")) |raw| {
        if (std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10)) |ms| {
            return ms * std.time.ns_per_ms;
        } else |_| {}
    }
    if (env_mod.getenv("BASH_DEFAULT_TIMEOUT_MS")) |raw| {
        if (std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10)) |ms| {
            const ns = ms * std.time.ns_per_ms;
            if (ns > wait_default_ns) return ns;
        } else |_| {}
    }
    return wait_default_ns;
}

/// The exit-path bound for the `moved` kind. See `moved_wait_default_ns`.
///
/// `ZCODE_BACKGROUND_WAIT_TIMEOUT_MS` is the explicit local knob and governs
/// both kinds, because a caller who sets it is talking about this process's
/// exit, not about one kind of backgrounded command.
/// `BASH_DEFAULT_TIMEOUT_MS` does NOT apply: it is the documented background
/// *command* time limit, and a moved command has already outlived its own
/// foreground limit and is killed here rather than collected.
pub fn movedWaitTimeoutNs() u64 {
    if (env_mod.getenv("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS")) |raw| {
        if (std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10)) |ms| {
            return ms * std.time.ns_per_ms;
        } else |_| {}
    }
    return moved_wait_default_ns;
}

/// How long the agent loop may hold a final answer back for an adopted
/// command. See `hold_default_ns`.
///
/// `ZCODE_BACKGROUND_HOLD_TIMEOUT_MS` is this bound's own knob and wins
/// outright. Otherwise the hold is `hold_default_ns`, further capped by the
/// end-of-run wait when THAT is shorter: holding a turn open longer than the
/// run would wait afterwards can only waste the turn. A zero (unbounded)
/// end-of-run wait does not make the hold unbounded -- an unbounded hold is a
/// hang with no result printed yet.
pub fn holdTimeoutNs() u64 {
    if (env_mod.getenv("ZCODE_BACKGROUND_HOLD_TIMEOUT_MS")) |raw| {
        if (std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10)) |ms| {
            return ms * std.time.ns_per_ms;
        } else |_| {}
    }
    const exit_bound = waitTimeoutNs();
    if (exit_bound == 0) return hold_default_ns;
    return @min(hold_default_ns, exit_bound);
}

/// The two bounds `awaitBeforeExit` waits on, one per kind.
pub const ExitBounds = struct {
    /// Foreground commands moved along at their timeout; killed at this bound.
    moved_ns: u64,
    /// `run_in_background` commands; left running and named at this bound.
    adopted_ns: u64,
};

pub fn exitBounds() ExitBounds {
    return .{ .moved_ns = movedWaitTimeoutNs(), .adopted_ns = waitTimeoutNs() };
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
///
/// Because the two kinds end differently they are also BOUNDED differently --
/// see `moved_wait_default_ns`. They used to share one bound and one
/// `awaitAll` over the combined count, so the ten-minute bound the adopted
/// kind is documented to get was also spent on a moved command that was going
/// to be killed at the end of it.
pub fn awaitBeforeExit() void {
    awaitBeforeExitWithBounds(exitBounds());
}

/// `awaitBeforeExit` with the bounds passed in, so a test can state them.
pub fn awaitBeforeExitWithBounds(bounds: ExitBounds) void {
    const start = pending();
    if (start.total() == 0) {
        reportUntracked(start);
        return;
    }

    // The bound this run can actually spend: the longest bound that any kind
    // still pending is entitled to. It is what the notice quotes and what
    // sizes the quiet window; each kind is then waited for on its own bound.
    const longest_ns: u64 = blk: {
        var longest: u64 = 0;
        if (start.moved != 0) {
            if (bounds.moved_ns == 0) break :blk 0;
            longest = bounds.moved_ns;
        }
        if (start.adopted != 0) {
            if (bounds.adopted_ns == 0) break :blk 0;
            if (bounds.adopted_ns > longest) longest = bounds.adopted_ns;
        }
        break :blk longest;
    };

    const began_ns = clock.nowNanos();

    // Documented: "When stderr is a terminal and the run has waited five
    // seconds, Claude Code prints a line to stderr that starts with 'Waiting
    // for background work to finish' and names the work." The threshold is
    // what matters here, not the wording: the notice used to go out the
    // instant anything was pending, so the overwhelmingly common case -- a
    // command that was already a few hundred milliseconds from exiting --
    // printed a scary "waiting up to 600s" line and then returned at once.
    // Five seconds of actual waiting is the point at which a caller needs to
    // be told why the process has not gone away yet.
    const quiet_ns: u64 = if (longest_ns == 0) notice_after_ns else @min(longest_ns, notice_after_ns);
    if (awaitAll(quiet_ns)) {
        reportUntracked(start);
        return;
    }

    // The quiet window closed on a deadline, not on a count, so the commands
    // may have exited in the moment between: saying "0 command(s)" would be a
    // worse report than saying nothing.
    const still = pending();
    if (still.total() == 0) {
        reportUntracked(start);
        return;
    }

    var bound_buf: [48]u8 = undefined;
    const bound_text: []const u8 = if (longest_ns == 0)
        "for as long as they take"
    else
        std.fmt.bufPrint(&bound_buf, "up to {d}s", .{longest_ns / std.time.ns_per_s}) catch "up to the configured bound";
    std_io.stderrWriter().print(
        "[zcode] waiting for background work to finish: {d} command(s) ({d} moved at a timeout, {d} started with run_in_background), {s}; raise ZCODE_BACKGROUND_WAIT_TIMEOUT_MS to wait longer\n",
        .{ still.total(), still.moved, still.adopted, bound_text },
    ) catch {};

    // The moved kind first, on its own short bound, because the end of its
    // wait is a kill: holding the adopted kind's bound over it would buy the
    // caller nothing but delay before the same SIGTERM.
    if (pending().moved != 0) {
        const done = if (remainingNs(bounds.moved_ns, began_ns)) |rem| awaitMoved(rem) else false;
        if (!done and pending().moved != 0) {
            std_io.stderrWriter().print(
                "[zcode] {d} command(s) moved to the background are still running after {d}s; stopping them before exit\n",
                .{ pending().moved, bounds.moved_ns / std.time.ns_per_s },
            ) catch {};
            streaming_child.terminateDetached();
        }
    }

    // Then the adopted kind, on the documented background-command time limit.
    // Spending the whole bound on them can only collect a result that would
    // otherwise be missed, because they are not killed until it is spent.
    //
    // And when it IS spent they are stopped, with their whole process group.
    // That is the documented consequence of the limit -- "When a background
    // command reaches its time limit, Claude Code stops it and tells Claude
    // why" -- and the only reading under which the limit means anything at
    // all once this process is about to disappear: there is no later moment,
    // and no other handle. Leaving them is what produced an orphaned
    // `.zcode/state/task-runs/N.sh` plus its `until [ -f build.out ]; do
    // sleep 2; done` child still spinning 18h40m after its zcode exited, in a
    // sandbox directory that no longer existed.
    //
    // An operator who wants the old "leave it behind" behaviour has
    // `ZCODE_BACKGROUND_WAIT_TIMEOUT_MS=0`, which makes the bound unbounded:
    // the run then waits for the command instead of outliving it, which is
    // the same promise kept the other way round.
    if (pending().adopted != 0) {
        const done = if (remainingNs(bounds.adopted_ns, began_ns)) |rem| awaitAdopted(rem) else false;
        if (!done and pending().adopted != 0) {
            var buf: [512]u8 = undefined;
            const named = formatAdoptedPids(&buf);
            const count = pending().adopted;
            std_io.stderrWriter().print(
                "[zcode] {d} run_in_background command(s) reached the background time limit after {d}s and were stopped before exit: {s}\n",
                .{ count, bounds.adopted_ns / std.time.ns_per_s, named },
            ) catch {};
            _ = stopAdopted();
        }
    }
    reportUntracked(pending());

    // Belt and braces, and the actual contract: nothing this process put in
    // the background may outlive it. Anything still tracked here either
    // finished (so this is a no-op) or ignored the stop above, and either way
    // the slots are cleared on the way out so a later `pending()` cannot
    // report a command that is gone.
    _ = stopAdopted();
}

/// How much of `bound_ns` is left since `began_ns`, as an `awaitAll`-shaped
/// timeout: 0 for an unbounded wait, null when the bound is already spent.
///
/// Null rather than 0 for "spent" is the whole point: `awaitAll(0)` means wait
/// forever, so returning 0 on an expired finite bound would invert it.
fn remainingNs(bound_ns: u64, began_ns: i128) ?u64 {
    if (bound_ns == 0) return 0;
    const delta = clock.nowNanos() - began_ns;
    const spent: u64 = if (delta <= 0) 0 else @intCast(delta);
    if (spent >= bound_ns) return null;
    return bound_ns - spent;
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
    sends_for_test.store(0, .release);
}

/// How many slots are OCCUPIED, with no liveness probe and no pruning.
///
/// `pending()` cannot answer this: it prunes as it counts, so it reports zero
/// for a table full of dead pids and makes "the slot was released when the
/// command ended" indistinguishable from "the slot was released by the act of
/// asking". The sweeps aim at whatever is in these slots, so what is in them
/// is the thing worth asserting.
pub fn trackedSlotCount() usize {
    var n: usize = 0;
    for (&adopted) |*slot| {
        if (slot.load(.acquire) != 0) n += 1;
    }
    return n;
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

test "bench-r20: every driver that waits for background work also takes the turn it starts" {
    // The companion to the case above, and the same kind of guard for the same
    // kind of defect. `awaitBeforeExit` collects an adopted command and then
    // lets the process go: it has no callback and no way back into the agent
    // loop, so on its own it can never satisfy "Claude then takes one more turn
    // with the outcome" (headless, "Background tasks at exit"). Each driver
    // that declares that wait therefore also has to ask for the turn BEFORE it
    // prints -- which is `AgentRuntime.maybeRunBackgroundFollowUpTurn`.
    //
    // If a driver moves, point this at the file it moved to -- do not delete
    // the case. A driver that waits and never takes the turn is the whole bug.
    const drivers = [_]struct { name: []const u8, source: []const u8 }{
        // --output-format json / stream-json.
        .{ .name = "sdk/headless.zig", .source = @embedFile("../sdk/headless.zig") },
        // --output-format text, `run`/`exec`, and --resume/--continue.
        .{ .name = "session_mgmt.zig", .source = @embedFile("../session_mgmt.zig") },
    };
    for (drivers) |driver| {
        if (std.mem.indexOf(u8, driver.source, "maybeRunBackgroundFollowUpTurn") == null) {
            std.debug.print("{s} waits for backgrounded commands but never takes the turn they start\n", .{driver.name});
            return error.DriverDoesNotTakeFollowUpTurn;
        }
    }

    // And the turn is held on the HOLD bound, not the command time limit:
    // nothing is printed while this waits, so it is paid in silence. Spending
    // `waitTimeoutNs` here is the bench-r19 fix-up's regression in a new
    // place -- a `-p` run that backgrounds a dev server would sit mute for
    // the whole documented command limit before printing anything at all.
    const runtime_source = @embedFile("../agent_runtime.zig");
    if (std.mem.indexOf(u8, runtime_source, "awaitAdopted(detached_commands.holdTimeoutNs())") == null) {
        std.debug.print("the follow-up turn no longer waits on holdTimeoutNs\n", .{});
        return error.FollowUpTurnUsesWrongBound;
    }
    try testing.expect(std.mem.indexOf(u8, runtime_source, "awaitAdopted(detached_commands.waitTimeoutNs())") == null);
}

test "bench-r19: the end-of-run wait is the documented background time limit, not a few seconds" {
    // The regression this pins is a NUMBER, so the number is the test.
    //
    // This bound used to be ten seconds, and a `run_in_background` build of 24
    // seconds -- the bench-r19 background-process task -- therefore ended with
    // the process exiting while the build was mid-flight. The scored artifact
    // either existed or did not depending on the machine's load: the same
    // commit passed at 31.0s wall and failed at 29.4s, reported as "build.out
    // does not exist; the build never finished".
    //
    // Nothing documents a ten-second bound. What is documented is the
    // background command TIME LIMIT (tools reference): 30 minutes, or 10
    // minutes "In a run with the `-p` flag whose prompt you pass as text",
    // with the idle ceiling explicitly not applying "While the command runs".
    // So the floor this asserts is ten minutes: anything shorter is a bound on
    // nearly-finished commands, which is not a contract at all.
    try testing.expect(wait_default_ns >= 10 * std.time.ns_per_min);
    try testing.expect(wait_default_ns <= 2 * std.time.ns_per_hour);
    // And the notice threshold is still well inside it, or a run would sit
    // silent for minutes with nothing left to print.
    try testing.expect(notice_after_ns < wait_default_ns);
}

test "bench-r19: BASH_DEFAULT_TIMEOUT_MS may raise the wait but never shorten it" {
    defer env_mod.clearOverrides();

    // "neither can shorten a limit: a lower value leaves the defaults and the
    // 2-hour maximum in place" (tools reference, raising the time limit). A
    // one-second value is exactly the shape that used to be able to cut a
    // build off, so it has to be ignored.
    env_mod.clearOverrides();
    try env_mod.setOverride("BASH_DEFAULT_TIMEOUT_MS", "1000");
    try testing.expectEqual(wait_default_ns, waitTimeoutNs());

    env_mod.clearOverrides();
    try env_mod.setOverride("BASH_DEFAULT_TIMEOUT_MS", "3600000");
    try testing.expectEqual(@as(u64, 3600 * std.time.ns_per_s), waitTimeoutNs());

    // The local override is explicit and wins outright, in both directions --
    // including 0, which is documented as "wait without one".
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "250");
    try env_mod.setOverride("BASH_DEFAULT_TIMEOUT_MS", "3600000");
    try testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), waitTimeoutNs());

    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "0");
    try testing.expectEqual(@as(u64, 0), waitTimeoutNs());

    // Garbage falls back to the documented default rather than to zero, which
    // would mean "wait forever" on a typo.
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "soon");
    try testing.expectEqual(wait_default_ns, waitTimeoutNs());
}

test "bench-r19: awaitAdopted waits for a run_in_background command and reports its bound" {
    resetForTest();
    defer resetForTest();

    // `awaitAdopted` is what the agent loop uses before it accepts a final
    // answer, and it must cover the `run_in_background` kind specifically: a
    // foreground command merely moved along at its timeout is usually a server
    // that never exits, and holding a turn open for one of those buys nothing.
    const spawned = try std.process.run(testing.allocator, @import("zcode_runtime").io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 1 >/dev/null 2>&1 & echo $!" },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer testing.allocator.free(spawned.stdout);
    defer testing.allocator.free(spawned.stderr);
    const pid = try std.fmt.parseInt(i64, std.mem.trim(u8, spawned.stdout, " \t\r\n"), 10);

    try testing.expect(adopt(pid));
    // Too short a bound answers false rather than blocking or lying.
    try testing.expect(!awaitAdopted(50 * std.time.ns_per_ms));
    try testing.expectEqual(@as(u32, 1), pending().adopted);
    // A real one waits for the exit.
    try testing.expect(awaitAdopted(30 * std.time.ns_per_s));
    try testing.expectEqual(@as(u32, 0), pending().adopted);
}

test "bench-r19 fix-up: the in-loop hold is bounded in seconds, not by the command time limit" {
    defer env_mod.clearOverrides();

    // The regression: `agent_runtime`'s mid-loop hold called
    // `awaitAdopted(waitTimeoutNs())`, so a `run_in_background` command that
    // was deliberately left running -- the canonical use of the flag -- blocked
    // the agent loop for the whole documented COMMAND time limit, twice over
    // (`max_background_holds`). `zcode -p "start the dev server and tell me the
    // port"` went from ~10s to ~20 minutes of silence.
    //
    // The command time limit and the in-loop hold are different bounds with
    // different jobs. The command limit says how long a background command may
    // RUN; the hold says how long one TURN may be held back for it, and that
    // one is paid in a stalled conversation, so it is counted in seconds.
    env_mod.clearOverrides();
    try testing.expect(hold_default_ns <= std.time.ns_per_min);
    try testing.expect(hold_default_ns < wait_default_ns);
    try testing.expectEqual(hold_default_ns, holdTimeoutNs());

    // Raising the documented command time limit lengthens how long a command
    // may run. It must not lengthen how long a turn is held for it.
    try env_mod.setOverride("BASH_DEFAULT_TIMEOUT_MS", "7200000");
    try testing.expectEqual(hold_default_ns, holdTimeoutNs());
    try testing.expect(waitTimeoutNs() > holdTimeoutNs());

    // A SHORTER end-of-run wait does bound the hold: holding a turn longer
    // than the run itself would wait can only waste the turn.
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "1000");
    try testing.expectEqual(@as(u64, 1000 * std.time.ns_per_ms), holdTimeoutNs());

    // "wait as long as it takes" at exit still leaves the hold bounded -- the
    // hold is what a stalled loop pays, and an unbounded one is a hang.
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "0");
    try testing.expectEqual(hold_default_ns, holdTimeoutNs());

    // And the hold has its own explicit knob, which wins outright.
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_HOLD_TIMEOUT_MS", "250");
    try testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), holdTimeoutNs());
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_HOLD_TIMEOUT_MS", "soon");
    try testing.expectEqual(hold_default_ns, holdTimeoutNs());
}

test "bench-r19 fix-up: the agent loop holds its answer on the hold bound, not the command limit" {
    // The bound is chosen at the call site, so the call site is the test. A
    // behavioural test would need a provider, and the thing that went wrong
    // was one identifier: `waitTimeoutNs` where `holdTimeoutNs` belongs.
    const source = @embedFile("../agent_runtime.zig");
    if (std.mem.indexOf(u8, source, "awaitAdopted(detached_commands.holdTimeoutNs())") == null) {
        std.debug.print("the agent loop's mid-loop hold no longer uses holdTimeoutNs\n", .{});
        return error.LoopHoldUsesWrongBound;
    }
    try testing.expect(std.mem.indexOf(u8, source, "awaitAdopted(detached_commands.waitTimeoutNs())") == null);
}

test "bench-r19 fix-up: a command moved at its timeout is not waited for in minutes before being killed" {
    defer env_mod.clearOverrides();

    // The `moved` kind is KILLED at the bound -- it is still our child and
    // leaving it behind is the orphaned `npm run dev` `streaming_child` exists
    // to avoid. So every second of that bound is a second the caller waits for
    // a command that is about to be stopped anyway, and the kind's own doc
    // comment says what it usually is: "a foreground command that merely
    // reached its timeout is most often a server that will never exit".
    //
    // This regressed because `awaitBeforeExit` waited on the COMBINED
    // `pending().total()` with the adopted kind's ten-minute bound, so a run
    // that never used `run_in_background` at all held the process open for ten
    // minutes after its result and only then killed the command.
    env_mod.clearOverrides();
    try testing.expect(moved_wait_default_ns <= 30 * std.time.ns_per_s);
    try testing.expect(moved_wait_default_ns < wait_default_ns);
    try testing.expectEqual(moved_wait_default_ns, movedWaitTimeoutNs());

    // The documented background-command time limit raises the bound for the
    // kind it is documented for, and not the kind that gets killed.
    try env_mod.setOverride("BASH_DEFAULT_TIMEOUT_MS", "7200000");
    try testing.expectEqual(moved_wait_default_ns, movedWaitTimeoutNs());
    try testing.expectEqual(@as(u64, 7200 * std.time.ns_per_s), waitTimeoutNs());

    // The explicit local knob is explicit: it governs both kinds, in both
    // directions.
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "250");
    try testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), movedWaitTimeoutNs());
    try testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), waitTimeoutNs());
}

test "bench-r19 fix-up: the exit wait stops a moved command on its own bound, not the adopted one" {
    resetForTest();
    defer resetForTest();
    defer setMovedCountForTest(null);

    // `streaming_child`'s detached set can only be grown by a real foreground
    // command that reached its timeout, which a unit test cannot stage, so the
    // count is injected and the bounds are passed in. What is under test is the
    // SHAPE of the wait: with a two-hour adopted bound in force and one moved
    // command pending, the exit path must come back on the moved bound.
    setMovedCountForTest(1);
    try testing.expectEqual(@as(u32, 1), pending().moved);

    const started = clock.nowNanos();
    awaitBeforeExitWithBounds(.{
        .moved_ns = 150 * std.time.ns_per_ms,
        .adopted_ns = 2 * std.time.ns_per_hour,
    });
    const elapsed = clock.nowNanos() - started;
    try testing.expect(elapsed < @as(i128, 30 * std.time.ns_per_s));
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

// --- The orphan sweep (bench-r22 run-termination-and-orphans) --------------
//
// The defect these cover, observed on macOS: an orphaned
// `/bin/sh .../.zcode/state/task-runs/2.sh` and its
// `until [ -f build.out ]; do sleep 2; done` child, reparented to pid 1, still
// spinning 18h40m after the zcode that started them had exited, with their
// sandbox cwd long deleted. Reproduced on this branch's binary before the fix,
// three ways: a plain `--print` run whose exit wait ran out, and a SIGTERM or
// SIGHUP delivered to zcode while the wait was in progress.
//
// Each test spawns a REAL double-forked group the same way
// `spawnDetachedScript` does (so the reported pid is also the process-group id,
// exactly as production produces) with a grandchild inside it, and then asserts
// by PGID that nothing in the group survived. The grandchild is the
// load-bearing part: signalling the bare pid takes the wrapper down and leaves
// the grandchild, which is the shape the orphan actually had.

/// `kill(-pgid, 0)`: does ANY process remain in this group? This is the
/// assertion the orphan needs -- "the wrapper exited" is not the same claim as
/// "nothing it forked is left".
fn groupAlive(pgid: i32) bool {
    if (pgid <= 0) return false;
    const pid_t: std.posix.pid_t = @intCast(pgid);
    std.posix.kill(-pid_t, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return true;
}

/// Start a background command group the way `spawnDetachedScript` does: the job
/// becomes its own process-group leader, `nohup`, output redirected away (an
/// inherited pipe would make `std.process.run` wait for EOF), and a grandchild
/// inside the group. Returns the pid, which is also the pgid.
///
/// The group mechanism has to be production's, not a convenient stand-in, and
/// that is why `setsid` is here: `set -m` only groups a background job in a
/// shell that could take a controlling terminal, so on its own this fixture
/// produced a NON-leader under dash in CI and both tests below then failed on
/// Linux for a reason that had nothing to do with what they assert. See
/// `tools/task.zig: spawnDetachedScript` for why the two spellings are
/// exclusive rather than belt-and-braces.
///
/// `setsid` is probed by ABSOLUTE PATH rather than through `command -v`, which
/// is the one difference from production that matters here: production runs its
/// launcher as `/bin/sh -lc`, a login shell that reads a profile and so always
/// has a PATH, while this fixture gets whatever environment the test runner
/// hands a child -- and a `command -v` lookup that comes back empty silently
/// selects the `set -m` branch that does not work on Linux. The probe list is
/// where util-linux installs it on both distro families.
const GROUP_BODY_FOR_TEST = "/bin/sh -c 'sh -c \"while :; do sleep 0.2; done\"' >/dev/null 2>&1";
/// A PATH lookup still runs as a LAST resort, after the absolute paths and
/// before `set -m`. It is what lets the `setsid` branch be exercised on a
/// machine that has no `/usr/bin/setsid` -- a macOS box with a stand-in earlier
/// on PATH -- which is the only way this branch can be tested where the bug it
/// fixes cannot be reproduced.
const GROUP_LAUNCH_FOR_TEST =
    "for s in /usr/bin/setsid /bin/setsid; do [ -x \"$s\" ] || continue; " ++
    "nohup \"$s\" " ++ GROUP_BODY_FOR_TEST ++ " & echo \"$! setsid-abs\"; exit 0; done; " ++
    "if command -v setsid >/dev/null 2>&1; then " ++
    "nohup setsid " ++ GROUP_BODY_FOR_TEST ++ " & echo \"$! setsid-path\"; exit 0; fi; " ++
    "set -m; nohup " ++ GROUP_BODY_FOR_TEST ++ " & echo \"$! set-m\"";

/// The pid (which must also be the pgid) plus which branch produced it, so a
/// failure says WHY rather than only that the pgid did not match the pid.
const GroupForTest = struct { pid: i64, how: [16]u8 = @splat(0), how_len: usize = 0 };

fn spawnGroupForTest(allocator: std.mem.Allocator) !GroupForTest {
    const spawned = try std.process.run(allocator, @import("zcode_runtime").io, .{
        .argv = &.{ "/bin/sh", "-c", GROUP_LAUNCH_FOR_TEST },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer allocator.free(spawned.stdout);
    defer allocator.free(spawned.stderr);

    const line = std.mem.trim(u8, spawned.stdout, " \t\r\n");
    var it = std.mem.tokenizeAny(u8, line, " \t");
    const pid_text = it.next() orelse return error.Unexpected;
    var out: GroupForTest = .{ .pid = try std.fmt.parseInt(i64, pid_text, 10) };
    const how = it.next() orelse "?";
    out.how_len = @min(how.len, out.how.len);
    @memcpy(out.how[0..out.how_len], how[0..out.how_len]);
    return out;
}

/// `getpgid` on a pid, for the diagnostics only: `leadsOwnGroup` answers the
/// question, this says what the kernel actually reported when the answer was no.
fn reportGroupForTest(g: GroupForTest) void {
    std.debug.print(
        "spawnGroupForTest: pid={d} getpgid={d} launched-by={s}\n",
        .{ g.pid, getpgid(@intCast(g.pid)), g.how[0..g.how_len] },
    );
}

/// Spawn the stand-in AND assert the one property every test below is built
/// on, so a fixture that silently produced a non-leader fails as itself with
/// the kernel's own answer printed, instead of as five unrelated assertions.
fn startGroupForTest() !i64 {
    const g = try spawnGroupForTest(testing.allocator);
    if (!awaitGroupLeadership(@intCast(g.pid), group_leadership_tries)) {
        reportGroupForTest(g);
        killGroupForTest(@intCast(g.pid));
        return error.FixtureCommandIsNotAGroupLeader;
    }
    return g.pid;
}

/// Poll until the group is gone, or give up. A SIGKILL is not synchronous.
fn awaitGroupGone(pgid: i32, tries: usize) bool {
    var n: usize = 0;
    while (n < tries) : (n += 1) {
        if (!groupAlive(pgid)) return true;
        sleepNs(20 * std.time.ns_per_ms);
    }
    return !groupAlive(pgid);
}

fn killGroupForTest(pgid: i32) void {
    std.posix.kill(-@as(std.posix.pid_t, @intCast(pgid)), std.posix.SIG.KILL) catch {};
}

test "bench-r22: stopAdopted takes a background command's whole process group down" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    const pid = try startGroupForTest();
    const pgid: i32 = @intCast(pid);
    errdefer killGroupForTest(pgid);

    // Staging check: the group really exists, and it is not ours.
    try testing.expect(groupAlive(pgid));
    try testing.expect(!isSelf(pgid));
    try testing.expect(adopt(pid));
    try testing.expectEqual(@as(u32, 1), pending().adopted);

    try testing.expectEqual(@as(u32, 1), stopAdopted());

    // By PGID, not by pid: the wrapper exiting proves nothing about the
    // `while :; do sleep 0.2; done` grandchild, and the grandchild was the
    // orphan.
    try testing.expect(awaitGroupGone(pgid, 150));
    // And the slot is released, so a later `pending()` cannot report a
    // command that is gone.
    try testing.expectEqual(@as(u32, 0), pending().adopted);
}

test "bench-r22: the exit wait stops an adopted command rather than leaving it behind" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();
    defer setMovedCountForTest(null);

    const pid = try startGroupForTest();
    const pgid: i32 = @intCast(pid);
    errdefer killGroupForTest(pgid);
    try testing.expect(adopt(pid));

    // The documented background time limit, compressed to something a test can
    // spend. The command never exits on its own, so the bound is certain to run
    // out -- which used to mean "named on stderr and left running", i.e. the
    // orphan.
    awaitBeforeExitWithBounds(.{
        .moved_ns = 50 * std.time.ns_per_ms,
        .adopted_ns = 150 * std.time.ns_per_ms,
    });

    try testing.expect(awaitGroupGone(pgid, 150));
    try testing.expectEqual(@as(u32, 0), pending().adopted);
}

test "bench-r22: the signal-handler sweep reaches a background command's group" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    const pid = try startGroupForTest();
    const pgid: i32 = @intCast(pid);
    errdefer killGroupForTest(pgid);
    try testing.expect(adopt(pid));

    // `killAdoptedGroups` is what `main.zig`'s SIGINT/SIGTERM/SIGHUP/SIGQUIT
    // handler calls, so it must be async-signal-safe: no allocation,
    // no `rt.io` clock and no waiting for the command to exit. The sweep is what the handler can
    // afford; the escalation belongs to `stopAdopted`.
    killAdoptedGroups();
    try testing.expect(awaitGroupGone(pgid, 150));
}

/// Start `script` under a wrapper that leads its own group, the shape
/// `task.spawnDetachedScript` leaves behind, and wait for it to touch `ready`.
fn startScriptGroupForTest(tmp: *testing.TmpDir, script: []const u8) !i32 {
    const rt_mod = @import("zcode_runtime");
    const dir = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, tmp);
    defer testing.allocator.free(dir);
    tmp.dir.deleteFile(rt_mod.io, "ready") catch {};
    try tmp.dir.writeFile(rt_mod.io, .{ .sub_path = "job.sh", .data = script });
    const launch = "if command -v setsid >/dev/null 2>&1; then setsid /bin/sh job.sh >/dev/null 2>&1 & echo $!; " ++
        "else set -m; /bin/sh job.sh >/dev/null 2>&1 & echo $!; fi";
    const result = try std.process.run(testing.allocator, rt_mod.io, .{
        .argv = &.{ "/bin/sh", "-c", launch },
        .cwd = .{ .path = dir },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    const pid = try std.fmt.parseInt(i32, std.mem.trim(u8, result.stdout, " \r\n"), 10);
    errdefer killGroupForTest(pid);
    if (!awaitGroupLeadership(pid, group_leadership_tries)) return error.FixtureCommandIsNotAGroupLeader;
    var n: usize = 0;
    while (n < 5000) : (n += 1) {
        if (tmp.dir.access(rt_mod.io, "ready", .{})) |_| return pid else |_| sleepNs(std.time.ns_per_ms);
    }
    return error.FixtureNeverStarted;
}

test "the signal-handler sweep does not lose a child that is being forked" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A bounded chain of subshells, each forking the next, so the sweep almost
    // always lands inside a fork. A single SIGTERM lost about 7% of these; the
    // loop is what turns that into a test that fails without the resend.
    var i: u64 = 0;
    while (i < 60) : (i += 1) {
        const pgid = try startScriptGroupForTest(&tmp, "f(){ [ $1 -gt 30 ] && exec sleep 20; (f $(($1+1)); :); }\n: > ready\nf 0\n:\n");
        errdefer killGroupForTest(pgid);
        try testing.expect(adopt(pgid));
        sleepNs((i % 10) * std.time.ns_per_ms);
        killAdoptedGroups();
        try testing.expect(awaitGroupGone(pgid, 150));
        resetForTest();
    }
}

test "stopAdopted kills a grandchild that ignores SIGTERM after its wrapper is gone" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const pgid = try startScriptGroupForTest(&tmp, "/bin/sh -c 'trap \"\" TERM; : > ready; while :; do sleep 0.2; done'\n:\n");
    errdefer killGroupForTest(pgid);
    try testing.expect(adopt(pgid));
    try testing.expectEqual(@as(u32, 1), stopAdopted());
    try testing.expect(awaitGroupGone(pgid, 150));
}

test "bench-r22: the sweep never signals this process or its own group" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    // A registry entry is only as trustworthy as the pid handed to `adopt`,
    // and this file's own cap test deliberately adopts THIS process because it
    // is conveniently known-alive. A sweep that honoured such an entry would
    // SIGTERM the test runner -- so the whole assertion here is that the next
    // line still executes.
    const me: i64 = switch (builtin.target.os.tag) {
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    try testing.expect(adopt(me));
    killAdoptedGroups();
    _ = stopAdopted();
    try testing.expect(pidAlive(@intCast(me)));

    // Our own process group is refused for the same reason: `kill(-pgid)` on
    // it reaches this process.
    try testing.expect(isSelf(@intCast(c_getpgrp())));
    try testing.expect(isSelf(@intCast(me)));
    try testing.expect(isSelf(0));
    try testing.expect(isSelf(-1));
}

test "bench-r22 fix-up: a slot whose command has exited is never signalled" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    // The reachable shape the sweeps had no answer for: a session whose model
    // backgrounded a command that has long since finished, and where nothing
    // called `pending()` afterwards -- the interactive session-end `defer` and
    // the `atexit` backstop both go straight to `stopAdopted`, and the signal
    // handler to `killAdoptedGroups`. Both then aimed `kill(-pid, TERM)` and a
    // SIGKILL 500ms behind it at a pid number the kernel is free to reissue.
    const pid = try startGroupForTest();
    const pgid: i32 = @intCast(pid);
    try testing.expect(adopt(pid));

    // End the command the way the real thing ends: on its own, with the
    // registry none the wiser.
    killGroupForTest(pgid);
    try testing.expect(awaitGroupGone(pgid, 150));

    resetSignalSendCountForTest();
    // The slot is still occupied -- that is the whole premise. `pending()`
    // would prune it, and `pending()` is exactly what neither sweep calls.
    try testing.expectEqual(@as(usize, 1), trackedSlotCount());

    try testing.expectEqual(@as(u32, 0), stopAdopted());
    killAdoptedGroups();

    // Nothing was aimed at that pid at all, and the table is clean again.
    try testing.expectEqual(@as(u32, 0), signalSendCountForTest());
    try testing.expectEqual(@as(usize, 0), trackedSlotCount());
}

test "bench-r22 fix-up: the sweeps refuse a pid that does not lead its own process group" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    // Every pid that legitimately reaches a slot was spawned as its own
    // process-group leader. A live pid that does NOT is a
    // pid the slot no longer owns -- which is what pid reuse hands you -- and
    // standing in for it here is a plain child of this process, which shares
    // THIS process's group.
    //
    // This is also where the bare-pid fallback used to do its damage: the
    // group send fails for a non-leader, and `kill(pid, TERM)` then lands on
    // whatever that pid now is.
    var bystander = try std.process.spawn(@import("zcode_runtime").io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer bystander.kill(@import("zcode_runtime").io);
    const bystander_pid: i32 = @intCast(bystander.id.?);

    // Staging: alive, not us, and not a group leader.
    try testing.expect(pidAlive(bystander_pid));
    try testing.expect(!isSelf(bystander_pid));
    try testing.expect(!leadsOwnGroup(bystander_pid));

    try testing.expect(adopt(bystander_pid));
    resetSignalSendCountForTest();

    try testing.expectEqual(@as(u32, 0), stopAdopted());
    killAdoptedGroups();

    try testing.expectEqual(@as(u32, 0), signalSendCountForTest());
    // Still there: a command zcode cannot prove it owns is a command zcode
    // does not stop. Failing closed loses an orphan at worst; failing open
    // takes down a stranger's process group.
    try testing.expect(pidAlive(bystander_pid));
    try testing.expectEqual(@as(usize, 0), trackedSlotCount());
}

test "bench-r22 fix-up: leadsOwnGroup separates a background command from a bare pid" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    const pid = try startGroupForTest();
    const pgid: i32 = @intCast(pid);
    defer killGroupForTest(pgid);

    // A detached background command is its own group leader, which is what
    // makes `kill(-pid)` the send that reaches the grandchild.
    try testing.expect(leadsOwnGroup(pgid));

    // And nothing else qualifies: this process leads its session's group only
    // by accident of how it was started, a pid that cannot exist has no group,
    // and 0 / negatives are not pids.
    try testing.expect(!leadsOwnGroup(0x7fff_fff0));
    try testing.expect(!leadsOwnGroup(0));
    try testing.expect(!leadsOwnGroup(-1));
}
