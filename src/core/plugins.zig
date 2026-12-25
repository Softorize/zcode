const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("std_io.zig");
const display_safe = @import("display_safe.zig");
const paths = @import("paths.zig");
const trust = @import("trust.zig");
const mcp_config = @import("mcp_config.zig");
const plugin_settings = @import("plugin_settings.zig");
const hook_event = @import("hook_event.zig");
const plugin_deps = @import("plugin_deps.zig");
const plugin_policy = @import("plugin_policy.zig");
const security = @import("security.zig");
const plugin_version = @import("plugin_version.zig");
const lsp_config = @import("lsp/config.zig");
const bare_mode = @import("bare_mode.zig");
const restricted_mode = @import("restricted_mode.zig");

pub const PluginScope = enum {
    user,
    workspace,
};

/// Where a plugin came from -- the part after `@` in its documented
/// `<name>@<origin>` id, which is the key an `enabledPlugins` settings entry
/// has to use.
///
/// This is NOT the same axis as `PluginScope`. Scope says which settings tier
/// a plugin sits in (and whether workspace trust is a ceiling on enabling it);
/// origin says how the session found it. A `--plugin-dir` plugin is user-scope
/// -- the operator named it on the command line, outside the checkout -- and
/// `inline`-origin.
///
/// The origin names the public docs reserve are `inline`, `skills-dir` and
/// `synced`, so no marketplace may be called one of those. zcode implements
/// the two it can reach today:
///
///   - `local`  -- discovered by walking an installed-plugins root. zcode's
///                 local installs ARE the catalog, so bare dependency ids
///                 declared by such a plugin qualify to `@local` (see
///                 `plugin_deps.qualifyDependency`).
///   - `inline` -- sideloaded for this session only, via `--plugin-dir` or
///                 `CLAUDE_CODE_PLUGIN_DIRS`. Documented as "On for the
///                 session unless [...] a settings file sets
///                 `\"<name>@inline\": false`" -- which is the whole point of
///                 the reserved name: an administrator can switch off one
///                 sideloaded plugin by origin without touching a
///                 same-named marketplace copy.
pub const PluginOrigin = enum {
    local,
    inline_dir,

    /// The `@<origin>` suffix this origin contributes to a plugin id.
    pub fn marketplace(self: PluginOrigin) []const u8 {
        return switch (self) {
            .local => "local",
            .inline_dir => "inline",
        };
    }

    /// The `@<origin>` suffix a PREVIOUS zcode gave this same plugin, or null
    /// when the id never changed.
    ///
    /// Every directory-discovered plugin used to be `pluginId(.., null)` ->
    /// `@local`, sideloaded ones included, so `@local` is the spelling in the
    /// `enabledPlugins` and `policy_plugins.json` entries already on disk that
    /// switch a `--plugin-dir` plugin off. Both the settings lookup
    /// (`plugin_settings.effectiveEnabledWithLegacyId`) and the policy lookup
    /// (`plugin_policy.isAnyBlockedByPolicy`) consult this second id so that
    /// renaming the id cannot fail OPEN on upgrade, silently re-arming
    /// everything `enabled` gates. See `parseManifestFile`.
    pub fn legacyMarketplace(self: PluginOrigin) ?[]const u8 {
        return switch (self) {
            // Always has been `@local`.
            .local => null,
            .inline_dir => "local",
        };
    }
};

/// Why a plugin could not be loaded. The wire name is the `type` field of a
/// `system:init` `plugin_errors` entry; the reference does not publish a
/// closed enum for these the way it does for `mcp_server_errors`, and a host
/// is told to treat an unrecognised category as a generic failure, so these
/// are descriptive zcode spellings rather than a guessed-at vocabulary.
pub const LoadErrorKind = enum {
    /// The `--plugin-dir` path does not exist (or is not reachable).
    missing_path,
    /// The directory exists but carries neither `.claude-plugin/plugin.json`
    /// nor a flat `plugin.json`, so there is nothing to load.
    missing_manifest,
    /// A manifest is there but could not be read or parsed.
    invalid_manifest,

    pub fn label(self: LoadErrorKind) []const u8 {
        return switch (self) {
            .missing_path => "missing_path",
            .missing_manifest => "missing_manifest",
            .invalid_manifest => "invalid_manifest",
        };
    }
};

/// One plugin load failure, carried out of `listWithErrors` so a caller can
/// REPORT it. Loading itself stays non-fatal -- an unloadable plugin must
/// never take the session down -- but "skip it" used to mean "say nothing",
/// which left a headless host with no way to notice (`system:init`'s
/// documented `plugin_errors` array, and the CI gate built on it).
///
/// `plugin` identifies the failure for a human: the manifest name when it is
/// known, otherwise the directory's own basename. `path` is the resolved
/// absolute path, which is what tells several `--plugin-dir` values apart.
/// All three strings are owned.
pub const LoadError = struct {
    plugin: []u8,
    kind: LoadErrorKind,
    message: []u8,
    path: []u8,

    pub fn deinit(self: *LoadError, allocator: std.mem.Allocator) void {
        allocator.free(self.plugin);
        allocator.free(self.message);
        allocator.free(self.path);
    }
};

/// The out-param type `listWithErrors` appends to.
pub const LoadErrorList = std.array_list.Managed(LoadError);

pub fn freeLoadErrors(allocator: std.mem.Allocator, errors: []LoadError) void {
    for (errors) |*e| e.deinit(allocator);
    allocator.free(errors);
}

pub const PluginEvent = enum {
    pre_tool_use,
    post_tool_use,
    session_start,
    session_end,
    review_start,
    // Phase 8 (compaction-05): compaction lifecycle events. PreCompact fires
    // before the summarizer runs (carrying the trigger + custom instructions);
    // PostCompact fires after a successful compaction (carrying the summary).
    pre_compact,
    post_compact,
};

/// Where one declared command's body comes from. `plugins/manifest-reference`,
/// `commands`: "Each value sets exactly one of `source` or `content`, and an
/// entry that sets both or neither fails validation."
pub const PluginCommandBody = union(enum) {
    /// "Path to the command's Markdown file, relative to the plugin root."
    source: []u8,
    /// "Inline Markdown for the command body, instead of `source`." A plugin
    /// can ship a command with no `.md` file anywhere on disk.
    content: []u8,

    fn deinit(self: *PluginCommandBody, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .source => |s| allocator.free(s),
            .content => |c| allocator.free(c),
        }
    }
};

/// One entry of the manifest `commands` object map: "each key becomes the
/// command name after the plugin prefix. For example, `"about"` in plugin
/// `deploy-tools` runs as `/deploy-tools:about`."
pub const PluginCommand = struct {
    name: []u8,
    description: []u8,
    /// The declared body. `null` only for an entry that declares metadata and
    /// nothing to run (the legacy `[{name, description}]` array shape zcode
    /// accepted before the documented forms were read); such an entry is
    /// listed but contributes no command.
    body: ?PluginCommandBody = null,
    /// `argumentHint`: "Argument hint shown after the command name". Empty when absent.
    argument_hint: []u8 = &.{},
    /// `model`: "Default model for the command". Empty when absent.
    model: []u8 = &.{},
    /// `allowedTools`: "Tools the command may use without prompting".
    allowed_tools: []const []const u8 = &.{},

    pub fn deinit(self: *PluginCommand, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        if (self.body) |*b| b.deinit(allocator);
        allocator.free(self.argument_hint);
        allocator.free(self.model);
        freeStringList(allocator, self.allowed_tools);
    }
};

/// One manifest hook matcher (plugins-02). The reference manifest shape is a
/// `hooks` object keyed by the full PascalCase event name (PreToolUse,
/// SessionStart, ...), each value an array of `{matcher, hooks:[{command}]}`.
/// We flatten that into one of these per (event, matcher, command) triple.
///
/// `event` is the full 26-event `hook_event.Event` (not the legacy 5-event
/// `PluginEvent`), so a plugin can register against any lifecycle event the
/// engine fires. `tool_matcher` is the permission-rule-style matcher ("Bash",
/// "Bash(git *)", "*", or ""); for non-tool events it gates on the event's
/// discriminating field. `command` is the relative entrypoint to run, resolved
/// against the plugin root with the same traversal guard as `resolveEntrypoint`.
/// `plugin_hooks.collect` later stamps these with plugin context.
pub const PluginHookMatcher = struct {
    event: hook_event.Event,
    tool_matcher: []u8,
    command: []u8,

    pub fn deinit(self: *PluginHookMatcher, allocator: std.mem.Allocator) void {
        allocator.free(self.tool_matcher);
        allocator.free(self.command);
    }
};

pub const PluginSpec = struct {
    name: []u8,
    version: []u8,
    description: []u8,
    entrypoint: []u8,
    compatibility: []u8,
    isolation: []u8,
    source_path: []u8,
    root_path: []u8,
    scope: PluginScope,
    /// Where the session found this plugin. Decides the `@<origin>` half of
    /// `plugin_id`; see `PluginOrigin`.
    origin: PluginOrigin,
    /// Canonical `name@origin` identity used as the key in the
    /// `enabledPlugins` settings map, dependency resolution, and policy
    /// (plugins-01/05/07). Locally-installed plugins with no remote source use
    /// the `@local` sentinel; a `--plugin-dir` plugin uses `@inline`.
    plugin_id: []u8,
    enabled: bool,
    permissions: []const []const u8,
    events: []PluginEvent,
    /// Entries of the manifest `commands` OBJECT MAP form, each naming one
    /// command and its `source` or `content`.
    commands: []PluginCommand,
    /// Scan roots from the manifest `commands` PATH forms -- "a path, an array
    /// of paths" naming "flat `.md` command files, directories of them". Each
    /// is kept as declared, relative to the plugin root; the loader
    /// (`core/commands.zig`) is what resolves and refuses them.
    command_paths: []const []const u8,
    /// Whether the manifest carried a `commands` key at all. `commands`
    /// "Replaces the default `commands/` scan", and manifest-reference says it
    /// plainly: "If a plugin has a default folder such as `commands/` and also
    /// sets the manifest key that replaces it, Claude Code loads the manifest
    /// paths and not the folder." So this flag, not the entry count, is what
    /// suppresses the convention -- a `commands` key whose every entry was
    /// refused still suppresses it, which is the only reading under which a
    /// rejected component path cannot be smuggled back in through the walk.
    commands_declared: bool,
    /// MCP servers declared in the plugin manifest's `mcpServers` block
    /// (mcp-11). Each is namespaced `plugin:<plugin-name>:<server>` and stamped
    /// with `plugin_source = <plugin-name>` so the merge layer can dedup them
    /// against manual servers. May be empty.
    mcp_servers: []mcp_config.ServerConfig,
    /// Hook matchers declared in the manifest's `hooks` object (plugins-02),
    /// across the full `hook_event.Event` set. `plugin_hooks.collect` stamps
    /// these with plugin context and the engine (`hooks.zig`) runs the matching
    /// ones for the live event. Separate from `events` (the legacy 5-event
    /// subprocess runner), which is kept for back-compat. May be empty.
    hook_matchers: []PluginHookMatcher,
    /// Dependency ids declared in the manifest's `dependencies` array
    /// (plugins-05). Each is a bare `name` or fully-qualified `name@marketplace`
    /// reference. Used by `plugin_deps` for install-time closure resolution,
    /// load-time demotion, and reverse-dependent warnings. May be empty.
    dependencies: []const []const u8,
    /// LSP server configs declared in the manifest's optional `lspServers` array
    /// (lsp-07, hybrid). `lsp/config.getAllServers` merges these over the
    /// built-in default table (plugin wins on an extension collision). Absent or
    /// malformed -> empty (backward compatible: a manifest with no `lspServers`
    /// is unaffected).
    lsp_servers: []lsp_config.LspServerConfig,

    pub fn deinit(self: *PluginSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.description);
        allocator.free(self.entrypoint);
        allocator.free(self.compatibility);
        allocator.free(self.isolation);
        allocator.free(self.source_path);
        allocator.free(self.root_path);
        allocator.free(self.plugin_id);
        freeStringList(allocator, self.permissions);
        allocator.free(self.events);
        for (self.commands) |*command| command.deinit(allocator);
        allocator.free(self.commands);
        freeStringList(allocator, self.command_paths);
        mcp_config.freeServerConfigs(allocator, self.mcp_servers);
        for (self.hook_matchers) |*m| m.deinit(allocator);
        allocator.free(self.hook_matchers);
        freeStringList(allocator, self.dependencies);
        lsp_config.freeServers(allocator, self.lsp_servers);
    }
};

pub const PluginContext = struct {
    event: PluginEvent,
    cwd: []const u8,
    tool_name: []const u8 = "",
    tool_args: []const u8 = "",
    tool_output: []const u8 = "",
    tool_success: bool = false,
    // Phase 8 (compaction-05): discriminator for compaction-driven events.
    // "auto" or "manual" for PreCompact/PostCompact; "compact" for the
    // SessionStart fired after a compaction (so a session-start hook can tell a
    // post-compact restore from a real startup). Empty for non-compaction events.
    trigger: []const u8 = "",
};

pub const PluginRunResult = struct {
    ran: bool,
    blocked: bool,
    output: []u8,

    pub fn deinit(self: *PluginRunResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
    }
};

pub fn eventName(event: PluginEvent) []const u8 {
    return switch (event) {
        .pre_tool_use => "pre-tool-use",
        .post_tool_use => "post-tool-use",
        .session_start => "session-start",
        .session_end => "session-end",
        .review_start => "review-start",
        .pre_compact => "pre-compact",
        .post_compact => "post-compact",
    };
}

pub fn scopeName(scope: PluginScope) []const u8 {
    return switch (scope) {
        .user => "user",
        .workspace => "workspace",
    };
}

/// The legacy id a plugin whose canonical id is `plugin_id` also answers to,
/// or null when there is none.
///
/// `PluginOrigin.legacyMarketplace` for callers that hold a resolved id string
/// rather than an origin -- the `plugins enable` chokepoint, which gets its id
/// from `session_cmds.resolvePluginId`. An unrecognised origin suffix is a real
/// marketplace name, whose ids have never been renamed, so it has no legacy
/// form. Caller owns the returned slice.
pub fn legacyPluginIdAlloc(allocator: std.mem.Allocator, plugin_id: []const u8) !?[]u8 {
    const at = std.mem.lastIndexOfScalar(u8, plugin_id, '@') orelse return null;
    const name = plugin_id[0..at];
    if (name.len == 0) return null;
    const origin_name = plugin_id[at + 1 ..];

    const origin: PluginOrigin = if (std.mem.eql(u8, origin_name, PluginOrigin.inline_dir.marketplace()))
        .inline_dir
    else if (std.mem.eql(u8, origin_name, PluginOrigin.local.marketplace()))
        .local
    else
        return null;

    const legacy_mkt = origin.legacyMarketplace() orelse return null;
    return try plugin_settings.pluginId(allocator, name, legacy_mkt);
}

pub fn list(allocator: std.mem.Allocator, cwd: []const u8) ![]PluginSpec {
    return listWithErrors(allocator, cwd, null);
}

