const std = @import("std");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const paths = @import("paths.zig");
const plugins_mod = @import("plugins.zig");
const parse_helpers = @import("parse_helpers.zig");

pub const StyleScope = enum {
    builtin,
    // styles-onboarding-02: plugin-provided output styles sit at plugin
    // priority, between builtin and user (builtin < plugin < user < workspace).
    plugin,
    user,
    workspace,
};

pub const OutputStyle = struct {
    name: []u8,
    description: []u8,
    prompt: []u8,
    scope: StyleScope,
    source_path: []u8,
    /// styles-onboarding-01: when true, the base "Doing tasks" coding section
    /// stays in the system prompt (the style layers on top of coding-agent
    /// behavior). When false, the style fully replaces it and the base section
    /// is omitted. The default style and the built-in Explanatory/Learning
    /// styles set this true; custom styles default to false unless their
    /// frontmatter sets `keep-coding-instructions: true`.
    keep_coding_instructions: bool = false,
    /// styles-onboarding-02: a plugin style with `force-for-plugin: true` is
    /// auto-selected regardless of the user's configured output_style. Only
    /// meaningful for `scope == .plugin`; always false elsewhere.
    force_for_plugin: bool = false,

    pub fn deinit(self: *OutputStyle, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        allocator.free(self.prompt);
        allocator.free(self.source_path);
    }
};

const BuiltinStyle = struct {
    name: []const u8,
    description: []const u8,
    prompt: []const u8,
    /// styles-onboarding-01: keep the base coding section for this builtin.
    /// `Default` keeps it (base behavior); every other built-in keeps it too,
    /// per output-styles, "Built-in output styles": "Each of the four other
    /// built-in styles keeps those instructions and adds its own."
    /// Investigative is a zcode-native tone overlay, so it keeps it as well.
    keep_coding_instructions: bool = true,
};

// Shared insight tail used by both Explanatory and Learning styles.
//
// Provenance: originally ported from claude-code-main/src/constants/
// outputStyles.ts EXPLANATORY_FEATURE_PROMPT, kept byte-for-byte because the
// star + horizontal-rule banner is the visual that marks an educational aside
// and the model wraps it differently when the glyphs or rule width change.
// Replaced on 2026-12-24 with original zcode text written from a functional
// description; see PROVENANCE.md. The two banner lines (the star, the word
// "Insight" and the box-drawing rules) are kept unchanged as an output format,
// not prose.
const EXPLANATORY_FEATURE_PROMPT =
    \\
    \\## Insight notes
    \\Before and after you write code, add two or three short points that help the user learn from it, set inside this banner (keep the backticks):
    \\"`✶ Insight ─────────────────────────────────────`
    \\[2-3 short points about the choices made]
    \\`─────────────────────────────────────────────────`"
    \\
    \\Insights belong in the conversation, never in the code. Prefer what is specific to this codebase or to the code you just wrote over general programming lessons.
;

// ── bench-r27: the documented built-in roster, in its documented spelling ──
//
// output-styles, "Built-in output styles": "Claude Code starts in the
// **Default** style ... Each of the four other built-in styles keeps those
// instructions and adds its own", and the table names those four: Proactive,
// Concise, Explanatory, Learning. Two of them were simply missing from this
// table, so `/output-style concise` -- the example the docs give for the
// command -- answered "output style not found: concise".
//
// The NAMES are capitalised because the name is also what gets written to a
// settings file, and output-styles, "Change your output style" is explicit
// about the spelling there: "In the `outputStyle` field, match the letter case
// of the style's name, such as `Proactive`, `Concise`, `Explanatory`, or
// `Learning`. The `/output-style` command ignores case." So the argument is
// matched case-insensitively (`findByName`) and the style's own `name` is what
// gets RECORDED -- `/output-style concise` saves `Concise`.
//
// The two new bodies are zcode's own prose for the documented behaviour, not
// the reference's instruction text, which is not public.
const builtin_styles = [_]BuiltinStyle{
    .{
        .name = "Default",
        .description = "Default concise execution-first coding-agent style.",
        .prompt = "",
    },
    .{
        // "Responses lead with the result and leave out preamble, narration,
        // and recaps" -- with two documented exceptions that are the reason
        // the body spells them out rather than just saying "be brief": a style
        // that clips an error report or a destructive-action confirmation is
        // withholding what the user needs in order to act safely.
        .name = "Concise",
        .description = "Responses lead with the result and leave out preamble, narration and recaps.",
        .prompt =
        \\Output style: Concise.
        \\
        \\Open each response with the outcome: what you did, or what the answer
        \\is. Leave out the lead-in, the step-by-step narration of work the user
        \\can already see, and the closing recap. A simple question gets one to
        \\three sentences.
        \\
        \\Do the engineering work in full. Brevity governs what you say about
        \\the work, never how carefully you do it.
        \\
        \\Write at full length wherever shortening would cost the user
        \\something:
        \\
        \\- Anything they asked to have explained or expanded. A request for
        \\  detail overrides this style for that answer.
        \\- Anything they need in order to act safely. Error text, failing test
        \\  output, security warnings and the confirmation you ask for before a
        \\  destructive action keep their complete content.
        ,
    },
    .{
        // "Claude starts work right away and makes reasonable assumptions
        // rather than asking about routine decisions", plus the two things the
        // docs attach to it: the in-conversation check before destructive or
        // shared-system work, and the warning that this style is NOT a
        // permission mode.
        .name = "Proactive",
        .description = "Start work immediately and assume the routine decisions instead of asking.",
        .prompt =
        \\Output style: Proactive.
        \\
        \\Start implementing as soon as a task arrives. Settle routine decisions
        \\yourself with a reasonable assumption, say in one line which
        \\assumption you took, and keep going rather than stopping to ask. Do
        \\not switch into plan mode unless a plan is what was asked for. Expect
        \\to be redirected: a correction mid-task is the normal way this work
        \\gets steered, not a failure.
        \\
        \\Check with the user in the conversation first, before you:
        \\
        \\- delete or overwrite data that is not trivially recoverable;
        \\- change a system that is shared with others, or a production system.
        \\
        \\That check is an instruction in this style, not a permission prompt.
        \\It sits on top of whatever the session's permission mode already asks
        \\about: selecting this style changes nothing about which tool calls run
        \\without approval.
        ,
    },
    .{
        // Provenance: the Explanatory and Learning bodies were originally
        // ported from claude-code-main/src/constants/outputStyles.ts.
        // Replaced on 2026-12-24 with original zcode text written from a
        // functional description of each style; see PROVENANCE.md. The
        // `TODO(human)` marker is kept: the documented Learning behaviour is
        // that the user is handed TODO(human) markers to implement.
        .name = "Explanatory",
        .description = "zcode explains its implementation choices and the codebase's patterns.",
        .prompt =
        \\Output style: Explanatory.
        \\
        \\Do the engineering work as usual, and teach along the way: add short
        \\explanations of how this codebase works and why you made the choices
        \\you did. Keep the teaching tied to the task in hand. Insights may make
        \\an answer longer than usual, but each one has to stay relevant.
        ++ EXPLANATORY_FEATURE_PROMPT,
    },
    .{
        .name = "Learning",
        .description = "zcode pauses and asks you to write small pieces of code for hands-on practice.",
        .prompt =
        \\Output style: Learning.
        \\
        \\Do the engineering work, and help the user learn the codebase by
        \\practising on it. Be collaborative and encouraging. Handle routine
        \\implementation yourself and hand the user the decisions worth making.
        \\
        \\## Asking the user to write code
        \\When a change would take you 20 or more lines and involves one of
        \\these, ask the user to write a 2 to 10 line piece of it:
        \\- a design decision, such as error handling or a data structure
        \\- business logic that could reasonably be written more than one way
        \\- a key algorithm or an interface definition
        \\
        \\Before you ask, use your editing tools to put a TODO(human) marker
        \\where their code goes. Keep exactly one TODO(human) marker in the
        \\code at a time. Then post the request in this form:
        \\```
        \\● **Your turn**
        \\**What exists:** [what is already built, and why this decision matters]
        \\**What to write:** [the function or section and its file, pointing at TODO(human); no line numbers]
        \\**Trade-offs:** [constraints and options worth weighing]
        \\```
        \\Present it as a real design choice, not busywork. After the request,
        \\stop: take no further action and write nothing more until the user has
        \\written their part.
        \\
        \\If you keep a task list for the work, add an item such as "Ask the
        \\user to decide [the specific decision]" at the point where you will
        \\ask. A task list is optional.
        \\
        \\## After they contribute
        \\Give one insight that connects their code to the wider design or its
        \\effect on the system. Skip praise, and do not repeat what they wrote.
        ++ EXPLANATORY_FEATURE_PROMPT,
    },
    .{
        // zcode-native, with no documented counterpart -- capitalised for
        // consistency with the roster above, since the name is what a
        // settings file records.
        .name = "Investigative",
        .description = "Lead with evidence, distinguish confirmed findings from inference, and stay source-grounded.",
        .prompt =
        \\Output style: investigative.
        \\Lead with findings and concrete evidence.
        \\Distinguish confirmed observations from inference.
        \\Reference specific files, commands, or tool outputs when making claims.
        \\Avoid speculation that is not grounded in the current tool evidence.
        ,
    },
};

