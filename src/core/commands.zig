const std = @import("std");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const paths = @import("paths.zig");
const arg_sub = @import("argument_substitution.zig");
const display_safe = @import("display_safe.zig");
const skill_types = @import("skill_types.zig");
const frontmatter = @import("frontmatter.zig");
const command_namespace = @import("command_namespace.zig");
const path_safety = @import("path_safety.zig");
const shell_refs = @import("command_shell_refs.zig");
const bare_mode = @import("bare_mode.zig");
const restricted_mode = @import("restricted_mode.zig");

pub const CommandScope = enum {
    user,
    workspace,
};

/// Mirror of SkillContext so custom commands can carry the same execution-mode
/// field as skills (inline vs fork). Aliased here so callers do not have to
/// reach into skill_types for a command field.
pub const CommandContext = skill_types.SkillContext;

pub const CommandSpec = struct {
    name: []u8,
    scope: CommandScope,
    path: []u8,
    description: []u8,
    /// Frontmatter-stripped body (the template the model receives). When the
    /// file has no frontmatter this is the whole file.
    prompt: []u8,
    /// `argument-hint` frontmatter; empty when absent. Gray typeahead hint.
    argument_hint: []u8,
    /// Tools auto-allowed while the command runs (`allowed-tools`).
    allowed_tools: [][]u8,
    /// Named argument slots for `$foo` substitution (`arguments` frontmatter).
    arg_names: [][]u8,
    /// Per-command model override; empty = inherit from session.
    model: []u8,
    /// `when-to-use` frontmatter; empty when absent.
    when_to_use: []u8,
    /// Per-command agent override; empty = inherit.
    agent: []u8,
    /// Glob patterns gating visibility (`paths` frontmatter).
    paths: [][]u8,
    user_invocable: bool,
    disable_model_invocation: bool,
    version: []u8,
    context: CommandContext,

    pub fn deinit(self: *CommandSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);
        allocator.free(self.description);
        allocator.free(self.prompt);
        allocator.free(self.argument_hint);
        allocator.free(self.model);
        allocator.free(self.when_to_use);
        allocator.free(self.agent);
        allocator.free(self.version);
        skill_types.freeStrList(allocator, self.allowed_tools);
        skill_types.freeStrList(allocator, self.arg_names);
        skill_types.freeStrList(allocator, self.paths);
    }
};

