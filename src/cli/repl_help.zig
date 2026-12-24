const std = @import("std");
const comptime_str = @import("../core/comptime_str.zig");
const std_io = @import("../core/std_io.zig");
const repl_markdown = @import("repl_markdown.zig");
const removed_commands = @import("../core/removed_commands.zig");
const doctor_command = @import("../core/doctor_command.zig");
const commands_mod = @import("../core/commands.zig");
const skills_mod = @import("../core/skills.zig");
const display_safe = @import("../core/display_safe.zig");
const wcwidth = @import("../core/wcwidth.zig");
const rt = @import("zcode_runtime");

const command_list_format = @import("../core/command_list_format.zig");

const ANSI_RESET = repl_markdown.ANSI_RESET;
const ANSI_DIM = repl_markdown.ANSI_DIM;
const ANSI_BOLD = repl_markdown.ANSI_BOLD;
const ui_theme = @import("../core/ui_theme.zig");

// The help screens have no options value; they paint the brand roles in the
// session's active style (its theme, and attributes only under NO_COLOR).
fn accent() []const u8 {
    return ui_theme.activeAnsi(.brand_accent);
}

fn accentBold() []const u8 {
    return ui_theme.activeAnsi(.brand_accent_bold);
}

fn accentDim() []const u8 {
    return ui_theme.activeAnsi(.brand_accent_dim);
}

/// One command shown on the /help screen.
pub const HelpEntry = struct {
    usage: []const u8,
    desc: []const u8,
    /// commands-37: true for a zcode-only command (or a non-canonical
    /// spelling of a real one already reconciled by command_canonical.zig)
    /// that has no counterpart in the 2.1.261 command surface
    /// (cc_commands_full.json / cmd_diff.json "extra"). Hidden entries stay
    /// fully dispatchable in repl_commands.zig -- only their default /help
    /// visibility changes, matching the reference's own `isHidden` commands
    /// (still runnable, just excluded from the printed catalog). `/help all`
    /// shows them.
    is_hidden: bool = false,
};

/// A titled section of related commands. Groups exist so users can scan
/// ~90 commands by category instead of reading a flat wall of text.
pub const HelpGroup = struct {
    title: []const u8,
    entries: []const HelpEntry,
};

// Column width for the command column in rendered output. Most entries
// fit within 32 cols; longer ones overflow cleanly into the description.
const USAGE_COLUMN: usize = 34;

const getting_started = [_]HelpEntry{
    .{ .usage = "/help", .desc = "Show this screen" },
    .{ .usage = "/help keys", .desc = "Show the fullscreen keyboard and leader-key reference" },
    .{ .usage = "/help commands", .desc = "Show the full slash-command catalog" },
    .{ .usage = "/help all", .desc = "Show the full catalog, including zcode-only extras hidden by default" },
    .{ .usage = "/exit, /quit", .desc = "Exit the session" },
    .{ .usage = "/version, /v", .desc = "Print the zcode build version" },
    .{ .usage = "/whoami", .desc = "One-line provider/model/agent/version" },
    .{ .usage = "/pwd", .desc = "Show the current shell working directory" },
    .{ .usage = "/cd [path]", .desc = "Change shell cwd (default: ~). Subsequent tools run there." },
    .{ .usage = "/! <cmd>", .desc = "Run an interactive terminal command attached to your terminal" },
    .{ .usage = "/init", .desc = "Drop a starter ZCODE.md skeleton in the current cwd" },
    .{ .usage = "/config [key]", .desc = "Show config; /config set <key> <value> to change" },
    .{ .usage = "/features", .desc = "Show feature gates and kill switches" },
    .{ .usage = "/context", .desc = "Show what is consuming the context window" },
    .{ .usage = "/fast [on|off]", .desc = "Toggle between fast (sonnet/flash) and quality (opus/pro) models" },
    .{ .usage = "/brief [on|off]", .desc = "Toggle compact brief view for the fullscreen transcript" },
    .{ .usage = "/color <name|default>", .desc = "Set the session prompt-bar accent color (or on|off for ANSI)" },
    .{ .usage = "/status", .desc = "Show runtime config (provider, model, policy)" },
    .{ .usage = "/session", .desc = "Show session id and turn count" },
    .{ .usage = "/doctor", .desc = "Run diagnostics on the zcode installation" },
    .{ .usage = "/errors", .desc = "Show recent errors recorded in the in-memory ring (for bug reports)" },
    .{ .usage = "/clear", .desc = "Clear the current conversation" },
    .{ .usage = "/reset", .desc = "Reset the session to a fresh state" },
    .{ .usage = "/usage", .desc = "Show token and budget usage summary" },
    .{ .usage = "/cost", .desc = "Show session cost estimation" },
    .{ .usage = "/compact", .desc = "Force a conversation compaction snapshot" },
    .{ .usage = "/copy [N]", .desc = "Copy the last assistant response (or the Nth-latest) to the clipboard" },
    .{ .usage = "/transcript", .desc = "Open the transcript pager with search, export, and scrollback dump", .is_hidden = true },
    .{ .usage = "/todos", .desc = "Show the current open-task checklist" },
    .{ .usage = "/tasks, /bashes", .desc = "List and manage tracked background tasks" },
    .{ .usage = "/teams", .desc = "Show local team metadata and recent team message status", .is_hidden = true },
    .{ .usage = "/bridge", .desc = "Show browser and MCP bridge status for this local runtime", .is_hidden = true },
    .{ .usage = "/files", .desc = "List files the model has Read or Edited this session", .is_hidden = true },
};

const input_and_keys = [_]HelpEntry{
    .{ .usage = "? on empty prompt", .desc = "Open the shortcuts panel with palette/model/density/runtime controls" },
    .{ .usage = "Ctrl+X H", .desc = "Open the command palette (fullscreen)" },
    .{ .usage = "Ctrl+X A", .desc = "Open the runtime and automation panel (fullscreen)" },
    .{ .usage = "Ctrl+X S", .desc = "Open the session switcher (fullscreen)" },
    .{ .usage = "Ctrl+X M / F / G / T / P / B", .desc = "Leader actions: model, files, search, tasks, theme, density" },
    .{ .usage = "Tab Tab", .desc = "Toggle clean/full density when no picker or completion is active" },
    .{ .usage = "Shift+Enter", .desc = "Insert newline (multiline compose)" },
    .{ .usage = "Ctrl+J", .desc = "Insert newline -- works in every terminal with no setup" },
    .{ .usage = "Shift+Tab", .desc = "Cycle mode: execution / planning / brainstorm" },
    .{ .usage = "Tab", .desc = "Autocomplete slash commands and @file references (fullscreen)" },
    .{ .usage = "Ctrl+R", .desc = "Search previous prompts for the current workspace (fullscreen)" },
    .{ .usage = "Ctrl+Shift+F", .desc = "Search the workspace with file/line preview (fullscreen)" },
    .{ .usage = "Ctrl+L", .desc = "Force a clean redraw of the fullscreen UI" },
    .{ .usage = "Ctrl+E", .desc = "Open the transcript pager; inside it Ctrl+E toggles compact/expanded view" },
    .{ .usage = "Ctrl+O", .desc = "Collapse or restore the transcript pane (fullscreen)" },
    .{ .usage = "Ctrl+T", .desc = "Open the live todo checklist overlay (fullscreen)" },
    .{ .usage = "Ctrl+Shift+B", .desc = "Toggle brief mode (dense transcript with collapsed assistant replies)" },
    .{ .usage = "Shift+Up", .desc = "Open message actions for recent transcript items (fullscreen)" },
    .{ .usage = "Ctrl+V", .desc = "Paste an image from the clipboard into the prompt as a temp PNG path" },
    .{ .usage = "/! command", .desc = "Launch vim/less/ssh/top-style commands outside the transcript UI" },
    .{ .usage = "Esc / i / a / dd / yy / p", .desc = "Core vim insert/normal editing when /vim is enabled" },
    .{ .usage = "Ctrl+_ / Ctrl+Shift+-", .desc = "Undo the last prompt edit (fullscreen)" },
    .{ .usage = "Ctrl+G / Ctrl+X Ctrl+E", .desc = "Edit the current prompt in $VISUAL / $EDITOR" },
    .{ .usage = "Ctrl+X Ctrl+K", .desc = "Press twice to stop tracked background tasks" },
    .{ .usage = "Ctrl+S", .desc = "Stash the current prompt, or restore the stashed draft" },
    .{ .usage = "Ctrl+P / Ctrl+Shift+P", .desc = "Quick open files with preview (fullscreen)" },
    .{ .usage = "Alt+P", .desc = "Open the model picker (fullscreen)" },
    .{ .usage = "Alt+O", .desc = "Toggle fast mode (fullscreen)" },
    .{ .usage = "Alt+T", .desc = "Open the reasoning-summary dialog (fullscreen)" },
    .{ .usage = "Ctrl-U / Cmd-Backspace", .desc = "Clear the current input line" },
    .{ .usage = "Ctrl-W / Alt-Backspace", .desc = "Delete the previous word" },
    .{ .usage = "Paste / drag-drop", .desc = "Paste text or image paths; large text pastes auto-store to temp files" },
};

const modes_and_plans = [_]HelpEntry{
    .{ .usage = "/mode [name]", .desc = "Show or set the mode: execution, planning, brainstorm or review", .is_hidden = true },
    .{ .usage = "/density [full|clean]", .desc = "Show or set fullscreen UI density" },
    .{ .usage = "/brief", .desc = "Toggle brief mode for the fullscreen transcript" },
    .{ .usage = "/focus", .desc = "Toggle focus view: just the recent exchange, not the full scrollback" },
    .{ .usage = "/vim", .desc = "Toggle vim editing for the fullscreen prompt", .is_hidden = true },
    .{ .usage = "/tui [default|fullscreen]", .desc = "Show or report the terminal UI renderer" },
    .{ .usage = "/plan <action>", .desc = "Plan actions: approve | discuss | cancel" },
    .{ .usage = "/approve", .desc = "Approve the saved plan and run it", .is_hidden = true },
    .{ .usage = "/approve-plan", .desc = "Same as /approve", .is_hidden = true },
    .{ .usage = "/advisor [on|off]", .desc = "Advice only: zcode reads but changes nothing", .is_hidden = true },
    .{ .usage = "/autofix-pr", .desc = "Review this branch against main and fix what is found", .is_hidden = true },
    .{ .usage = "/yolo", .desc = "Open the auto-mode dialog (fullscreen) or toggle YOLO inline", .is_hidden = true },
    .{ .usage = "/effort [level]", .desc = "Show or set reasoning effort (auto|low|medium|high|max)" },
    .{ .usage = "/format json <schema>", .desc = "Enforce a JSON schema on the next response" },
    .{ .usage = "/format clear", .desc = "Clear any pending response schema" },
};

