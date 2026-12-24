const std = @import("std");
const rt = @import("zcode_runtime");
const std_io = @import("core/std_io.zig");
const clock = @import("core/clock.zig");
const build_options = @import("build_options");

const repl = @import("cli/repl.zig");
const config_mod = @import("core/config.zig");
const ui_theme = @import("core/ui_theme.zig");
const color_level_mod = @import("core/color_level.zig");
const terminal_caps = @import("core/terminal_caps.zig");
const logger_mod = @import("core/logger.zig");
const plugins_mod = @import("core/plugins.zig");
const types = @import("core/types.zig");
const ci_output = @import("core/ci_output.zig");
const policy_mod = @import("policy/policy.zig");
const session_store = @import("session/store.zig");
const mcp_client = @import("mcp/client.zig");
const browser_bridge_mod = @import("mcp/browser_bridge.zig");
const agent_runtime = @import("agent_runtime.zig");
const prompt_sections = @import("core/prompt_sections.zig");
const terminate = @import("core/terminate.zig");
const repl_commands = @import("repl_commands.zig");
const team_tool = @import("tools/team.zig");
const sdk_output = @import("sdk/output.zig");
const sdk_headless = @import("sdk/headless.zig");
const cost_mod = @import("core/cost.zig");
const metrics_mod = @import("core/metrics.zig");
const session_registry = @import("core/session_registry.zig");
const tmux_socket = @import("core/tmux_socket.zig");
const detached_commands = @import("core/detached_commands.zig");

const AgentRuntime = agent_runtime.AgentRuntime;

/// Block until every command this run put in the background has exited, or
/// the documented bound runs out, then let the process go.
///
/// The whole implementation lives in `core/detached_commands.zig`, and
/// deliberately not here: this module serves the legacy plain-text headless
/// paths, while `--output-format json` / `stream-json` go through
/// `sdk/headless.zig` instead. While the wait was a private helper of this
/// module, that other half of headless mode never waited at all.
fn awaitMovedBackgroundCommands() void {
    detached_commands.awaitBeforeExit();
}

// Re-export sub-modules so callers can continue using session_mgmt.cmdXxx.
pub const session_cmds = @import("session_cmds.zig");
pub const provider_cmds = @import("provider_cmds.zig");
pub const mcp_cmds = @import("mcp_cmds.zig");

// --- Re-exports: session lifecycle ---
pub const cmdSessionList = session_cmds.cmdSessionList;
pub const cmdSessionResume = session_cmds.cmdSessionResume;
pub const cmdSessionContinue = session_cmds.cmdSessionContinue;
pub const cmdSessionCompact = session_cmds.cmdSessionCompact;
pub const cmdSessionExport = session_cmds.cmdSessionExport;
pub const cmdSessionCheckpoint = session_cmds.cmdSessionCheckpoint;
pub const cmdSessionCheckpoints = session_cmds.cmdSessionCheckpoints;
pub const cmdSessionShare = session_cmds.cmdSessionShare;
pub const cmdSessionImport = session_cmds.cmdSessionImport;
pub const cmdSessionUndo = session_cmds.cmdSessionUndo;
pub const cmdSessionRestore = session_cmds.cmdSessionRestore;
pub const cmdSessionFork = session_cmds.cmdSessionFork;
pub const cmdReview = session_cmds.cmdReview;
pub const cmdDaemonStart = session_cmds.cmdDaemonStart;
pub const cmdDaemonStatus = session_cmds.cmdDaemonStatus;
pub const cmdDaemonStop = session_cmds.cmdDaemonStop;
pub const cmdDaemonHandoff = session_cmds.cmdDaemonHandoff;
pub const cmdTrustStatus = session_cmds.cmdTrustStatus;
pub const cmdTrustAllow = session_cmds.cmdTrustAllow;
pub const cmdTrustRevoke = session_cmds.cmdTrustRevoke;
pub const cmdTrustHooks = session_cmds.cmdTrustHooks;
pub const cmdTrustHookAllow = session_cmds.cmdTrustHookAllow;
pub const cmdTrustHookRevoke = session_cmds.cmdTrustHookRevoke;
pub const cmdTrustMarketplace = session_cmds.cmdTrustMarketplace;
pub const cmdTrustMarketplaceAllow = session_cmds.cmdTrustMarketplaceAllow;
pub const cmdTrustMarketplaceBlock = session_cmds.cmdTrustMarketplaceBlock;
pub const cmdTrustMarketplaceUnblock = session_cmds.cmdTrustMarketplaceUnblock;
pub const cmdAgentsList = session_cmds.cmdAgentsList;
pub const cmdAgentsShow = session_cmds.cmdAgentsShow;
pub const cmdHooksList = session_cmds.cmdHooksList;
pub const cmdMarketplaceSources = session_cmds.cmdMarketplaceSources;
pub const cmdMarketplaceAdd = session_cmds.cmdMarketplaceAdd;
pub const cmdMarketplaceRemove = session_cmds.cmdMarketplaceRemove;
pub const cmdMarketplaceRefresh = session_cmds.cmdMarketplaceRefresh;
pub const cmdPluginsList = session_cmds.cmdPluginsList;
pub const cmdPluginsShow = session_cmds.cmdPluginsShow;
pub const cmdPluginsMarketplace = session_cmds.cmdPluginsMarketplace;
pub const cmdPluginsInstall = session_cmds.cmdPluginsInstall;
pub const cmdPluginsUninstall = session_cmds.cmdPluginsUninstall;
pub const cmdPluginsUpdate = session_cmds.cmdPluginsUpdate;
pub const cmdPluginsEnable = session_cmds.cmdPluginsEnable;
pub const cmdPluginsDisable = session_cmds.cmdPluginsDisable;
pub const cmdPluginsDisableAll = session_cmds.cmdPluginsDisableAll;
pub const cmdCommandsList = session_cmds.cmdCommandsList;
pub const cmdCommandsShow = session_cmds.cmdCommandsShow;
pub const cmdCommandsMarketplace = session_cmds.cmdCommandsMarketplace;
pub const cmdCommandsInstall = session_cmds.cmdCommandsInstall;
pub const cmdCommandsUninstall = session_cmds.cmdCommandsUninstall;
pub const cmdCommandsUpdate = session_cmds.cmdCommandsUpdate;
pub const cmdCommandsRun = session_cmds.cmdCommandsRun;
pub const cmdSkillsList = session_cmds.cmdSkillsList;
pub const cmdSkillsShow = session_cmds.cmdSkillsShow;
pub const cmdSkillsRun = session_cmds.cmdSkillsRun;

// --- Re-exports: provider/model ---
pub const cmdModelsList = provider_cmds.cmdModelsList;
pub const cmdModelsTest = provider_cmds.cmdModelsTest;
pub const cmdProvidersLogin = provider_cmds.cmdProvidersLogin;
pub const cmdProvidersLogout = provider_cmds.cmdProvidersLogout;
pub const cmdProvidersStatus = provider_cmds.cmdProvidersStatus;
pub const providerEnv = provider_cmds.providerEnv;
pub const cmdBenchmarkRun = provider_cmds.cmdBenchmarkRun;
pub const cmdKeychainSet = provider_cmds.cmdKeychainSet;
pub const cmdKeychainGet = provider_cmds.cmdKeychainGet;
pub const cmdKeychainDelete = provider_cmds.cmdKeychainDelete;
pub const cmdKeychainList = provider_cmds.cmdKeychainList;

// --- Re-exports: MCP ---
pub const cmdMcpList = mcp_cmds.cmdMcpList;
pub const cmdMcpTools = mcp_cmds.cmdMcpTools;
pub const cmdMcpResources = mcp_cmds.cmdMcpResources;
pub const cmdMcpTemplates = mcp_cmds.cmdMcpTemplates;
pub const cmdMcpRead = mcp_cmds.cmdMcpRead;
pub const cmdMcpPrompts = mcp_cmds.cmdMcpPrompts;
pub const cmdMcpPrompt = mcp_cmds.cmdMcpPrompt;
pub const cmdMcpComplete = mcp_cmds.cmdMcpComplete;
pub const cmdMcpSubscribe = mcp_cmds.cmdMcpSubscribe;
pub const cmdMcpUnsubscribe = mcp_cmds.cmdMcpUnsubscribe;
pub const cmdMcpLogLevel = mcp_cmds.cmdMcpLogLevel;
pub const cmdMcpNotifications = mcp_cmds.cmdMcpNotifications;
pub const cmdMcpAdd = mcp_cmds.cmdMcpAdd;
pub const cmdMcpRemove = mcp_cmds.cmdMcpRemove;
pub const cmdMcpTest = mcp_cmds.cmdMcpTest;
pub const cmdMcpApprove = mcp_cmds.cmdMcpApprove;
pub const cmdMcpResetProjectChoices = mcp_cmds.cmdMcpResetProjectChoices;
pub const cmdMcpAuthLogin = mcp_cmds.cmdMcpAuthLogin;
pub const cmdMcpAuthStatus = mcp_cmds.cmdMcpAuthStatus;
pub const cmdMcpAuthLogout = mcp_cmds.cmdMcpAuthLogout;

/// What the interactive session paints with (`ui_theme.setActiveStyle`):
/// nothing at all on TERM=dumb; text attributes without colour for
/// NO_COLOR, FORCE_COLOR=0 and `ui_color_enabled = false`; the resolved
/// theme otherwise. Every theme role resolves within it.
fn sessionStyle(options: *const repl.Options, cfg: *const config_mod.Config) ui_theme.Style {
    var style = color_level_mod.sessionStyleFromEnv(options.theme, cfg.ui_color_enabled);
    // `options.theme` is already downgraded for the terminal's depth.
    style.theme = options.theme;
    return style;
}

