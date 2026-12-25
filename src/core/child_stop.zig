//! Stopping, and running, a child process that may not want to stop.
//!
//! `std.process.Child.kill` sends SIGTERM and then waits with no limit, and
//! `std.process.run` ends in the same call when its timeout expires. A child
//! that ignores SIGTERM therefore had the last word: a stdio MCP server like
//! that hung `/exit` for good, and a hook with `timeout: 2` held a turn for as
//! long as it liked.
//!
//! `stop` is SIGTERM, a short grace period, SIGKILL, for the child's whole
//! process group when it leads one. `run` is `std.process.run` with that as
//! its ending and a real deadline: the standard one takes a duration and
//! restarts it on every read, so a child that kept printing never timed out.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");
const detached_commands = @import("detached_commands.zig");
const stdio_servers = @import("stdio_servers.zig");

const Child = std.process.Child;
const is_windows = builtin.target.os.tag == .windows;

/// How long a child gets between SIGTERM and SIGKILL.
pub const grace_ns: u64 = 500 * std.time.ns_per_ms;

/// Stop `child`, reap it and close its pipes. `child.id` is null afterwards;
/// do not `wait` or `kill` it again. Also drops it from the `stdio_servers`
/// table, and only once it is reaped, so a signal arriving during the grace
/// period still finds it.
pub fn stop(child: *Child) void {
    const raw = child.id orelse return;
    if (is_windows) {
        child.kill(rt.io);
        return;
    }
    const pid: std.posix.pid_t = @intCast(raw);
    const group = detached_commands.mayBeSignalled(@intCast(pid));
    signal(pid, group, false, std.posix.SIG.TERM);

    const deadline = clock.monotonicNanos() + grace_ns;
    var pause: u64 = std.time.ns_per_ms;
    var reaped = false;
    while (true) {
        if (!reaped) reaped = reap(pid, std.posix.W.NOHANG) != null;
        if (reaped and !(group and groupHasMembers(pid))) break;
        if (clock.monotonicNanos() >= deadline) {
            signal(pid, group, reaped, std.posix.SIG.KILL);
            if (!reaped) _ = reap(pid, 0);
            break;
        }
        clock.sleepNanos(pause);
        pause = @min(pause * 2, 20 * std.time.ns_per_ms);
    }
    finish(child);
}

