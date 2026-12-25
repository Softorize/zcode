const std = @import("std");

/// Standard tool-use rejection / cancellation message strings. Each one
/// tells the model plainly what happened and what to do next. Using a
/// generic "Cancelled by user." (zcode's previous default) left the
/// model to guess -- sometimes it retried the rejected tool, sometimes
/// it asked "should I continue?", sometimes it just stopped.
///
/// Provenance: these strings were originally ported from
/// claude-code-main/src/utils/messages.ts. On 2026-12-24 the prose
/// messages (cancel, reject, subagent reject, plan rejection, denial
/// guidance, auto/dontAsk rejection) were replaced with original zcode
/// text written from a functional description of each; see
/// PROVENANCE.md. The two bracketed interrupt markers and the missing
/// tool-result placeholder are kept as they were: they are transcript
/// markers that session files and resume logic match on.
/// Inserted into the assistant transcript when the user pressed
/// Ctrl-C / ESC during model streaming or before a tool call ran.
pub const INTERRUPT_MESSAGE = "[Request interrupted by user]";

/// Variant for the case where the interrupt landed mid-tool-call,
/// so the model knows the tool result will not arrive.
pub const INTERRUPT_MESSAGE_FOR_TOOL_USE = "[Request interrupted by user for tool use]";

/// Returned to the model when the user cancelled an interactive
/// approval prompt (chose "no" or pressed ESC). Tells the model to
/// stop the current plan and wait for further direction. Saying
/// "do not retry it in another form" outright matters: without it the
/// model often retries the rejected tool with a slightly different
/// argument shape.
pub const CANCEL_MESSAGE = "The user has declined this action for now. Stop here, do not retry it in another form, and wait for the user's next instruction.";

/// Returned to the model when an approval was outright denied (not
/// just cancelled). Spells out that a rejected Edit left the file
/// unchanged -- the model can't assume the rejected tool's
/// side-effects happened.
pub const REJECT_MESSAGE = "The user rejected this tool call, so it did not run: a rejected file edit, for example, left the file unchanged. Stop here and wait for the user's next instruction.";

/// Same as REJECT_MESSAGE but with a trailing prefix where the
/// caller appends the user's free-text reason for the denial. The
/// model uses the reason verbatim to decide a workaround.
pub const REJECT_MESSAGE_WITH_REASON_PREFIX = "The user rejected this tool call, so it did not run: a rejected file edit, for example, left the file unchanged. The user's note on what to do instead:\n";

/// Variant returned to subagents (AgentRun children) when permission
/// was denied. Subagents can't escalate to the user, so the message
/// nudges them to try a different approach within the parent's
/// constraints rather than blocking on user input.
pub const SUBAGENT_REJECT_MESSAGE = "This tool call was not permitted, so it did not run: a refused file edit, for example, left the file unchanged. Find another way to finish the task, or report that this limit stopped you.";

/// Subagent rejection with a free-text reason from the parent
/// approval policy.
pub const SUBAGENT_REJECT_MESSAGE_WITH_REASON_PREFIX = "This tool call was not permitted, so it did not run: a refused file edit, for example, left the file unchanged. The user's note:\n";

/// Used when the user rejected a /plan in plan mode and chose to
/// stay in planning rather than execute. The full rejected plan is
/// appended after this prefix so the model can revise.
pub const PLAN_REJECTION_PREFIX = "The user turned down the proposed plan and is staying in plan mode, so do not start implementing it.\n\nRejected plan:\n";

/// Workaround guidance attached to denial messages so the model
/// knows it can try alternate tools (e.g. head instead of cat) but
/// must not bypass the intent of the denial.
pub const DENIAL_WORKAROUND_GUIDANCE = "You may reach the same goal with another tool that fits it just as naturally, such as head in place of cat. Do not use a tool to get around what the denial is for, such as running unrelated actions through a test command. If the task cannot be done without this permission, stop, tell the user what you were trying to do and why it needs the permission, and let them decide.";

/// Synthetic tool_result content inserted when a tool_use block has
/// no matching tool_result (the executor crashed, the user killed
/// the process mid-call, etc). Used by the conversation-pairing
/// pass that reconstructs broken transcripts. Exported so any HFI
/// submission path can reject payloads containing it -- the
/// placeholder satisfies pairing structurally but its content is
/// fake.
pub const SYNTHETIC_TOOL_RESULT_PLACEHOLDER = "[Tool result missing due to internal error]";