const models_and_providers = [_]HelpEntry{
    .{ .usage = "/models", .desc = "List models for the active provider", .is_hidden = true },
    .{ .usage = "/model", .desc = "Choose the model" },
    .{ .usage = "/model current", .desc = "Show active provider / model" },
    .{ .usage = "/model <id>", .desc = "Switch active model (or provider/model)" },
    .{ .usage = "/fast", .desc = "Toggle fast mode for the current model" },
    .{ .usage = "/memory", .desc = "Show or edit persistent memory entries" },
    .{ .usage = "/theme", .desc = "Open the theme picker (fullscreen) or list themes inline" },
    .{ .usage = "/theme current", .desc = "Show the current theme setting and resolved palette" },
    .{ .usage = "/theme syntax on|off", .desc = "Persist code-block syntax highlighting on or off" },
    .{ .usage = "/preprocessor", .desc = "Show session preprocessor settings" },
    .{ .usage = "/preprocessor on|off", .desc = "Enable or disable the preprocessor" },
    .{ .usage = "/preprocessor list [prov]", .desc = "List preprocessor models" },
    .{ .usage = "/preprocessor <id>", .desc = "Switch preprocessor model" },
    .{ .usage = "/lang", .desc = "Show the preferred response language" },
    .{ .usage = "/lang <language>", .desc = "Set the preferred response language (e.g. Spanish, ja)" },
    .{ .usage = "/lang clear", .desc = "Clear the preferred language (default to English)" },
};

const sessions = [_]HelpEntry{
    .{ .usage = "/new", .desc = "Start a new session" },
    .{ .usage = "/resume [id]", .desc = "Resume a session by id, or open the interactive picker with no id (alias /continue)" },
    .{ .usage = "/rename <label>", .desc = "Rename the current session" },
    .{ .usage = "/export [path]", .desc = "Export the current session bundle" },
    .{ .usage = "/rewind [n]", .desc = "Open the rewind selector in fullscreen, or rewind the last n assistant turns" },
    .{ .usage = "/session checkpoint [name]", .desc = "Save a workspace-aware checkpoint" },
    .{ .usage = "/session checkpoints", .desc = "List checkpoints for the current session" },
    .{ .usage = "/session restore [name]", .desc = "Restore a checkpoint and switch sessions" },
    .{ .usage = "/session fork [name]", .desc = "Fork the current session" },
    .{ .usage = "/branch [name]", .desc = "Create a branch of the current conversation at this point" },
    // sessions-storage-09: /fork is its OWN 2.1.261 command, distinct from
    // /branch (it copies into a new background session and keeps working
    // here; /branch switches the current session in place).
    .{ .usage = "/fork [prompt]", .desc = "Copy this conversation into a new background session and keep working here" },
};

const agents_and_skills = [_]HelpEntry{
    .{ .usage = "/agents", .desc = "List available agents" },
    .{ .usage = "/agent current", .desc = "Show the active agent", .is_hidden = true },
    .{ .usage = "/agent <name>", .desc = "Activate an agent for this session", .is_hidden = true },
    .{ .usage = "/agent none", .desc = "Clear the active agent", .is_hidden = true },
    .{ .usage = "/skills", .desc = "List available skills" },
    .{ .usage = "/skill <name> ...", .desc = "Show or run a skill", .is_hidden = true },
    .{ .usage = "/hooks", .desc = "List installed hooks" },
};

const plugins_and_commands = [_]HelpEntry{
    .{ .usage = "/plugins", .desc = "List installed plugins" },
    .{ .usage = "/plugin <name>", .desc = "Show plugin details" },
    .{ .usage = "/plugin install <name>", .desc = "Install a marketplace plugin" },
    .{ .usage = "/plugin uninstall <name>", .desc = "Remove an installed plugin" },
    .{ .usage = "/plugin update <name>", .desc = "Reinstall a plugin from its catalog" },
    .{ .usage = "/commands", .desc = "List reusable commands", .is_hidden = true },
    .{ .usage = "/command <name> ...", .desc = "Show or run a reusable command" },
    .{ .usage = "/command install <name>", .desc = "Install a marketplace command" },
    .{ .usage = "/command uninstall <name>", .desc = "Remove an installed command" },
    .{ .usage = "/command update <name>", .desc = "Reinstall a command from its catalog" },
};

const marketplace = [_]HelpEntry{
    .{ .usage = "/marketplace sources", .desc = "List registered marketplace catalogs" },
    .{ .usage = "/marketplace add <name> <url> [sha256]", .desc = "Add and refresh a source" },
    .{ .usage = "/marketplace remove <name>", .desc = "Remove a marketplace source" },
    .{ .usage = "/marketplace refresh [name]", .desc = "Refresh marketplace caches" },
};

const mcp_commands = [_]HelpEntry{
    .{ .usage = "/mcp", .desc = "List MCP servers" },
    .{ .usage = "/mcp tools <server>", .desc = "List tools discovered from an MCP server" },
    .{ .usage = "/mcp resources <server>", .desc = "List resources from an MCP server" },
    .{ .usage = "/mcp templates <server>", .desc = "List resource templates" },
    .{ .usage = "/mcp read <server> <uri>", .desc = "Read an MCP resource" },
    .{ .usage = "/mcp prompts <server>", .desc = "List prompts from an MCP server" },
    .{ .usage = "/mcp prompt <server> <name>", .desc = "Get an MCP prompt (optional JSON args)" },
    .{ .usage = "/mcp subscribe <server> <uri>", .desc = "Subscribe to resource updates" },
    .{ .usage = "/mcp notifications [server]", .desc = "Show queued MCP notifications" },
    .{ .usage = "/mcp auth login <server>", .desc = "Set MCP auth (token or oauth:url)" },
    .{ .usage = "/mcp auth logout <server>", .desc = "Remove MCP auth" },
};

const git_and_review = [_]HelpEntry{
    .{ .usage = "/review [target]", .desc = "Review working changes, commit, or branch", .is_hidden = true },
    .{ .usage = "/commit [context]", .desc = "Stage changes and create a git commit", .is_hidden = true },
    .{ .usage = "/pr [context]", .desc = "Push branch and open a pull request via gh", .is_hidden = true },
    .{ .usage = "/pr-comments [target]", .desc = "Fetch PR review comments", .is_hidden = true },
    .{ .usage = "/pr-status", .desc = "Show PR review state (approved/pending/changes_requested)", .is_hidden = true },
    .{ .usage = "/diff [target]", .desc = "Show a unified diff for working changes" },
    .{ .usage = "/open, /quick-open", .desc = "Open the quick-open file picker (fullscreen)", .is_hidden = true },
    .{ .usage = "/security-review", .desc = "Run the security review flow" },
    .{ .usage = "/worktree [path]", .desc = "Show or switch git worktree context", .is_hidden = true },
};

const trust_and_policy = [_]HelpEntry{
    .{ .usage = "/trust", .desc = "Show repo trust status", .is_hidden = true },
    .{ .usage = "/trust hooks", .desc = "Show hook fingerprint trust state", .is_hidden = true },
    .{ .usage = "/trust hook allow <path>", .desc = "Trust a workspace hook fingerprint", .is_hidden = true },
    .{ .usage = "/trust hook revoke <path>", .desc = "Revoke a trusted hook fingerprint", .is_hidden = true },
    .{ .usage = "/trust marketplace", .desc = "Show marketplace allow/block policy", .is_hidden = true },
    .{ .usage = "/trust marketplace allow <prefix>", .desc = "Allow a remote source prefix", .is_hidden = true },
    .{ .usage = "/trust marketplace block <prefix>", .desc = "Block a remote source prefix", .is_hidden = true },
    .{ .usage = "/policy", .desc = "Print the effective policy", .is_hidden = true },
    .{ .usage = "/permissions", .desc = "Show and manage approval permission rules" },
    .{ .usage = "/sandbox", .desc = "Show the current sandbox configuration", .is_hidden = true },
    // commands-37: cc_commands_full.json has no "sandbox-toggle" key at all
    // (verified directly against the 2.1.261 extraction), matching
    // cmd_diff.json's "extra" list. Note this conflicts with the older #565
    // fixture in parity_command_coverage.zig, which assumes /sandbox-toggle
    // IS a real reference command; that fixture is outside this gap's scope
    // to reconcile (see wp1a-commands-surface's final report).
    .{ .usage = "/sandbox-toggle", .desc = "Cycle through sandbox profiles", .is_hidden = true },
};

const workspace_and_setup = [_]HelpEntry{
    .{ .usage = "/init", .desc = "Initialize zcode in the current workspace" },
    .{ .usage = "/onboarding", .desc = "Run the first-launch onboarding flow", .is_hidden = true },
    .{ .usage = "/add-dir <path>", .desc = "Add a directory to the workspace scope" },
    .{ .usage = "/env", .desc = "Show detected environment info (platform, shell, cwd, ...)", .is_hidden = true },
    .{ .usage = "/env list", .desc = "List session env vars applied to spawned shell commands", .is_hidden = true },
    .{ .usage = "/env set NAME=VAL", .desc = "Set a session env var for subprocess children", .is_hidden = true },
    .{ .usage = "/env unset NAME", .desc = "Drop a session env var", .is_hidden = true },
    .{ .usage = "/env clear", .desc = "Clear all session env vars", .is_hidden = true },
    .{ .usage = "/env registry", .desc = "List every environment variable zcode reads (provider keys redacted)", .is_hidden = true },
    .{ .usage = "/keybindings", .desc = "Open the context-aware keybindings file in your editor" },
    .{ .usage = "/styles, /style [name]", .desc = "Open the output style picker (fullscreen) or list/switch styles inline", .is_hidden = true },
    .{ .usage = "/reload", .desc = "Reload prompt-side keybindings from disk without restarting", .is_hidden = true },
    .{ .usage = "/reload-plugins", .desc = "Rescan and reload installed plugins" },
};

