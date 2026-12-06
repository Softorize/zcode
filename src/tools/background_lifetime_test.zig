//! End-to-end: a sandboxed command that OUTLIVES the tool call that started
//! it still finishes its work.
//!
//! The unit tests next to each piece (`core/streaming_child.zig`,
//! `core/detached_commands.zig`, `tools/shell.zig`) each check one seam. These
//! two go through the whole stack a `Bash` call goes through -- the real
//! sandbox argv, the real spawn, the real registry, the real end-of-run wait
//! -- because the defect they cover lived in the JOIN between those pieces and
//! not in any one of them: the command was started correctly and the process
//! simply exited before it finished, so every unit test passed.
//!
//! Each test is a LOOP. The bug it guards against was a race won on an idle
//! machine and lost on a loaded two-core ubuntu-latest runner -- the same
//! commit passing and failing on consecutive CI runs -- so a single iteration
//! proves very little. Twenty of them, each with a handshake instead of a
//! sleep, turn "it usually works" into a measurement.
//!
//! The handshake is the point: the command waits for a release file that the
//! test creates only AFTER the starting call has returned, so "the command had
//! not finished when the call returned" is a fact about ordering rather than a
//! guess about timing, however slow or fast the machine is.
//!
//! Both run wherever a shell sandbox backend exists, which is both CI legs
//! (bwrap on ubuntu-latest, Seatbelt on macOS) and neither hermetic builder
//! that has neither. Linux is where the failures were observed; running it on
//! macOS as well is what let the fix be developed without a Linux box.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const shell = @import("shell.zig");
const task = @import("task.zig");
const detached_commands = @import("../core/detached_commands.zig");
const sandbox_mod = @import("../core/sandbox.zig");
const test_helpers = @import("../core/test_helpers.zig");

const testing = std.testing;

/// The profile a `Bash` call gets by default, and the only one with a
/// writable workspace -- which the markers below need.
const profile = "workspace-write";

/// How long the end-of-run wait is given. Generous: it is a FAILURE bound, not
/// a timing assumption, because the handshake means the command is already
/// released by the time we wait.
const wait_bound_ns: u64 = 60 * std.time.ns_per_s;

/// A command that writes `early.txt`, then blocks until `go.txt` appears, then
/// writes `late.txt`. `late.txt` is the proof: it cannot exist until the test
/// releases it, and it can only ever exist if the command outlived the call.
fn handshakeCommand(allocator: std.mem.Allocator, dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "sh -c 'echo early > {s}/early.txt; n=0; " ++
            "while [ ! -f {s}/go.txt ] && [ $n -lt 300 ]; do n=$((n+1)); sleep 0.05; done; " ++
            "echo late > {s}/late.txt'",
        .{ dir, dir, dir },
    );
}

fn fileExists(tmp: *std.testing.TmpDir, name: []const u8) bool {
    return if (tmp.dir.access(rt.io, name, .{})) |_| true else |_| false;
}

fn release(tmp: *std.testing.TmpDir) !void {
    const file = try tmp.dir.createFile(rt.io, "go.txt", .{ .truncate = true });
    file.close(rt.io);
}

/// The `pid=` line of `taskRun`'s report -- the same field
/// `tool_dispatch.renderManagedBackgroundShellStart` registers.
fn reportedPid(report: []const u8) !i64 {
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "pid=")) continue;
        return std.fmt.parseInt(i64, std.mem.trim(u8, line[4..], " \t\r\n"), 10);
    }
    return error.NoPidInReport;
}