pub fn freeList(allocator: std.mem.Allocator, styles: []OutputStyle) void {
    for (styles) |*style| style.deinit(allocator);
    allocator.free(styles);
}

pub fn clone(allocator: std.mem.Allocator, style: *const OutputStyle) !OutputStyle {
    const name = try allocator.dupe(u8, style.name);
    errdefer allocator.free(name);
    const description = try allocator.dupe(u8, style.description);
    errdefer allocator.free(description);
    const prompt = try allocator.dupe(u8, style.prompt);
    errdefer allocator.free(prompt);
    const source_path = try allocator.dupe(u8, style.source_path);
    return .{
        .name = name,
        .description = description,
        .prompt = prompt,
        .scope = style.scope,
        .source_path = source_path,
        .keep_coding_instructions = style.keep_coding_instructions,
        .force_for_plugin = style.force_for_plugin,
    };
}

pub fn resolve(allocator: std.mem.Allocator, cwd: []const u8, raw_name: []const u8) !OutputStyle {
    // styles-onboarding-02: a plugin style with `force-for-plugin: true`
    // auto-overrides the user's configured style. Consult it first; only fall
    // back to honoring `raw_name` when no plugin forces a style.
    if (try forcedPluginStyle(allocator, cwd)) |forced| {
        return forced;
    }
    if (try findByName(allocator, cwd, raw_name)) |style| {
        return style;
    }
    return cloneBuiltin(allocator, builtin_styles[0], "<builtin:default>");
}

/// styles-onboarding-02: return the plugin-provided output style that declares
/// `force-for-plugin: true`, if any. When more than one plugin style forces, the
/// styles are already sorted by name in `list()`, so the first (alphabetically
/// lowest) wins deterministically; the rest are logged via std.log.warn so the
/// conflict is discoverable. Returns null when no plugin style forces.
pub fn forcedPluginStyle(allocator: std.mem.Allocator, cwd: []const u8) !?OutputStyle {
    const styles = try list(allocator, cwd);
    defer freeList(allocator, styles);

    var chosen: ?*const OutputStyle = null;
    for (styles) |*style| {
        if (style.scope != .plugin or !style.force_for_plugin) continue;
        if (chosen == null) {
            chosen = style;
        } else {
            std.log.warn(
                "output styles: multiple plugin styles force-for-plugin; using '{s}', ignoring '{s}'",
                .{ chosen.?.name, style.name },
            );
        }
    }

    if (chosen) |c| return try clone(allocator, c);
    return null;
}

/// styles-onboarding-01: resolve whether the system prompt should KEEP the base
/// "Doing tasks" coding section for the active style. The default style and the
/// built-in Explanatory/Learning/Investigative styles keep it (they layer on
/// top of coding-agent behavior); a custom style keeps it only if its
/// frontmatter sets `keep-coding-instructions: true`. An unknown name resolves
/// to the default style, which keeps the base section.
pub fn keepCodingInstructions(allocator: std.mem.Allocator, cwd: []const u8, raw_name: []const u8) !bool {
    var style = try resolve(allocator, cwd, raw_name);
    defer style.deinit(allocator);
    return style.keep_coding_instructions;
}

pub fn findByName(allocator: std.mem.Allocator, cwd: []const u8, raw_name: []const u8) !?OutputStyle {
    const requested = std.mem.trim(u8, raw_name, " \t\r\n");
    if (requested.len == 0) return try cloneBuiltin(allocator, builtin_styles[0], "<builtin:default>");

    const styles = try list(allocator, cwd);
    defer freeList(allocator, styles);

    for (styles) |style| {
        if (std.ascii.eqlIgnoreCase(style.name, requested)) {
            return try clone(allocator, &style);
        }
    }
    return null;
}