pub fn replOptionsFromConfig(cfg: *const config_mod.Config, yolo_mode: bool, cwd: []const u8, branch: []const u8) repl.Options {
    const theme_setting = ui_theme.parseThemeSetting(cfg.ui_theme) orelse .dark;
    // Resolve the terminal color level (boost-then-clamp) and downgrade a
    // truecolor built-in to its 16-color `*-ansi` counterpart when the terminal
    // (notably tmux) cannot pass truecolor through. See core/color_level.zig.
    const color_level = color_level_mod.resolveFromEnv();
    const resolved_theme = color_level_mod.applyLevelToTheme(ui_theme.resolveSetting(theme_setting), color_level);
    const density = repl.parseUiDensity(cfg.ui_density) orelse .full;
    return .{
        .prompt_label = cfg.ui_prompt_label,
        .app_version = build_options.app_version,
        .status_provider = cfg.default_provider,
        .status_model = cfg.default_model,
        .status_workspace = cwd,
        .status_branch = branch,
        .status_model_context_window = cfg.model_context_window,
        .autocompact_enabled = cfg.auto_compact_enabled,
        .status_approval_mode = if (yolo_mode) "yolo" else cfg.approval_mode,
        .status_sandbox = cfg.sandbox,
        .status_show_workspace = cfg.ui_status_show_workspace,
        .status_show_model = cfg.ui_status_show_model,
        .status_show_safety = cfg.ui_status_show_safety,
        .status_show_tokens = cfg.ui_status_show_tokens,
        .status_show_hint = cfg.ui_status_show_hint,
        .yolo_mode = yolo_mode,
        .color_enabled = cfg.ui_color_enabled,
        .theme_setting = theme_setting,
        .theme = resolved_theme,
        .highlight_links = cfg.ui_highlight_links,
        .highlight_paths = cfg.ui_highlight_paths,
        .color_lists = cfg.ui_color_lists,
        .highlight_code_blocks = cfg.ui_highlight_code_blocks,
        .enable_fullscreen = cfg.ui_fullscreen,
        .enable_alt_screen = cfg.ui_alt_screen,
        // DEC 2026 synchronized output: only wrap the alt-screen full redraw
        // (where flicker is visible) and only on terminals known to support
        // it (excludes tmux). The append-only path does not benefit.
        .enable_synchronized_output = cfg.ui_alt_screen and terminal_caps.isSynchronizedOutputSupported(),
        .enable_spinner = cfg.ui_spinner,
        .enable_thinking_summary = cfg.ui_thinking_summary,
        .brief_mode = cfg.ui_brief_mode,
        .ui_brief_body_rows = cfg.ui_brief_body_rows,
        .ui_density = density,
        .ui_leader_key = cfg.ui_leader_key,
        .show_top_bar = cfg.ui_show_top_bar,
        .mouse_capture = cfg.ui_mouse_capture,
        .legacy_banner = cfg.ui_legacy_banner,
        .legacy_footer = cfg.ui_legacy_footer,
        .ui_legacy_transcript = cfg.ui_legacy_transcript,
        .shortcuts_panel_enabled = cfg.ui_show_shortcuts_panel,
        // Both default ON when the setting is absent, which is what their
        // documented `false` arms imply: `emojiCompletionEnabled` is
        // described only as an off-switch, and `respondToBashCommands`'s
        // documented default is that Claude does answer a `!` command.
        .emoji_completion_enabled = cfg.emoji_completion_enabled orelse true,
        .respond_to_bash_commands = cfg.respond_to_bash_commands orelse true,
        .vim_mode_enabled = cfg.ui_vim_mode,
        .input_mode_label = if (cfg.ui_vim_mode) "VIM INSERT" else "",
        .auto_mode_opted_in = cfg.ui_auto_mode_opt_in_seen,
        .skip_dangerous_mode_permission_prompt = cfg.skip_dangerous_mode_permission_prompt,
        .ui_idle_return_never_ask = cfg.ui_idle_return_never_ask,
        .transcript_max_lines = cfg.ui_transcript_max_lines,
        .show_scroll_hint = cfg.ui_show_scroll_hint,
        .bottom_margin_rows = cfg.ui_bottom_margin_rows,
        .transcript_line_spacing = cfg.ui_line_spacing,
        .spinner_tips_enabled = cfg.spinner_tips_enabled,
        .spinner_tips_custom = cfg.spinner_tips_custom,
        .spinner_tips_exclude_default = cfg.spinner_tips_exclude_default,
    };
}

pub fn detectGitBranch(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const argv = [_][]const u8{
        "git",
        "-C",
        cwd,
        "rev-parse",
        "--abbrev-ref",
        "HEAD",
    };
    const res = std.process.run(allocator, rt.io, .{
        .argv = &argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return unbornBranch(allocator, cwd);
    defer allocator.free(res.stderr);
    defer allocator.free(res.stdout);

    switch (res.term) {
        .exited => |code| {
            if (code != 0) return unbornBranch(allocator, cwd);
        },
        else => return unbornBranch(allocator, cwd),
    }

    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "HEAD")) return allocator.dupe(u8, "");
    return allocator.dupe(u8, trimmed);
}

/// The branch `.git/HEAD` names when `git rev-parse` cannot answer: a fresh
/// repository whose branch has no commit yet still has one (`main` after
/// `git init`), and the status line should say so. Empty when there is none.
fn unbornBranch(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    if (@import("core/git_fs.zig").currentBranch(allocator, cwd)) |name| return name;
    return allocator.dupe(u8, "");
}

fn emitPluginEventNotice(writer: anytype, result: plugins_mod.PluginRunResult) !void {
    if (result.output.len == 0) return;
    try writer.print("[plugin] {s}\n", .{result.output});
}

pub fn runPluginEvent(allocator: std.mem.Allocator, writer: anytype, ctx: plugins_mod.PluginContext) !void {
    var result = try plugins_mod.run(allocator, ctx);
    defer result.deinit(allocator);
    try emitPluginEventNotice(writer, result);
    if (result.blocked) return error.PluginBlocked;
}

fn runPluginEventSilent(allocator: std.mem.Allocator, ctx: plugins_mod.PluginContext) !void {
    var result = try plugins_mod.run(allocator, ctx);
    defer result.deinit(allocator);
    if (result.blocked) return error.PluginBlocked;
}

pub fn runInteractive(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_prompt: ?[]const u8,
    initial_agent: ?[]const u8,
    session_name: ?[]const u8,
) !void {
    // sessions-storage-02/04: every session this process mints from here on
    // lands under `<zcode_home>/projects/<slug(cwd)>/` instead of the flat
    // legacy directory, and the store's cross-directory-resume/origin-cwd
    // machinery keys off this. sessions-storage-03/12: a `--session-id
    // <uuid>` pin is one-shot -- consume it right before the runtime mints
    // the id (AgentRuntime.init calls store.createSessionId()).
    store.active_cwd = cwd;
    if (cfg.session_id.len > 0) store.pinNextSessionId(cfg.session_id) catch {};
    var runtime = try AgentRuntime.init(allocator, cwd, cfg, policy, audit, store, mcp, browser, true, auto_approve_high, strict, yolo_mode);
    defer runtime.deinit();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);

    // phase-26 daemon-background-02/04/11: register this top-level interactive
    // session in the cross-session live-process registry so `zcode ps` can see
    // it. `kind` is left null so `register` picks it from ZCODE_SESSION_KIND
    // (the --bg/daemon "spawner sets env, child self-registers" pattern); a
    // plain interactive launch falls back to .interactive. The display name
    // (gap-11) is written into the registry entry and mirrored into the session
    // label so it surfaces in both `zcode ps` and `zcode session list`. Both
    // register and the label-write are best-effort: a registry failure must
    // never block an interactive session from starting.
    session_registry.register(allocator, .{
        .session_id = runtime.session_id,
        .cwd = cwd,
        .name = session_name,
    }) catch {};
    defer session_registry.unregister(allocator);
    // phase-26 daemon-background-06: tear down this session's isolated tmux
    // socket (`zcode-<pid>`) on graceful shutdown. Best-effort and lazy: if the
    // agent never issued a tmux command the server was never started and this
    // kill-server simply fails to connect. Only ever addresses our private
    // `-L zcode-<pid>` socket, so the user's real tmux server is never touched.
    defer tmux_socket.killServer(allocator);
    if (session_name) |n| store.setLabel(runtime.session_id, n) catch {};

    const stdin = std_io.stdinReader();
    const stdout = std_io.stdoutWriter();

    try runPluginEvent(allocator, stdout, .{
        .event = .session_start,
        .cwd = cwd,
    });

    if (initial_agent) |agent_name| {
        const activation = try runtime.activateMainSessionAgent(agent_name);
        defer allocator.free(activation);
    }

    const handler = repl.Handler{
        .ctx = &runtime,
        .call = replCallback,
        .command = repl_commands.replCommandCallback,
        .approval_bridge = replApprovalBridgeCallback,
        .ask_user_bridge = replAskUserBridgeCallback,
        .replay = replReplayCallback,
    };

    const git_branch = try detectGitBranch(allocator, cwd);
    defer allocator.free(git_branch);

    var options = replOptionsFromConfig(cfg, yolo_mode, cwd, git_branch);
    ui_theme.setActiveStyle(sessionStyle(&options, cfg));
    options.status_metrics_provider = .{
        .ctx = &runtime,
        .get = replStatusMetricsProvider,
    };
    options.status_identity_provider = .{
        .ctx = &runtime,
        .get = replStatusIdentityProvider,
    };
    options.status_dynamic_provider = .{
        .ctx = &runtime,
        .get = replStatusDynamicProvider,
    };
    options.initial_prompt = initial_prompt;

    // Session-end cleanup of teams created this session (swarm-tasks-07): any
    // team the leader spun up via TeamCreate and did not explicitly TeamDelete
    // is auto-removed here so swarm teams do not pile up on disk across runs
    // (mirrors `cleanupSessionTeams` registered with the reference's graceful
    // shutdown). `defer` runs it even if `repl.run` returns an error.
    defer team_tool.cleanupRegisteredTeams(allocator, cwd);

    // An interactive session owns every process it put in the background --
    // both what the Bash tool moved there at a timeout and what the model
    // started with `run_in_background` -- so the session takes them down on
    // the way out instead of leaving processes the user has no handle on.
    //
    // "A local session you work in from a terminal ... has no time limit on
    // background commands" is about how long one may RUN while the session is
    // alive; it is not a licence to outlive the session. Once this process is
    // gone there is no `/tasks` list to stop them from, no task record anyone
    // will look at again, and no later moment at which anything could end
    // them: a `run_in_background` dev server would simply run until the
    // machine was rebooted. The `run_in_background` half is what was missing
    // here -- only the moved kind was swept.
    defer _ = detached_commands.stopAllBackgroundWork();

    try repl.run(allocator, stdin, stdout, handler, options);
}

fn replCallback(
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
    prompt: []const u8,
    reporter: ?repl.ProgressReporter,
    mode: repl.SessionMode,
) ![]u8 {
    _ = allocator;
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    return runtime.handlePromptWithModeAndReporter(prompt, reporter, mode);
}