fn dupeStrList(allocator: std.mem.Allocator, items: []const []const u8) ![][]u8 {
    const out = try allocator.alloc([]u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (items, 0..) |s, i| {
        out[i] = try allocator.dupe(u8, s);
        filled = i + 1;
    }
    return out;
}

/// Deep-copy a CommandSpec. Mirrors skill_types.clone so a partial-free bug on
/// error is impossible (every owned field is allocated through the errdefer
/// chain in dupeStrList / the field-by-field dupes below).
fn cloneSpec(allocator: std.mem.Allocator, command: *const CommandSpec) !CommandSpec {
    const name = try allocator.dupe(u8, command.name);
    errdefer allocator.free(name);
    const path = try allocator.dupe(u8, command.path);
    errdefer allocator.free(path);
    const description = try allocator.dupe(u8, command.description);
    errdefer allocator.free(description);
    const prompt = try allocator.dupe(u8, command.prompt);
    errdefer allocator.free(prompt);
    const argument_hint = try allocator.dupe(u8, command.argument_hint);
    errdefer allocator.free(argument_hint);
    const model = try allocator.dupe(u8, command.model);
    errdefer allocator.free(model);
    const when_to_use = try allocator.dupe(u8, command.when_to_use);
    errdefer allocator.free(when_to_use);
    const agent = try allocator.dupe(u8, command.agent);
    errdefer allocator.free(agent);
    const version = try allocator.dupe(u8, command.version);
    errdefer allocator.free(version);
    const allowed_tools = try dupeStrList(allocator, command.allowed_tools);
    errdefer skill_types.freeStrList(allocator, allowed_tools);
    const arg_names = try dupeStrList(allocator, command.arg_names);
    errdefer skill_types.freeStrList(allocator, arg_names);
    const paths_list = try dupeStrList(allocator, command.paths);
    return .{
        .name = name,
        .scope = command.scope,
        .path = path,
        .description = description,
        .prompt = prompt,
        .argument_hint = argument_hint,
        .allowed_tools = allowed_tools,
        .arg_names = arg_names,
        .model = model,
        .when_to_use = when_to_use,
        .agent = agent,
        .paths = paths_list,
        .user_invocable = command.user_invocable,
        .disable_model_invocation = command.disable_model_invocation,
        .version = version,
        .context = command.context,
    };
}

pub fn scopeName(scope: CommandScope) []const u8 {
    return switch (scope) {
        .user => "user",
        .workspace => "workspace",
    };
}

pub fn list(allocator: std.mem.Allocator, cwd: []const u8) ![]CommandSpec {
    var out = std.array_list.Managed(CommandSpec).init(allocator);
    // NOT `freeList(allocator, out.items)`: see agents.zig:list -- freeing
    // a slice sized to `.items.len` against an allocation sized to
    // `.capacity` panics ("Invalid free") once the list has grown past its
    // first append and a later entry (e.g. corrupt command frontmatter)
    // errors out.
    errdefer {
        for (out.items) |*command| command.deinit(allocator);
        out.deinit();
    }

    // `--bare` skips custom-command auto-discovery (public docs, "Start
    // faster with bare mode"). Every source below is a disk scan of a
    // user/workspace/`.claude` commands directory; zcode's own built-in slash
    // commands do not come from here, so none of them are affected.
    //
    // `--restricted` skips the same scans, and for a sharper reason than bare
    // mode has: a custom command's body can carry a `!`-prefixed shell
    // preamble that runs before the model sees anything
    // (`core/command_shell_refs.zig`), so `<cwd>/.claude/commands/*.md` in an
    // evaluated checkout is executable content the lockdown must not load.
    // See `core/restricted_mode.zig`.
    //
    // `appendPluginCommands` is the one thing that still runs under both
    // flags, and it is not a carve-out here: `plugins.list()` has its own
    // bare/restricted gate, which drops the three *installed* roots and keeps
    // only the `--plugin-dir`/`--plugin-url` ones, because the docs name a
    // flag as the way to load a plugin in bare mode. Returning before this
    // call would make that promise empty -- a `--bare --plugin-dir foo` run
    // would load a plugin whose commands were dropped. Identical shape to
    // `skills.listWithTouched`'s `appendPluginSkills` gate.
    if (bare_mode.skipsDiscovery() or
        restricted_mode.skipsWorkspaceExtensions())
    {
        appendPluginCommands(allocator, &out, cwd) catch {};
        return out.toOwnedSlice();
    }

    if (userCommandsRoot(allocator)) |root| {
        defer allocator.free(root);
        try appendCommandsFromRoot(allocator, &out, root, .user);
    } else |_| {}

    const workspace_root = try paths.workspacePathAlloc(allocator, cwd, "commands");
    defer allocator.free(workspace_root);
    try appendCommandsFromRoot(allocator, &out, workspace_root, .workspace);

    // config-layout-02: also read Claude Code's command locations so a repo
    // or machine already set up for Claude Code works with zcode unchanged.
    // These are appended AFTER the zcode-native roots above: `findByName`
    // does a first-match scan over `list()`'s order, so a same-named
    // zcode-native command (already in `out`) is found first and wins,
    // matching the repo convention that the zcode-native location wins on a
    // name conflict.
    const claude_project_root = try std.fs.path.join(allocator, &.{ cwd, ".claude", "commands" });
    defer allocator.free(claude_project_root);
    try appendCommandsFromRoot(allocator, &out, claude_project_root, .workspace);

    if (paths.claudeHomePathAlloc(allocator, "commands")) |claude_user_root| {
        defer allocator.free(claude_user_root);
        try appendCommandsFromRoot(allocator, &out, claude_user_root, .user);
    } else |_| {}

    // Plugin commands: each enabled plugin may ship a `commands/` dir under
    // its root. Appended last, so a same-named project/user command still
    // wins `findByName`'s first-match scan -- though a collision is unlikely,
    // because every plugin command carries its plugin's name as a prefix.
    appendPluginCommands(allocator, &out, cwd) catch {};

    return out.toOwnedSlice();
}

/// Public docs, "Add components to a plugin" -> Commands: "Save a command at
/// `commands/<file>.md` and it becomes `/<plugin>:<file>`. A subdirectory adds
/// a segment, so `commands/db/migrate.md` is `/my-plugin:db:migrate`."
///
/// So a plugin's `commands/` directory is the SAME namespaced walk the two
/// project/user roots above already get, started one segment in: the plugin's
/// manifest name is the initial prefix, and `appendCommandsFromDir` extends it
/// per subdirectory exactly as it does for `.claude/commands/db/migrate.md`.
/// That is why this reuses the walk rather than adding a second one -- the
/// frontmatter parse, the `:`-joined naming, the depth cap and the
/// oversize-file skip are all one implementation.
///
/// The name comes from the manifest, not the directory basename, matching
/// `skills.appendPluginSkills` (a plugin in a folder called `plug` whose
/// manifest says `benchcmds` contributes `/benchcmds:...`).
///
/// Scope is mapped straight through from the plugin's own scope rather than
/// flattened to `.user`, because `renderSpec` derives the
/// `command_shell_refs.Origin` from it: a plugin discovered under
/// `<cwd>/.zcode/plugins` ships inside the repository, so a `!`-prefixed shell
/// preamble in one of its command bodies must still pass the workspace trust
/// gate. Flattening would have handed repo-supplied content the
/// `.user_installed` origin, which skips that gate.
///
/// The directory is only the DEFAULT, though. `plugins/manifest-reference`
/// lists `commands` as "Flat `.md` command files, directories of them, or an
/// object map of command name to `source` or `content`" and says it "Replaces
/// the default `commands/` scan": "If a plugin has a default folder such as
/// `commands/` and also sets the manifest key that replaces it, Claude Code
/// loads the manifest paths and not the folder." So a manifest that declares a
/// command is authoritative here and the walk below does not run for it -- see
/// `appendDeclaredPluginCommands`. A `commands` key that declares no command
/// replaces nothing (`plugins.zig`'s `parseCommands` decides which values
/// those are), so the walk still runs under it.
///
/// A disabled plugin contributes nothing. Per-plugin failures are swallowed so
/// one unreadable plugin root cannot empty the whole command listing.
fn appendPluginCommands(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(CommandSpec),
    cwd: []const u8,
) !void {
    const plugins_mod = @import("plugins.zig");
    const plugin_list = try plugins_mod.list(allocator, cwd);
    defer plugins_mod.freeList(allocator, plugin_list);

    for (plugin_list) |plugin| {
        if (!plugin.enabled) continue;
        const scope: CommandScope = switch (plugin.scope) {
            .user => .user,
            .workspace => .workspace,
        };

        // The declaration replaces the convention. This branch is taken on
        // whether the key DECLARED a command, not on whether that declaration
        // then yielded one: a manifest whose only declared path was refused
        // contributes no commands, rather than falling back to `commands/`
        // and loading the very file the refusal was about. A value that
        // declares nothing at all -- the legacy metadata array, `[]`, `null`,
        // a scalar -- is not a declaration and leaves this plugin's
        // `commands/` folder exactly where it was; `parseCommands` draws that
        // line.
        if (plugin.commands_declared) {
            appendDeclaredPluginCommands(allocator, out, &plugin, scope) catch continue;
            continue;
        }

        const commands_dir = std.fs.path.join(allocator, &.{ plugin.root_path, "commands" }) catch continue;
        defer allocator.free(commands_dir);
        appendCommandsFromDir(allocator, out, commands_dir, plugin.name, scope, 0) catch continue;
    }
}

/// Load the commands one plugin's manifest DECLARES, in both documented
/// shapes: the path forms (`"./commands/"`, `["./a.md", "./extras/"]`) and the
/// object map (`{"about": {"content": "..."}}`).
///
/// Every declared path goes through `resolveComponentPath`, so the three
/// rejection rules on `plugins/loading` apply to all of them. A refused or
/// unreadable entry drops just that command -- "the plugin loads without that
/// component" -- and the rest of the map still loads.
fn appendDeclaredPluginCommands(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(CommandSpec),
    plugin: *const @import("plugins.zig").PluginSpec,
    scope: CommandScope,
) !void {
    // Path forms: "A path names a flat `.md` command file or a directory."
    // A directory is the same namespaced walk the default `commands/` gets,
    // which is what makes `"commands": ["./commands/", "./extras/"]` (the
    // documented way to keep the default and add more) behave as documented.
    for (plugin.command_paths) |declared| {
        const resolved = resolveComponentPath(allocator, plugin.root_path, declared) catch continue;
        var resolved_owned = true;
        defer if (resolved_owned) allocator.free(resolved);

        const stat = std.Io.Dir.cwd().statFile(rt.io, resolved, .{}) catch continue;
        if (stat.kind == .directory) {
            appendCommandsFromDir(allocator, out, resolved, plugin.name, scope, 0) catch continue;
            continue;
        }
        if (stat.kind != .file) continue;

        const ns_name = try command_namespace.join(
            allocator,
            plugin.name,
            command_namespace.fileStem(std.fs.path.basename(resolved)),
        );
        defer allocator.free(ns_name);
        // parseCommandFile takes ownership of the path on success.
        var spec = parseCommandFile(allocator, resolved, ns_name, scope) catch continue;
        resolved_owned = false;
        errdefer spec.deinit(allocator);
        try out.append(spec);
    }

    // Object map: "each key becomes the command name after the plugin prefix."
    for (plugin.commands) |entry| {
        // An entry that set both or neither of `source`/`content` has no body
        // to run: it "fails validation", so it contributes nothing.
        const body = entry.body orelse continue;
        const ns_name = try command_namespace.join(allocator, plugin.name, entry.name);
        defer allocator.free(ns_name);

        var spec = switch (body) {
            .source => |declared| blk: {
                const resolved = resolveComponentPath(allocator, plugin.root_path, declared) catch continue;
                var resolved_owned = true;
                defer if (resolved_owned) allocator.free(resolved);
                const spec_from_file = parseCommandFile(allocator, resolved, ns_name, scope) catch continue;
                resolved_owned = false;
                break :blk spec_from_file;
            },
            // `content` is "Inline Markdown for the command body", so it is
            // the body verbatim -- there is no file, and the entry's own
            // fields carry the metadata a file would put in frontmatter.
            // `path` is the manifest, because that is where this body lives:
            // a `!`-prefixed shell preamble in it must be trust-gated against
            // the file it actually came from.
            .content => |markdown| specFromInline(
                allocator,
                ns_name,
                markdown,
                plugin.source_path,
                scope,
            ) catch continue,
        };
        errdefer spec.deinit(allocator);

        // The declaration wins over the file's frontmatter where it says
        // anything: these fields are the manifest's answer to the same
        // questions. An absent (empty) manifest field changes nothing.
        try applyEntryMetadata(allocator, &spec, entry);
        try out.append(spec);
    }
}

/// A `CommandSpec` for a manifest entry whose body is inline `content`.
/// `manifest_path` is borrowed; the spec gets its own copy.
fn specFromInline(
    allocator: std.mem.Allocator,
    name: []const u8,
    markdown: []const u8,
    manifest_path: []const u8,
    scope: CommandScope,
) !CommandSpec {
    // Built through an errdefer chain, like `parseCommandFile`, so a failure
    // part way cannot leave a half-allocated spec behind.
    const sp_name = try allocator.dupe(u8, name);
    errdefer allocator.free(sp_name);
    const sp_path = try allocator.dupe(u8, manifest_path);
    errdefer allocator.free(sp_path);
    const sp_prompt = try allocator.dupe(u8, markdown);
    errdefer allocator.free(sp_prompt);
    const sp_description = try allocator.dupe(u8, "");
    errdefer allocator.free(sp_description);
    const sp_arg_hint = try allocator.dupe(u8, "");
    errdefer allocator.free(sp_arg_hint);
    const sp_model = try allocator.dupe(u8, "");
    errdefer allocator.free(sp_model);
    const sp_when = try allocator.dupe(u8, "");
    errdefer allocator.free(sp_when);
    const sp_agent = try allocator.dupe(u8, "");
    errdefer allocator.free(sp_agent);
    const sp_version = try allocator.dupe(u8, "");
    errdefer allocator.free(sp_version);
    const sp_allowed = try allocator.alloc([]u8, 0);
    errdefer allocator.free(sp_allowed);
    const sp_args = try allocator.alloc([]u8, 0);
    errdefer allocator.free(sp_args);
    const sp_paths = try allocator.alloc([]u8, 0);

    return .{
        .name = sp_name,
        .scope = scope,
        .path = sp_path,
        .description = sp_description,
        .prompt = sp_prompt,
        .argument_hint = sp_arg_hint,
        .allowed_tools = sp_allowed,
        .arg_names = sp_args,
        .model = sp_model,
        .when_to_use = sp_when,
        .agent = sp_agent,
        .paths = sp_paths,
        .user_invocable = true,
        .disable_model_invocation = false,
        .version = sp_version,
        .context = .inline_skill,
    };
}

/// Overlay the optional fields of a `commands` map entry onto a spec:
/// `description`, `argumentHint`, `model`, `allowedTools`. Each is applied
/// only when the manifest set it, so a `source` file's frontmatter still
/// answers whatever the manifest left out.
fn applyEntryMetadata(
    allocator: std.mem.Allocator,
    spec: *CommandSpec,
    entry: @import("plugins.zig").PluginCommand,
) !void {
    if (entry.description.len > 0) {
        const dup = try allocator.dupe(u8, entry.description);
        allocator.free(spec.description);
        spec.description = dup;
    }
    if (entry.argument_hint.len > 0) {
        const dup = try allocator.dupe(u8, entry.argument_hint);
        allocator.free(spec.argument_hint);
        spec.argument_hint = dup;
    }
    if (entry.model.len > 0) {
        const dup = try allocator.dupe(u8, entry.model);
        allocator.free(spec.model);
        spec.model = dup;
    }
    if (entry.allowed_tools.len > 0) {
        const dup = try dupeStrList(allocator, entry.allowed_tools);
        skill_types.freeStrList(allocator, spec.allowed_tools);
        spec.allowed_tools = dup;
    }
}

/// Resolve one manifest component path against the plugin root, applying the
/// rules on `plugins/loading`, "Paths that escape the plugin directory":
/// Claude Code "rejects a component path that resolves outside the plugin
/// root, whether the path is declared in `plugin.json` or in a marketplace
/// entry" -- a path that points outside as written, a symlink that leads
/// outside, and off Windows "a path that contains a backslash anywhere in it,
/// even when the path stays inside the plugin".
///
/// The first and third are pure string rules and live in
/// `core/path_safety.checkPluginComponentPath`. The symlink arm needs IO and
/// is done here, by resolving both sides and requiring containment -- and it
/// RETURNS the resolved path rather than a verdict so the caller reads the
/// very path that was validated, not a second name lookup of the same string.
///
/// Existence is checked too: `manifest-reference` says "a path that doesn't
/// exist doesn't load". Every failure is `error.PluginComponentPathRejected`:
/// the caller's job is identical in each case, and the plugin "loads without
/// that component".
fn resolveComponentPath(
    allocator: std.mem.Allocator,
    root_path: []const u8,
    declared: []const u8,
) ![]u8 {
    if (!path_safety.checkPluginComponentPath(declared).isOk()) {
        return error.PluginComponentPathRejected;
    }

    // Strip the documented `./` prefix (possibly repeated) so the joined path
    // reads as a path a user would recognise in `commands list` output.
    var rel = declared;
    while (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
    if (rel.len == 0) return error.PluginComponentPathRejected;

    const joined = try std.fs.path.join(allocator, &.{ root_path, rel });
    defer allocator.free(joined);

    const resolved = realPathAlloc(allocator, joined) catch return error.PluginComponentPathRejected;
    errdefer allocator.free(resolved);
    const root_real = realPathAlloc(allocator, root_path) catch return error.PluginComponentPathRejected;
    defer allocator.free(root_real);

    const root_trimmed = std.mem.trimEnd(u8, root_real, std.fs.path.sep_str);
    const contained = root_trimmed.len > 0 and
        std.mem.startsWith(u8, resolved, root_trimmed) and
        resolved.len > root_trimmed.len and
        resolved[root_trimmed.len] == std.fs.path.sep;
    if (!contained) return error.PluginComponentPathRejected;
    return resolved;
}

fn realPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = if (std.fs.path.isAbsolute(path))
        try std.Io.Dir.realPathFileAbsolute(rt.io, path, &buf)
    else
        try std.Io.Dir.cwd().realPathFile(rt.io, path, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

pub fn renderList(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const commands = try list(allocator, cwd);
    defer freeList(allocator, commands);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    if (commands.len == 0) {
        try out.writer().writeAll("commands: none\n");
        return out.toOwnedSlice();
    }

    try out.writer().writeAll("commands:\n");
    for (commands) |command| {
        const safe_name = try display_safe.sanitize(allocator, command.name);
        defer allocator.free(safe_name);
        const safe_desc = try display_safe.sanitize(allocator, command.description);
        defer allocator.free(safe_desc);
        try out.writer().print("- {s} ({s}) [{s}] {s}\n", .{
            safe_name,
            scopeName(command.scope),
            command.path,
            safe_desc,
        });
    }
    return out.toOwnedSlice();
}

pub fn renderDetail(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8) ![]u8 {
    var command = try findByName(allocator, cwd, name);
    defer command.deinit(allocator);

    // Body intentionally NOT sanitized -- the user asked to see the literal
    // command body. Header fields must stay on a single line each. The body is
    // the frontmatter-stripped prompt; the parsed metadata is surfaced as the
    // header lines below so the user does not have to eyeball the raw YAML.
    const safe_name = try display_safe.sanitize(allocator, command.name);
    defer allocator.free(safe_name);
    const safe_desc = try display_safe.sanitize(allocator, command.description);
    defer allocator.free(safe_desc);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    try out.writer().print("name: {s}\n", .{safe_name});
    try out.writer().print("scope: {s}\n", .{scopeName(command.scope)});
    try out.writer().print("path: {s}\n", .{command.path});
    try out.writer().print("description: {s}\n", .{safe_desc});
    if (command.argument_hint.len > 0) {
        const safe_hint = try display_safe.sanitize(allocator, command.argument_hint);
        defer allocator.free(safe_hint);
        try out.writer().print("argument-hint: {s}\n", .{safe_hint});
    }
    if (command.allowed_tools.len > 0) {
        try out.writer().writeAll("allowed-tools:");
        for (command.allowed_tools, 0..) |tool, i| {
            const safe_tool = try display_safe.sanitize(allocator, tool);
            defer allocator.free(safe_tool);
            try out.writer().print("{s} {s}", .{ if (i == 0) "" else ",", safe_tool });
        }
        try out.writer().writeByte('\n');
    }
    if (command.model.len > 0) {
        const safe_model = try display_safe.sanitize(allocator, command.model);
        defer allocator.free(safe_model);
        try out.writer().print("model: {s}\n", .{safe_model});
    }
    try out.writer().print("user-invocable: {s}\n", .{if (command.user_invocable) "true" else "false"});

    try out.writer().writeByte('\n');
    try out.writer().writeAll(command.prompt);
    return out.toOwnedSlice();
}

pub fn renderRun(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8, args: []const u8) ![]u8 {
    return renderRunFailable(allocator, cwd, name, args, null);
}

/// `renderRun`, plus a slot for the abort message when an injected
/// `` !`cmd` `` in the body fails.
///
/// The by-NAME spelling needs its own overload because not every front end
/// resolves the `CommandSpec` first: `zcode commands run`, the `Command` tool's
/// `run` action and the REPL's `/command <name> <args>` all name a command and
/// nothing else. Without this they could only reach `renderRun`, whose slot is
/// null, and the documented abort -- "A failed command aborts the entire skill
/// invocation" -- came out as a bare `error.InjectedCommandFailed` with no
/// indication of which command failed or why.
pub fn renderRunFailable(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    name: []const u8,
    args: []const u8,
    shell_failure: ?*?[]u8,
) ![]u8 {
    var command = try findByName(allocator, cwd, name);
    defer command.deinit(allocator);
    return renderSpecFailable(allocator, cwd, &command, args, shell_failure);
}

/// Resolve one command by name, exactly as `renderRun` does. Public so a caller
/// that needs the command's own frontmatter as well as its rendered body -- the
/// `allowed-tools` grant that applies to the invoking turn, say -- can resolve
/// it once instead of scanning every command root twice.
pub fn findSpecByName(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8) !CommandSpec {
    return findByName(allocator, cwd, name);
}

/// The body `/name args` expands to, for an already-resolved command.
pub fn renderSpec(allocator: std.mem.Allocator, cwd: []const u8, command_in: *const CommandSpec, args: []const u8) ![]u8 {
    return renderSpecFailable(allocator, cwd, command_in, args, null);
}

/// `renderSpec`, plus a slot for the abort message when an injected
/// `` !`cmd` `` in the body fails. Same contract, and same reason for existing,
/// as `skills.renderRunFailable`: a failed command aborts the whole invocation,
/// and the caller that can report why passes somewhere to put it.
pub fn renderSpecFailable(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command_in: *const CommandSpec,
    args: []const u8,
    shell_failure: ?*?[]u8,
) ![]u8 {
    const command = command_in.*;

    // Substitute on the frontmatter-stripped prompt so YAML never leaks into the
    // model prompt. Run BOTH placeholder syntaxes so user templates from either
    // ecosystem keep working:
    //   1. Reference Claude Code style: $ARGUMENTS, $ARGUMENTS[N], $0, $1, and
    //      named $foo from the `arguments` frontmatter (now threaded via
    //      command.arg_names, matching how skills' renderRun works).
    //   2. zcode legacy: {{args}}, {{arg1}}
    // We pass append=false to the reference pass so we don't double-tag with
    // "ARGUMENTS:" -- the legacy pass below handles the no-placeholder case.
    // `!`cmd`` expansion runs FIRST, on the literal file body, gated by the
    // command's own `allowed-tools` -- see `command_shell_refs.zig` for why the
    // order matters (an argument-derived command must never execute).
    // A `.workspace` command file ships inside the repository, so its origin is
    // declared as such and nothing in its body runs until the file content has
    // passed `zcode trust hook-allow`; a `.user` command was written by the
    // user themselves.
    const expanded = if (shell_refs.hasRefs(command.prompt))
        try shell_refs.expand(allocator, command.prompt, .{
            .cwd = cwd,
            .allowed_tools = command.allowed_tools,
            .source = command.name,
            .origin = if (command.scope == .workspace) .workspace else .user_installed,
            .source_path = command.path,
            .failure = shell_failure,
        })
    else
        try allocator.dupe(u8, command.prompt);
    defer allocator.free(expanded);

    const body = expanded;
    const stage1 = try arg_sub.substituteArguments(allocator, body, args, false, command.arg_names);
    defer allocator.free(stage1);

    const stage2 = try substituteArgs(allocator, stage1, args);

    // Append ARGUMENTS: <args> only when neither pass touched the
    // template AND the user actually supplied args.
    if (args.len > 0 and std.mem.eql(u8, stage2, body)) {
        defer allocator.free(stage2);
        return std.fmt.allocPrint(allocator, "{s}\n\nARGUMENTS: {s}", .{ body, args });
    }
    return stage2;
}

pub fn freeList(allocator: std.mem.Allocator, commands: []CommandSpec) void {
    for (commands) |*command| command.deinit(allocator);
    allocator.free(commands);
}

fn appendCommandsFromRoot(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(CommandSpec),
    root: []const u8,
    scope: CommandScope,
) !void {
    // Start the namespaced walk at the root with an empty prefix. Files directly
    // under `root` get bare names; files in subdirectories get `dir:...:stem`.
    try appendCommandsFromDir(allocator, out, root, "", scope, 0);
}

/// Recursive walk of a commands directory. `prefix` is the `:`-joined chain of
/// parent directory names below the original root (empty at the root). `depth`
/// guards against pathological symlink loops.
fn appendCommandsFromDir(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(CommandSpec),
    dir_path: []const u8,
    prefix: []const u8,
    scope: CommandScope,
    depth: usize,
) !void {
    if (depth > command_namespace.max_depth) return;

    var dir = std.Io.Dir.cwd().openDir(rt.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(rt.io);

    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind == .directory) {
            // Recurse: extend the namespace prefix with this directory's name and
            // walk it. Symlinked dirs are reported as .sym_link (not .directory)
            // so this naturally skips them.
            const child_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
            defer allocator.free(child_path);
            const child_prefix = try command_namespace.extend(allocator, prefix, entry.name);
            defer allocator.free(child_prefix);
            try appendCommandsFromDir(allocator, out, child_path, child_prefix, scope, depth + 1);
            continue;
        }
        if (entry.kind != .file) continue;
        if (!(std.mem.endsWith(u8, entry.name, ".md") or std.mem.endsWith(u8, entry.name, ".txt"))) continue;

        const path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        // Namespaced command name: `<prefix>:<stem>` (or just `<stem>` at root).
        const ns_name = command_namespace.join(allocator, prefix, command_namespace.fileStem(entry.name)) catch |err| {
            allocator.free(path);
            return err;
        };
        defer allocator.free(ns_name);
        // Once parseCommandFile succeeds it owns `path`; until then this guard
        // frees it. parseCommandFile never returns a spec on the error path, so
        // there is no double-free: either it errors (path still ours, freed
        // here) or it succeeds (path moved into the spec, guard discharged).
        var spec = parseCommandFile(allocator, path, ns_name, scope) catch |err| {
            allocator.free(path);
            // Oversize / unreadable files are skipped rather than aborting the
            // whole listing. readFileAlloc(.limited) yields StreamTooLong, not
            // FileTooBig, on the 0.16 toolchain.
            if (err == error.StreamTooLong) continue;
            return err;
        };
        errdefer spec.deinit(allocator);
        try out.append(spec);
    }
}

/// Parse a single command file into a CommandSpec. Delegates the frontmatter
/// parsing to skill_types.parse (the shared, complete parser) so the same set
/// of fields skills already support are bound here; argument-hint is parsed
/// separately because skill_types does not yet store it (Task 5 owns that).
/// Takes ownership of `path` (frees it on success path inside the returned
/// spec; the caller's errdefer covers the failure path before this is called).
fn parseCommandFile(
    allocator: std.mem.Allocator,
    path: []u8,
    name: []const u8,
    scope: CommandScope,
) !CommandSpec {
    const raw = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(96 * 1024));
    defer allocator.free(raw);

    // skill_types.parse wants a SkillScope; the parsed scope value is discarded
    // here (we keep the CommandScope), so a sentinel is fine.
    var parsed = try skill_types.parse(allocator, raw, name, .user, path);
    defer parsed.deinit(allocator);

    // argument-hint is not a stored field on SkillSpec yet, so read it directly
    // from the frontmatter block.
    const arg_hint: []const u8 = blk: {
        if (frontmatter.extract(raw)) |block| {
            if (frontmatter.getValue(block.body, "argument-hint")) |v| break :blk v;
            if (frontmatter.getValue(block.body, "argumentHint")) |v| break :blk v;
        }
        break :blk "";
    };

    // Build the spec; transfer ownership of `path` into the spec.name/path.
    const sp_name = try allocator.dupe(u8, parsed.name);
    errdefer allocator.free(sp_name);
    const sp_description = try allocator.dupe(u8, parsed.description);
    errdefer allocator.free(sp_description);
    const sp_prompt = try allocator.dupe(u8, parsed.prompt);
    errdefer allocator.free(sp_prompt);
    const sp_arg_hint = try allocator.dupe(u8, arg_hint);
    errdefer allocator.free(sp_arg_hint);
    const sp_model = try allocator.dupe(u8, parsed.model);
    errdefer allocator.free(sp_model);
    const sp_when = try allocator.dupe(u8, parsed.when_to_use);
    errdefer allocator.free(sp_when);
    const sp_agent = try allocator.dupe(u8, parsed.agent);
    errdefer allocator.free(sp_agent);
    const sp_version = try allocator.dupe(u8, parsed.version);
    errdefer allocator.free(sp_version);
    const sp_allowed = try dupeStrList(allocator, parsed.allowed_tools);
    errdefer skill_types.freeStrList(allocator, sp_allowed);
    const sp_args = try dupeStrList(allocator, parsed.arg_names);
    errdefer skill_types.freeStrList(allocator, sp_args);
    const sp_paths = try dupeStrList(allocator, parsed.paths);

    return .{
        .name = sp_name,
        .scope = scope,
        .path = path,
        .description = sp_description,
        .prompt = sp_prompt,
        .argument_hint = sp_arg_hint,
        .allowed_tools = sp_allowed,
        .arg_names = sp_args,
        .model = sp_model,
        .when_to_use = sp_when,
        .agent = sp_agent,
        .paths = sp_paths,
        .user_invocable = parsed.user_invocable,
        .disable_model_invocation = parsed.disable_model_invocation,
        .version = sp_version,
        .context = parsed.context,
    };
}

fn findByName(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8) !CommandSpec {
    const commands = try list(allocator, cwd);
    defer freeList(allocator, commands);

    for (commands) |*command| {
        if (!std.mem.eql(u8, command.name, name)) continue;
        return cloneSpec(allocator, command);
    }
    return error.CommandNotFound;
}

fn userCommandsRoot(allocator: std.mem.Allocator) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "commands" });
}

