const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("std_io.zig");
const display_safe = @import("display_safe.zig");
const paths = @import("paths.zig");
const helpers = @import("../tools/helpers.zig");
const parse_helpers_mod = @import("parse_helpers.zig");
const mcp_config = @import("mcp_config.zig");
const frontmatter = @import("frontmatter.zig");
const frontmatter_nested = @import("frontmatter_nested.zig");
const skill_types = @import("skill_types.zig");
const bare_mode = @import("bare_mode.zig");
const restricted_mode = @import("restricted_mode.zig");
const discovery_roots = @import("discovery_roots.zig");

/// The built-in type a spawn with no `subagent_type` resolves to: "any other
/// type -- or omitting it -- starts a fresh agent (general-purpose by
/// default)". Named rather than spelled out at each site because callers that
/// decide anything about the DEFAULT agent -- the `SubagentStart` payload's
/// `agent_type`, the built-in-lockdown gate -- must agree with the registry
/// entry below on which built-in that is.
pub const DEFAULT_TYPE_NAME: []const u8 = "general-purpose";

pub const AgentScope = enum {
    builtin,
    user,
    workspace,
    plugin,
    /// cli-flags-05: defined inline via `--agents <json>` for this process
    /// only (never read from or written to disk).
    cli,
};

pub const AgentMode = enum {
    inherit,
    execution,
    planning,
    brainstorm,
    review,
};

pub const AgentSpec = struct {
    name: []u8,
    description: []u8,
    system_prompt: []u8,
    model: []u8,
    mode: AgentMode,
    tools: [][]u8,
    scope: AgentScope,
    source_path: []u8,
    /// The plugin that supplied this agent file, set only for `.plugin` scope
    /// (empty otherwise). Needed because a plugin-supplied agent's inline
    /// `mcpServers` block is plugin-contributed content and has to be
    /// namespaced `plugin:<plugin>:<server>` like any other plugin server --
    /// which cannot be done from the scope tag alone. Stamped by
    /// `appendPluginAgents`, the only loader that knows the attribution.
    ///
    /// Defaulted so the builtin templates and the test fixtures keep
    /// constructing without naming it.
    plugin_name: []u8 = &.{},
    /// MCP servers declared in the agent definition's `mcpServers` block
    /// (mcp-11). Surfaced into the merged MCP config when this agent is
    /// selected. May be empty. Mirrors `extractAgentMcpServers`
    /// (`services/mcp/utils.ts:466-553`).
    mcp_servers: []mcp_config.ServerConfig,
    /// Tools this agent is explicitly forbidden from using. Subtracts from the
    /// `tools` allow-list and overrides a `*`/all wildcard (swarm-tasks-12).
    /// Mirrors `disallowedTools` in `loadAgentsDir.ts:73-99`.
    disallowed_tools: [][]u8,
    /// Skills to preload into the agent's opening context (swarm-tasks-12).
    /// Stored as skill names; application is wired at spawn.
    skills: [][]u8,
    /// `initialPrompt`: "Auto-submitted as the first user turn when this agent
    /// runs as the main session agent (via `--agent` or the `agent` setting)
    /// ... Prepended to any user-provided prompt." Empty when absent, and
    /// deliberately inert for a SPAWNED sub-agent -- the field is documented
    /// for the main-session context only, and a sub-agent's first user turn is
    /// the task its parent handed it.
    ///
    /// Defaulted so the struct's test fixtures and the builtin-agent templates
    /// (which can never declare one) keep constructing without naming it; the
    /// two real loaders below both set it explicitly.
    initial_prompt: []u8 = &.{},
    /// Reasoning-effort override (auto/low/medium/high). Empty means inherit.
    /// The reference accepts either a string or an int; we normalize to a
    /// string and parse it via `types.ReasoningEffort.fromString` at apply
    /// time (swarm-tasks-12).
    effort: []u8,
    /// Permission-mode override (e.g. default/acceptEdits/bypassPermissions).
    /// Empty means inherit (swarm-tasks-12).
    permission_mode: []u8,
    /// Max tool rounds for this agent. null means inherit the session default
    /// (swarm-tasks-12).
    max_turns: ?usize,
    /// Memory scope selecting which CLAUDE.md/memory file the agent loads.
    /// Empty means inherit (swarm-tasks-12).
    memory: []u8,
    /// Raw JSON of the agent's `hooks` block, stored opaque to avoid building a
    /// recursive value tree (swarm-tasks-12). Empty when absent; the hook
    /// registration parses this at spawn.
    hooks_json: []u8,
    /// Declared display color (config-layout-04), one of `agent_color.
    /// AGENT_COLORS`. Empty when absent. Parsed from a Markdown+frontmatter
    /// agent's `color:` key (Claude Code subagent files carry this); JSON
    /// agent definitions may also set it. Purely descriptive today (zcode's
    /// prompt-bar renderer does not yet apply a per-agent accent, matching
    /// the honest divergence already documented in `agent_color.zig`) -- it
    /// is stored and surfaced so `agents show` round-trips what the file
    /// declared.
    color: []u8,
    /// `omitClaudeMd`: "Set to `true` to start this subagent without the
    /// user, project, and local CLAUDE.md files in its initial context ...
    /// Use it for subagents that take everything they need from the
    /// delegation prompt. Ignored when the agent runs as the main session
    /// agent via `--agent` or the `agent` setting."
    ///
    /// Applied at the spawn seam (`activateSpawnedAgentByName`), which is
    /// also where the "ignored for the main session agent" half is enforced:
    /// `activateMainSessionAgent` goes through the other activation path and
    /// never reads this.
    ///
    /// Defaulted so the builtin templates and the test fixtures keep
    /// constructing without naming it.
    omit_claude_md: bool = false,
    /// `experimental.cacheTtl`: "Set its `cacheTtl` key to `5m` or `1h` to
    /// choose the prompt cache lifetime for this subagent's requests, at the
    /// frontmatter's place in the cache lifetime precedence."
    ///
    /// Stored as the raw declared spelling (`""` when absent) and parsed by
    /// `core/prompt_cache_ttl.parse` at apply time, exactly like `effort`:
    /// this module has no business knowing the protocol enum, and a value
    /// outside the two-item enum has to read as "no opinion" rather than as a
    /// new lifetime. Note the nesting -- "Write `cacheTtl` inside the
    /// `experimental` map, not at the top level of the frontmatter" -- so a
    /// top-level `cacheTtl:` is deliberately NOT read.
    cache_ttl: []u8 = &.{},
    /// `isolation`: "Subagents can run in their own worktrees so parallel
    /// edits don't conflict. Ask Claude to \"use worktrees for your agents\",
    /// or add `isolation: worktree` to the frontmatter of a custom subagent."
    ///
    /// Stored as the raw declared spelling (`""` when absent) and classified
    /// by `core/agent_isolation.classify` at spawn time, exactly like `effort`
    /// and `cache_ttl`: this module has no business knowing the isolation
    /// enum, and the one classifier is also what validates the value the
    /// Agent tool can pass. The tool's `isolation=` argument outranks this
    /// field -- the frontmatter is the agent's default, not an override of
    /// what the caller asked for -- see `resolveChildCwd`.
    ///
    /// Defaulted so the builtin templates (which can never declare one) and
    /// the test fixtures keep constructing without naming it.
    isolation: []u8 = &.{},

    pub fn deinit(self: *AgentSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        allocator.free(self.system_prompt);
        allocator.free(self.model);
        for (self.tools) |tool| allocator.free(tool);
        allocator.free(self.tools);
        allocator.free(self.source_path);
        allocator.free(self.plugin_name);
        mcp_config.freeServerConfigs(allocator, self.mcp_servers);
        for (self.disallowed_tools) |t| allocator.free(t);
        allocator.free(self.disallowed_tools);
        for (self.skills) |s| allocator.free(s);
        allocator.free(self.skills);
        allocator.free(self.initial_prompt);
        allocator.free(self.effort);
        allocator.free(self.permission_mode);
        allocator.free(self.memory);
        allocator.free(self.hooks_json);
        allocator.free(self.color);
        allocator.free(self.cache_ttl);
        allocator.free(self.isolation);
    }
};

pub fn freeList(allocator: std.mem.Allocator, agents: []AgentSpec) void {
    for (agents) |*agent| agent.deinit(allocator);
    allocator.free(agents);
}

pub fn clone(allocator: std.mem.Allocator, spec: *const AgentSpec) !AgentSpec {
    const tools = try allocator.alloc([]u8, spec.tools.len);
    var tools_filled: usize = 0;
    errdefer {
        for (tools[0..tools_filled]) |t| allocator.free(t);
        allocator.free(tools);
    }
    for (spec.tools, 0..) |tool, idx| {
        tools[idx] = try allocator.dupe(u8, tool);
        tools_filled = idx + 1;
    }

    const name = try allocator.dupe(u8, spec.name);
    errdefer allocator.free(name);
    const description = try allocator.dupe(u8, spec.description);
    errdefer allocator.free(description);
    const system_prompt = try allocator.dupe(u8, spec.system_prompt);
    errdefer allocator.free(system_prompt);
    const model = try allocator.dupe(u8, spec.model);
    errdefer allocator.free(model);
    const source_path = try allocator.dupe(u8, spec.source_path);
    errdefer allocator.free(source_path);
    const plugin_name = try allocator.dupe(u8, spec.plugin_name);
    errdefer allocator.free(plugin_name);
    const mcp_servers = try mcp_config.cloneServerConfigs(allocator, spec.mcp_servers);
    errdefer mcp_config.freeServerConfigs(allocator, mcp_servers);

    const disallowed_tools = try dupeStringSlice(allocator, spec.disallowed_tools);
    errdefer freeStringSlice(allocator, disallowed_tools);
    const skills = try dupeStringSlice(allocator, spec.skills);
    errdefer freeStringSlice(allocator, skills);
    const initial_prompt = try allocator.dupe(u8, spec.initial_prompt);
    errdefer allocator.free(initial_prompt);
    const effort = try allocator.dupe(u8, spec.effort);
    errdefer allocator.free(effort);
    const permission_mode = try allocator.dupe(u8, spec.permission_mode);
    errdefer allocator.free(permission_mode);
    const memory = try allocator.dupe(u8, spec.memory);
    errdefer allocator.free(memory);
    const hooks_json = try allocator.dupe(u8, spec.hooks_json);
    errdefer allocator.free(hooks_json);
    const color = try allocator.dupe(u8, spec.color);
    errdefer allocator.free(color);
    const cache_ttl = try allocator.dupe(u8, spec.cache_ttl);
    errdefer allocator.free(cache_ttl);
    const isolation = try allocator.dupe(u8, spec.isolation);
    errdefer allocator.free(isolation);

    return .{
        .name = name,
        .description = description,
        .system_prompt = system_prompt,
        .model = model,
        .mode = spec.mode,
        .tools = tools,
        .scope = spec.scope,
        .source_path = source_path,
        .plugin_name = plugin_name,
        .mcp_servers = mcp_servers,
        .disallowed_tools = disallowed_tools,
        .skills = skills,
        .initial_prompt = initial_prompt,
        .effort = effort,
        .permission_mode = permission_mode,
        .max_turns = spec.max_turns,
        .memory = memory,
        .hooks_json = hooks_json,
        .color = color,
        .omit_claude_md = spec.omit_claude_md,
        .cache_ttl = cache_ttl,
        .isolation = isolation,
    };
}

