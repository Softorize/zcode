//! The one way zcode changes a state file that other zcode processes may be
//! changing at the same time: lock, re-read, modify, write a temp file, fsync,
//! rename, fsync the directory.
//!
//! Before this, every store did "read, change in memory, write tmp, rename"
//! on its own and none of them locked. Two processes that read the same old
//! copy each wrote their own new copy, and the second rename silently threw
//! the first one's change away while both commands reported success:
//! 10 concurrent `zcode mcp add` runs left 1 to 10 servers registered, 16
//! concurrent `zcode trust allow` runs left 1 to 15 trusted roots.
//!
//! The rules every caller gets from `update`:
//!
//!  * **Serialised.** An exclusive advisory lock on `<file>.lock` (for a file
//!    outside zcode's home, a lock under `<zcode home>/locks/`; flock on
//!    POSIX, LockFileEx on Windows) is held from before the read until after
//!    the rename. The kernel drops it when the holder exits, however it
//!    exits, so a crashed zcode never leaves the file locked. The lock file
//!    itself is left in place: deleting it would let a waiter lock a file
//!    nobody else can see.
//!  * **Bounded wait.** A lock still held after `Options.lock_wait_ns` fails
//!    with `error.StateFileLocked` and one stderr line naming the file.
//!  * **Re-read under the lock.** `modify` sees the current contents, never a
//!    copy read before the lock was taken.
//!  * **Atomic and durable.** A private temp name (pid + random, created
//!    exclusively) in the same directory, fsync, rename, then fsync of the
//!    directory so the rename itself survives a power cut.
//!  * **Links and modes kept.** With `.symlink = .follow` (the default) a
//!    symlinked file is updated where it really lives, so a dotfiles link
//!    stays a link. An existing file keeps its permission bits; a new one is
//!    created with `Options.create_mode`.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("zcode_runtime");
const clock = @import("clock.zig");
const rng = @import("rng.zig");
const std_io = @import("std_io.zig");
const display_safe = @import("display_safe.zig");
const paths = @import("paths.zig");

pub const Options = struct {
    /// Permission bits for a file this call creates. An existing file keeps
    /// the bits it has.
    create_mode: u16 = 0o600,
    /// Largest current contents `update` will read.
    max_bytes: usize = 16 * 1024 * 1024,
    /// How long to wait for another process to finish its update.
    lock_wait_ns: u64 = 10 * std.time.ns_per_s,
    /// `.follow`: write through a symlink to the file it names, leaving the
    /// link in place. `.replace`: treat a symlink at `path` as absent and
    /// replace the link itself with a regular file (for stores that refuse to
    /// be redirected, such as the trust store).
    symlink: enum { follow, replace } = .follow,
};

/// `modify` hands back what the file should now hold (allocated with the
/// allocator it was given; `update` frees it), or null to leave it untouched.
/// `current` is null when the file does not exist yet.
pub fn update(
    allocator: std.mem.Allocator,
    path: []const u8,
    options: Options,
    context: anytype,
    comptime modify: fn (@TypeOf(context), std.mem.Allocator, ?[]const u8) anyerror!?[]u8,
) !void {
    const target = try resolveTarget(allocator, path, options.symlink);
    defer allocator.free(target);
    if (std.fs.path.dirname(target)) |parent| try std.Io.Dir.cwd().createDirPath(rt.io, parent);

    var held = try Lock.acquire(allocator, target, options.lock_wait_ns);
    defer held.release();

    const current: ?[]u8 = readCurrent(allocator, target, options) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (current) |c| allocator.free(c);

    const next = (try modify(context, allocator, current)) orelse return;
    defer allocator.free(next);

    const mode = existingMode(target) orelse options.create_mode;
    try replaceContents(allocator, target, next, mode);
}

/// Replace the whole file with `bytes`, under the same lock, link and mode
/// rules as `update`, for a writer that does not need to read it first.
pub fn write(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, options: Options) !void {
    const Ctx = struct {
        bytes: []const u8,
        fn modify(self: @This(), a: std.mem.Allocator, _: ?[]const u8) anyerror!?[]u8 {
            return try a.dupe(u8, self.bytes);
        }
    };
    try update(allocator, path, options, Ctx{ .bytes = bytes }, Ctx.modify);
}

