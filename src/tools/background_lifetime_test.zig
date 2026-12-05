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