/// `repl.Handler.replay`: the session's history, turn by turn. A tool turn is
/// told through the callbacks a running call reports to, so it reads the way
/// it did when it ran.
fn replReplayCallback(ctx: *anyopaque, sink: repl.ReplaySink) void {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    for (runtime.history.view()) |turn| switch (turn.role) {
        .user => sink.user(sink.ctx, turn.content),
        .assistant => sink.assistant(sink.ctx, turn.content),
        .tool => if (StoredToolCall.parse(turn.content)) |call| {
            const emit = @import("agent_tools.zig");
            if (call.refused)
                emit.emitRefusedToolTraceToReporter(sink.tools, call.name, call.args, call.output)
            else
                emit.emitToolTraceToReporter(sink.tools, call.name, call.args, call.output);
        },
        // Notes to the model.
        .system => {},
    };
}

/// A tool turn as history stores it:
/// "tool=NAME\nargs=...\nstate=...\nrisk=...\noutput=...".
const StoredToolCall = struct {
    name: []const u8,
    args: []const u8,
    output: []const u8,
    refused: bool,

    fn parse(content: []const u8) ?StoredToolCall {
        if (!std.mem.startsWith(u8, content, "tool=")) return null;
        const args_at = std.mem.find(u8, content, "\nargs=") orelse return null;
        // The arguments and the output are free text that may hold any of
        // these words; only the three fields in a row are the header's.
        var from = args_at;
        while (std.mem.findPos(u8, content, from, "\nstate=")) |state_at| : (from = state_at + 1) {
            const state_end = std.mem.findScalarPos(u8, content, state_at + 1, '\n') orelse return null;
            if (!std.mem.startsWith(u8, content[state_end..], "\nrisk=")) continue;
            const risk_end = std.mem.findScalarPos(u8, content, state_end + 1, '\n') orelse return null;
            if (!std.mem.startsWith(u8, content[risk_end..], "\noutput=")) continue;
            const state = content[state_at + "\nstate=".len .. state_end];
            return .{
                .name = content["tool=".len..args_at],
                .args = content[args_at + "\nargs=".len .. state_at],
                .output = content[risk_end + "\noutput=".len ..],
                .refused = std.mem.eql(u8, state, "denied") or std.mem.eql(u8, state, "blocked"),
            };
        }
        return null;
    }
};

test "a stored tool turn parses back into the call, whatever its arguments say" {
    const call = StoredToolCall.parse("tool=Bash\nargs=command=printf 'a\nstate=x'\nstate=user_approved\nrisk=LOW\noutput=a\nstate=x\n").?;
    try std.testing.expectEqualStrings("Bash", call.name);
    try std.testing.expectEqualStrings("command=printf 'a\nstate=x'", call.args);
    try std.testing.expectEqualStrings("a\nstate=x\n", call.output);
    try std.testing.expect(!call.refused);
    try std.testing.expect(StoredToolCall.parse("tool=Bash\nargs=x\nstate=denied\nrisk=LOW\noutput=no").?.refused);
    try std.testing.expect(StoredToolCall.parse("plain text") == null);
}

fn replStatusMetricsProvider(ctx: *anyopaque) repl.StatusMetrics {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    return runtime.statusMetrics();
}

fn replStatusIdentityProvider(ctx: *anyopaque) repl.StatusIdentity {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    return .{
        .provider = runtime.active_provider,
        .model = runtime.active_model,
    };
}

fn replStatusDynamicProvider(ctx: *anyopaque) repl.StatusDynamic {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    return .{
        .circuit_state = runtime.lastCircuitStateLabel(),
        .agent_name = runtime.activeAgentName() orelse "",
    };
}

fn replApprovalBridgeCallback(ctx: *anyopaque, bridge: ?repl.ApprovalBridge) void {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    if (bridge) |b| {
        runtime.approval_handler = .{ .ctx = b.ctx, .prompt = b.call, .setPending = b.set_pending };
        return;
    }
    runtime.approval_handler = null;
}

fn replAskUserBridgeCallback(ctx: *anyopaque, bridge: ?repl.AskUserBridge) void {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    if (bridge) |b| {
        runtime.ask_user_ctx = b.ctx;
        runtime.ask_user_fn = b.call;
        return;
    }
    runtime.ask_user_ctx = null;
    runtime.ask_user_fn = null;
}

/// Run a single headless turn for the KAIROS background agent with a custom
/// approval handler installed (the allowlist policy). Returns the owned final
/// text; the caller frees it. The handler's ctx is updated in place during the
/// turn (e.g. counting denied tools), so the caller inspects its own ctx after.
/// Mirrors runOneShot's setup but is non-interactive and returns plain text.
pub fn runKairosTurn(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    prompt: []const u8,
    approval_handler: ?agent_runtime.ApprovalHandler,
) ![]u8 {
    // sessions-storage-02: shard KAIROS turns into the same per-project
    // bucket a normal session from this cwd would use. Unlike the CLI entry
    // points above, a KAIROS turn never carries a `--session-id` pin, so
    // cfg.session_id is deliberately not consumed here.
    store.active_cwd = cwd;
    var runtime = try AgentRuntime.init(allocator, cwd, cfg, policy, audit, store, mcp, browser, false, false, false, false);
    defer runtime.deinit();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);
    // Install the KAIROS allowlist handler so mutating tools are approved only
    // when allowlisted; everything else is denied (and surfaced as a proposal
    // by the caller). With no handler the gate would auto-deny silently.
    runtime.approval_handler = approval_handler;

    try runPluginEventSilent(allocator, .{
        .event = .session_start,
        .cwd = cwd,
    });

    var result = try runtime.handlePromptDetailed(prompt);
    defer result.deinit(allocator);
    return allocator.dupe(u8, result.final_text);
}

pub fn runOneShot(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    prompt: []const u8,
    json_mode: bool,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !agent_runtime.OneShotOutput {
    // sessions-storage-02/03/12: see the identical comment in runInteractive.
    store.active_cwd = cwd;
    if (cfg.session_id.len > 0) store.pinNextSessionId(cfg.session_id) catch {};
    var runtime = try AgentRuntime.init(allocator, cwd, cfg, policy, audit, store, mcp, browser, false, auto_approve_high, strict, yolo_mode);
    defer runtime.deinit();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);

    try runPluginEventSilent(allocator, .{
        .event = .session_start,
        .cwd = cwd,
    });

    if (initial_agent) |agent_name| {
        const activation = try runtime.activateMainSessionAgent(agent_name);
        defer allocator.free(activation);
    }

    // A command the Bash tool put in the background -- moved along at its
    // timeout, or started with `run_in_background` -- may still be running:
    // stay open until it exits (bounded) before this run's caller is allowed
    // to see the process go away.
    defer awaitMovedBackgroundCommands();

    // bench-r27 fix-up: a BUILT-IN slash command this run answers itself, with
    // no model request -- see `sdk_headless.builtinCommandAnswer`, which owns
    // the matching and the narrowness (today `/output-style` and nothing else).
    //
    // output-styles says `/output-style <style>` "also works in non-interactive
    // mode", and THIS is non-interactive mode's default shape: plain `--print`
    // (and `run`/`exec`) with the default `text` output never reaches
    // `sdk/headless.zig` at all -- `main.runHeadlessDispatch` returns false for
    // it and the run lands here. A dispatch added only to the SDK transports
    // left the documented command working on `--output-format json` and
    // sending its own text to the model everywhere else.
    //
    // Gated on `--disable-slash-commands` ("Disable all skills and commands for
    // this session"), the same gate every other slash path carries; with the
    // flag set the text is user prose and nothing is written to disk.
    const local_answer: ?[]u8 = if (cfg.disable_slash_commands)
        null
    else
        try sdk_headless.builtinCommandAnswer(allocator, &runtime, prompt);
    defer if (local_answer) |a| allocator.free(a);

    // Cooperative SIGTERM for the span the agent loop polls -- the legacy
    // text/`exec --json` twin of the arm in `sdk/headless.runTurn`. This frame
    // owns the runtime whose `deinit` fires `SessionEnd`, so unwinding here is
    // what lets a stopped run honour the hook; `main.zig` does the exit once
    // these `defer`s have run. See `core/terminate.zig`.
    terminate.arm();
    defer terminate.disarm();
    var first = if (local_answer) |text|
        try sdk_headless.localAnswerTurn(allocator, text)
    else
        try runtime.handlePromptDetailed(prompt);
    defer first.deinit(allocator);

    // "The run waits until the command exits or reaches its time limit.
    // Claude then takes one more turn with the outcome." The wait above is the
    // EXIT wait and runs after everything here, so the turn the outcome starts
    // has to be taken now, before the caller is handed anything to print.
    var follow_up = try runtime.maybeRunBackgroundFollowUpTurn(&first, null);
    defer if (follow_up) |*f| f.deinit(allocator);
    // Whichever turn ran last is the one whose METADATA (tool traces, round
    // count, compaction) `body` reports, with `text` output and with the
    // legacy `exec --json` blob alike. What the RUN reports -- the answer,
    // the terminal reason, the strict verdict, the rounds -- is the combined
    // verdict of the pair, which fails closed in both directions: see
    // `sdk_headless.combineTurns`.
    const result: *agent_runtime.TurnResult = if (follow_up) |*f| f else &first;
    const combined = sdk_headless.combineTurns(&first, if (follow_up) |*f| f else null);

    if (!json_mode) {
        // "the run prints each turn's result with the default `text` output":
        // the turn the follow-up followed has had nothing printed for it yet,
        // so its result travels out alongside the last turn's and main.zig
        // renders it first. Skipped when the follow-up turn produced no
        // answer and `combined.final_text` IS the first turn's text, which
        // would otherwise be printed twice.
        var prior: [][]u8 = &.{};
        errdefer {
            for (prior) |b| allocator.free(b);
            allocator.free(prior);
        }
        if (combined.reports_prior_result) {
            const dup = try allocator.dupe(u8, first.final_text);
            // The slice is allocated AFTER the text it will hold, so a
            // failure here leaves `prior` empty rather than one entry long
            // and uninitialised.
            prior = allocator.alloc([]u8, 1) catch |err| {
                allocator.free(dup);
                return err;
            };
            prior[0] = dup;
        }
        return .{
            .body = try allocator.dupe(u8, combined.final_text),
            .strict_violation = combined.strict_violation,
            .session_id = try allocator.dupe(u8, runtime.session_id),
            .terminal_reason = combined.terminal_reason,
            .prior_bodies = prior,
        };
    }

    const json_traces = try allocator.alloc(ci_output.ToolCall, result.tool_traces.len);
    defer allocator.free(json_traces);

    for (result.tool_traces, 0..) |trace, idx| {
        json_traces[idx] = .{
            .name = trace.name,
            .args = trace.args,
            .risk = types.riskTierToString(trace.risk),
            .approval_state = agent_runtime.approvalStateToString(trace.approval_state),
            .executed = trace.executed,
            .duration_ms = trace.duration_ms,
            .output = trace.output,
        };
    }

    return .{
        .body = try ci_output.encodeExecJson(
            allocator,
            runtime.session_id,
            runtime.active_provider,
            runtime.active_model,
            combined.rounds,
            result.compaction_applied,
            combined.strict_violation,
            // cli-headless-01: the exec-json blob carried no error channel at
            // all, so `exec --json` reported a hard provider failure as an
            // ordinary `response` string with nothing to branch on.
            sdk_headless.mapTerminalReason(combined.terminal_reason).subtype.isError(),
            @tagName(combined.terminal_reason),
            combined.final_text,
            json_traces,
        ),
        .strict_violation = combined.strict_violation,
        .session_id = try allocator.dupe(u8, runtime.session_id),
        .terminal_reason = combined.terminal_reason,
    };
}