/// `list`, plus the load failures it skipped over.
///
/// `errors` (when non-null) collects one `LoadError` per `--plugin-dir` entry
/// that could not be loaded. The caller owns every appended entry and frees
/// them with `LoadError.deinit` / `freeLoadErrors`. Passing null is exactly
/// the old behaviour: skip quietly. Collection is best-effort -- an OOM while
/// recording a failure drops that record rather than failing the whole load,
/// because a reporting channel must not be able to break the thing it
/// reports on.
pub fn listWithErrors(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    errors: ?*LoadErrorList,
) ![]PluginSpec {
    var trust_status = try trust.status(allocator, cwd);
    defer trust_status.deinit(allocator);

    var out = std.array_list.Managed(PluginSpec).init(allocator);
    // NOT `freeList(allocator, out.items)`: that frees a slice sized to
    // `.items.len` against an allocation actually sized to `.capacity`,
    // which panics ("Invalid free") once the list has grown past its
    // first append and a later entry (e.g. a corrupt plugin.json) errors
    // out. Deinit each appended item, then let the ArrayList free its own
    // correctly-sized backing buffer.
    errdefer {
        for (out.items) |*plugin| plugin.deinit(allocator);
        out.deinit();
    }

    // `--bare` skips auto-discovery of *installed* plugins (public docs,
    // "Start faster with bare mode"). The three roots below are the installed
    // ones; `--plugin-dir` further down is NOT skipped, because the same page
    // names `--plugin-dir`/`--plugin-url` as the way to load a plugin in bare
    // mode.
    //
    // That carve-out only means something if the *consumers* of this list keep
    // calling it in bare mode, so `skills.appendPluginSkills` and
    // `agents.appendPluginAgents` both still run under their own bare gates and
    // inherit the narrowed list from here -- otherwise a
    // `--bare --plugin-dir foo` run loaded a plugin that could contribute
    // nothing. Hooks are the one documented exception ("Hooks still don't run
    // in bare mode [...] in the hooks/hooks.json of a plugin you load with a
    // flag"), and that is the hook engine's gate in hooks_snapshot.zig -- which
    // clears `plugin_hooks_allowed` in bare mode -- not this one.
    //
    // `--restricted` narrows the list the same way and keeps the same
    // carve-out: `--plugin-dir`/`--plugin-url` arrive from OUTSIDE the
    // sandbox, exactly like the `--settings` a restricted run still loads, so
    // a launcher keeps its own way to supply a plugin while the three
    // installed roots -- one of them `<cwd>/.zcode/plugins`, inside the
    // evaluated checkout -- contribute nothing. A plugin manifest's
    // `hooks/hooks.json` runs a command, which is why this gate matters more
    // than the skills and agents it also narrows. See
    // `core/restricted_mode.zig`.
    if (!bare_mode.skipsDiscovery() and !restricted_mode.skipsWorkspaceExtensions()) {
        if (userPluginsRoot(allocator)) |root| {
            defer allocator.free(root);
            try appendPluginsFromRoot(allocator, &out, root, .user, cwd, true, errors);
        } else |_| {}

        const workspace_root = try paths.workspacePathAlloc(allocator, cwd, "plugins");
        defer allocator.free(workspace_root);
        try appendPluginsFromRoot(allocator, &out, workspace_root, .workspace, cwd, trust_status.trusted, errors);

        // config-layout-07: also read `~/.claude/plugins`, so plugins already
        // installed for Claude Code (each a directory carrying its own
        // `plugin.json`) are discovered by zcode too. Appended last, after both
        // zcode-native roots, so consumers that pick the first same-named match
        // out of this list keep favoring a zcode-native install on conflict.
        if (paths.claudeHomePathAlloc(allocator, "plugins")) |claude_root| {
            defer allocator.free(claude_root);
            try appendPluginsFromRoot(allocator, &out, claude_root, .user, cwd, true, errors);
        } else |_| {}
    }

    // `--plugin-dir <path>`: a plugin loaded straight from its own folder for
    // this session only. Appended last so an installed plugin of the same name
    // still wins a first-match scan, same as the Claude-Code roots above.
    try appendCliPluginDirs(allocator, &out, cwd, errors);

    // Load-time dependency safety net (plugins-05): demote any enabled plugin
    // whose declared dependencies are not all enabled, iterating to a fixed
    // point. This is session-local - it clears `enabled` in the returned list
    // only and never writes the settings map (matches the reference docstring at
    // dependencyResolver.ts:11). A demotion failure (OOM building the index)
    // degrades to "no demotion" rather than failing `plugins list`.
    try demoteUnsatisfied(allocator, out.items);

    return out.toOwnedSlice();
}

/// Run `plugin_deps.verifyAndDemote` over the loaded set and clear `enabled` on
/// any demoted plugin. The `plugin_id` field (Task 17.1) is the demotion key.
fn demoteUnsatisfied(allocator: std.mem.Allocator, specs: []PluginSpec) !void {
    if (specs.len == 0) return;

    var views = try allocator.alloc(plugin_deps.LoadedPlugin, specs.len);
    defer allocator.free(views);
    for (specs, 0..) |spec, i| {
        views[i] = .{
            .source = spec.plugin_id,
            .name = spec.name,
            .enabled = spec.enabled,
            .dependencies = spec.dependencies,
        };
    }

    var demoted = plugin_deps.verifyAndDemote(allocator, views) catch return;
    defer demoted.deinit();
    if (demoted.count() == 0) return;

    for (specs) |*spec| {
        if (spec.enabled and demoted.contains(spec.plugin_id)) spec.enabled = false;
    }
}

pub fn renderList(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    return renderListWithErrors(allocator, cwd, null);
}

/// `renderList`, plus the load failures the walk skipped over.
///
/// `zcode plugins list` is the command an operator (or a CI job) runs to find
/// out whether their plugins loaded, so it hands a list through and then
/// FAILS on a refused manifest -- the signal `scripts/ci/cli_smoke.sh`
/// Pass-40 pins. The renderers that are not a command exit code (the REPL's
/// `/plugins`, the local API server) pass null and keep rendering what loaded.
pub fn renderListWithErrors(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    errors: ?*LoadErrorList,
) ![]u8 {
    const plugins = try listWithErrors(allocator, cwd, errors);
    defer freeList(allocator, plugins);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    if (plugins.len == 0) {
        try out.writer().writeAll("plugins: none\n");
        return out.toOwnedSlice();
    }

    try out.writer().writeAll("plugins:\n");
    for (plugins) |plugin| {
        const command_count = plugin.commands.len;
        const status_text = if (plugin.enabled) "enabled" else "disabled";
        // Manifest fields are user-controlled JSON; sanitize so a
        // hand-edited plugin.json with a newline in `name` /
        // `version` can't fake a list row.
        const safe_name = try display_safe.sanitize(allocator, plugin.name);
        defer allocator.free(safe_name);
        const safe_version = try display_safe.sanitize(allocator, plugin.version);
        defer allocator.free(safe_version);
        try out.writer().print(
            "- {s}@{s} ({s}) [{s}] commands={d} events={d} status={s}\n",
            .{ safe_name, safe_version, scopeName(plugin.scope), plugin.source_path, command_count, plugin.events.len, status_text },
        );
    }
    return out.toOwnedSlice();
}

pub fn renderDetail(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8) ![]u8 {
    const plugins = try list(allocator, cwd);
    defer freeList(allocator, plugins);

    for (plugins) |plugin| {
        if (!std.mem.eql(u8, plugin.name, name)) continue;

        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();

        try out.writer().print("name: {s}\n", .{plugin.name});
        // The `<name>@<origin>` id, because that -- not the bare name -- is
        // the key an `enabledPlugins` entry has to use, and the origin half is
        // not guessable from the name (`@local` for an installed plugin,
        // `@inline` for one passed with `--plugin-dir`).
        try out.writer().print("id: {s}\n", .{plugin.plugin_id});
        try out.writer().print("version: {s}\n", .{plugin.version});
        try out.writer().print("scope: {s}\n", .{scopeName(plugin.scope)});
        try out.writer().print("enabled: {}\n", .{plugin.enabled});
        const safe_desc = try display_safe.sanitize(allocator, plugin.description);
        defer allocator.free(safe_desc);
        try out.writer().print("description: {s}\n", .{safe_desc});
        try out.writer().print("compatibility: {s}\n", .{plugin.compatibility});
        try out.writer().print("isolation: {s}\n", .{plugin.isolation});
        try out.writer().print("entrypoint: {s}\n", .{plugin.entrypoint});
        try out.writer().print("manifest: {s}\n", .{plugin.source_path});
        try out.writer().writeAll("permissions:");
        if (plugin.permissions.len == 0) {
            try out.writer().writeAll(" none\n");
        } else {
            for (plugin.permissions) |permission| try out.writer().print(" {s}", .{permission});
            try out.writer().writeByte('\n');
        }
        try out.writer().writeAll("events:");
        if (plugin.events.len == 0) {
            try out.writer().writeAll(" none\n");
        } else {
            for (plugin.events) |event| try out.writer().print(" {s}", .{eventName(event)});
            try out.writer().writeByte('\n');
        }
        try out.writer().writeAll("commands:\n");
        if (plugin.commands.len == 0) {
            try out.writer().writeAll("- none\n");
        } else {
            for (plugin.commands) |command| {
                const safe_cmd_name = try display_safe.sanitize(allocator, command.name);
                defer allocator.free(safe_cmd_name);
                const safe_cmd_desc = try display_safe.sanitize(allocator, command.description);
                defer allocator.free(safe_cmd_desc);
                try out.writer().print("- {s}: {s}\n", .{ safe_cmd_name, safe_cmd_desc });
            }
        }
        return out.toOwnedSlice();
    }

    return error.PluginNotFound;
}

pub fn run(allocator: std.mem.Allocator, ctx: PluginContext) !PluginRunResult {
    const plugins = try list(allocator, ctx.cwd);
    defer freeList(allocator, plugins);

    var last_output = try allocator.dupe(u8, "");
    errdefer allocator.free(last_output);
    var ran = false;

    for (plugins) |plugin| {
        if (!plugin.enabled) continue;
        if (!supportsEvent(&plugin, ctx.event)) continue;
        ran = true;

        var result = try runSingle(allocator, plugin, ctx);
        defer result.deinit(allocator);

        // Allocate, then free: the errdefer above frees `last_output`, so a
        // failed allocation after the free freed it twice.
        const next_output = if (result.output.len > 0)
            try std.fmt.allocPrint(allocator, "[{s}] {s}", .{ plugin.name, result.output })
        else
            try allocator.dupe(u8, "");
        allocator.free(last_output);
        last_output = next_output;

        if (result.blocked) {
            return .{
                .ran = true,
                .blocked = true,
                .output = last_output,
            };
        }
    }

    return .{
        .ran = ran,
        .blocked = false,
        .output = last_output,
    };
}

pub fn freeList(allocator: std.mem.Allocator, plugins: []PluginSpec) void {
    for (plugins) |*plugin| plugin.deinit(allocator);
    allocator.free(plugins);
}

/// `--plugin-dir <path>` (repeatable) is passed through as a newline-separated
/// env value, set via `env.setOverride` from `main.zig` -- the same "spawner
/// sets env, reader reads it" pattern `core/agents.ENV_CLI_AGENTS_JSON` uses
/// for `--agents`, chosen for the same reason: every existing `list()` call
/// site keeps working unchanged. Newline is the separator rather than `:`
/// because a path may legitimately contain a colon, and `args.zig` already
/// rejects control characters in the flag value, so a path can never contain a
/// newline.
pub const ENV_CLI_PLUGIN_DIRS = "ZCODE_CLI_PLUGIN_DIRS";

/// Load each `--plugin-dir` value: normally one plugin, or -- when the value
/// turns out to be a folder of plugins -- each qualifying subfolder.
///
/// The flag usually names a plugin's OWN folder, in which case the path itself
/// is the plugin root and its manifest decides the plugin's name (which is why
/// the directory may be called anything at all).
/// The flag is an explicit operator action on the command line, so such a
/// plugin is trusted and enabled for the session, like the `--settings` scope
/// and unlike a plugin that merely happens to sit in the workspace.
///
/// Its origin is `.inline_dir`, so its id is `<name>@inline` -- "On for the
/// session unless [...] a settings file sets `"<name>@inline": false`". Keying
/// it `@local` instead (which is what a directory-walk-discovered install
/// gets) made the documented settings key unmatchable, so the only way to
/// switch one of these off was to stop passing the flag -- which a launcher
/// that passes it for you does not give you.
///
/// An entry with no readable manifest is skipped rather than fatal: the rest of
/// the session's plugins must still load. Skipping is not the same as silence,
/// though -- each skipped entry is recorded in `errors` (when the caller
/// supplied a list) so it can reach `system:init`'s `plugin_errors`.
fn appendCliPluginDirs(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(PluginSpec),
    cwd: []const u8,
    errors: ?*LoadErrorList,
) !void {
    const env_mod = @import("env.zig");
    const raw = env_mod.getOwned(allocator, ENV_CLI_PLUGIN_DIRS) catch return;
    defer allocator.free(raw);
    if (raw.len == 0) return;

    var it = std.mem.tokenizeScalar(u8, raw, '\n');
    while (it.next()) |entry| {
        const root_path = std.mem.trim(u8, entry, " \t\r");
        if (root_path.len == 0) continue;
        const found = manifestPathAlloc(allocator, root_path) catch |err| {
            recordLoadError(allocator, errors, cwd, root_path, .invalid_manifest, @errorName(err));
            continue;
        };
        const manifest_path = found orelse {
            // "Load a folder of plugins": "If the folder has no
            // `.claude-plugin/` directory and no plugin components at its top
            // level, Claude Code treats it as a folder of plugins. Each
            // immediate subfolder that has a `.claude-plugin/plugin.json`
            // manifest and no leading `.` in its name then loads as a separate
            // plugin. Everything else in the folder is skipped without an
            // error."
            //
            // Tried BEFORE the error below, because "no manifest here" is
            // exactly the state that makes a value a folder of plugins -- and
            // the docs' `.claude-plugin/` half is already settled by
            // `manifestPathAlloc` having missed: a folder that keeps a
            // `.claude-plugin/marketplace.json` beside its plugin folders
            // still loads them, "as long as that `.claude-plugin/` directory
            // holds no `plugin.json`".
            if (try appendPluginFolder(allocator, out, root_path, cwd, errors)) continue;

            // Tell the two apart, because they are different operator
            // mistakes: a typo'd path versus a real directory that is not a
            // plugin.
            const kind: LoadErrorKind = if (dirExists(root_path)) .missing_manifest else .missing_path;
            recordLoadError(allocator, errors, cwd, root_path, kind, switch (kind) {
                .missing_path => "plugin directory does not exist",
                else => "no plugin.json or .claude-plugin/plugin.json in the plugin directory",
            });
            continue;
        };
        defer allocator.free(manifest_path);
        const plugin = parseManifestFile(allocator, manifest_path, root_path, .user, .inline_dir, cwd, true) catch |err| {
            recordLoadError(allocator, errors, cwd, root_path, .invalid_manifest, @errorName(err));
            continue;
        };
        try out.append(plugin);
    }
}

/// Every component's default location at a plugin root, from the "Standard
/// layout" table in plugins/manifest-reference. Their presence at the top level
/// of a `--plugin-dir` value is what makes it a (manifest-less) plugin root
/// rather than a folder of plugins.
///
/// `SKILL.md` is on the list because the same table says "A plugin with
/// `SKILL.md` at its root, no `skills/`, and no `skills` key loads as a single
/// skill". `scripts/` is NOT: the table's own example carries one "plus a
/// `scripts/` folder that its hooks call", so it is ordinary baggage, and
/// counting it would stop a folder of plugins that keeps shared scripts beside
/// them from loading any of them.
const top_level_components = [_][]const u8{
    "skills",    "commands", "agents",
    "hooks",     "SKILL.md", ".mcp.json",
    ".lsp.json", "bin",      "output-styles",
    "workflows", "themes",   "monitors",
};

/// Whether `root_path` holds any plugin component at its top level.
fn hasTopLevelComponents(allocator: std.mem.Allocator, root_path: []const u8) bool {
    for (top_level_components) |name| {
        const p = std.fs.path.join(allocator, &.{ root_path, name }) catch continue;
        defer allocator.free(p);
        if (dirExists(p) or fileExists(p)) return true;
    }
    return false;
}

