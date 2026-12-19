//! The REPL's text answers for the slash commands that list something --
//! /hooks, /agents, /skills, /plugin, /mcp, /memory, /output-style,
//! /sandbox, /color -- built as `cli/repl_answer.zig` blocks: a title, rows
//! with a key column, and a note that says what to do next.
//!
//! The core modules keep their own `renderList`s: those are the output of
//! `zcode hooks`, `zcode agents`, the local API and the tools the model
//! calls, and must not change with the REPL's look. These read the same
//! data and only present it.

const std = @import("std");
const std_io = @import("core/std_io.zig");
const repl_answer = @import("cli/repl_answer.zig");
const repl_edit = @import("cli/repl_edit.zig");
const hooks_mod = @import("core/hooks.zig");
const hook_event = @import("core/hook_event.zig");
const agents_mod = @import("core/agents.zig");
const skills_mod = @import("core/skills.zig");
const plugins_mod = @import("core/plugins.zig");
const output_styles_mod = @import("core/output_styles.zig");
const memory_mod = @import("core/memory.zig");
const instructions_mod = @import("core/instructions.zig");
const paths_mod = @import("core/paths.zig");
const rt = @import("zcode_runtime");

const Answer = repl_answer.Answer;
const SEP = repl_answer.SEP;

/// A list row is kept to the terminal's width (one cell short, so the
/// last column never wraps), so it stays on one line; a description is cut
/// to what is left. 88 when the width is unknown.
fn rowCells() usize {
    const cols = @import("cli/repl_spinner.zig").terminalCols();
    return if (cols > 1) cols - 1 else 88;
}

/// Cells left for a description after the name and scope columns.
fn descriptionCells(name_cells: usize, scope_cells: usize) usize {
    const used = repl_answer.ROW_INDENT.len + name_cells + repl_answer.COLUMN_GAP + scope_cells + repl_answer.COLUMN_GAP;
    return std.math.clamp(rowCells() -| used, 24, 160);
}

fn pathText(buf: []u8, path: []const u8) []const u8 {
    return repl_edit.displayPathInto(buf, path);
}

// ── /hooks ──

pub fn hooks(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const files = try hooks_mod.list(allocator, cwd);
    defer hooks_mod.freeList(allocator, files);
    const configured = try hooks_mod.listConfigured(allocator, cwd);
    defer hooks_mod.freeConfigured(allocator, configured);

    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("Hooks");
    if (files.len == 0 and configured.len == 0) {
        try a.item("none configured");
        try a.note("add them under \"hooks\" in .claude/settings.json or ~/.claude/settings.json");
        return a.finish(allocator);
    }
    for (configured) |hook| {
        var body_buf: [512]u8 = undefined;
        const body = if (hook.hook_type == .command)
            hook.body
        else
            std.fmt.bufPrint(&body_buf, "{s}: {s}", .{ @tagName(hook.hook_type), hook.body }) catch hook.body;
        const origin: []const u8 = if (hook.origin == .settings) "" else @tagName(hook.origin);
        var clip_buf: [256]u8 = undefined;
        try a.cells(&.{ hook_event.canonicalName(hook.event), if (hook.matcher.len > 0) hook.matcher else "*", repl_answer.clip(&clip_buf, body, 56), origin });
    }
    for (files) |hook| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var clip_buf: [256]u8 = undefined;
        try a.cells(&.{ hook_event.canonicalName(hook.event), "*", repl_answer.clip(&clip_buf, pathText(&path_buf, hook.path), 56), hooks_mod.scopeName(hook.scope) });
    }
    var note_buf: [160]u8 = undefined;
    const total = files.len + configured.len;
    try a.note(std.fmt.bufPrint(&note_buf, "{d} hook{s}" ++ SEP ++ "edit them under \"hooks\" in your settings.json", .{ total, if (total == 1) "" else "s" }) catch "");
    return a.finish(allocator);
}

// ── /agents ──