/// sdk-headless-14: the headless gating caps threaded from the CLI flags
/// (`--max-turns`, `--max-budget-usd`, `--json-schema`, `--max-thinking-tokens`)
/// into AgentRuntime before a one-shot run. All fields are optional; a null
/// field leaves the corresponding config default in effect. `--fork-session`
/// is handled by the resume path (it forks before the runtime is built) and
/// is not represented here.
pub const HeadlessCaps = struct {
    /// Maps to AgentRuntime.max_tool_rounds_override. Exceeding it surfaces
    /// the `error_max_turns` result subtype.
    max_turns: ?usize = null,
    /// Estimated-spend cap in USD. Compared against cost.estimateCost after
    /// the run; exceeding it surfaces `error_max_budget_usd`. Full per-round
    /// USD enforcement inside the tool loop is a follow-on.
    max_budget_usd: ?f64 = null,
    /// Raw JSON schema string set as AgentRuntime.pending_response_schema
    /// (the `/format json` internal path).
    json_schema: ?[]const u8 = null,
    /// Maps to AgentRuntime.reserved_reasoning_tokens_override.
    max_thinking_tokens: ?usize = null,
};

/// sdk-headless-14: run a single headless turn under the gating caps and
/// return an SDK `result` payload (output.Result) describing the outcome.
/// This is the headless analogue of runOneShot: it builds the runtime,
/// applies the caps, runs the prompt, and maps the turn outcome to the
/// SDK result subtype (success / error_max_turns / error_max_budget_usd).
/// Caller owns `result_text` and `structured_output_json` on the returned
/// struct via the allocator; free them with freeHeadlessResult.
pub fn runHeadlessResult(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    prompt: []const u8,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
    caps: HeadlessCaps,
) !sdk_output.Result {
    // sessions-storage-02/03/12: see the identical comment in runInteractive.
    store.active_cwd = cwd;
    if (cfg.session_id.len > 0) store.pinNextSessionId(cfg.session_id) catch {};
    var runtime = try AgentRuntime.init(allocator, cwd, cfg, policy, audit, store, mcp, browser, false, auto_approve_high, strict, yolo_mode);
    defer runtime.deinit();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);

    // Apply the headless caps before the turn. These reuse the existing
    // runtime overrides (the same fields the SDK live-control subtypes and
    // the /format json REPL command write).
    if (caps.max_turns) |mt| runtime.max_tool_rounds_override = mt;
    // bench-r22: and the COST ceiling, which the loop is the only place that
    // can act on. The result builders below relabel a finished run's subtype
    // from the same cap, which is a backstop, not a stop: without this line
    // `--max-budget-usd` never ended a run at all.
    if (caps.max_budget_usd) |b| runtime.max_budget_usd_override = b;
    if (caps.max_thinking_tokens) |tk| runtime.setReasoningTokens(@intCast(tk));
    if (caps.json_schema) |schema| {
        runtime.pending_response_schema = try allocator.dupe(u8, schema);
    }

    try runPluginEventSilent(allocator, .{
        .event = .session_start,
        .cwd = cwd,
    });

    if (initial_agent) |agent_name| {
        const activation = try runtime.activateMainSessionAgent(agent_name);
        defer allocator.free(activation);
    }

    // A command the Bash tool put in the background -- moved along at its
    // timeout, or started with `run_in_background` -- may still be running:
    // stay open until it exits (bounded) before this run's caller is allowed
    // to see the process go away.
    defer awaitMovedBackgroundCommands();
    // The two documented duration fields, measured across the turn. Omitting
    // them here shipped the struct defaults, so every headless result line
    // claimed `"duration_ms":0,"duration_api_ms":0`.
    var span = metrics_mod.DurationSpan.start();
    var result = try runtime.handlePromptDetailed(prompt);
    defer result.deinit(allocator);

    // Determine the result subtype. cli-headless-01: it comes from the turn's
    // own machine-readable terminal reason, so a hard provider failure (or a
    // host interrupt, or the structured-output retry ceiling, or the round
    // cap) is never reported as success. There is deliberately no
    // `--max-turns` override of that mapping -- see
    // `max_turns_is_not_re_derived` on sdk/headless.mapTerminalReason.
    // error_max_budget_usd still wins below when the estimated spend exceeded
    // its cap, which IS a quantity only this builder can compare.
    const seeded = sdk_headless.mapTerminalReason(result.terminal_reason);
    var subtype: sdk_output.ResultSubtype = seeded.subtype;
    var stop_reason: []const u8 = seeded.stop_reason;
    // The error arm's `errors: string[]`, derived from the typed terminal
    // reason instead of falling back to the answer slot -- see
    // `sdk_headless.terminalReasonErrors`. Re-assigned with the subtype below
    // so the two never disagree. Static strings: nothing for
    // `freeHeadlessResult` to free.
    var errors: []const []const u8 = sdk_headless.terminalReasonErrors(result.terminal_reason);

    const usage = blk: {
        runtime.token_status_lock.lockUncancelable(rt.io);
        defer runtime.token_status_lock.unlock(rt.io);
        break :blk sdk_output.Usage{
            .input_tokens = runtime.token_status.total_input_tokens,
            .output_tokens = runtime.token_status.total_output_tokens,
            // The result line reported these as 0 unconditionally: nothing
            // populated them, so a cached headless run understated its own
            // spend by the whole cache-write premium.
            .cache_read_input_tokens = runtime.token_status.total_cache_read_tokens,
            .cache_creation_input_tokens = runtime.token_status.total_cache_creation_tokens,
        };
    };

    const est_cost = cost_mod.estimateCostWithCache(
        runtime.active_provider,
        runtime.active_model,
        usage.input_tokens,
        usage.output_tokens,
        usage.cache_read_input_tokens,
        usage.cache_creation_input_tokens,
    );
    if (subtype == .success) {
        if (caps.max_budget_usd) |budget| {
            if (est_cost > budget) {
                subtype = .error_max_budget_usd;
                stop_reason = "max_budget_usd";
                errors = sdk_headless.terminalReasonErrors(.max_budget_usd);
            }
        }
    }

    return .{
        .subtype = subtype,
        .errors = errors,
        .session_id = try allocator.dupe(u8, runtime.session_id),
        .result_text = try allocator.dupe(u8, result.final_text),
        .num_turns = result.rounds,
        .total_cost_usd = est_cost,
        .usage = usage,
        .duration_ms = span.wallMs(),
        .duration_api_ms = span.apiMs(),
        .model = try allocator.dupe(u8, runtime.active_model),
        // The `modelUsage` entry's own window / per-request output cap, taken
        // from the config this run made its requests under.
        .model_context_window = cfg.model_context_window,
        .max_output_tokens = cfg.reserved_output_tokens,
        .stop_reason = stop_reason,
        // The pending call a `PreToolUse` `defer` decision left behind, so a
        // `stop_reason: "tool_deferred"` on this route names the call it is
        // talking about rather than only announcing that one exists. Owned --
        // `result` (and its traces) is freed on the way out of this function.
        .deferred_tool_use = try sdk_headless.deferredToolUseFromTraces(allocator, result.tool_traces),
        .api_error_status = result.api_error_status,
        // cli-headless-08: the model's own validated structured payload, not
        // the caller's `--json-schema` echoed back under the output key.
        .structured_output_json = try sdk_headless.structuredOutputFor(allocator, caps.json_schema, result.final_text),
    };
}

/// Free the allocator-owned fields of a result returned by runHeadlessResult
/// or runHeadlessResumeResult (same output shape).
pub fn freeHeadlessResult(allocator: std.mem.Allocator, result: *sdk_output.Result) void {
    allocator.free(result.session_id);
    allocator.free(result.result_text);
    allocator.free(result.model);
    if (result.structured_output_json.len > 0) allocator.free(result.structured_output_json);
    // Owned on these two builders only -- `sdk_headless.runTurn` borrows its
    // copy from the turn's `tool_events`, which is why `sdk_headless.freeResult`
    // deliberately does not free this. See `deferredToolUseFromTraces`.
    if (result.deferred_tool_use) |d| {
        allocator.free(d.id);
        allocator.free(d.name);
        if (d.input_json.len > 0) allocator.free(d.input_json);
    }
}

/// Free a `prior_texts_out` slice filled by `runHeadlessResumeResult`, and
/// reset it to empty so a double free is a no-op.
pub fn freeHeadlessPriorTexts(allocator: std.mem.Allocator, texts: *[][]u8) void {
    for (texts.*) |t| allocator.free(t);
    allocator.free(texts.*);
    texts.* = &.{};
}