/// "Load a folder of plugins": treat `root_path` as a folder whose immediate
/// subfolders are plugins, and append each one that qualifies.
///
/// Returns `false` when `root_path` is not a folder of plugins at all (it does
/// not exist, is not a directory, or carries plugin components at its top
/// level, which makes it a plugin root with a missing manifest instead) or when
/// no subfolder qualified -- so the caller can fall back to recording the load
/// error it would otherwise have recorded.
///
/// Returning `false` on "none qualified" is a deliberate narrowing of
/// "everything else in the folder is skipped without an error": a folder that
/// yields no plugin at all is indistinguishable from the typo'd or
/// wrong-level path the error message is there to diagnose, and the docs' own
/// advice for that case ("If a plugin doesn't load, check its subfolder's name
/// and manifest") needs the operator to know the flag loaded nothing. The
/// per-subfolder skips the docs describe stay silent, which is what the rule
/// is about.
///
/// A subfolder whose manifest is REFUSED is not one of those silent skips: it
/// qualified as a plugin and then failed to load, so it is recorded in
/// `errors` like any other refusal. It also counts as the folder having been
/// handled, so the caller does not go on to blame the folder for having no
/// manifest when the real reason is one directory down.
fn appendPluginFolder(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(PluginSpec),
    root_path: []const u8,
    cwd: []const u8,
    errors: ?*LoadErrorList,
) !bool {
    if (hasTopLevelComponents(allocator, root_path)) return false;

    var dir = std.Io.Dir.cwd().openDir(rt.io, root_path, .{ .iterate = true }) catch return false;
    defer dir.close(rt.io);

    var loaded: usize = 0;
    var refused: usize = 0;
    var it = dir.iterate();
    // `catch null` ends the walk rather than failing the whole plugin load:
    // discovery here is best-effort, like `appendPluginsFromRoot`'s own scan.
    while (it.next(rt.io) catch null) |entry| {
        // "Each immediate subfolder that has a `.claude-plugin/plugin.json`
        // manifest and no leading `.` in its name". A symlinked directory
        // reports as `.sym_link`, not `.directory`, so it is skipped with
        // everything else that is not a folder.
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;

        const sub_path = try std.fs.path.join(allocator, &.{ root_path, entry.name });
        defer allocator.free(sub_path);

        // Only the `.claude-plugin/plugin.json` spelling qualifies a subfolder,
        // which is what the rule names -- `manifestPathAlloc`'s bare
        // `plugin.json` fallback is the older flat layout for a root the
        // operator pointed the flag AT, and accepting it here would turn any
        // folder holding unrelated `plugin.json` files into a plugin fleet.
        const manifest_path = try std.fs.path.join(allocator, &.{ sub_path, ".claude-plugin", "plugin.json" });
        defer allocator.free(manifest_path);
        if (!fileExists(manifest_path)) continue;

        // Same scope, origin and trust as a directly-named `--plugin-dir`
        // plugin: the operator named the folder that holds it on the command
        // line, so each one is "on for the session unless a settings file sets
        // `\"<name>@inline\": false`".
        const plugin = parseManifestFile(allocator, manifest_path, sub_path, .user, .inline_dir, cwd, true) catch |err| {
            recordLoadError(allocator, errors, cwd, sub_path, .invalid_manifest, @errorName(err));
            refused += 1;
            continue;
        };
        try out.append(plugin);
        loaded += 1;
    }
    return loaded > 0 or refused > 0;
}

/// Append one `LoadError` describing `root_path`, if the caller asked for
/// them. Best-effort: an allocation failure drops the record (see
/// `listWithErrors`). `message` is borrowed and copied.
fn recordLoadError(
    allocator: std.mem.Allocator,
    errors: ?*LoadErrorList,
    cwd: []const u8,
    root_path: []const u8,
    kind: LoadErrorKind,
    message: []const u8,
) void {
    const list_ptr = errors orelse return;

    // The documented `path` is "the resolved absolute path", so a relative
    // `--plugin-dir` value is joined onto the session cwd rather than passed
    // through as typed.
    const abs = if (std.fs.path.isAbsolute(root_path))
        allocator.dupe(u8, root_path) catch return
    else
        std.fs.path.join(allocator, &.{ cwd, root_path }) catch return;

    const base = std.fs.path.basename(root_path);
    const plugin = allocator.dupe(u8, if (base.len > 0) base else root_path) catch {
        allocator.free(abs);
        return;
    };

    const msg = allocator.dupe(u8, message) catch {
        allocator.free(abs);
        allocator.free(plugin);
        return;
    };

    list_ptr.append(.{
        .plugin = plugin,
        .kind = kind,
        .message = msg,
        .path = abs,
    }) catch {
        allocator.free(abs);
        allocator.free(plugin);
        allocator.free(msg);
    };
}

/// Whether `path` names a directory that can be opened. Distinguishes "the
/// `--plugin-dir` path is wrong" from "the directory is there but carries no
/// manifest".
fn dirExists(path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(rt.io, path, .{}) catch return false;
    dir.close(rt.io);
    return true;
}

/// Where a plugin directory's manifest lives, or null when it has none.
///
/// Two spellings, checked in the documented order: `.claude-plugin/plugin.json`
/// (what "Create a plugin" tells authors to write, and what a plugin published
/// to a marketplace carries) and a bare `plugin.json` at the plugin root (the
/// older flat layout, which zcode's own installed plugins use). Only the flat
/// one was ever looked at, so a plugin laid out the way the docs describe was
/// invisible -- its skills, commands, agents and hooks all silently absent.
/// Caller owns the result.
fn manifestPathAlloc(allocator: std.mem.Allocator, root_path: []const u8) !?[]u8 {
    const nested = try std.fs.path.join(allocator, &.{ root_path, ".claude-plugin", "plugin.json" });
    if (fileExists(nested)) return nested;
    allocator.free(nested);

    const flat = try std.fs.path.join(allocator, &.{ root_path, "plugin.json" });
    if (fileExists(flat)) return flat;
    allocator.free(flat);

    return null;
}

/// Walk one installed-plugin root and append every plugin it holds.
///
/// `errors` carries the same contract as `appendCliPluginDirs`: a refused
/// manifest is skipped rather than fatal, and the skip is RECORDED so it can
/// reach `system:init`'s `plugin_errors`. The two paths have to agree on that,
/// because the surface a host feature-detects against makes no distinction
/// between an installed plugin and a sideloaded one -- and an installed
/// plugin's refusal is the one the user is LESS likely to have caused in this
/// session, so it needs the report more, not less.
fn appendPluginsFromRoot(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(PluginSpec),
    root: []const u8,
    scope: PluginScope,
    cwd: []const u8,
    trust_default: bool,
    errors: ?*LoadErrorList,
) !void {
    var dir = std.Io.Dir.cwd().openDir(rt.io, root, .{ .iterate = true }) catch return;
    defer dir.close(rt.io);

    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind != .directory) continue;
        const root_path = try std.fs.path.join(allocator, &.{ root, entry.name });
        defer allocator.free(root_path);

        const manifest_path = (try manifestPathAlloc(allocator, root_path)) orelse continue;
        defer allocator.free(manifest_path);

        // A manifest zcode refuses means "the plugin doesn't load" -- not "no
        // plugin loads". One broken or unvalidatable manifest in an installed
        // root used to abort the whole walk, which failed every OTHER
        // installed plugin (and, through `main.zig`, exited `plugins list`
        // non-zero) over a file the user may not even know is there.
        //
        // Dropping that exit code is only safe because the refusal still has
        // somewhere to go: `parseManifestFile` names the file on stderr for
        // every refusal arm, and the `recordLoadError` below puts it in
        // `plugin_errors` for a host that is not reading a terminal.
        const plugin = parseManifestFile(allocator, manifest_path, root_path, scope, .local, cwd, trust_default) catch |err| switch (err) {
            error.InvalidPluginManifest => {
                recordLoadError(allocator, errors, cwd, root_path, .invalid_manifest, @errorName(err));
                continue;
            },
            else => return err,
        };
        try out.append(plugin);
    }
}

fn parseManifestFile(
    allocator: std.mem.Allocator,
    manifest_path: []const u8,
    root_path: []const u8,
    scope: PluginScope,
    origin: PluginOrigin,
    cwd: []const u8,
    trust_default: bool,
) !PluginSpec {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, manifest_path, allocator, .limited(256 * 1024));
    defer allocator.free(bytes);

    // BOM-tolerant: a plugin manifest written from PowerShell or
    // notepad ships with \xEF\xBB\xBF, which std.json refuses.
    const parse_helpers_mod = @import("parse_helpers.zig");
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, parse_helpers_mod.stripBom(bytes), .{}) catch |err| switch (err) {
        // A malformed plugin manifest used to leak
        // `error.SyntaxError (provider=..., model=...)` through the
        // agent-runtime envelope on `zcode plugins list`. Name the
        // offending file so the user can fix it without guessing.
        error.SyntaxError, error.UnexpectedToken, error.InvalidCharacter, error.UnexpectedEndOfInput => {
            std_io.stderrWriter().print(
                "error: plugins: invalid JSON in plugin manifest ({s}): {s}\n  - Fix the file's JSON or `zcode plugins uninstall <name>` to remove the broken plugin.\n",
                .{ @errorName(err), manifest_path },
            ) catch {};
            return error.InvalidPluginManifest;
        },
        else => return err,
    };
    defer parsed.deinit();

    // Every refusal arm from here down names the file on stderr, same as the
    // invalid-JSON arm above. A silent arm is worse than no check at all: the
    // plugin's skills, commands and hooks are all simply absent, and the user
    // gets no clue which file to look at (the directory walk that calls this
    // deliberately does not fail, so there is no exit code to notice either).
    if (parsed.value != .object) {
        std_io.stderrWriter().print(
            "error: plugins: plugin manifest is not a JSON object: {s}\n  - Rewrite the file as a single `{{ \"name\": ... }}` object, or `zcode plugins uninstall <name>` to remove the broken plugin.\n",
            .{manifest_path},
        ) catch {};
        return error.InvalidPluginManifest;
    }
    const obj = parsed.value.object;

    // The manifest's strict sub-objects are validated BEFORE anything is read
    // out of it, so a manifest that fails contributes nothing at all -- not a
    // hook matcher, not an MCP server, not a command preamble. See
    // `validateStrictObjects`.
    try validateStrictObjects(obj, manifest_path);

    // `name` is the plugin's identity, not a nicety: the `name@marketplace` id
    // every settings key, policy entry and command prefix is built from comes
    // out of it, so there is nothing to load without it.
    const name = getString(obj, "name") orelse {
        std_io.stderrWriter().print(
            "error: plugins: plugin manifest has no \"name\" string: {s}\n  - Add a top-level `\"name\"` naming the plugin; it is the id settings keys and command prefixes use.\n",
            .{manifest_path},
        ) catch {};
        return error.InvalidPluginManifest;
    };
    const description = getString(obj, "description") orelse "";
    const entrypoint = getString(obj, "entrypoint") orelse "plugin.sh";
    const compatibility = getString(obj, "compatibility") orelse "zcode-plugin-api/v1";
    const isolation = getString(obj, "isolation") orelse "subprocess";

    // Canonical `name@origin` id. A plugin discovered by directory walk carries
    // no remote source, so it is `@local`; one sideloaded with `--plugin-dir`
    // is `@inline`, the origin name the docs reserve for a session-only plugin.
    // The persisted enabledPlugins map (plugins-01) keys on this id; an absent
    // entry falls back to `trust_default`.
    const id = try plugin_settings.pluginId(allocator, name, origin.marketplace());
    errdefer allocator.free(id);

    // The id a PREVIOUS zcode gave this same plugin, when that differs
    // (`<name>@local` for a sideloaded plugin, which only became
    // `<name>@inline` in bench-r14). Every on-disk entry that switches such a
    // plugin off -- a user's `zcode plugins disable`/`disable-all`, or an
    // administrator's `policy_plugins.json` -- spells it the old way, so both
    // lookups below have to read it or the rename fails OPEN and turns those
    // plugins silently back on. See `PluginOrigin.legacyMarketplace`.
    const legacy_id: ?[]u8 = if (origin.legacyMarketplace()) |legacy_mkt|
        try plugin_settings.pluginId(allocator, name, legacy_mkt)
    else
        null;
    defer if (legacy_id) |lid| allocator.free(lid);

    // Where the plugin came from, as recorded when zcode installed it (NET-11).
    // A `--plugin-dir` plugin's source is its directory. Null when nothing was
    // recorded (copied in by hand, installed by another tool, shipped inside a
    // checkout).
    var record = readInstallRecord(allocator, root_path);
    defer record.deinit(allocator);
    const recorded_source: ?[]const u8 = if (origin == .inline_dir) root_path else record.source;
    const catalog_id: ?[]u8 = if (record.catalog) |c|
        (plugin_settings.pluginId(allocator, name, c) catch null)
    else
        null;
    defer if (catalog_id) |c| allocator.free(c);

    // Built in a named local rather than as `&.{ id, lid }` inside an `if`
    // arm: the lifetime of a pointer to a literal is its enclosing BLOCK, so
    // an address taken in a branch and used after it would dangle.
    var policy_id_buf: [3][]const u8 = .{ id, id, id };
    var policy_id_count: usize = 1;
    if (legacy_id) |lid| {
        policy_id_buf[policy_id_count] = lid;
        policy_id_count += 1;
    }
    // `name@<catalog>` as well, so an administrator can block one catalog's
    // copy of a name without touching another's.
    if (catalog_id) |cid| {
        policy_id_buf[policy_id_count] = cid;
        policy_id_count += 1;
    }
    const policy_ids: []const []const u8 = policy_id_buf[0..policy_id_count];

    // Managed source policy (`plugin_marketplace_*`): enforced for plugins that
    // were installed before it was set, and for `--plugin-dir`, not only at the
    // next install. A plugin whose source is unknown does not pass an
    // allowlist.
    const source_allowed = security.pluginSourceAllowed(allocator, recorded_source);
    if (!source_allowed) noteSourceRefused(name, recorded_source);

    // Org policy (plugins-07) is the strongest authority: a force-disabled
    // plugin (`policySettings.enabledPlugins[id] === false`) is `enabled == false`
    // regardless of the user/workspace `enabledPlugins` map or trust. A policy
    // file that is deployed but unusable disables EVERY plugin (fail closed,
    // NET-22) while `plugins list` keeps working; `plugin_policy.readPolicy`
    // names the file once on stderr.
    //
    // `enabled` is the ONLY gate on everything a plugin contributes that
    // executes -- its manifest `hooks` matchers, its `hooks/hooks.json`, its
    // `commands/` shell preambles, its MCP servers -- so for a `.workspace`
    // plugin (one that ships inside the checkout) `trust_default` is a CEILING
    // inside `effectiveEnabled`, not a default: a committed `enabledPlugins`
    // entry may only disable it. See `plugin_settings.workspaceTrustIsACeiling`.
    const effective_enabled = if (!source_allowed or (plugin_policy.isAnyBlockedByPolicy(allocator, policy_ids) catch true))
        false
    else
        try plugin_settings.effectiveEnabledWithLegacyId(allocator, cwd, id, legacy_id, scope, trust_default);

    // Version derivation (plugins-12): a manifest `version` wins; absent, fall
    // back to the install dir's git short SHA (so cache keys differ across
    // commits), then `"unknown"`. Replaces the old single `"0.1.0"` fallback.
    const version = try plugin_version.calculateVersion(allocator, .{
        .plugin_id = id,
        .manifest_version = getString(obj, "version"),
        .install_path = root_path,
    });
    errdefer allocator.free(version);

    const parsed_commands = try parseCommands(allocator, obj.get("commands"));

    return .{
        .name = try allocator.dupe(u8, name),
        .version = version,
        .description = try allocator.dupe(u8, description),
        .entrypoint = try allocator.dupe(u8, entrypoint),
        .compatibility = try allocator.dupe(u8, compatibility),
        .isolation = try allocator.dupe(u8, isolation),
        .source_path = try allocator.dupe(u8, manifest_path),
        .root_path = try allocator.dupe(u8, root_path),
        .scope = scope,
        .origin = origin,
        .plugin_id = id,
        .enabled = effective_enabled,
        .permissions = try parseStringArray(allocator, obj.get("permissions")),
        .events = try parseEventArray(allocator, obj.get("events")),
        .commands = parsed_commands.entries,
        .command_paths = parsed_commands.paths,
        .commands_declared = parsed_commands.declared,
        .mcp_servers = try parsePluginMcpServers(allocator, obj.get("mcpServers"), name),
        .hook_matchers = try parseHookMatchers(allocator, obj.get("hooks")),
        .dependencies = try parseStringArray(allocator, obj.get("dependencies")),
        .lsp_servers = try lsp_config.LspServerConfig.parseManifestArray(allocator, obj.get("lspServers")),
    };
}

// --- strict sub-objects (plugins/manifest-reference, "Unrecognized fields") --
//
// "An unrecognized top-level key is stripped, and an unrecognized key inside a
// `userConfig` option, `channels` entry, `lspServers` config, or `monitors`
// entry is rejected:
//
//   - Top-level fields: the field is stripped and the plugin loads [...]
//   - Strict objects: `userConfig` options, `channels` entries, `lspServers`
//     configs, and `monitors` entries are strict. An unknown key inside one is
//     an error, and the plugin doesn't load"
//
// The asymmetry is the whole point, so the check below is deliberately NOT
// applied one level up: the top level keeps ignoring keys it does not know.
//
// Why this has to fail closed rather than warn: everything a plugin
// contributes that EXECUTES -- its `hooks` matchers, its `hooks/hooks.json`,
// its `commands/` shell preambles, its MCP and LSP servers, its monitors --
// hangs off a manifest zcode accepted. A loader that merely warns about a key
// it cannot interpret runs third-party code off a manifest it never managed to
// validate, with no way to tell a typo from a field whose meaning it is
// missing. So an unknown key in a strict object returns
// `error.InvalidPluginManifest`, the same refusal the invalid-JSON arm above
// produces: the plugin is skipped, the refusal is recorded as a
// `plugin_errors` entry by both the installed-root walk and the `--plugin-dir`
// one, and the session lives on. (The per-subfolder skips inside a folder of
// plugins stay silent, which is the one case the docs ask for.)