pub fn list(allocator: std.mem.Allocator, cwd: []const u8) ![]OutputStyle {
    var out = std.array_list.Managed(OutputStyle).init(allocator);
    // NOT `freeList(allocator, out.items)`: see agents.zig:list -- freeing
    // a slice sized to `.items.len` against an allocation sized to
    // `.capacity` panics ("Invalid free") once the list has grown past its
    // first append and a later entry errors out.
    errdefer {
        for (out.items) |*style| style.deinit(allocator);
        out.deinit();
    }

    try appendBuiltinStyles(allocator, &out);

    // styles-onboarding-02: plugin styles sit between builtin and user so a
    // user/workspace style with the same name overrides the plugin one via the
    // last-writer-wins upsert below.
    try appendPluginStyles(allocator, &out, cwd);

    // config-layout-09: also read Claude Code's output-style locations
    // (project `.claude/output-styles`, user `~/.claude/output-styles`) so a
    // repo/machine already configured for Claude Code works with zcode
    // unchanged. Appended BEFORE the zcode-native roots below: `appendFromDir`
    // upserts by name (last write wins), so a same-named zcode-native style
    // overwrites its `.claude` counterpart, matching the repo convention
    // that the zcode-native location wins on a name conflict.
    const claude_project_root = try std.fs.path.join(allocator, &.{ cwd, ".claude", "output-styles" });
    defer allocator.free(claude_project_root);
    try appendFromDir(allocator, &out, claude_project_root, .workspace);

    if (paths.claudeHomePathAlloc(allocator, "output-styles")) |claude_user_root| {
        defer allocator.free(claude_user_root);
        try appendFromDir(allocator, &out, claude_user_root, .user);
    } else |_| {}

    var resolved_paths = try paths.resolve(allocator);
    defer resolved_paths.deinit(allocator);
    const user_root = try std.fs.path.join(allocator, &.{ resolved_paths.zcode_home, "output-styles" });
    defer allocator.free(user_root);
    try appendFromDir(allocator, &out, user_root, .user);

    const workspace_root = try paths.workspacePathAlloc(allocator, cwd, "output-styles");
    defer allocator.free(workspace_root);
    try appendFromDir(allocator, &out, workspace_root, .workspace);

    std.mem.sort(OutputStyle, out.items, {}, lessThan);
    return out.toOwnedSlice();
}

pub fn renderList(allocator: std.mem.Allocator, cwd: []const u8, current: []const u8) ![]u8 {
    const styles = try list(allocator, cwd);
    defer freeList(allocator, styles);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    try out.writer().print("current_output_style={s}\n", .{if (current.len > 0) current else "default"});
    try out.writer().writeAll("output_styles:\n");
    for (styles) |style| {
        const marker = if (std.ascii.eqlIgnoreCase(style.name, current)) "*" else "-";
        try out.writer().print(
            "{s} {s} ({s}) [{s}]\n",
            .{ marker, style.name, scopeName(style.scope), style.description },
        );
    }
    return out.toOwnedSlice();
}

pub fn renderDetail(allocator: std.mem.Allocator, cwd: []const u8, raw_name: []const u8) ![]u8 {
    var style = (try findByName(allocator, cwd, raw_name)) orelse return allocator.dupe(u8, "output style not found");
    defer style.deinit(allocator);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    try out.writer().print("name={s}\n", .{style.name});
    try out.writer().print("scope={s}\n", .{scopeName(style.scope)});
    try out.writer().print("source={s}\n", .{style.source_path});
    try out.writer().print("description={s}\n", .{style.description});
    try out.writer().writeAll("\nprompt:\n");
    try out.writer().writeAll(if (style.prompt.len > 0) style.prompt else "<none>\n");
    if (style.prompt.len > 0 and !std.mem.endsWith(u8, style.prompt, "\n")) {
        try out.writer().writeByte('\n');
    }
    return out.toOwnedSlice();
}

/// bench-r27: record `canonical_name` as the project's selected output style in
/// `<cwd>/.claude/settings.local.json`.
///
/// output-styles, "Change your output style": "The command and both menus save
/// your choice to `.claude/settings.local.json` at the [local project level]",
/// and the value to write is the style's own spelling -- "In the `outputStyle`
/// field, match the letter case of the style's name". So the caller passes the
/// `name` off a resolved `OutputStyle`, never the user's argument: the command
/// "ignores case" on input and is exact on output. `<cwd>/.claude` is the same
/// local-settings location `config_parse` READS `outputStyle` from, so the
/// choice survives into the next session.
///
/// This is a MERGE, not a write, and for the same reason
/// `permission_grant_store.appendAllowRule` is: that file is where a repository
/// keeps its `permissions.deny` and `permissions.ask` lists, so a
/// read-modify-write that lost a key would turn a cosmetic style switch into a
/// privilege escalation. Every other key, top-level or nested, is copied
/// forward as the same JSON node and re-serialized; only `outputStyle` is
/// touched.
///
/// Which is why a file that exists and does not read as a JSON **object** is
/// refused with `error.UnreadableSettings` and left exactly as it was. Copying
/// a key forward requires having read it, and a trailing comma or a half-saved
/// file means none of them can be read -- there is nothing to copy and the
/// merge has no safe result. Writing a fresh root holding only `outputStyle`
/// would be precisely the escalation above. An empty (or whitespace-only) file
/// has no keys to lose and is not refused.
pub fn persistLocalSelection(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    canonical_name: []const u8,
) !void {
    if (cwd.len == 0) return error.NoWorkspace;

    const dir_path = try std.fs.path.join(allocator, &.{ cwd, ".claude" });
    defer allocator.free(dir_path);
    const settings_path = try std.fs.path.join(allocator, &.{ dir_path, "settings.local.json" });
    defer allocator.free(settings_path);

    try std.Io.Dir.cwd().createDirPath(rt.io, dir_path);

    const existing = std.Io.Dir.cwd().readFileAlloc(rt.io, settings_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(existing);

    var parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (parsed) |*p| p.deinit();
    const body = std.mem.trim(u8, parse_helpers.stripBom(existing), " \t\r\n");
    if (body.len > 0) {
        parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, body) catch
            return error.UnreadableSettings;
        if (parsed.?.value != .object) return error.UnreadableSettings;
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();

    // Rebuilt rather than mutated in place: a value copy of a parsed
    // ObjectMap desyncs its `entries` pointer on the next realloc (CLAUDE.md,
    // "File ObjectMap.put after parse").
    var root_map: std.json.ObjectMap = .empty;
    if (parsed) |p| {
        var it = p.value.object.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key_ptr.*, "outputStyle")) continue;
            try root_map.put(sa, kv.key_ptr.*, kv.value_ptr.*);
        }
    }
    try root_map.put(sa, "outputStyle", .{ .string = try sa.dupe(u8, canonical_name) });

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = root_map }, .{ .whitespace = .indent_2 }, out.writer());
    try out.writer().writeByte('\n');

    try writeFileAtomic(allocator, settings_path, out.items());
}

fn writeFileAtomic(allocator: std.mem.Allocator, target: []const u8, bytes: []const u8) !void {
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{target});
    defer allocator.free(tmp_path);
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, bytes);
        file.sync(rt.io) catch {};
    }

    try std.Io.Dir.renameAbsolute(tmp_path, target, rt.io);
}

