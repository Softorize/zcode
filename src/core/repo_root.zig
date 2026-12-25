//! One answer per directory to "which git work tree is this directory in?",
//! memoized for the life of the process.
//!
//! WHY THIS EXISTS (bench-r13 per-request-overhead-and-tool-efficiency, fault a)
//! ---------------------------------------------------------------------------
//! `git -C <dir> rev-parse --show-toplevel` is a child process: a fork, an
//! exec, a `git` startup, a pipe drain and a wait. Two callers were spawning
//! it unmemoized -- `trust.projectRoot` (reached from `plugins.listWithErrors`,
//! which `hooks.run`, `plugins.run`, `output_styles.list` and
//! `skills.listWithTouched` all call) and `instructions.detectRepoRoot` -- and
//! because those helpers are called several times per turn AND several times
//! per tool call, one turn ended up spawning `git` fifteen times for the same
//! unchanged directory.
//!
//! The fix-up pass added two more that the profile could not see because the
//! bench sandbox configures no hooks: `hooks.resolveProjectDir`, which runs
//! once per hook COMMAND (a configured PreToolUse+PostToolUse pair therefore
//! paid two git children on every tool call), and `skills.resolveProjectDir`,
//! once per skill render. `spawnGitRevParse` below records which callers
//! deliberately do NOT come through here, and why.
//!
//! Sharing the memo is NOT what keeps `CLAUDE_PROJECT_DIR` and
//! `${CLAUDE_PROJECT_DIR}` from naming two different roots -- bench-r19's
//! fix-up found that out the hard way. The memo is keyed per DIRECTORY, so two
//! callers asking about two directories get two different (correct) answers
//! from it; and in a worktree session the hook environment asks about the
//! session's pinned start directory while a skill render asks about the
//! session cwd. Both spellings of the variable therefore go through
//! `core/project_dir.zig`'s `resolve`, which decides WHICH directory to ask
//! about, and this module answers the repo-root question for whatever it is
//! handed. `trust` and `instructions` keep asking about the directory the
//! session is working in, because they are locating the `.claude/` files that
//! session is actually using, not expanding that variable.
//!
//! Measured with `sample(1)` on a ReleaseFast build driven by a zero-latency
//! stand-in endpoint, so no model time is in the figure: of 9,381 main-thread
//! samples across 11 turns, ~7,900 (84%) were this one question being asked
//! over and over -- `poll` was top-of-stack in 8,810 of them, waiting on these
//! children. Per-turn turnaround (last response byte in -> next request byte
//! out) was a flat ~1.00s regardless of whether the request body was 60 KB or
//! 121 KB, which is the signature of a fixed per-turn cost rather than of
//! serializing the prompt.
//!
//! WHY MEMOIZING IS CORRECT
//! ------------------------
//! The repo root of a directory is a property of the filesystem layout above
//! it, and none of these callers is asking in order to observe a change: they
//! ask so they can locate `.claude`/`.zcode` plugin, skill, output-style and
//! trust files, all of which are resolved relative to a root that is fixed for
//! the run. A process that wanted to observe a repo appearing or moving under
//! it would have to re-stat the tree anyway; nothing here does.
//!
//! The cache is a fixed-size array with inline path buffers and no heap at
//! all. That is deliberate: a process-wide heap cache either has to borrow the
//! caller's allocator (which may be an arena that outlives nothing) or hold
//! `rt.gpa` memory that every leak-checked test would then have to reset. A
//! path longer than `max_path` simply bypasses the cache and pays for the
//! child process, which is the old behaviour rather than a new failure.

const std = @import("std");
const rt = @import("zcode_runtime");

const testing = std.testing;

/// Longest directory a cache entry can hold. Paths above this fall through to
/// an uncached `git` call rather than being silently mis-answered.
const max_path = 1024;

/// Enough for the main workspace plus a handful of subagent / `-C` roots. A
/// turn asks about one directory many times, so even one slot would take most
/// of the win; eight means a subagent working elsewhere does not evict the
/// session's own root on every alternation.
const capacity = 8;

