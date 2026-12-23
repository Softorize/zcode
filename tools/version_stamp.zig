//! Build-time version stamper: writes the generated `build_options` module.
//!
//! **Why this is a program and not a few lines in `build.zig`.**
//!
//! Under 0.17's configurer/maker split the *configure* phase is cached: if
//! `build.zig` would produce an identical configuration, the configurer
//! process is skipped entirely and the serialized configuration from last
//! time is reused. Anything `build.zig` reads at configure time is therefore
//! frozen until one of its *declared* configure inputs changes
//! (`b.dependOnFileContents` and friends).
//!
//! The git short hash and the dirty flag cannot be declared that way:
//!
//!   * a commit moves `HEAD`, or a loose ref under `refs/heads/`, or
//!     `packed-refs`, or -- in a linked worktree, where `.git` is a *file* --
//!     a ref inside that worktree's own gitdir, depending on the repository's
//!     layout at that moment, and
//!   * the tree goes dirty or clean when *any* file under the repository is
//!     written, which is not a finite file list.
//!
//! So the stamp is produced in the *make* phase instead. `build.zig` runs this
//! program with `has_side_effects = true`, so it executes on every
//! `zig build`, asks git what the current state is, and writes the module
//! source. Because the downstream `Compile` step keys on the generated file's
//! *contents*, nothing is recompiled unless the version string actually
//! changed -- the cost of a no-op build stays two `git` invocations.
//!
//! `-Dapp_version_override` bypasses this program completely: release and
//! reproducible builds pin the version and must not consult git at all.
//!
//! Usage: `version-stamp --base=X.Y.Z --repo=<dir> --out=<file>`

const std = @import("std");

/// Module name under which `build.zig` exposes the configure-time options
/// module that still carries the embedded changelog. The generated source
/// re-exports `changelog` from it so `@import("build_options")` keeps exactly
/// the shape `src/` expects.
pub const changelog_module_name = "zcode_changelog";

/// Used when `build.zig.zon` cannot be read or carries no `.version`.
pub const fallback_base_version = "0.0.0";

pub const Stamp = struct {
    /// `X.Y.Z` from `build.zig.zon` -- the single source of truth for the
    /// semantic version. This program never invents or bumps it.
    base: []const u8,
    /// git short hash, or null when there is no usable checkout: a release
    /// tarball with no `.git`, `git` missing from `PATH`, or a repository
    /// with no commit yet.
    short_hash: ?[]const u8 = null,
    dirty: bool = false,

    /// `X.Y.Z`, `X.Y.Z+<hash>`, or `X.Y.Z+<hash>.dirty`.
    pub fn versionString(stamp: Stamp, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const hash = stamp.short_hash orelse return gpa.dupe(u8, stamp.base);
        if (stamp.dirty) return gpa.print("{s}+{s}.dirty", .{ stamp.base, hash });
        return gpa.print("{s}+{s}", .{ stamp.base, hash });
    }
};

/// Extract `X.Y.Z` from a `build.zig.zon` manifest's `.version = "X.Y.Z"`.
///
/// Deliberately a substring scan rather than a ZON parse: `build.zig` needs
/// this during configure, where pulling in a parser buys nothing, and the
/// manifest field is a plain string literal by construction.
pub fn parseManifestVersion(bytes: []const u8) ?[]const u8 {
    const marker = ".version = \"";
    const start = std.mem.find(u8, bytes, marker) orelse return null;
    const rest = bytes[start + marker.len ..];
    const end = std.mem.findScalar(u8, rest, '"') orelse return null;
    if (end == 0) return null;
    return rest[0..end];
}

/// Render the generated `build_options` module source for `version`.
///
/// The version is written through `std.zig.fmtString`, so an
/// `-Dapp_version_override` value containing a quote or a backslash cannot
/// break out of the string literal and inject code into the build.
pub fn renderSource(gpa: std.mem.Allocator, version: []const u8) std.mem.Allocator.Error![]u8 {
    return gpa.print(
        \\// Generated during `zig build` by tools/version_stamp.zig. Do not edit.
        \\//
        \\// `app_version` is stamped in the make phase, so a new commit or a
        \\// clean/dirty flip is picked up without depending on a configure-cache
        \\// miss. See the module doc comment in tools/version_stamp.zig.
        \\pub const app_version: []const u8 = "{f}";
        \\pub const changelog: []const u8 = @import("{s}").changelog;
        \\
    , .{ std.zig.fmtString(version), changelog_module_name });
}

