//! Claude Code's private temporary directory, and the startup safety check
//! that refuses to run when it is unusable.
//!
//! Documented (errors, "Temp directory refused or cannot be created"): "On
//! macOS and Linux, Claude Code creates a private temp directory at startup,
//! `claude-<uid>` under the system temp directory or the `CLAUDE_CODE_TMPDIR`
//! override. When the directory can't be created, or an entry already at that
//! path fails the safety checks, Claude Code prints the failure to stderr and
//! exits with code 1 rather than start the session."
//!
//! Three things live here and nothing else:
//!
//!   - `root()` is the single answer to "which temp root do zcode's OWN temp
//!     files go under?", honouring `CLAUDE_CODE_TMPDIR` first and `TMPDIR`
//!     after it. Before this module every internal scratch path read
//!     `getenv("TMPDIR") orelse "/tmp"` for itself, so the documented
//!     override ("Claude Code's own temp files always use your override") was
//!     read by nobody.
//!
//!   - `ensurePrivateDir()` is what those writers actually call. The root is
//!     shared with every other process on the box; `<root>/claude-<uid>` is
//!     the directory this module checks, and a writer that lands anywhere
//!     else is a file the startup gate below has no opinion about. Keeping
//!     the two apart was the original bug: the gate guarded `claude-<uid>`
//!     while all four writers wrote to the shared root.
//!
//!   - `ensureUsable()` creates `<root>/claude-<uid>` and checks the entry
//!     already there, if any. It returns a `Refusal` rather than printing,
//!     because the caller needs the same message twice: once on stderr, and
//!     once inside the `errors` array of the `error_during_execution` result
//!     that `CLAUDE_CODE_STARTUP_FAILURE_RESULTS` asks for.
//!
//! The directory is created, not merely checked, because an entry that does
//! not exist yet is the common case and the check has to run against the real
//! thing: a path that cannot be created is exactly as fatal as one that is
//! unsafe, and the documented message set covers both.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("zcode_runtime");
const env = @import("env.zig");

/// The documented override for the temp root.
pub const OVERRIDE_ENV = "CLAUDE_CODE_TMPDIR";

/// Why the private temp directory is unusable. Every value maps onto one of
/// the documented stderr messages, and all of them carry the single
/// `SDKStartupFailureReason` the docs assign to this check,
/// `temp_dir_unusable`.
pub const Error = error{
    /// Something is at the path but it is not a directory -- the documented
    /// "may be an attacker-planted symlink" arm. For `<root>/claude-<uid>`
    /// that includes a symlink itself, whatever it points at, because
    /// `ensureUsable` stats that entry without following links.
    TempDirNotDirectory,
    /// The directory could not be created (ENOSPC, EDQUOT, a non-directory
    /// path component, a read-only filesystem, ...).
    TempDirNotCreatable,
    /// The directory exists and is a directory, but other users can reach it.
    TempDirNotPrivate,
    /// The directory exists and is private, but this process cannot read or
    /// search it.
    TempDirNotReadable,
};

/// A refusal to start, carrying the documented message so the caller can both
/// print it and put it on the wire. `message` is owned by the caller.
pub const Refusal = struct {
    err: Error,
    message: []u8,

    pub fn deinit(self: *Refusal, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        self.* = undefined;
    }
};

/// The temp root zcode's own temp files live under.
///
/// `CLAUDE_CODE_TMPDIR` wins ("Claude Code's own temp files always use your
/// override"), then the platform's `TMPDIR`, then `/tmp`. Trailing slashes
/// are trimmed so a joined path never doubles a separator, and an
/// empty-after-trim override is treated as unset rather than as the root
/// directory.
pub fn root() []const u8 {
    if (trimmed(env.getenv(OVERRIDE_ENV))) |override| return override;
    if (trimmed(env.getenv("TMPDIR"))) |system| return system;
    return "/tmp";
}

fn trimmed(value: ?[]const u8) ?[]const u8 {
    const raw = value orelse return null;
    const cut = std.mem.trim(u8, raw, " \t\r\n");
    // A bare "/" must survive the trailing-slash trim below; anything else
    // loses its trailing separators.
    if (cut.len == 0) return null;
    if (std.mem.eql(u8, cut, "/")) return cut;
    const no_slash = std.mem.trimEnd(u8, cut, "/");
    if (no_slash.len == 0) return null;
    return no_slash;
}