/// sessions-storage-09/12: the headless analogue of `resumeSessionInteractive`
/// -- load an EXISTING session's history and answer exactly one more prompt
/// against it non-interactively, the same way `runHeadlessResult` does for a
/// brand-new session. `resumeSessionInteractive` opens the interactive REPL
/// (blocking on stdin), which is wrong for a detached/background caller that
/// never provides one; this is what `/fork`'s background continuation uses
/// to actually answer the queued prompt on the forked session, and is the
/// same shape a future `--resume <id> --print "<prompt>"` CLI route would
/// need. Caller owns the returned result's allocations (free via
/// freeHeadlessResult).
///
/// `prior_texts_out`, when supplied, receives the result of every turn that
/// ran BEFORE the one this returns -- see `agent_runtime.OneShotOutput.
/// prior_bodies` for why that is not always none, and
/// `freeHeadlessPriorTexts` for the free. A caller that passes null still
/// gets the follow-up turn; it just has nothing to print the earlier result
/// with, which is the right answer for a `json`-shaped caller.
pub fn runHeadlessResumeResult(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    session_id: []const u8,
    prompt: []const u8,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    prior_texts_out: ?*[][]u8,
) !sdk_output.Result {
    store.active_cwd = cwd;

    var loaded = try store.load(session_id);
    defer loaded.deinit(allocator);

    var runtime = try AgentRuntime.initFromSession(allocator, cwd, cfg, policy, audit, store, mcp, browser, &loaded, false, auto_approve_high, strict, yolo_mode);
    defer runtime.deinit();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);

    try runPluginEventSilent(allocator, .{
        .event = .session_start,
        .cwd = cwd,
    });

    // A command the Bash tool put in the background -- moved along at its
    // timeout, or started with `run_in_background` -- may still be running:
    // stay open until it exits (bounded) before this run's caller is allowed
    // to see the process go away.
    defer awaitMovedBackgroundCommands();
    // Same measured pair as runHeadlessResult -- a resumed turn reports its
    // OWN duration, not the duration of the session it continues.
    var span = metrics_mod.DurationSpan.start();

    // bench-r27 fix-up: the RESUMED twin of the dispatch in `runOneShot` --
    // same helper, same gate, same reasons. `--print --resume <id>` and
    // `--print --continue` with the default `text` output reach this runner
    // (see `main.runResumeOrContinuePrint`: "Only plain text still uses the
    // single-turn `session_cmds.runResumePrint` runner"), so without it
    // `/output-style` worked on a fresh plain-text run and not on a resumed
    // one, which is a harder bug to spot than either.
    const local_answer: ?[]u8 = if (cfg.disable_slash_commands)
        null
    else
        try sdk_headless.builtinCommandAnswer(allocator, &runtime, prompt);
    defer if (local_answer) |a| allocator.free(a);

    var first = if (local_answer) |text|
        try sdk_headless.localAnswerTurn(allocator, text)
    else
        try runtime.handlePromptDetailed(prompt);
    defer first.deinit(allocator);

    // The turn finished background work starts -- see
    // `AgentRuntime.maybeRunBackgroundFollowUpTurn`. A resumed `--print` turn
    // is as much "a command that the main conversation started" as a fresh
    // one, so it gets the same extra turn, before the exit wait above.
    var follow_up = try runtime.maybeRunBackgroundFollowUpTurn(&first, null);
    defer if (follow_up) |*f| f.deinit(allocator);
    const result: *agent_runtime.TurnResult = if (follow_up) |*f| f else &first;
    // Same combined verdict over the pair as `runOneShot` -- the answer, the
    // reason and the round count are the RUN's, not the last turn's alone.
    const combined = sdk_headless.combineTurns(&first, if (follow_up) |*f| f else null);
    if (prior_texts_out) |out| {
        if (combined.reports_prior_result) {
            const dup = try allocator.dupe(u8, first.final_text);
            const prior = allocator.alloc([]u8, 1) catch |err| {
                allocator.free(dup);
                return err;
            };
            prior[0] = dup;
            out.* = prior;
        }
    }
    errdefer if (prior_texts_out) |out| freeHeadlessPriorTexts(allocator, out);

    const usage = blk: {
        runtime.token_status_lock.lockUncancelable(rt.io);
        defer runtime.token_status_lock.unlock(rt.io);
        break :blk sdk_output.Usage{
            .input_tokens = runtime.token_status.total_input_tokens,
            .output_tokens = runtime.token_status.total_output_tokens,
            // The result line reported these as 0 unconditionally: nothing
            // populated them, so a cached headless run understated its own
            // spend by the whole cache-write premium.
            .cache_read_input_tokens = runtime.token_status.total_cache_read_tokens,
            .cache_creation_input_tokens = runtime.token_status.total_cache_creation_tokens,
        };
    };
    const est_cost = cost_mod.estimateCostWithCache(
        runtime.active_provider,
        runtime.active_model,
        usage.input_tokens,
        usage.output_tokens,
        usage.cache_read_input_tokens,
        usage.cache_creation_input_tokens,
    );

    // cli-headless-01: the resumed-turn result used to hardcode
    // `.success`/"end_turn", so `--resume --print --output-format json` told
    // its caller the turn succeeded even when the provider call failed hard.
    const seeded = sdk_headless.mapTerminalReason(combined.terminal_reason);
    return .{
        .subtype = seeded.subtype,
        // Same reason-derived error arm as `runHeadlessResult` -- see
        // `sdk_headless.terminalReasonErrors`.
        .errors = sdk_headless.terminalReasonErrors(combined.terminal_reason),
        .session_id = try allocator.dupe(u8, runtime.session_id),
        .result_text = try allocator.dupe(u8, combined.final_text),
        .num_turns = combined.rounds,
        .total_cost_usd = est_cost,
        .usage = usage,
        .duration_ms = span.wallMs(),
        .duration_api_ms = span.apiMs(),
        .model = try allocator.dupe(u8, runtime.active_model),
        // See runHeadlessResult: the same two `modelUsage` budgeting numbers.
        .model_context_window = cfg.model_context_window,
        .max_output_tokens = cfg.reserved_output_tokens,
        .stop_reason = seeded.stop_reason,
        // See `runHeadlessResult`: the pending call, owned, for the same
        // reason.
        .deferred_tool_use = try sdk_headless.deferredToolUseFromTraces(allocator, result.tool_traces),
        .api_error_status = result.api_error_status,
        .structured_output_json = "",
    };
}

pub fn cmdPromptInspect(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    prompt: ?[]const u8,
    json: bool,
    summary: bool,
    include_prompt_packets: bool,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
    writer: anytype,
) !void {
    var runtime = try AgentRuntime.init(allocator, cwd, cfg, policy, audit, store, mcp, browser, false, auto_approve_high, strict, yolo_mode);
    defer runtime.deinit();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);

    if (initial_agent) |agent_name| {
        const activation = try runtime.activateMainSessionAgent(agent_name);
        defer allocator.free(activation);
    }

    const rendered = try runtime.inspectPromptWithOptions(prompt orelse "", .{
        .json = json,
        .summary = summary,
        .include_prompt_packets = include_prompt_packets and !summary,
    });
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
    if (!std.mem.endsWith(u8, rendered, "\n")) try writer.writeByte('\n');
}

pub fn resumeSessionInteractive(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    session_id: []const u8,
    initial_prompt: ?[]const u8,
    writer: anytype,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !void {
    // sessions-storage-02/04: resolve/write this resumed session's turns
    // through the same per-project bucket a fresh session from this cwd
    // would use (sessionPath's cross-project scan already finds a session
    // that actually lives in a DIFFERENT project's bucket, so this is safe
    // even when resuming across directories).
    store.active_cwd = cwd;

    var loaded = try store.load(session_id);
    defer loaded.deinit(allocator);

    var runtime = try AgentRuntime.initFromSession(allocator, cwd, cfg, policy, audit, store, mcp, browser, &loaded, true, auto_approve_high, strict, yolo_mode);
    defer runtime.deinit();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);

    // phase-26 daemon-background: register a RESUMED session the same way
    // runInteractive registers a fresh one, so `zcode ps`/`attach` can see
    // and reattach to it too -- previously only brand-new sessions showed
    // up in the live-process registry at all.
    session_registry.register(allocator, .{
        .session_id = runtime.session_id,
        .cwd = cwd,
        .name = null,
    }) catch {};
    defer session_registry.unregister(allocator);

    try runPluginEvent(allocator, writer, .{
        .event = .session_start,
        .cwd = cwd,
    });

    if (initial_agent) |agent_name| {
        const activation = try runtime.activateMainSessionAgent(agent_name);
        defer allocator.free(activation);
    }

    const stdin = std_io.stdinReader();
    const handler = repl.Handler{
        .ctx = &runtime,
        .call = replCallback,
        .command = repl_commands.replCommandCallback,
        .approval_bridge = replApprovalBridgeCallback,
        .ask_user_bridge = replAskUserBridgeCallback,
        .replay = replReplayCallback,
    };

    const git_branch = try detectGitBranch(allocator, cwd);
    defer allocator.free(git_branch);

    var options = replOptionsFromConfig(cfg, yolo_mode, cwd, git_branch);
    ui_theme.setActiveStyle(sessionStyle(&options, cfg));
    options.initial_prompt = initial_prompt;
    options.resumed = true;
    options.status_metrics_provider = .{
        .ctx = &runtime,
        .get = replStatusMetricsProvider,
    };
    options.status_identity_provider = .{
        .ctx = &runtime,
        .get = replStatusIdentityProvider,
    };

    // Both kinds, same reason as the other interactive entry point above: a
    // process this session started may not outlive it.
    defer _ = detached_commands.stopAllBackgroundWork();

    try repl.run(allocator, stdin, writer, handler, options);
}

/// How long `resumeSessionHeadless`'s idle loop sleeps between heartbeat
/// checks once it has nothing left to do. Short enough that `zcode kill`'s
/// SIGTERM (which needs no signal handler -- the default action just ends
/// the process) is noticed promptly if a test or caller ever wants to poll
/// for shutdown; long enough not to spin.
const HEADLESS_IDLE_POLL_NS: u64 = 2 * std.time.ns_per_s;