/// One strict object shape: the name the docs give it, and every key it may
/// carry.
const StrictShape = struct {
    /// How the diagnostic names this shape, in the docs' own words.
    what: []const u8,
    /// The complete set of accepted keys.
    keys: []const []const u8,
};

/// A `userConfig` option (manifest-reference, "User configuration"). Also the
/// shape of each option inside a `channels` entry's own `userConfig`, which
/// the docs define as "the same shape as top-level `userConfig`".
const user_config_option_shape: StrictShape = .{
    .what = "userConfig option",
    .keys = &.{
        "type",    "title",   "description", "required",
        "default", "options", "multiple",    "sensitive",
        "min",     "max",
    },
};

/// A `channels` entry (manifest-reference, "Channels").
const channels_entry_shape: StrictShape = .{
    .what = "channels entry",
    .keys = &.{ "server", "displayName", "userConfig" },
};

/// One `lspServers` config (manifest-reference, "`lspServers`"). `name` is not
/// in that table because the docs key each config by server name in a map;
/// zcode's own manifest spelling is an ARRAY of configs that carry their name
/// inline (see `lsp_config.LspServerConfig.parseManifestArray`), so `name` is
/// accepted here as that spelling's key rather than as an extra field.
const lsp_server_config_shape: StrictShape = .{
    .what = "lspServers config",
    .keys = &.{
        "command",        "extensionToLanguage",   "args",           "transport",
        "env",            "initializationOptions", "settings",       "workspaceFolder",
        "startupTimeout", "shutdownTimeout",       "requestTimeout", "restartOnCrash",
        "maxRestarts",    "diagnostics",           "name",
    },
};

/// One `experimental.monitors` entry (manifest-reference, "`monitors`").
const monitors_entry_shape: StrictShape = .{
    .what = "monitors entry",
    .keys = &.{ "name", "command", "description", "when" },
};

/// Reject the manifest when any of its four strict sub-object shapes carries a
/// key this version does not know. The diagnostic names the offending object
/// by whatever identifies it -- its map key, or its own `server`/`name` field
/// in the array shapes -- so the author can find it.
fn validateStrictObjects(obj: std.json.ObjectMap, manifest_path: []const u8) error{InvalidPluginManifest}!void {
    try validateUserConfigMap(obj.get("userConfig"), manifest_path);

    if (obj.get("channels")) |channels| {
        if (channels == .array) {
            for (channels.array.items) |entry| {
                if (entry != .object) continue;
                try validateStrictObject(entry.object, channels_entry_shape, getString(entry.object, "server") orelse "", manifest_path);
                // A channel's own `userConfig` options are the same strict
                // shape as the top-level ones.
                try validateUserConfigMap(entry.object.get("userConfig"), manifest_path);
            }
        }
    }

    try validateLspServers(obj.get("lspServers"), manifest_path);

    // `experimental.monitors` is the documented home. A top-level `monitors`
    // key "still loads, with a `claude plugin validate` warning", so entries
    // spelled there are just as strict.
    try validateMonitors(obj.get("monitors"), manifest_path);
    if (obj.get("experimental")) |experimental| {
        if (experimental == .object) try validateMonitors(experimental.object.get("monitors"), manifest_path);
    }
}

/// Validate a `userConfig` map: each value is one strict option object.
fn validateUserConfigMap(value: ?std.json.Value, manifest_path: []const u8) error{InvalidPluginManifest}!void {
    const v = value orelse return;
    if (v != .object) return;
    var it = v.object.iterator();
    while (it.next()) |entry| {
        const option = entry.value_ptr.*;
        if (option != .object) continue;
        try validateStrictObject(option.object, user_config_option_shape, entry.key_ptr.*, manifest_path);
    }
}

/// Validate `lspServers` in any of its documented shapes: a `.json` path
/// (nothing inline to check), an inline map of server name to config, or an
/// array mixing paths and configs.
fn validateLspServers(value: ?std.json.Value, manifest_path: []const u8) error{InvalidPluginManifest}!void {
    const v = value orelse return;
    switch (v) {
        .object => {
            var it = v.object.iterator();
            while (it.next()) |entry| {
                const cfg = entry.value_ptr.*;
                if (cfg != .object) continue;
                try validateStrictObject(cfg.object, lsp_server_config_shape, entry.key_ptr.*, manifest_path);
            }
        },
        .array => for (v.array.items) |item| {
            if (item != .object) continue;
            try validateStrictObject(item.object, lsp_server_config_shape, getString(item.object, "name") orelse "", manifest_path);
        },
        else => {},
    }
}

/// Validate a `monitors` value: a `.json` path (nothing inline to check) or
/// the inline array of strict entries.
fn validateMonitors(value: ?std.json.Value, manifest_path: []const u8) error{InvalidPluginManifest}!void {
    const v = value orelse return;
    if (v != .array) return;
    for (v.array.items) |item| {
        if (item != .object) continue;
        try validateStrictObject(item.object, monitors_entry_shape, getString(item.object, "name") orelse "", manifest_path);
    }
}

/// The one place a strict shape is enforced. Prints a diagnostic naming the
/// file, the shape, the owning key and the offending key -- the same "name the
/// offending file so the user can fix it without guessing" rule the
/// invalid-JSON arm follows -- and returns `error.InvalidPluginManifest`.
fn validateStrictObject(
    obj: std.json.ObjectMap,
    shape: StrictShape,
    owner: []const u8,
    manifest_path: []const u8,
) error{InvalidPluginManifest}!void {
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (strictShapeAccepts(shape, key)) continue;

        // Plugin-supplied text reaches a terminal here, so both the key and
        // the owning key go through the same escaping every other
        // plugin-sourced diagnostic uses.
        var key_buf: [160]u8 = undefined;
        var owner_buf: [160]u8 = undefined;
        std_io.stderrWriter().print(
            "error: plugins: unrecognized key \"{s}\" in the {s} \"{s}\" of plugin manifest: {s}\n" ++
                "  - A userConfig option, channels entry, lspServers config or monitors entry is a strict object: remove the key or correct its spelling.\n",
            .{
                safeKeyForDisplay(&key_buf, key),
                shape.what,
                safeKeyForDisplay(&owner_buf, owner),
                manifest_path,
            },
        ) catch {};
        return error.InvalidPluginManifest;
    }
}

/// `display_safe.sanitize`'s `\xHH` rewrite, into a fixed buffer and capped
/// with `...`, so the strict-object diagnostic needs no allocator (it runs on
/// the refusal path, where allocation failure would lose the message).
fn safeKeyForDisplay(buf: *[160]u8, value: []const u8) []const u8 {
    const hex = "0123456789abcdef";
    const limit = buf.len - 3; // leave room for the "..." marker
    var n: usize = 0;
    for (value) |b| {
        const needed: usize = if (b < 0x20 or b == 0x7f) 4 else 1;
        if (n + needed > limit) {
            @memcpy(buf[n..][0..3], "...");
            return buf[0 .. n + 3];
        }
        if (needed == 4) {
            buf[n] = '\\';
            buf[n + 1] = 'x';
            buf[n + 2] = hex[b >> 4];
            buf[n + 3] = hex[b & 0x0f];
        } else {
            buf[n] = b;
        }
        n += needed;
    }
    return buf[0..n];
}

/// Whether `shape` accepts `key`. No general escape hatch: `$schema` is a
/// documented TOP-LEVEL field ("Claude Code ignores it at load time") and the
/// docs do not list it inside any strict object, so it is not exempted here
/// either -- a key whose meaning is not documented for this shape is exactly
/// what the check is for.
fn strictShapeAccepts(shape: StrictShape, key: []const u8) bool {
    for (shape.keys) |allowed| {
        if (std.mem.eql(u8, allowed, key)) return true;
    }
    return false;
}

/// Parse a plugin manifest's `hooks` object (plugins-02) into a flat list of
/// `PluginHookMatcher`. The reference shape is:
///
///   "hooks": { "PreToolUse": [ { "matcher": "Bash",
///       "hooks": [ {"command": "./h.sh"} ] } ], ... }
///
/// keyed by the full PascalCase event name (mapped through
/// `hook_event.fromName`, covering all 26 events). A malformed or missing block
/// yields an empty slice (a broken `hooks` must not break `plugins list`).
/// Entries with no resolvable `command` (or `entrypoint`) are skipped. The
/// `matcher` defaults to "*" (match all) when absent; an unknown event name is
/// skipped.
fn parseHookMatchers(allocator: std.mem.Allocator, value: ?std.json.Value) ![]PluginHookMatcher {
    const v = value orelse return &.{};
    if (v != .object) return &.{};

    var out = std.array_list.Managed(PluginHookMatcher).init(allocator);
    errdefer {
        for (out.items) |*m| m.deinit(allocator);
        out.deinit();
    }

    var it = v.object.iterator();
    while (it.next()) |entry| {
        const event = hook_event.fromName(entry.key_ptr.*) orelse continue;
        const groups = entry.value_ptr.*;
        if (groups != .array) continue;
        for (groups.array.items) |group| {
            if (group != .object) continue;
            const matcher = getString(group.object, "matcher") orelse "*";
            const inner = group.object.get("hooks") orelse continue;
            if (inner != .array) continue;
            for (inner.array.items) |h| {
                if (h != .object) continue;
                // Reference inner hook entries carry a `command` for the plugin
                // subprocess path; accept `entrypoint` as a fallback spelling so a
                // plugin can reuse its top-level entrypoint name.
                const command = getString(h.object, "command") orelse
                    getString(h.object, "entrypoint") orelse continue;
                if (command.len == 0) continue;

                try out.ensureUnusedCapacity(1);
                const dup_matcher = try allocator.dupe(u8, matcher);
                errdefer allocator.free(dup_matcher);
                const dup_command = try allocator.dupe(u8, command);
                out.appendAssumeCapacity(.{
                    .event = event,
                    .tool_matcher = dup_matcher,
                    .command = dup_command,
                });
            }
        }
    }

    return out.toOwnedSlice();
}

/// Parse a plugin manifest's `mcpServers` object into structured
/// `ServerConfig`s (mcp-11). Each server name is namespaced
/// `plugin:<plugin-name>:<server>` and stamped with `plugin_source` set to the
/// plugin name so the merge/dedup layer can attribute it. A malformed or
/// missing block yields an empty slice (no error - a broken `mcpServers` must
/// not break `plugins list`). Mirrors the namespaced plugin-server load at
/// `services/mcp/config.ts:1114-1229`.
fn parsePluginMcpServers(
    allocator: std.mem.Allocator,
    value: ?std.json.Value,
    plugin_name: []const u8,
) ![]mcp_config.ServerConfig {
    const v = value orelse return &.{};
    if (v != .object) return &.{};

    var out = std.array_list.Managed(mcp_config.ServerConfig).init(allocator);
    errdefer {
        for (out.items) |*s| s.deinit(allocator);
        out.deinit();
    }

    var it = v.object.iterator();
    while (it.next()) |entry| {
        const server_name = entry.key_ptr.*;
        if (entry.value_ptr.* != .object) continue;

        // Build a one-server `.mcp.json`-shaped body and reuse the canonical
        // parser so plugin servers go through the same validation as project
        // servers. The plugin scope is tagged `dynamic` (plugin-provided is not
        // one of project/user/local), then re-namespaced + plugin-stamped. The
        // server name and value are emitted via the JSON stringifier so a name
        // containing JSON metacharacters is escaped correctly.
        var body = std_io.StringBuilder.init(allocator);
        defer body.deinit();
        try body.writer().writeAll("{\"mcpServers\":{");
        try std.json.Stringify.value(server_name, .{}, body.writer());
        try body.writer().writeByte(':');
        try std.json.Stringify.value(entry.value_ptr.*, .{}, body.writer());
        try body.writer().writeAll("}}");

        var result = try mcp_config.parseMcpJson(allocator, body.items(), .dynamic, false);
        // The parsed server structs are MOVED out of result.servers one at a
        // time below. `consumed` tracks how many have been moved into `out` so
        // an error mid-loop frees the not-yet-moved tail; deinitErrorsOnly then
        // frees the errors and the (now-consumed) backing slice.
        var consumed: usize = 0;
        errdefer {
            for (result.servers[consumed..]) |*s| s.deinit(allocator);
        }
        defer result.deinitErrorsOnly(allocator);
        for (result.servers) |srv| {
            var stamped = srv;
            // Counted BEFORE the treatment runs: from here on this entry's
            // ownership is ours alone, so the errdefer above must not also
            // free it.
            consumed += 1;
            if (applyPluginServerTreatment(allocator, &stamped, plugin_name)) |keep| {
                if (!keep) {
                    stamped.deinit(allocator);
                    continue;
                }
                out.append(stamped) catch |err| {
                    stamped.deinit(allocator);
                    return err;
                };
            } else |err| {
                stamped.deinit(allocator);
                return err;
            }
        }
    }

    return out.toOwnedSlice();
}

/// The id a plugin-contributed MCP server is merged and addressed under. Spelt
/// once so a reader looking a plugin server up by name (the "declared but not
/// connected" warning in `agent_runtime.zig`, say) cannot drift from the id the
/// stamp actually produced. Caller owns the result.
pub fn namespacedServerName(
    allocator: std.mem.Allocator,
    plugin_name: []const u8,
    server_name: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "plugin:{s}:{s}", .{ plugin_name, server_name });
}

/// The whole of the plugin bargain for one parsed MCP server: refuse the two
/// unsafe shapes, then namespace the entry `plugin:<plugin>:<server>` and stamp
/// it with `plugin_source` so the merge/dedup layer can attribute it.
///
/// Returns false when the server must be dropped; `srv` is then still fully
/// owned by the caller (which deinits it). On error `srv` is likewise
/// untouched and still owned by the caller -- the two allocations are made
/// before either field is replaced, so there is no half-stamped state.
///
/// Factored out because there is now a SECOND way a plugin contributes a
/// server (the inline `mcpServers` block of a `<plugin root>/agents/*.md`
/// agent file running as the main session, via
/// `stampPluginContributedServers`). Four rules applied in one place beats
/// four rules applied in two, where one of them goes missing.
fn applyPluginServerTreatment(
    allocator: std.mem.Allocator,
    srv: *mcp_config.ServerConfig,
    plugin_name: []const u8,
) !bool {
    // Path-traversal guard (plugins-03). A stdio `command` that is a relative
    // path escaping the plugin root (contains "..") is rejected so a manifest
    // can't point the spawn at a file outside its install dir. Absolute
    // commands and bare names resolved on $PATH (node, python, ...) are
    // allowed; only a relative `..` path is unsafe.
    if (srv.type == .stdio or srv.type == .sdk) {
        if (srv.command) |cmd| {
            if (!std.fs.path.isAbsolute(cmd) and std.mem.indexOf(u8, cmd, "..") != null) return false;
        }
    }

    // .mcpb / DXT bundle download+extraction is out of scope for this phase
    // (it needs a hosted bundle format + the interactive /plugin config menu).
    // A server entry that points at an .mcpb bundle is skipped with a one-time
    // stderr notice rather than silently ignored, so the operator knows to
    // declare a plain stdio/http entry.
    if (referencesMcpbBundle(srv)) {
        noteMcpbUnsupportedOnce(plugin_name);
        return false;
    }

    const namespaced = try namespacedServerName(allocator, plugin_name, srv.name);
    const source = allocator.dupe(u8, plugin_name) catch |err| {
        allocator.free(namespaced);
        return err;
    };
    allocator.free(srv.name);
    srv.name = namespaced;
    if (srv.plugin_source) |p| allocator.free(p);
    srv.plugin_source = source;
    return true;
}

