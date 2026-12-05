//! The worktree THIS session is working in, and who created it.
//!
//! Two different things create a session's worktree, and only one of them can
//! take it away again:
//!
//!   * `git worktree add`, zcode's own default. `git worktree remove` undoes
//!     it.
//!   * a `WorktreeCreate` hook, which "replaces that default git behavior"
//!     (hooks, WorktreeCreate). git never knew about such a directory, so git
//!     cannot remove it: the paired `WorktreeRemove` hook is the only route,
//!     and "Hook exits 0: if the worktree's directory is still there, remove
//!     it yourself, because Claude Code doesn't fall back to git."
//!
//! So the exit path cannot be written from the `ExitWorktree` call alone. The
//! documented call shape is `{action, discard_changes?}` with NO path in it --
//! "Exits the current git worktree and returns to the original working
//! directory" (agent-sdk/typescript, ExitWorktree) -- and the hook event is
//! documented to carry "the path returned by WorktreeCreate as
//! `worktree_path` in the hook input" (hooks, WorktreeRemove). Both facts are
//! known at CREATION time and at no other point, so something has to remember
//! them. This module is that something.
//!
//! bench-r18: before it existed, `handleExitWorktree` demanded a `path`
//! argument the documented shape does not carry, and shelled out to `git
//! worktree remove` unconditionally -- which on a hook-created worktree is
//! the one thing the docs say Claude Code does not do. A `--worktree` run
//! whose `WorktreeCreate` hook made the directory therefore had no way to
//! release it: git refused a path it had never registered, so the
//! `WorktreeRemove` hook never ran and whatever the create hook allocated --
//! a branch, a container, a lease -- was leaked.
//!
//! Same transitional-singleton shape, and the same reason, as
//! `core/worktree_isolation.zig` next door: the binding is a property of the
//! PROCESS (`main.zig` creates the worktree before any runtime exists, and
//! every subagent's dispatch has to see the same answer), and the alternative
//! is threading a path and an enum through every `ToolExecContext`
//! construction in the tree. Storage is a fixed buffer rather than an
//! allocation, because the value lives for the whole process and a
//! never-freed heap string is indistinguishable from a leak to the test
//! allocator's leak check.
//!
//! Deliberately NOT merged into `worktree_isolation.zig`: that module answers
//! "which checkout may this session not touch", a question about ENFORCEMENT
//! that is live for every tool call, and it is armed only for `--worktree`
//! without `--tmux`. This one answers "what did we create, and how do we give
//! it back", a question about LIFECYCLE that one tool asks once. The two
//! happen to be installed from the same few lines of `main.zig` and have no
//! other overlap.

const std = @import("std");

/// What created this session's worktree, which decides what can remove it.
pub const Origin = enum {
    /// `git worktree add` -- zcode's own default. `git worktree remove`
    /// undoes it, and no `WorktreeRemove` hook fires: that event is
    /// documented to run "when Claude Code cleans up a worktree that your
    /// `WorktreeCreate` hook created".
    git,
    /// A `WorktreeCreate` hook returned the path. The `WorktreeRemove` hook
    /// is the removal route; git is not a fallback for one git never knew.
    hook,
};

var path_buf: [std.fs.max_path_bytes]u8 = undefined;
var path_len: usize = 0;
var origin_kind: Origin = .git;
/// Bumped by every `install` and every `clear`. See `generation`.
var binding_generation: u32 = 0;

/// Record the worktree this session is working in. Called once from
/// `main.zig` for `--worktree`, and again by the `EnterWorktree` tool when
/// the model moves the session into one mid-run -- "A session becomes
/// isolated when you start it with `--worktree` but not `--tmux`, or Claude
/// moves it with `EnterWorktree`", and either route has to leave something
/// for `ExitWorktree` to exit.
///
/// A second install replaces the first: a session is in one worktree at a
/// time, and the `EnterWorktree` that moved it is the one that owns it now.
/// An empty or over-long path records nothing, so `active` stays false rather
/// than reporting a truncated directory nothing should be asked to delete.
pub fn install(worktree_path: []const u8, kind: Origin) void {
    if (worktree_path.len == 0 or worktree_path.len > path_buf.len) return;
    @memcpy(path_buf[0..worktree_path.len], worktree_path);
    path_len = worktree_path.len;
    origin_kind = kind;
    binding_generation +%= 1;
}

/// A counter that changes whenever the binding does.
///
/// `path()` borrows module storage, so a caller cannot hold the OLD value
/// across a call that might `install` or `clear` -- the bytes behind its slice
/// are overwritten in place. This is how such a caller asks "did that change
/// the binding?" without copying a path out first:
/// `agent_runtime.executeToolCallDispatch` reads it either side of an
/// `EnterWorktree`/`ExitWorktree` call, and only moves the session's working
/// directory when it moved. Without that, an `ExitWorktree` that found no
/// worktree to exit -- a no-op that still returns a result -- would have
/// snapped `shell_cwd` back to the launch directory out from under an earlier
/// `cd`.
pub fn generation() u32 {
    return binding_generation;
}

/// The worktree this session is in, or null when it is in none. Borrows
/// module storage, so the slice is valid for the rest of the process -- until
/// a `clear` or a second `install`, both of which only one tool call makes.
pub fn path() ?[]const u8 {
    if (path_len == 0) return null;
    return path_buf[0..path_len];
}

/// What created it, or null when there is no session worktree.
pub fn origin() ?Origin {
    if (path_len == 0) return null;
    return origin_kind;
}

/// True when this session has a worktree to exit.
pub fn active() bool {
    return path_len != 0;
}

/// Forget the binding: the session is no longer working in a worktree.
/// Called by `ExitWorktree` on both arms -- `remove` deleted it, and `keep`
/// "leaves the worktree and branch on disk" while the session stops treating
/// it as the active one, so a second `ExitWorktree` has nothing left to exit.
pub fn clear() void {
    // Clearing nothing is not a change: `generation` has to stay still, or an
    // `ExitWorktree` with no worktree to exit would look like a move.
    const had_one = path_len != 0;
    path_len = 0;
    origin_kind = .git;
    if (had_one) binding_generation +%= 1;
}

/// Test-only alias for `clear`, named like `worktree_isolation.reset` so a
/// case that installs module state can undo it and cases cannot contaminate
/// each other.
pub fn reset() void {
    clear();
}

const testing = std.testing;

test "bench-r18: session worktree records the path and its origin" {
    defer reset();
    reset();
    try testing.expect(!active());
    try testing.expect(path() == null);
    try testing.expect(origin() == null);

    install("/tmp/wt-a", .hook);
    try testing.expect(active());
    try testing.expectEqualStrings("/tmp/wt-a", path().?);
    try testing.expectEqual(Origin.hook, origin().?);

    // A second install replaces: one session, one worktree.
    install("/tmp/wt-b", .git);
    try testing.expectEqualStrings("/tmp/wt-b", path().?);
    try testing.expectEqual(Origin.git, origin().?);

    clear();
    try testing.expect(!active());
    try testing.expect(path() == null);
}

test "bench-r18: an empty or over-long worktree path records nothing" {
    defer reset();
    reset();
    install("", .hook);
    try testing.expect(!active());

    var huge: [std.fs.max_path_bytes + 1]u8 = @splat('x');
    install(&huge, .hook);
    try testing.expect(!active());
}