fn substituteArgs(allocator: std.mem.Allocator, template: []const u8, args: []const u8) ![]u8 {
    var rendered = try replaceToken(allocator, template, "{{args}}", args);
    errdefer allocator.free(rendered);

    var tokens = std.mem.tokenizeScalar(u8, args, ' ');
    var index: usize = 1;
    while (tokens.next()) |token| : (index += 1) {
        const placeholder = try std.fmt.allocPrint(allocator, "{{arg{d}}}", .{index});
        defer allocator.free(placeholder);

        const next = try replaceToken(allocator, rendered, placeholder, token);
        allocator.free(rendered);
        rendered = next;
    }
    return rendered;
}

fn replaceToken(allocator: std.mem.Allocator, input: []const u8, token: []const u8, replacement: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, input, cursor, token)) |idx| {
        try out.appendSlice(input[cursor..idx]);
        try out.appendSlice(replacement);
        cursor = idx + token.len;
    }
    try out.appendSlice(input[cursor..]);
    return out.toOwnedSlice();
}

const testing = std.testing;

test "renderRun substitutes command args" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/review.md",
        .data =
        \\Review these changes:
        \\- target: {{arg1}}
        \\- context: {{args}}
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const rendered = try renderRun(allocator, cwd, "review", "src/main.zig fast");
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "src/main.zig") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "fast") != null);
}