test "a run_in_background command finishes after its call returns, 20 times running" {
    if (!sandbox_mod.hasShellSandboxBackend(profile)) return error.SkipZigTest;

    var iteration: usize = 0;
    while (iteration < 20) : (iteration += 1) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
        defer testing.allocator.free(dir);

        const command = try handshakeCommand(testing.allocator, dir);
        defer testing.allocator.free(command);

        // Exactly what `tool_dispatch.handleShell` does for
        // `run_in_background: true`: render the sandboxed command string, hand
        // it to the detached task launcher, and start accounting for the pid.
        const sandboxed = try shell.buildBackgroundCommandString(testing.allocator, dir, command, profile);
        defer testing.allocator.free(sandboxed);
        const report = try task.taskRun(
            testing.allocator,
            dir,
            null,
            "background lifetime probe",
            sandboxed,
            "background shell command",
            "shell",
            "normal",
            "",
        );
        defer testing.allocator.free(report);

        const pid = reportedPid(report) catch |err| {
            std.debug.print("iteration {d}: taskRun did not report a pid: {s}\n{s}\n", .{ iteration, @errorName(err), report });
            return err;
        };
        if (!detached_commands.adopt(pid)) {
            std.debug.print("iteration {d}: pid {d} was gone before it could be tracked; report:\n{s}\n", .{ iteration, pid, report });
            return error.BackgroundCommandDiedImmediately;
        }

        // The starting call has returned and the command is still blocked on
        // the handshake, so this is ordering and not a timing guess.
        try testing.expect(!fileExists(&tmp, "late.txt"));
        try testing.expectEqual(@as(u32, 1), detached_commands.pending().adopted);

        // Release it, then do what the end of a headless run does.
        try release(&tmp);
        if (!detached_commands.awaitAll(wait_bound_ns)) {
            std.debug.print("iteration {d}: the wait gave up on pid {d}\n", .{ iteration, pid });
            return error.BackgroundCommandNeverFinished;
        }

        // The whole point: once the run is allowed to exit, the work is done.
        if (!fileExists(&tmp, "late.txt")) {
            std.debug.print(
                "iteration {d}: the wait returned but the command's work never landed (early.txt {s})\n",
                .{ iteration, if (fileExists(&tmp, "early.txt")) "exists" else "missing" },
            );
            return error.BackgroundWorkLost;
        }
    }
}

test "a command moved to the background at its timeout finishes after its call returns" {
    if (!sandbox_mod.hasShellSandboxBackend(profile)) return error.SkipZigTest;

    // Eight rather than twenty: the shell tool floors a timeout at one second
    // (`effective_timeout_seconds`), so every iteration costs that second in
    // the foreground before the command is moved along. Eight is enough for a
    // race to show and keeps the suite's runtime honest.
    var iteration: usize = 0;
    while (iteration < 8) : (iteration += 1) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
        defer testing.allocator.free(dir);

        const command = try handshakeCommand(testing.allocator, dir);
        defer testing.allocator.free(command);

        const output = try shell.run(testing.allocator, dir, command, 1, profile);
        defer testing.allocator.free(output);

        // The documented contract the model is told about.
        if (std.mem.indexOf(u8, output, "[moved_to_background=true]") == null) {
            std.debug.print("iteration {d}: the command was not moved to the background:\n{s}\n", .{ iteration, output });
            return error.CommandWasNotMoved;
        }
        try testing.expect(!fileExists(&tmp, "late.txt"));
        try testing.expectEqual(@as(u32, 1), detached_commands.pending().moved);

        try release(&tmp);
        if (!detached_commands.awaitAll(wait_bound_ns)) {
            std.debug.print("iteration {d}: the wait gave up on the moved command\n", .{iteration});
            return error.MovedCommandNeverFinished;
        }
        if (!fileExists(&tmp, "late.txt")) {
            std.debug.print(
                "iteration {d}: the wait returned but the moved command's work never landed (early.txt {s})\n",
                .{ iteration, if (fileExists(&tmp, "early.txt")) "exists" else "missing" },
            );
            return error.MovedWorkLost;
        }
    }
}

test "the end-of-run wait covers both ways a command gets backgrounded" {
    // The original defect was not that either registry was wrong, it was that
    // the end-of-run wait asked only ONE of them. With a command of each kind
    // pending at once, the combined count is what a caller sees -- so a future
    // change that drops a kind fails here rather than on a CI coin flip.
    if (!sandbox_mod.hasShellSandboxBackend(profile)) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const command = try handshakeCommand(testing.allocator, dir);
    defer testing.allocator.free(command);

    // (1) the double-forked kind.
    const sandboxed = try shell.buildBackgroundCommandString(testing.allocator, dir, command, profile);
    defer testing.allocator.free(sandboxed);
    const report = try task.taskRun(
        testing.allocator,
        dir,
        null,
        "background lifetime probe",
        sandboxed,
        "background shell command",
        "shell",
        "normal",
        "",
    );
    defer testing.allocator.free(report);
    const pid = try reportedPid(report);
    try testing.expect(detached_commands.adopt(pid));

    // (2) the moved-at-its-timeout kind, in its own directory so the two
    // handshakes are independent.
    var moved_tmp = testing.tmpDir(.{});
    defer moved_tmp.cleanup();
    const moved_dir = try test_helpers.tmpDirCwd(testing.allocator, &moved_tmp);
    defer testing.allocator.free(moved_dir);
    const moved_command = try handshakeCommand(testing.allocator, moved_dir);
    defer testing.allocator.free(moved_command);
    const output = try shell.run(testing.allocator, moved_dir, moved_command, 1, profile);
    defer testing.allocator.free(output);
    try testing.expect(std.mem.indexOf(u8, output, "[moved_to_background=true]") != null);

    const pending = detached_commands.pending();
    try testing.expectEqual(@as(u32, 1), pending.adopted);
    try testing.expectEqual(@as(u32, 1), pending.moved);
    try testing.expectEqual(@as(u32, 2), pending.total());

    try release(&tmp);
    try release(&moved_tmp);
    try testing.expect(detached_commands.awaitAll(wait_bound_ns));
    try testing.expect(fileExists(&tmp, "late.txt"));
    try testing.expect(fileExists(&moved_tmp, "late.txt"));
}