/// `<root>/claude-<uid>` on POSIX, `<root>/claude` on Windows -- the two
/// layouts the env-vars reference names ("Claude Code appends
/// `/claude-{uid}/` to this path on Unix, or `/claude/` on Windows").
/// Caller owns the returned slice.
pub fn privateDirPath(allocator: std.mem.Allocator) ![]u8 {
    if (builtin.target.os.tag == .windows) {
        return std.fs.path.join(allocator, &.{ root(), "claude" });
    }
    var name_buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "claude-{d}", .{currentUid()}) catch unreachable;
    return std.fs.path.join(allocator, &.{ root(), name });
}

/// The private temp directory, created at mode 0700 if it is not there yet.
/// Caller owns the returned path.
///
/// **This is the entry point every temp writer in the tree uses.** The point
/// is not convenience: `ensureUsable` safety-checks exactly this path at
/// startup, so a writer that takes `root()` instead drops its file in the
/// world-listable directory beside the one that was checked, and the startup
/// gate's verdict says nothing at all about that file. The curl config in
/// `providers/common.zig` carries the API key, so "nothing at all" is the
/// wrong amount to say about it.
///
/// It creates rather than assumes, because `ensureUsable` runs from `main`
/// only: a unit test, and any future entry point that skips the startup
/// gates, still needs the directory to exist before it writes into it. On a
/// gated run the directory is already there and this is one `mkdir` that
/// reports `.existed`.
///
/// It does not re-run the safety checks. `ensureUsable` is the single
/// enforcement point and it has already exited the process on a refusal by
/// the time any writer gets here; repeating four stats per temp file would
/// buy a narrower TOCTOU window and nothing else.
pub fn ensurePrivateDir(allocator: std.mem.Allocator) ![]u8 {
    const dir_path = try privateDirPath(allocator);
    errdefer allocator.free(dir_path);
    if (builtin.target.os.tag == .windows) {
        std.Io.Dir.cwd().createDirPath(rt.io, dir_path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    } else {
        _ = try std.Io.Dir.cwd().createDirPathStatus(
            rt.io,
            dir_path,
            std.Io.Dir.Permissions.fromMode(0o700),
        );
    }
    return dir_path;
}

fn currentUid() u32 {
    return switch (builtin.target.os.tag) {
        .linux => std.os.linux.getuid(),
        .windows => 0,
        else => std.c.getuid(),
    };
}

/// The documented stderr wording for each refusal, verbatim where the errors
/// page gives it, so an operator can match the line they see against the
/// page. Kept here as one set of format strings because three of the four
/// checks can report the same sentence about different paths.
const msg = struct {
    const not_a_directory =
        "Temp directory {s} is not a directory (may be an attacker-planted symlink). " ++
        "Refusing to use it. Set " ++ OVERRIDE_ENV ++ " to a directory you control, " ++
        "or ask an administrator to remove it.";
    const not_private =
        "Temp directory {s} is reachable by other users (mode {o}, expected 700). " ++
        "Refusing to use it -- another user may have pre-created it. Set " ++ OVERRIDE_ENV ++
        " to a directory you control, or ask an administrator to remove it.";
    const not_readable =
        "Temp directory {s} is not readable (its mode may have been altered, or a path " ++
        "component denies search). Refusing to use it -- restore its permissions " ++
        "(chmod 0700) or remove it. Set " ++ OVERRIDE_ENV ++ " to a directory you control, " ++
        "or ask an administrator to remove it.";
    const no_space =
        "zcode's temporary directory {s} could not be created: the volume holding {s} is " ++
        "full (ENOSPC). Free space on that volume, or set " ++ OVERRIDE_ENV ++
        " to a directory on another one, then try again.";
    const over_quota =
        "zcode's temporary directory {s} could not be created: your disk quota on the volume " ++
        "holding {s} is used up (EDQUOT). Delete your own files on that volume that you no " ++
        "longer need, or set " ++ OVERRIDE_ENV ++ " to a directory on another one, then try again.";
    const not_creatable =
        "zcode's temporary directory {s} could not be created ({s}). Set " ++ OVERRIDE_ENV ++
        " to a directory you control, then try again.";
};

/// Create and safety-check the private temp directory. Returns `null` when it
/// is usable, or the `Refusal` that must stop the session.
///
/// The check is POSIX-only, matching the documented scope ("On macOS and
/// Linux"): the `claude-<uid>` name a Windows run would check does not exist
/// there, and the mode bits the privacy check reads have no equivalent.
///
/// Scope limit, stated rather than papered over: the documented "owned by uid
/// N, expected M" arm needs the entry's owner, which `std.Io.File.Stat` does
/// not carry. The two mode checks below cover the same attack in practice --
/// a directory another user pre-created is either group/other-accessible
/// (caught by `TempDirNotPrivate`) or not ours to enter (caught by
/// `TempDirNotReadable`, since `openDir` fails) -- so nothing here reports an
/// ownership verdict it has not actually established.
pub fn ensureUsable(allocator: std.mem.Allocator) !?Refusal {
    if (builtin.target.os.tag == .windows) return null;

    const base = root();

    // The root itself first, so a `CLAUDE_CODE_TMPDIR` that names a regular
    // file, a device or a symlink to one is reported by the path the operator
    // actually typed instead of by the `claude-<uid>` child that could never
    // have been created under it.
    //
    // This one stat DOES follow symlinks, deliberately: the root is a path
    // the operator chose, and `/tmp -> /private/tmp` on macOS makes a
    // symlinked root the ordinary case rather than a suspicious one. So this
    // branch is a "not a directory" verdict about the operator's own path,
    // not symlink detection -- that happens on the `claude-<uid>` entry
    // below, which nobody chose and anybody in a world-writable root can
    // create.
    if (std.Io.Dir.cwd().statFile(rt.io, base, .{})) |st| {
        if (st.kind != .directory) {
            return try refuse(allocator, Error.TempDirNotDirectory, msg.not_a_directory, .{base});
        }
    } else |_| {
        // A missing root is not itself a failure: the create below makes the
        // whole path, and reports whatever stops it.
    }

    const dir_path = try privateDirPath(allocator);
    defer allocator.free(dir_path);

    // `follow_symlinks = false` is what makes the "attacker-planted symlink"
    // arm able to see one. `std.Io.Dir.StatFileOptions.follow_symlinks`
    // defaults to `true`, and a following stat reports the *target's* kind
    // and the *target's* mode: a symlink planted at `<root>/claude-<uid>`
    // pointing at any directory this user owns at 0700 -- `$HOME`,
    // `~/.ssh`, `~/.gnupg` -- came back `.directory` at mode 0700, cleared
    // both mode checks and the `openDir` probe, and zcode then wrote its
    // temp files (the curl config with the API key among them) wherever the
    // link pointed. Following the link only ever caught a link to a
    // NON-directory, which is the one harmless case.
    //
    // Refusing every symlink here, rather than resolving it and judging the
    // target, is the fail-closed reading: a legitimate run has no reason to
    // reach its own private directory through a link it did not make, and
    // an operator who wants the directory somewhere else has
    // `CLAUDE_CODE_TMPDIR` for that.
    //
    // For a real directory an lstat and a stat agree, so the mode checks
    // below are unaffected by the flag.
    const pre = std.Io.Dir.cwd().statFile(rt.io, dir_path, .{ .follow_symlinks = false }) catch null;
    if (pre) |st| {
        // `.sym_link` only reaches this comparison because of the flag
        // above; that is the whole point of it.
        if (st.kind != .directory) {
            return try refuse(allocator, Error.TempDirNotDirectory, msg.not_a_directory, .{dir_path});
        }
    } else {
        _ = std.Io.Dir.cwd().createDirPathStatus(
            rt.io,
            dir_path,
            std.Io.Dir.Permissions.fromMode(0o700),
        ) catch |err| return try refuseCreate(allocator, dir_path, base, err);
    }

    // Same `follow_symlinks = false` as above, for the same reason: this is
    // the stat the mode verdicts are read from, and a followed stat would
    // read them off a link's target.
    const st = std.Io.Dir.cwd().statFile(rt.io, dir_path, .{ .follow_symlinks = false }) catch |err| {
        return try refuseCreate(allocator, dir_path, base, err);
    };
    if (st.kind != .directory) {
        return try refuse(allocator, Error.TempDirNotDirectory, msg.not_a_directory, .{dir_path});
    }

    // Now that every temp writer goes through `ensurePrivateDir`, this mode
    // is the mode of the directory that actually holds zcode's temp files,
    // so a hard refusal is the honest response rather than a gesture at a
    // directory nothing used.
    //
    // It does fire on a filesystem that cannot carry POSIX modes -- a TMPDIR
    // on a WSL2 `/mnt/c` drvfs path, an exFAT or SMB mount -- where a
    // directory created with 0700 reads back 0777. That is not a false
    // positive to suppress: on such a mount the curl config holding the API
    // key really is readable by every local user, and the refusal names the
    // way out, `CLAUDE_CODE_TMPDIR` pointed at a filesystem that keeps
    // modes. Degrading this to a warning would mean shipping the key into a
    // world-readable directory and mentioning it in passing.
    const mode = st.permissions.toMode() & 0o777;
    if (mode & 0o077 != 0) {
        return try refuse(allocator, Error.TempDirNotPrivate, msg.not_private, .{ dir_path, mode });
    }
    if (mode & 0o700 != 0o700) {
        return try refuse(allocator, Error.TempDirNotReadable, msg.not_readable, .{dir_path});
    }

    // The mode says we may enter it; this proves we can. A path component
    // that denies search shows up only here.
    var opened = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{}) catch {
        return try refuse(allocator, Error.TempDirNotReadable, msg.not_readable, .{dir_path});
    };
    opened.close(rt.io);

    return null;
}