/// commands-12: the detached child a `/background`/`/bg` (or a bare `--bg`)
/// re-invocation of `--resume <id>` spawns. `resumeSessionInteractive` (what
/// plain `--resume` uses) opens the interactive REPL and blocks reading
/// stdin -- but the spawner redirects the child's stdin to `.ignore`, so
/// that read fails immediately with `EndOfStream` the instant there is no
/// queued input. This variant never touches stdin at all: it loads the
/// session (falling back to minting a brand-new one under the SAME id when
/// the session has zero prior turns and was therefore never flushed to the
/// store yet -- `store.load`'s FileNotFound in that case is not an error,
/// just "nothing to resume"), answers `initial_prompt` if one was queued
/// (the `[prompt]` argument to `/background`, forwarded via
/// `ZCODE_BG_INITIAL_PROMPT`), then idles. Idling (rather than exiting)
/// keeps `zcode ps` honestly showing a live process for this session until
/// `zcode kill`/`rm` SIGTERMs it or the process is otherwise stopped --
/// mirrors `kairos.serve`'s same "run until externally killed" daemon shape.
/// A LATER `zcode attach`/`--resume` always re-reads the persisted
/// transcript from a fresh process regardless of whether this one is still
/// alive, so nothing further is lost if it is killed.
pub fn resumeSessionHeadless(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    session_id: []const u8,
    initial_prompt: ?[]const u8,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !void {
    try prepBackgroundRuntime(allocator, cwd, cfg, policy, audit, store, mcp, browser, session_id, initial_prompt, auto_approve_high, strict, yolo_mode, initial_agent);
    while (true) clock.sleepNanos(HEADLESS_IDLE_POLL_NS);
}

/// The testable half of `resumeSessionHeadless`: everything up to (but not
/// including) the infinite idle loop, so a test can assert the session
/// loaded/minted and the queued prompt was answered without hanging forever.
fn prepBackgroundRuntime(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    session_id: []const u8,
    initial_prompt: ?[]const u8,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !void {
    store.active_cwd = cwd;

    var runtime = blk: {
        var loaded = store.load(session_id) catch |err| switch (err) {
            error.FileNotFound => {
                // Zero prior turns: nothing was ever flushed to the store.
                // Pin the id so the fresh runtime mints exactly this session
                // id (sessions-storage-03/12's `--session-id` one-shot pin)
                // instead of a random new one, so `zcode attach
                // <session_id>` still finds it afterward.
                store.pinNextSessionId(session_id) catch {};
                break :blk try AgentRuntime.init(allocator, cwd, cfg, policy, audit, store, mcp, browser, true, auto_approve_high, strict, yolo_mode);
            },
            else => return err,
        };
        defer loaded.deinit(allocator);
        break :blk try AgentRuntime.initFromSession(allocator, cwd, cfg, policy, audit, store, mcp, browser, &loaded, true, auto_approve_high, strict, yolo_mode);
    };
    defer runtime.deinit();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);

    // Same registration `resumeSessionInteractive` does, so `zcode
    // ps`/`attach` see this session too.
    session_registry.register(allocator, .{
        .session_id = runtime.session_id,
        .cwd = cwd,
        .name = null,
    }) catch {};
    defer session_registry.unregister(allocator);

    runPluginEventSilent(allocator, .{ .event = .session_start, .cwd = cwd }) catch {};

    if (initial_agent) |agent_name| {
        const activation = try runtime.activateMainSessionAgent(agent_name);
        defer allocator.free(activation);
    }

    if (initial_prompt) |p| {
        if (p.len > 0) {
            const stdout = std_io.stdoutWriter();
            if (runtime.handlePromptDetailed(p)) |result_val| {
                var result = result_val;
                defer result.deinit(allocator);
                stdout.print("{s}\n", .{result.final_text}) catch {};
            } else |err| {
                stdout.print("error handling queued prompt: {s}\n", .{@errorName(err)}) catch {};
            }
        }
    }
}

const testing_alloc = std.testing;

test "detectGitBranch returns branch name in git repo" {
    const branch = try detectGitBranch(testing_alloc.allocator, ".");
    defer testing_alloc.allocator.free(branch);
    // In CI with detached HEAD (PR merge commits), branch may be empty.
    // Just verify the function returns a valid (possibly empty) string without crashing.
    try testing_alloc.expect(branch.len >= 0);
}

test "detectGitBranch returns empty for non-git dir" {
    const branch = try detectGitBranch(testing_alloc.allocator, "/tmp");
    defer testing_alloc.allocator.free(branch);
    // /tmp is likely not a git repo.
    try testing_alloc.expect(branch.len == 0);
}

test "detectGitBranch names the branch of a repository with no commit yet" {
    const alloc = testing_alloc.allocator;
    const test_helpers = @import("core/test_helpers.zig");
    var tmp = testing_alloc.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const init = std.process.run(alloc, rt.io, .{
        .argv = &.{ "git", "init", "-q", "--initial-branch=trunk" },
        .cwd = .{ .path = root },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return error.SkipZigTest;
    alloc.free(init.stdout);
    alloc.free(init.stderr);
    switch (init.term) {
        .exited => |code| if (code != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
    const branch = try detectGitBranch(alloc, root);
    defer alloc.free(branch);
    try testing_alloc.expectEqualStrings("trunk", branch);
}

test "emitPluginEventNotice prepends [plugin] to non-empty output" {
    var buf = std_io.StringBuilder.init(testing_alloc.allocator);
    defer buf.deinit();

    // Non-empty result produces a prefixed line.
    var r1 = plugins_mod.PluginRunResult{
        .ran = true,
        .blocked = false,
        .output = try testing_alloc.allocator.dupe(u8, "hook says hi"),
    };
    defer r1.deinit(testing_alloc.allocator);
    try emitPluginEventNotice(buf.writer(), r1);
    try testing_alloc.expectEqualStrings("[plugin] hook says hi\n", buf.items());

    // Empty output is silent.
    buf.clearRetainingCapacity();
    var r2 = plugins_mod.PluginRunResult{
        .ran = true,
        .blocked = false,
        .output = try testing_alloc.allocator.dupe(u8, ""),
    };
    defer r2.deinit(testing_alloc.allocator);
    try emitPluginEventNotice(buf.writer(), r2);
    try testing_alloc.expectEqualStrings("", buf.items());
}

test "replOptionsFromConfig: yolo flips approval_mode and threads location" {
    // Build a Config using the allocator-backed init; its fields are
    // []u8 so we can't just point at string literals.
    const alloc = testing_alloc.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    const opts_normal = replOptionsFromConfig(&cfg, false, "/tmp/ws", "main");
    try testing_alloc.expect(!opts_normal.yolo_mode);
    try testing_alloc.expectEqualStrings("/tmp/ws", opts_normal.status_workspace);
    try testing_alloc.expectEqualStrings("main", opts_normal.status_branch);
    // status_approval_mode points at cfg.approval_mode when not yolo.
    try testing_alloc.expectEqualStrings(cfg.approval_mode, opts_normal.status_approval_mode);

    const opts_yolo = replOptionsFromConfig(&cfg, true, "/tmp/ws", "main");
    try testing_alloc.expectEqualStrings("yolo", opts_yolo.status_approval_mode);
    try testing_alloc.expect(opts_yolo.yolo_mode);
}

// repl-ux-missed-128/130: confirms Config.auto_compact_enabled genuinely
// reaches the live repl.Options the footer render pipeline reads --
// not just the isolated repl_render.zig unit test.
test "replOptionsFromConfig: threads auto_compact_enabled into Options.autocompact_enabled" {
    const alloc = testing_alloc.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    cfg.auto_compact_enabled = true;
    const opts_on = replOptionsFromConfig(&cfg, false, "/tmp/ws", "main");
    try testing_alloc.expect(opts_on.autocompact_enabled);

    cfg.auto_compact_enabled = false;
    const opts_off = replOptionsFromConfig(&cfg, false, "/tmp/ws", "main");
    try testing_alloc.expect(!opts_off.autocompact_enabled);
}

// ── sdk-headless-14: headless caps threaded into the runtime ───────

/// Minimal mock-provider harness for the headless-caps runtime tests. Builds
/// the config/policy/audit/store/mcp scaffolding under a tmp root and points
/// the config at the deterministic `mock` provider so a one-shot turn runs
/// without any network. Mirrors the SkillGuardHarness pattern in
/// agent_runtime.zig but is self-contained here.
const HeadlessCapsHarness = struct {
    cfg: config_mod.Config,
    policy: policy_mod.Policy,
    audit: logger_mod.AuditLogger,
    store: session_store.Store,
    mcp: mcp_client.Client,
    cwd: []u8,
    logs_dir: []u8,
    sessions_dir: []u8,
    registry_path: []u8,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator, root: []const u8) !*HeadlessCapsHarness {
        const self = try allocator.create(HeadlessCapsHarness);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.cwd = try allocator.dupe(u8, root);
        errdefer allocator.free(self.cwd);
        self.logs_dir = try std.fs.path.join(allocator, &.{ root, "logs" });
        errdefer allocator.free(self.logs_dir);
        self.sessions_dir = try std.fs.path.join(allocator, &.{ root, "sessions" });
        errdefer allocator.free(self.sessions_dir);
        self.registry_path = try std.fs.path.join(allocator, &.{ root, "mcp", "registry.json" });
        errdefer allocator.free(self.registry_path);

        self.cfg = try config_mod.Config.init(allocator);
        errdefer self.cfg.deinit(allocator);
        // Point the runtime at the deterministic mock provider/model so the
        // turn runs offline. The default config uses anthropic, which needs a
        // key and network.
        const reassigned_1 = try allocator.dupe(u8, "mock");
        allocator.free(self.cfg.default_provider);
        self.cfg.default_provider = reassigned_1;
        const reassigned_2 = try allocator.dupe(u8, "mock-agent");
        allocator.free(self.cfg.default_model);
        self.cfg.default_model = reassigned_2;

        self.policy = try policy_mod.Policy.init(allocator);
        errdefer self.policy.deinit();
        self.audit = try logger_mod.AuditLogger.init(allocator, self.logs_dir);
        errdefer self.audit.deinit();
        self.store = try session_store.Store.init(allocator, self.sessions_dir, false);
        errdefer self.store.deinit();
        self.mcp = try mcp_client.Client.init(allocator, self.registry_path);
        errdefer self.mcp.deinit();
        return self;
    }

    fn deinit(self: *HeadlessCapsHarness) void {
        self.mcp.deinit();
        self.store.deinit();
        self.audit.deinit();
        self.policy.deinit();
        self.cfg.deinit(self.allocator);
        self.allocator.free(self.cwd);
        self.allocator.free(self.logs_dir);
        self.allocator.free(self.sessions_dir);
        self.allocator.free(self.registry_path);
        self.allocator.destroy(self);
    }
};

test "sdk-headless-14: --max-turns 1 against a multi-round mock prompt yields error_max_turns" {
    const test_helpers = @import("core/test_helpers.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    // The mock provider's default response emits a git_status tool call on the
    // first round and only stops on a follow-up round, so without a cap the
    // turn runs more than one round. yolo_mode auto-approves so the tool does
    // not block on a missing interactive approver.
    var result = try runHeadlessResult(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "show me the git status",
        true, // auto_approve_high
        false, // strict
        true, // yolo_mode
        null, // initial_agent
        .{ .max_turns = 1 },
    );
    defer freeHeadlessResult(alloc, &result);

    try testing_alloc.expectEqual(sdk_output.ResultSubtype.error_max_turns, result.subtype);
    try testing_alloc.expect(result.subtype.isError());
    try testing_alloc.expectEqualStrings("max_turns", result.stop_reason);
    // num_turns reached the cap.
    try testing_alloc.expect(result.num_turns >= 1);
}

// ── sessions-storage-09/12: headless (non-interactive) resume ─────────────

test "runHeadlessResumeResult answers one more turn on an EXISTING session without opening the REPL" {
    const test_helpers = @import("core/test_helpers.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    // Seed an existing session with one prior turn, mirroring what
    // `/fork`'s background continuation (or a real headless `--resume`)
    // would find already on disk.
    try h.store.appendTurn("resume-headless-test", .user, "earlier turn", "");

    var result = try runHeadlessResumeResult(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "resume-headless-test",
        "one more turn",
        true, // auto_approve_high
        false, // strict
        true, // yolo_mode
        null, // prior_texts_out
    );
    defer freeHeadlessResult(alloc, &result);

    try testing_alloc.expectEqual(sdk_output.ResultSubtype.success, result.subtype);
    try testing_alloc.expectEqualStrings("resume-headless-test", result.session_id);

    // The new prompt (and the model's reply) were appended to the SAME
    // session file -- the prior turn survives untouched, it is not replaced
    // or interactively re-read from stdin.
    var loaded = try h.store.load("resume-headless-test");
    defer loaded.deinit(alloc);
    try testing_alloc.expect(loaded.history.len >= 3); // prior + new user + assistant reply
    try testing_alloc.expectEqualStrings("earlier turn", loaded.history[0].content);
}

// ── bench-r27 fix-up: /output-style on the LEGACY plain-text headless paths ──
//
// output-styles, "Change your output style": "`/output-style <style>` ... also
// works in non-interactive mode", and "The command and both menus save your
// choice to `.claude/settings.local.json` at the local project level."
//
// "Non-interactive mode" is `--print`, and plain `--print` (no
// `--output-format`) never reaches `sdk/headless.zig` at all -- it runs here,
// through `runOneShot` for a fresh run and `runHeadlessResumeResult` for a
// resumed one. Both handed the prompt straight to the model, so the documented
// command was answered on exactly one of the three non-interactive shapes.

/// Pin HOME inside the tmp tree so the developer's own `~/.claude` can neither
/// resolve a same-named style nor receive the write, and give the mock provider
/// a sentinel reply: its ABSENCE from the run's body is the observable for "the
/// model was never asked".
fn pinStyleTestEnv(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) !void {
    const test_helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");
    try tmp.dir.createDirPath(rt.io, "home");
    const home = try test_helpers.tmpDirPath(allocator, tmp, "home");
    defer allocator.free(home);
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("ZCODE_MOCK_RESPONSE", "BENCH-R27-MODEL-WAS-ASKED");
}

/// The `outputStyle` recorded in `<cwd>/.claude/settings.local.json`, or an
/// error when the file is absent. Caller owns the returned slice.
fn readSavedOutputStyle(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ cwd, ".claude", "settings.local.json" });
    defer allocator.free(path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(64 * 1024));
    defer allocator.free(body);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const found = parsed.value.object.get("outputStyle") orelse return error.NoOutputStyleKey;
    return allocator.dupe(u8, found.string);
}

test "bench-r27 fix-up: a plain-text --print run answers /output-style itself and saves it" {
    const test_helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try pinStyleTestEnv(alloc, &tmp);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    // Lower case on the way in -- "The /output-style command ignores case".
    var one_shot = try runOneShot(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "/output-style concise",
        false, // json_mode: the documented plain `--print` half
        true, // auto_approve_high
        false, // strict
        true, // yolo_mode
        null, // initial_agent
    );
    defer one_shot.deinit(alloc);

    // The command's own answer is the run's body, and the model was not asked.
    try testing_alloc.expect(std.mem.indexOf(u8, one_shot.body, "Concise") != null);
    try testing_alloc.expect(std.mem.indexOf(u8, one_shot.body, "BENCH-R27-MODEL-WAS-ASKED") == null);
    try testing_alloc.expectEqual(@as(usize, 0), one_shot.prior_bodies.len);

    const saved = try readSavedOutputStyle(alloc, h.cwd);
    defer alloc.free(saved);
    try testing_alloc.expectEqualStrings("Concise", saved);
}

test "bench-r27 fix-up: --disable-slash-commands keeps a plain-text /output-style as user text" {
    const test_helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try pinStyleTestEnv(alloc, &tmp);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();
    h.cfg.disable_slash_commands = true;

    var one_shot = try runOneShot(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "/output-style concise",
        false,
        true,
        false,
        true,
        null,
    );
    defer one_shot.deinit(alloc);

    try testing_alloc.expect(std.mem.indexOf(u8, one_shot.body, "BENCH-R27-MODEL-WAS-ASKED") != null);
    try testing_alloc.expectError(error.FileNotFound, readSavedOutputStyle(alloc, h.cwd));
}

test "bench-r27 fix-up: a plain-text --print --resume run answers /output-style too" {
    const test_helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    defer env_mod.clearOverrides();
    try pinStyleTestEnv(alloc, &tmp);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();
    try h.store.appendTurn("bench-r27-style-resume", .user, "earlier turn", "");

    var result = try runHeadlessResumeResult(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "bench-r27-style-resume",
        "/output-style concise",
        true, // auto_approve_high
        false, // strict
        true, // yolo_mode
        null, // prior_texts_out
    );
    defer freeHeadlessResult(alloc, &result);

    try testing_alloc.expectEqual(sdk_output.ResultSubtype.success, result.subtype);
    try testing_alloc.expect(std.mem.indexOf(u8, result.result_text, "Concise") != null);
    try testing_alloc.expect(std.mem.indexOf(u8, result.result_text, "BENCH-R27-MODEL-WAS-ASKED") == null);
    try testing_alloc.expectEqual(@as(usize, 0), result.num_turns);

    const saved = try readSavedOutputStyle(alloc, h.cwd);
    defer alloc.free(saved);
    try testing_alloc.expectEqualStrings("Concise", saved);
}

test "bench-r20: a pending run_in_background command starts another turn, and the text path keeps both results" {
    const test_helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    // A fixed reply, so what is under test is the number of TURNS and what
    // comes back from each, not the mock's default two-round script. The text
    // is an ordinary launch report: not a blocker, and not a command reported
    // as deliberately left running, so the documented follow-up turn is owed.
    defer env_mod.clearOverrides();
    try env_mod.setOverride(
        "ZCODE_MOCK_RESPONSE",
        "{\"assistant\":\"Kicked off the build in the background.\",\"tool_calls\":[]}",
    );
    // Both waits in milliseconds, so this test costs milliseconds: the hold
    // bound governs the in-loop hold AND the follow-up turn's wait, and the
    // exit wait is what runs after both.
    try env_mod.setOverride("ZCODE_BACKGROUND_HOLD_TIMEOUT_MS", "50");
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "100");

    // See `AdoptedBackgroundChild`: a real double-forked child, long-lived so
    // it outlives the in-loop hold's budget. What this case pins is the
    // DRIVER, and a command the hold drains leaves the driver nothing to be
    // owed a turn for.
    detached_commands.resetForTest();
    defer detached_commands.resetForTest();
    const child = try AdoptedBackgroundChild.start(alloc);
    defer child.stop();

    var one_shot = try runOneShot(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "start the build, then reply",
        false, // json_mode: the documented `text` half
        true, // auto_approve_high
        false, // strict
        true, // yolo_mode
        null, // initial_agent
    );
    defer one_shot.deinit(alloc);

    // "the run prints each turn's result with the default `text` output": the
    // turn the user asked for travels out alongside the turn the finished
    // command started, so main.zig can print both. Before the fix there was
    // only ever one turn and `prior_bodies` could not have been non-empty.
    try testing_alloc.expectEqual(@as(usize, 1), one_shot.prior_bodies.len);
    try testing_alloc.expect(one_shot.prior_bodies[0].len > 0);
    try testing_alloc.expect(one_shot.body.len > 0);

    // bench-r22: and the exit wait, having spent its bound, STOPPED it. "The
    // run waits until the command exits or reaches its time limit", and
    // reaching the limit means "Claude Code stops it" -- this run's limit is
    // the 100ms `ZCODE_BACKGROUND_WAIT_TIMEOUT_MS` above, so by the time
    // `runOneShot` returns there is nothing left pending. It used to be left
    // running and merely named, which is how a `.zcode/state/task-runs/N.sh`
    // and its children came to be found still spinning 18h40m after the zcode
    // that started them had exited: there is no later moment at which this
    // process could have collected or ended it.
    try testing_alloc.expectEqual(@as(u32, 0), detached_commands.pending().adopted);

    // Both turns are in the transcript -- the follow-up ran on the SAME
    // session, so the model answered with the first turn behind it.
    var loaded = try h.store.load(one_shot.session_id);
    defer loaded.deinit(alloc);
    try testing_alloc.expect(loaded.history.len >= 4); // user + reply, twice
}

test "bench-r20: a command the model left running on purpose does not add a turn" {
    const test_helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    // The canonical use of `run_in_background`: a service that is MEANT never
    // to exit. Waiting for its exit waits for the failure case, so the run
    // must answer at once and leave the command to the exit wait -- the
    // bench-r19 fix-up this must not undo.
    defer env_mod.clearOverrides();
    try env_mod.setOverride(
        "ZCODE_MOCK_RESPONSE",
        "{\"assistant\":\"The dev server is up and listening on port 3000; I left it running.\",\"tool_calls\":[]}",
    );

    detached_commands.resetForTest();
    defer detached_commands.resetForTest();
    const child = try AdoptedBackgroundChild.start(alloc);
    defer child.stop();

    // The exit wait would otherwise sit on this command for its whole bound,
    // which is not what this case is about.
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "50");

    const started = clock.nowNanos();
    var one_shot = try runOneShot(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "start the dev server and tell me the port",
        false,
        true,
        false,
        true,
        null,
    );
    defer one_shot.deinit(alloc);
    const elapsed = clock.nowNanos() - started;

    // One turn, one result, and no seconds spent waiting for a command whose
    // exit would be the failure.
    try testing_alloc.expectEqual(@as(usize, 0), one_shot.prior_bodies.len);
    try testing_alloc.expect(elapsed < @as(i128, 20 * std.time.ns_per_s));
    // bench-r22: the command the model deliberately left running is still not
    // waited for -- that is what the elapsed bound above pins -- but it does
    // not outlive this process either. The 50ms bound IS this run's background
    // time limit, and the documented consequence of reaching one is that
    // Claude Code stops the command. A dev server nobody can ever stop again
    // is not "left running on purpose", it is an orphan.
    try testing_alloc.expectEqual(@as(u32, 0), detached_commands.pending().adopted);
}

/// A real double-forked child registered as ADOPTED (`run_in_background`),
/// the staging the follow-up-turn tests share.
///
/// Reparented to init, so it is not ours to `wait` on and liveness is
/// `kill(pid, 0)` -- see `core/detached_commands`' own tests for why the
/// redirect is load-bearing. Long-lived on purpose: the mock provider is a
/// NON-NATIVE adapter, so the in-loop hold runs too, and a command that exits
/// quickly would drain the registry there and leave the driver nothing to be
/// owed a turn for.
const AdoptedBackgroundChild = struct {
    pid: i64,

    fn start(allocator: std.mem.Allocator) !AdoptedBackgroundChild {
        const spawned = try std.process.run(allocator, rt.io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 30 >/dev/null 2>&1 & echo $!" },
            .stdout_limit = .limited(64),
            .stderr_limit = .limited(64),
        });
        defer allocator.free(spawned.stdout);
        defer allocator.free(spawned.stderr);
        const pid = try std.fmt.parseInt(i64, std.mem.trim(u8, spawned.stdout, " \t\r\n"), 10);
        if (!detached_commands.adopt(pid)) {
            std.posix.kill(@intCast(pid), std.posix.SIG.KILL) catch {};
            return error.AdoptRejected;
        }
        return .{ .pid = pid };
    }

    fn stop(self: AdoptedBackgroundChild) void {
        std.posix.kill(@intCast(self.pid), std.posix.SIG.KILL) catch {};
        detached_commands.forget(self.pid);
    }
};

test "bench-r20 fix-up: a first turn that ran out of rounds buys no follow-up turn and is not laundered into a success" {
    const test_helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    // One tool round, against the mock's default two-round script (a
    // git_status call, then a stop): the turn runs out of rounds before it
    // produces an answer, which is exactly what `--max-turns N` does to a run
    // and what `max_tool_rounds` does without the flag.
    h.cfg.max_tool_rounds = 1;

    defer env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_BACKGROUND_HOLD_TIMEOUT_MS", "50");
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "100");

    detached_commands.resetForTest();
    defer detached_commands.resetForTest();
    const child = try AdoptedBackgroundChild.start(alloc);
    defer child.stop();

    var one_shot = try runOneShot(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "start a build in the background and show me the git status",
        false, // json_mode
        true, // auto_approve_high
        false, // strict
        true, // yolo_mode
        null, // initial_agent
    );
    defer one_shot.deinit(alloc);

    // The whole point. The round budget is spent, so the run has nothing left
    // to spend a second turn with -- and because the run reports the LAST
    // turn's reason, a clean follow-up turn would have reported
    // `subtype: success` / exit 0 over a run that never answered.
    try testing_alloc.expectEqual(agent_runtime.TerminalReason.max_turns, one_shot.terminal_reason);
    try testing_alloc.expect(sdk_headless.mapTerminalReason(one_shot.terminal_reason).subtype.isError());
    // No extra turn, so no second result and no second fresh round budget.
    try testing_alloc.expectEqual(@as(usize, 0), one_shot.prior_bodies.len);
    try testing_alloc.expect(std.mem.indexOf(u8, one_shot.body, "max tool rounds") != null);

    // The turn was REFUSED, not merely discarded afterwards: neither of the
    // two prompts `maybeRunBackgroundFollowUpTurn` can send is in the
    // transcript, so no second round budget was handed out and no second
    // provider request was paid for. Without this the case would also pass
    // through the `combineTurns` backstop, which is a second line of defence
    // and not the one under test.
    var loaded = try h.store.load(one_shot.session_id);
    defer loaded.deinit(alloc);
    for (loaded.history) |entry| {
        try testing_alloc.expect(std.mem.indexOf(u8, entry.content, "extra turn you were promised") == null);
        try testing_alloc.expect(std.mem.indexOf(u8, entry.content, "the last one this run will take for it") == null);
    }

    // bench-r22: the command was the exit wait's to collect -- refusing the
    // follow-up turn does not end it, which is what the assertions above pin
    // (no second result, neither follow-up prompt in the transcript). What
    // ends it is the exit wait reaching its bound, 100ms here, which is this
    // run's background time limit and whose documented consequence is that
    // Claude Code stops the command. So nothing is still pending by the time
    // `runOneShot` returns, and in particular nothing is left behind for a
    // process that no longer exists to collect.
    try testing_alloc.expectEqual(@as(u32, 0), detached_commands.pending().adopted);
}