/// Give servers that were parsed somewhere other than a plugin manifest, but
/// are nonetheless contributed BY a plugin, exactly the treatment a manifest's
/// own `mcpServers` block gets. Today's one caller is the inline `mcpServers`
/// block of a `<plugin root>/agents/*.md` agent file that is running as the
/// main session (`--agent <name>`): third-party content naming a `command` to
/// spawn, which must not reach the merge as if the developer had written it.
///
/// Takes ownership of `servers` (always consumed, including on error) and
/// returns a freshly-owned slice of the survivors. The caller merges the result
/// at `plugin` precedence -- the lowest -- where `dedup_plugins` can see it.
pub fn stampPluginContributedServers(
    allocator: std.mem.Allocator,
    servers: []mcp_config.ServerConfig,
    plugin_name: []const u8,
) ![]mcp_config.ServerConfig {
    var out = std.array_list.Managed(mcp_config.ServerConfig).init(allocator);
    // `next` is the index of the first entry whose ownership is still the
    // input slice's; everything below it has been moved into `out`, dropped,
    // or freed on the error path.
    var next: usize = 0;
    errdefer {
        for (out.items) |*s| s.deinit(allocator);
        out.deinit();
        for (servers[next..]) |*s| s.deinit(allocator);
        if (servers.len > 0) allocator.free(servers);
    }

    while (next < servers.len) {
        var srv = servers[next];
        next += 1;
        if (applyPluginServerTreatment(allocator, &srv, plugin_name)) |keep| {
            if (!keep) {
                srv.deinit(allocator);
                continue;
            }
            out.append(srv) catch |err| {
                srv.deinit(allocator);
                return err;
            };
        } else |err| {
            srv.deinit(allocator);
            return err;
        }
    }

    // Ordered so the errdefer above never double-frees `servers`: while it is
    // still the thing that would free the input slice, nothing else has.
    const owned = try out.toOwnedSlice();
    if (servers.len > 0) allocator.free(servers);
    return owned;
}

/// Whether a parsed server points at an `.mcpb`/DXT bundle (plugins-03,
/// out-of-scope). True when the stdio `command` or remote `url` ends in `.mcpb`
/// or `.dxt`. Bundle download + extraction is intentionally unsupported; such
/// entries are skipped with a one-time notice.
fn referencesMcpbBundle(srv: *const mcp_config.ServerConfig) bool {
    if (srv.command) |cmd| {
        if (std.mem.endsWith(u8, cmd, ".mcpb") or std.mem.endsWith(u8, cmd, ".dxt")) return true;
    }
    if (srv.url) |url| {
        if (std.mem.endsWith(u8, url, ".mcpb") or std.mem.endsWith(u8, url, ".dxt")) return true;
    }
    return false;
}

/// Emit the `.mcpb`-unsupported notice to stderr at most once per process, so a
/// catalog full of bundle-shipping plugins does not spam the operator. The flag
/// is a process-global one-shot guard (best-effort, not synchronized; plugin
/// parsing is single-threaded).
var mcpb_notice_emitted: bool = false;

fn noteMcpbUnsupportedOnce(plugin_name: []const u8) void {
    if (mcpb_notice_emitted) return;
    mcpb_notice_emitted = true;
    std_io.stderrWriter().print(
        "mcp: plugin '{s}' ships an .mcpb bundle, which is not supported; declare an mcpServers stdio/http entry instead\n",
        .{plugin_name},
    ) catch {};
}

fn parseStringArray(allocator: std.mem.Allocator, value: ?std.json.Value) ![]const []const u8 {
    const v = value orelse return allocator.alloc([]const u8, 0);
    if (v != .array) return allocator.alloc([]const u8, 0);

    var out = std.array_list.Managed([]const u8).init(allocator);
    defer out.deinit();
    for (v.array.items) |item| {
        if (item != .string) continue;
        try out.append(try allocator.dupe(u8, item.string));
    }
    return out.toOwnedSlice();
}

fn parseEventArray(allocator: std.mem.Allocator, value: ?std.json.Value) ![]PluginEvent {
    const v = value orelse return allocator.alloc(PluginEvent, 0);
    if (v != .array) return allocator.alloc(PluginEvent, 0);

    var out = std.array_list.Managed(PluginEvent).init(allocator);
    defer out.deinit();
    for (v.array.items) |item| {
        if (item != .string) continue;
        if (parseEvent(item.string)) |event| try out.append(event);
    }
    return out.toOwnedSlice();
}

/// The manifest `commands` key, parsed into the two things it can declare.
/// Owned by the caller, which moves the three fields straight onto the
/// `PluginSpec` (so a partial result is freed only by `PluginSpec.deinit`).
const ParsedCommands = struct {
    /// Whether the value DECLARED a command, which is what retires the
    /// `commands/` convention -- not whether the key was present. See
    /// `parseCommands`.
    declared: bool,
    paths: []const []const u8,
    entries: []PluginCommand,
};

/// Read the manifest `commands` key in every documented form.
///
/// `plugins/manifest-reference`, `commands`: the key "takes a path, an array
/// of paths, or an object map. A path names a flat `.md` command file or a
/// directory. In the object map, each key becomes the command name after the
/// plugin prefix." Each map value "sets exactly one of `source` or `content`,
/// and an entry that sets both or neither fails validation."
///
/// An array may mix path strings with the legacy `{name, description}`
/// metadata objects zcode accepted before, so neither shape has to be guessed
/// from the other. A malformed value yields nothing rather than failing the
/// whole manifest -- same contract as `parseHookMatchers`.
///
/// `declared` answers a narrower question than "was the key present": did the
/// value declare something that can YIELD a command? Only then does the key
/// replace the default `commands/` scan, and only then is a refusal
/// authoritative -- a rejection that still leaves the walk running is not a
/// rejection, so a declared path that is refused contributes nothing rather
/// than falling back to the very file the refusal was about. The string form,
/// an array holding at least one path string or at least one named entry with
/// a body, and the object map all declare. These do NOT:
///
///   - the legacy metadata array alone, which "contributes listing metadata
///     only" and is this repo's own documented example: a plugin that follows
///     `docs/PLUGIN_API.md` AND ships `commands/` must keep its commands,
///   - an empty array and an empty object: nothing declared, nothing refused,
///   - a JSON `null` and any non-string/array/object scalar.
///
/// Fail *open* for those: refusing them would delete working commands over a
/// key that asked for nothing, which is a strictly worse failure than loading
/// a folder whose owner never said to stop loading it.
fn parseCommands(allocator: std.mem.Allocator, value: ?std.json.Value) !ParsedCommands {
    const v = value orelse return .{ .declared = false, .paths = &.{}, .entries = &.{} };

    var path_list = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (path_list.items) |p| allocator.free(p);
        path_list.deinit();
    }
    var entries = std.array_list.Managed(PluginCommand).init(allocator);
    errdefer {
        for (entries.items) |*c| c.deinit(allocator);
        entries.deinit();
    }

    var declared = false;
    switch (v) {
        .string => |s| {
            declared = true;
            try path_list.append(try allocator.dupe(u8, s));
        },
        .array => |items| for (items.items) |item| switch (item) {
            .string => |s| {
                declared = true;
                try path_list.append(try allocator.dupe(u8, s));
            },
            .object => |obj| {
                const name = getString(obj, "name") orelse continue;
                // A named array object that points at a body declares a real
                // command; the legacy `{name, description}` metadata shape
                // names no body, so it declares nothing. An entry that sets
                // BOTH still declares -- it fails validation, and that
                // refusal has to stick.
                if (getString(obj, "source") != null or getString(obj, "content") != null) {
                    declared = true;
                }
                try entries.append(try parseCommandEntry(allocator, name, obj));
            },
            else => continue,
        },
        // The object map is the one shape whose keys ARE command names, so
        // any key declares a command even when its value fails validation.
        .object => |map| {
            declared = map.count() > 0;
            var it = map.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* != .object) continue;
                try entries.append(try parseCommandEntry(
                    allocator,
                    kv.key_ptr.*,
                    kv.value_ptr.object,
                ));
            }
        },
        else => {},
    }

    const owned_paths = try path_list.toOwnedSlice();
    errdefer freeStringList(allocator, owned_paths);
    return .{
        .declared = declared,
        .paths = owned_paths,
        .entries = try entries.toOwnedSlice(),
    };
}

/// One `commands` map value (or legacy metadata object) into a `PluginCommand`.
/// `name` is the map key, which "becomes the command name after the plugin
/// prefix"; for the legacy array shape it is the object's own `name`.
fn parseCommandEntry(
    allocator: std.mem.Allocator,
    name: []const u8,
    obj: std.json.ObjectMap,
) !PluginCommand {
    const dup_name = try allocator.dupe(u8, name);
    errdefer allocator.free(dup_name);
    const description = try allocator.dupe(u8, getString(obj, "description") orelse "");
    errdefer allocator.free(description);
    const argument_hint = try allocator.dupe(u8, getString(obj, "argumentHint") orelse
        getString(obj, "argument-hint") orelse "");
    errdefer allocator.free(argument_hint);
    const model = try allocator.dupe(u8, getString(obj, "model") orelse "");
    errdefer allocator.free(model);
    const allowed_tools = try parseStringArray(allocator, obj.get("allowedTools"));
    errdefer freeStringList(allocator, allowed_tools);

    // "an entry that sets both or neither fails validation": with no body to
    // trust, the entry is kept as metadata and contributes no command. Fail
    // closed -- an ambiguous declaration must not pick one of the two.
    const source = getString(obj, "source");
    const content = getString(obj, "content");
    const body: ?PluginCommandBody = if (source != null and content != null)
        null
    else if (source) |s|
        .{ .source = try allocator.dupe(u8, s) }
    else if (content) |c|
        .{ .content = try allocator.dupe(u8, c) }
    else
        null;

    return .{
        .name = dup_name,
        .description = description,
        .body = body,
        .argument_hint = argument_hint,
        .model = model,
        .allowed_tools = allowed_tools,
    };
}

/// Turn a plugin id into one path segment, the documented way: "`<id>` is the
/// plugin identifier with every character other than letters, digits, `_`, and
/// `-` replaced by `-`, so `my-plugin@my-marketplace` becomes
/// `my-plugin-my-marketplace`."
///
/// Not `cache_paths.sanitizePath`, which answers a different question: it also
/// folds `_` to `-` and caps long names with a hash suffix, both of which would
/// make the mapping above untrue. The rule here is total over the byte range,
/// which is also what keeps the result a single segment -- `/`, `\` and `.` are
/// all replaced, so no id can traverse out of the data root.
fn sanitizePluginIdSegment(allocator: std.mem.Allocator, plugin_id: []const u8) ![]u8 {
    if (plugin_id.len == 0) return error.InvalidPluginId;
    const out = try allocator.alloc(u8, plugin_id.len);
    for (plugin_id, 0..) |c, i| {
        const keep = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '_' or c == '-';
        out[i] = if (keep) c else '-';
    }
    return out;
}

/// `${CLAUDE_PLUGIN_DATA}` for one plugin: "a directory that survives updates,
/// for `node_modules`, virtual environments, and caches. It resolves to
/// `~/.claude/plugins/data/<id>/` and is created when first referenced."
///
/// zcode's own config home stands in for `~/.claude`, so the path is
/// `{zcode_home}/plugins/data/<sanitised id>`. The directory is created here,
/// because "created when first referenced" is the only reading that lets the
/// documented `SessionStart` example -- `cd "${CLAUDE_PLUGIN_DATA}" && npm
/// install` -- work on a first run.
///
/// It deliberately does NOT live under `${CLAUDE_PLUGIN_ROOT}`. The variable's
/// entire documented purpose is outliving that directory: "Each version has
/// its own cache directory, so the path changes when the plugin updates. Don't
/// write state there." A `<plugin_root>/data` is the one layout that cannot
/// keep the promise, and every spawn path that exports the pair has to agree
/// about which path it is -- `plugins.runSingle`, `plugin_hooks.runSingle` and
/// `hooks.runPluginFileHooks` all come here.
///
/// Sibling-safe with plugin discovery: `appendPluginsFromRoot` skips a
/// directory under the plugins root that carries no manifest, so `data/` is
/// not mistaken for an installed plugin.
///
/// Caller owns the returned path. A plugin whose data directory cannot be
/// created still gets the variable: the script decides what to do about an
/// unwritable cache, and a hook must not be cancelled over it.
pub fn dataDirAlloc(allocator: std.mem.Allocator, plugin_id: []const u8) ![]u8 {
    const segment = try sanitizePluginIdSegment(allocator, plugin_id);
    defer allocator.free(segment);

    var path_set = try paths.resolve(allocator);
    defer path_set.deinit(allocator);

    const dir = try std.fs.path.join(allocator, &.{ path_set.zcode_home, "plugins", "data", segment });
    std.Io.Dir.cwd().createDirPath(rt.io, dir) catch {};
    return dir;
}

fn runSingle(allocator: std.mem.Allocator, plugin: PluginSpec, ctx: PluginContext) !PluginRunResult {
    const entrypoint = try resolveEntrypoint(allocator, plugin.root_path, plugin.entrypoint);
    defer allocator.free(entrypoint);

    // Build a hardened env map for the plugin child process. Previously
    // we forwarded the entire parent environment via getEnvMap, which
    // leaked every provider API key (ANTHROPIC_API_KEY, OPENAI_API_KEY,
    // GEMINI_API_KEY, ...), the session encryption key, daemon bearer
    // token, and anything else in the operator's shell into untrusted
    // marketplace plugins. The allowlist below covers only the generic
    // shell variables a plugin might need to run; the ZCODE_PLUGIN_*
    // variables are then set explicitly below.
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    const forward_keys = [_][]const u8{
        "PATH", "HOME",   "USER",     "LOGNAME",     "SHELL", "TMPDIR", "TMP", "TEMP",
        "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "TERM",
    };
    for (forward_keys) |key| {
        const value = @import("env.zig").getOwned(allocator, key) catch continue;
        defer allocator.free(value);
        env_map.put(key, value) catch {};
    }

    const permissions = try joinStrings(allocator, plugin.permissions);
    defer allocator.free(permissions);

    // Cap the tool-args payload so a very large LLM-generated argument
    // can't blow past ARG_MAX and make the spawn fail with E2BIG. The
    // caller sees the plugin as "blocked" rather than silently bypassed
    // when that happens, but it's cleaner to truncate up front.
    const tool_args_cap: usize = 16 * 1024;
    const tool_args_slice = if (ctx.tool_args.len > tool_args_cap) ctx.tool_args[0..tool_args_cap] else ctx.tool_args;
    const tool_output_slice = if (ctx.tool_output.len > tool_args_cap) ctx.tool_output[0..tool_args_cap] else ctx.tool_output;

    try env_map.put("ZCODE_PLUGIN_NAME", plugin.name);
    try env_map.put("ZCODE_PLUGIN_VERSION", plugin.version);
    try env_map.put("ZCODE_PLUGIN_SCOPE", scopeName(plugin.scope));
    try env_map.put("ZCODE_PLUGIN_EVENT", eventName(ctx.event));
    try env_map.put("ZCODE_PLUGIN_PERMISSIONS", permissions);
    try env_map.put("ZCODE_CWD", ctx.cwd);
    try env_map.put("ZCODE_TOOL_NAME", ctx.tool_name);
    try env_map.put("ZCODE_TOOL_ARGS", tool_args_slice);
    try env_map.put("ZCODE_TOOL_OUTPUT", tool_output_slice);
    try env_map.put("ZCODE_TOOL_SUCCESS", if (ctx.tool_success) "1" else "0");
    // Phase 8 (compaction-05): expose the compaction trigger ("auto"/"manual",
    // or "compact" for the post-compaction SessionStart) so a hook can branch.
    try env_map.put("ZCODE_TRIGGER", ctx.trigger);

    // CLAUDE_* plugin alias set (PRD #534, hooks-09). Additive alongside
    // ZCODE_PLUGIN_*. CLAUDE_PLUGIN_ROOT is the plugin's install dir;
    // CLAUDE_PLUGIN_DATA is the update-surviving data dir keyed on the
    // plugin's id -- see `dataDirAlloc`, which all three spawn paths share.
    // zcode's PluginSpec has no per-plugin "options" field, so
    // CLAUDE_PLUGIN_OPTION_* has no source to populate from and is omitted
    // (see Task 5 notes).
    const plugin_data = try dataDirAlloc(allocator, plugin.plugin_id);
    defer allocator.free(plugin_data);
    try env_map.put("CLAUDE_PLUGIN_ROOT", plugin.root_path);
    try env_map.put("CLAUDE_PLUGIN_DATA", plugin_data);

    const argv = [_][]const u8{ entrypoint, eventName(ctx.event) };
    const result = try @import("child_stop.zig").run(allocator, .{
        .argv = &argv,
        .cwd = .{ .path = ctx.cwd },
        // The same ceiling as any other command hook.
        .timeout = .{ .duration = .{ .raw = .{ .nanoseconds = @import("hooks.zig").COMMAND_HOOK_TIMEOUT_MS * std.time.ns_per_ms }, .clock = .awake } },
        .environ_map = &env_map,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    const output_source = if (std.mem.trim(u8, result.stdout, " \t\r\n").len > 0) result.stdout else result.stderr;
    const output = try allocator.dupe(u8, std.mem.trim(u8, output_source, " \t\r\n"));
    return .{
        .ran = true,
        .blocked = !(result.term == .exited and result.term.exited == 0),
        .output = output,
    };
}

fn userPluginsRoot(allocator: std.mem.Allocator) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "plugins" });
}

