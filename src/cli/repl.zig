const std = @import("std");
const comptime_str = @import("../core/comptime_str.zig");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const clock = @import("../core/clock.zig");
const removed_commands = @import("../core/removed_commands.zig");
const sandbox_mod = @import("../core/sandbox.zig");
const kairos_lock = @import("../core/kairos_lock.zig");
const kairos_brief_mod = @import("../core/kairos_brief.zig");
const types = @import("../core/types.zig");
const permission_decision = @import("../core/permission_decision.zig");
const output_styles_mod = @import("../core/output_styles.zig");
const tool_helpers = @import("../tools/helpers.zig");
const platform_mod = @import("../core/platform.zig");
const clipboard_mod = @import("../core/clipboard.zig");
const ui_theme = @import("../core/ui_theme.zig");
const config_parse = @import("../core/config_parse.zig");
const onboarding_mod = @import("../core/onboarding.zig");
const skill_usage_mod = @import("../core/skill_usage.zig");
const tips_mod = @import("../core/tips.zig");
const runtime_state_mod = @import("../core/runtime_state.zig");
const changelog_mod = @import("../core/changelog.zig");
const cancel_reason_mod = @import("../core/cancel_reason.zig");
const build_options = @import("build_options");

// ── Sub-modules: focused modules split from this file by responsibility ──
// Each sub-module is independently compilable and testable.
// repl.zig remains the entry point that callers import.
pub const repl_spinner_mod = @import("repl_spinner.zig");
pub const repl_input_mod = @import("repl_input.zig");
pub const repl_markdown_mod = @import("repl_markdown.zig");
pub const repl_edit_mod = @import("repl_edit.zig");
pub const repl_render_mod = @import("repl_render.zig");
pub const repl_overlay_mod = @import("repl_overlay.zig");
const repl_panel = @import("repl_panel.zig");
pub const repl_help_mod = @import("repl_help.zig");
pub const repl_history_mod = @import("repl_history.zig");
pub const repl_global_search_mod = @import("repl_global_search.zig");
pub const repl_image_paste_mod = @import("repl_image_paste.zig");
pub const repl_attachments_mod = @import("repl_attachments.zig");
const wcwidth = @import("../core/wcwidth.zig");
pub const repl_quick_open_mod = @import("repl_quick_open.zig");
pub const repl_prompt_editor_mod = @import("repl_prompt_editor.zig");
pub const repl_external_editor_mod = @import("repl_external_editor.zig");
pub const repl_text_paste_mod = @import("repl_text_paste.zig");
pub const repl_interactive_shell_mod = @import("repl_interactive_shell.zig");
pub const bash_input_framing_mod = @import("../core/bash_input_framing.zig");
pub const emoji_shortcodes_mod = @import("../core/emoji_shortcodes.zig");
pub const streaming_child_mod = @import("../core/streaming_child.zig");
pub const repl_vim_mod = @import("repl_vim.zig");
const repl_suspend_mod = @import("repl_suspend.zig");
const repl_inline_mod = @import("repl_inline.zig");
const repl_tool_detail_mod = @import("repl_tool_detail.zig");
pub const keybindings_mod = @import("keybindings.zig");
pub const repl_footer_mod = @import("repl_footer.zig");
const figures = @import("../core/figures.zig");
const thinking_render = @import("../core/thinking_render.zig");
const memory_mod = @import("../core/memory.zig");
const status_line_mod = @import("../core/status_line.zig");
const repl_status_job_mod = @import("repl_status_job.zig");
const repl_selection_mod = @import("repl_selection.zig");
const paths_mod = @import("../core/paths.zig");
const trust_mod = @import("../core/trust.zig");
const trust_capabilities_mod = @import("../core/trust_capabilities.zig");
const feedback_survey_mod = @import("../core/feedback_survey.zig");
const memory_messages_mod = @import("../core/memory_messages.zig");
const rng_mod = @import("../core/rng.zig");
const terminal_caps_mod = @import("../core/terminal_caps.zig");
const progress_osc_mod = @import("../core/progress_osc.zig");
const agent_isolation_mod = @import("../core/agent_isolation.zig");

const MOUSE_WHEEL_SCROLL_ROWS: usize = 3;

/// Goodbye lines shown on `/exit` / `/quit`. Like the reference
/// ExitFlow.tsx GOODBYE_MESSAGES, the farewell varies across runs.
/// Brand voice: plain, no exclamation marks.
/// Provenance: the earlier set echoed the reference list; replaced on
/// 2026-12-24 with an original zcode set (see PROVENANCE.md).
const GOODBYE_MESSAGES = [_][]const u8{ "Session closed.", "Done for now.", "Talk soon.", "Until next time." };

/// Pick a goodbye line at random. Uses the project rng shim (rng.bytes via
/// uintLessThanBiased), not std.crypto.random, per project convention. The
/// selection is non-security-sensitive so the cheap biased path is fine.
fn randomGoodbye() []const u8 {
    const idx = rng_mod.uintLessThanBiased(usize, GOODBYE_MESSAGES.len);
    return GOODBYE_MESSAGES[idx];
}

/// True when `cwd` is inside a zcode-managed git worktree. zcode creates these
/// under `<base>/.zcode/worktrees/agent-<suffix>` (see agent_isolation.zig);
/// we detect membership by looking for that path segment so the exit flow can
/// offer to clean the worktree up, mirroring ExitFlow.tsx's WorktreeExitDialog
/// branch. Pure string check - no IO.
fn inManagedWorktree(cwd: []const u8) bool {
    return std.mem.indexOf(u8, cwd, "/.zcode/worktrees/agent-") != null;
}

pub const ProgressReporter = struct {
    ctx: *anyopaque,
    update: *const fn (ctx: *anyopaque, summary: []const u8) void,
    emit_edit_block: ?*const fn (ctx: *anyopaque, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize, success: bool) void = null,
    emit_stream_chunk: ?*const fn (ctx: *anyopaque, chunk: []const u8) void = null,
    /// cli-headless-07: set by a caller that needs the provider's live
    /// per-chunk deltas (`--include-partial-messages`) no matter what the
    /// config says. Every run now takes the streaming transport by default
    /// (`agent_history.streamingBranchSelected`), so this flag is no longer
    /// what gets a headless turn onto that path -- it is what keeps it there
    /// through the `interactive_streaming = false` / `--no-stream` opt-out,
    /// whose contract is "do not show me partial text", not "do not give me
    /// the deltas I explicitly asked for". Defaults false, so that opt-out
    /// keeps working for every other caller.
    stream_chunks_requested: bool = false,
    end_stream: ?*const fn (ctx: *anyopaque) void = null,
    emit_tool_output: ?*const fn (ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8, output: []const u8) void = null,
    emit_diff_block: ?*const fn (ctx: *anyopaque, diff_text: []const u8) void = null,
    /// Returns true if the user has requested cancellation (e.g. via Escape key).
    is_cancelled: ?*const fn (ctx: *anyopaque) bool = null,
    /// Returns WHY the current cancel fired (hard Esc-Esc/Ctrl+C vs a
    /// submit-interrupt where the user enqueued a new prompt mid-turn). The
    /// agent loop's abort path reads this to suppress the standalone
    /// interruption turn on a submit-interrupt (task 22.1). Callers that do
    /// not provide it default to `.hard` so the interruption is recorded.
    cancel_reason: ?*const fn (ctx: *anyopaque) cancel_reason_mod.CancelReason = null,
    /// A tool call that never ran (denied, refused by a guard, rejected
    /// arguments): `output` is what the refusal told the model.
    emit_tool_refusal: ?*const fn (ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8, output: []const u8) void = null,
    /// A tool call is about to run: `tool_detail` is what its block will be
    /// titled by (the detail `emit_tool_output` will get). The REPL shows the
    /// call's row from this moment on, and its block takes the row's place.
    begin_tool_call: ?*const fn (ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8) void = null,
    /// The call `begin_tool_call` announced is over, its block (if any)
    /// emitted. Same arguments as the begin.
    end_tool_call: ?*const fn (ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8) void = null,

    /// The cancel reason for this turn, defaulting to `.hard` when no getter
    /// is wired. Keeps the abort path agnostic about whether the reporter
    /// exposes a reason (test stubs and headless callers may not).
    pub fn cancelReason(self: ProgressReporter) cancel_reason_mod.CancelReason {
        if (self.cancel_reason) |getter| return getter(self.ctx);
        return .hard;
    }
};

pub const SessionMode = enum {
    execution,
    planning,
    brainstorm,
    review,
};

pub const UiDensity = enum {
    full,
    clean,
};

pub fn parseUiDensity(raw: []const u8) ?UiDensity {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "full")) return .full;
    if (std.mem.eql(u8, trimmed, "clean")) return .clean;
    return null;
}

pub fn formatUiDensity(density: UiDensity) []const u8 {
    return switch (density) {
        .full => "full",
        .clean => "clean",
    };
}

pub const Handler = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, prompt: []const u8, reporter: ?ProgressReporter, mode: SessionMode) anyerror![]u8,
    command: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator, command: []const u8) anyerror!?[]u8 = null,
    approval_bridge: ?*const fn (ctx: *anyopaque, bridge: ?ApprovalBridge) void = null,
    ask_user_bridge: ?*const fn (ctx: *anyopaque, bridge: ?AskUserBridge) void = null,
    /// Tell the conversation the session already holds, oldest first, to
    /// `sink`: what `--continue`, `--resume` and `/resume` put on screen.
    replay: ?*const fn (ctx: *anyopaque, sink: ReplaySink) void = null,
};

/// Where a resumed conversation goes, one call per turn.
pub const ReplaySink = struct {
    ctx: *anyopaque,
    user: *const fn (ctx: *anyopaque, text: []const u8) void,
    assistant: *const fn (ctx: *anyopaque, text: []const u8) void,
    /// Tool calls, through the same callbacks a running turn reports to.
    tools: ProgressReporter,
};

pub const ApprovalBridge = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, message: []const u8) anyerror!types.ApprovalResponse,
    /// Receives the real tool name and input of each dispatched call before
    /// the gate may prompt for it (`ApprovalHandler.setPending`), so the
    /// approval dialog can show the command and an edit's changed lines.
    set_pending: ?*const fn (ctx: *anyopaque, tool_name: []const u8, input: []const u8, tool_use_id: []const u8) void = null,
};

pub const AskUserBridge = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, question: []const u8, choices: []const []const u8) anyerror![]u8,
};

pub const Options = struct {
    prompt_label: []const u8 = ">",
    app_version: []const u8 = "dev",
    status_provider: []const u8 = "unknown",
    status_model: []const u8 = "unknown",
    status_workspace: []const u8 = "",
    status_branch: []const u8 = "",
    status_model_context_window: usize = 0,
    /// repl-ux-missed-128/130: mirrors `Config.auto_compact_enabled`.
    /// Consulted by `repl_render.computeContextLowWarning` to pick the
    /// reference's "auto-compact is off · /config to turn it on" wording
    /// instead of suggesting `/compact` once context is low, when the
    /// user has turned auto-compaction off. Defaults true so every
    /// existing `Options` literal (tests included) keeps the prior
    /// "/compact" wording unless it opts in.
    autocompact_enabled: bool = true,
    status_approval_mode: []const u8 = "tiered-auto",
    /// repl-ux-01: the live reference permission mode (default/acceptEdits/
    /// plan/bypassPermissions/dontAsk), refreshed every render tick from the
    /// REPL's Shift+Tab-cyclable `permission_mode` var. Only meaningful when
    /// `permission_mode_active` (a reference mode name was configured); the
    /// footer renders a persistent chip for every value except `.default`.
    live_permission_mode: permission_decision.Mode = .default,
    status_sandbox: []const u8 = "workspace-write",
    status_show_workspace: bool = true,
    status_show_model: bool = true,
    status_show_safety: bool = true,
    status_show_tokens: bool = true,
    status_show_hint: bool = true,
    /// Circuit breaker state for the current provider. Hidden when
    /// empty or "closed" to avoid visual noise in the happy path.
    status_circuit_state: []const u8 = "",
    /// Active agent name. Rendered as `@<name>` when non-empty so the
    /// user can see at a glance which sub-agent is handling requests.
    status_agent_name: []const u8 = "",
    yolo_mode: bool = false,
    color_enabled: bool = true,
    theme_setting: ui_theme.ThemeSetting = .dark,
    theme: ui_theme.ThemeName = .dark,
    highlight_links: bool = true,
    highlight_paths: bool = true,
    color_lists: bool = true,
    highlight_code_blocks: bool = true,
    enable_fullscreen: bool = true,
    enable_alt_screen: bool = true,
    /// Wrap each full-screen redraw in DEC 2026 BSU/ESU so the frame lands
    /// atomically (no flicker) on capable terminals. Set once at startup from
    /// terminal_caps.isSynchronizedOutputSupported(); only meaningful on the
    /// alt-screen full-redraw path.
    enable_synchronized_output: bool = false,
    enable_spinner: bool = true,
    enable_thinking_summary: bool = true,
    brief_mode: bool = false,
    /// Rows a collapsed (brief) assistant block shows before the "hidden N
    /// more rows" notice. From config ui_brief_body_rows; 0 falls back to 6.
    ui_brief_body_rows: usize = 6,
    /// commands-16: /focus -- a second, distinct transcript view-mode
    /// toggle from brief_mode (reference: "Toggle focus view: just your
    /// prompt, summary, and response"). Session-only.
    focus_mode: bool = false,
    ui_density: UiDensity = .full,
    ui_leader_key: []const u8 = "ctrl+x",
    /// r3-chrome-02: the persistent top-of-screen status bar ("zcode
    /// \xe2\x88\x99 exec full \xe2\x88\x99 repo ... \xe2\x88\x99 model ...")
    /// is legacy zcode chrome the 2.1.261 reference does not have (its
    /// composer + footer are the only persistent chrome). Defaults to
    /// false so a fresh session opens on the condensed startup banner
    /// instead; `ui_show_top_bar = true` in config restores it.
    show_top_bar: bool = false,
    /// Config `ui_mouse_capture`: the wheel scrolls the transcript and a
    /// drag selects and copies its text. Default on.
    mouse_capture: bool = true,
    /// The session was opened with `--continue` / `--resume`: show the
    /// conversation it holds before the first prompt.
    resumed: bool = false,
    /// r3-chrome-01: renders the pre-2.1.261-parity welcome surface (a
    /// bordered "terminal workbench" card plus a "Quick reference" tips
    /// list) instead of the condensed glyph + version/model/cwd header.
    /// Sourced from config `ui_legacy_banner` (default false).
    legacy_banner: bool = false,
    /// r3-chrome-03/04: renders the pre-2.1.261-parity composer border
    /// labels ("ask zcode ...", "Enter submit ...") and the two-row
    /// "actions ..." / "\xe2\x97\x8f ready ..." footer instead of the
    /// reference's plain rules and single "? for shortcuts" + mode-chip
    /// line. Sourced from config `ui_legacy_footer` (default false).
    legacy_footer: bool = false,
    /// r4-transcript-01/02: renders the pre-2.1.261-parity transcript --
    /// a bordered "You"/"Assistant" divider card -- instead of the
    /// reference's plain "> text" / "⏺ text" single-line rows. Also
    /// controls whether bare `/help` opens the new tabbed overlay dialog
    /// (r4-help-01) or keeps appending the old flat command dump to the
    /// transcript. Sourced from config `ui_legacy_transcript` (default
    /// false).
    ui_legacy_transcript: bool = false,
    shortcuts_panel_enabled: bool = true,
    shortcuts_panel_visible: bool = false,
    /// Inline `:shortcode:` -> emoji substitution in the prompt input.
    /// Mirrors the documented `emojiCompletionEnabled` setting, which
    /// "disables both the suggestion popup and the inline replacement",
    /// so the default is on and only an explicit `false` turns it off.
    emoji_completion_enabled: bool = true,
    /// Whether a `!` shell-mode command's output is handed to the model as a
    /// turn of its own. Mirrors the documented `respondToBashCommands`
    /// setting, whose default is that Claude "responds to the command output
    /// automatically ... without a second prompt"; `false` adds the output to
    /// context and stops there.
    respond_to_bash_commands: bool = true,
    vim_mode_enabled: bool = false,
    input_mode_label: []const u8 = "",
    prompt_placeholder: []const u8 = "",
    prompt_suggestion: []const u8 = "",
    inline_ghost_text: []const u8 = "",
    queued_prompt_notice: []const u8 = "",
    /// config-layout-16: the last successfully rendered output of a
    /// user-configured `statusLine.command` (settings.json), refreshed on
    /// the same cadence as the other footer_* fields below. Empty when no
    /// `statusLine` object is configured, the command has not produced any
    /// non-blank output yet, or it failed/timed out. When non-empty,
    /// `renderDefaultFooterLine` shows this instead of the static "? for
    /// shortcuts" hint (mirroring the reference: the hint is hidden only
    /// when a custom statusLine command is configured).
    status_line_text: []const u8 = "",
    /// The idle composer's transient notice ("press ctrl+c again to exit",
    /// "nothing to undo"), shown muted in the brand status line until the
    /// next key clears it. Set per frame from the input hint.
    status_notice: []const u8 = "",
    prompt_strip_items: []const repl_footer_mod.StripItem = &.{},
    prompt_strip_selection: ?usize = null,
    footer_rows: []const repl_footer_mod.Row = &.{},
    footer_row_selection: ?usize = null,
    /// The user closed the slash/@ menu with Esc; nothing may paint one for
    /// this draft.
    suggestion_menu_dismissed: bool = false,
    attachment_store: ?*const repl_attachments_mod.Store = null,
    reference_suggestions: []const ReferenceSuggestion = &.{},
    reference_suggestion_selection: usize = 0,
    stashed_prompt_available: bool = false,
    auto_mode_opted_in: bool = false,
    /// ui-dialogs-02: the persisted `skip_dangerous_mode_permission_prompt`
    /// flag. When true the BypassPermissionsMode warning gate is suppressed
    /// (the user already accepted it on a prior launch).
    skip_dangerous_mode_permission_prompt: bool = false,
    /// ui-dialogs-05: the persisted `ui_idle_return_never_ask` flag. When true
    /// the return-from-idle nudge is suppressed (the user picked "Don't ask me
    /// again" on a prior session). Consumed by the idle-return gate at the
    /// submit boundary.
    ui_idle_return_never_ask: bool = false,
    footer_tasks_state: []const u8 = "",
    footer_teams_state: []const u8 = "",
    footer_bridge_state: []const u8 = "",
    footer_agent_state: []const u8 = "",
    footer_tmux_state: []const u8 = "",
    footer_worktree_state: []const u8 = "",
    show_transcript: bool = true,
    transcript_max_lines: usize = 20_000,
    show_scroll_hint: bool = true,
    bottom_margin_rows: usize = 2,
    transcript_line_spacing: usize = 1,
    status_metrics_provider: ?StatusMetricsProvider = null,
    status_identity_provider: ?StatusIdentityProvider = null,
    status_dynamic_provider: ?StatusDynamicProvider = null,
    initial_prompt: ?[]const u8 = null,
    keybindings: ?*const keybindings_mod.RuntimeKeybindings = null,
    /// Spinner-tips overrides (styles-onboarding-07). Sourced from cfg by the
    /// Options builder. `spinner_tips_enabled` gates the passive spinner tip;
    /// `spinner_tips_custom` is the user's delimited custom-tip list;
    /// `spinner_tips_exclude_default` suppresses the built-in registry.
    spinner_tips_enabled: bool = true,
    spinner_tips_custom: []const u8 = "",
    spinner_tips_exclude_default: bool = false,
};

pub const StatusMetrics = struct {
    last_prompt_tokens: usize = 0,
    last_input_tokens: usize = 0,
    last_output_tokens: usize = 0,
    total_input_tokens: usize = 0,
    total_output_tokens: usize = 0,
    /// Prompt-cache tokens: the last response's split and the session running
    /// totals. The input counters above EXCLUDE these (that is how providers
    /// report them), so a consumer must choose deliberately:
    ///   - pricing (`/cost`, the session-cost chip, --max-budget-usd) prices
    ///     them separately, at 0.1x input for a read and 1.25x for a write;
    ///   - a context-window figure (`/usage` percent, the footer meter, the
    ///     near-capacity warning) must ADD the last_* pair to
    ///     last_input_tokens, since the cached prefix occupies the window just
    ///     like the uncached tail -- see contextOccupiedTokens.
    last_cache_read_tokens: usize = 0,
    last_cache_creation_tokens: usize = 0,
    total_cache_read_tokens: usize = 0,
    total_cache_creation_tokens: usize = 0,
    last_cache_hints: usize = 0,
    last_budget_input: usize = 0,
    estimated_session_cost_cents: usize = 0,
};

pub const StatusMetricsProvider = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque) StatusMetrics,
};

pub const StatusIdentity = struct {
    provider: []const u8 = "unknown",
    model: []const u8 = "unknown",
};

pub const StatusIdentityProvider = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque) StatusIdentity,
};

/// Snapshot of dynamic session chips the status bar may surface.
/// Populated by a callback so the REPL options struct stays static
/// and can be stack-built once at session init. `circuit_state` is
/// the stable label from providers/circuit_breaker.zig; empty slice
/// or "closed" suppresses the chip. `agent_name` is empty when the
/// default agent is active.
pub const StatusDynamic = struct {
    circuit_state: []const u8 = "",
    agent_name: []const u8 = "",
};

pub const StatusDynamicProvider = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque) StatusDynamic,
};

const UiTranscript = repl_spinner_mod.UiTranscript;

// Spinner/progress types and callbacks delegated to sub-modules
const SpinnerState = repl_spinner_mod.SpinnerState;
const ThinkingSpinner = repl_spinner_mod.ThinkingSpinner;

const repl_agent_mod = @import("repl_agent.zig");
const answer_text_mod = @import("../core/answer_text.zig");

const ApprovalUiContext = struct {
    spinner: *ThinkingSpinner,
    spinner_state: *SpinnerState,
    use_fullscreen: bool,
    spinner_enabled: bool,
    bottom_margin_rows: usize,
    // P3 (PRD #534): live permission mode for Shift+Tab cycling inside the
    // approval overlay. Null when no reference mode is active (legacy
    // tiered-auto/manual/strict sessions) so the overlay header is unchanged.
    permission_mode: ?*permission_decision.Mode = null,
    bypass_available: bool = false,
    /// Workspace root: the dialog shows an edit's path relative to it.
    cwd: []const u8 = "",
    allocator: ?std.mem.Allocator = null,
    /// The dispatched call the next prompt is about, stamped by
    /// `replApprovalSetPending`. Guarded by `pending_mutex`: a subagent
    /// running in parallel stamps from its own thread.
    pending_mutex: std.Io.Mutex = .init,
    pending_name_buf: [64]u8 = undefined,
    pending_name_len: usize = 0,
    pending_args: ?[]u8 = null,

    fn deinit(self: *ApprovalUiContext) void {
        if (self.pending_args) |args| if (self.allocator) |a| a.free(args);
        self.pending_args = null;
    }
};

/// `ApprovalHandler.setPending` for the REPL: keep a copy of the call about
/// to be gated, so the approval dialog can show what it would do.
fn replApprovalSetPending(ctx: *anyopaque, tool_name: []const u8, input: []const u8, tool_use_id: []const u8) void {
    _ = tool_use_id;
    const ui: *ApprovalUiContext = @ptrCast(@alignCast(ctx));
    const allocator = ui.allocator orelse return;
    ui.pending_mutex.lock(rt.io) catch return;
    defer ui.pending_mutex.unlock(rt.io);
    if (ui.pending_args) |old| allocator.free(old);
    ui.pending_args = null;
    ui.pending_name_len = 0;
    if (tool_name.len > ui.pending_name_buf.len) return;
    ui.pending_args = allocator.dupe(u8, input) catch return;
    @memcpy(ui.pending_name_buf[0..tool_name.len], tool_name);
    ui.pending_name_len = tool_name.len;
}

/// Write a short control sequence straight to the terminal.
fn writeStdoutSeq(seq: []const u8) void {
    _ = std.c.write(std.Io.File.stdout().handle, seq.ptr, seq.len);
}

/// Repaint the whole frame -- transcript, composer, status line -- in the
/// middle of a turn. A dialog opens on, and closes back to, the canonical
/// layout this way, even after streamed output has scrolled the screen.
fn redrawFrameMidTurn(state: *SpinnerState) void {
    const redraw = state.live_redraw_fn orelse return;
    const redraw_ctx = state.live_redraw_ctx orelse return;
    redraw(redraw_ctx, state.scroll_offset_delta.load(.acquire));
}

/// A dialog open mid-turn when the terminal is resized: the turn's frame is
/// painted again at the new size, its transcript ending above the dialog's
/// new height, and the dialog paints itself over it.
fn redrawFrameMidTurnForPanel(ctx: *anyopaque, panel_rows: usize) void {
    const state: *SpinnerState = @ptrCast(@alignCast(ctx));
    repl_render_mod.setDialogReservedRows(panel_rows);
    redrawFrameMidTurn(state);
}

fn midTurnFrameRepaint(state: *SpinnerState) repl_panel.FrameRepaint {
    return .{ .ctx = @ptrCast(state), .repaint = redrawFrameMidTurnForPanel };
}

/// The idle frame under a panel opened from the prompt (/help, a picker),
/// painted again when the terminal is resized while the panel is open.
const IdleFrame = struct {
    transcript: *const UiTranscript,
    scroll_offset: *const usize,
    options: *const Options,
    mode: *const SessionMode,

    fn repaint(ctx: *anyopaque, panel_rows: usize) void {
        _ = panel_rows;
        const self: *IdleFrame = @ptrCast(@alignCast(ctx));
        renderFullScreen(std_io.stdoutWriter(), self.transcript, true, "", self.scroll_offset.*, "", self.mode.*, self.options.*) catch {};
    }
};

const AskUserUiContext = struct {
    spinner: *ThinkingSpinner,
    spinner_state: *SpinnerState,
    use_fullscreen: bool,
    spinner_enabled: bool,
    bottom_margin_rows: usize,
};

fn replApprovalPrompt(ctx: *anyopaque, message: []const u8) !types.ApprovalResponse {
    const ui: *ApprovalUiContext = @ptrCast(@alignCast(ctx));
    const was_active = ui.spinner.active;
    if (was_active) ui.spinner.stop();
    defer if (was_active) ui.spinner.start(ui.spinner_state, ui.use_fullscreen, ui.bottom_margin_rows, ui.spinner_enabled);

    // A private copy of the stamped call: another thread may stamp the
    // next one while this dialog is open.
    var call_args: ?[]u8 = null;
    var call_name_buf: [64]u8 = undefined;
    var call_name_len: usize = 0;
    if (ui.allocator) |a| locked: {
        ui.pending_mutex.lock(rt.io) catch break :locked;
        defer ui.pending_mutex.unlock(rt.io);
        if (ui.pending_args) |args| {
            call_args = a.dupe(u8, args) catch null;
            call_name_len = ui.pending_name_len;
            @memcpy(call_name_buf[0..call_name_len], ui.pending_name_buf[0..call_name_len]);
        }
    }
    defer if (call_args) |args| ui.allocator.?.free(args);
    const call: ?repl_overlay_mod.ApprovalCall = if (call_args) |args|
        .{ .tool_name = call_name_buf[0..call_name_len], .args = args, .cwd = ui.cwd }
    else
        null;

    const decision = if (ui.use_fullscreen) blk: {
        // No cursor while the dialog is open: it answers keys of its own and
        // has no text field, and the cursor would otherwise sit wherever the
        // last paint left it -- the end of the status line.
        writeStdoutSeq(repl_spinner_mod.CURSOR_HIDE);
        errdefer writeStdoutSeq(repl_spinner_mod.CURSOR_SHOW);
        // The call waits in the transcript with a sand bullet while the
        // dialog is open; its real block replaces the row once it runs (or
        // says why it did not).
        const pending_mark = if (call) |c|
            repl_agent_mod.showPendingToolCall(ui.spinner_state, c.tool_name, repl_overlay_mod.approvalCallDetail(c))
        else
            null;
        defer if (pending_mark) |mark| repl_agent_mod.dropPendingToolCall(ui.spinner_state, mark);
        const previous_repaint = repl_panel.setFrameRepaint(midTurnFrameRepaint(ui.spinner_state));
        defer _ = repl_panel.setFrameRepaint(previous_repaint);
        // The transcript scrolls up above the dialog, so the rows right
        // before the question stay in view instead of hiding under it.
        repl_render_mod.setDialogReservedRows(repl_overlay_mod.approvalPanelRows(message, call, ui.bottom_margin_rows, if (ui.permission_mode) |m| m.* else null));
        defer repl_render_mod.setDialogReservedRows(0);
        redrawFrameMidTurn(ui.spinner_state);
        const d = try repl_overlay_mod.runApprovalOverlayLoopWithCall(message, call, ui.bottom_margin_rows, ui.permission_mode, ui.bypass_available);
        break :blk d;
    } else blk: {
        // The dialog goes one blank row under the block above it and is
        // erased once answered; the call's own block takes its place.
        repl_inline_mod.beginTransient();
        break :blk try repl_overlay_mod.runInlineApprovalPrompt(message, call);
    };
    // Repaint with the dialog gone: the pending row and the reserved rows
    // are released by the defers above, before this frame is drawn. The
    // frame leaves the cursor in the composer, where it shows again.
    if (ui.use_fullscreen) {
        redrawFrameMidTurn(ui.spinner_state);
        writeStdoutSeq(repl_spinner_mod.CURSOR_SHOW);
    }

    return switch (decision) {
        .approve => .approve,
        .approve_always => .approve_always,
        .deny => .deny,
        .cancel => .deny,
    };
}

fn replAskUserPrompt(ctx: *anyopaque, allocator: std.mem.Allocator, question: []const u8, choices: []const []const u8) ![]u8 {
    const ui: *AskUserUiContext = @ptrCast(@alignCast(ctx));
    const was_active = ui.spinner.active;
    if (was_active) ui.spinner.stop();
    defer if (was_active) ui.spinner.start(ui.spinner_state, ui.use_fullscreen, ui.bottom_margin_rows, ui.spinner_enabled);

    if (ui.use_fullscreen) {
        const previous_repaint = repl_panel.setFrameRepaint(midTurnFrameRepaint(ui.spinner_state));
        defer _ = repl_panel.setFrameRepaint(previous_repaint);
        // As for an approval: the transcript ends above the dialog, and the
        // cursor is hidden while it is open.
        writeStdoutSeq(repl_spinner_mod.CURSOR_HIDE);
        errdefer writeStdoutSeq(repl_spinner_mod.CURSOR_SHOW);
        repl_render_mod.setDialogReservedRows(repl_overlay_mod.askUserPanelRows(question, choices, ui.bottom_margin_rows));
        redrawFrameMidTurn(ui.spinner_state);
        const answer = blk: {
            defer repl_render_mod.setDialogReservedRows(0);
            break :blk try repl_overlay_mod.runAskUserOverlayLoop(allocator, question, choices, ui.bottom_margin_rows);
        };
        redrawFrameMidTurn(ui.spinner_state);
        writeStdoutSeq(repl_spinner_mod.CURSOR_SHOW);
        return answer;
    }
    // The question is answered by typing a line: the terminal's own echo and
    // line editing come back while it is asked.
    repl_inline_mod.pauseTurnKeys();
    defer repl_inline_mod.resumeTurnKeys();
    repl_inline_mod.beginBlock();
    defer repl_inline_mod.endBlock();
    return repl_overlay_mod.runInlineAskUserPrompt(allocator, question, choices);
}

fn canUseFullScreenUi() bool {
    return repl_spinner_mod.canUseFullScreenUi();
}

fn boundedBottomMarginRows(total_rows: usize, requested: usize) usize {
    return repl_spinner_mod.boundedBottomMarginRows(total_rows, requested);
}

fn replProgressUpdate(ctx: *anyopaque, summary: []const u8) void {
    repl_agent_mod.replProgressUpdate(ctx, summary);
}

fn replEmitEditBlock(ctx: *anyopaque, path: []const u8, old_text: []const u8, new_text: []const u8, start_line: usize, success: bool) void {
    repl_agent_mod.replEmitEditBlock(ctx, path, old_text, new_text, start_line, success);
}

fn replEmitStreamChunk(ctx: *anyopaque, chunk: []const u8) void {
    repl_agent_mod.replEmitStreamChunk(ctx, chunk);
}

fn replEndStream(ctx: *anyopaque) void {
    repl_agent_mod.replEndStream(ctx);
}

fn replEmitToolOutput(ctx: *anyopaque, tool_name: []const u8, tool_detail: []const u8, output: []const u8) void {
    repl_agent_mod.replEmitToolOutput(ctx, tool_name, tool_detail, output);
}

fn replEmitDiffBlock(ctx: *anyopaque, diff_text: []const u8) void {
    repl_agent_mod.replEmitDiffBlock(ctx, diff_text);
}

fn replIsCancelled(ctx: *anyopaque) bool {
    return repl_agent_mod.replIsCancelled(ctx);
}

/// Read the global cancel reason set by the spinner's cancel handler
/// (`http_common.requestCancel`). The agent loop's abort path uses this to
/// distinguish a hard interrupt from a submit-interrupt (task 22.1).
fn replCancelReason(ctx: *anyopaque) cancel_reason_mod.CancelReason {
    _ = ctx;
    return @import("../providers/common.zig").cancelReason();
}

/// Context for the live-scroll redraw hook. Stores pointers to the
/// main-thread state the spinner thread needs to re-render the
/// transcript window when a scroll event arrives during thinking.
///
/// Lifetime: owned by the main REPL loop, reused across turns. The
/// spinner thread holds a `*anyopaque` copy via SpinnerState and
/// calls `liveScrollRedraw` below to trigger the redraw.
///
/// The callback renders into a scratch buffer first and then
/// emits the bytes via posix.write, which sidesteps the usual
/// `writer: anytype` plumbing (we can't store an `anytype` writer
/// in a struct). The buffer lives in the main REPL scope so the
/// callback never allocates in the hot path.
const LiveScrollContext = struct {
    transcript: *const UiTranscript,
    scroll_offset: *usize,
    allocator: std.mem.Allocator,
    options: *const Options,
    mode: *SessionMode,
    hint_buf: *[320]u8,
    hint_len: *usize,
    use_fullscreen: bool,
    write_mutex: *std.Io.Mutex,
    spinner_state: *SpinnerState,
    scratch: *std_io.StringBuilder,
    /// The transcript's height, and the width it was laid out at, when the
    /// last frame of this turn was painted.
    painted_rows: usize = 0,
    painted_cols: usize = 0,
};

/// The scroll offset (rows up from the end) that keeps the same text on
/// screen after the transcript went from `old_rows` to `new_rows`, never past
/// its top. At the end (0) the view keeps following new text.
fn anchoredScrollOffset(offset: usize, old_rows: usize, new_rows: usize, max_off: usize) usize {
    if (offset == 0) return 0;
    const kept = if (new_rows >= old_rows) offset + (new_rows - old_rows) else @max(1, offset -| (old_rows - new_rows));
    return @min(kept, max_off);
}

/// LiveRedrawCallback implementation: apply the scroll delta to the
/// caller's scroll_offset, then redraw the whole transcript via
/// renderFullScreen. We serialize against the spinner's stdout
/// writes with write_mutex so the live redraw and the spinner's
/// status line don't interleave mid-frame.
///
/// NOTE on the "double-apply" fix: previously this function updated
/// `scroll_offset` directly while the spinner's scroll_offset_delta
/// atomic was also accumulating the same delta. When the turn ended,
/// the post-turn code in `run()` re-applied scroll_offset_delta on
/// top of the live-updated scroll_offset, effectively scrolling
/// twice. We now clear scroll_offset_delta to zero at the tail of
/// this function so the post-turn apply is a no-op.
fn liveScrollRedraw(ctx: *anyopaque, delta: i32) void {
    const lsc: *LiveScrollContext = @ptrCast(@alignCast(ctx));
    if (!lsc.use_fullscreen) return;

    // Debug trace (opt-in via ZCODE_DEBUG_SCROLL=1). Dumps to stderr
    // so it doesn't interfere with terminal output on stdout. Used
    // when diagnosing "smooth scroll doesn't work" reports.
    const trace = @import("../core/env.zig").getenv("ZCODE_DEBUG_SCROLL") != null;
    if (trace) {
        var trace_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&trace_buf, "[scroll] delta={d} before_offset={d}\n", .{ delta, lsc.scroll_offset.* }) catch "";
        _ = std.c.write(std.Io.File.stderr().handle, (msg).ptr, (msg).len);
    }

    lsc.write_mutex.lockUncancelable(rt.io);
    defer lsc.write_mutex.unlock(rt.io);

    // Apply the delta. Positive = user scrolled UP (see older
    // content); negative = scrolled DOWN. Saturating arithmetic so
    // we can't underflow past zero at the "live" boundary.
    if (delta > 0) {
        lsc.scroll_offset.* +|= @intCast(delta);
    } else if (delta < 0) {
        lsc.scroll_offset.* -|= @as(usize, @intCast(-delta));
    }

    // Someone reading further up stays where they are while the reply grows
    // under them, and the offset stops at the top: counting past it would
    // make the same number of wheel steps down do nothing.
    {
        const cols = terminalCols();
        const max_off = maxScrollOffset(lsc.transcript, terminalRows(), cols, lsc.options.*);
        const total = repl_render_mod.transcriptVisualRows(lsc.transcript, cols, lsc.options.*);
        const before = if (lsc.painted_cols == cols and lsc.painted_rows > 0) lsc.painted_rows else total;
        lsc.scroll_offset.* = anchoredScrollOffset(lsc.scroll_offset.*, before, total, max_off);
        lsc.painted_rows = total;
        lsc.painted_cols = cols;
    }

    // Clear the spinner's delta so the post-turn apply is a no-op.
    // The caller now owns the offset state entirely.
    lsc.spinner_state.scroll_offset_delta.store(0, .release);

    // Render into a retained buffer so live wheel bursts do not
    // allocate on every frame.
    lsc.scratch.clearRetainingCapacity();
    const adapter = lsc.scratch.writer();
    repl_render_mod.renderFullScreen(
        adapter,
        lsc.transcript,
        false, // show_prompt -- we're mid-turn, no prompt shown
        "",
        lsc.scroll_offset.*,
        lsc.hint_buf.*[0..lsc.hint_len.*],
        lsc.mode.*,
        lsc.options.*,
    ) catch |err| {
        if (trace) {
            var trace_buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&trace_buf, "[scroll] render failed: {s}\n", .{@errorName(err)}) catch "";
            _ = std.c.write(std.Io.File.stderr().handle, (msg).ptr, (msg).len);
        }
        return;
    };

    // While the working indicator runs, the frame ends with it: the indicator
    // row, what has been typed ahead on the composer row and the cursor after
    // it, inside the same synchronized update. Painted afterwards, as a write
    // of its own, every repaint showed an empty composer for a moment.
    if (lsc.spinner_state.indicator_active.load(.acquire)) {
        var indicator_buf: [2048]u8 = undefined;
        var iw = std.Io.Writer.fixed(&indicator_buf);
        if (repl_spinner_mod.writeIndicatorLocked(lsc.spinner_state, &iw)) |_| {
            const frame = lsc.scratch.items();
            const sync_end = terminal_caps_mod.ESU;
            const closed = std.mem.endsWith(u8, frame, sync_end);
            if (closed) lsc.scratch.shrinkRetainingCapacity(frame.len - sync_end.len);
            lsc.scratch.appendSlice(iw.buffered()) catch {};
            if (closed) lsc.scratch.appendSlice(sync_end) catch {};
        } else |_| {}
    }

    if (trace) {
        var trace_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&trace_buf, "[scroll] rendered {d} bytes, writing\n", .{lsc.scratch.items().len}) catch "";
        _ = std.c.write(std.Io.File.stderr().handle, (msg).ptr, (msg).len);
    }

    // Full write-all loop: posix.write can return a short write on
    // large buffers, so we must loop until every byte is flushed
    // (or we hit a real error). A silent short-write would leave a
    // half-rendered frame on screen.
    const fd = std.Io.File.stdout().handle;
    var written: usize = 0;
    const data = lsc.scratch.items();
    while (written < data.len) {
        const slice = data[written..];
        const n = std.c.write(fd, slice.ptr, slice.len);
        if (n < 0) {
            if (trace) {
                var trace_buf: [160]u8 = undefined;
                const msg = std.fmt.bufPrint(&trace_buf, "[scroll] write failed\n", .{}) catch "";
                _ = std.c.write(std.Io.File.stderr().handle, msg.ptr, msg.len);
            }
            return;
        }
        const consumed: usize = @intCast(n);
        if (consumed == 0) break;
        written += consumed;
    }
}

fn deriveThinkingTopicTitle(summary: []const u8, out: *[96]u8) []const u8 {
    return repl_spinner_mod.deriveThinkingTopicTitle(summary, out);
}

fn terminalRows() usize {
    return repl_spinner_mod.terminalRows();
}

fn terminalCols() usize {
    return repl_spinner_mod.terminalCols();
}

pub fn modeLabel(mode: SessionMode) []const u8 {
    return switch (mode) {
        .execution => "execution",
        .planning => "planning",
        .brainstorm => "brainstorm",
        .review => "review",
    };
}

fn togglePrimaryMode(mode: SessionMode) SessionMode {
    return switch (mode) {
        .execution => .planning,
        .planning => .brainstorm,
        .brainstorm => .execution,
        .review => .execution,
    };
}

/// How long after a first Ctrl+D a second one still counts as the
/// confirmation. "The first press shows a confirmation hint and a second press
/// within 800ms exits" (code.claude.com/docs/en/interactive-mode).
const eof_confirm_window_ms: i64 = 800;

/// What one Ctrl+D press does at the composer.
const EofAction = enum {
    /// The prompt has text: "When the prompt has text, `Ctrl+D` deletes the
    /// character after the cursor instead."
    delete_forward,
    /// Empty prompt, nothing pending: show the confirmation hint.
    confirm,
    /// Empty prompt, a press already pending inside the window: leave.
    exit,
};

/// Decide a Ctrl+D press. Pure, so the rule is a thing a test can ask rather
/// than an arm of a thousand-line switch.
///
/// Ctrl+D used to be mapped onto the same `.interrupt` event as Ctrl+C, so it
/// inherited Ctrl+C's rule -- "the first press clears the prompt input and a
/// second press exits" with zcode's three-press counter on top -- and an empty
/// prompt needed THREE Ctrl+Ds to leave. The two keys are documented
/// separately and differently, so they get separate events; Ctrl+C's counter
/// is untouched by this.
fn eofActionFor(input_len: usize, pending_since_ms: ?i64, now_ms: i64) EofAction {
    if (input_len > 0) return .delete_forward;
    if (pending_since_ms) |since| {
        if (now_ms >= since and now_ms - since <= eof_confirm_window_ms) return .exit;
    }
    return .confirm;
}

/// True when Shift+Tab at the idle composer cycles the documented PERMISSION
/// modes rather than zcode's own execution/planning session modes.
///
/// "Shift+Tab ... Cycle permission modes | Cycle through `default` (labeled
/// Manual in the mode indicator), `acceptEdits`, and `plan`, then
/// `bypassPermissions` and `auto` where available"
/// (code.claude.com/docs/en/interactive-mode).
///
/// `isDecidableModeName` is the right predicate because it is exactly "a mode
/// `permission_decision.decide` resolves", which is what the cycle moves
/// between. `isReferenceModeName` answers a narrower question -- "did the
/// caller name a reference mode EXPLICITLY?" -- and deliberately excludes
/// `default`, so using it here left the first stop of the cycle out of the
/// cycle. zcode's legacy `tiered-auto` / `manual` / `strict` are not decidable
/// mode names and keep the session-mode toggle, which `/mode <name>` also
/// reaches.
///
/// Named rather than inlined so it is a thing a test can ask instead of an
/// expression a test can only re-type.
fn permissionModeCycleActive(approval_mode: []const u8) bool {
    return permission_decision.isDecidableModeName(approval_mode);
}

fn parseModeName(text: []const u8) ?SessionMode {
    if (std.mem.eql(u8, text, "execution")) return .execution;
    if (std.mem.eql(u8, text, "planning")) return .planning;
    if (std.mem.eql(u8, text, "brainstorm")) return .brainstorm;
    if (std.mem.eql(u8, text, "review")) return .review;
    return null;
}

/// P3 (PRD #534): push a live permission-mode change from the REPL into the
/// runtime via the Handler command boundary. The runtime updates
/// permission_mode_override (the gate reads it) and runs transitionPermissionMode
/// (strip dangerous Bash allow rules on plan entry, restore on exit). The REPL
/// reaches the runtime only across this opaque callback, mirroring how
/// `__yolo_on`/`__consume_requested_mode` thread other REPL->runtime state.
///
/// Returns null when the runtime took the mode, or its refusal text (owned by
/// the caller) when a managed lock or the bypass kill switch forbids it. The
/// caller must then keep showing the mode that is really in force.
fn pushPermissionModeToRuntime(handler: Handler, allocator: std.mem.Allocator, mode: permission_decision.Mode) ?[]u8 {
    const cmd_cb = handler.command orelse return null;
    var cmd_buf: [64]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "__set_permission_mode {s}", .{permission_decision.modeToString(mode)}) catch return null;
    return cmd_cb(handler.ctx, allocator, cmd) catch null;
}

const ModeChange = struct {
    mode: permission_decision.Mode,
    /// Why the wanted mode was not taken; owned, null when it was.
    refusal: ?[]u8 = null,
};

/// Shift+Tab: move to the next mode the runtime accepts. A refused mode is
/// skipped rather than retried, so a managed lock on one mode does not stop
/// the cycle from reaching the ones after it. When nothing else is accepted
/// the mode stays and the refusal says why.
fn cyclePermissionMode(handler: Handler, allocator: std.mem.Allocator, current: permission_decision.Mode, bypass_available: bool) ModeChange {
    const permission_mode_cycle = @import("../core/permission_mode_cycle.zig");
    var refusal: ?[]u8 = null;
    var candidate = current;
    for (0..std.enums.values(permission_decision.Mode).len) |_| {
        candidate = permission_mode_cycle.getNext(candidate, bypass_available);
        if (candidate == current) break;
        const reply = pushPermissionModeToRuntime(handler, allocator, candidate);
        if (reply == null) {
            if (refusal) |r| allocator.free(r);
            return .{ .mode = candidate };
        }
        if (refusal) |r| allocator.free(r);
        refusal = reply;
    }
    return .{ .mode = current, .refusal = refusal };
}

/// Move to `wanted`, or to `fallback` when the runtime refuses it.
fn requestPermissionMode(handler: Handler, allocator: std.mem.Allocator, wanted: permission_decision.Mode, fallback: permission_decision.Mode) ModeChange {
    const refusal = pushPermissionModeToRuntime(handler, allocator, wanted) orelse return .{ .mode = wanted };
    if (pushPermissionModeToRuntime(handler, allocator, fallback)) |second| allocator.free(second);
    return .{ .mode = fallback, .refusal = refusal };
}

fn applyThemeSelection(options: *Options, setting: ui_theme.ThemeSetting) void {
    options.theme_setting = setting;
    // Same depth rule as at startup (session_mgmt.replOptionsFromConfig): a
    // truecolor theme picked on a 256- or 16-colour terminal (tmux) renders
    // with its 16-colour counterpart, or its backgrounds would not survive.
    const color_level = @import("../core/color_level.zig");
    options.theme = color_level.applyLevelToTheme(ui_theme.resolveSetting(setting), color_level.resolveFromEnv());
    repl_panel.setActiveStyle(.fromOptions(options.*));
}

fn applyThemeCommandSideEffects(options: *Options, command: []const u8) void {
    if (std.mem.startsWith(u8, command, "/theme syntax ")) {
        const arg = std.mem.trim(u8, command["/theme syntax ".len..], " \t");
        if (std.mem.eql(u8, arg, "on")) {
            options.highlight_code_blocks = true;
        } else if (std.mem.eql(u8, arg, "off")) {
            options.highlight_code_blocks = false;
        }
        return;
    }

    if (std.mem.startsWith(u8, command, "/theme ")) {
        const arg = std.mem.trim(u8, command["/theme ".len..], " \t");
        if (ui_theme.parseThemeSetting(arg)) |setting| {
            applyThemeSelection(options, setting);
        }
    }
}

fn applyBriefCommandSideEffects(options: *Options, command: []const u8) void {
    if (std.mem.eql(u8, command, "/brief")) {
        options.brief_mode = !options.brief_mode;
        return;
    }
    if (!std.mem.startsWith(u8, command, "/brief ")) return;

    const arg = std.mem.trim(u8, command["/brief ".len..], " \t");
    if (std.mem.eql(u8, arg, "on")) {
        options.brief_mode = true;
    } else if (std.mem.eql(u8, arg, "off")) {
        options.brief_mode = false;
    }
}

fn applyVimCommandSideEffects(options: *Options, command: []const u8) void {
    if (std.mem.eql(u8, command, "/vim")) {
        options.vim_mode_enabled = !options.vim_mode_enabled;
    } else if (std.mem.startsWith(u8, command, "/vim ")) {
        const arg = std.mem.trim(u8, command["/vim ".len..], " \t");
        if (std.mem.eql(u8, arg, "on")) {
            options.vim_mode_enabled = true;
        } else if (std.mem.eql(u8, arg, "off")) {
            options.vim_mode_enabled = false;
        }
    }
    options.input_mode_label = if (options.vim_mode_enabled) "VIM INSERT" else "";
}

fn applyUiCommandSideEffects(options: *Options, command: []const u8) void {
    applyThemeCommandSideEffects(options, command);
    applyBriefCommandSideEffects(options, command);
    applyVimCommandSideEffects(options, command);
}

// ── misc-utils-14: ultraplan keyword auto-routing ──
// Reference: claude-clone src/utils/ultraplan/keyword.ts and
// src/utils/processUserInput/processUserInput.ts:455-493. When interactive,
// non-slash input contains a standalone "ultraplan" token (not inside quotes
// or a path-like context), the turn is rewritten ("ultraplan" -> "plan") and
// routed through the existing /ultraplan handler.

const ULTRAPLAN_KEYWORD = "ultraplan";

const UltraplanTrigger = struct {
    start: usize,
    end: usize,
};

fn isKeywordWordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

// Find the first standalone "ultraplan" token that should trigger auto-routing.
// Conservatively skips occurrences that are clearly not a launch directive:
//   - text starting with "/" (slash-command input is handled elsewhere)
//   - inside backticks, double quotes, or square brackets (paste placeholders)
//   - immediately preceded or followed by "/", "\\", or "-" (path/identifier)
//   - followed by "." + word char (file extension like ultraplan.ts)
//   - followed by "?" (a question about the feature, not a directive)
// Matching is case-insensitive and requires a word boundary on both sides so
// "ultraplanner" does not trigger. We operate on ASCII bytes, consistent with
// the rest of repl.zig.
fn findUltraplanTrigger(text: []const u8) ?UltraplanTrigger {
    if (text.len == 0) return null;
    if (text[0] == '/') return null;

    var i: usize = 0;
    while (i + ULTRAPLAN_KEYWORD.len <= text.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(text[i .. i + ULTRAPLAN_KEYWORD.len], ULTRAPLAN_KEYWORD)) continue;

        const start = i;
        const end = i + ULTRAPLAN_KEYWORD.len;

        // Word-boundary check: neither the byte before nor after may be a
        // word character (so "ultraplanner"/"xultraplan" do not match).
        if (start > 0 and isKeywordWordByte(text[start - 1])) continue;
        if (end < text.len and isKeywordWordByte(text[end])) continue;

        // Path / identifier context.
        const before: ?u8 = if (start > 0) text[start - 1] else null;
        const after: ?u8 = if (end < text.len) text[end] else null;
        if (before) |b| {
            if (b == '/' or b == '\\' or b == '-') continue;
        }
        if (after) |a| {
            if (a == '/' or a == '\\' or a == '-' or a == '?') continue;
            // file-extension-like: ultraplan.ts
            if (a == '.' and end + 1 < text.len and isKeywordWordByte(text[end + 1])) continue;
        }

        // Quote / bracket context: skip if the match starts inside a paired
        // backtick, double-quote, or square-bracket region opened before it.
        if (isInsideQuoteOrBracket(text, start)) continue;

        return .{ .start = start, .end = end };
    }
    return null;
}

// Returns true when byte index `pos` falls inside an unbalanced paired region
// (backticks, double quotes, or square brackets) opened earlier in the text.
fn isInsideQuoteOrBracket(text: []const u8, pos: usize) bool {
    var open_backtick = false;
    var open_dquote = false;
    var bracket_depth: usize = 0;
    var i: usize = 0;
    while (i < pos) : (i += 1) {
        const ch = text[i];
        switch (ch) {
            '`' => if (!open_dquote and bracket_depth == 0) {
                open_backtick = !open_backtick;
            },
            '"' => if (!open_backtick and bracket_depth == 0) {
                open_dquote = !open_dquote;
            },
            '[' => if (!open_backtick and !open_dquote) {
                bracket_depth += 1;
            },
            ']' => if (!open_backtick and !open_dquote and bracket_depth > 0) {
                bracket_depth -= 1;
            },
            else => {},
        }
    }
    return open_backtick or open_dquote or bracket_depth > 0;
}

fn hasUltraplanKeyword(text: []const u8) bool {
    return findUltraplanTrigger(text) != null;
}

// Replace the first triggerable "ultraplan" token with "plan", preserving the
// casing of the trailing "plan" suffix the user typed. Returns a freshly
// allocated copy the caller owns. When there is no trigger, returns a dupe of
// the original text (so the caller can free uniformly).
fn replaceUltraplanKeyword(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const trigger = findUltraplanTrigger(text) orelse return allocator.dupe(u8, text);
    // "ultraplan" -> drop the leading "ultra", keep "plan" with the original
    // casing of those 4 bytes (offset 5..9 within the matched token).
    const suffix_start = trigger.start + "ultra".len;
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try out.writer().writeAll(text[0..trigger.start]);
    try out.writer().writeAll(text[suffix_start..trigger.end]);
    try out.writer().writeAll(text[trigger.end..]);
    return out.toOwnedSlice();
}

const PlanAction = repl_overlay_mod.PlanAction;
const GlobalSearchData = repl_overlay_mod.GlobalSearchData;
const GlobalSearchResult = repl_overlay_mod.GlobalSearchResult;
const HistorySearchData = repl_overlay_mod.HistorySearchData;
const CommandPaletteData = repl_overlay_mod.CommandPaletteData;
const CommandPaletteItem = repl_overlay_mod.CommandPaletteItem;
const RuntimePanelData = repl_overlay_mod.RuntimePanelData;
const ModelPickerData = repl_overlay_mod.ModelPickerData;
const QuickOpenData = repl_overlay_mod.QuickOpenData;
const QuickOpenResult = repl_overlay_mod.QuickOpenResult;
const SessionSwitcherData = repl_overlay_mod.SessionSwitcherData;
const MessageSelectorData = repl_overlay_mod.MessageSelectorData;
const MessageActionsData = repl_overlay_mod.MessageActionsData;
const MessageActionsItem = repl_overlay_mod.MessageActionsItem;
const MessageActionsItemKind = repl_overlay_mod.MessageActionsItemKind;
const MessageActionsResult = repl_overlay_mod.MessageActionsResult;
const StylePickerData = repl_overlay_mod.StylePickerData;
const TodoOverlayData = repl_overlay_mod.TodoOverlayData;
const ThemePickerData = repl_overlay_mod.ThemePickerData;
const ThemePickerResult = repl_overlay_mod.ThemePickerResult;

fn parsePlanAction(text: []const u8) ?PlanAction {
    return repl_overlay_mod.parsePlanAction(text);
}

fn parseModelPickerData(allocator: std.mem.Allocator, payload: []const u8) !ModelPickerData {
    return repl_overlay_mod.parseModelPickerData(allocator, payload);
}

fn parseMessageSelectorData(allocator: std.mem.Allocator, payload: []const u8) !MessageSelectorData {
    return repl_overlay_mod.parseMessageSelectorData(allocator, payload);
}

fn runModelPickerOverlayLoop(data: ModelPickerData, bottom_margin_rows: usize) !?usize {
    return repl_overlay_mod.runModelPickerOverlayLoop(data, bottom_margin_rows, null);
}

fn runModelPickerOverlayLoopWithBindings(data: ModelPickerData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?usize {
    return repl_overlay_mod.runModelPickerOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runHistorySearchOverlayLoop(data: HistorySearchData, bottom_margin_rows: usize) !?usize {
    return repl_overlay_mod.runHistorySearchOverlayLoop(data, bottom_margin_rows, null);
}

fn runHistorySearchOverlayLoopWithBindings(data: HistorySearchData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?usize {
    return repl_overlay_mod.runHistorySearchOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runCommandPaletteOverlayLoopWithBindings(data: CommandPaletteData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?usize {
    return repl_overlay_mod.runCommandPaletteOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runRuntimePanelOverlayLoopWithBindings(data: RuntimePanelData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?usize {
    return repl_overlay_mod.runRuntimePanelOverlayLoop(data, bottom_margin_rows, bindings);
}

fn parseSessionSwitcherData(allocator: std.mem.Allocator, payload: []const u8) !SessionSwitcherData {
    return repl_overlay_mod.parseSessionSwitcherData(allocator, payload);
}

fn runSessionSwitcherOverlayLoopWithBindings(data: SessionSwitcherData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?usize {
    return repl_overlay_mod.runSessionSwitcherOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runGlobalSearchOverlayLoop(data: GlobalSearchData, bottom_margin_rows: usize) !?GlobalSearchResult {
    return repl_overlay_mod.runGlobalSearchOverlayLoop(data, bottom_margin_rows, null);
}

fn runGlobalSearchOverlayLoopWithBindings(data: GlobalSearchData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?GlobalSearchResult {
    return repl_overlay_mod.runGlobalSearchOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runQuickOpenOverlayLoop(data: QuickOpenData, bottom_margin_rows: usize) !?QuickOpenResult {
    return repl_overlay_mod.runQuickOpenOverlayLoop(data, bottom_margin_rows, null);
}

fn runQuickOpenOverlayLoopWithBindings(data: QuickOpenData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?QuickOpenResult {
    return repl_overlay_mod.runQuickOpenOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runMessageActionsOverlayLoop(data: MessageActionsData, bottom_margin_rows: usize) !?MessageActionsResult {
    return repl_overlay_mod.runMessageActionsOverlayLoop(data, bottom_margin_rows, null);
}

fn runMessageSelectorOverlayLoop(data: MessageSelectorData, bottom_margin_rows: usize) !?usize {
    return repl_overlay_mod.runMessageSelectorOverlayLoop(data, bottom_margin_rows, null);
}

fn runMessageSelectorOverlayLoopWithBindings(data: MessageSelectorData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?usize {
    return repl_overlay_mod.runMessageSelectorOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runMessageActionsOverlayLoopWithBindings(data: MessageActionsData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?MessageActionsResult {
    return repl_overlay_mod.runMessageActionsOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runThemePickerOverlayLoop(data: ThemePickerData, bottom_margin_rows: usize) !?ThemePickerResult {
    return repl_overlay_mod.runThemePickerOverlayLoop(data, bottom_margin_rows, null);
}

fn runThemePickerOverlayLoopWithBindings(data: ThemePickerData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?ThemePickerResult {
    return repl_overlay_mod.runThemePickerOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runTodoOverlayLoop(data: TodoOverlayData, bottom_margin_rows: usize) !void {
    return repl_overlay_mod.runTodoOverlayLoop(data, bottom_margin_rows);
}

fn runStylePickerOverlayLoop(data: StylePickerData, bottom_margin_rows: usize) !?usize {
    return repl_overlay_mod.runStylePickerOverlayLoop(data, bottom_margin_rows, null);
}

fn runStylePickerOverlayLoopWithBindings(data: StylePickerData, bottom_margin_rows: usize, bindings: ?*const keybindings_mod.RuntimeKeybindings) !?usize {
    return repl_overlay_mod.runStylePickerOverlayLoop(data, bottom_margin_rows, bindings);
}

fn runInlinePlanReviewPrompt(plan_path: []const u8) !PlanAction {
    return repl_overlay_mod.runInlinePlanReviewPrompt(plan_path);
}

fn runPlanReviewOverlayLoop(plan_path: []const u8, bottom_margin_rows: usize) !PlanAction {
    return repl_overlay_mod.runPlanReviewOverlayLoop(plan_path, bottom_margin_rows);
}

fn appendCommandPaletteItem(
    items: *std.array_list.Managed(CommandPaletteItem),
    allocator: std.mem.Allocator,
    id: []const u8,
    title: []const u8,
    detail: []const u8,
    shortcut: []const u8,
    category: []const u8,
    state: []const u8,
) !void {
    const owned_id = try allocator.dupe(u8, id);
    errdefer allocator.free(owned_id);
    const owned_title = try allocator.dupe(u8, title);
    errdefer allocator.free(owned_title);
    const owned_detail = try allocator.dupe(u8, detail);
    errdefer allocator.free(owned_detail);
    const owned_shortcut = try allocator.dupe(u8, shortcut);
    errdefer allocator.free(owned_shortcut);
    const owned_category = try allocator.dupe(u8, category);
    errdefer allocator.free(owned_category);
    const owned_state = try allocator.dupe(u8, state);
    errdefer allocator.free(owned_state);

    try items.append(.{
        .id = owned_id,
        .title = owned_title,
        .detail = owned_detail,
        .shortcut = owned_shortcut,
        .category = owned_category,
        .state = owned_state,
    });
}

fn allocLeaderShortcut(allocator: std.mem.Allocator, leader_key: []const u8, suffix: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s} {s}", .{ leader_key, suffix });
}

fn appendLeaderCommandPaletteItem(
    items: *std.array_list.Managed(CommandPaletteItem),
    allocator: std.mem.Allocator,
    leader_key: []const u8,
    suffix: []const u8,
    id: []const u8,
    title: []const u8,
    detail: []const u8,
    category: []const u8,
    state: []const u8,
) !void {
    const shortcut = try allocLeaderShortcut(allocator, leader_key, suffix);
    defer allocator.free(shortcut);
    try appendCommandPaletteItem(items, allocator, id, title, detail, shortcut, category, state);
}

fn boolState(value: bool) []const u8 {
    return if (value) "on" else "off";
}

fn dynamicAgentName(options: Options) []const u8 {
    if (options.status_dynamic_provider) |provider| {
        return provider.get(provider.ctx).agent_name;
    }
    return options.status_agent_name;
}

fn dynamicCircuitState(options: Options) []const u8 {
    if (options.status_dynamic_provider) |provider| {
        return provider.get(provider.ctx).circuit_state;
    }
    return options.status_circuit_state;
}

fn leaderHintBuf(buf: []u8, leader_key: []const u8, suffix: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {s}", .{ leader_key, suffix }) catch leader_key;
}

fn runSlashCommandUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: Options,
    handler: Handler,
    command: []const u8,
    fallback_text: []const u8,
) !void {
    const cmd_cb = handler.command orelse return;
    const maybe_output = cmd_cb(handler.ctx, allocator, command) catch |err| {
        var err_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
        try transcript.appendLine(allocator, msg);
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };

    repl_agent_mod.separateTranscriptBlock(transcript, allocator);
    if (maybe_output) |output| {
        defer allocator.free(output);
        if (isResumedAnswer(command, output)) {
            try showResumedSession(allocator, transcript, &options, handler);
        } else {
            try transcript.appendText(allocator, output);
        }
    } else {
        try transcript.appendLine(allocator, fallback_text);
    }
    try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
}

/// A slash command's answer, as a block of its own under the echo (the
/// answer's shape is `core/answer_text.zig`'s). A command that hands the
/// model a prompt (/init, /review) answers with the model's reply, so that
/// one is shown the way a reply is.
fn appendSlashCommandOutput(allocator: std.mem.Allocator, transcript: *UiTranscript, command: []const u8, output: []const u8) !void {
    if (isModelReplyCommand(command)) return appendAssistantTranscriptOutput(allocator, transcript, output);
    repl_agent_mod.separateTranscriptBlock(transcript, allocator);
    try transcript.appendText(allocator, std.mem.trimEnd(u8, output, "\r\n"));
}

fn isModelReplyCommand(command: []const u8) bool {
    return std.mem.eql(u8, command, "/init") or std.mem.eql(u8, command, "/review") or
        std.mem.startsWith(u8, command, "/review ") or
        // /statusline hands the model a prompt too, and answers with its reply.
        std.mem.eql(u8, command, "/statusline") or std.mem.startsWith(u8, command, "/statusline ");
}

test "commands that answer with the model's reply" {
    try std.testing.expect(isModelReplyCommand("/statusline"));
    try std.testing.expect(isModelReplyCommand("/statusline show the branch"));
    try std.testing.expect(isModelReplyCommand("/review"));
    try std.testing.expect(!isModelReplyCommand("/status"));
}

/// A short answer of the `core/answer_text.zig` shape -- a title and notes
/// -- as a block of its own in the transcript.
fn appendAnswerNotes(allocator: std.mem.Allocator, transcript: *UiTranscript, title: []const u8, notes: []const []const u8) !void {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    const w = buf.writer();
    try answer_text_mod.title(w, title);
    for (notes) |n| try answer_text_mod.note(w, n);
    repl_agent_mod.separateTranscriptBlock(transcript, allocator);
    try transcript.appendText(allocator, std.mem.trimEnd(u8, buf.items(), "\n"));
}

fn enterAltScreen(writer: anytype) !void {
    return repl_render_mod.enterAltScreen(writer);
}

fn leaveAltScreen(writer: anytype) !void {
    return repl_render_mod.leaveAltScreen(writer);
}

/// commands-12: writes "(leave the alt screen, if `use_fullscreen`) then
/// (the command's own output)", in that order. `leaveAltScreen` emits
/// `\x1b[?1049l`, which tells the terminal to discard the alt-screen buffer
/// and restore the one underneath it -- so anything written to `writer`
/// BEFORE that escape (the order `/background`/`/bg` used before this fix)
/// is content the terminal throws away along with the rest of the alt
/// screen, and never actually becomes visible. `/exit` has always gotten
/// this order right; this is a pure writer-in/writer-out extraction of the
/// same shape so the ordering invariant is unit-testable without a real
/// TTY (`use_fullscreen`'s own detection requires one).
fn writeAltScreenThenOutput(writer: anytype, use_fullscreen: bool, output: ?[]const u8) !void {
    if (use_fullscreen) try leaveAltScreen(writer);
    if (output) |o| {
        try writer.writeAll(o);
        if (!std.mem.endsWith(u8, o, "\n")) try writer.writeByte('\n');
    }
}

// A test build never analyses `runRepl`, so a module this file reaches ONLY
// from inside that function is never pulled into the test binary and its own
// tests are silently not collected -- they neither pass nor fail, they are
// absent. `repl_suspend.zig` was in exactly that position: its four tests had
// never run. Referencing the module here puts them back in the binary.
test {
    _ = repl_suspend_mod;
    // The editor hand-off and the three places that start an editor from
    // here are reached the same way.
    _ = repl_external_editor_mod;
    _ = repl_prompt_editor_mod;
    _ = repl_quick_open_mod;
}

test "writeAltScreenThenOutput leaves the alt screen before writing output (commands-12)" {
    var out = std_io.StringBuilder.init(std.testing.allocator);
    defer out.deinit();

    try writeAltScreenThenOutput(out.writer(), true, "started background session\tpid=123\n");

    const bytes = out.items();
    // The alt-screen-leave escape must appear, and it must come BEFORE the
    // command's own output text -- otherwise the terminal has already
    // discarded the alt-screen buffer by the time the hint would land in
    // it, and the user never sees it (the bug this test guards against).
    const leave_idx = std.mem.indexOf(u8, bytes, "\x1b[?1049l") orelse return error.TestUnexpectedResult;
    const output_idx = std.mem.indexOf(u8, bytes, "started background session") orelse return error.TestUnexpectedResult;
    try std.testing.expect(leave_idx < output_idx);
}

test "output after leaving the alt screen starts at column 0 of a cleared line" {
    // The farewell after /exit used to start wherever the terminal left the
    // cursor; one that does not restore it put "G" in the last column of the
    // status row and "oodbye." on the next.
    var out = std_io.StringBuilder.init(std.testing.allocator);
    defer out.deinit();
    try writeAltScreenThenOutput(out.writer(), true, "Goodbye.\n");
    try std.testing.expect(std.mem.endsWith(u8, out.items(), "\x1b[?1049l\r\x1b[KGoodbye.\n"));
}

test "writeAltScreenThenOutput writes nothing extra when not in fullscreen" {
    var out = std_io.StringBuilder.init(std.testing.allocator);
    defer out.deinit();

    try writeAltScreenThenOutput(out.writer(), false, "hello\n");
    try std.testing.expectEqualStrings("hello\n", out.items());
}

fn appendInputLine(allocator: std.mem.Allocator, transcript: *UiTranscript, prompt_label: []const u8, line: []const u8, legacy_transcript: bool) !void {
    try appendTranscriptDivider(allocator, transcript, "You");
    if (legacy_transcript) {
        var buf: [16 * 1024]u8 = undefined;
        const rendered = formatInputPreview(prompt_label, line, &buf);
        try transcript.appendLine(allocator, rendered);
        return;
    }
    // r4-transcript-01: echo the raw prompt text bounded by user-block
    // markers instead of baking a literal "> " prefix into the transcript
    // line -- the renderer draws the pointer itself (repl_render.zig's
    // renderUserWrappedLineRows), so a prompt that happens to start with
    // "> " text of its own is never misread as a markdown blockquote by
    // the general transcript renderer (the bug this gap replaces).
    try transcript.appendLine(allocator, repl_render_mod.transcriptUserBlockStartMarker());
    try transcript.appendText(allocator, line);
    try transcript.appendLine(allocator, repl_render_mod.transcriptUserBlockEndMarker());
}

/// The transcript a resumed conversation is written to.
const ReplayTarget = struct {
    allocator: std.mem.Allocator,
    transcript: *UiTranscript,
    options: *const Options,

    fn user(ctx: *anyopaque, text: []const u8) void {
        const self: *ReplayTarget = @ptrCast(@alignCast(ctx));
        const typed = typedPromptText(text);
        if (typed.len == 0) return;
        repl_agent_mod.separateTranscriptBlock(self.transcript, self.allocator);
        appendInputLine(self.allocator, self.transcript, self.options.prompt_label, typed, self.options.ui_legacy_transcript) catch {};
        repl_agent_mod.separateTranscriptBlock(self.transcript, self.allocator);
    }

    fn assistant(ctx: *anyopaque, text: []const u8) void {
        const self: *ReplayTarget = @ptrCast(@alignCast(ctx));
        repl_agent_mod.separateTranscriptBlock(self.transcript, self.allocator);
        appendAssistantTranscriptOutput(self.allocator, self.transcript, text) catch {};
    }
};

/// What the person typed, out of a stored user turn. zcode puts the contents
/// of @-mentioned files and its own notes for the model in front of their
/// words (`core/at_file_refs.zig`), and sometimes a note behind them; a turn
/// that is only such a note has nothing of theirs.
fn typedPromptText(stored: []const u8) []const u8 {
    var text = std.mem.trim(u8, stored, " \t\r\n");
    const wrappers = [_]struct { open: []const u8, close: []const u8 }{
        .{ .open = "<file path=\"", .close = "</file>" },
        .{ .open = "<system-reminder", .close = "</system-reminder>" },
        .{ .open = "<task-notification", .close = "</task-notification>" },
        .{ .open = "<local-command", .close = ">\n\n" },
    };
    strip: while (true) {
        for (wrappers) |w| {
            if (!std.mem.startsWith(u8, text, w.open)) continue;
            const end = std.mem.find(u8, text, w.close) orelse return "";
            text = std.mem.trimStart(u8, text[end + w.close.len ..], " \t\r\n");
            continue :strip;
        }
        break;
    }
    if (std.mem.find(u8, text, "\n<system-reminder")) |at| text = std.mem.trimEnd(u8, text[0..at], " \t\r\n");
    return text;
}

/// Write the conversation the session already holds to the transcript, as it
/// looked while it happened. Before, a resumed session opened on an empty
/// screen: the model had the conversation, the person saw a new session.
fn replayConversation(allocator: std.mem.Allocator, transcript: *UiTranscript, options: *const Options, handler: Handler) void {
    const replay = handler.replay orelse return;
    var target: ReplayTarget = .{ .allocator = allocator, .transcript = transcript, .options = options };
    // Only its transcript side is used: nothing paints until the end.
    var state = SpinnerState{};
    state.use_fullscreen = true;
    state.transcript = transcript;
    state.transcript_allocator = allocator;
    state.applyUiOptions(options.*);
    replay(handler.ctx, .{
        .ctx = &target,
        .user = ReplayTarget.user,
        .assistant = ReplayTarget.assistant,
        .tools = .{
            .ctx = &state,
            .update = replProgressUpdate,
            .emit_edit_block = replEmitEditBlock,
            .emit_tool_output = repl_agent_mod.replEmitToolOutput,
            .emit_diff_block = repl_agent_mod.replEmitDiffBlock,
            .emit_tool_refusal = repl_agent_mod.replEmitToolRefusal,
        },
    });
    repl_agent_mod.separateTranscriptBlock(transcript, allocator);
}

/// `/resume <id>` answered that another session is now the current one: the
/// transcript becomes that session's.
fn isResumedAnswer(command: []const u8, output: []const u8) bool {
    return (std.mem.startsWith(u8, command, "/resume ") or std.mem.startsWith(u8, command, "/continue ")) and
        std.mem.startsWith(u8, output, "resumed session ");
}

fn showResumedSession(allocator: std.mem.Allocator, transcript: *UiTranscript, options: *const Options, handler: Handler) !void {
    transcript.clear(allocator);
    try appendWelcomeBanner(allocator, transcript, options.*);
    replayConversation(allocator, transcript, options, handler);
}

fn appendTranscriptDivider(allocator: std.mem.Allocator, transcript: *UiTranscript, label: []const u8) !void {
    var buf: [96]u8 = undefined;
    const divider = repl_render_mod.formatTranscriptDivider(buf[0..], label);
    if (divider.len == 0) return;
    if (transcript.lines.items.len > 0) {
        const last = transcript.lines.items[transcript.lines.items.len - 1];
        if (std.mem.eql(u8, last, divider)) return;
    }
    try transcript.appendLine(allocator, divider);
}

fn appendTranscriptSectionLine(allocator: std.mem.Allocator, transcript: *UiTranscript, label: []const u8, line: []const u8) !void {
    try appendTranscriptDivider(allocator, transcript, label);
    try transcript.appendLine(allocator, line);
}

fn appendTranscriptSectionText(allocator: std.mem.Allocator, transcript: *UiTranscript, label: []const u8, text: []const u8) !void {
    try appendTranscriptDivider(allocator, transcript, label);
    try transcript.appendText(allocator, text);
}

/// Inline mode: the terminal echoed what was typed after the `❯` prompt. Put
/// the transcript's user-message bar over that echo, with one blank row
/// under it, so the inline conversation reads like the fullscreen one.
/// Only when both ends are a terminal (piped input is never echoed) and the
/// terminal takes styling at all (without colour the bar keeps its muted
/// prompt glyph; on a dumb terminal the echo is left as it is).
fn rewriteInlineEcho(writer: anytype, typed: []const u8, line: []const u8, options: Options) !void {
    // Whatever shows the message, the next block goes one blank row under it.
    defer repl_inline_mod.endBlock();
    if (!shouldStyle(options)) return;
    if (std.c.isatty(std.Io.File.stdin().handle) == 0 or std.c.isatty(std.Io.File.stdout().handle) == 0) return;
    const cols = repl_spinner_mod.terminalCols();
    if (cols < 4) return;
    const rows = inlineEchoRows(typed, cols);
    var seq_buf: [32]u8 = undefined;
    try writer.writeAll(std.fmt.bufPrint(&seq_buf, "\x1b[{d}A\r\x1b[J", .{rows}) catch return);
    try repl_render_mod.writeUserMessageBar(writer, line, cols, options);
}

/// Inline view: a message sent without being typed at the prompt -- one
/// queued with Enter while the last turn worked (the turn reads keys without
/// echo, so it never showed), or one zcode queues itself (a scheduled task, a
/// goal's next step, an approved plan) -- shown as the user's message, one
/// blank row under the block before, as the fullscreen transcript shows every
/// message it sends.
fn writeInlineQueuedPrompt(writer: anytype, text: []const u8, options: Options) !void {
    repl_inline_mod.beginBlock();
    defer repl_inline_mod.endBlock();
    const cols = repl_spinner_mod.terminalCols();
    if (shouldStyle(options) and std.c.isatty(std.Io.File.stdout().handle) != 0 and cols >= 4) {
        return repl_render_mod.writeUserMessageBarLines(writer, text, cols, options);
    }
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
    var first = true;
    while (it.next()) |row| {
        if (first) try repl_render_mod.writeInlinePrompt(writer, options.prompt_label, options) else try writer.writeAll("  ");
        first = false;
        var clean_buf: [8 * 1024]u8 = undefined;
        try writer.writeAll(repl_markdown_mod.stripAnsiInto(&clean_buf, std.mem.trimEnd(u8, row, "\r")));
        try writer.writeByte('\n');
    }
}

test "a queued message is shown as the user's message, every line of it" {
    var out = std_io.StringBuilder.init(std.testing.allocator);
    defer out.deinit();
    repl_inline_mod.resetGap();
    defer repl_inline_mod.resetGap();
    var options = Options{};
    options.color_enabled = false;
    try writeInlineQueuedPrompt(out.writer(), "first line\nsecond line", options);
    try std.testing.expectEqualStrings("\xe2\x9d\xaf first line\n  second line\n", out.items());
}

/// The status line's answer to a command zcode does not have: which one, and
/// where the commands are listed.
fn unknownCommandNotice(buf: []u8, line: []const u8) []const u8 {
    const name = std.mem.sliceTo(std.mem.trim(u8, line, " \t"), ' ');
    const shown = if (name.len > 48) name[0..48] else name;
    return std.fmt.bufPrint(buf, "{s} is not a zcode command \xc2\xb7 / lists commands", .{shown}) catch "unknown command \xc2\xb7 / lists commands";
}

test "an unknown command's notice names it and says where the commands are" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("/todos is not a zcode command \xc2\xb7 / lists commands", unknownCommandNotice(&buf, "/todos"));
    try std.testing.expectEqualStrings("/todos is not a zcode command \xc2\xb7 / lists commands", unknownCommandNotice(&buf, "/todos extra args"));
}

/// What the transcript says when a plan review is closed without approving:
/// what happened, then what to do next. Hangs under the plan's reply.
const PLAN_NOT_APPROVED_NOTE = "  " ++ figures.CONNECTOR ++ "  plan not approved " ++ "\xc2\xb7" ++ " ask for changes, or plan again";

/// The plan dialog under the `plan` permission mode closed without leaving
/// it: still planning, and what to do next.
const PLAN_KEEP_PLANNING_NOTE = "  " ++ figures.CONNECTOR ++ "  plan not approved " ++ "\xc2\xb7" ++ " still in plan mode, say what to change";

/// What the transcript says once the plan dialog under the `plan`
/// permission mode is answered.
fn planExitNote(choice: repl_overlay_mod.PlanExitChoice) []const u8 {
    return switch (choice) {
        .accept_edits => "  " ++ figures.CONNECTOR ++ "  plan approved " ++ "\xc2\xb7" ++ " accept edits on",
        .ask_each_edit => "  " ++ figures.CONNECTOR ++ "  plan approved " ++ "\xc2\xb7" ++ " zcode asks before each edit",
        .keep_planning => PLAN_KEEP_PLANNING_NOTE,
    };
}

/// The permission mode a plan-dialog answer leaves the session in, or null
/// when it stays in `plan`.
fn permissionModeAfterPlanExit(choice: repl_overlay_mod.PlanExitChoice) ?permission_decision.Mode {
    return switch (choice) {
        .accept_edits => .acceptEdits,
        .ask_each_edit => .default,
        .keep_planning => null,
    };
}

test "the plan dialog under the plan permission mode leaves it for the mode it names, or stays" {
    try std.testing.expectEqual(permission_decision.Mode.acceptEdits, permissionModeAfterPlanExit(.accept_edits).?);
    try std.testing.expectEqual(permission_decision.Mode.default, permissionModeAfterPlanExit(.ask_each_edit).?);
    try std.testing.expect(permissionModeAfterPlanExit(.keep_planning) == null);
    try std.testing.expect(std.mem.indexOf(u8, planExitNote(.accept_edits), "accept edits on") != null);
    try std.testing.expect(std.mem.indexOf(u8, planExitNote(.keep_planning), "still in plan mode") != null);
}

/// `path` shown relative to `workspace` when it lies inside it.
fn workspaceRelativePath(path: []const u8, workspace: []const u8) []const u8 {
    if (workspace.len == 0 or !std.mem.startsWith(u8, path, workspace)) return path;
    const rest = path[workspace.len..];
    if (rest.len > 1 and rest[0] == '/') return rest[1..];
    return path;
}

test "plan paths read relative to the workspace" {
    try std.testing.expectEqualStrings(".zcode/plans/a.md", workspaceRelativePath("/w/p/.zcode/plans/a.md", "/w/p"));
    try std.testing.expectEqualStrings("/elsewhere/a.md", workspaceRelativePath("/elsewhere/a.md", "/w/p"));
    try std.testing.expectEqualStrings("/w/pq/a.md", workspaceRelativePath("/w/pq/a.md", "/w/p"));
}

/// Inline mode: a reply that did not stream, in the reply's shape -- a bold
/// `● ` before its first line, two cells of hanging indent on the rest, laid
/// out for the width that is left inside that gutter -- painted by the
/// fullscreen transcript's own painter.
fn writeInlineReplyText(allocator: std.mem.Allocator, writer: anytype, text: []const u8, options: Options) !void {
    var reply = UiTranscript.init(allocator, 0);
    defer reply.deinit(allocator);
    try appendAssistantTranscriptOutput(allocator, &reply, text);
    try writeInlineTranscriptBlock(writer, &reply, 0, options);
}

/// Inline view: the transcript rows of `transcript.lines[first..]` -- a
/// reply, a notice, a command's answer -- printed at the cursor as a block of
/// their own, one blank row under the block before. The lines above `first`
/// are context only (a command's answer is styled under its echo), and
/// leading blank lines are left to the block spacing.
fn writeInlineTranscriptBlock(writer: anytype, transcript: *const UiTranscript, first: usize, options: Options) !void {
    const lines = transcript.lines.items;
    var start = first;
    while (start < lines.len and lines[start].len == 0) start += 1;
    if (start >= lines.len) return;
    repl_inline_mod.beginBlock();
    try repl_render_mod.writeTranscriptTail(writer, transcript, start, repl_agent_mod.inlineCols(), options);
    repl_inline_mod.endBlock();
}

/// Inline view: a slash command's answer, as the fullscreen transcript shows
/// it under the command's echo -- a bold title, a muted key column, rows too
/// wide for the terminal wrapped under their value -- instead of the raw
/// text.
fn writeInlineSlashOutput(allocator: std.mem.Allocator, writer: anytype, command: []const u8, output: []const u8, options: Options) !void {
    var answer = UiTranscript.init(allocator, 0);
    defer answer.deinit(allocator);
    try appendInputLine(allocator, &answer, options.prompt_label, command, false);
    const first = answer.lines.items.len;
    try appendSlashCommandOutput(allocator, &answer, command, output);
    try writeInlineTranscriptBlock(writer, &answer, first, options);
}

/// Inline view: a one-off line (a notice, an error) as its own block,
/// word-wrapped to the terminal.
fn writeInlineNotice(allocator: std.mem.Allocator, writer: anytype, text: []const u8, options: Options) !void {
    var notice = UiTranscript.init(allocator, 0);
    defer notice.deinit(allocator);
    try notice.appendText(allocator, std.mem.trimEnd(u8, text, "\r\n"));
    try writeInlineTranscriptBlock(writer, &notice, 0, options);
}

/// Screen rows `❯ ` and `typed` took at `cols` columns when the prompt
/// submitted them (`repl_inline.readLine` leaves the cursor on the row under
/// the draft).
fn inlineEchoRows(typed: []const u8, cols: usize) usize {
    return repl_inline_mod.cursorRow(2, typed, cols) + 1;
}

test "inline echo rows count the prompt and the wrap" {
    try std.testing.expectEqual(@as(usize, 1), inlineEchoRows("hi", 80));
    try std.testing.expectEqual(@as(usize, 1), inlineEchoRows("", 80));
    try std.testing.expectEqual(@as(usize, 2), inlineEchoRows("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", 80));
    // Wide characters take two cells each.
    try std.testing.expectEqual(@as(usize, 2), inlineEchoRows("\xe6\x97\xa5\xe6\x97\xa5\xe6\x97\xa5\xe6\x97\xa5", 9));
}

/// A `!cmd` run, as the transcript shows it: the same `● Bash(cmd)` call
/// row and `  └  output` result rows a shell call the model made gets,
/// one blank row above it. Stored plain; the renderer paints the shape.
fn appendBashInputBlock(allocator: std.mem.Allocator, transcript: *UiTranscript, command: []const u8, stdout: []const u8, stderr: []const u8) !void {
    const err_text = std.mem.trim(u8, stderr, " \t\r\n");
    const output = if (err_text.len > 0)
        try std.fmt.allocPrint(allocator, "{s}\n[stderr]\n{s}\n", .{ stdout, err_text })
    else
        try allocator.dupe(u8, stdout);
    defer allocator.free(output);
    var block_buf: [8192]u8 = undefined;
    const block = repl_edit_mod.formatToolOutputBlock(&block_buf, "Bash", command, output);
    if (block.len == 0) return;
    repl_agent_mod.separateTranscriptBlock(transcript, allocator);
    var it = std.mem.splitScalar(u8, block, '\n');
    while (it.next()) |row| {
        if (row.len == 0) continue;
        var clean_buf: [2048]u8 = undefined;
        if (row.len > clean_buf.len) continue;
        try transcript.appendLine(allocator, repl_markdown_mod.stripAnsiInto(&clean_buf, row));
    }
}

test "a !cmd run shows as a Bash call with its output under it" {
    const allocator = std.testing.allocator;
    var transcript = UiTranscript.init(allocator, 100);
    defer transcript.deinit(allocator);
    try transcript.appendLine(allocator, "you said");
    try appendBashInputBlock(allocator, &transcript, "echo hi-from-shell", "hi-from-shell\n", "");
    const lines = transcript.lines.items;
    try std.testing.expectEqualStrings("", lines[1]);
    try std.testing.expect(std.mem.startsWith(u8, lines[2], (comptime figures.toolCallGlyph()) ++ " Bash(echo hi-from-shell)"));
    try std.testing.expectEqualStrings(repl_edit_mod.RESULT_FIRST_PREFIX ++ "hi-from-shell", lines[3]);
    for (lines) |line| try std.testing.expect(std.mem.indexOf(u8, line, "bash-") == null);
}

fn appendAssistantTranscriptOutput(allocator: std.mem.Allocator, transcript: *UiTranscript, text: []const u8) !void {
    // Shared with the one-shot render path in main.zig so both modes
    // apply the same envelope-stripping discipline. Returns an empty
    // slice when the model emitted pure protocol bytes; we drop
    // those turns entirely (tool card above already showed work).
    const assistant_render = @import("../core/assistant_render.zig");
    const cleaned = try assistant_render.cleanAssistantText(allocator, text);
    defer allocator.free(cleaned);
    if (cleaned.len == 0) return;
    const trimmed = std.mem.trimEnd(u8, cleaned, "\r\n");

    try appendTranscriptDivider(allocator, transcript, "Assistant");
    try transcript.appendLine(allocator, repl_render_mod.transcriptAssistantBlockStartMarker());
    try transcript.appendText(allocator, trimmed);
    try transcript.appendLine(allocator, repl_render_mod.transcriptAssistantBlockEndMarker());
}

/// ui-render-04: render the persisted extended-thinking for the just-
/// completed turn into the transcript. Fetches the last assistant turn's
/// thinking via the `__last_thinking` runtime command. In normal view it
/// appends a collapsed `∴ Thinking (ctrl+o to expand)` line; in transcript
/// view it appends the full thinking text indented two spaces. No-op when
/// the turn produced no thinking. Best-effort: a failure to fetch/append
/// the indicator must not abort the turn render, so errors are swallowed.
fn appendThinkingIndicator(
    allocator: std.mem.Allocator,
    transcript: *UiTranscript,
    handler: Handler,
    show_full: bool,
) void {
    const cmd_cb = handler.command orelse return;
    const maybe_thinking = cmd_cb(handler.ctx, allocator, "__last_thinking") catch return;
    const thinking = maybe_thinking orelse return;
    defer allocator.free(thinking);
    if (thinking.len == 0) return;

    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // Color is stripped by the transcript sanitizer regardless; pass
    // use_color=false so we do not waste buffer space on SGR bytes the
    // transcript will discard. The renderer applies its own styling.
    thinking_render.renderThinkingCollapsed(&w, false) catch return;
    // Its own block: a blank row above it, and no trailing blank line of
    // its own (the reply below brings its separator). With the reasoning
    // shown under it, the header is just its title: an "expand" hint over
    // text that is already there pointed at a key that had nothing to do.
    repl_agent_mod.separateTranscriptBlock(transcript, allocator);
    const header = if (show_full) repl_render_mod.THINKING_HEADER else std.mem.trimEnd(u8, w.buffered(), "\r\n");
    transcript.appendLine(allocator, header) catch return;

    if (show_full) {
        // The full block can be long; render line-by-line straight into
        // the transcript to avoid a fixed-buffer cap on the reasoning text.
        var it = std.mem.splitScalar(u8, thinking, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (trimmed.len == 0) {
                transcript.appendLine(allocator, "") catch return;
                continue;
            }
            var lbuf: [4096]u8 = undefined;
            var lw = std.Io.Writer.fixed(&lbuf);
            lw.writeAll("  ") catch {
                // Line longer than the buffer: append untruncated without
                // the indent rather than dropping it.
                transcript.appendLine(allocator, trimmed) catch return;
                continue;
            };
            lw.writeAll(trimmed) catch {
                transcript.appendLine(allocator, trimmed) catch return;
                continue;
            };
            transcript.appendLine(allocator, lw.buffered()) catch return;
        }
    }
}

/// Cheap "<cwd>/.git exists" probe for the spinner-tip relevance context
/// (Phase 14.13). Best-effort: any error means "not a git repo".
fn isWorkspaceGitRepo(allocator: std.mem.Allocator, cwd: []const u8) bool {
    const git_path = std.fs.path.join(allocator, &.{ cwd, ".git" }) catch return false;
    defer allocator.free(git_path);
    std.Io.Dir.cwd().access(rt.io, git_path, .{}) catch return false;
    return true;
}

fn appendThinkingSummary(allocator: std.mem.Allocator, transcript: *UiTranscript, state: *SpinnerState) !void {
    // User feedback: the per-turn "Activity" block (activity timeline
    // with [context] / [model] / [step] / [response] / [session] /
    // [done] lines) was visual noise on top of the assistant reply --
    // the tool cards already cover the interesting state transitions,
    // and the timeline echoes them in a less-useful format. Suppress
    // the block entirely; users who want the breakdown can still see
    // it during thinking via the live spinner summary. Kept the
    // function symbol and call sites so bringing it back later (e.g.
    // behind a --verbose flag) is a single-line revert.
    _ = allocator;
    _ = transcript;
    _ = state;
    return;
}

const transcript_divider_prefix = "[[divider:";
const transcript_divider_suffix = "]]";

fn parseTranscriptDividerLabelLocal(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, transcript_divider_prefix)) return null;
    if (!std.mem.endsWith(u8, line, transcript_divider_suffix)) return null;
    const start = transcript_divider_prefix.len;
    const end = line.len - transcript_divider_suffix.len;
    if (end < start) return null;
    return line[start..end];
}

fn classifyMessageActionsKind(label: []const u8) MessageActionsItemKind {
    if (containsIgnoreCase(label, "you")) return .user;
    if (containsIgnoreCase(label, "assistant")) return .assistant;
    return .section;
}

fn normalizeMessageActionContent(allocator: std.mem.Allocator, prompt_label: []const u8, kind: MessageActionsItemKind, text: []const u8) ![]u8 {
    if (kind == .user and prompt_label.len > 0) {
        var prefix_buf: [32]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "{s} ", .{prompt_label}) catch prompt_label;
        if (std.mem.startsWith(u8, text, prefix)) {
            return allocator.dupe(u8, text[prefix.len..]);
        }
    }
    return allocator.dupe(u8, text);
}

fn finalizeMessageActionsItem(
    allocator: std.mem.Allocator,
    items: *std.array_list.Managed(MessageActionsItem),
    prompt_label: []const u8,
    last_user_index: *?usize,
    current_label: ?[]const u8,
    current_kind: MessageActionsItemKind,
    content: *std_io.StringBuilder,
) !void {
    const label = current_label orelse return;
    const trimmed = std.mem.trim(u8, content.items(), " \t\r\n");
    defer content.clearRetainingCapacity();
    if (trimmed.len == 0) return;

    const owned_label = try allocator.dupe(u8, label);
    errdefer allocator.free(owned_label);
    const owned_content = try normalizeMessageActionContent(allocator, prompt_label, current_kind, trimmed);
    errdefer allocator.free(owned_content);

    try items.append(.{
        .kind = current_kind,
        .label = owned_label,
        .content = owned_content,
    });
    if (current_kind == .user) {
        last_user_index.* = items.items.len - 1;
    }
}

fn buildMessageActionsData(allocator: std.mem.Allocator, transcript: *const UiTranscript, prompt_label: []const u8) !MessageActionsData {
    var items = std.array_list.Managed(MessageActionsItem).init(allocator);
    errdefer {
        for (items.items) |item| {
            allocator.free(item.label);
            allocator.free(item.content);
        }
        items.deinit();
    }

    var current_label: ?[]const u8 = null;
    var current_kind: MessageActionsItemKind = .section;
    var content = std_io.StringBuilder.init(allocator);
    defer content.deinit();
    var last_user_index: ?usize = null;

    for (transcript.lines.items) |line| {
        if (parseTranscriptDividerLabelLocal(line)) |label| {
            try finalizeMessageActionsItem(allocator, &items, prompt_label, &last_user_index, current_label, current_kind, &content);
            current_label = label;
            current_kind = classifyMessageActionsKind(label);
            continue;
        }
        if (std.mem.eql(u8, line, repl_render_mod.transcriptAssistantBlockStartMarker()) or
            std.mem.eql(u8, line, repl_render_mod.transcriptAssistantBlockEndMarker()) or
            std.mem.eql(u8, line, repl_render_mod.transcriptUserBlockStartMarker()) or
            std.mem.eql(u8, line, repl_render_mod.transcriptUserBlockEndMarker()))
        {
            // r4-transcript-01: the non-legacy transcript wraps the user's
            // raw echoed prompt in these markers instead of baking a
            // literal "> " prefix into the content line (see
            // appendInputLine) -- skip them here exactly like the
            // assistant-block markers above so they never leak into a
            // message-actions item's copied/edited content.
            continue;
        }
        if (current_label == null) continue;
        if (content.items().len > 0) try content.append('\n');
        try content.appendSlice(line);
    }

    try finalizeMessageActionsItem(allocator, &items, prompt_label, &last_user_index, current_label, current_kind, &content);

    const initial_selection = last_user_index orelse if (items.items.len > 0) items.items.len - 1 else 0;
    return .{
        .allocator = allocator,
        .items = try items.toOwnedSlice(),
        .initial_selection = initial_selection,
    };
}

fn buildTranscriptOverlayText(allocator: std.mem.Allocator, transcript: *const UiTranscript) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    for (transcript.lines.items) |line| {
        if (parseTranscriptDividerLabelLocal(line)) |label| {
            if (out.items().len > 0 and out.items()[out.items().len - 1] != '\n') try out.append('\n');
            try out.writer().print("=== {s} ===\n", .{label});
            continue;
        }
        if (std.mem.eql(u8, line, repl_render_mod.transcriptAssistantBlockStartMarker()) or
            std.mem.eql(u8, line, repl_render_mod.transcriptAssistantBlockEndMarker()) or
            std.mem.eql(u8, line, repl_render_mod.transcriptUserBlockStartMarker()) or
            std.mem.eql(u8, line, repl_render_mod.transcriptUserBlockEndMarker()))
        {
            continue;
        }
        try out.appendSlice(line);
        try out.append('\n');
    }

    return out.toOwnedSlice();
}

fn renderFriendlyError(out: []u8, err: anyerror, options: Options) []const u8 {
    return repl_render_mod.renderFriendlyError(out, err, options);
}

fn transcriptWindowRows(total_rows: usize, options: Options) usize {
    const margin = boundedBottomMarginRows(total_rows, options.bottom_margin_rows);
    const panel_gap = inputPanelGapRows(total_rows);
    const chrome_gaps = repl_render_mod.bottomChromeGutterRows(total_rows) * 2;
    const reserved = 5 + chrome_gaps + panel_gap + margin; // bottom interaction chrome + footer/status gutters + bottom margin
    if (total_rows <= reserved) return 1;
    return total_rows - reserved;
}

fn inputPanelGapRows(total_rows: usize) usize {
    return if (total_rows >= 10) 1 else 0;
}

fn wrappedRowsForLine(line: []const u8, cols: usize) usize {
    const width = @max(@as(usize, 1), cols);
    if (line.len == 0) return 1;
    return @divFloor(line.len + width - 1, width);
}

fn transcriptVisualRows(transcript: *const UiTranscript, cols: usize, options: Options) usize {
    return repl_render_mod.transcriptVisualRows(transcript, cols, options);
}

fn maxScrollOffset(transcript: *const UiTranscript, rows: usize, cols: usize, options: Options) usize {
    const window_rows = transcriptWindowRows(rows, options);
    const total_rows = transcriptVisualRows(transcript, cols, options);
    return if (total_rows > window_rows) total_rows - window_rows else 0;
}

fn clampScrollOffset(offset: usize, transcript: *const UiTranscript, rows: usize, cols: usize, options: Options) usize {
    return @min(offset, maxScrollOffset(transcript, rows, cols, options));
}

const LineRenderKind = repl_markdown_mod.LineRenderKind;

fn classifyLineRenderKind(line: []const u8, state: *const MarkdownRenderState) LineRenderKind {
    return repl_markdown_mod.classifyLineRenderKind(line, state);
}

fn renderWrappedLineRows(
    writer: anytype,
    line: []const u8,
    cols: usize,
    row_from: usize,
    row_to: usize,
    kind: LineRenderKind,
    state: *MarkdownRenderState,
    options: Options,
) !void {
    return repl_render_mod.renderWrappedLineRows(writer, line, cols, row_from, row_to, kind, state, options);
}

fn renderFullScreen(
    writer: anytype,
    transcript: *const UiTranscript,
    show_prompt: bool,
    input_text: []const u8,
    scroll_offset: usize,
    hint: []const u8,
    mode: SessionMode,
    options: Options,
) !void {
    return repl_render_mod.renderFullScreen(writer, transcript, show_prompt, input_text, scroll_offset, hint, mode, options);
}

/// The full-screen session as `repl_external_editor` sees it: pointers into
/// `run`'s state, so that once an editor hands the terminal back the whole
/// frame can be repainted from wherever the editor was started -- a slash
/// command or an overlay as much as the composer -- with the editor's failure
/// notice, if any, as the status line's notice.
fn EditorFrame(comptime Writer: type) type {
    return struct {
        writer: Writer,
        transcript: *const UiTranscript,
        input_buf: *const std_io.StringBuilder,
        input_hint_buf: *[320]u8,
        input_hint_len: *usize,
        runtime_hint_buf: *const [320]u8,
        runtime_hint_len: *const usize,
        scroll_offset: *const usize,
        mode: *const SessionMode,
        options: *const Options,

        const Self = @This();

        fn frame(self: *Self) repl_external_editor_mod.Frame {
            return .{ .ctx = self, .repaint = repaint };
        }

        fn repaint(ctx: *anyopaque, notice: ?[]const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (notice) |text| setHint(self.input_hint_buf, self.input_hint_len, text);
            var options = self.options.*;
            options.status_notice = self.input_hint_buf[0..self.input_hint_len.*];
            renderFullScreen(
                self.writer,
                self.transcript,
                true,
                self.input_buf.items(),
                self.scroll_offset.*,
                self.runtime_hint_buf[0..self.runtime_hint_len.*],
                self.mode.*,
                options,
            ) catch {};
        }
    };
}

fn renderPromptFrame(
    writer: anytype,
    transcript: *const UiTranscript,
    input_text: []const u8,
    input_cursor: usize,
    scroll_offset: usize,
    hint: []const u8,
    slash_suggestion_selection: usize,
    mode: SessionMode,
    options: Options,
) !void {
    return repl_render_mod.renderFullScreenWithCursorSelection(
        writer,
        transcript,
        true,
        input_text,
        input_cursor,
        scroll_offset,
        hint,
        slash_suggestion_selection,
        mode,
        options,
    );
}

// Status formatting functions delegated to repl_render_mod

// Render functions delegated to repl_render_mod
fn formatInputPreview(prompt_label: []const u8, input_text: []const u8, out: []u8) []const u8 {
    return repl_input_mod.formatInputPreview(prompt_label, input_text, out);
}

// ANSI constants and markdown types delegated to repl_markdown_mod
const ANSI_RESET = repl_markdown_mod.ANSI_RESET;
const ANSI_DIM = repl_markdown_mod.ANSI_DIM;
const ANSI_BOLD = repl_markdown_mod.ANSI_BOLD;
const BOX_H = repl_markdown_mod.BOX_H;
const BOX_V = repl_markdown_mod.BOX_V;
const TABLE_MAX_COLUMNS = repl_markdown_mod.TABLE_MAX_COLUMNS;
const TAB_WIDTH: usize = 4;
const CodeLang = repl_markdown_mod.CodeLang;
const MarkdownRenderState = repl_markdown_mod.MarkdownRenderState;

fn shouldStyle(options: Options) bool {
    return repl_markdown_mod.shouldStyle(options);
}

fn writeStyledText(writer: anytype, text: []const u8, options: Options) !void {
    return repl_markdown_mod.writeStyledText(writer, text, options);
}

// Markdown rendering functions delegated to repl_markdown_mod (see repl_markdown.zig)
fn parseCodeFence(line: []const u8) ?[]const u8 {
    return repl_markdown_mod.parseCodeFence(line);
}

fn parseCodeLang(tag: []const u8) CodeLang {
    return repl_markdown_mod.parseCodeLang(tag);
}

fn looksLikeStandaloneCodeLine(line: []const u8) bool {
    return repl_markdown_mod.looksLikeStandaloneCodeLine(line);
}

fn parseMarkdownHeading(line: []const u8, start: usize) ?repl_markdown_mod.HeadingInfo {
    return repl_markdown_mod.parseMarkdownHeading(line, start);
}

fn parseMarkdownListMarker(line: []const u8) ?repl_markdown_mod.ListMarkerInfo {
    return repl_markdown_mod.parseMarkdownListMarker(line);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return repl_markdown_mod.containsIgnoreCase(haystack, needle);
}

// Input handling and sanitization functions delegated to repl_input_mod / repl_spinner_mod
const TerminalRawMode = repl_input_mod.TerminalRawMode;
const InputEvent = repl_input_mod.InputEvent;
const MAX_INPUT_BYTES = repl_input_mod.MAX_INPUT_BYTES;
const SlashSuggestions = repl_input_mod.SlashSuggestions;
const MAX_REFERENCE_SUGGESTIONS: usize = 8;

const ReferenceToken = struct {
    start: usize,
    end: usize,
    query: []const u8,
    quoted: bool,
};

const ReferenceSuggestion = struct {
    source: repl_footer_mod.SuggestionSource,
    text: []const u8,
    primary: []const u8,
    secondary: []const u8,
};

const ReferenceSuggestions = struct {
    token: ?ReferenceToken = null,
    matches: [MAX_REFERENCE_SUGGESTIONS]ReferenceSuggestion = undefined,
    scores: [MAX_REFERENCE_SUGGESTIONS]i32 = @splat(0),
    count: usize = 0,

    fn visible(self: *const ReferenceSuggestions) []const ReferenceSuggestion {
        return self.matches[0..self.count];
    }
};

fn appendInputByte(input_buf: *std_io.StringBuilder, ch: u8) !void {
    return repl_input_mod.appendInputByte(input_buf, ch);
}

fn insertInputBytesAt(input_buf: *std_io.StringBuilder, cursor: *usize, bytes: []const u8) !void {
    return repl_input_mod.insertInputBytesAt(input_buf, cursor, bytes);
}

fn readFullScreenInputEvent(input_buf: *std_io.StringBuilder) !InputEvent {
    return repl_input_mod.readFullScreenInputEvent(input_buf);
}

fn readFullScreenInputEventCursor(input_buf: *std_io.StringBuilder, cursor: *usize) !InputEvent {
    return repl_input_mod.readFullScreenInputEventCursor(input_buf, cursor);
}

fn readFullScreenInputEventCursorWithBindings(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    bindings: ?*const keybindings_mod.RuntimeKeybindings,
    prompt_context: ?keybindings_mod.BindingContext,
    attachment_active: bool,
) !InputEvent {
    return repl_input_mod.readFullScreenInputEventCursorWithBindings(
        input_buf,
        cursor,
        bindings,
        prompt_context,
        attachment_active,
    );
}

fn deletePreviousWord(input_buf: *std_io.StringBuilder) void {
    return repl_input_mod.deletePreviousWord(input_buf);
}

fn deletePreviousWordAt(input_buf: *std_io.StringBuilder, cursor: *usize) void {
    if (cursor.* == 0) return;
    var i = cursor.*;
    // Skip whitespace before cursor
    while (i > 0 and std.ascii.isWhitespace(input_buf.items()[i - 1])) : (i -= 1) {}
    if (repl_attachments_mod.tokenBeforeCursor(input_buf.items(), i)) |token| {
        if (token.end == i or (token.start < i and i <= token.end)) {
            const remove_count = cursor.* - token.start;
            var n: usize = 0;
            while (n < remove_count) : (n += 1) {
                _ = input_buf.orderedRemove(token.start);
            }
            cursor.* = token.start;
            return;
        }
    }
    // Skip non-whitespace word chars
    while (i > 0 and !std.ascii.isWhitespace(input_buf.items()[i - 1])) : (i -= 1) {}
    const remove_count = cursor.* - i;
    if (remove_count == 0) return;
    var n: usize = 0;
    while (n < remove_count) : (n += 1) {
        _ = input_buf.orderedRemove(i);
    }
    cursor.* = i;
}

fn wordLeftFrom(text: []const u8, pos: usize) usize {
    var i = @min(pos, text.len);
    if (i == 0) return 0;
    if (repl_attachments_mod.tokenBeforeCursor(text, i)) |token| {
        if (token.end == i or (token.start < i and i <= token.end)) {
            return token.start;
        }
    }
    while (i > 0 and std.ascii.isWhitespace(text[i - 1])) : (i -= 1) {}
    if (repl_attachments_mod.tokenBeforeCursor(text, i)) |token| {
        if (token.end == i or (token.start < i and i <= token.end)) {
            return token.start;
        }
    }
    while (i > 0 and !std.ascii.isWhitespace(text[i - 1])) : (i -= 1) {}
    return i;
}

fn wordRightFrom(text: []const u8, pos: usize) usize {
    var i = @min(pos, text.len);
    if (i < text.len) {
        if (repl_attachments_mod.tokenAt(text, i)) |token| {
            return token.end;
        }
    }
    while (i < text.len and !std.ascii.isWhitespace(text[i])) : (i += 1) {}
    while (i < text.len and std.ascii.isWhitespace(text[i])) : (i += 1) {}
    if (i < text.len) {
        if (repl_attachments_mod.tokenAt(text, i)) |token| {
            return token.end;
        }
    }
    return i;
}

fn normalizeAttachmentCursor(text: []const u8, cursor: *usize) void {
    const clamped = @min(cursor.*, text.len);
    cursor.* = clamped;
    if (text.len == 0 or clamped == 0) return;

    if (clamped < text.len) {
        if (repl_attachments_mod.tokenAt(text, clamped)) |token| {
            if (clamped > token.start and clamped < token.end) {
                const left_dist = clamped - token.start;
                const right_dist = token.end - clamped;
                cursor.* = if (left_dist <= right_dist) token.start else token.end;
                return;
            }
        }
    }

    if (repl_attachments_mod.tokenBeforeCursor(text, clamped)) |token| {
        if (clamped > token.start and clamped < token.end) {
            const left_dist = clamped - token.start;
            const right_dist = token.end - clamped;
            cursor.* = if (left_dist <= right_dist) token.start else token.end;
        }
    }
}

fn moveCursorLeftOverAttachment(text: []const u8, cursor: usize) usize {
    const clamped = @min(cursor, text.len);
    if (clamped == 0) return 0;
    if (repl_attachments_mod.tokenBeforeCursor(text, clamped)) |token| {
        if (token.end == clamped or (token.start < clamped and clamped <= token.end)) {
            return token.start;
        }
    }
    // One press moves over one character. Landing mid-scalar would put
    // the next insertion or deletion inside a UTF-8 sequence.
    return wcwidth.previousClusterStart(text, clamped);
}

fn moveCursorRightOverAttachment(text: []const u8, cursor: usize) usize {
    const clamped = @min(cursor, text.len);
    if (clamped >= text.len) return text.len;
    if (repl_attachments_mod.tokenAt(text, clamped)) |token| {
        return token.end;
    }
    return wcwidth.nextClusterEnd(text, clamped);
}

fn focusedAttachmentToken(text: []const u8, cursor: usize) ?repl_attachments_mod.Token {
    const clamped = @min(cursor, text.len);
    if (clamped < text.len) {
        if (repl_attachments_mod.tokenAt(text, clamped)) |token| {
            if (clamped == token.start) return token;
        }
    }
    return null;
}

fn nextAttachmentCursor(text: []const u8, cursor: usize) usize {
    if (text.len == 0) return 0;
    const current = focusedAttachmentToken(text, cursor);
    var idx: usize = if (current) |token| token.end else @min(cursor, text.len);
    while (idx < text.len) {
        if (repl_attachments_mod.tokenAt(text, idx)) |token| return token.start;
        idx += 1;
    }
    return if (current) |token| token.start else @min(cursor, text.len);
}

fn previousAttachmentCursor(text: []const u8, cursor: usize) usize {
    if (text.len == 0) return 0;
    const current_start = if (focusedAttachmentToken(text, cursor)) |token| token.start else @min(cursor, text.len);
    var idx: usize = 0;
    var previous: ?usize = null;
    while (idx < text.len and idx < current_start) {
        if (repl_attachments_mod.tokenAt(text, idx)) |token| {
            previous = token.start;
            idx = token.end;
            continue;
        }
        idx += 1;
    }
    return previous orelse current_start;
}

fn exitAttachmentCursor(text: []const u8, cursor: usize) usize {
    if (focusedAttachmentToken(text, cursor)) |token| return token.end;
    return @min(cursor, text.len);
}

fn attachmentRemoveRange(text: []const u8, cursor: usize) ?struct { start: usize, end: usize } {
    const token = focusedAttachmentToken(text, cursor) orelse return null;
    var end = token.end;
    if (end < text.len and text[end] == ' ') end += 1;
    return .{ .start = token.start, .end = end };
}

const PromptCursorRowDirection = enum {
    up,
    down,
};

const PromptCursorVisualPos = struct {
    row: usize,
    col: usize,
};

fn promptEditableRowWidth(prompt_label: []const u8, cols: usize, row: usize) usize {
    const content_width = if (cols > 4) cols - 4 else 1;
    if (row == 0) {
        return @max(@as(usize, 1), content_width -| (prompt_label.len + 1));
    }
    return content_width;
}

fn advancePromptVisualCursor(prompt_label: []const u8, cols: usize, row: *usize, col: *usize, ch: u8) void {
    if (ch == '\r') return;
    if (ch == '\n') {
        row.* += 1;
        col.* = 0;
        return;
    }

    col.* += 1;
    const row_width = promptEditableRowWidth(prompt_label, cols, row.*);
    if (col.* >= row_width) {
        row.* += 1;
        col.* = 0;
    }
}

fn promptCursorVisualPos(prompt_label: []const u8, input_text: []const u8, cursor: usize, cols: usize) PromptCursorVisualPos {
    var row: usize = 0;
    var col: usize = 0;
    const clamped = @min(cursor, input_text.len);
    var idx: usize = 0;
    while (idx < clamped) : (idx += 1) {
        advancePromptVisualCursor(prompt_label, cols, &row, &col, input_text[idx]);
    }
    return .{ .row = row, .col = col };
}

fn absDiff(a: usize, b: usize) usize {
    return if (a >= b) a - b else b - a;
}

fn movePromptCursorVertical(prompt_label: []const u8, input_text: []const u8, cursor: *usize, cols: usize, direction: PromptCursorRowDirection) bool {
    const current = promptCursorVisualPos(prompt_label, input_text, cursor.*, cols);
    const target_row = switch (direction) {
        .up => if (current.row == 0) return false else current.row - 1,
        .down => current.row + 1,
    };

    var row: usize = 0;
    var col: usize = 0;
    var idx: usize = 0;
    var found_row = false;
    var best_index: ?usize = null;
    var best_distance: usize = std.math.maxInt(usize);
    var best_col: usize = 0;

    while (true) {
        if (row == target_row) {
            found_row = true;
            const distance = absDiff(col, current.col);
            if (best_index == null or distance < best_distance or (distance == best_distance and col > best_col)) {
                best_index = idx;
                best_distance = distance;
                best_col = col;
            }
        }

        if (idx == input_text.len) break;
        advancePromptVisualCursor(prompt_label, cols, &row, &col, input_text[idx]);
        idx += 1;
    }

    if (!found_row) return false;
    cursor.* = best_index orelse return false;
    return true;
}

const MAX_PROMPT_STARTER_SUGGESTIONS = 2;
const MAX_PROMPT_FOOTER_ROWS = 8;
const MAX_QUEUED_PREVIEW_ROWS = 3;
const QUEUED_PREVIEW_WIDTH = 96;
const MAX_COMMAND_SUGGESTIONS = 8;

const StarterSuggestion = struct {
    text: []const u8,
    tag: []const u8,
    description: []const u8,
};

const StarterSuggestionSet = struct {
    items: [MAX_PROMPT_STARTER_SUGGESTIONS]StarterSuggestion = undefined,
    count: usize = 0,

    fn visible(self: *const @This()) []const StarterSuggestion {
        return self.items[0..self.count];
    }
};

const PromptFooterRows = struct {
    rows: [MAX_PROMPT_FOOTER_ROWS]repl_footer_mod.Row = undefined,
    count: usize = 0,
    selected_index: ?usize = null,

    fn push(self: *@This(), row: repl_footer_mod.Row) void {
        if (self.count >= self.rows.len) return;
        self.rows[self.count] = row;
        self.count += 1;
    }

    fn visible(self: *const @This()) []const repl_footer_mod.Row {
        return self.rows[0..self.count];
    }
};

const CommandSuggestion = struct {
    source: repl_footer_mod.SuggestionSource,
    text: []const u8,
    primary: []const u8,
    secondary: []const u8,
};

const CommandSuggestionSet = struct {
    items: [MAX_COMMAND_SUGGESTIONS]CommandSuggestion = undefined,
    count: usize = 0,

    fn visible(self: *const @This()) []const CommandSuggestion {
        return self.items[0..self.count];
    }

    fn push(self: *@This(), item: CommandSuggestion) void {
        for (self.visible()) |existing| {
            if (std.mem.eql(u8, existing.text, item.text) and std.mem.eql(u8, existing.primary, item.primary)) return;
        }
        if (self.count >= self.items.len) return;
        self.items[self.count] = item;
        self.count += 1;
    }
};

const DynamicCommandSuggestion = struct {
    source: repl_footer_mod.SuggestionSource,
    text: []u8,
    primary: []u8,
    secondary: []u8,

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.primary);
        allocator.free(self.secondary);
    }
};

const DynamicCommandSuggestionCache = struct {
    items: std.array_list.Managed(DynamicCommandSuggestion),

    fn init(allocator: std.mem.Allocator) @This() {
        return .{ .items = std.array_list.Managed(DynamicCommandSuggestion).init(allocator) };
    }

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.items.deinit();
    }

    fn clear(self: *@This(), allocator: std.mem.Allocator) void {
        for (self.items.items) |*item| item.deinit(allocator);
        self.items.clearRetainingCapacity();
    }

    fn appendFromCommand(self: *@This(), allocator: std.mem.Allocator, handler: Handler, command: []const u8) void {
        const cmd_cb = handler.command orelse return;
        const maybe_output = cmd_cb(handler.ctx, allocator, command) catch return;
        defer if (maybe_output) |output| allocator.free(output);
        const raw = maybe_output orelse return;

        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r\n");
            if (line.len == 0) continue;
            var parts = std.mem.splitScalar(u8, line, '\t');
            const kind_raw = parts.next() orelse continue;
            const text_raw = parts.next() orelse continue;
            const primary_raw = parts.next() orelse continue;
            const secondary_raw = parts.next() orelse "";
            const source: repl_footer_mod.SuggestionSource = if (std.mem.eql(u8, kind_raw, "agent"))
                .agent
            else if (std.mem.eql(u8, kind_raw, "team"))
                .team
            else if (std.mem.eql(u8, kind_raw, "mcp_resource"))
                .mcp_resource
            else if (std.mem.eql(u8, kind_raw, "mcp_prompt"))
                .mcp_prompt
            else
                .command;

            const text = allocator.dupe(u8, text_raw) catch continue;
            errdefer allocator.free(text);
            const primary = allocator.dupe(u8, primary_raw) catch continue;
            errdefer allocator.free(primary);
            const secondary = allocator.dupe(u8, secondary_raw) catch continue;
            errdefer allocator.free(secondary);

            self.items.append(.{
                .source = source,
                .text = text,
                .primary = primary,
                .secondary = secondary,
            }) catch break;
        }
    }
};

const MAX_PROMPT_STRIP_ITEMS = 14;
const MAX_TASK_STRIP_NOTIFICATIONS = 3;
const MAX_UI_NOTIFICATIONS = 4;
const STRIP_TEXT_WIDTH = 192;

const PromptStripItems = struct {
    items: [MAX_PROMPT_STRIP_ITEMS]repl_footer_mod.StripItem = undefined,
    count: usize = 0,
    /// Backing storage for the three strip titles that have to be formatted
    /// rather than pointed at an existing string (the sandbox-violation
    /// count, and the two "+N more" overflow titles). A `StripItem.title` is
    /// a borrowed slice, so formatting into a
    /// buffer local to the branch that builds it left the pushed item
    /// pointing into a dead stack frame -- it read correctly on macOS purely
    /// because nothing had reused those bytes yet, and read as garbage on
    /// Linux. Same shape as `QueuePreviewSnapshot`, which keeps its row
    /// bytes beside the slices for exactly this reason.
    sandbox_title_buf: [64]u8 = undefined,
    queue_overflow_title_buf: [48]u8 = undefined,
    task_overflow_title_buf: [48]u8 = undefined,

    fn push(self: *@This(), item: repl_footer_mod.StripItem) void {
        if (self.count >= self.items.len) return;
        self.items[self.count] = item;
        self.count += 1;
    }

    fn visible(self: *const @This()) []const repl_footer_mod.StripItem {
        return self.items[0..self.count];
    }
};

const QueuePreviewSnapshot = struct {
    buffers: [MAX_QUEUED_PREVIEW_ROWS][QUEUED_PREVIEW_WIDTH]u8 = undefined,
    items: [MAX_QUEUED_PREVIEW_ROWS][]const u8 = @splat(""),
    count: usize = 0,
    overflow_count: usize = 0,
};

const OwnedStringQueue = struct {
    items: std.array_list.Managed([]u8),

    fn init(allocator: std.mem.Allocator) @This() {
        return .{ .items = std.array_list.Managed([]u8).init(allocator) };
    }

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        for (self.items.items) |item| allocator.free(item);
        self.items.deinit();
    }

    fn appendOwned(self: *@This(), owned: []u8) !void {
        try self.items.append(owned);
    }

    fn popFirstOwned(self: *@This()) ?[]u8 {
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0);
    }

    fn count(self: *const @This()) usize {
        return self.items.items.len;
    }
};

const TaskNotificationStripState = struct {
    title_buffers: [MAX_TASK_STRIP_NOTIFICATIONS][64]u8 = undefined,
    body_buffers: [MAX_TASK_STRIP_NOTIFICATIONS][STRIP_TEXT_WIDTH]u8 = undefined,
    title_items: [MAX_TASK_STRIP_NOTIFICATIONS][]const u8 = @splat(""),
    body_items: [MAX_TASK_STRIP_NOTIFICATIONS][]const u8 = @splat(""),
    count: usize = 0,
    overflow_count: usize = 0,

    fn clear(self: *@This()) void {
        self.* = .{};
    }

    fn append(self: *@This(), status: []const u8, message: []const u8) void {
        if (self.count >= MAX_TASK_STRIP_NOTIFICATIONS) {
            self.overflow_count += 1;
            return;
        }
        const idx = self.count;
        self.title_items[idx] = std.fmt.bufPrint(&self.title_buffers[idx], "task {s}", .{status}) catch "task";
        self.body_items[idx] = clipEndIntoLocal(&self.body_buffers[idx], message, self.body_buffers[idx].len);
        self.count += 1;
    }

    fn dismissAt(self: *@This(), index: usize) bool {
        if (index >= self.count) return false;
        var idx = index;
        while (idx + 1 < self.count) : (idx += 1) {
            self.title_items[idx] = self.title_items[idx + 1];
            self.body_items[idx] = self.body_items[idx + 1];
        }
        self.count -= 1;
        self.title_items[self.count] = "";
        self.body_items[self.count] = "";
        return true;
    }

    fn clearOverflow(self: *@This()) bool {
        if (self.overflow_count == 0) return false;
        self.overflow_count = 0;
        return true;
    }
};

const UiNotificationQueue = struct {
    title_buffers: [MAX_UI_NOTIFICATIONS][64]u8 = undefined,
    body_buffers: [MAX_UI_NOTIFICATIONS][STRIP_TEXT_WIDTH]u8 = undefined,
    tag_buffers: [MAX_UI_NOTIFICATIONS][24]u8 = undefined,
    title_items: [MAX_UI_NOTIFICATIONS][]const u8 = @splat(""),
    body_items: [MAX_UI_NOTIFICATIONS][]const u8 = @splat(""),
    tag_items: [MAX_UI_NOTIFICATIONS][]const u8 = @splat(""),
    tone_items: [MAX_UI_NOTIFICATIONS]repl_footer_mod.NoticeTone = @splat(.plain),
    count: usize = 0,

    fn dismissAt(self: *@This(), index: usize) bool {
        if (index >= self.count) return false;
        var idx = index;
        while (idx + 1 < self.count) : (idx += 1) {
            self.title_items[idx] = self.title_items[idx + 1];
            self.body_items[idx] = self.body_items[idx + 1];
            self.tag_items[idx] = self.tag_items[idx + 1];
            self.tone_items[idx] = self.tone_items[idx + 1];
        }
        self.count -= 1;
        self.title_items[self.count] = "";
        self.body_items[self.count] = "";
        self.tag_items[self.count] = "";
        self.tone_items[self.count] = .plain;
        return true;
    }

    fn push(
        self: *@This(),
        title: []const u8,
        body: []const u8,
        tag: []const u8,
        tone: repl_footer_mod.NoticeTone,
    ) void {
        const trimmed_title = std.mem.trim(u8, title, " \t\r\n");
        const trimmed_body = std.mem.trim(u8, body, " \t\r\n");
        const title_source = if (trimmed_title.len > 0) trimmed_title else trimmed_body;
        const body_source = if (trimmed_title.len > 0) trimmed_body else "";
        if (title_source.len == 0) return;

        var duplicate_index: ?usize = null;
        var idx: usize = 0;
        while (idx < self.count) : (idx += 1) {
            if (std.mem.eql(u8, self.title_items[idx], title_source) and
                std.mem.eql(u8, self.body_items[idx], body_source))
            {
                duplicate_index = idx;
                break;
            }
        }
        if (duplicate_index) |existing| {
            _ = self.dismissAt(existing);
        } else if (self.count >= self.title_items.len) {
            _ = self.dismissAt(0);
        }

        if (self.count >= self.title_items.len) return;
        const insert_at = self.count;
        self.count += 1;
        self.title_items[insert_at] = clipEndIntoLocal(&self.title_buffers[insert_at], title_source, self.title_buffers[insert_at].len);
        self.body_items[insert_at] = clipEndIntoLocal(&self.body_buffers[insert_at], body_source, self.body_buffers[insert_at].len);
        const tag_source = std.mem.trim(u8, tag, " \t\r\n");
        self.tag_items[insert_at] = clipEndIntoLocal(
            &self.tag_buffers[insert_at],
            if (tag_source.len > 0) tag_source else "note",
            self.tag_buffers[insert_at].len,
        );
        self.tone_items[insert_at] = tone;
    }
};

const RuntimeStripBanner = struct {
    title_buffer: [64]u8 = undefined,
    body_buffer: [160]u8 = undefined,
    tag_buffer: [24]u8 = undefined,
    title: []const u8 = "",
    body: []const u8 = "",
    tag: []const u8 = "",
    tone: repl_footer_mod.NoticeTone = .dim,
};

fn suggestionRow(tag: []const u8, primary: []const u8, secondary: []const u8, source: repl_footer_mod.SuggestionSource) repl_footer_mod.Row {
    return .{
        .kind = .suggestion,
        .primary = primary,
        .secondary = secondary,
        .tag = if (tag.len > 0) tag else repl_footer_mod.defaultTag(.suggestion, source),
        .source = source,
        .tone = .plain,
        .selectable = true,
    };
}

fn collectStarterSuggestions(
    example_prompt: ?[]const u8,
    history_prompt: ?[]const u8,
    input_text: []const u8,
    submitted_prompt_count: usize,
    selection: *usize,
) StarterSuggestionSet {
    var out = StarterSuggestionSet{};
    if (input_text.len != 0 or submitted_prompt_count > 0) {
        selection.* = 0;
        return out;
    }

    if (example_prompt) |prompt| {
        const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
        if (trimmed.len > 0) {
            out.items[out.count] = .{
                .text = trimmed,
                .tag = "start",
                .description = "workspace starter prompt",
            };
            out.count += 1;
        }
    }

    if (history_prompt) |prompt| {
        const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
        if (trimmed.len > 0) {
            var duplicate = false;
            for (out.visible()) |existing| {
                if (std.mem.eql(u8, existing.text, trimmed)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate and out.count < out.items.len) {
                out.items[out.count] = .{
                    .text = trimmed,
                    .tag = "recent",
                    .description = "recent workspace prompt",
                };
                out.count += 1;
            }
        }
    }

    if (out.count == 0) {
        selection.* = 0;
    } else if (selection.* >= out.count) {
        selection.* = out.count - 1;
    }
    return out;
}

fn computePromptSuggestion(example_prompt: ?[]const u8, input_text: []const u8, submitted_prompt_count: usize) []const u8 {
    if (input_text.len != 0) return "";
    if (submitted_prompt_count > 0) return "";
    return example_prompt orelse "";
}

/// commands-17: the /tui reply text, factored out for unit testing
/// (the interactive line-processing loop that calls this isn't
/// unit-testable directly). `requested` is the trimmed argument after
/// `/tui` ("" for the bare form); `use_fullscreen` is the session's
/// actual active renderer, decided once at startup.
pub fn buildTuiCommandMessage(buf: []u8, requested: []const u8, use_fullscreen: bool) []const u8 {
    const active_name: []const u8 = if (use_fullscreen) "fullscreen" else "default";
    if (requested.len == 0) {
        return std.fmt.bufPrint(buf, "tui renderer: {s}", .{active_name}) catch "tui renderer status unavailable";
    }
    if (!std.mem.eql(u8, requested, "default") and !std.mem.eql(u8, requested, "fullscreen")) {
        return std.fmt.bufPrint(buf, "usage: /tui [default|fullscreen] (active: {s})", .{active_name}) catch "usage: /tui [default|fullscreen]";
    }
    if (std.mem.eql(u8, requested, active_name)) {
        return std.fmt.bufPrint(buf, "tui renderer already {s}", .{active_name}) catch "tui renderer unchanged";
    }
    return std.fmt.bufPrint(
        buf,
        "switching the tui renderer mid-session isn't supported yet -- relaunch {s} --no-fullscreen to use the {s} renderer",
        .{ if (std.mem.eql(u8, requested, "default")) "with" else "without", requested },
    ) catch "switching the tui renderer mid-session isn't supported yet";
}

/// repl-ux-missed-129 / sessions-storage-11: what a given idle-composer
/// Escape press should do, and the press-count carried into the next
/// press. Pure so the double-tap detection/branching is unit-testable
/// without driving the interactive key-read loop.
pub const IdleEscapeOutcome = enum { none, show_hint, clear_input, open_rewind };
pub const IdleEscapeDecision = struct {
    outcome: IdleEscapeOutcome,
    next_press_count: usize,
};

/// Is the composer in shell mode with nothing typed after the prefix?
///
/// zcode represents shell mode as the documented `!` prefix sitting in the
/// input buffer rather than as a separate editor state, so the documented
/// "empty prompt" that shell mode is exited from is a buffer holding only
/// that prefix. Trailing whitespace counts as empty: `"! "` has had nothing
/// typed into it either.
///
/// bench tui `escape-leaves-shell-mode-so-the-next-line-is-a-prompt`. The
/// docs give three exit keys -- "Exit with `Escape`, `Backspace`, or
/// `Ctrl+U` on an empty prompt" -- and two of them already worked by
/// construction, because the prefix is a single character on an otherwise
/// empty line and both Backspace and Ctrl+U remove it. Escape was the one
/// with no effect, which left the `!` in place so the NEXT line the user
/// typed ran as a shell command instead of going to the model.
pub fn isShellModePrefixOnly(input: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, input, " \t"), "!");
}

/// `now_ms`/`last_escape_ms` reset the double-tap window after 3s of
/// inactivity, mirroring the spinner's own mid-turn escape-press counter
/// (repl_spinner.zig) so both surfaces agree on how fast a "double tap"
/// must be. A second press within the window either clears a non-empty
/// draft or, when the composer is already empty, opens the rewind
/// picker; a first press against a non-empty draft shows the "Esc again
/// to clear" discoverability hint (edualc usePromptInputPlaceholder.ts;
/// cc_strings.txt key:"escape-again-to-clear").
pub fn classifyIdleEscapePress(now_ms: i64, last_escape_ms: i64, press_count_before: usize, input_is_empty: bool) IdleEscapeDecision {
    const press_count: usize = if (now_ms - last_escape_ms > 3000) 1 else press_count_before + 1;
    if (press_count >= 2) {
        return .{ .outcome = if (input_is_empty) .open_rewind else .clear_input, .next_press_count = 0 };
    }
    return .{ .outcome = if (input_is_empty) .none else .show_hint, .next_press_count = press_count };
}

/// repl-ux-05: cap on how many once-per-second ticks the "Press up to edit
/// queued messages" discoverability hint is shown before falling back to
/// the normal placeholder, mirroring the reference's budgeted
/// `queuedCommandUpHintCount` (cc_strings.txt) without needing a new
/// persisted config key -- the budget is per-session here, reset to 0 at
/// the start of every REPL launch.
const QUEUED_UP_HINT_TICK_CAP: usize = 5;

/// repl-ux-05 / repl-ux-09: choose the dim in-box placeholder shown while
/// the composer is empty. Priority order:
///  1. "Press up to edit queued messages" (edualc
///     usePromptInputPlaceholder.ts:50-54) while there is an editable
///     queued message and the hint hasn't exhausted its per-session budget
///     -- beats the starter suggestion so the user learns Up recalls it.
///  2. A "start"-tagged example prompt, wrapped in `Try "..."` the same
///     way the one-time startup banner tip already is (cc_strings.txt:
///     `` `Try "${sample}"` ``) -- previously shown as the bare example
///     text with no quoting.
///  3. A "recent"-tagged real recalled prompt shown as-is: it is an
///     actual past prompt, not a hypothetical example, so it is not
///     wrapped in the "Try" framing.
fn computeIdlePlaceholder(
    buf: []u8,
    has_editable_queued_prompt: bool,
    up_hint_shown_ticks: usize,
    starter_text: []const u8,
    starter_tag: []const u8,
) []const u8 {
    if (has_editable_queued_prompt and up_hint_shown_ticks < QUEUED_UP_HINT_TICK_CAP) {
        return "Press up to edit queued messages";
    }
    if (starter_text.len == 0) return "";
    if (std.mem.eql(u8, starter_tag, "start")) {
        return std.fmt.bufPrint(buf, "Try \"{s}\"", .{starter_text}) catch starter_text;
    }
    return starter_text;
}

fn insertPromptAttachmentToken(
    allocator: std.mem.Allocator,
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    attachments: *repl_attachments_mod.Store,
    kind: repl_attachments_mod.Kind,
    path: []const u8,
) !void {
    const id = try attachments.add(allocator, kind, path);
    var token_buf: [64]u8 = undefined;
    const token = repl_attachments_mod.buildStructuredToken(token_buf[0..], kind, id);
    var with_space_buf: [80]u8 = undefined;
    const with_space = std.fmt.bufPrint(&with_space_buf, "{s} ", .{token}) catch token;
    try repl_input_mod.insertInputBytesAt(input_buf, cursor, with_space);
}

/// Turn the composer's buffer into the prompt text that is actually sent.
///
/// A spooled paste is put back inline here: it is text the user typed, not a
/// file they referenced, and leaving it as an `@<spool path>` mention meant
/// `core/at_file_refs.zig` dropped it for being outside the workspace (which
/// is correct of at_file_refs -- see
/// `repl_attachments.compilePromptInliningPastes`). An image attachment keeps
/// its mention: that one is resolved by the image pipeline, not by the text
/// prompt.
fn compilePromptForSubmit(
    allocator: std.mem.Allocator,
    input_text: []const u8,
    attachments: *const repl_attachments_mod.Store,
) ![]u8 {
    return repl_attachments_mod.compilePromptInliningPastes(allocator, input_text, attachments);
}

fn materializePromptForInput(
    allocator: std.mem.Allocator,
    input_text: []const u8,
    attachments: *repl_attachments_mod.Store,
) ![]u8 {
    return repl_attachments_mod.materializePrompt(allocator, input_text, attachments);
}

fn replaceInputFromPromptText(
    allocator: std.mem.Allocator,
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    attachments: *repl_attachments_mod.Store,
    text: []const u8,
) !void {
    const materialized = try materializePromptForInput(allocator, text, attachments);
    defer allocator.free(materialized);
    try replaceInput(input_buf, materialized);
    cursor.* = input_buf.items().len;
}

fn clipEndIntoLocal(out: []u8, text: []const u8, max_len: usize) []const u8 {
    if (out.len == 0 or max_len == 0) return "";
    const safe_max = @min(max_len, out.len);
    if (text.len <= safe_max or safe_max < 4) {
        const take = @min(text.len, safe_max);
        @memcpy(out[0..take], text[0..take]);
        return out[0..take];
    }

    const keep = safe_max - 3;
    @memcpy(out[0..keep], text[0..keep]);
    @memcpy(out[keep .. keep + 3], "...");
    return out[0..safe_max];
}

fn computeQueuedPromptNotice(out: []u8, queued_prompt: ?[]const u8, restore_to_editor: bool, plan_approved_pending: bool) []const u8 {
    if (out.len == 0) return "";
    if (queued_prompt) |queued| {
        const trimmed = std.mem.trim(u8, queued, " \t\r\n");
        if (trimmed.len == 0) {
            if (plan_approved_pending) return "queued approved plan";
            return if (restore_to_editor) "queued draft ready" else "queued prompt ready";
        }
        const label = if (plan_approved_pending)
            "queued plan: "
        else if (restore_to_editor)
            "queued draft: "
        else
            "queued: ";
        const budget = out.len -| label.len;
        if (budget == 0) return label[0..@min(label.len, out.len)];
        const snippet = clipEndIntoLocal(out[label.len..], trimmed, budget);
        @memcpy(out[0..label.len], label);
        return out[0 .. label.len + snippet.len];
    }
    if (plan_approved_pending) return "approved plan ready";
    return "";
}

fn snapshotQueuedPromptPreview(
    state: *SpinnerState,
    out: *QueuePreviewSnapshot,
) void {
    out.* = .{};
    state.mutex.lockUncancelable(rt.io);
    defer state.mutex.unlock(rt.io);

    const count = @min(state.prompt_queue_count, out.items.len);
    var idx: usize = 0;
    while (idx < count) : (idx += 1) {
        const len = @min(state.prompt_queue_lens[idx], out.buffers[idx].len);
        if (len == 0) continue;
        @memcpy(out.buffers[idx][0..len], state.prompt_queue[idx][0..len]);
        out.items[idx] = out.buffers[idx][0..len];
        out.count += 1;
    }
    if (state.prompt_queue_count > out.count) {
        out.overflow_count = state.prompt_queue_count - out.count;
    }
}

fn snapshotQueuedPromptBacklog(
    queue: *const OwnedStringQueue,
    out: *QueuePreviewSnapshot,
) void {
    out.* = .{};
    const count = @min(queue.items.items.len, out.items.len);
    var idx: usize = 0;
    while (idx < count) : (idx += 1) {
        const text = std.mem.trim(u8, queue.items.items[idx], " \t\r\n");
        const snippet = clipEndIntoLocal(&out.buffers[idx], text, out.buffers[idx].len);
        out.items[idx] = snippet;
        out.count += 1;
    }
    if (queue.items.items.len > out.count) {
        out.overflow_count = queue.items.items.len - out.count;
    }
}

fn appendTaskNotificationSummary(
    allocator: std.mem.Allocator,
    state: *TaskNotificationStripState,
    raw_line: []const u8,
) void {
    const notification_type = repl_session_mod.parseTaskNotificationField(raw_line, "type") orelse "";
    if (std.mem.eql(u8, notification_type, "idle_notification")) return;
    const status = repl_session_mod.parseTaskNotificationField(raw_line, "status") orelse "updated";
    const message_enc = repl_session_mod.parseTaskNotificationField(raw_line, "message") orelse "";
    const decoded = repl_session_mod.unescapeTaskTextAlloc(allocator, message_enc) catch allocator.dupe(u8, message_enc) catch null;
    defer if (decoded) |text| allocator.free(text);
    const message = if (decoded) |text| text else message_enc;
    var body_buf: [STRIP_TEXT_WIDTH]u8 = undefined;
    const body = if (message.len > 0)
        sanitizeText(message, body_buf[0..])
    else
        "(no details)";
    state.append(status, body);
}

fn pushPromptNotice(
    queue: *UiNotificationQueue,
    title: []const u8,
    body: []const u8,
    tag: []const u8,
    tone: repl_footer_mod.NoticeTone,
) void {
    queue.push(title, body, tag, tone);
}

fn buildRuntimeStripBanner(
    banner: *RuntimeStripBanner,
    tmux_state: []const u8,
    worktree_state: []const u8,
    agent_state: []const u8,
) void {
    banner.* = .{};

    const has_tmux = std.mem.trim(u8, tmux_state, " \t\r\n").len > 0;
    const has_worktree = std.mem.trim(u8, worktree_state, " \t\r\n").len > 0;
    const has_agent = std.mem.trim(u8, agent_state, " \t\r\n").len > 0;
    if (!has_tmux and !has_worktree and !has_agent) return;

    const title_raw = if (has_agent and has_tmux)
        "Agent session"
    else if (has_agent)
        "Active agent"
    else if (has_tmux)
        "Tmux session"
    else
        "Worktree context";
    const tag_raw = if (has_agent and has_tmux)
        "banner"
    else if (has_agent)
        "agent"
    else if (has_tmux)
        "tmux"
    else
        "tree";

    banner.title = copyTrimmedInto(&banner.title_buffer, title_raw);
    banner.tag = copyTrimmedInto(&banner.tag_buffer, tag_raw);
    banner.tone = if (has_agent or has_tmux) .accent else .dim;

    var pos: usize = 0;
    const pieces = [_][]const u8{ agent_state, tmux_state, worktree_state };
    for (pieces) |piece| {
        const trimmed = std.mem.trim(u8, piece, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (pos > 0) {
            const sep = " · ";
            if (pos + sep.len > banner.body_buffer.len) break;
            @memcpy(banner.body_buffer[pos .. pos + sep.len], sep);
            pos += sep.len;
        }
        const take = @min(trimmed.len, banner.body_buffer.len - pos);
        if (take == 0) break;
        @memcpy(banner.body_buffer[pos .. pos + take], trimmed[0..take]);
        pos += take;
        if (take < trimmed.len) break;
    }
    banner.body = banner.body_buffer[0..pos];
}

fn buildPromptStripItems(
    strip: *PromptStripItems,
    queued_prompt: ?[]const u8,
    restore_to_editor: bool,
    plan_approved_pending: bool,
    queue_snapshot: *const QueuePreviewSnapshot,
    task_notifications: *const TaskNotificationStripState,
    stashed_prompt: ?StashedPrompt,
    notifications: *const UiNotificationQueue,
    sandbox_violations: usize,
    runtime_banner: *const RuntimeStripBanner,
) void {
    if (queued_prompt) |queued| {
        const trimmed = std.mem.trim(u8, queued, " \t\r\n");
        strip.push(.{
            .kind = .queue,
            .title = if (plan_approved_pending)
                "Approved plan queued"
            else if (restore_to_editor)
                "Queued draft ready"
            else
                "Queued prompt ready",
            .body = if (trimmed.len > 0) trimmed else if (restore_to_editor) "restores into the composer" else "queued for the next turn",
            .tag = "queued",
            .tone = .accent,
            .focusable = true,
            .dismissable = true,
        });
    } else if (plan_approved_pending) {
        strip.push(.{
            .kind = .queue,
            .title = "Approved plan ready",
            .body = "waiting for the current turn to finish",
            .tag = "queued",
            .tone = .accent,
            .focusable = true,
            .dismissable = true,
        });
    }

    for (queue_snapshot.items[0..queue_snapshot.count]) |queued_preview| {
        if (queued_preview.len == 0) continue;
        strip.push(.{
            .kind = .queue,
            .title = "Queued next",
            .body = queued_preview,
            .tag = "queued",
            .tone = .dim,
            .focusable = true,
            .dismissable = true,
        });
    }
    if (queue_snapshot.overflow_count > 0) {
        const title = std.fmt.bufPrint(&strip.queue_overflow_title_buf, "+{d} more queued", .{queue_snapshot.overflow_count}) catch "more queued";
        strip.push(.{
            .kind = .queue,
            .title = title,
            .tag = "queued",
            .tone = .dim,
            .focusable = true,
            .dismissable = true,
        });
    }

    for (task_notifications.title_items[0..task_notifications.count], 0..) |title, idx| {
        strip.push(.{
            .kind = .task,
            .title = title,
            .body = task_notifications.body_items[idx],
            .tag = "task",
            .tone = .dim,
            .focusable = true,
            .dismissable = true,
        });
    }
    if (task_notifications.overflow_count > 0) {
        const title = std.fmt.bufPrint(&strip.task_overflow_title_buf, "+{d} more task updates", .{task_notifications.overflow_count}) catch "more task updates";
        strip.push(.{
            .kind = .task,
            .title = title,
            .tag = "task",
            .tone = .dim,
            .focusable = true,
            .dismissable = true,
        });
    }

    if (stashed_prompt != null) {
        strip.push(.{
            .kind = .stash,
            .title = "Stashed draft",
            .body = "auto-restores after submit",
            .tag = "stash",
            .tone = .plain,
            .focusable = true,
            .dismissable = true,
        });
    }

    for (notifications.title_items[0..notifications.count], 0..) |title, idx| {
        strip.push(.{
            .kind = .notification,
            .title = title,
            .body = notifications.body_items[idx],
            .tag = notifications.tag_items[idx],
            .tone = notifications.tone_items[idx],
            .focusable = true,
            .dismissable = true,
        });
    }

    // Sandbox-violation footer hint (ui-render-12). A single strip with a
    // count -- not one strip per violation -- mirrors the reference's
    // SandboxPromptFooterHint and avoids spamming the footer on a burst of
    // denials.
    if (sandbox_violations > 0) {
        const noun = if (sandbox_violations == 1) "violation" else "violations";
        // Formatted into the caller-owned struct, not a local: see
        // `PromptStripItems.sandbox_title_buf`.
        const title = std.fmt.bufPrint(&strip.sandbox_title_buf, "{d} sandbox {s}", .{ sandbox_violations, noun }) catch "sandbox violations";
        strip.push(.{
            .kind = .notification,
            .title = title,
            .body = "ctrl+o for details",
            .tag = "sandbox",
            .tone = .accent,
            .focusable = true,
            .dismissable = true,
        });
    }

    if (runtime_banner.title.len > 0 or runtime_banner.body.len > 0) {
        strip.push(.{
            .kind = .runtime,
            .title = runtime_banner.title,
            .body = runtime_banner.body,
            .tag = runtime_banner.tag,
            .tone = runtime_banner.tone,
            .focusable = true,
            .dismissable = false,
        });
    }
}

fn isReferenceTokenByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or switch (ch) {
        '_', '-', '.', '/', '\\', '~', ':', '[', ']', '(', ')' => true,
        else => false,
    };
}

fn normalizeReferenceQuery(query: []const u8) []const u8 {
    var normalized = query;
    if (std.mem.startsWith(u8, normalized, "./") or std.mem.startsWith(u8, normalized, ".\\")) {
        normalized = normalized[2..];
    } else if (std.mem.startsWith(u8, normalized, "~/") or std.mem.startsWith(u8, normalized, "~\\")) {
        normalized = normalized[2..];
    }
    if (normalized.len > 0 and (normalized[0] == '/' or normalized[0] == '\\')) {
        normalized = normalized[1..];
    }
    return normalized;
}

fn pathNeedsReferenceQuotes(path: []const u8) bool {
    return std.mem.indexOfAny(u8, path, " \t") != null;
}

fn extractReferenceToken(input_text: []const u8, cursor: usize) ?ReferenceToken {
    const clamped_cursor = @min(cursor, input_text.len);
    if (clamped_cursor == 0 and (input_text.len == 0 or input_text[0] != '@')) return null;

    var at_pos_opt: ?usize = null;
    var idx = clamped_cursor;
    while (idx > 0) {
        idx -= 1;
        if (input_text[idx] == '\n' or input_text[idx] == '\r') break;
        if (input_text[idx] == '@' and (idx == 0 or std.ascii.isWhitespace(input_text[idx - 1]))) {
            at_pos_opt = idx;
            break;
        }
    }
    if (at_pos_opt == null and input_text.len > 0 and input_text[0] == '@') at_pos_opt = 0;

    const at_pos = at_pos_opt orelse return null;
    if (at_pos + 1 < input_text.len and input_text[at_pos + 1] == '"') {
        const content_start = at_pos + 2;
        var token_end = content_start;
        var closing_quote: ?usize = null;
        while (token_end < input_text.len) : (token_end += 1) {
            if (input_text[token_end] == '"') {
                closing_quote = token_end;
                break;
            }
            if (input_text[token_end] == '\n' or input_text[token_end] == '\r') break;
        }

        if (closing_quote) |quote_idx| {
            if (clamped_cursor > quote_idx + 1) return null;
            return .{
                .start = at_pos,
                .end = quote_idx + 1,
                .query = normalizeReferenceQuery(input_text[content_start..quote_idx]),
                .quoted = true,
            };
        }

        return .{
            .start = at_pos,
            .end = token_end,
            .query = normalizeReferenceQuery(input_text[content_start..token_end]),
            .quoted = true,
        };
    }

    var token_start = clamped_cursor;
    while (token_start > at_pos + 1 and isReferenceTokenByte(input_text[token_start - 1])) : (token_start -= 1) {}
    if (token_start == 0 or input_text[token_start - 1] != '@') return null;

    var token_end = clamped_cursor;
    while (token_end < input_text.len and isReferenceTokenByte(input_text[token_end])) : (token_end += 1) {}

    return .{
        .start = at_pos,
        .end = token_end,
        .query = normalizeReferenceQuery(input_text[token_start..token_end]),
        .quoted = false,
    };
}

fn pathBasename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse std.mem.lastIndexOfScalar(u8, path, '\\') orelse return path;
    if (slash + 1 >= path.len) return path;
    return path[slash + 1 ..];
}

fn pathDepth(path: []const u8) usize {
    var depth: usize = 0;
    for (path) |ch| {
        if (ch == '/' or ch == '\\') depth += 1;
    }
    return depth;
}

// These thin aliases used to be local duplicates of parse_helpers'
// versions. Re-exporting keeps call sites compact while collapsing
// the implementation down to one place so future tweaks (e.g. unicode
// case folding) only touch parse_helpers.
const eqlIgnoreCase = @import("../core/parse_helpers.zig").eqlIgnoreCase;
const startsWithIgnoreCase = @import("../core/parse_helpers.zig").startsWithIgnoreCase;
const indexOfIgnoreCase = @import("../core/parse_helpers.zig").indexOfIgnoreCase;

fn subsequenceSpanIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;

    var query_index: usize = 0;
    var first_match: ?usize = null;
    var last_match: usize = 0;

    for (haystack, 0..) |ch, idx| {
        if (std.ascii.toLower(ch) != std.ascii.toLower(needle[query_index])) continue;
        if (first_match == null) first_match = idx;
        last_match = idx;
        query_index += 1;
        if (query_index == needle.len) return last_match - first_match.? + 1;
    }
    return null;
}

fn referenceScore(path: []const u8, query: []const u8) ?i32 {
    const normalized_query = normalizeReferenceQuery(query);
    const length_penalty: i32 = @intCast(@min(path.len, 1024));
    const depth_penalty: i32 = @intCast(@min(pathDepth(path), 32) * 32);
    const basename = pathBasename(path);

    if (normalized_query.len == 0) {
        return 12_000 - depth_penalty - length_penalty;
    }
    if (eqlIgnoreCase(path, normalized_query)) {
        return 50_000 - length_penalty;
    }
    if (eqlIgnoreCase(basename, normalized_query)) {
        return 46_000 - length_penalty;
    }
    if (startsWithIgnoreCase(path, normalized_query)) {
        return 40_000 - length_penalty;
    }
    if (startsWithIgnoreCase(basename, normalized_query)) {
        return 35_000 - length_penalty;
    }
    if (indexOfIgnoreCase(path, normalized_query)) |offset| {
        const offset_penalty: i32 = @intCast(@min(offset, 1024) * 6);
        return 26_000 - offset_penalty - length_penalty;
    }
    if (subsequenceSpanIgnoreCase(path, normalized_query)) |span| {
        const span_penalty: i32 = @intCast(@min(span, 1024) * 4);
        return 18_000 - span_penalty - length_penalty;
    }
    return null;
}

fn referenceMatchBeats(score: i32, text: []const u8, other_score: i32, other_text: []const u8) bool {
    if (score != other_score) return score > other_score;
    if (text.len != other_text.len) return text.len < other_text.len;
    return std.mem.lessThan(u8, text, other_text);
}

fn insertReferenceMatch(out: *ReferenceSuggestions, item: ReferenceSuggestion, score: i32) void {
    if (out.count == MAX_REFERENCE_SUGGESTIONS) {
        const last_index = out.count - 1;
        if (!referenceMatchBeats(score, item.text, out.scores[last_index], out.matches[last_index].text)) return;
    }

    var pos: usize = if (out.count < MAX_REFERENCE_SUGGESTIONS) blk: {
        out.count += 1;
        break :blk out.count - 1;
    } else MAX_REFERENCE_SUGGESTIONS - 1;

    while (pos > 0 and referenceMatchBeats(score, item.text, out.scores[pos - 1], out.matches[pos - 1].text)) : (pos -= 1) {
        out.matches[pos] = out.matches[pos - 1];
        out.scores[pos] = out.scores[pos - 1];
    }

    out.matches[pos] = item;
    out.scores[pos] = score;
}

fn referenceDynamicScore(item: DynamicCommandSuggestion, query: []const u8) ?i32 {
    const normalized_query = normalizeReferenceQuery(query);
    const text = item.text;
    const primary = item.primary;
    const length_penalty: i32 = @intCast(@min(text.len, 1024));

    if (normalized_query.len == 0) {
        return 11_000 - length_penalty;
    }
    if (eqlIgnoreCase(text, normalized_query)) {
        return 48_000 - length_penalty;
    }
    if (eqlIgnoreCase(primary, normalized_query)) {
        return 44_000 - length_penalty;
    }
    if (startsWithIgnoreCase(text, normalized_query)) {
        return 39_000 - length_penalty;
    }
    if (startsWithIgnoreCase(primary, normalized_query)) {
        return 35_000 - length_penalty;
    }
    if (indexOfIgnoreCase(text, normalized_query)) |offset| {
        const offset_penalty: i32 = @intCast(@min(offset, 1024) * 6);
        return 27_000 - offset_penalty - length_penalty;
    }
    if (indexOfIgnoreCase(primary, normalized_query)) |offset| {
        const offset_penalty: i32 = @intCast(@min(offset, 1024) * 6);
        return 24_000 - offset_penalty - length_penalty;
    }
    if (subsequenceSpanIgnoreCase(text, normalized_query)) |span| {
        const span_penalty: i32 = @intCast(@min(span, 1024) * 4);
        return 18_000 - span_penalty - length_penalty;
    }
    if (subsequenceSpanIgnoreCase(primary, normalized_query)) |span| {
        const span_penalty: i32 = @intCast(@min(span, 1024) * 4);
        return 16_000 - span_penalty - length_penalty;
    }
    return null;
}

fn collectReferenceSuggestions(
    items: []const repl_quick_open_mod.Item,
    dynamic_cache: *const DynamicCommandSuggestionCache,
    input_text: []const u8,
    cursor: usize,
) ReferenceSuggestions {
    var out = ReferenceSuggestions{};
    const token = extractReferenceToken(input_text, cursor) orelse return out;
    out.token = token;

    for (items) |item| {
        const score = referenceScore(item.path, token.query) orelse continue;
        // A file row is its path and nothing else.
        insertReferenceMatch(&out, .{
            .source = .reference,
            .text = item.path,
            .primary = item.path,
            .secondary = "",
        }, score);
    }

    for (dynamic_cache.items.items) |item| {
        const score = referenceDynamicScore(item, token.query) orelse continue;
        insertReferenceMatch(&out, .{
            .source = item.source,
            .text = item.text,
            .primary = item.primary,
            .secondary = item.secondary,
        }, score);
    }

    return out;
}

fn formatReferenceCompletion(
    out: []u8,
    path: []const u8,
    force_quotes: bool,
    complete: bool,
    trailing_space: bool,
) []const u8 {
    if (out.len == 0) return "";

    const use_quotes = force_quotes or pathNeedsReferenceQuotes(path);
    var pos: usize = 0;
    out[pos] = '@';
    pos += 1;

    if (use_quotes and pos < out.len) {
        out[pos] = '"';
        pos += 1;
    }

    const take = @min(path.len, out.len - pos);
    if (take > 0) {
        @memcpy(out[pos .. pos + take], path[0..take]);
        pos += take;
    }

    if (use_quotes and complete and pos < out.len) {
        out[pos] = '"';
        pos += 1;
    }

    if (trailing_space and pos < out.len) {
        out[pos] = ' ';
        pos += 1;
    }

    return out[0..pos];
}

fn replaceInputRange(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    start: usize,
    end: usize,
    replacement: []const u8,
) !void {
    const clamped_start = @min(start, input_buf.items().len);
    const clamped_end = @min(@max(end, clamped_start), input_buf.items().len);

    var remove_index = clamped_start;
    while (remove_index < clamped_end) : (remove_index += 1) {
        _ = input_buf.orderedRemove(clamped_start);
    }

    var replacement_cursor = clamped_start;
    try insertInputBytesAt(input_buf, &replacement_cursor, replacement);
    cursor.* = replacement_cursor;
}

fn resetReferenceSuggestionSelection(selection: *usize, touched: *bool) void {
    selection.* = 0;
    touched.* = false;
}

fn syncReferenceSuggestionSelection(suggestions: *const ReferenceSuggestions, selection: *usize, touched: *bool) usize {
    if (suggestions.count == 0) {
        resetReferenceSuggestionSelection(selection, touched);
        return 0;
    }
    if (selection.* >= suggestions.count) {
        selection.* = suggestions.count - 1;
    }
    return suggestions.count;
}

fn acceptSelectedReferenceSuggestion(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    suggestions: *const ReferenceSuggestions,
    selection: usize,
) !bool {
    const token = suggestions.token orelse return false;
    const visible = suggestions.visible();
    if (selection >= visible.len) return false;

    var replacement_buf: [1024]u8 = undefined;
    const replacement = formatReferenceCompletion(replacement_buf[0..], visible[selection].text, token.quoted, true, true);
    const current = input_buf.items()[token.start..@min(token.end, input_buf.items().len)];
    if (std.mem.eql(u8, current, replacement)) {
        cursor.* = token.start + replacement.len;
        return false;
    }

    try replaceInputRange(input_buf, cursor, token.start, token.end, replacement);
    return true;
}

fn applyReferenceAutocomplete(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    hint_buf: *[320]u8,
    hint_len: *usize,
    suggestions: *const ReferenceSuggestions,
) !bool {
    const token = suggestions.token orelse return false;
    const visible = suggestions.visible();
    if (visible.len == 0) return false;

    if (visible.len == 1) {
        var replacement_buf: [1024]u8 = undefined;
        const replacement = formatReferenceCompletion(replacement_buf[0..], visible[0].text, token.quoted, true, true);
        try replaceInputRange(input_buf, cursor, token.start, token.end, replacement);
        clearHint(hint_len);
        return true;
    }

    var texts: [MAX_REFERENCE_SUGGESTIONS][]const u8 = undefined;
    for (visible, 0..) |item, idx| texts[idx] = item.text;
    const lcp = repl_input_mod.longestCommonPrefix(texts[0..visible.len]);
    if (lcp.len > token.query.len) {
        var replacement_buf: [1024]u8 = undefined;
        const replacement = formatReferenceCompletion(replacement_buf[0..], lcp, token.quoted, false, false);
        try replaceInputRange(input_buf, cursor, token.start, token.end, replacement);
        clearHint(hint_len);
        return true;
    }

    setHint(hint_buf, hint_len, "tab: use up/down to pick a reference");
    return false;
}

fn computeReferenceInlineGhostText(
    out: []u8,
    input_text: []const u8,
    cursor: usize,
    suggestions: *const ReferenceSuggestions,
    selection: usize,
    selection_touched: bool,
) []const u8 {
    const token = suggestions.token orelse return "";
    if (cursor != input_text.len or token.end != input_text.len) return "";

    const visible = suggestions.visible();
    if (visible.len == 0) return "";
    const current = input_text[token.start..token.end];

    var replacement_buf: [1024]u8 = undefined;

    if (selection_touched and selection < visible.len) {
        const replacement = formatReferenceCompletion(replacement_buf[0..], visible[selection].text, token.quoted, true, true);
        if (replacement.len > current.len and std.mem.startsWith(u8, replacement, current)) {
            const take = @min(replacement.len - current.len, out.len);
            @memcpy(out[0..take], replacement[current.len .. current.len + take]);
            return out[0..take];
        }
    }

    if (visible.len == 1) {
        const replacement = formatReferenceCompletion(replacement_buf[0..], visible[0].text, token.quoted, true, true);
        if (replacement.len > current.len and std.mem.startsWith(u8, replacement, current)) {
            const take = @min(replacement.len - current.len, out.len);
            @memcpy(out[0..take], replacement[current.len .. current.len + take]);
            return out[0..take];
        }
        return "";
    }

    var texts: [MAX_REFERENCE_SUGGESTIONS][]const u8 = undefined;
    for (visible, 0..) |item, idx| texts[idx] = item.text;
    const lcp = repl_input_mod.longestCommonPrefix(texts[0..visible.len]);
    const replacement = formatReferenceCompletion(replacement_buf[0..], lcp, token.quoted, false, false);
    if (replacement.len > current.len and std.mem.startsWith(u8, replacement, current)) {
        const take = @min(replacement.len - current.len, out.len);
        @memcpy(out[0..take], replacement[current.len .. current.len + take]);
        return out[0..take];
    }
    return "";
}

fn computeInlineGhostText(
    out: []u8,
    input_text: []const u8,
    cursor: usize,
    slash_selection: usize,
    slash_selection_touched: bool,
    reference_suggestions: *const ReferenceSuggestions,
    reference_selection: usize,
    reference_selection_touched: bool,
) []const u8 {
    const reference_ghost = computeReferenceInlineGhostText(
        out,
        input_text,
        cursor,
        reference_suggestions,
        reference_selection,
        reference_selection_touched,
    );
    if (reference_ghost.len > 0) return reference_ghost;

    if (cursor != input_text.len) return "";
    const suggestions = collectSlashSuggestions(input_text);
    const matches = suggestions.visible();
    if (suggestions.total_matches == 0 or matches.len == 0) return "";

    if (slash_selection_touched) {
        if (slashSuggestionAt(input_text, slash_selection)) |selected| {
            if (selected.len > input_text.len and std.mem.startsWith(u8, selected, input_text)) {
                return selected[input_text.len..];
            }
        }
    }

    if (suggestions.total_matches == 1) {
        const match = matches[0];
        if (match.len > input_text.len and std.mem.startsWith(u8, match, input_text)) {
            return match[input_text.len..];
        }
        return "";
    }

    const lcp = repl_input_mod.longestCommonPrefix(matches);
    if (lcp.len > input_text.len and std.mem.startsWith(u8, lcp, input_text)) {
        return lcp[input_text.len..];
    }
    return "";
}

fn appendQueueFooterRows(
    footer_rows: *PromptFooterRows,
    queued_prompt: ?[]const u8,
    restore_to_editor: bool,
    plan_approved_pending: bool,
    queue_snapshot: *const QueuePreviewSnapshot,
) void {
    if (queued_prompt) |queued| {
        const trimmed = std.mem.trim(u8, queued, " \t\r\n");
        footer_rows.push(.{
            .kind = .queue,
            .primary = if (trimmed.len > 0) trimmed else if (plan_approved_pending) "approved plan queued" else "queued prompt ready",
            .secondary = if (plan_approved_pending)
                "approved plan will run next"
            else if (restore_to_editor)
                "restores into the composer"
            else
                "queued for the next turn",
            .tag = "queued",
            .source = .queue,
            .tone = .accent,
        });
    } else if (plan_approved_pending) {
        footer_rows.push(.{
            .kind = .queue,
            .primary = "approved plan ready",
            .secondary = "waiting for the current turn to finish",
            .tag = "queued",
            .source = .queue,
            .tone = .accent,
        });
    }

    for (queue_snapshot.items[0..queue_snapshot.count]) |queued_preview| {
        const trimmed = std.mem.trim(u8, queued_preview, " \t\r\n");
        footer_rows.push(.{
            .kind = .queue,
            .primary = if (trimmed.len > 0) trimmed else "queued prompt",
            .secondary = "still pending",
            .tag = "queued",
            .source = .queue,
            .tone = .dim,
        });
    }

    if (queue_snapshot.overflow_count > 0) {
        var overflow_buf: [48]u8 = undefined;
        const text = std.fmt.bufPrint(&overflow_buf, "+{d} more queued", .{queue_snapshot.overflow_count}) catch "more queued";
        footer_rows.push(.{
            .kind = .notice,
            .primary = text,
            .secondary = "",
            .tag = "",
            .source = .notice,
            .tone = .dim,
        });
    }
}

fn appendStashFooterRow(footer_rows: *PromptFooterRows, stashed_prompt: ?StashedPrompt) void {
    if (stashed_prompt == null) return;
    footer_rows.push(.{
        .kind = .stash,
        .primary = "Stashed draft ready",
        .secondary = "Ctrl+S restores it into the composer",
        .tag = "stash",
        .source = .notice,
        .tone = .plain,
    });
}

fn appendStarterFooterRows(
    footer_rows: *PromptFooterRows,
    starters: []const StarterSuggestion,
    selection: usize,
) void {
    const start_index = footer_rows.count;
    for (starters) |starter| {
        footer_rows.push(suggestionRow(starter.tag, starter.text, starter.description, if (std.mem.eql(u8, starter.tag, "recent")) .history else .workspace));
    }
    if (starters.len > 0) {
        footer_rows.selected_index = start_index + @min(selection, starters.len - 1);
    }
}

fn appendReferenceFooterRows(
    footer_rows: *PromptFooterRows,
    suggestions: []const ReferenceSuggestion,
    selection: usize,
) void {
    const start_index = footer_rows.count;
    for (suggestions) |suggestion| {
        footer_rows.push(suggestionRow(
            repl_footer_mod.defaultTag(.suggestion, suggestion.source),
            suggestion.primary,
            suggestion.secondary,
            suggestion.source,
        ));
    }
    if (suggestions.len > 0) {
        footer_rows.selected_index = start_index + @min(selection, suggestions.len - 1);
    }
}

fn appendSlashFooterRows(
    footer_rows: *PromptFooterRows,
    suggestions: []const []const u8,
    selection: usize,
) void {
    const start_index = footer_rows.count;
    for (suggestions) |command| {
        footer_rows.push(suggestionRow("cmd", command, repl_help_mod.descriptionForUsagePrefix(command) orelse "", .command));
    }
    if (suggestions.len > 0) {
        footer_rows.selected_index = start_index + @min(selection, suggestions.len - 1);
    }
}

const QueueStripSelection = union(enum) {
    current,
    backlog: usize,
    overflow,
};

const TaskStripSelection = union(enum) {
    item: usize,
    overflow,
};

fn stripItemOrdinalOfKind(items: []const repl_footer_mod.StripItem, selected_idx: usize, kind: repl_footer_mod.StripKind) ?usize {
    if (selected_idx >= items.len or items[selected_idx].kind != kind) return null;
    var ordinal: usize = 0;
    for (items[0..selected_idx]) |item| {
        if (item.kind == kind) ordinal += 1;
    }
    return ordinal;
}

fn queueStripSelection(
    items: []const repl_footer_mod.StripItem,
    selected_idx: usize,
    queued_prompt: ?[]const u8,
    plan_approved_pending: bool,
    queue_snapshot: *const QueuePreviewSnapshot,
) ?QueueStripSelection {
    var ordinal = stripItemOrdinalOfKind(items, selected_idx, .queue) orelse return null;
    if (queued_prompt != null or plan_approved_pending) {
        if (ordinal == 0) return .current;
        ordinal -= 1;
    }
    if (ordinal < queue_snapshot.count) return .{ .backlog = ordinal };
    if (queue_snapshot.overflow_count > 0 and ordinal == queue_snapshot.count) return .overflow;
    return null;
}

fn taskStripSelection(items: []const repl_footer_mod.StripItem, selected_idx: usize, state: *const TaskNotificationStripState) ?TaskStripSelection {
    const ordinal = stripItemOrdinalOfKind(items, selected_idx, .task) orelse return null;
    if (ordinal < state.count) return .{ .item = ordinal };
    if (state.overflow_count > 0 and ordinal == state.count) return .overflow;
    return null;
}

fn notificationStripIndex(items: []const repl_footer_mod.StripItem, selected_idx: usize, notices: *const UiNotificationQueue) ?usize {
    const ordinal = stripItemOrdinalOfKind(items, selected_idx, .notification) orelse return null;
    if (ordinal >= notices.count) return null;
    return ordinal;
}

fn previousPromptStripIndex(items: []const repl_footer_mod.StripItem, current: ?usize) ?usize {
    if (items.len == 0) return null;
    if (current) |idx| {
        if (idx == 0) return null;
        return idx - 1;
    }
    return items.len - 1;
}

fn nextPromptStripIndex(items: []const repl_footer_mod.StripItem, current: ?usize) ?usize {
    if (items.len == 0) return null;
    if (current) |idx| {
        if (idx + 1 >= items.len) return null;
        return idx + 1;
    }
    return 0;
}

fn fetchCompactFooterState(
    allocator: std.mem.Allocator,
    handler: Handler,
    command: []const u8,
    out: []u8,
) []const u8 {
    const cmd_cb = handler.command orelse return "";
    const maybe_output = cmd_cb(handler.ctx, allocator, command) catch return "";
    defer if (maybe_output) |output| allocator.free(output);
    const raw = maybe_output orelse return "";
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or out.len == 0) return "";
    const take = @min(trimmed.len, out.len);
    @memcpy(out[0..take], trimmed[0..take]);
    return out[0..take];
}

/// Point the status line's model (and provider) at the runtime's active
/// one. Left as it was when the runtime cannot say.
fn refreshStatusModel(allocator: std.mem.Allocator, handler: Handler, options: *Options, model_buf: []u8, provider_buf: []u8) void {
    const cmd_cb = handler.command orelse return;
    const maybe_output = cmd_cb(handler.ctx, allocator, "__active_model") catch return;
    const raw = maybe_output orelse return;
    defer allocator.free(raw);
    const active = parseActiveModel(raw) orelse return;
    if (active.model.len > model_buf.len or active.provider.len > provider_buf.len) return;
    if (!std.mem.eql(u8, options.status_model, active.model)) {
        @memcpy(model_buf[0..active.model.len], active.model);
        options.status_model = model_buf[0..active.model.len];
    }
    if (!std.mem.eql(u8, options.status_provider, active.provider)) {
        @memcpy(provider_buf[0..active.provider.len], active.provider);
        options.status_provider = provider_buf[0..active.provider.len];
    }
}

/// "provider\nmodel" (the `__active_model` answer), split; null when either
/// half is missing.
fn parseActiveModel(raw: []const u8) ?struct { provider: []const u8, model: []const u8 } {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const nl = std.mem.indexOfScalar(u8, trimmed, '\n') orelse return null;
    const provider = std.mem.trim(u8, trimmed[0..nl], " \t\r");
    const model = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r");
    if (provider.len == 0 or model.len == 0) return null;
    return .{ .provider = provider, .model = model };
}

test "the status line's model follows the runtime's answer" {
    const active = parseActiveModel("local\nqwen2.5-coder\n").?;
    try std.testing.expectEqualStrings("local", active.provider);
    try std.testing.expectEqualStrings("qwen2.5-coder", active.model);
    try std.testing.expect(parseActiveModel("anthropic") == null);
    try std.testing.expect(parseActiveModel("\nmodel") == null);
}

fn copyTrimmedInto(out: []u8, raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or out.len == 0) return "";
    const take = @min(trimmed.len, out.len);
    @memcpy(out[0..take], trimmed[0..take]);
    return out[0..take];
}

fn reloadRuntimeKeybindingsUi(
    allocator: std.mem.Allocator,
    transcript: *UiTranscript,
    use_fullscreen: bool,
    writer: anytype,
    scroll_offset: usize,
    mode: SessionMode,
    options: *Options,
    runtime_keybindings: *keybindings_mod.RuntimeKeybindings,
    notifications: *UiNotificationQueue,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
) !void {
    runtime_keybindings.deinit(allocator);
    var report = keybindings_mod.loadRuntimeKeybindingsReport(allocator);
    runtime_keybindings.* = report.keybindings;
    options.keybindings = runtime_keybindings;
    // We moved `report.keybindings` into `runtime_keybindings`, so free only
    // the structured validation warnings the report still owns. (Reserved
    // conflicts are already surfaced via report.warning_count / std.log.)
    const validation_warning_count = report.warnings.items.len;
    defer report.warnings.deinit(allocator);

    // Combine reserved-binding warnings with the structured validation
    // warnings (invalid_context / invalid_action / duplicate / parse_error).
    const total_warnings = report.warning_count + validation_warning_count;
    const message = switch (report.status) {
        .loaded_file => if (total_warnings > 0)
            try std.fmt.allocPrint(allocator, "reloaded keybindings ({d} warning{s})", .{ total_warnings, if (total_warnings == 1) "" else "s" })
        else
            try allocator.dupe(u8, "reloaded keybindings"),
        .defaults_missing_file => try allocator.dupe(u8, "no keybindings file found; using defaults"),
        .defaults_parse_error => try allocator.dupe(u8, "keybindings parse failed; using defaults"),
    };
    defer allocator.free(message);
    setHint(input_hint_buf, input_hint_len, message);
    switch (report.status) {
        .loaded_file => pushPromptNotice(
            notifications,
            "Keybindings reloaded",
            if (total_warnings > 0) message else "prompt-side bindings updated",
            "keys",
            if (total_warnings > 0) .plain else .accent,
        ),
        .defaults_missing_file => pushPromptNotice(
            notifications,
            "Keybindings defaults",
            "no keybindings file found; using defaults",
            "keys",
            .plain,
        ),
        .defaults_parse_error => pushPromptNotice(
            notifications,
            "Keybindings fallback",
            "keybindings parse failed; using defaults",
            "keys",
            .plain,
        ),
    }

    if (use_fullscreen) {
        try transcript.appendLine(allocator, message);
        try renderFullScreen(writer, transcript, true, "", scroll_offset, message, mode, options.*);
    } else {
        try writeInlineNotice(allocator, writer, message, options.*);
    }
}

fn applySlashAutocomplete(
    input_buf: *std_io.StringBuilder,
    hint_buf: *[320]u8,
    hint_len: *usize,
) !void {
    return repl_input_mod.applySlashAutocomplete(input_buf, hint_buf, hint_len);
}

fn collectSlashSuggestions(input_text: []const u8) SlashSuggestions {
    return repl_input_mod.collectSlashSuggestions(input_text);
}

fn matchesCommandQuery(query: []const u8, candidate: []const u8) bool {
    if (query.len == 0) return true;
    if (startsWithIgnoreCase(candidate, query)) return true;
    if (indexOfIgnoreCase(candidate, query) != null) return true;
    // Subsequence fuzzy match: query chars appear in order within candidate,
    // case-insensitive (e.g. "dpl" matches "deploy"). Ranked below prefix and
    // substring matches by commandMatchRank.
    return subsequenceSpanIgnoreCase(candidate, query) != null;
}

/// Rank a candidate against a query for stable suggestion ordering. Higher is
/// better. Mirrors the precedence the reference uses: exact > prefix >
/// substring > subsequence > no-match. The usage-frequency boost (Task 8,
/// misc-utils-15) is added on top of this by the caller; until that lands the
/// boost is 0 and ordering degrades to prefix-first + alphabetical, already an
/// improvement over append order.
fn commandMatchRank(query: []const u8, candidate: []const u8) i32 {
    if (query.len == 0) return 1;
    if (eqlIgnoreCase(candidate, query)) return 5;
    if (startsWithIgnoreCase(candidate, query)) return 4;
    if (indexOfIgnoreCase(candidate, query) != null) return 3;
    if (subsequenceSpanIgnoreCase(candidate, query) != null) return 2;
    return 0;
}

/// Process-cached usage snapshot for suggestion ranking. The snapshot reads
/// `~/.zcode/skill-usage.json` once and is reused across every comparator call
/// and every keystroke within its TTL, so we never do disk I/O per keystroke
/// (the Task 8 footgun: `score` reads a cached snapshot, never per-comparison
/// disk). Rebuilt lazily when older than `usage_snapshot_ttl_ms`.
var usage_snapshot: ?skill_usage_mod.Snapshot = null;
var usage_snapshot_built_ms: i64 = 0;
const usage_snapshot_ttl_ms: i64 = 5_000;

/// Usage-frequency score hook for suggestion ranking (Task 8, misc-utils-15).
/// Returns `skill_usage.score(name)` from the cached snapshot; 0 for any name
/// with no recorded use (and for the whole map on any load failure).
fn commandUsageScore(name: []const u8) f64 {
    const now = clock.nowMillis();
    const stale = usage_snapshot == null or (now -| usage_snapshot_built_ms) >= usage_snapshot_ttl_ms;
    if (stale) {
        if (usage_snapshot) |*old| old.deinit();
        usage_snapshot = skill_usage_mod.snapshot(rt.gpa);
        usage_snapshot_built_ms = now;
    }
    return usage_snapshot.?.score(name);
}

/// Strip a leading `/` so `/deploy` and `deploy` rank identically against a
/// query and sort alphabetically by their bare name.
fn bareCommandName(text: []const u8) []const u8 {
    if (text.len > 0 and text[0] == '/') return text[1..];
    return text;
}

const CommandRankKey = struct {
    suggestion: CommandSuggestion,
    usage: f64,
    rank: i32,
};

fn commandRankLessThan(_: void, a: CommandRankKey, b: CommandRankKey) bool {
    // 1. Usage-frequency boost (descending). Equal scores fall through.
    if (a.usage != b.usage) return a.usage > b.usage;
    // 2. Match quality (descending): prefix beats substring beats subsequence.
    if (a.rank != b.rank) return a.rank > b.rank;
    // 3. Alphabetical by bare name (ascending) for a stable, deterministic tie-break.
    return std.mem.lessThan(u8, bareCommandName(a.suggestion.text), bareCommandName(b.suggestion.text));
}

const UsageScoreFn = *const fn ([]const u8) f64;

fn collectCommandSuggestions(
    input_text: []const u8,
    dynamic_cache: *const DynamicCommandSuggestionCache,
) CommandSuggestionSet {
    return collectCommandSuggestionsWith(input_text, dynamic_cache, commandUsageScore);
}

/// Core suggestion collection with an injectable usage-score function so the
/// ranking is unit-testable with deterministic scores (production passes
/// commandUsageScore). Gathers matching candidates (built-in + dynamic) into a
/// fixed buffer, stable-sorts by (usage desc, match-rank desc, alphabetical
/// asc), then pushes the best ones into the visible set.
fn collectCommandSuggestionsWith(
    input_text: []const u8,
    dynamic_cache: *const DynamicCommandSuggestionCache,
    usage_score_fn: UsageScoreFn,
) CommandSuggestionSet {
    var out = CommandSuggestionSet{};
    const query = repl_input_mod.slashAutocompleteQuery(input_text) orelse return out;

    // The cap is generous; overflow just drops the lowest-ranked extras, which
    // is acceptable for suggestions.
    const MAX_CANDIDATES = 256;
    var keys: [MAX_CANDIDATES]CommandRankKey = undefined;
    var count: usize = 0;

    // repl-slash-03: the FULL builtin match set, not the five-entry inline
    // preview window -- this menu ranks and scrolls, so clipping the builtin
    // half to five made most commands unreachable here.
    var builtin_buf: [MAX_CANDIDATES][]const u8 = undefined;
    const builtin = repl_input_mod.collectAllSlashSuggestions(input_text, builtin_buf[0..]);
    for (builtin) |command| {
        if (count >= MAX_CANDIDATES) break;
        keys[count] = .{
            .suggestion = .{
                .source = .command,
                .text = command,
                .primary = command,
                .secondary = repl_help_mod.descriptionForUsagePrefix(command) orelse "",
            },
            .usage = usage_score_fn(bareCommandName(command)),
            .rank = commandMatchRank(query, command),
        };
        count += 1;
    }

    for (dynamic_cache.items.items) |item| {
        if (count >= MAX_CANDIDATES) break;
        if (repl_input_mod.slashSubcommandHidden(query, item.text)) continue;
        const rank_text = commandMatchRank(query, item.text);
        const rank_primary = commandMatchRank(query, item.primary);
        const rank = @max(rank_text, rank_primary);
        if (rank == 0) continue;
        keys[count] = .{
            .suggestion = .{
                .source = item.source,
                .text = item.text,
                .primary = item.primary,
                .secondary = item.secondary,
            },
            .usage = usage_score_fn(bareCommandName(item.text)),
            .rank = rank,
        };
        count += 1;
    }

    std.mem.sort(CommandRankKey, keys[0..count], {}, commandRankLessThan);

    for (keys[0..count]) |key| out.push(key.suggestion);

    return out;
}

fn appendCommandFooterRows(
    footer_rows: *PromptFooterRows,
    suggestions: []const CommandSuggestion,
    selection: usize,
) void {
    const start_index = footer_rows.count;
    for (suggestions) |suggestion| {
        // The menu shows what Enter will insert ("/agent reviewer"), not the
        // catalogue label ("agent:reviewer").
        const shown = if (suggestion.text.len > 0 and suggestion.text[0] == '/') suggestion.text else suggestion.primary;
        footer_rows.push(suggestionRow(
            repl_footer_mod.defaultTag(.suggestion, suggestion.source),
            shown,
            suggestion.secondary,
            suggestion.source,
        ));
    }
    if (suggestions.len > 0) {
        footer_rows.selected_index = start_index + @min(selection, suggestions.len - 1);
    }
}

/// The key a dismissed suggestion menu is remembered by: the draft it was
/// closed on.
fn suggestionMenuKey(input: []const u8) u64 {
    return std.hash.Wyhash.hash(0x6d656e75, input);
}

/// Whether the slash/@ menu the user closed with Esc should stay closed:
/// true while the draft is still the one it was closed on. Any edit forgets
/// the dismissal, so typing opens the menu again.
fn suggestionMenuStillDismissed(dismissed: *?u64, input: []const u8) bool {
    const key = dismissed.* orelse return false;
    if (key == suggestionMenuKey(input)) return true;
    dismissed.* = null;
    return false;
}

test "an Esc-closed suggestion menu stays closed until the draft changes" {
    var dismissed: ?u64 = suggestionMenuKey("/mo");
    try std.testing.expect(suggestionMenuStillDismissed(&dismissed, "/mo"));
    try std.testing.expect(suggestionMenuStillDismissed(&dismissed, "/mo"));
    try std.testing.expect(!suggestionMenuStillDismissed(&dismissed, "/mod"));
    try std.testing.expectEqual(@as(?u64, null), dismissed);
    try std.testing.expect(!suggestionMenuStillDismissed(&dismissed, "/mo"));
}

fn syncCommandSuggestionSelection(suggestions: *const CommandSuggestionSet, selection: *usize, touched: *bool) usize {
    if (suggestions.count == 0) {
        resetSlashSuggestionSelection(selection, touched);
        return 0;
    }
    if (selection.* >= suggestions.count) selection.* = suggestions.count - 1;
    return suggestions.count;
}

fn acceptSelectedCommandSuggestion(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    suggestions: *const CommandSuggestionSet,
    selection: usize,
) !bool {
    const visible = suggestions.visible();
    if (selection >= visible.len) return false;
    const suggestion = visible[selection];
    if (std.mem.eql(u8, input_buf.items(), suggestion.text)) {
        cursor.* = input_buf.items().len;
        return false;
    }
    try replaceInput(input_buf, suggestion.text);
    cursor.* = input_buf.items().len;
    return true;
}

fn willCommandAutocompleteMutate(input_text: []const u8, suggestions: *const CommandSuggestionSet) bool {
    if (repl_input_mod.slashAutocompleteQuery(input_text) == null) return false;
    const visible = suggestions.visible();
    if (visible.len == 0) return false;
    if (visible.len == 1) return !std.mem.eql(u8, visible[0].text, input_text);

    var texts: [MAX_COMMAND_SUGGESTIONS][]const u8 = undefined;
    for (visible, 0..) |item, idx| texts[idx] = item.text;
    const lcp = repl_input_mod.longestCommonPrefix(texts[0..visible.len]);
    return lcp.len > input_text.len;
}

fn applyCommandAutocomplete(
    input_buf: *std_io.StringBuilder,
    hint_buf: *[320]u8,
    hint_len: *usize,
    suggestions: *const CommandSuggestionSet,
) !void {
    const visible = suggestions.visible();
    if (visible.len == 0) return;
    if (visible.len == 1) {
        try replaceInput(input_buf, visible[0].text);
        clearHint(hint_len);
        return;
    }

    var texts: [MAX_COMMAND_SUGGESTIONS][]const u8 = undefined;
    for (visible, 0..) |item, idx| texts[idx] = item.text;
    const lcp = repl_input_mod.longestCommonPrefix(texts[0..visible.len]);
    if (lcp.len > input_buf.items().len and std.mem.startsWith(u8, lcp, input_buf.items())) {
        try replaceInput(input_buf, lcp);
        clearHint(hint_len);
        return;
    }

    setHint(hint_buf, hint_len, "tab: use up/down to pick a command");
}

fn computeCommandInlineGhostText(
    out: []u8,
    input_text: []const u8,
    cursor: usize,
    suggestions: *const CommandSuggestionSet,
    selection: usize,
    selection_touched: bool,
) []const u8 {
    if (cursor != input_text.len) return "";
    const visible = suggestions.visible();
    if (visible.len == 0) return "";

    if (selection_touched and selection < visible.len) {
        const selected = visible[selection].text;
        if (selected.len > input_text.len and std.mem.startsWith(u8, selected, input_text)) {
            const take = @min(selected.len - input_text.len, out.len);
            @memcpy(out[0..take], selected[input_text.len .. input_text.len + take]);
            return out[0..take];
        }
    }

    if (visible.len == 1) {
        const match = visible[0].text;
        if (match.len > input_text.len and std.mem.startsWith(u8, match, input_text)) {
            const take = @min(match.len - input_text.len, out.len);
            @memcpy(out[0..take], match[input_text.len .. input_text.len + take]);
            return out[0..take];
        }
        return "";
    }

    var texts: [MAX_COMMAND_SUGGESTIONS][]const u8 = undefined;
    for (visible, 0..) |item, idx| texts[idx] = item.text;
    const lcp = repl_input_mod.longestCommonPrefix(texts[0..visible.len]);
    if (lcp.len > input_text.len and std.mem.startsWith(u8, lcp, input_text)) {
        const take = @min(lcp.len - input_text.len, out.len);
        @memcpy(out[0..take], lcp[input_text.len .. input_text.len + take]);
        return out[0..take];
    }
    return "";
}

fn slashSuggestionAt(input_text: []const u8, match_index: usize) ?[]const u8 {
    return repl_input_mod.slashSuggestionAt(input_text, match_index);
}

fn replaceInput(input_buf: *std_io.StringBuilder, text: []const u8) !void {
    return repl_input_mod.replaceInput(input_buf, text);
}

fn resetSlashSuggestionSelection(selection: *usize, touched: *bool) void {
    selection.* = 0;
    touched.* = false;
}

fn syncSlashSuggestionSelection(input_text: []const u8, selection: *usize, touched: *bool) usize {
    const suggestions = collectSlashSuggestions(input_text);
    if (suggestions.total_matches == 0) {
        resetSlashSuggestionSelection(selection, touched);
        return 0;
    }
    if (selection.* >= suggestions.total_matches) {
        selection.* = suggestions.total_matches - 1;
    }
    return suggestions.total_matches;
}

fn acceptSelectedSlashSuggestion(
    input_buf: *std_io.StringBuilder,
    cursor: *usize,
    selection: usize,
) !bool {
    const suggestion = slashSuggestionAt(input_buf.items(), selection) orelse return false;
    if (std.mem.eql(u8, input_buf.items(), suggestion)) {
        cursor.* = input_buf.items().len;
        return false;
    }
    try replaceInput(input_buf, suggestion);
    cursor.* = input_buf.items().len;
    return true;
}

fn willSlashAutocompleteMutate(input_text: []const u8) bool {
    if (repl_input_mod.slashAutocompleteQuery(input_text) == null) return false;

    const suggestions = collectSlashSuggestions(input_text);
    const matches = suggestions.visible();

    if (suggestions.total_matches == 1) return true;
    if (suggestions.total_matches == 0 or matches.len == 0) return false;

    const lcp = repl_input_mod.longestCommonPrefix(matches);
    return lcp.len > input_text.len;
}

fn clearHint(hint_len: *usize) void {
    repl_input_mod.clearHint(hint_len);
}

fn setHint(hint_buf: *[320]u8, hint_len: *usize, msg: []const u8) void {
    repl_input_mod.setHint(hint_buf, hint_len, msg);
}

fn composeStatusHint(out: *[320]u8, runtime_hint: []const u8, input_hint: []const u8) []const u8 {
    return repl_input_mod.composeStatusHint(out, runtime_hint, input_hint);
}

fn defaultInputHint(out: *[128]u8, input_text: []const u8, options: Options) []const u8 {
    if (input_text.len == 0) {
        return std.fmt.bufPrint(out, "?: shortcuts, {s} h: palette, Tab Tab: density", .{options.ui_leader_key}) catch "?: shortcuts";
    }
    return "tab: /help";
}

fn sanitizeText(input: []const u8, out: []u8) []const u8 {
    return repl_spinner_mod.sanitizeText(input, out);
}

fn sanitizePromptText(input: []const u8, out: []u8) []const u8 {
    return repl_spinner_mod.sanitizePromptText(input, out);
}

/// How many of a workspace's persisted prompts the recall ring is seeded
/// with. The ring is walked one entry per keypress, so this is a generous
/// bound on "how far back Up can reach", not a working-set size.
const PROMPT_HISTORY_SEED_LIMIT: usize = 500;

const PromptHistoryState = struct {
    entries: std.array_list.Managed([]u8),
    browse_index: usize = 0,
    draft: ?[]u8 = null,

    fn init(allocator: std.mem.Allocator) PromptHistoryState {
        return .{
            .entries = std.array_list.Managed([]u8).init(allocator),
        };
    }

    fn deinit(self: *PromptHistoryState, allocator: std.mem.Allocator) void {
        self.resetBrowse(allocator);
        for (self.entries.items) |entry| allocator.free(entry);
        self.entries.deinit();
    }

    fn resetBrowse(self: *PromptHistoryState, allocator: std.mem.Allocator) void {
        if (self.draft) |draft| allocator.free(draft);
        self.draft = null;
        self.browse_index = 0;
    }

    /// True while Up/Down are walking recalled entries rather than a draft
    /// the user is composing.
    ///
    /// This is what keeps recall from being trapped by the command menu.
    /// A recalled entry may itself be a slash command -- zcode records its
    /// own commands in history, and so does the reference -- and showing the
    /// command list for it used to move the prompt into the suggestions
    /// context, where Up selects the previous SUGGESTION instead of the
    /// previous PROMPT. The first Up then recalled `/clear` and every
    /// further Up was eaten by the menu, so an earlier prompt was
    /// unreachable: "Up/Down arrows | Navigate command history" has to keep
    /// meaning that for as long as the user is navigating it.
    fn browsing(self: *const PromptHistoryState) bool {
        return self.browse_index > 0;
    }

    /// Seed the ring from the workspace's persisted history, oldest first,
    /// before any of this session's own prompts are appended.
    ///
    /// The order is the documented one: "Running /clear starts a new
    /// session: recall then lists the new session's prompts first, with
    /// earlier sessions' prompts after them." `recallPrev` walks `entries`
    /// backwards, so "first" means last in the ring -- this session's
    /// prompts, appended as they are submitted -- and the earlier sessions
    /// sit in front of them, most recent of those nearest.
    ///
    /// Until this existed the ring started empty every time and the
    /// persisted log that `repl_history.appendPrompt` writes one line after
    /// every submit was only ever read back by the Ctrl+R search, so recall
    /// could not reach a single prompt from a previous session.
    fn seedFromWorkspace(
        self: *PromptHistoryState,
        allocator: std.mem.Allocator,
        workspace: []const u8,
    ) void {
        if (workspace.len == 0) return;
        if (self.entries.items.len != 0) return;
        const persisted = repl_history_mod.loadWorkspacePrompts(allocator, workspace, PROMPT_HISTORY_SEED_LIMIT) catch return;
        defer repl_history_mod.freeSearchItems(allocator, persisted);
        // `loadWorkspacePrompts` returns most-recent first; the ring wants
        // oldest first, so walk it backwards.
        var i = persisted.len;
        while (i > 0) {
            i -= 1;
            self.append(allocator, persisted[i].prompt) catch return;
        }
    }

    fn append(self: *PromptHistoryState, allocator: std.mem.Allocator, prompt: []const u8) !void {
        if (prompt.len == 0) return;
        try self.entries.append(try allocator.dupe(u8, prompt));
    }

    fn recallPrev(
        self: *PromptHistoryState,
        allocator: std.mem.Allocator,
        input_buf: *std_io.StringBuilder,
        cursor: *usize,
        attachments: *repl_attachments_mod.Store,
    ) !bool {
        if (self.entries.items.len == 0) return false;

        if (self.browse_index == 0) {
            self.resetBrowse(allocator);
            self.draft = try allocator.dupe(u8, input_buf.items());
        }

        if (self.browse_index >= self.entries.items.len) return false;
        self.browse_index += 1;

        const prompt = self.entries.items[self.entries.items.len - self.browse_index];
        try replaceInputFromPromptText(allocator, input_buf, cursor, attachments, prompt);
        return true;
    }

    fn recallNext(
        self: *PromptHistoryState,
        allocator: std.mem.Allocator,
        input_buf: *std_io.StringBuilder,
        cursor: *usize,
        attachments: *repl_attachments_mod.Store,
    ) !bool {
        if (self.browse_index == 0) return false;

        if (self.browse_index == 1) {
            const draft = self.draft orelse "";
            try replaceInput(input_buf, draft);
            cursor.* = input_buf.items().len;
            self.resetBrowse(allocator);
            return true;
        }

        self.browse_index -= 1;
        const prompt = self.entries.items[self.entries.items.len - self.browse_index];
        try replaceInputFromPromptText(allocator, input_buf, cursor, attachments, prompt);
        return true;
    }
};

const StashedPrompt = struct {
    text: []u8,
    cursor: usize,

    fn deinit(self: *StashedPrompt, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

const PROMPT_UNDO_LIMIT: usize = 128;

const PromptUndoEntry = struct {
    text: []u8,
    cursor: usize,

    fn deinit(self: *PromptUndoEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

const PromptUndoState = struct {
    entries: std.array_list.Managed(PromptUndoEntry),

    fn init(allocator: std.mem.Allocator) PromptUndoState {
        return .{
            .entries = std.array_list.Managed(PromptUndoEntry).init(allocator),
        };
    }

    fn deinit(self: *PromptUndoState, allocator: std.mem.Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(allocator);
        self.entries.deinit();
    }

    fn snapshot(self: *PromptUndoState, allocator: std.mem.Allocator, text: []const u8, cursor: usize) !void {
        if (self.entries.items.len > 0) {
            const last = self.entries.items[self.entries.items.len - 1];
            if (last.cursor == cursor and std.mem.eql(u8, last.text, text)) return;
        }

        try self.entries.append(.{
            .text = try allocator.dupe(u8, text),
            .cursor = cursor,
        });

        if (self.entries.items.len > PROMPT_UNDO_LIMIT) {
            var dropped = self.entries.orderedRemove(0);
            dropped.deinit(allocator);
        }
    }

    fn restore(self: *PromptUndoState, allocator: std.mem.Allocator, input_buf: *std_io.StringBuilder, cursor: *usize) !bool {
        if (self.entries.items.len == 0) return false;

        var entry = self.entries.pop() orelse return false;
        defer entry.deinit(allocator);

        try replaceInput(input_buf, entry.text);
        cursor.* = @min(entry.cursor, input_buf.items().len);
        return true;
    }
};

/// The one slot every documented deletion shortcut stores into and
/// Ctrl+Y pastes back: "Ctrl+Y | Pastes the text you last deleted with
/// one of the word or line deletion shortcuts"
/// (code.claude.com/docs/en/interactive-mode). Ctrl+U, Ctrl+W and
/// Ctrl+K are each documented as storing what they removed, so they all
/// write here; a deletion that removed nothing leaves the slot alone,
/// because clearing it would make an accidental Ctrl+U on an empty
/// prompt throw away text the user still meant to paste.
const KillRing = struct {
    text: ?[]u8 = null,

    fn deinit(self: *KillRing, allocator: std.mem.Allocator) void {
        if (self.text) |t| allocator.free(t);
        self.text = null;
    }

    fn store(self: *KillRing, allocator: std.mem.Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        const owned = try allocator.dupe(u8, text);
        if (self.text) |t| allocator.free(t);
        self.text = owned;
    }

    fn peek(self: *const KillRing) ?[]const u8 {
        return self.text;
    }
};

const VimState = repl_vim_mod.State;

fn syncVimUiState(options: *Options, vim_state: *const VimState, input_buf: *const std_io.StringBuilder, cursor: *usize) void {
    options.input_mode_label = vim_state.footerLabel();
    if (vim_state.enabled and vim_state.mode == .normal) {
        if (input_buf.items().len == 0) {
            cursor.* = 0;
        } else if (cursor.* >= input_buf.items().len) {
            cursor.* = input_buf.items().len - 1;
        }
        if (input_buf.items().len > 0) {
            if (repl_attachments_mod.tokenAt(input_buf.items(), cursor.*)) |token| {
                cursor.* = token.start;
            }
        }
    }
}

fn extractInsertedText(before: []const u8, before_cursor: usize, after: []const u8, after_cursor: usize) ?[]const u8 {
    if (after.len < before.len) return null;
    if (after_cursor < before_cursor) return null;

    const inserted_len = after.len - before.len;
    if (after_cursor - before_cursor != inserted_len) return null;
    if (before_cursor > before.len or after_cursor > after.len) return null;
    if (!std.mem.eql(u8, before[0..before_cursor], after[0..before_cursor])) return null;

    const before_suffix = before[before_cursor..];
    const after_suffix = after[after_cursor..];
    if (!std.mem.eql(u8, before_suffix, after_suffix)) return null;
    return after[before_cursor..after_cursor];
}

/// One keystroke the input layer echoed into the prompt buffer while vim
/// NORMAL mode was active, reported BY VALUE.
///
/// The value is the whole point. `extractInsertedText` returns a slice *into*
/// the live prompt buffer, and the NORMAL-mode path has to put the buffer back
/// the way it was (a motion key is not text) before it can act on the key --
/// which overwrites the very bytes the slice points at. Reading the key after
/// the restore therefore read whatever character the ORIGINAL text happened to
/// have at that offset: typing `x` at the end of "abcdef" dispatched `f`,
/// typing `d` dispatched `f`, and so on. Nothing matched, every key was
/// swallowed, and vim mode looked like it had stopped reading the keyboard.
/// Returning a `u8` makes that mistake unrepresentable.
const VimNormalEcho = struct {
    /// The key, when exactly one byte was echoed. `null` means several bytes
    /// arrived at once -- a paste, or a multi-byte scalar -- which NORMAL mode
    /// consumes without acting on: there is no single key to dispatch, and
    /// letting it stand would insert text in a mode that cannot insert.
    key: ?u8,
};

fn vimNormalEcho(before: []const u8, before_cursor: usize, after: []const u8, after_cursor: usize) ?VimNormalEcho {
    const inserted = extractInsertedText(before, before_cursor, after, after_cursor) orelse return null;
    // Nothing was echoed, so there is no keystroke to dispatch and nothing to
    // put back: a chord that resolved to `.none` without touching the buffer
    // belongs to the generic handling below, not to NORMAL mode.
    if (inserted.len == 0) return null;
    if (inserted.len != 1) return .{ .key = null };
    return .{ .key = inserted[0] };
}

fn shouldExternalizePastedText(inserted: []const u8) bool {
    if (inserted.len >= 1024) return true;
    var newline_count: usize = 0;
    for (inserted) |ch| {
        if (ch == '\n') newline_count += 1;
        if (newline_count >= 8) return true;
    }
    return false;
}

fn runQuickOpenUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    input_buf: *std_io.StringBuilder,
    input_cursor: *usize,
    prompt_history: *PromptHistoryState,
    prompt_undo: *PromptUndoState,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: *usize,
    mode: SessionMode,
    options: Options,
) !void {
    var quick_open = repl_quick_open_mod.buildData(allocator, options.status_workspace, 8000) catch |err| {
        var err_buf: [128]u8 = undefined;
        const hint = std.fmt.bufPrint(&err_buf, "quick open unavailable: {s}", .{@errorName(err)}) catch "quick open unavailable";
        setHint(input_hint_buf, input_hint_len, hint);
        return;
    };
    defer quick_open.deinit();

    if (quick_open.items.len == 0) {
        setHint(input_hint_buf, input_hint_len, "quick open: no files found in this workspace");
        return;
    }

    setHint(runtime_hint_buf, runtime_hint_len, "quick open: enter open, tab mention, shift+tab path");
    const maybe_result = try runQuickOpenOverlayLoopWithBindings(quick_open, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    const result = maybe_result orelse return;
    const path = quick_open.items[result.item_index].path;

    switch (result.action) {
        .mention_path, .insert_path => {
            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor.*);
            var insert_buf: [1024]u8 = undefined;
            const inserted = if (result.action == .mention_path)
                std.fmt.bufPrint(&insert_buf, "@{s} ", .{path}) catch return
            else
                std.fmt.bufPrint(&insert_buf, "{s} ", .{path}) catch return;
            try insertInputBytesAt(input_buf, input_cursor, inserted);
            prompt_history.resetBrowse(allocator);
            clearHint(input_hint_len);
        },
        .open_in_editor => {
            // The terminal hand-off and a failed editor's notice are
            // `repl_external_editor.open`'s; only an opened file adds a line.
            const message = try repl_quick_open_mod.openInEditor(allocator, options.status_workspace, path) orelse return;
            defer allocator.free(message);
            try transcript.appendLine(allocator, message);
            try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset.*, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        },
    }
}

fn runGlobalSearchUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    input_buf: *std_io.StringBuilder,
    input_cursor: *usize,
    prompt_history: *PromptHistoryState,
    prompt_undo: *PromptUndoState,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: *usize,
    mode: SessionMode,
    options: Options,
) !void {
    if (options.status_workspace.len == 0) {
        setHint(input_hint_buf, input_hint_len, "global search: no workspace available");
        return;
    }

    setHint(runtime_hint_buf, runtime_hint_len, "global search: enter open, tab mention, shift+tab path:line");
    const maybe_result = try runGlobalSearchOverlayLoopWithBindings(.{
        .allocator = allocator,
        .workspace = options.status_workspace,
    }, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    var result = maybe_result orelse return;
    defer result.deinit(allocator);

    switch (result.action) {
        .mention_reference, .insert_reference => {
            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor.*);
            var insert_buf: [1536]u8 = undefined;
            const inserted = if (result.action == .mention_reference)
                std.fmt.bufPrint(&insert_buf, "@{s}#L{d} ", .{ result.path, result.line }) catch return
            else
                std.fmt.bufPrint(&insert_buf, "{s}:{d} ", .{ result.path, result.line }) catch return;
            try insertInputBytesAt(input_buf, input_cursor, inserted);
            prompt_history.resetBrowse(allocator);
            clearHint(input_hint_len);
        },
        .open_in_editor => {
            const message = try repl_quick_open_mod.openInEditorAtLine(
                allocator,
                options.status_workspace,
                result.path,
                result.line,
            ) orelse return;
            defer allocator.free(message);
            try transcript.appendLine(allocator, message);
            try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset.*, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        },
    }
}

fn runMessageActionsUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    input_buf: *std_io.StringBuilder,
    input_cursor: *usize,
    prompt_undo: *PromptUndoState,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: Options,
) !void {
    var data = try buildMessageActionsData(allocator, transcript, options.prompt_label);
    defer data.deinit();

    if (data.items.len == 0) {
        setHint(input_hint_buf, input_hint_len, "message actions: no messages yet");
        return;
    }

    setHint(runtime_hint_buf, runtime_hint_len, "message actions: enter primary, c copy, esc close");
    const maybe_result = try runMessageActionsOverlayLoopWithBindings(data, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    if (maybe_result) |result| {
        const item = data.items[result.item_index];
        switch (result.action) {
            .copy => {
                const copy_result = try clipboard_mod.copyText(allocator, item.content);
                defer allocator.free(copy_result);
                setHint(input_hint_buf, input_hint_len, copy_result);
            },
            .primary => switch (item.kind) {
                .user => {
                    try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor.*);
                    if (options.attachment_store) |attachments| {
                        try replaceInputFromPromptText(
                            allocator,
                            input_buf,
                            input_cursor,
                            @constCast(attachments),
                            item.content,
                        );
                    } else {
                        try replaceInput(input_buf, item.content);
                        input_cursor.* = input_buf.items().len;
                    }
                    setHint(input_hint_buf, input_hint_len, "recalled prompt from transcript");
                },
                .assistant, .section => {
                    const copy_result = try clipboard_mod.copyText(allocator, item.content);
                    defer allocator.free(copy_result);
                    setHint(input_hint_buf, input_hint_len, copy_result);
                },
            },
        }
    }

    try repl_render_mod.renderFullScreenWithCursor(
        writer,
        transcript,
        true,
        input_buf.items(),
        input_cursor.*,
        scroll_offset,
        runtime_hint_buf[0..runtime_hint_len.*],
        mode,
        options,
    );
}

fn runRewindSelectorUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    input_buf: *std_io.StringBuilder,
    input_cursor: *usize,
    attachments: *repl_attachments_mod.Store,
    prompt_history: *PromptHistoryState,
    prompt_undo: *PromptUndoState,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: Options,
    handler: Handler,
) !void {
    const cmd_cb = handler.command orelse {
        try transcript.appendLine(allocator, "/rewind picker unavailable in this mode");
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };

    const maybe_payload = cmd_cb(handler.ctx, allocator, "__rewind_picker_data") catch |err| {
        var err_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
        try transcript.appendLine(allocator, msg);
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };
    const picker_payload = maybe_payload orelse {
        try appendAnswerNotes(allocator, transcript, "Nothing to rewind", &.{"there is no earlier prompt in this conversation yet"});
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };
    defer allocator.free(picker_payload);

    var data = parseMessageSelectorData(allocator, picker_payload) catch |err| {
        var err_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "rewind picker error: {s}", .{@errorName(err)}) catch "rewind picker error";
        try transcript.appendLine(allocator, msg);
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };
    defer data.deinit();

    if (data.items.len == 0) {
        try appendAnswerNotes(allocator, transcript, "Nothing to rewind", &.{"there is no earlier prompt in this conversation yet"});
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    }

    setHint(runtime_hint_buf, runtime_hint_len, "rewind: select a previous prompt to restore");
    const maybe_selected = try runMessageSelectorOverlayLoopWithBindings(data, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    const selected_idx = maybe_selected orelse {
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };

    const selected = data.items[selected_idx];

    // Claude Code's /rewind restores the code and/or conversation. Ask
    // whether to also roll the working tree back; conversation-only is
    // the safe default so a rewind never silently reverts files.
    const restore_code = repl_overlay_mod.runRewindCodeRestoreConfirm(options.bottom_margin_rows) catch false;
    const apply_command = if (restore_code)
        try std.fmt.allocPrint(allocator, "__rewind_apply_code {d}", .{selected.history_index})
    else
        try std.fmt.allocPrint(allocator, "__rewind_apply {d}", .{selected.history_index});
    defer allocator.free(apply_command);

    const maybe_output = cmd_cb(handler.ctx, allocator, apply_command) catch |err| {
        var err_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
        try transcript.appendLine(allocator, msg);
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };

    try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor.*);
    try replaceInputFromPromptText(allocator, input_buf, input_cursor, attachments, selected.prompt);
    prompt_history.resetBrowse(allocator);
    // The composer shows the restored prompt; the status line keeps its
    // model and branch instead of saying so. The turns the rewind dropped
    // leave the screen too, so it shows the conversation that is left.
    _ = input_hint_buf;
    clearHint(input_hint_len);
    dropRewoundTurns(allocator, transcript, selected.prompt);

    if (maybe_output) |output| {
        defer allocator.free(output);
        try appendRewindOutcome(allocator, transcript, output);
    } else {
        try appendAnswerNotes(allocator, transcript, "Conversation rewound", &.{"the prompt you picked is back in the composer"});
    }

    try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
}

/// Take the rewound conversation off the screen: everything from the user
/// message the rewind went back to (its last occurrence) onwards. Nothing
/// is dropped when that message is no longer in the transcript.
fn dropRewoundTurns(allocator: std.mem.Allocator, transcript: *UiTranscript, prompt: []const u8) void {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    const first = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
    if (first.len == 0) return;
    const items = transcript.lines.items;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        if (!std.mem.eql(u8, items[i], repl_render_mod.transcriptUserBlockStartMarker())) continue;
        if (i + 1 >= items.len or !std.mem.eql(u8, std.mem.trimEnd(u8, items[i + 1], " \r"), first)) continue;
        var cut = i;
        if (cut > 0 and parseTranscriptDividerLabelLocal(items[cut - 1]) != null) cut -= 1;
        while (cut > 0 and items[cut - 1].len == 0) cut -= 1;
        // The `/rewind` the user typed stays: it is what the answer below
        // it answers. Only the turns it went back over leave.
        var keep_from = items.len;
        var j = items.len;
        while (j > i + 1) {
            j -= 1;
            if (!std.mem.eql(u8, items[j], repl_render_mod.transcriptUserBlockStartMarker())) continue;
            if (j + 1 < items.len and std.mem.startsWith(u8, items[j + 1], "/rewind")) {
                keep_from = j;
                if (keep_from > 0 and parseTranscriptDividerLabelLocal(items[keep_from - 1]) != null) keep_from -= 1;
            }
            break;
        }
        var kept: std.ArrayList([]u8) = .empty;
        defer {
            for (kept.items) |line| allocator.free(line);
            kept.deinit(allocator);
        }
        for (items[keep_from..]) |line| {
            const copy = allocator.dupe(u8, line) catch return;
            kept.append(allocator, copy) catch {
                allocator.free(copy);
                return;
            };
        }
        transcript.truncateTo(allocator, transcript.evicted + cut);
        for (kept.items) |line| transcript.appendLine(allocator, line) catch return;
        return;
    }
}

test "a rewind takes the dropped turns off the screen" {
    const allocator = std.testing.allocator;
    var transcript = UiTranscript.init(allocator, 100);
    defer transcript.deinit(allocator);
    try appendInputLine(allocator, &transcript, ">", "first", false);
    try transcript.appendLine(allocator, "first answer");
    try appendInputLine(allocator, &transcript, ">", "second", false);
    try transcript.appendLine(allocator, "second answer");
    try appendInputLine(allocator, &transcript, ">", "/rewind", false);
    dropRewoundTurns(allocator, &transcript, "second");
    // What is left: the first turn, then the /rewind echo the answer hangs
    // under. The second turn is gone.
    for (transcript.lines.items) |line| {
        try std.testing.expect(!std.mem.eql(u8, line, "second"));
        try std.testing.expect(!std.mem.eql(u8, line, "second answer"));
    }
    const lines = transcript.lines.items;
    try std.testing.expectEqualStrings("/rewind", lines[lines.len - 2]);
    const joined = try std.mem.join(allocator, "\n", lines);
    defer allocator.free(joined);
    try std.testing.expect(std.mem.indexOf(u8, joined, "first answer") != null);
    // A prompt that is not on screen leaves the transcript alone.
    const before = transcript.lines.items.len;
    dropRewoundTurns(allocator, &transcript, "never typed");
    try std.testing.expectEqual(before, transcript.lines.items.len);
}

/// What a rewind did, as an answer. The conversation-only rewind already
/// answers in that shape; the code-restoring one says what happened in a
/// sentence or two, which becomes the notes under a title.
fn appendRewindOutcome(allocator: std.mem.Allocator, transcript: *UiTranscript, output: []const u8) !void {
    const text = std.mem.trim(u8, output, " \t\r\n");
    const first_line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    const shaped = first_line.len < text.len and answer_text_mod.classify(first_line) != null and
        answer_text_mod.classify(first_line).? == .title;
    if (shaped) {
        repl_agent_mod.separateTranscriptBlock(transcript, allocator);
        return transcript.appendText(allocator, text);
    }
    const failed_prefix = "rewind failed: ";
    if (std.mem.startsWith(u8, text, failed_prefix)) {
        return appendAnswerWrapped(allocator, transcript, "Rewind failed", text[failed_prefix.len..]);
    }
    const title = if (std.mem.startsWith(u8, text, "restored code and conversation"))
        "Code and conversation restored"
    else
        "Conversation rewound";
    return appendAnswerWrapped(allocator, transcript, title, text);
}

/// `title`, then `text` word-wrapped into muted notes that fit the
/// terminal, as a block of its own in the transcript.
fn appendAnswerWrapped(allocator: std.mem.Allocator, transcript: *UiTranscript, title: []const u8, text: []const u8) !void {
    const width = @max(@min(repl_spinner_mod.terminalCols(), 100), 24) - 4;
    var notes = std.array_list.Managed([]const u8).init(allocator);
    defer notes.deinit();
    var rest = std.mem.trim(u8, text, " \t\r\n");
    while (rest.len > 0) {
        const fit = wcwidth.truncateToWidth(rest, width);
        var take = fit.len;
        if (take < rest.len) {
            if (std.mem.lastIndexOfScalar(u8, fit, ' ')) |space| {
                if (space > 0) take = space;
            }
        }
        if (take == 0) take = rest.len;
        try notes.append(std.mem.trim(u8, rest[0..take], " "));
        rest = std.mem.trimStart(u8, rest[take..], " ");
    }
    try appendAnswerNotes(allocator, transcript, title, notes.items);
}

fn runTodoOverlayUi(
    allocator: std.mem.Allocator,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    handler: Handler,
    options: Options,
) !void {
    const cmd_cb = handler.command orelse {
        setHint(input_hint_buf, input_hint_len, "tasks overlay unavailable");
        return;
    };

    const maybe_output = cmd_cb(handler.ctx, allocator, "__todos_overlay_data") catch |err| {
        var err_buf: [160]u8 = undefined;
        const hint = std.fmt.bufPrint(&err_buf, "tasks overlay unavailable: {s}", .{@errorName(err)}) catch "tasks overlay unavailable";
        setHint(input_hint_buf, input_hint_len, hint);
        return;
    };
    const text = maybe_output orelse try allocator.dupe(u8, "todos: none");
    defer allocator.free(text);

    setHint(runtime_hint_buf, runtime_hint_len, "tasks: esc or ctrl+t to close");
    try runTodoOverlayLoop(.{ .text = text }, options.bottom_margin_rows);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
}

fn runTextOverlayUi(
    allocator: std.mem.Allocator,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    handler: Handler,
    options: Options,
    internal_command: []const u8,
    title: []const u8,
    close_hint: []const u8,
    empty_text: []const u8,
    unavailable_hint: []const u8,
    binding_context: keybindings_mod.BindingContext,
) !void {
    const cmd_cb = handler.command orelse {
        setHint(input_hint_buf, input_hint_len, unavailable_hint);
        return;
    };

    const maybe_output = cmd_cb(handler.ctx, allocator, internal_command) catch |err| {
        var err_buf: [160]u8 = undefined;
        const hint = std.fmt.bufPrint(&err_buf, "{s}: {s}", .{ unavailable_hint, @errorName(err) }) catch unavailable_hint;
        setHint(input_hint_buf, input_hint_len, hint);
        return;
    };
    const text = maybe_output orelse try allocator.dupe(u8, empty_text);
    defer allocator.free(text);

    setHint(runtime_hint_buf, runtime_hint_len, close_hint);
    const contexts = [_]keybindings_mod.BindingContext{ binding_context, .Select };
    try repl_overlay_mod.runTodoOverlayLoopWithBindings(.{
        .title = title,
        .text = text,
        .empty_text = empty_text,
        .close_hint = "Esc close",
    }, options.bottom_margin_rows, options.keybindings, contexts[0..]);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
}

fn runTeamsOverlayUi(
    allocator: std.mem.Allocator,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    handler: Handler,
    options: Options,
) !void {
    return runTextOverlayUi(
        allocator,
        input_hint_buf,
        input_hint_len,
        runtime_hint_buf,
        runtime_hint_len,
        handler,
        options,
        "__teams_overlay_data",
        "Teams",
        "teams: esc or enter to close",
        "teams: none",
        "teams overlay unavailable",
        .TeamsDialog,
    );
}

fn runBridgeOverlayUi(
    allocator: std.mem.Allocator,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    handler: Handler,
    options: Options,
) !void {
    return runTextOverlayUi(
        allocator,
        input_hint_buf,
        input_hint_len,
        runtime_hint_buf,
        runtime_hint_len,
        handler,
        options,
        "__bridge_overlay_data",
        "Bridge",
        "bridge: esc or enter to close",
        "bridge: unavailable",
        "bridge overlay unavailable",
        .BridgeDialog,
    );
}

fn runThinkingToggleDialogUi(
    allocator: std.mem.Allocator,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    options: *Options,
) !void {
    const enabled_choice = "Enable thinking summaries";
    const disabled_choice = "Disable thinking summaries";
    const keep_choice = "Keep current setting";
    const choices = if (options.enable_thinking_summary)
        [_][]const u8{ disabled_choice, keep_choice }
    else
        [_][]const u8{ enabled_choice, keep_choice };

    var question_buf: [192]u8 = undefined;
    const question = std.fmt.bufPrint(
        &question_buf,
        "Thinking summaries are currently {s}. Choose a new setting.",
        .{if (options.enable_thinking_summary) "enabled" else "disabled"},
    ) catch "Choose thinking summary setting.";

    setHint(runtime_hint_buf, runtime_hint_len, "thinking: choose an option");
    const contexts = [_]keybindings_mod.BindingContext{ .ThinkingDialog, .Confirmation, .Select };
    const selected = try repl_overlay_mod.runAskUserOverlayLoopWithBindings(
        allocator,
        question,
        choices[0..],
        options.bottom_margin_rows,
        options.keybindings,
        contexts[0..],
    );
    defer allocator.free(selected);

    if (std.mem.eql(u8, selected, keep_choice)) {
        setHint(input_hint_buf, input_hint_len, "thinking summaries unchanged");
        setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
        return;
    }

    const next_enabled = std.mem.eql(u8, selected, enabled_choice);
    options.enable_thinking_summary = next_enabled;
    config_parse.persistUserConfigField(allocator, "ui_thinking_summary", if (next_enabled) "true" else "false") catch |err| {
        std.log.warn("failed to persist thinking summary setting: {s}", .{@errorName(err)});
    };
    setHint(
        input_hint_buf,
        input_hint_len,
        if (next_enabled) "thinking summaries enabled" else "thinking summaries disabled",
    );
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
}

// ── AutoMode opt-in dialog (ui-dialogs-03) ──

/// Reviewed description shown in the AutoMode opt-in dialog. Mirrors the
/// reference's `AUTO_MODE_DESCRIPTION` legally-reviewed copy, rewritten without
/// em/en dashes per the project style rule.
const AUTO_MODE_DESCRIPTION =
    "Auto mode auto-approves tool use until you turn it off, so zcode can edit " ++
    "files and run commands without stopping to ask. Use it only when you trust " ++
    "the requested work. Disable it any time with /yolo.";

/// Security docs link surfaced as a body line in the AutoMode opt-in dialog,
/// matching the reference's docs-link line.
const AUTO_MODE_DOCS_LINE = "Docs: https://code.claude.com/docs/en/security";

/// The branch the user picked in the AutoMode opt-in dialog. `make_default`
/// mirrors the reference `accept-default`, `enable` mirrors `accept`, `disable`
/// turns auto mode off, and `keep` is the no-op / decline branch.
const AutoModeChoice = enum { make_default, enable, disable, keep };

/// Which persisted config writes a given AutoMode dialog choice triggers.
/// Pure (no IO) so the accept-default persistence behavior can be unit-tested
/// without driving the TUI. Mirrors the reference branches:
///   accept-default -> persist skipAutoPermissionPrompt + permissions.defaultMode='auto'
///   accept         -> persist skipAutoPermissionPrompt
///   decline/keep   -> nothing
const AutoModeConfigWrites = struct {
    /// Persist `ui_auto_mode_opt_in_seen = true` (reference skipAutoPermissionPrompt).
    persist_opt_in_seen: bool,
    /// Persist `default_mode = "auto"` (reference permissions.defaultMode='auto').
    persist_default_auto: bool,
    /// Enable auto mode for the current session.
    enable_session: bool,
};

/// Pure mapping from a dialog choice (and whether the user had already opted in)
/// to the set of config writes that should happen. `already_opted_in` suppresses
/// re-persisting the opt-in-seen flag, matching the original guard.
fn autoModeConfigWrites(choice: AutoModeChoice, already_opted_in: bool) AutoModeConfigWrites {
    return switch (choice) {
        .make_default => .{
            .persist_opt_in_seen = !already_opted_in,
            .persist_default_auto = true,
            .enable_session = true,
        },
        .enable => .{
            .persist_opt_in_seen = !already_opted_in,
            .persist_default_auto = false,
            .enable_session = true,
        },
        .disable, .keep => .{
            .persist_opt_in_seen = false,
            .persist_default_auto = false,
            .enable_session = false,
        },
    };
}

fn runAutoModeDialogUi(
    allocator: std.mem.Allocator,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    options: *Options,
    handler: Handler,
    original_status_approval_mode: []const u8,
) !void {
    const make_default_choice = "Yes, and make it my default mode";
    const enable_choice = "Enable auto mode";
    const disable_choice = "Disable auto mode";
    const keep_choice = "Keep current mode";
    // The accept-default option leads, mirroring the reference option order
    // (accept-default, then accept, then decline). It is only offered when auto
    // mode is currently off (the enable path).
    const enable_choices = [_][]const u8{ make_default_choice, enable_choice, keep_choice };
    const disable_choices = [_][]const u8{ disable_choice, keep_choice };
    const choices: []const []const u8 = if (options.yolo_mode)
        disable_choices[0..]
    else
        enable_choices[0..];

    // The reviewed description plus a docs-link line form the dialog body. The
    // ask-user overlay renders a single question line, so the description is the
    // question and the docs link is appended after it.
    const question = if (options.yolo_mode)
        "Auto mode is currently enabled. Disable it and return to normal approvals?"
    else
        AUTO_MODE_DESCRIPTION ++ " " ++ AUTO_MODE_DOCS_LINE;

    setHint(runtime_hint_buf, runtime_hint_len, "auto mode: choose an option");
    const contexts = [_]keybindings_mod.BindingContext{ .AutoModeDialog, .Confirmation, .Select };
    const selected = try repl_overlay_mod.runAskUserOverlayLoopWithBindings(
        allocator,
        question,
        choices,
        options.bottom_margin_rows,
        options.keybindings,
        contexts[0..],
    );
    defer allocator.free(selected);

    if (std.mem.eql(u8, selected, keep_choice)) {
        setHint(input_hint_buf, input_hint_len, "auto mode unchanged");
        setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
        return;
    }

    const choice: AutoModeChoice = if (std.mem.eql(u8, selected, make_default_choice))
        .make_default
    else if (std.mem.eql(u8, selected, enable_choice))
        .enable
    else if (std.mem.eql(u8, selected, disable_choice))
        .disable
    else
        .keep;

    const writes = autoModeConfigWrites(choice, options.auto_mode_opted_in);

    if (writes.persist_opt_in_seen) {
        options.auto_mode_opted_in = true;
        config_parse.persistUserConfigField(allocator, "ui_auto_mode_opt_in_seen", "true") catch |err| {
            std.log.warn("failed to persist auto mode opt-in setting: {s}", .{@errorName(err)});
        };
    }
    if (writes.persist_default_auto) {
        config_parse.persistUserConfigField(allocator, "default_mode", "auto") catch |err| {
            std.log.warn("failed to persist default mode setting: {s}", .{@errorName(err)});
        };
    }

    const enable = writes.enable_session;
    if (handler.command) |cmd_cb| {
        const maybe_refusal = cmd_cb(handler.ctx, allocator, if (enable) "__yolo_on" else "__yolo_off") catch null;
        // permissions-settings-006: the runtime refuses to enter yolo mode
        // when managed settings disable permission bypass, and says so. Honor
        // that here rather than reporting a mode the runtime is not in.
        if (maybe_refusal) |refusal| {
            defer allocator.free(refusal);
            setHint(input_hint_buf, input_hint_len, refusal);
            setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
            options.yolo_mode = false;
            options.status_approval_mode = original_status_approval_mode;
            return;
        }
    }
    options.yolo_mode = enable;
    options.status_approval_mode = if (enable) "yolo" else original_status_approval_mode;

    setHint(
        input_hint_buf,
        input_hint_len,
        if (enable) "auto mode enabled: tools will auto-approve" else "auto mode disabled: normal approvals restored",
    );
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
}

fn runTasksOverlayUi(
    allocator: std.mem.Allocator,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    handler: Handler,
    options: Options,
) !void {
    const cmd_cb = handler.command orelse {
        setHint(input_hint_buf, input_hint_len, "tasks overlay unavailable");
        return;
    };

    var selected_index: usize = 0;
    while (true) {
        const maybe_payload = cmd_cb(handler.ctx, allocator, "__tasks_overlay_data") catch |err| {
            var err_buf: [160]u8 = undefined;
            const hint = std.fmt.bufPrint(&err_buf, "tasks overlay unavailable: {s}", .{@errorName(err)}) catch "tasks overlay unavailable";
            setHint(input_hint_buf, input_hint_len, hint);
            return;
        };
        const payload = maybe_payload orelse try allocator.dupe(u8, "{\"initial_selection\":0,\"items\":[]}");
        defer allocator.free(payload);

        var data = repl_overlay_mod.parseBackgroundTasksData(allocator, payload) catch |err| {
            var err_buf: [160]u8 = undefined;
            const hint = std.fmt.bufPrint(&err_buf, "tasks overlay parse failed: {s}", .{@errorName(err)}) catch "tasks overlay parse failed";
            setHint(input_hint_buf, input_hint_len, hint);
            return;
        };
        defer data.deinit();

        if (data.items.len > 0) {
            data.initial_selection = @min(selected_index, data.items.len - 1);
        }

        setHint(runtime_hint_buf, runtime_hint_len, "tasks: enter inspect, x stop, r refresh, esc close");
        const maybe_result = try repl_overlay_mod.runBackgroundTasksOverlayLoop(
            data,
            options.bottom_margin_rows,
            options.keybindings,
        );
        setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

        const result = maybe_result orelse return;
        if (data.items.len == 0) {
            if (result.action == .refresh) continue;
            return;
        }

        selected_index = @min(result.item_index, data.items.len - 1);
        switch (result.action) {
            .refresh => continue,
            .view => {
                setHint(runtime_hint_buf, runtime_hint_len, "task detail: / search, n/N jump, ctrl+e expand, q close");
                try repl_overlay_mod.runTranscriptOverlayLoop(.{
                    .allocator = allocator,
                    .text = data.items[selected_index].detail,
                }, options.bottom_margin_rows, options.keybindings);
                setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
            },
            .stop => {
                const stop_command = try std.fmt.allocPrint(allocator, "__task_stop {s}", .{data.items[selected_index].id});
                defer allocator.free(stop_command);

                const maybe_output = cmd_cb(handler.ctx, allocator, stop_command) catch |err| {
                    var err_buf: [160]u8 = undefined;
                    const hint = std.fmt.bufPrint(&err_buf, "task stop failed: {s}", .{@errorName(err)}) catch "task stop failed";
                    setHint(input_hint_buf, input_hint_len, hint);
                    continue;
                };
                if (maybe_output) |output| allocator.free(output);

                var hint_buf: [160]u8 = undefined;
                const hint = std.fmt.bufPrint(
                    &hint_buf,
                    "stopped task: {s}",
                    .{data.items[selected_index].id},
                ) catch "stopped task";
                setHint(input_hint_buf, input_hint_len, hint);
            },
        }
    }
}

fn runTranscriptOverlayUi(
    allocator: std.mem.Allocator,
    transcript: *const UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    options: Options,
) !void {
    const text = try buildTranscriptOverlayText(allocator, transcript);
    defer allocator.free(text);

    setHint(runtime_hint_buf, runtime_hint_len, "transcript: / search, n/N jump, ctrl+e expand, v editor, q close");
    try repl_overlay_mod.runTranscriptOverlayLoop(.{
        .allocator = allocator,
        .text = text,
    }, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");
}

fn runExternalEditorUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    input_buf: *std_io.StringBuilder,
    input_cursor: *usize,
    attachments: *repl_attachments_mod.Store,
    prompt_history: *PromptHistoryState,
    prompt_undo: *PromptUndoState,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: *usize,
    mode: SessionMode,
    options: Options,
) !void {
    // `compilePrompt`, not `compilePromptForSubmit`: what comes back from the
    // editor is fed through `materializePromptForInput`, which turns a file
    // mention back into an attachment chip. Inlining the paste here would send
    // the whole block through the editor and lose the chip on the way back.
    const editor_initial_text = try repl_attachments_mod.compilePrompt(allocator, input_buf.items(), attachments);
    defer allocator.free(editor_initial_text);

    // The terminal hand-off -- the session stepping aside for the editor and
    // back, the frame repainted, the rose notice when the editor fails -- is
    // `repl_external_editor.open`'s, inside this call.
    const edit_result = repl_prompt_editor_mod.editPromptInExternalEditor(allocator, editor_initial_text) catch |err| {
        // The draft could not be written out or read back in.
        var err_buf: [160]u8 = undefined;
        const hint = std.fmt.bufPrint(&err_buf, figures.FAILED_MARK ++ " the draft could not be handed to the editor: {s}  \xc2\xb7  your draft is unchanged", .{@errorName(err)}) catch figures.FAILED_MARK ++ " the draft could not be handed to the editor";
        setHint(input_hint_buf, input_hint_len, hint);
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset.*, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };
    defer {
        var result = edit_result;
        result.deinit(allocator);
    }
    // The editor failed: the draft stays as it was, and the status line
    // already says what was run and what happened.
    const edited_text = edit_result.text orelse return;

    const materialized_text = try materializePromptForInput(allocator, edited_text, attachments);
    defer allocator.free(materialized_text);

    if (!std.mem.eql(u8, input_buf.items(), materialized_text) or input_cursor.* != input_buf.items().len) {
        try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor.*);
        try replaceInput(input_buf, materialized_text);
        input_cursor.* = input_buf.items().len;
    }
    prompt_history.resetBrowse(allocator);
    clearHint(runtime_hint_len);

    var hint_buf: [160]u8 = undefined;
    // Named as the failure notice names it ("code --wait", not its install
    // path), so the one-line notice is not crowded out by a long path.
    const hint = std.fmt.bufPrint(&hint_buf, "edited in {s}", .{repl_external_editor_mod.displayName(edit_result.editor)}) catch "edited in external editor";
    setHint(input_hint_buf, input_hint_len, hint);
    try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset.*, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
}

/// misc-utils-13: run a bare-`!`-prefix bash command with the sandbox disabled
/// (full host access, mirroring the reference `dangerouslyDisableSandbox: true`),
/// capturing stdout/stderr so they can be folded into the transcript framing.
///
/// Captured (not attached) on purpose: the `!`-prefix fast-path records the
/// output as synthetic conversation context, so we need the bytes, not a
/// terminal stream. Best-effort and time-bounded; a spawn failure yields the
/// error text as stderr so the framing still records what happened.
const BashInputCapture = struct {
    stdout: []u8,
    stderr: []u8,
    fn deinit(self: BashInputCapture, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

/// repl-slash-04: stream a chunk of the `!cmd` child's output straight to the
/// terminal as it arrives. Written with `write(2)` rather than through the
/// renderer's writer because this runs from inside the poll loop, outside the
/// alt screen, and the bytes are the child's own -- they must not be buffered
/// until the command finishes, which was the whole complaint.
fn bashInputEmitChunk(_: ?*anyopaque, _: streaming_child_mod.Stream, bytes: []const u8) void {
    const handle = std.Io.File.stdout().handle;
    _ = std.c.write(handle, bytes.ptr, bytes.len);
    if (bytes.len > 0) bash_input_last_byte = bytes[bytes.len - 1];
}

/// The last byte a `!cmd` run streamed to the terminal (a newline before the
/// first), so the inline view knows whether the output ended its row.
var bash_input_last_byte: u8 = '\n';

/// repl-slash-04: the interrupt classifier for the bytes a `!cmd` run reads
/// off the tty.
///
/// A lone `0x1b` is NOT an interrupt. It is the first byte of every escape
/// sequence the terminal sends -- arrow keys, Home/End, function keys, mouse
/// reports, and the CSI-u encodings the Kitty keyboard protocol
/// (`repl_input.TerminalRawMode.enable` turns it on) uses -- so treating it as
/// one meant pressing Up during `! sleep 30` SIGKILLed the command's whole
/// process group and folded "[bash-input interrupted ...]" into what the model
/// was told the command did. The rest of the REPL already uses Esc-Esc for
/// exactly this reason, and so does this:
///
///   * `0x03` (Ctrl+C with ISIG off) interrupts;
///   * `ESC ESC` interrupts;
///   * `ESC [ ... <final>` / `ESC O <final>` is a key sequence, and only the
///     CSI-u form of Ctrl+C (`ESC [ 99 ; <mod-with-ctrl> u`) interrupts;
///   * everything else is type-ahead, buffered for the prompt.
const BashInputProbe = struct {
    const State = enum { idle, after_esc, in_sequence };

    state: State = .idle,
    /// The escape sequence being accumulated, without the leading ESC.
    seq: [32]u8 = @splat(0),
    seq_len: usize = 0,
    /// Bytes that were not part of an interrupt, to hand back to the prompt.
    typed: [256]u8 = @splat(0),
    typed_len: usize = 0,

    fn keep(self: *BashInputProbe, byte: u8) void {
        if (self.typed_len < self.typed.len) {
            self.typed[self.typed_len] = byte;
            self.typed_len += 1;
        }
    }

    fn keepSequence(self: *BashInputProbe) void {
        self.keep(0x1b);
        var i: usize = 0;
        while (i < self.seq_len) : (i += 1) self.keep(self.seq[i]);
        self.seq_len = 0;
    }

    /// True when `seq` is the Kitty/CSI-u encoding of Ctrl+C: `[99;<mod>u`
    /// where `<mod>` has the ctrl bit set (modifiers are 1 + bitmask, ctrl = 4).
    fn sequenceIsCtrlC(seq: []const u8) bool {
        if (seq.len < 4 or seq[0] != '[' or seq[seq.len - 1] != 'u') return false;
        const body = seq[1 .. seq.len - 1];
        const semi = std.mem.indexOfScalar(u8, body, ';') orelse return false;
        const codepoint = std.fmt.parseInt(u32, body[0..semi], 10) catch return false;
        if (codepoint != 'c' and codepoint != 'C') return false;
        const mod_text = body[semi + 1 ..];
        const mod_end = std.mem.indexOfScalar(u8, mod_text, ':') orelse mod_text.len;
        const modifiers = std.fmt.parseInt(u32, mod_text[0..mod_end], 10) catch return false;
        if (modifiers == 0) return false;
        return (modifiers - 1) & 4 != 0;
    }

    fn feed(self: *BashInputProbe, byte: u8) bool {
        switch (self.state) {
            .idle => {
                if (byte == 0x03) return true;
                if (byte == 0x1b) {
                    self.state = .after_esc;
                    self.seq_len = 0;
                    return false;
                }
                self.keep(byte);
                return false;
            },
            .after_esc => {
                if (byte == 0x1b) {
                    // Esc-Esc: the REPL's cancel chord.
                    self.state = .idle;
                    return true;
                }
                if (byte == '[' or byte == 'O') {
                    self.seq[0] = byte;
                    self.seq_len = 1;
                    self.state = .in_sequence;
                    return false;
                }
                // Alt+<key>: not an interrupt, keep both bytes.
                self.state = .idle;
                self.keep(0x1b);
                self.keep(byte);
                return false;
            },
            .in_sequence => {
                if (self.seq_len < self.seq.len) {
                    self.seq[self.seq_len] = byte;
                    self.seq_len += 1;
                }
                // A CSI/SS3 sequence ends at its first byte in 0x40..0x7e,
                // except for the parameter and intermediate bytes before it.
                const is_final = byte >= 0x40 and byte <= 0x7e and !(byte >= '0' and byte <= '9') and byte != ';' and byte != ':';
                if (!is_final and self.seq_len < self.seq.len) return false;
                self.state = .idle;
                if (sequenceIsCtrlC(self.seq[0..self.seq_len])) {
                    self.seq_len = 0;
                    return true;
                }
                self.keepSequence();
                return false;
            },
        }
    }

    fn typeAhead(self: *const BashInputProbe) []const u8 {
        return self.typed[0..self.typed_len];
    }
};

/// Probe state for the `!cmd` currently running. Only one `!cmd` runs at a
/// time (the REPL is blocked on it), so a single instance is enough; the
/// `ESC [` of a key sequence has to survive between probe calls, which is why
/// this cannot live on the stack of the probe itself.
var bash_input_probe: BashInputProbe = .{};

/// repl-slash-04: Ctrl+C / Esc-Esc probe for the `!cmd` child.
///
/// Raw mode clears ISIG, so Ctrl+C at the prompt is delivered as a 0x03 BYTE
/// rather than SIGINT -- and with the old blocking `std.process.run` nobody
/// read that byte until the command had already finished. Here the poll loop
/// consults this between reads, so Ctrl+C (or Esc-Esc) terminates the child's
/// process group. Keystrokes that are not an interrupt are kept and handed
/// back to the prompt once the command finishes.
fn bashInputCancelProbe(_: ?*anyopaque) bool {
    const fd = std.Io.File.stdin().handle;
    if (std.c.isatty(fd) == 0) return false;
    var rounds: usize = 0;
    while (rounds < 64) : (rounds += 1) {
        var poll_fds = [1]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&poll_fds, 0) catch return false;
        if (ready == 0) return false;
        var byte: [1]u8 = undefined;
        const n = std.posix.read(fd, &byte) catch return false;
        if (n == 0) return false;
        if (bash_input_probe.feed(byte[0])) return true;
    }
    return false;
}

/// Wall-clock bound for a `!cmd` run, in seconds. `!`-prefix shell mode had
/// none at all, so `! tail -f log` wedged the session permanently.
fn bashInputTimeoutSeconds() u64 {
    const raw = @import("../core/env.zig").getenv("ZCODE_BASH_INPUT_TIMEOUT_SECONDS") orelse return 300;
    const parsed = std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return 300;
    return @max(@as(u64, 1), @min(parsed, 3600));
}

/// repl-slash-04: run a `!cmd` with the sandbox disabled, streaming its output
/// to the terminal while it runs and staying interruptible.
///
/// `raw_mode` stays ENABLED on purpose: the interrupt probe needs to read the
/// 0x03 byte itself (ISIG is off), so handing the tty back would lose the one
/// mechanism that makes this cancellable. The alt screen IS left for the
/// duration, so streamed output lands in normal scrollback instead of being
/// painted over by the next full-screen render.
fn runBashInputCommand(
    allocator: std.mem.Allocator,
    writer: anytype,
    fullscreen_active: *bool,
    cwd: []const u8,
    command: []const u8,
) !BashInputCapture {
    const shell_path = @import("../core/env.zig").getenv("SHELL") orelse "/bin/sh";
    const shell_name = std.fs.path.basename(shell_path);
    const shell_flag = if (std.mem.eql(u8, shell_name, "bash") or
        std.mem.eql(u8, shell_name, "zsh") or
        std.mem.eql(u8, shell_name, "sh"))
        "-lc"
    else
        "-c";

    const had_fullscreen = fullscreen_active.*;
    if (had_fullscreen) {
        try leaveAltScreen(writer);
        fullscreen_active.* = false;
    }
    defer if (had_fullscreen) {
        enterAltScreen(writer) catch {};
        fullscreen_active.* = true;
    };

    // repl-slash-04: fresh probe state per run, and whatever the user typed
    // while the command ran goes back to the prompt instead of being dropped.
    bash_input_probe = .{};
    bash_input_last_byte = '\n';
    defer repl_input_mod.pushBackBytes(bash_input_probe.typeAhead());

    var result = streaming_child_mod.run(allocator, .{
        .argv = &.{ shell_path, shell_flag, command },
        .cwd = cwd,
        .max_bytes = 256 * 1024,
        .timeout_ns = bashInputTimeoutSeconds() * std.time.ns_per_s,
        .cancel = bashInputCancelProbe,
        .on_chunk = bashInputEmitChunk,
    }) catch |err| {
        return .{
            .stdout = try allocator.dupe(u8, ""),
            .stderr = try std.fmt.allocPrint(allocator, "[bash-input error: {s}]", .{@errorName(err)}),
        };
    };
    defer result.deinit(allocator);

    const stdout_copy = try allocator.dupe(u8, result.stdout);
    errdefer allocator.free(stdout_copy);

    // Fold the outcome into the captured stderr so the transcript framing --
    // and therefore the next model turn -- records that the command was cut
    // short rather than silently showing partial output.
    const suffix: []const u8 = switch (result.outcome) {
        .exited => "",
        .timed_out => "\n[bash-input timed out; the command and its children were terminated]\n",
        .cancelled => "\n[bash-input interrupted; the command and its children were terminated]\n",
        // A `!cmd` run never opts into `allow_background_request`, so this
        // outcome cannot reach here -- the arm exists so adding one later is
        // a compile error rather than a silently empty suffix.
        .backgrounded => "\n[bash-input moved to the background; it is still running]\n",
    };
    const stderr_copy = try std.fmt.allocPrint(allocator, "{s}{s}", .{ result.stderr, suffix });
    if (suffix.len > 0) bashInputEmitChunk(null, .stderr, suffix);

    return .{ .stdout = stdout_copy, .stderr = stderr_copy };
}

fn runInteractiveShellCommandUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    raw_mode: *TerminalRawMode,
    fullscreen_active: *bool,
    handler: Handler,
    options: Options,
    command: []const u8,
) ![]u8 {
    const cwd = blk: {
        if (handler.command) |cmd_cb| {
            if (try cmd_cb(handler.ctx, allocator, "__shell_cwd")) |value| break :blk value;
        }
        break :blk try allocator.dupe(u8, if (options.status_workspace.len > 0) options.status_workspace else ".");
    };
    defer allocator.free(cwd);

    const had_fullscreen = fullscreen_active.*;
    if (had_fullscreen) {
        raw_mode.disable();
        try leaveAltScreen(writer);
        fullscreen_active.* = false;
    }

    const result = repl_interactive_shell_mod.runAttached(allocator, cwd, command) catch |err| {
        if (had_fullscreen and options.enable_alt_screen) {
            enterAltScreen(writer) catch {};
            fullscreen_active.* = true;
            raw_mode.enable();
        }
        return std.fmt.allocPrint(
            allocator,
            "/! {s}\n[interactive_shell_error={s}]",
            .{ command, @errorName(err) },
        );
    };

    if (had_fullscreen and options.enable_alt_screen) {
        enterAltScreen(writer) catch {};
        fullscreen_active.* = true;
        raw_mode.enable();
    }

    return result;
}

fn runModelPickerUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: Options,
    handler: Handler,
) !void {
    const cmd_cb = handler.command orelse return;

    const maybe_picker_payload = cmd_cb(handler.ctx, allocator, "__model_picker_data") catch |err| {
        var err_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
        try transcript.appendLine(allocator, msg);
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };

    if (maybe_picker_payload) |picker_payload| {
        defer allocator.free(picker_payload);

        var picker = parseModelPickerData(allocator, picker_payload) catch |err| {
            var err_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
            try transcript.appendLine(allocator, msg);
            try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
            return;
        };
        defer picker.deinit();

        if (picker.items.len == 0) {
            const maybe_output = cmd_cb(handler.ctx, allocator, "/model list") catch |err| {
                var err_buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
                return;
            };
            if (maybe_output) |output| {
                defer allocator.free(output);
                try transcript.appendText(allocator, output);
            } else {
                try transcript.appendLine(allocator, "no models available");
            }
            try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
            return;
        }

        setHint(runtime_hint_buf, runtime_hint_len, "model picker: up/down + enter");
        // The picker takes the composer's place under the transcript.
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        const maybe_selected = try runModelPickerOverlayLoopWithBindings(picker, options.bottom_margin_rows, options.keybindings);
        setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

        if (maybe_selected) |selected_idx| {
            const selected = picker.items[selected_idx];
            const set_command = try std.fmt.allocPrint(allocator, "/model {s}", .{selected.id});
            defer allocator.free(set_command);

            const maybe_output = cmd_cb(handler.ctx, allocator, set_command) catch |err| {
                var err_buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
                return;
            };

            if (maybe_output) |output| {
                defer allocator.free(output);
                try appendSlashCommandOutput(allocator, transcript, set_command, output);
            } else {
                try appendAnswerNotes(allocator, transcript, "Model switched", &.{selected.id});
            }
        } else {
            // A command's answer: bold title, muted note.
            var kept_buf: [320]u8 = undefined;
            const kept = std.fmt.bufPrint(&kept_buf, "{s} is still in use", .{picker.active_model}) catch "the model is still in use";
            try appendAnswerNotes(allocator, transcript, "Model unchanged", &.{kept});
        }

        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
    }
}

fn runFastToggleUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: Options,
    handler: Handler,
) !void {
    const cmd_cb = handler.command orelse return;
    const maybe_output = cmd_cb(handler.ctx, allocator, "/fast") catch |err| {
        var err_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
        try transcript.appendLine(allocator, msg);
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };

    if (maybe_output) |output| {
        defer allocator.free(output);
        try appendSlashCommandOutput(allocator, transcript, "/fast", output);
    } else {
        try appendAnswerNotes(allocator, transcript, "Fast mode updated", &.{});
    }

    try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
}

fn runBriefToggleUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: *Options,
    handler: Handler,
) !void {
    const cmd_cb = handler.command orelse {
        options.brief_mode = !options.brief_mode;
        setHint(runtime_hint_buf, runtime_hint_len, if (options.brief_mode) "brief mode on" else "brief mode off");
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
        return;
    };

    const command = if (options.brief_mode) "/brief off" else "/brief on";
    const maybe_output = cmd_cb(handler.ctx, allocator, command) catch |err| {
        var err_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
        try transcript.appendLine(allocator, msg);
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
        return;
    };

    applyBriefCommandSideEffects(options, command);
    setHint(runtime_hint_buf, runtime_hint_len, if (options.brief_mode) "brief mode on" else "brief mode off");

    if (maybe_output) |output| {
        defer allocator.free(output);
        try transcript.appendText(allocator, output);
    } else {
        try transcript.appendLine(allocator, if (options.brief_mode) "brief mode on" else "brief mode off");
    }

    try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
}

fn runThemePickerUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: *Options,
    handler: Handler,
) !void {
    const cmd_cb = handler.command orelse return;
    const before_setting = options.theme_setting;
    const before_syntax = options.highlight_code_blocks;

    setHint(runtime_hint_buf, runtime_hint_len, "theme picker: up/down + enter, ctrl+t syntax");
    const maybe_result = try runThemePickerOverlayLoopWithBindings(.{
        .current_setting = before_setting,
        .syntax_highlighting = before_syntax,
    }, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    if (maybe_result) |result| {
        if (result.setting != before_setting) {
            const set_command = try std.fmt.allocPrint(allocator, "/theme {s}", .{ui_theme.formatThemeSetting(result.setting)});
            defer allocator.free(set_command);
            const maybe_output = cmd_cb(handler.ctx, allocator, set_command) catch |err| {
                var err_buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
                return;
            };
            applyThemeSelection(options, result.setting);
            if (maybe_output) |output| {
                defer allocator.free(output);
                try transcript.appendText(allocator, output);
            }
        }

        if (result.syntax_highlighting != before_syntax) {
            const syntax_command = if (result.syntax_highlighting) "/theme syntax on" else "/theme syntax off";
            const maybe_output = cmd_cb(handler.ctx, allocator, syntax_command) catch |err| {
                var err_buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
                return;
            };
            options.highlight_code_blocks = result.syntax_highlighting;
            if (maybe_output) |output| {
                defer allocator.free(output);
                try transcript.appendText(allocator, output);
            }
        }

        if (result.setting == before_setting and result.syntax_highlighting == before_syntax) {
            try transcript.appendLine(allocator, "theme unchanged");
        }
    }
    // Closed with esc: nothing changed and nothing is said, as with the
    // other pickers.

    try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
}

fn runStylePickerUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: Options,
    handler: Handler,
) !void {
    const cmd_cb = handler.command orelse return;
    const maybe_current_style = cmd_cb(handler.ctx, allocator, "__style_current_name") catch |err| {
        var err_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "style picker unavailable: {s}", .{@errorName(err)}) catch "style picker unavailable";
        try transcript.appendLine(allocator, msg);
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };
    const current_style = maybe_current_style orelse try allocator.dupe(u8, "default");
    defer allocator.free(current_style);

    var picker = StylePickerData{
        .allocator = allocator,
        .current_style = current_style,
        .items = output_styles_mod.list(allocator, options.status_workspace) catch |err| {
            var err_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "style picker unavailable: {s}", .{@errorName(err)}) catch "style picker unavailable";
            try transcript.appendLine(allocator, msg);
            try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
            return;
        },
    };
    defer picker.deinit();

    if (picker.items.len == 0) {
        try transcript.appendLine(allocator, "no output styles available");
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    }

    setHint(runtime_hint_buf, runtime_hint_len, "styles: type to filter, enter to select");
    const maybe_selected = try runStylePickerOverlayLoopWithBindings(picker, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    if (maybe_selected) |selected_idx| {
        const selected_name = picker.items[selected_idx].name;
        if (std.ascii.eqlIgnoreCase(selected_name, current_style)) {
            try transcript.appendLine(allocator, "output style unchanged");
            try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
            return;
        }

        const set_command = try std.fmt.allocPrint(allocator, "/style {s}", .{selected_name});
        defer allocator.free(set_command);
        const maybe_output = cmd_cb(handler.ctx, allocator, set_command) catch |err| {
            var err_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
            try transcript.appendLine(allocator, msg);
            try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
            return;
        };

        if (maybe_output) |output| {
            defer allocator.free(output);
            try transcript.appendText(allocator, output);
        } else {
            try transcript.appendLine(allocator, "output style updated");
        }
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
    }
}

/// ui-dialogs-07 (PARTIAL): drive the local feedback survey overlay, persist
/// the rating to the local JSONL store, and echo a thanks line into the
/// transcript. Cancelling the rating step records nothing.
fn runFeedbackSurveyUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: Options,
) !void {
    setHint(runtime_hint_buf, runtime_hint_len, "feedback: pick 1-5, Enter to confirm, Esc to cancel");
    const maybe_result = try repl_overlay_mod.runFeedbackSurveyOverlayLoop(options.bottom_margin_rows);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    if (maybe_result) |result| {
        const path = feedback_survey_mod.defaultFeedbackPath(allocator) catch |err| {
            try appendAnswerNotes(allocator, transcript, "Feedback not saved", &.{@errorName(err)});
            try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
            return;
        };
        defer allocator.free(path);

        feedback_survey_mod.appendRating(allocator, path, result.rating, result.note(), build_options.app_version) catch |err| {
            try appendAnswerNotes(allocator, transcript, "Feedback not saved", &.{@errorName(err)});
            try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
            return;
        };

        var answer = std_io.StringBuilder.init(allocator);
        defer answer.deinit();
        const w = answer.writer();
        var rating_buf: [32]u8 = undefined;
        const key_cells = "rating".len;
        try answer_text_mod.title(w, "Feedback saved");
        try answer_text_mod.row(w, "rating", key_cells, std.fmt.bufPrint(&rating_buf, "{d} of 5", .{result.rating}) catch "");
        if (result.note().len > 0) try answer_text_mod.row(w, "note", key_cells, result.note());
        try answer_text_mod.note(w, "kept on this machine only \xc2\xb7 for a bug report use /issue");
        repl_agent_mod.separateTranscriptBlock(transcript, allocator);
        try transcript.appendText(allocator, std.mem.trimEnd(u8, answer.items(), "\n"));
    } else {
        try appendAnswerNotes(allocator, transcript, "Feedback cancelled", &.{"nothing was saved"});
    }
    try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
}

fn buildCommandPaletteData(allocator: std.mem.Allocator, options: Options) !CommandPaletteData {
    var items = std.array_list.Managed(CommandPaletteItem).init(allocator);
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit();
    }

    var model_state_buf: [160]u8 = undefined;
    const model_state = std.fmt.bufPrint(&model_state_buf, "{s}/{s}", .{ options.status_provider, options.status_model }) catch options.status_model;

    const theme_state = @tagName(options.theme);
    const density_state = formatUiDensity(options.ui_density);
    const transcript_state = if (options.show_transcript) "visible" else "hidden";
    const brief_state = boolState(options.brief_mode);
    const thinking_state = boolState(options.enable_thinking_summary);
    const auto_state = boolState(options.yolo_mode);
    const agent_state = dynamicAgentName(options);
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "h", "help", "Help", "Open the task-first help overview in the transcript", "Session", "");
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "s", "session_switcher", "Session switcher", "Browse saved sessions and resume one without typing /resume", "Session", "");
    try appendCommandPaletteItem(&items, allocator, "onboarding", "Onboarding", "Show setup status and next-step guidance", "/onboarding", "Session", "");
    try appendCommandPaletteItem(&items, allocator, "doctor", "Doctor", "Run diagnostics for the current zcode environment", "/doctor", "Session", "");
    try appendCommandPaletteItem(&items, allocator, "status", "Status report", "Append the full runtime status to the transcript", "/status", "Session", "");
    try appendCommandPaletteItem(&items, allocator, "transcript_view", "Transcript viewer", "Search, export, and inspect the transcript", "Ctrl+X Ctrl+T", "Transcript", "");
    try appendCommandPaletteItem(&items, allocator, "transcript_toggle", "Transcript visibility", "Hide or restore the live transcript viewport", "Ctrl+O", "Transcript", transcript_state);
    try appendCommandPaletteItem(&items, allocator, "brief", "Brief mode", "Collapse assistant chrome for denser transcript viewing", "Ctrl+Shift+B", "Display", brief_state);
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "b", "density", "UI density", "Toggle between full and clean fullscreen layouts", "Display", density_state);
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "p", "theme", "Theme picker", "Change theme and syntax-highlighting preferences", "Display", theme_state);
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "m", "model", "Model picker", "Switch provider/model without leaving the composer", "Models", model_state);
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "f", "quick_open", "Quick open", "Jump to a file or insert its path into the prompt", "Navigate", "");
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "g", "global_search", "Workspace search", "Find code with line preview and mention references", "Navigate", "");
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "t", "tasks", "Tasks", "Open the live task manager / background work overlay", "Runtime", if (options.footer_tasks_state.len > 0) options.footer_tasks_state else "");
    try appendCommandPaletteItem(&items, allocator, "teams", "Teams", "Inspect local team metadata and message activity", "/teams", "Runtime", "");
    try appendCommandPaletteItem(&items, allocator, "bridge", "Bridge", "Inspect MCP/browser bridge status", "/bridge", "Runtime", "");
    try appendCommandPaletteItem(&items, allocator, "thinking", "Thinking summaries", "Enable or disable reasoning-summary output", "Alt+T", "Runtime", thinking_state);
    try appendCommandPaletteItem(&items, allocator, "auto", "Auto mode", "Toggle automatic tool approvals for this session", "/yolo", "Runtime", auto_state);
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "a", "runtime_panel", "Runtime panel", "Open the runtime control panel with automation, tasks, and model state", "Runtime", if (agent_state.len > 0) agent_state else options.status_approval_mode);

    return .{
        .allocator = allocator,
        .title = "Command Palette",
        .items = try items.toOwnedSlice(),
    };
}

fn buildRuntimePanelData(allocator: std.mem.Allocator, options: Options) !RuntimePanelData {
    var items = std.array_list.Managed(CommandPaletteItem).init(allocator);
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit();
    }

    var model_state_buf: [160]u8 = undefined;
    const model_state = std.fmt.bufPrint(&model_state_buf, "{s}/{s}", .{ options.status_provider, options.status_model }) catch options.status_model;
    const thinking_state = boolState(options.enable_thinking_summary);
    const auto_state = boolState(options.yolo_mode);
    const agent_state = dynamicAgentName(options);
    const circuit_state = dynamicCircuitState(options);

    var status_state_buf: [160]u8 = undefined;
    const status_state = std.fmt.bufPrint(
        &status_state_buf,
        "{s} / {s}{s}{s}",
        .{
            options.status_approval_mode,
            options.status_sandbox,
            if (agent_state.len > 0) "  •  @" else "",
            agent_state,
        },
    ) catch options.status_approval_mode;

    try appendCommandPaletteItem(&items, allocator, "status", "Status report", "Append the full runtime status to the transcript", "/status", "Runtime", status_state);
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "s", "session_switcher", "Session switcher", "Resume another saved session from the current workspace state", "Runtime", "");
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "m", "model", "Model picker", "Switch provider/model without leaving the composer", "Models", model_state);
    try appendLeaderCommandPaletteItem(&items, allocator, options.ui_leader_key, "t", "tasks", "Tasks", "Open the live task manager / background work overlay", "Automation", if (options.footer_tasks_state.len > 0) options.footer_tasks_state else "");
    try appendCommandPaletteItem(&items, allocator, "teams", "Teams", "Inspect local team metadata and message activity", "/teams", "Automation", "");
    try appendCommandPaletteItem(&items, allocator, "bridge", "Bridge", "Inspect MCP/browser bridge status", "/bridge", "Automation", "");
    try appendCommandPaletteItem(&items, allocator, "thinking", "Thinking summaries", "Enable or disable reasoning-summary output", "Alt+T", "Automation", thinking_state);
    try appendCommandPaletteItem(&items, allocator, "auto", "Auto mode", "Toggle automatic tool approvals for this session", "/yolo", "Automation", auto_state);
    if (circuit_state.len > 0 and !std.mem.eql(u8, circuit_state, "closed")) {
        try appendCommandPaletteItem(&items, allocator, "status", "Circuit breaker", "Current provider circuit-breaker state", "", "Automation", circuit_state);
    }

    return .{
        .allocator = allocator,
        .title = "Runtime Control Panel",
        .items = try items.toOwnedSlice(),
    };
}

fn runDensityToggleUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: *Options,
    handler: Handler,
) !void {
    const next_density: UiDensity = if (options.ui_density == .full) .clean else .full;
    options.ui_density = next_density;
    options.shortcuts_panel_visible = false;

    if (handler.command) |cmd_cb| {
        const command = try std.fmt.allocPrint(allocator, "/config set ui_density {s}", .{formatUiDensity(next_density)});
        defer allocator.free(command);
        const maybe_output = cmd_cb(handler.ctx, allocator, command) catch |err| {
            std.log.warn("failed to persist ui_density: {s}", .{@errorName(err)});
            try transcript.appendLine(allocator, if (next_density == .clean) "UI density switched to clean" else "UI density switched to full");
            try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
            return;
        };
        if (maybe_output) |output| {
            defer allocator.free(output);
            try transcript.appendText(allocator, output);
        } else {
            try transcript.appendLine(allocator, if (next_density == .clean) "UI density switched to clean" else "UI density switched to full");
        }
    } else {
        try transcript.appendLine(allocator, if (next_density == .clean) "UI density switched to clean" else "UI density switched to full");
    }

    try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
}

fn runCommandPaletteUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    input_buf: *std_io.StringBuilder,
    input_cursor: *usize,
    prompt_history: *PromptHistoryState,
    prompt_undo: *PromptUndoState,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: *usize,
    mode: SessionMode,
    options: *Options,
    handler: Handler,
    original_status_approval_mode: []const u8,
) !void {
    var palette = try buildCommandPaletteData(allocator, options.*);
    defer palette.deinit();

    if (palette.items.len == 0) {
        setHint(input_hint_buf, input_hint_len, "command palette: no actions available");
        return;
    }

    setHint(runtime_hint_buf, runtime_hint_len, "command palette: type to filter, enter open");
    const maybe_selected = try runCommandPaletteOverlayLoopWithBindings(palette, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    const selected_idx = maybe_selected orelse return;
    const selected = palette.items[selected_idx].id;

    if (std.mem.eql(u8, selected, "help")) {
        try runSlashCommandUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler, "/help", "help unavailable");
        return;
    }
    if (std.mem.eql(u8, selected, "onboarding")) {
        try runSlashCommandUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler, "/onboarding", "onboarding unavailable");
        return;
    }
    if (std.mem.eql(u8, selected, "doctor")) {
        try runSlashCommandUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler, "/doctor", "doctor unavailable");
        return;
    }
    if (std.mem.eql(u8, selected, "status")) {
        try runSlashCommandUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler, "/status", "status unavailable");
        return;
    }
    if (std.mem.eql(u8, selected, "session_switcher")) {
        try runSessionSwitcherUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler);
        return;
    }
    if (std.mem.eql(u8, selected, "model")) {
        try runModelPickerUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler);
        return;
    }
    if (std.mem.eql(u8, selected, "theme")) {
        try runThemePickerUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options, handler);
        return;
    }
    if (std.mem.eql(u8, selected, "density")) {
        try runDensityToggleUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options, handler);
        return;
    }
    if (std.mem.eql(u8, selected, "brief")) {
        try runBriefToggleUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options, handler);
        return;
    }
    if (std.mem.eql(u8, selected, "transcript_toggle")) {
        options.show_transcript = !options.show_transcript;
        setHint(runtime_hint_buf, runtime_hint_len, if (options.show_transcript) "transcript restored" else "transcript hidden");
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset.*, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "transcript_view")) {
        try runTranscriptOverlayUi(allocator, transcript, runtime_hint_buf, runtime_hint_len, options.*);
        try renderFullScreen(writer, transcript, true, input_buf.items(), scroll_offset.*, runtime_hint_buf[0..runtime_hint_len.*], mode, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "quick_open")) {
        try runQuickOpenUi(allocator, writer, transcript, input_buf, input_cursor, prompt_history, prompt_undo, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, scroll_offset, mode, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "global_search")) {
        try runGlobalSearchUi(allocator, writer, transcript, input_buf, input_cursor, prompt_history, prompt_undo, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, scroll_offset, mode, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "tasks")) {
        try runTasksOverlayUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, handler, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "teams")) {
        try runTeamsOverlayUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, handler, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "bridge")) {
        try runBridgeOverlayUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, handler, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "thinking")) {
        try runThinkingToggleDialogUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, options);
        return;
    }
    if (std.mem.eql(u8, selected, "auto")) {
        try runAutoModeDialogUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, options, handler, original_status_approval_mode);
        return;
    }
    if (std.mem.eql(u8, selected, "runtime_panel")) {
        try runRuntimePanelUi(
            allocator,
            writer,
            transcript,
            input_buf,
            input_cursor,
            prompt_history,
            prompt_undo,
            input_hint_buf,
            input_hint_len,
            runtime_hint_buf,
            runtime_hint_len,
            scroll_offset,
            mode,
            options,
            handler,
            original_status_approval_mode,
        );
        return;
    }
}

fn runRuntimePanelUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    input_buf: *std_io.StringBuilder,
    input_cursor: *usize,
    prompt_history: *PromptHistoryState,
    prompt_undo: *PromptUndoState,
    input_hint_buf: *[320]u8,
    input_hint_len: *usize,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: *usize,
    mode: SessionMode,
    options: *Options,
    handler: Handler,
    original_status_approval_mode: []const u8,
) !void {
    var panel = try buildRuntimePanelData(allocator, options.*);
    defer panel.deinit();

    if (panel.items.len == 0) {
        setHint(input_hint_buf, input_hint_len, "runtime panel: no actions available");
        return;
    }

    setHint(runtime_hint_buf, runtime_hint_len, "runtime panel: type to filter, enter open");
    const maybe_selected = try runRuntimePanelOverlayLoopWithBindings(panel, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    const selected_idx = maybe_selected orelse return;
    const selected = panel.items[selected_idx].id;

    if (std.mem.eql(u8, selected, "status")) {
        try runSlashCommandUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler, "/status", "status unavailable");
        return;
    }
    if (std.mem.eql(u8, selected, "session_switcher")) {
        try runSessionSwitcherUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler);
        return;
    }
    if (std.mem.eql(u8, selected, "model")) {
        try runModelPickerUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset.*, mode, options.*, handler);
        return;
    }
    if (std.mem.eql(u8, selected, "tasks")) {
        try runTasksOverlayUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, handler, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "teams")) {
        try runTeamsOverlayUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, handler, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "bridge")) {
        try runBridgeOverlayUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, handler, options.*);
        return;
    }
    if (std.mem.eql(u8, selected, "thinking")) {
        try runThinkingToggleDialogUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, options);
        return;
    }
    if (std.mem.eql(u8, selected, "auto")) {
        try runAutoModeDialogUi(allocator, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, options, handler, original_status_approval_mode);
        return;
    }
    if (std.mem.eql(u8, selected, "quick_open")) {
        try runQuickOpenUi(allocator, writer, transcript, input_buf, input_cursor, prompt_history, prompt_undo, input_hint_buf, input_hint_len, runtime_hint_buf, runtime_hint_len, scroll_offset, mode, options.*);
        return;
    }
}

/// Pure dispatch-decision for the bare session-switcher entrypoints. Bare
/// `/resume`, its reference alias `/continue`, and `/sessions` open the
/// interactive picker; any of those forms WITH an argument (e.g. `/resume <id>`)
/// flows to the command handler instead so the existing UUID/fuzzy-resolution
/// path runs. Kept pure (no IO/alloc) so the dispatch decision is testable
/// without a TTY. commands-sweep-04.
fn shouldOpenSessionSwitcher(line: []const u8) bool {
    return std.mem.eql(u8, line, "/resume") or
        std.mem.eql(u8, line, "/continue") or
        std.mem.eql(u8, line, "/sessions");
}

const NO_SAVED_SESSIONS_NOTE = "a conversation in this workspace shows up here once it has a turn";

fn runSessionSwitcherUi(
    allocator: std.mem.Allocator,
    writer: anytype,
    transcript: *UiTranscript,
    runtime_hint_buf: *[320]u8,
    runtime_hint_len: *usize,
    scroll_offset: usize,
    mode: SessionMode,
    options: Options,
    handler: Handler,
) !void {
    const cmd_cb = handler.command orelse {
        setHint(runtime_hint_buf, runtime_hint_len, "session switcher unavailable");
        return;
    };

    const maybe_payload = cmd_cb(handler.ctx, allocator, "__sessions_overlay_data") catch |err| {
        var err_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "session switcher unavailable: {s}", .{@errorName(err)}) catch "session switcher unavailable";
        setHint(runtime_hint_buf, runtime_hint_len, msg);
        return;
    };
    const payload = maybe_payload orelse {
        try appendAnswerNotes(allocator, transcript, "No saved sessions", &.{NO_SAVED_SESSIONS_NOTE});
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    };
    defer allocator.free(payload);

    var data = parseSessionSwitcherData(allocator, payload) catch |err| {
        var err_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "session switcher parse failed: {s}", .{@errorName(err)}) catch "session switcher parse failed";
        setHint(runtime_hint_buf, runtime_hint_len, msg);
        return;
    };
    defer data.deinit();

    if (data.items.len == 0) {
        try appendAnswerNotes(allocator, transcript, "No saved sessions", &.{NO_SAVED_SESSIONS_NOTE});
        try renderFullScreen(writer, transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len.*], mode, options);
        return;
    }

    setHint(runtime_hint_buf, runtime_hint_len, "session switcher: type to filter, enter resume");
    const maybe_selected = try runSessionSwitcherOverlayLoopWithBindings(data, options.bottom_margin_rows, options.keybindings);
    setHint(runtime_hint_buf, runtime_hint_len, "idle: waiting for your input");

    const selected_idx = maybe_selected orelse return;
    const session_id = data.items[selected_idx].id;
    const resume_command = try std.fmt.allocPrint(allocator, "/resume {s}", .{session_id});
    defer allocator.free(resume_command);
    try runSlashCommandUi(allocator, writer, transcript, runtime_hint_buf, runtime_hint_len, scroll_offset, mode, options, handler, resume_command, "session resume unavailable");
}

// Session/plan/brainstorm helpers delegated to repl_session_mod
const repl_session_mod = @import("repl_session.zig");

fn shouldPromoteBrainstormToPlanning(line: []const u8) bool {
    return repl_session_mod.shouldPromoteBrainstormToPlanning(line);
}

fn shouldAutoPromoteBrainstormOutputToPlanning(output: []const u8) bool {
    return repl_session_mod.shouldAutoPromoteBrainstormOutputToPlanning(output);
}

fn buildBrainstormPromotionPrompt(allocator: std.mem.Allocator, user_confirmation: []const u8) ![]u8 {
    return repl_session_mod.buildBrainstormPromotionPrompt(allocator, user_confirmation);
}

/// True when `text` is one of the agent loop's synthesized stall /
/// error responses (not anything the model wrote). The plan-mode
/// post-turn handler uses this to refuse to wrap a stall message into
/// a plan file and open the approval overlay on it.
fn isAgentStallMessage(text: []const u8) bool {
    const prefixes = [_][]const u8{
        "The model got stuck repeating the same response",
        "Repeated the same tool call twice in a row",
        "The model could not execute the requested work",
        "Execution paused: model kept returning intent text",
        "Stopped after reaching max tool rounds",
        "Model returned an empty response",
        "Model produced internal reasoning but no visible answer",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, text, p)) return true;
    }
    return false;
}

fn normalizePlanMarkdown(allocator: std.mem.Allocator, model_output: []const u8) ![]u8 {
    return repl_session_mod.normalizePlanMarkdown(allocator, model_output);
}

fn savePlanFile(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    return repl_session_mod.savePlanFile(allocator, text);
}

fn setOwnedOptional(allocator: std.mem.Allocator, slot: *?[]u8, value: []const u8) !void {
    return repl_session_mod.setOwnedOptional(allocator, slot, value);
}

fn clearOwnedOptional(allocator: std.mem.Allocator, slot: *?[]u8) void {
    repl_session_mod.clearOwnedOptional(allocator, slot);
}

fn buildApprovedPlanExecutionPrompt(allocator: std.mem.Allocator, plan_path: []const u8) ![]u8 {
    return repl_session_mod.buildApprovedPlanExecutionPrompt(allocator, plan_path);
}

fn formatTaskNotificationAlloc(allocator: std.mem.Allocator, raw_line: []const u8) ![]u8 {
    return repl_session_mod.formatTaskNotificationAlloc(allocator, raw_line);
}

fn ingestTaskNotifications(
    allocator: std.mem.Allocator,
    transcript: *UiTranscript,
    use_fullscreen: bool,
    writer: anytype,
    scroll_offset: *usize,
    mode: SessionMode,
    options: Options,
    cursor: *usize,
    strip_state: *TaskNotificationStripState,
) !void {
    const note_path = try tool_helpers.workspacePathAlloc(allocator, ".", tool_helpers.TASK_NOTIFICATIONS_SUBPATH);
    defer allocator.free(note_path);
    const file = std.Io.Dir.cwd().openFile(rt.io, note_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(rt.io);

    const stat = try file.stat(rt.io);
    const file_size: usize = @intCast(stat.size);
    var start = cursor.*;
    if (start > file_size) start = 0;
    if (start == file_size) return;

    const max_chunk: usize = 128 * 1024;
    if (file_size - start > max_chunk) {
        start = file_size - max_chunk;
    }

    const read_len = file_size - start;
    const data_full = try allocator.alloc(u8, read_len);
    defer allocator.free(data_full);
    var data = data_full;
    if (read_len > 0) {
        const offset: u64 = @intCast(start);
        const n = try file.readPositionalAll(rt.io, data_full, offset);
        if (n < data_full.len) data = data_full[0..n];
    }

    var scan = data;
    if (start > 0) {
        if (std.mem.indexOfScalar(u8, scan, '\n')) |nl| {
            scan = scan[nl + 1 ..];
        } else {
            scan = &.{};
        }
    }

    var line_iter = std.mem.splitScalar(u8, scan, '\n');
    var appended = false;
    while (line_iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        const msg = try formatTaskNotificationAlloc(allocator, trimmed);
        defer allocator.free(msg);
        appendTaskNotificationSummary(allocator, strip_state, trimmed);

        if (use_fullscreen) {
            if (!appended) try appendTranscriptDivider(allocator, transcript, "\xe2\x9a\xa1 Task");
            try transcript.appendLine(allocator, msg);
        } else {
            try writeInlineNotice(allocator, writer, msg, options);
        }
        appended = true;
    }
    cursor.* = file_size;

    if (appended and use_fullscreen) {
        scroll_offset.* = 0;
        try renderFullScreen(writer, transcript, true, "", scroll_offset.*, "", mode, options);
    }
}

/// r3-chrome-01: the default 2.1.261-style startup header for the
/// fullscreen transcript -- edualc src/components/LogoV2/CondensedLogo.tsx,
/// the layout the reference renders whenever there is nothing more urgent
/// to say (`!hasReleaseNotes && !showOnboarding`): the three-row mascot
/// glyph (figures.CONDENSED_LOGO_ROWS) beside "zcode vX", "<model> \xc2\xb7
/// <provider>", and the cwd -- no card border, no "Quick reference" tips
/// list. The project-onboarding "/init" nudge survives as a single dim
/// line beneath the header instead of the legacy card's whole "Quick
/// reference" section. `options.legacy_banner` (config `ui_legacy_banner`,
/// default false) opts back into `appendWelcomeBannerLegacy` below for
/// anyone who preferred the old card.
fn appendWelcomeBanner(allocator: std.mem.Allocator, transcript: *UiTranscript, options: Options) !void {
    if (options.legacy_banner) return appendWelcomeBannerLegacy(allocator, transcript, options);

    // The whole text: the painter fits each row to the terminal when it is
    // painted (the cwd cut in the middle, the rest at the end), so a resize
    // to a wider terminal shows what a narrower one had to leave out.
    const lines = try repl_render_mod.buildCondensedHeaderLines(
        allocator,
        options.app_version,
        options.status_model,
        options.status_provider,
        options.status_workspace,
        4096,
    );
    defer for (lines) |line| allocator.free(line);

    try transcript.appendLine(allocator, "");
    // Row 0 ("zcode vX") reads as the product identity and is bolded, the
    // same way the reference bolds "Claude Code" in its first info line;
    // rows 1-2 (model/provider, cwd) are dimmed secondary detail.
    // Plain rows: repl_render's brand row painter recognises the mark and
    // colours it, because transcript text is sanitised before painting.
    for (0..3) |i| {
        const glyph_row = figures.CONDENSED_LOGO_ROWS[i];
        const rendered = try std.fmt.allocPrint(allocator, " {s}  {s}", .{ glyph_row, lines[i] });
        defer allocator.free(rendered);
        try transcript.appendLine(allocator, rendered);
    }

    // The brand banner is the mark and its three text rows, nothing else:
    // no first-run "/init" tip row. The onboarding view is still counted,
    // so the legacy card's nudge graduates on the same schedule.
    if (options.status_workspace.len > 0 and onboarding_mod.shouldShowProjectOnboarding(allocator, options.status_workspace)) {
        onboarding_mod.incrementSeenCount(allocator, options.status_workspace);
    }
    // No blank row of its own under the banner: the block that follows
    // brings one (the first user message's bar, a notice), so there is
    // exactly one between them.
}

/// Render the launch dashboard into the fullscreen transcript. It follows
/// modern TUI practice: a compact identity card, explicit context chips,
/// and task-oriented commands instead of a long static help paragraph.
///
/// r3-chrome-01: kept as an opt-in (`options.legacy_banner` /
/// config `ui_legacy_banner = true`) alternative to the condensed
/// `appendWelcomeBanner` above, which is now the 2.1.261-parity default.
fn appendWelcomeBannerLegacy(allocator: std.mem.Allocator, transcript: *UiTranscript, options: Options) !void {
    const color = shouldStyle(options);
    try transcript.appendLine(allocator, "");

    var model_value_buf: [160]u8 = undefined;
    const model_value = std.fmt.bufPrint(&model_value_buf, "{s}/{s}", .{ options.status_provider, options.status_model }) catch options.status_model;

    const card_top = if (color)
        try std.fmt.allocPrint(allocator, "    {s}╭" ++ (comptime_str.repeat("─", 66)) ++ "╮{s}", .{ repl_markdown_mod.brandAccentDimAnsi(options), ANSI_RESET })
    else
        try allocator.dupe(u8, "    +" ++ (comptime_str.repeat("-", 66)) ++ "+");
    defer allocator.free(card_top);
    try transcript.appendLine(allocator, card_top);

    const title = if (color)
        try std.fmt.allocPrint(
            allocator,
            "    {s}│{s}  {s}{s} zcode{s} {s}v{s}{s}  {s}terminal workbench for agentic code{s}",
            .{
                repl_markdown_mod.brandAccentDimAnsi(options),
                ANSI_RESET,
                repl_markdown_mod.brandAccentBoldAnsi(options),
                figures.BLACK_DIAMOND,
                ANSI_RESET,
                ANSI_DIM,
                options.app_version,
                ANSI_RESET,
                ANSI_DIM,
                ANSI_RESET,
            },
        )
    else
        try std.fmt.allocPrint(allocator, "    |  * zcode v{s}  terminal workbench for agentic code", .{options.app_version});
    defer allocator.free(title);
    try transcript.appendLine(allocator, title);

    try appendWelcomeRow(allocator, transcript, color, options, "workspace", options.status_workspace);
    try appendWelcomeRow(allocator, transcript, color, options, "model", model_value);
    try appendWelcomeRow(allocator, transcript, color, options, "safety", options.status_approval_mode);

    // Surface KAIROS proposals queued while the user was away.
    const kairos_pending = kairos_brief_mod.proposalCount(allocator, options.status_workspace);
    if (kairos_pending > 0) {
        const kv = try std.fmt.allocPrint(allocator, "{d} proposal(s) pending -- /kairos to review", .{kairos_pending});
        defer allocator.free(kv);
        try appendWelcomeRow(allocator, transcript, color, options, "kairos", kv);
    }

    const card_bottom = if (color)
        try std.fmt.allocPrint(allocator, "    {s}╰" ++ (comptime_str.repeat("─", 66)) ++ "╯{s}", .{ repl_markdown_mod.brandAccentDimAnsi(options), ANSI_RESET })
    else
        try allocator.dupe(u8, "    +" ++ (comptime_str.repeat("-", 66)) ++ "+");
    defer allocator.free(card_bottom);
    try transcript.appendLine(allocator, card_bottom);
    try transcript.appendLine(allocator, "");

    try appendWelcomeSection(allocator, transcript, color, options, "Quick reference");
    try appendWelcomeCommand(allocator, transcript, color, options, "type", "ask a task in plain English, then press Enter");
    try appendWelcomeCommand(allocator, transcript, color, options, "@file", "attach a file as context");
    try appendWelcomeCommand(allocator, transcript, color, options, "/", "browse commands; / + i for /init, / + h for help");
    try appendWelcomeCommand(allocator, transcript, color, options, options.ui_leader_key, "command palette (h), pick model (m), sessions (s)");
    try appendWelcomeCommand(allocator, transcript, color, options, "Esc Esc", "cancel turn  •  Ctrl+C x3 to exit");

    // Contextual example based on the repo's git history: "Try
    // 'add tests for src/core/format.zig'". Best-effort -- if git isn't
    // available, the workspace isn't a repo, or every candidate got
    // filtered as non-core, we silently skip the tip. Ported from
    // claude-code-main/src/utils/exampleCommands.ts.
    if (options.status_workspace.len > 0) {
        const example_commands = @import("../core/example_commands.zig");
        if (example_commands.getExamplePrompt(allocator, options.status_workspace) catch null) |prompt| {
            defer allocator.free(prompt);
            var tip_buf: [512]u8 = undefined;
            const tip = std.fmt.bufPrint(&tip_buf, "Try \"{s}\"", .{prompt}) catch "";
            if (tip.len > 0) {
                try appendWelcomeTip(allocator, transcript, color, options, tip);
            }
        }
    }
    // First-run nudge: when the workspace has no ZCODE.md or
    // CLAUDE.md yet, point the user at /init. The hint vanishes as
    // soon as either file exists, so returning users never see it.
    // Ported from claude-code-main's shouldShowProjectOnboarding
    // gate in src/projectOnboardingState.ts: the nudge also graduates
    // after it has been shown 4 times or once onboarding is marked
    // complete, both tracked in the persistent runtime-state store.
    // We bump the per-project seen-count exactly here -- the one site
    // that actually renders the nudge -- so the cap matches the
    // reference's incrementProjectOnboardingSeenCount semantics.
    if (options.status_workspace.len > 0 and onboarding_mod.shouldShowProjectOnboarding(allocator, options.status_workspace)) {
        try appendWelcomeTip(allocator, transcript, color, options, "This workspace has no ZCODE.md -- run /init to create one");
        onboarding_mod.incrementSeenCount(allocator, options.status_workspace);
    }
    try transcript.appendLine(allocator, "");
}

/// Build the "what's new since you last looked" startup surface (Task 14.15 /
/// styles-onboarding-05). Loads the persisted last-seen release-notes version,
/// filters the embedded changelog to versions strictly newer than it (capped at
/// changelog_mod.MAX_RELEASE_NOTES_SHOWN), stamps the current version as seen,
/// and returns the formatted notes as an owned string. Returns null when there
/// is nothing new to show.
///
/// On the very first run after this ships the stored version is empty. Rather
/// than greet every existing user with the full changelog, we stamp silently in
/// that case and surface nothing -- matching the reference's "no previous
/// version, stamp without flooding" stance (releaseNotes.ts setup path).
/// Caller owns the returned slice.
fn buildReleaseNotesOnStartup(allocator: std.mem.Allocator, current_version: []const u8) !?[]u8 {
    if (build_options.changelog.len == 0) return null;

    var state = runtime_state_mod.load(allocator);
    defer state.deinit();

    const last_seen = runtime_state_mod.getLastReleaseNotesSeen(&state);
    const current_base = changelog_mod.stripBuildMetadata(current_version);

    // Nothing new when the current version is already the last-seen one.
    if (last_seen.len > 0) {
        const last_base = changelog_mod.stripBuildMetadata(last_seen);
        if (changelog_mod.compareVersions(last_base, current_base) != .lt) return null;
    }

    // First run (empty last_seen): stamp the current version silently and show
    // nothing, so existing users do not get a wall of notes on upgrade-to-this.
    const first_run = last_seen.len == 0;

    // Always stamp the current version as seen (best-effort) so the surface
    // appears at most once per upgrade.
    runtime_state_mod.setLastReleaseNotesSeen(&state, current_base);
    // A locked update of the one field, not a save of the whole document
    // loaded above (which would undo another process's changes since).
    runtime_state_mod.recordReleaseNotesSeen(allocator, current_base);

    if (first_run) return null;

    const entries = changelog_mod.checkForReleaseNotes(allocator, build_options.changelog, last_seen, current_version);
    defer changelog_mod.freeEntries(allocator, entries);
    if (entries.len == 0) return null;

    return try changelog_mod.formatRecent(allocator, entries, changelog_mod.MAX_RELEASE_NOTES_SHOWN);
}

/// Append the startup release-notes surface to the fullscreen transcript.
/// Best-effort: any failure simply skips the surface.
fn appendReleaseNotesOnStartup(allocator: std.mem.Allocator, transcript: *UiTranscript, options: Options) void {
    // One line, not the notes themselves: an upgrade across many versions
    // used to pour thousands of changelog rows into the transcript and push
    // the banner off the screen. `/release-notes` has the full text.
    const notes = (buildReleaseNotesOnStartup(allocator, options.app_version) catch return) orelse return;
    allocator.free(notes);
    const line = std.fmt.allocPrint(allocator, "  Updated to v{s} \xc2\xb7 /release-notes shows what changed", .{
        changelog_mod.stripBuildMetadata(options.app_version),
    }) catch return;
    defer allocator.free(line);
    transcript.appendLine(allocator, "") catch {};
    transcript.appendLine(allocator, line) catch {};
}

/// Write the startup release-notes notice to the non-fullscreen / piped
/// writer. Best-effort.
fn writeReleaseNotesOnStartup(allocator: std.mem.Allocator, writer: anytype, options: Options) void {
    const notes = (buildReleaseNotesOnStartup(allocator, options.app_version) catch return) orelse return;
    allocator.free(notes);
    writer.print("\n  Updated to v{s} \xc2\xb7 /release-notes shows what changed\n", .{changelog_mod.stripBuildMetadata(options.app_version)}) catch return;
}

fn appendWelcomeSection(allocator: std.mem.Allocator, transcript: *UiTranscript, color: bool, options: Options, title: []const u8) !void {
    const line = if (color)
        try std.fmt.allocPrint(
            allocator,
            "    {s}{s}{s} {s}{s}{s}",
            .{ repl_markdown_mod.brandAccentAnsi(options), figures.BLOCKQUOTE_BAR, ANSI_RESET, ANSI_BOLD, title, ANSI_RESET },
        )
    else
        try std.fmt.allocPrint(allocator, "    {s} {s}", .{ figures.BLOCKQUOTE_BAR, title });
    defer allocator.free(line);
    try transcript.appendLine(allocator, line);
}

fn appendWelcomeCommand(allocator: std.mem.Allocator, transcript: *UiTranscript, color: bool, options: Options, command: []const u8, description: []const u8) !void {
    const line = if (color)
        try std.fmt.allocPrint(
            allocator,
            "      {s}{s: <10}{s}  {s}{s}{s}",
            .{ repl_markdown_mod.brandAccentBoldAnsi(options), command, ANSI_RESET, ANSI_DIM, description, ANSI_RESET },
        )
    else
        try std.fmt.allocPrint(allocator, "      {s: <10}  {s}", .{ command, description });
    defer allocator.free(line);
    try transcript.appendLine(allocator, line);
}

fn appendWelcomeRow(allocator: std.mem.Allocator, transcript: *UiTranscript, color: bool, options: Options, label: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    const line = if (color)
        try std.fmt.allocPrint(
            allocator,
            "    {s}│{s}   {s}{s: <9}{s}  {s}",
            .{ repl_markdown_mod.brandAccentDimAnsi(options), ANSI_RESET, ANSI_DIM, label, ANSI_RESET, value },
        )
    else
        try std.fmt.allocPrint(allocator, "    |   {s: <9}  {s}", .{ label, value });
    defer allocator.free(line);
    try transcript.appendLine(allocator, line);
}

fn appendWelcomeTip(allocator: std.mem.Allocator, transcript: *UiTranscript, color: bool, options: Options, text: []const u8) !void {
    // Tip text is dimmed so the mint bullet pops visually. The
    // previous rendering put default-color tip text next to a
    // default-color bullet (when color was off) or a mint bullet
    // next to default-color text (when color was on). The mint
    // bullet alone doesn't read as a tip marker -- with the tip
    // text dimmed, the bullet stands out as the scannable anchor
    // and the text sits clearly in secondary-info tone.
    const line = if (color)
        try std.fmt.allocPrint(allocator, "      {s}" ++ figures.BULLET ++ "{s} {s}{s}{s}", .{
            repl_markdown_mod.brandAccentAnsi(options),
            ANSI_RESET,
            ANSI_DIM,
            text,
            ANSI_RESET,
        })
    else
        try std.fmt.allocPrint(allocator, "      " ++ figures.BULLET ++ " {s}", .{text});
    defer allocator.free(line);
    try transcript.appendLine(allocator, line);
}

fn writeWelcomeHeaderRow(writer: anytype, color: bool, label: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    if (color) {
        try writer.print("    {s}\xe2\x94\x82{s}   {s}{s: <9}{s}  {s}\n", .{ ANSI_DIM, ANSI_RESET, ANSI_DIM, label, ANSI_RESET, value });
    } else {
        try writer.print("    |   {s: <9}  {s}\n", .{ label, value });
    }
}

fn writeWelcomeHeaderCommand(writer: anytype, color: bool, options: Options, command: []const u8, description: []const u8) !void {
    if (color) {
        try writer.print("      {s}{s: <10}{s}  {s}{s}{s}\n", .{
            repl_markdown_mod.brandAccentBoldAnsi(options), command, ANSI_RESET, ANSI_DIM, description, ANSI_RESET,
        });
    } else {
        try writer.print("      {s: <10}  {s}\n", .{ command, description });
    }
}

/// r3-chrome-01: the non-fullscreen / piped-output twin of the condensed
/// `appendWelcomeBanner` above -- same three-row glyph + info-line layout,
/// same single-line onboarding nudge, no card border or "Quick reference"
/// list. `options.legacy_banner` opts back into `writeWelcomeHeaderLegacy`.
fn writeWelcomeHeader(allocator: std.mem.Allocator, writer: anytype, options: Options) !void {
    if (options.legacy_banner) return writeWelcomeHeaderLegacy(allocator, writer, options);

    // The whole text, fitted to the terminal by the fullscreen banner's own
    // painter: the cwd cut in the middle so the project folder survives, the
    // other rows at the end, every row filled to the edge and no further.
    // Output that is not a terminal is not cut.
    const lines = try repl_render_mod.buildCondensedHeaderLines(
        allocator,
        options.app_version,
        options.status_model,
        options.status_provider,
        options.status_workspace,
        4096,
    );
    defer for (lines) |line| allocator.free(line);

    try writer.writeAll("\n");
    // Laid out like the fullscreen banner: one cell in, the mint mark, then
    // `zcode` bold with the version muted, and the muted model and cwd rows.
    const cols = repl_agent_mod.inlineCols();
    for (0..3) |i| {
        var row_buf: [5 * 1024]u8 = undefined;
        const row = std.fmt.bufPrint(&row_buf, " {s}  {s}", .{ figures.CONDENSED_LOGO_ROWS[i], lines[i] }) catch lines[i];
        try repl_render_mod.writeBannerRow(writer, row, cols, options);
    }

    // Same as the fullscreen banner: the mark and three text rows, no
    // "/init" tip row, but the onboarding view is still counted.
    const needs_instruction_file = options.status_workspace.len > 0 and
        onboarding_mod.shouldShowProjectOnboarding(allocator, options.status_workspace);
    if (needs_instruction_file) {
        onboarding_mod.incrementSeenCount(allocator, options.status_workspace);
    }
    try writer.writeAll("\n");
}

/// The muted line under the inline banner when the terminal was too small
/// for the full-screen view: what happened, and the size that brings the
/// full-screen view back. Short enough for a 50-column terminal.
fn writeSmallTerminalNote(writer: anytype, color: bool, min_cols: usize, min_rows: usize, cols: usize) !void {
    var text_buf: [96]u8 = undefined;
    const text = std.fmt.bufPrint(&text_buf, "inline view \xc2\xb7 full screen needs at least {d}x{d}", .{ min_cols, min_rows }) catch return;
    // Word-wrapped inside the terminal, two cells in like the banner's text.
    try repl_render_mod.writeWrappedRows(writer, text, cols, 2, if (color) ANSI_DIM else "");
    try writer.writeAll("\n");
}

test "the small-terminal note is one muted line with no log markers" {
    var out = std_io.StringBuilder.init(std.testing.allocator);
    defer out.deinit();
    try writeSmallTerminalNote(out.writer(), false, 60, 20, 80);
    try std.testing.expectEqualStrings("  inline view \xc2\xb7 full screen needs at least 60x20\n\n", out.items());
}

test "the small-terminal note wraps between words on a narrow terminal" {
    var out = std_io.StringBuilder.init(std.testing.allocator);
    defer out.deinit();
    try writeSmallTerminalNote(out.writer(), false, 40, 16, 30);
    try std.testing.expectEqualStrings("  inline view \xc2\xb7 full screen\n  needs at least 40x16\n\n", out.items());
}

/// Write the welcome header for the non-fullscreen / piped-output path.
/// repl-ux-10: previously a plain 4-line dump with none of the fullscreen
/// banner's card border, "Quick reference" section, or git-history `Try
/// "..."` tip; now ports that same structure so every real terminal
/// session (including one downgraded from fullscreen, e.g. a small
/// terminal) sees a consistent welcome surface.
///
/// r3-chrome-01: kept as an opt-in (`options.legacy_banner` / config
/// `ui_legacy_banner = true`) alternative to the condensed
/// `writeWelcomeHeader` above, which is now the 2.1.261-parity default.
fn writeWelcomeHeaderLegacy(allocator: std.mem.Allocator, writer: anytype, options: Options) !void {
    const color = shouldStyle(options);
    // Same shouldShowProjectOnboarding gate as the fullscreen banner: the
    // nudge graduates after 4 views or once onboarding is marked complete.
    const needs_instruction_file = options.status_workspace.len > 0 and
        onboarding_mod.shouldShowProjectOnboarding(allocator, options.status_workspace);
    if (needs_instruction_file) {
        onboarding_mod.incrementSeenCount(allocator, options.status_workspace);
    }

    var model_value_buf: [160]u8 = undefined;
    const model_value = std.fmt.bufPrint(&model_value_buf, "{s}/{s}", .{ options.status_provider, options.status_model }) catch options.status_model;

    try writer.writeAll("\n");
    if (color) {
        try writer.print("    {s}\xe2\x95\xad" ++ (comptime_str.repeat("\xe2\x94\x80", 66)) ++ "\xe2\x95\xae{s}\n", .{ repl_markdown_mod.brandAccentDimAnsi(options), ANSI_RESET });
        try writer.print("    {s}\xe2\x94\x82{s}  {s}{s} zcode{s} {s}v{s}{s}  {s}terminal workbench for agentic code{s}\n", .{
            repl_markdown_mod.brandAccentDimAnsi(options),
            ANSI_RESET,
            repl_markdown_mod.brandAccentBoldAnsi(options),
            figures.BLACK_DIAMOND,
            ANSI_RESET,
            ANSI_DIM,
            options.app_version,
            ANSI_RESET,
            ANSI_DIM,
            ANSI_RESET,
        });
    } else {
        try writer.print("    +" ++ (comptime_str.repeat("-", 66)) ++ "+\n", .{});
        try writer.print("    |  * zcode v{s}  terminal workbench for agentic code\n", .{options.app_version});
    }
    try writeWelcomeHeaderRow(writer, color, "workspace", options.status_workspace);
    try writeWelcomeHeaderRow(writer, color, "model", model_value);
    try writeWelcomeHeaderRow(writer, color, "safety", options.status_approval_mode);
    if (color) {
        try writer.print("    {s}\xe2\x95\xb0" ++ (comptime_str.repeat("\xe2\x94\x80", 66)) ++ "\xe2\x95\xaf{s}\n\n", .{ repl_markdown_mod.brandAccentDimAnsi(options), ANSI_RESET });
    } else {
        try writer.print("    +" ++ (comptime_str.repeat("-", 66)) ++ "+\n\n", .{});
    }

    if (color) {
        try writer.print("    {s}{s}{s} {s}Quick reference{s}\n", .{ repl_markdown_mod.brandAccentAnsi(options), figures.BLOCKQUOTE_BAR, ANSI_RESET, ANSI_BOLD, ANSI_RESET });
    } else {
        try writer.print("    {s} Quick reference\n", .{figures.BLOCKQUOTE_BAR});
    }
    try writeWelcomeHeaderCommand(writer, color, options, "type", "ask a task in plain English, then press Enter");
    try writeWelcomeHeaderCommand(writer, color, options, "@file", "attach a file as context");
    try writeWelcomeHeaderCommand(writer, color, options, "/", "browse commands; / + i for /init, / + h for help");
    try writeWelcomeHeaderCommand(writer, color, options, options.ui_leader_key, "command palette (h), pick model (m), sessions (s)");
    try writeWelcomeHeaderCommand(writer, color, options, "Esc Esc", "cancel turn  \xe2\x80\xa2  Ctrl+C x3 to exit");

    // Same git-history example tip as the fullscreen banner
    // (core/example_commands.zig). Best-effort: silently skipped when
    // unavailable (no git repo, no candidates, etc).
    if (options.status_workspace.len > 0) {
        const example_commands = @import("../core/example_commands.zig");
        if (example_commands.getExamplePrompt(allocator, options.status_workspace) catch null) |prompt| {
            defer allocator.free(prompt);
            var tip_buf: [512]u8 = undefined;
            const tip = std.fmt.bufPrint(&tip_buf, "Try \"{s}\"", .{prompt}) catch "";
            if (tip.len > 0) {
                if (color) {
                    try writer.print("      {s}" ++ figures.BULLET ++ "{s} {s}{s}{s}\n", .{ repl_markdown_mod.brandAccentAnsi(options), ANSI_RESET, ANSI_DIM, tip, ANSI_RESET });
                } else {
                    try writer.print("      " ++ figures.BULLET ++ " {s}\n", .{tip});
                }
            }
        }
    }
    try writer.writeAll("\n");

    if (needs_instruction_file) {
        if (color) {
            try writer.print(
                "  {s}" ++ figures.ARROW_HOOK ++ "{s} {s}run /init to create ZCODE.md for this workspace (/onboarding shows setup help){s}\n\n",
                .{ repl_markdown_mod.brandAccentAnsi(options), ANSI_RESET, ANSI_DIM, ANSI_RESET },
            );
        } else {
            try writer.print("  " ++ figures.ARROW_HOOK ++ " run /init to create ZCODE.md for this workspace (/onboarding shows setup help)\n\n", .{});
        }
    }

    if (color) {
        try writer.print("  {s}Enter submit  " ++ figures.BULLET_OPERATOR ++ "  Shift+Enter newline  " ++ figures.BULLET_OPERATOR ++ "  Ctrl+X H palette  " ++ figures.BULLET_OPERATOR ++ "  ? shortcuts{s}\n\n", .{ ANSI_DIM, ANSI_RESET });
    } else {
        try writer.print("  Enter submit | Shift+Enter newline | Ctrl+X H palette | ? shortcuts\n\n", .{});
    }
}

/// Install a SIGINT handler that ignores the signal, so Ctrl+C does not
/// kill the process. In fullscreen/raw mode, ISIG is disabled and Ctrl+C
/// sends byte 0x03 which the input loop handles. In non-fullscreen mode,
/// this prevents termination so the line-based reader can handle it.
fn installSigintIgnore() void {
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = struct {
            fn handler(_: std.posix.SIG) callconv(.c) void {}
        }.handler },
        .mask = undefined,
        .flags = 0,
    };
    @memset(std.mem.asBytes(&act.mask), 0);
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
}

/// Emit an OSC 9;4 indeterminate (busy) progress sequence at the start of a
/// turn on terminals that render it (ConEmu / Ghostty 1.2.0+ / iTerm2 3.6.6+).
/// zcode does not track a turn percentage, so the honest state is
/// indeterminate. No-op (and no escape bytes) when unsupported or piped, so
/// non-capable terminals never see stray OSC noise. Failures to write are
/// swallowed -- a cosmetic taskbar bar must never break the turn.
fn emitTurnProgressStart(writer: anytype) void {
    if (!terminal_caps_mod.isProgressReportingAvailable()) return;
    var buf: [32]u8 = undefined;
    const seq = progress_osc_mod.indeterminate(&buf);
    if (seq.len > 0) writer.writeAll(seq) catch {};
}

/// Clear the OSC 9;4 progress bar at the end of a turn (success or error) so a
/// crashed or finished turn never leaves a stuck taskbar indicator. Same gating
/// and best-effort write semantics as `emitTurnProgressStart`.
fn emitTurnProgressClear(writer: anytype) void {
    if (!terminal_caps_mod.isProgressReportingAvailable()) return;
    var buf: [32]u8 = undefined;
    const seq = progress_osc_mod.clear(&buf);
    if (seq.len > 0) writer.writeAll(seq) catch {};
}

/// First-run trust gate (ui-dialogs-01). When `cwd` is not already trusted,
/// enumerate the dangerous capabilities it would activate and prompt the user.
/// Returns `true` when the user DECLINED (the caller should exit the REPL) and
/// `false` when the workspace is already trusted, the user accepted, or there
/// was nothing to show. On accept, trust is persisted via `trust.allow` so a
/// trusted repo never re-prompts.
// repl-ux-08: reference-style trust-gate copy (cc_strings.txt: the
// "Accessing workspace:" title, the opening safety-check sentences, the
// closing caveat, and the "Yes, I trust this folder" affirmative option) --
// factored into named constants and a pure body-line composer so the copy is
// unit-testable without driving the interactive overlay loop.
// Provenance: the intro and closing sentences were originally that
// reference copy, and this comment quoted it in full until 2026-12-24 (see
// Git history). On 2026-12-24 both were replaced with original zcode text
// written from a functional description (see PROVENANCE.md). The short title
// and the two choice labels are kept as they were.
const TRUST_GATE_TITLE: []const u8 = "Accessing workspace:";
const TRUST_GATE_INTRO: []const u8 =
    "Before zcode works here, confirm that you trust this folder: your own " ++
    "code, a well-known open source project, or your team's work. If you are " ++
    "not sure, look through what it contains first.";
const TRUST_GATE_CLOSING: []const u8 = "Everything listed above takes effect with no further prompt. Continue only if you trust it.";
const TRUST_GATE_CHOICES = [_][]const u8{ "No, exit", "Yes, I trust this folder" };

/// Assemble the trust-gate body: the safety-check intro, a blank line, the
/// per-capability bullet lines (or a fallback line when there are none),
/// a blank line, then the closing "applies without asking" caveat.
fn buildTrustGateBodyLines(list: *std.array_list.Managed([]const u8), capability_lines: []const []const u8) void {
    list.append(TRUST_GATE_INTRO) catch {};
    list.append("") catch {};
    if (capability_lines.len == 0) {
        list.append("No project MCP servers, hooks, or command helpers detected.") catch {};
    } else {
        for (capability_lines) |l| list.append(l) catch {};
    }
    list.append("") catch {};
    list.append(TRUST_GATE_CLOSING) catch {};
}

fn runTrustGate(allocator: std.mem.Allocator, handler: Handler, cwd: []const u8, bottom_margin_rows: usize) !bool {
    // Fast path: a workspace already in the user trust store never re-prompts
    // (the `checkHasTrustDialogAccepted` equivalent).
    var trust_status = trust_mod.status(allocator, cwd) catch return false;
    defer trust_status.deinit(allocator);
    if (trust_status.trusted) return false;

    // Env-var detection is exercised in trust_capabilities tests; the live REPL
    // does not thread the loaded config's settings_env into run(), so the gate
    // enumerates the file-derived capabilities (project MCP servers, hooks,
    // command-helper keys) read directly from the workspace.
    const empty_env = [_]trust_capabilities_mod.EnvVar{};
    var caps = trust_capabilities_mod.detect(allocator, cwd, &empty_env) catch return false;
    defer caps.deinit();

    const body_lines = caps.formatBodyLines(allocator) catch return false;
    defer {
        for (body_lines) |l| allocator.free(l);
        allocator.free(body_lines);
    }

    // Build the borrowed const view the overlay expects.
    var body_view = std.array_list.Managed([]const u8).init(allocator);
    defer body_view.deinit();
    buildTrustGateBodyLines(&body_view, body_lines);

    const selected = repl_overlay_mod.runTrustGateOverlayLoop(
        TRUST_GATE_TITLE,
        body_view.items,
        &TRUST_GATE_CHOICES,
        bottom_margin_rows,
    ) catch return true; // a read error on the gate declines (safe default).

    if (selected == 1) {
        // Accepted: persist trust so future launches skip the gate.
        const msg = trust_mod.allow(allocator, cwd, null) catch return false;
        allocator.free(msg);
        // The runtime owns the audit log; `zcode trust allow` records the same
        // event for the same decision taken on the command line.
        if (handler.command) |command| {
            if (command(handler.ctx, allocator, "__trust_accepted") catch null) |reply| allocator.free(reply);
        }
        return false;
    }
    // Declined ("No, exit" or Esc): tell the caller to exit.
    return true;
}

/// Pure decision for the BypassPermissionsMode warning gate (ui-dialogs-02).
/// Returns true only when the session is in bypass mode AND the user has not
/// already accepted the danger warning (the persisted skip flag is false).
/// Mirrors the reference gate condition:
///   (permissionMode === 'bypassPermissions' || allowDangerouslySkipPermissions)
///   && !hasSkipDangerousModePermissionPrompt()
/// where `bypass_active` collapses both the bypass mode and the
/// dangerously-skip flag into a single "no approvals will be requested" signal.
pub fn shouldShowBypassGate(bypass_active: bool, skip_flag: bool) bool {
    return bypass_active and !skip_flag;
}

/// BypassPermissionsMode warning gate (ui-dialogs-02). When the session is in
/// bypass mode and the user has not previously accepted, render a red warning
/// explaining no approvals will be requested. Returns `true` when the user
/// DECLINED (the caller should exit the REPL) and `false` when the gate should
/// not show, the user accepted, or a read error occurred. On accept, persists
/// `skip_dangerous_mode_permission_prompt = true` so it never re-shows.
///
/// Provenance: the warning title and body followed the reference's bypass
/// warning copy closely. Replaced on 2026-12-24 with original zcode text
/// written from a functional description (no approvals in this mode; use it
/// only in an isolated sandbox without internet or sensitive data); see
/// PROVENANCE.md. The docs line and choice labels are unchanged.
fn runBypassGate(allocator: std.mem.Allocator, bottom_margin_rows: usize) !bool {
    const body_lines = [_][]const u8{
        "In this mode zcode runs every command, risky ones included, without",
        "asking you first. Use it only inside a throwaway container or VM",
        "that has no internet access and holds no sensitive data, such as",
        "production credentials.",
        "",
        "Docs: https://code.claude.com/docs/en/security",
    };

    const choices = [_][]const u8{ "No, exit", "Yes, I accept" };
    const selected = repl_overlay_mod.runTrustGateOverlayLoop(
        "WARNING: permission checks are off for this zcode session",
        &body_lines,
        &choices,
        bottom_margin_rows,
    ) catch return true; // a read error on the gate declines (safe default).

    if (selected == 1) {
        // Accepted: persist the skip flag so future launches never re-show.
        config_parse.persistUserConfigField(allocator, "skip_dangerous_mode_permission_prompt", "true") catch |err| {
            // Persistence failure must not block the session; log and proceed.
            std.log.warn("zcode: failed to persist skip_dangerous_mode_permission_prompt: {s}", .{@errorName(err)});
        };
        return false;
    }
    // Declined ("No, exit" or Esc): tell the caller to exit.
    return true;
}

pub fn run(allocator: std.mem.Allocator, _: anytype, writer: anytype, handler: Handler, options_in: Options) !void {
    repl_render_mod.mouse_capture = options_in.mouse_capture;
    var options = options_in;
    repl_panel.setActiveStyle(.fromOptions(options));
    var runtime_keybindings = keybindings_mod.loadRuntimeKeybindings(allocator);
    defer runtime_keybindings.deinit(allocator);
    try keybindings_mod.installLeaderKeyDefaults(allocator, &runtime_keybindings, options.ui_leader_key);
    options.keybindings = &runtime_keybindings;
    const original_status_approval_mode = options.status_approval_mode;

    // Bump the persisted startup counter once per interactive REPL session
    // (styles-onboarding-06 / Task 14.16). This runs only here, in the
    // interactive `run()` entry, so one-shot subcommands (`zcode version`,
    // a single piped prompt) never reach it and do not advance the counter.
    // It must run early, before tips/onboarding/release-notes are evaluated,
    // since those gate on `num_startups`. Best-effort: a failed state write
    // returns 1 and must never block boot.
    _ = runtime_state_mod.incrementStartups(allocator);

    // Clear the KAIROS presence heartbeat on exit so a background KAIROS process
    // can resume cron ownership promptly instead of waiting out the staleness
    // window. Best-effort. See ADR 0009.
    defer kairos_lock.clearPresence(allocator, options_in.status_workspace);

    // Declining the trust gate used to return silently. Everything the gate
    // drew lives on the alternate screen, so tearing that screen down took the
    // explanation with it and the user landed back at their shell prompt with
    // no output at all -- indistinguishable from "zcode did not start". Say
    // what happened, on the normal screen, and name the way forward.
    //
    // This defer is declared BEFORE the terminal-cleanup defer below so that
    // LIFO ordering runs it AFTER the alternate screen is gone; printing any
    // earlier just writes into a buffer that is about to be discarded.
    var trust_declined = false;
    defer if (trust_declined) {
        const msg = "zcode: exited without starting -- this folder is not trusted.\n" ++
            "  Run zcode again and choose \"Yes, I trust this folder\" to trust it for future sessions,\n" ++
            "  or trust it up front with: zcode trust allow .\n";
        _ = std.c.write(std.Io.File.stderr().handle, msg.ptr, msg.len);
    };

    // Force-stop the sleep guard on REPL exit (background-svc-07 cleanup
    // hook). The caffeinate `-w <pid>` tie already kills the child when
    // zcode dies, but this also joins the restart thread cleanly on a
    // normal return so it does not outlive the session.
    defer @import("../core/prevent_sleep.zig").forceStopPreventSleep();

    // Small-terminal check: fullscreen + overlays need at least
    // ~40x16 to render without corruption. Below that we silently
    // downgrade to the inline / non-fullscreen UI so the user gets
    // a readable session instead of ANSI noise. The user is told in
    // one muted line under the banner (`writeSmallTerminalNote`); the
    // log line, with the measured size, is for --verbose only -- a
    // timestamp and a logger name are not UI copy.
    // The brand frame (banner, transcript, composer with both rules, status
    // line) lays out down to 40x16; a 50-column split pane keeps it.
    const MIN_COLS: usize = 40;
    const MIN_ROWS: usize = 16;
    const cols_now = terminalCols();
    const rows_now = terminalRows();
    var small_terminal = false;
    if ((cols_now > 0 and cols_now < MIN_COLS) or (rows_now > 0 and rows_now < MIN_ROWS)) {
        std.log.info("zcode: terminal is {d}x{d}; fullscreen UI needs at least {d}x{d}. Falling back to inline mode.", .{ cols_now, rows_now, MIN_COLS, MIN_ROWS });
        small_terminal = true;
        options.enable_fullscreen = false;
        options.enable_alt_screen = false;
        options.enable_synchronized_output = false;
    }

    const use_fullscreen = options.enable_fullscreen and canUseFullScreenUi();
    var fullscreen_active = false;
    var raw_mode = TerminalRawMode{};

    // Ignore SIGINT so Ctrl+C doesn't kill the process.
    // In raw mode, ISIG is disabled so Ctrl+C sends byte 0x03 which we handle.
    // In non-raw mode, this handler prevents SIGINT from terminating the process.
    installSigintIgnore();

    var transcript = UiTranscript.init(allocator, options.transcript_max_lines);
    defer transcript.deinit(allocator);

    // The welcome banner gets cleared the first time the user submits
    // input so the conversation isn't squeezed under the cheat-sheet.
    var welcome_active = false;

    // A resize repaints whatever is on screen (the frame, an open dialog or
    // menu, the turn) at the new size; see `repl_input.waitByteOrResize`.
    if (use_fullscreen) repl_input_mod.installResizeHandler();

    if (use_fullscreen) {
        if (options.enable_alt_screen) {
            // Flip the flag BEFORE attempting enterAltScreen so a partial
            // write failure (e.g. SIGPIPE mid-sequence on a redirected
            // stdout) still triggers leaveAltScreen in the defer below.
            // Previously a short write left the terminal in a mixed state
            // with bracketed paste / mouse tracking / alt buffer partially
            // on, and the outer cleanup never ran.
            fullscreen_active = true;
            enterAltScreen(writer) catch {};
        }
        raw_mode.enable();
        try appendWelcomeBanner(allocator, &transcript, options);
        appendReleaseNotesOnStartup(allocator, &transcript, options);
        if (options.resumed) replayConversation(allocator, &transcript, &options, handler);
        welcome_active = true;
        try renderFullScreen(writer, &transcript, true, "", 0, "", .execution, options);
    } else {
        try writeWelcomeHeader(allocator, writer, options);
        if (small_terminal) try writeSmallTerminalNote(writer, shouldStyle(options), MIN_COLS, MIN_ROWS, cols_now);
        writeReleaseNotesOnStartup(allocator, writer, options);
        if (options.resumed) {
            var held = UiTranscript.init(allocator, options.transcript_max_lines);
            defer held.deinit(allocator);
            replayConversation(allocator, &held, &options, handler);
            try writeInlineTranscriptBlock(writer, &held, 0, options);
        }
    }
    defer {
        raw_mode.disable();
        if (fullscreen_active) {
            leaveAltScreen(writer) catch {};
        }
    }

    // First-run trust gate (ui-dialogs-01). On the first interactive session in
    // an untrusted workspace, enumerate the dangerous capabilities the workspace
    // would activate (project MCP servers, hooks, command-helper keys) and ask
    // the user to accept trust before any tool can run. Interactive-only:
    // `use_fullscreen` already requires a TTY on both stdin and stdout, so this
    // never fires under `-p` / piped / CI mode (which never reaches the
    // reference's showSetupScreens). The decision is persisted via
    // `trust.allow`, so a trusted repo never re-prompts. Mirrors the trust-first
    // gate ordering in interactiveHelpers.tsx:131-144.
    if (use_fullscreen and options.status_workspace.len > 0) {
        if (try runTrustGate(allocator, handler, options.status_workspace, options.bottom_margin_rows)) {
            // Declined: exit the REPL cleanly. The terminal-cleanup defers above
            // restore the screen; returning here matches the reference's
            // gracefulShutdown on decline (no tool ever runs). The flag makes
            // the exit explain itself once the alternate screen is torn down.
            trust_declined = true;
            return;
        }
    }

    // BypassPermissionsMode warning gate (ui-dialogs-02). After trust is
    // established (reference gate ordering: trust first, then bypass), if the
    // session is in bypass mode (either an explicit bypassPermissions approval
    // mode or the --yolo dangerously-skip flag) and the user has not already
    // accepted the warning, render the red danger gate. Interactive-only:
    // `use_fullscreen` requires a TTY, so this never fires under -p / piped /
    // CI mode. The skip flag is persisted on accept so it never re-shows.
    // Mirrors interactiveHelpers.tsx:218-223.
    if (use_fullscreen) {
        const bypass_active =
            permission_decision.modeFromString(original_status_approval_mode) == .bypassPermissions or
            options.yolo_mode;
        if (shouldShowBypassGate(bypass_active, options.skip_dangerous_mode_permission_prompt)) {
            if (try runBypassGate(allocator, options.bottom_margin_rows)) {
                // Declined: exit the REPL cleanly, mirroring the trust gate's
                // decline path (no tool ever runs).
                return;
            }
        }
    }

    var line_buf = std_io.StringBuilder.init(allocator);
    defer line_buf.deinit();
    var input_buf = std_io.StringBuilder.init(allocator);
    defer input_buf.deinit();
    var prompt_history = PromptHistoryState.init(allocator);
    defer prompt_history.deinit(allocator);
    // Input history outlives a session: "Running /clear starts a new session:
    // recall then lists the new session's prompts first, with earlier
    // sessions' prompts after them."
    prompt_history.seedFromWorkspace(allocator, options.status_workspace);
    var prompt_undo = PromptUndoState.init(allocator);
    defer prompt_undo.deinit(allocator);
    var kill_ring: KillRing = .{};
    defer kill_ring.deinit(allocator);
    // Which transcript lines the last Ctrl+O expansion appended, so a second
    // press -- or the next turn -- can take exactly those back.
    var expanded_detail: repl_spinner_mod.LineSpan = .none;
    var vim_state = VimState.init(allocator);
    defer vim_state.deinit();
    var stashed_prompt: ?StashedPrompt = null;
    defer if (stashed_prompt) |*stash| stash.deinit(allocator);
    // Cursor position within input_buf (byte offset, 0..items.len).
    // Insert/delete operations happen at this position.
    var input_cursor: usize = 0;
    var input_hint_buf: [320]u8 = undefined;
    var input_hint_len: usize = 0;
    var slash_suggestion_selection: usize = 0;
    var slash_suggestion_selection_touched = false;
    var reference_suggestion_selection: usize = 0;
    var reference_suggestion_selection_touched = false;
    var starter_suggestion_selection: usize = 0;
    // Esc closes an open slash or @ menu: the draft it was closed on is
    // remembered (as a hash) and the menu stays shut until the draft changes.
    var suggestion_menu_dismissed: ?u64 = null;
    var status_model_buf: [160]u8 = undefined;
    var status_provider_buf: [64]u8 = undefined;
    var runtime_hint_buf: [320]u8 = undefined;
    var runtime_hint_len: usize = 0;
    setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
    vim_state.setEnabled(options.vim_mode_enabled);
    if (options.vim_mode_enabled) {
        try vim_state.beginInsertSession(input_buf.items(), input_cursor);
    }
    var scroll_offset: usize = 0;
    var mode: SessionMode = .execution;
    // Everything that starts the user's editor (ctrl+g, quick open, the
    // transcript viewer's `v`, /keybindings) hands it the terminal through
    // repl_external_editor, which steps this session aside and back the way
    // ctrl+z's suspend does and then has the whole frame repainted here.
    var editor_frame: EditorFrame(@TypeOf(writer)) = .{
        .writer = writer,
        .transcript = &transcript,
        .input_buf = &input_buf,
        .input_hint_buf = &input_hint_buf,
        .input_hint_len = &input_hint_len,
        .runtime_hint_buf = &runtime_hint_buf,
        .runtime_hint_len = &runtime_hint_len,
        .scroll_offset = &scroll_offset,
        .mode = &mode,
        .options = &options,
    };
    repl_external_editor_mod.attach(.{
        .raw_mode = &raw_mode,
        .fullscreen_active = &fullscreen_active,
        .frame = if (use_fullscreen) editor_frame.frame() else null,
    });
    defer repl_external_editor_mod.detach();
    // P3 (PRD #534): live permission mode for Shift+Tab cycling inside the
    // approval overlay. Seeded from the config's approval_mode only when it
    // names a mode the permission engine actually resolves; legacy
    // tiered-auto/manual/strict sessions keep the overlay inactive so their
    // behavior is byte-for-byte unchanged.
    //
    // `isDecidableModeName`, not `isReferenceModeName`: the baseline `default`
    // is the first stop of the documented cycle -- "Cycle through `default`
    // (labeled Manual in the mode indicator), `acceptEdits`, and `plan`, then
    // `bypassPermissions` and `auto` where available"
    // (code.claude.com/docs/en/interactive-mode, Shift+Tab) -- but it is
    // deliberately NOT a "reference mode name" (that predicate answers "did
    // the caller name a reference mode *explicitly*?", which
    // `resolveInitialPermissionMode` and `applyHeadlessManualDefault` both
    // depend on excluding `default` from). Dispatching on the narrower
    // predicate left `--permission-mode default` -- and, now that it is the
    // built-in default, every flagless session -- in the `else` arm below,
    // where Shift+Tab opened zcode's own planning session mode instead of
    // cycling to acceptEdits.
    var permission_mode: permission_decision.Mode = permission_decision.modeFromString(original_status_approval_mode);
    const permission_mode_active: bool = permissionModeCycleActive(original_status_approval_mode);
    var latest_plan_path: ?[]u8 = null;
    defer if (latest_plan_path) |path| allocator.free(path);
    var queued_prompt: ?[]u8 = null;
    defer if (queued_prompt) |p| allocator.free(p);
    if (options.initial_prompt) |ip| {
        queued_prompt = try allocator.dupe(u8, ip);
    }
    const example_commands = @import("../core/example_commands.zig");
    const cached_example_placeholder: ?[]u8 = if (options.status_workspace.len > 0)
        (example_commands.getExamplePrompt(allocator, options.status_workspace) catch null)
    else
        null;
    defer if (cached_example_placeholder) |prompt| allocator.free(prompt);
    const cached_history_suggestion: ?[]u8 = blk: {
        if (cached_example_placeholder != null or options.status_workspace.len == 0) break :blk null;
        const empty_prompts = [_][]const u8{};
        const items = repl_history_mod.buildSearchItems(allocator, options.status_workspace, empty_prompts[0..], 1) catch break :blk null;
        defer repl_history_mod.freeSearchItems(allocator, items);
        if (items.len == 0) break :blk null;
        const trimmed = std.mem.trim(u8, items[0].prompt, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] == '/') break :blk null;
        break :blk allocator.dupe(u8, trimmed[0..@min(trimmed.len, 160)]) catch null;
    };
    defer if (cached_history_suggestion) |prompt| allocator.free(prompt);
    var file_suggestion_data: ?repl_quick_open_mod.Data = null;
    defer if (file_suggestion_data) |*data| data.deinit();
    var file_suggestion_data_loaded = false;
    var dynamic_command_suggestions = DynamicCommandSuggestionCache.init(allocator);
    defer dynamic_command_suggestions.deinit(allocator);
    // False means "this cache does not describe the slash query currently in
    // the input box". See the gather site below for why it cannot be left to
    // the footer tick.
    var dynamic_command_suggestions_loaded = false;
    var dynamic_reference_suggestions = DynamicCommandSuggestionCache.init(allocator);
    defer dynamic_reference_suggestions.deinit(allocator);
    var prompt_attachments = repl_attachments_mod.Store.init(allocator);
    defer prompt_attachments.deinit(allocator);
    var queued_prompt_backlog = OwnedStringQueue.init(allocator);
    defer queued_prompt_backlog.deinit(allocator);
    var task_strip_notifications = TaskNotificationStripState{};
    var prompt_notifications = UiNotificationQueue{};
    var submitted_prompt_count: usize = 0;
    syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
    var queued_prompt_restore_to_editor = false;
    var queued_prompt_restored_draft = false;
    var plan_approved_pending: bool = false;
    var interrupt_count: u8 = 0;
    var last_interrupt_ts: i64 = 0;
    // Ctrl+D's confirmation state, kept apart from Ctrl+C's `interrupt_count`:
    // the two keys have different documented rules (one press to confirm and
    // exit vs. three presses to exit), so one counter cannot serve both.
    // Milliseconds, because the documented window is 800ms and
    // `clock.nowSeconds()` cannot see it.
    var eof_pending_since_ms: ?i64 = null;
    var last_kill_background_tasks_ts: i64 = 0;
    // Start cursor at current file size so we only show notifications from this session
    var task_notification_cursor: usize = blk: {
        const task_notifications_path = try tool_helpers.workspacePathAlloc(allocator, ".", tool_helpers.TASK_NOTIFICATIONS_SUBPATH);
        defer allocator.free(task_notifications_path);
        const f = std.Io.Dir.cwd().openFile(rt.io, task_notifications_path, .{}) catch break :blk 0;
        defer f.close(rt.io);
        const stat = f.stat(rt.io) catch break :blk 0;
        break :blk @intCast(stat.size);
    };
    var footer_tasks_state_buf: [32]u8 = undefined;
    var footer_teams_state_buf: [48]u8 = undefined;
    var footer_bridge_state_buf: [48]u8 = undefined;
    var footer_agent_state_buf: [48]u8 = undefined;
    var footer_tmux_state_buf: [48]u8 = undefined;
    var footer_worktree_state_buf: [48]u8 = undefined;
    var footer_state_refresh_at_ms: i64 = 0;
    // config-layout-16: a `statusLine` object anywhere in the settings.json
    // cascade (read once at session start -- it does not change mid-session
    // without a restart, matching how the rest of `options` is seeded from
    // `cfg`). By the time `run()` reaches here the workspace-trust gate
    // above has already accepted or exited on any project-scope settings
    // source, so running the configured command needs no further trust
    // check of its own (the same assumption other workspace-provided
    // executable content, like hooks, already relies on post-trust-gate).
    var status_line_cfg: ?status_line_mod.StatusLineConfig = status_line_mod.readConfig(allocator, options.status_workspace) catch null;
    defer if (status_line_cfg) |*c| c.deinit(allocator);
    var status_line_paths: ?paths_mod.PathSet = if (status_line_cfg != null) (paths_mod.resolve(allocator) catch null) else null;
    defer if (status_line_paths) |*p| p.deinit(allocator);
    var status_line_text_owned: ?[]u8 = null;
    defer if (status_line_text_owned) |b| allocator.free(b);
    var status_line_next_refresh_ms: i64 = 0;
    // The command runs on a thread of its own, so no key waits for it.
    var status_line_job = repl_status_job_mod.StatusLineJob.init(allocator);
    defer status_line_job.deinit();
    // repl-ux-05: once-per-session budget for the "Press up to edit queued
    // messages" placeholder hint, ticked at most once per second (piggy-
    // backing the existing footer-state refresh cadence below) and only
    // while the hint is actually the one being shown.
    var queued_up_hint_ticks: usize = 0;
    // repl-ux-missed-129 / sessions-storage-11: idle-composer double-Escape
    // state. Mirrors the 3-second reset window the spinner's own mid-turn
    // escape-press counter already uses (repl_spinner.zig), kept as a
    // separate counter since these two gate different actions (clear the
    // draft vs. cancel an in-flight turn) and this one only fires when the
    // prompt is idle and empty of any overlay/selection.
    var idle_escape_press_count: usize = 0;
    var idle_last_escape_ms: i64 = 0;
    var prompt_surface_selection: ?usize = null;
    var prompt_frame_current = false;
    // A mouse drag changed the selection and no frame has shown it yet.
    var selection_dirty = false;
    // The terminal size the composer's frame was last painted for.
    var frame_resize_generation = repl_input_mod.resizeGeneration();
    // A panel opened from the prompt repaints this frame under itself when
    // the terminal is resized while it is open.
    var idle_frame = IdleFrame{ .transcript = &transcript, .scroll_offset = &scroll_offset, .options = &options, .mode = &mode };
    if (use_fullscreen) _ = repl_panel.setFrameRepaint(.{ .ctx = @ptrCast(&idle_frame), .repaint = IdleFrame.repaint });
    defer _ = repl_panel.setFrameRepaint(null);

    while (true) {
        ingestTaskNotifications(
            allocator,
            &transcript,
            use_fullscreen,
            writer,
            &scroll_offset,
            mode,
            options,
            &task_notification_cursor,
            &task_strip_notifications,
        ) catch {};

        // Refresh the KAIROS presence heartbeat so a background KAIROS process
        // for this project stays dormant (and yields cron ownership) while this
        // interactive REPL is alive. See ADR 0009.
        kairos_lock.heartbeat(allocator, options.status_workspace);

        // Poll cron scheduler: if a recurring/one-shot job is due, inject its
        // prompt as if the user typed it. Project-scoped so the REPL only fires
        // this repo's tasks (plus untagged globals).
        if (queued_prompt == null) {
            const tool_dispatch = @import("../tools/tool_dispatch.zig");
            if (tool_dispatch.pollCronDueForCwd(allocator, options.status_workspace)) |cron_prompt| {
                queued_prompt = allocator.dupe(u8, cron_prompt) catch null;
            }
        }
        if (queued_prompt == null and !queued_prompt_restored_draft) {
            if (queued_prompt_backlog.popFirstOwned()) |pending| {
                queued_prompt = pending;
                // Auto-submit: same reasoning as the post-turn drain
                // above. The user enqueued this with an explicit
                // Enter press; the queue exists so they don't have
                // to wait. Forcing a second Enter per item turned
                // the queue into a per-message gate.
                queued_prompt_restore_to_editor = false;
            }
        }

        var owned_line: ?[]u8 = null;
        defer if (owned_line) |line| allocator.free(line);
        var transformed_from_command = false;

        if (queued_prompt) |queued| {
            if (use_fullscreen and queued_prompt_restore_to_editor and !plan_approved_pending) {
                try replaceInputFromPromptText(allocator, &input_buf, &input_cursor, &prompt_attachments, queued);
                allocator.free(queued);
                queued_prompt = null;
                queued_prompt_restore_to_editor = false;
                queued_prompt_restored_draft = true;
                setHint(&input_hint_buf, &input_hint_len, "queued prompt restored to editor");
                pushPromptNotice(&prompt_notifications, "Queue restored", "restored queued prompt into the composer", "queue", .accent);
                syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
            } else {
                owned_line = queued;
                queued_prompt = null;
                queued_prompt_restore_to_editor = false;
                transformed_from_command = true;
                if (plan_approved_pending) {
                    _ = handler.command.?(handler.ctx, allocator, "__plan_approve_on") catch null;
                }
                // Inline, nothing has shown this message yet; the fullscreen
                // transcript adds it below, with the same yolo shorthand.
                if (!use_fullscreen) {
                    const yolo_plan = options.yolo_mode and std.mem.startsWith(u8, queued, "Execute the approved implementation plan now.");
                    try writeInlineQueuedPrompt(writer, if (yolo_plan) "[yolo] auto-approved plan -> executing" else queued, options);
                }
            }
        } else if (use_fullscreen) {
            while (true) {
                // What the status line command printed, once it is done.
                if (status_line_job.collect()) |done| {
                    if (status_line_text_owned) |old| allocator.free(old);
                    status_line_text_owned = done.output;
                    options.status_line_text = status_line_text_owned orelse "";
                }
                // repl-ux-01: keep the footer's persistent permission-mode
                // chip in sync with the live cycle var every render tick
                // (Shift+Tab in the idle composer, or inside the approval
                // overlay via the shared pointer, can change it between ticks).
                options.live_permission_mode = permission_mode;
                // The status line names the model the next request goes to,
                // which /model, /fast and the model picker can change.
                refreshStatusModel(allocator, handler, &options, &status_model_buf, &status_provider_buf);
                var merged_hint_buf: [320]u8 = undefined;
                var default_input_hint_buf: [128]u8 = undefined;
                const live_input_hint = if (input_hint_len > 0)
                    input_hint_buf[0..input_hint_len]
                else
                    defaultInputHint(&default_input_hint_buf, input_buf.items(), options);
                const merged_hint = composeStatusHint(
                    &merged_hint_buf,
                    runtime_hint_buf[0..runtime_hint_len],
                    live_input_hint,
                );
                normalizeAttachmentCursor(input_buf.items(), &input_cursor);
                if (extractReferenceToken(input_buf.items(), input_cursor) != null and !file_suggestion_data_loaded and options.status_workspace.len > 0) {
                    file_suggestion_data_loaded = true;
                    file_suggestion_data = repl_quick_open_mod.buildData(allocator, options.status_workspace, 8000) catch null;
                }

                const menu_dismissed = suggestionMenuStillDismissed(&suggestion_menu_dismissed, input_buf.items());
                const reference_suggestions = if (menu_dismissed) ReferenceSuggestions{} else collectReferenceSuggestions(
                    if (file_suggestion_data) |data| data.items else &.{},
                    &dynamic_reference_suggestions,
                    input_buf.items(),
                    input_cursor,
                );
                const reference_suggestion_count = syncReferenceSuggestionSelection(
                    &reference_suggestions,
                    &reference_suggestion_selection,
                    &reference_suggestion_selection_touched,
                );
                const starter_suggestions = collectStarterSuggestions(
                    cached_example_placeholder,
                    cached_history_suggestion,
                    input_buf.items(),
                    submitted_prompt_count,
                    &starter_suggestion_selection,
                );
                const now_ms = clock.nowMillis();
                if (now_ms >= footer_state_refresh_at_ms) {
                    footer_state_refresh_at_ms = now_ms + 1000;
                    // repl-ux-05: tick the "Press up to edit queued messages"
                    // hint budget once per second, only while it is the hint
                    // actually being shown (queue non-empty, input empty) --
                    // matches the reference's budgeted-then-fades behavior
                    // without redrawing-the-frame-is-a-tick semantics, which
                    // would exhaust the budget in well under a second.
                    if (queued_prompt_backlog.count() > 0 and input_buf.items().len == 0) {
                        queued_up_hint_ticks += 1;
                    }
                    if (status_line_cfg) |cfg| {
                        if (status_line_paths) |paths_set| {
                            if (now_ms >= status_line_next_refresh_ms and !status_line_job.running()) {
                                const refresh_s: i64 = if (cfg.refresh_interval_s) |r| @max(r, 1) else 1;
                                status_line_next_refresh_ms = now_ms + refresh_s * 1000;
                                _ = status_line_job.start(
                                    cfg,
                                    options.status_workspace,
                                    paths_set.zcode_home,
                                    .{
                                        .cwd = options.status_workspace,
                                        .current_dir = options.status_workspace,
                                        .project_dir = options.status_workspace,
                                        .model_id = options.status_model,
                                        .model_display_name = options.status_model,
                                        .version = options.app_version,
                                    },
                                    2000,
                                );
                            }
                        }
                    }
                    options.footer_tasks_state = fetchCompactFooterState(allocator, handler, "__tasks_footer_state", footer_tasks_state_buf[0..]);
                    options.footer_teams_state = fetchCompactFooterState(allocator, handler, "__teams_footer_state", footer_teams_state_buf[0..]);
                    options.footer_bridge_state = fetchCompactFooterState(allocator, handler, "__bridge_footer_state", footer_bridge_state_buf[0..]);
                    options.footer_agent_state = fetchCompactFooterState(allocator, handler, "__agent_footer_state", footer_agent_state_buf[0..]);
                    options.footer_tmux_state = fetchCompactFooterState(allocator, handler, "__tmux_footer_state", footer_tmux_state_buf[0..]);
                    options.footer_worktree_state = fetchCompactFooterState(allocator, handler, "__worktree_footer_state", footer_worktree_state_buf[0..]);
                    // The tick only INVALIDATES the command cache; the gather
                    // itself happens below, as soon as a slash query is being
                    // typed. Re-gathering here is what made the custom-command
                    // list up to a second stale -- and, worse, arbitrarily
                    // stale, because this tick only runs when the input loop
                    // iterates and the loop blocks until a key arrives.
                    dynamic_command_suggestions_loaded = false;
                    if (extractReferenceToken(input_buf.items(), input_cursor) != null) {
                        dynamic_reference_suggestions.clear(allocator);
                        dynamic_reference_suggestions.appendFromCommand(allocator, handler, "__prompt_reference_suggestions");
                    }
                }
                // Gather the workspace's own commands, agents, skills and MCP
                // tools the moment a slash query is active, not on the footer
                // refresh tick. The gathered lists do not depend on the query
                // text -- `collectCommandSuggestions` does the filtering -- so
                // one gather per slash query is enough, and the tick above
                // only drops the cache so a command file added mid-session
                // still turns up.
                //
                // Doing it on the tick instead was load-bearing for the wrong
                // reason: this loop iterates only when a key arrives (the
                // input read blocks), so a once-a-second tick can be skipped
                // for as long as the user pauses. Every key was then resolved
                // against the suggestion state computed BEFORE that pause --
                // `prompt_context` included -- so a settle before Tab made no
                // difference at all and Tab saw an empty suggestion list for a
                // command that was plainly on screen.
                const slash_query_active = repl_input_mod.slashAutocompleteQuery(input_buf.items()) != null;
                if (!slash_query_active) {
                    dynamic_command_suggestions_loaded = false;
                } else if (!dynamic_command_suggestions_loaded) {
                    dynamic_command_suggestions_loaded = true;
                    dynamic_command_suggestions.clear(allocator);
                    dynamic_command_suggestions.appendFromCommand(allocator, handler, "__prompt_suggestion_agents");
                    dynamic_command_suggestions.appendFromCommand(allocator, handler, "__prompt_suggestion_teams");
                    dynamic_command_suggestions.appendFromCommand(allocator, handler, "__prompt_suggestion_commands");
                    dynamic_command_suggestions.appendFromCommand(allocator, handler, "__prompt_suggestion_skills");
                    dynamic_command_suggestions.appendFromCommand(allocator, handler, "__prompt_suggestion_mcp");
                    dynamic_command_suggestions.appendFromCommand(allocator, handler, "__prompt_suggestion_shell_bins");
                }
                const command_suggestions = if (menu_dismissed) CommandSuggestionSet{} else collectCommandSuggestions(input_buf.items(), &dynamic_command_suggestions);
                const slash_suggestion_count = syncCommandSuggestionSelection(
                    &command_suggestions,
                    &slash_suggestion_selection,
                    &slash_suggestion_selection_touched,
                );
                var queue_snapshot = QueuePreviewSnapshot{};
                snapshotQueuedPromptBacklog(&queued_prompt_backlog, &queue_snapshot);
                var prompt_strip = PromptStripItems{};
                var footer_rows = PromptFooterRows{};
                var runtime_banner = RuntimeStripBanner{};
                buildRuntimeStripBanner(
                    &runtime_banner,
                    options.footer_tmux_state,
                    options.footer_worktree_state,
                    options.footer_agent_state,
                );
                buildPromptStripItems(
                    &prompt_strip,
                    queued_prompt,
                    queued_prompt_restore_to_editor,
                    plan_approved_pending,
                    &queue_snapshot,
                    &task_strip_notifications,
                    stashed_prompt,
                    &prompt_notifications,
                    sandbox_mod.peekRecentCount(),
                    &runtime_banner,
                );
                if (reference_suggestion_count > 0) {
                    appendReferenceFooterRows(&footer_rows, reference_suggestions.visible(), reference_suggestion_selection);
                } else if (slash_suggestion_count > 0) {
                    appendCommandFooterRows(&footer_rows, command_suggestions.visible(), slash_suggestion_selection);
                } else if (starter_suggestions.count > 1) {
                    // repl-ux-09: with exactly one starter suggestion, this
                    // footer row would duplicate the in-box ghost placeholder
                    // below verbatim. Only show the dropdown once there is a
                    // second option (the recent-history suggestion) actually
                    // worth picking between.
                    appendStarterFooterRows(&footer_rows, starter_suggestions.visible(), starter_suggestion_selection);
                }
                if (prompt_surface_selection) |selected_idx| {
                    if (selected_idx >= prompt_strip.count) {
                        prompt_surface_selection = if (prompt_strip.count > 0) prompt_strip.count - 1 else null;
                    }
                }
                options.attachment_store = &prompt_attachments;
                options.prompt_strip_items = prompt_strip.visible();
                options.prompt_strip_selection = prompt_surface_selection;
                options.footer_rows = footer_rows.visible();
                options.footer_row_selection = footer_rows.selected_index;
                options.suggestion_menu_dismissed = menu_dismissed;
                options.reference_suggestions = reference_suggestions.visible();
                options.reference_suggestion_selection = reference_suggestion_selection;
                options.stashed_prompt_available = stashed_prompt != null;
                options.status_notice = input_hint_buf[0..input_hint_len];
                var queued_notice_buf: [192]u8 = undefined;
                options.queued_prompt_notice = computeQueuedPromptNotice(
                    queued_notice_buf[0..],
                    queued_prompt,
                    queued_prompt_restore_to_editor,
                    plan_approved_pending,
                );
                var idle_placeholder_buf: [220]u8 = undefined;
                options.prompt_suggestion = computeIdlePlaceholder(
                    &idle_placeholder_buf,
                    queued_prompt_backlog.count() > 0 and input_buf.items().len == 0,
                    queued_up_hint_ticks,
                    if (starter_suggestions.count > 0) starter_suggestions.items[@min(starter_suggestion_selection, starter_suggestions.count - 1)].text else "",
                    if (starter_suggestions.count > 0) starter_suggestions.items[@min(starter_suggestion_selection, starter_suggestions.count - 1)].tag else "",
                );
                options.prompt_placeholder = "";
                var inline_ghost_buf: [256]u8 = undefined;
                options.inline_ghost_text = if (reference_suggestion_count > 0)
                    computeReferenceInlineGhostText(
                        inline_ghost_buf[0..],
                        input_buf.items(),
                        input_cursor,
                        &reference_suggestions,
                        reference_suggestion_selection,
                        reference_suggestion_selection_touched,
                    )
                else
                    computeCommandInlineGhostText(
                        inline_ghost_buf[0..],
                        input_buf.items(),
                        input_cursor,
                        &command_suggestions,
                        slash_suggestion_selection,
                        slash_suggestion_selection_touched,
                    );
                // A resize since the last paint: paint again, at the new size.
                const resize_generation = repl_input_mod.resizeGeneration();
                if (resize_generation != frame_resize_generation) {
                    frame_resize_generation = resize_generation;
                    prompt_frame_current = false;
                }
                if (prompt_frame_current) {
                    prompt_frame_current = false;
                } else {
                    try renderPromptFrame(
                        writer,
                        &transcript,
                        input_buf.items(),
                        input_cursor,
                        scroll_offset,
                        merged_hint,
                        slash_suggestion_selection,
                        mode,
                        options,
                    );
                }

                const input_len_before = input_buf.items().len;
                const input_cursor_before = input_cursor;
                const input_before_owned = try allocator.dupe(u8, input_buf.items());
                defer allocator.free(input_before_owned);
                const attachment_active = focusedAttachmentToken(input_buf.items(), input_cursor) != null and
                    (!vim_state.enabled or vim_state.mode != .normal);
                const prompt_context: ?keybindings_mod.BindingContext = blk: {
                    if (prompt_surface_selection) |selected_idx| {
                        if (selected_idx < options.prompt_strip_items.len) {
                            break :blk switch (options.prompt_strip_items[selected_idx].kind) {
                                .queue => .PromptQueue,
                                .stash => .PromptStash,
                                .task, .notification, .runtime => .PromptNotifications,
                            };
                        }
                    }
                    // A recalled history entry is not a draft being
                    // composed, so the suggestion list must not own Up/Down
                    // while recall is walking the ring -- see
                    // `PromptHistoryState.browsing`.
                    if (!prompt_history.browsing() and
                        (slash_suggestion_count > 0 or reference_suggestion_count > 0 or starter_suggestions.count > 0))
                    {
                        break :blk .PromptSuggestions;
                    }
                    break :blk null;
                };
                // While the status line command runs, wait for a key or for
                // the command, whichever comes first: a key is read at once,
                // and a finished command repaints the status line without
                // one.
                if (status_line_job.running() and repl_input_mod.pendingPushBack().len == 0) {
                    while (!status_line_job.finished() and !repl_status_job_mod.stdinReadableWithin(25)) {}
                    if (status_line_job.finished() and !repl_status_job_mod.stdinReadableWithin(0)) {
                        prompt_frame_current = false;
                        continue;
                    }
                }
                const ev = try readFullScreenInputEventCursorWithBindings(
                    &input_buf,
                    &input_cursor,
                    options.keybindings,
                    prompt_context,
                    attachment_active,
                );
                const rows = terminalRows();
                const max_off = maxScrollOffset(&transcript, rows, terminalCols(), options);

                // Defensive: clamp cursor in case a non-cursor-aware code path
                // (paste, autocomplete, etc.) modified input_buf without updating cursor.
                if (input_cursor > input_buf.items().len) input_cursor = input_buf.items().len;
                syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);

                if (repl_input_mod.takeLastMouseEvent()) |mouse_ev| {
                    const action = repl_selection_mod.handleMouse(mouse_ev);
                    if (action.scroll > 0) {
                        scroll_offset = @min(scroll_offset + 1, max_off);
                    } else if (action.scroll < 0) {
                        scroll_offset -|= 1;
                    }
                    if (mouse_ev.action == .release and action.repaint) {
                        // The frame extracts the selected text; the notice
                        // about it goes on the frame after that.
                        try renderPromptFrame(writer, &transcript, input_buf.items(), input_cursor, scroll_offset, merged_hint, slash_suggestion_selection, mode, options);
                        var copied_buf: [64]u8 = undefined;
                        if (repl_selection_mod.copyPending(&copied_buf)) |notice| setHint(&input_hint_buf, &input_hint_len, notice);
                        selection_dirty = false;
                    } else {
                        // Paint once per batch: while more of the drag is
                        // waiting only remember that something changed.
                        selection_dirty = selection_dirty or action.repaint;
                        if (repl_status_job_mod.stdinReadableWithin(0)) {
                            prompt_frame_current = true;
                        } else {
                            prompt_frame_current = !selection_dirty;
                            selection_dirty = false;
                        }
                    }
                    continue;
                }
                // Typing drops the selection, as it does everywhere else.
                if (input_buf.items().len != input_len_before or ev == .escape) _ = repl_selection_mod.clear();

                switch (ev) {
                    .none => {
                        if (vim_state.enabled and vim_state.mode == .normal) {
                            // `vimNormalKeyFromEcho` returns the key BY VALUE.
                            // It has to: the raw `extractInsertedText` slice
                            // points INTO `input_buf`, and the restore two
                            // lines down overwrites exactly those bytes -- so
                            // reading the key after the restore read whatever
                            // character the original text happened to have at
                            // that offset. Every NORMAL-mode keystroke in the
                            // session was therefore dispatched as the wrong
                            // key (typing `x` on "abcdef" dispatched `f`), so
                            // vim mode looked like it swallowed the keyboard.
                            if (vimNormalEcho(input_before_owned, input_cursor_before, input_buf.items(), input_cursor)) |echo| {
                                try replaceInput(&input_buf, input_before_owned);
                                input_cursor = input_cursor_before;
                                if (echo.key) |vim_key| {
                                    const vim_result = try vim_state.handleNormalKey(&input_buf, &input_cursor, vim_key);
                                    if (vim_result.modified) {
                                        try prompt_undo.snapshot(allocator, input_before_owned, input_cursor_before);
                                        prompt_history.resetBrowse(allocator);
                                        clearHint(&input_hint_len);
                                    }
                                    if (vim_result.request_undo) {
                                        if (try prompt_undo.restore(allocator, &input_buf, &input_cursor)) {
                                            prompt_history.resetBrowse(allocator);
                                            setHint(&input_hint_buf, &input_hint_len, "edit undone");
                                        } else {
                                            setHint(&input_hint_buf, &input_hint_len, "nothing to undo");
                                        }
                                    } else if (vim_result.enter_insert) {
                                        try vim_state.enterInsert(input_buf.items(), input_cursor);
                                        setHint(&input_hint_buf, &input_hint_len, "vim insert");
                                    }
                                }
                                syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                interrupt_count = 0;
                                continue;
                            }
                        }
                        if (extractInsertedText(input_before_owned, input_cursor_before, input_buf.items(), input_cursor)) |inserted| {
                            if (options.shortcuts_panel_enabled and input_before_owned.len == 0 and input_cursor_before == 0 and std.mem.eql(u8, inserted, "?")) {
                                try replaceInput(&input_buf, input_before_owned);
                                input_cursor = input_cursor_before;
                                options.shortcuts_panel_visible = !options.shortcuts_panel_visible;
                                // The status line's right-hand hint says how
                                // to close the panel; no notice is needed.
                                clearHint(&input_hint_len);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                                interrupt_count = 0;
                                continue;
                            }
                            if (options.shortcuts_panel_visible and inserted.len > 0) {
                                options.shortcuts_panel_visible = false;
                            }
                            // bench tui `an-emoji-shortcode-is-replaced-by-the-emoji`:
                            // "Type a complete shortcode such as `:heart:` and Claude
                            // Code replaces it with the emoji as soon as you type the
                            // closing `:`". The trigger is that one keystroke, so this
                            // sits on the just-inserted-text path rather than running a
                            // scan over the whole line every render; `core/emoji_shortcodes`
                            // owns the token-boundary rule ("must start the input or
                            // follow a space") and the name table, so a `:` inside a word
                            // or a URL resolves to nothing here.
                            //
                            // The undo snapshot is taken before the splice so `Ctrl+_`
                            // steps back to the literal shortcode, which is the only way
                            // to get an unwanted substitution back.
                            if (options.emoji_completion_enabled and
                                std.mem.eql(u8, inserted, ":"))
                            {
                                if (emoji_shortcodes_mod.matchAtClosingColon(
                                    input_buf.items(),
                                    input_cursor,
                                )) |hit| {
                                    try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                                    try replaceInputRange(
                                        &input_buf,
                                        &input_cursor,
                                        hit.start,
                                        hit.end,
                                        hit.emoji,
                                    );
                                    prompt_history.resetBrowse(allocator);
                                    resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                    resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                                    interrupt_count = 0;
                                    continue;
                                }
                            }
                            if (shouldExternalizePastedText(inserted)) {
                                const path = repl_text_paste_mod.storePastedTextToTempFile(allocator, inserted) catch |err| {
                                    var err_buf: [160]u8 = undefined;
                                    const msg = std.fmt.bufPrint(&err_buf, "paste store failed: {s}", .{@errorName(err)}) catch "paste store failed";
                                    setHint(&input_hint_buf, &input_hint_len, msg);
                                    pushPromptNotice(&prompt_notifications, "Paste store failed", @errorName(err), "paste", .plain);
                                    resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                    continue;
                                };
                                defer allocator.free(path);

                                try replaceInput(&input_buf, input_before_owned);
                                input_cursor = input_cursor_before;
                                try prompt_undo.snapshot(allocator, input_before_owned, input_cursor_before);
                                try insertPromptAttachmentToken(
                                    allocator,
                                    &input_buf,
                                    &input_cursor,
                                    &prompt_attachments,
                                    .pasted_text,
                                    path,
                                );
                                prompt_history.resetBrowse(allocator);
                                var hint_buf: [192]u8 = undefined;
                                const hint = std.fmt.bufPrint(
                                    &hint_buf,
                                    "large paste stored as {s}",
                                    .{std.fs.path.basename(path)},
                                ) catch "large paste stored";
                                // Said once, in the status line. A notice
                                // above the composer said it again and
                                // outlived the prompt it belonged to.
                                setHint(&input_hint_buf, &input_hint_len, hint);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                interrupt_count = 0;
                                continue;
                            }
                        }
                        if (input_buf.items().len != input_len_before or input_cursor != input_cursor_before) {
                            try prompt_undo.snapshot(allocator, input_before_owned, input_cursor_before);
                            prompt_history.resetBrowse(allocator);
                            prompt_surface_selection = null;
                        }
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        interrupt_count = 0;
                        continue;
                    },
                    .escape => {
                        if (prompt_surface_selection != null) {
                            prompt_surface_selection = null;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (vim_state.enabled) {
                            if (vim_state.mode == .insert) {
                                try vim_state.enterNormal(input_buf.items(), &input_cursor);
                            } else {
                                vim_state.clearPending();
                            }
                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                            setHint(&input_hint_buf, &input_hint_len, options.input_mode_label);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                            continue;
                        }

                        // Documented shell-mode exit: "Exit with Escape,
                        // Backspace, or Ctrl+U on an empty prompt". Placed
                        // after the vim branch on purpose -- in vim mode Esc
                        // means NORMAL mode, which is its own documented
                        // binding and outranks this one.
                        if (isShellModePrefixOnly(input_buf.items())) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                            prompt_history.resetBrowse(allocator);
                            clearHint(&input_hint_len);
                            // The double-tap counter is reset too: leaving
                            // shell mode is a completed action, not the first
                            // half of an "Esc again to clear".
                            idle_escape_press_count = 0;
                            idle_last_escape_ms = clock.nowMillis();
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                            continue;
                        }

                        // repl-ux-missed-129 / sessions-storage-11: a second
                        // Escape within 3s at the idle, non-overlay composer
                        // either clears a non-empty draft (matching the
                        // reference's "double tap esc to clear input" /
                        // "Esc again to clear" pair) or, when the composer is
                        // already empty, opens the rewind picker (the
                        // reference's primary "Double-tap esc to rewind the
                        // conversation to a previous point in time" discovery
                        // path), independent of typing `/rewind`.
                        const escape_now_ms = clock.nowMillis();
                        const escape_decision = classifyIdleEscapePress(
                            escape_now_ms,
                            idle_last_escape_ms,
                            idle_escape_press_count,
                            input_buf.items().len == 0,
                        );
                        idle_escape_press_count = escape_decision.next_press_count;
                        idle_last_escape_ms = escape_now_ms;

                        switch (escape_decision.outcome) {
                            // Esc also dismisses a notice left in the
                            // status line, which then shows model and branch.
                            .none => clearHint(&input_hint_len),
                            .show_hint => setHint(&input_hint_buf, &input_hint_len, "esc again to clear"),
                            .clear_input => {
                                try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                                // "Esc + Esc ... when the prompt input
                                // contains text, double Esc clears it and
                                // saves the draft to history so Up recalls
                                // it." The save is half the documented
                                // behaviour and was missing, so a cleared
                                // draft was simply gone.
                                try prompt_history.append(allocator, input_buf.items());
                                input_buf.clearRetainingCapacity();
                                input_cursor = 0;
                                syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                                prompt_history.resetBrowse(allocator);
                                clearHint(&input_hint_len);
                                queued_prompt_restored_draft = false;
                            },
                            .open_rewind => {
                                if (use_fullscreen and handler.command != null) {
                                    try runRewindSelectorUi(
                                        allocator,
                                        writer,
                                        &transcript,
                                        &input_buf,
                                        &input_cursor,
                                        &prompt_attachments,
                                        &prompt_history,
                                        &prompt_undo,
                                        &input_hint_buf,
                                        &input_hint_len,
                                        &runtime_hint_buf,
                                        &runtime_hint_len,
                                        scroll_offset,
                                        mode,
                                        options,
                                        handler,
                                    );
                                }
                            },
                        }
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        continue;
                    },
                    .attachment_previous => {
                        const next_cursor = previousAttachmentCursor(input_buf.items(), input_cursor);
                        input_cursor = next_cursor;
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        continue;
                    },
                    .attachment_next => {
                        const next_cursor = nextAttachmentCursor(input_buf.items(), input_cursor);
                        input_cursor = next_cursor;
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        continue;
                    },
                    .attachment_remove => {
                        if (attachmentRemoveRange(input_buf.items(), input_cursor)) |range| {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            try replaceInputRange(&input_buf, &input_cursor, range.start, range.end, "");
                            prompt_history.resetBrowse(allocator);
                            clearHint(&input_hint_len);
                        }
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        continue;
                    },
                    .attachment_exit => {
                        input_cursor = exitAttachmentCursor(input_buf.items(), input_cursor);
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        continue;
                    },
                    .prompt_previous => {
                        if (prompt_surface_selection != null) {
                            prompt_surface_selection = previousPromptStripIndex(options.prompt_strip_items, prompt_surface_selection);
                            if (prompt_surface_selection == null) clearHint(&input_hint_len);
                            continue;
                        }
                        if (reference_suggestion_count > 1) {
                            if (reference_suggestion_selection > 0) reference_suggestion_selection -= 1;
                            reference_suggestion_selection_touched = true;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (slash_suggestion_count > 1) {
                            if (slash_suggestion_selection > 0) slash_suggestion_selection -= 1;
                            slash_suggestion_selection_touched = true;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (input_buf.items().len == 0 and starter_suggestions.count > 1 and starter_suggestion_selection > 0) {
                            starter_suggestion_selection -= 1;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (options.prompt_strip_items.len > 0) {
                            prompt_surface_selection = options.prompt_strip_items.len - 1;
                            continue;
                        }
                        continue;
                    },
                    .prompt_next => {
                        if (prompt_surface_selection != null) {
                            prompt_surface_selection = nextPromptStripIndex(options.prompt_strip_items, prompt_surface_selection);
                            continue;
                        }
                        if (reference_suggestion_count > 1) {
                            if (reference_suggestion_selection + 1 < reference_suggestion_count) reference_suggestion_selection += 1;
                            reference_suggestion_selection_touched = true;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (slash_suggestion_count > 1) {
                            if (slash_suggestion_selection + 1 < slash_suggestion_count) slash_suggestion_selection += 1;
                            slash_suggestion_selection_touched = true;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (input_buf.items().len == 0 and starter_suggestions.count > 1 and starter_suggestion_selection + 1 < starter_suggestions.count) {
                            starter_suggestion_selection += 1;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (options.prompt_strip_items.len > 0) {
                            prompt_surface_selection = 0;
                            continue;
                        }
                        continue;
                    },
                    .prompt_exit => {
                        // Esc on an open slash or @ menu closes the menu and
                        // keeps the draft; the next Esc is the composer's own.
                        if (prompt_surface_selection == null and (slash_suggestion_count > 0 or reference_suggestion_count > 0)) {
                            suggestion_menu_dismissed = suggestionMenuKey(input_buf.items());
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        }
                        prompt_surface_selection = null;
                        clearHint(&input_hint_len);
                        continue;
                    },
                    .prompt_dismiss => {
                        if (prompt_surface_selection) |selected_idx| {
                            if (selected_idx < options.prompt_strip_items.len) {
                                switch (options.prompt_strip_items[selected_idx].kind) {
                                    .queue => {
                                        if (queueStripSelection(options.prompt_strip_items, selected_idx, queued_prompt, plan_approved_pending, &queue_snapshot)) |target| {
                                            switch (target) {
                                                .current => {
                                                    if (queued_prompt) |queued| {
                                                        allocator.free(queued);
                                                        queued_prompt = null;
                                                        queued_prompt_restore_to_editor = false;
                                                        setHint(&input_hint_buf, &input_hint_len, "queued item dismissed");
                                                        pushPromptNotice(&prompt_notifications, "Queue dismissed", "removed the active queued prompt", "queue", .plain);
                                                    } else if (plan_approved_pending) {
                                                        plan_approved_pending = false;
                                                        _ = handler.command.?(handler.ctx, allocator, "__plan_approve_off") catch null;
                                                        setHint(&input_hint_buf, &input_hint_len, "approved plan queue cleared");
                                                        pushPromptNotice(&prompt_notifications, "Plan queue cleared", "stopped the pending approved plan", "queue", .plain);
                                                    }
                                                },
                                                .backlog => |backlog_idx| {
                                                    if (queued_prompt_backlog.items.items.len > backlog_idx) {
                                                        const pending = queued_prompt_backlog.items.orderedRemove(backlog_idx);
                                                        allocator.free(pending);
                                                        setHint(&input_hint_buf, &input_hint_len, "queued item dismissed");
                                                        pushPromptNotice(&prompt_notifications, "Queue dismissed", "removed a queued draft from the backlog", "queue", .plain);
                                                    }
                                                },
                                                .overflow => {
                                                    while (queued_prompt_backlog.items.items.len > queue_snapshot.count) {
                                                        const last_index = queued_prompt_backlog.items.items.len - 1;
                                                        const pending = queued_prompt_backlog.items.orderedRemove(last_index);
                                                        allocator.free(pending);
                                                        if (queued_prompt_backlog.items.items.len == 0) break;
                                                        if (queued_prompt_backlog.items.items.len <= queue_snapshot.count) break;
                                                    }
                                                    setHint(&input_hint_buf, &input_hint_len, "queued overflow cleared");
                                                    pushPromptNotice(&prompt_notifications, "Queue overflow cleared", "removed queued items beyond the visible list", "queue", .plain);
                                                },
                                            }
                                        }
                                    },
                                    .stash => {
                                        if (stashed_prompt) |*stash| {
                                            stash.deinit(allocator);
                                            stashed_prompt = null;
                                            setHint(&input_hint_buf, &input_hint_len, "stashed draft dropped");
                                            pushPromptNotice(&prompt_notifications, "Stash dropped", "removed the stashed draft", "stash", .plain);
                                        }
                                    },
                                    .task => {
                                        if (taskStripSelection(options.prompt_strip_items, selected_idx, &task_strip_notifications)) |target| {
                                            switch (target) {
                                                .item => |item_idx| {
                                                    _ = task_strip_notifications.dismissAt(item_idx);
                                                    setHint(&input_hint_buf, &input_hint_len, "task update dismissed");
                                                    pushPromptNotice(&prompt_notifications, "Task notice dismissed", "removed the selected task update", "task", .plain);
                                                },
                                                .overflow => {
                                                    _ = task_strip_notifications.clearOverflow();
                                                    setHint(&input_hint_buf, &input_hint_len, "task overflow cleared");
                                                    pushPromptNotice(&prompt_notifications, "Task overflow cleared", "cleared hidden task update summaries", "task", .plain);
                                                },
                                            }
                                        }
                                    },
                                    .notification, .runtime => {
                                        if (options.prompt_strip_items[selected_idx].kind == .notification) {
                                            if (notificationStripIndex(options.prompt_strip_items, selected_idx, &prompt_notifications)) |notice_idx| {
                                                _ = prompt_notifications.dismissAt(notice_idx);
                                                setHint(&input_hint_buf, &input_hint_len, "notice dismissed");
                                            }
                                        } else {
                                            setHint(&input_hint_buf, &input_hint_len, "runtime banner stays pinned");
                                        }
                                    },
                                }
                            }
                        }
                        prompt_surface_selection = null;
                        continue;
                    },
                    .prompt_open => {
                        if (prompt_surface_selection) |selected_idx| {
                            if (selected_idx < options.prompt_strip_items.len) {
                                switch (options.prompt_strip_items[selected_idx].kind) {
                                    .queue => {
                                        if (queueStripSelection(options.prompt_strip_items, selected_idx, queued_prompt, plan_approved_pending, &queue_snapshot)) |target| {
                                            switch (target) {
                                                .current => {
                                                    if (queued_prompt) |queued| {
                                                        try replaceInputFromPromptText(allocator, &input_buf, &input_cursor, &prompt_attachments, queued);
                                                        allocator.free(queued);
                                                        queued_prompt = null;
                                                        queued_prompt_restore_to_editor = false;
                                                        queued_prompt_restored_draft = true;
                                                        setHint(&input_hint_buf, &input_hint_len, "queued prompt restored to editor");
                                                        pushPromptNotice(&prompt_notifications, "Queue restored", "restored the selected queued prompt into the composer", "queue", .accent);
                                                    } else if (plan_approved_pending) {
                                                        setHint(&input_hint_buf, &input_hint_len, "approved plan will run after the current turn");
                                                    }
                                                },
                                                .backlog => |backlog_idx| {
                                                    if (queued_prompt_backlog.items.items.len > backlog_idx) {
                                                        const pending = queued_prompt_backlog.items.orderedRemove(backlog_idx);
                                                        defer allocator.free(pending);
                                                        try replaceInputFromPromptText(allocator, &input_buf, &input_cursor, &prompt_attachments, pending);
                                                        queued_prompt_restored_draft = true;
                                                        setHint(&input_hint_buf, &input_hint_len, "queued prompt restored to editor");
                                                        pushPromptNotice(&prompt_notifications, "Queue restored", "restored the selected backlog draft into the composer", "queue", .accent);
                                                    }
                                                },
                                                .overflow => {
                                                    setHint(&input_hint_buf, &input_hint_len, "queued overflow summarizes hidden backlog items");
                                                },
                                            }
                                            prompt_history.resetBrowse(allocator);
                                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                                        }
                                    },
                                    .stash => {
                                        if (stashed_prompt) |stash| {
                                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                                            defer {
                                                var tmp = stash;
                                                tmp.deinit(allocator);
                                                stashed_prompt = null;
                                            }
                                            try replaceInput(&input_buf, stash.text);
                                            input_cursor = @min(stash.cursor, input_buf.items().len);
                                            setHint(&input_hint_buf, &input_hint_len, "stashed prompt restored");
                                            pushPromptNotice(&prompt_notifications, "Stash restored", "restored the stashed draft into the composer", "stash", .plain);
                                            prompt_history.resetBrowse(allocator);
                                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                                        }
                                    },
                                    .task => try runTasksOverlayUi(
                                        allocator,
                                        &input_hint_buf,
                                        &input_hint_len,
                                        &runtime_hint_buf,
                                        &runtime_hint_len,
                                        handler,
                                        options,
                                    ),
                                    .notification => {
                                        if (notificationStripIndex(options.prompt_strip_items, selected_idx, &prompt_notifications)) |notice_idx| {
                                            _ = prompt_notifications.dismissAt(notice_idx);
                                            setHint(&input_hint_buf, &input_hint_len, "notice acknowledged");
                                        }
                                    },
                                    .runtime => setHint(&input_hint_buf, &input_hint_len, "runtime banner summarizes tmux, worktree, and active agent state"),
                                }
                            }
                            prompt_surface_selection = null;
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                            continue;
                        }
                        if (input_buf.items().len == 0 and options.prompt_suggestion.len > 0) {
                            owned_line = try allocator.dupe(u8, options.prompt_suggestion);
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            break;
                        }
                        if (reference_suggestion_count > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            const changed = try acceptSelectedReferenceSuggestion(&input_buf, &input_cursor, &reference_suggestions, reference_suggestion_selection);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            if (changed) {
                                prompt_history.resetBrowse(allocator);
                                clearHint(&input_hint_len);
                                continue;
                            }
                            // r3-mock-01: `changed == false` means the buffer
                            // already exactly equals the selected reference
                            // (nothing left to complete) -- fall through to the
                            // same submit below instead of looping on `continue`
                            // forever. See the slash_suggestion_count branch
                            // below for the full explanation.
                        } else if (slash_suggestion_count > 0) {
                            const changed = try acceptSelectedCommandSuggestion(&input_buf, &input_cursor, &command_suggestions, slash_suggestion_selection);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            if (changed) {
                                prompt_history.resetBrowse(allocator);
                                clearHint(&input_hint_len);
                                continue;
                            }
                            // r3-mock-01: while any command/reference/starter
                            // suggestion is visible, `prompt_context` resolves to
                            // `.PromptSuggestions` (see the `prompt_context` blk
                            // above) whose default "enter" binding is
                            // `.prompt_open`, not `.submit` -- so a fully-typed
                            // slash command NEVER reaches the `.submit` case's
                            // dispatch pipeline while its own suggestion row is
                            // still showing. Since a command's suggestion text
                            // matches the typed command itself, that row never
                            // goes away on its own, so every previous Enter press
                            // here just called `acceptSelectedCommandSuggestion`
                            // (a no-op once the text already matches: it returns
                            // `false` and leaves the buffer untouched) and
                            // `continue`d -- meaning commands like `/exit` or
                            // `/help` could never actually run: each Enter press
                            // silently re-affirmed the identical suggestion
                            // forever. `changed == false` is exactly the signal
                            // that there is nothing left to accept, so treat this
                            // Enter as a real submit instead, through the same
                            // `owned_line` -> `line` pipeline every other submit
                            // path (queued prompts, bound commands, the
                            // non-fullscreen fallback) already uses.
                        } else if (input_buf.items().len == 0) {
                            // Nothing typed and nothing to open: Enter has
                            // nothing to do.
                            continue;
                        }
                        // bench tui `tab-completes-a-command-name-at-the-prompt`:
                        // reaching here with a non-empty buffer means the
                        // composer resolved to `.PromptSuggestions` -- so
                        // Enter arrived as `.prompt_open` -- while there was
                        // in fact no suggestion left to accept. That is what
                        // Tab leaves behind: it inserts the only match, so
                        // the row still on screen now matches the buffer
                        // exactly and both suggestion counts have gone to
                        // zero. This arm used to `continue`, which swallowed
                        // the keypress, and the visible effect was that
                        // Tab-completing a command name and pressing Enter
                        // did nothing at all -- no submit, no error, the
                        // command sitting in the input. An Enter with nothing
                        // to open is a submit, which is the same conclusion
                        // the `changed == false` fall-through above reaches
                        // for the same reason.
                        owned_line = try allocator.dupe(u8, input_buf.items());
                        input_buf.clearRetainingCapacity();
                        input_cursor = 0;
                        prompt_history.resetBrowse(allocator);
                        break;
                    },
                    .backspace => {
                        if (vim_state.enabled and vim_state.mode == .normal) {
                            _ = try vim_state.handleNormalKey(&input_buf, &input_cursor, 'h');
                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        prompt_surface_selection = null;
                        if (input_cursor > 0 and input_buf.items().len > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            if (repl_attachments_mod.deleteTokenBeforeCursor(input_buf.items(), input_cursor)) |range| {
                                try replaceInputRange(&input_buf, &input_cursor, range.start, range.end, "");
                            } else {
                                // One press removes one character, not one
                                // byte: deleting a byte out of a multi-byte
                                // scalar leaves a torn UTF-8 fragment in the
                                // prompt, and four presses over "漢字CD" used
                                // to leave half of 漢 behind.
                                const start = wcwidth.previousClusterStart(input_buf.items(), input_cursor);
                                try replaceInputRange(&input_buf, &input_cursor, start, input_cursor, "");
                            }
                        }
                        prompt_history.resetBrowse(allocator);
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .clear_line => {
                        prompt_surface_selection = null;
                        if (input_buf.items().len > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            // "Ctrl+U | Delete from cursor to line
                            // start. Stores deleted text for pasting"
                            // -- the store is the half Ctrl+Y needs.
                            try kill_ring.store(allocator, input_buf.items());
                        }
                        input_buf.clearRetainingCapacity();
                        input_cursor = 0;
                        prompt_history.resetBrowse(allocator);
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        queued_prompt_restored_draft = false;
                        interrupt_count = 0;
                        continue;
                    },
                    .delete_prev_word => {
                        prompt_surface_selection = null;
                        if (input_cursor > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                        }
                        if (repl_attachments_mod.deleteTokenBeforeCursor(input_buf.items(), input_cursor)) |range| {
                            try kill_ring.store(allocator, input_buf.items()[range.start..range.end]);
                            try replaceInputRange(&input_buf, &input_cursor, range.start, range.end, "");
                        } else {
                            // "Ctrl+W | Delete previous word. Stores
                            // deleted text for pasting" -- read the
                            // span out before the buffer loses it.
                            const word_start = wordLeftFrom(input_buf.items(), input_cursor);
                            if (word_start < input_cursor) {
                                try kill_ring.store(allocator, input_buf.items()[word_start..input_cursor]);
                            }
                            deletePreviousWordAt(&input_buf, &input_cursor);
                        }
                        prompt_history.resetBrowse(allocator);
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .kill_to_end => {
                        prompt_surface_selection = null;
                        const text = input_buf.items();
                        // "Delete to end of line" -- the end of the
                        // LINE the cursor is on, not the end of a
                        // multi-line draft, so a Ctrl+K in the middle
                        // of a continued prompt leaves the later lines
                        // alone.
                        const line_end = std.mem.indexOfScalarPos(u8, text, @min(input_cursor, text.len), '\n') orelse text.len;
                        if (line_end > input_cursor) {
                            try prompt_undo.snapshot(allocator, text, input_cursor);
                            try kill_ring.store(allocator, text[input_cursor..line_end]);
                            try replaceInputRange(&input_buf, &input_cursor, input_cursor, line_end, "");
                        }
                        prompt_history.resetBrowse(allocator);
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .yank => {
                        prompt_surface_selection = null;
                        if (kill_ring.peek()) |killed| {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            try insertInputBytesAt(&input_buf, &input_cursor, killed);
                            prompt_history.resetBrowse(allocator);
                            clearHint(&input_hint_len);
                        }
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .autocomplete => {
                        if (vim_state.enabled and vim_state.mode == .normal) {
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                            continue;
                        }
                        if (input_buf.items().len == 0 and options.prompt_suggestion.len > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            try replaceInput(&input_buf, options.prompt_suggestion);
                            input_cursor = input_buf.items().len;
                            prompt_history.resetBrowse(allocator);
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (reference_suggestion_selection_touched and reference_suggestion_count > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            if (try acceptSelectedReferenceSuggestion(&input_buf, &input_cursor, &reference_suggestions, reference_suggestion_selection)) {
                                prompt_history.resetBrowse(allocator);
                                clearHint(&input_hint_len);
                                resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                continue;
                            }
                        }
                        if (reference_suggestion_count > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            if (try applyReferenceAutocomplete(
                                &input_buf,
                                &input_cursor,
                                &input_hint_buf,
                                &input_hint_len,
                                &reference_suggestions,
                            )) {
                                prompt_history.resetBrowse(allocator);
                                resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                continue;
                            }
                        }
                        if (slash_suggestion_selection_touched and slash_suggestion_count > 0) {
                            if (slash_suggestion_selection < command_suggestions.visible().len) {
                                const suggestion = command_suggestions.visible()[slash_suggestion_selection];
                                if (!std.mem.eql(u8, input_buf.items(), suggestion.text)) {
                                    try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                                }
                            }
                            if (try acceptSelectedCommandSuggestion(&input_buf, &input_cursor, &command_suggestions, slash_suggestion_selection)) {
                                prompt_history.resetBrowse(allocator);
                                clearHint(&input_hint_len);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                continue;
                            }
                        }
                        if (willCommandAutocompleteMutate(input_buf.items(), &command_suggestions)) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                        }
                        try applyCommandAutocomplete(&input_buf, &input_hint_buf, &input_hint_len, &command_suggestions);
                        input_cursor = input_buf.items().len;
                        prompt_history.resetBrowse(allocator);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        continue;
                    },
                    .insert_newline => {
                        prompt_surface_selection = null;
                        try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                        input_buf.insert(input_cursor, '\n') catch continue;
                        input_cursor += 1;
                        prompt_history.resetBrowse(allocator);
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .cursor_left => {
                        prompt_surface_selection = null;
                        input_cursor = moveCursorLeftOverAttachment(input_buf.items(), input_cursor);
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .cursor_right => {
                        prompt_surface_selection = null;
                        if (input_buf.items().len == 0 and options.prompt_suggestion.len > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            try replaceInput(&input_buf, options.prompt_suggestion);
                            input_cursor = input_buf.items().len;
                            prompt_history.resetBrowse(allocator);
                            clearHint(&input_hint_len);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                            continue;
                        }
                        if (input_cursor == input_buf.items().len and options.inline_ghost_text.len > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            try insertInputBytesAt(&input_buf, &input_cursor, options.inline_ghost_text);
                            prompt_history.resetBrowse(allocator);
                            clearHint(&input_hint_len);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                            continue;
                        }
                        input_cursor = moveCursorRightOverAttachment(input_buf.items(), input_cursor);
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        continue;
                    },
                    .cursor_word_left => {
                        prompt_surface_selection = null;
                        input_cursor = wordLeftFrom(input_buf.items(), input_cursor);
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .cursor_word_right => {
                        prompt_surface_selection = null;
                        input_cursor = wordRightFrom(input_buf.items(), input_cursor);
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .cursor_home => {
                        prompt_surface_selection = null;
                        input_cursor = 0;
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .cursor_end => {
                        prompt_surface_selection = null;
                        input_cursor = input_buf.items().len;
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .toggle_mode => {
                        // repl-ux-01: Claude Code's idle-composer Shift+Tab
                        // cycles the persistent permission-mode chip
                        // (default -> accept edits on -> plan mode on ->
                        // auto mode on -> default), not a session mode. Give
                        // it that reference behavior whenever the session has
                        // opted into reference-style permission modes
                        // (permission_mode_active); legacy tiered-auto/
                        // manual/strict sessions keep zcode's own
                        // execution/planning/brainstorm/review toggle
                        // unchanged (still reachable via `/mode <name>`).
                        if (permission_mode_active) {
                            const permission_mode_cycle = @import("../core/permission_mode_cycle.zig");
                            const change = cyclePermissionMode(handler, allocator, permission_mode, options.yolo_mode);
                            permission_mode = change.mode;
                            options.live_permission_mode = permission_mode;
                            // The brand status line leads with the mode chip,
                            // so only the legacy status row needs the notice.
                            if (change.refusal) |text| {
                                defer allocator.free(text);
                                setHint(&input_hint_buf, &input_hint_len, text);
                            } else if (options.legacy_footer) {
                                var hint_buf: [128]u8 = undefined;
                                const hint = std.fmt.bufPrint(&hint_buf, "permission mode: {s}", .{permission_mode_cycle.shortLabel(permission_mode)}) catch "permission mode switched";
                                setHint(&input_hint_buf, &input_hint_len, hint);
                            } else {
                                clearHint(&input_hint_len);
                            }
                        } else {
                            mode = togglePrimaryMode(mode);
                            var hint_buf: [128]u8 = undefined;
                            const hint = std.fmt.bufPrint(&hint_buf, "mode switched to {s}", .{modeLabel(mode)}) catch "mode switched";
                            setHint(&input_hint_buf, &input_hint_len, hint);
                        }
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .toggle_permission_mode => {
                        // P3 (PRD #534): cycle the live permission mode and show
                        // the new short label as a banner, mirroring .toggle_mode.
                        // This event is produced by the Confirmation-context
                        // confirm_cycle_mode binding; the primary cycling path is
                        // Shift+Tab inside the approval overlay itself. In-chat
                        // Shift+Tab still cycles SessionMode (deliberately unchanged).
                        const permission_mode_cycle = @import("../core/permission_mode_cycle.zig");
                        // Push the new mode into the runtime so the gate decides
                        // under it AND transitionPermissionMode strips/restores
                        // dangerous rules on plan entry/exit (P3, PRD #534).
                        const change = cyclePermissionMode(handler, allocator, permission_mode, options.yolo_mode);
                        permission_mode = change.mode;
                        if (change.refusal) |text| {
                            defer allocator.free(text);
                            setHint(&input_hint_buf, &input_hint_len, text);
                        } else if (options.legacy_footer) {
                            var hint_buf: [128]u8 = undefined;
                            const hint = std.fmt.bufPrint(&hint_buf, "permission mode: {s}", .{permission_mode_cycle.shortLabel(permission_mode)}) catch "permission mode switched";
                            setHint(&input_hint_buf, &input_hint_len, hint);
                        } else {
                            clearHint(&input_hint_len);
                        }
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .history_search => {
                        const items = repl_history_mod.buildSearchItems(
                            allocator,
                            options.status_workspace,
                            prompt_history.entries.items,
                            200,
                        ) catch |err| {
                            var err_buf: [128]u8 = undefined;
                            const hint = std.fmt.bufPrint(&err_buf, "history search unavailable: {s}", .{@errorName(err)}) catch "history search unavailable";
                            setHint(&input_hint_buf, &input_hint_len, hint);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        };
                        var search_data = HistorySearchData{
                            .allocator = allocator,
                            .items = items,
                            .theme = ui_theme.themeFromOptions(options),
                            .composer_rows = repl_render_mod.inputContentRows(input_buf.items(), terminalCols()),
                        };
                        defer search_data.deinit();

                        if (search_data.items.len == 0) {
                            setHint(&input_hint_buf, &input_hint_len, "no earlier prompts to search");
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }

                        setHint(&runtime_hint_buf, &runtime_hint_len, "history search: type to filter, ctrl+r for next");
                        const maybe_selected = try runHistorySearchOverlayLoopWithBindings(search_data, options.bottom_margin_rows, options.keybindings);
                        setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");

                        if (maybe_selected) |selected_idx| {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            try replaceInputFromPromptText(
                                allocator,
                                &input_buf,
                                &input_cursor,
                                &prompt_attachments,
                                search_data.items[selected_idx].prompt,
                            );
                            prompt_history.resetBrowse(allocator);
                            clearHint(&input_hint_len);
                        }

                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .external_editor => {
                        try runExternalEditorUi(
                            allocator,
                            writer,
                            &transcript,
                            &input_buf,
                            &input_cursor,
                            &prompt_attachments,
                            &prompt_history,
                            &prompt_undo,
                            &input_hint_buf,
                            &input_hint_len,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            &scroll_offset,
                            mode,
                            options,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .kill_background_tasks => {
                        const cmd_cb = handler.command orelse {
                            setHint(&input_hint_buf, &input_hint_len, "background task control unavailable");
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        };

                        const maybe_count_output = cmd_cb(handler.ctx, allocator, "__tasks_running_count") catch |err| {
                            var err_buf: [160]u8 = undefined;
                            const hint = std.fmt.bufPrint(&err_buf, "background task query failed: {s}", .{@errorName(err)}) catch "background task query failed";
                            setHint(&input_hint_buf, &input_hint_len, hint);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        };
                        const count_output = maybe_count_output orelse try allocator.dupe(u8, "0");
                        defer allocator.free(count_output);

                        const active_count = std.fmt.parseInt(usize, std.mem.trim(u8, count_output, " \t\r\n"), 10) catch 0;
                        if (active_count == 0) {
                            last_kill_background_tasks_ts = 0;
                            setHint(&input_hint_buf, &input_hint_len, "no managed background tasks running");
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }

                        const now = clock.nowMillis();
                        if (last_kill_background_tasks_ts != 0 and now - last_kill_background_tasks_ts <= 2000) {
                            last_kill_background_tasks_ts = 0;
                            const maybe_output = cmd_cb(handler.ctx, allocator, "__tasks_stop_all") catch |err| {
                                var err_buf: [160]u8 = undefined;
                                const hint = std.fmt.bufPrint(&err_buf, "background task stop failed: {s}", .{@errorName(err)}) catch "background task stop failed";
                                setHint(&input_hint_buf, &input_hint_len, hint);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                continue;
                            };
                            if (maybe_output) |output| {
                                defer allocator.free(output);
                                setHint(&input_hint_buf, &input_hint_len, output);
                            } else {
                                setHint(&input_hint_buf, &input_hint_len, "background tasks stopped");
                            }
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }

                        last_kill_background_tasks_ts = now;
                        setHint(&input_hint_buf, &input_hint_len, "press the shortcut again to stop background tasks");
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .quick_open => {
                        try runQuickOpenUi(
                            allocator,
                            writer,
                            &transcript,
                            &input_buf,
                            &input_cursor,
                            &prompt_history,
                            &prompt_undo,
                            &input_hint_buf,
                            &input_hint_len,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            &scroll_offset,
                            mode,
                            options,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .global_search => {
                        try runGlobalSearchUi(
                            allocator,
                            writer,
                            &transcript,
                            &input_buf,
                            &input_cursor,
                            &prompt_history,
                            &prompt_undo,
                            &input_hint_buf,
                            &input_hint_len,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            &scroll_offset,
                            mode,
                            options,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .redraw => {
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .suspend_session => {
                        // "Ctrl+Z | Suspend Claude Code | Unix only.
                        // Suspends the process to your shell; run `fg`
                        // to resume." ISIG is off while the prompt owns
                        // the terminal, so the byte arrives as an
                        // ordinary chord and everything the kernel
                        // would have done has to be done here: give the
                        // line discipline back BEFORE stopping (a
                        // process that suspends while still in raw mode
                        // leaves the shell it drops the user into with
                        // no echo and no Ctrl+C), stop, and retake raw
                        // mode only once SIGCONT has actually arrived.
                        // See repl_suspend.zig for why the resume is
                        // waited on rather than inferred from `raise`
                        // returning.
                        if (!repl_suspend_mod.supported()) {
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        const was_fullscreen = fullscreen_active;
                        if (was_fullscreen) {
                            leaveAltScreen(writer) catch {};
                            fullscreen_active = false;
                        }
                        writer.print("\nSuspended. Run `fg` to resume.\n", .{}) catch {};
                        raw_mode.disable();
                        repl_suspend_mod.raiseStop();
                        const resumed = repl_suspend_mod.waitForContinue();
                        raw_mode.enable();
                        // POSIX discards a stop signal sent to an orphaned
                        // process group, so "Suspended" can be a lie: nothing
                        // stopped, there is no shell in the foreground, and
                        // `fg` is not available to anyone. Say so and carry
                        // on at the prompt rather than sit in a suspension
                        // that never happened. See repl_suspend.zig.
                        if (resumed == .no_job_control) {
                            writer.print("cannot suspend: this session has no job control, so nothing stopped it. Back at the prompt.\n", .{}) catch {};
                            setHint(&input_hint_buf, &input_hint_len, "cannot suspend: no job control");
                        }
                        if (was_fullscreen) {
                            enterAltScreen(writer) catch {};
                            fullscreen_active = true;
                        }
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .command_palette => {
                        options.shortcuts_panel_visible = false;
                        try runCommandPaletteUi(
                            allocator,
                            writer,
                            &transcript,
                            &input_buf,
                            &input_cursor,
                            &prompt_history,
                            &prompt_undo,
                            &input_hint_buf,
                            &input_hint_len,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            &scroll_offset,
                            mode,
                            &options,
                            handler,
                            original_status_approval_mode,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .session_switcher => {
                        options.shortcuts_panel_visible = false;
                        try runSessionSwitcherUi(
                            allocator,
                            writer,
                            &transcript,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            scroll_offset,
                            mode,
                            options,
                            handler,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .model_picker => {
                        try runModelPickerUi(
                            allocator,
                            writer,
                            &transcript,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            scroll_offset,
                            mode,
                            options,
                            handler,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .theme_picker => {
                        try runThemePickerUi(
                            allocator,
                            writer,
                            &transcript,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            scroll_offset,
                            mode,
                            &options,
                            handler,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .runtime_panel => {
                        options.shortcuts_panel_visible = false;
                        try runRuntimePanelUi(
                            allocator,
                            writer,
                            &transcript,
                            &input_buf,
                            &input_cursor,
                            &prompt_history,
                            &prompt_undo,
                            &input_hint_buf,
                            &input_hint_len,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            &scroll_offset,
                            mode,
                            &options,
                            handler,
                            original_status_approval_mode,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .density_toggle => {
                        try runDensityToggleUi(
                            allocator,
                            writer,
                            &transcript,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            scroll_offset,
                            mode,
                            &options,
                            handler,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .fast_toggle => {
                        try runFastToggleUi(
                            allocator,
                            writer,
                            &transcript,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            scroll_offset,
                            mode,
                            options,
                            handler,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .thinking_toggle => {
                        try runThinkingToggleDialogUi(
                            allocator,
                            &input_hint_buf,
                            &input_hint_len,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            &options,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .toggle_transcript => {
                        // "Ctrl+O | Toggle transcript viewer | Shows
                        // detailed tool usage and execution." It used to
                        // flip `show_transcript`, which HIDES the
                        // transcript -- the opposite of the documented
                        // meaning, and it left the card's own "... +42 lines
                        // (ctrl+o to expand)" offer with nothing behind it.
                        //
                        // Ctrl+O is "show me more", in two steps: a hidden
                        // transcript comes back first (that is what the hint
                        // on the hidden state promises), and once it is
                        // visible the key expands the untruncated tool
                        // output under it and takes it away again.
                        if (!options.show_transcript) {
                            options.show_transcript = true;
                            setHint(&input_hint_buf, &input_hint_len, "transcript restored");
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        if (!expanded_detail.isEmpty()) {
                            _ = transcript.removeSpan(allocator, &expanded_detail);
                            scroll_offset = 0;
                            setHint(&input_hint_buf, &input_hint_len, "tool detail hidden (Ctrl+O to expand)");
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        const details = repl_tool_detail_mod.items();
                        if (details.len == 0) {
                            setHint(&input_hint_buf, &input_hint_len, "no tool output to expand yet");
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        // The block is named by where it lands, not by how
                        // much longer the transcript got: a transcript at
                        // `transcript_max_lines` evicts one line from the
                        // front for every line appended, so the difference
                        // between two lengths is zero and the collapse would
                        // take back nothing. See `UiTranscript.LineSpan`.
                        const detail_start = transcript.end();
                        for (details) |entry| {
                            var head_buf: [320]u8 = undefined;
                            const head = std.fmt.bufPrint(&head_buf, "detail: {s}", .{entry.label}) catch "detail:";
                            transcript.appendLine(allocator, head) catch {};
                            transcript.appendText(allocator, entry.text) catch {};
                        }
                        expanded_detail = .{ .start = detail_start, .end = transcript.end() };
                        scroll_offset = 0;
                        setHint(&input_hint_buf, &input_hint_len, "tool detail shown (Ctrl+O to collapse)");
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .toggle_todos => {
                        try runTodoOverlayUi(
                            allocator,
                            &input_hint_buf,
                            &input_hint_len,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            handler,
                            options,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .transcript_view => {
                        try runTranscriptOverlayUi(
                            allocator,
                            &transcript,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            options,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .toggle_brief => {
                        try runBriefToggleUi(
                            allocator,
                            writer,
                            &transcript,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            scroll_offset,
                            mode,
                            &options,
                            handler,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .message_actions => {
                        try runMessageActionsUi(
                            allocator,
                            writer,
                            &transcript,
                            &input_buf,
                            &input_cursor,
                            &prompt_undo,
                            &input_hint_buf,
                            &input_hint_len,
                            &runtime_hint_buf,
                            &runtime_hint_len,
                            scroll_offset,
                            mode,
                            options,
                        );
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .image_paste => {
                        const maybe_path = repl_image_paste_mod.pasteClipboardImageToTempFile(allocator) catch |err| {
                            var err_buf: [160]u8 = undefined;
                            const msg = std.fmt.bufPrint(&err_buf, "image paste failed: {s}", .{@errorName(err)}) catch "image paste failed";
                            setHint(&input_hint_buf, &input_hint_len, msg);
                            pushPromptNotice(&prompt_notifications, "Image paste failed", @errorName(err), "image", .plain);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        };

                        if (maybe_path) |path| {
                            defer allocator.free(path);
                            try insertPromptAttachmentToken(
                                allocator,
                                &input_buf,
                                &input_cursor,
                                &prompt_attachments,
                                .image,
                                path,
                            );

                            var hint_buf: [192]u8 = undefined;
                            const hint = std.fmt.bufPrint(
                                &hint_buf,
                                "image pasted: {s}",
                                .{std.fs.path.basename(path)},
                            ) catch "image pasted";
                            setHint(&input_hint_buf, &input_hint_len, hint);
                            pushPromptNotice(&prompt_notifications, "Image pasted", std.fs.path.basename(path), "image", .plain);
                        } else {
                            setHint(&input_hint_buf, &input_hint_len, "no image found in clipboard");
                            pushPromptNotice(&prompt_notifications, "Clipboard image", "no image found in clipboard", "image", .plain);
                        }

                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .stash_toggle => {
                        const trimmed = std.mem.trim(u8, input_buf.items(), " \t\r\n");
                        if (trimmed.len == 0) {
                            if (stashed_prompt) |stash| {
                                try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                                defer {
                                    var tmp = stash;
                                    tmp.deinit(allocator);
                                    stashed_prompt = null;
                                }
                                try replaceInput(&input_buf, stash.text);
                                input_cursor = @min(stash.cursor, input_buf.items().len);
                                clearHint(&runtime_hint_len);
                                setHint(&input_hint_buf, &input_hint_len, "stashed prompt restored");
                                pushPromptNotice(&prompt_notifications, "Stash restored", "restored the stashed draft into the composer", "stash", .plain);
                            } else {
                                setHint(&input_hint_buf, &input_hint_len, "no stashed prompt");
                                pushPromptNotice(&prompt_notifications, "Stash empty", "no stashed draft is available", "stash", .plain);
                            }
                        } else {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            // Dupe before dropping the old stash: the `defer`
                            // on `stashed_prompt` deinit-ed it again if this
                            // allocation failed after the deinit.
                            const stash_text = try allocator.dupe(u8, input_buf.items());
                            if (stashed_prompt) |*stash| stash.deinit(allocator);
                            stashed_prompt = .{
                                .text = stash_text,
                                .cursor = input_cursor,
                            };
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            queued_prompt_restored_draft = false;
                            prompt_history.resetBrowse(allocator);
                            clearHint(&runtime_hint_len);
                            setHint(&input_hint_buf, &input_hint_len, "prompt stashed (Ctrl+S to restore)");
                            pushPromptNotice(&prompt_notifications, "Prompt stashed", "Ctrl+S restores the stashed draft", "stash", .plain);
                        }
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .undo_edit => {
                        if (try prompt_undo.restore(allocator, &input_buf, &input_cursor)) {
                            prompt_history.resetBrowse(allocator);
                            clearHint(&runtime_hint_len);
                            setHint(&input_hint_buf, &input_hint_len, "edit undone");
                        } else {
                            setHint(&input_hint_buf, &input_hint_len, "nothing to undo");
                        }
                        syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .history_prev => {
                        if (vim_state.enabled and vim_state.mode == .normal) {
                            _ = try vim_state.handleNormalKey(&input_buf, &input_cursor, 'k');
                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        if (reference_suggestion_count > 1) {
                            if (reference_suggestion_selection > 0) {
                                reference_suggestion_selection -= 1;
                            }
                            reference_suggestion_selection_touched = true;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (slash_suggestion_count > 1) {
                            if (slash_suggestion_selection > 0) {
                                slash_suggestion_selection -= 1;
                            }
                            slash_suggestion_selection_touched = true;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (input_buf.items().len == 0 and starter_suggestions.count > 1 and starter_suggestion_selection > 0) {
                            starter_suggestion_selection -= 1;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (input_buf.items().len == 0 and options.prompt_strip_items.len > 0) {
                            prompt_surface_selection = previousPromptStripIndex(options.prompt_strip_items, prompt_surface_selection);
                            if (prompt_surface_selection != null) continue;
                        }
                        if (movePromptCursorVertical(options.prompt_label, input_buf.items(), &input_cursor, terminalCols(), .up)) {
                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        // NOT the place for the documented "Press `Up` from
                        // the first line of the input box to take back the
                        // queued messages and commands". That lives in
                        // `SpinnerState.takeBackQueuedPromptsLocked`, answered
                        // from the spinner's own key poll. Two reasons, both
                        // load-bearing, recorded here so nobody moves it back:
                        //
                        //   * a message queued MID-TURN never reaches this
                        //     loop. The composer is blocked inside
                        //     `handler.call` for the whole turn and the only
                        //     keyboard reader then is the spinner's poll, so
                        //     the entry lives in `SpinnerState.prompt_queue`
                        //     (repl_spinner.zig) and Up has to be answered
                        //     there;
                        //   * `queued_prompt`, the composer-side slot, is
                        //     drained at the TOP of every iteration -- either
                        //     restored to the editor or submitted -- so it is
                        //     always null by the time a key is read here. A
                        //     take-back keyed off it cannot fire.
                        if (prompt_history.entries.items.len > 0 and prompt_history.browse_index < prompt_history.entries.items.len) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                        }
                        if (try prompt_history.recallPrev(allocator, &input_buf, &input_cursor, &prompt_attachments)) {
                            clearHint(&input_hint_len);
                        }
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .history_next => {
                        if (vim_state.enabled and vim_state.mode == .normal) {
                            _ = try vim_state.handleNormalKey(&input_buf, &input_cursor, 'j');
                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        if (reference_suggestion_count > 1) {
                            if (reference_suggestion_selection + 1 < reference_suggestion_count) {
                                reference_suggestion_selection += 1;
                            }
                            reference_suggestion_selection_touched = true;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (slash_suggestion_count > 1) {
                            if (slash_suggestion_selection + 1 < slash_suggestion_count) {
                                slash_suggestion_selection += 1;
                            }
                            slash_suggestion_selection_touched = true;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (input_buf.items().len == 0 and starter_suggestions.count > 1 and starter_suggestion_selection + 1 < starter_suggestions.count) {
                            starter_suggestion_selection += 1;
                            clearHint(&input_hint_len);
                            continue;
                        }
                        if (input_buf.items().len == 0 and options.prompt_strip_items.len > 0) {
                            prompt_surface_selection = nextPromptStripIndex(options.prompt_strip_items, prompt_surface_selection);
                            if (prompt_surface_selection != null) continue;
                        }
                        if (movePromptCursorVertical(options.prompt_label, input_buf.items(), &input_cursor, terminalCols(), .down)) {
                            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            continue;
                        }
                        if (prompt_history.browse_index > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                        }
                        if (try prompt_history.recallNext(allocator, &input_buf, &input_cursor, &prompt_attachments)) {
                            clearHint(&input_hint_len);
                        }
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        continue;
                    },
                    .scroll_up, .mouse_scroll_up => {
                        if (!options.show_transcript) {
                            setHint(&input_hint_buf, &input_hint_len, "transcript hidden (Ctrl+O to expand)");
                            continue;
                        }
                        const old_offset = scroll_offset;
                        const step = if (ev == .mouse_scroll_up) MOUSE_WHEEL_SCROLL_ROWS else 1;
                        scroll_offset = @min(scroll_offset + step, max_off);
                        if (scroll_offset != old_offset) {
                            try renderPromptFrame(writer, &transcript, input_buf.items(), input_cursor, scroll_offset, merged_hint, slash_suggestion_selection, mode, options);
                            prompt_frame_current = true;
                        }
                        continue;
                    },
                    .scroll_down, .mouse_scroll_down => {
                        if (!options.show_transcript) {
                            setHint(&input_hint_buf, &input_hint_len, "transcript hidden (Ctrl+O to expand)");
                            continue;
                        }
                        const old_offset = scroll_offset;
                        const step = if (ev == .mouse_scroll_down) MOUSE_WHEEL_SCROLL_ROWS else 1;
                        scroll_offset = if (scroll_offset > step) scroll_offset - step else 0;
                        if (scroll_offset != old_offset) {
                            try renderPromptFrame(writer, &transcript, input_buf.items(), input_cursor, scroll_offset, merged_hint, slash_suggestion_selection, mode, options);
                            prompt_frame_current = true;
                        }
                        continue;
                    },
                    .page_up => {
                        if (!options.show_transcript) {
                            setHint(&input_hint_buf, &input_hint_len, "transcript hidden (Ctrl+O to expand)");
                            continue;
                        }
                        const jump = transcriptWindowRows(rows, options);
                        const old_offset = scroll_offset;
                        scroll_offset = @min(scroll_offset + jump, max_off);
                        if (scroll_offset != old_offset) {
                            try renderPromptFrame(writer, &transcript, input_buf.items(), input_cursor, scroll_offset, merged_hint, slash_suggestion_selection, mode, options);
                            prompt_frame_current = true;
                        }
                        continue;
                    },
                    .page_down => {
                        if (!options.show_transcript) {
                            setHint(&input_hint_buf, &input_hint_len, "transcript hidden (Ctrl+O to expand)");
                            continue;
                        }
                        const jump = transcriptWindowRows(rows, options);
                        const old_offset = scroll_offset;
                        scroll_offset = if (scroll_offset > jump) scroll_offset - jump else 0;
                        if (scroll_offset != old_offset) {
                            try renderPromptFrame(writer, &transcript, input_buf.items(), input_cursor, scroll_offset, merged_hint, slash_suggestion_selection, mode, options);
                            prompt_frame_current = true;
                        }
                        continue;
                    },
                    .jump_top => {
                        if (!options.show_transcript) {
                            setHint(&input_hint_buf, &input_hint_len, "transcript hidden (Ctrl+O to expand)");
                            continue;
                        }
                        const old_offset = scroll_offset;
                        scroll_offset = max_off;
                        if (scroll_offset != old_offset) {
                            try renderPromptFrame(writer, &transcript, input_buf.items(), input_cursor, scroll_offset, merged_hint, slash_suggestion_selection, mode, options);
                            prompt_frame_current = true;
                        }
                        continue;
                    },
                    .jump_bottom => {
                        if (!options.show_transcript) {
                            setHint(&input_hint_buf, &input_hint_len, "transcript hidden (Ctrl+O to expand)");
                            continue;
                        }
                        const old_offset = scroll_offset;
                        scroll_offset = 0;
                        if (scroll_offset != old_offset) {
                            try renderPromptFrame(writer, &transcript, input_buf.items(), input_cursor, scroll_offset, merged_hint, slash_suggestion_selection, mode, options);
                            prompt_frame_current = true;
                        }
                        continue;
                    },
                    .bound_command => {
                        const command_name = repl_input_mod.takeLastBoundCommand() orelse {
                            resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                            resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                            continue;
                        };
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        interrupt_count = 0;
                        owned_line = try std.fmt.allocPrint(allocator, "/{s}", .{command_name});
                        break;
                    },
                    .submit => {
                        if (reference_suggestion_selection_touched and reference_suggestion_count > 0) {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            if (try acceptSelectedReferenceSuggestion(&input_buf, &input_cursor, &reference_suggestions, reference_suggestion_selection)) {
                                prompt_history.resetBrowse(allocator);
                                clearHint(&input_hint_len);
                                resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                continue;
                            }
                        }
                        if (slash_suggestion_selection_touched and slash_suggestion_count > 0) {
                            if (slash_suggestion_selection < command_suggestions.visible().len) {
                                const suggestion = command_suggestions.visible()[slash_suggestion_selection];
                                if (!std.mem.eql(u8, input_buf.items(), suggestion.text)) {
                                    try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                                }
                            }
                            if (try acceptSelectedCommandSuggestion(&input_buf, &input_cursor, &command_suggestions, slash_suggestion_selection)) {
                                prompt_history.resetBrowse(allocator);
                                clearHint(&input_hint_len);
                                resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                                continue;
                            }
                        }
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        resetReferenceSuggestionSelection(&reference_suggestion_selection, &reference_suggestion_selection_touched);
                        interrupt_count = 0;
                        // Backslash+Enter inserts newline (works in all terminals)
                        if (input_buf.items().len > 0 and input_buf.items()[input_buf.items().len - 1] == '\\') {
                            try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                            input_buf.items()[input_buf.items().len - 1] = '\n';
                            continue;
                        }
                        const compiled_prompt = try compilePromptForSubmit(allocator, input_buf.items(), &prompt_attachments);
                        defer allocator.free(compiled_prompt);
                        // The allocating sanitizer, not the fixed-buffer one:
                        // this is the prompt that is about to be SENT, and the
                        // 16 KiB buffer truncated a large pasted block with
                        // nothing said about it.
                        const line = try repl_spinner_mod.sanitizePromptTextAlloc(allocator, compiled_prompt);
                        defer allocator.free(line);
                        // Exact-match removals (PRD #534 P9b): intercept removed
                        // commands here, BEFORE any inline handler below, so the
                        // removed_commands list is the true single source of
                        // truth (some commands like /mode are handled inline and
                        // would otherwise bypass the dispatcher's removal guard).
                        if (removed_commands.isRemoved(line)) {
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            // Which command, and what to do instead.
                            var unknown_buf: [160]u8 = undefined;
                            setHint(&input_hint_buf, &input_hint_len, unknownCommandNotice(&unknown_buf, line));
                            continue;
                        }
                        if (std.mem.eql(u8, line, "/transcript")) {
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            try runTranscriptOverlayUi(
                                allocator,
                                &transcript,
                                &runtime_hint_buf,
                                &runtime_hint_len,
                                options,
                            );
                            continue;
                        }
                        if (std.mem.eql(u8, line, "/open") or std.mem.eql(u8, line, "/quick-open")) {
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            try runQuickOpenUi(
                                allocator,
                                writer,
                                &transcript,
                                &input_buf,
                                &input_cursor,
                                &prompt_history,
                                &prompt_undo,
                                &input_hint_buf,
                                &input_hint_len,
                                &runtime_hint_buf,
                                &runtime_hint_len,
                                &scroll_offset,
                                mode,
                                options,
                            );
                            continue;
                        }
                        if (std.mem.eql(u8, line, "/tasks") or std.mem.eql(u8, line, "/bashes")) {
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            try runTasksOverlayUi(
                                allocator,
                                &input_hint_buf,
                                &input_hint_len,
                                &runtime_hint_buf,
                                &runtime_hint_len,
                                handler,
                                options,
                            );
                            continue;
                        }
                        if (std.mem.eql(u8, line, "/teams")) {
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            try runTeamsOverlayUi(
                                allocator,
                                &input_hint_buf,
                                &input_hint_len,
                                &runtime_hint_buf,
                                &runtime_hint_len,
                                handler,
                                options,
                            );
                            continue;
                        }
                        if (std.mem.eql(u8, line, "/bridge")) {
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            try runBridgeOverlayUi(
                                allocator,
                                &input_hint_buf,
                                &input_hint_len,
                                &runtime_hint_buf,
                                &runtime_hint_len,
                                handler,
                                options,
                            );
                            continue;
                        }
                        if (std.mem.eql(u8, line, "/theme")) {
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            try runThemePickerUi(
                                allocator,
                                writer,
                                &transcript,
                                &runtime_hint_buf,
                                &runtime_hint_len,
                                scroll_offset,
                                mode,
                                &options,
                                handler,
                            );
                            continue;
                        }
                        const accepted_prompt_suggestion = options.prompt_suggestion;
                        input_buf.clearRetainingCapacity();
                        input_cursor = 0;
                        prompt_history.resetBrowse(allocator);
                        if (line.len == 0) {
                            if (accepted_prompt_suggestion.len == 0) continue;
                            owned_line = try allocator.dupe(u8, accepted_prompt_suggestion);
                        } else {
                            owned_line = try allocator.dupe(u8, line);
                        }
                        break;
                    },
                    .eof => {
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        switch (eofActionFor(input_buf.items().len, eof_pending_since_ms, clock.nowMillis())) {
                            .delete_forward => {
                                eof_pending_since_ms = null;
                                clearHint(&input_hint_len);
                                prompt_surface_selection = null;
                                if (input_cursor < input_buf.items().len) {
                                    try prompt_undo.snapshot(allocator, input_buf.items(), input_cursor);
                                    // An attachment chip goes whole, the way
                                    // Backspace removes one: half a
                                    // `<@paste:1>` token is not a character.
                                    const end = blk: {
                                        if (repl_attachments_mod.tokenAt(input_buf.items(), input_cursor)) |token| {
                                            if (token.start == input_cursor) break :blk token.end;
                                        }
                                        const rest = input_buf.items()[input_cursor..];
                                        const width = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
                                        break :blk @min(input_cursor + width, input_buf.items().len);
                                    };
                                    try replaceInputRange(&input_buf, &input_cursor, input_cursor, end, "");
                                    input_cursor = @min(input_cursor, input_buf.items().len);
                                    prompt_history.resetBrowse(allocator);
                                }
                                continue;
                            },
                            .confirm => {
                                eof_pending_since_ms = clock.nowMillis();
                                setHint(&input_hint_buf, &input_hint_len, "press ctrl+d again to exit");
                                continue;
                            },
                            .exit => {
                                eof_pending_since_ms = null;
                                clearHint(&input_hint_len);
                                if (fullscreen_active) {
                                    fullscreen_active = false;
                                    raw_mode.disable();
                                    try leaveAltScreen(writer);
                                }
                                try writer.writeAll("\nexiting\n");
                                return;
                            },
                        }
                    },
                    .interrupt => {
                        clearHint(&input_hint_len);
                        resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                        eof_pending_since_ms = null;
                        // If there's input text, first Ctrl+C clears it
                        if (input_buf.items().len > 0) {
                            input_buf.clearRetainingCapacity();
                            input_cursor = 0;
                            prompt_history.resetBrowse(allocator);
                            // Still count toward exit
                        }
                        const now = clock.nowSeconds();
                        // Reset counter if more than 3 seconds since last interrupt
                        if (now - last_interrupt_ts > 3) interrupt_count = 0;
                        interrupt_count += 1;
                        last_interrupt_ts = now;

                        if (interrupt_count >= 3) {
                            if (fullscreen_active) {
                                fullscreen_active = false;
                                raw_mode.disable();
                                try leaveAltScreen(writer);
                            }
                            try writer.writeAll("\nexiting\n");
                            return;
                        } else if (interrupt_count == 2) {
                            setHint(&input_hint_buf, &input_hint_len, "press ctrl+c again to exit");
                            continue;
                        } else {
                            setHint(&input_hint_buf, &input_hint_len, "press ctrl+c twice more to exit");
                            continue;
                        }
                    },
                }
            }
        } else {
            // The prompt goes one blank row under whatever came before it.
            repl_inline_mod.beginBlock();
            var prompt_buf: [96]u8 = undefined;
            var prompt_w = std.Io.Writer.fixed(&prompt_buf);
            try repl_render_mod.writeInlinePrompt(&prompt_w, options.prompt_label, options);
            const read = try repl_inline_mod.readLine(writer, &line_buf, .{
                .painted = prompt_w.buffered(),
                .cells = 2,
                // A pending ctrl+c / ctrl+d answer, else the composer's
                // placeholder.
                .hint = if (input_hint_len > 0) input_hint_buf[0..input_hint_len] else repl_render_mod.PROMPT_PLACEHOLDER,
                .color = shouldStyle(options),
            }, input_buf.items());
            // What was typed ahead during the last turn is in the draft now.
            input_buf.clearRetainingCapacity();
            input_cursor = 0;
            switch (read) {
                .line => {
                    clearHint(&input_hint_len);
                    eof_pending_since_ms = null;
                },
                .interrupt => {
                    // The same presses as the fullscreen composer: the draft
                    // goes, and the third press within three seconds exits.
                    eof_pending_since_ms = null;
                    const now = clock.nowSeconds();
                    if (now - last_interrupt_ts > 3) interrupt_count = 0;
                    interrupt_count += 1;
                    last_interrupt_ts = now;
                    if (interrupt_count >= 3) {
                        try writer.writeAll("exiting\n");
                        return;
                    }
                    setHint(&input_hint_buf, &input_hint_len, if (interrupt_count == 2) "press ctrl+c again to exit" else "press ctrl+c twice more to exit");
                    continue;
                },
                .eof => {
                    // The end of piped input ends the session; ctrl+d on an
                    // empty prompt asks once, as the fullscreen one does.
                    if (std.c.isatty(std.Io.File.stdin().handle) == 0) return;
                    switch (eofActionFor(0, eof_pending_since_ms, clock.nowMillis())) {
                        .exit => {
                            try writer.writeAll("exiting\n");
                            return;
                        },
                        else => {
                            eof_pending_since_ms = clock.nowMillis();
                            setHint(&input_hint_buf, &input_hint_len, "press ctrl+d again to exit");
                            continue;
                        },
                    }
                },
            }

            const raw_line = std.mem.trim(u8, line_buf.items(), " \t\r\n");
            var line_clean_buf: [4096]u8 = undefined;
            const line = sanitizeText(raw_line, line_clean_buf[0..]);
            if (line.len == 0) continue;
            owned_line = try allocator.dupe(u8, line);
            try rewriteInlineEcho(writer, std.mem.trimEnd(u8, line_buf.items(), "\r\n"), line, options);
        }

        var line = owned_line.?;
        // The idle composer's notice does not outlive the prompt it was for.
        options.status_notice = "";
        var synthetic_prompt: ?[]u8 = null;
        defer if (synthetic_prompt) |p| allocator.free(p);

        if (!transformed_from_command) {
            submitted_prompt_count += 1;
            try prompt_history.append(allocator, line);
            prompt_history.resetBrowse(allocator);
            repl_history_mod.appendPrompt(allocator, options.status_workspace, line);
            task_strip_notifications.clear();
            queued_prompt_restored_draft = false;
            // Mirror the reference's REPL.tsx per-submit call to
            // maybeMarkProjectOnboardingComplete: once the project's
            // instruction file exists, stamp completion so the first-run
            // nudge stays hidden for good. Best-effort + cached (no-op once
            // already marked), so it is cheap to call on every submit.
            if (options.status_workspace.len > 0) {
                onboarding_mod.maybeMarkComplete(allocator, options.status_workspace);
            }
        }

        // Collapse any Ctrl+O expansion before the turn writes under it, in
        // either render mode -- the key appends in both. Dropping the span
        // without dropping the lines used to leave the detail stranded in the
        // middle of the transcript, where every later press appended another
        // full copy of the whole detail store on top of it.
        _ = transcript.removeSpan(allocator, &expanded_detail);

        if (use_fullscreen) {
            setHint(&runtime_hint_buf, &runtime_hint_len, "running: processing turn");
            scroll_offset = 0;
            // First-input handoff: the legacy welcome card (cheat-sheet,
            // safety row, starter tip) takes ~25 rows, so it is dropped
            // once the user commits to a prompt. The brand banner is the
            // transcript's first zone -- three rows, shown once at the
            // top -- and stays; it scrolls away like everything else.
            if (welcome_active) {
                if (options.legacy_banner) transcript.clear(allocator);
                welcome_active = false;
            }
            if (transformed_from_command and options.yolo_mode and std.mem.startsWith(u8, line, "Execute the approved implementation plan now.")) {
                synthetic_prompt = try std.fmt.allocPrint(allocator, "{s} [yolo] auto-approved plan -> executing", .{options.prompt_label});
                try transcript.appendLine(allocator, synthetic_prompt.?);
            } else if (transformed_from_command and std.mem.startsWith(u8, line, "Execute the approved implementation plan now.")) {
                // The request carries the whole plan; the transcript has
                // just shown it, so the user bar says what was asked.
                try appendInputLine(allocator, &transcript, options.prompt_label, "Carry out the approved plan", options.ui_legacy_transcript);
            } else {
                try appendInputLine(allocator, &transcript, options.prompt_label, line, options.ui_legacy_transcript);
            }
            try renderFullScreen(writer, &transcript, false, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
        }

        // commands-12: `/background` (alias `/bg`) sends this session
        // detached and frees the terminal, matching the reference's
        // local-jsx command of the same name. Dispatched through the normal
        // command callback (repl_commands_parity.zig actually spawns the
        // detached re-`--resume`'d process and builds the pid/logs/kill
        // hint), then this REPL loop tears down exactly like `/exit` --
        // minus the worktree-cleanup prompt and goodbye line, which are
        // `/exit`-specific and not relevant to a session that keeps running.
        if (std.mem.eql(u8, line, "/background") or std.mem.startsWith(u8, line, "/background ") or
            std.mem.eql(u8, line, "/bg") or std.mem.startsWith(u8, line, "/bg "))
        {
            if (handler.command) |cmd_cb| {
                const maybe_output = cmd_cb(handler.ctx, allocator, line) catch |err| {
                    try writer.print("error: {s}\n", .{@errorName(err)});
                    continue;
                };
                defer if (maybe_output) |output| allocator.free(output);
                if (use_fullscreen) {
                    fullscreen_active = false;
                    raw_mode.disable();
                }
                // commands-12 fix: leave the alt screen BEFORE printing the
                // pid/logs/kill hint, matching /exit's own convention just
                // below -- see `writeAltScreenThenOutput`'s doc comment for
                // why the previous (output-then-leave) order silently
                // dropped the hint.
                try writeAltScreenThenOutput(writer, use_fullscreen, maybe_output);
                return;
            }
            if (use_fullscreen) {
                fullscreen_active = false;
                raw_mode.disable();
                try leaveAltScreen(writer);
            }
            return;
        }

        if (std.mem.eql(u8, line, "/exit") or std.mem.eql(u8, line, "/quit")) {
            // ExitFlow.tsx WorktreeExitDialog branch: when the session is
            // running inside a zcode-managed worktree, offer to clean it up
            // before quitting. Only interactive (fullscreen) sessions can show
            // the Select overlay; piped/-p sessions skip it. Run the prompt
            // while raw mode is still active so it can read keys.
            const exit_cwd = options.status_workspace;
            if (use_fullscreen and inManagedWorktree(exit_cwd)) {
                const choices = [_][]const u8{ "Leave worktree as-is", "Remove this worktree", "Cancel" };
                const choice = try repl_overlay_mod.runAskUserOverlayLoop(
                    allocator,
                    "You are inside a zcode worktree. Remove it on exit?",
                    &choices,
                    options.bottom_margin_rows,
                );
                defer allocator.free(choice);
                if (std.mem.eql(u8, choice, "Cancel")) {
                    // Stay in the REPL; abandon the exit.
                    resetSlashSuggestionSelection(&slash_suggestion_selection, &slash_suggestion_selection_touched);
                    continue;
                }
                if (std.mem.eql(u8, choice, "Remove this worktree")) {
                    // Best-effort cleanup. removeWorktree shells out to
                    // `git worktree remove --force` from the parent checkout.
                    // The repo root sits at the parent of `.zcode/worktrees`,
                    // so trim cwd back to the segment before `/.zcode/`.
                    const marker = "/.zcode/worktrees/";
                    const repo_cwd = if (std.mem.indexOf(u8, exit_cwd, marker)) |pos|
                        exit_cwd[0..pos]
                    else
                        exit_cwd;
                    agent_isolation_mod.removeWorktree(allocator, repo_cwd, exit_cwd);
                }
            }
            if (use_fullscreen) {
                fullscreen_active = false;
                raw_mode.disable();
                try leaveAltScreen(writer);
            }
            try writer.print("{s}\n", .{randomGoodbye()});
            return;
        }

        if (std.mem.eql(u8, line, "/help") or std.mem.eql(u8, line, "/help overview")) {
            // commands-06: the bare /help overview also enumerates the user's
            // custom commands and skills so they are discoverable without first
            // running /help commands. status_workspace is the workspace root.
            const help_cwd = if (options.status_workspace.len > 0) options.status_workspace else ".";
            if (use_fullscreen and !options.ui_legacy_transcript) {
                // r4-help-01: HelpV2.tsx's tabbed dialog ("<product>
                // v<version>" title, general | commands | custom-commands
                // tabs) instead of a flat ~100-row dump appended to the
                // scrolling transcript. `ui_legacy_transcript = true`
                // keeps the old flat dump reachable below.
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const arena_alloc = arena.allocator();
                const command_lines = repl_help_mod.buildHelpOverlayCommandLines(arena_alloc) catch &[_]repl_help_mod.HelpOverlayLine{};
                const custom_lines = repl_help_mod.buildHelpOverlayCustomLines(arena_alloc, help_cwd) catch &[_]repl_help_mod.HelpOverlayLine{};
                const help_data = repl_overlay_mod.HelpOverlayData{
                    .app_name = "zcode",
                    .app_version = options.app_version,
                    .general_lines = repl_help_mod.helpOverlayGeneralLines(),
                    .command_lines = command_lines,
                    .custom_lines = custom_lines,
                };
                // The panel takes the composer's place under the transcript,
                // which shows the /help just submitted.
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                repl_overlay_mod.runHelpOverlayLoop(help_data, options.bottom_margin_rows, options.keybindings) catch {};
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else if (use_fullscreen) {
                var help_buf = std_io.StringBuilder.init(allocator);
                defer help_buf.deinit();
                try repl_help_mod.writeOverviewScreen(help_buf.writer(), false);
                _ = try repl_help_mod.writeDynamicCommandsSection(help_buf.writer(), allocator, help_cwd, false);
                try appendTranscriptSectionText(allocator, &transcript, "Help", help_buf.items());
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                // Inline view: the same groups, laid out for this terminal's
                // width (a 50-column terminal wraps every description under
                // its column instead of mid-word at the edge).
                try repl_help_mod.writeInlineHelp(writer, allocator, help_cwd, shouldStyle(options), terminalCols());
            }
            continue;
        }

        if (std.mem.eql(u8, line, "/help keys")) {
            if (use_fullscreen) {
                const help_plain = try repl_help_mod.buildKeysPlaintext(allocator);
                defer allocator.free(help_plain);
                try appendTranscriptSectionText(allocator, &transcript, "Help Keys", help_plain);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try repl_help_mod.writeKeysScreen(writer, shouldStyle(options));
            }
            continue;
        }

        if (std.mem.eql(u8, line, "/help commands")) {
            // commands-06: surface the live registry (built-in + custom + skill)
            // by appending the user's workspace/user custom commands and skills.
            // status_workspace is the workspace root (matches runtime.cwd).
            const help_cwd = if (options.status_workspace.len > 0) options.status_workspace else ".";
            if (use_fullscreen) {
                const help_plain = try repl_help_mod.buildPlaintextWithDynamic(allocator, help_cwd);
                defer allocator.free(help_plain);
                try appendTranscriptSectionText(allocator, &transcript, "Help Commands", help_plain);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try repl_help_mod.writeHelpScreenWithDynamic(writer, allocator, help_cwd, shouldStyle(options));
            }
            continue;
        }

        // commands-37: /help all -- the same catalog, but also including the
        // zcode-only extras (and non-canonical spellings) the default
        // catalog above hides. Every one of them still dispatches normally;
        // this only restores their listing.
        if (std.mem.eql(u8, line, "/help all")) {
            const help_cwd = if (options.status_workspace.len > 0) options.status_workspace else ".";
            if (use_fullscreen) {
                const help_plain = try repl_help_mod.buildPlaintextWithDynamicAll(allocator, help_cwd);
                defer allocator.free(help_plain);
                try appendTranscriptSectionText(allocator, &transcript, "Help Commands (all)", help_plain);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try repl_help_mod.writeHelpScreenWithDynamicAll(writer, allocator, help_cwd, shouldStyle(options));
            }
            continue;
        }

        if (std.mem.eql(u8, line, "/!") or std.mem.startsWith(u8, line, "/! ")) {
            const shell_command = std.mem.trim(u8, line[2..], " \t");
            if (shell_command.len == 0) {
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, "usage: /! <interactive shell command>");
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.writeAll("usage: /! <interactive shell command>\n");
                }
                continue;
            }

            const summary = try runInteractiveShellCommandUi(
                allocator,
                writer,
                &raw_mode,
                &fullscreen_active,
                handler,
                options,
                shell_command,
            );
            defer allocator.free(summary);

            if (use_fullscreen) {
                try appendTranscriptSectionText(allocator, &transcript, "Interactive Shell", summary);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try writeInlineNotice(allocator, writer, summary, options);
            }
            continue;
        }

        // misc-utils-13: bare `!<cmd>` bash input fast-path. Runs the command
        // with the sandbox disabled (full access, like the reference's
        // dangerouslyDisableSandbox), prints the captured output, and folds a
        // synthetic <bash-input>/<bash-stdout>/<bash-stderr> block into the
        // transcript so the model sees it as user-originated context. The
        // `/!` slash form above is unaffected -- this is purely additive.
        //
        // bench tui `shell-mode-output-gets-a-reply-by-default`: whether a
        // turn follows is now the documented `respondToBashCommands`
        // decision, not a constant. The docs' default is that one does --
        // "Claude responds to the command output automatically once it lands
        // in the transcript, so you can run `! npm test` and get an
        // explanation of the failures without a second prompt" -- and only
        // `respondToBashCommands: false` means "add the output to context
        // without a response instead". This path used to take the `false`
        // branch unconditionally, so a `!` command was never answered at all
        // and the setting's documented default was unreachable.
        if (line.len >= 2 and line[0] == '!' and line[1] != '!') {
            const bash_command = std.mem.trim(u8, line[1..], " \t");
            if (bash_command.len == 0) {
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, "usage: !<bash command>");
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writeInlineNotice(allocator, writer, "usage: !<bash command>", options);
                }
                continue;
            }

            const bash_cwd = blk: {
                if (handler.command) |cmd_cb| {
                    if (try cmd_cb(handler.ctx, allocator, "__shell_cwd")) |value| break :blk value;
                }
                break :blk try allocator.dupe(u8, if (options.status_workspace.len > 0) options.status_workspace else ".");
            };
            defer allocator.free(bash_cwd);

            if (!use_fullscreen) {
                // Inline, the output streams under the call's own row, the
                // `● Bash(cmd)` row a shell call the model made gets.
                var call_buf: [8192]u8 = undefined;
                const call_block = repl_edit_mod.formatToolOutputBlock(&call_buf, "Bash", bash_command, "");
                const call_row = std.mem.sliceTo(call_block, '\n');
                var call_clean: [8192]u8 = undefined;
                try writeInlineNotice(allocator, writer, repl_markdown_mod.stripAnsiInto(&call_clean, call_row), options);
                repl_inline_mod.dropGap();
            }
            const capture = try runBashInputCommand(allocator, writer, &fullscreen_active, bash_cwd, bash_command);
            defer capture.deinit(allocator);

            const framing = try bash_input_framing_mod.buildBashInputFraming(
                allocator,
                bash_command,
                capture.stdout,
                capture.stderr,
            );

            if (use_fullscreen) {
                // On screen the command reads like any other shell call:
                // `● Bash(cmd)` with its output hanging under it. The
                // framing with its tags is what the model is given, not
                // something to show the user.
                try appendBashInputBlock(allocator, &transcript, bash_command, capture.stdout, capture.stderr);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                // repl-slash-04: the output was already streamed to the
                // terminal as it arrived, under the call's row. Re-printing
                // the capture would show everything twice, and the framing
                // with its tags is what the model is given, not something to
                // show the user.
                // The last byte on screen is the last one streamed, from
                // whichever of stdout and stderr wrote last.
                if (bash_input_last_byte != '\n') try writer.writeByte('\n');
                repl_inline_mod.endBlock();
            }

            if (!options.respond_to_bash_commands) {
                allocator.free(framing);
                continue;
            }

            // Hand the framing to the model as this turn's prompt by taking
            // over `owned_line`, which the loop iteration already frees, and
            // then falling through to the ordinary dispatch below instead of
            // duplicating its spinner, approval-bridge and cancellation
            // setup. Nothing between here and that dispatch matches a
            // `<bash-input>` block: the slash and memory-capture branches key
            // off a leading `/` or `#`, and the ultraplan rewrite requires an
            // original user-typed line.
            allocator.free(owned_line.?);
            owned_line = framing;
            line = framing;
        }

        // ui-render-03: leading `#` memory-capture mode. The remainder of the
        // line is appended to the project instruction file (ZCODE.md/CLAUDE.md)
        // and acknowledged with a randomized short message from
        // `memory_messages` ("Saved." and similar). No model query is
        // started -- memory is read back from the instruction file on the
        // next session. Mirrors the `!` bash-input fast-path above (early
        // `continue`, no dispatch).
        if (memory_mod.isMemoryCapture(line)) {
            const mem_line = memory_mod.memoryCaptureLine(line);

            memory_mod.appendUserMemory(allocator, options.status_workspace, mem_line) catch |err| {
                const failmsg = try std.fmt.allocPrint(allocator, "could not save memory: {s}", .{@errorName(err)});
                defer allocator.free(failmsg);
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, failmsg);
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writeInlineNotice(allocator, writer, failmsg, options);
                }
                continue;
            };

            // Randomized confirmation, picked from one rng byte per runtime
            // conventions (never std.crypto.random.*).
            var pick_byte: [1]u8 = undefined;
            rng_mod.bytes(&pick_byte);
            const confirm = memory_messages_mod.savingMessage(pick_byte[0]);

            if (use_fullscreen) {
                // `#`-badged echo + the dim confirmation, wrapped as a section.
                const body = try std.fmt.allocPrint(allocator, "# {s}\n{s}", .{ mem_line, confirm });
                defer allocator.free(body);
                try appendTranscriptSectionText(allocator, &transcript, "Memory", body);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                if (options.color_enabled) {
                    // `#` badge then the captured line, then a dim confirmation.
                    try writer.print("{s}#{s} {s}\n{s}{s}{s}\n", .{
                        ANSI_DIM, ANSI_RESET, mem_line, ANSI_DIM, confirm, ANSI_RESET,
                    });
                } else {
                    try writer.print("# {s}\n{s}\n", .{ mem_line, confirm });
                }
            }
            continue;
        }

        if (std.mem.eql(u8, line, "/mode")) {
            if (use_fullscreen) {
                var mode_buf: [96]u8 = undefined;
                const msg = std.fmt.bufPrint(&mode_buf, "mode={s}", .{modeLabel(mode)}) catch "mode";
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try writer.print("mode={s}\n", .{modeLabel(mode)});
            }
            continue;
        }

        if (std.mem.startsWith(u8, line, "/mode ")) {
            const requested = std.mem.trim(u8, line["/mode ".len..], " \t");
            if (parseModeName(requested)) |parsed| {
                mode = parsed;
                setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                if (use_fullscreen) {
                    // A command's answer: a bold title and a muted note of
                    // what to do next (the status line carries the chip).
                    var mode_buf: [128]u8 = undefined;
                    const msg = std.fmt.bufPrint(&mode_buf, "Switched to {s} mode", .{modeLabel(mode)}) catch "Mode switched";
                    try transcript.appendLine(allocator, msg);
                    try transcript.appendLine(allocator, if (mode == .execution) "  /mode planning plans before acting" else "  /mode execution switches back");
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.print("mode switched to {s}\n", .{modeLabel(mode)});
                }
            } else {
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, "usage: /mode execution|planning|brainstorm|review");
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.writeAll("usage: /mode execution|planning|brainstorm|review\n");
                }
            }
            continue;
        }

        // commands-16: /focus, a second, distinct view-mode toggle from
        // zcode's existing /brief (cc_commands_full.json: "Toggle focus
        // view: just your prompt, summary, and response"). Session-only
        // (unlike /brief it is not persisted to config), handled inline
        // the same way /mode is: no repl_commands.zig dispatch needed.
        if (std.mem.eql(u8, line, "/focus")) {
            options.focus_mode = !options.focus_mode;
            var msg_buf: [64]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "focus view: {s}", .{if (options.focus_mode) "on" else "off"}) catch "focus view toggled";
            if (use_fullscreen) {
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try writeInlineNotice(allocator, writer, msg, options);
            }
            continue;
        }

        // commands-17: /tui [default|fullscreen] -- "Set the terminal UI
        // renderer (default | fullscreen)". `use_fullscreen` is decided
        // once at startup from --no-fullscreen/config/terminal capability
        // and threads through the whole session (raw single-byte reads +
        // alt-screen vs. buffered line reads), so a genuine live swap mid-
        // session is out of scope for this pass; `/tui` reports the active
        // renderer accurately and, when asked for the other one, says so
        // plainly (with the flag to relaunch with) rather than silently
        // no-oping or pretending to switch.
        if (std.mem.eql(u8, line, "/tui") or std.mem.startsWith(u8, line, "/tui ")) {
            const requested = if (line.len > "/tui".len) std.mem.trim(u8, line["/tui".len..], " \t") else "";
            var msg_buf: [256]u8 = undefined;
            const msg = buildTuiCommandMessage(&msg_buf, requested, use_fullscreen);
            if (use_fullscreen) {
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try writeInlineNotice(allocator, writer, msg, options);
            }
            continue;
        }

        if (std.mem.eql(u8, line, "/model") and use_fullscreen and handler.command != null) {
            try runModelPickerUi(
                allocator,
                writer,
                &transcript,
                &runtime_hint_buf,
                &runtime_hint_len,
                scroll_offset,
                mode,
                options,
                handler,
            );
            continue;
        }

        if ((std.mem.eql(u8, line, "/tasks") or std.mem.eql(u8, line, "/bashes")) and use_fullscreen and handler.command != null) {
            try runTasksOverlayUi(
                allocator,
                &input_hint_buf,
                &input_hint_len,
                &runtime_hint_buf,
                &runtime_hint_len,
                handler,
                options,
            );
            continue;
        }

        if (std.mem.eql(u8, line, "/teams") and use_fullscreen and handler.command != null) {
            try runTeamsOverlayUi(
                allocator,
                &input_hint_buf,
                &input_hint_len,
                &runtime_hint_buf,
                &runtime_hint_len,
                handler,
                options,
            );
            continue;
        }

        if (std.mem.eql(u8, line, "/bridge") and use_fullscreen and handler.command != null) {
            try runBridgeOverlayUi(
                allocator,
                &input_hint_buf,
                &input_hint_len,
                &runtime_hint_buf,
                &runtime_hint_len,
                handler,
                options,
            );
            continue;
        }

        // Bare `/resume` (no id/term), its reference alias `/continue`, and
        // `/sessions` open the interactive session picker instead of printing a
        // usage string. `/resume <arg>` / `/continue <arg>` still flow through
        // the command handler for UUID/fuzzy resolution. commands-sweep-04.
        if (shouldOpenSessionSwitcher(line) and use_fullscreen and handler.command != null) {
            try runSessionSwitcherUi(
                allocator,
                writer,
                &transcript,
                &runtime_hint_buf,
                &runtime_hint_len,
                scroll_offset,
                mode,
                options,
                handler,
            );
            continue;
        }

        // sessions-storage-10: /undo is the reference's alias for /rewind.
        if ((std.mem.eql(u8, line, "/rewind") or std.mem.eql(u8, line, "/checkpoint") or std.mem.eql(u8, line, "/undo")) and use_fullscreen and handler.command != null) {
            try runRewindSelectorUi(
                allocator,
                writer,
                &transcript,
                &input_buf,
                &input_cursor,
                &prompt_attachments,
                &prompt_history,
                &prompt_undo,
                &input_hint_buf,
                &input_hint_len,
                &runtime_hint_buf,
                &runtime_hint_len,
                scroll_offset,
                mode,
                options,
                handler,
            );
            continue;
        }

        if (std.mem.eql(u8, line, "/feedback") and use_fullscreen) {
            try runFeedbackSurveyUi(
                allocator,
                writer,
                &transcript,
                &runtime_hint_buf,
                &runtime_hint_len,
                scroll_offset,
                mode,
                options,
            );
            continue;
        }

        if ((std.mem.eql(u8, line, "/styles") or std.mem.eql(u8, line, "/style")) and use_fullscreen and handler.command != null) {
            try runStylePickerUi(
                allocator,
                writer,
                &transcript,
                &runtime_hint_buf,
                &runtime_hint_len,
                scroll_offset,
                mode,
                options,
                handler,
            );
            continue;
        }

        if (std.mem.eql(u8, line, "/theme") and use_fullscreen and handler.command != null) {
            try runThemePickerUi(
                allocator,
                writer,
                &transcript,
                &runtime_hint_buf,
                &runtime_hint_len,
                scroll_offset,
                mode,
                &options,
                handler,
            );
            continue;
        }

        if (std.mem.eql(u8, line, "/plan")) {
            if (latest_plan_path) |plan_path| {
                setHint(&runtime_hint_buf, &runtime_hint_len, "awaiting plan decision");
                if (use_fullscreen) {
                    var info_buf: [640]u8 = undefined;
                    const info = std.fmt.bufPrint(&info_buf, "latest plan: {s}", .{plan_path}) catch "latest plan";
                    try transcript.appendLine(allocator, info);
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.print("latest plan: {s}\n", .{plan_path});
                }

                const action = if (use_fullscreen)
                    try runPlanReviewOverlayLoop(plan_path, options.bottom_margin_rows)
                else
                    try runInlinePlanReviewPrompt(plan_path);

                switch (action) {
                    .approve => {
                        mode = .execution;
                        synthetic_prompt = buildApprovedPlanExecutionPrompt(allocator, latest_plan_path.?) catch |err| switch (err) {
                            error.PlanFileNotFound => {
                                if (use_fullscreen) {
                                    var note_buf: [512]u8 = undefined;
                                    const note = std.fmt.bufPrint(&note_buf, "approved plan file missing: {s} | regenerate in planning mode", .{latest_plan_path.?}) catch "approved plan file missing";
                                    try transcript.appendLine(allocator, note);
                                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                                } else {
                                    try writer.print("approved plan file missing: {s}\nregenerate in planning mode first\n", .{latest_plan_path.?});
                                }
                                continue;
                            },
                            else => return err,
                        };
                        line = synthetic_prompt.?;
                        transformed_from_command = true;
                        plan_approved_pending = true;
                        _ = handler.command.?(handler.ctx, allocator, "__plan_approve_on") catch null;
                        setHint(&runtime_hint_buf, &runtime_hint_len, "running: executing approved plan");

                        if (use_fullscreen) {
                            var msg_buf: [320]u8 = undefined;
                            const msg = std.fmt.bufPrint(&msg_buf, "approved plan: {s} (mode=execution)", .{latest_plan_path.?}) catch "approved plan";
                            try transcript.appendLine(allocator, msg);
                            try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                        } else {
                            try writer.print("approved plan: {s} (mode=execution)\n", .{latest_plan_path.?});
                        }
                    },
                    .discuss => {
                        mode = .brainstorm;
                        setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                        if (use_fullscreen) {
                            try transcript.appendLine(allocator, "continuing discussion: switched to brainstorm mode");
                            try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                        } else {
                            try writer.writeAll("continuing discussion: switched to brainstorm mode\n");
                        }
                        continue;
                    },
                    .cancel => {
                        clearOwnedOptional(allocator, &latest_plan_path);
                        setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                        if (use_fullscreen) {
                            try transcript.appendLine(allocator, PLAN_NOT_APPROVED_NOTE);
                            try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                        } else {
                            try writer.writeAll("plan not approved \xc2\xb7 ask for changes, or plan again\n");
                        }
                        continue;
                    },
                }
            } else {
                setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, "no saved plan. switch to planning mode and ask for a plan first.");
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.writeAll("no saved plan. switch to planning mode and ask for a plan first.\n");
                }
            }
            continue;
        }

        if (std.mem.startsWith(u8, line, "/plan ")) {
            const action_text = std.mem.trim(u8, line["/plan ".len..], " \t");
            const action = parsePlanAction(action_text) orelse {
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, "usage: /plan approve|discuss|cancel");
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.writeAll("usage: /plan approve|discuss|cancel\n");
                }
                continue;
            };

            if (action != .cancel and latest_plan_path == null) {
                setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, "no saved plan. switch to planning mode and ask for a plan first.");
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.writeAll("no saved plan. switch to planning mode and ask for a plan first.\n");
                }
                continue;
            }

            switch (action) {
                .approve => {
                    mode = .execution;
                    synthetic_prompt = buildApprovedPlanExecutionPrompt(allocator, latest_plan_path.?) catch |err| switch (err) {
                        error.PlanFileNotFound => {
                            if (use_fullscreen) {
                                var note_buf: [512]u8 = undefined;
                                const note = std.fmt.bufPrint(&note_buf, "approved plan file missing: {s} | regenerate in planning mode", .{latest_plan_path.?}) catch "approved plan file missing";
                                try transcript.appendLine(allocator, note);
                                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                            } else {
                                try writer.print("approved plan file missing: {s}\nregenerate in planning mode first\n", .{latest_plan_path.?});
                            }
                            continue;
                        },
                        else => return err,
                    };
                    line = synthetic_prompt.?;
                    transformed_from_command = true;
                    setHint(&runtime_hint_buf, &runtime_hint_len, "running: executing approved plan");

                    if (use_fullscreen) {
                        var msg_buf: [320]u8 = undefined;
                        const msg = std.fmt.bufPrint(&msg_buf, "approved plan: {s} (mode=execution)", .{latest_plan_path.?}) catch "approved plan";
                        try transcript.appendLine(allocator, msg);
                        try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                    } else {
                        try writer.print("approved plan: {s} (mode=execution)\n", .{latest_plan_path.?});
                    }
                },
                .discuss => {
                    mode = .brainstorm;
                    setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                    if (use_fullscreen) {
                        try transcript.appendLine(allocator, "continuing discussion: switched to brainstorm mode");
                        try transcript.appendLine(allocator, "share what to change; when you approve, zcode will generate an updated plan.");
                        try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                    } else {
                        try writer.writeAll("continuing discussion: switched to brainstorm mode\n");
                        try writer.writeAll("share what to change; when you approve, zcode will generate an updated plan.\n");
                    }
                    continue;
                },
                .cancel => {
                    clearOwnedOptional(allocator, &latest_plan_path);
                    setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                    if (use_fullscreen) {
                        try transcript.appendLine(allocator, PLAN_NOT_APPROVED_NOTE);
                        try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                    } else {
                        try writer.writeAll("plan not approved \xc2\xb7 ask for changes, or plan again\n");
                    }
                    continue;
                },
            }
        }

        if (std.mem.eql(u8, line, "/approve-plan") or std.mem.eql(u8, line, "/approve")) {
            if (latest_plan_path == null) {
                setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, "no plan available to approve. switch to planning mode and generate one first.");
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.writeAll("no plan available to approve. switch to planning mode and generate one first.\n");
                }
                continue;
            }

            mode = .execution;
            synthetic_prompt = buildApprovedPlanExecutionPrompt(allocator, latest_plan_path.?) catch |err| switch (err) {
                error.PlanFileNotFound => {
                    if (use_fullscreen) {
                        var note_buf: [512]u8 = undefined;
                        const note = std.fmt.bufPrint(&note_buf, "approved plan file missing: {s} | regenerate in planning mode", .{latest_plan_path.?}) catch "approved plan file missing";
                        try transcript.appendLine(allocator, note);
                        try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                    } else {
                        try writer.print("approved plan file missing: {s}\nregenerate in planning mode first\n", .{latest_plan_path.?});
                    }
                    continue;
                },
                else => return err,
            };
            line = synthetic_prompt.?;
            transformed_from_command = true;
            plan_approved_pending = true;
            _ = handler.command.?(handler.ctx, allocator, "__plan_approve_on") catch null;
            setHint(&runtime_hint_buf, &runtime_hint_len, "running: executing approved plan");

            if (use_fullscreen) {
                var msg_buf: [320]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "approved plan: {s} (mode=execution)", .{latest_plan_path.?}) catch "approved plan";
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try writer.print("approved plan: {s} (mode=execution)\n", .{latest_plan_path.?});
            }
        }

        if (std.mem.eql(u8, line, "/yolo")) {
            if (use_fullscreen) {
                try runAutoModeDialogUi(
                    allocator,
                    &input_hint_buf,
                    &input_hint_len,
                    &runtime_hint_buf,
                    &runtime_hint_len,
                    &options,
                    handler,
                    original_status_approval_mode,
                );
                continue;
            }
            options.yolo_mode = !options.yolo_mode;
            options.status_approval_mode = if (options.yolo_mode) "yolo" else original_status_approval_mode;
            var refusal_msg: ?[]u8 = null;
            if (handler.command) |cmd_cb| {
                refusal_msg = cmd_cb(handler.ctx, allocator, if (options.yolo_mode) "__yolo_on" else "__yolo_off") catch null;
            }
            defer if (refusal_msg) |m| allocator.free(m);
            // permissions-settings-006: the runtime refuses yolo mode when
            // managed settings disable permission bypass. Keep the local flag
            // in step with what the runtime actually did.
            if (refusal_msg != null) {
                options.yolo_mode = false;
                options.status_approval_mode = original_status_approval_mode;
            }
            const yolo_msg = if (refusal_msg) |m| m else if (options.yolo_mode) "yolo mode enabled: all tools auto-approved" else "yolo mode disabled: normal approval flow";
            if (use_fullscreen) {
                try transcript.appendLine(allocator, yolo_msg);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try writeInlineNotice(allocator, writer, yolo_msg, options);
            }
            continue;
        }

        if (std.mem.eql(u8, line, "/reload")) {
            try reloadRuntimeKeybindingsUi(
                allocator,
                &transcript,
                use_fullscreen,
                writer,
                scroll_offset,
                mode,
                &options,
                &runtime_keybindings,
                &prompt_notifications,
                &input_hint_buf,
                &input_hint_len,
            );
            continue;
        }

        // /keybindings opens the user's editor like any other command: the
        // terminal hand-off (and the frame repaint after it) happens inside
        // `repl_external_editor.open`, which the command goes through.
        if (!transformed_from_command and std.mem.startsWith(u8, line, "/")) {
            if (handler.command) |cmd_cb| {
                const maybe_output = cmd_cb(handler.ctx, allocator, line) catch |err| {
                    if (use_fullscreen) {
                        var err_buf: [128]u8 = undefined;
                        const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
                        try transcript.appendLine(allocator, msg);
                        try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                    } else {
                        try writer.print("error: {s}\n", .{@errorName(err)});
                    }
                    continue;
                };
                applyUiCommandSideEffects(&options, line);
                vim_state.setEnabled(options.vim_mode_enabled);
                if (options.vim_mode_enabled) {
                    try vim_state.beginInsertSession(input_buf.items(), input_cursor);
                }
                syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
                if (maybe_output) |output| {
                    defer allocator.free(output);
                    if (use_fullscreen and isResumedAnswer(line, output)) {
                        try showResumedSession(allocator, &transcript, &options, handler);
                        scroll_offset = 0;
                        try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                    } else if (use_fullscreen) {
                        try appendSlashCommandOutput(allocator, &transcript, line, output);
                        try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                    } else {
                        try writeInlineSlashOutput(allocator, writer, line, output, options);
                    }
                    continue;
                }
            }

            if (use_fullscreen) {
                var msg_buf: [2200]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "unknown command: {s}", .{line}) catch "unknown command";
                try transcript.appendLine(allocator, msg);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                var msg_buf: [2200]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "unknown command: {s}", .{line}) catch "unknown command";
                try writeInlineNotice(allocator, writer, msg, options);
            }
            continue;
        }

        // misc-utils-14: ultraplan keyword auto-routing. When the interactive,
        // non-slash input contains a standalone "ultraplan" token, rewrite it
        // to "plan" and route through the existing /ultraplan command handler.
        // Reaching here means the input is non-slash (the slash block above
        // continues for slash input); we additionally require an original
        // user-typed line (not a synthetic transformed-from-command prompt) and
        // an available command callback.
        if (!transformed_from_command and handler.command != null and hasUltraplanKeyword(line)) {
            const rewritten = try replaceUltraplanKeyword(allocator, line);
            defer allocator.free(rewritten);
            const trimmed = std.mem.trim(u8, rewritten, " \t");
            const ultraplan_cmd = try std.fmt.allocPrint(allocator, "/ultraplan {s}", .{trimmed});
            defer allocator.free(ultraplan_cmd);
            const cmd_cb = handler.command.?;
            const maybe_output = cmd_cb(handler.ctx, allocator, ultraplan_cmd) catch |err| {
                if (use_fullscreen) {
                    var err_buf: [128]u8 = undefined;
                    const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
                    try transcript.appendLine(allocator, msg);
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    var err_buf: [128]u8 = undefined;
                    const msg = std.fmt.bufPrint(&err_buf, "error: {s}", .{@errorName(err)}) catch "error";
                    try writeInlineNotice(allocator, writer, msg, options);
                }
                continue;
            };
            if (maybe_output) |output| {
                defer allocator.free(output);
                if (use_fullscreen) {
                    try transcript.appendText(allocator, output);
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writeInlineSlashOutput(allocator, writer, ultraplan_cmd, output, options);
                }
            }
            continue;
        }

        if (mode == .brainstorm and shouldPromoteBrainstormToPlanning(line)) {
            mode = .planning;
            synthetic_prompt = try buildBrainstormPromotionPrompt(allocator, line);
            line = synthetic_prompt.?;
            if (use_fullscreen) {
                try transcript.appendLine(allocator, "brainstorm approved -> switched to planning mode and generating plan");
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                try writer.writeAll("brainstorm approved -> switched to planning mode and generating plan\n");
            }
        }

        var spinner_state = SpinnerState{};
        spinner_state.use_fullscreen = use_fullscreen;
        spinner_state.bottom_margin = options.bottom_margin_rows;
        spinner_state.transcript = &transcript;
        spinner_state.transcript_allocator = allocator;
        spinner_state.applyUiOptions(options);

        var live_scroll_scratch = std_io.StringBuilder.init(allocator);
        defer live_scroll_scratch.deinit();

        // Wire the live-scroll redraw hook so arrow/PgUp/PgDn/mouse
        // during thinking triggers an immediate re-render of the
        // transcript window. The context holds pointers into the
        // REPL's local state, so lifetime is bound to this loop
        // iteration -- we clear the pointers on defer just below.
        var live_scroll_ctx = LiveScrollContext{
            .transcript = &transcript,
            .scroll_offset = &scroll_offset,
            .allocator = allocator,
            .options = &options,
            .mode = &mode,
            .hint_buf = &runtime_hint_buf,
            .hint_len = &runtime_hint_len,
            .use_fullscreen = use_fullscreen,
            .write_mutex = &spinner_state.write_mutex,
            .spinner_state = &spinner_state,
            .scratch = &live_scroll_scratch,
        };
        spinner_state.live_redraw_ctx = @ptrCast(&live_scroll_ctx);
        spinner_state.live_redraw_fn = liveScrollRedraw;
        defer {
            spinner_state.live_redraw_ctx = null;
            spinner_state.live_redraw_fn = null;
        }

        spinner_state.reset();
        spinner_state.update(switch (mode) {
            .execution => "capturing user request",
            .planning => "planning request",
            .brainstorm => "brainstorm discussion",
            .review => "reviewing changes",
        });

        // Phase 14.13: pick the longest-since-shown relevant tip for this turn
        // and show it passively on the spinner, recording it as shown exactly
        // once per turn (the spinner thread re-renders frequently, so the
        // record must happen here, not in the render loop). Best-effort: any
        // failure simply skips the tip. Task 14.14: honor the user's
        // spinnerTipsOverride (enable flag, custom tips, exclude-default).
        if (options.enable_spinner) {
            var tip_state = runtime_state_mod.load(allocator);
            defer tip_state.deinit();
            const tip_ctx = tips_mod.TipContext{
                .is_git_repo = if (options.status_workspace.len > 0) isWorkspaceGitRepo(allocator, options.status_workspace) else false,
                .has_instruction_file = if (options.status_workspace.len > 0) !onboarding_mod.needsInstructionFile(options.status_workspace) else false,
                .vim_mode = options.vim_mode_enabled,
            };
            if (tips_mod.getTipToShowOnSpinnerWithConfig(
                allocator,
                options.spinner_tips_enabled,
                options.spinner_tips_exclude_default,
                options.spinner_tips_custom,
                &tip_state,
                tip_ctx,
            )) |tip| {
                spinner_state.setTip(tip.text);
                runtime_state_mod.recordTipShown(allocator, tip.id);
            }
        }

        const reporter = ProgressReporter{
            .ctx = &spinner_state,
            .update = replProgressUpdate,
            .emit_edit_block = replEmitEditBlock,
            .emit_stream_chunk = replEmitStreamChunk,
            .end_stream = replEndStream,
            .emit_tool_output = replEmitToolOutput,
            .emit_diff_block = replEmitDiffBlock,
            .is_cancelled = replIsCancelled,
            .cancel_reason = replCancelReason,
            .emit_tool_refusal = repl_agent_mod.replEmitToolRefusal,
            .begin_tool_call = repl_agent_mod.replBeginToolCall,
            .end_tool_call = repl_agent_mod.replEndToolCall,
        };

        var spinner = ThinkingSpinner{};
        var approval_ui = ApprovalUiContext{
            .spinner = &spinner,
            .spinner_state = &spinner_state,
            .use_fullscreen = use_fullscreen,
            .spinner_enabled = options.enable_spinner,
            .bottom_margin_rows = options.bottom_margin_rows,
            // P3 (PRD #534): expose the live permission mode to the overlay so
            // Shift+Tab cycles it. bypassPermissions is gated behind the same
            // yolo/dangerous flag that already enables auto-approval, so a normal
            // session cycles default -> acceptEdits -> plan -> default.
            .permission_mode = if (permission_mode_active) &permission_mode else null,
            .bypass_available = options.yolo_mode,
            .cwd = options.status_workspace,
            .allocator = allocator,
        };
        defer approval_ui.deinit();
        repl_panel.setActiveStyle(.fromOptions(options));
        var ask_user_ui = AskUserUiContext{
            .spinner = &spinner,
            .spinner_state = &spinner_state,
            .use_fullscreen = use_fullscreen,
            .spinner_enabled = options.enable_spinner,
            .bottom_margin_rows = options.bottom_margin_rows,
        };
        if (handler.approval_bridge) |bridge_cb| {
            bridge_cb(handler.ctx, .{
                .ctx = &approval_ui,
                .call = replApprovalPrompt,
                .set_pending = replApprovalSetPending,
            });
        }
        if (handler.ask_user_bridge) |bridge_cb| {
            bridge_cb(handler.ctx, .{
                .ctx = &ask_user_ui,
                .call = replAskUserPrompt,
            });
        }
        defer {
            if (handler.approval_bridge) |bridge_cb| bridge_cb(handler.ctx, null);
            if (handler.ask_user_bridge) |bridge_cb| bridge_cb(handler.ctx, null);
        }

        // Reset cancellation state before each prompt
        spinner_state.cancel_requested.store(false, .release);
        spinner_state.escape_press_count.store(0, .release);

        // terminal-04: show OS taskbar/tab progress for the duration of the
        // turn on capable terminals; cleared at every turn-end below.
        emitTurnProgressStart(writer);
        spinner.start(&spinner_state, use_fullscreen, options.bottom_margin_rows, options.enable_spinner);
        // Inline, the keyboard is read without echo while zcode works, so
        // esc and ctrl+c reach the indicator at once and print nothing. Only
        // when the indicator runs (a terminal, the spinner on): it is what
        // reads the keys, and without it ctrl+c has to stay the terminal's
        // interrupt, which stops the request it sends.
        if (!use_fullscreen and spinner.active) repl_inline_mod.beginTurn();
        // P3 (PRD #534): the approval overlay (inside handler.call) cycles the
        // REPL's permission_mode in place via the ApprovalUiContext pointer.
        // Snapshot it so that after the turn we can push any in-overlay change
        // into the runtime, making the NEXT decision use the new mode (and
        // running transitionPermissionMode for plan strip/restore). A full
        // mid-overlay re-decide is not reachable here: the runtime is blocked
        // inside handler.call awaiting this overlay, so the pending tool's
        // decision was already computed before the overlay opened.
        const permission_mode_before_turn = permission_mode;
        const output = handler.call(handler.ctx, allocator, line, reporter, mode) catch |err| {
            spinner.stop();
            repl_agent_mod.finishRunningCalls(&spinner_state);
            if (!use_fullscreen) repl_inline_mod.endTurn();
            emitTurnProgressClear(writer);
            if (permission_mode_active and permission_mode != permission_mode_before_turn) {
                const change = requestPermissionMode(handler, allocator, permission_mode, permission_mode_before_turn);
                permission_mode = change.mode;
                if (change.refusal) |text| allocator.free(text);
            }
            if (plan_approved_pending) {
                _ = handler.command.?(handler.ctx, allocator, "__plan_approve_off") catch null;
                plan_approved_pending = false;
            }
            setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input (last turn failed)");
            if (use_fullscreen) {
                if (options.enable_thinking_summary) {
                    try appendThinkingSummary(allocator, &transcript, &spinner_state);
                }
                var err_buf: [512]u8 = undefined;
                const msg = renderFriendlyError(&err_buf, err, options);
                try repl_agent_mod.appendFriendlyErrorNotice(allocator, &transcript, msg);
                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
            } else {
                repl_agent_mod.finishInlineStream(&spinner_state);
                var err_buf: [512]u8 = undefined;
                const msg = renderFriendlyError(&err_buf, err, options);
                var notice = UiTranscript.init(allocator, 0);
                defer notice.deinit(allocator);
                try repl_agent_mod.appendFriendlyErrorNotice(allocator, &notice, msg);
                try writeInlineTranscriptBlock(writer, &notice, 0, options);
            }
            continue;
        };
        spinner.stop();
        repl_agent_mod.finishRunningCalls(&spinner_state);
        if (!use_fullscreen) repl_inline_mod.endTurn();
        emitTurnProgressClear(writer);
        // sessions-12: capture whether the user cancelled this turn mid-flight
        // (Esc Esc sets cancel_requested). On cancel we pop the prompt we just
        // logged to global history and restore it to the input so the user can
        // edit/resubmit it -- mirrors the reference removeLastFromHistory +
        // restore-on-interrupt. Snapshot here, before the per-turn reset that
        // happens at the top of the next loop iteration clears the flag.
        const turn_was_cancelled = spinner_state.cancel_requested.load(.acquire);
        // P3 (PRD #534): if the approval overlay cycled the permission mode
        // mid-turn, push it into the runtime now so the next tool decision uses
        // the new mode and transitionPermissionMode strips/restores rules.
        if (permission_mode_active and permission_mode != permission_mode_before_turn) {
            const change = requestPermissionMode(handler, allocator, permission_mode, permission_mode_before_turn);
            permission_mode = change.mode;
            options.live_permission_mode = permission_mode;
            if (change.refusal) |text| {
                defer allocator.free(text);
                setHint(&input_hint_buf, &input_hint_len, text);
            }
        }
        // Apply any scroll offset accumulated via arrow keys during thinking
        const scroll_delta = spinner_state.scroll_offset_delta.swap(0, .acquire);
        if (scroll_delta > 0) {
            scroll_offset +|= @intCast(scroll_delta);
        } else if (scroll_delta < 0) {
            scroll_offset -|= @as(usize, @intCast(@abs(scroll_delta)));
        }
        // Dequeue user input typed during thinking. Two paths:
        //
        //  1. Multi-slot prompt queue (pass 149): each Enter press
        //     during thinking pushed the current buffer into the
        //     queue as its own slot. Drain ONE slot per turn into
        //     queued_prompt so the main loop picks it up as the
        //     next user prompt. Remaining slots stay in the queue.
        //  2. Unsubmitted in-flight characters (user was mid-typing
        //     when the turn ended without pressing Enter): preserve
        //     them by prepopulating input_buf so the next prompt
        //     renders with the text they were typing.
        //
        // The `queued_input_submitted` flag is now just a wake-up
        // hint -- the actual prompts live in prompt_queue.
        _ = spinner_state.queued_input_submitted.swap(false, .acquire);
        // FIFO drain: the first slot becomes the next turn's prompt
        // and AUTO-SUBMITS (the user already pressed Enter to enqueue
        // it -- requiring a second Enter to actually run it defeats
        // the purpose of queueing). Subsequent slots wait in the
        // backlog and the per-iteration pull at the top of the loop
        // submits each one in order. Matches claude-code-main's
        // messageQueueManager.ts. Pre-pass-59 the first slot was
        // restored to the editor instead of auto-submitting, so
        // queued messages effectively never ran.
        while (try spinner_state.dequeuePromptOwned(allocator)) |dequeued| {
            if (queued_prompt == null) {
                queued_prompt = dequeued;
                queued_prompt_restore_to_editor = false;
            } else {
                try queued_prompt_backlog.appendOwned(dequeued);
            }
        }
        {
            spinner_state.mutex.lockUncancelable(rt.io);
            defer spinner_state.mutex.unlock(rt.io);
            const qlen = spinner_state.queued_input_len;
            if (qlen > 0 and queued_prompt == null) {
                const qtxt = spinner_state.queued_input[0..qlen];
                input_buf.clearRetainingCapacity();
                input_buf.appendSlice(qtxt) catch {};
                input_cursor = input_buf.items().len;
                spinner_state.queued_input_len = 0;
            }
        }
        if (plan_approved_pending) {
            _ = handler.command.?(handler.ctx, allocator, "__plan_approve_off") catch null;
            plan_approved_pending = false;
        }
        // sessions-12: restore-on-interrupt. When the user cancelled this turn
        // and the prompt was a real user prompt (logged to history above, not a
        // synthetic/command transform), pop it back out of the global history
        // and drop it into the input so it can be edited/resubmitted. Guard on
        // an empty input with no queued prompt so we never clobber text the
        // user typed during thinking or a queued/stashed restore.
        if (turn_was_cancelled and !transformed_from_command and queued_prompt == null and queued_prompt_backlog.count() == 0 and input_buf.items().len == 0) {
            if (repl_history_mod.removeLastForWorkspace(allocator, options.status_workspace)) |restored| {
                defer allocator.free(restored);
                if (options.attachment_store) |attachments| {
                    replaceInputFromPromptText(allocator, &input_buf, &input_cursor, @constCast(attachments), restored) catch {
                        replaceInput(&input_buf, restored) catch {};
                        input_cursor = input_buf.items().len;
                    };
                } else {
                    replaceInput(&input_buf, restored) catch {};
                    input_cursor = input_buf.items().len;
                }
                setHint(&input_hint_buf, &input_hint_len, "interrupted prompt restored \xc2\xb7 edit or resubmit");
                syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
            }
        }
        if (!transformed_from_command and stashed_prompt != null and queued_prompt == null and queued_prompt_backlog.count() == 0 and input_buf.items().len == 0) {
            var stash = stashed_prompt.?;
            defer stash.deinit(allocator);
            try replaceInput(&input_buf, stash.text);
            input_cursor = @min(stash.cursor, input_buf.items().len);
            stashed_prompt = null;
            setHint(&input_hint_buf, &input_hint_len, "stashed prompt restored after submit");
            pushPromptNotice(&prompt_notifications, "Stash auto-restored", "restored the stashed draft after the previous submit", "stash", .plain);
            syncVimUiState(&options, &vim_state, &input_buf, &input_cursor);
        }
        // ExitPlanMode under the `plan` permission mode: the plan review
        // below runs for it, while the session mode stays as it is (the
        // permission mode is what plans; the status line shows only it).
        var plan_exit_review = false;
        // ExitPlanMode with no `plan` argument: the plan is the reply it
        // came with, which streamed onto the screen already.
        var plan_already_shown = false;
        if (handler.command) |cmd_cb| {
            const maybe_requested_mode = cmd_cb(handler.ctx, allocator, "__consume_requested_mode") catch null;
            if (maybe_requested_mode) |requested_mode| {
                defer allocator.free(requested_mode);
                if (parseModeName(requested_mode)) |parsed| {
                    if (parsed == .planning and permission_mode_active and permission_mode == .plan) {
                        plan_exit_review = true;
                    } else {
                        mode = parsed;
                    }
                }
            }
            if (cmd_cb(handler.ctx, allocator, "__consume_plan_from_reply") catch null) |flag| {
                allocator.free(flag);
                plan_already_shown = plan_exit_review or mode == .planning;
            }
            // commands-34 (/goal): end-of-turn check for an active goal.
            // Auto-queues another turn (via the existing queued_prompt
            // mechanism -- the same one restore-on-interrupt and cron use)
            // until the model reports the condition met, `/goal clear` runs,
            // or the handler's own safety cap trips. Never overrides a
            // prompt something else already queued this round.
            if (queued_prompt == null) {
                if (cmd_cb(handler.ctx, allocator, "__goal_nudge") catch null) |nudge| {
                    queued_prompt = nudge;
                }
            }
        }
        defer allocator.free(output);

        if (use_fullscreen) {
            // Streaming already left a copy of the closing text in the
            // transcript; the final answer replaces it rather than
            // following it. An interrupt or an API error is not an answer:
            // what arrived before it stays, and the notice goes under it.
            // This runs BEFORE the thinking line is appended, or the cut
            // would take that line with it.
            const turn_notice = repl_agent_mod.turnNoticeKind(output);
            if (spinner_state.stream_persist_mark) |mark| {
                if (turn_notice == .none and std.mem.trim(u8, output, " \r\n\t").len > 0) transcript.truncateTo(allocator, mark);
                spinner_state.stream_persist_mark = null;
            }
            if (options.enable_thinking_summary) {
                try appendThinkingSummary(allocator, &transcript, &spinner_state);
                // ui-render-04: persisted extended-thinking indicator.
                // Collapsed in normal view, full dim block in transcript
                // view. Gated behind the same thinking-summary toggle.
                appendThinkingIndicator(allocator, &transcript, handler, options.show_transcript);
            }
            if (!try repl_agent_mod.appendTurnNotice(allocator, &transcript, output)) {
                if (!plan_already_shown) try appendAssistantTranscriptOutput(allocator, &transcript, output);
            }
            setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
            try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
        } else {
            // A line the interrupt cut short is written whole first.
            repl_agent_mod.finishInlineStream(&spinner_state);
            // The reply streamed onto the screen already; printing the final
            // text under a divider showed it twice. Only an answer that did
            // not stream (or whose stream ended before a tool block) is
            // written here. The activity trace that used to come first is
            // gone, as it is from the fullscreen transcript: it named the
            // provider and model and read as machine output. An interrupt
            // or an API error is a notice, as in the fullscreen transcript:
            // "Interrupted" hangs under what the turn left behind.
            switch (repl_agent_mod.turnNoticeKind(output)) {
                .interrupted => {
                    var notice = UiTranscript.init(allocator, 0);
                    defer notice.deinit(allocator);
                    _ = try repl_agent_mod.appendTurnNotice(allocator, &notice, output);
                    repl_inline_mod.hangUnder();
                    try repl_render_mod.writeTranscriptTail(writer, &notice, 0, repl_agent_mod.inlineCols(), options);
                    repl_inline_mod.endBlock();
                },
                .api_error => {
                    var notice = UiTranscript.init(allocator, 0);
                    defer notice.deinit(allocator);
                    _ = try repl_agent_mod.appendTurnNotice(allocator, &notice, output);
                    try writeInlineTranscriptBlock(writer, &notice, 0, options);
                },
                .none => if (!spinner_state.inline_streamed_text) {
                    try writeInlineReplyText(allocator, writer, output, options);
                },
            }
        }

        if (mode == .brainstorm and shouldAutoPromoteBrainstormOutputToPlanning(output)) {
            mode = .planning;
            if (use_fullscreen) {
                try transcript.appendLine(allocator, "brainstorm converged -> switched to planning mode and generating approval plan");
            } else {
                try writer.writeAll("brainstorm converged -> switched to planning mode and generating approval plan\n");
            }
        }

        if (mode == .planning or plan_exit_review) {
            // ExitPlanMode while the PERMISSION mode is `plan` (the flag,
            // a settings defaultMode, Shift+Tab) lands here too. That plan
            // mode is the permission mode's, so the dialog's answer moves
            // the permission mode, and the session mode is left alone.
            const under_plan_permission = plan_exit_review or (permission_mode_active and permission_mode == .plan);
            if (under_plan_permission) mode = .execution;
            // Skip plan review when the last turn produced no real
            // output: either the model errored out (ConnectionTimeout,
            // rate-limit, etc), returned an empty body, or the agent
            // loop replaced the response with one of its synthetic
            // stall messages. Without this guard zcode wrote the
            // stall text into a plan file and opened the approval
            // overlay on it -- the screenshot bug from session
            // 0.11.21 was exactly this path firing on a "stuck
            // repeating" stall in plan mode.
            const plan_trimmed = std.mem.trim(u8, output, " \t\r\n");
            const plan_is_error = std.mem.startsWith(u8, plan_trimmed, "Model error:");
            const plan_is_empty = plan_trimmed.len == 0;
            const plan_is_stall = isAgentStallMessage(plan_trimmed);
            if (plan_is_error or plan_is_empty or plan_is_stall) {
                if (use_fullscreen) {
                    try transcript.appendLine(
                        allocator,
                        "plan not saved: last turn did not produce a plan (model error, empty response, or agent stall). try again or switch models.",
                    );
                } else {
                    try writer.writeAll("plan not saved: last turn did not produce a plan (model error, empty response, or agent stall). try again or switch models.\n");
                }
                continue;
            }
            const plan_md = try normalizePlanMarkdown(allocator, output);
            defer allocator.free(plan_md);

            const plan_path = try savePlanFile(allocator, plan_md);
            defer allocator.free(plan_path);
            try setOwnedOptional(allocator, &latest_plan_path, plan_path);

            if (use_fullscreen) {
                // Hangs under the reply it came from, muted, with the path
                // relative to the workspace when it is inside it.
                var msg_buf: [512]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "  " ++ figures.CONNECTOR ++ "  plan saved to {s}", .{workspaceRelativePath(plan_path, options.status_workspace)}) catch "plan saved";
                try transcript.appendLine(allocator, msg);
            } else {
                if (!options.yolo_mode) {
                    try writer.print("plan saved: {s}\n", .{plan_path});
                }
            }

            if (under_plan_permission) {
                const choice = if (use_fullscreen)
                    try repl_overlay_mod.runPlanExitOverlayLoop(plan_path, options.bottom_margin_rows)
                else
                    try repl_overlay_mod.runInlinePlanExitPrompt(plan_path);
                const note = planExitNote(choice);
                if (permissionModeAfterPlanExit(choice)) |next_mode| {
                    // Approved: the permission mode moves to the one the
                    // answer named (the status line reads it every frame),
                    // and the plan runs under it. No `plan_approved`
                    // override: "ask before each edit" has to ask.
                    // A managed lock that refuses it leaves plan for the
                    // locked baseline, which asks.
                    const change = requestPermissionMode(handler, allocator, next_mode, .default);
                    permission_mode = change.mode;
                    options.live_permission_mode = permission_mode;
                    if (change.refusal) |text| {
                        defer allocator.free(text);
                        setHint(&input_hint_buf, &input_hint_len, text);
                    }
                    const generated = buildApprovedPlanExecutionPrompt(allocator, latest_plan_path.?) catch |err| switch (err) {
                        error.PlanFileNotFound => {
                            setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                            if (use_fullscreen) {
                                try transcript.appendLine(allocator, note);
                                try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                            }
                            continue;
                        },
                        else => return err,
                    };
                    if (queued_prompt) |existing| allocator.free(existing);
                    queued_prompt = generated;
                    queued_prompt_restore_to_editor = false;
                    setHint(&runtime_hint_buf, &runtime_hint_len, "running: executing approved plan");
                } else {
                    setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                }
                if (use_fullscreen) {
                    try transcript.appendLine(allocator, note);
                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                } else {
                    try writer.print("{s}\n", .{std.mem.trimStart(u8, note, " " ++ figures.CONNECTOR)});
                }
                continue;
            }

            {
                const action = if (use_fullscreen)
                    try runPlanReviewOverlayLoop(plan_path, options.bottom_margin_rows)
                else
                    try runInlinePlanReviewPrompt(plan_path);

                switch (action) {
                    .approve => {
                        mode = .execution;
                        const generated = buildApprovedPlanExecutionPrompt(allocator, latest_plan_path.?) catch |err| switch (err) {
                            error.PlanFileNotFound => {
                                setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                                if (use_fullscreen) {
                                    var note_buf: [512]u8 = undefined;
                                    const note = std.fmt.bufPrint(&note_buf, "approved plan file missing: {s} | regenerate in planning mode", .{latest_plan_path.?}) catch "approved plan file missing";
                                    try transcript.appendLine(allocator, note);
                                    try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                                } else {
                                    try writer.print("approved plan file missing: {s}\nregenerate in planning mode first\n", .{latest_plan_path.?});
                                }
                                continue;
                            },
                            else => return err,
                        };
                        if (queued_prompt) |existing| allocator.free(existing);
                        queued_prompt = generated;
                        queued_prompt_restore_to_editor = false;
                        plan_approved_pending = true;
                        setHint(&runtime_hint_buf, &runtime_hint_len, "running: executing approved plan");

                        if (use_fullscreen) {
                            try transcript.appendLine(allocator, "plan approved -> executing now");
                            try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                        } else {
                            try writer.writeAll("plan approved -> executing now\n");
                        }
                        continue;
                    },
                    .discuss => {
                        mode = .brainstorm;
                        setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                        if (use_fullscreen) {
                            try transcript.appendLine(allocator, "plan left unapproved -> switched to brainstorm mode");
                            try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                        } else {
                            try writer.writeAll("plan left unapproved -> switched to brainstorm mode\n");
                        }
                        continue;
                    },
                    .cancel => {
                        clearOwnedOptional(allocator, &latest_plan_path);
                        setHint(&runtime_hint_buf, &runtime_hint_len, "idle: waiting for your input");
                        if (use_fullscreen) {
                            try transcript.appendLine(allocator, PLAN_NOT_APPROVED_NOTE);
                            try renderFullScreen(writer, &transcript, true, "", scroll_offset, runtime_hint_buf[0..runtime_hint_len], mode, options);
                        } else {
                            try writer.writeAll("plan not approved \xc2\xb7 ask for changes, or plan again\n");
                        }
                        continue;
                    },
                }
            }
        }
    }
}

const testing = std.testing;
const test_helpers = @import("../core/test_helpers.zig");

test "autoModeConfigWrites make_default persists opt-in and default mode" {
    // ui-dialogs-03: the accept-default branch must both mark the opt-in as seen
    // and persist default_mode=auto, mirroring the reference accept-default.
    const w = autoModeConfigWrites(.make_default, false);
    try testing.expect(w.persist_opt_in_seen);
    try testing.expect(w.persist_default_auto);
    try testing.expect(w.enable_session);

    // When already opted in, the opt-in flag is not re-persisted but the default
    // mode still is (the user is explicitly making it their default now).
    const w2 = autoModeConfigWrites(.make_default, true);
    try testing.expect(!w2.persist_opt_in_seen);
    try testing.expect(w2.persist_default_auto);
    try testing.expect(w2.enable_session);
}

test "autoModeConfigWrites enable persists opt-in but not default mode" {
    // ui-dialogs-03: plain enable mirrors the reference `accept`: it records the
    // opt-in but must NOT change the persisted default mode.
    const w = autoModeConfigWrites(.enable, false);
    try testing.expect(w.persist_opt_in_seen);
    try testing.expect(!w.persist_default_auto);
    try testing.expect(w.enable_session);

    const w2 = autoModeConfigWrites(.enable, true);
    try testing.expect(!w2.persist_opt_in_seen);
    try testing.expect(!w2.persist_default_auto);
    try testing.expect(w2.enable_session);
}

test "autoModeConfigWrites disable and keep persist nothing" {
    // ui-dialogs-03: the decline / disable branches write no config and leave the
    // session in non-auto mode.
    inline for (.{ AutoModeChoice.disable, AutoModeChoice.keep }) |choice| {
        const w = autoModeConfigWrites(choice, false);
        try testing.expect(!w.persist_opt_in_seen);
        try testing.expect(!w.persist_default_auto);
        try testing.expect(!w.enable_session);
    }
}

test "auto mode dialog copy carries the security docs link" {
    // ui-dialogs-03: the dialog body must surface the reviewed description and
    // the security docs link (manual-check parity), and must contain no em/en
    // dashes per the project style rule.
    const body = AUTO_MODE_DESCRIPTION ++ " " ++ AUTO_MODE_DOCS_LINE;
    try testing.expect(std.mem.indexOf(u8, body, "https://code.claude.com/docs/en/security") != null);
    try testing.expect(std.mem.indexOf(u8, body, "auto-approves") != null);
    // No long dashes (em U+2014 / en U+2013) anywhere in the copy.
    try testing.expect(std.mem.indexOf(u8, body, "\xe2\x80\x94") == null);
    try testing.expect(std.mem.indexOf(u8, body, "\xe2\x80\x93") == null);
}

test "shouldOpenSessionSwitcher only fires on the bare entrypoints" {
    // Bare forms open the interactive picker.
    try testing.expect(shouldOpenSessionSwitcher("/resume"));
    try testing.expect(shouldOpenSessionSwitcher("/continue"));
    try testing.expect(shouldOpenSessionSwitcher("/sessions"));
    // An argument means direct reload via the command handler, not the picker.
    try testing.expect(!shouldOpenSessionSwitcher("/resume abc123"));
    try testing.expect(!shouldOpenSessionSwitcher("/continue abc123"));
    try testing.expect(!shouldOpenSessionSwitcher("/resume list"));
    // Unrelated input never opens the picker.
    try testing.expect(!shouldOpenSessionSwitcher("/model"));
    try testing.expect(!shouldOpenSessionSwitcher("hello"));
}

test "hasUltraplanKeyword detects standalone token and rewrites to plan" {
    try testing.expect(hasUltraplanKeyword("ultraplan build a dashboard"));
    const rewritten = try replaceUltraplanKeyword(testing.allocator, "ultraplan build a dashboard");
    defer testing.allocator.free(rewritten);
    try testing.expectEqualStrings("plan build a dashboard", rewritten);
}

test "ultraplan keyword is case-insensitive and preserves suffix casing" {
    try testing.expect(hasUltraplanKeyword("Please UltraPlan this feature"));
    const rewritten = try replaceUltraplanKeyword(testing.allocator, "Please UltraPlan this feature");
    defer testing.allocator.free(rewritten);
    try testing.expectEqualStrings("Please Plan this feature", rewritten);
}

test "ultraplan keyword does not auto-route slash input" {
    try testing.expect(!hasUltraplanKeyword("/ask ultraplan"));
    // No trigger -> replaceUltraplanKeyword returns the original text unchanged.
    const rewritten = try replaceUltraplanKeyword(testing.allocator, "/ask ultraplan");
    defer testing.allocator.free(rewritten);
    try testing.expectEqualStrings("/ask ultraplan", rewritten);
}

test "ultraplan keyword skips quoted and path-like occurrences" {
    // Inside backticks.
    try testing.expect(!hasUltraplanKeyword("run `ultraplan` here"));
    // Inside double quotes.
    try testing.expect(!hasUltraplanKeyword("the word \"ultraplan\" is fine"));
    // Inside square brackets (paste-placeholder context).
    try testing.expect(!hasUltraplanKeyword("[ultraplan] tag"));
    // Path-like contexts.
    try testing.expect(!hasUltraplanKeyword("src/ultraplan/foo.ts"));
    try testing.expect(!hasUltraplanKeyword("ultraplan.ts is a file"));
    try testing.expect(!hasUltraplanKeyword("--ultraplan-mode"));
    // A question about the feature should not trigger.
    try testing.expect(!hasUltraplanKeyword("ultraplan?"));
    // Not a word boundary.
    try testing.expect(!hasUltraplanKeyword("ultraplanner mode"));
}

test "ultraplan keyword triggers at sentence end and mid-sentence" {
    try testing.expect(hasUltraplanKeyword("let's ultraplan."));
    const rewritten = try replaceUltraplanKeyword(testing.allocator, "let's ultraplan.");
    defer testing.allocator.free(rewritten);
    try testing.expectEqualStrings("let's plan.", rewritten);
}

test "deriveThinkingTopicTitle maps common progress text" {
    var out: [96]u8 = undefined;
    const topic = deriveThinkingTopicTitle("calling model deepseek/deepseek-chat", &out);
    try testing.expectEqualStrings("Calling Model", topic);
}

test "writeWelcomeHeader (legacy_banner=true) matches the fullscreen banner's card border and Quick reference section" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    // Empty workspace: skips the git-history tip and the /init nudge (both
    // gated on status_workspace.len > 0), so the test stays hermetic and
    // focuses on the always-present structure this gap is about.
    const options = Options{
        .app_version = "test",
        .status_provider = "anthropic",
        .status_model = "claude",
        .status_workspace = "",
        .status_approval_mode = "tiered-auto",
        .color_enabled = false,
        .legacy_banner = true,
    };
    try writeWelcomeHeader(testing.allocator, buf.writer(), options);

    const out = buf.items();
    try testing.expect(std.mem.indexOf(u8, out, "+----") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Quick reference") != null);
    try testing.expect(std.mem.indexOf(u8, out, "type") != null);
    try testing.expect(std.mem.indexOf(u8, out, "@file") != null);
}

test "writeWelcomeHeader (default) shows the condensed glyph header and no terminal-workbench card" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    const options = Options{
        .app_version = "0.12.50",
        .status_provider = "mock",
        .status_model = "mock-agent",
        .status_workspace = "",
        .status_approval_mode = "tiered-auto",
        .color_enabled = false,
    };
    try writeWelcomeHeader(testing.allocator, buf.writer(), options);

    const out = buf.items();
    try testing.expect(std.mem.indexOf(u8, out, "zcode v0.12.50") != null);
    try testing.expect(std.mem.indexOf(u8, out, "mock-agent \xc2\xb7 mock") != null);
    // The mascot glyph's five-wide filled body row.
    try testing.expect(std.mem.indexOf(u8, out, figures.CONDENSED_LOGO_ROWS[1]) != null);
    try testing.expect(std.mem.indexOf(u8, out, "terminal workbench") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Quick reference") == null);
}

// identity-leak: zcode must never claim to be Claude Code or Anthropic in
// any USER-VISIBLE surface. Source comments explaining parity intent are
// fine (and plentiful, deliberately, throughout this file); what must
// never appear is a rendered string a real session would print. Locks in
// the every welcome-banner variant (condensed default, legacy inline,
// and the fullscreen-transcript equivalents) plus the sectioned
// /status-style panel this package owns, rather than relying solely on a
// point-in-time grep.
test "identity-leak: welcome banners never self-identify as Claude Code or Anthropic" {
    const allocator = testing.allocator;

    const assertClean = struct {
        fn check(text: []const u8) !void {
            try testing.expect(std.mem.indexOf(u8, text, "Claude Code") == null);
            try testing.expect(std.mem.indexOf(u8, text, "Anthropic") == null);
        }
    }.check;

    // Non-fullscreen: condensed (2.1.261-parity default) and legacy banner.
    inline for (.{ false, true }) |legacy| {
        var buf = std_io.StringBuilder.init(allocator);
        defer buf.deinit();
        const options = Options{
            .app_version = "0.12.50",
            .status_provider = "anthropic",
            .status_model = "claude-opus-4-6",
            .status_workspace = "",
            .status_approval_mode = "tiered-auto",
            .color_enabled = false,
            .legacy_banner = legacy,
        };
        try writeWelcomeHeader(allocator, buf.writer(), options);
        try assertClean(buf.items());
    }

    // Fullscreen-transcript equivalents (appendWelcomeBanner{,Legacy}).
    inline for (.{ false, true }) |legacy| {
        var transcript = UiTranscript.init(allocator, 200);
        defer transcript.deinit(allocator);
        const options = Options{
            .app_version = "0.12.50",
            .status_provider = "anthropic",
            .status_model = "claude-opus-4-6",
            .status_workspace = "",
            .status_approval_mode = "tiered-auto",
            .color_enabled = false,
            .legacy_banner = legacy,
        };
        try appendWelcomeBanner(allocator, &transcript, options);
        for (transcript.lines.items) |line| try assertClean(line);
    }
}

test "writeWelcomeHeader (default) is the mark and three rows, and still counts the onboarding view" {
    // regression fix: `writeWelcomeHeader` -> `onboarding.shouldShowProjectOnboarding`
    // resolves the REAL `$HOME/.zcode/state.json` (paths.resolve reads the
    // process's actual HOME) to decide whether the seen-count cap has been
    // hit. Without a HOME override this test raced every other zcode
    // process on the machine (including concurrent `zig build test` runs in
    // sibling worktrees) reading/writing that SAME shared file, making the
    // "seen_count >= 4 => hide the nudge" check flip nondeterministically
    // (a verifier-reported flake). Point HOME at a private, empty tmp dir --
    // matching the established `setOverride("HOME", root)` pattern already
    // used elsewhere in this file -- so this test's state.json is nobody
    // else's.
    const env_mod = @import("../core/env.zig");
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const fake_home = try test_helpers.tmpDirCwd(testing.allocator, &home_tmp);
    defer testing.allocator.free(fake_home);
    try env_mod.setOverride("HOME", fake_home);
    defer env_mod.clearOverrides();

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const options = Options{
        .app_version = "0.12.50",
        .status_provider = "mock",
        .status_model = "mock-agent",
        .status_workspace = cwd,
        .status_approval_mode = "tiered-auto",
        .color_enabled = false,
    };
    try writeWelcomeHeader(testing.allocator, buf.writer(), options);

    const out = buf.items();
    try testing.expect(std.mem.indexOf(u8, out, "run /init") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Quick reference") == null);
    try testing.expect(std.mem.indexOf(u8, out, "terminal workbench") == null);

    // The tip row is gone, but each banner still counts as an onboarding
    // view: after four of them the legacy card's nudge has graduated.
    try testing.expect(onboarding_mod.shouldShowProjectOnboarding(testing.allocator, cwd));
    for (0..3) |_| try writeWelcomeHeader(testing.allocator, buf.writer(), options);
    try testing.expect(!onboarding_mod.shouldShowProjectOnboarding(testing.allocator, cwd));
}

test "trust gate copy asks for trust, warns about unprompted effects, and offers the I-trust-this-folder option" {
    try testing.expectEqualStrings("Accessing workspace:", TRUST_GATE_TITLE);
    try testing.expectEqualStrings("No, exit", TRUST_GATE_CHOICES[0]);
    try testing.expectEqualStrings("Yes, I trust this folder", TRUST_GATE_CHOICES[1]);

    var list = std.array_list.Managed([]const u8).init(testing.allocator);
    defer list.deinit();
    const caps = [_][]const u8{"This folder pre-approves 2 tool permission(s)"};
    buildTrustGateBodyLines(&list, &caps);

    try testing.expectEqualStrings(TRUST_GATE_INTRO, list.items[0]);
    try testing.expect(std.mem.indexOf(u8, TRUST_GATE_INTRO, "trust this folder") != null);
    try testing.expect(std.mem.indexOf(u8, TRUST_GATE_INTRO, "look through what it contains") != null);
    try testing.expectEqualStrings("This folder pre-approves 2 tool permission(s)", list.items[2]);
    try testing.expectEqualStrings(TRUST_GATE_CLOSING, list.items[list.items.len - 1]);
    try testing.expect(std.mem.indexOf(u8, TRUST_GATE_CLOSING, "no further prompt") != null);
}

test "trust gate body falls back to a no-capabilities line when none are detected" {
    var list = std.array_list.Managed([]const u8).init(testing.allocator);
    defer list.deinit();
    const no_caps = [_][]const u8{};
    buildTrustGateBodyLines(&list, &no_caps);
    var found = false;
    for (list.items) |line| {
        if (std.mem.eql(u8, line, "No project MCP servers, hooks, or command helpers detected.")) found = true;
    }
    try testing.expect(found);
}

test "togglePrimaryMode cycles all three modes" {
    try testing.expect(togglePrimaryMode(.execution) == .planning);
    try testing.expect(togglePrimaryMode(.planning) == .brainstorm);
    try testing.expect(togglePrimaryMode(.brainstorm) == .execution);
    try testing.expect(togglePrimaryMode(.review) == .execution);
}

test "transcriptWindowRows accounts for bottom margin" {
    const options = Options{
        .bottom_margin_rows = 2,
    };
    try testing.expectEqual(@as(usize, 20), transcriptWindowRows(30, options));
}

test "composeStatusHint merges runtime and input hints" {
    var out: [320]u8 = undefined;
    const merged = composeStatusHint(&out, "idle: waiting for your input", "tab: /help");
    try testing.expectEqualStrings("idle: waiting for your input | tab: /help", merged);
    const runtime_only = composeStatusHint(&out, "running: processing turn", "");
    try testing.expectEqualStrings("running: processing turn", runtime_only);
}

test "defaultInputHint surfaces palette and shortcuts on an empty prompt" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("?: shortcuts, ctrl+x h: palette, Tab Tab: density", defaultInputHint(&buf, "", .{}));
    try testing.expectEqualStrings("tab: /help", defaultInputHint(&buf, "typed", .{}));
}

test "prompt notification queue keeps newest distinct notices" {
    var notices = UiNotificationQueue{};
    notices.push("First", "alpha", "note", .plain);
    notices.push("Second", "beta", "note", .plain);
    notices.push("Third", "gamma", "note", .plain);
    notices.push("Fourth", "delta", "note", .plain);
    notices.push("Fifth", "epsilon", "note", .plain);

    try testing.expectEqual(@as(usize, MAX_UI_NOTIFICATIONS), notices.count);
    try testing.expectEqualStrings("Second", notices.title_items[0]);
    try testing.expectEqualStrings("Fifth", notices.title_items[3]);

    notices.push("Third", "gamma", "note", .plain);
    try testing.expectEqual(@as(usize, MAX_UI_NOTIFICATIONS), notices.count);
    try testing.expectEqualStrings("Third", notices.title_items[3]);
}

test "buildPromptStripItems includes notices and runtime banner" {
    var strip = PromptStripItems{};
    const queue_snapshot = QueuePreviewSnapshot{};
    const task_notifications = TaskNotificationStripState{};
    var notices = UiNotificationQueue{};
    notices.push("Image pasted", "diagram.png", "image", .plain);
    notices.push("Keybindings reloaded", "prompt-side bindings updated", "keys", .accent);

    var runtime_banner = RuntimeStripBanner{};
    buildRuntimeStripBanner(&runtime_banner, "tmux:main", "worktree:feature/ui", "agent:planner");

    buildPromptStripItems(
        &strip,
        null,
        false,
        false,
        &queue_snapshot,
        &task_notifications,
        null,
        &notices,
        0,
        &runtime_banner,
    );

    try testing.expectEqual(@as(usize, 3), strip.count);
    try testing.expectEqual(repl_footer_mod.StripKind.notification, strip.items[0].kind);
    try testing.expectEqualStrings("Image pasted", strip.items[0].title);
    try testing.expectEqual(repl_footer_mod.StripKind.notification, strip.items[1].kind);
    try testing.expectEqual(repl_footer_mod.StripKind.runtime, strip.items[2].kind);
    try testing.expectEqualStrings("Agent session", strip.items[2].title);
    try testing.expect(std.mem.indexOf(u8, strip.items[2].body, "agent:planner") != null);
    try testing.expect(std.mem.indexOf(u8, strip.items[2].body, "tmux:main") != null);
}

test "buildPromptStripItems shows a sandbox-violation hint with the count" {
    var strip = PromptStripItems{};
    const queue_snapshot = QueuePreviewSnapshot{};
    const task_notifications = TaskNotificationStripState{};
    const notices = UiNotificationQueue{};
    const runtime_banner = RuntimeStripBanner{};

    buildPromptStripItems(
        &strip,
        null,
        false,
        false,
        &queue_snapshot,
        &task_notifications,
        null,
        &notices,
        3,
        &runtime_banner,
    );

    try testing.expectEqual(@as(usize, 1), strip.count);
    try testing.expectEqual(repl_footer_mod.StripKind.notification, strip.items[0].kind);
    try testing.expect(std.mem.indexOf(u8, strip.items[0].title, "3 sandbox violations") != null);
    try testing.expect(std.mem.indexOf(u8, strip.items[0].body, "ctrl+o for details") != null);
}

test "buildPromptStripItems omits the sandbox hint when the count is zero" {
    var strip = PromptStripItems{};
    const queue_snapshot = QueuePreviewSnapshot{};
    const task_notifications = TaskNotificationStripState{};
    const notices = UiNotificationQueue{};
    const runtime_banner = RuntimeStripBanner{};

    buildPromptStripItems(
        &strip,
        null,
        false,
        false,
        &queue_snapshot,
        &task_notifications,
        null,
        &notices,
        0,
        &runtime_banner,
    );

    try testing.expectEqual(@as(usize, 0), strip.count);
}

test "buildPromptStripItems uses singular noun for one sandbox violation" {
    var strip = PromptStripItems{};
    const queue_snapshot = QueuePreviewSnapshot{};
    const task_notifications = TaskNotificationStripState{};
    const notices = UiNotificationQueue{};
    const runtime_banner = RuntimeStripBanner{};

    buildPromptStripItems(
        &strip,
        null,
        false,
        false,
        &queue_snapshot,
        &task_notifications,
        null,
        &notices,
        1,
        &runtime_banner,
    );

    try testing.expectEqual(@as(usize, 1), strip.count);
    try testing.expect(std.mem.indexOf(u8, strip.items[0].title, "1 sandbox violation") != null);
    // Must not pluralize when count == 1.
    try testing.expect(std.mem.indexOf(u8, strip.items[0].title, "violations") == null);
}

test "prompt history recalls previous prompts and restores the draft" {
    var history = PromptHistoryState.init(testing.allocator);
    defer history.deinit(testing.allocator);
    var attachments = repl_attachments_mod.Store.init(testing.allocator);
    defer attachments.deinit(testing.allocator);

    try history.append(testing.allocator, "first prompt");
    try history.append(testing.allocator, "second prompt");

    var input_buf = std_io.StringBuilder.init(testing.allocator);
    defer input_buf.deinit();
    try replaceInput(&input_buf, "draft text");
    var cursor: usize = input_buf.items().len;

    try testing.expect(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("second prompt", input_buf.items());
    try testing.expectEqual(input_buf.items().len, cursor);

    try testing.expect(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("first prompt", input_buf.items());

    try testing.expect(!(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments)));
    try testing.expectEqualStrings("first prompt", input_buf.items());

    try testing.expect(try history.recallNext(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("second prompt", input_buf.items());

    try testing.expect(try history.recallNext(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("draft text", input_buf.items());
    try testing.expectEqual(@as(usize, 0), history.browse_index);
    try testing.expect(history.draft == null);
}

// Bench tui `up-arrow-recalls-a-prompt-from-before-slash-clear`: zcode
// records its own slash commands in history, so the first Up after `/clear`
// recalls `/clear` itself -- and while that text is in the prompt the command
// menu used to take over Up, so no further press could reach the prompt
// behind it. `browsing()` is what keeps recall in charge of Up/Down for as
// long as it is walking the ring.
test "prompt history reports browsing from the first recall until the draft is back" {
    var history = PromptHistoryState.init(testing.allocator);
    defer history.deinit(testing.allocator);
    var attachments = repl_attachments_mod.Store.init(testing.allocator);
    defer attachments.deinit(testing.allocator);

    try history.append(testing.allocator, "Note BENCHTUI-HISTORY-KEPT-17 for me.");
    try history.append(testing.allocator, "/clear");

    var input_buf = std_io.StringBuilder.init(testing.allocator);
    defer input_buf.deinit();
    var cursor: usize = 0;

    try testing.expect(!history.browsing());

    try testing.expect(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("/clear", input_buf.items());
    try testing.expect(history.browsing());

    // The second press has to get past the recalled command.
    try testing.expect(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("Note BENCHTUI-HISTORY-KEPT-17 for me.", input_buf.items());
    try testing.expect(history.browsing());

    // A third press clamps at the oldest entry rather than wrapping.
    try testing.expect(!(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments)));
    try testing.expectEqualStrings("Note BENCHTUI-HISTORY-KEPT-17 for me.", input_buf.items());

    try testing.expect(try history.recallNext(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expect(try history.recallNext(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expect(!history.browsing());
}

// The documented order: "recall then lists the new session's prompts first,
// with earlier sessions' prompts after them." `recallPrev` walks backwards,
// so the seeded entries have to sit IN FRONT of this session's own.
test "a seeded ring recalls this session's prompts before earlier sessions'" {
    var history = PromptHistoryState.init(testing.allocator);
    defer history.deinit(testing.allocator);
    var attachments = repl_attachments_mod.Store.init(testing.allocator);
    defer attachments.deinit(testing.allocator);

    // What `loadWorkspacePrompts` hands back is most-recent first, and
    // `seedFromWorkspace` reverses it; stand in for that here.
    try history.append(testing.allocator, "older session, earlier");
    try history.append(testing.allocator, "older session, later");
    // Then this session submits one.
    try history.append(testing.allocator, "this session");

    var input_buf = std_io.StringBuilder.init(testing.allocator);
    defer input_buf.deinit();
    var cursor: usize = 0;

    try testing.expect(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("this session", input_buf.items());
    try testing.expect(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("older session, later", input_buf.items());
    try testing.expect(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("older session, earlier", input_buf.items());
}

test "prompt history recall materializes pasted attachment mentions into structured tokens" {
    var history = PromptHistoryState.init(testing.allocator);
    defer history.deinit(testing.allocator);
    var attachments = repl_attachments_mod.Store.init(testing.allocator);
    defer attachments.deinit(testing.allocator);

    try history.append(testing.allocator, "@\"/tmp/zcode-pasted-images/clip 1.png\"");

    var input_buf = std_io.StringBuilder.init(testing.allocator);
    defer input_buf.deinit();
    var cursor: usize = 0;

    try testing.expect(try history.recallPrev(testing.allocator, &input_buf, &cursor, &attachments));
    try testing.expectEqualStrings("<@image:1>", input_buf.items());
    try testing.expectEqualStrings("/tmp/zcode-pasted-images/clip 1.png", attachments.get(1).?.path);
}

test "movePromptCursorVertical prefers in-prompt vertical movement before history edges" {
    const input = "abc\ndef\nghi";
    var cursor: usize = 5;

    try testing.expect(movePromptCursorVertical(">", input, &cursor, 20, .up));
    try testing.expectEqual(@as(usize, 1), cursor);

    try testing.expect(movePromptCursorVertical(">", input, &cursor, 20, .down));
    try testing.expectEqual(@as(usize, 5), cursor);

    try testing.expect(movePromptCursorVertical(">", input, &cursor, 20, .down));
    try testing.expectEqual(@as(usize, 9), cursor);

    try testing.expect(movePromptCursorVertical(">", input, &cursor, 20, .up));
    try testing.expectEqual(@as(usize, 5), cursor);
}

test "movePromptCursorVertical handles wrapped prompt rows" {
    const input = "abcdef";

    var middle_cursor: usize = 4;
    try testing.expect(movePromptCursorVertical(">", input, &middle_cursor, 8, .up));
    try testing.expectEqual(@as(usize, 1), middle_cursor);

    try testing.expect(movePromptCursorVertical(">", input, &middle_cursor, 8, .down));
    try testing.expectEqual(@as(usize, 3), middle_cursor);

    var top_cursor: usize = 1;
    try testing.expect(!movePromptCursorVertical(">", input, &top_cursor, 8, .up));

    var bottom_cursor: usize = input.len;
    try testing.expect(!movePromptCursorVertical(">", input, &bottom_cursor, 8, .down));
}

test "attachment helper navigation treats chips as focused units" {
    const text = "a <@image:1> b <@paste:2>";
    const first = std.mem.indexOf(u8, text, "<@image:1>").?;
    const second = std.mem.indexOf(u8, text, "<@paste:2>").?;

    try testing.expect(focusedAttachmentToken(text, first) != null);
    try testing.expectEqual(second, nextAttachmentCursor(text, first));
    try testing.expectEqual(first, previousAttachmentCursor(text, second));
    try testing.expectEqual(first + "<@image:1>".len, exitAttachmentCursor(text, first));
    const remove = attachmentRemoveRange(text, first).?;
    try testing.expectEqualStrings("<@image:1> ", text[remove.start..remove.end]);
}

test "computePromptSuggestion only shows on first empty prompt" {
    try testing.expectEqualStrings("explain src/main.zig", computePromptSuggestion("explain src/main.zig", "", 0));
    try testing.expectEqualStrings("", computePromptSuggestion("explain src/main.zig", "typed", 0));
    try testing.expectEqualStrings("", computePromptSuggestion("explain src/main.zig", "", 1));
}

test "collectStarterSuggestions keeps workspace and recent prompts distinct" {
    var selection: usize = 1;
    const starters = collectStarterSuggestions("explain src/main.zig", "summarize latest diff", "", 0, &selection);
    try testing.expectEqual(@as(usize, 2), starters.count);
    try testing.expectEqualStrings("explain src/main.zig", starters.items[0].text);
    try testing.expectEqualStrings("summarize latest diff", starters.items[1].text);
    try testing.expectEqualStrings("start", starters.items[0].tag);
    try testing.expectEqualStrings("recent", starters.items[1].tag);
    try testing.expectEqual(@as(usize, 1), selection);
}

test "appendStarterFooterRows marks the selected starter row" {
    var selection: usize = 1;
    const starters = collectStarterSuggestions("first", "second", "", 0, &selection);
    var footer_rows = PromptFooterRows{};
    appendStarterFooterRows(&footer_rows, starters.visible(), selection);
    try testing.expectEqual(@as(usize, 2), footer_rows.count);
    try testing.expectEqual(@as(?usize, 1), footer_rows.selected_index);
    try testing.expectEqualStrings("first", footer_rows.visible()[0].primary);
    try testing.expectEqualStrings("second", footer_rows.visible()[1].primary);
}

test "buildTuiCommandMessage reports the active renderer for the bare form" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("tui renderer: fullscreen", buildTuiCommandMessage(&buf, "", true));
    try testing.expectEqualStrings("tui renderer: default", buildTuiCommandMessage(&buf, "", false));
}

test "buildTuiCommandMessage confirms a no-op when the requested renderer is already active" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("tui renderer already fullscreen", buildTuiCommandMessage(&buf, "fullscreen", true));
    try testing.expectEqualStrings("tui renderer already default", buildTuiCommandMessage(&buf, "default", false));
}

test "buildTuiCommandMessage explains that switching mid-session isn't supported, with a relaunch hint" {
    var buf: [256]u8 = undefined;
    const msg = buildTuiCommandMessage(&buf, "fullscreen", false);
    try testing.expect(std.mem.indexOf(u8, msg, "isn't supported yet") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "--no-fullscreen") != null);
}

test "buildTuiCommandMessage rejects an unknown argument with a usage line" {
    var buf: [256]u8 = undefined;
    const msg = buildTuiCommandMessage(&buf, "bogus", true);
    try testing.expect(std.mem.indexOf(u8, msg, "usage: /tui") != null);
}

test "isShellModePrefixOnly sees shell mode with nothing typed after the prefix" {
    try testing.expect(isShellModePrefixOnly("!"));
    // Trailing whitespace is still "nothing typed".
    try testing.expect(isShellModePrefixOnly("! "));
    try testing.expect(isShellModePrefixOnly("!\t"));
}

test "isShellModePrefixOnly leaves a shell command, a prompt and an empty line alone" {
    // A command has been typed: Escape must not throw it away, because the
    // documented exit is only "on an empty prompt".
    try testing.expect(!isShellModePrefixOnly("!npm test"));
    try testing.expect(!isShellModePrefixOnly("! npm test"));
    // Not shell mode at all.
    try testing.expect(!isShellModePrefixOnly(""));
    try testing.expect(!isShellModePrefixOnly("hello"));
    // `!!` is the history-expansion form the `!` fast-path deliberately
    // excludes, so it is not a bare shell-mode prefix either.
    try testing.expect(!isShellModePrefixOnly("!!"));
}

test "classifyIdleEscapePress shows the clear hint on the first press, then clears on the second" {
    const first = classifyIdleEscapePress(1_000, 0, 0, false);
    try testing.expectEqual(IdleEscapeOutcome.show_hint, first.outcome);
    try testing.expectEqual(@as(usize, 1), first.next_press_count);

    const second = classifyIdleEscapePress(1_500, 1_000, first.next_press_count, false);
    try testing.expectEqual(IdleEscapeOutcome.clear_input, second.outcome);
    try testing.expectEqual(@as(usize, 0), second.next_press_count);
}

test "classifyIdleEscapePress opens the rewind picker on a double-tap with an empty composer" {
    const first = classifyIdleEscapePress(1_000, 0, 0, true);
    try testing.expectEqual(IdleEscapeOutcome.none, first.outcome);
    try testing.expectEqual(@as(usize, 1), first.next_press_count);

    const second = classifyIdleEscapePress(1_200, 1_000, first.next_press_count, true);
    try testing.expectEqual(IdleEscapeOutcome.open_rewind, second.outcome);
}

test "classifyIdleEscapePress resets the count once the window has elapsed" {
    const first = classifyIdleEscapePress(1_000, 0, 0, false);
    try testing.expectEqual(@as(usize, 1), first.next_press_count);

    // Second press arrives 5s later (window is 3s) -- treated as a fresh
    // first press, not the completion of a double-tap.
    const late = classifyIdleEscapePress(6_000, 1_000, first.next_press_count, false);
    try testing.expectEqual(IdleEscapeOutcome.show_hint, late.outcome);
    try testing.expectEqual(@as(usize, 1), late.next_press_count);
}

test "computeIdlePlaceholder shows the queued-message hint before its budget is exhausted" {
    var buf: [220]u8 = undefined;
    const shown = computeIdlePlaceholder(&buf, true, 0, "fix lint errors", "start");
    try testing.expectEqualStrings("Press up to edit queued messages", shown);

    const still_shown = computeIdlePlaceholder(&buf, true, QUEUED_UP_HINT_TICK_CAP - 1, "fix lint errors", "start");
    try testing.expectEqualStrings("Press up to edit queued messages", still_shown);
}

test "computeIdlePlaceholder falls back once the queued-message hint budget is exhausted or the queue is empty" {
    var buf: [220]u8 = undefined;
    const budget_exhausted = computeIdlePlaceholder(&buf, true, QUEUED_UP_HINT_TICK_CAP, "fix lint errors", "start");
    try testing.expectEqualStrings("Try \"fix lint errors\"", budget_exhausted);

    const queue_empty = computeIdlePlaceholder(&buf, false, 0, "fix lint errors", "start");
    try testing.expectEqualStrings("Try \"fix lint errors\"", queue_empty);
}

test "computeIdlePlaceholder wraps a start-tagged example in Try quotes but leaves a recent prompt bare" {
    var buf: [220]u8 = undefined;
    const example = computeIdlePlaceholder(&buf, false, 0, "refactor src/core/format.zig", "start");
    try testing.expectEqualStrings("Try \"refactor src/core/format.zig\"", example);

    const recent = computeIdlePlaceholder(&buf, false, 0, "add a test for the parser", "recent");
    try testing.expectEqualStrings("add a test for the parser", recent);

    try testing.expectEqualStrings("", computeIdlePlaceholder(&buf, false, 0, "", ""));
}

test "extractReferenceToken finds active @file tokens" {
    const token = extractReferenceToken("inspect @src/main.zig now", "inspect @src/ma".len).?;
    try testing.expectEqual(@as(usize, 8), token.start);
    try testing.expectEqual(@as(usize, 21), token.end);
    try testing.expectEqualStrings("src/main.zig", token.query);
    try testing.expect(!token.quoted);
}

test "extractReferenceToken supports quoted @file tokens" {
    const token = extractReferenceToken("inspect @\"my file.zig\"", "inspect @\"my fi".len).?;
    try testing.expectEqual(@as(usize, 8), token.start);
    try testing.expectEqual(@as(usize, 22), token.end);
    try testing.expectEqualStrings("my file.zig", token.query);
    try testing.expect(token.quoted);
}

test "formatReferenceCompletion quotes paths with spaces" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("@src/main.zig ", formatReferenceCompletion(buf[0..], "src/main.zig", false, true, true));
    try testing.expectEqualStrings("@\"docs/My File.md\" ", formatReferenceCompletion(buf[0..], "docs/My File.md", false, true, true));
    try testing.expectEqualStrings("@\"docs/My File", formatReferenceCompletion(buf[0..], "docs/My File", true, false, false));
}

test "collectReferenceSuggestions ranks workspace file matches" {
    const items = [_]repl_quick_open_mod.Item{
        .{ .path = @constCast("README.md") },
        .{ .path = @constCast("src/main.zig") },
        .{ .path = @constCast("src/repl_render.zig") },
    };
    var dynamic = DynamicCommandSuggestionCache.init(testing.allocator);
    defer dynamic.deinit(testing.allocator);

    const suggestions = collectReferenceSuggestions(items[0..], &dynamic, "@re", 3);
    try testing.expectEqual(@as(usize, 2), suggestions.count);
    const visible = suggestions.visible();
    try testing.expectEqualStrings("README.md", visible[0].text);
    try testing.expectEqualStrings("src/repl_render.zig", visible[1].text);
}

test "collectReferenceSuggestions includes dynamic agent and mcp items" {
    const items = [_]repl_quick_open_mod.Item{};
    var dynamic = DynamicCommandSuggestionCache.init(testing.allocator);
    defer dynamic.deinit(testing.allocator);
    try dynamic.items.append(.{
        .source = .agent,
        .text = try testing.allocator.dupe(u8, "agent:planner"),
        .primary = try testing.allocator.dupe(u8, "agent:planner"),
        .secondary = try testing.allocator.dupe(u8, "planning specialist"),
    });
    try dynamic.items.append(.{
        .source = .mcp_resource,
        .text = try testing.allocator.dupe(u8, "mcp:docs:file://guide"),
        .primary = try testing.allocator.dupe(u8, "mcp resource:docs/guide"),
        .secondary = try testing.allocator.dupe(u8, "project guide"),
    });

    const suggestions = collectReferenceSuggestions(items[0..], &dynamic, "@plan", "@plan".len);
    try testing.expectEqual(@as(usize, 1), suggestions.count);
    try testing.expectEqualStrings("agent:planner", suggestions.visible()[0].text);
    try testing.expectEqual(repl_footer_mod.SuggestionSource.agent, suggestions.visible()[0].source);
}

test "matchesCommandQuery: prefix, substring, and subsequence" {
    // Prefix.
    try testing.expect(matchesCommandQuery("dep", "deploy"));
    // Subsequence (chars in order, not contiguous).
    try testing.expect(matchesCommandQuery("dpl", "deploy"));
    // Substring (not a prefix).
    try testing.expect(matchesCommandQuery("plo", "deploy"));
    // Empty query matches anything.
    try testing.expect(matchesCommandQuery("", "deploy"));
    // No match: a char missing or out of order.
    try testing.expect(!matchesCommandQuery("xyz", "deploy"));
    try testing.expect(!matchesCommandQuery("ode", "deploy")); // 'o' before 'd'? no 'd' after -> subsequence fails
}

fn testNoUsage(_: []const u8) f64 {
    return 0;
}

fn testUsageBoostDeploy(name: []const u8) f64 {
    if (std.mem.eql(u8, name, "deploy")) return 5;
    return 0;
}

test "collectCommandSuggestions orders a higher usage score first" {
    var dynamic = DynamicCommandSuggestionCache.init(testing.allocator);
    defer dynamic.deinit(testing.allocator);
    // Two custom commands that both prefix-match "/d": "/deploy" and "/docs".
    // With equal match-rank, usage score breaks the tie; "deploy" has score 5.
    try dynamic.items.append(.{
        .source = .command,
        .text = try testing.allocator.dupe(u8, "/docs"),
        .primary = try testing.allocator.dupe(u8, "command:docs"),
        .secondary = try testing.allocator.dupe(u8, "open docs"),
    });
    try dynamic.items.append(.{
        .source = .command,
        .text = try testing.allocator.dupe(u8, "/deploy"),
        .primary = try testing.allocator.dupe(u8, "command:deploy"),
        .secondary = try testing.allocator.dupe(u8, "deploy app"),
    });

    const ranked = collectCommandSuggestionsWith("/d", &dynamic, testUsageBoostDeploy);
    const visible = ranked.visible();
    try testing.expect(visible.len >= 2);
    try testing.expectEqualStrings("/deploy", visible[0].text);

    // With no usage boost, equal-rank candidates fall back to alphabetical:
    // "deploy" still precedes "docs" by name.
    const flat = collectCommandSuggestionsWith("/d", &dynamic, testNoUsage);
    const flat_visible = flat.visible();
    try testing.expect(flat_visible.len >= 2);
    try testing.expectEqualStrings("/deploy", flat_visible[0].text);
}

test "collectCommandSuggestions ranks a prefix match above a subsequence match" {
    var dynamic = DynamicCommandSuggestionCache.init(testing.allocator);
    defer dynamic.deinit(testing.allocator);
    // "/deploy" prefix-matches "/de"; "/decode" also prefix-matches; "/dxe"
    // would only subsequence-match. Use a query that prefix-hits one and
    // subsequence-hits the other to confirm prefix wins.
    try dynamic.items.append(.{
        .source = .command,
        .text = try testing.allocator.dupe(u8, "/xdeploy"), // subsequence for "dep"
        .primary = try testing.allocator.dupe(u8, "command:xdeploy"),
        .secondary = try testing.allocator.dupe(u8, ""),
    });
    try dynamic.items.append(.{
        .source = .command,
        .text = try testing.allocator.dupe(u8, "/deploy"), // prefix for "/dep"
        .primary = try testing.allocator.dupe(u8, "command:deploy"),
        .secondary = try testing.allocator.dupe(u8, ""),
    });

    const ranked = collectCommandSuggestionsWith("/dep", &dynamic, testNoUsage);
    const visible = ranked.visible();
    try testing.expect(visible.len >= 2);
    // "/deploy" is a substring/prefix hit (higher rank) than the subsequence
    // hit "/xdeploy".
    try testing.expectEqualStrings("/deploy", visible[0].text);
}

test "computeInlineGhostText returns slash and reference completion suffixes" {
    var ghost_buf: [128]u8 = undefined;
    const no_refs = ReferenceSuggestions{};

    // "/mo" reaches "/mode", "/model" and "/models": their shared "/mode" is
    // the completion. (Sub-commands such as "/mode planning" are not offered
    // until "/mode" itself is typed.)
    try testing.expectEqualStrings("de", computeInlineGhostText(ghost_buf[0..], "/mo", 3, 0, false, &no_refs, 0, false));
    try testing.expectEqualStrings("e", computeInlineGhostText(ghost_buf[0..], "/mod", 4, 0, false, &no_refs, 0, false));

    const suggestions = collectSlashSuggestions("/m");
    try testing.expect(suggestions.total_matches > 1);
    try testing.expectEqualStrings("", computeInlineGhostText(ghost_buf[0..], "/m", 1, 0, false, &no_refs, 0, false));

    const items = [_]repl_quick_open_mod.Item{
        .{ .path = @constCast("src/main.zig") },
    };
    var dynamic = DynamicCommandSuggestionCache.init(testing.allocator);
    defer dynamic.deinit(testing.allocator);
    const reference_suggestions = collectReferenceSuggestions(items[0..], &dynamic, "@src/ma", "@src/ma".len);
    try testing.expectEqualStrings("in.zig ", computeInlineGhostText(ghost_buf[0..], "@src/ma", "@src/ma".len, 0, false, &reference_suggestions, 0, false));
}

test "repl-slash-04: !cmd streams and still captures output for the transcript framing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var fullscreen = false;

    const capture = try runBashInputCommand(
        testing.allocator,
        buf.writer(),
        &fullscreen,
        ".",
        "echo hello; echo oops 1>&2",
    );
    defer capture.deinit(testing.allocator);

    try testing.expectEqualStrings("hello\n", capture.stdout);
    try testing.expectEqualStrings("oops\n", capture.stderr);
    // Not fullscreen, so the alt screen was never toggled.
    try testing.expect(!fullscreen);
    try testing.expectEqualStrings("", buf.items());
}

test "repl-slash-04: !cmd is interrupted at its timeout instead of wedging the session" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const setenv = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    _ = setenv.setenv("ZCODE_BASH_INPUT_TIMEOUT_SECONDS", "1", 1);
    defer _ = setenv.unsetenv("ZCODE_BASH_INPUT_TIMEOUT_SECONDS");
    try testing.expectEqual(@as(u64, 1), bashInputTimeoutSeconds());

    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    var fullscreen = false;

    const started = @import("../core/clock.zig").nowNanos();
    const capture = try runBashInputCommand(
        testing.allocator,
        buf.writer(),
        &fullscreen,
        ".",
        "sleep 600",
    );
    defer capture.deinit(testing.allocator);

    try testing.expect(std.mem.indexOf(u8, capture.stderr, "timed out") != null);
    const elapsed_ms = @divTrunc(@import("../core/clock.zig").nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 30_000);
}

test "repl-slash-04: the !cmd timeout falls back to a bounded default" {
    const setenv = struct {
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    _ = setenv.unsetenv("ZCODE_BASH_INPUT_TIMEOUT_SECONDS");
    try testing.expectEqual(@as(u64, 300), bashInputTimeoutSeconds());
}

test "shouldShowBypassGate fires only in bypass mode with the skip flag unset" {
    // ui-dialogs-02: the gate shows only when bypass is active AND the user has
    // not already accepted (skip flag false). Once accepted, it never re-shows.
    try testing.expect(shouldShowBypassGate(true, false));
    try testing.expect(!shouldShowBypassGate(true, true));
    try testing.expect(!shouldShowBypassGate(false, false));
    try testing.expect(!shouldShowBypassGate(false, true));
}

test "randomGoodbye always returns one of the known goodbye messages" {
    // ui-dialogs-06: the farewell is randomized, so over many draws every
    // result must still be a member of GOODBYE_MESSAGES (no out-of-bounds
    // index, no stray string).
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const g = randomGoodbye();
        var found = false;
        for (GOODBYE_MESSAGES) |msg| {
            if (std.mem.eql(u8, g, msg)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "inManagedWorktree detects zcode-managed worktree paths only" {
    // ui-dialogs-06: the worktree-exit branch fires only when cwd is inside a
    // zcode-created worktree (under .zcode/worktrees/agent-<suffix>).
    try testing.expect(inManagedWorktree("/home/u/proj/.zcode/worktrees/agent-abc123"));
    try testing.expect(inManagedWorktree("/home/u/proj/.zcode/worktrees/agent-x/sub/dir"));
    try testing.expect(!inManagedWorktree("/home/u/proj"));
    try testing.expect(!inManagedWorktree("/home/u/proj/.zcode/sessions"));
    try testing.expect(!inManagedWorktree("/home/u/proj/worktrees/agent-x"));
    try testing.expect(!inManagedWorktree(""));
}

// ── r4-transcript-01: raw user-block markers never leak as content ──

test "appendInputLine (non-legacy) wraps the raw prompt in user-block markers" {
    const allocator = testing.allocator;
    var transcript = UiTranscript.init(allocator, 100);
    defer transcript.deinit(allocator);

    try appendInputLine(allocator, &transcript, ">", "hello", false);

    // divider, start marker, content, end marker -- exactly 4 lines, and
    // the content line is the RAW text with no "> " baked in (the
    // renderer draws the pointer itself).
    try testing.expectEqual(@as(usize, 4), transcript.lines.items.len);
    try testing.expectEqualStrings(repl_render_mod.transcriptUserBlockStartMarker(), transcript.lines.items[1]);
    try testing.expectEqualStrings("hello", transcript.lines.items[2]);
    try testing.expectEqualStrings(repl_render_mod.transcriptUserBlockEndMarker(), transcript.lines.items[3]);
}

test "appendInputLine (legacy) keeps the old baked-in '> text' single line" {
    const allocator = testing.allocator;
    var transcript = UiTranscript.init(allocator, 100);
    defer transcript.deinit(allocator);

    try appendInputLine(allocator, &transcript, ">", "hello", true);

    try testing.expectEqual(@as(usize, 2), transcript.lines.items.len);
    try testing.expectEqualStrings("> hello", transcript.lines.items[1]);
}

test "buildMessageActionsData never leaks the user-block marker strings into an item's content" {
    const allocator = testing.allocator;
    var transcript = UiTranscript.init(allocator, 100);
    defer transcript.deinit(allocator);

    try appendInputLine(allocator, &transcript, ">", "hello there", false);

    var data = try buildMessageActionsData(allocator, &transcript, ">");
    defer data.deinit();

    try testing.expectEqual(@as(usize, 1), data.items.len);
    try testing.expectEqual(MessageActionsItemKind.user, data.items[0].kind);
    try testing.expectEqualStrings("hello there", data.items[0].content);
    try testing.expect(std.mem.indexOf(u8, data.items[0].content, "[[user_block") == null);
}

test "buildTranscriptOverlayText never leaks the user-block marker strings" {
    const allocator = testing.allocator;
    var transcript = UiTranscript.init(allocator, 100);
    defer transcript.deinit(allocator);

    try appendInputLine(allocator, &transcript, ">", "hello there", false);

    const text = try buildTranscriptOverlayText(allocator, &transcript);
    defer allocator.free(text);

    try testing.expect(std.mem.indexOf(u8, text, "hello there") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[[user_block") == null);
}

// repl-slash-04 (reviewer follow-up): the probe returned true for ANY 0x1b,
// and 0x1b is the first byte of every escape sequence the tty delivers. One
// Up-arrow press during `! sleep 30` therefore SIGKILLed the command's whole
// process group and told the model the command had been interrupted.
test "repl-slash-04: a navigation key during !cmd is not an interrupt" {
    var probe = BashInputProbe{};

    // Up / Down / Right / Left, Home/End, F5, and a mouse report.
    for ([_][]const u8{
        "\x1b[A", "\x1b[B",       "\x1b[C",  "\x1b[D",
        "\x1b[H", "\x1b[F",       "\x1b[1~", "\x1b[15~",
        "\x1bOP", "\x1b[<0;1;1M",
    }) |sequence| {
        for (sequence) |byte| {
            try testing.expect(!probe.feed(byte));
        }
    }

    // Ctrl+C still interrupts, in both the legacy byte and the CSI-u form the
    // Kitty keyboard protocol can send.
    try testing.expect(probe.feed(0x03));
    probe = .{};
    for ("\x1b[99;5u", 0..) |byte, idx| {
        const interrupted = probe.feed(byte);
        try testing.expectEqual(idx == "\x1b[99;5u".len - 1, interrupted);
    }

    // And Esc-Esc, the chord the rest of the REPL uses for exactly this.
    probe = .{};
    try testing.expect(!probe.feed(0x1b));
    try testing.expect(probe.feed(0x1b));
}

test "repl-slash-04: type-ahead during a !cmd run is kept, not dropped" {
    var probe = BashInputProbe{};
    for ("ls -la\r") |byte| try testing.expect(!probe.feed(byte));
    try testing.expectEqualStrings("ls -la\r", probe.typeAhead());

    // An arrow key is kept whole, so the prompt still sees a cursor move.
    probe = .{};
    for ("\x1b[Dx") |byte| try testing.expect(!probe.feed(byte));
    try testing.expectEqualStrings("\x1b[Dx", probe.typeAhead());

    // The bytes reach the input loop through repl_input's pushback queue.
    repl_input_mod.clearPushBack();
    repl_input_mod.pushBackBytes(probe.typeAhead());
    try testing.expectEqualStrings("\x1b[Dx", repl_input_mod.pendingPushBack());
    const first = try repl_input_mod.readOneByte(std.Io.File.stdin().handle);
    try testing.expectEqual(@as(u8, 0x1b), first);
    repl_input_mod.clearPushBack();
}

// ── bench-r14: Ctrl+D is its own key, and Shift+Tab cycles permission modes ──

test "bench-r14: Ctrl+D exits on the second press at an empty prompt" {
    // "`Ctrl+D` | Exit Claude Code session | The first press shows a
    // confirmation hint and a second press within 800ms exits."
    // (code.claude.com/docs/en/interactive-mode)
    //
    // The regression: Ctrl+D was mapped onto the same `.interrupt` event as
    // Ctrl+C, so it inherited Ctrl+C's rule and an empty prompt needed THREE
    // presses to leave -- an interactive session simply did not exit.
    try testing.expectEqual(EofAction.confirm, eofActionFor(0, null, 1_000));
    try testing.expectEqual(EofAction.exit, eofActionFor(0, 1_000, 1_600));

    // Exactly at the window, and one millisecond past it.
    try testing.expectEqual(EofAction.exit, eofActionFor(0, 1_000, 1_000 + eof_confirm_window_ms));
    try testing.expectEqual(EofAction.confirm, eofActionFor(0, 1_000, 1_001 + eof_confirm_window_ms));

    // A clock that went backwards must not be read as "within the window".
    try testing.expectEqual(EofAction.confirm, eofActionFor(0, 1_000, 900));
}

test "bench-r14: Ctrl+D with text in the prompt deletes forward instead of exiting" {
    // "When the prompt has text, `Ctrl+D` deletes the character after the
    // cursor instead" -- so a typing user can never quit the session by
    // accident, pending confirmation or not.
    try testing.expectEqual(EofAction.delete_forward, eofActionFor(1, null, 1_000));
    try testing.expectEqual(EofAction.delete_forward, eofActionFor(12, 1_000, 1_100));
}

test "bench-r14: Ctrl+C and Ctrl+D no longer share one event" {
    // Ctrl+C's own documented rule ("the first press clears the prompt input
    // and a second press exits") is unchanged, and the scenario that pins it
    // -- ctrl-c-clears-the-input-then-a-second-exits -- must keep passing, so
    // the two keys have to resolve to different events.
    try testing.expectEqual(repl_input_mod.InputEvent.eof, repl_input_mod.fallbackEventForChordForTest("ctrl+d"));
    try testing.expectEqual(repl_input_mod.InputEvent.interrupt, repl_input_mod.fallbackEventForChordForTest("ctrl+c"));
}

test "Shift+Tab skips a mode the runtime refuses, and stays put with the reason when it refuses all" {
    const Fake = struct {
        refuse: []const []const u8,
        accepted: ?permission_decision.Mode = null,

        fn command(ctx: *anyopaque, allocator: std.mem.Allocator, cmd: []const u8) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const name = cmd["__set_permission_mode ".len..];
            for (self.refuse) |r| {
                if (std.mem.eql(u8, r, name)) return try allocator.dupe(u8, "locked");
            }
            self.accepted = permission_decision.modeFromString(name);
            return null;
        }
        fn call(_: *anyopaque, allocator: std.mem.Allocator, _: []const u8, _: anytype, _: anytype) anyerror![]u8 {
            return allocator.dupe(u8, "");
        }
    };
    var fake: Fake = .{ .refuse = &.{"acceptEdits"} };
    var handler: Handler = undefined;
    handler.ctx = &fake;
    handler.command = Fake.command;
    const skipped = cyclePermissionMode(handler, testing.allocator, .default, false);
    try testing.expectEqual(permission_decision.Mode.plan, skipped.mode);
    try testing.expect(skipped.refusal == null);

    fake.refuse = &.{ "acceptEdits", "plan", "default" };
    const stuck = cyclePermissionMode(handler, testing.allocator, .default, false);
    defer testing.allocator.free(stuck.refusal.?);
    try testing.expectEqual(permission_decision.Mode.default, stuck.mode);

    fake.refuse = &.{"acceptEdits"};
    const after_plan = requestPermissionMode(handler, testing.allocator, .acceptEdits, .default);
    defer testing.allocator.free(after_plan.refusal.?);
    try testing.expectEqual(permission_decision.Mode.default, after_plan.mode);
    try testing.expectEqual(permission_decision.Mode.default, fake.accepted.?);
}

test "bench-r14: Shift+Tab cycles permission modes from the baseline default" {
    const permission_mode_cycle = @import("../core/permission_mode_cycle.zig");

    // `--permission-mode default`, and now also a flagless session, is inside
    // the documented cycle: "Cycle through `default` (labeled Manual in the
    // mode indicator), `acceptEdits`, and `plan`". It was not, because the
    // gate used `isReferenceModeName`, which deliberately excludes `default`
    // -- so Shift+Tab opened zcode's planning session mode instead.
    try testing.expect(permissionModeCycleActive("default"));
    try testing.expect(permissionModeCycleActive(@import("../core/config.zig").default_approval_mode));
    try testing.expectEqual(
        permission_decision.Mode.acceptEdits,
        permission_mode_cycle.getNext(permission_decision.modeFromString("default"), false),
    );

    // Every reference spelling still activates it.
    for ([_][]const u8{ "acceptEdits", "plan", "bypassPermissions", "dontAsk", "auto" }) |name| {
        try testing.expect(permissionModeCycleActive(name));
    }

    // zcode's legacy modes keep the execution/planning session-mode toggle.
    for ([_][]const u8{ "tiered-auto", "manual", "strict" }) |name| {
        try testing.expect(!permissionModeCycleActive(name));
    }
    try testing.expectEqual(SessionMode.planning, togglePrimaryMode(.execution));
}

// Regression, bench tui `vim-mode-*`: the NORMAL-mode dispatch used to read
// its key out of a slice into the prompt buffer AFTER restoring that buffer,
// so the key it acted on was whatever character the original text had at the
// cursor. Typing `x` at the end of "abcdef" dispatched `f` (a find-pending
// motion), `d` dispatched `f`, `I` dispatched `f` -- nothing ever matched, so
// vim mode appeared to ignore the keyboard entirely. The oracle is the key's
// identity surviving a buffer the caller is about to overwrite.
test "vimNormalEcho reports the typed key, not the byte the restore puts back" {
    // "abcdef" with the cursor at 5 (NORMAL mode parks one before the end),
    // then `x` echoed at 5 -> "abcdexf" with the cursor at 6.
    const echo = vimNormalEcho("abcdef", 5, "abcdexf", 6).?;
    try testing.expectEqual(@as(?u8, 'x'), echo.key);

    // The same shape for every other key the scenarios press.
    try testing.expectEqual(@as(?u8, 'd'), vimNormalEcho("abcdef", 5, "abcdedf", 6).?.key);
    try testing.expectEqual(@as(?u8, 'I'), vimNormalEcho("abcdef", 5, "abcdeIf", 6).?.key);
    // At the very start of the line, where the old bug returned the first
    // character of the text instead.
    try testing.expectEqual(@as(?u8, 'd'), vimNormalEcho("abcdef", 0, "dabcdef", 1).?.key);
}

test "vimNormalEcho swallows a multi-byte echo rather than dispatching a key" {
    const echo = vimNormalEcho("abc", 3, "abcpasted", 9).?;
    try testing.expectEqual(@as(?u8, null), echo.key);
}

test "vimNormalEcho reports nothing when the buffer did not grow at the cursor" {
    // Unchanged: a chord that resolved to `.none` without touching the
    // buffer is not a keystroke NORMAL mode has to act on.
    try testing.expectEqual(@as(?VimNormalEcho, null), vimNormalEcho("abc", 3, "abc", 3));
    try testing.expectEqual(@as(?VimNormalEcho, null), vimNormalEcho("abc", 3, "ab", 2));
    // Grew, but not at the cursor: not an echo of a keystroke.
    try testing.expectEqual(@as(?VimNormalEcho, null), vimNormalEcho("abc", 1, "abcd", 1));
}

test "reading further up during a turn: the view keeps its place and stops at the top" {
    // Following the end: new rows do not move it.
    try testing.expectEqual(@as(usize, 0), anchoredScrollOffset(0, 100, 130, 90));
    // Scrolled up 10 rows, 5 new rows arrive below: same text on screen.
    try testing.expectEqual(@as(usize, 15), anchoredScrollOffset(10, 100, 105, 90));
    // Scrolled past the top: counted only as far as the top.
    try testing.expectEqual(@as(usize, 90), anchoredScrollOffset(500, 100, 100, 90));
    // A shorter transcript never snaps a reader back to the end.
    try testing.expectEqual(@as(usize, 1), anchoredScrollOffset(3, 100, 90, 80));
}

test "a stored user turn replays as what was typed, and zcode's own notes not at all" {
    try testing.expectEqualStrings("fix the parser", typedPromptText("fix the parser\n"));
    try testing.expectEqualStrings("fix it", typedPromptText("fix it\n<system-reminder>\nx\n</system-reminder>"));
    try testing.expectEqualStrings("", typedPromptText("<system-reminder>\nx\n</system-reminder>"));
    try testing.expectEqualStrings("explain @a.py and @b.py", typedPromptText("<file path=\"a.py\">\nx=1\n</file>\n\n<file path=\"b.py\">\ny=2\n</file>\n\nexplain @a.py and @b.py"));
}

test "only an answer that a session was resumed swaps the transcript" {
    try testing.expect(isResumedAnswer("/resume abc", "resumed session abc (4 turns)"));
    try testing.expect(!isResumedAnswer("/resume abc", "no session matches 'abc'"));
    try testing.expect(!isResumedAnswer("/btw", "resumed session abc (4 turns)"));
}
