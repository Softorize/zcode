//! Worktree isolation: the one place that knows whether THIS session is
//! isolated in a worktree, and which checkout that isolation protects.
//!
//! Docs (worktrees, "How Claude Code enforces isolation"): "While a session
//! is isolated in a worktree, Claude Code blocks the tool calls the checks
//! below define. A session becomes isolated when you start it with
//! `--worktree` but not `--tmux`, or Claude moves it with `EnterWorktree`."
//! The first of the four checks is the one this module exists to serve:
//! "**File edits**: Claude Code blocks an `Edit`, `Write`, or `NotebookEdit`
//! that targets a path in the main checkout."
//!
//! The isolation is a property of the PROCESS, not of one tool call or one
//! runtime: "The same enforcement covers every subagent Claude spawns from
//! the isolated session." So it is installed once, from `main.zig`, right
//! after the worktree is created, and read by `core/sandbox.zig`'s tool-path
//! gate wherever a call is judged -- including inside a sub-agent's own
//! `AgentRuntime` on another thread, which never sees `main.zig`'s locals.
//!
//! Same transitional-singleton shape as `core/restricted_mode.zig` and
//! `hooks.setEventObserver`, and for the same reason: the alternative is
//! threading one boolean and one path through every `ToolExecContext`
//! construction in the tree.
//!
//! Storage is a fixed buffer rather than an allocation, because the value
//! lives for the whole process and a never-freed heap string is
//! indistinguishable from a leak to the test allocator's leak check.

const std = @import("std");

var protected_buf: [std.fs.max_path_bytes]u8 = undefined;
var protected_len: usize = 0;
var isolated: bool = false;

/// Declare this session isolated in its worktree. `main_checkout` is the
/// checkout the session was launched from, the one tool calls are kept out
/// of; an empty value means there is none (a `WorktreeCreate` hook can create
/// a worktree for a launch directory that is in no repository), and then the
/// session is isolated with nothing to protect.
///
/// Idempotent and monotonic in the same direction the flag matters: a second
/// install replaces the protected path, and `reset` is test-only.
pub fn install(main_checkout: []const u8) void {
    isolated = true;
    const n = @min(main_checkout.len, protected_buf.len);
    @memcpy(protected_buf[0..n], main_checkout[0..n]);
    protected_len = n;
}

/// True when the session is isolated in a worktree.
pub fn active() bool {
    return isolated;
}

/// The main checkout an isolated session may not edit into, or null when the
/// session is not isolated or has no protected checkout.
pub fn protectedCheckout() ?[]const u8 {
    if (!isolated or protected_len == 0) return null;
    return protected_buf[0..protected_len];
}

/// The protected checkout as a one-element slice ready for
/// `sandbox.Bounds.out_of_bounds_dirs`, or an empty slice. The returned
/// pointer borrows module storage, so it is valid for the rest of the
/// process; the backing array is the caller's.
pub fn outOfBoundsDirs(storage: *[1][]const u8) []const []const u8 {
    const root = protectedCheckout() orelse return &.{};
    storage[0] = root;
    return storage[0..1];
}

/// Test-only: forget any installed isolation so cases cannot contaminate each
/// other through module state.
pub fn reset() void {
    isolated = false;
    protected_len = 0;
}

const testing = std.testing;

test "no isolation is installed by default" {
    reset();
    try testing.expect(!active());
    try testing.expect(protectedCheckout() == null);
}

test "install records the protected checkout" {
    reset();
    defer reset();
    install("/repo/main");
    try testing.expect(active());
    try testing.expectEqualStrings("/repo/main", protectedCheckout().?);

    var storage: [1][]const u8 = undefined;
    const dirs = outOfBoundsDirs(&storage);
    try testing.expectEqual(@as(usize, 1), dirs.len);
    try testing.expectEqualStrings("/repo/main", dirs[0]);
}

test "an isolated session with no repository has nothing to protect" {
    reset();
    defer reset();
    install("");
    try testing.expect(active());
    try testing.expect(protectedCheckout() == null);

    var storage: [1][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 0), outOfBoundsDirs(&storage).len);
}