/// The create-failure arm. ENOSPC and EDQUOT get the documented wording that
/// names the volume and the remedy; a non-directory path component is the
/// "is not a directory" refusal reported against the root, because that is
/// the entry the operator has to fix.
fn refuseCreate(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    base: []const u8,
    err: anyerror,
) !Refusal {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotDir => try refuse(allocator, Error.TempDirNotDirectory, msg.not_a_directory, .{base}),
        error.NoSpaceLeft => try refuse(allocator, Error.TempDirNotCreatable, msg.no_space, .{ dir_path, base }),
        error.DiskQuota => try refuse(allocator, Error.TempDirNotCreatable, msg.over_quota, .{ dir_path, base }),
        else => try refuse(allocator, Error.TempDirNotCreatable, msg.not_creatable, .{ dir_path, @errorName(err) }),
    };
}

fn refuse(
    allocator: std.mem.Allocator,
    err: Error,
    comptime fmt: []const u8,
    args: anytype,
) !Refusal {
    return .{ .err = err, .message = try allocator.print(fmt, args) };
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;
const test_helpers = @import("test_helpers.zig");

test "temp_dir root: CLAUDE_CODE_TMPDIR wins over TMPDIR, which wins over /tmp" {
    env.clearOverrides();
    defer env.clearOverrides();

    // An empty override stands in for "unset" -- the real process TMPDIR is
    // set on macOS, so clearing the override map alone would not get there.
    try env.setOverride("TMPDIR", "");
    try env.setOverride(OVERRIDE_ENV, "");
    try testing.expectEqualStrings("/tmp", root());

    try env.setOverride("TMPDIR", "/var/folders/zz");
    try testing.expectEqualStrings("/var/folders/zz", root());

    try env.setOverride(OVERRIDE_ENV, "/scratch/mine");
    try testing.expectEqualStrings("/scratch/mine", root());
}

test "temp_dir root: trailing slashes and blank values are normalized away" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride("TMPDIR", "");

    try env.setOverride(OVERRIDE_ENV, "/scratch/mine///");
    try testing.expectEqualStrings("/scratch/mine", root());

    // A blank override is treated as unset rather than as the root directory.
    try env.setOverride(OVERRIDE_ENV, "   ");
    try testing.expectEqualStrings("/tmp", root());

    try env.setOverride(OVERRIDE_ENV, "/");
    try testing.expectEqualStrings("/", root());
}