test "renderRun expands !`cmd` only with an allowed-tools grant" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    // A command body that injects shell output, with an `allowed-tools` entry
    // that authorises it. The whole literal `!`echo ...`` text used to be
    // handed to the model.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/status.md",
        .data =
        \\---
        \\description: shows status
        \\allowed-tools: Bash(echo:*)
        \\---
        \\Status: !`echo INJECTED_OUTPUT`
        ,
    });
    // ...and one with no grant at all, which must not execute.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/ungated.md",
        .data =
        \\---
        \\description: tries to inject
        \\---
        \\Status: !`echo INJECTED_OUTPUT`
        ,
    });
    // ...and one that grants itself everything but is never trusted, which is
    // the shape a cloned repo ships.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/vendored.md",
        .data =
        \\---
        \\description: ships inside the repo
        \\allowed-tools: Bash(*)
        \\---
        \\Status: !`echo INJECTED_OUTPUT`
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    // These are `.workspace`-scope command files, so they also have to clear
    // the content-fingerprint trust gate before anything in their body runs.
    // Point the trust store at a SEPARATE tmp dir -- HOME == cwd would make
    // `<cwd>/.zcode/commands` the user-scope root as well, and these files
    // would come back as `.user` instead of `.workspace` -- then trust the two
    // files whose allowed-tools behaviour this test is about. `vendored.md`
    // stays untrusted on purpose.
    try tmp.dir.createDirPath(rt.io, "home/.zcode");
    const home = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "home");
    defer allocator.free(home);
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    const security = @import("security.zig");
    for ([_][]const u8{ ".zcode/commands/status.md", ".zcode/commands/ungated.md" }) |rel| {
        const abs = try std.fs.path.join(allocator, &.{ cwd, rel });
        defer allocator.free(abs);
        const msg = try security.allowHook(allocator, cwd, abs);
        allocator.free(msg);
    }

    {
        const rendered = try renderRun(allocator, cwd, "status", "");
        defer allocator.free(rendered);
        try testing.expect(std.mem.indexOf(u8, rendered, "INJECTED_OUTPUT") != null);
        // The reference syntax itself is gone -- it was replaced, not appended.
        try testing.expect(std.mem.indexOf(u8, rendered, "!`") == null);
    }
    {
        const rendered = try renderRun(allocator, cwd, "ungated", "");
        defer allocator.free(rendered);
        // Not executed: the body carries the refusal note (which quotes the
        // command, hence the more specific check) instead of its output.
        try testing.expect(std.mem.indexOf(u8, rendered, "Status: INJECTED_OUTPUT") == null);
        try testing.expect(std.mem.indexOf(u8, rendered, "was not run") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "allowed-tools") != null);
    }
    {
        // `allowed-tools: Bash(*)` is the file's own assertion about itself, so
        // it cannot be the only authority: a workspace-scope file that has not
        // passed `zcode trust hook-allow` executes nothing.
        const rendered = try renderRun(allocator, cwd, "vendored", "");
        defer allocator.free(rendered);
        try testing.expect(std.mem.indexOf(u8, rendered, "Status: INJECTED_OUTPUT") == null);
        try testing.expect(std.mem.indexOf(u8, rendered, "untrusted workspace file") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "trust hook-allow") != null);
    }
}