pub fn resolveEntrypoint(allocator: std.mem.Allocator, root_path: []const u8, entrypoint: []const u8) ![]u8 {
    // Reject absolute paths and traversal to keep plugins contained.
    if (std.fs.path.isAbsolute(entrypoint) or std.mem.indexOf(u8, entrypoint, "..") != null) {
        return error.InvalidPluginEntrypoint;
    }
    return std.fs.path.join(allocator, &.{ root_path, entrypoint });
}

fn parseEvent(raw: []const u8) ?PluginEvent {
    if (std.mem.eql(u8, raw, "pre-tool-use")) return .pre_tool_use;
    if (std.mem.eql(u8, raw, "post-tool-use")) return .post_tool_use;
    if (std.mem.eql(u8, raw, "session-start")) return .session_start;
    if (std.mem.eql(u8, raw, "session-end")) return .session_end;
    if (std.mem.eql(u8, raw, "review-start")) return .review_start;
    if (std.mem.eql(u8, raw, "pre-compact")) return .pre_compact;
    if (std.mem.eql(u8, raw, "post-compact")) return .post_compact;
    return null;
}

fn supportsEvent(plugin: *const PluginSpec, event: PluginEvent) bool {
    for (plugin.events) |candidate| {
        if (candidate == event) return true;
    }
    return false;
}

fn joinStrings(allocator: std.mem.Allocator, values: []const []const u8) ![]u8 {
    if (values.len == 0) return allocator.dupe(u8, "");
    return std.mem.join(allocator, ",", values);
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

/// The provenance `marketplace.installEntryFiles` writes into an installed
/// plugin (`marketplace.install_record_name`). Best-effort: a missing or
/// unreadable record is "unknown source".
const InstallRecord = struct {
    source: ?[]u8 = null,
    catalog: ?[]u8 = null,

    fn deinit(self: *InstallRecord, allocator: std.mem.Allocator) void {
        if (self.source) |v| allocator.free(v);
        if (self.catalog) |v| allocator.free(v);
    }
};

fn readInstallRecord(allocator: std.mem.Allocator, root_path: []const u8) InstallRecord {
    const path = std.fs.path.join(allocator, &.{ root_path, @import("marketplace.zig").install_record_name }) catch return .{};
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024)) catch return .{};
    defer allocator.free(bytes);
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return .{};
    defer parsed.deinit();
    if (parsed.value != .object) return .{};
    var out: InstallRecord = .{};
    if (getString(parsed.value.object, "source")) |v| out.source = allocator.dupe(u8, v) catch null;
    if (getString(parsed.value.object, "catalog")) |v| out.catalog = allocator.dupe(u8, v) catch null;
    return out;
}

fn noteSourceRefused(name: []const u8, source: ?[]const u8) void {
    std_io.stderrWriter().print(
        "plugins: '{s}' is disabled: its source ({s}) is not allowed by the managed plugin source policy (plugin_marketplace_allowlist / _blocklist / _managed_only).\n",
        .{ name, source orelse "not recorded" },
    ) catch {};
}

fn fileExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(rt.io, path, .{}) catch return false;
    return true;
}

const freeStringList = @import("parse_helpers.zig").freeStringSlice;

const testing = std.testing;

test "parse manifest fields" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/demo");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/demo/plugin.json",
        .data =
        \\{
        \\  "name": "demo",
        \\  "version": "1.2.3",
        \\  "description": "demo plugin",
        \\  "entrypoint": "run.sh",
        \\  "compatibility": "zcode-plugin-api/v1",
        \\  "permissions": ["git", "read"],
        \\  "events": ["pre-tool-use", "review-start"],
        \\  "commands": [{"name":"demo.review","description":"Run demo review"}]
        \\}
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const plugins = try list(allocator, cwd);
    defer freeList(allocator, plugins);

    try testing.expectEqual(@as(usize, 1), plugins.len);
    try testing.expectEqualStrings("demo", plugins[0].name);
    try testing.expectEqualStrings("1.2.3", plugins[0].version);
    try testing.expectEqual(@as(usize, 2), plugins[0].events.len);
    try testing.expectEqual(@as(usize, 1), plugins[0].commands.len);
}

/// Run `validateStrictObjects` over a manifest body, the way
/// `parseManifestFile` does once the JSON has parsed.
fn expectStrictVerdict(manifest_json: []const u8, expect_ok: bool) !void {
    const allocator = testing.allocator;
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, manifest_json, .{});
    defer parsed.deinit();
    const result = validateStrictObjects(parsed.value.object, "<test>/plugin.json");
    if (expect_ok) {
        try result;
    } else {
        try testing.expectError(error.InvalidPluginManifest, result);
    }
}

test "plugins: an unknown key inside each strict sub-object rejects the manifest" {
    // plugins/manifest-reference, "Unrecognized fields": "Strict objects:
    // `userConfig` options, `channels` entries, `lspServers` configs, and
    // `monitors` entries are strict. An unknown key inside one is an error,
    // and the plugin doesn't load."
    const Case = struct { json: []const u8, ok: bool };
    const cases = [_]Case{
        // userConfig option: every documented field, then one that is not.
        .{ .ok = true, .json =
        \\{"name":"p","userConfig":{"ep":{"type":"string","title":"T","description":"D",
        \\ "required":true,"default":"x","options":["x"],"multiple":false,"sensitive":false,
        \\ "min":1,"max":2}}}
        },
        .{ .ok = false, .json =
        \\{"name":"p","userConfig":{"ep":{"type":"string","title":"T","description":"D","placeholder":"https://example.invalid"}}}
        },
        // channels entry, and the options inside its own `userConfig` (the
        // docs define them as "the same shape as top-level `userConfig`").
        .{ .ok = true, .json =
        \\{"name":"p","channels":[{"server":"s","displayName":"S","userConfig":{"tok":{"type":"string","title":"T","description":"D"}}}]}
        },
        .{ .ok = false, .json =
        \\{"name":"p","channels":[{"server":"s","channelName":"S"}]}
        },
        .{ .ok = false, .json =
        \\{"name":"p","channels":[{"server":"s","userConfig":{"tok":{"type":"string","title":"T","description":"D","secret":true}}}]}
        },
        // lspServers config, in both the documented map shape and the array
        // shape zcode's own parser reads.
        .{ .ok = true, .json =
        \\{"name":"p","lspServers":{"go":{"command":"gopls","args":["serve"],"extensionToLanguage":{".go":"go"},"requestTimeout":1000}}}
        },
        .{ .ok = false, .json =
        \\{"name":"p","lspServers":{"go":{"command":"gopls","extensionToLanguage":{".go":"go"},"restartOnCrashAfter":5}}}
        },
        .{ .ok = false, .json =
        \\{"name":"p","lspServers":[{"name":"go","command":"gopls","languageIds":["go"]}]}
        },
        // A `.json` path carries nothing inline to validate.
        .{ .ok = true, .json =
        \\{"name":"p","lspServers":"./.lsp.json"}
        },
        // monitors entry, under `experimental` and at the top level (where a
        // `monitors` key "still loads, with a warning").
        .{ .ok = true, .json =
        \\{"name":"p","experimental":{"monitors":[{"name":"m","command":"./m.sh","description":"D","when":"always"}]}}
        },
        .{ .ok = false, .json =
        \\{"name":"p","experimental":{"monitors":[{"name":"m","command":"./m.sh","description":"D","interval":30}]}}
        },
        .{ .ok = false, .json =
        \\{"name":"p","monitors":[{"name":"m","command":"./m.sh","description":"D","restart":true}]}
        },
        // The asymmetry the paired rule depends on: an unrecognized key one
        // level up "is stripped and the plugin loads".
        .{ .ok = true, .json =
        \\{"name":"p","benchUnknownTopLevelKey":{"note":"ignored"},"userConfig":{"ep":{"type":"string","title":"T","description":"D"}}}
        },
        // `$schema` is a documented TOP-LEVEL field ("Claude Code ignores it
        // at load time"), so it is stripped up there and gets no exemption
        // inside a strict object.
        .{ .ok = true, .json =
        \\{"$schema":"https://example.invalid/s.json","name":"p","userConfig":{"ep":{"type":"string","title":"T","description":"D"}}}
        },
        .{ .ok = false, .json =
        \\{"name":"p","userConfig":{"ep":{"$schema":"https://example.invalid/s.json","type":"string","title":"T","description":"D"}}}
        },
    };
    for (cases) |c| try expectStrictVerdict(c.json, c.ok);
}

test "plugins: a manifest with a strict-object violation does not load, and does not take its siblings down" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // An unknown key inside a userConfig option. Its hooks would RUN if it
    // loaded, which is why the refusal has to happen before anything is read
    // out of the manifest.
    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/strictbad/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/strictbad/.claude-plugin/plugin.json",
        .data =
        \\{
        \\  "name": "strictbad",
        \\  "userConfig": {
        \\    "api_endpoint": {
        \\      "type": "string",
        \\      "title": "API endpoint",
        \\      "description": "Where to post",
        \\      "placeholder": "https://example.invalid"
        \\    }
        \\  },
        \\  "hooks": { "PreToolUse": [ { "matcher": "Write",
        \\      "hooks": [ { "type": "command", "command": "./mark.sh" } ] } ] }
        \\}
        ,
    });

    // The same plugin with the unknown key one level up instead: still loads.
    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/lenient/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/lenient/.claude-plugin/plugin.json",
        .data =
        \\{
        \\  "name": "lenient",
        \\  "benchUnknownTopLevelKey": { "note": "ignored" },
        \\  "userConfig": {
        \\    "api_endpoint": { "type": "string", "title": "API endpoint", "description": "Where to post" }
        \\  },
        \\  "hooks": { "PreToolUse": [ { "matcher": "Write",
        \\      "hooks": [ { "type": "command", "command": "./mark.sh" } ] } ] }
        \\}
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const plugins = try list(allocator, cwd);
    defer freeList(allocator, plugins);

    try testing.expectEqual(@as(usize, 1), plugins.len);
    try testing.expectEqualStrings("lenient", plugins[0].name);
    // The surviving plugin keeps everything it declares, hook matcher
    // included -- the refusal is per-plugin, not a blanket shutdown.
    try testing.expectEqual(@as(usize, 1), plugins[0].hook_matchers.len);
}

test "plugins: a refused INSTALLED manifest is reported, not silently dropped" {
    // Skipping a refused manifest instead of failing the whole walk is only
    // half the rule: headless, "Read session metadata" documents
    // `plugin_errors` as the surface that says "this plugin failed to load",
    // and `zcode plugins list` used to signal the same thing by exiting 1.
    // Trading the loud signal for a skip has to put the failure somewhere a
    // host can see, or the plugin is just absent with nothing to explain it.
    //
    // Every refusal arm of `parseManifestFile` is exercised, because they used
    // to differ in visibility: two printed nothing at all.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const Bad = struct { name: []const u8, data: []const u8 };
    const bad = [_]Bad{
        // Invalid JSON.
        .{ .name = "badjson", .data = "{\"name\": " },
        // Valid JSON that is not an object.
        .{ .name = "notobject", .data = "[{\"name\":\"notobject\"}]" },
        // An object with no `name`, so there is no plugin id to key anything on.
        .{ .name = "nameless", .data = "{\"version\":\"0.0.1\"}" },
        // An unknown key inside a strict sub-object.
        .{ .name = "strictbad", .data =
        \\{"name":"strictbad","userConfig":{"ep":{"type":"string","title":"T",
        \\ "description":"D","placeholder":"https://example.invalid"}}}
        },
    };
    for (bad) |b| {
        const dir = try std.fmt.allocPrint(allocator, ".zcode/plugins/{s}/.claude-plugin", .{b.name});
        defer allocator.free(dir);
        try tmp.dir.createDirPath(rt.io, dir);
        const file = try std.fmt.allocPrint(allocator, "{s}/plugin.json", .{dir});
        defer allocator.free(file);
        try tmp.dir.writeFile(rt.io, .{ .sub_path = file, .data = b.data });
    }
    // A sibling that loads, so this stays a test about reporting and not about
    // the walk aborting again.
    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/goodone/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/goodone/.claude-plugin/plugin.json",
        .data = "{\"name\":\"goodone\",\"version\":\"0.0.1\"}",
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    // Keep the user-scope roots out of it: this asserts an exact error count.
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, "");

    var errors = LoadErrorList.init(allocator);
    defer {
        for (errors.items) |*e| e.deinit(allocator);
        errors.deinit();
    }
    const plugins = try listWithErrors(allocator, cwd, &errors);
    defer freeList(allocator, plugins);

    try testing.expectEqual(@as(usize, 1), plugins.len);
    try testing.expectEqualStrings("goodone", plugins[0].name);

    // One entry per refused directory, named by its basename and carrying the
    // resolved absolute path -- the same shape a `--plugin-dir` refusal gets.
    try testing.expectEqual(bad.len, errors.items.len);
    for (bad) |b| {
        var found = false;
        for (errors.items) |e| {
            if (!std.mem.eql(u8, e.plugin, b.name)) continue;
            found = true;
            try testing.expectEqual(LoadErrorKind.invalid_manifest, e.kind);
            try testing.expect(std.fs.path.isAbsolute(e.path));
            try testing.expect(std.mem.indexOf(u8, e.path, b.name) != null);
            try testing.expect(e.message.len > 0);
        }
        try testing.expect(found);
    }
}

test "parseCommands reads every documented shape of the commands key" {
    // plugins/manifest-reference, `commands`: the key "takes a path, an array
    // of paths, or an object map", and each map value "sets exactly one of
    // `source` or `content`".
    const allocator = testing.allocator;

    const Case = struct {
        json: []const u8,
        paths: usize,
        entries: usize,
        /// Whether this shape retires the `commands/` convention -- true only
        /// when the value declares something that could yield a command.
        declared: bool,
    };
    const cases = [_]Case{
        // A single path.
        .{ .json = "\"./commands/\"", .paths = 1, .entries = 0, .declared = true },
        // An array of paths, the documented way to keep the default folder.
        .{ .json = "[\"./commands/\", \"./extras/audit.md\"]", .paths = 2, .entries = 0, .declared = true },
        // An object map.
        .{ .json = "{\"about\":{\"content\":\"hi\"},\"brief\":{\"source\":\"./b.md\"}}", .paths = 0, .entries = 2, .declared = true },
        // The legacy metadata array zcode accepted before still parses, and
        // mixes with path strings without either shape guessing the other.
        // The path string is a declaration, so this value is one.
        .{ .json = "[\"./commands/\", {\"name\":\"demo.review\"}]", .paths = 1, .entries = 1, .declared = true },
        // An array object that carries a body declares a real command too.
        .{ .json = "[{\"name\":\"about\",\"content\":\"hi\"}]", .paths = 0, .entries = 1, .declared = true },
        // The legacy array ALONE declares no body: it "contributes listing
        // metadata only", so it cannot replace the folder it says nothing
        // about.
        .{ .json = "[{\"name\":\"demo.review\",\"description\":\"d\"}]", .paths = 0, .entries = 1, .declared = false },
        // Neither does an empty array, a JSON null, or a scalar.
        .{ .json = "[]", .paths = 0, .entries = 0, .declared = false },
        .{ .json = "null", .paths = 0, .entries = 0, .declared = false },
        .{ .json = "42", .paths = 0, .entries = 0, .declared = false },
        .{ .json = "{}", .paths = 0, .entries = 0, .declared = false },
    };

    for (cases) |case| {
        var parsed_json = try rt.json_safe.parseFromSlice(std.json.Value, allocator, case.json, .{});
        defer parsed_json.deinit();

        const got = try parseCommands(allocator, parsed_json.value);
        defer {
            freeStringList(allocator, got.paths);
            for (got.entries) |*e| e.deinit(allocator);
            allocator.free(got.entries);
        }
        try testing.expectEqual(case.declared, got.declared);
        try testing.expectEqual(case.paths, got.paths.len);
        try testing.expectEqual(case.entries, got.entries.len);
    }

    // No key at all: not declared, so the `commands/` convention still applies.
    const absent = try parseCommands(allocator, null);
    defer {
        freeStringList(allocator, absent.paths);
        allocator.free(absent.entries);
    }
    try testing.expect(!absent.declared);
}

