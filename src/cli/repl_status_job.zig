//! The status line command, run off the input thread.
//!
//! The prompt used to run the configured `statusLine` command right before
//! it painted the frame for the key just typed, once a second. A status line
//! script is usually a few `git` calls and takes a moment, and every key that
//! came due for a refresh waited that long to show: with a 250 ms script,
//! one key a second reached the screen a quarter of a second late
//! (`bench/tui/latency.py` measures it). The command now runs on a thread of
//! its own; the prompt waits for a key or for the command, whichever comes
//! first, and repaints the status line when the command is done.

const std = @import("std");
const clock = @import("../core/clock.zig");
const status_line = @import("../core/status_line.zig");

pub const StatusLineJob = struct {
    allocator: std.mem.Allocator,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The command's output once `done`; null when it printed nothing,
    /// failed or timed out. Owned, handed over by `collect`.
    result: ?[]u8 = null,
    /// Copies of what the command is run with: the REPL's buffers change
    /// while the job runs.
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: std.mem.Allocator) StatusLineJob {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    /// Wait for a job still running and free what it holds.
    pub fn deinit(self: *StatusLineJob) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.result) |r| self.allocator.free(r);
        self.result = null;
        self.arena.deinit();
    }

    pub fn running(self: *const StatusLineJob) bool {
        return self.thread != null;
    }

    pub fn finished(self: *const StatusLineJob) bool {
        return self.thread != null and self.done.load(.acquire);
    }

    /// Start the command. False, with nothing started, when a run is still
    /// going or the thread cannot be made.
    pub fn start(
        self: *StatusLineJob,
        cfg: status_line.StatusLineConfig,
        cwd: []const u8,
        home_dir: []const u8,
        params: status_line.StatusLineInputParams,
        timeout_ms: u64,
    ) bool {
        if (self.thread != null) return false;
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const job: Job = .{
            .command = a.dupe(u8, cfg.command) catch return false,
            .padding = cfg.padding,
            .refresh_interval_s = cfg.refresh_interval_s,
            .cwd = a.dupe(u8, cwd) catch return false,
            .home_dir = a.dupe(u8, home_dir) catch return false,
            .params = .{
                .session_id = a.dupe(u8, params.session_id) catch return false,
                .transcript_path = a.dupe(u8, params.transcript_path) catch return false,
                .cwd = a.dupe(u8, params.cwd) catch return false,
                .model_id = a.dupe(u8, params.model_id) catch return false,
                .model_display_name = a.dupe(u8, params.model_display_name) catch return false,
                .current_dir = a.dupe(u8, params.current_dir) catch return false,
                .project_dir = a.dupe(u8, params.project_dir) catch return false,
                .version = a.dupe(u8, params.version) catch return false,
                .output_style_name = a.dupe(u8, params.output_style_name) catch return false,
            },
            .timeout_ms = timeout_ms,
        };
        self.done.store(false, .release);
        self.thread = std.Thread.spawn(.{}, work, .{ self, job }) catch return false;
        return true;
    }

    /// When the command has finished: join it and hand over its output
    /// (`.{ .output = null }` when it printed nothing). Null while it runs or
    /// when none was started.
    pub fn collect(self: *StatusLineJob) ?Collected {
        if (!self.finished()) return null;
        self.thread.?.join();
        self.thread = null;
        const out = self.result;
        self.result = null;
        return .{ .output = out };
    }

    pub const Collected = struct { output: ?[]u8 };

    const Job = struct {
        command: []u8,
        padding: ?i64,
        refresh_interval_s: ?i64,
        cwd: []const u8,
        home_dir: []const u8,
        params: status_line.StatusLineInputParams,
        timeout_ms: u64,
    };

    fn work(self: *StatusLineJob, job: Job) void {
        const cfg: status_line.StatusLineConfig = .{
            .command = job.command,
            .padding = job.padding,
            .refresh_interval_s = job.refresh_interval_s,
        };
        self.result = status_line.run(self.allocator, cfg, job.cwd, job.home_dir, job.params, job.timeout_ms) catch null;
        self.done.store(true, .release);
    }
};

/// Whether a key is waiting on stdin within `timeout_ms`.
pub fn stdinReadableWithin(timeout_ms: i32) bool {
    var fds = [1]std.posix.pollfd{.{
        .fd = std.Io.File.stdin().handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    return (std.posix.poll(&fds, timeout_ms) catch 1) != 0;
}

const testing = std.testing;

test "the status line command runs on its own thread and its output is collected once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("../core/test_helpers.zig");
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    var job = StatusLineJob.init(testing.allocator);
    defer job.deinit();
    var command = "sleep 0.2; printf 'on the status row\\n'".*;
    const cfg: status_line.StatusLineConfig = .{ .command = &command };
    try testing.expect(job.start(cfg, dir, dir, .{ .cwd = dir, .current_dir = dir, .project_dir = dir }, 5000));
    // One run at a time.
    try testing.expect(!job.start(cfg, dir, dir, .{ .cwd = dir, .current_dir = dir, .project_dir = dir }, 5000));
    // It is still running: starting it did not wait for it.
    try testing.expect(job.running());
    try testing.expect(job.collect() == null);

    var waited: usize = 0;
    while (!job.finished() and waited < 500) : (waited += 1) clock.sleepNanos(10 * std.time.ns_per_ms);
    const got = job.collect().?;
    defer if (got.output) |o| testing.allocator.free(o);
    try testing.expectEqualStrings("on the status row", got.output.?);
    try testing.expect(!job.running());
    try testing.expect(job.collect() == null);
}
