const std = @import("std");
const types = @import("../core/types.zig");
const clock = @import("../core/clock.zig");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const parse_helpers = @import("../core/parse_helpers.zig");
const mcp_client = @import("../mcp/client.zig");
const browser_bridge = @import("../mcp/browser_bridge.zig");
const mcp_name = @import("../core/mcp_name.zig");
const mcp_args = @import("../core/mcp_args.zig");
const shell_tool = @import("shell.zig");
const file_tool = @import("file.zig");
const bash_file_access = @import("../core/bash_file_access.zig");
const git_tool = @import("git.zig");
const ext_tool = @import("extended.zig");
const todo_write = @import("todo_write.zig");
const mcp_auth = @import("mcp_auth.zig");
const repl_tool = @import("repl_tool.zig");
const fs_extra = @import("fs_extra.zig");
const path_safety_mode = @import("../core/path_safety_mode.zig");
const git_extra = @import("git_extra.zig");
const http_tool = @import("http.zig");
const web_summarize = @import("web_summarize.zig");
const config_mod = @import("../core/config.zig");
const config_tool = @import("config_tool.zig");
const structured_output = @import("structured_output.zig");
const args_json = @import("../core/args_json.zig");
const json_query = @import("json_query.zig");
const tool_search_score = @import("tool_search_score.zig");
const test_runner = @import("test_runner.zig");
const args = @import("arg_parse.zig");
const http_common = @import("../providers/common.zig");
const hooks_mod = @import("../core/hooks.zig");
const session_worktree = @import("../core/session_worktree.zig");
const worktree_launch = @import("../cli/worktree_launch.zig");
const detached_commands = @import("../core/detached_commands.zig");
const bash_security = @import("bash_security.zig");
const resource_limits = @import("../core/resource_limits.zig");
const sandbox_mod = @import("../core/sandbox.zig");

const getArg = args.getArg;
const parseUsize = args.parseUsize;
const parseBool = args.parseBool;

/// Hard cap on bytes a single Read tool call can pull into memory.
/// Ported from claude-code-main/src/constants/files.ts MAX_OUTPUT_SIZE.
/// The reference uses 256 KiB because that's the practical ceiling
/// for one file read: anything larger either blows the model's
/// context budget (256 KiB of UTF-8 is already ~64k tokens, half
/// of a 128k-context budget) or demands pagination via offset/limit
/// anyway.
///
/// We previously ran with 16 MiB, which was 64x more permissive
/// than the reference and effectively meaningless because no
/// model has a 4M-token context. A prompt asking for
/// `Read(path=huge.log, max_bytes=8000000)` would silently pull
/// 8 MiB into RAM, spend wall-time tokenising, then truncate
/// inside the provider's own budget guard, leaving the user
/// confused about where their context went.
///
/// Callers that genuinely need more can override via env var:
///   ZCODE_FILE_READ_MAX_BYTES        preferred
///   CLAUDE_CODE_FILE_READ_MAX_BYTES  reference-compat alias
///
/// Both are parsed at call time so an env change takes effect
/// without restart. For files larger than the effective cap, the
/// tool schema encourages pagination via offset/limit -- the same
/// escape hatch the reference recommends.
///
/// The value and its env resolution now live in `file.zig`, beside the Read
/// implementation, because the read-before-edit refusal has to size the file
/// snapshot it hands back by the same cap the Read tool would have applied.
/// These two names stay as the dispatcher's spelling of it.
const READ_TOOL_MAX_BYTES_DEFAULT: usize = file_tool.FILE_READ_MAX_BYTES_DEFAULT;

fn resolveReadMaxBytes() usize {
    return file_tool.readMaxBytes();
}

/// Return an error-as-output blob that the model can read. Tool
/// handlers use this for missing/invalid arguments so the model sees
/// a field name and can self-correct, instead of an opaque
/// `error.MissingToolArg` from the top-level dispatcher.
fn missingArg(allocator: std.mem.Allocator, field: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "error: missing required field '{s}'", .{field});
}

/// "Is this tool name part of the session's tool set at all?", asked by
/// `ToolSearch` before it discloses a schema.
///
/// The answer lives in the tool gate (`agent_tools.ToolVisibility`), which
/// knows the agent's `tools:` list, the `--tools`/`--disallowedTools` flags
/// and the `permissions.deny`/`--restricted` removal set. That module is the
/// layer above this one, so the decision arrives as an erased callback rather
/// than as config this file would have to re-interpret -- and a caller that
/// leaves it null (the API server, a direct `dispatch` in a test) gets the
/// unfiltered registry, exactly as before.
pub const ToolVisibilityFilter = struct {
    ctx: *const anyopaque,
    allows_fn: *const fn (*const anyopaque, []const u8) bool,

    pub fn allows(self: ToolVisibilityFilter, tool_name: []const u8) bool {
        return self.allows_fn(self.ctx, tool_name);
    }
};

pub const ToolExecutionRequest = struct {
    name: []const u8,
    args: []const u8,
    cwd: []const u8,
    sandbox_profile: []const u8 = "danger-full-access",
    approve_high: bool = false,
    browser: ?*browser_bridge.BrowserBridge = null,
    /// bash-shell-02: absolute path to the session's shell environment
    /// snapshot `.sh` file, or null when no snapshot was created. When set,
    /// the Bash handler sources it before the command so the model's shell
    /// sees the user's aliases/functions. Borrowed -- the runtime owns it.
    shell_snapshot_path: ?[]const u8 = null,
    /// The id of the session this call belongs to, exported into a Bash
    /// command's subprocess as the documented `CLAUDE_CODE_SESSION_ID` so a
    /// script the command invokes can correlate itself with the session.
    /// Null at call sites with no session in reach (the API server, tests);
    /// those export nothing. Borrowed -- the runtime owns it -- and it is the
    /// runtime's FINAL id, so `--session-id` and a resumed session both reach
    /// the child correctly.
    session_id: ?[]const u8 = null,
    /// Phase 9 Task 1: secondary-summarization context for WebFetch's `prompt`
    /// pass. When set alongside a non-null `prompt` arg, the WebFetch handler
    /// routes the fetched content through a small/fast model that answers the
    /// prompt. Null at call sites without model-call plumbing -- WebFetch then
    /// returns raw stripped content as before. Borrowed -- the runtime owns it.
    web_fetch_ctx: ?web_summarize.SummarizeContext = null,
    /// Phase 9 Task 8: mutable runtime config pointer for the Config tool. The
    /// Config handler reads from it (read path) or mutates it (write path)
    /// through the same Config.setOwnedString discipline the `/config` REPL path
    /// uses. Null at call sites without config plumbing -- the Config handler
    /// then returns an error blob rather than crashing. Borrowed -- the runtime
    /// owns the lifetime.
    config_ctx: ?*config_mod.Config = null,
    /// Phase 9 Task 11: the active response schema (from `--json <schema>` /
    /// pending_response_schema) used to validate a StructuredOutput call. Null
    /// when no schema is active -- StructuredOutput then accepts any object
    /// (passthrough). Borrowed -- the runtime owns the lifetime.
    response_schema: ?[]const u8 = null,
    /// True when a human was shown this exact call's sensitive path and
    /// approved it (`agent_tools.pathSafetyGate`). The handler-level
    /// path-safety floor then steps aside: it exists to catch callers that
    /// never reached that gate, not to overrule the answer the user gave.
    ///
    /// Without this, approving the gate's prompt was followed by
    /// "...requires explicit user approval" from the handler, so a legitimate
    /// `Delete(path=".git/index.lock")` could not be completed through the
    /// tool at all. Defaults false, so every direct caller of `dispatch` (the
    /// parallel read-only batch, the API server, a future caller) keeps the
    /// floor it has today.
    path_safety_approved: bool = false,
    /// True when the caller's in-process authorizer (`core/sandbox.zig`'s
    /// `authorizeToolBounds`) held THIS call's paths to the working
    /// directories -- not yolo, not `danger-full-access`, no bare allow rule
    /// widening the tool. The file tools then hold the write itself to those
    /// directories at the moment it happens, whatever the path did after the
    /// check (`file_tool.Containment`). False (unknown) still guards a write
    /// whose path was inside the directories when the tool started on it.
    workspace_contained: bool = false,
    /// Which tool names `ToolSearch` may answer with a schema. Null means
    /// "every tool in the registry", which is what a caller outside the tool
    /// gate gets. See `ToolVisibilityFilter`.
    tool_visibility: ?ToolVisibilityFilter = null,
    /// bench-r15: where `ToolSearch` records the names it disclosed, so the
    /// next request's `tools` array carries their schemas. Null at call sites
    /// with no session in reach (the API server, tests): a disclosure there
    /// still returns the schema, it just promotes nothing. Borrowed -- the
    /// runtime owns it. See `tool_schemas.DisclosedToolSet`.
    disclosed_tools: ?*tool_schemas.DisclosedToolSet = null,
    /// The session's additional working directories -- each `--add-dir
    /// <dir>`, each `/add-dir`, each `permissions.additionalDirectories`
    /// entry. The docs' write table for a sandboxed command is "The working
    /// directory, a per-user temp directory, and directories you've added",
    /// so this is the third member of the OS shell jail's write set, and it
    /// is the SAME list `ToolExecContext.additional_directories` hands the
    /// in-process authorizer for a file tool's path arguments. One list, both
    /// halves of the boundary, so a `Bash` redirect and a `Write` into an
    /// added directory cannot disagree.
    ///
    /// Carried per CALL and never installed process-wide, because zcode runs
    /// a second, full `AgentRuntime` on its own thread for every background
    /// agent (`agent_runtime.BackgroundCtx.run`), with its own `cwd` and its
    /// own list: a module-level `var` both runtimes wrote would decide one
    /// agent's documented write set from the other agent's settings, and the
    /// child's teardown would clear the parent's grants mid-call.
    ///
    /// Borrowed -- the runtime owns it. Defaults EMPTY, which is the
    /// fail-closed answer for a caller with no session in reach (the API
    /// server, the parallel read-only batch, tests): the jail then grants the
    /// workspace and the scratch directory and nothing else.
    extra_dirs: []const []const u8 = &.{},
    /// bench-r15: which of `Glob`/`Grep` this session ADVERTISES, which is
    /// what decides whether the Bash tool may refuse a `grep`/`find` and
    /// steer at them. The default is the documented platform default, so a
    /// caller that does not know the session's arms behaves as the platform
    /// does. See `bash_security.SearchToolGate`.
    search_tools: bash_security.SearchToolGate = .{},
    /// bench-r19 fix-up: true only when THIS run will hold its final answer
    /// back for a `run_in_background` command and take one more turn with the
    /// outcome -- a non-interactive run at depth 0, which is the only shape
    /// `agent_runtime`'s mid-loop hold covers (see
    /// `agent_tools.runCollectsBackgroundOutcome`).
    ///
    /// The start envelope promised that turn unconditionally while the loop
    /// delivered it to one run shape, so an interactive REPL -- the default
    /// for a human -- and every subagent were told "this run stays open for
    /// it, and you then get one more turn to report the outcome" and no such
    /// turn ever arrived. That is the same false promise the lane set out to
    /// remove. The envelope now states it only where it is true.
    ///
    /// Defaults FALSE, so every caller that does not know the run shape (the
    /// API server, the parallel read-only batch, tests) gets the envelope that
    /// is true in every mode.
    collects_background_outcome: bool = false,
};

const HandlerFn = *const fn (std.mem.Allocator, ?*mcp_client.Client, ToolExecutionRequest) anyerror![]u8;

const DispatchEntry = struct {
    names: []const []const u8,
    /// The handler, in its text-only form: the common case, where the tool's
    /// whole result is its output text. Null exactly when `outcome_handler`
    /// is set instead.
    handler: ?HandlerFn = null,
    /// True when this handler treats one of `core/sandbox.zig`'s
    /// `path_arg_keys` values as a filesystem path -- it reads, writes,
    /// searches, creates or removes what the argument names.
    ///
    /// Workspace containment is keyed by dispatch NAME, so a path-bearing
    /// handler missing from `sandbox.workspacePathRequired` is never handed
    /// to `validateWorkspacePaths` at all: it is uncontained, silently, with
    /// no error anywhere to notice. Marking it here is what the test
    /// "every path-bearing dispatch handler is workspace-contained" checks
    /// against that list, so adding a handler and forgetting containment is
    /// a test failure instead of a hole.
    ///
    /// Deliberately FALSE where a `path_arg_keys` name means something else:
    /// `SendMessage(from=, to=)` are agent names, not paths.
    reads_path: bool = false,
    /// How this handler reports "the tool ran and failed", for the handlers
    /// that run a child process and therefore have a failure channel the
    /// output text alone cannot express. Null for every other handler, which
    /// reports nothing and is judged, as before, by the permission/execution
    /// state the caller already tracks.
    ///
    /// `DispatchOutcome.run_failed` is what the documented
    /// `PostToolUseFailure` event keys on; `exit_code` is what its `error`
    /// string's documented `Exit code N` first line is built from.
    run_status: ?*const fn (std.mem.Allocator, []const u8) shell_tool.RunStatus = null,
    /// The handler, in its full-`DispatchOutcome` form, for a tool that has to
    /// be able to mark its result as the model-facing ERROR -- a refusal, not
    /// output. A `![]u8` handler cannot say that: everything it returns is a
    /// success string.
    ///
    /// Exactly one of `handler` / `outcome_handler` is set on every entry; the
    /// `comptime` block under `dispatch_table` turns "neither" or "both" into
    /// a compile error rather than a null-handler panic at dispatch time.
    outcome_handler: ?*const fn (std.mem.Allocator, ?*mcp_client.Client, ToolExecutionRequest) anyerror!DispatchOutcome = null,
};

const dispatch_table = [_]DispatchEntry{
    .{ .names = &.{ "shell", "Bash", "bash" }, .handler = handleShell, .run_status = shell_tool.statusFromOutput },
    .{ .names = &.{ "file_read", "Read", "read" }, .handler = handleFileRead, .reads_path = true },
    .{ .names = &.{ "file_write", "Write", "write" }, .handler = handleFileWrite, .reads_path = true },
    .{ .names = &.{ "file_edit", "Edit", "edit" }, .handler = handleFileEdit, .reads_path = true },
    .{ .names = &.{ "MultiEdit", "multi_edit", "file_multi_edit" }, .handler = handleFileMultiEdit, .reads_path = true },
    .{ .names = &.{"git_status"}, .handler = handleGitStatus },
    .{ .names = &.{ "git_apply", "GitApply" }, .handler = handleGitApply },
    .{ .names = &.{ "Glob", "glob" }, .handler = handleGlob, .reads_path = true },
    .{ .names = &.{ "Grep", "grep" }, .handler = handleGrep, .reads_path = true },
    .{ .names = &.{ "WebFetch", "web_fetch" }, .handler = handleWebFetch },
    .{ .names = &.{ "WebSearch", "web_search" }, .handler = handleWebSearch },
    .{ .names = &.{ "NotebookEdit", "notebook_edit" }, .handler = handleNotebookEdit, .reads_path = true },
    // Both creation entry points use the outcome form: a blocking
    // `TaskCreated` hook's refusal is documented to come back as the tool's
    // ERROR, which a text-only handler cannot express.
    .{ .names = &.{ "Task", "task" }, .outcome_handler = handleTask },
    .{ .names = &.{ "TaskCreate", "task_create" }, .outcome_handler = handleTaskCreate },
    // "task_poll" is a legacy dispatch-only alias (never advertised): its
    // old separate handler was byte-identical to taskGet, so it now routes
    // straight to TaskGet instead of a separate name/handler.
    .{ .names = &.{ "TaskGet", "task_get", "task_poll" }, .handler = handleTaskGet },
    .{ .names = &.{ "TaskUpdate", "task_update" }, .handler = handleTaskUpdate },
    .{ .names = &.{ "TaskList", "task_list" }, .handler = handleTaskList },
    // `KillShell`/`KillBash` and `BashOutput`/`BashOutputTool` are the
    // reference-facing names for stopping and polling a background shell.
    // They were listed only in core/tool_name_map.zig, which nothing
    // consults for dispatch, so a model that used them got
    // `unknown tool 'BashOutput'` and had no way to reach a background
    // shell it had started without discovering zcode's own Task* names.
    .{ .names = &.{ "TaskStop", "task_stop", "KillShell", "KillBash", "kill_shell" }, .handler = handleTaskStop },
    .{ .names = &.{ "TaskOutput", "task_output", "BashOutput", "BashOutputTool", "bash_output" }, .handler = handleTaskOutput },
    .{ .names = &.{ "TaskRun", "task_run" }, .handler = handleTaskRun },
    .{ .names = &.{ "TaskClaim", "task_claim" }, .handler = handleTaskClaim },
    .{ .names = &.{ "EnterPlanMode", "enter_plan_mode" }, .handler = handleEnterPlanMode },
    .{ .names = &.{ "ExitPlanMode", "exit_plan_mode" }, .handler = handleExitPlanMode },
    .{ .names = &.{ "AskUserQuestion", "ask_user_question" }, .handler = handleAskUserQuestion },
    .{ .names = &.{ "Skill", "skill" }, .handler = handleSkill },
    .{ .names = &.{ "Command", "command" }, .handler = handleCommand },
    .{ .names = &.{ "TeamCreate", "team_create" }, .handler = handleTeamCreate },
    .{ .names = &.{ "TeamDelete", "team_delete" }, .handler = handleTeamDelete },
    .{ .names = &.{ "SendMessage", "send_message" }, .handler = handleSendMessage },
    .{ .names = &.{ "Move", "move" }, .handler = handleMove, .reads_path = true },
    .{ .names = &.{ "Copy", "copy" }, .handler = handleCopy, .reads_path = true },
    .{ .names = &.{ "Delete", "delete" }, .handler = handleDelete, .reads_path = true },
    .{ .names = &.{ "ListDir", "list_dir" }, .handler = handleListDir, .reads_path = true },
    .{ .names = &.{ "Stat", "stat" }, .handler = handleStat, .reads_path = true },
    .{ .names = &.{ "RunTests", "run_tests" }, .handler = handleRunTests },
    .{ .names = &.{ "GitCommit", "git_commit" }, .handler = handleGitCommit },
    .{ .names = &.{ "GitDiff", "git_diff" }, .handler = handleGitDiff, .reads_path = true },
    .{ .names = &.{ "GitLog", "git_log" }, .handler = handleGitLog },
    .{ .names = &.{ "OpenPR", "open_pr" }, .handler = handleOpenPR },
    .{ .names = &.{ "HttpRequest", "http_request" }, .handler = handleHttpRequest },
    .{ .names = &.{ "JsonQuery", "json_query" }, .handler = handleJsonQuery, .reads_path = true },
    // tools-01: "Agent" is the reference-exact advertised name; "AgentRun"/
    // "agent_run" stay dispatch-only legacy synonyms.
    .{ .names = &.{ "AgentRun", "agent_run", "Agent", "agent" }, .handler = handleAgentRun },
    .{ .names = &.{ "Sleep", "sleep" }, .handler = handleSleep },
    .{ .names = &.{ "EnterWorktree", "enter_worktree" }, .handler = handleEnterWorktree, .reads_path = true },
    .{ .names = &.{ "ExitWorktree", "exit_worktree" }, .handler = handleExitWorktree, .reads_path = true },
    .{ .names = &.{ "mcp_servers_list", "McpServersList" }, .handler = handleMcpServersList },
    .{ .names = &.{ "mcp_tools_list", "McpToolsList" }, .handler = handleMcpToolsList },
    .{ .names = &.{"mcp_invoke"}, .handler = handleMcpInvoke },
    // tools-missed-68: "ListMcpResourcesTool"/"ReadMcpResourceTool" are the
    // reference-exact advertised names; the snake_case forms stay
    // dispatch-only legacy synonyms.
    .{ .names = &.{ "mcp_resources_list", "ListMcpResourcesTool" }, .handler = handleMcpResourcesList },
    .{ .names = &.{"mcp_resource_templates_list"}, .handler = handleMcpResourceTemplatesList },
    .{ .names = &.{ "mcp_resource_read", "ReadMcpResourceTool" }, .handler = handleMcpResourceRead },
    // tools-13: list the direct children of a directory resource.
    .{ .names = &.{ "ReadMcpResourceDirTool", "mcp_resource_read_dir" }, .handler = handleMcpResourceReadDir },
    .{ .names = &.{"mcp_prompts_list"}, .handler = handleMcpPromptsList },
    .{ .names = &.{"mcp_prompt_get"}, .handler = handleMcpPromptGet },
    .{ .names = &.{"mcp_complete"}, .handler = handleMcpComplete },
    .{ .names = &.{"mcp_subscribe"}, .handler = handleMcpSubscribe },
    .{ .names = &.{"mcp_unsubscribe"}, .handler = handleMcpUnsubscribe },
    .{ .names = &.{"mcp_notifications"}, .handler = handleMcpNotifications },
    .{ .names = &.{"mcp_logging_set_level"}, .handler = handleMcpLoggingSetLevel },
    .{ .names = &.{ "ToolSearch", "tool_search" }, .handler = handleToolSearch },
    // tools-04: "AttachContext" is the reference-exact advertised name for
    // zcode's file-attachment tool; "Brief"/"brief" stay dispatch-only
    // legacy synonyms for it (they are NOT the reference's SendUserMessage
    // alias -- that's a distinct, unrelated tool, added separately below).
    .{ .names = &.{ "AttachContext", "attach_context", "Brief", "brief" }, .handler = handleBrief, .reads_path = true },
    .{ .names = &.{ "SendUserMessage", "send_user_message" }, .handler = handleSendUserMessage },
    .{ .names = &.{ "Monitor", "monitor" }, .handler = handleMonitor },
    .{ .names = &.{ "ScheduleWakeup", "schedule_wakeup" }, .handler = handleScheduleWakeup },
    .{ .names = &.{ "ListAgents", "list_agents" }, .handler = handleListAgents },
    .{ .names = &.{ "ReportFindings", "report_findings" }, .handler = handleReportFindings },
    .{ .names = &.{ "PushNotification", "push_notification" }, .handler = handlePushNotification },
    .{ .names = &.{ "SendUserFile", "send_user_file" }, .handler = handleSendUserFile, .reads_path = true },
    .{ .names = &.{ "EndConversation", "end_conversation" }, .handler = handleEndConversation },
    .{ .names = &.{ "TodoWrite", "todo_write" }, .handler = handleTodoWrite },
    .{ .names = &.{ "McpAuth", "mcp_auth" }, .handler = handleMcpAuth },
    .{ .names = &.{ "REPL", "repl" }, .handler = handleRepl },
    .{ .names = &.{ "LSP", "lsp" }, .handler = handleLsp, .reads_path = true },
    .{ .names = &.{ "CronCreate", "cron_create" }, .handler = handleCronCreate },
    .{ .names = &.{ "CronDelete", "cron_delete" }, .handler = handleCronDelete },
    .{ .names = &.{ "CronList", "cron_list" }, .handler = handleCronList },
    .{ .names = &.{ "Config", "config" }, .handler = handleConfigTool },
    .{ .names = &.{ "StructuredOutput", "structured_output" }, .handler = handleStructuredOutput },
};

// Every entry sets exactly one of `handler` / `outcome_handler`, so
// `dispatchDetailed` can unwrap whichever it finds without a null check that
// could panic on a table typo.
comptime {
    for (dispatch_table) |entry| {
        if ((entry.handler == null) == (entry.outcome_handler == null)) {
            @compileError("dispatch table entry '" ++ entry.names[0] ++
                "' must set exactly one of handler / outcome_handler");
        }
    }
}

/// One dispatched call's output, plus whether the tool itself reported
/// failure. Only a tool that HAS a failure channel of its own can set the
/// flag -- today that is an MCP server marking a result `isError: true`.
/// Everything else returns `false` and is judged, as before, by the
/// permission/execution state the caller already tracks.
pub const DispatchOutcome = struct {
    text: []u8,
    is_error: bool = false,
    /// True when the tool STARTED EXECUTING and then failed -- the documented
    /// `PostToolUseFailure` trigger. Deliberately separate from `is_error`:
    /// `is_error` is the tool-protocol error flag that marks the model-facing
    /// `tool_result` block, and a non-zero shell exit is an ordinary result
    /// the model reads and reasons about, not a protocol-level error result.
    /// Conflating the two would relabel every failing command's `tool_result`.
    run_failed: bool = false,
    /// The child process's exit status, for a tool that ran one and reached a
    /// normal exit. Null for every tool with no process of its own, and for a
    /// run that ended some other way (timeout, signal, cancellation).
    exit_code: ?i32 = null,
};

pub fn dispatch(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    req: ToolExecutionRequest,
) ![]u8 {
    const outcome = try dispatchDetailed(allocator, mcp, req);
    return outcome.text;
}

/// `dispatch`, but also reporting whether the tool reported its own failure.
/// Callers that build a `tool_result` block use this one so an MCP
/// `isError: true` is not presented to the model as a successful call.
pub fn dispatchDetailed(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    req: ToolExecutionRequest,
) !DispatchOutcome {
    // Before this tool runs, hand over any answer that has arrived for an MCP
    // call automatic backgrounding moved off an earlier turn. This is the
    // delivery half of "moved to a background task": every tool call is a
    // chance for the abandoned pipe to be read, and the answer is recorded on
    // the task the model was told to poll. Costs one `poll` syscall per
    // detached session, and nothing at all when there are none.
    if (mcp) |client| deliverMovedMcpCallAnswers(allocator, client, req.cwd);

    // The opt-in `tool_limit_*` caps, from the loaded config, for every command
    // this call may start. A call with no config (the API server, tests) keeps
    // whatever was installed last; the default is no cap.
    if (req.config_ctx) |cfg| resource_limits.installToolLimits(.{
        .cpu_seconds = cfg.tool_limit_cpu_seconds,
        .memory_mb = cfg.tool_limit_memory_mb,
        .processes = cfg.tool_limit_processes,
        .open_files = cfg.tool_limit_open_files,
    });

    for (dispatch_table) |entry| {
        if (matchesName(req.name, entry.names)) {
            if (entry.outcome_handler) |run| {
                var outcome = try run(allocator, mcp, req);
                if (entry.run_status) |read| {
                    const status = read(allocator, outcome.text);
                    outcome.run_failed = outcome.run_failed or status.failed;
                    outcome.exit_code = status.exit_code;
                }
                return outcome;
            }
            const text = try entry.handler.?(allocator, mcp, req);
            const status = if (entry.run_status) |read| read(allocator, text) else shell_tool.RunStatus{};
            return .{ .text = text, .run_failed = status.failed, .exit_code = status.exit_code };
        }
    }

    // Canonical `mcp__server__tool` names plus the legacy `mcp::server::tool`
    // form (kept for one release so saved registries / in-flight sessions keep
    // working) both route to the dynamic MCP handler.
    if (std.mem.startsWith(u8, req.name, "mcp__") or std.mem.startsWith(u8, req.name, "mcp::")) {
        const outcome = try invokeMcpDynamic(allocator, mcp, req);
        // "or an MCP tool returned an error result" is the second half of the
        // documented PostToolUseFailure trigger, so an `isError: true` result
        // is a ran-and-failed call as well as a protocol error result.
        return .{ .text = outcome.text, .is_error = outcome.is_error, .run_failed = outcome.is_error };
    }

    // An unknown tool name never started executing, and the docs are explicit
    // that such a rejection "fire[s] neither PreToolUse nor
    // PostToolUseFailure" -- so `is_error` (the model-facing result flag) but
    // not `run_failed`.
    return .{
        .text = try std.fmt.allocPrint(allocator, "error: unknown tool '{s}'. Use a known tool name.", .{req.name}),
        .is_error = true,
    };
}

const matchesName = parse_helpers.matchesAnyName;

/// Default and max shell-tool timeouts, in seconds, resolved once
/// per call. Env-var precedence matches the reference convention:
///
///   ZCODE_BASH_DEFAULT_TIMEOUT_MS  (preferred)
///   BASH_DEFAULT_TIMEOUT_MS        (Claude-Code-compat)
///
///   ZCODE_BASH_MAX_TIMEOUT_MS      (preferred)
///   BASH_MAX_TIMEOUT_MS            (Claude-Code-compat)
///
/// Values are ms in the env var (matching the reference), converted
/// to seconds here because our shell.zig runs on second-granularity
/// timeouts. Anything below 1000ms rounds up to 1s so a user can't
/// set an effectively-zero timeout via a typo.
///
/// Fallback: 120s default / 600s max -- the same baselines our
/// source previously hardcoded.
const ShellTimeoutBounds = struct {
    default_secs: usize,
    max_secs: usize,
};

fn bashTimeoutBounds() ShellTimeoutBounds {
    const fallback_default_secs: usize = 120;
    const fallback_max_secs: usize = 600;

    const default_ms = firstEnv(&.{ "ZCODE_BASH_DEFAULT_TIMEOUT_MS", "BASH_DEFAULT_TIMEOUT_MS" });
    const max_ms = firstEnv(&.{ "ZCODE_BASH_MAX_TIMEOUT_MS", "BASH_MAX_TIMEOUT_MS" });

    const default_secs = msToSecsOrFallback(default_ms, fallback_default_secs);
    var max_secs = msToSecsOrFallback(max_ms, fallback_max_secs);

    // Max must be >= default so a misconfigured pair (e.g. default
    // set higher than max) doesn't produce a non-monotonic clamp.
    // Matches the reference's Math.max(parsed, getDefaultBashTimeoutMs(env))
    // in getMaxBashTimeoutMs.
    if (max_secs < default_secs) max_secs = default_secs;

    return .{ .default_secs = default_secs, .max_secs = max_secs };
}

fn firstEnv(names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        if (@import("../core/env.zig").getenv(name)) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
    }
    return null;
}

fn msToSecsOrFallback(ms_raw: ?[]const u8, fallback_secs: usize) usize {
    if (ms_raw) |s| {
        const parsed = std.fmt.parseInt(usize, s, 10) catch return fallback_secs;
        if (parsed == 0) return fallback_secs;
        // Cap at one year of ms so a hostile / typo'd env var like
        // `ZCODE_BASH_MAX_TIMEOUT_MS=99999999999999999999...` (parses
        // up to usize::max on 64-bit) cannot overflow the
        // `parsed + 999` round-up below. Without the cap, ReleaseFast
        // wrapped to 998 (yielding a 1-second timeout, the opposite
        // of what the user asked for), and safe builds panicked.
        const ONE_YEAR_MS: usize = 365 * 24 * 60 * 60 * 1000;
        const safe_ms = if (parsed > ONE_YEAR_MS) ONE_YEAR_MS else parsed;
        // Round up so `500ms` doesn't collapse to 0 seconds.
        return @max(@as(usize, 1), (safe_ms + 999) / 1000);
    }
    return fallback_secs;
}

/// Resolve the Bash tool timeout from the two possible field shapes
/// the model might emit.
///
/// - `timeout_seconds` (our canonical, value in seconds)
/// - `timeout` / `timeout_ms` (reference Claude Code schema, value
///   in MILLISECONDS per src/tools/BashTool/BashTool.tsx)
///
/// Before the unit-aware fix, `timeout: 120000` (meaning 2 minutes
/// in ms) was treated as 120000 SECONDS = 33 hours, then clamped
/// to the 10-min max and executed as a 10-min wait instead of the
/// 2 min the model actually asked for. A 5x overshoot on every
/// such call.
///
/// Precedence: if `timeout_seconds` is set, use it as-is. If only
/// the ms-valued field is set, convert ms to seconds with
/// round-up (so sub-second ms values don't collapse to 0s and
/// disable the timeout entirely). Fall back to
/// `bounds.default_secs` when neither is set.
pub fn resolveShellTimeout(
    timeout_seconds_raw: ?[]const u8,
    timeout_ms_raw: ?[]const u8,
    bounds: ShellTimeoutBounds,
) usize {
    if (timeout_seconds_raw) |s| {
        return @min(parseUsize(s, bounds.default_secs), bounds.max_secs);
    }
    if (timeout_ms_raw) |s| {
        const ms = parseUsize(s, 0);
        if (ms == 0) return bounds.default_secs;
        // Cap before the `+ 999` round-up to defeat usize overflow
        // from a model passing timeout_ms = usize::max in tool args.
        // Same defense pattern as bashTimeoutBounds (see comment
        // there). One year of ms is well past anything legitimate.
        const ONE_YEAR_MS: usize = 365 * 24 * 60 * 60 * 1000;
        const safe_ms = if (ms > ONE_YEAR_MS) ONE_YEAR_MS else ms;
        // Round up so a 500ms value doesn't collapse to 0 seconds,
        // which would disable the timeout entirely and hang on
        // blocking commands.
        const secs = @max(@as(usize, 1), (safe_ms + 999) / 1000);
        return @min(secs, bounds.max_secs);
    }
    return bounds.default_secs;
}

// --- Shell / File / Git core handlers ---