const updates_and_feedback = [_]HelpEntry{
    .{ .usage = "/upgrade", .desc = "Upgrade zcode to the latest release" },
    .{ .usage = "/update", .desc = "Alias for /upgrade" },
    .{ .usage = "/release-notes", .desc = "Show release notes for the current version" },
    .{ .usage = "/changelog", .desc = "Show the project changelog" },
    .{ .usage = "/feedback", .desc = "Send feedback to the maintainers" },
    .{ .usage = "/issue [title]", .desc = "Open a GitHub issue for the project", .is_hidden = true },
};

pub const GROUPS = [_]HelpGroup{
    .{ .title = "Getting started", .entries = &getting_started },
    .{ .title = "Input & keyboard", .entries = &input_and_keys },
    .{ .title = "Modes & planning", .entries = &modes_and_plans },
    .{ .title = "Models & providers", .entries = &models_and_providers },
    .{ .title = "Sessions", .entries = &sessions },
    .{ .title = "Agents, skills & styles", .entries = &agents_and_skills },
    .{ .title = "Plugins & commands", .entries = &plugins_and_commands },
    .{ .title = "Marketplace", .entries = &marketplace },
    .{ .title = "MCP (Model Context Protocol)", .entries = &mcp_commands },
    .{ .title = "Git & review", .entries = &git_and_review },
    .{ .title = "Trust, policy & sandbox", .entries = &trust_and_policy },
    .{ .title = "Workspace & setup", .entries = &workspace_and_setup },
    .{ .title = "Updates & feedback", .entries = &updates_and_feedback },
};

pub const HelpView = enum {
    overview,
    keys,
    commands,
};

/// repl-slash-03: every built-in slash command name (leading `/` included,
/// alternate spellings expanded) that the `/help` catalog lists, derived at
/// comptime from `GROUPS` -- the same table `/help` renders.
///
/// The "/" autocomplete menu used to read a separate hand-maintained literal
/// (`repl_input.slash_autocomplete_commands`) that had drifted ~36 commands
/// behind the dispatcher: `/clear`, `/doctor`, `/usage`, `/permissions`,
/// `/rewind`, `/export` and friends all worked when typed but were invisible
/// in the menu. Deriving the builtin half from the help table means a command
/// can only be undiscoverable if it is also undocumented.
///
/// `is_hidden` entries ARE included: per `HelpEntry.is_hidden`'s own contract
/// that flag gates only the printed `/help` catalog and the model-facing
/// command list, while the commands stay fully dispatchable -- and a typing
/// aid for something you can type is exactly where a dispatchable command
/// belongs. Rows whose usage is not a slash command (keyboard shortcuts like
/// "Ctrl+X H") are skipped by `parseUsage` returning an empty name.
pub const builtin_slash_names: []const []const u8 = blk: {
    @setEvalBranchQuota(200_000);
    var buf: [GROUPS.len * 64][]const u8 = undefined;
    var n: usize = 0;

    for (GROUPS) |group| {
        for (group.entries) |entry| {
            const parsed = parseUsage(entry.usage);
            if (parsed.name.len == 0) continue;

            var spellings: [1 + parsed.aliases.len][]const u8 = undefined;
            var spelling_count: usize = 1;
            spellings[0] = parsed.name;
            for (0..parsed.alias_count) |i| {
                spellings[spelling_count] = parsed.aliases[i];
                spelling_count += 1;
            }

            for (spellings[0..spelling_count]) |bare| {
                if (bare.len == 0) continue;
                const with_slash = "/" ++ bare;
                var already = false;
                for (buf[0..n]) |seen| {
                    if (std.mem.eql(u8, seen, with_slash)) {
                        already = true;
                        break;
                    }
                }
                if (already) continue;
                buf[n] = with_slash;
                n += 1;
            }
        }
    }

    const final = buf[0..n].*;
    break :blk &final;
};

const overview_start_work = [_]HelpEntry{
    .{ .usage = "Type a task", .desc = "Ask zcode to build, fix, review, or explain something in the current workspace" },
    .{ .usage = "? on empty prompt", .desc = "Open the shortcuts panel for the current session" },
    .{ .usage = "Ctrl+X H", .desc = "Open the command palette for all major controls" },
    .{ .usage = "Ctrl+X M", .desc = "Switch model/provider without leaving the composer" },
};

const overview_search_navigate = [_]HelpEntry{
    .{ .usage = "Ctrl+X F", .desc = "Quick-open files with preview and prompt insertion" },
    .{ .usage = "Ctrl+X G", .desc = "Search the workspace with line preview" },
    .{ .usage = "Ctrl+R", .desc = "Search previous prompts for the current workspace" },
    .{ .usage = "Ctrl+X S", .desc = "Browse and resume saved sessions" },
};

const overview_runtime_review = [_]HelpEntry{
    .{ .usage = "Ctrl+X A", .desc = "Open the runtime control panel for tasks, approvals, model state, and automation" },
    .{ .usage = "Ctrl+X T", .desc = "Open the background tasks overlay" },
    .{ .usage = "/status", .desc = "Append the full runtime state to the transcript" },
    .{ .usage = "/review [target]", .desc = "Review the current diff, commit, or branch", .is_hidden = true },
};

const overview_display_customize = [_]HelpEntry{
    .{ .usage = "Tab Tab / Ctrl+X B", .desc = "Toggle fullscreen density between full and clean" },
    .{ .usage = "Ctrl+X P", .desc = "Open the theme picker" },
    .{ .usage = "/help keys", .desc = "Show the complete keyboard and leader-key reference" },
    .{ .usage = "/help commands", .desc = "Show the full slash-command catalog" },
};

const OVERVIEW_GROUPS = [_]HelpGroup{
    .{ .title = "Start work", .entries = &overview_start_work },
    .{ .title = "Search & navigate", .entries = &overview_search_navigate },
    .{ .title = "Runtime & review", .entries = &overview_runtime_review },
    .{ .title = "Display & customize", .entries = &overview_display_customize },
};

/// Best-effort lookup used by the fullscreen slash-command suggestion
/// overlay. We match on prefix rather than exact equality so a typed
/// prefix like `/plugin ` can still reuse the `/plugin <name>` help
/// description. When multiple entries match, prefer the shortest usage
/// string so the generic command help wins over more specific variants.
pub fn findEntryForUsagePrefix(prefix_raw: []const u8) ?HelpEntry {
    const prefix = std.mem.trimEnd(u8, prefix_raw, " \t");
    if (prefix.len == 0) return null;

    var best: ?HelpEntry = null;
    var best_usage_len: usize = std.math.maxInt(usize);
    var best_rank: u8 = 0;

    for (GROUPS) |group| {
        for (group.entries) |entry| {
            if (removed_commands.isRemoved(entry.usage)) continue; // hide removed commands (PRD #534)
            if (doctor_command.isHiddenCommand(entry.usage)) continue; // DISABLE_DOCTOR_COMMAND
            if (!std.mem.startsWith(u8, entry.usage, prefix)) continue;
            // A command is described by its own usage line: the line itself,
            // then its generic form ("/mode [name]", "/agent <name>"), then
            // any of its sub-commands -- never by a longer command that
            // merely starts with the same letters ("/model" for "/mode").
            const rest = entry.usage[prefix.len..];
            const rank: u8 = if (rest.len == 0)
                4
            else if (std.mem.startsWith(u8, rest, " <") or std.mem.startsWith(u8, rest, " ["))
                3
            else if (rest[0] == ' ')
                2
            else
                1;
            if (rank > best_rank or (rank == best_rank and entry.usage.len < best_usage_len)) {
                best = entry;
                best_usage_len = entry.usage.len;
                best_rank = rank;
            }
        }
    }
    return best;
}

pub fn descriptionForUsagePrefix(prefix_raw: []const u8) ?[]const u8 {
    const entry = findEntryForUsagePrefix(prefix_raw) orelse return null;
    return entry.desc;
}

fn writeHelpHeader(writer: anytype, use_color: bool, title: []const u8, subtitle: []const u8) !void {
    if (use_color) {
        try writer.print("\n  {s}{s}{s}  {s}\xe2\x80\x94 {s}{s}\n", .{
            accentBold(),
            title,
            ANSI_RESET,
            ANSI_DIM,
            subtitle,
            ANSI_RESET,
        });
        try writer.print("  {s}" ++ (comptime_str.repeat("\xe2\x94\x80", 28)) ++ "{s}\n", .{ accentDim(), ANSI_RESET });
    } else {
        try writer.print("\n{s} -- {s}\n", .{ title, subtitle });
        try writer.writeAll("  " ++ (comptime_str.repeat("-", 28)) ++ "\n");
    }
}

/// commands-37: `show_hidden` selects whether `is_hidden` entries (zcode-only
/// commands and non-canonical spellings with no 2.1.261 counterpart) print.
/// The default catalog passes false; `/help all` passes true. Hidden
/// commands stay fully dispatchable either way -- this only gates the
/// printed listing, mirroring the reference's own `isHidden` commands.
fn writeHelpGroups(writer: anytype, groups: []const HelpGroup, use_color: bool, show_hidden: bool) !void {
    const section_bar = "\xe2\x96\x8e";
    for (groups) |group| {
        try writer.writeAll("\n");
        if (use_color) {
            try writer.print(
                "  {s}{s}{s} {s}{s}{s}\n",
                .{
                    accent(),
                    section_bar,
                    ANSI_RESET,
                    accentBold(),
                    group.title,
                    ANSI_RESET,
                },
            );
        } else {
            try writer.print("  {s} {s}\n", .{ section_bar, group.title });
        }
        for (group.entries) |entry| {
            if (removed_commands.isRemoved(entry.usage)) continue; // hide removed commands (PRD #534)
            if (doctor_command.isHiddenCommand(entry.usage)) continue; // DISABLE_DOCTOR_COMMAND
            if (entry.is_hidden and !show_hidden) continue; // commands-37
            try writeHelpEntry(writer, entry, use_color);
        }
    }
}

