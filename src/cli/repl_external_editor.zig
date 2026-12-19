//! Starting the user's editor ($VISUAL, else $EDITOR, else vi) on the
//! terminal zcode runs in. Every place that opens an editor comes through
//! here: ctrl+g's prompt draft (`repl_prompt_editor.zig`), quick open and
//! global search's "open in editor" (`repl_quick_open.zig`), the transcript
//! viewer's `v` (`repl_overlay.zig`) and /keybindings (`repl_commands.zig`).
//!
//! An editor needs the terminal itself: its screen goes to stdout and its keys
//! come from stdin. Run with its output captured (as `std.process.run` does),
//! a terminal editor draws into a pipe nobody reads and waits for keys that
//! never come, and the REPL looks frozen until it is killed. Run while zcode
//! still holds the terminal -- raw mode, the alternate screen, the keyboard
//! protocol, mouse and bracketed-paste reporting -- it fights zcode for every
//! key. So `open`:
//!
//!   1. steps the full-screen session aside exactly as ctrl+z's suspend does:
//!      alternate screen left, raw mode (and with it the keyboard protocol)
//!      handed back;
//!   2. runs the editor through `/bin/sh -c` (so `$EDITOR` may carry its own
//!      arguments, as in `code --wait`) with stdin, stdout and stderr
//!      inherited, and waits for it;
//!   3. puts back the line discipline it found, discarding anything typed at
//!      the terminal while it belonged to the editor, re-enters raw mode and
//!      the alternate screen, and has the session repaint the whole frame --
//!      with a rose one-line notice in the status line when the editor could
//!      not start or did not exit cleanly.
//!
//! GUI editors: a command that hands the file to a window and returns at once
//! ("code", "open -e") comes straight back, which is what a file that stays on
//! disk wants (quick open, /keybindings). A draft that is read back the moment
//! the editor returns (ctrl+g) asks for `Wait.until_closed`, which gives the
//! editors that know how to wait their wait flag ("code" runs as
//! "code --wait"). A command that already waits ("code --wait") is left
//! alone, and blocks until the file is closed either way.

const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("../core/std_io.zig");
const env = @import("../core/env.zig");
const figures = @import("../core/figures.zig");
const wcwidth = @import("../core/wcwidth.zig");
const termios_safe = @import("../core/termios_safe.zig");
const repl_input = @import("repl_input.zig");
const repl_render = @import("repl_render.zig");
const repl_spinner = @import("repl_spinner.zig");

/// The full-screen session's hold on the terminal, registered by `repl.run`
/// for its lifetime. The terminal is a process-wide resource and the places
/// that start an editor (a slash command, an overlay) cannot reach the REPL's
/// frame, so the session is published here rather than threaded through them.
pub const Session = struct {
    raw_mode: *repl_input.TerminalRawMode,
    /// True while the alternate screen is entered.
    fullscreen_active: *bool,
    /// Repaints the whole frame once the terminal is back. Null outside the
    /// full-screen UI, where there is no frame to repaint.
    frame: ?Frame = null,
};

/// Paints the whole frame. `notice`, when set, is the one-line failure notice
/// the status line must show.
pub const Frame = struct {
    ctx: *anyopaque,
    repaint: *const fn (ctx: *anyopaque, notice: ?[]const u8) void,
};

var session: ?Session = null;

pub fn attach(s: Session) void {
    session = s;
}

pub fn detach() void {
    session = null;
}

/// $VISUAL beats $EDITOR beats `vi`. A blank value counts as unset.
pub fn pickEditor() []const u8 {
    if (env.getenv("VISUAL")) |value| {
        if (std.mem.trim(u8, value, " \t").len > 0) return std.mem.trim(u8, value, " \t");
    }
    if (env.getenv("EDITOR")) |value| {
        if (std.mem.trim(u8, value, " \t").len > 0) return std.mem.trim(u8, value, " \t");
    }
    return "vi";
}

