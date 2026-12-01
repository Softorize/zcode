//! The one machine-readable way a built-in tool says "this result is an
//! error, not an answer".
//!
//! Tool handlers return `![]u8` -- a single string, with no separate error
//! flag -- so "the pattern was rejected" and "there is nothing here" arrived
//! at the model in the same slot, distinguishable only by prose. That is
//! exactly the failure the Grep docs call out by name: a rejected input
//! reported as "No files found" reads as *absence of the text*, and the model
//! stops looking for a symbol that is right there.
//!
//! Rather than widen every handler's signature, a tool that must report a
//! failure prefixes its output with `marker`. It is a line of its own in the
//! same `[key=value]` shape `tools/shell.zig` already uses for the
//! machine-readable facts inside its text (`[invalid_input=true]`,
//! `[moved_to_background=true]`, `[shell_result] {...}`), so nothing new has
//! to be taught to a reader of tool output -- and `isError` is the single
//! predicate anything rendering a tool result can use to set its error flag.
//!
//! Where it is read: `agent_tools.traceIsError` consults `isError` ahead of
//! every heuristic, and that verdict is what reaches the wire as a
//! `tool_result` block's `is_error` field (`core/wire_turn.addToolResult`) and
//! the headless stream's `tool_result` event. A tool that only *says* it
//! failed in prose gets neither.

const std = @import("std");

/// The marker line. Emitted as the FIRST line of an error result so a reader
/// does not have to scan the whole (possibly huge) output to classify it.
pub const marker = "[tool_error=true]";

/// True when `output` is a tool result that reported a failure.
pub fn isError(output: []const u8) bool {
    return std.mem.startsWith(u8, output, marker);
}

/// The result text with the marker line removed, for a caller that wants to
/// show the diagnostic without the machine-readable prefix. Borrowed.
pub fn withoutMarker(output: []const u8) []const u8 {
    if (!isError(output)) return output;
    return std.mem.trimStart(u8, output[marker.len..], "\n");
}

const testing = std.testing;

test "isError recognises only a leading marker" {
    try testing.expect(isError(marker ++ "\ngrep error: nope"));
    try testing.expect(!isError("no matches"));
    // Not a leading marker: a file whose CONTENTS happen to contain the
    // marker string must never be mistaken for a tool failure.
    try testing.expect(!isError("./a.txt:1:" ++ marker));
    try testing.expect(!isError(""));
}

test "withoutMarker strips the marker line and leaves plain output alone" {
    try testing.expectEqualStrings("grep error: nope", withoutMarker(marker ++ "\ngrep error: nope"));
    try testing.expectEqualStrings("no matches", withoutMarker("no matches"));
}
