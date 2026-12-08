//! The session-dependent half of the bypass-immune path-safety floor.
//!
//! `core/path_safety.zig` is pure by contract: it takes a path and returns a
//! verdict, with no IO, no env and no process state. One of the documented
//! protected-path exceptions is not answerable that way -- it is qualified "in
//! a session started without `--restricted`" and anchored on the run's own
//! config directory (permission-modes, "Protected paths"). So `path_safety`
//! grew `checkWithMode`, which takes those two facts as a parameter, and this
//! module is the one place that fills them in from the live run.
//!
//! Every write-side floor calls `check` here instead of `path_safety.check`:
//!
//!   - `tools/file.zig`'s `checkPathSafetyResolved`, the tool-layer floor that
//!     refuses even in bypass/yolo mode;
//!   - `core/approval.zig`'s `pathSafetyVerdicts` and `callNamesProtectedPath`,
//!     the agent gate that prompts even in yolo and the predicate that decides
//!     whether a bare allow rule would hand out a protected path.
//!
//! Both of those are allocation-free hot paths, and they stay that way: the
//! fast path below is a single `path_safety.check` call, and nothing is
//! resolved or allocated until a verdict has already come back unsafe AND the
//! path has the documented auto-memory shape. An ordinary `.git/config` write
//! never reaches the slow half.
//!
//! `core/bash_write_containment.zig` deliberately keeps calling
//! `path_safety.check` directly. The documented exception is about markdown
//! files the file tools write; a shell redirection into the config dir is not
//! that case, and the fail-closed answer there is the one that needs no
//! exception at all.

const std = @import("std");
const path_safety = @import("path_safety.zig");
const paths = @import("paths.zig");
const restricted_mode = @import("restricted_mode.zig");
const rt = @import("zcode_runtime");

/// The floor's verdict for THIS run: `path_safety.check` plus the
/// mode-qualified exceptions.
pub fn check(path: []const u8) path_safety.Verdict {
    const verdict = path_safety.check(path);
    switch (verdict) {
        // Only a dangerous-DIRECTORY verdict has an exception to look for, and
        // only the config dir's. Everything else short-circuits here, which is
        // what keeps this the same cost as `path_safety.check` for every path
        // that is not a candidate.
        .dangerous_dir => {},
        .safe, .dangerous_file, .suspicious_pattern => return verdict,
    }

    // Structural pre-filter before anything is resolved. The exception's shape
    // is `<config dir>/projects/<project>/memory/<...>.md`, so a path missing
    // any of those three markers cannot be it, whatever the config dir is.
    if (!couldBeAutoMemoryMarkdown(path)) return verdict;

    // "in a session started without `--restricted`". Asked before the config
    // dir is resolved: under `--restricted` there is no exception to anchor.
    if (restricted_mode.active()) return verdict;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_dir = resolveConfigDir(&buf) orelse return verdict;

    return path_safety.checkWithMode(path, .{
        .restricted = false,
        .config_dir = config_dir,
    });
}

/// Could `path` be the documented auto-memory markdown shape, for SOME config
/// dir? A conservative over-approximation whose only job is to keep
/// `resolveConfigDir` off the hot path; `path_safety.checkWithMode` makes the
/// real decision.
fn couldBeAutoMemoryMarkdown(path: []const u8) bool {
    if (path.len < 4) return false;
    if (!std.ascii.eqlIgnoreCase(path[path.len - 3 ..], ".md")) return false;
    if (std.mem.indexOf(u8, path, "projects") == null) return false;
    return std.mem.indexOf(u8, path, "memory") != null;
}

/// This run's resolved config directory, copied into `buf`.
///
/// `paths.resolve` is the single source of truth for where that is (it is the
/// function that knows the `~/.zcode` / `$XDG_CONFIG_HOME/zcode` precedence),
/// so the exception cannot drift from the directory auto memory is actually
/// written to. Null on any failure, which withdraws the exception.
fn resolveConfigDir(buf: []u8) ?[]const u8 {
    var set = paths.resolve(rt.gpa) catch return null;
    defer set.deinit(rt.gpa);
    const home = set.zcode_home;
    if (home.len == 0 or home.len > buf.len) return null;
    @memcpy(buf[0..home.len], home);
    return buf[0..home.len];
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;
const env = @import("env.zig");
const test_helpers = @import("test_helpers.zig");

/// One throwaway `$HOME` whose `{home}/.zcode` exists, so `paths.resolve`
/// takes the legacy-home branch and `zcode_home` is pinned, plus a reset
/// restricted-mode latch.
const Session = struct {
    tmp: std.testing.TmpDir,
    home_override: test_helpers.HomeOverride,
    home: []u8,

    fn init() !Session {
        env.clearOverrides();
        restricted_mode.resetForTest();
        var tmp = testing.tmpDir(.{});
        const home = test_helpers.tmpDirCwd(testing.allocator, &tmp) catch |err| {
            tmp.cleanup();
            return err;
        };
        const ov = test_helpers.HomeOverride.install(testing.allocator, home) catch |err| {
            testing.allocator.free(home);
            tmp.cleanup();
            return err;
        };
        return .{ .tmp = tmp, .home_override = ov, .home = home };
    }

    fn deinit(self: *Session) void {
        self.home_override.deinit();
        testing.allocator.free(self.home);
        self.tmp.cleanup();
        restricted_mode.resetForTest();
        env.clearOverrides();
    }

    /// An absolute path under the session's home. Caller frees.
    fn path(self: *Session, rel: []const u8) ![]u8 {
        return std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ self.home, rel });
    }
};

