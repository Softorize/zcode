//! Escalation for the process-exit paths: SIGTERM first, SIGKILL whatever is
//! still there once a short grace runs out.
//!
//! The SIGINT / SIGTERM / SIGHUP / SIGQUIT handler in `main.zig` and its
//! `atexit` sweep used to send SIGTERM and stop there. A tool command, async
//! hook or stdio (MCP / LSP) server that ignores SIGTERM and SIGHUP -- `trap ''
//! TERM HUP`, or a wrapper whose child does -- then survived a closed terminal
//! and kept running under pid 1. Worse, `stdio_servers.killTrackedGroups` and
//! `async_hook_registry.killTrackedGroups` empty their tables as they signal,
//! so nothing later could even find those groups to escalate.
//!
//! So the exit paths take a `snapshot` of every tracked process group BEFORE
//! the registries send SIGTERM, then call `escalate`: it polls the snapshot
//! for at most `grace_ns`, returns as soon as every group is empty, and sends
//! SIGKILL (resent a few times, for a member caught mid-fork) to any group
//! that still has members.
//!
//! Everything here is async-signal-safe: atomic loads in the registries,
//! `kill`, `getpid`, `getpgrp` and `nanosleep`. No allocation, no clock, no
//! `rt.io` -- the `atexit` sweep runs after `main` has returned.

const std = @import("std");
const builtin = @import("builtin");
const streaming_child = @import("streaming_child.zig");
const detached_commands = @import("detached_commands.zig");
const async_hook_registry = @import("async_hook_registry.zig");
const stdio_servers = @import("stdio_servers.zig");

/// Longest the exit path waits between SIGTERM and SIGKILL. The same grace
/// `detached_commands.stopAdopted` and `streaming_child` give a command.
pub const grace_ns: u64 = detached_commands.kill_grace_ns;
const poll_ns: u64 = 20 * std.time.ns_per_ms;
const kill_passes: usize = 5;
const kill_resend_ns: u64 = 4 * std.time.ns_per_ms;

/// Room for every slot of every registry: 1 active + `max_detached` from
/// `streaming_child`, and the adopted, async-hook and stdio-server tables.
pub const max_groups = 1 + streaming_child.max_detached + detached_commands.max_adopted +
    async_hook_registry.max_tracked_groups + stdio_servers.max_tracked;

pub const Snapshot = struct {
    pgids: [max_groups]i32 = @splat(0),
    len: usize = 0,

    /// Add a group, skipping duplicates, non-positive ids and this process's
    /// own pid and group (a `kill(-pgid)` on our own group would reach us).
    pub fn add(self: *Snapshot, pgid: i32) void {
        if (pgid <= 0 or isSelf(pgid)) return;
        for (self.pgids[0..self.len]) |existing| {
            if (existing == pgid) return;
        }
        if (self.len == self.pgids.len) return;
        self.pgids[self.len] = pgid;
        self.len += 1;
    }

    fn addAll(self: *Snapshot, ids: []const i32) void {
        for (ids) |id| self.add(id);
    }
};

/// Every process group the exit paths are about to signal. Take it BEFORE the
/// registries' SIGTERM sweeps: two of them clear their tables as they go.
pub fn snapshot() Snapshot {
    var snap: Snapshot = .{};
    if (builtin.target.os.tag == .windows) return snap;
    var buf: [max_groups]i32 = undefined;
    snap.addAll(buf[0..streaming_child.snapshotGroups(&buf)]);
    snap.addAll(buf[0..detached_commands.snapshotGroups(&buf)]);
    snap.addAll(buf[0..async_hook_registry.snapshotGroups(&buf)]);
    snap.addAll(buf[0..stdio_servers.snapshotGroups(&buf)]);
    return snap;
}