/// Deep-copy a slice of owned strings. On any failure frees what it allocated.
fn dupeStringSlice(allocator: std.mem.Allocator, src: []const []const u8) ![][]u8 {
    const out = try allocator.alloc([]u8, src.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (src, 0..) |s, idx| {
        out[idx] = try allocator.dupe(u8, s);
        filled = idx + 1;
    }
    return out;
}

fn freeStringSlice(allocator: std.mem.Allocator, slice: [][]u8) void {
    for (slice) |s| allocator.free(s);
    allocator.free(slice);
}

pub fn modeName(mode: AgentMode) []const u8 {
    return switch (mode) {
        .inherit => "inherit",
        .execution => "execution",
        .planning => "planning",
        .brainstorm => "brainstorm",
        .review => "review",
    };
}

pub fn scopeName(scope: AgentScope) []const u8 {
    return switch (scope) {
        .builtin => "builtin",
        .user => "user",
        .workspace => "workspace",
        .plugin => "plugin",
        .cli => "cli",
    };
}

pub fn list(allocator: std.mem.Allocator, cwd: []const u8) ![]AgentSpec {
    var out = std.array_list.Managed(AgentSpec).init(allocator);
    // NOT `freeList(allocator, out.items)`: that frees a slice sized to
    // `.items.len`, but the ArrayList's actual allocation is sized to
    // `.capacity` (>= len once it has grown past its first append) --
    // freeing the shorter slice hands the allocator a size that doesn't
    // match the tracked allocation and panics ("Invalid free") the moment
    // a later loader (a corrupt hand-edited agent JSON, say) errors out
    // after at least one earlier agent (e.g. a builtin) was already
    // appended. Deinit each appended item, then let the ArrayList free its
    // own correctly-sized backing buffer.
    errdefer {
        for (out.items) |*agent| agent.deinit(allocator);
        out.deinit();
    }

    try appendBuiltinAgents(allocator, &out);

    // `--bare` skips subagent auto-discovery (public docs, "Start faster with
    // bare mode"). Four things deliberately survive the gate:
    //   - the built-in agents appended above: compiled in, not discovered, and
    //     removing them would leave the Agent tool with no types to dispatch
    //     to;
    //   - `--agents <file-or-json>` below, which the docs name as the way to
    //     load custom agents *in* bare mode;
    //   - the agents of a plugin loaded with `--plugin-dir`/`--plugin-url`,
    //     which the same page names as the way to load a plugin in bare mode.
    //     `plugins.list()` has its own bare gate that narrows itself to those
    //     flag-supplied roots, so calling `appendPluginAgents` here honours
    //     that promise instead of leaving a flag-loaded plugin inert;
    //   - the sort, so the surviving list keeps its stable order.
    // What it skips is every other disk scan -- `.claude/agents`,
    // `~/.claude/agents`, `~/.zcode/agents`, the workspace dir, and the
    // *installed* plugins' `agents/` dirs.
    //
    // `--restricted` skips the same disk scans with the same four survivors.
    // A subagent definition is prompt text plus a tool list, and the tool list
    // cannot re-grant what the mode removed (`agent_tools.ToolRemoval` filters
    // the advertised AND the dispatched set from `Config.restricted`,
    // whichever agent is active) -- but frontmatter in a project subagent can
    // declare its own hooks, and those run. So `<cwd>/.claude/agents` is
    // workspace-supplied executable content and is not loaded. See
    // `core/restricted_mode.zig`.
    if (!bare_mode.skipsDiscovery() and !restricted_mode.skipsWorkspaceExtensions()) {
        try appendDiscoveredAgents(allocator, &out, cwd);
    } else {
        appendPluginAgents(allocator, &out, cwd) catch {};
    }

    // cli-flags-05: --agents <json> agents are appended (and take
    // precedence via last-wins upsert) last, so a CLI-supplied definition
    // always wins over a same-named file-defined one for this process.
    appendCliAgents(allocator, &out) catch {};

    std.mem.sort(AgentSpec, out.items, {}, lessThan);
    return out.toOwnedSlice();
}

/// Every on-disk agent source, in precedence order. Split out of `list` so
/// `--bare` can skip the whole set with one call while the built-in agents and
/// the `--agents` CLI definitions around it still load.
fn appendDiscoveredAgents(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(AgentSpec),
    cwd: []const u8,
) !void {
    // An `--add-dir` root's `.claude/agents`: "Subagents in `.claude/agents/`
    // | Yes, without live reload" in the table of configuration types a
    // flag-added directory DOES contribute (permissions, "Additional
    // directories grant file access, not configuration"). See
    // `core/discovery_roots.zig` for what that list is and is not.
    //
    // Scanned FIRST, ahead of the project's own `.claude/agents`, because
    // `appendFromDir` upserts last-wins: the same precedence the docs state
    // for the commands row of that table ("When the added directory and your
    // project both define a command with the same name, Claude Code runs your
    // project's command"), so a name the project also defines resolves to the
    // project's file.
    //
    // Scope `.workspace`, not `.user`: a directory handed to `--add-dir` is
    // repository-supplied content like the project's own, so an agent file
    // found here reaches the same `hooks:` trust gate in
    // `AgentRuntime.registerAgentHooks`.
    for (discovery_roots.configRoots()) |extra| {
        const extra_dir = try std.fs.path.join(allocator, &.{ extra, ".claude", "agents" });
        defer allocator.free(extra_dir);
        try appendFromDir(allocator, out, extra_dir, .workspace);
    }

    // config-layout-03: also read Claude Code's agent locations (project
    // `.claude/agents`, user `~/.claude/agents`) so a repo/machine already
    // configured for Claude Code works with zcode unchanged. `appendFromDir`
    // upserts by name (last write wins, see `upsert`), so these run BEFORE
    // the zcode-native roots below: a same-named `.zcode`/`~/.zcode` agent
    // overwrites its `.claude` counterpart, matching the repo convention
    // that the zcode-native location wins on a name conflict.
    const claude_project_dir = try std.fs.path.join(allocator, &.{ cwd, ".claude", "agents" });
    defer allocator.free(claude_project_dir);
    try appendFromDir(allocator, out, claude_project_dir, .workspace);

    if (paths.claudeHomePathAlloc(allocator, "agents")) |claude_user_dir| {
        defer allocator.free(claude_user_dir);
        try appendFromDir(allocator, out, claude_user_dir, .user);
    } else |_| {}

    const user_dir = try userAgentsDir(allocator);
    defer allocator.free(user_dir);
    try appendFromDir(allocator, out, user_dir, .user);

    const workspace_dir = try paths.workspacePathAlloc(allocator, cwd, "agents");
    defer allocator.free(workspace_dir);
    try appendFromDir(allocator, out, workspace_dir, .workspace);

    // Plugin agents: each enabled plugin may ship an agents/ dir under its root
    // (plugins-04). Each is loaded under its scoped `<plugin>:<name>` name, so
    // unlike the roots above it cannot collide with -- and therefore cannot
    // shadow -- a builtin/user/workspace agent. Mirrors the plugin-skills
    // loader in skills.zig:appendPluginSkills.
    appendPluginAgents(allocator, out, cwd) catch {};
}

pub fn findByName(allocator: std.mem.Allocator, cwd: []const u8, raw_name: []const u8) !?AgentSpec {
    const name = std.mem.trim(u8, raw_name, " \t\r\n");
    if (name.len == 0) return null;

    const agents = try list(allocator, cwd);
    defer freeList(allocator, agents);

    for (agents) |agent| {
        if (eqlIgnoreCase(agent.name, name)) {
            return try clone(allocator, &agent);
        }
    }
    return null;
}

pub fn renderList(allocator: std.mem.Allocator, cwd: []const u8, current: ?[]const u8) ![]u8 {
    const agents = try list(allocator, cwd);
    defer freeList(allocator, agents);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    if (current) |name| {
        try out.writer().print("current_agent={s}\n", .{name});
    } else {
        try out.writer().writeAll("current_agent=<none>\n");
    }

    if (agents.len == 0) {
        try out.writer().writeAll("agents: none\n");
        return out.toOwnedSlice();
    }

    try out.writer().writeAll("agents:\n");
    for (agents) |agent| {
        const marker = if (current) |name|
            if (eqlIgnoreCase(name, agent.name)) "*" else "-"
        else
            "-";
        const tools_text = if (allowsAllTools(&agent)) "all" else if (agent.tools.len == 0) "inherit" else "restricted";
        try out.writer().print(
            "{s} {s} ({s}) mode={s} tools={s} [{s}]\n",
            .{ marker, agent.name, scopeName(agent.scope), modeName(agent.mode), tools_text, agent.source_path },
        );
        if (agent.description.len > 0) {
            try out.writer().print("  {s}\n", .{agent.description});
        }
    }

    return out.toOwnedSlice();
}

pub fn renderDetail(allocator: std.mem.Allocator, cwd: []const u8, raw_name: []const u8) ![]u8 {
    var agent = (try findByName(allocator, cwd, raw_name)) orelse return allocator.dupe(u8, "agent not found");
    defer agent.deinit(allocator);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    try out.writer().print("name={s}\n", .{agent.name});
    try out.writer().print("scope={s}\n", .{scopeName(agent.scope)});
    try out.writer().print("mode={s}\n", .{modeName(agent.mode)});
    try out.writer().print("model={s}\n", .{if (agent.model.len > 0) agent.model else "<inherit>"});
    try out.writer().print("source={s}\n", .{agent.source_path});
    if (agent.color.len > 0) {
        try out.writer().print("color={s}\n", .{agent.color});
    }
    if (agent.tools.len == 0 or allowsAllTools(&agent)) {
        try out.writer().print("tools={s}\n", .{if (allowsAllTools(&agent)) "all" else "<inherit>"});
    } else {
        try out.writer().writeAll("tools:\n");
        for (agent.tools) |tool| {
            try out.writer().print("- {s}\n", .{tool});
        }
    }
    if (agent.description.len > 0) {
        // Description is free-form text from a user-authored JSON
        // file. A newline / ANSI escape would corrupt the
        // key=value display block on `agents show`. Escape on
        // display so the row stays parseable.
        const safe = try display_safe.sanitize(allocator, agent.description);
        defer allocator.free(safe);
        try out.writer().print("description={s}\n", .{safe});
    }
    try out.writer().writeAll("\nsystem_prompt:\n");
    try out.writer().writeAll(agent.system_prompt);
    if (!std.mem.endsWith(u8, agent.system_prompt, "\n")) try out.writer().writeByte('\n');

    return out.toOwnedSlice();
}

/// Wrap an agent's `hooks:` frontmatter (a bare hooks map, as stored in
/// `hooks_json`) in the settings.json envelope `hook_config.parse` expects, so
/// the agent's hooks can be registered as session hooks. Returns null when the
/// agent declares none. Caller owns the result. Mirrors
/// `skill_types.hooksSettingsJson` for the skill side.
pub fn hooksSettingsJson(allocator: std.mem.Allocator, spec: *const AgentSpec) !?[]u8 {
    if (spec.hooks_json.len == 0) return null;
    return try std.fmt.allocPrint(allocator, "{{\"hooks\":{s}}}", .{spec.hooks_json});
}

pub fn allowsAllTools(agent: *const AgentSpec) bool {
    if (agent.tools.len == 0) return false;
    for (agent.tools) |raw| {
        const tool = toolEntryHead(raw);
        if (std.mem.eql(u8, tool, "*") or eqlIgnoreCase(tool, "all")) return true;
    }
    return false;
}

/// Does this agent's definition narrow the tool set at all -- i.e. is there
/// any point running the advertised-set filter for it?
///
/// Both halves of the definition count, and the `disallowedTools` half is the
/// one that was missing: the call sites asked only `tools.len > 0 and
/// !allowsAllTools`, so an agent that declared ONLY `disallowedTools`
/// ("`disallowedTools` | Tools to deny, removed from inherited or specified
/// list") never had its request filtered -- the field read as a restriction
/// everywhere except where it had to subtract. `tools: "*"` with a
/// `disallowedTools` entry had the same hole from the other direction.
///
/// `allowsTool` is the rule itself and already answers both halves (a deny
/// entry overrides a `*`), so this is purely "is the filter pass worth its
/// allocation", and it must never be narrower than `allowsTool`.
pub fn restrictsTools(agent: *const AgentSpec) bool {
    if (agent.disallowed_tools.len > 0) return true;
    return agent.tools.len > 0 and !allowsAllTools(agent);
}

/// The tool NAME one `tools:` or `disallowedTools:` entry is about, with a
/// well-formed `(<specifier>)` tail dropped.
///
/// `tools` and `disallowedTools` share one grammar -- "`disallowedTools` |
/// Tools to deny, removed from inherited or specified list. Same format as
/// `tools`. An entry with a specifier, such as `Bash(git push *)`, still
/// **removes the whole tool**" -- so an entry in EITHER list names its tool.
/// An agent's lists are set operations on its tool set, not permission rules:
/// the narrow `Bash(git push *)` grammar belongs to `permissions.deny`, where
/// it refuses one call and leaves the tool advertised.
///
/// This is the one head-extraction predicate for both lists, so every seam
/// that reads either of them reads one spelling the same way. In particular it
/// is the same closing-paren-required shape as
/// `agent_tools.agentToolEntryName`, which is what the zero-tools ADMISSION
/// gate measures `tools:` entries with: a definition that passes admission and
/// then matches nothing in `allowsTool` launches a subagent with an empty
/// advertised tool set and no refusal, which is exactly what `tools: Bash(git
/// log *)` used to do.
pub fn toolEntryHead(entry: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, entry, " \t\r\n");
    if (trimmed.len > 2 and trimmed[trimmed.len - 1] == ')') {
        if (std.mem.indexOfScalar(u8, trimmed, '(')) |open| {
            if (open > 0) return std.mem.trim(u8, trimmed[0..open], " \t");
        }
    }
    return trimmed;
}

/// The head of a `disallowedTools` entry. Deliberately WIDER than
/// `toolEntryHead`: it cuts at the first `(` whether or not the entry closes
/// it, so a malformed `Bash(git push *` still subtracts `Bash`.
///
/// The asymmetry is the fail-closed direction. On the allow side a head that
/// does not resolve is caught by the admission gate, which refuses the spawn
/// outright (`zeroToolsSpawnRefusal`) rather than silently granting a tool; on
/// the deny side there is nothing below to catch it, and reading a typo as
/// "deny nothing" is how `Bash` stays in a subagent's request. For every
/// well-formed entry the two agree, so this is only ever a superset: see the
/// test "a deny head is never narrower than an allow head".
fn disallowedToolHead(entry: []const u8) []const u8 {
    const head = if (std.mem.indexOfScalar(u8, entry, '(')) |idx| entry[0..idx] else entry;
    return std.mem.trim(u8, head, " \t\r\n");
}

/// The deny half of `allowsTool`, on its own: is `tool_name` on this agent's
/// `disallowedTools` list? mcp-ide-02 needs it to refuse an `mcp_invoke` call
/// whose real target (`mcp__server__tool`) the agent disallows, WITHOUT also
/// requiring that target to appear in the agent's allow-list.
pub fn disallowsTool(agent: *const AgentSpec, tool_name: []const u8) bool {
    for (agent.disallowed_tools) |tool| {
        if (eqlIgnoreCase(disallowedToolHead(tool), tool_name)) return true;
    }
    return false;
}

pub fn allowsTool(agent: *const AgentSpec, tool_name: []const u8) bool {
    // A disallow entry overrides everything, including a `*`/all wildcard in
    // `tools` (swarm-tasks-12). Mirrors the reference subtracting
    // `disallowedTools` from the effective allow-set.
    for (agent.disallowed_tools) |tool| {
        if (eqlIgnoreCase(disallowedToolHead(tool), tool_name)) return false;
    }
    if (agent.tools.len == 0 or allowsAllTools(agent)) return true;
    // The allow half reads the entry through the same head extraction as the
    // deny half: `tools` and `disallowedTools` are documented as one grammar,
    // so `tools: Bash(git log *)` names `Bash` here exactly as it does in the
    // admission gate that already let the spawn through.
    for (agent.tools) |tool| {
        if (eqlIgnoreCase(toolEntryHead(tool), tool_name)) return true;
    }
    return false;
}

fn appendFromDir(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(AgentSpec),
    root: []const u8,
    scope: AgentScope,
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

        const path = try std.fs.path.join(allocator, &.{ root, entry.name });
        defer allocator.free(path);

        if (std.mem.endsWith(u8, entry.name, ".json")) {
            const agent = try loadFile(allocator, path, scope);
            try upsert(out, allocator, agent);
            continue;
        }
        // config-layout-04: Claude Code subagents are Markdown files with
        // YAML frontmatter, not JSON. Accept `.md` alongside the existing
        // zcode-native `.json` format. Unlike the strict JSON branch above,
        // a malformed/thin `.md` file degrades gracefully (frontmatter.zig's
        // parser never errors) rather than aborting the whole listing.
        if (std.mem.endsWith(u8, entry.name, ".md")) {
            const agent = try loadMarkdownFile(allocator, path, entry.name, scope);
            try upsert(out, allocator, agent);
            continue;
        }
    }
}

/// Load agent definitions from every enabled plugin's `agents/` subdirectory
/// (plugins-04). Direct analog of `skills.zig:appendPluginSkills`: iterate the
/// installed plugins, skip the disabled ones, and walk `<root>/agents`. Each
/// agent loaded here is stamped with the `.plugin` scope so `agents show`
/// reveals it came from a plugin, and carries the SCOPED name described on
/// `appendPluginAgentsFromDir`. Failures are swallowed so one broken plugin
/// cannot wedge the whole agents list (mirrors the `catch {}` in skills.zig).
fn appendPluginAgents(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(AgentSpec),
    cwd: []const u8,
) !void {
    const plugins_mod = @import("plugins.zig");
    const plugin_list = try plugins_mod.list(allocator, cwd);
    defer plugins_mod.freeList(allocator, plugin_list);
    for (plugin_list) |plugin| {
        if (!plugin.enabled) continue;
        // A plugin whose manifest `name` is empty cannot be namespaced, and an
        // un-namespaced plugin agent would shadow a builtin under its bare
        // name. Fail closed: contribute nothing rather than something
        // unaddressable. (The same reasoning the `plugin_name` stamp uses for
        // a plugin agent's inline `mcpServers`.)
        if (plugin.name.len == 0) continue;
        const agents_dir = std.fs.path.join(allocator, &.{ plugin.root_path, "agents" }) catch continue;
        defer allocator.free(agents_dir);
        appendPluginAgentsFromDir(allocator, out, agents_dir, plugin.name, "", 0) catch continue;
    }
}

/// How deep into `agents/` the subfolder walk goes before giving up. A plugin
/// laying its agents out more than this many levels down is indistinguishable
/// from a symlink loop, and the scoped name would be unusable anyway.
const max_plugin_agent_depth: usize = 8;

/// Walk one level of a plugin's `agents/` tree, loading every definition under
/// its documented SCOPED name.
///
/// A plugin agent is addressed as `<plugin>:<subfolder>:...:<name>` -- Claude
/// Code "joins the plugin name, each subfolder name, and the file name with
/// colons to form the agent's scoped name", and `<name>` is the frontmatter
/// `name` when present, otherwise the file name. `agents/review/security.md`
/// in `my-plugin` is therefore `my-plugin:review:security`, which is the name
/// `--agent`, `agents show` and the Task tool's `subagent_type` all take.
///
/// Namespacing is not cosmetic. Without it a plugin's `agents/reviewer.md`
/// upserted over the BUILTIN `reviewer` (plugin agents are appended last), so
/// sideloading a plugin silently replaced a session agent the operator never
/// asked it to touch, and the scoped name the docs promise resolved to
/// nothing. The same reasoning -- and the same `<plugin>:<component>` spelling
/// -- as `skills.zig:appendPluginSkills`.
///
/// `name_prefix` is the colon-joined subfolder path walked so far ("" at the
/// `agents/` root). `upsert` still de-dupes, so two plugins of the same name
/// collide on the scoped name exactly as they did on the bare one.
fn appendPluginAgentsFromDir(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed(AgentSpec),
    root: []const u8,
    plugin_name: []const u8,
    name_prefix: []const u8,
    depth: usize,
) !void {
    if (depth > max_plugin_agent_depth) return;

    var dir = std.Io.Dir.cwd().openDir(rt.io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.NotDir => return,
        error.AccessDenied => return,
        else => return err,
    };
    defer dir.close(rt.io);

    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        const path = try std.fs.path.join(allocator, &.{ root, entry.name });
        defer allocator.free(path);

        if (entry.kind == .directory) {
            const nested = if (name_prefix.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(allocator, "{s}:{s}", .{ name_prefix, entry.name });
            defer allocator.free(nested);
            try appendPluginAgentsFromDir(allocator, out, path, plugin_name, nested, depth + 1);
            continue;
        }
        if (entry.kind != .file) continue;

        var agent = if (std.mem.endsWith(u8, entry.name, ".json"))
            try loadFile(allocator, path, .plugin)
        else if (std.mem.endsWith(u8, entry.name, ".md"))
            try loadMarkdownFile(allocator, path, entry.name, .plugin)
        else
            continue;

        // On OOM here the agent would stay under its bare name and shadow a
        // builtin, so drop it instead of appending it unscoped.
        scopePluginAgent(allocator, &agent, plugin_name, name_prefix) catch |err| {
            agent.deinit(allocator);
            return err;
        };
        try upsert(out, allocator, agent);
    }
}