pub const Wait = enum {
    /// Run the command as configured. Right for a file that stays on disk:
    /// a GUI editor may take it and return at once.
    as_configured,
    /// The file is read back the moment the editor returns, so an editor
    /// that knows how to wait for the file to close is told to.
    until_closed,
};

pub const Request = struct {
    /// The editor command as configured, possibly with arguments.
    editor: []const u8,
    path: []const u8,
    /// Open at this line, for the editors whose line syntax is known.
    line: ?usize = null,
    wait: Wait = .as_configured,
    /// What a failure means here, appended to the notice ("your draft is
    /// unchanged"). Empty for nothing.
    consequence: []const u8 = "",
};

pub const Outcome = union(enum) {
    /// The editor exited 0.
    closed,
    /// The editor exited with this non-zero status. The shell reports a
    /// command it could not find as 127 and one it could not execute as 126.
    exited: u8,
    /// The editor was ended by this signal.
    signaled: u32,
    /// The editor could not be started at all.
    start_failed: anyerror,

    pub fn ok(self: Outcome) bool {
        return self == .closed;
    }
};

/// Open `request.path` in `request.editor` on the terminal, wait for the
/// editor to exit, and take the terminal back. See the file header.
pub fn open(allocator: std.mem.Allocator, request: Request) Outcome {
    var notice_buf: [320]u8 = undefined;
    const command = buildCommand(allocator, request.editor, request.path, request.line, request.wait) catch |err| {
        const outcome: Outcome = .{ .start_failed = err };
        stepBack(.{}, failureNotice(&notice_buf, request.editor, outcome, request.consequence));
        return outcome;
    };
    defer allocator.free(command);

    const held = stepAside();
    const announced = held.alt or held.raw;
    if (announced) announce(request);
    const outcome = runAttached(command);
    // A terminal editor puts the cursor back where it found it, the start of
    // the row below the line, so one row up and a clear to the end of the
    // screen takes the line away again; it is not left to pile up on the
    // normal screen one launch at a time. (Not DECSC/DECRC: the editor's own
    // alternate-screen switch saves and restores the cursor in that same
    // slot.)
    if (announced) std_io.stdoutWriter().writeAll("\x1b[A\r\x1b[J") catch {};
    stepBack(held, failureNotice(&notice_buf, request.editor, outcome, request.consequence));
    return outcome;
}

/// The rose status-line notice for an editor run that failed, or null when it
/// did not. Names what was run and what happened, then the consequence.
pub fn failureNotice(buf: []u8, editor: []const u8, outcome: Outcome, consequence: []const u8) ?[]const u8 {
    var w = std.Io.Writer.fixed(buf);
    const name = displayName(editor);
    switch (outcome) {
        .closed => return null,
        .exited => |code| switch (code) {
            127 => w.print(figures.FAILED_MARK ++ " {s}: command not found", .{name}) catch {},
            126 => w.print(figures.FAILED_MARK ++ " {s}: not executable", .{name}) catch {},
            else => w.print(figures.FAILED_MARK ++ " {s} exited with code {d}", .{ name, code }) catch {},
        },
        .signaled => |sig| w.print(figures.FAILED_MARK ++ " {s} was stopped by signal {d}", .{ name, sig }) catch {},
        .start_failed => |err| w.print(figures.FAILED_MARK ++ " could not start {s}: {s}", .{ name, @errorName(err) }) catch {},
    }
    if (consequence.len > 0) w.print("  \xc2\xb7  {s}", .{consequence}) catch {};
    return w.buffered();
}

/// The editor command as a person would name it: the program's base name and
/// its arguments, so a long install path does not crowd what happened out of
/// a one-line notice.
pub fn displayName(editor: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, editor, " \t");
    const program_end = std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len;
    const program = trimmed[0..program_end];
    const slash = std.mem.findScalarLast(u8, program, '/') orelse return trimmed;
    return trimmed[slash + 1 ..];
}