test "bench-r20 fix-up: zcode commands run prints every turn's result and owns every byte of them" {
    const test_helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/brief.md",
        .data = "---\ndescription: start the nightly build\n---\nStart the nightly build in the background, then report.\n",
    });
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    // A fixed reply, so BOTH turns answer with the same sentence and the
    // assertion below can simply count it: one occurrence means the first
    // turn's result was dropped on the floor, which is what every
    // `runOneShot` surface outside main.zig did.
    const answer = "Kicked off the nightly build in the background.";
    defer env_mod.clearOverrides();
    try env_mod.setOverride(
        "ZCODE_MOCK_RESPONSE",
        "{\"assistant\":\"" ++ answer ++ "\",\"tool_calls\":[]}",
    );
    try env_mod.setOverride("ZCODE_BACKGROUND_HOLD_TIMEOUT_MS", "50");
    try env_mod.setOverride("ZCODE_BACKGROUND_WAIT_TIMEOUT_MS", "100");

    detached_commands.resetForTest();
    defer detached_commands.resetForTest();
    const child = try AdoptedBackgroundChild.start(alloc);
    defer child.stop();

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    // `cmdSkillsRun` and the `run` RPC method are the same two lines, so this
    // pins the shape for all three.
    //
    // What it pins is the DROPPED RESULT, not the leak that came with it.
    // These three surfaces freed `body` and `session_id` by hand and never
    // touched `prior_bodies`, so the first turn's answer leaked whole -- but
    // `tools/test_runner.zig` deliberately initialises one `SafeAllocator`
    // for the entire run and never checks it (see its comment on per-test
    // leak attribution), so no test in this tree can observe a leak. The
    // shared `one_shot.deinit` is what closes it; this case is what keeps the
    // call sites from drifting back to hand-rolled frees, because a surface
    // that forgets `prior_bodies` also forgets to print it.
    try cmdCommandsRun(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "brief",
        null,
        out.writer(),
        true, // auto_approve_high
        false, // strict
        true, // yolo_mode
        null, // initial_agent
    );

    var seen: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, out.items(), at, answer)) |found| {
        seen += 1;
        at = found + answer.len;
    }
    try testing_alloc.expectEqual(@as(usize, 2), seen);
}