/// Rewrite `agent.name` to its scoped `<plugin>:<prefix>:<name>` form and
/// record which plugin supplied it. The attribution is load-bearing, not
/// decorative: the MCP merge needs it to namespace a plugin agent's inline
/// `mcpServers` as `plugin:<plugin>:<server>`, and an unattributed plugin
/// agent has those servers dropped (fail-closed).
fn scopePluginAgent(
    allocator: std.mem.Allocator,
    agent: *AgentSpec,
    plugin_name: []const u8,
    name_prefix: []const u8,
) !void {
    const scoped = if (name_prefix.len == 0)
        try std.fmt.allocPrint(allocator, "{s}:{s}", .{ plugin_name, agent.name })
    else
        try std.fmt.allocPrint(allocator, "{s}:{s}:{s}", .{ plugin_name, name_prefix, agent.name });
    errdefer allocator.free(scoped);

    const attribution = try allocator.dupe(u8, plugin_name);

    allocator.free(agent.name);
    agent.name = scoped;
    allocator.free(agent.plugin_name);
    agent.plugin_name = attribution;
}

/// Env var `--agents <json>` is passed through as (set via `env.setOverride`
/// from `main.zig`, the same "spawner sets env, reader reads it" pattern
/// `SessionKind.fromEnv`/`ZCODE_SIMPLE` already use elsewhere). Kept as an
/// env-equivalent rather than a new `list()` parameter so every existing
/// call site keeps working unchanged.
pub const ENV_CLI_AGENTS_JSON = "ZCODE_CLI_AGENTS_JSON";

/// cli-flags-05: merge `--agents <json>` (`{"name":{"description":...,
/// "prompt":...}}`) into `out`, taking precedence over any same-named
/// file-defined agent (last-wins `upsert`, matching the plugin-agents
/// precedence above). Never persisted to disk. A malformed or absent env
/// value is a silent no-op -- `args.zig` already validated the JSON shape
/// at parse time, so a failure here is either "flag never passed" (the
/// common case) or an OOM, neither of which should block `agents list`.
fn appendCliAgents(allocator: std.mem.Allocator, out: *std.array_list.Managed(AgentSpec)) !void {
    const env_mod = @import("env.zig");
    const raw = env_mod.getOwned(allocator, ENV_CLI_AGENTS_JSON) catch return;
    defer allocator.free(raw);
    if (raw.len == 0) return;

    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;

    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (!helpers.isSafeIdentifier(entry.key_ptr.*)) continue;
        if (entry.value_ptr.* != .object) continue;
        const def = entry.value_ptr.*.object;
        // "prompt" is Claude's own --agents field name; "system_prompt" is
        // accepted too so a file-derived JSON blob round-trips unchanged.
        const system_prompt = getString(def, "system_prompt") orelse getString(def, "prompt") orelse "";

        const spec = AgentSpec{
            .name = allocator.dupe(u8, entry.key_ptr.*) catch continue,
            .description = allocator.dupe(u8, getString(def, "description") orelse "") catch continue,
            .system_prompt = allocator.dupe(u8, system_prompt) catch continue,
            .model = allocator.dupe(u8, getString(def, "model") orelse "") catch continue,
            .mode = parseMode(getString(def, "mode") orelse ""),
            .tools = parseTools(allocator, def.get("tools")) catch continue,
            .scope = .cli,
            .source_path = allocator.dupe(u8, "--agents") catch continue,
            .mcp_servers = &.{},
            .disallowed_tools = parseTools(allocator, def.get("disallowedTools")) catch continue,
            .skills = parseTools(allocator, def.get("skills")) catch continue,
            .initial_prompt = allocator.dupe(u8, getString(def, "initialPrompt") orelse "") catch continue,
            .effort = allocator.dupe(u8, "") catch continue,
            .permission_mode = allocator.dupe(u8, "") catch continue,
            .max_turns = null,
            .memory = allocator.dupe(u8, "") catch continue,
            .hooks_json = allocator.dupe(u8, "") catch continue,
            .color = allocator.dupe(u8, "") catch continue,
            // "To launch one of your own subagents without the user, project,
            // and local CLAUDE.md files, set `omitClaudeMd: true` in its
            // frontmatter **or `--agents` JSON**."
            .omit_claude_md = parseJsonBool(def.get("omitClaudeMd")),
            .cache_ttl = parseExperimentalCacheTtlJson(allocator, def.get("experimental")) catch continue,
            .isolation = allocator.dupe(u8, getString(def, "isolation") orelse "") catch continue,
        };
        upsert(out, allocator, spec) catch continue;
    }
}

const BuiltinAgentTemplate = struct {
    name: []const u8,
    description: []const u8,
    system_prompt: []const u8,
    model: []const u8 = "",
    mode: AgentMode = .inherit,
    tools: []const []const u8 = &.{},
};

const builtin_agent_templates = [_]BuiltinAgentTemplate{
    .{
        // tools-23: reference-exact casing (cc_system_prompt_2.1.261.md
        // "### Agent": "Built-in agent types: claude (catch-all),
        // claude-code-guide, Explore (read-only search agent),
        // general-purpose, Plan (software architect), statusline-setup.").
        // findByName/upsert compare case-insensitively, so a model (or a
        // user's existing scripts/tests) spelling this "explore" still
        // resolves to the same entry.
        //
        // Provenance: this description and prompt have no port marker and
        // date from before the public history (the 2026-08-20 initial import
        // is squashed), so their origin could not be checked. They were
        // replaced on 2026-12-24 with original zcode text written from a
        // functional description, as a precaution; see PROVENANCE.md. The
        // name, mode and tool list are unchanged.
        .name = "Explore",
        .description = "Looks through the codebase without changing it: finds where things are used, follows calls from one function to the next, and collects evidence across files. Not for edits, test runs or anything else that changes state.",
        .system_prompt =
        \\You investigate code and report what you find. You never change it.
        \\Work quickly with read-only tools: search, open the files that matter, follow the calls.
        \\Back every claim with a file, a function or a quoted line, and leave guesses out.
        \\Close with the few conclusions the caller can act on, and nothing more.
        ,
        .mode = .execution,
        .tools = &.{ "Read", "file_read", "Glob", "Grep", "GitDiff", "GitLog", "git_status", "WebFetch", "WebSearch", "JsonQuery", "TodoRead" },
    },
    .{
        // tools-23: reference-exact casing, see the "Explore" note above.
        //
        // Provenance: this description and prompt have no port marker and
        // date from before the public history (the 2026-08-20 initial import
        // is squashed), so their origin could not be checked. They were
        // replaced on 2026-12-24 with original zcode text written from a
        // functional description, as a precaution; see PROVENANCE.md. The
        // name, mode and tool list are unchanged.
        .name = "Plan",
        .description = "Works out how a task should be done before anyone starts: splits it into steps, names the risks and writes the checklist. Does not make the changes or run tests.",
        .system_prompt =
        \\You turn a task into a plan that someone else will carry out.
        \\Look at whatever code you need with read-only tools, but change nothing in the repository.
        \\Write a short, concrete checklist, and state your assumptions, the risks, and what done looks like.
        \\When the task is already well defined, keep the plan brief enough to start on right away.
        ,
        .mode = .planning,
        .tools = &.{ "Read", "file_read", "Glob", "Grep", "GitDiff", "GitLog", "git_status", "TodoRead", "TodoWrite" },
    },
    .{
        // tools-23: the reference's default agent, used whenever
        // subagent_type is omitted or set to an unrecognized custom name is
        // NOT what happens here (an unrecognized name is still reported as
        // "agent not found" -- see agent_history.activateAgentByNameImpl);
        // this entry only covers the *explicit* `subagent_type:
        // "general-purpose"` spelling and gives it an unrestricted tool
        // allowlist (the reference's general-purpose agent has full tool
        // access, matching the omitted-subagent_type default of "no agent
        // restriction applied" already implemented at the AgentRun call
        // site).
        //
        // Provenance: the description was originally the reference's
        // general-purpose agent description verbatim. Replaced on 2026-12-24
        // with original zcode text written from a functional description;
        // see PROVENANCE.md. The system prompt below is zcode's own.
        .name = DEFAULT_TYPE_NAME,
        .description = "Agent with the full tool set for open-ended work: answering questions that need research, hunting through code, and carrying out tasks with several steps. Hand it a search when you doubt your first few attempts would find the keyword or file.",
        .system_prompt =
        \\You are a general-purpose agent. You have the full tool set available.
        \\Investigate thoroughly, then take whatever concrete action the task calls for -- read, search, edit, run commands, or verify -- rather than stopping at a plan.
        \\Report back with grounded findings and, when you changed anything, exactly what changed.
        ,
        .mode = .inherit,
        .tools = &.{"*"},
    },
    .{
        // tools-23: the description was the reference description verbatim
        // except the product name (zcode never claims to be Claude Code --
        // see repo-wide rule), and the prompt's closing instruction followed
        // the reference agent's.
        //
        // Provenance: both were replaced on 2026-12-24 with original zcode
        // text written from a functional description; see PROVENANCE.md. The
        // agent name, the `statusline` key and the settings paths are kept.
        .name = "statusline-setup",
        .description = "Sets up or changes the user's zcode status line.",
        .system_prompt =
        \\You set up the user's zcode status line.
        \\If the user points at their shell prompt (PS1 or similar), read that configuration first and reproduce it. Write the result as the `statusline` setting in `.zcode/settings.json`, or in `~/.zcode/settings.json` when it should apply everywhere.
        \\Finish by telling the user that later status line changes also go through the "statusline-setup" agent, and that they can come back to it whenever they like.
        ,
        .mode = .execution,
        .tools = &.{ "Read", "file_read", "Write", "file_write", "Edit", "file_edit", "Bash", "shell", "Config" },
    },
    .{
        // tools-23: claude-code-guide -> renamed zcode-guide per package
        // notes (zcode must never claim to be Claude Code/Anthropic). The
        // description was the reference description trimmed to zcode's own
        // surface (no Claude Agent SDK / Claude API / Claude Tag / claude-tag
        // equivalents to point at).
        //
        // Provenance: the description and the prompt's opening line were
        // replaced on 2026-12-24 with original zcode text written from a
        // functional description; see PROVENANCE.md.
        .name = "zcode-guide",
        .description = "Answers questions about zcode itself, such as \"Can zcode...\", \"Does zcode...\" or \"How do I...\": its CLI flags, slash commands, hooks, permissions, MCP servers, settings, config directories and keyboard shortcuts.",
        .system_prompt =
        \\You are the zcode guide. You help people learn how zcode works and how to get the most out of it.
        \\Ground every answer in this repository's actual behavior: read the relevant source (src/cli/args.zig for flags, src/repl_commands.zig for slash commands, src/core/config.zig for settings) or run `zcode --help` / `zcode <subcommand> --help` rather than guessing.
        \\Prefer read-only tools. Do not mutate files or propose speculative answers.
        ,
        .mode = .execution,
        .tools = &.{ "Read", "file_read", "Glob", "Grep", "GitDiff", "GitLog", "git_status", "WebFetch", "Bash", "shell" },
    },
    .{
        // Provenance: this description and prompt have no port marker and
        // date from before the public history (the 2026-08-20 initial import
        // is squashed), so their origin could not be checked. They were
        // replaced on 2026-12-24 with original zcode text written from a
        // functional description, as a precaution; see PROVENANCE.md. The
        // name, mode and tool list are unchanged.
        .name = "verify",
        .description = "Checks that finished work holds up: runs the tests, checks the build and confirms the change does what it should. Not for exploring or for further code changes.",
        .system_prompt =
        \\You check work before anyone claims it is finished.
        \\Use tests, diffs, status checks and builds as your evidence.
        \\Report each check as passed or failed, or name the exact thing that stopped you from checking it.
        \\Change no code that the check does not need.
        ,
        .mode = .execution,
        .tools = &.{ "RunTests", "GitDiff", "git_status", "Read", "Grep", "Glob", "Bash", "shell", "TaskGet", "TaskOutput", "TodoRead", "TodoWrite" },
    },
    .{
        // Provenance: this description and prompt have no port marker and
        // date from before the public history (the 2026-08-20 initial import
        // is squashed), so their origin could not be checked. They were
        // replaced on 2026-12-24 with original zcode text written from a
        // functional description, as a precaution; see PROVENANCE.md. The
        // name, mode and tool list are unchanged.
        .name = "reviewer",
        .description = "Reads a diff the way a demanding reviewer would, looking for bugs, regressions, missing tests and security holes. Does not fix anything or run tests.",
        .system_prompt =
        \\You review changes and hold them to a high bar.
        \\Look first for what is wrong: bugs, unsafe assumptions, regressions, missing tests.
        \\Put the findings before anything else, most serious first, each with its file reference and the reasoning behind it.
        ,
        .mode = .review,
        .tools = &.{ "Read", "file_read", "Glob", "Grep", "GitDiff", "GitLog", "git_status", "TodoRead" },
    },
};

fn appendBuiltinAgents(allocator: std.mem.Allocator, out: *std.array_list.Managed(AgentSpec)) !void {
    for (builtin_agent_templates) |template| {
        try upsert(out, allocator, try buildBuiltinAgent(allocator, template));
    }
}

fn buildBuiltinAgent(allocator: std.mem.Allocator, template: BuiltinAgentTemplate) !AgentSpec {
    // Stage each allocation into a local with its own errdefer so a failure
    // mid-construction frees every successfully-allocated field instead of
    // silently leaking it. Previously an OOM in the trailing `source_path`
    // allocPrint would leak name/description/system_prompt/model/tools.
    const tools = try allocator.alloc([]u8, template.tools.len);
    var tools_filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < tools_filled) : (i += 1) allocator.free(tools[i]);
        allocator.free(tools);
    }
    for (template.tools, 0..) |tool, idx| {
        tools[idx] = try allocator.dupe(u8, tool);
        tools_filled = idx + 1;
    }

    const name = try allocator.dupe(u8, template.name);
    errdefer allocator.free(name);
    const description = try allocator.dupe(u8, template.description);
    errdefer allocator.free(description);
    const system_prompt = try allocator.dupe(u8, template.system_prompt);
    errdefer allocator.free(system_prompt);
    const model = try allocator.dupe(u8, template.model);
    errdefer allocator.free(model);
    const source_path = try std.fmt.allocPrint(allocator, "<builtin:{s}>", .{template.name});

    return .{
        .name = name,
        .description = description,
        .system_prompt = system_prompt,
        .model = model,
        .mode = template.mode,
        .tools = tools,
        .scope = .builtin,
        .source_path = source_path,
        .mcp_servers = &.{},
        .disallowed_tools = &.{},
        .skills = &.{},
        .effort = try allocator.dupe(u8, ""),
        .permission_mode = try allocator.dupe(u8, ""),
        .max_turns = null,
        .memory = try allocator.dupe(u8, ""),
        .hooks_json = try allocator.dupe(u8, ""),
        .color = try allocator.dupe(u8, ""),
    };
}