fn handleShell(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const cmd = getArg(req.args, "command") orelse req.args;
    const timeout_bounds = bashTimeoutBounds();
    const timeout = resolveShellTimeout(
        getArg(req.args, "timeout_seconds"),
        getArg(req.args, "timeout_ms") orelse getArg(req.args, "timeout"),
        timeout_bounds,
    );
    // run_in_background is the canonical schema field, but models
    // from several providers consistently emit `background: true`
    // instead -- it's the more natural JSON key name for what the
    // field does. When we silently ignored the synonym, foreground
    // execution of blocking servers (python3 -m http.server,
    // node, etc.) hung for the full timeout, then the model
    // retried with the same args, then the agent flagged it as
    // "stuck repeating the same response" -- a deeply confusing
    // user experience for what is really a field-name mismatch.
    //
    // Accept both names to make the tool forgiving. The canonical
    // name stays `run_in_background` in the schema so trained
    // Claude Code models keep working; the alias rescues the rest.
    //
    // The pair lives in `arg_parse.ARG_ALIAS_GROUPS` and is resolved through
    // it, because `core/permission_rules` gates this field by name: while the
    // two sides kept their own lists, a `Bash(run_in_background:true)` deny
    // rule read nothing on a `background: true` call and the backgrounded
    // command ran. One list, both ends.
    const bg_raw = args.primaryAliasArg(req.args, "run_in_background") orelse "false";
    const bg = parseBool(bg_raw);
    if (bg) {
        // The background path owns the command's output file and tells the
        // model to `Read` it. A command that redirects its own stdout, or
        // backgrounds itself a second time with `&`, makes that report
        // false, so it is refused here rather than started and mis-reported.
        // See `bash_security.backgroundOutputConflict`.
        if (bash_security.backgroundOutputConflict(cmd)) |reason| {
            return std.fmt.allocPrint(
                allocator,
                "[background_task_started=false]\nerror: {s}\n",
                .{reason},
            );
        }
        // A backgrounded command is still an invocation, so it is charged
        // against CLAUDE_CODE_SCRIPT_CAPS exactly like a foreground one. The
        // foreground path charges inside `shell_tool.runWithSnapshotEnvAndTools`;
        // this branch never reaches it, so it charges here instead.
        switch (try shell_tool.chargeScriptCaps(allocator, cmd)) {
            .allowed => {},
            .refused => |cap| {
                defer allocator.free(cap.key);
                return shell_tool.formatScriptCapRefusal(allocator, cap.key, cap.limit);
            },
        }
        const title_owned = backgroundShellTitle(allocator, cmd) catch null;
        defer if (title_owned) |buf| allocator.free(buf);
        const title = title_owned orelse "shell background task";
        const sandboxed_command = try shell_tool.buildBackgroundCommandStringWithSnapshot(allocator, req.cwd, cmd, req.sandbox_profile, req.shell_snapshot_path, req.extra_dirs);
        defer allocator.free(sandboxed_command);
        const raw = try ext_tool.taskRun(allocator, req.cwd, null, title, sandboxed_command, "background shell command", "shell", "normal", "");
        defer allocator.free(raw);
        return renderManagedBackgroundShellStart(allocator, raw, req.collects_background_outcome);
    }
    // settings-02: apply the `[env]` config table to the spawned shell when
    // a runtime config is plumbed through. Empty slice (no config) preserves
    // the historical inherit-the-raw-process-env behavior.
    const settings_env: []const config_mod.EnvPair = if (req.config_ctx) |c| c.settings_env.items else &.{};
    // settings.json `bashOutputMaxChars`: when set it sizes the inline
    // ceiling and the read-back window together and outranks
    // BASH_MAX_OUTPUT_LENGTH. 0 (no config, or the setting absent) keeps the
    // env-var-governed default.
    const limits: shell_tool.OutputLimits = .{
        .max_chars = if (req.config_ctx) |c| c.bash_output_max_chars else 0,
    };
    const child_env: shell_tool.ChildEnv = .{ .settings_env = settings_env, .session_id = req.session_id };
    const output = try shell_tool.runWithSnapshotEnvAndTools(allocator, req.cwd, cmd, timeout, req.sandbox_profile, req.shell_snapshot_path, child_env, limits, req.search_tools, req.extra_dirs);
    errdefer allocator.free(output);
    try creditBashFileView(allocator, req.cwd, cmd, output);
    return output;
}

/// Credit a `cat`/`head`/`grep`-style Bash command as a read of the file it
/// printed, so a following Edit or Write on that file is not refused for want
/// of a Read.
///
/// Documented (tools reference, Edit tool behavior): "Claude can also edit a
/// file without a separate Read after viewing it with a Bash command such as
/// `cat` or `grep`. Those commands are `cat`, `nl`, `bat`, `batcat`, `head`,
/// `tail`, `sed -n 'X,Yp'`, `grep`, `egrep`, `fgrep`, and `rg`, each run on
/// one file with no pipes or redirects. If the command printed none of the
/// file's text, as when a search matches nothing, the read-before-edit check
/// still applies." Write says the same: "Viewing the file with Bash also
/// satisfies this requirement under the same rules."
///
/// zcode recorded a read only from its OWN file tools, so a session that
/// looked at a file with `cat` -- which is what a model does when it wants
/// the raw bytes rather than numbered lines -- then had every Write to it
/// refused with "has not been read yet in this session", for a file it had
/// just displayed in full.
///
/// Two conditions here, both read off the shell result's own contract fields
/// rather than by re-parsing its text: the command EXITED 0, and it printed
/// something. `[noOutputExpected=true]` is emitted exactly when a successful
/// command wrote nothing to stdout or stderr, which is one of the documented
/// "printed none of the file's text" cases (a `grep` that matched nothing).
///
/// They are NOT the whole rule, and must not be read as if they were. A
/// `grep -c`/`-l`/`-L`, an `rg -c`/`-l` or a `sed -n '$='` also prints none of
/// the file's text, yet exits 0 and prints a count or a filename, so both
/// gates here wave it through. The commands that summarise instead of showing
/// are refused structurally, inside `bash_file_access.viewedFile`, which is
/// the only place that knows what each flag means.
fn creditBashFileView(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    output: []const u8,
) !void {
    if (std.mem.indexOf(u8, output, "[exit_code=0]") == null) return;
    if (std.mem.indexOf(u8, output, "[noOutputExpected=true]") != null) return;

    const viewed = try bash_file_access.viewedFile(allocator, command) orelse return;
    defer allocator.free(viewed);

    const helpers = @import("helpers.zig");
    const abs = helpers.normalizePath(allocator, cwd, viewed) catch return;
    defer allocator.free(abs);
    // Only an existing regular file: a `grep` over a path that no longer
    // exists, or over a directory, viewed no file's contents.
    const st = std.Io.Dir.cwd().statFile(rt.io, abs, .{}) catch return;
    if (st.kind != .file) return;

    file_tool.trackerRecordRead(allocator, abs);
}

/// Render the `[background_task_started=true]` result AND start accounting for
/// the command, which are one step rather than two.
///
/// A `run_in_background` command is double-forked away through `nohup`
/// (`task.spawnDetachedScript`), so it is not this process's child: there is
/// no handle to wait on and no SIGCHLD to hear. Until this registration
/// existed, the documented "a run in non-interactive mode with the `-p` flag
/// stays open after its result until that command exits" was implemented for
/// the OTHER way a command gets backgrounded (a foreground command moved along
/// at its timeout) and was a pure race here: whether the command's effects
/// landed before the process exited depended on machine load, which made the
/// same commit pass on an idle box and fail on a loaded two-core CI runner.
///
/// Registering the pid is what turns that race into a wait -- see
/// `core/detached_commands.zig`.
///
/// The envelope is also the one place the retrieval affordance is either kept
/// or broken. It used to say `[background_output=<path>]` -- here is the file
/// with the command's output -- and then `[noOutputExpected=true]` on the very
/// next line, which is the opposite statement, followed by a verbatim re-dump
/// of the `id=/pid=/status=/output=` block the three bracket lines above had
/// just reported. A model reading that has been told the output both exists
/// and does not, twice over, which is how "`Read` the path if you need to see
/// it -- no other tool is needed" (the Bash description) turns into a hunt
/// through ToolSearch and TaskGet. There is output; it is in a file; say that
/// once.
fn renderManagedBackgroundShellStart(
    allocator: std.mem.Allocator,
    raw: []const u8,
    collects_outcome: bool,
) ![]u8 {
    const task_id = fieldValue(raw, "id") orelse "";
    const output_path = fieldValue(raw, "output") orelse "";
    const pid_text = fieldValue(raw, "pid") orelse "";
    if (pid_text.len > 0) {
        if (std.fmt.parseInt(i64, pid_text, 10)) |pid| {
            _ = detached_commands.adopt(pid);
        } else |_| {}
    }
    // `taskRun` answers with a failure sentence instead of a field block when
    // it could not start the command ("task command is empty", "task already
    // running", ...). It has no id and no log, so dressing it up as a started
    // background task would be a lie; pass it through as what it is.
    if (task_id.len == 0 or output_path.len == 0) {
        return std.fmt.allocPrint(
            allocator,
            "[background_task_started=false]\n{s}\n",
            .{raw},
        );
    }
    // bench-r19 background-process: the last sentence used to be "nothing has
    // to be polled, because you are re-invoked when the command exits", which
    // told the model its work here was done. In a `--print` run it then ended
    // the turn on a promise ("I'll confirm once the build finishes") that no
    // later turn existed to keep. The run now really does wait and take one
    // more turn (`agent_runtime.zig`), so the claim is true -- but it has to
    // say what that turn is for, or it still reads as "do nothing".
    //
    // `[background_task_pid=]` stays, because `TaskStop` and the user's own
    // `/tasks` view need it, and it is now labelled: every live run that saw
    // this envelope tried `kill -0`/`ps -p` on that pid and was told the
    // command had already exited. A pid that is not a liveness handle must
    // not be offered as the way to check.
    //
    // bench-r21 fix-up: the reason this sentence gave was the shell sandbox,
    // which is now opt-in and off by default -- so "refused by the shell
    // sandbox" is false in a default session, where `ps -p <pid>` is
    // auto-allowed as a read-only command and answers. The reason that holds
    // in every session is what the pid IS: the wrapper shell zcode started
    // and kept for `TaskStop`, not the command, with the task's output file
    // as the record of what the command did. The sandbox stays named as the
    // case where the probe cannot even be attempted.
    // bench-r19 fix-up: the extra turn is promised ONLY to the run that takes
    // it. The loop's hold is gated on a non-interactive run at depth 0
    // (`agent_tools.runCollectsBackgroundOutcome`), so in an interactive REPL
    // and in every subagent the unconditional sentence was false -- and a
    // false "you will be given a turn for this" is exactly the sentence that
    // made the model end its turn on a promise in the first place. The other
    // arm keeps the instruction that is true everywhere: read the file before
    // reporting a result.
    const collection_sentence: []const u8 = if (collects_outcome)
        "It keeps running until it exits, this run stays open for it, and you then get one more turn to report the outcome -- " ++
            "so carry on with other work now, and when that turn comes `Read` the output file and say what the command actually did rather than what you expected. "
    else
        "It keeps running until it exits, so carry on with other work now -- and before you report what it did, `Read` the output file and say what is actually in it: " ++
            "do not report a result you have not read, and do not end your turn promising one.\n" ++
            "If you need the outcome in THIS turn, keep working and `Read` the file again later in the turn rather than waiting in the foreground. ";

    return std.fmt.allocPrint(
        allocator,
        "[background_task_started=true]\n[background_task_id={s}]\n[background_task_pid={s}]\n[background_output={s}]\n" ++
            "The command is running detached and its output -- stdout and stderr -- is being captured to the path above. " ++
            "`Read` that path when you want to see it; no other tool is needed. " ++
            "{s}" ++
            "The pid above is the wrapper shell, for stopping the command (TaskStop id={s}), NOT for checking on it: it is not a liveness handle, and under an OS sandbox profile a `ps`/`kill -0` on it is refused and looks exactly like a command that has already exited. Read the output file instead.\n",
        .{ task_id, pid_text, output_path, collection_sentence, task_id },
    );
}

fn fieldValue(text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, key) and line.len > key.len and line[key.len] == '=') {
            return std.mem.trim(u8, line[key.len + 1 ..], " \t\r\n");
        }
    }
    return null;
}

fn backgroundShellTitle(allocator: std.mem.Allocator, command: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    const excerpt = if (trimmed.len > 72) trimmed[0..72] else trimmed;
    return std.fmt.allocPrint(allocator, "shell: {s}", .{excerpt});
}

fn handleFileRead(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    // `file_path` is the reference schema's field name
    // (claude-code-main/src/tools/FileReadTool). Models trained on
    // that schema silently failed with "missing arg: path" unless
    // we accept both. Same pattern as handleFileEdit from pass #339.
    const path = args.primaryPathArg(req.args) orelse
        return missingArg(allocator, "path");
    const cap = resolveReadMaxBytes();
    // The documented whole-file budget IS the cap (256 KB by default). This
    // used to default to 64 KB, so an unparameterised Read stopped a quarter
    // of the way into the documented limit -- and, before the limit became a
    // refusal, did so with nothing but a footer to say it had.
    const requested = parseUsize(getArg(req.args, "max_bytes"), cap);
    const max_bytes = @min(requested, cap);
    // tools-19: `pages` is the reference's PDF page-range parameter (e.g.
    // "1-5"). zcode already implements PDF page extraction by reusing the
    // `offset`/`limit` integer parameters as page_start/page_count
    // (file.zig readRange -> readPdfAsText); `pages` is parsed here into
    // that same offset/limit pair rather than treating PDF paging as
    // unbuilt. Explicit offset/limit still win if both are given.
    var offset = parseUsize(getArg(req.args, "offset"), 0);
    var limit = parseUsize(getArg(req.args, "limit"), 0);
    if (offset == 0 and limit == 0) {
        if (getArg(req.args, "pages")) |pages_range| {
            if (parsePageRange(pages_range)) |range| {
                offset = range.start;
                limit = range.count;
            }
        }
    }
    // The documented `allow_large` escape hatch: with it set, the read is
    // sized against the room left in the session's context window rather than
    // against `resolveReadMaxBytes` and the token cap. Without the parameter
    // a user who asks for a whole 350 KB file gets a refusal and a paging
    // loop, which is the one case the parameter exists for.
    const allow_large = parseBool(getArg(req.args, "allow_large") orelse "false");
    return file_tool.readRangeOpts(allocator, req.cwd, path, max_bytes, offset, limit, .{
        .allow_large = allow_large,
    });
}

/// tools-19: parse a PDF page range like "5" (single page) or "1-5"
/// (inclusive range) into a (start, count) pair matching readRange's
/// offset/limit page semantics. Returns null for anything unparseable so the
/// caller falls back to reading the whole document.
const PageRange = struct { start: usize, count: usize };
fn parsePageRange(raw: []const u8) ?PageRange {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.indexOfScalar(u8, trimmed, '-')) |dash| {
        const start = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed[0..dash], " \t"), 10) catch return null;
        const end = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed[dash + 1 ..], " \t"), 10) catch return null;
        if (end < start) return null;
        // Saturating: `pages: "0-18446744073709551615"` from a model used to
        // overflow usize here (a panic in ReleaseSafe).
        return .{ .start = start, .count = (end - start) +| 1 };
    }
    const page = std.fmt.parseInt(usize, trimmed, 10) catch return null;
    return .{ .start = page, .count = 1 };
}

fn handleFileWrite(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    // `file_path` is the reference schema's field name
    // (claude-code-main/src/tools/FileWriteTool).
    const path = args.primaryPathArg(req.args) orelse
        return missingArg(allocator, "path");
    const content = getArg(req.args, "content") orelse return missingArg(allocator, "content");
    const append_mode = parseBool(getArg(req.args, "append") orelse "false");
    return file_tool.writeApproved(allocator, req.cwd, path, content, append_mode, req.path_safety_approved, writeContainment(req)) catch |err| switch (err) {
        error.WriteRequiresPriorRead => std.fmt.allocPrint(
            allocator,
            "write failed: file '{s}' already exists and has not been read yet in this session. Call Read('{s}') first so the tool can verify you're not clobbering external changes. Use append=true to add without reading, or set ZCODE_SKIP_READ_BEFORE_EDIT=1 to bypass this check.",
            .{ path, path },
        ),
        error.WriteStaleMtime => std.fmt.allocPrint(
            allocator,
            "write failed: file '{s}' was modified externally after you Read it. Call Read('{s}') again to observe the current contents before overwriting. Set ZCODE_SKIP_READ_BEFORE_EDIT=1 to bypass this check.",
            .{ path, path },
        ),
        error.WriteTargetIsDirectory => std.fmt.allocPrint(
            allocator,
            "write failed: '{s}' is a directory, not a file. Write operates on a file path -- pick a filename inside it (e.g. '{s}/NOTES.md').",
            .{ path, path },
        ),
        error.WriteContentTooLarge => std.fmt.allocPrint(
            allocator,
            "write failed: content for '{s}' is {d} bytes, exceeding the {d}-byte Write cap. Split the content across multiple Write/Edit calls, or bump ZCODE_FILE_WRITE_MAX_BYTES if you genuinely need to emit a larger file.",
            .{ path, content.len, file_tool.WRITE_MAX_BYTES_DEFAULT },
        ),
        error.WritePathChangedAfterCheck => pathChangedRefusal(allocator, path),
        else => err,
    };
}

/// The roots a file write is held to while it happens (`file_tool
/// .Containment`): the working directory and the session's added
/// directories, unless the profile has no workspace boundary at all.
fn writeContainment(req: ToolExecutionRequest) ?file_tool.Containment {
    if (sandbox_mod.isDangerProfile(req.sandbox_profile)) return null;
    return .{ .cwd = req.cwd, .extra_dirs = req.extra_dirs, .confirmed = req.workspace_contained };
}

fn pathChangedRefusal(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "write failed: a directory on the path to '{s}' changed after the path was checked and now leads outside the working directories, so nothing was written. Check for a symlink that a running command replaced, then try again.",
        .{path},
    );
}

fn handleFileEdit(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    // `file_path` / `old_string` / `new_string` / `replace_all` are the
    // field names claude-code-main/src/tools/FileEditTool uses. When a
    // model trained on that schema emits those names, we silently drop
    // them and fail with "missing arg: find" unless we treat them as
    // synonyms. Same pattern as Bash `run_in_background` / `background`.
    const path = args.primaryPathArg(req.args) orelse
        return missingArg(allocator, "path");
    const find_text = getArg(req.args, "find") orelse
        getArg(req.args, "old_string") orelse
        return missingArg(allocator, "find");
    const replace_text = getArg(req.args, "replace") orelse
        getArg(req.args, "new_string") orelse
        "";
    const replace_all = parseBool(
        getArg(req.args, "all") orelse
            getArg(req.args, "replace_all") orelse
            "false",
    );
    return file_tool.editApproved(allocator, req.cwd, path, find_text, replace_text, replace_all, req.path_safety_approved, writeContainment(req)) catch |err| switch (err) {
        error.WritePathChangedAfterCheck => pathChangedRefusal(allocator, path),
        else => err,
    };
}

fn handleFileMultiEdit(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    // MultiEdit is the reference's batched-edit tool: apply a list of
    // old_string/new_string pairs to a single file atomically. If any
    // edit fails, the file on disk is untouched. Ports
    // claude-code-main/src/tools/MultiEditTool/MultiEditTool.ts.
    const path = args.primaryPathArg(req.args) orelse
        return missingArg(allocator, "path");
    const edits_json = getArg(req.args, "edits") orelse
        return missingArg(allocator, "edits");
    return file_tool.multiEditApproved(allocator, req.cwd, path, edits_json, req.path_safety_approved, writeContainment(req)) catch |err| switch (err) {
        error.WritePathChangedAfterCheck => pathChangedRefusal(allocator, path),
        else => err,
    };
}

fn handleGitStatus(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return git_tool.status(allocator, req.cwd);
}

fn handleGitApply(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const patch = getArg(req.args, "patch") orelse return missingArg(allocator, "patch");
    return git_tool.applyPatch(allocator, req.cwd, patch);
}

// --- Extended tool handlers ---

fn handleGlob(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const pattern = getArg(req.args, "pattern") orelse return missingArg(allocator, "pattern");
    const search_path = getArg(req.args, "path") orelse ".";
    const max_results = parseUsize(getArg(req.args, "max_results"), 200);
    return ext_tool.glob(allocator, req.cwd, pattern, search_path, max_results);
}

fn handleGrep(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const pattern = getArg(req.args, "pattern") orelse return missingArg(allocator, "pattern");
    const search_path = getArg(req.args, "path") orelse ".";
    const max_results = parseUsize(getArg(req.args, "max_results"), 200);
    // `-i` is the reference's spelling of case-insensitivity, in the same
    // style as the `-A`/`-B` this handler already accepts. Reading only
    // `ignore_case` meant `{"pattern":"Foo","-i":true}` ran a case-SENSITIVE
    // search with no error, so the model concluded the symbol did not exist.
    const ignore_case = parseBool(getArg(req.args, "ignore_case") orelse
        getArg(req.args, "-i") orelse "false");
    const multiline = parseBool(getArg(req.args, "multiline") orelse "false");
    // `-C` likewise: the symmetric-context flag's reference spelling.
    const context_lines = parseUsize(getArg(req.args, "context") orelse getArg(req.args, "-C"), 0);
    // Args ported from claude-code-main/src/tools/GrepTool:
    //   glob        -- rg --glob filter ("*.zig", "*.{ts,tsx}")
    //   type        -- rg --type filter ("zig", "py", "rust")
    //   output_mode -- rg output shape: content (lines with matches),
    //                  files_with_matches (-l, path list only, THE
    //                  DEFAULT when omitted per the reference), count
    //                  (-c, per-file match counts). Huge context-budget
    //                  lever for the model on repo-wide searches.
    const glob = getArg(req.args, "glob") orelse "";
    const type_filter = getArg(req.args, "type") orelse "";
    // tools-20: the reference defaults output_mode to "files_with_matches"
    // when omitted (the previous zcode default was "content", the reverse).
    // An explicit "content" (or any other recognized spelling) still works
    // unchanged -- only the omitted-field default flipped.
    const output_mode_raw = getArg(req.args, "output_mode") orelse "files_with_matches";
    // An unrecognised value used to be coerced to content mode, so a typo
    // (or `output_mode:"-n"`) silently answered a different question than
    // the one asked. Say so instead.
    if (!@import("grep.zig").OutputMode.isKnown(output_mode_raw)) {
        return std.fmt.allocPrint(
            allocator,
            "error: unknown output_mode '{s}'. Use 'content' (matching lines), 'files_with_matches' (paths only, the default) or 'count' (per-file match counts).",
            .{output_mode_raw},
        );
    }
    const output_mode = @import("grep.zig").OutputMode.fromString(output_mode_raw);
    // tools-20: -A/-B (asymmetric context) take priority over the symmetric
    // `context` (-C) when either is set; head_limit/offset paginate the
    // combined output client-side.
    const before_lines = parseUsize(getArg(req.args, "-B") orelse getArg(req.args, "before"), 0);
    const after_lines = parseUsize(getArg(req.args, "-A") orelse getArg(req.args, "after"), 0);
    const head_limit = parseUsize(getArg(req.args, "head_limit"), 0);
    const offset = parseUsize(getArg(req.args, "offset"), 0);
    return ext_tool.grep(allocator, req.cwd, pattern, search_path, max_results, ignore_case, multiline, context_lines, glob, type_filter, output_mode, before_lines, after_lines, head_limit, offset);
}

fn handleWebFetch(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const url = getArg(req.args, "url") orelse return missingArg(allocator, "url");
    const max_bytes = parseUsize(getArg(req.args, "max_bytes"), 32 * 1024);
    // Phase 9 Task 1: when the model supplies a `prompt`, the fetched page is
    // summarized by a small/fast model to answer it. Absent a prompt (or absent
    // the model-call plumbing), behavior is unchanged (raw stripped content).
    const prompt = getArg(req.args, "prompt");
    return ext_tool.webFetch(allocator, req.cwd, url, max_bytes, prompt, req.web_fetch_ctx);
}

/// Phase 9 Task 8 (tools-07): model-facing Config tool. Omitting `value` reads a
/// setting (read-only, auto-allowed by the policy classifier); a present `value`
/// writes it (the classifier routes that through the normal approval path). The
/// mutable runtime config arrives via `req.config_ctx`.
fn handleConfigTool(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const setting = getArg(req.args, "setting") orelse return missingArg(allocator, "setting");
    const value = getArg(req.args, "value");
    return config_tool.run(allocator, req.config_ctx, setting, value);
}

/// Phase 9 Task 11 (tools-09): StructuredOutput. The model passes the final
/// structured object as the tool's arguments; we validate the whole args object
/// against the active response schema and, on success, return the canonical
/// structured JSON which the one-shot `--json` path emits as the final output.
/// On a schema mismatch we return the `Output does not match required schema:`
/// message so the model retries. The args JSON IS the candidate object.
fn handleStructuredOutput(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const candidate = try structuredOutputCandidate(allocator, req.args);
    defer allocator.free(candidate);
    return structured_output.run(allocator, req.response_schema, candidate);
}

/// The StructuredOutput tool's arguments as a JSON object.
///
/// This tool is the one whose arguments ARE the document, so it has to see
/// them as JSON. Everything upstream has already flattened them: a provider's
/// native `tool_use.input` object is rewritten into zcode's `key=value;...`
/// mini-format by `core/parse_json.parseNativeToolCallsJson`, so what arrives
/// here is `functions=["alpha","beta"]`, not `{"functions":["alpha","beta"]}`.
/// Rejecting anything not starting with `{` therefore rejected every REAL
/// call: the tool answered "expected a JSON object as the tool arguments" to
/// a model that had sent exactly that, the agent loop retried, and the run
/// burned its whole structured-output budget on byte-identical requests.
///
/// `core/args_json.toJsonObject` is the single inverse of that flattening
/// (and passes an args string that is already a JSON object straight
/// through), so this is a lookup, not a second parser.
fn structuredOutputCandidate(allocator: std.mem.Allocator, raw_args: []const u8) ![]u8 {
    return args_json.toJsonObject(allocator, raw_args);
}

fn handleWebSearch(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const query = getArg(req.args, "query") orelse getArg(req.args, "q") orelse return missingArg(allocator, "query");
    const max_bytes = parseUsize(getArg(req.args, "max_bytes"), 32 * 1024);

    const allowed = try ext_tool.parseDomainList(allocator, getArg(req.args, "allowed_domains"));
    defer {
        for (allowed) |d| allocator.free(d);
        allocator.free(allowed);
    }
    const blocked = try ext_tool.parseDomainList(allocator, getArg(req.args, "blocked_domains"));
    defer {
        for (blocked) |d| allocator.free(d);
        allocator.free(blocked);
    }

    return ext_tool.webSearch(allocator, req.cwd, query, max_bytes, allowed, blocked);
}

fn handleNotebookEdit(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const notebook_tool = @import("notebook.zig");
    // `notebook_path` is the reference schema's field name
    // (claude-code-main/src/tools/NotebookEditTool).
    const path = args.primaryPathArg(req.args) orelse
        return missingArg(allocator, "path");
    // source is optional only for delete-mode; all other modes
    // need content to either append/insert/replace. `new_source`
    // is the reference schema's field name -- we accept both.
    // An unrecognised `edit_mode` is refused rather than resolved to the
    // default: the default is `replace`, which overwrites the named cell and
    // drops its outputs, so treating `edit_mode="apend"` as "whatever we do
    // by default" would destroy a cell over a typo. Nothing is written.
    const edit_mode = notebook_tool.EditMode.parse(getArg(req.args, "edit_mode")) orelse
        return std.fmt.allocPrint(
            allocator,
            "notebook edit failed: unknown edit_mode '{s}'. Accepted: {s}. Nothing was written to '{s}'.",
            .{
                getArg(req.args, "edit_mode") orelse "",
                notebook_tool.EditMode.accepted_spellings,
                path,
            },
        );
    const source: []const u8 = blk: {
        if (getArg(req.args, "source") orelse
            getArg(req.args, "new_source") orelse
            getArg(req.args, "content")) |s| break :blk s;
        if (edit_mode == .delete) break :blk ""; // unused
        return missingArg(allocator, "source");
    };
    // An ABSENT `cell_type` arrives as the empty string, not as "code".
    // Defaulting it here erased the difference between "the caller asked for
    // a code cell" and "the caller named no type at all", and `insert`
    // documents the second as a refusal: "Requires `cell_type` set to `code`
    // or `markdown`". With the default applied first, a typeless insert wrote
    // a code cell and reported success. `notebookEditAt` owns the per-mode
    // rule -- see `notebook.EditMode.requiresCellType`.
    const cell_type = std.mem.trim(u8, getArg(req.args, "cell_type") orelse "", " \t\r\n");
    // `cell_number` is zcode's 0-based position; `cell_id` is the
    // reference's field, which carries the notebook's OWN nbformat cell
    // identifier (a string). Both land here, so the value is classified
    // rather than forced through `parseUsize(..., 0)` -- that fallback
    // turned `cell_id:"bbb222"` into "cell 0" and destroyed an unrelated
    // cell while reporting success. An unresolvable target is refused by
    // notebookEditAt; nothing is written.
    const target = notebook_tool.CellTarget.parse(
        getArg(req.args, "cell_number") orelse getArg(req.args, "cell_id"),
    );
    return notebook_tool.notebookEditAtContained(allocator, req.cwd, path, source, cell_type, target, edit_mode, writeContainment(req)) catch |err| switch (err) {
        error.WritePathChangedAfterCheck => pathChangedRefusal(allocator, path),
        else => err,
    };
}

// --- Task handlers ---

fn handleTask(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) !DispatchOutcome {
    const action = getArg(req.args, "action") orelse "list";
    if (std.mem.eql(u8, action, "create")) return taskCreate(allocator, req);
    const text = if (std.mem.eql(u8, action, "get"))
        try taskGet(allocator, req)
    else if (std.mem.eql(u8, action, "update"))
        try taskUpdate(allocator, req)
    else if (std.mem.eql(u8, action, "stop"))
        try taskStop(allocator, req)
    else if (std.mem.eql(u8, action, "output"))
        try taskOutput(allocator, req)
    else if (std.mem.eql(u8, action, "run"))
        try taskRun(allocator, req)
    else if (std.mem.eql(u8, action, "poll"))
        try taskPoll(allocator, req)
    else if (std.mem.eql(u8, action, "claim"))
        try taskClaim(allocator, req)
    else
        try ext_tool.taskList(allocator, req.cwd, getArg(req.args, "status"));
    return .{ .text = text };
}

fn handleTaskCreate(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) !DispatchOutcome {
    return taskCreate(allocator, req);
}

fn handleTaskGet(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return taskGet(allocator, req);
}

fn handleTaskUpdate(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return taskUpdate(allocator, req);
}

fn handleTaskList(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return ext_tool.taskList(allocator, req.cwd, getArg(req.args, "status"));
}

fn handleTaskStop(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return taskStop(allocator, req);
}

fn handleTaskOutput(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return taskOutput(allocator, req);
}

fn handleTaskRun(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return taskRun(allocator, req);
}

fn handleTaskClaim(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return taskClaim(allocator, req);
}

fn taskCreate(allocator: std.mem.Allocator, req: ToolExecutionRequest) !DispatchOutcome {
    // tools-24: `subject`/`description` are the reference-exact field names
    // (cc_system_prompt_2.1.261.md: "TaskCreate (subject, description,
    // activeForm, metadata)"); `title`/`summary` stay accepted synonyms.
    // A missing `subject` keeps the plain-text refusal it has always had:
    // only the TaskCreated-hook block is documented to be the tool's *error*,
    // and relabelling argument validation here is a separate question.
    const title = getArg(req.args, "subject") orelse getArg(req.args, "title") orelse
        return .{ .text = try missingArg(allocator, "subject") };
    const summary = getArg(req.args, "description") orelse getArg(req.args, "summary") orelse "";
    const owner = getArg(req.args, "owner") orelse "";
    const priority = getArg(req.args, "priority") orelse "normal";
    const deps = getArg(req.args, "deps") orelse "";
    const command = getArg(req.args, "command");
    // activeForm is the reference field name (TaskCreateTool.ts:22-31); accept
    // the snake_case form too. metadata is a raw JSON object passed through
    // unchanged for the record to validate + store opaquely (swarm-tasks-03/04).
    const active_form = getArg(req.args, "activeForm") orelse getArg(req.args, "active_form") orelse "";
    const metadata = getArg(req.args, "metadata") orelse "";
    // Stored the way it will run: inside the shell sandbox, like a
    // `run_in_background` Bash command. See `taskCommandForRun`.
    const run_command = if (command) |cmd| try taskCommandForRun(allocator, req, cmd) else null;
    defer if (run_command) |cmd| allocator.free(cmd);
    const created = ext_tool.taskCreateWithOptionsDetailed(allocator, req.cwd, title, summary, owner, priority, deps, run_command, active_form, metadata) catch |err| switch (err) {
        error.InvalidTaskMetadata => return .{ .text = try allocator.dupe(u8, "task create failed: metadata must be a JSON object") },
        else => return err,
    };
    // The documented TaskCreated contract: "Claude Code deletes the task and
    // returns your message to Claude as the tool's error." `created.blocked`
    // is set only on that path, so the refusal arrives in the `tool_result`
    // with `is_error: true` instead of reading like a created task.
    return .{ .text = created.text, .is_error = created.blocked };
}

fn taskGet(allocator: std.mem.Allocator, req: ToolExecutionRequest) ![]u8 {
    // tools-24: `taskId` is the reference-exact field name; `id` stays an
    // accepted synonym.
    const id = getArg(req.args, "taskId") orelse getArg(req.args, "id") orelse return missingArg(allocator, "taskId");
    return ext_tool.taskGet(allocator, req.cwd, id);
}

fn taskUpdate(allocator: std.mem.Allocator, req: ToolExecutionRequest) ![]u8 {
    const id = getArg(req.args, "taskId") orelse getArg(req.args, "id") orelse return missingArg(allocator, "taskId");

    // Dependency edges (swarm-tasks-01) are set via TaskUpdate. `addBlocks`
    // (reference-exact; `add_blocks` accepted too) is a comma-separated list
    // of ids that THIS task blocks; `addBlockedBy` (`add_blocked_by`) is a
    // comma-separated list of ids that must complete before this task. Apply
    // the edges before the scalar update so the returned record reflects them.
    try applyDependencyEdges(allocator, req.cwd, id, getArg(req.args, "addBlocks") orelse getArg(req.args, "add_blocks"), true);
    try applyDependencyEdges(allocator, req.cwd, id, getArg(req.args, "addBlockedBy") orelse getArg(req.args, "add_blocked_by"), false);

    return ext_tool.taskUpdate(
        allocator,
        req.cwd,
        id,
        getArg(req.args, "title"),
        getArg(req.args, "summary"),
        getArg(req.args, "status"),
        getArg(req.args, "output"),
        getArg(req.args, "owner"),
    );
}

// Claim a task for an agent (swarm-tasks-02). `owner` is the claiming agent's
// identity; `check_busy=true` additionally refuses the claim when that agent
// already owns another open task. Renders the claim outcome as model-facing
// text mirroring the reference `ClaimTaskResult` reasons.
fn taskClaim(allocator: std.mem.Allocator, req: ToolExecutionRequest) ![]u8 {
    const id = getArg(req.args, "taskId") orelse getArg(req.args, "id") orelse return missingArg(allocator, "taskId");
    const owner = getArg(req.args, "owner") orelse return missingArg(allocator, "owner");
    const check_busy = parseBool(getArg(req.args, "check_busy") orelse "false");

    var result = try ext_tool.claimTask(allocator, req.cwd, id, owner, check_busy);
    defer result.deinit(allocator);

    return switch (result.reason) {
        .ok => std.fmt.allocPrint(allocator, "claimed\nid={s}\nowner={s}", .{ id, owner }),
        .task_not_found => allocator.dupe(u8, "task not found"),
        .already_claimed => std.fmt.allocPrint(allocator, "claim rejected: already claimed by another agent\nid={s}", .{id}),
        .already_resolved => std.fmt.allocPrint(allocator, "claim rejected: task already resolved\nid={s}", .{id}),
        .blocked => blk: {
            const ids = try joinIdList(allocator, result.blocked_by);
            defer allocator.free(ids);
            break :blk std.fmt.allocPrint(allocator, "claim rejected: blocked\nid={s}\nblocked_by={s}", .{ id, ids });
        },
        .agent_busy => blk: {
            const ids = try joinIdList(allocator, result.busy_with);
            defer allocator.free(ids);
            break :blk std.fmt.allocPrint(allocator, "claim rejected: agent busy\nid={s}\nbusy_with={s}", .{ id, ids });
        },
    };
}

