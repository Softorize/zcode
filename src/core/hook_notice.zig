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
//! and `hook_events.zig` have one: there is exactly one front end at a time,
//! and the structured consumer (the stream-json output layer) is the one that
//! wants the note as a typed line rather than as text.
//!
//! But a notice with nobody subscribed must NOT be dropped. That is the whole
//! difference between this channel and the other two: a permission denial is
//! also shown by the approval UI and a hook lifecycle event is an
//! observability extra, whereas `systemMessage` has no second route to the
//! human -- so an unsubscribed drop would turn a documented field into a
//! silent no-op in every front end but one. `--output-format stream-json`
//! installs a listener and renders the note as a `system`/`info` line; the
//! interactive REPL, `--output-format text` and `--output-format json` install
//! nothing, and for them the `fallback` writes the note to stderr. stderr is
//! the right channel for all three: the answer goes to stdout (as prose, or as
//! the one JSON object a `json` run emits, which a note cannot be added to
//! without corrupting it), and an operator-facing warning belongs beside it,
//! not in it. A front end that would rather render the note itself installs a
//! listener, which takes precedence.
//!
//! The channel still cannot affect the hook run that produced it: delivery is
//! best-effort and every write error is swallowed.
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
const std_io = @import("std_io.zig");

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

/// The delivery of last resort: one line on stderr, for every front end that
/// has not installed a listener of its own (the interactive REPL,
/// `--output-format text`, `--output-format json`).
///
/// Prefixed with the hook event, because "which of my hooks is telling me
/// this" is the first question an operator asks of a warning they did not ask
/// for, and the sync runner always has the canonical name to hand. Write
/// errors are swallowed: a hook's note must never be able to fail the hook run
/// that produced it.
/// Written with `writeAll` and not `print`, deliberately: `std_io`'s formatted
/// print renders into a 4096-byte fixed buffer, and a `systemMessage` is capped
/// at the documented 10,000 characters -- so a long warning would have failed
/// to format and been swallowed by the `catch`, which is the silent drop this
/// fallback exists to prevent.
pub fn writeToStderr(notice: Notice) void {
    const w = std_io.stderrWriter();
    if (notice.hook_event.len > 0) {
        w.writeAll("[") catch {};
        w.writeAll(notice.hook_event) catch {};
        w.writeAll(" hook] ") catch {};
    } else {
        w.writeAll("[hook] ") catch {};
    }
    w.writeAll(notice.message) catch {};
    w.writeAll("\n") catch {};
}

/// A fallback that discards the note. Only for tests, and for a caller that
/// has genuinely taken delivery another way -- production code installs a
/// listener instead, so that there is always exactly one audience.
pub fn discard(_: Notice) void {}

/// Process-global emitter. Guarded by a mutex because a tool call dispatched
/// on a background sub-agent thread can run a hook while the main loop is
/// installing or clearing the listener.
pub const Emitter = struct {
    listener: ?Listener = null,
    /// Where a note goes when `listener` is null. Defaults to stderr rather
    /// than to nothing, so `systemMessage` is never a silent no-op: see the
    /// module header for why this channel differs from `permission_events`
    /// and `hook_events` on exactly this point.
    fallback: Listener = writeToStderr,
    mutex: std.Io.Mutex = .init,

    /// Install (or clear, with null) the listener.
    pub fn setListener(self: *Emitter, listener: ?Listener) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        self.listener = listener;
    }

    /// Point the unsubscribed path somewhere other than stderr.
    pub fn setFallback(self: *Emitter, fallback: Listener) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        self.fallback = fallback;
    }

    /// Broadcast one note: to the installed listener, or -- when none is
    /// installed -- to `fallback`, which writes it to stderr by default.
    ///
    /// A no-op only for an empty message: a hook that printed
    /// `"systemMessage": ""` has nothing to tell anybody and must not produce
    /// a blank line on the wire or on stderr.
    pub fn emit(self: *Emitter, notice: Notice) void {
        if (notice.message.len == 0) return;
        self.mutex.lockUncancelable(rt.io);
        const sink = self.listener orelse self.fallback;
        self.mutex.unlock(rt.io);
        sink(notice);
    }
};

pub var instance: Emitter = .{};

/// Drop the listener so one test's sink cannot bleed into the next, and park
/// the unsubscribed path on `discard` so a test that exercises `emit` does not
/// write to the test runner's stderr. A test that means to assert the
/// FALLBACK's behaviour installs its own with `setFallback`.
pub fn resetForTest() void {
    instance.setListener(null);
    instance.setFallback(discard);
}

const testing = std.testing;

test "hook_notice: with nobody subscribed a note still goes somewhere" {
    // Regression (bench-r17 r2): the sink shipped with ONE subscriber, which
    // `sdk/headless.zig` installs only for `--output-format stream-json`. So
    // in the interactive REPL and in headless `text`/`json` a hook's
    // `systemMessage` -- "Warning message shown to the user" -- reached
    // nothing at all, which for a hook that previously had its message
    // appended to history is a field that went from observable to inert.
    //
    // The default for an unsubscribed emitter is therefore the stderr writer,
    // not a drop. Asserted on a FRESH emitter, because `resetForTest` parks
    // the fallback on `discard` to keep the suite's stderr clean.
    const fresh: Emitter = .{};
    try testing.expect(fresh.listener == null);
    try testing.expect(fresh.fallback == writeToStderr);

    // And `emit` really routes through it when no listener is installed.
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
    resetForTest();
    defer resetForTest();
    instance.setFallback(Capture.onNotice);

    instance.emit(.{ .hook_event = "SessionStart", .message = "heads up" });
    try testing.expectEqual(@as(usize, 1), Capture.count);
    try testing.expectEqualStrings("SessionStart", Capture.last_event);
    try testing.expectEqualStrings("heads up", Capture.last_message);

    // An empty message is still not a note, on this path too.
    instance.emit(.{ .hook_event = "SessionStart", .message = "" });
    try testing.expectEqual(@as(usize, 1), Capture.count);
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

test "hook_notice: an installed listener takes precedence over the fallback" {
    resetForTest();
    defer resetForTest();

    const Counts = struct {
        var listened: usize = 0;
        var fell_back: usize = 0;
        fn onListen(_: Notice) void {
            listened += 1;
        }
        fn onFallback(_: Notice) void {
            fell_back += 1;
        }
    };
    Counts.listened = 0;
    Counts.fell_back = 0;

    instance.setFallback(Counts.onFallback);
    instance.setListener(Counts.onListen);
    instance.emit(.{ .hook_event = "Stop", .message = "subscribed" });
    try testing.expectEqual(@as(usize, 1), Counts.listened);
    try testing.expectEqual(@as(usize, 0), Counts.fell_back);

    // Uninstalling hands delivery back to the fallback rather than silencing
    // the channel -- which is what a run that has finished its stream-json
    // output, or a front end that never subscribed, actually needs.
    instance.setListener(null);
    instance.emit(.{ .hook_event = "Stop", .message = "unsubscribed" });
    try testing.expectEqual(@as(usize, 1), Counts.listened);
    try testing.expectEqual(@as(usize, 1), Counts.fell_back);
}