/// Prefix used to mark classifier-denial messages so the UI can
/// render them concisely instead of dumping the whole rejection
/// message into the transcript.
pub const AUTO_MODE_REJECTION_PREFIX = "The permission classifier refused this action. Reason: ";

/// Build "<tool> is not permitted for this call. <guidance>".
/// Returns an allocated string the caller owns. Plays the role of the
/// reference's AUTO_REJECT_MESSAGE function at messages.ts:234.
pub fn buildAutoRejectMessage(allocator: std.mem.Allocator, tool_name: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s} is not permitted for this call. {s}",
        .{ tool_name, DENIAL_WORKAROUND_GUIDANCE },
    );
}

/// Build the "don't ask mode" variant. Same shape as
/// buildAutoRejectMessage but with an extra clause explaining
/// the global mode setting so the model doesn't retry.
pub fn buildDontAskRejectMessage(allocator: std.mem.Allocator, tool_name: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s} is not permitted for this call: zcode is running in dontAsk mode, so nobody will be asked to approve it. {s}",
        .{ tool_name, DENIAL_WORKAROUND_GUIDANCE },
    );
}

/// Build a rejection message with the user's free-text reason
/// appended. Returns an allocated copy.
pub fn buildRejectWithReason(allocator: std.mem.Allocator, reason: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ REJECT_MESSAGE_WITH_REASON_PREFIX, reason });
}

/// Cheap classifier-denial check used by the transcript renderer to
/// fold long rejection messages into a one-line summary.
pub fn isClassifierDenial(content: []const u8) bool {
    return std.mem.startsWith(u8, content, AUTO_MODE_REJECTION_PREFIX);
}

const testing = std.testing;

test "INTERRUPT_MESSAGE keeps the transcript marker bytes" {
    try testing.expectEqualStrings("[Request interrupted by user]", INTERRUPT_MESSAGE);
    try testing.expectEqualStrings("[Request interrupted by user for tool use]", INTERRUPT_MESSAGE_FOR_TOOL_USE);
}

test "CANCEL_MESSAGE tells the model to stop, not retry, and wait" {
    try testing.expect(std.mem.indexOf(u8, CANCEL_MESSAGE, "Stop here") != null);
    try testing.expect(std.mem.indexOf(u8, CANCEL_MESSAGE, "do not retry") != null);
    try testing.expect(std.mem.indexOf(u8, CANCEL_MESSAGE, "wait for the user") != null);
}

test "REJECT_MESSAGE warns that side-effects did not happen" {
    try testing.expect(std.mem.indexOf(u8, REJECT_MESSAGE, "did not run") != null);
    try testing.expect(std.mem.indexOf(u8, REJECT_MESSAGE, "left the file unchanged") != null);
    try testing.expect(std.mem.indexOf(u8, REJECT_MESSAGE, "Stop here") != null);
}

test "buildAutoRejectMessage interpolates the tool name" {
    const msg = try buildAutoRejectMessage(testing.allocator, "Bash");
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.startsWith(u8, msg, "Bash is not permitted"));
    try testing.expect(std.mem.indexOf(u8, msg, "head in place of cat") != null);
}

test "buildDontAskRejectMessage mentions zcode by name" {
    const msg = try buildDontAskRejectMessage(testing.allocator, "WebFetch");
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.startsWith(u8, msg, "WebFetch is not permitted"));
    try testing.expect(std.mem.indexOf(u8, msg, "zcode is running in dontAsk mode") != null);
}

test "buildRejectWithReason appends the user's reason" {
    const msg = try buildRejectWithReason(testing.allocator, "I want to review it manually first");
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, REJECT_MESSAGE_WITH_REASON_PREFIX) != null);
    try testing.expect(std.mem.indexOf(u8, msg, "review it manually") != null);
}

test "isClassifierDenial detects the auto-mode prefix" {
    try testing.expect(isClassifierDenial(AUTO_MODE_REJECTION_PREFIX ++ "dangerous"));
    try testing.expect(!isClassifierDenial("Bash is not permitted for this call."));
    try testing.expect(!isClassifierDenial(""));
}