/// What the terminal was doing before the editor got it.
const Held = struct {
    raw: bool = false,
    alt: bool = false,
    cooked: ?termios_safe.Termios = null,
};

/// The first half of ctrl+z's suspend: leave the alternate screen, then hand
/// raw mode back (which also pops the keyboard protocol and turns mouse
/// reporting off).
fn stepAside() Held {
    const s = session orelse return .{};
    var held: Held = .{};
    if (s.fullscreen_active.*) {
        repl_render.leaveAltScreen(std_io.stdoutWriter()) catch {};
        s.fullscreen_active.* = false;
        held.alt = true;
    }
    if (s.raw_mode.enabled) {
        held.raw = true;
        held.cooked = s.raw_mode.saved;
        s.raw_mode.disable();
    }
    return held;
}

/// The second half: put back the line discipline zcode found (an editor that
/// crashed can leave its own raw mode behind, and raw mode must be entered
/// from, and on exit restored to, the user's settings), discarding what was
/// typed at the terminal while it was the editor's -- a key pressed while
/// "code --wait" waited was not meant for the prompt, and an Enter among them
/// would send it. Then raw mode, the alternate screen and the whole frame.
fn stepBack(held: Held, notice: ?[]const u8) void {
    const s = session orelse return;
    if (held.cooked) |*cooked| _ = termios_safe.set(std.Io.File.stdin().handle, .FLUSH, cooked);
    if (held.raw) s.raw_mode.enable();
    if (held.alt) {
        // An editor that exits abnormally can leave the cursor hidden.
        std_io.stdoutWriter().writeAll("\x1b[?25h") catch {};
        repl_render.enterAltScreen(std_io.stdoutWriter()) catch {};
        s.fullscreen_active.* = true;
    }
    if (s.frame) |frame| frame.repaint(frame.ctx, notice);
}

/// One line on the normal screen while the editor has the terminal. A
/// terminal editor covers it at once; a GUI editor that waits for the file to
/// close leaves it as the only thing on the screen, which then says why zcode
/// is gone and how to get it back. The editor's own output starts on the row
/// below it.
fn announce(request: Request) void {
    var buf: [512]u8 = undefined;
    const text = announceLine(&buf, request.path, request.editor, repl_spinner.terminalCols());
    const out = std_io.stdoutWriter();
    out.writeAll(text) catch {};
    out.writeAll("\r\n") catch {};
}

/// The announcement, made safe to write raw to the terminal and cut to fit
/// one row. The file name comes from the workspace (quick open), so a control
/// byte in it -- an escape sequence planted in a file name -- is shown as `?`
/// rather than sent to the terminal; and the cut is in cells, short of the
/// last column so the line never wraps (the step back erases exactly one
/// row).
fn announceLine(buf: []u8, path: []const u8, editor: []const u8, cols: usize) []const u8 {
    var raw_buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&raw_buf);
    w.print("editing {s} in {s}; zcode resumes when the editor exits", .{
        std.fs.path.basename(path),
        displayName(editor),
    }) catch {};
    const raw = w.buffered();
    var len: usize = 0;
    var i: usize = 0;
    while (i < raw.len and len < buf.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
        const end = @min(raw.len, i + seq_len);
        const cp: ?u21 = std.unicode.utf8Decode(raw[i..end]) catch null;
        const control = if (cp) |c| c < 0x20 or (c >= 0x7f and c < 0xa0) else true;
        if (control) {
            buf[len] = '?';
            len += 1;
            i = if (cp == null) i + 1 else end;
            continue;
        }
        if (len + (end - i) > buf.len) break;
        @memcpy(buf[len..][0 .. end - i], raw[i..end]);
        len += end - i;
        i = end;
    }
    return wcwidth.truncateToWidth(buf[0..len], if (cols > 1) cols - 1 else 0);
}