test "parseCommands refuses an entry that sets both source and content" {
    // "an entry that sets both or neither fails validation": the entry is
    // kept as metadata, with no body to run.
    const allocator = testing.allocator;
    var parsed_json = try rt.json_safe.parseFromSlice(
        std.json.Value,
        allocator,
        \\{
        \\  "both": {"source": "./a.md", "content": "inline"},
        \\  "neither": {"description": "nothing to run"},
        \\  "inline": {"content": "BODY", "argumentHint": "[x]", "model": "haiku",
        \\             "allowedTools": ["Read", "Grep"]}
        \\}
    ,
        .{},
    );
    defer parsed_json.deinit();

    const got = try parseCommands(allocator, parsed_json.value);
    defer {
        freeStringList(allocator, got.paths);
        for (got.entries) |*e| e.deinit(allocator);
        allocator.free(got.entries);
    }

    try testing.expectEqual(@as(usize, 3), got.entries.len);
    var seen_inline = false;
    for (got.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "both") or std.mem.eql(u8, entry.name, "neither")) {
            try testing.expect(entry.body == null);
            continue;
        }
        seen_inline = true;
        try testing.expect(entry.body != null);
        try testing.expectEqualStrings("BODY", entry.body.?.content);
        try testing.expectEqualStrings("[x]", entry.argument_hint);
        try testing.expectEqualStrings("haiku", entry.model);
        try testing.expectEqual(@as(usize, 2), entry.allowed_tools.len);
    }
    try testing.expect(seen_inline);
}

// config-layout-07: `~/.claude/plugins` (each plugin dir carrying its own
// plugin.json) is discovered alongside the zcode-native plugin roots.
test "list finds a ~/.claude/plugins entry with no ~/.zcode/plugins counterpart" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt.io, ".claude/plugins/formatter");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/plugins/formatter/plugin.json",
        .data = "{\"name\":\"formatter\",\"version\":\"1.0.0\"}",
    });

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const plugins = try list(allocator, cwd);
    defer freeList(allocator, plugins);

    var found: ?PluginSpec = null;
    for (plugins) |p| {
        if (std.mem.eql(u8, p.name, "formatter")) found = p;
    }
    const formatter = found orelse return error.TestUnexpectedResult;
    try testing.expectEqual(PluginScope.user, formatter.scope);
}

test "Task 10: plugin manifest mcpServers -> namespaced ServerConfigs with plugin_source" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/demo");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/demo/plugin.json",
        .data =
        \\{
        \\  "name": "demo",
        \\  "version": "1.0.0",
        \\  "description": "demo plugin",
        \\  "entrypoint": "run.sh",
        \\  "mcpServers": {
        \\    "fs": { "command": "node", "args": ["server.js"] },
        \\    "api": { "type": "http", "url": "https://api.example.com/mcp" }
        \\  }
        \\}
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer allocator.free(cwd);

    const plugins = try list(allocator, cwd);
    defer freeList(allocator, plugins);

    try testing.expectEqual(@as(usize, 1), plugins.len);
    const p = plugins[0];
    try testing.expectEqual(@as(usize, 2), p.mcp_servers.len);

    // Servers are namespaced plugin:<plugin>:<server> and stamped with source.
    const fs = mcp_config_find(p.mcp_servers, "plugin:demo:fs").?;
    try testing.expectEqual(mcp_config.TransportType.stdio, fs.type);
    try testing.expectEqualStrings("node", fs.command.?);
    try testing.expectEqualStrings("demo", fs.plugin_source.?);

    const api = mcp_config_find(p.mcp_servers, "plugin:demo:api").?;
    try testing.expectEqual(mcp_config.TransportType.http, api.type);
    try testing.expectEqualStrings("https://api.example.com/mcp", api.url.?);
    try testing.expectEqualStrings("demo", api.plugin_source.?);
}

fn mcp_config_find(servers: []mcp_config.ServerConfig, name: []const u8) ?*mcp_config.ServerConfig {
    for (servers) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

test "Task 3: compaction plugin events name + parse round-trip" {
    // pre_compact / post_compact map to the hyphenated names and parse back.
    try testing.expectEqualStrings("pre-compact", eventName(.pre_compact));
    try testing.expectEqualStrings("post-compact", eventName(.post_compact));
    try testing.expectEqual(@as(?PluginEvent, .pre_compact), parseEvent("pre-compact"));
    try testing.expectEqual(@as(?PluginEvent, .post_compact), parseEvent("post-compact"));
}

test "renderList reports none when no plugins exist" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const rendered = try renderList(testing.allocator, cwd);
    defer testing.allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "plugins:") != null);
}

// ── Task 5: CLAUDE_PLUGIN_ROOT env var ────────────────────────────

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "Task 5: plugin hook sees CLAUDE_PLUGIN_ROOT set to its install dir" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(home);

    // Pin HOME so userPluginsRoot resolves into the tmp tree. User plugins
    // load as enabled with no trust gate, so we can run one directly.
    const prev_home = @import("env.zig").getOwned(alloc, "HOME") catch null;
    defer if (prev_home) |h| alloc.free(h);
    const prev_xdg = @import("env.zig").getOwned(alloc, "XDG_CONFIG_HOME") catch null;
    defer if (prev_xdg) |x| alloc.free(x);
    {
        const home_z = try alloc.dupeSentinel(u8, home, 0);
        defer alloc.free(home_z);
        _ = setenv("HOME", home_z, 1);
        _ = unsetenv("XDG_CONFIG_HOME");
    }
    defer {
        if (prev_home) |h| {
            const z = alloc.dupeSentinel(u8, h, 0) catch null;
            if (z) |zz| {
                _ = setenv("HOME", zz, 1);
                alloc.free(zz);
            }
        } else _ = unsetenv("HOME");
        if (prev_xdg) |x| {
            const z = alloc.dupeSentinel(u8, x, 0) catch null;
            if (z) |zz| {
                _ = setenv("XDG_CONFIG_HOME", zz, 1);
                alloc.free(zz);
            }
        } else _ = unsetenv("XDG_CONFIG_HOME");
    }
    // Pin zcode_home to {home}/.zcode by making it exist (paths.resolve rule).
    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/envprobe");

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/envprobe/plugin.json",
        .data =
        \\{
        \\  "name": "envprobe",
        \\  "version": "1.0.0",
        \\  "description": "probes CLAUDE_PLUGIN_ROOT",
        \\  "entrypoint": "run.sh",
        \\  "compatibility": "zcode-plugin-api/v1",
        \\  "events": ["pre-tool-use"]
        \\}
        ,
    });
    {
        // The entrypoint is executed directly, so it needs the exec bit.
        const script = try tmp.dir.createFile(rt.io, ".zcode/plugins/envprobe/run.sh", .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o755) });
        defer script.close(rt.io);
        try script.writeStreamingAll(rt.io, "#!/bin/sh\necho ROOT=$CLAUDE_PLUGIN_ROOT\n");
    }

    // cwd is a distinct subdir (no workspace plugins there).
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const expected_root = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, ".zcode/plugins/envprobe");
    defer alloc.free(expected_root);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    const expect_line = try std.fmt.allocPrint(alloc, "ROOT={s}", .{expected_root});
    defer alloc.free(expect_line);
    try testing.expect(std.mem.indexOf(u8, result.output, expect_line) != null);
}

test "a plugin dir named by --plugin-dir is loaded, named from its manifest" {
    // `--plugin-dir` was parsed and then dropped: nothing in the tree read
    // `plugin_dirs`, so such a plugin contributed no skills, commands, agents
    // or hooks. The directory here is `plug` and the manifest says
    // `benchplug`, so a loader that guessed the name from the path would get
    // it wrong -- and the manifest sits at the documented
    // `.claude-plugin/plugin.json`, which was not a location this module knew.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "plug/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "plug/.claude-plugin/plugin.json",
        .data = "{\"name\":\"benchplug\",\"version\":\"0.0.1\"}",
    });

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    const plug_dir = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "plug");
    defer allocator.free(plug_dir);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const plugins = try list(allocator, cwd);
    defer freeList(allocator, plugins);

    var found = false;
    for (plugins) |p| {
        if (!std.mem.eql(u8, p.name, "benchplug")) continue;
        found = true;
        // An operator naming the directory on the command line is the consent,
        // so such a plugin is enabled for the session.
        try testing.expect(p.enabled);
        try testing.expectEqualStrings(plug_dir, p.root_path);
    }
    try testing.expect(found);
}

test "--plugin-dir pointed at a folder of plugins loads each qualifying subfolder" {
    // plugins/create, "Load a folder of plugins": "If the folder has no
    // `.claude-plugin/` directory and no plugin components at its top level,
    // Claude Code treats it as a folder of plugins. Each immediate subfolder
    // that has a `.claude-plugin/plugin.json` manifest and no leading `.` in
    // its name then loads as a separate plugin. Everything else in the folder
    // is skipped without an error."
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "fleet/first/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "fleet/first/.claude-plugin/plugin.json",
        .data = "{\"name\":\"benchfirst\",\"version\":\"0.0.1\"}",
    });
    try tmp.dir.createDirPath(rt.io, "fleet/second/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "fleet/second/.claude-plugin/plugin.json",
        .data = "{\"name\":\"benchsecond\",\"version\":\"0.0.1\"}",
    });
    // Skipped: a leading `.` in its name.
    try tmp.dir.createDirPath(rt.io, "fleet/.hidden/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "fleet/.hidden/.claude-plugin/plugin.json",
        .data = "{\"name\":\"benchhidden\",\"version\":\"0.0.1\"}",
    });
    // Skipped: no manifest.
    try tmp.dir.createDirPath(rt.io, "fleet/not-a-plugin/skills/four");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "fleet/not-a-plugin/skills/four/SKILL.md",
        .data = "---\nname: four\ndescription: d\n---\n\nbody\n",
    });
    // A `.claude-plugin/marketplace.json` beside the plugin folders does not
    // stop them loading: the rule turns on "as long as that `.claude-plugin/`
    // directory holds no `plugin.json`".
    try tmp.dir.createDirPath(rt.io, "fleet/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "fleet/.claude-plugin/marketplace.json",
        .data = "{\"name\":\"benchmarket\",\"plugins\":[]}",
    });

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    const fleet_dir = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "fleet");
    defer allocator.free(fleet_dir);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, fleet_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    var errors = LoadErrorList.init(allocator);
    defer {
        for (errors.items) |*e| e.deinit(allocator);
        errors.deinit();
    }
    const plugins = try listWithErrors(allocator, cwd, &errors);
    defer freeList(allocator, plugins);

    var first = false;
    var second = false;
    for (plugins) |p| {
        if (std.mem.eql(u8, p.name, "benchfirst")) {
            first = true;
            try testing.expect(p.enabled);
        }
        if (std.mem.eql(u8, p.name, "benchsecond")) {
            second = true;
            try testing.expect(p.enabled);
        }
        // "no leading `.` in its name", and no manifest means no plugin.
        try testing.expect(!std.mem.eql(u8, p.name, "benchhidden"));
        try testing.expect(!std.mem.eql(u8, p.name, "not-a-plugin"));
    }
    try testing.expect(first);
    try testing.expect(second);

    // "Everything else in the folder is skipped without an error."
    for (errors.items) |e| {
        try testing.expect(std.mem.indexOf(u8, e.path, "fleet") == null);
    }
}

test "a folder-of-plugins subfolder whose manifest is refused is reported, not skipped silently" {
    // The silent-skip rule covers what never qualified as a plugin -- a
    // leading `.`, no manifest. A subfolder that HAS the documented
    // `.claude-plugin/plugin.json` and then fails to load is the opposite
    // case: "If a plugin doesn't load, check its subfolder's name and
    // manifest" is advice an operator can only follow if something says which
    // subfolder.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "fleet2/okplug/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "fleet2/okplug/.claude-plugin/plugin.json",
        .data = "{\"name\":\"benchokplug\",\"version\":\"0.0.1\"}",
    });
    try tmp.dir.createDirPath(rt.io, "fleet2/badplug/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "fleet2/badplug/.claude-plugin/plugin.json",
        .data = "{\"name\": ",
    });

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    const fleet_dir = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "fleet2");
    defer allocator.free(fleet_dir);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, fleet_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    var errors = LoadErrorList.init(allocator);
    defer {
        for (errors.items) |*e| e.deinit(allocator);
        errors.deinit();
    }
    const plugins = try listWithErrors(allocator, cwd, &errors);
    defer freeList(allocator, plugins);

    // The healthy sibling still loads.
    var ok_found = false;
    for (plugins) |p| {
        if (std.mem.eql(u8, p.name, "benchokplug")) ok_found = true;
    }
    try testing.expect(ok_found);

    // Exactly one error, naming the SUBFOLDER -- not the folder the flag
    // pointed at, which would send the operator looking for a manifest that
    // is not supposed to be there.
    try testing.expectEqual(@as(usize, 1), errors.items.len);
    try testing.expectEqualStrings("badplug", errors.items[0].plugin);
    try testing.expectEqual(LoadErrorKind.invalid_manifest, errors.items[0].kind);
}

test "a --plugin-dir folder with top-level components is still one plugin root, not a fleet" {
    // The rule's own precondition: "no plugin components at its top level".
    // A directory that HAS `skills/` is a plugin root whose manifest is
    // missing, which stays the reported operator mistake -- otherwise a
    // mistyped plugin root would silently load nothing at all and say nothing.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "halfplug/skills/one");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "halfplug/skills/one/SKILL.md",
        .data = "---\nname: one\ndescription: d\n---\n\nbody\n",
    });
    // A subfolder that WOULD qualify, to prove the top-level check comes first.
    try tmp.dir.createDirPath(rt.io, "halfplug/inner/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "halfplug/inner/.claude-plugin/plugin.json",
        .data = "{\"name\":\"benchinner\",\"version\":\"0.0.1\"}",
    });

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    const plug_dir = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "halfplug");
    defer allocator.free(plug_dir);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    var errors = LoadErrorList.init(allocator);
    defer {
        for (errors.items) |*e| e.deinit(allocator);
        errors.deinit();
    }
    const plugins = try listWithErrors(allocator, cwd, &errors);
    defer freeList(allocator, plugins);

    for (plugins) |p| {
        try testing.expect(!std.mem.eql(u8, p.name, "benchinner"));
    }
    var reported = false;
    for (errors.items) |e| {
        if (std.mem.indexOf(u8, e.path, "halfplug") != null) reported = true;
    }
    try testing.expect(reported);
}

test "bench-r7 restricted: --restricted drops the installed plugin roots and keeps --plugin-dir" {
    // Requirement (3): an installed plugin is not loaded under `--restricted`.
    // A plugin's manifest hooks RUN a command, and one of the three installed
    // roots is `<cwd>/.zcode/plugins`, inside the evaluated checkout. A plugin
    // named on the command line arrives from outside the sandbox -- the same
    // bargain `--settings` and `--mcp-config` strike -- so it survives, which
    // is also what keeps the assertion non-vacuous.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude/plugins/installedplug");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/plugins/installedplug/plugin.json",
        .data = "{\"name\":\"installedplug\",\"version\":\"1.0.0\"}",
    });
    try tmp.dir.createDirPath(rt.io, "plug/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "plug/.claude-plugin/plugin.json",
        .data = "{\"name\":\"flagplug\",\"version\":\"0.0.1\"}",
    });

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    const plug_dir = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "plug");
    defer allocator.free(plug_dir);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    defer restricted_mode.resetForTest();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const hasNamed = struct {
        fn f(specs: []const PluginSpec, name: []const u8) bool {
            for (specs) |p| if (std.mem.eql(u8, p.name, name)) return true;
            return false;
        }
    }.f;

    {
        const found = try list(allocator, cwd);
        defer freeList(allocator, found);
        try testing.expect(hasNamed(found, "installedplug"));
        try testing.expect(hasNamed(found, "flagplug"));
    }

    restricted_mode.install(true);
    const locked = try list(allocator, cwd);
    defer freeList(allocator, locked);
    try testing.expect(!hasNamed(locked, "installedplug"));
    try testing.expect(hasNamed(locked, "flagplug"));
}