test "bench-r26 protected paths: auto-memory markdown is exempt outside restricted mode" {
    // permission-modes, "Protected paths": "`.claude`, with a few exceptions,
    // such as: ... Markdown files in the project's auto memory directory, such
    // as `~/.claude/projects/<project>/memory/`, in a session started without
    // `--restricted`". Auto memory is written by the agent as a session goes
    // on, so without this the feature's own writes hit the bypass-immune floor.
    var s = try Session.init();
    defer s.deinit();

    const note = try s.path(".zcode/projects/bench-memproj/memory/deploy.md");
    defer testing.allocator.free(note);

    // The path alone is still inside a protected directory -- the exception
    // belongs to the mode-aware layer, not to the pure check.
    try testing.expect(!path_safety.check(note).isSafe());
    try testing.expect(check(note).isSafe());
}

test "bench-r26 protected paths: --restricted withdraws the auto-memory exception" {
    var s = try Session.init();
    defer s.deinit();

    const note = try s.path(".zcode/projects/bench-memproj/memory/deploy.md");
    defer testing.allocator.free(note);

    try testing.expect(check(note).isSafe());

    // "in a session started without `--restricted`" -- the qualifier is on the
    // exception, so the path goes back to being an ordinary protected path.
    restricted_mode.install(true);
    try testing.expect(!check(note).isSafe());
}

test "bench-r26 protected paths: the exception does not widen past the one directory" {
    var s = try Session.init();
    defer s.deinit();

    const refused = [_][]const u8{
        // Not markdown.
        ".zcode/projects/p/memory/settings.json",
        // `memory` has to be a directory, not part of the file's name.
        ".zcode/projects/p/memory.md",
        // Not under `projects/` -- the legacy flat auto-memory directory is
        // not the per-project one the exception names.
        ".zcode/memory/note.md",
        // A traversal back out of the memory directory.
        ".zcode/projects/p/memory/../../../CLAUDE.md",
        // More than one segment between `projects` and `memory`.
        ".zcode/projects/a/b/memory/note.md",
        // A dangerous name nested INSIDE the exempt directory: `check` stops
        // at the first hit, which was the config dir, so without the second
        // pass over the remainder these would be excused along with it.
        ".zcode/projects/p/memory/.ssh/key.md",
        ".zcode/projects/p/memory/LaunchAgents/agent.md",
        // A bare `.md` is a dotfile, not a markdown note.
        ".zcode/projects/p/memory/.md",
    };
    for (refused) |rel| {
        const abs = try s.path(rel);
        defer testing.allocator.free(abs);
        try testing.expect(!check(abs).isSafe());
    }

    // A note filed in a subdirectory of the memory directory is still a
    // markdown file in it.
    const nested = try s.path(".zcode/projects/p/memory/deploy/staging.md");
    defer testing.allocator.free(nested);
    try testing.expect(check(nested).isSafe());

    // And `MEMORY.md`, the index the feature writes first, in either case.
    const index = try s.path(".zcode/projects/p/memory/MEMORY.MD");
    defer testing.allocator.free(index);
    try testing.expect(check(index).isSafe());
}

test "bench-r26 protected paths: another config dir's auto memory is not exempt" {
    // The exception is anchored on THIS run's resolved config dir. A path that
    // merely has the shape, under someone else's home, is not it.
    var s = try Session.init();
    defer s.deinit();

    try testing.expect(!check("/Users/someone-else/.zcode/projects/p/memory/note.md").isSafe());
    try testing.expect(!check("/Users/someone-else/.claude/projects/p/memory/note.md").isSafe());
}

test "bench-r26 protected paths: everything else the floor decides is unchanged" {
    var s = try Session.init();
    defer s.deinit();

    const refused = [_][]const u8{
        ".git/config",
        ".zcode/config.toml",
        ".claude/settings.json",
        "~/.ssh/authorized_keys",
        "repo/.bashrc",
        "/usr/local/bin/zcode",
        "projects/memory/..../note.md",
    };
    for (refused) |p| try testing.expect(!check(p).isSafe());

    const allowed = [_][]const u8{
        "src/main.zig",
        "docs/memory/projects.md",
        "",
    };
    for (allowed) |p| try testing.expect(check(p).isSafe());
}