const Entry = struct {
    used: bool = false,
    key_len: usize = 0,
    key: [max_path]u8 = undefined,
    /// `null` is a real, cached answer: "this directory is not in a git work
    /// tree". Caching the negative matters as much as caching the positive --
    /// a sandbox or a fixture copy is the case where `git` is spawned, fails,
    /// and is spawned again.
    has_root: bool = false,
    root_len: usize = 0,
    root: [max_path]u8 = undefined,
};

var entries: [capacity]Entry = @splat(.{});
var next_slot: usize = 0;
var mutex: std.Io.Mutex = .init;

/// The repo root containing `dir`, or null when `dir` is not inside a git work
/// tree. The result is a fresh allocation owned by the caller.
///
/// `dir` is used as the cache key verbatim, so callers that may hand in both
/// `/a/b` and `/a/b/` (or a relative and an absolute spelling of the same
/// directory) just get two entries with the same answer, never a wrong one.
pub fn find(allocator: std.mem.Allocator, dir: []const u8) !?[]u8 {
    if (dir.len <= max_path) {
        if (lookup(allocator, dir)) |cached| return cached;
    }

    const answer = try spawnGitRevParse(allocator, dir);
    if (dir.len <= max_path) store(dir, answer);
    return answer;
}

/// `null` means "no entry" and `?null` means "cached: not a repo", which is
/// why this is a double optional rather than a sentinel.
fn lookup(allocator: std.mem.Allocator, dir: []const u8) ?(?[]u8) {
    mutex.lock(rt.io) catch return null;
    defer mutex.unlock(rt.io);

    for (&entries) |*entry| {
        if (!entry.used) continue;
        if (!std.mem.eql(u8, entry.key[0..entry.key_len], dir)) continue;
        if (!entry.has_root) return @as(?[]u8, null);
        // An allocation failure here must not be reported as "not a repo", so
        // it degrades to a cache miss and the caller spawns `git` instead.
        const copy = allocator.dupe(u8, entry.root[0..entry.root_len]) catch return null;
        return @as(?[]u8, copy);
    }
    return null;
}

fn store(dir: []const u8, answer: ?[]const u8) void {
    if (answer) |root| {
        if (root.len > max_path) return;
    }
    mutex.lock(rt.io) catch return;
    defer mutex.unlock(rt.io);

    // Replace an existing entry for this key rather than adding a second one,
    // so a `resetCacheForTest`-less test that re-asks after a `git init` does
    // not accumulate slots.
    var target: *Entry = blk: {
        for (&entries) |*entry| {
            if (entry.used and std.mem.eql(u8, entry.key[0..entry.key_len], dir)) break :blk entry;
        }
        const slot = &entries[next_slot];
        next_slot = (next_slot + 1) % capacity;
        break :blk slot;
    };

    target.used = true;
    target.key_len = dir.len;
    @memcpy(target.key[0..dir.len], dir);
    if (answer) |root| {
        target.has_root = true;
        target.root_len = root.len;
        @memcpy(target.root[0..root.len], root);
    } else {
        target.has_root = false;
        target.root_len = 0;
    }
}

/// The uncached question. Kept private so a caller cannot reach past the memo
/// and reintroduce the per-turn spawn through this module.
///
/// It is NOT the only `git rev-parse --show-toplevel` in the tree, and the two
/// that remain are deliberate rather than overlooked. Both ask in order to
/// drive an action on the answer, which is exactly the case the memo's "the
/// root is fixed for the run" assumption does not cover:
///
///   * `session/bundles.zig`'s `detectRepoRoot` -- a checkpoint capture or
///     restore. The restore runs `git reset --hard` and `git clean -fd` in the
///     root it is handed, so a stale answer is a destructive action in the
///     wrong tree: after a mid-session `git init` the memo still names the
///     ENCLOSING repo, and cleaning that one would delete the inner checkout
///     the user meant to roll back. It is also user-initiated and rare, so the
///     one spawn is on no measured path.
///   * `cli/worktree_launch.zig`'s `repoRoot` / `gitWorkingTree` -- the
///     documented separate-checkout refusal. `gitWorkingTree` is asked about a
///     directory a `WorktreeCreate` hook created DURING this process, i.e. the
///     one transition a memo is allowed to miss; serving a cached "not in a
///     repo" there would turn a refusal into an acceptance, and a fail-closed
///     security check does not get to be fast. `repoRoot` runs once per
///     `zcode --worktree` launch.
///
/// Everything that asks in order to LOCATE files under a root -- `trust`,
/// `instructions`, and (through `core/project_dir.zig`) `hooks`
/// (`CLAUDE_PROJECT_DIR`) and `skills` (`${CLAUDE_PROJECT_DIR}`) -- goes
/// through `find`, so no two of them pay for the same answer twice.
fn spawnGitRevParse(allocator: std.mem.Allocator, dir: []const u8) !?[]u8 {
    const argv = [_][]const u8{ "git", "-C", dir, "rev-parse", "--show-toplevel" };
    const result = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(8 * 1024),
        .stderr_limit = .limited(8 * 1024),
    }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