/// Append `bytes` (one write, `O_APPEND`) under the same lock `update`
/// takes, for a log that is mostly appended to but sometimes rewritten (the
/// prompt history). Without the lock, an append landing between a rewrite's
/// read and its rename was silently dropped.
pub fn append(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, options: Options) !void {
    const target = try resolveTarget(allocator, path, options.symlink);
    defer allocator.free(target);
    if (std.fs.path.dirname(target)) |parent| try std.Io.Dir.cwd().createDirPath(rt.io, parent);

    var held = try Lock.acquire(allocator, target, options.lock_wait_ns);
    defer held.release();

    const file = try std_io.openAppend(target, options.create_mode);
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, bytes);
}

fn readCurrent(allocator: std.mem.Allocator, target: []const u8, options: Options) ![]u8 {
    if (options.symlink == .replace and isSymlink(target)) return error.FileNotFound;
    return std.Io.Dir.cwd().readFileAlloc(rt.io, target, allocator, .limited(options.max_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.StateFileTooLarge,
        else => return err,
    };
}

/// The file `update` should rewrite. `.follow` walks a chain of symlinks (at
/// most 16) to the final name, resolving relative link targets against the
/// link's directory; the target need not exist yet. Caller owns the result.
fn resolveTarget(allocator: std.mem.Allocator, path: []const u8, mode: @FieldType(Options, "symlink")) ![]u8 {
    var current = try allocator.dupe(u8, path);
    errdefer allocator.free(current);
    if (mode == .replace) return current;
    var hops: usize = 0;
    while (hops < 16) : (hops += 1) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.Io.Dir.cwd().readLink(rt.io, current, &buf) catch return current;
        const link = buf[0..n];
        const next = if (std.fs.path.isAbsolute(link))
            try allocator.dupe(u8, link)
        else
            try std.fs.path.join(allocator, &.{ std.fs.path.dirname(current) orelse ".", link });
        allocator.free(current);
        current = next;
    }
    return error.SymLinkLoop;
}

fn isSymlink(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.Io.Dir.cwd().readLink(rt.io, path, &buf) catch return false;
    return true;
}

fn existingMode(target: []const u8) ?u16 {
    if (builtin.os.tag == .windows) return null;
    const st = std.Io.Dir.cwd().statFile(rt.io, target, .{}) catch return null;
    return @intCast(st.permissions.toMode() & 0o7777);
}

/// Write `bytes` to a fresh, exclusively created sibling temp file, fsync it,
/// rename it over `target` and fsync the directory.
fn replaceContents(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8, mode: u16) !void {
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}.{x}", .{ target, currentPid(), rng.int(u64) });
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};
    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{
            .exclusive = true,
            .permissions = std.Io.File.Permissions.fromMode(mode),
        });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        // The umask applies at create; put the intended bits on explicitly.
        if (builtin.os.tag != .windows) file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(mode)) catch {};
        try file.sync(rt.io);
    }
    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
    syncParentDir(target);
}

/// Make the rename durable. Best-effort: some filesystems refuse an fsync on
/// a directory, and the rename has already happened either way.
fn syncParentDir(target: []const u8) void {
    if (builtin.os.tag == .windows) return;
    const parent = std.fs.path.dirname(target) orelse return;
    var dir = std.Io.Dir.openDirAbsolute(rt.io, parent, .{}) catch return;
    defer dir.close(rt.io);
    _ = std.c.fsync(dir.handle);
}

fn currentPid() i64 {
    if (builtin.os.tag == .windows) return 0;
    return std.c.getpid();
}

