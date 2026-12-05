//! `$CLAUDE_PROJECT_DIR`: the project root where THIS session started, pinned
//! for the life of the process.
//!
//! worktrees.md, "Hook paths don't follow the worktree", names two directories
//! that a session in a worktree must keep apart:
//!
//!   * "cwd follows Claude: the cwd field in the hook's input JSON is the
//!     worktree root" -- so a hook sees where the session is working NOW.
//!   * "${CLAUDE_PROJECT_DIR} stays put: it still points at the project root
//!     where the session started, so a hook command such as
//!     ${CLAUDE_PROJECT_DIR}/.claude/hooks/check-style.sh still runs the
//!     script in the main checkout."
//!
//! `hooks.resolveProjectDir` DERIVES the project directory from the cwd it is
//! handed (`git rev-parse --show-toplevel`, via `core/repo_root.zig`). A git
//! worktree has its own toplevel, so the moment the session's directory moves
//! -- `--worktree` rewriting it at launch, `EnterWorktree` moving it mid-run
//! -- a derived project directory moves with it and every hook that references
//! a script by that path stops finding it. That is the one outcome the docs
//! call out, so the value cannot be derived per call from a moving directory:
//! it has to be fixed at the start and carried independently.
//!
//! What is pinned is the session's STARTING directory, not its resolved repo
//! root: `resolve` below owns the "resolve the repo root, fall back to the
//! directory itself" rule, and keeping that in one place means a pinned and an
//! unpinned session cannot disagree about what a project root is.
//!
//! bench-r19 FIX-UP: `resolve` is in this module, and is the ONLY answer to
//! "what does `${CLAUDE_PROJECT_DIR}` expand to". The pin alone was not
//! enough, because the variable has two spellings with two readers:
//! `hooks.runSingle` exports `CLAUDE_PROJECT_DIR` into a hook's environment,
//! and `skills.resolvePathVars` substitutes `${CLAUDE_PROJECT_DIR}` into a
//! skill's body AND into the `allowed-tools` rules installed from it. Only the
//! first consulted the pin, so in any `--worktree` session -- where the
//! session cwd IS the worktree -- a skill's
//! `allowed-tools: Bash("${CLAUDE_PROJECT_DIR}/tools/lint.sh" *)` expanded to
//! the worktree while the script the model was told to run, and the hook
//! environment, expanded to the main checkout: the pre-approved call no longer
//! matched the installed rule, and the one grant the skill's own frontmatter
//! made was refused. One function, one answer.
//!
//! Same transitional-singleton shape, and the same reason, as
//! `core/session_worktree.zig` and `core/worktree_isolation.zig`: the value is
//! a property of the PROCESS, it is known in `main.zig` before any runtime
//! exists, and the alternative is threading it through every `HookContext`
//! construction in the tree. Fixed storage rather than an allocation, because
//! it lives for the whole process and a never-freed heap string is
//! indistinguishable from a leak to the test allocator's leak check.

const std = @import("std");
const repo_root = @import("repo_root.zig");

var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
var dir_len: usize = 0;

/// Pin the directory the session started in, unless one is already pinned.
///
/// "unless already pinned" is the whole contract: `--worktree` pins the launch
/// directory before it rewrites the session's cwd to the worktree, and the
/// general startup path pins the resolved cwd afterwards. Whichever runs
/// first is the one that describes where the session started, so the second
/// call must not overwrite it. An empty or over-long path pins nothing, so
/// `get` keeps reporting null rather than a truncated directory.
pub fn pinStartDir(dir: []const u8) void {
    if (dir_len != 0) return;
    if (dir.len == 0 or dir.len > dir_buf.len) return;
    @memcpy(dir_buf[0..dir.len], dir);
    dir_len = dir.len;
}

/// The directory the session started in, or null when nothing pinned one
/// (every test harness, and any entry point that never reaches `main.zig`'s
/// startup) -- in which case callers derive the project directory from the
/// cwd they were handed, exactly as they did before this module existed.
pub fn startDir() ?[]const u8 {
    if (dir_len == 0) return null;
    return dir_buf[0..dir_len];
}

/// Forget the pin. Only tests do this: a session starts once.
pub fn reset() void {
    dir_len = 0;
}

/// What `${CLAUDE_PROJECT_DIR}` / `$CLAUDE_PROJECT_DIR` expands to: the repo
/// root of the directory the session STARTED in, falling back to that
/// directory itself when it is not in a git work tree (or git is
/// unavailable). `cwd` is used only when nothing pinned a start directory --
/// every test harness, and any entry point that never reaches `main.zig`'s
/// startup. Caller owns the returned slice.
///
/// Every reader of the variable goes through here, which is the only way the
/// hook environment and a skill's expanded `allowed-tools` rules can be made
/// to name the same directory. The repo-root question itself goes through
/// `core/repo_root.zig`'s memo, so this is also the root `trust` and the
/// `.claude/` lookups resolved against for the same directory.
pub fn resolve(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const base = startDir() orelse cwd;
    if (try repo_root.find(allocator, base)) |root| return root;
    return allocator.dupe(u8, base);
}

const testing = std.testing;

test "bench-r19: the first pin wins and is what later callers read" {
    defer reset();
    reset();
    try testing.expect(startDir() == null);

    pinStartDir("/repo/work");
    try testing.expectEqualStrings("/repo/work", startDir().?);

    // The session started where it started: entering a worktree later must
    // not move the project directory with it.
    pinStartDir("/tmp/wtcwd-dir");
    try testing.expectEqualStrings("/repo/work", startDir().?);

    reset();
    try testing.expect(startDir() == null);
}

test "bench-r19: an empty or over-long start dir pins nothing" {
    defer reset();
    reset();
    pinStartDir("");
    try testing.expect(startDir() == null);

    var huge: [std.fs.max_path_bytes + 1]u8 = @splat('x');
    pinStartDir(&huge);
    try testing.expect(startDir() == null);
}