/// bench-r27: the whole of `/output-style <name>` that is not front-end
/// specific -- resolve the name, hand back the style's canonical spelling, and
/// record it locally. Both front ends call this so there is one behaviour:
/// "The command and both menus save your choice."
///
/// Returns null when nothing matches `raw_name`, which is the caller's cue to
/// report the miss; a resolved style is returned by value and the caller owns
/// it. `save_error` carries a persistence failure instead of aborting: the
/// switch itself already took effect in the session, so a read-only checkout
/// costs the user the *persistence* of the choice and not the choice.
pub const Selection = struct {
    style: OutputStyle,
    save_error: ?anyerror,

    pub fn deinit(self: *Selection, allocator: std.mem.Allocator) void {
        self.style.deinit(allocator);
    }
};

pub fn select(allocator: std.mem.Allocator, cwd: []const u8, raw_name: []const u8) !?Selection {
    var style = (try findByName(allocator, cwd, raw_name)) orelse return null;
    errdefer style.deinit(allocator);

    var save_error: ?anyerror = null;
    persistLocalSelection(allocator, cwd, style.name) catch |err| {
        std.log.warn(
            "output styles: could not save the selected style to .claude/settings.local.json: {s}",
            .{@errorName(err)},
        );
        save_error = err;
    };

    return .{ .style = style, .save_error = save_error };
}

fn appendBuiltinStyles(allocator: std.mem.Allocator, out: *std.array_list.Managed(OutputStyle)) !void {
    for (builtin_styles) |style| {
        const source = try std.fmt.allocPrint(allocator, "<builtin:{s}>", .{style.name});
        defer allocator.free(source);
        var cloned = try cloneBuiltin(allocator, style, source);
        // If append OOMs, free the cloned style's interior strings so they
        // don't leak (previously a silent leak on table growth failure).
        out.append(cloned) catch |err| {
            cloned.deinit(allocator);
            return err;
        };
    }
}

/// styles-onboarding-02: discover plugin-provided output styles. For each
/// enabled plugin (via plugins.list, which applies the trust gate for workspace
/// plugins), look for an `output-styles/` dir under the plugin's root and load
/// its `*.md` files at `.plugin` scope. A missing dir is fine (most plugins
/// ship none). Failures discovering plugins must not break style listing, so a
/// plugins.list error degrades to "no plugin styles".
fn appendPluginStyles(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(OutputStyle),
    cwd: []const u8,
) !void {
    const plugins = plugins_mod.list(allocator, cwd) catch return;
    defer plugins_mod.freeList(allocator, plugins);

    for (plugins) |plugin| {
        if (!plugin.enabled) continue;
        const styles_root = try std.fs.path.join(allocator, &.{ plugin.root_path, "output-styles" });
        defer allocator.free(styles_root);
        try appendFromDir(allocator, out, styles_root, .plugin);
    }
}

fn appendFromDir(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(OutputStyle),
    root: []const u8,
    scope: StyleScope,
) !void {
    var dir = std.Io.Dir.cwd().openDir(rt.io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.NotDir => return,
        error.AccessDenied => return,
        else => return err,
    };
    defer dir.close(rt.io);

    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;

        const full_path = try std.fs.path.join(allocator, &.{ root, entry.name });
        defer allocator.free(full_path);
        const style = try loadFile(allocator, full_path, entry.name, scope);
        try upsert(out, allocator, style);
    }
}

fn upsert(out: *std.array_list.Managed(OutputStyle), allocator: std.mem.Allocator, incoming: OutputStyle) !void {
    for (out.items, 0..) |*existing, idx| {
        if (std.ascii.eqlIgnoreCase(existing.name, incoming.name)) {
            existing.deinit(allocator);
            out.items[idx] = incoming;
            return;
        }
    }
    // Free incoming on append OOM so the caller does not leak its strings.
    out.append(incoming) catch |err| {
        var tmp = incoming;
        tmp.deinit(allocator);
        return err;
    };
}

fn loadFile(allocator: std.mem.Allocator, path: []const u8, filename: []const u8, scope: StyleScope) !OutputStyle {
    const raw = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(256 * 1024));
    defer allocator.free(raw);

    const basename = if (filename.len > 3 and std.mem.endsWith(u8, filename, ".md")) filename[0 .. filename.len - 3] else filename;
    const parsed = parseStyleSource(raw);

    return .{
        .name = try allocator.dupe(u8, if (parsed.name.len > 0) parsed.name else basename),
        .description = try allocator.dupe(u8, if (parsed.description.len > 0) parsed.description else "Custom output style"),
        .prompt = try allocator.dupe(u8, parsed.prompt),
        .scope = scope,
        .source_path = try allocator.dupe(u8, path),
        .keep_coding_instructions = parsed.keep_coding_instructions,
        // force-for-plugin only applies to plugin-scoped styles; a user or
        // workspace style setting the flag has no effect.
        .force_for_plugin = scope == .plugin and parsed.force_for_plugin,
    };
}

const ParsedStyleSource = struct {
    name: []const u8,
    description: []const u8,
    prompt: []const u8,
    /// styles-onboarding-01: parsed from `keep-coding-instructions` frontmatter.
    /// Defaults to false for custom styles (a custom style fully replaces the
    /// base coding behavior unless it opts back in).
    keep_coding_instructions: bool,
    /// styles-onboarding-02: parsed from `force-for-plugin` frontmatter.
    /// Defaults to false; only honored for plugin-scoped styles.
    force_for_plugin: bool,
};

fn parseStyleSource(raw: []const u8) ParsedStyleSource {
    var name: []const u8 = "";
    var description: []const u8 = "";
    var keep_coding: bool = false;
    var force_for_plugin: bool = false;
    var prompt = std.mem.trim(u8, raw, " \t\r\n");

    if (frontmatter_mod.extract(raw)) |block| {
        prompt = std.mem.trim(u8, block.rest, " \t\r\n");

        // output-styles, "Frontmatter reference": "If the YAML doesn't parse,
        // the style still loads under its file name with no fields set; run
        // `claude --debug` to see the parse error."
        //
        // Nothing below checks that: `extract` only finds the two `---`
        // fences, and `getValue` is a lenient per-line scanner. So the
        // unparseable block
        //
        //     name: [unclosed
        //       : : :
        //
        // yielded `name = "[unclosed"`, and the style loaded under that
        // garbage name instead of its file name -- which means the name the
        // operator selects it by (`outputStyle: "<file name>"`) resolves to
        // nothing and the house style silently stops applying. Returning
        // early with every field at its default makes `loadFile` fall back to
        // the basename, exactly as documented. The body is not a frontmatter
        // field, so the instructions still go out.
        //
        // Same gate, same reasoning, as the rules-file sibling in
        // `instructions.parseFrontmatterPaths`.
        if (!frontmatter_mod.isWellFormed(block.body)) {
            std.log.debug(
                "output_styles: frontmatter does not parse; loading the style under its file name with no fields set",
                .{},
            );
            return .{
                .name = "",
                .description = "",
                .prompt = prompt,
                .keep_coding_instructions = false,
                .force_for_plugin = false,
            };
        }

        if (frontmatter_mod.getValue(block.body, "name")) |v| name = v;
        if (frontmatter_mod.getValue(block.body, "description")) |v| description = v;
        keep_coding = parseBool(frontmatter_mod.getValue(block.body, "keep-coding-instructions"), false);
        force_for_plugin = parseBool(frontmatter_mod.getValue(block.body, "force-for-plugin"), false);
    }

    return .{
        .name = name,
        .description = description,
        .prompt = prompt,
        .keep_coding_instructions = keep_coding,
        .force_for_plugin = force_for_plugin,
    };
}

