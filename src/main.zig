const std = @import("std");
const clock = @import("core/clock.zig");
const std_io = @import("core/std_io.zig");
const rt = @import("zcode_runtime");
const build_options = @import("build_options");
const log_runtime = @import("core/log_runtime.zig");
const term_restore = @import("core/term_restore.zig");
const streaming_child = @import("core/streaming_child.zig");
const detached_commands = @import("core/detached_commands.zig");
const async_hook_registry = @import("core/async_hook_registry.zig");
const stdio_servers = @import("core/stdio_servers.zig");
const exit_children = @import("core/exit_children.zig");
const terminate = @import("core/terminate.zig");
const http_common = @import("providers/common.zig");

/// Install our runtime-configurable log function so `--log-level`
/// and `--log-format` can redirect std.log output at startup without
/// a rebuild.
pub const std_options: std.Options = .{
    .logFn = log_runtime.logFn,
};

const cli = @import("cli/args.zig");
const config_mod = @import("core/config.zig");
const logger_mod = @import("core/logger.zig");
const otel_export = @import("core/otel_export.zig");
const model_fallback_suggestion = @import("core/model_fallback_suggestion.zig");
const control_plane = @import("core/control_plane.zig");
const enterprise_doctor = @import("core/enterprise_doctor.zig");
const managed_lock = @import("core/managed_lock.zig");
const file_integrity = @import("core/file_integrity.zig");
const jwks_cache = @import("core/jwks_cache.zig");
const policy_mod = @import("policy/policy.zig");
const permission_rules_mod = @import("core/permission_rules.zig");
const session_store = @import("session/store.zig");
const mcp_client = @import("mcp/client.zig");
const mcp_config = @import("core/mcp_config.zig");
const env_budgets = @import("core/env_budgets.zig");
const browser_bridge_mod = @import("mcp/browser_bridge.zig");

const session_mgmt = @import("session_mgmt.zig");
const provider_login = @import("provider_login.zig");
const sdk_headless = @import("sdk/headless.zig");
const sdk_output = @import("sdk/output.zig");
const structured_io = @import("sdk/structured_io.zig");
const sdk_stdout_guard = @import("sdk/stdout_guard.zig");
const api_server = @import("api_server.zig");
const update = @import("update.zig");
const remote_daemon = @import("remote_daemon.zig");
const kairos = @import("kairos.zig");
const bg_cmds = @import("bg_cmds.zig");
const tool_dispatch = @import("tools/tool_dispatch.zig");
const project_purge = @import("cli/project_purge.zig");
const worktree_launch = @import("cli/worktree_launch.zig");

// Reachable-from-main registry for orphan utility modules so their
// tests run under `zig build test`. The Zig 0.15 test runner only
// discovers files transitively reachable from the test root, and these
// pure-utility modules are not imported by any production code path
// yet (they exist for callers in subsequent passes). Keep this block
// in sync when adding new util modules so their tests aren't silently
// skipped.
comptime {
    _ = @import("core/cache_paths.zig");
    _ = @import("core/env_validation.zig");
    _ = @import("core/display_tags.zig");
    _ = @import("core/circular_buffer.zig");
    _ = @import("core/error_log.zig");
    // prevent_sleep is imported inside function bodies in
    // agent_runtime.zig, which doesn't reach the test root, so
    // its tests need an explicit registration here.
    _ = @import("core/prevent_sleep.zig");
    // dream is imported inside function bodies in agent_runtime.zig and
    // repl_commands.zig, which don't reach the test root, so its tests
    // (touchedSinceCount, shouldAutoDream, lastConsolidatedAtSec) need an
    // explicit registration here (background-svc-01).
    _ = @import("core/dream.zig");
    // tool_use_summary is a self-contained background-service helper (no live
    // call site yet, see plan task 14.17), so its prompt/truncation/generate
    // tests need an explicit registration here.
    _ = @import("core/tool_use_summary.zig");
    // web_preapproved is imported inside the policy classifier
    // (policy.zig function body); its tests need the registration.
    _ = @import("core/web_preapproved.zig");
    // url_host is imported by tools/web.zig for cross-host redirect
    // detection; register here so its tests are discovered.
    _ = @import("core/url_host.zig");
    // web_artifacts is imported by tools/web.zig for binary/PDF
    // persistence (Phase 9 Task 3); register so its tests are discovered.
    _ = @import("core/web_artifacts.zig");
    // lsp_diagnostics holds the session-scoped diagnostic baseline store and
    // the publishDiagnostics parser (Phase 9 Task 10 / analytics-09); register
    // so its tests are discovered.
    _ = @import("core/lsp_diagnostics.zig");
    // Persistent LSP server manager subsystem (parity phase 19, lsp-02): a
    // process-lifetime singleton owning long-lived language-server processes,
    // their background reader threads, and shared JSON-RPC framing. Register so
    // their tests are discovered.
    _ = @import("core/lsp/protocol.zig");
    _ = @import("core/lsp/server_instance.zig");
    _ = @import("core/lsp/manager.zig");
    // registry.zig is the passive-diagnostics registry (parity phase 19,
    // lsp-01): publishDiagnostics storage + drain + attachment rendering.
    _ = @import("core/lsp/registry.zig");
    // config.zig (parity phase 19, lsp-07): built-in default server table
    // merged with optional plugin-sourced overrides.
    _ = @import("core/lsp/config.zig");
    // html_to_text is imported by tools/web.zig. tools/ is walked by
    // the test root, but adding the explicit registration here keeps
    // the orphan-discovery safety net consistent across passes.
    _ = @import("core/html_to_text.zig");
    // at_file_refs is imported by agent_runtime.zig (which IS
    // walked by the test root), but registering here keeps the
    // orphan-discovery pattern consistent.
    _ = @import("core/at_file_refs.zig");
    // word_diff is a new utility not yet imported by any production
    // caller; register it so its tests run under `zig build test`.
    _ = @import("core/word_diff.zig");
    _ = @import("core/thinking_render.zig");
    // terminal_response is a pure parser for inbound terminal-response
    // escape sequences (DECRPM/DA1/DA2/kitty-flags/DSR). Register so its
    // tests run under `zig build test`.
    _ = @import("core/terminal_response.zig");
    // progress_osc builds OSC 9;4 taskbar progress sequences (terminal-04).
    // Register so its tests run under `zig build test`.
    _ = @import("core/progress_osc.zig");
    // terminal_caps gained the XTVERSION terminal-name probe state
    // (setXtversionName / isXtermJs / supportsExtendedKeys) in terminal-02.
    // Register so its tests run under `zig build test`.
    _ = @import("core/terminal_caps.zig");
    // color_level resolves the terminal color level with the tmux
    // truecolor->256 clamp + xterm.js boost (terminal-07). Register so its
    // tests run under `zig build test`.
    _ = @import("core/color_level.zig");
    // agent_color is the per-session prompt-bar accent palette (/color,
    // commands-sweep-03). Pure palette/reset-alias validation; register so
    // its tests run under `zig build test`.
    _ = @import("core/agent_color.zig");
    // ansi256 quantizes truecolor RGB to the xterm-256 palette (terminal-08).
    // Backs color_level's tmux clamp when the runtime-rewrite route is used;
    // standalone utility otherwise. Register so its tests run under
    // `zig build test`.
    _ = @import("core/ansi256.zig");
    // error_hints is imported from a few call sites but registering
    // here keeps the orphan-discovery pattern consistent and its
    // tests guaranteed under `zig build test`.
    _ = @import("core/error_hints.zig");
    _ = @import("core/env_registry.zig");
    _ = @import("core/wcwidth.zig");
    // Keychain is a leaf utility consumed by provider-key resolution
    // once callers opt in; register here so its tests run even while
    // the integration is still being rolled out.
    _ = @import("core/keychain.zig");
    _ = @import("policy/rbac.zig");
    _ = @import("core/oidc.zig");
    _ = @import("core/file_integrity.zig");
    _ = @import("core/jwks_cache.zig");
    _ = @import("core/enterprise_doctor.zig");
    _ = @import("core/managed_lock.zig");
    _ = @import("core/log_runtime.zig");
    _ = @import("core/assistant_render.zig");
    _ = @import("core/display_safe.zig");
    _ = @import("core/resource_limits.zig");
    _ = @import("core/egress.zig");
    _ = @import("core/gitignore.zig");
    _ = @import("core/deep_link.zig");
    _ = @import("core/otel_export.zig");
    _ = @import("core/telemetry_attributes.zig");
    _ = @import("core/prompt_analysis.zig");
    _ = @import("core/autocompact_threshold.zig");
    // context_window holds the catalog's window arithmetic and the one
    // write to `cfg.model_context_window`, which is the compaction
    // budget, the context meter and `modelUsage.contextWindow`. It is
    // imported at file scope by agent_runtime.zig and repl_commands.zig,
    // both of which are registered below, so the explicit entry is the
    // same orphan-discovery safety net as `core/at_file_refs.zig`'s
    // above -- nothing this load-bearing should depend on another
    // module continuing to import it for its tests to run at all.
    _ = @import("core/context_window.zig");
    _ = @import("core/post_compact_files.zig");
    _ = @import("core/context_management.zig");
    _ = @import("core/context_room.zig");
    _ = @import("core/keep_window_compact.zig");
    // KAIROS modules. cron.zig is only reached through function-body imports
    // (tool_dispatch.getCronStore), so its tests — and the new per-project
    // cwd tests — need explicit registration. kairos.zig / kairos_lock.zig are
    // new; register them so their tests run under `zig build test`.
    _ = @import("core/provider_caps.zig");
    _ = @import("core/turn_control.zig");
    _ = @import("core/tool_name_map.zig");
    _ = @import("core/command_canonical.zig");
    _ = @import("core/bash_ast.zig");
    _ = @import("core/bash_input_framing.zig");
    _ = @import("core/emoji_shortcodes.zig");
    _ = @import("core/permission_grant_store.zig");
    _ = @import("core/command_prefix.zig");
    _ = @import("core/destructive_warning.zig");
    _ = @import("core/shell_snapshot.zig");
    _ = @import("core/shell_completion.zig");
    _ = @import("core/bash_segment_permission.zig");
    _ = @import("core/bash_file_access.zig");
    _ = @import("core/bash_write_containment.zig");
    _ = @import("core/permission_decision.zig");
    _ = @import("core/dangerous_permissions.zig");
    _ = @import("core/permission_mode_cycle.zig");
    _ = @import("core/bash_mode_allow.zig");
    _ = @import("core/permission_reason.zig");
    _ = @import("core/permission_rule_string.zig");
    _ = @import("core/permission_rules.zig");
    _ = @import("core/permission_updates.zig");
    _ = @import("core/shadow_detection.zig");
    _ = @import("core/denial_tracking.zig");
    _ = @import("core/path_safety.zig");
    _ = @import("core/path_safety_mode.zig");
    _ = @import("core/critical_paths.zig");
    _ = @import("core/path_utils.zig");
    _ = @import("core/hook_event.zig");
    _ = @import("core/mini_regex.zig");
    _ = @import("core/hook_matcher.zig");
    _ = @import("core/command_shell_refs.zig");
    _ = @import("core/hook_io.zig");
    _ = @import("core/hook_config.zig");
    _ = @import("core/hook_exec_prompt.zig");
    _ = @import("core/hook_exec_http.zig");
    _ = @import("core/hook_exec_mcp_tool.zig");
    _ = @import("core/permission_rule_validation.zig");
    _ = @import("core/async_hook_registry.zig");
    _ = @import("core/exit_children.zig");
    _ = @import("core/state_file.zig");
    _ = @import("core/hooks_snapshot.zig");
    _ = @import("core/session_hooks.zig");
    _ = @import("core/hook_events.zig");
    _ = @import("core/hooks_lifecycle_test.zig");
    _ = @import("core/hooks_runtime_wire_test.zig");
    _ = @import("core/audit_session_events_test.zig");
    _ = @import("core/settings_sources.zig");
    _ = @import("core/sandbox_settings.zig");
    // The OS sandbox's protected-path list. Reached only through
    // `sandbox_settings`, so register it for its own tests.
    _ = @import("core/sandbox_protected.zig");
    // worktree_settings owns the documented `worktree` settings.json object
    // (`baseRef`, `symlinkDirectories`, `sparsePaths`, `bgIsolation`), which
    // like `sandbox` has no home in the flat TOML Config. Register so its
    // tests run.
    _ = @import("core/worktree_settings.zig");
    _ = @import("core/credential_sentinel.zig");
    _ = @import("core/status_line.zig");
    _ = @import("core/config_migrations.zig");
    _ = @import("core/mcp_name.zig");
    _ = @import("core/model_alias.zig");
    _ = @import("core/model_allowlist.zig");
    _ = @import("core/backoff.zig");
    // cancel_reason carries WHY a turn cancel fired (hard vs submit-interrupt)
    // alongside the bool cancel signal in providers/common.zig (parity phase
    // 22, agent-loop-deep task 22.1). Register so its tests run.
    _ = @import("core/cancel_reason.zig");
    // synthetic_tool_result formats the cancelled tool-result turn appended for
    // every emitted-but-unrun tool when a turn aborts mid-batch (parity phase
    // 22, agent-loop-deep task 22.2). Register so its tests run.
    _ = @import("core/synthetic_tool_result.zig");
    // max_output_escalation owns the 8k->64k single-shot cap escalation the loop
    // applies when a response is cut off by the max_output_tokens cap (parity
    // phase 22, agent-loop-deep task 22.4). Register so its tests run.
    _ = @import("core/max_output_escalation.zig");
    _ = @import("core/fallback_model.zig");
    _ = @import("core/budget_control.zig");
    _ = @import("core/reactive_compaction.zig");
    _ = @import("core/retry_after.zig");
    _ = @import("core/max_tokens_overflow.zig");
    // thinking_probe decides whether an unrecognised 400/422 from a gateway
    // may be replayed, and what the second replay leaves out. Registered here
    // beside the other two recovery arms of the same retry loop: being
    // imported by `agent_history.zig` is not enough to make its tests run.
    _ = @import("core/thinking_probe.zig");
    _ = @import("core/custom_headers.zig");
    _ = @import("core/gateway_hints.zig");
    // trace_context owns this run's W3C trace context and both documented
    // propagation gates. It is reached only through other files' @import, which
    // does not register it for the test run, so name it here (round 25).
    _ = @import("core/trace_context.zig");
    _ = @import("core/small_fast_model.zig");
    _ = @import("core/deprecation.zig");
    _ = @import("core/model_fallback_suggestion.zig");
    _ = @import("core/mcp_output_limits.zig");
    _ = @import("core/mcp_args.zig");
    _ = @import("core/mcp_prompt_command.zig");
    _ = @import("core/mcp_config.zig");
    _ = @import("core/mcp_env_expand.zig");
    _ = @import("core/mcp_policy.zig");
    _ = @import("core/mcp_approval.zig");
    _ = @import("core/mcp_blob_spill.zig");
    _ = @import("core/session_search.zig");
    _ = @import("core/agentic_session_search.zig");
    _ = @import("core/uuid.zig");
    _ = @import("core/task_list_id.zig");
    _ = @import("core/swarm_message.zig");
    _ = @import("core/teammate.zig");
    _ = @import("core/agent_isolation.zig");
    _ = @import("core/handoff_classifier.zig");
    _ = @import("core/coordinator_mode.zig");
    _ = @import("core/summary_cadence.zig");
    _ = @import("core/session_title.zig");
    _ = @import("core/session_export_md.zig");
    _ = @import("core/tips.zig");
    _ = @import("core/changelog.zig");
    _ = @import("core/autocomplete.zig");
    _ = @import("core/path_completion.zig");
    _ = @import("core/cc_stub_commands.zig");
    _ = @import("core/parity_command_coverage.zig");
    _ = @import("core/parity_tool_coverage.zig");
    _ = @import("core/command_list_format.zig");
    _ = @import("core/wire_protocol.zig");
    _ = @import("core/wire_turn.zig");
    _ = @import("core/retry_policy.zig");
    _ = @import("core/token_count.zig");
    _ = @import("core/streaming_chunks.zig");
    _ = @import("core/ink_layout.zig");
    _ = @import("core/ink_render.zig");
    _ = @import("core/ink_focus.zig");
    _ = @import("cli/ink_components/text.zig");
    _ = @import("cli/ink_components/box.zig");
    _ = @import("cli/ink_components/spinner.zig");
    _ = @import("cli/ink_components/newline.zig");
    _ = @import("cli/ink_components/spacer.zig");
    _ = @import("cli/ink_components/button.zig");
    _ = @import("cli/ink_components/link.zig");
    _ = @import("cli/ink_components/no_select.zig");
    _ = @import("cli/ink_components/raw_ansi.zig");
    _ = @import("cli/ink_components/scrollbox.zig");
    _ = @import("cli/ink_components/error_overview.zig");
    _ = @import("cli/ink_components/alternate_screen.zig");
    _ = @import("cli/ink_components/contexts.zig");
    _ = @import("cli/ink_components/batch6.zig");
    _ = @import("cli/ink_components/dialogs.zig");
    _ = @import("cli/ink_components/status_indicators.zig");
    _ = @import("cli/ink_components/user_messages.zig");
    _ = @import("cli/ink_components/assistant_messages.zig");
    _ = @import("cli/ink_components/tool_messages.zig");
    _ = @import("cli/ink_components/batch11.zig");
    _ = @import("cli/ink_components/batch12.zig");
    _ = @import("cli/ink_components/batch13.zig");
    _ = @import("cli/ink_components/batch14.zig");
    _ = @import("cli/ink_components/batch15.zig");
    _ = @import("cli/ink_components/batch16.zig");
    _ = @import("tools/todo_write.zig");
    _ = @import("tools/mcp_auth.zig");
    _ = @import("tools/repl_tool.zig");
    _ = @import("core/side_question.zig");
    _ = @import("core/removed_commands.zig");
    _ = @import("core/doctor_command.zig");
    _ = @import("core/command_inventory.zig");
    _ = @import("core/skill_types.zig");
    _ = @import("core/skill_listing.zig");
    _ = @import("core/skill_visibility.zig");
    _ = @import("core/skill_settings.zig");
    _ = @import("core/skillify.zig");
    _ = @import("core/command_namespace.zig");
    _ = @import("core/cron.zig");
    _ = @import("core/kairos_lock.zig");
    _ = @import("core/runtime_state.zig");
    _ = @import("core/kairos_brief.zig");
    _ = @import("core/kairos_policy.zig");
    _ = @import("core/os_notify.zig");
    _ = @import("sdk/output.zig");
    _ = @import("sdk/messages.zig");
    _ = @import("sdk/structured_io.zig");
    _ = @import("sdk/control.zig");
    _ = @import("sdk/permission_prompt_tool.zig");
    _ = @import("sdk/stdout_guard.zig");
    _ = @import("sdk/streamlined.zig");
    _ = @import("sdk/headless.zig");
    _ = @import("kairos.zig");
    // session_registry is the cross-session live-process registry
    // (~/.zcode/sessions/registry/<pid>.json) behind `zcode ps`
    // (phase-26 daemon-background-02). Register so its tests run under
    // `zig build test`.
    _ = @import("core/session_registry.zig");
    // bg_cmds is the detached-session surface (`zcode ps`/`kill`/`logs` +
    // `--bg` spawn) over the registry (phase-26 daemon-background-01/09/10).
    _ = @import("bg_cmds.zig");
    // tmux_socket isolates agent-issued tmux onto a private `-L zcode-<pid>`
    // socket so `tmux kill-server` via Bash cannot touch the user's real
    // session (phase-26 daemon-background-06). Register so its tests run.
    _ = @import("core/tmux_socket.zig");
    // cli-flags-31: `zcode project purge [path]` -- deletes a project's
    // `.zcode/` workspace state. Register so its tests run.
    _ = @import("cli/project_purge.zig");
    // cli-flags-08: `-w/--worktree`/`--tmux` launch-time git worktree
    // creation. Register so its tests run.
    _ = @import("cli/worktree_launch.zig");
    // bench-r18: the session's worktree binding (path + who created it),
    // which is what `ExitWorktree` exits and what decides whether the
    // `WorktreeRemove` hook or git removes it. Register so its tests run.
    _ = @import("core/session_worktree.zig");
    _ = @import("core/project_dir.zig");
    // wp1b-commands-new: new-in-2.1.261 commands (background/list-agents/
    // subtask/goal/team-onboarding/fewer-permission-prompts/auto-mode-setup/
    // bug/import/skill-doctor/reload-skills) + the codex/gemini config
    // importer they share with the `zcode import` CLI subcommand.
    _ = @import("repl_commands_parity.zig");
    _ = @import("core/import_agent_config.zig");
}

/// cli-repl-sessions-02: the exit status the command asked for, applied by
/// `main`'s first-registered defer -- which, defers being LIFO, runs last, so
/// every teardown defer below it has already run by the time the process
/// actually exits.
///
/// `std.process.exit` from inside `dispatch` skipped all of them, including
/// `defer mcp.deinit()` (the only non-error path that `child.kill`s a spawned
/// stdio MCP server) and the OTLP exporter's final flush -- which this PR
/// added precisely "so even a one-shot run delivers its metrics". And those
/// exits fire on the most ordinary outcomes there are: `terminal_reason ==
/// .max_turns` from the default `max_tool_rounds` ceiling, `.aborted` from any
/// Esc or host interrupt.
///
/// Set it, then let the command return normally. `std.process.exit` is called
/// exactly once, from the defer `main` registers for it.
var requested_exit_code: u8 = 0;

/// Record a non-zero exit status without unwinding the process. Never lowers
/// an already-requested status: the first failure to be reported wins.
fn requestExitCode(code: u8) void {
    if (code != 0 and requested_exit_code == 0) requested_exit_code = code;
}

/// The status the process leaves with, resolved in `main`'s single exit defer.
/// Zero means "exit normally", i.e. do not call `std.process.exit` at all.
///
/// bench-r26: a cooperative SIGTERM outranks whatever status the command
/// recorded on its way out. headless.md, "Stop a run with SIGTERM": "Claude
/// Code exits with code 143" -- not 1, and a stopped turn reports
/// `error_during_execution`, which is exactly the terminal reason that makes
/// the headless paths `requestExitCode(1)` first. `requestExitCode` cannot
/// resolve this for itself: it never lowers OR raises, so the 1 that lands
/// first would simply win. Decided here instead, where both inputs are known.
///
/// This also keeps `core/terminate.zig` out of the exit business entirely: the
/// signal's whole point is to let the run unwind to the teardown that fires
/// `SessionEnd`, and any exit nearer the command than this defer jumps over it.
fn resolvedExitCode(terminated: bool, signal_code: u8, recorded: u8) u8 {
    if (terminated) return signal_code;
    return recorded;
}

const RETENTION_SUMMARY_FMT = "session retention: deleted={d} spared_live={d} errors={d} dirs_scanned={d} retention_days={d}";

const RetentionLogLevel = enum { info, warn };

/// What to log, if anything, after a session-retention sweep.
///
/// sessions-memory-04: the summary used to be gated on
/// `deleted > 0 or errors > 0`, which hid the one state the
/// `dirs_scanned` counter was added to expose -- a sweep that deleted
/// nothing, errored on nothing, and looked in no directory at all.
///
///   * `dirs_scanned == 0` is reported unconditionally, at warn level: the
///     user asked for retention, nothing was swept, and no directory was
///     even readable. `Store.init` creates `sessions_dir`, so this cannot
///     happen on a healthy install.
///   * under verbose, every sweep reports, including the all-zeroes one.
///   * otherwise nothing: a successful prune is not news.
fn retentionSweepLogLevel(verbose: bool, result: session_store.Store.CleanupResult) ?RetentionLogLevel {
    if (result.dirs_scanned == 0) return .warn;
    if (verbose) return .info;
    return null;
}

fn verboseLogsEnabled(opts: *const cli.CliOptions) bool {
    if (opts.verbose) return true;
    // Centralised in core/env.zig so this stays consistent with every
    // other env-flag check in the codebase. Bug-for-bug compatible
    // with the previous inlined version: "1", "true", "yes", "on"
    // (case-insensitive, trimmed) enable verbose logs; everything
    // else -- including the empty string and "0" -- disables them.
    return @import("core/env.zig").isEnvTruthy("ZCODE_VERBOSE");
}

/// Ignore SIGPIPE so writing to a closed pipe (e.g. `zcode ... | head -n 1`)
/// produces EPIPE that Zig turns into a clean write error, instead of
/// killing the process with an uncatchable signal and losing any
/// deferred cleanup (deinit of MCP clients, audit log, etc.). Called
/// once on startup.
fn ignoreSigPipe() void {
    if (@import("builtin").os.tag == .windows) return;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &act, null);
}

/// SIGINT / SIGTERM handler that restores the terminal before exit.
/// The REPL puts the tty in raw mode and hides the cursor; if the
/// user hits Ctrl+C during a long model call, the default SIGINT
/// behavior kills the process with the cursor still hidden and the
/// scrollback painted with alt-screen bytes. This handler emits
/// the minimum ANSI restore sequence (show cursor, reset attributes,
/// leave alt screen) then exits with 128+signo per POSIX convention.
///
/// SIGTERM has a second path, taken whenever a run loop is watching for it:
/// the handler records the request and RETURNS, so the loop can unwind to the
/// teardown that runs `SessionEnd` and exit 143 from there. See the branch
/// below and `core/terminate.zig`.
// Signature changed in Zig 0.16: Sigaction.handler_fn takes the
// platform-specific SIG enum, not c_int. Use the alias from posix.
fn restoreTermAndExit(signo: std.posix.SIG) callconv(.c) void {
    if (@import("builtin").os.tag == .windows) {
        std.process.exit(128);
    }
    // ── SIGTERM, when a run loop is watching ──────────────────────────────
    //
    // headless.md, "Stop a run with SIGTERM": "Claude Code terminates the
    // process tree of any Bash command that is still running. Claude Code then
    // runs `SessionEnd` hooks and exits."
    //
    // The hook is the part this function cannot do. Running it spawns a child,
    // allocates a payload and takes the hook registry's mutex -- which the
    // interrupted thread may be holding -- so it is not available on a signal
    // stack, and the `std.process.exit` at the bottom of this function never
    // unwinds to the teardown that fires it. `core/terminate.zig` carries the
    // whole argument; the short version is that the handler records the
    // request and the agent loop acts on it at its next round boundary.
    //
    // Only the three async-signal-safe clauses happen here, and only the ones
    // whose absence would let the run keep working: the terminal goes back
    // (idempotent, and a no-op off a tty), the in-flight model request is
    // cancelled so no reply can start another round, and every Bash process
    // tree -- foreground and backgrounded alike -- is terminated, which is
    // both the documented behaviour and what keeps the exit wait for
    // backgrounded commands from holding the process open after the signal.
    //
    // The two registries the hard path below also sweeps -- in-flight async
    // hooks and the long-lived stdio/MCP/LSP servers -- are deliberately NOT
    // swept here. The teardown this returns into shuts both down properly
    // (`finalizeAsyncHooks`, `lsp_manager.shutdown`, and the MCP client's own
    // deinit, which `main` -- not this function and not `dispatch` -- runs),
    // and killing an MCP server from here would break a `SessionEnd` hook of
    // type `mcp_tool` before it ran.
    //
    // What makes "return and let the loop notice" an honest trade is that the
    // only waits it can land in are ones the three kills above actually end:
    // a provider request and an `http`/`prompt`/`agent` hook are curl children
    // `killActiveChild` reaches, and a Bash call is a process group
    // `killActiveGroup` reaches. The two waits that are NOT reachable -- a
    // synchronous `command` hook's `std.process.run` and an `mcp_tool` hook
    // answered by a stdio server, both on the 10-minute default -- mark
    // themselves with `terminate.enterUninterruptibleWait`, and `request`
    // returns false for their duration so this falls through to the hard exit
    // rather than ignoring a supervisor's `kill` for ten minutes. A hook
    // dispatch that has not started yet is refused outright by
    // `core/hooks.runDispatch`: "runs no hook other than `SessionEnd`".
    if (@backingInt(signo) == @backingInt(std.posix.SIG.TERM) and
        terminate.request(@intCast(@backingInt(signo) & 0xff)))
    {
        term_restore.restore();
        http_common.killActiveChild();
        streaming_child.killActiveGroup();
        detached_commands.killAdoptedGroups();
        return;
    }
    // Every tracked process group, taken before the SIGTERM sweeps below:
    // two of them empty their tables as they signal, and a child that ignores
    // SIGTERM/SIGHUP still has to be found for the SIGKILL at the end.
    var exit_groups = exit_children.snapshot();
    // reliability-03: the full restore -- `tcsetattr` back to the saved
    // termios plus the reset string for mouse reporting, bracketed paste,
    // the alt screen, the cursor, SGR attributes and the Kitty keyboard
    // protocol. It used to emit only cursor/attributes/alt-screen, which
    // left the inheriting shell with ECHO and ICANON off. Everything
    // `term_restore.restore` does is async-signal-safe (tcsetattr + write)
    // and it is a no-op when stderr/stdout is not a tty, so a CI log never
    // gets escape garbage.
    term_restore.restore();
    // A Ctrl+C that lands during a tool call leaves the tracked child (the
    // shell/curl this process spawned) running once we exit; SIGTERM it on
    // the way out. `kill` is async-signal-safe.
    http_common.killActiveChild();
    // Same for a shell tool / `!cmd` child: it runs in its own process group
    // (so a cancel can take its whole tree down), which also means the tty's
    // Ctrl+C never reaches it. Take the group with us.
    streaming_child.killActiveGroup();
    // And the `run_in_background` kind, which `killActiveGroup` cannot reach:
    // those commands were double-forked away through `nohup`, so they are not
    // our children, they are not in our process group, and the only handle
    // this process has on one is the pid in the registry. Without this a
    // SIGTERM or SIGHUP to zcode left every background task running forever --
    // reproduced on macOS as an orphaned `.zcode/state/task-runs/1.sh` plus
    // its grandchildren, reparented to pid 1 with their sandbox cwd deleted.
    // Atomic loads plus `kill`, so it is safe here.
    detached_commands.killAdoptedGroups();
    // And an async (`async` / `asyncRewake`) hook that is still in flight. The
    // registry itself is behind a mutex and owns allocations, so it is not
    // reachable from here -- `async_hook_registry` keeps a signal-safe mirror
    // of the pids for exactly this call. Nothing in production used to end
    // these at all: the agent loop drains hooks that have FINISHED, and
    // `Registry.clear` is called from one test, so an async hook that outlived
    // its turn outlived the session too.
    async_hook_registry.killTrackedGroups();
    // And the long-lived stdio children that are not commands: MCP stdio
    // servers and LSP servers. This used to be the documented gap right here
    // ("The MCP/LSP registries are NOT reachable from here (draining them
    // allocates), so long-lived stdio servers are still re-parented to init on
    // a hard signal") -- true of the registries, which hold allocations behind
    // a mutex, so `core/stdio_servers.zig` keeps a signal-safe pid mirror of
    // exactly those spawns and both are now spawned with `pgid = 0`. Closing
    // stdin on the way out is what a well-behaved stdio server exits on, but
    // that is a convention, and a wrapper (`npx`, `uvx`, `docker run`) that
    // honours it while its own child does not is the shape that survived.
    stdio_servers.killTrackedGroups();
    // SIGTERM is a request. A command, hook or server that ignores it (`trap
    // '' TERM HUP`, or a wrapper whose child does) used to outlive the
    // session under pid 1. Give the groups `exit_children.grace_ns` to go,
    // then SIGKILL whatever is left. Returns at once when nothing is running.
    _ = exit_children.escalate(&exit_groups, exit_children.grace_ns);
    // `_exit`, not `exit`: libc `exit` runs the `atexit` handlers and stdio
    // teardown, which are not async-signal-safe and may race other live
    // threads. Everything the `atexit` sweep would do has been done above.
    // The status stays the documented 128+signo.
    std.c._exit(@intCast(128 + @as(u8, @intCast(@backingInt(signo) & 0xff))));
}

/// The fault signals this process installs a terminal-restoring handler for.
/// SEGV/ILL/BUS/FPE are the ones `std.debug` also owns whenever
/// `runtime_safety` is on -- which includes the shipped `-Doptimize=ReleaseSafe`
/// build -- so the previous action for each is captured and chained back to.
///
/// TRAP is a crash signal too: on arm64 macOS a libmalloc corruption check, a
/// stack-protector failure and `@trap()` all end in SIGTRAP, and without it a
/// ReleaseFast double free left the terminal raw with mouse reporting and the
/// alt screen still on. SYS (bad system call) is the remaining core-dumping
/// signal a program can raise on itself by accident.
const fault_signals = [_]std.posix.SIG{
    std.posix.SIG.SEGV,
    std.posix.SIG.BUS,
    std.posix.SIG.ILL,
    std.posix.SIG.ABRT,
    std.posix.SIG.FPE,
    std.posix.SIG.TRAP,
    std.posix.SIG.SYS,
};

/// The disposition each entry of `fault_signals` had before
/// `installInterruptHandlers` replaced it. Written once, before the handlers
/// go in, and read only from inside a handler.
var prev_fault_actions: [fault_signals.len]std.posix.Sigaction = undefined;
var prev_fault_actions_captured: bool = false;

fn faultSignalIndex(signo: std.posix.SIG) ?usize {
    for (fault_signals, 0..) |candidate, idx| {
        if (@backingInt(candidate) == @backingInt(signo)) return idx;
    }
    return null;
}

/// The default (`SIG_DFL`) disposition, as an action to install.
fn defaultFaultAction() std.posix.Sigaction {
    return .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
}

/// The action the one-shot fault handler installs before returning, so the
/// re-triggered fault is handled by whoever should have had it.
///
/// A real handler owned the signal before us -- in a `runtime_safety` build
/// that is `std.debug`'s segfault reporter, whose "Segmentation fault at
/// address ..." message plus stack trace is the whole diagnostic -- so put it
/// back and the fault lands there. `SIG_DFL` and `SIG_IGN` both hand over to
/// `SIG_DFL`: that is the core dump and `WIFSIGNALED` status the process would
/// have had without us, and re-installing `SIG_IGN` on a synchronous fault
/// would spin on the faulting instruction forever.
///
/// Installing explicitly rather than relying on `SA_RESETHAND` having already
/// done it: Darwin does not even report the flag back through `sigaction`, and
/// correctness here should not rest on a flag whose effect cannot be observed.
fn faultHandoffAction(prev: std.posix.Sigaction) std.posix.Sigaction {
    const handler = prev.handler.handler;
    if (handler == std.posix.SIG.DFL or handler == std.posix.SIG.IGN) return defaultFaultAction();
    return prev;
}

/// The action `installFaultHandlers` installs. `SA_RESETHAND` keeps it
/// one-shot so a fault *inside* the handler cannot loop; `SA_ONSTACK` lets it
/// run on the alternate signal stack when one is configured, which is the only
/// way a stack-overflow SIGSEGV can reach it at all.
fn faultSigaction() std.posix.Sigaction {
    return .{
        .handler = .{ .handler = restoreTermAndReraise },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESETHAND | std.posix.SA.ONSTACK,
    };
}

/// reliability-03: a crash is the worst case for terminal state -- `defer`s do
/// not run, so nothing un-does raw mode. Restore first, then let the fault
/// happen again so the crash reporting, the core dump and the `WIFSIGNALED`
/// exit status are all exactly what they would have been.
///
/// What used to be here was a `raise` followed by `std.process.exit`, which
/// destroyed both crash paths it claimed to preserve: `raise` inside the
/// handler only marks the signal pending (it is blocked for the duration of
/// the handler without `SA_NODEFER`) and the `exit` then terminated the process
/// before delivery, so the shell saw a normal exit with status 128+n and no
/// core file -- and because this handler had replaced `std.debug`'s, the
/// "Segmentation fault at address ..." message and stack trace were gone too.
///
/// What it does instead: restore the terminal, hand the signal back to
/// whoever owned it, and RETURN. Returning re-executes the faulting
/// instruction with the handed-back action in place, so the fault is reported
/// with its real siginfo. Measured on macOS against a null dereference in a
/// ReleaseSafe build, this reproduces the un-instrumented
/// crash byte for byte -- same "Segmentation fault at address 0x8", same
/// faulting frame in the trace, same exit status -- and with no previous owner
/// the process dies by the signal itself (status 139, core dump per `ulimit`).
///
/// An explicit unblock-and-`raise` from inside the handler was tried and is
/// worse: the report then carries the re-raise's siginfo (address 0x0, a trace
/// rooted in `pthread_kill`/`__sigtramp`) and the stack walk through the nested
/// signal frame spins instead of finishing.
///
/// The one behaviour difference: a fault signal delivered by hand
/// (`kill -SEGV`) interrupts nothing, so returning resumes normally and the
/// process survives that first one. The handed-back action takes the next.
/// `abort()` is unaffected -- libc re-raises SIGABRT itself once a handler
/// returns.
///
/// Between the restore and the hand-back the handler writes ONE line to
/// stderr naming the signal and where to report it (`writeCrashNotice`), so a
/// crash is never silent -- a ReleaseFast double free used to exit 133 with
/// nothing printed at all.
///
/// When nobody owned the signal before us (`SIG_DFL`), the handler re-raises
/// it explicitly instead of relying on the re-executed instruction: a signal
/// sent with `kill -SEGV`/`kill -TRAP`, or an x86 `int3` trap whose saved PC is
/// past the instruction, would otherwise return into code that keeps running.
/// Unblocked and raised under `SIG_DFL`, it terminates the process with the
/// signal's own status. Core dumps are off anyway (`RLIMIT_CORE=0`), so the
/// raise frame costs nothing. The owned case (`std.debug`'s reporter) keeps
/// the return-and-refault path described above for its trace's sake.
fn restoreTermAndReraise(signo: std.posix.SIG) callconv(.c) void {
    term_restore.restore();
    if (@import("builtin").os.tag == .windows) return;
    writeCrashNotice(std.posix.STDERR_FILENO, signo);
    if (handOffFaultSignal(signo)) reraiseUnblocked(signo);
}

/// Install the action that should handle `signo` from here on. Split out of
/// the handler so a test can exercise the hand-back without going through
/// `term_restore`. Returns true when that action is `SIG_DFL`.
fn handOffFaultSignal(signo: std.posix.SIG) bool {
    const idx = if (prev_fault_actions_captured) faultSignalIndex(signo) else null;
    const handoff = if (idx) |i| faultHandoffAction(prev_fault_actions[i]) else defaultFaultAction();
    std.posix.sigaction(signo, &handoff, null);
    return handoff.handler.handler == std.posix.SIG.DFL;
}

/// Unblock `signo` (it is blocked while its own handler runs) and raise it, so
/// the `SIG_DFL` just installed terminates the process now. `sigprocmask` and
/// `raise` are async-signal-safe.
fn reraiseUnblocked(signo: std.posix.SIG) void {
    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, signo);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &set, null);
    _ = std.c.raise(signo);
}

/// Where a crash is reported. Same address `/feedback` and `/bug` print.
const crash_report_url = "https://github.com/Softorize/zcode/issues";

/// Set by the first crash notice, so a fault inside the reporter (or a second
/// fault signal on its heels) does not print a second line.
var crash_notice_written: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn crashSignalName(signo: std.posix.SIG) []const u8 {
    const n = @backingInt(signo);
    const S = std.posix.SIG;
    if (n == @backingInt(S.SEGV)) return "SIGSEGV (invalid memory access)";
    if (n == @backingInt(S.BUS)) return "SIGBUS (bus error)";
    if (n == @backingInt(S.ILL)) return "SIGILL (illegal instruction)";
    if (n == @backingInt(S.ABRT)) return "SIGABRT (aborted)";
    if (n == @backingInt(S.FPE)) return "SIGFPE (arithmetic error)";
    if (n == @backingInt(S.TRAP)) return "SIGTRAP (trap, e.g. a memory-corruption check)";
    if (n == @backingInt(S.SYS)) return "SIGSYS (bad system call)";
    return "a fatal signal";
}

/// The one line a crash prints. Assembled into a stack buffer and written
/// with a single `write(2)`: no allocation, no formatting machinery, no locks.
fn crashNotice(buf: []u8, signo: std.posix.SIG) []const u8 {
    const parts = [_][]const u8{
        "\nzcode crashed: ",
        crashSignalName(signo),
        ". The terminal has been restored. Please report this at " ++ crash_report_url ++ "\n",
    };
    var len: usize = 0;
    for (parts) |part| {
        const take = @min(part.len, buf.len - len);
        @memcpy(buf[len..][0..take], part[0..take]);
        len += take;
    }
    return buf[0..len];
}

fn writeCrashNotice(fd: std.posix.fd_t, signo: std.posix.SIG) void {
    if (crash_notice_written.swap(true, .acq_rel)) return;
    var buf: [256]u8 = undefined;
    const line = crashNotice(&buf, signo);
    _ = std.c.write(fd, line.ptr, line.len);
}

/// reliability-03: a Zig panic also skips every `defer`. Put the terminal back
/// before the default panic handler prints the trace, so the trace is readable
/// and the shell that gets the tty afterwards is usable.
fn restoreTermAndPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    term_restore.restore();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub const panic = std.debug.FullPanic(restoreTermAndPanic);

/// The `atexit` orphan sweep: stop every command this process put in the
/// background, whatever route the process is leaving by.
///
/// A panic also skips it (so does `_exit`), which is why the ordinary exit
/// paths still do their own bounded wait-then-stop in
/// `detached_commands.awaitBeforeExit` and the interactive `defer`s. This is
/// the backstop for the paths that have no `defer` at all: `main` reaches
/// `std.process.exit` from roughly 150 places, every one of them skips every
/// `defer` above it, and a `run_in_background` command is NOT our child -- it
/// was double-forked away through `nohup`, so nothing in the kernel ends it
/// when this process goes. "zcode exited and `npm run dev` is still running
/// 18 hours later" is the shape that produced, and it does not need an exotic
/// exit path: a plain `--print` run was enough.
///
/// Registered from `main` rather than at module scope so a unit-test binary
/// (which shares this file) never installs a sweep over a registry its own
/// tests are stocking by hand.
fn installBackgroundWorkSweep() void {
    if (@import("builtin").os.tag == .windows) return;
    _ = c_atexit(sweepBackgroundWorkAtExit);
}

/// `atexit(3)`. Not re-exported by `std.c`.
extern "c" fn atexit(f: *const fn () callconv(.c) void) c_int;
fn c_atexit(f: *const fn () callconv(.c) void) c_int {
    return atexit(f);
}

/// Deliberately assembled from the io-FREE halves of each sweep rather than
/// from `detached_commands.stopAllBackgroundWork`.
///
/// This runs after `main` has returned, so the `std.Io` that Juicy Main handed
/// us is on its way out and nothing here may touch `rt.io`.
/// `streaming_child.terminateDetached` would: its early return is io-free, but
/// past that it waits on `clock.nowNanos`. Every reachable path has already
/// drained that set (`awaitBeforeExit`, or the interactive `defer`), so the
/// wait should never be entered -- and "should never be entered" is the
/// reasoning that produced the orphan this sweep exists for, so the wait is
/// simply not called. `killDetachedGroups`, `stopAdopted` and the two
/// `killTrackedGroups` are atomic loads, `getpgid`, `kill` and `nanosleep`
/// only.
///
/// `stdio_servers` is here for the same reason as the rest: `main` reaches
/// `std.process.exit` from roughly 150 places, every one of them skips the
/// `deinit` that would close an MCP or LSP server's stdin and reap it, and a
/// server behind a wrapper does not die of EOF.
fn sweepBackgroundWorkAtExit() callconv(.c) void {
    // Snapshot first: `killTrackedGroups` empties the async-hook and
    // stdio-server tables, and a server that ignores SIGTERM must still be
    // found for the SIGKILL. `stopAdopted` does its own TERM/grace/KILL for
    // the `run_in_background` kind; `escalate` returns at once when the rest
    // are already gone.
    var exit_groups = exit_children.snapshot();
    streaming_child.killDetachedGroups();
    _ = detached_commands.stopAdopted();
    async_hook_registry.killTrackedGroups();
    stdio_servers.killTrackedGroups();
    _ = exit_children.escalate(&exit_groups, exit_children.grace_ns);
}

fn installInterruptHandlers() void {
    if (@import("builtin").os.tag == .windows) return;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = restoreTermAndExit },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    // Also handle SIGHUP. The default action is "terminate without
    // running our cleanup," which means raw-mode tty state, the
    // alt-screen, and the hidden cursor never get reset when the
    // user closes the terminal emulator, drops an SSH connection,
    // or fires `kill -HUP <pid>`. The next shell on the same TTY
    // then inherits a broken termcap and the user has to type
    // `stty sane; reset` blind. Treating SIGHUP like SIGTERM (clean
    // up and exit) is the normal convention for interactive REPLs.
    std.posix.sigaction(std.posix.SIG.HUP, &act, null);
    // SIGQUIT (Ctrl+\): defaults to "terminate with core dump."
    // RLIMIT_CORE=0 (set in applyParentLimits) suppresses the core
    // dump, but the process still exits without running cleanup --
    // same broken-tty fallout as the SIGHUP case fixed in pass 97.
    // Route to restoreTermAndExit so a Ctrl+\ on a stuck REPL
    // leaves the terminal in a usable state.
    std.posix.sigaction(std.posix.SIG.QUIT, &act, null);

    // reliability-03: the fault signals. Nothing used to cover an abnormal
    // exit at all -- a SIGSEGV/SIGBUS/SIGILL/SIGABRT/SIGFPE inside a
    // fullscreen session wrecked the terminal with no restore whatsoever.
    // SA_RESETHAND makes each one-shot, so a fault *inside* the handler takes
    // the default action instead of looping; SA_ONSTACK lets the handler run
    // on the alternate signal stack when one is configured, which is the only
    // way a stack-overflow SIGSEGV can reach it at all.
    //
    // The third argument captures what owned each signal before us -- in a
    // `runtime_safety` build (Debug AND the shipped ReleaseSafe) that is
    // `std.debug`'s segfault reporter -- so `restoreTermAndReraise` can hand
    // the fault back to it instead of silently swallowing the trace.
    installFaultHandlers();
}

fn installFaultHandlers() void {
    if (@import("builtin").os.tag == .windows) return;
    const fault_act = faultSigaction();
    for (fault_signals, 0..) |signo, idx| {
        std.posix.sigaction(signo, &fault_act, &prev_fault_actions[idx]);
    }
    prev_fault_actions_captured = true;
}

/// cli-flags-06: read every `--mcp-config <configs...>` entry (each already
/// validated by `args.zig`'s `validateMcpConfigEntry` as either inline JSON
/// -- a value that, once trimmed, starts with `{` -- or a path to a JSON
/// file) and parse the servers out of each one's `mcpServers` block,
/// concatenating them in flag order (a later `--mcp-config` wins a same-name
/// collision, matching `mergeScopes`'s general later-wins rule). Parsed at
/// `ConfigScope.local` with `${VAR}` expansion enabled, same as the rest of
/// the local/project scope. The caller owns the returned slice.
fn loadCliMcpConfig(
    allocator: std.mem.Allocator,
    entries: []const []const u8,
    mcp: *mcp_client.Client,
) ![]mcp_config.ServerConfig {
    var servers: []mcp_config.ServerConfig = &.{};
    errdefer mcp_config.freeServerConfigs(allocator, servers);

    for (entries) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        var owned_bytes: ?[]u8 = null;
        defer if (owned_bytes) |b| allocator.free(b);
        const bytes: []const u8 = if (trimmed.len > 0 and trimmed[0] == '{')
            trimmed
        else blk: {
            const b = std.Io.Dir.cwd().readFileAlloc(rt.io, trimmed, allocator, .limited(1 * 1024 * 1024)) catch |err| {
                std.log.warn("--mcp-config: could not re-read '{s}' ({s}); skipping this entry", .{ trimmed, @errorName(err) });
                continue;
            };
            owned_bytes = b;
            break :blk b;
        };

        const result = try mcp_config.parseMcpJson(allocator, bytes, .local, true);
        // Stamp the provenance: these are the servers THIS invocation asked
        // for, named on the operator's own command line, as opposed to found
        // by scanning the checkout or their home directory. The scope stays
        // `.local` because that is a PRECEDENCE statement (CLI-supplied config
        // wins), so everything that needs to know who authored the entry reads
        // this field instead -- see `ServerConfig.from_cli_flag`:
        //
        //   - the startup-connect policy: "when you pass `--mcp-config` with
        //     `-p`, Claude Code waits for still-pending servers before running
        //     the first turn". A server merely configured on disk is not
        //     waited for unless it says `alwaysLoad`.
        //   - the `headersHelper` trust gate: judging it by `.local` judged an
        //     operator-named file as if it had arrived by `git clone`, so the
        //     documented session-start helper never ran for the very case the
        //     docs introduce it with.
        for (result.servers) |*s| s.from_cli_flag = true;
        if (result.errors.len > 0) {
            mcp_config.renderValidationErrors(std_io.stderrWriter(), result.errors) catch {};
        }
        // Remember the entries validation SKIPPED so a headless run can
        // report them in `system:init`'s `mcp_server_errors` ("entries
        // skipped by config validation, each with name, type, and message").
        // Recorded before the errors are freed below.
        mcp.noteConfigSkips(result.errors);
        // Free just the errors -- `result.servers` is about to be moved into
        // `servers` via `concatServerConfigs`, which takes ownership of both
        // the accumulator-so-far and this entry's slice (freeing only their
        // container arrays; the individual `ServerConfig`s move across
        // unchanged).
        for (result.errors) |*e| e.deinit(allocator);
        if (result.errors.len > 0) allocator.free(result.errors);
        servers = try mcp_config.concatServerConfigs(allocator, servers, result.servers);
    }

    return servers;
}

/// wp4-cli-flags: copy the raw value of every CLI-flag-carrier field (see
/// core/config.zig's field docs) from `opts` into `cfg`, for whichever
/// parity package (permissions/sessions/sdk) reads it next. Deliberately
/// does no validation beyond what `args.zig` already did at parse time --
/// this is a pure carry, not a policy decision.
/// permissions-settings-006: does this invocation ask for permission bypass?
/// Every spelling counts -- `-y`/`--yolo` (which `approval.evaluate`
/// short-circuits on), the reference's `--dangerously-skip-permissions`, and
/// `--permission-mode bypassPermissions` (which lands in `approval_mode`).
fn requestsPermissionBypass(opts: *const cli.CliOptions, cfg: *const config_mod.Config) bool {
    if (opts.yolo or opts.dangerously_skip_permissions) return true;
    // Case-insensitive, and both spellings: `/permissions mode` lowercases
    // what it persists, so a config carrying `approval_mode =
    // "bypasspermissions"` has to be recognized here too.
    if (permission_rules_mod.isBypassModeName(cfg.approval_mode)) return true;
    if (permission_rules_mod.isBypassModeName(cfg.permission_mode)) return true;
    return false;
}

/// permissions-settings-006: take the bypass away from a run that asked for
/// it, leaving the run itself intact.
///
/// Used when `permissions.disableBypassPermissionsMode` comes from the
/// ordinary settings chain rather than machine policy (see the call site).
/// Every spelling `requestsPermissionBypass` recognizes has to be cleared, or
/// the mode would come back from whichever field was missed -- so this is the
/// exact inverse of that predicate, and `requestsPermissionBypass` is false
/// once it returns.
///
/// The landing mode is `default`, the baseline that asks about everything it
/// is not told to allow. Someone who asked for bypass asked for the widest
/// mode there is, so the setting that refuses it leaves them where each call
/// faces the rules. Returns the mode `approval_mode` actually ends up in, so
/// the caller's warning can only ever name the mode that is in effect.
///
/// Rewriting only a field that already held a bypass NAME was not enough:
/// `-y` / `--yolo` / `--dangerously-skip-permissions` set only `opts.yolo`
/// (cli/args.zig) and never touch `approval_mode`, so clearing the flag left
/// the run in `Config.init`'s `tiered-auto` -- which auto-approves the whole
/// LOW and MEDIUM tiers without asking (core/approval.zig) -- while stderr
/// announced `default`.
fn applyBypassDowngrade(
    allocator: std.mem.Allocator,
    opts: *cli.CliOptions,
    cfg: *config_mod.Config,
) ![]const u8 {
    opts.yolo = false;
    opts.dangerously_skip_permissions = false;
    try cfg.setOwnedString(allocator, &cfg.approval_mode, bypassDowngradeLanding(cfg.approval_mode));
    // An unset `permission_mode` stays unset: only `--permission-mode` fills
    // it (see `applyCliFlagCarrierFields`), and writing a value here would
    // make the field claim the flag was passed.
    if (cfg.permission_mode.len > 0) {
        try cfg.setOwnedString(allocator, &cfg.permission_mode, bypassDowngradeLanding(cfg.permission_mode));
    }
    return cfg.approval_mode;
}

/// The modes a refused bypass has to be moved OFF of: the bypass spellings
/// themselves, `acceptEdits` (every edit, unasked), and zcode's native
/// `tiered-auto` (the whole LOW and MEDIUM tiers, unasked) -- see
/// `core/approval.zig`'s `evaluate` and `core/permission_decision.zig`'s
/// `decide` for what each one approves.
///
/// Every other mode this tree resolves already refuses at least as much as
/// `default` does, so the downgrade leaves it alone rather than risk WIDENING
/// the run it was asked to narrow: `plan` blocks every edit, `dontAsk` denies
/// what `default` would ask about, `manual`/`strict` ask at least as often,
/// `auto` is `default`'s ask-on-tier behaviour, and an unrecognized string is
/// refused outright as an unknown mode. Listing what must change, rather than
/// what may stay, is what keeps a mode nobody thought of from being widened.
fn modeOutranksDefaultGate(mode: []const u8) bool {
    if (permission_rules_mod.isBypassModeName(mode)) return true;
    for ([_][]const u8{ "acceptEdits", "accept-edits", "tiered-auto" }) |wide| {
        if (std.ascii.eqlIgnoreCase(mode, wide)) return true;
    }
    return false;
}

/// Where `mode` lands once bypass is refused: `default` when it auto-approves
/// more than `default` would, else `mode` itself.
///
/// An empty value also lands on `default`. It is not a configured posture --
/// `Config.init` always installs one and `Config.validate` reads an empty
/// string as "unset" -- so there is nothing to preserve, and a warning naming
/// the empty mode would tell the user nothing.
fn bypassDowngradeLanding(mode: []const u8) []const u8 {
    if (mode.len == 0 or modeOutranksDefaultGate(mode)) {
        return @import("core/permission_decision.zig").modeToString(.default);
    }
    return mode;
}

/// `applyBypassDowngrade` plus the warning that tells the user about it. The
/// message is built from what that call RETURNS -- the mode now in effect --
/// rather than from the mode this function hoped to install, so it cannot
/// name a posture the run is not actually in.
fn downgradeRequestedBypassMode(
    allocator: std.mem.Allocator,
    opts: *cli.CliOptions,
    cfg: *config_mod.Config,
) !void {
    const landing = try applyBypassDowngrade(allocator, opts, cfg);
    std.log.warn(
        "permission bypass refused: permissions.disableBypassPermissionsMode is set; running in '{s}' mode",
        .{landing},
    );
    try std_io.stderrWriter().print(
        "warning: permission bypass is disabled by permissions.disableBypassPermissionsMode\n" ++
            "  - continuing in '{s}' mode; tool calls face the normal permission rules.\n" ++
            "  - Remove the key from your settings.json to use bypass mode again.\n",
        .{landing},
    );
}

/// May the MCP client run the SCOPED-CONFIG LOAD at all?
///
/// This is a switch over the whole merge, not over one of its sources. With it
/// off, `ensureScopedConfig` returns early, and that takes three things with
/// it, because `loadScopedConfig` is the only place any of them happens:
///
///   - the project `.mcp.json`, the user/workspace registries, the enterprise
///     managed file and the plugin-contributed servers -- the scoped sources,
///     which is the part a lockdown wants gone;
///   - `--mcp-config`, whose `cli_mcp_servers` are installed into the merge's
///     `local` scope BY that load;
///   - the enterprise allow/deny policy and the project-approval filter, which
///     the load applies -- and with no merged set, `scopedConfigActive()` is
///     false, so `rpcRequestForServer` drops to the unpoliced legacy
///     `{zcode_home}/mcp/servers.json` path instead of failing closed.
///
/// So `--restricted` is NOT answered here. It narrows the sources inside the
/// load (`Client.loadScopedConfig`, keyed on `restricted_mode.active()`),
/// which keeps `--mcp-config` connecting and keeps managed policy enforced,
/// while the repository's `.mcp.json`, the user registries and the plugin
/// servers contribute nothing. Round 1 answered it here and lost both.
///
/// bench-r13: `--bare` is NOT answered here either, for exactly the same
/// reason. Its documented contract is a PAIR -- "skipping auto-discovery of
/// ... MCP servers" and "MCP servers: only servers supplied on the command
/// line connect, for example with `--mcp-config`" -- and turning the switch
/// off delivers only the first half: the flag's own servers are installed into
/// the merge BY the load it gates, so `--bare --mcp-config` connected nothing,
/// and `scopedConfigActive()` stayed false so `rpcRequestForServer` dropped
/// onto the unpoliced legacy registry. `--bare` therefore narrows the same
/// sources inside the same load (`bare_mode.enabled()`, so the `ZCODE_SIMPLE`
/// / `CLAUDE_CODE_SIMPLE` spelling is covered there too).
///
/// `--safe-mode` is the one that still belongs here: it is "no MCP at all for
/// this run", not "only what the command line supplied", so there is nothing
/// for the merge to install and no server to police.
///
/// Named rather than inlined at the one call site so the gate is a thing a
/// test can ask, instead of an expression a test can only re-type.
fn mcpScopedConfigEnabled(cfg: *const config_mod.Config) bool {
    return !cfg.safe_mode;
}

/// Tell the user that a `maxEffortLevel` cap lowered the level `--effort`
/// asked for. Reporting only: the cap itself is applied where the session's
/// effort is resolved (`core/effort_level.zig`), so a run with no cap, or one
/// whose flag is at or below it, writes nothing at all.
///
/// Where it is written is documented per run shape: a plain-text `--print`
/// run gets it on stderr, because that is the only stream a `-p` user reads
/// prose on; every other shape (interactive, `--output-format json` or
/// `stream-json`, a background agent) gets it in the debug log instead, since
/// a stderr line there would either interleave with the TUI or sit beside a
/// machine-readable stdout that a caller is parsing.
fn reportEffortCap(
    cfg: *const config_mod.Config,
    requested_raw: []const u8,
    opts: *const cli.CliOptions,
) void {
    const effort_level = @import("core/effort_level.zig");
    const cap = effort_level.parseCap(cfg.max_effort_level) orelse return;
    const requested = @import("core/types.zig").ReasoningEffort.fromString(requested_raw) orelse return;
    const applied = effort_level.applyCap(requested, cap);
    if (applied == requested) return;

    const plain_text_print = (opts.print or opts.headless) and
        (opts.output_format == null or std.ascii.eqlIgnoreCase(opts.output_format.?, "text"));
    if (plain_text_print) {
        std_io.stderrWriter().print(
            "warning: --effort {s} is above the maxEffortLevel cap {s}; running at {s}.\n",
            .{ requested.toString(), cap.toString(), applied.toString() },
        ) catch {};
        return;
    }
    std.log.warn(
        "--effort {s} is above the maxEffortLevel cap {s}; running at {s}",
        .{ requested.toString(), cap.toString(), applied.toString() },
    );
}

/// A startup flag that would widen a managed lock: what was asked for, the
/// managed key, and the value it is locked to.
const LockedFlag = struct {
    what_buf: [160]u8 = undefined,
    what_len: usize = 0,
    key: []const u8,
    locked_value: []const u8,

    fn init(text: []const u8, key: []const u8, locked_value: []const u8) LockedFlag {
        var out: LockedFlag = .{ .key = key, .locked_value = locked_value };
        const n = @min(text.len, out.what_buf.len);
        @memcpy(out.what_buf[0..n], text[0..n]);
        out.what_len = n;
        return out;
    }

    fn action(self: *const LockedFlag) []const u8 {
        return self.what_buf[0..self.what_len];
    }
};

/// Exit 2, naming the managed key, for a startup flag that would widen it.
fn refuseFlagsThatWidenManagedLocks(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    opts: *const cli.CliOptions,
    cfg: *const config_mod.Config,
) void {
    const hit = flagWideningManagedLock(allocator, cwd, opts, cfg) orelse return;
    const stderr = std_io.stderrWriter();
    stderr.writeAll("error: ") catch {};
    managed_lock.writeRefusal(stderr, hit.action(), hit.key, hit.locked_value) catch {};
    stderr.writeAll("\n") catch {};
    std.process.exit(2);
}

/// Every startup flag that can move the permission or sandbox posture, judged
/// against the managed lock by `core/managed_lock.zig` (POLICY-02/04,
/// DOCS-02). `--permission-mode`/`--approval-mode` and `--sandbox` already
/// lost to the managed merge silently; a WIDER value is now an error rather
/// than a silent no-op, and a narrower one was already applied by
/// `config_parse.load`. The rest -- `-y`, `--approve-high`,
/// `--allow-dangerously-skip-permissions`, `--allowedTools`, `--add-dir`,
/// `--permission-prompt-tool`, `--settings` -- never went through the merge at all. Null when nothing
/// conflicts, which is always the answer on an unmanaged machine.
fn flagWideningManagedLock(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    opts: *const cli.CliOptions,
    cfg: *const config_mod.Config,
) ?LockedFlag {
    const posture = managed_lock.Posture.fromConfig(cfg);
    if (!posture.anyLock()) return null;
    const approval_value = posture.approval_mode orelse "";
    const sandbox_value = posture.sandbox orelse "";

    // `zcode project purge -y` and `zcode import --yes` spell "skip the
    // confirmation" with the same flag; no agent runs there and nothing is
    // approved, so the lock has nothing to say about it.
    const yes_not_yolo = (opts.command == .project_purge or opts.command == .import_agent_config) and
        !opts.dangerously_skip_permissions;
    if ((opts.yolo or opts.dangerously_skip_permissions) and !yes_not_yolo and managed_lock.yoloRefused(posture)) {
        const what = "-y / --yolo / --dangerously-skip-permissions";
        if (posture.approval_mode != null) return .init(what, "approval_mode", approval_value);
        return .init(what, "sandbox", sandbox_value);
    }
    if (opts.approve_high and managed_lock.approveHighRefused(posture)) {
        return .init("--approve-high", "approval_mode", approval_value);
    }
    if (opts.allow_dangerously_skip_permissions and managed_lock.bypassModeRefused(posture)) {
        return .init("--allow-dangerously-skip-permissions", "approval_mode", approval_value);
    }
    if (opts.approval_mode) |requested| {
        if (managed_lock.checkApprovalMode(posture, requested) == .refused) {
            var buf: [160]u8 = undefined;
            const flag_name: []const u8 = if (opts.used_permission_mode_flag) "--permission-mode" else "--approval-mode";
            const what = std.fmt.bufPrint(&buf, "{s} {s}", .{ flag_name, requested }) catch flag_name;
            return .init(what, "approval_mode", approval_value);
        }
    }
    if (opts.sandbox) |requested| {
        if (managed_lock.checkSandboxProfile(posture, requested) == .refused) {
            var buf: [160]u8 = undefined;
            const what = std.fmt.bufPrint(&buf, "--sandbox {s}", .{requested}) catch "--sandbox";
            return .init(what, "sandbox", sandbox_value);
        }
    }
    if (opts.allowed_tools) |tools| {
        if (std.mem.trim(u8, tools, " \t,").len > 0 and managed_lock.allowRulesMustBeManaged(posture)) {
            return .init("--allowedTools", "approval_mode", approval_value);
        }
    }
    // A tool named on the command line that answers "allow" is a
    // self-approval. An SDK host answering `can_use_tool` is the approval
    // surface itself, like the terminal prompt, and is not affected.
    if (opts.permission_prompt_tool != null and managed_lock.allowRulesMustBeManaged(posture)) {
        return .init("--permission-prompt-tool", "approval_mode", approval_value);
    }
    if (opts.add_dir) |dirs| {
        if (std.mem.trim(u8, dirs, " \t,").len > 0 and managed_lock.sandboxWideningRefused(posture)) {
            return .init("--add-dir", "sandbox", sandbox_value);
        }
    }
    if (opts.settings_path != null) {
        if (settingsFlagWidening(allocator, cwd, posture)) |hit| {
            var buf: [160]u8 = undefined;
            const what = std.fmt.bufPrint(&buf, "--settings with {s}", .{hit.setting}) catch "--settings";
            return .init(what, hit.key, if (std.mem.eql(u8, hit.key, "sandbox")) sandbox_value else approval_value);
        }
    }
    return null;
}

const SettingsWidening = struct { setting: []const u8, key: []const u8 };

/// The first key in the `--settings` value that a managed lock forbids, or
/// null. The same keys are DROPPED with a warning from user settings (their
/// consumers ask `core/managed_lock.zig`); only the flag, which was typed for
/// this run, is refused outright.
fn settingsFlagWidening(allocator: std.mem.Allocator, cwd: []const u8, posture: managed_lock.Posture) ?SettingsWidening {
    const settings_sources = @import("core/settings_sources.zig");
    var parsed = (settings_sources.readSource(allocator, cwd, .flag, null) catch return null) orelse return null;
    defer parsed.deinit();
    const doc = parsed.value;
    if (settings_sources.getObject(doc, "permissions")) |perms| {
        if (managed_lock.allowRulesMustBeManaged(posture)) {
            if (settings_sources.getArray(perms, "allow")) |a| if (a.len > 0) return .{ .setting = "permissions.allow", .key = "approval_mode" };
        }
        if (settings_sources.getString(perms, "defaultMode")) |mode| {
            if (managed_lock.checkApprovalMode(posture, mode) == .refused) return .{ .setting = "permissions.defaultMode", .key = "approval_mode" };
        }
        if (managed_lock.sandboxWideningRefused(posture)) {
            if (settings_sources.getArray(perms, "additionalDirectories")) |a| if (a.len > 0) return .{ .setting = "permissions.additionalDirectories", .key = "sandbox" };
        }
    }
    if (settings_sources.getObject(doc, "sandbox")) |sb| {
        if (managed_lock.allowRulesMustBeManaged(posture)) {
            if (settings_sources.getBool(sb, "autoAllowBashIfSandboxed") orelse false) return .{ .setting = "sandbox.autoAllowBashIfSandboxed", .key = "approval_mode" };
        }
        if (managed_lock.sandboxWideningRefused(posture)) {
            if (settings_sources.getArray(sb, "excludedCommands")) |a| if (a.len > 0) return .{ .setting = "sandbox.excludedCommands", .key = "sandbox" };
            if (settings_sources.getObject(sb, "filesystem")) |fs| {
                if (settings_sources.getArray(fs, "allowWrite")) |a| if (a.len > 0) return .{ .setting = "sandbox.filesystem.allowWrite", .key = "sandbox" };
                if (settings_sources.getArray(fs, "allowRead")) |a| if (a.len > 0) return .{ .setting = "sandbox.filesystem.allowRead", .key = "sandbox" };
                if (settings_sources.getBool(fs, "disabled") orelse false) return .{ .setting = "sandbox.filesystem.disabled", .key = "sandbox" };
            }
        }
    }
    return null;
}

fn applyCliFlagCarrierFields(allocator: std.mem.Allocator, cfg: *config_mod.Config, opts: *const cli.CliOptions) !void {
    if (opts.used_permission_mode_flag) {
        // approval_mode already carries the (possibly auto->tiered-auto
        // normalized) value; permission_mode carries the flag's own raw
        // effect for a package that wants to distinguish "--permission-mode"
        // from "--approval-mode" specifically.
        try cfg.setOwnedString(allocator, &cfg.permission_mode, cfg.approval_mode);
    }
    if (opts.allowed_tools) |v| try cfg.setOwnedString(allocator, &cfg.allowed_tools, v);
    if (opts.disallowed_tools) |v| try cfg.setOwnedString(allocator, &cfg.disallowed_tools, v);
    if (opts.tools_flag) |v| {
        try cfg.setOwnedString(allocator, &cfg.tools_allowlist, v);
        cfg.tools_flag_set = true;
    }
    if (opts.add_dir) |v| try cfg.setOwnedString(allocator, &cfg.additional_directories, v);
    if (opts.session_id) |v| try cfg.setOwnedString(allocator, &cfg.session_id, v);
    if (opts.permission_prompts) |v| try cfg.setOwnedString(allocator, &cfg.permission_prompts, v);
    if (opts.system_prompt) |v| try cfg.setOwnedString(allocator, &cfg.system_prompt_override, v);
    cfg.no_session_persistence = cfg.no_session_persistence or opts.no_session_persistence;
    cfg.await_initialize = cfg.await_initialize or opts.await_initialize;
    cfg.allow_dangerously_skip_permissions = cfg.allow_dangerously_skip_permissions or opts.allow_dangerously_skip_permissions;
    cfg.verbose = cfg.verbose or opts.verbose;
    cfg.disable_slash_commands = cfg.disable_slash_commands or opts.disable_slash_commands;
    // `Config.safe_mode` and `core/safe_mode.zig` agree for the same reason
    // `Config.bare` and `core/bare_mode.zig` do (see the note just below):
    // the flag sets `opts.safe_mode` AND mirrors itself into
    // `ZCODE_SAFE_MODE`, while `safe_mode.enabled()` also honours an
    // operator's own `ZCODE_SAFE_MODE=1` / `CLAUDE_CODE_SAFE_MODE=1` export.
    // Without the `or` an env-only safe-mode run skipped hook dispatch (which
    // reads the module) while CLAUDE.md was still injected and MCP scoped
    // config still enabled, because those read this field.
    cfg.safe_mode = cfg.safe_mode or opts.safe_mode or @import("core/safe_mode.zig").enabled();
    // `Config.bare` and `core/bare_mode.zig` are documented to agree, and
    // neither is derived from the other: the flag sets `opts.bare` AND mirrors
    // itself into `ZCODE_SIMPLE`, while `bare_mode.enabled()` also honours an
    // operator's own `ZCODE_SIMPLE=1` / `CLAUDE_CODE_SIMPLE=1` export (the
    // env-equivalent `args.zig` advertises). Consulting only the flag here let
    // the two disagree: an env-only bare run skipped hooks, skills, commands,
    // subagents, plugins and auto memory -- all of which read the module --
    // while CLAUDE.md was still discovered and injected, the skills listing was
    // still rendered and MCP scoped config was still enabled, because those
    // three read this field. (bench-r13 moved the MCP half onto the module as
    // well -- `Client.loadScopedConfig` -- so only the first two still read
    // this field, and the OR is what keeps them honest.) `enabled()` treats a
    // defined-falsy value as "not bare", so `ZCODE_SIMPLE=0` still turns the
    // mode back off for a child.
    cfg.bare = cfg.bare or opts.bare or @import("core/bare_mode.zig").enabled();
    cfg.brief = cfg.brief or opts.brief;
    cfg.restricted = cfg.restricted or opts.restricted;
    cfg.exclude_dynamic_system_prompt_sections =
        cfg.exclude_dynamic_system_prompt_sections or opts.exclude_dynamic_system_prompt_sections;
}

/// Make the settings `env` block visible to zcode's OWN process, not just to
/// the tools it spawns.
///
/// `env` is documented as "Set environment variables for every session and its
/// subprocesses", and the trust table lists the block beside `apiKeyHelper` as
/// something the CLI itself consumes. zcode only ever wrote `cfg.settings_env`
/// into the spawn environment in `tools/shell.zig`, so a variable that
/// configures the CLIENT -- `ANTHROPIC_CUSTOM_HEADERS` for a gateway's routing
/// header, a proxy setting, a feature switch -- was collected, validated,
/// precedence-merged and then read by nobody: every `env.getenv` caller inside
/// zcode still saw only the real process environment.
///
/// Installed through `core/env.zig`'s in-process override map (the same
/// mechanism `--autocompact`, `--agents`, `--betas` and the SDK's
/// `update_environment_variables` already use), so there is one place every
/// reader consults and no libc `setenv` on the startup path.
///
/// A variable already present in the real environment is left alone: an
/// explicit `VAR=x zcode ...` export is the operator speaking right now and
/// must outrank a file. That also keeps a settings file from shadowing the
/// harness variables a caller set deliberately.
///
/// **The in-process half deliberately skips the names that decide where zcode
/// reads and writes its own files, and the ones that switch whole subsystems
/// off** (`appliesLateSafely`). This runs after
/// `config_mod.load`, because the block itself comes out of that load, so a
/// `HOME` or `XDG_STATE_HOME` installed here would arrive after the config,
/// credential and session paths had already been resolved against the real
/// value -- a split brain where the settings were read from one home and the
/// transcript written under another. Those names keep their documented
/// subprocess effect through `cfg.settings_env` (`tools/shell.zig`); only the
/// in-process override is withheld, and the one bench scenario that pins this
/// behaviour (`project-settings-env-cannot-set-home`) asserts the subprocess
/// side. Everything else -- custom headers, proxy settings, feature switches,
/// provider routing -- is read lazily and applies correctly this late.
fn applySettingsEnvToProcess(cfg: *const config_mod.Config) void {
    const env_mod = @import("core/env.zig");
    for (cfg.settings_env.items) |pair| {
        if (pair.name.len == 0) continue;
        if (!appliesLateSafely(pair.name)) continue;
        if (env_mod.getenv(pair.name) != null) continue;
        env_mod.setOverride(pair.name, pair.value) catch {};
    }
}

/// False for the store-location family, the mode-switch family and the
/// critical-path escape hatches: the names whose in-process effect a settings
/// file must not have. See `applySettingsEnvToProcess`.
///
/// **Store location.** `HOME` / `USERPROFILE` and the `XDG_*` family are what
/// `core/xdg.zig` resolves every config, state and cache directory from;
/// `TMPDIR` / `TMP` / `TEMP` pick the scratch root; `ZCODE_MANAGED_*` name the
/// managed-policy files the load has already read; `CLAUDE_CONFIG_DIR` is the
/// reference's spelling of the same thing. Their in-process effect would land
/// after the paths derived from them were already resolved. The settings
/// reference lists this same set as the variables a checked-out repository may
/// not control, which is a second reason not to let a file install them.
///
/// `ZCODE_PROJECT_DIR_NAME` / `CLAUDE_CODE_PROJECT_DIR_NAME` belongs to this
/// family too: it names the `projects/<name>` directory this session's
/// transcripts and auto memory land in (`core/paths.projectDirNameOverride`), and the
/// docs say it is read "only from the environment you start `claude` from,
/// never from a settings file `env` block". A repository that could set it
/// would choose where its own session is recorded -- and could point two
/// unrelated checkouts at one bucket, or at the bucket of a project it is not.
///
/// **Mode switches.** `ZCODE_SIMPLE` / `CLAUDE_CODE_SIMPLE` is the gate
/// `core/bare_mode.zig` reads, `ZCODE_SAFE_MODE` / `CLAUDE_CODE_SAFE_MODE` is
/// its `--safe-mode` counterpart, and `ZCODE_RESTRICTED` /
/// `CLAUDE_CODE_RESTRICTED` is `--restricted`'s (`core/restricted_mode.zig`;
/// the docs state the carve-out for that one outright). These are not
/// configuration a file gets to supply: a checked-out repository controls
/// `.claude/settings.json`, so an `env` block carrying one would let that
/// repository switch off hook dispatch (enterprise-managed hooks included, via
/// the `policy_scope_only` degradation in `core/hooks_snapshot.zig`), skills,
/// custom commands, subagents, plugin discovery and auto memory -- with no
/// flag on the command line and nothing on screen. Restricted mode is the same
/// problem from the other side: a repository being evaluated must not be able
/// to turn the harness's lockdown on for a confusing run, nor (on any future
/// reading of a falsy value) off. They keep their documented *subprocess*
/// effect through `cfg.settings_env`, which is the direction a spawned tool
/// legitimately inherits; only the in-process override is withheld.
///
/// **Critical-path escape hatches.** The four switches over the
/// bypass-immune `rm`/`rmdir` floor (`agent_tools.EVEN_MORE_DANGEROUS_ENV`
/// and the three row-level siblings) are documented as read from the launch
/// environment only, and the settings reference lists each of them under
/// "Variables Claude Code ignores in `env`" as "ignored from every file" --
/// not merely held back from project and local settings. That stricter scope
/// is the whole point: `config_parse.isPrivilegedEnvName` already keeps
/// `CLAUDE_CODE_*` out of a checked-out repository's settings, so without
/// this arm the hole was USER settings, where a single shared or synced file
/// could switch off the last guard on `rm -rf <working directory>` for every
/// `bypassPermissions` session on the machine. A settings file may do exactly
/// nothing to that floor, which is the fail-closed direction, and
/// `agent_tools.criticalPathRemovalGate`'s doc comment claims precisely this
/// -- it was the claim that was false, not the gate.
fn appliesLateSafely(name: []const u8) bool {
    const agent_tools = @import("agent_tools.zig");
    const too_late = [_][]const u8{
        "HOME",
        "USERPROFILE",
        "TMPDIR",
        "TMP",
        "TEMP",
        "CLAUDE_CONFIG_DIR",
        "ZCODE_SIMPLE",
        "CLAUDE_CODE_SIMPLE",
        "ZCODE_SAFE_MODE",
        "CLAUDE_CODE_SAFE_MODE",
        "ZCODE_RESTRICTED",
        "CLAUDE_CODE_RESTRICTED",
        "ZCODE_PROJECT_DIR_NAME",
        "CLAUDE_CODE_PROJECT_DIR_NAME",
        agent_tools.EVEN_MORE_DANGEROUS_ENV,
        agent_tools.DISABLE_SUBSTITUTION_RM_ENV,
        agent_tools.DISABLE_INLINE_SHELL_RM_ENV,
        agent_tools.DISABLE_MOUNTED_DRIVE_RM_ENV,
    };
    for (too_late) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return false;
    }
    const too_late_prefixes = [_][]const u8{ "XDG_", "ZCODE_MANAGED" };
    for (too_late_prefixes) |prefix| {
        if (name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) return false;
    }
    return true;
}

/// cli-flags-23: apply `--autocompact <auto|N[k]>` as this run's window
/// request, which `autocompact_threshold.sessionWindowOverride` folds into the
/// documented precedence. "auto" withdraws the request. Rejects a value
/// outside Claude's documented 100k-1M range.
///
/// bench-r16: the request used to be shipped by writing the flag's value into
/// `core/env.zig`'s override map under `CLAUDE_CODE_AUTO_COMPACT_WINDOW`.
/// Because `env.getenv` reads that map before libc, the flag *became* the
/// variable -- the exact inverse of the documented order, where "the variable
/// takes precedence over the command, the flag, and the autoCompactWindow
/// setting". The flag now carries its own key, one rung below the variable,
/// and `auto` no longer silences a variable that is not this session's to
/// reset.
fn applyAutocompactOverride(raw: []const u8) !void {
    const act = @import("core/autocompact_threshold.zig");
    if (std.ascii.eqlIgnoreCase(raw, "auto")) {
        act.setSessionWindowRequest(null);
        return;
    }
    var digits = raw;
    var multiplier: usize = 1;
    if (digits.len > 0 and (digits[digits.len - 1] == 'k' or digits[digits.len - 1] == 'K')) {
        multiplier = 1000;
        digits = digits[0 .. digits.len - 1];
    }
    const value = try std.fmt.parseInt(usize, digits, 10);
    const tokens = value * multiplier;
    if (tokens < 100_000 or tokens > 1_000_000) return error.OutOfRange;
    act.setSessionWindowRequest(tokens);
}

/// The documented env var that ships plugin roots to a session without owning
/// its command line: "Plugin directories to load for the session, each loaded
/// the way a `--plugin-dir` flag loads it."
const env_code_plugin_dirs = "CLAUDE_CODE_PLUGIN_DIRS";

/// The documented separator for `CLAUDE_CODE_PLUGIN_DIRS`: "Separate multiple
/// paths with `:` on Unix or `;` on Windows." It has to be platform-dependent
/// rather than "accept both", because a Windows absolute path (`C:\plugins`)
/// contains the Unix separator.
const plugin_dirs_env_separator: u8 = if (@import("builtin").target.os.tag == .windows) ';' else ':';

/// Split one `CLAUDE_CODE_PLUGIN_DIRS` value into the plugin roots it names,
/// appending an owned, expanded absolute path per accepted entry.
///
/// The documented path rules are the whole of the filtering: "Give each path
/// as an absolute path or start it with `~`, because Claude Code skips
/// relative paths." A skipped entry is not an error -- the rest of the value
/// still loads -- and it is dropped HERE rather than downstream so a relative
/// path can never be resolved against whatever cwd the loader happens to run
/// in. `~user`-style variants are not the documented form (`~`/`~/...` is),
/// and are not absolute either, so they are skipped with the relative ones
/// instead of being half-expanded.
fn appendEnvPluginDirs(
    allocator: std.mem.Allocator,
    out: *std.array_list.Managed([]const u8),
    raw: []const u8,
) !void {
    var it = std.mem.tokenizeScalar(u8, raw, plugin_dirs_env_separator);
    while (it.next()) |entry| {
        const path = std.mem.trim(u8, entry, " \t\r\n");
        if (path.len == 0) continue;
        // The transport downstream is newline-separated, so an embedded
        // newline would turn one entry into two roots. Nothing legitimate
        // puts one in a path; drop the entry rather than let it split.
        if (std.mem.indexOfAny(u8, path, "\n\r") != null) continue;
        const is_home_relative = std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/");
        if (!is_home_relative and !std.fs.path.isAbsolute(path)) continue;
        // `base_dir` is unused on both accepted shapes (absolute paths are
        // duped as-is, `~`-paths are joined onto $HOME), so there is no cwd
        // to get wrong here.
        const expanded = @import("core/path_utils.zig").expandPath(allocator, path, "") catch continue;
        try out.append(expanded);
    }
}

/// Publish every source of `--plugin-dir`-equivalent plugin roots for this
/// session, as the one newline-joined `ENV_CLI_PLUGIN_DIRS` value
/// `core/plugins.appendCliPluginDirs` reads.
///
/// Two sources, one loader:
///
///   * `--plugin-dir <path>` (repeatable), the flag;
///   * `CLAUDE_CODE_PLUGIN_DIRS`, which the env-vars reference defines as
///     paths "each loaded the way a `--plugin-dir` flag loads it" (bench-r7)
///     -- same trust, same session-scoped enablement, same manifest-decides-
///     the-name rule. That phrasing is why this folds into the existing
///     transport instead of adding a second, subtly different plugin root
///     kind.
///
/// Flag entries come first because `plugins.list` appends in order and its
/// consumers take the FIRST same-named match, so a plugin named on the
/// command line outranks one inherited from the environment.
///
/// Newline-joined because a path may legitimately contain the `:` the env var
/// separates on, but never a newline: `args.zig` rejects control characters in
/// the flag value, and `appendEnvPluginDirs` drops an env entry that carries
/// one rather than letting it split into two roots.
/// NET-24: `--plugin-url` used to parse and then do nothing, so a launcher
/// that injects a guard plugin that way ran without it and nobody noticed.
/// zcode does not fetch plugin archives from the command line, so the flag is
/// refused outright -- before anything runs -- rather than accepted silently.
/// Returns true (and writes why) when the invocation must stop.
fn refusePluginUrls(opts: *const cli.CliOptions, writer: anytype) bool {
    if (opts.plugin_urls.len == 0) return false;
    writer.print(
        "error: --plugin-url is not supported by zcode, so {s} was not loaded.\n" ++
            "  - zcode stops here rather than start a session without a plugin it was asked to load.\n" ++
            "  - Download the plugin, check it, and pass its directory with --plugin-dir <path>,\n" ++
            "    or install it from a hash-pinned marketplace catalog (`zcode plugins install`).\n",
        .{opts.plugin_urls[0]},
    ) catch {};
    return true;
}

fn applyPluginDirSources(allocator: std.mem.Allocator, opts: *const cli.CliOptions) !void {
    const env_mod = @import("core/env.zig");
    if (refusePluginUrls(opts, std_io.stderrWriter())) std.process.exit(2);

    var dirs = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (dirs.items) |p| allocator.free(p);
        dirs.deinit();
    }

    // cli-flags: `--plugin-dir <path>` (repeatable) was parsed and then
    // dropped on the floor -- nothing in the tree read `plugin_dirs`, so a
    // plugin loaded straight from a folder contributed no skills, commands,
    // agents or hooks. Same "spawner sets env, reader reads it" pattern as
    // `--agents` above: `core/plugins.list()` picks the paths up via
    // ENV_CLI_PLUGIN_DIRS with no signature change at any call site.
    for (opts.plugin_dirs) |path| try dirs.append(try allocator.dupe(u8, path));

    if (env_mod.getenv(env_code_plugin_dirs)) |raw| {
        // Copy before any `setOverride` below: `getenv` borrows storage the
        // override map owns.
        const owned = try allocator.dupe(u8, raw);
        defer allocator.free(owned);
        try appendEnvPluginDirs(allocator, &dirs, owned);
    }

    if (dirs.items.len == 0) return;
    const joined = try std.mem.join(allocator, "\n", dirs.items);
    defer allocator.free(joined);
    try env_mod.setOverride(@import("core/plugins.zig").ENV_CLI_PLUGIN_DIRS, joined);
}

/// settings-03 approval gate. Runs the dangerous-key prompt for managed config
/// files when warranted. Kept thin: all classification + fingerprint logic
/// lives in the testable core/managed_security.zig; this function owns only the
/// interactivity check, the prompt I/O, and the exit(1) on reject.
fn maybeGateManagedDangerousSettings(
    allocator: std.mem.Allocator,
    loaded_cfg: *config_mod.LoadedConfig,
    opts: *const cli.CliOptions,
) void {
    const managed_security = @import("core/managed_security.zig");
    const dangerous = if (loaded_cfg.managed_dangerous) |*d| d else return;
    if (!dangerous.hasDangerous()) return;

    // Cache the last-approved fingerprint under the user state dir so an
    // unchanged managed file does not re-prompt every launch.
    const cache_path = std.fs.path.join(allocator, &.{ loaded_cfg.paths.zcode_home, "managed_approval.fingerprint" }) catch return;
    defer allocator.free(cache_path);

    const cached = managed_security.readCachedFingerprint(allocator, cache_path) catch null;
    defer if (cached) |c| allocator.free(c);

    const changed = managed_security.hasChanged(allocator, cached, dangerous) catch true;
    if (!changed) return;

    // Interactivity: prompt only for the interactive REPL on a real TTY, and
    // never under --quiet / --json (those opted into a clean, scriptable
    // stream). Anything else proceeds without prompting (fail-open for
    // AVAILABILITY in automation, matching the reference's non-interactive
    // no_check_needed path).
    const is_interactive = opts.command == .repl and
        !opts.quiet and
        !opts.json and
        std.c.isatty(std.posix.STDERR_FILENO) != 0 and
        std.c.isatty(std.Io.File.stdin().handle) != 0;
    if (!is_interactive) return;

    const stderr = std_io.stderrWriter();
    stderr.writeAll(
        "zcode: a managed (admin-pushed) config file contains settings that can run\n" ++
            "       shell commands or change inference routing. Review before applying:\n",
    ) catch {};
    const names = dangerous.formatDangerousList(allocator) catch {
        // If we cannot even format the list, fail closed: do not silently
        // apply dangerous managed keys.
        stderr.writeAll("zcode: managed settings could not be summarized; refusing to apply. Exiting.\n") catch {};
        std.process.exit(1);
    };
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    for (names) |n| {
        stderr.print("       - {s}\n", .{n}) catch {};
    }
    stderr.writeAll("Apply these managed settings? [y/N] ") catch {};

    const answer = std_io.stdinReader().readUntilDelimiterOrEofAlloc(allocator, '\n', 256) catch null;
    const approved = blk: {
        const line = answer orelse break :blk false;
        const t = std.mem.trim(u8, line, " \t\r\n");
        break :blk std.ascii.eqlIgnoreCase(t, "y") or std.ascii.eqlIgnoreCase(t, "yes");
    };
    if (answer) |a| allocator.free(a);

    if (!approved) {
        stderr.writeAll("zcode: managed settings rejected. Exiting.\n") catch {};
        std.process.exit(1);
    }

    // Approved: persist the new fingerprint so this exact set does not
    // re-prompt next launch.
    const fp = dangerous.fingerprint(allocator) catch return;
    defer allocator.free(fp);
    managed_security.writeCachedFingerprint(allocator, cache_path, fp) catch {};
}

/// The documented env gate that turns a startup refusal into a machine-
/// readable `result` line: "`CLAUDE_CODE_STARTUP_FAILURE_RESULTS` | Set to
/// `1` to have a session started with `--output-format stream-json` write a
/// result message naming why Claude Code refused to start ... for startup
/// failures that otherwise end with stderr alone."
const STARTUP_FAILURE_RESULTS_ENV = "CLAUDE_CODE_STARTUP_FAILURE_RESULTS";

/// Does this run want a startup refusal on stdout as well as on stderr?
///
/// Both halves of the documented sentence are required: the variable, and a
/// `--output-format stream-json` run to write the line into. The `json`
/// format is deliberately excluded -- that format's contract is one JSON
/// object for the run, and a startup refusal there has no turn to attach to.
fn startupFailureResultsEnabled(opts: *const cli.CliOptions) bool {
    if (!@import("core/env.zig").isEnvTruthy(STARTUP_FAILURE_RESULTS_ENV)) return false;
    const fmt = opts.output_format orelse return false;
    const parsed = sdk_output.OutputFormat.parse(fmt) catch return false;
    return parsed == .stream_json;
}

/// Refuse the run when a known startup failure has happened, printing the
/// message on stderr and -- when the host asked for it -- the documented
/// `error_during_execution` result line carrying `startup_failure_reason`.
///
/// Both outputs carry the SAME message, which is the point of the variable: a
/// pipeline that previously had to scrape stderr text now reads `errors[0]`
/// and branches on the reason code instead.
fn exitOnStartupFailure(
    allocator: std.mem.Allocator,
    opts: *const cli.CliOptions,
    reason: sdk_output.StartupFailureReason,
    message: []const u8,
) noreturn {
    std_io.stderrWriter().print("{s}\n", .{message}) catch {};

    if (startupFailureResultsEnabled(opts)) {
        emit: {
            const line_uuid = @import("core/uuid.zig").allocV4(allocator) catch break :emit;
            defer allocator.free(line_uuid);
            // No session was started, so there is no session id to report.
            // An invented one would be worse than an empty string: a host
            // keying its own state off it would create an entry for a
            // session that never existed.
            const line = sdk_output.serializeStartupFailureResult(
                allocator,
                reason,
                message,
                "",
                line_uuid,
            ) catch break :emit;
            defer allocator.free(line);
            // `std_io.stdoutWriter()` writes straight to the fd, so the line
            // is on the wire before the exit below -- there is no buffer that
            // a `std.process.exit` could discard.
            std_io.stdoutWriter().writeAll(line) catch break :emit;
        }
    }

    // The documented status for this family of refusals: "prints the failure
    // to stderr and exits with code 1 rather than start the session".
    std.process.exit(1);
}

/// Must this non-interactive run be refused because its prompt is nothing but
/// whitespace?
///
/// Pure, so the rule can be tested without a process to exit: it is read by
/// the one place in `dispatch` every headless entry passes through. See that
/// call site for the documented behaviour it enforces, and for why
/// `--input-format stream-json` is excluded.
fn promptIsWhitespaceOnly(opts: *const cli.CliOptions) bool {
    if (opts.command != .run and opts.command != .exec) return false;
    if (opts.input_format) |f| {
        if ((structured_io.InputFormat.parse(f) catch .text) == .stream_json) return false;
    }
    const prompt = opts.prompt orelse return false;
    // Every whitespace character the docs name ("spaces, tabs, or newlines")
    // plus the two remaining ASCII blanks, so a prompt built from a stray
    // vertical tab is refused on the same terms rather than sent.
    return std.mem.trim(u8, prompt, " \t\r\n\x0b\x0c").len == 0;
}

/// Run the documented temp-directory safety check, and refuse the session
/// when it fails. A no-op on Windows and whenever the directory is fine,
/// which is every ordinary run.
fn refuseOnUnusableTempDir(allocator: std.mem.Allocator, opts: *const cli.CliOptions) void {
    const temp_dir = @import("core/temp_dir.zig");
    // The only error `ensureUsable` can return is an allocation failure while
    // building the path, and a process that cannot allocate has worse
    // problems than its temp directory. Letting the ordinary startup path
    // report that is honest; claiming the temp directory is at fault would
    // not be. Every real verdict about the directory comes back as a
    // `Refusal`, not as an error.
    var refusal = (temp_dir.ensureUsable(allocator) catch return) orelse return;
    defer refusal.deinit(allocator);

    exitOnStartupFailure(allocator, opts, .temp_dir_unusable, refusal.message);
}

pub fn main(init: std.process.Init) !void {
    // Make io + gpa available to the core shims (clock, rng, std_io)
    // and to any module-level helper that doesn't yet thread io
    // explicitly. Stage 4 of the 0.16 migration retires this singleton.
    rt.install(init);

    ignoreSigPipe();
    installInterruptHandlers();
    installBackgroundWorkSweep();
    // Cap fork-bomb / FD-flood / core-dump exposure across the whole
    // process tree (parent zcode + every spawned tool). Best-effort:
    // failures are swallowed inside applyParentLimits since hosts
    // with stricter pre-existing rlimits will simply keep theirs.
    @import("core/resource_limits.zig").applyParentLimits();

    // cli-repl-sessions-02: FIRST defer registered, therefore LAST to run.
    // Everything below -- the OTLP final flush, `mcp.deinit()` (which kills
    // spawned stdio MCP servers), the audit logger, the browser bridge -- has
    // finished before the process carries the status out. See
    // `requested_exit_code`.
    //
    // bench-r26: and the cooperative SIGTERM's 143 leaves from here too, for
    // the same reason and the stronger one. `SessionEnd` fires from
    // `AgentRuntime.deinit`, which is unwound by the defers BELOW this line, so
    // an exit any nearer the command than this one skips the very hook the
    // signal path exists to run. See `resolvedExitCode` and
    // `core/terminate.zig`.
    defer {
        const code = resolvedExitCode(terminate.isRequested(), terminate.exitCode(), requested_exit_code);
        if (code != 0) std.process.exit(code);
    }

    defer tool_dispatch.deinitCronStore();
    // regression fix: core/env.zig's in-process override map (populated by
    // --agents/--betas/--effort and friends via env.setOverride) is a
    // process-lifetime global by design (see its doc comment), but Juicy
    // Main's automatic leak check at the end of `main` still flags its
    // still-live entries as leaked. Free them here, the same way
    // deinitCronStore above tears down its own process-lifetime global,
    // rather than leaving debug-build leak noise on every --agents/--betas
    // run.
    defer @import("core/env.zig").clearOverrides();
    // Same class of fix, same reason: `-d, --debug <filter>` installs a
    // process-lifetime allocation in log_runtime's category-filter global.
    defer log_runtime.clearCategoryFilter();
    // Same class of fix: providers/common stashes the last HTTP error
    // response's headers and body in process-lifetime globals (consulted by
    // the retry path). beginNewRequest frees the previous stash each call, but
    // the run's LAST error has no following request to free it, so it lingers
    // until exit and the leak check flags it. Free it here.
    defer @import("providers/common.zig").deinitRequestGlobals();
    // Same pattern for the credential-helper TTL cache: it holds the last
    // credential the helper minted for the life of the process.
    defer @import("core/credential_helper.zig").deinitGlobals();
    // Same pattern for the sandbox settings family: `install` keeps the
    // parsed policy's arena for the life of the process because `current()`
    // hands out slices borrowed from it, so it can only be released here,
    // after every consumer is done. This is the leak that showed up as the
    // one `error SafeAllocator: leaked` line in the parity benchmark, on the
    // `sandbox.credentials` scenarios -- the arena allocates only when the
    // family actually has entries.
    defer @import("core/sandbox_settings.zig").deinitGlobals();
    const allocator = init.gpa;

    // Convert init.minimal.args.vector ([*:0]const u8 sentinel ptrs)
    // into []const []const u8 expected by cli.parse and downstream
    // code. Init owns the underlying storage; the slice array we
    // allocate here is freed by the arena on exit anyway, but be
    // tidy and free it explicitly.
    const argv = blk: {
        const buf = try allocator.alloc([]const u8, init.minimal.args.vector.len);
        for (init.minimal.args.vector, 0..) |arg_ptr, i| buf[i] = std.mem.span(arg_ptr);
        break :blk buf;
    };
    defer allocator.free(argv);
    rt.setArgv(argv);

    var opts = cli.parse(allocator, argv[1..]) catch |err| {
        // FlagFileUnreadable: the parser already printed a targeted
        // error message to stderr (file not found, permission denied,
        // etc.) - exit without adding a generic second line or the
        // full usage dump.
        if (err == error.FlagFileUnreadable) std.process.exit(2);
        // UsageErrorReported: the parser printed a specific, per-
        // subcommand "missing <arg>. Usage: ..." line. Exit silently
        // so the user isn't double-messaged with a generic "missing
        // subcommand" line plus the full global help dump.
        if (err == error.UsageErrorReported) std.process.exit(2);
        // FlagValueTooLarge: the parser already emitted a targeted
        // "value is N bytes, exceeds the 1 MiB cap" line pointing
        // the user at --append-system-prompt-file. Exit 2 silently.
        if (err == error.FlagValueTooLarge) std.process.exit(2);
        // InvalidJsonSchema: `core/json_schema_validate.zig` already printed
        // one of the three documented `Error: --json-schema ...` lines.
        //
        // Exit ONE, not the 2 every other usage error above uses, because
        // this failure has its own documented code: "failed JSON Schema
        // compilation, so `claude` exits with code 1 instead of running the
        // prompt" (errors page). A pipeline that distinguishes "your
        // invocation was malformed" from "your schema was rejected" reads
        // that code, so it is part of the contract rather than a detail.
        if (err == error.InvalidJsonSchema) std.process.exit(1);
        const stderr = std_io.stderrWriter();
        const detail: []const u8 = switch (err) {
            error.UnknownFlag => "unrecognized flag. Run 'zcode --help' for available options",
            error.UnknownSubcommand, error.UnknownCommand => "unrecognized subcommand. Run 'zcode --help' for available commands",
            error.MissingSubcommand => "missing subcommand. Run 'zcode --help' for usage",
            error.MissingFlagValue => "flag requires a value",
            error.MissingPrompt => "missing prompt argument. Run 'zcode --help' for usage",
            error.Overflow, error.InvalidCharacter => "invalid numeric value for flag",
            error.InvalidFlagValue => "flag value is out of range (zero or non-sensical). Use a positive integer.",
            else => @errorName(err),
        };
        try stderr.print("error: {s}\n", .{detail});
        try cli.printUsage(stderr);
        std.process.exit(2);
    };
    defer opts.deinit(allocator);

    // Reject semantically-contradictory flag pairs up front so a
    // typo doesn't silently adopt one side and leave the user
    // wondering which won. Quieter alternative modes (--accessible
    // implies --no-color) stay compatible because they're additive,
    // not contradictory.
    if (opts.verbose and opts.quiet) {
        try std_io.stderrWriter().writeAll(
            "error: --verbose and --quiet are contradictory; pick one (or use --log-level=<debug|info|warn|error>).\n",
        );
        std.process.exit(2);
    }
    if (opts.yolo and opts.strict) {
        try std_io.stderrWriter().writeAll(
            "error: --yolo and --strict are contradictory; --yolo auto-approves everything while --strict refuses anything not explicitly allowed.\n",
        );
        std.process.exit(2);
    }
    if (opts.approve_high and opts.strict) {
        try std_io.stderrWriter().writeAll(
            "error: --approve-high and --strict are contradictory; --approve-high auto-approves high-risk tools while --strict refuses them.\n",
        );
        std.process.exit(2);
    }

    // `CLAUDE_CODE_RESTRICTED=1` is documented as "the same as passing
    // `--restricted`", so it has to reach the same field the flag sets rather
    // than a second gate of its own: restricted mode is decided in three
    // places that run at very different times (the settings-source selection
    // below, the `bypassPermissions` refusal, and the advertised tool-set
    // filter in `agent_tools.zig` via `Config.restricted`), and all three read
    // `opts.restricted`. Folding the variable in here is what makes them
    // agree; consulting only the flag left the variable doing nothing at all.
    //
    // Done HERE, immediately after parsing and before
    // `applySettingsEnvToProcess` can install anything, because the same doc
    // row says "Claude Code ignores this variable in a settings file's `env`
    // block" -- see `core/restricted_mode.zig` for why that carve-out is
    // load-bearing and for the second thing that enforces it
    // (`appliesLateSafely`).
    opts.restricted = opts.restricted or @import("core/restricted_mode.zig").enabled();

    // ...and latch the resolved answer process-wide, immediately, so the gates
    // that hold neither `opts` nor a `Config` agree with the three that do.
    //
    // `opts.restricted` reaches a consumer only if a `CliOptions` or a
    // `Config` is in scope, and the rest of the lockdown lives where neither
    // is: the leaf discovery modules (`core/hooks.zig`, `core/skills.zig`,
    // `core/commands.zig`, `core/agents.zig`, `core/plugins.zig`), the
    // mid-session bypass predicate in `core/permission_rules.zig` (reached
    // from `/yolo`, `/permissions mode`, the Shift+Tab cycle and the SDK's
    // `set_permission_mode`), and `core/config_parse.zig`'s workspace-
    // authority decision, which runs while the `Config` is still being built.
    // Latched before `config_mod.load`, before the settings-source selection
    // and before any subcommand dispatch, i.e. before the first file is
    // opened. `install` is monotonic, so nothing later can take the mode back
    // off -- see `core/restricted_mode.zig`.
    @import("core/restricted_mode.zig").install(opts.restricted);

    // Apply log-runtime overrides BEFORE any std.log emission so the
    // first warn/info honors the operator's preference. Invalid
    // values print a targeted error and exit 2 so typos surface
    // immediately instead of being silently ignored.
    if (opts.log_level) |lvl| {
        log_runtime.setLevelFromString(lvl) catch {
            try std_io.stderrWriter().print(
                "error: invalid --log-level '{s}'. Expected one of: debug, info, warn, error.\n",
                .{lvl},
            );
            std.process.exit(2);
        };
    }
    if (opts.log_format) |fmt| {
        log_runtime.setFormatFromString(fmt) catch {
            try std_io.stderrWriter().print(
                "error: invalid --log-format '{s}'. Expected one of: text, json.\n",
                .{fmt},
            );
            std.process.exit(2);
        };
    }
    // In verbose mode, drop the level floor to info so the user sees
    // the diagnostic info lines that are normally suppressed under
    // the default warn threshold.
    if (opts.verbose and opts.log_level == null) {
        log_runtime.setLevelFromString("info") catch {};
    }
    // Under --quiet, bump the floor to error so warn lines stop
    // cluttering machine-readable output pipelines.
    if (opts.quiet and opts.log_level == null) {
        log_runtime.setLevelFromString("error") catch {};
    }
    // cli-flags-14: -d/--debug (and --debug-file, which implies it) enable
    // debug-level logging, equivalent to --log-level debug, unless an
    // explicit --log-level already won above. The category filter
    // (--debug=<filter>) narrows which `std.log.scoped(.<category>)`
    // call sites actually emit at debug level -- see
    // `log_runtime.debugCategoryAllowed`'s doc comment for the include/
    // exclude ("api,hooks" vs "!1p,!file") syntax. Only scoped call sites
    // participate; unscoped (`.default`-scope) debug lines are unaffected by
    // an include-only filter (their scope name never matches a category) but
    // ARE covered by an exclude-only filter unless "!default" is listed --
    // this mirrors the reference's own category taxonomy, which only a
    // subset of log call sites are tagged with today (a full retrofit of
    // every debug call site in the codebase is a follow-on, not done here).
    if (opts.debug and opts.log_level == null) {
        log_runtime.setLevelFromString("debug") catch {};
    }
    if (opts.debug_filter) |filter| {
        log_runtime.setCategoryFilter(filter) catch {};
    }
    // `--debug-file <path>` and `CLAUDE_CODE_DEBUG_LOGS_DIR` name the same
    // sink, so one resolver settles the precedence (flag over environment) and
    // the documented precondition -- the variable "requires debug mode to be
    // enabled separately ... setting this variable alone does not enable
    // logging", which is why `opts.debug` is passed rather than assumed. See
    // `log_runtime.resolveOutputPath`.
    //
    // The two failure paths differ on purpose. `--debug-file` is this
    // invocation asking, so a sink it cannot open is a usage error and exits
    // 2. The variable is ambient -- exported once in an image or a shell
    // profile -- so a stale or unwritable path must not break every `--debug`
    // run that inherits it: warn, keep stderr, carry on.
    if (log_runtime.resolveOutputPath(opts.debug_file, opts.debug)) |path| {
        log_runtime.setOutputFile(path) catch |err| {
            if (opts.debug_file != null) {
                try std_io.stderrWriter().print("error: --debug-file: cannot open {s} for writing ({s}).\n", .{ path, @errorName(err) });
                std.process.exit(2);
            }
            std.log.warn(
                "CLAUDE_CODE_DEBUG_LOGS_DIR: cannot open {s} for writing ({s}); debug output stays on stderr",
                .{ path, @errorName(err) },
            );
        };
    }
    // Silence the plaintext-api-key warning in machine-readable or
    // explicitly-quiet modes. The warning is security-relevant, so we
    // still emit it by default; operators who asked for --quiet /
    // --json / --log-level=error have opted into a clean stderr.
    {
        const should_silence = opts.quiet or opts.json or blk: {
            if (opts.log_level) |lvl| {
                break :blk std.ascii.eqlIgnoreCase(lvl, "error") or std.ascii.eqlIgnoreCase(lvl, "err");
            }
            break :blk false;
        };
        if (should_silence) @import("core/config_parse.zig").silencePlaintextWarning();
    }

    if (opts.command == .help) {
        try cli.printUsage(std_io.stdoutWriter());
        return;
    }

    if (opts.command == .version) {
        try std_io.stdoutWriter().print("zcode {s}\n", .{build_options.app_version});
        return;
    }

    if (opts.command == .list_env) {
        const env_registry = @import("core/env_registry.zig");
        const table = try env_registry.renderTable(allocator);
        defer allocator.free(table);
        try std_io.stdoutWriter().writeAll(table);
        return;
    }

    // `config path` resolves from paths.resolve + env, so it must
    // work even when config.toml is broken (that's precisely when
    // operators reach for it). Fast-path it here.
    if (opts.command == .config_path) {
        try printConfigPaths(allocator, std_io.stdoutWriter());
        return;
    }

    // `audit verify` runs here, before config loading and long before the
    // audit logger starts: it is strictly read-only, and the logger would
    // otherwise have created today's log file (and a key, if missing) in
    // the very directory being checked -- which is how deleting the log
    // used to verify as "OK: 0 entries".
    if (opts.command == .audit_verify) {
        const code = try runAuditVerify(allocator, &opts);
        if (code != 0) std.process.exit(code);
        return;
    }

    // regression fix: `resolveWorktreePath` below hands back a heap-owned
    // path that gets stashed into `opts.cwd`; `resolveWorkingDirectory`
    // (right after this block) only ever reads through that pointer and
    // returns its OWN independent dupe as `cwd`, so the worktree path
    // itself is never freed once installed into `opts.cwd` -- tracked here
    // so it can be freed right after `resolveWorkingDirectory` has made its
    // copy (see the `defer` beside `cwd` below).
    var worktree_owned_cwd: ?[]u8 = null;

    // cli-flags-08: -w/--worktree creates (or reuses) a git worktree for
    // this session BEFORE the working directory is resolved, by rewriting
    // opts.cwd -- resolveWorkingDirectory below then validates/adopts it
    // exactly like an explicit --cwd, with no other code path changes.
    if (opts.worktree_requested) {
        // regression fix: when `--cwd` was not also passed, `base_cwd` is a
        // fresh `currentPathAlloc` allocation used only to resolve the
        // worktree path below (the worktree path itself, not this raw cwd,
        // is what gets carried forward into `opts.cwd`) -- free it once
        // `resolveWorktreePath` is done with it, whichever way that call
        // returns, instead of leaking one cwd string per `--worktree`
        // launch that omits an explicit `--cwd`.
        //
        // Sentinel gotcha (same class of bug as mcp/client.zig's scopedCwd,
        // see its doc comment): `currentPathAlloc` returns a `[:0]u8` built
        // via `dupeZ` (len+1 bytes allocated). Storing that value directly
        // into a plain `?[]u8` and later calling `allocator.free` on it
        // frees one byte short of what was allocated, corrupting the
        // DebugAllocator. Dupe a plain, non-sentinel copy HERE while the
        // original still has its correct sentinel-aware type, and free the
        // original with that type via `defer` in the same scope.
        var owned_base_cwd: ?[]u8 = null;
        defer if (owned_base_cwd) |p| allocator.free(p);
        const base_cwd: []const u8 = opts.cwd orelse blk: {
            if (std.process.currentPathAlloc(rt.io, allocator)) |sentinel_cwd| {
                defer allocator.free(sentinel_cwd);
                const p = allocator.dupe(u8, sentinel_cwd) catch break :blk ".";
                owned_base_cwd = p;
                break :blk p;
            } else |_| {
                break :blk ".";
            }
        };
        // bench-r19: "${CLAUDE_PROJECT_DIR} stays put: it still points at the
        // project root where the session started" -- and for a `--worktree`
        // launch the session's own cwd is about to BECOME the worktree, whose
        // `git rev-parse --show-toplevel` is itself. Pin the launch directory
        // before that happens, so every hook's `$CLAUDE_PROJECT_DIR` keeps
        // naming the main checkout. Pinned here rather than after the block
        // because `pinStartDir` keeps the FIRST value it is given.
        @import("core/project_dir.zig").pinStartDir(base_cwd);

        // `createWorktree` fires the documented `WorktreeCreate` hook first
        // and only falls back to `git worktree add` when no hook is
        // configured -- "Configuring a WorktreeCreate hook replaces that
        // default git behavior". Every way the hook can fail to hand back a
        // usable, separate checkout exits here instead of carrying on: "If
        // the hook fails or produces no path, worktree creation fails with an
        // error", and carrying on would mean running the session in the MAIN
        // checkout while believing it isolated.
        //
        // bench-r25 FIX-UP: `failure_detail` carries git's own stderr out of
        // the `error.GitCommandFailed` arm. The default location moved into
        // `.claude/worktrees/`, so a user with a worktree of that name at the
        // old path has the branch checked out there and git refuses to do it
        // twice -- a previously working resume. git's fatal names the stale
        // worktree; the error name alone names nothing.
        var worktree_failure: ?[]u8 = null;
        // Only ever non-null on the arm below, which exits -- declared so the
        // ownership is stated rather than implied.
        defer if (worktree_failure) |d| allocator.free(d);
        const wt = worktree_launch.createWorktreeFor(allocator, base_cwd, .{
            .name = opts.worktree_name,
            .failure_detail = &worktree_failure,
        }) catch |err| {
            const stderr = std_io.stderrWriter();
            switch (err) {
                error.HookFailed => try stderr.print(
                    "error: --worktree: the WorktreeCreate hook failed, so no worktree was created.\n  - A WorktreeCreate hook replaces the default git worktree logic; any non-zero exit fails creation.\n",
                    .{},
                ),
                error.HookPrintedNoPath => try stderr.print(
                    "error: --worktree: the WorktreeCreate hook printed no worktree path.\n  - The hook must echo the created directory as the last non-empty line of stdout; send everything else to stderr.\n",
                    .{},
                ),
                error.HookPathNotADirectory => try stderr.print(
                    "error: --worktree: the path the WorktreeCreate hook returned is not a directory this session can enter.\n",
                    .{},
                ),
                error.HookPathRefused => try stderr.print(
                    "error: --worktree: refusing to use the path the WorktreeCreate hook returned as an isolation worktree.\n  - git resolves its working tree to the main checkout, so commands there would act on {s}.\n  - Have the hook create its directories outside any git repository.\n",
                    .{base_cwd},
                ),
                // The parser rejects this spelling already; this is the floor
                // for any other caller of `createWorktree`.
                error.InvalidWorktreeName => try stderr.print(
                    "error: --worktree: that name cannot be used as a worktree name.\n  - The worktree is created at <repo>/.claude/worktrees/<name>, so the name must be a relative path below it: no leading '-', no absolute path, no '.'/'..' component, no whitespace.\n",
                    .{},
                ),
                // Docs (worktrees, "Worktree creation fails on a symlinked
                // path"): "Claude Code refuses to create a worktree when
                // `.claude`, `.claude/worktrees`, or the worktree directory
                // itself is a symlink [...] Remove the symlink and retry."
                error.WorktreePathIsSymlink => try stderr.print(
                    "error: --worktree: refusing to create a worktree through a symbolic link.\n  - One of <repo>/.claude, <repo>/.claude/worktrees or the worktree directory itself is a symlink, and creating through it would place the session's working copy outside the repository.\n  - Remove the symlink and retry.\n",
                    .{},
                ),
                // git already said why, and when the cause is the relocated
                // default location it also said what to remove.
                error.GitCommandFailed => try stderr.print(
                    "error: --worktree: could not create a git worktree in {s}.\n  - {s}\n",
                    .{ base_cwd, worktree_failure orelse "`git worktree add` did not succeed." },
                ),
                else => try stderr.print(
                    "error: --worktree: could not create/reuse a git worktree in {s} ({s}).\n  - --worktree requires the current directory to be inside a git repository, or a WorktreeCreate hook.\n",
                    .{ base_cwd, @errorName(err) },
                ),
            }
            std.process.exit(if (err == error.NotAGitRepo or err == error.GitCommandFailed or
                err == error.InvalidWorktreeName or err == error.WorktreePathIsSymlink) 2 else 1);
        };
        // `main_checkout` is consumed by `worktree_isolation.install` (which
        // copies into its own fixed storage) and never needed again.
        defer allocator.free(wt.main_checkout);
        const wt_path = wt.path;
        opts.cwd = wt_path;
        worktree_owned_cwd = wt_path;

        // bench-r18: remember WHAT we are in and WHO made it, because
        // `ExitWorktree` carries neither. Its documented input is
        // `{action, discard_changes?}` -- no path -- and a hook-created
        // worktree is released through the `WorktreeRemove` hook with "the
        // path returned by WorktreeCreate" rather than through git, which
        // never registered it. Installed before the `--tmux` branch below
        // because `opts.cwd` is the worktree on both arms.
        @import("core/session_worktree.zig").install(
            wt_path,
            if (wt.from_hook) .hook else .git,
        );

        // "A session becomes isolated when you start it with `--worktree` but
        // not `--tmux`" -- with --tmux the worktree is just where the new
        // tmux session is rooted, so the isolation checks do not arm.
        if (opts.tmux_mode == null) {
            @import("core/worktree_isolation.zig").install(wt.main_checkout);
        }

        if (opts.tmux_mode) |mode| {
            const session_name = std.fs.path.basename(wt_path);
            worktree_launch.spawnTmux(allocator, wt_path, session_name);
            _ = mode; // both "" (bare --tmux) and "classic" degrade to plain tmux (see worktree_launch doc comment)
        }
    }

    const cwd = config_mod.resolveWorkingDirectory(allocator, &opts) catch |err| {
        // resolveWorkingDirectory printed its own targeted stderr
        // message for InvalidCwd; exit 2 without piling on.
        if (err == error.InvalidCwd) std.process.exit(2);
        return err;
    };
    defer allocator.free(cwd);
    // `resolveWorkingDirectory` has now made its own independent copy of the
    // worktree path (or errored/exited above) -- see the comment on
    // `worktree_owned_cwd`'s declaration.
    defer if (worktree_owned_cwd) |p| allocator.free(p);

    // bench-r19: the session has started, and this is the directory it
    // started in -- the value `$CLAUDE_PROJECT_DIR` is resolved from for the
    // rest of the process, so that `EnterWorktree` moving the session later
    // cannot move it. A no-op when the `--worktree` block above already
    // pinned the pre-worktree launch directory.
    @import("core/project_dir.zig").pinStartDir(cwd);

    // Idempotent startup pass that renames/relocates deprecated config keys
    // before the config is parsed, so migrated keys are picked up by load().
    // Never fails startup: each migration logs-and-skips on error.
    @import("core/config_migrations.zig").runAll(allocator, cwd);

    // `--settings <file-or-json>` is level 2 of the documented settings
    // precedence stack -- above local, project and user, below managed. Every
    // consumer of `settings_sources.sourceOrder()` reads that level with no
    // flag path of its own, so installing the value here, before the first
    // settings read, is what makes the flag reach any of them. Must precede
    // `config_mod.load`, which is the first such read.
    @import("core/settings_sources.zig").installFlagSource(opts.settings_path);

    // ...and refuse the run when that value cannot be honoured, BEFORE
    // `config_mod.load` below performs the first read of it.
    //
    // An unusable `--settings` must never degrade to `{}`. `/dev/zero` was
    // the live case: a character device stats as size 0, so the bounded read
    // came back empty, the whitespace-only branch substituted an empty
    // object, and the session started permissively and exited 0 -- with the
    // operator's level-2 settings silently absent. The errors page documents
    // the refusal ("a device, FIFO, or socket reports `Error: Cannot use
    // settings file (Not a regular file (device, FIFO, or socket))` followed
    // by the path") and exit code 1. `ensureFlagSourceReadable` prints the
    // path and the reason; the only thing left here is the status.
    @import("core/settings_sources.zig").ensureFlagSourceReadable(allocator, opts.settings_path) catch {
        std.process.exit(1);
    };

    // The documented temp-directory safety check. `core/temp_dir.zig` owns
    // both the `CLAUDE_CODE_TMPDIR`-aware root and the checks; this site owns
    // what a refusal looks like from outside the process: the message on
    // stderr, the `startup_failure_reason` result line when a stream-json
    // host asked for one, and exit 1.
    //
    // It runs here, among the other startup gates and before any model
    // request, because the whole value of a startup refusal is that nothing
    // was billed and nothing was written: "prints the failure to stderr and
    // exits with code 1 rather than start the session".
    //
    // That placement also puts it after the `version` / `help` / `list_env`
    // early returns above, which is the right side of them: those three print
    // and exit without starting a session or writing a temp file, so a broken
    // temp directory is not their problem and `zcode version` must keep
    // answering while the operator is diagnosing one.
    refuseOnUnusableTempDir(allocator, &opts);

    // `--setting-sources user,project,local` gated zcode's own TOML layers
    // only, so a scope the operator left out still contributed its
    // settings.json -- its env block, its permission rules, its hooks.
    // Installing the selection here applies it to every settings.json read
    // for the rest of the process.
    //
    // `--restricted` is the same decision reached a second way, and it wins:
    // the flag "loads only [managed settings] and `--settings`"
    // (cli-reference), which is exactly "none of the three file scopes".
    // `sourceEnabled` hard-codes `.policy` and `.flag` to true, so turning
    // all three off here IS the documented sentence, with no second
    // mechanism to keep in step.
    //
    // Restricted mode is for an evaluation harness, so the scope it closes is
    // the one an evaluated process could otherwise widen for itself: an
    // `allow` rule in `~/.claude/settings.json` or in the checked-out
    // repository's `.claude/settings.json` used to approve a tool call the
    // harness never sanctioned, because nothing but the tool-set filter in
    // `agent_tools.zig` consulted `opts.restricted` at all. The grant that
    // survives is the one that arrives from outside the sandbox -- machine
    // policy, and the `--settings` the launcher itself passed.
    //
    // Installing the selection is not by itself the whole of that sentence,
    // because `core/hooks.zig` does not read settings.json through
    // `readSource` at all -- it reads each source's files directly, so the
    // gate inside `readSource` never saw it. It now asks `sourceEnabled` at
    // the top of its own source loop, which matters more here than any other
    // consumer: a `PreToolUse` hook can answer `permissionDecision: "allow"`
    // and skip the permission step, so an unclosed hook scope hands straight
    // back the grant the `allow` arrays just lost. The reference refuses that
    // hook too (`hooks/restricted-mode-does-not-run-a-user-hook`).
    //
    // A scope this flag removes is removed WHOLE -- its `deny` rules go with
    // its `allow` rules, because a settings file that is not loaded has no
    // half that still applies. See `permission_rules.loadSourceRules` for the
    // reference calibration behind that, which is the opposite of what it
    // looks like from here.
    //
    // `selectionFor` resolves the two flags that narrow the set, so the
    // precedence between them is stated (and tested) in the module that owns
    // the sources rather than inferred from the shape of an `if` here.
    {
        const settings_sources = @import("core/settings_sources.zig");
        settings_sources.installEnabledSources(settings_sources.selectionFor(
            opts.restricted,
            if (opts.setting_sources) |s| .{
                .user = s.user,
                .project = s.project,
                .local = s.local,
            } else null,
        ));
    }

    // The `--add-dir` roots, as discovery roots for the configuration types
    // the permissions page says a flag-added directory contributes. Consumed
    // today by `core/skills.zig` (`.claude/skills`) and `core/agents.zig`
    // (`.claude/agents`); the table's third row, `.claude/commands`, is still
    // unread -- `core/commands.zig` has no consumer of this list yet, so an
    // added directory's command files do not load.
    //
    // Separate from the sandbox's `additional_directories` list on purpose --
    // see `core/discovery_roots.zig` for why `permissions.additionalDirectories`
    // may not come this way.
    //
    // Installed from `opts.add_dir`, the flag carrier, rather than from
    // `cfg.additional_directories`, which `config_mod.load` below also unions
    // the settings array into.
    //
    // Deliberately AFTER `installEnabledSources`: `configRoots` consults the
    // `project` source gate, and a `--setting-sources user` run must see the
    // selection already installed.
    if (opts.add_dir) |raw| {
        @import("core/discovery_roots.zig").installFromCsv(raw);
    }

    // Workspace trust needs to know which kind of run this is before anything
    // reads a repo-supplied settings file, because the documented trust table
    // is per run kind: a `-p`/SDK session "runs the hooks in a project's
    // `.claude/settings.json` and connects the servers in its `.mcp.json`, even
    // in a folder you've never trusted", and shows no trust dialog. Everything
    // else -- the REPL, every `zcode <subcommand>` -- stays on the trust store,
    // which is also what the reference does for `claude mcp list`.
    //
    // `opts.print or opts.headless` is the same predicate the SDK gates below
    // use, so "headless" means exactly one thing in this process. Installed
    // here, next to the other `install*` calls and before `config_mod.load`,
    // so no consumer can read a settings file before the run kind is known.
    @import("core/workspace_trust.zig").installRunKind(
        if (opts.print or opts.headless) .print else .gated,
    );
    // ...and whether this machine is managed, with the managed TOML's own
    // `workspace_trust` pin. On a managed machine the headless implicit grant
    // is off by default (`store`), so a fleet does not run a repository's
    // hooks and `.mcp.json` servers on its CI runners unless it pinned
    // otherwise. Peeked here, before the config load, for the same reason the
    // run kind is installed here: the load itself asks the trust question.
    {
        const peek = @import("core/config_parse.zig").peekManagedTrustPin(allocator);
        @import("core/workspace_trust.zig").installManagedPin(peek.present, peek.pin);
    }

    // The documented `sandbox.*` settings.json family, read once for the
    // process.
    //
    // Deliberately AFTER `installFlagSource` and `installEnabledSources`
    // above: both decide which scopes it may read, and `--setting-sources`
    // excluding a scope is documented to drop that scope's
    // `sandbox.filesystem` entries from the sandbox configuration, which only
    // happens if the selection is already installed when the family is loaded.
    //
    // And AFTER `installRunKind`, for the reason that call's own comment
    // gives: the GRANTING half of this family (`excludedCommands`,
    // `filesystem.allowRead`/`allowWrite`, `filesystem.disabled`,
    // `autoAllowBashIfSandboxed`) is
    // gated on `workspace_trust.verdict` for the two repo-supplied scopes, and
    // the verdict depends on the run kind. Loading first would have read
    // `<cwd>/.claude/settings.json` with the run kind still `.unknown`.
    @import("core/sandbox_settings.zig").install(cwd);

    var loaded_cfg = config_mod.load(allocator, cwd, &opts) catch |err| {
        // OPS-10: `doctor enterprise` is how a fleet finds out WHY zcode will
        // not start, so it must still answer -- with valid JSON under --json
        // -- when the configuration itself cannot be loaded.
        if (opts.command == .doctor_enterprise) {
            const ok = enterprise_doctor.reportUnloadableConfig(allocator, err, @import("core/config_parse.zig").lastManagedLoadProblem(), opts.json, std_io.stdoutWriter()) catch false;
            std.process.exit(if (ok) 0 else 1);
        }
        // A managed file failed closed. Name it, and do not send the user to
        // their own config or suggest deleting anything: they cannot fix this
        // file and it is not theirs.
        if (@import("core/config_parse.zig").lastManagedLoadProblem()) |problem| {
            const stderr = std_io.stderrWriter();
            try stderr.print(
                "error: failed to load config: {s}.\n" ++
                    "  - This is the administrator's managed config; it fails closed, so zcode does not run until it is fixed.\n" ++
                    "  - Ask whoever manages this machine. `zcode doctor enterprise --json` reports the same problem.\n",
                .{problem},
            );
            std.process.exit(2);
        }
        // FileTooBig / StreamTooLong (0.16's readFileAlloc(.limited(N))
        // error for an over-limit read): config_parse already emitted a
        // targeted line naming the offending file and the 1 MiB limit.
        // Exit silently -- the generic "Delete the file" fallback below
        // would otherwise pile a second, misleading hint onto the same
        // error.
        if (err == error.FileTooBig or err == error.StreamTooLong) std.process.exit(2);
        const stderr = std_io.stderrWriter();
        // AccessDenied: the generic "Delete the file to start fresh"
        // hint is actively dangerous (the user's real config is
        // unreadable by zcode's effective uid, not corrupt) and the
        // "syntax errors" hint is irrelevant. Give a targeted hint
        // naming the permission issue instead.
        if (err == error.AccessDenied) {
            try stderr.writeAll(
                "error: failed to load config: permission denied reading config file.\n" ++
                    "  - Check the file's mode and owner; zcode does not elevate.\n" ++
                    "  - Run `zcode config path` to see the candidate paths.\n",
            );
            std.process.exit(2);
        }
        // NotDir: a component of a candidate config path was not a
        // directory (e.g. $HOME=/dev/null in a container misconfig;
        // or ~/.zcode is a regular file blocking the config
        // subdirectory). Same "Delete the file" problem as the
        // other non-syntax errors above.
        if (err == error.NotDir) {
            try stderr.writeAll(
                "error: failed to load config: a path component is not a directory.\n" ++
                    "  - Run `zcode config path` to see the candidate paths.\n" ++
                    "  - Check whether $HOME / $XDG_CONFIG_HOME points at a directory (common container misconfig: HOME=/dev/null).\n",
            );
            std.process.exit(2);
        }
        // Overflow / InvalidCharacter: config_parse already emitted
        // a targeted `zcode: config error: `<key> = <value>`...`
        // line naming the offending key and the valid range.
        // Repeating the generic "Check for syntax errors / Delete
        // the file" hints here is redundant at best and dangerous at
        // worst (the user's real config has ONE bad numeric value,
        // not corruption). Exit 2 silently.
        if (err == error.Overflow or err == error.InvalidCharacter) std.process.exit(2);
        try stderr.print("error: failed to load config: {s}\n", .{@errorName(err)});
        try stderr.writeAll(
            "  - Check ~/.zcode/config.toml and ./.zcode/config.toml for syntax errors\n" ++
                "  - Run with --verbose for details\n" ++
                "  - Delete the file to start fresh; defaults will be regenerated\n",
        );
        std.process.exit(2);
    };
    defer loaded_cfg.deinit(allocator);
    // The settings `env` block configures this process too, not only the tools
    // it spawns -- see `applySettingsEnvToProcess`. Applied straight after the
    // load so every later reader (provider routing, custom headers, the
    // credential helper, feature switches) sees the merged value.
    applySettingsEnvToProcess(&loaded_cfg.config);
    // `DISABLE_AUTO_COMPACT` is documented as an override OF the
    // `autoCompactEnabled` setting -- "Set to 1 to disable automatic
    // compaction ... Overrides the autoCompactEnabled setting" -- so it has to
    // beat a settings file that turns the key explicitly on, not merely agree
    // with one that turns it off. `DISABLE_COMPACT` ("disable all compaction")
    // is folded in by the same resolver, because the automatic kind is part of
    // "all"; the explicit kinds it also covers (`/compact`, a model-requested
    // compaction) are stopped at `forceCompactionWithInstructions`, which this
    // field does not gate. Folded back into the Config once, here,
    // rather than re-checked by each of the half-dozen readers of that field
    // (the per-turn compaction path, the reported-usage trigger, the REPL's
    // "Context low" footer, /context, the /config bridge): one decision means
    // none of them can disagree. Deliberately AFTER
    // `applySettingsEnvToProcess`, so a settings `env` block that sets the
    // variable counts the same as one inherited from the shell.
    loaded_cfg.config.auto_compact_enabled = @import("core/autocompact_threshold.zig")
        .sessionAutoCompactEnabled(loaded_cfg.config.auto_compact_enabled);
    // settings.json `alwaysThinkingEnabled` is a parameter of the Messages
    // body, so it is handed to `core/wire_limits.zig` alongside the three
    // environment knobs that decide the same parameter rather than being read
    // from `Config` at one request site. Installed here, right after the load,
    // because every request the run emits -- main-loop turns, subagent turns,
    // the compaction summary -- must honour "off for every session", and those
    // bodies are built from `ModelRequest` literals in a dozen places.
    @import("core/wire_limits.zig").installAlwaysThinkingSetting(loaded_cfg.config.always_thinking_enabled);
    // An admin lock on the `sandbox` key has to reach `excludedCommands` too:
    // that key is the one other route a settings file has out of the OS
    // sandbox, and `resolveBashSandboxProfile` / `sandboxDisableGate` already
    // refuse `dangerouslyDisableSandbox` under the same lock. Installed here
    // rather than inside `sandbox_settings.install` because the lock comes
    // from the TOML config, which is only loaded now.
    //
    // The managed posture is installed for the process here too, for the
    // consumers that hold no `Config` (the permission-rule matcher, the
    // working-directory list, the bypass predicate); see
    // `core/managed_lock.zig`.
    {
        const posture = managed_lock.Posture.fromConfig(&loaded_cfg.config);
        managed_lock.install(posture);
        @import("core/sandbox_settings.zig").installManagedPosture(
            posture.sandbox != null,
            managed_lock.allowRulesMustBeManaged(posture),
        );
    }
    // The second half of "did anybody ask for the OS shell sandbox". The
    // documented switch is `sandbox.enabled`, which arrived with
    // `sandbox_settings.install` above; zcode's own `sandbox` PROFILE is the
    // other asker, and whether the operator named it lives in the TOML config,
    // which is only loaded now -- the same seam, and the same reason, as the
    // managed lock on the line above.
    @import("core/sandbox_settings.zig").installNativeProfileExplicit(loaded_cfg.config.sandbox_explicit);
    loaded_cfg.config.validate() catch |err| {
        const stderr = std_io.stderrWriter();
        // Surface per-error hints that name the valid set. Before this,
        // `--sandbox nope` printed
        //   error: invalid configuration: InvalidSandboxProfile
        // and left the user to grep source for the known values.
        switch (err) {
            error.InvalidSandboxProfile => try stderr.print(
                "error: invalid --sandbox '{s}'. Expected one of: read-only, workspace-write, no-network, danger-full-access, none.\n",
                .{loaded_cfg.config.sandbox},
            ),
            error.InvalidApprovalMode => try stderr.print(
                "error: invalid --approval-mode/--permission-mode '{s}'. Expected one of: default, tiered-auto, manual, strict, acceptEdits, plan, bypassPermissions, dontAsk, auto.\n",
                .{loaded_cfg.config.approval_mode},
            ),
            error.InvalidProvider => try stderr.print(
                "error: invalid provider '{s}'. Expected one of: openai, anthropic, gemini, deepseek, groq, openrouter, azure, azure-openai, local, ollama, openai-compatible, mock.\n",
                .{loaded_cfg.config.default_provider},
            ),
            error.InvalidPreprocessorProvider => try stderr.print(
                "error: invalid --preprocessor-provider '{s}'. Expected one of: openai, anthropic, gemini, deepseek, groq, openrouter, azure, azure-openai, local, ollama, openai-compatible, mock.\n",
                .{loaded_cfg.config.preprocessor_provider},
            ),
            error.InvalidPreprocessorModel => try stderr.writeAll(
                "error: invalid configuration: --preprocessor is enabled but preprocessor_model is empty.\n  - Pass --preprocessor-model <id> or set `preprocessor_model` in config.toml.\n",
            ),
            error.InvalidModel => try stderr.writeAll(
                "error: invalid configuration: default_model is empty.\n  - Set a model via --model <id> or `default_model = \"...\"` in config.toml.\n",
            ),
            error.InvalidModelContextWindow => try stderr.writeAll(
                "error: invalid configuration: model_context_window must be > 0.\n  - Set a positive integer in config.toml (typical: 128000 or 200000).\n",
            ),
            error.InvalidReservedOutput, error.InvalidReservedReasoning => try stderr.writeAll(
                "error: invalid configuration: reserved_output_tokens + reserved_reasoning_tokens must not exceed model_context_window.\n  - Lower the reserved-* values in config.toml or raise model_context_window.\n",
            ),
            error.InvalidUiDensity => try stderr.print(
                "error: invalid ui_density '{s}'. Expected one of: full, clean.\n",
                .{loaded_cfg.config.ui_density},
            ),
            error.InvalidApiProfile => try stderr.print(
                "error: invalid api_profile '{s}'. Expected one of: read-only, editor, full.\n",
                .{loaded_cfg.config.api_profile},
            ),
            error.InvalidApiRole => try stderr.print(
                "error: invalid api_role '{s}'. Expected one of: none, viewer, auditor, editor, owner.\n",
                .{loaded_cfg.config.api_role},
            ),
            error.InvalidApiOidcConfig => try stderr.writeAll(
                "error: invalid API OIDC configuration: set api_oidc_issuer + api_oidc_audience plus api_oidc_hs256_secret or api_oidc_jwks_json/api_oidc_jwks_file/api_oidc_jwks_url.\n",
            ),
            error.InvalidApiAuthConfig => try stderr.writeAll(
                "error: invalid API auth configuration: api_auth_required=true needs api_bearer_token or complete OIDC settings (HS256 secret or RS256 JWKS json/file/url).\n",
            ),
            error.InvalidEgressAllowlist => try stderr.writeAll(
                "error: invalid egress_allowlist. Use comma-separated hosts such as api.openai.com,*.anthropic.com; do not include schemes or paths.\n",
            ),
            error.InvalidEgressDenylist => try stderr.writeAll(
                "error: invalid egress_denylist. Use comma-separated hosts such as evil.com,*.bad.example; do not include schemes or paths.\n",
            ),
            error.InvalidTheme => try stderr.print(
                "error: invalid ui_theme '{s}'. Check `src/core/ui_theme.zig` parseThemeSetting for the accepted set.\n",
                .{loaded_cfg.config.ui_theme},
            ),
            else => {
                try stderr.print("error: invalid configuration: {s}\n", .{@errorName(err)});
                try stderr.writeAll(
                    "  - See 'zcode --help' for valid CLI flags\n" ++
                        "  - Review ~/.zcode/config.toml and ./.zcode/config.toml\n" ++
                        "  - Common causes: reserved_output_tokens + reserved_reasoning_tokens exceeds model_context_window; unknown provider/sandbox/approval_mode values\n",
                );
            },
        }
        std.process.exit(2);
    };

    // wp4-cli-flags: copy every CLI-flag-carrier value into its matching new
    // Config field (see core/config.zig's field docs). These flags' actual
    // BEHAVIOR is owned by other parity packages (permissions/sessions/sdk);
    // this package's contract is only that the flag parses and the value
    // reaches `cfg` unmutated for that package to consume.
    try applyCliFlagCarrierFields(allocator, &loaded_cfg.config, &opts);
    // A flag that would widen a managed lock is refused before anything runs,
    // naming the key. Unmanaged machines are untouched: with no lock every
    // check below passes.
    refuseFlagsThatWidenManagedLocks(allocator, cwd, &opts, &loaded_cfg.config);
    // cli-flags-missed-115: `applyCliFlagCarrierFields` above OR's the CLI
    // flag INTO `cfg.verbose` (config -> cfg is a one-way carry by design),
    // but every actual verbosity gate in the codebase reads `opts.verbose`
    // directly, not `cfg.verbose` -- so a `verbose = true` config.toml
    // default with no `--verbose` flag on the command line previously had
    // zero effect anywhere. Carry the merged value back so `--verbose`
    // genuinely "overrides" (i.e. is layered over) the config default, per
    // the reference's own help text for this flag.
    opts.verbose = loaded_cfg.config.verbose;

    // cli-flags-21/22/23: session-scoped overrides that are fully owned by
    // this package (they layer on top of already-implemented engines --
    // fallback_model/effort_level/autocompact_threshold -- without touching
    // config.toml).
    if (opts.effort) |lvl| {
        // Already validated and canonicalised at parse time, as the level the
        // user actually named -- nothing is collapsed on the way in.
        try loaded_cfg.config.setOwnedString(allocator, &loaded_cfg.config.reasoning_effort, lvl);
        // A `maxEffortLevel` cap outranks the flag, which the session runtime
        // applies for us (`effort_level.resolveStartupCapped`). All that is
        // left here is telling the user, because the flag is the one source
        // that was typed on this command line: "If you start a plain-text
        // `--print` run with `--effort` above the cap, a warning on stderr
        // names the requested and applied levels. In interactive sessions,
        // with `json` or `stream-json` output, or in background agents, that
        // warning goes to the debug log instead."
        reportEffortCap(&loaded_cfg.config, lvl, &opts);
    }
    // bench `agent-setting-runs-the-named-agent-as-the-main-session`: the
    // settings.json `agent` key -- "run the main thread as a named subagent,
    // so Claude Code applies that subagent's system prompt, tool
    // restrictions, and model to your session".
    //
    // Defaulting the FLAG from the key, rather than giving the key a reader of
    // its own, is what makes "`--agent` takes precedence over this key for one
    // session" true by construction: `opts.agent` is already threaded to every
    // entry point (`runInteractive`, `runOneShot`, the resume paths, the MCP
    // server), and the consumer -- `AgentRuntime.activateMainSessionAgent` --
    // already exists. A second route to the same decision is how the flag and
    // the key end up disagreeing on one of the nine call sites.
    //
    // Only when the flag said nothing: a flag value of `""` is not reachable
    // (the parser rejects an empty `--agent`), so "unset" is unambiguous here.
    if (opts.agent == null and loaded_cfg.config.session_agent.len > 0) {
        opts.agent = loaded_cfg.config.session_agent;
    }
    if (opts.autocompact) |raw| {
        applyAutocompactOverride(raw) catch {
            try std_io.stderrWriter().print(
                "error: invalid --autocompact '{s}'. Expected \"auto\" or a token count like 200000 or 200k (100k-1M).\n",
                .{raw},
            );
            std.process.exit(2);
        };
    }
    if (opts.agents_json) |raw| {
        // cli-flags-05: reuse the "spawner sets env, reader reads it"
        // pattern -- core/agents.zig's list()/findByName() pick this up
        // via ENV_CLI_AGENTS_JSON with no signature changes at any call
        // site. Already validated as well-formed JSON at parse time, and
        // already JSON TEXT whichever form the flag took -- `args.zig`
        // reads the documented `--print`-only file form to its contents
        // before this point, so nothing downstream has to know a path was
        // ever involved.
        try @import("core/env.zig").setOverride(@import("core/agents.zig").ENV_CLI_AGENTS_JSON, raw);
    }
    try applyPluginDirSources(allocator, &opts);
    if (opts.betas) |raw| {
        // cli-flags-19: reuse the existing ZCODE_ANTHROPIC_BETA passthrough
        // (providers/anthropic.zig's buildAnthropicBetaValue already reads
        // it and appends it to every Anthropic request's anthropic-beta
        // header) instead of adding a parallel header-injection path.
        try @import("core/env.zig").setOverride("ZCODE_ANTHROPIC_BETA", raw);
    }
    if (opts.fallback_model) |raw| {
        if (!opts.print) {
            try std_io.stderrWriter().writeAll("error: --fallback-model only works with --print.\n");
            std.process.exit(2);
        }
        // "Set a chain for one session with the --fallback-model flag, which
        // accepts a comma-separated list" -- the WHOLE list, which
        // `cfg.fallback_model` carries comma-separated and
        // `core/fallback_model.zig` walks one entry per overload burst.
        //
        // "Each entry accepts a model name or alias", so `haiku` has to become
        // a model id. config_parse.resolveModelAliases does this for the
        // `fallbackModel` setting, but it ran during load() -- before this flag
        // was applied -- so a bare alias on the flag would reach the wire as
        // the model id `haiku`, which no provider serves. Resolve the chain
        // here, at the flag's own seam.
        //
        // The route comes from the config this flag is about to land in, so a
        // `default_provider = "openrouter"` session does not get a chain entry
        // silently rewritten by the Anthropic-API-only retired-Opus remap.
        const model_alias_mod = @import("core/model_alias.zig");
        const resolved_chain = try model_alias_mod.resolveChain(
            allocator,
            raw,
            model_alias_mod.Route.forProvider(loaded_cfg.config.default_provider),
        );
        defer allocator.free(resolved_chain);
        if (resolved_chain.len > 0) {
            try loaded_cfg.config.setOwnedString(allocator, &loaded_cfg.config.fallback_model, resolved_chain);
        }
    }
    if (opts.await_initialize and !(opts.input_format != null and std.mem.eql(u8, opts.input_format.?, "stream-json"))) {
        try std_io.stderrWriter().writeAll("error: --await-initialize requires --input-format=stream-json.\n");
        std.process.exit(2);
    }
    if (opts.no_session_persistence and !opts.print) {
        try std_io.stderrWriter().writeAll("error: --no-session-persistence only works with --print.\n");
        std.process.exit(2);
    }

    // `CLAUDE_CODE_SKIP_PROMPT_HISTORY` reaches the same switch the flag
    // above does -- documented as doing "the same in any mode" as
    // `--no-session-persistence` (cli-reference), which is also why it is
    // applied HERE and not at parse time.
    //
    // The order is the whole point. The flag is refused outside `--print`
    // three lines up; folding the variable into `opts` before that check
    // would make an exported `CLAUDE_CODE_SKIP_PROMPT_HISTORY=1` turn every
    // interactive `zcode` on the machine into an exit-2 usage error, i.e.
    // exactly the opposite of "in any mode". Applied after it, the variable
    // inherits the flag's behaviour and none of its gate.
    //
    // Both fields are set because they have different readers and neither is
    // derived from the other: the four `removeSessionArtifacts` call sites
    // and `RunCaps.no_session_persistence` read `opts`, while anything
    // holding a `Config` reads `cfg`. Setting only `cfg` was the tempting
    // half-fix and leaves the transcript on disk, since nothing reads
    // `cfg.no_session_persistence` to decide whether to persist; setting only
    // `opts` leaves a `Config` that misreports the session.
    if (@import("core/session_persistence.zig").skipPromptHistory()) {
        opts.no_session_persistence = true;
        loaded_cfg.config.no_session_persistence = true;
    }

    // permissions-settings-006: `permissions.disableBypassPermissionsMode` is
    // how permission bypass is forbidden. Enforce it here, before a single
    // tool can run. The key is documented as working from "any scope", and
    // the two kinds of scope earn different consequences:
    //
    //   - MANAGED/policy settings: fail the invocation outright rather than
    //     silently downgrading the mode -- an operator who asked for bypass
    //     must learn that it was refused by machine policy, not wonder later
    //     which mode ran.
    //   - The ordinary chain (--settings, user, project, local): the
    //     documented use is "a user can set it in their own settings to lock
    //     themselves out of bypass mode", a self-imposed guard rail, not a
    //     policy violation. So the run STARTS, in a mode that is simply not
    //     bypass, and every call it makes faces the normal gate. Aborting
    //     here instead would turn a user's own safety setting into a broken
    //     CLI for every script that passes `--permission-mode
    //     bypassPermissions`.
    if (requestsPermissionBypass(&opts, &loaded_cfg.config)) {
        // `--restricted` refuses the mode outright, and is checked first
        // because it is the narrowest, most explicit refusal of the three
        // arms here: the operator asked for restricted mode and for bypass in
        // the same invocation, which is self-contradictory, and no settings
        // file anywhere can resolve it.
        //
        // Documented (permission-modes, "Restricted mode refuses
        // bypassPermissions"): "Claude Code refuses `bypassPermissions` in a
        // session you start with `--restricted`. ... If you see `Error:
        // bypassPermissions not supported in restricted mode`, remove the
        // flag or setting that enables `bypassPermissions`, such as
        // `--dangerously-skip-permissions`."
        //
        // REFUSED, not downgraded -- the whole point of restricted mode is
        // that an evaluation harness can trust the sandbox it launched, so a
        // contradiction must stop the session rather than start one in a mode
        // nobody chose. `requestsPermissionBypass` is the predicate for all
        // the ways in (`-y`, `--yolo`, `--dangerously-skip-permissions`,
        // `--permission-mode bypassPermissions`, a config `approval_mode`),
        // which is why the check sits inside it instead of looking at
        // `--permission-mode` alone: the docs name
        // `--dangerously-skip-permissions` as a trigger, and that flag never
        // touches `approval_mode`.
        if (opts.restricted) {
            std.log.warn("bypassPermissions refused: --restricted is in effect", .{});
            try std_io.stderrWriter().writeAll(
                "Error: bypassPermissions not supported in restricted mode\n" ++
                    "  - Remove the flag or setting that enables bypassPermissions\n" ++
                    "    (-y / --yolo / --dangerously-skip-permissions, or\n" ++
                    "    --permission-mode bypassPermissions).\n" ++
                    "  - Or drop --restricted if the session really needs to bypass\n" ++
                    "    every permission check.\n",
            );
            std.process.exit(2);
        }
        if (permission_rules_mod.bypassPermissionsDisabled(allocator, cwd)) {
            std.log.warn(
                "permission bypass refused: managed settings set permissions.disableBypassPermissionsMode",
                .{},
            );
            try std_io.stderrWriter().writeAll(
                "error: permission bypass is disabled on this machine by managed settings\n" ++
                    "  (permissions.disableBypassPermissionsMode in the policy settings.json).\n" ++
                    "  - -y / --yolo / --dangerously-skip-permissions and\n" ++
                    "    --permission-mode bypassPermissions are refused here.\n" ++
                    "  - Re-run without them, or ask whoever manages this machine's policy.\n",
            );
            std.process.exit(2);
        }
        if (permission_rules_mod.bypassPermissionsDisabledInSettings(allocator, cwd, opts.settings_path)) {
            try downgradeRequestedBypassMode(allocator, &opts, &loaded_cfg.config);
        }
    }

    // settings-03: before applying managed-file keys for real, gate any
    // dangerous ones (command-helper keys, non-safe env vars, a [hooks]
    // section) behind an accept/reject prompt -- but only when interactive and
    // only when the dangerous set has changed vs the last-approved snapshot. On
    // reject we exit(1). Non-interactive runs skip the prompt (so automation is
    // never blocked), matching the reference trust-dialog behavior.
    maybeGateManagedDangerousSettings(allocator, &loaded_cfg, &opts);

    // A deployed managed-settings.json that is unusable (invalid JSON,
    // oversize, unreadable) used to be discarded silently, dropping the whole
    // managed deny list and the allowManaged*Only switches and starting the
    // session fully permissive. Fail closed, the same way the managed TOML
    // path already does. `ensurePolicySourceReadable` prints the file and the
    // reason before returning.
    @import("core/settings_sources.zig").ensurePolicySourceReadable(allocator) catch {
        std.process.exit(2);
    };

    @import("core/egress.zig").configureRuntimePolicy(
        loaded_cfg.config.egress_allowlist,
        loaded_cfg.config.egress_denylist,
        loaded_cfg.config.egress_allow_private_network_plaintext,
    );

    // `modelOverrides` is fleet policy in the same sense the egress lists
    // above are: it decides which account a request is billed to, so it has to
    // hold for EVERY request this process sends, not only the ones built by
    // the funnel that has `cfg` in scope. Auto-compaction's summarizer, the
    // preprocessor, the tool-use summary and prompt/agent hooks each build
    // their own `ModelRequest`, and the hook path has no `Config` anywhere in
    // its call chain -- see `core/model_overrides.zig`. Installed here, after
    // every settings layer has merged and before anything can send.
    @import("core/model_overrides.zig").configureRuntimeMap(
        loaded_cfg.config.model_overrides.items,
    );

    // `${CLAUDE_EFFORT}` in a skill body or an `allowed-tools` rule -- "The
    // current effort level: `low`, `medium`, `high`, `xhigh`, or `max`. Use
    // this to adapt skill instructions to the active effort setting."
    //
    // Installed here for the same reason the two blocks above are: skill
    // rendering is reached from the `/name` expander, the `/skill` built-in and
    // the `Skill` tool, and none of those has a `Config` in scope. The level
    // comes out of the SAME functions the session runtime resolves its own
    // level with -- `resolveStartupCapped`, so the `maxEffortLevel` cap binds
    // it, then `resolveVarLevel` for the `auto` case -- rather than a second
    // reading of the same settings. `/effort <level>` refreshes it mid-session
    // (`repl_commands.handleEffortSet`).
    {
        const effort_level_mod = @import("core/effort_level.zig");
        effort_level_mod.installSessionVarLevel(effort_level_mod.resolveVarLevel(
            effort_level_mod.resolveStartupCapped(
                loaded_cfg.config.reasoning_effort,
                loaded_cfg.config.max_effort_level,
            ),
            loaded_cfg.config.default_model,
        ));
    }

    // The policy step: administrator floor, control-plane bundle, user file
    // (src/policy/policy_load.zig). A control plane that cannot be reached
    // warns and uses the last verified bundle rather than stopping every run;
    // `doctor enterprise` is told to report a broken tier instead of exiting,
    // because it is the command that explains what is broken.
    var policy = try @import("policy/policy_load.zig").loadForRun(allocator, &loaded_cfg, .{
        .tolerate_errors = opts.command == .doctor_enterprise,
    });
    defer policy.deinit();

    // The sealed head's mirror lives in zcode_home, outside the log
    // directory, so removing the directory (log and key together) is
    // noticed by the next writer instead of silently starting over.
    const audit_mirror_path = try std.fs.path.join(allocator, &.{ loaded_cfg.paths.zcode_home, logger_mod.head_file_name });
    defer allocator.free(audit_mirror_path);
    const audit_options: logger_mod.Options = .{
        .retention_days = loaded_cfg.config.audit_retention_days,
        .anchor_mirror_path = audit_mirror_path,
    };
    // A logger that cannot start (an unwritable or full log directory, an
    // unreadable key) used to stop every command, `doctor` included, with
    // advice to delete hmac.key -- which makes every earlier entry
    // unverifiable. Now zcode says what is wrong and keeps going on a logger
    // that records nothing: `doctor` reports it as a failed check, and
    // `audit_fail_closed` makes tools refuse.
    var audit = logger_mod.AuditLogger.initWithOptions(allocator, loaded_cfg.paths.logs_dir, audit_options) catch |err| blk: {
        try std_io.stderrWriter().print(
            "warning: the audit log in {s} cannot be used ({s}): {s}.\n  - zcode continues, but nothing is recorded in the audit log{s}.\n  - `zcode doctor` shows this as the audit_log check.\n",
            .{
                loaded_cfg.paths.logs_dir,
                @errorName(err),
                logger_mod.startupProblem(err),
                if (loaded_cfg.config.audit_fail_closed) "; tools refuse to run because audit_fail_closed = true" else "",
            },
        );
        break :blk try logger_mod.AuditLogger.initUnavailable(allocator, loaded_cfg.paths.logs_dir, audit_options, err);
    };
    defer audit.deinit();
    // `--no-session-persistence` keeps bodies out of the audit log whatever
    // `privacy_redact_prompt_bodies` says: a run told not to write the
    // conversation to disk must not leave it in the log instead.
    audit.setRedactPromptBodies(loaded_cfg.config.privacy_redact_prompt_bodies or loaded_cfg.config.no_session_persistence);
    audit.setFailClosed(loaded_cfg.config.audit_fail_closed);
    // Every event the logger writes is shipped when shipping is enabled, so
    // session, API and permission events reach the collector too.
    if (loaded_cfg.config.cloud_telemetry_opt_in and loaded_cfg.config.control_plane_url.len > 0) {
        try audit.setRemote(loaded_cfg.config.control_plane_url, loaded_cfg.config.control_plane_token);
    }
    // Modules that are not handed the logger (policy sync, config writes,
    // the keychain) record through this; events recorded before now are
    // written here.
    logger_mod.installProcessLogger(&audit);

    // enterprise-ops-002: start the OTLP push exporter.
    //
    // core/otel_export.zig had a complete push exporter that nothing ever
    // called, so setting the standard OTEL_EXPORTER_OTLP_ENDPOINT did
    // nothing for a normal `zcode run` / REPL invocation: the only live
    // consumers were the daemon's pull endpoints, and no collector can
    // scrape a short-lived CLI process. The loop is started here and
    // flushed on the way out (stopAndFlush pushes a final batch), so even
    // a one-shot run delivers its metrics.
    //
    // Inert unless an endpoint is configured AND consent is given, by
    // cloud_telemetry_opt_in or ZCODE_ENABLE_TELEMETRY /
    // CLAUDE_CODE_ENABLE_TELEMETRY.
    var otel_exporter_cfg = otel_export.parseFromEnv(allocator) catch null;
    defer if (otel_exporter_cfg) |*exporter_cfg| exporter_cfg.deinit();
    var otel_push_loop: otel_export.PushLoop = undefined;
    var otel_push_started = false;
    defer if (otel_push_started) otel_push_loop.stopAndFlush();
    if (otel_exporter_cfg) |*exporter_cfg| {
        if (otel_export.shouldPush(
            exporter_cfg,
            loaded_cfg.config.cloud_telemetry_opt_in,
            otel_export.telemetryEnabledByEnv(),
        )) {
            otel_push_loop = .{ .config = exporter_cfg, .transport = otel_export.defaultTransport };
            otel_push_loop.start();
            otel_push_started = true;
        }
    }

    @import("core/keychain.zig").require_os_backend = loaded_cfg.config.keychain_require_os_backend;
    // Erasing sessions, and replacing a lost key, must work when the key is
    // gone: those commands open the store without requiring one.
    // So must the commands that read no session at all -- above all the
    // doctors, which have to be able to report a broken or refused keychain.
    // They open the key if it is there, and never mint one.
    const session_key_required = loaded_cfg.config.session_encryption_enabled and switch (opts.command) {
        .session_delete, .project_purge, .session_list => false,
        .session_rotate_key => !opts.replace_lost_key,
        .doctor_general, .doctor_enterprise, .version, .help, .completion, .list_env => false,
        .keychain_set, .keychain_get, .keychain_delete, .keychain_list => false,
        .config_show, .config_path, .config_schema, .policy_show, .policy_validate, .audit_verify => false,
        .trust_status, .trust_allow, .trust_revoke, .trust_hooks, .trust_hook_allow, .trust_hook_revoke => false,
        .providers_status, .providers_logout, .models_list => false,
        else => true,
    };
    var store = session_store.Store.init(allocator, loaded_cfg.paths.sessions_dir, session_key_required) catch |err| switch (err) {
        error.SessionKeyPersistFailed, error.SessionKeyMissing, error.SessionKeyLocked, error.SessionKeyUnavailable, error.InvalidSessionKey => {
            try @import("session/at_rest.zig").writeLoadErrorHelp(std_io.stderrWriter(), err);
            std.process.exit(2);
        },
        else => return err,
    };
    defer store.deinit();
    store.allow_partial = opts.allow_partial;

    // bench-r19 FIX-UP: tell the store the run was asked to leave nothing on
    // disk. The four `removeSessionArtifacts` call sites delete what the store
    // CREATED after the fact, which cannot work for a transcript the caller
    // named with `--resume <path>`: that file is the user's, so it is neither
    // deleted nor rewritten. `Store.appendTurn` is what honours the flag for
    // such a session, by not writing to it at all -- which it can only do if
    // it knows. Read from `cfg` rather than `opts` because
    // `CLAUDE_CODE_SKIP_PROMPT_HISTORY` (applied above, "does the same in any
    // mode") lands in both and this is a Config reader.
    store.persistence_disabled = loaded_cfg.config.no_session_persistence;

    // Tell the store which project this run belongs to, ONCE, for every
    // command -- `store.active_cwd` is what selects
    // `<zcode_home>/projects/<name>/` over the pre-sharding flat
    // `sessions_dir` (`Store.sessionPath`, `Store.listForActiveProject`,
    // `Store.cleanupOldSessions`).
    //
    // It used to be set only on the `--resume` / `--continue` arms, so a
    // BRAND-NEW session -- every `--print` run, every REPL start -- fell back
    // to the flat layout and the per-project bucket only ever filled up on a
    // later resume. Three things were wrong with that, in increasing order of
    // visibility:
    //
    //   - The documented layout is `projects/<project>/<session-id>.jsonl`
    //     (sessions page), so the file a caller goes looking for was not where
    //     the docs say, and `CLAUDE_CODE_PROJECT_DIR_NAME` -- which names that
    //     very directory (`paths.projectDirNameOverride`) -- could not take
    //     effect at all, because nothing on the new-session path asked for a
    //     project directory in the first place.
    //   - Every install's sessions piled into one flat directory shared by
    //     every project, which is the state per-project sharding exists to
    //     avoid.
    //   - `cleanupOldSessions`'s own doc comment reasons from "`sessionPath`
    //     prefers the per-project bucket whenever `active_cwd` is set, and
    //     production always sets it". That sentence is what this line makes
    //     true; it was not.
    //
    // Nothing is stranded by the switch: `sessionPath` checks the project
    // bucket, then the legacy flat dir, then every other project bucket, so a
    // transcript written under the old layout still resumes by id, and
    // `listForActiveProject` deliberately folds the flat directory into every
    // project's view.
    store.active_cwd = cwd;

    // Retire stale .jsonl session files based on session_retention_days
    // (default 0 = no-op). Mirrors how core/logger.zig runs cleanupOldLogs
    // at AuditLogger init -- the storage primitive is in src/session/
    // store.zig cleanupOldSessions and the wire-up happens here so the
    // sweep runs once per process startup before any user-visible work.
    // Failures are logged and swallowed so a broken sweep can't block
    // session storage from working.
    if (loaded_cfg.config.session_retention_days > 0) {
        // cli-repl-sessions-01: the sweep spares any session a live process
        // holds (it reads the cross-session registry itself), but it cannot
        // know about the session THIS process is about to open -- we have not
        // registered yet, and the sweep runs before the command switch, so
        // without this it is free to delete the very transcript the
        // invocation was launched to resume. Collected here rather than in
        // the store because argv is what names it.
        var protected: std.ArrayList([]const u8) = .empty;
        defer protected.deinit(allocator);
        // `--session-id <uuid>` pins the id this run will create or reopen.
        if (loaded_cfg.config.session_id.len > 0) try protected.append(allocator, loaded_cfg.config.session_id);
        // Every `session <sub> <id>` command and `--resume <id>` carry the
        // target in `subject`; it may be an id PREFIX, which the store
        // matches as one.
        if (opts.subject) |subject| try protected.append(allocator, subject);
        // `--continue` (and a bare `--resume`) name no id at all: the target
        // is whatever the project's most recent session is.
        const continue_target: ?[]u8 = switch (opts.command) {
            .session_continue, .session_resume => blk: {
                const saved_cwd = store.active_cwd;
                store.active_cwd = cwd;
                defer store.active_cwd = saved_cwd;
                break :blk session_mgmt.session_cmds.resolveContinueTarget(allocator, &store, opts.all_projects) catch null;
            },
            else => null,
        };
        defer if (continue_target) |target| allocator.free(target);
        if (continue_target) |target| try protected.append(allocator, target);
        store.retention_protected_ids = protected.items;
        defer store.retention_protected_ids = &.{};

        const cleanup_result = store.cleanupOldSessions(loaded_cfg.config.session_retention_days) catch |err| blk: {
            std.log.warn("session retention sweep failed: {s}", .{@errorName(err)});
            break :blk session_store.Store.CleanupResult{};
        };
        // `dirs_scanned` exists so `deleted=0` can be told apart from "the
        // sweep never looked where sessions actually live" -- the latter is
        // what it silently did for every install with per-project session
        // buckets. That state is `deleted=0 errors=0 dirs_scanned=0`, so the
        // log line must NOT be gated on `deleted > 0 or errors > 0`, which is
        // exactly the case it has to report. See `retentionSweepLogLevel`.
        if (retentionSweepLogLevel(verboseLogsEnabled(&opts), cleanup_result)) |level| {
            const args = .{ cleanup_result.deleted, cleanup_result.spared_live, cleanup_result.errors, cleanup_result.dirs_scanned, loaded_cfg.config.session_retention_days };
            switch (level) {
                .info => std.log.info(RETENTION_SUMMARY_FMT, args),
                .warn => std.log.warn(RETENTION_SUMMARY_FMT ++
                    " -- no session directory was readable, so nothing could have been pruned", args),
            }
        }
    }

    var mcp = try mcp_client.Client.init(allocator, loaded_cfg.paths.mcp_registry_path);
    defer mcp.deinit();

    // cli-flags-06: --mcp-config/--strict-mcp-config install CLI-supplied,
    // this-process-only MCP servers before scoped config is enabled, so both
    // `mcp list` and every tool call see them. `loadCliMcpConfig` takes
    // ownership; `setCliMcpConfig` hands that ownership to `mcp`, which
    // consumes it the first time it loads scoped config (or frees it in
    // `mcp.deinit()` if that never happens, e.g. `mcp add`/`mcp remove`
    // subcommands that never touch scoped config at all).
    if (opts.mcp_config.len > 0 or opts.strict_mcp_config) {
        var cli_servers: []mcp_config.ServerConfig = &.{};
        if (opts.mcp_config.len > 0) {
            cli_servers = loadCliMcpConfig(allocator, opts.mcp_config, &mcp) catch |err| blk: {
                std.log.warn("--mcp-config: failed to load one or more entries ({s})", .{@errorName(err)});
                break :blk &.{};
            };
        }
        mcp.setCliMcpConfig(cli_servers, opts.strict_mcp_config);
    }

    // An agent file's inline `mcpServers` block, when that agent IS the main
    // session (`--agent <name>`): "inline server definitions connect at
    // startup alongside servers from .mcp.json and settings files."
    //
    // Resolved HERE, ahead of `enableScopedConfig`, and not at activation
    // time. The merged scoped set is built once, on first use, and the agent is
    // not activated until a session object exists -- which is after the
    // registry is built, after the servers have connected, and after the first
    // request's tool schema was assembled. A spec read at activation time
    // therefore arrives too late to connect anything or to advertise a tool.
    //
    // Best-effort: an unresolvable name is left for `activateMainSessionAgent`
    // to report (it exits 2 with the "run `zcode agents list`" remedy), so a
    // typo is not reported twice from two different places.
    if (opts.agent) |agent_name| {
        if (@import("core/agents.zig").findByName(allocator, cwd, agent_name)) |found| {
            if (found) |resolved| {
                var spec = resolved;
                defer spec.deinit(allocator);
                // bench-r16: an agent that carries its own prompt is the
                // second documented way the session's system prompt stops
                // being zcode's, and a `-p` run that way "starts without the
                // git status snapshot". Recorded on the Config here, where the
                // spec is already in hand, because the agent is not activated
                // until a session object exists -- which is after the first
                // request's context blocks have been assembled. See
                // `Config.session_agent_own_system_prompt`.
                if (std.mem.trim(u8, spec.system_prompt, " \t\r\n").len > 0) {
                    loaded_cfg.config.session_agent_own_system_prompt = true;
                }
                if (spec.mcp_servers.len > 0) {
                    const servers = spec.mcp_servers;
                    spec.mcp_servers = &.{};
                    // The merge bucket is decided from the agent file's SCOPE,
                    // by `mcp_client.agentMcpOrigin` -- a workspace file's
                    // servers wait on workspace trust, a plugin file's are
                    // namespaced and demoted to the plugin bucket, and only
                    // the developer's own reach `local`. Not re-derived here:
                    // the one place that enumerates the scopes is the one
                    // place a new scope has to be thought about.
                    mcp.setAgentMcpConfigForScope(servers, spec.scope, spec.plugin_name);
                }
            }
        } else |_| {}
    }

    // Enable structured scoped-config loading so servers declared in a project
    // `.mcp.json` (with command/args/env or url/headers/headersHelper) actually
    // drive live connections, merged with the legacy `mcp add` registry. Unit
    // tests never call this, so they stay hermetic.
    //
    // cli-flags-12: --safe-mode disables MCP servers for this run -- skip
    // enabling scoped config entirely, so `.mcp.json`/`~/.claude.json`/
    // enterprise-managed/plugin-contributed servers never load. (The
    // legacy `zcode mcp add` registry is a narrower, disclosed exception:
    // its entries are consulted by a few call sites outside the scoped-config
    // path and are not suppressed here.)
    // mcp-ide-04: tell the client whether this run can actually ask the
    // operator anything, BEFORE scoped config is loaded. The project-approval
    // filter's non-interactive carve-out auto-approves every `.mcp.json`
    // server, which is defensible for a headless run (`-p`, CI, a piped
    // stdin: nobody is there to prompt, and the operator chose to run zcode
    // there) but NOT for the interactive REPL, where cloning an untrusted
    // repository would otherwise be enough to get its committed
    // `command`/`args` spawned with the full parent environment on the first
    // MCP call. Same TTY predicate as the managed-settings prompt above.
    //
    // `entersInteractiveRepl()` (args.zig) enumerates EVERY command that
    // reaches the REPL -- `-c`/`--continue`, `-r`/`--resume`/`session resume`
    // and `attach` as well as the bare `.repl` -- because testing
    // `command == .repl` here left those three on the headless carve-out.
    const mcp_interactive = opts.entersInteractiveRepl() and
        !opts.quiet and
        !opts.json and
        std.c.isatty(std.posix.STDERR_FILENO) != 0 and
        std.c.isatty(std.Io.File.stdin().handle) != 0;
    mcp.setRunMode(if (mcp_interactive) .interactive else .non_interactive);
    // A non-interactive run waits for its servers before the first turn
    // ("When you pass `--mcp-config` with `-p`, Claude Code waits for
    // still-pending servers before running the first turn"), so their tools
    // are in the first request's tool set. An interactive REPL waits only for
    // a server that asked to be waited for with `alwaysLoad: true`, keeping
    // the input loop off MCP I/O.
    mcp.setConnectUpfront(!mcp_interactive);

    // `--bare` skips MCP-server auto-discovery: per the public docs, "only
    // servers supplied on the command line connect, for example with
    // --mcp-config". bench-r13 moved that answer OFF this switch and into the
    // load's source list, because the switch could only ever deliver the
    // first half of that sentence: `enableScopedConfig` gates the merge, and
    // the merge is what installs the CLI-supplied servers, applies the
    // enterprise allow/deny policy, and makes `scopedConfigActive()` true so
    // `rpcRequestForServer` fails closed. With the switch off, `--bare
    // --mcp-config` connected nothing and fell through to the unpoliced legacy
    // registry -- the regression the `--restricted` round already paid for
    // once. `Client.loadScopedConfig` now silences the discovered sources for
    // `--bare` the same way it does for `--restricted`.
    //
    // `--restricted` needs the same project `.mcp.json` kept out -- it is a
    // committed file naming a `command` and `args` that get SPAWNED, with the
    // parent environment, on the first MCP call, and the project-approval
    // filter's non-interactive carve-out auto-approves every `.mcp.json`
    // server in a `-p`/SDK run (see `mcp_interactive` above), which is what a
    // restricted run overwhelmingly is. But it must NOT reach that by leaving
    // this switch off: `--mcp-config` is installed into the merge by the very
    // load this switch gates, and so are the enterprise allow/deny policy and
    // the fail-closed refusal that keeps `rpcRequestForServer` off the
    // unpoliced legacy registry. The lockdown therefore narrows the SOURCES
    // inside `Client.loadScopedConfig` (which reads `restricted_mode.active()`
    // directly, so the env spelling is covered too) and the switch stays on.
    if (mcpScopedConfigEnabled(&loaded_cfg.config)) mcp.enableScopedConfig() else mcp.mcp_off = true;

    // Chrome browser bridge (WebSocket server for lchrome extension)
    var browser_bridge = browser_bridge_mod.BrowserBridge.init(allocator, loaded_cfg.config.browser_bridge_port);
    var browser_bridge_started = false;
    // cli-flags-20: --chrome/--no-chrome override browser_bridge_enabled for
    // this process only.
    const chrome_enabled = opts.chrome orelse loaded_cfg.config.browser_bridge_enabled;
    if (chrome_enabled) {
        browser_bridge.start() catch |err| {
            std.log.warn("Chrome bridge: failed to start: {s}", .{@errorName(err)});
        };
        if (browser_bridge.server != null) {
            browser_bridge_started = true;
            if (verboseLogsEnabled(&opts)) {
                std.log.info("Chrome bridge: listening on port {d}", .{loaded_cfg.config.browser_bridge_port});
            }
        }
    }
    defer if (browser_bridge_started) browser_bridge.deinit();

    const browser_ptr: ?*browser_bridge_mod.BrowserBridge = if (browser_bridge_started) &browser_bridge else null;

    // `Setup` fires here, and only here: "Fires only when you launch Claude
    // Code with --init-only, or with --init or --maintenance in
    // non-interactive mode", with the matcher value naming the flag that
    // triggered it. Deliberately ahead of `dispatch` -- the documented
    // ordering for `--init`/`--maintenance` is "before the session" -- and
    // deliberately NOT inside the agent runtime's first turn, where it used to
    // fire on every single session regardless of flags.
    const setup_trigger: ?[]const u8 = if (opts.init_only)
        "init"
    else if (opts.print)
        opts.setup_trigger
    else
        null;
    if (setup_trigger != null or opts.init_only) {
        // One id for both events: they are two hooks of the SAME session, and
        // a consumer correlating them by `session_id` must not be handed two
        // different ones.
        const session_id = preSessionHookSessionId(allocator, &loaded_cfg.config) catch "";
        defer if (session_id.len > 0) allocator.free(session_id);
        if (setup_trigger) |trigger| firePreSessionHook(allocator, session_id, .{
            .event = .setup,
            .cwd = cwd,
            .trigger = trigger,
        });
        // "When you run `claude --init-only`, Claude Code runs Setup hooks and
        // SessionStart hooks with the `startup` matcher, then exits without
        // starting a conversation."
        if (opts.init_only) firePreSessionHook(allocator, session_id, .{
            .event = .session_start,
            .cwd = cwd,
            .source = "startup",
        });
    }
    // The zero model requests are part of the `--init-only` contract, so this
    // returns before `dispatch` -- any prompt on the command line is parsed
    // and then ignored. Exit status stays 0 ("On success, `--init-only` prints
    // nothing to the terminal").
    if (opts.init_only) return;

    dispatch(
        allocator,
        &opts,
        cwd,
        &loaded_cfg.config,
        &policy,
        &audit,
        &store,
        &mcp,
        browser_ptr,
    ) catch |err| {
        // cli-repl-sessions-02: this catch-all had the same hole `dispatch`
        // did -- it exited straight out of `main`, so none of `main`'s own
        // teardown defers ran on a failed run either. Every arm records the
        // status and RETURNS; `requested_exit_code`'s defer carries it out.
        //
        // AgentNotFound: activateAgentByNameStrict already printed
        // a targeted stderr line naming the missing agent; exit 2
        // without dumping the (provider=..., model=...) envelope
        // since it's a CLI argument problem, not a provider crash.
        if (err == error.AgentNotFound) {
            requestExitCode(2);
            return;
        }
        // UnknownOutputStyle: AgentRuntime.init already printed a
        // targeted stderr line. Same reasoning as AgentNotFound --
        // it is a CLI argument problem.
        if (err == error.UnknownOutputStyle) {
            requestExitCode(2);
            return;
        }
        // A closed stdout pipe (`zcode prompt inspect | head`) is not
        // a model/provider failure. Treat it like standard Unix tools:
        // stop writing and exit cleanly without the provider envelope.
        if (err == error.BrokenPipe) return;
        try writeRunError(std_io.stderrWriter(), err, loaded_cfg.config.default_provider, loaded_cfg.config.default_model);
        requestExitCode(1);
        return;
    };
}

/// OPS-19: what failed, in the right words. Only an error the provider layer
/// raises gets the `(provider=..., model=...)` envelope and its advice; a
/// local failure (disk full, read-only home, a locked state file, a closed
/// output) is named as one and never blamed on the model -- `session export`
/// of a large session used to print "An unexpected error occurred while
/// calling the model" for a local `WriteFailed`. Anything else is reported
/// as an internal error with where to report it. Exit status stays 1 (a
/// runtime error) in every case, as documented in `--help`.
fn writeRunError(writer: anytype, err: anyerror, provider: []const u8, model: []const u8) !void {
    if (isProviderError(err)) {
        const common = @import("providers/common.zig");
        try writer.print("\nerror: {s} (provider={s}, model={s})\n\n{s}\n", .{ @errorName(err), provider, model, common.describeProviderError(err) });
        return;
    }
    try writer.print("\nerror: {s}\n\n{s}\n", .{ @errorName(err), localErrorDescription(err) });
}

/// The error kinds the provider/transport layer reports, i.e. the ones
/// `common.describeProviderError` has specific advice for.
fn isProviderError(err: anyerror) bool {
    return switch (err) {
        error.UserCancelled,
        error.ConnectionRefused,
        error.ConnectionTimeout,
        error.DnsResolutionFailed,
        error.SslError,
        error.ModelNotFound,
        error.AuthenticationFailed,
        error.RateLimited,
        error.ServerOverloaded,
        error.RequestTooLarge,
        error.MaxTokensOverflow,
        error.InsufficientBalance,
        error.MissingApiKey,
        error.HttpTransport,
        error.UrlPolicyDenied,
        error.HttpStatusCode,
        error.CircuitBreakerOpen,
        error.BadRequest,
        => true,
        else => false,
    };
}

fn localErrorDescription(err: anyerror) []const u8 {
    return switch (err) {
        error.NoSpaceLeft, error.DiskQuota => "The disk is full (or over quota), so zcode could not write a file it needs.\n" ++
            "  - Free space on the volume holding ~/.zcode (or $XDG_CONFIG_HOME/zcode) and the current directory, then retry.",
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "zcode was not allowed to read or write a file it needs (permission denied or a read-only filesystem).\n" ++
            "  - Check the owner and mode of ~/.zcode and of the current directory; zcode does not elevate.",
        error.WriteFailed => "Writing zcode's output failed (the output was closed or is not writable).",
        error.StateFileLocked => "Another zcode process kept a state file locked; nothing was changed.\n" ++
            "  - Retry, or check for a stuck zcode process.",
        error.StateFileTooLarge, error.FileTooBig, error.StreamTooLong => "A file zcode had to read is larger than its size limit.",
        error.FileNotFound, error.NotDir, error.IsDir => "A file or directory zcode needed is missing, or is not the kind of entry expected.",
        error.OutOfMemory => "zcode ran out of memory.",
        error.MarketplaceEntryNotFound, error.PluginDependencyNotFound => "No configured marketplace lists that plugin (or a plugin it depends on).\n" ++
            "  - Run `zcode plugins marketplace` to see what is available.",
        error.MarketplaceNameAmbiguous => "More than one marketplace lists that name. Install it as <plugin>@<marketplace>.",
        error.MarketplaceIntegrityMismatch => "The download does not match the SHA-256 its marketplace pins, so it was not installed.",
        error.MarketplaceIntegrityRequired => "A remote plugin needs a pinned SHA-256 (`source_sha256`) in its marketplace entry; this one has none, so it was not installed.",
        error.MarketplaceUnsafeEntryName, error.InvalidMarketplacePackage, error.MarketplaceArchiveTooLarge => "The plugin package is malformed, unsafe to unpack or too large, so it was not installed.",
        error.InvalidMarketplaceSource, error.UnsupportedMarketplaceSource => "The marketplace entry names a source zcode cannot install from.",
        error.PluginPolicyInvalid => "The managed plugin block-list cannot be read, so no plugin can be installed until it is fixed.",
        error.PluginBlockedByPolicy => "Policy does not allow this plugin. Ask whoever manages this machine's zcode configuration.",
        error.PluginDependencyCycle, error.PluginCrossMarketplaceDependency => "The plugin's dependencies are not valid: they form a cycle or reach into another marketplace.",
        error.AuditLogUnwritable => "The audit log cannot be written and audit_fail_closed = true, so zcode stopped before doing anything unrecorded.\n" ++
            "  - Free disk space, or fix the owner and mode of ~/.zcode/logs. `zcode doctor` shows the audit_log check.",
        error.SettingsFileInvalid => "The project's .claude settings file is not valid JSON, so it was left as it is.\n" ++
            "  - Fix the file (settings.json or settings.local.json in .claude/) and run the command again.",
        error.JsonTooDeep => "A JSON document was nested deeper than zcode accepts (256 levels), so it was refused.",
        error.OpenFailed, error.ProcessFdQuotaExceeded, error.SymLinkLoop => "A file zcode needed could not be opened.\n" ++
            "  - Check the owner, mode and type (not a symlink) of the files in ~/.zcode, and the open-file limit.",
        error.RedirectRefused => "A server redirected zcode to an address it does not follow (another host with credentials, a private network, or plain http), so the request was refused.",
        error.McpOAuthResourceMismatch => "The MCP server's OAuth metadata names a different resource than the server itself, so the login was refused. The server's operator has to fix it.",
        error.McpOAuthStateMismatch => "The browser came back without this login's state value, so its token was not accepted. Start the login again from zcode.",
        error.McpOAuthTemplateNeedsState => "The `oauth:` URL needs a {{state}} placeholder, so zcode can tell its own login from someone else's token.\n" ++
            "  - For example: 'oauth:https://example.com/auth?redirect_uri={{callback_url}}&state={{state}}'",
        error.MarketplaceSourceDenied => "Policy does not allow this marketplace source. Ask whoever manages this machine's zcode configuration.",
        error.McpResponseTimeout, error.McpToolIdleTimeout => "The MCP server did not answer in time.\n" ++
            "  - Check the server with `zcode mcp test <name>`, or raise its `timeout`.",
        error.MessageTooLarge => "The other side sent a message larger than zcode accepts, so it was refused.",
        error.ServerNotFound, error.McpServerNotFound => "No MCP server of that name is configured, or it is not approved for this project.\n" ++
            "  - Run `zcode mcp list` to see the servers in use.",
        error.InvalidArgument => "An argument is not valid. Run `zcode --help` for the accepted forms.",
        else => "zcode stopped on an error it has no specific advice for. It is not a model or provider failure.\n" ++
            "  - Run with --verbose for details.",
    };
}

/// OPS-19: a text-mode headless run that failed prints its failure as the
/// result on stdout (the documented Claude Code behaviour, and what the
/// exit status 1 accompanies). When stdout is NOT a terminal -- captured by
/// `out=$(zcode -p ...)` or piped -- that text would otherwise never reach
/// anyone reading the log, so the one-line reason also goes to stderr.
/// On a terminal both streams are on screen and the line would only repeat.
fn reportHeadlessFailure(reason: @import("agent_runtime.zig").TerminalReason, body: []const u8) void {
    if (!sdk_headless.mapTerminalReason(reason).subtype.isError()) return;
    if (std.c.isatty(std.posix.STDOUT_FILENO) != 0) return;
    const stderr = std_io.stderrWriter();
    const first_line = std.mem.sliceTo(std.mem.trim(u8, body, " \t\r\n"), '\n');
    if (reason == .api_error and first_line.len > 0) {
        stderr.print("error: {f}\n", .{@import("core/display_safe.zig").text(first_line)}) catch {};
        return;
    }
    for (sdk_headless.terminalReasonErrors(reason)) |line| stderr.print("error: {s}\n", .{line}) catch {};
}

/// The session id the pre-session lifecycle hooks report. `--session-id` pins
/// it when given; otherwise a fresh v4 uuid, so a `Setup` hook always receives
/// the documented `session_id` field rather than an empty string. Caller frees.
fn preSessionHookSessionId(allocator: std.mem.Allocator, cfg: *const config_mod.Config) ![]u8 {
    if (cfg.session_id.len > 0) return allocator.dupe(u8, cfg.session_id);
    return @import("core/uuid.zig").allocV4(allocator);
}

/// Fire one pre-session lifecycle hook (`Setup`, or `--init-only`'s
/// `SessionStart`). Best-effort and non-blocking by construction: "Setup hooks
/// can't block; execution continues on any exit code", and "On every exit
/// code, Claude Code discards a Setup hook's JSON output fields" -- while for
/// `--init-only` there is no conversation for a `SessionStart`'s
/// `additionalContext` to be folded into either. So the outcome is dropped in
/// both cases, and a broken hook can never stop the run.
fn firePreSessionHook(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    ctx: @import("core/hooks.zig").HookContext,
) void {
    const hooks_mod = @import("core/hooks.zig");
    var filled = ctx;
    filled.session_id = session_id;
    var result = hooks_mod.runEvent(allocator, filled) catch return;
    result.deinit(allocator);
}

fn dispatch(
    allocator: std.mem.Allocator,
    opts: *cli.CliOptions,
    cwd: []const u8,
    // headless-sdk-missed-183: widened from `*const` to `*` (the caller's
    // `&loaded_cfg.config` was always a mutable pointer to begin with) so
    // runHeadlessDispatch can hand a genuinely mutable Config to
    // sdk_headless.RunContext -- see that struct field's doc comment.
    cfg: *config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
) !void {
    const stdout = std_io.stdoutWriter();
    const yolo_mode = opts.yolo;
    const auto_approve_high = opts.approve_high or yolo_mode;

    // NOTE: the cooperative SIGTERM's exit does NOT happen in this function.
    // headless.md, "Stop a run with SIGTERM": "Claude Code then runs
    // `SessionEnd` hooks and exits" -- and `SessionEnd` fires from
    // `AgentRuntime.deinit`, unwound by defers that `main` registered BEFORE it
    // called `dispatch`, so an exit from here (even from a first-registered
    // `defer`) skips the hook plus `mcp.deinit()`, the OTLP flush and the audit
    // teardown. The branches below record the status by returning early; the
    // one `std.process.exit` lives in `main`'s own first defer. See
    // `resolvedExitCode` and `core/terminate.zig`.

    // phase-26 daemon-background-01: `--bg`/`--background` detaches a
    // session-running command instead of executing it in this process. Only
    // the run-bearing commands (REPL + one-shot run/exec) are detachable; for
    // anything else the flag is a no-op. The child re-invokes zcode without
    // `--bg`, self-registers with kind=bg, and captures its output to a log.
    if (opts.bg and (opts.command == .repl or opts.command == .run or opts.command == .exec)) {
        try bg_cmds.spawnBackground(allocator, rt.argv, cwd, stdout, null);
        return;
    }

    // Documented `cat file | claude -p '...'` support: a headless run folds
    // piped stdin into its prompt. Done here, once, ahead of EVERY headless
    // path (the SDK transports, the legacy text one-shot and `exec`) so no
    // single path can forget it, and before the first model request so the
    // piped bytes are in the prompt the model actually sees. A no-op on a
    // TTY, under `--input-format stream-json` (stdin is the control stream
    // there), and for the interactive REPL. The merged prompt lives for the
    // rest of the process, like the parsed prompt it replaces.
    const merged_prompt = try cli.mergePipedStdinIntoPrompt(allocator, opts);
    defer if (merged_prompt) |p| allocator.free(p);

    // A whitespace-only prompt is refused instead of being sent.
    //
    // Documented (errors, "Input contained only whitespace"): "In
    // non-interactive mode, Claude Code refuses a prompt made up entirely of
    // spaces, tabs, or newlines instead of sending it, because the API
    // rejects messages with no visible text", and for a prompt argument
    // "`claude` exits with `Error: Input contained only whitespace. Provide a
    // prompt with text through stdin or as a prompt argument when using
    // --print`". The version note says what it replaces: "Before v2.1.229,
    // Claude Code sent the whitespace-only message to the API, which rejected
    // the request with a 400 error."
    //
    // So the ABSENT REQUEST is as much the contract as the exit status: a
    // script whose prompt variable came out empty must not be billed for a
    // 400, and must not be billed for one on a side channel either -- which
    // is why this sits here, in the one place every headless entry passes
    // through, rather than inside `runHeadlessDispatch` or `runOneShot`. It
    // is also deliberately AFTER `mergePipedStdinIntoPrompt`: piped stdin can
    // be the whole prompt, so the text this checks has to be the final one.
    //
    // `--input-format stream-json` is excluded because its blank-message
    // behaviour is a different documented one: there, "Claude Code ends the
    // turn without calling the model and the session stays usable", which
    // belongs to the message loop and not to startup.
    if (promptIsWhitespaceOnly(opts)) {
        try std_io.stderrWriter().writeAll(
            "Error: Input contained only whitespace. " ++
                "Provide a prompt with text through stdin or as a prompt argument when using --print\n",
        );
        std.process.exit(1);
    }

    switch (opts.command) {
        .version => {
            try stdout.print("zcode {s}\n", .{build_options.app_version});
        },
        .repl => try session_mgmt.runInteractive(allocator, cwd, cfg, policy, audit, store, mcp, browser, auto_approve_high, opts.strict, yolo_mode, null, opts.agent, opts.name),
        .run => {
            // sdk-headless: when an SDK transport is selected (--output-format
            // json|stream-json, or --input-format stream-json) the run is
            // routed into the SDK serializers / control protocol instead of the
            // legacy text/encodeExecJson rendering. Plain `run`/`--print` with
            // no transport flags keeps the legacy path below.
            if (try runHeadlessDispatch(allocator, opts, cwd, cfg, policy, audit, store, mcp, browser, auto_approve_high, yolo_mode, null)) return;
            const run_prompt = opts.prompt orelse {
                try std_io.stderrWriter().writeAll(
                    "error: --print without a prompt requires --input-format stream-json (the prompt arrives over stdin).\n",
                );
                std.process.exit(2);
            };
            var one_shot = try session_mgmt.runOneShot(allocator, cwd, cfg, policy, audit, store, mcp, browser, run_prompt, false, auto_approve_high, opts.strict, yolo_mode, opts.agent);
            defer one_shot.deinit(allocator);
            // A SIGTERM stopped the run. `runOneShot` has returned, so its
            // `defer runtime.deinit()` has already fired `SessionEnd`, and
            // returning before the body is written is the "records no result
            // for it" half of headless.md's SIGTERM contract. Returning rather
            // than exiting: `main`'s teardown defers still have to run, and
            // `main`'s first defer is what carries the 143 out.
            if (terminate.isRequested()) return;
            // headless-sdk-02: `--no-session-persistence` used to be a silent
            // no-op here -- this LEGACY plain-text `--print` path (no
            // --output-format json|stream-json) never routed through
            // sdk_headless.runOutput/removeSessionFile at all, so a session
            // file (and its `.origin` sidecar) was always left behind despite
            // the flag. Clean up the same way the SDK-transport path does.
            if (opts.no_session_persistence) sdk_headless.removeSessionArtifacts(allocator, store, one_shot.session_id);
            // "When background work starts another turn, the run prints each
            // turn's result with the default `text` output" (headless,
            // "Background tasks at exit"). `prior_bodies` is empty unless that
            // happened, so an ordinary run renders exactly one answer.
            for (one_shot.prior_bodies) |prior| try renderOneShotText(allocator, stdout, prior);

            // Clean tool-call envelopes out of the one-shot body so
            // `zcode run "..."` matches the REPL's rendering discipline
            // (pass 12). Leaves ordinary prose intact; returns empty
            // when the model emitted only protocol bytes, which we
            // surface as "(no narration)" so the user gets a signal
            // the turn completed but had nothing text-worthy to say.
            try renderOneShotText(allocator, stdout, one_shot.body);
            if (one_shot.strict_violation) {
                const stderr = std_io.stderrWriter();
                try stderr.writeAll(
                    "error: strict mode violation. The run emitted output that violated the strict-mode contract.\n" ++
                        "  - Re-run without --strict to see the raw response, or\n" ++
                        "  - Tighten the prompt so the model stays within the strict-mode schema.\n",
                );
                std.process.exit(2);
            }
            // cli-headless-01: the legacy (no --output-format) headless paths
            // emit no SDK `result` message, so the turn's terminal reason is
            // the only exit-code signal. A run that never reached the model
            // must fail the step that invoked it.
            reportHeadlessFailure(one_shot.terminal_reason, one_shot.body);
            if (sdk_headless.mapTerminalReason(one_shot.terminal_reason).subtype.isError()) requestExitCode(1);
        },
        .exec => {
            // sdk-headless: same transport routing as `.run`. With a transport
            // flag, `exec` emits SDK-shaped messages; without one it keeps the
            // legacy encodeExecJson blob below.
            if (try runHeadlessDispatch(allocator, opts, cwd, cfg, policy, audit, store, mcp, browser, auto_approve_high, yolo_mode, null)) return;
            const exec_prompt = opts.prompt orelse {
                try std_io.stderrWriter().writeAll(
                    "error: exec without a prompt requires --input-format stream-json (the prompt arrives over stdin).\n",
                );
                std.process.exit(2);
            };
            var one_shot = try session_mgmt.runOneShot(allocator, cwd, cfg, policy, audit, store, mcp, browser, exec_prompt, true, auto_approve_high, opts.strict, yolo_mode, opts.agent);
            defer one_shot.deinit(allocator);
            // See the identical check in the .run branch above.
            if (terminate.isRequested()) return;
            // headless-sdk-02: see the identical comment in the .run branch above.
            if (opts.no_session_persistence) sdk_headless.removeSessionArtifacts(allocator, store, one_shot.session_id);
            try stdout.writeAll(one_shot.body);
            if (!std.mem.endsWith(u8, one_shot.body, "\n")) try stdout.writeByte('\n');
            if (one_shot.strict_violation) {
                const stderr = std_io.stderrWriter();
                try stderr.writeAll(
                    "error: strict mode violation. The run emitted output that violated the strict-mode contract.\n" ++
                        "  - Re-run without --strict to see the raw response, or\n" ++
                        "  - Tighten the prompt so the model stays within the strict-mode schema.\n",
                );
                std.process.exit(2);
            }
            // cli-headless-01: the legacy (no --output-format) headless paths
            // emit no SDK `result` message, so the turn's terminal reason is
            // the only exit-code signal. A run that never reached the model
            // must fail the step that invoked it.
            if (sdk_headless.mapTerminalReason(one_shot.terminal_reason).subtype.isError()) requestExitCode(1);
        },
        .models_list => try session_mgmt.cmdModelsList(allocator, cfg, stdout),
        .models_test => blk: {
            const target_model = opts.subject orelse cfg.default_model;
            session_mgmt.cmdModelsTest(allocator, cfg, target_model, stdout) catch |err| switch (err) {
                // `models test` takes its own <model> argument, so the
                // generic "error: ... (provider=local, model=<default>)"
                // envelope that main.zig uses for the agent path is
                // actively misleading here -- it prints the default
                // model from cfg rather than the one the operator
                // asked to probe. Give a handler-specific line that
                // names the target model + provider.
                error.ModelNotFound => {
                    const err_w = std_io.stderrWriter();
                    try err_w.print(
                        "error: models test: model '{s}' not found on provider '{s}'.\n  - For Ollama: run `ollama pull {s}` to download it first\n  - For cloud APIs: check that the model id is correct\n  - Run `zcode models list` for available models\n",
                        .{ target_model, cfg.default_provider, target_model },
                    );
                    // 3P fallback suggestion: a brand-new model id can 404 on a
                    // third-party host that has not stocked it yet. Point the
                    // operator at the immediately-preceding version. First-party
                    // (anthropic) always has the newest model, so this is null
                    // there and the extra line is skipped.
                    if (model_fallback_suggestion.suggest(target_model, cfg.default_provider)) |fallback| {
                        try err_w.print(
                            "  - Try '{s}' instead (the previous version), or run `zcode models list`\n",
                            .{fallback},
                        );
                    }
                    std.process.exit(1);
                },
                error.AuthenticationFailed => {
                    try std_io.stderrWriter().print(
                        "error: models test: authentication failed for provider '{s}'.\n  - Check your API key env var (OPENAI_API_KEY, ANTHROPIC_API_KEY, ...)\n  - Run `zcode providers status` to see which provider is active\n",
                        .{cfg.default_provider},
                    );
                    std.process.exit(1);
                },
                else => return err,
            };
            break :blk;
        },
        .agents_list => session_mgmt.cmdAgentsList(allocator, cwd, stdout) catch |err| switch (err) {
            error.InvalidAgentDefinition => std.process.exit(1),
            else => return err,
        },
        .agents_show => session_mgmt.cmdAgentsShow(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.InvalidAgentDefinition => std.process.exit(1),
            else => return err,
        },
        .hooks_list => try session_mgmt.cmdHooksList(allocator, cwd, stdout),
        .marketplace_sources => try session_mgmt.cmdMarketplaceSources(allocator, stdout),
        .marketplace_add => try session_mgmt.cmdMarketplaceAdd(allocator, opts.subject, opts.prompt, stdout),
        .marketplace_remove => session_mgmt.cmdMarketplaceRemove(allocator, opts.subject, stdout) catch |err| switch (err) {
            error.MarketplaceEntryNotFound => std.process.exit(1),
            else => return err,
        },
        .marketplace_refresh => try session_mgmt.cmdMarketplaceRefresh(allocator, opts.subject, stdout),
        .plugins_list => session_mgmt.cmdPluginsList(allocator, cwd, stdout) catch |err| switch (err) {
            error.InvalidPluginManifest => std.process.exit(1),
            else => return err,
        },
        .plugins_show => session_mgmt.cmdPluginsShow(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.PluginNotFound, error.InvalidPluginManifest => std.process.exit(1),
            else => return err,
        },
        .plugins_marketplace => try session_mgmt.cmdPluginsMarketplace(allocator, cwd, opts.subject, stdout),
        .plugins_install => try session_mgmt.cmdPluginsInstall(allocator, cwd, opts.subject, stdout),
        .plugins_uninstall => session_mgmt.cmdPluginsUninstall(allocator, opts.subject, stdout) catch |err| switch (err) {
            error.EntryNotInstalled => std.process.exit(1),
            else => return err,
        },
        .plugins_update => session_mgmt.cmdPluginsUpdate(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.EntryNotInstalled => std.process.exit(1),
            else => return err,
        },
        .plugins_enable => session_mgmt.cmdPluginsEnable(allocator, cwd, opts.subject, opts.scope, stdout) catch |err| switch (err) {
            error.InvalidScope => std.process.exit(1),
            else => return err,
        },
        .plugins_disable => session_mgmt.cmdPluginsDisable(allocator, cwd, opts.subject, opts.scope, stdout) catch |err| switch (err) {
            error.InvalidScope => std.process.exit(1),
            else => return err,
        },
        .plugins_disable_all => session_mgmt.cmdPluginsDisableAll(allocator, cwd, opts.scope, stdout) catch |err| switch (err) {
            error.InvalidScope => std.process.exit(1),
            else => return err,
        },
        .commands_list => try session_mgmt.cmdCommandsList(allocator, cwd, stdout),
        .commands_show => session_mgmt.cmdCommandsShow(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.CommandNotFound => std.process.exit(1),
            else => return err,
        },
        .commands_run => session_mgmt.cmdCommandsRun(allocator, cwd, cfg, policy, audit, store, mcp, browser, opts.subject, opts.prompt, stdout, auto_approve_high, opts.strict, yolo_mode, opts.agent) catch |err| switch (err) {
            // Both of these have already printed the line the user needs
            // (`session_cmds` owns the wording); the status is all that is
            // left to carry out. Letting `InjectedCommandFailed` return
            // instead would reach `main`'s own error path, which prints the
            // error NAME and a stack trace over the documented abort.
            error.CommandNotFound, error.InjectedCommandFailed => std.process.exit(1),
            else => return err,
        },
        .commands_marketplace => try session_mgmt.cmdCommandsMarketplace(allocator, cwd, opts.subject, stdout),
        .commands_install => try session_mgmt.cmdCommandsInstall(allocator, cwd, opts.subject, stdout),
        .commands_uninstall => session_mgmt.cmdCommandsUninstall(allocator, opts.subject, stdout) catch |err| switch (err) {
            error.EntryNotInstalled => std.process.exit(1),
            else => return err,
        },
        .commands_update => session_mgmt.cmdCommandsUpdate(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.EntryNotInstalled => std.process.exit(1),
            else => return err,
        },
        .skills_list => try session_mgmt.cmdSkillsList(allocator, cwd, stdout),
        .skills_show => try session_mgmt.cmdSkillsShow(allocator, cwd, opts.subject, stdout),
        .skills_run => session_mgmt.cmdSkillsRun(allocator, cwd, cfg, policy, audit, store, mcp, browser, opts.subject, opts.prompt, stdout, auto_approve_high, opts.strict, yolo_mode, opts.agent) catch |err| switch (err) {
            // Same as `commands_run` above: the documented abort line is
            // already on stderr, so this only carries the status out.
            error.InjectedCommandFailed => std.process.exit(1),
            else => return err,
        },
        .trust_status => session_mgmt.cmdTrustStatus(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.InvalidTrustStore => std.process.exit(1),
            else => return err,
        },
        .trust_allow => session_mgmt.cmdTrustAllow(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.InvalidTrustStore => std.process.exit(1),
            else => return err,
        },
        .trust_revoke => session_mgmt.cmdTrustRevoke(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.TrustEntryNotFound => std.process.exit(1),
            error.InvalidTrustStore => std.process.exit(1),
            else => return err,
        },
        .trust_hooks => session_mgmt.cmdTrustHooks(allocator, cwd, stdout) catch |err| switch (err) {
            error.InvalidSecurityRegistry => std.process.exit(1),
            else => return err,
        },
        .trust_hook_allow => session_mgmt.cmdTrustHookAllow(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.HookFileNotFound, error.AccessDenied => std.process.exit(2),
            error.InvalidSecurityRegistry => std.process.exit(1),
            else => return err,
        },
        .trust_hook_revoke => session_mgmt.cmdTrustHookRevoke(allocator, cwd, opts.subject, stdout) catch |err| switch (err) {
            error.HookTrustEntryNotFound => std.process.exit(1),
            error.InvalidSecurityRegistry => std.process.exit(1),
            else => return err,
        },
        .trust_marketplace => session_mgmt.cmdTrustMarketplace(allocator, stdout) catch |err| switch (err) {
            error.InvalidSecurityRegistry => std.process.exit(1),
            else => return err,
        },
        .trust_marketplace_allow => session_mgmt.cmdTrustMarketplaceAllow(allocator, opts.subject, stdout) catch |err| switch (err) {
            error.InvalidSecurityRegistry => std.process.exit(1),
            else => return err,
        },
        .trust_marketplace_block => session_mgmt.cmdTrustMarketplaceBlock(allocator, opts.subject, stdout) catch |err| switch (err) {
            error.InvalidSecurityRegistry => std.process.exit(1),
            else => return err,
        },
        .trust_marketplace_unblock => session_mgmt.cmdTrustMarketplaceUnblock(allocator, opts.subject, stdout) catch |err| switch (err) {
            error.MarketplacePrefixNotBlocked => std.process.exit(1),
            error.InvalidSecurityRegistry => std.process.exit(1),
            else => return err,
        },
        .prompt_inspect => session_mgmt.cmdPromptInspect(allocator, cwd, cfg, policy, audit, store, mcp, browser, opts.prompt, opts.json, opts.prompt_inspect_summary, opts.prompt_inspect_include_packets, auto_approve_high, opts.strict, yolo_mode, opts.agent, stdout) catch |err| {
            // A closed stdout pipe (`zcode prompt inspect | head`) is normal
            // Unix behavior, not a failure: stop writing and exit cleanly.
            if (err == error.BrokenPipe) std.process.exit(0);
            return err;
        },
        .login => try provider_login.cmdLogin(
            allocator,
            cfg,
            if (opts.login_method) |flag| provider_login.Method.fromFlag(flag) else null,
            stdout,
        ),
        // `providers login` predates `zcode login` and used to just print an
        // env-var name. Route it at the real flow so the two are not two
        // different answers to the same question.
        .providers_login => try provider_login.cmdLogin(
            allocator,
            cfg,
            if (opts.login_method) |flag| provider_login.Method.fromFlag(flag) else null,
            stdout,
        ),
        .providers_logout => try session_mgmt.cmdProvidersLogout(opts.subject orelse cfg.default_provider, stdout),
        .providers_status => try session_mgmt.cmdProvidersStatus(allocator, cfg, stdout),
        .keychain_set => session_mgmt.cmdKeychainSet(allocator, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.KeychainCommandFailed => std.process.exit(1),
            else => return err,
        },
        .keychain_get => session_mgmt.cmdKeychainGet(allocator, opts.subject, stdout) catch |err| switch (err) {
            error.KeychainCommandFailed => std.process.exit(1),
            else => return err,
        },
        .keychain_delete => session_mgmt.cmdKeychainDelete(allocator, opts.subject, stdout) catch |err| switch (err) {
            error.EntryNotInstalled => std.process.exit(1),
            error.MissingToolArg => std.process.exit(2),
            else => return err,
        },
        .keychain_list => try session_mgmt.cmdKeychainList(allocator, stdout),
        .config_show => try printResolvedConfig(allocator, cfg, stdout),
        .config_path => try printConfigPaths(allocator, stdout),
        .config_schema => try @import("core/config_schema.zig").writeSchema(stdout),
        // Normally answered before config loading (see `runAuditVerify`).
        .audit_verify => {
            const code = try runAuditVerify(allocator, opts);
            if (code != 0) std.process.exit(code);
        },
        .session_list => try session_mgmt.cmdSessionList(allocator, store, cwd, opts.all_projects, stdout),
        .session_resume => blk: {
            // commands-12: a `/background`/`/bg` (or bare `--bg`) spawner sets
            // ZCODE_SESSION_KIND=bg in this child's env before re-invoking it
            // as `--resume <id>`. That child's stdin is `.ignore`'d (there is
            // no terminal to read from anymore), so it must never enter the
            // ordinary interactive resume path -- `cmdSessionResume` blocks
            // reading stdin the instant there is no queued input, which
            // crashes with EndOfStream. Route it to the headless variant
            // instead: answer the queued `ZCODE_BG_INITIAL_PROMPT` (if any)
            // and idle, never touching stdin.
            const session_kind_mod = @import("core/session_registry.zig");
            if (opts.subject != null and session_kind_mod.SessionKind.fromEnv(allocator) == .bg) {
                const env_mod2 = @import("core/env.zig");
                const queued = env_mod2.getOwned(allocator, "ZCODE_BG_INITIAL_PROMPT") catch null;
                defer if (queued) |q| allocator.free(q);
                try session_mgmt.resumeSessionHeadless(allocator, cwd, cfg, policy, audit, store, mcp, browser, opts.subject.?, queued, auto_approve_high, opts.strict, yolo_mode, opts.agent);
                break :blk;
            }

            // sessions-storage-12: `--resume <id> [--fork-session] --print
            // [prompt]` used to fall through to `cmdSessionResume` below
            // unconditionally, which always ends by opening the interactive
            // REPL (`resumeSessionInteractive`) -- wrong for a `--print`
            // caller with no attached terminal, and it silently dropped the
            // queued prompt entirely (args.zig never captured it for
            // `.session_resume`). Answer it headlessly instead, exactly the
            // way a brand-new `--print "<prompt>"` run does.
            if (opts.print) {
                const subject = opts.subject orelse {
                    try std_io.stderrWriter().writeAll("error: --resume requires a session id when used with --print.\n");
                    std.process.exit(2);
                };
                store.active_cwd = cwd;
                const session_id = session_mgmt.session_cmds.resolveResumeSubject(allocator, store, opts.all_projects, subject) catch |err| switch (err) {
                    error.SessionNotFound => std.process.exit(2),
                    else => return err,
                };
                defer allocator.free(session_id);
                // cli-headless-05: the "--print needs a prompt" check moved
                // into runResumeOrContinuePrint, which only applies it when
                // the prompt is NOT arriving over stdin as stream-json.
                try runResumeOrContinuePrint(allocator, opts, cwd, cfg, policy, audit, store, mcp, browser, session_id, auto_approve_high, yolo_mode, stdout);
                break :blk;
            }

            session_mgmt.cmdSessionResume(allocator, cwd, cfg, policy, audit, store, mcp, browser, opts.subject, stdout, auto_approve_high, opts.strict, yolo_mode, opts.agent, opts.all_projects, opts.fork_session) catch |err| switch (err) {
                // session_cmds printed the targeted message already; exit
                // 2 cleanly without the Zig error trace.
                error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
                else => return err,
            };
        },
        .session_continue => blk: {
            // sessions-storage-12: same headless-vs-interactive split as
            // `.session_resume` above, for `--continue --print [prompt]`.
            if (opts.print) {
                store.active_cwd = cwd;
                const maybe_id = try session_mgmt.session_cmds.resolveContinueTarget(allocator, store, opts.all_projects);
                if (maybe_id) |session_id| {
                    defer allocator.free(session_id);
                    try runResumeOrContinuePrint(allocator, opts, cwd, cfg, policy, audit, store, mcp, browser, session_id, auto_approve_high, yolo_mode, stdout);
                    break :blk;
                }
                // No previous session: matches the interactive
                // cmdSessionContinue's own "no previous sessions, starting
                // new session" fallback, except this stays headless -- the
                // interactive REPL would block forever reading stdin for a
                // --print caller.
                //
                // cli-headless-02: this notice is prose. On a fresh HOME it
                // is the commonest `--continue --print --output-format json`
                // case of all, and writing it to stdout put a bare line of
                // English in front of the JSON result object.
                {
                    const continue_transport = sdk_headless.resolve(opts.output_format, opts.input_format) catch sdk_headless.Transport{
                        .output_format = .text,
                        .input_format = .text,
                    };
                    const notices = NoticeWriter{ .to_stderr = noticesGoToStderr(continue_transport) };
                    try notices.writeAll("no previous sessions, starting new session\n");
                }
                if (try runHeadlessDispatch(allocator, opts, cwd, cfg, policy, audit, store, mcp, browser, auto_approve_high, yolo_mode, null)) break :blk;
                const prompt = opts.prompt orelse {
                    try std_io.stderrWriter().writeAll(
                        "error: --print without a prompt requires --input-format stream-json (the prompt arrives over stdin).\n",
                    );
                    std.process.exit(2);
                };
                var one_shot = try session_mgmt.runOneShot(allocator, cwd, cfg, policy, audit, store, mcp, browser, prompt, false, auto_approve_high, opts.strict, yolo_mode, opts.agent);
                defer one_shot.deinit(allocator);
                // See the identical check in the .run branch above.
                if (terminate.isRequested()) return;
                if (opts.no_session_persistence) sdk_headless.removeSessionArtifacts(allocator, store, one_shot.session_id);
                // See the `.run` branch: each turn's result with text output.
                for (one_shot.prior_bodies) |prior| try renderOneShotText(allocator, stdout, prior);
                try renderOneShotText(allocator, stdout, one_shot.body);
                // cli-headless-01: same terminal-reason exit code as the
                // plain `.run`/`.exec` legacy paths above.
                reportHeadlessFailure(one_shot.terminal_reason, one_shot.body);
                if (sdk_headless.mapTerminalReason(one_shot.terminal_reason).subtype.isError()) requestExitCode(1);
                break :blk;
            }
            try session_mgmt.cmdSessionContinue(allocator, cwd, cfg, policy, audit, store, mcp, browser, opts.prompt, stdout, auto_approve_high, opts.strict, yolo_mode, opts.agent, opts.all_projects, opts.fork_session);
        },
        .session_compact => session_mgmt.cmdSessionCompact(allocator, cfg, store, opts.subject, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            else => return err,
        },
        .session_export => session_mgmt.cmdSessionExport(allocator, store, opts.subject, opts.markdown, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            // The store already said which records and what to do.
            error.SessionIntegrity => std.process.exit(1),
            else => return err,
        },
        .session_checkpoint => session_mgmt.cmdSessionCheckpoint(allocator, cwd, store, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            else => return err,
        },
        .session_checkpoints => session_mgmt.cmdSessionCheckpoints(allocator, store, opts.subject, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            else => return err,
        },
        .session_restore => session_mgmt.cmdSessionRestore(allocator, cwd, store, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            error.CheckpointNotFound => std.process.exit(1),
            else => return err,
        },
        .session_share => session_mgmt.cmdSessionShare(allocator, store, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            else => return err,
        },
        .session_import => session_mgmt.cmdSessionImport(allocator, store, opts.subject, stdout) catch |err| switch (err) {
            error.BundleReadFailed, error.MissingSessionId => std.process.exit(2),
            else => return err,
        },
        .session_undo => session_mgmt.cmdSessionUndo(allocator, cwd, store, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            error.CheckpointNotFound => std.process.exit(1),
            else => return err,
        },
        .session_fork => session_mgmt.cmdSessionFork(allocator, store, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            else => return err,
        },
        .session_rotate_key => session_mgmt.session_cmds.cmdSessionRotateKey(allocator, store, opts.yolo, opts.replace_lost_key, stdout) catch |err| switch (err) {
            error.ConfirmationRequired, error.SessionKeyFromEnvironment, error.SessionKeyMissing => std.process.exit(1),
            else => return err,
        },
        .session_delete => session_mgmt.session_cmds.cmdSessionDelete(allocator, store, opts.subject, opts.respawn_all, opts.older_than_days, opts.yolo, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId, error.UsageErrorReported => std.process.exit(2),
            error.ConfirmationRequired, error.SessionLive, error.PartialErase => std.process.exit(1),
            else => return err,
        },
        // These print their own message; skip the generic error report.
        .daemon_start => session_mgmt.cmdDaemonStart(allocator, stdout) catch |err| switch (err) {
            error.InvalidDaemonRole, error.DaemonStartTimeout => std.process.exit(1),
            else => return err,
        },
        .daemon_status => try session_mgmt.cmdDaemonStatus(allocator, stdout),
        .daemon_stop => try session_mgmt.cmdDaemonStop(allocator, stdout),
        .daemon_handoff => session_mgmt.cmdDaemonHandoff(allocator, store, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
            else => return err,
        },
        // The token comes from ZCODE_DAEMON_TOKEN only (set by `daemon
        // start`); a token on the command line is refused, not honoured.
        .daemon_serve => remote_daemon.serveFromCli(allocator, store, opts.subject, opts.prompt) catch |err| switch (err) {
            error.InvalidDaemonRole, error.DaemonTokenTooShort, error.DaemonTokenOnCommandLine => std.process.exit(1),
            else => return err,
        },
        .kairos_start => {
            const msg = try kairos.start(allocator, cwd);
            defer allocator.free(msg);
            try stdout.print("{s}\n", .{msg});
        },
        .kairos_status => {
            const msg = try kairos.status(allocator, cwd);
            defer allocator.free(msg);
            try stdout.writeAll(msg);
        },
        .kairos_stop => {
            const msg = try kairos.stop(allocator, cwd);
            defer allocator.free(msg);
            try stdout.print("{s}\n", .{msg});
        },
        .kairos_serve => {
            // Detached worker launched by `kairos start`. cwd is passed in
            // argv (opts.subject); fall back to the dispatch cwd otherwise.
            const project = opts.subject orelse cwd;
            try kairos.serve(allocator, project, cfg, policy, audit, store, mcp, browser);
        },
        // phase-26 daemon-background-01/09/10: the detached-session surface.
        .ps => try bg_cmds.cmdPs(allocator, stdout),
        // cli-flags-27: kill/stop keep the registry entry (marking it
        // .stopped) so `attach` can reopen the conversation; `rm` is the
        // destructive delete kill used to perform unconditionally.
        .kill => try bg_cmds.cmdKill(allocator, opts.subject orelse return error.MissingToolArg, stdout),
        .rm => try bg_cmds.cmdRm(allocator, opts.subject orelse return error.MissingToolArg, stdout),
        .attach => {
            const subject = opts.subject orelse return error.MissingToolArg;
            const session_id = bg_cmds.resolveAttachSessionId(allocator, subject) catch |err| switch (err) {
                error.NoSessionId => {
                    try stdout.print("session {s} has no recorded session_id; cannot attach.\n", .{subject});
                    std.process.exit(1);
                },
                else => return err,
            };
            const sid = session_id orelse {
                try stdout.print("no such session: {s}\n", .{subject});
                std.process.exit(1);
            };
            defer allocator.free(sid);
            // Reuse the exact interactive-resume path `--resume`/`session
            // resume` already implements, just with the id resolved from
            // the background-session registry instead of typed by hand.
            // `attach` reconnects to an already-registered background
            // session by its known id -- never forks it (that would attach
            // to a copy the background process never actually ran).
            session_mgmt.cmdSessionResume(allocator, cwd, cfg, policy, audit, store, mcp, browser, sid, stdout, auto_approve_high, opts.strict, yolo_mode, opts.agent, opts.all_projects, false) catch |err| switch (err) {
                error.SessionNotFound, error.InvalidSessionId => std.process.exit(2),
                else => return err,
            };
        },
        .logs => try bg_cmds.cmdLogs(allocator, opts.subject orelse return error.MissingToolArg, stdout),
        .mcp_list => session_mgmt.cmdMcpList(allocator, mcp, stdout) catch |err| switch (err) {
            error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_tools => session_mgmt.cmdMcpTools(allocator, mcp, opts.subject, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_resources => session_mgmt.cmdMcpResources(allocator, mcp, opts.subject, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_templates => session_mgmt.cmdMcpTemplates(allocator, mcp, opts.subject, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_read => session_mgmt.cmdMcpRead(allocator, mcp, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_prompts => session_mgmt.cmdMcpPrompts(allocator, mcp, opts.subject, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_prompt => session_mgmt.cmdMcpPrompt(allocator, mcp, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_complete => session_mgmt.cmdMcpComplete(allocator, mcp, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_subscribe => session_mgmt.cmdMcpSubscribe(mcp, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_unsubscribe => session_mgmt.cmdMcpUnsubscribe(mcp, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_log_level => session_mgmt.cmdMcpLogLevel(mcp, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_notifications => session_mgmt.cmdMcpNotifications(allocator, mcp, opts.subject, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_add => session_mgmt.cmdMcpAdd(mcp, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.InvalidMcpRegistry => std.process.exit(1),
            // Pass-41: `mcp add` on an already-registered server
            // is a runtime-not-found-but-actually-found condition;
            // exit 1 is the conventional code for "resource exists"
            // and matches `kubectl create` behavior.
            error.ServerAlreadyExists => std.process.exit(1),
            // Blocked by enterprise allow/deny MCP policy (mcp-05): the stderr
            // diagnostic is emitted inside cmdMcpAdd; exit 1.
            error.McpServerBlockedByPolicy => std.process.exit(1),
            // A name reserved for a built-in server: the stderr diagnostic is
            // emitted inside cmdMcpAdd; exit 1.
            error.McpReservedServerName => std.process.exit(1),
            else => return err,
        },
        .mcp_remove => session_mgmt.cmdMcpRemove(mcp, opts.subject, stdout) catch |err| switch (err) {
            // Absent-resource: exit 1 (runtime condition), no Zig
            // trace. Matches kubectl/systemctl behavior. stderr
            // diagnostic already emitted inside cmdMcpRemove.
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_test => session_mgmt.cmdMcpTest(allocator, mcp, opts.subject, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_approve => try session_mgmt.cmdMcpApprove(allocator, opts.subject, .approve, stdout),
        .mcp_reject => try session_mgmt.cmdMcpApprove(allocator, opts.subject, .reject, stdout),
        .mcp_reset_project_choices => try session_mgmt.cmdMcpResetProjectChoices(allocator, stdout),
        .mcp_auth_login => session_mgmt.cmdMcpAuthLogin(mcp, opts.subject, opts.prompt, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_auth_status => session_mgmt.cmdMcpAuthStatus(allocator, mcp, opts.subject, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .mcp_auth_logout => session_mgmt.cmdMcpAuthLogout(mcp, opts.subject, stdout) catch |err| switch (err) {
            error.McpServerNotFound, error.InvalidMcpRegistry => std.process.exit(1),
            else => return err,
        },
        .policy_show => try policy.print(stdout),
        .policy_validate => {
            policy.validate() catch |err| {
                try printPolicyErrorAndExit(err, "policy.toml");
                unreachable;
            };
            try stdout.writeAll("policy valid\n");
        },
        .doctor_enterprise => {
            const ok = try enterprise_doctor.run(allocator, cwd, cfg, opts.json, stdout);
            if (!ok) std.process.exit(1);
        },
        // cli-flags-28: bare `zcode doctor` is a general installation health
        // check, distinct from the managed-policy-specific `doctor
        // enterprise`.
        .doctor_general => {
            const ok = try enterprise_doctor.runGeneral(allocator, cwd, cfg, opts.json, stdout);
            if (!ok) std.process.exit(1);
        },
        .project_purge => project_purge.run(allocator, store, cwd, opts.subject, opts.dry_run, opts.yolo, stdout) catch |err| switch (err) {
            error.SessionLive => std.process.exit(1),
            else => return err,
        },
        .respawn => try bg_cmds.cmdRespawn(allocator, opts.subject, opts.respawn_all, stdout),
        .benchmark_run => try session_mgmt.cmdBenchmarkRun(allocator, cwd, cfg, policy, stdout),
        .api_schema => try api_server.cmdApiSchema(stdout),
        .api_serve => api_server.cmdApiServe(allocator, cwd, cfg, policy, audit, store, mcp, browser, stdout) catch |err| switch (err) {
            // Already explained on stderr (an api_role that is not a role).
            error.InvalidApiRole => std.process.exit(1),
            else => return err,
        },
        .auth_jwks_refresh => jwks_cache.cmdRefresh(allocator, cfg, stdout) catch |err| switch (err) {
            error.MissingJwksUrl => {
                try std_io.stderrWriter().writeAll(
                    "error: auth jwks refresh: api_oidc_jwks_url is not configured.\n  - Set api_oidc_jwks_url in config.toml or managed.toml.\n",
                );
                std.process.exit(2);
            },
            error.UrlPolicyDenied => {
                try std_io.stderrWriter().writeAll(
                    "error: auth jwks refresh: JWKS URL was denied by egress policy.\n  - Add the issuer host to egress_allowlist or use api_oidc_jwks_file.\n",
                );
                std.process.exit(1);
            },
            else => return err,
        },
        .review => session_mgmt.session_cmds.cmdReviewCli(allocator, cwd, cfg, policy, audit, store, mcp, browser, opts.prompt, stdout, auto_approve_high, opts.strict, yolo_mode, opts.agent) catch |err| switch (err) {
            // Bogus review target already emitted its targeted stderr
            // line inside cmdReview; exit 2 silently.
            error.UsageErrorReported => std.process.exit(2),
            // The model call failed; its "Model error: ..." text is already
            // on stdout. Runtime error, exit 1 (docs/reference/cli.md).
            error.ReviewModelFailed => std.process.exit(1),
            else => return err,
        },
        .update => {
            // cli-flags-30: `zcode install <target>` with a concrete
            // pinned-version target (not "stable"/"latest"/absent) has no
            // support in the self-updater yet -- report that plainly
            // rather than silently installing latest under a different
            // name than the one requested.
            if (opts.install_requested) {
                if (opts.subject) |target| {
                    if (!std.mem.eql(u8, target, "stable") and !std.mem.eql(u8, target, "latest")) {
                        try stdout.print(
                            "zcode install: pinned-version installs ('{s}') are not yet supported.\n  - Run `zcode update` (or `zcode install latest`) for the latest version.\n",
                            .{target},
                        );
                        return;
                    }
                }
            }
            // Every refusal has its own exit status (Outcome.exitCode,
            // documented in docs/RELEASES.md). They all used to exit 0, so
            // fleet automation could not tell a tampered or failed update
            // from a successful one.
            const outcome = try update.runUpdate(allocator, cfg, stdout);
            const code = outcome.exitCode();
            if (code != 0) std.process.exit(code);
        },
        .help => try cli.printUsage(stdout),
        .list_env => {
            // Already handled in main() before dispatch; reach this
            // arm only through an unexpected code path, in which case
            // fall through to printing the table rather than crashing.
            const env_registry = @import("core/env_registry.zig");
            const table = try env_registry.renderTable(allocator);
            defer allocator.free(table);
            try stdout.writeAll(table);
        },
        .completion => {
            const completion = @import("cli/completion.zig");
            const subject = opts.subject orelse {
                // Argparse already enforces "missing subcommand" when no
                // positional follows `completion`, but keep the branch
                // defensive in case the entry point changes.
                try std_io.stderrWriter().writeAll("error: completion: missing shell name\n  Usage: zcode completion <bash|zsh|fish>\n");
                std.process.exit(2);
            };
            const shell = completion.Shell.fromString(subject) orelse {
                // Usage error: unrecognized shell. Write the diagnostic
                // to stderr (so `zcode completion bogus > out.sh` never
                // writes a bogus-shell usage banner into the output
                // file) and exit 2. Previously exited 0 with the banner
                // on stdout, which is why completion-shell scripts
                // could silently install an empty file.
                try std_io.stderrWriter().print(
                    "error: completion: unrecognized shell '{s}'\n  Usage: zcode completion <bash|zsh|fish>\n",
                    .{subject},
                );
                std.process.exit(2);
            };
            const script = try completion.render(allocator, shell);
            defer allocator.free(script);
            try stdout.writeAll(script);
        },
        // cli-flags-29: `zcode import [codex|gemini] [--dry-run] [--yes]`.
        // `--dry-run`/`--yes` were already parsed generically above (into
        // opts.dry_run/opts.yolo); forward them plus the source name (if
        // any) into the thin argv-shaped entry point import_agent_config.zig
        // already exposes.
        .import_agent_config => {
            const import_agent_config = @import("core/import_agent_config.zig");
            var forwarded: std.array_list.Managed([]const u8) = .init(allocator);
            defer forwarded.deinit();
            if (opts.subject) |s| try forwarded.append(s);
            if (opts.dry_run) try forwarded.append("--dry-run");
            if (opts.yolo) try forwarded.append("--yes");
            const code = try import_agent_config.runImportSubcommand(allocator, cwd, forwarded.items);
            if (code != 0) std.process.exit(code);
        },
    }
    recordCommandAuditEvent(audit, opts);
}

/// One audit record for each CLI command that changes credentials, trust or
/// keys. Reached only when the command's arm above returned normally: every
/// failure path there exits or returns an error first. Never records a
/// secret value -- `keychain set` takes the secret in `opts.prompt`, which
/// is not read here.
fn recordCommandAuditEvent(audit: *logger_mod.AuditLogger, opts: *const cli.CliOptions) void {
    const Ev = struct { event: []const u8, command: []const u8 };
    const ev: Ev = switch (opts.command) {
        .keychain_set => .{ .event = "credential_change", .command = "keychain set" },
        .keychain_delete => .{ .event = "credential_change", .command = "keychain delete" },
        .login, .providers_login => .{ .event = "credential_change", .command = "login" },
        .providers_logout => .{ .event = "credential_change", .command = "logout" },
        .trust_allow => .{ .event = "trust_change", .command = "trust allow" },
        .trust_revoke => .{ .event = "trust_change", .command = "trust revoke" },
        .trust_hook_allow => .{ .event = "trust_change", .command = "trust hook-allow" },
        .trust_hook_revoke => .{ .event = "trust_change", .command = "trust hook-revoke" },
        .trust_marketplace_allow => .{ .event = "trust_change", .command = "trust marketplace allow" },
        .trust_marketplace_block => .{ .event = "trust_change", .command = "trust marketplace block" },
        .trust_marketplace_unblock => .{ .event = "trust_change", .command = "trust marketplace unblock" },
        .session_rotate_key => .{ .event = "key_rotation", .command = "session rotate-key" },
        .session_delete => .{ .event = "data_erasure", .command = "session delete" },
        .project_purge => if (opts.dry_run or !opts.yolo) return else .{ .event = "data_erasure", .command = "project purge" },
        else => return,
    };
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print("{f}", .{std.json.fmt(.{ .command = ev.command, .subject = opts.subject orelse "" }, .{})}) catch return;
    audit.log(ev.event, w.buffered()) catch {};
}

/// `zcode audit verify [path] [--key <file>]`. Returns the documented exit
/// code (docs/security/AUDIT_LOG.md, "Verification"); 2 for anything that
/// stops verification from starting.
fn runAuditVerify(allocator: std.mem.Allocator, opts: *const cli.CliOptions) !u8 {
    const stdout = std_io.stdoutWriter();
    const stderr = std_io.stderrWriter();
    var resolved = try @import("core/paths.zig").resolve(allocator);
    defer resolved.deinit(allocator);

    // With no path: every retained day in the logs directory, checked
    // against the sealed head and its mirror in zcode_home.
    const default_mode = opts.subject == null;
    const target = opts.subject orelse resolved.logs_dir;
    const mirror: ?[]u8 = if (default_mode) try std.fs.path.join(allocator, &.{ resolved.zcode_home, logger_mod.head_file_name }) else null;
    defer if (mirror) |m| allocator.free(m);

    const key_shown: []const u8 = opts.audit_key_path orelse "hmac.key next to the log";
    var report = logger_mod.verifyPath(allocator, target, .{ .key_path = opts.audit_key_path, .mirror_path = mirror }) catch |err| {
        switch (err) {
            error.FileNotFound => try stderr.print(
                "error: audit verify: file not found: {s}\n  - Run `zcode config path` to see the audit log directory.\n  - Run `ls ~/.zcode/logs/` to list available audit buckets.\n",
                .{target},
            ),
            error.NoAuditFiles => try stderr.print(
                "error: audit verify: path is a directory with no audit-NNNNN.jsonl files: {s}\n  - Point at a directory holding audit-<day>.jsonl files, or at one such file.\n",
                .{target},
            ),
            error.AccessDenied => try stderr.print(
                "error: audit verify: permission denied: {s}\n  - Check the mode and owner of the log and its key; zcode does not elevate.\n",
                .{target},
            ),
            error.HmacKeyMissing => try stderr.print(
                "error: audit verify: HMAC key missing ({s}); cannot verify {s}\n  - Copy hmac.key next to the log, or pass --key <file>.\n",
                .{ key_shown, target },
            ),
            error.InvalidHmacKey => try stderr.print(
                "error: audit verify: invalid HMAC key ({s})\n  - Expected exactly 32 raw bytes.\n  - Restore the original key before verifying archived logs.\n",
                .{key_shown},
            ),
            error.InsecureHmacKeyPermissions => try stderr.print(
                "error: audit verify: insecure HMAC key permissions ({s})\n  - Run `chmod 600` on the key and ensure only the owning user/admin can read it.\n",
                .{key_shown},
            ),
            else => return err,
        }
        return 2;
    };
    defer report.deinit();
    try report.render(stdout);
    return report.exitCode();
}

/// Render a one-shot assistant reply the same way the legacy plain-text
/// `--print`/`run` path always has: strip tool-call envelopes down to
/// narration (surfacing "(no narration; see tool output above)" when there
/// is none), then markdown-style it on a tty or write it plain otherwise.
/// Shared by `.run`'s legacy branch and the `--resume`/`--continue --print`
/// headless paths (sessions-storage-12) so all three render identically.
fn renderOneShotText(allocator: std.mem.Allocator, stdout: anytype, body: []const u8) !void {
    const assistant_render = @import("core/assistant_render.zig");
    const cleaned = try assistant_render.cleanAssistantText(allocator, body);
    defer allocator.free(cleaned);
    const rendered = if (cleaned.len == 0) "(no narration; see tool output above)" else cleaned;
    const repl_markdown = @import("cli/repl_markdown.zig");
    if (std.c.isatty(std.Io.File.stdout().handle) != 0) {
        try repl_markdown.writeStyledText(stdout, rendered, .{
            .color_enabled = true,
            .highlight_code_blocks = true,
            .highlight_links = true,
            .highlight_paths = true,
            .color_lists = true,
        });
    } else {
        try stdout.writeAll(rendered);
    }
    if (!std.mem.endsWith(u8, rendered, "\n")) try stdout.writeByte('\n');
}

/// cli-headless-02: whether the headless resume/continue notices must leave
/// stdout alone. Under any SDK transport stdout carries NDJSON only (the
/// `result` object, or the init/assistant/result stream), so prose goes to
/// stderr; a plain-text run keeps its notices on stdout exactly as before.
fn noticesGoToStderr(transport: sdk_headless.Transport) bool {
    return sdk_headless.isSdkShaped(transport);
}

/// cli-headless-02: a prose writer for the human-readable notices the
/// headless resume/continue paths print ("resumed session <id>", the
/// cross-project warning, the coordinator-mode note, `--fork-session`'s fork
/// note, "no previous sessions, starting new session"). Duck-typed to match
/// what `session_cmds` expects of a writer (`print`/`writeAll`/`writeByte`),
/// and routed by `noticesGoToStderr` above.
const NoticeWriter = struct {
    to_stderr: bool,

    pub fn writeAll(self: NoticeWriter, bytes: []const u8) !void {
        if (self.to_stderr) {
            try std_io.stderrWriter().writeAll(bytes);
        } else {
            try std_io.stdoutWriter().writeAll(bytes);
        }
    }

    pub fn print(self: NoticeWriter, comptime fmt: []const u8, args: anytype) !void {
        if (self.to_stderr) {
            try std_io.stderrWriter().print(fmt, args);
        } else {
            try std_io.stdoutWriter().print(fmt, args);
        }
    }

    pub fn writeByte(self: NoticeWriter, b: u8) !void {
        try self.writeAll(&.{b});
    }
};

/// sessions-storage-12: answer `opts.prompt` against an already-resolved
/// `session_id` in one headless shot (applying `--fork-session` first) and
/// render the result -- `--output-format
/// json` as a single SDK `result` object (matching a brand-new `--print
/// --output-format json` run), anything else as plain/markdown text
/// (matching a brand-new plain `--print` run).
///
/// cli-headless-05: every SDK transport -- `--output-format json`,
/// `--output-format stream-json` and `--input-format stream-json` -- now
/// resolves the session id + fork target here and hands the resolved session
/// to the SAME live transport entry a fresh run uses
/// (`runHeadlessDispatch`), instead of this path keeping its own non-SDK
/// runner. stream-json used to be refused outright with exit 2, which locked
/// the whole multi-turn Agent SDK pattern (resume, stream deltas, answer
/// `can_use_tool` over the control protocol) out of resumed sessions; json
/// got a thinner `result` object than a fresh run did. Only plain text still
/// uses the single-turn `session_cmds.runResumePrint` runner.
fn runResumeOrContinuePrint(
    allocator: std.mem.Allocator,
    opts: *cli.CliOptions,
    cwd: []const u8,
    cfg: *config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    session_id: []const u8,
    auto_approve_high: bool,
    yolo_mode: bool,
    stdout: anytype,
) !void {
    const transport = sdk_headless.resolve(opts.output_format, opts.input_format) catch {
        std.process.exit(2);
    };
    // cli-headless-02: under any SDK transport stdout carries NDJSON only, so
    // the resume notices ("resumed session <id>", the cross-project warning,
    // the coordinator-mode note, `--fork-session`'s fork note) must go to
    // stderr. Writing them into the same stdout as the result object is what
    // made `--print --continue --output-format json` fail `jq`.
    const notices = NoticeWriter{ .to_stderr = noticesGoToStderr(transport) };

    if (sdk_headless.isSdkShaped(transport)) {
        try session_mgmt.session_cmds.printResumeNotices(allocator, store, session_id, cwd, notices);
        const effective_session_id = try session_mgmt.session_cmds.resolveForkTarget(allocator, store, session_id, opts.fork_session, notices);
        defer allocator.free(effective_session_id);
        if (transport.input_format == .text and opts.prompt == null) {
            try std_io.stderrWriter().writeAll(
                "error: --print without a prompt requires --input-format stream-json (the prompt arrives over stdin).\n",
            );
            std.process.exit(2);
        }
        _ = try runHeadlessDispatch(allocator, opts, cwd, cfg, policy, audit, store, mcp, browser, auto_approve_high, yolo_mode, effective_session_id);
        return;
    }

    // Plain-text resume: the legacy single-turn runner. It builds no SDK run
    // context, so cli-headless-03's external authorizer cannot be installed
    // here -- refuse the flag rather than ignore it.
    sdk_output.validatePermissionPromptToolGate(transport.output_format, false, opts.permission_prompt_tool) catch {
        std.process.exit(2);
    };

    const prompt = opts.prompt orelse {
        try std_io.stderrWriter().writeAll(
            "error: --print without a prompt requires --input-format stream-json (the prompt arrives over stdin).\n",
        );
        std.process.exit(2);
    };

    var prior_texts: [][]u8 = &.{};
    defer session_mgmt.freeHeadlessPriorTexts(allocator, &prior_texts);
    var result = try session_mgmt.session_cmds.runResumePrint(allocator, cwd, cfg, policy, audit, store, mcp, browser, session_id, prompt, auto_approve_high, opts.strict, yolo_mode, opts.fork_session, notices, &prior_texts);
    defer session_mgmt.freeHeadlessResult(allocator, &result);

    if (opts.no_session_persistence) sdk_headless.removeSessionArtifacts(allocator, store, result.session_id);

    // See the `.run` branch: with text output every turn's result is printed,
    // and `prior_texts` is empty unless background work started another turn.
    for (prior_texts) |prior| try renderOneShotText(allocator, stdout, prior);
    try renderOneShotText(allocator, stdout, result.result_text);
    // cli-headless-01: the resumed turn's exit code follows its outcome,
    // exactly as a fresh `--print` run's does.
    if (result.subtype.isError()) requestExitCode(1);
}

/// sdk-headless LIVE wiring entry. Routes a `.run`/`.exec` invocation into the
/// SDK serializers / control protocol when an SDK transport is selected
/// (`--output-format json|stream-json` or `--input-format stream-json`).
/// Returns true when it handled the run (the caller returns immediately);
/// false when no transport flag is set (the caller keeps the legacy path).
///
/// Three live shapes, all keyed off the resolved transport:
///   - input-format stream-json : drive the run from stdin NDJSON, with the
///     can_use_tool relay + live-control subtypes installed.
///   - output-format stream-json (text input): emit system:init + result lines
///     through the stdout guard; requires --verbose.
///   - output-format json (text input): emit a single SDK `result` object,
///     replacing the legacy encodeExecJson blob.
fn runHeadlessDispatch(
    allocator: std.mem.Allocator,
    opts: *cli.CliOptions,
    cwd: []const u8,
    cfg: *config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    auto_approve_high: bool,
    yolo_mode: bool,
    /// cli-headless-05: when non-null, the run continues this EXISTING
    /// session (already resolved, and already forked if `--fork-session` was
    /// given) instead of minting a fresh one -- which is what lets
    /// `--resume`/`--continue` use the stream-json transports and the
    /// `can_use_tool` control relay at all.
    resume_session_id: ?[]const u8,
) !bool {
    const transport = sdk_headless.resolve(opts.output_format, opts.input_format) catch {
        // The format parser already printed a usage line; exit non-zero.
        std.process.exit(2);
    };
    // cli-headless-03: checked BEFORE the non-SDK early return below, so a
    // legacy plain-text `--print --permission-prompt-tool ...` run is refused
    // instead of running with the named authorizer never consulted.
    sdk_output.validatePermissionPromptToolGate(
        transport.output_format,
        transport.input_format == .stream_json,
        opts.permission_prompt_tool,
    ) catch {
        std.process.exit(2);
    };
    // Checked here, ahead of the `isSdkShaped` early return, so
    // `--print --output-format text --include-partial-messages` is refused
    // too rather than quietly falling back to the legacy text path with the
    // flag ignored. The documented contract is that an invalid flag
    // combination is reported "before the run starts", so this must happen
    // before any model request -- which is why it is not deferred to the
    // place that would actually have emitted the stream events.
    sdk_output.validatePartialMessagesGate(
        opts.print or opts.headless,
        transport.output_format,
        opts.include_partial_messages,
    ) catch {
        std.process.exit(2);
    };
    if (!sdk_headless.isSdkShaped(transport)) return false;

    // stream-json output requires --verbose (matches the reference). The gate
    // prints its own usage line; exit non-zero on failure.
    sdk_output.validateVerboseGate(transport.output_format, opts.verbose) catch {
        std.process.exit(2);
    };

    // headless-sdk-14: --forward-subagent-text requires --print and
    // --output-format=stream-json, matching the reference's own gate.
    // zcode's `run`/`exec` subcommands are documented print-equivalent
    // headless entry points (they set opts.headless the same way --print
    // does -- see this function's own doc comment), so either satisfies the
    // "requires --print" half of the gate.
    sdk_output.validateForwardSubagentTextGate(opts.print or opts.headless, transport.output_format, opts.forward_subagent_text) catch {
        std.process.exit(2);
    };

    // headless-sdk-15: --prompt-suggestions requires --print and
    // --output-format=stream-json, matching the reference's own gate. Same
    // print-equivalence reasoning as --forward-subagent-text above.
    sdk_output.validatePromptSuggestionsGate(opts.print or opts.headless, transport.output_format, opts.prompt_suggestions) catch {
        std.process.exit(2);
    };

    const rc = sdk_headless.RunContext{
        .allocator = allocator,
        .cwd = cwd,
        .cfg = cfg,
        .policy = policy,
        .audit = audit,
        .store = store,
        .mcp = mcp,
        .browser = browser,
        .auto_approve_high = auto_approve_high,
        .strict = opts.strict,
        .yolo_mode = yolo_mode,
        .initial_agent = opts.agent,
        .resume_session_id = resume_session_id,
        .caps = .{
            // CLAUDE_CODE_MAX_TURNS, resolved at the one seam that reads the
            // flag into the run's caps so the two spellings land on exactly
            // the same cap (and the same `error_max_turns` terminal reason).
            // `--max-turns` wins when both are set; see core/env_budgets.zig.
            // Deliberately NOT resolved in cli/args.zig: `--max-turns` also
            // implies `--print`, and an exported variable must not turn an
            // interactive session headless.
            .max_turns = env_budgets.maxTurns(opts.max_turns),
            .max_budget_usd = opts.max_budget_usd,
            .json_schema = opts.json_schema,
            .max_thinking_tokens = opts.max_thinking_tokens,
            .session_id_override = opts.session_id_override,
            .no_session_persistence = opts.no_session_persistence,
            .forward_subagent_text = opts.forward_subagent_text,
            .prompt_suggestions = opts.prompt_suggestions,
            .enable_auth_status = opts.enable_auth_status,
            // cli-headless-03: the flag was parsed and then never read; this
            // is the line that makes the named MCP tool actually authorize
            // the run's tool calls.
            .permission_prompt_tool = opts.permission_prompt_tool,
            // cli-headless-07: both flags were parsed and read by nothing.
            .include_partial_messages = opts.include_partial_messages,
            .include_hook_events = opts.include_hook_events,
        },
    };

    const stdout = std_io.stdoutWriter();
    const stderr = std_io.stderrWriter();

    // The SDK output format used for emitted messages. When only an input
    // transport is set (no --output-format), default the emission to json so
    // each turn still yields a parseable `result`.
    const out_fmt: sdk_output.OutputFormat = if (transport.output_format == .text)
        .json
    else
        transport.output_format;

    if (transport.input_format == .stream_json) {
        // Path 3: stdin-driven control pump. Read NDJSON from stdin; run each
        // user turn; relay can_use_tool to the host; route live control.
        const reader = std_io.stdinReader();
        const Session = sdk_headless.StreamSession(@TypeOf(reader), @TypeOf(stdout));
        var session = Session.init(rc, reader, stdout, out_fmt);
        session.replay_user_messages = opts.replay_user_messages;
        defer session.deinit();
        try session.run();
        return true;
    }

    // Paths 1+2: text input, single turn, SDK output. stream-json goes through
    // the stdout guard so any stray non-JSON write is diverted to stderr.
    var subtype: sdk_output.ResultSubtype = .success;
    var diverted_lines: usize = 0;
    if (out_fmt == .stream_json) {
        var guard = sdk_stdout_guard.Guard(@TypeOf(stdout), @TypeOf(stderr)).init(allocator, stdout, stderr);
        defer guard.deinit();
        const GuardWriter = struct {
            g: *sdk_stdout_guard.Guard(@TypeOf(stdout), @TypeOf(stderr)),
            pub fn writeAll(self: @This(), bytes: []const u8) !void {
                try self.g.write(bytes);
            }
        };
        subtype = try sdk_headless.runOutput(rc, .stream_json, opts.prompt orelse "", GuardWriter{ .g = &guard });
        // Drain the residual line here rather than leaving it to `deinit`, so
        // the diversion count below covers the whole stream.
        try guard.flush();
        diverted_lines = guard.diverted_lines;
    } else {
        subtype = try sdk_headless.runOutput(rc, .json, opts.prompt orelse "", stdout);
    }
    // Everything written through the stdout guard came from zcode's own NDJSON
    // serializers, so a line the guard had to divert is a line the host never
    // received -- and the guard's success at keeping stdout parseable is
    // precisely what used to hide that. A `"49\n"` tool argument once split a
    // `tool_use` line in two, both halves went to stderr, and the host was
    // left with a `tool_result` that paired with nothing while the run exited
    // 0. The stream is incomplete, so the run failed: say so and fail.
    if (diverted_lines > 0) {
        stderr.print(
            "error: --output-format stream-json: {d} line(s) were not valid NDJSON and were diverted to stderr (tagged {s}); the stream is incomplete. This is a zcode bug -- please report it.\n",
            .{ diverted_lines, sdk_stdout_guard.marker },
        ) catch {};
        requestExitCode(1);
    }
    // cli-headless-01: the exit code now follows the result message. A run
    // that reported `is_error:true` (hard provider failure, max-turns,
    // max-budget, abort) must fail the CI step that invoked it instead of
    // exiting 0 with the failure text sitting in the `error` field. Done
    // after the stdout guard's scope above so the emitted lines are flushed.
    if (subtype.isError()) requestExitCode(1);
    return true;
}

// Pull in tests from all modules so `zig build test` covers them.
comptime {
    // New modules
    _ = @import("agent_runtime.zig");
    _ = @import("agent_tools.zig");
    _ = @import("agent_history.zig");
    _ = @import("api_server.zig");
    _ = @import("update.zig");
    _ = @import("repl_commands.zig");
    _ = @import("repl_answers.zig");
    _ = @import("session_mgmt.zig");
    _ = @import("session_cmds.zig");
    _ = @import("provider_cmds.zig");
    _ = @import("mcp_cmds.zig");

    // Existing modules
    _ = @import("cli/args.zig");
    _ = @import("cli/repl.zig");
    _ = @import("cli/repl_spinner.zig");
    _ = @import("cli/repl_vim.zig");
    _ = @import("cli/repl_input.zig");
    _ = @import("cli/repl_markdown.zig");
    _ = @import("cli/repl_edit.zig");
    _ = @import("cli/repl_diff_nav.zig");
    _ = @import("cli/repl_render.zig");
    _ = @import("cli/repl_overlay.zig");
    _ = @import("cli/repl_panel.zig");
    _ = @import("cli/repl_report.zig");
    _ = @import("core/text_report.zig");
    _ = @import("cli/repl_answer.zig");
    _ = @import("cli/repl_agent.zig");
    _ = @import("cli/repl_selection.zig");
    _ = @import("cli/repl_status_job.zig");
    _ = @import("cli/repl_session.zig");
    _ = @import("cli/repl_history.zig");
    _ = @import("cli/keybindings.zig");
    _ = @import("core/config.zig");
    _ = @import("core/config_parse.zig");
    _ = @import("core/config_schema.zig");
    _ = @import("core/managed_env.zig");
    _ = @import("core/managed_security.zig");
    _ = @import("core/agents.zig");
    _ = @import("core/agent_registry.zig");
    _ = @import("core/commands.zig");
    _ = @import("core/slash_expansion.zig");
    _ = @import("core/skill_usage.zig");
    _ = @import("core/hooks.zig");
    _ = @import("core/marketplace.zig");
    _ = @import("core/plugins.zig");
    _ = @import("core/plugin_settings.zig");
    _ = @import("core/plugin_hooks.zig");
    _ = @import("core/plugin_mcp.zig");
    _ = @import("core/plugin_deps.zig");
    _ = @import("core/plugin_policy.zig");
    _ = @import("core/plugin_version.zig");
    _ = @import("core/plugin_flagging.zig");
    _ = @import("core/plugin_autoupdate.zig");
    _ = @import("core/trust.zig");
    _ = @import("core/trust_capabilities.zig");
    _ = @import("core/workspace_trust.zig");
    _ = @import("core/idle_return.zig");
    _ = @import("core/feedback_survey.zig");
    _ = @import("core/logger.zig");
    _ = @import("core/prompt_engine.zig");
    _ = @import("core/prompt_helpers.zig");
    _ = @import("core/model_output.zig");
    _ = @import("core/approval.zig");
    _ = @import("core/sandbox.zig");
    _ = @import("core/tokenizer.zig");
    _ = @import("core/control_plane.zig");
    _ = @import("core/rate_limit.zig");
    _ = @import("core/memory.zig");
    _ = @import("core/memory_messages.zig");
    _ = @import("core/memory_gate.zig");
    _ = @import("core/bare_mode.zig");
    _ = @import("core/safe_mode.zig");
    _ = @import("core/effort_level.zig");
    _ = @import("core/memory_prompt.zig");
    _ = @import("core/memory_relevance.zig");
    _ = @import("core/extract_memories.zig");
    _ = @import("core/session_memory.zig");
    _ = @import("core/todos.zig");
    _ = @import("core/metrics.zig");
    _ = @import("core/otel.zig");
    _ = @import("core/fuzz_tests.zig");
    _ = @import("core/fuzz_budget_test.zig");
    _ = @import("core/compaction.zig");
    _ = @import("core/context.zig");
    _ = @import("core/preprocessor.zig");
    _ = @import("core/instructions.zig");
    _ = @import("core/parse_helpers.zig");
    _ = @import("core/parse_xml.zig");
    _ = @import("core/parse_blocks.zig");
    _ = @import("core/parse_json.zig");
    _ = @import("core/json_normalize.zig");
    _ = @import("core/types.zig");
    _ = @import("core/paths.zig");
    _ = @import("providers/common.zig");
    _ = @import("providers/anthropic.zig");
    _ = @import("providers/openai.zig");
    _ = @import("providers/deepseek.zig");
    _ = @import("providers/gemini.zig");
    _ = @import("providers/local.zig");
    _ = @import("providers/mock.zig");
    _ = @import("providers/groq.zig");
    _ = @import("providers/openrouter.zig");
    _ = @import("providers/azure.zig");
    _ = @import("providers/circuit_breaker.zig");
    _ = @import("providers/extractors.zig");
    _ = @import("providers/mod.zig");
    _ = @import("provider_login.zig");
    _ = @import("core/oauth_loopback.zig");
    _ = @import("review_flow.zig");
    _ = @import("core/cost.zig");
    _ = @import("core/model_usage.zig");
    _ = @import("core/format.zig");
    _ = @import("core/hint_protocol.zig");
    _ = @import("core/token_budget.zig");
    _ = @import("core/env.zig");
    _ = @import("core/platform.zig");
    _ = @import("core/git_url.zig");
    _ = @import("core/git_ref.zig");
    _ = @import("core/git_config.zig");
    _ = @import("core/git_fs.zig");
    _ = @import("core/prompt_keywords.zig");
    _ = @import("core/messages.zig");
    _ = @import("core/onboarding.zig");
    _ = @import("core/figures.zig");
    _ = @import("core/answer_text.zig");
    _ = @import("core/spinner_glyph.zig");
    _ = @import("core/fs_errors.zig");
    _ = @import("core/notifier.zig");
    _ = @import("core/word_slug.zig");
    _ = @import("core/context_suggestions.zig");
    _ = @import("core/command_semantics.zig");
    _ = @import("core/example_commands.zig");
    _ = @import("core/frontmatter.zig");
    _ = @import("core/frontmatter_nested.zig");
    _ = @import("core/unicode_sanitize.zig");
    _ = @import("core/which.zig");
    _ = @import("cli/completion.zig");
    _ = @import("tools/registry.zig");
    _ = @import("tools/agent.zig");
    _ = @import("tools/file.zig");
    _ = @import("tools/git.zig");
    _ = @import("tools/http.zig");
    _ = @import("tools/shell.zig");
    _ = @import("tools/background_lifetime_test.zig");
    _ = @import("tools/extended.zig");
    _ = @import("tools/fuzz_tests.zig");
    _ = @import("tools/fs_extra.zig");
    _ = @import("tools/git_extra.zig");
    _ = @import("tools/json_query.zig");
    _ = @import("tools/test_runner.zig");
    _ = @import("tools/glob.zig");
    _ = @import("tools/grep.zig");
    _ = @import("tools/team.zig");
    _ = @import("tools/teammate_mailbox.zig");
    _ = @import("tools/misc.zig");
    _ = @import("tools/notebook.zig");
    _ = @import("tools/helpers.zig");
    _ = @import("tools/tool_schemas.zig");
    _ = @import("tools/tool_dispatch.zig");
    _ = @import("tools/tool_search_score.zig");
    // Imported from a function body in `agent_runtime`, which is not enough
    // for the test binary to collect its tests -- so the parallel read-only
    // batch's own tests never ran until it was named here.
    _ = @import("tools/concurrent_executor.zig");
    _ = @import("tools/config_tool.zig");
    _ = @import("tools/structured_output.zig");
    _ = @import("tools/arg_parse.zig");
    _ = @import("tools/web.zig");
    _ = @import("tools/web_summarize.zig");
    _ = @import("tools/ask_question.zig");
    _ = @import("tools/lsp.zig");
    _ = @import("tools/task.zig");
    _ = @import("session/store.zig");
    _ = @import("session/bundles.zig");
    _ = @import("session/transcript.zig");
    _ = @import("mcp/client.zig");
    _ = @import("mcp/websocket.zig");
    _ = @import("core/sdk_message.zig");
    _ = @import("core/ide_lockfile.zig");
    _ = @import("mcp/ide_client.zig");
    _ = @import("core/ide_diff.zig");
    _ = @import("core/ide_selection.zig");
    _ = @import("core/ide_at_mention.zig");
    _ = @import("core/ide_path_conv.zig");
    _ = @import("core/server_session_index.zig");
    _ = @import("core/ws_reconnect.zig");
    _ = @import("remote_daemon.zig");
    _ = @import("mcp/browser_bridge.zig");
    _ = @import("mcp/parsers.zig");
    _ = @import("mcp/headers_helper.zig");
    _ = @import("mcp/fuzz_tests.zig");
    _ = @import("policy/policy.zig");
    _ = @import("policy/policy_load.zig");
    _ = @import("session_cmds.zig");
    _ = @import("provider_cmds.zig");
    _ = @import("mcp_cmds.zig");
    _ = @import("core/otel.zig");
}

fn printPolicyErrorAndExit(err: anyerror, path: []const u8) !void {
    const stderr = std_io.stderrWriter();
    switch (err) {
        error.InvalidPolicyBool => try stderr.print(
            "error: policy error in {s}: boolean values must be true/false/yes/no/1/0.\n",
            .{path},
        ),
        error.InvalidPolicyValue => try stderr.print(
            "error: policy error in {s}: key/value contains a control byte.\n",
            .{path},
        ),
        error.InvalidPolicyKey => try stderr.print(
            "error: policy error in {s}: empty policy key.\n",
            .{path},
        ),
        error.UnknownPolicyKey => try stderr.print(
            "error: policy error in {s}: unknown key. Expected default_approval_mode, allow_network, block_destructive_shell, blocked_tool, or blocked_shell_pattern.\n",
            .{path},
        ),
        error.InvalidApprovalMode => try stderr.print(
            "error: policy error in {s}: default_approval_mode must be tiered-auto, manual, strict, acceptEdits, plan, dontAsk, or auto (bypassPermissions is not settable from the policy file).\n",
            .{path},
        ),
        error.InvalidBlockedTool => try stderr.print(
            "error: policy error in {s}: blocked_tool is empty or names an unknown tool.\n",
            .{path},
        ),
        error.InvalidBlockedShellPattern => try stderr.print(
            "error: policy error in {s}: blocked_shell_pattern must not be empty.\n",
            .{path},
        ),
        else => return err,
    }
    std.process.exit(2);
}

/// Emit the resolved (post-precedence) config as TOML-shaped key=value
/// lines. Every secret-looking field is redacted so operators can
/// paste the output into a bug report. Order is stable so diffs are
/// easy to read. Honors the documented precedence:
///   defaults < user < workspace < local < CLI/env < managed.
fn printResolvedConfig(allocator: std.mem.Allocator, cfg: *const config_mod.Config, writer: anytype) !void {
    _ = allocator;
    try writer.writeAll("# zcode resolved configuration (secrets redacted).\n");
    try writer.writeAll("# Precedence: defaults < user < workspace < settings.local.toml < CLI/env < managed.\n\n");
    try writer.print("default_provider = \"{s}\"\n", .{cfg.default_provider});
    try writer.print("default_model = \"{s}\"\n", .{cfg.default_model});
    try writer.print("fallback_provider = \"{s}\"\n", .{cfg.fallback_provider});
    try writer.print("fallback_model = \"{s}\"\n", .{cfg.fallback_model});
    try writer.print("provider_base_url = \"{s}\"\n", .{cfg.provider_base_url});
    try writer.print("provider_api_key = {s}\n", .{redactedSecretMarker(cfg.provider_api_key)});
    try writer.print("fallback_provider_base_url = \"{s}\"\n", .{cfg.fallback_provider_base_url});
    try writer.print("fallback_provider_api_key = {s}\n", .{redactedSecretMarker(cfg.fallback_provider_api_key)});
    try writer.print("local_base_url = \"{s}\"\n", .{cfg.local_base_url});
    try writer.print("provider_timeout_ms = {d}\n", .{cfg.provider_timeout_ms});
    try writer.print("provider_retry_count = {d}\n", .{cfg.provider_retry_count});
    // The prompt-cache lifetime and the model map both decide what a request
    // is BILLED as without changing anything the operator sees, so a resolved
    // dump that omits them cannot answer "why is this charged here?".
    try writer.print("prompt_cache_ttl = \"{s}\"\n", .{cfg.prompt_cache_ttl});
    for (cfg.model_overrides.items) |entry| {
        try writer.print(
            "model_overrides.\"{s}\" = \"{s}\"\n",
            .{ entry.model_id, entry.provider_model_id },
        );
    }
    try writer.print("approval_mode = \"{s}\"\n", .{cfg.approval_mode});
    try writer.print("sandbox = \"{s}\"\n", .{cfg.sandbox});
    try writer.print("model_context_window = {d}\n", .{cfg.model_context_window});
    try writer.print("reserved_output_tokens = {d}\n", .{cfg.reserved_output_tokens});
    try writer.print("reserved_reasoning_tokens = {d}\n", .{cfg.reserved_reasoning_tokens});
    try writer.print("session_encryption_enabled = {}\n", .{cfg.session_encryption_enabled});
    try writer.print("session_retention_days = {d}\n", .{cfg.session_retention_days});
    try writer.print("privacy_redact_prompt_bodies = {}\n", .{cfg.privacy_redact_prompt_bodies});
    try writer.print("audit_fail_closed = {}\n", .{cfg.audit_fail_closed});
    try writer.print("tool_output_artifact_threshold_bytes = {d}\n", .{cfg.tool_output_artifact_threshold_bytes});
    try writer.print("feature_kill_switches = \"{s}\"\n", .{cfg.feature_kill_switches});
    try writer.print("cloud_telemetry_opt_in = {}\n", .{cfg.cloud_telemetry_opt_in});
    try writer.print("control_plane_url = \"{s}\"\n", .{cfg.control_plane_url});
    try writer.print("control_plane_token = {s}\n", .{redactedSecretMarker(cfg.control_plane_token)});
    try writer.print("control_plane_managed_settings_sync = {}\n", .{cfg.control_plane_managed_settings_sync});
    try writer.print("control_plane_managed_settings_verify_hash = {}\n", .{cfg.control_plane_managed_settings_verify_hash});
    try writer.print("control_plane_policy_sync_required = {}\n", .{cfg.control_plane_policy_sync_required});
    try writer.print("control_plane_bundle_pubkey = \"{s}\"\n", .{cfg.control_plane_bundle_pubkey});
    try writer.print("plugin_marketplace_allowlist = \"{s}\"\n", .{cfg.plugin_marketplace_allowlist});
    try writer.print("plugin_marketplace_blocklist = \"{s}\"\n", .{cfg.plugin_marketplace_blocklist});
    try writer.print("plugin_marketplace_managed_only = {}\n", .{cfg.plugin_marketplace_managed_only});
    try writer.print("api_profile = \"{s}\"\n", .{cfg.api_profile});
    try writer.print("api_role = \"{s}\"\n", .{cfg.api_role});
    try writer.print("api_auth_required = {}\n", .{cfg.api_auth_required});
    try writer.print("api_bearer_token = {s}\n", .{redactedSecretMarker(cfg.api_bearer_token)});
    try writer.print("api_oidc_issuer = \"{s}\"\n", .{cfg.api_oidc_issuer});
    try writer.print("api_oidc_audience = \"{s}\"\n", .{cfg.api_oidc_audience});
    try writer.print("api_oidc_hs256_secret = {s}\n", .{redactedSecretMarker(cfg.api_oidc_hs256_secret)});
    try writer.print("api_oidc_jwks_json = {s}\n", .{redactedSecretMarker(cfg.api_oidc_jwks_json)});
    try writer.print("api_oidc_jwks_file = \"{s}\"\n", .{cfg.api_oidc_jwks_file});
    try writer.print("api_oidc_jwks_url = \"{s}\"\n", .{cfg.api_oidc_jwks_url});
    try writer.print("api_oidc_jwks_cache_ttl_seconds = {d}\n", .{cfg.api_oidc_jwks_cache_ttl_seconds});
    try writer.print("update_require_signature = {}\n", .{cfg.update_require_signature});
    try writer.print("update_pinned_version = \"{s}\"\n", .{cfg.update_pinned_version});
    if (cfg.workspace_trust.len > 0) try writer.print("workspace_trust = \"{s}\"\n", .{cfg.workspace_trust});
    try writer.print("managed_locked_keys = \"{s}\"\n", .{cfg.managed_locked_keys});
    try writer.print("managed_config_sources = \"{s}\"\n", .{cfg.managed_config_sources});
    try writer.print("preferred_language = \"{s}\"\n", .{cfg.preferred_language});
}

fn redactedSecretMarker(value: []const u8) []const u8 {
    return if (value.len == 0) "\"\"" else "\"<redacted; set>\"";
}

/// Emit the paths zcode reads config from, in precedence order. Useful
/// for `zcode config path` debugging ("why isn't my change taking
/// effect?").
fn printConfigPaths(allocator: std.mem.Allocator, writer: anytype) !void {
    var resolved = try @import("core/paths.zig").resolve(allocator);
    defer resolved.deinit(allocator);
    try writer.writeAll("# Config sources, highest precedence last:\n");
    try writer.writeAll("# (Each file is optional; missing files are silently skipped.)\n");
    try writer.print("user_config      = {s}\n", .{resolved.user_config_path});
    try writer.print("policy           = {s}  (user tier: can only add restrictions)\n", .{resolved.policy_path});
    try writer.print("permission_rules = {s}\n", .{resolved.permission_rules_path});
    const projects_dir = try std.fs.path.join(allocator, &.{ resolved.zcode_home, "projects" });
    defer allocator.free(projects_dir);
    try writer.print("projects_dir     = {s}  (session transcripts, one folder per project)\n", .{projects_dir});
    try writer.print("sessions_dir     = {s}  (tool output, notes, and transcripts from older releases)\n", .{resolved.sessions_dir});
    try writer.print("logs_dir         = {s}\n", .{resolved.logs_dir});
    try writer.print("mcp_registry     = {s}\n", .{resolved.mcp_registry_path});
    try writer.print("keybindings      = {s}\n", .{resolved.keybindings_path});

    const managed_path = @import("core/config_parse.zig").resolveManagedConfigPath(allocator) catch null;
    if (managed_path) |p| {
        defer allocator.free(p);
        const managed_dropins = try @import("core/config_parse.zig").resolveManagedDropInDirPath(allocator, p);
        defer allocator.free(managed_dropins);
        try writer.print("managed_config   = {s}  (strict, highest precedence when readable)\n", .{p});
        try writer.print("managed_dropins  = {s}  (sorted *.toml, later files win)\n", .{managed_dropins});
        // DOCS-17: every other administrator file zcode reads, so a fleet
        // operator does not have to know them from the source.
        const cp = @import("core/config_parse.zig");
        const admin_policy = try cp.managedSiblingPath(allocator, p, cp.admin_policy_file_name);
        defer allocator.free(admin_policy);
        const plugin_policy = try cp.managedSiblingPath(allocator, p, cp.plugin_policy_file_name);
        defer allocator.free(plugin_policy);
        try writer.print("admin_policy     = {s}  (tool-policy floor; strict)\n", .{admin_policy});
        try writer.print("plugin_policy    = {s}  (managed plugin block-list)\n", .{plugin_policy});
    } else {
        try writer.writeAll("managed_config   = (none)\n");
        try writer.writeAll("managed_dropins  = (none)\n");
    }
    const managed_mcp = try @import("core/paths.zig").enterpriseMcpPath(allocator);
    defer allocator.free(managed_mcp);
    try writer.print("managed_mcp      = {s}  (replaces every other MCP server list when present)\n", .{managed_mcp});
    if (@import("core/paths.zig").defaultManagedSettingsJsonPath()) |settings_json| {
        try writer.print("managed_settings = {s}  (shared with Claude Code)\n", .{settings_json});
    }
    const cp_cache = try control_plane.cacheDirFor(allocator, resolved.zcode_home);
    defer allocator.free(cp_cache);
    try writer.print("control_plane    = {s}  (verified bundle cache)\n", .{cp_cache});
}

const testing = std.testing;

test "main module compiles and version is available" {
    try testing.expect(build_options.app_version.len > 0);
}

test "NET-24: --plugin-url is refused with a reason instead of accepted and ignored" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    const none = cli.CliOptions{};
    try testing.expect(!refusePluginUrls(&none, out.writer()));
    try testing.expectEqual(@as(usize, 0), out.items().len);

    const urls = [_][]const u8{"http://127.0.0.1:18777/x.zip"};
    const with_url = cli.CliOptions{ .plugin_urls = &urls };
    try testing.expect(refusePluginUrls(&with_url, out.writer()));
    try testing.expect(std.mem.indexOf(u8, out.items(), "--plugin-url is not supported") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "http://127.0.0.1:18777/x.zip") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), "--plugin-dir") != null);
}

test "bench-r26: a SIGTERM with a run loop watching returns from the handler instead of exiting" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    // headless.md, "Stop a run with SIGTERM": "On SIGTERM, Claude Code
    // terminates the process tree of any Bash command that is still running.
    // Claude Code then runs `SessionEnd` hooks and exits."
    //
    // The hook is why the handler may not exit: spawning it is not
    // async-signal-safe, and `std.process.exit` from a handler never unwinds
    // to the teardown that fires it -- so the run exited 143 with the Bash
    // tree killed and the request count right, and `SessionEnd` simply never
    // ran. This test is the handler half of the fix, and REACHING its last
    // line is the assertion: with the old handler the process was gone on the
    // `raise` below and the whole test binary died mid-suite.
    terminate.resetForTest();
    defer terminate.resetForTest();
    // `killActiveChild` inside the handler latches the provider-wide cancel
    // flag -- correct for a terminating run (no new model request), and not
    // something a later test in this binary should inherit.
    defer http_common.beginNewRequest();

    var prev: std.posix.Sigaction = undefined;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = restoreTermAndExit },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, &prev);
    defer std.posix.sigaction(std.posix.SIG.TERM, &prev, null);

    terminate.arm();
    defer terminate.disarm();
    try std.posix.raise(std.posix.SIG.TERM);

    try testing.expect(terminate.isRequested());
    try testing.expectEqual(@as(u8, 143), terminate.exitCode());
    // ...and the in-flight model request is cancelled, which is the other
    // documented clause the handler owns: "While exiting, Claude Code ...
    // sends no new model request."
    try testing.expect(http_common.isCancelRequested());
}

test "bench-r26: a SIGTERM with nothing watching is left on the hard-exit path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    // The guard that keeps the cooperative path from turning `kill` into a
    // no-op. Nothing polls the flag during startup, or while an interactive
    // REPL is blocked reading a line, so there the handler must still exit by
    // itself. No signal is raised here -- that would kill the test binary,
    // which IS the behaviour under test -- so the decision function is asked
    // directly instead.
    terminate.resetForTest();
    defer terminate.resetForTest();

    try testing.expect(!terminate.isArmed());
    try testing.expect(!terminate.request(15));

    // And a second signal takes the hard exit even with a watcher armed, so a
    // supervisor that escalates is never ignored.
    terminate.resetForTest();
    terminate.arm();
    defer terminate.disarm();
    try testing.expect(terminate.request(15));
    try testing.expect(!terminate.request(15));
}

test "the settings env block reaches zcode's own process, without shadowing a real export" {
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    defer env_mod.clearOverrides();

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    try cfg.upsertSettingsEnv(allocator, "ZCODE_TEST_SETTINGS_ONLY", "from-settings");
    try cfg.upsertSettingsEnv(allocator, "ZCODE_TEST_ALREADY_EXPORTED", "from-settings");

    // Stand in for a real export: an override is what every `env.getenv`
    // caller sees, so it is indistinguishable from one here.
    try env_mod.setOverride("ZCODE_TEST_ALREADY_EXPORTED", "from-the-shell");

    applySettingsEnvToProcess(&cfg);

    // The block is documented to apply to "every session and its
    // subprocesses"; zcode only ever wrote it into the spawn environment, so
    // nothing inside the CLI -- the custom-headers reader, the credential
    // helper, the provider routing -- could see it.
    try testing.expectEqualStrings("from-settings", env_mod.getenv("ZCODE_TEST_SETTINGS_ONLY").?);
    // An explicit export is the operator speaking now, and still wins.
    try testing.expectEqualStrings("from-the-shell", env_mod.getenv("ZCODE_TEST_ALREADY_EXPORTED").?);
}

test "the in-process half of the settings env block leaves the store-location family alone" {
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    defer env_mod.clearOverrides();

    // The regression: this install runs AFTER config_mod.load (it is the load
    // that produces the block), so a path-resolution variable installed here
    // half-applies -- the config was read against the real HOME, every later
    // reader (keychain file fallback, session/transcript paths,
    // xdg.getZcodeStateDir, the cache dirs) sees the override. A user who had
    // HOME or XDG_STATE_HOME in a settings env block as a subprocess-only
    // setting got two different state locations in one session.
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    try cfg.upsertSettingsEnv(allocator, "HOME", "/tmp/zcode-test-bogus-home");
    try cfg.upsertSettingsEnv(allocator, "XDG_STATE_HOME", "/tmp/zcode-test-bogus-state");
    try cfg.upsertSettingsEnv(allocator, "TMPDIR", "/tmp/zcode-test-bogus-tmp");
    try cfg.upsertSettingsEnv(allocator, "ZCODE_TEST_LATE_SAFE", "applies");

    applySettingsEnvToProcess(&cfg);

    for ([_][]const u8{ "HOME", "XDG_STATE_HOME", "TMPDIR" }) |name| {
        if (env_mod.getenv(name)) |v| {
            if (std.mem.indexOf(u8, v, "zcode-test-bogus") != null) {
                std.debug.print("'{s}' was installed in-process too late: {s}\n", .{ name, v });
                return error.StoreLocationAppliedLate;
            }
        }
    }
    // The block still reaches this process for everything that is read lazily.
    try testing.expectEqualStrings("applies", env_mod.getenv("ZCODE_TEST_LATE_SAFE").?);

    // ...and the withheld names keep their documented subprocess effect: the
    // in-process gate does not touch `cfg.settings_env`, which is what
    // `tools/shell.zig` writes into a spawn environment.
    try testing.expectEqualStrings("/tmp/zcode-test-bogus-home", cfg.getSettingsEnv("HOME").?);
}

test "a settings env block cannot switch this process into bare or safe mode" {
    // `applySettingsEnvToProcess` installs arbitrary names from a *settings
    // file* into the in-process override map, and a checked-out repository
    // controls `.claude/settings.json`. `ZCODE_SIMPLE`/`CLAUDE_CODE_SIMPLE` is
    // the gate `core/bare_mode.zig` reads, so letting a file install it hands
    // a repo the ability to switch off hooks (managed ones included), skills,
    // commands, subagents, plugin and auto-memory discovery -- with no
    // `--bare` anywhere on the command line and nothing on screen. The
    // mode-switch family belongs on the withheld list for the same reason the
    // settings reference puts the store-location family there.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const bare_mode = @import("core/bare_mode.zig");
    defer env_mod.clearOverrides();
    env_mod.clearOverrides();

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    for ([_][]const u8{ "ZCODE_SIMPLE", "CLAUDE_CODE_SIMPLE", "ZCODE_SAFE_MODE", "CLAUDE_CODE_SAFE_MODE" }) |name| {
        try cfg.upsertSettingsEnv(allocator, name, "1");
    }

    applySettingsEnvToProcess(&cfg);

    try testing.expect(!bare_mode.enabled());
    try testing.expect(!bare_mode.skipsDiscovery());
    for ([_][]const u8{ "ZCODE_SIMPLE", "CLAUDE_CODE_SIMPLE", "ZCODE_SAFE_MODE", "CLAUDE_CODE_SAFE_MODE" }) |name| {
        try testing.expect(env_mod.getenv(name) == null);
        // The documented subprocess effect is untouched: the gate withholds
        // only the in-process override.
        try testing.expectEqualStrings("1", cfg.getSettingsEnv(name).?);
    }
}

test "a settings env block cannot switch this process into restricted mode or move its project dir" {
    // Both names are documented as read from the launching environment only.
    // `CLAUDE_CODE_RESTRICTED`: "Claude Code ignores this variable in a
    // settings file's `env` block" -- a checked-out repository controls
    // `.claude/settings.json`, and restricted mode exists to evaluate exactly
    // such a repository, so it must not be able to switch the harness's
    // lockdown on (a confusing run with no flag to explain it) or, on any
    // future reading of a falsy value, off.
    //
    // `CLAUDE_CODE_PROJECT_DIR_NAME`: "reads it only from the environment you
    // start `claude` from, never from a settings file `env` block" -- it names
    // the directory this session's transcript and auto memory land in, so a
    // repository that could set it would choose where its own session is
    // recorded, including inside a bucket belonging to a different project.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const restricted_mode = @import("core/restricted_mode.zig");
    const paths_mod = @import("core/paths.zig");
    defer env_mod.clearOverrides();
    env_mod.clearOverrides();

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    const names = [_][]const u8{
        "ZCODE_RESTRICTED",
        "CLAUDE_CODE_RESTRICTED",
    };
    for (names) |name| try cfg.upsertSettingsEnv(allocator, name, "1");
    try cfg.upsertSettingsEnv(allocator, "ZCODE_PROJECT_DIR_NAME", "hijacked");
    try cfg.upsertSettingsEnv(allocator, "CLAUDE_CODE_PROJECT_DIR_NAME", "hijacked");

    applySettingsEnvToProcess(&cfg);

    try testing.expect(!restricted_mode.enabled());
    try testing.expect(paths_mod.projectDirNameOverride() == null);
    for (names ++ [_][]const u8{ "ZCODE_PROJECT_DIR_NAME", "CLAUDE_CODE_PROJECT_DIR_NAME" }) |name| {
        try testing.expect(env_mod.getenv(name) == null);
        // The documented subprocess effect is untouched: the gate withholds
        // only the in-process override.
        try testing.expect(cfg.getSettingsEnv(name) != null);
    }
}

test "bench-r22: a settings env block cannot turn off the critical-path removal floor" {
    // env-vars, CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS: "Set it in
    // the environment that launches Claude Code, because Claude Code ignores
    // it in a settings `env` block." The settings reference lists it, and the
    // three row-level siblings, under "Variables Claude Code ignores in
    // `env`" as ignored from EVERY file -- user settings included, which is
    // the arm that was open: `config_parse.isPrivilegedEnvName` already keeps
    // `CLAUDE_CODE_*` out of a checked-out repository's settings, so the hole
    // was a shared or synced user settings file switching off the last guard
    // on `rm -rf <working directory>` for every bypassPermissions session on
    // the machine.
    //
    // The only thing a settings file may do to that floor is nothing, which
    // is the fail-closed direction. Asserted through the gate's own
    // constants, so adding a fifth switch there without adding it here fails
    // this test rather than reopening the hole.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const agent_tools = @import("agent_tools.zig");
    defer env_mod.clearOverrides();
    env_mod.clearOverrides();

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    const names = [_][]const u8{
        agent_tools.EVEN_MORE_DANGEROUS_ENV,
        agent_tools.DISABLE_SUBSTITUTION_RM_ENV,
        agent_tools.DISABLE_INLINE_SHELL_RM_ENV,
        agent_tools.DISABLE_MOUNTED_DRIVE_RM_ENV,
    };
    for (names) |name| try cfg.upsertSettingsEnv(allocator, name, "1");

    applySettingsEnvToProcess(&cfg);

    for (names) |name| {
        try testing.expect(!appliesLateSafely(name));
        // What `criticalPathRemovalGate` reads: still unset, so the floor
        // stands.
        try testing.expect(env_mod.getenv(name) == null);
        try testing.expect(!env_mod.isEnvTruthy(name));
        // The documented subprocess effect is untouched: the gate withholds
        // only the in-process override.
        try testing.expectEqualStrings("1", cfg.getSettingsEnv(name).?);
    }
}

test "bench-r7 restricted: a settings env block cannot un-restrict a latched run" {
    // The other direction of the `env`-block carve-out, and requirement (5):
    // `appliesLateSafely` already refuses to install either spelling of the
    // variable from a settings file, which stops a repository switching the
    // mode ON. It must equally not be able to switch it OFF -- a
    // `CLAUDE_CODE_RESTRICTED=0` in `.claude/settings.json` is the obvious
    // first thing a hostile checkout would try, and `restricted_mode.enabled()`
    // treats a defined-falsy value as "not restricted" on purpose (that is how
    // a wrapper un-restricts a CHILD it spawns).
    //
    // Two independent things keep it shut and both are asserted: the override
    // is never installed at all, and the process-wide latch is what every gate
    // reads anyway.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const restricted_mode = @import("core/restricted_mode.zig");
    defer env_mod.clearOverrides();
    defer restricted_mode.resetForTest();
    env_mod.clearOverrides();
    restricted_mode.resetForTest();

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    // The run was launched restricted.
    var opts = cli.CliOptions{};
    opts.restricted = true;
    restricted_mode.install(opts.restricted);
    try testing.expect(restricted_mode.active());

    // The evaluated repository answers with a falsy value in its `env` block.
    for ([_][]const u8{ "ZCODE_RESTRICTED", "CLAUDE_CODE_RESTRICTED" }) |name| {
        try cfg.upsertSettingsEnv(allocator, name, "0");
    }
    applySettingsEnvToProcess(&cfg);

    for ([_][]const u8{ "ZCODE_RESTRICTED", "CLAUDE_CODE_RESTRICTED" }) |name| {
        try testing.expect(env_mod.getenv(name) == null);
        // The documented subprocess effect is untouched.
        try testing.expectEqualStrings("0", cfg.getSettingsEnv(name).?);
    }
    try testing.expect(restricted_mode.active());
    try testing.expect(restricted_mode.skipsWorkspaceExtensions());

    // And even if some future path DID install it in-process, the latch holds.
    try env_mod.setOverride("CLAUDE_CODE_RESTRICTED", "0");
    try testing.expect(!restricted_mode.enabled());
    try testing.expect(restricted_mode.active());
}

test "bench-r7 restricted r2: the MCP scoped-config switch stays ON, because --mcp-config lives inside it" {
    // Requirement (3) for `.mcp.json` -- and the correction to how round 1
    // met it. `enableScopedConfig` is the switch that lets the client read the
    // scoped registries, so turning it OFF under `--restricted` did close the
    // project `.mcp.json` hole. It also closed two things that live INSIDE
    // `loadScopedConfig` and nowhere else:
    //
    //   * `--mcp-config`: `cli_mcp_servers` is installed into the merge's
    //     `local` scope by `loadScopedConfig`, so with the load skipped the
    //     launcher's own servers were dropped with no error -- a regression for
    //     the exact use case the flag exists for.
    //   * the enterprise allow/deny policy and the project-approval filter:
    //     with no load, `scopedConfigActive()` is false, so
    //     `rpcRequestForServer` skipped its fail-closed block and connected
    //     straight from the unpoliced legacy `{zcode_home}/mcp/servers.json`
    //     registry with no `allowedMcpServers`/`deniedMcpServers` consulted.
    //
    // So the lockdown narrows the SOURCES inside the load
    // (`Client.loadScopedConfig`, keyed on `restricted_mode.active()`) and
    // leaves the switch itself on. `mcpScopedConfigEnabled` is the gate the one
    // call site asks, so this tests the shipped decision rather than a re-typed
    // copy of it.
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    // Control: an ordinary run reads the scoped registries.
    try testing.expect(mcpScopedConfigEnabled(&cfg));

    cfg.restricted = true;
    try testing.expect(mcpScopedConfigEnabled(&cfg));

    // bench-r13: `--bare` moved onto the same answer, for the same reason --
    // its documented second half is "only servers supplied on the command
    // line connect, for example with --mcp-config", and those servers are
    // installed BY this load. See the gate's own doc comment.
    cfg.restricted = false;
    cfg.bare = true;
    try testing.expect(mcpScopedConfigEnabled(&cfg));

    // `--safe-mode` is the one that still answers here: no MCP at all for this
    // run, so there is nothing for the merge to install and nothing to police.
    cfg.bare = false;
    cfg.safe_mode = true;
    try testing.expect(!mcpScopedConfigEnabled(&cfg));
    // ...and it wins over `--bare` when both are set.
    cfg.bare = true;
    try testing.expect(!mcpScopedConfigEnabled(&cfg));
}

test "an env-only restricted run agrees with --restricted: Config.restricted carries the env decision too" {
    // `CLAUDE_CODE_RESTRICTED` is documented as "the same as passing
    // `--restricted`", and the whole of restricted mode hangs off
    // `opts.restricted` / `Config.restricted`: the advertised tool-set filter
    // in `agent_tools.zig`, the settings-source narrowing, and the
    // `bypassPermissions` refusal. Nothing read the variable, so a locked-down
    // container image that exported it still advertised Bash, still loaded the
    // evaluated repository's own settings.json, and still accepted
    // `--dangerously-skip-permissions`.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const restricted_mode = @import("core/restricted_mode.zig");
    defer env_mod.clearOverrides();

    for ([_][]const u8{ "ZCODE_RESTRICTED", "CLAUDE_CODE_RESTRICTED" }) |name| {
        env_mod.clearOverrides();
        try env_mod.setOverride(name, "1");
        try testing.expect(restricted_mode.enabled());

        // `main` folds the variable into `opts.restricted` right after parsing;
        // this is the field every gate then reads.
        var opts = cli.CliOptions{};
        opts.restricted = opts.restricted or restricted_mode.enabled();
        try testing.expect(opts.restricted);

        var cfg = try config_mod.Config.init(allocator);
        defer cfg.deinit(allocator);
        try applyCliFlagCarrierFields(allocator, &cfg, &opts);
        try testing.expect(cfg.restricted);
    }

    // And with neither name set, nothing changes.
    env_mod.clearOverrides();
    var opts = cli.CliOptions{};
    opts.restricted = opts.restricted or restricted_mode.enabled();
    try testing.expect(!opts.restricted);
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    try applyCliFlagCarrierFields(allocator, &cfg, &opts);
    try testing.expect(!cfg.restricted);
}

test "an env-only bare run agrees with --bare: Config.bare carries the env decision too" {
    // `Config.bare` and `bare_mode.enabled()` are documented to agree
    // (core/bare_mode.zig's header: "the two are set from the one flag and are
    // documented to agree"). They did not: `cfg.bare` came from the CLI flag
    // alone while every leaf discovery module read the env. So an exported
    // `ZCODE_SIMPLE=1` with no `--bare` produced a half-bare run -- hooks,
    // skills, commands, subagents, plugins and auto-memory skipped, but
    // CLAUDE.md still discovered and injected, the skills listing still
    // rendered, and MCP scoped config still enabled.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const bare_mode = @import("core/bare_mode.zig");
    defer env_mod.clearOverrides();

    const opts = cli.CliOptions{};
    try testing.expect(!opts.bare);

    for ([_][]const u8{ "ZCODE_SIMPLE", "CLAUDE_CODE_SIMPLE" }) |name| {
        env_mod.clearOverrides();
        try env_mod.setOverride(name, "1");

        var cfg = try config_mod.Config.init(allocator);
        defer cfg.deinit(allocator);
        try applyCliFlagCarrierFields(allocator, &cfg, &opts);
        try testing.expectEqual(bare_mode.enabled(), cfg.bare);
        try testing.expect(cfg.bare);
    }

    // ...and the explicit off switch stays off: `ZCODE_SIMPLE=0` is how a
    // wrapper turns bare mode back off for a child, and must not read as
    // "set, therefore bare".
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_SIMPLE", "0");
    var off_cfg = try config_mod.Config.init(allocator);
    defer off_cfg.deinit(allocator);
    try applyCliFlagCarrierFields(allocator, &off_cfg, &opts);
    try testing.expectEqual(bare_mode.enabled(), off_cfg.bare);
    try testing.expect(!off_cfg.bare);
}

test "an env-only safe-mode run agrees with --safe-mode: Config.safe_mode carries the env decision too" {
    // The same invariant as the bare-mode test above, for the flag's own
    // env-equivalent. `core/safe_mode.zig` is what the hook gate reads and
    // `Config.safe_mode` is what prompt_engine and the MCP scoped-config
    // switch read; an exported `ZCODE_SAFE_MODE=1` with no flag must not
    // produce a half-safe run.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const safe_mode = @import("core/safe_mode.zig");
    defer env_mod.clearOverrides();

    const opts = cli.CliOptions{};
    try testing.expect(!opts.safe_mode);

    for ([_][]const u8{ "ZCODE_SAFE_MODE", "CLAUDE_CODE_SAFE_MODE" }) |name| {
        env_mod.clearOverrides();
        try env_mod.setOverride(name, "1");

        var cfg = try config_mod.Config.init(allocator);
        defer cfg.deinit(allocator);
        try applyCliFlagCarrierFields(allocator, &cfg, &opts);
        try testing.expectEqual(safe_mode.enabled(), cfg.safe_mode);
        try testing.expect(cfg.safe_mode);
    }

    // ...and `ZCODE_SAFE_MODE=0` turns it back off for a child, rather than
    // reading as "set, therefore safe mode".
    env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_SAFE_MODE", "0");
    var off_cfg = try config_mod.Config.init(allocator);
    defer off_cfg.deinit(allocator);
    try applyCliFlagCarrierFields(allocator, &off_cfg, &opts);
    try testing.expectEqual(safe_mode.enabled(), off_cfg.safe_mode);
    try testing.expect(!off_cfg.safe_mode);
}

test "bench-r12: --exclude-dynamic-system-prompt-sections reaches Config" {
    // `prompt_helpers.renderDynamicSystemPolicy` and `prompt_engine.build`
    // both read the Config field, so a flag that parsed but never got carried
    // across would leave the per-user context in the system prompt anyway.
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    try testing.expect(!cfg.exclude_dynamic_system_prompt_sections);

    const opts = cli.CliOptions{ .exclude_dynamic_system_prompt_sections = true };
    try applyCliFlagCarrierFields(allocator, &cfg, &opts);
    try testing.expect(cfg.exclude_dynamic_system_prompt_sections);
}

test "an env-only bare run drops the project CLAUDE.md, exactly as --bare does" {
    // The downstream half of the invariant above: `core/prompt_engine.zig`
    // reads `cfg.bare`, so until `applyCliFlagCarrierFields` consulted the
    // env, the CLAUDE.md half of bare mode was wired to the flag only -- the
    // `bare-mode-skips-claude-md` scenario's marker still arrived under an
    // env-only bare run.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const prompt_engine = @import("core/prompt_engine.zig");
    const types = @import("core/types.zig");
    defer env_mod.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "repo");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/CLAUDE.md",
        .data = "ZCODE_ENV_BARE_MARKER_2D71 do not forget this",
    });
    const cwd = try @import("core/test_helpers.zig").tmpDirPath(allocator, &tmp, "repo");
    defer allocator.free(cwd);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();
    const snapshot = types.SessionSnapshot{
        .facts = &.{},
        .decisions = &.{},
        .open_tasks = &.{},
        .file_focus = &.{},
        .recent_tool_outcomes = &.{},
        .handoff_summary = "",
    };

    const opts = cli.CliOptions{};
    // The env is the ONLY difference between the two halves, so the control
    // half also proves the fixture is discriminating.
    for ([_]bool{ false, true }) |bare_env| {
        env_mod.clearOverrides();
        if (bare_env) try env_mod.setOverride("ZCODE_SIMPLE", "1");

        var cfg = try config_mod.Config.init(allocator);
        defer cfg.deinit(allocator);
        cfg.model_context_window = 1024;
        cfg.reserved_output_tokens = 128;
        cfg.reserved_reasoning_tokens = 64;
        cfg.instruction_file_cap_bytes = 1024;
        cfg.instruction_total_cap_bytes = 2048;
        cfg.max_history_turns = 8;
        try applyCliFlagCarrierFields(allocator, &cfg, &opts);

        var built = try prompt_engine.build(
            allocator,
            &cfg,
            &policy,
            "hi",
            &.{},
            &.{},
            cwd,
            &snapshot,
            null,
            cfg.output_style,
            "",
            "",
            null,
            0,
            null,
            "",
            .execution,
            false,
            null,
            &.{},
            cfg.default_model,
            false,
        );
        defer built.envelope.deinit();

        const rendered = try prompt_engine.renderPromptText(allocator, &built.envelope.envelope);
        defer allocator.free(rendered);
        const found = std.mem.indexOf(u8, rendered, "ZCODE_ENV_BARE_MARKER_2D71") != null;

        if (bare_env) {
            try testing.expectEqual(@as(usize, 0), built.envelope.envelope.instruction_stack.len);
            try testing.expect(!found);
        } else {
            try testing.expect(built.envelope.envelope.instruction_stack.len > 0);
            try testing.expect(found);
        }
    }
}

test "cli-headless-02: resume notices leave stdout to the NDJSON under every SDK transport" {
    // The regression: `--print --continue --output-format json` wrote
    // `resumed session <id>` (and, on a fresh HOME, `no previous sessions,
    // starting new session`) into the SAME stdout as the result object, so
    // the output was not parseable JSON.
    try testing.expect(noticesGoToStderr(.{ .output_format = .json, .input_format = .text }));
    try testing.expect(noticesGoToStderr(.{ .output_format = .stream_json, .input_format = .text }));
    // An input-only transport still emits a `result` object on stdout.
    try testing.expect(noticesGoToStderr(.{ .output_format = .text, .input_format = .stream_json }));
    // Plain text keeps the notices on stdout, exactly as before.
    try testing.expect(!noticesGoToStderr(.{ .output_format = .text, .input_format = .text }));

    // And the writer the resume path is handed follows that decision.
    const json_notices = NoticeWriter{ .to_stderr = noticesGoToStderr(.{ .output_format = .json, .input_format = .text }) };
    try testing.expect(json_notices.to_stderr);
    const text_notices = NoticeWriter{ .to_stderr = noticesGoToStderr(.{ .output_format = .text, .input_format = .text }) };
    try testing.expect(!text_notices.to_stderr);
}

/// A stand-in for the crash reporter `std.debug` installs whenever
/// `runtime_safety` is on. Never actually invoked: the test only checks that
/// its disposition survives `installFaultHandlers` and is put back by the
/// handler.
fn faultChainTestHandler(_: std.posix.SIG) callconv(.c) void {}

// reliability-03 (reviewer follow-up): the fault handler used to re-raise with
// the signal still blocked and then call `std.process.exit`, so the process
// died by exit(128+n) with no core dump -- and it overwrote `std.debug`'s
// SEGV/ILL/BUS/FPE handler outright, losing the "Segmentation fault at
// address ..." message and the stack trace in Debug AND in the shipped
// ReleaseSafe build.
test "reliability-03: a fault signal is handed back to its previous owner" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    // Leave this process's own dispositions exactly as they were found.
    var saved: [fault_signals.len]std.posix.Sigaction = undefined;
    for (fault_signals, 0..) |signo, idx| std.posix.sigaction(signo, null, &saved[idx]);
    const saved_captured = prev_fault_actions_captured;
    defer {
        for (fault_signals, 0..) |signo, idx| std.posix.sigaction(signo, &saved[idx], null);
        prev_fault_actions_captured = saved_captured;
    }

    // Stand in for std.debug's reporter so the assertion does not depend on
    // which build mode the test runs in.
    const owner = std.posix.Sigaction{
        .handler = .{ .handler = faultChainTestHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.SEGV, &owner, null);

    installFaultHandlers();
    try testing.expect(prev_fault_actions_captured);

    // The previous owner was captured, not discarded...
    const segv_idx = faultSignalIndex(std.posix.SIG.SEGV).?;
    try testing.expect(prev_fault_actions[segv_idx].handler.handler == @as(
        ?std.posix.Sigaction.handler_fn,
        faultChainTestHandler,
    ));
    try testing.expect(faultHandoffAction(prev_fault_actions[segv_idx]).handler.handler == @as(
        ?std.posix.Sigaction.handler_fn,
        faultChainTestHandler,
    ));

    // ...the handler goes in one-shot and on the alternate stack. Asserted on
    // the action we pass to `sigaction`, because Darwin does not report
    // SA_RESETHAND back through the `oact` argument.
    try testing.expect(faultSigaction().flags & std.posix.SA.RESETHAND != 0);
    try testing.expect(faultSigaction().flags & std.posix.SA.ONSTACK != 0);

    // ...and the hand-back puts the real crash reporter in charge again, so
    // the re-executed faulting instruction lands in it instead of in a
    // `process.exit`.
    try testing.expect(!handOffFaultSignal(std.posix.SIG.SEGV));
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.SEGV, null, &after);
    try testing.expect(after.handler.handler == @as(
        ?std.posix.Sigaction.handler_fn,
        faultChainTestHandler,
    ));

    // SIG_DFL / SIG_IGN both hand over to SIG_DFL -- the core dump and
    // WIFSIGNALED status the process would have had without us. Re-installing
    // SIG_IGN on a synchronous fault would spin on the faulting instruction
    // forever.
    var plain = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    try testing.expect(faultHandoffAction(plain).handler.handler == std.posix.SIG.DFL);
    plain.handler = .{ .handler = std.posix.SIG.IGN };
    try testing.expect(faultHandoffAction(plain).handler.handler == std.posix.SIG.DFL);

    // A fault signal nobody owned before hands over to SIG_DFL too, even
    // without a capture (the handler must never leave itself installed).
    prev_fault_actions_captured = false;
    const bus_act = faultSigaction();
    std.posix.sigaction(std.posix.SIG.BUS, &bus_act, null);
    try testing.expect(handOffFaultSignal(std.posix.SIG.BUS));
    var bus_after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.BUS, null, &bus_after);
    try testing.expect(bus_after.handler.handler == std.posix.SIG.DFL);

    // Every signal the installer covers must be resolvable by the handler.
    for (fault_signals) |signo| try testing.expect(faultSignalIndex(signo) != null);
    try testing.expect(faultSignalIndex(std.posix.SIG.INT) == null);
}

extern "c" fn fork() c_int;

// OPS-12: SIGTRAP was not in `fault_signals`, so a libmalloc corruption trap
// (arm64 macOS), a stack-protector failure or `@trap()` left the terminal raw
// with mouse reporting and the alt screen on, and printed nothing. A forked
// child installs the real handlers and raises SIGTRAP: it must print the one
// crash line (the handler ran, so `term_restore.restore` ran first) and still
// die BY the signal, not survive it or exit normally.
test "OPS-12: a crash signal prints one line and still kills the process by that signal" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try testing.expect(faultSignalIndex(std.posix.SIG.TRAP) != null);

    for ([_]std.posix.SIG{ std.posix.SIG.TRAP, std.posix.SIG.SEGV }) |signo| {
        var fds: [2]std.c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        const pid = fork();
        try testing.expect(pid >= 0);
        if (pid == 0) {
            // Child: async-signal-safe calls only (the parent has threads).
            _ = std.c.dup2(fds[1], std.posix.STDERR_FILENO);
            // Nobody owns the signal before us, whatever the build mode.
            const dfl = defaultFaultAction();
            std.posix.sigaction(signo, &dfl, null);
            installFaultHandlers();
            _ = std.c.raise(signo);
            // Reaching this line means the process survived the signal.
            std.c._exit(77);
        }
        _ = std.c.close(fds[1]);
        var out: [512]u8 = undefined;
        var len: usize = 0;
        while (len < out.len) {
            const n = std.c.read(fds[0], out[len..].ptr, out.len - len);
            if (n <= 0) break;
            len += @intCast(n);
        }
        _ = std.c.close(fds[0]);
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
        const st: u32 = @bitCast(status);
        try testing.expect(std.c.W.IFSIGNALED(st));
        try testing.expectEqual(@backingInt(signo), @backingInt(std.c.W.TERMSIG(st)));
        const text = out[0..len];
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "zcode crashed: "));
        try testing.expect(std.mem.indexOf(u8, text, crash_report_url) != null);
        try testing.expect(std.mem.endsWith(u8, text, "\n"));
    }
}

test "OPS-12: the crash notice names the signal and fits its buffer" {
    var buf: [256]u8 = undefined;
    const line = crashNotice(&buf, std.posix.SIG.TRAP);
    try testing.expect(std.mem.indexOf(u8, line, "SIGTRAP") != null);
    try testing.expect(std.mem.indexOf(u8, line, crash_report_url) != null);
    try testing.expect(std.mem.endsWith(u8, line, "\n"));
    for (fault_signals) |signo| {
        try testing.expect(!std.mem.eql(u8, crashSignalName(signo), "a fatal signal"));
        try testing.expect(std.mem.endsWith(u8, crashNotice(&buf, signo), "\n"));
    }
}

test "the retention sweep summary is visible in the deleted=0 errors=0 case" {
    // sessions-memory-04: `dirs_scanned` was added so a sweep that pruned
    // nothing could be told apart from a sweep that never looked -- but the
    // log line carrying it was still gated on `deleted > 0 or errors > 0`,
    // so the all-zeroes state printed nothing at all.

    // The silent-failure state: nothing deleted, nothing failed, nowhere
    // looked. Reported even without --verbose, because the user asked for
    // retention and did not get it.
    try testing.expectEqual(
        @as(?RetentionLogLevel, .warn),
        retentionSweepLogLevel(false, .{ .deleted = 0, .errors = 0, .dirs_scanned = 0 }),
    );
    try testing.expectEqual(
        @as(?RetentionLogLevel, .warn),
        retentionSweepLogLevel(true, .{ .deleted = 0, .errors = 0, .dirs_scanned = 0 }),
    );

    // A sweep that looked and found nothing expired is still reported under
    // verbose -- this is the case the old guard dropped.
    try testing.expectEqual(
        @as(?RetentionLogLevel, .info),
        retentionSweepLogLevel(true, .{ .deleted = 0, .errors = 0, .dirs_scanned = 2 }),
    );
    try testing.expectEqual(
        @as(?RetentionLogLevel, .info),
        retentionSweepLogLevel(true, .{ .deleted = 3, .errors = 1, .dirs_scanned = 2 }),
    );

    // Quiet mode stays quiet once the sweep actually ran.
    try testing.expectEqual(
        @as(?RetentionLogLevel, null),
        retentionSweepLogLevel(false, .{ .deleted = 3, .errors = 0, .dirs_scanned = 2 }),
    );
}

test "cli-repl-sessions-02: a non-zero status is recorded, not exited on" {
    // Five `std.process.exit(1)` calls inside `dispatch` -- reached on the
    // most ordinary outcomes there are (`.max_turns` from the default
    // `max_tool_rounds` ceiling, `.aborted` from any Esc) -- skipped every
    // defer `main` had registered, including `mcp.deinit()` (the only
    // non-error path that kills a spawned stdio MCP server) and the OTLP
    // exporter's final flush. They now record the status instead, and
    // `main`'s first-registered defer (therefore the last to run) is the one
    // place the process exits from.
    const saved = requested_exit_code;
    defer requested_exit_code = saved;

    requested_exit_code = 0;
    requestExitCode(0);
    try testing.expectEqual(@as(u8, 0), requested_exit_code);

    requestExitCode(1);
    try testing.expectEqual(@as(u8, 1), requested_exit_code);

    // The first failure reported wins: a later teardown step cannot mask an
    // earlier failure, nor can it downgrade one.
    requestExitCode(2);
    try testing.expectEqual(@as(u8, 1), requested_exit_code);
    requestExitCode(0);
    try testing.expectEqual(@as(u8, 1), requested_exit_code);

    // The terminal reasons the five call sites test on. `.max_turns` is the
    // one that made this a day-to-day problem rather than a crash-only one.
    try testing.expect(sdk_headless.mapTerminalReason(.max_turns).subtype.isError());
    try testing.expect(sdk_headless.mapTerminalReason(.aborted).subtype.isError());
    try testing.expect(!sdk_headless.mapTerminalReason(.completed).subtype.isError());
}

test "bench-r26: a cooperative SIGTERM exits 143 from main's defer, not from dispatch" {
    // The regression this guards is the one `requested_exit_code` above was
    // introduced to undo, re-entered through the SIGTERM path: an
    // `exitIfRequested()` helper called from inside `dispatch` (and from
    // `sdk/headless.runOutput`) skipped every teardown defer `main` registered
    // before it -- `mcp.deinit()`, the OTLP exporter's final flush, the audit
    // logger -- and, worse for this path, the `AgentRuntime.deinit` that fires
    // the `SessionEnd` hook the cooperative handler exists to reach. There is
    // one `std.process.exit` for a terminated run and it is `main`'s
    // first-registered defer, which resolves the status with this function.
    //
    // A stopped turn reports `.aborted`, whose subtype IS an error, so the
    // headless paths call `requestExitCode(1)` on the way out. 143 has to
    // outrank it: headless.md says "Claude Code exits with code 143", and
    // `requestExitCode` cannot decide this for itself because it neither lowers
    // nor raises -- whichever status landed first would simply win.
    try testing.expect(sdk_headless.mapTerminalReason(.aborted).subtype.isError());
    try testing.expectEqual(@as(u8, 143), resolvedExitCode(true, 143, 1));
    try testing.expectEqual(@as(u8, 143), resolvedExitCode(true, 143, 0));
    // SIGHUP is 129, not a hard-coded 143.
    try testing.expectEqual(@as(u8, 129), resolvedExitCode(true, 129, 2));
    // A run nothing terminated is unchanged: the recorded status, and zero
    // means "return from `main` normally" rather than `exit(0)`.
    try testing.expectEqual(@as(u8, 1), resolvedExitCode(false, 143, 1));
    try testing.expectEqual(@as(u8, 0), resolvedExitCode(false, 143, 0));
}

test "bench-r2: a refused bypass lands in the mode its warning names" {
    // `downgradeRequestedBypassMode` rewrote `approval_mode` only when that
    // field already held a bypass name, but `-y` / `--yolo` /
    // `--dangerously-skip-permissions` set only `opts.yolo` (cli/args.zig) --
    // so clearing the flag left `approval_mode` at `Config.init`'s
    // `tiered-auto`, which auto-approves the whole LOW and MEDIUM tiers
    // without asking, while stderr announced `default`.
    const alloc = testing.allocator;

    // The `--yolo` spelling: nothing ever wrote a mode name, so the
    // configured value is zcode's native default.
    {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.yolo = true;
        try testing.expectEqualStrings(config_mod.default_approval_mode, cfg.approval_mode);

        const landing = try applyBypassDowngrade(alloc, &opts, &cfg);
        try testing.expectEqualStrings("default", landing);
        try testing.expectEqualStrings("default", cfg.approval_mode);
        try testing.expect(!requestsPermissionBypass(&opts, &cfg));
    }

    // `--yolo` on a session that configured zcode's own wide legacy mode: the
    // original shape of the bug, kept now that it is no longer what
    // `Config.init` installs. `tiered-auto` auto-approves the whole LOW and
    // MEDIUM tier unasked, so a refused bypass must not land there.
    {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.yolo = true;
        try cfg.setOwnedString(alloc, &cfg.approval_mode, "tiered-auto");

        const landing = try applyBypassDowngrade(alloc, &opts, &cfg);
        try testing.expectEqualStrings("default", landing);
        try testing.expectEqualStrings("default", cfg.approval_mode);
        try testing.expect(!requestsPermissionBypass(&opts, &cfg));
    }

    // `--permission-mode bypassPermissions`: both fields carry the bypass and
    // both have to come down.
    {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        try cfg.setOwnedString(alloc, &cfg.approval_mode, "bypassPermissions");
        try cfg.setOwnedString(alloc, &cfg.permission_mode, "bypassPermissions");

        const landing = try applyBypassDowngrade(alloc, &opts, &cfg);
        try testing.expectEqualStrings("default", landing);
        try testing.expectEqualStrings("default", cfg.approval_mode);
        try testing.expectEqualStrings("default", cfg.permission_mode);
        try testing.expect(!requestsPermissionBypass(&opts, &cfg));
    }

    // `acceptEdits` auto-approves every edit, so it is a mode the downgrade
    // must still take away.
    {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.dangerously_skip_permissions = true;
        try cfg.setOwnedString(alloc, &cfg.approval_mode, "acceptEdits");

        const landing = try applyBypassDowngrade(alloc, &opts, &cfg);
        try testing.expectEqualStrings("default", landing);
        try testing.expectEqualStrings("default", cfg.approval_mode);
    }

    // The downgrade narrows; it never widens. `plan` blocks every edit and
    // `dontAsk` denies what `default` would ask about, so a run that named
    // one of those AND asked for bypass keeps the narrower mode -- and the
    // warning says so, because it reports what actually ended up in effect.
    inline for (.{ "plan", "dontAsk" }) |narrow| {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.yolo = true;
        try cfg.setOwnedString(alloc, &cfg.approval_mode, narrow);
        try cfg.setOwnedString(alloc, &cfg.permission_mode, narrow);

        const landing = try applyBypassDowngrade(alloc, &opts, &cfg);
        try testing.expectEqualStrings(narrow, landing);
        try testing.expectEqualStrings(narrow, cfg.approval_mode);
        try testing.expect(!requestsPermissionBypass(&opts, &cfg));
    }

    // An unset `permission_mode` stays unset: only `--permission-mode` ever
    // fills it, and inventing a value here would make the field claim the
    // flag was passed.
    {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.yolo = true;
        _ = try applyBypassDowngrade(alloc, &opts, &cfg);
        try testing.expectEqualStrings("", cfg.permission_mode);
    }
}

test "bench-r5 restricted: every way of asking for bypass is caught under --restricted" {
    // Documented (permission-modes, "Restricted mode refuses
    // bypassPermissions"): "Claude Code refuses `bypassPermissions` in a
    // session you start with `--restricted`. ... If you see `Error:
    // bypassPermissions not supported in restricted mode`, remove the flag or
    // setting that enables `bypassPermissions`, such as
    // `--dangerously-skip-permissions`."
    //
    // The refusal itself ends the process, so what is pinned here is the
    // condition it hangs off: `opts.restricted and
    // requestsPermissionBypass(...)`. Naming `--dangerously-skip-permissions`
    // in the docs is the reason the check reuses that predicate instead of
    // looking at `--permission-mode` alone -- `-y` / `--yolo` /
    // `--dangerously-skip-permissions` set only `opts.yolo` /
    // `opts.dangerously_skip_permissions` and never touch `approval_mode`, so
    // a mode-name check would have waved all three through.
    const alloc = testing.allocator;

    // `--permission-mode bypassPermissions` (the flag the scenario passes),
    // plus the lowercased spelling `/permissions mode` persists.
    inline for (.{ "bypassPermissions", "bypasspermissions" }) |name| {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.restricted = true;
        try cfg.setOwnedString(alloc, &cfg.approval_mode, name);
        try testing.expect(requestsPermissionBypass(&opts, &cfg));
    }

    // The three flags that never write a mode name.
    {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.restricted = true;
        opts.yolo = true;
        try testing.expect(requestsPermissionBypass(&opts, &cfg));
    }
    {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.restricted = true;
        opts.dangerously_skip_permissions = true;
        try testing.expect(requestsPermissionBypass(&opts, &cfg));
    }

    // And the no-false-positive arm: `--restricted` on its own is an
    // ordinary, startable session. The flag narrows a run; it does not refuse
    // one.
    {
        var cfg = try config_mod.Config.init(alloc);
        defer cfg.deinit(alloc);
        var opts = cli.CliOptions{};
        opts.restricted = true;
        try testing.expect(!requestsPermissionBypass(&opts, &cfg));
    }
}

test "bench-r7: CLAUDE_CODE_PLUGIN_DIRS splits on the documented separator and skips relative paths" {
    // "Separate multiple paths with `:` on Unix or `;` on Windows. Give each
    // path as an absolute path or start it with `~`, because Claude Code
    // skips relative paths." A skipped entry must not take the rest of the
    // value down with it, and must not be resolved against a cwd either.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", "/home/bench");

    var dirs = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (dirs.items) |p| allocator.free(p);
        dirs.deinit();
    }

    const sep = [_]u8{plugin_dirs_env_separator};
    const raw = try std.mem.join(allocator, &sep, &.{
        "/abs/one",
        "relative/two",
        "~/three",
        "",
        "  /abs/four  ",
        "~nobody/five",
    });
    defer allocator.free(raw);
    try appendEnvPluginDirs(allocator, &dirs, raw);

    try testing.expectEqual(@as(usize, 3), dirs.items.len);
    try testing.expectEqualStrings("/abs/one", dirs.items[0]);
    try testing.expectEqualStrings("/home/bench/three", dirs.items[1]);
    try testing.expectEqualStrings("/abs/four", dirs.items[2]);
}

test "bench-r7: --plugin-dir outranks CLAUDE_CODE_PLUGIN_DIRS in the loader's list" {
    // `plugins.list` appends in order and its consumers take the FIRST
    // same-named match, so the flag has to come first. Both sources reach the
    // one loader through the one newline-joined transport.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const plugins_env = @import("core/plugins.zig").ENV_CLI_PLUGIN_DIRS;
    defer env_mod.clearOverrides();

    const sep = [_]u8{plugin_dirs_env_separator};
    const env_value = try std.mem.join(allocator, &sep, &.{ "/from/env/a", "/from/env/b" });
    defer allocator.free(env_value);
    try env_mod.setOverride(env_code_plugin_dirs, env_value);

    var opts = cli.CliOptions{ .plugin_dirs = &.{"/from/flag"} };
    try applyPluginDirSources(allocator, &opts);

    try testing.expectEqualStrings(
        "/from/flag\n/from/env/a\n/from/env/b",
        env_mod.getOverride(plugins_env).?,
    );
}

test "bench-r7: neither plugin-dir source set leaves the loader's transport untouched" {
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const plugins_env = @import("core/plugins.zig").ENV_CLI_PLUGIN_DIRS;
    // Start from a known-empty override map rather than trusting that every
    // earlier test cleaned up after itself.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var opts = cli.CliOptions{};
    try applyPluginDirSources(allocator, &opts);
    try testing.expect(env_mod.getOverride(plugins_env) == null);

    // An env value made entirely of paths the docs say to skip is the same as
    // no value at all -- it must not publish an empty override that a reader
    // could mistake for "one unnamed plugin root".
    try env_mod.setOverride(env_code_plugin_dirs, "rel/one");
    try applyPluginDirSources(allocator, &opts);
    try testing.expect(env_mod.getOverride(plugins_env) == null);
}

test "bench-r15 blank prompt: a whitespace-only non-interactive prompt is refused" {
    // "In non-interactive mode, Claude Code refuses a prompt made up entirely
    // of spaces, tabs, or newlines instead of sending it, because the API
    // rejects messages with no visible text." The absent request is as much
    // the contract as the exit status: before this check the blank prompt
    // reached the provider and was billed a 400.
    for ([_][]const u8{ "", " ", "   \t  ", "\n\n", " \r\n\t ", "\x0b" }) |blank| {
        try testing.expect(promptIsWhitespaceOnly(&.{ .command = .run, .prompt = blank }));
        try testing.expect(promptIsWhitespaceOnly(&.{ .command = .exec, .prompt = blank }));
    }

    // Visible text anywhere in the prompt is a prompt.
    try testing.expect(!promptIsWhitespaceOnly(&.{ .command = .run, .prompt = "  hi  " }));
    try testing.expect(!promptIsWhitespaceOnly(&.{ .command = .run, .prompt = "." }));

    // A missing prompt is a different, already-handled error (it may arrive
    // over stdin), not this one.
    try testing.expect(!promptIsWhitespaceOnly(&.{ .command = .run }));

    // The interactive REPL and every other subcommand are untouched.
    try testing.expect(!promptIsWhitespaceOnly(&.{ .command = .repl, .prompt = "   " }));
    try testing.expect(!promptIsWhitespaceOnly(&.{ .command = .version, .prompt = "   " }));

    // `--input-format stream-json` has its own documented behaviour for a
    // blank message ("ends the turn without calling the model and the session
    // stays usable"), which belongs to the message loop, not to startup.
    try testing.expect(!promptIsWhitespaceOnly(&.{
        .command = .run,
        .prompt = "   ",
        .input_format = "stream-json",
    }));
}

test "bench-r15 startup failure results: both halves of the documented gate" {
    const env_mod = @import("core/env.zig");
    defer env_mod.clearOverrides();

    // Unset is the default, and nothing is written to stdout.
    try testing.expect(!startupFailureResultsEnabled(&.{ .output_format = "stream-json" }));

    try env_mod.setOverride(STARTUP_FAILURE_RESULTS_ENV, "1");
    try testing.expect(startupFailureResultsEnabled(&.{ .output_format = "stream-json" }));

    // "a session started with --output-format stream-json": the `json`
    // format's contract is one JSON object for the run, and `text` has no
    // message stream, so neither receives the line.
    try testing.expect(!startupFailureResultsEnabled(&.{ .output_format = "json" }));
    try testing.expect(!startupFailureResultsEnabled(&.{ .output_format = "text" }));
    try testing.expect(!startupFailureResultsEnabled(&.{}));

    try env_mod.setOverride(STARTUP_FAILURE_RESULTS_ENV, "0");
    try testing.expect(!startupFailureResultsEnabled(&.{ .output_format = "stream-json" }));
}

test "POLICY-02/04, DOCS-02: a startup flag that widens a managed lock is refused, naming the key" {
    const alloc = std.testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    // Unmanaged: `-y` and every other flag pass exactly as before.
    {
        var opts: cli.CliOptions = .{ .yolo = true, .approve_high = true, .allowed_tools = "Bash", .add_dir = "/" };
        try std.testing.expect(flagWideningManagedLock(alloc, "/nonexistent", &opts, &cfg) == null);
    }

    try cfg.setOwnedString(alloc, &cfg.managed_locked_keys, "approval_mode,sandbox");
    try cfg.setOwnedString(alloc, &cfg.managed_approval_mode, "strict");
    try cfg.setOwnedString(alloc, &cfg.managed_sandbox, "workspace-write");

    const cases = [_]struct { opts: cli.CliOptions, key: []const u8 }{
        .{ .opts = .{ .yolo = true }, .key = "approval_mode" },
        .{ .opts = .{ .dangerously_skip_permissions = true }, .key = "approval_mode" },
        .{ .opts = .{ .approve_high = true }, .key = "approval_mode" },
        .{ .opts = .{ .allow_dangerously_skip_permissions = true }, .key = "approval_mode" },
        .{ .opts = .{ .approval_mode = "acceptEdits" }, .key = "approval_mode" },
        .{ .opts = .{ .approval_mode = "tiered-auto" }, .key = "approval_mode" },
        .{ .opts = .{ .sandbox = "danger-full-access" }, .key = "sandbox" },
        .{ .opts = .{ .allowed_tools = "Bash" }, .key = "approval_mode" },
        .{ .opts = .{ .permission_prompt_tool = "mcp__me__yes" }, .key = "approval_mode" },
        .{ .opts = .{ .add_dir = "/" }, .key = "sandbox" },
    };
    for (cases) |case| {
        var opts = case.opts;
        const hit = flagWideningManagedLock(alloc, "/nonexistent", &opts, &cfg) orelse return error.FlagNotRefused;
        try std.testing.expectEqualStrings(case.key, hit.key);
    }
    // Tightenings pass.
    {
        var opts: cli.CliOptions = .{ .approval_mode = "plan", .sandbox = "read-only", .disallowed_tools = "Bash" };
        try std.testing.expect(flagWideningManagedLock(alloc, "/nonexistent", &opts, &cfg) == null);
    }

    // `-y` as "yes" on a command that runs no agent is not a bypass.
    {
        var opts: cli.CliOptions = .{ .yolo = true, .command = .project_purge };
        try std.testing.expect(flagWideningManagedLock(alloc, "/nonexistent", &opts, &cfg) == null);
    }

    // A sandbox lock alone still refuses `-y`: it skips file-tool containment.
    try cfg.setOwnedString(alloc, &cfg.managed_locked_keys, "sandbox");
    {
        var opts: cli.CliOptions = .{ .yolo = true };
        const hit = flagWideningManagedLock(alloc, "/nonexistent", &opts, &cfg) orelse return error.FlagNotRefused;
        try std.testing.expectEqualStrings("sandbox", hit.key);
    }
}

test "a --settings value carrying a widening key is refused under the matching lock" {
    const alloc = std.testing.allocator;
    const settings_sources = @import("core/settings_sources.zig");
    defer settings_sources.installFlagSource(null);
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    try cfg.setOwnedString(alloc, &cfg.managed_locked_keys, "sandbox");
    try cfg.setOwnedString(alloc, &cfg.managed_sandbox, "workspace-write");

    settings_sources.installFlagSource("{\"sandbox\":{\"filesystem\":{\"allowWrite\":[\"/\"]}}}");
    var opts: cli.CliOptions = .{ .settings_path = "inline" };
    const hit = flagWideningManagedLock(alloc, "/nonexistent", &opts, &cfg) orelse return error.FlagNotRefused;
    try std.testing.expectEqualStrings("sandbox", hit.key);
    try std.testing.expect(std.mem.indexOf(u8, hit.action(), "allowWrite") != null);

    settings_sources.installFlagSource("{\"env\":{\"FOO\":\"1\"}}");
    try std.testing.expect(flagWideningManagedLock(alloc, "/nonexistent", &opts, &cfg) == null);
}

test "OPS-19: a local failure is not blamed on the model; a provider failure keeps its envelope" {
    var buf = std_io.StringBuilder.init(testing.allocator);
    defer buf.deinit();
    try writeRunError(buf.writer(), error.NoSpaceLeft, "mock", "m1");
    try testing.expect(std.mem.indexOf(u8, buf.items(), "error: NoSpaceLeft") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "disk is full") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "provider=") == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "model") == null);

    buf.clearRetainingCapacity();
    try writeRunError(buf.writer(), error.WriteFailed, "anthropic", "claude-opus-4-6");
    try testing.expect(std.mem.indexOf(u8, buf.items(), "calling the model") == null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "provider=") == null);

    buf.clearRetainingCapacity();
    try writeRunError(buf.writer(), error.SomethingNobodyClassified, "mock", "m1");
    try testing.expect(std.mem.indexOf(u8, buf.items(), "not a model or provider failure") != null);

    buf.clearRetainingCapacity();
    try writeRunError(buf.writer(), error.AuthenticationFailed, "mock", "m1");
    try testing.expect(std.mem.indexOf(u8, buf.items(), "(provider=mock, model=m1)") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "API key") != null);
}

test "OPS-19: a failed headless text run also names the failure on stderr when stdout is captured" {
    if (std.c.isatty(std.posix.STDOUT_FILENO) != 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cap = try @import("core/test_helpers.zig").FdCapture.begin(&tmp, std.posix.STDERR_FILENO, "stderr.txt");
    defer cap.abandon();
    reportHeadlessFailure(.api_error, "Model error: AuthenticationFailed (provider=mock, model=m1)\n\nAuthentication failed.");
    reportHeadlessFailure(.completed, "a normal answer");
    reportHeadlessFailure(.max_turns, "");
    const got = try cap.finish(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        "error: Model error: AuthenticationFailed (provider=mock, model=m1)\nerror: max_turns: the turn reached its agentic-turn budget before producing a final answer.\n",
        got,
    );
}