/// Run `command` through the shell with the terminal as its stdin, stdout and
/// stderr, and wait for it.
fn runAttached(command: []const u8) Outcome {
    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| return .{ .start_failed = err };
    const term = child.wait(rt.io) catch |err| return .{ .start_failed = err };
    return switch (term) {
        .exited => |code| if (code == 0) .closed else .{ .exited = code },
        .signal, .stopped => |sig| .{ .signaled = @intCast(@backingInt(sig)) },
        .unknown => |code| .{ .signaled = code },
    };
}

/// `editor path`, quoted for the shell, with the editor's line syntax when a
/// line is asked for and its wait flag when the caller needs the file closed.
pub fn buildCommand(
    allocator: std.mem.Allocator,
    editor: []const u8,
    path: []const u8,
    line: ?usize,
    wait: Wait,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    const command = std.mem.trim(u8, editor, " \t");
    const program = programName(command);
    try out.appendSlice(command);
    if (wait == .until_closed) {
        if (waitFlagFor(program)) |flag| {
            if (!hasAnyArg(command, flag.present)) {
                try out.append(' ');
                try out.appendSlice(flag.add);
            }
        }
    }

    if (line) |line_no| {
        if (usesGotoFlag(program)) {
            try out.appendSlice(" -g ");
            try appendSingleQuotedLocation(&out, path, line_no);
            return out.toOwnedSlice();
        }
        if (usesPathLineLocation(program)) {
            try out.append(' ');
            try appendSingleQuotedLocation(&out, path, line_no);
            return out.toOwnedSlice();
        }
        if (usesLineFlag(program)) {
            try out.writer().print(" +{d} ", .{line_no});
            try appendSingleQuoted(&out, path);
            return out.toOwnedSlice();
        }
        if (std.mem.eql(u8, program, "mate")) {
            try out.writer().print(" -l {d} ", .{line_no});
            try appendSingleQuoted(&out, path);
            return out.toOwnedSlice();
        }
    }

    try out.append(' ');
    try appendSingleQuoted(&out, path);
    return out.toOwnedSlice();
}

const WaitFlag = struct {
    /// What to append.
    add: []const u8,
    /// Arguments that already mean "wait"; any of them present, nothing is
    /// added.
    present: []const []const u8,
};

const vscode_wait: WaitFlag = .{ .add = "--wait", .present = &.{ "--wait", "-w" } };

/// The GUI editors that return at once unless told to wait, and how to tell
/// them. A terminal editor holds the terminal until it exits and needs none.
fn waitFlagFor(program: []const u8) ?WaitFlag {
    const vscode_family = [_][]const u8{ "code", "code-insiders", "codium", "cursor", "windsurf", "subl", "zed" };
    for (vscode_family) |name| {
        if (std.mem.eql(u8, program, name)) return vscode_wait;
    }
    if (std.mem.eql(u8, program, "mate")) return .{ .add = "-w", .present = &.{ "-w", "--wait" } };
    if (std.mem.eql(u8, program, "gvim") or std.mem.eql(u8, program, "mvim")) return .{ .add = "-f", .present = &.{ "-f", "--nofork" } };
    if (std.mem.eql(u8, program, "kate")) return .{ .add = "-b", .present = &.{ "-b", "--block" } };
    // macOS `open` returns once the application has the file; -W waits for
    // the application to exit and -n starts a fresh one, so the wait ends
    // when the user quits the window they edited in rather than whenever an
    // already-running copy happens to.
    if (std.mem.eql(u8, program, "open")) return .{ .add = "-W -n", .present = &.{ "-W", "--wait-apps" } };
    return null;
}

/// True when `editor`, run as configured, is a GUI editor that hands the file
/// to a window and returns at once ("code", "open -e"): its exit says nothing
/// about the file being closed, which is still open in the window.
pub fn returnsAtOnce(editor: []const u8) bool {
    const command = std.mem.trim(u8, editor, " \t");
    const flag = waitFlagFor(programName(command)) orelse return false;
    return !hasAnyArg(command, flag.present);
}