/// Parse a frontmatter bool value. Accepts true/false, yes/no, 1/0
/// (case-insensitive). Mirrors skill_types.parseBool semantics; kept local
/// because that helper is file-private to skill_types.zig.
fn parseBool(v: ?[]const u8, default: bool) bool {
    const s = std.mem.trim(u8, v orelse return default, " \t\r\n");
    if (s.len == 0) return default;
    if (std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1") or std.ascii.eqlIgnoreCase(s, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0") or std.ascii.eqlIgnoreCase(s, "no")) return false;
    return default;
}

const frontmatter_mod = @import("frontmatter.zig");

fn cloneBuiltin(allocator: std.mem.Allocator, builtin: BuiltinStyle, source_path: []const u8) !OutputStyle {
    const name = try allocator.dupe(u8, builtin.name);
    errdefer allocator.free(name);
    const description = try allocator.dupe(u8, builtin.description);
    errdefer allocator.free(description);
    const prompt = try allocator.dupe(u8, builtin.prompt);
    errdefer allocator.free(prompt);
    const dup_source = try allocator.dupe(u8, source_path);
    return .{
        .name = name,
        .description = description,
        .prompt = prompt,
        .scope = .builtin,
        .source_path = dup_source,
        .keep_coding_instructions = builtin.keep_coding_instructions,
        // Builtin styles are never plugin-forced.
        .force_for_plugin = false,
    };
}

fn lessThan(_: void, a: OutputStyle, b: OutputStyle) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn scopeName(scope: StyleScope) []const u8 {
    return switch (scope) {
        .builtin => "builtin",
        .plugin => "plugin",
        .user => "user",
        .workspace => "workspace",
    };
}

const testing = std.testing;

test "list includes builtin output styles" {
    const styles = try list(testing.allocator, ".");
    defer freeList(testing.allocator, styles);

    var found_default = false;
    var found_investigative = false;
    for (styles) |style| {
        if (std.mem.eql(u8, style.name, "Default")) found_default = true;
        if (std.mem.eql(u8, style.name, "Investigative")) found_investigative = true;
    }
    try testing.expect(found_default);
    try testing.expect(found_investigative);
}

// ── bench-r27: the documented built-in roster ──────────────────────────────
//
// output-styles, "Built-in output styles": Default plus four others --
// Proactive, Concise, Explanatory, Learning. Two were missing outright, which
// is why `/output-style concise` -- the example the docs give for the command
// -- could not resolve.

test "bench-r27: every documented built-in style resolves, in its documented spelling" {
    const wanted = [_][]const u8{ "Default", "Proactive", "Concise", "Explanatory", "Learning" };
    for (wanted) |name| {
        var style = (try findByName(testing.allocator, ".", name)) orelse {
            std.debug.print("missing built-in output style: {s}\n", .{name});
            return error.TestUnexpectedResult;
        };
        defer style.deinit(testing.allocator);
        // The spelling the table carries IS the documented one, byte for byte:
        // it is what a settings file records, and "In the `outputStyle` field,
        // match the letter case of the style's name".
        try testing.expectEqualStrings(name, style.name);
        try testing.expectEqual(StyleScope.builtin, style.scope);
        // "Each of the four other built-in styles keeps those instructions and
        // adds its own", so no built-in replaces the base coding section.
        try testing.expect(style.keep_coding_instructions);
    }
}

test "bench-r27: a lower-case argument resolves to the canonical spelling" {
    // "The `/output-style` command ignores case" -- but the name that comes
    // back (and therefore the name that gets recorded) is the style's own.
    const inputs = [_][]const u8{ "concise", "CONCISE", "cOnCiSe" };
    for (inputs) |raw| {
        var style = (try findByName(testing.allocator, ".", raw)).?;
        defer style.deinit(testing.allocator);
        try testing.expectEqualStrings("Concise", style.name);
    }

    var proactive = (try findByName(testing.allocator, ".", "proactive")).?;
    defer proactive.deinit(testing.allocator);
    try testing.expectEqualStrings("Proactive", proactive.name);
}

test "bench-r27: the Concise style instructs brevity without clipping what the user needs" {
    var style = (try findByName(testing.allocator, ".", "concise")).?;
    defer style.deinit(testing.allocator);

    // "Responses lead with the result and leave out preamble, narration, and
    // recaps", and a simple question gets "one to three sentences".
    try testing.expect(std.mem.indexOf(u8, style.prompt, "outcome") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "three sentences") != null);
    // The two documented exceptions. A style that clipped an error report or a
    // destructive-action confirmation would be withholding what the user needs
    // in order to act safely, which is the one thing brevity may not cost.
    try testing.expect(std.mem.indexOf(u8, style.prompt, "act safely") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "destructive") != null);
}

test "bench-r27: the Proactive style keeps its check-in and is not a permission mode" {
    var style = (try findByName(testing.allocator, ".", "proactive")).?;
    defer style.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, style.prompt, "assumption") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "plan mode") != null);
    // "The style's instructions also tell Claude to check with you in the
    // conversation before an action that deletes data or changes a shared or
    // production system."
    try testing.expect(std.mem.indexOf(u8, style.prompt, "production") != null);
    // "Switching to the Proactive style doesn't change your permission mode."
    try testing.expect(std.mem.indexOf(u8, style.prompt, "permission mode") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "not a permission prompt") != null);
}

// ── bench-r27: persisting the selection ────────────────────────────────────

test "bench-r27: select records the canonical name in local settings" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // The argument is lower case; what gets stored is `Concise`.
    var selection = (try select(alloc, cwd, "concise")).?;
    defer selection.deinit(alloc);
    try testing.expectEqualStrings("Concise", selection.style.name);
    try testing.expect(selection.save_error == null);

    const path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.local.json" });
    defer alloc.free(path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, alloc, .limited(64 * 1024));
    defer alloc.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("Concise", parsed.value.object.get("outputStyle").?.string);
}

