//! P3 (PRD #534) hook lifecycle events. Encodes Claude Code's full set of
//! user-configurable hook events, their reference-exact names, which events can
//! block, and the exit-code disposition contract (0 ok / 2 blocking / other
//! user-error). Pure: no allocation, no IO.

const std = @import("std");

pub const Event = enum {
    pre_tool_use,
    post_tool_use,
    post_tool_use_failure,
    permission_request,
    permission_denied,
    session_start,
    session_end,
    user_prompt_submit,
    stop,
    stop_failure,
    pre_compact,
    post_compact,
    subagent_start,
    subagent_stop,
    /// hooks-permissions-03: parsed, dispatchable (`hooks.processDef` matches
    /// and runs a `TeammateIdle` def exactly like any other lifecycle event --
    /// see `hooks.zig`'s `.teammate_idle` branch), but DELIBERATELY DEFERRED
    /// rather than wired to a fabricated trigger: firing it requires a live
    /// in-process teammate idle/active run loop, which does not exist in
    /// production code today. `core/teammate.zig`'s `Teammate.setActive`/
    /// `setIdle` are the pure state-machine transitions such a loop would
    /// call, but nothing outside that module's own tests constructs a
    /// `Teammate` or calls them (`swarm-tasks-13`, cited in
    /// `tools/team.zig`'s `signalTeammateAbort` doc comment, is the tracked,
    /// not-yet-landed work that would add that loop -- today's teammates are
    /// mailbox-file-addressed, not live in-process threads with observable
    /// idle/active state). Wiring a real `TeammateIdle` firing point belongs
    /// with that loop, not with hook dispatch: when it lands, call
    /// `hooks.runEvent(alloc, .{.event = .teammate_idle, .cwd = ..., .teammate_name = tm.name, .team_name = tm.team})`
    /// from the point the loop calls `tm.setIdle()`.
    teammate_idle,
    task_created,
    task_completed,
    setup,
    config_change,
    instructions_loaded,
    cwd_changed,
    file_changed,
    worktree_create,
    worktree_remove,
    notification,
    elicitation,
    elicitation_result,
    // hooks-permissions-04: six more reference events that were missing from
    // the enum entirely (not merely unwired). `post_tool_batch` fires once
    // after a turn's full batch of parallel tool calls has resolved, before
    // the next model request (distinct from `post_tool_use`, which fires per
    // tool and may run concurrently). The other five round out the reference's
    // canonical `Coe` event list so a settings.json hook configured under any
    // of these keys is parsed rather than silently dropped by `fromName`.
    post_tool_batch,
    /// Fires before a shell command injected into a slash-command or skill
    /// body (the `` !`cmd` `` form) runs, and can block it -- the gate for the
    /// one place where rendering a body executes something. See
    /// `core/command_shell_refs.zig`. Carries a tool payload (`tool_name` is
    /// "Bash", `tool_input` the command string) so a matcher like `Bash(git
    /// *)` selects on the command itself.
    pre_skill_shell_command,
    user_prompt_expansion,
    pre_model_switch,
    post_model_switch,
    directory_added,
    message_display,
};

/// Reference-exact PascalCase event name as used in settings.json keys.
pub fn canonicalName(e: Event) []const u8 {
    return switch (e) {
        .pre_tool_use => "PreToolUse",
        .post_tool_use => "PostToolUse",
        .post_tool_use_failure => "PostToolUseFailure",
        .permission_request => "PermissionRequest",
        .permission_denied => "PermissionDenied",
        .session_start => "SessionStart",
        .session_end => "SessionEnd",
        .user_prompt_submit => "UserPromptSubmit",
        .stop => "Stop",
        .stop_failure => "StopFailure",
        .pre_compact => "PreCompact",
        .post_compact => "PostCompact",
        .subagent_start => "SubagentStart",
        .subagent_stop => "SubagentStop",
        .teammate_idle => "TeammateIdle",
        .task_created => "TaskCreated",
        .task_completed => "TaskCompleted",
        .setup => "Setup",
        .config_change => "ConfigChange",
        .instructions_loaded => "InstructionsLoaded",
        .cwd_changed => "CwdChanged",
        .file_changed => "FileChanged",
        .worktree_create => "WorktreeCreate",
        .worktree_remove => "WorktreeRemove",
        .notification => "Notification",
        .elicitation => "Elicitation",
        .elicitation_result => "ElicitationResult",
        .post_tool_batch => "PostToolBatch",
        .pre_skill_shell_command => "PreSkillShellCommand",
        .user_prompt_expansion => "UserPromptExpansion",
        .pre_model_switch => "PreModelSwitch",
        .post_model_switch => "PostModelSwitch",
        .directory_added => "DirectoryAdded",
        .message_display => "MessageDisplay",
    };
}

/// Parse a settings.json event key (PascalCase) into an Event. Unknown -> null.
pub fn fromName(name: []const u8) ?Event {
    inline for (@typeInfo(Event).@"enum".field_values) |v| {
        const e: Event = @fromBackingInt(@intCast(v));
        if (std.mem.eql(u8, name, canonicalName(e))) return e;
    }
    return null;
}

