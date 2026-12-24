//! The long-lived stdio children that are not commands: MCP stdio servers and
//! LSP servers, and the signal-safe handle every exit route needs on them.
//!
//! These are the third kind of process zcode starts and the last one that had
//! nothing sweeping it. `core/detached_commands.zig` covers the two ways a Bash
//! command gets backgrounded and `core/async_hook_registry.zig` covers an async
//! hook still in flight; an MCP or LSP server spawned for the session was
//! reaped only by `terminateChild` / `ServerInstance.killChild` on a `deinit`
//! or `errdefer` path. `main` reaches `std.process.exit` from roughly 150
//! places and every one of them skips every `defer`, and a signal handler may
//! not take the registry mutex or allocate -- so `main.zig` said so in a
//! comment and left it there: "The MCP/LSP registries are NOT reachable from
//! here (draining them allocates), so long-lived stdio servers are still
//! re-parented to init on a hard signal".
//!
//! What saved most of those servers in practice is that the exit closes the
//! write end of their stdin pipe, and a well-behaved stdio server exits on EOF.
//! That is a convention, not a guarantee: a server that polls, that reads stdin
//! on a thread it never joins, or that was launched through a wrapper (`npx`,
//! `uvx`, `docker run`) which exits on EOF while the real server keeps running,
//! survives. The wrapper case is the one that matters most, and it is also why
//! the sweep here is by process GROUP: killing the wrapper is what leaves the
//! grandchild.
//!
//! So the spawns now ask for `pgid = 0` -- each server leads a process group of
//! its own -- and register their pid here. This table is a fixed array of
//! atomics, written from ordinary code and read with nothing but atomic loads,
//! `getpgid` and `kill`, which is what makes it usable from the
//! SIGINT/SIGTERM/SIGHUP/SIGQUIT handler and from the `atexit` backstop.
//!
//! It is a BACKSTOP, not the shutdown path. A clean `deinit` still closes stdin
//! and reaps the child, which is both gentler and the only route that can wait
//! for the server to flush. This table is what is left when there was no clean
//! deinit.

const std = @import("std");
const builtin = @import("builtin");
const detached_commands = @import("detached_commands.zig");
const clock = @import("clock.zig");

/// How many stdio servers the sweep can reach at once. Past this the server
/// still runs and is still reaped by its own `deinit`; only the emergency
/// sweep cannot reach it. A session configures a handful of MCP servers and at
/// most a few LSP servers, so the table is small.
pub const max_tracked = 32;

var tracked: [max_tracked]std.atomic.Value(i32) = @splat(std.atomic.Value(i32).init(0));

/// Count of servers that could not be tracked because every slot was taken.
var untracked: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// Start tracking a spawned stdio server. `pid` must be the child's pid, which
/// `pgid = 0` also makes its process-group id.
///
/// Takes an optional so a caller can hand over `child.id` directly: a spawn
/// that produced no pid is nothing to track.
pub fn track(pid: ?std.process.Child.Id) void {
    if (builtin.target.os.tag == .windows) return;
    const raw = pid orelse return;
    const narrow: i32 = std.math.cast(i32, raw) orelse return;
    if (narrow <= 0) return;
    for (&tracked) |*slot| {
        if (slot.cmpxchgStrong(0, narrow, .acq_rel, .acquire) == null) return;
    }
    _ = untracked.fetchAdd(1, .release);
}

/// Stop tracking a server that has been reaped.
///
/// Called from the ordinary teardown of every spawn that calls `track`, which
/// is the point: a slot released when the server is reaped can never hold a
/// pid the kernel has since reissued to somebody else, and this table is
/// signalled by process group.
pub fn forget(pid: ?std.process.Child.Id) void {
    if (builtin.target.os.tag == .windows) return;
    const raw = pid orelse return;
    const narrow: i32 = std.math.cast(i32, raw) orelse return;
    if (narrow <= 0) return;
    for (&tracked) |*slot| {
        if (slot.load(.acquire) == narrow) {
            _ = slot.cmpxchgStrong(narrow, 0, .acq_rel, .acquire);
            return;
        }
    }
}

/// SIGTERM every tracked stdio server's process group and clear the table.
///
/// Async-signal-safe: atomic loads, `getpgid` and `kill`, no allocation, no
/// clock and no waiting. This is what `main.zig` calls from the
/// SIGINT/SIGTERM/SIGHUP/SIGQUIT handler and from its `atexit` sweep.
///
/// By GROUP and never by bare pid, and only for a pid that still leads a group
/// of its own (`detached_commands.mayBeSignalled`). The group send is what
/// reaches a server behind an `npx` / `uvx` / `docker` wrapper; the
/// group-leader check is what stops a stale slot from aiming a SIGTERM at a
/// stranger that inherited the pid number. A server this cannot prove it still
/// owns is a server this does not signal.
pub fn killTrackedGroups() void {
    if (builtin.target.os.tag == .windows) return;
    for (&tracked) |*slot| {
        const pid = slot.swap(0, .acq_rel);
        if (pid <= 0) continue;
        if (!detached_commands.mayBeSignalled(pid)) continue;
        const pid_t: std.posix.pid_t = @intCast(pid);
        std.posix.kill(-pid_t, std.posix.SIG.TERM) catch {};
    }
}