// Join an id list into a comma-separated string for model-facing output.
fn joinIdList(allocator: std.mem.Allocator, list: []const []u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    for (list, 0..) |item, idx| {
        if (idx != 0) try out.append(',');
        try out.appendSlice(item);
    }
    return out.toOwnedSlice();
}

// Parse a comma-separated id list and record a dependency edge for each entry.
// When `this_blocks` is true the edge is `blockTask(id, entry)` (this task
// blocks the entry); otherwise it is `blockTask(entry, id)` (this task is
// blocked by the entry).
fn applyDependencyEdges(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    id: []const u8,
    raw: ?[]const u8,
    this_blocks: bool,
) !void {
    const list = raw orelse return;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        const other = std.mem.trim(u8, part, " \t\r\n");
        if (other.len == 0) continue;
        const from_id = if (this_blocks) id else other;
        const to_id = if (this_blocks) other else id;
        const res = ext_tool.blockTask(allocator, cwd, from_id, to_id) catch |err| {
            std.log.debug("task: blockTask({s} -> {s}) failed: {}", .{ from_id, to_id, err });
            continue;
        };
        allocator.free(res);
    }
}

fn taskStop(allocator: std.mem.Allocator, req: ToolExecutionRequest) ![]u8 {
    // `shell_id`/`bash_id` are the reference's field names for the
    // background shell to kill; they name the same thing as zcode's `id`.
    // The group lives in `arg_parse.ARG_ALIAS_GROUPS` so a `BashOutput(id:...)`
    // permission rule covers every spelling this resolves (see
    // `permission_rules.paramRuleMatches`).
    const id = args.primaryAliasArg(req.args, "taskId") orelse
        return missingArg(allocator, "taskId");
    return ext_tool.taskStop(allocator, req.cwd, id);
}

/// True for the reference-facing shell-polling spellings of TaskOutput.
/// Those are read-only by contract, so a `output=` argument on one of them
/// is a mistake -- honouring it would force the task to `done`.
fn isBashOutputAlias(name: []const u8) bool {
    return matchesName(name, &.{ "BashOutput", "BashOutputTool", "bash_output" });
}

fn taskOutput(allocator: std.mem.Allocator, req: ToolExecutionRequest) ![]u8 {
    // `bash_id`/`shell_id` are the reference's field names for the background
    // shell to poll; they name the same thing as zcode's `id`, and the group
    // is resolved through `arg_parse` for the reason `taskStop` gives.
    const id = args.primaryAliasArg(req.args, "taskId") orelse
        return missingArg(allocator, "taskId");
    const new_output = getArg(req.args, "output");
    if (new_output != null and isBashOutputAlias(req.name)) {
        // Writing through this name would force the task to `done` (see
        // task.taskOutput), silently ending a background shell the caller
        // only meant to read. Refuse instead of mutating.
        return std.fmt.allocPrint(
            allocator,
            "error: {s} is read-only -- it polls a background shell's output and cannot set it. Drop the `output` argument (or use TaskOutput/TaskUpdate if you really meant to record a result and mark the task done).",
            .{req.name},
        );
    }
    return ext_tool.taskOutput(
        allocator,
        req.cwd,
        id,
        new_output,
        getArg(req.args, "filter"),
        parseBool(getArg(req.args, "full") orelse "false"),
    );
}

fn taskRun(allocator: std.mem.Allocator, req: ToolExecutionRequest) ![]u8 {
    const command = getArg(req.args, "command") orelse "";
    const task_id = getArg(req.args, "id");
    if (command.len == 0 and task_id == null) return missingArg(allocator, "command or id");
    const title = getArg(req.args, "title") orelse if (command.len > 0) command else "task";
    const summary = getArg(req.args, "summary") orelse "";
    const owner = getArg(req.args, "owner") orelse "";
    const priority = getArg(req.args, "priority") orelse "normal";
    const deps = getArg(req.args, "deps") orelse "";
    const run_command = if (command.len > 0) try taskCommandForRun(allocator, req, command) else try allocator.dupe(u8, "");
    defer allocator.free(run_command);
    return ext_tool.taskRun(allocator, req.cwd, task_id, title, run_command, summary, owner, priority, deps);
}

/// The command line a task runs for a model-supplied `command`: the same
/// plan a `run_in_background` Bash call gets -- the OS sandbox when it is on,
/// `excludedCommands`, the credential floor's scrub, the `tool_limit_*` caps.
///
/// `TaskCreate` and `TaskRun` used to store and spawn the model's text as it
/// was, through `/bin/sh -lc`, so the one tool whose whole job is to run a
/// command left the sandbox behind: under `bypassPermissions` or
/// `--approve-high` a `TaskRun` reached everything a sandboxed `Bash` call is
/// refused. A task created here is stored already wrapped, so a later
/// `TaskRun` by id runs it the same way.
fn taskCommandForRun(allocator: std.mem.Allocator, req: ToolExecutionRequest, command: []const u8) ![]u8 {
    return shell_tool.buildBackgroundCommandStringWithSnapshot(allocator, req.cwd, command, req.sandbox_profile, req.shell_snapshot_path, req.extra_dirs);
}

fn taskPoll(allocator: std.mem.Allocator, req: ToolExecutionRequest) ![]u8 {
    const id = getArg(req.args, "id") orelse return missingArg(allocator, "id");
    return ext_tool.taskPoll(allocator, req.cwd, id);
}

// --- Misc tool handlers ---

fn handleEnterPlanMode(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return ext_tool.enterPlanMode(allocator, req.cwd);
}

fn handleExitPlanMode(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return ext_tool.exitPlanMode(allocator, req.cwd);
}

fn handleAskUserQuestion(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const question = getArg(req.args, "question") orelse req.args;
    // Accept `options` as an alias for `choices`. The reference
    // Claude Code's AskUserQuestion schema uses `options`; models
    // trained on that schema consistently emit `options` even when
    // our schema says `choices`. This fallback rescues them.
    const choices = getArg(req.args, "choices") orelse getArg(req.args, "options") orelse "";
    return ext_tool.askUserQuestion(allocator, question, choices);
}

fn handleSkill(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    // tools-21 / bundled-skills-01: the reference's real contract is
    // {skill, args} with NO `action` field -- a bare `skill` name means
    // "run it". The previous default (`action` omitted -> "list") meant a
    // model calling Skill({skill:"foo"}) exactly per its reference training
    // got back a skill LISTING instead of running "foo". `skill` is now
    // accepted as a synonym for `name`; when `action` is omitted but a
    // skill/name value IS present, default to "run" instead of "list". The
    // explicit action=list|read|run contract keeps working unchanged for
    // callers that still use it.
    const skill_name = getArg(req.args, "skill") orelse getArg(req.args, "name");
    const action = getArg(req.args, "action") orelse if (skill_name != null) "run" else "list";
    return ext_tool.skillAction(allocator, req.cwd, action, skill_name, getArg(req.args, "args"));
}

fn handleCommand(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const action = getArg(req.args, "action") orelse "list";
    return ext_tool.commandAction(allocator, req.cwd, action, getArg(req.args, "name"), getArg(req.args, "args"));
}

fn handleTeamCreate(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    // tools-24: `team_name`/`agent_type`/`model` are the reference-exact
    // field names; `name`/`members` stay accepted synonyms.
    const name = getArg(req.args, "team_name") orelse getArg(req.args, "name") orelse return missingArg(allocator, "team_name");
    const agent_type = getArg(req.args, "agent_type") orelse getArg(req.args, "members") orelse "";
    const model = getArg(req.args, "model") orelse "";
    const description = getArg(req.args, "description") orelse "";
    return ext_tool.teamCreateWithOptions(allocator, req.cwd, name, agent_type, model, description);
}

fn handleTeamDelete(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const name = getArg(req.args, "name") orelse return missingArg(allocator, "name");
    return ext_tool.teamDelete(allocator, req.cwd, name);
}

fn handleSendMessage(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const team = getArg(req.args, "team") orelse return missingArg(allocator, "team");
    const from = getArg(req.args, "from") orelse "agent";
    const to = getArg(req.args, "to") orelse "";
    const message = getArg(req.args, "message") orelse return missingArg(allocator, "message");
    const summary = getArg(req.args, "summary") orelse "";
    return ext_tool.sendMessage(allocator, req.cwd, team, from, to, message, summary);
}

// --- Filesystem extra handlers ---

/// Bypass-immune path-safety floor for the destructive filesystem tools.
///
/// `tools/file.zig` runs `path_safety.check` itself as a hard floor on the
/// write and edit paths, but Move/Copy/Delete went straight to `fs_extra`
/// with no check at all, so `Delete(path=".git/config")` succeeded where the
/// byte-identical `Write` was refused. The gate in `agent_tools.pathSafetyGate`
/// now covers these tools, but it only guards the gated dispatch path --
/// anything reaching `dispatch` directly (the parallel read-only batch, the
/// API server, a future caller) would still skip it. Enforce here too, so the
/// floor holds no matter which route reached the handler.
///
/// `approved` is the verdict the gate already obtained from the user for this
/// exact call (`ToolExecutionRequest.path_safety_approved`). When it is set
/// the floor steps aside: it was unconditional, which made the gate's prompt
/// a lie -- the user approved and dispatch refused anyway ("requires explicit
/// user approval"), leaving no way to complete a legitimate
/// `Delete(path=".git/index.lock")`. It is false for every caller that did not
/// go through the gate, which is the case the floor is actually for.
///
/// Returns the refusal string to hand back as the tool result, or null when
/// every supplied path is safe (or the user approved it).
///
/// The verdict comes from `path_safety_mode.check`, not the pure
/// `path_safety.check`, because the gate that can set `approved` asks the
/// mode-aware question (`approval.pathSafetyVerdicts`), as does the other
/// write-side floor (`tools/file.zig`'s `checkPathSafetyResolved`). With the
/// two out of step the gate reports no hit for a markdown note in this
/// session's auto-memory directory, so it never prompts and never sets
/// `path_safety_approved`, and a mode-blind floor then refuses with
/// "requires explicit user approval" for an approval nobody can supply:
/// `Delete`/`Move`/`Copy` of an auto-memory note becomes unreachable, which is
/// the lost-work-05 failure above inverted.
fn fsPathSafetyRefusal(allocator: std.mem.Allocator, approved: bool, paths: []const ?[]const u8) !?[]u8 {
    if (approved) return null;
    for (paths) |maybe| {
        const path = maybe orelse continue;
        const verdict = path_safety_mode.check(path);
        if (verdict.isSafe()) continue;
        return switch (verdict) {
            .safe => unreachable,
            .dangerous_dir => |dir| try std.fmt.allocPrint(
                allocator,
                "error: operation on '{s}' blocked: it is inside the sensitive directory '{s}'. Deleting, moving or overwriting files there (config, hooks, credentials) is a code-execution and exfiltration vector and requires explicit user approval. This guard applies even in bypass/yolo mode.",
                .{ path, dir },
            ),
            .dangerous_file => |f| try std.fmt.allocPrint(
                allocator,
                "error: operation on '{s}' blocked: '{s}' is a sensitive file (shell/git/MCP config). Deleting, moving or overwriting it is a code-execution and exfiltration vector and requires explicit user approval. This guard applies even in bypass/yolo mode.",
                .{ path, f },
            ),
            .suspicious_pattern => try std.fmt.allocPrint(
                allocator,
                "error: operation on '{s}' blocked: the path contains a suspicious pattern (trailing dot/space, DOS device name, 8.3 short name, three-dot component, or UNC prefix) that could bypass safety checks. It requires explicit user approval.",
                .{path},
            ),
        };
    }
    return null;
}

fn handleMove(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const from_path = getArg(req.args, "from") orelse getArg(req.args, "src") orelse return missingArg(allocator, "from");
    const to_path = getArg(req.args, "to") orelse getArg(req.args, "dst") orelse return missingArg(allocator, "to");
    // Both ends matter: the source is destroyed and the destination overwritten.
    if (try fsPathSafetyRefusal(allocator, req.path_safety_approved, &.{ from_path, to_path })) |refusal| return refusal;
    return fs_extra.move(allocator, req.cwd, from_path, to_path);
}

fn handleCopy(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const from_path = getArg(req.args, "from") orelse getArg(req.args, "src") orelse return missingArg(allocator, "from");
    const to_path = getArg(req.args, "to") orelse getArg(req.args, "dst") orelse return missingArg(allocator, "to");
    const recursive = parseBool(getArg(req.args, "recursive") orelse "false");
    // Only the destination is written, but reading a sensitive source into a
    // model-visible location is the exfiltration half of the same vector.
    if (try fsPathSafetyRefusal(allocator, req.path_safety_approved, &.{ from_path, to_path })) |refusal| return refusal;
    return fs_extra.copy(allocator, req.cwd, from_path, to_path, recursive);
}

fn handleDelete(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const path = getArg(req.args, "path") orelse return missingArg(allocator, "path");
    const recursive = parseBool(getArg(req.args, "recursive") orelse "false");
    if (try fsPathSafetyRefusal(allocator, req.path_safety_approved, &.{path})) |refusal| return refusal;
    return fs_extra.deletePath(allocator, req.cwd, path, recursive);
}

fn handleListDir(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const path = getArg(req.args, "path") orelse ".";
    const recursive = parseBool(getArg(req.args, "recursive") orelse "false");
    const max_entries = parseUsize(getArg(req.args, "max_entries"), 300);
    return fs_extra.listDir(allocator, req.cwd, path, recursive, max_entries);
}

fn handleStat(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const path = getArg(req.args, "path") orelse return missingArg(allocator, "path");
    return fs_extra.statPath(allocator, req.cwd, path);
}

// --- Git extra handlers ---

fn handleRunTests(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return test_runner.runTests(allocator, req.cwd, getArg(req.args, "command"));
}

fn handleGitCommit(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const message = getArg(req.args, "message") orelse return missingArg(allocator, "message");
    const add_all = parseBool(getArg(req.args, "add_all") orelse "false");
    const allow_empty = parseBool(getArg(req.args, "allow_empty") orelse "false");
    return git_extra.commit(allocator, req.cwd, message, add_all, allow_empty);
}

fn handleGitDiff(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const staged = parseBool(getArg(req.args, "staged") orelse "false");
    const ctx = parseUsize(getArg(req.args, "context"), 3);
    const max_bytes = parseUsize(getArg(req.args, "max_bytes"), 2 * 1024 * 1024);
    return git_extra.diff(allocator, req.cwd, getArg(req.args, "path"), staged, ctx, max_bytes);
}

fn handleGitLog(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const limit = parseUsize(getArg(req.args, "limit"), 20);
    return git_extra.log(allocator, req.cwd, limit);
}

fn handleOpenPR(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const create = parseBool(getArg(req.args, "create") orelse "false");
    return git_extra.openPr(
        allocator,
        req.cwd,
        getArg(req.args, "base"),
        getArg(req.args, "title"),
        getArg(req.args, "body"),
        create,
    );
}

// --- HTTP / JSON / Agent handlers ---

fn handleHttpRequest(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const url = getArg(req.args, "url") orelse return missingArg(allocator, "url");
    const method = getArg(req.args, "method") orelse "GET";
    const timeout = parseUsize(getArg(req.args, "timeout_seconds"), 20);
    const max_bytes = parseUsize(getArg(req.args, "max_bytes"), 64 * 1024);
    return http_tool.request(
        allocator,
        req.cwd,
        method,
        url,
        getArg(req.args, "headers"),
        getArg(req.args, "body"),
        timeout,
        max_bytes,
    );
}

fn handleJsonQuery(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const selector = getArg(req.args, "query") orelse return missingArg(allocator, "query");
    return json_query.query(
        allocator,
        req.cwd,
        getArg(req.args, "json"),
        getArg(req.args, "path"),
        selector,
    );
}

fn handleAgentRun(allocator: std.mem.Allocator, _: ?*mcp_client.Client, _: ToolExecutionRequest) ![]u8 {
    // AgentRun is intercepted by agent_runtime.zig (via isAgentRunTool)
    // BEFORE dispatch ever reaches this stub. If some future call site
    // hits the dispatcher directly for "AgentRun", we want a loud failure
    // rather than the silent "__agent_run_pending" sentinel that would
    // leak into the conversation as if it were the tool's real output.
    _ = allocator;
    return error.AgentRunMustBeHandledByRuntime;
}

fn handleSleep(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    // Clamp to [1, 300] so a confused model can't ask for a 1-hour
    // sleep and wedge the turn, and also can't pass 0 (which would
    // return instantly with "slept for 0 seconds" -- pointless).
    const seconds = @min(@max(parseUsize(getArg(req.args, "seconds"), 5), 1), 300);

    // Slice the sleep into 200ms windows and check cancel between
    // slices so ESC / Ctrl+C interrupts immediately instead of
    // forcing the user to wait out the full duration. Previously
    // handleSleep called std.Thread.sleep on the whole interval,
    // which held the agent-loop thread for up to 5 minutes and
    // ignored common.cancel_requested entirely. Matches the
    // pattern passes 31/38 use for the MCP wait path and the
    // shell tool collect loop.
    const slice_ns: u64 = 200 * std.time.ns_per_ms;
    const total_ns: u64 = @as(u64, seconds) * std.time.ns_per_s;
    var elapsed_ns: u64 = 0;
    while (elapsed_ns < total_ns) {
        if (http_common.isCancelRequested()) {
            const elapsed_s = elapsed_ns / std.time.ns_per_s;
            return std.fmt.allocPrint(
                allocator,
                "sleep cancelled after {d}s of {d}s requested",
                .{ elapsed_s, seconds },
            );
        }
        const remaining = total_ns - elapsed_ns;
        const wait_ns = if (remaining < slice_ns) remaining else slice_ns;
        clock.sleepNanos(wait_ns);
        elapsed_ns += wait_ns;
    }

    return std.fmt.allocPrint(allocator, "slept for {d} seconds", .{seconds});
}

/// bench-r19: create the session's worktree and MOVE the session into it.
///
/// Three things used to go wrong here, and all three are now the shared
/// launch-path implementation's job instead of this handler's:
///
///   1. `name` was required. The documented call is `{}` -- the worktree name
///      is optional on both routes -- so a bare `EnterWorktree` was answered
///      with `missing required field 'name'` and the session never moved.
///   2. The handler ran `git worktree add` itself and fired `WorktreeCreate`
///      afterwards as a fire-and-forget observer, discarding its stdout. But
///      "Configuring a WorktreeCreate hook replaces that default git
///      behavior" and the hook "must return the path to the created worktree
///      directory" (hooks, WorktreeCreate): the hook IS the creation, its
///      path is the worktree, and "If the hook fails or produces no path,
///      worktree creation fails with an error". `worktree_launch.createWorktree`
///      already implements exactly that for `--worktree`, down to the
///      dot-segment and separate-checkout refusals, so this delegates to it.
///   3. The origin was recorded as `.git` unconditionally, so a hook-created
///      directory -- one git never registered -- was left with no release
///      route, because `WorktreeRemove` is the only way back from a hook's
///      worktree.
fn handleEnterWorktree(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    // bench-r25 FIX-UP: git's own stderr for the `GitCommandFailed` arm. A
    // branch already checked out in another worktree -- which is what every
    // user with a worktree at the pre-relocation path has -- otherwise
    // reaches the model as "`git worktree add` did not succeed" with nothing
    // to act on, and the model cannot ask git itself.
    var git_failure: ?[]u8 = null;
    defer if (git_failure) |d| allocator.free(d);
    var wt = worktree_launch.createWorktreeFor(allocator, req.cwd, .{
        // tools-missed-71: `name` is the reference's field (deferred
        // one-liner: "EnterWorktree (name)"). `path` is documented too --
        // "Claude can switch directly to another one ... by calling
        // EnterWorktree with the target path" (worktrees, "Ask Claude to
        // create a worktree") -- and `branch` stays a zcode extension. All
        // three are optional.
        .name = getArg(req.args, "name"),
        .path = getArg(req.args, "path"),
        .branch = getArg(req.args, "branch"),
        .failure_detail = &git_failure,
    }) catch |err| return enterWorktreeError(allocator, err, git_failure);
    defer wt.deinit(allocator);

    // bench-r18: "A session becomes isolated when you start it with
    // `--worktree` but not `--tmux`, or Claude moves it with
    // `EnterWorktree`" -- so this is the second route that leaves a worktree
    // for `ExitWorktree` to exit, and its documented input carries no path.
    // `wt.path` is already absolute, which matters because `ExitWorktree` can
    // be called from a different working directory.
    //
    // bench-r19: and the origin is now whoever actually created it. A
    // hook-created worktree must be released through `WorktreeRemove`; git
    // cannot remove a directory it never knew about.
    // bench-r19 FIX-UP: installing this is also what MOVES the session.
    // `agent_runtime.syncSessionWorktreeCwd` runs right after this dispatch
    // returns and points `shell_cwd` -- and so the next
    // `ToolExecContext.cwd`, which is what every relative path in a tool call
    // resolves against -- at `wt.path`. Without that half, the sentence
    // below, the hook payload's `cwd` and `$ZCODE_CWD` all described a
    // directory the session was not actually working in.
    //
    // "The move takes the session's working directory, write access, and
    // project configuration such as CLAUDE.md and settings to that location"
    // (worktrees, "Ask Claude to create a worktree"). The working directory
    // and the write access move; the CONFIGURATION half does not yet -- the
    // session's `.claude/` discovery root (`HookContext.cwd`,
    // `instructions.discover`) is still the directory the session launched
    // in. That is a narrower claim than the tool result makes, and the
    // result deliberately says only where the session is working.
    session_worktree.install(wt.path, if (wt.from_hook) .hook else .git);

    return std.fmt.allocPrint(
        allocator,
        "entered worktree {s}\nThe session is now working in this directory; call ExitWorktree when the work is done.\n",
        .{wt.path},
    );
}

/// The documented refusals, phrased for the model rather than for a terminal.
/// Each one is a `.{ .is_error = true }` tool result, never a silent fall back
/// to the main checkout: "If the hook fails or produces no path, worktree
/// creation fails with an error."
///
/// `git_detail` is `CreateRequest.failure_detail`: git's own stderr for the
/// one refusal that comes from git rather than from this layer. It names the
/// cause (and, after the default location moved, the stale worktree holding
/// the branch), which is the difference between a model that can report the
/// problem and one that can only say the command failed.
fn enterWorktreeError(allocator: std.mem.Allocator, err: anyerror, git_detail: ?[]const u8) ![]u8 {
    return switch (err) {
        error.NotAGitRepo => allocator.dupe(u8, "worktree failed: this directory is not inside a git repository, and no WorktreeCreate hook is configured to create one."),
        error.GitCommandFailed => if (git_detail) |detail|
            std.fmt.allocPrint(allocator, "worktree failed: {s}", .{detail})
        else
            allocator.dupe(u8, "worktree failed: `git worktree add` did not succeed."),
        error.InvalidWorktreeName => allocator.dupe(u8, "worktree failed: that name cannot be used as a worktree name -- no leading '-', no absolute path, no '.'/'..' component, no whitespace."),
        error.HookFailed => allocator.dupe(u8, "worktree failed: the WorktreeCreate hook exited non-zero, so no worktree was created."),
        error.HookPrintedNoPath => allocator.dupe(u8, "worktree failed: the WorktreeCreate hook printed no worktree path on stdout."),
        error.HookPathNotADirectory => allocator.dupe(u8, "worktree failed: the path the WorktreeCreate hook returned is not a directory."),
        error.HookPathRefused => allocator.dupe(u8, "worktree failed: refusing the path the WorktreeCreate hook returned -- it is not a separate checkout. Have the hook create its directories outside any git repository."),
        // Docs (worktrees, "Worktree creation fails on a symlinked path"):
        // "Claude Code refuses to create a worktree when `.claude`,
        // `.claude/worktrees`, or the worktree directory itself is a
        // symlink [...] Remove the symlink and retry."
        error.WorktreePathIsSymlink => allocator.dupe(u8, "worktree failed: refusing to create a worktree through a symbolic link -- one of <repo>/.claude, <repo>/.claude/worktrees or the worktree directory itself is a symlink. Ask the user to remove it, then retry."),
        else => err,
    };
}

/// hooks-permissions-03: see `handleExitWorktree`'s call site.
///
/// bench-r18: the outcome now MATTERS, so it is reported rather than
/// discarded. "Hook exits 0: if the worktree's directory is still there,
/// remove it yourself, because Claude Code doesn't fall back to git." "Hook
/// exits non-zero: the removal fails if the directory at `worktree_path`
/// still exists afterward, and the worktree stays on disk with no git
/// fallback. A hook that deleted the directory before exiting non-zero counts
/// as removed." (hooks, WorktreeRemove.) Both sentences are decided by the
/// same two facts -- did a hook run, and is the directory gone now -- so this
/// returns them and lets the caller phrase the answer.
const WorktreeRemoveHookOutcome = struct {
    /// A `WorktreeRemove` hook was configured and ran. False means the
    /// documented "No WorktreeRemove hook" arm: Claude Code falls back to
    /// git.
    ran: bool,
    /// The hook ended badly: a non-zero exit, a timeout, a spawn error, or a
    /// hook that blocked the event.
    failed: bool,
};

fn fireWorktreeRemoveHook(allocator: std.mem.Allocator, cwd: []const u8, worktree_path: []const u8) WorktreeRemoveHookOutcome {
    var result = hooks_mod.runEvent(allocator, .{
        .event = .worktree_remove,
        .cwd = cwd,
        .worktree_path = worktree_path,
    }) catch return .{ .ran = false, .failed = false };
    defer result.deinit(allocator);
    return .{ .ran = result.ran, .failed = result.failed or result.blocked };
}

/// Is `path` a directory that still exists? The one question both
/// `WorktreeRemove` arms turn on -- the hook is judged by whether the
/// directory is gone afterward, not by its exit code alone.
fn worktreeDirStillThere(path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(rt.io, path, .{}) catch return false;
    dir.close(rt.io);
    return true;
}

/// bench-r18 fix-up: the one spelling of a directory that two different
/// spellings of it both reduce to.
///
/// `std.fs.path.resolve` handles `.`, `..`, repeated and trailing separators
/// and makes the result absolute against `base`. The realpath on top is what
/// catches a symlinked prefix -- on macOS the session's worktree under
/// `/var/folders/...` and the `/tmp/...` the model names are the same
/// directory through a symlink, and a string compare of the two says
/// otherwise. A directory that cannot be realpath'd (already gone, or
/// unreadable) keeps the resolved spelling, which is still better than the
/// raw argument.
fn canonicalDirPath(allocator: std.mem.Allocator, base: []const u8, path: []const u8) ![]u8 {
    const resolved = try std.fs.path.resolve(allocator, &.{ base, path });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // `resolve` does not make a relative result absolute (it only simulates
    // the `.`/`..` walk), so which realpath entry point applies depends on
    // what came out.
    const n = if (std.fs.path.isAbsolute(resolved))
        std.Io.Dir.realPathFileAbsolute(rt.io, resolved, &buf) catch return resolved
    else
        std.Io.Dir.cwd().realPathFile(rt.io, resolved, &buf) catch return resolved;
    if (n == 0) return resolved;
    allocator.free(resolved);
    return allocator.dupe(u8, buf[0..n]);
}

/// bench-r18: does this worktree hold work that `discard_changes` has to
/// consent to throwing away?
///
/// "`discard_changes` must be `true` when removing a worktree that has
/// uncommitted files or unmerged commits." (agent-sdk/typescript,
/// ExitWorktree.) Both halves are asked of git, and the documented LIMIT is
/// that git is the only thing asked: "Claude Code uses git to look for
/// changed or untracked files, so it finds none in a worktree that isn't a
/// git checkout or inside one, even when the directory holds uncommitted
/// work." (hooks, WorktreeRemove.)
///
/// bench-r18 FIX-UP: that limit is about what git CAN SEE, not about what
/// happens when git cannot be asked at all, and the first version collapsed
/// the two into a single `return false`. The sharp edge was the capture
/// limit: `std.process.run` with `.stdout_limit` returns
/// `error.StreamTooLong` and DISCARDS the whole capture the instant the
/// output passes it (the same trap `tools/shell.zig` documents at its
/// `capture_ceiling`), so a worktree dirty enough for `git status
/// --porcelain` to exceed the limit reported itself clean -- and the
/// hook-origin fallback arm then ran `git worktree remove --force` on it. So
/// the three answers are now distinct, and only a clean git answer or the
/// documented non-checkout case means "nothing to consent to".
const WorktreeWork = enum {
    /// git answered, and there is nothing uncommitted or unmerged. Also the
    /// documented non-git-checkout case: git ran and said "not a repository",
    /// which is a real answer and the one a `WorktreeCreate` hook's
    /// non-git directory must get, or releasing it would be impossible.
    none,
    /// git answered, and there is work removal would destroy.
    some,
    /// git could not be asked: it failed to spawn, was killed, or produced
    /// more output than the capture allowed. NOT an answer, so the caller
    /// must not read it as "clean".
    unknown,
};

/// How much `git status --porcelain` output is captured before
/// `std.process.run` gives up with `error.StreamTooLong`. Generous, because a
/// clean worktree prints nothing at all and only a dirty one can get near it
/// -- and passing it is now reported as `unknown` rather than silently
/// becoming "clean".
///
/// A `var` purely so the test below can exercise the `unknown` arm without
/// building a worktree with sixteen thousand untracked files in it. Nothing
/// in the program writes it.
var worktree_status_capture_limit: usize = 4 * 1024 * 1024;

/// Is `abs_path` a worktree `git worktree list` shows for the repository at
/// `cwd`? Compared canonically, as `canonicalDirPath` resolves both.
fn registeredWorktree(allocator: std.mem.Allocator, cwd: []const u8, abs_path: []const u8) enum { yes, no, unknown } {
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", cwd, "-c", "core.fsmonitor=false", "worktree", "list", "--porcelain" },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return .unknown;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return .unknown;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        const listed = if (std.mem.startsWith(u8, line, "worktree ")) line["worktree ".len..] else continue;
        const canonical = canonicalDirPath(allocator, cwd, listed) catch continue;
        defer allocator.free(canonical);
        if (std.mem.eql(u8, canonical, abs_path)) return .yes;
    }
    return .no;
}

fn worktreeWork(allocator: std.mem.Allocator, path: []const u8) WorktreeWork {
    // "changed or untracked files" -- the porcelain format is empty when
    // there are none and non-empty when there are. `core.fsmonitor` off: it
    // names a program, and this runs outside the shell sandbox.
    const status = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", path, "-c", "core.fsmonitor=false", "status", "--porcelain" },
        .stdout_limit = .limited(worktree_status_capture_limit),
        .stderr_limit = .limited(16 * 1024),
    }) catch return .unknown;
    defer allocator.free(status.stdout);
    defer allocator.free(status.stderr);
    // A signal (or any non-exit term) is git not answering; a non-zero EXIT
    // is git answering "this is not a git checkout", which is the documented
    // limit above and a real "no work found".
    if (status.term != .exited) return .unknown;
    if (status.term.exited != 0) return .none;
    if (std.mem.trim(u8, status.stdout, " \t\r\n").len > 0) return .some;

    // "unmerged commits": commits in this worktree's HEAD that the checkout
    // it was branched from cannot reach. The main checkout is found from the
    // worktree itself (`--git-common-dir` is the MAIN checkout's git
    // directory for a linked worktree), so this works for any worktree the
    // call names, not only the one the session was launched into.
    const main_checkout = gitMainCheckout(allocator, path) orelse return .none;
    defer allocator.free(main_checkout);
    const base = gitHeadSha(allocator, main_checkout) orelse return .none;
    defer allocator.free(base);
    var range_buf: [96]u8 = undefined;
    const range = std.fmt.bufPrint(&range_buf, "{s}..HEAD", .{base}) catch return .unknown;
    const ahead = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", path, "rev-list", "--count", range },
        .stdout_limit = .limited(4 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return .unknown;
    defer allocator.free(ahead.stdout);
    defer allocator.free(ahead.stderr);
    if (ahead.term != .exited) return .unknown;
    if (ahead.term.exited != 0) return .none;
    const count = std.fmt.parseInt(usize, std.mem.trim(u8, ahead.stdout, " \t\r\n"), 10) catch return .unknown;
    return if (count > 0) .some else .none;
}