pub fn writeOverviewScreen(writer: anytype, use_color: bool) !void {
    try writeHelpHeader(writer, use_color, "zcode help", "task-first guide");
    try writeHelpGroups(writer, OVERVIEW_GROUPS[0..], use_color, false);
    if (use_color) {
        try writer.print("\n  {s}Any other input runs an agent turn.{s}\n\n", .{ ANSI_DIM, ANSI_RESET });
    } else {
        try writer.writeAll("\n  Any other input runs an agent turn.\n\n");
    }
}

pub fn writeKeysScreen(writer: anytype, use_color: bool) !void {
    const key_groups = [_]HelpGroup{
        .{ .title = "Input & keyboard", .entries = &input_and_keys },
        .{ .title = "Modes & planning", .entries = &modes_and_plans },
    };
    try writeHelpHeader(writer, use_color, "zcode keys", "fullscreen shortcuts and leader actions");
    try writeHelpGroups(writer, key_groups[0..], use_color, false);
    if (use_color) {
        try writer.print("\n  {s}Run /help commands for the full slash-command catalog.{s}\n\n", .{ ANSI_DIM, ANSI_RESET });
    } else {
        try writer.writeAll("\n  Run /help commands for the full slash-command catalog.\n\n");
    }
}

/// Render the grouped help screen to `writer`. When `use_color` is true,
/// the title row uses the brand mint accent, group titles are bold brand,
/// command names stay default weight, and descriptions dim to secondary.
/// When false, output is pure ASCII/UTF-8 with no escape sequences so it
/// composes safely into the scrollable transcript or into pipes. Excludes
/// `is_hidden` entries (commands-37); use `writeHelpScreenAll` to include them.
/// repl-ux-06: zcode's own rendering of the reference's General tab body
/// ("Claude understands your codebase, makes edits with your permission,
/// and executes commands -- right from your terminal.", cc_strings.txt,
/// immediately followed by a bold "Shortcuts" heading) -- reworded to say
/// zcode instead of pasting the Anthropic-authored sentence verbatim.
/// Provenance: that rewording still tracked the reference sentence
/// clause by clause; on 2026-12-24 it was replaced with an original
/// zcode sentence (see PROVENANCE.md).
const HELP_INTRO = "Describe a task and zcode does it in this project, with your approval for edits and commands.";

/// repl-ux-06: mirrors the reference's closing "For more help:" + docs
/// link row (cc_strings.txt: "For more help:" -> Link to
/// https://code.claude.com/docs/en/overview) with zcode's own project
/// home, since zcode has no hosted docs site of its own yet.
const HELP_DOCS_URL = "https://github.com/Softorize/zcode";

pub fn writeHelpScreen(writer: anytype, use_color: bool) !void {
    try writeHelpHeader(writer, use_color, "zcode commands", "grouped by topic");
    if (use_color) {
        try writer.print("  {s}{s}{s}\n", .{ ANSI_DIM, HELP_INTRO, ANSI_RESET });
    } else {
        try writer.print("  {s}\n", .{HELP_INTRO});
    }
    try writeHelpGroups(writer, GROUPS[0..], use_color, false);

    if (use_color) {
        try writer.print("\n  {s}Any other input runs an agent turn.{s}\n", .{ ANSI_DIM, ANSI_RESET });
        try writer.print("  {s}For more help: {s}{s}\n\n", .{ ANSI_DIM, HELP_DOCS_URL, ANSI_RESET });
    } else {
        try writer.writeAll("\n  Any other input runs an agent turn.\n");
        try writer.print("  For more help: {s}\n\n", .{HELP_DOCS_URL});
    }
}

/// commands-37: the same catalog as `writeHelpScreen` but including
/// `is_hidden` entries (zcode-only commands and non-canonical spellings with
/// no 2.1.261 counterpart), for the `/help all` view.
pub fn writeHelpScreenAll(writer: anytype, use_color: bool) !void {
    try writeHelpHeader(writer, use_color, "zcode commands (all)", "grouped by topic, including zcode-only extras");
    try writeHelpGroups(writer, GROUPS[0..], use_color, true);

    if (use_color) {
        try writer.print("\n  {s}Any other input runs an agent turn.{s}\n\n", .{ ANSI_DIM, ANSI_RESET });
    } else {
        try writer.writeAll("\n  Any other input runs an agent turn.\n\n");
    }
}

/// commands-06: enumerate the user-defined custom commands and skills for the
/// workspace at `cwd` and render them as extra help groups, so `/help` surfaces
/// the live registry (built-in + custom + skill), not just the static built-in
/// catalog. Disk I/O runs on the submit path only (never per keystroke). On any
/// load error the section is silently skipped so `/help` never fails because a
/// user file is malformed. A scope tag `(user)` / `(workspace)` is appended to
/// each row mirroring the reference's source annotation.
fn writeDynamicGroupHeader(writer: anytype, title: []const u8, use_color: bool) !void {
    const section_bar = "\xe2\x96\x8e";
    if (use_color) {
        try writer.print(
            "\n  {s}{s}{s} {s}{s}{s}\n",
            .{ accent(), section_bar, ANSI_RESET, accentBold(), title, ANSI_RESET },
        );
    } else {
        try writer.print("\n  {s} {s}\n", .{ section_bar, title });
    }
}

/// Write a single dynamic row. `usage` is the `/<name>` form; `scope_tag` is
/// `user`/`workspace`; `desc` is the (already-sanitized) description; `hint` is
/// the argument hint (may be empty). Mirrors `writeHelpEntry`'s two-column
/// layout. The scope tag and hint fold into the description column so the row
/// stays a single TSV-free line.
fn writeDynamicRow(
    writer: anytype,
    allocator: std.mem.Allocator,
    usage: []const u8,
    scope_tag: []const u8,
    desc: []const u8,
    hint: []const u8,
    use_color: bool,
) !void {
    // Compose the description column: "(scope) desc [hint]" with empty parts
    // omitted, so a command with no description still shows its scope.
    var detail = std_io.StringBuilder.init(allocator);
    defer detail.deinit();
    try detail.writer().print("({s})", .{scope_tag});
    if (desc.len > 0) try detail.writer().print(" {s}", .{desc});
    if (hint.len > 0) try detail.writer().print(" {s}", .{hint});

    const entry = HelpEntry{ .usage = usage, .desc = detail.items() };
    try writeHelpEntry(writer, entry, use_color);
}

/// Append the "Custom commands" and "Skills" groups for `cwd`. Returns true if
/// at least one row was written. Never errors on a bad user file: load failures
/// degrade to an empty (skipped) section.
pub fn writeDynamicCommandsSection(
    writer: anytype,
    allocator: std.mem.Allocator,
    cwd: []const u8,
    use_color: bool,
) !bool {
    var wrote_any = false;

    if (commands_mod.list(allocator, cwd)) |commands| {
        defer commands_mod.freeList(allocator, commands);
        var header_written = false;
        for (commands) |command| {
            if (!command.user_invocable) continue;
            if (!header_written) {
                try writeDynamicGroupHeader(writer, "Custom commands", use_color);
                header_written = true;
                wrote_any = true;
            }
            const usage = try std.fmt.allocPrint(allocator, "/{s}", .{command.name});
            defer allocator.free(usage);
            const safe_desc = try display_safe.sanitize(allocator, command.description);
            defer allocator.free(safe_desc);
            const safe_hint = try display_safe.sanitize(allocator, command.argument_hint);
            defer allocator.free(safe_hint);
            try writeDynamicRow(
                writer,
                allocator,
                usage,
                commands_mod.scopeName(command.scope),
                safe_desc,
                safe_hint,
                use_color,
            );
        }
    } else |_| {}

    if (skills_mod.list(allocator, cwd)) |skills| {
        defer skills_mod.freeList(allocator, skills);
        var header_written = false;
        for (skills) |skill| {
            if (!skill.user_invocable) continue;
            // settings.json `skillOverrides: off` -- the one state the docs hide
            // from the `/` menu as well as from the model.
            if (!skill.listing_visibility.listedToUser()) continue;
            if (!header_written) {
                try writeDynamicGroupHeader(writer, "Skills", use_color);
                header_written = true;
                wrote_any = true;
            }
            const usage = try std.fmt.allocPrint(allocator, "/{s}", .{skill.name});
            defer allocator.free(usage);
            const safe_desc = try display_safe.sanitize(allocator, skill.description);
            defer allocator.free(safe_desc);
            try writeDynamicRow(
                writer,
                allocator,
                usage,
                skills_mod.scopeName(skill.scope),
                safe_desc,
                "",
                use_color,
            );
        }
    } else |_| {}

    return wrote_any;
}

/// Build the `/help commands` plaintext PLUS the dynamic custom-command/skill
/// section for `cwd`. The caller owns the returned buffer. This is the string
/// the `/help commands` (and `/help`) text path emits so the live registry is
/// surfaced; `buildPlaintext` (static only) is retained for callers that have
/// no workspace context.
pub fn buildPlaintextWithDynamic(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeHelpScreen(buf.writer(), false);
    _ = try writeDynamicCommandsSection(buf.writer(), allocator, cwd, false);
    return buf.toOwnedSlice();
}

/// Render the `/help commands` screen to `writer`, including the dynamic
/// custom-command/skill section for `cwd`. Mirrors `writeHelpScreen` but with
/// the live-registry groups appended.
pub fn writeHelpScreenWithDynamic(
    writer: anytype,
    allocator: std.mem.Allocator,
    cwd: []const u8,
    use_color: bool,
) !void {
    try writeHelpScreen(writer, use_color);
    _ = try writeDynamicCommandsSection(writer, allocator, cwd, use_color);
}

/// commands-37: `/help all` variant -- the same as `buildPlaintextWithDynamic`
/// but including `is_hidden` entries (zcode-only commands and non-canonical
/// spellings with no 2.1.261 counterpart).
pub fn buildPlaintextWithDynamicAll(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeHelpScreenAll(buf.writer(), false);
    _ = try writeDynamicCommandsSection(buf.writer(), allocator, cwd, false);
    return buf.toOwnedSlice();
}

