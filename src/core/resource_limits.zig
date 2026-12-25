//! Resource limits for zcode and the tool commands it spawns.
//!
//! Two halves, and only two:
//!
//!   * `applyParentLimits`, called once from `main`: core dumps off
//!     (RLIMIT_CORE = 0) and the open-file soft limit raised to at least 4096,
//!     never lowered. Every child inherits both.
//!   * `ToolLimits`: caps on CPU seconds, memory, process count and open files
//!     for the commands the model runs -- every `Bash` call, foreground or
//!     `run_in_background`, and every `Monitor` command, since all of them are
//!     built by `tools/shell.zig`'s `buildExecutionPlan`. Set from the
//!     `config.toml` keys `tool_limit_cpu_seconds`, `tool_limit_memory_mb`,
//!     `tool_limit_processes` and `tool_limit_open_files`, each lockable by
//!     managed config. ALL OFF BY DEFAULT (0).
//!
//! WHY OPT-IN. Each cap breaks ordinary work on some developer machine at any
//! value low enough to matter:
//!
//!   * RLIMIT_NPROC counts every process the USER owns, not the command's
//!     tree, so a desktop that already runs hundreds (browser, IDE, daemons)
//!     fails a `make -j` at a value a fork bomb would notice.
//!   * RLIMIT_AS (address space) breaks Go, the JVM, V8 and every JIT, which
//!     reserve far more address space than they ever touch; the memory cap is
//!     RLIMIT_DATA instead, which Linux counts as memory actually made
//!     writable. macOS refuses to set either (EINVAL), so there the memory key
//!     cannot be enforced at all.
//!   * RLIMIT_CPU is per process and cumulative, so a Gradle or Bazel daemon
//!     started from a Bash call and kept for the day reaches any cap a runaway
//!     loop would.
//!   * a low RLIMIT_NOFILE breaks file watchers and package managers.
//!
//! What bounds a command by default is its wall-clock timeout and the
//! process-group kill that ends its whole tree (`core/streaming_child.zig`).
//!
//! HOW. `std.process.spawn` has no hook between fork and exec, and on macOS a
//! parent cannot change another process's limits after the fact. So the caps
//! travel as `ulimit` lines at the head of the command line zcode hands
//! `/bin/sh`, inside the OS sandbox when one is on: the shell sets them on
//! itself and every process it starts inherits them. Hard and soft limit
//! together, so the command cannot raise them back.
//!
//! FAIL CLOSED. A configured cap the shell cannot apply -- the memory cap on
//! macOS, a shell with no flag for it -- stops the command before it runs,
//! with a line naming the key and what to do. A limit that is already at or
//! below the configured value counts as applied.

const std = @import("std");
const builtin = @import("builtin");

/// Set once from `main` at startup; inherited by every child.
///
/// RLIMIT_CORE = 0: a core from a tool that crashed mid-call to an LLM
/// provider can leak API keys, prompt content or session secrets to disk.
///
/// RLIMIT_NOFILE: the soft limit is RAISED to at least 4096 (within the hard
/// limit), never lowered. This is not a cap -- it is room for zcode's own
/// sockets and pipes, and for the build tools its children run.
///
/// Nothing else is set here, deliberately: see the module header for why
/// RLIMIT_AS / DATA, RLIMIT_CPU and RLIMIT_NPROC are opt-in `ToolLimits`
/// rather than process-wide caps. Failures are swallowed: a host with tight
/// limits already (a systemd unit, a container) keeps them.
pub fn applyParentLimits() void {
    if (builtin.os.tag == .windows) return;
    setBoundedSoft(std.posix.rlimit_resource.NOFILE, 4096) catch {};
    setOne(std.posix.rlimit_resource.CORE, 0) catch {};
}

fn setBoundedSoft(resource: std.posix.rlimit_resource, target: u64) !void {
    const cur = try std.posix.getrlimit(resource);
    // Never raise above the existing hard cap (would EPERM) and never lower
    // below the existing soft cap (would shrink an operating envelope already
    // in active use).
    const desired = @max(cur.cur, target);
    const new_soft = @min(desired, cur.max);
    if (new_soft == cur.cur) return;
    try std.posix.setrlimit(resource, .{ .cur = new_soft, .max = cur.max });
}

fn setOne(resource: std.posix.rlimit_resource, value: u64) !void {
    try std.posix.setrlimit(resource, .{ .cur = value, .max = value });
}

/// The opt-in caps for model-run commands. 0 means "no cap" for each.
pub const ToolLimits = struct {
    /// RLIMIT_CPU, per process.
    cpu_seconds: u64 = 0,
    /// RLIMIT_DATA, per process, in MiB. Linux only: macOS refuses it, and a
    /// command under a configured memory cap is then not run.
    memory_mb: u64 = 0,
    /// RLIMIT_NPROC. Counts every process the user owns.
    processes: u64 = 0,
    /// RLIMIT_NOFILE, per process.
    open_files: u64 = 0,

    pub fn any(self: ToolLimits) bool {
        return self.cpu_seconds != 0 or self.memory_mb != 0 or self.processes != 0 or self.open_files != 0;
    }
};

// The caps in force, set from the loaded config by `tools/tool_dispatch.zig`
// on every call that carries one. Atomics because a background agent's runtime
// dispatches from its own thread; every runtime reads the same config, so the
// values agree and the last writer is as good as the first.
var installed_cpu_seconds = std.atomic.Value(u64).init(0);
var installed_memory_mb = std.atomic.Value(u64).init(0);
var installed_processes = std.atomic.Value(u64).init(0);
var installed_open_files = std.atomic.Value(u64).init(0);