/// Wait up to `grace` for every group in `snap` to empty, then SIGKILL the
/// ones that have not. Returns how many groups had to be killed. Entries are
/// zeroed as their groups empty, so a group number is never aimed at once it
/// has been seen empty (a pid is not reissued while its group has members).
pub fn escalate(snap: *Snapshot, grace: u64) usize {
    if (builtin.target.os.tag == .windows) return 0;
    const ids = snap.pgids[0..snap.len];
    var waited: u64 = 0;
    while (true) {
        var any_alive = false;
        for (ids) |*pgid| {
            if (pgid.* == 0) continue;
            if (groupHasMembers(pgid.*)) any_alive = true else pgid.* = 0;
        }
        if (!any_alive) return 0;
        if (waited >= grace) break;
        sleepNs(poll_ns);
        waited += poll_ns;
    }

    var killed: usize = 0;
    var pass: usize = 0;
    while (pass < kill_passes) : (pass += 1) {
        if (pass > 0) sleepNs(kill_resend_ns);
        var any_alive = false;
        for (ids) |*pgid| {
            if (pgid.* == 0) continue;
            if (!groupHasMembers(pgid.*)) {
                pgid.* = 0;
                continue;
            }
            any_alive = true;
            if (pass == 0) killed += 1;
            std.posix.kill(-@as(std.posix.pid_t, @intCast(pgid.*)), std.posix.SIG.KILL) catch {};
        }
        if (!any_alive) break;
    }
    return killed;
}

fn groupHasMembers(pgid: i32) bool {
    if (pgid <= 0) return false;
    std.posix.kill(-@as(std.posix.pid_t, @intCast(pgid)), @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        // It exists; it is just not ours to signal. Nothing to escalate.
        error.PermissionDenied => return false,
        else => return false,
    };
    return true;
}

extern "c" fn getpgrp() std.c.pid_t;
extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;

fn isSelf(pgid: i32) bool {
    if (builtin.target.os.tag == .windows) return false;
    if (pgid == @as(i32, @intCast(std.c.getpid()))) return true;
    return pgid == @as(i32, @intCast(getpgrp()));
}

fn sleepNs(ns: u64) void {
    const req: std.c.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    _ = nanosleep(&req, null);
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const rt = @import("zcode_runtime");

test "escalate SIGKILLs a tracked group that ignores SIGTERM and SIGHUP" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    stdio_servers.resetForTest();
    defer stdio_servers.resetForTest();

    // A stdio-server stand-in that leads its own group (what the MCP and LSP
    // spawns ask for) and ignores TERM and HUP -- inherited by its `sleep`.
    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' TERM HUP; sleep 30 & wait" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pid: i32 = @intCast(child.id.?);
    var reaped = false;
    defer {
        std.posix.kill(-@as(std.posix.pid_t, pid), std.posix.SIG.KILL) catch {};
        if (!reaped) _ = child.wait(rt.io) catch {};
    }
    stdio_servers.track(child.id);
    // Let the shell install its trap and fork the sleep.
    _ = detached_commands.awaitGroupLeadership(pid, 100);
    sleepNs(150 * std.time.ns_per_ms);

    var snap = snapshot();
    try testing.expect(snap.len >= 1);

    // What the exit paths did before: SIGTERM and stop. The group survives
    // it, and the table no longer remembers it.
    stdio_servers.killTrackedGroups();
    try testing.expectEqual(@as(usize, 0), stdio_servers.trackedCount());
    sleepNs(100 * std.time.ns_per_ms);
    try testing.expect(groupHasMembers(pid));

    // The snapshot still does, and the escalation ends it within the bound.
    const started = std.Io.Timestamp.now(rt.io, .awake);
    const killed = escalate(&snap, 200 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 1), killed);
    _ = child.wait(rt.io) catch {};
    reaped = true;
    const elapsed: u64 = @intCast(started.durationTo(std.Io.Timestamp.now(rt.io, .awake)).toNanoseconds());
    try testing.expect(elapsed < 2 * std.time.ns_per_s);
    // Wait for the orphaned `sleep` to be reaped by init.
    var tries: usize = 0;
    while (groupHasMembers(pid) and tries < 100) : (tries += 1) sleepNs(10 * std.time.ns_per_ms);
    try testing.expect(!groupHasMembers(pid));
}

test "escalate returns at once when every group is already gone" {
    var snap: Snapshot = .{};
    // A pid far above any real one: no such group.
    snap.add(0x3fff_fff0);
    snap.add(0);
    snap.add(-5);
    try testing.expectEqual(@as(usize, 1), snap.len);
    try testing.expectEqual(@as(usize, 0), escalate(&snap, 10 * std.time.ns_per_s));
}

test "snapshot never includes this process or its own group" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var snap: Snapshot = .{};
    snap.add(@intCast(std.c.getpid()));
    snap.add(@intCast(getpgrp()));
    try testing.expectEqual(@as(usize, 0), snap.len);
}