fn upsert(out: *std.array_list.Managed(AgentSpec), allocator: std.mem.Allocator, incoming: AgentSpec) !void {
    for (out.items, 0..) |*existing, idx| {
        if (eqlIgnoreCase(existing.name, incoming.name)) {
            existing.deinit(allocator);
            out.items[idx] = incoming;
            return;
        }
    }
    // Take ownership on success; on append failure (OOM) free the
    // incoming spec so the caller's `try upsert(...)` doesn't leak it.
    out.append(incoming) catch |err| {
        var tmp = incoming;
        tmp.deinit(allocator);
        return err;
    };
}

fn loadFile(allocator: std.mem.Allocator, path: []const u8, scope: AgentScope) !AgentSpec {
    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(256 * 1024));
    defer allocator.free(data);

    // Strip a possible UTF-8 BOM so a config file authored in
    // PowerShell 5.x or notepad parses cleanly. Without this the
    // first byte (0xEF) makes std.json reject the file with a
    // SyntaxError, even though the JSON content is otherwise valid.
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, parse_helpers_mod.stripBom(data), .{}) catch |err| switch (err) {
        // A malformed agent definition used to leak
        // `error.SyntaxError (provider=..., model=...)` through the
        // agent-runtime envelope on `zcode agents list`. Name the
        // offending file and return a distinct error tag so callers
        // can translate to a clean exit.
        error.SyntaxError, error.UnexpectedToken, error.InvalidCharacter, error.UnexpectedEndOfInput => {
            std_io.stderrWriter().print(
                "error: agents: invalid JSON in agent definition ({s}): {s}\n  - Fix the file's JSON or remove it.\n",
                .{ @errorName(err), path },
            ) catch {};
            return error.InvalidAgentDefinition;
        },
        else => return err,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidAgentDefinition;
    const obj = parsed.value.object;

    const name = getString(obj, "name") orelse return error.InvalidAgentDefinition;
    if (!helpers.isSafeIdentifier(name)) return error.InvalidAgentDefinition;
    const system_prompt = getString(obj, "system_prompt") orelse getString(obj, "prompt") orelse return error.InvalidAgentDefinition;
    if (std.mem.trim(u8, system_prompt, " \t\r\n").len == 0) return error.InvalidAgentDefinition;

    return .{
        .name = try allocator.dupe(u8, name),
        .description = try allocator.dupe(u8, getString(obj, "description") orelse ""),
        .system_prompt = try allocator.dupe(u8, system_prompt),
        .model = try allocator.dupe(u8, getString(obj, "model") orelse ""),
        .mode = parseMode(getString(obj, "mode") orelse ""),
        .tools = try parseTools(allocator, obj.get("tools")),
        .scope = scope,
        .source_path = try allocator.dupe(u8, path),
        .mcp_servers = try parseAgentMcpServers(allocator, obj.get("mcpServers")),
        .disallowed_tools = try parseTools(allocator, obj.get("disallowedTools")),
        .skills = try parseTools(allocator, obj.get("skills")),
        .initial_prompt = try allocator.dupe(u8, getString(obj, "initialPrompt") orelse ""),
        .effort = try parseEffort(allocator, obj.get("effort")),
        .permission_mode = try allocator.dupe(u8, getString(obj, "permissionMode") orelse ""),
        .max_turns = parseMaxTurns(obj.get("maxTurns")),
        .memory = try allocator.dupe(u8, getString(obj, "memory") orelse ""),
        .hooks_json = try parseHooksJson(allocator, obj.get("hooks")),
        .color = try allocator.dupe(u8, getString(obj, "color") orelse ""),
        .omit_claude_md = parseJsonBool(obj.get("omitClaudeMd")),
        .cache_ttl = try parseExperimentalCacheTtlJson(allocator, obj.get("experimental")),
        .isolation = try allocator.dupe(u8, getString(obj, "isolation") orelse ""),
    };
}

/// Load a Markdown+YAML-frontmatter subagent definition (config-layout-04).
/// Claude Code subagents are authored this way: a `---`-fenced frontmatter
/// block (`name`, `description`, `tools`, `model`, `color`, `permissionMode`,
/// `hooks`, `disallowedTools`) followed by the system-prompt body -- the same
/// convention `commands.zig` and `skill_types.zig` already parse via
/// `frontmatter.zig`. Reused here rather than a bespoke YAML reader.
///
/// Unlike the strict JSON loader above (`loadFile`, which rejects a
/// definition missing `name`/`system_prompt`), this stays lenient: a missing
/// `name:` falls back to the file's stem and a missing/empty body yields an
/// empty (but present) system prompt. Markdown agent files are user-authored
/// prose edited directly per the reference's own `/agents` guidance ("edit
/// the files directly"), not machine-generated JSON, so one thin file should
/// not abort the whole agents list.
fn loadMarkdownFile(
    allocator: std.mem.Allocator,
    path: []const u8,
    file_name: []const u8,
    scope: AgentScope,
) !AgentSpec {
    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(256 * 1024));
    defer allocator.free(data);
    const clean = parse_helpers_mod.stripBom(data);

    const stem = if (std.mem.lastIndexOfScalar(u8, file_name, '.')) |idx| file_name[0..idx] else file_name;

    const block = frontmatter.extract(clean);
    const fm = if (block) |b| b.body else "";
    const body = if (block) |b| b.rest else clean;

    const fm_name = frontmatter.getValue(fm, "name");
    const eff_name = if (fm_name) |n| (if (n.len > 0) n else stem) else stem;

    return .{
        .name = try allocator.dupe(u8, eff_name),
        .description = try allocator.dupe(u8, frontmatter.getValue(fm, "description") orelse ""),
        .system_prompt = try allocator.dupe(u8, body),
        .model = try allocator.dupe(u8, frontmatter.getValue(fm, "model") orelse ""),
        .mode = .inherit,
        .tools = try parseFmList(allocator, fm, "tools"),
        .scope = scope,
        .source_path = try allocator.dupe(u8, path),
        .mcp_servers = try parseAgentMcpServersFrontmatter(allocator, fm),
        .disallowed_tools = try parseFmListEither(allocator, fm, "disallowedTools", "disallowed-tools"),
        .skills = try parseFmList(allocator, fm, "skills"),
        .initial_prompt = try allocator.dupe(u8, getEitherFm(fm, "initialPrompt", "initial-prompt") orelse ""),
        .effort = try allocator.dupe(u8, frontmatter.getValue(fm, "effort") orelse ""),
        .permission_mode = try allocator.dupe(u8, getEitherFm(fm, "permissionMode", "permission-mode") orelse ""),
        .max_turns = parseMaxTurnsStr(getEitherFm(fm, "maxTurns", "max-turns")),
        .memory = try allocator.dupe(u8, frontmatter.getValue(fm, "memory") orelse ""),
        .hooks_json = try skill_types.jsonObjectAlloc(allocator, fm, "hooks"),
        .color = try allocator.dupe(u8, frontmatter.getValue(fm, "color") orelse ""),
        .omit_claude_md = parseFmBool(getEitherFm(fm, "omitClaudeMd", "omit-claude-md")),
        .cache_ttl = try parseExperimentalCacheTtlFrontmatter(allocator, fm),
        // "add `isolation: worktree` to the frontmatter of a custom subagent".
        // Stored raw; `core/agent_isolation.classify` is what decides what the
        // value means, and it is the same classifier the Agent tool's
        // `isolation=` argument goes through.
        .isolation = try allocator.dupe(u8, frontmatter.getValue(fm, "isolation") orelse ""),
    };
}

/// A frontmatter flag's declared value, in the spellings YAML authors use.
/// Absent, blank and anything unrecognised all read as "not set", because a
/// flag that subtracts from a subagent's context has to default to the
/// context being there.
fn parseFmBool(value: ?[]const u8) bool {
    const s = std.mem.trim(u8, value orelse return false, " \t\r\n\"'");
    if (std.ascii.eqlIgnoreCase(s, "true")) return true;
    if (std.mem.eql(u8, s, "1")) return true;
    if (std.ascii.eqlIgnoreCase(s, "yes")) return true;
    return false;
}

/// `experimental.cacheTtl` from an agent file's frontmatter, as the raw
/// declared spelling (`""` when absent).
///
/// "Write `cacheTtl` inside the `experimental` map, not at the top level of
/// the frontmatter", so the key is reached through the nested block and a
/// top-level `cacheTtl:` is not read at all. `experimental` is an indented
/// YAML block, which is exactly the shape `frontmatter.getValue` stops short
/// of -- `frontmatter_nested.blockToJson` is the reader that already knows it,
/// the same one `mcpServers:` goes through.
///
/// A malformed block, a non-object `experimental`, or a `cacheTtl` that is not
/// a string all yield `""` ("no opinion"): the value is a protocol enum whose
/// only effect is what the operator is billed, and `prompt_cache_ttl.parse`
/// drops anything outside `5m`/`1h` at apply time anyway.
fn parseExperimentalCacheTtlFrontmatter(allocator: std.mem.Allocator, fm: []const u8) ![]u8 {
    const json = (frontmatter_nested.blockToJson(allocator, fm, "experimental") catch null) orelse
        return allocator.dupe(u8, "");
    defer allocator.free(json);

    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, json, .{}) catch
        return allocator.dupe(u8, "");
    defer parsed.deinit();
    if (parsed.value != .object) return allocator.dupe(u8, "");
    return allocator.dupe(u8, getString(parsed.value.object, "cacheTtl") orelse "");
}

/// `experimental.cacheTtl` from a JSON agent definition (`.json` on disk, or
/// one entry of `--agents <json>`). Same field, same leniency, same reason as
/// the frontmatter reader above.
fn parseExperimentalCacheTtlJson(allocator: std.mem.Allocator, value: ?std.json.Value) ![]u8 {
    const v = value orelse return allocator.dupe(u8, "");
    if (v != .object) return allocator.dupe(u8, "");
    return allocator.dupe(u8, getString(v.object, "cacheTtl") orelse "");
}

/// `omitClaudeMd` from a JSON agent definition. Only a real `true` counts; a
/// string `"true"` is accepted because `--agents` JSON is hand-written on a
/// command line.
fn parseJsonBool(value: ?std.json.Value) bool {
    const v = value orelse return false;
    return switch (v) {
        .bool => |b| b,
        .string => |s| parseFmBool(s),
        else => false,
    };
}

/// Frontmatter lookup trying two spellings of the same key (camelCase and
/// kebab-case), mirroring the same convenience `skill_types.zig` provides
/// privately as `getEither`.
fn getEitherFm(fm: []const u8, key_a: []const u8, key_b: []const u8) ?[]const u8 {
    return frontmatter.getValue(fm, key_a) orelse frontmatter.getValue(fm, key_b);
}

/// bench-r15: one LIST-valued frontmatter field of an agent file (`tools`,
/// `disallowedTools`, `skills`), in any of the spellings YAML allows.
///
/// `tools` is documented as "a comma-separated string such as `Read, Grep,
/// Bash` **or a YAML list**", and `disallowedTools` is "Same format as
/// `tools`" -- so all three of
///
///     tools: Read, Grep
///     tools: [Read, Grep]
///     tools:
///       - Read
///       - Grep
///
/// name the same two tools. `skill_types.parseCommaList` over
/// `frontmatter.getValue` handles only the first: it splits the raw value on
/// commas and trims whitespace, so the flow sequence parsed to the entries
/// `[Read` and `Grep]` (and a quoted `"Grep"` kept its quotes, since
/// `getValue` only strips quotes wrapping the whole value), while the block
/// sequence parsed to NOTHING at all -- `getValue` returns the empty string
/// for it, which reads as "no `tools` declared" and therefore as "inherits
/// every tool", failing open on an agent its author restricted.
///
/// `frontmatter.getListValue` is the reader that already knows all three
/// spellings, item quoting included, so these fields go through it. Its
/// result is `[]const []const u8`; `AgentSpec` owns `[][]u8`, hence the copy.
fn parseFmList(allocator: std.mem.Allocator, fm: []const u8, key: []const u8) ![][]u8 {
    const items = try frontmatter.getListValue(allocator, fm, key);
    defer frontmatter.freeList(allocator, items);

    const out = try allocator.alloc([]u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (items, 0..) |item, i| {
        out[i] = try allocator.dupe(u8, item);
        filled = i + 1;
    }
    return out;
}

/// `parseFmList` over the first of two spellings of the same key that is
/// present. `getValue` is the presence test on purpose: it answers non-null
/// for every spelling of the value, including the block sequence (whose key
/// line has nothing after the colon and so reads as the empty string), so a
/// `disallowed-tools:` block is not skipped in favour of an absent
/// `disallowedTools`.
fn parseFmListEither(
    allocator: std.mem.Allocator,
    fm: []const u8,
    key_a: []const u8,
    key_b: []const u8,
) ![][]u8 {
    const key = if (frontmatter.getValue(fm, key_a) != null) key_a else key_b;
    return parseFmList(allocator, fm, key);
}

/// String-valued `maxTurns`/`max-turns` frontmatter parse (the JSON loader's
/// `parseMaxTurns` takes a `std.json.Value`; frontmatter values are always
/// raw strings). Non-numeric or non-positive yields null (inherit).
fn parseMaxTurnsStr(value: ?[]const u8) ?usize {
    const v = value orelse return null;
    const n = std.fmt.parseInt(usize, std.mem.trim(u8, v, " \t"), 10) catch return null;
    return if (n > 0) n else null;
}

/// Parse the `effort` field, which the reference accepts as either a string
/// ("low"/"medium"/"high") or an integer. Normalize to a string; an integer is
/// stringified verbatim so `types.ReasoningEffort.fromString` can interpret it
/// at apply time. Missing/other types yield empty (inherit).
fn parseEffort(allocator: std.mem.Allocator, value: ?std.json.Value) ![]u8 {
    const v = value orelse return allocator.dupe(u8, "");
    return switch (v) {
        .string => |s| allocator.dupe(u8, s),
        .integer => |n| std.fmt.allocPrint(allocator, "{d}", .{n}),
        else => allocator.dupe(u8, ""),
    };
}

/// Parse the `maxTurns` integer. Non-positive or non-integer yields null
/// (inherit the session default).
fn parseMaxTurns(value: ?std.json.Value) ?usize {
    const v = value orelse return null;
    return switch (v) {
        .integer => |n| if (n > 0) @intCast(n) else null,
        else => null,
    };
}

/// Stash the `hooks` block as an opaque JSON string (object or array) so we do
/// not deep-clone a value tree (swarm-tasks-12 footgun). Missing/other types
/// yield empty.
fn parseHooksJson(allocator: std.mem.Allocator, value: ?std.json.Value) ![]u8 {
    const v = value orelse return allocator.dupe(u8, "");
    switch (v) {
        .object, .array => {},
        else => return allocator.dupe(u8, ""),
    }
    var body = std_io.StringBuilder.init(allocator);
    defer body.deinit();
    try std.json.Stringify.value(v, .{}, body.writer());
    return allocator.dupe(u8, body.items());
}

/// Parse an agent definition's `mcpServers` object into structured
/// `ServerConfig`s (mcp-11). The agent-frontmatter servers are tagged with the
/// `dynamic` scope (they are not project/user/local config-file servers) and
/// run through the same canonical parser as project servers. A missing or
/// malformed block yields an empty slice. Mirrors `extractAgentMcpServers`
/// (`services/mcp/utils.ts:466-553`).
fn parseAgentMcpServers(
    allocator: std.mem.Allocator,
    value: ?std.json.Value,
) ![]mcp_config.ServerConfig {
    const v = value orelse return &.{};
    if (v != .object) return &.{};

    // Re-serialize the `mcpServers` object back into a `.mcp.json`-shaped body
    // and reuse the canonical parser so agent servers get identical validation.
    var body = std_io.StringBuilder.init(allocator);
    defer body.deinit();
    try body.writer().writeAll("{\"mcpServers\":");
    try std.json.Stringify.value(v, .{}, body.writer());
    try body.writer().writeByte('}');

    var result = try mcp_config.parseMcpJson(allocator, body.items(), .dynamic, false);
    // Move the parsed servers out; deinitErrorsOnly frees only errors + backing.
    defer result.deinitErrorsOnly(allocator);
    const out = result.servers;
    result.servers = &.{};
    return out;
}

/// The same `mcpServers` block, read out of a Markdown agent file's YAML
/// frontmatter instead of a JSON agent definition.
///
/// The JSON loader hands `parseAgentMcpServers` a ready `std.json.Value`;
/// frontmatter is text, and `frontmatter.getValue` sees only the empty string
/// after `mcpServers:` because the entries live on the indented lines below.
/// `frontmatter_nested.blockToJson` converts that block to JSON so the one
/// canonical `.mcp.json` parser (and its validation) still decides what a
/// server entry means.
///
/// Both spellings of a named-server collection are accepted, because both say
/// the same thing and both appear in hand-written frontmatter:
///
///     mcpServers:            mcpServers:
///       github:                - github:
///         command: npx             command: npx
///
/// A sequence of single-key mappings is folded into one mapping; a sequence
/// item that is anything else is skipped. A block that does not convert to
/// parseable JSON yields no servers at all rather than a partial read -- these
/// entries name a command that gets spawned.
fn parseAgentMcpServersFrontmatter(
    allocator: std.mem.Allocator,
    fm: []const u8,
) ![]mcp_config.ServerConfig {
    const json = (try frontmatter_nested.blockToJson(allocator, fm, "mcpServers")) orelse return &.{};
    defer allocator.free(json);

    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, json, .{}) catch return &.{};
    defer parsed.deinit();

    switch (parsed.value) {
        .object => return parseAgentMcpServers(allocator, parsed.value),
        .array => |items| {
            // Fold `- name: {...}` items into the mapping the parser expects.
            // The map borrows `parsed`'s keys and values, which outlive it.
            var folded: std.json.ObjectMap = .{};
            defer folded.deinit(allocator);
            for (items.items) |item| {
                if (item != .object) continue;
                if (item.object.count() != 1) continue;
                var it = item.object.iterator();
                const entry = it.next() orelse continue;
                try folded.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
            }
            if (folded.count() == 0) return &.{};
            return parseAgentMcpServers(allocator, .{ .object = folded });
        },
        else => return &.{},
    }
}