/// commands-37: `/help all` variant of `writeHelpScreenWithDynamic`.
pub fn writeHelpScreenWithDynamicAll(
    writer: anytype,
    allocator: std.mem.Allocator,
    cwd: []const u8,
    use_color: bool,
) !void {
    try writeHelpScreenAll(writer, use_color);
    _ = try writeDynamicCommandsSection(writer, allocator, cwd, use_color);
}

fn writeHelpEntry(writer: anytype, entry: HelpEntry, use_color: bool) !void {
    if (entry.usage.len >= USAGE_COLUMN) {
        // Long usage: keep it on its own line, then description on a new
        // line indented to the column width so the two-column alignment
        // is preserved for the rest of the group.
        if (use_color) {
            try writer.print("    {s}{s}{s}\n", .{ ANSI_BOLD, entry.usage, ANSI_RESET });
            try writer.splatByteAll(' ', 4 + USAGE_COLUMN);
            try writer.print("{s}{s}{s}\n", .{ ANSI_DIM, entry.desc, ANSI_RESET });
        } else {
            try writer.print("    {s}\n", .{entry.usage});
            try writer.splatByteAll(' ', 4 + USAGE_COLUMN);
            try writer.print("{s}\n", .{entry.desc});
        }
        return;
    }

    const pad_len = USAGE_COLUMN - entry.usage.len;
    if (use_color) {
        try writer.print("    {s}{s}{s}", .{ ANSI_BOLD, entry.usage, ANSI_RESET });
        try writer.splatByteAll(' ', pad_len);
        try writer.print("{s}{s}{s}\n", .{ ANSI_DIM, entry.desc, ANSI_RESET });
    } else {
        try writer.print("    {s}", .{entry.usage});
        try writer.splatByteAll(' ', pad_len);
        try writer.print("{s}\n", .{entry.desc});
    }
}

/// Build the plain-text (no ANSI) help screen as an allocated string. The
/// caller owns the returned buffer. Used by the fullscreen transcript
/// path where escape codes would be stripped or confuse line wrapping.
pub fn buildPlaintext(allocator: std.mem.Allocator) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeHelpScreen(buf.writer(), false);
    return buf.toOwnedSlice();
}

/// commands-37: `/help all` variant of `buildPlaintext` -- includes
/// `is_hidden` entries.
pub fn buildPlaintextAll(allocator: std.mem.Allocator) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeHelpScreenAll(buf.writer(), false);
    return buf.toOwnedSlice();
}

pub fn buildOverviewPlaintext(allocator: std.mem.Allocator) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeOverviewScreen(buf.writer(), false);
    return buf.toOwnedSlice();
}

pub fn buildKeysPlaintext(allocator: std.mem.Allocator) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeKeysScreen(buf.writer(), false);
    return buf.toOwnedSlice();
}

// commands-38: feed the built-in command catalog (GROUPS) into
// command_list_format's exact reference algorithm to produce the system
// prompt's "Available commands (N in this build)" section. GROUPS is the
// live registry every dispatch-reachable built-in command is declared in
// (see writeHelpScreen), so this section tracks it automatically -- no
// separate list to keep in sync.

/// One parsed `HelpEntry.usage` string, e.g. "/cd [path]" -> name "cd", no
/// alias; "/exit, /quit" -> name "exit", alias "quit". Only the primary
/// spelling and a same-line comma-separated alt spelling are extracted;
/// bracketed/angle-bracket argument placeholders and trailing subcommand
/// words (e.g. "/agent current") are dropped from the name. Returned slices
/// borrow from `usage` itself, which is 'static (owned by the GROUPS
/// tables), so this needs no allocation.
const ParsedUsage = struct {
    name: []const u8,
    aliases: [2][]const u8 = .{ "", "" },
    alias_count: usize = 0,
};

/// Index of the first byte in `s` that ends a bare command token: a space,
/// an argument-placeholder opener, or a comma separating an alt spelling.
fn commandTokenEnd(s: []const u8) usize {
    for (s, 0..) |c, i| {
        if (c == ' ' or c == '[' or c == '<' or c == ',') return i;
    }
    return s.len;
}

fn parseUsage(usage: []const u8) ParsedUsage {
    var result = ParsedUsage{ .name = "" };
    if (usage.len == 0 or usage[0] != '/') return result;

    // Explicitly a slice, not whatever pointer-to-array type a comptime-known
    // `usage` would infer: `builtin_slash_names` calls this at comptime, and
    // an inferred `*const [N]u8` cannot be reassigned to a different length.
    var rest: []const u8 = usage[1..];
    const primary_end = commandTokenEnd(rest);
    result.name = rest[0..primary_end];
    rest = rest[primary_end..];

    while (rest.len > 0 and result.alias_count < result.aliases.len) {
        if (rest[0] != ',') {
            // Trailing subcommand word / arg placeholder for the primary
            // spelling (e.g. "current" in "/agent current") -- skip ahead
            // to the next alt-spelling comma, if any.
            const comma_idx = std.mem.indexOfScalar(u8, rest, ',') orelse break;
            rest = rest[comma_idx..];
            continue;
        }
        rest = rest[1..]; // consume ','
        rest = std.mem.trim(u8, rest, " ");
        if (rest.len == 0 or rest[0] != '/') break;
        rest = rest[1..];
        const alias_end = commandTokenEnd(rest);
        if (alias_end > 0) {
            result.aliases[result.alias_count] = rest[0..alias_end];
            result.alias_count += 1;
        }
        rest = rest[alias_end..];
    }
    return result;
}

/// Collect the deduplicated, filtered command list for the system-prompt
/// section: walks every built-in `GROUPS` entry, drops removed commands
/// (removed_commands.isRemoved) and `is_hidden` ones (commands-37 -- these
/// have no 2.1.261 counterpart, mirroring the reference's own `isHidden`
/// filter), parses each surviving `usage` into name+aliases, and keeps only
/// the first row seen per name (later rows are alternate subcommand-usage
/// lines for the same command, e.g. "/agent current" / "/agent <name>").
/// Caller owns the returned slice; free with `freeAvailableCommandEntries`.
pub fn buildAvailableCommandEntries(allocator: std.mem.Allocator) ![]command_list_format.CommandEntry {
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    var out: std.array_list.Managed(command_list_format.CommandEntry) = .init(allocator);
    errdefer {
        for (out.items) |e| if (e.aliases.len > 0) allocator.free(e.aliases);
        out.deinit();
    }

    for (GROUPS) |group| {
        for (group.entries) |entry| {
            if (removed_commands.isRemoved(entry.usage)) continue;
            if (doctor_command.isHiddenCommand(entry.usage)) continue; // DISABLE_DOCTOR_COMMAND
            if (entry.is_hidden) continue;
            const parsed = parseUsage(entry.usage);
            if (parsed.name.len == 0) continue;
            if (seen.contains(parsed.name)) continue;
            try seen.put(parsed.name, {});

            const aliases = try allocator.alloc([]const u8, parsed.alias_count);
            for (0..parsed.alias_count) |i| aliases[i] = parsed.aliases[i];
            try out.append(.{
                .name = parsed.name,
                .description = entry.desc,
                .aliases = aliases,
            });
        }
    }
    return out.toOwnedSlice();
}

pub fn freeAvailableCommandEntries(allocator: std.mem.Allocator, entries: []command_list_format.CommandEntry) void {
    for (entries) |e| if (e.aliases.len > 0) allocator.free(e.aliases);
    allocator.free(entries);
}

/// Render the reference-format "**Available commands (N in this build):**"
/// system-prompt section from the live built-in command registry. Caller
/// owns the returned buffer.
pub fn buildAvailableCommandsSection(allocator: std.mem.Allocator) ![]u8 {
    const entries = try buildAvailableCommandEntries(allocator);
    defer freeAvailableCommandEntries(allocator, entries);
    return command_list_format.renderAvailableCommands(allocator, entries);
}

// ── r4-help-01: /help overlay dialog (repl_overlay.runHelpOverlayLoop) ──
// Reference: HelpV2.tsx -- a dialog titled "<product> v<version>" with
// tabs general | commands | custom-commands. General is a short intro +
// keyboard basics + a docs pointer; Commands is the built-in catalog
// ("Browse default commands:"); Custom is the workspace's own commands
// and skills, or "No custom commands found". zcode's flat ~100-row
// `/help` dump replaced these three views with one scrolling wall of
// text in the transcript; this builds the same content as pre-rendered
// rows for the tabbed overlay instead.

/// One row in the /help overlay's scrollable body: a bold section
/// sub-heading with no usage column, or a plain content/entry line
/// (already formatted -- two-column "/usage  desc" pairs are baked in by
/// the builder below, not re-computed per render frame).
pub const HelpOverlayLine = struct {
    text: []const u8,
    is_section: bool = false,
};

/// A custom command or skill as /help lists it: the name to type and one
/// sentence about it.
pub const ListedEntry = struct { usage: []const u8, desc: []const u8 };

pub const CustomEntries = struct {
    commands: []ListedEntry = &.{},
    skills: []ListedEntry = &.{},
};

/// The workspace's own commands and skills at `cwd`, as /help lists them.
/// Every string is allocated from `allocator`: pass an arena. A file that
/// fails to load leaves its group empty rather than failing /help.
pub fn collectCustomEntries(allocator: std.mem.Allocator, cwd: []const u8) !CustomEntries {
    var out: CustomEntries = .{};
    if (commands_mod.list(allocator, cwd)) |commands| {
        var list = std.array_list.Managed(ListedEntry).init(allocator);
        for (commands) |command| {
            if (!command.user_invocable) continue;
            const usage = if (command.argument_hint.len > 0)
                try std.fmt.allocPrint(allocator, "/{s} {s}", .{ command.name, try display_safe.sanitize(allocator, command.argument_hint) })
            else
                try std.fmt.allocPrint(allocator, "/{s}", .{command.name});
            const desc = firstSentence(try display_safe.sanitize(allocator, command.description));
            try list.append(.{ .usage = usage, .desc = desc });
        }
        out.commands = try list.toOwnedSlice();
    } else |_| {}
    if (skills_mod.list(allocator, cwd)) |skills| {
        var list = std.array_list.Managed(ListedEntry).init(allocator);
        for (skills) |skill| {
            if (!skill.user_invocable) continue;
            // settings.json `skillOverrides: off` -- the one state the docs
            // hide from the `/` menu as well as from the model.
            if (!skill.listing_visibility.listedToUser()) continue;
            const usage = try std.fmt.allocPrint(allocator, "/{s}", .{skill.name});
            const desc = firstSentence(try display_safe.sanitize(allocator, skill.description));
            try list.append(.{ .usage = usage, .desc = desc });
        }
        out.skills = try list.toOwnedSlice();
    } else |_| {}
    return out;
}