/// `std.process.run`, with `opts.timeout` counted once from the start and a
/// child that cannot outlive it. The child leads its own process group, so a
/// timeout takes whatever it started as well, and it is in the table the exit
/// and signal paths sweep.
pub fn run(gpa: std.mem.Allocator, opts: std.process.RunOptions) std.process.RunError!std.process.RunResult {
    if (is_windows) return std.process.run(gpa, rt.io, opts);
    const deadline = opts.timeout.toDeadline(rt.io);
    var child = try std.process.spawn(rt.io, .{
        .argv = opts.argv,
        .cwd = opts.cwd,
        .environ_map = opts.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    stdio_servers.track(child.id);
    defer stop(&child);

    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var readers: std.Io.File.MultiReader = undefined;
    readers.init(gpa, rt.io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer readers.deinit();
    const out = readers.reader(0);
    const err_out = readers.reader(1);
    while (readers.fill(opts.reserve_amount, deadline)) |_| {
        if (opts.stdout_limit.toInt()) |limit| if (out.buffered().len > limit) return error.StreamTooLong;
        if (opts.stderr_limit.toInt()) |limit| if (err_out.buffered().len > limit) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try readers.checkAnyError();

    // Both pipes are closed; the child may still be running.
    const pid: std.posix.pid_t = @intCast(child.id.?);
    var pause: u64 = 200 * std.time.ns_per_us;
    const term = while (true) {
        if (reap(pid, std.posix.W.NOHANG)) |t| break t;
        if (deadline.toDurationFromNow(rt.io)) |left| {
            if (left.raw.nanoseconds <= 0) return error.Timeout;
        }
        clock.sleepNanos(pause);
        pause = @min(pause * 2, 10 * std.time.ns_per_ms);
    };
    finish(&child);

    const stdout = try readers.toOwnedSlice(0);
    errdefer gpa.free(stdout);
    return .{ .stdout = stdout, .stderr = try readers.toOwnedSlice(1), .term = term };
}

/// The child is reaped: forget its pid and close what is left open.
fn finish(child: *Child) void {
    stdio_servers.forget(child.id);
    child.id = null;
    inline for (.{ "stdin", "stdout", "stderr" }) |name| {
        if (@field(child, name)) |f| f.close(rt.io);
        @field(child, name) = null;
    }
}

fn signal(pid: std.posix.pid_t, group: bool, reaped: bool, sig: std.posix.SIG) void {
    if (group) std.posix.kill(-pid, sig) catch {};
    if (!group and !reaped) std.posix.kill(pid, sig) catch {};
}

fn groupHasMembers(pgid: std.posix.pid_t) bool {
    std.posix.kill(-pgid, @fromBackingInt(@intCast(0))) catch return false;
    return true;
}

/// `waitpid`, or null while the child runs. A child somebody else reaped
/// counts as finished.
fn reap(pid: std.posix.pid_t, flags: u32) ?Child.Term {
    while (true) {
        var status: if (builtin.link_libc) c_int else u32 = 0;
        const rc = std.posix.system.waitpid(pid, &status, @intCast(flags));
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                const s: u32 = @bitCast(status);
                if (std.posix.W.IFEXITED(s)) return .{ .exited = std.posix.W.EXITSTATUS(s) };
                if (std.posix.W.IFSIGNALED(s)) return .{ .signal = std.posix.W.TERMSIG(s) };
                return .{ .unknown = s };
            },
            .INTR => continue,
            else => return .{ .unknown = 0 },
        }
    }
}

// --- Tests ------------------------------------------------------------

const testing = std.testing;

fn limitMs(ms: u64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .{ .nanoseconds = ms * std.time.ns_per_ms }, .clock = .awake } };
}

test "OPS-16: a child that ignores SIGTERM is stopped within the grace period" {
    if (is_windows) return error.SkipZigTest;
    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' TERM; echo up; while :; do sleep 1; done" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pid: std.posix.pid_t = @intCast(child.id.?);
    var b: [3]u8 = undefined;
    _ = try child.stdout.?.readStreaming(rt.io, &.{&b}); // the trap is set
    const start = clock.monotonicNanos();
    stop(&child);
    try testing.expect(clock.monotonicNanos() - start < 10 * std.time.ns_per_s);
    try testing.expect(child.id == null);
    try testing.expect(child.stdout == null);
    var tries: usize = 0;
    while (groupHasMembers(pid) and tries < 200) : (tries += 1) clock.sleepNanos(10 * std.time.ns_per_ms);
    try testing.expect(!groupHasMembers(pid));
}

test "run returns output and exit status like std.process.run" {
    if (is_windows) return error.SkipZigTest;
    const r = try run(testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "echo out; echo err >&2; exit 3" } });
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    try testing.expectEqualStrings("out\n", r.stdout);
    try testing.expectEqualStrings("err\n", r.stderr);
    try testing.expectEqual(@as(u8, 3), r.term.exited);
}

test "run's timeout binds a child that ignores SIGTERM, keeps printing, or closed its output" {
    if (is_windows) return error.SkipZigTest;
    for ([_][]const u8{
        "trap '' TERM; while :; do sleep 1; done",
        "while :; do echo tick; sleep 0.05; done",
        "exec >&- 2>&-; sleep 60",
    }) |script| {
        const start = clock.monotonicNanos();
        try testing.expectError(error.Timeout, run(testing.allocator, .{
            .argv = &.{ "/bin/sh", "-c", script },
            .timeout = limitMs(300),
        }));
        try testing.expect(clock.monotonicNanos() - start < 20 * std.time.ns_per_s);
    }
}