/// Drop every memoized answer. Tests that create a repo (or remove one) under
/// a directory they already asked about must call this, because within one
/// process that is the one transition the cache is allowed to miss.
pub fn resetCacheForTest() void {
    mutex.lockUncancelable(rt.io);
    defer mutex.unlock(rt.io);
    entries = @splat(.{});
    next_slot = 0;
}

test "repo_root: the second question about a directory does not spawn git again" {
    resetCacheForTest();
    defer resetCacheForTest();

    // This source tree is a git work tree, so the answer is a real root.
    const first = try find(testing.allocator, ".");
    defer if (first) |path| testing.allocator.free(path);
    const second = try find(testing.allocator, ".");
    defer if (second) |path| testing.allocator.free(path);

    try testing.expect(first != null);
    try testing.expect(second != null);
    try testing.expectEqualStrings(first.?, second.?);

    // The point of the memo: the answer is served from the table, so the
    // entry for this key exists after one call.
    try testing.expect(isCachedForTest("."));
}

test "repo_root: a directory that is not in a repo caches the negative answer" {
    // The case the live bench actually hits: a throwaway fixture copy that is
    // not a git repo, asked about fifteen times a turn. Without negative
    // caching every one of those spawns `git` and waits for it to fail.
    resetCacheForTest();
    defer resetCacheForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const first = try find(testing.allocator, cwd);
    defer if (first) |path| testing.allocator.free(path);
    try testing.expect(isCachedForTest(cwd));

    const second = try find(testing.allocator, cwd);
    defer if (second) |path| testing.allocator.free(path);

    // Whatever the answer is on this machine (a tmp dir under a developer's
    // home could itself sit inside a repo), both calls must agree and the
    // second must have been served from the table.
    if (first == null) {
        try testing.expect(second == null);
    } else {
        try testing.expectEqualStrings(first.?, second.?);
    }
}

test "repo_root: entries are per-directory, so one answer never shadows another" {
    resetCacheForTest();
    defer resetCacheForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const outside = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(outside);

    const repo = try find(testing.allocator, ".");
    defer if (repo) |path| testing.allocator.free(path);
    const other = try find(testing.allocator, outside);
    defer if (other) |path| testing.allocator.free(path);

    try testing.expect(repo != null);
    try testing.expect(isCachedForTest("."));
    try testing.expect(isCachedForTest(outside));
    if (other) |path| {
        // Two different directories may legitimately share a root, but the
        // tmp dir must not have been handed THIS tree's root by mistake.
        if (std.mem.eql(u8, path, repo.?)) {
            try testing.expect(std.mem.startsWith(u8, outside, path));
        }
    }
}

test "repo_root: resetCacheForTest is what lets a test observe a new repo" {
    resetCacheForTest();
    defer resetCacheForTest();
    _ = try find(testing.allocator, ".");
    try testing.expect(isCachedForTest("."));
    resetCacheForTest();
    try testing.expect(!isCachedForTest("."));
}

fn isCachedForTest(dir: []const u8) bool {
    mutex.lock(rt.io) catch return false;
    defer mutex.unlock(rt.io);
    for (&entries) |*entry| {
        if (!entry.used) continue;
        if (std.mem.eql(u8, entry.key[0..entry.key_len], dir)) return true;
    }
    return false;
}
