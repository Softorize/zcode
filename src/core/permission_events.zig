//! Process-wide "a tool call was just refused" broadcast.
//!
//! The documented consumer: "With `--output-format stream-json`, denials
//! appear as `permission_denied` system messages, and the final result message
//! lists them in `permission_denials`." Those are two separate obligations.
//! The result envelope's `permission_denials` array is built from the finished
//! turn's tool traces (`sdk/headless.buildPermissionDenials`), which a
//! pipeline can only read once the run is over; this sink is what lets the
//! same refusal reach the wire as its own `system` line while the run is
//! still going.
//!
//! A single registerable listener, for the same reason `hook_events.zig` has
//! one: the CLI has exactly one consumer (the SDK output layer). An event
//! broadcast with nobody subscribed is dropped -- this is observability, and
//! it must never be able to affect the decision it reports.
//!
//! Deliberately NOT the `PermissionDenied` *hook* event. That is a hook a
//! user configures to react to a denial; this is a message zcode emits on its
//! own output stream. They are dispatched from the same place
//! (`agent_tools.notePermissionDenial`) because that is the one site every
//! refusal funnels through -- but they do not fire together, and that is the
//! point of the split. This channel fires for EVERY refusal; the hook fires
//! only for an auto-mode denial, because the docs exclude a deny rule, a
//! `PreToolUse` block and a declined dialog from it by name. The stream-json
//! `permission_denied` messages and the result envelope's
//! `permission_denials` list have no such exclusions.
//!
//! Process-global mutable state follows the same install-once discipline as
//! `rt.io`; tests reset it via `resetForTest()`.

const std = @import("std");
const rt = @import("zcode_runtime");

/// One refusal, exactly as the gate that produced it saw it. Every slice
/// borrows from the caller's frame for the duration of the listener call only;
/// a listener that needs to retain them must copy.
pub const Denial = struct {
    /// The tool the model asked for, under the name it was dispatched as.
    tool_name: []const u8,
    /// The call's arguments in zcode's internal `key=value` dialect. The SDK
    /// layer converts it to the JSON object the wire shape wants
    /// (`core/args_json.zig`), rather than this module inventing a second
    /// converter.
    tool_args: []const u8 = "",
    /// Why the call was refused -- the same text the model is handed as the
    /// tool result.
    reason: []const u8 = "",
    /// The permission mode in force when the call was refused.
    permission_mode: []const u8 = "",
};

/// A registered denial listener. Single listener by design (see header).
pub const Listener = *const fn (Denial) void;

/// Process-global emitter. Guarded by a mutex because a tool call dispatched
/// on a background sub-agent thread can be refused while the main loop is
/// installing or clearing the listener.
pub const Emitter = struct {
    listener: ?Listener = null,
    mutex: std.Io.Mutex = .init,

    /// Install (or clear, with null) the listener.
    pub fn setListener(self: *Emitter, listener: ?Listener) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        self.listener = listener;
    }

    /// Broadcast one refusal. A no-op when nothing is subscribed.
    pub fn emit(self: *Emitter, denial: Denial) void {
        self.mutex.lockUncancelable(rt.io);
        const listener = self.listener;
        self.mutex.unlock(rt.io);
        if (listener) |l| l(denial);
    }
};

pub var instance: Emitter = .{};

/// Drop the listener so one test's sink cannot bleed into the next.
pub fn resetForTest() void {
    instance.setListener(null);
}

const testing = std.testing;

// The listener signature is a bare fn pointer (no closure), so the test
// captures into module-global scratch state -- same plumbing as
// `hook_events.zig`'s tests.
const Capture = struct {
    var count: usize = 0;
    var last_tool_buf: [64]u8 = undefined;
    var last_tool_len: usize = 0;

    fn reset() void {
        count = 0;
        last_tool_len = 0;
    }

    fn onDenial(d: Denial) void {
        count += 1;
        const n = @min(d.tool_name.len, last_tool_buf.len);
        @memcpy(last_tool_buf[0..n], d.tool_name[0..n]);
        last_tool_len = n;
    }

    fn lastTool() []const u8 {
        return last_tool_buf[0..last_tool_len];
    }
};

test "permission_events: a subscribed listener sees each denial" {
    Capture.reset();
    resetForTest();
    defer resetForTest();

    instance.setListener(Capture.onDenial);
    instance.emit(.{ .tool_name = "Bash", .tool_args = "command=mkdir x", .reason = "denied" });
    try testing.expectEqual(@as(usize, 1), Capture.count);
    try testing.expectEqualStrings("Bash", Capture.lastTool());

    instance.emit(.{ .tool_name = "Write", .reason = "denied" });
    try testing.expectEqual(@as(usize, 2), Capture.count);
    try testing.expectEqualStrings("Write", Capture.lastTool());
}

test "permission_events: with no listener a denial is silently dropped" {
    Capture.reset();
    resetForTest();
    defer resetForTest();

    // The whole point: an unobserved denial must not panic and must not
    // record. A run with no stream-json consumer pays nothing.
    instance.emit(.{ .tool_name = "Bash", .reason = "denied" });
    try testing.expectEqual(@as(usize, 0), Capture.count);
}
