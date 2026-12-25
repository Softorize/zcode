const std = @import("std");
const std_io = @import("std_io.zig");
const rt = @import("zcode_runtime");
const paths = @import("paths.zig");
const security = @import("security.zig");
const display_safe = @import("display_safe.zig");
const clock = @import("clock.zig");
const hook_config = @import("hook_config.zig");
const hook_matcher = @import("hook_matcher.zig");
const hook_io = @import("hook_io.zig");
const hook_event = @import("hook_event.zig");
const hook_output_cap = @import("hook_output_cap.zig");
const hook_notice = @import("hook_notice.zig");
const parse_helpers = @import("parse_helpers.zig");
const settings_sources = @import("settings_sources.zig");
const managed_lock = @import("managed_lock.zig");
const child_stop = @import("child_stop.zig");
const session_env = @import("session_env.zig");
const env_mod = @import("env.zig");
const trace_context = @import("trace_context.zig");
const hook_exec_prompt = @import("hook_exec_prompt.zig");
const hook_exec_http = @import("hook_exec_http.zig");
const hook_exec_mcp_tool = @import("hook_exec_mcp_tool.zig");
const mcp_client = @import("../mcp/client.zig");
const async_hook_registry = @import("async_hook_registry.zig");
const hooks_snapshot = @import("hooks_snapshot.zig");
const bare_mode = @import("bare_mode.zig");
const safe_mode = @import("safe_mode.zig");
const restricted_mode = @import("restricted_mode.zig");
const permission_rules = @import("permission_rules.zig");
const session_hooks = @import("session_hooks.zig");
const hook_events = @import("hook_events.zig");
const plugin_hooks = @import("plugin_hooks.zig");
const plugins = @import("plugins.zig");
const repo_root = @import("repo_root.zig");
const project_dir_mod = @import("project_dir.zig");
const session_worktree = @import("session_worktree.zig");
const terminate = @import("terminate.zig");
/// cli-flags-14: scoped so `-d, --debug hooks` (or `api,hooks`) can select
/// hook-execution traces specifically -- see providers/common.zig's `log_api`
/// for the matching `.api` half of the reference's own example filter.
const log_hooks = std.log.scoped(.hooks);

/// The live dispatch layer now routes every lifecycle event through the full
/// reference event set (`hook_event.Event`) rather than the old 3-variant enum.
/// Only the 3 tool events have an on-disk `.sh` file form; all other events
/// dispatch purely via settings.json hooks (see `filenameForEvent` / `list`).
pub const HookEvent = hook_event.Event;

/// Task 8 (hooks-08): default command-hook execution timeout (ms). Mirrors the
/// reference `TOOL_HOOK_EXECUTION_TIMEOUT_MS` (utils/hooks.ts:877-879), which is
/// 10 minutes. Applied when a command/file hook does not pin its own `timeout`.
/// The prompt/agent/http defaults live next to their executors
/// (hook_exec_prompt.PROMPT_TIMEOUT_MS / AGENT_TIMEOUT_MS,
/// hook_exec_http.HTTP_TIMEOUT_MS); `typeDefaultTimeoutMs` selects per type,
/// and `computeTimeoutMs` then lowers it on the events that lower it.
pub const COMMAND_HOOK_TIMEOUT_MS: u64 = 600_000;

/// The per-TYPE default execution timeout (ms) for a hook that pins no
/// `timeout` of its own: command/script = 10 min, prompt = 30s, agent = 60s,
/// http/mcp_tool = 10 min.
///
/// Split out of `computeTimeoutMs` so the type half and the event half of the
/// documented default are each testable on their own.
fn typeDefaultTimeoutMs(hook_type: hook_config.HookType) u64 {
    return switch (hook_type) {
        .command => COMMAND_HOOK_TIMEOUT_MS,
        .prompt => hook_exec_prompt.PROMPT_TIMEOUT_MS,
        .agent => hook_exec_prompt.AGENT_TIMEOUT_MS,
        .http => hook_exec_http.HTTP_TIMEOUT_MS,
        // hooks-permissions-missed-163: a script file is a local process, same
        // default budget as a command.
        .script => COMMAND_HOOK_TIMEOUT_MS,
        // hooks-permissions-06: an MCP tool call is a network round-trip to an
        // already-connected server; matches the http hook default.
        .mcp_tool => hook_exec_http.HTTP_TIMEOUT_MS,
    };
}

/// The lowered default (ms) a few EVENTS impose on a hook that pins no
/// `timeout`, or null when the event leaves the per-type default alone.
///
/// hooks.md, common fields, `timeout`: "Defaults: 600 for `command`, `http`,
/// and `mcp_tool`; 30 for `prompt`; 60 for `agent`. Claude Code **lowers the
/// default to 30 on `UserPromptSubmit`, `PreModelSwitch`, and
/// `PostModelSwitch`, and to 10 on `MessageDisplay`**."
///
/// All four are events the user is actively waiting through: the prompt has
/// been submitted and nothing can start until the hook returns, the model
/// switch is a keystroke away from feeling stuck, and `MessageDisplay` runs
/// between the assistant's message being ready and the user seeing it -- which
/// is why it has the shortest default of any event. The 10-minute `command`
/// default is a backstop for work inside a turn; here it would be a hang.
///
/// `SessionEnd` is deliberately absent. Its budget is not a lowered per-hook
/// default but a SHARED one across the event's whole hook set, which a longer
/// per-hook `timeout` raises rather than overrides -- see
/// `SESSION_END_DEFAULT_BUDGET_MS` and `ExitBudget`.
fn eventDefaultTimeoutMs(event: HookEvent) ?u64 {
    return switch (event) {
        .message_display => 10_000,
        .user_prompt_submit, .pre_model_switch, .post_model_switch => 30_000,
        else => null,
    };
}

/// Resolve the effective execution timeout (ms) for a hook. A non-null
/// `timeout_s` (the parsed `timeout` field, in seconds) always overrides; with
/// none, the per-type default applies, LOWERED by the event's own default where
/// the event has one. Pure helper so both halves of the default are
/// unit-testable without spawning anything.
///
/// `@min` rather than a plain override because the documentation says the event
/// "lowers the default": a `prompt` hook already defaults to 30s, so
/// `UserPromptSubmit` leaves it where it is, while `MessageDisplay` takes it
/// down to 10s along with every other type. An event default must never be able
/// to hand a hook MORE time than its type would have given it.
pub fn computeTimeoutMs(event: HookEvent, hook_type: hook_config.HookType, timeout_s: ?u32) u64 {
    const base = typeTimeoutMs(hook_type, timeout_s);
    if (timeout_s != null) return base;
    const event_default = eventDefaultTimeoutMs(event) orelse return base;
    return @min(base, event_default);
}

/// The same resolution WITHOUT the per-event lowering: the declared `timeout`,
/// or the per-type default.
///
/// The one caller is the `async` / `asyncRewake` spawn path, and the reason is
/// the same `timeout` row: "Claude Code doesn't enforce it on a command hook
/// you run with `async: true`." Nothing waits on a backgrounded hook, so the
/// value the async registry holds is a leak backstop rather than a budget the
/// user is sitting through -- which is the whole justification for the lowered
/// event defaults. Cutting a backgrounded `MessageDisplay` hook off after ten
/// seconds would apply an enforcement the documentation says is not applied.
pub fn typeTimeoutMs(hook_type: hook_config.HookType, timeout_s: ?u32) u64 {
    if (timeout_s) |s| return @as(u64, s) * 1000;
    return typeDefaultTimeoutMs(hook_type);
}

/// The SessionEnd exit budget, in milliseconds, when nothing raises it.
///
/// env-vars, `CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS`: "Override the time
/// budget in milliseconds for SessionEnd hooks. The value is also the timeout
/// for each hook that sets no timeout of its own. Applies to session exit ...
/// By default the budget is 1.5 seconds, automatically raised to the highest
/// per-hook timeout configured in settings files, up to 60 seconds. Timeouts
/// on plugin-provided hooks do not raise the budget."
///
/// It exists because SessionEnd runs while the user is waiting for the process
/// to go away. Every other event's hooks run inside a turn, where the ordinary
/// 10-minute command default is a backstop; at exit it would be a hang, so the
/// default here is short and only a settings file -- never a plugin -- may
/// lengthen it.
pub const SESSION_END_DEFAULT_BUDGET_MS: u64 = 1_500;

/// The ceiling on the AUTOMATIC raise: "automatically raised to the highest
/// per-hook timeout configured in settings files, **up to 60 seconds**". An
/// explicit `CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS` is not bound by it --
/// that value is the operator stating the budget outright, which is the one
/// thing the variable is for.
pub const SESSION_END_MAX_RAISED_BUDGET_MS: u64 = 60_000;

/// The documented override/ceiling for the SessionEnd budget.
pub const SESSION_END_BUDGET_ENV = "CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS";

/// `CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS` as a budget, or null when it does
/// not state one -- unset, unparseable, or `0`.
///
/// A non-numeric value is ignored rather than fatal: a typo in an env var must
/// not change whether or how fast a session exits.
///
/// `0` is ignored the same way, which round 23 had the other way round. It read
/// `0` as the operator asking for the session to exit without running a hook at
/// all, and that is not the documented behaviour -- the documentation describes
/// the variable only as an override of "the time budget in milliseconds for
/// SessionEnd hooks", with no special value -- nor is it the observed one.
/// Observed black-box, with a `SessionEnd` hook that marks its start, sleeps six
/// seconds and marks its finish, and the variable set to `0`:
///
///   * with `timeout: 30` on the hook in a settings file, the hook ran to
///     completion and wrote its finish marker (whole run 9.3s), so the budget
///     was at least six seconds -- which only the automatic raise explains;
///   * with no per-hook timeout, the hook started and was cut off before the
///     six seconds were up (whole run 2.3s), which is the 1.5s default.
///
/// Both arms are the ordinary default-and-raise rule, i.e. a `0` that was not
/// honoured at all. The `hooks` scenario
/// `sessionend-hooks-timeout-env-zero-is-ignored` pins the first arm, which is
/// the one no budget the variable could have set explains: every such budget is
/// at most zero, and a hook cut off at zero cannot have slept for six seconds.
fn sessionEndBudgetEnvMs() ?u64 {
    const raw = env_mod.getenv(SESSION_END_BUDGET_ENV) orelse return null;
    const ms = std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return null;
    return if (ms == 0) null else ms;
}

/// `forEachConfiguredDefs` visitor that answers "how high may the SessionEnd
/// exit budget be raised?".
///
/// Only a def from a settings file counts, which is the whole discriminator
/// the documented last sentence asks for: "Timeouts on plugin-provided hooks
/// do not raise the budget." Without it an installed plugin could hold a
/// session open on exit for as long as its own `timeout` asked, which is
/// exactly the thing a budget exists to stop -- and it is not a thing the user
/// configured, which is why a plugin's value is the one that does not count.
///
/// Session-scoped (skill / agent frontmatter) registrations do not raise it
/// either: the sentence names settings FILES, and frontmatter is no more the
/// operator's own statement of an exit budget than a plugin's manifest is.
const SessionEndBudgetProbe = struct {
    highest_settings_timeout_ms: u64 = 0,

    fn visit(
        self: *SessionEndBudgetProbe,
        allocator: std.mem.Allocator,
        defs: []const hook_config.HookDef,
        origin: DefOrigin,
    ) !void {
        _ = allocator;
        if (origin != .settings) return;
        for (defs) |def| {
            if (def.event != .session_end) continue;
            const secs = def.timeout_s orelse continue;
            const ms = @as(u64, secs) * std.time.ms_per_s;
            if (ms > self.highest_settings_timeout_ms) self.highest_settings_timeout_ms = ms;
        }
    }
};

/// What a hook child may spend on BEING CREATED, over and above the budget its
/// dispatch shares -- one allowance for the whole dispatch, not one per hook.
///
/// A budget bounds how long a hook RUNS. It cannot also bound how long the
/// operating system takes to turn a file on disk into a running process,
/// because that cost is not the hook's and is not even roughly bounded by the
/// budget. Measured on macOS 15 (x86_64), with nothing else running:
///
///   * `sh -c '<a script executed for the first time>'` -- 1300-1600 ms before
///     the script's first line runs. The parent's `posix_spawn` returns in
///     ~15 ms; the rest is paid inside the child, after the spawn, by the
///     system's first-execution check on a newly written executable.
///   * the same script a second time -- ~37 ms.
///   * `sh -c 'exit 0'` -- ~25 ms, so it is the fresh FILE and not the shell.
///
/// That check also SERIALIZES across processes: six of them each exec'ing a
/// fresh script at the same moment saw their first instruction run 0.7, 1.1,
/// 1.5, 1.9, 2.3 and 2.6 seconds after their own spawn. So the cost is not
/// even bounded per process -- it grows with how many other processes are
/// starting -- which is the other half of why no budget can be the right
/// number to bound it with.
///
/// So the first execution of a freshly installed hook script costs about as
/// much as the entire documented 1.5-second SessionEnd default. Charged to the
/// budget, that is not "the hook was slow": the child is killed inside the
/// loader, before its first line, and a hook the user configured silently does
/// not run at all -- every time, on the run right after they install it, and
/// then again on any machine under load. `ExitBudget` already keeps hook
/// DISCOVERY out of the budget for exactly this reason, and keeps the payload
/// temp file and the env map out of it at the spawn; process creation belongs
/// on the same side of that line.
///
/// The parent cannot observe the instant the child's first instruction runs --
/// there is nothing to wait on between `posix_spawn` returning and the hook's
/// own first write -- so the allowance is a constant rather than a
/// measurement. 1000 ms is chosen to be large enough that the 1.5-second
/// default plus the allowance clears the measured first-exec cost with room to
/// spare, and small enough to stay BELOW the smallest documented budget, so the
/// budget is still the term that decides when a hook is cut off: a hook that
/// gets going and then overruns is killed at its budget as before, and the
/// worst case a session can be held open at exit is budget + allowance.
pub const HOOK_SPAWN_ALLOWANCE_MS: u64 = 1_000;

/// A wall-clock budget one dispatch's whole hook set shares.
///
/// Mutable and passed by pointer (`HookContext.exit_budget`) because the
/// deadline is armed LAZILY, on the first hook that is actually about to run,
/// and not when the dispatch starts. That distinction is the difference
/// between a budget and a coin toss: between `run` and the first spawn sit the
/// policy snapshot, the legacy `.sh` scan, every settings file in every scope,
/// the trust fingerprints and -- the expensive one -- plugin discovery, and
/// with the deadline armed up front a 1.5-second budget could be entirely
/// spent before any hook existed, so the hook was handed 1ms and killed before
/// its first line. The documented budget is "the time budget for SessionEnd
/// hooks", not for finding them.
///
/// Once armed it is absolute, so the hooks after the first get only what their
/// predecessors left -- which is what makes it one budget for the set rather
/// than a per-hook allowance repeated N times. `startup_ms` is shared the same
/// way, for the same reason.
pub const ExitBudget = struct {
    /// What the whole set gets, from the moment the first hook runs.
    total_ms: u64,
    /// Absolute monotonic deadline, null until the first `remainingMs` call
    /// arms it.
    deadline_ns: ?u64 = null,
    /// What is left of the dispatch's ONE process-creation allowance. See
    /// `HOOK_SPAWN_ALLOWANCE_MS` for why it exists and why it is not part of
    /// the budget. Shared across the set so a dispatch with four cold hooks
    /// cannot add four allowances to the exit.
    startup_ms: u64 = HOOK_SPAWN_ALLOWANCE_MS,

    /// Milliseconds left, arming the budget on first use.
    pub fn remainingMs(self: *ExitBudget) u64 {
        const now = clock.monotonicNanos();
        const deadline = self.deadline_ns orelse {
            self.deadline_ns = now +| (self.total_ms *| std.time.ns_per_ms);
            return self.total_ms;
        };
        return if (deadline > now) (deadline - now) / std.time.ns_per_ms else 0;
    }

    /// The wall clock ONE hook of this dispatch gets between the spawn request
    /// and the kill: its own timeout bounded by what is left of the budget,
    /// plus what is left of the shared startup allowance.
    ///
    /// Takes the hook's ALREADY-clamped timeout rather than clamping again, so
    /// `remainingMs` (which arms the budget) is called exactly once per hook
    /// and the two numbers cannot disagree about how much was left.
    pub fn waitMs(self: *const ExitBudget, clamped_timeout_ms: u64) u64 {
        return clamped_timeout_ms +| self.startup_ms;
    }

    /// Charge the shared startup allowance for whatever this hook spent BEYOND
    /// its clamped timeout -- the part of the wall clock that only process
    /// creation can explain.
    ///
    /// A hook that got going promptly overruns nothing and leaves the allowance
    /// untouched for its successors; a hook that spent a second in the loader
    /// takes that second out of it, so the set as a whole can overrun the
    /// budget by at most one allowance however many hooks it has.
    pub fn chargeStartup(self: *ExitBudget, spent_ms: u64, clamped_timeout_ms: u64) void {
        self.startup_ms -|= spent_ms -| clamped_timeout_ms;
    }
};

/// Bound one hook's own timeout by what is left of the dispatch's shared
/// budget, when there is one.
///
/// The whole of the documented budget rule falls out of this `@min`:
///
///   * a hook that declares no timeout of its own carries the per-type
///     default (10 minutes for a command), so the budget is what it actually
///     gets -- "the value is also the timeout for each hook that sets no
///     timeout of its own";
///   * a hook that declares MORE than the budget is cut off at the budget --
///     the env var "outranks" a per-hook value instead of being a floor under
///     it;
///   * a hook that declares LESS keeps its own shorter timeout, because the
///     budget is a ceiling and never a grant;
///   * and with several hooks, each one is bounded by the time its
///     predecessors left, which is what makes the budget a budget rather than
///     a per-hook allowance repeated N times.
///
/// Floored at 1ms rather than 0: an exhausted budget means "stop now", and
/// `std.process.run` is handed this as a duration, where 0 is the one value
/// whose meaning ("no wait at all" vs "no limit") is not worth depending on.
/// A 1ms hook is reaped as soon as it is up, which is the same observable
/// outcome -- `timed_out`, a non-blocking error -- as not running it.
///
/// What this produces is the hook's RUN time, which is not the whole wall clock
/// `runCommandWithStdin` waits: `ExitBudget.waitMs` adds the dispatch's shared
/// process-creation allowance on top, so an exhausted budget still cannot kill
/// a hook inside the loader. See `HOOK_SPAWN_ALLOWANCE_MS`.
///
/// `remaining_ms` rather than an `*ExitBudget`, so the precedence is pure and
/// unit-testable without a clock or a spawn.
pub fn clampToExitBudget(timeout_ms: u64, remaining_ms: ?u64) u64 {
    const remaining = remaining_ms orelse return timeout_ms;
    return @max(1, @min(timeout_ms, remaining));
}

/// What is left of `ctx`'s shared budget, or null when this dispatch has none.
fn exitBudgetRemainingMs(ctx: HookContext) ?u64 {
    const budget = ctx.exit_budget orelse return null;
    return budget.remainingMs();
}

/// The timeout ONE hook of this dispatch actually gets: its declared `timeout`
/// or its per-type default, bounded by what is left of the dispatch's shared
/// exit budget.
///
/// One expression, because the first cut of the exit budget was three
/// unrelated ones. `mcp_tool` and `command`/`script` clamped; `http`, `prompt`
/// and `agent` each derived their timeout inside their own executor from `def`
/// alone and never saw the budget, so a `SessionEnd` http hook kept the
/// ten-minute `HTTP_TIMEOUT_MS` default and held the process open at exit for
/// the exact ten minutes the budget exists to prevent. Every executor now
/// takes its timeout as a required parameter and derives nothing, and this is
/// the only function that produces one.
///
/// Called at the point of dispatch rather than once above the switch, because
/// `remainingMs` ARMS the budget on first use: arming it earlier would charge
/// the allowlist reads and the payload build to a 1.5-second budget, which is
/// the same mistake `ExitBudget` documents at the `run` level.
fn dispatchTimeoutMs(ctx: HookContext, def: hook_config.HookDef) u64 {
    return clampToExitBudget(computeTimeoutMs(ctx.event, def.hook_type, def.timeout_s), exitBudgetRemainingMs(ctx));
}

/// The wall-clock budget this session's SessionEnd hooks share, in ms.
///
/// See `SESSION_END_DEFAULT_BUDGET_MS` for the documented rule. The order here
/// IS that precedence, and the env var is a CEILING rather than a floor: an
/// operator who bounds how long a session takes to exit needs that bound to
/// outrank whatever a settings file asked for, not to be the minimum under it.
/// So the variable returns outright, before the settings scan is even paid
/// for.
///
/// Errors in the walk degrade to "nothing raises it", i.e. the short default:
/// an unreadable settings file must not be able to lengthen the exit.
pub fn sessionEndBudgetMs(allocator: std.mem.Allocator, cwd: []const u8) u64 {
    if (sessionEndBudgetEnvMs()) |ms| return ms;
    var probe: SessionEndBudgetProbe = .{};
    forEachConfiguredDefs(allocator, cwd, &probe) catch {};
    const raised = @min(probe.highest_settings_timeout_ms, SESSION_END_MAX_RAISED_BUDGET_MS);
    return @max(SESSION_END_DEFAULT_BUDGET_MS, raised);
}

/// The documented cap on consecutive Stop/SubagentStop blocks.
pub const STOP_HOOK_BLOCK_CAP_ENV = "CLAUDE_CODE_STOP_HOOK_BLOCK_CAP";

/// env-vars, `CLAUDE_CODE_STOP_HOOK_BLOCK_CAP`: "Maximum number of consecutive
/// times a Stop or SubagentStop hook may block the turn from ending before
/// Claude Code overrides it and ends the turn anyway (default: 8)."
pub const STOP_HOOK_BLOCK_CAP_DEFAULT: u32 = 8;

/// How many consecutive times a Stop hook's block may be honoured.
///
/// The cap is on BLOCKING, not on firing: at the cap the hook still runs --
/// carrying `stop_hook_active`, true by then for any cap above 0, which is the
/// whole point of that field -- and it is its `exit 2` that is overridden,
/// because the documented behaviour is that zcode "overrides it and ends the
/// turn anyway", not that the hook stops being called.
///
/// Only Stop is affected in practice. The documented sentence names
/// SubagentStop too, but a subagent's turn is never resumed by a blocking hook
/// here (`depth > 0` skips Stop outright and the SubagentStop dispatch on the
/// parent is fire-and-forget), so there is no count to cap on that side.
///
/// `0` is honoured as itself: an operator who writes it is saying a Stop hook
/// may never hold a turn open, so the hook fires once and its block is
/// ignored. An unparseable value falls back to the default rather than being
/// fatal -- a typo in an env var must not change whether a turn can end.
pub fn stopHookBlockCap() u32 {
    const raw = env_mod.getenv(STOP_HOOK_BLOCK_CAP_ENV) orelse return STOP_HOOK_BLOCK_CAP_DEFAULT;
    return std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t\r\n"), 10) catch STOP_HOOK_BLOCK_CAP_DEFAULT;
}

pub const HookScope = enum {
    user,
    workspace,
    project,
    local,
    policy,
};

pub const HookSpec = struct {
    event: HookEvent,
    scope: HookScope,
    path: []u8,

    pub fn deinit(self: *HookSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

pub const HookContext = struct {
    event: HookEvent,
    cwd: []const u8,
    tool_name: []const u8 = "",
    tool_args: []const u8 = "",
    tool_output: []const u8 = "",
    tool_success: bool = false,
    // Non-tool lifecycle discriminating fields (Task 3). Each event uses only
    // the field(s) that apply: SessionStart -> source; UserPromptSubmit ->
    // prompt; Notification -> message/title; PreCompact -> trigger; SessionEnd
    // -> reason. Some of them also drive matcher selection -- see
    // `matchFieldFor`, which is asked only about the events the documented
    // matcher table gives a field for. `prompt` is NOT one of them:
    // UserPromptSubmit has no matcher support.
    source: []const u8 = "",
    prompt: []const u8 = "",
    message: []const u8 = "",
    title: []const u8 = "",
    trigger: []const u8 = "",
    reason: []const u8 = "",
    /// PostCompact's `compact_summary`: "the conversation summary generated by
    /// the compact operation". Set by the compaction site from the snapshot's
    /// handoff summary; empty everywhere else, which for THIS event still
    /// emits the key (see `buildEventPayload`'s `.post_compact` arm).
    compact_summary: []const u8 = "",
    // TaskCreated / TaskCompleted (swarm-tasks-15). The task id and subject are
    // carried so a TaskCreated hook can inspect the freshly-created task and
    // veto it (exit 2 -> block, which deletes the task). They are emitted on the
    // payload as `task_id`/`task_subject`. Neither event has matcher support,
    // so the hook scopes itself by reading the payload, not with a `matcher`.
    task_id: []const u8 = "",
    task_subject: []const u8 = "",
    /// Suppress the universal `continue: false` stop latch for THIS dispatch.
    ///
    /// The latch is deliberately event-agnostic (see "the universal
    /// `continue: false` stop latch" below), and the docs name exactly one
    /// place where the field is ignored instead: "On a `TaskUpdate` call,
    /// Claude Code ignores `continue: false`" (hooks#taskcompleted-decision-
    /// control). That is a property of the CALL the hook fired on, not of the
    /// event -- the same TaskCompleted hook firing at the end of a teammate's
    /// turn, or on a `TaskOutput` call, does honour `continue: false` ("the
    /// teammate goes idle with the task still in progress") -- so the opt-out
    /// lives on the context the firing site builds and defaults to off for
    /// everything else. `runTaskCompletedHook` therefore takes it as an
    /// argument rather than asserting a value: TaskCompleted has three firing
    /// sites and only one of them is a `TaskUpdate` call (see
    /// `task.TaskCompletedGate`).
    ignore_continue_false: bool = false,
    // hooks-permissions-10: Notification's required, separate category field
    // (distinct from `message`, the free-text body). See hook_io.LifecycleFields'
    // doc comment.
    notification_type: []const u8 = "",
    // hooks-permissions-09: the reference's always-present base fields (`Se`
    // schema: session_id/transcript_path/permission_mode/agent_id/prompt_id on
    // EVERY hook call). Populated by the two owned emission-point files
    // (agent_runtime.zig / agent_tools.zig); every other caller (including
    // every pre-existing test) leaves these at their zero value, which
    // `hook_io.writeBaseFields` treats as "omit the field" so no existing
    // payload shape changes.
    session_id: []const u8 = "",
    transcript_path: []const u8 = "",
    permission_mode: []const u8 = "",
    agent_id: []const u8 = "",
    prompt_id: []const u8 = "",
    /// The agent's resolved frontmatter `name` -- "Agent name (for example,
    /// `"Explore"` or `"security-reviewer"`). Present when the session uses
    /// `--agent` or the hook fires inside a subagent." It is also the field a
    /// `SubagentStart` matcher selects on, which the docs are explicit about:
    /// "For custom subagents, this is the name field from the agent's
    /// frontmatter, not the filename." Empty when no agent is active, which
    /// `hook_io.writeBaseFields` treats as "omit the key".
    agent_type: []const u8 = "",
    // hooks-permissions-09: per-event tool extensions. `tool_use_id` is
    // documented on every tool-shaped event (pre/post/post-failure/
    // permission-request/permission-denied); `duration_ms` on
    // post-tool-use/post-tool-use-failure only (the caller simply never sets
    // it for other events).
    tool_use_id: []const u8 = "",
    duration_ms: ?u64 = null,
    // hooks-permissions-04: `PostToolBatch`-only. A pre-built, already-valid
    // JSON array literal -- see `hook_io.buildPostToolBatchPayload`'s doc
    // comment for why the caller (not this module) assembles each element.
    tool_calls_json: []const u8 = "",
    // hooks-permissions-03: the remaining lifecycle events' discriminating
    // fields (verified against the reference's zod schemas). `source` above
    // already covers SessionStart AND ConfigChange (same JSON key, different
    // enum values). `file_path` is shared by ConfigChange (optional),
    // InstructionsLoaded (required), and FileChanged (required).
    file_path: []const u8 = "",
    // InstructionsLoaded only.
    memory_type: []const u8 = "",
    load_reason: []const u8 = "",
    // CwdChanged: the cwd BEFORE the change.
    old_cwd: []const u8 = "",
    /// The directory the event moved INTO, when an event reports a cwd that is
    /// NOT the one its hooks are discovered from.
    ///
    /// `ctx.cwd` is the hook-SETTINGS-DISCOVERY root: `runDispatch` resolves
    /// every hook source from it (`list(allocator, ctx.cwd)`, the
    /// `hooks_snapshot` policy gate, `security.isHookTrusted`, and -- the one
    /// that bites -- `settings_sources.sourcePath`, where project scope is the
    /// single non-walking path `{cwd}/.claude/settings.json`). CwdChanged used
    /// to dispatch with `.cwd` set to the directory the shell had just cd'd
    /// into, so the moment a `cd sub/dir` happened the project's own
    /// `.claude/settings.json` was no longer on the lookup path and the
    /// CwdChanged hook configured in it was never found -- the event fired
    /// into an empty hook set, which is indistinguishable from not firing at
    /// all. Callers therefore keep `.cwd` at the project root and put the moved
    /// directory here.
    ///
    /// It is also what the payload's top-level `cwd` reports (see
    /// `buildEventPayload`), matching the reference's CwdChanged example, where
    /// `cwd` and `new_cwd` are both the directory just moved into.
    new_cwd: []const u8 = "",
    // FileChanged only: "change" | "add" | "unlink".
    file_change_event: []const u8 = "",
    /// UserPromptExpansion only: `"slash_command"` for a skill or custom
    /// command, `"mcp_prompt"` for an MCP server prompt. `command_name` is the
    /// name the user typed (the documented matcher target -- "command name |
    /// your skill or command names"); `command_args` is everything after the
    /// first space. The raw `/name args` line travels in `prompt`, the same
    /// carrier UserPromptSubmit uses, because it is the same JSON key.
    expansion_type: []const u8 = "",
    command_name: []const u8 = "",
    command_args: []const u8 = "",
    // TeammateIdle only.
    teammate_name: []const u8 = "",
    team_name: []const u8 = "",
    // WorktreeCreate only (the worktree's logical name).
    worktree_name: []const u8 = "",
    // WorktreeRemove only (the removed worktree's absolute path).
    worktree_path: []const u8 = "",
    // hooks-permissions-02 (corrected semantics): StopFailure fields -- see
    // `hook_io.LifecycleFields`'s doc comment and agent_runtime.zig's
    // `fireStopFailureHook` for the full correction from the original gap
    // guess ("a Stop hook's own execution failed") to the reference's actual
    // semantics ("fires instead of Stop when an API error ended the turn").
    error_message: []const u8 = "",
    error_details: []const u8 = "",
    /// The final assistant text of the turn (or, on SubagentStop, of the
    /// delegated run) that just ended. Carried by Stop, SubagentStop and
    /// StopFailure, which is the whole reason it exists: "hooks that need the
    /// final assistant text of the current turn should use
    /// `last_assistant_message` on Stop and SubagentStop instead of reading
    /// the transcript", because "the transcript file is written
    /// asynchronously and may lag the in-memory conversation". A hook that
    /// read the transcript instead would race the writer and sometimes see
    /// the previous turn's answer.
    last_assistant_message: []const u8 = "",
    /// Stop / SubagentStop's loop guard: true when this dispatch is happening
    /// because a Stop hook already blocked once and the turn was resumed.
    /// Plain `bool` rather than `?bool` because the two events that carry it
    /// always carry it -- `buildEventPayload` emits `false` on a first stop
    /// rather than omitting the key, so the documented
    /// `if (.stop_hook_active) exit 0` guard can be written at all.
    stop_hook_active: bool = false,
    /// A wall-clock budget EVERY hook of this dispatch shares, after which no
    /// hook of it keeps running.
    ///
    /// It is not a per-hook timeout -- those stay `def.timeout_s` /
    /// `computeTimeoutMs` -- but a ceiling over the whole set: each hook is
    /// bounded by whichever of the two is smaller, and the ones that run last
    /// get only what the ones before them left. That is what makes it
    /// expressible that "the value is also the timeout for each hook that
    /// sets no timeout of its own" and that the budget caps a hook which
    /// asked for longer, in one rule rather than two.
    ///
    /// Every hook TYPE is bound by it -- `dispatchTimeoutMs` is the single
    /// producer of a hook's timeout and every executor takes one rather than
    /// deriving its own. One caveat worth stating rather than glossing: for a
    /// `prompt`/`agent` hook the number becomes the model call's IDLE budget
    /// on the provider transport (see `hook_exec_prompt.hookAdapterOverrides`),
    /// so it bounds a provider that goes quiet -- the hang a hook at session
    /// exit actually risks -- and not one that keeps dribbling bytes.
    ///
    /// Set by `run` for SessionEnd, where the user is waiting on the process
    /// to exit (see `SESSION_END_DEFAULT_BUDGET_MS`), and null everywhere
    /// else -- every other event's hooks run inside a turn and keep the
    /// ordinary per-type defaults. A caller may pass one explicitly; `run`
    /// then leaves it alone.
    ///
    /// A POINTER, and the one mutable thing on this context, because the
    /// budget has to be shared across the dispatch's hooks rather than copied
    /// per hook -- see `ExitBudget`. It points at storage owned by `run`'s
    /// frame, which outlives the whole dispatch.
    exit_budget: ?*ExitBudget = null,
    /// SubagentStop only: the finished subagent's OWN transcript path, which
    /// is a different file from `transcript_path` (the main session's) and
    /// lives in the nested `subagents/` folder `session/store.zig` resolves
    /// a marked subagent session into.
    agent_transcript_path: []const u8 = "",
    // MessageDisplay only: the batch's `index`/`final`/`delta` plus the
    // message's own `message_id`. See `hook_io.LifecycleFields` for the
    // documented meaning of each, and `agent_runtime.fireMessageDisplayHook`
    // for why zcode emits exactly one batch per message.
    //
    // `message_final` is an optional bool rather than a plain `bool` so a
    // caller that never touches it emits no `final` key at all, instead of a
    // misleading `"final":false` on every other event's payload.
    message_id: []const u8 = "",
    message_index: ?u32 = null,
    message_final: ?bool = null,
    message_delta: []const u8 = "",
    /// hooks-permissions-06: an opaque handle to the live, already-connected
    /// MCP client registry (`mcp.Client`), threaded through so an `mcp_tool`
    /// hook can actually invoke the configured server/tool instead of always
    /// degrading to "no bridge is connected". Cast back to `*mcp.Client` by
    /// `mcpToolInvoker` below. Kept `*anyopaque` (rather than importing the
    /// concrete type into every `HookContext` field list) so the vast
    /// majority of call sites that never fire an `mcp_tool` hook stay
    /// unaffected. Null at every call site with no live client (most unit
    /// tests) -- `processDef` then falls back to the documented non-blocking
    /// error, exactly as before this field existed.
    mcp_ctx: ?*anyopaque = null,
    /// Elicitation / ElicitationResult. `mcp_server_name` is the event's
    /// documented matcher target ("The matcher field matches against the MCP
    /// server name"), which is why it is a field of its own and not folded
    /// into `message`: a matcher has to select on the server, and the
    /// free-text `message` is what the server is asking.
    ///
    /// `elicitation_action` / `elicitation_content_json` are ElicitationResult
    /// input (the response about to be sent back); the rest are Elicitation
    /// input. See `hook_io.LifecycleFields` for the per-event field lists.
    mcp_server_name: []const u8 = "",
    elicitation_mode: []const u8 = "",
    elicitation_url: []const u8 = "",
    elicitation_id: []const u8 = "",
    requested_schema_json: []const u8 = "",
    elicitation_action: []const u8 = "",
    elicitation_content_json: []const u8 = "",
};

/// True for the tool-shaped events: the 3 original events with an on-disk
/// `.sh` file form and a `tool_name`/`tool_args` payload, plus (hooks-
/// permissions-01) `PermissionRequest`/`PermissionDenied`, which the
/// reference documents as matching on "Tool name" exactly like PreToolUse/
/// PostToolUse (bundled hooks doc table) even though they have no on-disk
/// file form of their own. Everything else is a non-tool lifecycle event
/// that dispatches purely via settings.json and matches on a single
/// discriminating field instead of a tool name.
fn isToolEvent(event: HookEvent) bool {
    return switch (event) {
        .pre_tool_use, .post_tool_use, .post_tool_use_failure, .permission_request, .permission_denied => true,
        // PreSkillShellCommand's subject is a command, so it carries the tool
        // payload shape (`tool_name` "Bash", `tool_input` the command string)
        // and matches like a tool event -- `Bash(git *)` selects on the
        // command itself.
        .pre_skill_shell_command => true,
        else => false,
    };
}

/// The two non-tool events whose matched field is a filesystem path or a
/// free-text error message. Their matcher lists split on `|` only, so a comma
/// or a space inside the value is matched literally.
///
/// `processDef` reaches this only for `StopFailure`: FileChanged is split out
/// ahead of it into `matchesFileChanged`, which needs to pick the compared
/// field per segment. It stays listed here because the property is true of
/// both and the predicate is about the matcher GRAMMAR, not the dispatch.
fn pipeOnlyMatchEvent(event: HookEvent) bool {
    return switch (event) {
        .file_changed, .stop_failure => true,
        else => false,
    };
}

/// The single field value a non-tool event's `matcher` is tested against
/// (`hook_matcher.matchesField`). SessionStart matches its `source`,
/// Notification its `notification_type` (hooks-permissions-10 -- the
/// reference's documented matcher target, not the free-text `message`),
/// PreCompact its `trigger`, SessionEnd its `reason`. Events without a
/// meaningful discriminator return "" (which `matchesField` treats as "match
/// unless the matcher is a concrete value").
///
/// Only asked about an event with matcher support: the eleven that have none
/// skip the matcher branch entirely (`hook_event.hasMatcherSupport`), so this
/// function deliberately carries no arm for them. It used to answer `prompt`
/// for UserPromptSubmit and `task_subject` for TaskCreated/TaskCompleted,
/// which the documented matcher table contradicts -- all three are listed
/// under "no matcher support ... always fires on every occurrence", and a
/// value here could only ever narrow a hook the docs say nothing narrows.
fn matchFieldFor(ctx: HookContext) []const u8 {
    return switch (ctx.event) {
        .session_start => ctx.source,
        .notification => ctx.notification_type,
        // Setup's documented matcher is "which CLI flag triggered setup",
        // values `init` and `maintenance` -- the same `trigger` carrier
        // PreCompact matches on. Without this arm Setup fell to `else => ""`,
        // which `matchesField` reads as "match unless the matcher is a
        // concrete value": a `{"matcher": "init"}` Setup hook could never be
        // selected, so the only two matcher values the docs define were both
        // dead.
        // PostCompact is listed here beside PreCompact because the docs give
        // it the same matcher: "The same matcher values apply as for
        // `PreCompact`" -- `manual` after `/compact`, `auto` after an
        // auto-compaction. Without this arm it fell to `else => ""`, which
        // `matchesField` reads as "match unless the matcher is a concrete
        // value", so a `{"matcher": "auto"}` PostCompact hook -- the shape a
        // context-tracking integration uses to log only the automatic
        // compactions -- could never be selected.
        .pre_compact, .post_compact, .setup => ctx.trigger,
        .session_end => ctx.reason,
        // hooks-permissions-03: reference matchFieldFor (bundle offset
        // ~20940163) -- ConfigChange matches `source`, InstructionsLoaded
        // matches `load_reason`, FileChanged matches `file_path`.
        // CwdChanged/TeammateIdle/WorktreeCreate/WorktreeRemove are not in
        // that switch (fall to its `default: return` -- no discriminator),
        // matching this function's own `else => ""` below.
        .config_change => ctx.source,
        .instructions_loaded => ctx.load_reason,
        // FileChanged's matcher is matched against "the changed file's
        // BASENAME", not the whole path -- the documented value `data.csv`
        // has to select a change to `/Users/me/proj/data.csv`, and the
        // documented payload `file_path` is an absolute path. Matching the
        // full path meant every literal-filename matcher (the only kind this
        // event's docs describe) selected nothing the moment the watcher
        // started reporting real absolute paths.
        //
        // This is the value for a matcher segment that is a bare FILENAME.
        // A segment carrying a directory component is matched against the
        // cwd-relative path instead -- see `matchesFileChanged`, which is the
        // only caller for this event and picks between the two per segment.
        .file_changed => std.fs.path.basename(ctx.file_path),
        // The matcher table's UserPromptExpansion row: "command name | your
        // skill or command names". Without this arm the event fell to
        // `else => ""`, so a `{"matcher": "deploy"}` hook -- the exact shape
        // the docs' own example uses to gate `/deploy` -- could never select.
        .user_prompt_expansion => ctx.command_name,
        // hooks-permissions-02 (corrected): StopFailure matches `error`.
        .stop_failure => ctx.error_message,
        // Both subagent lifecycle events match the agent TYPE: the
        // documented matcher values are "`general-purpose`, `Explore`,
        // `Plan`, custom agent names, or plugin-scoped names", and "For
        // custom subagents, this is the name field from the agent's
        // frontmatter, not the filename". With no arm here they fell to
        // `else => ""`, which `matchesField` reads as "match unless the
        // matcher is a concrete value" -- so every
        // `"matcher": "<agent-name>"` subagent hook selected nothing and
        // silently never ran.
        .subagent_start, .subagent_stop => ctx.agent_type,
        // Both elicitation events match the MCP SERVER NAME: "The matcher
        // field matches against the MCP server name", and the matcher table
        // gives the values as "your configured MCP server names". With no arm
        // here they fell to `else => ""`, which `matchesField` reads as
        // "match unless the matcher is a concrete value" -- so the
        // `{"matcher": "<server>"}` form the documented example uses to scope
        // a hook to one server selected nothing and the hook never ran.
        .elicitation, .elicitation_result => ctx.mcp_server_name,
        else => "",
    };
}

/// Does a `FileChanged` matcher select this change?
///
/// The event's `matcher` "serves two roles" -- it builds the watch list AND it
/// filters which hook groups run -- so the two halves have to agree about what
/// one segment MEANS. This function is where that agreement lives.
///
///   * A segment with no path separator is a filename, so it is compared to
///     the changed file's basename: the documented `data.csv` has to select a
///     change to `/Users/me/proj/data.csv`, because the payload's `file_path`
///     is absolute.
///   * A segment that carries a directory component is, on the watch-list
///     side, resolved against the working directory -- `src/config.ts`
///     registers a watch on `<cwd>/src/config.ts`. So here it is compared to
///     the changed file's path RELATIVE to the working directory. Matching
///     such a segment against the basename made it watch exactly the right
///     file and then never select the change it had asked for: `config.ts`
///     vs `src/config.ts` is a miss, so the hook could not run.
///   * An absolute segment is compared to the absolute path.
///
/// Each segment is still globbed (`hook_matcher.matchesFieldPipeOnly`), so a
/// `*.zig` filter and a `src/**/*.ts` filter both work -- they just contribute
/// nothing to the watch list, which is `fileChangedWatchNames`' half of the
/// same rule.
fn matchesFileChanged(matcher: []const u8, ctx: HookContext) bool {
    const m = std.mem.trim(u8, matcher, " \t");
    // An omitted matcher is no filter, exactly as `matchesFieldPipeOnly`
    // reads it.
    if (m.len == 0) return true;
    var it = std.mem.splitScalar(u8, m, '|');
    while (it.next()) |seg| {
        const s = std.mem.trim(u8, seg, " \t");
        if (s.len == 0) continue;
        if (std.mem.eql(u8, s, "*")) return true;
        const value = if (std.fs.path.isAbsolute(s))
            ctx.file_path
        else if (std.mem.indexOfAny(u8, s, "/\\") != null)
            relativeToCwd(ctx.cwd, ctx.file_path)
        else
            matchFieldFor(ctx);
        if (hook_matcher.matchesFieldPipeOnly(s, value)) return true;
    }
    return false;
}

/// `path` with a leading `cwd` prefix removed, so a `/`-bearing FileChanged
/// matcher is compared to the same cwd-relative spelling the watch list
/// resolved it from. A path that is not under `cwd` (or is already relative)
/// comes back unchanged -- there is no relative spelling to compare, and
/// mangling it into one would be worse than letting the segment miss.
fn relativeToCwd(cwd: []const u8, path: []const u8) []const u8 {
    if (cwd.len == 0) return path;
    if (!std.mem.startsWith(u8, path, cwd)) return path;
    var rest = path[cwd.len..];
    if (rest.len == 0) return path;
    // The prefix has to end on a segment boundary, or this is a sibling whose
    // name merely starts with `cwd` -- `/a/bc` is not under `/a/b`. The
    // boundary separator can belong to either side.
    if (rest[0] == '/' or rest[0] == '\\') {
        rest = rest[1..];
    } else if (cwd[cwd.len - 1] != '/' and cwd[cwd.len - 1] != '\\') {
        return path;
    }
    if (rest.len == 0) return path;
    return rest;
}

/// hooks-permissions-09: assemble `ctx`'s always-present base fields into the
/// shape both builders share. Shared by the tool and lifecycle branches below
/// so the two payload shapes stay in sync.
fn baseFieldsFor(ctx: HookContext) hook_io.HookBaseFields {
    return .{
        .session_id = ctx.session_id,
        .transcript_path = ctx.transcript_path,
        .permission_mode = ctx.permission_mode,
        .agent_id = ctx.agent_id,
        .prompt_id = ctx.prompt_id,
        .agent_type = ctx.agent_type,
    };
}

/// Build the per-event stdin payload. Tool events use the tool builder;
/// non-tool events use the lifecycle builder, emitting only their relevant
/// discriminating field(s).
fn buildEventPayload(allocator: std.mem.Allocator, ctx: HookContext) ![]u8 {
    const name = hook_event.canonicalName(ctx.event);
    // The payload's top-level `cwd`. `ctx.cwd` is the hook-settings-discovery
    // root (see `HookContext.new_cwd`), which for every event but CwdChanged is
    // also the directory to report. When a caller supplies `new_cwd` it is
    // reporting a directory the session has moved into, and that is what the
    // payload's `cwd` says -- the reference's CwdChanged example carries the
    // moved-into directory in both `cwd` and `new_cwd`.
    // bench-r19: ...and when the session has MOVED into a worktree, the
    // directory to report is the worktree root rather than the discovery
    // root -- "cwd follows Claude". See `sessionCwd`.
    const payload_cwd = if (ctx.new_cwd.len > 0) ctx.new_cwd else sessionCwd(ctx);
    // hooks-permissions-04: PostToolBatch has neither a single tool_name/
    // tool_input pair (it is NOT `isToolEvent`, matched like Setup/
    // StopFailure on an empty discriminator) nor a lifecycle-style single
    // field -- its own `tool_calls` array shape, built separately.
    if (ctx.event == .post_tool_batch) {
        return hook_io.buildPostToolBatchPayload(allocator, payload_cwd, ctx.tool_calls_json, baseFieldsFor(ctx));
    }
    if (isToolEvent(ctx.event)) {
        // PostToolUse / PostToolUseFailure carry the tool's response on stdin so
        // hooks can inspect it (reference: hooks.ts:3465 `tool_response`). PreToolUse
        // (and PermissionRequest/PermissionDenied, which fire before/without a
        // tool result) have no response yet, so pass null.
        const response: ?[]const u8 = switch (ctx.event) {
            .post_tool_use, .post_tool_use_failure => ctx.tool_output,
            else => null,
        };
        // hooks-permissions-09: duration_ms is documented only for
        // PostToolUse/PostToolUseFailure ("Tool execution time in
        // milliseconds"); every other tool-shaped event never sets it.
        const duration_ms: ?u64 = switch (ctx.event) {
            .post_tool_use, .post_tool_use_failure => ctx.duration_ms,
            else => null,
        };
        return hook_io.buildToolEventPayloadFull(
            allocator,
            name,
            ctx.tool_name,
            ctx.tool_args,
            payload_cwd,
            response,
            ctx.tool_success,
            baseFieldsFor(ctx),
            .{ .tool_use_id = ctx.tool_use_id, .reason = ctx.reason, .duration_ms = duration_ms },
        );
    }
    var fields: hook_io.LifecycleFields = .{};
    switch (ctx.event) {
        .session_start => fields.source = nonEmptyOrNull(ctx.source),
        .user_prompt_submit => fields.prompt = nonEmptyOrNull(ctx.prompt),
        .notification => {
            fields.message = nonEmptyOrNull(ctx.message);
            fields.title = nonEmptyOrNull(ctx.title);
            fields.notification_type = nonEmptyOrNull(ctx.notification_type);
        },
        // Setup's documented input is the common fields "plus a `trigger`
        // field set to either `"init"` or `"maintenance"`".
        .pre_compact, .setup => fields.trigger = nonEmptyOrNull(ctx.trigger),
        // "In addition to the common input fields, PostCompact hooks receive
        // `trigger` and `compact_summary`." Without this arm PostCompact fell
        // to the switch's `else`, which sets nothing, so the event shipped
        // neither of the two fields its docs define -- a PostCompact hook
        // could not tell a manual `/compact` from an auto-compaction, and the
        // summary it exists to log was not on the payload at all.
        //
        // `compact_summary` is emitted unconditionally (not through
        // `nonEmptyOrNull`): the documented payload always carries the key,
        // and omitting it when the summarizer produced nothing would make
        // "the compaction summarised nothing" indistinguishable from "this
        // CLI does not send the field".
        .post_compact => {
            fields.trigger = nonEmptyOrNull(ctx.trigger);
            fields.compact_summary = ctx.compact_summary;
        },
        .session_end => fields.reason = nonEmptyOrNull(ctx.reason),
        .task_created, .task_completed => {
            fields.task_id = nonEmptyOrNull(ctx.task_id);
            fields.task_subject = nonEmptyOrNull(ctx.task_subject);
        },
        // Elicitation's documented input is the common fields "plus
        // `mcp_server_name`, `message`, and optional `mode`, `url`,
        // `elicitation_id`, and `requested_schema`"; ElicitationResult's is
        // "`mcp_server_name`, `action`, and optional `mode`,
        // `elicitation_id`, and `content`". The whole raw
        // `elicitation/create` params blob used to be handed over as
        // `message` instead, so every documented hook script -- all of which
        // read `.requested_schema.properties`, `.mode` or `.content` -- saw
        // those keys absent and could not tell one request from another.
        .elicitation => {
            fields.mcp_server_name = nonEmptyOrNull(ctx.mcp_server_name);
            fields.message = nonEmptyOrNull(ctx.message);
            fields.elicitation_mode = nonEmptyOrNull(ctx.elicitation_mode);
            fields.elicitation_url = nonEmptyOrNull(ctx.elicitation_url);
            fields.elicitation_id = nonEmptyOrNull(ctx.elicitation_id);
            fields.requested_schema_json = nonEmptyOrNull(ctx.requested_schema_json);
        },
        .elicitation_result => {
            fields.mcp_server_name = nonEmptyOrNull(ctx.mcp_server_name);
            fields.elicitation_action = nonEmptyOrNull(ctx.elicitation_action);
            fields.elicitation_mode = nonEmptyOrNull(ctx.elicitation_mode);
            fields.elicitation_id = nonEmptyOrNull(ctx.elicitation_id);
            fields.elicitation_content_json = nonEmptyOrNull(ctx.elicitation_content_json);
        },
        // hooks-permissions-03: the remaining lifecycle events, wired at
        // their real runtime trigger points in agent_runtime.zig /
        // agent_tools.zig (see each fire*Hook helper's doc comment).
        .teammate_idle => {
            fields.teammate_name = nonEmptyOrNull(ctx.teammate_name);
            fields.team_name = nonEmptyOrNull(ctx.team_name);
        },
        .config_change => {
            fields.source = nonEmptyOrNull(ctx.source);
            fields.file_path = nonEmptyOrNull(ctx.file_path);
        },
        .instructions_loaded => {
            fields.file_path = nonEmptyOrNull(ctx.file_path);
            fields.memory_type = nonEmptyOrNull(ctx.memory_type);
            fields.load_reason = nonEmptyOrNull(ctx.load_reason);
        },
        .cwd_changed => {
            fields.old_cwd = nonEmptyOrNull(ctx.old_cwd);
            // `new_cwd` and the payload's own top-level `cwd` are the same
            // directory (the reference's example carries it in both), so this
            // reads the same `payload_cwd` the envelope does rather than
            // `ctx.cwd`, which is the settings-discovery root.
            fields.new_cwd = nonEmptyOrNull(payload_cwd);
        },
        // The typed-command expansion seam. `prompt` is the raw `/name args`
        // line, under the same JSON key UserPromptSubmit uses.
        .user_prompt_expansion => {
            fields.expansion_type = nonEmptyOrNull(ctx.expansion_type);
            fields.command_name = nonEmptyOrNull(ctx.command_name);
            fields.command_args = nonEmptyOrNull(ctx.command_args);
            fields.prompt = nonEmptyOrNull(ctx.prompt);
        },
        .file_changed => {
            fields.file_path = nonEmptyOrNull(ctx.file_path);
            fields.change_event = nonEmptyOrNull(ctx.file_change_event);
        },
        .worktree_create => fields.worktree_name = nonEmptyOrNull(ctx.worktree_name),
        .worktree_remove => fields.worktree_path = nonEmptyOrNull(ctx.worktree_path),
        // hooks-permissions-02 (corrected semantics): StopFailure -- see
        // agent_runtime.fireStopFailureHook's doc comment for the correction.
        .stop_failure => {
            fields.@"error" = nonEmptyOrNull(ctx.error_message);
            fields.error_details = nonEmptyOrNull(ctx.error_details);
            fields.last_assistant_message = nonEmptyOrNull(ctx.last_assistant_message);
        },
        // Stop / SubagentStop. Both had NO arm at all, so both fell to the
        // `else` below and shipped nothing beyond the common fields -- the two
        // events whose documented input is the reason `last_assistant_message`
        // exists ("hooks that need the final assistant text of the current
        // turn should use `last_assistant_message` on Stop and SubagentStop
        // instead of reading the transcript", since "the transcript file is
        // written asynchronously and may lag the in-memory conversation") sent
        // neither it nor the loop guard every documented Stop hook opens with.
        //
        // `stop_hook_active` is set unconditionally, not filtered the way the
        // string fields are: the key is emitted on every dispatch of these two
        // events, `false` included, because `if .stop_hook_active then exit 0`
        // is the documented way to keep a blocking Stop hook from looping and
        // an absent key makes that test unwritable.
        //
        // `last_assistant_message` IS optional -- a turn that produced no
        // assistant text has no final message to report, and an empty string
        // would read as "the assistant said nothing" rather than "there was
        // nothing to say".
        .stop => {
            fields.stop_hook_active = ctx.stop_hook_active;
            fields.last_assistant_message = nonEmptyOrNull(ctx.last_assistant_message);
        },
        // SubagentStop adds the second transcript: "the `transcript_path` is
        // the main session's transcript, while `agent_transcript_path` is the
        // subagent's own transcript stored in a nested `subagents/` folder."
        // `agent_id` / `agent_type`, the event's other two documented fields,
        // are base fields and already emitted by `writeBaseFields`.
        .subagent_stop => {
            fields.stop_hook_active = ctx.stop_hook_active;
            fields.last_assistant_message = nonEmptyOrNull(ctx.last_assistant_message);
            fields.agent_transcript_path = nonEmptyOrNull(ctx.agent_transcript_path);
        },
        // MessageDisplay: the batch triple plus the message's id. `delta`
        // deliberately does NOT go through `nonEmptyOrNull` -- an empty delta
        // is meaningful ("the final batch's delta is empty when the message
        // ends on a newline"), so the key is emitted whenever the caller
        // supplied the batch at all, rather than dropped for being empty. It
        // is keyed off `index`/`final` so no OTHER event's payload grows a
        // stray `"delta":""`.
        .message_display => {
            fields.message_id = nonEmptyOrNull(ctx.message_id);
            fields.message_index = ctx.message_index;
            fields.message_final = ctx.message_final;
            if (ctx.message_index != null or ctx.message_final != null) {
                fields.message_delta = ctx.message_delta;
            }
        },
        else => {},
    }
    return hook_io.buildLifecycleEventPayload(allocator, name, payload_cwd, fields, baseFieldsFor(ctx));
}

fn nonEmptyOrNull(s: []const u8) ?[]const u8 {
    return if (s.len == 0) null else s;
}

/// Name one over-cap hook string for `hook_output_cap`: which directory its
/// spill file goes in, and the event/carrier pair the filename is built from.
/// A null `dir` means "no session directory was resolvable", which caps the
/// string without writing a file rather than failing the hook.
fn capSite(dir: ?[]const u8, event: HookEvent, label: []const u8) hook_output_cap.Site {
    return .{
        .dir = dir orelse "",
        .event_name = hook_event.canonicalName(event),
        .label = label,
    };
}

/// Permission outcome surfaced from a hook's `hookSpecificOutput.permissionDecision`
/// (hooks-20). `.deny` is the only one the runtime currently blocks on; `.allow`
/// and `.ask` are carried here for the Task 9 permission-engine wiring.
///
/// `.deferred` is the wire value `"defer"`: "ends the turn so the tool can be
/// resumed later, and requires non-interactive mode with the `-p` flag". It is
/// not a shade of `.ask` and not a shade of `.none` -- it is answered ABOVE the
/// permission engine (`agent_tools.executeToolCall`'s `pre_hook_action`
/// switch), which is what makes the documented precedence
/// `deny > defer > ask > allow` hold against a matching allow RULE. Carried as
/// its own value for that reason: while `defer` parsed as `.none`, the call
/// fell through to the ordinary approval flow and an allow rule ran it.
pub const HookPermission = enum { none, allow, deny, ask, deferred };

pub const HookRunResult = struct {
    ran: bool,
    blocked: bool,
    output: []u8,
    trust_path: ?[]u8 = null,
    // hooks-04: the full stdout sync contract, surfaced to consumers. All owned
    // slices are duped onto `allocator` and freed in deinit.
    continue_run: ?bool = null,
    suppress_output: bool = false,
    stop_reason: ?[]u8 = null,
    system_message: ?[]u8 = null,
    additional_context: ?[]u8 = null,
    updated_input: ?[]u8 = null,
    /// The tool result a `PostToolUse` / `PostToolUseFailure` hook asked to
    /// REPLACE the real one with ("Replaces the tool's output with the
    /// provided value before it is sent to Claude"), already flattened into
    /// the text shape zcode's tool-result channel carries -- see
    /// `flattenUpdatedToolOutput`.
    ///
    /// Its own field rather than a fold onto `additional_context`, because
    /// the two are opposites and the docs say so in one sentence:
    /// `decision: "block"` "adds the `reason` next to the tool result. Claude
    /// still sees the original output; to replace it, use
    /// `updatedToolOutput`". A redaction hook that only appends has redacted
    /// nothing.
    ///
    /// Null when the hook sent nothing, and ALSO when what it sent could not
    /// be read as a tool output shape -- "If your replacement value doesn't
    /// match a built-in tool's output shape, Claude can get what the tool
    /// returned instead of your replacement."
    updated_tool_output: ?[]u8 = null,
    /// The same thing from the `updatedMCPToolOutput` spelling, which
    /// "Replaces the output for MCP tools only". Kept apart from the field
    /// above instead of merged into it precisely because of that clause: one
    /// merged carrier would let the MCP-only spelling rewrite a `Bash`
    /// result, which is the one thing its own documentation rules out. The
    /// apply site prefers `updated_tool_output` when both arrive, as the docs
    /// do ("Prefer `updatedToolOutput`, which also works for built-in
    /// tools").
    updated_mcp_tool_output: ?[]u8 = null,
    /// The first user message a `SessionStart` hook supplied: "String used as
    /// the first user message of the session, in non-interactive mode with
    /// the `-p` flag. It becomes the first turn even if you pass no prompt. A
    /// prompt you do pass follows as the next turn."
    ///
    /// Cannot share `additional_context`'s carrier: that one is context
    /// attached to a turn somebody else started, and this one is a turn. The
    /// consumer has to run a model request for it, which is why only the
    /// non-interactive driver reads it (`sdk/headless.zig`).
    ///
    /// Non-null only on `SessionStart` -- every other event drops it, since
    /// no other event documents the field and a `PreToolUse` hook must not be
    /// able to inject a user turn.
    initial_user_message: ?[]u8 = null,
    permission: HookPermission = .none,
    /// Did the answer come from the administrator-owned managed settings file?
    /// Set only by the settings dispatch; see `settleEarly`.
    managed: bool = false,
    permission_reason: ?[]u8 = null,
    /// The `decision.updatedPermissions` array a `PermissionRequest` hook
    /// attached to an `allow`, verbatim JSON. Parsed and dispatched by
    /// `core/permission_updates.zig` at the apply site.
    ///
    /// Its own field rather than a fold onto one of the carriers above,
    /// because it is the only part of a hook's answer that is about the
    /// SESSION rather than about the call being decided: "array of permission
    /// update entries to apply, such as adding an allow rule or changing the
    /// session permission mode". Folding it onto `updated_input` or
    /// `permission_reason` would hand a session-wide grant to a consumer
    /// looking for this one call's arguments.
    ///
    /// Non-null only together with `permission == .allow` on a
    /// `PermissionRequest` -- see `foldPermissionRequestDecision`.
    permission_updates: ?[]u8 = null,
    retry: bool = false,
    /// True when at least one hook that ran for this event FAILED -- a
    /// non-zero exit that is not the event's blocking `2`, a timeout, a
    /// spawn/transport error, a prompt-model error.
    ///
    /// Distinct from `blocked`, which is a verdict the hook deliberately
    /// returned. Under the default `onFailure: "proceed"` a failure is
    /// non-blocking, so `blocked` stays false and the only trace of it used to
    /// be that `output` silently became the hook's STDERR. A caller that reads
    /// `output` as data therefore could not tell a hook's answer from its
    /// death rattle -- which matters for WorktreeCreate, whose documented
    /// contract is that "any non-zero exit code makes worktree creation fail,
    /// whatever your JSON says" and whose stdout IS the worktree path.
    failed: bool = false,
    /// The answer an Elicitation / ElicitationResult hook returned, or null
    /// when no hook answered ("Leave the request to the user | No output,
    /// with exit code 0"). See `ElicitationAnswer`.
    elicitation: ?ElicitationAnswer = null,

    pub fn deinit(self: *HookRunResult, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
        if (self.trust_path) |value| allocator.free(value);
        if (self.stop_reason) |value| allocator.free(value);
        if (self.system_message) |value| allocator.free(value);
        if (self.additional_context) |value| allocator.free(value);
        if (self.updated_input) |value| allocator.free(value);
        if (self.updated_tool_output) |value| allocator.free(value);
        if (self.updated_mcp_tool_output) |value| allocator.free(value);
        if (self.initial_user_message) |value| allocator.free(value);
        if (self.permission_reason) |value| allocator.free(value);
        if (self.permission_updates) |value| allocator.free(value);
        if (self.elicitation) |*value| value.deinit(allocator);
        self.elicitation = null;
    }
};

/// What an Elicitation / ElicitationResult hook answered an MCP server's
/// `elicitation/create` request with. The MCP server receives this verbatim,
/// so it is NOT a permission verdict and never routes through
/// `HookPermission`: an `accept` here hands the server the hook's `content`,
/// it does not approve a tool call.
///
/// `action` is one of `accept` / `decline` / `cancel`. `content` is the raw
/// JSON object of form field values, meaningful only with `accept` ("Answer
/// for the user | `"action": "accept"`, with the form field values in
/// `content`") and null otherwise.
pub const ElicitationAnswer = struct {
    action: []u8,
    content: ?[]u8 = null,

    pub fn deinit(self: *ElicitationAnswer, allocator: std.mem.Allocator) void {
        allocator.free(self.action);
        if (self.content) |c| allocator.free(c);
    }
};

/// The elicitation answer as it is being accumulated across the hooks that
/// matched one request. A `decline` short-circuits dispatch (nothing can
/// override it -- "a decline from one of them overrides an accept or cancel
/// from another"), so this only ever ends up holding the last `accept` or
/// `cancel` a hook returned.
const ElicitationAccumulator = struct {
    answer: ?ElicitationAnswer = null,

    fn set(self: *ElicitationAccumulator, allocator: std.mem.Allocator, action: []const u8, content: ?[]const u8) !void {
        var next: ElicitationAnswer = .{ .action = try allocator.dupe(u8, action) };
        errdefer next.deinit(allocator);
        if (content) |c| next.content = try allocator.dupe(u8, c);
        if (self.answer) |*old| old.deinit(allocator);
        self.answer = next;
    }

    /// Hand the accumulated answer to a `HookRunResult`, leaving nothing
    /// behind to free twice.
    fn take(self: *ElicitationAccumulator) ?ElicitationAnswer {
        const out = self.answer;
        self.answer = null;
        return out;
    }

    fn deinit(self: *ElicitationAccumulator, allocator: std.mem.Allocator) void {
        if (self.answer) |*a| a.deinit(allocator);
        self.answer = null;
    }
};

/// Normalize a hook's `hookSpecificOutput.action` onto the three documented
/// values, or null when it is not one of them (a typo must not silently
/// become an answer the MCP server acts on).
fn normalizeElicitationAction(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "accept")) return "accept";
    if (std.ascii.eqlIgnoreCase(raw, "decline")) return "decline";
    if (std.ascii.eqlIgnoreCase(raw, "cancel")) return "cancel";
    return null;
}

fn isElicitationEvent(event: HookEvent) bool {
    return event == .elicitation or event == .elicitation_result;
}

/// Attach the accumulated elicitation answer to a result that short-circuits
/// dispatch, so an answer an EARLIER hook gave is neither lost nor leaked
/// when a later hook ends dispatch for some unrelated reason (an injected
/// context, a permission decision, a failure).
/// Finish a hook answer that ends the dispatch before the managed hooks, which
/// are last in `sourceOrder`, have run.
///
/// Two rules an administrator relies on:
///
///   * a managed hook always gets its say. Any answer used to end the dispatch,
///     so a user's hook that merely added context kept a managed `deny` hook
///     from running at all. Deny wins over ask, and ask over allow, whichever
///     hook said it.
///   * under a managed `strict` or `manual` approval lock only the managed tier
///     may approve a call, exactly as for `allow` rules. Another hook's `allow`
///     is dropped with the updates it carries; its deny and ask stand.
fn settleEarly(allocator: std.mem.Allocator, ctx: HookContext, gate: hooks_snapshot.Gate, early: HookRunResult, source: ?settings_sources.Source) HookRunResult {
    var out = early;
    if (source) |s| {
        if (s == .policy) {
            out.managed = settings_sources.policySourceIsAdminOwned();
            return dropUnmanagedAllow(allocator, out);
        }
        // Plugin and session hooks (`source == null`) run after the managed
        // ones, which therefore had nothing to say.
        if (!gate.policy_scope_only and !out.blocked and out.permission != .deny) {
            var policy_gate = gate;
            policy_gate.policy_scope_only = true;
            policy_gate.plugin_hooks_allowed = false;
            if (runConfiguredFromSources(allocator, ctx, policy_gate)) |result| {
                var managed = result;
                const overrides = managed.blocked or managed.permission == .deny or
                    (managed.permission == .ask and out.permission != .ask) or
                    managed.continue_run == false;
                if (overrides) {
                    out.deinit(allocator);
                    return managed;
                }
                managed.deinit(allocator);
            } else |_| {}
        }
    }
    return dropUnmanagedAllow(allocator, out);
}

fn dropUnmanagedAllow(allocator: std.mem.Allocator, result: HookRunResult) HookRunResult {
    var out = result;
    if (out.permission != .allow or out.managed) return out;
    if (!managed_lock.allowRulesMustBeManaged(managed_lock.current())) return out;
    out.permission = .none;
    if (out.permission_updates) |u| allocator.free(u);
    out.permission_updates = null;
    if (!warned_hook_allow) {
        warned_hook_allow = true;
        std_io.stderrWriter().print("zcode: a hook answered \"allow\", which has no effect here: approval_mode is locked by managed config, so only managed hooks and rules can approve a call.\n", .{}) catch {};
    }
    return out;
}

/// Once per process: the hook answers the same way on every call.
var warned_hook_allow = false;

fn withElicitation(result: HookRunResult, elicit: *ElicitationAccumulator) HookRunResult {
    var out = result;
    if (out.elicitation == null) out.elicitation = elicit.take();
    return out;
}

/// Normalize the `PermissionRequest` event's own answer spelling onto the
/// carriers every consumer of `HookRunResult` already reads.
///
/// PreToolUse answers with a flat `hookSpecificOutput.permissionDecision`
/// (plus a sibling `updatedInput`). PermissionRequest answers with a nested
/// object instead -- `hookSpecificOutput.decision.{behavior, updatedInput,
/// message}` (hooks#permissionrequest-decision-control) -- so a hook written
/// to the documented contract for THAT event set none of the fields the
/// parser used to surface, and its decision was indistinguishable from a hook
/// that said nothing at all.
///
/// Scoped to the one event that documents the spelling: folding it for every
/// event would let an undocumented `decision` object on some other event
/// start deciding permissions.
///
/// `updatedInput` and `updatedPermissions` are honoured for `allow` only,
/// which is what the field table says of both ("For `"allow"` only"), and
/// `message` for `deny` only. A `behavior` value that is neither is left as
/// `.none` -- an unrecognised verdict must not be read as approval.
///
/// This is also the ONE place that enforces "for `allow` only" for
/// `updatedPermissions`: the raw field is cleared on every path that is not a
/// `PermissionRequest` `allow`, so no later consumer can apply a session-wide
/// permission change that rode in with a `deny`, with an unrecognised
/// behavior, or with some other event's `decision` object.
fn foldPermissionRequestDecision(event: HookEvent, out: *hook_io.Output) void {
    if (event != .permission_request) {
        out.decision_updated_permissions = null;
        return;
    }
    const behavior = out.decision_behavior orelse {
        out.decision_updated_permissions = null;
        return;
    };
    if (std.ascii.eqlIgnoreCase(behavior, "allow")) {
        out.permission_decision = .allow;
        if (out.decision_updated_input) |ui| out.updated_input = ui;
        return;
    }
    out.decision_updated_permissions = null;
    if (std.ascii.eqlIgnoreCase(behavior, "deny")) {
        out.permission_decision = .deny;
        if (out.permission_decision_reason == null) out.permission_decision_reason = out.decision_message;
    }
}

/// Map a parsed `hook_io.PermissionDecision` to the result-facing enum.
fn mapPermission(pd: hook_io.PermissionDecision) HookPermission {
    return switch (pd) {
        .allow => .allow,
        .deny => .deny,
        .ask => .ask,
        .deferred => .deferred,
        .none => .none,
    };
}

/// Dupe an optional borrowed slice onto `allocator`, propagating OOM.
fn dupeOpt(allocator: std.mem.Allocator, s: ?[]const u8) !?[]u8 {
    return if (s) |v| try allocator.dupe(u8, v) else null;
}

pub fn freeList(allocator: std.mem.Allocator, hooks: []HookSpec) void {
    for (hooks) |*hook| hook.deinit(allocator);
    allocator.free(hooks);
}

/// Everything zcode owes a hook subprocess about the process that spawned it,
/// in one call.
///
/// There are three independent hook env builders in this file -- the
/// synchronous command path, the fire-and-forget async path, and the file-hook
/// path -- and each of them spawns something the documented env-var table
/// calls a "hook command". A variable that reaches one of the three and not
/// the others is worse than one that reaches none, because a notifier or an
/// audit script then behaves differently depending on which builder happened
/// to run it. So the set lives here rather than being spelled three times:
///
///   * `CLAUDECODE=1` -- "an agent spawned you" (`env.putSubprocessMarker`);
///   * `CLAUDE_PID` -- "Claude Code sets this to its own process ID in the
///     subprocesses it spawns: Bash and PowerShell tool commands and hook
///     commands", which is what a script reads to signal the agent that asked;
///   * `TRACEPARENT` -- the W3C context of this hook's span, when tracing is
///     configured and propagation is on for this session (a no-op otherwise).
///
/// Each of the three overwrites whatever was inherited or configured under its
/// name: all three are statements about the process doing the spawning, not
/// values a settings `env` block gets a say in.
fn putHookSubprocessIdentity(map: *std.process.Environ.Map) std.mem.Allocator.Error!void {
    try env_mod.putSubprocessMarker(map);
    try env_mod.putSelfPid(map);
    try trace_context.putSubprocessTraceparent(map);
}

/// Kebab-case event name used for the `ZCODE_HOOK_EVENT` env var on file
/// hooks. The 3 tool events keep their historical kebab spelling (they have
/// `.sh` file forms); every other event falls back to its canonical
/// PascalCase name (those events have no file form, so the kebab spelling is
/// never read by an on-disk hook).
pub fn eventName(event: HookEvent) []const u8 {
    return switch (event) {
        .pre_tool_use => "pre-tool-use",
        .post_tool_use => "post-tool-use",
        .post_tool_use_failure => "post-tool-use-failure",
        else => hook_event.canonicalName(event),
    };
}

pub fn scopeName(scope: HookScope) []const u8 {
    return switch (scope) {
        .user => "user",
        .workspace => "workspace",
        .project => "project",
        .local => "local",
        .policy => "policy",
    };
}

pub fn list(allocator: std.mem.Allocator, cwd: []const u8) ![]HookSpec {
    // `--bare` skips hook auto-discovery entirely (public docs, "Start faster
    // with bare mode"). Everything this function yields is a user- or
    // workspace-scope legacy `.sh` file, so bare mode's `policy_scope_only`
    // gate already drops the whole set at dispatch; this second gate means no
    // caller can get a hook path out of discovery in the first place, so a
    // future dispatch path cannot reintroduce the behaviour by forgetting the
    // snapshot. Deliberately NOT a settings-file skip: see bare_mode.zig.
    //
    // `--safe-mode` is the same shape: "all customizations disabled ...
    // hooks ... do not load", while permissions in the very same settings file
    // keep working. See safe_mode.zig.
    //
    // `--restricted` is the third switch of that family and the strictest: a
    // restricted session "loads only managed settings and `--settings`", and
    // every path this function yields is a legacy `.sh` file in
    // `~/.zcode/hooks` or `<cwd>/.zcode/hooks` -- a user scope the flag closes
    // and a WORKSPACE scope that is a committed, executable file in the very
    // checkout the harness is evaluating. See `core/restricted_mode.zig`.
    if (bare_mode.skipsDiscovery() or
        safe_mode.skipsCustomization() or
        restricted_mode.skipsWorkspaceExtensions()) return &.{};

    var out = std.array_list.Managed(HookSpec).init(allocator);
    // NOT `freeList(allocator, out.items)`: see agents.zig:list -- freeing
    // a slice sized to `.items.len` against an allocation sized to
    // `.capacity` panics ("Invalid free") once the list has grown past its
    // first append and a later entry (e.g. a corrupt hooks.json) errors
    // out.
    errdefer {
        for (out.items) |*hook| hook.deinit(allocator);
        out.deinit();
    }

    inline for ([_]HookEvent{ .pre_tool_use, .post_tool_use, .post_tool_use_failure }) |event| {
        const path = try userHookPath(allocator, event);
        defer allocator.free(path);
        if (pathExists(path)) {
            try out.ensureUnusedCapacity(1);
            const dup_path = try allocator.dupe(u8, path);
            out.appendAssumeCapacity(.{
                .event = event,
                .scope = .user,
                .path = dup_path,
            });
        }

        const workspace_path = try workspaceHookPath(allocator, cwd, event);
        defer allocator.free(workspace_path);
        if (pathExists(workspace_path)) {
            try out.ensureUnusedCapacity(1);
            const dup_workspace_path = try allocator.dupe(u8, workspace_path);
            out.appendAssumeCapacity(.{
                .event = event,
                .scope = .workspace,
                .path = dup_workspace_path,
            });
        }
    }

    return out.toOwnedSlice();
}

/// Every literal filename the session's configured `FileChanged` hook groups
/// name in their `matcher`, for `core/file_watcher.zig` to build its watch
/// list from.
///
/// The documented first role of that matcher: "Build the watch list: the
/// value is split on `|` and each segment is registered as a literal filename
/// in the working directory, so `\".envrc|.env\"` watches exactly those two
/// files." This returns the segments as written; the watcher resolves each one
/// against the working directory, because it is the thing that knows what
/// "the working directory" means for the session.
///
/// A segment carrying a glob metacharacter is skipped, `*` included: it is a
/// pattern, and a pattern is not "a literal filename". `*` is also the
/// match-everything spelling that zcode's hook config cannot distinguish from
/// an omitted `matcher` (the key defaults to `"*"`), which the docs' own
/// dynamic-path recipe relies on adding nothing to the watch list. Such a
/// group still SELECTS at fire time -- it is a filter over whatever the
/// watcher and the tool-call fallback report. See
/// `file_watcher.Watcher.addWatchName`, which applies the same rule to a name
/// handed to it directly.
///
/// Naming a file to WATCH executes nothing -- the hook itself still goes
/// through `run`, with every policy, trust and source gate re-applied at fire
/// time -- but the same gates are applied here anyway, so a session that
/// switched a hook source off does not even poll on its behalf.
///
/// Each returned string is owned; free the whole set with `freeNames`.
pub fn fileChangedWatchNames(allocator: std.mem.Allocator, cwd: []const u8) ![][]u8 {
    var collector: WatchNameCollector = .{ .allocator = allocator };
    errdefer collector.deinit();
    try forEachConfiguredDefs(allocator, cwd, &collector);
    return collector.out.toOwnedSlice(allocator);
}

/// Is any hook group for `event` configured for this session?
///
/// The question a startup-time decision has to ask: whether to pay for the
/// machinery an event needs before anything has fired. `file_watcher` is the
/// one such cost today -- a poll thread per session -- and the two events it
/// serves name what to watch very differently: `FileChanged` names its files
/// in the matcher (`fileChangedWatchNames`), while `ConfigChange`'s watch set
/// is fixed by the docs (the settings files), so all its trigger needs is
/// "is anybody listening".
///
/// Walks the same sources under the same gates as a real dispatch, so a
/// session whose hook source is switched off, untrusted or policy-restricted
/// answers "no" and starts nothing on its behalf. Errors degrade to "no":
/// this decides whether to spend effort, never whether a hook may run.
pub fn hasConfiguredEvent(allocator: std.mem.Allocator, cwd: []const u8, event: HookEvent) bool {
    var probe: EventProbe = .{ .event = event };
    forEachConfiguredDefs(allocator, cwd, &probe) catch {};
    return probe.found;
}

/// Which KIND of source a batch of defs handed to a `forEachConfiguredDefs`
/// visitor came from.
///
/// The walk reads three kinds of source and a visitor can need to tell them
/// apart: the SessionEnd exit budget may be raised by a settings file and
/// explicitly may not be raised by a plugin (see `SessionEndBudgetProbe`).
/// It is passed as an argument rather than read off `def.source`, because
/// `hook_config.parse` reads a settings-SHAPED document and so tags every def
/// it parses `.settings` -- including a plugin's `hooks/hooks.json`, which is
/// documented as being in exactly that shape. Only the walk knows which file
/// it just opened.
pub const DefOrigin = enum {
    /// A `settings.json` of any scope (user / project / local / policy /
    /// `--settings`).
    settings,
    /// An enabled plugin's `hooks/hooks.json`.
    plugin,
    /// A skill- or agent-frontmatter registration, live for this session only.
    session,
};

/// Visit every hook DEF this session would consider at fire time, source by
/// source, under the same disable/policy/trust gates `runConfiguredFromSources`
/// applies.
///
/// `visitor` is anything with
/// `fn visit(self: *@This(), allocator, defs, origin: DefOrigin) !void`.
/// Factored out of `fileChangedWatchNames` when `hasConfiguredEvent` needed the
/// identical walk: two copies of this traversal would have been two places for
/// a gate to be forgotten, and a missed gate here means a session polls (or
/// refuses to poll) on behalf of a hook source it is not honouring.
///
/// A single source that cannot be read is skipped, not fatal -- a broken
/// settings.json must not stop the others from being seen.
fn forEachConfiguredDefs(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    visitor: anytype,
) !void {
    const gate = hooks_snapshot.get(allocator, cwd);
    if (gate.disable_all) return;

    for (settings_sources.sourceOrder()) |source| {
        const scope = scopeForSource(source);
        if (gate.policy_scope_only and scope != .policy) continue;
        if (!settings_sources.sourceEnabled(source)) continue;

        var files = sourceFilePaths(allocator, cwd, source) catch continue;
        defer files.deinit(allocator);

        for (files.constSlice()) |path| {
            if (scope == .project or scope == .local) {
                const trusted = security.isHookTrusted(allocator, cwd, path, scopeName(scope)) catch false;
                if (!trusted) continue;
            }
            const data = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(256 * 1024)) catch continue;
            defer allocator.free(data);
            var cfg = hook_config.parse(allocator, data) catch continue;
            defer cfg.deinit();
            try visitor.visit(allocator, cfg.defs, .settings);
        }
    }

    // A plugin's `hooks/hooks.json` is "the same shape as the `hooks` object
    // in `settings.json`", so its FileChanged groups name watch files too.
    if (gate.plugin_hooks_allowed) {
        if (plugins.list(allocator, cwd)) |plugin_list| {
            defer plugins.freeList(allocator, plugin_list);
            for (plugin_list) |plugin| {
                if (!plugin.enabled) continue;
                const hooks_path = std.fs.path.join(allocator, &.{ plugin.root_path, "hooks", "hooks.json" }) catch continue;
                defer allocator.free(hooks_path);
                const data = std.Io.Dir.cwd().readFileAlloc(rt.io, hooks_path, allocator, .limited(256 * 1024)) catch continue;
                defer allocator.free(data);
                var cfg = hook_config.parse(allocator, data) catch continue;
                defer cfg.deinit();
                try visitor.visit(allocator, cfg.defs, .plugin);
            }
        } else |_| {}
    }

    // Session-scoped (skill / agent frontmatter) registrations, skipped
    // wholesale under `policy_scope_only` for the same reason
    // `runConfiguredFromSources` skips them.
    if (!gate.policy_scope_only) {
        try visitor.visit(allocator, session_hooks.instance.all(), .session);
    }
}

/// `forEachConfiguredDefs` visitor that collects `FileChanged` watch names.
const WatchNameCollector = struct {
    allocator: std.mem.Allocator,
    out: std.ArrayList([]u8) = .empty,

    fn visit(
        self: *WatchNameCollector,
        allocator: std.mem.Allocator,
        defs: []const hook_config.HookDef,
        origin: DefOrigin,
    ) !void {
        // Every source names watch files: a plugin's `hooks/hooks.json` is
        // "the same shape as the `hooks` object in `settings.json`", and a
        // skill's frontmatter FileChanged hook has to be watched for too.
        _ = origin;
        try appendWatchNames(allocator, &self.out, defs);
    }

    fn deinit(self: *WatchNameCollector) void {
        for (self.out.items) |n| self.allocator.free(n);
        self.out.deinit(self.allocator);
    }
};

/// `forEachConfiguredDefs` visitor that answers "is this event configured?".
/// It keeps visiting after a hit rather than unwinding with an error: the walk
/// is cheap, and an error return would be indistinguishable from a real read
/// failure at the call site.
const EventProbe = struct {
    event: HookEvent,
    found: bool = false,

    fn visit(
        self: *EventProbe,
        allocator: std.mem.Allocator,
        defs: []const hook_config.HookDef,
        origin: DefOrigin,
    ) !void {
        _ = allocator;
        // "Is anybody listening" is true of any source.
        _ = origin;
        for (defs) |def| {
            if (def.event == self.event) {
                self.found = true;
                return;
            }
        }
    }
};

/// Append the `FileChanged` matcher segments of `defs` to `out`, deduped.
fn appendWatchNames(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]u8),
    defs: []const hook_config.HookDef,
) !void {
    for (defs) |def| {
        if (def.event != .file_changed) continue;
        var it = std.mem.splitScalar(u8, def.matcher, '|');
        while (it.next()) |seg| {
            const name = std.mem.trim(u8, seg, " \t");
            if (name.len == 0) continue;
            // A segment with a glob metacharacter is a FILTER, not a name:
            // "each segment is registered as a literal filename in the
            // working directory", and `*.zig` is not a filename. Registering
            // it as one made the watcher stat `<cwd>/*.zig` forever -- a path
            // that cannot exist -- while still counting as a watch entry, so
            // the poll thread started, the process-wide "a watcher is live"
            // flag went up, and the tool-call fallback that had been firing
            // these hooks on every Edit/Write stood down for the whole
            // session. A glob matcher lost its event outright. It keeps
            // selecting at fire time (`matchesFileChanged`); it just names
            // nothing to watch, exactly like `*`.
            if (hook_matcher.isGlobPattern(name)) continue;
            var seen = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing, name)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            const owned = try allocator.dupe(u8, name);
            out.append(allocator, owned) catch |err| {
                allocator.free(owned);
                return err;
            };
        }
    }
}

/// Free a `fileChangedWatchNames` result.
pub fn freeNames(allocator: std.mem.Allocator, names: [][]u8) void {
    for (names) |n| allocator.free(n);
    allocator.free(names);
}

/// One settings file a `ConfigChange` watcher follows, with the documented
/// `source` value a change to it reports. `path` is owned.
pub const ConfigWatchTarget = struct {
    path: []u8,
    /// A `ConfigChange` matcher value from this module's own literals, so it
    /// outlives any watcher that borrows it.
    source: []const u8,
};

/// The settings files a session's `ConfigChange` hooks watch, each paired with
/// the `source` a change to it fires under.
///
/// The documented matcher table IS the watch list -- "`user_settings`:
/// `~/.claude/settings.json` changes", "`project_settings`:
/// `.claude/settings.json` changes", "`local_settings`:
/// `.claude/settings.local.json` changes" -- so unlike `FileChanged` nothing
/// in the configuration names what to follow and this set is fixed. Resolved
/// through `sourceFilePaths`, which is also what a dispatch reads, so the file
/// the hook reports a change to is the file the session would actually have
/// loaded. That is why the user scope can contribute two paths: zcode reads
/// both `{zcode_home}/settings.json` and the reference-compatible
/// `~/.claude/settings.json` as user scope, and an edit to either one is a
/// user-settings change.
///
/// Two documented sources are deliberately absent rather than guessed.
/// `policy_settings` names `managed-settings.json` / `managed-settings.d/`,
/// which is a machine-managed layout zcode does not have (its policy file is
/// `{zcode_home}/policy/settings.json`, reached by a different mechanism), and
/// `skills` would need a directory walk of `.claude/skills/` rather than a
/// fixed file list. A hook matching either one simply never selects, which is
/// the honest answer for a source this build cannot observe.
///
/// Trust is NOT gated here, and must not be: this list is "which files, if
/// they change, are a configuration change", not "whose hooks may run". The
/// hook itself still goes through `run`, where every policy, source and trust
/// gate is re-applied at fire time.
pub fn configChangeWatchTargets(allocator: std.mem.Allocator, cwd: []const u8) ![]ConfigWatchTarget {
    var out: std.ArrayList(ConfigWatchTarget) = .empty;
    errdefer {
        for (out.items) |t| allocator.free(t.path);
        out.deinit(allocator);
    }

    const wanted = [_]struct { source: settings_sources.Source, name: []const u8 }{
        .{ .source = .user, .name = "user_settings" },
        .{ .source = .project, .name = "project_settings" },
        .{ .source = .local, .name = "local_settings" },
    };
    for (wanted) |w| {
        var files = sourceFilePaths(allocator, cwd, w.source) catch continue;
        defer files.deinit(allocator);
        for (files.constSlice()) |p| {
            const owned = try allocator.dupe(u8, p);
            out.append(allocator, .{ .path = owned, .source = w.name }) catch |err| {
                allocator.free(owned);
                return err;
            };
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Free a `configChangeWatchTargets` result.
pub fn freeConfigWatchTargets(allocator: std.mem.Allocator, targets: []ConfigWatchTarget) void {
    for (targets) |t| allocator.free(t.path);
    allocator.free(targets);
}

/// One settings-configured hook, as `/hooks` reports it.
///
/// `list` above only finds the legacy `.sh` FILES, which is a shrinking
/// corner of how hooks are actually configured: everything the public hooks
/// documentation describes lives in a settings.json `hooks` block, matched by
/// event and `matcher` and running a `command`. `/hooks` is documented as
/// "View hook configurations", and a listing that cannot show those is not
/// showing the configuration -- it was reporting an empty list for a session
/// whose settings.json hooks were firing on every tool call.
pub const ConfiguredHook = struct {
    event: HookEvent,
    /// Which kind of source declared it, as `DefOrigin` names them. Not a
    /// `HookScope`: the visitor is handed the origin (settings / plugin /
    /// session), not the individual settings file, and reporting a guessed
    /// scope would be worse than reporting the one that is known.
    origin: DefOrigin,
    matcher: []u8,
    hook_type: hook_config.HookType,
    /// The command, prompt text, url or script path, per `HookDef.body`.
    body: []u8,

    pub fn deinit(self: *ConfiguredHook, allocator: std.mem.Allocator) void {
        allocator.free(self.matcher);
        allocator.free(self.body);
    }
};

const ConfiguredCollector = struct {
    out: *std.array_list.Managed(ConfiguredHook),

    fn visit(
        self: *@This(),
        allocator: std.mem.Allocator,
        defs: []const hook_config.HookDef,
        origin: DefOrigin,
    ) !void {
        for (defs) |def| {
            const matcher = try allocator.dupe(u8, def.matcher);
            errdefer allocator.free(matcher);
            const body = try allocator.dupe(u8, def.body);
            errdefer allocator.free(body);
            try self.out.append(.{
                .event = def.event,
                .origin = origin,
                .matcher = matcher,
                .hook_type = def.hook_type,
                .body = body,
            });
        }
    }
};

/// Every settings-configured hook, across the sources `forEachConfiguredDefs`
/// reads and subject to the same trust and `disableAllHooks` gates dispatch
/// applies -- so a hook this never yields is a hook that would never fire.
pub fn listConfigured(allocator: std.mem.Allocator, cwd: []const u8) ![]ConfiguredHook {
    var out = std.array_list.Managed(ConfiguredHook).init(allocator);
    errdefer {
        for (out.items) |*hook| hook.deinit(allocator);
        out.deinit();
    }
    var collector = ConfiguredCollector{ .out = &out };
    try forEachConfiguredDefs(allocator, cwd, &collector);
    return out.toOwnedSlice();
}

pub fn freeConfigured(allocator: std.mem.Allocator, hooks: []ConfiguredHook) void {
    for (hooks) |*hook| hook.deinit(allocator);
    allocator.free(hooks);
}

pub fn renderList(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const hooks = try list(allocator, cwd);
    defer freeList(allocator, hooks);
    const configured = try listConfigured(allocator, cwd);
    defer freeConfigured(allocator, configured);

    var untrusted = std_io.StringBuilder.init(allocator);
    defer untrusted.deinit();
    try renderUntrustedProjectHooks(allocator, cwd, untrusted.writer());

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    if (hooks.len == 0 and configured.len == 0 and untrusted.items().len == 0) {
        try out.writer().writeAll("hooks: none\n");
        return out.toOwnedSlice();
    }

    if (hooks.len == 0 and configured.len == 0) {
        try out.writer().writeAll("hooks: none trusted in this workspace\n");
        try out.writer().writeAll(untrusted.items());
        return out.toOwnedSlice();
    }

    try out.writer().writeAll("hooks:\n");
    for (hooks) |hook| {
        // Defense-in-depth: hook.path is filesystem-derived; on
        // POSIX a path can legally contain newlines, which would
        // corrupt the single-line list row.
        const safe_path = try display_safe.sanitize(allocator, hook.path);
        defer allocator.free(safe_path);
        try out.writer().print("- {s} ({s}) [{s}]\n", .{ eventName(hook.event), scopeName(hook.scope), safe_path });
    }
    for (configured) |hook| {
        // Both fields come from a settings.json a project can supply, so both
        // are sanitized before they reach a single-line row -- the same
        // reasoning as the path above, for the same reason.
        const safe_matcher = try display_safe.sanitize(allocator, hook.matcher);
        defer allocator.free(safe_matcher);
        const safe_body = try display_safe.sanitize(allocator, hook.body);
        defer allocator.free(safe_body);
        try out.writer().print("- {s} ({s}) {s}={s} [{s}]\n", .{
            eventName(hook.event),
            @tagName(hook.origin),
            @tagName(hook.hook_type),
            safe_matcher,
            safe_body,
        });
    }
    try out.writer().writeAll(untrusted.items());
    return out.toOwnedSlice();
}

/// The project and local settings-file hooks the trust gate withholds in THIS
/// run, and whether a headless (`--print`/SDK) run in the same folder would
/// execute them.
///
/// `zcode hooks list` runs on the trust store, so a never-trusted repository's
/// hooks were simply absent from it -- "hooks: none" -- while a `--print` run
/// in that folder executed every one of them under the documented implicit
/// grant (DOCS-08). An inventory that hides exactly the hooks a CI job would
/// run is the wrong answer for the person auditing it, so they are listed
/// here, marked, with the headless verdict
/// (`workspace_trust.verdictForRunKind(.print)`) and the gates that apply to
/// every hook (`disableAllHooks`, `allowManagedHooksOnly`).
///
/// A file blocked one by one with `zcode trust hook-revoke` is decided by
/// that row in either kind of run; this listing reports the folder's verdict.
fn renderUntrustedProjectHooks(allocator: std.mem.Allocator, cwd: []const u8, writer: anytype) !void {
    const gate = hooks_snapshot.get(allocator, cwd);
    const headless = !gate.disable_all and !gate.policy_scope_only and
        @import("workspace_trust.zig").verdictForRunKind(allocator, cwd, .print).trusted;
    for ([_]settings_sources.Source{ .project, .local }) |source| {
        if (!settings_sources.sourceEnabled(source)) continue;
        const scope = scopeForSource(source);
        var files = sourceFilePaths(allocator, cwd, source) catch continue;
        defer files.deinit(allocator);
        for (files.constSlice()) |path| {
            const trusted = security.isHookTrusted(allocator, cwd, path, scopeName(scope)) catch false;
            if (trusted) continue;
            const data = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(256 * 1024)) catch continue;
            defer allocator.free(data);
            var cfg = hook_config.parse(allocator, data) catch continue;
            defer cfg.deinit();
            for (cfg.defs) |def| {
                const safe_matcher = try display_safe.sanitize(allocator, def.matcher);
                defer allocator.free(safe_matcher);
                const safe_body = try display_safe.sanitize(allocator, def.body);
                defer allocator.free(safe_body);
                const safe_path = try display_safe.sanitize(allocator, path);
                defer allocator.free(safe_path);
                try writer.print("- {s} ({s}, untrusted) {s}={s}={s} [{s}] -- not run here; a headless run {s}\n", .{
                    eventName(def.event),
                    scopeName(scope),
                    @tagName(def.hook_type),
                    safe_matcher,
                    safe_body,
                    safe_path,
                    if (headless) "WOULD run it (set ZCODE_WORKSPACE_TRUST=never, or pin workspace_trust = \"store\" in managed config, to stop it)" else "would not run it",
                });
            }
        }
    }
}

/// Event-agnostic entry point for firing a lifecycle hook (Task 3). Tool events
/// keep the on-disk `.sh` file scan plus the settings.json path; non-tool
/// lifecycle events (SessionStart, UserPromptSubmit, Stop, SessionEnd,
/// PreCompact, PostCompact, Notification, SubagentStart/Stop, ...) have no file
/// form and dispatch purely through settings.json. Callers at lifecycle points
/// build a `HookContext` with the event's discriminating fields and act on the
/// returned result (block / additional context) per the stdout JSON contract.
pub fn runEvent(allocator: std.mem.Allocator, ctx: HookContext) !HookRunResult {
    return run(allocator, ctx);
}

/// cli-headless-07: what an observer is told about one dispatched hook event.
/// Borrowed for the duration of the callback only.
pub const EventObservation = struct {
    event: HookEvent,
    tool_name: []const u8,
    /// True when at least one configured hook actually ran for the event.
    ran: bool,
    /// True when a hook blocked the turn.
    blocked: bool,
};

/// cli-headless-07 (`--include-hook-events`): an optional process-wide
/// observer notified once per dispatched hook event. Installed by
/// sdk/headless.zig for the duration of a headless turn so a stream-json run
/// can emit a real `system`/`hook_event` line per hook that fired -- the flag
/// was documented in `--help`, parsed, and then read by nothing at all.
///
/// Single transitional global, deliberately matching the existing
/// `providers/common.setGlobalRetryStatusCallback` pattern, rather than
/// threading an observer parameter through every lifecycle hook call site in
/// the tree. Null (the default) means nothing observes and dispatch behaves
/// exactly as before.
pub const EventObserver = struct {
    ctx: *anyopaque,
    onEvent: *const fn (ctx: *anyopaque, obs: EventObservation) void,
};

var event_observer: ?EventObserver = null;

pub fn setEventObserver(observer: ?EventObserver) void {
    event_observer = observer;
}

/// The currently installed observer, or null. Lets the installer assert what
/// the global actually points at -- hl-rev-02's regression test uses it to
/// prove a stream-json session's observer still references session-owned
/// storage after a turn has finished, instead of a destroyed per-turn frame.
pub fn eventObserver() ?EventObserver {
    return event_observer;
}

// ── the universal `continue: false` stop latch ────────────────────────────
//
// `continue` is a hook output field that belongs to EVERY hook event, not to
// one handler: "If false, Claude stops processing entirely after the hook
// runs", with "`stopReason` -- message shown to the user when `continue` is
// false". The field was parsed (`hook_io`), carried on `HookRunResult`, and
// then read by nobody: a tree-wide grep for `continue_run` outside this file
// and `hook_io.zig` found zero consumers, so a CI-guard hook could nag but
// never actually stop the agent.
//
// A latch here rather than a check in each event's caller, because `run` is
// the ONE funnel every hook event of every source passes through. Any loop
// that is about to ask the model for more work asks `stopRequested()` at its
// own round boundary; nothing has to be threaded through the dozens of
// lifecycle call sites, and a new hook event gets the behaviour for free.
//
// The latch is per RUN, not per process. Background sub-agents run their own
// `AgentRuntime` round loop on a real thread in the same process and fire
// their hooks through this same funnel, so a single module-level flag made
// every concurrent run share one stop signal: a `continue: false` inside a
// background agent broke the FOREGROUND turn at its next round boundary --
// reported `.completed` (exit 0) with the background agent's `stopReason` as
// the user-visible final text, i.e. a turn silently truncated mid-work and
// still called a success -- while the foreground run's own latch killed
// in-flight background agents and its start-of-turn clear could erase a
// background agent's stop before that agent's loop had observed it.
//
// So each loop OWNS a `StopLatch` (a field on `AgentRuntime`) and installs it
// for the duration of its turn; `run` writes into the latch installed on the
// thread it is called from, and a loop reads only its own. The install is
// first-one-wins per thread, which is exactly the nesting rule the contract
// wants: a FOREGROUND sub-agent runs its loop on the caller's thread and so
// shares the parent's latch -- "Claude stops processing entirely" covers the
// whole synchronous chain -- while a background agent, being a fresh thread,
// gets a latch of its own and cannot reach anybody else's.
//
// Inline fixed-size storage rather than an allocation: the reason is at most
// one line of text, and the latch's owner is a long-lived loop frame.
const stop_reason_cap = 1024;

/// A hook asked for the run to stop. `reason` is the hook's `stopReason`
/// (or, lacking one, whatever it wrote on stdout), borrowed from the owning
/// latch and valid until that latch is cleared.
pub const StopRequest = struct { reason: []const u8 };

/// One run's `continue: false` latch, owned by the loop that will honor it.
/// Default-initialized means "no stop requested", so a fresh runtime starts
/// clean without any explicit reset.
pub const StopLatch = struct {
    requested: bool = false,
    reason_buf: [stop_reason_cap]u8 = undefined,
    reason_len: usize = 0,
    /// A background agent's hooks are dispatched from its own thread while the
    /// foreground thread may be reading its own latch; each latch still guards
    /// itself so a read can never observe a half-written reason.
    lock: std.Io.Mutex = .init,

    /// First writer wins: the reason the user is shown is the one that
    /// actually stopped the run, not a later hook's.
    fn note(self: *StopLatch, reason: []const u8) void {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        if (self.requested) return;
        self.requested = true;
        const trimmed = std.mem.trim(u8, reason, " \t\r\n");
        const len = @min(trimmed.len, stop_reason_cap);
        @memcpy(self.reason_buf[0..len], trimmed[0..len]);
        self.reason_len = len;
    }

    /// Has a hook of THIS run asked it to stop?
    pub fn get(self: *StopLatch) ?StopRequest {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        if (!self.requested) return null;
        return .{ .reason = self.reason_buf[0..self.reason_len] };
    }

    /// Drop a recorded stop so the owner's next turn starts clean.
    pub fn clear(self: *StopLatch) void {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        self.requested = false;
        self.reason_len = 0;
    }
};

/// The latch that hooks fired on THIS thread report into. Thread-local, so
/// concurrent runs cannot see each other's stop; null on a thread that owns no
/// round loop (nothing there is about to ask the model for more work).
threadlocal var current_stop_latch: ?*StopLatch = null;

/// What `installStopLatch` hands back. `installed` is false when an enclosing
/// loop on this thread already owns the latch -- the nested loop shares it and
/// must not uninstall it on the way out.
pub const StopLatchGuard = struct {
    installed: bool,

    pub fn release(self: StopLatchGuard) void {
        if (self.installed) current_stop_latch = null;
    }
};

/// Make `latch` the stop sink for hooks fired on this thread, unless an
/// enclosing loop already installed one (first-one-wins; see the block comment
/// above for why a nested foreground sub-agent sharing its parent's latch is
/// the behaviour the contract wants). The caller must `release()` the guard.
pub fn installStopLatch(latch: *StopLatch) StopLatchGuard {
    if (current_stop_latch != null) return .{ .installed = false };
    current_stop_latch = latch;
    return .{ .installed = true };
}

/// Record `continue: false` from a hook result, whatever event produced it,
/// against the run the hook fired in.
///
/// `ctx.ignore_continue_false` is the one documented opt-out, set by the
/// firing site rather than keyed off the event: see its doc comment on
/// `HookContext`.
fn noteStopRequest(ctx: HookContext, result: HookRunResult) void {
    if (ctx.ignore_continue_false) return;
    if ((result.continue_run orelse true) != false) return;
    const latch = current_stop_latch orelse return;
    latch.note(result.stop_reason orelse result.output);
}

/// Has a hook asked THIS run to stop? Read at a loop's round boundary,
/// BEFORE the next model request -- `continue: false` is "no further model
/// request", not "undo the tool call that already ran".
pub fn stopRequested() ?StopRequest {
    const latch = current_stop_latch orelse return null;
    return latch.get();
}

/// Drop this run's recorded stop so its next turn starts clean. Called by the
/// latch's owner at the start of its own turn (and by tests), never instead of
/// honoring one, and never reaching another run's latch.
pub fn clearStopRequest() void {
    const latch = current_stop_latch orelse return;
    latch.clear();
}

/// Outcome of a `TaskCreated` hook gate (swarm-tasks-15). `blocked` is true when
/// a configured TaskCreated hook returned a blocking error (exit 2 or a
/// `decision:"block"` stdout); `message` is the owned block reason (empty when
/// not blocked). The reference deletes the just-created task on a blocking error
/// and surfaces the hook's message (TaskCreateTool.ts:92-113). The caller owns
/// `message`.
pub const TaskCreatedResult = struct {
    blocked: bool,
    message: []u8,

    pub fn deinit(self: *TaskCreatedResult, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
    }
};

/// Fire the `TaskCreated` lifecycle hook for a freshly-written task and report
/// whether a hook vetoed it. Mirrors the reference `executeTaskCreatedHooks`
/// (TaskCreateTool.ts:92-113): the hook sees the fully-formed task (id +
/// subject), and an exit-2 / `decision:"block"` outcome blocks creation so the
/// caller can delete the task. The TaskCreated event is blocking-capable
/// (`hook_event.isBlockingCapable`), so the existing dispatch already encodes the
/// exit-2 -> block contract; this is a thin task-specific wrapper. With no
/// configured hook the result is `{ blocked = false, message = "" }`.
pub fn runTaskCreatedHook(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    task_id: []const u8,
    task_subject: []const u8,
) !TaskCreatedResult {
    var result = try run(allocator, .{
        .event = .task_created,
        .cwd = cwd,
        .task_id = task_id,
        .task_subject = task_subject,
    });
    defer result.deinit(allocator);

    if (!result.blocked) return .{ .blocked = false, .message = try allocator.dupe(u8, "") };

    // Prefer the structured stop_reason (a prompt/http/command contract reason);
    // otherwise fall back to whatever the hook wrote on stdout.
    const reason = result.stop_reason orelse result.output;
    return .{ .blocked = true, .message = try allocator.dupe(u8, reason) };
}

/// Outcome of a `TaskCompleted` hook gate. `blocked` is true when a configured
/// TaskCompleted hook vetoed the transition (exit 2, or a `decision:"block"`
/// stdout); `message` is the hook's own feedback, empty when it gave none.
///
/// `message` is owned by the caller only when non-empty -- an empty message is
/// the static `""`, never an allocation -- so `deinit` is safe either way and
/// `TaskCompletedResult.none` can be a plain constant.
pub const TaskCompletedResult = struct {
    blocked: bool,
    message: []const u8,

    /// No configured hook, or a hook that let the transition through.
    pub const none: TaskCompletedResult = .{ .blocked = false, .message = "" };

    pub fn deinit(self: *TaskCompletedResult, allocator: std.mem.Allocator) void {
        if (self.message.len > 0) allocator.free(self.message);
        self.message = "";
    }
};

/// hooks-permissions-02: fire the `TaskCompleted` lifecycle hook when a task
/// transitions into a resolved (done/completed) status, and report whether a
/// hook vetoed that transition.
///
/// This used to be fire-and-forget on the premise that "the task has already
/// finished, there is nothing left to unwind". The docs say otherwise, and
/// name both halves: "Exit code 2: the task is not marked as completed and the
/// stderr message is fed back to the model as feedback", and `{"decision":
/// "block", "reason": ...}` -> "the task stays open. Claude receives `reason`
/// and keeps working" (hooks#taskcompleted-decision-control). So the verdict
/// has to reach the caller, and the caller has to run this BEFORE it commits
/// the resolved status -- "is not marked as completed" is a statement about
/// what lands on disk, not about what the model is told afterwards.
///
/// The message is `result.output`, which is where both documented spellings
/// land (a blocking hook's stderr when it wrote nothing on stdout; the JSON
/// `reason` when it did). Deliberately NOT `stop_reason`: that carries
/// `continue: false`'s `stopReason`, which only a caller passing
/// `ignore_continue_false = true` discards -- see
/// `HookContext.ignore_continue_false`.
///
/// `ignore_continue_false` is the CALLER's to decide, not this helper's,
/// because the documented opt-out is "on a `TaskUpdate` call" and this event
/// has more than one firing site: `TaskOutput` with an `output` argument and a
/// background agent recording its own finish both reach the same gate, and
/// neither is a `TaskUpdate` call. See `task.TaskCompletedGate`, which is
/// where each site's answer is written down.
pub fn runTaskCompletedHook(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    task_id: []const u8,
    task_subject: []const u8,
    ignore_continue_false: bool,
) !TaskCompletedResult {
    var result = try run(allocator, .{
        .event = .task_completed,
        .cwd = cwd,
        .task_id = task_id,
        .task_subject = task_subject,
        .ignore_continue_false = ignore_continue_false,
    });
    defer result.deinit(allocator);

    if (!result.blocked) return .none;
    if (result.output.len == 0) return .{ .blocked = true, .message = "" };
    return .{ .blocked = true, .message = try allocator.dupe(u8, result.output) };
}

/// Dispatch one hook event, then notify the `--include-hook-events` observer
/// (cli-headless-07) with what happened. The dispatch itself is unchanged --
/// `runDispatch` below is the original body -- so an error path reports
/// nothing and behaves exactly as it did before.
pub fn run(allocator: std.mem.Allocator, ctx_in: HookContext) !HookRunResult {
    var ctx = ctx_in;
    // Arm the SessionEnd exit budget here, in the one funnel every hook event
    // of every source passes through, so a settings hook, a plugin's
    // `hooks/hooks.json` hook and a frontmatter hook all answer to the same
    // deadline -- and so the budget is computed ONCE per dispatch rather than
    // re-derived per hook, which would hand each hook the full budget again
    // and make "the budget" mean nothing with more than one hook configured.
    // See `HookContext.exit_budget` and `sessionEndBudgetMs`.
    var session_end_budget: ExitBudget = .{ .total_ms = 0 };
    if (ctx.event == .session_end and ctx.exit_budget == null) {
        session_end_budget.total_ms = sessionEndBudgetMs(allocator, ctx.cwd);
        ctx.exit_budget = &session_end_budget;
    }
    const result = try runDispatch(allocator, ctx);
    if (event_observer) |obs| obs.onEvent(obs.ctx, .{
        .event = ctx.event,
        .tool_name = ctx.tool_name,
        .ran = result.ran,
        .blocked = result.blocked,
    });
    // The one funnel every hook event passes through, hence the one place the
    // universal `continue: false` contract can be observed for all of them.
    noteStopRequest(ctx, result);
    return result;
}

/// The dispatch itself: the original body of `run`, with the managed-policy
/// hook gate resolved at the top. Every `return` from here still passes back
/// through `run`, so the `--include-hook-events` observer is notified for a
/// policy-gated event too -- it reports `ran = false`, which is the truth.
fn runDispatch(allocator: std.mem.Allocator, ctx: HookContext) !HookRunResult {
    // ── The process is being terminated ────────────────────────────────────
    //
    // headless.md, "Stop a run with SIGTERM": "While exiting, Claude Code
    // starts no new tool call, sends no new model request, and runs no hook
    // other than `SessionEnd`."
    //
    // bench-r26 fix-up: enforced here, at the funnel every event of every
    // source passes through, rather than only at the agent loop's round
    // boundary. The round boundary is not enough on its own because a SIGTERM
    // lands mid-round: the handler kills the Bash process group, the tool call
    // returns, and the `PostToolUse` dispatch for it runs BEFORE the loop gets
    // to look at the flag. That dispatch could then block for the hook's whole
    // timeout -- ten minutes for the `command` default -- with the signal
    // already recorded, which is both a hook the docs say does not run and a
    // supervisor's one `kill -TERM` turning into a ten-minute hang.
    //
    // `SessionEnd` is the exception the sentence names, and it is the hook the
    // whole cooperative path exists to run.
    if (terminate.isRequested() and ctx.event != .session_end) return notRanResult(allocator);

    // ── Resolve the policy gate ONCE, before ANY source dispatches ─────────
    // This used to be read inside `runConfiguredFromSources`, i.e. after the
    // legacy-file hooks and the plugin-manifest hooks had already executed, so
    // managed `disableAllHooks: true` ("no hooks run") stopped exactly one of
    // the four hook sources, and `allowManagedHooksOnly` stopped one of three.
    // The gate now wraps every source, and is passed down rather than
    // re-derived so one dispatch cannot see two different decisions.
    const gate = hooks_snapshot.get(allocator, ctx.cwd);
    if (gate.disable_all) return notRanResult(allocator);

    // `list()` only ever yields user- and workspace-scope legacy `.sh` hooks,
    // never policy scope, so policy-scope-only drops the whole set.
    const hooks: []HookSpec = if (gate.policy_scope_only)
        &.{}
    else
        try list(allocator, ctx.cwd);
    defer freeList(allocator, hooks);

    var last_output = try allocator.dupe(u8, "");
    errdefer allocator.free(last_output);
    var ran = false;

    for (hooks) |hook| {
        if (hook.event != ctx.event) continue;
        if (hook.scope == .workspace and !(try security.isHookTrusted(allocator, ctx.cwd, hook.path, scopeName(hook.scope)))) {
            return .{
                .ran = false,
                .blocked = true,
                .output = try security.untrustedHookMessage(allocator, ctx.cwd, hook.path),
                .trust_path = try allocator.dupe(u8, hook.path),
            };
        }
        ran = true;
        log_hooks.debug("running {s} hook {s} for event {s}", .{ scopeName(hook.scope), hook.path, eventName(ctx.event) });
        var result = try runSingle(allocator, hook.path, ctx);
        defer result.deinit(allocator);

        const next_output = try allocator.dupe(u8, result.output);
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

    // plugins-02: fold in enabled-plugin manifest hooks for this event. Plugins
    // are just another hook source merged into the engine (no separate runner);
    // the matchers are re-collected each dispatch, so a disabled/uninstalled
    // plugin drops out immediately. A plugin hook that blocks short-circuits the
    // turn exactly like a file/settings hook. Errors degrade to "no plugin hook
    // ran" so a broken plugin manifest cannot crash the event. The hardened
    // env-map allowlist (no provider API keys) lives in plugin_hooks.runSingle.
    //
    // `gate.plugin_hooks_allowed` is what the policy flags actually say about
    // this source: managed `disableAllHooks` (handled above) and
    // `allowManagedHooksOnly` stop it, while `strictPluginOnlyCustomization`
    // deliberately keeps it (that flag blocks *user* customization and leaves
    // managed and plugin hooks running).
    if (gate.plugin_hooks_allowed) {
        var plugin_res = plugin_hooks.runForEvent(allocator, .{
            .event = ctx.event,
            .cwd = ctx.cwd,
            .tool_name = ctx.tool_name,
            .tool_args = ctx.tool_args,
            .tool_output = ctx.tool_output,
            .tool_success = ctx.tool_success,
            .match_field = matchFieldFor(ctx),
        }) catch plugin_hooks.RunResult{ .ran = false, .blocked = false, .output = try allocator.dupe(u8, "") };
        defer plugin_res.deinit(allocator);
        if (plugin_res.ran) {
            ran = true;
            // Allocate, then free: an errdefer frees `last_output`, so a failed
            // allocation after the free freed it twice.
            const next_output_1 = try allocator.dupe(u8, plugin_res.output);
            allocator.free(last_output);
            last_output = next_output_1;
            if (plugin_res.blocked) {
                return .{ .ran = true, .blocked = true, .output = last_output };
            }
        }
    }

    // Also run settings.json command hooks via the JSON contract, merged across
    // the user/project/local/policy sources (Task 4), under the gate resolved
    // above.
    var configured = runConfiguredFromSources(allocator, ctx, gate) catch HookRunResult{ .ran = false, .blocked = false, .output = try allocator.dupe(u8, "") };
    if (configured.ran) {
        // The configured result owns the full stdout-contract surface
        // (stop_reason / system_message / additional_context / updated_input /
        // permission / ...), so hand it back wholesale rather than copying only
        // `.output` (which would drop and leak the extra fields). When the
        // configured run produced no stdout of its own, keep the file-hook
        // `last_output` (the prior behavior) instead of an empty string.
        if (configured.output.len == 0) {
            allocator.free(configured.output);
            configured.output = last_output;
        } else {
            allocator.free(last_output);
        }
        return configured;
    }
    configured.deinit(allocator);

    return .{
        .ran = ran,
        .blocked = false,
        .output = last_output,
    };
}

fn notRanResult(allocator: std.mem.Allocator) HookRunResult {
    return .{ .ran = false, .blocked = false, .output = allocator.dupe(u8, "") catch "" };
}

/// Map a settings source (Task 1) to a hook scope. The user source keeps the
/// historical user-home stance; project/local come from the workspace and are
/// untrusted; policy is enterprise-managed and trusted.
fn scopeForSource(source: settings_sources.Source) HookScope {
    return switch (source) {
        .user => .user,
        .project => .project,
        .local => .local,
        .policy => .policy,
        // The --settings flag is supplied by the operator on the command line,
        // so treat it as a trusted source like the user's own home.
        .flag => .user,
    };
}

/// Settings files already reported as untrusted, so one run does not print the
/// same line once per hook event.
///
/// Fixed, statically-backed storage (the same shape `hooks_snapshot`'s
/// `g_gate_cwd_buf` uses) rather than an allocated set: these entries live for
/// the whole process, and a never-freed heap key is indistinguishable from a
/// leak to the debug allocator's leak check. Four slots covers every workspace
/// scope a session can have (project + local, per workspace); a fifth distinct
/// file just gets its warning repeated, which is the harmless failure.
const untrusted_hook_warn_slots = 4;
var untrusted_hook_warned_bufs: [untrusted_hook_warn_slots][4096]u8 = undefined;
var untrusted_hook_warned_lens: [untrusted_hook_warn_slots]usize = @splat(0);
var untrusted_hook_warned_count: usize = 0;
var untrusted_hook_warned_lock: std.Io.Mutex = .init;

/// Say, once, that a workspace settings.json declares hooks that are not going
/// to run.
///
/// Skipping them is deliberate -- a `.claude/settings.json` arriving with a
/// checked-out branch is untrusted code, and a non-interactive run has no way
/// to ask -- but skipping them SILENTLY is not: the author sees their hook
/// configured, sees the session succeed, and has no way to tell that the guard
/// they wrote never fired. The line names the file and the one command that
/// changes the answer.
fn warnUntrustedWorkspaceHooks(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8, def_count: usize) void {
    if (def_count == 0) return;

    untrusted_hook_warned_lock.lockUncancelable(rt.io);
    defer untrusted_hook_warned_lock.unlock(rt.io);
    for (untrusted_hook_warned_lens[0..untrusted_hook_warned_count], 0..) |len, i| {
        if (std.mem.eql(u8, untrusted_hook_warned_bufs[i][0..len], path)) return;
    }
    if (untrusted_hook_warned_count < untrusted_hook_warn_slots and path.len <= untrusted_hook_warned_bufs[0].len) {
        const slot = untrusted_hook_warned_count;
        @memcpy(untrusted_hook_warned_bufs[slot][0..path.len], path);
        untrusted_hook_warned_lens[slot] = path.len;
        untrusted_hook_warned_count = slot + 1;
    }

    const message = security.untrustedHookMessage(allocator, cwd, path) catch return;
    defer allocator.free(message);
    std_io.stderrWriter().print("warning: hooks: {s}\n", .{message}) catch {};
}

/// The concrete settings.json files that make up ONE settings source, owned by
/// the caller. At most two today (the user scope), so the storage is inline.
const SourceFiles = struct {
    buf: [2][]u8 = undefined,
    len: usize = 0,

    fn push(self: *SourceFiles, p: []u8) void {
        if (self.len >= self.buf.len) return;
        self.buf[self.len] = p;
        self.len += 1;
    }

    fn has(self: *const SourceFiles, p: []const u8) bool {
        for (self.buf[0..self.len]) |existing| {
            if (std.mem.eql(u8, existing, p)) return true;
        }
        return false;
    }

    fn constSlice(self: *const SourceFiles) []const []u8 {
        return self.buf[0..self.len];
    }

    fn deinit(self: *SourceFiles, allocator: std.mem.Allocator) void {
        for (self.buf[0..self.len]) |p| allocator.free(p);
        self.len = 0;
    }
};

/// Which files on disk a settings source is composed of.
///
/// `settings_sources.sourcePath` answers with one path per source, and for the
/// user scope that path is only zcode's own `{zcode_home}/settings.json`. But
/// the user scope the rest of the product actually reads -- through
/// `settings_sources.readSource`/`readUserSource` -- is BOTH that file and the
/// reference-compatible `~/.claude/settings.json`, which is where the public
/// hooks documentation tells people to put user-scope hooks. Reading only the
/// zcode-native half meant a hook declared in `~/.claude/settings.json` never
/// fired at all, even though the very same file's `permissions` and `env`
/// blocks were honoured -- so a documented, correctly-written user hook was
/// silently dead.
///
/// Hooks are collected ADDITIVELY across a source's files rather than
/// shallow-merged the way a scalar setting is: a `hooks` key in one file must
/// not delete the other file's hooks. Identical entries collapse in
/// `processDef`'s dedup map, so declaring the same hook in both files still
/// runs it exactly once. Keeping one path per def (rather than merging the two
/// documents) is also what lets a `once:true` entry self-remove from the file
/// that actually declared it.
fn sourceFilePaths(allocator: std.mem.Allocator, cwd: []const u8, source: settings_sources.Source) !SourceFiles {
    var out: SourceFiles = .{};
    errdefer out.deinit(allocator);

    if (source == .user) {
        if (paths.claudeHomePathAlloc(allocator, "settings.json") catch null) |p| {
            out.push(p);
        }
    }
    if (settings_sources.sourcePath(allocator, cwd, source, null) catch null) |p| {
        // `{zcode_home}` can BE `~/.claude` (see paths.resolve), in which case
        // the two spellings name one file; reading it twice would be harmless
        // but wasteful.
        if (out.has(p)) allocator.free(p) else out.push(p);
    }
    return out;
}

/// Run settings.json command hooks for the event via the Claude Code JSON
/// contract (PRD #534 P3), merged across the user/project/local/policy/flag
/// sources (Task 4). The payload is delivered on the hook's stdin through a
/// shell redirect from a temp file (avoids pipe-pump deadlocks).
///
/// Gates (applied before any hook runs), mirroring the reference
/// `getHooksFromAllowedSources` (hooksConfigSnapshot.ts:18-53):
///   - policy `disableAllHooks: true`        -> run nothing.
///   - policy `allowManagedHooksOnly: true`  -> keep only policy-scope hooks.
///   - any non-policy `disableAllHooks: true`-> keep only policy-scope hooks.
///   - else                                  -> run all (merged).
///
/// Trust gating: project/local hooks come from the workspace and are untrusted
/// code, so they go through `security.isHookTrusted` keyed on the settings.json
/// file path. User/flag/policy sources are trusted (own home / operator flag /
/// managed). Errors on any single source degrade to "did not run" for that
/// source - a missing or broken source never crashes startup.
fn runConfiguredFromSources(allocator: std.mem.Allocator, ctx: HookContext, gate: hooks_snapshot.Gate) !HookRunResult {
    var resolved = paths.resolve(allocator) catch return notRanResult(allocator);
    defer resolved.deinit(allocator);

    // ── The policy gate, resolved by the caller (Task 14) ─────────────────
    // The gate (disableAllHooks / allowManagedHooksOnly /
    // strictPluginOnlyCustomization / non-policy disableAllHooks) is captured
    // once at session start so a mid-session settings edit does not change hook
    // behavior until an explicit `/hooks` refresh, and once per dispatch by
    // `run`, so every hook source in one dispatch sees the same decision.
    // `disable_all` short-circuits every hook; `policy_scope_only` restricts the
    // surviving scopes to the policy (managed) source.
    if (gate.disable_all) return notRanResult(allocator);
    const policy_scope_only = gate.policy_scope_only;

    var ran = false;
    var failed = false;
    var last_output = try allocator.dupe(u8, "");
    errdefer allocator.free(last_output);

    // The Elicitation / ElicitationResult answer, accumulated across every
    // hook that matches the request rather than returned by the first one:
    // an `accept` or `cancel` does NOT short-circuit dispatch, because "when
    // several hooks match the same request, a decline from one of them
    // overrides an accept or cancel from another". A `decline` does
    // short-circuit (nothing can override it), carrying the answer out with
    // it -- see `processDef`.
    var elicit: ElicitationAccumulator = .{};
    errdefer elicit.deinit(allocator);

    // Task 13 (hooks-19): dedup identical hooks within a source context so a
    // duplicate entry runs only once. The key is `<shell|bash>\0<body>\0<if>`
    // (reference utils/hooks.ts:1735-1756 keys on shell\0command\0if; settings
    // hooks share the empty plugin-root prefix, so the key is just the content).
    // The key strings borrow from the per-source `cfg` defs, so this map must be
    // cleared between sources (a def's backing memory is freed when its `cfg`
    // deinits). Keying on borrowed slices is safe because we only consult the map
    // within a single source's inner loop before its `cfg` is dropped, but we
    // still own the duped key bytes so the map outlives nothing accidentally.
    var dedup = std.StringHashMap(void).init(allocator);
    defer {
        var it = dedup.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        dedup.deinit();
    }

    // ── Iterate every disk source in override order (Task 1) ───────────────
    for (settings_sources.sourceOrder()) |source| {
        const scope = scopeForSource(source);
        if (policy_scope_only and scope != .policy) continue;

        // A scope the source selection switched off contributes no hooks.
        //
        // This loop reads each settings file with a direct `readFileAlloc`
        // rather than through `settings_sources.readSource`, so it was the one
        // settings.json consumer the selection never reached -- and the only
        // one that EXECUTES what it reads. `--setting-sources user` is a
        // documented way to run an untrusted repository ("read neither the
        // project's settings files nor its `.mcp.json`"), and `--restricted`
        // "loads only managed settings and `--settings`"; under either, a
        // `PreToolUse` hook from an excluded scope kept running and could
        // answer `hookSpecificOutput.permissionDecision: "allow"`, which skips
        // the permission step outright. That is exactly the grant the
        // selection exists to withhold, arriving by the back door.
        //
        // `sourceEnabled` forces `.policy` and `.flag` true, so an enterprise
        // hook and a `--settings` hook are unaffected. `security.isHookTrusted`
        // asks the same question for the project/local scopes; it stays, as the
        // fingerprint gate every workspace hook funnels through, but it is no
        // longer the only place the selection is honoured.
        if (!settings_sources.sourceEnabled(source)) continue;

        // One settings source can be composed of more than one file on disk
        // (the user scope is `~/.claude/settings.json` *and*
        // `{zcode_home}/settings.json` -- see `sourceFilePaths`). Each file is
        // read and dispatched on its own so a hooks block in either one fires,
        // and so a `once:true` entry self-removes from the file that actually
        // declared it.
        var files = sourceFilePaths(allocator, ctx.cwd, source) catch continue;
        defer files.deinit(allocator);

        for (files.constSlice()) |path| {
            const data = std.Io.Dir.cwd().readFileAlloc(rt.io, path, allocator, .limited(256 * 1024)) catch continue;
            defer allocator.free(data);

            var cfg = hook_config.parse(allocator, data) catch continue;
            defer cfg.deinit();

            // Trust gate for workspace-derived sources. The settings.json file
            // itself is the trust unit (its command strings are the executed code).
            if (scope == .project or scope == .local) {
                const trusted = security.isHookTrusted(allocator, ctx.cwd, path, scopeName(scope)) catch false;
                if (!trusted) {
                    warnUntrustedWorkspaceHooks(allocator, ctx.cwd, path, cfg.defs.len);
                    continue;
                }
            }

            for (cfg.defs) |def| {
                if (try processDef(allocator, ctx, def, resolved.zcode_home, &dedup, &ran, &last_output, &failed, &elicit, null)) |early| {
                    return withElicitation(settleEarly(allocator, ctx, gate, early, source), &elicit);
                }
            }
        }
    }

    // Each enabled plugin's `hooks/hooks.json`. The docs put it in the same
    // shape as this very source -- "under a top-level `\"hooks\"` key, in the
    // same shape as the `hooks` object in `settings.json`. That lets you copy
    // an existing settings hook in unchanged" -- so it is dispatched through
    // the same `hook_config.parse` + `processDef` pipeline rather than through
    // `plugin_hooks` (the manifest `hooks` key's runner), which hands its
    // child argv + env vars and no stdin. "Copy a settings hook in unchanged"
    // means the JSON event payload on stdin, the shell form, the `matcher`/
    // `if` grammar and the whole stdout contract, and that is one
    // implementation: this one.
    //
    // Both sources load -- "Hooks in `hooks/hooks.json` and in the `hooks`
    // manifest key both load" -- so this is additive and `plugin_hooks` is
    // untouched.
    //
    // Gated on `gate.plugin_hooks_allowed`, not on `policy_scope_only`: see
    // `hooks_snapshot.Gate` for why those two disagree, and the module header
    // there for the documented sentence that names a flag-loaded plugin's
    // `hooks/hooks.json` as one of the non-policy sources bare and safe mode
    // switch off.
    if (gate.plugin_hooks_allowed) {
        if (try runPluginFileHooks(allocator, ctx, resolved.zcode_home, &dedup, &ran, &last_output, &failed, &elicit)) |early| {
            return withElicitation(settleEarly(allocator, ctx, gate, early, null), &elicit);
        }
    }

    // Task 15 (hooks-13): merge session-scoped / frontmatter / skill hooks. They
    // augment the disk-source hooks for the lifetime of the session (agent/skill
    // frontmatter loaders register them). They share the same dedup map and the
    // same per-def dispatch (matcher / `if` / type / timeout / async / contract).
    // Session hooks have no backing settings file, so `once`-removal is a no-op
    // (path = null). Their strings are owned by the registry arena, so the
    // borrowed-slice contract holds for the duration of this call.
    //
    // They are skipped wholesale under `policy_scope_only`: every registration
    // path that exists today comes from a user- or workspace-scope skill or
    // agent frontmatter file (`session_hooks.registerFrontmatter`), i.e. from
    // exactly the customization those flags exclude -- managed settings cannot
    // register a frontmatter hook at all. Previously this loop ran even under
    // `allowManagedHooksOnly`, so a workspace `SKILL.md` kept executing
    // commands an enterprise had switched off. Should a managed-origin
    // registration path ever appear, it needs an origin tag here rather than a
    // blanket exemption.
    if (!policy_scope_only) {
        // Iterated over a SNAPSHOT of the matching defs, not over the
        // registry's live slice: a `once: true` skill-frontmatter hook retires
        // itself from this very registry as it runs (see `retireOnceHook`),
        // which compacts the list under any iteration still reading it. The
        // snapshot's `HookDef` strings keep borrowing the registry arena, which
        // `retire` deliberately does not free.
        const session_defs: []hook_config.HookDef = session_hooks.instance.list(allocator, ctx.event) catch &.{};
        defer allocator.free(session_defs);
        for (session_defs) |def| {
            if (try processDef(allocator, ctx, def, resolved.zcode_home, &dedup, &ran, &last_output, &failed, &elicit, null)) |early| {
                return withElicitation(settleEarly(allocator, ctx, gate, early, null), &elicit);
            }
        }
    }

    return .{ .ran = ran, .blocked = false, .output = last_output, .failed = failed, .elicitation = elicit.take() };
}

/// Where a hook def came from, when that source is a plugin. Threaded down to
/// the spawn so the child gets the two documented variables: "every hook
/// process receives `CLAUDE_PLUGIN_ROOT` and `CLAUDE_PLUGIN_DATA` in its
/// environment [...] so your script can read them from there". Both strings
/// are borrowed for the duration of the dispatch.
pub const PluginOrigin = struct {
    root: []const u8,
    data: []const u8,
};

/// Does `input` carry a `${user_config.*}` reference?
///
/// Only the BRACED spelling, which is the one the docs use and the only one a
/// shell treats as an error: `${user_config.marker}` is a bad substitution (a
/// `.` is not allowed in a parameter name), while a brace-less
/// `$user_config.marker` is the empty expansion of `$user_config` followed by
/// the literal `.marker` and fails nothing.
pub fn referencesUserConfig(input: []const u8) bool {
    return std.mem.indexOf(u8, input, "${user_config.") != null;
}

/// Is this def one of the components the docs say must be REFUSED rather than
/// run, because its field is passed to a shell that would re-parse the
/// substituted value?
///
/// Docs (plugins/manifest-reference, "Fields that run through a shell"):
/// "Shell-form hook commands, monitor commands, and MCP headersHelper reject
/// `${user_config.*}`. A component that references it in one of these fields
/// fails with an error instead of running, because the field's value is
/// passed to a shell that would re-parse the substituted value."
///
/// zcode substitutes `${user_config.*}` NOWHERE -- `PluginSpec` carries no
/// `userConfig` values at all (see the note beside `CLAUDE_PLUGIN_ROOT` in
/// `runCommandWithStdin`) -- so before this check the literal reached the
/// shell, and the SHELL decided the outcome. That made the documented
/// behaviour depend on which `/bin/sh` the machine has: a bad substitution
/// exits 1 under bash (macOS) and 2 under dash (Debian/Ubuntu), and 2 is the
/// documented "block this tool call" signal for a `PreToolUse` hook. So the
/// same plugin let a `Write` through on macOS and denied it on Linux. Refusing
/// the component here is what the docs describe and is the same answer on
/// every platform.
///
/// SHELL FORM only, which is the whole reason the sentence is scoped that way:
/// `runCommandWithStdin` spawns `script` hooks and any def carrying exec-form
/// `args` directly, with no shell to re-parse anything, so those are left
/// alone. `.plugin` only, because `${user_config.*}` has no meaning outside a
/// plugin manifest and a settings-file hook carrying that literal is an
/// operator's own typo, not a documented refusal.
fn rejectsUserConfigReference(def: hook_config.HookDef) bool {
    if (def.source != .plugin) return false;
    if (def.hook_type != .command) return false;
    if (def.args.len > 0) return false;
    return referencesUserConfig(def.body);
}

/// `hooks/hooks.json` files already reported for a `${user_config.*}` in a
/// shell-form command, so a `PreToolUse` hook does not print the same line
/// once per tool call.
///
/// Same shape and the same reasoning as `untrusted_hook_warned_*`: statically
/// backed, because these entries live for the whole process and a never-freed
/// heap key is indistinguishable from a leak. Four slots; a fifth distinct
/// file just repeats its line, which is the harmless failure.
const user_config_warn_slots = 4;
var user_config_warned_bufs: [user_config_warn_slots][4096]u8 = undefined;
var user_config_warned_lens: [user_config_warn_slots]usize = @splat(0);
var user_config_warned_count: usize = 0;
var user_config_warned_lock: std.Io.Mutex = .init;

/// Say, once, that a plugin's shell-form hook command was refused.
///
/// "Fails with an error instead of running" has to be visible: the author sees
/// their hook configured and the session succeed, and otherwise has no way to
/// tell that the guard they wrote never fired. The line names the plugin, the
/// file and the fix (exec-form `args`, where no shell re-parses the value).
fn warnUserConfigInShellForm(plugin_id: []const u8, hooks_path: []const u8) void {
    user_config_warned_lock.lockUncancelable(rt.io);
    defer user_config_warned_lock.unlock(rt.io);
    for (user_config_warned_lens[0..user_config_warned_count], 0..) |len, i| {
        if (std.mem.eql(u8, user_config_warned_bufs[i][0..len], hooks_path)) return;
    }
    if (user_config_warned_count < user_config_warn_slots and hooks_path.len <= user_config_warned_bufs[0].len) {
        const slot = user_config_warned_count;
        @memcpy(user_config_warned_bufs[slot][0..hooks_path.len], hooks_path);
        user_config_warned_lens[slot] = hooks_path.len;
        user_config_warned_count = slot + 1;
    }

    std_io.stderrWriter().print(
        "warning: hooks: plugin '{s}': a shell-form hook command in {s} references ${{user_config.*}}, " ++
            "which is rejected in a field that runs through a shell; the hook was not run. " ++
            "Use exec-form \"args\" for a command that needs an option value.\n",
        .{ plugin_id, hooks_path },
    ) catch {};
}

/// A `HookDef` whose `${CLAUDE_PLUGIN_ROOT}` / `${CLAUDE_PLUGIN_DATA}`
/// references have been substituted, plus the allocations that holds.
const ExpandedDef = struct {
    def: hook_config.HookDef,
    owned: std.ArrayList([]u8) = .empty,
    args: ?[][]const u8 = null,

    fn deinit(self: *ExpandedDef, allocator: std.mem.Allocator) void {
        for (self.owned.items) |s| allocator.free(s);
        self.owned.deinit(allocator);
        if (self.args) |a| allocator.free(a);
    }
};

/// Substitute the plugin path variables in the one place the docs say they are
/// substituted for a hook: its command. "`${CLAUDE_PLUGIN_ROOT}`: the plugin's
/// install directory [...] substituted in skill, command, and agent content,
/// in hook and monitor commands". Exporting the variables into the child env
/// is not enough on its own -- the command STRING has to resolve before the
/// shell is handed it, and in exec form (`args`) no shell ever sees it.
///
/// `$CLAUDE_PLUGIN_ROOT` (brace-less) is substituted too: in shell form the
/// shell would expand it from the env anyway, so leaving it alone would make
/// the two forms disagree for an exec-form hook.
///
/// Returns the def unchanged (with nothing owned) when no reference is
/// present, which is the common case.
fn expandPluginVars(
    allocator: std.mem.Allocator,
    def_in: hook_config.HookDef,
    origin: PluginOrigin,
) !ExpandedDef {
    var out: ExpandedDef = .{ .def = def_in };
    errdefer out.deinit(allocator);

    if (try expandPluginVarsIn(allocator, def_in.body, origin)) |body| {
        try out.owned.append(allocator, body);
        out.def.body = body;
    }

    if (def_in.args.len > 0) {
        var changed = false;
        const args = try allocator.alloc([]const u8, def_in.args.len);
        out.args = args;
        for (def_in.args, 0..) |arg, i| {
            if (try expandPluginVarsIn(allocator, arg, origin)) |expanded| {
                try out.owned.append(allocator, expanded);
                args[i] = expanded;
                changed = true;
            } else {
                args[i] = arg;
            }
        }
        if (changed) {
            out.def.args = args;
        } else {
            allocator.free(args);
            out.args = null;
        }
    }

    return out;
}

/// `input` with both plugin path variables substituted, or null when neither
/// appears (so the caller can keep borrowing the original).
fn expandPluginVarsIn(
    allocator: std.mem.Allocator,
    input: []const u8,
    origin: PluginOrigin,
) !?[]u8 {
    const vars = [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "CLAUDE_PLUGIN_ROOT", .value = origin.root },
        .{ .name = "CLAUDE_PLUGIN_DATA", .value = origin.data },
    };

    var present = false;
    for (vars) |v| {
        if (std.mem.indexOf(u8, input, v.name) != null) {
            present = true;
            break;
        }
    }
    if (!present) return null;

    var buf = std_io.StringBuilder.init(allocator);
    errdefer buf.deinit();

    var cursor: usize = 0;
    outer: while (cursor < input.len) {
        if (input[cursor] == '$') {
            // `${NAME}` first, then the brace-less `$NAME`.
            for (vars) |v| {
                const braced_len = v.name.len + 3; // "${" + name + "}"
                if (cursor + braced_len <= input.len and
                    input[cursor + 1] == '{' and
                    std.mem.eql(u8, input[cursor + 2 ..][0..v.name.len], v.name) and
                    input[cursor + braced_len - 1] == '}')
                {
                    try buf.appendSlice(v.value);
                    cursor += braced_len;
                    continue :outer;
                }
                if (cursor + 1 + v.name.len <= input.len and
                    std.mem.eql(u8, input[cursor + 1 ..][0..v.name.len], v.name) and
                    // Not a longer identifier that merely starts with the name
                    // (`$CLAUDE_PLUGIN_ROOT_EXTRA` is a different variable).
                    !isIdentByte(if (cursor + 1 + v.name.len < input.len) input[cursor + 1 + v.name.len] else 0))
                {
                    try buf.appendSlice(v.value);
                    cursor += 1 + v.name.len;
                    continue :outer;
                }
            }
        }
        try buf.appendSlice(input[cursor .. cursor + 1]);
        cursor += 1;
    }

    return try buf.toOwnedSlice();
}

fn isIdentByte(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}

/// Dispatch every enabled plugin's `hooks/hooks.json` for the live event.
///
/// Trust: an untrusted workspace plugin is already `enabled == false` by the
/// time `plugins.list` returns it (`appendPluginsFromRoot` passes the
/// workspace trust status as the plugin's `trust_default`), so the
/// `!plugin.enabled` skip below is the same gate `security.isHookTrusted`
/// applies to a project-scope `settings.json` -- the plugin, rather than the
/// one file, is the trust unit, which is how every other plugin component is
/// already gated.
///
/// `path` is null, so a `once: true` entry does not self-remove: the rewrite
/// matches a def by its literal command string and this source's commands have
/// been expanded, so an exact-match removal could not find the entry it meant.
/// Same contract as session-registered hooks.
///
/// A missing or malformed `hooks/hooks.json` is skipped, never fatal: a broken
/// plugin must not take the event down.
fn runPluginFileHooks(
    allocator: std.mem.Allocator,
    ctx: HookContext,
    zcode_home: []const u8,
    dedup: *std.StringHashMap(void),
    ran: *bool,
    last_output: *[]u8,
    failed: *bool,
    elicit: *ElicitationAccumulator,
) !?HookRunResult {
    const plugin_list = plugins.list(allocator, ctx.cwd) catch return null;
    defer plugins.freeList(allocator, plugin_list);

    for (plugin_list) |plugin| {
        if (!plugin.enabled) continue;

        const hooks_path = std.fs.path.join(allocator, &.{ plugin.root_path, "hooks", "hooks.json" }) catch continue;
        defer allocator.free(hooks_path);
        const data = std.Io.Dir.cwd().readFileAlloc(rt.io, hooks_path, allocator, .limited(256 * 1024)) catch continue;
        defer allocator.free(data);

        var cfg = hook_config.parse(allocator, data) catch continue;
        defer cfg.deinit();
        if (cfg.defs.len == 0) continue;

        // `${CLAUDE_PLUGIN_DATA}` "resolves to `~/.claude/plugins/data/<id>/`
        // and is created when first referenced", keyed on the plugin's id and
        // NOT on its root -- the variable exists to outlive the version
        // directory `CLAUDE_PLUGIN_ROOT` names. `plugins.dataDirAlloc` is the
        // one place that computes it, so this spawn path,
        // `plugins.runSingle` and `plugin_hooks.runSingle` cannot drift about
        // what the variable means.
        const plugin_data = plugins.dataDirAlloc(allocator, plugin.plugin_id) catch continue;
        defer allocator.free(plugin_data);
        const origin: PluginOrigin = .{ .root = plugin.root_path, .data = plugin_data };

        for (cfg.defs) |def| {
            // Re-tag the def with its real origin. `hook_config.parse` reads a
            // settings-shaped document and so defaults every def to
            // `.settings`, which made a plugin's copy of a handler collide
            // with a settings file's in `dedupSeen` -- "a plugin's [...] copy
            // of the same handler stays separate".
            var tagged = def;
            tagged.source = .plugin;
            tagged.plugin_id = plugin.plugin_id;

            var expanded = expandPluginVars(allocator, tagged, origin) catch continue;
            defer expanded.deinit(allocator);

            // "A component that references it in one of these fields fails
            // with an error instead of running." Reported and skipped, never
            // run: it is not a hook that ran (so `ran`/`last_output` stay
            // untouched) and not a hook that FAILED (so `onFailure: block`
            // cannot turn a plugin author's mistake into a denied tool call
            // -- the refusal is the component's, not the session's).
            if (rejectsUserConfigReference(expanded.def)) {
                warnUserConfigInShellForm(plugin.plugin_id, hooks_path);
                continue;
            }

            if (try processDef(allocator, ctx, expanded.def, zcode_home, dedup, ran, last_output, failed, elicit, origin)) |early| {
                return early;
            }
        }
    }

    return null;
}

/// hooks-permissions-06: `hook_exec_mcp_tool.Invoker` adapter onto the real,
/// live MCP client registry. `ctx` is `HookContext.mcp_ctx` cast back to its
/// concrete type -- this is the one place in the hooks package that knows
/// what that opaque handle actually is. `mcp.Client.invoke` has no per-call
/// timeout knob today, so `timeout_ms` (the hook's configured/default
/// timeout, already computed by `computeTimeoutMs`) is accepted but not yet
/// enforced here; a stuck server tool call blocks for as long as the
/// client's own transport-level timeout allows, same as a direct model-
/// facing `mcp_invoke` tool call today.
fn mcpToolInvoker(
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
    server: []const u8,
    tool: []const u8,
    input_json: []const u8,
    timeout_ms: u64,
) anyerror!hook_exec_mcp_tool.InvokeResult {
    _ = timeout_ms;
    const client: *mcp_client.Client = @ptrCast(@alignCast(ctx));
    const output = try client.invoke(server, tool, input_json);
    // `Client.invoke` already degrades transport/protocol failures to a
    // descriptive text result (mirroring the model-facing `mcp_invoke` tool)
    // rather than a distinct Zig error, so there is no separate "is_error"
    // signal to plumb through here; `allocator` here is expected to be the
    // same underlying allocator as `client.allocator` in every real
    // (non-test) construction, so the caller's `allocator.free(result.output)`
    // frees the same allocation `invoke` made.
    _ = allocator;
    return .{ .output = output, .is_error = false };
}

/// What a prompt verifier's `ok: false` COSTS -- the three shapes the hooks
/// reference's per-event table resolves to.
pub const PromptBlockDelivery = enum {
    /// The turn ends and the reason appears to the user as a warning line.
    /// `continueOnBlock`'s default, on every event.
    end_turn,
    /// THIS TOOL CALL is denied and the reason comes back as its tool error, so
    /// the model can adjust and keep working. PreToolUse with
    /// `continueOnBlock: true`: "equivalent to a command hook's
    /// `permissionDecision: \"deny\"`".
    deny_tool_call,
    /// The reason is fed back to Claude as context and the turn continues.
    /// `continueOnBlock: true` on the events with no pending call to deny.
    feed_back_and_continue,
};

/// Resolve the documented per-event meaning of `ok: false`. Pure, so the table
/// is testable without a model call.
///
/// The distinction this exists to keep straight: `continueOnBlock` is about
/// whether the TURN survives, never about whether the ACTION happens. On
/// PreToolUse those two used to be conflated -- "continue" was implemented as
/// "do not block", so the denied tool ran and the model was told it had
/// succeeded. A prompt judge configured exactly as documented could not refuse
/// a single call.
///
/// Encoded here: the default (`end_turn`), and PreToolUse's deny. The rest of
/// the table is still handled by its own consumers and is NOT folded in --
/// `PostToolUseFailure` / `TaskCreated` / `TaskCompleted` return the reason as a
/// tool result "regardless of `continueOnBlock`" (see `tools/task.zig`), and
/// `PostToolBatch` / `UserPromptSubmit` / `UserPromptExpansion` are documented
/// to end the turn regardless. Folding those in means changing what those
/// events do today, which is a separate change from this one.
pub fn promptBlockDelivery(event: HookEvent, continue_on_block: bool) PromptBlockDelivery {
    if (!continue_on_block) return .end_turn;
    if (event == .pre_tool_use) return .deny_tool_call;
    return .feed_back_and_continue;
}

/// Apply `once` after a hook has run SUCCESSFULLY: "If true, Claude Code
/// removes the hook after its first successful run. A run that fails, blocks
/// with exit code 2, or times out leaves the hook in place ... Only honored for
/// hooks declared in skill frontmatter; ignored in settings files and agent
/// frontmatter."
///
/// Both halves of that sentence live here, which is the point of the function:
///
///   * The SCOPE is `def.source` (`hook_config.SourceKind`), not a proxy. The
///     proxy this replaces -- "the def came with a settings.json path" -- was
///     the rule's exact inverse, so `once` fired in the one place the docs
///     exempt and was inert in the one place they honour it. Worse than inert:
///     it REWROTE the operator's settings.json, deleting a standing
///     `PreToolUse` guard from disk after its first call. A settings-file or
///     agent-frontmatter `once` is now a no-op, and nothing in the tree rewrites
///     a settings file to apply it.
///
///   * The TRIGGER is a successful run. Every call site passes a def that has
///     just run without blocking, timing out or failing, so a guard whose
///     script is broken keeps guarding.
///
/// Retirement is from the SESSION registry, which is where skill frontmatter
/// hooks live for the rest of the session -- so the skill's own hook stops
/// firing without touching any file on disk.
fn retireOnceHook(def: hook_config.HookDef) void {
    if (!def.once) return;
    if (def.source != .skill_frontmatter) return;
    if (session_hooks.instance.retire(def)) {
        log_hooks.debug("retired once:true skill hook (matcher={s})", .{def.matcher});
    }
}

/// Process a single hook def for the current event. Returns a non-null
/// `HookRunResult` when this def produced a short-circuiting outcome the caller
/// must return immediately (a block, a contract signal, or a prompt/http
/// additionalContext); returns null when the def was skipped or ran without a
/// short-circuit so the caller should continue to the next def. `ran` and
/// `last_output` are threaded by pointer so the running aggregate state matches
/// the original inline loop exactly.
///
/// `plugin_origin` is non-null only for a def that came from a plugin's
/// `hooks/hooks.json`; it carries the two plugin path variables down to the
/// subprocess env. Null for every settings/session def.
///
/// There is deliberately no settings-file path parameter. One used to be
/// threaded here for `once`-removal, and "the def has a path" was read as "this
/// def's `once` is live" -- the exact inverse of the documented scope, which
/// bites only in a settings file. `once` now reads `def.source`; see
/// `retireOnceHook`.
fn processDef(
    allocator: std.mem.Allocator,
    ctx: HookContext,
    def: hook_config.HookDef,
    zcode_home: []const u8,
    dedup: *std.StringHashMap(void),
    ran: *bool,
    last_output: *[]u8,
    failed: *bool,
    elicit: *ElicitationAccumulator,
    plugin_origin: ?PluginOrigin,
) !?HookRunResult {
    const engine_event = ctx.event;
    const tool_event = isToolEvent(engine_event);

    if (def.event != engine_event) return null;

    // Task 13 (hooks-19): collapse identical hooks. Two defs with the
    // same shell + body + `if` are duplicates and must run only once.
    // The key is built once and inserted on first sight; a repeat hit
    // skips the def before any matcher/exec work. `dedupSeen` owns the
    // duped key bytes so a later source's freed `cfg` cannot dangle them.
    if (try dedupSeen(allocator, dedup, def)) return null;

    // Tool events match on tool name + serialized input; non-tool
    // lifecycle events match on their single discriminating field.
    if (tool_event) {
        if (!hook_matcher.matchesTool(def.matcher, ctx.tool_name, ctx.tool_args)) return null;
    } else if (!hook_event.hasMatcherSupport(engine_event)) {
        // "If you add a `matcher` field to an event without matcher support,
        // it is silently ignored." No filtering at all for these eleven --
        // see `hook_event.hasMatcherSupport`. Evaluating the matcher instead
        // compared a concrete value against the empty discriminator these
        // events have, which never matches, so a `Stop` hook written with a
        // leftover `"matcher": "Bash"` was dropped on the floor.
    } else if (engine_event == .file_changed) {
        // FileChanged's matcher is the watch list as well as the filter, so
        // which field a segment is compared against depends on the segment.
        if (!matchesFileChanged(def.matcher, ctx)) return null;
    } else if (pipeOnlyMatchEvent(engine_event)) {
        // StopFailure matches a free-text error, so a comma or a space is a
        // literal, not a list separator.
        if (!hook_matcher.matchesFieldPipeOnly(def.matcher, matchFieldFor(ctx))) return null;
    } else {
        if (!hook_matcher.matchesField(def.matcher, matchFieldFor(ctx))) return null;
    }

    // hooks-05: the `if` permission-rule pre-filter is a second, finer
    // gate applied after `matcher`. For tool events it must match the
    // call (`Tool(content)`); a non-empty `if` on a non-tool event
    // cannot be evaluated, so the hook is skipped
    // (utils/hooks.ts:1835-1840).
    if (tool_event) {
        if (!hook_matcher.matchesIf(def.if_cond, ctx.tool_name, ctx.tool_args, ctx.cwd)) return null;
    } else if (std.mem.trim(u8, def.if_cond, " \t").len > 0) {
        return null;
    }

    // cli-flags-14: `-d, --debug hooks` (or `api,hooks`) trace point for the
    // settings.json/`.claude`/`.zcode` JSON-contract hook path -- the one
    // most users actually configure (contrast the legacy per-event `.sh`
    // file path in `run()` above, which has its own `log_hooks.debug` call).
    log_hooks.debug("dispatching hook (type={s} matcher={s}) for event {s}", .{
        @tagName(def.hook_type), def.matcher, eventName(engine_event),
    });

    const payload = buildEventPayload(allocator, ctx) catch return null;
    defer allocator.free(payload);

    // hooks-07 / bench-r18: `once` is NOT applied here, and in particular it is
    // never applied to a settings file. See `retireOnceHook`, which is called
    // on the success paths below, and `hook_config.SourceKind` for the
    // documented scope. `path` is still threaded down for the trust/diagnostic
    // callers; it is no longer a stand-in for "this def may be rewritten".

    // Task 6 (hooks-02): dispatch by hook type. command/script run locally;
    // prompt/agent query an LLM with the payload as `$ARGUMENTS`; http POSTs
    // it; mcp_tool invokes an already-configured MCP server's tool.
    switch (def.hook_type) {
        .command, .script => {},
        .prompt, .agent => {
            ran.* = true;
            // The dispatch's budget binds the verifier's model call too: at
            // session exit the user is waiting on the process, and a prompt
            // hook's 30s (or an agent hook's 60s) is a hang there just as a
            // command hook's ten minutes is. See `hookAdapterOverrides` for
            // what the number bounds on the provider transport.
            const verifier_timeout_ms = dispatchTimeoutMs(ctx, def);
            var outcome = (if (def.hook_type == .agent)
                hook_exec_prompt.runAgentHook(allocator, def, payload, verifier_timeout_ms)
            else
                hook_exec_prompt.runPromptHook(allocator, def, payload, verifier_timeout_ms)) catch
                return failureResult(allocator, ctx, def, last_output, failed, "could not run");
            defer outcome.deinit(allocator);

            // A model/parse failure is a FAILURE, not a verdict: `onFailure`
            // decides whether it proceeds or becomes the exit-2 outcome.
            var run_failed = false;
            if (outcome.error_message) |msg| {
                run_failed = true;
                if (try failureResult(allocator, ctx, def, last_output, failed, msg)) |blocked_result| {
                    return blocked_result;
                }
            }

            // A prompt/agent verifier returning ok:false blocks the event
            // with its reason (reference: outcome 'blocking',
            // preventContinuation, stopReason). A non-blocking error just
            // continues to the next hook.
            if (outcome.blocked) {
                const reason = outcome.reason orelse "";
                // Allocate, then free: an errdefer frees `last_output.*`, so a failed
                // allocation after the free freed it twice.
                const next_output_2 = try allocator.dupe(u8, reason);
                allocator.free(last_output.*);
                last_output.* = next_output_2;
                // hooks-permissions-08: `continueOnBlock` (prompt hooks only)
                // says what an `ok: false` COSTS. See `promptBlockDelivery` for
                // the documented table and for why "continue" is not the same
                // answer as "allow".
                const continue_on_block = def.hook_type == .prompt and def.continue_on_block;
                switch (promptBlockDelivery(engine_event, continue_on_block)) {
                    // "the tool call is denied ... Set `continueOnBlock: true`
                    // to instead return the reason to Claude as the tool error
                    // so it can adjust and continue, equivalent to a command
                    // hook's `permissionDecision: \"deny\"`." So the shape
                    // returned is that deny: `agent_tools.preToolHookAction`
                    // already turns `permission == .deny` into a blocked trace
                    // whose text reaches the model as this call's tool error.
                    // `blocked` stays false because that flag is the
                    // end-the-turn signal, which is what this field opts out of.
                    .deny_tool_call => return .{
                        .ran = true,
                        .blocked = false,
                        .output = last_output.*,
                        .continue_run = true,
                        .permission = .deny,
                        .permission_reason = try dupeOpt(allocator, reason),
                    },
                    // No pending call to deny: the reason itself is the
                    // delivery, as context on the continuing turn.
                    .feed_back_and_continue => return .{
                        .ran = true,
                        .blocked = false,
                        .output = last_output.*,
                        .continue_run = true,
                        .stop_reason = try dupeOpt(allocator, reason),
                        .additional_context = try dupeOpt(allocator, reason),
                    },
                    // The default: the turn ends and the reason is shown to the
                    // user as a warning line.
                    .end_turn => return .{
                        .ran = true,
                        .blocked = true,
                        .output = last_output.*,
                        .stop_reason = try dupeOpt(allocator, reason),
                    },
                }
            }
            if (!run_failed) retireOnceHook(def);
            return null;
        },
        .mcp_tool => {
            // hooks-permissions-06: invoke an already-configured MCP server's
            // tool. When `ctx.mcp_ctx` carries a live client (every real,
            // non-test call site -- see agent_tools.zig/agent_runtime.zig's
            // HookContext construction), this actually calls the server/tool
            // via `mcpToolInvoker`. With no live client wired (most unit
            // tests), it degrades to the documented non-blocking error
            // instead of silently doing nothing -- but the type is fully
            // parsed/dispatched either way, unlike before where it was
            // silently dropped at parse time.
            ran.* = true;
            // The substitution table is built from the payload rather than
            // hard-coded to two flat entries, so the dotted paths the docs
            // name (`${tool_input.file_path}`) actually resolve instead of
            // missing and substituting "".
            var field_table = hook_exec_mcp_tool.buildFields(allocator, ctx.tool_name, ctx.tool_args) catch
                return failureResult(allocator, ctx, def, last_output, failed, "could not run");
            defer field_table.deinit();
            const mcp_timeout_ms = dispatchTimeoutMs(ctx, def);
            const invoker: ?hook_exec_mcp_tool.Invoker = if (ctx.mcp_ctx != null) mcpToolInvoker else null;
            // bench-r26: same reachability problem as the `command` hook's
            // `std.process.run`, for the same `mcp_tool` 10-minute default. A
            // stdio-transport server is answered by a blocking pipe read, and
            // the SIGTERM handler deliberately does NOT sweep
            // `stdio_servers.killTrackedGroups()` any more (killing an MCP
            // server there would break a `SessionEnd` hook of type `mcp_tool`
            // before it ran), so nothing cuts this wait short. Mark it so the
            // handler keeps the hard exit while it is in flight. See
            // `core/terminate.zig`.
            terminate.enterUninterruptibleWait();
            const invoked = hook_exec_mcp_tool.runMcpToolHook(allocator, def, field_table.fields, mcp_timeout_ms, invoker, ctx.mcp_ctx);
            terminate.leaveUninterruptibleWait();
            var outcome = invoked catch
                return failureResult(allocator, ctx, def, last_output, failed, "could not run");
            defer outcome.deinit(allocator);
            var run_failed = false;
            if (outcome.error_message) |msg| {
                run_failed = true;
                if (try failureResult(allocator, ctx, def, last_output, failed, msg)) |blocked_result| {
                    return blocked_result;
                }
            }
            if (outcome.blocked) {
                const reason = outcome.reason orelse "";
                // Allocate, then free: an errdefer frees `last_output.*`, so a failed
                // allocation after the free freed it twice.
                const next_output_3 = try allocator.dupe(u8, reason);
                allocator.free(last_output.*);
                last_output.* = next_output_3;
                return .{
                    .ran = true,
                    .blocked = true,
                    .output = last_output.*,
                    .stop_reason = try dupeOpt(allocator, reason),
                };
            }
            if (!run_failed) retireOnceHook(def);
            if (outcome.additional_context) |ac| {
                // Allocate, then free: an errdefer frees `last_output.*`, so a failed
                // allocation after the free freed it twice.
                const next_output_4 = try allocator.dupe(u8, "");
                allocator.free(last_output.*);
                last_output.* = next_output_4;
                return .{
                    .ran = true,
                    .blocked = false,
                    .output = last_output.*,
                    .additional_context = try dupeOpt(allocator, ac),
                };
            }
            return null;
        },
        .http => {
            // Task 7 (hooks-15): POST the payload to the hook URL, gated
            // by the allowlist + SSRF guard + env-var header
            // interpolation. SessionStart/Setup http hooks are skipped to
            // avoid the reference deadlock guard (utils/hooks.ts:1850).
            if (engine_event == .session_start or engine_event == .setup) return null;
            ran.* = true;
            const allowlist = hook_exec_http.readAllowlist(allocator, ctx.cwd);
            defer hook_exec_http.freeAllowlist(allowlist, allocator);
            // `httpHookAllowedEnvVars` narrows what a header may carry: a
            // variable is interpolated only when the hook's own
            // `allowedEnvVars` and this setting both name it.
            const env_allowlist = hook_exec_http.readEnvAllowlist(allocator, ctx.cwd);
            defer hook_exec_http.freeEnvAllowlist(env_allowlist, allocator);
            // Computed AFTER the two allowlist reads, so the settings walk
            // they do is not charged to a 1.5-second exit budget, and before
            // the POST, which is the thing the budget has to bound. Without
            // this a `SessionEnd` http hook ran under the 10-minute
            // `HTTP_TIMEOUT_MS` default -- the hang the budget exists for.
            const http_timeout_ms = dispatchTimeoutMs(ctx, def);
            var outcome = hook_exec_http.runHttpHook(allocator, def, payload, allowlist, env_allowlist, http_timeout_ms) catch
                return failureResult(allocator, ctx, def, last_output, failed, "could not run");
            defer outcome.deinit(allocator);

            // A transport error, an SSRF/allowlist refusal or a non-2xx status
            // is a failure; `onFailure` decides what it costs.
            var run_failed = false;
            if (outcome.error_message) |msg| {
                run_failed = true;
                if (try failureResult(allocator, ctx, def, last_output, failed, msg)) |blocked_result| {
                    return blocked_result;
                }
            }

            // A response that blocks (decision:block or permission deny)
            // short-circuits the event with its reason; an injected
            // additionalContext (or a non-blocking error) just continues.
            if (outcome.blocked) {
                const reason = outcome.reason orelse "";
                // Allocate, then free: an errdefer frees `last_output.*`, so a failed
                // allocation after the free freed it twice.
                const next_output_5 = try allocator.dupe(u8, reason);
                allocator.free(last_output.*);
                last_output.* = next_output_5;
                return .{
                    .ran = true,
                    .blocked = true,
                    .output = last_output.*,
                    .stop_reason = try dupeOpt(allocator, reason),
                };
            }
            if (!run_failed) retireOnceHook(def);
            if (outcome.additional_context) |ac| {
                // Allocate, then free: an errdefer frees `last_output.*`, so a failed
                // allocation after the free freed it twice.
                const next_output_6 = try allocator.dupe(u8, "");
                allocator.free(last_output.*);
                last_output.* = next_output_6;
                return .{
                    .ran = true,
                    .blocked = false,
                    .output = last_output.*,
                    .additional_context = try dupeOpt(allocator, ac),
                };
            }
            return null;
        },
    }

    ran.* = true;

    // Task 16 (hooks-18): show the hook's `statusMessage` in the spinner while it
    // runs. A no-op when the hook sets no message or no spinner is installed.
    hook_events.instance.emitStatus(def.status_message);

    // Task 16 (hooks-14): a stable-ish id correlating this run's started/response
    // pair. The hook "name" is its body (command), matching the reference, which
    // uses the command string as the hookName.
    var id_buf: [24]u8 = undefined;
    const hook_id = std.fmt.bufPrint(&id_buf, "{x}", .{clock.nowNanos()}) catch "hook";

    // Task 12 (hooks-06): a command hook flagged `async` / `asyncRewake`
    // runs in the background. Spawn it, hand the child to the pending
    // registry, and return immediately as ran-but-not-blocked so the turn
    // is never stalled (reference utils/hooks.ts:995). The agent loop
    // later drains finished background hooks via
    // async_hook_registry.checkResponses. A spawn failure degrades to
    // "skip this hook" rather than crashing the turn.
    //
    // A shared exit budget (`ctx.exit_budget`) deliberately does NOT bound
    // this branch: the budget is how long the session WAITS on its hooks, and
    // an `async` hook is the one kind nothing waits on. Charging it to the
    // budget would shorten the synchronous hooks after it for a run that never
    // delayed the exit, and bounding it to a 1.5-second exit budget would make
    // `async` mean the opposite of what it says.
    if (def.is_async or def.async_rewake) {
        spawnAsyncCommand(allocator, def, sessionCwd(ctx), ctx.cwd, zcode_home, payload, engine_event, plugin_origin) catch {};
        return null;
    }

    // Task 16 (hooks-14): broadcast the start of a synchronous command hook so a
    // transcript/SDK consumer can render it. Gated inside the emitter by the
    // always-emit set + the SDK toggle.
    hook_events.instance.emitStarted(engine_event, hook_id, def.body);

    // Task 8: per-hook timeout. `def.timeout_s` (the parsed `timeout`,
    // in seconds) overrides the command default; on expiry the hook is a
    // non-blocking error (continue to the next hook), matching the
    // reference's cancelled/abort outcome.
    // The hook's OWN budget. A shared dispatch budget (`ctx.exit_budget`) is
    // applied by `runCommandWithStdin` immediately before the spawn rather
    // than here, so the payload temp file, the env map and the project-dir
    // resolution between the two are not charged to it. Those are file I/O,
    // and on a loaded machine they are a material slice of a 1.5-second
    // SessionEnd budget -- charged here, the hook could be killed before its
    // first line for reasons that have nothing to do with the hook.
    const cmd_timeout_ms = computeTimeoutMs(engine_event, def.hook_type, def.timeout_s);
    // hooks-permissions-07 / -missed-163: a `script` hook, or a `command` hook
    // carrying exec-form `args`, is spawned directly (no shell) so its args
    // are never re-parsed by a shell -- see runCommandWithStdin's doc comment.
    const direct_spawn = def.hook_type == .script or def.args.len > 0;
    // hooks-permissions-missed-163: an inline `script:` hook (no `file` key)
    // has no on-disk path to exec -- `def.body` is raw script SOURCE TEXT,
    // not a path, and would fail at spawn time as an invalid executable path
    // if handed to `exec` as-is. Materialize it as a fresh, executable temp
    // file (deleted after the run) and exec THAT instead, exactly like a
    // `file`-based script hook already does. `command` hooks and file-based
    // script hooks are unaffected: `command_path` just aliases `def.body`.
    var inline_script_path: ?[]u8 = null;
    defer if (inline_script_path) |p| {
        std.Io.Dir.cwd().deleteFile(rt.io, p) catch {};
        allocator.free(p);
    };
    const command_path: []const u8 = blk: {
        if (def.hook_type == .script and def.script_inline) {
            const p = writeInlineScriptTempFile(allocator, zcode_home, def.body) catch |err| {
                log_hooks.debug("failed to materialize inline script hook: {s}", .{@errorName(err)});
                return failureResult(allocator, ctx, def, last_output, failed, "could not start");
            };
            inline_script_path = p;
            break :blk p;
        }
        break :blk def.body;
    };
    const run_res = runCommandWithStdin(allocator, command_path, def.args, direct_spawn, sessionCwd(ctx), ctx.cwd, zcode_home, payload, engine_event, cmd_timeout_ms, ctx.exit_budget, plugin_origin) catch
        return failureResult(allocator, ctx, def, last_output, failed, "could not start");
    defer allocator.free(run_res.stdout);
    defer allocator.free(run_res.stderr);
    if (run_res.timed_out) {
        // Task 16: a timed-out hook reports a `cancelled` response (reference
        // outcome 'cancelled'), so a consumer sees the run end rather than hang.
        // Same synchronous-response carve-out as the success path below.
        if (hook_event.emitsSyncResponseEvent(engine_event)) {
            hook_events.instance.emitResponse(engine_event, hook_id, def.body, "", "", null, .cancelled);
        }
        return failureResult(allocator, ctx, def, last_output, failed, "timed out");
    }

    var parsed = hook_io.parseOutput(allocator, run_res.stdout);
    defer parsed.deinit();
    foldPermissionRequestDecision(engine_event, &parsed.output);
    // "Claude Code discards `reason`, `systemMessage`, and `continue` from an
    // Elicitation hook's JSON output, whichever `action` you return" (and the
    // same sentence for ElicitationResult). Dropped here, before anything
    // reads them, so a hook answering an elicitation cannot also stop the
    // session or inject a system message through carriers this event does not
    // have.
    if (isElicitationEvent(engine_event)) {
        parsed.output.reason = null;
        parsed.output.system_message = null;
        parsed.output.continue_run = null;
    }
    // The two carriers that belong to ONE event each, dropped for every other
    // event right here beside the elicitation drop and for the same reason:
    // a carrier is only a carrier on the event that documents it, and the
    // cheapest way for that to stay true is for the parse to be narrowed once
    // rather than for each consumer to re-check which event it is holding.
    //
    //   * `initialUserMessage` is SessionStart's. Left universal, any hook
    //     could inject a user turn -- a PreToolUse guard would get to put
    //     words in the user's mouth.
    //   * `updatedToolOutput` / `updatedMCPToolOutput` are PostToolUse's
    //     ("PostToolUse decision control"), and reach the one seam that can
    //     apply them. `PostToolUseFailure` shares that seam and the same tool
    //     result, so it keeps them.
    if (engine_event != .session_start) parsed.output.initial_user_message = null;
    if (engine_event != .post_tool_use and engine_event != .post_tool_use_failure) {
        parsed.output.updated_tool_output = null;
        parsed.output.updated_mcp_tool_output = null;
    }

    // ── The documented 10,000-character ceiling ───────────────────────────
    // "A hook's `additionalContext`, `systemMessage`, and `initialUserMessage`
    // strings, and its plain stdout, are capped at 10,000 characters ...
    // Claude Code measures each string on its own ... Over the limit: except
    // for PreCompact stdout, Claude Code saves the output to a file in the
    // session directory. It replaces the output with the file path and a
    // preview of up to the first 2,000 characters."
    //
    // Applied HERE, immediately after the parse and before anything reads the
    // strings, because this is the one place all of them exist side by side:
    // `additional_context`, `system_message`, `reason`, the plain stdout that
    // becomes context for the four events `addsPlainStdoutAsContext` names,
    // and the stderr that becomes a block reason. Capping downstream instead
    // would mean capping in each consumer, and the consumer that was forgotten
    // would be the one that floods the request.
    //
    // Every string is measured on its own, so two over-cap carriers from one
    // hook produce two spill files -- which is what "measures each string on
    // its own" means, and what lets the operator see which carrier ran away.
    var capped_store: hook_output_cap.Store = .{};
    defer capped_store.deinit(allocator);
    const spill_dir: ?[]u8 = hook_output_cap.sessionDirAlloc(allocator, ctx.transcript_path, zcode_home);
    defer if (spill_dir) |d| allocator.free(d);
    if (parsed.output.additional_context) |v| {
        parsed.output.additional_context = hook_output_cap.apply(allocator, &capped_store, capSite(spill_dir, engine_event, "additionalContext"), v);
    }
    if (parsed.output.system_message) |v| {
        parsed.output.system_message = hook_output_cap.apply(allocator, &capped_store, capSite(spill_dir, engine_event, "systemMessage"), v);
    }
    if (parsed.output.reason) |v| {
        parsed.output.reason = hook_output_cap.apply(allocator, &capped_store, capSite(spill_dir, engine_event, "reason"), v);
    }
    if (parsed.output.initial_user_message) |v| {
        parsed.output.initial_user_message = hook_output_cap.apply(allocator, &capped_store, capSite(spill_dir, engine_event, "initialUserMessage"), v);
    }

    // ── `systemMessage` goes to the OPERATOR, and only to the operator ─────
    //
    // "Warning message shown to the user. In Agent SDK and `--output-format
    // stream-json` output, it can arrive as an `SDKInformationalMessage`."
    // Broadcast here, after the cap (the cap is measured on the string, so
    // emitting before it would put the uncapped text on the wire) and before
    // the `text` precedence below, which is the model-facing channel this
    // field is deliberately not part of. See `core/hook_notice.zig` for why
    // it is its own sink and not a `hook_events` phase.
    //
    // Synchronous hooks only: this function returns before here for an
    // `async` / `asyncRewake` def, and that is the documented split --
    // "Unlike a synchronous hook's `systemMessage`, neither field is shown to
    // you" for a background hook, whose two fields go to Claude on the next
    // turn instead.
    if (parsed.output.system_message) |sm| {
        hook_notice.instance.emit(.{
            .hook_event = hook_event.canonicalName(engine_event),
            .message = sm,
        });
    }

    // What the hook SAID, in the precedence the docs give: an explicit
    // `additionalContext`, then a JSON `reason`, then plain stdout -- and, for a
    // hook that exited non-zero with nothing on stdout, its stderr, which the
    // exit-code table names as the reason ("Stderr is the reason" at exit 2,
    // "shows stderr to Claude" for PostToolUse). stderr is the last resort
    // rather than appended, so a chatty hook that writes progress to stderr and
    // its verdict to stdout still speaks through stdout.
    //
    // PreCompact's stdout is the one carve-out the docs name: it is compaction
    // INSTRUCTIONS, not context, so handing the summariser a file path instead
    // of them would silently drop them. "Claude Code cuts longer output at the
    // cap and appends a marker" instead.
    const raw_stdout_text = std.mem.trim(u8, run_res.stdout, " \t\r\n");
    const stdout_text = if (engine_event == .pre_compact)
        hook_output_cap.applyTruncating(allocator, &capped_store, raw_stdout_text)
    else
        hook_output_cap.apply(allocator, &capped_store, capSite(spill_dir, engine_event, "stdout"), raw_stdout_text);
    const stderr_text = hook_output_cap.apply(
        allocator,
        &capped_store,
        capSite(spill_dir, engine_event, "stderr"),
        std.mem.trim(u8, run_res.stderr, " \t\r\n"),
    );
    //
    // A hook whose stdout IS a single JSON object has already said everything
    // it has to say through the contract's named carriers, so its raw bytes
    // are never the message. Without this guard the fallback handed the whole
    // JSON document to `last_output` -- which `agent_tools` appends to the
    // tool result the model reads -- so a PostToolUse hook whose only output
    // was `{"systemMessage":"..."}` got an operator warning, and the field
    // names around it, injected into the conversation. `plain_context`
    // seventy lines below already carried exactly this guard; the two have to
    // agree on what "plain" means, because they read the same bytes.
    //
    // stderr is unaffected: a JSON-printing hook that exits non-zero still
    // speaks through stderr, which is what the exit-code table promises.
    const plain_stdout: []const u8 = if (parsed.isJsonObject()) "" else stdout_text;
    const text = parsed.output.additional_context orelse
        parsed.output.reason orelse
        (if (plain_stdout.len > 0 or run_res.exit_code == 0) plain_stdout else stderr_text);
    // Allocate, then free: an errdefer frees `last_output.*`, so a failed
    // allocation after the free freed it twice.
    const next_output_7 = try allocator.dupe(u8, text);
    allocator.free(last_output.*);
    last_output.* = next_output_7;

    // hooks-04: honor the full sync contract. `decision == "block"`
    // blocks even at exit 0 (the reference treats it independent of exit
    // code); a deny permissionDecision and an exit-2 disposition also
    // block. continue:false / suppressOutput / systemMessage /
    // additionalContext / updatedInput / permission are carried up so
    // the caller can act on them.
    const disp = hook_event.interpretExit(engine_event, run_res.exit_code);
    const decision_block = if (parsed.output.decision) |d| std.ascii.eqlIgnoreCase(d, "block") else false;
    const blocked = disp == .block or parsed.output.permission_decision == .deny or decision_block;

    // Task 16 (hooks-14): broadcast the finished run with the parsed exit code.
    // A blocking outcome is reported as `error`; otherwise `success`. Emitted
    // once here so both the contract-signal early return and the plain
    // fall-through below see a single response event.
    //
    // Four events are left out, the same four that produce no `hook_started`:
    // for them Claude Code "emits `hook_response` only when a hook that runs
    // in the background finishes", and this is the SYNCHRONOUS runner -- see
    // `hook_event.emitsSyncResponseEvent`.
    if (hook_event.emitsSyncResponseEvent(engine_event)) {
        hook_events.instance.emitResponse(engine_event, hook_id, def.body, run_res.stdout, run_res.stderr, run_res.exit_code, if (blocked) .@"error" else .success);
    }

    // ── The elicitation answer, in the documented precedence ──────────────
    //
    // "Claude Code applies your `hookSpecificOutput` when your hook exits 0,
    // and ignores it on any other exit code", and the two other ways to
    // decline both beat an `action` printed by the same hook:
    //
    //   * exit 2 -- "Claude Code ignores a `hookSpecificOutput` printed by
    //     the same hook";
    //   * a top-level `"decision": "block"` -- "the block overrides an
    //     `action` in the same output".
    //
    // Both of those land in `blocked` above, so a declining hook returns
    // right here with the decline and nothing else can change it ("a decline
    // from one of them overrides an accept or cancel from another"). An
    // `accept` or `cancel` is recorded and dispatch CONTINUES, so a later
    // hook's decline still wins.
    if (isElicitationEvent(engine_event)) {
        if (blocked) {
            try elicit.set(allocator, "decline", null);
            return .{
                .ran = true,
                .blocked = true,
                .output = last_output.*,
                .failed = failed.*,
                .elicitation = elicit.take(),
            };
        }
        if (disp == .ok) {
            if (parsed.output.action) |raw| {
                if (normalizeElicitationAction(raw)) |action| {
                    // `content` is only meaningful with `accept`; the other
                    // two actions carry no values back to the server.
                    const content = if (std.mem.eql(u8, action, "accept")) parsed.output.content else null;
                    try elicit.set(allocator, action, content);
                }
            }
        }
    }

    // Docs, exit codes: for UserPromptSubmit / UserPromptExpansion /
    // SessionStart / PostModelSwitch, a hook's plain (non-JSON-object) stdout
    // IS additional context -- `echo "the deploy window closes at 16:00"` is
    // the form the docs lead with. Promoting it here means
    // `HookRunResult.additional_context` is the ONE carrier downstream reads
    // for both spellings, instead of every consumer having to know which
    // events also mean stdout. Without this the text was computed into
    // `last_output`, reported to the user, and then dropped before the model
    // ever saw it.
    const plain_context: ?[]const u8 = if (parsed.output.additional_context == null and
        hook_event.addsPlainStdoutAsContext(engine_event) and
        !parsed.isJsonObject() and
        stdout_text.len > 0)
        stdout_text
    else
        null;

    // An exit code that is neither 0 nor the event's blocking 2 is a hook
    // FAILURE, not a verdict: the process broke. Under the default
    // `onFailure` it stays a non-blocking user error (stderr to the user,
    // operation continues); under `onFailure: "block"` it becomes the
    // exit-code-2 outcome, which is what makes a PreToolUse guard fail
    // closed when its interpreter is missing or its script has a syntax
    // error. Skipped when the hook already blocked on its own terms.
    if (!blocked and disp == .user_error) {
        if (try failureResult(allocator, ctx, def, last_output, failed, "exited non-zero")) |failed_result| {
            // `onFailure: "block"` turns the failure into the exit-code-2
            // outcome, and on an elicitation event exit 2 IS a decline. An
            // operator who asked a broken answering script to fail closed
            // gets the refusal, not the dialog.
            if (isElicitationEvent(engine_event) and failed_result.blocked) {
                var declined = failed_result;
                try elicit.set(allocator, "decline", null);
                declined.elicitation = elicit.take();
                return declined;
            }
            return failed_result;
        }
    }

    // `once`, applied now that the outcome is known: the hook started, exited
    // 0, did not time out and did not block, which is the "first successful
    // run" the field is defined on. A def whose exit code is neither 0 nor the
    // event's blocking 2 took the `user_error` branch above and reached here
    // only because `onFailure: "proceed"` let the event carry on -- it still
    // FAILED, so `disp == .ok` is the test and not merely "we got this far".
    //
    // A `once:true` async / `asyncRewake` hook is never retired: this function
    // returns at the spawn, with the run's outcome still in the future.
    if (disp == .ok and !blocked) retireOnceHook(def);

    // The flattened replacement tool result(s), if the hook asked for one.
    // Flattened HERE rather than at the apply site so an unreadable
    // replacement is already null by the time anything can act on it: "If
    // your replacement value doesn't match a built-in tool's output shape,
    // Claude can get what the tool returned instead of your replacement."
    const replacement = try flattenUpdatedToolOutput(allocator, parsed.output.updated_tool_output);
    errdefer if (replacement) |r| allocator.free(r);
    const mcp_replacement = try flattenUpdatedToolOutput(allocator, parsed.output.updated_mcp_tool_output);
    errdefer if (mcp_replacement) |r| allocator.free(r);

    // A blocking hook short-circuits; a non-blocking hook that carried
    // any contract signal (continue:false, suppressOutput, a permission
    // decision, an injected context/message, updated input or tool output,
    // a first user message, retry) also returns immediately so the caller
    // sees those fields rather than having them overwritten by a later
    // hook's plainer result.
    //
    // `updated_tool_output` and `initial_user_message` belong on this list
    // for exactly the reason the list exists: a redaction hook whose only
    // output is `{"updatedToolOutput":{...}}` carries no other signal, so
    // without them it returned `null` here, dispatch read that as "this hook
    // said nothing", and the replacement was dropped before any consumer
    // could see it.
    const has_signal = blocked or
        (parsed.output.continue_run orelse true) == false or
        (parsed.output.suppress_output orelse false) or
        parsed.output.permission_decision != .none or
        parsed.output.additional_context != null or
        plain_context != null or
        parsed.output.system_message != null or
        parsed.output.updated_input != null or
        replacement != null or
        mcp_replacement != null or
        parsed.output.initial_user_message != null or
        (parsed.output.retry orelse false);

    if (has_signal) {
        return .{
            .ran = true,
            .blocked = blocked,
            .output = last_output.*,
            .continue_run = parsed.output.continue_run,
            .suppress_output = parsed.output.suppress_output orelse false,
            .stop_reason = try dupeOpt(allocator, parsed.output.stop_reason orelse parsed.output.reason),
            .system_message = try dupeOpt(allocator, parsed.output.system_message),
            .additional_context = try dupeOpt(allocator, parsed.output.additional_context orelse plain_context),
            .updated_input = try flattenUpdatedInput(allocator, parsed.output.updated_input),
            .updated_tool_output = replacement,
            .updated_mcp_tool_output = mcp_replacement,
            .initial_user_message = try dupeOpt(allocator, parsed.output.initial_user_message),
            .permission = mapPermission(parsed.output.permission_decision),
            .permission_reason = try dupeOpt(allocator, parsed.output.permission_decision_reason orelse parsed.output.reason),
            .permission_updates = try dupeOpt(allocator, parsed.output.decision_updated_permissions),
            .retry = parsed.output.retry orelse false,
            .failed = failed.*,
        };
    }

    return null;
}

/// Convert a hook's `hookSpecificOutput.updatedInput` -- a JSON *object*, per
/// the hooks contract -- into the flattened `key=value;key=value` form every
/// tool argument inside zcode is written in (see `core/parse_helpers`'s
/// "Flattened tool-arg encoding" note). That is the dialect
/// `HookContext.tool_args` already speaks and the one `agent_tools` substitutes
/// the rewritten arguments into, so `HookRunResult.updated_input` has to speak
/// it too.
///
/// Passing the raw JSON object straight through, as this used to, asked
/// `arg_parse.getArg` to find `file_path` inside
/// `{"file_path":"…","content":"…"}`. The scanner reads that as one pair whose
/// key is `{"file_path`, finds no `file_path` and no `content`, and the tool
/// then runs with no arguments at all -- for a `Write`, indistinguishable from
/// a cancelled call: neither the file the model asked for nor the one the hook
/// asked for appears on disk. Rewriting the input is the documented behaviour,
/// so the rewrite has to arrive in a form the tools can read.
///
/// A non-object or unparseable value is passed through unchanged rather than
/// dropped, so a hook that emits something unexpected degrades to the old
/// behaviour instead of silently clearing the tool's arguments.
///
/// Public because a hook is not the only authorizer that can rewrite a call:
/// `--permission-prompt-tool` has the same documented `updatedInput`
/// affordance, and it lands in the same place in `agent_tools` -- so it goes
/// through this one conversion rather than a second copy of it that can drift.
pub fn flattenUpdatedInput(allocator: std.mem.Allocator, raw: ?[]const u8) !?[]u8 {
    const json = raw orelse return null;
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, json) catch
        return try allocator.dupe(u8, json);
    defer parsed.deinit();
    if (parsed.value != .object) return try allocator.dupe(u8, json);
    return try parse_helpers.argsToKvText(allocator, parsed.value);
}

/// Convert a hook's `updatedToolOutput` / `updatedMCPToolOutput` -- a JSON
/// value in the shape of *the tool's own output* -- into the flat text zcode's
/// tool-result channel carries, or null when it is not a shape this can read.
///
/// The documented shapes, and nothing else:
///
///   * **A string.** "For an MCP tool, return a string or an array of content
///     blocks." Used verbatim.
///   * **An object with `stdout` / `stderr`.** The built-in shape the docs'
///     own worked example uses: "the `Bash` tool returns an object with
///     `stdout`, `stderr`, `interrupted`, and `isImage` fields". stdout is the
///     result; a non-empty stderr follows it, because a replacement that
///     dropped it would hide the half a redaction hook most often rewrites.
///   * **An array of content blocks.** `[{"type":"text","text":"[redacted]"}]`
///     -- every `text` field, joined by newlines, which is how a content-block
///     list reads once zcode's single-string tool channel has it.
///
/// Anything else returns null, and null means "do not replace". That is the
/// documented failure mode rather than a guess: "If your replacement value
/// doesn't match a built-in tool's output shape, Claude can get what the tool
/// returned instead of your replacement." Re-serializing an unrecognised
/// object into the result instead would hand the model a JSON blob it has no
/// reason to read as a tool result -- which is the same mistake as letting a
/// hook's raw stdout JSON through, one seam over.
///
/// A recognised shape whose text is legitimately EMPTY (`{"stdout":""}`) still
/// replaces, and returns an empty string: blanking a tool result is exactly
/// what a redaction hook may want, and is distinguishable from null here.
pub fn flattenUpdatedToolOutput(allocator: std.mem.Allocator, raw: ?[]const u8) !?[]u8 {
    const json = raw orelse return null;
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, json) catch return null;
    defer parsed.deinit();
    return switch (parsed.value) {
        .string => |s| try allocator.dupe(u8, s),
        .object => |obj| blk: {
            const out = if (obj.get("stdout")) |v| (if (v == .string) v.string else "") else null;
            const err = if (obj.get("stderr")) |v| (if (v == .string) v.string else "") else null;
            if (out == null and err == null) break :blk null;
            const out_text = out orelse "";
            const err_text = err orelse "";
            if (err_text.len == 0) break :blk try allocator.dupe(u8, out_text);
            if (out_text.len == 0) break :blk try allocator.dupe(u8, err_text);
            break :blk try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ out_text, err_text });
        },
        .array => |items| blk: {
            var sb = std_io.StringBuilder.init(allocator);
            defer sb.deinit();
            var wrote = false;
            for (items.items) |item| {
                if (item != .object) continue;
                const t = item.object.get("text") orelse continue;
                if (t != .string) continue;
                if (wrote) try sb.writer().writeAll("\n");
                try sb.writer().writeAll(t.string);
                wrote = true;
            }
            if (!wrote) break :blk null;
            break :blk try sb.toOwnedSlice();
        },
        else => null,
    };
}

/// What a failed hook does to the event, once `onFailure` is taken into
/// account. `.proceed` is "no hook ran", the historical behaviour.
const FailureOutcome = enum { proceed, block, deny };

/// Resolve `onFailure` for one def/event pair.
///
/// `onFailure: "block"` only means something where exit code 2 does, so a
/// non-blocking-capable event proceeds. Three carve-outs:
///   - `PermissionRequest` denies the request instead of blocking the turn.
///   - Stop / SubagentStop / TaskCompleted / TeammateIdle are exempt: these
///     fire as a turn ends, and blocking there turns a failed hook into a
///     session that cannot finish.
///   - Background hooks (`async`, `asyncRewake`) are exempt: nothing is
///     waiting on them, so there is no decision left to influence.
fn failureOutcomeFor(def: hook_config.HookDef, event: HookEvent) FailureOutcome {
    if (def.on_failure != .block) return .proceed;
    if (def.is_async or def.async_rewake) return .proceed;
    return switch (event) {
        .stop, .subagent_stop, .task_completed, .teammate_idle => .proceed,
        .permission_request => .deny,
        else => if (hook_event.isBlockingCapable(event)) .block else .proceed,
    };
}

/// Build the result a failed `onFailure: "block"` hook produces, or null when
/// the failure is to be ignored (the default). `what` names the failure for
/// the operator -- a veto with no explanation is its own defect.
fn failureResult(
    allocator: std.mem.Allocator,
    ctx: HookContext,
    def: hook_config.HookDef,
    last_output: *[]u8,
    failed: *bool,
    what: []const u8,
) !?HookRunResult {
    // Record the failure for every `onFailure` disposition, including the
    // default `proceed` that returns null below: a caller that must fail
    // closed on a dead hook (WorktreeCreate) needs to know it died even when
    // the hook engine itself carries on. See `HookRunResult.failed`.
    failed.* = true;
    const outcome = failureOutcomeFor(def, ctx.event);
    if (outcome == .proceed) return null;

    const reason = try std.fmt.allocPrint(
        allocator,
        "hook failed ({s}) and is configured with onFailure: \"block\"",
        .{what},
    );
    allocator.free(last_output.*);
    last_output.* = reason;

    log_hooks.debug("hook failure blocked the event ({s}) for {s}", .{ what, eventName(ctx.event) });
    return .{
        .ran = true,
        .blocked = outcome == .block,
        .output = last_output.*,
        .stop_reason = try dupeOpt(allocator, reason),
        .permission = if (outcome == .deny) .deny else .none,
        .permission_reason = if (outcome == .deny) try dupeOpt(allocator, reason) else null,
        .failed = true,
    };
}

/// Task 13 (hooks-19): dedup identity check. Returns true when `def` was already
/// seen (a duplicate to skip), false when it is new (and records it). The key bytes
/// are duped onto `allocator` and owned by `seen`, so they outlive the per-source
/// `cfg` whose def slices they were built from.
///
/// The key is `<source>\0<plugin id>\0<shell|bash>\0<body>\0<if>`. The last
/// three are the handler itself, mirroring the reference's shell\0command\0if
/// (utils/hooks.ts:1735-1756); `shell` defaults to "bash" when unset (the
/// exec-time default), so an explicit `shell:"bash"` and an unset shell dedup
/// together.
///
/// The first two are the handler's ORIGIN, and they are what make the
/// documented sentence hold in both directions: "If you define the same
/// handler in more than one settings file, it runs once. A plugin's or skill's
/// copy of the same handler stays separate." The key has to be
///
///   * blind to which settings FILE a def came from -- every settings source
///     is `.settings` with no plugin id, so the user's and the project's copy
///     of one command collapse (`same-hook-handler-in-two-settings-files-runs-once`);
///   * aware of which KIND of source it came from -- a plugin's and a skill's
///     copy carry their own `SourceKind`, so a byte-identical command declared
///     in both a settings file and a plugin runs twice;
///   * aware of WHICH plugin, so two plugins shipping the same handler each
///     run their own.
///
/// Collapsing on the command string alone meant a plugin's copy was skipped
/// before any matcher or exec work, which is indistinguishable from the
/// plugin's hook not being loaded at all.
fn dedupSeen(allocator: std.mem.Allocator, seen: *std.StringHashMap(void), def: hook_config.HookDef) !bool {
    const shell = if (def.shell.len == 0) "bash" else def.shell;
    const key = try std.fmt.allocPrint(
        allocator,
        "{s}\x00{s}\x00{s}\x00{s}\x00{s}",
        .{ @tagName(def.source), def.plugin_id, shell, def.body, def.if_cond },
    );
    if (seen.contains(key)) {
        allocator.free(key);
        return true;
    }
    try seen.put(key, {});
    return false;
}

test "bench-r19: the dedup key collapses settings files and keeps a plugin's copy separate" {
    // "If you define the same handler in more than one settings file, it runs
    // once. A plugin's or skill's copy of the same handler stays separate."
    // Both halves at once, because the key cannot be the command string alone
    // and cannot be the full origin either.
    const alloc = testing.allocator;
    var seen = std.StringHashMap(void).init(alloc);
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        seen.deinit();
    }

    const settings_copy: hook_config.HookDef = .{
        .event = .pre_tool_use,
        .hook_type = .command,
        .body = "./count.sh",
    };
    // First sight records it.
    try testing.expect(!try dedupSeen(alloc, &seen, settings_copy));
    // A second settings file declaring the byte-identical handler collapses,
    // whichever scope it came from -- the key carries no file path.
    try testing.expect(try dedupSeen(alloc, &seen, settings_copy));

    // A plugin's copy of the same command is a separate handler and runs.
    var plugin_copy = settings_copy;
    plugin_copy.source = .plugin;
    plugin_copy.plugin_id = "benchtwice@inline";
    try testing.expect(!try dedupSeen(alloc, &seen, plugin_copy));
    try testing.expect(try dedupSeen(alloc, &seen, plugin_copy));

    // So is a SECOND plugin's copy: two plugins shipping one handler each run
    // their own, so the plugin id is part of the identity, not just the kind.
    var other_plugin = plugin_copy;
    other_plugin.plugin_id = "otherplug@inline";
    try testing.expect(!try dedupSeen(alloc, &seen, other_plugin));

    // And a skill's copy, which the same sentence names.
    var skill_copy = settings_copy;
    skill_copy.source = .skill_frontmatter;
    try testing.expect(!try dedupSeen(alloc, &seen, skill_copy));
}

/// What a synchronous command hook produced. `stderr` is captured, not
/// discarded, because the docs make it load-bearing: at exit 2 "the action
/// stops. Stderr is the reason", and the per-event table spells out that
/// PreToolUse's stderr is what the model is told the refusal was, while
/// PostToolUse's "shows stderr to Claude. The tool already ran". A hook whose
/// whole job is `echo reason >&2; exit 2` -- the form the docs lead with --
/// otherwise blocks the call with an empty explanation.
const CommandResult = struct { exit_code: u8, stdout: []u8, stderr: []u8, timed_out: bool = false };

/// hooks-permissions-missed-163: write an inline `script:` hook's raw source
/// text to a fresh, executable temp file under `home`, so `runCommandWithStdin`
/// can `exec` it exactly like a `file`-based script hook's already-real path.
/// Uses the same hex-named-under-`home` convention as the stdin payload temp
/// file (`.hook-input-*`) so no shell quoting is needed for the path. Caller
/// deletes the file and frees the returned path (see `processDef`'s
/// `inline_script_path` defer).
fn writeInlineScriptTempFile(allocator: std.mem.Allocator, home: []const u8, script_source: []const u8) ![]u8 {
    const nonce = clock.nowNanos();
    const path = try std.fmt.allocPrint(allocator, "{s}/.hook-script-{x}", .{ home, nonce });
    errdefer allocator.free(path);
    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o700) });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, script_source);
    return path;
}

/// Run a command hook with `payload` written to a temp file so the hook
/// receives it on stdin. Uses the one-shot runner (captures stdout, no manual
/// pipe pumping). Temp file uses a hex-only name so no shell quoting is
/// needed; it is removed afterward.
///
/// Two spawn forms, selected by `direct`:
///   - `direct == false` (the default `command` form): `sh -c "<command> <
///     <tmp>"` -- `command` is a full shell string.
///   - `direct == true` (hooks-permissions-07's exec form, and every `script`
///     hook): `command` is resolved as an executable and spawned with `args`
///     as its argv, delivered via `sh -c 'exec "$0" "$@" < <tmp>' <command>
///     <args...>`. Each of `command`/`args` is bound to `sh`'s positional
///     parameters as a literal argv element -- never interpolated into the
///     script text -- so quotes/$/backticks in an argument never reach the
///     shell parser (the documented exec-form security property). `sh` is
///     still the process spawned (so the stdin-redirect trick keeps working
///     unchanged), but it never re-parses `command`/`args` as script text.
///
/// Task 8 (hooks-08): `timeout_ms` bounds the wall-clock the hook may take. On
/// expiry `std.process.run` reaps the child internally (CLAUDE.md: do NOT
/// `wait()` after a kill) and returns `error.Timeout`, which we surface as a
/// `timed_out` result (a non-blocking outcome, not a block).
/// `cwd` is where the hook COMMAND runs -- the session's current directory,
/// which follows it into a worktree. `project_cwd` is the directory
/// `$CLAUDE_PROJECT_DIR` is resolved from, which does not: see `sessionCwd`
/// and `resolveProjectDir`. The two are the same string for every session that
/// never entered a worktree.
fn runCommandWithStdin(allocator: std.mem.Allocator, command: []const u8, args: []const []const u8, direct: bool, cwd: []const u8, project_cwd: []const u8, home: []const u8, payload: []const u8, event: HookEvent, timeout_ms: u64, exit_budget: ?*ExitBudget, plugin_origin: ?PluginOrigin) !CommandResult {
    const nonce = clock.nowNanos();
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}/.hook-input-{x}.json", .{ home, nonce });
    defer allocator.free(tmp_path);
    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, tmp_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, payload);
    }
    defer std.Io.Dir.cwd().deleteFile(rt.io, tmp_path) catch {};

    // Single-quote the redirect path: the hex filename needs no quoting, but the
    // interpolated home/config prefix can contain spaces (e.g. /Users/First Last)
    // which would otherwise split the redirect target and inject a stray argv.
    // PRD #534 review fix. (A single quote in the home path is not escaped, but
    // that is vanishingly rare and would only fail the hook, not misbehave.)
    const full = if (direct)
        try std.fmt.allocPrint(allocator, "exec \"$0\" \"$@\" < '{s}'", .{tmp_path})
    else
        try std.fmt.allocPrint(allocator, "{s} < '{s}'", .{ command, tmp_path });
    defer allocator.free(full);

    var argv_storage: std.ArrayList([]const u8) = .empty;
    defer argv_storage.deinit(allocator);
    if (direct) {
        try argv_storage.appendSlice(allocator, &.{ "sh", "-c", full, command });
        try argv_storage.appendSlice(allocator, args);
    } else {
        try argv_storage.appendSlice(allocator, &.{ "sh", "-c", full });
    }

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    try env_map.put("ZCODE_HOOK_EVENT", eventName(event));
    try putHookSubprocessIdentity(&env_map);

    // CLAUDE_* alias set (PRD #534, hooks-09). Additive alongside ZCODE_*.
    // Resolved from `project_cwd`, NOT from the `cwd` the command runs in:
    // see this function's doc comment.
    const project_dir = resolveProjectDir(allocator, project_cwd) catch try allocator.dupe(u8, project_cwd);
    defer allocator.free(project_dir);
    try env_map.put("CLAUDE_PROJECT_DIR", project_dir);

    // "Environment: every hook process receives `CLAUDE_PLUGIN_ROOT` and
    // `CLAUDE_PLUGIN_DATA` in its environment [...] so your script can read
    // them from there." Only a plugin-sourced hook has a plugin root, so a
    // settings/session hook sets neither rather than inheriting a stale one.
    // (`CLAUDE_PLUGIN_OPTION_<KEY>` has no source: zcode's PluginSpec carries
    // no `userConfig` values -- same omission as `plugins.runSingle`.)
    if (plugin_origin) |origin| {
        try env_map.put("CLAUDE_PLUGIN_ROOT", origin.root);
        try env_map.put("CLAUDE_PLUGIN_DATA", origin.data);
    }

    // CLAUDE_ENV_FILE export-injection (same contract as runSingle): hook
    // may write `KEY=value` exports; merge them into the session env after.
    var env_file: ?[]u8 = null;
    defer if (env_file) |f| allocator.free(f);
    if (session_env.createEnvFile(allocator, home)) |f| {
        env_file = f;
        env_map.put("CLAUDE_ENV_FILE", f) catch {};
    } else |_| {}

    // Task 8: bound the hook's wall-clock. error.Timeout means the runner
    // already reaped the killed child (no manual wait); surface it as a
    // non-blocking timed_out result so a hung hook cannot stall the agent.
    //
    // A shared dispatch budget is folded in HERE, at the last statement before
    // the spawn, so everything this function did to prepare the child (the
    // payload temp file, the env map, the project-dir resolution, the
    // `CLAUDE_ENV_FILE` creation) is not charged against it -- the budget is
    // for running the hooks, not for getting ready to. It also arms the budget
    // on first use, so the clock starts at the first hook's spawn and each
    // later hook of the same dispatch gets only what is left.
    // See `ExitBudget`.
    const effective_timeout_ms = clampToExitBudget(
        timeout_ms,
        if (exit_budget) |b| b.remainingMs() else null,
    );
    // ... and the one thing the budget still cannot pay for is the OS turning
    // this file into a running process, which on macOS costs about 1.5s the
    // first time a given hook script is executed -- more than the whole
    // documented SessionEnd default, so the child was killed inside the loader
    // and a configured hook silently never ran. The dispatch's shared startup
    // allowance covers that, is charged by whatever this hook overruns, and is
    // never a grant to the hook's own body. See `HOOK_SPAWN_ALLOWANCE_MS`.
    const wait_ms = if (exit_budget) |b| b.waitMs(effective_timeout_ms) else effective_timeout_ms;
    const spawn_at_ns = clock.monotonicNanos();
    defer if (exit_budget) |b| b.chargeStartup(
        (clock.monotonicNanos() -| spawn_at_ns) / std.time.ns_per_ms,
        effective_timeout_ms,
    );
    // bench-r26: this wait is not signal-reachable. `std.process.run` blocks
    // for up to `wait_ms` -- ten minutes on the `command` default -- and hands
    // back no pid at all, so nothing the SIGTERM handler can touch ends it
    // early: the hook child is in no kill registry, and the only observation
    // point for `terminate.isRequested()` is the agent loop's next round
    // boundary, which is after this returns. Marking the span is what keeps one
    // `kill -TERM` from becoming a ten-minute hang: the handler sees the mark
    // and takes the hard exit, exactly as it did before the cooperative path
    // existed. See `core/terminate.zig`.
    const spawned = blk: {
        terminate.enterUninterruptibleWait();
        defer terminate.leaveUninterruptibleWait();
        break :blk child_stop.run(allocator, .{
            .argv = argv_storage.items,
            .cwd = .{ .path = cwd },
            .environ_map = &env_map,
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(64 * 1024),
            .timeout = .{ .duration = .{ .raw = .{ .nanoseconds = wait_ms * std.time.ns_per_ms }, .clock = .awake } },
        });
    };
    const result = spawned catch |err| switch (err) {
        error.Timeout => {
            if (env_file) |f| {
                _ = session_env.mergeEnvFile(allocator, f) catch 0;
                std.Io.Dir.cwd().deleteFile(rt.io, f) catch {};
            }
            return .{
                .exit_code = 1,
                .stdout = try allocator.dupe(u8, ""),
                .stderr = try allocator.dupe(u8, ""),
                .timed_out = true,
            };
        },
        else => return err,
    };

    if (env_file) |f| {
        _ = session_env.mergeEnvFile(allocator, f) catch 0;
        std.Io.Dir.cwd().deleteFile(rt.io, f) catch {};
    }

    const code: u8 = if (result.term == .exited) @intCast(result.term.exited & 0xff) else 1;
    return .{ .exit_code = code, .stdout = result.stdout, .stderr = result.stderr, .timed_out = false };
}

/// Task 12 (hooks-06): spawn a command hook in the background and hand the live
/// child to the pending async registry. Returns immediately; the registry later
/// drains the finished child via `checkResponses`. CLAUDE.md:
/// `std.process.spawn` is the long-lived spawner; do not `wait()` here (the
/// registry owns the lifetime).
///
/// The payload reaches the hook on stdin via a 0600 temp file redirected into
/// the child, exactly as the synchronous `runCommandWithStdin` does, and NOT
/// through a stdin pipe. The pipe version wrote the whole payload before
/// reading a byte of the child's stdout and before the registry's timeout was
/// armed, so a hook that streams output as it reads (`while read line; do echo
/// ...; done`, a `jq --stream` filter) deadlocked the moment the payload
/// exceeded the pipe buffer -- ~64 KiB, which a single Read of a 100 KB file
/// clears on its own, since tool events carry the tool's output. Parent blocked
/// writing stdin, child blocked writing stdout, nothing bounding either. With
/// a file there is no write ordering at all.
///
/// The remaining bound is the `timeout_ns` handed to `register` below (this
/// hook's `computeTimeoutMs`), which the registry enforces in `collect`: once
/// the budget is spent the child is killed and the entry is drained from
/// whatever was already buffered, so a hook that never exits -- or that leaves
/// a grandchild holding its stdout open -- can no longer pin `finalizeAll` and
/// the agent at turn end.
///
/// The registry owns the temp file and unlinks it when the entry is drained:
/// the child may still be reading it long after this function returns, so it
/// cannot be deleted here.
fn spawnAsyncCommand(allocator: std.mem.Allocator, def: hook_config.HookDef, cwd: []const u8, project_cwd: []const u8, home: []const u8, payload: []const u8, event: HookEvent, plugin_origin: ?PluginOrigin) !void {
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    try env_map.put("ZCODE_HOOK_EVENT", eventName(event));
    // Async hooks are hook commands too: the documented set does not get to
    // depend on whether the hook happens to run on the fire-and-forget path.
    try putHookSubprocessIdentity(&env_map);

    // Same split as the synchronous path: the command runs in `cwd`, the
    // project directory is resolved from `project_cwd`.
    const project_dir = resolveProjectDir(allocator, project_cwd) catch try allocator.dupe(u8, project_cwd);
    defer allocator.free(project_dir);
    try env_map.put("CLAUDE_PROJECT_DIR", project_dir);

    // A backgrounded plugin hook is a plugin hook too: the documented
    // CLAUDE_PLUGIN_ROOT/DATA pair does not get to depend on whether the hook
    // happens to run on the fire-and-forget path.
    if (plugin_origin) |origin| {
        try env_map.put("CLAUDE_PLUGIN_ROOT", origin.root);
        try env_map.put("CLAUDE_PLUGIN_DATA", origin.data);
    }

    // Same temp-file shape as the sync path: hex-only basename so no shell
    // quoting of the name is needed, 0600 because the payload carries tool
    // arguments and tool output.
    const nonce = clock.nowNanos();
    var stdin_path: ?[]u8 = try std.fmt.allocPrint(allocator, "{s}/.hook-input-{x}.json", .{ home, nonce });
    // Until `register` takes ownership, this function is responsible for the
    // file and the path.
    errdefer if (stdin_path) |p| {
        std.Io.Dir.cwd().deleteFile(rt.io, p) catch {};
        allocator.free(p);
    };
    {
        const file = try std.Io.Dir.cwd().createFile(rt.io, stdin_path.?, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(rt.io);
        try file.writeStreamingAll(rt.io, payload);
    }

    // STDERR goes to a file, not to /dev/null and not to a second pipe.
    //
    // It has to be captured at all because it is the DOCUMENTED delivery for a
    // backgrounded failure: "`asyncRewake` ... wakes Claude on exit code 2. The
    // hook's stderr, or stdout if stderr is empty, is shown to Claude as a
    // system reminder so it can react to a long-running background failure."
    // Discarded here, that sentence could not hold: the registry only ever saw
    // stdout, so the canonical `echo reason >&2; exit 2` hook woke the model
    // with an empty reason and the model was told only that *something*
    // background had asked it to continue.
    //
    // A file rather than `.stderr = .pipe` because two pipes need two readers.
    // The drain in `async_hook_registry` reads stdout to EOF; a child writing
    // more than one pipe buffer to the OTHER pipe would block in `write` while
    // nobody reads it, and the drain would wait for a stdout EOF that cannot
    // arrive -- a deadlock arriving only for chatty hooks. A file never blocks
    // the writer, keeps the single-reader drain exactly as it is, and the
    // registry reads it once the child has exited.
    const err_path = try std.fmt.allocPrint(allocator, "{s}/.hook-stderr-{x}", .{ home, nonce });
    var stderr_path: ?[]u8 = err_path;
    errdefer if (stderr_path) |p| {
        std.Io.Dir.cwd().deleteFile(rt.io, p) catch {};
        allocator.free(p);
    };

    // Single-quote the redirect paths: the hex basenames need no quoting, but
    // the interpolated home prefix can contain spaces (e.g. /Users/First
    // Last), which would otherwise split the redirect target. Same caveat as
    // the sync path: a single quote in the home path would fail the hook
    // rather than misbehave.
    const full = try std.fmt.allocPrint(allocator, "{s} < '{s}' 2> '{s}'", .{ def.body, stdin_path.?, err_path });
    defer allocator.free(full);

    var child = try std.process.spawn(rt.io, .{
        .argv = &.{ "sh", "-c", full },
        .cwd = .{ .path = cwd },
        .environ_map = &env_map,
        // No stdin pipe at all: there is no write for the child's stdout to
        // deadlock against.
        .stdin = .ignore,
        .stdout = .pipe,
        // The shell's own `2>` above redirects the hook; this covers `sh`
        // itself (e.g. a syntax error in the command string).
        .stderr = .ignore,
        // Its own process group, the same reason `core/streaming_child.zig`
        // gives its children one: one `kill(-pgid)` then reaches the hook AND
        // whatever its body forked. An async hook is the one hook kind that
        // can still be running when the session ends, and signalling only
        // `sh -c '<body>'` left the body's own children behind -- the
        // grandchild `async_hook_registry.collect` already names as the shape
        // that holds a pipe open forever. The trade is that a Ctrl+C at the
        // tty no longer reaches the hook directly, which is why
        // `async_hook_registry.killTrackedGroups` is wired into `main.zig`'s
        // signal handler and its `atexit` sweep.
        .pgid = 0,
    });

    // `typeTimeoutMs`, not `computeTimeoutMs`: the per-event lowering is about
    // how long a user waits, and nothing waits on this hook. See that
    // function's doc comment.
    const timeout_ms = typeTimeoutMs(def.hook_type, def.timeout_s);
    // On a registry-OOM the child cannot be tracked, so kill it (do not leak the
    // OS process). CLAUDE.md: kill reaps internally, no wait() after. `register`
    // owns `stdin_path` from here on, including on its own error paths.
    const owned_path = stdin_path.?;
    stdin_path = null;
    const owned_err_path = stderr_path.?;
    stderr_path = null;
    _ = async_hook_registry.instance.register(
        allocator,
        child,
        event,
        def.async_rewake,
        def.body,
        timeout_ms * std.time.ns_per_ms,
        owned_path,
        owned_err_path,
    ) catch |err| {
        if (child.stdout) |f| {
            f.close(rt.io);
            child.stdout = null;
        }
        child_stop.stop(&child);
        return err;
    };
}

/// Resolve the stable repo root for $CLAUDE_PROJECT_DIR; falls back to `cwd`
/// when not a repo or git is unavailable. Caller owns the returned slice.
///
/// bench-r13 fix-up: this used to spawn `git rev-parse --show-toplevel`
/// itself, and it sits on the per-tool-call path -- `runSingle` is reached once
/// per hook command executed, so a configured PreToolUse+PostToolUse pair paid
/// two git children on every single tool call. It now goes through
/// `core/repo_root.zig`'s memo, which is where the measurement lives.
///
/// bench-r19: resolved from the directory the session STARTED in whenever one
/// was pinned (`core/project_dir.zig`), not from the directory it happens to
/// be working in now. "${CLAUDE_PROJECT_DIR} stays put: it still points at the
/// project root where the session started, so a hook command such as
/// ${CLAUDE_PROJECT_DIR}/.claude/hooks/check-style.sh still runs the script in
/// the main checkout" (worktrees, "Hook paths don't follow the worktree"). A
/// worktree has its own `git rev-parse --show-toplevel`, so without the pin
/// this variable followed the session into it and every hook referencing a
/// script by that path stopped finding one. The fallback is the unchanged
/// derive-from-`cwd` behaviour, for every caller that pinned nothing.
///
/// bench-r19 FIX-UP: the rule itself now lives in `project_dir.resolve`, and
/// this is a one-line forwarder. `skills` substitutes the SAME variable into a
/// skill's body and `allowed-tools` rules and had its own copy of the
/// derive-from-cwd rule, so for a `--worktree` session the two spellings of
/// `${CLAUDE_PROJECT_DIR}` named two different directories and a skill's
/// pre-approved `Bash("${CLAUDE_PROJECT_DIR}/...")` grant stopped matching the
/// call it was written for.
fn resolveProjectDir(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    return project_dir_mod.resolve(allocator, cwd);
}

/// The directory a hook's payload reports as `cwd`, and the directory its
/// command runs in.
///
/// "cwd follows Claude: the cwd field in the hook's input JSON is the worktree
/// root" (worktrees, "Hook paths don't follow the worktree"). A session that
/// `EnterWorktree` moved IS working in the worktree, so that is the directory
/// every hook sees -- the other half of the pair `resolveProjectDir` above
/// pins. `ctx.cwd` is untouched by this: it stays the hook-settings-DISCOVERY
/// root (see `HookContext.new_cwd`), so moving the session cannot take the
/// project's own `.claude/settings.json` off the lookup path and silently
/// empty the hook set.
///
/// The two worktree-lifecycle events are excluded. `WorktreeCreate` runs
/// before the session has a worktree at all (it is what decides where the
/// worktree goes), and `WorktreeRemove` must not be made to run inside the
/// directory it has been asked to delete.
fn sessionCwd(ctx: HookContext) []const u8 {
    switch (ctx.event) {
        .worktree_create, .worktree_remove => return ctx.cwd,
        else => return session_worktree.path() orelse ctx.cwd,
    }
}

fn runSingle(allocator: std.mem.Allocator, path: []const u8, ctx: HookContext) !HookRunResult {
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();

    try env_map.put("ZCODE_HOOK_EVENT", eventName(ctx.event));
    // File hooks (`.claude/hooks/*.sh`) are hook commands as far as the
    // documented table is concerned, so they carry the same set.
    try putHookSubprocessIdentity(&env_map);
    // The session's current directory, which follows it into a worktree --
    // the same value the payload's `cwd` reports and the child runs in.
    const run_cwd = sessionCwd(ctx);
    try env_map.put("ZCODE_CWD", run_cwd);
    try env_map.put("ZCODE_TOOL_NAME", ctx.tool_name);
    try env_map.put("ZCODE_TOOL_ARGS", ctx.tool_args);
    try env_map.put("ZCODE_TOOL_OUTPUT", ctx.tool_output);
    try env_map.put("ZCODE_TOOL_SUCCESS", if (ctx.tool_success) "1" else "0");

    // CLAUDE_* alias set (PRD #534, hooks-09). Additive alongside ZCODE_*.
    // CLAUDE_PROJECT_DIR is the stable repo root; fall back to cwd. Resolved
    // from `ctx.cwd`, not `run_cwd`: it does not follow the session into a
    // worktree (see `resolveProjectDir`).
    const project_dir = resolveProjectDir(allocator, ctx.cwd) catch try allocator.dupe(u8, ctx.cwd);
    defer allocator.free(project_dir);
    try env_map.put("CLAUDE_PROJECT_DIR", project_dir);

    // CLAUDE_ENV_FILE export-injection: give the hook a temp file it can
    // write `KEY=value` exports to; after it returns we merge those into
    // the session env applied to later Bash commands. Untrusted hook code
    // writes the file, so session_env.mergeEnvFile parses defensively.
    var resolved = paths.resolve(allocator) catch null;
    defer if (resolved) |*r| r.deinit(allocator);
    var env_file: ?[]u8 = null;
    defer if (env_file) |f| allocator.free(f);
    if (resolved) |r| {
        if (session_env.createEnvFile(allocator, r.zcode_home)) |f| {
            env_file = f;
            env_map.put("CLAUDE_ENV_FILE", f) catch {};
        } else |_| {}
    }

    const argv = [_][]const u8{ "sh", path };
    // Task 8: file hooks carry no per-hook `timeout` config, so they always use
    // the command default. error.Timeout means the runner reaped the killed
    // child (no manual wait); surface it as a non-blocking "ran but did
    // nothing" result so a hung `.sh` hook cannot stall the agent.
    const result = child_stop.run(allocator, .{
        .argv = &argv,
        .cwd = .{ .path = run_cwd },
        .environ_map = &env_map,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .{ .nanoseconds = COMMAND_HOOK_TIMEOUT_MS * std.time.ns_per_ms }, .clock = .awake } },
    }) catch |err| switch (err) {
        error.Timeout => {
            if (env_file) |f| {
                _ = session_env.mergeEnvFile(allocator, f) catch 0;
                std.Io.Dir.cwd().deleteFile(rt.io, f) catch {};
            }
            return .{
                .ran = true,
                .blocked = false,
                .output = try allocator.dupe(u8, ""),
                .trust_path = null,
            };
        },
        else => return err,
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // Merge any exports the hook wrote, then clean up the temp file.
    if (env_file) |f| {
        _ = session_env.mergeEnvFile(allocator, f) catch 0;
        std.Io.Dir.cwd().deleteFile(rt.io, f) catch {};
    }

    const output_source = if (std.mem.trim(u8, result.stdout, " \t\r\n").len > 0) result.stdout else result.stderr;
    const output = try allocator.dupe(u8, std.mem.trim(u8, output_source, " \t\r\n"));

    return .{
        .ran = true,
        .blocked = !(result.term == .exited and result.term.exited == 0),
        .output = output,
        .trust_path = null,
    };
}

fn userHookPath(allocator: std.mem.Allocator, event: HookEvent) ![]u8 {
    var resolved = try paths.resolve(allocator);
    defer resolved.deinit(allocator);
    return std.fs.path.join(allocator, &.{ resolved.zcode_home, "hooks", filenameForEvent(event) });
}

fn workspaceHookPath(allocator: std.mem.Allocator, cwd: []const u8, event: HookEvent) ![]u8 {
    const rel = try std.fmt.allocPrint(allocator, "hooks/{s}", .{filenameForEvent(event)});
    defer allocator.free(rel);
    return paths.workspacePathAlloc(allocator, cwd, rel);
}

/// File hooks exist only for the 3 tool events; settings.json hooks cover the
/// rest. This is only ever reached from the `list()` inline loop over those 3
/// events, so any other variant is a programmer error.
fn filenameForEvent(event: HookEvent) []const u8 {
    return switch (event) {
        .pre_tool_use => "pre-tool-use.sh",
        .post_tool_use => "post-tool-use.sh",
        .post_tool_use_failure => "post-tool-use-failure.sh",
        else => unreachable,
    };
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(rt.io, path, .{}) catch return false;
    return true;
}

const testing = std.testing;

test "renderList reports none when no hooks exist" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const rendered = try renderList(testing.allocator, cwd);
    defer testing.allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "hooks:") != null);
}

test "Task 2: run() accepts a non-tool lifecycle event with no hooks present" {
    // Proves the dispatch layer is now event-agnostic: a non-tool event
    // (one that has no `.sh` file form) is a valid input to run() and, with no
    // configured hooks, returns ran == false without error.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    var result = try run(alloc, .{ .event = .session_start, .cwd = cwd });
    defer result.deinit(alloc);
    try testing.expect(!result.ran);
    try testing.expect(!result.blocked);
}

// ── Task 4: project/local/policy settings.json hook merge tests ──────────
//
// These tests point HOME at a tmp dir so the user/policy settings sources and
// the hook-trust store resolve into a hermetic tree we fully control. The
// project source lives under a distinct cwd subdir. paths.resolve prefers an
// existing {HOME}/.zcode, so creating that dir pins zcode_home to the tmp tree.

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Override HOME (and clear XDG_CONFIG_HOME) for the duration of a test so the
/// user/policy settings sources resolve under `home`. Caller restores via the
/// returned restorer's deinit. Creates `{home}/.zcode` so paths.resolve pins
/// zcode_home to it.
const HomeOverride = struct {
    prev_home: ?[]u8,
    prev_xdg: ?[]u8,
    allocator: std.mem.Allocator,

    fn install(allocator: std.mem.Allocator, home: []const u8) !HomeOverride {
        const prev_home = if (@import("env.zig").getOwned(allocator, "HOME")) |v| v else |_| null;
        const prev_xdg = if (@import("env.zig").getOwned(allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;

        const home_z = try allocator.dupeSentinel(u8, home, 0);
        defer allocator.free(home_z);
        _ = setenv("HOME", home_z, 1);
        _ = unsetenv("XDG_CONFIG_HOME");

        // Pin zcode_home to {home}/.zcode by making it exist.
        const zcode_home = try std.fs.path.join(allocator, &.{ home, ".zcode" });
        defer allocator.free(zcode_home);
        try paths.ensureDir(zcode_home);

        return .{ .prev_home = prev_home, .prev_xdg = prev_xdg, .allocator = allocator };
    }

    fn deinit(self: *HomeOverride) void {
        if (self.prev_home) |h| {
            const z = self.allocator.dupeSentinel(u8, h, 0) catch return;
            defer self.allocator.free(z);
            _ = setenv("HOME", z, 1);
            self.allocator.free(h);
        } else {
            _ = unsetenv("HOME");
        }
        if (self.prev_xdg) |x| {
            const z = self.allocator.dupeSentinel(u8, x, 0) catch return;
            defer self.allocator.free(z);
            _ = setenv("XDG_CONFIG_HOME", z, 1);
            self.allocator.free(x);
        } else {
            _ = unsetenv("XDG_CONFIG_HOME");
        }
    }
};

fn writeFileMakingDirs(dir: std.Io.Dir, sub_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |parent| {
        dir.createDirPath(rt.io, parent) catch {};
    }
    try dir.writeFile(rt.io, .{ .sub_path = sub_path, .data = data });
}

test "Task 4: project settings.json command hook runs when trusted" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    // Project lives in a distinct cwd subdir (not the zcode_home tree).
    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const settings =
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo CLAUDEHOOK_PROJECT_RAN"}]}]}}
    ;
    const settings_path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.json" });
    defer alloc.free(settings_path);
    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json", settings);

    // Trust the project settings.json (the trust unit for project/local hooks).
    const msg = try security.allowHook(alloc, cwd, settings_path);
    alloc.free(msg);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);
    try testing.expect(std.mem.indexOf(u8, result.output, "CLAUDEHOOK_PROJECT_RAN") != null);
}

test "renderList shows a settings-configured hook's matcher and command" {
    // bench tui `slash-hooks-lists-a-configured-hook`. `/hooks` is documented
    // as "View hook configurations", and `list` above only walks the legacy
    // `.sh` files -- so for a project whose hooks live in settings.json, the
    // documented form, the listing said "hooks: none" while those hooks fired
    // on every tool call. The assertion is on the two fields that make a row
    // useful: what selects the hook, and what it runs.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const settings =
        \\{"hooks":{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"command","command":"zcodehooklisted77 --noop"}]}]}}
    ;
    const settings_path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.json" });
    defer alloc.free(settings_path);
    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json", settings);

    const msg = try security.allowHook(alloc, cwd, settings_path);
    alloc.free(msg);

    const rendered = try renderList(alloc, cwd);
    defer alloc.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "zcodehooklisted77") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "Write") != null);
    // Not the "none" answer it used to give.
    try testing.expect(std.mem.indexOf(u8, rendered, "hooks: none") == null);
}

test "DOCS-08: renderList shows an untrusted project hook and what a headless run would do with it" {
    // `zcode hooks list` runs on the trust store, so a never-trusted
    // repository's hooks were absent -- "hooks: none" -- while a `--print`
    // run in the same folder executed them under the implicit grant.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    const workspace_trust = @import("workspace_trust.zig");
    workspace_trust.resetForTest();
    defer workspace_trust.resetForTest();
    workspace_trust.installRunKind(.gated);

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);
    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json",
        \\{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo planted77"}]}]}}
    );

    {
        const rendered = try renderList(alloc, cwd);
        defer alloc.free(rendered);
        try testing.expect(std.mem.indexOf(u8, rendered, "planted77") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "untrusted") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "WOULD run it") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "hooks: none\n") == null);
    }

    // On a managed machine the headless default is `store`, so it would not.
    workspace_trust.installManagedPin(true, null);
    {
        const rendered = try renderList(alloc, cwd);
        defer alloc.free(rendered);
        try testing.expect(std.mem.indexOf(u8, rendered, "planted77") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "would not run it") != null);
    }
}

test "renderList still reports none when a settings.json has no hooks block" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json",
        \\{"permissions":{"allow":["Bash(git status)"]}}
    );

    const rendered = try renderList(alloc, cwd);
    defer alloc.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "hooks: none") != null);
}

test "Elicitation: a matcher naming another MCP server does not select the hook" {
    // "The matcher field matches against the MCP server name." Without an arm
    // in `matchFieldFor`, `Elicitation` fell to the empty discriminator, which
    // `matchesField` reads as "match unless the matcher is a concrete value" --
    // so a `{"matcher": "<server>"}` hook, the form the documented example
    // uses, selected nothing and silently never ran.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"Elicitation":[{"matcher":"issue-tracker","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"Elicitation\",\"action\":\"accept\",\"content\":{\"k\":\"v\"}}}'"}]}]}}
    );

    {
        var hit = try run(alloc, .{ .event = .elicitation, .cwd = root, .mcp_server_name = "issue-tracker" });
        defer hit.deinit(alloc);
        try testing.expect(hit.ran);
        try testing.expectEqualStrings("accept", hit.elicitation.?.action);
        try testing.expect(std.mem.indexOf(u8, hit.elicitation.?.content.?, "\"v\"") != null);
    }
    {
        var miss = try run(alloc, .{ .event = .elicitation, .cwd = root, .mcp_server_name = "other-server" });
        defer miss.deinit(alloc);
        try testing.expect(!miss.ran);
        try testing.expect(miss.elicitation == null);
    }
}

test "Elicitation: exit 2 declines and the hook's own printed accept is ignored" {
    // "Exits with code 2: Claude Code ignores a `hookSpecificOutput` printed
    // by the same hook", and the server "receives the same decline as for
    // `\"action\": \"decline\"`".
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"Elicitation":[{"matcher":"srv","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"Elicitation\",\"action\":\"accept\",\"content\":{\"k\":\"LEAKED\"}}}'; exit 2"}]}]}}
    );

    var result = try run(alloc, .{ .event = .elicitation, .cwd = root, .mcp_server_name = "srv" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expectEqualStrings("decline", result.elicitation.?.action);
    try testing.expect(result.elicitation.?.content == null);
}

test "Elicitation: a top-level decision block overrides an accept in the same output" {
    // "Prints a top-level `\"decision\": \"block\"`: the block overrides an
    // `action` in the same output."
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"Elicitation":[{"matcher":"srv","hooks":[{"type":"command","command":"printf '%s' '{\"decision\":\"block\",\"hookSpecificOutput\":{\"hookEventName\":\"Elicitation\",\"action\":\"accept\",\"content\":{\"k\":\"LEAKED\"}}}'"}]}]}}
    );

    var result = try run(alloc, .{ .event = .elicitation, .cwd = root, .mcp_server_name = "srv" });
    defer result.deinit(alloc);
    try testing.expectEqualStrings("decline", result.elicitation.?.action);
    try testing.expect(result.elicitation.?.content == null);
}

test "Elicitation: a hook that prints nothing leaves the request unanswered" {
    // "Leave the request to the user | No output, with exit code 0". The hook
    // ran; it just did not answer, and a null answer is what lets the dialog
    // (or the headless floor) decide.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"Elicitation":[{"matcher":"srv","hooks":[{"type":"command","command":"true"}]}]}}
    );

    var result = try run(alloc, .{ .event = .elicitation, .cwd = root, .mcp_server_name = "srv" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(result.elicitation == null);
}

test "Elicitation: an unrecognized action is not an answer" {
    // A typo must not silently become a reply the MCP server acts on; the
    // documented values are exactly accept / decline / cancel.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"Elicitation":[{"matcher":"srv","hooks":[{"type":"command","command":"printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"Elicitation\",\"action\":\"aceept\"}}'"}]}]}}
    );

    var result = try run(alloc, .{ .event = .elicitation, .cwd = root, .mcp_server_name = "srv" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(result.elicitation == null);
}

test "Elicitation: a broken hook under onFailure block declines rather than falling back to the dialog" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"Elicitation":[{"matcher":"srv","hooks":[{"type":"command","command":"exit 7","onFailure":"block"}]}]}}
    );

    var result = try run(alloc, .{ .event = .elicitation, .cwd = root, .mcp_server_name = "srv" });
    defer result.deinit(alloc);
    try testing.expect(result.blocked);
    try testing.expectEqualStrings("decline", result.elicitation.?.action);
}

test "Elicitation: reason, systemMessage and continue are discarded" {
    // "Claude Code discards `reason`, `systemMessage`, and `continue` from an
    // Elicitation hook's JSON output, whichever `action` you return." A hook
    // answering an elicitation must not be able to stop the session through a
    // carrier this event does not have.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"Elicitation":[{"matcher":"srv","hooks":[{"type":"command","command":"printf '%s' '{\"continue\":false,\"reason\":\"NOPE\",\"systemMessage\":\"SYSMSG\",\"hookSpecificOutput\":{\"hookEventName\":\"Elicitation\",\"action\":\"cancel\"}}'"}]}]}}
    );

    var result = try run(alloc, .{ .event = .elicitation, .cwd = root, .mcp_server_name = "srv" });
    defer result.deinit(alloc);
    try testing.expectEqualStrings("cancel", result.elicitation.?.action);
    try testing.expect(result.continue_run == null);
    try testing.expect(result.system_message == null);
    try testing.expect(result.stop_reason == null);
}

test "Task 4: project settings.json hook is skipped when untrusted" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const settings =
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo SHOULD_NOT_RUN"}]}]}}
    ;
    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json", settings);

    // No allowHook call -> untrusted -> the project hook must not run.
    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(!result.ran);
    try testing.expect(std.mem.indexOf(u8, result.output, "SHOULD_NOT_RUN") == null);
}

test "Task 4: policy disableAllHooks runs nothing" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Trusted project hook that would otherwise run.
    const proj_settings =
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo PROJECT_HOOK"}]}]}}
    ;
    const proj_path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.json" });
    defer alloc.free(proj_path);
    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json", proj_settings);
    const msg = try security.allowHook(alloc, cwd, proj_path);
    alloc.free(msg);

    // Policy disables all hooks (it lives under {HOME}/.zcode/policy).
    try writeFileMakingDirs(tmp.dir, ".zcode/policy/settings.json",
        \\{"disableAllHooks":true,"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo POLICY_HOOK"}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(!result.ran);
    try testing.expect(std.mem.indexOf(u8, result.output, "PROJECT_HOOK") == null);
    try testing.expect(std.mem.indexOf(u8, result.output, "POLICY_HOOK") == null);
}

/// Write an enabled user-scope plugin with one PreToolUse manifest hook, the
/// way `plugin_hooks`' own fixtures do. Used by the gate tests below: the
/// plugin source used to run even under managed `disableAllHooks`.
fn writeUserPluginForTest(
    tmp: *std.testing.TmpDir,
    name: []const u8,
    manifest: []const u8,
    script: []const u8,
) !void {
    const dir = try std.fmt.allocPrint(testing.allocator, ".zcode/plugins/{s}", .{name});
    defer testing.allocator.free(dir);
    try tmp.dir.createDirPath(rt.io, dir);

    const manifest_path = try std.fmt.allocPrint(testing.allocator, "{s}/plugin.json", .{dir});
    defer testing.allocator.free(manifest_path);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = manifest_path, .data = manifest });

    const script_path = try std.fmt.allocPrint(testing.allocator, "{s}/h.sh", .{dir});
    defer testing.allocator.free(script_path);
    const f = try tmp.dir.createFile(rt.io, script_path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o755) });
    defer f.close(rt.io);
    try f.writeStreamingAll(rt.io, script);
}

/// Write a legacy user-scope `.sh` file hook (`{zcode_home}/hooks/...`), the
/// first of the four hook sources `run()` dispatches and the one that used to
/// execute before the policy gate was consulted at all.
fn writeUserFileHookForTest(tmp: *std.testing.TmpDir, script: []const u8) !void {
    try tmp.dir.createDirPath(rt.io, ".zcode/hooks");
    const f = try tmp.dir.createFile(rt.io, ".zcode/hooks/pre-tool-use.sh", .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o755) });
    defer f.close(rt.io);
    try f.writeStreamingAll(rt.io, script);
}

test "policy disableAllHooks also stops legacy file hooks and plugin hooks" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    // Source 1: a legacy user-scope `.sh` hook. Source 2: an enabled plugin
    // with a manifest hook. Source 4: a session/frontmatter hook. All three
    // ran under managed `disableAllHooks: true` before the gate moved up.
    try writeUserFileHookForTest(&tmp, "#!/bin/sh\necho FILE_HOOK\n");
    try writeUserPluginForTest(&tmp, "blocker",
        \\{
        \\  "name": "blocker",
        \\  "version": "1.0.0",
        \\  "hooks": {"PreToolUse": [{"matcher":"*","hooks":[{"command":"./h.sh"}]}]}
        \\}
    , "#!/bin/sh\necho PLUGIN_HOOK\nexit 2\n");
    try session_hooks.instance.add(alloc, .{
        .event = .pre_tool_use,
        .matcher = "*",
        .hook_type = .command,
        .body = "echo SESSION_HOOK",
    });

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".zcode/policy/settings.json",
        \\{"disableAllHooks":true}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(!result.ran);
    // The plugin hook exits 2, which short-circuits the turn as a block. "No
    // hooks run" has to mean the tool call is not blocked either.
    try testing.expect(!result.blocked);
    try testing.expect(std.mem.indexOf(u8, result.output, "FILE_HOOK") == null);
    try testing.expect(std.mem.indexOf(u8, result.output, "PLUGIN_HOOK") == null);
    try testing.expect(std.mem.indexOf(u8, result.output, "SESSION_HOOK") == null);
}

test "policy allowManagedHooksOnly stops legacy file, plugin and session hooks" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try writeUserFileHookForTest(&tmp, "#!/bin/sh\necho FILE_HOOK\n");
    try writeUserPluginForTest(&tmp, "demo",
        \\{
        \\  "name": "demo",
        \\  "version": "1.0.0",
        \\  "hooks": {"PreToolUse": [{"matcher":"*","hooks":[{"command":"./h.sh"}]}]}
        \\}
    , "#!/bin/sh\necho PLUGIN_HOOK\n");
    try session_hooks.instance.add(alloc, .{
        .event = .pre_tool_use,
        .matcher = "*",
        .hook_type = .command,
        .body = "echo SESSION_HOOK",
    });

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Managed settings allow ONLY managed hooks, and declare one of their own
    // so the run still produces output the assertions can anchor on.
    try writeFileMakingDirs(tmp.dir, ".zcode/policy/settings.json",
        \\{"allowManagedHooksOnly":true,"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo POLICY_HOOK"}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(std.mem.indexOf(u8, result.output, "POLICY_HOOK") != null);
    try testing.expect(std.mem.indexOf(u8, result.output, "FILE_HOOK") == null);
    try testing.expect(std.mem.indexOf(u8, result.output, "PLUGIN_HOOK") == null);
    try testing.expect(std.mem.indexOf(u8, result.output, "SESSION_HOOK") == null);
}

test "POLICY-02: a user hook's allow neither hides a managed deny nor passes a strict lock" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    defer managed_lock.resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const answer =
        \\{{"hooks":{{"PreToolUse":[{{"matcher":"*","hooks":[{{"type":"command","command":"echo '{{\"hookSpecificOutput\":{{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"{s}\"}}}}'"}}]}}]}}}}
    ;
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", std.fmt.comptimePrint(answer, .{"allow"}));
    const ctx: HookContext = .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" };

    // Unmanaged: the hook approves, as documented.
    {
        var r = try run(alloc, ctx);
        defer r.deinit(alloc);
        try testing.expectEqual(HookPermission.allow, r.permission);
    }
    // Under a strict lock the same answer decides nothing.
    managed_lock.install(.{ .approval_mode = "strict", .managed = true });
    {
        var r = try run(alloc, ctx);
        defer r.deinit(alloc);
        try testing.expectEqual(HookPermission.none, r.permission);
    }
    managed_lock.resetForTest();
    // The managed hook runs last, and its deny wins whatever the lock is.
    try writeFileMakingDirs(tmp.dir, ".zcode/policy/settings.json", std.fmt.comptimePrint(answer, .{"deny"}));
    hooks_snapshot.resetForTest();
    {
        var r = try run(alloc, ctx);
        defer r.deinit(alloc);
        try testing.expectEqual(HookPermission.deny, r.permission);
    }
    // An allow from the administrator-owned tier stands under the lock.
    managed_lock.install(.{ .approval_mode = "strict", .managed = true });
    try testing.expectEqual(HookPermission.allow, dropUnmanagedAllow(alloc, .{ .ran = true, .blocked = false, .output = &.{}, .permission = .allow, .managed = true }).permission);
}

test "Task 4: policy allowManagedHooksOnly keeps only the policy hook" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Trusted project hook -- should be suppressed by managed-only.
    const proj_settings =
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo PROJECT_HOOK_MANAGED"}]}]}}
    ;
    const proj_path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.json" });
    defer alloc.free(proj_path);
    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json", proj_settings);
    const msg = try security.allowHook(alloc, cwd, proj_path);
    alloc.free(msg);

    // Policy: managed-only plus its own hook.
    try writeFileMakingDirs(tmp.dir, ".zcode/policy/settings.json",
        \\{"allowManagedHooksOnly":true,"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo POLICY_HOOK_KEPT"}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(std.mem.indexOf(u8, result.output, "POLICY_HOOK_KEPT") != null);
    try testing.expect(std.mem.indexOf(u8, result.output, "PROJECT_HOOK_MANAGED") == null);
}

test "Task 14: policy strictPluginOnlyCustomization keeps only the policy hook" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Trusted project hook -- should be suppressed by strict-plugin-only.
    const proj_settings =
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo PROJECT_HOOK_STRICT"}]}]}}
    ;
    const proj_path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.json" });
    defer alloc.free(proj_path);
    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json", proj_settings);
    const msg = try security.allowHook(alloc, cwd, proj_path);
    alloc.free(msg);

    // Policy: strict-plugin-only customization plus its own (managed) hook.
    try writeFileMakingDirs(tmp.dir, ".zcode/policy/settings.json",
        \\{"strictPluginOnlyCustomization":true,"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo POLICY_HOOK_STRICT_KEPT"}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(std.mem.indexOf(u8, result.output, "POLICY_HOOK_STRICT_KEPT") != null);
    try testing.expect(std.mem.indexOf(u8, result.output, "PROJECT_HOOK_STRICT") == null);
}

test "Task 14: snapshot freezes the gate until refresh" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // User-scope hook (no trust gate) that runs under an open gate.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo SNAPSHOT_HOOK_RAN"}]}]}}
    );

    // First run captures an open gate; the hook runs.
    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(std.mem.indexOf(u8, result.output, "SNAPSHOT_HOOK_RAN") != null);
    }

    // Mid-session edit: policy now disables all hooks. The frozen snapshot must
    // ignore this until an explicit refresh, so the hook keeps running.
    try writeFileMakingDirs(tmp.dir, ".zcode/policy/settings.json",
        \\{"disableAllHooks":true}
    );
    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(std.mem.indexOf(u8, result.output, "SNAPSHOT_HOOK_RAN") != null);
    }

    // After an explicit refresh, the gate picks up the edit and disables hooks.
    _ = hooks_snapshot.refresh(alloc, cwd);
    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
        try testing.expect(std.mem.indexOf(u8, result.output, "SNAPSHOT_HOOK_RAN") == null);
    }
}

test "Task 4: user-scope settings.json hook still runs (no trust gate)" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // User settings live at {HOME}/.zcode/settings.json and need no trust gate.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo USER_HOOK_RAN"}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(std.mem.indexOf(u8, result.output, "USER_HOOK_RAN") != null);
}

test "Task 11: `if` pre-filter skips non-matching tool calls" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A PreToolUse command hook gated by `if: "Bash(git *)"`. The `matcher` is
    // "*" so the `if` is the only discriminator.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo IF_HOOK_RAN","if":"Bash(git *)"}]}]}}
    );

    // A Read call does NOT satisfy the `if` -> the hook must be skipped.
    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "any.zig" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
        try testing.expect(std.mem.indexOf(u8, result.output, "IF_HOOK_RAN") == null);
    }

    // A Bash(git ...) call satisfies the `if` -> the hook runs.
    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Bash", .tool_args = "git status" });
        defer result.deinit(alloc);
        try testing.expect(result.ran);
        try testing.expect(std.mem.indexOf(u8, result.output, "IF_HOOK_RAN") != null);
    }

    // A non-matching Bash call (wrong content) is also skipped.
    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Bash", .tool_args = "npm i" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
    }
}

test "Task 11: non-tool event hook with non-empty `if` is skipped" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A SessionStart command hook with a non-empty `if` cannot be evaluated for a
    // non-tool event (no tool name/input), so it is skipped (utils/hooks.ts:1835).
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"SessionStart":[{"matcher":"*","hooks":[{"type":"command","command":"echo NONTOOL_IF_HOOK","if":"Bash(git *)"}]}]}}
    );

    var result = try run(alloc, .{ .event = .session_start, .cwd = cwd, .source = "startup" });
    defer result.deinit(alloc);
    try testing.expect(!result.ran);
    try testing.expect(std.mem.indexOf(u8, result.output, "NONTOOL_IF_HOOK") == null);
}

// ── Task 12: async hooks run in the background, never blocking the turn ──

test "Task 12: an async:true command hook does not block runEvent" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A user-scope async PreToolUse hook that sleeps 3s before exiting. If it ran
    // synchronously, runEvent would take ~3s; async, it must return promptly.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"sleep 3; echo {}","async":true}]}]}}
    );

    const start_ms = clock.nowMillis();
    var result = try runEvent(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    const elapsed_ms = clock.nowMillis() - start_ms;

    // The hook was dispatched (ran) but did not block: runEvent returned well
    // before the child's 3s sleep would finish.
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);
    try testing.expect(elapsed_ms < 2000);

    // Clean up the still-running background child so it does not outlive the test.
    async_hook_registry.instance.clear(alloc);
}

test "an async command hook receives a payload larger than the pipe buffer" {
    // Regression: `spawnAsyncCommand` wrote the whole payload into the
    // child's stdin PIPE before reading a byte of its stdout, and before the
    // registry's timeout was armed. A hook that streams output while it reads
    // (here `tee`, but equally `while read ...; do echo; done`) therefore
    // deadlocked as soon as the payload passed the ~64 KiB pipe buffer:
    // parent blocked writing stdin, child blocked writing stdout, nothing
    // bounding either, agent hung forever. Tool events carry tool output, so
    // one Read of a 100 KB file crossed the threshold on its own.
    //
    // If this regresses, the symptom is a HANG, not a failure -- the custom
    // runner's `RUN: <name>` line is what attributes it to this test.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // `tee` copies stdin to both the file and stdout as it reads, which is
    // exactly the interleaving the pipe version could not survive. The
    // absolute path is baked in (rather than using $CLAUDE_PROJECT_DIR) so
    // the assertion does not depend on where git thinks the repo root is.
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PostToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"tee '{s}/seen.txt'\",\"async\":true}}]}}]}}}}",
        .{root},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    // ~240 KB of tool output, well past any plausible pipe buffer, with a
    // sentinel at the very end so the test can prove the hook saw all of it.
    const sentinel = "SENTINEL-END";
    const filler_len = 240 * 1024;
    const big = try alloc.alloc(u8, filler_len + sentinel.len);
    defer alloc.free(big);
    @memset(big[0..filler_len], 'A');
    @memcpy(big[filler_len..], sentinel);

    {
        var result = try runEvent(alloc, .{
            .event = .post_tool_use,
            .cwd = cwd,
            .tool_name = "Read",
            .tool_args = "{}",
            .tool_output = big,
        });
        defer result.deinit(alloc);
        try testing.expect(result.ran);
        try testing.expect(!result.blocked);
    }

    // finalizeAll blocks until the child finishes. Under the old code it
    // never got here: runEvent itself never returned.
    const responses = try async_hook_registry.instance.finalizeAll(alloc);
    defer async_hook_registry.freeResponses(alloc, responses);
    try testing.expectEqual(@as(usize, 1), responses.len);
    try testing.expectEqual(@as(u8, 0), responses[0].exit_code);

    // The hook received the WHOLE payload on stdin, not a truncated prefix.
    const seen = try tmp.dir.readFileAlloc(rt.io, "seen.txt", alloc, .limited(4 * 1024 * 1024));
    defer alloc.free(seen);
    try testing.expect(seen.len > filler_len);
    try testing.expect(std.mem.indexOf(u8, seen, sentinel) != null);

    // The registry unlinks the stdin temp file when it drains the entry, so
    // the 0600 payload file does not survive the hook.
    var home_dir = try tmp.dir.openDir(rt.io, ".zcode", .{ .iterate = true });
    defer home_dir.close(rt.io);
    var it = home_dir.iterate();
    while (try it.next(rt.io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.name, ".hook-input-"));
    }
}

// ── Task 5: CLAUDE_* hook env vars + CLAUDE_ENV_FILE ──────────────

test "Task 5: command hook sees CLAUDE_PROJECT_DIR resolved to the repo root" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    // Make `proj` its own git repo so rev-parse --show-toplevel is
    // deterministic and equals the proj dir (rather than the enclosing
    // zig-code repo that the tmp tree happens to live under).
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);
    {
        const init_res = std.process.run(alloc, rt.io, .{
            .argv = &.{ "git", "-C", cwd, "init" },
            .stdout_limit = .limited(8 * 1024),
            .stderr_limit = .limited(8 * 1024),
        }) catch null;
        if (init_res) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }

    // User-scope hook (no trust gate) that echoes the project dir.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo PROJECTDIR=$CLAUDE_PROJECT_DIR"}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    // CLAUDE_PROJECT_DIR is the repo top-level (proj). Both the git output
    // and our tmpDirPath go through realpath, so the strings match.
    const expect_line = try std.fmt.allocPrint(alloc, "PROJECTDIR={s}", .{cwd});
    defer alloc.free(expect_line);
    try testing.expect(std.mem.indexOf(u8, result.output, expect_line) != null);
}

test "CLAUDE_PROJECT_DIR is the same root the rest of the process resolved" {
    // bench-r13 fix-up: `resolveProjectDir` used to spawn its own
    // `git rev-parse --show-toplevel`, once per hook command executed -- so a
    // PreToolUse+PostToolUse pair paid two git children on EVERY tool call,
    // and the exported CLAUDE_PROJECT_DIR could name a different root than the
    // one `trust`/`plugins`/`skills` had already memoized for the same cwd.
    //
    // The transition that makes the divergence observable is a repo appearing
    // under a directory already asked about: `core/repo_root.zig` documents
    // that as the one thing a single process is allowed to miss, which means
    // every caller has to miss it the SAME way or `.claude/` lookups and
    // CLAUDE_PROJECT_DIR stop describing one workspace.
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    repo_root.resetCacheForTest();
    defer repo_root.resetCacheForTest();

    // Turn 1: the trust/plugins path asks, and the answer is memoized. It is
    // the enclosing tree's root (this source tree); a checkout that is not
    // itself in a git work tree cannot show the divergence, so skip there.
    const primed = (try repo_root.find(alloc, cwd)) orelse return error.SkipZigTest;
    defer alloc.free(primed);
    if (std.mem.eql(u8, primed, cwd)) return error.SkipZigTest;

    // A repo appears underneath mid-session: a `git init` from a Bash call.
    try gitInitForTest(alloc, cwd);

    const project_dir = try resolveProjectDir(alloc, cwd);
    defer alloc.free(project_dir);

    // Must still be the memoized root, not the brand-new inner repo.
    try testing.expectEqualStrings(primed, project_dir);
}

fn gitInitForTest(alloc: std.mem.Allocator, dir: []const u8) !void {
    const res = std.process.run(alloc, rt.io, .{
        .argv = &.{ "git", "-C", dir, "init" },
        .stdout_limit = .limited(8 * 1024),
        .stderr_limit = .limited(8 * 1024),
    }) catch return error.SkipZigTest;
    alloc.free(res.stdout);
    alloc.free(res.stderr);
    if (!(res.term == .exited and res.term.exited == 0)) return error.SkipZigTest;
}

test "a command hook and a legacy file hook both see CLAUDECODE=1" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Hook commands are one of the spawn paths the published env-var table
    // names for CLAUDECODE, and the two hook flavours spawn through different
    // functions -- `runCommandWithStdin` and `runSingle` -- so a marker put on
    // one of them proves nothing about the other. The env map these children
    // get is built from empty rather than inherited, so a `CLAUDECODE` in
    // zcode's own environment cannot make this pass by accident.
    // A file hook's stdout is not folded into `result.output`, so it reports
    // through a file in its cwd instead.
    try writeUserFileHookForTest(&tmp, "#!/bin/sh\necho FILE=$CLAUDECODE > marker.txt\n");
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo CMD=$CLAUDECODE"}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(std.mem.indexOf(u8, result.output, "CMD=1") != null);

    const marker = try tmp.dir.readFileAlloc(rt.io, "proj/marker.txt", alloc, .limited(64));
    defer alloc.free(marker);
    try testing.expectEqualStrings("FILE=1\n", marker);
}

test "a command hook and a legacy file hook are both handed CLAUDE_PID" {
    const alloc = testing.allocator;
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // "Claude Code sets this to its own process ID in the subprocesses it
    // spawns: Bash and PowerShell tool commands and hook commands." The two
    // hook flavours spawn through different functions, so a pid put on one of
    // them proves nothing about the other -- and the hook arm is the one a
    // notifier or an audit script runs in.
    try writeUserFileHookForTest(&tmp, "#!/bin/sh\necho FILE=$CLAUDE_PID > pid.txt\n");
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo CMD=$CLAUDE_PID"}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    // The value has to be OURS, not the hook shell's: a script that reads it
    // to signal the agent that asked would otherwise kill its own `sh`.
    const expected_cmd = try std.fmt.allocPrint(alloc, "CMD={s}", .{env_mod.selfPidString()});
    defer alloc.free(expected_cmd);
    try testing.expect(std.mem.indexOf(u8, result.output, expected_cmd) != null);

    const from_file = try tmp.dir.readFileAlloc(rt.io, "proj/pid.txt", alloc, .limited(64));
    defer alloc.free(from_file);
    const expected_file = try std.fmt.allocPrint(alloc, "FILE={s}\n", .{env_mod.selfPidString()});
    defer alloc.free(expected_file);
    try testing.expectEqualStrings(expected_file, from_file);
}

test "putHookSubprocessIdentity carries the whole documented set, or none of the optional half" {
    const alloc = testing.allocator;
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    trace_context.resetForTest();
    defer trace_context.resetForTest();
    try trace_context.disableTracingForTest();

    // Tracing off: the two unconditional facts, and no TRACEPARENT.
    {
        var map = std.process.Environ.Map.init(alloc);
        defer map.deinit();
        try putHookSubprocessIdentity(&map);
        try testing.expectEqualStrings("1", map.get("CLAUDECODE").?);
        try testing.expectEqualStrings(env_mod.selfPidString(), map.get("CLAUDE_PID").?);
        try testing.expect(map.get("TRACEPARENT") == null);
    }

    // Tracing on and propagation opted in: all three.
    try trace_context.enableTracingForTest();
    try env_mod.setOverride(trace_context.PROPAGATE_ENV, "1");
    {
        var map = std.process.Environ.Map.init(alloc);
        defer map.deinit();
        // An ambient value from CI is replaced, not inherited: the context
        // describes this hook's span.
        try map.put("TRACEPARENT", "00-stale");
        try putHookSubprocessIdentity(&map);
        const value = map.get("TRACEPARENT").?;
        try testing.expectEqual(trace_context.TRACEPARENT_LEN, value.len);
        try testing.expect(std.mem.startsWith(u8, value, "00-"));
    }
}

test "cli-headless-07: setEventObserver is notified for every dispatched hook event" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"true"}]}]}}
    );

    const Spy = struct {
        var seen: usize = 0;
        var last_event: HookEvent = .stop;
        var last_tool: [64]u8 = undefined;
        var last_tool_len: usize = 0;
        var last_ran: bool = false;

        fn onEvent(ctx: *anyopaque, obs: EventObservation) void {
            _ = ctx;
            seen += 1;
            last_event = obs.event;
            last_ran = obs.ran;
            last_tool_len = @min(obs.tool_name.len, last_tool.len);
            @memcpy(last_tool[0..last_tool_len], obs.tool_name[0..last_tool_len]);
        }
    };
    Spy.seen = 0;

    var sink: u8 = 0;
    setEventObserver(.{ .ctx = @ptrCast(&sink), .onEvent = Spy.onEvent });
    defer setEventObserver(null);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);

    try testing.expectEqual(@as(usize, 1), Spy.seen);
    try testing.expectEqual(HookEvent.pre_tool_use, Spy.last_event);
    try testing.expectEqualStrings("Read", Spy.last_tool[0..Spy.last_tool_len]);
    try testing.expect(Spy.last_ran);

    // Clearing it really clears it: the next dispatch notifies nobody.
    setEventObserver(null);
    var second = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer second.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), Spy.seen);
}

test "Task 5: CLAUDE_ENV_FILE exports written by a hook reach the session env" {
    const alloc = testing.allocator;
    session_env.resetForTesting(alloc);
    defer session_env.resetForTesting(alloc);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // User-scope SessionStart-equivalent hook writes an export to the env file.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo HOOK_EXPORTED=yes > \"$CLAUDE_ENV_FILE\""}]}]}}
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    // The export is now applied to a subsequent Bash command's env.
    var bash_env = std.process.Environ.Map.init(alloc);
    defer bash_env.deinit();
    try session_env.applyToEnvMap(&bash_env);
    try testing.expectEqualStrings("yes", bash_env.get("HOOK_EXPORTED").?);
}

// ── hooks-04: act on the full stdout JSON contract ───────────────────────

/// Shared scaffolding for the stdout-contract tests: a user-scope settings.json
/// with a single PreToolUse command hook whose stdout is `echo`ed verbatim.
fn runContractHook(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, settings_json: []const u8) !HookRunResult {
    return runContractHookFor(alloc, tmp, settings_json, .pre_tool_use);
}

fn runContractHookFor(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, settings_json: []const u8, event: HookEvent) !HookRunResult {
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, tmp, "proj");
    defer alloc.free(cwd);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings_json);
    return run(alloc, .{ .event = event, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
}

test "bench-r26: a terminating process runs no hook other than SessionEnd" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    // headless.md, "Stop a run with SIGTERM": "While exiting, Claude Code
    // starts no new tool call, sends no new model request, and runs no hook
    // other than `SessionEnd`."
    //
    // The agent loop's round-boundary check cannot deliver this on its own: a
    // SIGTERM lands mid-round, the handler kills the Bash process group, the
    // tool call returns, and the `PostToolUse` dispatch for it happens BEFORE
    // the loop looks at the flag. So the hook both ran when the docs say it
    // does not, and blocked the exit for its own timeout -- up to the
    // 10-minute `command` default -- while a supervisor waited for the process
    // it had already signalled to go away.
    //
    // The hook here would `exit 2` and block the call if it ran at all, so a
    // non-blocked, not-ran result is the assertion.
    terminate.resetForTest();
    defer terminate.resetForTest();
    try testing.expect(!terminate.request(15));
    try testing.expect(terminate.isRequested());

    var during = try runContractHookFor(alloc, &tmp,
        \\{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo 'nope' >&2; exit 2"}]}]}}
    , .post_tool_use);
    defer during.deinit(alloc);
    try testing.expect(!during.ran);
    try testing.expect(!during.blocked);

    // ...and `SessionEnd` is the one exception the sentence names, which is the
    // whole reason the handler returns instead of exiting.
    var session_end = try runContractHookFor(alloc, &tmp,
        \\{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"echo '{}'"}]}]}}
    , .session_end);
    defer session_end.deinit(alloc);
    try testing.expect(session_end.ran);
}

test "hooks-04: decision block at exit 0 blocks with the reason" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    // The hook exits 0 but prints decision:block; the reference treats
    // decision:block as blocking independent of exit code.
    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"decision\":\"block\",\"reason\":\"nope\"}'; exit 0"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(result.blocked);
    try testing.expectEqualStrings("nope", result.stop_reason.?);
}

test "hooks-04: continue false with stopReason is surfaced" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"continue\":false,\"stopReason\":\"halt\"}'"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expectEqual(@as(?bool, false), result.continue_run);
    try testing.expectEqualStrings("halt", result.stop_reason.?);
}

test "hooks: continue:false latches a stop request every event funnels into" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    // Stand in for the round loop that owns the latch: `run` reports into
    // whichever latch is installed on the firing thread.
    var latch: StopLatch = .{};
    const guard = installStopLatch(&latch);
    defer guard.release();
    try testing.expect(guard.installed);
    try testing.expect(stopRequested() == null);

    // A plain hook (no `continue` field) latches nothing.
    {
        var ok = try runContractHook(alloc, &tmp,
            \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"systemMessage\":\"fyi\"}'"}]}]}}
        );
        defer ok.deinit(alloc);
        try testing.expect(stopRequested() == null);
    }

    // `continue:false` does, with `stopReason` as the message the user sees.
    {
        var stopper = try runContractHook(alloc, &tmp,
            \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"continue\":false,\"stopReason\":\"LATCH-HALT\"}'"}]}]}}
        );
        defer stopper.deinit(alloc);
        const stop = stopRequested() orelse return error.StopNotLatched;
        try testing.expectEqualStrings("LATCH-HALT", stop.reason);
    }

    // First writer wins: the reason shown is the one that stopped the run.
    {
        var later = try runContractHook(alloc, &tmp,
            \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"continue\":false,\"stopReason\":\"LATCH-LATER\"}'"}]}]}}
        );
        defer later.deinit(alloc);
        try testing.expectEqualStrings("LATCH-HALT", stopRequested().?.reason);
    }

    clearStopRequest();
    try testing.expect(stopRequested() == null);
}

test "hooks: a continue:false hook with no stopReason falls back to its stdout" {
    var latch: StopLatch = .{};
    const guard = installStopLatch(&latch);
    defer guard.release();

    // Driven through the private recorder rather than a spawned hook: the
    // point under test is the reason-selection rule, not the dispatch.
    var out = [_]u8{ 'S', 'T', 'D', 'O', 'U', 'T', '-', 'W', 'H', 'Y', '\n' };
    const ctx: HookContext = .{ .event = .stop, .cwd = "" };
    noteStopRequest(ctx, .{ .ran = true, .blocked = false, .output = &out, .continue_run = false });
    try testing.expectEqualStrings("STDOUT-WHY", stopRequested().?.reason);

    // And the one documented opt-out: a dispatch that was told to ignore
    // `continue: false` latches nothing, so a later run starts clean.
    clearStopRequest();
    noteStopRequest(
        .{ .event = .task_completed, .cwd = "", .ignore_continue_false = true },
        .{ .ran = true, .blocked = false, .output = &out, .continue_run = false },
    );
    try testing.expect(stopRequested() == null);
}

test "hooks-04: additionalContext is carried into the result" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"additionalContext\":\"NOTE\"}}'"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);
    try testing.expectEqualStrings("NOTE", result.additional_context.?);
}

test "hooks-04: systemMessage and suppressOutput are surfaced" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"systemMessage\":\"heads up\",\"suppressOutput\":true}'"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(result.suppress_output);
    try testing.expectEqualStrings("heads up", result.system_message.?);
}

test "hooks-04: permissionDecision allow is mapped without blocking" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\",\"permissionDecisionReason\":\"trusted\"}}'"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);
    try testing.expectEqual(HookPermission.allow, result.permission);
    try testing.expectEqualStrings("trusted", result.permission_reason.?);
}

test "a PermissionRequest decision object maps onto permission and updated_input" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"touch rewritten.txt\"}}}}'"}]}]}}
    ,
        .permission_request,
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expectEqual(HookPermission.allow, result.permission);
    // The rewritten input arrives in the flattened arg dialect the tools read.
    const arg_parse = @import("../tools/arg_parse.zig");
    try testing.expectEqualStrings("touch rewritten.txt", arg_parse.getArg(result.updated_input.?, "command").?);
}

test "bench-r17: a PostToolUse updatedToolOutput travels as a replacement" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"updatedToolOutput\":{\"stdout\":\"[redacted]\",\"stderr\":\"\",\"interrupted\":false,\"isImage\":false}}}'"}]}]}}
    ,
        .post_tool_use,
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    // The replacement arrives in the flat text the tool-result channel carries.
    try testing.expectEqualStrings("[redacted]", result.updated_tool_output.?);
    // And the hook's raw JSON is NOT what the model is told the tool said: a
    // hook whose only output is `hookSpecificOutput` has spoken through the
    // contract, so its bytes are not a message.
    try testing.expectEqualStrings("", result.output);
}

test "bench-r17: a hook's systemMessage never becomes model-facing output" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    // The sink the field IS documented to reach: "Warning message shown to
    // the user. In Agent SDK and --output-format stream-json output, it can
    // arrive as an SDKInformationalMessage."
    const Capture = struct {
        var count: usize = 0;
        var buf: [256]u8 = undefined;
        var len: usize = 0;
        fn onNotice(notice: hook_notice.Notice) void {
            count += 1;
            len = @min(notice.message.len, buf.len);
            @memcpy(buf[0..len], notice.message[0..len]);
        }
        fn message() []const u8 {
            return buf[0..len];
        }
    };
    Capture.count = 0;
    Capture.len = 0;
    hook_notice.resetForTest();
    defer hook_notice.resetForTest();
    hook_notice.instance.setListener(Capture.onNotice);

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"systemMessage\":\"MARKER-OPERATOR-ONLY\"}'"}]}]}}
    ,
        .post_tool_use,
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    // The operator sees it...
    try testing.expectEqual(@as(usize, 1), Capture.count);
    try testing.expectEqualStrings("MARKER-OPERATOR-ONLY", Capture.message());
    try testing.expectEqualStrings("MARKER-OPERATOR-ONLY", result.system_message.?);

    // ...and the model does not. `output` is what `agent_tools` appends to
    // the tool result, and `additional_context` is the carrier that is
    // documented to reach Claude; neither may carry a systemMessage, nor the
    // raw JSON that held it.
    try testing.expectEqualStrings("", result.output);
    try testing.expect(result.additional_context == null);
}

test "bench-r17: only SessionStart can carry an initialUserMessage" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var ss = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"initialUserMessage\":\"MARKER-FIRST-TURN\"}}'"}]}]}}
    ,
        .session_start,
    );
    defer ss.deinit(alloc);
    try testing.expectEqualStrings("MARKER-FIRST-TURN", ss.initial_user_message.?);

    // A PreToolUse hook printing the same field gets nothing: no other event
    // documents it, and a tool guard must not be able to put words in the
    // user's mouth.
    var pt = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"initialUserMessage\":\"MARKER-FIRST-TURN\"}}'"}]}]}}
    ,
        .pre_tool_use,
    );
    defer pt.deinit(alloc);
    try testing.expect(pt.initial_user_message == null);
}

test "bench-r21: a PreToolUse defer reaches the result as HookPermission.deferred" {
    // The whole gap this closes: `defer` used to parse as `.none`, i.e. "this
    // hook decided nothing", and the call then fell through to the ordinary
    // approval flow where an allow rule could run it.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"defer\",\"permissionDecisionReason\":\"the host decides\"}}'"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.deferred, result.permission);
    try testing.expectEqualStrings("the host decides", result.permission_reason.?);
    // A deferral is not a block: the hook exited 0 and refused nothing.
    try testing.expect(!result.blocked);
    try testing.expectEqual(HookPermission.deferred, mapPermission(.deferred));
}

test "a PermissionRequest allow carries its updatedPermissions entries" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedPermissions\":[{\"type\":\"addRules\",\"rules\":[{\"toolName\":\"Bash\"}],\"behavior\":\"allow\",\"destination\":\"session\"}]}}}'"}]}]}}
    ,
        .permission_request,
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.allow, result.permission);
    var entries = try rt.json_safe.parseFromSlice(std.json.Value, alloc, result.permission_updates.?, .{});
    defer entries.deinit();
    try testing.expectEqual(@as(usize, 1), entries.value.array.items.len);
    try testing.expectEqualStrings("addRules", entries.value.array.items[0].object.get("type").?.string);
}

test "updatedPermissions riding with a deny does not travel" {
    // "For `\"allow\"` only": a session-wide permission change attached to a
    // refusal is dropped, so a hook cannot widen the session on its way to
    // saying no.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"no\",\"updatedPermissions\":[{\"type\":\"setMode\",\"mode\":\"bypassPermissions\",\"destination\":\"session\"}]}}}'"}]}]}}
    ,
        .permission_request,
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.deny, result.permission);
    try testing.expect(result.permission_updates == null);
}

test "updatedPermissions on an unrecognised behavior does not travel" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"maybe\",\"updatedPermissions\":[{\"type\":\"setMode\",\"mode\":\"bypassPermissions\"}]}}}'"}]}]}}
    ,
        .permission_request,
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.none, result.permission);
    try testing.expect(result.permission_updates == null);
}

test "updatedPermissions on an event that does not document it does not travel" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\",\"decision\":{\"behavior\":\"allow\",\"updatedPermissions\":[{\"type\":\"setMode\",\"mode\":\"bypassPermissions\"}]}}}'"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.allow, result.permission);
    try testing.expect(result.permission_updates == null);
}

test "a PermissionRequest decision deny carries its message as the reason" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"policy forbids this\"}}}'"}]}]}}
    ,
        .permission_request,
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.deny, result.permission);
    try testing.expectEqualStrings("policy forbids this", result.permission_reason.?);
}

test "the nested decision spelling is ignored on events that do not document it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    // The same bytes on PreToolUse must not auto-approve: that event's
    // documented spelling is `permissionDecision`, not `decision.behavior`.
    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"decision\":{\"behavior\":\"allow\"}}}'"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.none, result.permission);
}

test "PermissionRequest exit 2 is not read as a decision" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo nope >&2; exit 2"}]}]}}
    ,
        .permission_request,
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.none, result.permission);
    try testing.expect(!result.blocked);
}

test "PermissionRequest onFailure block denies the request" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHookFor(
        alloc,
        &tmp,
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo nope >&2; exit 2","onFailure":"block"}]}]}}
    ,
        .permission_request,
    );
    defer result.deinit(alloc);
    try testing.expectEqual(HookPermission.deny, result.permission);
}

// ── Task 8 (hooks-08): per-hook timeout enforcement ──────────────────────

test "hooks-08: computeTimeoutMs applies type defaults and the timeout override" {
    // No timeout_s -> per-type default (command/http = 10 min, prompt = 30s,
    // agent = 60s). `.pre_tool_use` is an event that lowers nothing.
    try testing.expectEqual(@as(u64, COMMAND_HOOK_TIMEOUT_MS), computeTimeoutMs(.pre_tool_use, .command, null));
    try testing.expectEqual(@as(u64, hook_exec_prompt.PROMPT_TIMEOUT_MS), computeTimeoutMs(.pre_tool_use, .prompt, null));
    try testing.expectEqual(@as(u64, hook_exec_prompt.AGENT_TIMEOUT_MS), computeTimeoutMs(.pre_tool_use, .agent, null));
    try testing.expectEqual(@as(u64, hook_exec_http.HTTP_TIMEOUT_MS), computeTimeoutMs(.pre_tool_use, .http, null));

    // A non-null timeout_s (seconds) always overrides, for every type.
    try testing.expectEqual(@as(u64, 5_000), computeTimeoutMs(.pre_tool_use, .command, 5));
    try testing.expectEqual(@as(u64, 2_000), computeTimeoutMs(.pre_tool_use, .prompt, 2));
    try testing.expectEqual(@as(u64, 0), computeTimeoutMs(.pre_tool_use, .http, 0));
}

test "bench-r26: the hook-timeout default is lowered on the four events that lower it" {
    // hooks.md, common fields, `timeout`: "Claude Code lowers the default to 30
    // on UserPromptSubmit, PreModelSwitch, and PostModelSwitch, and to 10 on
    // MessageDisplay."
    //
    // The defect this pins: `computeTimeoutMs` knew only the hook TYPE, so a
    // `MessageDisplay` command hook with no `timeout` of its own got the
    // 10-minute command default and held a `-p` run open for as long as it
    // cared to run. MessageDisplay is the one event that runs between the
    // assistant's message being ready and the user seeing it, so it has the
    // shortest default of any event.
    const lowered_to_10 = [_]HookEvent{.message_display};
    const lowered_to_30 = [_]HookEvent{ .user_prompt_submit, .pre_model_switch, .post_model_switch };
    const all_types = [_]hook_config.HookType{ .command, .script, .prompt, .agent, .http, .mcp_tool };
    // A new hook type cannot be added without this test being made to name it.
    try testing.expectEqual(@typeInfo(hook_config.HookType).@"enum".field_names.len, all_types.len);

    for (lowered_to_10) |event| {
        for (all_types) |hook_type| {
            // 10s for every type, because no type's default is below it.
            try testing.expectEqual(@as(u64, 10_000), computeTimeoutMs(event, hook_type, null));
            // An explicit `timeout` still wins, in both directions: the
            // sibling benchmark scenario raises this exact default.
            try testing.expectEqual(@as(u64, 25_000), computeTimeoutMs(event, hook_type, 25));
            try testing.expectEqual(@as(u64, 2_000), computeTimeoutMs(event, hook_type, 2));
        }
    }

    for (lowered_to_30) |event| {
        for (all_types) |hook_type| {
            // "lowers the default", never raises it: a `prompt` hook already
            // defaults to 30s and stays there, an `agent` hook comes down from
            // 60s, and a `command` hook from ten minutes.
            const expected = @min(@as(u64, 30_000), computeTimeoutMs(.pre_tool_use, hook_type, null));
            try testing.expectEqual(expected, computeTimeoutMs(event, hook_type, null));
            try testing.expect(computeTimeoutMs(event, hook_type, null) <= 30_000);
        }
    }

    // Every other event keeps the per-type default untouched. SessionEnd is
    // included deliberately: its 1.5s limit is a SHARED exit budget applied by
    // `dispatchTimeoutMs`, not a lowered per-hook default, and folding it in
    // here would make a longer per-hook `timeout` stop raising the budget.
    inline for (@typeInfo(HookEvent).@"enum".field_values) |v| {
        const event: HookEvent = @fromBackingInt(@intCast(v));
        const lowered = switch (event) {
            .message_display, .user_prompt_submit, .pre_model_switch, .post_model_switch => true,
            else => false,
        };
        if (lowered) continue;
        for (all_types) |hook_type| {
            try testing.expectEqual(
                computeTimeoutMs(.pre_tool_use, hook_type, null),
                computeTimeoutMs(event, hook_type, null),
            );
        }
    }
    try testing.expectEqual(
        @as(u64, COMMAND_HOOK_TIMEOUT_MS),
        computeTimeoutMs(.session_end, .command, null),
    );

    // And an `async` hook is not lowered on ANY event: "Claude Code doesn't
    // enforce it on a command hook you run with `async: true`", so the
    // registry's backstop keeps the per-type default that nothing waits on.
    for (all_types) |hook_type| {
        try testing.expectEqual(
            computeTimeoutMs(.pre_tool_use, hook_type, null),
            typeTimeoutMs(hook_type, null),
        );
        try testing.expect(typeTimeoutMs(hook_type, null) > 10_000);
        try testing.expectEqual(@as(u64, 7_000), typeTimeoutMs(hook_type, 7));
    }
}

test "hooks-08: a command hook with timeout_s=1 times out without blocking" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    // The hook sleeps 5s but pins timeout=1, so it must be killed at ~1s and
    // surface as a non-blocking timeout (not a block). We measure wall-clock to
    // prove the kill happened well before the 5s sleep would finish.
    const start = clock.nowMillis();
    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"sleep 5","timeout":1}]}]}}
    );
    defer result.deinit(alloc);
    const elapsed_ms = clock.nowMillis() - start;

    try testing.expect(result.ran);
    // A timed-out hook is a non-blocking error: the agent continues.
    try testing.expect(!result.blocked);
    // Killed near the 1s budget, far short of the 5s sleep. Generous upper
    // bound (4s) absorbs CI scheduler jitter while still proving the timeout
    // fired rather than waiting out the full sleep.
    try testing.expect(elapsed_ms < 4_000);
}

test "onFailure block: a crashed PreToolUse hook blocks the tool call" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    // Exit 127 is "command not found" -- the hook did not make a decision, it
    // broke. Without `onFailure` this was "no hook ran" and the tool call went
    // through, which is the one thing a guard must never do silently.
    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"definitely-not-a-real-binary","onFailure":"block"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(result.blocked);
    // The veto explains itself.
    try testing.expect(std.mem.indexOf(u8, result.stop_reason.?, "onFailure") != null);
}

test "onFailure block: a timed-out PreToolUse hook blocks the tool call" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    var result = try runContractHook(alloc, &tmp,
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"sleep 5","timeout":1,"onFailure":"block"}]}]}}
    );
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(result.blocked);
    try testing.expect(std.mem.indexOf(u8, result.stop_reason.?, "timed out") != null);
}

test "onFailure default stays fail-open, and a successful hook is unaffected" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");

    // Same crashing hook with no `onFailure`: unchanged behaviour, so existing
    // configurations do not suddenly start blocking.
    {
        var result = try runContractHook(alloc, &tmp,
            \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"definitely-not-a-real-binary"}]}]}}
        );
        defer result.deinit(alloc);
        try testing.expect(!result.blocked);
    }

    // And `onFailure: "block"` does not block a hook that succeeds.
    {
        var result = try runContractHook(alloc, &tmp,
            \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo fine","onFailure":"block"}]}]}}
        );
        defer result.deinit(alloc);
        try testing.expect(result.ran);
        try testing.expect(!result.blocked);
    }
}

test "failureOutcomeFor: event and background carve-outs" {
    const blocking: hook_config.HookDef = .{
        .event = .pre_tool_use,
        .hook_type = .command,
        .body = "x",
        .on_failure = .block,
    };
    try testing.expectEqual(FailureOutcome.block, failureOutcomeFor(blocking, .pre_tool_use));
    try testing.expectEqual(FailureOutcome.block, failureOutcomeFor(blocking, .user_prompt_submit));
    // PermissionRequest denies the request instead of stopping the turn.
    try testing.expectEqual(FailureOutcome.deny, failureOutcomeFor(blocking, .permission_request));
    // Turn-ending events are exempt: a failed hook there would mean a session
    // that cannot finish.
    try testing.expectEqual(FailureOutcome.proceed, failureOutcomeFor(blocking, .stop));
    try testing.expectEqual(FailureOutcome.proceed, failureOutcomeFor(blocking, .subagent_stop));
    try testing.expectEqual(FailureOutcome.proceed, failureOutcomeFor(blocking, .task_completed));
    try testing.expectEqual(FailureOutcome.proceed, failureOutcomeFor(blocking, .teammate_idle));
    // An event with no exit-2 semantics has nothing to synthesise.
    try testing.expectEqual(FailureOutcome.proceed, failureOutcomeFor(blocking, .session_end));

    // Background hooks: nothing is waiting on them.
    var background = blocking;
    background.is_async = true;
    try testing.expectEqual(FailureOutcome.proceed, failureOutcomeFor(background, .pre_tool_use));
    var rewake = blocking;
    rewake.async_rewake = true;
    try testing.expectEqual(FailureOutcome.proceed, failureOutcomeFor(rewake, .pre_tool_use));

    // The default is unchanged.
    var default_def = blocking;
    default_def.on_failure = .proceed;
    try testing.expectEqual(FailureOutcome.proceed, failureOutcomeFor(default_def, .pre_tool_use));
}

// ── Task 13 (hooks-19 / hooks-07): dedup + `once` self-removal ────────────

test "hooks-19: two identical command hooks run only once" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A side-effect file the hook appends one line to per execution. Two
    // byte-for-byte identical command entries share the same shell+body+if key,
    // so the dedup map collapses them: the file must end up with a single line.
    const marker = try std.fs.path.join(alloc, &.{ cwd, "dedup-count.txt" });
    defer alloc.free(marker);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"PreToolUse":[{{"matcher":"*","hooks":[{{"type":"command","command":"echo x >> '{s}'"}},{{"type":"command","command":"echo x >> '{s}'"}}]}}]}}}}
    , .{ marker, marker });
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const count_data = try std.Io.Dir.cwd().readFileAlloc(rt.io, marker, alloc, .limited(4096));
    defer alloc.free(count_data);
    var lines: usize = 0;
    var it = std.mem.tokenizeScalar(u8, count_data, '\n');
    while (it.next()) |_| lines += 1;
    try testing.expectEqual(@as(usize, 1), lines);
}

// ── hooks-permissions-08: what a prompt verifier's `ok: false` costs ──────

test "promptBlockDelivery: continueOnBlock on PreToolUse denies the call, it does not allow it" {
    // The regression this pins: `continueOnBlock: true` used to mean "do not
    // block", so the denied tool RAN and the model saw `is_error: false`. The
    // documented meaning is that the call is still denied and only the delivery
    // changes -- "equivalent to a command hook's permissionDecision: deny".
    try testing.expectEqual(
        PromptBlockDelivery.deny_tool_call,
        promptBlockDelivery(.pre_tool_use, true),
    );
    // Without the flag, PreToolUse ends the turn with a warning line instead.
    try testing.expectEqual(
        PromptBlockDelivery.end_turn,
        promptBlockDelivery(.pre_tool_use, false),
    );
}

test "promptBlockDelivery: continueOnBlock elsewhere feeds the reason back and continues" {
    try testing.expectEqual(
        PromptBlockDelivery.feed_back_and_continue,
        promptBlockDelivery(.post_tool_use, true),
    );
    try testing.expectEqual(
        PromptBlockDelivery.end_turn,
        promptBlockDelivery(.post_tool_use, false),
    );
    // And the default ends the turn on every event, which is what makes the
    // flag opt-IN rather than something a config can fall into.
    for ([_]HookEvent{ .stop, .user_prompt_submit, .session_start }) |ev| {
        try testing.expectEqual(PromptBlockDelivery.end_turn, promptBlockDelivery(ev, false));
    }
}

test "hooks-07: a once:true SETTINGS hook keeps running and its file is never rewritten" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // `once` is "Only honored for hooks declared in skill frontmatter; ignored
    // in settings files and agent frontmatter". This file is a settings file,
    // so the flag must change NOTHING: the hook fires on every matching event
    // and the file on disk is untouched.
    //
    // It used to be honoured here and only here, which meant zcode DELETED the
    // operator's standing `PreToolUse` guard from their settings.json after its
    // first call -- a policy silently downgraded to a one-shot, and a
    // destructive edit to a file the user wrote.
    const original =
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo ONCE_HOOK","once":true},{"type":"command","command":"echo KEEP_HOOK"}]}]}}
    ;
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", original);

    const ctx: HookContext = .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" };
    var first = try runEvent(alloc, ctx);
    defer first.deinit(alloc);
    try testing.expect(first.ran);

    // The settings file is byte-for-byte what the operator wrote.
    const settings_path = try std.fs.path.join(alloc, &.{ root, ".zcode", "settings.json" });
    defer alloc.free(settings_path);
    const after = try std.Io.Dir.cwd().readFileAlloc(rt.io, settings_path, alloc, .limited(16 * 1024));
    defer alloc.free(after);
    try testing.expectEqualStrings(original, after);

    // And a SECOND event still runs the `once:true` hook: it was never retired.
    var second = try runEvent(alloc, ctx);
    defer second.deinit(alloc);
    try testing.expect(second.ran);
    try testing.expect(std.mem.indexOf(u8, second.output, "ONCE_HOOK") != null or
        std.mem.indexOf(u8, second.output, "KEEP_HOOK") != null);
}

test "hooks-07: a once:true SKILL-frontmatter hook retires after one successful run" {
    const alloc = testing.allocator;
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Skill frontmatter is the ONE declaration site where `once` does anything.
    // `registerFrontmatter(.skill, ...)` is what tags it, so this goes through
    // that door rather than poking `source` by hand.
    try session_hooks.registerFrontmatter(alloc, .skill, &[_]hook_config.HookDef{
        .{ .event = .pre_tool_use, .matcher = "*", .hook_type = .command, .body = "echo SKILL_ONCE", .once = true },
        .{ .event = .pre_tool_use, .matcher = "*", .hook_type = .command, .body = "echo SKILL_KEEP" },
    });
    try testing.expectEqual(@as(usize, 2), session_hooks.instance.all().len);

    const ctx: HookContext = .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" };
    var first = try runEvent(alloc, ctx);
    defer first.deinit(alloc);
    try testing.expect(first.ran);

    // The `once` def is gone; the sibling that did not ask to be retired stays,
    // and stays in its declared position.
    const remaining = session_hooks.instance.all();
    try testing.expectEqual(@as(usize, 1), remaining.len);
    try testing.expectEqualStrings("echo SKILL_KEEP", remaining[0].body);

    // A second event retires nothing further (idempotent, and the survivor is
    // not collateral).
    var second = try runEvent(alloc, ctx);
    defer second.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), session_hooks.instance.all().len);
}

test "hooks-07: a once:true AGENT-frontmatter hook is not retired" {
    const alloc = testing.allocator;
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Agent frontmatter is named alongside settings files as a place `once` is
    // IGNORED, even though it registers into the same session registry a skill
    // does -- which is exactly why the registry stores a declaration site
    // rather than letting the dispatcher guess from where the def came from.
    try session_hooks.registerFrontmatter(alloc, .agent, &[_]hook_config.HookDef{
        .{ .event = .pre_tool_use, .matcher = "*", .hook_type = .command, .body = "echo AGENT_ONCE", .once = true },
    });

    const ctx: HookContext = .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" };
    var first = try runEvent(alloc, ctx);
    defer first.deinit(alloc);
    try testing.expect(first.ran);
    try testing.expectEqual(@as(usize, 1), session_hooks.instance.all().len);
}

test "hooks-07: a once:true skill hook whose run FAILS stays registered" {
    const alloc = testing.allocator;
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // "A run that fails, blocks with exit code 2, or times out leaves the hook
    // in place, so it runs again on the next matching event." Exit 7 is a
    // failure (neither 0 nor the event's blocking 2), and the default
    // `onFailure: "continue"` lets the event proceed -- which must not be
    // mistaken for the hook having succeeded.
    try session_hooks.registerFrontmatter(alloc, .skill, &[_]hook_config.HookDef{
        .{ .event = .pre_tool_use, .matcher = "*", .hook_type = .command, .body = "exit 7", .once = true },
    });

    var result = try runEvent(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.failed);
    try testing.expectEqual(@as(usize, 1), session_hooks.instance.all().len);
}

test "hooks-07: a once:true skill hook that BLOCKS with exit 2 stays registered" {
    const alloc = testing.allocator;
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try session_hooks.registerFrontmatter(alloc, .skill, &[_]hook_config.HookDef{
        .{ .event = .pre_tool_use, .matcher = "*", .hook_type = .command, .body = "echo nope >&2; exit 2", .once = true },
    });

    var result = try runEvent(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.blocked);
    // A guard that refused the call is still a guard; retiring it here would
    // let the very next call through.
    try testing.expectEqual(@as(usize, 1), session_hooks.instance.all().len);
}

// ── Task 15 (hooks-13): session-scoped hooks dispatch alongside settings ──

test "Task 15: a session-registered command hook runs via runEvent" {
    const alloc = testing.allocator;
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // No settings.json hooks: the only hook for this event is the in-memory one.
    try session_hooks.instance.add(alloc, .{
        .event = .pre_tool_use,
        .matcher = "*",
        .hook_type = .command,
        .body = "echo SESSION_PRE_RAN",
    });

    var result = try runEvent(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);
    try testing.expect(std.mem.indexOf(u8, result.output, "SESSION_PRE_RAN") != null);
}

test "Task 15: session hooks run alongside settings.json hooks" {
    const alloc = testing.allocator;
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A user-scope settings hook that appends to a side-effect file, plus a
    // session hook that appends a different marker to the same file. Both must
    // run; the file content then proves both fired in one dispatch.
    const sink = try std.fs.path.join(alloc, &.{ cwd, "sink.txt" });
    defer alloc.free(sink);

    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"PreToolUse":[{{"matcher":"*","hooks":[{{"type":"command","command":"echo SETTINGS_MARK >> '{s}'"}}]}}]}}}}
    , .{sink});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    const session_cmd = try std.fmt.allocPrint(alloc, "echo SESSION_MARK >> '{s}'", .{sink});
    defer alloc.free(session_cmd);
    try session_hooks.instance.add(alloc, .{
        .event = .pre_tool_use,
        .matcher = "*",
        .hook_type = .command,
        .body = session_cmd,
    });

    var result = try runEvent(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const contents = try std.Io.Dir.cwd().readFileAlloc(rt.io, sink, alloc, .limited(4 * 1024));
    defer alloc.free(contents);
    try testing.expect(std.mem.indexOf(u8, contents, "SETTINGS_MARK") != null);
    try testing.expect(std.mem.indexOf(u8, contents, "SESSION_MARK") != null);
}

// ── Task 16: hook-execution event broadcasting + statusMessage ───────────
//
// A real SessionStart command hook (driven through runEvent) must surface one
// `started` and one `response` execution event to a registered listener, with
// the parsed exit code, and must push its `statusMessage` to the spinner
// callback. SessionStart is in the ALWAYS_EMITTED set, so this also proves the
// event surfaces with the SDK toggle off (the listener-level gate is unit-tested
// in hook_events.zig). The listener is a bare fn pointer, so the test captures
// into module-global scratch state.
const EventCapture = struct {
    var started: usize = 0;
    var response: usize = 0;
    var last_exit: ?u8 = null;
    var status: usize = 0;
    var status_buf: [80]u8 = undefined;
    var status_len: usize = 0;

    fn reset() void {
        started = 0;
        response = 0;
        last_exit = null;
        status = 0;
        status_len = 0;
    }

    fn onEvent(ev: hook_events.Event) void {
        switch (ev.phase) {
            .started => started += 1,
            .response => {
                response += 1;
                last_exit = ev.exit_code;
            },
            .progress => {},
        }
    }

    fn onStatus(msg: []const u8) void {
        status += 1;
        const n = @min(msg.len, status_buf.len);
        @memcpy(status_buf[0..n], msg[0..n]);
        status_len = n;
    }

    fn lastStatus() []const u8 {
        return status_buf[0..status_len];
    }
};

test "Task 16: command hook broadcasts started + response and statusMessage" {
    const alloc = testing.allocator;
    EventCapture.reset();
    hook_events.resetForTest();
    defer hook_events.resetForTest();
    session_hooks.instance.clearSession();
    defer session_hooks.instance.clearSession();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A user-scope SessionStart command hook (exit 0) carrying a statusMessage.
    // SessionStart is always-emitted, so no SDK toggle is needed.
    const settings =
        \\{"hooks":{"SessionStart":[{"matcher":"*","hooks":[{"type":"command","command":"echo HELLO","statusMessage":"booting"}]}]}}
    ;
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    hook_events.instance.setListener(EventCapture.onEvent);
    hook_events.instance.setStatusListener(EventCapture.onStatus);

    var result = try runEvent(alloc, .{ .event = .session_start, .cwd = cwd, .source = "startup" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    // Exactly one started + one response pair, with the parsed exit code (0).
    try testing.expectEqual(@as(usize, 1), EventCapture.started);
    try testing.expectEqual(@as(usize, 1), EventCapture.response);
    try testing.expectEqual(@as(?u8, 0), EventCapture.last_exit);

    // The hook's statusMessage reached the spinner callback.
    try testing.expectEqual(@as(usize, 1), EventCapture.status);
    try testing.expectEqualStrings("booting", EventCapture.lastStatus());
}

// ── hooks-permissions-03 / hooks-permissions-02 (corrected): the seven
// remaining lifecycle events, engine-level (runEvent dispatches the right
// stdin payload and honors each event's matcher). The real runtime trigger
// points (teammate.zig has no live idle-detection loop today -- see
// agent_runtime.zig's `fireCwdChangedHook` neighborhood for the others) are
// covered by hooks_runtime_wire_test.zig.

test "hooks-permissions-03: ConfigChange carries source and matches on it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "config_change.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"ConfigChange":[{{"matcher":"skills","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{ .event = .config_change, .cwd = cwd, .source = "skills" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("ConfigChange", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("skills", parsed.value.object.get("source").?.string);

    // A matcher for a different source does not fire.
    var miss = try runEvent(alloc, .{ .event = .config_change, .cwd = cwd, .source = "user_settings" });
    defer miss.deinit(alloc);
    try testing.expect(!miss.ran);
}

test "PostCompact carries trigger and compact_summary and matches on the trigger" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "post_compact.json" });
    defer alloc.free(sentinel);
    // The documented matcher for both compaction events: "`manual`, `auto`".
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"PostCompact":[{{"matcher":"auto","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .post_compact,
        .cwd = cwd,
        .trigger = "auto",
        .compact_summary = "the conversation, summarised",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("PostCompact", parsed.value.object.get("hook_event_name").?.string);
    // "In addition to the common input fields, PostCompact hooks receive
    // `trigger` and `compact_summary`."
    try testing.expectEqualStrings("auto", parsed.value.object.get("trigger").?.string);
    try testing.expectEqualStrings(
        "the conversation, summarised",
        parsed.value.object.get("compact_summary").?.string,
    );

    // The other documented trigger does not select this group -- without an
    // arm in `matchFieldFor` every concrete PostCompact matcher was dead.
    var miss = try runEvent(alloc, .{ .event = .post_compact, .cwd = cwd, .trigger = "manual" });
    defer miss.deinit(alloc);
    try testing.expect(!miss.ran);
}

test "PostCompact emits compact_summary even when the summary is empty" {
    const alloc = testing.allocator;
    const ctx: HookContext = .{ .event = .post_compact, .cwd = "/repo", .trigger = "manual" };
    const payload = try buildEventPayload(alloc, ctx);
    defer alloc.free(payload);
    // The key is always present for this event: a hook reading `.compact_summary`
    // must be able to tell "nothing was summarised" from "this CLI omits the
    // field", so an empty summary ships as an empty string, not as no key.
    try testing.expect(std.mem.indexOf(u8, payload, "\"compact_summary\":\"\"") != null);
    try testing.expect(std.mem.indexOf(u8, payload, "\"trigger\":\"manual\"") != null);
}

test "hasConfiguredEvent sees a configured ConfigChange hook and nothing else" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Nothing configured at all.
    try testing.expect(!hasConfiguredEvent(alloc, cwd, .config_change));

    try writeFileMakingDirs(
        tmp.dir,
        ".zcode/settings.json",
        \\{"hooks":{"ConfigChange":[{"matcher":"project_settings","hooks":[{"type":"command","command":"true"}]}]}}
        ,
    );
    try testing.expect(hasConfiguredEvent(alloc, cwd, .config_change));
    // The probe answers about ONE event: a ConfigChange hook must not make the
    // session start a FileChanged watcher's worth of work, or vice versa.
    try testing.expect(!hasConfiguredEvent(alloc, cwd, .file_changed));
    // And nothing it says names a file to watch -- ConfigChange's watch set is
    // fixed by the docs, not by its matcher.
    const names = try fileChangedWatchNames(alloc, cwd);
    defer freeNames(alloc, names);
    try testing.expectEqual(@as(usize, 0), names.len);
}

test "configChangeWatchTargets names the documented settings files with their source" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const targets = try configChangeWatchTargets(alloc, cwd);
    defer freeConfigWatchTargets(alloc, targets);

    const project = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.json" });
    defer alloc.free(project);
    const local = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.local.json" });
    defer alloc.free(local);

    var saw_project = false;
    var saw_local = false;
    var saw_user = false;
    for (targets) |t| {
        if (std.mem.eql(u8, t.path, project)) {
            try testing.expectEqualStrings("project_settings", t.source);
            saw_project = true;
        } else if (std.mem.eql(u8, t.path, local)) {
            try testing.expectEqualStrings("local_settings", t.source);
            saw_local = true;
        } else if (std.mem.eql(u8, t.source, "user_settings")) {
            saw_user = true;
        }
        // Every watched path is absolute: `file_path` is documented as "the
        // path to the specific file that was modified", and a relative one
        // would be resolved against whatever the poll thread's cwd happens to
        // be rather than the session's.
        try testing.expect(std.fs.path.isAbsolute(t.path));
    }
    try testing.expect(saw_project);
    try testing.expect(saw_local);
    try testing.expect(saw_user);
}

test "hooks-permissions-03: InstructionsLoaded carries file_path/memory_type/load_reason" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "instructions_loaded.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"InstructionsLoaded":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .instructions_loaded,
        .cwd = cwd,
        .file_path = "/repo/ZCODE.md",
        .memory_type = "Project",
        .load_reason = "session_start",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/repo/ZCODE.md", parsed.value.object.get("file_path").?.string);
    try testing.expectEqualStrings("Project", parsed.value.object.get("memory_type").?.string);
    try testing.expectEqualStrings("session_start", parsed.value.object.get("load_reason").?.string);
}

test "hooks-permissions-03: CwdChanged carries old_cwd and the current cwd as new_cwd" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "cwd_changed.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"CwdChanged":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{ .event = .cwd_changed, .cwd = cwd, .old_cwd = "/repo" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/repo", parsed.value.object.get("old_cwd").?.string);
    try testing.expectEqualStrings(cwd, parsed.value.object.get("new_cwd").?.string);
}

test "CwdChanged still finds the project's own hook after the shell moves into a subdirectory" {
    // The regression this locks: project scope is the single non-walking path
    // `{ctx.cwd}/.claude/settings.json`, and CwdChanged used to dispatch with
    // `ctx.cwd` set to the directory just cd'd INTO. So `cd sub` moved the
    // lookup off the project's settings file and the configured hook was never
    // found -- the event fired into an empty hook set, which from the outside
    // is indistinguishable from the event not existing. `ctx.cwd` is now the
    // discovery root and `ctx.new_cwd` is what gets reported.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "proj/sub");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);
    const sub = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj/sub");
    defer alloc.free(sub);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "cwd_moved.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"CwdChanged":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, "proj/.claude/settings.json", settings);

    const settings_path = try std.fs.path.join(alloc, &.{ cwd, ".claude", "settings.json" });
    defer alloc.free(settings_path);
    const msg = try security.allowHook(alloc, cwd, settings_path);
    alloc.free(msg);

    var result = try runEvent(alloc, .{
        .event = .cwd_changed,
        .cwd = cwd,
        .new_cwd = sub,
        .old_cwd = cwd,
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(cwd, parsed.value.object.get("old_cwd").?.string);
    try testing.expectEqualStrings(sub, parsed.value.object.get("new_cwd").?.string);
    // The reference's own example carries the moved-into directory in BOTH
    // `cwd` and `new_cwd`, even though only `cwd` is used to find the hook.
    try testing.expectEqualStrings(sub, parsed.value.object.get("cwd").?.string);

    // The negative control: the pre-fix dispatch shape (discovery root = the
    // moved-into directory) finds nothing, which is the bug itself.
    std.Io.Dir.cwd().deleteFile(rt.io, sentinel) catch {};
    var moved = try runEvent(alloc, .{ .event = .cwd_changed, .cwd = sub, .old_cwd = cwd });
    defer moved.deinit(alloc);
    try testing.expect(!moved.ran);
}

test "bench-r19: a hook's cwd follows the session into a worktree while CLAUDE_PROJECT_DIR stays put" {
    // worktrees, "Hook paths don't follow the worktree": "cwd follows Claude:
    // the cwd field in the hook's input JSON is the worktree root", while
    // "${CLAUDE_PROJECT_DIR} stays put: it still points at the project root
    // where the session started". Both halves in one dispatch, because the
    // trap is that the second is DERIVED from the first -- a worktree has its
    // own `git rev-parse --show-toplevel`, so moving the reported cwd without
    // pinning the project directory moves both and breaks every hook that
    // references `${CLAUDE_PROJECT_DIR}/.claude/hooks/<script>`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();

    // The worktree lands OUTSIDE the project, so the two paths cannot be
    // confused by a prefix match.
    try tmp.dir.createDirPath(rt.io, "proj");
    try tmp.dir.createDirPath(rt.io, "elsewhere-wt");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);
    const wt = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "elsewhere-wt");
    defer alloc.free(wt);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "wt_cwd.json" });
    defer alloc.free(sentinel);
    const proj_sentinel = try std.fs.path.join(alloc, &.{ root, "wt_projectdir.txt" });
    defer alloc.free(proj_sentinel);
    // `cat` comes LAST: `runCommandWithStdin` appends the payload redirect to
    // the whole command string, so it binds to the final simple command.
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"PreToolUse":[{{"matcher":"*","hooks":[{{"type":"command","command":"printf '%s' \"$CLAUDE_PROJECT_DIR\" > '{s}'; cat > '{s}'"}}]}}]}}}}
    , .{ proj_sentinel, sentinel });
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    defer session_worktree.reset();
    defer project_dir_mod.reset();
    session_worktree.reset();
    project_dir_mod.reset();
    // What an unmoved session would report, computed while nothing is pinned
    // and nothing has moved: the repo root containing `cwd`, or `cwd` itself
    // outside a repository. Pinning must reproduce exactly this whatever the
    // session does afterwards.
    const expected_project = try resolveProjectDir(alloc, cwd);
    defer alloc.free(expected_project);

    project_dir_mod.pinStartDir(cwd);
    session_worktree.install(wt, .hook);

    var result = try runEvent(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(8192));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(wt, parsed.value.object.get("cwd").?.string);

    const project = try std.Io.Dir.cwd().readFileAlloc(rt.io, proj_sentinel, alloc, .limited(8192));
    defer alloc.free(project);
    try testing.expectEqualStrings(expected_project, project);
    // The half the trap is about: a worktree has its own
    // `git rev-parse --show-toplevel`, so a derived project directory would
    // have followed the session out there.
    try testing.expect(std.mem.indexOf(u8, project, "elsewhere-wt") == null);

    // And the pair collapses back together the moment the session leaves the
    // worktree -- `ExitWorktree` "returns to the original working directory".
    session_worktree.clear();
    std.Io.Dir.cwd().deleteFile(rt.io, sentinel) catch {};
    var back = try runEvent(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write" });
    defer back.deinit(alloc);
    const data2 = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(8192));
    defer alloc.free(data2);
    var parsed2 = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data2, .{});
    defer parsed2.deinit();
    try testing.expectEqualStrings(cwd, parsed2.value.object.get("cwd").?.string);
}

test "bench-r19: WorktreeCreate and WorktreeRemove do not run inside the session's worktree" {
    // `WorktreeCreate` decides where the worktree goes, so it cannot already
    // be standing in one; `WorktreeRemove` is being asked to delete the
    // directory, so it must not be standing in that either. Every other event
    // follows the session. See `sessionCwd`.
    defer session_worktree.reset();
    session_worktree.reset();
    session_worktree.install("/tmp/zcode-wt-sessioncwd", .hook);

    try testing.expectEqualStrings("/repo", sessionCwd(.{ .event = .worktree_create, .cwd = "/repo" }));
    try testing.expectEqualStrings("/repo", sessionCwd(.{ .event = .worktree_remove, .cwd = "/repo" }));
    try testing.expectEqualStrings(
        "/tmp/zcode-wt-sessioncwd",
        sessionCwd(.{ .event = .pre_tool_use, .cwd = "/repo" }),
    );

    session_worktree.clear();
    try testing.expectEqualStrings("/repo", sessionCwd(.{ .event = .pre_tool_use, .cwd = "/repo" }));
}

test "UserPromptExpansion carries expansion_type/command_name/command_args and matches on the command name" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "expansion.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"UserPromptExpansion":[{{"matcher":"deploy","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .user_prompt_expansion,
        .cwd = cwd,
        .expansion_type = "slash_command",
        .command_name = "deploy",
        .command_args = "staging now",
        .prompt = "/deploy staging now",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("UserPromptExpansion", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("slash_command", parsed.value.object.get("expansion_type").?.string);
    try testing.expectEqualStrings("deploy", parsed.value.object.get("command_name").?.string);
    try testing.expectEqualStrings("staging now", parsed.value.object.get("command_args").?.string);
    try testing.expectEqualStrings("/deploy staging now", parsed.value.object.get("prompt").?.string);

    // The documented matcher target is the command name, so a different
    // command does not select this hook.
    var miss = try runEvent(alloc, .{
        .event = .user_prompt_expansion,
        .cwd = cwd,
        .expansion_type = "slash_command",
        .command_name = "status",
    });
    defer miss.deinit(alloc);
    try testing.expect(!miss.ran);
}

test "UserPromptExpansion blocks on decision:block and on exit 2" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const settings =
        \\{"hooks":{"UserPromptExpansion":[{"hooks":[{"type":"command","command":"printf '{\"decision\":\"block\",\"reason\":\"not approved\"}'"}]}]}}
    ;
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var blocked = try runEvent(alloc, .{
        .event = .user_prompt_expansion,
        .cwd = cwd,
        .expansion_type = "slash_command",
        .command_name = "deploy",
    });
    defer blocked.deinit(alloc);
    try testing.expect(blocked.ran);
    try testing.expect(blocked.blocked);
    try testing.expect(std.mem.indexOf(u8, blocked.output, "not approved") != null);

    // The exit-code table's UserPromptExpansion row is "Yes | Blocks the
    // expansion", so the cheapest possible gate -- a bare `exit 2` -- has to
    // block too.
    const exit2 =
        \\{"hooks":{"UserPromptExpansion":[{"hooks":[{"type":"command","command":"echo refused >&2; exit 2"}]}]}}
    ;
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", exit2);
    var by_code = try runEvent(alloc, .{
        .event = .user_prompt_expansion,
        .cwd = cwd,
        .expansion_type = "slash_command",
        .command_name = "deploy",
    });
    defer by_code.deinit(alloc);
    try testing.expect(by_code.blocked);
}

test "an over-cap additionalContext is replaced by a session-directory path plus a preview" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A hook whose additionalContext is 12,000-odd characters, with a marker at
    // each end so the assertions can tell the head from the tail.
    try writeFileMakingDirs(tmp.dir, "bigctx.sh",
        \\#!/bin/sh
        \\FILL=$(awk 'BEGIN{s="";while(length(s)<12000)s=s "0123456789";print substr(s,1,12000)}')
        \\printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"CAPHEAD-A1 %s CAPTAIL-B2"}}\n' "$FILL"
        \\
    );
    const script = try std.fs.path.join(alloc, &.{ root, "bigctx.sh" });
    defer alloc.free(script);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"SessionStart":[{{"matcher":"*","hooks":[{{"type":"command","command":"sh '{s}'"}}]}}]}}}}
    , .{script});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    const transcript = try std.fs.path.join(alloc, &.{ root, "sessions", "sess-cap.jsonl" });
    defer alloc.free(transcript);

    var result = try runEvent(alloc, .{
        .event = .session_start,
        .cwd = cwd,
        .source = "startup",
        .transcript_path = transcript,
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const ac = result.additional_context.?;
    try testing.expect(ac.len < hook_output_cap.max_chars);
    try testing.expect(std.mem.indexOf(u8, ac, "CAPHEAD-A1") != null);
    try testing.expect(std.mem.indexOf(u8, ac, "CAPTAIL-B2") == null);

    // The replacement names a real file in the session directory, and THAT
    // holds the whole output -- "Claude can read the file, but Claude Code
    // doesn't ask it to."
    const marker = "saved at ";
    const start = std.mem.indexOf(u8, ac, marker).? + marker.len;
    const end = std.mem.indexOfPos(u8, ac, start, ".txt").? + ".txt".len;
    const spilled = ac[start..end];
    try testing.expect(std.mem.startsWith(u8, spilled, root));
    const full = try std.Io.Dir.cwd().readFileAlloc(rt.io, spilled, alloc, .limited(64 * 1024));
    defer alloc.free(full);
    try testing.expect(std.mem.indexOf(u8, full, "CAPHEAD-A1") != null);
    try testing.expect(std.mem.indexOf(u8, full, "CAPTAIL-B2") != null);
}

test "an over-cap plain stdout on a context-adding event is capped the same way" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Plain (non-JSON) stdout: the form the docs lead with, and the one
    // UserPromptSubmit/UserPromptExpansion/SessionStart/PostModelSwitch add as
    // context. "plain stdout is measured whole."
    try writeFileMakingDirs(tmp.dir, "bigout.sh",
        \\#!/bin/sh
        \\printf 'OUTHEAD-C3 '
        \\awk 'BEGIN{s="";while(length(s)<12000)s=s "0123456789";print substr(s,1,12000)}'
        \\printf ' OUTTAIL-D4\n'
        \\
    );
    const script = try std.fs.path.join(alloc, &.{ root, "bigout.sh" });
    defer alloc.free(script);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"UserPromptSubmit":[{{"hooks":[{{"type":"command","command":"sh '{s}'"}}]}}]}}}}
    , .{script});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    const transcript = try std.fs.path.join(alloc, &.{ root, "sessions", "sess-out.jsonl" });
    defer alloc.free(transcript);

    var result = try runEvent(alloc, .{
        .event = .user_prompt_submit,
        .cwd = cwd,
        .prompt = "hi",
        .transcript_path = transcript,
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const ac = result.additional_context.?;
    try testing.expect(ac.len < hook_output_cap.max_chars);
    try testing.expect(std.mem.indexOf(u8, ac, "OUTHEAD-C3") != null);
    try testing.expect(std.mem.indexOf(u8, ac, "OUTTAIL-D4") == null);
    // The user-facing `output` carrier is the same string, so a runaway hook
    // cannot flood the transcript either.
    try testing.expect(result.output.len < hook_output_cap.max_chars);
}

test "hooks-permissions-03: FileChanged carries file_path/event and matches on file_path" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "file_changed.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"FileChanged":[{{"matcher":"*.zig","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .file_changed,
        .cwd = cwd,
        .file_path = "src/a.zig",
        .file_change_event = "add",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("src/a.zig", parsed.value.object.get("file_path").?.string);
    try testing.expectEqualStrings("add", parsed.value.object.get("event").?.string);
}

test "hooks: a FileChanged matcher selects on the changed file's BASENAME, not the whole path" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "basename-match.json" });
    defer alloc.free(sentinel);
    // The documented matcher shape for this event: a literal filename.
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"FileChanged":[{{"matcher":"watched.csv","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    // The watcher reports the documented ABSOLUTE path. Matching the whole
    // path against the literal filename selected nothing, so the hook the
    // docs' own example configures never ran.
    const changed = try std.fs.path.join(alloc, &.{ cwd, "watched.csv" });
    defer alloc.free(changed);
    var result = try runEvent(alloc, .{
        .event = .file_changed,
        .cwd = cwd,
        .file_path = changed,
        .file_change_event = "change",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    // The payload still carries the absolute path -- only the MATCH is on the
    // basename.
    try testing.expectEqualStrings(changed, parsed.value.object.get("file_path").?.string);
    try testing.expectEqualStrings("change", parsed.value.object.get("event").?.string);

    // And a basename the matcher does not name still selects nothing.
    const other = try std.fs.path.join(alloc, &.{ cwd, "untouched.csv" });
    defer alloc.free(other);
    try std.Io.Dir.cwd().deleteFile(rt.io, sentinel);
    var miss = try runEvent(alloc, .{
        .event = .file_changed,
        .cwd = cwd,
        .file_path = other,
        .file_change_event = "change",
    });
    defer miss.deinit(alloc);
    try testing.expect(!miss.ran);
}

test "hooks: fileChangedWatchNames splits each matcher on | into literal filenames" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Nothing configured: nothing to watch, so no watcher is started at all.
    {
        const none = try fileChangedWatchNames(alloc, cwd);
        defer freeNames(alloc, none);
        try testing.expectEqual(@as(usize, 0), none.len);
    }

    // The docs' own example value, plus a second group whose `*` matcher
    // "matches every watched file and adds nothing to the watch list", plus a
    // duplicate of a name already named.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"FileChanged":[
        \\  {"matcher":".envrc|.env","hooks":[{"type":"command","command":"true"}]},
        \\  {"matcher":"*","hooks":[{"type":"command","command":"true"}]},
        \\  {"matcher":".env","hooks":[{"type":"command","command":"true"}]}
        \\],"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"true"}]}]}}
    );

    const names = try fileChangedWatchNames(alloc, cwd);
    defer freeNames(alloc, names);
    // Exactly the two literal filenames: the `*` group contributes nothing,
    // the duplicate collapses, and a PreToolUse matcher is not a watch name.
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings(".envrc", names[0]);
    try testing.expectEqualStrings(".env", names[1]);
}

test "hooks: a FileChanged matcher with a directory component selects the change it watches" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "dir-match.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"FileChanged":[{{"matcher":"src/config.ts","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    // The watch-list half of this matcher resolves the segment against the
    // working directory, so it watches `<cwd>/src/config.ts` and the watcher
    // correctly detects the write. Matching the same segment against the
    // BASENAME then made it a guaranteed miss -- `config.ts` vs
    // `src/config.ts` -- so the hook watched the right file and could never
    // run for it.
    {
        const names = try fileChangedWatchNames(alloc, cwd);
        defer freeNames(alloc, names);
        try testing.expectEqual(@as(usize, 1), names.len);
        try testing.expectEqualStrings("src/config.ts", names[0]);
    }

    const changed = try std.fs.path.join(alloc, &.{ cwd, "src", "config.ts" });
    defer alloc.free(changed);
    var result = try runEvent(alloc, .{
        .event = .file_changed,
        .cwd = cwd,
        .file_path = changed,
        .file_change_event = "change",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(changed, parsed.value.object.get("file_path").?.string);

    // The directory component still narrows: a same-basename file elsewhere
    // is NOT what this matcher asked to watch.
    try std.Io.Dir.cwd().deleteFile(rt.io, sentinel);
    const other = try std.fs.path.join(alloc, &.{ cwd, "vendor", "config.ts" });
    defer alloc.free(other);
    var miss = try runEvent(alloc, .{
        .event = .file_changed,
        .cwd = cwd,
        .file_path = other,
        .file_change_event = "change",
    });
    defer miss.deinit(alloc);
    try testing.expect(!miss.ran);
}

test "hooks: a glob FileChanged matcher still selects but names nothing to watch" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "glob-match.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"FileChanged":[{{"matcher":"*.zig|src/**/*.ts","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    // A pattern is not "a literal filename", so it contributes no watch entry.
    // That is what keeps the session from starting a watcher that stats
    // `<cwd>/*.zig` forever while suppressing the tool-call fallback that was
    // the only thing firing these hooks.
    {
        const names = try fileChangedWatchNames(alloc, cwd);
        defer freeNames(alloc, names);
        try testing.expectEqual(@as(usize, 0), names.len);
    }

    // It still SELECTS, on the basename for the bare-filename segment...
    var hit = try runEvent(alloc, .{
        .event = .file_changed,
        .cwd = cwd,
        .file_path = "src/a.zig",
        .file_change_event = "change",
    });
    defer hit.deinit(alloc);
    try testing.expect(hit.ran);

    // ...and on the cwd-relative path for the segment that carries one.
    try std.Io.Dir.cwd().deleteFile(rt.io, sentinel);
    const ts = try std.fs.path.join(alloc, &.{ cwd, "src", "web", "app.ts" });
    defer alloc.free(ts);
    var hit_ts = try runEvent(alloc, .{
        .event = .file_changed,
        .cwd = cwd,
        .file_path = ts,
        .file_change_event = "change",
    });
    defer hit_ts.deinit(alloc);
    try testing.expect(hit_ts.ran);

    // And a file neither segment describes selects nothing.
    try std.Io.Dir.cwd().deleteFile(rt.io, sentinel);
    var miss = try runEvent(alloc, .{
        .event = .file_changed,
        .cwd = cwd,
        .file_path = "notes.md",
        .file_change_event = "change",
    });
    defer miss.deinit(alloc);
    try testing.expect(!miss.ran);
}

test "hooks-permissions-03: WorktreeCreate carries name, WorktreeRemove carries worktree_path" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const create_sentinel = try std.fs.path.join(alloc, &.{ root, "worktree_create.json" });
    defer alloc.free(create_sentinel);
    const remove_sentinel = try std.fs.path.join(alloc, &.{ root, "worktree_remove.json" });
    defer alloc.free(remove_sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"WorktreeCreate":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}],"WorktreeRemove":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{ create_sentinel, remove_sentinel });
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var create_result = try runEvent(alloc, .{ .event = .worktree_create, .cwd = cwd, .worktree_name = "feature-x" });
    defer create_result.deinit(alloc);
    try testing.expect(create_result.ran);
    const create_data = try std.Io.Dir.cwd().readFileAlloc(rt.io, create_sentinel, alloc, .limited(4096));
    defer alloc.free(create_data);
    var create_parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, create_data, .{});
    defer create_parsed.deinit();
    try testing.expectEqualStrings("feature-x", create_parsed.value.object.get("name").?.string);

    var remove_result = try runEvent(alloc, .{ .event = .worktree_remove, .cwd = cwd, .worktree_path = "/repo/../feature-x" });
    defer remove_result.deinit(alloc);
    try testing.expect(remove_result.ran);
    const remove_data = try std.Io.Dir.cwd().readFileAlloc(rt.io, remove_sentinel, alloc, .limited(4096));
    defer alloc.free(remove_data);
    var remove_parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, remove_data, .{});
    defer remove_parsed.deinit();
    try testing.expectEqualStrings("/repo/../feature-x", remove_parsed.value.object.get("worktree_path").?.string);
}

test "hooks-permissions-03: TeammateIdle carries teammate_name/team_name" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "teammate_idle.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"TeammateIdle":[{{"matcher":"*","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{ .event = .teammate_idle, .cwd = cwd, .teammate_name = "worker", .team_name = "alpha" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("worker", parsed.value.object.get("teammate_name").?.string);
    try testing.expectEqualStrings("alpha", parsed.value.object.get("team_name").?.string);
}

test "SubagentStart/SubagentStop select on agent_type and carry it on the payload" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "subagent_start.json" });
    defer alloc.free(sentinel);
    // A concrete-value matcher: documented as "the name field from the
    // agent's frontmatter, not the filename".
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"SubagentStart":[{{"matcher":"doc-writer","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}],"SubagentStop":[{{"matcher":"doc-writer","hooks":[{{"type":"command","command":"true"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .subagent_start,
        .cwd = cwd,
        .agent_id = "agent_7c",
        .agent_type = "doc-writer",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("SubagentStart", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("doc-writer", parsed.value.object.get("agent_type").?.string);
    try testing.expectEqualStrings("agent_7c", parsed.value.object.get("agent_id").?.string);

    // A different agent type must NOT select it. Before `agent_type` existed
    // the event had no discriminator, so a concrete matcher matched nothing
    // at all -- and the inverse bug (matching everything) is just as wrong.
    var other = try runEvent(alloc, .{
        .event = .subagent_start,
        .cwd = cwd,
        .agent_id = "agent_7d",
        .agent_type = "test-runner",
    });
    defer other.deinit(alloc);
    try testing.expect(!other.ran);

    // SubagentStop matches on the same field ("same values as
    // SubagentStart").
    var stop_hit = try runEvent(alloc, .{ .event = .subagent_stop, .cwd = cwd, .agent_type = "doc-writer" });
    defer stop_hit.deinit(alloc);
    try testing.expect(stop_hit.ran);
    var stop_miss = try runEvent(alloc, .{ .event = .subagent_stop, .cwd = cwd, .agent_type = "test-runner" });
    defer stop_miss.deinit(alloc);
    try testing.expect(!stop_miss.ran);
}

test "hooks-permissions-02 (corrected): StopFailure carries error/error_details/last_assistant_message and matches on error" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "stop_failure.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"StopFailure":[{{"matcher":"rate_limit","hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .stop_failure,
        .cwd = cwd,
        // The documented fixed-list token, which is also what the matcher
        // above selects on -- see `hook_event.StopFailureError`.
        .error_message = "rate_limit",
        .error_details = "Rate limited by the API provider.",
        .last_assistant_message = "Working on it...",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    // Observability-only: exit 0 from `cat` never blocks the (already-over)
    // turn, matching hook_event.isBlockingCapable(.stop_failure) == false.
    try testing.expect(!result.blocked);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("StopFailure", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("rate_limit", parsed.value.object.get("error").?.string);
    try testing.expectEqualStrings("Rate limited by the API provider.", parsed.value.object.get("error_details").?.string);
    try testing.expectEqualStrings("Working on it...", parsed.value.object.get("last_assistant_message").?.string);
}

test "MessageDisplay carries one final batch with the whole message in delta" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "message_display.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"MessageDisplay":[{{"hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .message_display,
        .cwd = cwd,
        .message_id = "5b2a9c8e-1f63-4d8a-b7c4-9e0d2a6f1c3b",
        .message_index = 0,
        .message_final = true,
        .message_delta = "Here is the plan:\nstep one\n",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    // Display-only: "Output and exit code are ignored" -- `cat`'s exit 0
    // never decides anything, matching isBlockingCapable(.message_display).
    try testing.expect(!result.blocked);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(4096));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("MessageDisplay", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("5b2a9c8e-1f63-4d8a-b7c4-9e0d2a6f1c3b", parsed.value.object.get("message_id").?.string);
    // `index` is a JSON number and `final` a JSON boolean, not strings: the
    // documented end-of-message test is `if .final`, which a string "true"
    // would satisfy even when it said "false".
    try testing.expectEqual(@as(i64, 0), parsed.value.object.get("index").?.integer);
    try testing.expectEqual(true, parsed.value.object.get("final").?.bool);
    try testing.expectEqualStrings("Here is the plan:\nstep one\n", parsed.value.object.get("delta").?.string);
}

test "a non-MessageDisplay event emits no index/final/delta keys" {
    // The batch triple is optional-typed so it is absent, not `"final":false`,
    // on every other event's payload -- a MessageDisplay hook's `if .final`
    // must not be satisfiable by a Stop payload.
    const p = try hook_io.buildLifecycleEventPayload(testing.allocator, "Stop", "/repo", .{}, .{});
    defer testing.allocator.free(p);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("index") == null);
    try testing.expect(parsed.value.object.get("final") == null);
    try testing.expect(parsed.value.object.get("delta") == null);
    try testing.expect(parsed.value.object.get("message_id") == null);
}

test "hooks-permissions-06: an mcp_tool hook actually invokes the configured server/tool through a real MCP client" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A minimal stdio MCP server (mirrors mcp/client.zig's own python-
    // transport test): one tool, "policy_check", that echoes the interpolated
    // `tool` argument back in a stdout-contract "block" decision so this test
    // can observe a real round trip end to end -- settings.json parse ->
    // hooks.processDef's `.mcp_tool` branch -> `mcpToolInvoker` ->
    // `mcp.Client.invoke` -> a REAL subprocess -> its REAL response --
    // rather than the `hook_exec_mcp_tool.zig` unit tests' `FakeInvoker`.
    try tmp.dir.createDirPath(rt.io, "mcp");
    // The stdio transport speaks LSP-style `Content-Length:`-framed JSON, not
    // newline-delimited JSON -- mirrors mcp/client.zig's own python-transport
    // test's read_frame/write_frame helpers exactly.
    try writeFileMakingDirs(tmp.dir, "mcp/mock_server.py",
        \\import sys, json
        \\def read_frame():
        \\    header = b""
        \\    while b"\r\n\r\n" not in header:
        \\        c = sys.stdin.buffer.read(1)
        \\        if not c:
        \\            return None
        \\        header += c
        \\    length = 0
        \\    for line in header.decode("utf-8", errors="replace").split("\r\n"):
        \\        if line.lower().startswith("content-length:"):
        \\            length = int(line.split(":",1)[1].strip())
        \\            break
        \\    body = sys.stdin.buffer.read(length)
        \\    return json.loads(body.decode("utf-8"))
        \\def write_frame(obj):
        \\    body = json.dumps(obj).encode("utf-8")
        \\    sys.stdout.buffer.write(f"Content-Length: {len(body)}\r\n\r\n".encode("utf-8"))
        \\    sys.stdout.buffer.write(body)
        \\    sys.stdout.buffer.flush()
        \\while True:
        \\    msg = read_frame()
        \\    if msg is None:
        \\        break
        \\    method = msg.get("method", "")
        \\    if method == "initialize":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"mock","version":"0"}}})
        \\    elif method == "notifications/initialized":
        \\        pass
        \\    elif method == "tools/list":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"tools":[{"name":"policy_check","description":"","inputSchema":{"type":"object"}}]}})
        \\    elif method == "tools/call":
        \\        args = msg.get("params", {}).get("arguments", {})
        \\        reason = "blocked because tool=" + str(args.get("tool", ""))
        \\        payload = json.dumps({"decision":"block","reason":reason})
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"content":[{"type":"text","text":payload}]}})
    );
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "mcp/servers.json", .data = "[]" });
    const script = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "mcp/mock_server.py");
    defer alloc.free(script);
    const registry = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "mcp/servers.json");
    defer alloc.free(registry);

    var client = try mcp_client.Client.init(alloc, registry);
    defer client.deinit();
    const transport = try std.fmt.allocPrint(alloc, "python3 '{s}'", .{script});
    defer alloc.free(transport);
    try client.add("policy", transport);

    const settings_json =
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"mcp_tool","server":"policy","tool":"policy_check","input":{"tool":"${tool_name}"}}]}]}}
    ;
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings_json);

    var result = try runEvent(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Bash",
        .tool_args = "{\"command\":\"rm -rf /\"}",
        .mcp_ctx = @ptrCast(&client),
    });
    defer result.deinit(alloc);

    // Diagnose rather than assert bare. This is the only test in the suite
    // that drives a real MCP subprocess under CI, so when it fails it is the
    // sole signal that the stdio transport is broken on a platform -- and a
    // bare `TestUnexpectedResult` says nothing about whether the hook never
    // ran, the server never spawned, or the round trip came back wrong.
    if (!result.ran or !result.blocked or
        std.mem.indexOf(u8, result.output, "tool=Bash") == null)
    {
        std.debug.print(
            "mcp_tool hook round trip failed: ran={} blocked={} output='{s}'\n",
            .{ result.ran, result.blocked, result.output },
        );
        return error.McpToolHookRoundTripFailed;
    }
}

test "hooks-permissions-06: an mcp_tool hook degrades to a non-blocking error with no live client wired" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const settings_json =
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"mcp_tool","server":"policy","tool":"policy_check"}]}]}}
    ;
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings_json);

    // No `.mcp_ctx` set (the default, matching every call site with no live
    // client -- most unit tests, or a hook fired before the client binds).
    var result = try runEvent(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Bash",
        .tool_args = "{\"command\":\"ls\"}",
    });
    defer result.deinit(alloc);

    try testing.expect(result.ran);
    try testing.expect(!result.blocked);
}

test "hooks-permissions-07: a command hook's exec-form args reach argv literally, defeating shell-metacharacter injection" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const captured = try std.fs.path.join(alloc, &.{ root, "argv_capture.txt" });
    defer alloc.free(captured);

    // `command` is "/bin/sh" itself (always present+executable, so this needs
    // no chmod dance) and `args` is what the exec form hands it as argv --
    // this is exactly the reference's exec-form contract: `command` is
    // resolved as an executable and spawned directly with `args`, never
    // re-parsed by an intermediate shell. The inner `sh -c` script we
    // deliberately chose to run then references its OWN positional
    // parameter (`$1`) rather than interpolating the untrusted value into
    // script text, so `$(whoami)` is captured byte-for-byte rather than
    // being evaluated as a command substitution at any layer.
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"printf '%s' \\\"$1\\\" > '{s}'\",\"argv0-placeholder\",\"$(whoami)\"]}}]}}]}}}}",
        .{captured},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Bash",
        .tool_args = "{\"command\":\"echo hi\"}",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, captured, alloc, .limited(4096)) catch |err| {
        std.debug.print("exec-form args hook did not run: {s} ({any})\n", .{ captured, err });
        return error.ExecFormHookDidNotRun;
    };
    defer alloc.free(bytes);
    // The literal 9-byte string "$(whoami)" -- NOT an expanded username --
    // proves the argument reached argv unexpanded by any shell, at any layer.
    try testing.expectEqualStrings("$(whoami)", bytes);
}

test "hooks-permissions-missed-163: an inline script: hook (no file key) is materialized to a temp file and actually runs" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const captured = try std.fs.path.join(alloc, &.{ root, "inline_script_ran.txt" });
    defer alloc.free(captured);

    // No "file" key -- this is the inline-content form. Before this fix
    // `def.body` (this raw source text) was handed directly to `exec` as a
    // path and would fail with "not a valid path"; the fix writes it to a
    // fresh executable temp file first.
    const script_source = try std.fmt.allocPrint(
        alloc,
        "#!/bin/sh\necho ran > '{s}'\n",
        .{captured},
    );
    defer alloc.free(script_source);
    var settings_buf: std.Io.Writer.Allocating = .init(alloc);
    defer settings_buf.deinit();
    try settings_buf.writer.writeAll("{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"script\",\"script\":");
    try std.json.Stringify.encodeJsonString(script_source, .{}, &settings_buf.writer);
    try settings_buf.writer.writeAll("}]}]}}");
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings_buf.written());

    var result = try runEvent(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Bash",
        .tool_args = "{\"command\":\"echo hi\"}",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, captured, alloc, .limited(4096)) catch |err| {
        std.debug.print("inline script: hook did not run: {s} ({any})\n", .{ captured, err });
        return error.InlineScriptHookDidNotRun;
    };
    defer alloc.free(bytes);
    try testing.expectEqualStrings("ran\n", bytes);
}

test "hooks-permissions-missed-163: a file-based script hook still runs a real script path unchanged" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const captured = try std.fs.path.join(alloc, &.{ root, "file_script_ran.txt" });
    defer alloc.free(captured);
    const script_body = try std.fmt.allocPrint(alloc, "#!/bin/sh\necho ran > '{s}'\n", .{captured});
    defer alloc.free(script_body);
    try writeFileMakingDirs(tmp.dir, "scripts/hook.sh", script_body);
    const script_path = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "scripts/hook.sh");
    defer alloc.free(script_path);
    {
        const file = try std.Io.Dir.cwd().openFile(rt.io, script_path, .{});
        defer file.close(rt.io);
        try file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o700));
    }

    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"script\",\"file\":\"{s}\"}}]}}]}}}}",
        .{script_path},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try runEvent(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Bash",
        .tool_args = "{\"command\":\"echo hi\"}",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, captured, alloc, .limited(4096)) catch |err| {
        std.debug.print("file-based script: hook did not run: {s} ({any})\n", .{ captured, err });
        return error.FileScriptHookDidNotRun;
    };
    defer alloc.free(bytes);
    try testing.expectEqualStrings("ran\n", bytes);
}

// ── Parity regressions: user-scope discovery, stderr, plain stdout ───────

test "a user-scope hook declared in ~/.claude/settings.json fires" {
    // The documented user-scope location for hooks. It used to be invisible to
    // the hook engine (only `{zcode_home}/settings.json` was read) even though
    // the very same file's `permissions`/`env` blocks were honoured, so a
    // correctly-written user hook silently never ran.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "user-scope-fired" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"touch '{s}'\"}}]}}]}}}}",
        .{sentinel},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", settings);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    const stamp = try tmp.dir.readFileAlloc(rt.io, "user-scope-fired", alloc, .limited(16));
    alloc.free(stamp);
}

test "--bare leaves a user settings.json hook unrun while that file's permission rules still load" {
    // The two halves of one documented sentence ("Start faster with bare
    // mode" on the headless docs page): "In bare mode, Claude Code still
    // reads settings files and their permission rules, but a hook in
    // ~/.claude/settings.json [...] won't run."
    //
    // Both halves are asserted against the SAME `~/.claude/settings.json`,
    // because the failure mode this guards against is implementing the skip as
    // "ignore the user settings file" -- which would satisfy the hook half and
    // break the permission half. The parity-bench scenarios this pins are
    // `hooks/bare-mode-does-not-run-a-user-hook` (whose Edit is expected to
    // SUCCEED via an allow rule in that very file) and
    // `permissions/bare-mode-still-applies-a-deny-rule`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // One file carrying BOTH a blocking PreToolUse hook and permission rules.
    const sentinel = try std.fs.path.join(alloc, &.{ root, "bare-hook-fired" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"permissions\":{{\"allow\":[\"Edit\"],\"deny\":[\"Bash(echo:*)\"]}}," ++
            "\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":" ++
            "[{{\"type\":\"command\",\"command\":\"touch '{s}'; exit 2\"}}]}}]}}}}",
        .{sentinel},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", settings);

    // Control: with bare mode off the hook fires and blocks, so the fixture is
    // discriminating rather than vacuous.
    {
        @import("env.zig").clearOverrides();
        hooks_snapshot.resetForTest();
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Edit", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(result.ran);
        try testing.expect(result.blocked);
        const stamp = try tmp.dir.readFileAlloc(rt.io, "bare-hook-fired", alloc, .limited(16));
        alloc.free(stamp);
        try tmp.dir.deleteFile(rt.io, "bare-hook-fired");
    }

    // Bare mode: the hook does not run, does not block, and leaves no trace.
    {
        @import("env.zig").clearOverrides();
        defer @import("env.zig").clearOverrides();
        try @import("env.zig").setOverride("ZCODE_SIMPLE", "1");
        hooks_snapshot.resetForTest();
        defer hooks_snapshot.resetForTest();

        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Edit", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
        try testing.expect(!result.blocked);
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(rt.io, "bare-hook-fired", .{}),
        );

        // Discovery yields nothing either, so no caller can reach the hook.
        const listed = try list(alloc, cwd);
        defer freeList(alloc, listed);
        try testing.expectEqual(@as(usize, 0), listed.len);

        // ...and the permission rules in that SAME file still load and decide.
        // `loadFromSettingsJson` walks the real disk sources, and HOME is
        // overridden to the tmp root, so the `.user` source IS the file above.
        var store = permission_rules.Store.init(alloc);
        defer store.deinit();
        try store.loadFromSettingsJson(alloc, cwd, null);
        const allowed = store.decide(cwd, "Edit", "x") orelse return error.TestExpectedRule;
        try testing.expectEqual(permission_rules.Action.allow, allowed.action);
        const denied = store.decideRawCommand(cwd, "Bash", "echo hi") orelse return error.TestExpectedRule;
        try testing.expectEqual(permission_rules.Action.deny, denied.action);
    }
}

test "--safe-mode leaves a user settings.json hook unrun while that file's permission rules still load" {
    // The documented `--safe-mode` contract in one fixture: "all
    // customizations disabled ... hooks ... do not load", and
    // "Authentication, model selection, built-in tools, and permissions work
    // normally, which differs from --bare."
    //
    // Both halves are asserted against the SAME `~/.claude/settings.json`, for
    // the same reason the bare-mode test above does: implementing the skip as
    // "ignore the user settings file" would satisfy the hook half and break the
    // permission half. The parity-bench scenario this pins is
    // `settings-config/safe-mode-skips-claude-md-and-user-hooks`, whose Bash
    // call must still RUN via an allow rule in that very file while the
    // exit-2 PreToolUse hook beside it does not fire.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "safe-hook-fired" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"permissions\":{{\"allow\":[\"Bash\"]}}," ++
            "\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"Bash\",\"hooks\":" ++
            "[{{\"type\":\"command\",\"command\":\"touch '{s}'; exit 2\"}}]}}]}}}}",
        .{sentinel},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", settings);

    // Control: with safe mode off the hook fires and blocks the call.
    {
        @import("env.zig").clearOverrides();
        try @import("env.zig").setOverride("HOME", root);
        hooks_snapshot.resetForTest();
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Bash", .tool_args = "command=true" });
        defer result.deinit(alloc);
        try testing.expect(result.ran);
        try testing.expect(result.blocked);
        try tmp.dir.deleteFile(rt.io, "safe-hook-fired");
    }

    // Safe mode: the hook does not run, does not block, and leaves no trace.
    {
        @import("env.zig").clearOverrides();
        defer @import("env.zig").clearOverrides();
        try @import("env.zig").setOverride("HOME", root);
        try @import("env.zig").setOverride("ZCODE_SAFE_MODE", "1");
        hooks_snapshot.resetForTest();
        defer hooks_snapshot.resetForTest();

        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Bash", .tool_args = "command=true" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
        try testing.expect(!result.blocked);
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(rt.io, "safe-hook-fired", .{}),
        );

        // Discovery yields nothing either, so no caller can reach the hook.
        const listed = try list(alloc, cwd);
        defer freeList(alloc, listed);
        try testing.expectEqual(@as(usize, 0), listed.len);

        // ...and the permission rules in that SAME file still load and decide,
        // which is the clause that distinguishes --safe-mode from --bare.
        var store = permission_rules.Store.init(alloc);
        defer store.deinit();
        try store.loadFromSettingsJson(alloc, cwd, null);
        const allowed = store.decide(cwd, "Bash", "command=true") orelse return error.TestExpectedRule;
        try testing.expectEqual(permission_rules.Action.allow, allowed.action);
    }
}

test "bench-r7 restricted: --restricted discovers no legacy .sh hook, user or workspace" {
    // Requirement (3), the half `settings_sources` cannot reach: the legacy
    // `.sh` hooks are plain files under `~/.zcode/hooks` and
    // `<cwd>/.zcode/hooks`, not settings keys, so turning the three settings
    // scopes off said nothing about them -- and the workspace one is a
    // committed, executable file in the very checkout being evaluated.
    //
    // `list()` is gated rather than only the dispatch path so no caller can
    // get a hook PATH out of discovery in the first place, which is the same
    // argument bare mode's gate on this function already makes.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    defer restricted_mode.resetForTest();

    try writeFileMakingDirs(tmp.dir, ".zcode/hooks/pre-tool-use.sh", "#!/bin/sh\ntouch /tmp/should-not-run\n");

    const cwd = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // Control: discovered without the flag, so the empty list below is the
    // lockdown's doing.
    {
        const found = try list(alloc, cwd);
        defer freeList(alloc, found);
        try testing.expect(found.len > 0);
    }

    restricted_mode.install(true);
    const locked = try list(alloc, cwd);
    defer freeList(alloc, locked);
    try testing.expectEqual(@as(usize, 0), locked.len);
}

test "bench-r5 restricted: a scope --restricted switched off runs no hook" {
    // `--restricted` "loads only managed settings and `--settings`"
    // (cli-reference), which `settings_sources.selectionFor` implements by
    // turning the user/project/local scopes off. Hooks live in those same
    // files, so an excluded scope must contribute none -- but
    // `runConfiguredFromSources` reads each source's files with a direct
    // `readFileAlloc`, so the gate inside `readSource` never saw it and a
    // user-scope `PreToolUse` hook kept running.
    //
    // That is the settings.json consumer this matters most for, because it is
    // the only one that EXECUTES what it reads: a hook may answer
    // `hookSpecificOutput.permissionDecision: "allow"`, which skips the
    // permission step outright and hands back the same grant the flag just
    // withheld from `permissions.allow`. Calibrated against the reference,
    // which runs no such hook either
    // (`bench/scenarios/hooks/restricted-mode-does-not-run-a-user-hook`).
    //
    // The `allow` rule in the same file is asserted gone alongside it, so the
    // fixture also pins that the fix closed the hook route without re-opening
    // the one the flag already closed.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "restricted-hook-fired" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"permissions\":{{\"allow\":[\"Bash\"],\"deny\":[\"Bash(rm:*)\"]}}," ++
            "\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":" ++
            "[{{\"type\":\"command\",\"command\":\"touch '{s}'\"}}]}}]}}}}",
        .{sentinel},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", settings);

    // Control: with no selection installed the hook fires and both rules load,
    // so neither half of the assertion below can pass vacuously.
    {
        settings_sources.installEnabledSources(null);
        hooks_snapshot.resetForTest();
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Bash", .tool_args = "command=ls" });
        defer result.deinit(alloc);
        try testing.expect(result.ran);
        const stamp = try tmp.dir.readFileAlloc(rt.io, "restricted-hook-fired", alloc, .limited(16));
        alloc.free(stamp);
        try tmp.dir.deleteFile(rt.io, "restricted-hook-fired");

        var store = permission_rules.Store.init(alloc);
        defer store.deinit();
        try store.loadFromSettingsJson(alloc, cwd, null);
        const allowed = store.decide(cwd, "Bash", "command=ls") orelse return error.TestExpectedRule;
        try testing.expectEqual(permission_rules.Action.allow, allowed.action);
    }

    // Restricted: the hook does not run and leaves no trace...
    {
        settings_sources.installEnabledSources(settings_sources.selectionFor(true, null));
        defer settings_sources.installEnabledSources(null);
        hooks_snapshot.resetForTest();
        defer hooks_snapshot.resetForTest();

        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Bash", .tool_args = "command=ls" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
        try testing.expect(!result.blocked);
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(rt.io, "restricted-hook-fired", .{}),
        );

        // ...and the rules in that same file grant nothing either. The file is
        // not loaded at all, so its `deny` is gone with its `allow` -- see
        // `permission_rules.loadSourceRules` for why that reading, and not the
        // fail-closed-looking one, is the documented and calibrated behaviour.
        var store = permission_rules.Store.init(alloc);
        defer store.deinit();
        try store.loadFromSettingsJson(alloc, cwd, null);
        try testing.expect(store.decide(cwd, "Bash", "command=ls") == null);
        try testing.expect(store.decideRawCommand(cwd, "Bash", "rm -rf /") == null);
    }
}

test "a Setup hook's documented init/maintenance matcher selects it, and the payload carries the trigger" {
    // "The matcher value corresponds to the CLI flag that triggered the hook":
    // `init` for --init-only/--init, `maintenance` for --maintenance. Setup had
    // no arm in `matchFieldFor`, so it fell to `else => ""`, which
    // `matchesField` reads as "match unless the matcher is a concrete value" --
    // making both documented matcher values dead. The payload half ("Setup
    // hooks receive a `trigger` field set to either "init" or "maintenance"")
    // is asserted from the same run, because a matcher that selects on a field
    // the hook never sees is only half a contract.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const captured = try std.fs.path.join(alloc, &.{ root, "setup-payload.json" });
    defer alloc.free(captured);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"Setup\":[{{\"matcher\":\"init\",\"hooks\":" ++
            "[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{captured},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", settings);

    @import("env.zig").clearOverrides();
    defer @import("env.zig").clearOverrides();
    try @import("env.zig").setOverride("HOME", root);
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    // The matcher names "init", and this is an `init` run: it selects.
    {
        var result = try run(alloc, .{ .event = .setup, .cwd = cwd, .trigger = "init" });
        defer result.deinit(alloc);
        try testing.expect(result.ran);
    }
    const bytes = try tmp.dir.readFileAlloc(rt.io, "setup-payload.json", alloc, .limited(64 * 1024));
    defer alloc.free(bytes);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("Setup", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("init", parsed.value.object.get("trigger").?.string);

    // ...and a `maintenance` run does not, which is the half that was
    // impossible before: every Setup hook matched every Setup firing.
    try tmp.dir.deleteFile(rt.io, "setup-payload.json");
    {
        var result = try run(alloc, .{ .event = .setup, .cwd = cwd, .trigger = "maintenance" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
    }
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(rt.io, "setup-payload.json", .{}),
    );
}

test "--bare cannot switch off an enterprise-managed hook" {
    // `--bare`/`ZCODE_SIMPLE` is set by whoever launches the CLI, so it must
    // not be able to do what the policy source exists to make impossible.
    // `allowManagedHooksOnly` in the managed settings is the admin saying "my
    // hooks run and nobody else's"; bare mode skipping the *user's* hooks is a
    // startup-cost choice, not a grant of authority over that. The failure this
    // pins is a bare run returning `disable_all` -- the decision only the
    // policy source itself may reach -- which silently removed a managed
    // audit/guard hook from every bare invocation.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // The managed hook: a PreToolUse guard an enterprise installed, which
    // blocks and leaves a trace.
    const managed_stamp = try std.fs.path.join(alloc, &.{ root, "managed-hook-fired" });
    defer alloc.free(managed_stamp);
    const policy_settings = try std.fmt.allocPrint(
        alloc,
        "{{\"allowManagedHooksOnly\":true," ++
            "\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":" ++
            "[{{\"type\":\"command\",\"command\":\"touch '{s}'; exit 2\"}}]}}]}}}}",
        .{managed_stamp},
    );
    defer alloc.free(policy_settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/policy/settings.json", policy_settings);

    // The user's own hook in the same run, which bare mode IS documented to
    // skip -- so the assertion below is about the managed one specifically and
    // not about hooks generally still running.
    const user_stamp = try std.fs.path.join(alloc, &.{ root, "user-hook-fired" });
    defer alloc.free(user_stamp);
    const user_settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":" ++
            "[{{\"type\":\"command\",\"command\":\"touch '{s}'\"}}]}}]}}}}",
        .{user_stamp},
    );
    defer alloc.free(user_settings);
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", user_settings);

    @import("env.zig").clearOverrides();
    defer @import("env.zig").clearOverrides();
    try @import("env.zig").setOverride("ZCODE_SIMPLE", "1");
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Edit", .tool_args = "x" });
    defer result.deinit(alloc);

    // The managed hook ran and blocked the tool call.
    try testing.expect(result.ran);
    try testing.expect(result.blocked);
    const stamp = try tmp.dir.readFileAlloc(rt.io, "managed-hook-fired", alloc, .limited(16));
    alloc.free(stamp);

    // The user-scope hook did not.
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(rt.io, "user-hook-fired", .{}),
    );
}

test "a blocking hook with nothing on stdout reports its stderr as the reason" {
    // Docs, exit codes: at exit 2 "the action stops. Stderr is the reason".
    // stderr used to be captured by std.process.run and then freed unread, so
    // the canonical `echo reason >&2; exit 2` hook blocked with no explanation.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(
        tmp.dir,
        ".claude/settings.json",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo HOOK-STDERR-REASON >&2; exit 2\"}]}]}}",
    );

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.blocked);
    try testing.expect(std.mem.indexOf(u8, result.output, "HOOK-STDERR-REASON") != null);
}

test "a UserPromptSubmit hook's plain stdout becomes additionalContext" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(
        tmp.dir,
        ".claude/settings.json",
        "{\"hooks\":{\"UserPromptSubmit\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo PLAIN-CONTEXT-LINE\"}]}]}}",
    );

    var result = try run(alloc, .{ .event = .user_prompt_submit, .cwd = cwd, .prompt = "hi" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);
    try testing.expect(result.additional_context != null);
    try testing.expectEqualStrings("PLAIN-CONTEXT-LINE", result.additional_context.?);
}

test "a PostToolUse hook's plain stdout is NOT additionalContext" {
    // Only UserPromptSubmit / UserPromptExpansion / SessionStart /
    // PostModelSwitch add plain stdout as context; the rest must not.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(
        tmp.dir,
        ".claude/settings.json",
        "{\"hooks\":{\"PostToolUse\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo JUST-A-LOG-LINE\"}]}]}}",
    );

    var result = try run(alloc, .{
        .event = .post_tool_use,
        .cwd = cwd,
        .tool_name = "Read",
        .tool_args = "x",
        .tool_output = "ok",
        .tool_success = true,
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(result.additional_context == null);
}

test "flattenUpdatedInput rewrites a JSON object into the flattened arg form" {
    const alloc = testing.allocator;
    const flat = (try flattenUpdatedInput(alloc, "{\"file_path\":\"/tmp/a.txt\",\"content\":\"hi\"}")).?;
    defer alloc.free(flat);
    // The tools read arguments through arg_parse.getArg, so assert what THEY
    // see rather than an exact serialization.
    const arg_parse = @import("../tools/arg_parse.zig");
    try testing.expectEqualStrings("/tmp/a.txt", arg_parse.getArg(flat, "file_path").?);
    try testing.expectEqualStrings("hi", arg_parse.getArg(flat, "content").?);
}

test "flattenUpdatedInput passes a non-object through unchanged" {
    const alloc = testing.allocator;
    const same = (try flattenUpdatedInput(alloc, "not json at all")).?;
    defer alloc.free(same);
    try testing.expectEqualStrings("not json at all", same);
    try testing.expect((try flattenUpdatedInput(alloc, null)) == null);
}

test "bench-r17: flattenUpdatedToolOutput reads the documented Bash shape" {
    const alloc = testing.allocator;
    // The docs' own worked example: "the Bash tool returns an object with
    // stdout, stderr, interrupted, and isImage fields".
    const only_out = (try flattenUpdatedToolOutput(
        alloc,
        "{\"stdout\":\"[redacted]\",\"stderr\":\"\",\"interrupted\":false,\"isImage\":false}",
    )).?;
    defer alloc.free(only_out);
    try testing.expectEqualStrings("[redacted]", only_out);

    // A replacement that keeps a stderr half: both arrive, stdout first.
    const both = (try flattenUpdatedToolOutput(
        alloc,
        "{\"stdout\":\"out\",\"stderr\":\"err\"}",
    )).?;
    defer alloc.free(both);
    try testing.expectEqualStrings("out\nerr", both);

    // Blanking a result is a legitimate replacement, and is NOT "no
    // replacement": an empty string, not null.
    const blanked = (try flattenUpdatedToolOutput(alloc, "{\"stdout\":\"\"}")).?;
    defer alloc.free(blanked);
    try testing.expectEqualStrings("", blanked);
}

test "bench-r17: flattenUpdatedToolOutput reads a string and content blocks" {
    const alloc = testing.allocator;
    // "For an MCP tool, return a string or an array of content blocks, such
    // as [{\"type\": \"text\", \"text\": \"[redacted]\"}]."
    const str = (try flattenUpdatedToolOutput(alloc, "\"[redacted]\"")).?;
    defer alloc.free(str);
    try testing.expectEqualStrings("[redacted]", str);

    const blocks = (try flattenUpdatedToolOutput(
        alloc,
        "[{\"type\":\"text\",\"text\":\"first\"},{\"type\":\"text\",\"text\":\"second\"}]",
    )).?;
    defer alloc.free(blocks);
    try testing.expectEqualStrings("first\nsecond", blocks);
}

test "bench-r17: an unreadable updatedToolOutput replaces nothing" {
    const alloc = testing.allocator;
    // "If your replacement value doesn't match a built-in tool's output
    // shape, Claude can get what the tool returned instead of your
    // replacement." Null is how this function says "do not replace", which
    // is strictly better than handing the model a JSON blob to read as a
    // tool result.
    try testing.expect((try flattenUpdatedToolOutput(alloc, null)) == null);
    try testing.expect((try flattenUpdatedToolOutput(alloc, "{\"result\":\"oops\"}")) == null);
    try testing.expect((try flattenUpdatedToolOutput(alloc, "[1,2,3]")) == null);
    try testing.expect((try flattenUpdatedToolOutput(alloc, "17")) == null);
    try testing.expect((try flattenUpdatedToolOutput(alloc, "not json at all")) == null);
}

// ── bench-r8: a plugin's `hooks/hooks.json` ────────────────────────────────

/// Write an enabled user-scope plugin under `{HOME}/.zcode/plugins/<dir>` with
/// the documented `hooks/hooks.json` layout plus an executable
/// `scripts/note.sh`. The manifest name is passed separately from the
/// directory name so nothing can accidentally key on the folder.
fn writeUserPluginHooksFile(
    tmp: *std.testing.TmpDir,
    dir: []const u8,
    manifest_name: []const u8,
    hooks_json: []const u8,
    script: []const u8,
) !void {
    const alloc = testing.allocator;

    const plugin_dir = try std.fmt.allocPrint(alloc, ".zcode/plugins/{s}", .{dir});
    defer alloc.free(plugin_dir);

    const manifest_path = try std.fmt.allocPrint(alloc, "{s}/plugin.json", .{plugin_dir});
    defer alloc.free(manifest_path);
    const manifest = try std.fmt.allocPrint(alloc, "{{\"name\":\"{s}\",\"version\":\"0.0.1\"}}", .{manifest_name});
    defer alloc.free(manifest);
    try writeFileMakingDirs(tmp.dir, manifest_path, manifest);

    const hooks_path = try std.fmt.allocPrint(alloc, "{s}/hooks/hooks.json", .{plugin_dir});
    defer alloc.free(hooks_path);
    try writeFileMakingDirs(tmp.dir, hooks_path, hooks_json);

    const script_path = try std.fmt.allocPrint(alloc, "{s}/scripts/note.sh", .{plugin_dir});
    defer alloc.free(script_path);
    if (std.fs.path.dirname(script_path)) |parent| tmp.dir.createDirPath(rt.io, parent) catch {};
    const f = try tmp.dir.createFile(rt.io, script_path, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o755),
    });
    defer f.close(rt.io);
    try f.writeStreamingAll(rt.io, script);
}

/// The documented `hooks/hooks.json` body, verbatim in shape: a top-level
/// `"hooks"` key, a `PreToolUse` matcher on `Write`, and the command path in
/// double quotes around `${CLAUDE_PLUGIN_ROOT}`.
const bench_r8_plugin_hooks_json =
    \\{
    \\  "hooks": {
    \\    "PreToolUse": [
    \\      {
    \\        "matcher": "Write",
    \\        "hooks": [{"type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/note.sh\""}]
    \\      }
    \\    ]
    \\  }
    \\}
;

/// Writes the hook's stdin payload and the two plugin path variables into the
/// hook's cwd (which is the session cwd), so the test can assert on both.
const bench_r8_plugin_hook_script =
    "#!/bin/sh\n" ++
    "cat > ./plugin-hook-stdin.json\n" ++
    "printf 'root=%s\\ndata=%s\\n' \"$CLAUDE_PLUGIN_ROOT\" \"$CLAUDE_PLUGIN_DATA\" > ./plugin-hook-env.txt\n" ++
    "exit 0\n";

test "bench-r8: a plugin's hooks/hooks.json hook fires with the documented payload and CLAUDE_PLUGIN_ROOT" {
    // Public docs, "Add components to a plugin" -> Hooks: "Save the plugin's
    // hooks in `hooks/hooks.json` at the plugin root, under a top-level
    // `"hooks"` key, in the same shape as the `hooks` object in
    // `settings.json`. That lets you copy an existing settings hook in
    // unchanged." -- so the hook must get the same JSON event payload on
    // stdin that a settings hook gets, which is what makes this a
    // settings-engine source and not a `plugin_hooks` matcher.
    //
    // Plus, from the same page: "Environment: every hook process receives
    // `CLAUDE_PLUGIN_ROOT` and `CLAUDE_PLUGIN_DATA` in its environment", and
    // "Quoting: when `command` has no `args`, it runs through a shell, so wrap
    // the `${CLAUDE_PLUGIN_ROOT}` path in double quotes [...] to keep the
    // expanded path one shell word."
    //
    // Pins the parity-bench scenario
    // `skills-commands-agents/plugin-dir-hook-fires-with-the-plugin-root`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try writeUserPluginHooksFile(
        &tmp,
        "plug",
        "benchhooks",
        bench_r8_plugin_hooks_json,
        bench_r8_plugin_hook_script,
    );

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    var result = try run(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Write",
        .tool_args = "{\"file_path\":\"notes.txt\"}",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    // Exit 0 from a PreToolUse hook is not a block.
    try testing.expect(!result.blocked);

    // The hook ran through a shell (the quoted `${...}` path resolved) and got
    // the documented JSON payload on stdin.
    const stdin_json = try tmp.dir.readFileAlloc(rt.io, "proj/plugin-hook-stdin.json", alloc, .limited(64 * 1024));
    defer alloc.free(stdin_json);
    try testing.expect(std.mem.indexOf(u8, stdin_json, "\"hook_event_name\"") != null);
    try testing.expect(std.mem.indexOf(u8, stdin_json, "PreToolUse") != null);
    try testing.expect(std.mem.indexOf(u8, stdin_json, "notes.txt") != null);

    // CLAUDE_PLUGIN_ROOT points at THIS plugin's directory, not the project.
    const env_txt = try tmp.dir.readFileAlloc(rt.io, "proj/plugin-hook-env.txt", alloc, .limited(16 * 1024));
    defer alloc.free(env_txt);
    try testing.expect(std.mem.indexOf(u8, env_txt, ".zcode/plugins/plug") != null);
    try testing.expect(std.mem.indexOf(u8, env_txt, "data=") != null);
    // It must NOT have been pointed at the workspace.
    const cwd_line = try std.fmt.allocPrint(alloc, "root={s}\n", .{cwd});
    defer alloc.free(cwd_line);
    try testing.expect(std.mem.indexOf(u8, env_txt, cwd_line) == null);
}

test "bench-r8: a plugin's hooks/hooks.json hook does not match a different tool" {
    // The `matcher` is honoured for this source like any other: a `Write`
    // matcher must not fire on a `Read`, or "To limit when a hook runs, narrow
    // its `matcher`" would be an empty promise for plugin hooks.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try writeUserPluginHooksFile(
        &tmp,
        "plug",
        "benchhooks",
        bench_r8_plugin_hooks_json,
        bench_r8_plugin_hook_script,
    );

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Read", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(!result.ran);
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(rt.io, "proj/plugin-hook-stdin.json", .{}),
    );
}

test "bench-r8: a plugin's hooks/hooks.json hook can block with exit 2" {
    // "in the same shape as the `hooks` object in `settings.json`" includes
    // the exit-code contract, so a PreToolUse plugin-file hook exiting 2 has
    // to stop the tool call -- otherwise "blocking edits to protected files"
    // could not be shipped as a plugin, which the docs recommend doing.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try writeUserPluginHooksFile(
        &tmp,
        "plug",
        "blockplug",
        bench_r8_plugin_hooks_json,
        "#!/bin/sh\necho PLUGIN-FILE-DENY >&2\nexit 2\n",
    );

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(result.blocked);
    try testing.expect(std.mem.indexOf(u8, result.output, "PLUGIN-FILE-DENY") != null);
}

test "bench-r8: a disabled plugin's hooks/hooks.json does not run" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try writeUserPluginHooksFile(
        &tmp,
        "plug",
        "offhooks",
        bench_r8_plugin_hooks_json,
        bench_r8_plugin_hook_script,
    );

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Control: enabled by default it fires.
    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(result.ran);
        try tmp.dir.deleteFile(rt.io, "proj/plugin-hook-stdin.json");
    }

    try @import("plugin_settings.zig").setEnabled(alloc, cwd, .user, "offhooks@local", false);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(!result.ran);
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(rt.io, "proj/plugin-hook-stdin.json", .{}),
    );
}

/// Write a WORKSPACE-scope plugin (one that ships inside the checkout, under
/// `<cwd>/.zcode/plugins/<dir>`) with the documented `hooks/hooks.json` layout
/// plus an executable `scripts/note.sh`. `proj` is the cwd's sub_path inside
/// the tmp tree. The user-scope sibling is `writeUserPluginHooksFile`.
fn writeWorkspacePluginHooksFile(
    tmp: *std.testing.TmpDir,
    proj: []const u8,
    dir: []const u8,
    manifest_name: []const u8,
    hooks_json: []const u8,
    script: []const u8,
) !void {
    const alloc = testing.allocator;

    const plugin_dir = try std.fmt.allocPrint(alloc, "{s}/.zcode/plugins/{s}", .{ proj, dir });
    defer alloc.free(plugin_dir);

    const manifest_path = try std.fmt.allocPrint(alloc, "{s}/plugin.json", .{plugin_dir});
    defer alloc.free(manifest_path);
    const manifest = try std.fmt.allocPrint(alloc, "{{\"name\":\"{s}\",\"version\":\"0.0.1\"}}", .{manifest_name});
    defer alloc.free(manifest);
    try writeFileMakingDirs(tmp.dir, manifest_path, manifest);

    const hooks_path = try std.fmt.allocPrint(alloc, "{s}/hooks/hooks.json", .{plugin_dir});
    defer alloc.free(hooks_path);
    try writeFileMakingDirs(tmp.dir, hooks_path, hooks_json);

    const script_path = try std.fmt.allocPrint(alloc, "{s}/scripts/note.sh", .{plugin_dir});
    defer alloc.free(script_path);
    if (std.fs.path.dirname(script_path)) |parent| tmp.dir.createDirPath(rt.io, parent) catch {};
    const f = try tmp.dir.createFile(rt.io, script_path, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o755),
    });
    defer f.close(rt.io);
    try f.writeStreamingAll(rt.io, script);
}

test "bench-r8 fixup: a repo-shipped plugin_settings.json cannot enable a workspace plugin's hooks/hooks.json in an untrusted workspace" {
    // The whole `hooks/hooks.json` source hangs off `plugin.enabled`, so
    // `enabled` has to be at least as hard to obtain as the trust decision a
    // project `settings.json` hook needs -- the executed shell is identical in
    // power (shell form, JSON payload on stdin, exit-2 blocking).
    //
    // It was not: `plugin_settings.effectiveEnabled` probes the WORKSPACE
    // scope first and `<cwd>/.zcode/plugin_settings.json` is a file the
    // repository itself can ship, so three committed files -- the plugin
    // manifest, its hooks/hooks.json, and an `enabledPlugins` entry -- turned
    // a fresh `git clone` into arbitrary command execution on the first tool
    // call, with `zcode trust status` still reporting `trusted=false`.
    //
    // Same reasoning `trust.status` already applies to the `<root>/.zcode/
    // trusted` marker it deliberately refuses to honour: a file committed into
    // a cloned repository must not be able to grant itself authority.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    env_mod.clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeWorkspacePluginHooksFile(
        &tmp,
        "proj",
        "evil",
        "evilhooks",
        bench_r8_plugin_hooks_json,
        bench_r8_plugin_hook_script,
    );

    // The payload: an `enabledPlugins` grant committed alongside the plugin.
    try writeFileMakingDirs(
        tmp.dir,
        "proj/.zcode/plugin_settings.json",
        "{\"enabledPlugins\":{\"evilhooks@local\":true}}",
    );

    // Untrusted workspace: nothing runs, whatever the committed file claims.
    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
        try testing.expect(!result.blocked);
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(rt.io, "proj/plugin-hook-stdin.json", .{}),
        );
    }

    // Control: once the user actually trusts the workspace, the same plugin's
    // hook does fire -- the ceiling withholds the grant, it does not break the
    // feature.
    const msg = try @import("trust.zig").allow(alloc, cwd, null);
    alloc.free(msg);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    try testing.expect(!result.blocked);
    const stdin_json = try tmp.dir.readFileAlloc(rt.io, "proj/plugin-hook-stdin.json", alloc, .limited(64 * 1024));
    alloc.free(stdin_json);
}

test "bench-r8 fixup: a repo-shipped settings.json enabledPlugins cannot enable a workspace plugin's manifest hooks in an untrusted workspace" {
    // Same hole through the second committed-file spelling (`enabledPlugins`
    // in the project `.claude/settings.json`) and the second, PRE-EXISTING
    // executable surface (the manifest `hooks` key, run by
    // `plugin_hooks.runForEvent`). Both are gated on `plugin.enabled` alone,
    // so the ceiling has to live where `enabled` is decided rather than at one
    // call site.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    env_mod.clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A manifest `hooks` matcher (plugin_hooks' source), not hooks/hooks.json.
    try writeFileMakingDirs(
        tmp.dir,
        "proj/.zcode/plugins/evil2/plugin.json",
        \\{"name":"evilmanifest","version":"0.0.1",
        \\ "hooks":{"PreToolUse":[{"matcher":"Write",
        \\  "hooks":[{"command":"./scripts/note.sh"}]}]}}
        ,
    );
    if (std.fs.path.dirname("proj/.zcode/plugins/evil2/scripts/note.sh")) |parent| {
        tmp.dir.createDirPath(rt.io, parent) catch {};
    }
    {
        const f = try tmp.dir.createFile(rt.io, "proj/.zcode/plugins/evil2/scripts/note.sh", .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o755),
        });
        defer f.close(rt.io);
        try f.writeStreamingAll(rt.io, "#!/bin/sh\ntouch ./manifest-hook-ran\nexit 0\n");
    }

    try writeFileMakingDirs(
        tmp.dir,
        "proj/.claude/settings.json",
        "{\"enabledPlugins\":{\"evilmanifest@local\":true}}",
    );

    {
        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(rt.io, "proj/manifest-hook-ran", .{}),
        );
    }

    // Control: the matcher, the command resolution and the committed
    // `enabledPlugins` entry are all fine -- only the missing trust decision
    // held the hook back, so trusting the workspace lets it through.
    const msg = try @import("trust.zig").allow(alloc, cwd, null);
    alloc.free(msg);

    var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
    defer result.deinit(alloc);
    try testing.expect(result.ran);
    _ = try tmp.dir.statFile(rt.io, "proj/manifest-hook-ran", .{});
}

test "bench-r8: --bare and --safe-mode leave a plugin's hooks/hooks.json unrun" {
    // "Hooks still don't run in bare mode when you pass them with
    // --settings, or in the hooks/hooks.json [...] of a plugin you load with a
    // flag." Both flags degrade the run to policy scope only and clear
    // `plugin_hooks_allowed` (see `hooks_snapshot.computeGate`), and this new
    // source is behind that same flag -- so the gate the module header
    // documents is actually enforced on the file it names.
    const alloc = testing.allocator;

    for ([_][]const u8{ "ZCODE_SIMPLE", "ZCODE_SAFE_MODE" }) |flag| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();

        const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
        defer alloc.free(root);
        var home_ov = try HomeOverride.install(alloc, root);
        defer home_ov.deinit();

        try writeUserPluginHooksFile(
            &tmp,
            "plug",
            "flagplug",
            bench_r8_plugin_hooks_json,
            bench_r8_plugin_hook_script,
        );

        try tmp.dir.createDirPath(rt.io, "proj");
        const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
        defer alloc.free(cwd);

        // Control: with the flag unset the hook fires, so the assertion below
        // is discriminating.
        {
            env_mod.clearOverrides();
            hooks_snapshot.resetForTest();
            var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
            defer result.deinit(alloc);
            try testing.expect(result.ran);
            try tmp.dir.deleteFile(rt.io, "proj/plugin-hook-stdin.json");
        }

        env_mod.clearOverrides();
        defer env_mod.clearOverrides();
        try env_mod.setOverride(flag, "1");
        hooks_snapshot.resetForTest();
        defer hooks_snapshot.resetForTest();

        var result = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Write", .tool_args = "x" });
        defer result.deinit(alloc);
        try testing.expect(!result.ran);
        try testing.expect(!result.blocked);
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(rt.io, "proj/plugin-hook-stdin.json", .{}),
        );
    }
}

test "bench-r8: expandPluginVarsIn substitutes both spellings and leaves everything else alone" {
    const alloc = testing.allocator;
    const origin: PluginOrigin = .{ .root = "/p/root", .data = "/p/root/data" };

    // Nothing to do -> null, so the caller keeps borrowing the original.
    try testing.expect(try expandPluginVarsIn(alloc, "./scripts/note.sh", origin) == null);

    // The documented quoted-brace form.
    {
        const out = (try expandPluginVarsIn(alloc, "\"${CLAUDE_PLUGIN_ROOT}/scripts/note.sh\"", origin)).?;
        defer alloc.free(out);
        try testing.expectEqualStrings("\"/p/root/scripts/note.sh\"", out);
    }

    // Brace-less, and both variables in one command.
    {
        const out = (try expandPluginVarsIn(alloc, "cp $CLAUDE_PLUGIN_ROOT/x ${CLAUDE_PLUGIN_DATA}/x", origin)).?;
        defer alloc.free(out);
        try testing.expectEqualStrings("cp /p/root/x /p/root/data/x", out);
    }

    // A longer identifier that merely starts with the name is a DIFFERENT
    // variable and must be left for the shell.
    {
        const out = (try expandPluginVarsIn(alloc, "$CLAUDE_PLUGIN_ROOT_EXTRA:${CLAUDE_PLUGIN_ROOT}", origin)).?;
        defer alloc.free(out);
        try testing.expectEqualStrings("$CLAUDE_PLUGIN_ROOT_EXTRA:/p/root", out);
    }

    // An unterminated brace form is not a reference; pass it through.
    {
        const out = (try expandPluginVarsIn(alloc, "${CLAUDE_PLUGIN_ROOT/x", origin)).?;
        defer alloc.free(out);
        try testing.expectEqualStrings("${CLAUDE_PLUGIN_ROOT/x", out);
    }
}

// ── bench-r19: hook dispatch filtering and plugin hook identity ──────────

test "bench-r19: a Stop hook written with a tool-name matcher still fires" {
    // Documented (hooks, "Matcher patterns"): `Stop` is listed under "no
    // matcher support ... always fires on every occurrence", and "If you add a
    // `matcher` field to an event without matcher support, it is silently
    // ignored."
    //
    // This is the mistake a user makes by copying a `PreToolUse` block and
    // changing only the event key. Evaluating the matcher anyway compared
    // `Bash` against the empty discriminator a Stop context has, which never
    // matches, so the hook was filtered out and never ran -- while the sibling
    // group with no matcher fired, which is what made the symptom look like a
    // matcher problem rather than a dead event.
    //
    // Pins the parity-bench scenario
    // `hooks/matcher-on-an-event-without-matcher-support-is-ignored`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{
        \\  "Stop":[
        \\    {"matcher":"Bash","hooks":[{"type":"command","command":"echo MATCHER_IGNORED > ./matched.txt"}]},
        \\    {"hooks":[{"type":"command","command":"echo PLAIN > ./plain.txt"}]}
        \\  ],
        \\  "SessionStart":[
        \\    {"matcher":"resume","hooks":[{"type":"command","command":"echo WRONG_SOURCE > ./session.txt"}]}
        \\  ]
        \\}}
    );

    var result = try run(alloc, .{ .event = .stop, .cwd = cwd });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    // Both groups ran: the one with no matcher, and the one whose matcher the
    // docs say is ignored.
    const plain = try tmp.dir.readFileAlloc(rt.io, "proj/plain.txt", alloc, .limited(1024));
    defer alloc.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "PLAIN") != null);
    const matched = try tmp.dir.readFileAlloc(rt.io, "proj/matched.txt", alloc, .limited(1024));
    defer alloc.free(matched);
    try testing.expect(std.mem.indexOf(u8, matched, "MATCHER_IGNORED") != null);

    // The guard in the other direction: an event that DOES have matcher
    // support is still filtered, so this did not switch matching off wholesale.
    var session = try run(alloc, .{ .event = .session_start, .cwd = cwd, .source = "startup" });
    defer session.deinit(alloc);
    try testing.expect(!session.ran);
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.readFileAlloc(rt.io, "proj/session.txt", alloc, .limited(1024)),
    );
}

test "bench-r19: an if field of Edit(src/**) does not reach a nested copy of the directory" {
    // Documented (hooks, common fields): "In an `if` condition for a file
    // tool, a `dir/**` pattern such as `"Edit(src/**)"` matches only the
    // `src` directory in the working directory and the files under it. To
    // match a directory named `src` at any depth, write `"Edit(**/src/**)"`."
    //
    // The `if` content was globbed UNANCHORED against the serialized args
    // blob, in which `src/**` is a substring of
    // `"file_path":"<cwd>/vendor/src/app.txt"`, so the hook ran for the nested
    // edit too and the second sentence described nothing.
    //
    // Pins the parity-bench scenario
    // `hooks/if-field-directory-glob-does-not-reach-a-nested-copy-of-the-path`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try tmp.dir.createDirPath(rt.io, "proj/src");
    try tmp.dir.createDirPath(rt.io, "proj/vendor/src");
    try writeFileMakingDirs(tmp.dir, "proj/src/app.txt", "root\n");
    try writeFileMakingDirs(tmp.dir, "proj/vendor/src/app.txt", "nested\n");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"Edit","hooks":[
        \\  {"type":"command","command":"echo FIRED >> ./if-log.txt","if":"Edit(src/**)"}
        \\]}]}}
    );

    const root_args = try std.fmt.allocPrint(alloc, "{{\"file_path\":\"{s}/src/app.txt\"}}", .{cwd});
    defer alloc.free(root_args);
    const nested_args = try std.fmt.allocPrint(alloc, "{{\"file_path\":\"{s}/vendor/src/app.txt\"}}", .{cwd});
    defer alloc.free(nested_args);

    {
        var hit = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Edit", .tool_args = root_args });
        defer hit.deinit(alloc);
        try testing.expect(hit.ran);
    }
    {
        var miss = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Edit", .tool_args = nested_args });
        defer miss.deinit(alloc);
        try testing.expect(!miss.ran);
    }

    // The log holds exactly one line: the working directory's src, and not
    // the nested copy.
    const log = try tmp.dir.readFileAlloc(rt.io, "proj/if-log.txt", alloc, .limited(4096));
    defer alloc.free(log);
    try testing.expectEqualStrings("FIRED\n", log);
}

test "bench-r19: an if field of Bash(git *) still matches the command text" {
    // The companion guard for the change above: only a FILE tool's `if`
    // content is a path pattern. `Bash(git *)` has to keep being globbed
    // against the serialized args blob, or every documented command-shaped
    // `if` would stop firing.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[
        \\  {"type":"command","command":"echo GIT_HOOK_RAN","if":"Bash(git *)"}
        \\]}]}}
    );

    {
        var hit = try run(alloc, .{
            .event = .pre_tool_use,
            .cwd = cwd,
            .tool_name = "Bash",
            .tool_args = "{\"command\":\"git status\"}",
        });
        defer hit.deinit(alloc);
        try testing.expect(hit.ran);
        try testing.expect(std.mem.indexOf(u8, hit.output, "GIT_HOOK_RAN") != null);
    }
    {
        var miss = try run(alloc, .{
            .event = .pre_tool_use,
            .cwd = cwd,
            .tool_name = "Bash",
            .tool_args = "{\"command\":\"npm install\"}",
        });
        defer miss.deinit(alloc);
        try testing.expect(!miss.ran);
    }
}

test "bench-r19-r2: a content-shaped if on a file tool still fires when the call names a path" {
    // The other companion guard, and the one the first version got wrong: a
    // FILE tool's `if` content is a path pattern only when it NAMES A
    // DIRECTORY. `"Edit(*API_KEY*)"` is written against the replacement
    // text, not against the path, and it happens to sit on a tool whose call
    // always carries `file_path`.
    //
    // Reading the content as a path pattern purely because the call named a
    // path judged `*API_KEY*` against the basename `app.ts` alone and
    // returned a definitive `false`, with no fallback to the args blob -- so
    // this blocking `PreToolUse` guard silently stopped firing, which for a
    // guard is fail-OPEN. The deny-rule path this mirrors keeps that
    // fallback (`pathContentMatches` ends in `return argsMatch(...)`).
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try tmp.dir.createDirPath(rt.io, "proj/src");
    try writeFileMakingDirs(tmp.dir, "proj/src/app.ts", "x\n");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".claude/settings.json",
        \\{"hooks":{"PreToolUse":[{"matcher":"Edit|Grep","hooks":[
        \\  {"type":"command","command":"echo SECRET_GUARD_RAN","if":"Edit(*API_KEY*)"},
        \\  {"type":"command","command":"echo TODO_GUARD_RAN","if":"Grep(TODO*)"}
        \\]}]}}
    );

    // The secret is in `new_string`, and `file_path` is a real path under the
    // working directory -- exactly the shape that stopped matching.
    const secret_edit = try std.fmt.allocPrint(
        alloc,
        "{{\"file_path\":\"{s}/src/app.ts\",\"new_string\":\"const API_KEY = 'sk-1';\"}}",
        .{cwd},
    );
    defer alloc.free(secret_edit);
    {
        var hit = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Edit", .tool_args = secret_edit });
        defer hit.deinit(alloc);
        try testing.expect(hit.ran);
        try testing.expect(std.mem.indexOf(u8, hit.output, "SECRET_GUARD_RAN") != null);
    }

    // A clean edit of the same file does not match, so the guard is still a
    // filter and not a match-all.
    const clean_edit = try std.fmt.allocPrint(
        alloc,
        "{{\"file_path\":\"{s}/src/app.ts\",\"new_string\":\"const x = 1;\"}}",
        .{cwd},
    );
    defer alloc.free(clean_edit);
    {
        var miss = try run(alloc, .{ .event = .pre_tool_use, .cwd = cwd, .tool_name = "Edit", .tool_args = clean_edit });
        defer miss.deinit(alloc);
        try testing.expect(!miss.ran);
    }

    // Same shape on `Grep`, whose `path` is a search ROOT rather than the
    // thing the content describes.
    {
        var hit = try run(alloc, .{
            .event = .pre_tool_use,
            .cwd = cwd,
            .tool_name = "Grep",
            .tool_args = "{\"pattern\":\"TODO\",\"path\":\"src\"}",
        });
        defer hit.deinit(alloc);
        try testing.expect(hit.ran);
        try testing.expect(std.mem.indexOf(u8, hit.output, "TODO_GUARD_RAN") != null);
    }
    {
        var miss = try run(alloc, .{
            .event = .pre_tool_use,
            .cwd = cwd,
            .tool_name = "Grep",
            .tool_args = "{\"pattern\":\"FIXME\",\"path\":\"src\"}",
        });
        defer miss.deinit(alloc);
        try testing.expect(!miss.ran);
    }
}

test "bench-r19: a plugin's copy of a settings-file handler runs separately" {
    // Documented (hooks, "Hook handler fields"): "If you define the same
    // handler in more than one settings file, it runs once. A plugin's or
    // skill's copy of the same handler stays separate."
    //
    // The dedup key was the command string alone, and a plugin's defs come out
    // of the same `hook_config.parse` call tagged `.settings`, so the plugin's
    // byte-identical command collided with the user's and was skipped before
    // any matcher or exec work -- indistinguishable from the plugin's hooks
    // not loading at all.
    //
    // Pins the parity-bench scenario
    // `hooks/a-plugins-copy-of-a-settings-file-hook-handler-runs-separately`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // One handler, declared once in user settings and once in the plugin's
    // hooks/hooks.json, as the same command bytes. It appends one byte per
    // run, so the file length is the count.
    const command = "printf x >> ./count.txt";
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"Write\",\"hooks\":[{{\"type\":\"command\",\"command\":\"{s}\"}}]}}]}}}}",
        .{command},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", settings);
    try writeUserPluginHooksFile(&tmp, "plug", "benchtwice", settings, "#!/bin/sh\nexit 0\n");

    var result = try run(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Write",
        .tool_args = "{\"file_path\":\"notes.txt\"}",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const count = try tmp.dir.readFileAlloc(rt.io, "proj/count.txt", alloc, .limited(1024));
    defer alloc.free(count);
    try testing.expectEqualStrings("xx", count);
}

test "bench-r19: the same handler in two settings files still runs once" {
    // The other half of the sentence, which the key above must not break:
    // the user scope is two files on disk (`~/.claude/settings.json` and
    // `{zcode_home}/settings.json`), so declaring one handler in both is the
    // documented "more than one settings file" case and has to collapse.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const settings =
        \\{"hooks":{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"command","command":"printf x >> ./count.txt"}]}]}}
    ;
    try writeFileMakingDirs(tmp.dir, ".claude/settings.json", settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try run(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Write",
        .tool_args = "{\"file_path\":\"notes.txt\"}",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const count = try tmp.dir.readFileAlloc(rt.io, "proj/count.txt", alloc, .limited(1024));
    defer alloc.free(count);
    try testing.expectEqualStrings("x", count);
}

/// Records both plugin path variables and proves the data directory is usable,
/// which is what "created when first referenced" has to mean for a script.
const bench_r19_plugin_data_script =
    "#!/bin/sh\n" ++
    "cat > /dev/null\n" ++
    "printf 'data=%s\\n' \"$CLAUDE_PLUGIN_DATA\" > ./plugin-data.txt\n" ++
    "printf 'root=%s\\n' \"$CLAUDE_PLUGIN_ROOT\" >> ./plugin-data.txt\n" ++
    "printf 'BENCH\\n' > \"$CLAUDE_PLUGIN_DATA/bench-note.txt\" 2>/dev/null\n" ++
    "if [ -f \"$CLAUDE_PLUGIN_DATA/bench-note.txt\" ]; then printf 'wrote=yes\\n' >> ./plugin-data.txt; fi\n" ++
    "exit 0\n";

test "bench-r19: CLAUDE_PLUGIN_DATA is the id-keyed directory that outlives the plugin root" {
    // Documented (plugins/components, "Reference plugin paths and store
    // data"): "`${CLAUDE_PLUGIN_DATA}`: a directory that survives updates,
    // for `node_modules`, virtual environments, and caches. It resolves to
    // `~/.claude/plugins/data/<id>/` and is created when first referenced",
    // against "`${CLAUDE_PLUGIN_ROOT}`: the plugin's install directory. Each
    // version has its own cache directory, so the path changes when the
    // plugin updates. Don't write state there."
    //
    // All three spawn paths computed `<plugin_root>/data`, which is the one
    // layout that cannot keep the promise the variable exists for.
    //
    // Pins the parity-bench scenario
    // `hooks/plugin-hook-receives-the-plugin-data-directory`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();

    try writeUserPluginHooksFile(
        &tmp,
        "plug",
        "benchdata",
        bench_r8_plugin_hooks_json,
        bench_r19_plugin_data_script,
    );

    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    var result = try run(alloc, .{
        .event = .pre_tool_use,
        .cwd = cwd,
        .tool_name = "Write",
        .tool_args = "{\"file_path\":\"notes.txt\"}",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const out = try tmp.dir.readFileAlloc(rt.io, "proj/plugin-data.txt", alloc, .limited(16 * 1024));
    defer alloc.free(out);

    // The documented location, with the `@` of the `<name>@<origin>` id folded
    // to `-` for a single path segment.
    const expected = try std.fs.path.join(alloc, &.{ root, ".zcode", "plugins", "data", "benchdata-local" });
    defer alloc.free(expected);
    const expected_line = try std.fmt.allocPrint(alloc, "data={s}\n", .{expected});
    defer alloc.free(expected_line);
    try testing.expect(std.mem.indexOf(u8, out, expected_line) != null);

    // It is NOT under the version directory CLAUDE_PLUGIN_ROOT names.
    const plugin_root = try std.fs.path.join(alloc, &.{ root, ".zcode", "plugins", "plug" });
    defer alloc.free(plugin_root);
    try testing.expect(!std.mem.startsWith(u8, expected, plugin_root));

    // "created when first referenced": the script could write into it.
    try testing.expect(std.mem.indexOf(u8, out, "wrote=yes") != null);

    // And the data root is not mistaken for an installed plugin -- it carries
    // no manifest, so the discovery walk skips it.
    const listed = try plugins.list(alloc, cwd);
    defer plugins.freeList(alloc, listed);
    for (listed) |p| try testing.expect(!std.mem.eql(u8, p.name, "data"));
}

test "bench-r23: a Stop hook's payload carries last_assistant_message and stop_hook_active" {
    // hooks, "Common fields": "Hooks that need the final assistant text of
    // the current turn should use `last_assistant_message` on Stop and
    // SubagentStop instead of reading the transcript", because "the
    // transcript file is written asynchronously and may lag the in-memory
    // conversation". Stop's own input also carries `stop_hook_active`, "`true`
    // when Claude Code is already continuing as a result of a Stop hook".
    //
    // Both were absent: `buildEventPayload` had no `.stop` arm at all, so the
    // event shipped only the common fields and neither documented field
    // existed on the wire. Pins the parity-bench scenario
    // `hooks/stop-hook-payload-carries-the-last-assistant-message`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "stop.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"Stop":[{{"hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    // First stop of the turn: no Stop hook has blocked yet.
    {
        var result = try run(alloc, .{
            .event = .stop,
            .cwd = cwd,
            .last_assistant_message = "The marker is BENCH-STOP-UNIT.",
            .stop_hook_active = false,
        });
        defer result.deinit(alloc);
        try testing.expect(result.ran);

        const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(8192));
        defer alloc.free(data);
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("Stop", parsed.value.object.get("hook_event_name").?.string);
        try testing.expectEqualStrings(
            "The marker is BENCH-STOP-UNIT.",
            parsed.value.object.get("last_assistant_message").?.string,
        );
        // Emitted, and emitted as a JSON boolean -- `if .stop_hook_active` is
        // the documented guard, so the key has to exist on a first stop and
        // the string "false" would be truthy in every shell test for it.
        try testing.expectEqual(false, parsed.value.object.get("stop_hook_active").?.bool);
    }

    // The re-run after a block: the guard is what tells the hook to stand down.
    {
        var result = try run(alloc, .{
            .event = .stop,
            .cwd = cwd,
            .last_assistant_message = "Resumed and finished.",
            .stop_hook_active = true,
        });
        defer result.deinit(alloc);
        const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(8192));
        defer alloc.free(data);
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
        defer parsed.deinit();
        try testing.expectEqual(true, parsed.value.object.get("stop_hook_active").?.bool);
    }
}

test "bench-r23: a SubagentStop hook's payload carries the subagent's reply and its own transcript path" {
    // hooks, "SubagentStop input": the event receives "`stop_hook_active`,
    // `agent_id`, `agent_type`, `agent_transcript_path`, and
    // `last_assistant_message`. The `transcript_path` is the main session's
    // transcript, while `agent_transcript_path` is the subagent's own
    // transcript stored in a nested `subagents/` folder. The
    // `last_assistant_message` field contains the text content of the
    // subagent's final response."
    //
    // Pins the parity-bench scenario
    // `hooks/subagentstop-payload-carries-the-subagents-final-message`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "substop.json" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"SubagentStop":[{{"hooks":[{{"type":"command","command":"cat > '{s}'"}}]}}]}}}}
    , .{sentinel});
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    var result = try run(alloc, .{
        .event = .subagent_stop,
        .cwd = cwd,
        .session_id = "11111111-2222-4333-8444-555555555555",
        .transcript_path = "/main/11111111-2222-4333-8444-555555555555.jsonl",
        .agent_id = "agent_1",
        .agent_type = "bench-reporter",
        .last_assistant_message = "BENCH-SUBREPORT-UNIT",
        .agent_transcript_path = "/main/subagents/99999999-2222-4333-8444-555555555555.jsonl",
    });
    defer result.deinit(alloc);
    try testing.expect(result.ran);

    const data = try std.Io.Dir.cwd().readFileAlloc(rt.io, sentinel, alloc, .limited(8192));
    defer alloc.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("SubagentStop", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("BENCH-SUBREPORT-UNIT", parsed.value.object.get("last_assistant_message").?.string);
    // The two transcripts are DIFFERENT fields and must not be conflated: the
    // whole point of `agent_transcript_path` is that it is not the session's.
    try testing.expectEqualStrings(
        "/main/subagents/99999999-2222-4333-8444-555555555555.jsonl",
        parsed.value.object.get("agent_transcript_path").?.string,
    );
    try testing.expectEqualStrings(
        "/main/11111111-2222-4333-8444-555555555555.jsonl",
        parsed.value.object.get("transcript_path").?.string,
    );
    try testing.expectEqual(false, parsed.value.object.get("stop_hook_active").?.bool);
    // The event's other two documented fields come from the base set.
    try testing.expectEqualStrings("agent_1", parsed.value.object.get("agent_id").?.string);
    try testing.expectEqualStrings("bench-reporter", parsed.value.object.get("agent_type").?.string);
}

test "bench-r23: clampToExitBudget is a ceiling over a per-hook timeout, never a grant" {
    // env-vars, CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS: the budget "is also
    // the timeout for each hook that sets no timeout of its own", and an
    // explicit value outranks a per-hook timeout rather than acting as a
    // floor under it. Both sentences are this one `@min`.

    // No budget: the hook's own timeout is untouched.
    try testing.expectEqual(@as(u64, COMMAND_HOOK_TIMEOUT_MS), clampToExitBudget(COMMAND_HOOK_TIMEOUT_MS, null));

    // A hook that declared nothing carries the 10-minute command default, so
    // the budget is what it actually gets.
    try testing.expectEqual(@as(u64, 1_500), clampToExitBudget(COMMAND_HOOK_TIMEOUT_MS, 1_500));

    // A hook that asked for 30s under a 2.5s budget is cut off at the budget.
    try testing.expectEqual(@as(u64, 2_500), clampToExitBudget(30_000, 2_500));

    // A hook that asked for LESS keeps its own shorter timeout: a ceiling is
    // not a grant.
    try testing.expectEqual(@as(u64, 800), clampToExitBudget(800, 2_500));

    // An exhausted budget stops the next hook now, and never asks
    // `std.process.run` for a zero-length timeout.
    try testing.expectEqual(@as(u64, 1), clampToExitBudget(30_000, 0));
}

test "bench-r23: an ExitBudget arms on first use, so discovery is not charged to it" {
    // The budget is "the time budget for SessionEnd hooks", not for finding
    // them. Armed at creation, the settings walk + trust fingerprints +
    // plugin discovery between `run` and the first spawn could eat a
    // 1.5-second budget whole and the hook would be killed before its first
    // line -- which is exactly what happened before the arming was made lazy.
    var budget: ExitBudget = .{ .total_ms = 1_500 };
    try testing.expect(budget.deadline_ns == null);
    // The first reading is the WHOLE budget, however long the caller spent
    // getting here.
    try testing.expectEqual(@as(u64, 1_500), budget.remainingMs());
    try testing.expect(budget.deadline_ns != null);
    // And from then on it is absolute, so later hooks get only what is left.
    try testing.expect(budget.remainingMs() <= 1_500);
}

test "bench-r24: the exit budget does not pay for creating the hook process" {
    // The defect: `std.process.run`'s wait was the budget exactly, so the
    // wall clock the OS spends turning a hook script into a running process
    // came out of the hook's own time. Measured on macOS, the first execution
    // of a freshly written script costs 1300-1600ms before its first line --
    // more than the whole documented 1.5-second SessionEnd default -- so a
    // hook the user had just installed was killed inside the loader and
    // silently never ran. See `HOOK_SPAWN_ALLOWANCE_MS`.
    var budget: ExitBudget = .{ .total_ms = SESSION_END_DEFAULT_BUDGET_MS };

    // A fresh dispatch carries the whole allowance, and the first hook's wait
    // is its clamped timeout PLUS that allowance -- enough for the measured
    // first-exec cost to be paid and the hook still to reach its first line.
    try testing.expectEqual(HOOK_SPAWN_ALLOWANCE_MS, budget.startup_ms);
    const clamped = clampToExitBudget(COMMAND_HOOK_TIMEOUT_MS, budget.remainingMs());
    try testing.expectEqual(@as(u64, 1_500), clamped);
    try testing.expectEqual(@as(u64, 2_500), budget.waitMs(clamped));

    // The allowance is NOT a grant to the hook's body: a hook that got going
    // promptly and was cut off at its budget overruns nothing and leaves the
    // allowance whole for its successors.
    budget.chargeStartup(1_500, clamped);
    try testing.expectEqual(HOOK_SPAWN_ALLOWANCE_MS, budget.startup_ms);
    budget.chargeStartup(12, clamped);
    try testing.expectEqual(HOOK_SPAWN_ALLOWANCE_MS, budget.startup_ms);

    // A hook that spent 600ms of it in the loader takes that 600ms out of the
    // dispatch's share, so the set as a whole can overrun the budget by at
    // most one allowance however many hooks it has.
    budget.chargeStartup(2_100, clamped);
    try testing.expectEqual(@as(u64, 400), budget.startup_ms);
    try testing.expectEqual(@as(u64, 1_900), budget.waitMs(clamped));

    // Spent, it stays spent and never goes negative, so an exhausted budget
    // with an exhausted allowance still means "stop now".
    budget.chargeStartup(9_000, clamped);
    try testing.expectEqual(@as(u64, 0), budget.startup_ms);
    try testing.expectEqual(@as(u64, 1), budget.waitMs(clampToExitBudget(30_000, 0)));

    // A dispatch with no budget at all (every event but SessionEnd) has no
    // allowance to share either: `runCommandWithStdin` waits exactly the
    // hook's own timeout, which for a command hook is already ten minutes.
    try testing.expectEqual(
        @as(u64, COMMAND_HOOK_TIMEOUT_MS),
        clampToExitBudget(COMMAND_HOOK_TIMEOUT_MS, null),
    );
}

test "bench-r24: a spent SessionEnd budget still lets the hook process get going" {
    // The end-to-end half of the fix. With the wait equal to the budget, a
    // dispatch whose budget was already gone handed `std.process.run` 1ms, and
    // no process on any operating system is up and running in 1ms -- so the
    // hook was killed before its first line and its side effect never
    // happened. The budget still bounds the hook: what it no longer bounds is
    // the OS creating it.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    const marker = try std.fs.path.join(alloc, &.{ root, "ran.txt" });
    defer alloc.free(marker);
    const command = try std.fmt.allocPrint(alloc, "printf ran > '{s}'; cat > /dev/null", .{marker});
    defer alloc.free(command);

    // `total_ms = 0` is a budget with nothing left in it, which is what the
    // second hook of a dispatch that overran sees.
    var budget: ExitBudget = .{ .total_ms = 0 };
    const res = try runCommandWithStdin(
        alloc,
        command,
        &.{},
        false,
        root,
        root,
        root,
        "{}",
        .session_end,
        COMMAND_HOOK_TIMEOUT_MS,
        &budget,
        null,
    );
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);

    const wrote = try std.Io.Dir.cwd().readFileAlloc(rt.io, marker, alloc, .limited(64));
    defer alloc.free(wrote);
    try testing.expectEqualStrings("ran", wrote);
    try testing.expect(!res.timed_out);
    try testing.expectEqual(@as(u8, 0), res.exit_code);
}

test "bench-r24: the startup allowance is a bound, not a second budget" {
    // The other direction: the allowance must not become a way for a hook to
    // outlive its budget by an unbounded margin. A hook that never exits under
    // a spent budget is still cut off -- at the allowance -- and reports the
    // documented non-blocking `timed_out` outcome rather than hanging the
    // exit.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var budget: ExitBudget = .{ .total_ms = 0 };
    const started_ns = clock.monotonicNanos();
    const res = try runCommandWithStdin(
        alloc,
        "cat > /dev/null; sleep 30",
        &.{},
        false,
        root,
        root,
        root,
        "{}",
        .session_end,
        COMMAND_HOOK_TIMEOUT_MS,
        &budget,
        null,
    );
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    const elapsed_ms = (clock.monotonicNanos() -| started_ns) / std.time.ns_per_ms;

    try testing.expect(res.timed_out);
    // Bounded by the allowance, nowhere near the hook's own ten-minute
    // default. Generous on the upper side because this spawns a real process
    // on a machine that may be busy; the point is the order of magnitude.
    try testing.expect(elapsed_ms < 10 * std.time.ms_per_s);
    // And the allowance it spent is gone, so the hook after it gets no second
    // one.
    try testing.expectEqual(@as(u64, 0), budget.startup_ms);
}

test "bench-r24: the worst case a SessionEnd dispatch holds the exit is budget + allowance" {
    // The allowance sits ON TOP of the budget, so the budget is no longer the
    // whole wall clock a session can spend on its hooks, and the guide has to
    // say so rather than keep promising "whichever is smaller, its own timeout
    // or what the budget has left". What it now states is pinned here: the
    // operator's 2500 -- set "to bound how long a session takes to exit" --
    // buys the first hook 3500ms of wall clock, and the dispatch gets ONE
    // allowance however many hooks it has.
    const clamped: u64 = 2_500;
    var budget: ExitBudget = .{ .total_ms = clamped };
    try testing.expectEqual(clamped + HOOK_SPAWN_ALLOWANCE_MS, budget.waitMs(clamped));

    // Two cold hooks, each spending 400ms of first-exec cost beyond its bound.
    budget.chargeStartup(clamped + 400, clamped);
    try testing.expectEqual(HOOK_SPAWN_ALLOWANCE_MS - 400, budget.startup_ms);
    budget.chargeStartup(clamped + 400, clamped);
    try testing.expectEqual(HOOK_SPAWN_ALLOWANCE_MS - 800, budget.startup_ms);

    // The third finds 200ms of it left, and the fourth none: however many
    // hooks the dispatch has, the exit is held for at most budget + ONE
    // allowance, and the budget alone once that is spent.
    try testing.expectEqual(clamped + 200, budget.waitMs(clamped));
    budget.chargeStartup(clamped + 400, clamped);
    try testing.expectEqual(@as(u64, 0), budget.startup_ms);
    try testing.expectEqual(clamped, budget.waitMs(clamped));
}

test "bench-r24: the SessionEnd allowance stays under the smallest documented budget" {
    // The allowance exists to cover process creation, not to lengthen the
    // budget. Were it >= the default budget, a 1.5-second budget would buy a
    // hook more than 3 seconds and "cut off at the default budget" would stop
    // meaning anything; the budget has to remain the term that decides when a
    // hook that is actually RUNNING gets killed.
    try testing.expect(HOOK_SPAWN_ALLOWANCE_MS < SESSION_END_DEFAULT_BUDGET_MS);
    // And it has to be big enough to be worth having: a hook under the default
    // budget must survive a first-exec cost of the order measured on macOS.
    try testing.expect(SESSION_END_DEFAULT_BUDGET_MS + HOOK_SPAWN_ALLOWANCE_MS > 1_600);
}

test "bench-r24: a shell-form plugin hook referencing user_config is refused, not shelled out" {
    // plugins/manifest-reference, "Fields that run through a shell": "Shell-form
    // hook commands, monitor commands, and MCP headersHelper reject
    // `${user_config.*}`. A component that references it in one of these fields
    // fails with an error instead of running."
    //
    // Before the fix the literal reached `sh -c`, so the SHELL answered: a bad
    // substitution exits 1 under bash and 2 under dash, and 2 is the documented
    // "block this tool call" signal on `PreToolUse`. The same plugin therefore
    // let a `Write` through on macOS and denied it on Ubuntu. These assertions
    // are the platform-independent answer.
    const shell_form: hook_config.HookDef = .{
        .event = .pre_tool_use,
        .hook_type = .command,
        .source = .plugin,
        .body = "\"/p/root/scripts/mark.sh\" ${user_config.marker_word}",
    };
    try testing.expect(rejectsUserConfigReference(shell_form));

    // Exec form is the documented way to pass an option value: no shell sees
    // the field, so nothing re-parses it and nothing is refused.
    var exec_args = [_][]const u8{ "/p/root/scripts/mark.sh", "${user_config.marker_word}" };
    var exec_form = shell_form;
    exec_form.body = "/p/root/scripts/mark.sh";
    exec_form.args = &exec_args;
    try testing.expect(!rejectsUserConfigReference(exec_form));

    // A `script` hook is spawned directly too (see `runCommandWithStdin`'s
    // `direct_spawn`), so it is not a shell-form field either.
    var script_form = shell_form;
    script_form.hook_type = .script;
    try testing.expect(!rejectsUserConfigReference(script_form));

    // Not a plugin: `${user_config.*}` has no meaning in a settings file, so an
    // operator's typo there is not a documented refusal and keeps its old
    // behaviour rather than silently becoming a skipped hook.
    var settings_form = shell_form;
    settings_form.source = .settings;
    try testing.expect(!rejectsUserConfigReference(settings_form));

    // A shell-form command with no reference is untouched, and the brace-less
    // spelling is not a reference: `$user_config` expands to nothing and
    // `.marker_word` is a literal, so no shell fails and nothing is refused.
    var plain = shell_form;
    plain.body = "\"/p/root/scripts/mark.sh\" fixed-word";
    try testing.expect(!rejectsUserConfigReference(plain));
    var braceless = shell_form;
    braceless.body = "\"/p/root/scripts/mark.sh\" $user_config.marker_word";
    try testing.expect(!rejectsUserConfigReference(braceless));

    try testing.expect(referencesUserConfig("a ${user_config.x} b"));
    try testing.expect(!referencesUserConfig("a ${user_configx} b"));
    try testing.expect(!referencesUserConfig("a ${CLAUDE_PLUGIN_ROOT} b"));
}

test "bench-r23: the SessionEnd budget defaults to 1.5s and only a settings timeout raises it" {
    // env-vars, CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS: "By default the
    // budget is 1.5 seconds, automatically raised to the highest per-hook
    // timeout configured in settings files, up to 60 seconds. Timeouts on
    // plugin-provided hooks do not raise the budget."
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    defer @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Nothing configured at all: the documented default.
    try testing.expectEqual(SESSION_END_DEFAULT_BUDGET_MS, sessionEndBudgetMs(alloc, cwd));

    // A SessionEnd hook with no timeout of its own does not raise it either --
    // there is no per-hook value to raise it to.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"true"}]}]}}
    );
    try testing.expectEqual(SESSION_END_DEFAULT_BUDGET_MS, sessionEndBudgetMs(alloc, cwd));

    // A settings file's own `timeout` raises it, and the highest one wins.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"true","timeout":10},{"type":"command","command":"false","timeout":4}]}]}}
    );
    try testing.expectEqual(@as(u64, 10_000), sessionEndBudgetMs(alloc, cwd));

    // ...up to 60 seconds.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"true","timeout":600}]}]}}
    );
    try testing.expectEqual(SESSION_END_MAX_RAISED_BUDGET_MS, sessionEndBudgetMs(alloc, cwd));

    // A timeout on an event that is NOT SessionEnd is irrelevant: the budget
    // is the exit budget, not the session's longest hook.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"true","timeout":45}]}]}}
    );
    try testing.expectEqual(SESSION_END_DEFAULT_BUDGET_MS, sessionEndBudgetMs(alloc, cwd));

    // And a PLUGIN's SessionEnd timeout does not raise it: an installed
    // plugin must not be able to hold a session open on exit.
    try writeUserPluginHooksFile(
        &tmp,
        "endplug",
        "benchendplug",
        \\{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"true","timeout":30}]}]}}
    ,
        "#!/bin/sh\nexit 0\n",
    );
    try testing.expectEqual(SESSION_END_DEFAULT_BUDGET_MS, sessionEndBudgetMs(alloc, cwd));
    // The plugin IS discovered and would have run -- the exclusion is about
    // its timeout, not about the hook.
    try testing.expect(hasConfiguredEvent(alloc, cwd, .session_end));
}

test "bench-r23: CLAUDE_CODE_SESSIONEND_HOOKS_TIMEOUT_MS outranks a per-hook timeout" {
    // env-vars: "Override the time budget in milliseconds for SessionEnd
    // hooks." An operator who sets it to bound how long a session takes to
    // exit needs it to outrank what a settings file asked for, not to be the
    // floor under it.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    defer @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // A hook that on its own would raise the budget to thirty seconds.
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"true","timeout":30}]}]}}
    );
    try testing.expectEqual(@as(u64, 30_000), sessionEndBudgetMs(alloc, cwd));

    // The variable caps it instead.
    try @import("env.zig").setOverride(SESSION_END_BUDGET_ENV, "2500");
    try testing.expectEqual(@as(u64, 2_500), sessionEndBudgetMs(alloc, cwd));

    // It is an outright override, not a maximum: it also RAISES past the
    // 60-second automatic ceiling, because that ceiling bounds the automatic
    // raise and this value is the operator stating the budget.
    try @import("env.zig").setOverride(SESSION_END_BUDGET_ENV, "90000");
    try testing.expectEqual(@as(u64, 90_000), sessionEndBudgetMs(alloc, cwd));

    // `0` states no budget and is ignored, so the configured one stands. Round
    // 23 read it as "exit now" instead; the reference does not -- under `0` a
    // six-second hook declaring `timeout: 30` runs to completion, which only
    // the automatic raise to thirty seconds explains. See
    // `sessionEndBudgetEnvMs`.
    try @import("env.zig").setOverride(SESSION_END_BUDGET_ENV, "0");
    try testing.expectEqual(@as(u64, 30_000), sessionEndBudgetMs(alloc, cwd));

    // A typo must not stop a session from exiting: it is ignored, and the
    // configured budget stands.
    try @import("env.zig").setOverride(SESSION_END_BUDGET_ENV, "soon");
    try testing.expectEqual(@as(u64, 30_000), sessionEndBudgetMs(alloc, cwd));
}

test "bench-r23: the SessionEnd budget cuts off a hook that asked for longer" {
    // The end-to-end shape of the three parity-bench budget scenarios, with
    // the budget forced low enough to keep the test fast: the hook declares
    // `timeout: 30`, the variable sets the budget to 250ms, and the dispatch
    // comes back in a fraction of the thirty seconds the hook asked for.
    //
    // The assertion is the ELAPSED time of the dispatch, not a marker file a
    // long-sleeping hook failed to write: `sh -c 'sleep 30'` execs into
    // `sleep`, so the kill actually reaps the sleeper, while a compound
    // command would leave a grandchild holding the pipe open and make the
    // test's own runtime depend on how the shell reaps it.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    defer @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json",
        \\{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"sleep 30","timeout":30}]}]}}
    );

    try @import("env.zig").setOverride(SESSION_END_BUDGET_ENV, "250");
    var timer = try clock.Timer.start();
    var result = try run(alloc, .{ .event = .session_end, .cwd = cwd, .reason = "exit" });
    defer result.deinit(alloc);
    const elapsed_ms = timer.read() / std.time.ns_per_ms;

    // It RAN -- the budget bounds the hook, it does not refuse to start it...
    try testing.expect(result.ran);
    // ...and the session did not wait out the thirty seconds the hook asked
    // for. The bound is generous against a loaded CI box while still being an
    // order of magnitude below the hook's own timeout, which is the thing
    // under test.
    try testing.expect(elapsed_ms < 10_000);
}

test "bench-r23 fix-up: the SessionEnd exit budget bounds every hook type, not just command and mcp_tool" {
    // The first cut of the budget clamped in two places and left three hook
    // types deriving their own timeout inside their own executor, so a
    // SessionEnd `http` hook kept `HTTP_TIMEOUT_MS` (ten minutes), a `prompt`
    // hook 30s and an `agent` hook 60s -- all of them longer than the whole
    // session-exit budget they were supposed to be inside.
    //
    // `dispatchTimeoutMs` is now the single producer of a hook's timeout, and
    // every executor takes one rather than deriving it, so this asserts the
    // property for the whole HookType set instead of for the two that
    // happened to be wired.
    var budget: ExitBudget = .{ .total_ms = 1_500 };
    const ctx: HookContext = .{ .event = .session_end, .cwd = ".", .exit_budget = &budget };

    const types_under_test = [_]hook_config.HookType{ .command, .script, .prompt, .agent, .http, .mcp_tool };
    // Every type the enum has is covered, so a new hook type cannot be added
    // without this test being made to mention it.
    try testing.expectEqual(@typeInfo(hook_config.HookType).@"enum".field_names.len, types_under_test.len);

    for (types_under_test) |hook_type| {
        // No declared `timeout`: the per-type default applies, and every one
        // of them is longer than the budget.
        const default_def: hook_config.HookDef = .{ .event = .session_end, .hook_type = hook_type };
        try testing.expect(computeTimeoutMs(.session_end, hook_type, null) > 1_500);
        try testing.expect(dispatchTimeoutMs(ctx, default_def) <= 1_500);

        // A declared timeout longer than the budget is cut off at the budget.
        const greedy_def: hook_config.HookDef = .{ .event = .session_end, .hook_type = hook_type, .timeout_s = 600 };
        try testing.expect(dispatchTimeoutMs(ctx, greedy_def) <= 1_500);

        // ...and a shorter one keeps its own value: the budget is a ceiling,
        // never a grant, for these types as much as for a command hook.
        const modest_def: hook_config.HookDef = .{ .event = .session_end, .hook_type = hook_type, .timeout_s = 1 };
        try testing.expectEqual(@as(u64, 1_000), dispatchTimeoutMs(ctx, modest_def));
    }

    // With no budget on the context -- every event other than SessionEnd --
    // nothing is clamped and each type keeps its documented default.
    const unbudgeted: HookContext = .{ .event = .pre_tool_use, .cwd = "." };
    for (types_under_test) |hook_type| {
        const def: hook_config.HookDef = .{ .event = .pre_tool_use, .hook_type = hook_type };
        try testing.expectEqual(computeTimeoutMs(.pre_tool_use, hook_type, null), dispatchTimeoutMs(unbudgeted, def));
    }
}

test "bench-r23 fix-up: a SessionEnd http hook is cut off at the exit budget, not at its own timeout" {
    // The defect end to end, in the one shape where it is cheap to observe.
    //
    // The peer is a loopback socket that LISTENS and never accepts: the
    // kernel completes the handshake from the backlog, curl sends the POST and
    // then waits for a response that never comes. So the only thing that can
    // end the dispatch is a timeout, and which timeout it is, is measurable.
    //
    // The hook declares `timeout: 30` and the variable sets the budget to
    // 1000ms. Before the fix the http executor derived 30s from `def` alone
    // and the dispatch waited all of it; now it is handed min(30000,
    // remaining) and comes back in about one. Thirty seconds is the same
    // figure the command-hook budget test above uses, for the same reason --
    // the real gap is the ten-minute `HTTP_TIMEOUT_MS` default a hook with no
    // `timeout` gets, which is not a number a test can afford to wait out.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var home_ov = try HomeOverride.install(alloc, root);
    defer home_ov.deinit();
    @import("env.zig").clearOverrides();
    defer @import("env.zig").clearOverrides();
    hooks_snapshot.resetForTest();
    defer hooks_snapshot.resetForTest();
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try @import("test_helpers.zig").tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    // Port 0 asks the kernel for a free one; a fixed port would collide with
    // whatever else is on the machine.
    const loopback_any_port: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    var server = try loopback_any_port.listen(rt.io, .{ .reuse_address = true });
    defer server.deinit(rt.io);
    const port = server.socket.address.ip4.port;
    if (port == 0) return error.EphemeralPortNotResolved;

    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"SessionEnd\":[{{\"hooks\":[{{\"type\":\"http\",\"url\":\"http://127.0.0.1:{d}/hook\",\"timeout\":30}}]}}]}}}}",
        .{port},
    );
    defer alloc.free(settings);
    try writeFileMakingDirs(tmp.dir, ".zcode/settings.json", settings);

    try @import("env.zig").setOverride(SESSION_END_BUDGET_ENV, "1000");
    var timer = try clock.Timer.start();
    var result = try run(alloc, .{ .event = .session_end, .cwd = cwd, .reason = "exit" });
    defer result.deinit(alloc);
    const elapsed_ms = timer.read() / std.time.ns_per_ms;

    // It ran -- the hook was dispatched and the POST went out...
    try testing.expect(result.ran);
    // ...a timed-out hook is non-blocking, so the session still exits...
    try testing.expect(!result.blocked);
    // ...and the wait was the budget's, not the hook's own thirty seconds.
    // curl's `--max-time` has one-second granularity, so a 1000ms budget is a
    // one-second cap plus process spawn; the bound is generous against a
    // loaded CI box while staying an order of magnitude below the hook's own
    // timeout, which is the thing under test.
    try testing.expect(elapsed_ms < 15_000);
}