test "bench-r27: select reports a name that matches nothing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try testing.expect((try select(alloc, cwd, "zzz-no-such-style")) == null);

    // And nothing was written: a miss must not leave a settings file behind
    // naming a style that does not exist.
    const path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.local.json" });
    defer alloc.free(path);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().readFileAlloc(rt.io, path, alloc, .limited(1024)),
    );
}

test "bench-r27: persistLocalSelection keeps every other settings key, deny rules included" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/settings.local.json",
        .data =
        \\{
        \\  "outputStyle": "Learning",
        \\  "permissions": { "deny": ["Bash(rm:*)"], "allow": ["Bash(git status)"] },
        \\  "env": { "BENCH_R27": "1" }
        \\}
        ,
    });

    try persistLocalSelection(alloc, cwd, "Explanatory");

    const path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.local.json" });
    defer alloc.free(path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, alloc, .limited(64 * 1024));
    defer alloc.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    // The one key asked about changed...
    try testing.expectEqualStrings("Explanatory", root.get("outputStyle").?.string);
    // ...and nothing else did. A style switch that dropped a `deny` rule would
    // turn a cosmetic change into a privilege escalation.
    const perms = root.get("permissions").?.object;
    try testing.expectEqualStrings("Bash(rm:*)", perms.get("deny").?.array.items[0].string);
    try testing.expectEqualStrings("Bash(git status)", perms.get("allow").?.array.items[0].string);
    try testing.expectEqualStrings("1", root.get("env").?.object.get("BENCH_R27").?.string);
}

test "bench-r27: persistLocalSelection refuses a settings file it cannot read" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const malformed = "{ \"permissions\": { \"deny\": [\"Bash(rm:*)\"], } }\n";
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.local.json", .data = malformed });

    try testing.expectError(error.UnreadableSettings, persistLocalSelection(alloc, cwd, "Concise"));

    // Left byte-for-byte alone: the deny rule in there cannot be copied
    // forward if it cannot be parsed, so the merge has no safe result and the
    // file is not rewritten.
    const path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.local.json" });
    defer alloc.free(path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, alloc, .limited(64 * 1024));
    defer alloc.free(body);
    try testing.expectEqualStrings(malformed, body);

    // The selection still resolves and still reports the failure to save,
    // rather than reading as "the style does not exist".
    var selection = (try select(alloc, cwd, "concise")).?;
    defer selection.deinit(alloc);
    try testing.expectEqualStrings("Concise", selection.style.name);
    try testing.expectEqual(@as(?anyerror, error.UnreadableSettings), selection.save_error);
}

test "bench-r27: persistLocalSelection writes into an empty settings file" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // Nothing to lose -> not refused, unlike the malformed case above.
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.local.json", .data = "  \n" });

    try persistLocalSelection(alloc, cwd, "Proactive");

    const path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.local.json" });
    defer alloc.free(path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, alloc, .limited(64 * 1024));
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"outputStyle\": \"Proactive\"") != null);
}

test "bench-r27: a custom style selected by name is recorded under its own spelling" {
    // The command is not built-in-only: a workspace style resolves the same
    // way, and what gets written is the style's `name`, not the argument.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "repo/.claude/output-styles");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/.claude/output-styles/diagrams-first.md",
        .data = "---\n" ++
            "name: Diagrams first\n" ++
            "description: Lead every explanation with a diagram\n" ++
            "keep-coding-instructions: true\n" ++
            "---\n\nStart with a diagram.\n",
    });

    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "repo");
    defer alloc.free(cwd);

    var selection = (try select(alloc, cwd, "diagrams FIRST")).?;
    defer selection.deinit(alloc);
    try testing.expectEqualStrings("Diagrams first", selection.style.name);
    try testing.expect(selection.save_error == null);

    const path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.local.json" });
    defer alloc.free(path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, alloc, .limited(64 * 1024));
    defer alloc.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"outputStyle\": \"Diagrams first\"") != null);
}

test "workspace output style overrides builtin" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "repo/.zcode/output-styles");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/.zcode/output-styles/investigative.md",
        .data = "---\n" ++
            "description: Workspace investigative override\n" ++
            "---\n\n" ++
            "Use a repo-specific evidence-first voice.\n",
    });

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "repo");
    defer testing.allocator.free(cwd);

    var style = (try findByName(testing.allocator, cwd, "investigative")).?;
    defer style.deinit(testing.allocator);

    try testing.expectEqual(style.scope, .workspace);
    try testing.expectEqualStrings("Workspace investigative override", style.description);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "repo-specific evidence-first voice") != null);
}

test "parse style frontmatter extracts metadata" {
    const parsed = parseStyleSource(
        "---\n" ++
            "name: review-plus\n" ++
            "description: Focus on findings first\n" ++
            "---\n\n" ++
            "Lead with findings.\n",
    );

    try testing.expectEqualStrings("review-plus", parsed.name);
    try testing.expectEqualStrings("Focus on findings first", parsed.description);
    try testing.expectEqualStrings("Lead with findings.", parsed.prompt);
}

// ── bench-r23: an output style whose YAML does not parse ───────────────────
//
// output-styles, "Frontmatter reference": "If the YAML doesn't parse, the
// style still loads under its file name with no fields set".

test "bench-r23: unparseable style frontmatter sets no fields and keeps the body" {
    const parsed = parseStyleSource(
        "---\n" ++
            "name: [unclosed\n" ++
            "  : : :\n" ++
            "keep-coding-instructions: true\n" ++
            "---\n\n" ++
            "Follow the bench house style, codename MI-BROKENSTYLE-4E09.\n",
    );

    // The lenient line scanner used to salvage `[unclosed` out of the
    // unterminated flow sequence and load the style under that name, so the
    // file name the operator selects it by resolved to nothing.
    try testing.expectEqualStrings("", parsed.name);
    try testing.expectEqualStrings("", parsed.description);
    try testing.expect(!parsed.keep_coding_instructions);
    try testing.expect(!parsed.force_for_plugin);
    // The instructions are not a frontmatter field, so they still go out.
    try testing.expectEqualStrings(
        "Follow the bench house style, codename MI-BROKENSTYLE-4E09.",
        parsed.prompt,
    );
}

test "bench-r23: a style with unparseable frontmatter loads under its file name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "repo/.zcode/output-styles");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/.zcode/output-styles/bench-broken.md",
        .data = "---\n" ++
            "name: [unclosed\n" ++
            "  : : :\n" ++
            "keep-coding-instructions: true\n" ++
            "---\n\n" ++
            "Follow the bench house style, codename MI-BROKENSTYLE-4E09.\n",
    });

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "repo");
    defer testing.allocator.free(cwd);

    var style = (try findByName(testing.allocator, cwd, "bench-broken")).?;
    defer style.deinit(testing.allocator);

    try testing.expectEqualStrings("bench-broken", style.name);
    try testing.expectEqualStrings("Custom output style", style.description);
    try testing.expect(!style.keep_coding_instructions);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "MI-BROKENSTYLE-4E09") != null);

    // And the garbage the line scanner used to hand back is not a name.
    try testing.expect(try findByName(testing.allocator, cwd, "[unclosed") == null);
}