pub const GitState = struct {
    /// Owned by the caller when non-null.
    short_hash: ?[]u8 = null,
    dirty: bool = false,

    pub fn deinit(state: GitState, gpa: std.mem.Allocator) void {
        if (state.short_hash) |hash| gpa.free(hash);
    }
};

/// Ask git for HEAD's short hash and whether the worktree is dirty.
///
/// Never fails: an unusable checkout yields `.{}`, which stamps the bare
/// manifest version.
pub fn probeGit(gpa: std.mem.Allocator, io: std.Io, repo_root: []const u8) GitState {
    if (!hasGitEntry(io, repo_root)) return .{};
    const hash = runGit(gpa, io, repo_root, &.{ "rev-parse", "--short=8", "HEAD" }) orelse return .{};
    const status = runGit(gpa, io, repo_root, &.{ "status", "--porcelain", "--untracked-files=normal" }) orelse
        return .{ .short_hash = hash };
    defer gpa.free(status);
    return .{ .short_hash = hash, .dirty = status.len > 0 };
}

/// Is `repo_root` itself the root of a checkout?
///
/// `git` on its own would happily walk *up* out of `repo_root` and answer for
/// an enclosing repository, which stamps a release tarball unpacked inside
/// some unrelated clone with that clone's hash. `build.zig` lives at the
/// repository root by construction, so the checkout is this one only if
/// `.git` is right here -- a directory in a normal clone, a *file* in a linked
/// worktree or a submodule. `git -C` resolves both forms from there.
fn hasGitEntry(io: std.Io, repo_root: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, repo_root, .{}) catch return false;
    defer dir.close(io);
    dir.access(io, ".git", .{}) catch return false;
    return true;
}

/// Run `git <args>` against `repo_root` and return its trimmed stdout, or
/// null when git is missing, the directory is not a repository, or the command
/// failed.
///
/// `--no-optional-locks` keeps the stamper from taking `.git/index.lock` just
/// to refresh the status cache: it runs on every build, possibly while the
/// developer has a git command of their own in flight.
fn runGit(gpa: std.mem.Allocator, io: std.Io, repo_root: []const u8, args: []const []const u8) ?[]u8 {
    var argv = std.array_list.Managed([]const u8).init(gpa);
    defer argv.deinit();
    argv.appendSlice(&.{ "git", "--no-optional-locks", "-C", repo_root }) catch return null;
    argv.appendSlice(args) catch return null;

    const result = std.process.run(gpa, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(8 * 1024),
    }) catch return null;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    return gpa.dupe(u8, trimmed) catch null;
}

const usage = "usage: version-stamp --base=X.Y.Z --repo=<dir> --out=<file>\n";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var base: []const u8 = fallback_base_version;
    var repo_root: []const u8 = ".";
    var out_path: ?[]const u8 = null;

    for (init.minimal.args.vector[1..]) |arg_ptr| {
        const arg = std.mem.span(arg_ptr);
        if (std.mem.startsWith(u8, arg, "--base=")) {
            base = arg["--base=".len..];
        } else if (std.mem.startsWith(u8, arg, "--repo=")) {
            repo_root = arg["--repo=".len..];
        } else if (std.mem.startsWith(u8, arg, "--out=")) {
            out_path = arg["--out=".len..];
        } else {
            std.debug.print("version-stamp: unrecognised argument '{s}'\n" ++ usage, .{arg});
            return error.InvalidArgument;
        }
    }

    const out = out_path orelse {
        std.debug.print("version-stamp: --out is required\n" ++ usage, .{});
        return error.InvalidArgument;
    };

    const state = probeGit(gpa, io, repo_root);
    defer state.deinit(gpa);

    const stamp: Stamp = .{ .base = base, .short_hash = state.short_hash, .dirty = state.dirty };
    const version = try stamp.versionString(gpa);
    defer gpa.free(version);

    const source = try renderSource(gpa, version);
    defer gpa.free(source);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = source });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseManifestVersion reads the manifest version" {
    const manifest =
        \\.{
        \\    .name = .zcode,
        \\    .version = "0.12.88",
        \\    .minimum_zig_version = "0.17.1",
        \\}
    ;
    try testing.expectEqualStrings("0.12.88", parseManifestVersion(manifest).?);
}