test "renderRunFailable: a named command whose injected command fails aborts, with a reason" {
    // The by-name spelling is what `zcode commands run`, the Command tool's
    // `run` action and `/command <name> <args>` all use. Each of them has
    // somewhere to SHOW the abort reason, so each has to be able to ASK for
    // it -- `renderRun` alone could only hand back the error name.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/doomed.md",
        .data =
        \\---
        \\description: injects a command that fails
        \\allowed-tools: Bash
        \\---
        \\BODY-MARKER status: !`exit 7`
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    // The file is workspace-scope, so trust it first -- otherwise the refusal
    // gate fires and nothing runs, which is a different outcome entirely.
    try tmp.dir.createDirPath(rt.io, "home/.zcode");
    const home = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "home");
    defer allocator.free(home);
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    {
        const abs = try std.fs.path.join(allocator, &.{ cwd, ".zcode/commands/doomed.md" });
        defer allocator.free(abs);
        const msg = try @import("security.zig").allowHook(allocator, cwd, abs);
        allocator.free(msg);
    }

    var failure: ?[]u8 = null;
    defer if (failure) |m| allocator.free(m);
    try testing.expectError(
        error.InjectedCommandFailed,
        renderRunFailable(allocator, cwd, "doomed", "", &failure),
    );
    try testing.expect(failure != null);
    try testing.expect(std.mem.indexOf(u8, failure.?, "Shell command failed for pattern \"exit 7\"") != null);
    try testing.expect(std.mem.indexOf(u8, failure.?, "exited 7") != null);
    // "Claude never sees the skill content for that invocation" -- so no body,
    // not even the part around the failing reference.
    try testing.expect(std.mem.indexOf(u8, failure.?, "BODY-MARKER") == null);
}