/// The main checkout a linked worktree belongs to, from the worktree itself:
/// `--git-common-dir` is the main checkout's `.git` directory (and the
/// repository's own for the main checkout), so its parent is the checkout
/// root. Null when git cannot answer.
fn gitMainCheckout(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir" },
        .stdout_limit = .limited(4 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return null;
    const git_dir = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (git_dir.len == 0) return null;
    const parent = std.fs.path.dirname(git_dir) orelse return null;
    if (parent.len == 0) return null;
    return allocator.dupe(u8, parent) catch null;
}

/// `git -C <dir> rev-parse HEAD`, or null when there is no commit to name
/// (an unborn branch) or git cannot answer.
fn gitHeadSha(allocator: std.mem.Allocator, dir: []const u8) ?[]u8 {
    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "git", "-C", dir, "rev-parse", "HEAD" },
        .stdout_limit = .limited(4 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return null;
    const sha = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (sha.len == 0) return null;
    return allocator.dupe(u8, sha) catch null;
}

/// `ExitWorktree`: leave the session's worktree, keeping or removing it.
///
/// bench-r18: the documented input is `{action: "keep"|"remove",
/// discard_changes?: boolean}` -- "Exits the CURRENT git worktree and returns
/// to the original working directory" (agent-sdk/typescript, ExitWorktree) --
/// so there is no `path` in it, and demanding one made the whole tool
/// uncallable in the shape the model is documented to call it in. The session
/// worktree comes from `core/session_worktree.zig`, which `--worktree` and
/// `EnterWorktree` both install; `path` stays accepted as an explicit
/// override for a worktree other than the session's own.
///
/// Which route removes it is decided by WHO MADE IT, not by what git will
/// accept:
///
///   * hook-created -- "Configuring a WorktreeCreate hook replaces that
///     default git behavior", and the paired `WorktreeRemove` hook is how it
///     is released: "Hook exits 0: if the worktree's directory is still
///     there, remove it yourself, because Claude Code doesn't fall back to
///     git." Shelling out to `git worktree remove` on such a path is the one
///     thing the docs say Claude Code does not do, and git refuses a
///     directory it never registered anyway -- which is how a hook-created
///     worktree used to end a run still on disk, with its create hook's
///     branch/container/lease never released.
///   * git-created -- `git worktree remove` does the removal, and the hook
///     runs afterwards only as a notification (hooks-permissions-03's
///     behaviour, kept). The documented event is about a hook-created
///     worktree -- "runs when Claude Code cleans up a worktree that your
///     `WorktreeCreate` hook created" -- so on this arm it is an observer
///     whose exit code decides nothing, not the removal mechanism.
///
/// The "No WorktreeRemove hook" arm of a hook-created worktree is the
/// documented git fallback: "Claude Code removes the path your WorktreeCreate
/// hook returned as `git worktree remove --force` would, so a worktree git
/// recognizes is removed. A worktree git doesn't recognize ... stays on disk."
fn handleExitWorktree(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const explicit_path = getArg(req.args, "path");
    const session_path = session_worktree.path();
    const path = explicit_path orelse session_path orelse
        return allocator.dupe(u8, "no active worktree session to exit: this session was not started with --worktree and has not entered a worktree with EnterWorktree. Pass `path` to exit a specific worktree.");

    // The git queries and the directory check below run with THIS process's
    // working directory, not `req.cwd`, so they need the path resolved. The
    // session's own worktree is already absolute; only the zcode-only
    // explicit `path` can be relative, and `git worktree remove` keeps
    // receiving it as given because that one runs with `cwd = req.cwd`.
    const abs_path = canonicalDirPath(allocator, req.cwd, path) catch
        try allocator.dupe(u8, path);
    defer allocator.free(abs_path);

    // Only the SESSION's own worktree carries a remembered origin. An
    // explicit `path` naming some other directory is judged by git, which is
    // the pre-r18 behaviour and the only thing knowable about it.
    //
    // bench-r18 FIX-UP: compared RESOLVED, not as typed. The first version
    // compared the raw `path` argument string to the remembered session
    // path, so every other spelling of the same directory -- `.` from inside
    // the worktree, a trailing slash, a relative `../<name>`, a symlinked
    // prefix (`/tmp` on macOS) -- answered "not the session's worktree". A
    // hook-created worktree was then sent to `git worktree remove`, the one
    // thing the docs say Claude Code does not do for it: git refuses a
    // directory it never registered, the `WorktreeRemove` hook never fires,
    // and the create hook's branch/container/lease leaks. The same string
    // compare also left the binding installed after a successful removal
    // through an explicit path, so `session_worktree` kept naming a deleted
    // directory.
    const is_session_worktree = blk: {
        const sp = session_path orelse break :blk false;
        if (explicit_path == null) break :blk true;
        const abs_session = canonicalDirPath(allocator, req.cwd, sp) catch
            break :blk std.mem.eql(u8, explicit_path.?, sp);
        defer allocator.free(abs_session);
        break :blk std.mem.eql(u8, abs_path, abs_session);
    };
    const hook_created = is_session_worktree and session_worktree.origin() == .hook;

    // tools-missed-71: `action` (keep|remove) -- the reference's input type is
    // `{action: "keep" | "remove", discard_changes?: boolean}`. `keep` leaves
    // the worktree directory and its branch untouched; `remove` deletes it.
    const action = getArg(req.args, "action") orelse "remove";
    if (std.ascii.eqlIgnoreCase(action, "keep")) {
        if (is_session_worktree) session_worktree.clear();
        return std.fmt.allocPrint(allocator, "worktree kept: {s} (not removed; branch and files remain for later use)", .{path});
    }
    if (!std.ascii.eqlIgnoreCase(action, "remove")) {
        return std.fmt.allocPrint(allocator, "invalid action: {s} (expected \"keep\" or \"remove\")", .{action});
    }

    // "`discard_changes` must be `true` when removing a worktree that has
    // uncommitted files or unmerged commits." Refusing rather than deleting
    // is the point: the work is only in the worktree, and removal "deletes
    // the worktree directory and its branch, along with all the work in
    // them".
    // An explicit `path` that is not the session's own worktree must be one
    // this repository registered before git is run INSIDE it. The probes
    // below run there unsandboxed and read that directory's own config, so a
    // directory a sandboxed command made into a repository -- with a
    // `core.fsmonitor` or a clean filter of its choosing -- ran that program
    // outside the sandbox. `git worktree list` runs in the session's own
    // repository instead, and `git worktree remove` could only ever remove a
    // registered worktree anyway.
    if (!is_session_worktree) switch (registeredWorktree(allocator, req.cwd, abs_path)) {
        .yes => {},
        .no => return std.fmt.allocPrint(
            allocator,
            "worktree not removed: {s} is not a worktree of this repository (`git worktree list` does not show it), so nothing was touched.",
            .{path},
        ),
        .unknown => return std.fmt.allocPrint(
            allocator,
            "worktree not removed: could not list this repository's worktrees to confirm {s} is one of them (git did not answer), so nothing was touched.",
            .{path},
        ),
    };

    const discard_changes = if (getArg(req.args, "discard_changes")) |v| parseBool(v) else false;
    if (!discard_changes) switch (worktreeWork(allocator, abs_path)) {
        .some => return std.fmt.allocPrint(
            allocator,
            "worktree not removed: {s} has uncommitted files or unmerged commits. Removing it would delete that work. Call again with discard_changes=true to remove it anyway, or action=keep to leave it on disk.",
            .{path},
        ),
        // bench-r18 FIX-UP: git could not be asked, so nothing here knows
        // the worktree is safe to delete. Fail closed -- the consent the
        // docs require for "uncommitted files or unmerged commits" cannot be
        // satisfied by an answer nobody got.
        .unknown => return std.fmt.allocPrint(
            allocator,
            "worktree not removed: could not determine whether {s} holds uncommitted files or unmerged commits (git did not answer). Removing it might delete that work. Call again with discard_changes=true to remove it anyway, or action=keep to leave it on disk.",
            .{path},
        ),
        .none => {},
    };

    if (hook_created) {
        const outcome = fireWorktreeRemoveHook(allocator, req.cwd, path);
        if (outcome.ran) {
            const still_there = worktreeDirStillThere(abs_path);
            // "A hook that deleted the directory before exiting non-zero
            // counts as removed", so the directory -- not the exit code --
            // is the verdict.
            if (!still_there) {
                session_worktree.clear();
                return std.fmt.allocPrint(allocator, "worktree removed: {s} (released by the WorktreeRemove hook)", .{path});
            }
            if (outcome.failed) {
                return std.fmt.allocPrint(
                    allocator,
                    "worktree remove failed: the WorktreeRemove hook exited non-zero and {s} still exists. The worktree stays on disk; Claude Code does not fall back to git for a hook-created worktree.",
                    .{path},
                );
            }
            // Exit 0 with the directory still there. Documented as the
            // hook's own job ("remove it yourself, because Claude Code
            // doesn't fall back to git"), so the session has left the
            // worktree either way.
            session_worktree.clear();
            return std.fmt.allocPrint(
                allocator,
                "worktree exited: {s} (the WorktreeRemove hook exited 0 but the directory is still there; Claude Code does not fall back to git for a hook-created worktree, so the hook must remove it)",
                .{path},
            );
        }
        // "No WorktreeRemove hook: Claude Code falls back to git for a
        // removal ... through `ExitWorktree`" -- so a worktree git recognises
        // is removed and one it does not stays. Nothing to notify afterwards:
        // there is no hook.
        //
        // bench-r18 FIX-UP: `discard_changes`, not a hardcoded `true`. The
        // docs phrase the fallback as "as `git worktree remove --force`
        // would", and for every path that REACHES this line the two are the
        // same thing -- the gate above already established either that there
        // is nothing to lose (and a clean worktree needs no `--force`) or
        // that the model consented. Passing the consent rather than a
        // constant means a gate that ever fails open again cannot turn into a
        // silent `--force` over somebody's uncommitted work; the only
        // behaviour it gives up is forcing past a non-dirtiness refusal such
        // as a locked worktree, which git's own message explains and a
        // `discard_changes=true` retry fixes.
        return removeWorktreeWithGit(allocator, req.cwd, path, is_session_worktree, discard_changes, false);
    }

    // A worktree git made: git removes it, and the `WorktreeRemove` hook is
    // fired afterwards as the notification half of the documented pairing
    // (hooks-permissions-03's behaviour, unchanged). Note which half moved in
    // bench-r18 and which did not: the hook is no longer the thing that has
    // to make the removal HAPPEN on this arm -- git already did -- whereas on
    // the hook-created arm above it is the only thing that can.
    //
    // `--force` exactly when the model consented to losing the work:
    // `discard_changes` is the documented consent, and plain `git worktree
    // remove` refuses a worktree with modified or untracked files, so without
    // this the consent the model gave would be overridden by git's own
    // refusal.
    return removeWorktreeWithGit(allocator, req.cwd, path, is_session_worktree, discard_changes, true);
}

/// `git worktree remove` for the arms that go through git. `force` is the
/// documented "as `git worktree remove --force` would" of the hook-created,
/// no-hook-configured arm; the git-created arm keeps the plain removal zcode
/// always did. `notify_hook` fires `WorktreeRemove` after a successful
/// removal, which only the git-created arm wants -- the hook-created arm has
/// already run it as the removal itself.
fn removeWorktreeWithGit(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    path: []const u8,
    is_session_worktree: bool,
    force: bool,
    notify_hook: bool,
) ![]u8 {
    // `--` before the path: it is the model's `path` argument as given, and
    // must not be read as an option.
    var argv_buf: [6][]const u8 = undefined;
    var argv: [][]const u8 = argv_buf[0..5];
    argv_buf[0] = "git";
    argv_buf[1] = "worktree";
    argv_buf[2] = "remove";
    if (force) {
        argv_buf[3] = "--force";
        argv_buf[4] = "--";
        argv_buf[5] = path;
        argv = argv_buf[0..6];
    } else {
        argv_buf[3] = "--";
        argv_buf[4] = path;
    }
    const result = std.process.run(allocator, rt.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| {
        return std.fmt.allocPrint(allocator, "worktree remove error: {s}", .{@errorName(err)});
    };
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);
    if (result.term == .exited and result.term.exited == 0) {
        if (is_session_worktree) session_worktree.clear();
        if (notify_hook) _ = fireWorktreeRemoveHook(allocator, cwd, path);
        return std.fmt.allocPrint(allocator, "worktree removed: {s}", .{path});
    }
    return std.fmt.allocPrint(allocator, "worktree remove failed: {s}", .{std.mem.trim(u8, result.stderr, " \t\r\n")});
}

// --- MCP handlers ---

fn handleMcpServersList(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, _: ToolExecutionRequest) ![]u8 {
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    const servers = mcp.?.list() catch |err| {
        const error_hints = @import("../core/error_hints.zig");
        return error_hints.formatUiError(allocator, "Failed to list MCP servers", err);
    };
    defer mcp_client.freeServers(allocator, servers);

    if (servers.len == 0) {
        return allocator.dupe(u8, "No MCP servers configured.\nAdd one with: /mcp add <name> <transport>");
    }

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    try out.writer().print("Configured MCP servers ({d}):\n\n", .{servers.len});
    for (servers, 0..) |server, i| {
        try out.writer().print("{d}. {s}\n   transport: {s}\n", .{ i + 1, server.name, server.transport });
    }
    try out.writer().writeAll("\nUse mcp_tools_list server=<name> to see available tools, then mcp_invoke to call them.");

    return out.toOwnedSlice();
}

fn handleMcpToolsList(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    const tools = mcp.?.listTools(server) catch |err| {
        const error_hints = @import("../core/error_hints.zig");
        const prefix = try std.fmt.allocPrint(allocator, "Failed to list tools for {s}", .{server});
        defer allocator.free(prefix);
        return error_hints.formatUiError(allocator, prefix, err);
    };
    defer mcp_client.freeToolInfos(allocator, tools);

    if (tools.len == 0) {
        return std.fmt.allocPrint(allocator, "No tools found on server {s}.", .{server});
    }

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();

    try out.writer().print("Tools on {s} ({d} total):\n\n", .{ server, tools.len });
    for (tools, 0..) |tool, i| {
        try out.writer().print("{d}. {s}\n", .{ i + 1, tool.name });
        if (tool.description.len > 0) {
            try out.writer().print("   {s}\n", .{tool.description});
        }
        if (tool.input_schema.len > 0 and !std.mem.eql(u8, tool.input_schema, "{}")) {
            const schema_len = @min(tool.input_schema.len, 200);
            try out.writer().print("   schema: {s}\n", .{tool.input_schema[0..schema_len]});
        }
    }
    try out.writer().writeAll("\nCall with: mcp_invoke server=<name> tool=<tool_name> payload=<json>");

    return out.toOwnedSlice();
}

fn handleMcpInvoke(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    const tool = getArg(req.args, "tool") orelse return missingArg(allocator, "tool");
    const payload = getArg(req.args, "payload") orelse "";
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");
    return mcp.?.invoke(server, tool, payload);
}

fn handleMcpResourcesList(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    const resources = try mcp.?.listResources(server);
    defer mcp_client.freeResourceInfos(allocator, resources);
    return renderResourceList(allocator, resources);
}

fn handleMcpResourceTemplatesList(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    const templates = try mcp.?.listResourceTemplates(server);
    defer mcp_client.freeResourceTemplateInfos(allocator, templates);
    return renderResourceTemplateList(allocator, templates);
}

fn handleMcpResourceRead(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    const uri = getArg(req.args, "uri") orelse return missingArg(allocator, "uri");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    const contents = try mcp.?.readResource(server, uri);
    defer mcp_client.freeResourceContents(allocator, contents);
    return renderResourceContents(allocator, contents);
}

fn handleMcpPromptsList(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    const prompts = try mcp.?.listPrompts(server);
    defer mcp_client.freePromptInfos(allocator, prompts);
    return renderPromptList(allocator, prompts);
}

fn handleMcpPromptGet(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    const prompt_name = getArg(req.args, "prompt") orelse return missingArg(allocator, "prompt");
    const arguments_json = getArg(req.args, "arguments_json");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    var prompt = try mcp.?.getPrompt(server, prompt_name, arguments_json);
    defer prompt.deinit(allocator);
    return renderPromptResult(allocator, &prompt);
}

fn handleMcpComplete(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    const ref_json = getArg(req.args, "ref_json") orelse return missingArg(allocator, "ref_json");
    const argument = getArg(req.args, "argument") orelse return missingArg(allocator, "argument");
    const value = getArg(req.args, "value");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    var result = try mcp.?.complete(server, ref_json, argument, value);
    defer result.deinit(allocator);
    return renderCompletionResult(allocator, &result);
}

fn handleMcpSubscribe(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    const uri = getArg(req.args, "uri") orelse return missingArg(allocator, "uri");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");
    try mcp.?.subscribeResource(server, uri);
    return std.fmt.allocPrint(allocator, "subscribed {s}", .{uri});
}

fn handleMcpUnsubscribe(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    const uri = getArg(req.args, "uri") orelse return missingArg(allocator, "uri");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");
    try mcp.?.unsubscribeResource(server, uri);
    return std.fmt.allocPrint(allocator, "unsubscribed {s}", .{uri});
}

fn handleMcpNotifications(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");
    if (server) |server_name| {
        mcp.?.flushNotifications(server_name) catch {};
    }
    const notifications = try mcp.?.takeNotifications(server);
    defer mcp_client.freeNotificationEvents(allocator, notifications);
    return renderNotificationList(allocator, notifications);
}

fn handleMcpLoggingSetLevel(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    const level = getArg(req.args, "level") orelse return missingArg(allocator, "level");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");
    try mcp.?.setLoggingLevel(server, level);
    return std.fmt.allocPrint(allocator, "logging level set to {s}", .{level});
}

fn handleMcpDynamic(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const outcome = try invokeMcpDynamic(allocator, mcp, req);
    return outcome.text;
}

fn invokeMcpDynamic(
    allocator: std.mem.Allocator,
    mcp: ?*mcp_client.Client,
    req: ToolExecutionRequest,
) !mcp_client.ToolCallResult {
    const parsed = parseMcpToolName(req.name) orelse return error.InvalidMcpToolName;
    const payload = getArg(req.args, "payload") orelse req.args;

    // Route chrome tools through the browser bridge
    if (std.mem.eql(u8, parsed.server, "chrome")) {
        if (req.browser) |bridge| {
            return .{ .text = try bridge.invoke(parsed.tool, payload), .is_error = false };
        }
        return .{
            .text = try allocator.dupe(u8, "Chrome bridge not available. Set browser_bridge_enabled = true in config."),
            .is_error = true,
        };
    }

    if (mcp == null) return .{ .text = try allocator.dupe(u8, "MCP client unavailable"), .is_error = true };

    // Ask the registry which configured server advertised this name, instead
    // of trusting the split above. `mcp_name.buildMcpToolName` is a ONE-WAY
    // transform: it rewrites `.`, ` ` and every other disallowed byte to `_`,
    // and a server name may itself contain `__`. So the split returns
    // `reports` for a server configured as `reports__v2` and `my_server` for
    // one configured as `my.server` -- and every lookup past this point
    // (`tool_list_cache`, `rpcRequestForServer`) is keyed on the RAW
    // configured name, so both servers were simply unreachable: every call
    // came back "MCP invoke failed for server <truncated>: ServerNotFound".
    //
    // The resolver answers null only when no configured server claims the
    // name, in which case the split stands and the error says so as before.
    const resolved = mcp.?.resolveMcpToolName(req.name);
    defer if (resolved) |r| mcp_client.freeResolvedMcpTool(mcp.?.allocator, r);
    const server = if (resolved) |r| r.server else parsed.server;
    const tool = if (resolved) |r| r.tool else parsed.tool;

    // The model called `mcp__<server>__<tool>` with a JSON input object, which
    // the dispatch layer has already flattened to `key=value;...`. Rebuild
    // that object from the tool's own `inputSchema` so the server receives the
    // arguments it declared, instead of one `input` string holding the
    // flattened text -- which is what reached it before, so every declared
    // argument was missing and the call failed on its own parameters.
    const rebuilt = rebuildMcpArguments(allocator, mcp.?, server, tool, req.args);
    defer if (rebuilt) |json| allocator.free(json);
    const outcome = try mcp.?.invokeDetailed(server, tool, rebuilt orelse payload);
    // The call outran `CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS` and the client
    // abandoned the wait. "Moved to a background task" has to mean a task
    // actually exists, or the sentence the model is handed is a fiction.
    if (outcome.moved_to_background) {
        defer mcp.?.allocator.free(outcome.text);
        return .{
            .text = try registerMovedMcpCallTask(allocator, mcp.?, req.cwd, server, tool, outcome.text),
            .is_error = false,
            .moved_to_background = true,
        };
    }
    return outcome;
}

/// Record the answer to an MCP tool call that automatic backgrounding moved
/// off an earlier turn as the result of the background task that move created.
///
/// This is what keeps "moved to a background task" from meaning "destroyed".
/// The turn the call belonged to is over, so the answer cannot go back as that
/// call's result -- it goes where the model was told to look for it, and
/// `TaskGet` / `/tasks` shows it like any other finished task's output.
///
/// Best-effort throughout: the answer arriving is good news, and nothing here
/// may fail the tool call that happened to trigger the delivery. An answer
/// whose move never managed to register a task has nowhere to go and is
/// dropped, which is the case the client's notice calls lost.
fn deliverMovedMcpCallAnswers(
    allocator: std.mem.Allocator,
    mcp: *mcp_client.Client,
    cwd: []const u8,
) void {
    const answers = mcp.collectMovedCallAnswers() catch return;
    defer mcp_client.freeMovedCallAnswers(mcp.allocator, answers);
    for (answers) |answer| {
        const task_id = answer.task_id orelse {
            // No task was ever registered for the move, so there is nowhere to
            // put this. Said out loud rather than dropped silently, because
            // the answer did arrive.
            std.log.warn(
                "mcp: the backgrounded '{s}' call on server '{s}' answered, but no background task was registered for it, so the answer is discarded",
                .{ answer.tool, answer.server },
            );
            continue;
        };
        const output = std.fmt.allocPrint(
            allocator,
            "MCP server '{s}' answered the '{s}' tool call this task stands for, after the call had been moved off its turn.{s}\n\n{s}",
            .{
                answer.server,
                answer.tool,
                if (answer.is_error) " The server reported it as an ERROR result." else "",
                answer.text,
            },
        ) catch continue;
        defer allocator.free(output);
        const recorded = ext_tool.taskUpdateInternal(
            allocator,
            cwd,
            task_id,
            null,
            null,
            "done",
            output,
            null,
        ) catch continue;
        allocator.free(recorded);
    }
}

/// The notice an abandoned MCP call's background task writes to its own log.
///
/// Fixed text with nothing interpolated, so the command this is embedded in
/// carries no server- or model-supplied bytes beyond the two quoted names the
/// caller appends. Which tool call it stands for is on the task record (its
/// title and summary), where it is data rather than a shell word.
const MOVED_MCP_CALL_LOG_LINE =
    "This task stands for an MCP tool call that zcode moved off its turn when the call " ++
    "reached CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS. The in-flight JSON-RPC request was abandoned " ++
    "but not cancelled: the server is still working on it, zcode is still reading its reply, and " ++
    "if the answer arrives while this session is running it is recorded as this task's result. " ++
    "If the session ends first, the answer is lost.";

/// Turn an abandoned MCP tool call into a real background task, and replace
/// the client's notice with one that names the task.
///
/// Registered through `ext_tool.taskRun`, the same runner Bash's
/// `run_in_background` and `Monitor` use, so the moved call shows up in
/// `/tasks`, `TaskGet` and `TaskStop` exactly like every other background task
/// instead of inventing a second bookkeeping scheme for one case.
///
/// One deliberate difference from `renderManagedBackgroundShellStart`: the pid
/// is NOT adopted into `detached_commands`. Adoption is what makes a
/// non-interactive run hold itself open and spend one more turn collecting a
/// command's outcome, and this task's command is a one-line notice with no
/// outcome worth waiting for -- the server's answer, if it comes, is delivered
/// by `deliverMovedMcpCallAnswers` on a later tool call rather than by this
/// pid. A run that held a turn open for it would be back to paying the wait
/// this deadline exists to end.
///
/// The task is also told to the CLIENT (`attachMovedCallTask`), which is what
/// gives the still-open session somewhere to put the answer when it arrives.
/// Without that the move really would destroy the result.
///
/// A failure to register the task is not a failure of the call: the wait was
/// already abandoned and the model still has to be told. In that case `notice`
/// stands on its own, without the task lines.
///
/// `notice` is borrowed, and the returned text is the caller's to free.
fn registerMovedMcpCallTask(
    allocator: std.mem.Allocator,
    mcp: *mcp_client.Client,
    cwd: []const u8,
    server: []const u8,
    tool: []const u8,
    notice: []const u8,
) ![]u8 {
    const title = try std.fmt.allocPrint(allocator, "mcp: {s}__{s} (moved to background)", .{ server, tool });
    defer allocator.free(title);
    const summary = try std.fmt.allocPrint(
        allocator,
        "MCP tool call '{s}' on server '{s}', moved off its turn at the automatic-backgrounding deadline; its result is recorded here if the server answers before the session ends.",
        .{ tool, server },
    );
    defer allocator.free(summary);

    const helpers = @import("helpers.zig");
    const quoted = try helpers.shellQuoteAlloc(allocator, MOVED_MCP_CALL_LOG_LINE);
    defer allocator.free(quoted);
    const command = try std.fmt.allocPrint(allocator, "printf '%s\\n' {s}", .{quoted});
    defer allocator.free(command);

    const raw = ext_tool.taskRun(allocator, cwd, null, title, command, summary, "mcp", "normal", "") catch
        return allocator.dupe(u8, notice);
    defer allocator.free(raw);

    const task_id = fieldValue(raw, "id") orelse return allocator.dupe(u8, notice);
    // The session that was abandoned mid-call now knows where its answer
    // belongs. Done here rather than in the client because the task is this
    // layer's to create.
    mcp.attachMovedCallTask(server, task_id);

    return std.fmt.allocPrint(
        allocator,
        "[mcp_call_moved_to_background=true]\n[background_task_id={s}]\n{s}",
        .{ task_id, notice },
    );
}

/// Best-effort: look up `tool`'s declared input schema on `server` and
/// marshal `flat_args` against it. Null when the schema is unavailable or
/// carries nothing the call supplied, in which case the caller keeps the raw
/// payload it already had.
fn rebuildMcpArguments(
    allocator: std.mem.Allocator,
    mcp: *mcp_client.Client,
    server: []const u8,
    tool: []const u8,
    flat_args: []const u8,
) ?[]u8 {
    if (mcp_args.looksLikeJsonDocument(flat_args)) return null;

    // The startup connect already listed this server's tools, so the schema
    // is normally in hand; only an unlisted server costs a round trip.
    if (mcp.cachedToolInputSchema(server, tool)) |schema| {
        return mcp_args.buildArgumentsJson(allocator, flat_args, schema) catch null;
    }
    const tools = mcp.listTools(server) catch return null;
    defer mcp_client.freeToolInfos(allocator, tools);
    for (tools) |info| {
        if (!std.mem.eql(u8, info.name, tool)) continue;
        return mcp_args.buildArgumentsJson(allocator, flat_args, info.input_schema) catch null;
    }
    return null;
}

const ParsedMcpToolName = struct {
    server: []const u8,
    tool: []const u8,
};

/// Split a tool name into a server and a tool LEXICALLY.
///
/// This is a guess, not a resolution: the canonical scheme is one-way, so the
/// split is only right for a server whose configured name contains neither
/// `__` nor a character the scheme rewrites. `invokeMcpDynamic` asks the
/// registry instead and keeps this as the fallback for a name no configured
/// server claims (and for the legacy `mcp::` spelling, which is unambiguous).
fn parseMcpToolName(name: []const u8) ?ParsedMcpToolName {
    // Canonical `mcp__server__tool` form first.
    if (mcp_name.mcpInfoFromString(name)) |info| {
        const tool = info.tool orelse return null;
        return .{ .server = info.server, .tool = tool };
    }

    // Legacy `mcp::server::tool` fallback, retained for one release so
    // persisted registries and in-flight sessions keep dispatching.
    if (!std.mem.startsWith(u8, name, "mcp::")) return null;
    const rest = name["mcp::".len..];
    const sep = std.mem.indexOf(u8, rest, "::") orelse return null;
    const server = rest[0..sep];
    const tool = rest[sep + 2 ..];
    if (server.len == 0 or tool.len == 0) return null;
    return .{ .server = server, .tool = tool };
}

// --- LSP handler ---

const lsp_tool = @import("lsp.zig");

fn handleLsp(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return lsp_tool.handleLsp(allocator, req);
}

// --- CronSchedule handlers ---

const cron = @import("../core/cron.zig");

/// Global session-only cron store. Initialized on first use.
var global_cron_store: ?*cron.CronStore = null;

pub fn deinitCronStore() void {
    const store = global_cron_store orelse return;
    store.deinit();
    store.allocator.destroy(store);
    global_cron_store = null;
}

fn getCronStore(allocator: std.mem.Allocator) !*cron.CronStore {
    if (global_cron_store) |store| return store;
    const store = try allocator.create(cron.CronStore);
    store.* = cron.CronStore.init(allocator);
    // Load persisted durable entries from disk
    store.loadDurable();
    global_cron_store = store;
    return store;
}

/// Public accessor for the agent runtime to poll for due cron entries.
pub fn pollCronDue(allocator: std.mem.Allocator) ?[]const u8 {
    const store = getCronStore(allocator) catch return null;
    return store.pollDue();
}

/// Project-scoped poll: only fires due entries tagged for `cwd` (or untagged
/// global entries). Used by the REPL so it doesn't fire another project's tasks
/// now that cron is per-project (see KAIROS scope decision in docs/KAIROS.md).
pub fn pollCronDueForCwd(allocator: std.mem.Allocator, cwd: []const u8) ?[]const u8 {
    const store = getCronStore(allocator) catch return null;
    return store.pollDueForCwd(cwd);
}

/// Max scheduled jobs, matching Claude Code's CronCreate cap.
pub const MAX_CRON_JOBS: usize = 50;

/// Schedule a cron task tagged to `cwd` (per-project, so a KAIROS instance only
/// fires its own repo's tasks). Persists to disk when durable. Returns the
/// borrowed job id. Shared by the CronCreate tool and the /loop command.
pub fn scheduleCron(
    allocator: std.mem.Allocator,
    schedule: []const u8,
    prompt: []const u8,
    recurring: bool,
    durable: bool,
    cwd: []const u8,
) ![]const u8 {
    const store = try getCronStore(allocator);
    if (store.list().len >= MAX_CRON_JOBS) return error.TooManyCronJobs;
    const id = try store.addWithCwd(schedule, prompt, recurring, cwd);
    if (durable) {
        for (store.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.id, id)) {
                entry.durable = true;
                break;
            }
        }
        store.saveDurable();
    }
    return id;
}

fn handleCronCreate(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const schedule = getArg(req.args, "cron") orelse getArg(req.args, "schedule") orelse return missingArg(allocator, "cron");
    const prompt = getArg(req.args, "prompt") orelse return missingArg(allocator, "prompt");
    const recurring = if (getArg(req.args, "recurring")) |v| !std.mem.eql(u8, v, "false") else true;
    const durable = if (getArg(req.args, "durable")) |v| std.mem.eql(u8, v, "true") else false;

    const id = scheduleCron(allocator, schedule, prompt, recurring, durable, req.cwd) catch |err| switch (err) {
        error.TooManyCronJobs => return std.fmt.allocPrint(allocator, "Too many scheduled jobs (max {d}). Cancel one with CronDelete first.", .{MAX_CRON_JOBS}),
        else => return err,
    };

    var desc_buf: [64]u8 = undefined;
    const desc = cron.describeSchedule(schedule, &desc_buf);

    return std.fmt.allocPrint(
        allocator,
        "Scheduled {s} job {s} ({s}). {s}{s}Cancel with CronDelete.",
        .{
            if (recurring) "recurring" else "one-shot",
            id,
            desc,
            if (durable) "Durable (survives restarts). " else "Session-only. ",
            if (recurring) "Auto-expires after 7 days. " else "",
        },
    );
}

fn handleCronDelete(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const id = getArg(req.args, "id") orelse return missingArg(allocator, "id");
    return removeCronJob(allocator, id);
}

/// commands-20: pub wrapper so the /loops slash command can cancel a job by
/// id without needing a full ToolExecutionRequest. Identical body to what
/// handleCronDelete did inline; shared by both callers now.
pub fn removeCronJob(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    const store = try getCronStore(allocator);
    if (store.remove(id)) {
        return std.fmt.allocPrint(allocator, "Cancelled job {s}.", .{id});
    }
    return std.fmt.allocPrint(allocator, "Job not found: {s}", .{id});
}

/// commands-20: made pub so the /loops slash command (a thin management
/// layer over the jobs /loop already creates) can list the same store the
/// CronList tool renders, without a second listing engine.
pub fn handleCronList(allocator: std.mem.Allocator, _: ?*mcp_client.Client, _: ToolExecutionRequest) ![]u8 {
    const store = try getCronStore(allocator);
    const entries = store.list();
    if (entries.len == 0) {
        return allocator.dupe(u8, "No scheduled jobs.");
    }

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();

    try w.print("{d} scheduled job(s):\n", .{entries.len});
    for (entries) |entry| {
        var desc_buf: [64]u8 = undefined;
        const desc = cron.describeSchedule(entry.schedule, &desc_buf);
        try w.print("  {s}  {s}  {s}  \"{s}\"\n", .{
            entry.id,
            desc,
            if (entry.recurring) "recurring" else "one-shot",
            if (entry.prompt.len > 60) entry.prompt[0..60] else entry.prompt,
        });
    }
    return out.toOwnedSlice();
}

// --- ToolSearch handler ---

const tool_schemas = @import("tool_schemas.zig");

fn handleToolSearch(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const query = getArg(req.args, "query") orelse return missingArg(allocator, "query");
    const max_results = parseUsize(getArg(req.args, "max_results"), 5);

    // The deferred half of the tool set now includes a connected MCP
    // server's tools -- under the documented default ("MCP tools are
    // deferred and discovered on demand") that is MOST of them -- so
    // ToolSearch has to be able to load an `mcp__<server>__<tool>` schema,
    // not just a builtin. `.all` rather than `.deferred`: a model that asks
    // for a tool whose schema is already in the request should get the
    // schema, not "no tools matched".
    const mcp_pool: []types.ToolSchema = if (mcp) |client|
        tool_schemas.collectMcpToolSchemas(allocator, client, .{}, .all) catch &.{}
    else
        &.{};
    defer if (mcp_pool.len > 0) tool_schemas.freeSchemas(allocator, mcp_pool);

    // The searchable pool: the builtins, then this session's MCP tools, minus
    // every tool this session does not have. ToolSearch answers a NAME with a
    // full SCHEMA, so without the filter it was a way around the tool set --
    // `select:mcp__bench__echo` returned the schema of a tool the operator had
    // removed with `--disallowedTools`/`permissions.deny`/`--restricted`, or
    // one outside the active agent's `tools:` list, and the model then spent a
    // round calling a tool dispatch refuses. Entries are borrowed from
    // `builtin_schemas` and `mcp_pool`.
    var pool: std.ArrayList(types.ToolSchema) = .empty;
    defer pool.deinit(allocator);
    try pool.ensureTotalCapacity(allocator, tool_schemas.builtin_schemas.len + mcp_pool.len);
    for (tool_schemas.builtin_schemas) |schema| {
        if (!toolSearchDiscloses(req, schema.name)) continue;
        pool.appendAssumeCapacity(schema);
    }
    for (mcp_pool) |schema| {
        if (!toolSearchDiscloses(req, schema.name)) continue;
        pool.appendAssumeCapacity(schema);
    }

    // "select:Read,Edit,Grep" -- exact name lookup
    if (std.mem.startsWith(u8, query, "select:")) {
        const names_csv = query["select:".len..];
        var out = std_io.StringBuilder.init(allocator);
        // `defer` (safe after `toOwnedSlice`): errdefer plus the explicit
        // deinit on the no-match path deinit-ed it twice if allocPrint failed.
        defer out.deinit();
        const w = out.writer();
        try w.writeAll("<functions>\n");
        var found: usize = 0;
        var it = std.mem.splitScalar(u8, names_csv, ',');
        while (it.next()) |raw_name| {
            const name = std.mem.trim(u8, raw_name, " \t");
            if (name.len == 0) continue;
            if (findSearchableSchema(pool.items, name)) |schema| {
                try writeFunctionEntry(w, schema);
                // Loaded: promote it into the next request's `tools` array.
                if (req.disclosed_tools) |set| set.record(schema.name);
                found += 1;
            }
        }
        try w.writeAll("</functions>\n");
        if (found == 0) {
            return std.fmt.allocPrint(allocator, "No tools matched the query: {s}", .{query});
        }
        return out.toOwnedSlice();
    }

    // Scored keyword search. Ported from
    // claude-code-main/src/tools/ToolSearchTool/ToolSearchTool.ts:186-302:
    // exact-name fast path, mcp__ prefix fast path, then a +required-aware
    // scored ranking over name parts / search_hint / description. Replaces the
    // old plain containsIgnoreCase substring match.
    return scoredKeywordSearch(allocator, query, max_results, pool.items, req.disclosed_tools);
}