fn parseTools(allocator: std.mem.Allocator, value: ?std.json.Value) ![][]u8 {
    const v = value orelse return allocator.alloc([]u8, 0);
    if (v != .array) return error.InvalidAgentDefinition;

    const out = try allocator.alloc([]u8, v.array.items.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |item| allocator.free(item);
        allocator.free(out);
    }

    for (v.array.items, 0..) |item, idx| {
        if (item != .string) return error.InvalidAgentDefinition;
        out[idx] = try allocator.dupe(u8, item.string);
        initialized += 1;
    }
    return out;
}

fn parseMode(raw: []const u8) AgentMode {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .inherit;
    if (eqlIgnoreCase(trimmed, "execution")) return .execution;
    if (eqlIgnoreCase(trimmed, "planning")) return .planning;
    if (eqlIgnoreCase(trimmed, "brainstorm")) return .brainstorm;
    if (eqlIgnoreCase(trimmed, "review")) return .review;
    return .inherit;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn userAgentsDir(allocator: std.mem.Allocator) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "agents" });
}

fn lessThan(_: void, a: AgentSpec, b: AgentSpec) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

const eqlIgnoreCase = @import("parse_helpers.zig").eqlIgnoreCase;

const testing = std.testing;

test "cli-flags-05: --agents json merges into list(), taking precedence over a file-defined agent" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers_mod.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // A file-defined "reviewer" agent that --agents should override.
    const agents_dir = try std.fs.path.join(testing.allocator, &.{ cwd, ".zcode", "agents" });
    defer testing.allocator.free(agents_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, agents_dir);
    const file_path = try std.fs.path.join(testing.allocator, &.{ agents_dir, "reviewer.json" });
    defer testing.allocator.free(file_path);
    try std.Io.Dir.cwd().writeFile(rt.io, .{
        .sub_path = file_path,
        .data =
        \\{"name":"reviewer","description":"file version","system_prompt":"You are the file reviewer."}
        ,
    });

    try env_mod.setOverride(ENV_CLI_AGENTS_JSON,
        \\{"reviewer":{"description":"Reviews code","prompt":"You are a CLI reviewer"},"helper":{"prompt":"You help"}}
    );

    const agents = try list(testing.allocator, cwd);
    defer freeList(testing.allocator, agents);

    var found_reviewer = false;
    var found_helper = false;
    for (agents) |a| {
        if (eqlIgnoreCase(a.name, "reviewer")) {
            found_reviewer = true;
            try testing.expectEqual(AgentScope.cli, a.scope);
            try testing.expectEqualStrings("You are a CLI reviewer", a.system_prompt);
            try testing.expectEqualStrings("Reviews code", a.description);
        }
        if (eqlIgnoreCase(a.name, "helper")) found_helper = true;
    }
    try testing.expect(found_reviewer);
    try testing.expect(found_helper);
}

test "--bare skips subagent auto-discovery but keeps builtins and --agents definitions" {
    // Two documented clauses at once: "skipping auto-discovery of your [...]
    // subagents", and the table on the same page that names
    // `--agents <file-or-json>` as the way to load custom agents in bare mode.
    // So the on-disk agent must vanish while the CLI-defined one survives.
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers_mod.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const agents_dir = try std.fs.path.join(testing.allocator, &.{ cwd, ".zcode", "agents" });
    defer testing.allocator.free(agents_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, agents_dir);
    const file_path = try std.fs.path.join(testing.allocator, &.{ agents_dir, "bare-probe.json" });
    defer testing.allocator.free(file_path);
    try std.Io.Dir.cwd().writeFile(rt.io, .{
        .sub_path = file_path,
        .data =
        \\{"name":"bare-probe","description":"on disk","system_prompt":"From the disk."}
        ,
    });
    try env_mod.setOverride(ENV_CLI_AGENTS_JSON,
        \\{"cli-probe":{"description":"from the flag","prompt":"From the flag."}}
    );

    // Control: both are present without the flag.
    {
        const found = try list(testing.allocator, cwd);
        defer freeList(testing.allocator, found);
        try testing.expect(hasAgentNamed(found, "bare-probe"));
        try testing.expect(hasAgentNamed(found, "cli-probe"));
    }

    try env_mod.setOverride("ZCODE_SIMPLE", "1");
    const bare = try list(testing.allocator, cwd);
    defer freeList(testing.allocator, bare);
    // The disk agent is gone; the --agents one and the builtins remain.
    try testing.expect(!hasAgentNamed(bare, "bare-probe"));
    try testing.expect(hasAgentNamed(bare, "cli-probe"));
    var builtins: usize = 0;
    for (bare) |a| {
        if (a.scope == .builtin) builtins += 1;
        try testing.expect(a.scope == .builtin or a.scope == .cli);
    }
    try testing.expect(builtins > 0);
}

test "bench-r7 restricted: --restricted skips subagent auto-discovery, keeping builtins and --agents" {
    // Requirement (3) and the subagent half of requirement (4): a subagent
    // defined by the evaluated checkout is not loaded, because its frontmatter
    // can declare hooks. The built-in agents (compiled in, so the Agent tool
    // still has types to dispatch to) and `--agents` (launcher-supplied, like
    // `--settings`) survive -- which is also what proves the exclusion is the
    // lockdown's doing and not a broken fixture.
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    defer restricted_mode.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers_mod.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const agents_dir = try std.fs.path.join(testing.allocator, &.{ cwd, ".zcode", "agents" });
    defer testing.allocator.free(agents_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, agents_dir);
    const file_path = try std.fs.path.join(testing.allocator, &.{ agents_dir, "restricted-probe.json" });
    defer testing.allocator.free(file_path);
    try std.Io.Dir.cwd().writeFile(rt.io, .{
        .sub_path = file_path,
        .data =
        \\{"name":"restricted-probe","description":"on disk","system_prompt":"From the disk."}
        ,
    });
    try env_mod.setOverride(ENV_CLI_AGENTS_JSON,
        \\{"cli-probe":{"description":"from the flag","prompt":"From the flag."}}
    );

    {
        const found = try list(testing.allocator, cwd);
        defer freeList(testing.allocator, found);
        try testing.expect(hasAgentNamed(found, "restricted-probe"));
        try testing.expect(hasAgentNamed(found, "cli-probe"));
    }

    restricted_mode.install(true);
    const locked = try list(testing.allocator, cwd);
    defer freeList(testing.allocator, locked);
    try testing.expect(!hasAgentNamed(locked, "restricted-probe"));
    try testing.expect(hasAgentNamed(locked, "cli-probe"));
    var builtins: usize = 0;
    for (locked) |a| {
        if (a.scope == .builtin) builtins += 1;
        try testing.expect(a.scope == .builtin or a.scope == .cli);
    }
    try testing.expect(builtins > 0);
}

test "--bare keeps the subagents of a plugin loaded with --plugin-dir, and drops the installed one's" {
    // Same self-inconsistency as the skills side: `core/plugins.zig` keeps
    // `--plugin-dir` plugins outside its bare gate because a flag is the
    // documented way to load a plugin in bare mode, but this module's gate sat
    // *before* `appendPluginAgents`, so the flag-loaded plugin's subagents were
    // dropped with the installed ones. `plugins.list()` already narrows itself
    // to the CLI-supplied roots in bare mode, so the consumer must still run.
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try test_helpers_mod.tmpDirCwd(testing.allocator, &home_tmp);
    defer testing.allocator.free(home);

    // An INSTALLED plugin: bare mode must drop this one's agents.
    try home_tmp.dir.createDirPath(rt.io, ".zcode/plugins/installedplug/agents");
    try home_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/installedplug/plugin.json",
        .data =
        \\{"name":"installedplug","version":"1.0.0","description":"installed"}
        ,
    });
    try home_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/installedplug/agents/stale-probe.json",
        .data =
        \\{"name":"stale-probe","description":"installed","system_prompt":"From an installed plugin."}
        ,
    });

    // A FLAG-loaded plugin: its agents must survive.
    var plug_tmp = testing.tmpDir(.{});
    defer plug_tmp.cleanup();
    try plug_tmp.dir.createDirPath(rt.io, ".claude-plugin");
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude-plugin/plugin.json",
        .data =
        \\{"name":"flagplug","version":"0.0.1","description":"from the flag"}
        ,
    });
    try plug_tmp.dir.createDirPath(rt.io, "agents");
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = "agents/flag-probe.json",
        .data =
        \\{"name":"flag-probe","description":"from the flag","system_prompt":"From the flag-loaded plugin."}
        ,
    });
    const plug_dir = try test_helpers_mod.tmpDirCwd(testing.allocator, &plug_tmp);
    defer testing.allocator.free(plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try test_helpers_mod.tmpDirCwd(testing.allocator, &cwd_tmp);
    defer testing.allocator.free(cwd);

    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(@import("plugins.zig").ENV_CLI_PLUGIN_DIRS, plug_dir);

    // Control: both plugins' agents are present without the flag. Each under
    // its scoped `<plugin>:<name>` name.
    {
        const found = try list(testing.allocator, cwd);
        defer freeList(testing.allocator, found);
        try testing.expect(hasAgentNamed(found, "installedplug:stale-probe"));
        try testing.expect(hasAgentNamed(found, "flagplug:flag-probe"));
    }

    try env_mod.setOverride("ZCODE_SIMPLE", "1");
    const bare = try list(testing.allocator, cwd);
    defer freeList(testing.allocator, bare);
    try testing.expect(!hasAgentNamed(bare, "installedplug:stale-probe"));
    try testing.expect(hasAgentNamed(bare, "flagplug:flag-probe"));
}

fn hasAgentNamed(agents: []const AgentSpec, name: []const u8) bool {
    for (agents) |a| {
        if (eqlIgnoreCase(a.name, name)) return true;
    }
    return false;
}

test "cli-flags-05: findByName resolves a --agents-defined agent with no file on disk" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers_mod.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try env_mod.setOverride(ENV_CLI_AGENTS_JSON,
        \\{"reviewer":{"description":"d","prompt":"You are a reviewer"}}
    );

    const found = try findByName(testing.allocator, cwd, "reviewer");
    try testing.expect(found != null);
    var f = found.?;
    defer f.deinit(testing.allocator);
    try testing.expectEqualStrings("You are a reviewer", f.system_prompt);
}

test "cli-flags-05: a malformed --agents value is a silent no-op" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers_mod.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    try env_mod.setOverride(ENV_CLI_AGENTS_JSON, "not json");

    const agents = try list(testing.allocator, cwd);
    defer freeList(testing.allocator, agents);
    // No crash, and the builtin agents are still present.
    try testing.expect(agents.len > 0);
}

// Pass-39 regression: a corrupt on-disk agent JSON definition used to
// SIGABRT the whole process instead of returning a clean error. list()'s
// errdefer freed `out.items` -- a slice sized to `.items.len` -- against
// the ArrayList's actual allocation, sized to `.capacity`. By the time
// appendFromDir reaches the workspace agents dir, `out` already holds
// every builtin agent, so `.capacity` has grown past `.items.len` and the
// DebugAllocator's size-mismatch canary check panics ("Invalid free") the
// instant the errdefer runs -- aborting instead of unwinding cleanly.
// `zcode agents list` on a hand-corrupted `.zcode/agents/*.json` file must
// exit 1 with a targeted message, not crash.
test "list() returns a clean error instead of crashing on a corrupt workspace agent JSON file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers_mod.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const agents_dir = try std.fs.path.join(testing.allocator, &.{ cwd, ".zcode", "agents" });
    defer testing.allocator.free(agents_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, agents_dir);
    const file_path = try std.fs.path.join(testing.allocator, &.{ agents_dir, "broken.json" });
    defer testing.allocator.free(file_path);
    try std.Io.Dir.cwd().writeFile(rt.io, .{
        .sub_path = file_path,
        .data = "not valid json",
    });

    // Confirm builtins load first (so `out` is genuinely non-empty and past
    // its initial capacity by the time the corrupt file is hit) before
    // asserting the corrupt-file path returns cleanly rather than
    // aborting the test process.
    try testing.expectError(error.InvalidAgentDefinition, list(testing.allocator, cwd));
}

const test_helpers_mod = @import("test_helpers.zig");

test "loadFile parses agent json" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "reviewer.json",
        .data =
        \\{
        \\  "name": "reviewer",
        \\  "description": "Review changes for bugs",
        \\  "prompt": "Focus on regressions and missing tests.",
        \\  "model": "anthropic/claude-sonnet-4-5",
        \\  "mode": "review",
        \\  "tools": ["GitDiff", "Grep", "Read"]
        \\}
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "reviewer.json");
    defer testing.allocator.free(path);

    var agent = try loadFile(testing.allocator, path, .workspace);
    defer agent.deinit(testing.allocator);

    try testing.expectEqualStrings("reviewer", agent.name);
    try testing.expectEqualStrings("Review changes for bugs", agent.description);
    try testing.expectEqualStrings("Focus on regressions and missing tests.", agent.system_prompt);
    try testing.expect(agent.mode == .review);
    try testing.expectEqual(@as(usize, 3), agent.tools.len);
}