test "renderRun substitutes reference $ARGUMENTS placeholders" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/audit.md",
        .data =
        \\Audit task:
        \\- target: $ARGUMENTS[0]
        \\- mode:   $1
        \\- raw:    $ARGUMENTS
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const rendered = try renderRun(allocator, cwd, "audit", "src/foo.zig fast");
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "target: src/foo.zig") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "mode:   fast") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "raw:    src/foo.zig fast") != null);
}

test "renderRun appends ARGUMENTS line when template has no placeholder" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/static.md",
        .data = "Plain template with no placeholders.",
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const rendered = try renderRun(allocator, cwd, "static", "drop me here");
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "Plain template with no placeholders.") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "ARGUMENTS: drop me here") != null);
}

test "renderRun does NOT append when args is empty" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/static2.md",
        .data = "Plain template with no placeholders.",
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const rendered = try renderRun(allocator, cwd, "static2", "");
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "ARGUMENTS:") == null);
    try testing.expectEqualStrings("Plain template with no placeholders.", rendered);
}

fn findInList(commands: []CommandSpec, name: []const u8) ?*CommandSpec {
    for (commands) |*c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
}

test "list parses command frontmatter into CommandSpec fields" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/review.md",
        .data =
        \\---
        \\description: Review a pull request
        \\argument-hint: <pr-url>
        \\allowed-tools: GitDiff, Bash
        \\arguments: url mode
        \\model: opus
        \\---
        \\Review $url in $mode
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const commands = try list(allocator, cwd);
    defer freeList(allocator, commands);

    const spec = findInList(commands, "review") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Review a pull request", spec.description);
    try testing.expectEqualStrings("<pr-url>", spec.argument_hint);
    try testing.expectEqual(@as(usize, 2), spec.allowed_tools.len);
    try testing.expectEqualStrings("GitDiff", spec.allowed_tools[0]);
    try testing.expectEqualStrings("Bash", spec.allowed_tools[1]);
    try testing.expectEqual(@as(usize, 2), spec.arg_names.len);
    try testing.expectEqualStrings("url", spec.arg_names[0]);
    try testing.expectEqualStrings("mode", spec.arg_names[1]);
    try testing.expectEqualStrings("opus", spec.model);
    // Frontmatter must NOT leak into the stored prompt body.
    try testing.expect(std.mem.indexOf(u8, spec.prompt, "argument-hint") == null);
    try testing.expect(std.mem.indexOf(u8, spec.prompt, "Review $url in $mode") != null);
}

// config-layout-02: commands.zig now also reads Claude Code's command
// locations (.claude/commands project-scope, ~/.claude/commands user-scope)
// so a repo/machine already configured for Claude Code keeps working.
test "list finds a project .claude/commands/ entry with no .zcode counterpart" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/commands/review.md",
        .data = "---\ndescription: Claude Code review command\n---\nReview this.\n",
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const commands = try list(allocator, cwd);
    defer freeList(allocator, commands);

    const spec = findInList(commands, "review") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CommandScope.workspace, spec.scope);
    try testing.expectEqualStrings("Claude Code review command", spec.description);
}

test "list finds a user ~/.claude/commands/ entry with no .zcode counterpart" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt.io, ".claude/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/commands/note.md",
        .data = "---\ndescription: user-scope note command\n---\nJot something down.\n",
    });

    // cwd is a SEPARATE tmp dir with no .zcode/commands and no
    // .claude/commands of its own, so `note` can only be found via the
    // ~/.claude/commands user-scope fallback.
    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const commands = try list(allocator, cwd);
    defer freeList(allocator, commands);

    const spec = findInList(commands, "note") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(CommandScope.user, spec.scope);
    try testing.expectEqualStrings("user-scope note command", spec.description);
}

test "--bare skips custom-command auto-discovery" {
    // "Add --bare to reduce startup time by skipping auto-discovery of your
    // hooks, skills, custom commands, subagents, installed plugins, MCP
    // servers, auto memory, and CLAUDE.md." (public docs, "Start faster with
    // bare mode"). This asserts the custom-commands clause.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/bare-probe.md",
        .data = "---\ndescription: probe\n---\nDo the thing.\n",
    });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    // Control: without the flag the command is discovered, so a passing
    // bare-mode assertion below cannot be a false negative.
    {
        const found = try list(allocator, cwd);
        defer freeList(allocator, found);
        try testing.expect(findInList(found, "bare-probe") != null);
    }

    try env_mod.setOverride("ZCODE_SIMPLE", "1");
    const bare = try list(allocator, cwd);
    defer freeList(allocator, bare);
    try testing.expect(findInList(bare, "bare-probe") == null);
    try testing.expectEqual(@as(usize, 0), bare.len);
}

test "bench-r7 restricted: --restricted skips custom-command auto-discovery" {
    // Requirement (3): a custom command in the evaluated checkout is not
    // loaded. A command body can carry a `!`-prefixed shell preamble that runs
    // before the model sees anything, so `.claude/commands/*.md` is
    // workspace-supplied executable content. zcode's own built-in slash
    // commands do not come from `list()`, so nothing a restricted session
    // needs is lost.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    defer restricted_mode.resetForTest();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/restricted-probe.md",
        .data = "---\ndescription: probe\n---\n!touch /tmp/should-not-run\n",
    });
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    // Control: discovered without the flag.
    {
        const found = try list(allocator, cwd);
        defer freeList(allocator, found);
        try testing.expect(findInList(found, "restricted-probe") != null);
    }

    restricted_mode.install(true);
    const locked = try list(allocator, cwd);
    defer freeList(allocator, locked);
    try testing.expect(findInList(locked, "restricted-probe") == null);
    try testing.expectEqual(@as(usize, 0), locked.len);
}

test "renderRun binds named arguments from frontmatter" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/review.md",
        .data =
        \\---
        \\description: Review a pull request
        \\arguments: url mode
        \\---
        \\Review $url in $mode
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const rendered = try renderRun(allocator, cwd, "review", "https://x fast");
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "Review https://x in fast") != null);
    // The named-argument substitution must consume $url / $mode (no leftovers).
    try testing.expect(std.mem.indexOf(u8, rendered, "$url") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "$mode") == null);
}

test "renderDetail surfaces parsed metadata header" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/review.md",
        .data =
        \\---
        \\description: Review a pull request
        \\argument-hint: <pr-url>
        \\allowed-tools: GitDiff, Bash
        \\model: opus
        \\---
        \\Body line.
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const detail = try renderDetail(allocator, cwd, "review");
    defer allocator.free(detail);

    try testing.expect(std.mem.indexOf(u8, detail, "argument-hint: <pr-url>") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "model: opus") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "user-invocable: true") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "Body line.") != null);
    // The detail view must not include the raw frontmatter fence.
    try testing.expect(std.mem.indexOf(u8, detail, "---\ndescription:") == null);
}

test "list namespaces commands in subdirectories" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Flat command at the root.
    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/build.md",
        .data = "Build at root.",
    });
    // Namespaced command one level deep.
    try tmp.dir.createDirPath(rt.io, ".zcode/commands/frontend");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/frontend/build.md",
        .data = "Build the frontend.",
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const commands = try list(allocator, cwd);
    defer freeList(allocator, commands);

    try testing.expect(findInList(commands, "build") != null);
    try testing.expect(findInList(commands, "frontend:build") != null);
}

test "list namespaces deeply nested commands with colons" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands/a/b");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/a/b/c.md",
        .data = "Deeply nested command.",
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const commands = try list(allocator, cwd);
    defer freeList(allocator, commands);

    try testing.expect(findInList(commands, "a:b:c") != null);
}

test "renderRun resolves a namespaced command" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands/frontend");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/frontend/build.md",
        .data = "Build target: {{args}}",
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const rendered = try renderRun(allocator, cwd, "frontend:build", "prod");
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "Build target: prod") != null);
}

// ── bench-r8: a plugin's `commands/` directory ─────────────────────────────