/// May `ToolSearch` disclose the schema of the tool named `tool_name`?
/// Null filter (every caller outside the tool gate) means yes, as before.
fn toolSearchDiscloses(req: ToolExecutionRequest, tool_name: []const u8) bool {
    const filter = req.tool_visibility orelse return true;
    return filter.allows(tool_name);
}

/// The one tool named `name`, case-insensitively, from the searchable pool
/// (the builtins first, then this session's MCP tools). Builtins win a tie,
/// which they cannot actually have: an MCP name always carries the `mcp__`
/// prefix.
fn findSearchableSchema(pool: []const types.ToolSchema, name: []const u8) ?types.ToolSchema {
    for (pool) |schema| {
        if (std.ascii.eqlIgnoreCase(schema.name, name)) return schema;
    }
    return null;
}

/// One `<function>` entry. `name` and `description` go through
/// `std.json.fmt` so a description containing a quote or a backslash cannot
/// break the JSON the model has to parse -- an MCP server authors its own
/// description text, so this is untrusted input on the tool-search path.
/// `parameters` is already a JSON document and is emitted verbatim.
fn writeFunctionEntry(w: anytype, schema: types.ToolSchema) !void {
    try w.print("<function>{{\"name\":{f},\"description\":{f},\"parameters\":{s}}}</function>\n", .{
        std.json.fmt(schema.name, .{}),
        std.json.fmt(schema.description, .{}),
        if (schema.json_schema.len > 0) schema.json_schema else "{}",
    });
}

/// Returns the rendered `<functions>` block for the top-`max_results` tools
/// matching `query`, or a "No tools matched" message. All work happens inside
/// a per-search arena so the parsed name parts and lowercased buffers do not
/// leak.
fn scoredKeywordSearch(
    allocator: std.mem.Allocator,
    query: []const u8,
    max_results: usize,
    pool: []const types.ToolSchema,
    disclosed: ?*tool_schemas.DisclosedToolSet,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const query_lower = try parse_helpers_toLower(arena, std.mem.trim(u8, query, " \t\r\n"));

    // `pool` is the one searchable set the caller assembled -- the builtins
    // plus this session's MCP tools, minus whatever the session does not have
    // -- so the fast paths and the scored ranking all see the same tools. The
    // `mcp__` prefix fast path below used to search `builtin_schemas`, where
    // no `mcp__` name has ever existed, so it could never match.

    // Fast path: query equals a tool name exactly (case-insensitive). Handles
    // models that pass a bare tool name instead of the select: prefix.
    for (pool) |schema| {
        if (parse_helpers.eqlIgnoreCase(schema.name, query_lower)) {
            var single = [_]types.ToolSchema{schema};
            return renderSchemas(allocator, single[0..], disclosed);
        }
    }

    // Fast path: query looks like an mcp__server prefix -> prefix-match names.
    if (std.mem.startsWith(u8, query_lower, "mcp__") and query_lower.len > 5) {
        var prefix_hits: std.ArrayList(types.ToolSchema) = .empty;
        defer prefix_hits.deinit(arena);
        for (pool) |schema| {
            if (prefix_hits.items.len >= max_results) break;
            if (parse_helpers.startsWithIgnoreCase(schema.name, query_lower)) {
                try prefix_hits.append(arena, schema);
            }
        }
        if (prefix_hits.items.len > 0) {
            return renderSchemas(allocator, prefix_hits.items, disclosed);
        }
    }

    const terms = try tool_search_score.partitionTerms(arena, query_lower);
    // arena owns the term slices; no explicit deinit needed.

    const Scored = struct { schema: types.ToolSchema, score: i32 };
    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(arena);

    for (pool) |schema| {
        const parsed = try tool_search_score.parseToolName(arena, schema.name);
        const desc_lower = try parse_helpers_toLower(arena, schema.description);
        const hint_lower = try parse_helpers_toLower(arena, schema.search_hint);

        // Pre-filter: every +required term must match name/desc/hint.
        if (terms.required.len > 0 and
            !tool_search_score.matchesAllRequired(parsed, desc_lower, hint_lower, terms.required))
        {
            continue;
        }

        const s = tool_search_score.scoreTool(parsed, desc_lower, hint_lower, terms.scoring);
        if (s <= 0) continue;
        try scored.append(arena, .{ .schema = schema, .score = s });
    }

    // Sort by score descending (stable: ties keep table order).
    std.mem.sort(Scored, scored.items, {}, struct {
        fn lessThan(_: void, a: Scored, b: Scored) bool {
            return a.score > b.score;
        }
    }.lessThan);

    if (scored.items.len == 0) {
        return std.fmt.allocPrint(allocator, "No tools matched the query: {s}", .{query});
    }

    const limit = @min(max_results, scored.items.len);
    var hits: std.ArrayList(types.ToolSchema) = .empty;
    defer hits.deinit(arena);
    for (scored.items[0..limit]) |item| {
        try hits.append(arena, item.schema);
    }
    return renderSchemas(allocator, hits.items, disclosed);
}

/// Render the `<functions>` JSON block for the given schemas, in order, and
/// record each one as disclosed so the next request carries its schema.
fn renderSchemas(
    allocator: std.mem.Allocator,
    schemas: []const types.ToolSchema,
    disclosed: ?*tool_schemas.DisclosedToolSet,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.writeAll("<functions>\n");
    for (schemas) |schema| {
        try writeFunctionEntry(w, schema);
        if (disclosed) |set| set.record(schema.name);
    }
    try w.writeAll("</functions>\n");
    return out.toOwnedSlice();
}

/// Lowercase `s` into a freshly arena-allocated buffer (small local helper to
/// keep scoring inputs case-folded).
fn parse_helpers_toLower(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try arena.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

// --- TodoWrite handler (#568) ---
// V1 todo API compatibility shim. Maps todos[] onto V2 task operations.

fn handleTodoWrite(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return todo_write.execute(allocator, req.cwd, req.args);
}

// --- McpAuth handler (#568) ---
// Starts the MCP server OAuth flow and returns the auth URL.

fn handleMcpAuth(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return mcp_auth.execute(allocator, req.args);
}

// --- REPL handler (#568) ---
// Batch primitive tool calls. Minimal port - summarizes the call list;
// full dispatch wiring is deferred (needs runtime ToolExecContext).

fn handleRepl(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    return repl_tool.execute(allocator, req.args);
}

// --- Brief handler ---

fn handleBrief(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const path = getArg(req.args, "path") orelse return missingArg(allocator, "path");
    const label = getArg(req.args, "label") orelse path;
    const max_bytes = parseUsize(getArg(req.args, "max_bytes"), 65_536);

    const helpers = @import("helpers.zig");
    const abs = try helpers.normalizePath(allocator, req.cwd, path);
    defer allocator.free(abs);

    const content = std.Io.Dir.cwd().readFileAlloc(rt.io, abs, allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return std.fmt.allocPrint(allocator, "error: file not found: {s}", .{path}),
        error.FileTooBig => return std.fmt.allocPrint(allocator, "error: file exceeds max_bytes ({d}). Use a smaller max_bytes or Read with offset/limit.", .{max_bytes}),
        error.IsDir => return std.fmt.allocPrint(allocator, "error: '{s}' is a directory, not a file.", .{path}),
        error.AccessDenied => return std.fmt.allocPrint(allocator, "error: access denied: {s}", .{path}),
        else => return std.fmt.allocPrint(allocator, "error reading '{s}': {s}", .{ path, @errorName(err) }),
    };
    defer allocator.free(content);

    return std.fmt.allocPrint(
        allocator,
        "<brief label=\"{s}\" path=\"{s}\" bytes=\"{d}\">\n{s}\n</brief>",
        .{ label, path, content.len, content },
    );
}

// --- tools-04: SendUserMessage ---

/// The real reference tool at the "Brief" legacy-alias target: deliver a
/// message directly to the user. zcode's tool result already surfaces as
/// user-visible output, so this is a thin, honest pass-through -- the value
/// is in the tool EXISTING and being distinct from AttachContext/Brief, not
/// in any extra formatting.
fn handleSendUserMessage(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const message = getArg(req.args, "message") orelse return missingArg(allocator, "message");
    return allocator.dupe(u8, message);
}

// --- tools-08: Monitor ---

/// Run a shell command via the same background-task runner Bash's
/// `run_in_background` uses, so the caller is notified via the normal
/// task-completion path when it exits.
///
/// DOCUMENTED DEVIATION: the reference wakes the agent on EVERY emitted
/// stdout line (a true streaming push). This implementation wakes on
/// command EXIT only (reusing the existing background-task notification),
/// not per-line -- true per-line wakeups would need the agent's turn loop
/// (agent_runtime.zig, outside this package's ownership) to poll the
/// growing output file and re-invoke the model on each new line, which is a
/// larger, cross-cutting change tracked separately rather than half-wired
/// here.
fn handleMonitor(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const command = getArg(req.args, "command") orelse return missingArg(allocator, "command");
    const description = getArg(req.args, "description") orelse "monitored command";
    const title_owned = backgroundShellTitle(allocator, command) catch null;
    defer if (title_owned) |buf| allocator.free(buf);
    const title = title_owned orelse "monitor";
    const sandboxed_command = try shell_tool.buildBackgroundCommandStringWithSnapshot(allocator, req.cwd, command, req.sandbox_profile, req.shell_snapshot_path, req.extra_dirs);
    defer allocator.free(sandboxed_command);
    const raw = try ext_tool.taskRun(allocator, req.cwd, null, title, sandboxed_command, description, "monitor", "normal", "");
    defer allocator.free(raw);
    return renderManagedBackgroundShellStart(allocator, raw, req.collects_background_outcome);
}

// --- tools-09: ScheduleWakeup ---

/// Clamp a requested `/loop` dynamic-mode wakeup delay to the reference's
/// [60, 3600] second range. Exported for direct unit testing -- pure, no IO.
pub fn clampScheduleWakeupDelaySeconds(raw: ?[]const u8) usize {
    const parsed = parseUsize(raw, 300);
    return @min(@max(parsed, 60), 3600);
}

/// Self-paced /loop dynamic-mode wake control.
///
/// DOCUMENTED DEVIATION: the clamp/validation logic here is real and
/// unit-tested, and the tool is fully dispatchable, but this does not reach
/// into zcode's actual `/loop` dynamic-mode scheduler (owned by a different
/// package) to reschedule the next iteration -- it only returns the
/// acknowledgment text the model would see. Wiring the scheduler itself is
/// tracked as a follow-up.
fn handleScheduleWakeup(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    if (parseBool(getArg(req.args, "stop") orelse "false")) {
        return allocator.dupe(u8, "loop stopped: no further wakeup scheduled.");
    }
    if (parseBool(getArg(req.args, "noop") orelse "false")) {
        return allocator.dupe(u8, "acknowledged: schedule unchanged.");
    }
    const delay = clampScheduleWakeupDelaySeconds(getArg(req.args, "delaySeconds"));
    const prompt = getArg(req.args, "prompt") orelse "";
    const reason = getArg(req.args, "reason") orelse "";
    return std.fmt.allocPrint(allocator, "wakeup scheduled in {d}s\nprompt={s}\nreason={s}", .{ delay, prompt, reason });
}

// --- tools-10: ListAgents ---

/// Lists SendMessage-addressable agents. Derived from open-task ownership
/// (task.zig's `getAgentStatuses`, which buckets unresolved tasks by owner --
/// a background AgentRun spawn or a claimed task both register their owner
/// there), mirroring the reference's "in-process subagents you spawned, the
/// teammates on your team" framing without needing a separate live-session
/// registry.
fn handleListAgents(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const statuses = try ext_tool.getAgentStatuses(allocator, req.cwd);
    defer ext_tool.freeAgentStatuses(allocator, statuses);

    if (statuses.len == 0) {
        return allocator.dupe(u8, "No addressable agents right now -- SendMessage(to=...) has nothing to target yet.");
    }

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("Addressable agents ({d}):\n", .{statuses.len});
    for (statuses) |s| {
        try out.writer().print("- {s} ({s})\n", .{ s.name, if (s.busy) "busy" else "idle" });
    }
    return out.toOwnedSlice();
}

// --- tools-11: ReportFindings ---

fn findingsStrField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string and v.string.len > 0) return v.string;
    }
    return null;
}

/// Render a code-review findings list as a structured block, so the REPL has
/// a typed list to show instead of ad hoc prose. Validates the `findings`
/// array shape; a malformed payload returns a model-readable error instead
/// of crashing.
fn handleReportFindings(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const findings_json = getArg(req.args, "findings") orelse return missingArg(allocator, "findings");
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, findings_json, .{}) catch {
        return allocator.dupe(u8, "error: 'findings' must be a JSON array");
    };
    defer parsed.deinit();
    if (parsed.value != .array) return allocator.dupe(u8, "error: 'findings' must be a JSON array");

    const level = getArg(req.args, "level") orelse "";
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    if (level.len > 0) try out.writer().print("[level={s}]\n", .{level});

    if (parsed.value.array.items.len == 0) {
        try out.writer().writeAll("No findings survived verification.\n");
        return out.toOwnedSlice();
    }

    try out.writer().print("Findings ({d}):\n\n", .{parsed.value.array.items.len});
    for (parsed.value.array.items, 0..) |item, i| {
        if (item != .object) continue;
        const obj = item.object;
        const file = findingsStrField(obj, "file") orelse "";
        const summary = findingsStrField(obj, "summary") orelse "";
        const failure = findingsStrField(obj, "failure_scenario") orelse "";
        const category = findingsStrField(obj, "category") orelse "";
        const verdict = findingsStrField(obj, "verdict") orelse "";
        const outcome = findingsStrField(obj, "outcome") orelse "";

        try out.writer().print("{d}. {s}", .{ i + 1, summary });
        if (category.len > 0) try out.writer().print(" [{s}]", .{category});
        if (verdict.len > 0) try out.writer().print(" ({s})", .{verdict});
        try out.writer().writeAll("\n");
        if (file.len > 0) {
            if (obj.get("line")) |line_val| {
                if (line_val == .integer) {
                    try out.writer().print("   {s}:{d}\n", .{ file, line_val.integer });
                } else {
                    try out.writer().print("   {s}\n", .{file});
                }
            } else {
                try out.writer().print("   {s}\n", .{file});
            }
        }
        if (failure.len > 0) try out.writer().print("   {s}\n", .{failure});
        if (outcome.len > 0) try out.writer().print("   outcome: {s}\n", .{outcome});
    }
    return out.toOwnedSlice();
}

// --- tools-12: PushNotification / SendUserFile ---

const os_notify = @import("../core/os_notify.zig");

/// OS-level push notification, built directly on the existing
/// os_notify.zig primitive (already exercised by its own tests, and a
/// no-op under `builtin.is_test` so this dispatch handler never pops a
/// real desktop notification during `zig build test`).
fn handlePushNotification(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const title = getArg(req.args, "title") orelse return missingArg(allocator, "title");
    const message = getArg(req.args, "message") orelse return missingArg(allocator, "message");
    os_notify.notify(allocator, title, message);
    return std.fmt.allocPrint(allocator, "notification sent: {s} - {s}", .{ title, message });
}

/// Surfaces a finished deliverable file + message. Renders a tagged block
/// the REPL can recognize as a dedicated "user file" output rather than a
/// plain assistant-text file mention.
fn handleSendUserFile(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const path = getArg(req.args, "file_path") orelse getArg(req.args, "path") orelse return missingArg(allocator, "file_path");
    const message = getArg(req.args, "message") orelse "";
    return std.fmt.allocPrint(allocator, "[user_file]\npath={s}\nmessage={s}", .{ path, message });
}

// --- tools-14: EndConversation ---

/// Minimal deferred termination signal.
///
/// DOCUMENTED DEVIATION: returns a fixed closing message plus a
/// `[end_conversation=true]` sentinel line (the same embedded-marker
/// convention `renderManagedBackgroundShellStart` uses for background-task
/// start markers), but does not itself reach into the REPL's turn loop
/// (agent_runtime.zig, outside this package's ownership) to force
/// termination. Wiring the REPL to watch for that sentinel and end the
/// session is a follow-up for whichever package owns that loop.
fn handleEndConversation(allocator: std.mem.Allocator, _: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const reason = getArg(req.args, "reason") orelse "";
    if (reason.len > 0) {
        return std.fmt.allocPrint(allocator, "[end_conversation=true]\nGoodbye. ({s})", .{reason});
    }
    return allocator.dupe(u8, "[end_conversation=true]\nGoodbye.");
}

// --- tools-13: ReadMcpResourceDirTool ---

/// List the direct children of a directory resource. mcp_client models
/// resources as a flat list keyed by URI (there is no separate
/// directory-resource concept), so "direct child of `uri`" is derived
/// structurally: a resource whose URI starts with "<uri>/" and has no
/// further "/" after that prefix (a grandchild is excluded).
fn handleMcpResourceReadDir(allocator: std.mem.Allocator, mcp: ?*mcp_client.Client, req: ToolExecutionRequest) ![]u8 {
    const server = getArg(req.args, "server") orelse return missingArg(allocator, "server");
    const uri = getArg(req.args, "uri") orelse return missingArg(allocator, "uri");
    if (mcp == null) return allocator.dupe(u8, "MCP client unavailable");

    const resources = try mcp.?.listResources(server);
    defer mcp_client.freeResourceInfos(allocator, resources);

    const prefix = try std.fmt.allocPrint(allocator, "{s}/", .{std.mem.trimEnd(u8, uri, "/")});
    defer allocator.free(prefix);

    var children = std.array_list.Managed(mcp_client.ResourceInfo).init(allocator);
    defer children.deinit();
    for (resources) |r| {
        if (!std.mem.startsWith(u8, r.uri, prefix)) continue;
        const rest = r.uri[prefix.len..];
        if (std.mem.indexOfScalar(u8, rest, '/') != null) continue; // grandchild, not a direct child
        try children.append(r);
    }
    return renderResourceList(allocator, children.items);
}

const testing = std.testing;

test "parse mcp tool name" {
    const parsed = parseMcpToolName("mcp::demo::echo").?;
    try testing.expectEqualStrings("demo", parsed.server);
    try testing.expectEqualStrings("echo", parsed.tool);
    try testing.expect(parseMcpToolName("mcp::broken") == null);
}

test "parse canonical mcp__ tool name" {
    const parsed = parseMcpToolName("mcp__chrome__navigate").?;
    try testing.expectEqualStrings("chrome", parsed.server);
    try testing.expectEqualStrings("navigate", parsed.tool);
    // server-only canonical name has no tool to dispatch -> rejected.
    try testing.expect(parseMcpToolName("mcp__chrome") == null);
    try testing.expect(parseMcpToolName("Write") == null);
}

test "bench-r1 headless-contract: StructuredOutput reads its kv args as the JSON document they were" {
    // A provider's native `tool_use.input` object is flattened into zcode's
    // `key=value;...` mini-format by `core/parse_json.parseNativeToolCallsJson`
    // before any handler sees it. Demanding a leading `{` therefore rejected
    // every REAL call: the tool answered "expected a JSON object as the tool
    // arguments" to a model that had sent exactly that.
    const alloc = testing.allocator;

    const from_kv = try structuredOutputCandidate(alloc, "functions=[\"alpha\",\"beta\"]");
    defer alloc.free(from_kv);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, from_kv, .{});
    defer parsed.deinit();
    const arr = parsed.value.object.get("functions").?.array;
    try testing.expectEqual(@as(usize, 2), arr.items.len);
    try testing.expectEqualStrings("alpha", arr.items[0].string);
    try testing.expectEqualStrings("beta", arr.items[1].string);

    // Args that already ARE a JSON object pass straight through.
    const from_json = try structuredOutputCandidate(alloc, "{\"functions\":[\"alpha\"]}");
    defer alloc.free(from_json);
    try testing.expectEqualStrings("{\"functions\":[\"alpha\"]}", from_json);

    // And the whole path end to end: a kv-shaped call validates against the
    // caller's schema and comes back as the structured object.
    const out = try dispatch(alloc, null, .{
        .name = "StructuredOutput",
        .args = "functions=[\"alpha\",\"beta\"]",
        .cwd = "",
        .browser = null,
        .response_schema = "{\"type\":\"object\",\"required\":[\"functions\"],\"properties\":{\"functions\":{\"type\":\"array\"}}}",
    });
    defer alloc.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "does not match required schema") == null);
    try testing.expect(std.mem.indexOf(u8, out, "alpha") != null);
}

test "canonical mcp__chrome name routes to browser bridge" {
    const parsed = parseMcpToolName("mcp__chrome__navigate").?;
    try testing.expectEqualStrings("chrome", parsed.server);
    // dispatch routes any "mcp__..." (and legacy "mcp::...") name to the dynamic
    // MCP handler; with no browser bridge it reports the bridge is unavailable
    // rather than treating the name as an unknown tool.
    const out = try dispatch(testing.allocator, null, .{ .name = "mcp__chrome__navigate", .args = "{}", .cwd = "", .browser = null });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "Chrome bridge not available") != null);
}

test "legacy mcp:: chrome name still routes to browser bridge" {
    const out = try dispatch(testing.allocator, null, .{ .name = "mcp::chrome::navigate", .args = "{}", .cwd = "", .browser = null });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "Chrome bridge not available") != null);
}

test "msToSecsOrFallback converts milliseconds to seconds rounded up" {
    try testing.expectEqual(@as(usize, 120), msToSecsOrFallback("120000", 9999));
    try testing.expectEqual(@as(usize, 600), msToSecsOrFallback("600000", 9999));
    // 1500 ms -> 2 s (round up so "1.5 s" doesn't collapse to 1 s).
    try testing.expectEqual(@as(usize, 2), msToSecsOrFallback("1500", 9999));
    // Sub-second values must round to at least 1 s.
    try testing.expectEqual(@as(usize, 1), msToSecsOrFallback("500", 9999));
    try testing.expectEqual(@as(usize, 1), msToSecsOrFallback("1", 9999));
}

// The dispatch-level ToolSearch tests pass args as the object BODY (no outer
// braces) to match how getArg consumes args in this codebase (see the
// arg_parse tests; the runtime feeds handlers the unwrapped argument body).

test "ToolSearch select: CSV still returns both tools" {
    const out = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"select:Read,Edit\"",
        .cwd = "",
        .browser = null,
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"Read\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"Edit\"") != null);
}

test "ToolSearch keyword fetch web ranks WebFetch first" {
    const out = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"fetch web\"",
        .cwd = "",
        .browser = null,
    });
    defer testing.allocator.free(out);
    // WebFetch should appear and be the first function block emitted.
    const wf = std.mem.indexOf(u8, out, "\"name\":\"WebFetch\"");
    try testing.expect(wf != null);
    // No other function block should come before WebFetch's.
    const first_fn = std.mem.indexOf(u8, out, "<function>").?;
    try testing.expect(wf.? < first_fn + 200); // WebFetch is in the first block
}

test "ToolSearch +required pre-filters to matching tools" {
    // "+web" requires "web" in name/desc/hint; "fetch" ranks the rest.
    const out = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"+web fetch\",\"max_results\":10",
        .cwd = "",
        .browser = null,
    });
    defer testing.allocator.free(out);
    // WebFetch and WebSearch carry "web"; results must include WebFetch and
    // must NOT include an unrelated tool like Read.
    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"WebFetch\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"Read\"") == null);
}

test "ToolSearch bare tool name fast-path returns that tool" {
    const out = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"WebFetch\"",
        .cwd = "",
        .browser = null,
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"WebFetch\"") != null);
}

test "bench-r9: every ToolSearch function entry is parseable JSON" {
    // ToolSearch now renders MCP tool schemas too, and an MCP server writes
    // its own description text -- a bare `"` or `\` in it used to produce a
    // `<function>` body the model could not parse. Every entry goes through
    // `std.json.fmt`, so a whole-registry render must parse cleanly. `select:`
    // on the builtins is the cheapest way to cover the shared renderer.
    const out = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"select:Read,Edit,Bash,WebFetch,Grep\"",
        .cwd = "",
        .browser = null,
    });
    defer testing.allocator.free(out);

    var rest = out;
    var entries: usize = 0;
    while (std.mem.indexOf(u8, rest, "<function>")) |open| {
        const after = rest[open + "<function>".len ..];
        const close = std.mem.indexOf(u8, after, "</function>") orelse break;
        const body = after[0..close];
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, body, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value == .object);
        try testing.expect(parsed.value.object.get("name") != null);
        try testing.expect(parsed.value.object.get("parameters") != null);
        entries += 1;
        rest = after[close..];
    }
    try testing.expectEqual(@as(usize, 5), entries);
}

test "bench-r9: ToolSearch does not disclose a tool the session does not have" {
    // ToolSearch answers a NAME with a full SCHEMA, so a tool the operator
    // removed (`--disallowedTools`, `permissions.deny`, `--restricted`) or one
    // outside a subagent's `tools:` list must not come back from it -- by name
    // or by keyword. The tool gate resolves the predicate
    // (`agent_tools.ToolVisibility`); this stands in for it.
    const Hidden = struct {
        fn allows(_: *const anyopaque, name: []const u8) bool {
            return !std.mem.eql(u8, name, "WebFetch");
        }
    };
    const dummy: u8 = 0;
    const filter = ToolVisibilityFilter{ .ctx = @ptrCast(&dummy), .allows_fn = Hidden.allows };

    {
        const out = try dispatch(testing.allocator, null, .{
            .name = "ToolSearch",
            .args = "\"query\":\"select:WebFetch,Read\"",
            .cwd = "",
            .browser = null,
            .tool_visibility = filter,
        });
        defer testing.allocator.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"WebFetch\"") == null);
        try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"Read\"") != null);
    }

    // The keyword path shares the pool, including the bare-name fast path that
    // bypasses scoring entirely.
    {
        const out = try dispatch(testing.allocator, null, .{
            .name = "ToolSearch",
            .args = "\"query\":\"WebFetch\"",
            .cwd = "",
            .browser = null,
            .tool_visibility = filter,
        });
        defer testing.allocator.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"WebFetch\"") == null);
    }

    // Without a filter (the API server, a direct dispatch) nothing changes.
    {
        const out = try dispatch(testing.allocator, null, .{
            .name = "ToolSearch",
            .args = "\"query\":\"select:WebFetch\"",
            .cwd = "",
            .browser = null,
        });
        defer testing.allocator.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"WebFetch\"") != null);
    }
}

test "ToolSearch no match returns plain message" {
    const out = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"zzqqxx nonexistentkeyword\"",
        .cwd = "",
        .browser = null,
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "No tools matched") != null);
}

test "bench-r10: every tool the deferred-tool advisory names is discoverable AND callable" {
    // The advisory ships in every system prompt and tells the model these
    // names exist and can be loaded with ToolSearch. Two promises, so two
    // failure modes: a name ToolSearch cannot resolve (the model spends a
    // round trip and gets "No tools matched"), and a name with no dispatch
    // entry (the model spends a second round trip and gets "unknown tool").
    // A tool advertised as discoverable has to be callable after discovery,
    // or it must not be advertised at all. `Monitor` is the live example --
    // round 9 saw a model burn a turn on `ToolSearch select:Monitor` -- and
    // this is the invariant that keeps the promise honest for all of them.
    const advisory = try tool_schemas.renderDeferredToolNamesList(testing.allocator);
    defer testing.allocator.free(advisory);
    try testing.expect(advisory.len > 0);

    var offenders: usize = 0;
    var checked: usize = 0;
    var it = std.mem.splitSequence(u8, advisory, ", ");
    while (it.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) continue;
        checked += 1;

        // Half one: ToolSearch resolves the name to a schema.
        const query = try std.fmt.allocPrint(testing.allocator, "\"query\":\"select:{s}\"", .{name});
        defer testing.allocator.free(query);
        const found = try dispatch(testing.allocator, null, .{
            .name = "ToolSearch",
            .args = query,
            .cwd = "",
            .browser = null,
        });
        defer testing.allocator.free(found);
        const quoted = try std.fmt.allocPrint(testing.allocator, "\"name\":\"{s}\"", .{name});
        defer testing.allocator.free(quoted);
        if (std.mem.indexOf(u8, found, quoted) == null) {
            std.debug.print("deferred tool `{s}` is advertised but ToolSearch cannot load it\n", .{name});
            offenders += 1;
            continue;
        }

        // Half two: there is something to call once it has been loaded.
        var dispatchable = false;
        for (dispatch_table) |entry| {
            if (matchesName(name, entry.names)) {
                dispatchable = true;
                break;
            }
        }
        if (!dispatchable) {
            std.debug.print("deferred tool `{s}` has a schema but no dispatch entry\n", .{name});
            offenders += 1;
        }
    }
    try testing.expect(checked > 10);
    try testing.expectEqual(@as(usize, 0), offenders);
}

test "msToSecsOrFallback returns fallback for invalid or zero values" {
    try testing.expectEqual(@as(usize, 300), msToSecsOrFallback("abc", 300));
    try testing.expectEqual(@as(usize, 300), msToSecsOrFallback("", 300));
    try testing.expectEqual(@as(usize, 300), msToSecsOrFallback("0", 300));
    try testing.expectEqual(@as(usize, 300), msToSecsOrFallback(null, 300));
    try testing.expectEqual(@as(usize, 300), msToSecsOrFallback("-100", 300));
}

test "bashTimeoutBounds falls back to hardcoded 120/600 when env is unset" {
    // Relies on the host not having ZCODE_BASH_* or BASH_* set. Our
    // test runner doesn't set them; if a future CI setup does,
    // switch to a manual bounds-computation test that threads the
    // env map explicitly.
    const bounds = bashTimeoutBounds();
    try testing.expect(bounds.default_secs > 0);
    try testing.expect(bounds.max_secs >= bounds.default_secs);
    // Unless the host has overridden, we expect the canonical defaults.
    if (@import("../core/env.zig").getenv("ZCODE_BASH_DEFAULT_TIMEOUT_MS") == null and
        @import("../core/env.zig").getenv("BASH_DEFAULT_TIMEOUT_MS") == null)
    {
        try testing.expectEqual(@as(usize, 120), bounds.default_secs);
    }
    if (@import("../core/env.zig").getenv("ZCODE_BASH_MAX_TIMEOUT_MS") == null and
        @import("../core/env.zig").getenv("BASH_MAX_TIMEOUT_MS") == null)
    {
        try testing.expectEqual(@as(usize, 600), bounds.max_secs);
    }
}

test "resolveShellTimeout uses timeout_seconds as-is" {
    const bounds = ShellTimeoutBounds{ .default_secs = 120, .max_secs = 600 };
    try testing.expectEqual(@as(usize, 60), resolveShellTimeout("60", null, bounds));
    try testing.expectEqual(@as(usize, 300), resolveShellTimeout("300", null, bounds));
    // Above the cap -> clamp to max.
    try testing.expectEqual(@as(usize, 600), resolveShellTimeout("10000", null, bounds));
}

test "resolveShellTimeout converts ms to seconds for the reference schema's `timeout` field" {
    const bounds = ShellTimeoutBounds{ .default_secs = 120, .max_secs = 600 };
    // The motivating bug: reference schema value 120000 ms = 2 minutes.
    // Old code treated this as 120000 seconds and clamped to 600s,
    // overshooting by 5x. New code divides by 1000 -> 120s.
    try testing.expectEqual(@as(usize, 120), resolveShellTimeout(null, "120000", bounds));
    // 300 seconds worth of ms.
    try testing.expectEqual(@as(usize, 300), resolveShellTimeout(null, "300000", bounds));
    // Above ms-cap should clamp to seconds-cap.
    try testing.expectEqual(@as(usize, 600), resolveShellTimeout(null, "999999999", bounds));
}

test "resolveShellTimeout ms round-up prevents sub-second collapse" {
    const bounds = ShellTimeoutBounds{ .default_secs = 120, .max_secs = 600 };
    // 500 ms -> 1 second (round up, not floor to 0)
    try testing.expectEqual(@as(usize, 1), resolveShellTimeout(null, "500", bounds));
    // 1500 ms -> 2 seconds
    try testing.expectEqual(@as(usize, 2), resolveShellTimeout(null, "1500", bounds));
    // 1 ms -> 1 second
    try testing.expectEqual(@as(usize, 1), resolveShellTimeout(null, "1", bounds));
}

test "resolveShellTimeout prefers timeout_seconds when both fields are set" {
    const bounds = ShellTimeoutBounds{ .default_secs = 120, .max_secs = 600 };
    // If the model sends both, the canonical seconds field wins.
    // (A real model would never do this, but be explicit about
    // precedence in case of future ambiguity.)
    try testing.expectEqual(@as(usize, 60), resolveShellTimeout("60", "999000", bounds));
}

test "resolveShellTimeout falls back to default when no field is set" {
    const bounds = ShellTimeoutBounds{ .default_secs = 120, .max_secs = 600 };
    try testing.expectEqual(@as(usize, 120), resolveShellTimeout(null, null, bounds));
    // Empty strings fall back via parseUsize's default behaviour.
    try testing.expectEqual(@as(usize, 120), resolveShellTimeout(null, "0", bounds));
}

test "resolveShellTimeout respects the env-configured bounds" {
    // Operator-set bounds: 5 min default, 30 min max.
    const bounds = ShellTimeoutBounds{ .default_secs = 300, .max_secs = 1800 };
    try testing.expectEqual(@as(usize, 300), resolveShellTimeout(null, null, bounds));
    try testing.expectEqual(@as(usize, 900), resolveShellTimeout("900", null, bounds));
    try testing.expectEqual(@as(usize, 1800), resolveShellTimeout("9999", null, bounds));
    // Reference ms value in the extended bounds: 900000 ms = 15 min = 900 s
    try testing.expectEqual(@as(usize, 900), resolveShellTimeout(null, "900000", bounds));
}

