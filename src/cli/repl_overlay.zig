const std = @import("std");
const comptime_str = @import("../core/comptime_str.zig");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const std_io = @import("../core/std_io.zig");
const format = @import("../core/format.zig");
const output_styles = @import("../core/output_styles.zig");
const ui_theme = @import("../core/ui_theme.zig");
const keybindings = @import("keybindings.zig");
const permission_decision = @import("../core/permission_decision.zig");
const permission_mode_cycle = @import("../core/permission_mode_cycle.zig");
const idle_return = @import("../core/idle_return.zig");
const repl_history = @import("repl_history.zig");
const repl_global_search = @import("repl_global_search.zig");
const repl_input = @import("repl_input.zig");
const repl_quick_open = @import("repl_quick_open.zig");
const repl_markdown = @import("repl_markdown.zig");
const repl_spinner_mod = @import("repl_spinner.zig");
const repl_help = @import("repl_help.zig");
const repl_panel = @import("repl_panel.zig");
const repl_render = @import("repl_render.zig");
const repl_edit = @import("repl_edit.zig");
const external_editor = @import("repl_external_editor.zig");
const arg_parse = @import("../tools/arg_parse.zig");
const ask_presentation = @import("../core/ask_presentation.zig");
const bash_segment_permission = @import("../core/bash_segment_permission.zig");
const permission_grant_store = @import("../core/permission_grant_store.zig");
const termios_safe = @import("../core/termios_safe.zig");
const wcwidth = @import("../core/wcwidth.zig");
const fuzzy = @import("../core/parse_helpers.zig");

// ── Overlay UI module ──
// Extracted from repl.zig: all fullscreen overlay UIs (approval prompt,
// ask-user prompt, plan review, model picker).

// ── Types ──

pub const ApprovalChoice = enum {
    approve,
    approve_always,
    deny,
    cancel,
};

pub const ApprovalNavEvent = enum {
    none,
    left,
    right,
    select,
    approve,
    approve_always,
    deny,
    cancel,
    // P3 (PRD #534): Shift+Tab (back-tab, ESC [ Z) cycles the permission mode
    // the pending decision is evaluated under, mirroring the reference's
    // confirm_cycle_mode shortcut.
    cycle_mode,
};

pub const PlanAction = enum {
    approve,
    discuss,
    cancel,
};

pub const ModelPickerItem = struct {
    id: []const u8,
    ctx: usize,
};

pub const ModelPickerData = struct {
    allocator: std.mem.Allocator,
    active_provider: []const u8,
    active_model: []const u8,
    items: []ModelPickerItem,

    pub fn deinit(self: *ModelPickerData) void {
        self.allocator.free(self.items);
    }
};

pub const HistorySearchData = struct {
    allocator: std.mem.Allocator,
    items: []repl_history.SearchItem,
    /// Palette the search paints with (the composer's theme).
    theme: ui_theme.ThemeName = .dark,
    /// Input rows the composer had when the search opened; the search row
    /// takes the composer's place, so the rows above it are blanked.
    composer_rows: usize = 1,

    pub fn deinit(self: *HistorySearchData) void {
        repl_history.freeSearchItems(self.allocator, self.items);
    }
};

pub const QuickOpenData = repl_quick_open.Data;

pub const QuickOpenAction = enum {
    open_in_editor,
    mention_path,
    insert_path,
};

pub const QuickOpenResult = struct {
    item_index: usize,
    action: QuickOpenAction,
};

pub const GlobalSearchData = repl_global_search.Data;

pub const GlobalSearchAction = enum {
    open_in_editor,
    mention_reference,
    insert_reference,
};

pub const GlobalSearchResult = struct {
    path: []u8,
    line: usize,
    action: GlobalSearchAction,

    pub fn deinit(self: *GlobalSearchResult, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

pub const ThemePickerData = struct {
    current_setting: ui_theme.ThemeSetting,
    syntax_highlighting: bool,
};

pub const ThemePickerResult = struct {
    setting: ui_theme.ThemeSetting,
    syntax_highlighting: bool,
};

pub const TodoOverlayData = struct {
    title: []const u8 = "Tasks",
    text: []const u8,
    empty_text: []const u8 = "todos: none",
    close_hint: []const u8 = "Esc/Ctrl+T close",
};

pub const BackgroundTaskItem = struct {
    id: []u8,
    title: []u8,
    status: []u8,
    summary: []u8,
    command: []u8,
    owner: []u8,
    priority: []u8,
    detail: []u8,
    progress: u8,
    run_pid: i64,
    updated_ts: i64,

    pub fn deinit(self: *BackgroundTaskItem, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.status);
        allocator.free(self.summary);
        allocator.free(self.command);
        allocator.free(self.owner);
        allocator.free(self.priority);
        allocator.free(self.detail);
    }
};

pub const BackgroundTasksData = struct {
    allocator: std.mem.Allocator,
    items: []BackgroundTaskItem,
    initial_selection: usize = 0,

    pub fn deinit(self: *BackgroundTasksData) void {
        for (self.items) |*item| item.deinit(self.allocator);
        self.allocator.free(self.items);
    }
};

pub const BackgroundTasksAction = enum {
    view,
    stop,
    refresh,
};

pub const BackgroundTasksResult = struct {
    item_index: usize = 0,
    action: BackgroundTasksAction,
};

pub const TranscriptOverlayData = struct {
    allocator: std.mem.Allocator,
    text: []const u8,
};

pub const StylePickerData = struct {
    allocator: std.mem.Allocator,
    current_style: []const u8,
    items: []output_styles.OutputStyle,

    pub fn deinit(self: *StylePickerData) void {
        output_styles.freeList(self.allocator, self.items);
    }
};

pub const CommandPaletteItem = struct {
    id: []u8,
    title: []u8,
    detail: []u8,
    shortcut: []u8,
    category: []u8,
    state: []u8,

    pub fn deinit(self: *CommandPaletteItem, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.detail);
        allocator.free(self.shortcut);
        allocator.free(self.category);
        allocator.free(self.state);
    }
};

pub const CommandPaletteData = struct {
    allocator: std.mem.Allocator,
    title: []const u8 = "Command Palette",
    items: []CommandPaletteItem,
    initial_selection: usize = 0,

    pub fn deinit(self: *CommandPaletteData) void {
        for (self.items) |*item| item.deinit(self.allocator);
        self.allocator.free(self.items);
    }
};

pub const RuntimePanelData = CommandPaletteData;

pub const SessionSwitcherItem = struct {
    id: []u8,
    label: []u8,
    updated_summary: []u8,
    is_current: bool,
    // sessions-storage-05: already computed and JSON-emitted by
    // renderSessionsOverlayData (repl_commands.zig) but previously
    // dropped here -- edualc format.ts:203-231 formatLogMetadata builds
    // the picker's second line from exactly `age \xc2\xb7 branch \xc2\xb7 N
    // messages`, so a resume/session-switcher line naming only the id and
    // age was missing two of its three always-present parts.
    branch: []u8 = &.{},
    first_prompt: []u8 = &.{},
    message_count: usize = 0,

    pub fn deinit(self: *SessionSwitcherItem, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.label);
        allocator.free(self.updated_summary);
        allocator.free(self.branch);
        allocator.free(self.first_prompt);
    }
};

pub const SessionSwitcherData = struct {
    allocator: std.mem.Allocator,
    title: []const u8 = "Session Switcher",
    items: []SessionSwitcherItem,
    initial_selection: usize = 0,

    pub fn deinit(self: *SessionSwitcherData) void {
        for (self.items) |*item| item.deinit(self.allocator);
        self.allocator.free(self.items);
    }
};

pub const MessageSelectorItem = struct {
    history_index: usize,
    prompt: []u8,
};

pub const MessageSelectorData = struct {
    allocator: std.mem.Allocator,
    items: []MessageSelectorItem,
    initial_selection: usize = 0,

    pub fn deinit(self: *MessageSelectorData) void {
        for (self.items) |item| self.allocator.free(item.prompt);
        self.allocator.free(self.items);
    }
};

pub const MessageActionsItemKind = enum {
    user,
    assistant,
    section,
};

pub const MessageActionsItem = struct {
    kind: MessageActionsItemKind,
    label: []u8,
    content: []u8,
};

pub const MessageActionsData = struct {
    allocator: std.mem.Allocator,
    items: []MessageActionsItem,
    initial_selection: usize = 0,

    pub fn deinit(self: *MessageActionsData) void {
        for (self.items) |item| {
            self.allocator.free(item.label);
            self.allocator.free(item.content);
        }
        self.allocator.free(self.items);
    }
};

pub const MessageActionsAction = enum {
    primary,
    copy,
};

pub const MessageActionsResult = struct {
    item_index: usize,
    action: MessageActionsAction,
};

// ── Terminal helpers ──

// Terminal sizing lives in repl_spinner (the lowest-level UI module);
// repl.zig and repl_agent.zig already delegate to it. These thin
// wrappers keep the local call sites unchanged while removing the
// duplicate ioctl bodies, so resize/SIGWINCH behaviour has one home.
fn terminalRows() usize {
    return repl_spinner_mod.terminalRows();
}

fn terminalCols() usize {
    return repl_spinner_mod.terminalCols();
}

fn boundedBottomMarginRows(total_rows: usize, requested: usize) usize {
    return repl_spinner_mod.boundedBottomMarginRows(total_rows, requested);
}

// ── Buffer helpers ──

pub fn appendLiteral(buf: []u8, pos: *usize, literal: []const u8) void {
    const end = pos.* + literal.len;
    if (end > buf.len) return;
    @memcpy(buf[pos.*..end], literal);
    pos.* = end;
}

pub fn appendRepeatByte(buf: []u8, pos: *usize, unit: []const u8, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        appendLiteral(buf, pos, unit);
    }
}

pub fn appendCursorTo(buf: []u8, pos: *usize, row: usize) void {
    var tmp: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "\x1b[{d};1H", .{row}) catch return;
    appendLiteral(buf, pos, s);
}

// Identical to repl_spinner.sanitizeText (strip ANSI/CSI, tabs -> 4
// spaces, drop other control bytes). Delegate so the rule has one home.
fn sanitizeText(input: []const u8, out: []u8) []const u8 {
    return repl_spinner_mod.sanitizeText(input, out);
}

fn readOneByte(fd: std.posix.fd_t) !u8 {
    // A byte handed back by the prompt's decoder (or by a picker that read
    // one key too far) comes first, so the two readers never reorder keys.
    if (repl_input.pendingPushBack().len > 0) return repl_input.readOneByte(fd);
    var byte: [1]u8 = undefined;
    while (true) {
        const n = std.posix.read(fd, &byte) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) return error.EndOfStream;
        logInputByte("overlay", byte[0]);
        return byte[0];
    }
}

/// Consume and discard a terminal string sequence (DCS / OSC / SOS / PM / APC)
/// up to its terminator: either BEL (0x07) or the two-byte ST "ESC \". These
/// arrive on stdin as replies to the capability probes raw-mode setup emits
/// (the Kitty keyboard push and the XTVERSION query in repl_input.enable()).
/// They are not user keystrokes; without this drain the picker readers below
/// mistake the reply's leading ESC for a cancel, which made the startup trust
/// gate decline itself before the user ever saw it. Bounded so a stream with no
/// terminator cannot hang the reader.
fn drainStringTerminated(fd: std.posix.fd_t) void {
    var prev: u8 = 0;
    var guard: usize = 0;
    while (guard < 1024) : (guard += 1) {
        const ch = readOneByte(fd) catch return;
        if (ch == 0x07) return; // BEL terminates immediately.
        if (ch == '\\' and prev == 0x1b) return; // ST = ESC \.
        prev = ch;
    }
}

/// ZCODE_DEBUG_INPUT instrumentation, mirrored from repl_input so
/// overlay reads show up in the same log file. Zero-cost when the
/// env var is unset.
var debug_log_overlay: ?std.Io.File = null;
var debug_log_overlay_checked: bool = false;

fn logInputByte(tag: []const u8, byte: u8) void {
    if (!debug_log_overlay_checked) {
        debug_log_overlay_checked = true;
        const path = @import("../core/env.zig").getenv("ZCODE_DEBUG_INPUT") orelse return;
        if (path.len == 0) return;
        // O_APPEND: the three ZCODE_DEBUG_INPUT writers share one file, and
        // a create-without-truncate descriptor each wrote from offset 0.
        const f = std_io.openAppend(path, 0o600) catch return;
        debug_log_overlay = f;
    }
    const log = debug_log_overlay orelse return;
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[{s}] 0x{x:0>2} ({d})\n", .{ tag, byte, byte }) catch return;
    _ = log.writeStreamingAll(rt.io, line) catch {};
}

// ── Inline approval prompt (non-fullscreen) ──

/// The approval dialog in inline mode: the same panel the fullscreen
/// overlay paints (`buildApprovalPanel`), under the waiting call's row
/// ("● Name(args)  needs approval", sand), printed where the cursor is and
/// repainted in place as the selection moves. The keys are the overlay's
/// -- arrows and tab move, enter confirms the selected row, y / a / n and
/// esc answer directly -- plus the digits 1-3, which the old line prompt
/// took. Nothing is left behind: the dialog is erased once answered, and
/// the call's own block (its result, or why it did not run) follows.
///
/// When stdin is not a terminal the panel is printed once and the answer is
/// read as a line ("1"/"y", "2"/"a", anything else is no).
pub fn runInlineApprovalPrompt(message: []const u8, call: ?ApprovalCall) !ApprovalChoice {
    var view: ApprovalView = undefined;
    view.init(message, call);
    var pending_buf: [1024]u8 = undefined;
    const pending_raw = if (call) |c|
        repl_edit.formatPendingToolCall(&pending_buf, c.tool_name, approvalCallDetail(c))
    else
        "";
    // Painted the way the transcript paints a waiting call: sand bullet,
    // bold name, muted arguments.
    var pending_plain_buf: [1024]u8 = undefined;
    var pending_styled_buf: [2048]u8 = undefined;
    const pending_row = blk: {
        if (pending_raw.len == 0) break :blk pending_raw;
        const style = repl_panel.activeStyle();
        const plain_rows = [_][]const u8{repl_markdown.stripAnsiInto(&pending_plain_buf, pending_raw)};
        var w = std.Io.Writer.fixed(&pending_styled_buf);
        const painted = repl_render.renderBrandTranscriptRow(&w, &plain_rows, 0, terminalCols(), .{ .color_enabled = style.color, .theme = style.theme }) catch false;
        break :blk if (painted) std.mem.trimEnd(u8, w.buffered(), "\n") else pending_raw;
    };

    const fd = std.Io.File.stdin().handle;
    const saved = if (std.c.isatty(fd) != 0) termios_safe.get(fd) else null;
    const original = saved orelse return inlineApprovalByLine(&view, pending_row);
    var raw = original;
    raw.attrs.lflag.ICANON = false;
    raw.attrs.lflag.ECHO = false;
    raw.attrs.lflag.ECHONL = false;
    raw.attrs.lflag.ISIG = false;
    raw.attrs.lflag.IEXTEN = false;
    raw.attrs.iflag.IXON = false;
    raw.attrs.iflag.ICRNL = false;
    raw.attrs.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.attrs.cc[@backingInt(std.posix.V.TIME)] = 0;
    if (!termios_safe.set(fd, .NOW, &raw)) return inlineApprovalByLine(&view, pending_row);
    defer _ = termios_safe.set(fd, .NOW, &original);

    writeAllStdoutRaw("\x1b[?25l");
    defer writeAllStdoutRaw("\x1b[?25h");

    // Opens on "Yes", like the fullscreen dialog: Enter approves.
    var selected: usize = 0;
    var painted: usize = 0;
    while (true) {
        painted = paintInlineApproval(&view, pending_row, selected, painted);
        const nav = inlineApprovalNavEvent(fd) catch {
            eraseInlineRows(painted);
            return .cancel;
        };
        const choice: ?ApprovalChoice = switch (nav) {
            .left => blk: {
                selected = if (selected == 0) 2 else selected - 1;
                break :blk null;
            },
            .right => blk: {
                selected = (selected + 1) % 3;
                break :blk null;
            },
            .select => switch (selected) {
                0 => .approve,
                1 => .approve_always,
                else => .deny,
            },
            .approve => .approve,
            .approve_always => .approve_always,
            .deny => .deny,
            .cancel => .cancel,
            .cycle_mode, .none => null,
        };
        if (choice) |c| {
            eraseInlineRows(painted);
            return c;
        }
    }
}

/// The overlay's keys, and the old inline prompt's digits.
fn inlineApprovalNavEvent(fd: std.posix.fd_t) !ApprovalNavEvent {
    const ch = try readOneByte(fd);
    return switch (ch) {
        '1' => .approve,
        '2' => .approve_always,
        '3' => .deny,
        '\r', '\n' => .select,
        '\t' => .right,
        0x03, 0x04 => .cancel,
        'y', 'Y' => .approve,
        'a', 'A' => .approve_always,
        'n', 'N' => .deny,
        0x1b => parseApprovalEscape(fd),
        else => .none,
    };
}

/// Paint the inline dialog over the `previous_rows` it painted last time
/// (the cursor sits on the row after them). Returns the rows painted.
fn paintInlineApproval(view: *const ApprovalView, pending_row: []const u8, selected: usize, previous_rows: usize) usize {
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    const term_rows = terminalRows();
    // The call row and the blank under it, plus one row of slack, stay on
    // screen with the dialog so the repaint can always reach its top.
    const room = if (term_rows > 8) term_rows - 4 else term_rows;
    buildApprovalPanel(&panel, view, selected, null, room);

    var buf: [48 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    if (previous_rows > 0) w.print("\r\x1b[{d}A", .{previous_rows}) catch {} else w.writeAll("\r") catch {};
    w.writeAll("\x1b[J") catch {};
    var rows: usize = 0;
    if (pending_row.len > 0) {
        w.writeAll(pending_row) catch {};
        w.writeAll("\r\n\r\n") catch {};
        rows += 2;
    }
    var i: usize = 0;
    while (i < panel.rowCount()) : (i += 1) {
        w.writeAll(panel.row(i)) catch break;
        w.writeAll("\x1b[0m\r\n") catch break;
        rows += 1;
    }
    writeAllStdoutRaw(w.buffered());
    return rows;
}

fn eraseInlineRows(rows: usize) void {
    var buf: [32]u8 = undefined;
    const seq = if (rows > 0)
        std.fmt.bufPrint(&buf, "\r\x1b[{d}A\x1b[J", .{rows}) catch "\r\x1b[J"
    else
        "\r\x1b[J";
    writeAllStdoutRaw(seq);
}

fn writeAllStdoutRaw(bytes: []const u8) void {
    const out = std.Io.File.stdout().handle;
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(out, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

/// No terminal on stdin: the dialog once, then the answer as a line.
fn inlineApprovalByLine(view: *const ApprovalView, pending_row: []const u8) !ApprovalChoice {
    const stdout = std_io.stdoutWriter();
    const stdin = std_io.stdinReader();
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildApprovalPanel(&panel, view, 2, null, 40);
    if (pending_row.len > 0) try stdout.print("{s}\n\n", .{pending_row});
    var i: usize = 0;
    while (i < panel.rowCount()) : (i += 1) try stdout.print("{s}\n", .{panel.row(i)});

    var buf: [16]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const b = stdin.readByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (b == '\n' or b == '\r') break;
        if (len < buf.len) {
            buf[len] = b;
            len += 1;
        }
    }

    const trimmed = std.mem.trim(u8, buf[0..len], " \t\r\n");
    if (trimmed.len == 0) return .deny;
    if (trimmed[0] == '1' or trimmed[0] == 'y' or trimmed[0] == 'Y') return .approve;
    if (trimmed[0] == '2' or trimmed[0] == 'a' or trimmed[0] == 'A') return .approve_always;
    return .deny;
}

// ── Fullscreen approval overlay ──

/// repl-ux-03: tool-specific dialog title, mirroring the reference's
/// `title:`${r.isReadOnly(o)?"Read":"Edit"} file`` / "Bash command"
/// family (cc_strings.txt: "Bash command" x26, "Edit file"/"Create
/// file"). Falls back to the bare tool name (still tool-specific, never
/// a generic "approval needed") when the tool isn't one of the common
/// built-ins, and to "Tool" when the name could not be parsed at all.
fn dialogTitleForTool(name: []const u8) []const u8 {
    const bash_names = [_][]const u8{ "Bash", "bash", "shell" };
    const edit_names = [_][]const u8{ "Edit", "edit", "MultiEdit", "file_edit", "NotebookEdit" };
    const write_names = [_][]const u8{ "Write", "write", "file_write" };
    const read_names = [_][]const u8{ "Read", "read", "file_read" };
    const fetch_names = [_][]const u8{ "WebFetch", "web_fetch" };
    const search_names = [_][]const u8{ "WebSearch", "web_search" };
    for (bash_names) |n| if (std.mem.eql(u8, name, n)) return "Bash command";
    for (edit_names) |n| if (std.mem.eql(u8, name, n)) return "Edit file";
    for (write_names) |n| if (std.mem.eql(u8, name, n)) return "Create file";
    for (read_names) |n| if (std.mem.eql(u8, name, n)) return "Read file";
    for (fetch_names) |n| if (std.mem.eql(u8, name, n)) return "Fetch URL";
    for (search_names) |n| if (std.mem.eql(u8, name, n)) return "Web search";
    if (name.len == 0) return "Tool";
    return name;
}

/// The dynamic "don't ask again" row label.
///
/// repl-ux-03: when `rule` is non-empty (a concrete allow-rule derived by
/// `agent_tools.buildApprovalDescription`, e.g. "Bash(npm run)" or
/// "WebFetch(domain:example.com)"), name it directly -- "Yes, and don't
/// ask again for: <rule>" -- mirroring the reference's Haiku-suggested
/// prefix row.
///
/// That row is not decoration. For Bash -- a tool whose approval
/// persists (`permission_grant_store.persistsAcrossSessions`) -- the rule
/// it names is the rule the keypress WRITES to
/// `.claude/settings.local.json`, so it is the only place the user is told
/// what they are granting and how widely. The derivation on the two sides
/// is therefore shared, not parallel: `agent_tools.
/// buildApprovalDescription` asks `permission_grant_store` for the rule
/// content rather than re-running a prefix heuristic of its own, and
/// `agent_tools`' own test pins the two together.
///
/// The generic fallback below covers two different cases, and only one of
/// them is accurate today:
///
///   * a session-scoped grant (Edit, Write, an MCP tool --
///     `session_approved_tools` in agent_tools.zig), or a Bash call that
///     yielded no safe rule, where the grant really does last only for
///     the session and "this session" is the truth;
///   * WebFetch and WebSearch, whose approvals DO persist, but whose ask
///     message carries no "Suggested allow-rules:" line for
///     `parseApprovalMessage` to find (the WebFetch note is prose, and
///     web search has no note at all), so the row understates the grant
///     as session-scoped. Known gap, not a widening -- the rule written
///     is still only `WebFetch(domain:<host>)` / `WebSearch` -- but the
///     fix is to give those two a row naming `permission_grant_store.
///     ruleFor`'s output, the way Bash has one.
///
/// The rule is named in plain words, not in its own syntax. Every
/// glob-free `Bash(<x>)` rule is a word-aligned PREFIX grant
/// (`permission_rules.hasWordPrefix`): `Bash(rm -rf build)` also admits
/// `rm -rf build /`. So each saved rule reads "<x> commands" -- "npm run
/// commands", "rm -rf build commands" -- and never "this command", which
/// would claim a narrower grant than the one written. A compound command
/// saves one rule per segment (`permission_grant_store.bashRuleContents`),
/// named together: "mkdir -p out and touch out/marker.txt commands". The
/// saved rules live in the project's local settings, which the row says
/// ("in this project"). `WebFetch(domain:<host>)` reads as the host.
fn dontAskAgainLabel(out: []u8, tool_name: []const u8, rule: []const u8) []const u8 {
    const fallback = "Yes, and don't ask again for this tool this session";
    if (rule.len > 0) {
        if (bashRulesInLine(rule)) |parsed| return bashRulesLabel(out, parsed.contents[0..parsed.count]);
        if (ruleBody(rule, "WebFetch(domain:")) |host| {
            return std.fmt.bufPrint(out, "Yes, and don't ask again for {s}", .{host}) catch fallback;
        }
        return std.fmt.bufPrint(out, "Yes, and don't ask again for {s}", .{rule}) catch fallback;
    }
    return sessionDontAskAgainLabel(out, tool_name);
}

/// The row for a grant that lasts only for this session: the runtime then
/// approves the whole tool until zcode exits, and saves nothing.
fn sessionDontAskAgainLabel(out: []u8, tool_name: []const u8) []const u8 {
    const fallback = "Yes, and don't ask again for this tool this session";
    if (tool_name.len == 0) return fallback;
    return std.fmt.bufPrint(out, "Yes, and don't ask again for {s} this session", .{tool_name}) catch fallback;
}

const BashRuleList = struct {
    contents: [8][]const u8 = undefined,
    count: usize = 0,
};

/// The contents of a line of shell rules ("Bash(a) Bash(b)"), or null when
/// `rules` is not one.
fn bashRulesInLine(rules: []const u8) ?BashRuleList {
    var list: BashRuleList = .{};
    var rest = std.mem.trim(u8, rules, " ");
    while (rest.len > 0) {
        const open = std.mem.indexOfScalar(u8, rest, '(') orelse return null;
        const name = rest[0..open];
        if (!isToolNamed(name, &.{ "Bash", "bash", "shell" })) return null;
        const close = std.mem.indexOfScalarPos(u8, rest, open, ')') orelse return null;
        const body = rest[open + 1 .. close];
        if (body.len == 0 or list.count == list.contents.len) return null;
        list.contents[list.count] = body;
        list.count += 1;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " ");
    }
    if (list.count == 0) return null;
    return list;
}

/// "Yes, and don't ask again for a, b and c commands in this project" for
/// the saved rules' contents. When the names do not fit the row's buffer
/// the row still tells the truth -- the grant is saved to the project --
/// without naming each rule.
fn bashRulesLabel(out: []u8, contents: []const []const u8) []const u8 {
    const too_long = "Yes, and don't ask again for these commands in this project";
    var w = std.Io.Writer.fixed(out);
    w.writeAll("Yes, and don't ask again for ") catch return too_long;
    for (contents, 0..) |content_raw, i| {
        // `x:*` is the documented spelling of the same prefix grant.
        const content = if (std.mem.endsWith(u8, content_raw, ":*")) content_raw[0 .. content_raw.len - 2] else content_raw;
        if (i > 0) w.writeAll(if (i + 1 == contents.len) " and " else ", ") catch return too_long;
        w.writeAll(content) catch return too_long;
    }
    w.writeAll(" commands in this project") catch return too_long;
    return w.buffered();
}

/// The text inside `<open>...)`, or null when `rule` is not that shape.
fn ruleBody(rule: []const u8, open: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rule, open) or !std.mem.endsWith(u8, rule, ")")) return null;
    const body = rule[open.len .. rule.len - 1];
    if (body.len == 0 or std.mem.indexOf(u8, body, ") ") != null) return null;
    return body;
}

const ApprovalMessageParts = struct {
    tool_name: []const u8 = "",
    body: []const u8 = "",
    /// repl-ux-03: a concrete allow-rule (e.g. "Bash(npm run)"), sliced
    /// directly out of the original `message` -- not copied -- when a
    /// "Suggested allow-rules: <rule>" line is present. Empty when none
    /// was derivable for this call.
    allow_rule: []const u8 = "",
};

/// Parse the "{name} [{RISK}]: {summary}" line `agent_tools.
/// buildApprovalDescription` produces. Every call site wraps that line
/// with extra context (a permission-rule or hook reason before it, an
/// advisory note or "Suggested allow-rules:" after it) -- every other
/// non-empty line is folded into the body with " \xc2\xb7 " so context
/// already computed upstream is shown rather than silently dropped, the
/// way the old single raw-message render effectively squashed embedded
/// newlines together with no separator at all.
fn parseApprovalMessage(message: []const u8, name_buf: []u8, body_buf: []u8) ApprovalMessageParts {
    var tool_name: []const u8 = "";
    var allow_rule: []const u8 = "";
    var body_pos: usize = 0;
    var first = true;
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var this_line = line;
        if (tool_name.len == 0) {
            inline for (.{ "LOW", "MEDIUM", "HIGH", "BLOCKED" }) |risk| {
                const marker = " [" ++ risk ++ "]: ";
                if (tool_name.len == 0) {
                    if (std.mem.indexOf(u8, line, marker)) |idx| {
                        const candidate = line[0..idx];
                        if (candidate.len > 0 and candidate.len <= name_buf.len and std.mem.indexOfScalar(u8, candidate, ' ') == null) {
                            @memcpy(name_buf[0..candidate.len], candidate);
                            tool_name = name_buf[0..candidate.len];
                            this_line = line[idx + marker.len ..];
                        }
                    }
                }
            }
        }
        if (allow_rule.len == 0) {
            const rule_marker = "Suggested allow-rules: ";
            if (std.mem.startsWith(u8, this_line, rule_marker)) {
                const rule_text = std.mem.trim(u8, this_line[rule_marker.len..], " \t");
                if (rule_text.len > 0) allow_rule = rule_text;
            }
        }
        if (!first and body_pos < body_buf.len) {
            const sep = " \xc2\xb7 ";
            const take_sep = @min(sep.len, body_buf.len - body_pos);
            @memcpy(body_buf[body_pos..][0..take_sep], sep[0..take_sep]);
            body_pos += take_sep;
        }
        const take = @min(this_line.len, body_buf.len - body_pos);
        @memcpy(body_buf[body_pos..][0..take], this_line[0..take]);
        body_pos += take;
        first = false;
    }
    return .{ .tool_name = tool_name, .body = body_buf[0..body_pos], .allow_rule = allow_rule };
}

/// Pure permission-mode cycle helper, factored out so the overlay state machine
/// is testable without driving the terminal. Applies getNext `n` times starting
/// from `initial`, mirroring N Shift+Tab presses inside the overlay (P3, PRD
/// #534).
pub fn applyModeCycles(initial: permission_decision.Mode, n: usize, bypass_available: bool) permission_decision.Mode {
    var mode = initial;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        mode = permission_mode_cycle.getNext(mode, bypass_available);
    }
    return mode;
}

pub fn runApprovalOverlayLoop(message: []const u8, bottom_margin_rows: usize) !ApprovalChoice {
    return runApprovalOverlayLoopWithMode(message, bottom_margin_rows, null, false);
}

/// Approval overlay loop with optional live permission-mode cycling. When
/// `mode` is non-null, Shift+Tab (back-tab) cycles it in place via
/// `permission_mode_cycle.getNext`, the header re-renders with the new mode's
/// short label, and the loop continues -- the selected option is unchanged
/// across cycles. The caller re-runs the
/// decision under the mutated mode after the overlay returns.
pub fn runApprovalOverlayLoopWithMode(
    message: []const u8,
    bottom_margin_rows: usize,
    mode: ?*permission_decision.Mode,
    bypass_available: bool,
) !ApprovalChoice {
    return runApprovalOverlayLoopWithCall(message, null, bottom_margin_rows, mode, bypass_available);
}

/// `runApprovalOverlayLoopWithMode` with the real tool call behind `message`,
/// when the caller knows it: the dialog then shows the command itself and an
/// edit's changed lines rather than only the message's one-line summary.
pub fn runApprovalOverlayLoopWithCall(
    message: []const u8,
    call: ?ApprovalCall,
    bottom_margin_rows: usize,
    mode: ?*permission_decision.Mode,
    bypass_available: bool,
) !ApprovalChoice {
    const fd = std.Io.File.stdin().handle;
    // repl-ux-03: the reference vertical Yes / "don't ask again" / No list
    // has 3 rows (0=Yes, 1=Yes-and-don't-ask-again, 2=No), replacing the
    // old 4-way Approve/Always/Deny/Cancel button bar. The dialog opens on
    // "Yes", so Enter approves the call that was asked about; Esc and `n`
    // still deny, and nothing is approved without a key press.
    var selected: usize = 0;

    // Everything the dialog shows except the selection and the mode is
    // worked out once: an edit's preview reads the file.
    var view: ApprovalView = undefined;
    view.init(message, call);
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    while (true) {
        renderApprovalOverlay(&view, selected, &surface, if (mode) |m| m.* else null);
        const nav = readApprovalNavEvent(fd) catch {
            surface.clear();
            return .cancel;
        };
        switch (nav) {
            .left => selected = if (selected == 0) 2 else selected - 1,
            .right => selected = (selected + 1) % 3,
            .cycle_mode => {
                // Cycle the permission mode in place; keep the selected button so
                // the selected option is not disturbed. No-op when the caller
                // did not pass a mode pointer.
                if (mode) |m| m.* = permission_mode_cycle.getNext(m.*, bypass_available);
            },
            .select => {
                surface.clear();
                return switch (selected) {
                    0 => .approve,
                    1 => .approve_always,
                    else => .deny,
                };
            },
            .approve => {
                surface.clear();
                return .approve;
            },
            .approve_always => {
                surface.clear();
                return .approve_always;
            },
            .deny => {
                surface.clear();
                return .deny;
            },
            .cancel => {
                surface.clear();
                return .cancel;
            },
            .none => {},
        }
    }
}

/// The real tool call behind an approval message, when the REPL knows it
/// (the runtime stamps it through `ApprovalHandler.setPending` right before
/// the gate may prompt). With it the dialog shows the command itself and an
/// edit's changed lines; without it, the dialog says what the message says.
pub const ApprovalCall = struct {
    tool_name: []const u8 = "",
    /// zcode's internal tool-args text (`key=value;...`), read with
    /// `arg_parse.getArg`.
    args: []const u8 = "",
    /// The workspace root: a relative path resolves against it and a path
    /// inside it is shown relative to it.
    cwd: []const u8 = "",
};

/// Most content rows (command lines or changed lines) an approval shows: the
/// transcript's edit block stops at the same count.
const APPROVAL_CONTENT_MAX_ROWS: usize = 12;
const APPROVAL_MAX_NOTES: usize = 8;

/// The message `agent_tools.buildApprovalDescription` builds, split into
/// its parts. Every slice borrows from the message.
const ApprovalLines = struct {
    /// The gated tool, from the "{name} [{RISK}]: {summary}" line.
    tool_name: []const u8 = "",
    /// That line's text after the risk tag.
    summary: []const u8 = "",
    /// Every other non-empty line, in order: why the call needs an answer
    /// (a rule, a hook) before the summary line, advisories after it. The
    /// "Suggested allow-rules:" line is not among them.
    notes: [APPROVAL_MAX_NOTES][]const u8 = undefined,
    note_count: usize = 0,
    allow_rule: []const u8 = "",
    /// The last "Suggested allow-rules:" line's rules: for a command split
    /// into segments, the segments that need the answer.
    segment_rules: []const u8 = "",
};

fn splitApprovalMessage(message: []const u8) ApprovalLines {
    var out = ApprovalLines{};
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (out.tool_name.len == 0) {
            if (approvalMainLine(line)) |main| {
                out.tool_name = main.name;
                out.summary = main.summary;
                continue;
            }
        }
        const rule_marker = "Suggested allow-rules: ";
        if (std.mem.startsWith(u8, line, rule_marker)) {
            const rule_text = std.mem.trim(u8, line[rule_marker.len..], " \t");
            if (out.allow_rule.len == 0 and rule_text.len > 0) out.allow_rule = rule_text;
            if (rule_text.len > 0) out.segment_rules = rule_text;
            continue;
        }
        if (out.note_count < out.notes.len) {
            out.notes[out.note_count] = line;
            out.note_count += 1;
        }
    }
    // No "{name} [{RISK}]:" line at all: the whole message is the summary.
    if (out.tool_name.len == 0 and out.summary.len == 0 and out.note_count > 0) {
        out.summary = out.notes[0];
        std.mem.copyForwards([]const u8, out.notes[0 .. out.note_count - 1], out.notes[1..out.note_count]);
        out.note_count -= 1;
    }
    return out;
}

const ApprovalMainLine = struct { name: []const u8, summary: []const u8 };

fn approvalMainLine(line: []const u8) ?ApprovalMainLine {
    inline for (.{ "LOW", "MEDIUM", "HIGH", "BLOCKED" }) |risk| {
        const marker = " [" ++ risk ++ "]: ";
        if (std.mem.indexOf(u8, line, marker)) |idx| {
            const candidate = line[0..idx];
            if (candidate.len > 0 and candidate.len <= 64 and std.mem.indexOfScalar(u8, candidate, ' ') == null) {
                return .{ .name = candidate, .summary = line[idx + marker.len ..] };
            }
        }
    }
    return null;
}

/// "No rule allows mkdir or touch yet" from the segment rules
/// "Bash(mkdir) Bash(touch)"; a general sentence when there are none.
fn segmentNote(out: []u8, segment_rules: []const u8) []const u8 {
    const fallback = "No rule allows every part of this command yet";
    // Shell grammar ("for", "do", "done") is not a command anyone allows.
    const keywords = [_][]const u8{ "for", "do", "done", "while", "until", "if", "then", "else", "elif", "fi", "case", "esac", "in", "select", "function", "{", "}" };
    var names: [6][]const u8 = undefined;
    var count: usize = 0;
    var rest = segment_rules;
    while (count < names.len) {
        const open = std.mem.indexOfScalar(u8, rest, '(') orelse break;
        const close = std.mem.indexOfScalarPos(u8, rest, open, ')') orelse break;
        const name = std.mem.trim(u8, rest[open + 1 .. close], " ");
        rest = rest[close + 1 ..];
        if (name.len == 0) continue;
        const grammar = for (keywords) |k| {
            if (std.mem.eql(u8, name, k)) break true;
        } else false;
        if (grammar) continue;
        names[count] = name;
        count += 1;
    }
    if (count == 0) return fallback;
    var w = std.Io.Writer.fixed(out);
    w.writeAll("No rule allows ") catch return fallback;
    for (names[0..count], 0..) |name, i| {
        if (i > 0) w.writeAll(if (i + 1 == count) " or " else ", ") catch return fallback;
        w.writeAll(name) catch return fallback;
    }
    w.writeAll(" yet") catch return fallback;
    return w.buffered();
}

/// An advisory the person should read before answering ("WARNING: runs
/// with the sandbox DISABLED", "Note: recursive force-remove ...") is
/// shown in the warning tone; every other note is secondary text.
fn approvalNoteTone(note: []const u8) repl_panel.TextTone {
    if (std.ascii.startsWithIgnoreCase(note, "warning") or std.ascii.startsWithIgnoreCase(note, "note:")) return .warning;
    return .muted;
}

const ApprovalPreviewKind = enum { none, command, diff };

/// What an approval dialog shows, worked out once per dialog.
const ApprovalView = struct {
    lines: ApprovalLines,
    title: []const u8,
    subject: []const u8,
    preview: ApprovalPreviewKind,
    /// The Bash command, for `.command`.
    command: []const u8,
    /// Changed lines in the transcript's stored edit-row shape
    /// ("│ <old no> <new no> <sign> <text>"), for `.diff`.
    diff_rows: [APPROVAL_CONTENT_MAX_ROWS][]const u8,
    diff_count: usize,
    /// Bytes of `diff_buf` the rows so far use (a MultiEdit adds a hunk's
    /// rows after the last one's).
    diff_used: usize,
    /// Changed lines past `APPROVAL_CONTENT_MAX_ROWS`.
    diff_more: usize,
    dont_ask: []const u8,
    subject_buf: [512]u8,
    diff_buf: [APPROVAL_CONTENT_MAX_ROWS * 256]u8,
    /// Room for a label naming several rules; the option wraps onto the
    /// rows under it (`repl_panel.OPTION_WRAP_MAX_ROWS`) and is cut with
    /// `…` on the last.
    dont_ask_buf: [600]u8,
    segment_note_buf: [256]u8,

    fn init(self: *ApprovalView, message: []const u8, call_in: ?ApprovalCall) void {
        self.lines = splitApprovalMessage(message);
        // The gate's internal reason for a split command says neither which
        // part needs the answer nor why; name the parts no rule allows.
        for (self.lines.notes[0..self.lines.note_count]) |*note| {
            if (std.mem.eql(u8, note.*, bash_segment_permission.REASON_PER_SEGMENT_ASK)) {
                note.* = segmentNote(&self.segment_note_buf, self.lines.segment_rules);
            }
        }
        self.title = dialogTitleForTool(self.lines.tool_name);
        self.subject = self.lines.summary;
        self.preview = .none;
        self.command = "";
        self.diff_count = 0;
        self.diff_used = 0;
        self.diff_more = 0;

        // The stamp is trusted only when it names the tool the message is
        // about: a prompt raised outside a dispatch would otherwise show the
        // previous call's arguments.
        const call: ?ApprovalCall = if (call_in) |c|
            (if (c.args.len > 0 and std.mem.eql(u8, c.tool_name, self.lines.tool_name)) c else null)
        else
            null;
        const name = self.lines.tool_name;

        self.dont_ask = dontAskAgainLabel(&self.dont_ask_buf, name, self.lines.allow_rule);
        if (call) |c| {
            if (isToolNamed(name, &.{ "Bash", "bash", "shell" })) {
                // The row names what the keypress saves, worked out the
                // way `permission_grant_store.record` works it out. The
                // message's first "Suggested allow-rules:" line is not
                // that when no rule can be saved: a split command's ask
                // then carries only the segment checker's suggestions,
                // which nothing writes -- the grant is the session-wide one.
                const command = arg_parse.getArg(c.args, "command") orelse "";
                if (permission_grant_store.bashRuleContents(rt.gpa, command) catch null) |contents| {
                    defer permission_grant_store.freeRules(rt.gpa, contents);
                    var views: [8][]const u8 = undefined;
                    const n = @min(contents.len, views.len);
                    for (contents[0..n], 0..) |content, i| views[i] = content;
                    self.dont_ask = if (contents.len <= views.len)
                        bashRulesLabel(&self.dont_ask_buf, views[0..n])
                    else
                        "Yes, and don't ask again for these commands in this project";
                } else {
                    self.dont_ask = sessionDontAskAgainLabel(&self.dont_ask_buf, name);
                }
            }
        }

        if (isToolNamed(name, &.{ "Bash", "bash", "shell" })) {
            self.preview = .command;
            if (call) |c| {
                self.command = std.mem.trim(u8, arg_parse.getArg(c.args, "command") orelse "", " \t\r\n");
                self.subject = std.mem.trim(u8, arg_parse.getArg(c.args, "description") orelse "", " \t\r\n\"'");
            } else if (std.mem.indexOf(u8, self.lines.summary, " -- ")) |sep| {
                // fullDetailForApproval's "{description} -- {command}".
                self.subject = self.lines.summary[0..sep];
                self.command = self.lines.summary[sep + 4 ..];
            } else {
                self.subject = "";
                self.command = self.lines.summary;
            }
            if (self.command.len == 0) {
                self.preview = .none;
                self.subject = self.lines.summary;
            }
            return;
        }

        const c = call orelse {
            if (isToolNamed(name, &.{ "WebFetch", "web_fetch" }) and std.mem.startsWith(u8, self.subject, "fetch ")) {
                self.subject = self.subject["fetch ".len..];
            }
            return;
        };

        if (isToolNamed(name, &.{ "Edit", "edit", "file_edit", "Write", "write", "file_write" })) {
            const path = arg_parse.primaryPathArg(c.args) orelse return;
            self.subject = displayPathInto(&self.subject_buf, path, c.cwd);
            var full_buf: [4096]u8 = undefined;
            const full = if (path.len > 0 and path[0] != '/' and c.cwd.len > 0)
                std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ c.cwd, path }) catch path
            else
                path;
            if (isToolNamed(name, &.{ "Write", "write", "file_write" })) {
                const content = arg_parse.getArg(c.args, "content") orelse return;
                self.buildDiff(full, "", content, 1);
            } else {
                const old_text = arg_parse.getArg(c.args, "old_string") orelse return;
                const new_text = arg_parse.getArg(c.args, "new_string") orelse return;
                self.buildDiff(full, old_text, new_text, editStartLine(path, c.cwd, old_text));
            }
            if (self.diff_count > 0) self.preview = .diff;
            return;
        }
        if (isToolNamed(name, &.{ "MultiEdit", "multi_edit" })) {
            const path = arg_parse.primaryPathArg(c.args) orelse return;
            self.subject = displayPathInto(&self.subject_buf, path, c.cwd);
            var full_buf: [4096]u8 = undefined;
            const full = absoluteToolPath(&full_buf, path, c.cwd);
            // Every hunk, in order, as one list of changed lines; the cap
            // and its "+N more lines" row cover the list as a whole.
            const edits_json = arg_parse.getArg(c.args, "edits") orelse return;
            var parsed = rt.json_safe.parseFromSlice(std.json.Value, rt.gpa, edits_json, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .array) return;
            // The whole change at once when it can be worked out: the file
            // as it is and as it will be after every edit, in order -- one
            // diff whose hunks are numbered and spaced the way an Edit's
            // are. Otherwise each edit's own lines, one after another.
            if (multiEditOutcome(rt.gpa, full, parsed.value.array.items)) |outcome| {
                defer rt.gpa.free(outcome.before);
                defer rt.gpa.free(outcome.after);
                self.buildDiff(full, outcome.before, outcome.after, 1);
                if (self.diff_count > 0) self.preview = .diff;
                return;
            }
            for (parsed.value.array.items) |edit| {
                if (edit != .object) continue;
                const old_text = jsonStringField(edit.object, "old_string") orelse continue;
                const new_text = jsonStringField(edit.object, "new_string") orelse continue;
                self.buildDiff(full, old_text, new_text, editStartLine(path, c.cwd, old_text));
            }
            if (self.diff_count > 0) self.preview = .diff;
            return;
        }
        if (isToolNamed(name, &.{ "NotebookEdit", "notebook_edit" })) {
            const path = arg_parse.primaryPathArg(c.args) orelse return;
            self.subject = displayPathInto(&self.subject_buf, path, c.cwd);
            var full_buf: [4096]u8 = undefined;
            const full = absoluteToolPath(&full_buf, path, c.cwd);
            // The same precedence as the dispatch (`tool_dispatch`'s notebook
            // handler), so the preview is of the edit that will be made.
            const source = arg_parse.getArg(c.args, "source") orelse arg_parse.getArg(c.args, "new_source") orelse arg_parse.getArg(c.args, "content") orelse "";
            const edit_mode = std.mem.trim(u8, arg_parse.getArg(c.args, "edit_mode") orelse "", " \t\r\n");
            const target = arg_parse.getArg(c.args, "cell_number") orelse arg_parse.getArg(c.args, "cell_id");
            // The cell's lines as they are now, for a replace or a delete;
            // a new cell has none. Line numbers count within the cell.
            const adds_cell = std.ascii.eqlIgnoreCase(edit_mode, "insert") or std.ascii.eqlIgnoreCase(edit_mode, "append");
            const deletes_cell = std.ascii.eqlIgnoreCase(edit_mode, "delete");
            const old_owned: ?[]u8 = if (adds_cell) null else notebookCellSource(rt.gpa, full, target);
            defer if (old_owned) |o| rt.gpa.free(o);
            self.buildDiff(full, old_owned orelse "", if (deletes_cell) "" else source, 1);
            if (self.diff_count > 0) self.preview = .diff;
            return;
        }
        if (isToolNamed(name, &.{ "WebFetch", "web_fetch" })) {
            if (arg_parse.getArg(c.args, "url")) |url| self.subject = url;
            return;
        }
        if (isToolNamed(name, &.{ "WebSearch", "web_search" })) {
            if (arg_parse.getArg(c.args, "query") orelse arg_parse.getArg(c.args, "q")) |q| self.subject = q;
            return;
        }
    }

    /// The changed lines exactly as the transcript will show them once the
    /// edit is applied (`repl_edit.formatEditPreview`): the same line diff,
    /// one number column, the same context lines. The rows are kept plain,
    /// without the block's call and summary rows.
    fn buildDiff(self: *ApprovalView, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize) void {
        var block_buf: [8192]u8 = undefined;
        const block = repl_edit.formatEditPreview(&block_buf, path, old_text, new_text, start_line);
        var pos: usize = self.diff_used;
        defer self.diff_used = pos;
        var it = std.mem.splitScalar(u8, block, '\n');
        var index: usize = 0;
        while (it.next()) |raw| : (index += 1) {
            // Row 0 is the call, row 1 its "+N -M" summary.
            if (index < 2 or raw.len == 0) continue;
            if (self.diff_count >= APPROVAL_CONTENT_MAX_ROWS) {
                self.diff_more += 1;
                continue;
            }
            if (pos + raw.len > self.diff_buf.len) {
                self.diff_more += 1;
                continue;
            }
            const row = repl_markdown.stripAnsiInto(self.diff_buf[pos..], raw);
            self.diff_rows[self.diff_count] = row;
            self.diff_count += 1;
            pos += row.len;
        }
    }
};

fn isToolNamed(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// `path` as a person reads it: relative to the workspace when inside it,
/// `~/...` when under the home directory, as given otherwise.
fn displayPathInto(out: []u8, path: []const u8, cwd: []const u8) []const u8 {
    if (cwd.len > 0 and std.mem.startsWith(u8, path, cwd) and path.len > cwd.len + 1 and path[cwd.len] == '/') {
        return path[cwd.len + 1 ..];
    }
    if (@import("../core/env.zig").getenv("HOME")) |home| {
        if (home.len > 1 and std.mem.startsWith(u8, path, home) and path.len > home.len and path[home.len] == '/') {
            return std.fmt.bufPrint(out, "~{s}", .{path[home.len..]}) catch path;
        }
    }
    return path;
}

/// The 1-based line an Edit's `old_string` starts on, read from the file as
/// it is now; 1 when the file or the text cannot be found (the edit will
/// then fail, and say so).
fn editStartLine(path: []const u8, cwd: []const u8, old_text: []const u8) usize {
    if (old_text.len == 0) return 1;
    var path_buf: [4096]u8 = undefined;
    const full = if (path.len > 0 and path[0] != '/' and cwd.len > 0)
        std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ cwd, path }) catch return 1
    else
        path;
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, full, rt.gpa, .limited(8 * 1024 * 1024)) catch return 1;
    defer rt.gpa.free(bytes);
    const at = std.mem.indexOf(u8, bytes, old_text) orelse return 1;
    return std.mem.count(u8, bytes[0..at], "\n") + 1;
}

const MultiEditOutcome = struct { before: []u8, after: []u8 };

/// The file at `path` now, and as a MultiEdit's `edits` leave it (each
/// applied in order to the result of the one before). Null when the file
/// cannot be read, is longer than the line diff takes exactly, or an edit's
/// text is not in it -- the edit will fail and say so.
///
/// The bound is `repl_edit.LCS_MAX_LINES`, on both sides: past it the
/// line diff keeps only the common first and last lines and shows the
/// whole middle as removed and re-added, so two edits far apart in a long
/// file would preview every unchanged line between them as changed.
fn multiEditOutcome(allocator: std.mem.Allocator, path: []const u8, edits: []const std.json.Value) ?MultiEditOutcome {
    const before = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(1 << 20)) catch return null;
    if (std.mem.count(u8, before, "\n") >= repl_edit.LCS_MAX_LINES) {
        allocator.free(before);
        return null;
    }
    var after = allocator.dupe(u8, before) catch {
        allocator.free(before);
        return null;
    };
    for (edits) |edit| {
        const ok = blk: {
            if (edit != .object) break :blk false;
            const old_text = jsonStringField(edit.object, "old_string") orelse break :blk false;
            const new_text = jsonStringField(edit.object, "new_string") orelse break :blk false;
            if (old_text.len == 0) break :blk false;
            const replace_all = if (edit.object.get("replace_all")) |v| v == .bool and v.bool else false;
            const next = if (replace_all) all: {
                if (std.mem.indexOf(u8, after, old_text) == null) break :blk false;
                break :all std.mem.replaceOwned(u8, allocator, after, old_text, new_text) catch break :blk false;
            } else one: {
                const at = std.mem.indexOf(u8, after, old_text) orelse break :blk false;
                break :one std.mem.concat(allocator, u8, &.{ after[0..at], new_text, after[at + old_text.len ..] }) catch break :blk false;
            };
            allocator.free(after);
            after = next;
            break :blk true;
        };
        if (!ok) {
            allocator.free(before);
            allocator.free(after);
            return null;
        }
    }
    if (std.mem.count(u8, after, "\n") >= repl_edit.LCS_MAX_LINES) {
        allocator.free(before);
        allocator.free(after);
        return null;
    }
    return .{ .before = before, .after = after };
}

/// `path` made absolute against `cwd` when it is relative.
fn absoluteToolPath(out: []u8, path: []const u8, cwd: []const u8) []const u8 {
    if (path.len > 0 and path[0] != '/' and cwd.len > 0) {
        return std.fmt.bufPrint(out, "{s}/{s}", .{ cwd, path }) catch path;
    }
    return path;
}

fn jsonStringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// The source of the notebook cell a NotebookEdit names -- by its nbformat
/// `id`, or by a 0-based position when the target is a number -- as it is
/// on disk now. Null when the notebook, the cell or its source cannot be
/// read. Caller owns the result.
fn notebookCellSource(allocator: std.mem.Allocator, notebook_path: []const u8, target_raw: ?[]const u8) ?[]u8 {
    const target = std.mem.trim(u8, target_raw orelse return null, " \t\r\n");
    if (target.len == 0) return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, notebook_path, allocator, .limited(16 * 1024 * 1024)) catch return null;
    defer allocator.free(bytes);
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const cells = parsed.value.object.get("cells") orelse return null;
    if (cells != .array) return null;
    const position: ?usize = std.fmt.parseInt(usize, target, 10) catch null;
    for (cells.array.items, 0..) |cell, index| {
        if (cell != .object) continue;
        const matches = if (position) |p|
            p == index
        else if (jsonStringField(cell.object, "id")) |id|
            std.mem.eql(u8, id, target)
        else
            false;
        if (!matches) continue;
        const source = cell.object.get("source") orelse return null;
        switch (source) {
            .string => |s| return allocator.dupe(u8, s) catch null,
            .array => |lines| {
                var out: std.ArrayList(u8) = .empty;
                for (lines.items) |line| {
                    if (line != .string) continue;
                    out.appendSlice(allocator, line.string) catch {
                        out.deinit(allocator);
                        return null;
                    };
                }
                return out.toOwnedSlice(allocator) catch null;
            },
            else => return null,
        }
    }
    return null;
}

/// Lower-case ASCII copy of `text` (mode labels for the hint row).
fn lowerInto(out: []u8, text: []const u8) []const u8 {
    const n = @min(out.len, text.len);
    for (text[0..n], 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out[0..n];
}

/// Take `want` rows from `left` when that many are left.
fn takeRows(left: *usize, want: usize) bool {
    if (left.* < want) return false;
    left.* -= want;
    return true;
}

/// repl-ux-03 + brand book: the approval dialog. A mint rule, the
/// tool-specific title in bold sand ("Bash command", "Edit file"), the
/// subject (the command's description, the file, the URL), the command or
/// the changed lines, any advisory, the literal question "Do you want to
/// proceed?", the numbered Yes / "don't ask again" / No list, the keys,
/// and the mint-dim rule -- in place of the composer, with the status line
/// left on the last row.
///
/// `room` is the rows the panel may take. The title, the three options and
/// the two rules always show; the rest is fitted in by importance.
fn buildApprovalPanel(
    panel: *repl_panel.Panel,
    view: *const ApprovalView,
    selected: usize,
    mode: ?permission_decision.Mode,
    room: usize,
) void {
    // The command or the changed lines, at full length.
    var content = repl_panel.Panel.init(panel.style, panel.cols);
    switch (view.preview) {
        .none => {},
        .command => _ = content.wrapped(2, view.command, .plain, APPROVAL_CONTENT_MAX_ROWS),
        .diff => {
            var i: usize = 0;
            while (i < view.diff_count) : (i += 1) appendDiffRow(&content, view.diff_rows[i]);
        },
    }
    var notes = repl_panel.Panel.init(panel.style, panel.cols);
    var n: usize = 0;
    while (n < view.lines.note_count) : (n += 1) {
        const note = view.lines.notes[n];
        _ = notes.wrapped(0, note, approvalNoteTone(note), 3);
    }
    const more_rows: usize = if (view.preview == .diff and view.diff_more > 0) 1 else 0;
    // The options wrap rather than lose their ends on a narrow terminal, and
    // a "don't ask again" label that names a long rule wraps rather than
    // losing the end of the rule.
    const labels = [_][]const u8{ "Yes", view.dont_ask, "No, and tell zcode what to do differently" };
    var option_rows: usize = 0;
    for (labels, 0..) |label, i| option_rows += panel.optionRows(.{ .label = label, .number = i + 1, .wrap = true });
    // On a terminal too short for the extra rows the labels are cut instead:
    // the title and both rules come first.
    const wrap = room >= 3 + option_rows;
    if (!wrap) option_rows = labels.len;

    // Title, the options and the two rules always show.
    var left = room -| (3 + option_rows);
    const show_question = takeRows(&left, 1);
    const show_hint = takeRows(&left, 1);
    const show_subject = view.subject.len > 0 and takeRows(&left, 1);
    const note_rows = @min(notes.rowCount(), left);
    left -= note_rows;
    const content_rows = @min(content.rowCount() + more_rows, left);
    left -= content_rows;
    const blank_after_header = (content_rows + note_rows) > 0 and takeRows(&left, 1);
    const blank_before_question = (content_rows + note_rows) > 0 and takeRows(&left, 1);
    const blank_before_hint = show_hint and takeRows(&left, 1);

    panel.rule(.accent);
    panel.title(view.title, .decision);
    if (show_subject) panel.subject(view.subject);
    if (blank_after_header) panel.blank();
    if (content_rows > 0) {
        // When the rows do not all fit, the last one says how many are left.
        const total = content.rowCount() + more_rows;
        const cut = content_rows < total;
        const shown = if (cut) content_rows - 1 else @min(content_rows, content.rowCount());
        var i: usize = 0;
        while (i < shown) : (i += 1) panel.painted(content.row(i));
        if (cut or more_rows > 0) {
            const hidden = (content.rowCount() - shown) + view.diff_more;
            var more_buf: [64]u8 = undefined;
            const more = std.fmt.bufPrint(&more_buf, "{s} +{d} more line{s}", .{ repl_panel.ELLIPSIS, hidden, if (hidden == 1) "" else "s" }) catch repl_panel.ELLIPSIS;
            panel.line(2, more, .muted);
        }
    }
    var k: usize = 0;
    while (k < note_rows) : (k += 1) panel.painted(notes.row(k));
    if (blank_before_question) panel.blank();
    if (show_question) panel.text(0, "Do you want to proceed?");
    for (labels, 0..) |label, i| {
        panel.option(.{ .label = label, .number = i + 1, .selected = i == selected, .wrap = wrap });
    }
    if (blank_before_hint) panel.blank();
    if (show_hint) {
        var hint_buf: [160]u8 = undefined;
        var mode_buf: [40]u8 = undefined;
        const keys = "enter to confirm" ++ repl_panel.HINT_SEP ++ "esc to cancel";
        // The mode the answer is decided under, and how to change it; a
        // narrow terminal drops the mode's name, then the mode key, rather
        // than cut the row.
        const with_mode = if (mode) |m|
            std.fmt.bufPrint(&hint_buf, keys ++ repl_panel.HINT_SEP ++ "shift+tab to change mode (now {s})", .{lowerInto(&mode_buf, permission_mode_cycle.label(m))}) catch keys
        else
            keys;
        const with_key = keys ++ repl_panel.HINT_SEP ++ "shift+tab to change mode";
        const hint = if (wcwidth.displayWidth(with_mode) <= panel.width)
            with_mode
        else if (mode != null and wcwidth.displayWidth(with_key) <= panel.width)
            with_key
        else
            keys;
        panel.hint(hint);
    }
    panel.rule(.accent_dim);
}

/// One changed line, painted exactly as the transcript paints its edit rows:
/// the row is painted as part of an Edit block, which is what gives its
/// number, sign and text their colours.
fn appendDiffRow(panel: *repl_panel.Panel, stored: []const u8) void {
    const options = .{ .color_enabled = panel.style.color, .theme = panel.style.theme };
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const rows = [_][]const u8{ figures.BLACK_CIRCLE ++ " Edit", stored };
    const painted = repl_render.renderBrandTranscriptRow(&w, &rows, 1, panel.width, options) catch false;
    if (painted) {
        panel.painted(std.mem.trimEnd(u8, w.buffered(), "\n"));
        return;
    }
    // No colour (or no tty): the same row, unstyled.
    panel.text(0, stored);
}

fn renderApprovalOverlay(view: *const ApprovalView, selected: usize, surface: *repl_panel.Surface, mode: ?permission_decision.Mode) void {
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildApprovalPanel(&panel, view, selected, mode, questionRoom(surface.bottom_margin_rows));
    surface.paint(&panel);
}

/// How many rows the approval dialog for `message` takes. The frame under
/// it is painted with its transcript ending above that many rows, so the
/// newest rows stay in view while the dialog is open.
pub fn approvalPanelRows(message: []const u8, call: ?ApprovalCall, bottom_margin_rows: usize, mode: ?permission_decision.Mode) usize {
    var view: ApprovalView = undefined;
    view.init(message, call);
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildApprovalPanel(&panel, &view, 2, mode, questionRoom(bottom_margin_rows));
    return panel.rowCount();
}

/// What the transcript's call row shows for the call an approval is about:
/// the command, the file, the URL or the query.
pub fn approvalCallDetail(call: ApprovalCall) []const u8 {
    const name = call.tool_name;
    if (isToolNamed(name, &.{ "Bash", "bash", "shell" })) return std.mem.trim(u8, arg_parse.getArg(call.args, "command") orelse "", " \t\r\n");
    if (arg_parse.primaryPathArg(call.args)) |path| return path;
    if (arg_parse.getArg(call.args, "url")) |url| return url;
    if (arg_parse.getArg(call.args, "query") orelse arg_parse.getArg(call.args, "pattern")) |q| return q;
    return "";
}

/// Rows a dialog may take: everything above the status line, less two rows
/// of transcript when the terminal is tall enough to spare them.
fn approvalRoom(bottom_margin_rows: usize) usize {
    const room = repl_panel.capacity(terminalRows(), bottom_margin_rows);
    return if (room > 16) room - 2 else room;
}

/// Rows a question asked in the middle of a turn (an approval, an
/// AskUserQuestion) may take. The transcript ends a blank row above it, and
/// at least the last three rows of it -- what led to the question -- stay
/// in view when the terminal can spare them.
fn questionRoom(bottom_margin_rows: usize) usize {
    const room = repl_panel.capacity(terminalRows(), bottom_margin_rows);
    return if (room > 16) room - 4 else room;
}

/// Rows the help panel may take: it fills the screen up to one blank row
/// under the first transcript row (the `/help` echo on a fresh screen).
fn helpRoom(bottom_margin_rows: usize) usize {
    const room = repl_panel.capacity(terminalRows(), bottom_margin_rows);
    return if (room > 16) room - 3 else room;
}

pub fn readApprovalNavEvent(fd: std.posix.fd_t) !ApprovalNavEvent {
    // A resize: the dialog paints itself again at the new size.
    if (!repl_input.waitByteOrResize(fd)) return .none;
    const ch = try readOneByte(fd);
    return switch (ch) {
        '\r', '\n' => .select,
        '\t' => .right,
        0x03, 0x04 => .cancel,
        'y', 'Y' => .approve,
        'a', 'A' => .approve_always,
        'n', 'N' => .deny,
        0x1b => parseApprovalEscape(fd),
        else => .none,
    };
}

fn parseApprovalEscape(fd: std.posix.fd_t) ApprovalNavEvent {
    // Check if more bytes follow within 30ms. If not, it's a bare Escape = cancel.
    var poll_fds = [1]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = std.posix.poll(&poll_fds, 30) catch 0;
    if (ready == 0) return .cancel;

    const second = readOneByte(fd) catch return .cancel;
    // Swallow terminal capability replies (DCS/OSC/SOS/PM/APC) rather than
    // reading their ESC as a cancel. See drainStringTerminated.
    if (second == 'P' or second == ']' or second == 'X' or second == '^' or second == '_') {
        drainStringTerminated(fd);
        return .none;
    }
    if (second != '[') return .cancel;

    // Capture the CSI parameter bytes plus the final byte so we can recognise
    // both the legacy back-tab form (ESC [ Z) and the Kitty form
    // (ESC [ 9 ; <mods> u) for Shift+Tab. The parameter bytes were previously
    // discarded, which silently dropped Kitty Shift+Tab in this overlay.
    var seq: [32]u8 = undefined;
    var len: usize = 0;
    var final = readOneByte(fd) catch return .none;
    while (!(final >= 0x40 and final <= 0x7E)) {
        if (len < seq.len) {
            seq[len] = final;
            len += 1;
        }
        if (len >= seq.len) return .none;
        final = readOneByte(fd) catch return .none;
    }

    // Kitty keyboard protocol: CSI <codepoint>;<mods>u. Tab is codepoint 9;
    // mods > 1 means a modifier (Shift) was held -> Shift+Tab.
    if (final == 'u') {
        if (repl_input.parseKittyKeyPayload(seq[0..len])) |key| {
            if (key.codepoint == 9 and key.mods > 1) return .cycle_mode;
        }
        return .none;
    }

    return switch (final) {
        // Back-tab (Shift+Tab) cycles the permission mode rather than moving the
        // button selection left (P3, PRD #534).
        'Z' => .cycle_mode,
        'A', 'D' => .left,
        'B', 'C' => .right,
        else => .none,
    };
}

// ── Inline ask-user prompt (non-fullscreen) ──

pub fn runInlineAskUserPrompt(allocator: std.mem.Allocator, question: []const u8, choices: []const []const u8) ![]u8 {
    const stdout = std_io.stdoutWriter();
    const stdin = std_io.stdinReader();

    var details: ask_presentation.Details = .{};
    const multi = ask_presentation.lookup(question, &details) and details.shape.multi_select and choices.len > 0;

    try stdout.print("question: {s}\n", .{question});
    for (choices, 0..) |choice, idx| {
        try stdout.print("  {d}) {s}\n", .{ idx + 1, choice });
    }
    try stdout.writeAll(if (multi) "Select option numbers, separated by commas [default: 1] > " else "Select option number [default: 1] > ");

    var buf: [64]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const b = stdin.readByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (b == '\n' or b == '\r') break;
        if (len < buf.len) {
            buf[len] = b;
            len += 1;
        }
    }
    try stdout.writeByte('\n');

    const trimmed = std.mem.trim(u8, buf[0..len], " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, choices[0]);
    if (multi) {
        if (parseOptionNumberList(trimmed, choices.len)) |marks| return joinCheckedChoices(allocator, choices, marks);
    }
    const idx = std.fmt.parseInt(usize, trimmed, 10) catch 0;
    if (idx >= 1 and idx <= choices.len) return allocator.dupe(u8, choices[idx - 1]);
    return allocator.dupe(u8, trimmed);
}

/// "1,3" (or "1 3") as a set of 0-based options, or null when any part is
/// not an option number.
fn parseOptionNumberList(text: []const u8, count: usize) ?u64 {
    var marks: u64 = 0;
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |part| {
        const n = std.fmt.parseInt(usize, part, 10) catch return null;
        if (n < 1 or n > count or n > 64) return null;
        marks |= @as(u64, 1) << @intCast(n - 1);
    }
    return if (marks == 0) null else marks;
}

// ── Fullscreen ask-user overlay ──

pub fn runAskUserOverlayLoop(allocator: std.mem.Allocator, question: []const u8, choices: []const []const u8, bottom_margin_rows: usize) ![]u8 {
    const default_contexts = [_]keybindings.BindingContext{ .Confirmation, .Select };
    return runAskUserOverlayLoopWithBindings(allocator, question, choices, bottom_margin_rows, null, &default_contexts);
}

pub fn runAskUserOverlayLoopWithBindings(
    allocator: std.mem.Allocator,
    question: []const u8,
    choices: []const []const u8,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
    contexts: []const keybindings.BindingContext,
) ![]u8 {
    const fd = std.Io.File.stdin().handle;
    var selected: usize = 0;
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };
    // AskUserQuestion's header and option descriptions, when the tool
    // stamped them for this question.
    var details: ask_presentation.Details = .{};
    const has_details = ask_presentation.lookup(question, &details);
    // A multiSelect question: space marks options, enter answers with the
    // marked ones (or the highlighted one when none is marked).
    const multi = has_details and details.shape.multi_select and choices.len > 0;
    var checked: u64 = 0;

    while (true) {
        renderAskUserOverlay(question, choices, if (has_details) &details else null, selected, if (multi) checked else null, &surface);
        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            surface.clear();
            if (has_details) return allocator.dupe(u8, ask_presentation.DECLINED);
            return allocator.dupe(u8, "cancel");
        };
        const ev = resolvePickerBinding(bindings, contexts, key.chord, key.event);

        if (multi and (ev == .toggle or (ev == .char and key.char == ' '))) {
            if (selected < 64) checked ^= @as(u64, 1) << @intCast(selected);
            continue;
        }

        switch (ev) {
            .up => {
                if (choices.len > 0) selected = if (selected == 0) choices.len - 1 else selected - 1;
            },
            .down, .next, .tab, .shift_tab => {
                if (choices.len > 0) selected = (selected + 1) % choices.len;
            },
            .select, .toggle => {
                surface.clear();
                if (choices.len == 0) return allocator.dupe(u8, "continue");
                if (multi) return joinCheckedChoices(allocator, choices, if (checked == 0) @as(u64, 1) << @intCast(@min(selected, 63)) else checked);
                return allocator.dupe(u8, choices[selected]);
            },
            .cancel => {
                surface.clear();
                // A model's question dismissed is a question not answered;
                // it must not come back as one of its options.
                if (has_details) return allocator.dupe(u8, ask_presentation.DECLINED);
                if (choices.len == 0) return allocator.dupe(u8, "cancel");
                const fallback = if (choices.len >= 2) choices[1] else choices[selected];
                return allocator.dupe(u8, fallback);
            },
            .char => {
                if ((key.char == 'q' or key.char == 'Q') and choices.len == 0) {
                    surface.clear();
                    return allocator.dupe(u8, "cancel");
                }
            },
            .backspace, .none => {},
        }
    }
}

/// The marked options' labels in list order, joined with ", " -- the
/// answer a multiSelect question gives.
fn joinCheckedChoices(allocator: std.mem.Allocator, choices: []const []const u8, checked: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (choices, 0..) |choice, i| {
        if (i >= 64 or checked & (@as(u64, 1) << @intCast(i)) == 0) continue;
        if (out.items.len > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, choice);
    }
    return out.toOwnedSlice(allocator);
}

fn renderAskUserOverlay(question: []const u8, choices: []const []const u8, details: ?*const ask_presentation.Details, selected: usize, checked: ?u64, surface: *repl_panel.Surface) void {
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildAskUserPanel(&panel, question, choices, details, selected, checked, questionRoom(surface.bottom_margin_rows));
    surface.paint(&panel);
}

/// How many rows the question dialog for `question` takes; see
/// `approvalPanelRows`.
pub fn askUserPanelRows(question: []const u8, choices: []const []const u8, bottom_margin_rows: usize) usize {
    var details: ask_presentation.Details = .{};
    const has_details = ask_presentation.lookup(question, &details);
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    const checked: ?u64 = if (has_details and details.shape.multi_select) 0 else null;
    buildAskUserPanel(&panel, question, choices, if (has_details) &details else null, 0, checked, questionRoom(bottom_margin_rows));
    return panel.rowCount();
}

/// The question dialog (AskUserQuestion, and every one-question choice
/// the REPL asks itself). The question is the bold sand title when it fits
/// on one row; a longer one is set as wrapped text under a "Question"
/// title. An AskUserQuestion header is the muted subject under the title,
/// and an option's description follows its label, muted, in a column. The
/// choices are a vertical list -- the keys that move through them are up
/// and down (and tab) -- and the hint names the keys that end the dialog.
fn buildAskUserPanel(
    panel: *repl_panel.Panel,
    question: []const u8,
    choices: []const []const u8,
    details: ?*const ask_presentation.Details,
    selected: usize,
    /// The marked options of a multiSelect question; null for a question
    /// that takes one answer.
    checked: ?u64,
    room: usize,
) void {
    const q = std.mem.trim(u8, question, " \t\r\n");
    var clean_buf: [2048]u8 = undefined;
    const q_clean = sanitizeText(q, &clean_buf);
    const fits = std.mem.indexOfScalar(u8, q, '\n') == null and wcwidth.displayWidth(q_clean) <= panel.width;
    var header_clean_buf: [128]u8 = undefined;
    const header_text = if (details) |d| sanitizeText(std.mem.trim(u8, d.header(), " \t\r\n"), &header_clean_buf) else "";
    // The header is the subject; when the call asks several questions it
    // also says which one this is.
    var header_buf: [192]u8 = undefined;
    const header = blk: {
        const d = details orelse break :blk header_text;
        if (d.shape.total <= 1) break :blk header_text;
        if (header_text.len == 0) break :blk std.fmt.bufPrint(&header_buf, "question {d} of {d}", .{ d.shape.index, d.shape.total }) catch header_text;
        break :blk std.fmt.bufPrint(&header_buf, "{s}" ++ repl_panel.HINT_SEP ++ "question {d} of {d}", .{ header_text, d.shape.index, d.shape.total }) catch header_text;
    };
    // A multiSelect option carries its mark in front of the label.
    const mark_cells: usize = if (checked != null) 2 else 0;
    // Descriptions line up on one column: the widest label's.
    var label_cells: usize = 0;
    if (details) |d| {
        for (choices) |choice| {
            if (d.description(choice).len > 0) label_cells = @max(label_cells, wcwidth.displayWidth(choice) + mark_cells);
        }
    }

    // Title and the two rules always show, and every choice, wrapped rather
    // than cut on a narrow terminal.
    var choices_panel = repl_panel.Panel.init(panel.style, panel.cols);
    for (choices, 0..) |choice, i| {
        const description = if (details) |d| d.description(choice) else "";
        choices_panel.option(.{ .label = choice, .selected = i == selected, .description = description, .label_cells = if (description.len > 0) label_cells else 0, .wrap = true });
    }
    var left = room -| (3 + choices_panel.rowCount());
    const show_subject = header.len > 0 and takeRows(&left, 1);
    const show_hint = takeRows(&left, 1);
    var body = repl_panel.Panel.init(panel.style, panel.cols);
    if (!fits) _ = body.wrapped(0, q, .plain, 8);
    const body_rows = @min(body.rowCount(), left);
    left -= body_rows;
    const blank_before_options = choices.len > 0 and takeRows(&left, 1);
    const blank_before_hint = show_hint and takeRows(&left, 1);

    panel.rule(.accent);
    if (fits) {
        panel.title(q_clean, .decision);
        if (show_subject) panel.subject(header);
    } else {
        panel.title("Question", .decision);
        if (show_subject) panel.subject(header);
        var i: usize = 0;
        while (i < body_rows) : (i += 1) panel.painted(body.row(i));
    }
    if (blank_before_options) panel.blank();
    for (choices, 0..) |choice, i| {
        const description = if (details) |d| d.description(choice) else "";
        var marked_buf: [512]u8 = undefined;
        const label = if (checked) |marks| blk: {
            const on = i < 64 and marks & (@as(u64, 1) << @intCast(i)) != 0;
            break :blk std.fmt.bufPrint(&marked_buf, "{s} {s}", .{ if (on) MULTI_SELECT_ON else MULTI_SELECT_OFF, choice }) catch choice;
        } else choice;
        panel.option(.{ .label = label, .selected = i == selected, .description = description, .label_cells = if (description.len > 0) label_cells else 0, .wrap = true });
    }
    if (blank_before_hint) panel.blank();
    if (show_hint) {
        panel.hint(if (choices.len == 0)
            "enter to continue" ++ repl_panel.HINT_SEP ++ "esc to cancel"
        else if (checked != null)
            "space to mark" ++ repl_panel.HINT_SEP ++ "enter to answer" ++ repl_panel.HINT_SEP ++ "esc to cancel"
        else
            "enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel");
    }
    panel.rule(.accent_dim);
}

/// A multiSelect option's mark: filled when marked, the same squares the
/// checklist uses.
const MULTI_SELECT_ON = repl_edit.TODO_ACTIVE_MARK;
const MULTI_SELECT_OFF = repl_edit.TODO_PENDING_MARK;

// ── Trust-gate overlay (ui-dialogs-01) ──

/// Number of body lines the trust gate reserves above the title row. Capping the
/// rendered capability list keeps the overlay inside the bottom margin even when
/// a workspace enumerates many capabilities; the remainder are summarized with a
/// trailing "+N more" line.
const TRUST_GATE_MAX_BODY_ROWS: usize = 8;

/// Fullscreen trust-gate overlay (ui-dialogs-01). Renders a title, a list of the
/// detected dangerous-capability lines (NAMES / paths only -- the caller is
/// responsible for never passing secret values), and a two-choice Select. The
/// `choices` are typically `["No, exit", "Yes, proceed"]`. Returns the selected
/// index. Esc / Ctrl-C / Ctrl-D map to the FIRST choice ("No, exit"), so the
/// safe default on a stray keystroke is to decline trust, mirroring the
/// reference's `gracefulShutdownSync(1)` on decline.
pub fn runTrustGateOverlayLoop(
    title: []const u8,
    body_lines: []const []const u8,
    choices: []const []const u8,
    bottom_margin_rows: usize,
) !usize {
    const fd = std.Io.File.stdin().handle;
    var selected: usize = 0; // default to the first ("No, exit") for safety.

    while (true) {
        renderTrustGateOverlay(title, body_lines, choices, selected, bottom_margin_rows);
        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearTrustGateOverlay(body_lines.len, bottom_margin_rows);
            return 0;
        };
        switch (key.event) {
            .up => {
                if (choices.len > 0) selected = if (selected == 0) choices.len - 1 else selected - 1;
            },
            .down, .next, .tab, .shift_tab => {
                if (choices.len > 0) selected = (selected + 1) % choices.len;
            },
            .select, .toggle => {
                clearTrustGateOverlay(body_lines.len, bottom_margin_rows);
                if (choices.len == 0) return 0;
                return selected;
            },
            .cancel => {
                clearTrustGateOverlay(body_lines.len, bottom_margin_rows);
                return 0;
            },
            .char => {
                // Claude-Code-style one-key answers: 'y' accepts (the trust
                // option is the last choice, "Yes, I trust this folder"), 'n'
                // declines. Any other character is ignored.
                const c = std.ascii.toLower(key.char);
                if (c == 'y' and choices.len > 0) {
                    clearTrustGateOverlay(body_lines.len, bottom_margin_rows);
                    return choices.len - 1;
                }
                if (c == 'n') {
                    clearTrustGateOverlay(body_lines.len, bottom_margin_rows);
                    return 0;
                }
            },
            .backspace, .none => {},
        }
    }
}

/// ui-dialogs-05: the return-from-idle nudge. Reuses the trust-gate chrome
/// (same title/body/options layout) but returns an `idle_return.IdleAction`
/// so the three choices and Esc map onto the reference's
/// continue | clear | never | dismiss actions.
///
/// `header_line` is the "You've been away ... and this conversation is ...
/// tokens." line; `body_line` is the "If this is a new task ..." hint. The
/// three choices are Continue / "Send message as a new conversation" /
/// "Don't ask me again", matching IdleReturnDialog.tsx. Esc/cancel dismisses
/// (proceed normally, persist nothing).
pub fn runIdleReturnOverlayLoop(
    header_line: []const u8,
    body_line: []const u8,
    bottom_margin_rows: usize,
) !idle_return.IdleAction {
    const title = "Welcome back";
    const body_lines = [_][]const u8{ header_line, body_line };
    const choices = [_][]const u8{
        "Continue",
        "Send message as a new conversation",
        "Don't ask me again",
    };

    const fd = std.Io.File.stdin().handle;
    var selected: usize = 0; // default to Continue.

    while (true) {
        renderTrustGateOverlay(title, body_lines[0..], choices[0..], selected, bottom_margin_rows);
        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearTrustGateOverlay(body_lines.len, bottom_margin_rows);
            return .dismiss;
        };
        switch (key.event) {
            .up => {
                selected = if (selected == 0) choices.len - 1 else selected - 1;
            },
            .down, .next, .tab, .shift_tab => {
                selected = (selected + 1) % choices.len;
            },
            .select, .toggle => {
                clearTrustGateOverlay(body_lines.len, bottom_margin_rows);
                return switch (selected) {
                    0 => .cont,
                    1 => .clear,
                    2 => .never,
                    else => .dismiss,
                };
            },
            .cancel => {
                clearTrustGateOverlay(body_lines.len, bottom_margin_rows);
                return .dismiss;
            },
            .char, .backspace, .none => {},
        }
    }
}

// ── Feedback survey overlay (ui-dialogs-07, local rating) ──

/// Max note bytes captured by the survey. Kept small: this is a one-liner, not
/// free-form prose; the GitHub-issue flow handles longer reports.
pub const FEEDBACK_NOTE_MAX: usize = 96;

/// Result of the local feedback survey. `note_buf[0..note_len]` is the typed
/// note (may be empty). The struct owns the note inline so the caller does not
/// have to manage an allocation for a short string.
pub const FeedbackSurveyResult = struct {
    rating: u8,
    note_buf: [FEEDBACK_NOTE_MAX]u8 = undefined,
    note_len: usize = 0,

    pub fn note(self: *const FeedbackSurveyResult) []const u8 {
        return self.note_buf[0..self.note_len];
    }
};

/// ui-dialogs-07 (PARTIAL): the local FeedbackSurvey. A two-phase overlay that
/// reuses the trust-gate chrome: phase 1 is a 1-5 rating Select (arrow + Enter,
/// or type a digit 1-5 to pick directly, mirroring the reference's
/// debounced-digit input); phase 2 is an optional one-line note (type then
/// Enter to submit, Esc to skip the note and submit with the rating only).
/// Returns the rating + note, or `null` when the user cancels the rating step
/// (Esc / Ctrl-C / Ctrl-D before choosing a rating).
///
/// The cloud transcript-share branch of FeedbackSurvey.tsx is intentionally
/// not ported (zcode does not phone home). The "Thanks!" confirmation line is
/// rendered by the caller after persistence.
pub fn runFeedbackSurveyOverlayLoop(bottom_margin_rows: usize) !?FeedbackSurveyResult {
    const fd = std.Io.File.stdin().handle;

    // ── Phase 1: rating ──
    const choices = [_][]const u8{ "1", "2", "3", "4", "5" };
    var selected: usize = 4; // default highlight on 5 (a happy default).

    const rating: u8 = while (true) {
        renderFeedbackOverlay(.{ .rating = selected }, bottom_margin_rows);
        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearTrustGateOverlay(0, bottom_margin_rows);
            return null;
        };
        switch (key.event) {
            .up => selected = if (selected == 0) choices.len - 1 else selected - 1,
            .down, .next, .tab, .shift_tab => selected = (selected + 1) % choices.len,
            .select, .toggle => {
                clearTrustGateOverlay(0, bottom_margin_rows);
                break @as(u8, @intCast(selected + 1));
            },
            .cancel => {
                clearTrustGateOverlay(0, bottom_margin_rows);
                return null;
            },
            .char => {
                if (key.char >= '1' and key.char <= '5') {
                    clearTrustGateOverlay(0, bottom_margin_rows);
                    break key.char - '0';
                }
            },
            .backspace, .none => {},
        }
    };

    // ── Phase 2: optional note ──
    var result = FeedbackSurveyResult{ .rating = rating };
    while (true) {
        renderFeedbackOverlay(.{ .note = .{ .rating = rating, .text = result.note_buf[0..result.note_len] } }, bottom_margin_rows);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearTrustGateOverlay(1, bottom_margin_rows);
            return result; // submit with whatever note is typed so far.
        };
        switch (key.event) {
            .select, .toggle, .cancel => {
                clearTrustGateOverlay(1, bottom_margin_rows);
                return result;
            },
            .backspace => {
                if (result.note_len > 0) result.note_len -= 1;
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and result.note_len < FEEDBACK_NOTE_MAX) {
                    result.note_buf[result.note_len] = key.char;
                    result.note_len += 1;
                }
            },
            .up, .down, .next, .tab, .shift_tab, .none => {},
        }
    }
}

/// The brand block cursor, after the note typed so far.
const FEEDBACK_CURSOR = "\xe2\x96\x8c";

/// Which step of the feedback survey a panel shows.
const FeedbackStep = union(enum) {
    /// The rating list, with the highlighted rating's index (0 = 1).
    rating: usize,
    /// The optional note, as typed so far.
    note: struct { rating: u8, text: []const u8 },
};

fn renderFeedbackOverlay(step: FeedbackStep, bottom_margin_rows: usize) void {
    trust_gate_surface.bottom_margin_rows = bottom_margin_rows;
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildFeedbackPanel(&panel, step);
    trust_gate_surface.paint(&panel);
}

/// /feedback in the brand dialog panel. The rating: 1 to 5 as a list, the
/// ends labelled. The note: what is typed so far behind the prompt glyph,
/// with the block cursor. The hints name the keys each step answers to.
fn buildFeedbackPanel(panel: *repl_panel.Panel, step: FeedbackStep) void {
    panel.rule(.accent);
    switch (step) {
        .rating => |selected| {
            // A choice, like /model's, not a decision zcode waits on.
            panel.title("How would you rate zcode?", .plain);
            panel.subject("the rating stays on this machine");
            panel.blank();
            const labels = [_][]const u8{ "1", "2", "3", "4", "5" };
            for (labels, 0..) |label, i| {
                panel.option(.{
                    .label = label,
                    .selected = i == selected,
                    .description = if (i == 0) "poor" else if (i == labels.len - 1) "great" else "",
                });
            }
            panel.blank();
            panel.hint("1-5 or enter to pick" ++ repl_panel.HINT_SEP ++ "esc to cancel");
        },
        .note => |n| {
            var subject_buf: [64]u8 = undefined;
            panel.title("Add a note", .plain);
            panel.subject(std.fmt.bufPrint(&subject_buf, "optional" ++ repl_panel.HINT_SEP ++ "rating {d} of 5", .{n.rating}) catch "optional");
            panel.blank();
            // The note is printable ASCII (the loop admits nothing else), so
            // its bytes are its cells.
            var row_buf: [FEEDBACK_NOTE_MAX + 96]u8 = undefined;
            const room = panel.width -| 4;
            const shown = if (n.text.len > room) n.text[n.text.len - room ..] else n.text;
            const accent = panel.style.sgr(.brand_accent);
            const reset = if (accent.len > 0) "\x1b[0m" else "";
            const row = std.fmt.bufPrint(&row_buf, "{s}" ++ repl_panel.POINTER ++ "{s} {s}{s}" ++ FEEDBACK_CURSOR, .{ accent, reset, shown, accent }) catch "";
            panel.painted(row);
            panel.blank();
            panel.hint("enter or esc to save");
        },
    }
    panel.rule(.accent_dim);
}

// The trust gate, the return-from-idle nudge and the feedback survey are one
// dialog at a time and share this surface, so their loops clear what the last
// paint put up without having to carry it around.
var trust_gate_surface: repl_panel.Surface = .{};

fn renderTrustGateOverlay(
    title: []const u8,
    body_lines: []const []const u8,
    choices: []const []const u8,
    selected: usize,
    bottom_margin_rows: usize,
) void {
    trust_gate_surface.bottom_margin_rows = bottom_margin_rows;
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildTrustGatePanel(&panel, title, body_lines, choices, selected, approvalRoom(bottom_margin_rows));
    trust_gate_surface.paint(&panel);
}

fn clearTrustGateOverlay(_: usize, bottom_margin_rows: usize) void {
    trust_gate_surface.bottom_margin_rows = bottom_margin_rows;
    trust_gate_surface.clear();
}

/// The trust-gate family's panel: the title asks for a decision, the body
/// lines (capped at `TRUST_GATE_MAX_BODY_ROWS`, then "+N more") are the
/// content, the choices a vertical list.
fn buildTrustGatePanel(
    panel: *repl_panel.Panel,
    title: []const u8,
    body_lines: []const []const u8,
    choices: []const []const u8,
    selected: usize,
    room: usize,
) void {
    const body_total = @min(body_lines.len, TRUST_GATE_MAX_BODY_ROWS) + @as(usize, if (body_lines.len > TRUST_GATE_MAX_BODY_ROWS) 1 else 0);
    var left = room -| (3 + choices.len);
    const show_hint = takeRows(&left, 1);
    const body_rows = @min(body_total, left);
    left -= body_rows;
    const blank_after_title = body_rows > 0 and takeRows(&left, 1);
    const blank_before_options = choices.len > 0 and takeRows(&left, 1);
    const blank_before_hint = show_hint and takeRows(&left, 1);

    panel.rule(.accent);
    panel.title(std.mem.trim(u8, title, " \t\r\n"), .decision);
    if (blank_after_title) panel.blank();
    var i: usize = 0;
    while (i < body_rows) : (i += 1) {
        if (i < body_lines.len and i < TRUST_GATE_MAX_BODY_ROWS) {
            panel.text(2, std.mem.trim(u8, body_lines[i], " \t\r\n"));
        } else {
            var more_buf: [64]u8 = undefined;
            const more = std.fmt.bufPrint(&more_buf, "+{d} more", .{body_lines.len - TRUST_GATE_MAX_BODY_ROWS}) catch "+more";
            panel.line(2, more, .muted);
        }
    }
    if (blank_before_options) panel.blank();
    for (choices, 0..) |choice, idx| {
        panel.option(.{ .label = choice, .selected = idx == selected });
    }
    if (blank_before_hint) panel.blank();
    if (show_hint) {
        panel.hint(if (choices.len == 0)
            "enter to continue" ++ repl_panel.HINT_SEP ++ "esc to cancel"
        else
            "enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel");
    }
    panel.rule(.accent_dim);
}

// ── Inline plan review prompt (non-fullscreen) ──

pub fn runInlinePlanReviewPrompt(plan_path: []const u8) !PlanAction {
    const stdout = std_io.stdoutWriter();
    const stdin = std_io.stdinReader();

    try stdout.print("plan saved: {s}\n", .{plan_path});
    try stdout.writeAll("Select: 1) Approve+Execute  2) Continue Discussion  3) Cancel [default: 2] > ");

    var buf: [24]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const b = stdin.readByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (b == '\n' or b == '\r') break;
        if (len < buf.len) {
            buf[len] = b;
            len += 1;
        }
    }
    try stdout.writeByte('\n');

    const trimmed = std.mem.trim(u8, buf[0..len], " \t\r\n");
    if (trimmed.len == 0) return .discuss;

    return switch (trimmed[0]) {
        '1', 'y', 'Y', 'a', 'A' => .approve,
        '3', 'c', 'C' => .cancel,
        else => .discuss,
    };
}

// ── Fullscreen plan review overlay ──

pub fn runPlanReviewOverlayLoop(plan_path: []const u8, bottom_margin_rows: usize) !PlanAction {
    const fd = std.Io.File.stdin().handle;
    var selected: usize = 1; // default to continue discussion.
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    // The plan file as a person reads it: relative to the workspace.
    var shown_buf: [1024]u8 = undefined;
    const shown_path = blk: {
        const cwd = std.process.currentPathAlloc(rt.io, rt.gpa) catch break :blk displayPathInto(&shown_buf, plan_path, "");
        defer rt.gpa.free(cwd);
        // Points into `plan_path` or `shown_buf`, never into `cwd`.
        break :blk displayPathInto(&shown_buf, plan_path, cwd);
    };

    while (true) {
        renderPlanReviewOverlay(shown_path, selected, &surface);
        const nav = readApprovalNavEvent(fd) catch {
            surface.clear();
            return .cancel;
        };
        switch (nav) {
            .left => selected = if (selected == 0) 2 else selected - 1,
            .right => selected = (selected + 1) % 3,
            .select => {
                surface.clear();
                return switch (selected) {
                    0 => .approve,
                    1 => .discuss,
                    else => .cancel,
                };
            },
            .approve => {
                surface.clear();
                return .approve;
            },
            .approve_always => {
                surface.clear();
                return .approve;
            },
            .deny => {
                surface.clear();
                return .discuss;
            },
            .cancel => {
                surface.clear();
                return .cancel;
            },
            // The plan-review overlay has no permission mode to cycle.
            .cycle_mode, .none => {},
        }
    }
}

pub fn renderPlanReviewOverlay(plan_path: []const u8, selected: usize, surface: *repl_panel.Surface) void {
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildPlanReviewPanel(&panel, plan_path, selected, approvalRoom(surface.bottom_margin_rows));
    surface.paint(&panel);
}

/// The plan-approval dialog: title, the saved plan's path, the question,
/// then Approve / Continue discussion / Cancel in that order (the order the
/// keys and `PlanAction` are bound to).
fn buildPlanReviewPanel(panel: *repl_panel.Panel, plan_path: []const u8, selected: usize, room: usize) void {
    // Title, three options and the two rules always show.
    var left = room -| 6;
    const show_question = takeRows(&left, 1);
    const show_hint = takeRows(&left, 1);
    const show_subject = plan_path.len > 0 and takeRows(&left, 1);
    const blank_before_question = show_question and takeRows(&left, 1);
    const blank_before_hint = show_hint and takeRows(&left, 1);

    panel.rule(.accent);
    panel.title("Plan review", .decision);
    if (show_subject) panel.subject(plan_path);
    if (blank_before_question) panel.blank();
    if (show_question) panel.text(0, "Ready to execute this plan?");
    const labels = [_][]const u8{ "Approve and execute", "Continue discussion", "Cancel" };
    for (labels, 0..) |label, i| {
        panel.option(.{ .label = label, .selected = i == selected });
    }
    if (blank_before_hint) panel.blank();
    if (show_hint) panel.hint("enter to confirm" ++ repl_panel.HINT_SEP ++ "esc to cancel");
    panel.rule(.accent_dim);
}

// ── Plan review under the `plan` permission mode ──

/// The answer to the plan dialog ExitPlanMode opens while the PERMISSION
/// mode is `plan`: leave plan mode for one of the two modes the dialog
/// names, or stay in it. (zcode's own planning session mode keeps its
/// approve / discuss / cancel dialog above.)
pub const PlanExitChoice = enum {
    /// Leave plan mode for accept-edits: file edits run without asking.
    accept_edits,
    /// Leave plan mode for the default mode: every edit asks first.
    ask_each_edit,
    /// Stay in plan mode; the plan is not approved.
    keep_planning,
};

pub const PLAN_EXIT_LABELS = [_][]const u8{
    "Yes, and accept edits",
    "Yes, and ask before each edit",
    "No, keep planning",
};

/// Which choice a key picks, given the highlighted row. Enter takes the
/// highlighted row; `y` and `a` are the first yes, the digits pick a row,
/// and `n` and esc keep planning. Null for a key that only moves (or does
/// nothing).
pub fn planExitChoiceForKey(nav: ApprovalNavEvent, selected: usize) ?PlanExitChoice {
    return switch (nav) {
        .select => planExitChoiceAt(selected),
        .approve, .approve_always => .accept_edits,
        .deny, .cancel => .keep_planning,
        .left, .right, .cycle_mode, .none => null,
    };
}

fn planExitChoiceAt(index: usize) PlanExitChoice {
    return switch (index) {
        0 => .accept_edits,
        1 => .ask_each_edit,
        else => .keep_planning,
    };
}

/// The approval keys plus the digits 1-3, which pick a row directly.
fn readPlanExitNavEvent(fd: std.posix.fd_t, selected: *usize) !ApprovalNavEvent {
    const ch = try readOneByte(fd);
    switch (ch) {
        '1', '2', '3' => {
            selected.* = ch - '1';
            return .select;
        },
        '\r', '\n' => return .select,
        '\t' => return .right,
        0x03, 0x04 => return .cancel,
        'y', 'Y' => return .approve,
        'a', 'A' => return .approve_always,
        'n', 'N' => return .deny,
        0x1b => return parseApprovalEscape(fd),
        else => return .none,
    }
}

pub fn runPlanExitOverlayLoop(plan_path: []const u8, bottom_margin_rows: usize) !PlanExitChoice {
    const fd = std.Io.File.stdin().handle;
    var selected: usize = 0;
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    var shown_buf: [1024]u8 = undefined;
    const shown_path = blk: {
        const cwd = std.process.currentPathAlloc(rt.io, rt.gpa) catch break :blk displayPathInto(&shown_buf, plan_path, "");
        defer rt.gpa.free(cwd);
        break :blk displayPathInto(&shown_buf, plan_path, cwd);
    };

    while (true) {
        var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
        buildPlanExitPanel(&panel, shown_path, selected, approvalRoom(surface.bottom_margin_rows));
        surface.paint(&panel);
        const nav = readPlanExitNavEvent(fd, &selected) catch {
            surface.clear();
            return .keep_planning;
        };
        switch (nav) {
            .left => selected = if (selected == 0) PLAN_EXIT_LABELS.len - 1 else selected - 1,
            .right => selected = (selected + 1) % PLAN_EXIT_LABELS.len,
            else => {},
        }
        if (planExitChoiceForKey(nav, selected)) |choice| {
            surface.clear();
            return choice;
        }
    }
}

pub fn runInlinePlanExitPrompt(plan_path: []const u8) !PlanExitChoice {
    const stdout = std_io.stdoutWriter();
    const stdin = std_io.stdinReader();

    // The REPL has just printed "plan saved: <path>" above this prompt.
    _ = plan_path;
    try stdout.print("Select: 1) {s}  2) {s}  3) {s} [default: 3] > ", .{ PLAN_EXIT_LABELS[0], PLAN_EXIT_LABELS[1], PLAN_EXIT_LABELS[2] });

    var buf: [24]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const b = stdin.readByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (b == '\n' or b == '\r') break;
        if (len < buf.len) {
            buf[len] = b;
            len += 1;
        }
    }
    try stdout.writeByte('\n');
    return parsePlanExitLine(buf[0..len]);
}

/// The inline prompt's answer: `1`/`y`/`a` accept edits, `2` asks before
/// each edit, anything else (an empty line included) keeps planning.
pub fn parsePlanExitLine(line: []const u8) PlanExitChoice {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return .keep_planning;
    return switch (trimmed[0]) {
        '1', 'y', 'Y', 'a', 'A' => .accept_edits,
        '2' => .ask_each_edit,
        else => .keep_planning,
    };
}

/// The plan dialog under the `plan` permission mode: the plan-review title
/// and the saved plan's path, the question, then the two ways out of plan
/// mode and the way to stay in it, numbered.
fn buildPlanExitPanel(panel: *repl_panel.Panel, plan_path: []const u8, selected: usize, room: usize) void {
    var left = room -| (3 + PLAN_EXIT_LABELS.len);
    const show_question = takeRows(&left, 1);
    const show_hint = takeRows(&left, 1);
    const show_subject = plan_path.len > 0 and takeRows(&left, 1);
    const blank_before_question = show_question and takeRows(&left, 1);
    const blank_before_hint = show_hint and takeRows(&left, 1);

    panel.rule(.accent);
    panel.title("Plan review", .decision);
    if (show_subject) panel.subject(plan_path);
    if (blank_before_question) panel.blank();
    if (show_question) panel.text(0, "Leave plan mode and carry out this plan?");
    for (PLAN_EXIT_LABELS, 0..) |label, i| {
        panel.option(.{ .label = label, .number = i + 1, .selected = i == selected });
    }
    if (blank_before_hint) panel.blank();
    if (show_hint) panel.hint("enter to confirm" ++ repl_panel.HINT_SEP ++ "esc to keep planning");
    panel.rule(.accent_dim);
}

// ── Model picker overlay ──

pub fn parseModelPickerData(allocator: std.mem.Allocator, payload: []const u8) !ModelPickerData {
    var items = std.array_list.Managed(ModelPickerItem).init(allocator);
    errdefer items.deinit();

    var active_provider: []const u8 = "unknown";
    var active_model: []const u8 = "unknown";

    var line_it = std.mem.splitScalar(u8, payload, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        if (std.mem.startsWith(u8, line, "active_provider=")) {
            active_provider = line["active_provider=".len..];
            continue;
        }

        if (std.mem.startsWith(u8, line, "active_model=")) {
            active_model = line["active_model=".len..];
            continue;
        }

        if (std.mem.startsWith(u8, line, "item=")) {
            const raw_item = line["item=".len..];
            var split_idx = raw_item.len;
            for (raw_item, 0..) |ch, idx| {
                if (ch == '\t' or ch == ' ') {
                    split_idx = idx;
                    break;
                }
            }

            const id = raw_item[0..split_idx];
            if (id.len == 0) continue;

            var ctx_value: usize = 0;
            if (split_idx < raw_item.len) {
                const ctx_txt = std.mem.trim(u8, raw_item[split_idx + 1 ..], " \t");
                ctx_value = std.fmt.parseInt(usize, ctx_txt, 10) catch 0;
            }
            try items.append(.{ .id = id, .ctx = ctx_value });
        }
    }

    return .{
        .allocator = allocator,
        .active_provider = active_provider,
        .active_model = active_model,
        .items = try items.toOwnedSlice(),
    };
}

pub fn parseMessageSelectorData(allocator: std.mem.Allocator, payload: []const u8) !MessageSelectorData {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidMessageSelectorData;
    const root = parsed.value.object;
    const items_val = root.get("items") orelse return error.InvalidMessageSelectorData;
    if (items_val != .array) return error.InvalidMessageSelectorData;

    var items = std.array_list.Managed(MessageSelectorItem).init(allocator);
    errdefer {
        for (items.items) |item| allocator.free(item.prompt);
        items.deinit();
    }

    for (items_val.array.items) |item_val| {
        if (item_val != .object) continue;
        const history_index_val = item_val.object.get("history_index") orelse continue;
        const prompt_val = item_val.object.get("prompt") orelse continue;
        if (history_index_val != .integer or prompt_val != .string) continue;

        const history_index = std.math.cast(usize, history_index_val.integer) orelse continue;
        const prompt = try allocator.dupe(u8, prompt_val.string);
        try items.append(.{
            .history_index = history_index,
            .prompt = prompt,
        });
    }

    var initial_selection: usize = if (items.items.len > 0) items.items.len - 1 else 0;
    if (root.get("initial_selection")) |sel_val| {
        if (sel_val == .integer) {
            if (std.math.cast(usize, sel_val.integer)) |sel_idx| {
                if (items.items.len > 0) initial_selection = @min(sel_idx, items.items.len - 1);
            }
        }
    }

    return .{
        .allocator = allocator,
        .items = try items.toOwnedSlice(),
        .initial_selection = initial_selection,
    };
}

pub fn parseBackgroundTasksData(allocator: std.mem.Allocator, payload: []const u8) !BackgroundTasksData {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidTaskOverlayData;
    const root = parsed.value.object;
    const items_val = root.get("items") orelse return error.InvalidTaskOverlayData;
    if (items_val != .array) return error.InvalidTaskOverlayData;

    var items = std.array_list.Managed(BackgroundTaskItem).init(allocator);
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit();
    }

    for (items_val.array.items) |item_val| {
        if (item_val != .object) continue;

        const id_val = item_val.object.get("id") orelse continue;
        const title_val = item_val.object.get("title") orelse continue;
        const status_val = item_val.object.get("status") orelse continue;
        const summary_val = item_val.object.get("summary") orelse continue;
        const command_val = item_val.object.get("command") orelse continue;
        const owner_val = item_val.object.get("owner") orelse continue;
        const priority_val = item_val.object.get("priority") orelse continue;
        const detail_val = item_val.object.get("detail") orelse continue;
        const progress_val = item_val.object.get("progress") orelse continue;
        const run_pid_val = item_val.object.get("run_pid") orelse continue;
        const updated_ts_val = item_val.object.get("updated_ts") orelse continue;

        if (id_val != .string or title_val != .string or status_val != .string or summary_val != .string or
            command_val != .string or owner_val != .string or priority_val != .string or detail_val != .string or progress_val != .integer or
            run_pid_val != .integer or updated_ts_val != .integer)
        {
            continue;
        }

        try items.append(.{
            .id = try allocator.dupe(u8, id_val.string),
            .title = try allocator.dupe(u8, title_val.string),
            .status = try allocator.dupe(u8, status_val.string),
            .summary = try allocator.dupe(u8, summary_val.string),
            .command = try allocator.dupe(u8, command_val.string),
            .owner = try allocator.dupe(u8, owner_val.string),
            .priority = try allocator.dupe(u8, priority_val.string),
            .detail = try allocator.dupe(u8, detail_val.string),
            .progress = @intCast(@min(@as(i64, 100), @max(@as(i64, 0), progress_val.integer))),
            .run_pid = run_pid_val.integer,
            .updated_ts = updated_ts_val.integer,
        });
    }

    var initial_selection: usize = 0;
    if (root.get("initial_selection")) |sel_val| {
        if (sel_val == .integer) {
            if (std.math.cast(usize, sel_val.integer)) |sel_idx| {
                if (items.items.len > 0) initial_selection = @min(sel_idx, items.items.len - 1);
            }
        }
    }

    return .{
        .allocator = allocator,
        .items = try items.toOwnedSlice(),
        .initial_selection = initial_selection,
    };
}

pub fn parseSessionSwitcherData(allocator: std.mem.Allocator, payload: []const u8) !SessionSwitcherData {
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidSessionSwitcherData;
    const root = parsed.value.object;
    const items_val = root.get("items") orelse return error.InvalidSessionSwitcherData;
    if (items_val != .array) return error.InvalidSessionSwitcherData;

    var items = std.array_list.Managed(SessionSwitcherItem).init(allocator);
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit();
    }

    var initial_selection: usize = 0;

    for (items_val.array.items, 0..) |item_val, idx| {
        if (item_val != .object) continue;
        const id_val = item_val.object.get("id") orelse continue;
        const label_val = item_val.object.get("label") orelse continue;
        const updated_val = item_val.object.get("updated_summary") orelse continue;
        const current_val = item_val.object.get("is_current") orelse continue;
        if (id_val != .string or label_val != .string or updated_val != .string or current_val != .bool) continue;

        // sessions-storage-05: branch/first_prompt/message_count are already
        // emitted by renderSessionsOverlayData (repl_commands.zig) -- read
        // them too instead of silently dropping fields the payload already
        // carries. All three are optional/best-effort so an older or
        // partial payload still parses.
        const branch_val = item_val.object.get("branch");
        const first_prompt_val = item_val.object.get("first_prompt");
        const message_count_val = item_val.object.get("message_count");

        try items.append(.{
            .id = try allocator.dupe(u8, id_val.string),
            .label = try allocator.dupe(u8, label_val.string),
            .updated_summary = try allocator.dupe(u8, updated_val.string),
            .is_current = current_val.bool,
            .branch = if (branch_val != null and branch_val.? == .string) try allocator.dupe(u8, branch_val.?.string) else &.{},
            .first_prompt = if (first_prompt_val != null and first_prompt_val.? == .string) try allocator.dupe(u8, first_prompt_val.?.string) else &.{},
            .message_count = if (message_count_val != null and message_count_val.? == .integer and message_count_val.?.integer >= 0) @intCast(message_count_val.?.integer) else 0,
        });
        if (current_val.bool) initial_selection = idx;
    }

    if (root.get("initial_selection")) |sel_val| {
        if (sel_val == .integer) {
            if (std.math.cast(usize, sel_val.integer)) |sel_idx| {
                if (items.items.len > 0) initial_selection = @min(sel_idx, items.items.len - 1);
            }
        }
    }

    return .{
        .allocator = allocator,
        .items = try items.toOwnedSlice(),
        .initial_selection = initial_selection,
    };
}

pub fn initialModelPickerSelection(data: ModelPickerData) usize {
    for (data.items, 0..) |item, idx| {
        if (std.mem.eql(u8, item.id, data.active_model)) return idx;
    }
    return 0;
}

const PickerEvent = enum { up, down, next, toggle, select, tab, shift_tab, cancel, backspace, char, none };

const PickerKey = struct {
    event: PickerEvent,
    char: u8 = 0,
    chord: []const u8 = "",
};

/// Whether a CSI body (after `ESC [`) is a wheel step: true for up, false
/// for down, null for anything else.
fn wheelDirection(seq: []const u8) ?bool {
    if (std.mem.startsWith(u8, seq, "<64;")) return true;
    if (std.mem.startsWith(u8, seq, "<65;")) return false;
    return null;
}

fn readPickerKey(fd: std.posix.fd_t, chord_buf: *[24]u8) !PickerKey {
    // A resize: the picker paints itself again at the new size.
    if (!repl_input.waitByteOrResize(fd)) return .{ .event = .none, .chord = "" };
    const ch = try readOneByte(fd);
    switch (ch) {
        '\r', '\n' => return .{ .event = .select, .chord = "enter" },
        '\t' => return .{ .event = .tab, .chord = "tab" },
        0x12 => return .{ .event = .next, .chord = "ctrl+r" },
        0x14 => return .{ .event = .toggle, .chord = "ctrl+t" },
        0x05 => return .{ .event = .toggle, .chord = "ctrl+e" },
        0x03 => return .{ .event = .cancel, .chord = "ctrl+c" },
        0x04 => return .{ .event = .cancel, .chord = "ctrl+d" },
        0x7f, 0x08 => return .{ .event = .backspace, .chord = "backspace" },
        0x1b => {
            var poll_fds = [1]std.posix.pollfd{.{
                .fd = fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = if (repl_input.pendingPushBack().len > 0) 1 else std.posix.poll(&poll_fds, 30) catch 0;
            if (ready == 0) return .{ .event = .cancel, .chord = "escape" };

            const second = readOneByte(fd) catch return .{ .event = .cancel, .chord = "escape" };
            // Swallow terminal capability replies (DCS "ESC P", OSC "ESC ]",
            // and SOS/PM/APC) instead of treating their ESC as a cancel. See
            // drainStringTerminated. This is the fix for the trust gate exiting
            // on its own at startup.
            if (second == 'P' or second == ']' or second == 'X' or second == '^' or second == '_') {
                drainStringTerminated(fd);
                return .{ .event = .none };
            }
            // SS3 arrows (`ESC O A` / `ESC O B`), sent by terminals in
            // application-cursor mode.
            if (second == 'O') {
                const final = readOneByte(fd) catch return .{ .event = .cancel, .chord = "escape" };
                return switch (final) {
                    'A' => .{ .event = .up, .chord = "up" },
                    'B' => .{ .event = .down, .chord = "down" },
                    else => .{ .event = .none },
                };
            }
            if (second != '[') {
                // The Escape was a key of its own and the byte behind it
                // starts the next one (a fast `esc` then `up` arrives as
                // `ESC ESC [ A`). Hand it back so whoever reads next -- this
                // picker or the prompt once the picker closes -- decodes it
                // whole, instead of the prompt typing the `[A` left over.
                repl_input.unreadByte(second);
                return .{ .event = .cancel, .chord = "escape" };
            }

            var seq: [32]u8 = undefined;
            seq[0] = readOneByte(fd) catch return .{ .event = .none };
            var len: usize = 1;
            while (len < seq.len) : (len += 1) {
                const byte = seq[len - 1];
                if (byte >= 0x40 and byte <= 0x7E) break;
                seq[len] = readOneByte(fd) catch return .{ .event = .none };
            }

            const final = seq[len - 1];
            if (wheelDirection(seq[0..len])) |up| {
                return if (up) .{ .event = .up, .chord = "up" } else .{ .event = .down, .chord = "down" };
            }
            if (final == 'u') {
                if (repl_input.parseKittyKeyPayload(seq[0 .. len - 1])) |key| {
                    const has_ctrl = (key.mods >= 5) and (((key.mods - 1) & 4) != 0);
                    if (has_ctrl and (key.codepoint == 114 or key.codepoint == 82 or key.codepoint == 18)) return .{ .event = .next, .chord = "ctrl+r" };
                    if (has_ctrl and (key.codepoint == 116 or key.codepoint == 84 or key.codepoint == 20)) return .{ .event = .toggle, .chord = "ctrl+t" };
                    if (key.codepoint == 13 or key.codepoint == 10) return .{ .event = .select, .chord = "enter" };
                    if (key.codepoint == 9) {
                        if (key.mods > 1) return .{ .event = .shift_tab, .chord = "shift+tab" };
                        return .{ .event = .tab, .chord = "tab" };
                    }
                    if (key.codepoint == 27) return .{ .event = .cancel, .chord = "escape" };
                    if (key.codepoint == 127 or key.codepoint == 8) return .{ .event = .backspace, .chord = "backspace" };
                    if (has_ctrl and (key.codepoint == 112 or key.codepoint == 80)) return .{ .event = .up, .chord = "ctrl+p" };
                    if (has_ctrl and (key.codepoint == 110 or key.codepoint == 78)) return .{ .event = .down, .chord = "ctrl+n" };
                }
            }

            const csi_mods = blk: {
                if (len <= 2 or seq[0] != '1' or seq[1] != ';') break :blk null;
                break :blk std.fmt.parseInt(usize, seq[2 .. len - 1], 10) catch null;
            };
            const arrow_up_chord = if (csi_mods == 5 or csi_mods == 6 or csi_mods == 7 or csi_mods == 8)
                "ctrl+up"
            else if (csi_mods == 2 or csi_mods == 4)
                "shift+up"
            else
                "up";
            const arrow_down_chord = if (csi_mods == 5 or csi_mods == 6 or csi_mods == 7 or csi_mods == 8)
                "ctrl+down"
            else if (csi_mods == 2 or csi_mods == 4)
                "shift+down"
            else
                "down";

            return switch (final) {
                'A' => .{ .event = .up, .chord = arrow_up_chord },
                'B' => .{ .event = .down, .chord = arrow_down_chord },
                'Z' => .{ .event = .shift_tab, .chord = "shift+tab" },
                else => .{ .event = .none },
            };
        },
        else => {
            if (ch >= 0x20 and ch < 0x7f) {
                chord_buf[0] = std.ascii.toLower(ch);
                return .{ .event = .char, .char = ch, .chord = chord_buf[0..1] };
            }
            return .{ .event = .none };
        },
    }
}

fn readPickerEvent(fd: std.posix.fd_t, char_out: *u8) !PickerEvent {
    var chord_buf: [24]u8 = undefined;
    const key = try readPickerKey(fd, &chord_buf);
    char_out.* = key.char;
    return key.event;
}

fn resolvePickerBinding(
    bindings: ?*const keybindings.RuntimeKeybindings,
    contexts: []const keybindings.BindingContext,
    chord: []const u8,
    fallback: PickerEvent,
) PickerEvent {
    const kb = bindings orelse return fallback;
    const lookup = kb.lookup(contexts, chord);
    if (!lookup.handled) return fallback;
    const action = lookup.action orelse return .none;
    return switch (action) {
        .select_previous, .message_selector_up, .message_actions_prev => .up,
        .select_next, .history_search_next, .message_selector_down, .message_actions_next => .down,
        .confirm_previous => .up,
        .confirm_next => .down,
        .select_accept, .history_search_accept, .history_search_execute, .message_selector_select, .message_actions_accept => .select,
        .confirm_yes => .select,
        .select_cancel, .history_search_cancel, .message_actions_cancel, .transcript_exit => .cancel,
        .confirm_no => .cancel,
        .theme_toggle_syntax, .transcript_toggle_show_all => .toggle,
        .message_actions_copy => .char,
        .message_actions_prev_user => .up,
        else => fallback,
    };
}

fn resolveTranscriptBinding(
    bindings: ?*const keybindings.RuntimeKeybindings,
    chord: []const u8,
    fallback: TranscriptNavEvent,
) TranscriptNavEvent {
    const kb = bindings orelse return fallback;
    const contexts = [_]keybindings.BindingContext{.Transcript};
    const lookup = kb.lookup(&contexts, chord);
    if (!lookup.handled) return fallback;
    const action = lookup.action orelse return .none;
    return switch (action) {
        .transcript_toggle_show_all => .toggle,
        .transcript_exit => .cancel,
        else => fallback,
    };
}

// ── Todo overlay ──

fn todoOverlayLineCount(text: []const u8) usize {
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    if (trimmed.len == 0) return 0;

    var count: usize = 1;
    for (trimmed) |ch| {
        if (ch == '\n') count += 1;
    }
    return count;
}

fn todoOverlayVisibleRows(line_count: usize, rows: usize, bottom_margin_rows: usize) usize {
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const available_rows = @max(bottom_row, @as(usize, 1));
    const max_body_rows = if (available_rows > 5) @min(@as(usize, 10), available_rows - 4) else 1;
    const effective_lines = if (line_count == 0) @as(usize, 1) else line_count;
    return @min(effective_lines, max_body_rows);
}

fn todoOverlayRows(line_count: usize, rows: usize, bottom_margin_rows: usize) usize {
    return todoOverlayVisibleRows(line_count, rows, bottom_margin_rows) + 4;
}

pub fn runTodoOverlayLoop(data: TodoOverlayData, bottom_margin_rows: usize) !void {
    const default_contexts = [_]keybindings.BindingContext{.Select};
    return runTodoOverlayLoopWithBindings(data, bottom_margin_rows, null, &default_contexts);
}

pub fn runTodoOverlayLoopWithBindings(
    data: TodoOverlayData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
    contexts: []const keybindings.BindingContext,
) !void {
    const fd = std.Io.File.stdin().handle;
    const total_lines = todoOverlayLineCount(data.text);
    var scroll_offset: usize = 0;

    while (true) {
        const visible_rows = todoOverlayVisibleRows(total_lines, terminalRows(), bottom_margin_rows);
        const effective_lines = if (total_lines == 0) @as(usize, 1) else total_lines;
        const max_scroll = if (effective_lines > visible_rows) effective_lines - visible_rows else 0;
        if (scroll_offset > max_scroll) scroll_offset = max_scroll;

        renderTodoOverlay(data, total_lines, scroll_offset, bottom_margin_rows);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearTodoOverlay(total_lines, bottom_margin_rows);
            return;
        };
        const ev = resolvePickerBinding(bindings, contexts, key.chord, key.event);

        switch (ev) {
            .up => {
                if (scroll_offset > 0) scroll_offset -= 1;
            },
            .down, .next => {
                if (scroll_offset < max_scroll) scroll_offset += 1;
            },
            .select, .tab, .shift_tab, .toggle, .cancel => {
                clearTodoOverlay(total_lines, bottom_margin_rows);
                return;
            },
            .char => {
                if (key.char == 'q' or key.char == 'Q') {
                    clearTodoOverlay(total_lines, bottom_margin_rows);
                    return;
                }
            },
            .backspace, .none => {},
        }
    }
}

fn renderTodoOverlay(data: TodoOverlayData, total_lines: usize, scroll_offset: usize, bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const bottom_row = if (status_row > 1) status_row - 1 else 1;

    const visible_rows = todoOverlayVisibleRows(total_lines, rows, bottom_margin_rows);
    const overlay_rows = todoOverlayRows(total_lines, rows, bottom_margin_rows);
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var box_w: usize = if (cols < 56) cols else if (cols < 96) cols else 96;
    if (box_w < 4) box_w = 4;
    const inner = box_w - 2;

    const effective_lines = if (total_lines == 0) @as(usize, 1) else total_lines;
    const end_line = @min(scroll_offset + visible_rows, effective_lines);

    var seq: [8192]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");

    appendSimpleOverlayBorder(&seq, &pos, top_row, inner);
    var title_buf: [160]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, " {s}", .{data.title}) catch data.title;
    appendSimpleOverlayLine(&seq, &pos, top_row + 1, inner, title);

    var row_idx: usize = 0;
    while (row_idx < visible_rows) : (row_idx += 1) {
        const line_text = if (total_lines == 0)
            data.empty_text
        else
            previewLineAt(data.text, scroll_offset + row_idx);
        var sanitized_buf: [256]u8 = undefined;
        const sanitized = sanitizeText(line_text, &sanitized_buf);
        appendSimpleOverlayLine(&seq, &pos, top_row + 2 + row_idx, inner, sanitized);
    }

    var footer_buf: [160]u8 = undefined;
    const footer = if (effective_lines > visible_rows)
        std.fmt.bufPrint(&footer_buf, " {s}  •  ↑↓ scroll  •  {d}-{d} of {d}", .{ data.close_hint, scroll_offset + 1, end_line, effective_lines }) catch data.close_hint
    else
        data.close_hint;
    appendSimpleOverlayLine(&seq, &pos, top_row + 2 + visible_rows, inner, footer);
    appendSimpleOverlayBottomBorder(&seq, &pos, top_row + 3 + visible_rows, inner);

    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn clearTodoOverlay(total_lines: usize, bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const overlay_rows = todoOverlayRows(total_lines, rows, bottom_margin_rows);
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var seq: [2048]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");
    var row: usize = 0;
    while (row < overlay_rows) : (row += 1) {
        appendCursorTo(&seq, &pos, top_row + row);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }
    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

const BACKGROUND_TASK_LIST_ROWS: usize = 8;
const BACKGROUND_TASK_PREVIEW_ROWS: usize = 7;

fn backgroundTaskIsActive(status: []const u8) bool {
    return std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "queued") or std.mem.eql(u8, status, "open");
}

fn backgroundTaskCanStop(status: []const u8) bool {
    return std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "queued");
}

pub fn runBackgroundTasksOverlayLoop(
    data: BackgroundTasksData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?BackgroundTasksResult {
    const fd = std.Io.File.stdin().handle;
    var selected: usize = if (data.items.len == 0) 0 else @min(data.initial_selection, data.items.len - 1);
    const contexts = [_]keybindings.BindingContext{ .Confirmation, .Select };
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };
    defer surface.clear();

    while (true) {
        renderBackgroundTasksOverlay(data, selected, &surface);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch return null;
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => {
                if (data.items.len > 0) {
                    selected = if (selected == 0) data.items.len - 1 else selected - 1;
                }
            },
            .down, .next => {
                if (data.items.len > 0) {
                    selected = (selected + 1) % data.items.len;
                }
            },
            .select => {
                if (data.items.len == 0) continue;
                return .{ .item_index = selected, .action = .view };
            },
            .cancel => return null,
            .char => {
                if (key.char == 'q' or key.char == 'Q') return null;
                if (key.char == 'r' or key.char == 'R') {
                    return .{ .item_index = selected, .action = .refresh };
                }
                if (data.items.len == 0) continue;
                if (key.char == 'x' or key.char == 'X') {
                    if (backgroundTaskCanStop(data.items[selected].status)) {
                        return .{ .item_index = selected, .action = .stop };
                    }
                    continue;
                }
                if (key.char == 'o' or key.char == 'O' or key.char == 'v' or key.char == 'V' or key.char == 'e' or key.char == 'E') {
                    return .{ .item_index = selected, .action = .view };
                }
            },
            .tab, .shift_tab, .toggle, .backspace, .none => {},
        }
    }
}

fn renderBackgroundTasksOverlay(data: BackgroundTasksData, selected: usize, surface: *repl_panel.Surface) void {
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildBackgroundTasksPanel(&panel, data, selected, approvalRoom(surface.bottom_margin_rows));
    surface.paint(&panel);
}

/// /tasks and /bashes in the brand dialog panel: the title, how many tasks
/// run, the task list (the selected one carries the mint pointer, each
/// shows its status and progress), the selected task's status, owner,
/// priority and pid with the first lines of its detail, and the keys.
fn buildBackgroundTasksPanel(panel: *repl_panel.Panel, data: BackgroundTasksData, selected: usize, room: usize) void {
    var active_count: usize = 0;
    for (data.items) |item| {
        if (backgroundTaskIsActive(item.status)) active_count += 1;
    }

    // The two rules, the title and the hint always show.
    var left = room -| 4;
    const show_subject = takeRows(&left, 1);
    const list_rows = if (data.items.len == 0) @min(@as(usize, 1), left) else @min(@min(data.items.len, BACKGROUND_TASK_LIST_ROWS), left);
    left -= list_rows;
    const blank_after_header = list_rows > 0 and takeRows(&left, 1);
    const blank_before_hint = takeRows(&left, 1);
    const blank_before_preview = data.items.len > 0 and takeRows(&left, 1);
    const preview_rows = if (data.items.len > 0) @min(left, BACKGROUND_TASK_PREVIEW_ROWS) else 0;

    panel.rule(.accent);
    panel.title("Background tasks", .plain);
    if (show_subject) {
        var subject_buf: [96]u8 = undefined;
        panel.subject(std.fmt.bufPrint(&subject_buf, "{d} running" ++ repl_panel.HINT_SEP ++ "{d} total", .{ active_count, data.items.len }) catch "");
    }
    if (blank_after_header) panel.blank();

    if (data.items.len == 0) {
        if (list_rows > 0) panel.line(2, "ask zcode to run a command in the background and it shows up here", .muted);
    } else {
        // Labels line up so the statuses form a column.
        var label_bufs: [BACKGROUND_TASK_LIST_ROWS][256]u8 = undefined;
        var labels: [BACKGROUND_TASK_LIST_ROWS][]const u8 = undefined;
        const start = repl_panel.windowStart(data.items.len, selected, list_rows);
        var label_cells: usize = 0;
        var i: usize = 0;
        while (i < list_rows) : (i += 1) {
            const item = data.items[start + i];
            const label = if (std.mem.trim(u8, item.title, " \t").len > 0) item.title else item.id;
            labels[i] = summarizePromptLine(label, &label_bufs[i]);
            label_cells = @max(label_cells, wcwidth.displayWidth(labels[i]));
        }
        label_cells = @min(label_cells, 48);
        i = 0;
        while (i < list_rows) : (i += 1) {
            const item = data.items[start + i];
            var desc_buf: [96]u8 = undefined;
            const desc = std.fmt.bufPrint(&desc_buf, "{s}" ++ repl_panel.HINT_SEP ++ "{d}%", .{ item.status, item.progress }) catch item.status;
            panel.option(.{
                .label = labels[i],
                .selected = start + i == selected,
                .description = desc,
                .label_cells = label_cells,
            });
        }
    }

    if (preview_rows > 0) {
        if (blank_before_preview) panel.blank();
        const item = data.items[selected];
        const cells = "priority".len;
        var pid_buf: [32]u8 = undefined;
        const values = [_][]const u8{
            item.status,
            if (item.owner.len > 0) item.owner else "-",
            if (item.priority.len > 0) item.priority else "-",
            std.fmt.bufPrint(&pid_buf, "{d}", .{item.run_pid}) catch "-",
        };
        const names = [_][]const u8{ "status", "owner", "priority", "pid" };
        var shown: usize = 0;
        for (names, values) |name, value| {
            if (shown >= preview_rows) break;
            panel.keyValue(name, cells, value);
            shown += 1;
        }
        // The first lines of the task's detail after its header line.
        var detail_line: usize = 1;
        while (shown < preview_rows) : (detail_line += 1) {
            const text = previewLineAt(item.detail, detail_line);
            if (text.len == 0 and detail_line > 1) break;
            if (text.len > 0) {
                panel.line(2, text, .muted);
                shown += 1;
            }
            if (detail_line > 64) break;
        }
    }

    if (blank_before_hint) panel.blank();
    const hint: []const u8 = if (data.items.len == 0)
        "r to refresh" ++ repl_panel.HINT_SEP ++ "esc to close"
    else if (backgroundTaskCanStop(data.items[selected].status))
        "enter to inspect" ++ repl_panel.HINT_SEP ++ "x to stop" ++ repl_panel.HINT_SEP ++ "r to refresh" ++ repl_panel.HINT_SEP ++ "esc to close"
    else
        "enter to inspect" ++ repl_panel.HINT_SEP ++ "r to refresh" ++ repl_panel.HINT_SEP ++ "esc to close";
    panel.hint(hint);
    panel.rule(.accent_dim);
}

const TranscriptNavEvent = enum {
    up,
    down,
    page_up,
    page_down,
    top,
    bottom,
    next_match,
    prev_match,
    toggle,
    select,
    cancel,
    backspace,
    search,
    export_editor,
    dump_scrollback,
    char,
    none,
};

const TranscriptKey = struct {
    event: TranscriptNavEvent,
    char: u8 = 0,
    chord: []const u8 = "",
};

const TranscriptLineRange = struct {
    start: usize,
    end: usize,
};

fn transcriptOverlayVisibleRows(line_count: usize, rows: usize, bottom_margin_rows: usize, show_all: bool) usize {
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const available_rows = @max(bottom_row, @as(usize, 1));
    const body_budget = if (available_rows > 7) available_rows - 6 else 1;
    const max_body_rows = if (show_all) body_budget else @min(@as(usize, 10), body_budget);
    const effective_lines = if (line_count == 0) @as(usize, 1) else line_count;
    return @min(effective_lines, max_body_rows);
}

fn transcriptOverlayRows(line_count: usize, rows: usize, bottom_margin_rows: usize, show_all: bool) usize {
    return transcriptOverlayVisibleRows(line_count, rows, bottom_margin_rows, show_all) + 5;
}

fn buildTranscriptLineRanges(allocator: std.mem.Allocator, text: []const u8) ![]TranscriptLineRange {
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    if (trimmed.len == 0) return allocator.alloc(TranscriptLineRange, 0);

    var lines = std.array_list.Managed(TranscriptLineRange).init(allocator);
    errdefer lines.deinit();

    var start: usize = 0;
    var i: usize = 0;
    while (i <= trimmed.len) : (i += 1) {
        if (i != trimmed.len and trimmed[i] != '\n') continue;
        try lines.append(.{ .start = start, .end = i });
        start = i + 1;
    }

    return try lines.toOwnedSlice();
}

fn transcriptLineAt(text: []const u8, lines: []const TranscriptLineRange, idx: usize) []const u8 {
    if (idx >= lines.len) return "";
    return text[lines[idx].start..lines[idx].end];
}

fn buildTranscriptMatches(
    allocator: std.mem.Allocator,
    text: []const u8,
    lines: []const TranscriptLineRange,
    query: []const u8,
) ![]usize {
    if (query.len == 0 or lines.len == 0) return allocator.alloc(usize, 0);

    var matches = std.array_list.Managed(usize).init(allocator);
    errdefer matches.deinit();

    for (lines, 0..) |line, idx| {
        const line_text = text[line.start..line.end];
        if (@import("../core/parse_helpers.zig").containsIgnoreCase(line_text, query)) {
            try matches.append(idx);
        }
    }

    return try matches.toOwnedSlice();
}

fn centerTranscriptScroll(target_line: usize, visible_rows: usize, line_count: usize) usize {
    if (line_count <= visible_rows) return 0;
    const half = visible_rows / 2;
    var start = if (target_line > half) target_line - half else 0;
    if (start + visible_rows > line_count) start = line_count - visible_rows;
    return start;
}

fn findCurrentTranscriptMatch(matches: []const usize, line_idx: usize) ?usize {
    for (matches, 0..) |match_line, idx| {
        if (match_line == line_idx) return idx;
    }
    return null;
}

fn writeTranscriptToTempFile(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const tmp_dir = @import("../core/env.zig").getenv("TMPDIR") orelse "/tmp";

    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        const path = try std.fmt.allocPrint(
            allocator,
            "{s}/zcode-transcript-{d}-{d}.txt",
            .{ tmp_dir, clock.nowMillis(), attempt },
        );
        errdefer allocator.free(path);

        if (std.Io.Dir.cwd().createFile(rt.io, path, .{ .exclusive = true, .permissions = std.Io.File.Permissions.fromMode(0o600) })) |file| {
            defer file.close(rt.io);
            try file.writeStreamingAll(rt.io, text);
            return path;
        } else |err| switch (err) {
            error.PathAlreadyExists => allocator.free(path),
            else => return err,
        }
    }

    return error.PathAlreadyExists;
}

/// The viewer's `v`: write the transcript to a file and open it in the user's
/// editor, on the terminal (`repl_external_editor.open` steps the session
/// aside and back, repaints the frame under this overlay, and leaves the
/// status-line notice when the editor fails). The file stays either way.
fn openTranscriptInExternalEditor(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const path = try writeTranscriptToTempFile(allocator, text);
    defer allocator.free(path);

    const editor = external_editor.pickEditor();
    const outcome = external_editor.open(allocator, .{ .editor = editor, .path = path });
    return if (outcome.ok())
        allocator.print("transcript saved to {s} and opened in {s}", .{ path, external_editor.displayName(editor) })
    else
        allocator.print("transcript saved to {s}", .{path});
}

fn dumpTranscriptToScrollback(text: []const u8) void {
    const stdout = std_io.stdoutWriter();
    stdout.writeAll("\n=== transcript dump ===\n") catch {};
    stdout.writeAll(text) catch {};
    if (text.len == 0 or text[text.len - 1] != '\n') stdout.writeByte('\n') catch {};
    stdout.writeAll("=== end transcript dump ===\n") catch {};
}

fn readTranscriptKey(fd: std.posix.fd_t, chord_buf: *[24]u8) !TranscriptKey {
    const ch = try readOneByte(fd);
    switch (ch) {
        '\r', '\n' => return .{ .event = .select, .chord = "enter" },
        0x03 => return .{ .event = .cancel, .chord = "ctrl+c" },
        0x04 => return .{ .event = .page_down, .chord = "ctrl+d" },
        0x05 => return .{ .event = .toggle, .chord = "ctrl+e" },
        0x15 => return .{ .event = .page_up, .chord = "ctrl+u" },
        0x7f, 0x08 => return .{ .event = .backspace, .chord = "backspace" },
        0x1b => {
            var poll_fds = [1]std.posix.pollfd{.{
                .fd = fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = if (repl_input.pendingPushBack().len > 0) 1 else std.posix.poll(&poll_fds, 30) catch 0;
            if (ready == 0) return .{ .event = .cancel, .chord = "escape" };

            const second = readOneByte(fd) catch return .{ .event = .cancel, .chord = "escape" };
            // Swallow terminal capability replies (DCS/OSC/SOS/PM/APC) rather
            // than reading their ESC as a cancel. See drainStringTerminated.
            if (second == 'P' or second == ']' or second == 'X' or second == '^' or second == '_') {
                drainStringTerminated(fd);
                return .{ .event = .none };
            }
            if (second != '[') {
                // See readPickerKey: the byte behind a bare Escape is the
                // next key's, not this one's.
                repl_input.unreadByte(second);
                return .{ .event = .cancel, .chord = "escape" };
            }

            var seq: [32]u8 = undefined;
            seq[0] = readOneByte(fd) catch return .{ .event = .none };
            var len: usize = 1;
            while (len < seq.len) : (len += 1) {
                const byte = seq[len - 1];
                if (byte >= 0x40 and byte <= 0x7E) break;
                seq[len] = readOneByte(fd) catch return .{ .event = .none };
            }

            const final = seq[len - 1];
            if (wheelDirection(seq[0..len])) |up| {
                return if (up) .{ .event = .up, .chord = "up" } else .{ .event = .down, .chord = "down" };
            }
            if (final == 'u') {
                if (repl_input.parseKittyKeyPayload(seq[0 .. len - 1])) |key| {
                    const has_ctrl = (key.mods >= 5) and (((key.mods - 1) & 4) != 0);
                    if (has_ctrl and (key.codepoint == 101 or key.codepoint == 69 or key.codepoint == 5)) return .{ .event = .toggle, .chord = "ctrl+e" };
                    if (has_ctrl and (key.codepoint == 117 or key.codepoint == 85 or key.codepoint == 21)) return .{ .event = .page_up, .chord = "ctrl+u" };
                    if (has_ctrl and (key.codepoint == 100 or key.codepoint == 68 or key.codepoint == 4)) return .{ .event = .page_down, .chord = "ctrl+d" };
                    if (key.codepoint == 13 or key.codepoint == 10) return .{ .event = .select, .chord = "enter" };
                    if (key.codepoint == 27) return .{ .event = .cancel, .chord = "escape" };
                    if (key.codepoint == 127 or key.codepoint == 8) return .{ .event = .backspace, .chord = "backspace" };
                }
            }

            return switch (final) {
                'A' => .{ .event = .up, .chord = "up" },
                'B' => .{ .event = .down, .chord = "down" },
                'H' => .{ .event = .top, .chord = "home" },
                'F' => .{ .event = .bottom, .chord = "end" },
                '~' => switch (seq[0]) {
                    '5' => .{ .event = .page_up, .chord = "pageup" },
                    '6' => .{ .event = .page_down, .chord = "pagedown" },
                    '1', '7' => .{ .event = .top, .chord = "home" },
                    '4', '8' => .{ .event = .bottom, .chord = "end" },
                    else => .{ .event = .none },
                },
                else => .{ .event = .none },
            };
        },
        else => {
            if (ch >= 0x20 and ch < 0x7f) {
                chord_buf[0] = std.ascii.toLower(ch);
                return switch (ch) {
                    '/' => .{ .event = .search, .char = ch, .chord = chord_buf[0..1] },
                    'v', 'V' => .{ .event = .export_editor, .char = ch, .chord = chord_buf[0..1] },
                    '[' => .{ .event = .dump_scrollback, .char = ch, .chord = chord_buf[0..1] },
                    'n' => .{ .event = .next_match, .char = ch, .chord = chord_buf[0..1] },
                    'N' => .{ .event = .prev_match, .char = ch, .chord = chord_buf[0..1] },
                    else => .{ .event = .char, .char = ch, .chord = chord_buf[0..1] },
                };
            }
            return .{ .event = .none };
        },
    }
}

pub fn runTranscriptOverlayLoop(
    data: TranscriptOverlayData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !void {
    const fd = std.Io.File.stdin().handle;
    const line_ranges = try buildTranscriptLineRanges(data.allocator, data.text);
    defer data.allocator.free(line_ranges);

    var show_all = false;
    var scroll_offset: usize = 0;
    var query_buf: [256]u8 = undefined;
    var query_len: usize = 0;
    var previous_query_buf: [256]u8 = undefined;
    var previous_query_len: usize = 0;
    var search_open = false;
    var matches = try data.allocator.alloc(usize, 0);
    defer data.allocator.free(matches);
    var current_match: usize = 0;
    var status: ?[]u8 = null;
    defer if (status) |msg| data.allocator.free(msg);

    while (true) {
        const visible_rows = transcriptOverlayVisibleRows(line_ranges.len, terminalRows(), bottom_margin_rows, show_all);
        const effective_lines = if (line_ranges.len == 0) @as(usize, 1) else line_ranges.len;
        const max_scroll = if (effective_lines > visible_rows) effective_lines - visible_rows else 0;
        if (scroll_offset > max_scroll) scroll_offset = max_scroll;

        renderTranscriptOverlay(
            data.text,
            line_ranges,
            scroll_offset,
            show_all,
            query_buf[0..query_len],
            matches,
            current_match,
            search_open,
            status,
            bottom_margin_rows,
        );

        var chord_buf: [24]u8 = undefined;
        const key = readTranscriptKey(fd, &chord_buf) catch {
            clearTranscriptOverlay(line_ranges.len, terminalRows(), bottom_margin_rows, show_all);
            return;
        };
        const ev = resolveTranscriptBinding(bindings, key.chord, key.event);

        switch (ev) {
            .up => {
                if (scroll_offset > 0) scroll_offset -= 1;
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .down => {
                if (scroll_offset < max_scroll) scroll_offset += 1;
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .page_up => {
                const step = if (visible_rows > 0) visible_rows else 1;
                scroll_offset = if (scroll_offset > step) scroll_offset - step else 0;
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .page_down => {
                const step = if (visible_rows > 0) visible_rows else 1;
                scroll_offset = @min(scroll_offset + step, max_scroll);
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .top => {
                scroll_offset = 0;
                if (matches.len > 0) current_match = 0;
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .bottom => {
                scroll_offset = max_scroll;
                if (matches.len > 0) current_match = matches.len - 1;
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .next_match => {
                if (search_open) {
                    if (query_len < query_buf.len) {
                        query_buf[query_len] = 'n';
                        query_len += 1;
                        const new_matches_1 = try buildTranscriptMatches(data.allocator, data.text, line_ranges, query_buf[0..query_len]);
                        data.allocator.free(matches);
                        matches = new_matches_1;
                        current_match = 0;
                        if (matches.len > 0) scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                    }
                } else if (matches.len > 0) {
                    current_match = (current_match + 1) % matches.len;
                    scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                }
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .prev_match => {
                if (search_open) {
                    if (query_len < query_buf.len) {
                        query_buf[query_len] = 'N';
                        query_len += 1;
                        const new_matches_2 = try buildTranscriptMatches(data.allocator, data.text, line_ranges, query_buf[0..query_len]);
                        data.allocator.free(matches);
                        matches = new_matches_2;
                        current_match = 0;
                        if (matches.len > 0) scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                    }
                } else if (matches.len > 0) {
                    current_match = if (current_match == 0) matches.len - 1 else current_match - 1;
                    scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                }
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .toggle => {
                show_all = !show_all;
                if (matches.len > 0) {
                    scroll_offset = centerTranscriptScroll(matches[current_match], transcriptOverlayVisibleRows(line_ranges.len, terminalRows(), bottom_margin_rows, show_all), line_ranges.len);
                }
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .select => {
                if (search_open) search_open = false;
            },
            .cancel => {
                if (search_open) {
                    @memcpy(query_buf[0..previous_query_len], previous_query_buf[0..previous_query_len]);
                    query_len = previous_query_len;
                    const new_matches_3 = try buildTranscriptMatches(data.allocator, data.text, line_ranges, query_buf[0..query_len]);
                    data.allocator.free(matches);
                    matches = new_matches_3;
                    current_match = 0;
                    if (matches.len > 0) scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                    search_open = false;
                    if (status) |msg| {
                        data.allocator.free(msg);
                        status = null;
                    }
                    continue;
                }
                clearTranscriptOverlay(line_ranges.len, terminalRows(), bottom_margin_rows, show_all);
                return;
            },
            .backspace => {
                if (search_open and query_len > 0) {
                    query_len -= 1;
                    const new_matches_4 = try buildTranscriptMatches(data.allocator, data.text, line_ranges, query_buf[0..query_len]);
                    data.allocator.free(matches);
                    matches = new_matches_4;
                    current_match = 0;
                    if (matches.len > 0) {
                        scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                    }
                }
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .search => {
                if (!search_open) {
                    previous_query_len = query_len;
                    @memcpy(previous_query_buf[0..query_len], query_buf[0..query_len]);
                    search_open = true;
                } else if (query_len < query_buf.len) {
                    query_buf[query_len] = '/';
                    query_len += 1;
                    const new_matches_5 = try buildTranscriptMatches(data.allocator, data.text, line_ranges, query_buf[0..query_len]);
                    data.allocator.free(matches);
                    matches = new_matches_5;
                    current_match = 0;
                    if (matches.len > 0) scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                }
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .export_editor => {
                if (!search_open) {
                    if (status) |msg| data.allocator.free(msg);
                    status = openTranscriptInExternalEditor(data.allocator, data.text) catch |err|
                        try std.fmt.allocPrint(data.allocator, "transcript export failed: {s}", .{@errorName(err)});
                } else if (query_len < query_buf.len) {
                    query_buf[query_len] = key.char;
                    query_len += 1;
                    const new_matches_6 = try buildTranscriptMatches(data.allocator, data.text, line_ranges, query_buf[0..query_len]);
                    data.allocator.free(matches);
                    matches = new_matches_6;
                    current_match = 0;
                    if (matches.len > 0) scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                }
            },
            .dump_scrollback => {
                if (!search_open) {
                    clearTranscriptOverlay(line_ranges.len, terminalRows(), bottom_margin_rows, show_all);
                    dumpTranscriptToScrollback(data.text);
                    if (status) |msg| data.allocator.free(msg);
                    status = try data.allocator.dupe(u8, "transcript dumped to terminal scrollback");
                } else if (query_len < query_buf.len) {
                    query_buf[query_len] = '[';
                    query_len += 1;
                    const new_matches_7 = try buildTranscriptMatches(data.allocator, data.text, line_ranges, query_buf[0..query_len]);
                    data.allocator.free(matches);
                    matches = new_matches_7;
                    current_match = 0;
                    if (matches.len > 0) scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                }
            },
            .char => {
                if (search_open) {
                    if (query_len < query_buf.len) {
                        query_buf[query_len] = key.char;
                        query_len += 1;
                        const new_matches_8 = try buildTranscriptMatches(data.allocator, data.text, line_ranges, query_buf[0..query_len]);
                        data.allocator.free(matches);
                        matches = new_matches_8;
                        current_match = 0;
                        if (matches.len > 0) {
                            scroll_offset = centerTranscriptScroll(matches[current_match], visible_rows, line_ranges.len);
                        }
                    }
                    if (status) |msg| {
                        data.allocator.free(msg);
                        status = null;
                    }
                    continue;
                }

                switch (key.char) {
                    'q', 'Q' => {
                        clearTranscriptOverlay(line_ranges.len, terminalRows(), bottom_margin_rows, show_all);
                        return;
                    },
                    'j' => {
                        if (scroll_offset < max_scroll) scroll_offset += 1;
                    },
                    'k' => {
                        if (scroll_offset > 0) scroll_offset -= 1;
                    },
                    'g' => {
                        scroll_offset = 0;
                    },
                    'G' => {
                        scroll_offset = max_scroll;
                    },
                    else => {},
                }

                if (matches.len > 0) {
                    const focus_line = @min(scroll_offset, line_ranges.len - 1);
                    if (findCurrentTranscriptMatch(matches, focus_line)) |match_idx| current_match = match_idx;
                }
                if (status) |msg| {
                    data.allocator.free(msg);
                    status = null;
                }
            },
            .none => {},
        }
    }
}

fn renderTranscriptOverlay(
    text: []const u8,
    lines: []const TranscriptLineRange,
    scroll_offset: usize,
    show_all: bool,
    query: []const u8,
    matches: []const usize,
    current_match: usize,
    search_open: bool,
    status: ?[]const u8,
    bottom_margin_rows: usize,
) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const bottom_row = if (status_row > 1) status_row - 1 else 1;

    const visible_rows = transcriptOverlayVisibleRows(lines.len, rows, bottom_margin_rows, show_all);
    const overlay_rows = transcriptOverlayRows(lines.len, rows, bottom_margin_rows, show_all);
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var box_w: usize = if (cols < 72) cols else if (cols < 120) cols else 120;
    if (box_w < 4) box_w = 4;
    const inner = box_w - 2;

    var seq: [65536]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");

    appendCursorTo(&seq, &pos, top_row);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x8c" });
    appendRepeatByte(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x94\x90", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 1);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_header), "TRANSCRIPT", ovl(.reset) });
    var title_meta_buf: [160]u8 = undefined;
    const title_meta = std.fmt.bufPrint(
        &title_meta_buf,
        "{s}{s}{s}  {d} lines",
        .{
            ovl(.overlay_label),
            if (show_all) "expanded" else "compact",
            ovl(.overlay_value),
            lines.len,
        },
    ) catch "";
    const title_meta_inner = if (inner > 12) inner - 11 else 0;
    appendLiteral(&seq, &pos, " ");
    if (title_meta_inner > 0) {
        const clipped_meta = clipAnsiByVisibleWidth(title_meta, title_meta_inner);
        appendLiteral(&seq, &pos, clipped_meta);
        const meta_visible = visibleLenAnsi(clipped_meta);
        if (title_meta_inner > meta_visible) appendRepeatByte(&seq, &pos, " ", title_meta_inner - meta_visible);
    }
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 2);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_search), "search: ", ovl(.reset) });
    const search_inner = if (inner > 10) inner - 9 else 0;
    if (query.len > 0 or search_open) {
        appendLiteral(&seq, &pos, ovl(.overlay_value));
        const clipped_query = if (query.len > search_inner) query[0..search_inner] else query;
        appendLiteral(&seq, &pos, clipped_query);
        appendLiteral(&seq, &pos, ovl(.reset));
        if (search_inner > clipped_query.len) appendRepeatByte(&seq, &pos, " ", search_inner - clipped_query.len);
    } else {
        var hint_buf: [128]u8 = undefined;
        var hint_len: usize = 0;
        appendParts(&hint_buf, &hint_len, .{ ovl(.overlay_hint), "type / to search, n/N to jump matches", ovl(.reset) });
        const hint = hint_buf[0..hint_len];
        const clipped_hint = clipAnsiByVisibleWidth(hint, search_inner);
        appendLiteral(&seq, &pos, clipped_hint);
        const hint_visible = visibleLenAnsi(clipped_hint);
        if (search_inner > hint_visible) appendRepeatByte(&seq, &pos, " ", search_inner - hint_visible);
    }
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 3);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x9c" });
    appendRepeatByte(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x94\xa4", ovl(.reset) });

    var row_idx: usize = 0;
    while (row_idx < visible_rows) : (row_idx += 1) {
        appendCursorTo(&seq, &pos, top_row + 4 + row_idx);
        appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.reset) });

        const text_width = if (inner > 3) inner - 3 else 0;
        if (lines.len == 0) {
            appendParts(&seq, &pos, .{ ovl(.overlay_hint), "transcript: empty", ovl(.reset) });
            if (text_width > 17) appendRepeatByte(&seq, &pos, " ", text_width - 17);
            appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
            continue;
        }

        const line_idx = scroll_offset + row_idx;
        const line_text = transcriptLineAt(text, lines, line_idx);
        const is_current_match = matches.len > 0 and current_match < matches.len and matches[current_match] == line_idx;
        const is_match = query.len > 0 and @import("../core/parse_helpers.zig").containsIgnoreCase(line_text, query);

        if (is_current_match) {
            appendParts(&seq, &pos, .{ ovl(.overlay_active), repl_panel.POINTER, ovl(.reset), " " });
        } else if (is_match) {
            appendParts(&seq, &pos, .{ ovl(.overlay_search), "•", ovl(.reset), " " });
        } else {
            appendLiteral(&seq, &pos, "  ");
        }

        var sanitized_buf: [1024]u8 = undefined;
        const sanitized = sanitizeText(line_text, sanitized_buf[0..]);
        const clipped = if (sanitized.len > text_width) sanitized[0..text_width] else sanitized;

        // The match is shown in reverse video: an attribute, so not on a
        // terminal that takes no styling at all.
        if (query.len > 0 and is_match and repl_panel.activeStyle().styled()) {
            var highlight_buf: [2048]u8 = undefined;
            var stream = std.Io.Writer.fixed(&highlight_buf);
            format.writeHighlightedMatch(&stream, clipped, query) catch {
                appendLiteral(&seq, &pos, ovl(.overlay_value));
                appendLiteral(&seq, &pos, clipped);
                appendLiteral(&seq, &pos, ovl(.reset));
                if (text_width > clipped.len) appendRepeatByte(&seq, &pos, " ", text_width - clipped.len);
                appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
                continue;
            };
            appendLiteral(&seq, &pos, ovl(.overlay_value));
            appendLiteral(&seq, &pos, stream.buffered());
            appendLiteral(&seq, &pos, ovl(.reset));
        } else {
            appendLiteral(&seq, &pos, ovl(.overlay_value));
            appendLiteral(&seq, &pos, clipped);
            appendLiteral(&seq, &pos, ovl(.reset));
        }
        if (text_width > clipped.len) appendRepeatByte(&seq, &pos, " ", text_width - clipped.len);
        appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }

    appendCursorTo(&seq, &pos, top_row + 4 + visible_rows);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_hint) });
    var footer_text: []const u8 = "";
    if (status) |msg| {
        footer_text = msg;
    } else if (search_open) {
        footer_text = "Enter keep  Esc restore  n/N move  q close";
    } else {
        var footer_buf: [256]u8 = undefined;
        footer_text = if (query.len > 0 and matches.len > 0)
            std.fmt.bufPrint(
                &footer_buf,
                "{d}/{d} matches  ·  / search  ·  n/N jump  ·  ctrl+e {s}  ·  v editor  ·  [ scrollback  ·  q close",
                .{ current_match + 1, matches.len, if (show_all) "collapse" else "expand" },
            ) catch "transcript"
        else
            std.fmt.bufPrint(
                &footer_buf,
                "/ search  ·  j/k or ↑↓ scroll  ·  g/G top/bottom  ·  ctrl+e {s}  ·  v editor  ·  [ scrollback  ·  q close",
                .{if (show_all) "collapse" else "expand"},
            ) catch "transcript";
    }
    const footer_inner = if (inner > 2) inner - 2 else 0;
    const clipped_footer = clipAnsiByVisibleWidth(footer_text, footer_inner);
    appendLiteral(&seq, &pos, clipped_footer);
    const footer_visible = visibleLenAnsi(clipped_footer);
    if (footer_inner > footer_visible) appendRepeatByte(&seq, &pos, " ", footer_inner - footer_visible);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 5 + visible_rows);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x94" });
    appendRepeatByte(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x94\x98", ovl(.reset) });

    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn clearTranscriptOverlay(line_count: usize, rows: usize, bottom_margin_rows: usize, show_all: bool) void {
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const overlay_rows = transcriptOverlayRows(line_count, rows, bottom_margin_rows, show_all);
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var seq: [4096]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");
    var row: usize = 0;
    while (row < overlay_rows) : (row += 1) {
        appendCursorTo(&seq, &pos, top_row + row);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }
    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn visibleLenAnsi(text: []const u8) usize {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != 0x1b) {
            len += 1;
            continue;
        }
        if (i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) : (i += 1) {}
        }
    }
    return len;
}

fn clipAnsiByVisibleWidth(text: []const u8, width: usize) []const u8 {
    if (width == 0 or text.len == 0) return "";

    var visible: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) : (i += 1) {}
            if (i < text.len) i += 1;
            continue;
        }
        if (visible == width) break;
        visible += 1;
        i += 1;
    }
    return text[0..@min(i, text.len)];
}

// ── Output style picker ──

fn styleScopeLabel(scope: output_styles.StyleScope) []const u8 {
    return switch (scope) {
        .builtin => "builtin",
        .plugin => "plugin",
        .user => "user",
        .workspace => "workspace",
    };
}

/// Most styles the picker lists at once.
const STYLE_PICKER_VISIBLE: usize = 10;

fn initialStylePickerSelection(data: StylePickerData) usize {
    for (data.items, 0..) |item, idx| {
        if (std.ascii.eqlIgnoreCase(item.name, data.current_style)) return idx;
    }
    return 0;
}

pub fn runStylePickerOverlayLoop(
    data: StylePickerData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?usize {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var filter_buf: [64]u8 = undefined;
    var filter_len: usize = 0;
    var selected: usize = initialStylePickerSelection(data);
    const contexts = [_]keybindings.BindingContext{.Select};
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    while (true) {
        var filtered_indices: [64]usize = undefined;
        var filtered_count: usize = 0;
        for (data.items, 0..) |item, idx| {
            if (filter_len == 0 or
                containsFilter(item.name, filter_buf[0..filter_len]) or
                containsFilter(item.description, filter_buf[0..filter_len]))
            {
                if (filtered_count < filtered_indices.len) {
                    filtered_indices[filtered_count] = idx;
                    filtered_count += 1;
                }
            }
        }

        if (filtered_count > 0 and selected >= filtered_count) selected = filtered_count - 1;

        renderStylePickerOverlay(data, filtered_indices[0..filtered_count], selected, filter_buf[0..filter_len], &surface);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            surface.clear();
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (filtered_count == 0) 0 else if (selected == 0) filtered_count - 1 else selected - 1,
            .down, .next => selected = if (filtered_count == 0) 0 else (selected + 1) % filtered_count,
            .select => {
                surface.clear();
                if (filtered_count == 0) return null;
                return filtered_indices[selected];
            },
            .cancel => {
                surface.clear();
                return null;
            },
            .backspace => {
                if (filter_len > 0) {
                    filter_len -= 1;
                    selected = 0;
                }
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                    selected = 0;
                }
            },
            .tab, .shift_tab, .toggle, .none => {},
        }
    }
}

fn renderStylePickerOverlay(data: StylePickerData, filtered: []const usize, selected: usize, filter: []const u8, surface: *repl_panel.Surface) void {
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildStylePickerPanel(&panel, data, filtered, selected, filter, approvalRoom(surface.bottom_margin_rows));
    surface.paint(&panel);
}

/// The output-style picker: a mint rule, the "Output style" title, the
/// current style (or the filter being typed) as the subject, a window of up
/// to ten styles as an option list -- each with its scope, or "current",
/// and the first sentence of its description -- the keys, and the mint-dim
/// rule.
fn buildStylePickerPanel(
    panel: *repl_panel.Panel,
    data: StylePickerData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    room: usize,
) void {
    const want = @max(@min(filtered.len, STYLE_PICKER_VISIBLE), 1);
    var left = room -| 3;
    const visible = @min(want, left);
    left -= visible;
    const show_hint = takeRows(&left, 1);
    const show_subject = takeRows(&left, 1);
    const blank_before_hint = show_hint and takeRows(&left, 1);
    const blank_after_subject = show_subject and takeRows(&left, 1);

    panel.rule(.accent);
    panel.title("Output style", .plain);
    if (show_subject) {
        var subject_buf: [160]u8 = undefined;
        const subject = if (filter.len == 0)
            std.fmt.bufPrint(&subject_buf, "current: {s}", .{data.current_style}) catch "current"
        else
            std.fmt.bufPrint(&subject_buf, "filter: {s}", .{filter}) catch "filter";
        panel.subject(subject);
    }
    if (blank_after_subject) panel.blank();

    if (filtered.len == 0) {
        panel.line(2, "no style matches the filter", .muted);
    } else {
        var start: usize = 0;
        if (filtered.len > visible) {
            const half = visible / 2;
            if (selected > half) start = selected - half;
            if (start + visible > filtered.len) start = filtered.len - visible;
        }
        var label_cells: usize = 0;
        for (filtered) |idx| label_cells = @max(label_cells, wcwidth.displayWidth(data.items[idx].name));
        var row: usize = 0;
        while (row < visible and start + row < filtered.len) : (row += 1) {
            const item = data.items[filtered[start + row]];
            // Name, then the muted description: no scope or "current"
            // tag (the subject row already names the current style).
            var summary_buf: [256]u8 = undefined;
            const desc = repl_answer.summary(&summary_buf, item.description, 200);
            panel.option(.{ .label = item.name, .description = desc, .label_cells = label_cells, .selected = start + row == selected });
        }
    }

    if (blank_before_hint) panel.blank();
    if (show_hint) panel.hint("enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel" ++ repl_panel.HINT_SEP ++ "type to filter");
    panel.rule(.accent_dim);
}

const repl_answer = @import("repl_answer.zig");

test "style picker panel: title, current style, aligned options, keys" {
    var items = [_]output_styles.OutputStyle{
        .{ .name = @constCast("default"), .description = @constCast("Default style. More words."), .prompt = @constCast(""), .scope = .builtin, .source_path = @constCast("") },
        .{ .name = @constCast("explanatory"), .description = @constCast("Explains choices."), .prompt = @constCast(""), .scope = .user, .source_path = @constCast("") },
    };
    const data = StylePickerData{ .allocator = std.testing.allocator, .current_style = "default", .items = items[0..] };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    const filtered = [_]usize{ 0, 1 };
    buildStylePickerPanel(&panel, data, &filtered, 1, "", 30);
    var buf: [4096]u8 = undefined;
    const rule = comptime_str.repeat(repl_panel.RULE, 80);
    try std.testing.expectEqualStrings(
        rule ++ "\n" ++
            "Output style\n" ++
            "current: default\n" ++
            "\n" ++
            "  default      Default style.\n" ++
            repl_panel.POINTER ++ " explanatory  Explains choices.\n" ++
            "\n" ++
            "enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel" ++ repl_panel.HINT_SEP ++ "type to filter\n" ++
            rule ++ "\n",
        panelText(&buf, &panel),
    );

    // A filter that matches nothing says so in place of the list.
    var empty = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildStylePickerPanel(&empty, data, &.{}, 0, "zz", 30);
    const text = panelText(&buf, &empty);
    try std.testing.expect(std.mem.indexOf(u8, text, "filter: zz\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "  no style matches the filter\n") != null);
}

// ── /help dialog (r4-help-01) ──────────────────────────────────────────────
// Reference: HelpV2.tsx -- a dialog titled "<product> v<version>" with tabs
// general | commands | custom-commands (tab/shift+tab or arrows to switch,
// up/down to scroll, esc to close). zcode's `/help` used to spill ~100
// flat rows into the scrolling transcript instead.

/// The three tabs of the /help overlay, in reference left-to-right order.
/// `next`/`prev` wrap around so tab/shift+tab can cycle indefinitely.
pub const HelpOverlayTab = enum {
    general,
    commands,
    custom,

    pub fn label(self: HelpOverlayTab) []const u8 {
        return switch (self) {
            .general => "general",
            .commands => "commands",
            .custom => "custom-commands",
        };
    }

    pub fn next(self: HelpOverlayTab) HelpOverlayTab {
        return switch (self) {
            .general => .commands,
            .commands => .custom,
            .custom => .general,
        };
    }

    pub fn prev(self: HelpOverlayTab) HelpOverlayTab {
        return switch (self) {
            .general => .custom,
            .commands => .general,
            .custom => .commands,
        };
    }
};

/// Pre-built content for all three tabs. The caller (repl.zig's `/help`
/// handler) builds `command_lines`/`custom_lines` once from an arena
/// before the loop starts -- disk I/O and command-catalog assembly
/// happen once per `/help` invocation, not once per keystroke/redraw.
pub const HelpOverlayData = struct {
    app_name: []const u8,
    app_version: []const u8,
    general_lines: []const repl_help.HelpOverlayLine,
    command_lines: []const repl_help.HelpOverlayLine,
    custom_lines: []const repl_help.HelpOverlayLine,
};

fn helpOverlayLinesForTab(data: HelpOverlayData, tab: HelpOverlayTab) []const repl_help.HelpOverlayLine {
    return switch (tab) {
        .general => data.general_lines,
        .commands => data.command_lines,
        .custom => data.custom_lines,
    };
}

/// Rows the /help panel's frame takes around its body: the two rules, the
/// title, the tab row, a blank row on each side of the body, and the hint.
const HELP_PANEL_CHROME_ROWS: usize = 7;

/// Body rows the /help panel shows in `room` rows: as many as the open tab
/// needs and no more. The panel takes the composer's place and grows only
/// as far as its content, so a short tab leaves the transcript in view
/// instead of a column of empty rows.
fn helpOverlayBodyRows(room: usize, data: HelpOverlayData, active: HelpOverlayTab, cols: usize) usize {
    // Rows, not lines: on a narrow terminal the intro wraps, and counting it
    // as one row would push the last line (the docs link) out of the panel.
    var rows: usize = 0;
    for (helpOverlayLinesForTab(data, active)) |line| {
        var probe = repl_panel.Panel.init(repl_panel.Style.plain, cols);
        rows += appendHelpLine(&probe, line, 8);
    }
    return @max(@min(room -| HELP_PANEL_CHROME_ROWS, rows), 1);
}

/// The furthest the open tab can scroll: the first line from which the rest
/// of the tab fits in `body_rows` rows. Counted in rows, since a line wraps
/// on a narrow terminal.
fn helpOverlayMaxScroll(data: HelpOverlayData, active: HelpOverlayTab, cols: usize, body_rows: usize) usize {
    const lines = helpOverlayLinesForTab(data, active);
    var rows: usize = 0;
    var idx = lines.len;
    while (idx > 0) {
        var probe = repl_panel.Panel.init(repl_panel.Style.plain, cols);
        const line_rows = appendHelpLine(&probe, lines[idx - 1], 8);
        if (rows + line_rows > body_rows) break;
        rows += line_rows;
        idx -= 1;
    }
    return idx;
}

/// The tab row: the open tab in the accent, the others muted, no brackets.
/// Without colour the accent cannot say which tab is open, so the open tab
/// is behind the pointer instead, as a selected option is.
/// The pointer column takes two cells a tab, so the gaps between tabs close
/// up to one cell then: the row stays 38 cells, inside the panel of a
/// 40-column terminal, the narrowest zcode lays out for.
fn helpOverlayTabRow(out: []u8, style: repl_panel.Style, active: HelpOverlayTab) []const u8 {
    var pos: usize = 0;
    const tabs = [_]HelpOverlayTab{ .general, .commands, .custom };
    const pointed = !style.colored();
    for (tabs, 0..) |tab, i| {
        if (i > 0) appendLiteral(out, &pos, if (pointed) " " else "   ");
        if (pointed) appendLiteral(out, &pos, if (tab == active) repl_panel.POINTER ++ " " else "  ");
        appendLiteral(out, &pos, if (tab == active) style.sgr(.brand_accent) else style.sgr(.dim));
        appendLiteral(out, &pos, tab.label());
        appendLiteral(out, &pos, style.sgr(.reset));
    }
    return out[0..pos];
}

/// One body line: a section label bold, a "key  description" pair with the
/// description muted on its column, anything else plain and wrapped.
/// Returns the rows it took (at most `max_rows`).
fn appendHelpLine(panel: *repl_panel.Panel, line: repl_help.HelpOverlayLine, max_rows: usize) usize {
    if (max_rows == 0) return 0;
    if (line.text.len == 0) {
        panel.blank();
        return 1;
    }
    if (line.is_section) {
        panel.title(line.text, .plain);
        return 1;
    }
    const indent = line.text.len - std.mem.trimStart(u8, line.text, " ").len;
    const rest = line.text[indent..];
    // A link is sky, the one place the brand uses it.
    if (std.mem.indexOf(u8, rest, "https://")) |url_at| {
        const url_end = std.mem.indexOfScalarPos(u8, rest, url_at, ' ') orelse rest.len;
        if (wcwidth.displayWidth(rest) <= panel.width) {
            var row_buf: [512]u8 = undefined;
            var pos: usize = 0;
            appendLiteral(&row_buf, &pos, rest[0..url_at]);
            appendLiteral(&row_buf, &pos, panel.style.sgr(.link));
            appendLiteral(&row_buf, &pos, rest[url_at..url_end]);
            appendLiteral(&row_buf, &pos, panel.style.sgr(.reset));
            appendLiteral(&row_buf, &pos, rest[url_end..]);
            panel.painted(row_buf[0..pos]);
            return 1;
        }
    }
    if (std.mem.indexOf(u8, rest, "  ")) |gap| {
        var desc_at = gap;
        while (desc_at < rest.len and rest[desc_at] == ' ') desc_at += 1;
        if (desc_at < rest.len) {
            const opt: repl_panel.Option = .{
                .label = rest[0..gap],
                .description = rest[desc_at..],
                .label_cells = desc_at -| 2,
                // The description is what the row is for: wrapped on its
                // column on a narrow terminal, not cut with "…".
                .wrap = true,
            };
            var probe = repl_panel.Panel.init(panel.style, panel.cols);
            probe.option(opt);
            if (probe.rowCount() <= max_rows) {
                panel.option(opt);
                return probe.rowCount();
            }
            var one_row = opt;
            one_row.wrap = false;
            panel.option(one_row);
            return 1;
        }
    }
    return panel.wrapped(0, rest, .plain, max_rows);
}

/// The /help panel: title, tabs, the open tab's lines from `scroll`, the
/// keys, between the two rules.
fn buildHelpPanel(panel: *repl_panel.Panel, data: HelpOverlayData, active: HelpOverlayTab, scroll: usize, body_rows: usize, scrollable: bool) void {
    const lines = helpOverlayLinesForTab(data, active);
    panel.rule(.accent);
    // Like the banner: the name bold, the version muted.
    var title_buf: [256]u8 = undefined;
    var title_pos: usize = 0;
    appendLiteral(&title_buf, &title_pos, panel.style.sgr(.bold));
    appendLiteral(&title_buf, &title_pos, data.app_name);
    appendLiteral(&title_buf, &title_pos, panel.style.sgr(.reset));
    appendLiteral(&title_buf, &title_pos, panel.style.sgr(.dim));
    appendLiteral(&title_buf, &title_pos, " v");
    appendLiteral(&title_buf, &title_pos, wcwidth.truncateToWidth(data.app_version, panel.width -| (data.app_name.len + 2)));
    appendLiteral(&title_buf, &title_pos, panel.style.sgr(.reset));
    panel.painted(title_buf[0..title_pos]);
    var tab_buf: [256]u8 = undefined;
    panel.painted(helpOverlayTabRow(&tab_buf, panel.style, active));
    panel.blank();
    var used: usize = 0;
    var idx = scroll;
    while (used < body_rows and idx < lines.len) : (idx += 1) {
        used += appendHelpLine(panel, lines[idx], body_rows - used);
    }
    while (used < body_rows) : (used += 1) panel.blank();
    panel.blank();
    panel.hint(if (scrollable)
        "tab to switch" ++ repl_panel.HINT_SEP ++ "\xe2\x86\x91\xe2\x86\x93 to scroll" ++ repl_panel.HINT_SEP ++ "esc to close"
    else
        "tab to switch" ++ repl_panel.HINT_SEP ++ "esc to close");
    panel.rule(.accent_dim);
}

pub fn runHelpOverlayLoop(data: HelpOverlayData, bottom_margin_rows: usize, bindings: ?*const keybindings.RuntimeKeybindings) !void {
    const fd = std.Io.File.stdin().handle;
    var active: HelpOverlayTab = .general;
    var scroll: usize = 0;
    const contexts = [_]keybindings.BindingContext{.Select};
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    while (true) {
        const body_rows = helpOverlayBodyRows(helpRoom(bottom_margin_rows), data, active, terminalCols());
        const max_scroll = helpOverlayMaxScroll(data, active, terminalCols(), body_rows);
        if (scroll > max_scroll) scroll = max_scroll;

        var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
        buildHelpPanel(&panel, data, active, scroll, body_rows, max_scroll > 0);
        surface.paint(&panel);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            surface.clear();
            return;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => scroll = if (scroll > 0) scroll - 1 else 0,
            .down => scroll = if (scroll < max_scroll) scroll + 1 else max_scroll,
            .tab => {
                active = active.next();
                scroll = 0;
            },
            .shift_tab => {
                active = active.prev();
                scroll = 0;
            },
            .cancel, .select => {
                surface.clear();
                return;
            },
            .toggle, .backspace, .char, .next, .none => {},
        }
    }
}

// ── Command palette --------------------------------------------------------

fn commandPaletteOverlayRows(item_count: usize) usize {
    // `usize`, not inferred: @min with a comptime-known bound narrows its
    // result to the smallest type that holds the bound (u4 for 8), and
    // `visible * 2` then overflowed it -- the palette panicked on open.
    const visible: usize = @min(if (item_count == 0) @as(usize, 1) else item_count, @as(usize, 8));
    return 7 + (visible * 2);
}

pub fn runCommandPaletteOverlayLoop(
    data: CommandPaletteData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?usize {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var filter_buf: [72]u8 = undefined;
    var filter_len: usize = 0;
    var selected = @min(data.initial_selection, data.items.len - 1);
    const contexts = [_]keybindings.BindingContext{.Select};

    while (true) {
        var filtered_indices: [96]usize = undefined;
        var filtered_count: usize = 0;
        for (data.items, 0..) |item, idx| {
            if (filter_len == 0 or
                containsFilter(item.title, filter_buf[0..filter_len]) or
                containsFilter(item.detail, filter_buf[0..filter_len]) or
                containsFilter(item.shortcut, filter_buf[0..filter_len]) or
                containsFilter(item.category, filter_buf[0..filter_len]) or
                containsFilter(item.state, filter_buf[0..filter_len]))
            {
                if (filtered_count < filtered_indices.len) {
                    filtered_indices[filtered_count] = idx;
                    filtered_count += 1;
                }
            }
        }

        if (filtered_count > 0 and selected >= filtered_count) selected = filtered_count - 1;
        renderCommandPaletteOverlay(data, filtered_indices[0..filtered_count], selected, filter_buf[0..filter_len], bottom_margin_rows);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearCommandPaletteOverlay(data.items.len, bottom_margin_rows);
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (filtered_count == 0) 0 else if (selected == 0) filtered_count - 1 else selected - 1,
            .down, .next => selected = if (filtered_count == 0) 0 else (selected + 1) % filtered_count,
            .select => {
                clearCommandPaletteOverlay(data.items.len, bottom_margin_rows);
                if (filtered_count == 0) return null;
                return filtered_indices[selected];
            },
            .cancel => {
                clearCommandPaletteOverlay(data.items.len, bottom_margin_rows);
                return null;
            },
            .backspace => {
                if (filter_len > 0) {
                    filter_len -= 1;
                    selected = 0;
                }
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                    selected = 0;
                }
            },
            .tab, .shift_tab, .toggle, .none => {},
        }
    }
}

fn renderCommandPaletteOverlay(
    data: CommandPaletteData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    bottom_margin_rows: usize,
) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;

    const visible = @min(filtered.len, @as(usize, 8));
    const overlay_rows = commandPaletteOverlayRows(data.items.len);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var box_w: usize = if (cols < 72) cols else if (cols < 108) cols else 108;
    if (box_w < 8) box_w = 8;
    const inner = box_w - 2;

    var start: usize = 0;
    if (filtered.len > visible) {
        const half = visible / 2;
        if (selected > half) start = selected - half;
        if (start + visible > filtered.len) start = filtered.len - visible;
    }

    var seq: [24576]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");

    var clear_row: usize = 0;
    while (clear_row < overlay_rows) : (clear_row += 1) {
        appendCursorTo(&seq, &pos, top_row + clear_row);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }

    appendSimpleOverlayBorder(&seq, &pos, top_row, inner);

    var title_buf: [192]u8 = undefined;
    const title = if (filter.len == 0)
        std.fmt.bufPrint(&title_buf, " {s}", .{data.title}) catch data.title
    else
        std.fmt.bufPrint(&title_buf, " {s}  •  filter: {s}", .{ data.title, filter }) catch data.title;
    appendSimpleOverlayLine(&seq, &pos, top_row + 1, inner, title);
    appendSimpleOverlayLine(&seq, &pos, top_row + 2, inner, " Type to filter  •  Enter open  •  Esc cancel");
    appendSimpleOverlayDivider(&seq, &pos, top_row + 3, inner);

    if (visible == 0) {
        appendSimpleOverlayLine(&seq, &pos, top_row + 4, inner, " No commands matched this filter");
    } else {
        var row: usize = 0;
        while (row < visible) : (row += 1) {
            const item = data.items[filtered[start + row]];
            const row_selected = start + row == selected;

            var line_buf: [512]u8 = undefined;
            const category = if (item.category.len > 0)
                std.fmt.bufPrint(&line_buf, " {s} [{s}] {s}", .{
                    if (row_selected) ">" else " ",
                    item.category,
                    item.title,
                }) catch item.title
            else
                std.fmt.bufPrint(&line_buf, " {s} {s}", .{
                    if (row_selected) ">" else " ",
                    item.title,
                }) catch item.title;
            appendSimpleOverlayLine(&seq, &pos, top_row + 4 + (row * 2), inner, category);

            var detail_buf: [512]u8 = undefined;
            const detail = if (item.shortcut.len > 0 and item.state.len > 0)
                std.fmt.bufPrint(&detail_buf, "   {s}  •  {s}  •  {s}", .{ item.detail, item.shortcut, item.state }) catch item.detail
            else if (item.shortcut.len > 0)
                std.fmt.bufPrint(&detail_buf, "   {s}  •  {s}", .{ item.detail, item.shortcut }) catch item.detail
            else if (item.state.len > 0)
                std.fmt.bufPrint(&detail_buf, "   {s}  •  {s}", .{ item.detail, item.state }) catch item.detail
            else
                std.fmt.bufPrint(&detail_buf, "   {s}", .{item.detail}) catch item.detail;
            appendSimpleOverlayLine(&seq, &pos, top_row + 5 + (row * 2), inner, detail);
        }
    }

    const footer_row = top_row + overlay_rows - 3;
    appendSimpleOverlayDivider(&seq, &pos, footer_row, inner);
    appendSimpleOverlayLine(&seq, &pos, footer_row + 1, inner, " Leader opens primary actions  •  Search / session / display controls live here");
    appendSimpleOverlayBottomBorder(&seq, &pos, footer_row + 2, inner);

    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn clearCommandPaletteOverlay(item_count: usize, bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const overlay_rows = commandPaletteOverlayRows(item_count);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var seq: [4096]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");
    var row: usize = 0;
    while (row < overlay_rows) : (row += 1) {
        appendCursorTo(&seq, &pos, top_row + row);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }
    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn runtimePanelOverlayRows(item_count: usize) usize {
    // `usize` for the reason given in `commandPaletteOverlayRows` (u3 here).
    const visible: usize = @min(if (item_count == 0) @as(usize, 1) else item_count, @as(usize, 6));
    return 7 + (visible * 2);
}

pub fn runRuntimePanelOverlayLoop(
    data: RuntimePanelData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?usize {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var filter_buf: [72]u8 = undefined;
    var filter_len: usize = 0;
    var selected = @min(data.initial_selection, data.items.len - 1);
    const contexts = [_]keybindings.BindingContext{.Select};

    while (true) {
        var filtered_indices: [64]usize = undefined;
        var filtered_count: usize = 0;
        for (data.items, 0..) |item, idx| {
            if (filter_len == 0 or
                containsFilter(item.title, filter_buf[0..filter_len]) or
                containsFilter(item.detail, filter_buf[0..filter_len]) or
                containsFilter(item.shortcut, filter_buf[0..filter_len]) or
                containsFilter(item.category, filter_buf[0..filter_len]) or
                containsFilter(item.state, filter_buf[0..filter_len]))
            {
                if (filtered_count < filtered_indices.len) {
                    filtered_indices[filtered_count] = idx;
                    filtered_count += 1;
                }
            }
        }

        if (filtered_count > 0 and selected >= filtered_count) selected = filtered_count - 1;
        renderRuntimePanelOverlay(data, filtered_indices[0..filtered_count], selected, filter_buf[0..filter_len], bottom_margin_rows);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearRuntimePanelOverlay(data.items.len, bottom_margin_rows);
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (filtered_count == 0) 0 else if (selected == 0) filtered_count - 1 else selected - 1,
            .down, .next => selected = if (filtered_count == 0) 0 else (selected + 1) % filtered_count,
            .select => {
                clearRuntimePanelOverlay(data.items.len, bottom_margin_rows);
                if (filtered_count == 0) return null;
                return filtered_indices[selected];
            },
            .cancel => {
                clearRuntimePanelOverlay(data.items.len, bottom_margin_rows);
                return null;
            },
            .backspace => {
                if (filter_len > 0) {
                    filter_len -= 1;
                    selected = 0;
                }
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                    selected = 0;
                }
            },
            .tab, .shift_tab, .toggle, .none => {},
        }
    }
}

fn renderRuntimePanelOverlay(
    data: RuntimePanelData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    bottom_margin_rows: usize,
) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;

    const visible = @min(filtered.len, @as(usize, 6));
    const overlay_rows = runtimePanelOverlayRows(data.items.len);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var box_w: usize = if (cols < 76) cols else if (cols < 112) cols else 112;
    if (box_w < 8) box_w = 8;
    const inner = box_w - 2;

    var start: usize = 0;
    if (filtered.len > visible) {
        const half = visible / 2;
        if (selected > half) start = selected - half;
        if (start + visible > filtered.len) start = filtered.len - visible;
    }

    var seq: [24576]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");

    var clear_row: usize = 0;
    while (clear_row < overlay_rows) : (clear_row += 1) {
        appendCursorTo(&seq, &pos, top_row + clear_row);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }

    appendSimpleOverlayBorder(&seq, &pos, top_row, inner);

    var title_buf: [192]u8 = undefined;
    const title = if (filter.len == 0)
        std.fmt.bufPrint(&title_buf, " {s}", .{data.title}) catch data.title
    else
        std.fmt.bufPrint(&title_buf, " {s}  •  filter: {s}", .{ data.title, filter }) catch data.title;
    appendSimpleOverlayLine(&seq, &pos, top_row + 1, inner, title);
    appendSimpleOverlayLine(&seq, &pos, top_row + 2, inner, " Enter open  •  Esc cancel  •  Tasks, model, approvals, and automation controls");
    appendSimpleOverlayDivider(&seq, &pos, top_row + 3, inner);

    if (visible == 0) {
        appendSimpleOverlayLine(&seq, &pos, top_row + 4, inner, " No runtime controls matched this filter");
    } else {
        var row: usize = 0;
        while (row < visible) : (row += 1) {
            const item = data.items[filtered[start + row]];
            const row_selected = start + row == selected;

            var title_line_buf: [512]u8 = undefined;
            const title_line = if (item.state.len > 0)
                std.fmt.bufPrint(
                    &title_line_buf,
                    " {s} [{s}] {s}  •  {s}",
                    .{ if (row_selected) ">" else " ", item.category, item.title, item.state },
                ) catch item.title
            else
                std.fmt.bufPrint(
                    &title_line_buf,
                    " {s} [{s}] {s}",
                    .{ if (row_selected) ">" else " ", item.category, item.title },
                ) catch item.title;
            appendSimpleOverlayLine(&seq, &pos, top_row + 4 + (row * 2), inner, title_line);

            var detail_line_buf: [512]u8 = undefined;
            const detail_line = if (item.shortcut.len > 0)
                std.fmt.bufPrint(&detail_line_buf, "   {s}  •  {s}", .{ item.detail, item.shortcut }) catch item.detail
            else
                std.fmt.bufPrint(&detail_line_buf, "   {s}", .{item.detail}) catch item.detail;
            appendSimpleOverlayLine(&seq, &pos, top_row + 5 + (row * 2), inner, detail_line);
        }
    }

    const footer_row = top_row + overlay_rows - 3;
    appendSimpleOverlayDivider(&seq, &pos, footer_row, inner);
    appendSimpleOverlayLine(&seq, &pos, footer_row + 1, inner, " Runtime panel  •  Enter open  •  Esc close  •  Type to filter");
    appendSimpleOverlayBottomBorder(&seq, &pos, footer_row + 2, inner);

    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn clearRuntimePanelOverlay(item_count: usize, bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const overlay_rows = runtimePanelOverlayRows(item_count);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var seq: [4096]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");
    var row: usize = 0;
    while (row < overlay_rows) : (row += 1) {
        appendCursorTo(&seq, &pos, top_row + row);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }
    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

pub fn runSessionSwitcherOverlayLoop(
    data: SessionSwitcherData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?usize {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var filter_buf: [72]u8 = undefined;
    var filter_len: usize = 0;
    var selected = @min(data.initial_selection, data.items.len - 1);
    const contexts = [_]keybindings.BindingContext{.Select};
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    while (true) {
        var filtered_indices: [96]usize = undefined;
        var filtered_count: usize = 0;
        const filter = filter_buf[0..filter_len];
        if (filter_len == 0) {
            // Empty filter: keep original order (newest-first as supplied).
            for (data.items, 0..) |_, idx| {
                if (filtered_count < filtered_indices.len) {
                    filtered_indices[filtered_count] = idx;
                    filtered_count += 1;
                }
            }
        } else {
            // Fuzzy-rank: best fuzzyScore across id/label/summary, with a
            // substring match as a low-score fallback so anything the old
            // containsFilter would have surfaced still appears. Then stable
            // insertion-sort by score descending (small N, fixed buffer).
            var scores: [96]i32 = undefined;
            for (data.items, 0..) |item, idx| {
                if (filtered_count >= filtered_indices.len) break;
                const score = bestSessionFuzzyScore(item, filter);
                if (score) |s| {
                    filtered_indices[filtered_count] = idx;
                    scores[filtered_count] = s;
                    filtered_count += 1;
                }
            }
            // Stable insertion sort: higher score first; ties keep input order.
            var i: usize = 1;
            while (i < filtered_count) : (i += 1) {
                const idx_v = filtered_indices[i];
                const score_v = scores[i];
                var j: usize = i;
                while (j > 0 and scores[j - 1] < score_v) : (j -= 1) {
                    filtered_indices[j] = filtered_indices[j - 1];
                    scores[j] = scores[j - 1];
                }
                filtered_indices[j] = idx_v;
                scores[j] = score_v;
            }
        }

        if (filtered_count > 0 and selected >= filtered_count) selected = filtered_count - 1;
        renderSessionSwitcherOverlay(data, filtered_indices[0..filtered_count], selected, filter_buf[0..filter_len], &surface);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            surface.clear();
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (filtered_count == 0) 0 else if (selected == 0) filtered_count - 1 else selected - 1,
            .down, .next => selected = if (filtered_count == 0) 0 else (selected + 1) % filtered_count,
            .select => {
                surface.clear();
                if (filtered_count == 0) return null;
                return filtered_indices[selected];
            },
            .cancel => {
                surface.clear();
                return null;
            },
            .backspace => {
                if (filter_len > 0) {
                    filter_len -= 1;
                    selected = 0;
                }
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                    selected = 0;
                }
            },
            .tab, .shift_tab, .toggle, .none => {},
        }
    }
}

/// sessions-storage-05: the picker's second line -- age, branch (when
/// known), message count and the id -- mirroring the reference's
/// always-present "age \xc2\xb7 branch \xc2\xb7 N messages" triple (edualc format.ts:203-231
/// formatLogMetadata: `[age, ...gitBranch?[gitBranch]:[], sizeOrCount,
/// ...].join(' \xc2\xb7 ')`), with the id last so `/resume <id>` can be typed
/// from it. Branch is omitted for a session that predates that sidecar
/// file; message count is always shown (0 for an empty session is itself
/// meaningful, not "unknown").
fn buildSessionSwitcherLineTwo(buf: []u8, item: SessionSwitcherItem) []const u8 {
    var pos: usize = 0;
    appendLiteral(buf, &pos, item.updated_summary);
    if (item.branch.len > 0) {
        appendLiteral(buf, &pos, repl_panel.HINT_SEP);
        appendLiteral(buf, &pos, item.branch);
    }
    var count_buf: [32]u8 = undefined;
    const count_text = std.fmt.bufPrint(&count_buf, "{d} message{s}", .{
        item.message_count,
        if (item.message_count == 1) @as([]const u8, "") else "s",
    }) catch "";
    appendLiteral(buf, &pos, repl_panel.HINT_SEP);
    appendLiteral(buf, &pos, count_text);
    appendLiteral(buf, &pos, repl_panel.HINT_SEP);
    appendLiteral(buf, &pos, item.id);
    return buf[0..pos];
}

const SESSION_SWITCHER_MAX_ITEMS: usize = 8;

fn renderSessionSwitcherOverlay(
    data: SessionSwitcherData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    surface: *repl_panel.Surface,
) void {
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildSessionSwitcherPanel(&panel, data, filtered, selected, filter, approvalRoom(surface.bottom_margin_rows));
    surface.paint(&panel);
}

/// /resume's picker in the brand dialog panel: the title, how many sessions
/// there are (or the filter typed so far), each session as an option with
/// a muted line under it (age, branch, messages, id), and the keys.
fn buildSessionSwitcherPanel(
    panel: *repl_panel.Panel,
    data: SessionSwitcherData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    room: usize,
) void {
    // The two rules, the title, the subject and the hint always show.
    var left = room -| 5;
    const blank_after_header = takeRows(&left, 1);
    const blank_before_hint = takeRows(&left, 1);
    // Two rows per session; one always shows.
    const visible = if (filtered.len == 0) 0 else @min(@min(filtered.len, SESSION_SWITCHER_MAX_ITEMS), @max(left / 2, 1));

    panel.rule(.accent);
    panel.title("Resume a session", .plain);
    var subject_buf: [160]u8 = undefined;
    const subject = if (filter.len == 0)
        std.fmt.bufPrint(&subject_buf, "{d} saved session{s}" ++ repl_panel.HINT_SEP ++ "type to filter", .{ data.items.len, if (data.items.len == 1) "" else "s" }) catch ""
    else
        std.fmt.bufPrint(&subject_buf, "filter: {s}" ++ repl_panel.HINT_SEP ++ "{d} of {d}", .{ filter, filtered.len, data.items.len }) catch "";
    panel.subject(subject);
    if (blank_after_header) panel.blank();

    if (visible == 0) {
        panel.line(2, "no saved session matches the filter", .muted);
    } else {
        const start = repl_panel.windowStart(filtered.len, selected, visible);
        var row: usize = 0;
        while (row < visible) : (row += 1) {
            const item = data.items[filtered[start + row]];
            const title_text = if (item.label.len > 0) item.label else item.id;
            var label_buf: [256]u8 = undefined;
            panel.option(.{
                .label = summarizePromptLine(title_text, &label_buf),
                .selected = start + row == selected,
                .description = if (item.is_current) "current" else "",
            });
            var line_two_buf: [512]u8 = undefined;
            panel.line(4, buildSessionSwitcherLineTwo(&line_two_buf, item), .muted);
        }
    }

    if (blank_before_hint) panel.blank();
    // "type to filter" is already the subject line's.
    panel.hint("enter to resume" ++ repl_panel.HINT_SEP ++ "esc to cancel");
    panel.rule(.accent_dim);
}

const ThemePickerEntry = struct {
    setting: ui_theme.ThemeSetting,
    label: []const u8,
    desc: []const u8,
};

const theme_picker_entries = [_]ThemePickerEntry{
    .{ .setting = .auto, .label = "Auto", .desc = "follow the terminal" },
    .{ .setting = .dark, .label = "Dark", .desc = "default" },
    .{ .setting = .light, .label = "Light", .desc = "bright" },
    .{ .setting = .dark_daltonized, .label = "Dark Daltonized", .desc = "colorblind-friendly" },
    .{ .setting = .light_daltonized, .label = "Light Daltonized", .desc = "colorblind-friendly" },
    .{ .setting = .dark_ansi, .label = "Dark ANSI", .desc = "16 colors" },
    .{ .setting = .light_ansi, .label = "Light ANSI", .desc = "16 colors" },
};

fn initialThemePickerSelection(data: ThemePickerData) usize {
    for (theme_picker_entries, 0..) |entry, idx| {
        if (entry.setting == data.current_setting) return idx;
    }
    return 1;
}

pub fn runThemePickerOverlayLoop(
    data: ThemePickerData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?ThemePickerResult {
    const fd = std.Io.File.stdin().handle;
    var selected = initialThemePickerSelection(data);
    var syntax_highlighting = data.syntax_highlighting;
    const contexts = [_]keybindings.BindingContext{ .ThemePicker, .Select };
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    while (true) {
        renderThemePickerOverlay(data, selected, syntax_highlighting, &surface);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            surface.clear();
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (selected == 0) theme_picker_entries.len - 1 else selected - 1,
            .down, .next => selected = (selected + 1) % theme_picker_entries.len,
            .toggle => syntax_highlighting = !syntax_highlighting,
            .select => {
                surface.clear();
                return .{
                    .setting = theme_picker_entries[selected].setting,
                    .syntax_highlighting = syntax_highlighting,
                };
            },
            .cancel => {
                surface.clear();
                return null;
            },
            .tab, .shift_tab, .backspace, .char, .none => {},
        }
    }
}

fn renderThemePickerOverlay(data: ThemePickerData, selected: usize, syntax_highlighting: bool, surface: *repl_panel.Surface) void {
    // The whole panel is painted in the theme under the pointer, so moving
    // through the list previews each one.
    const preview_theme = ui_theme.resolveSetting(theme_picker_entries[selected].setting);
    var style = repl_panel.activeStyle();
    style.theme = preview_theme;
    var panel = repl_panel.Panel.init(style, terminalCols());
    buildThemePickerPanel(&panel, data, selected, syntax_highlighting, approvalRoom(surface.bottom_margin_rows));
    surface.paint(&panel);
}

const figures = @import("../core/figures.zig");

/// Most rows the theme preview takes.
const THEME_PREVIEW_ROWS: usize = 5;

/// The theme picker: a mint rule, the "Theme" title, the current setting as
/// the subject, the seven themes as an option list (the one in use says
/// so), a few transcript rows painted in the theme under the pointer, the
/// keys, and the mint-dim rule. The title, the options and the rules always
/// show; the rest is fitted into `room`.
fn buildThemePickerPanel(
    panel: *repl_panel.Panel,
    data: ThemePickerData,
    selected: usize,
    syntax_highlighting: bool,
    room: usize,
) void {
    var left = room -| (3 + theme_picker_entries.len);
    const show_hint = takeRows(&left, 1);
    const show_subject = takeRows(&left, 1);
    const blank_before_hint = show_hint and takeRows(&left, 1);
    const blank_after_subject = show_subject and takeRows(&left, 1);
    // The preview rows are a fixed sample, at most 40 cells wide.
    const show_preview = panel.width >= 40 and takeRows(&left, THEME_PREVIEW_ROWS + 1);

    panel.rule(.accent);
    panel.title("Theme", .plain);
    if (show_subject) {
        var subject_buf: [128]u8 = undefined;
        const current_name = ui_theme.formatThemeSetting(data.current_setting);
        const subject = if (data.current_setting == .auto)
            std.fmt.bufPrint(&subject_buf, "current: auto ({s})" ++ repl_panel.HINT_SEP ++ "syntax highlighting {s}", .{
                ui_theme.formatThemeName(ui_theme.resolveSetting(data.current_setting)),
                if (syntax_highlighting) "on" else "off",
            }) catch current_name
        else
            std.fmt.bufPrint(&subject_buf, "current: {s}" ++ repl_panel.HINT_SEP ++ "syntax highlighting {s}", .{
                current_name,
                if (syntax_highlighting) "on" else "off",
            }) catch current_name;
        panel.subject(subject);
    }
    if (blank_after_subject) panel.blank();

    var label_cells: usize = 0;
    for (theme_picker_entries) |entry| label_cells = @max(label_cells, entry.label.len);
    // Name, then the muted description, no "current" tag: the subject row
    // above already names the current theme.
    for (theme_picker_entries, 0..) |entry, i| {
        panel.option(.{ .label = entry.label, .description = entry.desc, .label_cells = label_cells, .selected = i == selected });
    }

    if (show_preview) {
        panel.blank();
        appendThemePreview(panel, theme_picker_entries[selected].setting, syntax_highlighting);
    }
    if (blank_before_hint) panel.blank();
    if (show_hint) panel.hint("enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel" ++ repl_panel.HINT_SEP ++ "ctrl+t syntax highlighting");
    panel.rule(.accent_dim);
}

test "theme picker panel: title, current theme, seven options in order, preview, keys" {
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildThemePickerPanel(&panel, .{ .current_setting = .dark, .syntax_highlighting = true }, 2, true, 38);
    var buf: [4096]u8 = undefined;
    const rule = comptime_str.repeat(repl_panel.RULE, 80);
    try std.testing.expectEqualStrings(
        rule ++ "\n" ++
            "Theme\n" ++
            "current: dark" ++ repl_panel.HINT_SEP ++ "syntax highlighting on\n" ++
            "\n" ++
            "  Auto              follow the terminal\n" ++
            "  Dark              default\n" ++
            repl_panel.POINTER ++ " Light             bright\n" ++
            "  Dark Daltonized   colorblind-friendly\n" ++
            "  Light Daltonized  colorblind-friendly\n" ++
            "  Dark ANSI         16 colors\n" ++
            "  Light ANSI        16 colors\n" ++
            "\n" ++
            "  " ++ repl_panel.POINTER ++ " /theme light\n" ++
            "  " ++ figures.BLACK_CIRCLE ++ " Edit(src/main.zig)\n" ++
            "    " ++ figures.CONNECTOR ++ "  +1 \xe2\x88\x921\n" ++
            "       12 - return 41;\n" ++
            "       12 + return 42;\n" ++
            "\n" ++
            "enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel" ++ repl_panel.HINT_SEP ++ "ctrl+t syntax highlighting\n" ++
            rule ++ "\n",
        panelText(&buf, &panel),
    );

    // A short terminal keeps the title, the options and the rules.
    var short = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildThemePickerPanel(&short, .{ .current_setting = .dark, .syntax_highlighting = true }, 1, true, 10);
    try std.testing.expectEqual(@as(usize, 10), short.rowCount());
}

/// `THEME_PREVIEW_ROWS` rows of transcript in the panel's theme: the
/// prompt, a tool call, an edit's counts and changed lines, and a line of
/// code (keywords and numbers coloured only with syntax highlighting on).
fn appendThemePreview(panel: *repl_panel.Panel, setting: ui_theme.ThemeSetting, syntax_highlighting: bool) void {
    const st = panel.style;
    const reset = st.sgr(.reset);
    var buf: [512]u8 = undefined;

    // The user's message as the transcript paints it: the raised bar with a
    // muted prompt glyph, out to the panel's edge.
    const prompt_text = std.fmt.bufPrint(buf[256..], " /theme {s}", .{ui_theme.formatThemeSetting(setting)}) catch "";
    const bar_cells = 1 + prompt_text.len;
    const pad = (panel.width -| 2) -| bar_cells;
    var pad_buf: [256]u8 = @splat(' ');
    const prompt = std.fmt.bufPrint(buf[0..256], "  {s}{s}" ++ repl_panel.POINTER ++ "{s}{s}{s}{s}", .{
        st.sgr(.status_bg), st.sgr(.dim), if (st.styled()) "\x1b[22m" else "", prompt_text, if (st.colored()) pad_buf[0..@min(pad, pad_buf.len)] else "", reset,
    }) catch "";
    panel.painted(prompt);

    const call = std.fmt.bufPrint(&buf, "  {s}" ++ figures.BLACK_CIRCLE ++ "{s} {s}Edit{s}{s}(src/main.zig){s}", .{
        st.sgr(.brand_accent), reset, st.sgr(.bold), reset, st.sgr(.dim), reset,
    }) catch "";
    panel.painted(call);

    const counts = std.fmt.bufPrint(&buf, "  {s}  " ++ figures.CONNECTOR ++ "  {s}{s}+1{s} {s}\xe2\x88\x921{s}", .{
        st.sgr(.dim), reset, st.sgr(.added), reset, st.sgr(.removed), reset,
    }) catch "";
    panel.painted(counts);

    const removed = std.fmt.bufPrint(&buf, "  {s}     12{s} {s}- return 41;{s}", .{ st.sgr(.dim), reset, st.sgr(.removed), reset }) catch "";
    panel.painted(removed);

    // Only the keyword takes a syntax colour, as in the transcript: a number
    // in sand would borrow the colour that means a decision is needed.
    const code = if (syntax_highlighting)
        std.fmt.bufPrint(&buf, "  {s}     12{s} {s}+ {s}{s}return{s}{s} 42;{s}", .{
            st.sgr(.dim),          reset,
            st.sgr(.added),        reset,
            st.sgr(.code_keyword), reset,
            st.sgr(.added),        reset,
        }) catch ""
    else
        std.fmt.bufPrint(&buf, "  {s}     12{s} {s}+ return 42;{s}", .{ st.sgr(.dim), reset, st.sgr(.added), reset }) catch "";
    panel.painted(code);
}

pub fn runModelPickerOverlayLoop(
    data: ModelPickerData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?usize {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var filter_buf: [64]u8 = undefined;
    var filter_len: usize = 0;
    var selected: usize = initialModelPickerSelection(data);
    const contexts = [_]keybindings.BindingContext{ .ModelPicker, .Select };
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    while (true) {
        // Build filtered index list
        var filtered_indices: [256]usize = undefined;
        var filtered_count: usize = 0;
        for (data.items, 0..) |item, idx| {
            if (filter_len == 0 or containsFilter(item.id, filter_buf[0..filter_len])) {
                if (filtered_count < 256) {
                    filtered_indices[filtered_count] = idx;
                    filtered_count += 1;
                }
            }
        }

        // Clamp selection
        if (filtered_count > 0 and selected >= filtered_count) selected = filtered_count - 1;

        var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
        buildModelPickerPanel(&panel, data, filtered_indices[0..filtered_count], selected, filter_buf[0..filter_len]);
        surface.paint(&panel);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            surface.clear();
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (filtered_count == 0) 0 else if (selected == 0) filtered_count - 1 else selected - 1,
            .down, .next => selected = if (filtered_count == 0) 0 else (selected + 1) % filtered_count,
            .select => {
                surface.clear();
                if (filtered_count == 0) return null;
                return filtered_indices[selected]; // Return original index
            },
            .cancel => {
                surface.clear();
                return null;
            },
            .backspace => {
                if (filter_len > 0) {
                    filter_len -= 1;
                    selected = 0;
                }
            },
            .char => {
                if (filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                    selected = 0;
                }
            },
            .tab, .shift_tab, .toggle => {},
            .none => {},
        }
    }
}

/// Rank a session-switcher item against `filter`. Returns the best
/// fuzzyScore across id/label/summary, or a low fallback score for a
/// substring-only match (so anything the old containsFilter surfaced still
/// appears, just ranked below true fuzzy hits). Null when nothing matches.
fn bestSessionFuzzyScore(item: SessionSwitcherItem, filter: []const u8) ?i32 {
    var best: ?i32 = null;
    const fields = [_][]const u8{ item.label, item.id, item.updated_summary };
    for (fields) |f| {
        if (f.len == 0) continue;
        if (fuzzy.fuzzyScore(filter, f)) |s| {
            if (best == null or s > best.?) best = s;
        }
    }
    if (best) |s| return s;
    // Substring fallback: fuzzyScore failed but a literal substring matches.
    if (containsFilter(item.id, filter) or
        containsFilter(item.label, filter) or
        containsFilter(item.updated_summary, filter))
    {
        return 1;
    }
    return null;
}

fn containsFilter(haystack: []const u8, filter: []const u8) bool {
    if (filter.len == 0) return true;
    if (haystack.len < filter.len) return false;
    var i: usize = 0;
    while (i + filter.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + filter.len], filter)) return true;
    }
    return false;
}

/// Inverse-highlight the first case-insensitive occurrence of
/// `query` in `text`, writing into the overlay's shared buffer.
/// Delegates to core/format.zig writeHighlightedMatch for the SGR
/// wrapping so the semantics match other renderers, but uses the
/// existing append* helpers because repl_overlay.zig writes into a
/// fixed-size byte buffer rather than a std writer.
fn writeHighlightedMatchToBuf(buf: []u8, pos: *usize, text: []const u8, query: []const u8) void {
    // Reverse video is an attribute: none on a terminal that takes no styling.
    if (query.len == 0 or query.len > text.len or !repl_panel.activeStyle().styled()) {
        appendLiteral(buf, pos, text);
        return;
    }
    var match_start: ?usize = null;
    var i: usize = 0;
    while (i + query.len <= text.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(text[i .. i + query.len], query)) {
            match_start = i;
            break;
        }
    }
    if (match_start) |start| {
        if (start > 0) appendLiteral(buf, pos, text[0..start]);
        appendLiteral(buf, pos, "\x1b[7m");
        appendLiteral(buf, pos, text[start .. start + query.len]);
        appendLiteral(buf, pos, "\x1b[27m");
        const tail_start = start + query.len;
        if (tail_start < text.len) appendLiteral(buf, pos, text[tail_start..]);
    } else {
        appendLiteral(buf, pos, text);
    }
}

/// An escape for an overlay painted straight to the terminal (the
/// transcript viewer, quick open, global search, message actions): a theme
/// role in the session's active style, so the theme, NO_COLOR (attributes
/// only) and a dumb terminal (nothing) all apply.
fn ovl(comptime role: ui_theme.Role) []const u8 {
    return repl_panel.activeStyle().sgr(role);
}

/// Append every string of the tuple `parts`, in order.
fn appendParts(buf: []u8, pos: *usize, parts: anytype) void {
    inline for (parts) |part| appendLiteral(buf, pos, part);
}

/// Whether model `id` is `provider`'s: an id with no "provider/" prefix is
/// the active provider's own; "<provider>/name" is the named provider's.
fn modelBelongsTo(id: []const u8, provider: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, id, '/') orelse return true;
    return std.mem.eql(u8, id[0..slash], provider);
}

/// Models the picker lists at once; the list scrolls past it.
const MODEL_PICKER_VISIBLE: usize = 8;

/// The model picker panel: a title, the provider and the filter, one row
/// per model (the selected one behind the accent pointer, each with its
/// context window and the current model marked), the keys. The list keeps
/// its height while the filter narrows it, so the panel never jumps.
fn buildModelPickerPanel(panel: *repl_panel.Panel, data: ModelPickerData, filtered: []const usize, selected: usize, filter: []const u8) void {
    const list_rows = @max(@min(data.items.len, MODEL_PICKER_VISIBLE), 1);
    var start: usize = 0;
    if (filtered.len > list_rows) {
        const half = list_rows / 2;
        if (selected > half) start = selected - half;
        if (start + list_rows > filtered.len) start = filtered.len - list_rows;
    }

    panel.rule(.accent);
    panel.title("Select model", .plain);
    if (filter.len == 0) {
        // The provider names the list only when every model in it is that
        // provider's: a "local/..." entry is another provider's model.
        var own: usize = 0;
        for (data.items) |item| {
            if (modelBelongsTo(item.id, data.active_provider)) own += 1;
        }
        var subject_buf: [160]u8 = undefined;
        const models = if (data.items.len == 1) "model" else "models";
        const subject = if (own == data.items.len and data.active_provider.len > 0)
            std.fmt.bufPrint(&subject_buf, "{s}" ++ repl_panel.HINT_SEP ++ "{d} {s}" ++ repl_panel.HINT_SEP ++ "type to filter", .{ data.active_provider, data.items.len, models })
        else
            std.fmt.bufPrint(&subject_buf, "{d} {s}" ++ repl_panel.HINT_SEP ++ "type to filter", .{ data.items.len, models });
        panel.subject(subject catch data.active_provider);
    } else {
        // What the person typed, plain, after a muted label, with the cursor.
        var clean_buf: [128]u8 = undefined;
        const clean = sanitizeText(filter, &clean_buf);
        var row_buf: [512]u8 = undefined;
        var pos: usize = 0;
        appendLiteral(&row_buf, &pos, panel.style.sgr(.dim));
        appendLiteral(&row_buf, &pos, "filter ");
        appendLiteral(&row_buf, &pos, panel.style.sgr(.reset));
        appendLiteral(&row_buf, &pos, wcwidth.truncateToWidth(clean, panel.width -| 12));
        appendLiteral(&row_buf, &pos, panel.style.sgr(.brand_accent));
        appendLiteral(&row_buf, &pos, "\xe2\x96\x8c");
        appendLiteral(&row_buf, &pos, panel.style.sgr(.reset));
        var count_buf: [48]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buf, "  {d} of {d}", .{ filtered.len, data.items.len }) catch "";
        appendLiteral(&row_buf, &pos, panel.style.sgr(.dim));
        appendLiteral(&row_buf, &pos, count);
        appendLiteral(&row_buf, &pos, panel.style.sgr(.reset));
        panel.painted(row_buf[0..pos]);
    }
    panel.blank();

    var label_cells: usize = 0;
    for (filtered) |item_idx| label_cells = @max(label_cells, wcwidth.displayWidth(data.items[item_idx].id));
    label_cells = @min(label_cells, panel.width / 2);

    var row: usize = 0;
    while (row < list_rows) : (row += 1) {
        const filt_idx = start + row;
        if (filt_idx >= filtered.len) {
            if (row == 0) panel.line(2, "no model matches the filter", .muted) else panel.blank();
            continue;
        }
        const item = data.items[filtered[filt_idx]];
        var desc_buf: [64]u8 = undefined;
        const is_active = std.mem.eql(u8, item.id, data.active_model);
        const desc = std.fmt.bufPrint(&desc_buf, "{d}k context{s}", .{ item.ctx / 1000, if (is_active) repl_panel.HINT_SEP ++ "current" else "" }) catch "";
        panel.option(.{
            .label = item.id,
            .selected = filt_idx == selected,
            .description = desc,
            .label_cells = label_cells,
        });
    }

    panel.blank();
    panel.hint("\xe2\x86\x91\xe2\x86\x93 to choose" ++ repl_panel.HINT_SEP ++ "enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel");
    panel.rule(.accent_dim);
}

fn padToWidth(buf: []u8, pos: *usize, content_len: usize, inner: usize) void {
    const target = if (inner > 2) inner - 2 else 0;
    if (content_len < target) appendRepeatByte(buf, pos, " ", target - content_len);
}

fn appendRepeatStr(buf: []u8, pos: *usize, s: []const u8, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (pos.* + s.len <= buf.len) {
            @memcpy(buf[pos.* .. pos.* + s.len], s);
            pos.* += s.len;
        }
    }
}

// ── History search overlay ──

/// Rows the search paints, counted up from the status line: the status
/// line itself, the composer's two rules and its one search row, plus the
/// extra input rows a multi-line draft had (blanked while searching).
fn historySearchOverlayRows(composer_rows: usize) usize {
    return 3 + @max(composer_rows, 1) + HISTORY_MENU_MAX_ROWS;
}

pub fn runHistorySearchOverlayLoop(
    data: HistorySearchData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?usize {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var filter_buf: [96]u8 = undefined;
    var filter_len: usize = 0;
    var selected: usize = 0;
    const contexts = [_]keybindings.BindingContext{ .HistorySearch, .Select };

    while (true) {
        var filtered_indices: [256]usize = undefined;
        var filtered_count: usize = 0;
        for (data.items, 0..) |item, idx| {
            if (filter_len == 0 or containsFilter(item.prompt, filter_buf[0..filter_len])) {
                if (filtered_count < filtered_indices.len) {
                    filtered_indices[filtered_count] = idx;
                    filtered_count += 1;
                }
            }
        }

        if (filtered_count > 0 and selected >= filtered_count) selected = filtered_count - 1;

        renderHistorySearchOverlay(data, filtered_indices[0..filtered_count], selected, filter_buf[0..filter_len], bottom_margin_rows);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearHistorySearchOverlay(data, bottom_margin_rows);
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (filtered_count == 0) 0 else if (selected == 0) filtered_count - 1 else selected - 1,
            .down, .next => selected = if (filtered_count == 0) 0 else (selected + 1) % filtered_count,
            .select => {
                clearHistorySearchOverlay(data, bottom_margin_rows);
                if (filtered_count == 0) return null;
                return filtered_indices[selected];
            },
            .cancel => {
                clearHistorySearchOverlay(data, bottom_margin_rows);
                return null;
            },
            .backspace => {
                if (filter_len == 0) {
                    clearHistorySearchOverlay(data, bottom_margin_rows);
                    return null;
                }
                filter_len -= 1;
                selected = 0;
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                    selected = 0;
                }
            },
            .tab, .shift_tab, .toggle => {},
            .none => {},
        }
    }
}

/// Brand history search: a menu, like the slash and @ menus. The matching
/// prompts are rows above the composer -- `❯ prompt` in mint for the
/// selected one, `  prompt` for the rest, with what was typed in bold --
/// and the composer keeps its mint `❯`, showing what is typed. The status
/// line under it counts the matches and names the keys.
fn renderHistorySearchOverlay(data: HistorySearchData, filtered: []const usize, selected: usize, filter: []const u8, bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const cols = terminalCols();
    if (cols < 4 or rows < 4) return;
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    if (status_row < 4) return;
    const bottom_rule_row = status_row - 1;
    const search_row = status_row - 2;
    const top_rule_row = status_row - 3;

    const theme = data.theme;
    const reset = ui_theme.ansi(theme, .reset);
    const muted = ui_theme.ansi(theme, .dim);
    const bold = ui_theme.ansi(theme, .bold);
    const mint = ui_theme.ansi(theme, .brand_accent);
    const mint_bold = ui_theme.ansi(theme, .brand_accent_bold);
    const mint_dim = ui_theme.ansi(theme, .brand_accent_dim);

    var seq: [16384]u8 = undefined;
    var pos: usize = 0;

    // A multi-line draft's extra rows sit above the search row; blank them
    // so the composer reads as one rule, one row, one rule.
    var extra: usize = 1;
    while (extra < @max(data.composer_rows, 1)) : (extra += 1) {
        if (top_rule_row <= extra) break;
        appendCursorTo(&seq, &pos, top_rule_row - extra);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }

    // The menu. Its height is fixed for the whole search (the most rows it
    // can need), so a shorter list never leaves stale rows behind.
    const menu_rows = historySearchMenuRows(data.items.len, top_rule_row);
    const menu_top = top_rule_row - menu_rows;
    const shown = @min(filtered.len, menu_rows);
    const sel = if (filtered.len == 0) 0 else @min(selected, filtered.len - 1);
    var first: usize = 0;
    if (sel + 1 > shown) first = sel + 1 - shown;
    var r: usize = 0;
    while (r < menu_rows) : (r += 1) {
        appendCursorTo(&seq, &pos, menu_top + r);
        appendLiteral(&seq, &pos, "\x1b[2K");
        // Rows fill from the bottom up, next to the composer.
        const blank_rows = menu_rows - shown;
        if (r < blank_rows) continue;
        const idx = first + (r - blank_rows);
        if (idx >= filtered.len) continue;
        var preview_buf: [512]u8 = undefined;
        const preview = historySearchPreview(preview_buf[0..], data.items[filtered[idx]].prompt);
        const room = cols -| 2;
        if (idx == sel) {
            appendLiteral(&seq, &pos, mint);
            appendLiteral(&seq, &pos, "\xe2\x9d\xaf ");
            _ = writeHistorySearchMatch(&seq, &pos, preview, "", room, "", "");
            appendLiteral(&seq, &pos, reset);
        } else {
            appendLiteral(&seq, &pos, "  ");
            _ = writeHistorySearchMatch(&seq, &pos, preview, filter, room, bold, reset);
        }
    }

    appendCursorTo(&seq, &pos, top_rule_row);
    appendLiteral(&seq, &pos, "\x1b[2K");
    appendLiteral(&seq, &pos, mint);
    appendRepeatStr(&seq, &pos, "\xe2\x94\x80", cols);
    appendLiteral(&seq, &pos, reset);

    // The composer row: the mint prompt and what has been typed.
    appendCursorTo(&seq, &pos, search_row);
    appendLiteral(&seq, &pos, "\x1b[2K");
    appendLiteral(&seq, &pos, mint_bold);
    appendLiteral(&seq, &pos, "\xe2\x9d\xaf");
    appendLiteral(&seq, &pos, reset);
    appendLiteral(&seq, &pos, " ");
    const typed = historySearchClip(filter, cols -| 3);
    appendLiteral(&seq, &pos, typed);
    const cursor_col: usize = 3 + historySearchCells(typed);
    if (filter.len == 0) {
        const placeholder = "search earlier prompts";
        appendLiteral(&seq, &pos, muted);
        appendLiteral(&seq, &pos, historySearchClip(placeholder, cols -| 3));
        appendLiteral(&seq, &pos, reset);
    }

    appendCursorTo(&seq, &pos, bottom_rule_row);
    appendLiteral(&seq, &pos, "\x1b[2K");
    appendLiteral(&seq, &pos, mint_dim);
    appendRepeatStr(&seq, &pos, "\xe2\x94\x80", cols);
    appendLiteral(&seq, &pos, reset);

    // The status line: where in the matches the search is, and the keys.
    appendCursorTo(&seq, &pos, status_row);
    appendLiteral(&seq, &pos, "\x1b[2K");
    var count_buf: [48]u8 = undefined;
    const count = if (filtered.len == 0)
        "no match"
    else
        std.fmt.bufPrint(&count_buf, "{d} of {d}", .{ sel + 1, filtered.len }) catch "";
    const keys = if (filtered.len == 0)
        [_][]const u8{ "backspace to edit", "esc to cancel", "" }
    else
        [_][]const u8{ "ctrl+r older", "enter to use", "esc to cancel" };
    appendLiteral(&seq, &pos, muted);
    const count_shown = historySearchClip(count, cols);
    appendLiteral(&seq, &pos, count_shown);
    var used = historySearchCells(count_shown);
    // Each key hint goes on whole or not at all.
    for (keys) |piece| {
        if (piece.len == 0) continue;
        const sep = "  \xc2\xb7  ";
        if (used + 5 + historySearchCells(piece) > cols) break;
        appendLiteral(&seq, &pos, sep);
        appendLiteral(&seq, &pos, piece);
        used += 5 + historySearchCells(piece);
    }
    appendLiteral(&seq, &pos, reset);

    appendCursorTo(&seq, &pos, search_row);
    var col_buf: [16]u8 = undefined;
    appendLiteral(&seq, &pos, std.fmt.bufPrint(&col_buf, "\x1b[{d}G", .{@min(cursor_col, cols)}) catch "");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

/// The history menu's height: one row per earlier prompt, at most
/// `HISTORY_MENU_MAX_ROWS`, and never past the top of the screen.
const HISTORY_MENU_MAX_ROWS: usize = 5;
fn historySearchMenuRows(item_count: usize, top_rule_row: usize) usize {
    return @min(@min(item_count, HISTORY_MENU_MAX_ROWS), top_rule_row -| 1);
}

test "a picker's Escape hands back the key typed right after it" {
    // `esc` then `up`, fast: ESC ESC [ A in one burst. The first read is the
    // Escape; the up key is read whole after it, nothing typed into the draft.
    repl_input.clearPushBack();
    defer repl_input.clearPushBack();
    repl_input.pushBackBytes("\x1b\x1b[A");
    var chord_buf: [24]u8 = undefined;
    const first = try readPickerKey(-1, &chord_buf);
    try std.testing.expectEqual(PickerEvent.cancel, first.event);
    const second = try readPickerKey(-1, &chord_buf);
    try std.testing.expectEqual(PickerEvent.up, second.event);
    try std.testing.expectEqual(@as(usize, 0), repl_input.pendingPushBack().len);
}

test "history search menu: one row per prompt, at most five, never off screen" {
    try std.testing.expectEqual(@as(usize, 2), historySearchMenuRows(2, 30));
    try std.testing.expectEqual(@as(usize, 5), historySearchMenuRows(40, 30));
    try std.testing.expectEqual(@as(usize, 2), historySearchMenuRows(40, 3));
}

/// Cells `text` takes, one per codepoint (prompt previews are flattened to
/// one line, and the history search does not need wide-glyph accuracy to
/// stay inside the row: a cut always lands on a codepoint boundary).
fn historySearchCells(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// The longest prefix of `text` that fits in `max_cells`, cut on a
/// codepoint boundary.
fn historySearchClip(text: []const u8, max_cells: usize) []const u8 {
    var cells: usize = 0;
    var i: usize = 0;
    while (i < text.len and cells < max_cells) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > text.len) break;
        i += len;
        cells += 1;
    }
    return text[0..i];
}

/// Write the selected prompt into `max_cells`, the first case-insensitive
/// occurrence of `filter` in `accent`. A long prompt is windowed so the
/// match stays on screen, with an ellipsis where text was cut. Returns the
/// cells up to the end of the match (where the cursor goes), or all of
/// them when there is no filter.
fn writeHistorySearchMatch(seq: []u8, pos: *usize, preview: []const u8, filter: []const u8, max_cells: usize, accent: []const u8, reset: []const u8) usize {
    if (max_cells == 0) return 0;
    const ellipsis = "\xe2\x80\xa6";

    var match_start: ?usize = null;
    if (filter.len > 0 and filter.len <= preview.len) {
        var i: usize = 0;
        while (i + filter.len <= preview.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(preview[i .. i + filter.len], filter)) {
                match_start = i;
                break;
            }
        }
    }

    // Window start: keep a few cells of context before a match that would
    // otherwise fall past the right edge.
    var window_start: usize = 0;
    var cells_before = max_cells;
    if (match_start) |m| {
        const through_match = historySearchCells(preview[0 .. m + filter.len]);
        if (through_match + 1 > max_cells) {
            const context: usize = @min(8, max_cells / 4);
            var start = m;
            var back: usize = 0;
            while (start > 0 and back < context) {
                start -= 1;
                while (start > 0 and (preview[start] & 0xC0) == 0x80) start -= 1;
                back += 1;
            }
            window_start = start;
        }
    }
    if (window_start > 0) {
        appendLiteral(seq, pos, ellipsis);
        cells_before -|= 1;
    }
    const lead_cells: usize = if (window_start > 0) 1 else 0;

    const visible_all = preview[window_start..];
    const needs_tail_cut = historySearchCells(visible_all) > cells_before;
    const visible = if (needs_tail_cut) historySearchClip(visible_all, cells_before -| 1) else visible_all;

    var cursor_cells: usize = lead_cells + historySearchCells(visible);
    if (match_start) |m| {
        const rel = m - window_start;
        if (rel < visible.len) {
            const match_end = @min(rel + filter.len, visible.len);
            appendLiteral(seq, pos, visible[0..rel]);
            appendLiteral(seq, pos, accent);
            appendLiteral(seq, pos, visible[rel..match_end]);
            appendLiteral(seq, pos, reset);
            appendLiteral(seq, pos, visible[match_end..]);
            cursor_cells = lead_cells + historySearchCells(visible[0..match_end]);
        } else {
            appendLiteral(seq, pos, visible);
        }
    } else {
        appendLiteral(seq, pos, visible);
        if (filter.len == 0) cursor_cells = lead_cells;
    }
    if (needs_tail_cut) appendLiteral(seq, pos, ellipsis);
    return cursor_cells;
}

fn clearHistorySearchOverlay(data: HistorySearchData, bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;

    const overlay_rows = historySearchOverlayRows(data.composer_rows);
    const top_row = if (status_row >= overlay_rows) status_row - overlay_rows + 1 else 1;

    var seq: [2048]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");
    var row = top_row;
    while (row <= status_row) : (row += 1) {
        appendCursorTo(&seq, &pos, row);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }
    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn historySearchPreview(out: []u8, prompt: []const u8) []const u8 {
    var pos: usize = 0;
    var last_space = false;

    for (prompt) |ch| {
        switch (ch) {
            '\r' => {},
            '\n' => {
                const replacement = " \xe2\x8f\x8e ";
                if (pos + replacement.len > out.len) return std.mem.trim(u8, out[0..pos], " ");
                @memcpy(out[pos .. pos + replacement.len], replacement);
                pos += replacement.len;
                last_space = false;
            },
            '\t', ' ' => {
                if (!last_space and pos < out.len) {
                    out[pos] = ' ';
                    pos += 1;
                    last_space = true;
                }
            },
            else => {
                if (ch < 0x20 or ch == 0x7f) continue;
                if (pos >= out.len) return std.mem.trim(u8, out[0..pos], " ");
                out[pos] = ch;
                pos += 1;
                last_space = false;
            },
        }
    }

    return std.mem.trim(u8, out[0..pos], " ");
}

const MESSAGE_ACTIONS_LIST_ROWS: usize = 8;
const MESSAGE_ACTIONS_PREVIEW_ROWS: usize = 5;

fn messageActionKindLabel(kind: MessageActionsItemKind) []const u8 {
    return switch (kind) {
        .user => "You",
        .assistant => "Assistant",
        .section => "Section",
    };
}

fn primaryActionLabel(kind: MessageActionsItemKind) []const u8 {
    return switch (kind) {
        .user => "recall",
        .assistant, .section => "copy",
    };
}

fn summarizePromptLine(prompt: []const u8, out: []u8) []const u8 {
    var pos: usize = 0;
    var saw_content = false;
    var last_space = false;
    var i: usize = 0;
    while (i < prompt.len and pos < out.len) : (i += 1) {
        const ch = prompt[i];
        if (ch == '\n' or ch == '\r' or ch == '\t' or ch == ' ') {
            if (saw_content and !last_space and pos < out.len) {
                out[pos] = ' ';
                pos += 1;
                last_space = true;
            }
            continue;
        }
        if (ch < 0x20 or ch == 0x7f) continue;
        out[pos] = ch;
        pos += 1;
        saw_content = true;
        last_space = false;
    }

    while (pos > 0 and out[pos - 1] == ' ') pos -= 1;
    if (pos == 0) {
        const empty = "<empty prompt>";
        const len = @min(empty.len, out.len);
        @memcpy(out[0..len], empty[0..len]);
        pos = len;
    } else if (i < prompt.len and out.len >= 3 and pos >= 3) {
        out[pos - 3] = '.';
        out[pos - 2] = '.';
        out[pos - 1] = '.';
    }
    return out[0..pos];
}

pub fn runMessageSelectorOverlayLoop(
    data: MessageSelectorData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?usize {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var filter_buf: [96]u8 = undefined;
    var filter_len: usize = 0;
    var selected = @min(data.initial_selection, data.items.len - 1);
    const contexts = [_]keybindings.BindingContext{ .MessageSelector, .Select };
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };

    while (true) {
        var filtered_indices: [256]usize = undefined;
        var filtered_count: usize = 0;
        for (data.items, 0..) |item, idx| {
            if (filter_len == 0 or containsFilter(item.prompt, filter_buf[0..filter_len])) {
                if (filtered_count < filtered_indices.len) {
                    filtered_indices[filtered_count] = idx;
                    filtered_count += 1;
                }
            }
        }

        if (filtered_count > 0 and selected >= filtered_count) selected = filtered_count - 1;

        renderMessageSelectorOverlay(data, filtered_indices[0..filtered_count], selected, filter_buf[0..filter_len], &surface);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            surface.clear();
            return null;
        };

        if (bindings) |kb| {
            const lookup = kb.lookup(&contexts, key.chord);
            if (lookup.handled) {
                if (lookup.action) |action| {
                    switch (action) {
                        .message_selector_top => {
                            selected = 0;
                            continue;
                        },
                        .message_selector_bottom => {
                            selected = if (filtered_count == 0) 0 else filtered_count - 1;
                            continue;
                        },
                        else => {},
                    }
                } else {
                    continue;
                }
            }
        }

        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);
        switch (ev) {
            .up => selected = if (filtered_count == 0) 0 else if (selected == 0) filtered_count - 1 else selected - 1,
            .down, .next => selected = if (filtered_count == 0) 0 else (selected + 1) % filtered_count,
            .select => {
                surface.clear();
                if (filtered_count == 0) return null;
                return filtered_indices[selected];
            },
            .cancel => {
                surface.clear();
                return null;
            },
            .backspace => {
                if (filter_len > 0) {
                    filter_len -= 1;
                    selected = 0;
                }
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                    selected = 0;
                }
            },
            .tab, .shift_tab, .toggle, .none => {},
        }
    }
}

fn renderMessageSelectorOverlay(
    data: MessageSelectorData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    surface: *repl_panel.Surface,
) void {
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildMessageSelectorPanel(&panel, data, filtered, selected, filter, approvalRoom(surface.bottom_margin_rows));
    surface.paint(&panel);
}

const MESSAGE_SELECTOR_MAX_ITEMS: usize = 8;

/// /rewind's prompt picker in the brand dialog panel: the title, how many
/// earlier prompts there are (or the filter typed so far), the prompts as a
/// numbered list (the selected one carries the mint pointer), and the keys.
fn buildMessageSelectorPanel(
    panel: *repl_panel.Panel,
    data: MessageSelectorData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    room: usize,
) void {
    // The two rules, the title, the subject and the hint always show.
    var left = room -| 5;
    const blank_after_header = takeRows(&left, 1);
    const blank_before_hint = takeRows(&left, 1);
    const visible = if (filtered.len == 0) 0 else @min(@min(filtered.len, MESSAGE_SELECTOR_MAX_ITEMS), @max(left, 1));

    panel.rule(.accent);
    panel.title("Rewind the conversation", .plain);
    var subject_buf: [160]u8 = undefined;
    const subject = if (filter.len == 0)
        std.fmt.bufPrint(&subject_buf, "{d} earlier prompt{s}" ++ repl_panel.HINT_SEP ++ "type to filter", .{ data.items.len, if (data.items.len == 1) "" else "s" }) catch ""
    else
        std.fmt.bufPrint(&subject_buf, "filter: {s}" ++ repl_panel.HINT_SEP ++ "{d} of {d}", .{ filter, filtered.len, data.items.len }) catch "";
    panel.subject(subject);
    if (blank_after_header) panel.blank();

    if (visible == 0) {
        panel.line(2, "no earlier prompt matches the filter", .muted);
    } else {
        const start = repl_panel.windowStart(filtered.len, selected, visible);
        var row: usize = 0;
        while (row < visible) : (row += 1) {
            const item_idx = filtered[start + row];
            var summary_buf: [320]u8 = undefined;
            panel.option(.{
                .label = summarizePromptLine(data.items[item_idx].prompt, &summary_buf),
                .number = item_idx + 1,
                .selected = start + row == selected,
            });
        }
    }

    if (blank_before_hint) panel.blank();
    // "type to filter" is already the subject line's.
    panel.hint("enter to rewind" ++ repl_panel.HINT_SEP ++ "esc to cancel");
    panel.rule(.accent_dim);
}

fn messageActionsOverlayRows(item_count: usize) usize {
    const visible = @min(item_count, MESSAGE_ACTIONS_LIST_ROWS);
    return visible + MESSAGE_ACTIONS_PREVIEW_ROWS + 6;
}

fn previousUserMessageIndex(items: []const MessageActionsItem, start: usize) usize {
    if (items.len == 0) return 0;
    var offset: usize = 1;
    while (offset <= items.len) : (offset += 1) {
        const idx = (start + items.len - (offset % items.len)) % items.len;
        if (items[idx].kind == .user) return idx;
    }
    return start;
}

fn nextUserMessageIndex(items: []const MessageActionsItem, start: usize) usize {
    if (items.len == 0) return 0;
    var offset: usize = 1;
    while (offset <= items.len) : (offset += 1) {
        const idx = (start + offset) % items.len;
        if (items[idx].kind == .user) return idx;
    }
    return start;
}

pub fn runMessageActionsOverlayLoop(
    data: MessageActionsData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?MessageActionsResult {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var selected = @min(data.initial_selection, data.items.len - 1);
    const contexts = [_]keybindings.BindingContext{.MessageActions};
    defer clearMessageActionsOverlay(data.items.len, bottom_margin_rows);

    while (true) {
        renderMessageActionsOverlay(data, selected, bottom_margin_rows);

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch return null;
        const lookup = if (bindings) |kb| kb.lookup(&contexts, key.chord) else keybindings.RuntimeLookup{};

        if (lookup.handled) {
            const action = lookup.action orelse continue;
            switch (action) {
                .message_actions_prev => {
                    selected = if (selected == 0) data.items.len - 1 else selected - 1;
                    continue;
                },
                .message_actions_next => {
                    selected = (selected + 1) % data.items.len;
                    continue;
                },
                .message_actions_top => {
                    selected = 0;
                    continue;
                },
                .message_actions_bottom => {
                    selected = data.items.len - 1;
                    continue;
                },
                .message_actions_prev_user => {
                    selected = previousUserMessageIndex(data.items, selected);
                    continue;
                },
                .message_actions_next_user => {
                    selected = nextUserMessageIndex(data.items, selected);
                    continue;
                },
                .message_actions_cancel => return null,
                .message_actions_accept => return .{ .item_index = selected, .action = .primary },
                .message_actions_copy => return .{ .item_index = selected, .action = .copy },
                else => {},
            }
        }

        switch (key.event) {
            .up => selected = if (selected == 0) data.items.len - 1 else selected - 1,
            .down, .next => selected = (selected + 1) % data.items.len,
            .select => return .{ .item_index = selected, .action = .primary },
            .cancel => return null,
            .char => {
                if (key.char == 'c' or key.char == 'C') {
                    return .{ .item_index = selected, .action = .copy };
                }
                if (key.char == 'e' or key.char == 'E') {
                    return .{ .item_index = selected, .action = .primary };
                }
            },
            .tab, .shift_tab, .toggle, .backspace, .none => {},
        }
    }
}

/// After a rewind target is chosen, ask whether to ALSO roll the
/// working tree back (code restore) or rewind the conversation only.
/// Claude Code's /rewind restores "the code and/or conversation"; the
/// code half is destructive (reverts tracked files, drops untracked),
/// so the default is conversation-only and the user must press y/Y to
/// opt into code restore. Returns true only on an explicit yes; Enter,
/// Esc, n/N, Ctrl+C and EOF all mean "conversation only".
///
/// Raw mode is already active (this is reached from the fullscreen
/// rewind selector), so we read a single key with readOneByte. The question
/// is a brand dialog panel in place of the composer; it is a single-key
/// answer, so it lists the two keys rather than an option list the arrows
/// would seem to move through.
pub fn runRewindCodeRestoreConfirm(bottom_margin_rows: usize) !bool {
    var surface = repl_panel.Surface{ .bottom_margin_rows = bottom_margin_rows };
    var panel = repl_panel.Panel.init(repl_panel.activeStyle(), terminalCols());
    buildRewindCodeRestorePanel(&panel);
    surface.paint(&panel);
    defer surface.clear();

    const fd = std.Io.File.stdin().handle;
    const b = readOneByte(fd) catch return false;
    return b == 'y' or b == 'Y';
}

fn buildRewindCodeRestorePanel(panel: *repl_panel.Panel) void {
    const key_cells = "y".len;
    panel.rule(.accent);
    panel.title("Restore the code too?", .decision);
    panel.subject("the conversation goes back to before the prompt you picked");
    panel.blank();
    panel.keyValue("y", key_cells, "also revert the working tree to the last checkpoint");
    // What enter does is the selected row: keeping the code.
    panel.option(.{ .label = "n  keep the code as it is now", .selected = true });
    panel.blank();
    panel.hint("y to restore the code" ++ repl_panel.HINT_SEP ++ "n, enter or esc to keep it");
    panel.rule(.accent_dim);
}

fn renderMessageActionsOverlay(data: MessageActionsData, selected: usize, bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const overlay_rows = messageActionsOverlayRows(data.items.len);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;
    const inner = if (cols > 2) cols - 2 else 1;
    const visible = @min(data.items.len, MESSAGE_ACTIONS_LIST_ROWS);
    const preview_rows = MESSAGE_ACTIONS_PREVIEW_ROWS;

    var seq: [16384]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");

    appendCursorTo(&seq, &pos, top_row);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x95\xad" });
    appendRepeatStr(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x95\xae", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 1);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_header), "Message Actions", ovl(.reset) });
    padToWidth(&seq, &pos, "Message Actions".len, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    const selected_item = data.items[selected];
    appendCursorTo(&seq, &pos, top_row + 2);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_hint) });
    var action_buf: [160]u8 = undefined;
    const action_line = std.fmt.bufPrint(
        &action_buf,
        "\xe2\x86\x91\xe2\x86\x93 move  \xe2\x86\xb5 {s}  c copy  esc close",
        .{primaryActionLabel(selected_item.kind)},
    ) catch "message actions";
    appendLiteral(&seq, &pos, action_line);
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, action_line.len, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    var start: usize = 0;
    if (visible > 0) {
        const half = visible / 2;
        if (selected > half) start = selected - half;
        if (start + visible > data.items.len) start = data.items.len - visible;
    }

    var row_idx: usize = 0;
    while (row_idx < MESSAGE_ACTIONS_LIST_ROWS) : (row_idx += 1) {
        appendCursorTo(&seq, &pos, top_row + 3 + row_idx);
        appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.reset) });

        if (row_idx < visible) {
            const item_idx = start + row_idx;
            const item = data.items[item_idx];
            const is_selected = item_idx == selected;
            // The pointer marks the selected row with or without colour.
            const marker = if (is_selected) repl_panel.POINTER ++ " " else "  ";
            const marker_cells: usize = 2;
            if (is_selected) {
                appendParts(&seq, &pos, .{ ovl(.overlay_selection_bg), ovl(.overlay_selection_fg) });
            } else {
                appendLiteral(&seq, &pos, ovl(.reset));
            }
            appendLiteral(&seq, &pos, marker);
            appendLiteral(&seq, &pos, ovl(.reset));

            appendLiteral(&seq, &pos, ovl(.overlay_label));
            appendLiteral(&seq, &pos, messageActionKindLabel(item.kind));
            appendLiteral(&seq, &pos, ovl(.reset));
            appendLiteral(&seq, &pos, "  ");

            const preview = previewLineAt(item.content, 0);
            const preview_budget = if (inner > 18) inner - 18 else 0;
            const clipped_preview = if (preview.len > preview_budget) preview[0..preview_budget] else preview;
            appendLiteral(&seq, &pos, if (is_selected) ovl(.overlay_selection_fg) else ovl(.overlay_value));
            appendLiteral(&seq, &pos, clipped_preview);
            appendLiteral(&seq, &pos, ovl(.reset));

            const content_used = marker_cells + messageActionKindLabel(item.kind).len + 2 + clipped_preview.len;
            padToWidth(&seq, &pos, content_used, inner);
        } else {
            padToWidth(&seq, &pos, 0, inner);
        }

        appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }

    appendCursorTo(&seq, &pos, top_row + 3 + MESSAGE_ACTIONS_LIST_ROWS);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_header) });
    var preview_header_buf: [160]u8 = undefined;
    const preview_header = std.fmt.bufPrint(
        &preview_header_buf,
        "Preview \xe2\x80\xa2 {s}",
        .{selected_item.label},
    ) catch "Preview";
    appendLiteral(&seq, &pos, preview_header);
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, preview_header.len, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    row_idx = 0;
    while (row_idx < preview_rows) : (row_idx += 1) {
        appendCursorTo(&seq, &pos, top_row + 4 + MESSAGE_ACTIONS_LIST_ROWS + row_idx);
        appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_value) });
        const line = previewLineAt(selected_item.content, row_idx);
        const preview_budget = if (inner > 2) inner - 2 else 0;
        const clipped = if (line.len > preview_budget) line[0..preview_budget] else line;
        appendLiteral(&seq, &pos, clipped);
        appendLiteral(&seq, &pos, ovl(.reset));
        padToWidth(&seq, &pos, clipped.len, inner);
        appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }

    appendCursorTo(&seq, &pos, top_row + overlay_rows - 2);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_hint) });
    var footer_buf: [128]u8 = undefined;
    const footer = std.fmt.bufPrint(&footer_buf, "{d}/{d} messages", .{ selected + 1, data.items.len }) catch "messages";
    appendLiteral(&seq, &pos, footer);
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, footer.len, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + overlay_rows - 1);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x95\xb0" });
    appendRepeatStr(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x95\xaf", ovl(.reset) });

    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn clearMessageActionsOverlay(item_count: usize, bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const overlay_rows = messageActionsOverlayRows(item_count);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var seq: [2048]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");
    var i: usize = 0;
    while (i < overlay_rows) : (i += 1) {
        appendCursorTo(&seq, &pos, top_row + i);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }
    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

// ── Fuzzy-picker preview layout ──
//
// Shared side-vs-bottom decision for the file/preview pickers. The
// reference (FuzzyPicker) switches a preview pane from the bottom to
// the right side once the terminal is wide enough, and the threshold
// differs per picker: QuickOpen flips at 120 columns, GlobalSearch at
// 140, and History at 100. Extracted as a pure helper so the thresholds
// are unit-testable and live in exactly one place.

pub const PreviewKind = enum {
    quick_open,
    global_search,
    history,
};

/// Column threshold at or above which the given picker shows its
/// preview pane on the right (side layout) instead of the bottom.
pub fn previewSideThreshold(kind: PreviewKind) usize {
    return switch (kind) {
        .quick_open => 120,
        .global_search => 140,
        .history => 100,
    };
}

/// True when the picker should render the preview on the right (wide
/// side-by-side layout) for the given terminal column count.
pub fn previewOnRight(kind: PreviewKind, cols: usize) bool {
    return cols >= previewSideThreshold(kind);
}

/// Render-options used to syntax-highlight file-preview lines. Mirrors
/// repl_edit's render_options: color on, code highlighting on. No
/// `theme` field, so ui_theme defaults to .dark to match the overlay's
/// hardcoded ANSI constants.
const preview_render_options = .{
    .color_enabled = true,
    .highlight_code_blocks = true,
};

/// Map a file path to a markdown CodeLang by its extension. Uses an
/// exact-extension table rather than repl_markdown.parseCodeLang because
/// that helper is prefix-based for fence tags (e.g. "json" prefix-matches
/// "js" -> javascript), which is wrong for file extensions.
fn langFromPath(path: []const u8) repl_markdown.CodeLang {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return .plain;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    if (slash) |s| {
        if (dot < s) return .plain; // the dot is in a directory name
    }
    const ext = path[dot + 1 ..];
    const Pair = struct { ext: []const u8, lang: repl_markdown.CodeLang };
    const table = [_]Pair{
        .{ .ext = "zig", .lang = .zig },
        .{ .ext = "go", .lang = .go },
        .{ .ext = "ts", .lang = .typescript },
        .{ .ext = "tsx", .lang = .typescript },
        .{ .ext = "js", .lang = .javascript },
        .{ .ext = "jsx", .lang = .javascript },
        .{ .ext = "mjs", .lang = .javascript },
        .{ .ext = "cjs", .lang = .javascript },
        .{ .ext = "json", .lang = .json },
        .{ .ext = "sh", .lang = .bash },
        .{ .ext = "bash", .lang = .bash },
        .{ .ext = "zsh", .lang = .bash },
        .{ .ext = "py", .lang = .python },
        .{ .ext = "yaml", .lang = .yaml },
        .{ .ext = "yml", .lang = .yaml },
        .{ .ext = "toml", .lang = .toml },
    };
    for (table) |pair| {
        if (std.ascii.eqlIgnoreCase(ext, pair.ext)) return pair.lang;
    }
    return .plain;
}

/// Write a single preview line into the overlay byte buffer with syntax
/// highlighting for the detected language. Falls back to a plain copy if
/// highlighting overflows the scratch buffer. The text is already clipped
/// to the cell width by the caller.
fn appendHighlightedPreviewLine(
    buf: []u8,
    pos: *usize,
    line: []const u8,
    lang: repl_markdown.CodeLang,
) void {
    if (lang == .plain) {
        appendLiteral(buf, pos, line);
        return;
    }
    var hl_buf: [1024]u8 = undefined;
    var stream = std.Io.Writer.fixed(&hl_buf);
    repl_markdown.writeCodeLine(&stream, line, lang, preview_render_options) catch {
        appendLiteral(buf, pos, line);
        return;
    };
    appendLiteral(buf, pos, stream.buffered());
}

// ── Quick open overlay ──

const QUICK_OPEN_MATCH_LIMIT: usize = 64;
const QUICK_OPEN_WIDE_BODY_ROWS: usize = 8;
const QUICK_OPEN_NARROW_LIST_ROWS: usize = 5;
const QUICK_OPEN_NARROW_PREVIEW_ROWS: usize = 4;

fn quickOpenOverlayRows(cols: usize) usize {
    return if (previewOnRight(.quick_open, cols)) 15 else 18;
}

pub fn runQuickOpenOverlayLoop(
    data: QuickOpenData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?QuickOpenResult {
    if (data.items.len == 0) return null;

    const fd = std.Io.File.stdin().handle;
    var filter_buf: [96]u8 = undefined;
    var filter_len: usize = 0;
    var selected: usize = 0;

    var preview_item_index: ?usize = null;
    var preview_text: ?[]u8 = null;
    defer if (preview_text) |text| data.allocator.free(text);
    const contexts = [_]keybindings.BindingContext{.Select};

    while (true) {
        var filtered_indices: [QUICK_OPEN_MATCH_LIMIT]usize = undefined;
        var filtered_scores: [QUICK_OPEN_MATCH_LIMIT]usize = undefined;
        const match_summary = collectQuickOpenMatches(
            data,
            filter_buf[0..filter_len],
            &filtered_indices,
            &filtered_scores,
        );
        const filtered_count = match_summary.count;
        const filtered_total = match_summary.total;

        if (filtered_count == 0) {
            selected = 0;
            preview_item_index = null;
            if (preview_text) |text| {
                data.allocator.free(text);
                preview_text = null;
            }
        } else {
            if (selected >= filtered_count) selected = filtered_count - 1;
            const item_index = filtered_indices[selected];
            const preview_lines = if (previewOnRight(.quick_open, terminalCols()))
                QUICK_OPEN_WIDE_BODY_ROWS - 1
            else
                QUICK_OPEN_NARROW_PREVIEW_ROWS;
            if (preview_item_index == null or preview_item_index.? != item_index) {
                if (preview_text) |text| {
                    data.allocator.free(text);
                    preview_text = null;
                }
                preview_text = repl_quick_open.loadPreview(
                    data.allocator,
                    data.workspace,
                    data.items[item_index].path,
                    preview_lines,
                ) catch try data.allocator.dupe(u8, "(preview unavailable)");
                preview_item_index = item_index;
            }
        }

        renderQuickOpenOverlay(
            data,
            filtered_indices[0..filtered_count],
            filtered_total,
            selected,
            filter_buf[0..filter_len],
            preview_text,
            bottom_margin_rows,
        );

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearQuickOpenOverlay(bottom_margin_rows);
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (filtered_count == 0) 0 else if (selected == 0) filtered_count - 1 else selected - 1,
            .down, .next => selected = if (filtered_count == 0) 0 else (selected + 1) % filtered_count,
            .select => {
                clearQuickOpenOverlay(bottom_margin_rows);
                if (filtered_count == 0) return null;
                return .{
                    .item_index = filtered_indices[selected],
                    .action = .open_in_editor,
                };
            },
            .tab => {
                clearQuickOpenOverlay(bottom_margin_rows);
                if (filtered_count == 0) return null;
                return .{
                    .item_index = filtered_indices[selected],
                    .action = .mention_path,
                };
            },
            .shift_tab => {
                clearQuickOpenOverlay(bottom_margin_rows);
                if (filtered_count == 0) return null;
                return .{
                    .item_index = filtered_indices[selected],
                    .action = .insert_path,
                };
            },
            .cancel => {
                clearQuickOpenOverlay(bottom_margin_rows);
                return null;
            },
            .backspace => {
                if (filter_len == 0) {
                    clearQuickOpenOverlay(bottom_margin_rows);
                    return null;
                }
                filter_len -= 1;
                selected = 0;
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                    selected = 0;
                }
            },
            .toggle, .none => {},
        }
    }
}

const QuickOpenMatchSummary = struct {
    count: usize,
    total: usize,
};

fn collectQuickOpenMatches(
    data: QuickOpenData,
    query: []const u8,
    indices_out: *[QUICK_OPEN_MATCH_LIMIT]usize,
    scores_out: *[QUICK_OPEN_MATCH_LIMIT]usize,
) QuickOpenMatchSummary {
    if (query.len == 0) return .{ .count = 0, .total = 0 };

    var count: usize = 0;
    var total: usize = 0;
    for (data.items, 0..) |item, idx| {
        const score = quickOpenScore(item.path, query) orelse continue;
        total += 1;
        insertQuickOpenMatch(indices_out, scores_out, &count, idx, score);
    }

    return .{
        .count = count,
        .total = total,
    };
}

fn insertQuickOpenMatch(
    indices_out: *[QUICK_OPEN_MATCH_LIMIT]usize,
    scores_out: *[QUICK_OPEN_MATCH_LIMIT]usize,
    count: *usize,
    item_index: usize,
    score: usize,
) void {
    var insert_at = count.*;
    if (insert_at >= QUICK_OPEN_MATCH_LIMIT and score >= scores_out[QUICK_OPEN_MATCH_LIMIT - 1]) return;

    if (insert_at >= QUICK_OPEN_MATCH_LIMIT) insert_at = QUICK_OPEN_MATCH_LIMIT - 1;
    while (insert_at > 0 and scores_out[insert_at - 1] > score) : (insert_at -= 1) {}

    if (count.* < QUICK_OPEN_MATCH_LIMIT) count.* += 1;
    var i = count.*;
    while (i > insert_at + 1) : (i -= 1) {
        indices_out[i - 1] = indices_out[i - 2];
        scores_out[i - 1] = scores_out[i - 2];
    }
    indices_out[insert_at] = item_index;
    scores_out[insert_at] = score;
}

fn quickOpenScore(path: []const u8, query: []const u8) ?usize {
    if (query.len == 0) return null;
    const basename = if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx|
        path[idx + 1 ..]
    else
        path;

    if (indexOfIgnoreCase(basename, query)) |idx| {
        return idx * 2 + (basename.len - query.len);
    }
    if (indexOfIgnoreCase(path, query)) |idx| {
        return 100 + idx * 2 + (path.len - query.len);
    }
    if (fuzzySubsequenceScore(basename, query)) |score| return 250 + score;
    if (fuzzySubsequenceScore(path, query)) |score| return 500 + score;
    return null;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn fuzzySubsequenceScore(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;

    var matched: usize = 0;
    var first_match: usize = 0;
    var last_match: usize = 0;
    var gap_penalty: usize = 0;

    for (haystack, 0..) |ch, idx| {
        if (std.ascii.toLower(ch) != std.ascii.toLower(needle[matched])) continue;
        if (matched == 0) {
            first_match = idx;
        } else if (idx > last_match + 1) {
            gap_penalty += (idx - last_match - 1) * 4;
        }
        last_match = idx;
        matched += 1;
        if (matched == needle.len) {
            const span = last_match - first_match + 1;
            return gap_penalty + span + first_match;
        }
    }

    return null;
}

fn renderQuickOpenOverlay(
    data: QuickOpenData,
    filtered: []const usize,
    filtered_total: usize,
    selected: usize,
    filter: []const u8,
    preview_text: ?[]const u8,
    bottom_margin_rows: usize,
) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const overlay_rows = quickOpenOverlayRows(cols);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;
    const wide = previewOnRight(.quick_open, cols);

    var box_w: usize = if (wide)
        @min(cols, @as(usize, 118))
    else if (cols < 64)
        cols
    else
        96;
    if (box_w < 4) box_w = 4;
    const inner = box_w - 2;

    var seq: [32768]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");

    appendCursorTo(&seq, &pos, top_row);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x8c" });
    appendRepeatStr(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x94\x90", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 1);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_header), "QUICK OPEN" });
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, 11, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 2);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_label), "scope: ", ovl(.overlay_value), "current workspace" });
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, 24, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 3);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_search), "search: " });
    if (filter.len > 0) {
        appendLiteral(&seq, &pos, ovl(.overlay_value));
        const available = if (inner > 12) inner - 12 else 0;
        const clipped_filter = if (filter.len > available) filter[0..available] else filter;
        appendLiteral(&seq, &pos, clipped_filter);
        appendParts(&seq, &pos, .{ ovl(.dim), "\xe2\x96\x8e" });
    } else {
        appendParts(&seq, &pos, .{ ovl(.overlay_hint), "type to search files..." });
    }
    appendLiteral(&seq, &pos, ovl(.reset));
    const search_content_len = 8 + if (filter.len > 0) filter.len + 1 else 23;
    padToWidth(&seq, &pos, search_content_len, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    if (wide) {
        renderQuickOpenWideBody(&seq, &pos, top_row, inner, data, filtered, selected, filter, preview_text);
    } else {
        renderQuickOpenNarrowBody(&seq, &pos, top_row, inner, data, filtered, selected, filter, preview_text);
    }

    const footer_row = if (wide) top_row + 13 else top_row + 16;
    appendCursorTo(&seq, &pos, footer_row);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_hint) });
    var count_buf: [128]u8 = undefined;
    const count_str = std.fmt.bufPrint(
        &count_buf,
        "{d}/{d} files  \xe2\x86\xb5 open  tab mention  shift+tab path  esc cancel",
        .{ filtered_total, data.items.len },
    ) catch "quick open";
    appendLiteral(&seq, &pos, count_str);
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, count_str.len, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, footer_row + 1);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x94" });
    appendRepeatStr(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x94\x98", ovl(.reset) });

    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn renderQuickOpenWideBody(
    seq: []u8,
    pos: *usize,
    top_row: usize,
    inner: usize,
    data: QuickOpenData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    preview_text: ?[]const u8,
) void {
    appendCursorTo(seq, pos, top_row + 4);
    appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x9c" });
    appendRepeatStr(seq, pos, "\xe2\x94\x80", inner);
    appendParts(seq, pos, .{ "\xe2\x94\xa4", ovl(.reset) });

    var left_w: usize = if (inner > 72) 36 else inner / 2;
    if (left_w < 24) left_w = 24;
    if (left_w + 9 > inner) left_w = inner / 2;
    const right_w = if (inner > left_w + 1) inner - left_w - 1 else 0;

    var start: usize = 0;
    if (filtered.len > QUICK_OPEN_WIDE_BODY_ROWS) {
        const half = QUICK_OPEN_WIDE_BODY_ROWS / 2;
        if (selected > half) start = selected - half;
        if (start + QUICK_OPEN_WIDE_BODY_ROWS > filtered.len) start = filtered.len - QUICK_OPEN_WIDE_BODY_ROWS;
    }

    var row_idx: usize = 0;
    while (row_idx < QUICK_OPEN_WIDE_BODY_ROWS) : (row_idx += 1) {
        appendCursorTo(seq, pos, top_row + 5 + row_idx);
        appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82" });

        const match_idx = start + row_idx;
        const left_used = appendQuickOpenListCell(seq, pos, left_w, data, filtered, selected, match_idx, filter);
        padCellToWidth(seq, pos, left_used, left_w);

        appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
        const right_used = appendQuickOpenPreviewWideCell(seq, pos, right_w, data, filtered, selected, row_idx, filter, preview_text);
        padCellToWidth(seq, pos, right_used, right_w);
        appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }
}

fn renderQuickOpenNarrowBody(
    seq: []u8,
    pos: *usize,
    top_row: usize,
    inner: usize,
    data: QuickOpenData,
    filtered: []const usize,
    selected: usize,
    filter: []const u8,
    preview_text: ?[]const u8,
) void {
    appendCursorTo(seq, pos, top_row + 4);
    appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x9c" });
    appendRepeatStr(seq, pos, "\xe2\x94\x80", inner);
    appendParts(seq, pos, .{ "\xe2\x94\xa4", ovl(.reset) });

    var start: usize = 0;
    if (filtered.len > QUICK_OPEN_NARROW_LIST_ROWS) {
        const half = QUICK_OPEN_NARROW_LIST_ROWS / 2;
        if (selected > half) start = selected - half;
        if (start + QUICK_OPEN_NARROW_LIST_ROWS > filtered.len) start = filtered.len - QUICK_OPEN_NARROW_LIST_ROWS;
    }

    var row_idx: usize = 0;
    while (row_idx < QUICK_OPEN_NARROW_LIST_ROWS) : (row_idx += 1) {
        appendCursorTo(seq, pos, top_row + 5 + row_idx);
        appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82" });
        const match_idx = start + row_idx;
        const used = appendQuickOpenListCell(seq, pos, inner, data, filtered, selected, match_idx, filter);
        padCellToWidth(seq, pos, used, inner);
        appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }

    appendCursorTo(seq, pos, top_row + 10);
    appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x9c" });
    appendRepeatStr(seq, pos, "\xe2\x94\x80", inner);
    appendParts(seq, pos, .{ "\xe2\x94\xa4", ovl(.reset) });

    appendCursorTo(seq, pos, top_row + 11);
    appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82" });
    const header_used = appendQuickOpenPreviewHeader(seq, pos, inner, data, filtered, selected);
    padCellToWidth(seq, pos, header_used, inner);
    appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    const narrow_lang = if (selected < filtered.len)
        langFromPath(data.items[filtered[selected]].path)
    else
        repl_markdown.CodeLang.plain;
    row_idx = 0;
    while (row_idx < QUICK_OPEN_NARROW_PREVIEW_ROWS) : (row_idx += 1) {
        appendCursorTo(seq, pos, top_row + 12 + row_idx);
        appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82" });
        const used = appendQuickOpenPreviewLineCell(seq, pos, inner, preview_text, row_idx, filter, narrow_lang);
        padCellToWidth(seq, pos, used, inner);
        appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }
}

fn appendQuickOpenListCell(
    seq: []u8,
    pos: *usize,
    width: usize,
    data: QuickOpenData,
    filtered: []const usize,
    selected: usize,
    row_idx: usize,
    filter: []const u8,
) usize {
    if (width == 0) return 0;

    const left_pad: usize = if (width > 0) 1 else 0;
    if (left_pad > 0) appendLiteral(seq, pos, " ");

    if (filter.len == 0 and row_idx == 0) {
        appendParts(seq, pos, .{ ovl(.overlay_hint), "start typing to search", ovl(.reset) });
        return left_pad + 22;
    }

    if (row_idx >= filtered.len) {
        if (filtered.len == 0 and row_idx == 0) {
            appendParts(seq, pos, .{ ovl(.overlay_hint), "no matching files", ovl(.reset) });
            return left_pad + 17;
        }
        return left_pad;
    }

    const item = data.items[filtered[row_idx]];
    const is_selected = row_idx == selected;

    if (is_selected) {
        appendParts(seq, pos, .{ ovl(.overlay_selection_bg), ovl(.overlay_selection_fg), " \xe2\x96\xb6 " });
    } else {
        appendParts(seq, pos, .{ ovl(.reset), "   " });
    }

    var path_buf: [256]u8 = undefined;
    const name_budget = if (width > 6) width - 6 else 0;
    const clipped = format.truncatePathMiddle(&path_buf, item.path, name_budget);
    if (!is_selected) appendLiteral(seq, pos, ovl(.overlay_value));
    if (filter.len > 0 and !is_selected) {
        writeHighlightedMatchToBuf(seq, pos, clipped, filter);
    } else {
        appendLiteral(seq, pos, clipped);
    }
    appendLiteral(seq, pos, ovl(.reset));
    return left_pad + 3 + clipped.len;
}

fn appendQuickOpenPreviewWideCell(
    seq: []u8,
    pos: *usize,
    width: usize,
    data: QuickOpenData,
    filtered: []const usize,
    selected: usize,
    row_idx: usize,
    filter: []const u8,
    preview_text: ?[]const u8,
) usize {
    if (width == 0) return 0;

    if (row_idx == 0) {
        return appendQuickOpenPreviewHeader(seq, pos, width, data, filtered, selected);
    }

    const lang = if (selected < filtered.len)
        langFromPath(data.items[filtered[selected]].path)
    else
        repl_markdown.CodeLang.plain;
    return appendQuickOpenPreviewLineCell(seq, pos, width, preview_text, row_idx - 1, filter, lang);
}

fn appendQuickOpenPreviewHeader(
    seq: []u8,
    pos: *usize,
    width: usize,
    data: QuickOpenData,
    filtered: []const usize,
    selected: usize,
) usize {
    if (width == 0) return 0;
    appendLiteral(seq, pos, " ");

    if (filtered.len == 0) {
        appendParts(seq, pos, .{ ovl(.overlay_hint), "preview", ovl(.reset) });
        return 8;
    }

    var path_buf: [256]u8 = undefined;
    const path = data.items[filtered[selected]].path;
    const clipped = format.truncatePathMiddle(&path_buf, path, if (width > 1) width - 1 else 0);
    appendLiteral(seq, pos, ovl(.overlay_label));
    appendLiteral(seq, pos, clipped);
    appendLiteral(seq, pos, ovl(.reset));
    return 1 + clipped.len;
}

fn appendQuickOpenPreviewLineCell(
    seq: []u8,
    pos: *usize,
    width: usize,
    preview_text: ?[]const u8,
    line_idx: usize,
    filter: []const u8,
    lang: repl_markdown.CodeLang,
) usize {
    if (width == 0) return 0;
    appendLiteral(seq, pos, " ");

    const text = preview_text orelse "";
    const line = previewLineAt(text, line_idx);
    if (line.len == 0) {
        if (line_idx == 0 and text.len == 0) {
            appendParts(seq, pos, .{ ovl(.overlay_hint), "type to search files...", ovl(.reset) });
            return 24;
        }
        return 1;
    }

    const budget = if (width > 1) width - 1 else 0;
    const clipped = if (line.len > budget) line[0..budget] else line;
    if (filter.len > 0) {
        appendLiteral(seq, pos, ovl(.overlay_value));
        writeHighlightedMatchToBuf(seq, pos, clipped, filter);
    } else {
        appendHighlightedPreviewLine(seq, pos, clipped, lang);
    }
    appendLiteral(seq, pos, ovl(.reset));
    return 1 + clipped.len;
}

// ── Global search overlay ──

const GLOBAL_SEARCH_WIDE_BODY_ROWS: usize = 8;
const GLOBAL_SEARCH_NARROW_LIST_ROWS: usize = 5;
const GLOBAL_SEARCH_NARROW_PREVIEW_ROWS: usize = 4;

fn globalSearchOverlayRows(cols: usize) usize {
    return if (previewOnRight(.global_search, cols)) 15 else 18;
}

fn emptyGlobalSearchResults(allocator: std.mem.Allocator) !repl_global_search.Results {
    return .{
        .allocator = allocator,
        .items = try allocator.alloc(repl_global_search.Match, 0),
        .truncated = false,
    };
}

pub fn runGlobalSearchOverlayLoop(
    data: GlobalSearchData,
    bottom_margin_rows: usize,
    bindings: ?*const keybindings.RuntimeKeybindings,
) !?GlobalSearchResult {
    const fd = std.Io.File.stdin().handle;
    var filter_buf: [96]u8 = undefined;
    var filter_len: usize = 0;
    var selected: usize = 0;

    var have_last_filter = false;
    var last_filter_buf: [96]u8 = undefined;
    var last_filter_len: usize = 0;

    var results = try emptyGlobalSearchResults(data.allocator);
    defer results.deinit();

    var search_error: ?[]u8 = null;
    defer if (search_error) |msg| data.allocator.free(msg);

    var preview_selected: ?usize = null;
    var preview_text: ?[]u8 = null;
    defer if (preview_text) |text| data.allocator.free(text);
    const contexts = [_]keybindings.BindingContext{.Select};

    while (true) {
        const query_changed = !have_last_filter or
            last_filter_len != filter_len or
            !std.mem.eql(u8, last_filter_buf[0..last_filter_len], filter_buf[0..filter_len]);

        if (query_changed) {
            results.deinit();
            results = try emptyGlobalSearchResults(data.allocator);

            if (search_error) |msg| {
                data.allocator.free(msg);
                search_error = null;
            }
            if (preview_text) |text| {
                data.allocator.free(text);
                preview_text = null;
            }
            preview_selected = null;
            selected = 0;

            if (filter_len > 0) {
                results = repl_global_search.search(
                    data.allocator,
                    data.workspace,
                    filter_buf[0..filter_len],
                    repl_global_search.MAX_TOTAL_MATCHES_DEFAULT,
                ) catch |err| blk: {
                    search_error = try std.fmt.allocPrint(data.allocator, "global search unavailable: {s}", .{@errorName(err)});
                    break :blk try emptyGlobalSearchResults(data.allocator);
                };
            }

            @memcpy(last_filter_buf[0..filter_len], filter_buf[0..filter_len]);
            last_filter_len = filter_len;
            have_last_filter = true;
        }

        if (results.items.len == 0) {
            selected = 0;
            preview_selected = null;
            if (preview_text) |text| {
                data.allocator.free(text);
                preview_text = null;
            }
        } else {
            if (selected >= results.items.len) selected = results.items.len - 1;
            if (preview_selected == null or preview_selected.? != selected) {
                if (preview_text) |text| {
                    data.allocator.free(text);
                    preview_text = null;
                }
                const item = results.items[selected];
                preview_text = repl_global_search.loadPreview(
                    data.allocator,
                    data.workspace,
                    item.path,
                    item.line,
                    repl_global_search.PREVIEW_CONTEXT_LINES,
                ) catch try data.allocator.dupe(u8, "(preview unavailable)");
                preview_selected = selected;
            }
        }

        renderGlobalSearchOverlay(
            results,
            selected,
            filter_buf[0..filter_len],
            search_error,
            preview_text,
            bottom_margin_rows,
        );

        var chord_buf: [24]u8 = undefined;
        const key = readPickerKey(fd, &chord_buf) catch {
            clearGlobalSearchOverlay(bottom_margin_rows);
            return null;
        };
        const ev = resolvePickerBinding(bindings, &contexts, key.chord, key.event);

        switch (ev) {
            .up => selected = if (results.items.len == 0) 0 else if (selected == 0) results.items.len - 1 else selected - 1,
            .down, .next => selected = if (results.items.len == 0) 0 else (selected + 1) % results.items.len,
            .select => {
                clearGlobalSearchOverlay(bottom_margin_rows);
                if (results.items.len == 0) return null;
                const item = results.items[selected];
                return .{
                    .path = try data.allocator.dupe(u8, item.path),
                    .line = item.line,
                    .action = .open_in_editor,
                };
            },
            .tab => {
                clearGlobalSearchOverlay(bottom_margin_rows);
                if (results.items.len == 0) return null;
                const item = results.items[selected];
                return .{
                    .path = try data.allocator.dupe(u8, item.path),
                    .line = item.line,
                    .action = .mention_reference,
                };
            },
            .shift_tab => {
                clearGlobalSearchOverlay(bottom_margin_rows);
                if (results.items.len == 0) return null;
                const item = results.items[selected];
                return .{
                    .path = try data.allocator.dupe(u8, item.path),
                    .line = item.line,
                    .action = .insert_reference,
                };
            },
            .cancel => {
                clearGlobalSearchOverlay(bottom_margin_rows);
                return null;
            },
            .backspace => {
                if (filter_len == 0) {
                    clearGlobalSearchOverlay(bottom_margin_rows);
                    return null;
                }
                filter_len -= 1;
            },
            .char => {
                if (key.char >= 0x20 and key.char < 0x7f and filter_len < filter_buf.len) {
                    filter_buf[filter_len] = key.char;
                    filter_len += 1;
                }
            },
            .toggle, .none => {},
        }
    }
}

fn renderGlobalSearchOverlay(
    results: repl_global_search.Results,
    selected: usize,
    filter: []const u8,
    search_error: ?[]const u8,
    preview_text: ?[]const u8,
    bottom_margin_rows: usize,
) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;
    const overlay_rows = globalSearchOverlayRows(cols);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;
    const wide = previewOnRight(.global_search, cols);

    var box_w: usize = if (wide)
        @min(cols, @as(usize, 118))
    else if (cols < 64)
        cols
    else
        96;
    if (box_w < 4) box_w = 4;
    const inner = box_w - 2;

    var seq: [32768]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");

    appendCursorTo(&seq, &pos, top_row);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x8c" });
    appendRepeatStr(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x94\x90", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 1);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_header), "GLOBAL SEARCH" });
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, 13, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 2);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_label), "scope: ", ovl(.overlay_value), "current workspace" });
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, 24, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, top_row + 3);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_search), "search: " });
    if (filter.len > 0) {
        appendLiteral(&seq, &pos, ovl(.overlay_value));
        const available = if (inner > 12) inner - 12 else 0;
        const clipped_filter = if (filter.len > available) filter[0..available] else filter;
        appendLiteral(&seq, &pos, clipped_filter);
        appendParts(&seq, &pos, .{ ovl(.dim), "\xe2\x96\x8e" });
    } else {
        appendParts(&seq, &pos, .{ ovl(.overlay_hint), "type to search the workspace..." });
    }
    appendLiteral(&seq, &pos, ovl(.reset));
    const search_content_len = 8 + if (filter.len > 0) filter.len + 1 else 29;
    padToWidth(&seq, &pos, search_content_len, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    if (wide) {
        renderGlobalSearchWideBody(&seq, &pos, top_row, inner, results, selected, filter, search_error, preview_text);
    } else {
        renderGlobalSearchNarrowBody(&seq, &pos, top_row, inner, results, selected, filter, search_error, preview_text);
    }

    const footer_row = if (wide) top_row + 13 else top_row + 16;
    appendCursorTo(&seq, &pos, footer_row);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.overlay_hint) });
    var count_buf: [160]u8 = undefined;
    const plus = if (results.truncated) "+" else "";
    const count_str = std.fmt.bufPrint(
        &count_buf,
        "{d}{s} matches  \xe2\x86\xb5 open  tab mention  shift+tab path:line  esc cancel",
        .{ results.items.len, plus },
    ) catch "global search";
    appendLiteral(&seq, &pos, count_str);
    appendLiteral(&seq, &pos, ovl(.reset));
    padToWidth(&seq, &pos, count_str.len, inner);
    appendParts(&seq, &pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    appendCursorTo(&seq, &pos, footer_row + 1);
    appendParts(&seq, &pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x94" });
    appendRepeatStr(&seq, &pos, "\xe2\x94\x80", inner);
    appendParts(&seq, &pos, .{ "\xe2\x94\x98", ovl(.reset) });

    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn renderGlobalSearchWideBody(
    seq: []u8,
    pos: *usize,
    top_row: usize,
    inner: usize,
    results: repl_global_search.Results,
    selected: usize,
    filter: []const u8,
    search_error: ?[]const u8,
    preview_text: ?[]const u8,
) void {
    appendCursorTo(seq, pos, top_row + 4);
    appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x9c" });
    appendRepeatStr(seq, pos, "\xe2\x94\x80", inner);
    appendParts(seq, pos, .{ "\xe2\x94\xa4", ovl(.reset) });

    var left_w: usize = if (inner > 72) 44 else inner / 2;
    if (left_w < 28) left_w = 28;
    if (left_w + 9 > inner) left_w = inner / 2;
    const right_w = if (inner > left_w + 1) inner - left_w - 1 else 0;

    var start: usize = 0;
    if (results.items.len > GLOBAL_SEARCH_WIDE_BODY_ROWS) {
        const half = GLOBAL_SEARCH_WIDE_BODY_ROWS / 2;
        if (selected > half) start = selected - half;
        if (start + GLOBAL_SEARCH_WIDE_BODY_ROWS > results.items.len) start = results.items.len - GLOBAL_SEARCH_WIDE_BODY_ROWS;
    }

    var row_idx: usize = 0;
    while (row_idx < GLOBAL_SEARCH_WIDE_BODY_ROWS) : (row_idx += 1) {
        appendCursorTo(seq, pos, top_row + 5 + row_idx);
        appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82" });

        const match_idx = start + row_idx;
        const left_used = appendGlobalSearchListCell(seq, pos, left_w, results, selected, match_idx, filter, search_error);
        padCellToWidth(seq, pos, left_used, left_w);

        appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
        const right_used = appendGlobalSearchPreviewWideCell(seq, pos, right_w, results, selected, row_idx, filter, preview_text);
        padCellToWidth(seq, pos, right_used, right_w);
        appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }
}

fn renderGlobalSearchNarrowBody(
    seq: []u8,
    pos: *usize,
    top_row: usize,
    inner: usize,
    results: repl_global_search.Results,
    selected: usize,
    filter: []const u8,
    search_error: ?[]const u8,
    preview_text: ?[]const u8,
) void {
    appendCursorTo(seq, pos, top_row + 4);
    appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x9c" });
    appendRepeatStr(seq, pos, "\xe2\x94\x80", inner);
    appendParts(seq, pos, .{ "\xe2\x94\xa4", ovl(.reset) });

    var start: usize = 0;
    if (results.items.len > GLOBAL_SEARCH_NARROW_LIST_ROWS) {
        const half = GLOBAL_SEARCH_NARROW_LIST_ROWS / 2;
        if (selected > half) start = selected - half;
        if (start + GLOBAL_SEARCH_NARROW_LIST_ROWS > results.items.len) start = results.items.len - GLOBAL_SEARCH_NARROW_LIST_ROWS;
    }

    var row_idx: usize = 0;
    while (row_idx < GLOBAL_SEARCH_NARROW_LIST_ROWS) : (row_idx += 1) {
        appendCursorTo(seq, pos, top_row + 5 + row_idx);
        appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82" });
        const match_idx = start + row_idx;
        const used = appendGlobalSearchListCell(seq, pos, inner, results, selected, match_idx, filter, search_error);
        padCellToWidth(seq, pos, used, inner);
        appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }

    appendCursorTo(seq, pos, top_row + 10);
    appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x9c" });
    appendRepeatStr(seq, pos, "\xe2\x94\x80", inner);
    appendParts(seq, pos, .{ "\xe2\x94\xa4", ovl(.reset) });

    appendCursorTo(seq, pos, top_row + 11);
    appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82" });
    const header_used = appendGlobalSearchPreviewHeader(seq, pos, inner, results, selected);
    padCellToWidth(seq, pos, header_used, inner);
    appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });

    const narrow_lang = if (selected < results.items.len)
        langFromPath(results.items[selected].path)
    else
        repl_markdown.CodeLang.plain;
    row_idx = 0;
    while (row_idx < GLOBAL_SEARCH_NARROW_PREVIEW_ROWS) : (row_idx += 1) {
        appendCursorTo(seq, pos, top_row + 12 + row_idx);
        appendParts(seq, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82" });
        const used = appendGlobalSearchPreviewLineCell(seq, pos, inner, preview_text, row_idx, filter, narrow_lang);
        padCellToWidth(seq, pos, used, inner);
        appendParts(seq, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
    }
}

fn appendGlobalSearchListCell(
    seq: []u8,
    pos: *usize,
    width: usize,
    results: repl_global_search.Results,
    selected: usize,
    row_idx: usize,
    filter: []const u8,
    search_error: ?[]const u8,
) usize {
    if (width == 0) return 0;

    const left_pad: usize = 1;
    appendLiteral(seq, pos, " ");

    if (filter.len == 0 and row_idx == 0) {
        appendParts(seq, pos, .{ ovl(.overlay_hint), "type to search the workspace", ovl(.reset) });
        return left_pad + 28;
    }

    if (row_idx >= results.items.len) {
        if (results.items.len == 0 and row_idx == 0) {
            if (search_error) |msg| {
                appendLiteral(seq, pos, ovl(.overlay_active));
                const budget = if (width > left_pad) width - left_pad else 0;
                const clipped = if (msg.len > budget) msg[0..budget] else msg;
                appendLiteral(seq, pos, clipped);
                appendLiteral(seq, pos, ovl(.reset));
                return left_pad + clipped.len;
            }
            appendParts(seq, pos, .{ ovl(.overlay_hint), "no matches", ovl(.reset) });
            return left_pad + 10;
        }
        return left_pad;
    }

    const item = results.items[row_idx];
    const is_selected = row_idx == selected;

    if (is_selected) {
        appendParts(seq, pos, .{ ovl(.overlay_selection_bg), ovl(.overlay_selection_fg), " \xe2\x96\xb6 " });
    } else {
        appendParts(seq, pos, .{ ovl(.reset), "   " });
    }

    var location_buf: [320]u8 = undefined;
    const location = std.fmt.bufPrint(&location_buf, "{s}:{d}", .{ item.path, item.line }) catch item.path;
    var path_buf: [256]u8 = undefined;
    const location_budget = if (width > 20) @max(@as(usize, 16), width / 2) else if (width > 8) width - 8 else 0;
    const clipped_location = format.truncatePathMiddle(&path_buf, location, location_budget);
    const snippet_budget = if (width > 7 + clipped_location.len) width - 7 - clipped_location.len else 0;
    const clipped_text = if (item.text.len > snippet_budget) item.text[0..snippet_budget] else item.text;

    if (is_selected) {
        appendLiteral(seq, pos, clipped_location);
        if (clipped_text.len > 0) {
            appendLiteral(seq, pos, "  ");
            appendLiteral(seq, pos, clipped_text);
        }
    } else {
        appendLiteral(seq, pos, ovl(.overlay_value));
        if (filter.len > 0) {
            writeHighlightedMatchToBuf(seq, pos, clipped_location, filter);
        } else {
            appendLiteral(seq, pos, clipped_location);
        }
        if (clipped_text.len > 0) {
            appendParts(seq, pos, .{ ovl(.reset), "  ", ovl(.overlay_context) });
            if (filter.len > 0) {
                writeHighlightedMatchToBuf(seq, pos, clipped_text, filter);
            } else {
                appendLiteral(seq, pos, clipped_text);
            }
        }
    }

    appendLiteral(seq, pos, ovl(.reset));
    return left_pad + 3 + clipped_location.len + if (clipped_text.len > 0) @as(usize, 2 + clipped_text.len) else 0;
}

fn appendGlobalSearchPreviewWideCell(
    seq: []u8,
    pos: *usize,
    width: usize,
    results: repl_global_search.Results,
    selected: usize,
    row_idx: usize,
    filter: []const u8,
    preview_text: ?[]const u8,
) usize {
    if (width == 0) return 0;
    if (row_idx == 0) return appendGlobalSearchPreviewHeader(seq, pos, width, results, selected);
    const lang = if (selected < results.items.len)
        langFromPath(results.items[selected].path)
    else
        repl_markdown.CodeLang.plain;
    return appendGlobalSearchPreviewLineCell(seq, pos, width, preview_text, row_idx - 1, filter, lang);
}

fn appendGlobalSearchPreviewHeader(
    seq: []u8,
    pos: *usize,
    width: usize,
    results: repl_global_search.Results,
    selected: usize,
) usize {
    if (width == 0) return 0;
    appendLiteral(seq, pos, " ");

    if (results.items.len == 0) {
        appendParts(seq, pos, .{ ovl(.overlay_hint), "preview", ovl(.reset) });
        return 8;
    }

    const item = results.items[selected];
    var location_buf: [320]u8 = undefined;
    const location = std.fmt.bufPrint(&location_buf, "{s}:{d}", .{ item.path, item.line }) catch item.path;
    var path_buf: [256]u8 = undefined;
    const clipped = format.truncatePathMiddle(&path_buf, location, if (width > 1) width - 1 else 0);
    appendLiteral(seq, pos, ovl(.overlay_label));
    appendLiteral(seq, pos, clipped);
    appendLiteral(seq, pos, ovl(.reset));
    return 1 + clipped.len;
}

fn appendGlobalSearchPreviewLineCell(
    seq: []u8,
    pos: *usize,
    width: usize,
    preview_text: ?[]const u8,
    line_idx: usize,
    filter: []const u8,
    lang: repl_markdown.CodeLang,
) usize {
    if (width == 0) return 0;
    appendLiteral(seq, pos, " ");

    const text = preview_text orelse "";
    const line = previewLineAt(text, line_idx);
    if (line.len == 0) {
        if (line_idx == 0 and text.len == 0) {
            appendParts(seq, pos, .{ ovl(.overlay_hint), "select a match to preview", ovl(.reset) });
            return 27;
        }
        return 1;
    }

    const budget = if (width > 1) width - 1 else 0;
    const clipped = if (line.len > budget) line[0..budget] else line;
    if (filter.len > 0) {
        appendLiteral(seq, pos, ovl(.overlay_value));
        writeHighlightedMatchToBuf(seq, pos, clipped, filter);
    } else {
        appendHighlightedPreviewLine(seq, pos, clipped, lang);
    }
    appendLiteral(seq, pos, ovl(.reset));
    return 1 + clipped.len;
}

fn clearGlobalSearchOverlay(bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;

    const overlay_rows = globalSearchOverlayRows(cols);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var seq: [4096]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");
    var i: usize = 0;
    while (i < overlay_rows) : (i += 1) {
        appendCursorTo(&seq, &pos, top_row + i);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }
    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}

fn previewLineAt(text: []const u8, wanted: usize) []const u8 {
    var current: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i == text.len or text[i] == '\n') {
            if (current == wanted) return std.mem.trimEnd(u8, text[start..i], "\r");
            current += 1;
            start = i + 1;
        }
    }
    return "";
}

fn padCellToWidth(buf: []u8, pos: *usize, content_len: usize, width: usize) void {
    if (content_len < width) appendRepeatByte(buf, pos, " ", width - content_len);
}

fn clearQuickOpenOverlay(bottom_margin_rows: usize) void {
    const rows = terminalRows();
    const cols = terminalCols();
    const margin = boundedBottomMarginRows(rows, bottom_margin_rows);
    const status_row = if (rows > margin) rows - margin else 1;

    const overlay_rows = quickOpenOverlayRows(cols);
    const bottom_row = if (status_row > 1) status_row - 1 else 1;
    const top_row = if (bottom_row >= overlay_rows) bottom_row - overlay_rows + 1 else 1;

    var seq: [4096]u8 = undefined;
    var pos: usize = 0;
    appendLiteral(&seq, &pos, "\x1b7");
    var i: usize = 0;
    while (i < overlay_rows) : (i += 1) {
        appendCursorTo(&seq, &pos, top_row + i);
        appendLiteral(&seq, &pos, "\x1b[2K");
    }
    appendLiteral(&seq, &pos, "\x1b8");
    _ = std.c.write(std.Io.File.stdout().handle, (seq[0..pos]).ptr, (seq[0..pos]).len);
}
fn appendSimpleOverlayBorder(buf: []u8, pos: *usize, row: usize, inner: usize) void {
    appendCursorTo(buf, pos, row);
    appendParts(buf, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x8c" });
    appendRepeatStr(buf, pos, "\xe2\x94\x80", inner);
    appendParts(buf, pos, .{ "\xe2\x94\x90", ovl(.reset) });
}

fn appendSimpleOverlayDivider(buf: []u8, pos: *usize, row: usize, inner: usize) void {
    appendCursorTo(buf, pos, row);
    appendParts(buf, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x9c" });
    appendRepeatStr(buf, pos, "\xe2\x94\x80", inner);
    appendParts(buf, pos, .{ "\xe2\x94\xa4", ovl(.reset) });
}

fn appendSimpleOverlayBottomBorder(buf: []u8, pos: *usize, row: usize, inner: usize) void {
    appendCursorTo(buf, pos, row);
    appendParts(buf, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x94" });
    appendRepeatStr(buf, pos, "\xe2\x94\x80", inner);
    appendParts(buf, pos, .{ "\xe2\x94\x98", ovl(.reset) });
}

fn appendSimpleOverlayLine(buf: []u8, pos: *usize, row: usize, inner: usize, content: []const u8) void {
    appendCursorTo(buf, pos, row);
    appendParts(buf, pos, .{ "\x1b[2K", ovl(.overlay_border), "\xe2\x94\x82 ", ovl(.reset) });

    const inner_content = if (inner > 2) inner - 2 else 0;
    const clipped = if (content.len > inner_content) content[0..inner_content] else content;
    appendLiteral(buf, pos, ovl(.overlay_value));
    appendLiteral(buf, pos, clipped);
    appendLiteral(buf, pos, ovl(.reset));
    if (inner_content > clipped.len) appendRepeatByte(buf, pos, " ", inner_content - clipped.len);

    appendParts(buf, pos, .{ ovl(.overlay_border), "\xe2\x94\x82", ovl(.reset) });
}

// ── Plan action helpers ──

pub fn parsePlanAction(text: []const u8) ?PlanAction {
    if (std.mem.eql(u8, text, "approve")) return .approve;
    if (std.mem.eql(u8, text, "discuss")) return .discuss;
    if (std.mem.eql(u8, text, "continue")) return .discuss;
    if (std.mem.eql(u8, text, "cancel")) return .cancel;
    return null;
}

// ── Tests ──

const testing = std.testing;
const test_helpers = @import("../core/test_helpers.zig");

// ── r4-help-01: /help overlay tab model ──

test "HelpOverlayTab.next cycles general -> commands -> custom -> general" {
    try testing.expectEqual(HelpOverlayTab.commands, HelpOverlayTab.general.next());
    try testing.expectEqual(HelpOverlayTab.custom, HelpOverlayTab.commands.next());
    try testing.expectEqual(HelpOverlayTab.general, HelpOverlayTab.custom.next());
}

test "HelpOverlayTab.prev is the exact inverse of next" {
    const tabs = [_]HelpOverlayTab{ .general, .commands, .custom };
    for (tabs) |tab| {
        try testing.expectEqual(tab, tab.next().prev());
        try testing.expectEqual(tab, tab.prev().next());
    }
}

test "HelpOverlayTab.label matches the reference's tab names" {
    try testing.expectEqualStrings("general", HelpOverlayTab.general.label());
    try testing.expectEqualStrings("commands", HelpOverlayTab.commands.label());
    try testing.expectEqualStrings("custom-commands", HelpOverlayTab.custom.label());
}

test "helpOverlayBodyRows fits the open tab in the room left by the frame" {
    var many: [50]repl_help.HelpOverlayLine = @splat(.{ .text = "x" });
    const few = [_]repl_help.HelpOverlayLine{ .{ .text = "a" }, .{ .text = "b" } };
    const data = HelpOverlayData{ .app_name = "zcode", .app_version = "1", .general_lines = &few, .command_lines = &many, .custom_lines = &few };
    // The open tab's lines, up to the room left by the frame: a short tab
    // gives a short panel, not a tall one padded with blank rows.
    try testing.expectEqual(@as(usize, 30), helpOverlayBodyRows(37, data, .commands, 80));
    try testing.expectEqual(@as(usize, 2), helpOverlayBodyRows(37, data, .general, 80));
    const small = HelpOverlayData{ .app_name = "zcode", .app_version = "1", .general_lines = &few, .command_lines = &few, .custom_lines = &few };
    try testing.expectEqual(@as(usize, 2), helpOverlayBodyRows(37, small, .commands, 80));
    try testing.expectEqual(@as(usize, 1), helpOverlayBodyRows(4, data, .commands, 80));
    // A line that wraps counts every row it takes.
    const long = [_]repl_help.HelpOverlayLine{ .{ .text = "one two three four five six seven eight nine ten" }, .{ .text = "b" } };
    const wrapping = HelpOverlayData{ .app_name = "zcode", .app_version = "1", .general_lines = &long, .command_lines = &few, .custom_lines = &few };
    try testing.expectEqual(@as(usize, 3), helpOverlayBodyRows(37, wrapping, .general, 30));
}

test "help panel: rules, title, unbracketed tabs, muted descriptions, keys" {
    const general = [_]repl_help.HelpOverlayLine{
        .{ .text = "Keyboard basics", .is_section = true },
        .{ .text = "  ctrl+r               search history" },
    };
    const commands = [_]repl_help.HelpOverlayLine{.{ .text = "/help                 Show this screen" }};
    const data = HelpOverlayData{ .app_name = "zcode", .app_version = "1.2.3", .general_lines = &general, .command_lines = &commands, .custom_lines = &commands };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 60);
    buildHelpPanel(&panel, data, .commands, 0, 2, false);
    var buf: [2048]u8 = undefined;
    const rule = comptime_str.repeat(repl_panel.RULE, 60);
    try testing.expectEqualStrings(
        rule ++ "\n" ++
            "zcode v1.2.3\n" ++
            // Without colour the open tab is the one behind the pointer.
            "  general " ++ repl_panel.POINTER ++ " commands   custom-commands\n" ++
            "\n" ++
            "  /help                 Show this screen\n" ++
            "\n" ++
            "\n" ++
            "tab to switch" ++ repl_panel.HINT_SEP ++ "esc to close\n" ++
            rule ++ "\n",
        panelText(&buf, &panel),
    );

    // With colour: the open tab in the accent, the others and the
    // descriptions muted, no brackets anywhere.
    var styled = repl_panel.Panel.init(.{}, 60);
    buildHelpPanel(&styled, data, .general, 0, 2, false);
    const tabs = styled.row(2);
    try testing.expect(std.mem.indexOf(u8, tabs, comptime ui_theme.ansi(.dark, .brand_accent) ++ "general") != null);
    try testing.expect(std.mem.indexOf(u8, tabs, "\x1b[2mcommands") != null);
    var plain_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("general   commands   custom-commands", repl_markdown.stripAnsiInto(&plain_buf, tabs));
    try testing.expect(std.mem.indexOf(u8, styled.row(5), "\x1b[2msearch history") != null);
    try testing.expect(std.mem.indexOf(u8, styled.row(4), "\x1b[1mKeyboard basics") != null);
}

test "help tab row fits a 40-column terminal with and without colour" {
    // The panel of a 40-column terminal is 39 cells wide; a wider row wraps
    // onto the next one and loses its tail.
    const narrow = repl_panel.Panel.init(.{}, 40).width;
    for ([_]repl_panel.Style{ .{}, .{ .color = false }, repl_panel.Style.plain }) |style| {
        for ([_]HelpOverlayTab{ .general, .commands, .custom }) |active| {
            var row_buf: [256]u8 = undefined;
            var plain_buf: [256]u8 = undefined;
            const plain = repl_markdown.stripAnsiInto(&plain_buf, helpOverlayTabRow(&row_buf, style, active));
            try testing.expect(wcwidth.displayWidth(plain) <= narrow);
        }
    }
    var row_buf: [256]u8 = undefined;
    var plain_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        repl_panel.POINTER ++ " general   commands   custom-commands",
        repl_markdown.stripAnsiInto(&plain_buf, helpOverlayTabRow(&row_buf, .{ .color = false }, .general)),
    );
}

test "help panel: on a narrow terminal a description wraps on its column instead of being cut" {
    const commands = [_]repl_help.HelpOverlayLine{
        .{ .text = "/compact     Clear conversation history but keep a summary in context" },
        .{ .text = "/help        Show this screen" },
    };
    const data = HelpOverlayData{ .app_name = "zcode", .app_version = "1", .general_lines = &commands, .command_lines = &commands, .custom_lines = &commands };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 50);
    const body = helpOverlayBodyRows(37, data, .commands, 50);
    try testing.expectEqual(@as(usize, 3), body);
    buildHelpPanel(&panel, data, .commands, 0, body, false);
    try testing.expectEqualStrings("  /compact     Clear conversation history but", panel.row(4));
    try testing.expectEqualStrings("               keep a summary in context", panel.row(5));
    var i: usize = 0;
    while (i < panel.rowCount()) : (i += 1) try testing.expect(std.mem.indexOf(u8, panel.row(i), repl_panel.ELLIPSIS) == null);
    // Scrolling counts rows: two lines that take three rows do not fit two.
    try testing.expectEqual(@as(usize, 1), helpOverlayMaxScroll(data, .commands, 50, 2));
    try testing.expectEqual(@as(usize, 0), helpOverlayMaxScroll(data, .commands, 50, 3));
}

test "applyModeCycles equals getNext applied N times" {
    // P3 (PRD #534): N Shift+Tab presses inside the approval overlay must land
    // on the same mode as getNext composed N times.
    // Normal cycle (bypass unavailable): default -> acceptEdits -> plan -> default
    try testing.expectEqual(permission_decision.Mode.default, applyModeCycles(.default, 0, false));
    try testing.expectEqual(permission_decision.Mode.acceptEdits, applyModeCycles(.default, 1, false));
    try testing.expectEqual(permission_decision.Mode.plan, applyModeCycles(.default, 2, false));
    try testing.expectEqual(permission_decision.Mode.default, applyModeCycles(.default, 3, false));
    try testing.expectEqual(permission_decision.Mode.acceptEdits, applyModeCycles(.default, 4, false));

    // With bypass available the cycle gains a step:
    // default -> acceptEdits -> plan -> bypassPermissions -> default
    try testing.expectEqual(permission_decision.Mode.bypassPermissions, applyModeCycles(.default, 3, true));
    try testing.expectEqual(permission_decision.Mode.default, applyModeCycles(.default, 4, true));

    // Cross-check against an explicit composition of getNext.
    var expected = permission_decision.Mode.acceptEdits;
    var i: usize = 0;
    while (i < 7) : (i += 1) {
        expected = permission_mode_cycle.getNext(expected, false);
    }
    try testing.expectEqual(expected, applyModeCycles(.acceptEdits, 7, false));
}

/// Every row of `panel`, escapes removed, one per line.
fn panelText(out: []u8, panel: *const repl_panel.Panel) []const u8 {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < panel.rowCount()) : (i += 1) {
        var row_buf: [1024]u8 = undefined;
        const row = repl_markdown.stripAnsiInto(&row_buf, panel.row(i));
        if (pos + row.len + 1 > out.len) break;
        @memcpy(out[pos..][0..row.len], row);
        pos += row.len;
        out[pos] = '\n';
        pos += 1;
    }
    return out[0..pos];
}

test "segment note names the commands no rule allows, never shell grammar" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("No rule allows mkdir or touch yet", segmentNote(&buf, "Bash(mkdir) Bash(touch)"));
    try testing.expectEqualStrings("No rule allows a, b or c yet", segmentNote(&buf, "Bash(a) Bash(b) Bash(c)"));
    try testing.expectEqualStrings("No rule allows every part of this command yet", segmentNote(&buf, "Bash(for) Bash(do) Bash(done)"));
    try testing.expectEqualStrings("No rule allows every part of this command yet", segmentNote(&buf, ""));
}

test "approval panel: rules, sand title, subject, command, numbered options, hint" {
    var view: ApprovalView = undefined;
    view.init(
        "one or more command segments require approval\nBash [MEDIUM]: Create a marker file -- mkdir -p out\nSuggested allow-rules: Bash(mkdir -p out)",
        .{ .tool_name = "Bash", .args = "command=mkdir -p out;description=Create a marker file" },
    );
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildApprovalPanel(&panel, &view, 2, .default, 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    const rule = comptime_str.repeat(repl_panel.RULE, 80);
    try testing.expectEqualStrings(
        rule ++ "\n" ++
            "Bash command\n" ++
            "Create a marker file\n" ++
            "\n" ++
            "  mkdir -p out\n" ++
            "No rule allows mkdir -p out yet\n" ++
            "\n" ++
            "Do you want to proceed?\n" ++
            "  1. Yes\n" ++
            "  2. Yes, and don't ask again for mkdir -p out commands in this project\n" ++
            repl_panel.POINTER ++ " 3. No, and tell zcode what to do differently\n" ++
            "\n" ++
            "enter to confirm" ++ repl_panel.HINT_SEP ++ "esc to cancel" ++ repl_panel.HINT_SEP ++ "shift+tab to change mode (now default)\n" ++
            rule ++ "\n",
        text,
    );
}

test "approval panel in colour: sand title, mint pointer and rules, no rail or bracket tag" {
    var view: ApprovalView = undefined;
    view.init("Bash [MEDIUM]: ls", null);
    var panel = repl_panel.Panel.init(.{}, 80);
    buildApprovalPanel(&panel, &view, 0, .default, 30);
    const first = panel.row(0);
    const last = panel.row(panel.rowCount() - 1);
    try testing.expect(std.mem.startsWith(u8, first, ui_theme.ansi(.dark, .brand_accent)));
    try testing.expect(std.mem.startsWith(u8, last, ui_theme.ansi(.dark, .brand_accent_dim)));
    try testing.expect(std.mem.indexOf(u8, panel.row(1), ui_theme.ansi(.dark, .warning)) != null);
    var i: usize = 0;
    var saw_pointer = false;
    while (i < panel.rowCount()) : (i += 1) {
        const row = panel.row(i);
        try testing.expect(std.mem.indexOf(u8, row, "\xe2\x94\x83") == null);
        try testing.expect(std.mem.indexOf(u8, row, "[Default]") == null);
        if (std.mem.indexOf(u8, row, comptime ui_theme.ansi(.dark, .brand_accent) ++ repl_panel.POINTER) != null) saw_pointer = true;
    }
    try testing.expect(saw_pointer);
}

test "approval panel keeps the title, all three options and both rules when room is tight" {
    var view: ApprovalView = undefined;
    view.init("Bash [MEDIUM]: Create a marker file -- mkdir -p out", null);
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildApprovalPanel(&panel, &view, 2, null, 6);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    try testing.expectEqual(@as(usize, 6), panel.rowCount());
    try testing.expect(std.mem.indexOf(u8, text, "Bash command") != null);
    try testing.expect(std.mem.indexOf(u8, text, "1. Yes") != null);
    try testing.expect(std.mem.indexOf(u8, text, "3. No") != null);
}

test "approval view falls back to the message when no call was stamped" {
    var view: ApprovalView = undefined;
    view.init("Bash [MEDIUM]: Remove the build directory -- rm -rf build\nNote: recursive force-remove permanently deletes files", null);
    try testing.expectEqualStrings("Remove the build directory", view.subject);
    try testing.expectEqualStrings("rm -rf build", view.command);
    try testing.expectEqual(ApprovalPreviewKind.command, view.preview);
    try testing.expectEqual(@as(usize, 1), view.lines.note_count);
    try testing.expectEqual(repl_panel.TextTone.warning, approvalNoteTone(view.lines.notes[0]));
}

test "approval view ignores a stamp for a different tool" {
    var view: ApprovalView = undefined;
    view.init("Bash [MEDIUM]: ls -la", .{ .tool_name = "Edit", .args = "file_path=/x;old_string=a;new_string=b" });
    try testing.expectEqualStrings("ls -la", view.command);
    try testing.expectEqualStrings("", view.subject);
}

test "approval view previews a Write as the numbered added lines the transcript will show, path relative to the workspace" {
    var view: ApprovalView = undefined;
    view.init("Write [MEDIUM]: write file", .{
        .tool_name = "Write",
        .args = "file_path=/work/notes.txt;content#29=line one\nline two\nline three\n;",
        .cwd = "/work",
    });
    try testing.expectEqualStrings("Create file", view.title);
    try testing.expectEqualStrings("notes.txt", view.subject);
    try testing.expectEqual(ApprovalPreviewKind.diff, view.preview);
    try testing.expectEqual(@as(usize, 3), view.diff_count);
    try testing.expectEqualStrings(repl_edit.RESULT_NEXT_PREFIX ++ "1 + line one", view.diff_rows[0]);
    try testing.expectEqualStrings(repl_edit.RESULT_NEXT_PREFIX ++ "3 + line three", view.diff_rows[2]);
}

test "approval view previews an Edit exactly as its transcript block will show it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "calc.py", .data = "def add(a, b):\n    return a + b\n\ndef sub(a, b):\n    return a - b\n" });
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);
    var args_buf: [512]u8 = undefined;
    const args = try std.fmt.bufPrint(&args_buf, "file_path={s}/calc.py;old_string#14=def sub(a, b):;new_string#19=def subtract(a, b):;", .{dir});
    var view: ApprovalView = undefined;
    view.init("Edit [MEDIUM]: edit file", .{ .tool_name = "Edit", .args = args, .cwd = dir });
    try testing.expectEqualStrings("calc.py", view.subject);
    // One number column, the context around the change read from the file
    // as it is before the edit, the removed line then the added one.
    try testing.expectEqual(@as(usize, 5), view.diff_count);
    try testing.expectEqualStrings(repl_edit.RESULT_NEXT_PREFIX ++ "2       return a + b", view.diff_rows[0]);
    try testing.expectEqualStrings(repl_edit.RESULT_NEXT_PREFIX ++ "4 - def sub(a, b):", view.diff_rows[2]);
    try testing.expectEqualStrings(repl_edit.RESULT_NEXT_PREFIX ++ "4 + def subtract(a, b):", view.diff_rows[3]);
    try testing.expectEqualStrings(repl_edit.RESULT_NEXT_PREFIX ++ "5       return a - b", view.diff_rows[4]);
}

test "approval view previews every hunk of a MultiEdit, not only its path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "calc.py", .data = "def add(a, b):\n    return a + b\n\ndef sub(a, b):\n    return a - b\n" });
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);
    const edits =
        \\[{"old_string":"def add(a, b):","new_string":"def plus(a, b):"},{"old_string":"def sub(a, b):","new_string":"def minus(a, b):"}]
    ;
    var args_buf: [1024]u8 = undefined;
    const args = try std.fmt.bufPrint(&args_buf, "file_path={s}/calc.py;edits#{d}={s};", .{ dir, edits.len, edits });
    var view: ApprovalView = undefined;
    view.init("MultiEdit [MEDIUM]: edit file", .{ .tool_name = "MultiEdit", .args = args, .cwd = dir });
    try testing.expectEqualStrings("Edit file", view.title);
    try testing.expectEqualStrings("calc.py", view.subject);
    try testing.expectEqual(ApprovalPreviewKind.diff, view.preview);
    var saw_first = false;
    var saw_second = false;
    for (view.diff_rows[0..view.diff_count]) |row| {
        if (std.mem.endsWith(u8, row, "1 + def plus(a, b):")) saw_first = true;
        if (std.mem.endsWith(u8, row, "4 + def minus(a, b):")) saw_second = true;
    }
    try testing.expect(saw_first);
    try testing.expect(saw_second);
}

test "approval view previews a MultiEdit far apart in a long file without showing unchanged lines as changed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var file_buf: [4096]u8 = undefined;
    var fw = std.Io.Writer.fixed(&file_buf);
    for (1..151) |i| try fw.print("line {d}\n", .{i});
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "long.txt", .data = fw.buffered() });
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);
    const edits =
        \\[{"old_string":"line 5\n","new_string":"LINE 5\n"},{"old_string":"line 140\n","new_string":"LINE 140\n"}]
    ;
    var args_buf: [1024]u8 = undefined;
    const args = try std.fmt.bufPrint(&args_buf, "file_path={s}/long.txt;edits#{d}={s};", .{ dir, edits.len, edits });
    var view: ApprovalView = undefined;
    view.init("MultiEdit [MEDIUM]: edit file", .{ .tool_name = "MultiEdit", .args = args, .cwd = dir });
    try testing.expectEqual(ApprovalPreviewKind.diff, view.preview);
    var saw_first = false;
    var saw_second = false;
    for (view.diff_rows[0..view.diff_count]) |row| {
        // Lines 6 to 139 are unchanged: none may read as removed or added.
        try testing.expect(std.mem.indexOf(u8, row, "- line 6") == null);
        try testing.expect(std.mem.indexOf(u8, row, "+ line 6") == null);
        if (std.mem.endsWith(u8, row, "5 + LINE 5")) saw_first = true;
        if (std.mem.endsWith(u8, row, "140 + LINE 140")) saw_second = true;
    }
    try testing.expect(saw_first);
    try testing.expect(saw_second);
}

test "approval view previews a NotebookEdit's cell change" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "nb.ipynb", .data =
        \\{"cells":[{"id":"aaa111","cell_type":"code","source":["x = 1\n","print(x)\n"]},{"id":"bbb222","cell_type":"code","source":"y = 2\n"}],"metadata":{},"nbformat":4,"nbformat_minor":5}
    });
    const dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);
    var args_buf: [1024]u8 = undefined;
    {
        const args = try std.fmt.bufPrint(&args_buf, "notebook_path={s}/nb.ipynb;cell_id=aaa111;new_source#14=x = 2\nprint(x);", .{dir});
        var view: ApprovalView = undefined;
        view.init("NotebookEdit [MEDIUM]: edit notebook", .{ .tool_name = "NotebookEdit", .args = args, .cwd = dir });
        try testing.expectEqualStrings("nb.ipynb", view.subject);
        try testing.expectEqual(ApprovalPreviewKind.diff, view.preview);
        var removed = false;
        var added = false;
        for (view.diff_rows[0..view.diff_count]) |row| {
            if (std.mem.endsWith(u8, row, "1 - x = 1")) removed = true;
            if (std.mem.endsWith(u8, row, "1 + x = 2")) added = true;
        }
        try testing.expect(removed);
        try testing.expect(added);
    }
    {
        // An inserted cell has no lines yet: everything is added.
        const args = try std.fmt.bufPrint(&args_buf, "notebook_path={s}/nb.ipynb;cell_id=bbb222;edit_mode=insert;cell_type=code;new_source#5=z = 3;", .{dir});
        var view: ApprovalView = undefined;
        view.init("NotebookEdit [MEDIUM]: edit notebook", .{ .tool_name = "NotebookEdit", .args = args, .cwd = dir });
        try testing.expectEqual(@as(usize, 1), view.diff_count);
        try testing.expect(std.mem.endsWith(u8, view.diff_rows[0], "1 + z = 3"));
    }
}

test "splitApprovalMessage separates the summary, the notes and the allow rule" {
    const lines = splitApprovalMessage("permission rule asks: r\nBash [HIGH]: rm -rf /tmp/x\nNote: careful\nSuggested allow-rules: Bash(rm:*)");
    try testing.expectEqualStrings("Bash", lines.tool_name);
    try testing.expectEqualStrings("rm -rf /tmp/x", lines.summary);
    try testing.expectEqual(@as(usize, 2), lines.note_count);
    try testing.expectEqualStrings("permission rule asks: r", lines.notes[0]);
    try testing.expectEqualStrings("Note: careful", lines.notes[1]);
    try testing.expectEqualStrings("Bash(rm:*)", lines.allow_rule);
}

test "dialogTitleForTool maps common tools to reference-style titles" {
    try testing.expectEqualStrings("Bash command", dialogTitleForTool("Bash"));
    try testing.expectEqualStrings("Edit file", dialogTitleForTool("Edit"));
    try testing.expectEqualStrings("Edit file", dialogTitleForTool("MultiEdit"));
    try testing.expectEqualStrings("Create file", dialogTitleForTool("Write"));
    try testing.expectEqualStrings("Read file", dialogTitleForTool("Read"));
    try testing.expectEqualStrings("Grep", dialogTitleForTool("Grep"));
    try testing.expectEqualStrings("Tool", dialogTitleForTool(""));
}

test "parseApprovalMessage extracts the tool name and flattens extra context lines" {
    var name_buf: [64]u8 = undefined;
    var body_buf: [256]u8 = undefined;
    const parts = parseApprovalMessage("Bash [MEDIUM]: run tests via npm test", &name_buf, &body_buf);
    try testing.expectEqualStrings("Bash", parts.tool_name);
    try testing.expectEqualStrings("run tests via npm test", parts.body);

    var name_buf2: [64]u8 = undefined;
    var body_buf2: [256]u8 = undefined;
    const parts2 = parseApprovalMessage(
        "permission rule asks before running tool: matched deny-adjacent rule\nBash [HIGH]: rm -rf /tmp/scratch\nSuggested allow-rules: Bash(rm:*)",
        &name_buf2,
        &body_buf2,
    );
    try testing.expectEqualStrings("Bash", parts2.tool_name);
    try testing.expect(std.mem.indexOf(u8, parts2.body, "matched deny-adjacent rule") != null);
    try testing.expect(std.mem.indexOf(u8, parts2.body, "rm -rf /tmp/scratch") != null);
    try testing.expect(std.mem.indexOf(u8, parts2.body, "Suggested allow-rules") != null);
    // repl-ux-03: the concrete allow-rule is also lifted out into its own
    // field so the "don't ask again" option can name it directly.
    try testing.expectEqualStrings("Bash(rm:*)", parts2.allow_rule);
}

// repl-ux-03: the approval body must carry the FULL command through
// end-to-end parsing -- not just up to the old 256-byte body_buf cap.
test "parseApprovalMessage does not re-truncate a long body back down to ~256 bytes" {
    const long_command = comptime_str.repeat("a", 400);
    var msg_buf: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&msg_buf, "Bash [MEDIUM]: {s}", .{long_command}) catch unreachable;

    var name_buf: [64]u8 = undefined;
    var body_buf: [2048]u8 = undefined;
    const parts = parseApprovalMessage(message, &name_buf, &body_buf);
    try testing.expectEqualStrings(long_command, parts.body);
}

// repl-ux-03: when a concrete allow-rule was derived upstream, the "don't
// ask again" label names it directly instead of the generic tool-scoped
// wording.
test "dontAskAgainLabel prefers a concrete rule over the generic tool-scoped label" {
    var buf: [200]u8 = undefined;
    try testing.expectEqualStrings(
        "Yes, and don't ask again for npm run commands in this project",
        dontAskAgainLabel(&buf, "Bash", "Bash(npm run)"),
    );

    var buf2: [200]u8 = undefined;
    try testing.expectEqualStrings(
        "Yes, and don't ask again for Bash this session",
        dontAskAgainLabel(&buf2, "Bash", ""),
    );
}

// A glob-free `Bash(x)` rule admits every command starting with `x`
// (`permission_rules.hasWordPrefix`), so the row never says "this command":
// `Bash(rm -rf build)` also lets `rm -rf build /` run unasked.
test "dontAskAgainLabel names every saved shell rule as the prefix grant it is" {
    var buf: [300]u8 = undefined;
    try testing.expectEqualStrings(
        "Yes, and don't ask again for sh ./benchtui-grant.sh commands in this project",
        dontAskAgainLabel(&buf, "Bash", "Bash(sh ./benchtui-grant.sh)"),
    );
    // A compound command saves a rule per segment, and the row names them
    // together instead of repeating the whole command.
    try testing.expectEqualStrings(
        "Yes, and don't ask again for mkdir -p out and touch out/marker.txt commands in this project",
        dontAskAgainLabel(&buf, "Bash", "Bash(mkdir -p out) Bash(touch out/marker.txt)"),
    );
    try testing.expectEqualStrings(
        "Yes, and don't ask again for git status, npm run and make commands in this project",
        dontAskAgainLabel(&buf, "Bash", "Bash(git status) Bash(npm run) Bash(make)"),
    );
    // The documented `x:*` spelling is the same grant.
    try testing.expectEqualStrings(
        "Yes, and don't ask again for rm commands in this project",
        dontAskAgainLabel(&buf, "Bash", "Bash(rm:*)"),
    );
    // Names that do not fit still say where the grant is saved, never
    // "this session" for a rule that outlives it.
    var small: [40]u8 = undefined;
    try testing.expectEqualStrings(
        "Yes, and don't ask again for these commands in this project",
        dontAskAgainLabel(&small, "Bash", "Bash(mkdir -p out) Bash(touch out/marker.txt)"),
    );
}

test "approval view names the rules a persisting answer saves, not the segment checker's suggestions" {
    {
        // No rule can be saved for this command (a `)` cannot sit inside a
        // `Bash(...)` rule), so the answer is the session-wide grant -- the
        // segment checker's "Suggested allow-rules:" line names rules
        // nothing writes.
        const args = "command=printf ')' > f && mkdir x";
        try testing.expect((try permission_grant_store.rulesFor(testing.allocator, "Bash", args)) == null);
        var view: ApprovalView = undefined;
        view.init(
            bash_segment_permission.REASON_PER_SEGMENT_ASK ++ "\nBash [MEDIUM]: printf ')' > f && mkdir x\nSuggested allow-rules: Bash(printf) Bash(mkdir)",
            .{ .tool_name = "Bash", .args = args },
        );
        try testing.expectEqualStrings("Yes, and don't ask again for Bash this session", view.dont_ask);
    }
    {
        // The rules `permission_grant_store.record` writes, named.
        const args = "command=mkdir -p out && touch out/marker.txt";
        const rules = (try permission_grant_store.rulesFor(testing.allocator, "Bash", args)).?;
        defer permission_grant_store.freeRules(testing.allocator, rules);
        try testing.expectEqual(@as(usize, 2), rules.len);
        var view: ApprovalView = undefined;
        view.init(
            bash_segment_permission.REASON_PER_SEGMENT_ASK ++ "\nBash [MEDIUM]: mkdir -p out && touch out/marker.txt\nSuggested allow-rules: Bash(mkdir) Bash(touch)",
            .{ .tool_name = "Bash", .args = args },
        );
        try testing.expectEqualStrings("Yes, and don't ask again for mkdir -p out and touch out/marker.txt commands in this project", view.dont_ask);
    }
}

test "approval panel wraps a long don't-ask-again label onto a second row" {
    var view: ApprovalView = undefined;
    view.init(
        "Bash [MEDIUM]: mkdir -p some/rather/long/output/directory && touch some/rather/long/output/directory/marker.txt",
        .{ .tool_name = "Bash", .args = "command=mkdir -p some/rather/long/output/directory && touch some/rather/long/output/directory/marker.txt" },
    );
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 100);
    buildApprovalPanel(&panel, &view, 0, null, 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    // Nothing of the rule is cut: its end is on the row under the option.
    try testing.expect(std.mem.indexOf(u8, text, "  2. Yes, and don't ask again for mkdir -p some/rather/long/output/directory and touch\n" ++
        "     some/rather/long/output/directory/marker.txt commands in this project\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, repl_panel.ELLIPSIS) == null);

    // A 50-column terminal takes a third row for two rules' names.
    var narrow_view: ApprovalView = undefined;
    narrow_view.init("Bash [MEDIUM]: mkdir -p out && touch out/marker.txt", .{ .tool_name = "Bash", .args = "command=mkdir -p out && touch out/marker.txt" });
    var narrow = repl_panel.Panel.init(repl_panel.Style.plain, 50);
    buildApprovalPanel(&narrow, &narrow_view, 2, null, 30);
    var narrow_buf: [4096]u8 = undefined;
    const narrow_text = panelText(&narrow_buf, &narrow);
    try testing.expect(std.mem.indexOf(u8, narrow_text, "  2. Yes, and don't ask again for mkdir -p out\n" ++
        "     and touch out/marker.txt commands in this\n" ++
        "     project\n") != null);
    try testing.expect(std.mem.indexOf(u8, narrow_text, repl_panel.ELLIPSIS) == null);
}

test "approval panel cuts the label rather than wrap it when the room has no row to spare" {
    var view: ApprovalView = undefined;
    view.init(
        "Bash [MEDIUM]: mkdir -p some/rather/long/output/directory && touch some/rather/long/output/directory/marker.txt",
        .{ .tool_name = "Bash", .args = "command=mkdir -p some/rather/long/output/directory && touch some/rather/long/output/directory/marker.txt" },
    );
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 100);
    buildApprovalPanel(&panel, &view, 0, null, 6);
    // The rows the dialog has, all of them: the top rule and the title are
    // not pushed off by the label's second row.
    try testing.expectEqual(@as(usize, 6), panel.rowCount());
    try testing.expectEqualStrings("Bash command", panel.row(1));
    try testing.expect(std.mem.endsWith(u8, panel.row(3), repl_panel.ELLIPSIS));
}

test "plan review panel lists approve, discuss and cancel in that order" {
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildPlanReviewPanel(&panel, "/plans/p.md", 1, 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    const approve = std.mem.indexOf(u8, text, "  Approve and execute").?;
    const discuss = std.mem.indexOf(u8, text, repl_panel.POINTER ++ " Continue discussion").?;
    const cancel = std.mem.indexOf(u8, text, "  Cancel").?;
    try testing.expect(approve < discuss and discuss < cancel);
    try testing.expect(std.mem.indexOf(u8, text, "Plan review\n/plans/p.md\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "esc to cancel") != null);
}

test "parseModelPickerData parses active model and items" {
    const payload =
        \\active_provider=openai-compatible
        \\active_model=kimi-k2.5
        \\item=gpt-4.1 128000
        \\item=gpt-4.1-mini 128000
    ;

    var parsed = try parseModelPickerData(testing.allocator, payload);
    defer parsed.deinit();

    try testing.expectEqualStrings("openai-compatible", parsed.active_provider);
    try testing.expectEqualStrings("kimi-k2.5", parsed.active_model);
    try testing.expectEqual(@as(usize, 2), parsed.items.len);
    try testing.expectEqualStrings("gpt-4.1", parsed.items[0].id);
    try testing.expectEqual(@as(usize, 128000), parsed.items[0].ctx);
}

test "initialModelPickerSelection returns active index when present" {
    const payload =
        \\active_provider=openai-compatible
        \\active_model=gpt-4.1-mini
        \\item=gpt-4.1 128000
        \\item=gpt-4.1-mini 128000
    ;

    var parsed = try parseModelPickerData(testing.allocator, payload);
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 1), initialModelPickerSelection(parsed));
}

test "model picker subject names the provider only when every model is its" {
    var items = [_]ModelPickerItem{
        .{ .id = "claude-sonnet-4-5", .ctx = 200_000 },
        .{ .id = "local/qwen2.5-coder", .ctx = 32_000 },
    };
    const data = ModelPickerData{ .allocator = testing.allocator, .active_provider = "anthropic", .active_model = "claude-sonnet-4-5", .items = &items };
    const all = [_]usize{ 0, 1 };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 60);
    buildModelPickerPanel(&panel, data, &all, 0, "");
    var buf: [2048]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, panelText(&buf, &panel), "\n2 models" ++ repl_panel.HINT_SEP ++ "type to filter\n") != null);
}

test "model picker panel: title, provider, pointer on the selection, current marked, keys" {
    var items = [_]ModelPickerItem{
        .{ .id = "gpt-4.1", .ctx = 128_000 },
        .{ .id = "gpt-4.1-mini", .ctx = 128_000 },
    };
    const data = ModelPickerData{ .allocator = testing.allocator, .active_provider = "openai", .active_model = "gpt-4.1-mini", .items = &items };
    const all = [_]usize{ 0, 1 };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 60);
    buildModelPickerPanel(&panel, data, &all, 1, "");
    var buf: [2048]u8 = undefined;
    const rule = comptime_str.repeat(repl_panel.RULE, 60);
    try testing.expectEqualStrings(
        rule ++ "\n" ++
            "Select model\n" ++
            "openai" ++ repl_panel.HINT_SEP ++ "2 models" ++ repl_panel.HINT_SEP ++ "type to filter\n" ++
            "\n" ++
            "  gpt-4.1       128k context\n" ++
            repl_panel.POINTER ++ " gpt-4.1-mini  128k context" ++ repl_panel.HINT_SEP ++ "current\n" ++
            "\n" ++
            "\xe2\x86\x91\xe2\x86\x93 to choose" ++ repl_panel.HINT_SEP ++ "enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel\n" ++
            rule ++ "\n",
        panelText(&buf, &panel),
    );

    // Filtering keeps the list's height and says what matched.
    const one = [_]usize{0};
    var filtered = repl_panel.Panel.init(repl_panel.Style.plain, 60);
    buildModelPickerPanel(&filtered, data, &one, 0, "4.1");
    try testing.expectEqual(panel.rowCount(), filtered.rowCount());
    try testing.expectEqualStrings("filter 4.1\xe2\x96\x8c  1 of 2", filtered.row(2));
    var none = repl_panel.Panel.init(repl_panel.Style.plain, 60);
    buildModelPickerPanel(&none, data, &.{}, 0, "zz");
    try testing.expectEqual(panel.rowCount(), none.rowCount());
    try testing.expectEqualStrings("  no model matches the filter", none.row(4));
}

test "parseBackgroundTasksData parses task overlay payload" {
    const payload =
        \\{
        \\  "initial_selection": 1,
        \\  "items": [
        \\    {
        \\      "id": "task-1",
        \\      "title": "run tests",
        \\      "status": "running",
        \\      "summary": "integration tests",
        \\      "command": "zig build test",
        \\      "owner": "shell",
        \\      "priority": "high",
        \\      "detail": "task started",
        \\      "progress": 25,
        \\      "run_pid": 123,
        \\      "updated_ts": 999
        \\    },
        \\    {
        \\      "id": "task-2",
        \\      "title": "lint",
        \\      "status": "done",
        \\      "summary": "",
        \\      "command": "zig fmt",
        \\      "owner": "agent",
        \\      "priority": "normal",
        \\      "detail": "task done",
        \\      "progress": 100,
        \\      "run_pid": 0,
        \\      "updated_ts": 1000
        \\    }
        \\  ]
        \\}
    ;

    var parsed = try parseBackgroundTasksData(testing.allocator, payload);
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 2), parsed.items.len);
    try testing.expectEqual(@as(usize, 1), parsed.initial_selection);
    try testing.expectEqualStrings("task-1", parsed.items[0].id);
    try testing.expectEqualStrings("running", parsed.items[0].status);
    try testing.expectEqualStrings("shell", parsed.items[0].owner);
    try testing.expectEqualStrings("high", parsed.items[0].priority);
    try testing.expectEqual(@as(u8, 25), parsed.items[0].progress);
    try testing.expectEqual(@as(i64, 123), parsed.items[0].run_pid);
}

test "parseSessionSwitcherData parses items and clamps initial selection" {
    const payload =
        \\{
        \\  "initial_selection": 99,
        \\  "items": [
        \\    {
        \\      "id": "session-current",
        \\      "label": "Current workspace",
        \\      "updated_summary": "just now",
        \\      "is_current": true
        \\    },
        \\    {
        \\      "id": "session-old",
        \\      "label": "Earlier run",
        \\      "updated_summary": "2h ago",
        \\      "is_current": false
        \\    }
        \\  ]
        \\}
    ;

    var parsed = try parseSessionSwitcherData(testing.allocator, payload);
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 2), parsed.items.len);
    try testing.expectEqualStrings("session-current", parsed.items[0].id);
    try testing.expectEqualStrings("Current workspace", parsed.items[0].label);
    try testing.expectEqualStrings("just now", parsed.items[0].updated_summary);
    try testing.expect(parsed.items[0].is_current);
    try testing.expectEqual(@as(usize, 1), parsed.initial_selection);
}

test "parseSessionSwitcherData reads branch, first_prompt, and message_count when present" {
    const payload =
        \\{
        \\  "initial_selection": 0,
        \\  "items": [
        \\    {
        \\      "id": "session-a",
        \\      "label": "fix parser",
        \\      "updated_summary": "1h ago",
        \\      "is_current": false,
        \\      "branch": "feature/x",
        \\      "first_prompt": "fix the tokenizer",
        \\      "message_count": 4
        \\    }
        \\  ]
        \\}
    ;

    var parsed = try parseSessionSwitcherData(testing.allocator, payload);
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 1), parsed.items.len);
    try testing.expectEqualStrings("feature/x", parsed.items[0].branch);
    try testing.expectEqualStrings("fix the tokenizer", parsed.items[0].first_prompt);
    try testing.expectEqual(@as(usize, 4), parsed.items[0].message_count);
}

test "buildSessionSwitcherLineTwo includes branch and message count, matching the reference's age/branch/count triple" {
    const item = SessionSwitcherItem{
        .id = @constCast("session-a"),
        .label = @constCast("fix parser"),
        .updated_summary = @constCast("1h ago"),
        .is_current = false,
        .branch = @constCast("feature/x"),
        .first_prompt = &.{},
        .message_count = 4,
    };
    var buf: [512]u8 = undefined;
    const line_two = buildSessionSwitcherLineTwo(&buf, item);
    try testing.expect(std.mem.indexOf(u8, line_two, "session-a") != null);
    try testing.expect(std.mem.indexOf(u8, line_two, "1h ago") != null);
    try testing.expect(std.mem.indexOf(u8, line_two, "feature/x") != null);
    try testing.expect(std.mem.indexOf(u8, line_two, "4 messages") != null);
}

test "buildSessionSwitcherLineTwo omits the branch segment when a session predates that sidecar" {
    const item = SessionSwitcherItem{
        .id = @constCast("session-b"),
        .label = @constCast("older session"),
        .updated_summary = @constCast("2d ago"),
        .is_current = false,
        .message_count = 1,
    };
    var buf: [512]u8 = undefined;
    const line_two = buildSessionSwitcherLineTwo(&buf, item);
    try testing.expect(std.mem.indexOf(u8, line_two, "1 message") != null);
    try testing.expect(std.mem.indexOf(u8, line_two, "1 messages") == null);
    // No branch known: no extra bare " ·  · " double-separator artifact.
    try testing.expect(std.mem.indexOf(u8, line_two, repl_panel.HINT_SEP ++ repl_panel.HINT_SEP) == null);
}

test "bestSessionFuzzyScore ranks parser sessions ahead of unrelated ones" {
    const parser_a = SessionSwitcherItem{
        .id = @constCast("s1"),
        .label = @constCast("refactor parser internals"),
        .updated_summary = @constCast("1h ago"),
        .is_current = false,
    };
    const parser_b = SessionSwitcherItem{
        .id = @constCast("s3"),
        .label = @constCast("parser cleanup"),
        .updated_summary = @constCast("2h ago"),
        .is_current = false,
    };
    const login = SessionSwitcherItem{
        .id = @constCast("s2"),
        .label = @constCast("fix login bug"),
        .updated_summary = @constCast("3h ago"),
        .is_current = false,
    };

    const score_a = bestSessionFuzzyScore(parser_a, "parser");
    const score_b = bestSessionFuzzyScore(parser_b, "parser");
    const score_login = bestSessionFuzzyScore(login, "parser");

    try testing.expect(score_a != null);
    try testing.expect(score_b != null);
    // The login session has no "parser" subsequence and should not match.
    try testing.expect(score_login == null);
    // The parser sessions outscore any substring-only fallback (score 1).
    try testing.expect(score_a.? > 1);
    try testing.expect(score_b.? > 1);
}

test "parsePlanAction recognizes supported aliases" {
    try testing.expect(parsePlanAction("approve").? == .approve);
    try testing.expect(parsePlanAction("discuss").? == .discuss);
    try testing.expect(parsePlanAction("continue").? == .discuss);
    try testing.expect(parsePlanAction("cancel").? == .cancel);
    try testing.expect(parsePlanAction("unknown") == null);
}

test "readPickerKey swallows an XTVERSION DCS reply instead of cancelling" {
    // Regression: raw-mode setup emits an XTVERSION probe; the terminal answers
    // with a DCS "ESC P >|name ESC \" sequence on stdin. The picker used to read
    // the leading ESC as a cancel, which made the startup trust gate decline
    // itself before the user could see it. The reply must now be consumed and a
    // real key that follows it must be read normally.
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    const body = "\x1bP>|ghostty 1.3.1\x1b\\\r"; // DCS reply, then Enter.
    _ = std.c.write(fds[1], body.ptr, body.len);
    _ = std.c.close(fds[1]);

    var chord_buf: [24]u8 = undefined;
    const first = try readPickerKey(fds[0], &chord_buf);
    try testing.expectEqual(PickerEvent.none, first.event); // reply consumed, not a cancel.
    const second = try readPickerKey(fds[0], &chord_buf);
    try testing.expectEqual(PickerEvent.select, second.event); // the real Enter.
}

test "readPickerKey swallows an OSC reply terminated by BEL" {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    const body = "\x1b]11;rgb:1e1e/1e1e/1e1e\x07\r"; // OSC color reply + Enter.
    _ = std.c.write(fds[1], body.ptr, body.len);
    _ = std.c.close(fds[1]);

    var chord_buf: [24]u8 = undefined;
    const first = try readPickerKey(fds[0], &chord_buf);
    try testing.expectEqual(PickerEvent.none, first.event);
    const second = try readPickerKey(fds[0], &chord_buf);
    try testing.expectEqual(PickerEvent.select, second.event);
}

test "readPickerKey reports y and n as char events for one-key answers" {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[0]);
    const body = "yn";
    _ = std.c.write(fds[1], body.ptr, body.len);
    _ = std.c.close(fds[1]);

    var chord_buf: [24]u8 = undefined;
    const y = try readPickerKey(fds[0], &chord_buf);
    try testing.expectEqual(PickerEvent.char, y.event);
    try testing.expectEqual(@as(u8, 'y'), y.char);
    const n = try readPickerKey(fds[0], &chord_buf);
    try testing.expectEqual(PickerEvent.char, n.event);
    try testing.expectEqual(@as(u8, 'n'), n.char);
}

test "ask panel: a short question is the title and the choices a vertical list" {
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    const choices = [_][]const u8{ "Alpha", "Beta" };
    buildAskUserPanel(&panel, "Which library should we use?", &choices, null, 1, null, 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    const rule = comptime_str.repeat(repl_panel.RULE, 80);
    try testing.expectEqualStrings(
        rule ++ "\n" ++
            "Which library should we use?\n" ++
            "\n" ++
            "  Alpha\n" ++
            repl_panel.POINTER ++ " Beta\n" ++
            "\n" ++
            "enter to select" ++ repl_panel.HINT_SEP ++ "esc to cancel\n" ++
            rule ++ "\n",
        text,
    );
}

test "trust gate panel: decision title, body lines, vertical choices, +N more past the cap" {
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 60);
    var body: [TRUST_GATE_MAX_BODY_ROWS + 2][]const u8 = undefined;
    for (&body) |*line| line.* = "hooks: .claude/settings.json";
    const choices = [_][]const u8{ "No, exit", "Yes, I trust this folder" };
    buildTrustGatePanel(&panel, "Do you trust the files in this folder?", &body, &choices, 0, 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    try testing.expectEqualStrings("Do you trust the files in this folder?", panel.row(1));
    try testing.expect(std.mem.indexOf(u8, text, "  +2 more\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, repl_panel.POINTER ++ " No, exit\n  Yes, I trust this folder\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "enter to select") != null);
}

test "ask panel: header as subject with the question's place, muted descriptions, multiSelect marks" {
    ask_presentation.stamp("Which features?", "Features", &.{ "Auth", "Billing", "Search" }, &.{ "Sign in", "", "Full text" }, .{ .multi_select = true, .index = 2, .total = 3 });
    defer ask_presentation.clear();
    var details: ask_presentation.Details = .{};
    try testing.expect(ask_presentation.lookup("Which features?", &details));
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    const choices = [_][]const u8{ "Auth", "Billing", "Search" };
    buildAskUserPanel(&panel, "Which features?", &choices, &details, 0, 0b101, 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    try testing.expectEqualStrings("Which features?", panel.row(1));
    try testing.expectEqualStrings("Features" ++ repl_panel.HINT_SEP ++ "question 2 of 3", panel.row(2));
    // Marked options are filled; the descriptions share one column.
    try testing.expect(std.mem.indexOf(u8, text, repl_panel.POINTER ++ " " ++ MULTI_SELECT_ON ++ " Auth    Sign in\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  " ++ MULTI_SELECT_OFF ++ " Billing\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  " ++ MULTI_SELECT_ON ++ " Search  Full text\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "space to mark") != null);
}

test "a multiSelect answer is the marked labels in list order" {
    const choices = [_][]const u8{ "Auth", "Billing", "Search" };
    const answer = try joinCheckedChoices(testing.allocator, &choices, 0b101);
    defer testing.allocator.free(answer);
    try testing.expectEqualStrings("Auth, Search", answer);
    // The inline prompt's "3,1" picks the same set.
    try testing.expectEqual(@as(?u64, 0b101), parseOptionNumberList("3,1", 3));
    try testing.expectEqual(@as(?u64, null), parseOptionNumberList("1,4", 3));
}

test "ask panel wraps a long question under a Question title" {
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 40);
    const choices = [_][]const u8{ "Yes", "No" };
    buildAskUserPanel(&panel, "This question is a good deal longer than the forty columns this terminal has.", &choices, null, 0, null, 30);
    try testing.expectEqualStrings("Question", panel.row(1));
    try testing.expect(std.mem.startsWith(u8, panel.row(2), "This question"));
}

test "previewSideThreshold matches the per-picker reference values" {
    try testing.expectEqual(@as(usize, 120), previewSideThreshold(.quick_open));
    try testing.expectEqual(@as(usize, 140), previewSideThreshold(.global_search));
    try testing.expectEqual(@as(usize, 100), previewSideThreshold(.history));
}

test "previewOnRight flips at the QuickOpen 120 / GlobalSearch 140 / History 100 thresholds" {
    // Quick open: side at >= 120, bottom below.
    try testing.expect(!previewOnRight(.quick_open, 119));
    try testing.expect(previewOnRight(.quick_open, 120));
    try testing.expect(previewOnRight(.quick_open, 130));

    // Global search: side only at >= 140 (the 120 -> 140 fix). At 130 it
    // must now be bottom, where it used to be on the right.
    try testing.expect(!previewOnRight(.global_search, 130));
    try testing.expect(!previewOnRight(.global_search, 139));
    try testing.expect(previewOnRight(.global_search, 140));
    try testing.expect(previewOnRight(.global_search, 150));

    // History: side at >= 100.
    try testing.expect(!previewOnRight(.history, 99));
    try testing.expect(previewOnRight(.history, 100));
}

test "langFromPath maps extensions and ignores dotless or directory dots" {
    try testing.expect(langFromPath("src/main.zig") == .zig);
    try testing.expect(langFromPath("pkg/server.go") == .go);
    try testing.expect(langFromPath("app/index.ts") == .typescript);
    try testing.expect(langFromPath("app/index.js") == .javascript);
    // "json" must resolve to .json, not .javascript (the prefix-match
    // trap in parseCodeLang that langFromPath deliberately avoids).
    try testing.expect(langFromPath("config.json") == .json);
    try testing.expect(langFromPath("scripts/build.sh") == .bash);
    try testing.expect(langFromPath("tool.py") == .python);
    try testing.expect(langFromPath("ci.yaml") == .yaml);
    try testing.expect(langFromPath("ci.yml") == .yaml);
    try testing.expect(langFromPath("build.zig.zon") == .plain); // .zon is not a known lang
    try testing.expect(langFromPath("Makefile") == .plain); // no extension
    try testing.expect(langFromPath("some.dir/Dockerfile") == .plain); // dot is in the directory
}

test "appendHighlightedPreviewLine preserves content and passes plain through verbatim" {
    var buf: [256]u8 = undefined;

    // Plain language is copied verbatim with no transformation.
    var pos_plain: usize = 0;
    appendHighlightedPreviewLine(&buf, &pos_plain, "pub fn main() void {}", .plain);
    try testing.expectEqualStrings("pub fn main() void {}", buf[0..pos_plain]);

    // A highlighted language never drops the source identifiers. (Whether
    // SGR escapes are emitted depends on shouldStyle / isatty, which is
    // false under the headless test runner, so the actual colouring is a
    // manual check; here we only assert content preservation.)
    var pos_zig: usize = 0;
    appendHighlightedPreviewLine(&buf, &pos_zig, "pub fn greet() void {}", .zig);
    try testing.expect(std.mem.indexOf(u8, buf[0..pos_zig], "greet") != null);
}

test "history search row: the match is in the accent, a long prompt keeps it on screen" {
    var seq: [512]u8 = undefined;
    var pos: usize = 0;
    const cursor = writeHistorySearchMatch(&seq, &pos, "alpha prompt", "ALP", 40, "<a>", "</a>");
    try std.testing.expectEqualStrings("<a>alp</a>ha prompt", seq[0..pos]);
    // The cursor sits right after the match.
    try std.testing.expectEqual(@as(usize, 3), cursor);

    pos = 0;
    const long = "a very long prompt about many unrelated things before the needle appears";
    _ = writeHistorySearchMatch(&seq, &pos, long, "needle", 30, "<a>", "</a>");
    const out = seq[0..pos];
    try std.testing.expect(std.mem.startsWith(u8, out, "\xe2\x80\xa6"));
    try std.testing.expect(std.mem.indexOf(u8, out, "<a>needle</a>") != null);
    const plain_cells = historySearchCells(out) - historySearchCells("<a></a>");
    try std.testing.expect(plain_cells <= 30);

    // No filter yet: the prompt is plain and the cursor stays at its start.
    pos = 0;
    try std.testing.expectEqual(@as(usize, 0), writeHistorySearchMatch(&seq, &pos, "beta prompt", "", 40, "<a>", "</a>"));
    try std.testing.expectEqualStrings("beta prompt", seq[0..pos]);
}

test "tasks panel: empty list says how to start one and names the keys" {
    const data = BackgroundTasksData{ .allocator = testing.allocator, .items = &.{} };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildBackgroundTasksPanel(&panel, data, 0, 30);
    var buf: [4096]u8 = undefined;
    const rule = comptime_str.repeat(repl_panel.RULE, 80);
    try testing.expectEqualStrings(
        rule ++ "\n" ++
            "Background tasks\n" ++
            "0 running" ++ repl_panel.HINT_SEP ++ "0 total\n" ++
            "\n" ++
            "  ask zcode to run a command in the background and it shows up here\n" ++
            "\n" ++
            "r to refresh" ++ repl_panel.HINT_SEP ++ "esc to close\n" ++
            rule ++ "\n",
        panelText(&buf, &panel),
    );
}

test "tasks panel: the selected task carries the pointer and its details show as rows" {
    var items = [_]BackgroundTaskItem{
        .{ .id = @constCast("t1"), .title = @constCast("build assets"), .status = @constCast("running"), .summary = @constCast(""), .command = @constCast(""), .owner = @constCast(""), .priority = @constCast("high"), .detail = @constCast("header\nstep one done"), .progress = 45, .run_pid = 4242, .updated_ts = 0 },
        .{ .id = @constCast("t2"), .title = @constCast("lint"), .status = @constCast("done"), .summary = @constCast(""), .command = @constCast(""), .owner = @constCast(""), .priority = @constCast(""), .detail = @constCast(""), .progress = 100, .run_pid = 0, .updated_ts = 0 },
    };
    const data = BackgroundTasksData{ .allocator = testing.allocator, .items = &items };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildBackgroundTasksPanel(&panel, data, 0, 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    try testing.expect(std.mem.indexOf(u8, text, "1 running" ++ repl_panel.HINT_SEP ++ "2 total\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, repl_panel.POINTER ++ " build assets  running" ++ repl_panel.HINT_SEP ++ "45%\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  lint          done" ++ repl_panel.HINT_SEP ++ "100%\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  priority  high\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  pid       4242\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  step one done\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "enter to inspect" ++ repl_panel.HINT_SEP ++ "x to stop") != null);
    // No box, no bracket tags.
    try testing.expect(std.mem.indexOf(u8, text, "\xe2\x94\x82") == null);
    try testing.expect(std.mem.indexOf(u8, text, "[") == null);
}

test "resume panel: sessions are options with a muted line of age, messages and id" {
    var items = [_]SessionSwitcherItem{
        .{ .id = @constCast("session-a"), .label = @constCast("fix parser"), .updated_summary = @constCast("1h ago"), .is_current = true, .branch = @constCast("main"), .message_count = 4 },
        .{ .id = @constCast("session-b"), .label = @constCast(""), .updated_summary = @constCast("2d ago"), .is_current = false, .message_count = 1 },
    };
    const data = SessionSwitcherData{ .allocator = testing.allocator, .items = &items };
    const filtered = [_]usize{ 0, 1 };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildSessionSwitcherPanel(&panel, data, &filtered, 1, "", 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    try testing.expect(std.mem.indexOf(u8, text, "Resume a session\n2 saved sessions" ++ repl_panel.HINT_SEP ++ "type to filter\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  fix parser  current\n    1h ago" ++ repl_panel.HINT_SEP ++ "main" ++ repl_panel.HINT_SEP ++ "4 messages" ++ repl_panel.HINT_SEP ++ "session-a\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n" ++ repl_panel.POINTER ++ " session-b\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "enter to resume" ++ repl_panel.HINT_SEP ++ "esc to cancel\n") != null);
}

test "rewind panels: numbered prompts, then a sand question answered with y or n" {
    var items = [_]MessageSelectorItem{
        .{ .history_index = 0, .prompt = @constCast("first prompt") },
        .{ .history_index = 2, .prompt = @constCast("second\nprompt") },
    };
    const data = MessageSelectorData{ .allocator = testing.allocator, .items = &items };
    const filtered = [_]usize{ 0, 1 };
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 80);
    buildMessageSelectorPanel(&panel, data, &filtered, 1, "", 30);
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    try testing.expect(std.mem.indexOf(u8, text, "Rewind the conversation\n2 earlier prompts") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  1. first prompt\n" ++ repl_panel.POINTER ++ " 2. second prompt\n") != null);

    var confirm = repl_panel.Panel.init(.{}, 80);
    buildRewindCodeRestorePanel(&confirm);
    try testing.expect(std.mem.indexOf(u8, confirm.row(1), ui_theme.ansi(.dark, .decision)) != null);
    var plain_buf: [4096]u8 = undefined;
    const confirm_text = panelText(&plain_buf, &confirm);
    try testing.expect(std.mem.indexOf(u8, confirm_text, "\n  y  also revert the working tree") != null);
    try testing.expect(std.mem.indexOf(u8, confirm_text, "\n" ++ repl_panel.POINTER ++ " n  keep the code as it is now\n") != null);
}

test "feedback panel: the rating list labels its ends, the note reads as input" {
    var panel = repl_panel.Panel.init(repl_panel.Style.plain, 60);
    buildFeedbackPanel(&panel, .{ .rating = 4 });
    var buf: [4096]u8 = undefined;
    const text = panelText(&buf, &panel);
    try testing.expect(std.mem.indexOf(u8, text, "How would you rate zcode?\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  1  poor\n  2\n  3\n  4\n" ++ repl_panel.POINTER ++ " 5  great\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "1-5 or enter to pick" ++ repl_panel.HINT_SEP ++ "esc to cancel") != null);

    var note = repl_panel.Panel.init(repl_panel.Style.plain, 60);
    buildFeedbackPanel(&note, .{ .note = .{ .rating = 4, .text = "fast" } });
    const note_text = panelText(&buf, &note);
    try testing.expect(std.mem.indexOf(u8, note_text, "Add a note\noptional" ++ repl_panel.HINT_SEP ++ "rating 4 of 5\n") != null);
    try testing.expect(std.mem.indexOf(u8, note_text, "\n" ++ repl_panel.POINTER ++ " fast" ++ FEEDBACK_CURSOR ++ "\n") != null);
    try testing.expect(std.mem.indexOf(u8, note_text, "enter or esc to save") != null);
    try testing.expect(std.mem.indexOf(u8, note_text, "!") == null);

    // Neither step is a decision zcode waits on: no sand title.
    var coloured = repl_panel.Panel.init(.{}, 60);
    buildFeedbackPanel(&coloured, .{ .rating = 4 });
    try testing.expect(std.mem.indexOf(u8, coloured.row(1), ui_theme.ansi(.dark, .decision)) == null);
}

test "the transcript viewer's v hands the saved transcript to the editor, and says so only when it opened" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const env = @import("../core/env.zig");
    env.clearOverrides();
    defer env.clearOverrides();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir);
    try env.setOverride("TMPDIR", dir);

    // An "editor" that copies what it is handed next to it, as proof it got
    // the file.
    const copy_cmd = try allocator.print("sh -c 'cp \"$0\" \"{s}/seen.txt\"'", .{dir});
    defer allocator.free(copy_cmd);
    try env.setOverride("VISUAL", copy_cmd);
    const opened = try openTranscriptInExternalEditor(allocator, "line one\nline two\n");
    defer allocator.free(opened);
    try testing.expect(std.mem.startsWith(u8, opened, "transcript saved to "));
    try testing.expect(std.mem.find(u8, opened, " and opened in sh -c") != null);
    const seen_path = try std.fs.path.join(allocator, &.{ dir, "seen.txt" });
    defer allocator.free(seen_path);
    const seen = try std.Io.Dir.cwd().readFileAlloc(rt.io, seen_path, allocator, .limited(4096));
    defer allocator.free(seen);
    try testing.expectEqualStrings("line one\nline two\n", seen);

    // An editor that fails: the file is still there, and the viewer does not
    // claim it was opened (the status line carries the failure).
    try env.setOverride("VISUAL", "false");
    const failed = try openTranscriptInExternalEditor(allocator, "x");
    defer allocator.free(failed);
    try testing.expect(std.mem.startsWith(u8, failed, "transcript saved to "));
    try testing.expect(std.mem.find(u8, failed, "opened") == null);
}

test "the command palette and runtime panel size themselves without overflowing" {
    // Both used to panic ("integer overflow") the moment they opened with a
    // full list: @min had narrowed the visible-row count to a u4/u3.
    try testing.expectEqual(@as(usize, 9), commandPaletteOverlayRows(0));
    try testing.expectEqual(@as(usize, 23), commandPaletteOverlayRows(8));
    try testing.expectEqual(@as(usize, 23), commandPaletteOverlayRows(40));
    try testing.expectEqual(@as(usize, 9), runtimePanelOverlayRows(0));
    try testing.expectEqual(@as(usize, 19), runtimePanelOverlayRows(6));
    try testing.expectEqual(@as(usize, 19), runtimePanelOverlayRows(40));
}