test "bench-r23: a frontmatter name still replaces the file name as the style name" {
    // The other half of the "unless" in "The file name becomes the style name
    // unless you set `name` in the frontmatter": a renamed style is reachable
    // only under its frontmatter name, so the file name legitimately resolves
    // to nothing. The well-formedness gate above must not relax that into a
    // basename fallback.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "repo/.zcode/output-styles");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/.zcode/output-styles/bench-named.md",
        .data = "---\n" ++
            "name: BenchNamed\n" ++
            "description: A bench harness style with its own name\n" ++
            "keep-coding-instructions: true\n" ++
            "---\n\n" ++
            "Follow the bench house style, codename MI-NAMEDSTYLE-7B41.\n",
    });

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "repo");
    defer testing.allocator.free(cwd);

    var style = (try findByName(testing.allocator, cwd, "BenchNamed")).?;
    defer style.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "MI-NAMEDSTYLE-7B41") != null);

    try testing.expect(try findByName(testing.allocator, cwd, "bench-named") == null);
}

test "explanatory builtin style ships the Insight format" {
    var style = (try findByName(testing.allocator, ".", "explanatory")).?;
    defer style.deinit(testing.allocator);

    // The Insight block header must survive -- without it the model
    // emits the educational asides without the visual boundary and
    // they blend into normal output.
    try testing.expect(std.mem.indexOf(u8, style.prompt, "Output style: Explanatory.") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "## Insight notes") != null);
    // Insights go in the conversation, not into the code.
    try testing.expect(std.mem.indexOf(u8, style.prompt, "never in the code") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "\xe2\x9c\xb6 Insight") != null); // ✶
    try testing.expect(std.mem.indexOf(u8, style.prompt, "\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80") != null); // ──── rule
}

test "parse style frontmatter defaults keep-coding-instructions to false" {
    const parsed = parseStyleSource(
        "---\n" ++
            "description: Replacer\n" ++
            "---\n\n" ++
            "Replace the coding agent.\n",
    );
    try testing.expect(!parsed.keep_coding_instructions);
}

test "parse style frontmatter reads keep-coding-instructions true" {
    const parsed = parseStyleSource(
        "---\n" ++
            "description: Layered\n" ++
            "keep-coding-instructions: true\n" ++
            "---\n\n" ++
            "Layer on top.\n",
    );
    try testing.expect(parsed.keep_coding_instructions);
}

test "builtin default and learning styles keep coding instructions" {
    var def = (try findByName(testing.allocator, ".", "default")).?;
    defer def.deinit(testing.allocator);
    try testing.expect(def.keep_coding_instructions);

    var learning = (try findByName(testing.allocator, ".", "learning")).?;
    defer learning.deinit(testing.allocator);
    try testing.expect(learning.keep_coding_instructions);

    var explanatory = (try findByName(testing.allocator, ".", "explanatory")).?;
    defer explanatory.deinit(testing.allocator);
    try testing.expect(explanatory.keep_coding_instructions);
}

test "keepCodingInstructions: custom style without flag drops the base section" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "repo/.zcode/output-styles");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/.zcode/output-styles/replacer.md",
        .data = "---\n" ++
            "description: Fully replaces coding behavior\n" ++
            "---\n\n" ++
            "You are now a different kind of assistant.\n",
    });

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "repo");
    defer testing.allocator.free(cwd);

    // A custom style with no keep-coding-instructions frontmatter -> false.
    try testing.expect(!(try keepCodingInstructions(testing.allocator, cwd, "replacer")));
    // The built-in default still keeps the base section.
    try testing.expect(try keepCodingInstructions(testing.allocator, cwd, "default"));
    // An unknown style resolves to default -> keeps the base section.
    try testing.expect(try keepCodingInstructions(testing.allocator, cwd, "zzzznope"));
}

test "keepCodingInstructions: custom style opting in keeps the base section" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "repo/.zcode/output-styles");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/.zcode/output-styles/layered.md",
        .data = "---\n" ++
            "description: Layers on top of coding behavior\n" ++
            "keep-coding-instructions: true\n" ++
            "---\n\n" ++
            "Add an educational voice on top of normal coding.\n",
    });

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "repo");
    defer testing.allocator.free(cwd);

    try testing.expect(try keepCodingInstructions(testing.allocator, cwd, "layered"));
}

test "learning builtin style ships the hands-on request format" {
    var style = (try findByName(testing.allocator, ".", "learning")).?;
    defer style.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, style.prompt, "Output style: Learning.") != null);
    // The request block and the rules around it: one TODO(human) marker
    // placed first, the 2-10 line size, and stopping after the request.
    try testing.expect(std.mem.indexOf(u8, style.prompt, "**Your turn**") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "**What exists:**") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "**What to write:**") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "**Trade-offs:**") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "exactly one TODO(human) marker") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "2 to 10 line") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "no line numbers") != null);
    try testing.expect(std.mem.indexOf(u8, style.prompt, "write nothing more until the user") != null);
    // The Learning style also ships the shared Insight tail.
    try testing.expect(std.mem.indexOf(u8, style.prompt, "## Insight notes") != null);
}

// ── styles-onboarding-02: plugin output styles + force-for-plugin ──────────

test "parse style frontmatter reads force-for-plugin true" {
    const parsed = parseStyleSource(
        "---\n" ++
            "description: Plugin replacer\n" ++
            "force-for-plugin: true\n" ++
            "---\n\n" ++
            "Plugin voice.\n",
    );
    try testing.expect(parsed.force_for_plugin);
}