pub fn installToolLimits(limits: ToolLimits) void {
    installed_cpu_seconds.store(limits.cpu_seconds, .release);
    installed_memory_mb.store(limits.memory_mb, .release);
    installed_processes.store(limits.processes, .release);
    installed_open_files.store(limits.open_files, .release);
}

pub fn toolLimits() ToolLimits {
    return .{
        .cpu_seconds = installed_cpu_seconds.load(.acquire),
        .memory_mb = installed_memory_mb.load(.acquire),
        .processes = installed_processes.load(.acquire),
        .open_files = installed_open_files.load(.acquire),
    };
}

/// `command` with the `ulimit` prologue for `limits` in front of it, or a
/// plain copy when no cap is set. Caller owns the result.
///
/// The prologue is POSIX `sh` (bash, dash and busybox ash all run it). Each
/// cap is set hard and soft at once; `__zcode_rlimit` treats "already at or
/// below the value" as success, because lowering past an existing hard limit
/// is not possible and not needed. The process cap is `-u` in bash and `-p`
/// in dash, so the flag is picked by asking the shell which one it knows.
pub fn prefixCommand(allocator: std.mem.Allocator, command: []const u8, limits: ToolLimits) ![]u8 {
    if (!limits.any()) return allocator.dupe(u8, command);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(
        "__zcode_rlimit() { ulimit \"$1\" \"$2\" 2>/dev/null && return 0; " ++
            "__zcode_cur=$(ulimit \"$1\" 2>/dev/null) || return 1; " ++
            "[ \"$__zcode_cur\" != unlimited ] && [ \"$__zcode_cur\" -le \"$2\" ]; }\n",
    );
    if (limits.cpu_seconds != 0) try writeCap(w, "-t", limits.cpu_seconds, "tool_limit_cpu_seconds", limits.cpu_seconds);
    if (limits.memory_mb != 0) try writeCap(w, "-d", limits.memory_mb *| 1024, "tool_limit_memory_mb", limits.memory_mb);
    if (limits.open_files != 0) try writeCap(w, "-n", limits.open_files, "tool_limit_open_files", limits.open_files);
    if (limits.processes != 0) {
        try w.writeAll("if ulimit -u >/dev/null 2>&1; then __zcode_pflag=-u; else __zcode_pflag=-p; fi\n");
        try writeCap(w, "$__zcode_pflag", limits.processes, "tool_limit_processes", limits.processes);
    }
    try w.writeAll("unset -f __zcode_rlimit; unset __zcode_cur __zcode_pflag\n");
    try w.writeAll(command);
    return out.toOwnedSlice();
}

fn writeCap(w: *std.Io.Writer, flag: []const u8, value: u64, key: []const u8, configured: u64) !void {
    try w.print(
        "__zcode_rlimit {s} {d} || {{ echo 'zcode: {s} = {d} could not be applied on this system, so the command was not run. Remove the key from config.toml on this machine, or raise the hard limit it is above.' >&2; exit 126; }}\n",
        .{ flag, value, key, configured },
    );
}

// --- Tests ------------------------------------------------------------

const testing = std.testing;
const rt = @import("zcode_runtime");

// applyParentLimits is intentionally NOT exercised in the unit test
// suite: calling it in-process would change NOFILE/CORE for the rest of
// the test process. It is two setrlimit calls; behavior is verified via
// direct `getrlimit` checks on a freshly launched zcode.

test "no configured cap leaves the command exactly as it was" {
    const out = try prefixCommand(testing.allocator, "echo hi", .{});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("echo hi", out);
}

fn runSh(script: []const u8) !std.process.RunResult {
    return std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "/bin/sh", "-c", script } });
}

test "exec-04: the prologue sets each cap hard and soft, and the command cannot raise it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const script = try prefixCommand(
        testing.allocator,
        "echo cpu=$(ulimit -t) hard=$(ulimit -H -t) nofile=$(ulimit -n); " ++
            "ulimit -t 9999 2>/dev/null && echo RAISED; echo done",
        .{ .cpu_seconds = 123, .open_files = 321 },
    );
    defer testing.allocator.free(script);
    const r = try runSh(script);
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "cpu=123 hard=123 nofile=321") != null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "RAISED") == null);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "done") != null);
}

test "exec-04: the process cap uses whichever flag this shell knows" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const script = try prefixCommand(testing.allocator, "echo ok", .{ .processes = 3000 });
    defer testing.allocator.free(script);
    const r = try runSh(script);
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    // Applied, or already lower (macOS clamps to kern.maxprocperuid): either
    // way the command runs.
    try testing.expect(std.mem.indexOf(u8, r.stdout, "ok") != null);
}

test "exec-04: a cap this system cannot apply stops the command and says which key" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    // macOS refuses RLIMIT_DATA outright, so a configured memory cap cannot
    // hold there, and the command must not run as if it did.
    const script = try prefixCommand(testing.allocator, "echo RAN", .{ .memory_mb = 4096 });
    defer testing.allocator.free(script);
    const r = try runSh(script);
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "RAN") == null);
    try testing.expect(std.mem.indexOf(u8, r.stderr, "tool_limit_memory_mb = 4096") != null);
    try testing.expectEqual(@as(u8, 126), r.term.exited);
}

test "exec-04: the memory cap is RLIMIT_DATA on Linux" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const script = try prefixCommand(testing.allocator, "echo data=$(ulimit -d)", .{ .memory_mb = 4096 });
    defer testing.allocator.free(script);
    const r = try runSh(script);
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "data=4194304") != null);
}