test "temp_dir privateDirPath appends claude-<uid> under the override" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride("CLAUDE_CODE_TMPDIR", "/scratch/mine");

    const path = try privateDirPath(alloc);
    defer alloc.free(path);

    var expected_buf: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "/scratch/mine/claude-{d}", .{currentUid()});
    try testing.expectEqualStrings(expected, path);
}

test "temp_dir ensureUsable creates the private directory under a fresh root" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(tmp_cwd);
    const base = try std.fs.path.join(alloc, &.{ tmp_cwd, "scratch-root" });
    defer alloc.free(base);
    try env.setOverride("CLAUDE_CODE_TMPDIR", base);

    const refusal = try ensureUsable(alloc);
    try testing.expect(refusal == null);

    const dir_path = try privateDirPath(alloc);
    defer alloc.free(dir_path);
    const st = try std.Io.Dir.cwd().statFile(rt.io, dir_path, .{});
    try testing.expectEqual(std.Io.File.Kind.directory, st.kind);
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), st.permissions.toMode() & 0o777);
}

test "temp_dir ensureUsable refuses a CLAUDE_CODE_TMPDIR that is a regular file" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "not-a-directory", .data = "x\n" });
    const base = try test_helpers.tmpDirPath(alloc, &tmp, "not-a-directory");
    defer alloc.free(base);
    try env.setOverride("CLAUDE_CODE_TMPDIR", base);

    var refusal = (try ensureUsable(alloc)) orelse return error.TestExpectedRefusal;
    defer refusal.deinit(alloc);
    try testing.expectEqual(Error.TempDirNotDirectory, refusal.err);
    try testing.expect(std.mem.containsAtLeast(u8, refusal.message, 1, "is not a directory"));
    try testing.expect(std.mem.containsAtLeast(u8, refusal.message, 1, base));
}