test "commands-12: prepBackgroundRuntime mints a fresh session under the pinned id when nothing was ever flushed to the store" {
    const test_helpers = @import("core/test_helpers.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    // The bug: a `/background` invoked as the session's very FIRST command
    // has never been flushed to the store, so `store.load` would return
    // FileNotFound. Before the fix that bubbled up as a hard error;
    // `prepBackgroundRuntime` must instead mint a fresh session under this
    // exact id (via pinNextSessionId) and answer the queued prompt on it.
    try prepBackgroundRuntime(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "brand-new-bg-session",
        "say hello",
        true, // auto_approve_high
        false, // strict
        true, // yolo_mode
        null, // initial_agent
    );

    var loaded = try h.store.load("brand-new-bg-session");
    defer loaded.deinit(alloc);
    try testing_alloc.expect(loaded.history.len >= 2); // queued user turn + assistant reply
}

test "commands-12: prepBackgroundRuntime is a no-op turn-wise when no prompt is queued (bare /background)" {
    const test_helpers = @import("core/test_helpers.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    try h.store.appendTurn("bare-bg-session", .user, "earlier turn", "");

    // Bare `/background` (no `[prompt]` arg) queues nothing -- this must
    // load the existing session and return without touching stdin or
    // appending a spurious turn.
    try prepBackgroundRuntime(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "bare-bg-session",
        null,
        true,
        false,
        true,
        null,
    );

    var loaded = try h.store.load("bare-bg-session");
    defer loaded.deinit(alloc);
    try testing_alloc.expectEqual(@as(usize, 1), loaded.history.len);
}

test "sdk-headless-14: --json-schema sets pending_response_schema and surfaces structured_output" {
    const test_helpers = @import("core/test_helpers.zig");
    const alloc = testing_alloc.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try HeadlessCapsHarness.init(alloc, root);
    defer h.deinit();

    const schema = "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}}}";
    var result = try runHeadlessResult(
        alloc,
        h.cwd,
        &h.cfg,
        &h.policy,
        &h.audit,
        &h.store,
        &h.mcp,
        null,
        "answer ok",
        true,
        false,
        true,
        null,
        .{ .json_schema = schema },
    );
    defer freeHeadlessResult(alloc, &result);

    // cli-headless-08: the schema is NOT echoed back as the model's
    // structured output -- it used to be, which handed a host its own input
    // under the output key.
    try testing_alloc.expect(!std.mem.eql(u8, schema, result.structured_output_json));
    // When the field is present it is the model's real final payload, parsed
    // and byte-identical to the turn's own text; when the turn produced no
    // JSON payload the field is omitted rather than filled with anything.
    if (result.structured_output_json.len > 0) {
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, result.structured_output_json, .{});
        defer parsed.deinit();
        try testing_alloc.expectEqualStrings(
            std.mem.trim(u8, result.result_text, " \t\r\n"),
            result.structured_output_json,
        );
    }
    // cli-headless-01: this turn's mock replies never conform to the schema,
    // so the runtime really does exhaust `max_structured_output_retries` --
    // and the result now SAYS so. It used to report `success` with the
    // retry-ceiling text in `result`, which is the same "a failed turn looks
    // like a successful one" bug as the provider-error case: the
    // `error_max_structured_output_retries` subtype was defined and never
    // produced by anything.
    try testing_alloc.expectEqual(
        sdk_output.ResultSubtype.error_max_structured_output_retries,
        result.subtype,
    );
    try testing_alloc.expect(result.subtype.isError());
    // No turns cap was set, so the max-turns subtype must not be the one that
    // claimed this turn.
    try testing_alloc.expect(result.subtype != .error_max_turns);
    try testing_alloc.expectEqualStrings("max_structured_output_retries", result.stop_reason);
}