test "resolveReadMaxBytes falls back to 256 KiB when env is unset" {
    // Relies on the host not having either env var set. CI doesn't
    // set them; if a future runner does, this test becomes a noop.
    if (@import("../core/env.zig").getenv("ZCODE_FILE_READ_MAX_BYTES") != null) return;
    if (@import("../core/env.zig").getenv("CLAUDE_CODE_FILE_READ_MAX_BYTES") != null) return;
    try testing.expectEqual(READ_TOOL_MAX_BYTES_DEFAULT, resolveReadMaxBytes());
    // Sanity check that the default is 256 KiB, matching the
    // reference's MAX_OUTPUT_SIZE.
    try testing.expectEqual(@as(usize, 256 * 1024), READ_TOOL_MAX_BYTES_DEFAULT);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "resolveReadMaxBytes honors ZCODE_FILE_READ_MAX_BYTES" {
    if (@import("builtin").os.tag == .windows) return;

    _ = setenv("ZCODE_FILE_READ_MAX_BYTES", "524288", 1);
    defer _ = unsetenv("ZCODE_FILE_READ_MAX_BYTES");
    try testing.expectEqual(@as(usize, 524288), resolveReadMaxBytes());
}

test "resolveReadMaxBytes also accepts CLAUDE_CODE_FILE_READ_MAX_BYTES alias" {
    if (@import("builtin").os.tag == .windows) return;
    if (@import("../core/env.zig").getenv("ZCODE_FILE_READ_MAX_BYTES") != null) return;

    _ = setenv("CLAUDE_CODE_FILE_READ_MAX_BYTES", "1048576", 1);
    defer _ = unsetenv("CLAUDE_CODE_FILE_READ_MAX_BYTES");
    try testing.expectEqual(@as(usize, 1048576), resolveReadMaxBytes());
}

test "resolveReadMaxBytes falls back on invalid / zero values" {
    if (@import("builtin").os.tag == .windows) return;
    if (@import("../core/env.zig").getenv("CLAUDE_CODE_FILE_READ_MAX_BYTES") != null) return;

    // Non-numeric -> fallback
    _ = setenv("ZCODE_FILE_READ_MAX_BYTES", "huge", 1);
    try testing.expectEqual(READ_TOOL_MAX_BYTES_DEFAULT, resolveReadMaxBytes());

    // Zero -> fallback (would otherwise disable reads entirely)
    _ = setenv("ZCODE_FILE_READ_MAX_BYTES", "0", 1);
    try testing.expectEqual(READ_TOOL_MAX_BYTES_DEFAULT, resolveReadMaxBytes());

    // Empty string -> fallback
    _ = setenv("ZCODE_FILE_READ_MAX_BYTES", "", 1);
    try testing.expectEqual(READ_TOOL_MAX_BYTES_DEFAULT, resolveReadMaxBytes());

    _ = unsetenv("ZCODE_FILE_READ_MAX_BYTES");
}

test "resolveReadMaxBytes ZCODE variant wins over CLAUDE_CODE variant" {
    if (@import("builtin").os.tag == .windows) return;

    _ = setenv("ZCODE_FILE_READ_MAX_BYTES", "111111", 1);
    _ = setenv("CLAUDE_CODE_FILE_READ_MAX_BYTES", "999999", 1);
    defer _ = unsetenv("ZCODE_FILE_READ_MAX_BYTES");
    defer _ = unsetenv("CLAUDE_CODE_FILE_READ_MAX_BYTES");
    try testing.expectEqual(@as(usize, 111111), resolveReadMaxBytes());
}

test "handleFileRead accepts reference-schema file_path synonym" {
    // Models trained on claude-code-main emit `file_path` instead of
    // `path`. Without the synonym, handleFileRead fails with
    // "missing required field 'path'" and the model retries in a loop.
    if (@import("builtin").os.tag == .windows) return;

    file_tool.resetReadTrackerForTesting();
    defer file_tool.resetReadTrackerForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "demo.txt", .data = "hello from demo\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const req = ToolExecutionRequest{
        .name = "Read",
        .args = "file_path=demo.txt",
        .cwd = cwd,
    };
    const result = try handleFileRead(testing.allocator, null, req);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "missing required field") == null);
    try testing.expect(std.mem.indexOf(u8, result, "hello from demo") != null);
}

test "handleFileRead's whole-file budget is the documented cap, not 64 KiB" {
    // The documented limit is 256 KB, and it is the number an
    // unparameterised Read has to be measured against. `max_bytes` defaulted
    // to 64 KiB, so a 70 KiB file -- comfortably inside the documented
    // budget -- came back as a prefix with a footer. Now it is delivered
    // whole, and only a file over the real cap is refused.
    if (@import("builtin").os.tag == .windows) return;

    file_tool.resetReadTrackerForTesting();
    defer file_tool.resetReadTrackerForTesting();
    const env = @import("../core/env.zig");
    if (env.getenv("ZCODE_FILE_READ_MAX_BYTES") != null) return;
    if (env.getenv("CLAUDE_CODE_FILE_READ_MAX_BYTES") != null) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // 70 KiB in 200-byte lines: over the old 64 KiB default, under the
    // documented cap, and far enough under the 25k-token Read cap that this
    // is testing the byte budget and nothing else.
    const line: [199]u8 = @splat('y');
    var body = std_io.StringBuilder.init(testing.allocator);
    defer body.deinit();
    while (body.items().len < 70 * 1024) {
        try body.writer().print("{s}\n", .{&line});
    }
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "mid.txt", .data = body.items() });

    const result = try handleFileRead(testing.allocator, null, .{
        .name = "Read",
        .args = "file_path=mid.txt",
        .cwd = cwd,
    });
    defer testing.allocator.free(result);
    try testing.expect(!std.mem.startsWith(u8, result, "error:"));
    try testing.expect(std.mem.indexOf(u8, result, "limit for reading a whole file") == null);
    try testing.expect(std.mem.indexOf(u8, result, "showing first") == null);

    // And the refusal is keyed on the cap: lower it below the file and the
    // same call becomes an error instead of a silent prefix.
    file_tool.resetReadTrackerForTesting();
    try env.setOverride("ZCODE_FILE_READ_MAX_BYTES", "4096");
    defer env.clearOverrides();
    const refused = try handleFileRead(testing.allocator, null, .{
        .name = "Read",
        .args = "file_path=mid.txt",
        .cwd = cwd,
    });
    defer testing.allocator.free(refused);
    try testing.expect(std.mem.startsWith(u8, refused, "error:"));
    try testing.expect(std.mem.indexOf(u8, refused, "4096-byte limit") != null);
}

test "handleFileWrite accepts reference-schema file_path synonym" {
    if (@import("builtin").os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const req = ToolExecutionRequest{
        .name = "Write",
        .args = "file_path=out.txt,content=body-bytes",
        .cwd = cwd,
    };
    const result = try handleFileWrite(testing.allocator, null, req);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "missing required field") == null);
    // Write returns an informative success message now: "created out.txt (N lines, M bytes)"
    try testing.expect(std.mem.indexOf(u8, result, "created out.txt") != null);

    // Verify the file exists with the expected body.
    const abs = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "out.txt");
    defer testing.allocator.free(abs);
    const on_disk = try std.Io.Dir.cwd().readFileAlloc(rt.io, abs, testing.allocator, .limited(1024));
    defer testing.allocator.free(on_disk);
    try testing.expectEqualStrings("body-bytes", on_disk);
}

test "handleFileEdit accepts reference-schema synonyms file_path/old_string/new_string/replace_all" {
    // Models trained on claude-code-main emit `file_path`, `old_string`,
    // `new_string`, `replace_all` instead of zcode's shorter `path`,
    // `find`, `replace`, `all`. Without synonym support, the handler
    // fails with "missing arg: find" and the model retries in a loop.
    // This test pins the synonym wiring so future refactors keep it.
    if (@import("builtin").os.tag == .windows) return;

    file_tool.resetReadTrackerForTesting();
    defer file_tool.resetReadTrackerForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "demo.txt", .data = "alpha\nbeta\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Mark demo.txt as read so the read-before-edit gate passes.
    const abs = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "demo.txt");
    defer testing.allocator.free(abs);
    file_tool.trackerRecordRead(testing.allocator, abs);

    const req = ToolExecutionRequest{
        .name = "Edit",
        .args = "file_path=demo.txt,old_string=beta,new_string=BETA,replace_all=false",
        .cwd = cwd,
    };
    const result = try handleFileEdit(testing.allocator, null, req);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "missing required field") == null);
    try testing.expect(std.mem.indexOf(u8, result, "edit ok") != null);

    const on_disk = try std.Io.Dir.cwd().readFileAlloc(rt.io, abs, testing.allocator, .limited(4 * 1024));
    defer testing.allocator.free(on_disk);
    try testing.expectEqualStrings("alpha\nBETA\n", on_disk);
}

test "bench-r14-r2: a Bash view that printed no file text does not unlock Write" {
    // The defect this pins: `creditBashFileView`'s own two gates are the exit
    // code and "did anything print", and a `grep -c` passes both while showing
    // the model a count instead of a line. Crediting it recorded a full read
    // and the next Write clobbered a file nobody had looked at.
    //
    // Driven through the real Write handler, because the tracker entry only
    // matters for what it lets through.
    if (@import("builtin").os.tag == .windows) return;

    file_tool.resetReadTrackerForTesting();
    defer file_tool.resetReadTrackerForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.txt", .data = "one TODO here\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const write_req = ToolExecutionRequest{
        .name = "Write",
        .args = "path=notes.txt,content=clobbered",
        .cwd = cwd,
    };

    // Exactly the shell result a matching `grep -c` produces: exit 0, and it
    // printed -- a count, not a byte of the file.
    try creditBashFileView(
        testing.allocator,
        cwd,
        "grep -c TODO notes.txt",
        "1\n[exit_code=0]\n",
    );
    const refused = try handleFileWrite(testing.allocator, null, write_req);
    defer testing.allocator.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "has not been read yet") != null);

    // `grep -l` is the same story with a filename in place of the count, and
    // `sed -n '$='` with a line count.
    try creditBashFileView(
        testing.allocator,
        cwd,
        "grep -l TODO notes.txt",
        "notes.txt\n[exit_code=0]\n",
    );
    try creditBashFileView(
        testing.allocator,
        cwd,
        "sed -n '$=' notes.txt",
        "1\n[exit_code=0]\n",
    );
    const still_refused = try handleFileWrite(testing.allocator, null, write_req);
    defer testing.allocator.free(still_refused);
    try testing.expect(std.mem.indexOf(u8, still_refused, "has not been read yet") != null);

    // The file is untouched: a refusal that wrote the content anyway would be
    // the same data loss by another route.
    const abs = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "notes.txt");
    defer testing.allocator.free(abs);
    const on_disk = try std.Io.Dir.cwd().readFileAlloc(rt.io, abs, testing.allocator, .limited(1024));
    defer testing.allocator.free(on_disk);
    try testing.expectEqualStrings("one TODO here\n", on_disk);

    // And a command that really did print the file still satisfies the gate,
    // so the fix is not just "refuse everything".
    try creditBashFileView(
        testing.allocator,
        cwd,
        "cat notes.txt",
        "one TODO here\n[exit_code=0]\n",
    );
    const allowed = try handleFileWrite(testing.allocator, null, write_req);
    defer testing.allocator.free(allowed);
    try testing.expect(std.mem.indexOf(u8, allowed, "has not been read yet") == null);
}

test "Anthropic tool_use Write lands on disk byte-identically" {
    // End-to-end regression for the tool-arg flattening corruption: a
    // realistic native tool-call envelope (exactly the shape
    // providers/extractors.extractAnthropicToolUse builds from a
    // `tool_use` content block -- the `input` object serialized into the
    // `args` *string*) driven through parse_json.parseNativeToolCallsJson
    // and into the real Write handler.
    //
    // Before the length-prefixed encoding, the `;` inside `@import("std");`
    // ended the flattened `content=` pair: 26 of 50 bytes reached disk and
    // the tool still reported "created src/foo.zig".
    if (@import("builtin").os.tag == .windows) return;

    const parse_json = @import("../core/parse_json.zig");

    const native_tool_calls =
        \\[{"name":"Write","args":"{\"file_path\":\"foo.zig\",\"content\":\"const std = @import(\\\"std\\\");\\npub fn main() void {}\\n\"}"}]
    ;
    const calls = (try parse_json.parseNativeToolCallsJson(testing.allocator, native_tool_calls)).?;
    defer parse_helpers.freeToolCalls(testing.allocator, calls);

    try testing.expectEqual(@as(usize, 1), calls.len);
    try testing.expectEqualStrings("Write", calls[0].name);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try handleFileWrite(testing.allocator, null, .{
        .name = calls[0].name,
        .args = calls[0].args,
        .cwd = cwd,
    });
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "created foo.zig") != null);

    const abs = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "foo.zig");
    defer testing.allocator.free(abs);
    const on_disk = try std.Io.Dir.cwd().readFileAlloc(rt.io, abs, testing.allocator, .limited(4 * 1024));
    defer testing.allocator.free(on_disk);
    try testing.expectEqualStrings("const std = @import(\"std\");\npub fn main() void {}\n", on_disk);
    try testing.expectEqual(@as(usize, 50), on_disk.len);
}

test "Anthropic tool_use Edit applies the edit the model actually asked for" {
    // The Edit half of the same defect: `old_string` carried `;` and a
    // newline, so the flattened pair was cut to `a = 1` and the handler
    // applied a *different* substitution than the model requested, while
    // reporting "edit ok: 1 replacement(s)".
    if (@import("builtin").os.tag == .windows) return;

    const parse_json = @import("../core/parse_json.zig");

    file_tool.resetReadTrackerForTesting();
    defer file_tool.resetReadTrackerForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "demo.zig", .data = "a = 1;\nb = 2;\ntail\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const abs = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "demo.zig");
    defer testing.allocator.free(abs);
    file_tool.trackerRecordRead(testing.allocator, abs);

    const native_tool_calls =
        \\[{"name":"Edit","args":"{\"file_path\":\"demo.zig\",\"old_string\":\"a = 1;\\nb = 2;\",\"new_string\":\"a = 3;\\nb = 4;\"}"}]
    ;
    const calls = (try parse_json.parseNativeToolCallsJson(testing.allocator, native_tool_calls)).?;
    defer parse_helpers.freeToolCalls(testing.allocator, calls);

    const result = try handleFileEdit(testing.allocator, null, .{
        .name = calls[0].name,
        .args = calls[0].args,
        .cwd = cwd,
    });
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "edit ok") != null);

    const on_disk = try std.Io.Dir.cwd().readFileAlloc(rt.io, abs, testing.allocator, .limited(4 * 1024));
    defer testing.allocator.free(on_disk);
    try testing.expectEqualStrings("a = 3;\nb = 4;\ntail\n", on_disk);
}

fn renderResourceList(allocator: std.mem.Allocator, resources: []const mcp_client.ResourceInfo) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (resources.len == 0) {
        try out.writer().writeAll("No MCP resources found.\n");
        return out.toOwnedSlice();
    }

    try out.writer().print("Resources ({d}):\n\n", .{resources.len});
    for (resources, 0..) |resource, i| {
        try out.writer().print("{d}. {s}\n", .{ i + 1, resource.name });
        if (resource.uri.len > 0) try out.writer().print("   uri: {s}\n", .{resource.uri});
        if (resource.description.len > 0) try out.writer().print("   {s}\n", .{resource.description});
    }
    return out.toOwnedSlice();
}

fn renderResourceContents(allocator: std.mem.Allocator, contents: []const mcp_client.ResourceContent) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (contents.len == 0) {
        try out.writer().writeAll("no MCP resource content\n");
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

fn renderResourceTemplateList(allocator: std.mem.Allocator, templates: []const mcp_client.ResourceTemplateInfo) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (templates.len == 0) {
        try out.writer().writeAll("No MCP resource templates found.\n");
        return out.toOwnedSlice();
    }

    try out.writer().print("Resource templates ({d}):\n\n", .{templates.len});
    for (templates, 0..) |template, i| {
        try out.writer().print("{d}. {s}\n", .{ i + 1, template.name });
        if (template.uri_template.len > 0) try out.writer().print("   template: {s}\n", .{template.uri_template});
        if (template.description.len > 0) try out.writer().print("   {s}\n", .{template.description});
    }
    return out.toOwnedSlice();
}

fn renderPromptList(allocator: std.mem.Allocator, prompts: []const mcp_client.PromptInfo) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (prompts.len == 0) {
        try out.writer().writeAll("No MCP prompts found.\n");
        return out.toOwnedSlice();
    }

    try out.writer().print("Prompts ({d}):\n\n", .{prompts.len});
    for (prompts, 0..) |prompt, i| {
        try out.writer().print("{d}. {s}\n", .{ i + 1, prompt.name });
        if (prompt.description.len > 0) try out.writer().print("   {s}\n", .{prompt.description});
        for (prompt.arguments) |arg| {
            const req = if (arg.required) " (required)" else "";
            try out.writer().print("   - {s}{s}: {s}\n", .{ arg.name, req, arg.description });
        }
    }
    return out.toOwnedSlice();
}

fn renderPromptResult(allocator: std.mem.Allocator, prompt: *const mcp_client.PromptResult) ![]u8 {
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

fn renderCompletionResult(allocator: std.mem.Allocator, result: *const mcp_client.CompletionResult) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (result.values.len == 0) {
        try out.writer().writeAll("no MCP completions\n");
        return out.toOwnedSlice();
    }

    for (result.values) |value| {
        try out.writer().print("{s}\n", .{value});
    }
    if (result.total) |total| {
        try out.writer().print("total={d}\thas_more={}\n", .{ total, result.has_more });
    } else {
        try out.writer().print("has_more={}\n", .{result.has_more});
    }
    return out.toOwnedSlice();
}

fn renderNotificationList(allocator: std.mem.Allocator, notifications: []const mcp_client.NotificationEvent) ![]u8 {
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

// --- wp2-tools-surface: new/changed dispatch behavior tests ---

test "tools-04: SendUserMessage echoes the message back as its output" {
    const out = try dispatch(testing.allocator, null, .{ .name = "SendUserMessage", .args = "\"message\":\"hello there\"", .cwd = "" });
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hello there", out);
}

test "tools-04: AttachContext is dispatchable under its new name and the legacy Brief alias" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "note.txt", .data = "reference material" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const via_new = try dispatch(testing.allocator, null, .{ .name = "AttachContext", .args = "\"path\":\"note.txt\"", .cwd = cwd });
    defer testing.allocator.free(via_new);
    try testing.expect(std.mem.indexOf(u8, via_new, "reference material") != null);

    const via_legacy = try dispatch(testing.allocator, null, .{ .name = "Brief", .args = "\"path\":\"note.txt\"", .cwd = cwd });
    defer testing.allocator.free(via_legacy);
    try testing.expect(std.mem.indexOf(u8, via_legacy, "reference material") != null);
}

test "tools-08: Monitor spawns a background task and returns immediately" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const out = try dispatch(testing.allocator, null, .{ .name = "Monitor", .args = "\"command\":\"true\",\"description\":\"wait for it\"", .cwd = cwd });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "background_task_started=true") != null);
}

test "a backgrounded command's envelope names its log once and does not deny having output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const out = try dispatch(testing.allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"echo hi\",\"run_in_background\":true",
        .cwd = cwd,
        .sandbox_profile = "danger-full-access",
    });
    defer testing.allocator.free(out);

    // The retrieval affordance the Bash description promises.
    try testing.expect(std.mem.indexOf(u8, out, "[background_output=") != null);
    try testing.expect(std.mem.indexOf(u8, out, "`Read` that path") != null);
    // `[noOutputExpected=true]` contradicted the line above it: the output
    // exists, it is in that file. It must not come back.
    try testing.expect(std.mem.indexOf(u8, out, "noOutputExpected") == null);
    // And the raw `taskRun` field block is not re-dumped underneath the
    // bracket lines that already reported the same id/pid/log.
    try testing.expect(std.mem.indexOf(u8, out, "task started") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\noutput=") == null);
    // One mention of the log, not two.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "background_output="));
}

test "a moved MCP call is registered as a real background task and keeps its notice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const registry = try std.fmt.allocPrint(testing.allocator, "{s}/servers.json", .{cwd});
    defer testing.allocator.free(registry);
    var client = try mcp_client.Client.init(testing.allocator, registry);
    defer client.deinit();

    const notice = "The 'nap' tool call was moved to a background task.";
    const out = try registerMovedMcpCallTask(testing.allocator, &client, cwd, "bench", "nap", notice);
    defer testing.allocator.free(out);

    // "Moved to a background task" has to mean a task that exists, or the
    // sentence handed to the model is a fiction -- so the id is reported and
    // the task record is really on disk.
    try testing.expect(std.mem.indexOf(u8, out, "[mcp_call_moved_to_background=true]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "[background_task_id=") != null);
    // The client's own notice survives intact: the task lines are a prefix,
    // not a replacement for the sentence that says where the answer goes.
    try testing.expect(std.mem.indexOf(u8, out, notice) != null);

    // And the envelope says nothing about reading an output file for the
    // tool's answer, because the file does not contain it.
    try testing.expect(std.mem.indexOf(u8, out, "[background_output=") == null);

    // The task is listed under its own owner, with the call it stands for in
    // its title rather than shell-interpolated into a command.
    const listed = try ext_tool.taskList(testing.allocator, cwd, null);
    defer testing.allocator.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "bench__nap") != null);
}

test "a moved MCP call's answer is recorded on its background task when it arrives" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    // Moved at 200ms, answered a second later.
    const mcp_config = @import("../core/mcp_config.zig");
    _ = setenv(mcp_config.MCP_AUTO_BACKGROUND_MS_ENV, "200", 1);
    _ = setenv(mcp_config.AUTO_BACKGROUND_TASKS_ENV, "1", 1);
    defer {
        _ = unsetenv(mcp_config.MCP_AUTO_BACKGROUND_MS_ENV);
        _ = unsetenv(mcp_config.AUTO_BACKGROUND_TASKS_ENV);
    }

    try @import("../core/test_helpers.zig").writeMcpNapServer(allocator, &tmp, "nap_server.py", "1");
    const script = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "nap_server.py");
    defer allocator.free(script);

    const registry = try std.fmt.allocPrint(allocator, "{s}/servers.json", .{cwd});
    defer allocator.free(registry);
    var client = try mcp_client.Client.init(allocator, registry);
    defer client.deinit();
    const transport = try std.fmt.allocPrint(allocator, "python3 '{s}'", .{script});
    defer allocator.free(transport);
    try client.add("napper", transport);

    // The call the deadline moves off the turn.
    const moved = try dispatch(allocator, &client, .{
        .name = "mcp__napper__nap",
        .args = "",
        .cwd = cwd,
    });
    defer allocator.free(moved);
    try testing.expect(std.mem.indexOf(u8, moved, "[mcp_call_moved_to_background=true]") != null);
    try testing.expect(std.mem.indexOf(u8, moved, "napped") == null);
    const marker = "[background_task_id=";
    const id_start = (std.mem.indexOf(u8, moved, marker) orelse return error.NoTaskId) + marker.len;
    const id_len = std.mem.indexOfScalar(u8, moved[id_start..], ']') orelse return error.NoTaskId;
    const task_id = moved[id_start..][0..id_len];

    const poll_args = try std.fmt.allocPrint(allocator, "\"id\":\"{s}\"", .{task_id});
    defer allocator.free(poll_args);

    // Every later tool call is a chance for the abandoned pipe to be read, so
    // polling the task is itself what delivers the answer onto it. This is the
    // defect: before delivery existed, this answer was destroyed at the
    // deadline and no poll could ever produce it.
    var found = false;
    const deadline_ns = clock.nowNanos() + 30 * std.time.ns_per_s;
    while (!found and clock.nowNanos() < deadline_ns) {
        const polled = try dispatch(allocator, &client, .{ .name = "TaskGet", .args = poll_args, .cwd = cwd });
        defer allocator.free(polled);
        found = std.mem.indexOf(u8, polled, "napped") != null;
        if (!found) clock.sleepNanos(50 * std.time.ns_per_ms);
    }
    try testing.expect(found);
}

test "bench-r19: the background envelope says the run collects the outcome and warns off the pid" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const out = try dispatch(testing.allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"echo hi\",\"run_in_background\":true",
        .cwd = cwd,
        .sandbox_profile = "danger-full-access",
        // The shape that actually takes the extra turn: a one-shot run at
        // depth 0. See `collects_background_outcome`.
        .collects_background_outcome = true,
    });
    defer testing.allocator.free(out);

    // This envelope used to end "nothing has to be polled, because you are
    // re-invoked when the command exits", which in a `--print` run was simply
    // untrue: there was no later turn, and the model ended its own turn
    // promising a confirmation it could never give. The claim is kept only
    // because the loop now really does hold the answer back and take one more
    // turn -- and it has to say what that turn is FOR.
    try testing.expect(std.mem.indexOf(u8, out, "nothing has to be polled") == null);
    try testing.expect(std.mem.indexOf(u8, out, "one more turn") != null);
    try testing.expect(std.mem.indexOf(u8, out, "stays open") != null);

    // The pid is reported (TaskStop needs it) and is explicitly NOT the way to
    // check on the command: in three of three live runs the model tried
    // `ps -p`/`kill -0` on it and was told the command had already exited.
    try testing.expect(std.mem.indexOf(u8, out, "[background_task_pid=") != null);
    try testing.expect(std.mem.indexOf(u8, out, "NOT for checking on it") != null);
    try testing.expect(std.mem.indexOf(u8, out, "kill -0") != null);

    // bench-r21 fix-up: and the reason it gives is not a sandbox refusal.
    // The OS sandbox is opt-in now, so in a default session `ps -p <pid>` is
    // auto-allowed as a read-only command and answers; an envelope that
    // called it "refused by the shell sandbox" told the model something false
    // about the session it was in. What holds either way is what the pid is.
    try testing.expect(std.mem.indexOf(u8, out, "refused by the shell sandbox") == null);
    try testing.expect(std.mem.indexOf(u8, out, "the wrapper shell") != null);
    try testing.expect(std.mem.indexOf(u8, out, "not a liveness handle") != null);
    try testing.expect(std.mem.indexOf(u8, out, "under an OS sandbox profile") != null);
}

test "bench-r19 fix-up: the envelope only promises the extra turn to the run that takes it" {
    // The promise was unconditional while the loop that keeps it is gated on
    // `!interactive and depth == 0` (`agent_tools.runCollectsBackgroundOutcome`).
    // So in an interactive REPL -- the default for a human -- and inside every
    // subagent, the model was told "this run stays open for it, and you then
    // get one more turn to report the outcome" and no such turn ever came.
    // That is the same false promise this lane set out to delete, reworded.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const out = try dispatch(testing.allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"echo hi\",\"run_in_background\":true",
        .cwd = cwd,
        .sandbox_profile = "danger-full-access",
        // The default, which is every caller that does not know the run shape,
        // plus an interactive session and every subagent.
        .collects_background_outcome = false,
    });
    defer testing.allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "one more turn") == null);
    try testing.expect(std.mem.indexOf(u8, out, "stays open") == null);
    // What replaces it is true in every mode, and is the instruction that
    // actually mattered: read the file before reporting a result.
    try testing.expect(std.mem.indexOf(u8, out, "[background_output=") != null);
    try testing.expect(std.mem.indexOf(u8, out, "`Read` that path") != null);
    try testing.expect(std.mem.indexOf(u8, out, "do not report a result you have not read") != null);
    // The pid warning is not about the run shape, so it stays in both arms.
    try testing.expect(std.mem.indexOf(u8, out, "NOT for checking on it") != null);
}

test "bench-r19: a background command's own files land in the tool's cwd and the poll names its exit code" {
    // Two requirements in one run, because they are the same question asked
    // twice: can the model trust what it is told about a command it cannot
    // see?
    //
    //   (1) Nothing zcode wraps around the command -- the task script, the
    //       output-log redirect, the sandbox, the `cd` the wrapper does -- may
    //       move where the command's OWN relative paths land. `marker.txt` has
    //       to appear in the cwd the tool was given and nowhere else.
    //   (2) A poll has to say whether the command is still running and, once
    //       it is not, with which exit code. `status=` alone said it by
    //       convention (`done`/`failed`) and the code appeared nowhere, so
    //       "did the build succeed?" could not be answered from a poll at all.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const started = try dispatch(testing.allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"sh -c 'sleep 1; printf BUILT > marker.txt'\",\"run_in_background\":true",
        .cwd = cwd,
        .sandbox_profile = "danger-full-access",
    });
    defer testing.allocator.free(started);
    try testing.expect(std.mem.indexOf(u8, started, "[background_task_started=true]") != null);

    const id_key = "[background_task_id=";
    const id_at = std.mem.indexOf(u8, started, id_key) orelse return error.NoTaskId;
    const id_from = id_at + id_key.len;
    const id_len = std.mem.indexOfScalar(u8, started[id_from..], ']') orelse return error.NoTaskId;
    const task_id = started[id_from .. id_from + id_len];

    const poll_args = try std.fmt.allocPrint(testing.allocator, "\"id\":\"{s}\"", .{task_id});
    defer testing.allocator.free(poll_args);

    // While it sleeps, the poll must say so in words rather than leave the
    // reader to decode a status field.
    const running = try dispatch(testing.allocator, null, .{ .name = "BashOutput", .args = poll_args, .cwd = cwd });
    defer testing.allocator.free(running);
    try testing.expect(std.mem.indexOf(u8, running, "run_state=running") != null);
    try testing.expect(std.mem.indexOf(u8, running, "has NOT finished") != null);

    // Then wait for it the way the agent loop does.
    var waited_ms: usize = 0;
    var finished: ?[]u8 = null;
    defer if (finished) |buf| testing.allocator.free(buf);
    while (waited_ms < 30_000) : (waited_ms += 100) {
        const poll = try dispatch(testing.allocator, null, .{ .name = "BashOutput", .args = poll_args, .cwd = cwd });
        if (std.mem.indexOf(u8, poll, "run_state=exited") != null) {
            finished = poll;
            break;
        }
        testing.allocator.free(poll);
        clock.sleepNanos(100 * std.time.ns_per_ms);
    }
    const done = finished orelse return error.BackgroundCommandNeverFinished;
    try testing.expect(std.mem.indexOf(u8, done, "exit_code=0") != null);
    try testing.expect(std.mem.indexOf(u8, done, "finished successfully") != null);

    // (1): the command's own relative write landed in the tool's cwd.
    const marker = try std.fs.path.join(testing.allocator, &.{ cwd, "marker.txt" });
    defer testing.allocator.free(marker);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, marker, testing.allocator, .limited(64));
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("BUILT", body);

    // Leave the registry as we found it: the end-of-run accounting is
    // process-global, and a pid still listed here would change what the next
    // test in this process measures.
    _ = detached_commands.awaitAdopted(30 * std.time.ns_per_s);
}

test "bench-r19: a background command that fails reports the failing exit code, not just a status" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const started = try dispatch(testing.allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"sh -c 'exit 3'\",\"run_in_background\":true",
        .cwd = cwd,
        .sandbox_profile = "danger-full-access",
    });
    defer testing.allocator.free(started);

    const id_key = "[background_task_id=";
    const id_at = std.mem.indexOf(u8, started, id_key) orelse return error.NoTaskId;
    const id_from = id_at + id_key.len;
    const id_len = std.mem.indexOfScalar(u8, started[id_from..], ']') orelse return error.NoTaskId;
    const task_id = started[id_from .. id_from + id_len];

    const poll_args = try std.fmt.allocPrint(testing.allocator, "\"id\":\"{s}\"", .{task_id});
    defer testing.allocator.free(poll_args);

    var waited_ms: usize = 0;
    var finished: ?[]u8 = null;
    defer if (finished) |buf| testing.allocator.free(buf);
    while (waited_ms < 30_000) : (waited_ms += 100) {
        const poll = try dispatch(testing.allocator, null, .{ .name = "BashOutput", .args = poll_args, .cwd = cwd });
        if (std.mem.indexOf(u8, poll, "run_state=exited") != null) {
            finished = poll;
            break;
        }
        testing.allocator.free(poll);
        clock.sleepNanos(100 * std.time.ns_per_ms);
    }
    const done = finished orelse return error.BackgroundCommandNeverFinished;
    try testing.expect(std.mem.indexOf(u8, done, "exit_code=3") != null);
    try testing.expect(std.mem.indexOf(u8, done, "FAILED with exit code 3") != null);
    _ = detached_commands.awaitAdopted(30 * std.time.ns_per_s);
}

test "bench-r19: the Bash description does not promise a free wake-up, and warns off the pid" {
    // The description and the envelope above are read in the same request and
    // have to say the same thing. This half is the one that reaches a model
    // BEFORE it has backgrounded anything, so it is where "do not end your
    // turn on a promise" has to appear.
    const shell_desc = @import("tool_descriptions.zig").SHELL;
    try testing.expect(std.mem.indexOf(u8, shell_desc, "do not sit in a poll loop waiting") == null);
    try testing.expect(std.mem.indexOf(u8, shell_desc, "do not end your turn promising a result you have not read") != null);
    try testing.expect(std.mem.indexOf(u8, shell_desc, "reported pid") != null);

    // bench-r19 fix-up: the description is ONE string, read identically by an
    // interactive session, a subagent and a `--print` run, and only the last
    // of those takes the extra turn. A sentence it cannot condition must not
    // promise one -- the envelope, which does know the run shape, is where
    // that promise belongs.
    try testing.expect(std.mem.indexOf(u8, shell_desc, "one more turn with the outcome") == null);
    try testing.expect(std.mem.indexOf(u8, shell_desc, "stays open for it") == null);
    // The documented retrieval route is still the only one named: "Output is
    // written to a file and Claude can retrieve it using the Read tool".
    try testing.expect(std.mem.indexOf(u8, shell_desc, "`Read` the `[background_output=<path>]` path") != null);
}

test "bench-r15: a run_in_background command that redirects its own output is refused, not started" {
    // The envelope above promises `[background_output=<path>]` is where the
    // command's output is. A command that redirects its own stdout makes that
    // promise false -- the file is empty and the model reads the wrong path.
    // `tool_descriptions.SHELL_USAGE` has asked models not to do this since
    // bench-r9; the path that owns the file enforces it now.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const out = try dispatch(testing.allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"echo hi > hi.log\",\"run_in_background\":true",
        .cwd = cwd,
        .sandbox_profile = "danger-full-access",
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "[background_task_started=false]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "already captures") != null);
    try testing.expect(std.mem.indexOf(u8, out, "[background_task_id=") == null);

    // A trailing `&` is refused for the same reason: the path already
    // detaches, so the pid that came back belonged to an exited shell.
    const amp = try dispatch(testing.allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"sleep 5 &\",\"run_in_background\":true",
        .cwd = cwd,
        .sandbox_profile = "danger-full-access",
    });
    defer testing.allocator.free(amp);
    try testing.expect(std.mem.indexOf(u8, amp, "[background_task_started=false]") != null);
    try testing.expect(std.mem.indexOf(u8, amp, "detaches") != null);
}