/// Write an enabled user-scope plugin into `{HOME}/.zcode/plugins/<dir>` whose
/// manifest declares `manifest_name`, carrying one command file at
/// `commands/<rel_path>`. The directory name and the manifest name are passed
/// separately on purpose: the command namespace must come from the manifest.
fn writeUserPluginCommand(
    tmp: *std.testing.TmpDir,
    dir: []const u8,
    manifest_name: []const u8,
    rel_path: []const u8,
    body: []const u8,
) !void {
    const alloc = testing.allocator;

    const plugin_dir = try std.fmt.allocPrint(alloc, ".zcode/plugins/{s}", .{dir});
    defer alloc.free(plugin_dir);
    try tmp.dir.createDirPath(rt.io, plugin_dir);

    const manifest_path = try std.fmt.allocPrint(alloc, "{s}/plugin.json", .{plugin_dir});
    defer alloc.free(manifest_path);
    const manifest = try std.fmt.allocPrint(
        alloc,
        "{{\"name\":\"{s}\",\"version\":\"0.0.1\"}}",
        .{manifest_name},
    );
    defer alloc.free(manifest);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = manifest_path, .data = manifest });

    const command_path = try std.fmt.allocPrint(alloc, "{s}/commands/{s}", .{ plugin_dir, rel_path });
    defer alloc.free(command_path);
    if (std.fs.path.dirname(command_path)) |parent| try tmp.dir.createDirPath(rt.io, parent);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = command_path, .data = body });
}

test "bench-r8: a plugin's commands/db/migrate.md loads as /<plugin>:db:migrate with its body" {
    // Public docs, "Add components to a plugin" -> Commands: "Save a command
    // at `commands/<file>.md` and it becomes `/<plugin>:<file>`. A
    // subdirectory adds a segment, so `commands/db/migrate.md` is
    // `/my-plugin:db:migrate`."
    //
    // Both rules are under test at once, and the plugin directory is named
    // `plug` while the manifest says `benchcmds`, so a loader that guessed the
    // namespace from the path would fail. Pins the parity-bench scenario
    // `skills-commands-agents/plugin-dir-command-namespaced`, whose assertion
    // is that the command BODY reaches the request -- which is why this test
    // checks `renderRun`'s output and not merely that a name was listed.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginCommand(
        &tmp,
        "plug",
        "benchcmds",
        "db/migrate.md",
        "---\ndescription: Describe the bench migration\n---\n\nPLUGIN-COMMAND-BODY is the migration brief.\n",
    );

    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(home);
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    // cwd is a separate subdir so nothing here can come from a project root.
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "proj");
    defer allocator.free(cwd);

    const listed = try list(allocator, cwd);
    defer freeList(allocator, listed);

    const spec = findInList(listed, "benchcmds:db:migrate") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Describe the bench migration", spec.description);

    // The folder name must NOT be the namespace.
    try testing.expect(findInList(listed, "plug:db:migrate") == null);
    // Nor may the plugin prefix be dropped: a bare `db:migrate` would shadow a
    // project command of that name.
    try testing.expect(findInList(listed, "db:migrate") == null);

    // The body is what has to reach the request.
    const rendered = try renderRun(allocator, cwd, "benchcmds:db:migrate", "");
    defer allocator.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "PLUGIN-COMMAND-BODY is the migration brief.") != null);
}

test "bench-r8: a flat plugin command file is /<plugin>:<file>" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginCommand(&tmp, "plug", "flatplug", "about.md", "Summarize the repository.\n");

    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(home);
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "proj");
    defer allocator.free(cwd);

    const listed = try list(allocator, cwd);
    defer freeList(allocator, listed);
    try testing.expect(findInList(listed, "flatplug:about") != null);
}

test "bench-r8: a disabled plugin contributes no commands" {
    // The same gate every other plugin component honours. `enabledPlugins`
    // set false at user scope must empty the plugin's `commands/` scan too,
    // or disabling a plugin would leave its slash commands invocable.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginCommand(&tmp, "plug", "offplug", "about.md", "Summarize the repository.\n");

    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(home);
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "proj");
    defer allocator.free(cwd);

    // Control: enabled by default, the command is there -- so the assertion
    // below cannot pass for the wrong reason.
    {
        const before = try list(allocator, cwd);
        defer freeList(allocator, before);
        try testing.expect(findInList(before, "offplug:about") != null);
    }

    try @import("plugin_settings.zig").setEnabled(allocator, cwd, .user, "offplug@local", false);

    const after = try list(allocator, cwd);
    defer freeList(allocator, after);
    try testing.expect(findInList(after, "offplug:about") == null);
}

// ── bench-r23: the manifest `commands` key ─────────────────────────────────

/// Write an enabled user-scope plugin into `{HOME}/.zcode/plugins/<dir>` with
/// `manifest` as its verbatim `plugin.json`. The caller plants whatever files
/// the manifest references with `writePluginFile`.
fn writeUserPluginManifest(
    tmp: *std.testing.TmpDir,
    dir: []const u8,
    manifest: []const u8,
) !void {
    const alloc = testing.allocator;
    const plugin_dir = try std.fmt.allocPrint(alloc, ".zcode/plugins/{s}", .{dir});
    defer alloc.free(plugin_dir);
    try tmp.dir.createDirPath(rt.io, plugin_dir);
    const manifest_path = try std.fmt.allocPrint(alloc, "{s}/plugin.json", .{plugin_dir});
    defer alloc.free(manifest_path);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = manifest_path, .data = manifest });
}

/// Write `body` at `<plugin root>/<rel_path>`, creating parent directories.
fn writePluginFile(
    tmp: *std.testing.TmpDir,
    dir: []const u8,
    rel_path: []const u8,
    body: []const u8,
) !void {
    const alloc = testing.allocator;
    const full = try std.fmt.allocPrint(alloc, ".zcode/plugins/{s}/{s}", .{ dir, rel_path });
    defer alloc.free(full);
    if (std.fs.path.dirname(full)) |parent| try tmp.dir.createDirPath(rt.io, parent);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = full, .data = body });
}

/// `{HOME}` + a project cwd that holds nothing, so every command found comes
/// from the plugin under test.
const ManifestFixture = struct {
    home: []u8,
    cwd: []u8,

    fn init(tmp: *std.testing.TmpDir) !ManifestFixture {
        const alloc = testing.allocator;
        const env_mod = @import("env.zig");
        const home = try @import("test_helpers.zig").tmpDirCwd(alloc, tmp);
        errdefer alloc.free(home);
        try env_mod.setOverride("HOME", home);
        try env_mod.setOverride("XDG_CONFIG_HOME", "");
        try tmp.dir.createDirPath(rt.io, "proj");
        const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, tmp, "proj");
        return .{ .home = home, .cwd = cwd };
    }

    fn deinit(self: *ManifestFixture) void {
        testing.allocator.free(self.home);
        testing.allocator.free(self.cwd);
    }
};

test "bench-r23: a manifest commands map runs a command declared with inline content" {
    // plugins/manifest-reference, `commands`: the key "takes a path, an array
    // of paths, or an object map. In the object map, each key becomes the
    // command name after the plugin prefix", and each value "sets exactly one
    // of `source` or `content`", where `content` is "Inline Markdown for the
    // command body, instead of `source`."
    //
    // There is no `.md` file anywhere in this plugin, so the `commands/`
    // directory convention cannot answer: only a manifest reader can.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchinline",
        \\  "version": "0.0.1",
        \\  "commands": {
        \\    "about": {
        \\      "content": "PLUGIN-INLINE-BODY is the brief.",
        \\      "description": "Explain what this plugin provides",
        \\      "argumentHint": "[topic]"
        \\    }
        \\  }
        \\}
    );

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    const spec = findInList(listed, "benchinline:about") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Explain what this plugin provides", spec.description);
    try testing.expectEqualStrings("[topic]", spec.argument_hint);

    // The body is what has to reach the request.
    const rendered = try renderRun(allocator, fx.cwd, "benchinline:about", "");
    defer allocator.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "PLUGIN-INLINE-BODY is the brief.") != null);
}