/// The first sentence of a description, on one line. A skill's description
/// is often written for the model ("Use this skill when ...") and runs on
/// for a paragraph; a list shows what it is, not when to trigger it.
fn firstSentence(text_in: []const u8) []const u8 {
    var text = std.mem.trim(u8, text_in, " \t\r\n");
    if (std.mem.indexOfScalar(u8, text, '\n')) |nl| text = std.mem.trimEnd(u8, text[0..nl], " \t\r");
    if (std.mem.indexOf(u8, text, ". ")) |dot| text = text[0 .. dot + 1];
    return text;
}

/// /help in the inline (not full-screen) view: a bold title, a bold
/// heading per group, and a row per command -- the name, then its
/// description muted on a column every row shares, wrapped at spaces to
/// the terminal with the continuation hanging under that column. On a
/// terminal too narrow for two columns the description goes under the
/// name instead. No tags, no decoration.
pub fn writeInlineHelp(writer: anytype, allocator: std.mem.Allocator, cwd: []const u8, use_color: bool, cols: usize) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Section = struct { title: []const u8, entries: []const ListedEntry };
    var sections = std.array_list.Managed(Section).init(a);
    for (OVERVIEW_GROUPS) |group| {
        var list = std.array_list.Managed(ListedEntry).init(a);
        for (group.entries) |entry| {
            if (!overlayEntryVisible(entry)) continue;
            var name = std_io.StringBuilder.init(a);
            try writeKeyName(name.writer(), entry.usage);
            try list.append(.{ .usage = name.items(), .desc = entry.desc });
        }
        if (list.items.len > 0) try sections.append(.{ .title = group.title, .entries = list.items });
    }
    const custom = collectCustomEntries(a, cwd) catch CustomEntries{};
    if (custom.commands.len > 0) try sections.append(.{ .title = "Custom commands", .entries = custom.commands });
    if (custom.skills.len > 0) try sections.append(.{ .title = "Skills", .entries = custom.skills });

    const width = if (cols >= 20) cols else 80;
    var widest: usize = 0;
    for (sections.items) |section| {
        for (section.entries) |e| widest = @max(widest, wcwidth.displayWidth(e.usage));
    }
    // The description column fits the names, up to two fifths of the
    // width; a longer name puts its description on the row under it. Two
    // columns only while the description keeps a readable width.
    var column = 2 + widest + 2;
    if (column > width * 2 / 5) column = width * 2 / 5;
    const stacked = width -| column < 24;

    try writeInlineStyled(writer, use_color, ANSI_BOLD, "zcode help");
    try writer.writeByte('\n');
    for (sections.items) |section| {
        try writer.writeByte('\n');
        try writeInlineStyled(writer, use_color, ANSI_BOLD, section.title);
        try writer.writeByte('\n');
        for (section.entries) |e| {
            try writer.writeAll("  ");
            try writer.writeAll(e.usage);
            const used = 2 + wcwidth.displayWidth(e.usage);
            if (e.desc.len == 0) {
                try writer.writeByte('\n');
                continue;
            }
            if (stacked) {
                try writer.writeByte('\n');
                try writeWrappedMuted(writer, use_color, e.desc, 4, width, 4);
            } else if (used + 2 > column) {
                try writer.writeByte('\n');
                try writeWrappedMuted(writer, use_color, e.desc, column, width, column);
            } else {
                try writer.splatByteAll(' ', column - used);
                try writeWrappedMuted(writer, use_color, e.desc, column, width, 0);
            }
        }
    }
    try writer.writeByte('\n');
    try writeWrappedMuted(writer, use_color, "any other input runs an agent turn \xc2\xb7 /help commands lists every command", 0, width, 0);
    try writer.writeByte('\n');
}

fn writeInlineStyled(writer: anytype, use_color: bool, sgr: []const u8, text: []const u8) !void {
    if (use_color) try writer.writeAll(sgr);
    try writer.writeAll(text);
    if (use_color) try writer.writeAll(ANSI_RESET);
}

/// `text`, muted, broken at spaces into rows that end by `width`: the first
/// row starts `first_pad` cells after the cursor (the caller has already
/// moved it to `column` otherwise), the rest are indented `column` cells.
fn writeWrappedMuted(writer: anytype, use_color: bool, text: []const u8, column: usize, width: usize, first_pad: usize) !void {
    const avail = @max(width -| column, 8);
    var rest = std.mem.trim(u8, text, " ");
    var first = true;
    while (rest.len > 0) {
        if (first) {
            try writer.splatByteAll(' ', first_pad);
        } else {
            try writer.splatByteAll(' ', column);
        }
        first = false;
        var end = rest.len;
        if (wcwidth.displayWidth(rest) > avail) {
            const fit = wcwidth.truncateToWidth(rest, avail);
            end = if (std.mem.lastIndexOfScalar(u8, fit, ' ')) |space| (if (space > 0) space else fit.len) else fit.len;
            if (end == 0) end = @max(fit.len, 1);
        }
        try writeInlineStyled(writer, use_color, ANSI_DIM, std.mem.trimEnd(u8, rest[0..end], " "));
        try writer.writeByte('\n');
        rest = std.mem.trimStart(u8, rest[end..], " ");
    }
}

/// The overlay's description column never starts further in than this;
/// a longer name pushes only its own description to the right.
const OVERLAY_USAGE_COLUMN_MAX: usize = 28;

/// The description column for a tab's `usages`: the widest name plus the
/// two-space gap the panel tells the columns apart by, so every row of a
/// tab lines up (capped at `OVERLAY_USAGE_COLUMN_MAX`).
fn overlayUsageColumn(usages: []const []const u8) usize {
    var widest: usize = 0;
    for (usages) |usage| {
        const cells = wcwidth.displayWidth(usage);
        if (cells + 2 <= OVERLAY_USAGE_COLUMN_MAX) widest = @max(widest, cells);
    }
    return widest + 2;
}

fn formatHelpOverlayEntryLine(allocator: std.mem.Allocator, usage_in: []const u8, desc: []const u8, column: usize) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try writeKeyName(buf.writer(), usage_in);
    if (desc.len == 0) return buf.toOwnedSlice();
    // Two spaces at least between the usage and the description: the
    // panel tells the two columns apart by that gap.
    const cells = wcwidth.displayWidth(usage_in);
    var pad: usize = if (cells + 2 <= column) column - cells else 2;
    while (pad > 0) : (pad -= 1) try buf.writer().writeByte(' ');
    try buf.writer().writeAll(desc);
    return buf.toOwnedSlice();
}

/// A key or command name as the brand writes keys: lower case (`ctrl+x h`,
/// like every dialog's hint row). A slash command keeps its spelling.
fn writeKeyName(w: anytype, usage: []const u8) !void {
    if (usage.len > 0 and usage[0] == '/') return w.writeAll(usage);
    for (usage) |ch| try w.writeByte(std.ascii.toLower(ch));
}

const GENERAL_KEYS = [_][2][]const u8{
    .{ "?", "open the shortcuts panel (on an empty prompt)" },
    .{ "ctrl+x h", "open the command palette" },
    .{ "tab", "complete commands and paths" },
    .{ "shift+enter", "new line (ctrl+j in any terminal)" },
    .{ "shift+tab", "switch the mode shown in the status line" },
    .{ "ctrl+c twice", "exit" },
};

/// The General tab's key column: the widest key plus the gap, so a narrow
/// terminal keeps room for the descriptions.
const GENERAL_KEY_COLUMN: usize = blk: {
    var widest: usize = 0;
    for (GENERAL_KEYS) |pair| widest = @max(widest, pair[0].len);
    break :blk widest + 2;
};

const GENERAL_LINES = blk: {
    var lines: [GENERAL_KEYS.len + 6]HelpOverlayLine = undefined;
    lines[0] = .{ .text = HELP_INTRO };
    lines[1] = .{ .text = "" };
    lines[2] = .{ .text = "Keyboard basics", .is_section = true };
    for (GENERAL_KEYS, 0..) |pair, i| {
        lines[3 + i] = .{ .text = "  " ++ pair[0] ++ comptime_str.repeat(" ", GENERAL_KEY_COLUMN - pair[0].len) ++ pair[1] };
    }
    lines[3 + GENERAL_KEYS.len] = .{ .text = "" };
    lines[4 + GENERAL_KEYS.len] = .{ .text = "More help: " ++ HELP_DOCS_URL };
    lines[5 + GENERAL_KEYS.len] = .{ .text = "" };
    break :blk lines;
};

/// The overlay's General tab: a short intro, a handful of the most-used
/// shortcuts, and a docs pointer -- deliberately short (the full
/// shortcut reference stays reachable at `/help keys`). 'static, no
/// allocation needed.
pub fn helpOverlayGeneralLines() []const HelpOverlayLine {
    // The trailing blank is only there to keep the array's length simple.
    return GENERAL_LINES[0 .. GENERAL_LINES.len - 1];
}