pub fn agents(allocator: std.mem.Allocator, cwd: []const u8, current: ?[]const u8) ![]u8 {
    const list = try agents_mod.list(allocator, cwd);
    defer agents_mod.freeList(allocator, list);

    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("Agents");
    if (list.len == 0) try a.item("none");
    var name_cells: usize = 0;
    var scope_cells: usize = "active".len;
    for (list) |agent| {
        name_cells = @max(name_cells, agent.name.len);
        scope_cells = @max(scope_cells, agents_mod.scopeName(agent.scope).len);
    }
    const desc_cells = descriptionCells(name_cells, scope_cells);
    for (list) |agent| {
        var desc_buf: [256]u8 = undefined;
        const is_current = if (current) |name| std.ascii.eqlIgnoreCase(name, agent.name) else false;
        const scope = if (is_current) "active" else agents_mod.scopeName(agent.scope);
        try a.cells(&.{ agent.name, scope, repl_answer.summary(&desc_buf, agent.description, desc_cells) });
    }
    try a.note("ask zcode to create or change one, or edit .claude/agents/ or ~/.claude/agents/ directly");
    return a.finish(allocator);
}

// ── /skills ──

pub fn skills(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const list = try skills_mod.list(allocator, cwd);
    defer skills_mod.freeList(allocator, list);

    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("Skills");
    var shown: usize = 0;
    var name_cells: usize = 0;
    var scope_cells: usize = 0;
    for (list) |skill| {
        if (!listedSkill(&skill)) continue;
        name_cells = @max(name_cells, skill.name.len);
        scope_cells = @max(scope_cells, skills_mod.scopeName(skill.scope).len);
    }
    const desc_cells = descriptionCells(name_cells, scope_cells);
    for (list) |skill| {
        if (!listedSkill(&skill)) continue;
        var desc_buf: [256]u8 = undefined;
        try a.cells(&.{ skill.name, skills_mod.scopeName(skill.scope), repl_answer.summary(&desc_buf, skill.description, desc_cells) });
        shown += 1;
    }
    if (shown == 0) try a.item("none");
    try a.note("run one with /<name>" ++ SEP ++ "add your own in .claude/skills/<name>/SKILL.md");
    return a.finish(allocator);
}

/// The same filter as the `/` menu: user-invocable skills that are not
/// switched off in settings.
fn listedSkill(skill: *const skills_mod.SkillSpec) bool {
    return skill.user_invocable and skill.listing_visibility.listedToUser();
}

// ── /plugin ──

pub fn plugins(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const list = try plugins_mod.list(allocator, cwd);
    defer plugins_mod.freeList(allocator, list);

    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("Plugins");
    if (list.len == 0) try a.item("none installed");
    for (list) |plugin| {
        var name_buf: [256]u8 = undefined;
        const name = if (plugin.version.len > 0)
            std.fmt.bufPrint(&name_buf, "{s}@{s}", .{ plugin.name, plugin.version }) catch plugin.name
        else
            plugin.name;
        var what_buf: [128]u8 = undefined;
        const what = std.fmt.bufPrint(&what_buf, "{s}" ++ SEP ++ "{d} command{s}" ++ SEP ++ "{d} hook event{s}", .{
            if (plugin.enabled) "enabled" else "disabled",
            plugin.commands.len,
            if (plugin.commands.len == 1) "" else "s",
            plugin.events.len,
            if (plugin.events.len == 1) "" else "s",
        }) catch "";
        try a.cells(&.{ name, plugins_mod.scopeName(plugin.scope), what });
    }
    try a.note("/plugin install <name>" ++ SEP ++ "/plugin uninstall <name>" ++ SEP ++ "/plugin update <name>");
    return a.finish(allocator);
}

// ── /output-style ──