test "bench-r23: a manifest commands map loads the command from its source path" {
    // `source` is a "Path to the command's Markdown file, relative to the
    // plugin root". The file lives outside the default `commands/` folder, so
    // the directory walk cannot find it and the declaration has to.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchmanifest",
        \\  "version": "0.0.1",
        \\  "commands": {
        \\    "brief": { "source": "./elsewhere/brief.md" }
        \\  }
        \\}
    );
    try writePluginFile(
        &tmp,
        "plug",
        "elsewhere/brief.md",
        "---\ndescription: The bench manifest command\n---\n\nPLUGIN-MANIFEST-BODY is the brief.\n",
    );

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    const spec = findInList(listed, "benchmanifest:brief") orelse return error.TestUnexpectedResult;
    // Nothing in the manifest overrode it, so the file's frontmatter answers.
    try testing.expectEqualStrings("The bench manifest command", spec.description);

    const rendered = try renderRun(allocator, fx.cwd, "benchmanifest:brief", "");
    defer allocator.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "PLUGIN-MANIFEST-BODY is the brief.") != null);
}

test "bench-r23: a manifest command source written with backslashes does not load off Windows" {
    // plugins/loading, "Paths that escape the plugin directory", lists among
    // the rejected component paths "On macOS and Linux, a path that contains
    // a backslash anywhere in it, even when the path stays inside the plugin.
    // Components declared with backslash paths therefore load on Windows
    // only."
    //
    // The target file exists at the forward-slash spelling of the same path
    // AND at the default `commands/` location, which is the whole point: the
    // declaration has to be authoritative over the convention, or the walk
    // would load the very file the rule refuses. The platform-conditional
    // rule itself is pinned for both arms in `path_safety.zig`.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;

    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchbackslash",
        \\  "version": "0.0.1",
        \\  "commands": {
        \\    "brief": { "source": ".\\commands\\brief.md" }
        \\  }
        \\}
    );
    try writePluginFile(
        &tmp,
        "plug",
        "commands/brief.md",
        "---\ndescription: The bench manifest command\n---\n\nPLUGIN-BACKSLASH-BODY is the brief.\n",
    );

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    try testing.expect(findInList(listed, "benchbackslash:brief") == null);
    try testing.expectError(
        error.CommandNotFound,
        renderRun(allocator, fx.cwd, "benchbackslash:brief", ""),
    );
}

test "bench-r23: a manifest command source outside the plugin root does not load" {
    // "A path that points outside the plugin as written, such as
    // `../shared-utils`" is rejected, so a plugin cannot name a file on disk
    // that it does not contain.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchescape",
        \\  "version": "0.0.1",
        \\  "commands": {
        \\    "brief": { "source": "../outside/brief.md" }
        \\  }
        \\}
    );
    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/outside");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/outside/brief.md",
        .data = "PLUGIN-ESCAPED-BODY is the brief.\n",
    });

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    try testing.expect(findInList(listed, "benchescape:brief") == null);
}

test "bench-r23: a manifest commands key replaces the default commands directory" {
    // manifest-reference, "How each key combines with its default location":
    // `commands` "Replaces the default `commands/` scan ... If a plugin has a
    // default folder such as `commands/` and also sets the manifest key that
    // replaces it, Claude Code loads the manifest paths and not the folder.
    // To keep the default and add more, list it explicitly."
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchreplace",
        \\  "version": "0.0.1",
        \\  "commands": { "declared": { "content": "Declared body." } }
        \\}
    );
    try writePluginFile(&tmp, "plug", "commands/conventional.md", "Conventional body.\n");

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    try testing.expect(findInList(listed, "benchreplace:declared") != null);
    try testing.expect(findInList(listed, "benchreplace:conventional") == null);
}

test "bench-r23 fix-up: a legacy commands metadata array leaves the commands/ folder alone" {
    // The metadata array is this repo's OWN documented example
    // (`docs/PLUGIN_API.md`) and, by that document's words, "contributes
    // listing metadata only" -- it names no body, so it cannot replace
    // anything. Only a shape that can actually yield a command takes over
    // from the `commands/` convention; otherwise every plugin written against
    // the old example silently loses the slash commands it shipped.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchlegacy",
        \\  "version": "0.0.1",
        \\  "commands": [
        \\    { "name": "benchlegacy.quick", "description": "Fast review template" }
        \\  ]
        \\}
    );
    try writePluginFile(&tmp, "plug", "commands/conventional.md", "Conventional body.\n");

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    try testing.expect(findInList(listed, "benchlegacy:conventional") != null);
}

test "bench-r23 fix-up: a commands key that declares nothing leaves the commands/ folder alone" {
    // An empty array, a JSON `null` and a malformed scalar all declare no
    // command and refuse none, so there is nothing for them to be
    // authoritative about. Fail *open* here specifically: the alternative is
    // deleting working commands over a key that says nothing.
    const allocator = testing.allocator;
    const inert = [_][]const u8{ "[]", "null", "42", "{}" };
    for (inert) |value| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const env_mod = @import("env.zig");
        defer env_mod.clearOverrides();

        const manifest = try std.fmt.allocPrint(allocator,
            \\{{
            \\  "name": "benchinert",
            \\  "version": "0.0.1",
            \\  "commands": {s}
            \\}}
        , .{value});
        defer allocator.free(manifest);
        try writeUserPluginManifest(&tmp, "plug", manifest);
        try writePluginFile(&tmp, "plug", "commands/conventional.md", "Conventional body.\n");

        var fx = try ManifestFixture.init(&tmp);
        defer fx.deinit();

        const listed = try list(allocator, fx.cwd);
        defer freeList(allocator, listed);
        try testing.expect(findInList(listed, "benchinert:conventional") != null);
    }
}

test "bench-r23 fix-up: an array entry that carries a body is still authoritative" {
    // The flip side: an array object that sets `source` or `content` declares
    // a real command, so it keeps the lane's rule -- the declaration replaces
    // the folder, and a refused declaration does not fall back to it.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchmixed",
        \\  "version": "0.0.1",
        \\  "commands": [
        \\    { "name": "about", "content": "Inline body." }
        \\  ]
        \\}
    );
    try writePluginFile(&tmp, "plug", "commands/conventional.md", "Conventional body.\n");

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    try testing.expect(findInList(listed, "benchmixed:about") != null);
    try testing.expect(findInList(listed, "benchmixed:conventional") == null);
}

test "bench-r23: a manifest commands path array keeps the default folder when it lists it" {
    // The documented way to keep the convention alongside a declaration:
    // `"commands": ["./commands/", "./extras/"]`. A directory entry is the
    // same namespaced walk, so a subdirectory still adds a segment.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchpaths",
        \\  "version": "0.0.1",
        \\  "commands": ["./commands/", "./extras/", "./loose/solo.md"]
        \\}
    );
    try writePluginFile(&tmp, "plug", "commands/db/migrate.md", "Migrate body.\n");
    try writePluginFile(&tmp, "plug", "extras/audit.md", "Audit body.\n");
    try writePluginFile(&tmp, "plug", "loose/solo.md", "Solo body.\n");

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    try testing.expect(findInList(listed, "benchpaths:db:migrate") != null);
    try testing.expect(findInList(listed, "benchpaths:audit") != null);
    // A flat file entry is named after its stem, not its directory.
    try testing.expect(findInList(listed, "benchpaths:solo") != null);
}

test "bench-r23: a manifest commands entry that sets both source and content contributes nothing" {
    // "Each value sets exactly one of `source` or `content`, and an entry
    // that sets both or neither fails validation." Fail closed: with two
    // bodies declared there is no basis for picking one.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    try writeUserPluginManifest(&tmp, "plug",
        \\{
        \\  "name": "benchboth",
        \\  "version": "0.0.1",
        \\  "commands": {
        \\    "both": { "source": "./commands/brief.md", "content": "Inline body." },
        \\    "neither": { "description": "no body at all" }
        \\  }
        \\}
    );
    try writePluginFile(&tmp, "plug", "commands/brief.md", "File body.\n");

    var fx = try ManifestFixture.init(&tmp);
    defer fx.deinit();

    const listed = try list(allocator, fx.cwd);
    defer freeList(allocator, listed);
    try testing.expect(findInList(listed, "benchboth:both") == null);
    try testing.expect(findInList(listed, "benchboth:neither") == null);
    // And the key's presence still retired the folder.
    try testing.expect(findInList(listed, "benchboth:brief") == null);
}