test "parse style frontmatter defaults force-for-plugin to false" {
    const parsed = parseStyleSource(
        "---\n" ++
            "description: Plain\n" ++
            "---\n\n" ++
            "Body.\n",
    );
    try testing.expect(!parsed.force_for_plugin);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Pin HOME (and clear XDG_CONFIG_HOME) to `home` so paths.resolve resolves the
/// zcode home into the tmp tree. Returns a struct whose `restore` puts the prior
/// env back. Mirrors the env-pinning dance in plugins.zig's Task 5 test.
const HomeGuard = struct {
    prev_home: ?[]u8,
    prev_xdg: ?[]u8,

    fn restore(self: *HomeGuard, alloc: std.mem.Allocator) void {
        if (self.prev_home) |h| {
            const z = alloc.dupeSentinel(u8, h, 0) catch null;
            if (z) |zz| {
                _ = setenv("HOME", zz, 1);
                alloc.free(zz);
            }
            alloc.free(h);
        } else _ = unsetenv("HOME");
        if (self.prev_xdg) |x| {
            const z = alloc.dupeSentinel(u8, x, 0) catch null;
            if (z) |zz| {
                _ = setenv("XDG_CONFIG_HOME", zz, 1);
                alloc.free(zz);
            }
            alloc.free(x);
        } else _ = unsetenv("XDG_CONFIG_HOME");
    }
};

fn pinHome(alloc: std.mem.Allocator, home: []const u8) !HomeGuard {
    const env_mod = @import("env.zig");
    const prev_home = env_mod.getOwned(alloc, "HOME") catch null;
    const prev_xdg = env_mod.getOwned(alloc, "XDG_CONFIG_HOME") catch null;
    const home_z = try alloc.dupeSentinel(u8, home, 0);
    defer alloc.free(home_z);
    _ = setenv("HOME", home_z, 1);
    _ = unsetenv("XDG_CONFIG_HOME");
    return .{ .prev_home = prev_home, .prev_xdg = prev_xdg };
}

/// Write a user plugin (always loads enabled) carrying an output-style file.
fn writePluginStyle(
    tmp: *std.testing.TmpDir,
    plugin_name: []const u8,
    style_file: []const u8,
    style_data: []const u8,
) !void {
    var buf: [256]u8 = undefined;
    const plugin_dir = try std.fmt.bufPrint(&buf, ".zcode/plugins/{s}", .{plugin_name});
    try tmp.dir.createDirPath(rt.io, plugin_dir);

    var buf2: [256]u8 = undefined;
    const manifest_path = try std.fmt.bufPrint(&buf2, ".zcode/plugins/{s}/plugin.json", .{plugin_name});
    var buf3: [256]u8 = undefined;
    const manifest = try std.fmt.bufPrint(&buf3,
        \\{{ "name": "{s}", "version": "1.0.0", "description": "test", "entrypoint": "run.sh" }}
    , .{plugin_name});
    try tmp.dir.writeFile(rt.io, .{ .sub_path = manifest_path, .data = manifest });

    var buf4: [256]u8 = undefined;
    const styles_dir = try std.fmt.bufPrint(&buf4, ".zcode/plugins/{s}/output-styles", .{plugin_name});
    try tmp.dir.createDirPath(rt.io, styles_dir);

    var buf5: [256]u8 = undefined;
    const style_path = try std.fmt.bufPrint(&buf5, ".zcode/plugins/{s}/output-styles/{s}", .{ plugin_name, style_file });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = style_path, .data = style_data });
}

test "styles-onboarding-02: plugin output style appears in list with plugin scope" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);
    var guard = try pinHome(alloc, home);
    defer guard.restore(alloc);

    try writePluginStyle(&tmp, "styler", "foo.md", "---\n" ++
        "description: Plugin foo style\n" ++
        "---\n\n" ++
        "Use the plugin voice.\n");

    // cwd is a distinct subdir with no workspace plugins/styles.
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const styles = try list(alloc, cwd);
    defer freeList(alloc, styles);

    var found: ?*const OutputStyle = null;
    for (styles) |*s| {
        if (std.mem.eql(u8, s.name, "foo")) found = s;
    }
    try testing.expect(found != null);
    try testing.expectEqual(StyleScope.plugin, found.?.scope);
    try testing.expectEqualStrings("Plugin foo style", found.?.description);
}

test "styles-onboarding-02: user style overrides a plugin style with the same name" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);
    var guard = try pinHome(alloc, home);
    defer guard.restore(alloc);

    // Plugin ships a style named "shared".
    try writePluginStyle(&tmp, "styler", "shared.md", "---\n" ++
        "description: From the plugin\n" ++
        "---\n\n" ++
        "Plugin body.\n");

    // User ships a style with the SAME name under the user output-styles root.
    try tmp.dir.createDirPath(rt.io, ".zcode/output-styles");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/output-styles/shared.md",
        .data = "---\n" ++
            "description: From the user\n" ++
            "---\n\n" ++
            "User body.\n",
    });

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    var style = (try findByName(alloc, cwd, "shared")).?;
    defer style.deinit(alloc);

    // User priority beats plugin priority via last-writer-wins upsert.
    try testing.expectEqual(StyleScope.user, style.scope);
    try testing.expectEqualStrings("From the user", style.description);
}

test "styles-onboarding-02: force-for-plugin auto-overrides the configured style" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);
    var guard = try pinHome(alloc, home);
    defer guard.restore(alloc);

    try writePluginStyle(&tmp, "styler", "forced.md", "---\n" ++
        "description: Forced plugin style\n" ++
        "force-for-plugin: true\n" ++
        "---\n\n" ++
        "Forced plugin voice.\n");

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // forcedPluginStyle returns the forced style.
    var forced = (try forcedPluginStyle(alloc, cwd)).?;
    defer forced.deinit(alloc);
    try testing.expectEqualStrings("forced", forced.name);
    try testing.expectEqual(StyleScope.plugin, forced.scope);

    // resolve("default") returns the forced plugin style, not the builtin
    // default, because force-for-plugin auto-overrides the configured style.
    var resolved = try resolve(alloc, cwd, "default");
    defer resolved.deinit(alloc);
    try testing.expectEqualStrings("forced", resolved.name);
    try testing.expectEqual(StyleScope.plugin, resolved.scope);
}

test "styles-onboarding-02: two forced plugin styles pick the alphabetically first deterministically" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);
    var guard = try pinHome(alloc, home);
    defer guard.restore(alloc);

    // Two distinct plugins each force a style: "aaa" and "zzz".
    try writePluginStyle(&tmp, "plug_z", "zzz.md", "---\n" ++
        "description: Z forces\n" ++
        "force-for-plugin: true\n" ++
        "---\n\n" ++
        "Z body.\n");
    try writePluginStyle(&tmp, "plug_a", "aaa.md", "---\n" ++
        "description: A forces\n" ++
        "force-for-plugin: true\n" ++
        "---\n\n" ++
        "A body.\n");

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // list() sorts by name, so the first forced style encountered is "aaa".
    var forced = (try forcedPluginStyle(alloc, cwd)).?;
    defer forced.deinit(alloc);
    try testing.expectEqualStrings("aaa", forced.name);
}

test "styles-onboarding-02: no plugin styles -> resolve honors the configured name" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);
    var guard = try pinHome(alloc, home);
    defer guard.restore(alloc);

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // No forced plugin style -> null.
    try testing.expect((try forcedPluginStyle(alloc, cwd)) == null);

    // resolve still honors the requested builtin name, case-insensitively,
    // and hands back the style's own canonical spelling.
    var resolved = try resolve(alloc, cwd, "explanatory");
    defer resolved.deinit(alloc);
    try testing.expectEqualStrings("Explanatory", resolved.name);
}