// --- bench-r22: nothing zcode starts may outlive the session --------------
//
// The two tests above prove a background command is still ALIVE when the call
// that started it returns, which is the documented behaviour. These two prove
// the other half of the contract, which had no test at all: when the session
// ends, the command and everything it forked are GONE.
//
// What was observed on macOS before the fix: an orphaned
// `/bin/sh <workspace>/.zcode/state/task-runs/2.sh` and its
// `until [ -f build.out ]; do sleep 2; done` child, reparented to pid 1, still
// spinning 18h40m after their zcode had exited -- in a sandbox directory that
// no longer existed. Reproduced on this branch three ways before the fix: a
// `--print` run whose exit wait ran out, a SIGTERM to zcode, and a SIGHUP.
//
// These go through the real `Bash(run_in_background: true)` path -- the real
// sandbox argv, the real `setsid`/`set -m` launcher, the real registry -- and
// assert by PROCESS GROUP. That is deliberate: `spawnDetachedScript` makes the
// launched job its own group leader so the reported pid is also the pgid, and
// the orphan was the GRANDCHILD. A test that only checked the wrapper's pid
// would have passed throughout.
//
// The group leadership itself gets a test of its own below, because all three
// sweeps are built on it and it is the half that was platform-dependent: when
// `set -m` was the only mechanism, `leadsOwnGroup` was true on macOS and false
// under dash with no controlling terminal, so every sweep here passed on one
// CI leg and left the whole tree running on the other.