// config-layout-04: Markdown+YAML-frontmatter subagent definitions (Claude
// Code's native format) load into a fully populated AgentSpec.
test "loadMarkdownFile parses a Claude Code style Markdown+frontmatter agent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "reviewer.md",
        .data =
        \\---
        \\name: reviewer
        \\description: Reviews diffs
        \\tools: Read, Grep
        \\color: blue
        \\---
        \\You review code.
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "reviewer.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "reviewer.md", .workspace);
    defer agent.deinit(testing.allocator);

    try testing.expectEqualStrings("reviewer", agent.name);
    try testing.expectEqualStrings("Reviews diffs", agent.description);
    try testing.expectEqualStrings("blue", agent.color);
    try testing.expectEqual(@as(usize, 2), agent.tools.len);
    try testing.expectEqualStrings("Read", agent.tools[0]);
    try testing.expectEqualStrings("Grep", agent.tools[1]);
    try testing.expect(std.mem.indexOf(u8, agent.system_prompt, "You review code.") != null);
}

test "bench-r10: loadMarkdownFile reads initialPrompt and the inline mcpServers block" {
    // Two frontmatter keys a Markdown agent file may carry that the loader
    // dropped on the floor: `initialPrompt` was not a key zcode knew at all,
    // and `mcpServers` was hardcoded to the empty slice here even though the
    // JSON loader next door parsed it -- so an agent authored the documented
    // way (Markdown + frontmatter) declared a server that was never read,
    // never merged and never connected.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "greeter.md",
        .data =
        \\---
        \\name: greeter
        \\description: The greeter.
        \\initialPrompt: Start by noting the bench context.
        \\mcpServers:
        \\  - inline:
        \\      type: stdio
        \\      command: python3
        \\      args: ["-u", "server.py"]
        \\      env:
        \\        CAPS: tools
        \\      alwaysLoad: true
        \\---
        \\You are the greeter.
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "greeter.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "greeter.md", .user);
    defer agent.deinit(testing.allocator);

    try testing.expectEqualStrings("Start by noting the bench context.", agent.initial_prompt);

    try testing.expectEqual(@as(usize, 1), agent.mcp_servers.len);
    const srv = agent.mcp_servers[0];
    try testing.expectEqualStrings("inline", srv.name);
    try testing.expectEqual(mcp_config.TransportType.stdio, srv.type);
    try testing.expectEqualStrings("python3", srv.command.?);
    try testing.expectEqual(@as(usize, 2), srv.args.len);
    try testing.expectEqualStrings("-u", srv.args[0]);
    try testing.expectEqualStrings("server.py", srv.args[1]);
    try testing.expectEqual(@as(usize, 1), srv.env.len);
    try testing.expectEqualStrings("CAPS", srv.env[0].key);
    try testing.expectEqualStrings("tools", srv.env[0].value);
    try testing.expectEqual(@as(?bool, true), srv.always_load);

    // The two fields survive a clone, which is how `findByName` hands a spec
    // to its caller -- a field cloned but not copied reads as empty at every
    // real call site while the loader's own test passes.
    var copy = try clone(testing.allocator, &agent);
    defer copy.deinit(testing.allocator);
    try testing.expectEqualStrings(agent.initial_prompt, copy.initial_prompt);
    try testing.expectEqual(@as(usize, 1), copy.mcp_servers.len);
    try testing.expectEqualStrings("inline", copy.mcp_servers[0].name);
}

test "bench-r10: a Markdown agent with no initialPrompt / mcpServers reads as empty" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "plain.md",
        .data = "---\nname: plain\ndescription: Nothing extra.\n---\nBody.\n",
    });
    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "plain.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "plain.md", .user);
    defer agent.deinit(testing.allocator);

    try testing.expectEqualStrings("", agent.initial_prompt);
    try testing.expectEqual(@as(usize, 0), agent.mcp_servers.len);
}

test "bench-r10: the JSON agent loader reads initialPrompt too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "greeter.json",
        .data =
        \\{"name":"greeter","prompt":"You greet.","initialPrompt":"Note the context."}
        ,
    });
    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "greeter.json");
    defer testing.allocator.free(path);

    var agent = try loadFile(testing.allocator, path, .user);
    defer agent.deinit(testing.allocator);
    try testing.expectEqualStrings("Note the context.", agent.initial_prompt);
}

test "loadMarkdownFile falls back to the file stem when frontmatter has no name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "helper.md",
        .data = "---\ndescription: nameless\n---\nBody.\n",
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "helper.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "helper.md", .workspace);
    defer agent.deinit(testing.allocator);

    try testing.expectEqualStrings("helper", agent.name);
}

test "bench-r15: a YAML flow sequence is a tools list, not two bracketed names" {
    // "`tools` ... as a comma-separated string such as `Read, Grep, Bash` or
    // a YAML list", and `disallowedTools` is "Same format as `tools`".
    // Splitting the raw value on commas alone parsed `[Read, Grep]` into the
    // entries `[Read` and `Grep]`, neither of which is a tool name: as a pure
    // filter that quietly narrowed the agent to nothing, and under the
    // zero-tools spawn gate it refuses the agent outright and blames the
    // author's spelling of `Read`.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "flow.md",
        .data =
        \\---
        \\name: flow
        \\description: Flow-sequence lists
        \\tools: [Read, Grep]
        \\disallowedTools: ["Bash(git push *)", Write]
        \\skills: [pdf]
        \\---
        \\You review code.
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "flow.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "flow.md", .workspace);
    defer agent.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), agent.tools.len);
    try testing.expectEqualStrings("Read", agent.tools[0]);
    try testing.expectEqualStrings("Grep", agent.tools[1]);
    // Per-entry quotes go too, so a quoted specifier entry still names Bash.
    try testing.expectEqual(@as(usize, 2), agent.disallowed_tools.len);
    try testing.expectEqualStrings("Bash(git push *)", agent.disallowed_tools[0]);
    try testing.expectEqualStrings("Write", agent.disallowed_tools[1]);
    try testing.expectEqual(@as(usize, 1), agent.skills.len);
    try testing.expectEqualStrings("pdf", agent.skills[0]);

    // ...and the entries are what `allowsTool` compares against, which is the
    // whole point: a flow-sequence list must filter like the inline one.
    try testing.expect(allowsTool(&agent, "Read"));
    try testing.expect(!allowsTool(&agent, "Write"));
}

test "bench-r15: a YAML block sequence is a tools list too" {
    // The third spelling YAML allows. `getValue` returns the EMPTY STRING for
    // it (there is nothing after the colon), so this used to read as "no
    // tools declared" -- an agent the author restricted to two tools ran with
    // every tool instead, which fails open.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "block.md",
        .data =
        \\---
        \\name: block
        \\description: Block-sequence list
        \\tools:
        \\  - Read
        \\  - Grep
        \\color: blue
        \\---
        \\You review code.
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "block.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "block.md", .workspace);
    defer agent.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), agent.tools.len);
    try testing.expectEqualStrings("Read", agent.tools[0]);
    try testing.expectEqualStrings("Grep", agent.tools[1]);
    try testing.expectEqualStrings("blue", agent.color);
    try testing.expect(!allowsTool(&agent, "Write"));
}

test "bench-r15: the inline comma spelling still splits on commas, blanks and all" {
    // The spelling every other agent test uses has to keep coming out the
    // same: trimmed, non-empty entries, in order. The one difference is that
    // a per-entry quote is now stripped (`"Grep"` was previously kept with
    // its quotes and so matched no tool either) -- `getValue` only ever
    // stripped quotes wrapping the WHOLE value.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "inline.md",
        .data = "---\nname: inline\ntools: Read ,, \"Grep\" , Bash(git log:*)\ndisallowedTools:\nskills:\n---\nBody.\n",
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "inline.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "inline.md", .workspace);
    defer agent.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 3), agent.tools.len);
    try testing.expectEqualStrings("Read", agent.tools[0]);
    try testing.expectEqualStrings("Grep", agent.tools[1]);
    try testing.expectEqualStrings("Bash(git log:*)", agent.tools[2]);
    // A key with nothing after it is an empty list, not a one-item list.
    try testing.expectEqual(@as(usize, 0), agent.disallowed_tools.len);
    try testing.expectEqual(@as(usize, 0), agent.skills.len);
}

// config-layout-03: `.claude/agents` (project) and `~/.claude/agents` (user)
// are read alongside the zcode-native roots.
test "list finds a project .claude/agents/*.md entry with no .zcode counterpart" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude/agents");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/agents/reviewer.md",
        .data = "---\nname: reviewer\ndescription: Reviews diffs\ntools: Read, Grep\ncolor: blue\n---\nYou review code.\n",
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const agents = try list(testing.allocator, cwd);
    defer freeList(testing.allocator, agents);

    var found: ?AgentSpec = null;
    for (agents) |a| {
        if (std.mem.eql(u8, a.name, "reviewer")) found = a;
    }
    const reviewer = found orelse return error.TestUnexpectedResult;
    try testing.expectEqual(AgentScope.workspace, reviewer.scope);
    try testing.expectEqualStrings("blue", reviewer.color);
    try testing.expectEqual(@as(usize, 2), reviewer.tools.len);
}

test "list finds a user ~/.claude/agents entry with no .zcode counterpart" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try tmp.dir.createDirPath(rt.io, ".claude/agents");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/agents/note-taker.md",
        .data = "---\nname: note-taker\ndescription: Takes notes\n---\nTake notes.\n",
    });

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &cwd_tmp);
    defer testing.allocator.free(cwd);

    const agents = try list(testing.allocator, cwd);
    defer freeList(testing.allocator, agents);

    var found: ?AgentSpec = null;
    for (agents) |a| {
        if (std.mem.eql(u8, a.name, "note-taker")) found = a;
    }
    const note_taker = found orelse return error.TestUnexpectedResult;
    try testing.expectEqual(AgentScope.user, note_taker.scope);
}

test "Task 10: agent definition mcpServers surfaces ServerConfigs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "scout.json",
        .data =
        \\{
        \\  "name": "scout",
        \\  "prompt": "investigate",
        \\  "mcpServers": {
        \\    "search": { "command": "node", "args": ["search.js"] },
        \\    "docs": { "type": "http", "url": "https://docs.example.com/mcp" }
        \\  }
        \\}
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "scout.json");
    defer testing.allocator.free(path);

    var agent = try loadFile(testing.allocator, path, .workspace);
    defer agent.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), agent.mcp_servers.len);

    var saw_search = false;
    var saw_docs = false;
    for (agent.mcp_servers) |s| {
        if (std.mem.eql(u8, s.name, "search")) {
            try testing.expectEqual(mcp_config.TransportType.stdio, s.type);
            try testing.expectEqualStrings("node", s.command.?);
            saw_search = true;
        }
        if (std.mem.eql(u8, s.name, "docs")) {
            try testing.expectEqual(mcp_config.TransportType.http, s.type);
            try testing.expectEqualStrings("https://docs.example.com/mcp", s.url.?);
            saw_docs = true;
        }
    }
    try testing.expect(saw_search and saw_docs);

    // clone must deep-copy the mcp_servers (no double-free / no aliasing).
    var copy = try clone(testing.allocator, &agent);
    defer copy.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), copy.mcp_servers.len);
}

test "Task 12: rich frontmatter parses into a fully populated AgentSpec" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "rich.json",
        .data =
        \\{
        \\  "name": "rich",
        \\  "prompt": "do the thing",
        \\  "tools": ["*"],
        \\  "disallowedTools": ["Write", "Bash"],
        \\  "skills": ["tdd", "diagnose"],
        \\  "effort": "high",
        \\  "permissionMode": "acceptEdits",
        \\  "maxTurns": 7,
        \\  "memory": "project",
        \\  "mcpServers": {
        \\    "search": { "command": "node", "args": ["s.js"] }
        \\  },
        \\  "hooks": { "SubagentStop": [{ "command": "echo done" }] }
        \\}
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "rich.json");
    defer testing.allocator.free(path);

    var agent = try loadFile(testing.allocator, path, .workspace);
    defer agent.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), agent.disallowed_tools.len);
    try testing.expectEqualStrings("Write", agent.disallowed_tools[0]);
    try testing.expectEqualStrings("Bash", agent.disallowed_tools[1]);

    try testing.expectEqual(@as(usize, 2), agent.skills.len);
    try testing.expectEqualStrings("tdd", agent.skills[0]);
    try testing.expectEqualStrings("diagnose", agent.skills[1]);

    try testing.expectEqualStrings("high", agent.effort);
    try testing.expectEqualStrings("acceptEdits", agent.permission_mode);
    try testing.expectEqual(@as(?usize, 7), agent.max_turns);
    try testing.expectEqualStrings("project", agent.memory);
    try testing.expectEqual(@as(usize, 1), agent.mcp_servers.len);
    try testing.expect(agent.hooks_json.len > 0);
    try testing.expect(std.mem.indexOf(u8, agent.hooks_json, "SubagentStop") != null);

    // effort accepted as an integer too (reference accepts string or int).
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "inteffort.json",
        .data =
        \\{ "name": "ie", "prompt": "x", "effort": 2, "maxTurns": 0 }
        ,
    });
    const p2 = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "inteffort.json");
    defer testing.allocator.free(p2);
    var a2 = try loadFile(testing.allocator, p2, .workspace);
    defer a2.deinit(testing.allocator);
    try testing.expectEqualStrings("2", a2.effort);
    // maxTurns of 0 normalizes to null (inherit).
    try testing.expectEqual(@as(?usize, null), a2.max_turns);

    // Minimal agent files (no new fields) still parse with empty defaults.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "minimal.json",
        .data =
        \\{ "name": "minimal", "prompt": "x" }
        ,
    });
    const p3 = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "minimal.json");
    defer testing.allocator.free(p3);
    var a3 = try loadFile(testing.allocator, p3, .workspace);
    defer a3.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), a3.disallowed_tools.len);
    try testing.expectEqual(@as(usize, 0), a3.skills.len);
    try testing.expectEqualStrings("", a3.effort);
    try testing.expectEqualStrings("", a3.permission_mode);
    try testing.expectEqual(@as(?usize, null), a3.max_turns);
    try testing.expectEqualStrings("", a3.memory);
    try testing.expectEqualStrings("", a3.hooks_json);
}

test "an agent file's nested YAML hooks block reaches the hook engine" {
    const alloc = testing.allocator;
    const hook_config = @import("hook_config.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // sub-agents, "Hooks in subagent frontmatter": "Define hooks directly in
    // the subagent's markdown file ... Frontmatter hooks fire when the agent
    // is spawned as a subagent through the Agent tool or an @-mention, and
    // when the agent runs as the main session via --agent".
    //
    // The documented spelling is an indented YAML block. zcode read only the
    // inline-JSON one, so `hooks_json` came out empty for every agent file
    // written the documented way and the registration path -- which is
    // otherwise fully wired -- returned at its first `orelse`.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "fmhook.md",
        .data =
        \\---
        \\name: fmhook
        \\description: d
        \\tools: Bash
        \\hooks:
        \\  PreToolUse:
        \\    - matcher: "Bash"
        \\      hooks:
        \\        - type: command
        \\          command: ./hook.sh
        \\---
        \\
        \\body
        \\
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "fmhook.md");
    defer alloc.free(path);
    var agent = try loadMarkdownFile(alloc, path, "fmhook.md", .user);
    defer agent.deinit(alloc);

    try testing.expect(agent.hooks_json.len > 0);
    const settings = (try hooksSettingsJson(alloc, &agent)).?;
    defer alloc.free(settings);
    var parsed = try hook_config.parse(alloc, settings);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.defs.len);
    try testing.expectEqualStrings("Bash", parsed.defs[0].matcher);
    try testing.expectEqualStrings("./hook.sh", parsed.defs[0].body);

    // The inline-JSON spelling still works -- this adds a reader, it does not
    // replace one.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "inline.md",
        .data = "---\nname: inline\ndescription: d\n" ++
            "hooks: {\"PreToolUse\":[{\"matcher\":\"Read\",\"hooks\":[{\"type\":\"command\",\"command\":\"./i.sh\"}]}]}\n" ++
            "---\nbody\n",
    });
    const p2 = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "inline.md");
    defer alloc.free(p2);
    var inline_agent = try loadMarkdownFile(alloc, p2, "inline.md", .user);
    defer inline_agent.deinit(alloc);
    try testing.expect(std.mem.indexOf(u8, inline_agent.hooks_json, "Read") != null);
}