test "temp_dir ensureUsable refuses a symlink planted at the private dir path" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(tmp_cwd);

    const base = try std.fs.path.join(alloc, &.{ tmp_cwd, "planted-root" });
    defer alloc.free(base);
    try env.setOverride("CLAUDE_CODE_TMPDIR", base);
    try std.Io.Dir.cwd().createDirPath(rt.io, base);

    // The target is a directory this user owns at mode 0700 -- the shape of
    // the attack worth catching (`$HOME`, `~/.ssh`, `~/.gnupg`), and the one
    // a follow-symlinks stat is blind to: it reports the target's kind and
    // the target's mode, so every check downstream of it passes.
    const target = try std.fs.path.join(alloc, &.{ tmp_cwd, "victim" });
    defer alloc.free(target);
    try std.Io.Dir.cwd().createDirPath(rt.io, target);
    // `setFilePermissions` (fchmodat by path), NOT `openDir` +
    // `setPermissions`: on Linux `openDir` with `iterate: false` sets `O_PATH`,
    // and `fchmod` on an `O_PATH` descriptor returns EBADF, which Zig 0.17's
    // `Threaded.setPermissionsPosix` treats as a programmer bug and panics on.
    // macOS has no `O_PATH`, so the fd form passes there and fails only on
    // Linux. fchmodat also ignores the umask, which `createDir*` does not.
    try std.Io.Dir.cwd().setFilePermissions(
        rt.io,
        target,
        std.Io.File.Permissions.fromMode(0o700),
        .{},
    );

    const dir_path = try privateDirPath(alloc);
    defer alloc.free(dir_path);
    std.Io.Dir.cwd().symLink(rt.io, target, dir_path, .{}) catch return error.SkipZigTest;

    var refusal = (try ensureUsable(alloc)) orelse return error.TestExpectedRefusal;
    defer refusal.deinit(alloc);
    try testing.expectEqual(Error.TempDirNotDirectory, refusal.err);
    try testing.expect(std.mem.containsAtLeast(u8, refusal.message, 1, "symlink"));
    try testing.expect(std.mem.containsAtLeast(u8, refusal.message, 1, dir_path));
}

test "temp_dir ensurePrivateDir creates the checked directory at 0700" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(tmp_cwd);
    const base = try std.fs.path.join(alloc, &.{ tmp_cwd, "writer-root" });
    defer alloc.free(base);
    try env.setOverride("CLAUDE_CODE_TMPDIR", base);

    const dir = try ensurePrivateDir(alloc);
    defer alloc.free(dir);

    // The directory a writer gets handed is the directory `ensureUsable`
    // checks -- not the shared root beside it.
    const checked = try privateDirPath(alloc);
    defer alloc.free(checked);
    try testing.expectEqualStrings(checked, dir);

    const st = try std.Io.Dir.cwd().statFile(rt.io, dir, .{});
    try testing.expectEqual(std.Io.File.Kind.directory, st.kind);
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), st.permissions.toMode() & 0o777);

    // Idempotent: a second writer in the same process must not fail on the
    // directory the first one made.
    const again = try ensurePrivateDir(alloc);
    alloc.free(again);
}

test "temp_dir ensureUsable refuses a pre-created private dir other users can reach" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    env.clearOverrides();
    defer env.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(tmp_cwd);
    const base = try std.fs.path.join(alloc, &.{ tmp_cwd, "loose-root" });
    defer alloc.free(base);
    try env.setOverride("CLAUDE_CODE_TMPDIR", base);

    const dir_path = try privateDirPath(alloc);
    defer alloc.free(dir_path);
    try std.Io.Dir.cwd().createDirPath(rt.io, dir_path);
    // fchmodat by path for the reason spelled out in the symlink test above:
    // the `openDir` + `fchmod` form panics on Linux against an `O_PATH` fd.
    try std.Io.Dir.cwd().setFilePermissions(
        rt.io,
        dir_path,
        std.Io.File.Permissions.fromMode(0o755),
        .{},
    );

    var refusal = (try ensureUsable(alloc)) orelse return error.TestExpectedRefusal;
    defer refusal.deinit(alloc);
    try testing.expectEqual(Error.TempDirNotPrivate, refusal.err);
    try testing.expect(std.mem.containsAtLeast(u8, refusal.message, 1, "reachable by other users"));
}
