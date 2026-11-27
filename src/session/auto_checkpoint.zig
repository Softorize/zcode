//! Automatic pre-edit checkpointing (repl-slash-01 / sessions-memory-06).
//!
//! `/rewind`'s "restore code" option, and `/session restore`, can only roll the
//! working tree back to a checkpoint that exists. Until this module, the only
//! things that ever wrote one were the two explicit user commands
//! (`/session checkpoint` and `zcode session checkpoint`), so for anyone who
//! had never typed those by hand the code-restore option was dead: it reported
//! "no checkpoint found to restore code from; rewound the conversation only."
//!
//! A checkpoint is now taken automatically, at most once per turn, the first
//! time that turn is about to run a tool that can change files on disk. That
//! is the point where a restore point is worth its cost: read-only turns pay
//! nothing, and a turn that edits ten files pays for one snapshot, not ten.
//!
//! The checkpoint records the history index of the user prompt that opened the
//! turn, so `/rewind` can resolve "the prompt I picked" to "the workspace as
//! it was before that prompt" instead of silently restoring the newest
//! checkpoint (see `handleRewindToHistoryIndexWithCode`).
//!
//! Shape of the state: the arm/disarm pair is process-global rather than
//! threaded through `ToolExecContext` -> `ToolExecutionRequest` -> each tool,
//! matching the existing `core/runtime.zig` singleton convention in this tree.
//! `cwd` and `session_id` are COPIED into fixed buffers rather than borrowed,
//! because the runtime's `session_id` is reallocated by a restore and the
//! borrow would dangle.

const std = @import("std");
const bundles = @import("bundles.zig");
const store_mod = @import("store.zig");
const env = @import("../core/env.zig");
const bash_security = @import("../tools/bash_security.zig");
const arg_parse = @import("../tools/arg_parse.zig");

/// Label every automatic checkpoint carries. Also the prune key: only
/// checkpoints the agent wrote itself are pruned, never a user's manual one.
pub const auto_label = "auto";

/// How many automatic checkpoints a session keeps. Older ones are deleted
/// oldest-first so per-turn snapshots stay bounded on disk.
pub const max_auto_checkpoints: usize = 20;

const max_cwd_bytes = 1024;
const max_session_id_bytes = 128;

const Armed = struct {
    store: *store_mod.Store,
    cwd_buf: [max_cwd_bytes]u8 = undefined,
    cwd_len: usize = 0,
    session_buf: [max_session_id_bytes]u8 = undefined,
    session_len: usize = 0,
    history_index: usize = 0,
    /// Set before the save runs, so a failing save is not retried on every
    /// subsequent tool call in the same turn.
    attempted: bool = false,

    fn cwd(self: *const Armed) []const u8 {
        return self.cwd_buf[0..self.cwd_len];
    }

    fn sessionId(self: *const Armed) []const u8 {
        return self.session_buf[0..self.session_len];
    }
};

var armed: ?Armed = null;

/// `ZCODE_AUTO_CHECKPOINT=0|false|off|no` opts out. On by default: the whole
/// point of the feature is that the safety net is there without being asked
/// for.
pub fn enabled() bool {
    const raw = env.getenv("ZCODE_AUTO_CHECKPOINT") orelse return true;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return true;
    for ([_][]const u8{ "0", "false", "off", "no" }) |off| {
        if (std.ascii.eqlIgnoreCase(trimmed, off)) return false;
    }
    return true;
}

/// Open a turn. `history_index` is the index of the user prompt that started
/// it, which is what the rewind picker selects on. Oversized cwd/session id
/// (impossible in practice) simply leave the turn unarmed rather than
/// truncating to a wrong path.
pub fn arm(
    store: *store_mod.Store,
    cwd: []const u8,
    session_id: []const u8,
    history_index: usize,
) void {
    if (cwd.len == 0 or cwd.len > max_cwd_bytes) {
        armed = null;
        return;
    }
    if (session_id.len == 0 or session_id.len > max_session_id_bytes) {
        armed = null;
        return;
    }
    var next = Armed{ .store = store, .history_index = history_index };
    @memcpy(next.cwd_buf[0..cwd.len], cwd);
    next.cwd_len = cwd.len;
    @memcpy(next.session_buf[0..session_id.len], session_id);
    next.session_len = session_id.len;
    armed = next;
}

/// Close a turn. Idempotent.
pub fn disarm() void {
    armed = null;
}

pub fn isArmed() bool {
    return armed != null;
}