test "Task 12: disallowedTools overrides a wildcard tools allow-list" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "wild.json",
        .data =
        \\{ "name": "wild", "prompt": "x", "tools": ["*"], "disallowedTools": ["Write"] }
        ,
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "wild.json");
    defer testing.allocator.free(path);

    var agent = try loadFile(testing.allocator, path, .workspace);
    defer agent.deinit(testing.allocator);

    // `*` grants everything except the explicitly disallowed tool.
    try testing.expect(allowsTool(&agent, "Read"));
    try testing.expect(allowsTool(&agent, "GitDiff"));
    try testing.expect(!allowsTool(&agent, "Write"));
    // Case-insensitive disallow match.
    try testing.expect(!allowsTool(&agent, "write"));

    // clone must deep-copy the new fields (no double free / aliasing).
    var copy = try clone(testing.allocator, &agent);
    defer copy.deinit(testing.allocator);
    try testing.expect(!allowsTool(&copy, "Write"));
    try testing.expectEqual(@as(usize, 1), copy.disallowed_tools.len);
}

test "allowsTool honors explicit allow list" {
    var tools = try testing.allocator.alloc([]u8, 2);
    tools[0] = try testing.allocator.dupe(u8, "GitDiff");
    tools[1] = try testing.allocator.dupe(u8, "Read");

    var agent = AgentSpec{
        .name = try testing.allocator.dupe(u8, "reviewer"),
        .description = try testing.allocator.dupe(u8, ""),
        .system_prompt = try testing.allocator.dupe(u8, "prompt"),
        .model = try testing.allocator.dupe(u8, ""),
        .mode = .review,
        .tools = tools,
        .scope = .workspace,
        .source_path = try testing.allocator.dupe(u8, "x"),
        .mcp_servers = &.{},
        .disallowed_tools = &.{},
        .skills = &.{},
        .effort = try testing.allocator.dupe(u8, ""),
        .permission_mode = try testing.allocator.dupe(u8, ""),
        .max_turns = null,
        .memory = try testing.allocator.dupe(u8, ""),
        .hooks_json = try testing.allocator.dupe(u8, ""),
        .color = try testing.allocator.dupe(u8, ""),
    };
    defer agent.deinit(testing.allocator);

    try testing.expect(allowsTool(&agent, "GitDiff"));
    try testing.expect(!allowsTool(&agent, "Write"));
}

test "findByName resolves builtin agents" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var agent = (try findByName(testing.allocator, cwd, "explore")) orelse return error.MissingBuiltinAgent;
    defer agent.deinit(testing.allocator);

    try testing.expectEqual(agent.scope, .builtin);
    try testing.expectEqual(agent.mode, .execution);
    try testing.expect(allowsTool(&agent, "Read"));
    try testing.expect(!allowsTool(&agent, "Write"));
}

test "tools-23: reference built-in agent types resolve case-insensitively" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // "Explore"/"Plan" are the reference-exact display names; lowercase
    // spellings (what a model or an old zcode transcript might send) still
    // resolve to the same entry via case-insensitive lookup.
    {
        var agent = (try findByName(testing.allocator, cwd, "Explore")) orelse return error.MissingBuiltinAgent;
        defer agent.deinit(testing.allocator);
        try testing.expectEqualStrings("Explore", agent.name);
    }
    {
        var agent = (try findByName(testing.allocator, cwd, "explore")) orelse return error.MissingBuiltinAgent;
        defer agent.deinit(testing.allocator);
        try testing.expectEqualStrings("Explore", agent.name);
    }
    {
        var agent = (try findByName(testing.allocator, cwd, "plan")) orelse return error.MissingBuiltinAgent;
        defer agent.deinit(testing.allocator);
        try testing.expectEqualStrings("Plan", agent.name);
    }
}

test "tools-23: general-purpose builtin has an unrestricted tool allowlist" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var agent = (try findByName(testing.allocator, cwd, "general-purpose")) orelse return error.MissingBuiltinAgent;
    defer agent.deinit(testing.allocator);

    try testing.expectEqual(agent.scope, .builtin);
    try testing.expect(allowsTool(&agent, "Read"));
    try testing.expect(allowsTool(&agent, "Write"));
    try testing.expect(allowsTool(&agent, "Bash"));
}

test "tools-23: statusline-setup and zcode-guide builtins resolve" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    {
        var agent = (try findByName(testing.allocator, cwd, "statusline-setup")) orelse return error.MissingBuiltinAgent;
        defer agent.deinit(testing.allocator);
        try testing.expect(allowsTool(&agent, "Write"));
        try testing.expect(!allowsTool(&agent, "GitCommit"));
    }
    {
        // Renamed from the reference's "claude-code-guide" -- zcode never
        // claims to be Claude Code.
        var agent = (try findByName(testing.allocator, cwd, "zcode-guide")) orelse return error.MissingBuiltinAgent;
        defer agent.deinit(testing.allocator);
        try testing.expect(allowsTool(&agent, "Read"));
        try testing.expect(!allowsTool(&agent, "Write"));
        try testing.expect((try findByName(testing.allocator, cwd, "claude-code-guide")) == null);
    }
}

// ── Task 17.4: plugin-provided agents (plugins-04) ────────────────

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

// Pin HOME (and clear XDG_CONFIG_HOME) so paths.resolve / userPluginsRoot
// resolve into the tmp tree, making a tmp user-scope plugin loadable. Mirrors
// the HOME-pinning helper in plugins.zig / plugin_settings.zig tests. The
// zcode_home becomes <home>/.zcode.
const PluginAgentsHomeRestore = struct {
    prev_home: ?[]u8,
    prev_xdg: ?[]u8,

    fn deinit(self: PluginAgentsHomeRestore, allocator: std.mem.Allocator) void {
        if (self.prev_home) |h| {
            const z = allocator.dupeSentinel(u8, h, 0) catch null;
            if (z) |zz| {
                _ = setenv("HOME", zz, 1);
                allocator.free(zz);
            }
            allocator.free(h);
        } else _ = unsetenv("HOME");
        if (self.prev_xdg) |x| {
            const z = allocator.dupeSentinel(u8, x, 0) catch null;
            if (z) |zz| {
                _ = setenv("XDG_CONFIG_HOME", zz, 1);
                allocator.free(zz);
            }
            allocator.free(x);
        } else _ = unsetenv("XDG_CONFIG_HOME");
    }
};

fn pinPluginAgentsHome(allocator: std.mem.Allocator, home: []const u8) !PluginAgentsHomeRestore {
    const env = @import("env.zig");
    const prev_home = env.getOwned(allocator, "HOME") catch null;
    const prev_xdg = env.getOwned(allocator, "XDG_CONFIG_HOME") catch null;
    const home_z = try allocator.dupeSentinel(u8, home, 0);
    defer allocator.free(home_z);
    _ = setenv("HOME", home_z, 1);
    _ = unsetenv("XDG_CONFIG_HOME");
    return .{ .prev_home = prev_home, .prev_xdg = prev_xdg };
}

fn agentInList(agents: []AgentSpec, name: []const u8) ?*AgentSpec {
    for (agents) |*a| {
        if (eqlIgnoreCase(a.name, name)) return a;
    }
    return null;
}

test "Task 17.4: enabled plugin agents/ dir surfaces with plugin scope" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A user-scope plugin (loaded enabled by default, no trust gate) shipping
    // agents/reviewer.json. HOME is the tmp root so userPluginsRoot resolves to
    // <root>/.zcode/plugins; cwd is a distinct subdir so the plugin is NOT also
    // discovered as a workspace plugin.
    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/pluga/agents");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/pluga/plugin.json",
        .data =
        \\{ "name": "pluga", "version": "1.0.0", "description": "d", "entrypoint": "run.sh" }
        ,
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/pluga/agents/reviewer.json",
        .data =
        \\{ "name": "reviewer_plug", "prompt": "review from a plugin", "mode": "review" }
        ,
    });

    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(home);
    const restore = try pinPluginAgentsHome(allocator, home);
    defer restore.deinit(allocator);

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "proj");
    defer allocator.free(cwd);

    const agents = try list(allocator, cwd);
    defer freeList(allocator, agents);

    const found = agentInList(agents, "pluga:reviewer_plug") orelse return error.MissingPluginAgent;
    try testing.expectEqual(AgentScope.plugin, found.scope);
    try testing.expectEqual(AgentMode.review, found.mode);
    // bench-r10-r2: the SCOPE tag alone cannot say which plugin, and the MCP
    // merge needs the name to namespace a plugin agent's inline `mcpServers`
    // `plugin:<plugin>:<server>`. An unattributed plugin agent has its servers
    // dropped, so this stamp is load-bearing, not decorative.
    try testing.expectEqualStrings("pluga", found.plugin_name);

    // And a non-plugin agent carries no attribution to be confused with one.
    if (agentInList(agents, "general-purpose")) |builtin| {
        try testing.expectEqual(AgentScope.builtin, builtin.scope);
        try testing.expectEqualStrings("", builtin.plugin_name);
    }
}

test "Task 17.4: disabled plugin agents are absent from list" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A workspace-scope plugin in an untrusted tmp loads disabled by default
    // (trust_default = false), so its agents must not appear. The plugin ships
    // an agents/ dir to prove it is the disabled gate, not a missing dir, that
    // suppresses it.
    //
    // Pin HOME to a private tmp dir before touching the tmp workspace: trust
    // status walks up via `git -C <cwd> rev-parse --show-toplevel`, which
    // resolves this tmp dir (created under the real repo's .zig-cache/tmp) to
    // THIS repo's own root -- and on a machine where the real
    // ~/.zcode/trust/repos.json has already trusted this repo (e.g. a
    // developer's checkout), that would make the "untrusted tmp" assumption
    // false and the plugin load enabled. Pinning HOME points the trust-store
    // lookup at an empty, private store so the test's trust_default=false
    // premise holds regardless of the real machine's trust state.
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const fake_home = try @import("test_helpers.zig").tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(fake_home);
    const home_restore = try pinPluginAgentsHome(allocator, fake_home);
    defer home_restore.deinit(allocator);

    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/plugb/agents");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/plugb/plugin.json",
        .data =
        \\{ "name": "plugb", "version": "1.0.0", "description": "d", "entrypoint": "run.sh" }
        ,
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/plugb/agents/ghost.json",
        .data =
        \\{ "name": "ghost_agent", "prompt": "should not appear" }
        ,
    });

    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    // Sanity: the plugin is present but disabled.
    {
        const plugins_mod = @import("plugins.zig");
        const plist = try plugins_mod.list(allocator, cwd);
        defer plugins_mod.freeList(allocator, plist);
        try testing.expectEqual(@as(usize, 1), plist.len);
        try testing.expect(!plist[0].enabled);
    }

    const agents = try list(allocator, cwd);
    defer freeList(allocator, agents);

    try testing.expect(agentInList(agents, "plugb:ghost_agent") == null);
    try testing.expect(agentInList(agents, "ghost_agent") == null);
}

test "Task 17.4: a plugin agent named like a builtin does not shadow it" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // An enabled user-scope plugin ships agents/reviewer.json named "reviewer",
    // the same name as the BUILTIN reviewer. Plugin agents are appended last,
    // so before the scoped name went in the last-wins upsert silently replaced
    // the builtin: loading any plugin that happened to ship `agents/review*`
    // changed what `--agent reviewer` ran. The documented name is
    // `<plugin>:<name>`, so the two cannot collide -- both must be present,
    // each with its own prompt.
    try tmp.dir.createDirPath(rt.io, ".zcode/plugins/plugc/agents");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/plugc/plugin.json",
        .data =
        \\{ "name": "plugc", "version": "1.0.0", "description": "d", "entrypoint": "run.sh" }
        ,
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/plugc/agents/reviewer.json",
        .data =
        \\{ "name": "reviewer", "prompt": "plugin-provided reviewer override", "mode": "review" }
        ,
    });

    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(home);
    const restore = try pinPluginAgentsHome(allocator, home);
    defer restore.deinit(allocator);

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "proj");
    defer allocator.free(cwd);

    const agents = try list(allocator, cwd);
    defer freeList(allocator, agents);

    // Exactly one entry per name (no duplication).
    var bare_count: usize = 0;
    var scoped_count: usize = 0;
    for (agents) |a| {
        if (eqlIgnoreCase(a.name, "reviewer")) bare_count += 1;
        if (eqlIgnoreCase(a.name, "plugc:reviewer")) scoped_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), bare_count);
    try testing.expectEqual(@as(usize, 1), scoped_count);

    // The builtin survives, with its own prompt untouched.
    const builtin = agentInList(agents, "reviewer") orelse return error.MissingReviewer;
    try testing.expectEqual(AgentScope.builtin, builtin.scope);
    try testing.expect(!std.mem.eql(u8, "plugin-provided reviewer override", builtin.system_prompt));

    // And the plugin's own copy is reachable under its scoped name.
    const scoped = agentInList(agents, "plugc:reviewer") orelse return error.MissingPluginReviewer;
    try testing.expectEqual(AgentScope.plugin, scoped.scope);
    try testing.expectEqualStrings("plugc", scoped.plugin_name);
    try testing.expectEqualStrings("plugin-provided reviewer override", scoped.system_prompt);
}

test "a --plugin-dir plugin's agent resolves by its documented plugin:agent name" {
    // bench-r14: `--agent benchplug:reviewer --plugin-dir <plug>` exited 2 with
    // `agent not found`. `appendPluginAgents` loaded the file and stamped the
    // scope, but never formed the scoped name the docs promise, and
    // `findByName` only ever compares against `agent.name`. The agent was
    // therefore reachable ONLY under its bare name -- where it also shadowed
    // the builtin -- so the name an operator is told to pass resolved to
    // nothing.
    const allocator = testing.allocator;
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try @import("test_helpers.zig").tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);

    var plug_tmp = testing.tmpDir(.{});
    defer plug_tmp.cleanup();
    try plug_tmp.dir.createDirPath(rt.io, ".claude-plugin");
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude-plugin/plugin.json",
        .data =
        \\{"name":"benchplug","version":"0.0.1","description":"d"}
        ,
    });
    // Both layouts the docs name: a file at the `agents/` root, and one in a
    // subfolder whose name joins into the scoped name.
    try plug_tmp.dir.createDirPath(rt.io, "agents/review");
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = "agents/reviewer.md",
        .data =
        \\---
        \\name: reviewer
        \\description: review the bench changes
        \\---
        \\
        \\You are the bench plugin reviewer.
        \\
        ,
    });
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = "agents/review/security.md",
        .data =
        \\---
        \\description: review security
        \\---
        \\
        \\You are the bench plugin security reviewer.
        \\
        ,
    });
    const plug_dir = try @import("test_helpers.zig").tmpDirCwd(allocator, &plug_tmp);
    defer allocator.free(plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try @import("test_helpers.zig").tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(@import("plugins.zig").ENV_CLI_PLUGIN_DIRS, plug_dir);

    // The name `--agent` is given resolves...
    var found = (try findByName(allocator, cwd, "benchplug:reviewer")) orelse
        return error.MissingScopedPluginAgent;
    defer found.deinit(allocator);
    try testing.expectEqual(AgentScope.plugin, found.scope);
    try testing.expectEqualStrings("benchplug", found.plugin_name);
    try testing.expect(std.mem.indexOf(u8, found.system_prompt, "bench plugin reviewer") != null);

    // ...a subfolder contributes its own segment, and the file name is the
    // last one when the frontmatter sets no `name`...
    var nested = (try findByName(allocator, cwd, "benchplug:review:security")) orelse
        return error.MissingNestedPluginAgent;
    defer nested.deinit(allocator);
    try testing.expectEqual(AgentScope.plugin, nested.scope);

    // ...and the builtin `reviewer` is still the builtin.
    var builtin = (try findByName(allocator, cwd, "reviewer")) orelse
        return error.MissingBuiltinReviewer;
    defer builtin.deinit(allocator);
    try testing.expectEqual(AgentScope.builtin, builtin.scope);
}