/// Copy every tracked server's process group into `out` without clearing the
/// table, and return how many were written. Atomic loads only; the exit paths
/// take this before `killTrackedGroups` empties the table so a server that
/// ignores SIGTERM can still be sent SIGKILL (`core/exit_children.zig`).
pub fn snapshotGroups(out: []i32) usize {
    if (builtin.target.os.tag == .windows) return 0;
    var n: usize = 0;
    for (&tracked) |*slot| {
        const pid = slot.load(.acquire);
        if (pid > 0 and n < out.len) {
            out[n] = pid;
            n += 1;
        }
    }
    return n;
}

/// How many stdio servers the emergency sweep can currently reach. The slots
/// are reported as they are, with no liveness probe: what is in them is what
/// the sweep aims at, so what is in them is the thing worth asserting.
pub fn trackedCount() usize {
    var n: usize = 0;
    for (&tracked) |*slot| {
        if (slot.load(.acquire) > 0) n += 1;
    }
    return n;
}

/// How many servers could not be tracked because the table was full.
pub fn untrackedCount() u32 {
    return untracked.load(.acquire);
}

/// Test-only: empty the table. It is process-global, so an entry left behind
/// would change what the next test measures.
pub fn resetForTest() void {
    for (&tracked) |*slot| slot.store(0, .release);
    untracked.store(0, .release);
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const rt = @import("zcode_runtime");

/// A stdio-server stand-in: leads its own process group (`pgid = 0`, which is
/// what the MCP and LSP spawns now ask for), forks a grandchild inside that
/// group, and ignores stdin EOF -- i.e. exactly the shape that used to outlive
/// the session.
fn spawnServerLikeChild() !std.process.Child {
    return std.process.spawn(rt.io, .{
        .argv = &.{
            "/bin/sh",
            "-c",
            "sh -c 'while :; do sleep 0.2; done' & while :; do sleep 0.2; done",
        },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
}

fn groupAlive(pgid: i32) bool {
    if (pgid <= 0) return false;
    const pid_t: std.posix.pid_t = @intCast(pgid);
    std.posix.kill(-pid_t, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return true;
}

fn awaitGroupGone(pgid: i32, tries: usize) bool {
    var n: usize = 0;
    while (n < tries) : (n += 1) {
        if (!groupAlive(pgid)) return true;
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    return !groupAlive(pgid);
}

test "bench-r22 fix-up: the sweep takes a tracked stdio server's whole group down" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    var child = try spawnServerLikeChild();
    const pgid: i32 = @intCast(child.id.?);
    errdefer std.posix.kill(-@as(std.posix.pid_t, @intCast(pgid)), std.posix.SIG.KILL) catch {};

    // Staging: it leads its own group, so one send reaches the grandchild.
    try testing.expect(groupAlive(pgid));
    try testing.expect(detached_commands.leadsOwnGroup(pgid));

    track(child.id);
    try testing.expectEqual(@as(usize, 1), trackedCount());

    // All the signal handler and the `atexit` backstop can afford.
    killTrackedGroups();

    // Reap the direct child before measuring the group. The wrapper is OUR
    // child, so until it is waited for it stays a zombie -- and a zombie is
    // still a member of the process group, so `kill(-pgid, 0)` would answer
    // "alive" however dead the server actually was. Reaping it leaves the
    // grandchild as the only thing that can keep the group id valid, which is
    // precisely the claim worth asserting.
    child.kill(rt.io);

    // By PGID: the `/bin/sh` wrapper exiting proves nothing about the
    // `while :; do sleep 0.2; done` grandchild, and under `npx` the grandchild
    // IS the server.
    try testing.expect(awaitGroupGone(pgid, 200));
    // And the table is empty, so a second sweep cannot aim at the pid again.
    try testing.expectEqual(@as(usize, 0), trackedCount());
}

test "bench-r22 fix-up: a reaped stdio server is forgotten, and the sweep refuses a stale pid" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    var child = try spawnServerLikeChild();
    const pgid: i32 = @intCast(child.id.?);
    track(child.id);
    try testing.expectEqual(@as(usize, 1), trackedCount());

    // The ordinary teardown: the server is reaped, so the slot goes.
    std.posix.kill(-@as(std.posix.pid_t, @intCast(pgid)), std.posix.SIG.KILL) catch {};
    child.kill(rt.io);
    forget(pgid);
    try testing.expectEqual(@as(usize, 0), trackedCount());

    // And a slot that somehow survived its server is refused rather than
    // signalled: the pid is a number now, and the kernel may hand it to
    // anyone. `kill(-pid)` on it would reach whatever group has that id.
    track(pgid);
    try testing.expect(awaitGroupGone(pgid, 200));
    try testing.expect(!detached_commands.mayBeSignalled(pgid));
    killTrackedGroups();
    try testing.expectEqual(@as(usize, 0), trackedCount());
}

test "bench-r22 fix-up: the stdio sweep never aims at this process or a child in its group" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    resetForTest();
    defer resetForTest();

    const me: i32 = switch (builtin.target.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
    try testing.expect(!detached_commands.mayBeSignalled(me));

    // A child spawned WITHOUT `pgid = 0` shares this process's group, so
    // `kill(-pid)` on it is either a no-op or a send into a stranger's group --
    // and a bare-pid fallback would simply kill it. Neither is this sweep's
    // business.
    var bystander = try std.process.spawn(rt.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer bystander.kill(rt.io);
    const bystander_pid: i32 = @intCast(bystander.id.?);
    try testing.expect(!detached_commands.leadsOwnGroup(bystander_pid));

    track(me);
    track(bystander_pid);
    killTrackedGroups();

    // The whole assertion is that both are still here.
    try testing.expect(detached_commands.pidAlive(me));
    try testing.expect(detached_commands.pidAlive(bystander_pid));
}