/// True when running `tool_name` with `tool_args` can change files in the
/// workspace, i.e. when a restore point is worth taking first.
///
/// Bash is classified by `bash_security.isMutatingCommand` -- the same
/// predicate `core/sandbox.zig` uses to decide whether a shell command is
/// read-only -- so `git status` costs nothing and `rm -rf build` does not slip
/// through. An unparseable Bash call is treated as mutating (fail safe: an
/// extra snapshot is cheap, a missing one is not).
pub fn isMutatingTool(tool_name: []const u8, tool_args: []const u8) bool {
    const file_mutators = [_][]const u8{
        "Write",           "write",
        "file_write",      "Edit",
        "edit",            "file_edit",
        "MultiEdit",       "multi_edit",
        "file_multi_edit", "NotebookEdit",
        "notebook_edit",   "Move",
        "move",            "Copy",
        "copy",            "Delete",
        "delete",          "GitApply",
        "git_apply",       "GitCommit",
        "git_commit",
    };
    for (file_mutators) |candidate| {
        if (std.mem.eql(u8, tool_name, candidate)) return true;
    }

    const bash_names = [_][]const u8{ "Bash", "bash", "shell" };
    for (bash_names) |candidate| {
        if (!std.mem.eql(u8, tool_name, candidate)) continue;
        // `tool_args` is the `k=v;k=v` text `core/parse_helpers.argsToKvText`
        // produces, not raw JSON.
        const command = arg_parse.getArg(tool_args, "command") orelse return true;
        if (bash_security.isMutatingCommand(command)) return true;
        // `getArg` stops at the first top-level `;`, so `cd sub; rm -rf out`
        // extracts only `cd sub`. Re-scan the whole payload so a mutation in
        // the dropped tail cannot slip past -- over-snapshotting costs one
        // cheap checkpoint, under-snapshotting costs the user's work.
        return bash_security.isMutatingCommand(tool_args);
    }

    return false;
}

/// Called immediately before a tool runs. A no-op unless a turn is armed, the
/// feature is enabled, the tool can change files, and this turn has not
/// already snapshotted. Never fails the tool call: a checkpoint that cannot be
/// written is a degraded safety net, not a reason to refuse the edit.
pub fn beforeTool(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    tool_args: []const u8,
) void {
    const state = &(armed orelse return);
    if (state.attempted) return;
    if (!enabled()) return;
    if (!isMutatingTool(tool_name, tool_args)) return;

    state.attempted = true;
    const store = state.store;
    const session_id = state.sessionId();
    var saved = bundles.saveCheckpointAt(
        allocator,
        store,
        state.cwd(),
        session_id,
        auto_label,
        state.history_index,
    ) catch return;
    saved.deinit(allocator);

    bundles.pruneAutoCheckpoints(allocator, store, session_id, auto_label, max_auto_checkpoints) catch {};
}

const testing = std.testing;

test "isMutatingTool: file writers are mutating, readers are not" {
    try testing.expect(isMutatingTool("Write", "file_path=a"));
    try testing.expect(isMutatingTool("Edit", ""));
    try testing.expect(isMutatingTool("MultiEdit", ""));
    try testing.expect(isMutatingTool("NotebookEdit", ""));
    try testing.expect(!isMutatingTool("Read", "file_path=a"));
    try testing.expect(!isMutatingTool("Grep", "pattern=x"));
    try testing.expect(!isMutatingTool("WebFetch", "url=http://example.com"));
    try testing.expect(!isMutatingTool("TodoWrite", "todos=[]"));
}

test "isMutatingTool: Bash is classified by the command, not the tool name" {
    // Args arrive as the `k=v;k=v` text parse_helpers.argsToKvText produces.
    try testing.expect(!isMutatingTool("Bash", "command=git status"));
    try testing.expect(!isMutatingTool("Bash", "command=ls -la"));
    try testing.expect(isMutatingTool("Bash", "command=rm -rf build"));
    try testing.expect(isMutatingTool("Bash", "command=echo hi > out.txt"));
    // A `;` hides the mutation from the single-key extractor; the whole-payload
    // re-scan still catches it.
    try testing.expect(isMutatingTool("Bash", "command=cd sub; rm -rf out"));
    // No parseable command at all: fail safe and snapshot.
    try testing.expect(isMutatingTool("Bash", "no-key-here"));
}

test "arm/disarm toggles the armed state and rejects an empty session id" {
    disarm();
    try testing.expect(!isArmed());
    var fake_store: store_mod.Store = undefined;
    arm(&fake_store, "/tmp/x", "sess-1", 3);
    try testing.expect(isArmed());
    disarm();
    try testing.expect(!isArmed());
    arm(&fake_store, "/tmp/x", "", 3);
    try testing.expect(!isArmed());
}

test "beforeTool is a no-op when nothing is armed" {
    disarm();
    beforeTool(testing.allocator, "Write", "{}");
    try testing.expect(!isArmed());
}