test "parseManifestVersion returns null when there is no version" {
    try testing.expect(parseManifestVersion(".{ .name = .zcode }") == null);
    try testing.expect(parseManifestVersion("") == null);
    // An empty literal is not a version.
    try testing.expect(parseManifestVersion(".version = \"\"") == null);
    // Unterminated literal.
    try testing.expect(parseManifestVersion(".version = \"0.1.0") == null);
}

test "versionString shapes" {
    const gpa = testing.allocator;

    const bare = try (Stamp{ .base = "1.2.3" }).versionString(gpa);
    defer gpa.free(bare);
    try testing.expectEqualStrings("1.2.3", bare);

    const stamped = try (Stamp{ .base = "1.2.3", .short_hash = "deadbeef" }).versionString(gpa);
    defer gpa.free(stamped);
    try testing.expectEqualStrings("1.2.3+deadbeef", stamped);

    const dirty = try (Stamp{ .base = "1.2.3", .short_hash = "deadbeef", .dirty = true }).versionString(gpa);
    defer gpa.free(dirty);
    try testing.expectEqualStrings("1.2.3+deadbeef.dirty", dirty);
}

test "renderSource emits a build_options module" {
    const gpa = testing.allocator;
    const source = try renderSource(gpa, "1.2.3+deadbeef");
    defer gpa.free(source);

    try testing.expect(std.mem.find(u8, source, "pub const app_version: []const u8 = \"1.2.3+deadbeef\";") != null);
    try testing.expect(std.mem.find(u8, source, "pub const changelog: []const u8 = @import(\"zcode_changelog\").changelog;") != null);
}

test "renderSource escapes a hostile version override" {
    const gpa = testing.allocator;
    // -Dapp_version_override is user input. A raw quote must not be able to
    // close the literal and append declarations to the generated module.
    const source = try renderSource(gpa, "1.0\"; pub const owned = 1; //");
    defer gpa.free(source);

    // The quote survives only in escaped form, so the injected text stays
    // inside the string literal...
    try testing.expect(std.mem.find(u8, source, "\\\"; pub const owned") != null);
    // ...and the module still declares exactly the two expected names.
    var declarations: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "pub const ")) declarations += 1;
    }
    try testing.expectEqual(@as(usize, 2), declarations);
}

/// Run a git command for test setup. Returns false when git is unusable, so
/// the caller can `error.SkipZigTest` instead of failing on a machine without
/// git.
fn testGit(gpa: std.mem.Allocator, io: std.Io, cwd: []const u8, args: []const []const u8) bool {
    var argv = std.array_list.Managed([]const u8).init(gpa);
    defer argv.deinit();
    argv.append("git") catch return false;
    argv.appendSlice(args) catch return false;

    const result = std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return false;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// `git init` plus the repo-local config a commit needs, so a developer's
/// global `commit.gpgsign` or missing `user.email` cannot decide the result.
fn testGitInit(gpa: std.mem.Allocator, io: std.Io, cwd: []const u8) bool {
    if (!testGit(gpa, io, cwd, &.{ "init", "-q" })) return false;
    _ = testGit(gpa, io, cwd, &.{ "config", "user.email", "test@example.com" });
    _ = testGit(gpa, io, cwd, &.{ "config", "user.name", "Test" });
    _ = testGit(gpa, io, cwd, &.{ "config", "commit.gpgsign", "false" });
    return true;
}

fn tmpRealPath(gpa: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return gpa.dupe(u8, buf[0..n]);
}

test "probeGit: no .git yields no hash (release tarball)" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRealPath(gpa, io, &tmp);
    defer gpa.free(root);

    const state = probeGit(gpa, io, root);
    defer state.deinit(gpa);
    try testing.expect(state.short_hash == null);

    const version = try (Stamp{ .base = "1.2.3", .short_hash = state.short_hash, .dirty = state.dirty }).versionString(gpa);
    defer gpa.free(version);
    try testing.expectEqualStrings("1.2.3", version);
}