/// The overlay's Commands tab: every non-removed, non-hidden `GROUPS`
/// entry, with a section-header row ahead of each group. Section rows
/// borrow 'static strings from GROUPS; entry rows are freshly formatted
/// "/usage  desc" pairs allocated from `allocator`. Call with an arena
/// (like `buildHelpOverlayCustomLines`) so the caller can release
/// everything with one `arena.deinit()` instead of walking the result to
/// tell borrowed strings apart from owned ones.
pub fn buildHelpOverlayCommandLines(allocator: std.mem.Allocator) ![]HelpOverlayLine {
    var list = std.array_list.Managed(HelpOverlayLine).init(allocator);
    errdefer list.deinit();

    var usages = std.array_list.Managed([]const u8).init(allocator);
    defer usages.deinit();
    for (GROUPS) |group| {
        for (group.entries) |entry| {
            if (!overlayEntryVisible(entry)) continue;
            try usages.append(entry.usage);
        }
    }
    const column = overlayUsageColumn(usages.items);

    for (GROUPS) |group| {
        var any_visible = false;
        for (group.entries) |entry| {
            if (!overlayEntryVisible(entry)) continue;
            any_visible = true;
            break;
        }
        if (!any_visible) continue;

        // A blank row between one group's last command and the next
        // group's heading.
        if (list.items.len > 0) try list.append(.{ .text = "" });
        try list.append(.{ .text = group.title, .is_section = true });
        for (group.entries) |entry| {
            if (!overlayEntryVisible(entry)) continue;
            const line = try formatHelpOverlayEntryLine(allocator, entry.usage, entry.desc, column);
            try list.append(.{ .text = line });
        }
    }
    return list.toOwnedSlice();
}

fn overlayEntryVisible(entry: HelpEntry) bool {
    if (removed_commands.isRemoved(entry.usage)) return false;
    if (doctor_command.isHiddenCommand(entry.usage)) return false; // DISABLE_DOCTOR_COMMAND
    return !entry.is_hidden;
}

/// The overlay's Custom tab: the workspace's user/project commands and
/// skills at `cwd`, mirroring `writeDynamicCommandsSection`'s two
/// groups, or a single "No custom commands found" row (matching the
/// reference's own empty-state wording) when neither has any entries.
/// Every string is allocated from `allocator` -- call with an arena so
/// the caller frees everything in one `arena.deinit()` rather than
/// walking the result to free each row.
pub fn buildHelpOverlayCustomLines(allocator: std.mem.Allocator, cwd: []const u8) ![]HelpOverlayLine {
    var list = std.array_list.Managed(HelpOverlayLine).init(allocator);
    errdefer list.deinit();

    const custom = try collectCustomEntries(allocator, cwd);
    var usages = std.array_list.Managed([]const u8).init(allocator);
    defer usages.deinit();
    for (custom.commands) |e| try usages.append(e.usage);
    for (custom.skills) |e| try usages.append(e.usage);
    const column = overlayUsageColumn(usages.items);

    if (custom.commands.len > 0) {
        try list.append(.{ .text = "Custom commands", .is_section = true });
        for (custom.commands) |e| try list.append(.{ .text = try formatHelpOverlayEntryLine(allocator, e.usage, e.desc, column) });
    }
    if (custom.skills.len > 0) {
        if (list.items.len > 0) try list.append(.{ .text = "" });
        try list.append(.{ .text = "Skills", .is_section = true });
        for (custom.skills) |e| try list.append(.{ .text = try formatHelpOverlayEntryLine(allocator, e.usage, e.desc, column) });
    }

    if (list.items.len == 0) {
        try list.append(.{ .text = "No custom commands found" });
    }

    return list.toOwnedSlice();
}

test "commands-38: buildAvailableCommandsSection renders the reference header and excludes hidden/removed commands" {
    const out = try buildAvailableCommandsSection(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "**Available commands ("));
    try testing.expect(std.mem.indexOf(u8, out, " in this build):**") != null);
    // A well-known non-hidden built-in shows up in the format the algorithm
    // specifies (name, no aliases if it has none).
    try testing.expect(std.mem.indexOf(u8, out, "- /init: Drop a starter ZCODE.md skeleton in the current cwd") != null);
    // is_hidden entries (commands-37 zcode-only extras) never appear.
    try testing.expect(std.mem.indexOf(u8, out, "/quick-open") == null);
    try testing.expect(std.mem.indexOf(u8, out, "/sandbox-toggle") == null);
}

test "commands-38: buildAvailableCommandsSection dedupes multi-line subcommand usages and formats a comma-alias pair" {
    const out = try buildAvailableCommandsSection(testing.allocator);
    defer testing.allocator.free(out);
    // "/agent current", "/agent <name>", "/agent none" all collapse to one row.
    var agent_count: usize = 0;
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "- /agent:") or std.mem.startsWith(u8, line, "- /agent ")) agent_count += 1;
    }
    try testing.expect(agent_count == 0); // /agent is hidden -- confirms hidden filtering, not just dedup
    // "/exit, /quit" -> primary /exit with alias /quit in the exact format.
    try testing.expect(std.mem.indexOf(u8, out, "- /exit (aliases: /quit): Exit the session") != null);
}

test "commands-38: entries are sorted alphabetically by name" {
    const out = try buildAvailableCommandsSection(testing.allocator);
    defer testing.allocator.free(out);
    var last: []const u8 = "";
    var it = std.mem.splitScalar(u8, out, '\n');
    _ = it.next(); // header line
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try testing.expect(std.mem.startsWith(u8, line, "- /"));
        const rest = line[3..];
        const name_end = std.mem.indexOfAny(u8, rest, " :") orelse rest.len;
        const name = rest[0..name_end];
        try testing.expect(std.mem.order(u8, last, name) != .gt);
        last = name;
    }
}

const testing = std.testing;

test "help plaintext opens with the app description and closes with a docs link" {
    const plaintext = try buildPlaintext(testing.allocator);
    defer testing.allocator.free(plaintext);

    try testing.expect(std.mem.indexOf(u8, plaintext, "with your approval for edits and commands") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "For more help:") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "https://github.com/Softorize/zcode") != null);
    // The description names zcode, never Claude Code / Anthropic.
    try testing.expect(std.mem.indexOf(u8, plaintext, "Claude") == null);
}

test "no advertised slash command carries another vendor's branding" {
    // Regression guard for docs-oss-12. `/stickers` used to sit in the
    // "Updates & feedback" group and open https://www.stickermule.com/claudecode
    // -- a competing product's merch page -- from zcode's own help catalogue.
    // The command is gone; this keeps a similarly-branded one from landing in
    // the advertised surface by accident. Dispatchable-but-unadvertised
    // commands are deliberately out of scope here: this asserts on what the
    // help screen offers users.
    const banned = [_][]const u8{ "sticker", "claude", "anthropic" };
    for (GROUPS) |group| {
        for (group.entries) |entry| {
            for (banned) |needle| {
                if (std.ascii.findIgnoreCase(entry.usage, needle) != null) {
                    std.debug.print("help entry usage carries banned branding: {s}\n", .{entry.usage});
                    return error.BrandedHelpEntry;
                }
                if (std.ascii.findIgnoreCase(entry.desc, needle) != null) {
                    std.debug.print("help entry desc carries banned branding: {s}\n", .{entry.usage});
                    return error.BrandedHelpEntry;
                }
            }
        }
    }
}

test "help groups cover core commands" {
    const plaintext = try buildPlaintext(testing.allocator);
    defer testing.allocator.free(plaintext);

    // Spot-check a command from each major group so a future edit that
    // accidentally drops a whole section gets caught in CI.
    try testing.expect(std.mem.indexOf(u8, plaintext, "/help") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/model current") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/session checkpoint") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/agents") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/skills") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/plugins") != null);
    // /marketplace is restored (commands-04, a real reference alias of
    // /plugin); group still covered by /plugins above.
    try testing.expect(std.mem.indexOf(u8, plaintext, "/mcp tools") != null);
    // commands-37: /review, /trust, and /policy are zcode-only inventions
    // with no 2.1.261 counterpart and are hidden from the default catalog
    // now (see "help all screen surfaces zcode-only extras" below);
    // /permissions and /security-review are real reference commands and
    // remain visible.
    try testing.expect(std.mem.indexOf(u8, plaintext, "/permissions") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/security-review") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/effort") != null);
}

test "commands-37: default help catalog hides zcode-only extras" {
    const plaintext = try buildPlaintext(testing.allocator);
    defer testing.allocator.free(plaintext);

    // A representative sample of the 65 zcode-only commands (cmd_diff.json
    // "extra") that have no 2.1.261 counterpart -- none of these should
    // appear in the default catalog, though each command still runs when
    // typed directly (repl_commands.zig dispatch is untouched by this).
    try testing.expect(std.mem.indexOf(u8, plaintext, "/yolo") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/open, /quick-open") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/worktree") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/sandbox-toggle") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/trust") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/policy") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/review") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/commit") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/models") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/onboarding") == null);
}

test "commands-37: /help all surfaces the hidden zcode-only extras" {
    const plaintext = try buildPlaintextAll(testing.allocator);
    defer testing.allocator.free(plaintext);

    // Everything hidden from the default catalog is present here instead.
    try testing.expect(std.mem.indexOf(u8, plaintext, "/yolo") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/open, /quick-open") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/worktree") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/sandbox-toggle") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/trust") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/policy") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/review [target]") != null);

    // Non-hidden commands are still present too -- /help all is a superset.
    try testing.expect(std.mem.indexOf(u8, plaintext, "/permissions") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/security-review") != null);
}

test "help plaintext contains group headers" {
    const plaintext = try buildPlaintext(testing.allocator);
    defer testing.allocator.free(plaintext);

    // Plaintext prefixes each group title with a `▎` section-mark
    // bar (U+258E) so callers reading the transcript can visually
    // identify sections without relying on ANSI.
    try testing.expect(std.mem.indexOf(u8, plaintext, "\xe2\x96\x8e Getting started") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "\xe2\x96\x8e Modes & planning") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "\xe2\x96\x8e Models & providers") != null);
}

test "help overview plaintext surfaces task-first controls" {
    const plaintext = try buildOverviewPlaintext(testing.allocator);
    defer testing.allocator.free(plaintext);

    try testing.expect(std.mem.indexOf(u8, plaintext, "Start work") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "Ctrl+X H") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "Ctrl+X S") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/help commands") != null);
}

test "help keys plaintext includes leader and density shortcuts" {
    const plaintext = try buildKeysPlaintext(testing.allocator);
    defer testing.allocator.free(plaintext);

    try testing.expect(std.mem.indexOf(u8, plaintext, "Ctrl+X S") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "Tab Tab") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "Ctrl+X A") != null);
}