pub fn outputStyle(allocator: std.mem.Allocator, cwd: []const u8, current_name: []const u8) ![]u8 {
    const list = try output_styles_mod.list(allocator, cwd);
    defer output_styles_mod.freeList(allocator, list);
    var current = (try output_styles_mod.findByName(allocator, cwd, current_name)) orelse
        return allocator.dupe(u8, "output style not found");
    defer current.deinit(allocator);

    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("Output style");
    var desc_buf: [256]u8 = undefined;
    var name_cells: usize = 0;
    var scope_cells: usize = "current".len;
    for (list) |style| {
        name_cells = @max(name_cells, style.name.len);
        scope_cells = @max(scope_cells, @tagName(style.scope).len);
    }
    const desc_cells = descriptionCells(name_cells, scope_cells);
    for (list) |style| {
        const is_current = std.ascii.eqlIgnoreCase(style.name, current.name);
        try a.cells(&.{ style.name, if (is_current) "current" else @tagName(style.scope), repl_answer.summary(&desc_buf, style.description, desc_cells) });
    }
    try a.note("switch with /output-style <name>");
    return a.finish(allocator);
}

// ── /memory ──

pub fn memory(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const entries = try memory_mod.loadAllWithWorkspace(allocator, cwd);
    defer {
        for (entries) |*e| e.deinit(allocator);
        allocator.free(entries);
    }

    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("Memory");
    if (entries.len == 0) try a.item("none saved");
    for (entries) |entry| {
        var preview_buf: [256]u8 = undefined;
        try a.cells(&.{ entry.category, entry.name, repl_answer.summary(&preview_buf, entry.content, 56) });
    }
    try a.note("save one with /memory save <category> <name> <content>");
    try a.note("categories: rule and feedback (always enforced), user, project, reference");

    // The instruction files the documentation names ("/memory lists your
    // CLAUDE.md, CLAUDE.local.md, and other memory file locations across
    // user and project scopes"). Last, because a long list of saved
    // memories must not push them off the screen.
    try a.section("Instruction files");
    const names = instructions_mod.memoryFileNames();
    var found: usize = 0;
    const user_home = paths_mod.claudeHomeDir(allocator) catch null;
    defer if (user_home) |h| allocator.free(h);
    if (user_home) |home| found += try addPresent(allocator, &a, "user", home, names);
    if (cwd.len > 0) found += try addPresent(allocator, &a, "project", cwd, names);
    // Where zcode looked only answers "why is there none?": once a file
    // is listed, the list says it.
    if (found == 0) {
        try a.item("none found");
        var looked = std_io.StringBuilder.init(allocator);
        defer looked.deinit();
        try looked.writer().writeAll("looked for ");
        for (names, 0..) |name, i| {
            if (i > 0) try looked.writer().writeAll(if (i + 1 == names.len) " and " else ", ");
            try looked.writer().writeAll(name);
        }
        try looked.writer().writeAll(" in ~/.claude, in the workspace and in each one's .claude/ directory");
        try a.noteWrapped(looked.items(), rowCells() -| 8);
    }
    return a.finish(allocator);
}

/// A row for every name in `names` that exists in `dir` or in its
/// `.claude/` subdirectory. Returns how many.
fn addPresent(allocator: std.mem.Allocator, a: *Answer, scope: []const u8, dir: []const u8, names: []const []const u8) !usize {
    var count: usize = 0;
    for ([_][]const u8{ "", ".claude" }) |sub| {
        for (names) |name| {
            const path = (if (sub.len == 0)
                std.fs.path.join(allocator, &.{ dir, name })
            else
                std.fs.path.join(allocator, &.{ dir, sub, name })) catch continue;
            defer allocator.free(path);
            _ = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch continue;
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            try a.row(scope, pathText(&path_buf, path));
            count += 1;
        }
    }
    return count;
}

// ── /mcp ──

pub const McpServer = struct { name: []const u8, transport: []const u8 };

pub fn mcpServers(allocator: std.mem.Allocator, servers: anytype) ![]u8 {
    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("MCP servers");
    if (servers.len == 0) {
        try a.item("none configured");
        try a.note("add one with zcode mcp add <name> <command>, or in .mcp.json in the workspace");
        return a.finish(allocator);
    }
    for (servers) |server| {
        var transport = std_io.StringBuilder.init(allocator);
        defer transport.deinit();
        try writeCommandLine(transport.writer(), server.transport);
        const kind: []const u8 = if (std.mem.startsWith(u8, server.transport, "http")) "http" else "stdio";
        var clip_buf: [256]u8 = undefined;
        try a.cells(&.{ server.name, kind, repl_answer.clip(&clip_buf, transport.items(), 56) });
    }
    try a.note("/mcp tools <server>" ++ SEP ++ "/mcp resources <server>" ++ SEP ++ "/mcp prompts <server>");
    return a.finish(allocator);
}