test "probeGit: the hash follows HEAD across a new commit" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRealPath(gpa, io, &tmp);
    defer gpa.free(root);

    if (!testGitInit(gpa, io, root)) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    if (!testGit(gpa, io, root, &.{ "add", "." })) return error.SkipZigTest;
    if (!testGit(gpa, io, root, &.{ "commit", "-q", "-m", "one" })) return error.SkipZigTest;

    const first = probeGit(gpa, io, root);
    defer first.deinit(gpa);
    try testing.expect(first.short_hash != null);
    try testing.expect(!first.dirty);

    // This is the regression: an empty commit changes nothing on disk outside
    // .git, so a stamp cached against source files would not move.
    if (!testGit(gpa, io, root, &.{ "commit", "-q", "--allow-empty", "-m", "two" })) return error.SkipZigTest;

    const second = probeGit(gpa, io, root);
    defer second.deinit(gpa);
    try testing.expect(second.short_hash != null);
    try testing.expect(!second.dirty);
    try testing.expect(!std.mem.eql(u8, first.short_hash.?, second.short_hash.?));
}

test "probeGit: dirty flips both ways" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRealPath(gpa, io, &tmp);
    defer gpa.free(root);

    if (!testGitInit(gpa, io, root)) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    if (!testGit(gpa, io, root, &.{ "add", "." })) return error.SkipZigTest;
    if (!testGit(gpa, io, root, &.{ "commit", "-q", "-m", "one" })) return error.SkipZigTest;

    {
        const clean = probeGit(gpa, io, root);
        defer clean.deinit(gpa);
        try testing.expect(!clean.dirty);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two\n" });
    {
        const dirty = probeGit(gpa, io, root);
        defer dirty.deinit(gpa);
        try testing.expect(dirty.dirty);

        const version = try (Stamp{ .base = "1.2.3", .short_hash = dirty.short_hash, .dirty = dirty.dirty }).versionString(gpa);
        defer gpa.free(version);
        try testing.expect(std.mem.endsWith(u8, version, ".dirty"));
    }

    // ...and back to clean, which is the half that used to stick.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    {
        const clean_again = probeGit(gpa, io, root);
        defer clean_again.deinit(gpa);
        try testing.expect(!clean_again.dirty);
    }
}

test "probeGit: a linked worktree stamps its own HEAD" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRealPath(gpa, io, &tmp);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "main");
    const main_root = try std.fs.path.join(gpa, &.{ root, "main" });
    defer gpa.free(main_root);

    if (!testGitInit(gpa, io, main_root)) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "main/a.txt", .data = "one\n" });
    if (!testGit(gpa, io, main_root, &.{ "add", "." })) return error.SkipZigTest;
    if (!testGit(gpa, io, main_root, &.{ "commit", "-q", "-m", "one" })) return error.SkipZigTest;

    const wt_root = try std.fs.path.join(gpa, &.{ root, "wt" });
    defer gpa.free(wt_root);
    if (!testGit(gpa, io, main_root, &.{ "worktree", "add", "-q", "-b", "side", wt_root })) return error.SkipZigTest;

    const main_state = probeGit(gpa, io, main_root);
    defer main_state.deinit(gpa);
    const wt_state = probeGit(gpa, io, wt_root);
    defer wt_state.deinit(gpa);

    // `.git` is a FILE in the linked worktree; the hash must still resolve,
    // and at this point both checkouts are on the same commit.
    try testing.expect(wt_state.short_hash != null);
    try testing.expectEqualStrings(main_state.short_hash.?, wt_state.short_hash.?);
    try testing.expect(!wt_state.dirty);

    // A commit made only in the worktree moves only the worktree's stamp.
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/b.txt", .data = "two\n" });
    if (!testGit(gpa, io, wt_root, &.{ "add", "." })) return error.SkipZigTest;
    if (!testGit(gpa, io, wt_root, &.{ "commit", "-q", "-m", "two" })) return error.SkipZigTest;

    const wt_after = probeGit(gpa, io, wt_root);
    defer wt_after.deinit(gpa);
    const main_after = probeGit(gpa, io, main_root);
    defer main_after.deinit(gpa);

    try testing.expect(!std.mem.eql(u8, wt_state.short_hash.?, wt_after.short_hash.?));
    try testing.expectEqualStrings(main_state.short_hash.?, main_after.short_hash.?);
}