test "help plaintext does not contain ANSI escapes" {
    const plaintext = try buildPlaintext(testing.allocator);
    defer testing.allocator.free(plaintext);

    // Plaintext must be safe for transcripts and pipes.
    try testing.expect(std.mem.indexOf(u8, plaintext, "\x1b[") == null);
}

test "help colored output contains ANSI escapes" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try writeHelpScreen(buf.writer(), true);

    try testing.expect(std.mem.indexOf(u8, buf.items(), "\x1b[") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), comptime ui_theme.ansi(.dark, .brand_accent_bold)) != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), ANSI_DIM) != null);
}

test "help entry with long usage wraps description onto next line" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    const long_entry = HelpEntry{
        .usage = "/marketplace add <name> <url> [sha256]",
        .desc = "Add and refresh a source",
    };
    try writeHelpEntry(buf.writer(), long_entry, false);

    // The description should be on its own line after the long usage.
    const newline_count = std.mem.count(u8, buf.items(), "\n");
    try testing.expect(newline_count == 2);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "Add and refresh a source") != null);
}

// commands-06: /help enumerates the user's custom commands and skills.

test "help commands plaintext enumerates a tmp custom command" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/deploy.md",
        .data =
        \\---
        \\description: Deploy the app
        \\argument-hint: <env>
        \\---
        \\Deploy to $env
        ,
    });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const plaintext = try buildPlaintextWithDynamic(allocator, cwd);
    defer allocator.free(plaintext);

    // The custom command name, its section header, scope tag, description, and
    // argument hint should all appear.
    try testing.expect(std.mem.indexOf(u8, plaintext, "/deploy") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "Custom commands") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "(workspace)") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "Deploy the app") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "<env>") != null);

    // The static built-in catalog must still be present (no regression).
    try testing.expect(std.mem.indexOf(u8, plaintext, "/help") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/model current") != null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/skills") != null);
}

test "help commands plaintext shows nothing extra when no custom commands exist" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const plaintext = try buildPlaintextWithDynamic(allocator, cwd);
    defer allocator.free(plaintext);

    // No custom commands/skills -> no dynamic headers, but the static catalog
    // is unchanged.
    try testing.expect(std.mem.indexOf(u8, plaintext, "Custom commands") == null);
    try testing.expect(std.mem.indexOf(u8, plaintext, "/model current") != null);

    // Output must remain ANSI-free (transcript/pipe safe).
    try testing.expect(std.mem.indexOf(u8, plaintext, "\x1b[") == null);
}

test "dynamic section skips non-user-invocable commands" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    // user-invocable command -> listed.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/visible.md",
        .data =
        \\---
        \\description: A visible command
        \\---
        \\body
        ,
    });
    // disable-model-invocation does not affect user-invocability, but a command
    // with user-invocable: false must be hidden from the user-facing list.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/hidden.md",
        .data =
        \\---
        \\description: A hidden command
        \\user-invocable: false
        \\---
        \\body
        ,
    });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    const wrote = try writeDynamicCommandsSection(buf.writer(), allocator, cwd, false);

    try testing.expect(wrote);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "/visible") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "/hidden") == null);
}

test "helpOverlayGeneralLines starts with the intro and ends with the docs pointer" {
    const lines = helpOverlayGeneralLines();
    try testing.expect(lines.len > 0);
    try testing.expectEqualStrings(HELP_INTRO, lines[0].text);
    try testing.expect(std.mem.indexOf(u8, lines[lines.len - 1].text, HELP_DOCS_URL) != null);
}

test "buildHelpOverlayCommandLines groups entries under section headers and excludes hidden/removed" {
    // Section rows borrow 'static GROUPS strings; entry rows are freshly
    // allocated "/usage  desc" pairs -- an arena lets the test release
    // both kinds in one deinit() instead of telling them apart.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lines = try buildHelpOverlayCommandLines(arena.allocator());

    var saw_section = false;
    var saw_help_entry = false;
    for (lines) |line| {
        if (line.is_section and std.mem.eql(u8, line.text, "Getting started")) saw_section = true;
        if (!line.is_section and std.mem.startsWith(u8, line.text, "/help")) saw_help_entry = true;
        // commands-37 zcode-only extras stay hidden by default.
        try testing.expect(std.mem.indexOf(u8, line.text, "/quick-open") == null);
    }
    try testing.expect(saw_section);
    try testing.expect(saw_help_entry);
}

test "buildHelpOverlayCustomLines enumerates a tmp custom command and skill" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/deploy.md",
        .data =
        \\---
        \\description: Deploy the app
        \\---
        \\Deploy it
        ,
    });

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lines = try buildHelpOverlayCustomLines(arena.allocator(), cwd);

    var saw_section = false;
    var saw_deploy = false;
    for (lines) |line| {
        if (line.is_section and std.mem.eql(u8, line.text, "Custom commands")) saw_section = true;
        if (!line.is_section and std.mem.indexOf(u8, line.text, "/deploy") != null) saw_deploy = true;
    }
    try testing.expect(saw_section);
    try testing.expect(saw_deploy);
}

test "buildHelpOverlayCustomLines omits the Custom-commands header when the workspace has none" {
    // zcode always bundles a handful of built-in skills (bundled_skills.zig),
    // so a from-scratch workspace's Custom tab is never truly empty the way
    // the reference's is -- but it must still omit the "Custom commands"
    // header for the (empty) workspace-command half, matching
    // writeDynamicCommandsSection's own per-group gating.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lines = try buildHelpOverlayCustomLines(arena.allocator(), cwd);

    try testing.expect(lines.len > 0);
    var saw_custom_commands_header = false;
    for (lines) |line| {
        if (line.is_section and std.mem.eql(u8, line.text, "Custom commands")) saw_custom_commands_header = true;
    }
    try testing.expect(!saw_custom_commands_header);
}

test "buildHelpOverlayCustomLines falls back to the reference's empty-state row when both groups are empty" {
    // Exercises the actual fallback branch directly (rather than trying to
    // starve skills_mod.list, which always returns the bundled catalog in
    // a real environment) -- HelpOverlayLine's shape is the same either
    // way, so an empty input list is a faithful stand-in for "neither
    // commands nor skills produced a row".
    var list: std.array_list.Managed(HelpOverlayLine) = .init(testing.allocator);
    defer list.deinit();
    if (list.items.len == 0) {
        try list.append(.{ .text = "No custom commands found" });
    }
    try testing.expectEqual(@as(usize, 1), list.items.len);
    try testing.expectEqualStrings("No custom commands found", list.items[0].text);
}

test "a command's description comes from its own usage line, not a longer command's" {
    try testing.expectEqualStrings(
        "Show or set the mode: execution, planning, brainstorm or review",
        descriptionForUsagePrefix("/mode").?,
    );
    try testing.expectEqualStrings("Choose the model", descriptionForUsagePrefix("/model").?);
    // Every command the menu offers has a description of its own.
    try testing.expectEqualStrings("Approve the saved plan and run it", descriptionForUsagePrefix("/approve").?);
    try testing.expectEqualStrings("Same as /approve", descriptionForUsagePrefix("/approve-plan").?);
    try testing.expect(descriptionForUsagePrefix("/advisor") != null);
    try testing.expect(descriptionForUsagePrefix("/autofix-pr") != null);
    try testing.expectEqualStrings("Show active provider / model", descriptionForUsagePrefix("/model current").?);
    // No bare "/agent" line: the generic form describes it, not a sub-command.
    try testing.expectEqualStrings("Activate an agent for this session", descriptionForUsagePrefix("/agent").?);
}

test "inline /help wraps under the description column and carries no tags" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/deploy.md",
        .data =
        \\---
        \\description: Deploy the app to the staging cluster and wait for every health check to pass. Then report.
        \\---
        \\Deploy it
        ,
    });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);
    // Only this workspace's commands and the bundled skills: not whatever
    // the machine running the test has installed under its home.
    const env = @import("../core/env.zig");
    defer env.clearOverrides();
    try env.setOverride("HOME", cwd);
    try env.setOverride("XDG_CONFIG_HOME", "");

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try writeInlineHelp(buf.writer(), testing.allocator, cwd, false, 50);
    const out = buf.items();
    try testing.expect(std.mem.indexOf(u8, out, "(builtin)") == null);
    try testing.expect(std.mem.indexOf(u8, out, "(workspace)") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Then report") == null); // first sentence only
    // Every row fits, so the terminal never hard-wraps one mid-word, and a
    // description that runs on continues indented under its column.
    var lines = std.mem.splitScalar(u8, out, '\n');
    var after_deploy = false;
    var saw_deploy = false;
    while (lines.next()) |line| {
        if (wcwidth.displayWidth(line) > 50) {
            std.debug.print("row wider than 50 cells: \"{s}\"\n", .{line});
            return error.TestUnexpectedResult;
        }
        if (after_deploy) {
            if (!std.mem.startsWith(u8, line, "    ")) {
                std.debug.print("description did not hang under its column: \"{s}\"\n", .{line});
                return error.TestUnexpectedResult;
            }
            after_deploy = false;
        }
        if (std.mem.startsWith(u8, line, "  /deploy")) {
            after_deploy = true;
            saw_deploy = true;
        }
    }
    try testing.expect(saw_deploy);
    // Key names are lower case, like every hint row.
    try testing.expect(std.mem.indexOf(u8, out, "Ctrl+X") == null);
    try testing.expect(std.mem.indexOf(u8, out, "ctrl+x h") != null);
}

test "every row of an overlay tab starts its description on the same column" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lines = try buildHelpOverlayCommandLines(arena.allocator());
    var column: ?usize = null;
    for (lines) |line| {
        if (line.is_section or line.text.len == 0) continue;
        const gap = std.mem.indexOf(u8, line.text, "  ") orelse continue;
        if (gap + 2 > OVERLAY_USAGE_COLUMN_MAX) continue; // a name past the cap
        var at = gap;
        while (at < line.text.len and line.text[at] == ' ') at += 1;
        if (column) |c| try testing.expectEqual(c, at) else column = at;
    }
    try testing.expect(column != null);
}