/// The lock `update` takes, for a store whose read-modify-write does not fit
/// one `modify` callback. Hold it from before the read until after the rename.
/// Not re-entrant: a second `acquire` of the same path in one process waits
/// for the first like any other process would.
pub const Lock = struct {
    file: std.Io.File,

    /// Lock `path` with the default wait, creating its directory first. A
    /// symlinked file is locked by the name it points to, as `update` does,
    /// so a holder and an updater of one file agree on the lock.
    pub fn hold(allocator: std.mem.Allocator, path: []const u8) !Lock {
        const target = try resolveTarget(allocator, path, .follow);
        defer allocator.free(target);
        if (std.fs.path.dirname(target)) |parent| try std.Io.Dir.cwd().createDirPath(rt.io, parent);
        return acquire(allocator, target, default_lock_wait_ns);
    }

    fn acquire(allocator: std.mem.Allocator, target: []const u8, wait_ns: u64) !Lock {
        const lock_path = try lockPathFor(allocator, target);
        defer allocator.free(lock_path);
        const file = try std.Io.Dir.cwd().createFile(rt.io, lock_path, .{
            .truncate = false,
            .read = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        errdefer file.close(rt.io);
        try lockFile(file, target, wait_ns);
        return .{ .file = file };
    }

    pub fn release(self: *Lock) void {
        self.file.unlock(rt.io);
        self.file.close(rt.io);
    }
};

/// How long any zcode process waits for another one's lock.
pub const default_lock_wait_ns: u64 = (Options{}).lock_wait_ns;

/// Take the exclusive lock on an already open lock file, waiting at most
/// `wait_ns`. `what` names the locked thing in the message. A filesystem that
/// cannot lock at all reports its own error.
pub fn lockFile(file: std.Io.File, what: []const u8, wait_ns: u64) !void {
    const deadline = clock.nowNanos() +| @as(i128, wait_ns);
    var pause_ns: u64 = 2 * std.time.ns_per_ms;
    while (true) {
        if (try file.tryLock(rt.io, .exclusive)) return;
        if (clock.nowNanos() >= deadline) {
            std_io.stderrWriter().print(
                "zcode: {f} is being updated by another zcode process and stayed locked for {d}s; nothing was changed. Try again, or check for a stuck zcode process.\n",
                .{ display_safe.text(what), wait_ns / std.time.ns_per_s },
            ) catch {};
            return error.StateFileLocked;
        }
        clock.sleepNanos(pause_ns);
        pause_ns = @min(pause_ns * 2, 50 * std.time.ns_per_ms);
    }
}

/// `<file>.lock` for a file in zcode's own home. Any other file (a project's
/// `.claude/settings.local.json`, say) is locked through
/// `<zcode home>/locks/<hash of its real path>.lock`: a lock file beside it
/// would turn up as an untracked file in the user's repository.
fn lockPathFor(allocator: std.mem.Allocator, target: []const u8) ![]u8 {
    var resolved = paths.resolve(allocator) catch return std.fmt.allocPrint(allocator, "{s}.lock", .{target});
    defer resolved.deinit(allocator);
    const home = resolved.zcode_home;
    if (home.len == 0 or (std.mem.startsWith(u8, target, home) and target.len > home.len and target[home.len] == '/'))
        return std.fmt.allocPrint(allocator, "{s}.lock", .{target});

    // Two spellings of one directory must agree on the lock.
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fs.path.dirname(target) orelse ".";
    const real_dir = if (std.Io.Dir.cwd().realPathFile(rt.io, dir, &dir_buf)) |n| dir_buf[0..n] else |_| dir;
    hasher.update(real_dir);
    hasher.update("/");
    hasher.update(std.fs.path.basename(target));
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);
    const locks_dir = try std.fs.path.join(allocator, &.{ home, "locks" });
    defer allocator.free(locks_dir);
    try paths.ensureDir(locks_dir);
    return std.fmt.allocPrint(allocator, "{s}/{s}.lock", .{ locks_dir, &hex });
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

/// Append `line` to the file (one entry per line).
const AppendLine = struct {
    line: []const u8,
    fn modify(self: @This(), a: std.mem.Allocator, current: ?[]const u8) anyerror!?[]u8 {
        const old = current orelse "";
        // Widen the race window: without the lock, another writer reads the
        // same old contents meanwhile and one of the two updates is lost.
        clock.sleepNanos(2 * std.time.ns_per_ms);
        return try std.mem.concat(a, u8, &.{ old, self.line, "\n" });
    }
};

fn appendWorker(path: []const u8, idx: usize, failures: *std.atomic.Value(u32)) void {
    var name_buf: [32]u8 = undefined;
    const line = std.fmt.bufPrint(&name_buf, "srv{d}", .{idx}) catch unreachable;
    update(std.heap.smp_allocator, path, .{}, AppendLine{ .line = line }, AppendLine.modify) catch {
        _ = failures.fetchAdd(1, .acq_rel);
    };
}

test "update: concurrent read-modify-write never loses an entry" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "mcp", "servers.json" });
    defer testing.allocator.free(path);

    const n = 16;
    var failures = std.atomic.Value(u32).init(0);
    var threads: [n]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, appendWorker, .{ path, i, &failures });
    for (&threads) |t| t.join();
    try testing.expectEqual(@as(u32, 0), failures.load(.acquire));

    const got = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, n), std.mem.count(u8, got, "\n"));
    for (0..n) |i| {
        var buf: [32]u8 = undefined;
        const want = try std.fmt.bufPrint(&buf, "srv{d}\n", .{i});
        try testing.expect(std.mem.indexOf(u8, got, want) != null);
    }
    // No temp files are left behind.
    var dir = try std.Io.Dir.openDirAbsolute(rt.io, std.fs.path.dirname(path).?, .{ .iterate = true });
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| try testing.expect(std.mem.indexOf(u8, entry.name, ".tmp.") == null);
}