/// `kill(-pgid, 0)`: is anything at all left in this process group?
fn taskGroupAlive(pid: i64) bool {
    if (pid <= 0) return false;
    const pgid: std.posix.pid_t = @intCast(pid);
    std.posix.kill(-pgid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return true;
}

fn awaitTaskGroupGone(pid: i64, tries: usize) bool {
    var n: usize = 0;
    while (n < tries) : (n += 1) {
        if (!taskGroupAlive(pid)) return true;
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    return !taskGroupAlive(pid);
}

/// A command with a grandchild that never exits on its own: the wrapper shell
/// runs an inner `sh` that spins. Stopping only the wrapper leaves the spinner,
/// which is exactly the orphan's shape.
fn neverEndingCommand(allocator: std.mem.Allocator, dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "sh -c 'echo started > {s}/started.txt; sh -c \"while :; do sleep 0.2; done\"'",
        .{dir},
    );
}

/// Start a real `run_in_background` command the way `tool_dispatch.handleShell`
/// does, and register it the way `renderManagedBackgroundShellStart` does.
/// Returns the pid, which is also its process-group id.
fn startNeverEndingBackgroundTask(tmp: *std.testing.TmpDir, dir: []const u8) !i64 {
    const command = try neverEndingCommand(testing.allocator, dir);
    defer testing.allocator.free(command);

    const sandboxed = try shell.buildBackgroundCommandString(testing.allocator, dir, command, profile);
    defer testing.allocator.free(sandboxed);
    const report = try task.taskRun(
        testing.allocator,
        dir,
        null,
        "orphan probe",
        sandboxed,
        "background shell command",
        "shell",
        "normal",
        "",
    );
    defer testing.allocator.free(report);

    const pid = try reportedPid(report);
    if (!detached_commands.adopt(pid)) return error.BackgroundCommandDiedImmediately;

    // Wait until the command has really started, so "gone afterwards" is a
    // statement about a process that existed rather than one that never did.
    var n: usize = 0;
    while (n < 300 and !fileExists(tmp, "started.txt")) : (n += 1) {
        clock.sleepNanos(20 * std.time.ns_per_ms);
    }
    if (!fileExists(tmp, "started.txt")) return error.BackgroundCommandNeverStarted;
    return pid;
}

test "bench-r22: a run_in_background command leads a process group of its own" {
    if (!sandbox_mod.hasShellSandboxBackend(profile)) return error.SkipZigTest;
    detached_commands.resetForTest();
    defer detached_commands.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const pid = try startNeverEndingBackgroundTask(&tmp, dir);
    defer std.posix.kill(-@as(std.posix.pid_t, @intCast(pid)), std.posix.SIG.KILL) catch {};

    // THE invariant every sweep in `core/detached_commands.zig` is built on,
    // asserted directly rather than inferred from a sweep that worked. All
    // three sweeps refuse to signal a pid that fails this -- correctly, since a
    // non-leader pid is a pid that may have been reused -- so when it is false
    // the orphan sweep is a silent no-op and the command runs forever.
    //
    // It was false on Linux. `set -m` only groups a background job in a shell
    // that could take a controlling terminal, so under dash in a `--print` run
    // or a CI job the wrapper stayed in the launcher's group; bash on macOS
    // grouped it anyway. `spawnDetachedScript` now reaches the wrapper through
    // `setsid` where there is one, which groups it with no terminal and
    // without changing the pid that `$!` reported.
    try testing.expect(detached_commands.leadsOwnGroup(@intCast(pid)));
    try testing.expect(detached_commands.mayBeSignalled(@intCast(pid)));

    // And the group really is the whole tree, not just the wrapper: the
    // grandchild spinner is what the sweeps have to reach.
    try testing.expect(taskGroupAlive(pid));
}

test "bench-r22: the end-of-run exit path leaves no background command behind" {
    if (!sandbox_mod.hasShellSandboxBackend(profile)) return error.SkipZigTest;
    detached_commands.resetForTest();
    defer detached_commands.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const pid = try startNeverEndingBackgroundTask(&tmp, dir);
    errdefer std.posix.kill(-@as(std.posix.pid_t, @intCast(pid)), std.posix.SIG.KILL) catch {};
    try testing.expect(taskGroupAlive(pid));
    try testing.expectEqual(@as(u32, 1), detached_commands.pending().adopted);

    // The documented background time limit, compressed so the test can spend
    // it. The command cannot finish, so the bound is certain to run out --
    // which is the case that used to leave the whole group running forever.
    detached_commands.awaitBeforeExitWithBounds(.{
        .moved_ns = 50 * std.time.ns_per_ms,
        .adopted_ns = 200 * std.time.ns_per_ms,
    });

    if (!awaitTaskGroupGone(pid, 200)) {
        std.debug.print("pid/pgid {d} survived the end-of-run exit path\n", .{pid});
        return error.BackgroundCommandOrphaned;
    }
    try testing.expectEqual(@as(u32, 0), detached_commands.pending().adopted);
}

test "bench-r22: the session-end sweep leaves no background command behind" {
    if (!sandbox_mod.hasShellSandboxBackend(profile)) return error.SkipZigTest;
    detached_commands.resetForTest();
    defer detached_commands.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const pid = try startNeverEndingBackgroundTask(&tmp, dir);
    errdefer std.posix.kill(-@as(std.posix.pid_t, @intCast(pid)), std.posix.SIG.KILL) catch {};
    try testing.expect(taskGroupAlive(pid));

    // `stopAllBackgroundWork` is what an interactive session's `defer` runs and
    // what the `atexit` sweep in `main.zig` runs -- i.e. every exit route that
    // is not a signal. One call has to cover both kinds of backgrounded
    // command, because a caller that had to remember two is how one of them
    // came to be forgotten.
    try testing.expectEqual(@as(u32, 1), detached_commands.stopAllBackgroundWork());

    if (!awaitTaskGroupGone(pid, 200)) {
        std.debug.print("pid/pgid {d} survived the session-end sweep\n", .{pid});
        return error.BackgroundCommandOrphaned;
    }
}

test "bench-r22: the signal-handler sweep leaves no background command behind" {
    if (!sandbox_mod.hasShellSandboxBackend(profile)) return error.SkipZigTest;
    detached_commands.resetForTest();
    defer detached_commands.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const pid = try startNeverEndingBackgroundTask(&tmp, dir);
    errdefer std.posix.kill(-@as(std.posix.pid_t, @intCast(pid)), std.posix.SIG.KILL) catch {};
    try testing.expect(taskGroupAlive(pid));

    // Exactly what `main.zig`'s SIGINT / SIGTERM / SIGHUP / SIGQUIT handler
    // calls, and all it can call: atomic loads plus `kill`, no allocation and
    // no waiting. A `run_in_background` command is not our child and not in our
    // process group, so this registry is the only handle the handler has -- and
    // without it a SIGTERM to zcode left the whole group running.
    detached_commands.killAdoptedGroups();

    if (!awaitTaskGroupGone(pid, 200)) {
        std.debug.print("pid/pgid {d} survived the signal-handler sweep\n", .{pid});
        return error.BackgroundCommandOrphaned;
    }
}