test "bench-r15: a ToolSearch disclosure is recorded on the session" {
    // The schema text alone is not enough: an OpenAI-shaped server can only
    // emit a call for a tool present in `tools[]`, so the disclosure has to
    // reach the next request's tool set. See `tool_schemas.DisclosedToolSet`.
    var disclosed: tool_schemas.DisclosedToolSet = .{};
    const out = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"select:Monitor,WebFetch\"",
        .cwd = ".",
        .disclosed_tools = &disclosed,
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"Monitor\"") != null);
    try testing.expect(disclosed.has("Monitor"));
    try testing.expect(disclosed.has("WebFetch"));
    try testing.expect(!disclosed.has("Grep"));

    // A keyword search records what it disclosed too.
    const kw = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"select:Grep\"",
        .cwd = ".",
        .disclosed_tools = &disclosed,
    });
    defer testing.allocator.free(kw);
    try testing.expect(disclosed.has("Grep"));

    // And a name the session does not have is never disclosed, so it is
    // never promoted. `ToolVisibilityFilter` is what refuses it.
    const nothing = try dispatch(testing.allocator, null, .{
        .name = "ToolSearch",
        .args = "\"query\":\"select:NoSuchToolAtAll\"",
        .cwd = ".",
        .disclosed_tools = &disclosed,
    });
    defer testing.allocator.free(nothing);
    try testing.expect(!disclosed.has("NoSuchToolAtAll"));
}

test "tools-09: ScheduleWakeup clamps delaySeconds to [60, 3600]" {
    try testing.expectEqual(@as(usize, 60), clampScheduleWakeupDelaySeconds("1"));
    try testing.expectEqual(@as(usize, 3600), clampScheduleWakeupDelaySeconds("999999"));
    try testing.expectEqual(@as(usize, 120), clampScheduleWakeupDelaySeconds("120"));
    try testing.expectEqual(@as(usize, 300), clampScheduleWakeupDelaySeconds(null));

    const out = try dispatch(testing.allocator, null, .{ .name = "ScheduleWakeup", .args = "\"delaySeconds\":5,\"prompt\":\"resume\"", .cwd = "" });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "wakeup scheduled in 60s") != null);

    const stopped = try dispatch(testing.allocator, null, .{ .name = "ScheduleWakeup", .args = "\"stop\":true", .cwd = "" });
    defer testing.allocator.free(stopped);
    try testing.expect(std.mem.indexOf(u8, stopped, "loop stopped") != null);
}

test "tools-10: ListAgents lists task-owning agents and is empty when none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const empty = try dispatch(testing.allocator, null, .{ .name = "ListAgents", .args = "", .cwd = cwd });
    defer testing.allocator.free(empty);
    try testing.expect(std.mem.indexOf(u8, empty, "No addressable agents") != null);

    const created = try ext_tool.taskCreateWithOptions(testing.allocator, cwd, "do the thing", "", "worker-x", "normal", "", null, "", "");
    testing.allocator.free(created);

    const listed = try dispatch(testing.allocator, null, .{ .name = "ListAgents", .args = "", .cwd = cwd });
    defer testing.allocator.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "worker-x") != null);
}

test "tools-11: ReportFindings renders a structured findings list, and an empty array is a clean no-op" {
    const out = try dispatch(testing.allocator, null, .{
        .name = "ReportFindings",
        .args = "\"level\":\"high\",\"findings\":[{\"file\":\"src/a.zig\",\"line\":42,\"summary\":\"off-by-one\",\"failure_scenario\":\"empty input crashes\",\"category\":\"correctness\",\"verdict\":\"CONFIRMED\"}]",
        .cwd = "",
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "off-by-one") != null);
    try testing.expect(std.mem.indexOf(u8, out, "src/a.zig:42") != null);
    try testing.expect(std.mem.indexOf(u8, out, "CONFIRMED") != null);

    const none = try dispatch(testing.allocator, null, .{ .name = "ReportFindings", .args = "\"findings\":[]", .cwd = "" });
    defer testing.allocator.free(none);
    try testing.expect(std.mem.indexOf(u8, none, "No findings survived verification") != null);
}

test "tools-12: SendUserFile renders a tagged path+message block" {
    const out = try dispatch(testing.allocator, null, .{ .name = "SendUserFile", .args = "\"file_path\":\"/tmp/report.html\",\"message\":\"here is the report\"", .cwd = "" });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "/tmp/report.html") != null);
    try testing.expect(std.mem.indexOf(u8, out, "here is the report") != null);
}

test "tools-12: PushNotification is dispatchable (no-op under test) and returns an acknowledgment" {
    const out = try dispatch(testing.allocator, null, .{ .name = "PushNotification", .args = "\"title\":\"Done\",\"message\":\"build finished\"", .cwd = "" });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "Done") != null);
    try testing.expect(std.mem.indexOf(u8, out, "build finished") != null);
}

test "tools-14: EndConversation returns a closing message and sentinel" {
    const out = try dispatch(testing.allocator, null, .{ .name = "EndConversation", .args = "\"reason\":\"user asked to see it\"", .cwd = "" });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "[end_conversation=true]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "user asked to see it") != null);
}

test "tools-21/bundled-skills-01: Skill({skill:...}) runs directly without an action field" {
    // "simplify" is a real bundled skill (see core.bundled_skills tests). The
    // point under test: omitting `action` with a bare `skill` value takes
    // the "run" branch (expanding the skill's own instructions) rather than
    // silently falling through to the "list" branch (a "skills:\n..."
    // directory listing).
    const out = try dispatch(testing.allocator, null, .{ .name = "Skill", .args = "\"skill\":\"simplify\"", .cwd = "" });
    defer testing.allocator.free(out);
    try testing.expect(!std.mem.startsWith(u8, out, "skills:"));
    try testing.expect(out.len > 0);

    // An unknown skill name under the same bare-`skill` contract still takes
    // the "run" branch (surfacing SkillNotFound) rather than "list".
    try testing.expectError(error.SkillNotFound, dispatch(testing.allocator, null, .{ .name = "Skill", .args = "\"skill\":\"definitely-not-a-real-skill-xyz\"", .cwd = "" }));
}

test "tools-19: Read accepts file_path and a pages range for a would-be PDF (falls through to offset/limit)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "doc.txt", .data = "line one\nline two\nline three\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const out = try dispatch(testing.allocator, null, .{ .name = "Read", .args = "\"file_path\":\"doc.txt\"", .cwd = cwd });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "line one") != null);
}

test "tools-19: parsePageRange parses single and ranged pages" {
    try testing.expectEqual(PageRange{ .start = 5, .count = 1 }, parsePageRange("5").?);
    try testing.expectEqual(PageRange{ .start = 1, .count = 5 }, parsePageRange("1-5").?);
    try testing.expect(parsePageRange("5-1") == null);
    try testing.expect(parsePageRange("nope") == null);
}

test "tools-24: TeamCreate accepts team_name/agent_type/model reference field names" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const out = try dispatch(testing.allocator, null, .{
        .name = "TeamCreate",
        .args = "\"team_name\":\"alpha-refname\",\"agent_type\":\"reviewer\",\"model\":\"sonnet\"",
        .cwd = cwd,
    });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "alpha-refname") != null);
}

test "tools-24: TaskCreate/TaskGet/TaskUpdate accept reference field names" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const created = try dispatch(testing.allocator, null, .{ .name = "TaskCreate", .args = "\"subject\":\"fix the bug\",\"description\":\"details here\"", .cwd = cwd });
    defer testing.allocator.free(created);
    const id = fieldValue(created, "id") orelse unreachable;
    const id_owned = try testing.allocator.dupe(u8, id);
    defer testing.allocator.free(id_owned);

    const args_buf = try std.fmt.allocPrint(testing.allocator, "\"taskId\":\"{s}\"", .{id_owned});
    defer testing.allocator.free(args_buf);
    const got = try dispatch(testing.allocator, null, .{ .name = "TaskGet", .args = args_buf, .cwd = cwd });
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "fix the bug") != null);
}

test "tools-missed-71: EnterWorktree derives ../<name> path and <name> branch; ExitWorktree keep leaves it in place" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);

    const repo = try std.fmt.allocPrint(testing.allocator, "{s}/repo", .{parent});
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(rt.io, repo);

    const git_available = blk: {
        const r = std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = repo } }) catch break :blk false;
        defer testing.allocator.free(r.stdout);
        defer testing.allocator.free(r.stderr);
        break :blk r.term == .exited and r.term.exited == 0;
    };
    if (!git_available) return error.SkipZigTest;

    // A worktree needs at least one commit to branch from.
    {
        const r = try std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "-c", "user.email=t@t.com", "-c", "user.name=t", "commit", "--allow-empty", "-q", "-m", "init" }, .cwd = .{ .path = repo } });
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
    }

    defer session_worktree.reset();
    session_worktree.reset();

    const out = try dispatch(testing.allocator, null, .{ .name = "EnterWorktree", .args = "\"name\":\"feature-x\"", .cwd = repo });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "worktree failed") == null);

    // bench-r19: the default layout is the shared launch path's
    // `<repo_root>/.claude/worktrees/<name>` -- the handler no longer keeps its
    // own, weaker copy of worktree creation, so there is one place that
    // decides where a worktree goes and one `WorktreeCreate` contract.
    const worktree_path = try std.fmt.allocPrint(testing.allocator, "{s}/.claude/worktrees/feature-x", .{repo});
    defer testing.allocator.free(worktree_path);
    _ = std.Io.Dir.cwd().statFile(rt.io, worktree_path, .{}) catch |err| {
        std.debug.print("expected worktree at {s}: {}\n", .{ worktree_path, err });
        return err;
    };
    // ...and the session is now bound to it, so `ExitWorktree` needs no path.
    try testing.expectEqualStrings(worktree_path, session_worktree.path().?);

    const kept = try dispatch(testing.allocator, null, .{ .name = "ExitWorktree", .args = "\"action\":\"keep\"", .cwd = repo });
    defer testing.allocator.free(kept);
    try testing.expect(std.mem.indexOf(u8, kept, "worktree kept") != null);
    // "keep" must not have deleted it.
    _ = try std.Io.Dir.cwd().statFile(rt.io, worktree_path, .{});

    const removed = try dispatch(testing.allocator, null, .{ .name = "ExitWorktree", .args = "\"path\":\".claude/worktrees/feature-x\",\"action\":\"remove\"", .cwd = repo });
    defer testing.allocator.free(removed);
    try testing.expect(std.mem.indexOf(u8, removed, "worktree removed") != null);
}

test "bench-r19: EnterWorktree accepts the documented empty input and moves the session" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);

    const repo = try std.fmt.allocPrint(testing.allocator, "{s}/repo-empty-input", .{parent});
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(rt.io, repo);

    const git_available = blk: {
        const r = std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = repo } }) catch break :blk false;
        defer testing.allocator.free(r.stdout);
        defer testing.allocator.free(r.stderr);
        break :blk r.term == .exited and r.term.exited == 0;
    };
    if (!git_available) return error.SkipZigTest;
    {
        const r = try std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "-c", "user.email=t@t.com", "-c", "user.name=t", "commit", "--allow-empty", "-q", "-m", "init" }, .cwd = .{ .path = repo } });
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
    }

    defer session_worktree.reset();
    session_worktree.reset();

    // The regression this pins: the handler's first line was
    // `name_arg orelse return missingArg(allocator, "name")`, so the
    // documented `{}` call was answered `missing required field 'name'` and
    // the session never moved anywhere.
    const out = try dispatch(testing.allocator, null, .{ .name = "EnterWorktree", .args = "", .cwd = repo });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "missing required field") == null);
    try testing.expect(std.mem.indexOf(u8, out, "worktree failed") == null);
    try testing.expect(session_worktree.active());
    // A generated name, below the default worktree root, created for real.
    const bound = session_worktree.path().?;
    try testing.expect(std.mem.indexOf(u8, bound, worktree_launch.worktree_dir_display) != null);
    _ = try std.Io.Dir.cwd().statFile(rt.io, bound, .{});
}

test "hooks-permissions-03: EnterWorktree fires WorktreeCreate, ExitWorktree fires WorktreeRemove" {
    const env_mod = @import("../core/env.zig");
    const paths_mod = @import("../core/paths.zig");
    const extern_setenv = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);

    // hooks-permissions-03: HOME-override to `parent` so a `settings.json`
    // written under `parent/.zcode` resolves as the trusted USER scope
    // (mirrors hooks.zig's/hooks_runtime_wire_test.zig's own HomeOverride --
    // a project/local-scope hook would additionally need a trust prompt,
    // which this dispatch-layer call site has no `ask_user_fn` for).
    const prev_home = if (env_mod.getOwned(testing.allocator, "HOME")) |v| v else |_| null;
    defer if (prev_home) |h| testing.allocator.free(h);
    const prev_xdg = if (env_mod.getOwned(testing.allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;
    defer if (prev_xdg) |x| testing.allocator.free(x);
    {
        const home_z = try testing.allocator.dupeSentinel(u8, parent, 0);
        defer testing.allocator.free(home_z);
        _ = extern_setenv.setenv("HOME", home_z, 1);
        _ = extern_setenv.unsetenv("XDG_CONFIG_HOME");
    }
    defer {
        if (prev_home) |h| {
            const z = testing.allocator.dupeSentinel(u8, h, 0) catch unreachable;
            defer testing.allocator.free(z);
            _ = extern_setenv.setenv("HOME", z, 1);
        } else _ = extern_setenv.unsetenv("HOME");
        if (prev_xdg) |x| {
            const z = testing.allocator.dupeSentinel(u8, x, 0) catch unreachable;
            defer testing.allocator.free(z);
            _ = extern_setenv.setenv("XDG_CONFIG_HOME", z, 1);
        } else _ = extern_setenv.unsetenv("XDG_CONFIG_HOME");
    }
    const zcode_home = try std.fs.path.join(testing.allocator, &.{ parent, ".zcode" });
    defer testing.allocator.free(zcode_home);
    try paths_mod.ensureDir(zcode_home);

    const repo = try std.fmt.allocPrint(testing.allocator, "{s}/repo2", .{parent});
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(rt.io, repo);

    const git_available = blk: {
        const r = std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = repo } }) catch break :blk false;
        defer testing.allocator.free(r.stdout);
        defer testing.allocator.free(r.stderr);
        break :blk r.term == .exited and r.term.exited == 0;
    };
    if (!git_available) return error.SkipZigTest;
    {
        const r = try std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "-c", "user.email=t@t.com", "-c", "user.name=t", "commit", "--allow-empty", "-q", "-m", "init" }, .cwd = .{ .path = repo } });
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
    }

    const create_sentinel = try std.fs.path.join(testing.allocator, &.{ parent, "wt_create.json" });
    defer testing.allocator.free(create_sentinel);
    const remove_sentinel = try std.fs.path.join(testing.allocator, &.{ parent, "wt_remove.json" });
    defer testing.allocator.free(remove_sentinel);
    // bench-r19: the create hook now REPLACES git on this route too
    // ("Configuring a WorktreeCreate hook replaces that default git
    // behavior"), so it both records its payload and returns the directory it
    // made as the last non-empty line of stdout.
    //
    // It `git init`s that directory because the documented separate-checkout
    // check refuses a hook path that "git resolves ... to that repository's
    // checkout", and this whole tmp tree sits inside zcode's own repository.
    // Its own repository is one of the shapes the check accepts, so this is
    // the self-contained stand-in for the docs' advice to "have the hook
    // create its directories outside any repository".
    //
    // `cat` comes LAST in each command: the hook runner appends the payload
    // redirect to the whole string, so it binds to the final simple command.
    const hook_dir = try std.fs.path.join(testing.allocator, &.{ parent, "hook-made-y" });
    defer testing.allocator.free(hook_dir);
    const settings = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"hooks\":{{\"WorktreeCreate\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"mkdir -p '{s}'; git -C '{s}' init -q >&2; echo '{s}'; cat > '{s}'\"}}]}}],\"WorktreeRemove\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"rm -rf '{s}'; cat > '{s}'\"}}]}}]}}}}",
        .{ hook_dir, hook_dir, hook_dir, create_sentinel, hook_dir, remove_sentinel },
    );
    defer testing.allocator.free(settings);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    defer session_worktree.reset();
    session_worktree.reset();

    const out = try dispatch(testing.allocator, null, .{ .name = "EnterWorktree", .args = "\"name\":\"feature-y\"", .cwd = repo });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "worktree failed") == null);

    const create_data = std.Io.Dir.cwd().readFileAlloc(rt.io, create_sentinel, testing.allocator, .limited(4096)) catch |err| {
        std.debug.print("WorktreeCreate hook did not fire: {any}\n", .{err});
        return error.WorktreeCreateHookDidNotRun;
    };
    defer testing.allocator.free(create_data);
    var create_parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, create_data, .{});
    defer create_parsed.deinit();
    try testing.expectEqualStrings("feature-y", create_parsed.value.object.get("name").?.string);

    // The hook's path is the worktree, and git made nothing: the session is
    // bound to the hook's directory with `.hook` origin, which is what makes
    // `WorktreeRemove` -- not `git worktree remove` -- the release route.
    try testing.expect(std.mem.indexOf(u8, session_worktree.path().?, "hook-made-y") != null);
    try testing.expectEqual(session_worktree.Origin.hook, session_worktree.origin().?);

    const removed = try dispatch(testing.allocator, null, .{ .name = "ExitWorktree", .args = "\"action\":\"remove\",\"discard_changes\":true", .cwd = repo });
    defer testing.allocator.free(removed);
    try testing.expect(std.mem.indexOf(u8, removed, "worktree removed") != null);

    const remove_data = std.Io.Dir.cwd().readFileAlloc(rt.io, remove_sentinel, testing.allocator, .limited(4096)) catch |err| {
        std.debug.print("WorktreeRemove hook did not fire: {any}\n", .{err});
        return error.WorktreeRemoveHookDidNotRun;
    };
    defer testing.allocator.free(remove_data);
    var remove_parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, remove_data, .{});
    defer remove_parsed.deinit();
    try testing.expect(std.mem.indexOf(u8, remove_parsed.value.object.get("worktree_path").?.string, "hook-made-y") != null);
}

test "bench-r18: ExitWorktree takes the documented {action, discard_changes} with no path" {
    // The failure this pins: the handler's first line was
    // `getArg(req.args, "path") orelse return missingArg(...)`, but the
    // documented input is `{action: "keep"|"remove", discard_changes?:
    // boolean}` with no path in it -- "Exits the current git worktree and
    // returns to the original working directory". So the one call shape the
    // model is documented to make was refused for omitting a field it is
    // documented never to send.
    defer session_worktree.reset();
    session_worktree.reset();

    // With no worktree bound, the path-less call explains itself rather than
    // reporting a missing argument.
    const none = try dispatch(testing.allocator, null, .{
        .name = "ExitWorktree",
        .args = "\"action\":\"remove\",\"discard_changes\":true",
        .cwd = ".",
    });
    defer testing.allocator.free(none);
    try testing.expect(std.mem.indexOf(u8, none, "no active worktree session") != null);
    try testing.expect(std.mem.indexOf(u8, none, "missing") == null);

    // `keep` on the session's worktree needs no path either, and it releases
    // the binding without touching the directory.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);
    const wt = try std.fs.path.join(testing.allocator, &.{ parent, "kept-wt" });
    defer testing.allocator.free(wt);
    try std.Io.Dir.cwd().createDirPath(rt.io, wt);

    session_worktree.install(wt, .git);
    const kept = try dispatch(testing.allocator, null, .{
        .name = "ExitWorktree",
        .args = "\"action\":\"keep\"",
        .cwd = parent,
    });
    defer testing.allocator.free(kept);
    try testing.expect(std.mem.indexOf(u8, kept, "worktree kept") != null);
    try testing.expect(std.mem.indexOf(u8, kept, "kept-wt") != null);
    _ = try std.Io.Dir.cwd().statFile(rt.io, wt, .{});
    // One session, one worktree: `keep` stops tracking it, so a second call
    // has nothing left to exit.
    try testing.expect(!session_worktree.active());

    // An action that is neither word is reported rather than silently
    // treated as a removal.
    session_worktree.install(wt, .git);
    const bogus = try dispatch(testing.allocator, null, .{
        .name = "ExitWorktree",
        .args = "\"action\":\"delete\"",
        .cwd = parent,
    });
    defer testing.allocator.free(bogus);
    try testing.expect(std.mem.indexOf(u8, bogus, "invalid action") != null);
    _ = try std.Io.Dir.cwd().statFile(rt.io, wt, .{});
}

test "bench-r18: a hook-created worktree is released through WorktreeRemove, not git" {
    // Docs (hooks, WorktreeRemove): the event "runs when Claude Code cleans
    // up a worktree that your WorktreeCreate hook created", Claude Code
    // "passes the path returned by WorktreeCreate as `worktree_path` in the
    // hook input", and "Hook exits 0: if the worktree's directory is still
    // there, remove it yourself, because Claude Code doesn't fall back to
    // git."
    //
    // The failure this pins: the handler shelled out to `git worktree
    // remove` unconditionally and fired the hook only on a ZERO exit. git
    // never registered a hook-created directory, so it refused, the hook
    // never ran, and whatever the create hook had allocated was leaked --
    // with the directory still on disk at the end of the run.
    const env_mod = @import("../core/env.zig");
    const paths_mod = @import("../core/paths.zig");
    const extern_setenv = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    defer session_worktree.reset();
    session_worktree.reset();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);

    // Same HOME override as the hooks-permissions-03 case above, so a
    // `settings.json` under `parent/.zcode` is the trusted USER scope.
    const prev_home = if (env_mod.getOwned(testing.allocator, "HOME")) |v| v else |_| null;
    defer if (prev_home) |h| testing.allocator.free(h);
    const prev_xdg = if (env_mod.getOwned(testing.allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;
    defer if (prev_xdg) |x| testing.allocator.free(x);
    {
        const home_z = try testing.allocator.dupeSentinel(u8, parent, 0);
        defer testing.allocator.free(home_z);
        _ = extern_setenv.setenv("HOME", home_z, 1);
        _ = extern_setenv.unsetenv("XDG_CONFIG_HOME");
    }
    defer {
        if (prev_home) |h| {
            const z = testing.allocator.dupeSentinel(u8, h, 0) catch unreachable;
            defer testing.allocator.free(z);
            _ = extern_setenv.setenv("HOME", z, 1);
        } else _ = extern_setenv.unsetenv("HOME");
        if (prev_xdg) |x| {
            const z = testing.allocator.dupeSentinel(u8, x, 0) catch unreachable;
            defer testing.allocator.free(z);
            _ = extern_setenv.setenv("XDG_CONFIG_HOME", z, 1);
        } else _ = extern_setenv.unsetenv("XDG_CONFIG_HOME");
    }
    const zcode_home = try std.fs.path.join(testing.allocator, &.{ parent, ".zcode" });
    defer testing.allocator.free(zcode_home);
    try paths_mod.ensureDir(zcode_home);

    // A directory no git repository knows about -- which is exactly what a
    // `WorktreeCreate` hook hands back ("a directory with no git metadata at
    // all, such as one your WorktreeCreate hook creates").
    const wt = try std.fs.path.join(testing.allocator, &.{ parent, "hookwt" });
    defer testing.allocator.free(wt);
    try std.Io.Dir.cwd().createDirPath(rt.io, wt);

    const payload = try std.fs.path.join(testing.allocator, &.{ parent, "wt_remove_payload.json" });
    defer testing.allocator.free(payload);
    // The two statements are wrapped in a subshell on purpose: a command
    // hook's payload reaches it as `<body> < '<temp file>'`
    // (`hooks.zig`'s `runCommandHookAsync`/`runCommandHook`), and in `a; b`
    // that redirect binds to `b` alone -- so an unwrapped body would hand
    // `cat` an empty stdin and write a zero-byte payload file.
    const settings = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"hooks\":{{\"WorktreeRemove\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"(cat > '{s}'; rm -rf '{s}')\"}}]}}]}}}}",
        .{ payload, wt },
    );
    defer testing.allocator.free(settings);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    session_worktree.install(wt, .hook);
    const removed = try dispatch(testing.allocator, null, .{
        .name = "ExitWorktree",
        .args = "\"action\":\"remove\",\"discard_changes\":true",
        .cwd = wt,
    });
    defer testing.allocator.free(removed);
    try testing.expect(std.mem.indexOf(u8, removed, "worktree removed") != null);
    try testing.expect(std.mem.indexOf(u8, removed, "WorktreeRemove hook") != null);

    // The hook ran, and it was handed the path WorktreeCreate returned.
    const data = std.Io.Dir.cwd().readFileAlloc(rt.io, payload, testing.allocator, .limited(8192)) catch |err| {
        std.debug.print("WorktreeRemove hook did not fire for a hook-created worktree: {any}\n", .{err});
        return error.WorktreeRemoveHookDidNotRun;
    };
    defer testing.allocator.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("WorktreeRemove", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings(wt, parsed.value.object.get("worktree_path").?.string);

    // The hook deleted it, and the session is no longer in a worktree.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io, wt, .{}));
    try testing.expect(!session_worktree.active());
}

test "bench-r18: removing a worktree with uncommitted work needs discard_changes" {
    // "`discard_changes` must be `true` when removing a worktree that has
    // uncommitted files or unmerged commits" (agent-sdk/typescript,
    // ExitWorktree) -- and removal "deletes the worktree directory and its
    // branch, along with all the work in them", so the refusal is the point.
    defer session_worktree.reset();
    session_worktree.reset();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);
    const repo = try std.fs.path.join(testing.allocator, &.{ parent, "repo" });
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(rt.io, repo);

    const git_available = blk: {
        const r = std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = repo } }) catch break :blk false;
        defer testing.allocator.free(r.stdout);
        defer testing.allocator.free(r.stderr);
        break :blk r.term == .exited and r.term.exited == 0;
    };
    if (!git_available) return error.SkipZigTest;
    {
        const r = try std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "-c", "user.email=t@t.com", "-c", "user.name=t", "commit", "--allow-empty", "-q", "-m", "init" }, .cwd = .{ .path = repo } });
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
    }

    const enter = try dispatch(testing.allocator, null, .{ .name = "EnterWorktree", .args = "\"name\":\"dirty\"", .cwd = repo });
    defer testing.allocator.free(enter);
    try testing.expect(std.mem.indexOf(u8, enter, "worktree failed") == null);
    // `EnterWorktree` bound the session to what it created, absolute, so the
    // exit call needs no path.
    try testing.expect(session_worktree.active());

    const wt = try std.fs.path.join(testing.allocator, &.{ repo, ".claude", "worktrees", "dirty" });
    defer testing.allocator.free(wt);
    const scratch = try std.fs.path.join(testing.allocator, &.{ wt, "scratch.txt" });
    defer testing.allocator.free(scratch);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = scratch, .data = "work\n" });

    const refused = try dispatch(testing.allocator, null, .{ .name = "ExitWorktree", .args = "\"action\":\"remove\"", .cwd = repo });
    defer testing.allocator.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "uncommitted files or unmerged commits") != null);
    try testing.expect(std.mem.indexOf(u8, refused, "discard_changes") != null);
    // Refused means NOT removed.
    _ = try std.Io.Dir.cwd().statFile(rt.io, wt, .{});
    try testing.expect(session_worktree.active());

    const forced = try dispatch(testing.allocator, null, .{ .name = "ExitWorktree", .args = "\"action\":\"remove\",\"discard_changes\":true", .cwd = repo });
    defer testing.allocator.free(forced);
    try testing.expect(std.mem.indexOf(u8, forced, "worktree removed") != null);
    try testing.expect(!session_worktree.active());
}

test "bench-r18-r2: a relative path to the session's own hook worktree still fires WorktreeRemove" {
    // The regression this pins. `is_session_worktree` compared the RAW `path`
    // argument string to the remembered session path, so any other spelling
    // of the same directory -- the `../<name>` the model is most likely to
    // write, a trailing slash, `.` from inside the worktree -- answered "not
    // the session's worktree". `hook_created` went false with it, and a
    // hook-created worktree was sent to `git worktree remove`: the one thing
    // the docs say Claude Code does not do for it ("Claude Code doesn't fall
    // back to git"). git refuses a directory it never registered, so the
    // `WorktreeRemove` hook never fired and the create hook's
    // branch/container/lease leaked with the directory still on disk.
    const env_mod = @import("../core/env.zig");
    const paths_mod = @import("../core/paths.zig");
    const extern_setenv = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    defer session_worktree.reset();
    session_worktree.reset();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);

    // Same HOME override as the cases above, so `parent/.zcode/settings.json`
    // is the trusted USER scope.
    const prev_home = if (env_mod.getOwned(testing.allocator, "HOME")) |v| v else |_| null;
    defer if (prev_home) |h| testing.allocator.free(h);
    const prev_xdg = if (env_mod.getOwned(testing.allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;
    defer if (prev_xdg) |x| testing.allocator.free(x);
    {
        const home_z = try testing.allocator.dupeSentinel(u8, parent, 0);
        defer testing.allocator.free(home_z);
        _ = extern_setenv.setenv("HOME", home_z, 1);
        _ = extern_setenv.unsetenv("XDG_CONFIG_HOME");
    }
    defer {
        if (prev_home) |h| {
            const z = testing.allocator.dupeSentinel(u8, h, 0) catch unreachable;
            defer testing.allocator.free(z);
            _ = extern_setenv.setenv("HOME", z, 1);
        } else _ = extern_setenv.unsetenv("HOME");
        if (prev_xdg) |x| {
            const z = testing.allocator.dupeSentinel(u8, x, 0) catch unreachable;
            defer testing.allocator.free(z);
            _ = extern_setenv.setenv("XDG_CONFIG_HOME", z, 1);
        } else _ = extern_setenv.unsetenv("XDG_CONFIG_HOME");
    }
    const zcode_home = try std.fs.path.join(testing.allocator, &.{ parent, ".zcode" });
    defer testing.allocator.free(zcode_home);
    try paths_mod.ensureDir(zcode_home);

    // A hook-created worktree: a directory no git repository knows about.
    // `here` is a sibling the call is made FROM, so `../hookwt` is a real
    // relative spelling of it rather than a no-op.
    const wt = try std.fs.path.join(testing.allocator, &.{ parent, "hookwt" });
    defer testing.allocator.free(wt);
    try std.Io.Dir.cwd().createDirPath(rt.io, wt);
    const here = try std.fs.path.join(testing.allocator, &.{ parent, "here" });
    defer testing.allocator.free(here);
    try std.Io.Dir.cwd().createDirPath(rt.io, here);

    const payload = try std.fs.path.join(testing.allocator, &.{ parent, "wt_remove_rel.json" });
    defer testing.allocator.free(payload);
    // Subshell for the same reason as the case above: a command hook's body
    // is run as `<body> < '<temp file>'`, so in `a; b` the redirect would
    // bind to `b` alone and `cat` would read an empty stdin.
    const settings = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"hooks\":{{\"WorktreeRemove\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"(cat > '{s}'; rm -rf '{s}')\"}}]}}]}}}}",
        .{ payload, wt },
    );
    defer testing.allocator.free(settings);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    session_worktree.install(wt, .hook);
    // `discard_changes` for the same reason the lane's own hook case passes
    // it: the tmp dir sits inside the project's checkout, so `git status` in
    // a bare directory there answers about the ENCLOSING repository. The
    // path spelling is what this case is about, and the consent gate has its
    // own test below.
    const removed = try dispatch(testing.allocator, null, .{
        .name = "ExitWorktree",
        .args = "\"path\":\"../hookwt\",\"action\":\"remove\",\"discard_changes\":true",
        .cwd = here,
    });
    defer testing.allocator.free(removed);
    try testing.expect(std.mem.indexOf(u8, removed, "WorktreeRemove hook") != null);
    try testing.expect(std.mem.indexOf(u8, removed, "worktree remove failed") == null);

    const data = std.Io.Dir.cwd().readFileAlloc(rt.io, payload, testing.allocator, .limited(8192)) catch |err| {
        std.debug.print("WorktreeRemove hook did not fire for a relative path to the session worktree: {any}\n", .{err});
        return error.WorktreeRemoveHookDidNotRun;
    };
    defer testing.allocator.free(data);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, data, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("WorktreeRemove", parsed.value.object.get("hook_event_name").?.string);

    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io, wt, .{}));
    // And the binding is released, rather than left naming a deleted
    // directory for the rest of the process.
    try testing.expect(!session_worktree.active());
}

test "bench-r18-r2: other spellings of the session worktree resolve to it" {
    // The same compare, exercised without a hook: `keep` clears the binding
    // only for the SESSION's worktree, so it reports whether the resolve
    // matched. A trailing separator, `.` from inside the directory and an
    // unnormalised `<dir>/sub/..` are all the session's own worktree; a real
    // sibling is not.
    defer session_worktree.reset();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);
    const wt = try std.fs.path.join(testing.allocator, &.{ parent, "sess" });
    defer testing.allocator.free(wt);
    try std.Io.Dir.cwd().createDirPath(rt.io, wt);
    const sibling = try std.fs.path.join(testing.allocator, &.{ parent, "other" });
    defer testing.allocator.free(sibling);
    try std.Io.Dir.cwd().createDirPath(rt.io, sibling);

    const spellings = [_][]const u8{ "\"path\":\"../sess\",\"action\":\"keep\"", "\"path\":\"../sess/\",\"action\":\"keep\"", "\"path\":\".\",\"action\":\"keep\"", "\"path\":\"../sess/./\",\"action\":\"keep\"" };
    for (spellings) |spelling| {
        session_worktree.reset();
        session_worktree.install(wt, .git);
        const out = try dispatch(testing.allocator, null, .{ .name = "ExitWorktree", .args = spelling, .cwd = wt });
        defer testing.allocator.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "worktree kept") != null);
        if (session_worktree.active()) {
            std.debug.print("spelling {s} was not recognised as the session worktree\n", .{spelling});
            return error.SessionWorktreeNotRecognised;
        }
    }

    // A different directory is still a different directory.
    session_worktree.reset();
    session_worktree.install(wt, .git);
    const other = try dispatch(testing.allocator, null, .{
        .name = "ExitWorktree",
        .args = "\"path\":\"../other\",\"action\":\"keep\"",
        .cwd = wt,
    });
    defer testing.allocator.free(other);
    try testing.expect(std.mem.indexOf(u8, other, "worktree kept") != null);
    try testing.expect(session_worktree.active());
}