test "update: a symlinked file stays a link and keeps its mode" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(rt.io, "dotfiles");
    try tmp.dir.createDirPath(rt.io, "home");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "dotfiles/config.toml", .data = "a = 1\n" });
    const real = try std.fs.path.join(testing.allocator, &.{ root, "dotfiles", "config.toml" });
    defer testing.allocator.free(real);
    {
        const f = try std.Io.Dir.cwd().openFile(rt.io, real, .{ .mode = .read_write });
        defer f.close(rt.io);
        try f.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o640));
    }
    // A relative link, the way dotfile managers usually make them.
    try tmp.dir.symLink(rt.io, "../dotfiles/config.toml", "home/config.toml", .{});
    const link = try std.fs.path.join(testing.allocator, &.{ root, "home", "config.toml" });
    defer testing.allocator.free(link);

    try update(testing.allocator, link, .{}, AppendLine{ .line = "b = 2" }, AppendLine.modify);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().readLink(rt.io, link, &buf);
    try testing.expectEqualStrings("../dotfiles/config.toml", buf[0..n]);
    const got = try std.Io.Dir.cwd().readFileAlloc(rt.io, real, testing.allocator, .limited(4096));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("a = 1\nb = 2\n", got);
    const st = try std.Io.Dir.cwd().statFile(rt.io, real, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o640), st.permissions.toMode() & 0o777);
}

test "update: .replace treats a symlink as absent and replaces the link" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "elsewhere.json", .data = "planted\n" });
    try tmp.dir.symLink(rt.io, "elsewhere.json", "repos.json", .{});
    const link = try std.fs.path.join(testing.allocator, &.{ root, "repos.json" });
    defer testing.allocator.free(link);

    try update(testing.allocator, link, .{ .symlink = .replace }, AppendLine{ .line = "x" }, AppendLine.modify);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectError(error.NotLink, std.Io.Dir.cwd().readLink(rt.io, link, &buf));
    const got = try std.Io.Dir.cwd().readFileAlloc(rt.io, link, testing.allocator, .limited(4096));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("x\n", got);
    const planted = try tmp.dir.readFileAlloc(rt.io, "elsewhere.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(planted);
    try testing.expectEqualStrings("planted\n", planted);
}

test "update: a lock that is never released fails after the bound with StateFileLocked" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "state.json" });
    defer testing.allocator.free(path);

    var holder = try Lock.acquire(testing.allocator, path, std.time.ns_per_s);
    defer holder.release();
    var cap = try test_helpers.FdCapture.begin(&tmp, std.posix.STDERR_FILENO, "stderr.txt");
    defer cap.abandon();
    try testing.expectError(error.StateFileLocked, update(
        testing.allocator,
        path,
        .{ .lock_wait_ns = 50 * std.time.ns_per_ms },
        AppendLine{ .line = "x" },
        AppendLine.modify,
    ));
    const err_text = try cap.finish(testing.allocator);
    defer testing.allocator.free(err_text);
    try testing.expect(std.mem.indexOf(u8, err_text, "stayed locked") != null);
    // Nothing was written.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, path, .{}));
}

test "update: null from modify leaves the file untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "f" });
    defer testing.allocator.free(path);
    const Keep = struct {
        fn modify(_: void, _: std.mem.Allocator, _: ?[]const u8) anyerror!?[]u8 {
            return null;
        }
    };
    try update(testing.allocator, path, .{}, {}, Keep.modify);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, path, .{}));
}

test "a file outside zcode's home gets no lock file beside it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "settings.local.json" });
    defer testing.allocator.free(path);
    try write(testing.allocator, path, "{}\n", .{});
    try tmp.dir.access(rt.io, "settings.local.json", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "settings.local.json.lock", .{}));
}