fn hasAnyArg(command: []const u8, wanted: []const []const u8) bool {
    var it = std.mem.tokenizeAny(u8, command, " \t");
    _ = it.next(); // the program itself
    while (it.next()) |arg| {
        for (wanted) |w| {
            if (std.mem.eql(u8, arg, w)) return true;
        }
    }
    return false;
}

/// The base name of the command's program: "/usr/local/bin/code --wait" is
/// "code".
fn programName(command: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, command, " \t");
    const end = std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len;
    const token = trimmed[0..end];
    return if (std.mem.findScalarLast(u8, token, '/')) |idx| token[idx + 1 ..] else token;
}

fn usesGotoFlag(program: []const u8) bool {
    return std.mem.eql(u8, program, "code") or
        std.mem.eql(u8, program, "code-insiders") or
        std.mem.eql(u8, program, "codium") or
        std.mem.eql(u8, program, "cursor") or
        std.mem.eql(u8, program, "windsurf");
}

fn usesPathLineLocation(program: []const u8) bool {
    return std.mem.eql(u8, program, "subl") or
        std.mem.eql(u8, program, "zed") or
        std.mem.eql(u8, program, "hx") or
        std.mem.eql(u8, program, "helix");
}

fn usesLineFlag(program: []const u8) bool {
    return std.mem.eql(u8, program, "vi") or
        std.mem.eql(u8, program, "vim") or
        std.mem.eql(u8, program, "nvim") or
        std.mem.eql(u8, program, "nano") or
        std.mem.eql(u8, program, "emacs");
}

fn appendSingleQuotedLocation(out: *std_io.StringBuilder, path: []const u8, line: usize) !void {
    var line_buf: [24]u8 = undefined;
    const suffix = std.fmt.bufPrint(&line_buf, ":{d}", .{line}) catch ":1";
    try out.append('\'');
    try appendQuotedBody(out, path);
    try out.appendSlice(suffix);
    try out.append('\'');
}

fn appendSingleQuoted(out: *std_io.StringBuilder, text: []const u8) !void {
    try out.append('\'');
    try appendQuotedBody(out, text);
    try out.append('\'');
}

fn appendQuotedBody(out: *std_io.StringBuilder, text: []const u8) !void {
    for (text) |ch| {
        if (ch == '\'') try out.appendSlice("'\"'\"'") else try out.append(ch);
    }
}

const testing = std.testing;
const comptime_str = @import("../core/comptime_str.zig");

fn expectCommand(expected: []const u8, editor: []const u8, path: []const u8, line: ?usize, wait: Wait) !void {
    const command = try buildCommand(testing.allocator, editor, path, line, wait);
    defer testing.allocator.free(command);
    try testing.expectEqualStrings(expected, command);
}

test "the editor command quotes the path for the shell" {
    try expectCommand("code --wait '/tmp/it'\"'\"'s here/keybindings.json'", "code --wait", "/tmp/it's here/keybindings.json", null, .as_configured);
    try expectCommand("vim '/tmp/has space/it'\"'\"'s.md'", "vim", "/tmp/has space/it's.md", null, .until_closed);
}

test "a line number uses each editor's own syntax" {
    try expectCommand("code --wait -g '/tmp/demo.zig:17'", "code --wait", "/tmp/demo.zig", 17, .as_configured);
    try expectCommand("nvim +9 '/tmp/has space/demo.zig'", "nvim", "/tmp/has space/demo.zig", 9, .as_configured);
    try expectCommand("hx '/tmp/demo.zig:3'", "hx", "/tmp/demo.zig", 3, .as_configured);
    try expectCommand("mate -l 4 '/tmp/demo.zig'", "mate", "/tmp/demo.zig", 4, .as_configured);
    try expectCommand("ed '/tmp/demo.zig'", "ed", "/tmp/demo.zig", 4, .as_configured);
}