/// True when exit code 2 from this event blocks the operation / continues the
/// turn (the reference's "blocking error" events). Observability-only events
/// (StopFailure, InstructionsLoaded, notifications) ignore exit code 2.
///
/// `PermissionRequest` is deliberately absent: the exit-code table says exit 2
/// is "Not read as a decision" on that event, and that a hook grants or denies
/// through the `decision` object instead. Treating exit 2 as a block there also
/// swallowed `onFailure: "block"` -- the blocking path short-circuits ahead of
/// the failure path, so the documented "a failure ... denies the request" never
/// ran for the one exit code most likely to produce it.
pub fn isBlockingCapable(e: Event) bool {
    return switch (e) {
        .pre_tool_use,
        .post_tool_use,
        .pre_skill_shell_command,
        .user_prompt_submit,
        // The exit-code table's UserPromptExpansion row reads "Yes | Blocks
        // the expansion", and the event's own section adds that "A hook that
        // blocks by exiting 2 routes the same way as `reason`". Without this
        // arm `interpretExit` downgraded exit 2 to a user error, so the
        // cheapest possible gate -- `exit 2` from a two-line shell script --
        // let the command body through anyway.
        .user_prompt_expansion,
        .stop,
        .pre_compact,
        .subagent_stop,
        .teammate_idle,
        .task_created,
        .task_completed,
        .elicitation,
        .elicitation_result,
        => true,
        else => false,
    };
}

/// Does this event add a hook's PLAIN (non-JSON) stdout to the model's context?
///
/// From the exit-code table in the hooks docs: on exit 0 "Stdout is parsed as
/// JSON if it is a single JSON object. Otherwise it is plain text, which
/// UserPromptSubmit, UserPromptExpansion, SessionStart, and PostModelSwitch add
/// as context." Every other event's plain stdout is shown to the user in
/// transcript mode only and never reaches the model.
///
/// This is the cheapest possible hook to write -- `echo "the deploy window
/// closes at 16:00"` -- and the one the docs lead with, so an implementation
/// that only honours the explicit `hookSpecificOutput.additionalContext` form
/// drops the documented common case on the floor.
pub fn addsPlainStdoutAsContext(e: Event) bool {
    return switch (e) {
        .user_prompt_submit,
        .user_prompt_expansion,
        .session_start,
        .post_model_switch,
        => true,
        else => false,
    };
}

pub const Disposition = enum { ok, block, user_error };

/// Interpret a hook process exit code for an event. 0 -> ok; 2 -> block (only
/// for blocking-capable events); anything else -> user_error (stderr to user,
/// operation continues).
pub fn interpretExit(e: Event, code: u8) Disposition {
    if (code == 0) return .ok;
    if (code == 2 and isBlockingCapable(e)) return .block;
    return .user_error;
}

const testing = std.testing;

test "every event round-trips name <-> enum" {
    inline for (@typeInfo(Event).@"enum".field_values) |v| {
        const e: Event = @fromBackingInt(@intCast(v));
        try testing.expectEqual(e, fromName(canonicalName(e)).?);
    }
}

test "canonical names match the reference spelling" {
    try testing.expectEqualStrings("PreToolUse", canonicalName(.pre_tool_use));
    try testing.expectEqualStrings("UserPromptSubmit", canonicalName(.user_prompt_submit));
    try testing.expectEqualStrings("PostToolUseFailure", canonicalName(.post_tool_use_failure));
}

test "fromName rejects unknown" {
    try testing.expect(fromName("NotAnEvent") == null);
}

test "exit-code disposition honors blocking capability" {
    try testing.expectEqual(Disposition.ok, interpretExit(.pre_tool_use, 0));
    try testing.expectEqual(Disposition.block, interpretExit(.pre_tool_use, 2));
    // StopFailure is observability-only: exit 2 is not a block
    try testing.expectEqual(Disposition.user_error, interpretExit(.stop_failure, 2));
    // PermissionRequest: "Not read as a decision" -- the decision object is.
    try testing.expectEqual(Disposition.user_error, interpretExit(.permission_request, 2));
    try testing.expectEqual(Disposition.user_error, interpretExit(.pre_tool_use, 1));
}

test "only the four documented events add plain stdout as context" {
    try testing.expect(addsPlainStdoutAsContext(.user_prompt_submit));
    try testing.expect(addsPlainStdoutAsContext(.user_prompt_expansion));
    try testing.expect(addsPlainStdoutAsContext(.session_start));
    try testing.expect(addsPlainStdoutAsContext(.post_model_switch));

    try testing.expect(!addsPlainStdoutAsContext(.pre_tool_use));
    try testing.expect(!addsPlainStdoutAsContext(.post_tool_use));
    try testing.expect(!addsPlainStdoutAsContext(.session_end));
    try testing.expect(!addsPlainStdoutAsContext(.stop));
}