/// A command line with every absolute path in it shown the way the
/// transcript shows paths (relative to the workspace, or `~/...`).
fn writeCommandLine(w: *std.Io.Writer, line: []const u8) !void {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    var first = true;
    while (it.next()) |token| {
        if (!first) try w.writeByte(' ');
        first = false;
        if (token.len > 1 and token[0] == '/') {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            try w.writeAll(pathText(&path_buf, token));
        } else {
            try w.writeAll(token);
        }
    }
}

// ── /sandbox ──

pub fn sandbox(allocator: std.mem.Allocator, profile: []const u8) ![]u8 {
    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("Sandbox");
    try a.row("profile", profile);
    try a.row("profiles", "workspace-write, read-only, no-network, danger-full-access, none");
    try a.note("change it with the sandbox key in ~/.zcode/config.toml, then restart zcode");
    return a.finish(allocator);
}

// ── /color ──

/// The palette, for `/color` with no colour or one zcode does not know.
pub fn colorPalette(allocator: std.mem.Allocator, palette_csv: []const u8, current: ?[]const u8, invalid: ?[]const u8) ![]u8 {
    var a = Answer.init(allocator);
    defer a.deinit();
    try a.title("Session color");
    try a.row("current", if (current) |c| (if (c.len > 0) c else "default") else "default");
    var colors_buf: [256]u8 = undefined;
    try a.row("colors", std.fmt.bufPrint(&colors_buf, "{s}, default", .{palette_csv}) catch palette_csv);
    if (invalid) |name| {
        var note_buf: [200]u8 = undefined;
        try a.note(std.fmt.bufPrint(&note_buf, "\"{s}\" is not one of them" ++ SEP ++ "choose one with /color <name>", .{name}) catch "choose one with /color <name>");
    } else {
        try a.note("choose one with /color <name>");
    }
    return a.finish(allocator);
}

// ── tests ──

const testing = std.testing;

test "sandbox reads as a titled block of rows" {
    const text = try sandbox(testing.allocator, "workspace-write");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "Sandbox\n" ++
            "  profile   workspace-write\n" ++
            "  profiles  workspace-write, read-only, no-network, danger-full-access, none\n" ++
            "\n" ++
            "change it with the sandbox key in ~/.zcode/config.toml, then restart zcode",
        text,
    );
}

test "mcp lists each server by name with its command line" {
    const servers = [_]McpServer{
        .{ .name = "benchtuisrv", .transport = "python3 -I -u server.py" },
        .{ .name = "remote", .transport = "https://example.com/mcp" },
    };
    const text = try mcpServers(testing.allocator, servers[0..]);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "MCP servers\n" ++
            "  benchtuisrv  stdio  python3 -I -u server.py\n" ++
            "  remote       http   https://example.com/mcp\n" ++
            "\n" ++
            "/mcp tools <server>" ++ SEP ++ "/mcp resources <server>" ++ SEP ++ "/mcp prompts <server>",
        text,
    );
    const none = try mcpServers(testing.allocator, servers[0..0]);
    defer testing.allocator.free(none);
    try testing.expect(std.mem.startsWith(u8, none, "MCP servers\n  none configured\n"));
}

test "color shows the current colour and the palette" {
    const text = try colorPalette(testing.allocator, "red, blue", "blue", null);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Session color\n  current  blue\n  colors   red, blue, default\n\nchoose one with /color <name>", text);
    const bad = try colorPalette(testing.allocator, "red, blue", null, "mauve");
    defer testing.allocator.free(bad);
    try testing.expect(std.mem.indexOf(u8, bad, "  current  default\n") != null);
    try testing.expect(std.mem.indexOf(u8, bad, "\"mauve\" is not one of them") != null);
}