test "a GUI editor that returns at once is told to wait only when the file must be closed first" {
    // A draft read back the moment the editor returns.
    try expectCommand("code --wait '/tmp/d.md'", "code", "/tmp/d.md", null, .until_closed);
    try expectCommand("/usr/local/bin/subl --wait '/tmp/d.md'", "/usr/local/bin/subl", "/tmp/d.md", null, .until_closed);
    try expectCommand("open -e -W -n '/tmp/d.md'", "open -e", "/tmp/d.md", null, .until_closed);
    try expectCommand("mvim -f '/tmp/d.md'", "mvim", "/tmp/d.md", null, .until_closed);
    // Already waiting: left as configured.
    try expectCommand("code -w '/tmp/d.md'", "code -w", "/tmp/d.md", null, .until_closed);
    try expectCommand("open -W -e '/tmp/d.md'", "open -W -e", "/tmp/d.md", null, .until_closed);
    // A terminal editor holds the terminal anyway.
    try expectCommand("nano '/tmp/d.md'", "nano", "/tmp/d.md", null, .until_closed);
    // A file that stays on disk: the GUI may take it and return.
    try expectCommand("code '/tmp/keybindings.json'", "code", "/tmp/keybindings.json", null, .as_configured);
    try expectCommand("open -e '/tmp/keybindings.json'", "open -e", "/tmp/keybindings.json", null, .as_configured);
}

test "returnsAtOnce: a GUI editor run without its wait flag" {
    try testing.expect(returnsAtOnce("code"));
    try testing.expect(returnsAtOnce("/usr/local/bin/subl"));
    try testing.expect(returnsAtOnce("open -e"));
    try testing.expect(!returnsAtOnce("code --wait"));
    try testing.expect(!returnsAtOnce("open -W -e"));
    try testing.expect(!returnsAtOnce("vim"));
    try testing.expect(!returnsAtOnce("nano -w"));
}

test "the announcement fits one row in cells and never carries a control byte" {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "editing notes.md in vi; zcode resumes when the editor exits",
        announceLine(&buf, "/w/notes.md", "vi", 120),
    );
    // Cut short of the last column, counted in cells, not bytes: each CJK
    // character is two cells (and three bytes), so the 79 cells left on an
    // 80-column row hold "editing " and 35 of them, 78 cells in all.
    const wide = announceLine(&buf, "/w/" ++ comptime_str.repeat("\u{6587}", 60) ++ ".md", "vi", 80);
    try testing.expectEqual(@as(usize, 78), wcwidth.displayWidth(wide));
    try testing.expect(std.unicode.utf8ValidateSlice(wide));
    // A file name carrying an escape sequence (OSC 52, a clipboard write)
    // is shown, not obeyed.
    const planted = announceLine(&buf, "/w/a\x1b]52;c;aGk=\x07b\xc2\x9bc.md", "vi", 200);
    try testing.expect(std.mem.findAny(u8, planted, "\x1b\x07") == null);
    try testing.expect(std.mem.find(u8, planted, "\xc2\x9b") == null);
    try testing.expect(std.mem.startsWith(u8, planted, "editing a?]52;c;aGk=?b?c.md in vi"));
    // No room at all: nothing but the line break the caller adds.
    try testing.expectEqualStrings("", announceLine(&buf, "/w/notes.md", "vi", 0));
}

test "the failure notice names what was run and what happened" {
    var buf: [320]u8 = undefined;
    try testing.expect(failureNotice(&buf, "vim", .closed, "") == null);
    try testing.expectEqualStrings(
        figures.FAILED_MARK ++ " nano exited with code 1  \xc2\xb7  your draft is unchanged",
        failureNotice(&buf, "nano", .{ .exited = 1 }, "your draft is unchanged").?,
    );
    try testing.expectEqualStrings(
        figures.FAILED_MARK ++ " nvim: command not found",
        failureNotice(&buf, "/opt/bin/nvim", .{ .exited = 127 }, "").?,
    );
    try testing.expectEqualStrings(
        figures.FAILED_MARK ++ " code --wait was stopped by signal 2",
        failureNotice(&buf, "/usr/local/bin/code --wait", .{ .signaled = 2 }, "").?,
    );
    try testing.expectEqualStrings(
        figures.FAILED_MARK ++ " could not start vi: FileNotFound",
        failureNotice(&buf, "vi", .{ .start_failed = error.FileNotFound }, "").?,
    );
}

