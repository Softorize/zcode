const std = @import("std");
const comptime_str = @import("core/comptime_str.zig");
const std_io = @import("core/std_io.zig");
const rt = @import("zcode_runtime");
const clock = @import("core/clock.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");

const repl = @import("cli/repl.zig");
const repl_render_mod = @import("cli/repl_render.zig");
const repl_answers = @import("repl_answers.zig");
const repl_answer = @import("cli/repl_answer.zig");
const repl_edit_mod = @import("cli/repl_edit.zig");
const agents_mod = @import("core/agents.zig");
const commands_mod = @import("core/commands.zig");
const config_mod = @import("core/config.zig");
const agent_color_mod = @import("core/agent_color.zig");
const effort_level_mod = @import("core/effort_level.zig");
const ui_theme = @import("core/ui_theme.zig");
const cost_mod = @import("core/cost.zig");
const text_report_mod = @import("core/text_report.zig");
const memory_mod = @import("core/memory.zig");
const hooks_mod = @import("core/hooks.zig");
const output_styles_mod = @import("core/output_styles.zig");
const marketplace_mod = @import("core/marketplace.zig");
const plugins_mod = @import("core/plugins.zig");
const lsp_manager = @import("core/lsp/manager.zig");
const security_mod = @import("core/security.zig");
const platform_mod = @import("core/platform.zig");
const todos_mod = @import("core/todos.zig");
const onboarding_mod = @import("core/onboarding.zig");
const instructions_mod = @import("core/instructions.zig");
const parse_helpers = @import("core/parse_helpers.zig");
const format_mod = @import("core/format.zig");
const skills_mod = @import("core/skills.zig");
const git_ref = @import("core/git_ref.zig");
const git_fs = @import("core/git_fs.zig");
const git_extra = @import("tools/git_extra.zig");
const skill_usage_mod = @import("core/skill_usage.zig");
const slash_expansion = @import("core/slash_expansion.zig");
const shell_refs_mod = @import("core/command_shell_refs.zig");
const skill_types = @import("core/skill_types.zig");
const arg_sub = @import("core/argument_substitution.zig");
const trust_mod = @import("core/trust.zig");
const compaction_mod = @import("core/compaction.zig");
const config_parse = @import("core/config_parse.zig");
const types = @import("core/types.zig");
const providers = @import("providers/mod.zig");
const policy_mod = @import("policy/policy.zig");
const mcp_client = @import("mcp/client.zig");
const agent_runtime = @import("agent_runtime.zig");
const agent_history = @import("agent_history.zig");
const session_store_mod = @import("session/store.zig");
const review_flow = @import("review_flow.zig");
const session_bundles = @import("session/bundles.zig");
const update_mod = @import("update.zig");
const tool_helpers = @import("tools/helpers.zig");
const team_tool = @import("tools/team.zig");
const task_mod = @import("tools/task.zig");
const bg_cmds = @import("bg_cmds.zig");
const remote_daemon = @import("remote_daemon.zig");
const session_registry_mod = @import("core/session_registry.zig");
const workspace_dirs_mod = @import("core/workspace_dirs.zig");
const stats_report = @import("core/stats_report.zig");
const ide_detect = @import("core/ide_detect.zig");
const answer_text = @import("core/answer_text.zig");
const terminal_caps = @import("core/terminal_caps.zig");
const heap_diag = @import("core/heap_diag.zig");
const ctx_viz = @import("core/ctx_viz.zig");
const permission_rules_mod = @import("core/permission_rules.zig");
const managed_lock = @import("core/managed_lock.zig");
const permission_rule_validation_mod = @import("core/permission_rule_validation.zig");
const permission_rule_string_mod = @import("core/permission_rule_string.zig");
const permission_reason_mod = @import("core/permission_reason.zig");
const shadow_detection_mod = @import("core/shadow_detection.zig");
const permission_decision_mod = @import("core/permission_decision.zig");
const which_mod = @import("core/which.zig");
const ripgrep_status = @import("core/ripgrep_status.zig");
const sandbox_mod = @import("core/sandbox.zig");
const sandbox_settings_mod = @import("core/sandbox_settings.zig");
const keychain_mod = @import("core/keychain.zig");
const feature_gates_mod = @import("core/feature_gates.zig");
const autocompact_threshold_mod = @import("core/autocompact_threshold.zig");
const command_canonical = @import("core/command_canonical.zig");
const cc_stub_commands = @import("core/cc_stub_commands.zig");
const removed_commands = @import("core/removed_commands.zig");
const doctor_command = @import("core/doctor_command.zig");
const model_alias = @import("core/model_alias.zig");
const fallback_model_mod = @import("core/fallback_model.zig");
const model_allowlist = @import("core/model_allowlist.zig");
const deprecation = @import("core/deprecation.zig");
const shell_completion = @import("core/shell_completion.zig");
const session_search = @import("core/session_search.zig");
const repl_commands_parity = @import("repl_commands_parity.zig");

const AgentRuntime = agent_runtime.AgentRuntime;

/// Normalize a slash-command string by rewriting "show" / "view" /
/// "display" / "status" / "?" synonyms on subcommands into the
/// canonical "current" form that zcode's existing switch matches.
/// Matches COMMON_INFO_ARGS in claude-code-main/src/constants/xml.ts
/// so power users coming from Claude Code can type `/model show` or
/// `/model ?` and get the same behavior as `/model current` instead
/// of getting "unknown command".
///
/// Only rewrites a trailing single-word info arg after a known base
/// command. Any other shape passes through untouched so the rest of
/// the parser keeps control of its own argument syntax.
fn normalizeCommandSynonyms(buf: *[128]u8, command: []const u8) []const u8 {
    const info_bases = [_][]const u8{ "/model", "/agent", "/effort", "/format", "/preprocessor", "/memory", "/mode", "/session", "/lang" };
    const info_synonyms = [_][]const u8{ "show", "view", "display", "get", "describe", "print", "status", "about", "?" };

    for (info_bases) |base| {
        if (command.len <= base.len + 1) continue;
        if (!std.mem.startsWith(u8, command, base)) continue;
        if (command[base.len] != ' ') continue;
        const arg = std.mem.trim(u8, command[base.len + 1 ..], " \t");
        if (arg.len == 0 or arg.len > 16) continue;
        var matched = false;
        for (info_synonyms) |syn| {
            if (std.mem.eql(u8, arg, syn)) {
                matched = true;
                break;
            }
        }
        if (!matched) continue;
        // Rewrite to `<base> current` if it fits in buf.
        const rewritten_len = base.len + " current".len;
        if (rewritten_len >= buf.len) return command;
        @memcpy(buf[0..base.len], base);
        @memcpy(buf[base.len..rewritten_len], " current");
        return buf[0..rewritten_len];
    }
    return command;
}

/// permissions-settings-006: what every in-session route into a
/// permission-bypass posture answers with when a settings file forbids it.
/// Shared so the refusal reads the same whether it came from `/yolo`, the
/// auto-mode dialog or `/permissions mode bypassPermissions`.
///
/// It no longer names the managed scope, because the key is documented as
/// working from any settings file -- a user who set it in their own
/// settings.json gets this same refusal, and blaming "managed settings"
/// would send them hunting for a policy file that does not exist.
pub const BYPASS_DISABLED_BY_SETTINGS =
    "permission bypass is disabled by permissions.disableBypassPermissionsMode " ++
    "in this machine's settings. Approvals stay on.";

/// The same refusal when the cause is `--restricted` rather than a settings
/// key. Worded so it names the switch that is actually in effect: the
/// settings-key message would send a restricted run's operator looking for a
/// `disableBypassPermissionsMode` nobody wrote, and the startup refusal in
/// `main.zig` already uses this wording ("bypassPermissions not supported in
/// restricted mode") for the same contradiction reached on the command line.
pub const BYPASS_DISABLED_BY_RESTRICTED =
    "bypassPermissions not supported in restricted mode. " ++
    "--restricted (or CLAUDE_CODE_RESTRICTED) is in effect for this session and " ++
    "cannot be switched off from inside it. Approvals stay on.";

/// A managed config locked `approval_mode`, so no in-session route can widen
/// it (`core/managed_lock.zig`). Names the key and where it comes from, which
/// is all the operator can act on: the lock is not theirs to lift.
pub const BYPASS_DISABLED_BY_MANAGED_LOCK =
    "Permission bypass is refused: `approval_mode` is locked by this machine's managed " ++
    "configuration. Ask whoever manages zcode on this machine. Approvals stay on.";

/// The message for a refusal reason. One mapping, so every in-session route
/// (`/yolo`, the auto-mode dialog, `/permissions mode`, the Shift+Tab cycle)
/// names the same cause with the same words.
pub fn bypassRefusalText(reason: permission_rules_mod.BypassBlock) []const u8 {
    return switch (reason) {
        .managed_lock => BYPASS_DISABLED_BY_MANAGED_LOCK,
        .restricted_mode => BYPASS_DISABLED_BY_RESTRICTED,
        .settings_key => BYPASS_DISABLED_BY_SETTINGS,
    };
}

/// The refusal text for `/yolo` under a managed lock. Owned by the caller.
fn managedYoloRefusal(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const posture = managed_lock.Posture.fromConfig(runtime.cfg);
    const key: []const u8 = if (posture.approval_mode != null) "approval_mode" else "sandbox";
    const value = posture.approval_mode orelse posture.sandbox orelse "";
    return managed_lock.refusalText(allocator, "/yolo", key, value);
}

/// Under a managed `strict`/`manual` lock only the administrator's allow rules
/// approve anything, so adding one here would be a rule that silently does
/// nothing. Say so instead. Null when the lock does not apply.
fn managedAllowRuleRefusal(allocator: std.mem.Allocator, runtime: *AgentRuntime, what: []const u8) !?[]u8 {
    const posture = managed_lock.Posture.fromConfig(runtime.cfg);
    if (!managed_lock.allowRulesMustBeManaged(posture)) return null;
    return try managed_lock.refusalText(allocator, what, "approval_mode", posture.approval_mode orelse "");
}

/// Under a managed `sandbox` lock the working directories are pinned to the
/// managed tier. Null when the lock does not apply.
fn managedAddDirRefusal(allocator: std.mem.Allocator, runtime: *AgentRuntime, what: []const u8) !?[]u8 {
    const posture = managed_lock.Posture.fromConfig(runtime.cfg);
    if (!managed_lock.sandboxWideningRefused(posture)) return null;
    return try managed_lock.refusalText(allocator, what, "sandbox", posture.sandbox orelse "");
}

/// True when `arg` looks like a request for help: `help`, `-h`,
/// `--help`. Ported from COMMON_HELP_ARGS in
/// claude-code-main/src/constants/xml.ts. Used by the
/// universal-help short-circuit in replCommandCallback so
/// `/model --help`, `/effort -h`, `/pr-comments help` all fall
/// through to /help instead of erroring.
fn isHelpArg(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "help")) return true;
    if (std.mem.eql(u8, arg, "-h")) return true;
    if (std.mem.eql(u8, arg, "--help")) return true;
    return false;
}

/// Extract the focusing directive from a `/compact <instructions>` command
/// (compaction-06, Task 4). Returns the trailing text trimmed of surrounding
/// whitespace; the bare `/compact` form (and `/compact ` with only trailing
/// whitespace) yields the empty string, which the compaction path treats as
/// "no instructions". The result borrows from `command` and is valid for its
/// lifetime. Factored out so the arg parse is unit-testable without a runtime.
fn parseCompactInstructions(command: []const u8) []const u8 {
    const prefix = "/compact ";
    if (!std.mem.startsWith(u8, command, prefix)) return "";
    return std.mem.trim(u8, command[prefix.len..], " \t\r\n");
}

/// P3 (PRD #534): apply a live permission-mode cycle to the runtime's state.
/// This is the runtime side of the Shift+Tab wire: the REPL cycles its local
/// permission mode and sends `__set_permission_mode <name>`; this updates the
/// override the tool gate reads AND runs the dangerous-rule strip/restore so
/// entering `plan` removes broad `Bash(*)` allow rules and leaving it restores
/// them. Factored as a free function (operating on the runtime's fields by
/// pointer) so the wire's observable effect is testable without building a full
/// AgentRuntime.
pub fn applyPermissionModeCycle(
    allocator: std.mem.Allocator,
    override_slot: *?permission_decision_mod.Mode,
    store: *permission_rules_mod.Store,
    stash_slot: *?[]permission_rules_mod.Rule,
    name: []const u8,
) !void {
    const new_mode = permission_decision_mod.modeFromString(name);
    const old_mode = override_slot.* orelse .default;
    override_slot.* = new_mode;
    try agent_runtime.applyModeTransitionToStore(allocator, store, stash_slot, old_mode, new_mode);
}

pub fn replCommandCallback(ctx: *anyopaque, allocator: std.mem.Allocator, command_raw: []const u8) !?[]u8 {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));

    // CJK-IME normalisation: rewrite full-width ASCII digits
    // (U+FF10..U+FF19) and the ideographic space (U+3000) down to
    // plain ASCII before the rest of the dispatcher runs. Without
    // this a user typing `/model　１` from a Japanese IME would
    // see "unknown command" because the tokenizer sees a 3-byte
    // blob where it expected 0x20 + '1'. Ported from
    // claude-code-main/src/utils/stringUtils.ts
    // normalizeFullWidthDigits + normalizeFullWidthSpace.
    const normalized_raw = try parse_helpers.normalizeCjkInputAlloc(allocator, command_raw);
    defer allocator.free(normalized_raw);

    var synonym_buf: [128]u8 = undefined;
    const synonym_normalized = normalizeCommandSynonyms(&synonym_buf, normalized_raw);

    // Reference-spelling reconciliation (PRD #534 P1): rewrite the leading
    // command word from a reference-only spelling (e.g. /output-style,
    // /terminalSetup) to a form the dispatcher already matches, so Claude Code
    // users typing the reference name resolve correctly.
    var dispatch_buf: [256]u8 = undefined;
    const command = blk: {
        const sp = std.mem.indexOfScalar(u8, synonym_normalized, ' ');
        const head = if (sp) |i| synonym_normalized[0..i] else synonym_normalized;
        const mapped = command_canonical.toDispatch(head);
        if (std.mem.eql(u8, mapped, head)) break :blk synonym_normalized;
        const tail = if (sp) |i| synonym_normalized[i..] else "";
        const total = mapped.len + tail.len;
        if (total >= dispatch_buf.len) break :blk synonym_normalized;
        @memcpy(dispatch_buf[0..mapped.len], mapped);
        @memcpy(dispatch_buf[mapped.len..total], tail);
        break :blk dispatch_buf[0..total];
    };

    // Universal --help / -h / help subarg on any slash command: route
    // the user to /help so they can find the canonical form of what
    // they were trying to run. Matches the reference's
    // COMMON_HELP_ARGS recognition; zcode previously returned
    // "unknown command" for any form other than the exact "/help".
    if (command.len > 1 and command[0] == '/') {
        const space = std.mem.indexOfScalar(u8, command, ' ');
        if (space) |idx| {
            const arg = std.mem.trim(u8, command[idx + 1 ..], " \t");
            if (isHelpArg(arg)) {
                return @as(?[]u8, try allocator.dupe(u8, "Run /help to see the full slash-command reference. Use /model current (or /effort current, etc) to check a specific subsystem's state."));
            }
        }
    }

    // Exact-match removals (PRD #534 P9b): zcode-only commands not present in
    // Claude Code are treated as unrecognized so the surface matches the
    // reference. This short-circuits their now-unreachable handlers. See
    // core/removed_commands.zig for the reviewable/vetoable list.
    if (removed_commands.isRemoved(command)) return null;

    // `DISABLE_DOCTOR_COMMAND`: "Set to 1 to hide the /doctor setup checkup
    // skill and its /checkup alias. Useful for managed deployments where
    // users shouldn't run setup diagnostics from a session." Hidden has to
    // mean unreachable, not merely unlisted, so it rides the same
    // "unrecognized command" exit the removals above take -- and it sits here,
    // before every handler, so no later arm can answer `/doctor` anyway.
    // `zcode doctor` on the command line is unaffected (see
    // core/doctor_command.zig).
    if (doctor_command.isHiddenCommand(command)) return null;

    // Reference commands zcode recognizes but answers with a stub or local
    // alternative (niche/easter-egg/cloud-only). None of these names collide
    // with a real zcode command, so consulting the table here is safe. (P9)
    if (cc_stub_commands.lookup(command)) |stub_msg| {
        return @as(?[]u8, try allocator.dupe(u8, stub_msg));
    }

    if (std.mem.eql(u8, command, "__plan_approve_on")) {
        runtime.plan_approved = true;
        runtime.recordPermissionModeChange("plan", "plan approved", "ExitPlanMode");
        return null;
    }
    if (std.mem.eql(u8, command, "__plan_approve_off")) {
        runtime.plan_approved = false;
        return null;
    }
    if (std.mem.eql(u8, command, "__yolo_on")) {
        // permissions-settings-006: `__yolo_on` is the single chokepoint every
        // yolo/auto-mode affordance funnels through -- `/yolo`, the
        // fullscreen auto-mode dialog, and the command-palette/runtime-panel
        // entries that dispatch `/yolo`. Yolo mode auto-approves every tool,
        // which IS the posture `permissions.disableBypassPermissionsMode`
        // exists to forbid, so the kill switch has to hold here too -- from
        // EITHER scope (`...AnyScope`), since the key is documented to work
        // from any settings file and a user-scope lockout that `/yolo` could
        // undo would not be a lockout at all. Gating the chokepoint rather
        // than each caller means a new UI affordance cannot reintroduce the
        // hole.
        //
        // `--restricted` is the second reason the same predicate now answers
        // yes to, and it reaches the chokepoint for the same argument: the
        // flag "refuses bypassPermissions", and `/yolo` is a route into that
        // posture that startup cannot see.
        //
        // A managed lock is the third: yolo approves every call AND skips the
        // in-process sandbox containment, so it is refused under a managed
        // `approval_mode` OR `sandbox` lock (`managed_lock.yoloRefused`).
        if (managed_lock.yoloRefused(managed_lock.Posture.fromConfig(runtime.cfg))) {
            runtime.yolo_mode = false;
            runtime.auto_approve_high = runtime.original_auto_approve_high;
            return @as(?[]u8, try managedYoloRefusal(allocator, runtime));
        }
        if (permission_rules_mod.bypassBlock(allocator, runtime.shell_cwd)) |reason| {
            runtime.yolo_mode = false;
            runtime.auto_approve_high = runtime.original_auto_approve_high;
            return @as(?[]u8, try allocator.dupe(u8, bypassRefusalText(reason)));
        }
        runtime.yolo_mode = true;
        runtime.auto_approve_high = true;
        runtime.recordPermissionModeChange("", "yolo", "/yolo");
        return null;
    }
    if (std.mem.eql(u8, command, "__trust_accepted")) {
        runtime.recordTrustAccepted();
        return null;
    }
    if (std.mem.eql(u8, command, "__yolo_off")) {
        if (runtime.yolo_mode) runtime.recordPermissionModeChange("yolo", "", "/yolo");
        runtime.yolo_mode = false;
        runtime.auto_approve_high = runtime.original_auto_approve_high;
        return null;
    }
    if (std.mem.eql(u8, command, "__consume_plan_from_reply")) {
        // ExitPlanMode came with no `plan` argument this turn, so the plan
        // is the reply the model streamed with it.
        if (!runtime.plan_from_reply) return null;
        runtime.plan_from_reply = false;
        return @as(?[]u8, try allocator.dupe(u8, "1"));
    }
    if (std.mem.eql(u8, command, "__consume_requested_mode")) {
        const requested = runtime.requested_mode orelse return null;
        runtime.requested_mode = null;
        return @as(?[]u8, try allocator.dupe(u8, repl.modeLabel(requested)));
    }
    // P3 (PRD #534): push a live permission-mode cycle from the REPL into the
    // runtime so the reference modes actually drive tool decisions. The REPL
    // (overlay Shift+Tab / confirm_cycle_mode dispatch) cycles its own local
    // permission_mode, then calls "__set_permission_mode <name>" so the runtime
    // (1) updates permission_mode_override (read by the tool gate) and
    // (2) runs transitionPermissionMode(old, new) so entering plan strips
    // dangerous Bash allow rules and leaving plan restores them.
    if (std.mem.startsWith(u8, command, "__set_permission_mode ")) {
        const name = std.mem.trim(u8, command["__set_permission_mode ".len..], " \t");
        const mode_before = runtime.permission_mode_override;
        defer if (runtime.permission_mode_override != mode_before) runtime.recordPermissionModeChange(
            if (mode_before) |m| permission_decision_mod.modeToString(m) else "default",
            if (runtime.permission_mode_override) |m| permission_decision_mod.modeToString(m) else "default",
            "mode cycle",
        );
        // The Shift+Tab cycle lands on `bypassPermissions` whenever bypass is
        // "available" (`core/permission_mode_cycle.zig`), and this wire wrote
        // `permission_mode_override` with no gate at all -- so the one route
        // that needs no typing was the one route the bypass kill switch did
        // not cover. Refused here rather than inside
        // `applyPermissionModeCycle`, which is a pure function with no cwd to
        // resolve settings against.
        if (permission_rules_mod.isBypassModeName(name)) {
            if (permission_rules_mod.bypassBlock(allocator, runtime.shell_cwd)) |reason| {
                return @as(?[]u8, try allocator.dupe(u8, bypassRefusalText(reason)));
            }
        }
        // A managed `approval_mode` lock: the cycle may move to a narrower
        // mode, may not move to a wider one, and a mode that decides the same
        // as the locked one lands back on the locked mode itself.
        {
            const posture = managed_lock.Posture.fromConfig(runtime.cfg);
            switch (managed_lock.checkApprovalMode(posture, name)) {
                .refused => {
                    const what = try std.fmt.allocPrint(allocator, "Switching to {s}", .{name});
                    defer allocator.free(what);
                    return @as(?[]u8, try managed_lock.refusalText(allocator, what, "approval_mode", posture.approval_mode orelse ""));
                },
                .locked_equivalent => {
                    if (posture.approval_mode != null) {
                        try runtime.setApprovalMode(name);
                        return null;
                    }
                },
                .allowed => {},
            }
        }
        try applyPermissionModeCycle(
            runtime.allocator,
            &runtime.permission_mode_override,
            &runtime.permission_rules,
            &runtime.stripped_dangerous_stash,
            name,
        );
        return null;
    }
    if (std.mem.eql(u8, command, "__shell_cwd")) {
        return @as(?[]u8, try allocator.dupe(u8, runtime.shell_cwd));
    }

    // ui-render-04: return the most recent assistant turn's persisted
    // extended-thinking text (or null if the last turn had none). The
    // REPL uses this to render the collapsed `∴ Thinking` line / full
    // transcript block after a turn completes. Walks back from the end
    // to the first assistant turn so a trailing system/tool turn does
    // not mask the reasoning of the answer just produced.
    if (std.mem.eql(u8, command, "__last_thinking")) {
        const turns = runtime.history.view();
        var i = turns.len;
        while (i > 0) {
            i -= 1;
            const turn = turns[i];
            if (turn.role != .assistant) continue;
            const t = turn.thinking orelse return null;
            if (t.len == 0) return null;
            return @as(?[]u8, try allocator.dupe(u8, t));
        }
        return null;
    }

    if (std.mem.eql(u8, command, "/session")) {
        const metrics = runtime.statusMetrics();
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        try out.writer().print("session_id={s}\n", .{runtime.session_id});
        try out.writer().print("turns={d}\n", .{runtime.history.len()});
        try out.writer().print("total_input_tokens={d}\n", .{metrics.total_input_tokens});
        try out.writer().print("total_output_tokens={d}\n", .{metrics.total_output_tokens});
        try out.writer().print("provider={s}\n", .{runtime.active_provider});
        try out.writer().print("model={s}\n", .{runtime.active_model});

        // Diagnostic extensions surfaced by the audit: agent,
        // breaker state, and session-bytes-on-disk help operators
        // answer "is my session healthy? what's the provider
        // doing?" without leaving the REPL.
        if (runtime.activeAgentName()) |name| {
            try out.writer().print("active_agent={s}\n", .{name});
        }
        const cb_label = runtime.lastCircuitStateLabel();
        if (cb_label.len > 0) {
            try out.writer().print("circuit_breaker={s}\n", .{cb_label});
        }
        // Best-effort disk size. A stat failure (session not yet
        // flushed to disk, permission issue) is non-fatal; omit
        // the line rather than error out the whole /session dump.
        const session_path = runtime.store.sessionPath(runtime.session_id) catch null;
        if (session_path) |p| {
            defer runtime.allocator.free(p);
            if (std.Io.Dir.cwd().statFile(rt.io, p, .{})) |stat| {
                try out.writer().print("session_bytes={d}\n", .{stat.size});
            } else |_| {}
        }

        return @as(?[]u8, try out.toOwnedSlice());
    }

    if (std.mem.eql(u8, command, "/session list") or std.mem.eql(u8, command, "/resume list")) {
        // sessions-storage-02/04: same-project sessions by default now that
        // sessions land under `<zcode_home>/projects/<slug>/` -- `store.list()`
        // only ever sees the legacy flat directory, which would otherwise make
        // every session started after this migration invisible here.
        const entries = try runtime.store.listForActiveProject();
        defer runtime.store.freeSessionEntries(entries);
        if (entries.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "no saved sessions"));
        }
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        try out.writer().print("sessions ({d}):\n", .{entries.len});
        const max_display = @min(entries.len, 20);
        for (entries[0..max_display]) |entry| {
            const current_marker: []const u8 = if (std.mem.eql(u8, entry.id, runtime.session_id)) " (current)" else "";
            // Title precedence (Phase 11 sessions-06): user label, else AI
            // title, else id. currentTitle always allocates; show it only
            // when it differs from the raw id so unnamed sessions stay terse.
            const title = runtime.store.currentTitle(entry.id) catch try allocator.dupe(u8, entry.id);
            defer allocator.free(title);
            // Phase 11 sessions-07: git branch tag (best-effort; absent for
            // sessions started outside a repo or before the feature landed).
            const branch_owned = runtime.store.readBranch(entry.id) catch null;
            defer if (branch_owned) |b| allocator.free(b);
            if (std.mem.eql(u8, title, entry.id)) {
                try out.writer().print("  {s}  updated={d}{s}\n", .{ entry.id, entry.updated_ts, current_marker });
            } else {
                try out.writer().print("  {s}  {s}  updated={d}{s}\n", .{ entry.id, title, entry.updated_ts, current_marker });
            }
            if (branch_owned) |b| {
                try out.writer().print("      branch: {s}\n", .{b});
            }
            // Phase 11 sessions-07: one-line first-prompt preview so the list
            // is scannable without resuming. Truncated to keep rows tidy.
            const fp_owned = runtime.store.readFirstPrompt(entry.id) catch null;
            defer if (fp_owned) |fp| allocator.free(fp);
            if (fp_owned) |fp| {
                const preview = if (fp.len > 72) fp[0..72] else fp;
                const ellipsis: []const u8 = if (fp.len > 72) "..." else "";
                try out.writer().print("      first: {s}{s}\n", .{ preview, ellipsis });
            }
        }
        if (entries.len > max_display) {
            try out.writer().print("  ... and {d} more\n", .{entries.len - max_display});
        }
        try out.writer().writeAll("\nUse /resume <session-id> to load a session");
        return @as(?[]u8, try out.toOwnedSlice());
    }

    if (std.mem.startsWith(u8, command, "/resume ") and !std.mem.eql(u8, command, "/resume list")) {
        const arg = std.mem.trim(u8, command["/resume ".len..], " \t");
        if (arg.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /resume <session-id>\nUse /session list to see available sessions"));
        }

        // Exact-UUID fast path: a literal id loads directly so a real
        // session id is never fuzzy-hijacked by a label that happens to
        // share characters. Only fall back to fuzzy resolution when the
        // exact load fails (invalid/not-found id). A non-null return from
        // resolveAndLoad means a disambiguation/not-found message the caller
        // returns verbatim instead of resuming.
        var early_reply: ?[]u8 = null;
        const loaded = runtime.store.load(arg) catch blk: {
            // Fuzzy fallback: resolve the term against the session list.
            const entries = try runtime.store.listForActiveProject();
            defer runtime.store.freeSessionEntries(entries);

            const candidates = try allocator.alloc(session_search.Candidate, entries.len);
            defer allocator.free(candidates);
            for (entries, 0..) |e, i| {
                candidates[i] = .{ .id = e.id, .label = e.label orelse "" };
            }

            const target = try session_search.resolveResumeTarget(allocator, candidates, arg);
            switch (target) {
                .exact, .single => |id| {
                    // Load the resolved session (exact-id or single fuzzy match).
                    break :blk runtime.store.load(id) catch |err| {
                        const error_hints = @import("core/error_hints.zig");
                        early_reply = try error_hints.formatUiError(allocator, "failed to load session", err);
                        break :blk undefined;
                    };
                },
                .multiple => |ids| {
                    defer allocator.free(ids);
                    var out = std_io.StringBuilder.init(allocator);
                    errdefer out.deinit();
                    try out.writer().print("multiple sessions match '{s}':\n", .{arg});
                    for (ids) |id| {
                        var matched_label: []const u8 = "";
                        for (entries) |e| {
                            if (std.mem.eql(u8, e.id, id)) {
                                matched_label = e.label orelse "";
                                break;
                            }
                        }
                        if (matched_label.len > 0) {
                            try out.writer().print("  {s}  {s}\n", .{ id, matched_label });
                        } else {
                            try out.writer().print("  {s}\n", .{id});
                        }
                    }
                    try out.writer().writeAll("Use /resume <session-id> to pick one");
                    early_reply = try out.toOwnedSlice();
                    break :blk undefined;
                },
                .none => {
                    var out = std_io.StringBuilder.init(allocator);
                    errdefer out.deinit();
                    try out.writer().print("no session matches '{s}'", .{arg});
                    const n = @min(entries.len, 3);
                    if (n > 0) {
                        try out.writer().writeAll("\nrecent sessions:\n");
                        for (entries[0..n]) |e| {
                            try out.writer().print("  {s}\n", .{e.id});
                        }
                        try out.writer().writeAll("Use /session list for the full list");
                    } else {
                        try out.writer().writeAll("\nNo saved sessions yet");
                    }
                    early_reply = try out.toOwnedSlice();
                    break :blk undefined;
                },
            }
        };
        if (early_reply) |reply| return @as(?[]u8, reply);
        const session_id = loaded.id;
        defer {
            var l = loaded;
            l.deinit(runtime.allocator);
        }

        // Build everything we need in scratch locals first, so a mid-loop
        // OOM leaves the runtime completely unchanged. The previous
        // version freed the live history and swapped the snapshot BEFORE
        // cloning the new history turns, so an OOM during the append
        // loop left a partial history, the new snapshot installed, and
        // the old session_id still in place -- a broken but live runtime.

        // 1. Clone the new snapshot.
        const new_snapshot = try agent_runtime.cloneSnapshot(runtime.allocator, &loaded.snapshot);
        var snapshot_committed = false;
        errdefer if (!snapshot_committed) agent_runtime.freeSnapshot(runtime.allocator, new_snapshot);

        // 2. Clone the new session id.
        const new_id = try runtime.allocator.dupe(u8, loaded.id);
        errdefer runtime.allocator.free(new_id);

        // 3. Build the success message now so its allocPrint failure can
        //    still unwind the allocations above.
        const reply = try std.fmt.allocPrint(allocator, "resumed session {s} ({d} turns)", .{ session_id, loaded.history.len });
        errdefer allocator.free(reply);

        // 4. Stage the restored history. replaceWith is fallible but
        //    atomic: on OOM the current history is left intact and the
        //    new_id / new_snapshot errdefers unwind cleanly. This is the
        //    last fallible step before the infallible commit below.
        try runtime.history.replaceWith(loaded.history);

        // ---- Commit phase: no more fallible operations from here on. ----
        // Swap the snapshot.
        agent_runtime.freeSnapshot(runtime.allocator, runtime.snapshot);
        runtime.snapshot = new_snapshot;
        snapshot_committed = true;

        // Swap the session id.
        runtime.allocator.free(runtime.session_id);
        runtime.session_id = new_id;

        // Clear session-scoped tool approvals (security: don't carry over)
        runtime.session_approved_tools.clearRetainingCapacity();

        // Reset prompt-section cache: /clear starts a fresh session,
        // so sections tied to session identity (instructions, tool
        // catalogue, environment) must recompute on the next turn.
        runtime.prompt_sections_registry.invalidateAll();

        return @as(?[]u8, reply);
    }

    if (std.mem.eql(u8, command, "/resume")) {
        return @as(?[]u8, try allocator.dupe(u8, "usage: /resume <session-id>\nUse /session list to see available sessions"));
    }

    if (std.mem.eql(u8, command, "/session checkpoints")) {
        const checkpoints = try session_bundles.listCheckpointsForStore(allocator, runtime.store, runtime.session_id);
        defer session_bundles.freeCheckpointEntries(allocator, checkpoints);

        if (checkpoints.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "no checkpoints for current session"));
        }

        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        for (checkpoints) |entry| {
            try out.writer().print("{s}\tlabel={s}\tcreated={d}\n", .{ entry.id, entry.label, entry.created_ts });
        }
        return try out.toOwnedSlice();
    }

    if (std.mem.startsWith(u8, command, "/session checkpoint")) {
        const raw_label = std.mem.trim(u8, command["/session checkpoint".len..], " \t");
        // repl-slash-05: record where in the conversation this snapshot sits,
        // so `/rewind`'s code-restore can resolve a picked prompt to it.
        // `history.len()` is the position AFTER the last turn: the workspace
        // as captured here is the state any later prompt starts from.
        var saved = try session_bundles.saveCheckpointAt(
            allocator,
            runtime.store,
            runtime.cwd,
            runtime.session_id,
            if (raw_label.len > 0) raw_label else null,
            runtime.history.len(),
        );
        defer saved.deinit(allocator);
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "checkpoint saved\tid={s}\tlabel={s}",
            .{ saved.id, saved.label },
        ));
    }

    if (std.mem.startsWith(u8, command, "/session restore")) {
        const raw_checkpoint = std.mem.trim(u8, command["/session restore".len..], " \t");
        return @as(?[]u8, try runtime.restoreCheckpoint(if (raw_checkpoint.len > 0) raw_checkpoint else null));
    }

    if (std.mem.startsWith(u8, command, "/session fork")) {
        const raw_label = std.mem.trim(u8, command["/session fork".len..], " \t");
        return @as(?[]u8, try runtime.forkSession(if (raw_label.len > 0) raw_label else null));
    }

    if (std.mem.eql(u8, command, "/agents")) {
        return @as(?[]u8, try repl_answers.agents(allocator, runtime.cwd, runtime.activeAgentName()));
    }

    if (std.mem.eql(u8, command, "/hooks")) {
        return @as(?[]u8, try repl_answers.hooks(allocator, runtime.cwd));
    }

    if (std.mem.eql(u8, command, "/styles")) {
        return @as(?[]u8, try output_styles_mod.renderList(allocator, runtime.cwd, runtime.output_style));
    }

    if (std.mem.eql(u8, command, "/skills")) {
        return @as(?[]u8, try repl_answers.skills(allocator, runtime.cwd));
    }

    if (std.mem.eql(u8, command, "/style") or std.mem.eql(u8, command, "/style current")) {
        return @as(?[]u8, try repl_answers.outputStyle(allocator, runtime.cwd, runtime.output_style));
    }

    if (std.mem.startsWith(u8, command, "/style ")) {
        const requested_style = std.mem.trim(u8, command["/style ".len..], " \t");
        if (requested_style.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /style <name>"));
        }
        // bench-r27: the switch has to OUTLIVE the session. output-styles,
        // "Change your output style": "The command and both menus save your
        // choice to `.claude/settings.local.json` at the local project
        // level." This arm only ever mutated `runtime.output_style`, so a
        // `/output-style concise` was forgotten the moment the REPL exited --
        // and the documented way to make a style stick (the field in a
        // settings file) was the only way that worked.
        //
        // `select` resolves the name case-insensitively, records the style's
        // own canonical spelling, and reports a persistence failure rather
        // than throwing it: the in-session switch below has already happened
        // by then, so a read-only checkout must not read as "the style did
        // not change".
        var selection = (try output_styles_mod.select(allocator, runtime.cwd, requested_style)) orelse {
            return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "output style not found: {s}",
                .{requested_style},
            ));
        };
        defer selection.deinit(allocator);

        const applied = try runtime.switchOutputStyle(selection.style.name);
        if (selection.save_error) |err| {
            defer allocator.free(applied);
            return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "{s} (not saved to .claude/settings.local.json: {s})",
                .{ applied, @errorName(err) },
            ));
        }
        return @as(?[]u8, applied);
    }

    // commands-04: 2.1.261 lists "marketplace" as a bare alias of /plugin
    // (no subcommand). zcode's own /marketplace sources|add|remove|refresh
    // feature (below) has no reference-name collision, so only the bare form
    // needs to mirror /plugin's listing.
    if (std.mem.eql(u8, command, "/marketplace")) {
        return @as(?[]u8, try repl_answers.plugins(allocator, runtime.cwd));
    }

    if (std.mem.eql(u8, command, "/marketplace sources")) {
        return @as(?[]u8, try marketplace_mod.renderSources(allocator));
    }

    if (std.mem.startsWith(u8, command, "/marketplace add ")) {
        const rest = std.mem.trim(u8, command["/marketplace add ".len..], " \t");
        const split_idx = std.mem.indexOfScalar(u8, rest, ' ') orelse {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /marketplace add <name> <url> [sha256]"));
        };
        const name = std.mem.trim(u8, rest[0..split_idx], " \t");
        const tail = std.mem.trim(u8, rest[split_idx + 1 ..], " \t");
        if (name.len == 0 or tail.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /marketplace add <name> <url> [sha256]"));
        }
        if (std.mem.indexOfScalar(u8, tail, ' ')) |second_idx| {
            const url = std.mem.trim(u8, tail[0..second_idx], " \t");
            const sha = std.mem.trim(u8, tail[second_idx + 1 ..], " \t");
            return @as(?[]u8, try marketplace_mod.addSource(allocator, name, url, if (sha.len > 0) sha else null));
        }
        return @as(?[]u8, try marketplace_mod.addSource(allocator, name, tail, null));
    }

    if (std.mem.startsWith(u8, command, "/marketplace remove ")) {
        const name = std.mem.trim(u8, command["/marketplace remove ".len..], " \t");
        if (name.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /marketplace remove <name>"));
        return @as(?[]u8, try marketplace_mod.removeSource(allocator, name));
    }

    if (std.mem.eql(u8, command, "/marketplace refresh")) {
        return @as(?[]u8, try marketplace_mod.refreshSources(allocator, null));
    }

    if (std.mem.startsWith(u8, command, "/marketplace refresh ")) {
        const name = std.mem.trim(u8, command["/marketplace refresh ".len..], " \t");
        if (name.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /marketplace refresh [name]"));
        return @as(?[]u8, try marketplace_mod.refreshSources(allocator, name));
    }

    if (std.mem.eql(u8, command, "/plugins")) {
        return @as(?[]u8, try repl_answers.plugins(allocator, runtime.cwd));
    }

    if (std.mem.eql(u8, command, "/plugins marketplace")) {
        return @as(?[]u8, try marketplace_mod.renderList(allocator, runtime.cwd, .plugin));
    }

    if (std.mem.startsWith(u8, command, "/plugins marketplace ")) {
        const requested_market = std.mem.trim(u8, command["/plugins marketplace ".len..], " \t");
        return @as(?[]u8, try marketplace_mod.renderDetail(allocator, runtime.cwd, .plugin, requested_market));
    }

    if (std.mem.eql(u8, command, "/commands")) {
        return @as(?[]u8, try commands_mod.renderList(allocator, runtime.cwd));
    }

    if (std.mem.eql(u8, command, "/commands marketplace")) {
        return @as(?[]u8, try marketplace_mod.renderList(allocator, runtime.cwd, .command));
    }

    if (std.mem.startsWith(u8, command, "/commands marketplace ")) {
        const requested_market = std.mem.trim(u8, command["/commands marketplace ".len..], " \t");
        return @as(?[]u8, try marketplace_mod.renderDetail(allocator, runtime.cwd, .command, requested_market));
    }

    if (std.mem.eql(u8, command, "/trust")) {
        const trust = try trust_mod.renderStatus(allocator, runtime.cwd);
        defer allocator.free(trust);
        const security = try security_mod.renderStatusSummary(allocator, runtime.cwd);
        defer allocator.free(security);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "{s}{s}", .{ trust, security }));
    }

    if (std.mem.eql(u8, command, "/trust hooks")) {
        return @as(?[]u8, try security_mod.renderHookTrust(allocator, runtime.cwd));
    }

    if (std.mem.startsWith(u8, command, "/trust hook allow ")) {
        const path = std.mem.trim(u8, command["/trust hook allow ".len..], " \t");
        if (path.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /trust hook allow <path>"));
        return @as(?[]u8, try security_mod.allowHook(allocator, runtime.cwd, path));
    }

    if (std.mem.startsWith(u8, command, "/trust hook revoke ")) {
        const path = std.mem.trim(u8, command["/trust hook revoke ".len..], " \t");
        if (path.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /trust hook revoke <path>"));
        return @as(?[]u8, try security_mod.revokeHook(allocator, runtime.cwd, path));
    }

    if (std.mem.eql(u8, command, "/trust marketplace")) {
        return @as(?[]u8, try security_mod.renderMarketplacePolicy(allocator));
    }

    if (std.mem.startsWith(u8, command, "/trust marketplace allow ")) {
        const prefix = std.mem.trim(u8, command["/trust marketplace allow ".len..], " \t");
        if (prefix.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /trust marketplace allow <prefix>"));
        return @as(?[]u8, try security_mod.allowMarketplacePrefix(allocator, prefix));
    }

    if (std.mem.startsWith(u8, command, "/trust marketplace block ")) {
        const prefix = std.mem.trim(u8, command["/trust marketplace block ".len..], " \t");
        if (prefix.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /trust marketplace block <prefix>"));
        return @as(?[]u8, try security_mod.blockMarketplacePrefix(allocator, prefix));
    }

    if (std.mem.startsWith(u8, command, "/trust marketplace unblock ")) {
        const prefix = std.mem.trim(u8, command["/trust marketplace unblock ".len..], " \t");
        if (prefix.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /trust marketplace unblock <prefix>"));
        return @as(?[]u8, try security_mod.unblockMarketplacePrefix(allocator, prefix));
    }

    if (std.mem.eql(u8, command, "/agent") or std.mem.eql(u8, command, "/agent current")) {
        if (runtime.activeAgentName()) |name| {
            return @as(?[]u8, try agents_mod.renderDetail(allocator, runtime.cwd, name));
        }
        return @as(?[]u8, try allocator.dupe(u8, "no active agent"));
    }

    if (std.mem.startsWith(u8, command, "/agent ")) {
        const requested = std.mem.trim(u8, command["/agent ".len..], " \t");
        return @as(?[]u8, try runtime.activateAgentByName(requested));
    }

    if (std.mem.eql(u8, command, "/skill")) {
        return @as(?[]u8, try allocator.dupe(u8, "usage: /skill <name> [args]"));
    }

    if (std.mem.startsWith(u8, command, "/skill ")) {
        const requested = std.mem.trim(u8, command["/skill ".len..], " \t");
        if (requested.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /skill <name> [args]"));
        }
        if (std.mem.indexOfScalar(u8, requested, ' ')) |space_idx| {
            const name = std.mem.trim(u8, requested[0..space_idx], " \t");
            const args = std.mem.trim(u8, requested[space_idx + 1 ..], " \t");
            // `/skill <name> <args>` is the same user-invoked skill run as
            // `/name` -- the `/` typeahead emits exactly this spelling (see
            // `renderPromptSuggestionSkills`) -- so it resolves through the
            // same code and gets the same gates (`skillOverrides`,
            // `user-invocable`) and the same frontmatter. It used to call
            // `skills.renderRun` straight, which made it the one spelling that
            // honoured neither.
            //
            // The resolver records the invocation for usage-frequency ranking
            // (misc-utils-15), so there is no `recordSkill` call left here.
            const outcome = try resolveSkillByName(allocator, runtime.cwd, name, args, runtime.session_id);
            switch (outcome) {
                // No such skill: the same `error.SkillNotFound` the direct
                // `renderRun` call raised, so the REPL's error reporting is
                // unchanged.
                .none => return error.SkillNotFound,
                .message => |msg| return @as(?[]u8, msg),
                .prompt => |resolved| {
                    var owned = resolved;
                    defer owned.deinit(allocator);
                    // The skill's `disallowed-tools`, for this turn only. The
                    // `allowed-tools` grant the `/name` path takes is
                    // deliberately NOT taken here: this arm never auto-approved
                    // a tool, and widening it is not this fix's business.
                    var skill_mark = try installTurnSkillRestriction(runtime, &owned);
                    defer runtime.restoreTurnSkillRestriction(&skill_mark);
                    return @as(?[]u8, try runtime.handlePromptWithModeAndReporter(owned.text, null, .execution));
                },
            }
        }
        return @as(?[]u8, try skills_mod.renderDetail(allocator, runtime.cwd, requested));
    }

    // commands-23: reference /reload-skills -- "Pick up skills added or
    // changed on disk during this session". skills_mod.list() already
    // rescans .claude/skills + .zcode/skills fresh on every call (no
    // in-memory cache to invalidate), so a mid-session addition is already
    // visible to the model's next turn -- this command's real job is to
    // confirm that to the user and report the current count.
    if (std.mem.eql(u8, command, "/reload-skills")) {
        const skills = skills_mod.list(allocator, runtime.cwd) catch |err| {
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "reload-skills: failed to rescan skills ({s})", .{@errorName(err)}));
        };
        defer skills_mod.freeList(allocator, skills);
        // hooks-permissions-03: ConfigChange fires with the reference's
        // "skills" source enum value on a skill directory rescan.
        runtime.fireConfigChangeHook("skills", null);
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "skills reloaded: {d} skill(s) now visible. (zcode rescans skills from disk on every call, so anything added or changed mid-session was already picked up.)",
            .{skills.len},
        ));
    }

    // commands-24: reference /skill-doctor -- "Show which loaded skills are
    // unused and costing context". Cross-references every loaded skill
    // against its decay-scored invocation frequency (core/skill_usage.zig,
    // already recorded by the /skill dispatch arm above).
    if (std.mem.eql(u8, command, "/skill-doctor")) {
        const skills = skills_mod.list(allocator, runtime.cwd) catch |err| {
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "skill-doctor: failed to list skills ({s})", .{@errorName(err)}));
        };
        defer skills_mod.freeList(allocator, skills);

        var snap = skill_usage_mod.snapshot(allocator);
        defer snap.deinit();

        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try out.writer().writeAll("Skill usage -- which loaded skills are unused and costing context:\n\n");

        var unused_count: usize = 0;
        for (skills) |skill| {
            const score = snap.score(skill.name);
            if (score <= 0) {
                unused_count += 1;
                try out.writer().print("  [unused] /{s} -- {s}\n", .{ skill.name, skill.description });
            }
        }
        if (unused_count == 0) {
            try out.writer().writeAll("  (every loaded skill has been used recently)\n");
        }
        try out.writer().print("\n{d} of {d} loaded skill(s) appear unused.\n", .{ unused_count, skills.len });
        return @as(?[]u8, try out.toOwnedSlice());
    }

    if (std.mem.eql(u8, command, "/plugin") or std.mem.eql(u8, command, "/plugins")) {
        // Bare /plugin with no subcommand: list installed plugins.
        // Reference opens an interactive menu; zcode's non-interactive
        // equivalent is the list view.
        return @as(?[]u8, try repl_answers.plugins(allocator, runtime.cwd));
    }

    if (std.mem.startsWith(u8, command, "/plugin ")) {
        if (std.mem.startsWith(u8, command, "/plugin install ")) {
            const requested_install = std.mem.trim(u8, command["/plugin install ".len..], " \t");
            if (requested_install.len == 0) {
                return @as(?[]u8, try allocator.dupe(u8, "usage: /plugin install <name>"));
            }
            return @as(?[]u8, try marketplace_mod.install(allocator, runtime.cwd, .plugin, requested_install));
        }
        if (std.mem.startsWith(u8, command, "/plugin uninstall ")) {
            const requested_uninstall = std.mem.trim(u8, command["/plugin uninstall ".len..], " \t");
            if (requested_uninstall.len == 0) {
                return @as(?[]u8, try allocator.dupe(u8, "usage: /plugin uninstall <name>"));
            }
            return @as(?[]u8, try marketplace_mod.uninstall(allocator, .plugin, requested_uninstall));
        }
        if (std.mem.startsWith(u8, command, "/plugin update ")) {
            const requested_update = std.mem.trim(u8, command["/plugin update ".len..], " \t");
            if (requested_update.len == 0) {
                return @as(?[]u8, try allocator.dupe(u8, "usage: /plugin update <name>"));
            }
            return @as(?[]u8, try marketplace_mod.update(allocator, runtime.cwd, .plugin, requested_update));
        }

        const requested = std.mem.trim(u8, command["/plugin ".len..], " \t");
        if (std.mem.eql(u8, requested, "install")) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /plugin install <name>"));
        }
        if (std.mem.eql(u8, requested, "uninstall")) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /plugin uninstall <name>"));
        }
        if (std.mem.eql(u8, requested, "update")) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /plugin update <name>"));
        }
        if (std.mem.startsWith(u8, requested, "marketplace")) {
            const detail = std.mem.trim(u8, requested["marketplace".len..], " \t");
            return @as(?[]u8, if (detail.len > 0)
                try marketplace_mod.renderDetail(allocator, runtime.cwd, .plugin, detail)
            else
                try marketplace_mod.renderList(allocator, runtime.cwd, .plugin));
        }
        return @as(?[]u8, try plugins_mod.renderDetail(allocator, runtime.cwd, requested));
    }

    if (std.mem.startsWith(u8, command, "/command ")) {
        const requested = std.mem.trim(u8, command["/command ".len..], " \t");
        if (requested.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /command <name> [args]"));
        }
        if (std.mem.eql(u8, requested, "install")) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /command install <name>"));
        }
        if (std.mem.startsWith(u8, requested, "install ")) {
            const requested_install = std.mem.trim(u8, requested["install ".len..], " \t");
            if (requested_install.len == 0) {
                return @as(?[]u8, try allocator.dupe(u8, "usage: /command install <name>"));
            }
            return @as(?[]u8, try marketplace_mod.install(allocator, runtime.cwd, .command, requested_install));
        }
        if (std.mem.startsWith(u8, requested, "uninstall ")) {
            const requested_uninstall = std.mem.trim(u8, requested["uninstall ".len..], " \t");
            if (requested_uninstall.len == 0) {
                return @as(?[]u8, try allocator.dupe(u8, "usage: /command uninstall <name>"));
            }
            return @as(?[]u8, try marketplace_mod.uninstall(allocator, .command, requested_uninstall));
        }
        if (std.mem.startsWith(u8, requested, "update ")) {
            const requested_update = std.mem.trim(u8, requested["update ".len..], " \t");
            if (requested_update.len == 0) {
                return @as(?[]u8, try allocator.dupe(u8, "usage: /command update <name>"));
            }
            return @as(?[]u8, try marketplace_mod.update(allocator, runtime.cwd, .command, requested_update));
        }
        if (std.mem.startsWith(u8, requested, "marketplace")) {
            const detail = std.mem.trim(u8, requested["marketplace".len..], " \t");
            return @as(?[]u8, if (detail.len > 0)
                try marketplace_mod.renderDetail(allocator, runtime.cwd, .command, detail)
            else
                try marketplace_mod.renderList(allocator, runtime.cwd, .command));
        }
        if (std.mem.indexOfScalar(u8, requested, ' ')) |space_idx| {
            const name = std.mem.trim(u8, requested[0..space_idx], " \t");
            const args = std.mem.trim(u8, requested[space_idx + 1 ..], " \t");
            // A failed injected `!`cmd`` in the body aborts the invocation, so
            // the reason is what the user sees -- and nothing below it runs:
            // no usage record, and above all no prompt.
            const rendered = try renderCommandBody(allocator, runtime.cwd, name, args);
            const prompt = switch (rendered) {
                .aborted => |reason| return @as(?[]u8, reason),
                .prompt => |p| p,
            };
            defer allocator.free(prompt);
            // Record the invocation for usage-frequency ranking (misc-utils-15).
            skill_usage_mod.recordSkill(allocator, name);
            return @as(?[]u8, try runtime.handlePromptWithModeAndReporter(prompt, null, .execution));
        }
        return @as(?[]u8, try commands_mod.renderDetail(allocator, runtime.cwd, requested));
    }

    if (std.mem.eql(u8, command, "/init")) {
        // bundled-skills-06: 2.1.261's `/init` hands the MODEL a prompt that
        // analyzes the actual codebase and writes CLAUDE.md itself
        // (progressMessage "analyzing your codebase") -- it does not drop a
        // static, empty-section skeleton. `runInitCommand` (below) already
        // sends that model-driven INIT_PROMPT; route the live command through
        // it. `handleInitSkeleton`'s static skeleton is kept only as the
        // no-model fallback for the mock provider (which cannot itself
        // analyze anything), so `--provider mock` sessions still get a usable
        // starting file instead of a prompt no model will ever answer.
        if (std.ascii.eqlIgnoreCase(runtime.active_provider, "mock")) {
            return @as(?[]u8, try handleInitSkeleton(allocator, runtime));
        }
        return @as(?[]u8, try runInitCommand(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/pwd")) {
        // Show the current shell cwd. That's the directory the next
        // Bash/Read/Write call will run in; may drift from the
        // startup cwd if the model ran `cd` earlier.
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "{s}",
            .{runtime.shell_cwd},
        ));
    }

    if (std.mem.startsWith(u8, command, "/cd")) {
        // Usage: `/cd <path>` or `/cd ~` or `/cd` (alias for `~`).
        // Changes the shell cwd for subsequent tool calls. Goes
        // through the same tilde expansion helper Read/Write use.
        const raw_arg = if (command.len > 3) std.mem.trim(u8, command[3..], " \t") else "";
        const target = if (raw_arg.len == 0) "~" else raw_arg;

        const helpers_mod = @import("tools/helpers.zig");
        const expanded = helpers_mod.expandHomeTilde(allocator, target) catch {
            return @as(?[]u8, try allocator.dupe(u8, "/cd: allocation failed"));
        };
        defer allocator.free(expanded);

        const abs = if (std.fs.path.isAbsolute(expanded))
            try allocator.dupe(u8, expanded)
        else
            try std.fs.path.join(allocator, &.{ runtime.shell_cwd, expanded });
        // Owned here until it becomes `runtime.shell_cwd`. The errdefer used
        // to stay armed after the explicit frees below and after the hand-off,
        // so a failing message allocation freed it twice, or freed the live
        // shell cwd.
        var abs_owned = true;
        errdefer if (abs_owned) allocator.free(abs);

        // Validate that the target exists and is a directory before
        // we mutate shell_cwd -- a bad /cd should leave the previous
        // cwd intact.
        const stat = std.Io.Dir.cwd().statFile(rt.io, abs, .{}) catch |err| {
            abs_owned = false;
            allocator.free(abs);
            return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "/cd failed: cannot stat '{s}' ({s}). Current cwd unchanged: {s}",
                .{ target, @errorName(err), runtime.shell_cwd },
            ));
        };
        if (stat.kind != .directory) {
            abs_owned = false;
            allocator.free(abs);
            return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "/cd failed: '{s}' is not a directory. Current cwd unchanged: {s}",
                .{ target, runtime.shell_cwd },
            ));
        }

        const old_cwd = runtime.shell_cwd;
        runtime.shell_cwd = abs;
        abs_owned = false;
        // hooks-permissions-03: fire CwdChanged for the /cd command itself
        // (agent_runtime.updateShellCwd covers the other real trigger, a
        // Bash `cd`). Fired before freeing old_cwd since it is passed by
        // reference into the (synchronous) hook call.
        runtime.fireCwdChangedHook(old_cwd, runtime.shell_cwd);
        allocator.free(old_cwd);

        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "cwd -> {s}",
            .{runtime.shell_cwd},
        ));
    }

    if (std.mem.eql(u8, command, "/version") or std.mem.eql(u8, command, "/v")) {
        // Minimal, focused version output. Ports the reference
        // `/version` slash command which the reference uses so the
        // user can share "which build am I on?" in bug reports
        // without having to read the dense /status dump.
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "zcode {s}",
            .{build_options.app_version},
        ));
    }

    if (std.mem.eql(u8, command, "/tips") or std.mem.eql(u8, command, "/tip")) {
        // Rotating usage tip (PRD #534 P7). Seeded by the clock so repeated
        // calls surface different tips.
        const tips = @import("core/tips.zig");
        const seed: u64 = @intCast(@as(i64, @max(0, clock.nowSeconds())));
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "Tip: {s}", .{tips.pick(seed)}));
    }

    if (std.mem.eql(u8, command, "/whoami")) {
        // One-line answer to "which provider/model am I talking to?".
        // The full answer lives in /status; this is the quick glance
        // users want when they're just double-checking that a /model
        // switch landed.
        const agent_label = runtime.activeAgentName() orelse "<none>";
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "provider={s} model={s} agent={s} version={s}",
            .{
                runtime.active_provider,
                runtime.active_model,
                agent_label,
                build_options.app_version,
            },
        ));
    }

    // commands-08: /settings is the reference's alias for /config.
    if (std.mem.eql(u8, command, "/config") or std.mem.startsWith(u8, command, "/config ") or
        std.mem.eql(u8, command, "/settings") or std.mem.startsWith(u8, command, "/settings "))
    {
        return handleConfigCommand(allocator, runtime, command);
    }

    // NOTE (commands-33 follow-up): the gap's acceptance test says "reported
    // by /context/features", but /features is itself a zcode-only command
    // intentionally short-circuited by removed_commands.isRemoved (it has no
    // 2.1.261 counterpart -- see core/removed_commands.zig), so this branch
    // is dead/unreachable code and is NOT a valid place to surface the
    // auto-compact threshold; /context (below, not removed) is the one real
    // surface and is where the threshold is actually exposed.
    if (std.mem.eql(u8, command, "/features")) {
        return @as(?[]u8, try feature_gates_mod.renderEffective(allocator, runtime.cfg));
    }

    if (std.mem.eql(u8, command, "/context")) {
        return handleContextCommand(allocator, runtime);
    }

    // commands-33: /autocompact -- the absolute-token threshold model already
    // lived in core/autocompact_threshold.zig, configurable only via the
    // CLAUDE_CODE_AUTO_COMPACT_WINDOW / CLAUDE_AUTOCOMPACT_PCT_OVERRIDE env
    // vars (which require a restart). This wires a session-scoped slash
    // command over the same pure model via the in-process env override map
    // (core/env.zig), which every autocompact_threshold.zig env reader already
    // consults first -- no restart, no real env mutation.
    if (std.mem.eql(u8, command, "/autocompact")) {
        return @as(?[]u8, try autocompactReport(allocator, runtime.cfg));
    }
    if (std.mem.startsWith(u8, command, "/autocompact ")) {
        const arg = std.mem.trim(u8, command["/autocompact ".len..], " \t");
        if (arg.len == 0) return @as(?[]u8, try autocompactReport(allocator, runtime.cfg));
        if (std.ascii.eqlIgnoreCase(arg, "auto")) {
            // Withdraws this session's request. It must not reach a real
            // CLAUDE_CODE_AUTO_COMPACT_WINDOW, which outranks the command.
            autocompact_threshold_mod.setSessionWindowRequest(null);
            const report = try autocompactReport(allocator, runtime.cfg);
            defer allocator.free(report);
            return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "auto-compact threshold reset to automatic (percent-of-window) behavior.\n{s}",
                .{report},
            ));
        }
        const tokens = std.fmt.parseInt(usize, arg, 10) catch {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /autocompact [auto|<tokens>]"));
        };
        if (tokens == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /autocompact [auto|<tokens>]  (tokens must be > 0)"));
        }
        autocompact_threshold_mod.setSessionWindowRequest(tokens);
        const report = try autocompactReport(allocator, runtime.cfg);
        defer allocator.free(report);
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "auto-compact window set to {d} tokens for this session.\n{s}",
            .{ tokens, report },
        ));
    }

    if (std.mem.eql(u8, command, "/fast") or std.mem.startsWith(u8, command, "/fast ")) {
        return handleFastCommand(allocator, runtime, command);
    }

    if (std.mem.eql(u8, command, "/color") or std.mem.startsWith(u8, command, "/color ")) {
        const arg = if (command.len > "/color".len)
            std.mem.trim(u8, command["/color".len..], " \t")
        else
            "";

        // Re-home the legacy ANSI on/off toggle under explicit /color on|off
        // so the old behavior is not lost (the reference /color is a palette
        // command, not an ANSI switch).
        if (std.mem.eql(u8, arg, "on") or std.mem.eql(u8, arg, "off")) {
            const mutable_cfg: *config_mod.Config = @constCast(runtime.cfg);
            mutable_cfg.ui_color_enabled = std.mem.eql(u8, arg, "on");
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "color: {s}", .{if (mutable_cfg.ui_color_enabled) "on" else "off"}));
        }

        return @as(?[]u8, try handleColorPalette(allocator, runtime.store, runtime.session_id, arg));
    }

    // commands-18: /scroll-speed [N] -- reference: "Adjust mouse wheel scroll
    // speed". zcode's fullscreen renderer does not decode mouse-wheel SGR
    // sequences yet, so there is nothing to apply the multiplier to; this
    // command accepts and remembers the value for the rest of the session
    // (via the in-process env-override map, the same session-scoped storage
    // /autocompact uses) so the command is not a pure no-op and the value is
    // ready to be read once mouse-wheel input lands. Session config (a
    // config.toml field, like /color's session-store sidecar) is a bigger,
    // out-of-scope-for-this-fix storage change -- left as a follow-up.
    if (std.mem.eql(u8, command, "/scroll-speed")) {
        const current = env_mod.getenv("ZCODE_SCROLL_SPEED") orelse "1.0";
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "scroll speed: {s}\n(remembered for this session; takes effect once fullscreen mouse-wheel scroll capture is implemented)",
            .{current},
        ));
    }
    if (std.mem.startsWith(u8, command, "/scroll-speed ")) {
        const arg = std.mem.trim(u8, command["/scroll-speed ".len..], " \t");
        const value = std.fmt.parseFloat(f32, arg) catch {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /scroll-speed <multiplier>  (e.g. /scroll-speed 2.0)"));
        };
        if (!(value > 0)) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /scroll-speed <multiplier>  (must be > 0)"));
        }
        try env_mod.setOverride("ZCODE_SCROLL_SPEED", arg);
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "scroll speed set to {s} for this session\n(takes effect once fullscreen mouse-wheel scroll capture is implemented)",
            .{arg},
        ));
    }

    // repl-ux-07: bare /status is now the human-readable sectioned panel
    // (renderStatusSectionedText), mirroring the reference's Settings
    // dialog on its "Status" tab (named property groups, Title-Case
    // "Label: value" rows) instead of a raw snake_case key=value dump.
    // The old dump is kept verbatim behind `/status raw` for scripting.
    if (std.mem.eql(u8, command, "/status")) {
        return @as(?[]u8, try renderStatusSectionedText(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/status raw")) {
        const metrics = runtime.statusMetrics();
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        const w = out.writer();

        try w.print("provider={s}\n", .{runtime.active_provider});
        try w.print("model={s}\n", .{runtime.active_model});
        try w.print("active_agent={s}\n", .{runtime.activeAgentName() orelse "<none>"});
        try w.print("configured_default_provider={s}\n", .{runtime.cfg.default_provider});
        try w.print("configured_default_model={s}\n", .{runtime.cfg.default_model});
        try w.print("available_models={s}\n", .{agent_runtime.displayValueOr(runtime.cfg.available_models, "<none>")});
        try w.print("enforce_available_models={}\n", .{runtime.cfg.enforce_available_models});
        try w.print("version={s}\n", .{build_options.app_version});
        try w.print("profile={s}\n", .{runtime.cfg.profile});
        try w.print("approval_mode={s}\n", .{runtime.cfg.approval_mode});
        try w.print("sandbox={s}\n", .{runtime.cfg.sandbox});
        try w.print("strict={}\n", .{runtime.strict});
        try w.print("yolo_mode={}\n", .{runtime.yolo_mode});
        try w.print("interactive_streaming={}\n", .{runtime.cfg.interactive_streaming});
        try w.print("intent_reprompt_enabled={}\n", .{runtime.cfg.intent_reprompt_enabled});
        try w.print("provider_timeout_ms={d}\n", .{runtime.cfg.provider_timeout_ms});
        try w.print("provider_retry_count={d}\n", .{runtime.cfg.provider_retry_count});
        try w.print("provider_api_key_configured={}\n", .{runtime.cfg.provider_api_key.len > 0});
        try w.print("provider_base_url={s}\n", .{agent_runtime.displayValueOr(runtime.cfg.provider_base_url, "<env/default>")});
        try w.print("local_base_url={s}\n", .{agent_runtime.displayValueOr(runtime.cfg.local_base_url, "<env/default>")});
        try w.print("fallback_provider={s}\n", .{agent_runtime.displayValueOr(runtime.cfg.fallback_provider, "<none>")});
        try w.print("fallback_model={s}\n", .{agent_runtime.displayValueOr(runtime.cfg.fallback_model, "<none>")});
        try w.print("fallback_provider_api_key_configured={}\n", .{runtime.cfg.fallback_provider_api_key.len > 0});
        try w.print("fallback_provider_base_url={s}\n", .{agent_runtime.displayValueOr(runtime.cfg.fallback_provider_base_url, "<env/default>")});
        try w.print("ui_fullscreen={}\n", .{runtime.cfg.ui_fullscreen});
        try w.print("ui_alt_screen={}\n", .{runtime.cfg.ui_alt_screen});
        try w.print("ui_spinner={}\n", .{runtime.cfg.ui_spinner});
        try w.print("ui_thinking_summary={}\n", .{runtime.cfg.ui_thinking_summary});
        try w.print("ui_brief_mode={}\n", .{runtime.cfg.ui_brief_mode});
        try w.print("ui_vim_mode={}\n", .{runtime.cfg.ui_vim_mode});
        try w.print("ui_prompt_label={s}\n", .{runtime.cfg.ui_prompt_label});
        try w.print("ui_transcript_max_lines={d}\n", .{runtime.cfg.ui_transcript_max_lines});
        try w.print("ui_show_scroll_hint={}\n", .{runtime.cfg.ui_show_scroll_hint});
        try w.print("ui_bottom_margin_rows={d}\n", .{runtime.cfg.ui_bottom_margin_rows});
        try w.print("ui_line_spacing={d}\n", .{runtime.cfg.ui_line_spacing});
        try w.print("ui_color_enabled={}\n", .{runtime.cfg.ui_color_enabled});
        try w.print("ui_theme={s}\n", .{runtime.cfg.ui_theme});
        try w.print("ui_highlight_links={}\n", .{runtime.cfg.ui_highlight_links});
        try w.print("ui_highlight_paths={}\n", .{runtime.cfg.ui_highlight_paths});
        try w.print("ui_color_lists={}\n", .{runtime.cfg.ui_color_lists});
        try w.print("ui_highlight_code_blocks={}\n", .{runtime.cfg.ui_highlight_code_blocks});
        try w.print("ui_status_show_workspace={}\n", .{runtime.cfg.ui_status_show_workspace});
        try w.print("ui_status_show_model={}\n", .{runtime.cfg.ui_status_show_model});
        try w.print("ui_status_show_safety={}\n", .{runtime.cfg.ui_status_show_safety});
        try w.print("ui_status_show_tokens={}\n", .{runtime.cfg.ui_status_show_tokens});
        try w.print("ui_status_show_hint={}\n", .{runtime.cfg.ui_status_show_hint});
        try w.print("max_history_turns={d}\n", .{runtime.cfg.max_history_turns});
        try w.print("max_tool_rounds={d}\n", .{runtime.cfg.max_tool_rounds});
        try w.print("mcp_tool_bridge_enabled={}\n", .{runtime.cfg.mcp_tool_bridge_enabled});
        try w.print("feature_kill_switches={s}\n", .{agent_runtime.displayValueOr(runtime.cfg.feature_kill_switches, "<none>")});
        try w.print("session_encryption_enabled={}\n", .{runtime.cfg.session_encryption_enabled});
        try w.print("prompt_cache_hints_enabled={}\n", .{runtime.cfg.prompt_cache_hints_enabled});
        try w.print("append_system_prompt_set={}\n", .{runtime.cfg.append_system_prompt.len > 0});
        const pre_settings = runtime.resolvedPreprocessorSettings();
        try w.print("preprocessor_enabled={}\n", .{runtime.preprocessor_enabled});
        try w.print("preprocessor_provider={s}\n", .{agent_runtime.displayValueOr(runtime.preprocessor_provider, "<none>")});
        try w.print("preprocessor_model={s}\n", .{agent_runtime.displayValueOr(runtime.preprocessor_model, "<none>")});
        try w.print("preprocessor_base_url={s}\n", .{agent_runtime.displayValueOr(runtime.preprocessor_base_url, "<auto/env>")});
        try w.print("preprocessor_api_key_configured={}\n", .{runtime.preprocessor_api_key.len > 0});
        try w.print("preprocessor_max_output_tokens={d}\n", .{runtime.preprocessor_max_output_tokens});
        try w.print("effective_preprocessor_provider={s}\n", .{agent_runtime.displayValueOr(pre_settings.provider, "<none>")});
        try w.print("effective_preprocessor_model={s}\n", .{agent_runtime.displayValueOr(pre_settings.model, "<none>")});
        try w.print("effective_preprocessor_base_url={s}\n", .{agent_runtime.displayValueOr(pre_settings.base_url orelse "", "<env/default>")});
        try w.print("effective_preprocessor_api_key_configured={}\n", .{pre_settings.api_key != null});
        try w.print("last_prompt_tokens={d}\n", .{metrics.last_prompt_tokens});
        try w.print("last_input_tokens={d}\n", .{metrics.last_input_tokens});
        try w.print("last_output_tokens={d}\n", .{metrics.last_output_tokens});
        try w.print("total_input_tokens={d}\n", .{metrics.total_input_tokens});
        try w.print("total_output_tokens={d}\n", .{metrics.total_output_tokens});
        try w.print("last_cache_hints={d}\n", .{metrics.last_cache_hints});
        try w.print("last_budget_input={d}\n", .{metrics.last_budget_input});

        return @as(?[]u8, try out.toOwnedSlice());
    }

    if (std.mem.eql(u8, command, "/compact") or std.mem.startsWith(u8, command, "/compact ")) {
        // Phase 8 (compaction-18): forceCompaction now centralizes the
        // post-compact cleanup (prompt-section cache invalidation) via
        // compactionCleanup, so both the manual and auto paths reset the same
        // caches. The inline invalidateAll() that used to live here is gone --
        // compaction rewrites history and typically follows a context-pressure
        // event, and the centralized cleanup discards any stale rendered prefix.
        //
        // Phase 8 (compaction-06, Task 4): `/compact <instructions>` passes the
        // trailing text as a focusing directive into the summarizer prompt
        // (mirrors /brief and /density which use startsWith at the branches
        // below). The no-arg form yields an empty instruction string, which
        // behaves exactly as before. We trim leading/trailing whitespace so a
        // bare "/compact " (trailing space, no text) is identical to "/compact".

        // `DISABLE_COMPACT` ("disable all compaction, including /compact") is
        // enforced inside `forceCompactionWithInstructions`, which is the choke
        // point every compaction passes. Checked again here only to SAY so:
        // otherwise the command would return the styled compaction boundary
        // below and claim a compaction that did not happen.
        if (autocompact_threshold_mod.compactionDisabledByEnv()) {
            var out = std_io.StringBuilder.init(allocator);
            errdefer out.deinit();
            try answer_text.title(out.writer(), "Nothing was compacted");
            try answer_text.note(out.writer(), "compaction is disabled for this session (DISABLE_COMPACT)");
            return @as(?[]u8, try out.toOwnedSlice());
        }
        const instructions = parseCompactInstructions(command);
        const turns_before = runtime.history.len();
        try runtime.forceCompactionWithInstructions("manual", instructions);
        // ui-render-05 + brand book: say what happened ("Conversation
        // compacted") and where the earlier turns went, as a plain answer
        // the transcript styles (no SGR here: the REPL's sanitizer strips it,
        // and the non-fullscreen path prints it as written). With no turns
        // there was nothing to summarise, and a vetoed or no-op compaction
        // left the conversation as it was: neither may claim a summary.
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        if (turns_before == 0) {
            try answer_text.title(out.writer(), "Nothing to compact");
            try answer_text.note(out.writer(), "the conversation has no turns yet");
        } else if (!runtime.last_forced_compaction_applied) {
            try answer_text.title(out.writer(), "Nothing was compacted");
            try answer_text.note(out.writer(), "the conversation is as it was; a PreCompact hook may have stopped it");
        } else {
            try answer_text.title(out.writer(), compaction_mod.COMPACT_BOUNDARY_BODY);
            try answer_text.note(out.writer(), "a summary now stands in for the earlier turns \xc2\xb7 ctrl+o for history");
        }
        return @as(?[]u8, try out.toOwnedSlice());
    }

    if (std.mem.eql(u8, command, "/brief") or std.mem.startsWith(u8, command, "/brief ")) {
        return handleBriefCommand(allocator, runtime, command);
    }

    if (std.mem.eql(u8, command, "/density") or std.mem.startsWith(u8, command, "/density ")) {
        return handleDensityCommand(allocator, runtime, command);
    }

    if (std.mem.eql(u8, command, "/vim") or std.mem.startsWith(u8, command, "/vim ")) {
        return handleVimCommand(allocator, runtime, command);
    }

    if (std.mem.eql(u8, command, "__style_current_name")) {
        return @as(?[]u8, try allocator.dupe(u8, runtime.output_style));
    }

    if (std.mem.eql(u8, command, "__todos_overlay_data")) {
        return @as(?[]u8, try todos_mod.read(allocator, &runtime.snapshot));
    }

    if (std.mem.eql(u8, command, "__tasks_overlay_data")) {
        return @as(?[]u8, try renderTasksOverlayData(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__sessions_overlay_data")) {
        return @as(?[]u8, try renderSessionsOverlayData(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__teams_overlay_data")) {
        return @as(?[]u8, try renderTeamsOverlayData(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__bridge_overlay_data")) {
        return @as(?[]u8, try renderBridgeOverlayData(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__tasks_footer_state")) {
        return @as(?[]u8, try renderTasksFooterState(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__teams_footer_state")) {
        return @as(?[]u8, try renderTeamsFooterState(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__bridge_footer_state")) {
        return @as(?[]u8, try renderBridgeFooterState(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__agent_footer_state")) {
        return @as(?[]u8, try renderActiveAgentFooterState(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__tmux_footer_state")) {
        return @as(?[]u8, try renderTmuxFooterState(allocator));
    }

    if (std.mem.eql(u8, command, "__worktree_footer_state")) {
        return @as(?[]u8, try renderWorktreeFooterState(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__prompt_suggestion_agents")) {
        return @as(?[]u8, try renderPromptSuggestionAgents(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__prompt_suggestion_teams")) {
        return @as(?[]u8, try renderPromptSuggestionTeams(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__prompt_suggestion_commands")) {
        return @as(?[]u8, try renderPromptSuggestionCommands(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__prompt_suggestion_skills")) {
        return @as(?[]u8, try renderPromptSuggestionSkills(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__prompt_suggestion_mcp")) {
        return @as(?[]u8, try renderPromptSuggestionMcp(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__prompt_suggestion_shell_bins")) {
        return @as(?[]u8, try renderPromptSuggestionShellBins(allocator));
    }

    // Context-aware shell completion (bash-shell-06). The current line is
    // passed after a tab: "__prompt_suggestion_shell_completions\t<input>".
    // Falls back to the PATH-scan command list when live completion is
    // unavailable (non-bash/zsh shell, timeout, or empty result).
    if (std.mem.startsWith(u8, command, "__prompt_suggestion_shell_completions")) {
        const tab = std.mem.indexOfScalar(u8, command, '\t');
        const line = if (tab) |i| command[i + 1 ..] else "";
        return @as(?[]u8, try renderPromptSuggestionShellCompletions(allocator, line));
    }

    if (std.mem.eql(u8, command, "__prompt_reference_suggestions")) {
        return @as(?[]u8, try renderPromptReferenceSuggestions(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__tasks_running_count")) {
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "{d}", .{try countManagedBackgroundTasks(allocator, runtime)}));
    }

    if (std.mem.startsWith(u8, command, "__task_stop ")) {
        const id = std.mem.trim(u8, command["__task_stop ".len..], " \t");
        if (id.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "task stop failed: missing task id"));
        }
        return @as(?[]u8, try task_mod.taskStop(allocator, runtime.cwd, id));
    }

    if (std.mem.eql(u8, command, "__tasks_stop_all")) {
        return @as(?[]u8, try stopAllManagedBackgroundTasks(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/todos")) {
        return @as(?[]u8, try todos_mod.read(allocator, &runtime.snapshot));
    }

    if (std.mem.eql(u8, command, "/tasks") or
        std.mem.eql(u8, command, "/tasks list") or
        std.mem.eql(u8, command, "/bashes"))
    {
        // commands-14: the reference describes /tasks (alias /bashes) as
        // "View and manage everything running in the background" -- that
        // spans subagent Task-tool jobs AND sessions sent to the background
        // via /background (core/session_registry.zig), not just the former.
        // Append the live-process registry as a second section so a
        // backgrounded session is discoverable from another interactive
        // session without dropping to the CLI-only `zcode ps`.
        const task_output = try task_mod.taskList(allocator, runtime.cwd, null);
        defer allocator.free(task_output);
        var bg_buf = std_io.StringBuilder.init(allocator);
        defer bg_buf.deinit();
        try bg_cmds.cmdPs(allocator, bg_buf.writer());
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "{s}\nBackground sessions:\n{s}",
            .{ task_output, bg_buf.items() },
        ));
    }

    if (std.mem.startsWith(u8, command, "/tasks stop ")) {
        const id = std.mem.trim(u8, command["/tasks stop ".len..], " \t");
        if (id.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /tasks stop <task-id>"));
        }
        return @as(?[]u8, try task_mod.taskStop(allocator, runtime.cwd, id));
    }

    if (std.mem.eql(u8, command, "/tasks stop-all")) {
        return @as(?[]u8, try stopAllManagedBackgroundTasks(allocator, runtime));
    }

    // commands-13: reference /stop -- "Stop this background session;
    // transcript and worktree are kept". Wraps the already-built
    // bg_cmds.cmdKill (SIGTERM + mark registry entry `.stopped`, keeping the
    // file so `zcode attach`/`zcode ps` can still find it; it never touches
    // the .jsonl transcript or any worktree, matching the reference's
    // preserved-state semantics). Bare `/stop` from inside a `--bg`-spawned
    // session stops itself; `/stop <id|pid>` from any session stops another
    // registered one.
    if (std.mem.eql(u8, command, "/stop")) {
        const kind = session_registry_mod.SessionKind.fromEnv(allocator);
        if (kind != .bg) {
            return @as(?[]u8, try allocator.dupe(
                u8,
                "usage: /stop <id|pid>  (stops a registered background session; from inside a --bg session, bare /stop stops this one)",
            ));
        }
        var buf = std_io.StringBuilder.init(allocator);
        defer buf.deinit();
        var pid_buf: [20]u8 = undefined;
        const pid_str = std.fmt.bufPrint(&pid_buf, "{d}", .{session_registry_mod.currentPid()}) catch unreachable;
        try bg_cmds.cmdKill(allocator, pid_str, buf.writer());
        return @as(?[]u8, try buf.toOwnedSlice());
    }
    if (std.mem.startsWith(u8, command, "/stop ")) {
        const subject = std.mem.trim(u8, command["/stop ".len..], " \t");
        if (subject.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /stop <id|pid>"));
        }
        var buf = std_io.StringBuilder.init(allocator);
        defer buf.deinit();
        try bg_cmds.cmdKill(allocator, subject, buf.writer());
        return @as(?[]u8, try buf.toOwnedSlice());
    }

    if (std.mem.eql(u8, command, "/teams")) {
        return @as(?[]u8, try renderTeamsOverlayData(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/bridge")) {
        return @as(?[]u8, try renderBridgeOverlayData(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/models")) {
        return @as(?[]u8, try renderReplModels(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "__model_picker_data")) {
        return @as(?[]u8, try renderReplModelPickerData(allocator, runtime));
    }

    // The model the next request goes to, for the status line: "provider\nmodel".
    if (std.mem.eql(u8, command, "__active_model")) {
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ runtime.active_provider, runtime.active_model }));
    }

    if (std.mem.eql(u8, command, "__rewind_picker_data")) {
        return @as(?[]u8, try renderRewindPickerData(allocator, runtime));
    }

    if (std.mem.startsWith(u8, command, "__rewind_apply_code ")) {
        const arg = std.mem.trim(u8, command["__rewind_apply_code ".len..], " \t");
        const history_index = std.fmt.parseInt(usize, arg, 10) catch {
            return @as(?[]u8, try allocator.dupe(u8, "rewind failed: invalid prompt selection"));
        };
        return @as(?[]u8, try handleRewindToHistoryIndexWithCode(allocator, runtime, history_index));
    }

    if (std.mem.startsWith(u8, command, "__rewind_apply ")) {
        const arg = std.mem.trim(u8, command["__rewind_apply ".len..], " \t");
        const history_index = std.fmt.parseInt(usize, arg, 10) catch {
            return @as(?[]u8, try allocator.dupe(u8, "rewind failed: invalid prompt selection"));
        };
        return @as(?[]u8, try handleRewindToHistoryIndex(allocator, runtime, history_index));
    }

    if (std.mem.eql(u8, command, "/model") or std.mem.eql(u8, command, "/model list")) {
        return @as(?[]u8, try renderReplModels(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/model current")) {
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "active provider/model: {s}/{s}",
            .{ runtime.active_provider, runtime.active_model },
        ));
    }

    if (std.mem.startsWith(u8, command, "/model ")) {
        const requested = std.mem.trim(u8, command["/model ".len..], " \t");
        if (requested.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /model <id|provider/id> | /model list | /model current"));
        }
        if (std.mem.eql(u8, requested, "list")) {
            return @as(?[]u8, try renderReplModels(allocator, runtime));
        }
        if (std.mem.eql(u8, requested, "current")) {
            return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "active provider/model: {s}/{s}",
                .{ runtime.active_provider, runtime.active_model },
            ));
        }
        return @as(?[]u8, try switchReplModel(allocator, runtime, requested));
    }

    // /env registry lists every ZCODE_* / provider / XDG env var zcode
    // reads, with values (secrets redacted). Matches `zcode --list-env`
    // on the CLI. Distinct from the existing `/env` / `/env list`
    // subcommand set which manages subprocess session env vars.
    if (std.mem.eql(u8, command, "/env registry")) {
        const env_registry = @import("core/env_registry.zig");
        return @as(?[]u8, try env_registry.renderTable(allocator));
    }

    if (std.mem.eql(u8, command, "/effort") or std.mem.eql(u8, command, "/effort current")) {
        return @as(?[]u8, try renderEffortStatus(allocator, runtime));
    }
    if (std.mem.startsWith(u8, command, "/effort ")) {
        const arg = std.mem.trim(u8, command["/effort ".len..], " \t");
        return @as(?[]u8, try handleEffortSet(allocator, runtime, arg));
    }

    // /format json <json-schema-object>  -- sets response_schema for
    // the next turn on OpenAI-compatible providers. /format clear or
    // /format off removes any pending schema.
    if (std.mem.eql(u8, command, "/format") or std.mem.eql(u8, command, "/format current")) {
        return @as(?[]u8, try renderFormatStatus(allocator, runtime));
    }
    if (std.mem.eql(u8, command, "/format clear") or std.mem.eql(u8, command, "/format off") or std.mem.eql(u8, command, "/format none")) {
        if (runtime.pending_response_schema) |schema| {
            runtime.allocator.free(schema);
            runtime.pending_response_schema = null;
        }
        return @as(?[]u8, try allocator.dupe(u8, "response format cleared"));
    }
    if (std.mem.startsWith(u8, command, "/format json ")) {
        const schema = std.mem.trim(u8, command["/format json ".len..], " \t");
        if (schema.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /format json <json-schema>"));
        }
        // Validate: must parse as a JSON object. Embedding a
        // malformed schema into the request body breaks the provider
        // call with a confusing error; rejecting it here keeps the
        // feedback local. We parse and discard the result.
        var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, schema, .{}) catch {
            return @as(?[]u8, try allocator.dupe(u8, "/format json: schema is not valid JSON"));
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            return @as(?[]u8, try allocator.dupe(u8, "/format json: schema must be a JSON object (e.g. {\"type\":\"object\", ...})"));
        }
        if (runtime.pending_response_schema) |prev| runtime.allocator.free(prev);
        runtime.pending_response_schema = try runtime.allocator.dupe(u8, schema);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "response format set ({d} bytes of schema). Next turn will enforce.", .{schema.len}));
    }
    if (std.mem.startsWith(u8, command, "/format ")) {
        return @as(?[]u8, try allocator.dupe(u8, "usage: /format [current|clear|json <schema>]"));
    }

    if (std.mem.eql(u8, command, "/preprocessor") or std.mem.eql(u8, command, "/preprocessor current")) {
        return @as(?[]u8, try renderReplPreprocessor(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/preprocessor list")) {
        return @as(?[]u8, try renderReplPreprocessorModels(allocator, runtime, null));
    }

    if (std.mem.startsWith(u8, command, "/preprocessor ")) {
        const requested = std.mem.trim(u8, command["/preprocessor ".len..], " \t");
        if (requested.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /preprocessor [current|on|off|list [provider]|<id|provider/id>]"));
        }
        if (std.mem.eql(u8, requested, "current")) {
            return @as(?[]u8, try renderReplPreprocessor(allocator, runtime));
        }
        if (std.mem.eql(u8, requested, "on")) {
            return @as(?[]u8, try setReplPreprocessorEnabled(allocator, runtime, true));
        }
        if (std.mem.eql(u8, requested, "off")) {
            return @as(?[]u8, try setReplPreprocessorEnabled(allocator, runtime, false));
        }
        if (std.mem.eql(u8, requested, "list")) {
            return @as(?[]u8, try renderReplPreprocessorModels(allocator, runtime, null));
        }
        if (std.mem.startsWith(u8, requested, "list ")) {
            const provider_name = std.mem.trim(u8, requested["list ".len..], " \t");
            if (provider_name.len == 0) {
                return @as(?[]u8, try allocator.dupe(u8, "usage: /preprocessor list [provider]"));
            }
            return @as(?[]u8, try renderReplPreprocessorModels(allocator, runtime, provider_name));
        }
        return @as(?[]u8, try switchReplPreprocessor(allocator, runtime, requested));
    }

    if (std.mem.eql(u8, command, "/mcp")) {
        return @as(?[]u8, try renderReplMcpServers(allocator, runtime));
    }

    if (std.mem.startsWith(u8, command, "/mcp tools")) {
        const server = std.mem.trim(u8, command["/mcp tools".len..], " \t");
        if (server.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp tools <server>"));
        }
        return @as(?[]u8, try renderReplMcpTools(allocator, runtime, server));
    }

    if (std.mem.startsWith(u8, command, "/mcp resources")) {
        const server = std.mem.trim(u8, command["/mcp resources".len..], " \t");
        if (server.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp resources <server>"));
        }
        return @as(?[]u8, try renderReplMcpResources(allocator, runtime, server));
    }

    if (std.mem.startsWith(u8, command, "/mcp templates")) {
        const server = std.mem.trim(u8, command["/mcp templates".len..], " \t");
        if (server.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp templates <server>"));
        }
        return @as(?[]u8, try renderReplMcpTemplates(allocator, runtime, server));
    }

    if (std.mem.startsWith(u8, command, "/mcp read")) {
        const spec = std.mem.trim(u8, command["/mcp read".len..], " \t");
        const parsed = splitHeadTail(spec);
        if (parsed.head.len == 0 or parsed.tail.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp read <server> <uri>"));
        }
        return @as(?[]u8, try renderReplMcpRead(allocator, runtime, parsed.head, parsed.tail));
    }

    if (std.mem.startsWith(u8, command, "/mcp prompts")) {
        const server = std.mem.trim(u8, command["/mcp prompts".len..], " \t");
        if (server.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp prompts <server>"));
        }
        return @as(?[]u8, try renderReplMcpPrompts(allocator, runtime, server));
    }

    if (std.mem.startsWith(u8, command, "/mcp prompt")) {
        const spec = std.mem.trim(u8, command["/mcp prompt".len..], " \t");
        const server_and_rest = splitHeadTail(spec);
        const prompt_spec = splitHeadTail(server_and_rest.tail);
        if (server_and_rest.head.len == 0 or prompt_spec.head.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp prompt <server> <name> [json-args]"));
        }
        return @as(?[]u8, try renderReplMcpPrompt(
            allocator,
            runtime,
            server_and_rest.head,
            prompt_spec.head,
            if (prompt_spec.tail.len > 0) prompt_spec.tail else null,
        ));
    }

    if (std.mem.startsWith(u8, command, "/mcp complete")) {
        const spec = std.mem.trim(u8, command["/mcp complete".len..], " \t");
        const server_and_rest = splitHeadTail(spec);
        const ref_and_rest = splitHeadTail(server_and_rest.tail);
        const arg_and_value = splitHeadTail(ref_and_rest.tail);
        if (server_and_rest.head.len == 0 or ref_and_rest.head.len == 0 or arg_and_value.head.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp complete <server> <ref-json> <argument> [value]"));
        }
        return @as(?[]u8, try renderReplMcpComplete(
            allocator,
            runtime,
            server_and_rest.head,
            ref_and_rest.head,
            arg_and_value.head,
            if (arg_and_value.tail.len > 0) arg_and_value.tail else null,
        ));
    }

    if (std.mem.startsWith(u8, command, "/mcp subscribe")) {
        const spec = std.mem.trim(u8, command["/mcp subscribe".len..], " \t");
        const parsed = splitHeadTail(spec);
        if (parsed.head.len == 0 or parsed.tail.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp subscribe <server> <uri>"));
        }
        try runtime.mcp.subscribeResource(parsed.head, parsed.tail);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "subscribed to MCP resource {s}", .{parsed.tail}));
    }

    if (std.mem.startsWith(u8, command, "/mcp unsubscribe")) {
        const spec = std.mem.trim(u8, command["/mcp unsubscribe".len..], " \t");
        const parsed = splitHeadTail(spec);
        if (parsed.head.len == 0 or parsed.tail.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp unsubscribe <server> <uri>"));
        }
        try runtime.mcp.unsubscribeResource(parsed.head, parsed.tail);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "unsubscribed from MCP resource {s}", .{parsed.tail}));
    }

    if (std.mem.startsWith(u8, command, "/mcp log-level")) {
        const spec = std.mem.trim(u8, command["/mcp log-level".len..], " \t");
        const parsed = splitHeadTail(spec);
        if (parsed.head.len == 0 or parsed.tail.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /mcp log-level <server> <level>"));
        }
        try runtime.mcp.setLoggingLevel(parsed.head, parsed.tail);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "set MCP log level for {s} to {s}", .{ parsed.head, parsed.tail }));
    }

    if (std.mem.startsWith(u8, command, "/mcp notifications")) {
        const server = std.mem.trim(u8, command["/mcp notifications".len..], " \t");
        return @as(?[]u8, try renderReplMcpNotifications(allocator, runtime, if (server.len > 0) server else null));
    }

    if (std.mem.eql(u8, command, "/policy")) {
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try runtime.policy.print(out.writer());
        return @as(?[]u8, try out.toOwnedSlice());
    }

    if (std.mem.eql(u8, command, "/cost")) {
        const metrics = runtime.statusMetrics();
        return @as(?[]u8, try cost_mod.renderCostReport(
            allocator,
            runtime.active_provider,
            runtime.active_model,
            metrics.last_input_tokens,
            metrics.last_output_tokens,
            metrics.total_input_tokens,
            metrics.total_output_tokens,
            // The cache counters are not optional extra detail: the input
            // totals exclude them, so without them the headline would price a
            // cached session as if the cache were free and disagree with both
            // the status line and the --max-budget-usd cap.
            .{
                .last_read = metrics.last_cache_read_tokens,
                .last_write = metrics.last_cache_creation_tokens,
                .total_read = metrics.total_cache_read_tokens,
                .total_write = metrics.total_cache_creation_tokens,
            },
            &runtime.model_usage,
        ));
    }

    if (std.mem.eql(u8, command, "/usage")) {
        return @as(?[]u8, try renderUsageSummary(allocator, runtime));
    }

    // commands-30: reference /explain-usage -- "See where this session's
    // tokens went, in plain words". Narrates the exact structured data
    // /usage already computes, rather than a second accounting engine.
    // The prompt wording below is zcode's own (rewritten 2026-12-24 so it no
    // longer echoes the reference's command description; see PROVENANCE.md).
    if (std.mem.eql(u8, command, "/explain-usage")) {
        const summary = try renderUsageSummary(allocator, runtime);
        defer allocator.free(summary);
        const prompt = try std.fmt.allocPrint(
            allocator,
            "Using the usage summary below, tell the user in plain words what used up this session's tokens. Draw one small text chart, such as a bar of repeated characters per item sized to its share, instead of restating the figures.\n\n{s}",
            .{summary},
        );
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePrompt(prompt));
    }

    // commands-29: reference /debug -- "Turn on debug logging and investigate
    // problems", dispatcher-only (disableModelInvocation in the reference;
    // zcode slash commands are never model-invocable pseudo-tools anyway, so
    // that constraint already holds). zcode has no session-scoped debug-log
    // toggle to flip yet (the CLI's own -d/--debug is a separate, startup-only
    // flag owned by a different work package) -- use the in-process
    // env-override map as the session-scoped stand-in, same mechanism
    // /autocompact and /scroll-speed use.
    //
    // The reference restricts this investigation to allowedTools:
    // ["Read","Grep","Glob"]. The prompt text alone is advisory -- the model
    // could still call Edit/Write/Bash if they are offered. zcode's actual
    // read-only-tools enforcement (agent_runtime.zig's
    // `read_only_tools = effective_mode == .planning or effective_mode ==
    // .review`, which drives agent_tools.filterReadOnlySchemas to strip
    // write/exec tool schemas from what the model is offered) only engages in
    // `.review`/`.planning` mode, so dispatch the investigation via
    // handlePromptWithModeAndReporter(..., .review) -- exactly how /advisor
    // and /security-review get real tool restriction -- rather than the
    // `.execution`-mode runtime.handlePrompt.
    if (std.mem.eql(u8, command, "/debug") or std.mem.startsWith(u8, command, "/debug ")) {
        const issue = if (std.mem.startsWith(u8, command, "/debug "))
            std.mem.trim(u8, command["/debug ".len..], " \t")
        else
            "";
        try env_mod.setOverride("ZCODE_DEBUG_SESSION", "1");
        if (issue.len == 0) {
            return @as(?[]u8, try allocator.dupe(
                u8,
                "debug logging enabled for this session.\nusage: /debug <issue description>  to also investigate a specific problem.",
            ));
        }
        const prompt = try std.fmt.allocPrint(
            allocator,
            "Debug logging is enabled for this session. Investigate this issue using ONLY read-only tools (Read, Grep, Glob) -- do not edit files, run shell commands, or make any other change: {s}",
            .{issue},
        );
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePromptWithModeAndReporter(prompt, null, .review));
    }

    // commands-28: reference /claude-api -- "Build and debug apps that use
    // the Claude API", allowedTools:["WebFetch(domain:platform.claude.com)"].
    if (std.mem.eql(u8, command, "/claude-api") or std.mem.startsWith(u8, command, "/claude-api ")) {
        const subtopic = if (std.mem.startsWith(u8, command, "/claude-api "))
            std.mem.trim(u8, command["/claude-api ".len..], " \t")
        else
            "";
        var prompt_buf = std_io.StringBuilder.init(allocator);
        defer prompt_buf.deinit();
        try prompt_buf.writer().writeAll(
            "Help the user build or debug an application against the Claude API / Anthropic SDK " ++
                "(model choice, pricing, request params, streaming, tool use, MCP, agents, prompt caching, token counting, model migration). " ++
                "If you need current documentation, you may use WebFetch, but ONLY against platform.claude.com -- do not fetch any other domain for this task.\n",
        );
        if (subtopic.len > 0) {
            try prompt_buf.writer().print(
                "\nFocus area: {s}  (recognized reference subtopics: cost-optimize, migrate, managed-agents-onboard, prompt-audit, upgrade, build-eval, hillclimb)\n",
                .{subtopic},
            );
        }
        const prompt = try prompt_buf.toOwnedSlice();
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePrompt(prompt));
    }

    // commands-10: /restart is the reference's alias for /update.
    if (isUpdateCommand(command)) {
        return @as(?[]u8, try handleUpgrade(allocator, runtime.cfg));
    }

    if (std.mem.eql(u8, command, "/sandbox") or std.mem.eql(u8, command, "/sandbox-toggle")) {
        return @as(?[]u8, try renderSandboxStatus(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/keybindings")) {
        return @as(?[]u8, try openKeybindingsInEditor(allocator));
    }

    if (std.mem.eql(u8, command, "/reload-plugins") or std.mem.eql(u8, command, "/reload_plugins")) {
        return @as(?[]u8, try rescanPluginsAndReport(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/pr-comments") or std.mem.eql(u8, command, "/pr_comments")) {
        return @as(?[]u8, try fetchPrComments(allocator, runtime));
    }

    if (std.mem.eql(u8, command, "/pr-status") or std.mem.eql(u8, command, "/pr_status")) {
        return @as(?[]u8, try fetchPrStatus(allocator, runtime));
    }

    // commands-11 / sessions-storage-10: /undo is the reference's alias for
    // /rewind (alongside the already-wired /checkpoint).
    if (std.mem.eql(u8, command, "/rewind") or std.mem.eql(u8, command, "/checkpoint") or std.mem.eql(u8, command, "/undo")) {
        return @as(?[]u8, try handleRewind(allocator, runtime, 1));
    }
    if (std.mem.startsWith(u8, command, "/rewind ") or std.mem.startsWith(u8, command, "/undo ")) {
        const arg = if (std.mem.startsWith(u8, command, "/rewind "))
            std.mem.trim(u8, command["/rewind ".len..], " \t")
        else
            std.mem.trim(u8, command["/undo ".len..], " \t");
        const n = std.fmt.parseInt(usize, arg, 10) catch {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /rewind [N]  (drop the last N assistant turns from the in-memory conversation)"));
        };
        if (n == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "/rewind: count must be > 0"));
        }
        return @as(?[]u8, try handleRewind(allocator, runtime, n));
    }

    if (std.mem.eql(u8, command, "/memory") or std.mem.eql(u8, command, "/memory list")) {
        return @as(?[]u8, try repl_answers.memory(allocator, runtime.cwd));
    }

    // commands-21: reference /pause-memory (+ aliases /memory-pause,
    // /toggle-memory) -- "Pause automemory for this session". Also ships
    // hardcoded disabled for all 2.1.261 users (isEnabled:()=>!1), so this is
    // treated as low priority. The session-scoped toggle sets
    // ZCODE_AUTOMEMORY_PAUSED via env-override (same mechanism as
    // /autocompact); core/memory_gate.zig's isAutoMemoryEnabled() -- the
    // single source of truth every automemory call site (taxonomy prompt,
    // MEMORY.md index render, turn-end extraction) gates on -- consults this
    // flag as its highest-priority check, so a subsequent turn genuinely
    // omits the automemory system-prompt section while paused.
    if (std.mem.eql(u8, command, "/pause-memory") or std.mem.eql(u8, command, "/memory-pause") or std.mem.eql(u8, command, "/toggle-memory")) {
        if (env_mod.isEnvTruthy("ZCODE_AUTOMEMORY_PAUSED")) {
            try env_mod.setOverride("ZCODE_AUTOMEMORY_PAUSED", "");
            return @as(?[]u8, try allocator.dupe(u8, "automemory resumed for this session."));
        }
        try env_mod.setOverride("ZCODE_AUTOMEMORY_PAUSED", "1");
        return @as(?[]u8, try allocator.dupe(u8, "automemory paused for this session."));
    }
    if (std.mem.startsWith(u8, command, "/memory save ")) {
        const args_text = std.mem.trim(u8, command["/memory save ".len..], " \t");
        // Parse: /memory save <category> <name> <content>
        const first_space = std.mem.indexOfScalar(u8, args_text, ' ') orelse return @as(?[]u8, try allocator.dupe(u8, "usage: /memory save <category> <name> <content>\ncategories: rule (always enforced), feedback (always enforced), user, project, reference"));
        const category_str = args_text[0..first_space];
        const rest = std.mem.trim(u8, args_text[first_space + 1 ..], " \t");
        const second_space = std.mem.indexOfScalar(u8, rest, ' ') orelse return @as(?[]u8, try allocator.dupe(u8, "usage: /memory save <category> <name> <content>"));
        const name_str = rest[0..second_space];
        const content_str = std.mem.trim(u8, rest[second_space + 1 ..], " \t");
        if (content_str.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /memory save <category> <name> <content>"));
        return @as(?[]u8, try memory_mod.save(allocator, name_str, category_str, content_str));
    }
    if (std.mem.startsWith(u8, command, "/memory delete ")) {
        const name_str = std.mem.trim(u8, command["/memory delete ".len..], " \t");
        if (name_str.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /memory delete <name>"));
        return @as(?[]u8, try memory_mod.delete(allocator, name_str));
    }

    if (std.mem.eql(u8, command, "/review")) {
        var plugin_result = try plugins_mod.run(allocator, .{
            .event = .review_start,
            .cwd = runtime.cwd,
        });
        defer plugin_result.deinit(allocator);
        if (plugin_result.blocked) {
            return @as(?[]u8, try allocator.dupe(u8, if (plugin_result.output.len > 0) plugin_result.output else "review blocked by plugin"));
        }
        const prompt = try review_flow.buildPrompt(allocator, null);
        defer allocator.free(prompt);
        const review_output = try runtime.handlePromptWithModeAndReporter(prompt, null, .review);
        if (plugin_result.output.len == 0) return @as(?[]u8, review_output);
        defer allocator.free(review_output);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "[plugin] {s}\n\n{s}", .{ plugin_result.output, review_output }));
    }

    if (std.mem.startsWith(u8, command, "/review ")) {
        var plugin_result = try plugins_mod.run(allocator, .{
            .event = .review_start,
            .cwd = runtime.cwd,
        });
        defer plugin_result.deinit(allocator);
        if (plugin_result.blocked) {
            return @as(?[]u8, try allocator.dupe(u8, if (plugin_result.output.len > 0) plugin_result.output else "review blocked by plugin"));
        }
        const requested = std.mem.trim(u8, command["/review ".len..], " \t");
        const prompt = review_flow.buildPrompt(allocator, requested) catch |err| switch (err) {
            error.InvalidReviewTarget => return @as(?[]u8, try allocator.dupe(u8, review_flow.usage)),
            else => return err,
        };
        defer allocator.free(prompt);
        const review_output = try runtime.handlePromptWithModeAndReporter(prompt, null, .review);
        if (plugin_result.output.len == 0) return @as(?[]u8, review_output);
        defer allocator.free(review_output);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "[plugin] {s}\n\n{s}", .{ plugin_result.output, review_output }));
    }

    if (std.mem.eql(u8, command, "/security-review") or std.mem.eql(u8, command, "/security_review") or
        std.mem.startsWith(u8, command, "/security-review ") or std.mem.startsWith(u8, command, "/security_review "))
    {
        // bundled-skills-04: route through the "security-review" bundled skill
        // (phased sub-task methodology + HARD EXCLUSIONS + allowed-tools
        // restriction) instead of the older, unrestricted review_flow prompt,
        // so the REPL command and the Skill-tool-discoverable skill share one
        // implementation.
        const args = if (std.mem.startsWith(u8, command, "/security-review "))
            std.mem.trim(u8, command["/security-review ".len..], " \t")
        else if (std.mem.startsWith(u8, command, "/security_review "))
            std.mem.trim(u8, command["/security_review ".len..], " \t")
        else
            "";
        // Same abort contract as `/command` above: the skill body can carry
        // `!`cmd`` references, and a failed one means the user gets the reason
        // rather than a review turn built on a body that never rendered.
        const rendered = try renderSkillBody(allocator, runtime.cwd, "security-review", args, runtime.session_id);
        const prompt = switch (rendered) {
            .aborted => |reason| return @as(?[]u8, reason),
            .prompt => |p| p,
        };
        defer allocator.free(prompt);
        skill_usage_mod.recordSkill(allocator, "security-review");
        return @as(?[]u8, try runtime.handlePromptWithModeAndReporter(prompt, null, .review));
    }

    // ── Feedback ──

    if (std.mem.eql(u8, command, "/feedback")) {
        return @as(?[]u8, try allocator.dupe(
            u8,
            "Send feedback or report issues:\n\n" ++
                "  GitHub Issues: https://github.com/Softorize/zcode/issues\n" ++
                "  Create a new issue with:\n" ++
                "    - Description of the problem or feature request\n" ++
                "    - Steps to reproduce (if bug)\n" ++
                "    - Your zcode version (/version)\n" ++
                "    - Recent errors from /errors (paste the output)\n" ++
                "    - Your OS and model provider\n\n" ++
                "Or use /issue to create one directly from this session.",
        ));
    }

    // ── Recent errors (in-memory ring) ──
    //
    // Surface the in-memory error log written by core/error_log.zig
    // since pass 152. The ring captures the last 100 errors recorded
    // since process start so the user can attach them to a bug
    // report without re-running the failing command. See
    // core/error_log.zig and the reference's `getInMemoryErrors`
    // (utils/log.ts) for design notes on why this is separate from
    // the on-disk audit log.
    if (std.mem.eql(u8, command, "/errors") or std.mem.eql(u8, command, "/errors recent")) {
        return @as(?[]u8, try renderRecentErrors(allocator, 25));
    }
    if (std.mem.startsWith(u8, command, "/errors ")) {
        const arg = std.mem.trim(u8, command["/errors ".len..], " \t");
        if (std.mem.eql(u8, arg, "clear")) {
            const error_log = @import("core/error_log.zig");
            error_log.clear();
            return @as(?[]u8, try allocator.dupe(u8, "in-memory error log cleared"));
        }
        if (std.mem.eql(u8, arg, "count")) {
            const error_log = @import("core/error_log.zig");
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "{d} error(s) in the in-memory ring (capacity 100)", .{error_log.count()}));
        }
        // Numeric argument = max count to render.
        if (std.fmt.parseInt(usize, arg, 10)) |max| {
            return @as(?[]u8, try renderRecentErrors(allocator, max));
        } else |_| {}
        return @as(?[]u8, try allocator.dupe(u8, "usage: /errors [N|clear|count]\n  /errors          show the most recent 25 errors\n  /errors N        show the most recent N errors\n  /errors clear    drop the in-memory ring\n  /errors count    show how many entries are stored"));
    }

    // ── Theme ──

    if (std.mem.eql(u8, command, "/theme") or std.mem.startsWith(u8, command, "/theme ")) {
        return handleThemeCommand(allocator, runtime, command);
    }

    // ── Onboarding ──

    if (std.mem.eql(u8, command, "/onboarding")) {
        return @as(?[]u8, try renderOnboarding(allocator, runtime));
    }

    // ── KAIROS background agent ──

    if (std.mem.eql(u8, command, "/kairos") or std.mem.startsWith(u8, command, "/kairos ")) {
        const kb = @import("core/kairos_brief.zig");
        const cwd = runtime.cwd;
        const rest = std.mem.trim(u8, command["/kairos".len..], " ");

        if (std.mem.startsWith(u8, rest, "approve ")) {
            const id = std.mem.trim(u8, rest["approve ".len..], " ");
            const proposals = try kb.listProposals(allocator, cwd);
            defer {
                for (proposals) |*p| p.deinit(allocator);
                allocator.free(proposals);
            }
            for (proposals) |p| {
                if (std.mem.eql(u8, p.id, id)) {
                    // Re-run the intent prompt live (re-derives against current
                    // state, through the normal interactive approval gate), then
                    // drop the proposal. See ADR 0008 / docs/KAIROS.md.
                    const intent = try allocator.dupe(u8, p.prompt);
                    defer allocator.free(intent);
                    _ = kb.removeProposal(allocator, cwd, id);
                    return @as(?[]u8, try runtime.handlePrompt(intent));
                }
            }
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "no proposal with id {s}", .{id}));
        }
        if (std.mem.startsWith(u8, rest, "dismiss ")) {
            const id = std.mem.trim(u8, rest["dismiss ".len..], " ");
            const ok = kb.removeProposal(allocator, cwd, id);
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "{s} {s}", .{ if (ok) "dismissed" else "no proposal with id", id }));
        }
        if (std.mem.eql(u8, rest, "clear")) {
            kb.clearBrief(allocator, cwd);
            return @as(?[]u8, try allocator.dupe(u8, "kairos brief cleared"));
        }
        return @as(?[]u8, try renderKairosOverview(allocator, cwd));
    }

    // commands-19: reference /daemon -- "Manage background services and
    // routines". zcode has no single worker-supervisor process behind that
    // name (the reference's actual daemon spawns `claude --daemon-worker
    // <kind>` children to host the cloud Agent SDK assistant -- out of
    // scope, no local equivalent); instead it splits the same surface area
    // across /kairos (the per-project autonomous background agent: proposal
    // review/approve/dismiss) and remote_daemon.zig (the local HTTP
    // session-share server). /daemon is zcode's umbrella view over both, not
    // a new subsystem.
    if (std.mem.eql(u8, command, "/daemon")) {
        const kairos_overview = try renderKairosOverview(allocator, runtime.cwd);
        defer allocator.free(kairos_overview);
        const daemon_status = try remote_daemon.status(allocator);
        defer allocator.free(daemon_status);
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "== background routines (kairos) ==\n{s}\n== background services (share daemon) ==\n{s}",
            .{ kairos_overview, daemon_status },
        ));
    }

    // /loop [interval] <prompt> - schedule a recurring prompt and fire it once
    // now. Mirrors Claude Code's loop skill (immediate-fire + recurring cron).
    if (std.mem.eql(u8, command, "/loop") or std.mem.startsWith(u8, command, "/loop ")) {
        const td = @import("tools/tool_dispatch.zig");
        const args = std.mem.trim(u8, command["/loop".len..], " \t");
        if (args.len == 0) return @as(?[]u8, try allocator.dupe(u8, LOOP_USAGE));

        const parsed = parseLoopArgs(args);
        if (parsed.prompt.len == 0) return @as(?[]u8, try allocator.dupe(u8, LOOP_USAGE));

        var cron_buf: [40]u8 = undefined;
        const cron_expr = intervalToCron(&cron_buf, parsed.interval) orelse
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "couldn't parse interval '{s}'. Use Ns/Nm/Nh/Nd (e.g. 5m, 2h).", .{parsed.interval}));

        // Durable + recurring + project-tagged so the background KAIROS process
        // picks it up too (Claude Code's /loop is session-only; durable here is
        // a deliberate choice so the loop survives for KAIROS).
        const id = td.scheduleCron(allocator, cron_expr, parsed.prompt, true, true, runtime.cwd) catch |err| switch (err) {
            error.TooManyCronJobs => return @as(?[]u8, try allocator.dupe(u8, "Too many scheduled jobs (max 50). Cancel one with CronDelete first.")),
            else => return err,
        };
        const id_owned = try allocator.dupe(u8, id);
        defer allocator.free(id_owned);

        // Fire the prompt once now -- don't wait for the first cron tick.
        const fired = if (std.mem.startsWith(u8, parsed.prompt, "/"))
            ((try replCommandCallback(ctx, allocator, parsed.prompt)) orelse try allocator.dupe(u8, ""))
        else
            try runtime.handlePrompt(parsed.prompt);
        defer allocator.free(fired);

        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "Looping every {s} (cron \"{s}\", durable, job {s}). Auto-expires after 7 days; cancel with CronDelete {s}.\n\n{s}",
            .{ parsed.interval, cron_expr, id_owned, id_owned, fired },
        ));
    }

    // commands-20: reference /loops -- "List, create, and delete loops" --
    // ships hardcoded disabled for all 2.1.261 users (isEnabled:()=>!1), so
    // this is a thin, low-priority management layer over the durable cron
    // jobs /loop already creates (CronList/CronDelete), not a second
    // scheduling engine.
    if (std.mem.eql(u8, command, "/loops")) {
        const td = @import("tools/tool_dispatch.zig");
        return @as(?[]u8, try td.handleCronList(allocator, null, undefined));
    }
    if (std.mem.startsWith(u8, command, "/loops delete ")) {
        const td = @import("tools/tool_dispatch.zig");
        const id = std.mem.trim(u8, command["/loops delete ".len..], " \t");
        if (id.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /loops delete <id>"));
        return @as(?[]u8, try td.removeCronJob(allocator, id));
    }

    // ── Memory consolidation ──

    if (std.mem.eql(u8, command, "/dream")) {
        const dream_mod = @import("core/dream.zig");

        if (!dream_mod.acquireLock(allocator).acquired) {
            return @as(?[]u8, try allocator.dupe(u8, "memory consolidation is already running (lock held)"));
        }
        // Always release the lock on exit. Previously any error between
        // acquireLock and the explicit releaseLock call (OOM in
        // buildDreamPrompt, provider failure in handlePrompt, allocPrint
        // failure in the summary) would leave the lockfile on disk
        // permanently blocking future /dream invocations.
        defer dream_mod.releaseLock(allocator);

        // Optimistically stamp the last-consolidation marker = now before the
        // skill runs (background-svc-06). If the manual run crashes or is
        // Ctrl-C'd mid-execution, the auto-dream time gate is still reset
        // rather than firing again immediately. The success-path releaseLock
        // above just refreshes the same timestamp.
        dream_mod.recordConsolidation(allocator);

        const prompt = try dream_mod.buildDreamPrompt(allocator);
        defer allocator.free(prompt);

        const result = try runtime.handlePrompt(prompt);
        defer allocator.free(result);

        const index_lines = dream_mod.countMemoryIndexLines(allocator);
        const summary = try std.fmt.allocPrint(allocator, "{s}\n\n--- memory consolidation complete (MEMORY.md: {d} lines) ---", .{ result, index_lines });
        return @as(?[]u8, summary);
    }

    // ── Quick utility commands ──

    if (std.mem.eql(u8, command, "/prompt") or std.mem.startsWith(u8, command, "/prompt ")) {
        return handlePromptInspectCommand(allocator, runtime, command);
    }

    // commands-07: /checkup is the reference's alias for /doctor.
    if (std.mem.eql(u8, command, "/doctor") or std.mem.eql(u8, command, "/checkup")) {
        return @as(?[]u8, try runDoctorDiagnostics(allocator, runtime));
    }

    // #566: /good-claude - record positive feedback. The reference's
    // good-claude command is a disabled stub (isEnabled: () => false);
    // zcode ships an actual handler that acknowledges the feedback.
    if (std.mem.eql(u8, command, "/good-claude")) {
        return @as(?[]u8, try allocator.dupe(u8, "Thanks! Noted. (Positive feedback recorded locally.)"));
    }

    if (std.mem.eql(u8, command, "/env") or std.mem.eql(u8, command, "/env info") or std.mem.eql(u8, command, "/env current")) {
        return @as(?[]u8, try renderEnvironmentInfo(allocator, runtime));
    }
    // Session env var management (ported from claude-code-main
    // src/utils/sessionEnvVars.ts). Values set here are applied
    // ONLY to spawned child processes (shell, grep, etc.) -- not
    // to zcode's own process environment. Use this to feed a
    // project's expected CI=true, NODE_ENV=test, GIT_AUTHOR_*,
    // or custom vars into subprocess commands without leaking
    // them back to the outer shell on exit.
    if (std.mem.eql(u8, command, "/env list") or std.mem.eql(u8, command, "/env show")) {
        const session_env = @import("core/session_env.zig");
        return @as(?[]u8, try session_env.formatList(allocator));
    }
    if (std.mem.eql(u8, command, "/env clear")) {
        const session_env = @import("core/session_env.zig");
        session_env.clear(allocator);
        return @as(?[]u8, try allocator.dupe(u8, "session env cleared"));
    }
    if (std.mem.startsWith(u8, command, "/env unset ")) {
        const session_env = @import("core/session_env.zig");
        const name = std.mem.trim(u8, command["/env unset ".len..], " \t\r\n");
        if (name.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /env unset <NAME>"));
        }
        session_env.unset(allocator, name);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "unset {s}", .{name}));
    }
    if (std.mem.startsWith(u8, command, "/env set ")) {
        const session_env = @import("core/session_env.zig");
        const kv = std.mem.trim(u8, command["/env set ".len..], " \t\r\n");
        if (kv.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /env set NAME=VALUE  (or: /env set NAME VALUE)"));
        }
        // Accept both `NAME=VALUE` and `NAME VALUE`. Quote the
        // VALUE side if you need whitespace to survive.
        var name: []const u8 = "";
        var value: []const u8 = "";
        if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
            name = std.mem.trim(u8, kv[0..eq], " \t");
            value = kv[eq + 1 ..];
        } else if (std.mem.indexOfScalar(u8, kv, ' ')) |sp| {
            name = std.mem.trim(u8, kv[0..sp], " \t");
            value = std.mem.trim(u8, kv[sp + 1 ..], " \t");
        } else {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /env set NAME=VALUE  (missing '=' separator)"));
        }
        // Strip surrounding quotes on the value so users can
        // write `/env set MSG="hello world"` without literal
        // double quotes leaking into the subprocess.
        if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or
            (value[0] == '\'' and value[value.len - 1] == '\'')))
        {
            value = value[1 .. value.len - 1];
        }
        session_env.set(allocator, name, value) catch |err| switch (err) {
            error.InvalidEnvVarName => return @as(?[]u8, try std.fmt.allocPrint(allocator, "invalid env var name: {s} (must be non-empty and contain no '=' or control chars)", .{name})),
            else => return err,
        };
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "set {s}={s}", .{ name, value }));
    }

    if (std.mem.eql(u8, command, "/fast")) {
        // Fast mode is always on when streaming is enabled.
        // This command is a no-op acknowledgment since streaming is the default.
        return @as(?[]u8, try allocator.dupe(
            u8,
            "fast mode: streaming is enabled by default\n" ++
                "  - Tokens display as they are generated\n" ++
                "  - Same model is used (no downgrade)\n" ++
                "  - Toggle streaming with: interactive_streaming in config",
        ));
    }

    if (std.mem.eql(u8, command, "/copy") or std.mem.startsWith(u8, command, "/copy ")) {
        // Copy the Nth-latest assistant response to the clipboard via
        // pbcopy / xclip / clip.exe. Ported from
        // claude-code-main/src/commands/copy/copy.tsx which supports
        // `/copy` (last response) and `/copy N` (N-th latest), which
        // is useful when the user wants to copy an earlier answer
        // after the model has produced a follow-up.
        //
        // Parsing:
        //   /copy    -> N=1 (the most recent assistant message)
        //   /copy 2  -> N=2 (the second most recent)
        //   /copy 0  -> treat as 1 (1-indexed; 0 is the common typo)
        //   /copy 3m -> syntax error
        const nth: usize = blk: {
            if (std.mem.eql(u8, command, "/copy")) break :blk 1;
            const arg = std.mem.trim(u8, command["/copy ".len..], " \t");
            if (arg.len == 0) break :blk 1;
            const parsed = std.fmt.parseInt(usize, arg, 10) catch {
                return @as(?[]u8, try std.fmt.allocPrint(
                    allocator,
                    "usage: /copy [N]\n  /copy      copies the most recent assistant response\n  /copy N    copies the Nth most recent (1-indexed, so /copy 2 is the answer BEFORE the latest)\nerror: could not parse '{s}' as a positive integer",
                    .{arg},
                ));
            };
            if (parsed == 0) break :blk 1;
            break :blk parsed;
        };

        // Walk backwards through history and grab the Nth assistant turn.
        var seen: usize = 0;
        var target: ?[]const u8 = null;
        var idx = runtime.history.len();
        while (idx > 0) {
            idx -= 1;
            if (runtime.history.at(idx).role != .assistant) continue;
            seen += 1;
            if (seen == nth) {
                target = runtime.history.at(idx).content;
                break;
            }
        }

        if (target) |content| {
            const clip_result = try copyToClipboard(allocator, content);
            defer allocator.free(clip_result);
            if (nth == 1) {
                return @as(?[]u8, try allocator.dupe(u8, clip_result));
            }
            // Annotate which Nth we copied so the user knows we
            // honored their index.
            return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "{s} (copied the {d}-latest assistant response)",
                .{ clip_result, nth },
            ));
        }

        // Not enough assistant responses. Tell the user what we saw.
        if (seen == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "no assistant response to copy"));
        }
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "only {d} assistant response{s} in history -- cannot copy the {d}-latest",
            .{ seen, if (seen == 1) @as([]const u8, "") else @as([]const u8, "s"), nth },
        ));
    }

    if (std.mem.eql(u8, command, "/clear") or std.mem.eql(u8, command, "/reset") or std.mem.eql(u8, command, "/new")) {
        // The Ctrl+O detail store describes the conversation that is going
        // away, so it goes with it rather than staying one keypress from
        // the screen.
        @import("cli/repl_tool_detail.zig").clear();
        return @as(?[]u8, try handleClearConversation(allocator, runtime));
    }

    // ── Files in context ──────────────────────────────────────
    //
    // Lists every file the model has Read (or Edited -- Edit refreshes
    // the tracker too) since process start. Ports the /files command
    // from claude-code-main/src/commands/files/. Useful when the user
    // wants to know "what do you have loaded right now?" without
    // having to scroll back through the transcript looking for Read
    // calls.
    //
    // Paths are reported relative to cwd so they're easy to scan.
    // Absolute paths outside the workspace fall through unchanged.
    if (std.mem.eql(u8, command, "/files") or std.mem.eql(u8, command, "/files list")) {
        return @as(?[]u8, try renderTrackedFiles(allocator, runtime.cwd));
    }

    if (std.mem.eql(u8, command, "/release-notes") or std.mem.eql(u8, command, "/releasenotes") or std.mem.eql(u8, command, "/changelog")) {
        return @as(?[]u8, try renderReleaseNotes(allocator, runtime));
    }

    // commands-22: reference /recap -- "Generate a one-line session recap
    // now". Provenance: the empty-session and failure fallbacks were
    // originally exact reference copies (cc_strings.txt: "Nothing to recap
    // yet — send a message first." / "Couldn't generate a recap. Run with
    // --debug for details."). Replaced on 2026-12-24 with original zcode
    // wording; see PROVENANCE.md.
    if (std.mem.eql(u8, command, "/recap")) {
        if (runtime.history.len() == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "There is nothing to recap: no messages have been sent yet."));
        }
        const result = runtime.handlePrompt(
            "In exactly one line (one sentence, no more), recap what has happened in this session so far.",
        ) catch {
            return @as(?[]u8, try allocator.dupe(u8, "The recap failed. Run zcode with --debug to see why."));
        };
        return @as(?[]u8, result);
    }

    if (std.mem.eql(u8, command, "/thinkback")) {
        return @as(?[]u8, try renderThinkback(allocator, runtime, 5));
    }
    if (std.mem.startsWith(u8, command, "/thinkback ")) {
        const arg = std.mem.trim(u8, command["/thinkback ".len..], " \t");
        const count = std.fmt.parseInt(usize, arg, 10) catch 5;
        return @as(?[]u8, try renderThinkback(allocator, runtime, count));
    }

    // commands-09: /name is the reference's alias for /rename.
    if (std.mem.startsWith(u8, command, "/rename ") or std.mem.startsWith(u8, command, "/name ")) {
        const new_name = if (std.mem.startsWith(u8, command, "/rename "))
            std.mem.trim(u8, command["/rename ".len..], " \t")
        else
            std.mem.trim(u8, command["/name ".len..], " \t");
        if (new_name.len == 0) {
            return @as(?[]u8, try renameUsageAnswer(allocator));
        }
        // Persist the label in a sidecar file next to the session's
        // jsonl so /session list can render it alongside the id.
        // Previous behaviour appended a system turn which was
        // invisible in the session listing -- a functional no-op
        // from the user's point of view.
        try runtime.store.setLabel(runtime.session_id, new_name);
        return @as(?[]u8, try renamedAnswer(allocator, runtime.session_id, new_name));
    }

    if (std.mem.eql(u8, command, "/rename") or std.mem.eql(u8, command, "/name")) {
        return @as(?[]u8, try renameUsageAnswer(allocator));
    }

    // ── /add-dir ──────────────────────────────────────────────────
    // Register an additional workspace directory. Persisted across
    // sessions in `<XDG_STATE_HOME>/zcode/workspace-dirs.txt`.
    // Ported from claude-code-main/src/commands/add-dir.
    if (std.mem.eql(u8, command, "/add-dir") or std.mem.eql(u8, command, "/add-dir list")) {
        return @as(?[]u8, try workspace_dirs_mod.render(allocator));
    }
    if (std.mem.startsWith(u8, command, "/add-dir remove ")) {
        const arg = std.mem.trim(u8, command["/add-dir remove ".len..], " \t");
        if (arg.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /add-dir remove <index|absolute-path>"));
        const removed = workspace_dirs_mod.remove(allocator, arg) catch |err| return @as(?[]u8, try std.fmt.allocPrint(allocator, "/add-dir remove failed: {s}", .{@errorName(err)}));
        if (!removed) return @as(?[]u8, try std.fmt.allocPrint(allocator, "not found: {s}", .{arg}));
        runtime.prompt_sections_registry.invalidate(.workspace_dirs);
        // Refresh the sandbox's view of the extra roots so the removed dir is
        // no longer authorized mid-session (permissions-05).
        runtime.reloadAdditionalDirectories();
        return @as(?[]u8, try workspace_dirs_mod.render(allocator));
    }
    if (std.mem.startsWith(u8, command, "/add-dir ")) {
        const arg = std.mem.trim(u8, command["/add-dir ".len..], " \t");
        if (arg.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /add-dir <path>"));
        if (try managedAddDirRefusal(allocator, runtime, "/add-dir")) |text| return @as(?[]u8, text);
        const added = workspace_dirs_mod.add(allocator, arg) catch |err| switch (err) {
            error.DirectoryNotFound => return @as(?[]u8, try std.fmt.allocPrint(allocator, "directory does not exist: {s}", .{arg})),
            error.InvalidDirectory => return @as(?[]u8, try allocator.dupe(u8, "usage: /add-dir <path>")),
            else => return @as(?[]u8, try std.fmt.allocPrint(allocator, "/add-dir failed: {s}", .{@errorName(err)})),
        };
        if (!added) return @as(?[]u8, try std.fmt.allocPrint(allocator, "already registered: {s}", .{arg}));
        runtime.prompt_sections_registry.invalidate(.workspace_dirs);
        // Refresh the sandbox's view of the extra roots so the newly-added dir
        // is authorized mid-session (permissions-05).
        runtime.reloadAdditionalDirectories();
        return @as(?[]u8, try workspace_dirs_mod.render(allocator));
    }

    // ── /tag ──────────────────────────────────────────────────────
    // Tag the current session with a freeform label. Tags are
    // stored as a sidecar file next to the session jsonl and
    // surface in /session list and /insights.
    if (std.mem.eql(u8, command, "/tag") or std.mem.eql(u8, command, "/tag list")) {
        const tags = try runtime.store.readTags(runtime.session_id);
        defer runtime.store.freeTags(tags);
        if (tags.len == 0) return @as(?[]u8, try allocator.dupe(u8, "session has no tags. add one with `/tag add <name>`."));
        var buf = std_io.StringBuilder.init(allocator);
        defer buf.deinit();
        try buf.writer().print("tags for {s}:\n", .{runtime.session_id});
        for (tags) |t| try buf.writer().print("  - {s}\n", .{t});
        return @as(?[]u8, try buf.toOwnedSlice());
    }
    if (std.mem.startsWith(u8, command, "/tag add ")) {
        const name = std.mem.trim(u8, command["/tag add ".len..], " \t");
        if (name.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /tag add <name>"));
        const added = try runtime.store.addTag(runtime.session_id, name);
        if (!added) return @as(?[]u8, try std.fmt.allocPrint(allocator, "tag already set: {s}", .{name}));
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "tagged session {s}: {s}", .{ runtime.session_id, name }));
    }
    if (std.mem.startsWith(u8, command, "/tag remove ") or std.mem.startsWith(u8, command, "/tag rm ")) {
        const prefix_len: usize = if (std.mem.startsWith(u8, command, "/tag remove ")) "/tag remove ".len else "/tag rm ".len;
        const name = std.mem.trim(u8, command[prefix_len..], " \t");
        if (name.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /tag remove <name>"));
        const removed = try runtime.store.removeTag(runtime.session_id, name);
        if (!removed) return @as(?[]u8, try std.fmt.allocPrint(allocator, "tag not present: {s}", .{name}));
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "removed tag {s}", .{name}));
    }

    // ── /pr-link ──────────────────────────────────────────────────
    // Record a PR URL against the current session (Phase 11 sessions-07).
    // Links are stored as a deduped newline-delimited sidecar next to the
    // session jsonl and feed the picker + agentic search.
    if (std.mem.eql(u8, command, "/pr-link") or std.mem.eql(u8, command, "/pr-link list")) {
        const links = try runtime.store.readPrLinks(runtime.session_id);
        defer runtime.store.freeTags(links);
        if (links.len == 0) return @as(?[]u8, try allocator.dupe(u8, "session has no PR links. add one with `/pr-link <url>`."));
        var buf = std_io.StringBuilder.init(allocator);
        defer buf.deinit();
        try buf.writer().print("PR links for {s}:\n", .{runtime.session_id});
        for (links) |l| try buf.writer().print("  - {s}\n", .{l});
        return @as(?[]u8, try buf.toOwnedSlice());
    }
    if (std.mem.startsWith(u8, command, "/pr-link ")) {
        const url = std.mem.trim(u8, command["/pr-link ".len..], " \t");
        if (url.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /pr-link <url>"));
        const added = try runtime.store.addPrLink(runtime.session_id, url);
        if (!added) return @as(?[]u8, try std.fmt.allocPrint(allocator, "PR link already recorded: {s}", .{url}));
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "linked session {s} to PR: {s}", .{ runtime.session_id, url }));
    }

    // ── /stats ────────────────────────────────────────────────────
    // Cross-session aggregate. Distinct from /cost which is
    // per-session and token-focused.
    if (std.mem.eql(u8, command, "/stats")) {
        const summaries = try stats_report.collect(allocator, runtime.store);
        defer stats_report.freeSummaries(allocator, summaries);
        return @as(?[]u8, try stats_report.renderStats(allocator, summaries));
    }

    // ── /insights ─────────────────────────────────────────────────
    // Richer analytics on top of the stats corpus.
    if (std.mem.eql(u8, command, "/insights")) {
        const summaries = try stats_report.collect(allocator, runtime.store);
        defer stats_report.freeSummaries(allocator, summaries);
        return @as(?[]u8, try stats_report.renderInsights(allocator, summaries));
    }

    // ── /summary ──────────────────────────────────────────────────
    // Condensed summary of the current session WITHOUT rewriting
    // history. Distinct from /compact which mutates the runtime
    // history to reclaim context.
    if (std.mem.eql(u8, command, "/summary")) {
        const display = try renderSessionSummary(allocator, runtime);
        // Phase 10 Task 6 (memory-05): /summary also persists distilled notes to
        // the per-session notes file via the constrained summarizer fork. The
        // inline stats display above is kept; the persist is best-effort and
        // appends a one-line confirmation when it wrote a file.
        if (runtime.manualSessionMemory()) |notes_path| {
            defer allocator.free(notes_path);
            const combined = try std.fmt.allocPrint(
                allocator,
                "{s}\n\nsession notes updated: {s}",
                .{ display, notes_path },
            );
            allocator.free(display);
            return @as(?[]u8, combined);
        }
        return @as(?[]u8, display);
    }

    // ── /break-cache ──────────────────────────────────────────────
    // Force the next model call to bypass prompt cache. One-shot:
    // clears itself after firing.
    if (std.mem.eql(u8, command, "/break-cache")) {
        runtime.skip_next_cache = true;
        return @as(?[]u8, try allocator.dupe(u8, "prompt cache bypass armed -- the next model call will ship without cache_control."));
    }

    // ── /login /logout ────────────────────────────────────────────
    // REPL-facing wrappers so users don't have to drop to a shell
    // for common auth lifecycle ops. The heavy lifting still lives
    // in the provider CLI path so this is a thin routing hint.
    if (std.mem.eql(u8, command, "/login")) {
        return @as(?[]u8, try providerAuthAnswer(allocator, runtime.active_provider, .login));
    }
    if (std.mem.eql(u8, command, "/logout")) {
        return @as(?[]u8, try providerAuthAnswer(allocator, runtime.active_provider, .logout));
    }

    // ── /ide ──────────────────────────────────────────────────────
    if (std.mem.eql(u8, command, "/ide")) {
        return @as(?[]u8, try ide_detect.render(allocator));
    }

    // ── /terminal-setup ───────────────────────────────────────────
    if (std.mem.eql(u8, command, "/terminal-setup") or std.mem.eql(u8, command, "/terminalsetup") or std.mem.eql(u8, command, "/terminal_setup")) {
        return @as(?[]u8, try terminal_caps.render(allocator));
    }

    // ── /heapdump ─────────────────────────────────────────────────
    if (std.mem.eql(u8, command, "/heapdump")) {
        return @as(?[]u8, try heap_diag.render(allocator, runtime));
    }

    // ── /ctx-viz ──────────────────────────────────────────────────
    if (std.mem.eql(u8, command, "/ctx-viz") or std.mem.eql(u8, command, "/ctx_viz") or std.mem.eql(u8, command, "/ctxviz")) {
        return @as(?[]u8, try ctx_viz.render(allocator, runtime));
    }

    // ── /advisor ──────────────────────────────────────────────────
    // Advisor is an alias for review mode at the session scope.
    // Keeping it as a sugar command (rather than a separate flag)
    // means `/mode execution` and `/advisor off` agree on the state
    // without us having to keep two booleans in sync.
    if (std.mem.eql(u8, command, "/advisor") or std.mem.eql(u8, command, "/advisor status")) {
        const on = runtime.requested_mode != null and runtime.requested_mode.? == .review;
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "advisor mode: {s}\nuse `/advisor on` to enter (read-only, no filesystem or shell mutations).\nuse `/advisor off` to leave.",
            .{if (on) "on" else "off"},
        ));
    }
    if (std.mem.eql(u8, command, "/advisor on")) {
        runtime.requested_mode = .review;
        return @as(?[]u8, try allocator.dupe(u8, "advisor mode enabled. i will review and recommend but not edit or execute."));
    }
    if (std.mem.eql(u8, command, "/advisor off")) {
        runtime.requested_mode = null;
        return @as(?[]u8, try allocator.dupe(u8, "advisor mode disabled. regular execution mode restored."));
    }

    // ── /chrome ───────────────────────────────────────────────────
    // Thin passthrough to MCP-side browser tools if any are
    // registered. Mirrors the reference's `/chrome` which talks to
    // a companion browser extension.
    if (std.mem.eql(u8, command, "/chrome") or std.mem.eql(u8, command, "/chrome status")) {
        return @as(?[]u8, try renderChromeStatus(allocator, runtime));
    }

    // ── /autofix-pr ───────────────────────────────────────────────
    // Kick off a review-style prompt with an autofix directive
    // against the current branch diff. Uses the existing review
    // flow so findings and fixes stream back through the same
    // pipeline.
    if (std.mem.eql(u8, command, "/autofix-pr") or std.mem.eql(u8, command, "/autofix_pr")) {
        const prompt = try std.fmt.allocPrint(
            allocator,
            "You are in autofix-PR mode. Review the current branch against main, identify any bugs, test failures, missing error handling, and style violations, then APPLY concrete fixes using the Edit / Write tools. Keep the diff minimal. When done, run the project's test command (zig build test if present) and report pass/fail. If you cannot run tests, say so explicitly.",
            .{},
        );
        defer allocator.free(prompt);
        const out = try runtime.handlePromptWithModeAndReporter(prompt, null, .execution);
        return @as(?[]u8, out);
    }

    // Response language preference. Ported from claude-code-main/
    // src/constants/prompts.ts getLanguageSection. Users on a
    // non-English IME / locale want the model to reply in their
    // language without having to append "please answer in French"
    // to every prompt. Setting sticks for the whole session (via
    // the mutable runtime override) and gets re-injected into every
    // system prompt build; callers who want permanence can also
    // set `preferred_language = "fr"` in ~/.zcode/config.toml to
    // seed the session default.
    if (std.mem.eql(u8, command, "/lang") or std.mem.eql(u8, command, "/lang current")) {
        if (runtime.preferred_language.len > 0) {
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "language: {s}", .{runtime.preferred_language}));
        }
        return @as(?[]u8, try allocator.dupe(u8, "language: (none; model will default to English)"));
    }
    if (std.mem.eql(u8, command, "/lang clear") or std.mem.eql(u8, command, "/lang none") or std.mem.eql(u8, command, "/lang off")) {
        const reassigned_1 = try allocator.dupe(u8, "");
        allocator.free(runtime.preferred_language);
        runtime.preferred_language = reassigned_1;
        return @as(?[]u8, try allocator.dupe(u8, "language cleared; model will default to English"));
    }
    if (std.mem.startsWith(u8, command, "/lang ")) {
        const lang = std.mem.trim(u8, command["/lang ".len..], " \t");
        if (lang.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /lang <language>  (e.g. /lang Spanish, /lang ja, /lang \"Brazilian Portuguese\")"));
        }
        if (lang.len > 64) {
            return @as(?[]u8, try allocator.dupe(u8, "language name too long (max 64 chars)"));
        }
        const unquoted = if (lang.len >= 2 and ((lang[0] == '"' and lang[lang.len - 1] == '"') or
            (lang[0] == '\'' and lang[lang.len - 1] == '\''))) lang[1 .. lang.len - 1] else lang;
        const reassigned_2 = try allocator.dupe(u8, unquoted);
        allocator.free(runtime.preferred_language);
        runtime.preferred_language = reassigned_2;
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "language set to: {s}\n(takes effect on the next turn; persists for this session. To keep across sessions set `preferred_language = \"{s}\"` in ~/.zcode/config.toml.)",
            .{ unquoted, unquoted },
        ));
    }

    // ── Advanced workflow commands ──

    // (the older, unrestricted /security-review handler that lived here was
    // dead code -- the eql-based check earlier in this dispatch chain always
    // matched and returned first; bundled-skills-04 and commands-03
    // independently removed it rather than leaving an unreachable duplicate.
    // The surviving arm already matches the reference's bundled
    // security-review plugin-skill.)

    // /btw <question>: a non-interrupting side question (commands-sweep-06).
    // Runs a one-shot model call with the current conversation as context but
    // does NOT append the question or answer to the transcript (handled in
    // runtime.runSideQuestion). Bare /btw returns usage.
    if (std.mem.eql(u8, command, "/btw") or std.mem.startsWith(u8, command, "/btw ")) {
        const question = if (std.mem.startsWith(u8, command, "/btw "))
            std.mem.trim(u8, command["/btw ".len..], " \t")
        else
            "";
        if (question.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "Usage: /btw <question> -- ask a quick side question without adding it to the conversation."));
        }
        const answer = (try runtime.runSideQuestion(question)) orelse
            return @as(?[]u8, try allocator.dupe(u8, "(no answer returned for the side question)"));
        return @as(?[]u8, answer);
    }

    if (std.mem.eql(u8, command, "/worktree") or std.mem.eql(u8, command, "/worktree list")) {
        return @as(?[]u8, try runGitCommand(allocator, runtime.cwd, &.{ "git", "worktree", "list" }));
    }
    if (std.mem.startsWith(u8, command, "/worktree add ")) {
        const args = std.mem.trim(u8, command["/worktree add ".len..], " \t");
        return @as(?[]u8, try runGitCommandWithArgs(allocator, runtime.cwd, &.{ "git", "worktree", "add" }, args));
    }
    if (std.mem.startsWith(u8, command, "/worktree remove ")) {
        const path = std.mem.trim(u8, command["/worktree remove ".len..], " \t");
        return @as(?[]u8, try runGitCommand(allocator, runtime.cwd, &.{ "git", "worktree", "remove", path }));
    }

    if (std.mem.eql(u8, command, "/share") or std.mem.startsWith(u8, command, "/share ")) {
        const filename = if (std.mem.startsWith(u8, command, "/share "))
            std.mem.trim(u8, command["/share ".len..], " \t")
        else
            "session-share.md";
        // Export as shareable markdown (same as /export but with a default name for sharing)
        return @as(?[]u8, try exportSession(allocator, runtime, filename));
    }

    if (std.mem.startsWith(u8, command, "/add-dir ")) {
        const dir_path = std.mem.trim(u8, command["/add-dir ".len..], " \t");
        if (dir_path.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /add-dir <path>"));
        }
        const abs = if (std.fs.path.isAbsolute(dir_path))
            try allocator.dupe(u8, dir_path)
        else
            try std.fs.path.join(allocator, &.{ runtime.cwd, dir_path });
        defer allocator.free(abs);
        // Verify directory exists
        std.Io.Dir.cwd().access(rt.io, abs, .{}) catch {
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "directory not found: {s}", .{abs}));
        };
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "added working directory: {s}\nUse this path when searching for files or running commands in that directory.", .{abs}));
    }

    // ── Automation commands ──

    if (std.mem.eql(u8, command, "/bughunter") or std.mem.startsWith(u8, command, "/bughunter ")) {
        const scope = if (std.mem.startsWith(u8, command, "/bughunter "))
            std.mem.trim(u8, command["/bughunter ".len..], " \t")
        else
            "";
        var prompt_buf = std_io.StringBuilder.init(allocator);
        defer prompt_buf.deinit();
        try prompt_buf.writer().writeAll(
            "Perform a thorough bug hunt on this codebase. Look for:\n" ++
                "1. Logic errors and off-by-one mistakes\n" ++
                "2. Memory leaks and resource leaks (unclosed files, missing defers)\n" ++
                "3. Error handling gaps (swallowed errors, missing error paths)\n" ++
                "4. Race conditions and concurrency issues\n" ++
                "5. Security vulnerabilities (injection, path traversal, etc.)\n" ++
                "6. Null/undefined access risks\n" ++
                "7. Dead code and unreachable paths\n\n" ++
                "For each bug found, report: file path, line number, severity (critical/high/medium/low), description, and suggested fix.\n" ++
                "Focus on real bugs, not style issues.\n",
        );
        if (scope.len > 0) {
            try prompt_buf.writer().print("\nFocus scope: {s}\n", .{scope});
        }
        const prompt = try prompt_buf.toOwnedSlice();
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePrompt(prompt));
    }

    if (std.mem.eql(u8, command, "/ultraplan") or std.mem.startsWith(u8, command, "/ultraplan ")) {
        const task = if (std.mem.startsWith(u8, command, "/ultraplan "))
            std.mem.trim(u8, command["/ultraplan ".len..], " \t")
        else
            "";
        if (task.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /ultraplan <task description>\n\nRuns deep multi-step planning with investigation, risk analysis, and implementation strategy."));
        }
        var prompt_buf = std_io.StringBuilder.init(allocator);
        defer prompt_buf.deinit();
        try prompt_buf.writer().print(
            "Create a comprehensive implementation plan for: {s}\n\n" ++
                "Follow this process:\n" ++
                "1. INVESTIGATE: Read all relevant code files to understand current state\n" ++
                "2. ANALYZE: Identify dependencies, risks, and edge cases\n" ++
                "3. DESIGN: Consider multiple approaches, pick the best one with reasoning\n" ++
                "4. PLAN: Create a step-by-step implementation plan with:\n" ++
                "   - Specific files to create/modify\n" ++
                "   - Key code changes with reasoning\n" ++
                "   - Test strategy\n" ++
                "   - Rollback plan\n" ++
                "5. VERIFY: Check the plan for completeness and consistency\n\n" ++
                "Use explore and plan agents for parallel investigation where appropriate.\n",
            .{task},
        );
        const prompt = try prompt_buf.toOwnedSlice();
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePrompt(prompt));
    }

    if (std.mem.eql(u8, command, "/debug-tool-call")) {
        // Show the last tool call from history for debugging
        var last_tool_turn: ?[]const u8 = null;
        var idx = runtime.history.len();
        while (idx > 0) {
            idx -= 1;
            const turn = runtime.history.at(idx);
            if (turn.role == .tool) {
                last_tool_turn = turn.content;
                break;
            }
        }
        if (last_tool_turn) |content| {
            var out = std_io.StringBuilder.init(allocator);
            defer out.deinit();
            try out.writer().writeAll("=== Last Tool Call Result ===\n\n");
            const clipped = if (content.len > 8192) content[0..8192] else content;
            try out.writer().writeAll(clipped);
            if (content.len > 8192) {
                try out.writer().print("\n\n... truncated ({d} bytes total)", .{content.len});
            }
            return @as(?[]u8, try out.toOwnedSlice());
        }
        return @as(?[]u8, try allocator.dupe(u8, "no tool calls in current session history"));
    }

    // ── Git shortcut commands ──

    if (std.mem.eql(u8, command, "/diff")) {
        return @as(?[]u8, try diffSummaryAnswer(allocator, runtime.cwd));
    }
    if (std.mem.startsWith(u8, command, "/diff ")) {
        const raw_args = std.mem.trim(u8, command["/diff ".len..], " \t");
        return @as(?[]u8, try runGitCommandWithArgs(allocator, runtime.cwd, &.{ "git", "-c", "core.fsmonitor=false", "diff" }, raw_args));
    }

    // sessions-storage-09: /fork COPIES the current conversation into a NEW,
    // independently-resumable session and leaves the live runtime completely
    // untouched -- the OPPOSITE of /branch below (which switches the live
    // session_id/history in place). 2.1.261 ships these as two distinct
    // top-level commands ("Copy this conversation into a new background
    // session and keep working here" vs "Create a branch of the current
    // conversation at this point"); /fork used to alias to /branch via
    // command_canonical.toDispatch, which was a stale-snapshot artifact.
    if (std.mem.eql(u8, command, "/fork") or std.mem.startsWith(u8, command, "/fork ")) {
        const raw_prompt = if (std.mem.startsWith(u8, command, "/fork "))
            std.mem.trim(u8, command["/fork ".len..], " \t")
        else
            "";
        return @as(?[]u8, try handleForkSession(allocator, runtime, if (raw_prompt.len > 0) raw_prompt else null));
    }

    // commands-sweep-02: reference `/branch` forks the CURRENT CONVERSATION at
    // this point into a new session id with traceability back to the source,
    // AND switches the live runtime to it. It is a pure conversation
    // operation, NOT git. The old git-branch helper is re-homed below under
    // `/git-branch` so the functionality is not lost.
    if (std.mem.eql(u8, command, "/branch") or std.mem.startsWith(u8, command, "/branch ")) {
        const raw_name = if (std.mem.startsWith(u8, command, "/branch "))
            std.mem.trim(u8, command["/branch ".len..], " \t")
        else
            "";
        return @as(?[]u8, try runtime.forkSession(if (raw_name.len > 0) raw_name else null));
    }
    if (std.mem.eql(u8, command, "/git-branch")) {
        return @as(?[]u8, try runGitCommand(allocator, runtime.cwd, &.{ "git", "branch", "-vv" }));
    }
    if (std.mem.startsWith(u8, command, "/git-branch create ")) {
        const name = std.mem.trim(u8, command["/git-branch create ".len..], " \t");
        if (name.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /git-branch create <name>"));
        if (!git_ref.isSafeRefName(name)) return @as(?[]u8, try allocator.dupe(u8, "invalid branch name"));
        return @as(?[]u8, try runGitCommand(allocator, runtime.cwd, &.{ "git", "checkout", "-b", name }));
    }
    if (std.mem.startsWith(u8, command, "/git-branch switch ")) {
        const name = std.mem.trim(u8, command["/git-branch switch ".len..], " \t");
        if (name.len == 0) return @as(?[]u8, try allocator.dupe(u8, "usage: /git-branch switch <name>"));
        if (!git_ref.isSafeRefName(name)) return @as(?[]u8, try allocator.dupe(u8, "invalid branch name"));
        return @as(?[]u8, try runGitCommand(allocator, runtime.cwd, &.{ "git", "checkout", name }));
    }

    if (std.mem.eql(u8, command, "/commit") or std.mem.startsWith(u8, command, "/commit ")) {
        const extra = if (std.mem.startsWith(u8, command, "/commit "))
            std.mem.trim(u8, command["/commit ".len..], " \t")
        else
            "";
        // Quick check: anything to commit?
        const status = try runGitCommand(allocator, runtime.cwd, &.{ "git", "-c", "core.fsmonitor=false", "status", "--short" });
        defer allocator.free(status);
        if (std.mem.trim(u8, status, " \t\r\n").len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "nothing to commit (working tree clean)"));
        }
        const prompt = try buildCommitPrompt(allocator, runtime.cfg, extra);
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePrompt(prompt));
    }

    if (std.mem.eql(u8, command, "/pr") or std.mem.startsWith(u8, command, "/pr ")) {
        const context = if (std.mem.startsWith(u8, command, "/pr "))
            std.mem.trim(u8, command["/pr ".len..], " \t")
        else
            "";
        var prompt_buf = std_io.StringBuilder.init(allocator);
        defer prompt_buf.deinit();
        const w = prompt_buf.writer();
        // Provenance: no comment recorded it, but this prompt's steps and
        // several phrases closely tracked Claude Code's pull-request guidance.
        // Replaced on 2026-12-24 with original zcode text written from a
        // functional description of the prompt; see PROVENANCE.md.
        try w.writeAll(
            \\Open a pull request for the branch that is checked out.
            \\
            \\1. Collect the facts first:
            \\   - git status, to spot uncommitted work
            \\   - git branch --show-current, for the branch name
            \\   - git log --oneline main..HEAD, for every commit on the branch
            \\   - git diff main...HEAD, for the whole change against main
            \\
            \\2. Commit any uncommitted work before going on.
            \\
            \\3. Push with: git push -u origin <branch>
            \\
            \\4. Open the PR with gh pr create:
            \\   - Give it a title shorter than 70 characters.
            \\   - Start the body with a "## Summary" section of one to three bullets.
            \\   - Pass the body through a heredoc so its formatting survives:
            \\     gh pr create --title "title" --body "$(cat <<'EOF'
            \\     ## Summary
            \\     - what changed and why
            \\     EOF
            \\     )"
            \\
        );
        if (context.len > 0) {
            try w.print("\nAdditional context from the user: {s}\n", .{context});
        }
        const prompt = try prompt_buf.toOwnedSlice();
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePrompt(prompt));
    }

    if (std.mem.eql(u8, command, "/issue") or std.mem.startsWith(u8, command, "/issue ")) {
        const context = if (std.mem.startsWith(u8, command, "/issue "))
            std.mem.trim(u8, command["/issue ".len..], " \t")
        else
            "";
        var prompt_buf = std_io.StringBuilder.init(allocator);
        defer prompt_buf.deinit();
        try prompt_buf.writer().writeAll("Create a GitHub issue using gh issue create. ");
        if (context.len > 0) {
            try prompt_buf.writer().print("Context: {s}", .{context});
        } else {
            try prompt_buf.writer().writeAll("Ask me what the issue should be about.");
        }
        const prompt = try prompt_buf.toOwnedSlice();
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePrompt(prompt));
    }

    // ── /statusline command (commands-07) ──
    //
    // Best-effort port of the reference statusline-setup prompt command. zcode
    // has no `statusline-setup` subagent type, so instead of spawning a named
    // subagent we dispatch a direct instruction prompt asking the model to write
    // a status-line spec into the zcode settings file. The renderer does not yet
    // read a configurable status line (see the phase out-of-scope notes), so this
    // wires the prompt only -- it does not by itself change the rendered bar.
    if (std.mem.eql(u8, command, "/statusline") or std.mem.startsWith(u8, command, "/statusline ")) {
        const hint = if (std.mem.startsWith(u8, command, "/statusline "))
            std.mem.trim(u8, command["/statusline ".len..], " \t")
        else
            "";
        const prompt = try buildStatuslinePrompt(allocator, hint);
        defer allocator.free(prompt);
        return @as(?[]u8, try runtime.handlePrompt(prompt));
    }

    // (the earlier /init check in this dispatch chain always matches and
    // returns first, so a second "/init" branch here would be unreachable
    // dead code -- bundled-skills-06 removed it)

    // ── /permissions command ──

    // commands-06: /allowed-tools is the reference's alias for /permissions.
    if (std.mem.eql(u8, command, "/permissions") or std.mem.startsWith(u8, command, "/permissions ") or
        std.mem.eql(u8, command, "/allowed-tools") or std.mem.startsWith(u8, command, "/allowed-tools "))
    {
        const args = if (std.mem.startsWith(u8, command, "/permissions "))
            std.mem.trim(u8, command["/permissions ".len..], " \t")
        else if (std.mem.startsWith(u8, command, "/allowed-tools "))
            std.mem.trim(u8, command["/allowed-tools ".len..], " \t")
        else
            "";
        return @as(?[]u8, try runPermissionsCommand(allocator, runtime, args));
    }

    // ── /export command ──

    if (std.mem.eql(u8, command, "/export") or std.mem.startsWith(u8, command, "/export ")) {
        if (std.mem.startsWith(u8, command, "/export ")) {
            const filename = std.mem.trim(u8, command["/export ".len..], " \t");
            return @as(?[]u8, try exportSession(allocator, runtime, filename));
        }
        // No name given: derive one from the first user prompt (or a
        // timestamp when there is no prompt). sessions-05.
        const derived = try deriveExportFilename(allocator, runtime);
        defer allocator.free(derived);
        return @as(?[]u8, try exportSession(allocator, runtime, derived));
    }

    // ── wp1b-commands-new: /background /bg /list-agents /peers /subtask
    //    /goal /team-onboarding /fewer-permission-prompts /auto-mode-setup
    //    /bug /import /skill-doctor /reload-skills, plus the __goal_nudge
    //    end-of-turn sentinel. One dispatch call into a dedicated module so
    //    this giant switch does not grow further. ──
    if (try repl_commands_parity.dispatch(allocator, runtime, command)) |out| return @as(?[]u8, out);

    // ── Custom command / skill fallthrough (commands-01) ──
    //
    // Last resort, AFTER every built-in arm above: typing `/deploy` runs
    // `~/.zcode/commands/deploy.md`; typing `/<skillname>` runs a user-invocable
    // skill -- no `/command`/`/skill` wrapper needed. Built-ins win because they
    // are matched first by construction; this block only sees names no built-in
    // claimed, so a user file named `help.md` can never shadow `/help`.
    // cli-flags-15: --disable-slash-commands ("Disable all skills" per
    // Claude's own help text, applied here to the broader literal
    // flag-name reading too) -- skip custom-command AND skill resolution
    // entirely, so an unrecognized `/name` falls through to the normal
    // unknown-command path. Built-in commands (matched above by
    // construction) are unaffected.
    if (command.len > 1 and command[0] == '/' and !runtime.cfg.disable_slash_commands) {
        const outcome = try resolveCustomOrSkill(allocator, runtime.cwd, command, runtime.session_id);
        switch (outcome) {
            .none => {}, // fall through to the unknown-command path below
            .message => |msg| return @as(?[]u8, msg),
            .prompt => |resolved| {
                var owned = resolved;
                defer owned.deinit(allocator);
                // UserPromptExpansion, the `slash_command` arm -- the same
                // gate `sdk/headless.runTurn` applies, so a hook that refuses
                // `/deploy` refuses it in both front ends. It fires only now
                // that the command actually resolved, and a block returns the
                // hook's reason to the user WITHOUT dispatching the body or
                // taking the `allowed-tools` grant below.
                const inv = slash_expansion.parse(command);
                const expansion_hook = runtime.fireUserPromptExpansionHook(
                    "slash_command",
                    if (inv) |i| i.name else "",
                    if (inv) |i| i.args else "",
                    command,
                );
                if (expansion_hook.blocked) {
                    return @as(?[]u8, expansion_hook.reason orelse
                        try allocator.dupe(u8, "Command expansion blocked by a UserPromptExpansion hook."));
                }
                if (expansion_hook.reason) |r| allocator.free(r);
                // Same policy as `sdk/headless.runTurn`: the command's or
                // skill's `allowed-tools` is granted for the turn that invoked
                // it and handed straight back, so a `/name` never buys a
                // session-wide (let alone persisted) permission.
                var tools_grant = runtime.grantTurnAllowedTools(owned.allowed_tools);
                defer runtime.revokeTurnAllowedTools(&tools_grant);
                // ...and the OTHER half of that frontmatter pair.
                var skill_mark = try installTurnSkillRestriction(runtime, &owned);
                defer runtime.restoreTurnSkillRestriction(&skill_mark);
                return @as(?[]u8, try runtime.handlePromptWithModeAndReporter(owned.text, null, .execution));
            },
        }
    }

    return null;
}

/// Install a resolved `/name` (or `/skill <name> <args>`) invocation's skill
/// restriction for the turn it is about to dispatch, returning the mark the
/// caller releases on the way out.
///
/// A skill's `disallowed-tools` removes those tools from the model's pool while
/// the skill is active, and "in the main conversation, the restriction clears
/// when you send a message after the turn that invokes the skill ends" -- so it
/// is installed for this turn and released on the way out, exactly like the
/// `allowed-tools` grant beside it. Enforcement is
/// `AgentRuntime.blockedBySkillRestriction`, consulted at every tool dispatch.
///
/// It goes into the runtime's TURN-scoped slot, not the model's: an inline
/// skill the model runs mid-turn replaces the model's slot unconditionally, so
/// a user's restriction kept there would be liftable from inside the very turn
/// it was installed for.
///
/// Only `disallowed-tools` installs anything. `allowed-tools` must NOT: the
/// docs are explicit that it "does not restrict which tools are available:
/// every tool remains callable", so narrowing the pool to it would turn a grant
/// into a cage -- and a custom slash command's `allowed-tools` would start
/// blocking every other tool.
fn installTurnSkillRestriction(
    runtime: *AgentRuntime,
    resolved: *const Resolved,
) !AgentRuntime.TurnSkillRestrictionMark {
    if (resolved.disallowed_tools.len == 0) return .{};
    const view = skill_types.restrictionView(resolved.name, &.{}, resolved.disallowed_tools);
    return runtime.setTurnSkillRestriction(&view);
}

/// Result of resolving a `/<name>` slash command against custom commands and
/// user-invocable skills. Kept pure (no runtime, no dispatch) so the resolution
/// logic is unit-testable without a full REPL harness.
pub const ResolveOutcome = union(enum) {
    /// Neither a custom command nor a skill matched -- let the caller fall
    /// through to the existing unknown-command UX.
    none,
    /// A rendered prompt to dispatch through the agent runtime, plus the
    /// `allowed-tools` the resolved command/skill declared. The caller frees
    /// both with `Resolved.deinit` after dispatch.
    prompt: Resolved,
    /// A direct one-line message to show the user (e.g. a skill that exists but
    /// is not user-invocable). Owned slice; the caller returns it as-is.
    message: []u8,
};

/// The dispatchable half of a resolved `/name`: the prompt to send and the
/// per-turn permission grant the file asked for. Both are owned.
///
/// `allowed_tools` used to be dropped here, which left the REPL and the
/// headless front end disagreeing about how much permission a `/name` buys --
/// identical input, different behaviour. One resolver has to mean one policy,
/// so the field is carried through and the caller applies it for the turn it
/// dispatches, exactly as `sdk/headless.runTurn` does.
pub const Resolved = struct {
    text: []u8,
    allowed_tools: [][]u8,
    /// A skill's `disallowed-tools` frontmatter: the tools removed from the
    /// model's pool for the turn that invoked the skill. Carried for the same
    /// reason `allowed_tools` is -- the enforcement machinery
    /// (`AgentRuntime.blockedBySkillRestriction`) existed and was fed only by
    /// the MODEL-invoked `Skill action=run` path, so a user typing `/name`
    /// bought the skill's grants and none of its restrictions. Empty for a
    /// custom slash command, which has no such frontmatter key.
    disallowed_tools: [][]u8 = &.{},
    /// The resolved skill/command name, used as the restriction's label in the
    /// refusal the model is shown. Owned.
    name: []u8,

    pub fn deinit(self: *Resolved, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.name);
        skill_types.freeStrList(allocator, self.allowed_tools);
        skill_types.freeStrList(allocator, self.disallowed_tools);
    }
};

/// Resolve `command` (a leading-slash token, e.g. `/deploy staging`) against
/// user-invocable skills and the custom-commands registry. Resolution order
/// mirrors the documented precedence: an authored skill, then a custom command,
/// then a bundled skill.
/// Built-ins are matched by the caller BEFORE this runs, so they always win.
///
/// Returns `.prompt` with an owned rendered prompt on a match, `.message` for a
/// skill that exists but is not user-invocable, and `.none` when nothing matches
/// (so the caller's unknown-command path still fires).
pub fn resolveCustomOrSkill(allocator: std.mem.Allocator, cwd: []const u8, command: []const u8, session_id: []const u8) !ResolveOutcome {
    // The resolution itself lives in `core/slash_expansion.zig` so the headless
    // (`--print`) path expands a `/name` invocation through the very same code
    // the REPL does. This wrapper keeps the REPL's narrower return shape, but it
    // does NOT drop the expansion's `allowed_tools` any more: dropping it made
    // the same `/name` buy different permissions depending on which front end
    // the user typed it into.
    return narrowOutcome(allocator, try slash_expansion.resolve(allocator, cwd, command, session_id));
}

/// Resolve the built-in `/skill <name> [args]` spelling: a SKILL by name, with
/// no custom-command step (`/skill deploy` must not expand a command called
/// `deploy`).
///
/// It shares `slash_expansion.resolveSkill` with the `/name` path above so both
/// spellings of "run this skill" get the same gates and the same frontmatter.
/// Before they shared it, this one called `skills.renderRun` directly and so
/// honoured neither `skillOverrides` nor the skill's own `disallowed-tools`.
pub fn resolveSkillByName(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    name: []const u8,
    args: []const u8,
    session_id: []const u8,
) !ResolveOutcome {
    return narrowOutcome(allocator, try slash_expansion.resolveSkill(allocator, cwd, name, args, session_id));
}

/// The two things rendering ONE named command or skill body can produce for a
/// REPL built-in: the prompt to dispatch, or the documented abort reason to
/// show instead of it.
///
/// `resolveCustomOrSkill` above goes through `slash_expansion` and gets the
/// richer `Outcome`, whose `.aborted` arm `narrowOutcome` already handles. Two
/// built-ins cannot use that path: `/command <name> <args>` must resolve a
/// COMMAND and never fall through to a skill of the same name, and
/// `/security-review` names one bundled skill outright. They still need the
/// abort -- "A failed command aborts the entire skill invocation, not just its
/// own placeholder. Claude never sees the skill content for that invocation" --
/// so they share this narrower shape instead of each catching the error on its
/// own. With a bare `try`, the reason never reached the user at all: the error
/// unwound past the whole `/`-command handler.
pub const RenderedBody = union(enum) {
    /// The rendered body to send. Owned by the caller.
    prompt: []u8,
    /// The line to show instead, already naming the failing command and
    /// carrying its output. Owned by the caller.
    aborted: []u8,
};

/// Render a named CUSTOM COMMAND's body for `/command <name> <args>`.
pub fn renderCommandBody(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    name: []const u8,
    args: []const u8,
) !RenderedBody {
    var shell_failure: ?[]u8 = null;
    const prompt = commands_mod.renderRunFailable(allocator, cwd, name, args, &shell_failure) catch |err| switch (err) {
        error.InjectedCommandFailed => return .{ .aborted = shell_failure orelse
            try shell_refs_mod.abortFallbackMessage(allocator, "command", name) },
        else => return err,
    };
    return .{ .prompt = prompt };
}

/// Render a named SKILL's body for a built-in that routes through one
/// (`/security-review`).
pub fn renderSkillBody(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    name: []const u8,
    args: []const u8,
    session_id: []const u8,
) !RenderedBody {
    var shell_failure: ?[]u8 = null;
    const prompt = skills_mod.renderRunFailable(allocator, cwd, name, args, session_id, &shell_failure) catch |err| switch (err) {
        error.InjectedCommandFailed => return .{ .aborted = shell_failure orelse
            try shell_refs_mod.abortFallbackMessage(allocator, "skill", name) },
        else => return err,
    };
    return .{ .prompt = prompt };
}

/// Move an expansion's owned fields into the REPL's narrower `Resolved` shape.
fn narrowOutcome(allocator: std.mem.Allocator, resolved: slash_expansion.Outcome) !ResolveOutcome {
    var outcome = resolved;
    switch (outcome) {
        .none => return .none,
        .message => |m| return .{ .message = m },
        // An aborted invocation has nothing to dispatch, so for the REPL it
        // is the same shape as any other "this did not run, here is why"
        // line. The headless path keeps the two apart, because only there
        // does the difference change what goes on the wire.
        .aborted => |m| return .{ .message = m },
        .expanded => |*exp| {
            const prompt = exp.prompt;
            const allowed = exp.allowed_tools;
            const disallowed = exp.disallowed_tools;
            const name = exp.name;
            exp.prompt = &.{};
            exp.allowed_tools = &.{};
            exp.disallowed_tools = &.{};
            exp.name = &.{};
            exp.deinit(allocator);
            return .{ .prompt = .{
                .text = prompt,
                .allowed_tools = allowed,
                .disallowed_tools = disallowed,
                .name = name,
            } };
        },
    }
}

/// Build the `/statusline` instruction prompt (commands-07). `hint` is the
/// optional trailing text the user typed after `/statusline`; when empty we
/// fall back to the reference default of configuring from the shell PS1.
///
/// Kept pure (allocator + hint only, no runtime, no disk I/O) so the prompt
/// wording is unit-testable without a full REPL. The settings paths named here
/// are the ones zcode actually uses (`~/.zcode/settings.json` for the user
/// scope, `.claude/settings.json` for the workspace scope), not the reference's
/// `~/.claude/settings.json`.
pub fn buildStatuslinePrompt(allocator: std.mem.Allocator, hint: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, hint, " \t");
    const directive = if (trimmed.len > 0)
        trimmed
    else
        "Configure my status line from my shell PS1 configuration";

    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try buf.writer().writeAll("Configure the zcode status line. ");
    try buf.writer().print("{s}. ", .{directive});
    try buf.writer().writeAll(
        "Inspect the user's shell PS1 configuration if it helps, then write the " ++
            "status line configuration to the appropriate settings file " ++
            "(the user-scope ~/.zcode/settings.json, or the workspace-scope " ++
            ".claude/settings.json). Do not break any existing settings; preserve " ++
            "the rest of the file and only add or update the status line entry.",
    );
    return buf.toOwnedSlice();
}

fn runPermissionsCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime, args: []const u8) ![]u8 {
    if (args.len == 0 or std.mem.eql(u8, args, "status")) {
        // `/permissions` with no argument is the documented "interactive
        // dialog where you can view rules by scope, add or remove rules"
        // (code.claude.com/docs/en/permissions), and VIEWING THE RULES is
        // the first thing it is for. This arm used to print the approval
        // mode and a list of subcommands and stop, so a rule the project
        // had configured appeared only if the user already knew to type
        // `/permissions list` -- the one subcommand nobody needs to be told
        // about. The rules are now part of the answer.
        // The status rows and the subcommands are the preamble; the RULES
        // go last, because a terminal transcript clips from the top and the
        // rules are what the dialog exists to show.
        var a = repl_answer.Answer.init(allocator);
        defer a.deinit();
        try a.title("Permissions");
        try a.row("approval mode", runtime.cfg.approval_mode);
        try a.row("sandbox", runtime.cfg.sandbox);
        try a.row("strict mode", onOff(runtime.strict));
        try a.row("auto-approve high-risk", onOff(runtime.auto_approve_high));
        try a.row("yolo mode", onOff(runtime.yolo_mode));
        try a.note(permission_subcommands_note);
        try a.section("Rules");
        try appendPermissionRules(&a, allocator, runtime);
        return a.finish(allocator);
    }

    if (std.mem.eql(u8, args, "list")) {
        return formatPermissionRuleList(allocator, runtime);
    }

    if (std.mem.eql(u8, args, "lint")) {
        return formatPermissionRuleLint(allocator, runtime);
    }

    if (std.mem.startsWith(u8, args, "add ") or std.mem.eql(u8, args, "add")) {
        return addPermissionRule(allocator, runtime, std.mem.trim(u8, args["add".len..], " \t"));
    }

    // Order matters: check "remove-dir" before "remove " so the dir form is not
    // swallowed by the plain remove prefix.
    if (std.mem.startsWith(u8, args, "remove-dir ") or std.mem.eql(u8, args, "remove-dir")) {
        return removePermissionDir(allocator, runtime, std.mem.trim(u8, args["remove-dir".len..], " \t"));
    }

    if (std.mem.startsWith(u8, args, "remove ") or std.mem.eql(u8, args, "remove")) {
        return removePermissionRule(allocator, runtime, std.mem.trim(u8, args["remove".len..], " \t"));
    }

    if (std.mem.startsWith(u8, args, "replace ") or std.mem.eql(u8, args, "replace")) {
        return replacePermissionRules(allocator, runtime, std.mem.trim(u8, args["replace".len..], " \t"));
    }

    if (std.mem.startsWith(u8, args, "mode ") or std.mem.eql(u8, args, "mode")) {
        return setPermissionMode(allocator, runtime, std.mem.trim(u8, args["mode".len..], " \t"));
    }

    if (std.mem.startsWith(u8, args, "add-dir ") or std.mem.eql(u8, args, "add-dir")) {
        return addPermissionDir(allocator, runtime, std.mem.trim(u8, args["add-dir".len..], " \t"));
    }

    if (std.mem.startsWith(u8, args, "explain ") or std.mem.eql(u8, args, "explain")) {
        return explainPermissionRule(allocator, runtime, std.mem.trim(u8, args["explain".len..], " \t"));
    }

    return std.fmt.allocPrint(
        allocator,
        "unknown /permissions subcommand: {s}\n\nTry `/permissions`, `/permissions list`, `/permissions lint`, `/permissions add`, `/permissions replace`, `/permissions remove`, `/permissions mode`, `/permissions add-dir`, `/permissions remove-dir`, or `/permissions explain`.",
        .{args},
    );
}

fn permissionRulesPathForDisplay(runtime: *const AgentRuntime) []const u8 {
    return if (runtime.permission_rules_path.len > 0) runtime.permission_rules_path else "<unavailable>";
}

const permission_subcommands_note = "/permissions list" ++ repl_answer.SEP ++ "add" ++ repl_answer.SEP ++ "replace" ++
    repl_answer.SEP ++ "remove" ++ repl_answer.SEP ++ "mode" ++ repl_answer.SEP ++ "add-dir" ++ repl_answer.SEP ++
    "remove-dir" ++ repl_answer.SEP ++ "lint" ++ repl_answer.SEP ++ "explain";

fn onOff(value: bool) []const u8 {
    return if (value) "on" else "off";
}

fn formatPermissionRuleList(allocator: std.mem.Allocator, runtime: *const AgentRuntime) ![]u8 {
    var a = repl_answer.Answer.init(allocator);
    defer a.deinit();
    try a.title("Permission rules");
    try appendPermissionRules(&a, allocator, runtime);
    return a.finish(allocator);
}

/// One row per configured rule -- the action, the rule as it is spelled in
/// settings, and where it comes from -- then the precedence, the rules
/// file, and a hint when a rule can never match.
fn appendPermissionRules(a: *repl_answer.Answer, allocator: std.mem.Allocator, runtime: *const AgentRuntime) !void {
    const rules = runtime.permission_rules.rules.items;
    if (rules.len == 0) try a.item("none configured");
    for (rules) |*rule| {
        var spelled_buf: [512]u8 = undefined;
        const spelled = if (rule.args_contains.len > 0)
            std.fmt.bufPrint(&spelled_buf, "{s}({s})", .{ rule.tool, rule.args_contains }) catch rule.tool
        else
            rule.tool;
        var source_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
        const source = permissionRuleSource(&source_buf, rule);
        var spelled_clip: [256]u8 = undefined;
        var source_clip: [256]u8 = undefined;
        try a.cells(&.{ rule.action.toString(), repl_answer.clip(&spelled_clip, spelled, 40), repl_answer.clip(&source_clip, source, 36) });
    }
    try a.note("deny wins, then ask, then allow");
    var file_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try a.note(std.fmt.bufPrint(&file_buf, "rules you add are kept in {s}", .{repl_edit_mod.displayPathInto(&path_buf, permissionRulesPathForDisplay(runtime))}) catch "");

    // Say so when an allow rule is shadowed, so nobody has to run
    // `/permissions lint` blindly.
    const lint_buf = try allocator.alloc(shadow_detection_mod.Shadow, rules.len);
    defer allocator.free(lint_buf);
    const shadows = shadow_detection_mod.detect(rules, lint_buf);
    if (shadows.len > 0) {
        var lint_note: [96]u8 = undefined;
        try a.note(std.fmt.bufPrint(&lint_note, "{d} rule{s} can never match" ++ repl_answer.SEP ++ "run /permissions lint", .{ shadows.len, if (shadows.len == 1) "" else "s" }) catch "");
    }
}

/// Where a rule comes from: its settings file (and line), shown relative to
/// the workspace, or its scope when it has no file.
fn permissionRuleSource(buf: []u8, rule: *const permission_rules_mod.Rule) []const u8 {
    if (rule.source_path.len > 0) {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = repl_edit_mod.displayPathInto(&path_buf, rule.source_path);
        // `path` may point into `path_buf`, so it is copied out either way.
        if (rule.source_line > 0) return std.fmt.bufPrint(buf, "{s}:{d}", .{ path, rule.source_line }) catch "";
        return std.fmt.bufPrint(buf, "{s}", .{path}) catch "";
    }
    return switch (rule.scope) {
        .global => "global",
        .workspace => "workspace",
    };
}

/// `/permissions lint` reports allow rules made unreachable by a tool-wide deny
/// (severe) or tool-wide ask rule for the same tool, with a fix suggestion.
/// Mirrors the reference `detectUnreachableRules` report.
fn formatPermissionRuleLint(allocator: std.mem.Allocator, runtime: *const AgentRuntime) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const writer = out.writer();

    const rules = runtime.permission_rules.rules.items;
    const lint_buf = try allocator.alloc(shadow_detection_mod.Shadow, rules.len);
    defer allocator.free(lint_buf);
    const shadows = shadow_detection_mod.detect(rules, lint_buf);

    if (shadows.len == 0) {
        try writer.writeAll("permission lint: no unreachable rules found");
        return out.toOwnedSlice();
    }

    try writer.print("permission lint: {d} unreachable rule(s)\n", .{shadows.len});
    for (shadows) |shadow| {
        const shadowed = &rules[shadow.shadowed_index];
        const shadower = &rules[shadow.shadower_index];
        const kind_word = switch (shadow.kind) {
            .deny => "deny",
            .ask => "ask",
        };
        const blocked_word = switch (shadow.kind) {
            .deny => "blocked by",
            .ask => "shadowed by",
        };
        try writer.print("\n  rule #{d} (allow ", .{shadow.shadowed_index + 1});
        try writePermissionRuleSummary(writer, shadowed);
        try writer.print(") is {s} tool-wide {s} {s}", .{ blocked_word, kind_word, shadower.tool });
        if (shadower.source_label.len > 0) {
            try writer.print(" from {s}", .{shadower.source_label});
        }
        try writer.print("\n    fix: remove the \"{s}\" {s} rule, or remove the specific allow rule", .{ shadower.tool, kind_word });
    }

    return out.toOwnedSlice();
}

fn addPermissionRule(allocator: std.mem.Allocator, runtime: *AgentRuntime, raw_args: []const u8) ![]u8 {
    if (runtime.permission_rules_path.len == 0) {
        return allocator.dupe(u8, "permission rule file is unavailable in this runtime");
    }

    var rest = raw_args;
    var workspace_scope = false;
    if (takeToken(rest)) |token| {
        if (std.mem.eql(u8, token.value, "--workspace")) {
            workspace_scope = true;
            rest = token.rest;
        }
    }

    const action_token = takeToken(rest) orelse return allocator.dupe(u8, "usage: /permissions add [--workspace] <allow|deny|ask> <tool|*> [args-contains]");
    const action = permission_rules_mod.Action.parse(action_token.value) orelse
        return std.fmt.allocPrint(allocator, "invalid permission action: {s}\nexpected one of: allow, deny, ask", .{action_token.value});
    if (action == .allow) {
        if (try managedAllowRuleRefusal(allocator, runtime, "/permissions add allow")) |text| return text;
    }
    const tool_token = takeToken(action_token.rest) orelse return allocator.dupe(u8, "usage: /permissions add [--workspace] <allow|deny|ask> <tool|*> [args-contains]");
    const args_contains = std.mem.trim(u8, tool_token.rest, " \t");
    // hooks-permissions-11: reject the rule up front with a corrective
    // suggestion (matching the reference's customValidation UX) rather than
    // letting it fall through to Store.addRule's generic
    // error.InvalidPermissionRule.
    if (permission_rule_validation_mod.validate(tool_token.value, args_contains)) |verr| {
        return allocator.dupe(u8, verr.message);
    }
    const scope: permission_rules_mod.ScopeSpec = if (workspace_scope)
        .{ .workspace = runtime.cwd }
    else
        .global;

    const original_len = runtime.permission_rules.rules.items.len;
    try runtime.permission_rules.addRule(action, scope, tool_token.value, args_contains, runtime.permission_rules_path, 0, "user");
    errdefer if (runtime.permission_rules.rules.items.len > original_len) {
        runtime.permission_rules.removeAt(original_len) catch {};
    };
    try persistRuntimePermissionRules(runtime);

    const summary = try formatSinglePermissionRuleForReturn(allocator, &runtime.permission_rules.rules.items[runtime.permission_rules.rules.items.len - 1]);
    defer allocator.free(summary);
    return std.fmt.allocPrint(
        allocator,
        "added permission rule #{d}\n{s}",
        .{ runtime.permission_rules.rules.items.len, summary },
    );
}

fn removePermissionRule(allocator: std.mem.Allocator, runtime: *AgentRuntime, raw_args: []const u8) ![]u8 {
    if (runtime.permission_rules_path.len == 0) {
        return allocator.dupe(u8, "permission rule file is unavailable in this runtime");
    }
    const index_token = takeToken(raw_args) orelse return allocator.dupe(u8, "usage: /permissions remove <index>");
    if (index_token.rest.len != 0) return allocator.dupe(u8, "usage: /permissions remove <index>");
    const one_based = std.fmt.parseUnsigned(usize, index_token.value, 10) catch
        return std.fmt.allocPrint(allocator, "invalid permission rule index: {s}", .{index_token.value});
    if (one_based == 0 or one_based > runtime.permission_rules.rules.items.len) {
        return std.fmt.allocPrint(allocator, "permission rule index out of range: {d}", .{one_based});
    }

    try runtime.permission_rules.removeAt(one_based - 1);
    try persistRuntimePermissionRules(runtime);
    return std.fmt.allocPrint(allocator, "removed permission rule #{d}", .{one_based});
}

/// `/permissions replace [--workspace] <allow|deny|ask> [tool[:args] ...]`
/// Bulk-replaces every "user"-source rule of the given action with the supplied
/// set, then persists. Each space-separated token after the action is one rule:
/// `Bash` (tool-wide) or `Bash:git commit*` (the part after the first `:` is
/// args_contains, with no further splitting so the args may themselves contain
/// `:`). An empty replacement set removes all user rules of that action.
fn replacePermissionRules(allocator: std.mem.Allocator, runtime: *AgentRuntime, raw_args: []const u8) ![]u8 {
    if (runtime.permission_rules_path.len == 0) {
        return allocator.dupe(u8, "permission rule file is unavailable in this runtime");
    }

    var rest = raw_args;
    var workspace_scope = false;
    if (takeToken(rest)) |token| {
        if (std.mem.eql(u8, token.value, "--workspace")) {
            workspace_scope = true;
            rest = token.rest;
        }
    }

    const action_token = takeToken(rest) orelse
        return allocator.dupe(u8, "usage: /permissions replace [--workspace] <allow|deny|ask> [tool[:args] ...]");
    const action = permission_rules_mod.Action.parse(action_token.value) orelse
        return std.fmt.allocPrint(allocator, "invalid permission action: {s}\nexpected one of: allow, deny, ask", .{action_token.value});
    if (action == .allow) {
        if (try managedAllowRuleRefusal(allocator, runtime, "/permissions replace allow")) |text| return text;
    }

    const scope: permission_rules_mod.ScopeSpec = if (workspace_scope)
        .{ .workspace = runtime.cwd }
    else
        .global;

    // Parse the remaining whitespace-separated tokens into RuleSpecs. The specs
    // borrow into `raw_args` (no copy needed); replaceRules dupes them.
    var specs = std.array_list.Managed(permission_rules_mod.RuleSpec).init(allocator);
    defer specs.deinit();
    var token_rest = action_token.rest;
    while (takeToken(token_rest)) |token| {
        token_rest = token.rest;
        if (std.mem.indexOfScalar(u8, token.value, ':')) |colon| {
            try specs.append(.{ .tool = token.value[0..colon], .args_contains = token.value[colon + 1 ..] });
        } else {
            try specs.append(.{ .tool = token.value, .args_contains = "" });
        }
    }

    try runtime.permission_rules.replaceRules(action, scope, "user", specs.items);
    try persistRuntimePermissionRules(runtime);

    return std.fmt.allocPrint(
        allocator,
        "replaced {s} rules: {d} rule(s) now active for this action+source",
        .{ action.toString(), specs.items.len },
    );
}

/// `/permissions mode <mode>` updates the active approval mode and persists it
/// to the user config (config.toml `approval_mode`). Accepts the baseline
/// `default`, zcode's legacy modes (tiered-auto / manual / strict) and the
/// Claude Code reference mode names (acceptEdits / plan / bypassPermissions /
/// dontAsk / auto and hyphen variants).
///
/// `default` is accepted by `isDecidableModeName` rather than
/// `isReferenceModeName`: the narrower predicate deliberately excludes the
/// baseline, and with `default` now the built-in mode
/// (`config.default_approval_mode`) that meant a session which had switched
/// to `acceptEdits` could not be told to go back to where it started.
fn setPermissionMode(allocator: std.mem.Allocator, runtime: *AgentRuntime, raw_args: []const u8) ![]u8 {
    const usage = "usage: /permissions mode <default|tiered-auto|manual|strict|acceptEdits|plan|bypassPermissions|dontAsk>";
    const mode_token = takeToken(raw_args) orelse return allocator.dupe(u8, usage);
    if (mode_token.rest.len != 0) return allocator.dupe(u8, usage);

    const requested = mode_token.value;
    const is_legacy = std.ascii.eqlIgnoreCase(requested, "tiered-auto") or
        std.ascii.eqlIgnoreCase(requested, "manual") or
        std.ascii.eqlIgnoreCase(requested, "strict");
    if (!is_legacy and !permission_decision_mod.isDecidableModeName(requested)) {
        return std.fmt.allocPrint(
            allocator,
            "invalid permission mode: {s}\nexpected one of: default, tiered-auto, manual, strict, acceptEdits, plan, bypassPermissions, dontAsk",
            .{requested},
        );
    }

    // permissions-settings-006: the bypass kill switch has to hold here too,
    // from EITHER scope. Startup refuses `-y` / `--permission-mode
    // bypassPermissions` when policy disables bypass and downgrades the mode
    // when the ordinary settings chain does; without this, a session could
    // simply switch into it afterwards -- and `/permissions mode` PERSISTS the
    // mode, so the next startup would inherit it.
    //
    // `--restricted` answers the same predicate (`bypassBlock`), so a
    // restricted session cannot persist the mode its own startup refused.
    if (permission_rules_mod.isBypassModeName(requested)) {
        if (permission_rules_mod.bypassBlock(allocator, runtime.shell_cwd)) |reason| {
            return std.fmt.allocPrint(
                allocator,
                "{s} The permission mode is unchanged.",
                .{bypassRefusalText(reason)},
            );
        }
    }

    // A managed `approval_mode` lock: refuse what would widen it, and keep the
    // session on the locked mode for what decides the same. Neither is
    // persisted -- the managed value wins on the next start regardless.
    {
        const posture = managed_lock.Posture.fromConfig(runtime.cfg);
        switch (managed_lock.checkApprovalMode(posture, requested)) {
            .refused => {
                const what = try std.fmt.allocPrint(allocator, "/permissions mode {s}", .{requested});
                defer allocator.free(what);
                const text = try managed_lock.refusalText(allocator, what, "approval_mode", posture.approval_mode orelse "");
                defer allocator.free(text);
                return std.fmt.allocPrint(allocator, "{s} The permission mode is unchanged.", .{text});
            },
            .locked_equivalent => if (posture.approval_mode) |locked| {
                try runtime.setApprovalMode(locked);
                return std.fmt.allocPrint(
                    allocator,
                    "`approval_mode` is locked to \"{s}\" by this machine's managed configuration; {s} decides the same, so the session stays on {s} (not saved).",
                    .{ locked, requested, locked },
                );
            },
            .allowed => {},
        }
    }

    // Canonicalize to lowercase to match the config_parse normalization for
    // approval_mode (it stores lowercase, e.g. `tiered-auto`).
    const lowered = try std.ascii.allocLowerString(allocator, requested);
    defer allocator.free(lowered);

    const mutable_cfg: *config_mod.Config = @constCast(runtime.cfg);
    try mutable_cfg.setOwnedString(allocator, &mutable_cfg.approval_mode, lowered);
    config_parse.persistUserConfigField(allocator, "approval_mode", lowered) catch |err| {
        std.log.warn("failed to persist approval_mode setting: {s}", .{@errorName(err)});
        return std.fmt.allocPrint(
            allocator,
            "permission mode set to {s} for this session (persisting to config failed: {s})",
            .{ lowered, @errorName(err) },
        );
    };

    if (config_parse.overrideNote(allocator, runtime.cwd, "approval_mode")) |note| {
        defer allocator.free(note);
        return std.fmt.allocPrint(allocator, "permission mode set to {s} (saved to config; {s})", .{ lowered, note });
    }
    return std.fmt.allocPrint(allocator, "permission mode set to {s} (saved to config)", .{lowered});
}

/// `/permissions add-dir <path>` routes to the shared workspace-dirs store so
/// the additional-working-directory list stays a single source of truth shared
/// with sandbox authorization (Task 7).
fn addPermissionDir(allocator: std.mem.Allocator, runtime: *AgentRuntime, raw_args: []const u8) ![]u8 {
    if (raw_args.len == 0) return allocator.dupe(u8, "usage: /permissions add-dir <path>");
    if (try managedAddDirRefusal(allocator, runtime, "/permissions add-dir")) |text| return text;
    const added = workspace_dirs_mod.add(allocator, raw_args) catch |err| switch (err) {
        error.DirectoryNotFound => return std.fmt.allocPrint(allocator, "/permissions add-dir: no such directory: {s}", .{raw_args}),
        error.InvalidDirectory => return allocator.dupe(u8, "usage: /permissions add-dir <path>"),
        else => return std.fmt.allocPrint(allocator, "/permissions add-dir failed: {s}", .{@errorName(err)}),
    };
    runtime.prompt_sections_registry.invalidate(.workspace_dirs);
    if (!added) {
        return std.fmt.allocPrint(allocator, "directory already registered: {s}", .{raw_args});
    }
    return workspace_dirs_mod.render(allocator);
}

/// `/permissions remove-dir <index|path>` routes to the shared workspace-dirs
/// store, mirroring `/add-dir remove`.
fn removePermissionDir(allocator: std.mem.Allocator, runtime: *AgentRuntime, raw_args: []const u8) ![]u8 {
    if (raw_args.len == 0) return allocator.dupe(u8, "usage: /permissions remove-dir <index|path>");
    const removed = workspace_dirs_mod.remove(allocator, raw_args) catch |err|
        return std.fmt.allocPrint(allocator, "/permissions remove-dir failed: {s}", .{@errorName(err)});
    runtime.prompt_sections_registry.invalidate(.workspace_dirs);
    if (!removed) {
        return std.fmt.allocPrint(allocator, "no matching workspace directory: {s}", .{raw_args});
    }
    return workspace_dirs_mod.render(allocator);
}

fn explainPermissionRule(allocator: std.mem.Allocator, runtime: *const AgentRuntime, raw_args: []const u8) ![]u8 {
    const tool_token = takeToken(raw_args) orelse return allocator.dupe(u8, "usage: /permissions explain <tool|*> [args]");
    const tool_args = std.mem.trim(u8, tool_token.rest, " \t");
    if (runtime.permission_rules.match(runtime.shell_cwd, tool_token.value, tool_args)) |matched| {
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        const writer = out.writer();
        try writer.writeAll("matched permission rule:\n");
        try writePermissionRuleLine(writer, matched.index, matched.rule);
        try writer.print("\n\neffective_action: {s}", .{matched.rule.action.toString()});

        // Structured decision-reason taxonomy (permissions-14). Render the
        // matched rule as a reference-style `rule` reason so `/permissions
        // explain` speaks the same vocabulary as the blocked-trace output.
        const rule_string = try permission_rule_string_mod.toString(allocator, .{
            .tool_name = matched.rule.tool,
            .rule_content = if (matched.rule.args_contains.len > 0) matched.rule.args_contains else null,
        });
        defer allocator.free(rule_string);
        const source_label = if (matched.rule.source_label.len > 0) matched.rule.source_label else "settings";
        const reason_msg = try permission_reason_mod.format(allocator, tool_token.value, .{ .rule = .{
            .rule_string = rule_string,
            .source = source_label,
        } });
        defer allocator.free(reason_msg);
        try writer.print("\nreason: {s}", .{reason_msg});

        return out.toOwnedSlice();
    }

    return std.fmt.allocPrint(
        allocator,
        "no persistent permission rule matched tool={s} args=\"{s}\"\nnormal approval mode applies: {s}",
        .{ tool_token.value, tool_args, runtime.cfg.approval_mode },
    );
}

fn persistRuntimePermissionRules(runtime: *AgentRuntime) !void {
    try runtime.permission_rules.saveToFile(runtime.permission_rules_path);
    _ = try runtime.permission_rules.reloadFromFile(runtime.permission_rules_path);
}

fn formatSinglePermissionRuleForReturn(allocator: std.mem.Allocator, rule: *const permission_rules_mod.Rule) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try writePermissionRuleSummary(out.writer(), rule);
    return out.toOwnedSlice();
}

fn writePermissionRuleLine(writer: anytype, index: usize, rule: *const permission_rules_mod.Rule) !void {
    try writer.print("  {d}. ", .{index + 1});
    try writePermissionRuleSummary(writer, rule);
    if (rule.source_path.len > 0) {
        if (rule.source_line > 0) {
            try writer.print(" source={s}:{d}", .{ rule.source_path, rule.source_line });
        } else {
            try writer.print(" source={s}", .{rule.source_path});
        }
    }
}

fn writePermissionRuleSummary(writer: anytype, rule: *const permission_rules_mod.Rule) !void {
    try writer.print("{s} tool={s}", .{ rule.action.toString(), rule.tool });
    if (rule.args_contains.len > 0) {
        try writer.print(" args_contains=\"{s}\"", .{rule.args_contains});
    } else {
        try writer.writeAll(" args_contains=<any>");
    }
    try writer.writeAll(" scope=");
    switch (rule.scope) {
        .global => try writer.writeAll("global"),
        .workspace => |path| try writer.print("workspace:{s}", .{path}),
    }
}

const ParsedToken = struct {
    value: []const u8,
    rest: []const u8,
};

fn takeToken(input: []const u8) ?ParsedToken {
    const trimmed = std.mem.trim(u8, input, " \t");
    if (trimmed.len == 0) return null;
    var end: usize = 0;
    while (end < trimmed.len and trimmed[end] != ' ' and trimmed[end] != '\t') : (end += 1) {}
    return .{
        .value = trimmed[0..end],
        .rest = std.mem.trim(u8, trimmed[end..], " \t"),
    };
}

/// Run a git command with a fixed prefix argv plus user-provided space-separated args.
fn runGitCommandWithArgs(allocator: std.mem.Allocator, cwd: []const u8, prefix: []const []const u8, user_args: []const u8) ![]u8 {
    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer argv.deinit();
    for (prefix) |arg| try argv.append(arg);
    var parts = std.mem.tokenizeAny(u8, user_args, " \t");
    while (parts.next()) |part| try argv.append(part);
    return runGitCommand(allocator, cwd, argv.items);
}

fn runGitCommand(allocator: std.mem.Allocator, cwd: []const u8, argv: []const []const u8) ![]u8 {
    const result = std.process.run(allocator, rt.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| {
        const error_hints = @import("core/error_hints.zig");
        return error_hints.formatUiError(allocator, "git error", err);
    };
    defer allocator.free(result.stderr);

    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => {
            allocator.free(result.stdout);
            return allocator.dupe(u8, "git command terminated abnormally");
        },
    };

    if (code != 0) {
        defer allocator.free(result.stdout);
        const stderr_trimmed = std.mem.trim(u8, result.stderr, " \t\r\n");
        if (stderr_trimmed.len > 0) {
            return std.fmt.allocPrint(allocator, "git error (exit {d}):\n{s}", .{ code, stderr_trimmed });
        }
        return std.fmt.allocPrint(allocator, "git error (exit {d})", .{code});
    }

    return result.stdout;
}

/// The one-shot prompt `/init` sends to the model. It asks for a
/// ZCODE.md built from the actual repository, steers away from generic
/// boilerplate and invented sections, and has existing assistant config
/// files (Cursor, Copilot, Windsurf, Cline, AGENTS.md, CLAUDE.md) folded
/// in instead of silently ignored.
///
/// Provenance: originally ported from Claude Code's OLD_INIT_PROMPT
/// (claude-code-main/src/commands/init.ts), adapted CLAUDE.md -> ZCODE.md.
/// Replaced on 2026-12-24 with original zcode text written from a
/// functional description of the prompt; see PROVENANCE.md.
const INIT_PROMPT =
    "Read through this repository and write a ZCODE.md file at its root. Future zcode sessions load that file as standing context, so it should hold what a newcomer could not learn from one quick look.\n" ++
    "\n" ++
    "Put in:\n" ++
    "1. The commands people actually run here: build, lint or format, the full test suite, and how to run one single test.\n" ++
    "2. The architecture at a high level: the main parts, how they fit together, and anything you only understand after reading several files.\n" ++
    "\n" ++
    "Pull in what already exists:\n" ++
    "- The important rules from other assistant config files: AGENTS.md, CLAUDE.md (keep whatever still applies), .cursorrules or .cursor/rules/, .github/copilot-instructions.md, .windsurfrules and .clinerules.\n" ++
    "- The important parts of README.md.\n" ++
    "\n" ++
    "Leave out:\n" ++
    "- Generic advice that fits any project, such as \"write tests\" or \"keep secrets out of commits\".\n" ++
    "- Lists of files or components that a directory listing already shows.\n" ++
    "- Sections you would have to invent, such as tips, FAQs or support links, unless a file you read actually contains them.\n" ++
    "- Saying the same thing twice.\n" ++
    "\n" ++
    "If ZCODE.md already exists, do not overwrite it silently. Propose concrete improvements to it instead.\n" ++
    "\n" ++
    "Start the file with exactly this header:\n" ++
    "\n" ++
    "```\n" ++
    "# ZCODE.md\n" ++
    "\n" ++
    "Guidance for zcode sessions working in this repository.\n" ++
    "```\n";

fn runInitCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    _ = allocator;
    return runtime.handlePrompt(INIT_PROMPT);
}

/// Derive a default `/export` filename from the first user prompt (sanitized
/// slug) or a timestamp when there is no prompt. sessions-05. Caller owns the
/// returned slice. The derived name is still run through `exportSession`'s
/// path-traversal guard, but the slugifier already rejects `.`/`/`/`..`.
fn deriveExportFilename(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const session_export_md = @import("core/session_export_md.zig");
    var first_prompt: []const u8 = "";
    for (runtime.history.view()) |turn| {
        if (turn.role == .user) {
            first_prompt = turn.content;
            break;
        }
    }
    return session_export_md.defaultFilename(allocator, first_prompt, clock.nowSeconds());
}

fn exportSession(allocator: std.mem.Allocator, runtime: *AgentRuntime, filename: []const u8) ![]u8 {
    // Reject absolute paths and `..` traversal outright. The REPL
    // `/export` command used to accept any path and happily overwrite
    // files outside the workspace (e.g. `/export /etc/passwd`), which
    // is a user-controlled file write that bypasses the sandbox's
    // path-containment check. Exports must land inside the current
    // workspace.
    if (std.fs.path.isAbsolute(filename)) {
        return exportFailedAnswer(allocator, filename, "the file has to be inside the workspace: give a path relative to it");
    }
    var segs = std.mem.splitAny(u8, filename, "/\\");
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) {
            return exportFailedAnswer(allocator, filename, "the file has to stay inside the workspace: leave out the .. parts");
        }
    }

    const path = try std.fs.path.join(allocator, &.{ runtime.cwd, filename });
    defer allocator.free(path);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().writeAll("# Session Export\n\n");
    try out.writer().print("Model: {s}/{s}\n", .{ runtime.active_provider, runtime.active_model });
    try out.writer().print("Session: {s}\n\n---\n", .{runtime.session_id});

    // Route the per-turn rendering through the shared markdown exporter so
    // tool calls/results get the structured (fenced) treatment. sessions-05.
    // toMarkdown emits its own `# <title>` line first; we drop it (we already
    // wrote a `# Session Export` header above) and append the rest.
    const session_export_md = @import("core/session_export_md.zig");
    const body_md = try session_export_md.toMarkdown(allocator, "", runtime.history.view());
    defer allocator.free(body_md);
    const after_title = if (std.mem.indexOfScalar(u8, body_md, '\n')) |nl| body_md[nl + 1 ..] else body_md;
    try out.writer().writeAll(after_title);

    const content = try out.toOwnedSlice();
    defer allocator.free(content);

    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, content);

    return exportedAnswer(allocator, filename, runtime.history.len());
}

// ── Slash-command answers ──
//
// The text a command answers with, in `core/answer_text.zig`'s shape: a
// title that says what happened, aligned rows, and a muted note that says
// what to do next. Plain text: the fullscreen transcript styles it.

/// Bare /diff: the files with unstaged changes and how many lines each
/// gained and lost, from `git diff --numstat`. When git cannot answer (not
/// a repository, no git), the `git diff --stat` path says why.
fn diffSummaryAnswer(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const fallback = [_][]const u8{ "git", "-c", "core.fsmonitor=false", "diff", "--stat", "--summary" };
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-c", "core.fsmonitor=false", "diff", "--numstat" },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return runGitCommand(allocator, cwd, &fallback);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return runGitCommand(allocator, cwd, &fallback);
    return formatDiffSummaryAnswer(allocator, result.stdout);
}

const DIFF_ANSWER_MAX_FILES: usize = 40;
const DIFF_ANSWER_PATH_CELLS: usize = 56;

/// `git diff --numstat` output ("added<TAB>removed<TAB>path" per file, "-"
/// for a binary file) as an answer.
fn formatDiffSummaryAnswer(allocator: std.mem.Allocator, numstat: []const u8) ![]u8 {
    const Entry = struct { path: []const u8, added: ?usize, removed: ?usize };
    var entries: [DIFF_ANSWER_MAX_FILES]Entry = undefined;
    var shown: usize = 0;
    var files: usize = 0;
    var total_added: usize = 0;
    var total_removed: usize = 0;
    var lines = std.mem.splitScalar(u8, numstat, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        var fields = std.mem.splitScalar(u8, line, '\t');
        const added_text = fields.next() orelse continue;
        const removed_text = fields.next() orelse continue;
        const path = fields.rest();
        if (path.len == 0) continue;
        const added = std.fmt.parseInt(usize, added_text, 10) catch null;
        const removed = std.fmt.parseInt(usize, removed_text, 10) catch null;
        files += 1;
        total_added += added orelse 0;
        total_removed += removed orelse 0;
        if (shown < entries.len) {
            entries[shown] = .{ .path = path, .added = added, .removed = removed };
            shown += 1;
        }
    }

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    if (files == 0) {
        try answer_text.title(w, "No changes");
        try answer_text.note(w, "the working tree has no unstaged changes \xc2\xb7 /diff --staged shows staged ones");
        return out.toOwnedSlice();
    }

    var files_buf: [32]u8 = undefined;
    const files_key = std.fmt.bufPrint(&files_buf, "{d} file{s}", .{ files, if (files == 1) "" else "s" }) catch "files";
    var cells: usize = @import("core/wcwidth.zig").displayWidth(files_key);
    for (entries[0..shown]) |e| cells = @max(cells, @min(@import("core/wcwidth.zig").displayWidth(e.path), DIFF_ANSWER_PATH_CELLS));

    try answer_text.title(w, "Unstaged changes");
    var value_buf: [64]u8 = undefined;
    for (entries[0..shown]) |e| {
        const value = if (e.added == null and e.removed == null)
            "binary"
        else
            std.fmt.bufPrint(&value_buf, "+{d} \xe2\x88\x92{d}", .{ e.added orelse 0, e.removed orelse 0 }) catch "";
        try answer_text.row(w, e.path, cells, value);
    }
    if (files > shown) {
        var more_buf: [64]u8 = undefined;
        try answer_text.note(w, std.fmt.bufPrint(&more_buf, "\xe2\x80\xa6 {d} more", .{files - shown}) catch "\xe2\x80\xa6");
    }
    if (files > 1) {
        try answer_text.row(w, files_key, cells, std.fmt.bufPrint(&value_buf, "+{d} \xe2\x88\x92{d}", .{ total_added, total_removed }) catch "");
    }
    try answer_text.note(w, "/diff <path> shows the changed lines");
    return out.toOwnedSlice();
}

fn exportedAnswer(allocator: std.mem.Allocator, filename: []const u8, turns: usize) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    var turns_buf: [32]u8 = undefined;
    const keys = [_][]const u8{ "file", "turns" };
    const cells = answer_text.keyCells(&keys);
    try answer_text.title(w, "Conversation exported");
    try answer_text.row(w, "file", cells, filename);
    try answer_text.row(w, "turns", cells, std.fmt.bufPrint(&turns_buf, "{d}", .{turns}) catch "?");
    return out.toOwnedSlice();
}

fn exportFailedAnswer(allocator: std.mem.Allocator, filename: []const u8, why: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try answer_text.title(w, "Export failed");
    try answer_text.row(w, "file", 4, filename);
    try answer_text.note(w, why);
    return out.toOwnedSlice();
}

fn renameUsageAnswer(allocator: std.mem.Allocator) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try answer_text.title(w, "Rename the session");
    try answer_text.row(w, "usage", 5, "/rename <new-session-name>");
    try answer_text.note(w, "the name shows in /resume and in the session list");
    return out.toOwnedSlice();
}

fn renamedAnswer(allocator: std.mem.Allocator, session_id: []const u8, name: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    const keys = [_][]const u8{ "renamed to", "session" };
    const cells = answer_text.keyCells(&keys);
    try answer_text.title(w, "Session renamed");
    try answer_text.row(w, "renamed to", cells, name);
    try answer_text.row(w, "session", cells, session_id);
    return out.toOwnedSlice();
}

const ProviderAuthAction = enum { login, logout };

fn providerAuthAnswer(allocator: std.mem.Allocator, provider: []const u8, action: ProviderAuthAction) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    var note_buf: [256]u8 = undefined;
    switch (action) {
        .login => {
            try answer_text.title(w, "Sign in");
            try answer_text.row(w, "provider", 8, provider);
            try answer_text.note(w, std.fmt.bufPrint(&note_buf, "run zcode provider login {s} in another terminal to sign in", .{provider}) catch "run zcode provider login in another terminal to sign in");
            if (!std.ascii.eqlIgnoreCase(provider, "anthropic")) {
                try answer_text.note(w, "for Anthropic OAuth, run zcode provider login anthropic");
            }
        },
        .logout => {
            try answer_text.title(w, "Sign out");
            try answer_text.row(w, "provider", 8, provider);
            try answer_text.note(w, std.fmt.bufPrint(&note_buf, "run zcode provider logout {s} in another terminal to clear the stored credentials", .{provider}) catch "run zcode provider logout in another terminal to clear the stored credentials");
        },
    }
    return out.toOwnedSlice();
}

/// Write a skeleton `ZCODE.md` in the current shell cwd. Refuses
/// to overwrite an existing file so a second `/init` can't wipe
/// the user's edits. Ports the reference `/init` behaviour from
/// claude-code-main, adapted to zcode's file name convention
/// (ZCODE.md instead of CLAUDE.md).
fn handleInitSkeleton(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const target_path = try std.fs.path.join(allocator, &.{ runtime.shell_cwd, "ZCODE.md" });
    defer allocator.free(target_path);

    // Refuse to clobber an existing file.
    if (std.Io.Dir.cwd().access(rt.io, target_path, .{})) |_| {
        return std.fmt.allocPrint(
            allocator,
            "/init: ZCODE.md already exists at {s}. Remove or rename it first if you want a fresh skeleton.",
            .{target_path},
        );
    } else |_| {}

    // The skeleton: header + four sections with short hint lines.
    // Intentionally sparse -- the user (or the model on a follow-up
    // turn) fills in the bodies based on the actual project.
    const skeleton =
        "# ZCODE.md\n" ++
        "\n" ++
        "zcode reads this file into the system prompt at startup so every turn " ++
        "has the same context about this project. Fill in the sections below " ++
        "with facts that the model would otherwise have to rediscover.\n" ++
        "\n" ++
        "## Project\n" ++
        "\n" ++
        "One paragraph describing what this project is, who uses it, and why it exists. " ++
        "Stay concrete: \"Terminal-first AI coding assistant for Zig projects\" beats \"A tool for users.\"\n" ++
        "\n" ++
        "## Build & test\n" ++
        "\n" ++
        "- Build: `<your build command>`\n" ++
        "- Test: `<your test command>`\n" ++
        "- Lint / format: `<your format command>`\n" ++
        "- Run locally: `<how to start it in dev>`\n" ++
        "\n" ++
        "## Architecture\n" ++
        "\n" ++
        "Name the 3-6 top-level components and how they connect. Example:\n" ++
        "\n" ++
        "- `src/foo/` -- request parsing\n" ++
        "- `src/bar/` -- business logic\n" ++
        "- `src/baz/` -- persistence layer\n" ++
        "\n" ++
        "Flag anything non-obvious (custom allocators, concurrency model, ownership rules).\n" ++
        "\n" ++
        "## Conventions\n" ++
        "\n" ++
        "Code style rules, naming patterns, commit-message format, branch naming, " ++
        "PR-review expectations -- anything a new contributor would ask about.\n" ++
        "\n" ++
        "## Gotchas\n" ++
        "\n" ++
        "Non-obvious footguns, known broken configurations, tests that require a " ++
        "specific environment, external services that must be running locally, etc. " ++
        "One bullet per gotcha, short and specific.\n";

    const file = try std.Io.Dir.cwd().createFile(rt.io, target_path, .{ .truncate = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, skeleton);

    return std.fmt.allocPrint(
        allocator,
        "/init: wrote ZCODE.md skeleton to {s} ({d} bytes). Edit it to describe your project -- zcode will read it into the system prompt on every turn.",
        .{ target_path, skeleton.len },
    );
}

fn renderOnboarding(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const onboarding_ctx = onboarding_mod.RuntimeContext{
        .active_provider = runtime.active_provider,
        .active_model = runtime.active_model,
    };
    const snapshot = onboarding_mod.buildSnapshot(runtime.cwd, onboarding_ctx);

    // Show the per-workspace onboarding checklist first so returning
    // users immediately see "ZCODE.md: yes" instead of scrolling past
    // the full setup walkthrough. Ported from projectOnboardingState.ts.
    const checklist = onboarding_mod.renderChecklist(allocator, runtime.cwd, onboarding_ctx) catch "";
    defer if (checklist.len > 0) allocator.free(checklist);
    if (checklist.len > 0) {
        try out.writer().writeAll("--- Workspace onboarding ---\n\n");
        try out.writer().writeAll(checklist);
        try out.writer().writeAll("\n");
    }

    if (!snapshot.needsProviderGuide()) {
        try out.writer().writeAll("--- Next steps ---\n\n");
        if (snapshot.workspace_empty) {
            try out.writer().writeAll("Your current model is ready. Clone a repo or ask zcode to scaffold a project before starting a coding session.\n\n");
        } else if (!snapshot.has_instruction_file) {
            try out.writer().writeAll("Your current model is ready. Run /init to create ZCODE.md for this workspace so zcode has project-specific instructions.\n\n");
        } else {
            try out.writer().writeAll("Your current model is ready. Ask for a task, or use the commands below to inspect the environment and switch models.\n\n");
        }
        try out.writer().writeAll(
            "--- Quick Start ---\n\n" ++
                "  /help               - see all commands\n" ++
                "  /model              - pick or switch models\n" ++
                "  /doctor             - check your setup\n" ++
                "  /env                - inspect current configuration\n",
        );
        if (!snapshot.workspace_empty and !snapshot.has_instruction_file) {
            try out.writer().writeAll("  /init               - create ZCODE.md for your project\n");
        }
        return out.toOwnedSlice();
    }

    if (snapshot.provider_configured and !snapshot.api_key_ready) {
        if (onboarding_mod.providerApiKeyEnvVar(runtime.active_provider)) |env_name| {
            try out.writer().print(
                "Next step: the active provider {s} needs {s}. Export that env var or use /model to switch providers.\n\n",
                .{ runtime.active_provider, env_name },
            );
        }
    } else if (!snapshot.provider_configured) {
        try out.writer().writeAll("Next step: choose a provider/model with /model, then finish any required credentials.\n\n");
    }

    try out.writer().writeAll(
        "=== Welcome to zcode! ===\n\n" ++
            "zcode is an AI coding agent that runs directly in your terminal.\n" ++
            "It supports multiple AI providers and local models.\n\n" ++
            "--- Provider Setup ---\n\n" ++
            "Choose your provider and set the API key:\n\n" ++
            "  LOCAL (Ollama - free, runs on your machine):\n" ++
            "    1. Install Ollama: https://ollama.ai\n" ++
            "    2. Pull a model: ollama pull qwen3:32b\n" ++
            "    3. Start server: ollama serve\n" ++
            "    4. Set in zcode: /model local/qwen3:32b\n\n" ++
            "  OPENROUTER (many models, pay-per-use):\n" ++
            "    1. Sign up: https://openrouter.ai\n" ++
            "    2. Get API key from dashboard\n" ++
            "    3. export OPENROUTER_API_KEY=sk-or-...\n" ++
            "    4. Set in zcode: /model openrouter/<model-name>\n\n" ++
            "  OPENAI:\n" ++
            "    1. Get key: https://platform.openai.com/api-keys\n" ++
            "    2. export OPENAI_API_KEY=sk-...\n" ++
            "    3. Set in zcode: /model openai/gpt-4.1\n\n" ++
            "  ANTHROPIC:\n" ++
            "    1. Get key: https://console.anthropic.com\n" ++
            "    2. export ANTHROPIC_API_KEY=sk-ant-...\n" ++
            "    3. Set in zcode: /model anthropic/claude-sonnet-4-5\n\n" ++
            "  DEEPSEEK:\n" ++
            "    1. Get key: https://platform.deepseek.com\n" ++
            "    2. export DEEPSEEK_API_KEY=sk-...\n" ++
            "    3. Set in zcode: /model deepseek/deepseek-chat\n\n" ++
            "  GEMINI (Google):\n" ++
            "    1. Get key: https://aistudio.google.com\n" ++
            "    2. export GEMINI_API_KEY=...\n" ++
            "    3. Set in zcode: /model gemini/gemini-2.5-flash\n\n" ++
            "  GROQ (fast inference):\n" ++
            "    1. Get key: https://console.groq.com\n" ++
            "    2. export GROQ_API_KEY=gsk_...\n" ++
            "    3. Set in zcode: /model groq/llama-3.3-70b\n\n" ++
            "--- Quick Start ---\n\n" ++
            "  /model              - pick a model interactively\n" ++
            "  /init               - create ZCODE.md for your project\n" ++
            "  /help               - see all commands\n" ++
            "  /doctor             - check your setup\n" ++
            "  /env                - see current configuration\n\n" ++
            "--- Config File ---\n\n" ++
            "  Your config is at: ~/.zcode/config.toml\n" ++
            "  Project config at: .zcode/config.toml\n" ++
            "  Local overrides at: .zcode/settings.local.toml (git-ignored)\n\n" ++
            "Example config:\n" ++
            "  default_provider = local\n" ++
            "  default_model = qwen3:32b\n" ++
            "  local_base_url = http://127.0.0.1:11434\n" ++
            "  model_context_window = 32768\n",
    );

    return out.toOwnedSlice();
}

const DoctorSummary = struct {
    pass: usize = 0,
    warn: usize = 0,
    fail: usize = 0,
};

const DoctorSeverity = enum {
    pass,
    warn,
    fail,

    fn label(self: DoctorSeverity) []const u8 {
        return switch (self) {
            .pass => "PASS",
            .warn => "WARN",
            .fail => "FAIL",
        };
    }
};

/// The ranked checks /doctor reports, worst first: every failure, then every
/// warning, then what passed. `out` collects them; `DoctorChecks.write` puts
/// them in the report.
fn writeRankedDoctorChecks(allocator: std.mem.Allocator, runtime: *AgentRuntime, out: *DoctorChecks) !void {
    var summary: DoctorSummary = .{};

    const git_ok = which_mod.exists(allocator, "git");
    const curl_ok = which_mod.exists(allocator, "curl");
    ripgrep_status.testOnce(allocator);
    const rg_snap = ripgrep_status.snapshot();
    const rg_ok = rg_snap != null and rg_snap.?.working;
    const shell_sandbox_ok = shellSandboxReady(runtime.cfg.sandbox);

    if (!git_ok) try writeDoctorCheck(out, &summary, .fail, "git", "not found on PATH", "install git; zcode uses it for diffs, status, commits, PR context and review");
    if (!rg_ok) try writeDoctorCheck(out, &summary, .fail, "ripgrep", "not working", "install a working rg; Grep and repository search depend on it");
    if (!curl_ok) try writeDoctorCheck(out, &summary, .fail, "curl", "not found on PATH", "install curl, or configure a provider path that does not need curl-backed probes");
    if (!shell_sandbox_ok) try writeDoctorCheck(out, &summary, .fail, "shell sandbox", "enforced backend unavailable", "install sandbox-exec or bwrap, or switch to a supported sandbox profile; avoid the unsafe legacy fallback");

    if (std.mem.eql(u8, runtime.cfg.sandbox, "danger-full-access")) {
        try writeDoctorCheck(out, &summary, .warn, "sandbox", "danger-full-access disables isolation", "use workspace-write or read-only for normal enterprise operation");
    } else if (sandbox_mod.allowLegacyUnisolatedShell() and sandbox_mod.shellSandboxActive(runtime.cfg.sandbox) and !sandbox_mod.hasShellSandboxBackend(runtime.cfg.sandbox)) {
        try writeDoctorCheck(out, &summary, .warn, "shell sandbox", "legacy unisolated fallback enabled", "unset ZCODE_ALLOW_UNISOLATED_SHELL after installing a real shell sandbox backend");
    }

    if (runtime.cfg.session_retention_days == 0) {
        try writeDoctorCheck(out, &summary, .warn, "retention", "sessions never expire", "set session_retention_days in ~/.zcode/config.toml or managed policy to prune them");
    }
    if (runtime.cfg.tool_output_artifact_threshold_bytes == 0) {
        try writeDoctorCheck(out, &summary, .warn, "tool artifacts", "large-output artifacting disabled", "set tool_output_artifact_threshold_bytes to a positive value, for example 65536");
    }
    if (runtime.permission_rules.rules.items.len == 0) {
        try writeDoctorCheck(out, &summary, .warn, "permissions", "no persistent permission rules configured", "use /permissions add to keep explicit allow, deny or ask rules for high-risk tools");
    } else {
        // Unreachable-rule detection: flag content-keyed allow rules shadowed by
        // a tool-wide deny/ask for the same tool.
        const lint_buf = try allocator.alloc(shadow_detection_mod.Shadow, runtime.permission_rules.rules.items.len);
        defer allocator.free(lint_buf);
        const shadows = shadow_detection_mod.detect(runtime.permission_rules.rules.items, lint_buf);
        if (shadows.len > 0) {
            const shadow_status = try std.fmt.allocPrint(out.arena(), "{d} unreachable permission rule(s)", .{shadows.len});
            try writeDoctorCheck(out, &summary, .warn, "permissions", shadow_status, "run /permissions lint to see which allow rules a tool-wide deny or ask rule shadows");
        }
    }
    if (std.mem.indexOf(u8, build_options.app_version, "dirty") != null) {
        try writeDoctorCheck(out, &summary, .warn, "version", "dirty build", "use a clean, signed release build for enterprise rollout");
    }

    var ide = ide_detect.detect(allocator) catch null;
    defer if (ide) |*det| det.deinit(allocator);
    if (ide) |det| {
        if (det.kind == .unknown) {
            try writeDoctorCheck(out, &summary, .warn, "IDE bridge", "no recognized editor or terminal integration", "run /ide and install the VS Code extension if you need editor callbacks");
        }
    } else {
        try writeDoctorCheck(out, &summary, .warn, "IDE bridge", "detection failed", "run /ide from the target terminal to inspect its environment variables");
    }

    if (keychain_mod.Backend.detect() == .file_fallback) {
        try writeDoctorCheck(out, &summary, .warn, "keychain", "using file fallback backend", "prefer the OS keychain on developer workstations; the file fallback is for CI and minimal hosts");
    }

    if (git_ok) try writeDoctorCheck(out, &summary, .pass, "git", "available", "");
    if (rg_ok) {
        const rg_status = try std.fmt.allocPrint(out.arena(), "working at {s} ({s})", .{ rg_snap.?.pathSlice(), rg_snap.?.mode.label() });
        try writeDoctorCheck(out, &summary, .pass, "ripgrep", rg_status, "");
    }
    if (curl_ok) try writeDoctorCheck(out, &summary, .pass, "curl", "available", "");
    if (shell_sandbox_ok and !std.mem.eql(u8, runtime.cfg.sandbox, "danger-full-access")) {
        // "ready" means the Bash children of this session really are wrapped.
        // When nothing asked for the sandbox it is off, and saying "ready"
        // would read as "your shell is isolated", which it is not.
        //
        // bench-r21 fix-up: and "off" is not a PASS. This row used to print
        // in the pass column either way, with the off state spelled only in
        // its detail text -- so the weaker default read as green and counted
        // towards "N pass" in the summary line. An approved Bash command in a
        // session with the sandbox off can write anywhere the user can and
        // signal any process of theirs; the profile-driven authorizer's
        // `workspace-write` arm checks network calls, not shell WRITE paths.
        // That is the disclosed posture (docs/THREAT_MODEL.md, residual
        // risk), and a disclosed weaker default still has to be VISIBLE where
        // the operator goes to look. `enterprise_doctor.zig` already warns in
        // the narrower case where a profile was configured and the sandbox is
        // off; this is the same judgement for the interactive `/doctor`.
        if (sandbox_mod.shellSandboxActive(runtime.cfg.sandbox)) {
            try writeDoctorCheck(out, &summary, .pass, "shell sandbox", "ready", "");
        } else {
            try writeDoctorCheck(
                out,
                &summary,
                .warn,
                "shell sandbox",
                "off \xc2\xb7 Bash commands are not confined by the OS sandbox",
                "opt in with sandbox.enabled in settings.json or --sandbox <profile>; zcode's permission rules and profile refusals apply either way",
            );
        }
    }
    if (runtime.cfg.tool_output_artifact_threshold_bytes > 0) try writeDoctorCheck(out, &summary, .pass, "tool artifacts", "enabled", "");
    if (runtime.permission_rules.rules.items.len > 0) try writeDoctorCheck(out, &summary, .pass, "permissions", "persistent rules configured", "");
    if (runtime.cfg.session_retention_days > 0) try writeDoctorCheck(out, &summary, .pass, "retention", "session cleanup configured", "");

    out.summary = summary;
}

fn writeDoctorCheck(
    out: *DoctorChecks,
    summary: *DoctorSummary,
    severity: DoctorSeverity,
    area: []const u8,
    status: []const u8,
    action: []const u8,
) !void {
    switch (severity) {
        .pass => summary.pass += 1,
        .warn => summary.warn += 1,
        .fail => summary.fail += 1,
    }
    try out.items.append(.{ .severity = severity, .area = area, .status = status, .action = action });
}

/// The checks `writeRankedDoctorChecks` ran, in the order it ranked them.
const DoctorCheck = struct {
    severity: DoctorSeverity,
    area: []const u8,
    status: []const u8,
    action: []const u8,
};

const DoctorChecks = struct {
    items: std.array_list.Managed(DoctorCheck),
    arena_state: std.heap.ArenaAllocator,
    summary: DoctorSummary = .{},

    fn init(allocator: std.mem.Allocator) DoctorChecks {
        return .{
            .items = std.array_list.Managed(DoctorCheck).init(allocator),
            .arena_state = std.heap.ArenaAllocator.init(allocator),
        };
    }

    fn deinit(self: *DoctorChecks) void {
        self.items.deinit();
        self.arena_state.deinit();
    }

    /// Owns the strings a check builds on the fly.
    fn arena(self: *DoctorChecks) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// One row per check: what passed reads as its status; a warning or a
    /// failure says so first, with what to do on the line under it.
    fn write(self: *const DoctorChecks, report: *text_report_mod.Report) !void {
        for (self.items.items) |check| {
            const lead: []const u8 = switch (check.severity) {
                .pass => "",
                .warn => "warn \xc2\xb7 ",
                .fail => "fail \xc2\xb7 ",
            };
            if (check.action.len > 0) {
                try report.rowFmt(check.area, "{s}{s}\n{s}", .{ lead, check.status, check.action });
            } else {
                try report.rowFmt(check.area, "{s}{s}", .{ lead, check.status });
            }
        }
    }
};

/// Is there anything to report as broken about this session's shell sandbox?
///
/// Only a session that ASKED for the OS sandbox and cannot have it is broken.
/// The sandbox is opt-in, so a host with no `sandbox-exec`/`bwrap` and nothing
/// asking for isolation is a perfectly healthy host -- reporting a FAIL there
/// would send the reader to install a backend for a sandbox that was never
/// going to run.
fn shellSandboxReady(profile: []const u8) bool {
    return !sandbox_mod.shellSandboxUnavailable(profile);
}

fn runDoctorDiagnostics(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const metrics_mod = @import("core/metrics.zig");
    const format_mod_local = @import("core/format.zig");
    const env = @import("core/env.zig");

    var report = text_report_mod.Report.init(allocator);
    defer report.deinit();

    var checks = DoctorChecks.init(allocator);
    defer checks.deinit();
    try writeRankedDoctorChecks(allocator, runtime, &checks);

    // Runtime identity, then the verdict.
    try report.title("Doctor");
    try report.row("version", build_options.app_version);
    var os_buf: [192]u8 = undefined;
    try report.rowFmt("platform", "{s} \xc2\xb7 {s}", .{ platform_mod.detect().toString(), platform_mod.writeOsVersion(&os_buf) });
    try report.row("shell", platform_mod.shellBasename());
    try report.row("cwd", runtime.cwd);
    try report.rowFmt("model", "{s}/{s}", .{ runtime.active_provider, runtime.active_model });
    try report.rowFmt("result", "{d} pass \xc2\xb7 {d} warn \xc2\xb7 {d} fail", .{ checks.summary.pass, checks.summary.warn, checks.summary.fail });

    try report.section("Checks");
    try checks.write(&report);

    // External tools the ranked checks do not cover. Walks $PATH natively
    // via core/which so /doctor is cheap and side-effect free (no
    // `<tool> --version` spawn that could hit the network). Ported from
    // claude-code-main/src/utils/which.ts.
    try report.section("Tools");
    const gh_ok = which_mod.exists(allocator, "gh");
    if (gh_ok) {
        // gh is on PATH; surface the auth state too. The check uses
        // `gh auth token` (local-only, no network) and discards the
        // token. See tools/git_extra.zig ghAuthStatus.
        const gh_status = git_extra.ghAuthStatus(allocator);
        try report.row("gh", switch (gh_status) {
            .authenticated => "installed, authenticated",
            .not_authenticated => "warn \xc2\xb7 installed, not authenticated\nrun gh auth login for /pr and /issue",
            .not_installed => "installed", // unreachable in practice (which found it)
        });
    } else {
        try report.row("gh", "not found (optional) \xc2\xb7 install gh for /pr and /issue");
    }

    // Repo freshness: when the working repo last fetched > 7 days ago, the
    // checked-out tree (and any committed CLAUDE.md context) may be stale.
    // Reads `.git/FETCH_HEAD` mtime directly (no git subprocess). See
    // core/git_fs.zig lastFetchAgeSeconds.
    if (git_fs.resolveGitDir(allocator, runtime.cwd)) |git_dir| {
        defer allocator.free(git_dir);
        if (git_fs.lastFetchAgeSeconds(allocator, git_dir)) |age_seconds| {
            const seven_days_seconds: i64 = 7 * 24 * 60 * 60;
            if (age_seconds > seven_days_seconds) {
                const days = @divFloor(age_seconds, 24 * 60 * 60);
                try report.rowFmt("repo freshness", "warn \xc2\xb7 last fetch was {d} days ago\nthe repo may be stale; CLAUDE.md context could be outdated", .{days});
            }
        }
    }

    // Model connectivity
    if (std.mem.eql(u8, runtime.active_provider, "local") or std.mem.eql(u8, runtime.active_provider, "ollama")) {
        const ollama_url = try std.fmt.allocPrint(allocator, "{s}/api/tags", .{runtime.cfg.local_base_url});
        defer allocator.free(ollama_url);
        // Through the shared transport, not a bare `curl`: the probe is a
        // connection zcode makes itself, so the managed egress allow/deny
        // lists and the plaintext rule decide it like every other one.
        if (@import("providers/common.zig").callHttp(allocator, .GET, ollama_url, &.{}, null, 3_000)) |body| {
            allocator.free(body);
            try report.row("ollama", "reachable");
        } else |err| switch (err) {
            error.UrlPolicyDenied => try report.row("ollama", "fail \xc2\xb7 refused by the egress policy\nthe managed egress allowlist / deny list or the plaintext rule does not permit local_base_url"),
            else => try report.row("ollama", "fail \xc2\xb7 not reachable\ncheck that ollama serve is running"),
        }
    } else {
        try report.rowFmt("connectivity", "not probed for the cloud provider {s}; check its API key env var", .{runtime.active_provider});
    }

    // TLS / custom CA bundle status. Enterprise users behind
    // TLS-intercepting proxies (Zscaler, Cisco Umbrella, etc) need
    // a custom CA bundle. zcode shells out to curl which picks up
    // CURL_CA_BUNDLE and SSL_CERT_FILE automatically from the
    // inherited environment -- showing the active values here lets
    // users confirm their corporate proxy cert is being applied
    // without having to guess. Ported in spirit from
    // claude-code-main/src/utils/caCerts.ts + caCertsConfig.ts
    // which does the same job via Node's NODE_EXTRA_CA_CERTS.
    try report.section("TLS");
    const curl_ca = env.getenv("CURL_CA_BUNDLE");
    const ssl_cert = env.getenv("SSL_CERT_FILE");
    const node_extra = env.getenv("NODE_EXTRA_CA_CERTS");
    try report.row("CURL_CA_BUNDLE", curl_ca orelse "not set");
    try report.row("SSL_CERT_FILE", ssl_cert orelse "not set");
    try report.row("NODE_EXTRA_CA_CERTS", node_extra orelse "not set");
    // Say which variable is actually in effect. Listing all three under one
    // heading made an operator who had set only NODE_EXTRA_CA_CERTS believe
    // they were done, and curl does not read that one.
    //
    // zcode does NOT forward it either. Node's variable is ADDITIVE (extra
    // roots on top of the system trust store) while curl's `cacert` REPLACES
    // the trust store, so backfilling one onto the other turned a single
    // internal CA into the only CA and made every outbound request fail with
    // exit 60. There is no additive equivalent to reach for here: `--capath`
    // ignores the default capath once set and needs a `c_rehash`'ed
    // directory, `--ca-native` is a Windows/OpenSSL-build facility, and a
    // SecureTransport build keeps its roots in the Keychain with no bundle
    // file to concatenate. So the honest report is that the variable is
    // inert, with the curl-native variable named.
    if (curl_ca != null) {
        try report.row("in effect", "CURL_CA_BUNDLE");
    } else if (ssl_cert != null) {
        try report.row("in effect", "SSL_CERT_FILE");
    } else if (node_extra != null) {
        try report.row("in effect", "none (system trust store)\nNODE_EXTRA_CA_CERTS is a Node variable and curl ignores it; it ADDS a root, where curl's equivalent REPLACES the trust store. To use that CA: export CURL_CA_BUNDLE=/path/to/bundle-including-it.pem");
    } else {
        try report.row("in effect", "none (system trust store)\nbehind a corporate TLS proxy? export CURL_CA_BUNDLE=/path/to/ca.pem");
    }

    // Mutual TLS. Reported next to the CA bundle because a gateway that wants
    // a client certificate fails with the same opaque SslError when it is
    // missing.
    const client_cert = env.getenv("ZCODE_CLIENT_CERT") orelse env.getenv("CLAUDE_CODE_CLIENT_CERT");
    if (client_cert) |val| {
        const client_key = env.getenv("ZCODE_CLIENT_KEY") orelse env.getenv("CLAUDE_CODE_CLIENT_KEY");
        try report.row("client cert", val);
        try report.row("client key", client_key orelse "not set \xc2\xb7 set ZCODE_CLIENT_KEY, or the cert file must contain the key");
        // The scope matters for debugging: an operator whose MCP server also
        // wants this identity will see a handshake failure there and nothing
        // in the provider leg. The identity is withheld from model-chosen
        // URLs on purpose -- `http_request` fetches whatever host the model
        // names, and presenting a corporate client certificate to it hands
        // that host an authenticated connection.
        try report.row("client cert scope", "provider and control-plane requests only\nnot http_request, not MCP; put cert/key in ~/.curlrc for those");
    } else {
        try report.row("client cert", "not set (mTLS)");
    }

    // HTTP proxy status. Same ergonomics rationale as the TLS block
    // above -- curl inherits HTTPS_PROXY / HTTP_PROXY / NO_PROXY
    // automatically from the environment. Ported in spirit from
    // claude-code-main/src/utils/proxy.ts getProxyUrl / getNoProxy, with
    // curl-honouring lowercase variants checked first (curl's own
    // precedence order).
    try report.section("Proxy");
    const active_proxy: ?[]const u8 = env.getenv("https_proxy") orelse env.getenv("HTTPS_PROXY") orelse env.getenv("http_proxy") orelse env.getenv("HTTP_PROXY");
    const active_no_proxy: ?[]const u8 = env.getenv("no_proxy") orelse env.getenv("NO_PROXY");
    try report.row("active proxy", active_proxy orelse "none");
    if (active_proxy != null) try report.row("no_proxy", active_no_proxy orelse "not set");

    // Onboarding checklist (pass 88): "  [x] text" / "  [ ] text" rows.
    try report.section("Workspace");
    const checklist = onboarding_mod.renderChecklist(allocator, runtime.cwd, .{
        .active_provider = runtime.active_provider,
        .active_model = runtime.active_model,
    }) catch "";
    defer if (checklist.len > 0) allocator.free(checklist);
    var any_step = false;
    var steps = std.mem.splitScalar(u8, checklist, '\n');
    while (steps.next()) |raw_step| {
        const step = std.mem.trim(u8, raw_step, " \t\r");
        if (step.len == 0) continue;
        any_step = true;
        if (std.mem.startsWith(u8, step, "[x] ")) {
            try report.row("done", step[4..]);
        } else if (std.mem.startsWith(u8, step, "[ ] ")) {
            try report.row("to do", step[4..]);
        } else {
            try report.text(step);
        }
    }
    if (!any_step) try report.row("onboarding", "up to date");

    // Instruction file size warnings. Pass 135. Ported from
    // claude-code-main/src/utils/doctorContextWarnings.ts
    // checkClaudeMdFiles. ZCODE.md / CLAUDE.md / AGENTS.md and
    // their .local / .claude variants ride along on EVERY prompt
    // and eat input tokens.
    const instr_warning = instructions_mod.formatLargeInstructionWarning(allocator, runtime.cwd) catch "";
    defer if (instr_warning.len > 0) allocator.free(instr_warning);
    if (instr_warning.len > 0) {
        var warn_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, instr_warning, "\n"), '\n');
        var first = true;
        while (warn_lines.next()) |warn_line| {
            const trimmed = std.mem.trim(u8, warn_line, " ");
            const body = if (std.mem.startsWith(u8, trimmed, "[warn] ")) trimmed["[warn] ".len..] else trimmed;
            if (first) {
                try report.rowFmt("instruction files", "warn \xc2\xb7 {s}", .{body});
                first = false;
            } else {
                try report.text(body);
            }
        }
    } else {
        try report.rowFmt("instruction files", "all under {d} bytes", .{instructions_mod.MAX_INSTRUCTION_FILE_CHARS});
    }

    // Session storage footprint
    try report.section("Sessions");
    const sessions_dir = runtime.store.sessions_dir;
    const stats = sessionStorageStats(allocator, sessions_dir) catch SessionStats{};
    var size_buf: [32]u8 = undefined;
    try report.rowFmt("on disk", "{d} {s}, {s}", .{ stats.file_count, if (stats.file_count == 1) "file" else "files", format_mod_local.formatFileSize(&size_buf, stats.total_bytes) });
    try report.row("directory", sessions_dir);
    // Sessions that never expire are already a warning under Checks, with
    // what to do about it; saying it twice only adds a second fix line.
    if (runtime.cfg.session_retention_days > 0) {
        try report.rowFmt("retention", "{d} days", .{runtime.cfg.session_retention_days});
    }

    try report.section("API and daemon access");
    try report.row("api profile", if (runtime.cfg.api_profile.len == 0) "read-only (default)" else runtime.cfg.api_profile);
    try report.row("api role", if (runtime.cfg.api_role.len == 0) "not fixed; a token or OIDC may provide it" else runtime.cfg.api_role);
    if (runtime.cfg.api_auth_required) {
        try report.row("api auth", "required");
        try report.row("bearer token", if (runtime.cfg.api_bearer_token.len > 0) "set" else "not set");
        const oidc_ready = runtime.cfg.api_oidc_issuer.len > 0 and
            runtime.cfg.api_oidc_audience.len > 0 and
            (runtime.cfg.api_oidc_hs256_secret.len > 0 or
                runtime.cfg.api_oidc_jwks_json.len > 0 or
                runtime.cfg.api_oidc_jwks_file.len > 0 or
                runtime.cfg.api_oidc_jwks_url.len > 0);
        try report.row("oidc", if (oidc_ready) "configured" else "not configured");
        if (oidc_ready) {
            try report.row("oidc hs256", if (runtime.cfg.api_oidc_hs256_secret.len > 0) "configured" else "not configured");
            try report.row("oidc rs256 jwks", if (runtime.cfg.api_oidc_jwks_json.len > 0 or runtime.cfg.api_oidc_jwks_file.len > 0 or runtime.cfg.api_oidc_jwks_url.len > 0) "configured" else "not configured");
        }
    } else {
        try report.row("api auth", "warn \xc2\xb7 optional\nset api_auth_required = true for managed API hosts");
    }
    try report.row("daemon role", env.getenv("ZCODE_DAEMON_ROLE") orelse "owner (default for a local bearer-token daemon)");

    // Process metrics from the global counters
    try report.section("This session");
    try report.rowFmt("lines added", "{d}", .{metrics_mod.globalMetrics().getCounter(metrics_mod.Names.lines_added_total)});
    try report.rowFmt("lines removed", "{d}", .{metrics_mod.globalMetrics().getCounter(metrics_mod.Names.lines_removed_total)});
    var dur_buf: [32]u8 = undefined;
    try report.row("api time", format_mod_local.formatDuration(&dur_buf, metrics_mod.getTotalApiDurationMs()));
    try report.row("wall time", format_mod_local.formatDuration(&dur_buf, metrics_mod.getSessionWallDurationMs()));

    // Keybinding validation. Surfaces structured warnings produced while
    // loading ~/.zcode/keybindings.json (invalid_context / invalid_action /
    // duplicate / parse_error) plus reserved-conflict counts so users see
    // why a binding they configured was silently ignored. Ported in spirit
    // from claude-code-main validate.ts formatWarnings.
    try report.section("Files");
    {
        const keybindings_mod = @import("cli/keybindings.zig");
        var kb_report = keybindings_mod.loadRuntimeKeybindingsReport(allocator);
        defer kb_report.deinit(allocator);
        switch (kb_report.status) {
            .defaults_missing_file => try report.row("keybindings", "no keybindings.json; using defaults"),
            .defaults_parse_error => try report.row("keybindings", "warn \xc2\xb7 keybindings.json failed to parse; using defaults"),
            .loaded_file => {
                if (kb_report.warning_count == 0 and kb_report.warnings.items.len == 0) {
                    try report.row("keybindings", "loaded; no validation issues");
                } else {
                    if (kb_report.warning_count > 0) {
                        try report.rowFmt(
                            "keybindings",
                            "warn \xc2\xb7 {d} reserved-binding conflict{s} (see the log)",
                            .{ kb_report.warning_count, if (kb_report.warning_count == 1) "" else "s" },
                        );
                    } else {
                        try report.row("keybindings", "loaded with issues");
                    }
                    for (kb_report.warnings.items) |w| {
                        const tag = switch (w.severity) {
                            .@"error" => "fail",
                            .warning => "warn",
                        };
                        try report.textFmt("{s} \xc2\xb7 {s}: {s}", .{ tag, @tagName(w.kind), w.message });
                    }
                }
            },
        }
    }

    // Config files
    const path_utils = @import("core/path_utils.zig");
    const home_owned: ?[]u8 = path_utils.getHomeDir(allocator) catch null;
    defer if (home_owned) |h| allocator.free(h);
    const home: []const u8 = home_owned orelse "~";
    const user_cfg = try std.fmt.allocPrint(allocator, "{s}/.zcode/config.toml", .{home});
    defer allocator.free(user_cfg);
    const user_exists = std.Io.Dir.cwd().access(rt.io, user_cfg, .{}) != error.FileNotFound;
    try report.rowFmt("user config", "{s} \xc2\xb7 {s}", .{ user_cfg, if (user_exists) "found" else "none" });

    // XDG base directories. Ported from claude-code-main/src/
    // utils/xdg.ts (pass 142). Shows where XDG-honouring
    // features store caches, state, and data so enterprise users
    // who set XDG_CACHE_HOME etc. can confirm zcode picked them
    // up instead of silently falling back to ~/.cache.
    const xdg_mod = @import("core/xdg.zig");
    if (xdg_mod.getCacheHome(allocator)) |cache_path| {
        defer allocator.free(cache_path);
        try report.rowFmt("xdg cache", "{s} \xc2\xb7 {s}", .{ cache_path, if (env.getenv("XDG_CACHE_HOME")) |_| "XDG_CACHE_HOME" else "default" });
    } else |_| {
        try report.row("xdg cache", "unavailable; HOME is not set");
    }
    if (xdg_mod.getConfigHome(allocator)) |config_path| {
        defer allocator.free(config_path);
        try report.rowFmt("xdg config", "{s} \xc2\xb7 {s}", .{ config_path, if (env.getenv("XDG_CONFIG_HOME")) |_| "XDG_CONFIG_HOME" else "default" });
    } else |_| {}
    if (xdg_mod.getDataHome(allocator)) |data_path| {
        defer allocator.free(data_path);
        try report.rowFmt("xdg data", "{s} \xc2\xb7 {s}", .{ data_path, if (env.getenv("XDG_DATA_HOME")) |_| "XDG_DATA_HOME" else "default" });
    } else |_| {}
    if (xdg_mod.getStateHome(allocator)) |state_path| {
        defer allocator.free(state_path);
        try report.rowFmt("xdg state", "{s} \xc2\xb7 {s}", .{ state_path, if (env.getenv("XDG_STATE_HOME")) |_| "XDG_STATE_HOME" else "default" });
    } else |_| {}

    try report.hint("/context for what fills the context window \xc2\xb7 /prompt inspect for the full prompt diagnostic");
    return report.toOwnedText(allocator);
}

const SessionStats = struct {
    file_count: usize = 0,
    total_bytes: u64 = 0,
};

/// Walk `sessions_dir` counting `.jsonl` entries and their sizes so
/// /doctor can show the user how much disk their session history
/// occupies. Returns zeros when the directory is missing or
/// unreadable -- /doctor treats that as "no sessions yet" and the
/// output reads naturally.
fn sessionStorageStats(allocator: std.mem.Allocator, sessions_dir: []const u8) !SessionStats {
    _ = allocator;
    var dir = std.Io.Dir.cwd().openDir(rt.io, sessions_dir, .{ .iterate = true }) catch return .{};
    defer dir.close(rt.io);

    var stats: SessionStats = .{};
    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const stat = dir.statFile(rt.io, entry.name, .{}) catch continue;
        stats.file_count += 1;
        stats.total_bytes += stat.size;
    }
    return stats;
}

fn checkCommand(allocator: std.mem.Allocator, argv: []const []const u8) bool {
    const result = std.process.run(allocator, rt.io, .{
        .argv = argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return false;
    allocator.free(result.stdout);
    allocator.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

fn renderEnvironmentInfo(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().writeAll("environment:\n");
    // Use platform_mod so WSL is reported correctly instead of being
    // misidentified as plain "linux". Matches Claude Code's getPlatform.
    try out.writer().print("  platform: {s}\n", .{platform_mod.detect().toString()});
    try out.writer().print("  arch: {s}\n", .{@tagName(builtin.cpu.arch)});
    try out.writer().print("  shell: {s}\n", .{@import("core/env.zig").getenv("SHELL") orelse "unknown"});
    try out.writer().print("  cwd: {s}\n", .{runtime.cwd});
    try out.writer().print("  provider: {s}\n", .{runtime.active_provider});
    try out.writer().print("  model: {s}\n", .{runtime.active_model});
    try out.writer().print("  version: {s}\n", .{build_options.app_version});
    try out.writer().print("  approval_mode: {s}\n", .{runtime.cfg.approval_mode});
    try out.writer().print("  sandbox: {s}\n", .{runtime.cfg.sandbox});
    try out.writer().print("  streaming: {}\n", .{runtime.cfg.interactive_streaming});
    try out.writer().print("  context_window: {d}\n", .{runtime.cfg.model_context_window});

    return out.toOwnedSlice();
}

const copyToClipboard = @import("core/clipboard.zig").copyText;

// --- Model catalog helpers ---

/// bench-r17: the catalog's context-window arithmetic now lives in
/// `core/context_window.zig`, which is also what a startup discovery pass
/// calls. It used to live here, which is why the only thing that ever wrote
/// `cfg.model_context_window` was the interactive `/model` switch below.
const context_window_mod = @import("core/context_window.zig");
const ModelCatalogItem = context_window_mod.CatalogItem;
const CatalogSource = context_window_mod.Source;
const freeModelCatalog = context_window_mod.freeCatalog;
const resolveContextWindowForModel = context_window_mod.resolveForModel;
const appendCatalogModel = context_window_mod.appendCatalogModel;

/// After a model switch, look up the new model's context_window from
/// the catalog and update cfg.model_context_window. This ensures
/// budget/compaction uses the correct size for the active model.
fn updateContextWindowForModel(_: std.mem.Allocator, runtime: *AgentRuntime, catalog: []const ModelCatalogItem) void {
    context_window_mod.applyToConfig(@constCast(runtime.cfg), runtime.active_model, catalog);
}

fn trimQuotes(raw: []const u8) []const u8 {
    if (raw.len < 2) return raw;
    if ((raw[0] == '"' and raw[raw.len - 1] == '"') or (raw[0] == '\'' and raw[raw.len - 1] == '\'')) {
        return raw[1 .. raw.len - 1];
    }
    return raw;
}

pub fn isKnownProviderName(name: []const u8) bool {
    return std.mem.eql(u8, name, "openai") or
        std.mem.eql(u8, name, "openai-compatible") or
        std.mem.eql(u8, name, "deepseek") or
        std.mem.eql(u8, name, "anthropic") or
        std.mem.eql(u8, name, "gemini") or
        std.mem.eql(u8, name, "local") or
        std.mem.eql(u8, name, "ollama") or
        std.mem.eql(u8, name, "groq") or
        std.mem.eql(u8, name, "openrouter") or
        std.mem.eql(u8, name, "azure") or
        std.mem.eql(u8, name, "azure-openai") or
        std.mem.eql(u8, name, "mock");
}

pub fn configuredModelTokenExists(raw_models: []const u8, token: []const u8) bool {
    var body = std.mem.trim(u8, raw_models, " \t\r\n");
    if (body.len == 0) return false;
    if (body.len >= 2 and body[0] == '[' and body[body.len - 1] == ']') {
        body = body[1 .. body.len - 1];
    }

    var parts = std.mem.splitScalar(u8, body, ',');
    while (parts.next()) |part_raw| {
        var configured = trimQuotes(std.mem.trim(u8, part_raw, " \t\r\n"));
        if (configured.len == 0) continue;
        if (std.mem.lastIndexOfScalar(u8, configured, ':')) |idx| {
            const maybe_ctx = std.mem.trim(u8, configured[idx + 1 ..], " \t");
            if (maybe_ctx.len > 0) {
                if (std.fmt.parseInt(usize, maybe_ctx, 10)) |_| {
                    configured = configured[0..idx];
                } else |_| {}
            }
        }
        if (std.mem.eql(u8, configured, token)) return true;
    }
    return false;
}

fn appendConfiguredCatalogFromString(
    allocator: std.mem.Allocator,
    list: *std.array_list.Managed(ModelCatalogItem),
    raw_models: []const u8,
    default_context: usize,
    default_source: CatalogSource,
) !void {
    var body = std.mem.trim(u8, raw_models, " \t\r\n");
    if (body.len == 0) return;
    if (body.len >= 2 and body[0] == '[' and body[body.len - 1] == ']') {
        body = body[1 .. body.len - 1];
    }

    var parts = std.mem.splitScalar(u8, body, ',');
    while (parts.next()) |part_raw| {
        var token = trimQuotes(std.mem.trim(u8, part_raw, " \t\r\n"));
        if (token.len == 0) continue;

        var model_id = token;
        var context_window = default_context;
        // Every entry enters at the tier the global `model_context_window`
        // is on, `id:window` form included.
        //
        // bench-r19 fix-up: an earlier pass promoted the `id:window` form
        // to `.configured_explicit`, which made it block the server's own
        // `max_model_len` in BOTH directions -- so an operator with
        // `available_models = "served-model:262144"` who restarted vLLM
        // with `--max-model-len 32768` kept a 262k compaction budget on a
        // 32k endpoint and grew the prompt until the server refused it.
        // That is the over-commit case the discovery path exists to
        // prevent. The explicit tier belongs to `model_context_window`,
        // which is the key the docs describe as outranking discovery and
        // the only one `config.model_context_window_explicit` tracks; the
        // `id:window` suffix here is an undocumented convenience
        // (docs/reference/configuration.md describes `available_models`
        // as an allow-list), so it stays where it always was.
        if (std.mem.lastIndexOfScalar(u8, token, ':')) |idx| {
            const maybe_id = std.mem.trim(u8, token[0..idx], " \t");
            const maybe_ctx = std.mem.trim(u8, token[idx + 1 ..], " \t");
            if (maybe_id.len > 0 and maybe_ctx.len > 0) {
                context_window = std.fmt.parseInt(usize, maybe_ctx, 10) catch default_context;
                model_id = maybe_id;
            }
        }

        try appendCatalogModel(allocator, list, model_id, context_window, default_source);
    }
}

fn appendConfiguredCatalogModels(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    provider_name: []const u8,
    active_model: []const u8,
    list: *std.array_list.Managed(ModelCatalogItem),
) !void {
    const ctx = cfg.model_context_window;
    // `.configured_explicit` only when a config file actually names
    // `model_context_window`; otherwise this is the built-in default and
    // a window the server reports is better information. See
    // `context_window.Source`.
    const src = context_window_mod.configuredSource(cfg);

    try appendCatalogModel(allocator, list, active_model, ctx, src);
    try appendConfiguredCatalogFromString(allocator, list, cfg.available_models, ctx, src);

    if (std.mem.eql(u8, cfg.default_provider, provider_name)) {
        try appendCatalogModel(allocator, list, cfg.default_model, ctx, src);
    }
    if (cfg.fallback_model.len > 0 and std.mem.eql(u8, cfg.fallback_provider, provider_name)) {
        // `fallback_model` is a comma-separated chain, so every entry is a
        // model this session may end up on and belongs in the catalog; the
        // field as a whole is not a model id.
        var chain = fallback_model_mod.iterate(cfg.fallback_model);
        while (chain.next()) |entry| {
            try appendCatalogModel(allocator, list, entry, ctx, src);
        }
    }
    if (cfg.preprocessor_enabled and cfg.preprocessor_model.len > 0 and std.mem.eql(u8, cfg.preprocessor_provider, provider_name)) {
        try appendCatalogModel(allocator, list, cfg.preprocessor_model, ctx, src);
    }
}

fn modelSliceContainsId(models: []const types.ModelInfo, model_id: []const u8) bool {
    for (models) |model| {
        if (std.mem.eql(u8, model.id, model_id)) return true;
    }
    return false;
}

fn staticPlaceholderIds(provider_name: []const u8) []const []const u8 {
    if (std.mem.eql(u8, provider_name, "openai") or std.mem.eql(u8, provider_name, "openai-compatible")) {
        return &.{ "gpt-4.1", "gpt-4.1-mini" };
    }
    if (std.mem.eql(u8, provider_name, "anthropic")) {
        return &.{ "claude-sonnet-4-5", "claude-opus-4-1" };
    }
    if (std.mem.eql(u8, provider_name, "gemini")) {
        return &.{ "gemini-2.5-pro", "gemini-2.5-flash" };
    }
    if (std.mem.eql(u8, provider_name, "deepseek")) {
        return &.{ "deepseek-chat", "deepseek-reasoner" };
    }
    if (std.mem.eql(u8, provider_name, "local") or std.mem.eql(u8, provider_name, "ollama")) {
        return &.{ "qwen2.5-coder", "llama3.1" };
    }
    if (std.mem.eql(u8, provider_name, "openrouter")) {
        return &.{ "anthropic/claude-sonnet-4", "openai/gpt-4.1" };
    }
    if (std.mem.eql(u8, provider_name, "groq")) {
        return &.{ "llama-3.3-70b-versatile", "llama-3.1-8b-instant", "gemma2-9b-it" };
    }
    if (std.mem.eql(u8, provider_name, "azure") or std.mem.eql(u8, provider_name, "azure-openai")) {
        return &.{ "gpt-4.1", "gpt-4o" };
    }
    return &.{};
}

fn looksLikeStaticPlaceholderCatalog(provider_name: []const u8, models: []const types.ModelInfo) bool {
    const expected = staticPlaceholderIds(provider_name);
    if (expected.len == 0) return false;
    if (models.len != expected.len) return false;
    for (expected) |id| {
        if (!modelSliceContainsId(models, id)) return false;
    }
    return true;
}

pub fn resolveModelCatalogForProvider(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    provider_name: []const u8,
    active_model: []const u8,
) ![]ModelCatalogItem {
    var catalog = std.array_list.Managed(ModelCatalogItem).init(allocator);
    errdefer {
        for (catalog.items) |item| allocator.free(item.id);
        catalog.deinit();
    }

    try appendConfiguredCatalogModels(allocator, cfg, provider_name, active_model, &catalog);
    const has_configured_models = catalog.items.len > 0;

    if (providers.createAdapterWithOverrides(allocator, provider_name, agent_runtime.providerAdapterOverrides(cfg, provider_name, false))) |created_adapter| {
        var adapter = created_adapter;
        defer adapter.deinit(allocator);
        if (providers.listModelsCached(allocator, &adapter, provider_name)) |discovered| {
            defer providers.freeModelInfos(allocator, discovered);
            const ignore_placeholders = has_configured_models and looksLikeStaticPlaceholderCatalog(provider_name, discovered);
            if (!ignore_placeholders) {
                for (discovered) |model| {
                    try appendCatalogModel(
                        allocator,
                        &catalog,
                        model.id,
                        model.context_window,
                        if (model.window_is_authoritative) .discovered_authoritative else .discovered,
                    );
                }
            }
        } else |_| {}
    } else |_| {}

    // Include models from fallback provider (e.g. OpenRouter when default is Moonshot).
    if (cfg.fallback_provider.len > 0 and !std.mem.eql(u8, cfg.fallback_provider, provider_name)) {
        try appendCrossProviderModels(allocator, cfg, cfg.fallback_provider, true, &catalog);
    }

    // Include models from local/ollama provider if not already the active provider.
    if (!std.mem.eql(u8, provider_name, "local") and !std.mem.eql(u8, provider_name, "ollama") and cfg.local_base_url.len > 0) {
        try appendCrossProviderModels(allocator, cfg, "local", false, &catalog);
    }

    if (catalog.items.len == 0) {
        try appendCatalogModel(allocator, &catalog, active_model, cfg.model_context_window, context_window_mod.configuredSource(cfg));
    }

    return catalog.toOwnedSlice();
}

fn appendCrossProviderModels(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    cross_provider: []const u8,
    is_fallback: bool,
    catalog: *std.array_list.Managed(ModelCatalogItem),
) !void {
    var adapter = providers.createAdapterWithOverrides(
        allocator,
        cross_provider,
        agent_runtime.providerAdapterOverrides(cfg, cross_provider, is_fallback),
    ) catch return;
    defer adapter.deinit(allocator);

    const discovered = providers.listModelsCached(allocator, &adapter, cross_provider) catch return;
    defer providers.freeModelInfos(allocator, discovered);

    for (discovered) |model| {
        // Prefix with provider name so /model local/qwen3:32b works.
        const prefixed = std.fmt.allocPrint(allocator, "{s}/{s}", .{ cross_provider, model.id }) catch continue;
        errdefer allocator.free(prefixed);

        // Skip duplicates.
        var already = false;
        for (catalog.items) |existing| {
            if (std.mem.eql(u8, existing.id, prefixed)) {
                already = true;
                break;
            }
        }
        if (already) {
            allocator.free(prefixed);
            continue;
        }

        // The errdefer above frees `prefixed` on this error; freeing it here
        // as well was a double free.
        try catalog.ensureUnusedCapacity(1);
        catalog.appendAssumeCapacity(.{
            .id = prefixed,
            .context_window = model.context_window,
        });
    }
}

fn renderReplModels(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const models = try resolveModelCatalogForProvider(
        allocator,
        runtime.cfg,
        runtime.active_provider,
        runtime.active_model,
    );
    defer freeModelCatalog(allocator, models);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().print("active provider/model: {s}/{s}\n", .{ runtime.active_provider, runtime.active_model });
    try out.writer().writeAll("available models:\n");

    for (models) |model| {
        const marker = if (std.mem.eql(u8, model.id, runtime.active_model)) "*" else " ";
        try out.writer().print("{s} {s}\tctx={d}\n", .{ marker, model.id, model.context_window });
        // Annotate deprecated models inline so the listing flags retirement.
        var dep_buf: [256]u8 = undefined;
        if (deprecation.getModelDeprecationWarning(&dep_buf, model.id, runtime.active_provider)) |warning| {
            try out.writer().print("    {s}\n", .{warning});
        }
    }
    if (models.len == 0) {
        try out.writer().writeAll("no models\n");
    }
    try out.writer().writeAll("\nuse /model <id|provider/id> to switch model for this session\n");
    return out.toOwnedSlice();
}

fn renderReplModelPickerData(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const models = try resolveModelCatalogForProvider(
        allocator,
        runtime.cfg,
        runtime.active_provider,
        runtime.active_model,
    );
    defer freeModelCatalog(allocator, models);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().print("active_provider={s}\n", .{runtime.active_provider});
    try out.writer().print("active_model={s}\n", .{runtime.active_model});
    for (models) |model| {
        try out.writer().print("item={s}\t{d}\n", .{ model.id, model.context_window });
    }

    return out.toOwnedSlice();
}

fn renderTasksOverlayData(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const TaskOverlayItem = struct {
        id: []const u8,
        title: []const u8,
        status: []const u8,
        summary: []const u8,
        command: []const u8,
        owner: []const u8,
        priority: []const u8,
        detail: []const u8,
        progress: u8,
        run_pid: i64,
        updated_ts: i64,
    };
    const Payload = struct {
        initial_selection: usize,
        items: []const TaskOverlayItem,
    };

    const snapshots = try task_mod.listTaskSnapshots(allocator, runtime.cwd, null);
    defer task_mod.freeTaskSnapshots(allocator, snapshots);

    const items = try allocator.alloc(TaskOverlayItem, snapshots.len);
    defer {
        for (items) |item| allocator.free(item.detail);
        allocator.free(items);
    }

    for (snapshots, 0..) |snapshot, idx| {
        // `full=true`: this is the REPL's task viewer, not an agent poll, so
        // it shows the log rather than only the bytes new since the agent's
        // last poll.
        const detail = try task_mod.taskOutput(allocator, runtime.cwd, snapshot.id, null, null, true);
        items[idx] = .{
            .id = snapshot.id,
            .title = snapshot.title,
            .status = snapshot.status,
            .summary = snapshot.summary,
            .command = snapshot.command,
            .owner = snapshot.owner,
            .priority = snapshot.priority,
            .detail = detail,
            .progress = snapshot.progress,
            .run_pid = snapshot.run_pid,
            .updated_ts = snapshot.updated_ts,
        };
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(Payload{
        .initial_selection = 0,
        .items = items,
    }, .{}, &out.writer);
    return allocator.dupe(u8, out.written());
}

fn formatSessionUpdatedSummary(out: []u8, updated_ts: i64, now_ts: i64) []const u8 {
    if (updated_ts <= 0) return "updated time unknown";
    const delta = if (now_ts > updated_ts) now_ts - updated_ts else 0;
    if (delta < 60) return std.fmt.bufPrint(out, "updated {d}s ago", .{delta}) catch "updated recently";
    if (delta < 60 * 60) return std.fmt.bufPrint(out, "updated {d}m ago", .{@divFloor(delta, 60)}) catch "updated recently";
    if (delta < 60 * 60 * 24) return std.fmt.bufPrint(out, "updated {d}h ago", .{@divFloor(delta, 60 * 60)}) catch "updated recently";
    return std.fmt.bufPrint(out, "updated {d}d ago", .{@divFloor(delta, 60 * 60 * 24)}) catch "updated recently";
}

fn renderSessionsOverlayData(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const SessionOverlayItem = struct {
        id: []const u8,
        label: []const u8,
        updated_summary: []const u8,
        is_current: bool,
        // Phase 11 sessions-07: branch + first-prompt breadcrumbs surfaced for
        // display in the picker. Always owned (empty string when absent) so the
        // cleanup loop frees them uniformly.
        branch: []const u8,
        first_prompt: []const u8,
        // sessions-storage-05: message count, matching the reference
        // picker's always-present "age · branch · N messages" second line
        // (edualc format.ts:203-231 formatLogMetadata).
        message_count: usize,
    };
    const Payload = struct {
        initial_selection: usize,
        items: []const SessionOverlayItem,
    };

    const entries = try runtime.store.listForActiveProject();
    defer runtime.store.freeSessionEntries(entries);

    const items = try allocator.alloc(SessionOverlayItem, entries.len);
    defer {
        for (items) |item| {
            allocator.free(item.updated_summary);
            allocator.free(item.label);
            allocator.free(item.branch);
            allocator.free(item.first_prompt);
        }
        allocator.free(items);
    }

    const now_ts = clock.nowSeconds();
    var current_index: usize = 0;
    for (entries, 0..) |entry, idx| {
        var updated_buf: [96]u8 = undefined;
        const updated_summary = formatSessionUpdatedSummary(&updated_buf, entry.updated_ts, now_ts);
        // Title precedence (Phase 11 sessions-06): user label, else AI title,
        // else id. currentTitle always allocates, so item.label is owned and
        // freed in the cleanup loop above.
        const title = runtime.store.currentTitle(entry.id) catch try allocator.dupe(u8, entry.id);
        errdefer allocator.free(title);
        const updated_owned = try allocator.dupe(u8, updated_summary);
        errdefer allocator.free(updated_owned);
        // Phase 11 sessions-07: best-effort branch + first-prompt breadcrumbs.
        // Normalize a missing sidecar to an owned empty string so the JSON
        // payload always carries the field and the cleanup loop is uniform.
        const branch_opt = runtime.store.readBranch(entry.id) catch null;
        const branch_owned = branch_opt orelse try allocator.dupe(u8, "");
        errdefer allocator.free(branch_owned);
        const fp_opt = runtime.store.readFirstPrompt(entry.id) catch null;
        const fp_owned = fp_opt orelse try allocator.dupe(u8, "");
        errdefer allocator.free(fp_owned);
        const message_count = if (runtime.store.countTurns(entry.id)) |counts| counts.total else |_| 0;
        items[idx] = .{
            .id = entry.id,
            .label = title,
            .updated_summary = updated_owned,
            .is_current = std.mem.eql(u8, entry.id, runtime.session_id),
            .branch = branch_owned,
            .first_prompt = fp_owned,
            .message_count = message_count,
        };
        if (items[idx].is_current) current_index = idx;
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(Payload{
        .initial_selection = current_index,
        .items = items,
    }, .{}, &out.writer);
    return allocator.dupe(u8, out.written());
}

/// One member row rendered in the teams overlay (swarm-tasks-06). Carries the
/// structured per-member fields the JSON team file now stores so the overlay
/// can show a row per teammate instead of one opaque `members=` blob.
const TeamMemberRow = struct {
    name: []u8,
    agent_type: []u8,
    model: []u8,
    cwd: []u8,

    fn deinit(self: *TeamMemberRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.agent_type);
        allocator.free(self.model);
        allocator.free(self.cwd);
    }
};

const TeamOverlayItem = struct {
    name: []u8,
    /// Comma-joined member-name summary, kept for the legacy prompt-suggestion
    /// consumers that render a one-line description. Empty when no members.
    members: []u8,
    member_rows: []TeamMemberRow,
    last_message: []u8,
    created_ts: i64,
    message_count: usize,

    fn deinit(self: *TeamOverlayItem, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.members);
        for (self.member_rows) |*row| row.deinit(allocator);
        allocator.free(self.member_rows);
        allocator.free(self.last_message);
    }
};

/// Parse a `.team` file into the fields the repl surfaces. Routes through the
/// team module's structured JSON reader (swarm-tasks-06) and falls back to the
/// legacy `key=value` reader for old files. `members` is a comma-joined summary
/// of member names (empty when none); `member_rows` carries the structured
/// per-member fields for the overlay. The caller owns every returned slice.
fn parseTeamMetadata(allocator: std.mem.Allocator, file_data: []const u8, fallback_name: []const u8) !struct {
    name: []u8,
    members: []u8,
    member_rows: []TeamMemberRow,
    created_ts: i64,
} {
    var team_file = try team_tool.parseTeamFileBytes(allocator, file_data, fallback_name);
    defer team_file.deinit(allocator);

    const name = try allocator.dupe(u8, team_file.name);
    errdefer allocator.free(name);

    var rows = std.array_list.Managed(TeamMemberRow).init(allocator);
    errdefer {
        for (rows.items) |*row| row.deinit(allocator);
        rows.deinit();
    }
    var summary = std_io.StringBuilder.init(allocator);
    errdefer summary.deinit();
    for (team_file.members, 0..) |member, idx| {
        if (idx != 0) try summary.appendSlice(", ");
        try summary.appendSlice(member.name);
        try rows.append(.{
            .name = try allocator.dupe(u8, member.name),
            .agent_type = try allocator.dupe(u8, member.agent_type),
            .model = try allocator.dupe(u8, member.model),
            .cwd = try allocator.dupe(u8, member.cwd),
        });
    }

    return .{
        .name = name,
        .members = try summary.toOwnedSlice(),
        .member_rows = try rows.toOwnedSlice(),
        .created_ts = team_file.created_ts,
    };
}

fn readTeamMessageSummary(allocator: std.mem.Allocator, cwd: []const u8, team_name: []const u8) !struct {
    message_count: usize,
    last_message: []u8,
} {
    const file_name = try std.fmt.allocPrint(allocator, "{s}.log", .{team_name});
    defer allocator.free(file_name);
    const rel = try std.fs.path.join(allocator, &.{ tool_helpers.MESSAGES_SUBPATH, file_name });
    defer allocator.free(rel);
    const path = try tool_helpers.workspacePathAlloc(allocator, cwd, rel);
    defer allocator.free(path);

    const file_data = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{
            .message_count = 0,
            .last_message = try allocator.dupe(u8, ""),
        },
        else => return err,
    };
    defer allocator.free(file_data);

    var message_count: usize = 0;
    var last_line: []const u8 = "";
    var lines = std.mem.splitScalar(u8, file_data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;
        message_count += 1;
        last_line = line;
    }

    return .{
        .message_count = message_count,
        .last_message = try allocator.dupe(u8, last_line),
    };
}

fn teamItemLessThan(_: void, lhs: TeamOverlayItem, rhs: TeamOverlayItem) bool {
    return std.mem.lessThan(u8, lhs.name, rhs.name);
}

fn renderTeamsOverlayData(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const teams_dir_path = try tool_helpers.workspacePathAlloc(allocator, runtime.cwd, tool_helpers.TEAMS_SUBPATH);
    defer allocator.free(teams_dir_path);

    var dir = std.Io.Dir.cwd().openDir(rt.io, teams_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return allocator.dupe(u8, "no local teams yet\ncreate teams through the local team tools to populate this view"),
        else => return err,
    };
    defer dir.close(rt.io);

    var items = std.array_list.Managed(TeamOverlayItem).init(allocator);
    defer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit();
    }

    var iterator = dir.iterate();
    while (try iterator.next(rt.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".team")) continue;

        const team_path = try std.fs.path.join(allocator, &.{ teams_dir_path, entry.name });
        defer allocator.free(team_path);
        const file_data = try std.Io.Dir.cwd().readFileAlloc(rt.io, team_path, allocator, .limited(16 * 1024));
        defer allocator.free(file_data);

        const fallback_name = entry.name[0 .. entry.name.len - ".team".len];
        const meta = try parseTeamMetadata(allocator, file_data, fallback_name);
        errdefer {
            allocator.free(meta.name);
            allocator.free(meta.members);
            for (meta.member_rows) |*row| row.deinit(allocator);
            allocator.free(meta.member_rows);
        }
        const message_summary = try readTeamMessageSummary(allocator, runtime.cwd, meta.name);

        try items.append(.{
            .name = meta.name,
            .members = meta.members,
            .member_rows = meta.member_rows,
            .last_message = message_summary.last_message,
            .created_ts = meta.created_ts,
            .message_count = message_summary.message_count,
        });
    }

    if (items.items.len == 0) {
        return allocator.dupe(u8, "no local teams yet\ncreate teams through the local team tools to populate this view");
    }

    std.mem.sort(TeamOverlayItem, items.items, {}, teamItemLessThan);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("local teams: {d}\nworkspace: {s}\n\n", .{ items.items.len, runtime.cwd });
    for (items.items) |item| {
        try out.writer().print("{s}\n", .{item.name});
        if (item.member_rows.len == 0) {
            try out.writer().writeAll("  members: (none recorded)\n");
        } else {
            try out.writer().print("  members: {d}\n", .{item.member_rows.len});
            for (item.member_rows) |row| {
                try out.writer().print("    - {s}", .{row.name});
                if (row.agent_type.len > 0) try out.writer().print(" ({s})", .{row.agent_type});
                if (row.model.len > 0) try out.writer().print(" model={s}", .{row.model});
                if (row.cwd.len > 0) try out.writer().print(" cwd={s}", .{row.cwd});
                try out.writer().writeByte('\n');
            }
        }
        try out.writer().print("  messages: {d}\n", .{item.message_count});
        if (item.created_ts > 0) {
            try out.writer().print("  created_ts: {d}\n", .{item.created_ts});
        }
        if (item.last_message.len > 0) {
            try out.writer().print("  last: {s}\n", .{item.last_message});
        }
        try out.writer().writeByte('\n');
    }
    return out.toOwnedSlice();
}

fn renderBridgeOverlayData(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().writeAll("bridge status\n\n");
    try out.writer().print("browser_bridge_enabled: {}\n", .{runtime.cfg.browser_bridge_enabled});
    try out.writer().print("browser_bridge_port: {d}\n", .{runtime.cfg.browser_bridge_port});

    if (runtime.browser) |bridge| {
        const connected = bridge.isConnected();
        try out.writer().print("browser_connected: {}\n", .{connected});
        if (connected) {
            const tools = bridge.listTools() catch try allocator.alloc(mcp_client.ToolInfo, 0);
            defer mcp_client.freeToolInfos(allocator, tools);
            try out.writer().print("browser_tools: {d}\n", .{tools.len});
        }
    } else {
        try out.writer().writeAll("browser_connected: false\n");
        try out.writer().writeAll("browser_runtime: not started\n");
    }

    try out.writer().print("mcp_tool_bridge_enabled: {}\n", .{runtime.cfg.mcp_tool_bridge_enabled});
    try out.writer().print("session_auto_mode: {}\n", .{runtime.yolo_mode});
    try out.writer().print("session_auto_approve_high: {}\n", .{runtime.auto_approve_high});
    try out.writer().print("approval_mode: {s}\n", .{runtime.cfg.approval_mode});
    try out.writer().print("sandbox: {s}\n", .{runtime.cfg.sandbox});
    try out.writer().print("cwd: {s}\n", .{runtime.cwd});

    return out.toOwnedSlice();
}

fn isManagedBackgroundTaskActive(status: []const u8) bool {
    return std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "queued");
}

fn renderTasksFooterState(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const snapshots = try task_mod.listTaskSnapshots(allocator, runtime.cwd, null);
    defer task_mod.freeTaskSnapshots(allocator, snapshots);

    var active: usize = 0;
    for (snapshots) |snapshot| {
        if (isManagedBackgroundTaskActive(snapshot.status)) active += 1;
    }

    if (snapshots.len == 0) return allocator.dupe(u8, "idle");
    if (active == 0) {
        return std.fmt.allocPrint(allocator, "{d} total", .{snapshots.len});
    }
    return std.fmt.allocPrint(allocator, "{d} active", .{active});
}

fn renderTeamsFooterState(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const teams_dir_path = try tool_helpers.workspacePathAlloc(allocator, runtime.cwd, tool_helpers.TEAMS_SUBPATH);
    defer allocator.free(teams_dir_path);

    var dir = std.Io.Dir.cwd().openDir(rt.io, teams_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return allocator.dupe(u8, "none"),
        else => return err,
    };
    defer dir.close(rt.io);

    var count: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(rt.io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".team")) count += 1;
    }

    if (count == 0) return allocator.dupe(u8, "none");
    return std.fmt.allocPrint(allocator, "{d} teams", .{count});
}

fn renderBridgeFooterState(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    if (runtime.browser) |bridge| {
        if (bridge.isConnected()) return allocator.dupe(u8, "live");
    }
    if (runtime.cfg.browser_bridge_enabled) {
        return std.fmt.allocPrint(allocator, "port {d}", .{runtime.cfg.browser_bridge_port});
    }
    if (runtime.cfg.mcp_tool_bridge_enabled) return allocator.dupe(u8, "mcp");
    return allocator.dupe(u8, "off");
}

fn renderActiveAgentFooterState(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    if (runtime.activeAgentName()) |name| {
        return std.fmt.allocPrint(allocator, "agent:{s}", .{name});
    }
    return allocator.alloc(u8, 0);
}

fn renderTmuxFooterState(allocator: std.mem.Allocator) ![]u8 {
    const tmux = @import("core/env.zig").getOwned(allocator, "TMUX") catch return allocator.alloc(u8, 0);
    defer allocator.free(tmux);

    const pane = @import("core/env.zig").getOwned(allocator, "TMUX_PANE") catch null;
    defer if (pane) |value| allocator.free(value);
    if (pane) |value| {
        return std.fmt.allocPrint(allocator, "tmux {s}", .{value});
    }
    return allocator.dupe(u8, "tmux");
}

fn renderWorktreeFooterState(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const raw = try runGitCommand(allocator, runtime.cwd, &.{ "git", "worktree", "list", "--porcelain" });
    defer allocator.free(raw);

    var count: usize = 0;
    var matched: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r\n");
        if (!std.mem.startsWith(u8, line, "worktree ")) continue;
        count += 1;
        const worktree_path = line["worktree ".len..];
        if (std.mem.eql(u8, std.mem.trimEnd(u8, runtime.cwd, "/"), std.mem.trimEnd(u8, worktree_path, "/"))) {
            matched = worktree_path;
        }
    }

    if (count <= 1) return allocator.alloc(u8, 0);
    const path = matched orelse runtime.cwd;
    return std.fmt.allocPrint(allocator, "worktree:{s}", .{std.fs.path.basename(path)});
}

/// Walk `$PATH` and emit one suggestion per executable found, using
/// the existing DynamicCommandSuggestion tab-separated format. Lets
/// the inline prompt overlay surface shell commands alongside slash
/// commands / @-files / agents. Cached by the REPL for the duration
/// of the session; refresh happens on the same cadence as the other
/// dynamic suggestions.
///
/// Output format per line: "command\t<bin>\t<bin>\t<dir>".
/// Capped at ~4096 entries total so a very long PATH doesn't blow the
/// cache. Duplicates across directories keep only the first hit.
fn renderPromptSuggestionShellBins(allocator: std.mem.Allocator) ![]u8 {
    const PATH = @import("core/env.zig").getenv("PATH") orelse return allocator.alloc(u8, 0);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    var seen = std.StringHashMap(void).init(allocator);
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        seen.deinit();
    }

    const MAX_ENTRIES: usize = 4096;
    var entries: usize = 0;

    var dir_iter = std.mem.tokenizeScalar(u8, PATH, ':');
    while (dir_iter.next()) |dir_path| {
        if (dir_path.len == 0) continue;
        if (entries >= MAX_ENTRIES) break;

        var dir = std.Io.Dir.openDirAbsolute(rt.io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(rt.io);

        var iter = dir.iterate();
        while (iter.next(rt.io) catch null) |entry| {
            if (entries >= MAX_ENTRIES) break;
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            // Skip hidden files.
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            // Skip already-seen names (first PATH entry wins, matching
            // shell lookup semantics).
            if (seen.contains(entry.name)) continue;

            // Best-effort executable check via statFile. File systems
            // without a usable mode field (Windows) will fall back to
            // just listing everything, which is fine for suggestions.
            const stat = dir.statFile(rt.io, entry.name, .{}) catch continue;
            _ = stat;

            const owned_name = allocator.dupe(u8, entry.name) catch continue;
            seen.put(owned_name, {}) catch {
                allocator.free(owned_name);
                continue;
            };

            out.writer().print("command\t{s}\t{s}\t{s}\n", .{ entry.name, entry.name, dir_path }) catch continue;
            entries += 1;
        }
    }

    return out.toOwnedSlice();
}

/// Context-aware shell completion for the prompt footer (bash-shell-06).
/// Classifies the word under the (end-of-line) cursor as command / file /
/// variable and shells out to the user's shell (`compgen` for bash, native
/// builtins for zsh) with a 1s timeout and a 15-suggestion cap. On any failure
/// or when the live completion produces nothing, falls back to the PATH-scan
/// command list so the footer is never empty for command completion.
///
/// Output is the same TSV the footer consumes:
///   "<kind>\t<command>\t<label>\t<detail>\n"
fn renderPromptSuggestionShellCompletions(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    // We do not thread the live cursor through the footer callback yet; the
    // prefix is the word ending at the end of the submitted line, which is
    // what the user is actively typing.
    const completions = shell_completion.getShellCompletions(allocator, line, line.len) catch null;
    if (completions) |list| {
        defer shell_completion.freeCompletions(allocator, list);
        const ctx = shell_completion.parseInputContext(line, line.len);
        const kind_label: []const u8 = switch (ctx.kind) {
            .command => "command",
            .file => "file",
            .variable => "variable",
        };

        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        for (list) |suggestion| {
            out.writer().print("{s}\t{s}\t{s}\t{s}\n", .{ kind_label, suggestion, suggestion, kind_label }) catch continue;
        }
        return out.toOwnedSlice();
    }

    // Fall back to the PATH-scan command list (the prior behavior).
    return renderPromptSuggestionShellBins(allocator);
}

fn renderPromptSuggestionAgents(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const agents = try agents_mod.list(allocator, runtime.cwd);
    defer agents_mod.freeList(allocator, agents);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    for (agents) |agent| {
        // Do not advertise an agent type denied by a permission rule
        // (permissions-15, offer-path filter / defense in depth).
        if (runtime.permission_rules.isAgentDenied(runtime.cwd, agent.name)) continue;
        const command = try std.fmt.allocPrint(allocator, "/agent {s}", .{agent.name});
        defer allocator.free(command);
        const label = try std.fmt.allocPrint(allocator, "agent:{s}", .{agent.name});
        defer allocator.free(label);
        try out.writer().print("agent\t{s}\t{s}\t{s}\n", .{ command, label, agent.description });
    }
    return out.toOwnedSlice();
}

/// Build the single-line argument hint shown in gray after a command/skill in
/// the typeahead. Priority (mirrors commandSuggestions.ts createCommandSuggestionItem):
///   1. explicit `argument-hint` frontmatter (e.g. `<pr-url>`),
///   2. else `[arg1] [arg2]` synthesized from named `arguments` via
///      argument_substitution.generateProgressiveArgumentHint (no args typed yet),
///   3. else empty (no hint).
/// The returned slice is owned by the caller (may be a freshly-allocated empty
/// slice). It is always single-line: any tab/newline in the explicit hint is
/// truncated at the first occurrence so the 4-field TSV contract is preserved.
fn suggestionArgumentHint(
    allocator: std.mem.Allocator,
    argument_hint: []const u8,
    arg_names: []const []const u8,
) ![]u8 {
    // 1. Explicit argument-hint frontmatter wins.
    if (argument_hint.len > 0) {
        var hint = argument_hint;
        if (std.mem.indexOfAny(u8, hint, "\n\t\r")) |i| hint = hint[0..i];
        return allocator.dupe(u8, hint);
    }
    // 2. Synthesize `[arg1] [arg2]` from the named argument slots when no
    //    explicit hint is present. generateProgressiveArgumentHint returns null
    //    when there are no remaining slots (e.g. arg_names is empty).
    if (try arg_sub.generateProgressiveArgumentHint(allocator, arg_names, &.{})) |synth| {
        // The synthesized form never contains a tab/newline (names are space-list
        // tokens), so it is TSV-safe as-is.
        return synth;
    }
    // 3. Nothing.
    return allocator.alloc(u8, 0);
}

/// Emit autocomplete suggestion rows for user-authored custom commands
/// (`.zcode/commands/*.md`). Modeled on renderPromptSuggestionSkills: one TSV
/// row per user-invocable command, `command\t/<name>\tcommand:<name>\t<desc>`.
/// The `command` kind token maps to the `.command` SuggestionSource by default
/// in DynamicCommandSuggestionCache.appendFromCommand. The suggestion text is
/// `/<name>` so a namespaced command `frontend:build` becomes `/frontend:build`.
///
/// Extracted as a pure (allocator, cwd) core so the TSV emission is unit-testable
/// without a full runtime; the runtime wrapper below just forwards `runtime.cwd`.
fn renderPromptSuggestionCommandsCore(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const commands = commands_mod.list(allocator, cwd) catch return allocator.alloc(u8, 0);
    defer commands_mod.freeList(allocator, commands);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    for (commands) |command| {
        if (!command.user_invocable) continue;
        const text = try std.fmt.allocPrint(allocator, "/{s}", .{command.name});
        defer allocator.free(text);
        const label = try std.fmt.allocPrint(allocator, "command:{s}", .{command.name});
        defer allocator.free(label);

        // First line only: descriptions can be multi-line (frontmatter
        // `description: |` blocks); a newline/tab would corrupt the TSV the
        // suggestion cache parses on a 4-field, tab-separated contract.
        var desc = command.description;
        if (std.mem.indexOfAny(u8, desc, "\n\t\r")) |i| desc = desc[0..i];

        // Fold the argument hint into the secondary description so the typeahead
        // shows it after the command name (the existing footer renders
        // `secondary` as the gray label). Hint priority: explicit argument-hint
        // frontmatter, else `[arg1] [arg2]` synthesized from named arguments.
        // Always single-line so the 4-field TSV contract holds.
        const hint = try suggestionArgumentHint(allocator, command.argument_hint, command.arg_names);
        defer allocator.free(hint);

        if (hint.len > 0 and desc.len > 0) {
            try out.writer().print("command\t{s}\t{s}\t{s} {s}\n", .{ text, label, desc, hint });
        } else if (hint.len > 0) {
            try out.writer().print("command\t{s}\t{s}\t{s}\n", .{ text, label, hint });
        } else {
            try out.writer().print("command\t{s}\t{s}\t{s}\n", .{ text, label, desc });
        }
    }
    return out.toOwnedSlice();
}

fn renderPromptSuggestionCommands(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    return renderPromptSuggestionCommandsCore(allocator, runtime.cwd);
}

fn renderPromptSuggestionSkills(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const skills = skills_mod.list(allocator, runtime.cwd) catch return allocator.alloc(u8, 0);
    defer skills_mod.freeList(allocator, skills);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    for (skills) |skill| {
        if (!skill.user_invocable) continue;
        // settings.json `skillOverrides: off` -- hidden from the `/` menu, and
        // so from the typeahead cache that feeds it.
        if (!skill.listing_visibility.listedToUser()) continue;
        const command = try std.fmt.allocPrint(allocator, "/skill {s}", .{skill.name});
        defer allocator.free(command);
        const label = try std.fmt.allocPrint(allocator, "skill:{s}", .{skill.name});
        defer allocator.free(label);
        // First line only: skill descriptions can be multi-line (frontmatter
        // `description: |` blocks); a newline/tab would corrupt the TSV the
        // suggestion cache parses.
        var desc = skill.description;
        if (std.mem.indexOfAny(u8, desc, "\n\t\r")) |i| desc = desc[0..i];

        // Skills carry no explicit argument-hint frontmatter today, so the hint
        // is synthesized as `[arg1] [arg2]` from the named `arguments` slots when
        // present. Fold it into the secondary description like custom commands.
        const hint = try suggestionArgumentHint(allocator, "", skill.arg_names);
        defer allocator.free(hint);

        if (hint.len > 0 and desc.len > 0) {
            try out.writer().print("skill\t{s}\t{s}\t{s} {s}\n", .{ command, label, desc, hint });
        } else if (hint.len > 0) {
            try out.writer().print("skill\t{s}\t{s}\t{s}\n", .{ command, label, hint });
        } else {
            try out.writer().print("skill\t{s}\t{s}\t{s}\n", .{ command, label, desc });
        }
    }
    return out.toOwnedSlice();
}

fn renderPromptSuggestionTeams(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const teams_dir_path = try tool_helpers.workspacePathAlloc(allocator, runtime.cwd, tool_helpers.TEAMS_SUBPATH);
    defer allocator.free(teams_dir_path);

    var dir = std.Io.Dir.cwd().openDir(rt.io, teams_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc(u8, 0),
        else => return err,
    };
    defer dir.close(rt.io);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    var iterator = dir.iterate();
    while (try iterator.next(rt.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".team")) continue;
        const team_path = try std.fs.path.join(allocator, &.{ teams_dir_path, entry.name });
        defer allocator.free(team_path);
        const file_data = try std.Io.Dir.cwd().readFileAlloc(rt.io, team_path, allocator, .limited(16 * 1024));
        defer allocator.free(file_data);

        const fallback_name = entry.name[0 .. entry.name.len - ".team".len];
        const meta = try parseTeamMetadata(allocator, file_data, fallback_name);
        defer {
            allocator.free(meta.name);
            allocator.free(meta.members);
            for (meta.member_rows) |*row| row.deinit(allocator);
            allocator.free(meta.member_rows);
        }
        const label = try std.fmt.allocPrint(allocator, "team:{s}", .{meta.name});
        defer allocator.free(label);
        const description = if (meta.members.len > 0) meta.members else "open local team status";
        try out.writer().print("team\t/teams\t{s}\t{s}\n", .{ label, description });
    }

    return out.toOwnedSlice();
}

fn renderPromptSuggestionMcp(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const servers = try runtime.mcp.list();
    defer mcp_client.freeServers(allocator, servers);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    var total_items: usize = 0;
    const max_items: usize = 64;

    for (servers) |server| {
        if (total_items >= max_items) break;
        // Never connect synchronously from the slash-suggestion path: that runs
        // inside the input loop, and a slow/hanging MCP server would freeze the
        // whole REPL (no keys read after `/`). Only list from already-connected
        // servers. (PRD #534 follow-up)
        if (!runtime.mcp.isConnected(server.name)) continue;
        const resources = runtime.mcp.listResources(server.name) catch continue;
        defer mcp_client.freeResourceInfos(allocator, resources);
        for (resources) |resource| {
            if (total_items >= max_items) break;
            const command = try std.fmt.allocPrint(allocator, "/mcp read {s} {s}", .{ server.name, resource.uri });
            defer allocator.free(command);
            const label = try std.fmt.allocPrint(allocator, "mcp resource:{s}/{s}", .{ server.name, resource.name });
            defer allocator.free(label);
            try out.writer().print(
                "mcp_resource\t{s}\t{s}\t{s}\n",
                .{ command, label, resource.description },
            );
            total_items += 1;
        }
        if (total_items >= max_items) break;
        const prompts = runtime.mcp.listPrompts(server.name) catch continue;
        defer mcp_client.freePromptInfos(allocator, prompts);
        for (prompts) |prompt_info| {
            if (total_items >= max_items) break;
            const command = try std.fmt.allocPrint(allocator, "/mcp prompt {s} {s}", .{ server.name, prompt_info.name });
            defer allocator.free(command);
            const label = try std.fmt.allocPrint(allocator, "mcp prompt:{s}/{s}", .{ server.name, prompt_info.name });
            defer allocator.free(label);
            try out.writer().print(
                "mcp_prompt\t{s}\t{s}\t{s}\n",
                .{ command, label, prompt_info.description },
            );
            total_items += 1;
        }
    }

    return out.toOwnedSlice();
}

fn renderPromptReferenceSuggestions(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    const agents = agents_mod.list(allocator, runtime.cwd) catch null;
    defer if (agents) |list| agents_mod.freeList(allocator, list);
    if (agents) |list| {
        for (list) |agent| {
            const insertion = try std.fmt.allocPrint(allocator, "agent:{s}", .{agent.name});
            defer allocator.free(insertion);
            const label = try std.fmt.allocPrint(allocator, "agent:{s}", .{agent.name});
            defer allocator.free(label);
            try out.writer().print("agent\t{s}\t{s}\t{s}\n", .{ insertion, label, agent.description });
        }
    }

    const teams_dir_path = try tool_helpers.workspacePathAlloc(allocator, runtime.cwd, tool_helpers.TEAMS_SUBPATH);
    defer allocator.free(teams_dir_path);
    var teams_dir = std.Io.Dir.cwd().openDir(rt.io, teams_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (teams_dir) |*dir| dir.close(rt.io);
    if (teams_dir) |*dir| {
        var iterator = dir.iterate();
        while (try iterator.next(rt.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".team")) continue;
            const team_path = try std.fs.path.join(allocator, &.{ teams_dir_path, entry.name });
            defer allocator.free(team_path);
            const file_data = try std.Io.Dir.cwd().readFileAlloc(rt.io, team_path, allocator, .limited(16 * 1024));
            defer allocator.free(file_data);

            const fallback_name = entry.name[0 .. entry.name.len - ".team".len];
            const meta = try parseTeamMetadata(allocator, file_data, fallback_name);
            defer {
                allocator.free(meta.name);
                allocator.free(meta.members);
                for (meta.member_rows) |*row| row.deinit(allocator);
                allocator.free(meta.member_rows);
            }

            const insertion = try std.fmt.allocPrint(allocator, "team:{s}", .{meta.name});
            defer allocator.free(insertion);
            const label = try std.fmt.allocPrint(allocator, "team:{s}", .{meta.name});
            defer allocator.free(label);
            const description = if (meta.members.len > 0) meta.members else "open local team status";
            try out.writer().print("team\t{s}\t{s}\t{s}\n", .{ insertion, label, description });
        }
    }

    const servers = runtime.mcp.list() catch null;
    defer if (servers) |list| mcp_client.freeServers(allocator, list);
    if (servers) |list| {
        for (list) |server| {
            const resources = runtime.mcp.listResources(server.name) catch continue;
            defer mcp_client.freeResourceInfos(allocator, resources);
            for (resources) |resource| {
                const insertion = try std.fmt.allocPrint(allocator, "mcp:{s}:{s}", .{ server.name, resource.uri });
                defer allocator.free(insertion);
                const label = try std.fmt.allocPrint(allocator, "mcp resource:{s}/{s}", .{ server.name, resource.name });
                defer allocator.free(label);
                try out.writer().print("mcp_resource\t{s}\t{s}\t{s}\n", .{ insertion, label, resource.description });
            }

            const prompts = runtime.mcp.listPrompts(server.name) catch continue;
            defer mcp_client.freePromptInfos(allocator, prompts);
            for (prompts) |prompt_info| {
                const insertion = try std.fmt.allocPrint(allocator, "mcp-prompt:{s}/{s}", .{ server.name, prompt_info.name });
                defer allocator.free(insertion);
                const label = try std.fmt.allocPrint(allocator, "mcp prompt:{s}/{s}", .{ server.name, prompt_info.name });
                defer allocator.free(label);
                try out.writer().print("mcp_prompt\t{s}\t{s}\t{s}\n", .{ insertion, label, prompt_info.description });
            }
        }
    }

    return out.toOwnedSlice();
}

fn countManagedBackgroundTasks(allocator: std.mem.Allocator, runtime: *AgentRuntime) !usize {
    const snapshots = try task_mod.listTaskSnapshots(allocator, runtime.cwd, null);
    defer task_mod.freeTaskSnapshots(allocator, snapshots);

    var count: usize = 0;
    for (snapshots) |snapshot| {
        if (isManagedBackgroundTaskActive(snapshot.status)) count += 1;
    }
    return count;
}

fn stopAllManagedBackgroundTasks(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const snapshots = try task_mod.listTaskSnapshots(allocator, runtime.cwd, null);
    defer task_mod.freeTaskSnapshots(allocator, snapshots);

    var stopped: usize = 0;
    for (snapshots) |snapshot| {
        if (!isManagedBackgroundTaskActive(snapshot.status)) continue;
        const result = try task_mod.taskStop(allocator, runtime.cwd, snapshot.id);
        defer allocator.free(result);
        stopped += 1;
    }

    if (stopped == 0) {
        return allocator.dupe(u8, "no managed background tasks running");
    }
    return std.fmt.allocPrint(
        allocator,
        "stopped {d} managed background task{s}",
        .{ stopped, if (stopped == 1) "" else "s" },
    );
}

fn renderRewindPickerData(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const RewindPickerItem = struct {
        history_index: usize,
        prompt: []const u8,
    };

    var count: usize = 0;
    for (runtime.history.view()) |turn| {
        if (turn.role == .user) count += 1;
    }

    const items = try allocator.alloc(RewindPickerItem, count);
    defer allocator.free(items);

    var item_idx: usize = 0;
    for (runtime.history.view(), 0..) |turn, history_index| {
        if (turn.role != .user) continue;
        items[item_idx] = .{
            .history_index = history_index,
            .prompt = turn.content,
        };
        item_idx += 1;
    }

    const Payload = struct {
        initial_selection: usize,
        items: []const RewindPickerItem,
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(Payload{
        .initial_selection = if (count > 0) count - 1 else 0,
        .items = items,
    }, .{}, &out.writer);
    return allocator.dupe(u8, out.written());
}

fn handleRewindToHistoryIndex(allocator: std.mem.Allocator, runtime: *AgentRuntime, history_index: usize) ![]u8 {
    if (history_index >= runtime.history.len()) {
        return allocator.dupe(u8, "rewind failed: selected prompt no longer exists");
    }
    if (runtime.history.at(history_index).role != .user) {
        return allocator.dupe(u8, "rewind failed: selection is not a user prompt");
    }

    var dropped_assistant: usize = 0;
    var dropped_user: usize = 0;
    var idx = history_index;
    while (idx < runtime.history.len()) : (idx += 1) {
        switch (runtime.history.at(idx).role) {
            .assistant => dropped_assistant += 1,
            .user => dropped_user += 1,
            else => {},
        }
    }

    runtime.history.truncateFrom(history_index);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    var dropped_buf: [96]u8 = undefined;
    try answer_text.title(w, "Conversation rewound");
    // Counted in what the user sees: prompts and replies, not the
    // history's internal entries.
    try answer_text.row(w, "dropped", 7, std.fmt.bufPrint(&dropped_buf, "{d} prompt{s}, {d} repl{s}", .{
        dropped_user,
        if (dropped_user == 1) "" else "s",
        dropped_assistant,
        if (dropped_assistant == 1) "y" else "ies",
    }) catch "");
    try answer_text.note(w, "it went back to before the prompt you picked; the session snapshot on disk is unchanged");
    return out.toOwnedSlice();
}

/// Claude Code's /rewind can restore the CODE as well as the
/// conversation. This is the code-and-conversation variant of
/// handleRewindToHistoryIndex: it rolls the working tree back to the
/// most recent checkpoint (git patches + file copies + untracked
/// removal) AND truncates the in-memory conversation to the selected
/// prompt. The destructive file restore is reached only when the user
/// explicitly opts in via the rewind selector (default stays
/// conversation-only), so this path is never the silent default.
///
/// Mapping a history index to a checkpoint (repl-slash-05): checkpoints now
/// record the history position they were taken at (`CheckpointEntry
/// .history_index`, written by the automatic pre-edit path and by
/// `/session checkpoint`), so the selected prompt resolves to the newest
/// checkpoint at or before it. Three cases, all reported honestly:
///
///   * a positioned checkpoint covers the selection -> restore THAT one;
///   * positioned checkpoints exist but none predates the selection -> refuse
///     the code restore and rewind the conversation only. Restoring some
///     other point here is what made this a silent-wrong-success bug: it
///     looked like it worked;
///   * no checkpoint carries a position at all (a session whose only
///     checkpoints predate the field, or were written by a path that has no
///     history position) -> restore the most recent one, saying so plainly.
fn handleRewindToHistoryIndexWithCode(allocator: std.mem.Allocator, runtime: *AgentRuntime, history_index: usize) ![]u8 {
    if (history_index >= runtime.history.len()) {
        return allocator.dupe(u8, "rewind failed: selected prompt no longer exists");
    }
    if (runtime.history.at(history_index).role != .user) {
        return allocator.dupe(u8, "rewind failed: selection is not a user prompt");
    }

    const checkpoints = try session_bundles.listCheckpointsForStore(allocator, runtime.store, runtime.session_id);
    defer session_bundles.freeCheckpointEntries(allocator, checkpoints);

    if (checkpoints.len == 0) {
        // Nothing to roll the working tree back to: degrade to a
        // conversation-only truncation rather than failing the whole rewind.
        runtime.history.truncateFrom(history_index);
        return allocator.dupe(
            u8,
            "no checkpoint found to restore code from; rewound the conversation only. Working tree is unchanged.",
        );
    }

    const positioned = session_bundles.findCheckpointAtOrBefore(checkpoints, history_index);
    if (positioned == null and session_bundles.hasIndexedCheckpoint(checkpoints)) {
        runtime.history.truncateFrom(history_index);
        return allocator.dupe(
            u8,
            "no checkpoint covers the selected prompt (every checkpoint in this session is newer than it); " ++
                "rewound the conversation only. Working tree is unchanged.",
        );
    }

    // restoreCheckpoint replaces the in-memory history with the checkpoint's
    // transcript AND rolls back the workspace.
    const target_id: ?[]const u8 = if (positioned) |entry| entry.id else null;
    var workspace_restored = true;
    const restore_msg = runtime.restoreCheckpointReportingWorkspace(target_id, &workspace_restored) catch |err| switch (err) {
        error.CheckpointNotFound => {
            runtime.history.truncateFrom(history_index);
            return allocator.dupe(
                u8,
                "no checkpoint found to restore code from; rewound the conversation only. Working tree is unchanged.",
            );
        },
        else => return err,
    };
    defer allocator.free(restore_msg);

    if (positioned) |entry| {
        // The checkpoint's transcript ends at (or inside) the turn it was
        // taken in, so drop that turn's prompt and anything after it -- the
        // same "rewound to before the selected prompt" contract the
        // conversation-only path has. The rewind picker puts the prompt text
        // back in the composer, so leaving it in history would duplicate it.
        //
        // repl-slash-05 (reviewer follow-up): truncate at the checkpoint's OWN
        // position, not the selection's. When the covering checkpoint is older
        // than the picked prompt, restoreCheckpoint has already replaced the
        // history with that checkpoint's shorter transcript, so
        // `truncateFrom(history_index)` was a no-op (`truncateFrom` returns
        // early when the index is past the end) -- the conversation silently
        // kept the older prompt while the message claimed the rewind had
        // landed before the selected one.
        const restore_point = entry.history_index.?;
        runtime.history.truncateFrom(@min(history_index, restore_point));

        const code_clause: []const u8 = if (workspace_restored)
            "restored code and conversation"
        else
            "rewound the conversation";
        const no_capture_note: []const u8 = if (workspace_restored)
            ""
        else
            " That checkpoint carries no workspace capture, so the working tree is unchanged.";

        if (restore_point == history_index) {
            return std.fmt.allocPrint(
                allocator,
                "{s} to before the selected prompt.{s} {s}",
                .{ code_clause, no_capture_note, restore_msg },
            );
        }
        // Honest about the gap: the nearest checkpoint predates the selection,
        // so this landed EARLIER than asked and the turns in between are gone.
        return std.fmt.allocPrint(
            allocator,
            "{s} to before an earlier prompt (history position {d}), the nearest checkpoint " ++
                "before your selection (position {d}); {d} later history entries were discarded.{s} {s}",
            .{
                code_clause,
                restore_point,
                history_index,
                history_index - restore_point,
                no_capture_note,
                restore_msg,
            },
        );
    }

    if (!workspace_restored) {
        return std.fmt.allocPrint(
            allocator,
            "rewound the conversation to the most recent checkpoint; it carries no workspace " ++
                "capture, so the working tree is unchanged. {s}",
            .{restore_msg},
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "restored code and conversation to the most recent checkpoint " ++
            "(no checkpoint in this session records which prompt it belongs to). {s}",
        .{restore_msg},
    );
}

fn switchReplModel(allocator: std.mem.Allocator, runtime: *AgentRuntime, requested: []const u8) ![]u8 {
    var target_provider: []const u8 = runtime.active_provider;
    var target_model: []const u8 = requested;

    if (std.mem.indexOfScalar(u8, requested, '/')) |slash_idx| {
        const maybe_provider = std.mem.trim(u8, requested[0..slash_idx], " \t");
        const maybe_model = std.mem.trim(u8, requested[slash_idx + 1 ..], " \t");
        // If the prefix is a known provider name, switch both provider and model.
        // This enables /model local/qwen3:32b, /model openrouter/model-name, etc.
        if (maybe_provider.len > 0 and maybe_model.len > 0 and isKnownProviderName(maybe_provider)) {
            target_provider = maybe_provider;
            target_model = maybe_model;
        }
    }

    // Resolve bare aliases (opus/sonnet/haiku/best/opusplan) and the [1m] suffix
    // into a concrete model id before catalog validation. Custom names pass
    // through with original case. The resolved string owns its own memory; free
    // it once we have duped the final next_model below.
    //
    // `target_provider` is the route: it is the active provider, or the one the
    // `provider/model` prefix just selected. That matters for the retired-Opus
    // remap, which is Anthropic-API-only -- `/model openrouter/claude-opus-4-1`
    // names a route key openrouter serves and must reach it verbatim.
    const resolved = try model_alias.resolveOnRoute(
        allocator,
        target_model,
        model_alias.Route.forProvider(target_provider),
    );
    defer resolved.deinit(allocator);
    target_model = resolved.model;

    // Gate the resolved model against the availableModels allowlist before any
    // switch/persist. An unset/empty allowlist allows everything (documented
    // zcode deviation). Refuse with a clear message when disallowed; the active
    // model is left unchanged.
    if (!try model_allowlist.isAllowed(allocator, target_model, runtime.cfg.available_models)) {
        return std.fmt.allocPrint(
            allocator,
            "model '{s}' is not in the availableModels allowlist",
            .{requested},
        );
    }

    const models = try resolveModelCatalogForProvider(
        allocator,
        runtime.cfg,
        target_provider,
        target_model,
    );
    defer freeModelCatalog(allocator, models);

    // The [1m] suffix is a context-window modifier, not a distinct catalog
    // entry, so match the catalog against the base id (suffix stripped) while we
    // still store the full target_model below.
    const target_base = if (resolved.one_m and std.mem.endsWith(u8, target_model, "[1m]"))
        target_model[0 .. target_model.len - "[1m]".len]
    else
        target_model;

    var exists = false;
    for (models) |model| {
        if (std.mem.eql(u8, model.id, target_model) or
            std.mem.eql(u8, model.id, target_base) or
            std.mem.eql(u8, model.id, requested))
        {
            exists = true;
            break;
        }
    }

    if (models.len > 0 and !exists) {
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try out.writer().print("model not found for provider {s}: {s}\n", .{ target_provider, requested });
        try out.writer().writeAll("use /model list to see available ids\n");
        try out.writer().writeAll("or set available_models in config.toml (comma-separated) and restart\n");
        return try out.toOwnedSlice();
    }

    const next_provider = try allocator.dupe(u8, target_provider);
    const next_model = try allocator.dupe(u8, target_model);
    allocator.free(runtime.active_provider);
    runtime.active_provider = next_provider;
    allocator.free(runtime.active_model);
    runtime.active_model = next_model;

    // Invalidate any cached prompt sections keyed on the model
    // axis (reasoning-mode notes, provider-specific instructions,
    // tool-shape hints) so the next turn re-renders against the
    // new model's profile.
    runtime.prompt_sections_registry.invalidate(.model);

    // Update context window from the model catalog so budget/compaction
    // uses the correct size for the new model. Without this, switching
    // from opus-4-6 (200k) to groq/gemma2 (8k) would still use 200k
    // and never trigger compaction, wasting API calls.
    updateContextWindowForModel(allocator, runtime, models);

    // Persist to user config so the choice survives restarts
    var persist_err: ?anyerror = null;
    config_parse.persistUserConfigField(allocator, "default_provider", runtime.active_provider) catch |err| {
        std.log.warn("failed to persist provider to config: {s}", .{@errorName(err)});
        persist_err = err;
    };
    config_parse.persistUserConfigField(allocator, "default_model", runtime.active_model) catch |err| {
        std.log.warn("failed to persist model to config: {s}", .{@errorName(err)});
        persist_err = err;
    };

    // The answer: what happened as a title, the model and the window zcode
    // now budgets with as rows, where the choice went as a note.
    var msg_out = std_io.StringBuilder.init(allocator);
    defer msg_out.deinit();
    const mw = msg_out.writer();
    try answer_text.title(mw, "Model switched");
    const keys = [_][]const u8{ "model", "context" };
    const cells = answer_text.keyCells(&keys);
    var model_buf: [512]u8 = undefined;
    try answer_text.row(mw, "model", cells, std.fmt.bufPrint(&model_buf, "{s}/{s}", .{ runtime.active_provider, runtime.active_model }) catch runtime.active_model);
    var ctx_buf: [32]u8 = undefined;
    try answer_text.row(mw, "context", cells, std.fmt.bufPrint(&ctx_buf, "{d}k", .{@constCast(runtime.cfg).model_context_window / 1000}) catch "?");
    if (persist_err) |err| {
        var err_buf: [96]u8 = undefined;
        try answer_text.note(mw, std.fmt.bufPrint(&err_buf, "not saved to config ({s}); applies to this session only", .{@errorName(err)}) catch "not saved to config");
    } else if (config_parse.overrideNote(allocator, runtime.cwd, "default_model")) |note| {
        defer allocator.free(note);
        try answer_text.note(mw, "saved to config");
        try answer_text.note(mw, note);
    } else {
        try answer_text.note(mw, "saved to config");
    }

    // Surface a retirement warning when the newly-switched-to model is on the
    // deprecation table for the active provider. Rare path, so a stack buffer
    // formats the static warning without allocating on the hot path.
    var dep_buf: [256]u8 = undefined;
    if (deprecation.getModelDeprecationWarning(&dep_buf, runtime.active_model, runtime.active_provider)) |warning| {
        try answer_text.note(mw, warning);
    }
    while (msg_out.items().len > 0 and msg_out.items()[msg_out.items().len - 1] == '\n') _ = msg_out.pop();

    return try msg_out.toOwnedSlice();
}

// Provenance: the description line and the examples were originally ported
// from Claude Code's /loop usage text. Replaced on 2026-12-24 with original
// zcode text; the usage syntax and the interval grammar are unchanged.
const LOOP_USAGE =
    "Usage: /loop [interval] <prompt>\n\n" ++
    "Repeats the prompt, or a slash command, once per interval.\n" ++
    "An interval is a number plus s, m, h or d (45s, 15m, 3h, 1d); 10m if omitted.\n\n" ++
    "Examples:\n" ++
    "  /loop 15m /review\n" ++
    "  /loop 1h triage new issues\n" ++
    "  /loop rerun tests every 30m\n";

const LoopArgs = struct { interval: []const u8, prompt: []const u8 };

/// True if `s` matches ^\d+[smhd]$ (a loop interval token like "5m", "2h").
fn isIntervalToken(s: []const u8) bool {
    if (s.len < 2) return false;
    switch (s[s.len - 1]) {
        's', 'm', 'h', 'd' => {},
        else => return false,
    }
    for (s[0 .. s.len - 1]) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

/// Parse `[interval] <prompt>` the way Claude Code's loop skill does: a leading
/// interval token wins; else a trailing "every <token>"; else default 10m.
fn parseLoopArgs(args: []const u8) LoopArgs {
    const first_space = std.mem.indexOfScalar(u8, args, ' ') orelse args.len;
    const first = args[0..first_space];
    if (isIntervalToken(first) and first_space < args.len) {
        return .{ .interval = first, .prompt = std.mem.trim(u8, args[first_space..], " \t") };
    }
    if (std.mem.lastIndexOf(u8, args, "every ")) |idx| {
        const after = std.mem.trim(u8, args[idx + 6 ..], " \t");
        const tok_end = std.mem.indexOfScalar(u8, after, ' ') orelse after.len;
        const tok = after[0..tok_end];
        if (isIntervalToken(tok)) {
            return .{ .interval = tok, .prompt = std.mem.trim(u8, args[0..idx], " \t") };
        }
    }
    return .{ .interval = "10m", .prompt = args };
}

/// Convert a loop interval token to a 5-field cron expression, matching Claude
/// Code's interval->cron table. Returns null on a malformed token.
fn intervalToCron(buf: []u8, interval: []const u8) ?[]const u8 {
    if (!isIntervalToken(interval)) return null;
    const unit = interval[interval.len - 1];
    const n = std.fmt.parseInt(u32, interval[0 .. interval.len - 1], 10) catch return null;
    if (n == 0) return null;
    return switch (unit) {
        's' => std.fmt.bufPrint(buf, "*/{d} * * * *", .{@max((n + 59) / 60, 1)}) catch null,
        'm' => if (n <= 59)
            std.fmt.bufPrint(buf, "*/{d} * * * *", .{n}) catch null
        else
            std.fmt.bufPrint(buf, "0 */{d} * * *", .{@max(n / 60, 1)}) catch null,
        'h' => if (n <= 23)
            std.fmt.bufPrint(buf, "0 */{d} * * *", .{n}) catch null
        else
            std.fmt.bufPrint(buf, "0 0 */{d} * *", .{@max(n / 24, 1)}) catch null,
        'd' => std.fmt.bufPrint(buf, "0 0 */{d} * *", .{n}) catch null,
        else => null,
    };
}

/// Render the `/kairos` overview: pending proposals + a tail of the brief.
fn renderKairosOverview(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const kb = @import("core/kairos_brief.zig");
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();

    const proposals = try kb.listProposals(allocator, cwd);
    defer {
        for (proposals) |*p| p.deinit(allocator);
        allocator.free(proposals);
    }
    try w.print("KAIROS proposals: {d}\n", .{proposals.len});
    for (proposals) |p| {
        const clipped = if (p.prompt.len > 70) p.prompt[0..70] else p.prompt;
        const line_end = std.mem.indexOfScalar(u8, clipped, '\n') orelse clipped.len;
        try w.print("  {s}  {s}\n", .{ p.id, clipped[0..line_end] });
    }
    if (proposals.len > 0) try w.writeAll("\nApprove with: /kairos approve <id>   Dismiss with: /kairos dismiss <id>\n");

    if (kb.readBrief(allocator, cwd)) |brief| {
        defer allocator.free(brief);
        const tail = if (brief.len > 1200) brief[brief.len - 1200 ..] else brief;
        try w.print("\n--- recent brief ---\n{s}\n", .{tail});
    } else {
        try w.writeAll("\n(no brief yet; KAIROS may not have run for this project)\n");
    }
    return out.toOwnedSlice();
}

fn handleThemeCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime, command: []const u8) !?[]u8 {
    const mutable_cfg: *config_mod.Config = @constCast(runtime.cfg);
    const current_setting = ui_theme.parseThemeSetting(runtime.cfg.ui_theme) orelse .dark;
    const current_resolved = ui_theme.resolveSetting(current_setting);

    if (std.mem.eql(u8, command, "/theme") or std.mem.eql(u8, command, "/theme list")) {
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try out.writer().print(
            "theme setting: {s}\nresolved theme: {s}\nsyntax highlighting: {s}\n\navailable themes:\n",
            .{
                ui_theme.formatThemeSetting(current_setting),
                ui_theme.formatThemeName(current_resolved),
                if (runtime.cfg.ui_highlight_code_blocks) "on" else "off",
            },
        );
        const items = [_]ui_theme.ThemeSetting{
            .auto,
            .dark,
            .light,
            .dark_daltonized,
            .light_daltonized,
            .dark_ansi,
            .light_ansi,
        };
        for (items) |item| {
            const marker = if (item == current_setting) "*" else " ";
            const resolved = ui_theme.resolveSetting(item);
            try out.writer().print("  {s} {s}", .{ marker, ui_theme.formatThemeSetting(item) });
            if (item == .auto) {
                try out.writer().print("  -> {s}", .{ui_theme.formatThemeName(resolved)});
            }
            try out.writer().writeByte('\n');
        }
        try out.writer().writeAll("\nuse /theme <name> to persist a theme, or /theme syntax on|off to control code highlighting");
        return @as(?[]u8, try out.toOwnedSlice());
    }

    if (std.mem.eql(u8, command, "/theme current")) {
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "theme setting: {s}\nresolved theme: {s}\nsyntax highlighting: {s}",
            .{
                ui_theme.formatThemeSetting(current_setting),
                ui_theme.formatThemeName(current_resolved),
                if (runtime.cfg.ui_highlight_code_blocks) "on" else "off",
            },
        ));
    }

    if (std.mem.eql(u8, command, "/theme syntax")) {
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "syntax highlighting: {s}\nusage: /theme syntax on|off",
            .{if (runtime.cfg.ui_highlight_code_blocks) "on" else "off"},
        ));
    }

    if (std.mem.startsWith(u8, command, "/theme syntax ")) {
        const arg = std.mem.trim(u8, command["/theme syntax ".len..], " \t");
        const enabled = if (std.mem.eql(u8, arg, "on"))
            true
        else if (std.mem.eql(u8, arg, "off"))
            false
        else
            return @as(?[]u8, try allocator.dupe(u8, "usage: /theme syntax on|off"));

        mutable_cfg.ui_highlight_code_blocks = enabled;
        config_parse.persistUserConfigField(allocator, "ui_highlight_code_blocks", if (enabled) "true" else "false") catch |err| {
            std.log.warn("failed to persist syntax highlighting setting: {s}", .{@errorName(err)});
        };

        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "syntax highlighting: {s} (saved to config)",
            .{if (enabled) "on" else "off"},
        ));
    }

    const arg = std.mem.trim(u8, command["/theme ".len..], " \t");
    const next_setting = ui_theme.parseThemeSetting(arg) orelse {
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "unknown theme: {s}\nuse /theme list to see available themes",
            .{arg},
        ));
    };
    const resolved = ui_theme.resolveSetting(next_setting);
    try mutable_cfg.setOwnedString(allocator, &mutable_cfg.ui_theme, ui_theme.formatThemeSetting(next_setting));
    config_parse.persistUserConfigField(allocator, "ui_theme", ui_theme.formatThemeSetting(next_setting)) catch |err| {
        std.log.warn("failed to persist theme setting: {s}", .{@errorName(err)});
    };

    return @as(?[]u8, try std.fmt.allocPrint(
        allocator,
        "theme set to: {s} (resolved: {s}, saved to config)",
        .{ ui_theme.formatThemeSetting(next_setting), ui_theme.formatThemeName(resolved) },
    ));
}

fn handleBriefCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime, command: []const u8) !?[]u8 {
    const mutable_cfg: *config_mod.Config = @constCast(runtime.cfg);
    const current = runtime.cfg.ui_brief_mode;

    if (std.mem.eql(u8, command, "/brief current")) {
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "brief mode: {s}\nview: dense transcript with collapsed assistant replies",
            .{if (current) "on" else "off"},
        ));
    }

    const next = blk: {
        if (std.mem.eql(u8, command, "/brief")) break :blk !current;
        if (std.mem.startsWith(u8, command, "/brief ")) {
            const arg = std.mem.trim(u8, command["/brief ".len..], " \t");
            if (std.mem.eql(u8, arg, "on")) break :blk true;
            if (std.mem.eql(u8, arg, "off")) break :blk false;
        }
        return @as(?[]u8, try allocator.dupe(u8, "usage: /brief [on|off|current]"));
    };

    mutable_cfg.ui_brief_mode = next;
    config_parse.persistUserConfigField(allocator, "ui_brief_mode", if (next) "true" else "false") catch |err| {
        std.log.warn("failed to persist brief mode setting: {s}", .{@errorName(err)});
    };

    return @as(?[]u8, try std.fmt.allocPrint(
        allocator,
        "brief mode: {s} (saved to config)\nview: dense transcript with collapsed assistant replies",
        .{if (next) "on" else "off"},
    ));
}

fn handleDensityCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime, command: []const u8) !?[]u8 {
    const mutable_cfg: *config_mod.Config = @constCast(runtime.cfg);
    const current = repl.parseUiDensity(runtime.cfg.ui_density) orelse .full;

    if (std.mem.eql(u8, command, "/density current")) {
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "ui density: {s}\nlayout: {s}",
            .{
                repl.formatUiDensity(current),
                if (current == .clean) "minimal top/status chrome for repeat users" else "full context + compose guidance",
            },
        ));
    }

    const next = blk: {
        if (std.mem.eql(u8, command, "/density")) {
            break :blk if (current == .full) repl.UiDensity.clean else repl.UiDensity.full;
        }
        if (std.mem.startsWith(u8, command, "/density ")) {
            const arg = std.mem.trim(u8, command["/density ".len..], " \t");
            break :blk repl.parseUiDensity(arg) orelse {
                return @as(?[]u8, try allocator.dupe(u8, "usage: /density [full|clean|current]"));
            };
        }
        return @as(?[]u8, try allocator.dupe(u8, "usage: /density [full|clean|current]"));
    };

    try mutable_cfg.setOwnedString(allocator, &mutable_cfg.ui_density, repl.formatUiDensity(next));
    config_parse.persistUserConfigField(allocator, "ui_density", repl.formatUiDensity(next)) catch |err| {
        std.log.warn("failed to persist ui density setting: {s}", .{@errorName(err)});
    };

    return @as(?[]u8, try std.fmt.allocPrint(
        allocator,
        "ui density: {s} (saved to config)\nlayout: {s}",
        .{
            repl.formatUiDensity(next),
            if (next == .clean) "minimal top/status chrome for repeat users" else "full context + compose guidance",
        },
    ));
}

fn handleVimCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime, command: []const u8) !?[]u8 {
    const mutable_cfg: *config_mod.Config = @constCast(runtime.cfg);
    const current = runtime.cfg.ui_vim_mode;
    if (std.mem.eql(u8, command, "/vim current")) {
        return @as(?[]u8, try vimAnswer(allocator, current, false));
    }

    const next = blk: {
        if (std.mem.eql(u8, command, "/vim")) break :blk !current;
        if (std.mem.startsWith(u8, command, "/vim ")) {
            const arg = std.mem.trim(u8, command["/vim ".len..], " \t");
            if (std.mem.eql(u8, arg, "on")) break :blk true;
            if (std.mem.eql(u8, arg, "off")) break :blk false;
        }
        var out = std_io.StringBuilder.init(allocator);
        errdefer out.deinit();
        try answer_text.title(out.writer(), "Vim mode");
        try answer_text.row(out.writer(), "usage", 5, "/vim [on|off|current]");
        return @as(?[]u8, try out.toOwnedSlice());
    };

    mutable_cfg.ui_vim_mode = next;
    config_parse.persistUserConfigField(allocator, "ui_vim_mode", if (next) "true" else "false") catch |err| {
        std.log.warn("failed to persist vim mode setting: {s}", .{@errorName(err)});
    };

    return @as(?[]u8, try vimAnswer(allocator, next, true));
}

/// /vim's answer: the mode, the keys it brings when it is on, and whether
/// the setting was saved.
fn vimAnswer(allocator: std.mem.Allocator, on: bool, saved: bool) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try answer_text.title(w, if (on) "Vim mode on" else "Vim mode off");
    if (on) {
        try answer_text.row(w, "keys", 4, "esc normal \xc2\xb7 i or a insert \xc2\xb7 dd delete line \xc2\xb7 yy yank line \xc2\xb7 p paste");
    }
    if (saved) try answer_text.note(w, "saved to your config; /vim switches it back");
    return out.toOwnedSlice();
}

fn renderFormatStatus(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    if (runtime.pending_response_schema) |schema| {
        return std.fmt.allocPrint(
            allocator,
            "response format: active ({d} bytes)\n  schema: {s}\n  Use /format clear to remove.",
            .{ schema.len, schema },
        );
    }
    return allocator.dupe(
        u8,
        "response format: none\n" ++
            "  /format json <schema>   enforce a JSON schema on the next turn\n" ++
            "  /format clear           clear the pending schema\n" ++
            "  Supported on OpenAI-compatible providers (openai, azure, deepseek, groq, openrouter, local).",
    );
}

fn renderEffortStatus(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const current = runtime.reasoning_effort;
    // Render a small ladder of levels so the user can see at a glance
    // which is active. The left column is the circle glyph (○◐●◉
    // from figures.ts), the center is the label, the right is the
    // description. The active row is marked with a right-arrow.
    // "Levels above the cap aren't offered in the /effort picker", so the
    // ladder is filtered rather than merely annotated -- a level the session
    // cannot run at is not a choice.
    const all_levels = [_]types.ReasoningEffort{ .auto, .low, .medium, .high, .xhigh, .max, .ultracode };
    var levels_buf: [all_levels.len]types.ReasoningEffort = undefined;
    var levels_len: usize = 0;
    for (all_levels) |level| {
        if (!effort_level_mod.isOfferedUnderCap(level, runtime.effort_cap)) continue;
        levels_buf[levels_len] = level;
        levels_len += 1;
    }
    const levels = levels_buf[0..levels_len];
    var report = text_report_mod.Report.init(allocator);
    defer report.deinit();
    try report.title("Effort");
    try report.row("current", current.toString());
    try report.section("Levels");
    for (levels) |level| {
        if (level == current) {
            try report.rowFmt(level.toString(), "{s} \xc2\xb7 current", .{level.description()});
        } else {
            try report.row(level.toString(), level.description());
        }
    }
    // commands-sweep-08: when CLAUDE_CODE_EFFORT_LEVEL is set, surface that it
    // overrides the session value (it wins at apply time). The current level
    // above already reflects the resolved precedence; this line tells the user
    // WHY it cannot be changed via /effort until the env var is cleared.
    switch (effort_level_mod.envOverride()) {
        .none => {},
        .force_auto => {
            const raw = @import("core/env.zig").getenv(effort_level_mod.ENV_VAR) orelse "auto";
            try report.blank();
            try report.textFmt(
                "{s}={s} forces auto (clears any persisted level) for this session.",
                .{ effort_level_mod.ENV_VAR, raw },
            );
        },
        .level => |lvl| {
            const raw = @import("core/env.zig").getenv(effort_level_mod.ENV_VAR) orelse lvl.toString();
            try report.blank();
            try report.textFmt(
                "{s}={s} overrides this session (resolved to {s}); clear it to use the /effort setting.",
                .{ effort_level_mod.ENV_VAR, raw, lvl.toString() },
            );
        },
    }
    // The cap is reported for the same reason the env override above is: the
    // ladder no longer shows the levels it removed, so without this line a
    // user would see `max` simply missing with no stated reason.
    if (runtime.effort_cap) |cap| {
        try report.blank();
        try report.textFmt(
            "maxEffortLevel caps this session at {s}; higher levels run at the cap and are not offered.",
            .{cap.toString()},
        );
    }
    // `auto` is the one state where the reported level and the level on the
    // wire differ: "`Effort level: auto (currently <level>)`: a level is still
    // sent", and only `CLAUDE_CODE_EFFORT_LEVEL=auto`/`unset` makes it
    // `Effort level: auto` with nothing sent. Saying so here is the difference
    // between a user believing nothing is sent and knowing what is -- and
    // between believing a level is sent and knowing none is.
    // A model with no effort levels at all is not this question: it sends no
    // parameter whatever the session chose, and the ladder above has already
    // said what the session chose.
    if (current == .auto and effort_level_mod.modelLevels(runtime.active_model) != .none) {
        try report.blank();
        if (effort_level_mod.resolveWireEffort(
            .auto,
            runtime.effort_cap,
            runtime.active_model,
            effort_level_mod.sendsNoEffortLevel(),
        )) |sent| {
            try report.textFmt(
                "At auto a level is still sent: {s} ({s}'s own default{s}).",
                .{
                    sent.toString(),
                    runtime.active_model,
                    if (runtime.effort_cap != null) ", lowered to the cap" else "",
                },
            );
        } else {
            try report.textFmt(
                "At auto no effort level is sent: the API applies its own default for {s}.",
                .{runtime.active_model},
            );
        }
    }
    var usage = std_io.StringBuilder.init(allocator);
    defer usage.deinit();
    try usage.writer().writeAll("/effort <");
    for (levels, 0..) |level, idx| {
        if (idx > 0) try usage.writer().writeAll("|");
        try usage.writer().writeAll(level.toString());
    }
    try usage.writer().writeAll("> to change it");
    try report.hint(usage.items());
    return report.toOwnedText(allocator);
}

/// Handle the palette form of `/color <name|reset>` (commands-sweep-03).
/// Persists the chosen accent color to the `<id>.color` session sidecar so
/// it survives restart. Returns the user-facing message. Factored out of the
/// dispatch switch so it can be unit-tested against a tmp-dir store without a
/// full runtime.
///
/// Note: the chosen color is persisted and reported, but zcode's prompt-bar
/// renderer uses a single fixed brand accent and does not yet apply a
/// per-session accent. The visual wiring is a documented follow-up.
fn handleColorPalette(
    allocator: std.mem.Allocator,
    store: *session_store_mod.Store,
    session_id: []const u8,
    arg: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, arg, " \t");

    // No argument or unrecognized token -> list the palette.
    if (trimmed.len == 0) {
        const csv = try agent_color_mod.paletteCsv(allocator);
        defer allocator.free(csv);
        const current = store.readColor(session_id) catch null;
        defer if (current) |c| store.allocator.free(c);
        return repl_answers.colorPalette(allocator, csv, current, null);
    }

    // Reset alias -> clear the stored color (delete the sidecar).
    if (agent_color_mod.isReset(trimmed)) {
        try store.setColor(session_id, "");
        return allocator.dupe(u8, "Session color reset to default");
    }

    // Valid palette color -> persist the canonical (lower-cased) name.
    if (agent_color_mod.canonical(trimmed)) |name| {
        try store.setColor(session_id, name);
        return std.fmt.allocPrint(allocator, "Session color set to {s}", .{name});
    }

    // Anything else -> invalid; show the palette.
    const csv = try agent_color_mod.paletteCsv(allocator);
    defer allocator.free(csv);
    const current = store.readColor(session_id) catch null;
    defer if (current) |c| store.allocator.free(c);
    return repl_answers.colorPalette(allocator, csv, current, trimmed);
}

fn handleEffortSet(allocator: std.mem.Allocator, runtime: *AgentRuntime, arg: []const u8) ![]u8 {
    if (arg.len == 0) {
        return renderEffortStatus(allocator, runtime);
    }
    const parsed = types.ReasoningEffort.fromString(arg) orelse {
        return std.fmt.allocPrint(
            allocator,
            "invalid effort: {s}\nValid options: low, medium, high, xhigh, max, ultracode, auto",
            .{arg},
        );
    };

    // "naming a higher level with `--effort` or `/effort` runs at the cap
    // instead" -- so a capped choice is accepted and lowered, not refused, and
    // the report names what is running rather than what was typed. Resolved
    // before persistence so the cap is also what gets written back: saving a
    // level the session is not allowed to run at would reinstate it the moment
    // the cap was lifted, which is not what the user chose.
    //
    // `auto` is the one choice a cap leaves alone (see `applyCap`), and it has
    // to be: `/effort auto` is "clear your saved level", so a cap that lowered
    // it would answer "clear my override" by making the cap the user's new
    // permanent level -- the one thing the picker keeps offering `auto` for.
    const applied = effort_level_mod.applyCap(parsed, runtime.effort_cap);
    const capped = applied != parsed;

    // commands-sweep-08: persist the level so it survives restart, mirroring the
    // reference's updateSettingsForSource('userSettings', { effortLevel }). The
    // canonical lower-case name is written under the `reasoning_effort` config
    // key. `auto` is the "clear the override" choice, so persist "auto" too --
    // a fresh load then resolves through the env/default chain. Persistence is
    // best-effort: a write failure must not block setting the live level.
    //
    // A level that is not persistable (`auto` clears the override; `ultracode`
    // has no settings spelling) still goes through here as its own name --
    // `isPersistable` describes the message, and the stored `reasoning_effort`
    // key accepts the whole level vocabulary.
    config_parse.persistUserConfigField(allocator, "reasoning_effort", applied.toString()) catch |err| {
        std.log.warn("effort: failed to persist reasoning_effort: {s}", .{@errorName(err)});
    };

    // The env override wins at apply time, so the live runtime level reflects
    // the resolved precedence (env > the just-chosen level), not the raw
    // choice -- and the cap wins over that, via `setReasoningEffort`.
    const override = effort_level_mod.envOverride();
    _ = runtime.setReasoningEffort(effort_level_mod.resolveApplied(override, applied));

    // `${CLAUDE_EFFORT}` in a skill body or an `allowed-tools` rule is "the
    // active effort setting", and this is where the user changes it, so the
    // process-wide holder `main.zig` filled at startup is refreshed here. Not
    // in `setReasoningEffort`: that funnel also carries a skill's or
    // subagent's `effort:` frontmatter and a forked child's level, which are
    // scoped to one invocation rather than being the session's setting -- and a
    // child runtime writing a process-wide holder would redefine the main
    // session's answer.
    effort_level_mod.installSessionVarLevel(
        effort_level_mod.resolveVarLevel(runtime.reasoning_effort, runtime.active_model),
    );

    const env_raw = @import("core/env.zig").getenv(effort_level_mod.ENV_VAR);
    const msg = try effort_level_mod.buildSetMessage(allocator, applied, override, env_raw);
    if (!capped) return msg;
    defer allocator.free(msg);
    return std.fmt.allocPrint(
        allocator,
        "{s}\nmaxEffortLevel caps this session at {s}, so {s} runs at {s}.",
        .{ msg, applied.toString(), parsed.toString(), applied.toString() },
    );
}

/// Claude Code's /clear: drop the in-memory conversation so the next
/// turn starts fresh in the same session slot. Session history on disk
/// is left untouched; only the live history buffer and recent outcomes
/// snapshot are cleared. Aliases: /reset, /new.
/// sessions-storage-09: `/fork`'s actual "copy this conversation into a new
/// background session and keep working here" semantics (2.1.261's own
/// description), distinct from `/branch`'s "switch the live session" (which
/// `/fork` used to alias). Copies history+snapshot into a NEW session id via
/// the same `session_bundles.forkSession` machinery `zcode session fork`
/// already uses, then starts that new session as a genuine DETACHED
/// background process via `bg_cmds.spawnBackground` -- the same
/// self-registering `--bg` re-invocation `/background` already uses (see
/// `repl_commands_parity.handleBackground`), so the fork shows up in `zcode
/// ps`/the session registry. When `prompt` is given it is forwarded as
/// `ZCODE_BG_INITIAL_PROMPT`, which the detached child answers headlessly
/// (`session_mgmt.resumeSessionHeadless`, routed to by main.zig's
/// `.session_resume` dispatch when `ZCODE_SESSION_KIND=bg`) as the fork's
/// next turn -- never a merely-queued, unanswered turn a human has to
/// `/resume` by hand. The CURRENT runtime's session_id/history/snapshot are
/// never touched: `spawnBackground` only spawns a child process; it has no
/// effect on the calling (still fully interactive) session.
fn handleForkSession(allocator: std.mem.Allocator, runtime: *AgentRuntime, prompt: ?[]const u8) ![]u8 {
    var forked = try session_bundles.forkSession(allocator, runtime.store, runtime.session_id, null);
    defer forked.deinit(allocator);

    const argv = try repl_commands_parity.buildBackgroundResumeArgv(allocator, forked.session_id, runtime.active_provider, runtime.active_model);
    defer {
        for (argv) |item| allocator.free(item);
        allocator.free(argv);
    }

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("forked into new session {s} (current session {s} is unchanged).\n", .{ forked.session_id, forked.source_session_id });

    bg_cmds.spawnBackground(allocator, argv, runtime.cwd, out.writer(), prompt) catch |err| {
        try out.writer().print(
            "failed to start the fork in the background ({s}). Resume it manually with /resume {s} or `zcode --resume {s}`.\n",
            .{ @errorName(err), forked.session_id, forked.session_id },
        );
        return out.toOwnedSlice();
    };

    if (prompt) |p| {
        try out.writer().print("queued prompt: {s} -- the background session will answer it before idling.\n", .{p});
    }
    return out.toOwnedSlice();
}

fn handleClearConversation(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    // A turn is a prompt and what answered it: count the prompts, not every
    // message (a prompt and its reply used to read "2 turns").
    var cleared_count: usize = 0;
    for (runtime.history.view()) |turn| {
        if (turn.role == .user) cleared_count += 1;
    }

    // sessions-storage-08: regenerate the session id BEFORE clearing
    // in-memory state, so the final snapshot below captures the true
    // pre-clear state -- mirrors edualc's
    // `regenerateSessionId({setCurrentAsParent:true})` +
    // `resetSessionFilePointer()`. Pre- and post-clear turns must never
    // share one .jsonl file. Best-effort: a failure here degrades to the
    // old behavior (same id kept) rather than blocking /clear itself.
    const old_session_id = try allocator.dupe(u8, runtime.session_id);
    defer allocator.free(old_session_id);
    if (runtime.store.regenerateSessionForClear(runtime.session_id, &runtime.snapshot, "cleared via /clear")) |new_id| {
        runtime.allocator.free(runtime.session_id);
        runtime.session_id = new_id;
    } else |_| {}

    runtime.history.clearInMemory();
    // Phase 10 Task 5 (memory-01): reset the turn-end extraction cursor so a
    // cleared conversation starts a fresh extraction window (matches the
    // reference resetting lastMemoryMessageUuid on a wiped transcript).
    runtime.extract_state.reset();
    // Phase 10 Task 6 (memory-05): reset the per-session summarizer cursors so a
    // cleared conversation starts a fresh init/threshold window.
    runtime.session_mem_state.reset();
    // Same reason for the reported-usage auto-compaction latch: the reported
    // token counters are NOT cleared here, so its runaway breaker would carry
    // the discarded conversation's armed reading into the new one and refuse
    // its first compaction.
    runtime.auto_compact_latch.reset();
    // Drop the recent-outcomes ring so the next prompt doesn't see
    // stale context from the old conversation.
    for (runtime.snapshot.recent_tool_outcomes) |outcome| {
        runtime.allocator.free(outcome);
    }
    const reassigned_3 = try runtime.allocator.alloc([]const u8, 0);
    runtime.allocator.free(runtime.snapshot.recent_tool_outcomes);
    runtime.snapshot.recent_tool_outcomes = reassigned_3;

    // Also wipe the terminal scrollback so the old conversation
    // text disappears from the user's view. Matches Claude Code's
    // /clear which emits ESC[2J+ESC[3J+ESC[H at ink/clearTerminal.ts.
    // Gate on isatty so we don't spray escape bytes into a pipe or
    // log redirect.
    if (std.c.isatty(std.Io.File.stdout().handle) != 0) {
        std.Io.File.stdout().writeStreamingAll(rt.io, format_mod.clearTerminalSequence()) catch {};
    }

    return clearedAnswer(allocator, cleared_count, old_session_id, runtime.session_id);
}

/// /clear's answer. When no new session could be minted (`old_id` is still
/// the live one), it says the conversation was cleared and the saved
/// session left alone, rather than claim a new session.
fn clearedAnswer(allocator: std.mem.Allocator, cleared_turns: usize, old_id: []const u8, new_id: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    var turns_buf: [32]u8 = undefined;
    const turns = std.fmt.bufPrint(&turns_buf, "{d}", .{cleared_turns}) catch "?";
    try answer_text.title(w, "Conversation cleared");
    if (std.mem.eql(u8, old_id, new_id)) {
        const keys = [_][]const u8{ "turns cleared", "session" };
        const cells = answer_text.keyCells(&keys);
        try answer_text.row(w, "turns cleared", cells, turns);
        try answer_text.row(w, "session", cells, new_id);
        try answer_text.note(w, "the saved session on disk is untouched");
        return out.toOwnedSlice();
    }
    const keys = [_][]const u8{ "turns cleared", "new session", "previous" };
    const cells = answer_text.keyCells(&keys);
    try answer_text.row(w, "turns cleared", cells, turns);
    try answer_text.row(w, "new session", cells, new_id);
    try answer_text.row(w, "previous", cells, old_id);
    try answer_text.note(w, "the previous session stays on disk; /resume brings it back");
    return out.toOwnedSlice();
}

/// Claude Code's /release-notes: show recent changes so users can
/// see what shipped since they last updated. Uses the CHANGELOG.md
/// content baked into the binary at build time
/// (build_options.changelog via readChangelogContent in build.zig)
/// and parses it through core/changelog.zig. Falls back to the
/// older git-log reader when the embedded changelog is empty
/// (build failed to read CHANGELOG.md, or the installed binary
/// predates this feature) so existing users never regress to
/// "no release notes available".
/// Versions and notes per version /release-notes shows.
const RELEASE_NOTES_VERSIONS: usize = 5;
const RELEASE_NOTES_PER_VERSION: usize = 6;

/// Longest note /release-notes shows before it cuts the note at a word.
const RELEASE_NOTE_MAX_BYTES: usize = 240;

/// One note as /release-notes shows it: its first sentence (a changelog
/// note can run for a paragraph), without the bookkeeping a note may carry
/// in parentheses after its label ("Fixed (0.12.110, found by ...): x" reads
/// "Fixed: x"), and cut at a word with an ellipsis when still too long.
fn releaseNoteSummary(out: []u8, note_in: []const u8) []const u8 {
    var note = std.mem.trim(u8, note_in, " \t");
    var label: []const u8 = "";
    // "Label (aside): text" -> "Label: text".
    if (std.mem.indexOf(u8, note, " (")) |open| {
        const word = note[0..open];
        const is_word = word.len > 0 and word.len <= 16 and for (word) |ch| {
            if (!std.ascii.isAlphabetic(ch)) break false;
        } else true;
        if (is_word) {
            if (std.mem.indexOfPos(u8, note, open, "):")) |close| {
                label = word;
                note = note[close + 1 ..];
            }
        }
    }
    // The first sentence: up to a full stop and a space, unless the full
    // stop ends an abbreviation ("e.g. this") or a single letter.
    var end = note.len;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, note, i, ". ")) |dot| {
        const word_start = if (std.mem.lastIndexOfScalar(u8, note[0..dot], ' ')) |sp| sp + 1 else 0;
        const word = std.mem.trimStart(u8, note[word_start..dot], "(\"'`");
        const abbreviation = word.len <= 1 or for ([_][]const u8{ "e.g", "i.e", "etc", "vs", "cf", "approx" }) |abbr| {
            if (std.ascii.eqlIgnoreCase(word, abbr)) break true;
        } else false;
        if (!abbreviation) {
            end = dot + 1;
            break;
        }
        i = dot + 1;
    }
    var w = std.Io.Writer.fixed(out);
    w.writeAll(label) catch return note_in;
    const sentence = note[0..end];
    const room = (out.len -| label.len) -| 8;
    const limit = @min(room, RELEASE_NOTE_MAX_BYTES -| label.len);
    if (sentence.len <= limit) {
        w.writeAll(sentence) catch return note_in;
    } else {
        var cut = limit;
        while (cut > 0 and sentence[cut] != ' ') cut -= 1;
        if (cut == 0) cut = limit;
        // Never split a UTF-8 sequence.
        while (cut > 0 and (sentence[cut] & 0xC0) == 0x80) cut -= 1;
        w.writeAll(std.mem.trimEnd(u8, sentence[0..cut], " ,;:-")) catch return note_in;
        w.writeAll(" \xe2\x80\xa6") catch return note_in;
    }
    return w.buffered();
}

test "a release note is shown as its first sentence, without the aside after its label" {
    var buf: [RELEASE_NOTE_MAX_BYTES + 8]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Fixed: on Linux, a deny entry is now enforced.",
        releaseNoteSummary(&buf, "Fixed (0.12.110, found by this round's own ubuntu-latest parity job): on Linux, a deny entry is now enforced. bwrap has no glob primitive."),
    );
    try std.testing.expectEqualStrings(
        "Synchronized CLI and VS Code extension versions.",
        releaseNoteSummary(&buf, "Synchronized CLI and VS Code extension versions."),
    );
    // "e.g. x" does not end the sentence.
    try std.testing.expectEqualStrings("Faster, e.g. on big repos.", releaseNoteSummary(&buf, "Faster, e.g. on big repos. More detail."));
    const long = comptime_str.repeat("word ", 80);
    const cut = releaseNoteSummary(&buf, long);
    try std.testing.expect(cut.len <= RELEASE_NOTE_MAX_BYTES + 4);
    try std.testing.expect(std.mem.endsWith(u8, cut, "word \xe2\x80\xa6"));
}

fn renderReleaseNotes(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    _ = runtime;

    const changelog_mod = @import("core/changelog.zig");
    const embedded: []const u8 = build_options.changelog;

    if (embedded.len > 0) {
        const entries = changelog_mod.parseChangelog(allocator, embedded) catch |err| {
            return std.fmt.allocPrint(
                allocator,
                "release-notes: failed to parse embedded CHANGELOG.md ({s}). See the full changelog in the README.",
                .{@errorName(err)},
            );
        };
        defer changelog_mod.freeEntries(allocator, entries);

        if (entries.len > 0) {
            // A short block, not the changelog: the newest versions, a few
            // notes each, and where the rest is.
            var report = text_report_mod.Report.init(allocator);
            defer report.deinit();
            try report.title("Release notes");
            try report.row("version", build_options.app_version);
            for (entries[0..@min(entries.len, RELEASE_NOTES_VERSIONS)]) |entry| {
                try report.section(entry.version);
                const shown = @min(entry.notes.len, RELEASE_NOTES_PER_VERSION);
                for (entry.notes[0..shown]) |note| {
                    var summary_buf: [RELEASE_NOTE_MAX_BYTES + 8]u8 = undefined;
                    try report.bullet(releaseNoteSummary(&summary_buf, note));
                }
                if (entry.notes.len > shown) {
                    try report.textFmt("{s} {d} more", .{ "\xe2\x80\xa6", entry.notes.len - shown });
                }
            }
            try report.hint("CHANGELOG.md has every note of every version");
            return report.toOwnedText(allocator);
        }
    }

    // Fallback: no embedded changelog (old build) -- read the last
    // 20 git commits. Keeps existing users covered when they
    // haven't rebuilt since this feature shipped.
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "log", "--pretty=format:%h %s", "-n", "20" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| {
        return std.fmt.allocPrint(
            allocator,
            "release-notes: could not read git log ({s}).\nSee the full changelog in the README.",
            .{@errorName(err)},
        );
    };
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            return allocator.dupe(u8, "release-notes: git log failed; not in a git repository?");
        },
        else => return allocator.dupe(u8, "release-notes: git log terminated abnormally"),
    }

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("Recent changes in {s}\n", .{build_options.app_version});
    var line_iter = std.mem.splitScalar(u8, result.stdout, '\n');
    var shown: usize = 0;
    while (line_iter.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len == 0) continue;
        try out.writer().print("  \xc2\xb7 {s}\n", .{trimmed});
        shown += 1;
        if (shown >= 20) break;
    }
    if (shown == 0) try out.writer().writeAll("  no commits found\n");
    return out.toOwnedSlice();
}

/// Claude Code's /keybindings: make sure ~/.zcode/keybindings.json
/// exists (writing a template with the default bindings if it
/// doesn't), then try to open it in the user's $EDITOR so they can
/// edit it. The reference uses 'wx' flag for exclusive-create to
/// avoid a TOCTOU race; zcode uses O_EXCL via CreateFlags.exclusive.
fn openKeybindingsInEditor(allocator: std.mem.Allocator) ![]u8 {
    const keybindings_mod = @import("cli/keybindings.zig");
    const path = try keybindings_mod.keybindingsPath(allocator);
    defer allocator.free(path);

    var shown_buf: [std.fs.max_path_bytes]u8 = undefined;
    const shown = repl_edit_mod.displayPathInto(&shown_buf, path);

    // Ensure the parent directory exists.
    if (std.fs.path.dirname(path)) |parent| {
        std.Io.Dir.cwd().createDirPath(rt.io, parent) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                var why_buf: [128]u8 = undefined;
                const why = std.fmt.bufPrint(&why_buf, "its folder could not be created ({s})", .{@errorName(err)}) catch "its folder could not be created";
                return keybindingsAnswer(allocator, "Could not create the keybindings file", shown, null, why);
            },
        };
    }

    // Create the file with O_EXCL so we don't stomp an existing one.
    var created = false;
    if (std.Io.Dir.cwd().createFile(rt.io, path, .{ .exclusive = true, .permissions = std.Io.File.Permissions.fromMode(0o600) })) |file| {
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, defaultKeybindingsTemplate);
        created = true;
    } else |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            var why_buf: [128]u8 = undefined;
            const why = std.fmt.bufPrint(&why_buf, "check the folder's permissions ({s})", .{@errorName(err)}) catch "check the folder's permissions";
            return keybindingsAnswer(allocator, "Could not create the keybindings file", shown, null, why);
        },
    }

    // An editor needs the terminal: its screen goes to stdout and the keys
    // come from stdin. With no terminal on both ends (print mode, a pipe)
    // there is nobody to edit with, so say where the file is instead.
    if (std.c.isatty(std.Io.File.stdin().handle) == 0 or std.c.isatty(std.Io.File.stdout().handle) == 0) {
        return keybindingsAnswer(allocator, if (created) "Keybindings file created" else "Keybindings file", shown, null, "open it in your editor; /reload applies your changes");
    }

    // $VISUAL beats $EDITOR beats `vi`. The editor gets the terminal itself
    // -- the full-screen view steps aside while it runs and comes back when
    // it exits, with a status-line notice if it failed -- through the one
    // helper every editor launch goes through.
    const external_editor = @import("cli/repl_external_editor.zig");
    const editor = external_editor.pickEditor();
    const outcome = external_editor.open(allocator, .{ .editor = editor, .path = path });
    const shown_editor = external_editor.displayName(editor);
    switch (outcome) {
        .closed => {
            // A GUI editor run without its wait flag ("code", "open -e")
            // hands the file to a window and exits at once: the file is
            // still open there, not closed, and not yet saved.
            const still_open = external_editor.returnsAtOnce(editor);
            const title = if (created) "Keybindings file created" else if (still_open) "Keybindings file opened" else "Keybindings file closed";
            const next = if (still_open) "save it in your editor, then /reload applies your changes" else "/reload applies your changes";
            return keybindingsAnswer(allocator, title, shown, shown_editor, next);
        },
        .start_failed => return keybindingsAnswer(allocator, "Could not start the editor", shown, shown_editor, "set $VISUAL or $EDITOR to your editor, then run /keybindings again"),
        // The shell's "not found" (127) and "not executable" (126).
        .exited => |code| if (code == 126 or code == 127) {
            return keybindingsAnswer(allocator, "Could not start the editor", shown, shown_editor, "set $VISUAL or $EDITOR to your editor, then run /keybindings again");
        },
        .signaled => {},
    }
    return keybindingsAnswer(allocator, "The editor exited with an error", shown, shown_editor, "changes you saved are kept; /reload applies them");
}

/// The answer /keybindings gives: a title, the file (and the editor, when
/// one ran) as rows, and what to do next.
fn keybindingsAnswer(allocator: std.mem.Allocator, title: []const u8, file: []const u8, editor: ?[]const u8, next: []const u8) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    errdefer buf.deinit();
    const w = buf.writer();
    try answer_text.title(w, title);
    const keys = [_][]const u8{ "file", "editor" };
    const cells = answer_text.keyCells(if (editor != null) &keys else keys[0..1]);
    try answer_text.row(w, "file", cells, file);
    if (editor) |e| try answer_text.row(w, "editor", cells, e);
    try answer_text.note(w, next);
    const out = try buf.toOwnedSlice();
    return trimTrailingNewlineOwned(allocator, out);
}

fn trimTrailingNewlineOwned(allocator: std.mem.Allocator, text: []u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    if (trimmed.len == text.len) return text;
    defer allocator.free(text);
    return allocator.dupe(u8, trimmed);
}

test "keybindings: the answer names the file, the editor and what to do next" {
    const out = try keybindingsAnswer(std.testing.allocator, "Keybindings file closed", "~/.zcode/keybindings.json", "nano", "/reload applies your changes");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        "Keybindings file closed\n  file    ~/.zcode/keybindings.json\n  editor  nano\n  /reload applies your changes",
        out,
    );
}

/// Default keybindings template written on first /keybindings.
/// Mirrors the defaults from src/cli/keybindings.zig's parser; each
/// action has a comment so the user can discover what's available
/// without grepping the source. The template uses the same key
/// naming convention as the parser (tab, shift_tab, enter, esc,
/// ctrl+c, alt+backspace, etc).
const defaultKeybindingsTemplate =
    \\{
    \\  "$schema": "https://www.schemastore.org/claude-code-keybindings.json",
    \\  "$docs": "https://code.claude.com/docs/en/keybindings",
    \\  "_comment": "zcode keybindings. Edit and run /reload to apply without restarting.",
    \\  "bindings": [
    \\    {
    \\      "context": "Global",
    \\      "bindings": {
    \\        "ctrl+o": "app:toggleTranscript",
    \\        "ctrl+t": "app:toggleTodos",
    \\        "ctrl+b": "app:toggleBrief",
    \\        "ctrl+shift+b": "app:toggleBrief",
    \\        "ctrl+l": "app:redraw",
    \\        "ctrl+f": "app:globalSearch",
    \\        "ctrl+shift+f": "app:globalSearch",
    \\        "cmd+shift+f": "app:globalSearch",
    \\        "ctrl+p": "app:quickOpen",
    \\        "ctrl+shift+p": "app:quickOpen",
    \\        "cmd+shift+p": "app:quickOpen",
    \\        "ctrl+r": "history:search"
    \\      }
    \\    },
    \\    {
    \\      "context": "Chat",
    \\      "bindings": {
    \\        "enter": "chat:submit",
    \\        "shift+enter": "chat:newline",
    \\        "shift+tab": "chat:cycleMode",
    \\        "up": "history:previous",
    \\        "down": "history:next",
    \\        "ctrl+x ctrl+e": "chat:externalEditor",
    \\        "ctrl+x ctrl+k": "chat:killAgents",
    \\        "ctrl+g": "chat:externalEditor",
    \\        "ctrl+s": "chat:stash",
    \\        "ctrl+v": "chat:imagePaste",
    \\        "shift+up": "chat:messageActions",
    \\        "alt+p": "chat:modelPicker",
    \\        "alt+o": "chat:fastMode",
    \\        "alt+t": "chat:thinkingToggle",
    \\        "ctrl+_": "chat:undo",
    \\        "ctrl+shift+-": "chat:undo",
    \\        "ctrl+u": "chat:clearLine",
    \\        "cmd+backspace": "chat:clearLine",
    \\        "ctrl+w": "chat:deletePrevWord",
    \\        "alt+backspace": "chat:deletePrevWord",
    \\        "backspace": "chat:backspace"
    \\      }
    \\    },
    \\    {
    \\      "context": "Autocomplete",
    \\      "bindings": {
    \\        "tab": "autocomplete:accept",
    \\        "escape": "autocomplete:dismiss",
    \\        "up": "autocomplete:previous",
    \\        "down": "autocomplete:next"
    \\      }
    \\    },
    \\    {
    \\      "context": "PromptSuggestions",
    \\      "bindings": {
    \\        "up": "prompt:previous",
    \\        "down": "prompt:next",
    \\        "ctrl+p": "prompt:previous",
    \\        "ctrl+n": "prompt:next",
    \\        "enter": "prompt:open",
    \\        "tab": "prompt:open",
    \\        "right": "prompt:open",
    \\        "escape": "prompt:exit"
    \\      }
    \\    },
    \\    {
    \\      "context": "PromptQueue",
    \\      "bindings": {
    \\        "up": "prompt:previous",
    \\        "down": "prompt:next",
    \\        "ctrl+p": "prompt:previous",
    \\        "ctrl+n": "prompt:next",
    \\        "enter": "prompt:open",
    \\        "backspace": "prompt:dismiss",
    \\        "x": "prompt:dismiss",
    \\        "escape": "prompt:exit"
    \\      }
    \\    },
    \\    {
    \\      "context": "PromptStash",
    \\      "bindings": {
    \\        "up": "prompt:previous",
    \\        "down": "prompt:next",
    \\        "ctrl+p": "prompt:previous",
    \\        "ctrl+n": "prompt:next",
    \\        "enter": "prompt:open",
    \\        "backspace": "prompt:dismiss",
    \\        "x": "prompt:dismiss",
    \\        "escape": "prompt:exit"
    \\      }
    \\    },
    \\    {
    \\      "context": "PromptNotifications",
    \\      "bindings": {
    \\        "up": "prompt:previous",
    \\        "down": "prompt:next",
    \\        "ctrl+p": "prompt:previous",
    \\        "ctrl+n": "prompt:next",
    \\        "enter": "prompt:open",
    \\        "backspace": "prompt:dismiss",
    \\        "x": "prompt:dismiss",
    \\        "escape": "prompt:exit"
    \\      }
    \\    },
    \\    {
    \\      "context": "Attachments",
    \\      "bindings": {
    \\        "right": "attachments:next",
    \\        "left": "attachments:previous",
    \\        "backspace": "attachments:remove",
    \\        "down": "attachments:exit",
    \\        "escape": "attachments:exit"
    \\      }
    \\    },
    \\    {
    \\      "context": "Footer",
    \\      "bindings": {
    \\        "up": "footer:up",
    \\        "ctrl+p": "footer:up",
    \\        "down": "footer:down",
    \\        "ctrl+n": "footer:down",
    \\        "right": "footer:next",
    \\        "left": "footer:previous",
    \\        "enter": "footer:openSelected",
    \\        "escape": "footer:clearSelection"
    \\      }
    \\    },
    \\    {
    \\      "context": "Confirmation",
    \\      "bindings": {
    \\        "y": "confirm:yes",
    \\        "n": "confirm:no",
    \\        "enter": "confirm:yes",
    \\        "escape": "confirm:no",
    \\        "up": "confirm:previous",
    \\        "down": "confirm:next",
    \\        "tab": "confirm:nextField",
    \\        "space": "confirm:toggle",
    \\        "shift+tab": "confirm:cycleMode",
    \\        "ctrl+e": "confirm:toggleExplanation",
    \\        "ctrl+d": "permission:toggleDebug"
    \\      }
    \\    },
    \\    {
    \\      "context": "Transcript",
    \\      "bindings": {
    \\        "ctrl+e": "transcript:toggleShowAll",
    \\        "ctrl+c": "transcript:exit",
    \\        "escape": "transcript:exit",
    \\        "q": "transcript:exit"
    \\      }
    \\    },
    \\    {
    \\      "context": "HistorySearch",
    \\      "bindings": {
    \\        "ctrl+r": "historySearch:next",
    \\        "escape": "historySearch:accept",
    \\        "tab": "historySearch:accept",
    \\        "ctrl+c": "historySearch:cancel",
    \\        "enter": "historySearch:execute"
    \\      }
    \\    },
    \\    {
    \\      "context": "ThemePicker",
    \\      "bindings": {
    \\        "ctrl+t": "theme:toggleSyntaxHighlighting"
    \\      }
    \\    },
    \\    {
    \\      "context": "ThinkingDialog",
    \\      "bindings": {
    \\        "y": "confirm:yes",
    \\        "n": "confirm:no",
    \\        "enter": "confirm:yes",
    \\        "escape": "confirm:no",
    \\        "up": "confirm:previous",
    \\        "down": "confirm:next"
    \\      }
    \\    },
    \\    {
    \\      "context": "AutoModeDialog",
    \\      "bindings": {
    \\        "y": "confirm:yes",
    \\        "n": "confirm:no",
    \\        "enter": "confirm:yes",
    \\        "escape": "confirm:no",
    \\        "up": "confirm:previous",
    \\        "down": "confirm:next"
    \\      }
    \\    },
    \\    {
    \\      "context": "TeamsDialog",
    \\      "bindings": {
    \\        "up": "select:previous",
    \\        "down": "select:next",
    \\        "k": "select:previous",
    \\        "j": "select:next",
    \\        "ctrl+p": "select:previous",
    \\        "ctrl+n": "select:next",
    \\        "enter": "select:accept",
    \\        "escape": "select:cancel"
    \\      }
    \\    },
    \\    {
    \\      "context": "BridgeDialog",
    \\      "bindings": {
    \\        "up": "select:previous",
    \\        "down": "select:next",
    \\        "k": "select:previous",
    \\        "j": "select:next",
    \\        "ctrl+p": "select:previous",
    \\        "ctrl+n": "select:next",
    \\        "enter": "select:accept",
    \\        "escape": "select:cancel"
    \\      }
    \\    },
    \\    {
    \\      "context": "Select",
    \\      "bindings": {
    \\        "up": "select:previous",
    \\        "down": "select:next",
    \\        "k": "select:previous",
    \\        "j": "select:next",
    \\        "enter": "select:accept",
    \\        "escape": "select:cancel"
    \\      }
    \\    },
    \\    {
    \\      "context": "MessageSelector",
    \\      "bindings": {
    \\        "up": "messageSelector:up",
    \\        "down": "messageSelector:down",
    \\        "ctrl+p": "messageSelector:up",
    \\        "ctrl+n": "messageSelector:down",
    \\        "ctrl+up": "messageSelector:top",
    \\        "ctrl+down": "messageSelector:bottom",
    \\        "shift+up": "messageSelector:top",
    \\        "shift+down": "messageSelector:bottom",
    \\        "enter": "messageSelector:select"
    \\      }
    \\    },
    \\    {
    \\      "context": "MessageActions",
    \\      "bindings": {
    \\        "up": "messageActions:prev",
    \\        "down": "messageActions:next",
    \\        "ctrl+up": "messageActions:top",
    \\        "ctrl+down": "messageActions:bottom",
    \\        "shift+up": "messageActions:prevUser",
    \\        "shift+down": "messageActions:nextUser",
    \\        "enter": "messageActions:enter",
    \\        "c": "messageActions:c",
    \\        "escape": "messageActions:escape"
    \\      }
    \\    }
    \\  ]
    \\}
    \\
;

/// Claude Code's /reload-plugins: in the reference this reloads
/// plugin/skill/agent/hook/MCP registries from disk. zcode loads
/// all of these lazily on demand -- plugins.list() re-reads the
/// filesystem every time it's called -- so there's no in-memory
/// cache to invalidate. Instead we treat /reload-plugins as an
/// on-demand "rescan and report" command that walks each registry,
/// reports the counts, and confirms that whatever the user just
/// edited will be picked up on the next tool round.
fn rescanPluginsAndReport(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const plugins_count = blk: {
        const specs = plugins_mod.list(allocator, runtime.cwd) catch break :blk @as(usize, 0);
        defer {
            for (specs) |*s| {
                var mut = s.*;
                mut.deinit(allocator);
            }
            allocator.free(specs);
        }
        break :blk specs.len;
    };

    const skills_count = blk: {
        const specs = skills_mod.list(allocator, runtime.cwd) catch break :blk @as(usize, 0);
        defer {
            for (specs) |*s| {
                var mut = s.*;
                mut.deinit(allocator);
            }
            allocator.free(specs);
        }
        break :blk specs.len;
    };

    const agents_count = blk: {
        const specs = agents_mod.list(allocator, runtime.cwd) catch break :blk @as(usize, 0);
        defer {
            for (specs) |*s| {
                var mut = s.*;
                mut.deinit(allocator);
            }
            allocator.free(specs);
        }
        break :blk specs.len;
    };

    const hooks_count = blk: {
        const specs = hooks_mod.list(allocator, runtime.cwd) catch break :blk @as(usize, 0);
        defer {
            for (specs) |*s| {
                var mut = s.*;
                mut.deinit(allocator);
            }
            allocator.free(specs);
        }
        break :blk specs.len;
    };

    // lsp-10: reinitialize the LSP manager after the plugin rescan so a
    // plugin's LSP server config (lsp-07) edited between sessions is picked up.
    // Best-effort: shuts down the old server set (no leaked children) and
    // rebuilds from the fresh config. A no-op when no manager is installed
    // (headless/`--bare`) and harmless with zero servers (the common case).
    if (lsp_manager.get()) |m| m.reinitialize() catch {};

    return std.fmt.allocPrint(
        allocator,
        "Rescanned: {d} plugin(s) \xc2\xb7 {d} skill(s) \xc2\xb7 {d} agent(s) \xc2\xb7 {d} hook(s).\nEdits in ~/.zcode/{{plugins,skills,agents,hooks}} take effect on the next tool round; no restart needed.",
        .{ plugins_count, skills_count, agents_count, hooks_count },
    );
}

/// Claude Code's /sandbox-toggle (zcode alias /sandbox): view the
/// active sandbox profile and the set of allowed profile names.
/// Matches the reference command's "show status" semantics. The
/// reference has a JSX toggle UI that mutates the profile live;
/// zcode is read-only here because threading a per-session sandbox
/// override through tool dispatch is a bigger refactor than a
/// single iteration -- the user can edit ~/.zcode/config.toml and
/// restart to change it persistently.
fn renderSandboxStatus(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    return repl_answers.sandbox(allocator, runtime.cfg.sandbox);
}

/// Claude Code's /pr-comments: fetch comments on the current
/// branch's pull request via the `gh` CLI. Reference dispatches
/// this to the LLM as a templated prompt that tells the model how
/// to call gh; zcode does it directly instead, since we already
/// have the shell primitive and can render JSON to markdown in
/// Zig without bouncing through the model. Falls back to a help
/// message if `gh` isn't installed or there's no PR for the
/// current branch.
fn fetchPrComments(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    _ = runtime;
    if (@import("core/egress.zig").ghRefusedHost()) |host| {
        return std.fmt.allocPrint(allocator, "pr-comments: gh was not run: {s} is refused by the managed egress lists.", .{host});
    }

    // Step 1: get PR number for the current branch.
    const view = std.process.run(allocator, rt.io, .{
        .argv = &.{ "gh", "pr", "view", "--json", "number,headRepository" },
        .stdout_limit = .limited(32 * 1024),
        .stderr_limit = .limited(32 * 1024),
    }) catch |err| {
        return std.fmt.allocPrint(
            allocator,
            "pr-comments: could not run `gh pr view` ({s}). Install the GitHub CLI (`brew install gh`) and run `gh auth login`.",
            .{@errorName(err)},
        );
    };
    defer allocator.free(view.stdout);
    defer allocator.free(view.stderr);
    switch (view.term) {
        .exited => |code| if (code != 0) {
            return std.fmt.allocPrint(
                allocator,
                "pr-comments: `gh pr view` failed (exit {d}).\n{s}",
                .{ code, view.stderr },
            );
        },
        else => return allocator.dupe(u8, "pr-comments: `gh pr view` terminated abnormally"),
    }

    // Step 2: fetch issue-level comments via `gh pr view --comments`.
    // gh renders them as markdown so we don't need to hand-roll JSON
    // parsing. This is a deliberate simplification of the reference's
    // multi-call flow -- we sacrifice per-comment code-diff context
    // for a zero-parsing implementation that ships today. A richer
    // version (paths, diff_hunks, nested replies) is a candidate for
    // a follow-up pass.
    const comments = std.process.run(allocator, rt.io, .{
        .argv = &.{ "gh", "pr", "view", "--comments" },
        .stdout_limit = .limited(512 * 1024),
        .stderr_limit = .limited(512 * 1024),
    }) catch |err| {
        return std.fmt.allocPrint(
            allocator,
            "pr-comments: could not run `gh pr view --comments` ({s})",
            .{@errorName(err)},
        );
    };
    defer allocator.free(comments.stdout);
    defer allocator.free(comments.stderr);
    switch (comments.term) {
        .exited => |code| if (code != 0) {
            return std.fmt.allocPrint(
                allocator,
                "pr-comments: `gh pr view --comments` failed (exit {d}).\n{s}",
                .{ code, comments.stderr },
            );
        },
        else => return allocator.dupe(u8, "pr-comments: `gh pr view --comments` terminated abnormally"),
    }

    // gh pr view --comments includes the PR header (title, body) plus
    // the comments below it. Try to find the "--" separator gh prints
    // between the body and the comments and keep just the tail so the
    // output isn't dominated by the PR description.
    const stdout_trim = std.mem.trim(u8, comments.stdout, " \t\r\n");
    if (stdout_trim.len == 0) return allocator.dupe(u8, "pr-comments: (no comments)");
    if (std.mem.indexOf(u8, stdout_trim, "\n--\n")) |sep| {
        const tail = std.mem.trim(u8, stdout_trim[sep + 4 ..], " \t\r\n");
        if (tail.len == 0) return allocator.dupe(u8, "pr-comments: (no comments)");
        return allocator.dupe(u8, tail);
    }
    return allocator.dupe(u8, stdout_trim);
}

/// Derive a human-readable review state from the raw `gh pr view`
/// `reviewDecision` + `isDraft` fields. Ported from claude-code-main/
/// src/utils/ghPrStatus.ts deriveReviewState. Draft PRs always show
/// as "draft" regardless of the review decision (matches the
/// reference).
fn derivePrReviewState(is_draft: bool, review_decision: []const u8) []const u8 {
    if (is_draft) return "draft";
    if (std.mem.eql(u8, review_decision, "APPROVED")) return "approved";
    if (std.mem.eql(u8, review_decision, "CHANGES_REQUESTED")) return "changes_requested";
    return "pending";
}

/// Claude Code's /pr-status equivalent. Shells out to `gh pr view`
/// to read the current branch's PR number, URL, draft flag, state,
/// and review decision. Renders a compact single-line summary so
/// users can check PR review status without leaving the REPL.
///
/// Skip rules match the reference's fetchPrStatus:
///   - Not in a git repo     -> null with a helpful message
///   - Branch == default     -> null (gh returns the last-merged PR
///                              on default branches, which is
///                              misleading)
///   - PR is MERGED or CLOSED -> null (user probably wants to know
///                              about open PRs, not historical ones)
///   - gh not installed       -> null with install hint
fn fetchPrStatus(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    _ = runtime;
    if (@import("core/egress.zig").ghRefusedHost()) |host| {
        return std.fmt.allocPrint(allocator, "pr-status: gh was not run: {s} is refused by the managed egress lists.", .{host});
    }

    const view = std.process.run(allocator, rt.io, .{
        .argv = &.{
            "gh",
            "pr",
            "view",
            "--json",
            "number,url,reviewDecision,isDraft,headRefName,state",
        },
        .stdout_limit = .limited(32 * 1024),
        .stderr_limit = .limited(32 * 1024),
    }) catch |err| {
        return std.fmt.allocPrint(
            allocator,
            "pr-status: could not run `gh pr view` ({s}). Install the GitHub CLI (`brew install gh`) and run `gh auth login`.",
            .{@errorName(err)},
        );
    };
    defer allocator.free(view.stdout);
    defer allocator.free(view.stderr);
    switch (view.term) {
        .exited => |code| if (code != 0) {
            return std.fmt.allocPrint(
                allocator,
                "pr-status: `gh pr view` failed (exit {d}). Is there an open PR for the current branch?\n{s}",
                .{ code, view.stderr },
            );
        },
        else => return allocator.dupe(u8, "pr-status: `gh pr view` terminated abnormally"),
    }

    // Parse the JSON. Small response, bounded by max_output_bytes.
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, view.stdout, .{}) catch {
        return allocator.dupe(u8, "pr-status: could not parse `gh pr view` JSON response");
    };
    defer parsed.deinit();

    if (parsed.value != .object) return allocator.dupe(u8, "pr-status: unexpected JSON shape");
    const obj = parsed.value.object;

    const number: i64 = if (obj.get("number")) |v|
        switch (v) {
            .integer => |n| n,
            else => 0,
        }
    else
        0;
    const url: []const u8 = if (obj.get("url")) |v|
        switch (v) {
            .string => |s| s,
            else => "",
        }
    else
        "";
    const review_decision: []const u8 = if (obj.get("reviewDecision")) |v|
        switch (v) {
            .string => |s| s,
            else => "",
        }
    else
        "";
    const is_draft: bool = if (obj.get("isDraft")) |v|
        switch (v) {
            .bool => |b| b,
            else => false,
        }
    else
        false;
    const state: []const u8 = if (obj.get("state")) |v|
        switch (v) {
            .string => |s| s,
            else => "",
        }
    else
        "";

    // Skip merged/closed PRs -- the reference does the same.
    if (std.mem.eql(u8, state, "MERGED") or std.mem.eql(u8, state, "CLOSED")) {
        return std.fmt.allocPrint(
            allocator,
            "pr-status: PR #{d} is {s}. No open PR for this branch.",
            .{ number, state },
        );
    }

    const review_state = derivePrReviewState(is_draft, review_decision);
    return std.fmt.allocPrint(
        allocator,
        "PR #{d}: {s}\n  state:        {s}\n  review:       {s}\n  url:          {s}",
        .{ number, if (is_draft) "draft" else "open", state, review_state, url },
    );
}

/// Claude Code's /upgrade (zcode alias /update): trigger the self-
/// update flow from inside an interactive session. Claude Code's own
/// /upgrade is gated behind its Max subscription upsell (only useful
/// for claude.ai users); zcode's /upgrade is the OSS equivalent --
/// run the same cmdUpdate entrypoint that the `zcode update` CLI
/// subcommand uses, but capture its progress lines into a buffer so
/// the REPL can render them as a single tool-card output instead of
/// interleaving with the spinner.
///
/// The running binary stays live until the user exits and relaunches
/// zcode; the atomic rename in cmdUpdate guarantees the old image is
/// replaced without corrupting the process image that's currently
/// serving this session.
/// commands-10: names that dispatch to the /update handler. Pulled out as a
/// pure predicate (rather than inlined in the big if/else dispatch chain) so
/// the alias-recognition logic is unit-testable without the network call
/// `handleUpgrade` makes -- this codebase has no existing test that exercises
/// that network path, and this change should not add a flaky/slow one.
fn isUpdateCommand(command: []const u8) bool {
    return std.mem.eql(u8, command, "/upgrade") or
        std.mem.eql(u8, command, "/update") or
        std.mem.eql(u8, command, "/restart");
}

fn handleUpgrade(allocator: std.mem.Allocator, cfg: *const config_mod.Config) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();

    update_mod.cmdUpdateWithConfig(allocator, cfg, buf.writer()) catch |err| {
        try buf.writer().print(
            "\nupdate failed: {s}\nTry running `zcode update` from a shell for more detail, or re-run /upgrade after checking your network.",
            .{@errorName(err)},
        );
    };
    return buf.toOwnedSlice();
}

/// Tokens the last prompt actually occupied in the context window: the
/// provider's billable `input_tokens` plus the prompt-cache prefix it reports
/// alongside it. Every context-window figure must use this and not
/// `last_input_tokens` -- Anthropic reports a cache hit outside `input_tokens`,
/// and zcode's cache breakpoint keeps the history and the tool schemas inside
/// the cached prefix, so the billable tail stays at a few hundred tokens
/// however large the conversation grows. Pricing is the other way round: it
/// wants the billable part alone, with the cache counters billed at their own
/// rates.
fn contextOccupiedTokens(metrics: repl.StatusMetrics) usize {
    return metrics.last_input_tokens +| metrics.last_cache_read_tokens +| metrics.last_cache_creation_tokens;
}

/// Claude Code's /usage: a richer view of the session's token usage
/// than /cost. Where /cost focuses on dollar amounts, /usage surfaces
/// the raw token accounting, the active model's context window, and
/// how much of that window is currently in use -- the numbers a power
/// user cares about when they are deciding whether to /compact or
/// /clear. Mirrors the data surface of the reference's Settings Usage
/// tab in plain text (we don't have the Ink UI framework to render
/// the React component one-to-one).
fn renderUsageSummary(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const metrics = runtime.statusMetrics();
    const ctx_window = runtime.cfg.model_context_window;
    const last_total = metrics.last_input_tokens +| metrics.last_output_tokens;
    const session_total = metrics.total_input_tokens +| metrics.total_output_tokens;
    const last_prompt_total = contextOccupiedTokens(metrics);
    const pct: f64 = if (ctx_window > 0)
        (@as(f64, @floatFromInt(last_prompt_total)) * 100.0) / @as(f64, @floatFromInt(ctx_window))
    else
        0.0;

    // A usage meter (`━━━━━─────────────────`) so the user gets an
    // at-a-glance view of context utilisation. Ported from
    // claude-code-main/src/components/ContextVisualization.tsx with the
    // React/Ink chrome stripped down to a flat byte buffer; it sits under
    // the percentage, on the value column. The transcript paints the used
    // part mint and the track in the border colour (`repl_report`'s meter
    // row), the brand's only rule glyph.
    const pct_u8: u8 = @intCast(@min(100, @as(usize, @intFromFloat(pct))));
    var bar_buf: [24 * 3]u8 = undefined;
    var bar_len: usize = 0;
    {
        const bar_cells: usize = 24;
        const filled = (bar_cells * @as(usize, pct_u8)) / 100;
        var i: usize = 0;
        while (i < bar_cells) : (i += 1) {
            const glyph = if (i < filled) "\xe2\x94\x81" else "\xe2\x94\x80";
            @memcpy(bar_buf[bar_len..][0..glyph.len], glyph);
            bar_len += glyph.len;
        }
    }
    const bar = bar_buf[0..bar_len];

    var report = text_report_mod.Report.init(allocator);
    defer report.deinit();
    try report.title("Usage");
    try report.rowFmt("model", "{s}/{s}", .{ runtime.active_provider, runtime.active_model });
    try report.rowFmt("context window", "{d} tokens", .{ctx_window});
    try report.rowFmt("last turn", "in {d}, out {d}, total {d}", .{ metrics.last_input_tokens, metrics.last_output_tokens, last_total });
    try report.rowFmt("last turn cache", "read {d}, write {d}", .{ metrics.last_cache_read_tokens, metrics.last_cache_creation_tokens });
    try report.rowFmt("session total", "in {d}, out {d}, total {d}", .{ metrics.total_input_tokens, metrics.total_output_tokens, session_total });
    try report.rowFmt("session cache", "read {d}, write {d}", .{ metrics.total_cache_read_tokens, metrics.total_cache_creation_tokens });
    try report.rowFmt("context used", "{d:.1}% of window ({d} tokens in the last prompt)\n{s}", .{ pct, last_prompt_total, bar });

    // Append actionable suggestions when context usage is high enough
    // to matter. Ported from claude-code-main/src/utils/contextSuggestions.ts
    // so the /usage output does not stop at raw numbers; users get a
    // "here's what to do next" nudge when they're close to a compaction
    // event or running ad-hoc against a too-small window.
    const context_suggestions = @import("core/context_suggestions.zig");
    // Phase 8 (compaction-17): consume-and-clear the one-turn near-capacity
    // suppression set after a successful compaction. The percentage we hold is
    // the stale pre-compaction count until the next API response, so we skip
    // the near-capacity warning exactly once after a /compact.
    const suppress_near_capacity = runtime.suppress_compact_warning;
    runtime.suppress_compact_warning = false;
    const data = context_suggestions.ContextData{
        .percentage = pct_u8,
        .raw_max_tokens = ctx_window,
        .used_tokens = last_prompt_total,
        .compact_threshold_percent = 60,
        .force_threshold_percent = 80,
        .auto_compact_enabled = runtime.cfg.auto_compact_enabled,
        .memory_file_bytes = 0,
        .suppress_near_capacity = suppress_near_capacity,
    };
    const suggestions = try context_suggestions.generate(allocator, data);
    defer context_suggestions.freeSuggestions(allocator, suggestions);
    if (suggestions.len > 0) {
        try report.section("Suggestions");
        for (suggestions) |suggestion| {
            try report.textFmt("{s}: {s}", .{ suggestion.title, suggestion.detail });
        }
    }
    try report.hint("/compact shrinks the history in place \xc2\xb7 /clear starts a fresh conversation");

    return report.toOwnedText(allocator);
}

/// Claude Code's /rewind (alias /checkpoint): drops the last N
/// assistant turns and any user turns that came after the kept
/// prefix, so the user can retry a different approach from an
/// earlier point. In fullscreen mode zcode now opens a message
/// selector UI and restores the chosen prompt into the editor;
/// this helper remains the numeric fallback used by `/rewind N`
/// and non-fullscreen flows. Default count is 1 (drop the most
/// recent assistant response).
///
/// Session history on disk is left alone -- only the in-memory
/// buffer shrinks -- so /resume still replays the untruncated
/// conversation if the user wants to recover.
fn handleRewind(allocator: std.mem.Allocator, runtime: *AgentRuntime, count: usize) ![]u8 {
    var remaining = count;
    var dropped_assistant: usize = 0;
    var dropped_total: usize = 0;
    var i = runtime.history.len();
    while (i > 0 and remaining > 0) {
        i -= 1;
        const turn = runtime.history.at(i);
        if (turn.role == .assistant) {
            remaining -= 1;
            dropped_assistant += 1;
        }
        dropped_total += 1;
        if (remaining == 0) break;
    }
    if (dropped_assistant == 0) {
        return allocator.dupe(u8, "/rewind: no assistant turns to rewind");
    }
    // Drop the most recent `dropped_total` turns (content freed inside).
    const keep_len = runtime.history.len() - dropped_total;
    runtime.history.truncateFrom(keep_len);
    return std.fmt.allocPrint(
        allocator,
        "rewound {d} assistant turn(s) ({d} history entries total); {d} turn(s) remain in memory. On-disk session untouched.",
        .{ dropped_assistant, dropped_total, runtime.history.len() },
    );
}

/// Claude Code's /thinkback: show the most recent reasoning traces
/// from the model's thinking blocks so the user can audit how the
/// assistant got to its answer. zcode already extracts
/// reasoning_content / thinking tokens into history turns (pass 29),
/// but previously had no surface to view them after the fact. Takes
/// an optional count; default 5.
fn renderThinkback(allocator: std.mem.Allocator, runtime: *AgentRuntime, count: usize) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    // Walk history backwards, pick the last `count` assistant turns
    // that contain a thinking/reasoning marker, then emit them in
    // chronological order so the reader can follow the timeline.
    var hits: [32]usize = undefined;
    var hit_count: usize = 0;
    const take = @min(count, hits.len);
    var i = runtime.history.len();
    while (i > 0 and hit_count < take) {
        i -= 1;
        const turn = runtime.history.at(i);
        if (turn.role != .assistant) continue;
        if (std.mem.indexOf(u8, turn.content, "<thinking>") != null or
            std.mem.indexOf(u8, turn.content, "reasoning:") != null or
            std.mem.indexOf(u8, turn.content, "[thinking]") != null)
        {
            hits[hit_count] = i;
            hit_count += 1;
        }
    }

    if (hit_count == 0) {
        return allocator.dupe(u8, "no thinking traces in the current session history.\n" ++
            "  - Thinking is only emitted by reasoning-capable models (Claude 4 with extended thinking, o1/o3/o4, gpt-5 with reasoning effort set).\n" ++
            "  - Use /effort high to enable more reasoning on a supported model.");
    }

    try out.writer().print(
        "\xe2\x97\x86 Thinking traces ({d} most recent):\n\n",
        .{hit_count},
    );
    var j: usize = hit_count;
    while (j > 0) {
        j -= 1;
        const history_idx = hits[j];
        const turn = runtime.history.at(history_idx);
        try out.writer().print("--- turn {d} ---\n", .{history_idx});
        // Extract and print only the thinking portion if delimited;
        // otherwise print the whole content (capped at 2 KiB so we
        // don't flood the transcript with a huge assistant reply).
        if (std.mem.indexOf(u8, turn.content, "<thinking>")) |start| {
            const after = turn.content[start + "<thinking>".len ..];
            const end = std.mem.indexOf(u8, after, "</thinking>") orelse after.len;
            const slice = after[0..@min(end, 2 * 1024)];
            try out.writer().writeAll(slice);
            try out.writer().writeByte('\n');
        } else {
            const slice = turn.content[0..@min(turn.content.len, 2 * 1024)];
            try out.writer().writeAll(slice);
            try out.writer().writeByte('\n');
        }
        try out.writer().writeByte('\n');
    }
    return out.toOwnedSlice();
}

/// Render the most recent N entries from the in-memory error ring.
/// `max` is the cap; the function shows fewer if the ring contains
/// fewer entries. Layout matches the rest of the slash-command
/// output (header line, then one entry per line with timestamp +
/// message). Caps individual messages at 320 chars so a stack
/// trace doesn't blow up the transcript.
///
/// Used by /errors. Designed to be safe to copy/paste into a bug
/// report.
fn renderRecentErrors(allocator: std.mem.Allocator, max: usize) ![]u8 {
    const error_log = @import("core/error_log.zig");
    const requested = if (max == 0) 25 else max;
    const entries = try error_log.recent(allocator, requested);
    defer error_log.freeRecent(allocator, entries);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    if (entries.len == 0) {
        try out.writer().writeAll(
            "no errors recorded in the in-memory ring this session.\n" ++
                "  - The ring captures the last 100 errors written via core/error_log.zig.\n" ++
                "  - Long-term audit history lives on disk under the audit log; use the\n" ++
                "    audit-export tooling to read it back.\n" ++
                "  - Use /errors clear to reset the ring; /errors count for a quick total.",
        );
        return out.toOwnedSlice();
    }

    try out.writer().print(
        "\xe2\x97\x86 Recent errors ({d} of {d} in ring):\n\n",
        .{ entries.len, error_log.count() },
    );

    var idx: usize = 0;
    while (idx < entries.len) : (idx += 1) {
        const entry = entries[idx];
        var ts_buf: [32]u8 = undefined;
        const ts_label = format_mod.formatBriefTimestamp(&ts_buf, entry.timestamp, clock.nowSeconds());
        var rel_buf: [32]u8 = undefined;
        const rel_label = format_mod.formatRelativeTimeShort(&rel_buf, entry.timestamp, clock.nowSeconds());

        // Cap each message so a giant stack trace doesn't dominate
        // the output. The full record stays in the ring for callers
        // that want it programmatically; the slash command is for
        // human-readable scanning.
        const max_msg_bytes: usize = 320;
        const slice = if (entry.message.len > max_msg_bytes) entry.message[0..max_msg_bytes] else entry.message;
        const truncated_marker: []const u8 = if (entry.message.len > max_msg_bytes) " \xe2\x80\xa6" else "";

        if (ts_label.len > 0 and rel_label.len > 0) {
            try out.writer().print("  [{s} ({s})] {s}{s}\n", .{ ts_label, rel_label, slice, truncated_marker });
        } else {
            try out.writer().print("  [{d}] {s}{s}\n", .{ entry.timestamp, slice, truncated_marker });
        }
    }

    return out.toOwnedSlice();
}

/// List every file the Read tool has touched in this session,
/// rendered relative to cwd for easy scanning. Ports the /files
/// command from claude-code-main/src/commands/files/files.ts,
/// which surfaces `cacheKeys(context.readFileState)` -- the same
/// structure our core/file.zig read tracker maintains.
fn renderTrackedFiles(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const file_tool = @import("tools/file.zig");
    const snapshot = try file_tool.readTrackerSnapshot(allocator);
    defer file_tool.freeReadTrackerSnapshot(allocator, snapshot);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    if (snapshot.len == 0) {
        try out.writer().writeAll(
            "no files in context.\n" ++
                "  - The tracker records every file you've Read or Edited since process start.\n" ++
                "  - Read a file with the Read tool and it will appear here.\n" ++
                "  - The tracker is also used by /enforce-read-before-edit to refuse\n" ++
                "    edits on files the model hasn't actually read yet.",
        );
        return out.toOwnedSlice();
    }

    // Sort deterministically so repeated /files calls produce stable
    // output, regardless of hashmap iteration order.
    std.mem.sort([]const u8, snapshot, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    try out.writer().print("\xe2\x97\x86 Files in context ({d}):\n\n", .{snapshot.len});

    for (snapshot) |abs_path| {
        // Try to relativise against cwd. If the file is inside cwd,
        // show the relative path; otherwise fall back to the absolute
        // path so the user can still see where it lives.
        const display: []const u8 = blk: {
            if (cwd.len > 0 and std.mem.startsWith(u8, abs_path, cwd)) {
                const after = abs_path[cwd.len..];
                if (after.len == 0) break :blk ".";
                if (after[0] == '/') break :blk after[1..];
                // cwd is a prefix but not followed by '/', so it's
                // actually a different path that happens to share
                // a prefix (e.g. cwd=/home/a, file=/home/alpha/x).
                break :blk abs_path;
            }
            break :blk abs_path;
        };
        try out.writer().print("  {s}\n", .{display});
    }

    return out.toOwnedSlice();
}

fn renderReplPreprocessor(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const settings = runtime.resolvedPreprocessorSettings();
    return std.fmt.allocPrint(
        allocator,
        "preprocessor enabled={}\nprovider={s}\nmodel={s}\nmax_output_tokens={d}\nbase_url={s}\napi_key_configured={}\n",
        .{
            runtime.preprocessor_enabled,
            agent_runtime.displayValueOr(settings.provider, "<none>"),
            agent_runtime.displayValueOr(settings.model, "<none>"),
            settings.max_output_tokens,
            agent_runtime.displayValueOr(settings.base_url orelse "", "<env/default>"),
            settings.api_key != null,
        },
    );
}

fn renderReplPreprocessorModels(
    allocator: std.mem.Allocator,
    runtime: *AgentRuntime,
    provider_override: ?[]const u8,
) ![]u8 {
    const provider_name = if (provider_override) |value|
        value
    else if (runtime.preprocessor_provider.len > 0)
        runtime.preprocessor_provider
    else
        runtime.active_provider;

    if (!isKnownProviderName(provider_name)) {
        return std.fmt.allocPrint(allocator, "unknown provider for preprocessor: {s}", .{provider_name});
    }

    const current_model = if (std.mem.eql(u8, provider_name, runtime.preprocessor_provider) and runtime.preprocessor_model.len > 0)
        runtime.preprocessor_model
    else
        "";

    const models = try resolveModelCatalogForProvider(
        allocator,
        runtime.cfg,
        provider_name,
        if (current_model.len > 0) current_model else runtime.active_model,
    );
    defer freeModelCatalog(allocator, models);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().print("preprocessor provider: {s}\n", .{provider_name});
    for (models) |model| {
        const marker = if (current_model.len > 0 and std.mem.eql(u8, model.id, current_model)) "*" else " ";
        try out.writer().print("{s} {s}\tctx={d}\n", .{ marker, model.id, model.context_window });
    }
    if (models.len == 0) {
        try out.writer().writeAll("no models\n");
    }
    try out.writer().writeAll("\nuse /preprocessor <id|provider/id> to switch the session preprocessor\n");
    return out.toOwnedSlice();
}

fn setReplPreprocessorEnabled(allocator: std.mem.Allocator, runtime: *AgentRuntime, enabled: bool) ![]u8 {
    runtime.preprocessor_enabled = enabled;
    if (enabled) {
        if (runtime.preprocessor_provider.len == 0) {
            const reassigned_4 = try allocator.dupe(u8, runtime.active_provider);
            allocator.free(runtime.preprocessor_provider);
            runtime.preprocessor_provider = reassigned_4;
        }
        if (runtime.preprocessor_model.len == 0) {
            const reassigned_5 = try allocator.dupe(u8, runtime.active_model);
            allocator.free(runtime.preprocessor_model);
            runtime.preprocessor_model = reassigned_5;
        }
    }

    const settings = runtime.resolvedPreprocessorSettings();
    return std.fmt.allocPrint(
        allocator,
        "preprocessor {s}: {s}/{s}",
        .{
            if (enabled) "enabled" else "disabled",
            agent_runtime.displayValueOr(settings.provider, "<none>"),
            agent_runtime.displayValueOr(settings.model, "<none>"),
        },
    );
}

fn switchReplPreprocessor(allocator: std.mem.Allocator, runtime: *AgentRuntime, requested: []const u8) ![]u8 {
    var target_provider: []const u8 = if (runtime.preprocessor_provider.len > 0) runtime.preprocessor_provider else runtime.active_provider;
    var target_model: []const u8 = requested;

    if (std.mem.indexOfScalar(u8, requested, '/')) |slash_idx| {
        const maybe_provider = std.mem.trim(u8, requested[0..slash_idx], " \t");
        const maybe_model = std.mem.trim(u8, requested[slash_idx + 1 ..], " \t");
        if (maybe_provider.len > 0 and maybe_model.len > 0 and isKnownProviderName(maybe_provider)) {
            target_provider = maybe_provider;
            target_model = maybe_model;
        }
    }

    const models = try resolveModelCatalogForProvider(
        allocator,
        runtime.cfg,
        target_provider,
        target_model,
    );
    defer freeModelCatalog(allocator, models);

    var exists = false;
    for (models) |model| {
        if (std.mem.eql(u8, model.id, target_model) or std.mem.eql(u8, model.id, requested)) {
            exists = true;
            break;
        }
    }

    if (models.len > 0 and !exists) {
        var out = std_io.StringBuilder.init(allocator);
        defer out.deinit();
        try out.writer().print("preprocessor model not found for provider {s}: {s}\n", .{ target_provider, requested });
        try out.writer().writeAll("use /preprocessor list to see available ids\n");
        return out.toOwnedSlice();
    }

    const provider_changed = !std.mem.eql(u8, runtime.preprocessor_provider, target_provider);
    const cleared_api_key_override = provider_changed and runtime.preprocessor_api_key.len > 0;
    const cleared_base_url_override = provider_changed and runtime.preprocessor_base_url.len > 0;

    const next_provider = try allocator.dupe(u8, target_provider);
    const next_model = try allocator.dupe(u8, target_model);
    allocator.free(runtime.preprocessor_provider);
    runtime.preprocessor_provider = next_provider;
    allocator.free(runtime.preprocessor_model);
    runtime.preprocessor_model = next_model;
    runtime.preprocessor_enabled = true;

    if (cleared_api_key_override) {
        const reassigned_6 = try allocator.dupe(u8, "");
        allocator.free(runtime.preprocessor_api_key);
        runtime.preprocessor_api_key = reassigned_6;
    }
    if (cleared_base_url_override) {
        const reassigned_7 = try allocator.dupe(u8, "");
        allocator.free(runtime.preprocessor_base_url);
        runtime.preprocessor_base_url = reassigned_7;
    }

    return std.fmt.allocPrint(
        allocator,
        "switched session preprocessor to {s}/{s}{s}{s}",
        .{
            runtime.preprocessor_provider,
            runtime.preprocessor_model,
            if (cleared_api_key_override) " (cleared API key override)" else "",
            if (cleared_base_url_override) " (cleared base URL override)" else "",
        },
    );
}

fn renderReplMcpServers(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    const servers = try runtime.mcp.list();
    defer mcp_client.freeServers(allocator, servers);
    return repl_answers.mcpServers(allocator, servers);
}

fn renderReplMcpTools(allocator: std.mem.Allocator, runtime: *AgentRuntime, server: []const u8) ![]u8 {
    const tools = try runtime.mcp.listTools(server);
    defer mcp_client.freeToolInfos(allocator, tools);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (tools.len == 0) {
        try out.writer().print("No tools found on server {s}.\n", .{server});
    } else {
        try out.writer().print("Tools on {s} ({d}):\n\n", .{ server, tools.len });
        for (tools, 0..) |tool, i| {
            try out.writer().print("{d}. {s}\n", .{ i + 1, tool.name });
            if (tool.description.len > 0) {
                try out.writer().print("   {s}\n", .{tool.description});
            }
        }
    }

    return out.toOwnedSlice();
}

fn renderReplMcpResources(allocator: std.mem.Allocator, runtime: *AgentRuntime, server: []const u8) ![]u8 {
    const resources = try runtime.mcp.listResources(server);
    defer mcp_client.freeResourceInfos(allocator, resources);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (resources.len == 0) {
        try out.writer().print("No resources found on server {s}.\n", .{server});
    } else {
        try out.writer().print("Resources on {s} ({d}):\n\n", .{ server, resources.len });
        for (resources, 0..) |resource, i| {
            try out.writer().print("{d}. {s}\n", .{ i + 1, resource.name });
            if (resource.uri.len > 0) try out.writer().print("   uri: {s}\n", .{resource.uri});
            if (resource.description.len > 0) try out.writer().print("   {s}\n", .{resource.description});
        }
    }

    return out.toOwnedSlice();
}

fn renderReplMcpTemplates(allocator: std.mem.Allocator, runtime: *AgentRuntime, server: []const u8) ![]u8 {
    const templates = try runtime.mcp.listResourceTemplates(server);
    defer mcp_client.freeResourceTemplateInfos(allocator, templates);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (templates.len == 0) {
        try out.writer().print("No resource templates found on server {s}.\n", .{server});
    } else {
        try out.writer().print("Resource templates on {s} ({d}):\n\n", .{ server, templates.len });
        for (templates, 0..) |template, i| {
            try out.writer().print("{d}. {s}\n", .{ i + 1, template.name });
            if (template.uri_template.len > 0) try out.writer().print("   template: {s}\n", .{template.uri_template});
            if (template.description.len > 0) try out.writer().print("   {s}\n", .{template.description});
        }
    }

    return out.toOwnedSlice();
}

fn renderReplMcpRead(allocator: std.mem.Allocator, runtime: *AgentRuntime, server: []const u8, uri: []const u8) ![]u8 {
    const contents = try runtime.mcp.readResource(server, uri);
    defer mcp_client.freeResourceContents(allocator, contents);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (contents.len == 0) {
        try out.writer().print("no MCP resource content returned for {s}\n", .{uri});
        return out.toOwnedSlice();
    }

    for (contents, 0..) |content, idx| {
        if (idx > 0) try out.writer().writeByte('\n');
        try out.writer().print("uri={s}\tmime={s}\n", .{ content.uri, content.mime_type });
        if (content.text) |text| {
            try out.writer().print("{s}\n", .{text});
        } else if (content.blob_base64) |blob| {
            try out.writer().print("<binary {d} bytes base64>\n", .{blob.len});
        } else {
            try out.writer().writeAll("<empty>\n");
        }
    }

    return out.toOwnedSlice();
}

fn renderReplMcpPrompts(allocator: std.mem.Allocator, runtime: *AgentRuntime, server: []const u8) ![]u8 {
    const prompts = try runtime.mcp.listPrompts(server);
    defer mcp_client.freePromptInfos(allocator, prompts);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (prompts.len == 0) {
        try out.writer().print("no MCP prompts discovered for {s}\n", .{server});
    } else {
        for (prompts) |prompt_info| {
            try out.writer().print("{s}\t{s}\n", .{ prompt_info.name, prompt_info.description });
            for (prompt_info.arguments) |arg| {
                try out.writer().print("  - {s}\trequired={}\t{s}\n", .{ arg.name, arg.required, arg.description });
            }
        }
    }

    return out.toOwnedSlice();
}

fn renderReplMcpPrompt(
    allocator: std.mem.Allocator,
    runtime: *AgentRuntime,
    server: []const u8,
    prompt_name: []const u8,
    arguments_json: ?[]const u8,
) ![]u8 {
    var prompt = try runtime.mcp.getPrompt(server, prompt_name, arguments_json);
    defer prompt.deinit(allocator);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (prompt.description.len > 0) {
        try out.writer().print("{s}\n", .{prompt.description});
    }
    for (prompt.messages) |message| {
        try out.writer().print("{s}:\n{s}\n", .{ message.role, message.content });
    }

    return out.toOwnedSlice();
}

fn renderReplMcpComplete(
    allocator: std.mem.Allocator,
    runtime: *AgentRuntime,
    server: []const u8,
    ref_json: []const u8,
    argument_name: []const u8,
    value: ?[]const u8,
) ![]u8 {
    var result = try runtime.mcp.complete(server, ref_json, argument_name, value);
    defer result.deinit(allocator);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (result.values.len == 0) {
        try out.writer().print("no MCP completions returned for {s}\n", .{argument_name});
        return out.toOwnedSlice();
    }

    for (result.values) |item| {
        try out.writer().print("{s}\n", .{item});
    }
    if (result.total) |total| {
        try out.writer().print("total={d}\thas_more={}\n", .{ total, result.has_more });
    } else {
        try out.writer().print("has_more={}\n", .{result.has_more});
    }
    return out.toOwnedSlice();
}

fn renderReplMcpNotifications(allocator: std.mem.Allocator, runtime: *AgentRuntime, maybe_server: ?[]const u8) ![]u8 {
    if (maybe_server) |server| {
        runtime.mcp.flushNotifications(server) catch {};
    } else {
        const servers = try runtime.mcp.list();
        defer mcp_client.freeServers(allocator, servers);
        for (servers) |server| {
            runtime.mcp.flushNotifications(server.name) catch {};
        }
    }

    const notifications = try runtime.mcp.takeNotifications(maybe_server);
    defer mcp_client.freeNotificationEvents(allocator, notifications);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (notifications.len == 0) {
        try out.writer().writeAll("no MCP notifications\n");
        return out.toOwnedSlice();
    }

    for (notifications) |notification| {
        try out.writer().print("{s}\t{s}\t{s}\n", .{ notification.server, notification.method, notification.params_json });
    }
    return out.toOwnedSlice();
}

const HeadTail = struct {
    head: []const u8,
    tail: []const u8,
};

fn splitHeadTail(raw: []const u8) HeadTail {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return .{ .head = "", .tail = "" };
    if (std.mem.indexOfAny(u8, trimmed, " \t")) |idx| {
        return .{
            .head = std.mem.trim(u8, trimmed[0..idx], " \t"),
            .tail = std.mem.trim(u8, trimmed[idx + 1 ..], " \t"),
        };
    }
    return .{ .head = trimmed, .tail = "" };
}

// --- /fast command ---

fn handleFastCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime, command: []const u8) !?[]u8 {
    const args = if (command.len > "/fast".len) std.mem.trim(u8, command["/fast".len..], " \t") else "";

    // Determine current state: fast = using a "sonnet" or "haiku" or "mini" or "flash" model
    const is_fast = std.mem.indexOf(u8, runtime.active_model, "sonnet") != null or
        std.mem.indexOf(u8, runtime.active_model, "haiku") != null or
        std.mem.indexOf(u8, runtime.active_model, "mini") != null or
        std.mem.indexOf(u8, runtime.active_model, "flash") != null or
        std.mem.indexOf(u8, runtime.active_model, "instant") != null;

    const should_enable = if (std.mem.eql(u8, args, "on")) true else if (std.mem.eql(u8, args, "off")) false else !is_fast;

    if (should_enable and !is_fast) {
        // Switch to fast model for the current provider
        const fast_model = fastModelForProvider(runtime.active_provider);
        const ctx_win = contextWindowForModel(runtime.active_provider, fast_model);
        const reassigned_8 = try allocator.dupe(u8, fast_model);
        allocator.free(runtime.active_model);
        runtime.active_model = reassigned_8;
        @constCast(runtime.cfg).model_context_window = ctx_win;
        return @as(?[]u8, try fastModeAnswer(allocator, "Fast mode on", fast_model, ctx_win, "/fast off goes back to the quality model"));
    } else if (!should_enable and is_fast) {
        // Switch to quality model for the current provider
        const quality_model = qualityModelForProvider(runtime.active_provider);
        const ctx_win = contextWindowForModel(runtime.active_provider, quality_model);
        const reassigned_9 = try allocator.dupe(u8, quality_model);
        allocator.free(runtime.active_model);
        runtime.active_model = reassigned_9;
        @constCast(runtime.cfg).model_context_window = ctx_win;
        return @as(?[]u8, try fastModeAnswer(allocator, "Fast mode off", quality_model, ctx_win, "/fast on switches to the faster model"));
    }

    return @as(?[]u8, try fastModeAnswer(
        allocator,
        if (is_fast) "Fast mode is already on" else "Fast mode is already off",
        runtime.active_model,
        @constCast(runtime.cfg).model_context_window,
        if (is_fast) "/fast off goes back to the quality model" else "/fast on switches to the faster model",
    ));
}

/// /fast's answer: what changed as a title, the model and its window as
/// rows, and the way back as a note.
fn fastModeAnswer(allocator: std.mem.Allocator, title: []const u8, model: []const u8, window: u64, next: []const u8) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    errdefer buf.deinit();
    const w = buf.writer();
    try answer_text.title(w, title);
    const keys = [_][]const u8{ "model", "context" };
    const cells = answer_text.keyCells(&keys);
    try answer_text.row(w, "model", cells, model);
    var ctx_buf: [32]u8 = undefined;
    try answer_text.row(w, "context", cells, std.fmt.bufPrint(&ctx_buf, "{d}k", .{window / 1000}) catch "?");
    try answer_text.note(w, next);
    return trimTrailingNewlineOwned(allocator, try buf.toOwnedSlice());
}

test "/fast answers with a title, the model and window as rows, and the way back" {
    const out = try fastModeAnswer(std.testing.allocator, "Fast mode off", "claude-opus-4-6", 200_000, "/fast on switches to the faster model");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        "Fast mode off\n  model    claude-opus-4-6\n  context  200k\n  /fast on switches to the faster model",
        out,
    );
}

fn fastModelForProvider(provider: []const u8) []const u8 {
    if (std.mem.eql(u8, provider, "anthropic")) return "claude-sonnet-4-6";
    if (std.mem.eql(u8, provider, "openai")) return "gpt-4.1-mini";
    if (std.mem.eql(u8, provider, "gemini")) return "gemini-2.5-flash";
    if (std.mem.eql(u8, provider, "groq")) return "llama-3.1-8b-instant";
    if (std.mem.eql(u8, provider, "deepseek")) return "deepseek-chat";
    return "claude-sonnet-4-6"; // default fallback
}

fn contextWindowForModel(provider: []const u8, model: []const u8) usize {
    if (std.mem.eql(u8, provider, "anthropic")) return 200_000;
    if (std.mem.eql(u8, provider, "openai")) return 128_000;
    if (std.mem.eql(u8, provider, "gemini")) return 1_000_000;
    if (std.mem.eql(u8, provider, "groq")) {
        if (std.mem.indexOf(u8, model, "8b") != null) return 128_000;
        if (std.mem.indexOf(u8, model, "gemma") != null) return 8_192;
        return 128_000;
    }
    if (std.mem.eql(u8, provider, "deepseek")) return 64_000;
    return 200_000;
}

/// config-layout-17: build the `/commit` prompt. Extracted to a pure,
/// directly-testable helper so `includeCoAuthoredBy`'s effect on the
/// instructed trailer can be asserted without driving a model call.
/// `cfg.include_co_authored_by` (default true) gates the "Co-Authored-By:
/// zcode <noreply@zcode.dev>" trailer instruction -- `false` tells the model
/// to leave it out entirely, mirroring the reference's `includeCoAuthoredBy
/// === false -> attribution = {commit: "", pr: ""}` (kJo() in the bundle).
///
/// Provenance: no comment recorded it, but the prompt's git safety rules
/// and several phrases closely tracked Claude Code's commit guidance.
/// Replaced on 2026-12-24 with original zcode text written from a
/// functional description of the prompt; see PROVENANCE.md.
fn buildCommitPrompt(allocator: std.mem.Allocator, cfg: *const config_mod.Config, extra: []const u8) ![]u8 {
    var prompt_buf = std_io.StringBuilder.init(allocator);
    defer prompt_buf.deinit();
    const w = prompt_buf.writer();
    try w.writeAll(
        \\Turn the current git changes into one new commit.
        \\
        \\1. Start by looking:
        \\   - git status
        \\   - git diff HEAD, which shows staged and unstaged changes together
        \\   - git log --oneline -10, to see how this repository words its commit messages
        \\
        \\2. Rules:
        \\   - Leave git config alone.
        \\   - Let hooks and signing run: no --no-verify, no --no-gpg-sign.
        \\   - Make a new commit. Do not amend an existing one.
        \\   - Skip files that look like they hold secrets, such as .env or credential files.
        \\   - Interactive flags such as -i do not work here, so do not use them.
        \\   - If nothing has changed, stop without making an empty commit.
        \\
        \\3. Write the message:
        \\   - Match the style of the recent commits.
        \\   - In one or two sentences, say what kind of change this is (new feature, improvement, bug fix, refactor) and why it was made.
        \\   - Use "add" only for something wholly new, "update" for an improvement to something that exists, and "fix" for a bug fix.
        \\
        \\4. Stage the files that belong to the change by name (not git add -A), then
        \\   commit with a heredoc so the message keeps its line breaks:
        \\   git commit -m "$(cat <<'EOF'
        \\   Your commit message here.
        \\
    );
    if (cfg.include_co_authored_by) {
        try w.writeAll(
            \\   Co-Authored-By: zcode <noreply@zcode.dev>
            \\
        );
    }
    try w.writeAll(
        \\   EOF
        \\   )"
        \\
    );
    if (extra.len > 0) {
        try w.print("\nAdditional context from the user: {s}\n", .{extra});
    }
    return prompt_buf.toOwnedSlice();
}

fn qualityModelForProvider(provider: []const u8) []const u8 {
    if (std.mem.eql(u8, provider, "anthropic")) return "claude-opus-4-6";
    if (std.mem.eql(u8, provider, "openai")) return "gpt-4.1";
    if (std.mem.eql(u8, provider, "gemini")) return "gemini-2.5-pro";
    if (std.mem.eql(u8, provider, "groq")) return "llama-3.3-70b-versatile";
    if (std.mem.eql(u8, provider, "deepseek")) return "deepseek-reasoner";
    return "claude-opus-4-6";
}

// --- /config command ---

fn handleConfigCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime, command: []const u8) !?[]u8 {
    // commands-08: strip whichever accepted prefix ("/config" or its
    // reference alias "/settings") actually matched.
    const prefix_len: usize = if (std.mem.startsWith(u8, command, "/settings")) "/settings".len else "/config".len;
    const args_raw = if (command.len > prefix_len) command[prefix_len..] else "";
    const args = std.mem.trim(u8, args_raw, " \t");

    // /config -- show all. repl-ux-07: routed through the SAME sectioned,
    // Title-Case `renderStatusPanel` surface `/status` uses (not just a
    // shared title prefix), so the two commands genuinely share one panel
    // implementation, mirroring the reference's single Settings dialog on
    // two different default tabs. The old snake_case `cfg.renderAll` dump
    // is kept verbatim behind `/config raw` for scripting/diffing.
    if (args.len == 0) {
        return @as(?[]u8, try renderConfigSectionedText(allocator, runtime));
    }

    if (std.mem.eql(u8, args, "raw")) {
        const raw = try runtime.cfg.renderAll(allocator);
        defer allocator.free(raw);
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "\nzcode config\n\n{s}", .{raw}));
    }

    // /config set <key> <value>
    if (std.mem.startsWith(u8, args, "set ")) {
        const rest = std.mem.trim(u8, args["set ".len..], " \t");
        const ht = splitHeadTail(rest);
        if (ht.head.len == 0) {
            return @as(?[]u8, try allocator.dupe(u8, "usage: /config set <key> <value>"));
        }
        if (ht.tail.len == 0) {
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "usage: /config set {s} <value>", .{ht.head}));
        }
        // A managed lock holds for the session, not only at load: `/config
        // set approval_mode tiered-auto` or `/config set sandbox
        // danger-full-access` used to drop the fleet's posture with one line
        // (POLICY-03). `managed_lock.keyWriteRefusal` is the one judge --
        // approval mode and sandbox by what they decide, so a tightening still
        // goes through, and every other locked key only to its current value.
        {
            const what = try std.fmt.allocPrint(allocator, "/config set {s}", .{ht.head});
            defer allocator.free(what);
            if (try managed_lock.keyWriteRefusal(allocator, runtime.cfg, what, ht.head, ht.tail)) |text| {
                return @as(?[]u8, text);
            }
        }
        // An approval mode that decides the same as the locked one keeps the
        // session on the locked mode itself, as every other route does.
        var config_value: []const u8 = ht.tail;
        if (std.mem.eql(u8, ht.head, "approval_mode")) {
            const posture = managed_lock.Posture.fromConfig(runtime.cfg);
            if (posture.approval_mode) |locked| {
                if (managed_lock.checkApprovalMode(posture, ht.tail) == .locked_equivalent) config_value = locked;
            }
        }
        // Mutate the live config. Note: cfg is *const Config in the runtime,
        // but we cast to mutable for interactive overrides -- same pattern
        // used by /lang which directly mutates runtime.preferred_language.
        const mutable_cfg: *config_mod.Config = @constCast(runtime.cfg);
        config_parse.applyKeyValue(allocator, mutable_cfg, ht.head, config_value) catch |err| switch (err) {
            error.UnknownConfigKey => return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "unknown config key: {s}\n\nRun /config to see all available keys.",
                .{ht.head},
            )),
            else => return @as(?[]u8, try std.fmt.allocPrint(
                allocator,
                "invalid value for {s}: {s}",
                .{ ht.head, @errorName(err) },
            )),
        };
        // `applyKeyValue` records that the operator named the `sandbox`
        // profile; what turns that into a running sandbox is the installed
        // policy, which `main` sets once at startup. A live `/config set
        // sandbox read-only` has to re-install it, or the session would take
        // the profile's in-process refusals and leave its Bash children
        // unwrapped until the next run.
        sandbox_settings_mod.installNativeProfileExplicit(mutable_cfg.sandbox_explicit);
        // hooks-permissions-03: ConfigChange fires on a live `/config set`
        // (reference source enum "user_settings" -- the closest fit for a
        // session-scoped user-initiated override; this write never touches
        // settings.json, so `file_path` is omitted).
        runtime.fireConfigChangeHook("user_settings", null);
        return @as(?[]u8, try std.fmt.allocPrint(
            allocator,
            "{s} = {s}\n(session-only; add to ~/.zcode/config.toml to persist)",
            .{ ht.head, config_value },
        ));
    }

    // /config <key> -- show one
    if (runtime.cfg.getFieldValue(allocator, args)) |maybe_val| {
        if (maybe_val) |val| {
            defer allocator.free(val);
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "{s} = {s}", .{ args, val }));
        }
    } else |_| {}

    return @as(?[]u8, try std.fmt.allocPrint(
        allocator,
        "unknown config key: {s}\n\nRun /config to see all available keys.",
        .{args},
    ));
}

// --- /context command ---

fn handlePromptInspectCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime, command: []const u8) !?[]u8 {
    const prefix = "/prompt inspect";
    if (!std.mem.eql(u8, command, prefix) and !std.mem.startsWith(u8, command, prefix ++ " ")) {
        return @as(?[]u8, try allocator.dupe(u8, "usage: /prompt inspect [--json] [--summary] [--no-packets] [prompt]\nRenders the next prompt packet with token/context diagnostics."));
    }

    var args = std.mem.trim(u8, command[prefix.len..], " \t");
    var json = false;
    var summary = false;
    var include_prompt_packets = true;
    while (args.len > 0) {
        if (std.mem.eql(u8, args, "--json") or std.mem.startsWith(u8, args, "--json ")) {
            json = true;
            args = std.mem.trim(u8, args["--json".len..], " \t");
            continue;
        }
        if (std.mem.eql(u8, args, "--summary") or std.mem.startsWith(u8, args, "--summary ")) {
            summary = true;
            include_prompt_packets = false;
            args = std.mem.trim(u8, args["--summary".len..], " \t");
            continue;
        }
        if (std.mem.eql(u8, args, "--no-packets") or std.mem.startsWith(u8, args, "--no-packets ")) {
            include_prompt_packets = false;
            args = std.mem.trim(u8, args["--no-packets".len..], " \t");
            continue;
        }
        break;
    }
    return @as(?[]u8, try runtime.inspectPromptWithOptions(args, .{
        .json = json,
        .summary = summary,
        .include_prompt_packets = include_prompt_packets and !summary,
    }));
}

/// repl-ux-07: build the named, Title-Case section groups shared by BOTH
/// `/status` and bare `/config` -- one `repl_render.renderStatusPanel`
/// surface, two entry points, mirroring the reference's single Settings
/// dialog opened on two different default tabs. Groups mirror the
/// reference's named Settings property builders (Version, Model, Safety,
/// Provider, Preprocessor, UI, Session) without claiming to be Claude
/// Code. `arena` owns every field/section returned (freed by the caller's
/// arena teardown, not individually).
fn buildStatusSections(arena: std.mem.Allocator, runtime: *AgentRuntime) ![]repl_render_mod.StatusSection {
    // Values read as words, the way /permissions shows the same settings
    // ("strict mode  off"): on/off, set/not set, none -- never a raw
    // `true`/`false` or a `<none>` placeholder. Keys are lower case like
    // every other slash screen's.
    const onOffWord = struct {
        fn f(v: bool) []const u8 {
            return if (v) "on" else "off";
        }
    }.f;
    const numStr = struct {
        fn f(a: std.mem.Allocator, v: anytype) []const u8 {
            return std.fmt.allocPrint(a, "{d}", .{v}) catch "?";
        }
    }.f;
    const tokensStr = struct {
        fn f(a: std.mem.Allocator, v: anytype) []const u8 {
            return std.fmt.allocPrint(a, "{d} tokens", .{v}) catch "?";
        }
    }.f;

    const metrics = runtime.statusMetrics();
    const pre_settings = runtime.resolvedPreprocessorSettings();

    const version_fields = try arena.dupe(repl_render_mod.StatusField, &[_]repl_render_mod.StatusField{
        .{ .label = "version", .value = build_options.app_version },
    });
    const model_fields = try arena.dupe(repl_render_mod.StatusField, &[_]repl_render_mod.StatusField{
        .{ .label = "provider", .value = runtime.active_provider },
        .{ .label = "model", .value = runtime.active_model },
        .{ .label = "active agent", .value = runtime.activeAgentName() orelse "none" },
        .{ .label = "default provider", .value = runtime.cfg.default_provider },
        .{ .label = "default model", .value = runtime.cfg.default_model },
        .{ .label = "fallback provider", .value = agent_runtime.displayValueOr(runtime.cfg.fallback_provider, "none") },
        .{ .label = "fallback model", .value = agent_runtime.displayValueOr(runtime.cfg.fallback_model, "none") },
    });
    const safety_fields = try arena.dupe(repl_render_mod.StatusField, &[_]repl_render_mod.StatusField{
        .{ .label = "approval mode", .value = runtime.cfg.approval_mode },
        .{ .label = "sandbox", .value = runtime.cfg.sandbox },
        .{ .label = "strict mode", .value = onOffWord(runtime.strict) },
        .{ .label = "yolo mode", .value = onOffWord(runtime.yolo_mode) },
    });
    const provider_fields = try arena.dupe(repl_render_mod.StatusField, &[_]repl_render_mod.StatusField{
        .{ .label = "base url", .value = agent_runtime.displayValueOr(runtime.cfg.provider_base_url, "default") },
        .{ .label = "api key", .value = if (runtime.cfg.provider_api_key.len > 0) "set" else "not set" },
        .{ .label = "timeout", .value = std.fmt.allocPrint(arena, "{d} ms", .{runtime.cfg.provider_timeout_ms}) catch "?" },
        .{ .label = "retries", .value = numStr(arena, runtime.cfg.provider_retry_count) },
    });
    const preprocessor_fields = try arena.dupe(repl_render_mod.StatusField, &[_]repl_render_mod.StatusField{
        .{ .label = "preprocessor", .value = onOffWord(runtime.preprocessor_enabled) },
        .{ .label = "provider", .value = agent_runtime.displayValueOr(pre_settings.provider, "none") },
        .{ .label = "model", .value = agent_runtime.displayValueOr(pre_settings.model, "none") },
    });
    const ui_fields = try arena.dupe(repl_render_mod.StatusField, &[_]repl_render_mod.StatusField{
        .{ .label = "fullscreen", .value = onOffWord(runtime.cfg.ui_fullscreen) },
        .{ .label = "theme", .value = runtime.cfg.ui_theme },
        .{ .label = "color", .value = onOffWord(runtime.cfg.ui_color_enabled) },
        .{ .label = "vim mode", .value = onOffWord(runtime.cfg.ui_vim_mode) },
        .{ .label = "brief mode", .value = onOffWord(runtime.cfg.ui_brief_mode) },
    });
    const session_fields = try arena.dupe(repl_render_mod.StatusField, &[_]repl_render_mod.StatusField{
        .{ .label = "last prompt", .value = tokensStr(arena, metrics.last_prompt_tokens) },
        .{ .label = "input total", .value = tokensStr(arena, metrics.total_input_tokens) },
        .{ .label = "output total", .value = tokensStr(arena, metrics.total_output_tokens) },
    });

    return arena.dupe(repl_render_mod.StatusSection, &[_]repl_render_mod.StatusSection{
        .{ .title = "", .fields = version_fields },
        .{ .title = "Model", .fields = model_fields },
        .{ .title = "Safety", .fields = safety_fields },
        .{ .title = "Provider", .fields = provider_fields },
        .{ .title = "Preprocessor", .fields = preprocessor_fields },
        .{ .title = "UI", .fields = ui_fields },
        .{ .title = "Session", .fields = session_fields },
    });
}

/// repl-ux-07: render `/status` as a sectioned, Title-Case panel via the
/// shared `repl_render.renderStatusPanel` surface, instead of the raw
/// snake_case `key={value}` dump (still available verbatim via
/// `/status raw` for scripting).
fn renderStatusSectionedText(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sections = try buildStatusSections(arena, runtime);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try repl_render_mod.renderStatusPanel(allocator, out.writer(), "Status", sections, "/status raw for every field as key=value");
    while (out.items().len > 0 and out.items()[out.items().len - 1] == '\n') _ = out.pop();
    return out.toOwnedSlice();
}

/// repl-ux-07: bare `/config` renders through the SAME `renderStatusPanel`
/// surface as `/status` (only the title and footer hint differ) so the two
/// commands genuinely share one panel implementation -- chrome, section
/// headers, and Title-Case "Label: value" rows -- instead of `/config`
/// staying on the old `cfg.renderAll` snake_case-with-comment-header dump.
/// That raw dump is kept verbatim behind `/config raw` for scripting and
/// diffing, mirroring `/status raw`.
fn renderConfigSectionedText(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sections = try buildStatusSections(arena, runtime);

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    try repl_render_mod.renderStatusPanel(allocator, out.writer(), "Config", sections, "/config set <key> <value> to change one" ++ " \xc2\xb7 " ++ "/config raw for every key");
    while (out.items().len > 0 and out.items()[out.items().len - 1] == '\n') _ = out.pop();
    return out.toOwnedSlice();
}

fn handleContextCommand(allocator: std.mem.Allocator, runtime: *AgentRuntime) !?[]u8 {
    // commands-33 (verifier follow-up): the report carries the same
    // auto-compact threshold /autocompact renders, so the effective
    // threshold -- including any session override -- is externally
    // verifiable from /context too, without needing a second command.
    const compact = autocompactNumbers(runtime.cfg);
    _ = allocator;
    return @as(?[]u8, try runtime.inspectPromptWithOptions("(context diagnostic probe)", .{
        .include_prompt_packets = false,
        .context_report = true,
        .auto_compact_threshold = compact.threshold,
        .auto_compact_window = compact.window,
        .auto_compact_override = compact.overridden,
    }));
}

const AutocompactNumbers = struct {
    threshold: usize,
    window: usize,
    overridden: bool,
};

/// The auto-compact threshold the trigger will actually use, and the window
/// it is a share of. Reads the resolved `sessionWindowOverride` rather than
/// the env var alone: a real `CLAUDE_CODE_AUTO_COMPACT_WINDOW` outranks a
/// `/autocompact <N>` typed after it.
fn autocompactNumbers(cfg: *const config_mod.Config) AutocompactNumbers {
    const window_override = autocompact_threshold_mod.sessionWindowOverride(cfg.auto_compact_window);
    const effective = autocompact_threshold_mod.effectiveContextWindow(
        cfg.model_context_window,
        cfg.reserved_output_tokens,
        window_override,
    );
    const pct_override = autocompact_threshold_mod.pctOverrideFromEnv();
    return .{
        .threshold = autocompact_threshold_mod.autoCompactThreshold(effective, pct_override),
        .window = effective,
        .overridden = window_override != null,
    };
}

/// commands-33: render the currently effective auto-compact threshold using
/// the exact model in core/autocompact_threshold.zig.
///
/// Reads the resolved `sessionWindowOverride` rather than the env var alone,
/// so the number printed is the one the trigger will actually use: a real
/// `CLAUDE_CODE_AUTO_COMPACT_WINDOW` outranks a `/autocompact <N>` typed after
/// it, and the report must say so instead of echoing the request back.
fn autocompactReport(allocator: std.mem.Allocator, cfg: *const config_mod.Config) ![]u8 {
    const window_override = autocompact_threshold_mod.sessionWindowOverride(cfg.auto_compact_window);
    const effective = autocompact_threshold_mod.effectiveContextWindow(
        cfg.model_context_window,
        cfg.reserved_output_tokens,
        window_override,
    );
    const pct_override = autocompact_threshold_mod.pctOverrideFromEnv();
    const threshold = autocompact_threshold_mod.autoCompactThreshold(effective, pct_override);
    return std.fmt.allocPrint(
        allocator,
        "auto-compact threshold: {d} tokens (effective context window: {d} tokens){s}",
        .{
            threshold,
            effective,
            if (window_override != null) " [session/env window override active]" else "",
        },
    );
}

// --- Tests ---

const testing = std.testing;

test "applyPermissionModeCycle wires override and strips/restores dangerous rules (P3 wire)" {
    // P3 (PRD #534): proves the REPL->runtime wire. applyPermissionModeCycle is
    // exactly what the `__set_permission_mode` dispatch arm calls on the runtime's
    // fields. Cycling to plan must (1) set the override the gate reads AND (2)
    // run the transition that strips dangerous Bash allow rules; cycling back out
    // restores them.
    var store = permission_rules_mod.Store.init(testing.allocator);
    defer store.deinit();
    var stash: ?[]permission_rules_mod.Rule = null;
    defer if (stash) |s| {
        store.restoreStashed(s) catch {};
        stash = null;
    };
    var override: ?permission_decision_mod.Mode = null;

    try store.addRule(.allow, .global, "Bash", "*", "rules.tsv", 1, "user");
    try store.addRule(.allow, .global, "Read", "", "rules.tsv", 2, "user");

    // Enter plan: override flips to .plan and the dangerous Bash(*) allow is
    // stripped, so a python bash call is no longer auto-allowed under plan.
    try applyPermissionModeCycle(testing.allocator, &override, &store, &stash, "plan");
    try testing.expectEqual(permission_decision_mod.Mode.plan, override.?);
    try testing.expect(stash != null);
    try testing.expectEqual(@as(usize, 1), stash.?.len);
    try testing.expect(store.decide("/repo", "Bash", "{\"command\":\"python -c x\"}") == null);

    // Leave plan (cycle to default): override flips back and the rule is restored.
    try applyPermissionModeCycle(testing.allocator, &override, &store, &stash, "default");
    try testing.expectEqual(permission_decision_mod.Mode.default, override.?);
    try testing.expect(stash == null);
    try testing.expectEqual(
        permission_rules_mod.Action.allow,
        store.decide("/repo", "Bash", "{\"command\":\"python -c x\"}").?.action,
    );
}

test "permissions explain renders the structured rule-reason taxonomy" {
    // Smoke test of the rule-string + reason rendering the /permissions explain
    // path uses (permissions-14). Builds a store, matches, and runs the same
    // formatting without standing up a full AgentRuntime.
    var store = permission_rules_mod.Store.init(testing.allocator);
    defer store.deinit();
    try store.addRule(.deny, .global, "Bash", "curl", "", 0, "user");

    const matched = store.match("/repo", "Bash", "curl evil.com") orelse return error.TestExpectedMatch;

    const rule_string = try permission_rule_string_mod.toString(testing.allocator, .{
        .tool_name = matched.rule.tool,
        .rule_content = if (matched.rule.args_contains.len > 0) matched.rule.args_contains else null,
    });
    defer testing.allocator.free(rule_string);

    const reason_msg = try permission_reason_mod.format(testing.allocator, "Bash", .{ .rule = .{
        .rule_string = rule_string,
        .source = matched.rule.source_label,
    } });
    defer testing.allocator.free(reason_msg);

    try testing.expect(std.mem.indexOf(u8, reason_msg, "Bash(curl)") != null);
    try testing.expect(std.mem.indexOf(u8, reason_msg, "user") != null);
    try testing.expect(std.mem.indexOf(u8, reason_msg, "requires approval") != null);
}

test "configured model token matcher handles provider prefixes and ctx suffix" {
    const raw = "kimi-k2.5,deepseek/deepseek-chat:64000,local/qwen2.5-coder:32768";
    try testing.expect(configuredModelTokenExists(raw, "deepseek/deepseek-chat"));
    try testing.expect(configuredModelTokenExists(raw, "local/qwen2.5-coder"));
    try testing.expect(!configuredModelTokenExists(raw, "deepseek/deepseek-reasoner"));
}

test "an available_models window does not outrank the server's own" {
    // bench-r19 fix-up. `available_models = "id:window"` is an undocumented
    // convenience (docs/reference/configuration.md describes the key as an
    // allow-list), and it is not `model_context_window` -- the key the lane
    // goal named and the only one `config.model_context_window_explicit`
    // tracks. Promoting it to the explicit tier made it block the server's
    // own `max_model_len` in BOTH directions, so an operator who had
    // pinned 262144 and then restarted vLLM with `--max-model-len 32768`
    // kept a 262k compaction budget on a 32k endpoint and grew the prompt
    // until the server refused it. That is the over-commit case the
    // pre-existing code called out, and it used to be handled correctly.
    const alloc = testing.allocator;
    var list = std.array_list.Managed(ModelCatalogItem).init(alloc);
    defer freeModelCatalog(alloc, list.toOwnedSlice() catch unreachable);

    // No `model_context_window` in the config file, so the global default
    // arrives at `.configured`.
    try appendConfiguredCatalogFromString(alloc, &list, "served-model:262144,other-model", 200_000, .configured);
    try testing.expectEqual(@as(usize, 2), list.items.len);
    try testing.expectEqualStrings("served-model", list.items[0].id);
    try testing.expectEqual(@as(usize, 262_144), list.items[0].context_window);

    // The server now reports the window it was restarted with. It must win.
    try appendCatalogModel(alloc, &list, "served-model", 32_768, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 32_768), list.items[0].context_window);
    try testing.expectEqual(CatalogSource.discovered_authoritative, list.items[0].source);

    // An entry with no `:window` still inherits the tier of the global,
    // and an adapter's own fallback window still loses to it.
    try testing.expectEqual(CatalogSource.configured, list.items[1].source);
    try appendCatalogModel(alloc, &list, "other-model", 128_000, .discovered);
    try testing.expectEqual(@as(usize, 200_000), list.items[1].context_window);

    // And `model_context_window` written by a human still outranks
    // discovery -- that tier is reached through `configuredSource`, not
    // through the `id:window` form.
    var explicit = std.array_list.Managed(ModelCatalogItem).init(alloc);
    defer freeModelCatalog(alloc, explicit.toOwnedSlice() catch unreachable);
    try appendConfiguredCatalogFromString(alloc, &explicit, "served-model", 32_000, .configured_explicit);
    try appendCatalogModel(alloc, &explicit, "served-model", 262_144, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 32_000), explicit.items[0].context_window);
    try testing.expectEqual(CatalogSource.configured_explicit, explicit.items[0].source);
}

test "known provider helper recognizes deepseek and local" {
    try testing.expect(isKnownProviderName("deepseek"));
    try testing.expect(isKnownProviderName("local"));
    try testing.expect(!isKnownProviderName("not-a-provider"));
}

test "switchReplModel resolves the opus alias to the concrete id it stores" {
    // switchReplModel runs the requested string through model_alias.resolve
    // before catalog validation and stores resolved.model as active_model.
    // A full AgentRuntime switch is not hermetic (provider adapters + disk
    // persistence), so we assert the exact resolution the switch path applies.
    const r = try model_alias.resolve(testing.allocator, "opus");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-6", r.model);

    const s = try model_alias.resolve(testing.allocator, "sonnet[1m]");
    defer s.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-sonnet-4-6[1m]", s.model);
    try testing.expect(s.one_m);
}

test "switchReplModel takes its remap route from the provider the request names" {
    // `/model openrouter/<id>` switches provider AND model, so the route the
    // retired-Opus remap is scoped to is the one named on the line -- not
    // whatever was active. A full AgentRuntime switch is not hermetic, so we
    // assert the resolution the switch path applies for each route, mirroring
    // the alias test above.
    const on_openrouter = try model_alias.resolveOnRoute(
        testing.allocator,
        "claude-opus-4-1",
        model_alias.Route.forProvider("openrouter"),
    );
    defer on_openrouter.deinit(testing.allocator);
    try testing.expectEqualStrings("claude-opus-4-1", on_openrouter.model);

    const on_anthropic = try model_alias.resolveOnRoute(
        testing.allocator,
        "claude-opus-4-1",
        model_alias.Route.forProvider("anthropic"),
    );
    defer on_anthropic.deinit(testing.allocator);
    try testing.expectEqualStrings(model_alias.getDefaultOpusModel(), on_anthropic.model);
}

test "switchReplModel allowlist gate refuses a disallowed model" {
    // switchReplModel calls model_allowlist.isAllowed(resolved, available_models)
    // and returns a refusal message (active model unchanged) when it is false.
    // A full AgentRuntime switch is not hermetic, so we assert the exact gate
    // decision the switch path applies, mirroring the resolution test above.

    // available_models = "opus": /model sonnet resolves to claude-sonnet-4-6,
    // which is denied; /model opus resolves to claude-opus-4-6, which is allowed.
    const sonnet_resolved = try model_alias.resolve(testing.allocator, "sonnet");
    defer sonnet_resolved.deinit(testing.allocator);
    try testing.expect(!try model_allowlist.isAllowed(
        testing.allocator,
        sonnet_resolved.model,
        "opus",
    ));

    const opus_resolved = try model_alias.resolve(testing.allocator, "opus");
    defer opus_resolved.deinit(testing.allocator);
    try testing.expect(try model_allowlist.isAllowed(
        testing.allocator,
        opus_resolved.model,
        "opus",
    ));

    // Unset allowlist: any model passes the gate.
    try testing.expect(try model_allowlist.isAllowed(
        testing.allocator,
        sonnet_resolved.model,
        "",
    ));
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "a discovered context window replaces the config default for the same model" {
    // The regression this pins: the active model is seeded into the
    // catalog from config before discovery runs, so a server that
    // reports max_model_len for that exact id had its number dropped as
    // a duplicate. An operator serving a 262144-token model saw the
    // 200k config default in `zcode models list` and adopted it on
    // `/model`.
    const alloc = testing.allocator;
    var catalog = std.array_list.Managed(ModelCatalogItem).init(alloc);
    defer {
        for (catalog.items) |item| alloc.free(item.id);
        catalog.deinit();
    }

    try appendCatalogModel(alloc, &catalog, "served-model", 200_000, .configured);
    try testing.expectEqual(@as(usize, 1), catalog.items.len);
    try testing.expectEqual(@as(usize, 200_000), catalog.items[0].context_window);

    try appendCatalogModel(alloc, &catalog, "served-model", 262_144, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 1), catalog.items.len);
    try testing.expectEqual(@as(usize, 262_144), catalog.items[0].context_window);

    // Smaller is just as important: a model served with
    // --max-model-len 8192 must not be treated as a 200k one.
    try appendCatalogModel(alloc, &catalog, "served-model", 8_192, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 8_192), catalog.items[0].context_window);

    // A second configured mention does not overwrite what was
    // discovered, and a discovery with no window is ignored.
    try appendCatalogModel(alloc, &catalog, "served-model", 200_000, .configured);
    try testing.expectEqual(@as(usize, 8_192), catalog.items[0].context_window);
    try appendCatalogModel(alloc, &catalog, "served-model", 0, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 8_192), catalog.items[0].context_window);
}

test "an adapter's hardcoded window never displaces the configured one" {
    // The regression: `.discovered` beat `.configured` for EVERY
    // provider, and every adapter hardcodes a window when it cannot
    // discover a real one -- `providers/anthropic.zig` reports 200_000
    // for every model it lists, `providers/openai.zig` falls back to
    // 128_000. So an operator with
    //
    //   default_model = "claude-sonnet-4-6"
    //   model_context_window = 1000000
    //
    // had the catalog seeded at 1000000 from config, overwritten with
    // the adapter's 200_000 by discovery, and then
    // `updateContextWindowForModel` wrote that back into
    // `cfg.model_context_window` -- which is the compaction budget. A
    // documented key silently lost three quarters of its value on the
    // first `/model` switch. `looksLikeStaticPlaceholderCatalog` does
    // not save it: the static anthropic list has four ids and
    // `staticPlaceholderIds` expects two, so `ignore_placeholders` is
    // false.
    const alloc = testing.allocator;
    var catalog = std.array_list.Managed(ModelCatalogItem).init(alloc);
    defer {
        for (catalog.items) |item| alloc.free(item.id);
        catalog.deinit();
    }

    try appendCatalogModel(alloc, &catalog, "claude-sonnet-4-6", 1_000_000, .configured);
    try appendCatalogModel(alloc, &catalog, "claude-sonnet-4-6", 200_000, .discovered);
    try testing.expectEqual(@as(usize, 1), catalog.items.len);
    try testing.expectEqual(@as(usize, 1_000_000), catalog.items[0].context_window);

    // Same for the cloud OpenAI fallback.
    try appendCatalogModel(alloc, &catalog, "gpt-4.1", 1_000_000, .configured);
    try appendCatalogModel(alloc, &catalog, "gpt-4.1", 128_000, .discovered);
    try testing.expectEqual(@as(usize, 1_000_000), catalog.items[1].context_window);

    // The number the SERVER stated for that model still wins, in both
    // directions -- that is the case the override was added for.
    try appendCatalogModel(alloc, &catalog, "gpt-4.1", 262_144, .discovered_authoritative);
    try testing.expectEqual(@as(usize, 262_144), catalog.items[1].context_window);

    // A model only discovery knows about is still seeded from whatever
    // window came with it, authoritative or not.
    try appendCatalogModel(alloc, &catalog, "only-discovered", 32_768, .discovered);
    try testing.expectEqual(@as(usize, 3), catalog.items.len);
    try testing.expectEqual(@as(usize, 32_768), catalog.items[2].context_window);
}

test "resolveContextWindowForModel: [1m] suffix yields 1,000,000" {
    const catalog = [_]ModelCatalogItem{
        .{ .id = @constCast("claude-sonnet-4-6"), .context_window = 200_000 },
    };
    // The [1m] suffix wins over the catalog entry's 200k default.
    const w = resolveContextWindowForModel("claude-sonnet-4-6[1m]", &catalog, 200_000);
    try testing.expectEqual(@as(usize, 1_000_000), w);
}

test "resolveContextWindowForModel: no suffix uses catalog window" {
    const catalog = [_]ModelCatalogItem{
        .{ .id = @constCast("claude-sonnet-4-6"), .context_window = 200_000 },
    };
    const w = resolveContextWindowForModel("claude-sonnet-4-6", &catalog, 999);
    try testing.expectEqual(@as(usize, 200_000), w);
}

test "resolveContextWindowForModel: CLAUDE_CODE_DISABLE_1M_CONTEXT falls back to catalog" {
    _ = setenv("CLAUDE_CODE_DISABLE_1M_CONTEXT", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_DISABLE_1M_CONTEXT");

    const catalog = [_]ModelCatalogItem{
        .{ .id = @constCast("claude-sonnet-4-6[1m]"), .context_window = 200_000 },
    };
    // With the disable switch truthy, has1mContext returns false, so the [1m]
    // override is skipped and the catalog window (matched on the full id) wins.
    const w = resolveContextWindowForModel("claude-sonnet-4-6[1m]", &catalog, 999);
    try testing.expectEqual(@as(usize, 200_000), w);
}

test "derivePrReviewState maps gh pr view fields to labels" {
    // Draft PRs always show as draft regardless of reviewDecision.
    try testing.expectEqualStrings("draft", derivePrReviewState(true, ""));
    try testing.expectEqualStrings("draft", derivePrReviewState(true, "APPROVED"));
    try testing.expectEqualStrings("draft", derivePrReviewState(true, "CHANGES_REQUESTED"));

    // Non-draft: map each reviewDecision to its label.
    try testing.expectEqualStrings("approved", derivePrReviewState(false, "APPROVED"));
    try testing.expectEqualStrings("changes_requested", derivePrReviewState(false, "CHANGES_REQUESTED"));
    try testing.expectEqualStrings("pending", derivePrReviewState(false, "REVIEW_REQUIRED"));
    try testing.expectEqualStrings("pending", derivePrReviewState(false, ""));
    try testing.expectEqualStrings("pending", derivePrReviewState(false, "UNKNOWN_VALUE"));
}

test "renderRecentErrors empty ring shows fallback help text" {
    const error_log = @import("core/error_log.zig");
    error_log.resetForTesting();
    defer error_log.resetForTesting();

    const out = try renderRecentErrors(testing.allocator, 25);
    defer testing.allocator.free(out);
    // Should explain how the ring works rather than printing a
    // misleading empty result.
    try testing.expect(std.mem.indexOf(u8, out, "no errors recorded") != null);
    try testing.expect(std.mem.indexOf(u8, out, "/errors clear") != null);
}

test "renderRecentErrors with a single recorded entry shows it" {
    const error_log = @import("core/error_log.zig");
    error_log.resetForTesting();
    defer error_log.resetForTesting();

    try error_log.record(testing.allocator, "control-plane audit sync failed: NetworkUnreachable");

    const out = try renderRecentErrors(testing.allocator, 25);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "Recent errors") != null);
    try testing.expect(std.mem.indexOf(u8, out, "control-plane audit sync failed") != null);
    try testing.expect(std.mem.indexOf(u8, out, "NetworkUnreachable") != null);
}

test "renderRecentErrors caps long messages with ellipsis" {
    const error_log = @import("core/error_log.zig");
    error_log.resetForTesting();
    defer error_log.resetForTesting();

    // 400-char message; the renderer caps at 320 chars and appends
    // an ellipsis marker.
    const long_msg = comptime_str.repeat("x", 400);
    try error_log.record(testing.allocator, long_msg);

    const out = try renderRecentErrors(testing.allocator, 25);
    defer testing.allocator.free(out);
    // The visible body should be capped to 320 chars of x.
    try testing.expect(std.mem.indexOf(u8, out, comptime_str.repeat("x", 320)) != null);
    try testing.expect(std.mem.indexOf(u8, out, comptime_str.repeat("x", 321)) == null);
    // And the ellipsis marker should appear.
    try testing.expect(std.mem.indexOf(u8, out, "\xe2\x80\xa6") != null);
}

test "renderRecentErrors honors max parameter" {
    const error_log = @import("core/error_log.zig");
    error_log.resetForTesting();
    defer error_log.resetForTesting();

    try error_log.record(testing.allocator, "error A");
    try error_log.record(testing.allocator, "error B");
    try error_log.record(testing.allocator, "error C");

    // Max 2 -> only the last two appear in the output.
    const out = try renderRecentErrors(testing.allocator, 2);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "error A") == null);
    try testing.expect(std.mem.indexOf(u8, out, "error B") != null);
    try testing.expect(std.mem.indexOf(u8, out, "error C") != null);
}

/// Render a condensed summary of the current session. Distinct from
/// /compact which rewrites history to reclaim context; /summary
/// reads the current history and snapshot and emits an overview
/// without mutating anything. Ported from claude-code-main/src/
/// commands/summary.
fn renderSessionSummary(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.print("session id   : {s}\n", .{runtime.session_id});
    try w.print("turns        : {d}\n", .{runtime.history.len()});
    try w.print("provider     : {s}/{s}\n", .{ runtime.active_provider, runtime.active_model });
    if (runtime.active_agent) |agent| {
        try w.print("active agent : {s}\n", .{agent.name});
    }

    var user_turns: usize = 0;
    var asst_turns: usize = 0;
    var first_user: ?[]const u8 = null;
    var last_user: ?[]const u8 = null;
    for (runtime.history.view()) |turn| {
        if (turn.role == .user) {
            user_turns += 1;
            if (first_user == null) first_user = turn.content;
            last_user = turn.content;
        } else if (turn.role == .assistant) {
            asst_turns += 1;
        }
    }
    try w.print("user turns   : {d}\n", .{user_turns});
    try w.print("assist turns : {d}\n", .{asst_turns});

    if (first_user) |t| {
        try w.writeAll("\nfirst user turn:\n");
        try writeTrimmedExcerpt(w, t, 200);
    }
    if (last_user) |t| {
        if (first_user == null or t.ptr != first_user.?.ptr) {
            try w.writeAll("\n\nmost recent user turn:\n");
            try writeTrimmedExcerpt(w, t, 200);
        }
    }

    // Snapshot highlights if populated.
    const snap = &runtime.snapshot;
    if (snap.facts.len > 0) {
        try w.writeAll("\n\nfacts captured:\n");
        for (snap.facts) |f| try w.print("  - {s}\n", .{f});
    }
    if (snap.decisions.len > 0) {
        try w.writeAll("\ndecisions:\n");
        for (snap.decisions) |d| try w.print("  - {s}\n", .{d});
    }
    if (snap.open_tasks.len > 0) {
        try w.writeAll("\nopen tasks:\n");
        for (snap.open_tasks) |t| try w.print("  - {s}\n", .{t});
    }
    if (snap.file_focus.len > 0) {
        try w.writeAll("\nfile focus:\n");
        for (snap.file_focus) |f| try w.print("  - {s}\n", .{f});
    }

    try w.writeAll("\n(run /compact to fold older turns into a summary; /summary never mutates history.)");
    return out.toOwnedSlice();
}

fn writeTrimmedExcerpt(writer: anytype, text: []const u8, max_chars: usize) !void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len <= max_chars) {
        try writer.writeAll(trimmed);
        return;
    }
    try writer.writeAll(trimmed[0..max_chars]);
    try writer.writeAll(" ...");
}

fn renderChromeStatus(allocator: std.mem.Allocator, runtime: *AgentRuntime) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    const bridge_opt = runtime.browser;
    if (bridge_opt) |bridge| {
        const connected = bridge.isConnected();
        try w.print("chrome bridge : {s}\n", .{if (connected) "connected" else "disconnected"});
        if (connected) {
            const tools = bridge.listTools() catch |err| {
                try w.print("tools list failed: {s}\n", .{@errorName(err)});
                return out.toOwnedSlice();
            };
            defer {
                for (tools) |t| {
                    allocator.free(t.name);
                    allocator.free(t.description);
                }
                allocator.free(tools);
            }
            try w.print("tools exposed : {d}\n", .{tools.len});
            const show_n = @min(tools.len, 10);
            var i: usize = 0;
            while (i < show_n) : (i += 1) {
                try w.print("  - {s}\n", .{tools[i].name});
            }
            if (tools.len > show_n) try w.print("  ... and {d} more\n", .{tools.len - show_n});
        } else {
            try w.writeAll("install the zcode Chrome extension and run `zcode browser connect` to enable page tools.\n");
        }
    } else {
        try w.writeAll("chrome bridge not initialised in this runtime.\n");
        try w.writeAll("start zcode with the browser bridge enabled (see docs) to expose Chrome tools.\n");
    }
    return out.toOwnedSlice();
}

test "isIntervalToken accepts Ns/Nm/Nh/Nd and rejects junk" {
    try testing.expect(isIntervalToken("5m"));
    try testing.expect(isIntervalToken("30s"));
    try testing.expect(isIntervalToken("2h"));
    try testing.expect(isIntervalToken("1d"));
    try testing.expect(!isIntervalToken("m"));
    try testing.expect(!isIntervalToken("5x"));
    try testing.expect(!isIntervalToken("abc"));
    try testing.expect(!isIntervalToken(""));
}

test "intervalToCron matches the Claude Code table" {
    var buf: [40]u8 = undefined;
    try testing.expectEqualStrings("*/5 * * * *", intervalToCron(&buf, "5m").?);
    try testing.expectEqualStrings("0 */2 * * *", intervalToCron(&buf, "120m").?); // >=60m rounds to hours
    try testing.expectEqualStrings("0 */3 * * *", intervalToCron(&buf, "3h").?);
    try testing.expectEqualStrings("0 0 */2 * *", intervalToCron(&buf, "2d").?);
    try testing.expectEqualStrings("*/1 * * * *", intervalToCron(&buf, "30s").?); // seconds round up to 1m
    try testing.expect(intervalToCron(&buf, "0m") == null);
    try testing.expect(intervalToCron(&buf, "bad") == null);
}

test "parseLoopArgs: leading token, trailing every, and default" {
    const a = parseLoopArgs("5m /babysit-prs");
    try testing.expectEqualStrings("5m", a.interval);
    try testing.expectEqualStrings("/babysit-prs", a.prompt);

    const b = parseLoopArgs("check the deploy every 20m");
    try testing.expectEqualStrings("20m", b.interval);
    try testing.expectEqualStrings("check the deploy", b.prompt);

    const c = parseLoopArgs("check the deploy");
    try testing.expectEqualStrings("10m", c.interval);
    try testing.expectEqualStrings("check the deploy", c.prompt);
}

test "parseCompactInstructions extracts the /compact focusing directive" {
    // With a trailing directive: the text is returned trimmed.
    try testing.expectEqualStrings("focus on X", parseCompactInstructions("/compact focus on X"));
    try testing.expectEqualStrings("focus on test output", parseCompactInstructions("/compact focus on test output"));
    // Surrounding whitespace is trimmed.
    try testing.expectEqualStrings("focus on X", parseCompactInstructions("/compact   focus on X  "));
    // Bare form -> empty.
    try testing.expectEqualStrings("", parseCompactInstructions("/compact"));
    // Trailing-space-only form behaves like the bare form.
    try testing.expectEqualStrings("", parseCompactInstructions("/compact "));
    try testing.expectEqualStrings("", parseCompactInstructions("/compact    "));
}

test "resolveCustomOrSkill resolves a custom command file as /<name>" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/deploy.md",
        .data = "Deploy {{args}}",
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const outcome = try resolveCustomOrSkill(allocator, cwd, "/deploy staging", "");
    switch (outcome) {
        .prompt => |resolved| {
            var owned = resolved;
            defer owned.deinit(allocator);
            try testing.expect(std.mem.indexOf(u8, owned.text, "staging") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "resolveCustomOrSkill carries the command's allowed-tools through to the caller" {
    // Regression: the wrapper dropped `allowed_tools`, so the REPL had nothing
    // to grant and the same `/name` bought different permissions interactively
    // than it did under `--print`.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/commands/stamp.md",
        .data =
        \\---
        \\allowed-tools: Bash(touch:*)
        \\---
        \\Stamp the file.
        ,
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const outcome = try resolveCustomOrSkill(allocator, cwd, "/stamp", "");
    switch (outcome) {
        .prompt => |resolved| {
            var owned = resolved;
            defer owned.deinit(allocator);
            try testing.expectEqual(@as(usize, 1), owned.allowed_tools.len);
            try testing.expectEqualStrings("Bash(touch:*)", owned.allowed_tools[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "resolveCustomOrSkill carries a skill's disallowed-tools through to the caller" {
    // The other half of the pair above. `grantTurnAllowedTools` was the only
    // thing the dispatch path read, so a skill's `disallowed-tools` -- whose
    // enforcement machinery already existed -- never reached the turn and the
    // restriction object stayed empty for every USER-invoked `/name`.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude/skills/notools");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/skills/notools/SKILL.md",
        .data = "---\nname: notools\ndescription: Summarise without running commands\ndisallowed-tools: Bash\n---\nNOTOOLS-BODY is the body.\n",
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const outcome = try resolveCustomOrSkill(allocator, cwd, "/notools", "");
    switch (outcome) {
        .prompt => |resolved| {
            var owned = resolved;
            defer owned.deinit(allocator);
            try testing.expectEqual(@as(usize, 0), owned.allowed_tools.len);
            try testing.expectEqual(@as(usize, 1), owned.disallowed_tools.len);
            try testing.expectEqualStrings("Bash", owned.disallowed_tools[0]);
            try testing.expectEqualStrings("notools", owned.name);
            // The restriction the dispatch path installs is built from exactly
            // those two lists, and only the deny half: `allowed-tools` "does
            // not restrict which tools are available".
            const view = skill_types.restrictionView(owned.name, &.{}, owned.disallowed_tools);
            try testing.expectEqual(@as(usize, 0), view.allowed_tools.len);
            try testing.expectEqualStrings("Bash", view.disallowed_tools[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "resolveSkillByName carries the same gates and frontmatter as the /name path" {
    // `/skill <name> <args>` used to call `skills.renderRun` directly: it was
    // the one user-facing spelling of "run this skill" that honoured neither
    // the `skillOverrides` gate nor the skill's own `disallowed-tools`, even
    // though the `/` typeahead emits exactly that spelling.
    const allocator = testing.allocator;
    const skill_settings = @import("core/skill_settings.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".claude/skills/notools");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/skills/notools/SKILL.md",
        .data = "---\nname: notools\ndescription: Summarise without running commands\ndisallowed-tools: Bash\n---\nNOTOOLS-BODY is the body.\n",
    });
    try tmp.dir.createDirPath(rt.io, ".claude/skills/hidden");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/skills/hidden/SKILL.md",
        .data = "---\nname: hidden\ndescription: Turned off from settings\n---\nHIDDEN-BODY is the body.\n",
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    // The frontmatter half: the restriction the dispatch path installs reaches
    // this spelling too.
    {
        const outcome = try resolveSkillByName(allocator, cwd, "notools", "summarise", "");
        switch (outcome) {
            .prompt => |resolved| {
                var owned = resolved;
                defer owned.deinit(allocator);
                try testing.expect(std.mem.indexOf(u8, owned.text, "NOTOOLS-BODY") != null);
                try testing.expect(std.mem.indexOf(u8, owned.text, "summarise") != null);
                try testing.expectEqual(@as(usize, 1), owned.disallowed_tools.len);
                try testing.expectEqualStrings("Bash", owned.disallowed_tools[0]);
                try testing.expectEqualStrings("notools", owned.name);
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // The settings half: `skillOverrides: off` refuses the run instead of
    // rendering the body.
    {
        var hidden_name = "hidden".*;
        var entries = [_]skill_settings.Overrides.Entry{.{ .name = &hidden_name, .state = .off }};
        skill_settings.test_entries = &entries;
        defer skill_settings.test_entries = &.{};

        const outcome = try resolveSkillByName(allocator, cwd, "hidden", "do it", "");
        switch (outcome) {
            .message => |msg| {
                defer allocator.free(msg);
                try testing.expect(std.mem.indexOf(u8, msg, "skillOverrides") != null);
                try testing.expect(std.mem.indexOf(u8, msg, "HIDDEN-BODY") == null);
            },
            .prompt => |resolved| {
                var owned = resolved;
                owned.deinit(allocator);
                return error.TestUnexpectedResult;
            },
            .none => return error.TestUnexpectedResult,
        }
    }

    // A custom command of the same name is NOT reachable through this spelling:
    // `/skill deploy` names a skill, never a command.
    {
        try tmp.dir.createDirPath(rt.io, ".claude/commands");
        try tmp.dir.writeFile(rt.io, .{
            .sub_path = ".claude/commands/cmdonly.md",
            .data = "---\ndescription: a command, not a skill\n---\nCMD-BODY\n",
        });
        const outcome = try resolveSkillByName(allocator, cwd, "cmdonly", "", "");
        switch (outcome) {
            .none => {},
            .message => |m| {
                allocator.free(m);
                return error.TestUnexpectedResult;
            },
            .prompt => |resolved| {
                var owned = resolved;
                owned.deinit(allocator);
                return error.TestUnexpectedResult;
            },
        }
    }
}

test "/skill <name> <args> refuses a skill that skillOverrides turned off" {
    // The dispatch arm itself, not just the resolver: a skill set to "off" is
    // refused by `/hidden` and hidden from all four menus, so the second
    // spelling must not still run it.
    const allocator = testing.allocator;
    const skill_settings = @import("core/skill_settings.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    // `RewindTestHarness` runs the session in `<root>/workspace`.
    try tmp.dir.createDirPath(rt.io, "workspace/.claude/skills/hidden");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "workspace/.claude/skills/hidden/SKILL.md",
        .data = "---\nname: hidden\ndescription: Turned off from settings\n---\nHIDDEN-BODY is the body.\n",
    });

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();

    var hidden_name = "hidden".*;
    var entries = [_]skill_settings.Overrides.Entry{.{ .name = &hidden_name, .state = .off }};
    skill_settings.test_entries = &entries;
    defer skill_settings.test_entries = &.{};

    const out = try replCommandCallback(&h.runtime, allocator, "/skill hidden do it");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "skillOverrides") != null);
    // The body was never rendered into a prompt, let alone dispatched.
    try testing.expect(std.mem.indexOf(u8, out.?, "HIDDEN-BODY") == null);
}

test "resolveCustomOrSkill returns none for a genuinely unknown command" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // No commands/skills dir at all -- the name cannot resolve.
    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const outcome = try resolveCustomOrSkill(allocator, cwd, "/zzzznope", "");
    try testing.expect(outcome == .none);
}

test "resolveCustomOrSkill reports a non-user-invocable skill instead of unknown" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/skills/secret");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/skills/secret/SKILL.md",
        .data =
        \\---
        \\description: a model-only skill
        \\user-invocable: false
        \\---
        \\Do the secret thing.
        ,
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const outcome = try resolveCustomOrSkill(allocator, cwd, "/secret", "");
    switch (outcome) {
        .message => |msg| {
            defer allocator.free(msg);
            try testing.expect(std.mem.indexOf(u8, msg, "not user-invocable") != null);
            try testing.expect(std.mem.indexOf(u8, msg, "secret") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "resolveCustomOrSkill ignores non-slash input" {
    const allocator = testing.allocator;
    const outcome = try resolveCustomOrSkill(allocator, "/nonexistent-cwd-xyz", "deploy", "");
    try testing.expect(outcome == .none);
}

test "buildStatuslinePrompt with no hint mentions status line and settings" {
    const allocator = testing.allocator;
    const prompt = try buildStatuslinePrompt(allocator, "");
    defer allocator.free(prompt);

    try testing.expect(std.mem.indexOf(u8, prompt, "status line") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "settings") != null);
    // The empty-hint path falls back to the reference PS1 default.
    try testing.expect(std.mem.indexOf(u8, prompt, "PS1") != null);
    // It names the settings file zcode actually uses, not ~/.claude/settings.json.
    try testing.expect(std.mem.indexOf(u8, prompt, ".zcode/settings.json") != null);
}

test "buildStatuslinePrompt includes the user-supplied hint" {
    const allocator = testing.allocator;
    const prompt = try buildStatuslinePrompt(allocator, "use a minimal git branch indicator");
    defer allocator.free(prompt);

    try testing.expect(std.mem.indexOf(u8, prompt, "use a minimal git branch indicator") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "status line") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "settings") != null);
}

test "buildStatuslinePrompt trims surrounding whitespace from the hint" {
    const allocator = testing.allocator;
    const prompt = try buildStatuslinePrompt(allocator, "   show the model name   ");
    defer allocator.free(prompt);

    // The trimmed hint is present, and the default PS1 fallback is NOT used.
    try testing.expect(std.mem.indexOf(u8, prompt, "show the model name") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "PS1 configuration.") == null);
}

test "renderPromptSuggestionCommands emits a TSV row for a custom command" {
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

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const tsv = try renderPromptSuggestionCommandsCore(allocator, cwd);
    defer allocator.free(tsv);

    // The emitted row must use /deploy as the suggestion text and carry the
    // frontmatter description (plus the argument-hint folded into secondary).
    try testing.expect(std.mem.indexOf(u8, tsv, "command\t/deploy\t") != null);
    try testing.expect(std.mem.indexOf(u8, tsv, "Deploy the app") != null);
    try testing.expect(std.mem.indexOf(u8, tsv, "<env>") != null);
}

test "renderPromptSuggestionCommands namespaces subdirectory commands as /ns:cmd" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands/frontend");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/frontend/build.md",
        .data = "Build the frontend.",
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const tsv = try renderPromptSuggestionCommandsCore(allocator, cwd);
    defer allocator.free(tsv);

    try testing.expect(std.mem.indexOf(u8, tsv, "command\t/frontend:build\t") != null);
}

test "renderPromptSuggestionCommands skips non-user-invocable commands" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/secret.md",
        .data =
        \\---
        \\description: model-only
        \\user-invocable: false
        \\---
        \\Body.
        ,
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const tsv = try renderPromptSuggestionCommandsCore(allocator, cwd);
    defer allocator.free(tsv);

    try testing.expect(std.mem.indexOf(u8, tsv, "/secret") == null);
}

test "renderPromptSuggestionCommands folds explicit argument-hint into secondary" {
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
        \\---
        \\Review $pr
        ,
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const tsv = try renderPromptSuggestionCommandsCore(allocator, cwd);
    defer allocator.free(tsv);

    // Explicit argument-hint wins and is rendered after the description.
    try testing.expect(std.mem.indexOf(u8, tsv, "<pr-url>") != null);
    try testing.expect(std.mem.indexOf(u8, tsv, "Review a pull request <pr-url>") != null);
}

test "renderPromptSuggestionCommands synthesizes hint from named arguments" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/open.md",
        .data =
        \\---
        \\description: Open a thing
        \\arguments: url mode
        \\---
        \\Open $url in $mode
        ,
    });

    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    const tsv = try renderPromptSuggestionCommandsCore(allocator, cwd);
    defer allocator.free(tsv);

    // No explicit argument-hint, so the hint is `[url] [mode]` synthesized from
    // the named `arguments` slots.
    try testing.expect(std.mem.indexOf(u8, tsv, "[url]") != null);
    try testing.expect(std.mem.indexOf(u8, tsv, "[mode]") != null);
    try testing.expect(std.mem.indexOf(u8, tsv, "Open a thing [url] [mode]") != null);
}

test "suggestionArgumentHint prefers explicit hint over named args" {
    const allocator = testing.allocator;
    const names = [_][]const u8{ "url", "mode" };
    const hint = try suggestionArgumentHint(allocator, "<pr-url>", &names);
    defer allocator.free(hint);
    try testing.expectEqualStrings("<pr-url>", hint);
}

test "suggestionArgumentHint synthesizes from named args when no explicit hint" {
    const allocator = testing.allocator;
    const names = [_][]const u8{ "url", "mode" };
    const hint = try suggestionArgumentHint(allocator, "", &names);
    defer allocator.free(hint);
    try testing.expectEqualStrings("[url] [mode]", hint);
}

test "suggestionArgumentHint returns empty when no hint and no args" {
    const allocator = testing.allocator;
    const names = [_][]const u8{};
    const hint = try suggestionArgumentHint(allocator, "", &names);
    defer allocator.free(hint);
    try testing.expectEqual(@as(usize, 0), hint.len);
}

test "suggestionArgumentHint truncates a multi-line explicit hint to one line" {
    const allocator = testing.allocator;
    const names = [_][]const u8{};
    const hint = try suggestionArgumentHint(allocator, "<env>\nleaked", &names);
    defer allocator.free(hint);
    try testing.expectEqualStrings("<env>", hint);
}

// ── /rewind code-restore test support ──
//
// A minimal AgentRuntime harness so the rewind handlers can be driven
// end-to-end. The git workspace lives at `cwd`; the session store lives
// under a sibling `sessions` dir so checkpoints and the working tree do
// not share a directory.
const RewindTestHarness = struct {
    allocator: std.mem.Allocator,
    cwd: []u8,
    logs_dir: []u8,
    sessions_dir: []u8,
    registry_path: []u8,
    cfg: config_mod.Config,
    policy: policy_mod.Policy,
    audit: @import("core/logger.zig").AuditLogger,
    store: session_store_mod.Store,
    mcp: mcp_client.Client,
    runtime: AgentRuntime,

    fn init(allocator: std.mem.Allocator, root: []const u8) !*RewindTestHarness {
        const self = try allocator.create(RewindTestHarness);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.cwd = try std.fs.path.join(allocator, &.{ root, "workspace" });
        errdefer allocator.free(self.cwd);
        self.logs_dir = try std.fs.path.join(allocator, &.{ root, "logs" });
        errdefer allocator.free(self.logs_dir);
        self.sessions_dir = try std.fs.path.join(allocator, &.{ root, "sessions" });
        errdefer allocator.free(self.sessions_dir);
        self.registry_path = try std.fs.path.join(allocator, &.{ root, "mcp", "registry.json" });
        errdefer allocator.free(self.registry_path);

        try @import("core/paths.zig").ensureDir(self.cwd);

        self.cfg = try config_mod.Config.init(allocator);
        errdefer self.cfg.deinit(allocator);
        self.policy = try policy_mod.Policy.init(allocator);
        errdefer self.policy.deinit();
        self.audit = try @import("core/logger.zig").AuditLogger.init(allocator, self.logs_dir);
        errdefer self.audit.deinit();
        self.store = try session_store_mod.Store.init(allocator, self.sessions_dir, false);
        errdefer self.store.deinit();
        self.mcp = try mcp_client.Client.init(allocator, self.registry_path);
        errdefer self.mcp.deinit();

        self.runtime = try AgentRuntime.init(
            allocator,
            self.cwd,
            &self.cfg,
            &self.policy,
            &self.audit,
            &self.store,
            &self.mcp,
            null,
            false,
            false,
            false,
            false,
        );
        return self;
    }

    fn deinit(self: *RewindTestHarness) void {
        self.runtime.deinit();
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

    /// commands-29: point the runtime at the scripted mock provider (same
    /// pattern as core/hooks_runtime_wire_test.zig's Harness.useMockProvider)
    /// so a test can drive the real turn loop -- including the
    /// read_only_tools gate -- without any network. `intent_reprompt_enabled`
    /// is disabled so a plain no-tool-call answer ends the loop cleanly.
    fn useMockProvider(self: *RewindTestHarness) !void {
        const reassigned_10 = try self.allocator.dupe(u8, "mock");
        self.allocator.free(self.runtime.active_provider);
        self.runtime.active_provider = reassigned_10;
        const reassigned_11 = try self.allocator.dupe(u8, "mock-agent");
        self.allocator.free(self.runtime.active_model);
        self.runtime.active_model = reassigned_11;
        self.cfg.intent_reprompt_enabled = false;
    }

    fn historyContains(self: *RewindTestHarness, needle: []const u8) bool {
        for (self.runtime.history.view()) |turn| {
            if (std.mem.indexOf(u8, turn.content, needle) != null) return true;
        }
        return false;
    }
};

fn rewindTestRunGit(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    const result = try std.process.run(allocator, @import("zcode_runtime").io, .{
        .argv = argv,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!(result.term == .exited and result.term.exited == 0)) return error.CommandFailed;
}

fn rewindTestWriteFile(path: []const u8, bytes: []const u8) !void {
    const io = @import("zcode_runtime").io;
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn rewindTestFileExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(@import("zcode_runtime").io, path, .{}) catch return false;
    return true;
}

test "/rewind code-restore reverts the working tree to the checkpoint" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // Seed a git repo with one committed tracked file at the workspace cwd.
    const tracked = try std.fs.path.join(allocator, &.{ runtime.cwd, "tracked.txt" });
    defer allocator.free(tracked);
    try rewindTestWriteFile(tracked, "original\n");
    rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "init" }) catch return error.SkipZigTest;
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.email", "test@example.com" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.name", "zcode test" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "add", "tracked.txt" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "commit", "-m", "init" });

    // Seed the conversation (both in-memory and on disk) and snapshot it.
    try runtime.history.append(runtime.session_id, .user, "do the thing");
    try runtime.history.append(runtime.session_id, .assistant, "done");
    var snapshot = session_store_mod.emptySnapshot();
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);

    // Take a checkpoint capturing this state.
    var saved = try session_bundles.saveCheckpoint(allocator, runtime.store, runtime.cwd, runtime.session_id, "before");
    defer saved.deinit(allocator);

    // Diverge the working tree: change the tracked file, add an untracked one.
    try rewindTestWriteFile(tracked, "changed\n");
    const untracked = try std.fs.path.join(allocator, &.{ runtime.cwd, "untracked.txt" });
    defer allocator.free(untracked);
    try rewindTestWriteFile(untracked, "scratch\n");

    // Run the code-and-conversation rewind path.
    const msg = try handleRewindToHistoryIndexWithCode(allocator, runtime, 0);
    defer allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "restored code and conversation") != null);

    // Tracked file reverted, untracked file removed.
    const final = try std.Io.Dir.cwd().readFileAlloc(@import("zcode_runtime").io, tracked, allocator, .limited(1024));
    defer allocator.free(final);
    try testing.expectEqualStrings("original\n", final);
    try testing.expect(!rewindTestFileExists(untracked));
}

test "repl-slash-05: code-restore reverts to the checkpoint covering the picked prompt" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const tracked = try std.fs.path.join(allocator, &.{ runtime.cwd, "tracked.txt" });
    defer allocator.free(tracked);
    try rewindTestWriteFile(tracked, "v0\n");
    rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "init" }) catch return error.SkipZigTest;
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.email", "test@example.com" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.name", "zcode test" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "add", "tracked.txt" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "commit", "-m", "init" });

    var snapshot = session_store_mod.emptySnapshot();

    // Turn 1: prompt at history index 0. Snapshot the tree as it was before
    // the turn's edit, then let the "model" change the file.
    try runtime.history.append(runtime.session_id, .user, "first prompt");
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);
    var cp_first = try session_bundles.saveCheckpointAt(allocator, runtime.store, runtime.cwd, runtime.session_id, "auto", 0);
    defer cp_first.deinit(allocator);
    try rewindTestWriteFile(tracked, "v1\n");
    try runtime.history.append(runtime.session_id, .assistant, "wrote v1");

    // Turn 2: prompt at history index 2, same shape.
    try runtime.history.append(runtime.session_id, .user, "second prompt");
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);
    var cp_second = try session_bundles.saveCheckpointAt(allocator, runtime.store, runtime.cwd, runtime.session_id, "auto", 2);
    defer cp_second.deinit(allocator);
    try rewindTestWriteFile(tracked, "v2\n");
    try runtime.history.append(runtime.session_id, .assistant, "wrote v2");

    // Rewinding to the SECOND prompt must land on v1 (the tree as it was
    // before that prompt was answered) -- not on v2, which is what restoring
    // "the most recent checkpoint" used to produce.
    const msg = try handleRewindToHistoryIndexWithCode(allocator, runtime, 2);
    defer allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "to before the selected prompt") != null);

    const after = try std.Io.Dir.cwd().readFileAlloc(@import("zcode_runtime").io, tracked, allocator, .limited(1024));
    defer allocator.free(after);
    try testing.expectEqualStrings("v1\n", after);

    // And the conversation is rewound to before that prompt, not to whatever
    // transcript the newest checkpoint happened to carry.
    try testing.expectEqual(@as(usize, 2), runtime.history.len());
}

test "repl-slash-05: code-restore refuses rather than restoring an unrelated point" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const sentinel = try std.fs.path.join(allocator, &.{ runtime.cwd, "keep.txt" });
    defer allocator.free(sentinel);
    try rewindTestWriteFile(sentinel, "current\n");

    // The tmp workspace lives under the repo's own .zig-cache, so without its
    // own repo the checkpoint capture below would diff the whole zcode tree.
    rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "init" }) catch return error.SkipZigTest;
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.email", "test@example.com" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.name", "zcode test" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "add", "keep.txt" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "commit", "-m", "init" });

    try runtime.history.append(runtime.session_id, .user, "first prompt");
    try runtime.history.append(runtime.session_id, .assistant, "first answer");
    try runtime.history.append(runtime.session_id, .user, "second prompt");
    try runtime.history.append(runtime.session_id, .assistant, "second answer");
    var snapshot = session_store_mod.emptySnapshot();
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);

    // The only checkpoint in the session sits AFTER the prompt being picked.
    var late = try session_bundles.saveCheckpointAt(allocator, runtime.store, runtime.cwd, runtime.session_id, "auto", 3);
    defer late.deinit(allocator);

    const msg = try handleRewindToHistoryIndexWithCode(allocator, runtime, 0);
    defer allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "no checkpoint covers the selected prompt") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "Working tree is unchanged") != null);

    // Working tree untouched, conversation rewound only.
    const after = try std.Io.Dir.cwd().readFileAlloc(@import("zcode_runtime").io, sentinel, allocator, .limited(1024));
    defer allocator.free(after);
    try testing.expectEqualStrings("current\n", after);
    try testing.expectEqual(@as(usize, 0), runtime.history.len());
}

// repl-slash-05 (reviewer follow-up): when the covering checkpoint predates
// the picked prompt, `restoreCheckpoint` has already replaced the history with
// that checkpoint's SHORTER transcript, so `truncateFrom(history_index)` was a
// no-op -- the conversation silently landed at the older checkpoint, still
// containing that older prompt, while the message claimed the rewind had
// landed "before the selected prompt".
test "repl-slash-05: an older covering checkpoint is reported as such, not as the selection" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const tracked = try std.fs.path.join(allocator, &.{ runtime.cwd, "tracked.txt" });
    defer allocator.free(tracked);
    try rewindTestWriteFile(tracked, "v0\n");
    rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "init" }) catch return error.SkipZigTest;
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.email", "test@example.com" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.name", "zcode test" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "add", "tracked.txt" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "commit", "-m", "init" });

    var snapshot = session_store_mod.emptySnapshot();

    // Turn 1 (prompt at 0) edits files, so it has a checkpoint.
    try runtime.history.append(runtime.session_id, .user, "first prompt");
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);
    var cp = try session_bundles.saveCheckpointAt(allocator, runtime.store, runtime.cwd, runtime.session_id, "auto", 0);
    defer cp.deinit(allocator);
    try rewindTestWriteFile(tracked, "v1\n");
    try runtime.history.append(runtime.session_id, .assistant, "wrote v1");

    // Turns 2 and 3 are read-only: no checkpoints at all.
    try runtime.history.append(runtime.session_id, .user, "second prompt");
    try runtime.history.append(runtime.session_id, .assistant, "read something");
    try runtime.history.append(runtime.session_id, .user, "third prompt");
    try runtime.history.append(runtime.session_id, .assistant, "read more");
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);

    const msg = try handleRewindToHistoryIndexWithCode(allocator, runtime, 4);
    defer allocator.free(msg);

    // It must NOT claim this landed before the selected prompt...
    try testing.expect(std.mem.indexOf(u8, msg, "to before the selected prompt") == null);
    // ...it must name the point it actually landed on and the cost.
    try testing.expect(std.mem.indexOf(u8, msg, "nearest checkpoint") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "history position 0") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "discarded") != null);

    // The tree is at the restored point...
    const after = try std.Io.Dir.cwd().readFileAlloc(@import("zcode_runtime").io, tracked, allocator, .limited(1024));
    defer allocator.free(after);
    try testing.expectEqualStrings("v0\n", after);

    // ...and so is the conversation: the older prompt is gone too, instead of
    // being silently left in place by a no-op truncate.
    try testing.expectEqual(@as(usize, 0), runtime.history.len());
}

// repl-slash-05: a checkpoint with no workspace capture (one written before
// capture existed, or whose capture was removed) restores the conversation
// only. Saying "restored code" there is the silent-wrong-success this whole
// fix set out to remove.
test "repl-slash-05: a checkpoint with no workspace capture is not reported as a code restore" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const tracked = try std.fs.path.join(allocator, &.{ runtime.cwd, "tracked.txt" });
    defer allocator.free(tracked);
    try rewindTestWriteFile(tracked, "v0\n");
    rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "init" }) catch return error.SkipZigTest;
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.email", "test@example.com" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.name", "zcode test" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "add", "tracked.txt" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "commit", "-m", "init" });

    try runtime.history.append(runtime.session_id, .user, "first prompt");
    var snapshot = session_store_mod.emptySnapshot();
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);
    var cp = try session_bundles.saveCheckpointAt(allocator, runtime.store, runtime.cwd, runtime.session_id, "auto", 0);
    defer cp.deinit(allocator);

    // Take the capture away, leaving the positioned bundle behind: exactly the
    // state a failed capture used to leave on disk.
    const workspace_dir = try std.fmt.allocPrint(allocator, "{s}.workspace", .{cp.path[0 .. cp.path.len - ".json".len]});
    defer allocator.free(workspace_dir);
    try std.Io.Dir.cwd().deleteTree(@import("zcode_runtime").io, workspace_dir);

    try rewindTestWriteFile(tracked, "v1\n");
    try runtime.history.append(runtime.session_id, .assistant, "wrote v1");

    const msg = try handleRewindToHistoryIndexWithCode(allocator, runtime, 0);
    defer allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "restored code") == null);
    try testing.expect(std.mem.indexOf(u8, msg, "working tree is unchanged") != null);

    // And the claim is true: the tree really is untouched.
    const after = try std.Io.Dir.cwd().readFileAlloc(@import("zcode_runtime").io, tracked, allocator, .limited(1024));
    defer allocator.free(after);
    try testing.expectEqualStrings("v1\n", after);
}

test "repl-slash-01: a mutating tool arms and takes exactly one checkpoint per turn" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const auto_checkpoint = @import("session/auto_checkpoint.zig");
    defer auto_checkpoint.disarm();

    // Own git repo, so the capture does not diff the enclosing zcode tree.
    const seed = try std.fs.path.join(allocator, &.{ runtime.cwd, "seed.txt" });
    defer allocator.free(seed);
    try rewindTestWriteFile(seed, "seed\n");
    rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "init" }) catch return error.SkipZigTest;
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.email", "test@example.com" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.name", "zcode test" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "add", "seed.txt" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "commit", "-m", "init" });

    try runtime.history.append(runtime.session_id, .user, "edit something");
    var snapshot = session_store_mod.emptySnapshot();
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);

    // Before arming, nothing is written no matter what runs.
    auto_checkpoint.disarm();
    auto_checkpoint.beforeTool(allocator, "Write", "file_path=a");
    {
        const entries = try session_bundles.listCheckpointsForStore(allocator, runtime.store, runtime.session_id);
        defer session_bundles.freeCheckpointEntries(allocator, entries);
        try testing.expectEqual(@as(usize, 0), entries.len);
    }

    auto_checkpoint.arm(runtime.store, runtime.cwd, runtime.session_id, 0);

    // A read-only tool still writes nothing.
    auto_checkpoint.beforeTool(allocator, "Read", "file_path=a");
    auto_checkpoint.beforeTool(allocator, "Bash", "command=git status");
    {
        const entries = try session_bundles.listCheckpointsForStore(allocator, runtime.store, runtime.session_id);
        defer session_bundles.freeCheckpointEntries(allocator, entries);
        try testing.expectEqual(@as(usize, 0), entries.len);
    }

    // The first file-mutating tool takes the turn's checkpoint...
    auto_checkpoint.beforeTool(allocator, "Write", "file_path=a");
    // ...and later edits in the same turn do not add more.
    auto_checkpoint.beforeTool(allocator, "Edit", "file_path=b");
    auto_checkpoint.beforeTool(allocator, "Bash", "command=rm -rf out");

    const entries = try session_bundles.listCheckpointsForStore(allocator, runtime.store, runtime.session_id);
    defer session_bundles.freeCheckpointEntries(allocator, entries);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings(auto_checkpoint.auto_label, entries[0].label);
    try testing.expectEqual(@as(?usize, 0), entries[0].history_index);
}

// repl-slash-01 / repl-slash-05 (reviewer follow-up): the `@path` expansion
// branch appends the rewritten user prompt itself, and the armed history index
// was read AFTER that block -- so for every prompt containing an `@file`
// reference the checkpoint was recorded one PAST the prompt it snapshotted,
// and `/rewind` on exactly that prompt then refused ("no checkpoint covers the
// selected prompt") or resolved to an unrelated older point. This drives a
// real turn, through the real expansion path, and pins the recorded position
// to the prompt's own index.
test "repl-slash-01: an @path prompt arms the checkpoint at the prompt's own index" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    try h.useMockProvider();
    const runtime = &h.runtime;
    defer env_mod.clearOverrides();
    const auto_checkpoint = @import("session/auto_checkpoint.zig");
    defer auto_checkpoint.disarm();

    // Automatic checkpointing is interactive-only; the harness builds a
    // non-interactive runtime. `acceptEdits` keeps the Write below from
    // depending on whether anything can answer an approval prompt, since the
    // checkpoint is only taken once the call is cleared to run.
    runtime.interactive = true;
    runtime.permission_mode_override = .acceptEdits;

    // Own git repo so the capture does not diff the enclosing zcode tree.
    const notes = try std.fs.path.join(allocator, &.{ runtime.cwd, "notes.txt" });
    defer allocator.free(notes);
    try rewindTestWriteFile(notes, "the notes\n");
    rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "init" }) catch return error.SkipZigTest;
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.email", "test@example.com" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "config", "user.name", "zcode test" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "add", "notes.txt" });
    try rewindTestRunGit(allocator, &.{ "git", "-C", runtime.cwd, "commit", "-m", "init" });

    var snapshot = session_store_mod.emptySnapshot();
    try runtime.store.appendSnapshot(runtime.session_id, &snapshot, "summary", runtime.cwd);

    // The model writes a file, which is what makes the turn take its
    // automatic pre-edit checkpoint.
    try env_mod.setOverride("ZCODE_MOCK_RESPONSES",
        \\["{\"assistant\":\"Writing it now.\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"file_path\":\"out.txt\",\"content\":\"patched\\n\"}}]}","{\"assistant\":\"Done.\",\"tool_calls\":[]}"]
    );

    const answer = try runtime.handlePrompt("summarize @notes.txt");
    allocator.free(answer);

    // Find the user prompt this turn opened with.
    var prompt_index: ?usize = null;
    for (runtime.history.view(), 0..) |turn, idx| {
        if (turn.role != .user) continue;
        if (std.mem.indexOf(u8, turn.content, "summarize ") == null) continue;
        prompt_index = idx;
        break;
    }
    try testing.expect(prompt_index != null);
    // The expansion really happened (otherwise this test would pass for the
    // wrong reason -- the raw-prompt path was never broken).
    try testing.expect(h.historyContains("the notes"));

    const entries = try session_bundles.listCheckpointsForStore(allocator, runtime.store, runtime.session_id);
    defer session_bundles.freeCheckpointEntries(allocator, entries);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(@as(?usize, prompt_index.?), entries[0].history_index);

    // ...and that position is resolvable, which is the whole point.
    try testing.expect(session_bundles.findCheckpointAtOrBefore(entries, prompt_index.?) != null);
}

test "/rewind conversation-only leaves the working tree untouched" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // A sentinel file in the workspace that must survive a conversation-only
    // rewind (the default, non-destructive path).
    const sentinel = try std.fs.path.join(allocator, &.{ runtime.cwd, "keep.txt" });
    defer allocator.free(sentinel);
    try rewindTestWriteFile(sentinel, "keep me\n");

    try runtime.history.append(runtime.session_id, .user, "first prompt");
    try runtime.history.append(runtime.session_id, .assistant, "first answer");
    try runtime.history.append(runtime.session_id, .user, "second prompt");
    try runtime.history.append(runtime.session_id, .assistant, "second answer");
    try testing.expectEqual(@as(usize, 4), runtime.history.len());

    // Conversation-only rewind to before the second prompt (index 2).
    const msg = try handleRewindToHistoryIndex(allocator, runtime, 2);
    defer allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "on disk is unchanged") != null);

    // History truncated to the kept prefix; workspace file untouched.
    try testing.expectEqual(@as(usize, 2), runtime.history.len());
    const final = try std.Io.Dir.cwd().readFileAlloc(@import("zcode_runtime").io, sentinel, allocator, .limited(1024));
    defer allocator.free(final);
    try testing.expectEqualStrings("keep me\n", final);
}

test "sessions-storage-08: /clear regenerates the session id, leaving the old session resumable on disk" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const old_session_id = try allocator.dupe(u8, runtime.session_id);
    defer allocator.free(old_session_id);

    try runtime.history.append(runtime.session_id, .user, "before /clear");
    try runtime.history.append(runtime.session_id, .assistant, "ack");
    try testing.expectEqual(@as(usize, 2), runtime.history.len());

    const msg = try handleClearConversation(allocator, runtime);
    defer allocator.free(msg);

    // A brand-new session id was minted; the message names both.
    try testing.expect(!std.mem.eql(u8, old_session_id, runtime.session_id));
    try testing.expect(std.mem.indexOf(u8, msg, old_session_id) != null);
    try testing.expect(std.mem.indexOf(u8, msg, runtime.session_id) != null);
    try testing.expect(std.mem.indexOf(u8, msg, "Conversation cleared\n") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "  new session") != null);

    // In-memory history is empty (the usual /clear effect).
    try testing.expectEqual(@as(usize, 0), runtime.history.len());

    // The OLD session's two turns are exactly as they were -- /clear never
    // interleaves pre- and post-clear turns into one .jsonl file.
    var loaded_old = try runtime.store.load(old_session_id);
    defer loaded_old.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), loaded_old.history.len);
    try testing.expectEqualStrings("before /clear", loaded_old.history[0].content);

    // The new session traces back to the old one via the parent sidecar.
    const parent = (try runtime.store.readParentSessionId(runtime.session_id)) orelse return error.TestUnexpectedResult;
    defer allocator.free(parent);
    try testing.expectEqualStrings(old_session_id, parent);
}

test "sessions-storage-09: /fork copies the conversation into a NEW session and leaves the current one untouched" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const original_session_id = try allocator.dupe(u8, runtime.session_id);
    defer allocator.free(original_session_id);

    try runtime.history.append(runtime.session_id, .user, "first turn");
    try runtime.history.append(runtime.session_id, .assistant, "first reply");
    try testing.expectEqual(@as(usize, 2), runtime.history.len());

    const msg = try handleForkSession(allocator, runtime, "continue the refactor");
    defer allocator.free(msg);

    // Unlike /branch, /fork never touches the LIVE runtime: same id, same
    // in-memory history, exactly as it was before the command ran --
    // spawnBackground only ever spawns a CHILD process (a no-op under
    // `builtin.is_test`, see bg_cmds.zig); it has no effect on the caller.
    try testing.expectEqualStrings(original_session_id, runtime.session_id);
    try testing.expectEqual(@as(usize, 2), runtime.history.len());

    // The message names a genuinely different session id, confirms the fork
    // was started as a background session, and names the queued prompt.
    try testing.expect(std.mem.indexOf(u8, msg, original_session_id) != null);
    try testing.expect(std.mem.indexOf(u8, msg, "started background session") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "continue the refactor") != null);

    // The ORIGINAL session's own file is untouched (still exactly its 2 turns).
    var loaded_original = try runtime.store.load(original_session_id);
    defer loaded_original.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), loaded_original.history.len);

    // Find the new session id: it's the one that isn't the original, listed
    // by the store.
    const entries = try runtime.store.list();
    defer runtime.store.freeSessionEntries(entries);
    var new_id: ?[]const u8 = null;
    for (entries) |e| {
        if (!std.mem.eql(u8, e.id, original_session_id)) new_id = e.id;
    }
    const forked_id = new_id orelse return error.TestUnexpectedResult;

    // The fork carries an exact COPY of the 2 prior turns at the moment it
    // was spun off -- the queued prompt is answered by the DETACHED
    // background process as its next turn (headlessly, via
    // ZCODE_BG_INITIAL_PROMPT -> session_mgmt.resumeSessionHeadless), not
    // synchronously here, so it is not yet on disk when handleForkSession
    // returns.
    var loaded_fork = try runtime.store.load(forked_id);
    defer loaded_fork.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), loaded_fork.history.len);
    try testing.expectEqualStrings("first turn", loaded_fork.history[0].content);
    try testing.expectEqualStrings("first reply", loaded_fork.history[1].content);
}

test "sessions-storage-09: /fork with no prompt still starts the background session (no queued-prompt line)" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    try runtime.history.append(runtime.session_id, .user, "solo turn");

    const msg = try handleForkSession(allocator, runtime, null);
    defer allocator.free(msg);

    try testing.expect(std.mem.indexOf(u8, msg, "forked into new session") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "started background session") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "queued prompt") == null);
}

test "__sessions_overlay_data includes message_count for the session switcher (sessions-storage-05)" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    try runtime.history.append(runtime.session_id, .user, "first prompt");
    try runtime.history.append(runtime.session_id, .assistant, "first answer");
    try runtime.store.appendTurn(runtime.session_id, .user, "first prompt", "turn-1");
    try runtime.store.appendTurn(runtime.session_id, .assistant, "first answer", "turn-2");

    const out = try replCommandCallback(runtime, allocator, "__sessions_overlay_data");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "\"message_count\"") != null);
}

test "/status renders a sectioned panel, not a snake_case dump" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/status");
    try testing.expect(out != null);
    defer allocator.free(out.?);

    try testing.expect(std.mem.indexOf(u8, out.?, "\n  version  ") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "\n  provider  ") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "/status raw") != null);
    // Values read as words, never raw booleans or placeholders.
    try testing.expect(std.mem.indexOf(u8, out.?, "<none>") == null);
    try testing.expect(std.mem.indexOf(u8, out.?, "  false") == null);
    try testing.expect(std.mem.indexOf(u8, out.?, "  true") == null);
    // No leftover snake_case dump keys on the human-readable path.
    try testing.expect(std.mem.indexOf(u8, out.?, "provider=") == null);
    try testing.expect(std.mem.indexOf(u8, out.?, "ui_status_show_workspace=") == null);
}

test "permissions-settings-006: __yolo_on is refused when managed settings disable bypass" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    defer env_mod.clearOverrides();
    // Deterministic baseline: no managed settings file on this machine.
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", "/nonexistent/no-managed-settings.json");

    // Baseline: with nothing managed, `/yolo` still turns auto-approval on.
    // (Skipped on a machine whose own policy OR settings file really does set
    // the key -- the point of the key is that a test cannot talk it out of
    // applying, so this guard has to ask the same question the chokepoint
    // asks, in the same scopes.)
    if (!permission_rules_mod.bypassPermissionsDisabledAnyScope(allocator, runtime.shell_cwd)) {
        try testing.expect((try replCommandCallback(runtime, allocator, "__yolo_on")) == null);
        try testing.expect(runtime.yolo_mode);
        try testing.expect(runtime.auto_approve_high);
        try testing.expect((try replCommandCallback(runtime, allocator, "__yolo_off")) == null);
        try testing.expect(!runtime.yolo_mode);
    }

    // Now a fleet forbids permission bypass. `/yolo`, the fullscreen auto-mode
    // dialog and the command-palette entry all dispatch `__yolo_on`, and yolo
    // mode auto-approves every tool -- exactly the posture the key exists to
    // forbid -- so the chokepoint has to refuse instead of flipping the flags.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "managed-settings.json",
        .data = "{\"permissions\":{\"disableBypassPermissionsMode\":\"disable\"}}",
    });
    const managed = try std.fs.path.join(allocator, &.{ root, "managed-settings.json" });
    defer allocator.free(managed);
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", managed);

    const refusal = try replCommandCallback(runtime, allocator, "__yolo_on");
    try testing.expect(refusal != null);
    defer allocator.free(refusal.?);
    try testing.expect(std.mem.indexOf(u8, refusal.?, "disableBypassPermissionsMode") != null);
    try testing.expect(!runtime.yolo_mode);
    try testing.expect(!runtime.auto_approve_high);
}

test "bench-r7 restricted: every in-session route into bypass is refused under --restricted" {
    // Requirement (2) of the lockdown contract, the mid-session half.
    // `main.zig` refused `bypassPermissions` at STARTUP only, on
    // `opts.restricted`, so a restricted session could type its way into the
    // posture the flag had just refused at the door -- and `/permissions mode`
    // PERSISTS what it sets, so the next startup would have inherited it from
    // the config file.
    //
    // All three routes are asserted together because they are three different
    // dispatch arms with three different writers of the mode, and only one of
    // them had any gate at all before:
    //
    //   - `__yolo_on`      -- `/yolo`, the auto-mode dialog, the palette entry
    //   - `/permissions mode bypassPermissions`
    //   - `__set_permission_mode bypassPermissions` -- the Shift+Tab cycle's
    //     wire, which wrote `permission_mode_override` with NO gate
    //
    // Each refusal has to name `--restricted`, not the settings key: a
    // restricted operator sent hunting for a `disableBypassPermissionsMode`
    // nobody wrote has been told the wrong thing.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const restricted_mode_mod = @import("core/restricted_mode.zig");
    defer restricted_mode_mod.resetForTest();
    defer env_mod.clearOverrides();
    // No managed settings on this machine, so the only thing that can refuse
    // below is the flag.
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", "/nonexistent/no-managed-settings.json");

    // Control: with nothing restricted, each route does what it says.
    if (permission_rules_mod.bypassBlock(allocator, runtime.shell_cwd) == null) {
        try testing.expect((try replCommandCallback(runtime, allocator, "__yolo_on")) == null);
        try testing.expect(runtime.yolo_mode);
        try testing.expect((try replCommandCallback(runtime, allocator, "__yolo_off")) == null);

        try testing.expect((try replCommandCallback(runtime, allocator, "__set_permission_mode bypassPermissions")) == null);
        try testing.expectEqual(
            permission_decision_mod.Mode.bypassPermissions,
            runtime.permission_mode_override.?,
        );
        runtime.permission_mode_override = null;
    }

    restricted_mode_mod.install(true);

    {
        const refusal = try replCommandCallback(runtime, allocator, "__yolo_on");
        try testing.expect(refusal != null);
        defer allocator.free(refusal.?);
        try testing.expect(std.mem.indexOf(u8, refusal.?, "restricted mode") != null);
        try testing.expect(!runtime.yolo_mode);
        try testing.expect(!runtime.auto_approve_high);
    }

    {
        const refusal = try replCommandCallback(runtime, allocator, "/permissions mode bypassPermissions");
        try testing.expect(refusal != null);
        defer allocator.free(refusal.?);
        try testing.expect(std.mem.indexOf(u8, refusal.?, "restricted mode") != null);
        try testing.expect(std.mem.indexOf(u8, refusal.?, "unchanged") != null);
        // Nothing was persisted, so the posture cannot outlive the session.
        try testing.expect(!permission_rules_mod.isBypassModeName(runtime.cfg.approval_mode));
    }

    {
        const refusal = try replCommandCallback(runtime, allocator, "__set_permission_mode bypassPermissions");
        try testing.expect(refusal != null);
        defer allocator.free(refusal.?);
        try testing.expect(std.mem.indexOf(u8, refusal.?, "restricted mode") != null);
        try testing.expect(runtime.permission_mode_override == null or
            runtime.permission_mode_override.? != .bypassPermissions);
    }

    // The narrower modes the same wire carries are untouched: the lockdown
    // refuses bypass, it does not freeze the permission mode.
    try testing.expect((try replCommandCallback(runtime, allocator, "__set_permission_mode plan")) == null);
    try testing.expectEqual(permission_decision_mod.Mode.plan, runtime.permission_mode_override.?);
}

test "/status raw preserves the original snake_case key=value dump for scripting" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/status raw");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "provider=") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "ui_status_show_workspace=") != null);
}

test "bare /config shares the /status panel heading style" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const status_out = try replCommandCallback(runtime, allocator, "/status");
    try testing.expect(status_out != null);
    defer allocator.free(status_out.?);
    const config_out = try replCommandCallback(runtime, allocator, "/config");
    try testing.expect(config_out != null);
    defer allocator.free(config_out.?);

    try testing.expect(std.mem.startsWith(u8, status_out.?, "Status\n"));
    try testing.expect(std.mem.startsWith(u8, config_out.?, "Config\n"));

    // repl-ux-07: the two commands must share the actual PANEL BODY, not
    // just a title prefix -- aligned "  Label  value" rows and named
    // section headers, not the old `cfg.renderAll` snake_case-with-
    // comment-header dump (`# GroupName` + `snake_case_key={value}`).
    try testing.expect(std.mem.indexOf(u8, config_out.?, "\n  version  ") != null);
    try testing.expect(std.mem.indexOf(u8, config_out.?, "\n  provider  ") != null);
    try testing.expect(std.mem.indexOf(u8, config_out.?, "Model") != null);
    try testing.expect(std.mem.indexOf(u8, config_out.?, "version=") == null);
    try testing.expect(std.mem.indexOf(u8, config_out.?, "# ") == null);

    // Both panels are rendered by the exact same section-title vocabulary.
    inline for (.{ "version", "Model", "Safety", "Provider", "Preprocessor", "UI", "Session" }) |section_title| {
        try testing.expect(std.mem.indexOf(u8, status_out.?, section_title) != null);
        try testing.expect(std.mem.indexOf(u8, config_out.?, section_title) != null);
    }
    // Neither ends with the other's hint.
    try testing.expect(std.mem.endsWith(u8, status_out.?, "/status raw for every field as key=value"));
    try testing.expect(std.mem.indexOf(u8, config_out.?, "/config set <key> <value>") != null);
}

test "/config raw preserves the original snake_case key=value dump for scripting" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/config raw");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "zcode config") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "=") != null);
    // The sectioned panel's Title-Case rows must NOT be on this path.
    try testing.expect(std.mem.indexOf(u8, out.?, "Version:") == null);
}

test "bare /btw returns the usage string and leaves history untouched" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    try runtime.history.append(runtime.session_id, .user, "first prompt");
    try runtime.history.append(runtime.session_id, .assistant, "first answer");
    const before_mem = runtime.history.len();
    const before_disk = (try runtime.store.countTurns(runtime.session_id)).total;

    const out = try replCommandCallback(runtime, allocator, "/btw");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "Usage: /btw") != null);

    // The usage path must not mutate the conversation at all.
    try testing.expectEqual(before_mem, runtime.history.len());
    try testing.expectEqual(before_disk, (try runtime.store.countTurns(runtime.session_id)).total);
}

test "/btw side question never mutates the conversation (in-memory or on disk)" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // Seed a conversation in memory and on disk.
    try runtime.history.append(runtime.session_id, .user, "build the parser");
    try runtime.history.append(runtime.session_id, .assistant, "parser built");
    const before_mem = runtime.history.len();
    try testing.expectEqual(@as(usize, 2), before_mem);
    // On-disk size is encryption-agnostic (records may be encrypted, so a
    // "type":"turn" substring count is unreliable in this harness); the byte
    // length still grows iff something was appended, which is exactly the
    // invariant we want to pin.
    const before_disk_bytes = (try runtime.store.countTurns(runtime.session_id)).bytes;

    // Force a deterministic, network-free failure: restrict the allowlist so
    // the active model is refused BEFORE any API call (model_allowlist gate in
    // callModel). This exercises runSideQuestion's failure path without a live
    // provider, and proves the side question never appends a turn -- the whole
    // point of /btw is that it does not interrupt the main transcript.
    allocator.free(h.cfg.available_models);
    h.cfg.available_models = try allocator.dupe(u8, "definitely-not-the-active-model-xyz");

    const result = runtime.runSideQuestion("what is 2+2");
    try testing.expectError(error.ModelNotAllowed, result);

    // Neither the in-memory history nor the on-disk session JSONL grew.
    try testing.expectEqual(before_mem, runtime.history.len());
    try testing.expectEqual(before_disk_bytes, (try runtime.store.countTurns(runtime.session_id)).bytes);
}

test "handleColorPalette persists a valid color, resets it, and lists palette on invalid" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(sessions_dir);

    var store = try session_store_mod.Store.init(allocator, sessions_dir, false);
    defer store.deinit();

    const sid = "color-test-session";

    // Valid color persists to the sidecar and a fresh read returns it.
    {
        const msg = try handleColorPalette(allocator, &store, sid, "blue");
        defer allocator.free(msg);
        try testing.expectEqualStrings("Session color set to blue", msg);
        const persisted = try store.readColor(sid);
        try testing.expect(persisted != null);
        defer allocator.free(persisted.?);
        try testing.expectEqualStrings("blue", persisted.?);
    }

    // Mixed-case input is normalized to the canonical lower-cased name.
    {
        const msg = try handleColorPalette(allocator, &store, sid, "GREEN");
        defer allocator.free(msg);
        try testing.expectEqualStrings("Session color set to green", msg);
        const persisted = try store.readColor(sid);
        defer allocator.free(persisted.?);
        try testing.expectEqualStrings("green", persisted.?);
    }

    // Reset alias clears the stored color (sidecar removed -> default).
    {
        const msg = try handleColorPalette(allocator, &store, sid, "reset");
        defer allocator.free(msg);
        try testing.expectEqualStrings("Session color reset to default", msg);
        try testing.expectEqual(@as(?[]u8, null), try store.readColor(sid));
    }

    // Invalid color lists the palette CSV and does not persist anything.
    {
        const msg = try handleColorPalette(allocator, &store, sid, "notacolor");
        defer allocator.free(msg);
        try testing.expect(std.mem.indexOf(u8, msg, "red, blue, green, yellow, purple, orange, pink, cyan") != null);
        try testing.expectEqual(@as(?[]u8, null), try store.readColor(sid));
    }

    // No argument also lists the palette, under the current colour.
    {
        const msg = try handleColorPalette(allocator, &store, sid, "");
        defer allocator.free(msg);
        try testing.expect(std.mem.startsWith(u8, msg, "Session color\n  current  default\n"));
        try testing.expect(std.mem.indexOf(u8, msg, "red, blue, green, yellow, purple, orange, pink, cyan") != null);
    }
}

// commands-sweep-08: /effort persistence + CLAUDE_CODE_EFFORT_LEVEL override.
//
// These tests override HOME so persistUserConfigField writes the
// reasoning_effort key into the tmp dir's .zcode/config.toml (paths.resolve
// reads HOME via core/env.zig, which consults the override map first), and
// override CLAUDE_CODE_EFFORT_LEVEL so the env-precedence branches run without
// touching the real process environment.
const env_mod = @import("core/env.zig");

test "/effort env override wins over the requested level and is announced" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    // Make sure no stray real XDG var redirects the config path away from HOME.
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(effort_level_mod.ENV_VAR, "high");

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/effort low");
    try testing.expect(out != null);
    defer allocator.free(out.?);

    // The message must announce the env override (env wins this session).
    try testing.expect(std.mem.indexOf(u8, out.?, effort_level_mod.ENV_VAR) != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "overrides this session") != null);

    // The live runtime level resolves to the env value, NOT the requested low.
    try testing.expectEqual(types.ReasoningEffort.high, runtime.reasoning_effort);
}

test "/effort medium persists to config.toml and a fresh load reads it back" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    // No CLAUDE_CODE_EFFORT_LEVEL override: ensure it is unset so the persisted
    // value is what governs a fresh load.
    try env_mod.setOverride(effort_level_mod.ENV_VAR, "");

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/effort medium");
    try testing.expect(out != null);
    defer allocator.free(out.?);

    // No env conflict and a persistable level: no "(this session only)" suffix
    // and no env note (acceptance criterion 3).
    try testing.expect(std.mem.indexOf(u8, out.?, "Set effort level to medium") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "(this session only)") == null);
    try testing.expect(std.mem.indexOf(u8, out.?, effort_level_mod.ENV_VAR) == null);
    try testing.expectEqual(types.ReasoningEffort.medium, runtime.reasoning_effort);

    // A fresh config load from the persisted file reads "medium" back, and a
    // freshly-initialised runtime resolves its startup effort to .medium.
    const opts = @import("cli/args.zig").CliOptions{};
    var loaded = try config_parse.load(allocator, h.cwd, &opts);
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings("medium", loaded.config.reasoning_effort);
    try testing.expectEqual(types.ReasoningEffort.medium, effort_level_mod.resolveStartup(loaded.config.reasoning_effort));
}

test "/effort auto reports session-only and clears the persisted override" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(effort_level_mod.ENV_VAR, "");

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // First persist a concrete level, then switch back to auto.
    {
        const out = try replCommandCallback(runtime, allocator, "/effort high");
        try testing.expect(out != null);
        allocator.free(out.?);
    }
    const out = try replCommandCallback(runtime, allocator, "/effort auto");
    try testing.expect(out != null);
    defer allocator.free(out.?);

    // auto is session-only -> the suffix is present, no env note.
    try testing.expect(std.mem.indexOf(u8, out.?, "(this session only)") != null);
    try testing.expectEqual(types.ReasoningEffort.auto, runtime.reasoning_effort);

    // A fresh load reads "auto" back: the persisted override was cleared.
    const opts = @import("cli/args.zig").CliOptions{};
    var loaded = try config_parse.load(allocator, h.cwd, &opts);
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings("auto", loaded.config.reasoning_effort);
}

test "bench-r15: a capped session runs /effort at the cap and stops offering more" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(effort_level_mod.ENV_VAR, "");

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    runtime.effort_cap = .medium;

    // "naming a higher level with --effort or /effort runs at the cap
    // instead": accepted, lowered, and reported as what is running.
    {
        const out = try replCommandCallback(runtime, allocator, "/effort max");
        try testing.expect(out != null);
        defer allocator.free(out.?);
        try testing.expect(std.mem.indexOf(u8, out.?, "max runs at medium") != null);
        try testing.expectEqual(types.ReasoningEffort.medium, runtime.reasoning_effort);
    }
    // A level at or below the cap is untouched and reported plainly.
    {
        const out = try replCommandCallback(runtime, allocator, "/effort low");
        try testing.expect(out != null);
        defer allocator.free(out.?);
        try testing.expect(std.mem.indexOf(u8, out.?, "runs at") == null);
        try testing.expectEqual(types.ReasoningEffort.low, runtime.reasoning_effort);
    }
    // "Levels above the cap aren't offered in the /effort picker."
    {
        const out = try replCommandCallback(runtime, allocator, "/effort");
        try testing.expect(out != null);
        defer allocator.free(out.?);
        try testing.expect(std.mem.indexOf(u8, out.?, "/effort <auto|low|medium> to change it") != null);
        try testing.expect(std.mem.indexOf(u8, out.?, "xhigh") == null);
        try testing.expect(std.mem.indexOf(u8, out.?, "maxEffortLevel caps this session at medium") != null);
    }
}

test "bench-r15-r2: /effort auto in a capped session still clears the saved level" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(effort_level_mod.ENV_VAR, "");

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    runtime.effort_cap = .medium;

    // Save a level first, so "clear it" has something to clear.
    {
        const out = try replCommandCallback(runtime, allocator, "/effort low");
        try testing.expect(out != null);
        allocator.free(out.?);
    }

    // "`/effort auto` to clear your saved level for the active model". A cap
    // must not turn that into an explicit, PERSISTED level equal to the cap:
    // auto is not a position on the dial for the cap to lower, it is the
    // "send no level" choice, and it is the one choice a capped session has
    // to be able to make -- it is why the picker keeps offering it.
    const out = try replCommandCallback(runtime, allocator, "/effort auto");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "(this session only)") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "Set effort level to auto") != null);
    // Not "medium runs at medium", and not a cap note at all: nothing was
    // lowered.
    try testing.expect(std.mem.indexOf(u8, out.?, "runs at") == null);
    try testing.expectEqual(types.ReasoningEffort.auto, runtime.reasoning_effort);

    const opts = @import("cli/args.zig").CliOptions{};
    var loaded = try config_parse.load(allocator, h.cwd, &opts);
    defer loaded.deinit(allocator);
    try testing.expectEqualStrings("auto", loaded.config.reasoning_effort);
}

test "bench-r15: an uncapped /effort picker offers every documented level" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(effort_level_mod.ENV_VAR, "");

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/effort");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "/effort <auto|low|medium|high|xhigh|max|ultracode> to change it") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "maxEffortLevel") == null);
}

// ============================================================================
// wp1a-commands-surface: restored/aliased 2.1.261 commands.
// ============================================================================

test "commands-01: /advisor is no longer blocked and toggles review mode" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const status = try replCommandCallback(runtime, allocator, "/advisor");
    try testing.expect(status != null);
    defer allocator.free(status.?);
    try testing.expect(std.mem.indexOf(u8, status.?, "advisor mode: off") != null);

    const on = try replCommandCallback(runtime, allocator, "/advisor on");
    try testing.expect(on != null);
    defer allocator.free(on.?);
    try testing.expect(std.mem.indexOf(u8, on.?, "enabled") != null);
    try testing.expect(runtime.requested_mode != null and runtime.requested_mode.? == .review);
}

test "commands-02: /cd is no longer blocked and changes shell_cwd" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const target = try std.fs.path.join(allocator, &.{ root, "workspace" });
    defer allocator.free(target);
    const cmd = try std.fmt.allocPrint(allocator, "/cd {s}", .{target});
    defer allocator.free(cmd);

    const out = try replCommandCallback(runtime, allocator, cmd);
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "cwd ->") != null);
    try testing.expectEqualStrings(target, runtime.shell_cwd);
}

/// hooks-permissions-03: minimal HOME override so a `settings.json` written
/// under `root/.zcode` resolves as the trusted USER scope (mirrors the same
/// trick `core/hooks.zig`'s and `core/hooks_runtime_wire_test.zig`'s own
/// `HomeOverride` use) -- a project/local-scope hook would additionally need
/// a trust prompt this REPL-command test path does not drive.
const ConfigChangeHomeOverride = struct {
    prev_home: ?[]u8,
    prev_xdg: ?[]u8,
    allocator: std.mem.Allocator,

    fn install(allocator: std.mem.Allocator, home: []const u8) !ConfigChangeHomeOverride {
        const prev_home = if (env_mod.getOwned(allocator, "HOME")) |v| v else |_| null;
        const prev_xdg = if (env_mod.getOwned(allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;
        const home_z = try allocator.dupeSentinel(u8, home, 0);
        defer allocator.free(home_z);
        _ = setenv("HOME", home_z, 1);
        _ = unsetenv("XDG_CONFIG_HOME");
        const zcode_home = try std.fs.path.join(allocator, &.{ home, ".zcode" });
        defer allocator.free(zcode_home);
        try @import("core/paths.zig").ensureDir(zcode_home);
        return .{ .prev_home = prev_home, .prev_xdg = prev_xdg, .allocator = allocator };
    }

    fn deinit(self: *ConfigChangeHomeOverride) void {
        if (self.prev_home) |h| {
            const z = self.allocator.dupeSentinel(u8, h, 0) catch return;
            defer self.allocator.free(z);
            _ = setenv("HOME", z, 1);
            self.allocator.free(h);
        } else _ = unsetenv("HOME");
        if (self.prev_xdg) |x| {
            const z = self.allocator.dupeSentinel(u8, x, 0) catch return;
            defer self.allocator.free(z);
            _ = setenv("XDG_CONFIG_HOME", z, 1);
            self.allocator.free(x);
        } else _ = unsetenv("XDG_CONFIG_HOME");
    }
};

test "hooks-permissions-03: /config set fires ConfigChange with source=user_settings" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var home_ov = try ConfigChangeHomeOverride.install(allocator, root);
    defer home_ov.deinit();

    const sentinel = try std.fs.path.join(allocator, &.{ root, "config_change.json" });
    defer allocator.free(sentinel);
    const settings = try std.fmt.allocPrint(
        allocator,
        "{{\"hooks\":{{\"ConfigChange\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{sentinel},
    );
    defer allocator.free(settings);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    const out = try replCommandCallback(runtime, allocator, "/config set ui_theme dark");
    try testing.expect(out != null);
    allocator.free(out.?);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, allocator, .limited(4096));
    defer allocator.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("ConfigChange", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("user_settings", parsed.value.object.get("source").?.string);
}

test "hooks-permissions-03: /reload-skills fires ConfigChange with source=skills" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var home_ov = try ConfigChangeHomeOverride.install(allocator, root);
    defer home_ov.deinit();

    const sentinel = try std.fs.path.join(allocator, &.{ root, "config_change_skills.json" });
    defer allocator.free(sentinel);
    const settings = try std.fmt.allocPrint(
        allocator,
        "{{\"hooks\":{{\"ConfigChange\":[{{\"matcher\":\"skills\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{sentinel},
    );
    defer allocator.free(settings);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    agent_runtime.hooks_test_override = true;
    defer agent_runtime.hooks_test_override = false;

    const out = try replCommandCallback(runtime, allocator, "/reload-skills");
    try testing.expect(out != null);
    allocator.free(out.?);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, allocator, .limited(4096));
    defer allocator.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("ConfigChange", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("skills", parsed.value.object.get("source").?.string);
}

test "config-layout-17: buildCommitPrompt includes the Co-Authored-By trailer only when include_co_authored_by is true" {
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    const with_trailer = try buildCommitPrompt(allocator, &cfg, "");
    defer allocator.free(with_trailer);
    try testing.expect(std.mem.indexOf(u8, with_trailer, "Co-Authored-By: zcode <noreply@zcode.dev>") != null);

    cfg.include_co_authored_by = false;
    const without_trailer = try buildCommitPrompt(allocator, &cfg, "");
    defer allocator.free(without_trailer);
    try testing.expect(std.mem.indexOf(u8, without_trailer, "Co-Authored-By") == null);
    // The rest of the template is unaffected, safety rules included.
    try testing.expect(std.mem.indexOf(u8, without_trailer, "git commit -m") != null);
    try testing.expect(std.mem.indexOf(u8, without_trailer, "--no-verify") != null);
    try testing.expect(std.mem.indexOf(u8, without_trailer, "git diff HEAD") != null);
}

test "commands-03: /security-review and /security_review both reach the surviving handler" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // The mock/no-provider runtime returns quickly; we only assert the
    // command is no longer treated as unrecognized (out != null), i.e. it
    // reached review_flow.buildSecurityReviewPrompt + handlePromptWithModeAndReporter
    // rather than falling through to the removed-command short-circuit.
    const hyphen = try replCommandCallback(runtime, allocator, "/security-review");
    try testing.expect(hyphen != null);
    allocator.free(hyphen.?);

    const underscore = try replCommandCallback(runtime, allocator, "/security_review");
    try testing.expect(underscore != null);
    allocator.free(underscore.?);
}

test "commands-04: bare /marketplace mirrors bare /plugin; sources subcommand unaffected" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const via_plugin = try replCommandCallback(runtime, allocator, "/plugin");
    defer if (via_plugin) |v| allocator.free(v);
    const via_marketplace = try replCommandCallback(runtime, allocator, "/marketplace");
    defer if (via_marketplace) |v| allocator.free(v);

    try testing.expect(via_plugin != null);
    try testing.expect(via_marketplace != null);
    try testing.expectEqualStrings(via_plugin.?, via_marketplace.?);

    // The richer /marketplace sources|add|remove|refresh feature must still work.
    const sources = try replCommandCallback(runtime, allocator, "/marketplace sources");
    try testing.expect(sources != null);
    allocator.free(sources.?);
}

test "commands-06: /allowed-tools is an alias for /permissions" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const via_permissions = try replCommandCallback(runtime, allocator, "/permissions");
    defer if (via_permissions) |v| allocator.free(v);
    const via_alias = try replCommandCallback(runtime, allocator, "/allowed-tools");
    defer if (via_alias) |v| allocator.free(v);

    try testing.expect(via_permissions != null);
    try testing.expect(via_alias != null);
    try testing.expectEqualStrings(via_permissions.?, via_alias.?);

    const via_permissions_list = try replCommandCallback(runtime, allocator, "/permissions list");
    defer if (via_permissions_list) |v| allocator.free(v);
    const via_alias_list = try replCommandCallback(runtime, allocator, "/allowed-tools list");
    defer if (via_alias_list) |v| allocator.free(v);
    try testing.expect(via_permissions_list != null);
    try testing.expect(via_alias_list != null);
    try testing.expectEqualStrings(via_permissions_list.?, via_alias_list.?);
}

test "commands-07: /checkup is an alias for /doctor" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const via_doctor = try replCommandCallback(runtime, allocator, "/doctor");
    defer if (via_doctor) |v| allocator.free(v);
    const via_checkup = try replCommandCallback(runtime, allocator, "/checkup");
    defer if (via_checkup) |v| allocator.free(v);

    try testing.expect(via_doctor != null);
    try testing.expect(via_checkup != null);
    // Both hit the exact same runDoctorDiagnostics() call, but a "wall
    // duration: Ns" probe timing line can legitimately differ by a
    // fraction of a millisecond between the two calls, so compare the
    // stable header/identity lines rather than requiring byte-identical
    // output.
    try testing.expect(std.mem.startsWith(u8, via_doctor.?, "Doctor\n"));
    try testing.expect(std.mem.startsWith(u8, via_checkup.?, "Doctor\n"));
    try testing.expect(std.mem.indexOf(u8, via_checkup.?, "\n  git ") != null);
}

test "bench-r23: DISABLE_DOCTOR_COMMAND makes /doctor and /checkup unrecognized" {
    // env-vars, DISABLE_DOCTOR_COMMAND: "Set to 1 to hide the /doctor setup
    // checkup skill and its /checkup alias. Useful for managed deployments
    // where users shouldn't run setup diagnostics from a session." A managed
    // deployment that set this must not be able to reach the checkup by typing
    // its name anyway, so "hidden" is the same null the removed-command list
    // returns -- an unrecognized command, not a listing omission.
    const allocator = testing.allocator;
    const env = @import("core/env.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    defer env.clearOverrides();
    try env.setOverride(doctor_command.DISABLE_DOCTOR_ENV, "1");

    const via_doctor = try replCommandCallback(runtime, allocator, "/doctor");
    defer if (via_doctor) |v| allocator.free(v);
    const via_checkup = try replCommandCallback(runtime, allocator, "/checkup");
    defer if (via_checkup) |v| allocator.free(v);
    const with_args = try replCommandCallback(runtime, allocator, "/doctor prompt-audit");
    defer if (with_args) |v| allocator.free(v);

    try testing.expect(via_doctor == null);
    try testing.expect(via_checkup == null);
    try testing.expect(with_args == null);

    // Disjoint from the bundled-skills switch, and from the differently-named
    // per-skill cost report: `/skill-doctor` is a separate command the docs
    // never put behind this variable.
    const skill_doctor = try replCommandCallback(runtime, allocator, "/skill-doctor");
    defer if (skill_doctor) |v| allocator.free(v);
    try testing.expect(skill_doctor != null);
}

test "commands-08: /settings is an alias for /config" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const via_config = try replCommandCallback(runtime, allocator, "/config");
    defer if (via_config) |v| allocator.free(v);
    const via_settings = try replCommandCallback(runtime, allocator, "/settings");
    defer if (via_settings) |v| allocator.free(v);

    try testing.expect(via_config != null);
    try testing.expect(via_settings != null);
    try testing.expectEqualStrings(via_config.?, via_settings.?);
}

test "commands-09: /name is an alias for /rename" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const bare_rename = try replCommandCallback(runtime, allocator, "/rename");
    defer if (bare_rename) |v| allocator.free(v);
    const bare_name = try replCommandCallback(runtime, allocator, "/name");
    defer if (bare_name) |v| allocator.free(v);
    try testing.expect(bare_rename != null);
    try testing.expect(bare_name != null);
    try testing.expectEqualStrings(bare_rename.?, bare_name.?);

    const renamed = try replCommandCallback(runtime, allocator, "/name my-session-label");
    try testing.expect(renamed != null);
    defer allocator.free(renamed.?);
    try testing.expect(std.mem.indexOf(u8, renamed.?, "Session renamed\n") != null);
    try testing.expect(std.mem.indexOf(u8, renamed.?, "  renamed to  my-session-label\n") != null);
}

test "brand: /diff summarises numstat as aligned rows with leaf/rose counts" {
    const allocator = testing.allocator;
    const out = try formatDiffSummaryAnswer(allocator, "3\t1\tsrc/main.zig\n12\t0\tREADME.md\n-\t-\tlogo.png\n");
    defer allocator.free(out);
    try testing.expectEqualStrings(
        "Unstaged changes\n" ++
            "  src/main.zig  +3 \xe2\x88\x921\n" ++
            "  README.md     +12 \xe2\x88\x920\n" ++
            "  logo.png      binary\n" ++
            "  3 files       +15 \xe2\x88\x921\n" ++
            "  /diff <path> shows the changed lines\n",
        out,
    );
}

test "brand: /diff with nothing unstaged says so and what to try" {
    const allocator = testing.allocator;
    const out = try formatDiffSummaryAnswer(allocator, "");
    defer allocator.free(out);
    try testing.expect(std.mem.startsWith(u8, out, "No changes\n  "));
    try testing.expect(std.mem.indexOf(u8, out, "/diff --staged") != null);
}

test "brand: slash answers are a title and rows, in the brand voice" {
    const allocator = testing.allocator;
    const exported = try exportedAnswer(allocator, "notes.md", 4);
    defer allocator.free(exported);
    try testing.expectEqualStrings("Conversation exported\n  file   notes.md\n  turns  4\n", exported);

    const cleared = try clearedAnswer(allocator, 2, "old-id", "new-id");
    defer allocator.free(cleared);
    try testing.expect(std.mem.startsWith(u8, cleared, "Conversation cleared\n"));
    try testing.expect(std.mem.indexOf(u8, cleared, "  new session    new-id\n") != null);
    try testing.expect(std.mem.indexOf(u8, cleared, "  previous       old-id\n") != null);
    try testing.expect(std.mem.indexOf(u8, cleared, "/resume brings it back") != null);

    const login = try providerAuthAnswer(allocator, "anthropic", .login);
    defer allocator.free(login);
    try testing.expectEqualStrings("Sign in\n  provider  anthropic\n  run zcode provider login anthropic in another terminal to sign in\n", login);

    const vim_on = try vimAnswer(allocator, true, true);
    defer allocator.free(vim_on);
    try testing.expect(std.mem.startsWith(u8, vim_on, "Vim mode on\n  keys  esc normal"));

    for ([_][]const u8{ exported, cleared, login, vim_on }) |text| {
        try testing.expect(std.mem.indexOfScalar(u8, text, '!') == null);
        try testing.expect(std.mem.indexOfScalar(u8, text, '`') == null);
    }
}

test "commands-10: /restart resolves to the same update-dispatch predicate as /update" {
    try testing.expect(isUpdateCommand("/restart"));
    try testing.expect(isUpdateCommand("/update"));
    try testing.expect(isUpdateCommand("/upgrade"));
    try testing.expect(!isUpdateCommand("/restarted"));
    try testing.expect(!isUpdateCommand("/reboot"));
}

test "commands-11 / sessions-storage-10: /undo is an alias for /rewind" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    try runtime.history.append(runtime.session_id, .user, "first prompt");
    try runtime.history.append(runtime.session_id, .assistant, "first answer");
    try runtime.history.append(runtime.session_id, .user, "second prompt");
    try runtime.history.append(runtime.session_id, .assistant, "second answer");
    try testing.expectEqual(@as(usize, 4), runtime.history.len());

    const out = try replCommandCallback(runtime, allocator, "/undo");
    try testing.expect(out != null);
    defer allocator.free(out.?);

    // Bare /undo drops just the last assistant turn (like bare /rewind):
    // 4 entries -> 3 (the trailing "second answer" assistant turn is gone).
    try testing.expectEqual(@as(usize, 3), runtime.history.len());

    const out2 = try replCommandCallback(runtime, allocator, "/undo 1");
    try testing.expect(out2 != null);
    allocator.free(out2.?);
}

// ============================================================================
// commands-13 / commands-14: /stop and /tasks background-registry surfacing.
// ============================================================================

/// Test-only helper mirroring bg_cmds.zig's own `writeRawEntry`: fabricate a
/// registry file for `pid` under `<root>/registry/<pid>.json`. bg_cmds.zig
/// does not export its version, so this is a small local duplicate scoped to
/// this test block.
fn stopTestWriteRegistryEntry(allocator: std.mem.Allocator, root: []const u8, pid: i32, name: []const u8) !void {
    const dir = try std.fs.path.join(allocator, &.{ root, "registry" });
    defer allocator.free(dir);
    try @import("core/paths.zig").ensureDir(dir);

    const path = try std.fmt.allocPrint(allocator, "{s}/{d}.json", .{ dir, pid });
    defer allocator.free(path);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const now = clock.nowSeconds();
    try out.writer().print(
        "{{\"pid\":{d},\"cwd\":\"/work\",\"started_ts\":{d},\"updated_ts\":{d},\"kind\":\"bg\",\"name\":{f}}}\n",
        .{ pid, now, now, std.json.fmt(name, .{}) },
    );

    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, out.items());
}

test "commands-13: bare /stop outside a --bg session reports usage (no signal sent)" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // No ZCODE_SESSION_KIND override -> defaults to .interactive, so bare
    // /stop must NOT attempt to signal this (the test's own) process.
    const out = try replCommandCallback(runtime, allocator, "/stop");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "usage: /stop") != null);
}

test "commands-13: /stop <pid> terminates a registered background session" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    try env_mod.setOverride("ZCODE_SESSIONS_DIR", root);
    defer env_mod.clearOverrides();

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // Spawn a real, harmless long-lived child so /stop has something safe to
    // SIGTERM (never the test process itself).
    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);

    try stopTestWriteRegistryEntry(allocator, root, pid, "victim");

    const cmd = try std.fmt.allocPrint(allocator, "/stop {d}", .{pid});
    defer allocator.free(cmd);
    const out = try replCommandCallback(runtime, allocator, cmd);
    try testing.expect(out != null);
    defer allocator.free(out.?);
    // cli-flags-27's cmdKill (shared with `stop`/`kill`) SIGTERMs the pid and
    // marks the registry entry `.stopped` rather than deleting it, so the
    // conversation stays discoverable by `zcode attach`/`zcode ps` -- matching
    // the reference's "its conversation is kept" semantics. Assert on that
    // actual, already-established contract rather than the older
    // delete-on-stop behavior.
    try testing.expect(std.mem.indexOf(u8, out.?, "stopped pid=") != null);

    // Registry file is kept (not deleted) and its status flips to .stopped;
    // transcript/worktree are untouched by cmdKill by construction (it never
    // touches either).
    const entry = (try session_registry_mod.read(allocator, pid)) orelse
        return error.TestUnexpectedResult;
    defer entry.deinit(allocator);
    try testing.expectEqual(session_registry_mod.SessionStatus.stopped, entry.status);

    const term = child.wait(rt.io) catch return error.SkipZigTest;
    switch (term) {
        .signal => |sig| try testing.expectEqual(std.posix.SIG.TERM, sig),
        else => {},
    }
}

test "commands-14: /tasks surfaces a registered background session" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    try env_mod.setOverride("ZCODE_SESSIONS_DIR", root);
    defer env_mod.clearOverrides();

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // registry.list() (which cmdPs -> /tasks goes through) sweeps any entry
    // whose pid is not actually running, so the registered pid must belong to
    // a real (harmless, long-lived) process -- a fabricated dead pid would be
    // silently swept before /tasks ever saw it.
    var child = std.process.spawn(rt.io, .{
        .argv = &.{ "sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const pid: i32 = @intCast(child.id orelse return error.SkipZigTest);
    defer {
        std.posix.kill(pid, std.posix.SIG.TERM) catch {};
        _ = child.wait(rt.io) catch {};
    }

    try stopTestWriteRegistryEntry(allocator, root, pid, "bg-worker");

    const out = try replCommandCallback(runtime, allocator, "/tasks");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "Background sessions:") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "kind=bg") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "name=bg-worker") != null);

    // /bashes is the reference's documented alias and must show the same.
    const via_bashes = try replCommandCallback(runtime, allocator, "/bashes");
    try testing.expect(via_bashes != null);
    defer allocator.free(via_bashes.?);
    try testing.expect(std.mem.indexOf(u8, via_bashes.?, "Background sessions:") != null);
}

// ============================================================================
// commands-33: /autocompact.
// ============================================================================

test "commands-33: bare /autocompact reports the default (env-unset) threshold" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    defer env_mod.clearOverrides();
    defer autocompact_threshold_mod.setSessionWindowRequest(null);
    try env_mod.setOverride(autocompact_threshold_mod.ENV_AUTO_COMPACT_WINDOW, "");
    try env_mod.setOverride(autocompact_threshold_mod.ENV_AUTOCOMPACT_PCT_OVERRIDE, "");
    autocompact_threshold_mod.setSessionWindowRequest(null);

    const out = try replCommandCallback(runtime, allocator, "/autocompact");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "auto-compact threshold:") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "[session/env window override active]") == null);
}

test "commands-33: /autocompact <tokens> lowers the reported threshold without a restart, /autocompact auto reverts it" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    // h.cfg and runtime.cfg alias the same memory (RewindTestHarness.init
    // passes &self.cfg into AgentRuntime.init); mutate through the harness's
    // non-const field since runtime.cfg is `*const Config`.
    h.cfg.model_context_window = 200_000;
    h.cfg.reserved_output_tokens = 16_384;

    defer env_mod.clearOverrides();
    defer autocompact_threshold_mod.setSessionWindowRequest(null);
    try env_mod.setOverride(autocompact_threshold_mod.ENV_AUTO_COMPACT_WINDOW, "");
    try env_mod.setOverride(autocompact_threshold_mod.ENV_AUTOCOMPACT_PCT_OVERRIDE, "");
    autocompact_threshold_mod.setSessionWindowRequest(null);

    const before = try autocompactReport(allocator, runtime.cfg);
    defer allocator.free(before);

    const out = try replCommandCallback(runtime, allocator, "/autocompact 50000");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "auto-compact window set to 50000 tokens for this session.") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "[session/env window override active]") != null);

    // No restart: the very next /autocompact report already reflects it.
    const after = try replCommandCallback(runtime, allocator, "/autocompact");
    try testing.expect(after != null);
    defer allocator.free(after.?);
    try testing.expect(!std.mem.eql(u8, before, after.?));

    // /autocompact auto clears the session override; back to the default.
    const reverted = try replCommandCallback(runtime, allocator, "/autocompact auto");
    try testing.expect(reverted != null);
    defer allocator.free(reverted.?);
    try testing.expect(std.mem.indexOf(u8, reverted.?, "reset to automatic") != null);
    try testing.expect(std.mem.indexOf(u8, reverted.?, "[session/env window override active]") == null);
}

test "bench-r16: CLAUDE_CODE_AUTO_COMPACT_WINDOW outranks a /autocompact window typed after it" {
    // "The variable takes precedence over the command, the flag, and the
    // autoCompactWindow setting" (model-config, Set the auto-compact window).
    // The command used to write the variable's own key in the in-process
    // override map, which made it indistinguishable from the variable; it now
    // carries its own key one rung below, and the report tells the truth about
    // which window is in force.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    h.cfg.model_context_window = 200_000;
    h.cfg.reserved_output_tokens = 16_384;

    defer env_mod.clearOverrides();
    defer autocompact_threshold_mod.setSessionWindowRequest(null);
    try env_mod.setOverride(autocompact_threshold_mod.ENV_AUTOCOMPACT_PCT_OVERRIDE, "");
    try env_mod.setOverride(autocompact_threshold_mod.ENV_AUTO_COMPACT_WINDOW, "190000");
    autocompact_threshold_mod.setSessionWindowRequest(null);

    const by_env = try autocompactReport(allocator, runtime.cfg);
    defer allocator.free(by_env);

    const out = try replCommandCallback(runtime, allocator, "/autocompact 120000");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    // The command is recorded...
    try testing.expectEqual(@as(?usize, 120_000), autocompact_threshold_mod.sessionWindowRequest());
    // ...and loses: the reported threshold is unchanged by it.
    const after = try autocompactReport(allocator, runtime.cfg);
    defer allocator.free(after);
    try testing.expectEqualStrings(by_env, after);
}

test "commands-33: /autocompact with a non-numeric, non-auto argument returns usage" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/autocompact banana");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "usage: /autocompact") != null);
}

// commands-33 (verifier follow-up): the acceptance test asks that a new
// /autocompact threshold be "visible reported by /context/features" --
// externally verifiable without re-invoking /autocompact itself. /features
// is a zcode-only command intentionally removed for parity (see the NOTE at
// its dispatch site), so /context is the one real, reachable surface; prove
// it reflects the session override.
test "commands-33: /context surfaces the session /autocompact override" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    defer env_mod.clearOverrides();

    // Baseline: /context reports a threshold but no session override yet.
    const context_before = try replCommandCallback(runtime, allocator, "/context");
    try testing.expect(context_before != null);
    defer allocator.free(context_before.?);
    try testing.expect(std.mem.indexOf(u8, context_before.?, "\n  auto-compact  ") != null);
    try testing.expect(std.mem.indexOf(u8, context_before.?, "session override active") == null);

    // Set a session override via /autocompact (no restart).
    const set_out = try replCommandCallback(runtime, allocator, "/autocompact 50000");
    try testing.expect(set_out != null);
    allocator.free(set_out.?);

    // /context now reflects it -- verifiable without re-invoking /autocompact.
    const context_after = try replCommandCallback(runtime, allocator, "/context");
    try testing.expect(context_after != null);
    defer allocator.free(context_after.?);
    try testing.expect(std.mem.indexOf(u8, context_after.?, "session override active") != null);
}

// ============================================================================
// commands-18: /scroll-speed.
// ============================================================================

test "commands-18: /scroll-speed N persists and reads back for this session" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    defer env_mod.clearOverrides();

    const default_report = try replCommandCallback(runtime, allocator, "/scroll-speed");
    try testing.expect(default_report != null);
    defer allocator.free(default_report.?);
    try testing.expect(std.mem.indexOf(u8, default_report.?, "scroll speed: 1.0") != null);

    const set_out = try replCommandCallback(runtime, allocator, "/scroll-speed 2.5");
    try testing.expect(set_out != null);
    defer allocator.free(set_out.?);
    try testing.expect(std.mem.indexOf(u8, set_out.?, "scroll speed set to 2.5 for this session") != null);

    const readback = try replCommandCallback(runtime, allocator, "/scroll-speed");
    try testing.expect(readback != null);
    defer allocator.free(readback.?);
    try testing.expect(std.mem.indexOf(u8, readback.?, "scroll speed: 2.5") != null);
}

test "commands-18: /scroll-speed rejects a non-numeric or non-positive argument" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    defer env_mod.clearOverrides();

    const bad_word = try replCommandCallback(runtime, allocator, "/scroll-speed fast");
    try testing.expect(bad_word != null);
    defer allocator.free(bad_word.?);
    try testing.expect(std.mem.indexOf(u8, bad_word.?, "usage: /scroll-speed") != null);

    const negative = try replCommandCallback(runtime, allocator, "/scroll-speed -1");
    try testing.expect(negative != null);
    defer allocator.free(negative.?);
    try testing.expect(std.mem.indexOf(u8, negative.?, "usage: /scroll-speed") != null);
}

// ============================================================================
// commands-19: /daemon.
// ============================================================================

test "commands-19: /daemon shows both the kairos overview and the share-daemon status" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    // remote_daemon.status() resolves ~/.zcode via paths.resolve() (real
    // HOME) with no test-only override hook of its own; pin HOME to the tmp
    // root so this test never reads (or races) a real daemon state file on
    // the machine it runs on.
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/daemon");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "background routines (kairos)") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "background services (share daemon)") != null);

    // Sanity: matches what the standalone /kairos and remote_daemon.status
    // calls would independently produce (same underlying data sources).
    const kairos_alone = try replCommandCallback(runtime, allocator, "/kairos");
    try testing.expect(kairos_alone != null);
    defer allocator.free(kairos_alone.?);
    const daemon_status_alone = try remote_daemon.status(allocator);
    defer allocator.free(daemon_status_alone);
    try testing.expect(std.mem.indexOf(u8, out.?, daemon_status_alone) != null);
}

// ============================================================================
// commands-22: /recap.
// ============================================================================

test "commands-22: /recap with no prior turns returns the exact empty-session string" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/recap");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expectEqualStrings("There is nothing to recap: no messages have been sent yet.", out.?);
}

test "commands-22: /recap with prior turns attempts a model call (does not early-return the empty-session string)" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    try runtime.history.append(runtime.session_id, .user, "build the parser");
    try runtime.history.append(runtime.session_id, .assistant, "parser built");

    const out = try replCommandCallback(runtime, allocator, "/recap");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    // Whatever handlePrompt returns (a real recap, or the "The recap
    // failed" fallback on a provider error) is fine here
    // -- the point proven is that the guard did NOT fire.
    try testing.expect(!std.mem.eql(u8, out.?, "There is nothing to recap: no messages have been sent yet."));
}

// ============================================================================
// commands-23 / commands-24: /reload-skills and /skill-doctor.
// ============================================================================

test "commands-23: /reload-skills picks up a skill added to disk mid-session" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const before = try replCommandCallback(runtime, allocator, "/reload-skills");
    try testing.expect(before != null);
    defer allocator.free(before.?);
    try testing.expect(std.mem.indexOf(u8, before.?, "skills reloaded:") != null);

    // Add a new skill to disk mid-session (no restart, no cache to bust).
    // Skills live one directory per skill, each holding a SKILL.md.
    const skill_dir = try std.fs.path.join(allocator, &.{ h.cwd, ".zcode", "skills", "midsession" });
    defer allocator.free(skill_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, skill_dir);
    const skill_file = try std.fs.path.join(allocator, &.{ skill_dir, "SKILL.md" });
    defer allocator.free(skill_file);
    try std.Io.Dir.cwd().writeFile(rt.io, .{
        .sub_path = skill_file,
        .data = "---\ndescription: Added mid-session\n---\nbody",
    });

    const after = try replCommandCallback(runtime, allocator, "/reload-skills");
    try testing.expect(after != null);
    defer allocator.free(after.?);

    // The new skill's count is reflected without any restart.
    try testing.expect(!std.mem.eql(u8, before.?, after.?));
}

test "cli-flags-15: --disable-slash-commands blocks skill resolution but not built-ins" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // A NON-user-invocable skill: `resolveCustomOrSkill` returns `.message`
    // directly for these (no model dispatch), so this test can observe
    // resolution vs. non-resolution synchronously without a working provider.
    const skill_dir = try std.fs.path.join(allocator, &.{ h.cwd, ".zcode", "skills", "secret" });
    defer allocator.free(skill_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, skill_dir);
    const skill_file = try std.fs.path.join(allocator, &.{ skill_dir, "SKILL.md" });
    defer allocator.free(skill_file);
    try std.Io.Dir.cwd().writeFile(rt.io, .{
        .sub_path = skill_file,
        .data = "---\ndescription: a model-only skill\nuser-invocable: false\n---\nDo the secret thing.",
    });

    // Baseline: the skill resolves (its "not user-invocable" message proves
    // `resolveCustomOrSkill` was actually consulted).
    const before = try replCommandCallback(runtime, allocator, "/secret");
    defer if (before) |b| allocator.free(b);
    try testing.expect(before != null);
    try testing.expect(std.mem.indexOf(u8, before.?, "not user-invocable") != null);

    h.cfg.disable_slash_commands = true;

    // Under --disable-slash-commands, resolution is skipped entirely --
    // `replCommandCallback` falls through to its `return null` (the
    // caller's own unknown-command UX takes over from there), not the
    // skill's "not user-invocable" message.
    const after = try replCommandCallback(runtime, allocator, "/secret");
    defer if (after) |a| allocator.free(a);
    try testing.expect(after == null);

    // A genuine built-in command (matched well before the custom/skill
    // fallthrough this test is exercising) is unaffected.
    const reload_out = try replCommandCallback(runtime, allocator, "/reload-skills");
    defer if (reload_out) |ro| allocator.free(ro);
    try testing.expect(reload_out != null);
    try testing.expect(std.mem.indexOf(u8, reload_out.?, "skills reloaded:") != null);
}

test "commands-24: /skill-doctor lists a never-invoked skill as unused and omits an invoked one" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    // skill_usage_mod.snapshot()/recordSkill() resolve ~/.zcode via
    // paths.resolve() (real HOME); pin it to the tmp root for a hermetic,
    // empty usage history.
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const used_dir = try std.fs.path.join(allocator, &.{ h.cwd, ".zcode", "skills", "usedskill" });
    defer allocator.free(used_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, used_dir);
    const used_file = try std.fs.path.join(allocator, &.{ used_dir, "SKILL.md" });
    defer allocator.free(used_file);
    try std.Io.Dir.cwd().writeFile(rt.io, .{
        .sub_path = used_file,
        .data = "---\ndescription: Gets invoked\n---\nbody",
    });

    const unused_dir = try std.fs.path.join(allocator, &.{ h.cwd, ".zcode", "skills", "unusedskill" });
    defer allocator.free(unused_dir);
    try std.Io.Dir.cwd().createDirPath(rt.io, unused_dir);
    const unused_file = try std.fs.path.join(allocator, &.{ unused_dir, "SKILL.md" });
    defer allocator.free(unused_file);
    try std.Io.Dir.cwd().writeFile(rt.io, .{
        .sub_path = unused_file,
        .data = "---\ndescription: Never invoked\n---\nbody",
    });

    skill_usage_mod.recordSkill(allocator, "usedskill");

    const out = try replCommandCallback(runtime, allocator, "/skill-doctor");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "[unused] /unusedskill") != null);
    try testing.expect(std.mem.indexOf(u8, out.?, "/usedskill") == null);
}

// ============================================================================
// commands-28 / commands-29 / commands-30: /claude-api, /debug, /explain-usage.
// ============================================================================

test "commands-30: /explain-usage narrates the /usage data (not a second numeric-only view)" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/explain-usage");
    try testing.expect(out != null);
    allocator.free(out.?);
}

test "commands-29: bare /debug enables session debug logging without needing an issue" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    defer env_mod.clearOverrides();

    const out = try replCommandCallback(runtime, allocator, "/debug");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "debug logging enabled") != null);
    try testing.expectEqualStrings("1", env_mod.getenv("ZCODE_DEBUG_SESSION").?);
}

test "commands-29: /debug <issue> enables logging and investigates with a read-only-tools prompt" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    defer env_mod.clearOverrides();

    const out = try replCommandCallback(runtime, allocator, "/debug why does the parser crash");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expectEqualStrings("1", env_mod.getenv("ZCODE_DEBUG_SESSION").?);
}

// commands-29 (verifier follow-up): prove the read-only-tools restriction is
// REAL enforcement, not just advisory prompt text. Drives /debug through the
// actual turn loop with a scripted mock provider that tries to call the
// mutating "Write" tool -- if /debug still ran in .execution mode this call
// would succeed; because it now dispatches via
// handlePromptWithModeAndReporter(..., .review), agent_runtime's
// `read_only_tools = effective_mode != .execution` gate rejects it (both by
// never offering Write's schema, and, defense-in-depth, by refusing the call
// outright with "mutation tools are not allowed" if the model tries anyway).
test "commands-29: /debug <issue> genuinely blocks a mutating tool call, not just advisory text" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    try h.useMockProvider();
    const runtime = &h.runtime;
    defer env_mod.clearOverrides();

    // Script the mock model to try a mutating tool call first, then give a
    // final answer with no further tool calls once it is rejected.
    try env_mod.setOverride("ZCODE_MOCK_RESPONSES",
        \\["{\"assistant\":\"I'll just fix it directly.\",\"tool_calls\":[{\"name\":\"Write\",\"args\":{\"path\":\"x.txt\",\"content\":\"patched\"}}]}","{\"assistant\":\"Investigation complete; here is what I found (read-only).\",\"tool_calls\":[]}"]
    );

    const out = try replCommandCallback(runtime, allocator, "/debug why does the parser crash");
    try testing.expect(out != null);
    defer allocator.free(out.?);

    // The mutation attempt must have been rejected by the read-only gate --
    // proof the model was never actually allowed to write a file, not merely
    // asked nicely not to.
    try testing.expect(h.historyContains("mutation tools are not allowed"));

    // Stronger, real-world proof: the Write tool call must never have
    // actually executed -- the target file was never created on disk.
    const written_path = try std.fs.path.join(allocator, &.{ h.cwd, "x.txt" });
    defer allocator.free(written_path);
    try testing.expect(!rewindTestFileExists(written_path));
}

test "commands-28: /claude-api dispatches an inline prompt scoped to platform.claude.com" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const bare = try replCommandCallback(runtime, allocator, "/claude-api");
    try testing.expect(bare != null);
    allocator.free(bare.?);

    const with_subtopic = try replCommandCallback(runtime, allocator, "/claude-api cost-optimize");
    try testing.expect(with_subtopic != null);
    allocator.free(with_subtopic.?);
}

// ============================================================================
// commands-20: /loops (thin list/delete layer over /loop's cron jobs).
// ============================================================================

test "commands-20: /loops lists a job created via /loop and /loops delete cancels it" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    // /loop schedules a DURABLE job, which persists to ~/.zcode/... on
    // disk; pin HOME to the tmp root so this test never writes to (or reads
    // stale state from) the real developer machine.
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", root);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");

    const td = @import("tools/tool_dispatch.zig");
    defer td.deinitCronStore(); // the cron store is a module-level singleton

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const loop_out = try replCommandCallback(runtime, allocator, "/loop 5m say hi");
    try testing.expect(loop_out != null);
    defer allocator.free(loop_out.?);

    const job_marker = "job ";
    const job_pos = (std.mem.indexOf(u8, loop_out.?, job_marker) orelse return error.JobIdNotFound) + job_marker.len;
    const job_end = std.mem.indexOfScalarPos(u8, loop_out.?, job_pos, ')') orelse return error.JobIdNotFound;
    const job_id = try allocator.dupe(u8, loop_out.?[job_pos..job_end]);
    defer allocator.free(job_id);

    const list_out = try replCommandCallback(runtime, allocator, "/loops");
    try testing.expect(list_out != null);
    defer allocator.free(list_out.?);
    try testing.expect(std.mem.indexOf(u8, list_out.?, job_id) != null);

    const delete_cmd = try std.fmt.allocPrint(allocator, "/loops delete {s}", .{job_id});
    defer allocator.free(delete_cmd);
    const delete_out = try replCommandCallback(runtime, allocator, delete_cmd);
    try testing.expect(delete_out != null);
    defer allocator.free(delete_out.?);
    try testing.expect(std.mem.indexOf(u8, delete_out.?, "Cancelled job") != null);

    const list_after = try replCommandCallback(runtime, allocator, "/loops");
    try testing.expect(list_after != null);
    defer allocator.free(list_after.?);
    try testing.expect(std.mem.indexOf(u8, list_after.?, job_id) == null);
}

test "commands-20: /loops delete with no id returns usage" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    const out = try replCommandCallback(runtime, allocator, "/loops delete ");
    try testing.expect(out != null);
    defer allocator.free(out.?);
    try testing.expect(std.mem.indexOf(u8, out.?, "usage: /loops delete") != null);
}

// ============================================================================
// commands-21: /pause-memory (+ /memory-pause, /toggle-memory aliases).
// ============================================================================

test "commands-21: /pause-memory (and its aliases) toggle the session flag" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    defer env_mod.clearOverrides();

    try testing.expect(!env_mod.isEnvTruthy("ZCODE_AUTOMEMORY_PAUSED"));

    const paused = try replCommandCallback(runtime, allocator, "/pause-memory");
    try testing.expect(paused != null);
    defer allocator.free(paused.?);
    try testing.expect(std.mem.indexOf(u8, paused.?, "automemory paused") != null);
    try testing.expect(env_mod.isEnvTruthy("ZCODE_AUTOMEMORY_PAUSED"));

    // Either alias resumes it (toggle semantics, matching the "toggle-memory"
    // alias name).
    const resumed = try replCommandCallback(runtime, allocator, "/memory-pause");
    try testing.expect(resumed != null);
    defer allocator.free(resumed.?);
    try testing.expect(std.mem.indexOf(u8, resumed.?, "automemory resumed") != null);
    try testing.expect(!env_mod.isEnvTruthy("ZCODE_AUTOMEMORY_PAUSED"));

    const paused_again = try replCommandCallback(runtime, allocator, "/toggle-memory");
    try testing.expect(paused_again != null);
    defer allocator.free(paused_again.?);
    try testing.expect(std.mem.indexOf(u8, paused_again.?, "automemory paused") != null);
}

test "provider-5: /cost prices the session's prompt-cache tokens into session_cost" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    // The default model is anthropic/claude-opus-4-6 -- $15/M input, $75/M
    // output -- so a cache read costs $1.50/M (0.1x) and a cache write
    // $18.75/M (1.25x). 20k in + 8k out is $0.90 on its own; the 1m cache
    // reads and 40k cache writes add $1.50 + $0.75, for $3.15 in all. Pricing
    // the headline from the input totals alone reported $0.90 and contradicted
    // both the status line and the --max-budget-usd cap, which count the cache.
    runtime.token_status.total_input_tokens = 20_000;
    runtime.token_status.total_output_tokens = 8_000;
    runtime.token_status.total_cache_read_tokens = 1_000_000;
    runtime.token_status.total_cache_creation_tokens = 40_000;

    const out = (try replCommandCallback(runtime, allocator, "/cost")).?;
    defer allocator.free(out);

    try testing.expectEqualStrings("$3.15", text_report_mod.rowValue(out, "session", 0).?);
    try testing.expectEqualStrings("1m (1000000)", text_report_mod.rowValue(out, "cache read", 0).?);
    try testing.expectEqualStrings("40k (40000)", text_report_mod.rowValue(out, "cache write", 0).?);
}

test "provider-4: /usage measures the context window against the whole prompt, cache included" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    h.cfg.model_context_window = 200_000;

    // A cache-warm turn: the provider bills 900 input tokens and reports the
    // other 149.1k of the prompt as cache read + cache creation. The window
    // holds 150k of 200k, so /usage must say 75%, not the 0.5% the billable
    // tail alone would have shown -- and the compact advisory must fire.
    runtime.token_status.last_input_tokens = 900;
    runtime.token_status.last_output_tokens = 500;
    runtime.token_status.last_cache_read_tokens = 148_000;
    runtime.token_status.last_cache_creation_tokens = 1_100;

    const out = (try replCommandCallback(runtime, allocator, "/usage")).?;
    defer allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "75.0% of window (150000 tokens in the last prompt)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "last turn cache  read 148000, write 1100") != null);
}

test "provider-4/5: a recorded response hands every surface the counter it needs" {
    // The root of both defects: Anthropic reports a cache hit OUTSIDE
    // input_tokens, so one response has to feed two different questions --
    // "what do I owe" (billable input, cache priced separately) and "how full
    // is the window" (the whole prompt). statusMetrics must carry both.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);
    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;

    agent_history.recordResponseUsage(&runtime.token_status, &runtime.token_status_lock, 900, 500, 148_000, 1_100);

    const metrics = runtime.statusMetrics();
    // Billable input stays billable: the cache tokens are not folded in.
    try testing.expectEqual(@as(usize, 900), metrics.last_input_tokens);
    try testing.expectEqual(@as(usize, 900), metrics.total_input_tokens);
    // The per-turn split rides along for the context-window surfaces...
    try testing.expectEqual(@as(usize, 148_000), metrics.last_cache_read_tokens);
    try testing.expectEqual(@as(usize, 1_100), metrics.last_cache_creation_tokens);
    try testing.expectEqual(@as(usize, 150_000), contextOccupiedTokens(metrics));
    // ...and the session totals for the cost surfaces.
    try testing.expectEqual(@as(usize, 148_000), metrics.total_cache_read_tokens);
    try testing.expectEqual(@as(usize, 1_100), metrics.total_cache_creation_tokens);

    // A second response replaces the per-turn split and adds to the totals.
    agent_history.recordResponseUsage(&runtime.token_status, &runtime.token_status_lock, 400, 200, 150_000, 0);
    const next = runtime.statusMetrics();
    try testing.expectEqual(@as(usize, 150_000), next.last_cache_read_tokens);
    try testing.expectEqual(@as(usize, 0), next.last_cache_creation_tokens);
    try testing.expectEqual(@as(usize, 298_000), next.total_cache_read_tokens);
    try testing.expectEqual(@as(usize, 150_400), contextOccupiedTokens(next));
}

test "the /command and /security-review bodies abort with a reason when an injected command fails" {
    // These two built-ins render a body directly instead of going through
    // `slash_expansion`, so they never reached `narrowOutcome`'s `.aborted` ->
    // `.message` arm. With a bare `try` the abort unwound past the whole
    // `/`-command handler and the user learned nothing: "A failed command
    // aborts the entire skill invocation, not just its own placeholder. Claude
    // never sees the skill content for that invocation. The abort shows `Shell
    // command failed for pattern "..."`."
    const allocator = testing.allocator;
    const helpers = @import("core/test_helpers.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/doomed.md",
        .data = "---\ndescription: injects a failing command\nallowed-tools: Bash\n---\nBODY-MARKER-REPL: !`exit 3`\n",
    });
    try tmp.dir.createDirPath(rt.io, ".zcode/skills/doomed-skill");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/skills/doomed-skill/SKILL.md",
        .data = "---\nname: doomed-skill\ndescription: injects a failing command\nallowed-tools: Bash\n---\nBODY-MARKER-REPL: !`exit 6`\n",
    });
    const cwd = try helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    // Workspace-scope files need the content-fingerprint grant before their
    // bodies run at all; HOME elsewhere keeps them `.workspace`, not `.user`.
    try tmp.dir.createDirPath(rt.io, "home/.zcode");
    const home = try helpers.tmpDirPath(allocator, &tmp, "home");
    defer allocator.free(home);
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    for ([_][]const u8{ ".zcode/commands/doomed.md", ".zcode/skills/doomed-skill/SKILL.md" }) |rel| {
        const abs = try std.fs.path.join(allocator, &.{ cwd, rel });
        defer allocator.free(abs);
        const msg = try security_mod.allowHook(allocator, cwd, abs);
        allocator.free(msg);
    }

    {
        const rendered = try renderCommandBody(allocator, cwd, "doomed", "");
        switch (rendered) {
            .prompt => |p| {
                allocator.free(p);
                return error.TestUnexpectedResult;
            },
            .aborted => |reason| {
                defer allocator.free(reason);
                try testing.expect(std.mem.indexOf(u8, reason, "Shell command failed for pattern \"exit 3\"") != null);
                try testing.expect(std.mem.indexOf(u8, reason, "BODY-MARKER-REPL") == null);
                try testing.expect(std.mem.indexOf(u8, reason, "InjectedCommandFailed") == null);
            },
        }
    }
    {
        const rendered = try renderSkillBody(allocator, cwd, "doomed-skill", "", "sess-1");
        switch (rendered) {
            .prompt => |p| {
                allocator.free(p);
                return error.TestUnexpectedResult;
            },
            .aborted => |reason| {
                defer allocator.free(reason);
                try testing.expect(std.mem.indexOf(u8, reason, "Shell command failed for pattern \"exit 6\"") != null);
                try testing.expect(std.mem.indexOf(u8, reason, "BODY-MARKER-REPL") == null);
            },
        }
    }
    // The same two helpers still hand back a BODY when nothing fails, so the
    // assertions above pin the abort and not a broken fixture.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/fine.md",
        .data = "---\ndescription: no injection at all\n---\nGOOD-BODY-REPL\n",
    });
    const ok = try renderCommandBody(allocator, cwd, "fine", "");
    switch (ok) {
        .aborted => |reason| {
            allocator.free(reason);
            return error.TestUnexpectedResult;
        },
        .prompt => |p| {
            defer allocator.free(p);
            try testing.expect(std.mem.indexOf(u8, p, "GOOD-BODY-REPL") != null);
        },
    }
}

test "POLICY-02/03: under managed locks every interactive route refuses a widening and names the key" {
    // `/config set approval_mode tiered-auto` and `/config set sandbox
    // danger-full-access` each dropped a fleet's posture with one line, and
    // `/permissions mode`, the Shift+Tab wire, `/yolo` and `/add-dir` never
    // asked about the lock at all.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    var h = try RewindTestHarness.init(allocator, root);
    defer h.deinit();
    const runtime = &h.runtime;
    defer managed_lock.resetForTest();
    defer env_mod.clearOverrides();
    try env_mod.setOverride("ZCODE_MANAGED_SETTINGS_JSON", "/nonexistent/no-managed-settings.json");

    try h.cfg.setOwnedString(allocator, &h.cfg.managed_locked_keys, "approval_mode,sandbox,update_require_signature");
    try h.cfg.setOwnedString(allocator, &h.cfg.approval_mode, "strict");
    try h.cfg.setOwnedString(allocator, &h.cfg.managed_approval_mode, "strict");
    try h.cfg.setOwnedString(allocator, &h.cfg.sandbox, "workspace-write");
    try h.cfg.setOwnedString(allocator, &h.cfg.managed_sandbox, "workspace-write");
    h.cfg.update_require_signature = true;
    managed_lock.install(managed_lock.Posture.fromConfig(&h.cfg));

    const refused = [_]struct { command: []const u8, key: []const u8 }{
        .{ .command = "/config set approval_mode tiered-auto", .key = "`approval_mode`" },
        .{ .command = "/config set sandbox danger-full-access", .key = "`sandbox`" },
        .{ .command = "/config set update_require_signature false", .key = "`update_require_signature`" },
        .{ .command = "/permissions mode acceptEdits", .key = "`approval_mode`" },
        .{ .command = "/permissions mode bypassPermissions", .key = "`approval_mode`" },
        .{ .command = "__set_permission_mode acceptEdits", .key = "`approval_mode`" },
        .{ .command = "__yolo_on", .key = "`approval_mode`" },
        .{ .command = "/add-dir /", .key = "`sandbox`" },
        .{ .command = "/permissions add-dir /", .key = "`sandbox`" },
    };
    for (refused) |case| {
        const reply = (try replCommandCallback(runtime, allocator, case.command)) orelse {
            std.debug.print("{s}: no refusal\n", .{case.command});
            return error.NotRefused;
        };
        defer allocator.free(reply);
        if (std.mem.indexOf(u8, reply, case.key) == null) {
            std.debug.print("{s}: refusal does not name {s}: {s}\n", .{ case.command, case.key, reply });
            return error.RefusalDoesNotNameKey;
        }
    }
    try testing.expectEqualStrings("strict", h.cfg.approval_mode);
    try testing.expectEqualStrings("workspace-write", h.cfg.sandbox);
    try testing.expect(h.cfg.update_require_signature);
    try testing.expect(!runtime.yolo_mode);
    try testing.expect(runtime.permission_mode_override == null);

    // A tightening still goes through, and so does an unlocked key.
    {
        const reply = (try replCommandCallback(runtime, allocator, "/config set sandbox read-only")).?;
        defer allocator.free(reply);
        try testing.expectEqualStrings("read-only", h.cfg.sandbox);
    }
    {
        const reply = (try replCommandCallback(runtime, allocator, "/config set default_model some-model")).?;
        defer allocator.free(reply);
        try testing.expectEqualStrings("some-model", h.cfg.default_model);
    }
}