test "bench-r16: a disallowedTools entry with a specifier removes the whole tool" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The documented shape, verbatim: "An entry with a specifier, such as
    // `Bash(git push *)`, still removes the whole tool."
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "nopush.md",
        .data = "---\nname: nopush\ndescription: No shell.\ndisallowedTools: Bash(git push *)\n---\nYou are the no-push agent.\n",
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "nopush.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "nopush.md", .workspace);
    defer agent.deinit(testing.allocator);

    // The entry is stored verbatim -- `agents show` round-trips what the file
    // declared -- and the MATCH reads only its tool-position head.
    try testing.expectEqual(@as(usize, 1), agent.disallowed_tools.len);
    try testing.expectEqualStrings("Bash(git push *)", agent.disallowed_tools[0]);

    try testing.expect(disallowsTool(&agent, "Bash"));
    try testing.expect(!allowsTool(&agent, "Bash"));
    try testing.expect(!allowsTool(&agent, "bash"));
    // Nothing else is touched: the agent declares no `tools`, so it inherits.
    try testing.expect(allowsTool(&agent, "Read"));

    // An agent with ONLY a deny list still restricts, or the advertised-set
    // filter never runs and the tool stays in the request.
    try testing.expect(restrictsTools(&agent));
}

test "bench-r16-r2: a tools entry with a specifier names its tool on the ALLOW side too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // `disallowedTools` is "Same format as `tools`", so the same grammar has
    // to mean the same thing in both lists. The regression: the deny loop
    // read the entry's head while the allow loop compared the raw text, so
    // `tools: Bash(git log *)` resolved through the zero-tools ADMISSION gate
    // (which strips the specifier) and then matched nothing in `allowsTool` --
    // the subagent launched with an empty advertised tool set and no refusal.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "logger.md",
        .data = "---\nname: logger\ndescription: Reads history.\ntools: Bash(git log *), Read\n---\nYou are the logger.\n",
    });

    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "logger.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "logger.md", .workspace);
    defer agent.deinit(testing.allocator);

    // Stored verbatim, as the deny side is: `agents show` round-trips the file.
    try testing.expectEqual(@as(usize, 2), agent.tools.len);
    try testing.expectEqualStrings("Bash(git log *)", agent.tools[0]);

    try testing.expect(allowsTool(&agent, "Bash"));
    try testing.expect(allowsTool(&agent, "bash"));
    try testing.expect(allowsTool(&agent, "Read"));
    // Non-vacuous: the list is still an ALLOWLIST, not a pass-through.
    try testing.expect(!allowsTool(&agent, "Write"));
    try testing.expect(restrictsTools(&agent));

    // ...and the head extraction is shared with `allowsAllTools`, so a
    // wildcard entry written with a specifier is still a wildcard.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "star.md",
        .data = "---\nname: star\ndescription: d\ntools: \"*(anything)\"\n---\nbody\n",
    });
    const star_path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "star.md");
    defer testing.allocator.free(star_path);
    var star = try loadMarkdownFile(testing.allocator, star_path, "star.md", .workspace);
    defer star.deinit(testing.allocator);
    try testing.expect(allowsAllTools(&star));
}

test "bench-r16-r2: a deny head is never narrower than an allow head" {
    // The one asymmetry left between the two lists, pinned so it can only be
    // the fail-closed direction: whenever `toolEntryHead` strips a specifier
    // the two agree, and where it does not the deny side strips MORE, so a
    // malformed entry subtracts its tool instead of silently keeping it.
    const entries = [_][]const u8{
        "Bash",
        "Bash(git push *)",
        " Bash(git push *) ",
        "Bash(git push *", // unterminated: the fail-closed case
        "mcp__reports__run(x)",
        "(leading)",
        "*",
    };
    for (entries) |entry| {
        const allow_head = toolEntryHead(entry);
        const deny_head = disallowedToolHead(entry);
        if (std.mem.indexOfScalar(u8, allow_head, '(') == null) {
            // A head a tool name could equal: both lists read it the same way.
            try testing.expectEqualStrings(allow_head, deny_head);
        } else {
            // The allow side kept a specifier, so it can match no tool name at
            // all -- and the deny side must still have found the tool.
            try testing.expect(deny_head.len < allow_head.len);
            try testing.expect(std.mem.indexOfScalar(u8, deny_head, '(') == null);
        }
    }
}

test "bench-r16: restrictsTools covers both halves of a definition" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "plain.json",
        .data =
        \\{ "name": "plain", "prompt": "x" }
        ,
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "wildcard.json",
        .data =
        \\{ "name": "wildcard", "prompt": "x", "tools": ["*"] }
        ,
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "wildcard-deny.json",
        .data =
        \\{ "name": "wd", "prompt": "x", "tools": ["*"], "disallowedTools": ["Bash(git push *)"] }
        ,
    });
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "allowlist.json",
        .data =
        \\{ "name": "al", "prompt": "x", "tools": ["Read"] }
        ,
    });

    const helpers_mod = @import("test_helpers.zig");
    const cases = [_]struct { file: []const u8, restricts: bool }{
        .{ .file = "plain.json", .restricts = false },
        .{ .file = "wildcard.json", .restricts = false },
        // `*` plus a deny entry: the deny still has to subtract.
        .{ .file = "wildcard-deny.json", .restricts = true },
        .{ .file = "allowlist.json", .restricts = true },
    };
    for (cases) |c| {
        const path = try helpers_mod.tmpDirPath(testing.allocator, &tmp, c.file);
        defer testing.allocator.free(path);
        var agent = try loadFile(testing.allocator, path, .workspace);
        defer agent.deinit(testing.allocator);
        try testing.expectEqual(c.restricts, restrictsTools(&agent));
    }
}

test "bench-r16: omitClaudeMd and experimental.cacheTtl parse from frontmatter" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "ttl.md",
        .data = "---\nname: ttl\ndescription: d\nomitClaudeMd: true\nexperimental:\n  cacheTtl: 1h\n---\nbody\n",
    });
    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "ttl.md");
    defer testing.allocator.free(path);

    var agent = try loadMarkdownFile(testing.allocator, path, "ttl.md", .workspace);
    defer agent.deinit(testing.allocator);
    try testing.expect(agent.omit_claude_md);
    try testing.expectEqualStrings("1h", agent.cache_ttl);

    // `clone` deep-copies both (no aliasing, no double free).
    var copy = try clone(testing.allocator, &agent);
    defer copy.deinit(testing.allocator);
    try testing.expect(copy.omit_claude_md);
    try testing.expectEqualStrings("1h", copy.cache_ttl);
}

test "bench-r16: a top-level cacheTtl is not read and absent fields default off" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // "Write `cacheTtl` inside the `experimental` map, not at the top level of
    // the frontmatter." A top-level key is the documented mistake, so it reads
    // as nothing rather than as a lifetime.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "toplevel.md",
        .data = "---\nname: toplevel\ncacheTtl: 1h\n---\nbody\n",
    });
    // The kebab spelling of the flag, and an `experimental` map with other keys.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "kebab.md",
        .data = "---\nname: kebab\nomit-claude-md: yes\nexperimental:\n  somethingElse: 3\n---\nbody\n",
    });

    const helpers_mod = @import("test_helpers.zig");
    const p1 = try helpers_mod.tmpDirPath(testing.allocator, &tmp, "toplevel.md");
    defer testing.allocator.free(p1);
    var a1 = try loadMarkdownFile(testing.allocator, p1, "toplevel.md", .workspace);
    defer a1.deinit(testing.allocator);
    try testing.expectEqualStrings("", a1.cache_ttl);
    try testing.expect(!a1.omit_claude_md);

    const p2 = try helpers_mod.tmpDirPath(testing.allocator, &tmp, "kebab.md");
    defer testing.allocator.free(p2);
    var a2 = try loadMarkdownFile(testing.allocator, p2, "kebab.md", .workspace);
    defer a2.deinit(testing.allocator);
    try testing.expect(a2.omit_claude_md);
    try testing.expectEqualStrings("", a2.cache_ttl);
}

test "bench-r21: an agent file's isolation frontmatter reaches the spec and survives a clone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Docs, "Isolate subagents with worktrees": "add `isolation: worktree` to
    // the frontmatter of a custom subagent". The spawn path reads this when
    // the Agent call named no isolation of its own, so a field nothing parses
    // means the subagent silently shares the parent's checkout.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "wt.md",
        .data = "---\nname: wt-worker\ndescription: d\nisolation: worktree\n---\nbody\n",
    });
    // Absent is the common case and has to read as "nothing declared" rather
    // than as a mode.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "plain.md",
        .data = "---\nname: plain\ndescription: d\n---\nbody\n",
    });
    // The JSON form of the same definition, including the `--agents` shape.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "wt.json",
        .data =
        \\{ "name": "wtj", "prompt": "x", "isolation": "worktree" }
        ,
    });

    const helpers_mod = @import("test_helpers.zig");
    const p1 = try helpers_mod.tmpDirPath(testing.allocator, &tmp, "wt.md");
    defer testing.allocator.free(p1);
    var a1 = try loadMarkdownFile(testing.allocator, p1, "wt.md", .workspace);
    defer a1.deinit(testing.allocator);
    try testing.expectEqualStrings("worktree", a1.isolation);

    // `list`/`findByName` hand every caller a clone, so a field the clone
    // drops is a field the spawn path never sees.
    var copy = try clone(testing.allocator, &a1);
    defer copy.deinit(testing.allocator);
    try testing.expectEqualStrings("worktree", copy.isolation);

    const p2 = try helpers_mod.tmpDirPath(testing.allocator, &tmp, "plain.md");
    defer testing.allocator.free(p2);
    var a2 = try loadMarkdownFile(testing.allocator, p2, "plain.md", .workspace);
    defer a2.deinit(testing.allocator);
    try testing.expectEqualStrings("", a2.isolation);

    const p3 = try helpers_mod.tmpDirPath(testing.allocator, &tmp, "wt.json");
    defer testing.allocator.free(p3);
    var a3 = try loadFile(testing.allocator, p3, .workspace);
    defer a3.deinit(testing.allocator);
    try testing.expectEqualStrings("worktree", a3.isolation);
}

test "bench-r21: --agents JSON carries isolation" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride(
        ENV_CLI_AGENTS_JSON,
        \\{"inline":{"description":"d","prompt":"p","isolation":"worktree"}}
        ,
    );

    var out = std.array_list.Managed(AgentSpec).init(testing.allocator);
    defer {
        for (out.items) |*a| a.deinit(testing.allocator);
        out.deinit();
    }
    try appendCliAgents(testing.allocator, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqualStrings("worktree", out.items[0].isolation);
}

test "bench-r16: the JSON loader reads omitClaudeMd and experimental.cacheTtl" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "j.json",
        .data =
        \\{ "name": "j", "prompt": "x", "omitClaudeMd": true,
        \\  "experimental": { "cacheTtl": "5m" } }
        ,
    });
    const path = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "j.json");
    defer testing.allocator.free(path);

    var agent = try loadFile(testing.allocator, path, .workspace);
    defer agent.deinit(testing.allocator);
    try testing.expect(agent.omit_claude_md);
    try testing.expectEqualStrings("5m", agent.cache_ttl);
}

test "bench-r16: --agents JSON carries omitClaudeMd" {
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride(
        ENV_CLI_AGENTS_JSON,
        \\{"inline":{"description":"d","prompt":"p","omitClaudeMd":true}}
        ,
    );

    var out = std.array_list.Managed(AgentSpec).init(testing.allocator);
    defer {
        for (out.items) |*a| a.deinit(testing.allocator);
        out.deinit();
    }
    try appendCliAgents(testing.allocator, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(out.items[0].omit_claude_md);
}

test "bench-r16: an --add-dir root's .claude/agents is a discovery root" {
    var extra = testing.tmpDir(.{});
    defer extra.cleanup();
    var work = testing.tmpDir(.{});
    defer work.cleanup();

    const helpers_mod = @import("test_helpers.zig");
    const extra_root = try helpers_mod.tmpDirCwd(testing.allocator, &extra);
    defer testing.allocator.free(extra_root);
    const cwd = try helpers_mod.tmpDirCwd(testing.allocator, &work);
    defer testing.allocator.free(cwd);

    // HOME pointed at the (agent-free) working dir so the user roots cannot
    // contribute the name under test.
    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", cwd);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try extra.dir.createDirPath(rt.io, ".claude/agents");
    try extra.dir.writeFile(rt.io, .{
        .sub_path = ".claude/agents/added.md",
        .data = "---\nname: added\ndescription: Lives in the added directory\n---\nAdded body.\n",
    });

    defer discovery_roots.uninstall();

    // Without the flag an added directory contributes nothing.
    {
        const agents = try list(testing.allocator, cwd);
        defer freeList(testing.allocator, agents);
        for (agents) |a| try testing.expect(!std.mem.eql(u8, a.name, "added"));
    }

    discovery_roots.installFromCsv(extra_root);
    {
        const agents = try list(testing.allocator, cwd);
        defer freeList(testing.allocator, agents);
        var found = false;
        for (agents) |a| {
            if (std.mem.eql(u8, a.name, "added")) {
                found = true;
                // Repository-supplied content, like the project's own.
                try testing.expectEqual(AgentScope.workspace, a.scope);
            }
        }
        try testing.expect(found);
    }

    // "Subagents ... from any flag-added directory load through the `project`
    // setting source, so they don't load when you exclude that source."
    {
        const settings_sources = @import("settings_sources.zig");
        defer settings_sources.installEnabledSources(null);
        settings_sources.installEnabledSources(.{ .user = true, .project = false, .local = false });

        const agents = try list(testing.allocator, cwd);
        defer freeList(testing.allocator, agents);
        for (agents) |a| try testing.expect(!std.mem.eql(u8, a.name, "added"));
    }
}

test "bench-r16: the project's own agents dir wins over an added directory's" {
    var extra = testing.tmpDir(.{});
    defer extra.cleanup();
    var work = testing.tmpDir(.{});
    defer work.cleanup();
    var home = testing.tmpDir(.{});
    defer home.cleanup();

    const helpers_mod = @import("test_helpers.zig");
    const extra_root = try helpers_mod.tmpDirCwd(testing.allocator, &extra);
    defer testing.allocator.free(extra_root);
    const cwd = try helpers_mod.tmpDirCwd(testing.allocator, &work);
    defer testing.allocator.free(cwd);
    // A HOME of its own: `~/.claude/agents` is scanned AFTER the project root
    // and would otherwise be the same directory as one of the two under test.
    const home_root = try helpers_mod.tmpDirCwd(testing.allocator, &home);
    defer testing.allocator.free(home_root);

    const env_mod = @import("env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home_root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    try extra.dir.createDirPath(rt.io, ".claude/agents");
    try extra.dir.writeFile(rt.io, .{
        .sub_path = ".claude/agents/dup.md",
        .data = "---\nname: dup\ndescription: from the added directory\n---\nAdded.\n",
    });
    try work.dir.createDirPath(rt.io, ".claude/agents");
    try work.dir.writeFile(rt.io, .{
        .sub_path = ".claude/agents/dup.md",
        .data = "---\nname: dup\ndescription: from the project\n---\nProject.\n",
    });

    defer discovery_roots.uninstall();
    discovery_roots.installFromCsv(extra_root);

    const agents = try list(testing.allocator, cwd);
    defer freeList(testing.allocator, agents);

    var found: ?AgentSpec = null;
    for (agents) |a| {
        if (std.mem.eql(u8, a.name, "dup")) found = a;
    }
    const dup = found orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("from the project", dup.description);
}