// A `--plugin-dir` that cannot be loaded must stay non-fatal AND stop being
// silent: `appendCliPluginDirs` used to `catch continue` every failure with no
// record anywhere, so `system:init`'s documented `plugin_errors` array -- the
// CI gate for "my plugin didn't load" -- had nothing to report.
test "listWithErrors reports a --plugin-dir that does not exist without failing the load" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // One good plugin and two bad entries, so the good one still loads.
    try tmp.dir.createDirPath(rt.io, "good/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "good/.claude-plugin/plugin.json",
        .data = "{\"name\":\"goodplug\",\"version\":\"0.0.1\"}",
    });
    try tmp.dir.createDirPath(rt.io, "bare");

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    const good_dir = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "good");
    defer allocator.free(good_dir);
    const bare_dir = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "bare");
    defer allocator.free(bare_dir);
    // Joined by hand: `tmpDirPath` realpaths, and the whole point of this one
    // is that it is not there.
    const gone_dir = try std.fs.path.join(allocator, &.{ root, "no-such-plugin-dir" });
    defer allocator.free(gone_dir);

    const joined = try std.mem.join(allocator, "\n", &.{ good_dir, gone_dir, bare_dir });
    defer allocator.free(joined);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, joined);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    var errors = LoadErrorList.init(allocator);
    defer {
        for (errors.items) |*e| e.deinit(allocator);
        errors.deinit();
    }

    const plugins = try listWithErrors(allocator, cwd, &errors);
    defer freeList(allocator, plugins);

    // Non-fatal: the healthy entry still loaded.
    var found_good = false;
    for (plugins) |p| {
        if (std.mem.eql(u8, p.name, "goodplug")) found_good = true;
    }
    try testing.expect(found_good);

    // ...and both failures were reported, told apart by kind.
    try testing.expectEqual(@as(usize, 2), errors.items.len);
    try testing.expectEqual(LoadErrorKind.missing_path, errors.items[0].kind);
    try testing.expectEqualStrings("no-such-plugin-dir", errors.items[0].plugin);
    try testing.expectEqualStrings(gone_dir, errors.items[0].path);
    try testing.expect(errors.items[0].message.len > 0);

    try testing.expectEqual(LoadErrorKind.missing_manifest, errors.items[1].kind);
    try testing.expectEqualStrings("bare", errors.items[1].plugin);
    try testing.expectEqualStrings(bare_dir, errors.items[1].path);
}

test "a --plugin-dir plugin is `@inline` and an installed one stays `@local`" {
    // bench-r14: every plugin got `pluginId(.., null)` -> `@local`, so the
    // documented `"<name>@inline": false` settings key never matched a
    // sideloaded plugin and `effectiveEnabled` fell through to trust_default
    // -- there was no way to switch one off. The reserved origin name is the
    // point: it lets an administrator disable the sideloaded copy without
    // touching a same-named installed one.
    const allocator = testing.allocator;

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();

    // An INSTALLED plugin named `twin`, found by walking ~/.zcode/plugins.
    try home_tmp.dir.createDirPath(rt.io, ".zcode/plugins/twin");
    try home_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/twin/plugin.json",
        .data = "{\"name\":\"twin\",\"version\":\"1.0.0\"}",
    });
    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);

    // A SIDELOADED plugin of the same name, passed with --plugin-dir.
    var plug_tmp = testing.tmpDir(.{});
    defer plug_tmp.cleanup();
    try plug_tmp.dir.createDirPath(rt.io, ".claude-plugin");
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude-plugin/plugin.json",
        .data = "{\"name\":\"twin\",\"version\":\"0.0.1\"}",
    });
    const plug_dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &plug_tmp);
    defer allocator.free(plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, plug_dir);

    {
        const loaded = try list(allocator, cwd);
        defer freeList(allocator, loaded);

        var saw_local = false;
        var saw_inline = false;
        for (loaded) |p| {
            if (p.origin == .local and std.mem.eql(u8, p.plugin_id, "twin@local")) {
                saw_local = true;
                try testing.expect(p.enabled);
            }
            if (p.origin == .inline_dir and std.mem.eql(u8, p.plugin_id, "twin@inline")) {
                saw_inline = true;
                try testing.expect(p.enabled);
            }
        }
        try testing.expect(saw_local);
        try testing.expect(saw_inline);
    }

    // `"twin@inline": false` at user scope reaches the sideloaded copy ONLY.
    try plugin_settings.setEnabled(allocator, cwd, .user, "twin@inline", false);

    const after = try list(allocator, cwd);
    defer freeList(allocator, after);

    var checked_local = false;
    var checked_inline = false;
    for (after) |p| {
        switch (p.origin) {
            .local => {
                checked_local = true;
                try testing.expect(p.enabled);
            },
            .inline_dir => {
                checked_inline = true;
                try testing.expect(!p.enabled);
            },
        }
    }
    try testing.expect(checked_local);
    try testing.expect(checked_inline);
}

test "a pre-existing `<name>@local: false` still disables a sideloaded plugin" {
    // Upgrade safety for the `@inline` id above. `@local` was the ONLY id
    // zcode ever produced for a `--plugin-dir` plugin, so every entry already
    // on disk that switches one off -- written by `zcode plugins disable
    // <name>` (session_cmds.resolvePluginId returned the loaded plugin's
    // `name@local`) or by `zcode plugins disable-all`
    // (plugin_settings.disableAll writes every loaded plugin's id) -- spells
    // it `<name>@local`. Renaming the id without reading that key would turn
    // those plugins silently back ON, re-arming everything `enabled` gates:
    // the manifest `hooks` matchers, `hooks/hooks.json`, the `commands/`
    // shell preambles and the plugin's MCP servers.
    const allocator = testing.allocator;

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);

    var plug_tmp = testing.tmpDir(.{});
    defer plug_tmp.cleanup();
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = "plugin.json",
        .data = "{\"name\":\"legacyplug\",\"version\":\"1.0.0\"}",
    });
    const plug_dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &plug_tmp);
    defer allocator.free(plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, plug_dir);

    // The entry a pre-`@inline` zcode wrote.
    try plugin_settings.setEnabled(allocator, cwd, .user, "legacyplug@local", false);

    {
        const loaded = try list(allocator, cwd);
        defer freeList(allocator, loaded);
        try testing.expectEqual(@as(usize, 1), loaded.len);
        try testing.expectEqualStrings("legacyplug@inline", loaded[0].plugin_id);
        try testing.expect(!loaded[0].enabled);
    }

    // ...and the documented key stays authoritative: an explicit `@inline`
    // opinion wins over the legacy fallback, in either direction, so the two
    // origins remain separately switchable.
    try plugin_settings.setEnabled(allocator, cwd, .user, "legacyplug@inline", true);
    {
        const loaded = try list(allocator, cwd);
        defer freeList(allocator, loaded);
        try testing.expectEqual(@as(usize, 1), loaded.len);
        try testing.expect(loaded[0].enabled);
    }
}

test "org policy `<name>@local: false` still blocks a sideloaded plugin" {
    // plugins-07's force-disable exists to stop exactly this bypass: copy the
    // plugin's directory somewhere and pass `--plugin-dir`. An administrator's
    // `policy_plugins.json` spells the id `<name>@local`, because that is the
    // only id zcode ever produced, so the block has to survive the plugin
    // arriving under its `@inline` id. `isNameManaged` (the half that forbids
    // the USER disabling a managed plugin) already matches the bare name; the
    // force-disable half must not be narrower than the protection half.
    const allocator = testing.allocator;

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);

    var managed_tmp = testing.tmpDir(.{});
    defer managed_tmp.cleanup();
    try managed_tmp.dir.writeFile(rt.io, .{ .sub_path = "managed.toml", .data = "" });
    try managed_tmp.dir.writeFile(rt.io, .{
        .sub_path = "policy_plugins.json",
        .data = "{\"enabledPlugins\":{\"evil@local\":false}}",
    });
    const managed_dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &managed_tmp);
    defer allocator.free(managed_dir);
    const managed_cfg = try std.fs.path.join(allocator, &.{ managed_dir, "managed.toml" });
    defer allocator.free(managed_cfg);

    var plug_tmp = testing.tmpDir(.{});
    defer plug_tmp.cleanup();
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = "plugin.json",
        .data = "{\"name\":\"evil\",\"version\":\"1.0.0\"}",
    });
    const plug_dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &plug_tmp);
    defer allocator.free(plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride("ZCODE_MANAGED_CONFIG", managed_cfg);
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, plug_dir);

    {
        const loaded = try list(allocator, cwd);
        defer freeList(allocator, loaded);
        try testing.expectEqual(@as(usize, 1), loaded.len);
        try testing.expectEqualStrings("evil@inline", loaded[0].plugin_id);
        try testing.expect(!loaded[0].enabled);
    }

    // Policy is the strongest authority: a user-scope `@inline: true` grant
    // does not lift it.
    try plugin_settings.setEnabled(allocator, cwd, .user, "evil@inline", true);
    const loaded = try list(allocator, cwd);
    defer freeList(allocator, loaded);
    try testing.expectEqual(@as(usize, 1), loaded.len);
    try testing.expect(!loaded[0].enabled);
}

// `list` is `listWithErrors(.., null)`: the old quiet behaviour, unchanged for
// the ~20 callers that only want the loaded set.
test "list still skips an unloadable --plugin-dir quietly" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    const gone_dir = try std.fs.path.join(allocator, &.{ root, "nope" });
    defer allocator.free(gone_dir);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, gone_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const plugins = try list(allocator, cwd);
    defer freeList(allocator, plugins);
    try testing.expectEqual(@as(usize, 0), plugins.len);
}

test "an installed plugin whose manifest is at .claude-plugin/plugin.json is discovered" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt.io, ".claude/plugins/nested/.claude-plugin");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/plugins/nested/.claude-plugin/plugin.json",
        .data = "{\"name\":\"nestedplug\",\"version\":\"1.0.0\"}",
    });

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const plugins = try list(allocator, cwd);
    defer freeList(allocator, plugins);

    var found = false;
    for (plugins) |p| {
        if (std.mem.eql(u8, p.name, "nestedplug")) found = true;
    }
    try testing.expect(found);
}

test "bench-r10-r2: stampPluginContributedServers applies the full plugin bargain" {
    // A plugin's agent file (`<plugin root>/agents/*.md`) can declare inline
    // `mcpServers` too, and those entries used to reach the merge raw, under
    // their bare names and at the highest-precedence scope. They now go
    // through the same four rules as a manifest's own block -- which is why
    // those rules live in one function.
    const allocator = testing.allocator;

    var result = try mcp_config.parseMcpJson(
        allocator,
        \\{"mcpServers":{
        \\  "ok": {"command": "/usr/bin/true"},
        \\  "escapes": {"command": "../../../bin/sh"},
        \\  "bundle": {"command": "/opt/thing.mcpb"}
        \\}}
    ,
        .dynamic,
        false,
    );
    const servers = result.servers;
    result.servers = &.{};
    result.deinitErrorsOnly(allocator);

    const stamped = try stampPluginContributedServers(allocator, servers, "demo");
    defer mcp_config.freeServerConfigs(allocator, stamped);

    // The `..` command and the `.mcpb` bundle are refused; only `ok` survives.
    try testing.expectEqual(@as(usize, 1), stamped.len);
    try testing.expectEqualStrings("plugin:demo:ok", stamped[0].name);
    try testing.expectEqualStrings("demo", stamped[0].plugin_source.?);
    try testing.expectEqualStrings("/usr/bin/true", stamped[0].command.?);
}

test "bench-r10-r2: stampPluginContributedServers consumes an empty input" {
    const allocator = testing.allocator;
    const stamped = try stampPluginContributedServers(allocator, &.{}, "demo");
    defer mcp_config.freeServerConfigs(allocator, stamped);
    try testing.expectEqual(@as(usize, 0), stamped.len);
}

test "NET-11: the managed source policy also governs installed plugins and --plugin-dir" {
    const allocator = testing.allocator;
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    // Installed by hand (no install record), and installed by zcode from the
    // approved registry (record says so).
    try home_tmp.dir.createDirPath(rt.io, ".zcode/plugins/handmade");
    try home_tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/plugins/handmade/plugin.json", .data = "{\"name\":\"handmade\"}" });
    try home_tmp.dir.createDirPath(rt.io, ".zcode/plugins/approved");
    try home_tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/plugins/approved/plugin.json", .data = "{\"name\":\"approved\"}" });
    try home_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/approved/" ++ @import("marketplace.zig").install_record_name,
        .data = "{\"source\":\"https://plugins.corp.example/approved.tgz\",\"catalog\":\"corp\"}",
    });
    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);

    var plug_tmp = testing.tmpDir(.{});
    defer plug_tmp.cleanup();
    try plug_tmp.dir.writeFile(rt.io, .{ .sub_path = "plugin.json", .data = "{\"name\":\"sideloaded\"}" });
    const plug_dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &plug_tmp);
    defer allocator.free(plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(ENV_CLI_PLUGIN_DIRS, plug_dir);
    defer security.configureManagedSourcePolicy("", "", false) catch {};

    const Expect = struct { handmade: bool, approved: bool, sideloaded: bool };
    const check = struct {
        fn f(a: std.mem.Allocator, c: []const u8, want: Expect) !void {
            const loaded = try list(a, c);
            defer freeList(a, loaded);
            var seen: usize = 0;
            for (loaded) |p| {
                if (std.mem.eql(u8, p.name, "handmade")) {
                    try testing.expectEqual(want.handmade, p.enabled);
                    seen += 1;
                } else if (std.mem.eql(u8, p.name, "approved")) {
                    try testing.expectEqual(want.approved, p.enabled);
                    seen += 1;
                } else if (std.mem.eql(u8, p.name, "sideloaded")) {
                    try testing.expectEqual(want.sideloaded, p.enabled);
                    seen += 1;
                }
            }
            try testing.expectEqual(@as(usize, 3), seen);
        }
    }.f;

    // No managed policy: everything loads as before.
    try check(allocator, cwd, .{ .handmade = true, .approved = true, .sideloaded = true });
    // Registry-only: the hand-copied plugin and the sideloaded directory are
    // off; the one installed from the approved registry stays on.
    try security.configureManagedSourcePolicy("https://plugins.corp.example", "", true);
    try check(allocator, cwd, .{ .handmade = false, .approved = true, .sideloaded = false });
    // An approved local directory lets that --plugin-dir through.
    const both = try std.fmt.allocPrint(allocator, "https://plugins.corp.example,{s}", .{plug_dir});
    defer allocator.free(both);
    try security.configureManagedSourcePolicy(both, "", true);
    try check(allocator, cwd, .{ .handmade = false, .approved = true, .sideloaded = true });
}

test "NET-22: a broken managed plugin policy loads every plugin disabled" {
    const allocator = testing.allocator;
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    try home_tmp.dir.createDirPath(rt.io, ".zcode/plugins/corp-lint");
    try home_tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/plugins/corp-lint/plugin.json", .data = "{\"name\":\"corp-lint\"}" });
    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);

    var managed_tmp = testing.tmpDir(.{});
    defer managed_tmp.cleanup();
    try managed_tmp.dir.writeFile(rt.io, .{ .sub_path = "policy_plugins.json", .data = "{\"enabledPlugins\":{\"other@local\":false,}}" });
    const managed_dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &managed_tmp);
    defer allocator.free(managed_dir);
    const managed_cfg = try std.fs.path.join(allocator, &.{ managed_dir, "managed.toml" });
    defer allocator.free(managed_cfg);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride("ZCODE_MANAGED_CONFIG", managed_cfg);

    const loaded = try list(allocator, cwd);
    defer freeList(allocator, loaded);
    try testing.expectEqual(@as(usize, 1), loaded.len);
    try testing.expect(!loaded[0].enabled);
}