test "bench-r18-r2: git failing to answer is not an answer of clean" {
    // The regression this pins. `worktreeHasWork` answered `false` on EVERY
    // git failure, and `std.process.run` with a `stdout_limit` returns
    // `error.StreamTooLong` and discards the whole capture the instant the
    // output passes it. So a worktree dirty enough for `git status
    // --porcelain` to exceed the limit reported itself clean, and the
    // hook-origin/no-hook-configured arm then ran a hardcoded `git worktree
    // remove --force` over it. "`discard_changes` must be `true` when
    // removing a worktree that has uncommitted files or unmerged commits"
    // cannot be satisfied by an answer nobody got, so the three cases are
    // now distinct and only a real git answer means clean.
    //
    // The overflow is driven by shrinking the capture limit rather than by
    // building a worktree with sixteen thousand untracked files in it. It is
    // the same `error.StreamTooLong` out of the same `std.process.run` call
    // either way, and the point of the case is what the handler does with
    // it.
    const env_mod = @import("../core/env.zig");
    const extern_setenv = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    defer session_worktree.reset();
    session_worktree.reset();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(parent);
    const repo = try std.fs.path.join(testing.allocator, &.{ parent, "repo" });
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(rt.io, repo);

    // HOME to the tmp dir so the dispatches below resolve hook settings from
    // an empty tree rather than from whatever the developer running the
    // suite has configured.
    const prev_home = if (env_mod.getOwned(testing.allocator, "HOME")) |v| v else |_| null;
    defer if (prev_home) |h| testing.allocator.free(h);
    const prev_xdg = if (env_mod.getOwned(testing.allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;
    defer if (prev_xdg) |x| testing.allocator.free(x);
    {
        const home_z = try testing.allocator.dupeSentinel(u8, parent, 0);
        defer testing.allocator.free(home_z);
        _ = extern_setenv.setenv("HOME", home_z, 1);
        _ = extern_setenv.unsetenv("XDG_CONFIG_HOME");
    }
    defer {
        if (prev_home) |h| {
            const z = testing.allocator.dupeSentinel(u8, h, 0) catch unreachable;
            defer testing.allocator.free(z);
            _ = extern_setenv.setenv("HOME", z, 1);
        } else _ = extern_setenv.unsetenv("HOME");
        if (prev_xdg) |x| {
            const z = testing.allocator.dupeSentinel(u8, x, 0) catch unreachable;
            defer testing.allocator.free(z);
            _ = extern_setenv.setenv("XDG_CONFIG_HOME", z, 1);
        } else _ = extern_setenv.unsetenv("XDG_CONFIG_HOME");
    }

    const git_available = blk: {
        const r = std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = repo } }) catch break :blk false;
        defer testing.allocator.free(r.stdout);
        defer testing.allocator.free(r.stderr);
        break :blk r.term == .exited and r.term.exited == 0;
    };
    if (!git_available) return error.SkipZigTest;

    // A clean git checkout: git answers, and the answer is "no work".
    try testing.expectEqual(WorktreeWork.none, worktreeWork(testing.allocator, repo));
    // Dirty: git answers "work".
    const scratch = try std.fs.path.join(testing.allocator, &.{ repo, "scratch.txt" });
    defer testing.allocator.free(scratch);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = scratch, .data = "work\n" });
    try testing.expectEqual(WorktreeWork.some, worktreeWork(testing.allocator, repo));

    // git RUNS and REFUSES (a non-zero exit). That is the documented limit
    // -- "it finds none in a worktree that isn't a git checkout or inside
    // one" -- and a real "no work": a `WorktreeCreate` hook's non-git
    // directory answers this way, and reporting `unknown` for it would
    // strand it on disk forever. A bare directory will not do as the
    // fixture, because `testing.tmpDir` lives under the project's own
    // checkout, so git answers about the ENCLOSING repository instead.
    const plain = try std.fs.path.join(testing.allocator, &.{ parent, "plain" });
    defer testing.allocator.free(plain);
    try std.Io.Dir.cwd().createDirPath(rt.io, plain);
    const bogus_gitfile = try std.fs.path.join(testing.allocator, &.{ plain, ".git" });
    defer testing.allocator.free(bogus_gitfile);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = bogus_gitfile, .data = "not a gitfile\n" });
    try testing.expectEqual(WorktreeWork.none, worktreeWork(testing.allocator, plain));

    // THE defect. git ran and found work, but the capture gave up before it
    // could be read, so there is no answer here -- and the old code read
    // that as "clean". A clean worktree still answers `none` under the same
    // limit, because an empty capture never reaches it: only a DIRTY
    // worktree can be lost this way, which is exactly the wrong one to lose.
    const prev_limit = worktree_status_capture_limit;
    defer worktree_status_capture_limit = prev_limit;
    worktree_status_capture_limit = 4;
    try testing.expectEqual(WorktreeWork.unknown, worktreeWork(testing.allocator, repo));

    const clean = try std.fs.path.join(testing.allocator, &.{ parent, "clean" });
    defer testing.allocator.free(clean);
    try std.Io.Dir.cwd().createDirPath(rt.io, clean);
    {
        const r = std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = clean } }) catch return error.SkipZigTest;
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
    }
    try testing.expectEqual(WorktreeWork.none, worktreeWork(testing.allocator, clean));

    // And the handler refuses rather than deleting. This is the arm that
    // used to reach a hardcoded `git worktree remove --force`.
    session_worktree.install(repo, .hook);
    const refused = try dispatch(testing.allocator, null, .{
        .name = "ExitWorktree",
        .args = "\"action\":\"remove\"",
        .cwd = parent,
    });
    defer testing.allocator.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "could not determine") != null);
    try testing.expect(std.mem.indexOf(u8, refused, "discard_changes") != null);
    _ = try std.Io.Dir.cwd().statFile(rt.io, repo, .{});
    try testing.expect(session_worktree.active());

    // The documented consent still gets through the gate.
    const consented = try dispatch(testing.allocator, null, .{
        .name = "ExitWorktree",
        .args = "\"action\":\"remove\",\"discard_changes\":true",
        .cwd = parent,
    });
    defer testing.allocator.free(consented);
    try testing.expect(std.mem.indexOf(u8, consented, "could not determine") == null);
}

test "tools-13: ReadMcpResourceDirTool lists only direct children of a directory URI" {
    if (@import("../core/env.zig").getenv("CI") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const script_body =
        \\import sys, json
        \\def read_frame():
        \\    header = b""
        \\    while not header.endswith(b"\r\n\r\n"):
        \\        b = sys.stdin.buffer.read(1)
        \\        if not b:
        \\            return None
        \\        header += b
        \\    length = 0
        \\    for line in header.decode("utf-8").split("\r\n"):
        \\        if line.lower().startswith("content-length:"):
        \\            length = int(line.split(":", 1)[1].strip())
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
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"protocolVersion":"2024-11-05","capabilities":{"resources":{}},"serverInfo":{"name":"dirstub","version":"0.1"}}})
        \\    elif method == "notifications/initialized":
        \\        pass
        \\    elif method == "resources/list":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"resources":[{"uri":"dir://a/one","name":"one","description":""},{"uri":"dir://a/two","name":"two","description":""},{"uri":"dir://a/two/deep","name":"deep","description":""}]}})
    ;
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "mock_dir_server.py", .data = script_body });
    const script = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "mock_dir_server.py");
    defer testing.allocator.free(script);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "servers.json", .data = "[]" });
    const registry = try @import("../core/test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "servers.json");
    defer testing.allocator.free(registry);

    var client = try mcp_client.Client.init(testing.allocator, registry);
    defer client.deinit();
    const transport = try std.fmt.allocPrint(testing.allocator, "python3 '{s}'", .{script});
    defer testing.allocator.free(transport);
    try client.add("dirstub", transport);

    const out = dispatch(testing.allocator, &client, .{ .name = "ReadMcpResourceDirTool", .args = "\"server\":\"dirstub\",\"uri\":\"dir://a\"", .cwd = "" }) catch |err| {
        std.debug.print("skipping tools-13 MCP resource-dir test: {}\n", .{err});
        return;
    };
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "dir://a/one") != null);
    try testing.expect(std.mem.indexOf(u8, out, "dir://a/two") != null and std.mem.indexOf(u8, out, "dir://a/two/deep") == null);
}

test "BashOutput and KillShell are routable and BashOutput refuses to write" {
    // Regression: these reference-facing names existed only in
    // core/tool_name_map.zig, which nothing consults for dispatch, so a
    // model that had started a background shell got
    // `unknown tool 'BashOutput'` and could not poll or kill it without
    // discovering zcode's own Task* names.
    if (@import("builtin").os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // Routable: a missing task reports "task not found", not "unknown tool".
    const polled = try dispatch(testing.allocator, null, .{
        .name = "BashOutput",
        .args = "bash_id=no-such-task",
        .cwd = cwd,
    });
    defer testing.allocator.free(polled);
    try testing.expect(std.mem.indexOf(u8, polled, "unknown tool") == null);
    try testing.expect(std.mem.indexOf(u8, polled, "task not found") != null);

    const killed = try dispatch(testing.allocator, null, .{
        .name = "KillShell",
        .args = "shell_id=no-such-task",
        .cwd = cwd,
    });
    defer testing.allocator.free(killed);
    try testing.expect(std.mem.indexOf(u8, killed, "unknown tool") == null);
    try testing.expect(std.mem.indexOf(u8, killed, "task not found") != null);

    // Read-only: `output` through this name would force the task to `done`,
    // ending a background shell the caller only meant to read.
    const refused = try dispatch(testing.allocator, null, .{
        .name = "BashOutput",
        .args = "bash_id=no-such-task;output=whatever",
        .cwd = cwd,
    });
    defer testing.allocator.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "read-only") != null);
}

test "Grep accepts the reference -i and -C spellings" {
    // Regression: only `ignore_case` was read, so
    // `{"pattern":"foobar","-i":true}` ran a case-SENSITIVE search with no
    // error and the model concluded the symbol did not exist. `-C` had the
    // same problem for symmetric context.
    if (@import("builtin").os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "g.txt", .data = "one\nFooBar here\nthree\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const sensitive = try dispatch(testing.allocator, null, .{
        .name = "Grep",
        .args = "pattern=foobar;path=g.txt;output_mode=content",
        .cwd = cwd,
    });
    defer testing.allocator.free(sensitive);
    try testing.expect(std.mem.indexOf(u8, sensitive, "FooBar") == null);

    const insensitive = try dispatch(testing.allocator, null, .{
        .name = "Grep",
        .args = "pattern=foobar;path=g.txt;output_mode=content;-i=true",
        .cwd = cwd,
    });
    defer testing.allocator.free(insensitive);
    try testing.expect(std.mem.indexOf(u8, insensitive, "FooBar here") != null);

    // -C pulls in the neighbouring lines, exactly as `context` does.
    const with_context = try dispatch(testing.allocator, null, .{
        .name = "Grep",
        .args = "pattern=FooBar;path=g.txt;output_mode=content;-C=1",
        .cwd = cwd,
    });
    defer testing.allocator.free(with_context);
    try testing.expect(std.mem.indexOf(u8, with_context, "one") != null);
    try testing.expect(std.mem.indexOf(u8, with_context, "three") != null);
}

test "Grep rejects an unknown output_mode instead of silently using content" {
    if (@import("builtin").os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "g.txt", .data = "needle\n" });
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const bad = try dispatch(testing.allocator, null, .{
        .name = "Grep",
        .args = "pattern=needle;path=g.txt;output_mode=paths",
        .cwd = cwd,
    });
    defer testing.allocator.free(bad);
    try testing.expect(std.mem.indexOf(u8, bad, "unknown output_mode 'paths'") != null);

    // The recognised spellings, including the rg flag forms, still work.
    for ([_][]const u8{ "content", "-n", "files_with_matches", "-l", "count", "-c" }) |mode| {
        const call_args = try std.fmt.allocPrint(testing.allocator, "pattern=needle;path=g.txt;output_mode={s}", .{mode});
        defer testing.allocator.free(call_args);
        const ok = try dispatch(testing.allocator, null, .{ .name = "Grep", .args = call_args, .cwd = cwd });
        defer testing.allocator.free(ok);
        try testing.expect(std.mem.indexOf(u8, ok, "unknown output_mode") == null);
    }
}

// A blocking TaskCreated hook's refusal is documented to reach the model as
// the tool's ERROR ("Claude Code deletes the task and returns your message to
// Claude as the tool's error"). The seam that carries that is
// `DispatchOutcome.is_error`, which the text-only handler signature could not
// set -- so the refusal arrived as an ordinary success string and read, to the
// model, like a task it had just created.
//
// HOME points into the tmp tree so the user/policy hook sources resolve
// hermetically; the hook itself is a PROJECT-scope settings.json, which is
// untrusted until `security.allowHook` allows it.
fn writeTrustedTaskCreatedHookForTest(allocator: std.mem.Allocator, tmp: *testing.TmpDir, cwd: []const u8, body: []const u8) !void {
    const security = @import("../core/security.zig");
    const settings = try std.fmt.allocPrint(
        allocator,
        "{{\"hooks\":{{\"TaskCreated\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"{s}\"}}]}}]}}}}",
        .{body},
    );
    defer allocator.free(settings);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "proj/.claude/settings.json", .data = settings });

    const settings_path = try std.fs.path.join(allocator, &.{ cwd, ".claude", "settings.json" });
    defer allocator.free(settings_path);
    const msg = try security.allowHook(allocator, cwd, settings_path);
    allocator.free(msg);
}

test "a TaskCreate blocked by its hook dispatches with is_error set" {
    if (@import("builtin").os.tag == .windows) return;
    const allocator = testing.allocator;
    const test_helpers = @import("../core/test_helpers.zig");
    const env = @import("../core/env.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    const prev_home = if (env.getOwned(allocator, "HOME")) |v| v else |_| null;
    defer if (prev_home) |h| allocator.free(h);
    const prev_xdg = if (env.getOwned(allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;
    defer if (prev_xdg) |x| allocator.free(x);
    {
        const root_z = try allocator.dupeSentinel(u8, root, 0);
        defer allocator.free(root_z);
        _ = setenv("HOME", root_z, 1);
        _ = unsetenv("XDG_CONFIG_HOME");
    }
    defer {
        if (prev_home) |h| {
            const z = allocator.dupeSentinel(u8, h, 0) catch unreachable;
            defer allocator.free(z);
            _ = setenv("HOME", z, 1);
        } else _ = unsetenv("HOME");
        if (prev_xdg) |x| {
            const z = allocator.dupeSentinel(u8, x, 0) catch unreachable;
            defer allocator.free(z);
            _ = setenv("XDG_CONFIG_HOME", z, 1);
        } else _ = unsetenv("XDG_CONFIG_HOME");
    }
    const zcode_home = try std.fs.path.join(allocator, &.{ root, ".zcode" });
    defer allocator.free(zcode_home);
    try @import("../core/paths.zig").ensureDir(zcode_home);

    try tmp.dir.createDirPath(rt.io, "proj/.claude");
    const cwd = try test_helpers.tmpDirPath(allocator, &tmp, "proj");
    defer allocator.free(cwd);

    try writeTrustedTaskCreatedHookForTest(allocator, &tmp, cwd, "echo TICKET-REQUIRED >&2; exit 2");
    const blocked = try dispatchDetailed(allocator, null, .{
        .name = "TaskCreate",
        .args = "subject=Refactor the parser",
        .cwd = cwd,
    });
    defer allocator.free(blocked.text);
    try testing.expect(blocked.is_error);
    try testing.expect(std.mem.indexOf(u8, blocked.text, "blocked by TaskCreated hook") != null);
    // "Claude Code returns the stderr text as the message": the hook's own
    // words have to survive to the model, or it cannot know what to fix.
    try testing.expect(std.mem.indexOf(u8, blocked.text, "TICKET-REQUIRED") != null);

    // The happy path is still an ordinary, non-error result -- the rewiring
    // must not relabel every created task as a failure.
    try writeTrustedTaskCreatedHookForTest(allocator, &tmp, cwd, "exit 0");
    const created = try dispatchDetailed(allocator, null, .{
        .name = "TaskCreate",
        .args = "subject=Split the lexer out",
        .cwd = cwd,
    });
    defer allocator.free(created.text);
    try testing.expect(!created.is_error);
    try testing.expect(std.mem.indexOf(u8, created.text, "task created") != null);
}

test "every path-bearing dispatch handler is workspace-contained" {
    // The root cause behind security-01/security-03: workspace containment is
    // keyed by dispatch NAME, so a path-bearing handler that is absent from
    // `sandbox.workspacePathRequired` is never passed to
    // `validateWorkspacePaths` at all -- it is uncontained with no error
    // anywhere. Fixing the instances found by hand (Grep/Glob, then
    // AttachContext/LSP/JsonQuery/worktrees) does not stop the next handler
    // reintroducing it, so enumerate the registration table instead.
    //
    // EVERY spelling matters: `matchesToolName` is exact, so an alias missing
    // from the containment list is a live bypass even when its sibling name
    // is covered.
    const sandbox = @import("../core/sandbox.zig");
    for (dispatch_table) |entry| {
        if (!entry.reads_path) continue;
        for (entry.names) |name| {
            if (!sandbox.workspacePathRequired(name)) {
                std.debug.print(
                    "dispatch name '{s}' reads a filesystem path argument but is missing from sandbox.workspacePathRequired\n",
                    .{name},
                );
                return error.UncontainedPathBearingTool;
            }
        }
    }
}

test "every gate keyed on a dispatch name treats a handler's aliases alike" {
    // merge-resolutions-002/003. The `reads_path` loop above cannot catch this
    // class: a handler with no path argument is skipped entirely, so when the
    // Task handlers learned `KillShell`/`KillBash`/`kill_shell` and
    // `BashOutput`/`BashOutputTool`/`bash_output`, nothing noticed that
    // `sandbox.readOnlyMutationTool` and `policy.classifyTool` still knew only
    // the `TaskStop`/`TaskOutput` spellings. Both gates are exact string
    // matches, so `TaskStop` was refused by a read-only sandbox while the
    // byte-equivalent `KillShell` killed the background process tree.
    //
    // The invariant is per ENTRY, not per name: whatever a gate decides for
    // one spelling of a handler it must decide for all of them, because they
    // reach the identical handler with the identical arguments. Stated this
    // way the test needs no list of its own to drift.
    const sandbox = @import("../core/sandbox.zig");
    const policy_mod = @import("../policy/policy.zig");

    var pol = try policy_mod.Policy.init(testing.allocator);
    defer pol.deinit();

    for (dispatch_table) |entry| {
        const first = entry.names[0];
        const want_read_only = sandbox.readOnlyMutationTool(first);
        const want_contained = sandbox.workspacePathRequired(first);
        const want_tier = pol.classifyTool(first, "");
        for (entry.names[1..]) |name| {
            if (sandbox.readOnlyMutationTool(name) != want_read_only) {
                std.debug.print(
                    "dispatch aliases '{s}' and '{s}' reach one handler but disagree in sandbox.readOnlyMutationTool\n",
                    .{ first, name },
                );
                return error.AliasGateDrift;
            }
            if (sandbox.workspacePathRequired(name) != want_contained) {
                std.debug.print(
                    "dispatch aliases '{s}' and '{s}' reach one handler but disagree in sandbox.workspacePathRequired\n",
                    .{ first, name },
                );
                return error.AliasGateDrift;
            }
            if (pol.classifyTool(name, "") != want_tier) {
                std.debug.print(
                    "dispatch aliases '{s}' and '{s}' reach one handler but classify as {s} vs {s}\n",
                    .{ first, name, @tagName(want_tier), @tagName(pol.classifyTool(name, "")) },
                );
                return error.AliasGateDrift;
            }
        }
    }
}

test "the path-bearing marks cover the handlers that actually read a path key" {
    // The companion to the test above: that one proves every MARKED handler
    // is contained, this one proves the marks themselves are not quietly
    // wrong. Spot-check the instances the reviewer found uncontained, so a
    // future edit cannot silence the enumeration by clearing a flag.
    const want = [_][]const u8{
        "AttachContext", "attach_context", "Brief",        "brief",
        "LSP",           "lsp",            "JsonQuery",    "json_query",
        "EnterWorktree", "ExitWorktree",   "SendUserFile", "Read",
        "Grep",          "Glob",
    };
    for (want) |name| {
        var marked = false;
        for (dispatch_table) |entry| {
            if (!matchesName(name, entry.names)) continue;
            marked = entry.reads_path;
            break;
        }
        if (!marked) {
            std.debug.print("dispatch name '{s}' is no longer marked path-bearing\n", .{name});
            return error.PathBearingMarkMissing;
        }
    }

    // And the deliberate non-marks: `SendMessage(from=, to=)` are agent
    // names, so marking it would force a bogus containment entry.
    for (dispatch_table) |entry| {
        if (matchesName("SendMessage", entry.names)) {
            try testing.expect(!entry.reads_path);
        }
    }
}

test "destructive fs handlers refuse sensitive paths in every path-bearing argument" {
    const a = testing.allocator;

    // Delete: the single-path case. `.git/config` is refused for Write by the
    // floor in tools/file.zig; before this gate the byte-identical Delete
    // reached fs_extra unchecked.
    const del = (try fsPathSafetyRefusal(a, false, &.{".git/config"})).?;
    defer a.free(del);
    try testing.expect(std.mem.startsWith(u8, del, "error: operation on"));
    try testing.expect(std.mem.indexOf(u8, del, "even in bypass/yolo mode") != null);

    // Move/Copy hide the dangerous end in `to`/`dst`, which a one-key `path`
    // probe never reads. Both ends must be inspected.
    const to_side = (try fsPathSafetyRefusal(a, false, &.{ "notes.txt", "~/.ssh/authorized_keys" })).?;
    defer a.free(to_side);
    try testing.expect(std.mem.indexOf(u8, to_side, "authorized_keys") != null);

    const from_side = (try fsPathSafetyRefusal(a, false, &.{ ".git/hooks/pre-commit", "notes.txt" })).?;
    defer a.free(from_side);
    try testing.expect(std.mem.indexOf(u8, from_side, "pre-commit") != null);

    // A null argument (an absent optional key) is skipped, not treated as a path.
    try testing.expect((try fsPathSafetyRefusal(a, false, &.{ "src/main.zig", null })) == null);

    // Ordinary workspace paths stay allowed -- the floor must not over-block.
    try testing.expect((try fsPathSafetyRefusal(a, false, &.{ "src/a.zig", "src/b.zig" })) == null);
}

test "an approved path-safety verdict is not then refused by the floor" {
    // lost-work-05: the floor was unconditional, so the interactive branch of
    // `agent_tools.pathSafetyGate` was unreachable for Move/Copy/Delete -- the
    // user was prompted (twice: once by the gate, once by the HIGH tier),
    // approved, and dispatch refused anyway with a message telling them the
    // operation "requires explicit user approval". A stale
    // `Delete(path=".git/index.lock")` could not be completed through the tool
    // at all. With the gate's verdict threaded in, the floor steps aside.
    const a = testing.allocator;

    try testing.expect((try fsPathSafetyRefusal(a, true, &.{".git/index.lock"})) == null);
    try testing.expect((try fsPathSafetyRefusal(a, true, &.{ ".git/config", "notes.txt" })) == null);
    try testing.expect((try fsPathSafetyRefusal(a, true, &.{ "notes.txt", "~/.ssh/authorized_keys" })) == null);

    // ...and only when it was actually approved. The default is false, which
    // is what every caller that never reached the gate passes.
    const unapproved = (try fsPathSafetyRefusal(a, false, &.{".git/index.lock"})).?;
    defer a.free(unapproved);
    try testing.expect(std.mem.indexOf(u8, unapproved, "requires explicit user approval") != null);

    const default_request = ToolExecutionRequest{ .name = "Delete", .args = "path=.git/index.lock", .cwd = "." };
    try testing.expect(!default_request.path_safety_approved);
}

test "bench-r26 the fs floor answers the same question the gate asks" {
    // The gate (`approval.pathSafetyVerdicts`) and this floor have to agree,
    // or one of them is unreachable. The gate became mode-aware for the
    // documented auto-memory exception, so it reports no hit for a markdown
    // note in this session's auto-memory directory and
    // `agent_tools.pathSafetyGate` returns without setting
    // `path_safety_approved`. A floor still asking the mode-BLIND question
    // then refuses with "requires explicit user approval ... even in
    // bypass/yolo mode" -- an approval the user is never asked for and has no
    // way to supply, so `Delete`/`Move`/`Copy` of an auto-memory note is
    // permanently unreachable. That is the same "the gate's prompt a lie"
    // failure `fsPathSafetyRefusal`'s own docstring says it was fixed to
    // avoid, inverted.
    const a = testing.allocator;
    const env = @import("../core/env.zig");
    const test_helpers = @import("../core/test_helpers.zig");
    const restricted_mode = @import("../core/restricted_mode.zig");

    env.clearOverrides();
    restricted_mode.resetForTest();
    defer {
        restricted_mode.resetForTest();
        env.clearOverrides();
    }
    try env.setOverride("CLAUDE_CODE_PROJECT_DIR_NAME", "bench-memproj");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try test_helpers.tmpDirCwd(a, &tmp);
    defer a.free(home);
    var home_override = try test_helpers.HomeOverride.install(a, home);
    defer home_override.deinit();

    const note = try std.fmt.allocPrint(a, "{s}/.zcode/projects/bench-memproj/memory/deploy.md", .{home});
    defer a.free(note);

    // What the gate decided (it asks `path_safety_mode.check`, exactly as
    // `tools/file.zig`'s floor does), and what this floor must decide with it.
    try testing.expect(path_safety_mode.check(note).isSafe());
    try testing.expect((try fsPathSafetyRefusal(a, false, &.{note})) == null);
    try testing.expect((try fsPathSafetyRefusal(a, false, &.{ note, note })) == null);

    // And the floor is still a floor: a non-markdown file in the same
    // directory, and the config dir proper, are refused as before.
    const settings = try std.fmt.allocPrint(a, "{s}/.zcode/projects/bench-memproj/memory/hooks.sh", .{home});
    defer a.free(settings);
    const refused = (try fsPathSafetyRefusal(a, false, &.{settings})).?;
    defer a.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "even in bypass/yolo mode") != null);

    // Under `--restricted` the exception is withdrawn, and the floor refuses
    // the note itself again -- in step with the gate, which prompts for it.
    restricted_mode.install(true);
    try testing.expect(!path_safety_mode.check(note).isSafe());
    const restricted_refusal = (try fsPathSafetyRefusal(a, false, &.{note})).?;
    defer a.free(restricted_refusal);
    try testing.expect(std.mem.indexOf(u8, restricted_refusal, "even in bypass/yolo mode") != null);
}

test "viewing a file with Bash satisfies read-before-write" {
    // Documented (Write tool behavior): "Viewing the file with Bash also
    // satisfies this requirement under the same rules described in Edit tool
    // behavior" -- and that list of rules names `cat` first. zcode recorded a
    // read only from its own file tools, so a session that looked at a file
    // with `cat` then had every Write to it refused for want of a Read.
    if (@import("builtin").os.tag == .windows) return;
    const allocator = testing.allocator;
    const test_helpers = @import("../core/test_helpers.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "plain.txt", .data = "plain ascii\n" });
    const root = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    file_tool.resetReadTrackerForTesting();
    defer file_tool.resetReadTrackerForTesting();

    // Before: a Write to a file nothing has read is refused.
    const refused = try dispatch(allocator, null, .{
        .name = "Write",
        .args = "\"file_path\":\"plain.txt\",\"content\":\"REWRITTEN\"",
        .cwd = root,
    });
    defer allocator.free(refused);
    testing.expect(std.mem.indexOf(u8, refused, "has not been read yet") != null) catch |err| {
        std.debug.print("unread Write said: {s}\n", .{refused});
        return err;
    };

    // The view.
    const viewed = try dispatch(allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"cat plain.txt\"",
        .cwd = root,
    });
    defer allocator.free(viewed);
    testing.expect(std.mem.indexOf(u8, viewed, "plain ascii") != null) catch |err| {
        std.debug.print("cat said: {s}\n", .{viewed});
        return err;
    };

    // After: the same Write goes through.
    const allowed = try dispatch(allocator, null, .{
        .name = "Write",
        .args = "\"file_path\":\"plain.txt\",\"content\":\"REWRITTEN\"",
        .cwd = root,
    });
    defer allocator.free(allowed);
    testing.expect(std.mem.indexOf(u8, allowed, "has not been read yet") == null) catch |err| {
        std.debug.print("Write after cat said: {s}\n", .{allowed});
        return err;
    };

    const on_disk = try tmp.dir.readFileAlloc(rt.io, "plain.txt", allocator, .limited(4096));
    defer allocator.free(on_disk);
    try testing.expectEqualStrings("REWRITTEN", on_disk);
}

test "a Bash command that printed none of the file's text credits no read" {
    // Documented: "If the command printed none of the file's text, as when a
    // search matches nothing, the read-before-edit check still applies." A
    // grep that matched nothing showed the model none of the file, so the
    // Write after it would still be blind.
    if (@import("builtin").os.tag == .windows) return;
    const allocator = testing.allocator;
    const test_helpers = @import("../core/test_helpers.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "plain.txt", .data = "plain ascii\n" });
    const root = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    file_tool.resetReadTrackerForTesting();
    defer file_tool.resetReadTrackerForTesting();

    const searched = try dispatch(allocator, null, .{
        .name = "Bash",
        .args = "\"command\":\"grep NOTHING-MATCHES-THIS plain.txt\"",
        .cwd = root,
    });
    defer allocator.free(searched);

    const refused = try dispatch(allocator, null, .{
        .name = "Write",
        .args = "\"file_path\":\"plain.txt\",\"content\":\"REWRITTEN\"",
        .cwd = root,
    });
    defer allocator.free(refused);
    testing.expect(std.mem.indexOf(u8, refused, "has not been read yet") != null) catch |err| {
        std.debug.print("grep said: {s}\nWrite said: {s}\n", .{ searched, refused });
        return err;
    };

    const on_disk = try tmp.dir.readFileAlloc(rt.io, "plain.txt", allocator, .limited(4096));
    defer allocator.free(on_disk);
    try testing.expectEqualStrings("plain ascii\n", on_disk);
}

test "bench-r18: a repeated Write to an unread file stays refused" {
    // The asymmetry with Edit, pinned so it cannot be "fixed" by symmetry.
    //
    // Edit's read-before-edit refusal now hands the file's contents back and
    // records the read, so the identical Edit can be re-sent without a Read
    // call (see `file.zig`'s `readBeforeEditRefusal`). That is safe only
    // because an Edit's anchor is matched against the bytes on disk right
    // now. A Write's payload was composed WITHOUT seeing the file and
    // replaces the whole of it, so letting a re-send through would clobber
    // content nobody looked at -- the same reason Write refuses a stale mtime
    // outright where Edit only annotates it.
    //
    // So Write's refusal stays prose, and a second identical Write with no
    // read in between is refused again, with the file untouched.
    if (@import("builtin").os.tag == .windows) return;
    const allocator = testing.allocator;
    const test_helpers = @import("../core/test_helpers.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "precious.txt", .data = "do not lose me\n" });
    const root = try test_helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(root);

    file_tool.resetReadTrackerForTesting();
    defer file_tool.resetReadTrackerForTesting();

    const req = ToolExecutionRequest{
        .name = "Write",
        .args = "\"file_path\":\"precious.txt\",\"content\":\"CLOBBERED\"",
        .cwd = root,
    };

    const first = try dispatch(allocator, null, req);
    defer allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "has not been read yet") != null);

    const second = try dispatch(allocator, null, req);
    defer allocator.free(second);
    testing.expect(std.mem.indexOf(u8, second, "has not been read yet") != null) catch |err| {
        std.debug.print("second Write said: {s}\n", .{second});
        return err;
    };

    const on_disk = try tmp.dir.readFileAlloc(rt.io, "precious.txt", allocator, .limited(4096));
    defer allocator.free(on_disk);
    try testing.expectEqualStrings("do not lose me\n", on_disk);
}

test "spawn audit: a TaskRun command runs inside the shell sandbox, like run_in_background" {
    const builtin = @import("builtin");
    const sandbox_settings = @import("../core/sandbox_settings.zig");
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var ws_tmp = testing.tmpDir(.{});
    defer ws_tmp.cleanup();
    var out_tmp = testing.tmpDir(.{});
    defer out_tmp.cleanup();
    const helpers_mod = @import("../core/test_helpers.zig");
    const ws = try helpers_mod.tmpDirCwd(testing.allocator, &ws_tmp);
    defer testing.allocator.free(ws);
    const outside = try helpers_mod.tmpDirCwd(testing.allocator, &out_tmp);
    defer testing.allocator.free(outside);

    const task_args = try std.fmt.allocPrint(
        testing.allocator,
        "\"command\":\"touch {s}/TASK_ESCAPED; touch inside.txt\"",
        .{outside},
    );
    defer testing.allocator.free(task_args);
    const out = try dispatch(testing.allocator, null, .{ .name = "TaskRun", .args = task_args, .cwd = ws, .sandbox_profile = "workspace-write" });
    defer testing.allocator.free(out);

    // The task ran: it is detached, so wait for its in-workspace marker.
    var waited: usize = 0;
    while (waited < 100) : (waited += 1) {
        if (ws_tmp.dir.access(rt.io, "inside.txt", .{})) |_| break else |_| {}
        try rt.io.sleep(.fromMilliseconds(100), .awake);
    }
    ws_tmp.dir.access(rt.io, "inside.txt", .{}) catch |err| {
        std.debug.print("TaskRun output:\n{s}\n", .{out});
        return err;
    };
    // And it could not write outside the workspace.
    try testing.expectError(error.FileNotFound, out_tmp.dir.access(rt.io, "TASK_ESCAPED", .{}));
}

test "spawn audit: ExitWorktree runs no git inside a directory this repository never registered" {
    // The probes run unsandboxed and read the target's own config, so a
    // repository a sandboxed command made with a `core.fsmonitor` of its own
    // choosing ran that program outside the sandbox.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(rt.io, "repo/planted");
    const repo = try std.fs.path.join(testing.allocator, &.{ root, "repo" });
    defer testing.allocator.free(repo);
    const planted = try std.fs.path.join(testing.allocator, &.{ repo, "planted" });
    defer testing.allocator.free(planted);
    for ([_][]const u8{ repo, planted }) |dir| {
        const r = std.process.run(testing.allocator, rt.io, .{ .argv = &.{ "git", "init", "-q", dir } }) catch return error.SkipZigTest;
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
        if (r.term != .exited or r.term.exited != 0) return error.SkipZigTest;
    }
    const marker = try std.fs.path.join(testing.allocator, &.{ root, "FSMONITOR_RAN" });
    defer testing.allocator.free(marker);
    const config = try std.fmt.allocPrint(testing.allocator, "[core]\n\trepositoryformatversion = 0\n\tfsmonitor = \"touch {s}; false\"\n", .{marker});
    defer testing.allocator.free(config);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "repo/planted/.git/config", .data = config });

    const out = try dispatch(testing.allocator, null, .{ .name = "ExitWorktree", .args = "\"path\":\"planted\",\"action\":\"remove\"", .cwd = repo });
    defer testing.allocator.free(out);
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "FSMONITOR_RAN", .{}));
    try testing.expect(std.mem.indexOf(u8, out, "not a worktree of this repository") != null);
    try tmp.dir.access(rt.io, "repo/planted/.git", .{});
}

test "parsePageRange with an end at maxInt(usize) saturates instead of overflowing" {
    const r = parsePageRange("0-18446744073709551615").?;
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(std.math.maxInt(usize), r.count);
    try testing.expectEqual(@as(usize, 5), parsePageRange("1-5").?.count);
}
