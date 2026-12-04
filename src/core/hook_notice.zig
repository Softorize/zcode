//! Process-wide "a hook has a note for the OPERATOR" broadcast.
//!
//! The documented carrier: "`systemMessage` | none | Warning message shown to
//! the user. In Agent SDK and `--output-format stream-json` output, it can
//! arrive as an `SDKInformationalMessage`" (hooks#json-output).
//!
//! Every word of that row points away from the model. A `systemMessage` is
//! shown to the *user*; the field that talks to Claude is
//! `additionalContext`, and the two are listed separately precisely so a hook
//! can warn an operator without steering the model. Before this sink existed
//! zcode had nowhere to put one, so both of its consumers put it in front of
//! the model instead: `agent_runtime.fireLifecycleHook` appended it to history
//! as a `.system` turn, and -- because the sync runner let a JSON object's raw
//! bytes fall through to `HookRunResult.output` -- a PostToolUse hook whose
//! only output was `{"systemMessage":"..."}` had that JSON appended to the
//! tool result the model reads. A warning meant for a human became an
//! instruction to Claude, which is the one place it must never land.
//!
//! A single registerable listener, for the same reason `permission_events.zig`
//! and `hook_events.zig` have one: the CLI has exactly one consumer (the SDK
//! output layer). A notice broadcast with nobody subscribed is dropped --
//! this is a message channel, and it must never be able to affect the hook
//! run that produced it.
//!
//! Deliberately NOT part of `hook_events.zig`. That module's three phases are
//! the `hook_started` / `hook_progress` / `hook_response` vocabulary gated
//! behind `--include-hook-events`; a `systemMessage` is documented for the
//! output FORMAT and not for that flag, the same way `permission_denied` and
//! `api_retry` are. Folding it in would have hidden every hook warning behind
//! an observability switch.
//!
//! An ASYNC hook's `systemMessage` does not come through here: "After the
//! background process exits, Claude Code delivers the `additionalContext` and
//! `systemMessage` fields from the hook's JSON response to Claude on the next
//! conversation turn ... Unlike a synchronous hook's `systemMessage`, neither
//! field is shown to you." So the background path keeps its own delivery and
//! only the synchronous runner emits here.
//!
//! Process-global mutable state follows the same install-once discipline as
//! `rt.io`; tests reset it via `resetForTest()`.

const std = @import("std");
const rt = @import("zcode_runtime");

/// One operator-facing note, exactly as the hook that printed it wrote it.
/// Both slices borrow from the hook runner's frame for the duration of the
/// listener call only; a listener that needs to retain them must copy.
pub const Notice = struct {
    /// The canonical event name the hook ran for ("PostToolUse"), so a
    /// consumer can say which hook is talking.
    hook_event: []const u8 = "",
    /// The hook's `systemMessage`, after the documented 10,000-character cap
    /// has been applied -- the cap is measured on the string, so capping
    /// after the broadcast would put the uncapped text on the wire.
    message: []const u8,
};

/// A registered notice listener. Single listener by design (see header).
pub const Listener = *const fn (Notice) void;

/// Process-global emitter. Guarded by a mutex because a tool call dispatched
/// on a background sub-agent thread can run a hook while the main loop is
/// installing or clearing the listener.
pub const Emitter = struct {
    listener: ?Listener = null,
    mutex: std.Io.Mutex = .init,

    /// Install (or clear, with null) the listener.
    pub fn setListener(self: *Emitter, listener: ?Listener) void {
        self.mutex.lock(rt.io) catch {};
        defer self.mutex.unlock(rt.io);
        self.listener = listener;
    }

    /// Broadcast one note. A no-op when nothing is subscribed, and for an
    /// empty message -- a hook that printed `"systemMessage": ""` has nothing
    /// to tell anybody and must not produce a blank line on the wire.
    pub fn emit(self: *Emitter, notice: Notice) void {
        if (notice.message.len == 0) return;
        self.mutex.lock(rt.io) catch {};
        const listener = self.listener;
        self.mutex.unlock(rt.io);
        if (listener) |l| l(notice);
    }
};

pub var instance: Emitter = .{};

/// Drop the listener so one test's sink cannot bleed into the next.
pub fn resetForTest() void {
    instance.setListener(null);
}

const testing = std.testing;

test "hook_notice: a broadcast with no listener is dropped" {
    resetForTest();
    defer resetForTest();
    instance.emit(.{ .hook_event = "PostToolUse", .message = "heads up" });
}

test "hook_notice: the installed listener receives the note" {
    resetForTest();
    defer resetForTest();

    const Capture = struct {
        var count: usize = 0;
        var last_event: []const u8 = "";
        var last_message: []const u8 = "";
        fn onNotice(notice: Notice) void {
            count += 1;
            last_event = notice.hook_event;
            last_message = notice.message;
        }
    };
    Capture.count = 0;
    instance.setListener(Capture.onNotice);

    instance.emit(.{ .hook_event = "PostToolUse", .message = "the bench hook has a note" });
    try testing.expectEqual(@as(usize, 1), Capture.count);
    try testing.expectEqualStrings("PostToolUse", Capture.last_event);
    try testing.expectEqualStrings("the bench hook has a note", Capture.last_message);

    // An empty message is not a note.
    instance.emit(.{ .hook_event = "PostToolUse", .message = "" });
    try testing.expectEqual(@as(usize, 1), Capture.count);
}