test "pickEditor prefers VISUAL, then EDITOR, then vi, and skips blank values" {
    env.clearOverrides();
    defer env.clearOverrides();
    try env.setOverride("VISUAL", "  ");
    try env.setOverride("EDITOR", "nano -w");
    try testing.expectEqualStrings("nano -w", pickEditor());
    try env.setOverride("VISUAL", "hx");
    try testing.expectEqualStrings("hx", pickEditor());
    try env.setOverride("VISUAL", "");
    try env.setOverride("EDITOR", "");
    try testing.expectEqualStrings("vi", pickEditor());
}

const RecordingFrame = struct {
    calls: usize = 0,
    notice_buf: [320]u8 = undefined,
    notice_len: ?usize = null,

    fn repaint(ctx: *anyopaque, notice: ?[]const u8) void {
        const self: *RecordingFrame = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (notice) |n| {
            @memcpy(self.notice_buf[0..n.len], n);
            self.notice_len = n.len;
        } else self.notice_len = null;
    }

    fn lastNotice(self: *const RecordingFrame) ?[]const u8 {
        return if (self.notice_len) |len| self.notice_buf[0..len] else null;
    }
};

test "an editor that exits non-zero repaints the frame with a failure notice; a clean exit with none" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var raw_mode: repl_input.TerminalRawMode = .{};
    var fullscreen_active = false;
    var frame: RecordingFrame = .{};
    attach(.{
        .raw_mode = &raw_mode,
        .fullscreen_active = &fullscreen_active,
        .frame = .{ .ctx = &frame, .repaint = RecordingFrame.repaint },
    });
    defer detach();

    // `false FILE` / `true FILE`: an editor that fails, and one that closes.
    const failed = open(testing.allocator, .{ .editor = "false", .path = "/nonexistent/draft.md", .consequence = "your draft is unchanged" });
    try testing.expectEqual(Outcome{ .exited = 1 }, failed);
    try testing.expectEqual(@as(usize, 1), frame.calls);
    try testing.expectEqualStrings(figures.FAILED_MARK ++ " false exited with code 1  \xc2\xb7  your draft is unchanged", frame.lastNotice().?);

    const closed = open(testing.allocator, .{ .editor = "true", .path = "/nonexistent/draft.md" });
    try testing.expect(closed.ok());
    try testing.expectEqual(@as(usize, 2), frame.calls);
    try testing.expect(frame.lastNotice() == null);

    // An editor that is not installed comes back as the shell's 127 (its
    // complaint is sent to /dev/null here, not into the test output).
    const missing = open(testing.allocator, .{ .editor = "exec 2>/dev/null; zcode-no-such-editor-7f3a", .path = "/nonexistent/draft.md" });
    try testing.expectEqual(Outcome{ .exited = 127 }, missing);
    try testing.expectEqual(@as(usize, 3), frame.calls);
    try testing.expect(std.mem.endsWith(u8, frame.lastNotice().?, "command not found"));
}

test "the editor really gets the file and its edits land on disk" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "draft.md" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = path, .data = "typed" });

    // An "editor" that appends to the file it is handed, as a person would.
    const outcome = open(allocator, .{ .editor = "sh -c 'printf \" and edited\" >> \"$0\"'", .path = path, .wait = .until_closed });
    try testing.expect(outcome.ok());
    const text = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(4096));
    defer allocator.free(text);
    try testing.expectEqualStrings("typed and edited", text);
}
