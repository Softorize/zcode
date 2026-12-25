const std = @import("std");
const std_io = @import("std_io.zig");
const clock = @import("clock.zig");
const types = @import("types.zig");
const config_mod = @import("config.zig");
const output_styles = @import("output_styles.zig");
const policy_mod = @import("../policy/policy.zig");
const tokenizer = @import("tokenizer.zig");
const memory = @import("memory.zig");
const memory_gate = @import("memory_gate.zig");
const memory_prompt = @import("memory_prompt.zig");
const session_date = @import("session_date.zig");
const platform = @import("platform.zig");
const system_prompt = @import("system_prompt.zig");
const tool_schemas_mod = @import("../tools/tool_schemas.zig");
const prompt_cache_env = @import("prompt_cache_env.zig");
const env_mod = @import("env.zig");
const rt = @import("zcode_runtime");

// ---------------------------------------------------------------------------
// History helpers
// ---------------------------------------------------------------------------

/// Phase 8 (compaction-16): wrap a compaction summary in a post-compact
/// continuation directive. The wrapper tells the model the session is being
/// continued from a conversation that reached the context limit, points it at the
/// transcript for exact details when one is available, and (when
/// `suppress_questions` is set) instructs it to resume the last task directly
/// without re-acknowledging the summary or asking redundant questions.
///
/// Provenance: originally ported from
/// claude-code-main/src/services/compact/prompt.ts:337-374
/// (`getCompactUserSummaryMessage`), without the reference's
/// proactive/autonomous-mode variant (zcode has no proactive mode). Replaced
/// on 2026-12-24 with original zcode text written from a functional
/// description of the passage; see PROVENANCE.md.
///
/// Caller owns the returned slice.
pub fn buildContinuationDirective(
    allocator: std.mem.Allocator,
    summary: []const u8,
    transcript_path: ?[]const u8,
    suppress_questions: bool,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().print(
        "This conversation continues an earlier session that reached the context limit. What came before is summarized below.\n\n{s}",
        .{summary},
    );

    if (transcript_path) |path| {
        try out.writer().print(
            "\n\nExact details from before the summary, such as code snippets, error messages, or text you wrote, are in the full transcript at {s}. Read it when you need them.",
            .{path},
        );
    }

    if (suppress_questions) {
        try out.writer().writeAll(
            "\nCarry on from where the conversation stopped and ask the user nothing further. " ++
                "Do not acknowledge the summary, recap it, or open with \"I'll continue\" or anything like it. " ++
                "Resume the last task as if there had been no break.",
        );
    }

    return out.toOwnedSlice();
}

/// Index of the oldest history turn that still belongs in the prompt's
/// history window.
///
/// The window used to be a flat turn count (`max_history_turns`, default
/// 24) with no relation to the context window, which made it the wrong
/// primitive twice over. Tool results are history turns, so ONE agentic
/// round of a dozen tool calls filled the window and silently dropped the
/// earlier conversation -- and below the 60%-of-input-budget compaction
/// threshold (`compaction.maybeCompact`) nothing summarised what was
/// dropped, so turns disappeared while the context window sat nearly
/// empty.
///
/// So the primary bound is `token_budget`: walk newest to oldest adding up
/// `types.estimateTokens` (the SAME estimator the compaction threshold
/// consumes, so the two agree about what "full" means) and stop before the
/// turn that would overflow it. `max_history_turns` is now an optional
/// user override on top: 0 means "token budget only", which is the default.
///
/// A `token_budget` of 0 means unbounded by tokens, so a caller that has no
/// budget to offer (tests, tooling) gets the pure turn-count behaviour.
///
/// The newest turn is always kept even when it alone overflows: a window of
/// zero turns hands the model no conversation at all, which is strictly
/// worse than one oversized turn that the provider will either accept or
/// reject with a 413 the reactive path already handles.
pub fn historyWindowStart(
    history: []const types.HistoryTurn,
    max_history_turns: usize,
    token_budget: usize,
) usize {
    if (history.len == 0) return 0;

    var start = history.len;
    var tokens: usize = 0;
    while (start > 0) {
        const idx = start - 1;
        const kept = history.len - idx;
        if (max_history_turns > 0 and kept > max_history_turns) break;
        if (token_budget > 0) {
            const cost = types.estimateTokens(history[idx].content);
            // `kept == 1` is the always-keep-the-newest floor.
            if (kept > 1 and tokens + cost > token_budget) break;
            tokens += cost;
        }
        start = idx;
    }
    // Never return an empty window for a non-empty history.
    if (start == history.len) start = history.len - 1;
    return start;
}

pub fn buildCompactedHistory(
    allocator: std.mem.Allocator,
    history: []const types.HistoryTurn,
    summary: []const u8,
    max_history_turns: usize,
    token_budget: usize,
) ![]types.HistoryTurn {
    // Phase 8 (compaction-16): the inserted summary turn now carries the full
    // continuation directive (resume-without-asking) instead of the bare
    // "compacted_summary:" prefix. `suppress_questions=true` is the
    // auto-compaction default; `transcript_path` is null here because the
    // per-turn prompt build does not thread the session transcript path through.
    const directive = try buildContinuationDirective(allocator, summary, null, true);
    errdefer allocator.free(directive);

    // sessions-memory-01: the summary turn is part of the history the window
    // is sizing, so it is charged against the SAME budget rather than added
    // on top of a full window. It is built first for exactly that reason: on
    // a small context window the directive plus a rule-based summary is a
    // meaningful share of the window, and the caller's budget is what is left
    // of `input_budget` after the non-history sections were measured -- there
    // is nothing spare to absorb it. A 0 budget still means "unbounded by
    // tokens" (tests, tooling); otherwise the tail keeps at least 1 token of
    // room so `historyWindowStart`'s always-keep floor applies to the newest
    // real turn rather than to nothing.
    const tail_budget = if (token_budget == 0)
        0
    else
        @max(1, token_budget -| types.estimateTokens(directive));
    const tail = history[historyWindowStart(history, max_history_turns, tail_budget)..];

    const out = try allocator.alloc(types.HistoryTurn, tail.len + 1);
    out[0] = .{
        .role = .system,
        .content = directive,
        .timestamp = clock.nowSeconds(),
    };

    for (tail, 0..) |turn, idx| {
        out[idx + 1] = .{
            .role = turn.role,
            .content = try allocator.dupe(u8, turn.content),
            .timestamp = turn.timestamp,
        };
    }

    return out;
}

pub fn cloneHistoryTail(
    allocator: std.mem.Allocator,
    history: []const types.HistoryTurn,
    max_history_turns: usize,
    token_budget: usize,
) ![]types.HistoryTurn {
    const tail = history[historyWindowStart(history, max_history_turns, token_budget)..];
    const out = try allocator.alloc(types.HistoryTurn, tail.len);
    for (tail, 0..) |turn, idx| {
        out[idx] = .{
            .role = turn.role,
            .content = try allocator.dupe(u8, turn.content),
            .timestamp = turn.timestamp,
        };
    }
    return out;
}

// ---------------------------------------------------------------------------
// Clone helpers
// ---------------------------------------------------------------------------

pub fn cloneToolSchemas(allocator: std.mem.Allocator, tool_schemas: []const types.ToolSchema) ![]types.ToolSchema {
    const out = try allocator.alloc(types.ToolSchema, tool_schemas.len);
    for (tool_schemas, 0..) |tool, idx| {
        out[idx] = .{
            .name = try allocator.dupe(u8, tool.name),
            .description = try allocator.dupe(u8, tool.description),
            .json_schema = try allocator.dupe(u8, tool.json_schema),
            .usage_hint = try allocator.dupe(u8, tool.usage_hint),
        };
    }
    return out;
}

pub fn cloneSnapshot(allocator: std.mem.Allocator, snapshot: *const types.SessionSnapshot) !types.SessionSnapshot {
    return .{
        .facts = try cloneStringList(allocator, snapshot.facts),
        .decisions = try cloneStringList(allocator, snapshot.decisions),
        .open_tasks = try cloneStringList(allocator, snapshot.open_tasks),
        .file_focus = try cloneStringList(allocator, snapshot.file_focus),
        .recent_tool_outcomes = try cloneStringList(allocator, snapshot.recent_tool_outcomes),
        .handoff_summary = try allocator.dupe(u8, snapshot.handoff_summary),
        .pinned_facts = try cloneStringList(allocator, snapshot.pinned_facts),
        .completed_tasks = try cloneStringList(allocator, snapshot.completed_tasks),
        .activated_conditional_skills = try cloneStringList(allocator, snapshot.activated_conditional_skills),
    };
}

pub fn cloneStringList(allocator: std.mem.Allocator, input: []const []const u8) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, input.len);
    for (input, 0..) |item, idx| {
        out[idx] = try allocator.dupe(u8, item);
    }
    return out;
}

// ---------------------------------------------------------------------------
// System policy rendering
// ---------------------------------------------------------------------------

pub fn renderSystemPolicy(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    policy: *const policy_mod.Policy,
    cwd: []const u8,
    user_turn: []const u8,
    output_style_name: []const u8,
    session_system_prompt: []const u8,
    preferred_language: []const u8,
    prompt_mode: types.PromptMode,
    /// bench-r14: the tool set this turn's request carries, read only to find
    /// out whether `Glob`/`Grep` are in it. The `# Using your tools` section
    /// told the model to prefer them in every request, including the ones
    /// that advertised neither -- so the search bullets now describe the
    /// request they are sent with. Pass `&.{}` when no tool set has been
    /// built: that is the documented default (neither tool), which is also
    /// the safe answer, since the prompt then names no tool the model cannot
    /// call.
    advertised_tool_schemas: []const types.ToolSchema,
) ![]u8 {
    _ = cfg;
    _ = policy;
    _ = user_turn;
    _ = session_system_prompt;
    _ = preferred_language;
    _ = prompt_mode;

    // styles-onboarding-01: when a custom output style is active and does NOT
    // set `keep-coding-instructions: true`, the style fully replaces
    // coding-agent behavior, so the base "Doing tasks" section is omitted from
    // the static prefix. The default style and the built-in Explanatory/
    // Learning/Investigative styles keep it (they layer on top). Resolving the
    // flag here makes the static prefix vary by style; the prompt-cache
    // fingerprint hashes these bytes (hashStablePrefix) so it varies in lockstep
    // and never serves a stale prefix across styles. A resolve failure degrades
    // to keeping the base section (the safe default that matches today).
    const keep_coding = output_styles.keepCodingInstructions(allocator, cwd, output_style_name) catch true;
    return system_prompt.renderStaticPrefixForShape(
        allocator,
        keep_coding,
        searchToolsInRequest(advertised_tool_schemas),
        askUserQuestionInRequest(advertised_tool_schemas),
        taskToolsInRequest(advertised_tool_schemas),
    );
}

/// bench-r17: does this turn's `tools` array carry ANY of the five
/// task-tracking tools?
///
/// Read from the built set for the same reason `searchToolsInRequest` and
/// `askUserQuestionInRequest` are: the checklist bullet in `# Using your
/// tools` names `TaskCreate`, and the one thing that cannot drift from the
/// request is the request. All the arms land here together -- the model gate
/// (`tool_schemas.SessionShape.task_tools`), `CLAUDE_CODE_ENABLE_TASKS`
/// swapping the four Task tools for `TodoWrite`, a `--tools` list that leaves
/// them out, an agent allowlist, a deny rule -- because every one of them has
/// already run by the time the set reaches here.
///
/// Pass `&.{}` and the answer is false, which is the safe direction: the
/// prompt then names no tool the model cannot call.
fn taskToolsInRequest(advertised: []const types.ToolSchema) bool {
    for (advertised) |schema| {
        if (tool_schemas_mod.isAnyTaskTrackingToolName(schema.name)) return true;
    }
    return false;
}

/// Does this turn's `tools` array actually carry `AskUserQuestion`?
///
/// bench-r16: read from the built set for exactly the reason
/// `searchToolsInRequest` is -- the prompt has to describe the request it
/// ships inside, and asking the request is the only way that cannot drift
/// from it. A `-p` run defers the schema
/// (`tool_schemas.canFireInSession`), and so does any run where a `--tools`
/// list, an agent allowlist or a deny rule removed it; in all of those the
/// clarification bullet would be naming a tool the same request does not
/// carry. Pass `&.{}` and the answer is false, which is the safe direction:
/// the prompt then names no tool the model cannot call.
fn askUserQuestionInRequest(advertised_tool_schemas: []const types.ToolSchema) bool {
    for (advertised_tool_schemas) |schema| {
        if (std.mem.eql(u8, schema.name, "AskUserQuestion")) return true;
    }
    return false;
}

/// bench-r14: which search tools this turn's `tools` array actually carries.
/// Read from the built set rather than re-resolved from the flags, because
/// the prompt has to describe the request it ships inside: every filter pass
/// (`--tools`, an agent allowlist, a deny rule, plan mode's read-only set)
/// has already run by the time the set reaches here, so this cannot disagree
/// with it the way a second resolve could.
fn searchToolsInRequest(advertised: []const types.ToolSchema) tool_schemas_mod.SearchToolSet {
    var out = tool_schemas_mod.SearchToolSet{ .glob = false, .grep = false };
    for (advertised) |schema| {
        if (std.mem.eql(u8, schema.name, "Glob")) out.glob = true;
        if (std.mem.eql(u8, schema.name, "Grep")) out.grep = true;
    }
    return out;
}

pub fn renderDynamicSystemPolicy(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    policy: *const policy_mod.Policy,
    cwd: []const u8,
    user_turn: []const u8,
    output_style_name: []const u8,
    session_system_prompt: []const u8,
    preferred_language: []const u8,
    prompt_mode: types.PromptMode,
    /// system-prompt-missed-74: true when this turn is running
    /// non-interactively (headless / `--print`, no user watching in real
    /// time). Mirrors Claude Code 2.1.261, which only emits its autonomy
    /// paragraph in that case (zcode's own wording now opens "This run is
    /// autonomous") -- an interactive REPL
    /// session already has a human present to ask, so injecting the
    /// autonomy paragraph there would just tell the model to stop asking a
    /// user who is, in fact, available. The "before ending your turn" and
    /// "before running a command that changes system state" paragraphs are
    /// unconditional (both interactive and headless sessions benefit).
    is_headless: bool,
    /// The tool set this turn's request carries full schemas for. Used only
    /// to keep the deferred-tool advisory below from naming a tool whose
    /// schema is already in the same request (see
    /// `tool_schemas.renderDeferredToolNamesListFor`). Pass `&.{}` when no
    /// tool set has been built.
    advertised_tool_schemas: []const types.ToolSchema,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    var resolved_style = try output_styles.resolve(allocator, cwd, output_style_name);
    defer resolved_style.deinit(allocator);

    try out.writer().writeAll(system_prompt.SYSTEM_PROMPT_DYNAMIC_BOUNDARY);

    // Deferred-tool advisory: list the names of every builtin tool
    // whose full schema is NOT in this turn's tool registry. The
    // model fetches the schema on demand via ToolSearch. Saves ~half
    // the per-turn tool-schema input tokens without losing access to
    // the long-tail tools (MCP family, Task family, etc.).
    {
        const tool_schemas = @import("../tools/tool_schemas.zig");
        // cli-flags-missed-113/117: --brief gates SendUserMessage -- hide its
        // name from the deferred-tools advisory too (not just the direct
        // schema list) unless the flag was passed, so a model cannot even
        // ToolSearch its way to a tool it was never granted.
        // bench-r11: the advisory is the discovery route for a tool this
        // session shape defers, so it is resolved with the same shape the
        // request's `tools` array was built with -- otherwise the four
        // conditionally-always-loaded builtins fall between the two surfaces
        // in a `--print` run and the model never learns they exist.
        // bench-r17: and whether the five task-tracking names are reachable
        // at all. On a model the docs exclude they are WITHDRAWN, not
        // deferred, so they belong in neither surface -- read from the
        // request's own tool set, like the static prefix's bullet
        // (`taskToolsInRequest`), so the two cannot disagree.
        const session_shape = tool_schemas.SessionShape{
            .interactive = !is_headless,
            .plan_mode = prompt_mode == .planning,
            .review_mode = prompt_mode == .review,
            .task_tools = taskToolsInRequest(advertised_tool_schemas),
        };
        const deferred_names = tool_schemas.renderDeferredToolNamesListForShape(allocator, false, !cfg.brief, advertised_tool_schemas, session_shape) catch try allocator.dupe(u8, "");
        defer allocator.free(deferred_names);
        if (deferred_names.len > 0) {
            // The worked example is the FIRST name in the list, not a
            // hardcoded one. bench-r17: it used to be `TaskCreate`, which on a
            // model with no task-tracking tools pointed the model at a name
            // `ToolSearch` has nothing to hand it -- the one steer the
            // withdrawal is meant to remove. Taking it from the list makes the
            // example a tool this very request defers, by construction.
            const example = deferred_names[0 .. std.mem.indexOfScalar(u8, deferred_names, ',') orelse deferred_names.len];
            try out.writer().print(
                "\n# Deferred tools\n" ++
                    "These tool names exist but their schemas are NOT loaded this turn. Call ToolSearch with the name (e.g. ToolSearch(query=\"select:{s}\")) to fetch the schema before invoking the tool. List: {s}\n",
                .{ example, deferred_names },
            );
        }
    }

    // commands-38: the reference's "Available commands (N in this build)"
    // system-prompt section, generated from the live built-in command
    // registry via command_list_format's exact filter/format algorithm
    // (repl_help.zig owns the registry and the collection logic; see
    // buildAvailableCommandsSection). Best-effort: a build failure must not
    // abort the whole prompt.
    //
    // bench-r10 (a): interactive sessions only, and ~3.2 KB of every request
    // when it is sent. The catalogue exists so the model can recognise a
    // slash command the USER TYPES AT THE PROMPT and route it ("When the user
    // types `/<skill-name>`, invoke it via Skill"). A `-p` run has no prompt
    // to type at: its one command line is expanded by `core/slash_expansion`
    // before the first request is built, so by the time the model sees the
    // turn the command has already become prose. Listing 53 commands nobody
    // can invoke is pure prefill.
    //
    // bench-r23: and not under a bundled-skills lockdown.
    // settings-reference, `disableBundledSkills`
    // (https://code.claude.com/docs/en/settings-reference#disablebundledskills):
    // "Claude Code removes bundled skills and workflows entirely, while
    // built-in commands such as `/init` stay typable but are hidden from the
    // model", restated under **Type** -- `true`: "Claude Code removes bundled
    // skills and workflows and hides built-in commands such as `/init` from
    // the model".
    //
    // env-vars states it again for the per-session arm, and in one sentence
    // settles how "typable" and "hidden" sit together:
    // `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS` -- "bundled skills and workflows
    // are removed entirely, while built-in commands like `/init` stay typable
    // but are hidden from the model. `/doctor` stays typable like the built-in
    // commands". So "typable like the built-in commands" is a statement about
    // DISPATCH, and the built-ins it compares against are the very things the
    // same sentence hides from the model. The two clauses are complements.
    //
    // This section is the only place zcode tells the model what the built-in
    // commands are, so it is the only place the "hidden from the model" clause
    // can be honoured. The commands stay dispatchable: `command_inventory`
    // keeps `init` in the published `slash_commands` under the same switch.
    //
    // Held by "bench-r23: disableBundledSkills hides the built-in command
    // catalogue from the model" below -- the bench scenarios for this key are
    // all `-p`, where the catalogue is already dropped above.
    if (!is_headless and !@import("skill_settings.zig").bundledSkillsDisabled(allocator, cwd)) {
        const repl_help = @import("../cli/repl_help.zig");
        const commands_section = repl_help.buildAvailableCommandsSection(allocator) catch |err| blk: {
            std.log.debug("prompt: available-commands section build failed: {s}", .{@errorName(err)});
            break :blk try allocator.dupe(u8, "");
        };
        defer allocator.free(commands_section);
        if (commands_section.len > 0) {
            try out.writer().print("\n{s}\n", .{commands_section});
        }
    }

    // `# Environment` splits in two under
    // `--exclude-dynamic-system-prompt-sections`. The date, cwd, platform,
    // os_version and shell lines are precisely the per-user / per-machine
    // bytes the flag's documented purpose names ("Improves prompt-cache reuse
    // across different users and machines running the same task"): leaving
    // them here is enough on its own to make two machines running the same
    // task send different system prefixes, so the cache can never be shared
    // no matter what else moves. `renderPerMachineEnvironment` emits them, and
    // the caller relocates them into the first user message together with the
    // auto-memory region. `model=` and the policy lines below stay: they are
    // the same for every user running the same task with the same flags.
    try out.writer().writeAll("# Environment\n");
    if (!cfg.exclude_dynamic_system_prompt_sections) {
        const per_machine = try renderPerMachineEnvironment(allocator, cwd);
        defer allocator.free(per_machine);
        try out.writer().writeAll(per_machine);
    }
    try out.writer().print("model={s}/{s}\n", .{ cfg.default_provider, cfg.default_model });

    const detected_vcs = platform.detectVcs(allocator, cwd) catch |err| blk: {
        std.log.debug("prompt: vcs detection failed: {s}", .{@errorName(err)});
        break :blk try allocator.alloc(platform.Vcs, 0);
    };
    defer allocator.free(detected_vcs);
    if (detected_vcs.len > 0) {
        try out.writer().writeAll("vcs=");
        for (detected_vcs, 0..) |vcs, idx| {
            if (idx > 0) try out.writer().writeByte(',');
            try out.writer().writeAll(vcs.toString());
        }
        try out.writer().writeByte('\n');
    }

    try out.writer().print(
        "approval_mode={s}\n" ++
            "sandbox={s}\n" ++
            "allow_network={}\n" ++
            "block_destructive_shell={}\n",
        .{
            cfg.approval_mode,
            cfg.sandbox,
            policy.allow_network,
            policy.block_destructive_shell,
        },
    );

    // bench-r22: the empty-workspace advisory used to be emitted HERE, in the
    // middle of the system prefix. It is per-round state, not a session fact:
    // its own text says "every turn until source files exist", so the first
    // Write the model does removes it -- and removing ~930 bytes from the
    // middle of the prefix invalidates the server's prefix cache for
    // everything after it. Measured on `context-pressure-recall`: the round
    // where the first file appeared re-prefilled 135 KB of otherwise
    // unchanged prompt and cost 20.4s of time-to-first-token.
    //
    // It now goes out in a volatile trailing block of its own, which the round
    // loop replaces every round and empties the round the condition goes false
    // (see `emptyWorkspaceAdvisory` and `agent_runtime`'s
    // `WIRE_EMPTY_WORKSPACE_TAG`). Same text, same rounds, no cache break --
    // and, unlike a round directive or the re-rendered packet, no copy left
    // behind to contradict the live one. bench-r22 r2 fixed that part: the
    // first home after this one was `[WORKING_CONTEXT]`, whose round-1
    // rendering is frozen into wire message 0 for the rest of the turn.
    try out.writer().print("output_style={s}\n", .{resolved_style.name});
    if (resolved_style.prompt.len > 0) {
        try out.writer().print("output_style_prompt:\n{s}\n", .{resolved_style.prompt});
    }

    try out.writer().writeAll(
        "\n# Execution continuity\n" ++
            "Every user prompt includes current working context, recent tool outcomes, and conversation history below. Use that context before asking follow-up questions.\n" ++
            "If the user approved a recommendation, said continue, or said implement, do not stop after announcing intent. Call the required Read/Edit/Write/Bash/Todo tools in the same response. Intent without a matching tool call is incomplete execution.\n" ++
            // bench-r8 (r2): "Edit/Write/MultiEdit" named MultiEdit, which
            // that round demoted to deferred -- so this always-sent line
            // steered a third of the way at a schema the turn does not carry.
            "If you need to mutate files, move from inspection to Edit/Write as soon as the target and exact change are known. Avoid repeated read-only loops unless the next read answers a specific missing fact.\n" ++
            "Important facts from tool results may be compacted or budgeted away later. Preserve decisions, blockers, file paths, and verification outcomes in your assistant message or task state.\n",
    );

    // system-prompt-missed-74: originally ported from cc_system_prompt_2.1.261.md's
    // autonomy paragraph (only when running non-interactively -- see the
    // is_headless doc comment above), plus the always-on "before ending
    // your turn" self-check and "before running a state-changing command"
    // evidence check. These are distinct from -- and layered on top of --
    // the narrower "Execution continuity" guidance above, which only
    // covers continuing after explicit user approval.
    //
    // Provenance: all three paragraphs were replaced on 2026-12-24 with
    // original zcode text written from a functional description of the
    // passage; see PROVENANCE.md.
    if (is_headless) {
        try out.writer().writeAll(
            "\nThis run is autonomous. Nobody is watching it, and nobody can answer a question before it ends, so a 'Want me to...?' or 'Shall I...?' stalls the work. Go ahead with reversible steps that follow from the request. Stop only for a destructive action or for a change of scope that is the user's to decide. Suggesting follow-ups once the task is finished is fine. Asking permission before doing it is not.\n\n" ++
                "One exception: when the user is describing a problem, asking a question, or thinking aloud instead of asking for a change, your assessment is the deliverable. Report what you found and stop. Make no fix until they ask for one.\n",
        );
    }

    try out.writer().writeAll(
        "\nBefore you end a turn, reread your final paragraph. A plan, an analysis, a question, a list of next steps, or a promise about work not yet done ('I'll...', 'let me know when...') means the work is still yours: do it now with tool calls, including retrying after an error and finding missing information yourself. A long context or a long session is no reason to stop. End the turn only when the task is done or when you need input that only the user can give.\n\n" ++
            "Before a command that changes system state, such as a restart, a delete, or a config edit, make sure the evidence supports that exact action. A symptom that looks like a familiar failure can have a different cause.\n",
    );

    if (cfg.append_system_prompt.len > 0) {
        try out.writer().print("operator_append_system_prompt:\n{s}\n", .{cfg.append_system_prompt});
    }
    if (session_system_prompt.len > 0) {
        try out.writer().print("session_append_system_prompt:\n{s}\n", .{session_system_prompt});
    }

    const effective_language: []const u8 = if (preferred_language.len > 0)
        preferred_language
    else
        cfg.preferred_language;
    // Provenance: the `# Language` text was originally ported from
    // claude-code-main/src/constants/prompts.ts getLanguageSection (see the
    // `preferred_language` field in prompt_engine.zig). Replaced on 2026-12-24
    // with original zcode text written from a functional description of the
    // passage; see PROVENANCE.md.
    if (effective_language.len > 0) {
        try out.writer().print(
            "\n# Language\nWrite your replies in {s}: explanations, code comments, and every message to the user. Keep technical terms and code identifiers in their original form.\n",
            .{effective_language},
        );
    }

    // The auto-memory region is PER-USER context: every one of its three
    // sub-blocks is keyed to the running user's own memory directory, which
    // sits under their home. `--exclude-dynamic-system-prompt-sections` moves
    // the whole region into the first user message instead (see
    // `renderRelocatedPerUserContext`), together with the per-machine
    // `# Environment` lines above, so the system prefix two different users
    // on two different machines running the same task send is byte-identical
    // and the provider's prompt cache can be shared across them. The caller
    // (`prompt_engine.build`) renders the region itself in that case.
    if (!cfg.exclude_dynamic_system_prompt_sections) {
        const per_user = try renderPerUserMemoryContext(allocator, cfg, cwd, user_turn, is_headless);
        defer allocator.free(per_user);
        try out.writer().writeAll(per_user);
    }

    if (prompt_mode == .planning) {
        try out.writer().writeAll(
            "\n# Plan mode\n" ++
                "PLAN MODE IS ACTIVE. The user has NOT authorised execution yet. You MUST NOT make any file edits, run mutating shell commands, change configs, create commits, or otherwise alter system state. This supersedes any other instruction. Use read-only tools (Read, Bash with read-only commands, and whichever search tools this request carries) to gather information, then produce a concrete plan for the user to review and approve.\n" ++
                "\n" ++
                "Your final assistant message in this turn MUST be a plan in markdown with the following sections, in this exact order:\n" ++
                "\n" ++
                "# Overview\n" ++
                "One paragraph describing what the user asked for and the approach you are proposing.\n" ++
                "\n" ++
                "# Files to touch\n" ++
                "A bulleted list of files you will create, modify, or delete, each with a one-line purpose. Use concrete paths rooted at the workspace; no globs.\n" ++
                "\n" ++
                "# Steps\n" ++
                "A numbered list of concrete execution steps. Each step names a tool (Edit, Write, Bash, RunTests, etc.) and the observable effect. Keep steps minimal -- one purpose per step.\n" ++
                "\n" ++
                "# Verification\n" ++
                "How you will prove the change works after execution: exact commands, tests to run, or diffs/results to inspect. If verification is impossible state why.\n" ++
                "\n" ++
                "# Risks\n" ++
                "Short list of things that could go wrong, plus the mitigation for each. Include irreversible steps and external effects (pushes, deploys, PR creation).\n" ++
                "\n" ++
                "Keep the plan tight -- aim for under 600 words total. Do NOT start executing; the user will review and approve separately.\n",
        );
        // bench-r16: how a plan handles a missing fact depends on whether
        // anything can supply one. A plan-mode `-p` run keeps `ExitPlanMode`
        // (`shape.plan_mode`) but not `AskUserQuestion`, so the old wording
        // pointed at a schema that request does not carry.
        if (askUserQuestionInRequest(advertised_tool_schemas)) {
            try out.writer().writeAll(
                "If you need more information before planning, ask ONE concrete question via AskUserQuestion. Do NOT re-plan or restate the plan across turns; produce it once per turn.\n",
            );
        } else {
            try out.writer().writeAll(
                "If you need more information before planning, state the assumption you are planning under in the Overview instead; nothing in this session can answer a question mid-task. Do NOT re-plan or restate the plan across turns; produce it once per turn.\n",
            );
        }
    } else if (prompt_mode == .brainstorm) {
        try out.writer().writeAll(
            "\n# Brainstorm mode\n" ++
                "BRAINSTORM MODE is active. The user wants discussion, not execution. Do not use mutating tools. Offer options, trade-offs, and questions. When the user converges on an approach, say so explicitly and zcode will promote the session to planning mode.\n",
        );
    } else if (prompt_mode == .review) {
        try out.writer().writeAll(
            "\n# Review mode\n" ++
                "REVIEW MODE IS ACTIVE. Use read-only tools only. Do NOT edit files, run mutating commands, create commits, or change repository state. Review the target like a code reviewer: prioritize correctness bugs, behavioral regressions, missing tests, security risks, and risky assumptions. Findings must come first, ordered by severity, and grounded in file:line references when available. Keep summaries secondary. If you find no issues, say that explicitly and mention residual test gaps or risk.\n",
        );
    }

    return out.toOwnedSlice();
}

/// The lines of the `# Environment` block that differ between two machines, or
/// between two users on one machine, running the same task: the session date,
/// the working directory, the OS family, the OS version and the login shell.
/// No `# Environment` header -- the caller owns it, because these lines render
/// under one in the system block and under another in the relocated per-user
/// block.
///
/// Caller owns the returned slice.
pub fn renderPerMachineEnvironment(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    var os_buf: [192]u8 = undefined;
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print(
        "Today's date is {s}.\ncwd={s}\nplatform={s}\nos_version={s}\nshell={s}\n",
        .{
            session_date.getSessionStartDate(),
            cwd,
            platform.detect().toString(),
            platform.writeOsVersion(&os_buf),
            platform.shellBasename(),
        },
    );
    return out.toOwnedSlice();
}

/// Everything `--exclude-dynamic-system-prompt-sections` moves out of the
/// system prompt and into the first user message: the per-machine
/// `# Environment` lines and the per-user auto-memory region.
///
/// The flag's documented purpose is cache reuse "across different users and
/// machines running the same task", so both halves have to move. Relocating
/// only the memory region leaves `cwd`, `platform`, `os_version`, `shell` and
/// the date in the system block, which is by itself enough to give every
/// machine a different system prefix -- the flag would then be a no-op for the
/// thing it is for.
///
/// Returns "" only when there is nothing to relocate, which cannot happen
/// while the environment lines exist; the caller treats "" as "flag absent".
///
/// Caller owns the returned slice.
pub fn renderRelocatedPerUserContext(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    cwd: []const u8,
    user_turn: []const u8,
    is_headless: bool,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    const per_machine = try renderPerMachineEnvironment(allocator, cwd);
    defer allocator.free(per_machine);
    try out.writer().print("# Environment\n{s}", .{per_machine});

    // Best-effort, exactly as in the system-block path: a memory directory
    // that cannot be resolved must not abort the prompt build, and must not
    // take the environment lines down with it.
    const memory_region = try renderPerUserMemoryContext(allocator, cfg, cwd, user_turn, is_headless);
    defer allocator.free(memory_region);
    try out.writer().writeAll(memory_region);

    return out.toOwnedSlice();
}

/// Render the per-user auto-memory region: the memory taxonomy + save
/// instructions, the always-loaded `MEMORY.md` index, and the relevance-
/// selected recalled memories.
///
/// Returns the empty string when auto-memory is off for this run (`--bare`,
/// `ZCODE_DISABLE_AUTO_MEMORY`, or an explicit `auto_memory_enabled=false`
/// setting) -- memory-10: those users do not pay the input-token cost.
///
/// This is the one region of the prompt that names a path under the running
/// user's home directory, which is why it is a function of its own rather
/// than inline in `renderDynamicSystemPolicy`: with
/// `--exclude-dynamic-system-prompt-sections` the same bytes are rendered into
/// the first user message instead of the system block. The leading newlines
/// are part of the block so either destination gets identical spacing.
///
/// Every step is best-effort: a memory directory that cannot be resolved, an
/// index that cannot be read, or a taxonomy that cannot be built must not
/// abort the prompt build.
///
/// Caller owns the returned slice.
pub fn renderPerUserMemoryContext(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    cwd: []const u8,
    user_turn: []const u8,
    is_headless: bool,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    if (!memory_gate.isAutoMemoryEnabled(cfg)) return out.toOwnedSlice();

    // memory-02: emit the four-type taxonomy + save-instruction block once
    // per turn, before the recalled-memory render. This is additive
    // educational text that teaches the model when/how to write memories;
    // the recalled-memory block below is the relevance-selected content.
    if (memory_gate.getAutoMemPath(allocator, cfg)) |auto_mem_dir| {
        defer allocator.free(auto_mem_dir);
        //
        // bench-r10 (a): a headless turn gets the COMPACT block (see
        // `memory_prompt.buildMemoryLinesCompact` for what it keeps and
        // why). The full version is ~14 KB of every request and is mostly
        // worked examples of noticing things across a conversation, which
        // a one-shot `-p` run does not have. Writing a memory still
        // works, and the always-loaded MEMORY.md index below is rendered
        // either way, so recall is untouched.
        const taxonomy_build = if (is_headless)
            memory_prompt.buildMemoryLinesCompact(allocator, auto_mem_dir)
        else
            memory_prompt.buildMemoryLines(allocator, auto_mem_dir);
        if (taxonomy_build) |taxonomy| {
            defer allocator.free(taxonomy);
            try out.writer().print("\n{s}\n", .{taxonomy});
        } else |err| {
            std.log.debug("prompt: memory taxonomy build failed: {s}", .{@errorName(err)});
        }

        // memory-04 + memory-11: always load the per-project MEMORY.md index,
        // enforcing the 200-line / 25000-byte dual cap with a named-cap
        // truncation warning. This is a distinct surface from the recalled
        // per-entry memories below: the index is the curated always-loaded
        // pointer file; the per-entry render is the relevance-selected detail.
        renderMemoryIndex(allocator, &out, auto_mem_dir) catch |err| {
            std.log.debug("prompt: MEMORY.md index render failed: {s}", .{@errorName(err)});
        };
    } else |err| {
        std.log.debug("prompt: auto-mem path resolve failed: {s}", .{@errorName(err)});
    }

    const memories = memory.loadAllWithWorkspace(allocator, cwd) catch |err| blk: {
        std.log.debug("prompt: memory load failed: {s}", .{@errorName(err)});
        break :blk try allocator.alloc(memory.MemoryEntry, 0);
    };
    defer {
        for (memories) |*e| {
            var entry = e.*;
            entry.deinit(allocator);
        }
        allocator.free(memories);
    }
    if (memories.len > 0) {
        // memory-03: the deterministic keyword scorer is the offline/no-network
        // default. The optional Sonnet relevance selector (memory_relevance.zig)
        // layers on top of this at call sites that have a provider handle and
        // network allowed; it is never the only path. Cap raised from 4 to 5 to
        // match the reference's "up to 5" selection size.
        const mem_text = memory.renderRelevantForPrompt(allocator, memories, user_turn, 5) catch "";
        defer if (mem_text.len > 0) allocator.free(mem_text);
        if (mem_text.len > 0) {
            try out.writer().print("\n{s}", .{mem_text});
        }
    }

    return out.toOwnedSlice();
}

/// Read `<auto_mem_dir>/MEMORY.md`, apply the dual line/byte cap
/// (memory_prompt.truncateEntrypoint), and emit a `## MEMORY.md` section into
/// `out`. When the file is absent or empty, emit the "has no entries yet"
/// fallback so the model knows the index exists and where new memories land.
///
/// memory-04 + memory-11. Best-effort: the caller swallows any error.
///
/// Provenance: the empty-index sentence was originally ported with the
/// memdir index loader; replaced on 2026-12-24 with original zcode text
/// written from a functional description; see PROVENANCE.md.
fn renderMemoryIndex(
    allocator: std.mem.Allocator,
    out: *std_io.StringBuilder,
    auto_mem_dir: []const u8,
) !void {
    const index_path = try std.fs.path.join(allocator, &.{ auto_mem_dir, memory_prompt.ENTRYPOINT_NAME });
    defer allocator.free(index_path);

    // Read with a generous cap (256KB > the 25KB byte ceiling, so the byte cap
    // can always fire on the read content). On StreamTooLong (file even larger)
    // re-read a bounded window so the index is still loaded-as-truncated rather
    // than dropped entirely.
    const raw: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(rt.io, index_path, allocator, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        error.StreamTooLong => blk: {
            // File exceeds 256KB; read just past the byte cap so
            // truncateEntrypoint flags it as byte-truncated.
            break :blk std.Io.Dir.cwd().readFileAlloc(rt.io, index_path, allocator, .limited(memory_prompt.MAX_ENTRYPOINT_BYTES + 1)) catch null;
        },
        else => return err,
    };
    defer if (raw) |r| allocator.free(r);

    const trimmed_len = if (raw) |r| std.mem.trim(u8, r, " \t\r\n").len else 0;
    if (raw == null or trimmed_len == 0) {
        try out.writer().print(
            "\n## {s}\n\n{s} has no entries yet. Memories you save will be listed here.\n",
            .{ memory_prompt.ENTRYPOINT_NAME, memory_prompt.ENTRYPOINT_NAME },
        );
        return;
    }

    const t = try memory_prompt.truncateEntrypoint(allocator, raw.?);
    defer allocator.free(t.content);
    try out.writer().print("\n## {s}\n\n{s}\n", .{ memory_prompt.ENTRYPOINT_NAME, t.content });
}

// ---------------------------------------------------------------------------
// Token estimation
// ---------------------------------------------------------------------------

pub fn estimateFixedPromptTokens(
    provider: []const u8,
    model: []const u8,
    system_policy: []const u8,
    user_turn: []const u8,
    instruction_stack: []const types.InstructionEntry,
    history: []const types.HistoryTurn,
    tool_schemas: []const types.ToolSchema,
) usize {
    var total = tokenizer.estimateText(provider, model, system_policy) +
        tokenizer.estimateText(provider, model, user_turn);

    for (instruction_stack) |entry| {
        total += tokenizer.estimateText(provider, model, entry.content);
    }
    for (history) |turn| {
        total += tokenizer.estimateText(provider, model, turn.content);
    }
    for (tool_schemas) |tool| {
        total += tokenizer.estimateText(provider, model, tool.name);
        total += tokenizer.estimateText(provider, model, tool.description);
        total += tokenizer.estimateText(provider, model, tool.json_schema);
    }

    return total;
}

pub fn promptMentionsAny(prompt: []const u8, cues: []const []const u8) bool {
    for (cues) |cue| {
        if (containsIgnoreCase(prompt, cue)) return true;
    }
    return false;
}

pub fn shouldEncourageTaskTracking(prompt: []const u8) bool {
    if (prompt.len > 140) return true;
    return promptMentionsAny(prompt, &.{
        "implement",
        "refactor",
        "investigate",
        "configure",
        "set up",
        "setup",
        "migrate",
        "audit",
        "end-to-end",
        "across",
        "multiple",
    });
}

pub const SubagentAssessment = struct {
    /// Matches the number of builtin specialist agents (explore, plan, verify, reviewer).
    const max_recommendations = 4;

    should_encourage: bool,
    recommended: [max_recommendations]?RecommendedAgent,

    pub const RecommendedAgent = struct {
        name: []const u8,
        rationale: []const u8,
    };
};

pub fn assessSubagentNeed(prompt: []const u8) SubagentAssessment {
    var score: u16 = 0;
    var rec_idx: usize = 0;
    var recommended: [SubagentAssessment.max_recommendations]?SubagentAssessment.RecommendedAgent = .{ null, null, null, null };

    // Signal 1: Prompt length as complexity proxy
    if (prompt.len > 400) score += 30 else if (prompt.len > 200) score += 15;

    // Signal 2: Multiple independent targets
    if (promptMentionsAny(prompt, &.{ "and also", "additionally", "separately", "as well as", "both" }))
        score += 25;

    // Signal 3: Explicit parallelism cues
    if (promptMentionsAny(prompt, &.{ "in parallel", "independent", "split up", "concurrently" }))
        score += 40;

    // Signal 4: Cross-cutting investigation
    if (promptMentionsAny(prompt, &.{ "across files", "across modules", "across directories", "multiple subsystems", "investigate deeply", "compare" })) {
        score += 30;
        if (rec_idx < SubagentAssessment.max_recommendations) {
            recommended[rec_idx] = .{ .name = "explore", .rationale = "cross-cutting investigation" };
            rec_idx += 1;
        }
    }

    // Signal 5: Review/audit cues
    if (promptMentionsAny(prompt, &.{ "review", "check for bugs", "audit", "validate" })) {
        if (rec_idx < SubagentAssessment.max_recommendations) {
            recommended[rec_idx] = .{ .name = "reviewer", .rationale = "code quality validation" };
            rec_idx += 1;
        }
    }

    // Signal 6: Planning + execution combined
    if (promptMentionsAny(prompt, &.{ "plan and implement", "design and build", "architect and code" })) {
        score += 20;
        if (rec_idx < SubagentAssessment.max_recommendations) {
            recommended[rec_idx] = .{ .name = "plan", .rationale = "pre-implementation planning" };
            rec_idx += 1;
        }
    }

    // Signal 7: Implementation + verification combined
    if (promptMentionsAny(prompt, &.{ "implement", "fix", "refactor" }) and
        promptMentionsAny(prompt, &.{ "test", "verify", "ensure", "confirm" }))
    {
        if (rec_idx < SubagentAssessment.max_recommendations) {
            recommended[rec_idx] = .{ .name = "verify", .rationale = "post-implementation validation" };
            rec_idx += 1;
        }
    }

    const threshold: u16 = 40;
    return .{
        .should_encourage = score >= threshold,
        .recommended = recommended,
    };
}

pub fn shouldEncourageSubagents(prompt: []const u8) bool {
    return assessSubagentNeed(prompt).should_encourage;
}

pub fn shouldEncourageVerification(prompt: []const u8) bool {
    return promptMentionsAny(prompt, &.{
        "fix",
        "implement",
        "update",
        "change",
        "refactor",
        "configure",
        "set up",
        "setup",
        "repair",
        "debug",
        "add",
        "remove",
    });
}

pub const containsIgnoreCase = @import("parse_helpers.zig").containsIgnoreCase;

/// True when `prompt` reads like a request to BUILD or CREATE a new
/// project from scratch. Drives the empty-workspace system reminder
/// toward path (a): start writing files immediately. Word-boundary
/// matched against a small list of verbs + nouns to avoid false
/// positives on prompts that merely mention building (e.g. "explain
/// how the build system works").
pub fn isBuildOrCreateRequest(prompt: []const u8) bool {
    const verbs = [_][]const u8{
        "create ",      "build ",        "make ",     "scaffold ",
        "bootstrap ",   "set up ",       "set-up ",   "setup ",
        "implement ",   "write ",        "generate ", "spin up ",
        "let's build ", "let's create ",
    };
    const nouns = [_][]const u8{
        " app",     " cli",     " api",     " server", " service", " tool",
        " website", " project", " library", " module", " package", " bot",
        " script",  " agent",   " daemon",  " sdk",
    };
    var has_verb = false;
    for (verbs) |v| if (containsIgnoreCase(prompt, v)) {
        has_verb = true;
        break;
    };
    if (!has_verb) return false;
    for (nouns) |n| if (containsIgnoreCase(prompt, n)) return true;
    return false;
}

/// True when `prompt` references an external API / library / service
/// by name -- a strong cue that the model should reach for WebFetch
/// before scribbling client code. Heuristic: presence of either an
/// explicit API/SDK noun or a known third-party brand. Conservative;
/// false negatives are fine since the empty-workspace block lists
/// (b) as one of three options regardless.
pub fn isResearchRequest(prompt: []const u8) bool {
    const cues = [_][]const u8{
        " api",     " sdk",       " endpoint", " docs",
        " openapi", " graphql",   " rest",
        // Common third-party services users build clients for. Not
        // exhaustive -- this list errs toward common dev requests.
            "partiful",
        "stripe",   "twilio",     "github",    "slack",
        "discord",  "notion",     "linear",    "jira",
        "asana",    "supabase",   "firebase",  "vercel",
        "netlify",  "cloudflare", "anthropic", "openai",
        "moonshot", "gemini",
    };
    for (cues) |c| if (containsIgnoreCase(prompt, c)) return true;
    return false;
}

/// True when `cwd` contains no buildable source files. Detection is
/// source-aware rather than entry-aware: a workspace counts as empty
/// even if it has scratch dirs like wiki/, notes/, docs/, .git/,
/// .zcode/, or a top-level README, because the model still needs to
/// CREATE the actual project from scratch.
///
/// A workspace is "non-empty" iff at least one top-level entry is
/// either:
///   * a known project-manifest filename (package.json, go.mod,
///     Cargo.toml, mix.exs, build.zig, pyproject.toml, ...), or
///   * a file with a recognized source-code extension (.zig, .rs,
///     .go, .py, .ts, .tsx, .js, .jsx, .ex, .exs, .swift, ...), or
///   * a directory that itself contains source files (src/, lib/,
///     app/, internal/, cmd/, pkg/, components/).
///
/// The empty-workspace advisory for ONE round, or null when the workspace has
/// source files and the protocol does not apply.
///
/// When the cwd has no source files the model is told so in imperative,
/// high-prominence language. The previous passive note ("workspace_state=empty
/// / ... do NOT run GitStatus") was ignored by kimi-k2.6 -- screenshots
/// 2026-05-16 13:53 and 2026-05-17 21:20 both show the model running ListDir /
/// GitStatus / Bash ls on an empty workspace, then returning empty content
/// when it realizes there is nothing there. A SYSTEM-REMINDER block with
/// prohibition language changes that behaviour.
///
/// PRD #533: the per-prompt "DETECTED INTENT" routing was dropped (a
/// zcode-only steering addition with no Claude Code equivalent). The
/// prohibition is kept -- it stops the model burning a turn searching a
/// workspace that has no source files.
///
/// bench-r22: this is a ROUND fact, not a session one. The condition flips the
/// moment the model writes its first file, so the text must live in the
/// volatile per-round block rather than in the system prefix, where its
/// disappearance re-prefilled every byte after it. The caller
/// (`agent_runtime`'s round loop) installs the result in its own volatile wire
/// slot, `WIRE_EMPTY_WORKSPACE_TAG`, and installs `""` there once this
/// function returns null -- neither appended to the history nor written into
/// the rendered packet, because both of those outlive the condition: a round
/// directive leaves a copy per round in `[HISTORY]`, and the packet's round-1
/// rendering becomes wire message 0 and is never rewritten.
///
/// Caller owns the returned slice.
pub fn emptyWorkspaceAdvisory(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    advertised_tool_schemas: []const types.ToolSchema,
) !?[]u8 {
    if (!workspaceIsEffectivelyEmpty(cwd)) return null;

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().writeAll(
        "<system-reminder>\n" ++
            "EMPTY-WORKSPACE PROTOCOL ACTIVE.\n" ++
            "The current working directory has no source files (only scratch dirs like wiki/, notes/, .git/, .zcode/, or a README). There is NOTHING to discover with repository-search tools.\n" ++
            "\n" ++
            "FORBIDDEN on this turn (and every turn until source files exist):\n" ++
            "  - GitStatus, GitDiff, GitLog\n" ++
            // bench-r14: this bullet used to name `Grep` and `Glob`, two tools
            // the documented default set withdraws on macOS, Linux and WSL --
            // and this reminder goes out on every turn of an empty workspace,
            // so it named a schema the request need not carry. The
            // prohibition is about the ACT of searching, which covers both the
            // tools and the shell equivalents in the bullet below, so it is
            // worded that way instead.
            "  - ListDir, Stat, Read, or any file-name or file-content search on workspace paths\n" ++
            "  - Bash commands like `ls`, `find`, `cat`, `grep`, `tree`\n" ++
            "These tools WILL return nothing on this workspace and waste tokens. Calling them is a hard failure of the protocol.\n" ++
            "\n" ++
            "REQUIRED on this turn -- pick exactly one:\n" ++
            "  (a) BUILD: call Write to create the first project file (manifest + entry point).\n" ++
            "  (b) RESEARCH: call WebFetch / WebSearch for any external API or library named in the user prompt.\n",
    );
    // bench-r16: the third arm exists only where something can answer it. This
    // reminder goes out on EVERY round of an empty workspace, and in a `-p`
    // run `AskUserQuestion`'s schema is not in the request at all
    // (`tool_schemas.canFireInSession`), so offering it as one of three
    // required choices steered the model at a tool it could not call. Asking
    // the request rather than `is_headless` also covers the runs where a
    // `--tools` list or a deny rule took it away.
    if (askUserQuestionInRequest(advertised_tool_schemas)) {
        try out.writer().writeAll(
            "  (c) CLARIFY: call AskUserQuestion ONCE with concrete options if a required design choice is genuinely missing.\n",
        );
    } else {
        try out.writer().writeAll(
            "  (c) STATE THE BLOCKER: if a required design choice is genuinely missing, say which one and stop. Nothing in this session can answer a question mid-task.\n",
        );
    }
    try out.writer().writeAll("</system-reminder>");

    return try out.toOwnedSlice();
}

/// Conservative on errors: any access failure returns `false`, so we
/// never claim "empty" when we cannot prove it.
pub fn workspaceIsEffectivelyEmpty(cwd: []const u8) bool {
    var dir = if (std.fs.path.isAbsolute(cwd))
        std.Io.Dir.openDirAbsolute(rt.io, cwd, .{ .iterate = true }) catch return false
    else
        std.Io.Dir.cwd().openDir(rt.io, cwd, .{ .iterate = true }) catch return false;
    defer dir.close(rt.io);

    // Directory names treated as "scratch": they hold notes/docs/
    // build output, never source the model can use to act. If the
    // top level is ONLY these dirs (plus dotfiles + README), the
    // workspace is empty for build-or-research purposes.
    const scratch_subdirs = [_][]const u8{
        "wiki",    "notes",  "docs", "documentation",
        "scratch", "tmp",    "temp", "build",
        "dist",    "target", "out",  "bin",
    };

    var it = dir.iterate();
    while (it.next(rt.io) catch return false) |entry| {
        // Skip hidden / dotfiles
        if (entry.name.len > 0 and entry.name[0] == '.') continue;

        if (entry.kind == .file) {
            // README is the canonical "blank slate" file -- ignore it.
            if (std.ascii.eqlIgnoreCase(entry.name, "README.md") or
                std.ascii.eqlIgnoreCase(entry.name, "README") or
                std.ascii.eqlIgnoreCase(entry.name, "LICENSE") or
                std.ascii.eqlIgnoreCase(entry.name, "LICENSE.md"))
                continue;
            // Any other file (manifest, source, even scratch .txt
            // data) is a real signal the workspace has content.
            return false;
        }

        if (entry.kind == .directory) {
            // Scratch / build-output dirs do NOT count as source.
            var is_scratch = false;
            for (scratch_subdirs) |s| {
                if (std.mem.eql(u8, entry.name, s)) {
                    is_scratch = true;
                    break;
                }
            }
            if (is_scratch) continue;
            // Any other directory (src/, lib/, the user's own
            // project subdir) is a real signal.
            return false;
        }

        // Symlinks, fifos, etc. -> ignore.
    }
    return true;
}

// ---------------------------------------------------------------------------
// Context scoring and sorting
// ---------------------------------------------------------------------------

pub const ContextSortCtx = struct {
    user_turn: []const u8,
    hints: ?*const types.PreprocessorHints = null,
};

pub fn contextCandidateLessThan(ctx: ContextSortCtx, a: types.ContextBlock, b: types.ContextBlock) bool {
    const a_score = contextScore(ctx.user_turn, a, ctx.hints);
    const b_score = contextScore(ctx.user_turn, b, ctx.hints);
    if (a_score != b_score) return a_score > b_score;
    if (a.priority != b.priority) return a.priority > b.priority;
    if (a.freshness != b.freshness) return a.freshness > b.freshness;
    if (a.token_estimate != b.token_estimate) return a.token_estimate < b.token_estimate;
    return std.mem.lessThan(u8, a.id, b.id);
}

pub fn contextScore(user_turn: []const u8, block: types.ContextBlock, hints: ?*const types.PreprocessorHints) usize {
    var score: usize = @as(usize, block.priority) * 100;
    var terms = std.mem.tokenizeAny(u8, user_turn, " \t\r\n,;:()[]{}");
    while (terms.next()) |term| {
        if (term.len < 3) continue;
        if (std.mem.indexOf(u8, block.id, term) != null or std.mem.indexOf(u8, block.content, term) != null) {
            score += 12;
        }
    }
    if (hints) |h| {
        for (h.context_scores) |cs| {
            if (std.mem.eql(u8, cs.block_id, block.id)) {
                score += @as(usize, cs.relevance) * 15;
                break;
            }
        }
    }
    return score;
}

// ---------------------------------------------------------------------------
// Hashing helpers
// ---------------------------------------------------------------------------

pub fn hashStablePrefix(
    system_policy: []const u8,
    instruction_stack: []const types.InstructionEntry,
    tool_schemas: []const types.ToolSchema,
) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(system_policy);
    hasher.update("\x1e");

    for (instruction_stack) |entry| {
        hasher.update(entry.source);
        hasher.update("\x1f");
        hasher.update(std.mem.asBytes(&entry.precedence));
        hasher.update(std.mem.asBytes(&entry.scope_distance));
        hasher.update(std.mem.asBytes(&entry.import_depth));
        hasher.update(entry.content);
        hasher.update("\x1e");
    }

    for (tool_schemas) |tool| {
        hasher.update(tool.name);
        hasher.update("\x1f");
        hasher.update(tool.description);
        hasher.update("\x1f");
        hasher.update(tool.json_schema);
        hasher.update("\x1e");
    }
    return hasher.final();
}

pub fn hashHistory(history: []const types.HistoryTurn) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (history) |turn| {
        hasher.update(std.mem.asBytes(&turn.role));
        hasher.update(turn.content);
        hasher.update(std.mem.asBytes(&turn.timestamp));
        hasher.update("\x1e");
    }
    return hasher.final();
}

pub fn hashContext(context_blocks: []const types.ContextBlock) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (context_blocks) |block| {
        hasher.update(block.id);
        hasher.update(std.mem.asBytes(&block.priority));
        hasher.update(std.mem.asBytes(&block.token_estimate));
        hasher.update(std.mem.asBytes(&block.freshness));
        hasher.update("\x1e");
    }
    return hasher.final();
}

// ---------------------------------------------------------------------------
// Cache hint building
// ---------------------------------------------------------------------------

pub fn buildCacheHints(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    /// The model id this turn's request is actually sent with -- the session's
    /// live model, not `cfg.default_model`. The per-model
    /// `DISABLE_PROMPT_CACHING_*` arms name a model, so they have to be judged
    /// against the one on the wire: `/model`, an `/agent` activation, an SDK
    /// `setActiveModel`, a skill or subagent `model:` override and a mid-turn
    /// fallback swap all move the session off the configured default without
    /// ever writing back to `cfg`. It also keys the prefix hint, so a cached
    /// prefix is never claimed across two models.
    ///
    /// Callers with no live session (a one-shot prompt dump, the benchmark)
    /// pass `cfg.default_model`, which for them IS the model the packet
    /// describes.
    wire_model: []const u8,
    system_policy: []const u8,
    instruction_stack: []const types.InstructionEntry,
    tool_schemas: []const types.ToolSchema,
    history: []const types.HistoryTurn,
    context_blocks: []const types.ContextBlock,
) ![]types.CacheHint {
    // An empty hint set is how this seam says "no cache breakpoints this
    // turn": every adapter gates its `cache_control` emission on
    // `request.cache_hints.len > 0`. `DISABLE_PROMPT_CACHING` is documented to
    // hold "for all models (takes precedence over per-model settings)", so it
    // is OR-ed in here -- the one place every provider reads -- rather than in
    // an adapter, which would leave the other providers caching. The per-model
    // arms (`DISABLE_PROMPT_CACHING_SONNET` and friends) read the same seam
    // against `wire_model` -- the id this turn goes out on, already
    // alias-resolved -- and not against `cfg.default_model`, which no
    // in-session model switch updates.
    if (!cfg.prompt_cache_hints_enabled or
        prompt_cache_env.cachingDisabledForModel(wire_model))
    {
        return allocator.alloc(types.CacheHint, 0);
    }

    const prefix_hash = hashStablePrefix(system_policy, instruction_stack, tool_schemas);
    const history_hash = hashHistory(history);
    const context_hash = hashContext(context_blocks);

    // Each allocation gets its own errdefer so any later step failing
    // unwinds everything allocated so far. Previously a failure on
    // `history_key` or `context_key` or the final `alloc(CacheHint)`
    // would leak the earlier format-string keys.
    const prefix_key = try std.fmt.allocPrint(
        allocator,
        "prefix:{s}:{s}:{x}",
        .{ cfg.default_provider, wire_model, prefix_hash },
    );
    errdefer allocator.free(prefix_key);
    const history_key = try std.fmt.allocPrint(allocator, "history:{x}", .{history_hash});
    errdefer allocator.free(history_key);
    const context_key = try std.fmt.allocPrint(allocator, "context:{x}", .{context_hash});
    errdefer allocator.free(context_key);

    const hints = try allocator.alloc(types.CacheHint, 3);
    hints[0] = .{ .key = prefix_key, .ttl_seconds = 3600 };
    hints[1] = .{ .key = history_key, .ttl_seconds = 1200 };
    hints[2] = .{ .key = context_key, .ttl_seconds = 600 };
    return hints;
}

// ---------------------------------------------------------------------------
// Context source name mapping
// ---------------------------------------------------------------------------

pub fn contextSourceName(source: types.ContextSource) []const u8 {
    return switch (source) {
        .git_status => "git_status",
        .git_diff => "git_diff",
        .repo_map => "repo_map",
        .user_file => "user_file",
        .tool_result => "tool_result",
        .session_memory => "session_memory",
        .instruction => "instruction",
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "contextScore gives higher score to higher priority" {
    const a = types.ContextBlock{
        .id = "high",
        .source_type = .repo_map,
        .priority = 10,
        .token_estimate = 5,
        .content = "hello",
        .freshness = 0,
    };
    const b = types.ContextBlock{
        .id = "low",
        .source_type = .repo_map,
        .priority = 1,
        .token_estimate = 5,
        .content = "world",
        .freshness = 0,
    };
    const sa = contextScore("query", a, null);
    const sb = contextScore("query", b, null);
    try testing.expect(sa > sb);
}

test "hashHistory deterministic" {
    const turns = [_]types.HistoryTurn{
        .{ .role = .user, .content = "hello", .timestamp = 42 },
    };
    const h1 = hashHistory(turns[0..]);
    const h2 = hashHistory(turns[0..]);
    try testing.expectEqual(h1, h2);
}

test "cloneStringList round-trips" {
    const allocator = testing.allocator;
    const input = [_][]const u8{ "alpha", "beta" };
    const cloned = try cloneStringList(allocator, input[0..]);
    defer {
        for (cloned) |s| allocator.free(s);
        allocator.free(cloned);
    }
    try testing.expectEqual(@as(usize, 2), cloned.len);
    try testing.expectEqualStrings("alpha", cloned[0]);
    try testing.expectEqualStrings("beta", cloned[1]);
}

test "contextSourceName returns correct strings" {
    try testing.expectEqualStrings("git_status", contextSourceName(.git_status));
    try testing.expectEqualStrings("repo_map", contextSourceName(.repo_map));
    try testing.expectEqualStrings("instruction", contextSourceName(.instruction));
}

test "renderSystemPolicy keeps dynamic session fields out of static policy" {
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        &.{},
    );
    defer allocator.free(rendered);

    // PRD #533: static policy is the shared sections from system_prompt.zig
    // (originally ported verbatim, replaced with original text on 2026-12-24).
    try testing.expect(std.mem.indexOf(u8, rendered, "# How this session works") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "# Working on tasks") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "# Actions with consequences") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "# Choosing tools") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "# Style\n") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "Read files with Read, not cat") != null);
    // The point of this test: per-turn dynamic fields must NOT be in the
    // cacheable static policy.
    try testing.expect(std.mem.indexOf(u8, rendered, "cwd=") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "approval_mode=") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "# Language\n") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "PLAN MODE IS ACTIVE") == null);
}

test "renderSystemPolicy keeps the Doing tasks section for the default style" {
    // styles-onboarding-01 regression guard: the default style must produce the
    // base coding section so the no-style path is byte-stable with today.
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        &.{},
    );
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "# Working on tasks") != null);
}

test "renderSystemPolicy keeps the Doing tasks section for the explanatory builtin" {
    // Explanatory/Learning layer on top of coding behavior, so the base section
    // stays.
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "explanatory",
        "",
        "",
        .execution,
        &.{},
    );
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "# Working on tasks") != null);
}

test "renderSystemPolicy omits the Doing tasks section for a replacing custom style" {
    // styles-onboarding-01: a custom workspace style with no
    // keep-coding-instructions frontmatter fully replaces coding behavior, so
    // the base "Doing tasks" section is dropped from the static prefix. The
    // other shared sections remain.
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "repo/.zcode/output-styles");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "repo/.zcode/output-styles/replacer.md",
        .data = "---\n" ++
            "description: Fully replaces coding behavior\n" ++
            "---\n\n" ++
            "You are now a different kind of assistant.\n",
    });
    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "repo");
    defer allocator.free(cwd);

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderSystemPolicy(
        allocator,
        &cfg,
        &policy,
        cwd,
        "hello",
        "replacer",
        "",
        "",
        .execution,
        &.{},
    );
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "# Working on tasks") == null);
    // The rest of the cacheable prefix is unaffected.
    try testing.expect(std.mem.indexOf(u8, rendered, "# How this session works") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "# Actions with consequences") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "# Style\n") != null);
}

test "bench-r12 (r2): --exclude-dynamic-system-prompt-sections empties the system block of per-machine bytes" {
    // The flag's documented purpose is cache reuse "across different users and
    // machines running the same task". Relocating only the auto-memory region
    // left `Today's date`, `cwd`, `platform`, `os_version` and `shell` in the
    // system block -- which is on its own enough to give every machine a
    // different system prefix, so nothing could ever be shared and the flag
    // was a no-op for the thing it exists for.
    const allocator = testing.allocator;

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    cfg.exclude_dynamic_system_prompt_sections = true;

    const system_block = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test-cwd-marker",
        "hello",
        "default",
        "",
        "",
        .execution,
        true,
        &.{},
    );
    defer allocator.free(system_block);

    try testing.expect(std.mem.indexOf(u8, system_block, "cwd=") == null);
    try testing.expect(std.mem.indexOf(u8, system_block, "/tmp/zcode-test-cwd-marker") == null);
    try testing.expect(std.mem.indexOf(u8, system_block, "Today's date is ") == null);
    try testing.expect(std.mem.indexOf(u8, system_block, "platform=") == null);
    try testing.expect(std.mem.indexOf(u8, system_block, "os_version=") == null);
    // `\n`-anchored: `block_destructive_shell=` below is a policy line, not a
    // per-machine one, and it stays.
    try testing.expect(std.mem.indexOf(u8, system_block, "\nshell=") == null);
    // Not per-user, so it stays: two users running the same task with the same
    // flags send these bytes identically.
    try testing.expect(std.mem.indexOf(u8, system_block, "model=") != null);
    try testing.expect(std.mem.indexOf(u8, system_block, "approval_mode=") != null);

    // Relocated, never dropped: the same bytes come back out of the block the
    // caller renders into the first user message.
    const relocated = try renderRelocatedPerUserContext(
        allocator,
        &cfg,
        "/tmp/zcode-test-cwd-marker",
        "hello",
        true,
    );
    defer allocator.free(relocated);
    try testing.expect(std.mem.indexOf(u8, relocated, "cwd=/tmp/zcode-test-cwd-marker") != null);
    try testing.expect(std.mem.indexOf(u8, relocated, "Today's date is ") != null);
    try testing.expect(std.mem.indexOf(u8, relocated, "platform=") != null);
    try testing.expect(std.mem.indexOf(u8, relocated, "os_version=") != null);
    try testing.expect(std.mem.indexOf(u8, relocated, "shell=") != null);

    // Without the flag nothing moves: the system block carries them as before.
    cfg.exclude_dynamic_system_prompt_sections = false;
    const unflagged = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test-cwd-marker",
        "hello",
        "default",
        "",
        "",
        .execution,
        true,
        &.{},
    );
    defer allocator.free(unflagged);
    try testing.expect(std.mem.indexOf(u8, unflagged, "cwd=/tmp/zcode-test-cwd-marker") != null);
    try testing.expect(std.mem.indexOf(u8, unflagged, "Today's date is ") != null);
}

test "renderDynamicSystemPolicy injects Today's date into the prompt" {
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(rendered);

    // The date block lives between the base prose and the approval
    // metadata fields. We only assert the marker text and that SOME
    // ISO-like date follows it -- the specific date depends on the
    // clock and is already covered by session_date tests.
    const marker = "Today's date is ";
    const idx = std.mem.indexOf(u8, rendered, marker) orelse return error.MissingDateMarker;
    const after = rendered[idx + marker.len ..];
    try testing.expect(after.len >= 11);
    try testing.expect(after[4] == '-');
    try testing.expect(after[7] == '-');
    try testing.expect(after[10] == '.');

    // And it should land before the approval_mode field so the
    // environment block stays together.
    const approval_idx = std.mem.indexOf(u8, rendered, "approval_mode=") orelse return error.MissingApproval;
    try testing.expect(idx < approval_idx);
}

test "commands-38: renderDynamicSystemPolicy includes the Available commands section" {
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "**Available commands (") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, " in this build):**") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "- /init: Drop a starter ZCODE.md skeleton in the current cwd") != null);
}

/// Split a rendered prompt around the "# Deferred tools" advisory. That one
/// line exists precisely to name deferred tools, so it is the only place a
/// deferred name is allowed to appear; both halves around it are scanned.
fn aroundDeferredAdvisory(rendered: []const u8) [2][]const u8 {
    const header = "\n# Deferred tools\n";
    const at = std.mem.indexOf(u8, rendered, header) orelse return .{ rendered, "" };
    const rest = rendered[at + header.len ..];
    const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse return .{ rendered[0..at], "" };
    return .{ rendered[0..at], rest[line_end..] };
}

/// Every prompt surface zcode sends on turns it did not have to be asked to
/// send: the static system prefix, both dynamic policies (split around the one
/// line that is allowed to name deferred tools), and the `zcode-tool-protocol`
/// reminder from `prompt_engine.renderSystemPromptBody`.
///
/// bench-r9 (c): that last one is the surface this list was missing. The r8
/// guard scanned the prefix and the two policies, which is why a reminder line
/// telling the model to call a nonexistent `TaskRun` -- in the one block that
/// goes out on literally every turn -- was invisible to it for a whole round.
/// Any future always-sent surface belongs here, not in one test's local array.
/// bench-r16: `ask_available` picks which spelling of the tool-protocol
/// reminder this shape sends. The reminder is shape-dependent now (a request
/// without `AskUserQuestion` does not carry the line that names it), so a
/// one-shot scan that reused the interactive spelling would check a surface
/// that shape never ships -- and miss the one it does.
fn alwaysSentPromptSurfaces(
    static_prefix: []const u8,
    plan_halves: [2][]const u8,
    exec_halves: [2][]const u8,
    ask_available: bool,
) [6][]const u8 {
    return .{
        static_prefix,
        plan_halves[0],
        plan_halves[1],
        exec_halves[0],
        exec_halves[1],
        @import("prompt_engine.zig").toolProtocolReminder(ask_available),
    };
}

/// Is `token` a name some builtin tool schema actually answers to?
fn isKnownToolName(token: []const u8) bool {
    const tool_schemas = @import("../tools/tool_schemas.zig");
    for (tool_schemas.builtin_schemas) |schema| {
        if (std.mem.eql(u8, schema.name, token)) return true;
    }
    return false;
}

/// `token` reads as a member of a real tool family that does not exist: a
/// known tool name, extended by a further CamelCase word, and not itself a
/// tool. `TaskRun` against the real `Task`/`TaskGet`/`TaskOutput` family is
/// the case this catches.
///
/// Why this and not "scan for anything tool-shaped": the r8 loop iterates
/// `builtin_schemas`, so it can only ever flag a name that IS a schema. A name
/// that is no tool at all -- the strictly worse defect, because the model has
/// no route to it even through ToolSearch -- was invisible from that direction.
/// Anchoring on a real family prefix is what makes the check specific enough
/// to run over prose without drowning in false positives.
fn namesPhantomToolFamilyMember(token: []const u8) bool {
    if (isKnownToolName(token)) return false;
    const tool_schemas = @import("../tools/tool_schemas.zig");
    for (tool_schemas.builtin_schemas) |schema| {
        if (schema.name.len == 0 or token.len <= schema.name.len) continue;
        if (!std.mem.startsWith(u8, token, schema.name)) continue;
        if (!std.ascii.isUpper(token[schema.name.len])) continue;
        return true;
    }
    return false;
}

/// Walk `text`'s identifier tokens ([A-Za-z0-9_]+ runs) and call `each`.
fn forEachIdentifier(text: []const u8, ctx: anytype, comptime each: fn (@TypeOf(ctx), []const u8) void) void {
    const isWordByte = struct {
        fn f(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '_';
        }
    }.f;
    var i: usize = 0;
    while (i < text.len) {
        if (!isWordByte(text[i])) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < text.len and isWordByte(text[j])) j += 1;
        each(ctx, text[i..j]);
        i = j;
    }
}

test "bench-r9: a prompt zcode always sends may not name a tool that does not exist" {
    // The companion to the deferred-tool guard below, from the direction that
    // guard structurally cannot see. A deferred tool costs the model a
    // ToolSearch hop; a tool that does not exist costs it the whole
    // instruction -- it cannot comply, so it improvises, and in the case this
    // test was written for it improvised a shell redirect that corrupted the
    // very log the runtime was writing.
    const allocator = testing.allocator;
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const static_prefix = try system_prompt.renderStaticPrefix(allocator, true, .{});
    defer allocator.free(static_prefix);
    const planning = try renderDynamicSystemPolicy(allocator, &cfg, &policy, "/tmp/zcode-test", "hello", "default", "", "", .planning, false, &.{});
    defer allocator.free(planning);
    const execution = try renderDynamicSystemPolicy(allocator, &cfg, &policy, "/tmp/zcode-test", "hello", "default", "", "", .execution, false, &.{});
    defer allocator.free(execution);

    const surfaces = alwaysSentPromptSurfaces(
        static_prefix,
        aroundDeferredAdvisory(planning),
        aroundDeferredAdvisory(execution),
        true,
    );

    const Counter = struct {
        offenders: usize = 0,
        fn visit(self: *@This(), token: []const u8) void {
            if (!namesPhantomToolFamilyMember(token)) return;
            std.debug.print("always-sent prompt names `{s}`, which is not a tool\n", .{token});
            self.offenders += 1;
        }
    };
    var counter = Counter{};
    for (surfaces) |text| forEachIdentifier(text, &counter, Counter.visit);
    try testing.expectEqual(@as(usize, 0), counter.offenders);

    // Live, not vacuous: the check really does fire on the shape it is for.
    try testing.expect(namesPhantomToolFamilyMember("TaskRun"));
    try testing.expect(!namesPhantomToolFamilyMember("TaskOutput"));
    try testing.expect(!namesPhantomToolFamilyMember("Bash"));
    try testing.expect(!namesPhantomToolFamilyMember("background"));
}

test "bench-r8: a prompt zcode always sends may not tell the model to call a deferred tool" {
    // The defect class this pins, from both directions. A tool whose schema
    // is NOT in the request is reachable only after a ToolSearch round-trip,
    // so a prompt that says "call X" while X is deferred buys a wasted hop --
    // or, worse, the model skips the step. (This is the same fault as Bash's
    // description pointing at the deferred `Monitor` for background output;
    // `tool_schemas.zig` pins that one from the schema side.)
    //
    // Either side can be the fix: trim the tool back into the advertised set,
    // or stop the prompt naming it. What may not happen is one side moving
    // without the other.
    const allocator = testing.allocator;
    const tool_schemas = @import("../tools/tool_schemas.zig");
    // `isDeferredTool` reads `CLAUDE_CODE_ENABLE_TASKS` to pick the
    // task-tracking arm, so start from the default set no matter which test
    // ran before this one.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    // The static prefix goes out on every single turn, and the planning
    // prefix on every turn of plan mode -- where the gap is widest, because
    // `collectSchemas` drops deferred tools BEFORE `filterReadOnlySchemas`
    // picks the read-only set a planning turn advertises.
    //
    // bench-r16: the INTERACTIVE surfaces have to be rendered for an
    // interactive request, which now means handing them a tool set that
    // carries `AskUserQuestion` -- the clarification text keys off the
    // request's own `tools` array (`askUserQuestionInRequest`), so passing
    // `&.{}` here would render the headless spelling and then scan it against
    // the interactive gate. Checking a surface no shape actually sends is how
    // this guard goes quietly vacuous.
    // Only the name is read (`askUserQuestionInRequest`), so a name-only entry
    // is the whole fixture.
    //
    // bench-r17: `TaskCreate` joins it for exactly the same reason. The
    // checklist bullet and the deferred advisory both key off the request's
    // own tool set (`taskToolsInRequest`), so a fixture without a task tool
    // would render the WITHDRAWN spelling and then scan it against the gate
    // for a session that has them -- the withdrawn shape gets its own pass at
    // the end of this test instead.
    const ask_schema = [_]types.ToolSchema{
        .{ .name = "AskUserQuestion", .description = "", .json_schema = "{}" },
        .{ .name = "TaskCreate", .description = "", .json_schema = "{}" },
    };
    const static_prefix = try system_prompt.renderStaticPrefixForShape(allocator, true, .{}, true, true);
    defer allocator.free(static_prefix);
    const planning = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .planning,
        false,
        &ask_schema,
    );
    defer allocator.free(planning);
    const execution = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &ask_schema,
    );
    defer allocator.free(execution);

    const plan_halves = aroundDeferredAdvisory(planning);
    const exec_halves = aroundDeferredAdvisory(execution);
    const surfaces = alwaysSentPromptSurfaces(static_prefix, plan_halves, exec_halves, true);
    var offenders: usize = 0;
    for (surfaces) |text| {
        for (tool_schemas.builtin_schemas) |schema| {
            if (!tool_schemas.isDeferredTool(schema)) continue;
            if (!tool_schemas.namesToolIdentifier(text, schema.name)) continue;
            std.debug.print(
                "always-sent prompt names the deferred tool `{s}`\n",
                .{schema.name},
            );
            offenders += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), offenders);

    // And the guard is live, not vacuous: the surfaces really do name tools,
    // and `AskUserQuestion` -- which the static prefix and the plan-mode
    // prefix both tell the model to call -- is one of them.
    try testing.expect(tool_schemas.namesToolIdentifier(static_prefix, "AskUserQuestion"));
    try testing.expect(tool_schemas.namesToolIdentifier(planning, "AskUserQuestion"));
    try testing.expect(tool_schemas.namesToolIdentifier(static_prefix, "Bash"));

    // bench-r11: the same invariant for the one-shot (`-p`) shape, which
    // defers tools an interactive session advertises. The gate and the prompt
    // text have to move together in THAT shape too.
    //
    // bench-r16: and now there are FIVE, because `AskUserQuestion` joined
    // them. The r11 note here used to record it as the exception -- "the
    // static prefix names it on every turn, in every shape" -- which was the
    // blocker, not a law: that prefix is rendered per shape now
    // (`renderStaticPrefixForShape`), so the one-shot surfaces below are
    // built from the one-shot prefix, and the scan is what holds the two
    // halves together.
    //
    // A `-p` run renders its own dynamic policy (the autonomy paragraph is
    // headless-only), so the surfaces are rebuilt with `is_headless = true`
    // rather than reusing the interactive ones.
    //
    // bench-r17: the one-shot fixture carries `TaskCreate` and no
    // `AskUserQuestion`, which is exactly the set a default `-p` turn on a
    // recognised model advertises.
    const task_only_schema = [_]types.ToolSchema{
        .{ .name = "TaskCreate", .description = "", .json_schema = "{}" },
    };
    const headless_static_prefix = try system_prompt.renderStaticPrefixForShape(allocator, true, .{}, false, true);
    defer allocator.free(headless_static_prefix);
    const headless_planning = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .planning,
        true,
        &task_only_schema,
    );
    defer allocator.free(headless_planning);
    const headless_execution = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        true,
        &task_only_schema,
    );
    defer allocator.free(headless_execution);
    const one_shot_surfaces = alwaysSentPromptSurfaces(
        headless_static_prefix,
        aroundDeferredAdvisory(headless_planning),
        aroundDeferredAdvisory(headless_execution),
        false,
    );

    const one_shot = tool_schemas.SessionShape{ .interactive = false };
    var one_shot_offenders: usize = 0;
    for (one_shot_surfaces) |text| {
        for (tool_schemas.builtin_schemas) |schema| {
            if (!tool_schemas.isDeferredToolFor(schema, one_shot)) continue;
            if (!tool_schemas.namesToolIdentifier(text, schema.name)) continue;
            std.debug.print(
                "always-sent prompt names `{s}`, which a one-shot run defers\n",
                .{schema.name},
            );
            one_shot_offenders += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), one_shot_offenders);
    // Live, not vacuous: the five really are deferred in that shape and
    // advertised in the interactive one.
    for ([_][]const u8{
        "ExitPlanMode",
        "ReportFindings",
        "ScheduleWakeup",
        "ListAgents",
        "AskUserQuestion",
    }) |name| {
        const schema = for (tool_schemas.builtin_schemas) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else return error.TestUnexpectedResult;
        try testing.expect(tool_schemas.isDeferredToolFor(schema, one_shot));
        try testing.expect(!tool_schemas.isDeferredTool(schema));
    }

    // bench-r16: and the two halves really did both move. The interactive
    // prefix still names the tool it still advertises; the one-shot prefix
    // names it nowhere, and neither does the one-shot tool-protocol reminder.
    // Without this pair the scan above would also pass if the prompt text had
    // been trimmed in BOTH shapes, which would have cost the interactive
    // session its clarification channel.
    try testing.expect(tool_schemas.namesToolIdentifier(static_prefix, "AskUserQuestion"));
    try testing.expect(!tool_schemas.namesToolIdentifier(headless_static_prefix, "AskUserQuestion"));
    try testing.expect(tool_schemas.namesToolIdentifier(
        @import("prompt_engine.zig").toolProtocolReminder(true),
        "AskUserQuestion",
    ));
    try testing.expect(!tool_schemas.namesToolIdentifier(
        @import("prompt_engine.zig").toolProtocolReminder(false),
        "AskUserQuestion",
    ));
    // The guidance the bullet carried survives the rewrite in both shapes:
    // only the escalation channel differs, not the advice around it.
    for ([_][]const u8{ static_prefix, headless_static_prefix }) |prefix| {
        try testing.expect(std.mem.indexOf(u8, prefix, "work out why before changing tactics") != null);
        try testing.expect(std.mem.indexOf(u8, prefix, "not at the first problem") != null);
    }

    // bench-r17: the THIRD shape -- a `-p` run on a model the docs exclude
    // from the task-tracking tools, which is every gateway deployment id.
    // There the five names are WITHDRAWN, not deferred: they are in neither
    // the request's `tools` array nor the advisory, so no always-sent surface
    // may name one. A request with no task tool is the fixture, which is what
    // `tool_schemas.SessionShape{ .task_tools = false }` produces.
    const withdrawn = tool_schemas.SessionShape{ .interactive = false, .task_tools = false };
    const withdrawn_prefix = try system_prompt.renderStaticPrefixForShape(allocator, true, .{}, false, false);
    defer allocator.free(withdrawn_prefix);
    const withdrawn_planning = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .planning,
        true,
        &.{},
    );
    defer allocator.free(withdrawn_planning);
    const withdrawn_execution = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        true,
        &.{},
    );
    defer allocator.free(withdrawn_execution);
    const withdrawn_surfaces = alwaysSentPromptSurfaces(
        withdrawn_prefix,
        aroundDeferredAdvisory(withdrawn_planning),
        aroundDeferredAdvisory(withdrawn_execution),
        false,
    );
    var withdrawn_offenders: usize = 0;
    for (withdrawn_surfaces) |text| {
        for (tool_schemas.builtin_schemas) |schema| {
            if (!tool_schemas.isDeferredToolFor(schema, withdrawn)) continue;
            if (!tool_schemas.namesToolIdentifier(text, schema.name)) continue;
            std.debug.print(
                "always-sent prompt names `{s}`, which this shape does not carry\n",
                .{schema.name},
            );
            withdrawn_offenders += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), withdrawn_offenders);

    // And the withdrawal is total: none of the five appears in ANY of that
    // shape's surfaces, including the advisory line the scan above skips --
    // that line is the one place `TaskCreate` used to be hardcoded as the
    // `ToolSearch` example, which is the steer the withdrawal removes.
    for (withdrawn_surfaces) |text| {
        for (tool_schemas.TASK_TRACKING_TOOL_NAMES) |name| {
            try testing.expect(!tool_schemas.namesToolIdentifier(text, name));
        }
    }
    for ([_][]const u8{ withdrawn_planning, withdrawn_execution }) |whole| {
        for (tool_schemas.TASK_TRACKING_TOOL_NAMES) |name| {
            try testing.expect(!tool_schemas.namesToolIdentifier(whole, name));
        }
        try testing.expect(!tool_schemas.namesToolIdentifier(
            whole,
            tool_schemas.LEGACY_TASK_TRACKING_TOOL_NAME,
        ));
    }

    // Live, not vacuous: the five really are withdrawn in that shape and
    // one arm of them really is advertised in the default one, and the
    // one-shot surfaces above really do name `TaskCreate`.
    for (tool_schemas.TASK_TRACKING_TOOL_NAMES) |name| {
        const schema = for (tool_schemas.builtin_schemas) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else return error.TestUnexpectedResult;
        try testing.expect(tool_schemas.isDeferredToolFor(schema, withdrawn));
        try testing.expect(!tool_schemas.isDeferredToolFor(schema, one_shot));
    }
    try testing.expect(tool_schemas.namesToolIdentifier(headless_static_prefix, "TaskCreate"));
    try testing.expect(!tool_schemas.namesToolIdentifier(withdrawn_prefix, "TaskCreate"));
}

test "renderDynamicSystemPolicy loads MEMORY.md index under its header" {
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Write a small MEMORY.md into the tmp auto-mem dir.
    const index_body = "# Index\n- [foo](foo.md) - the foo memory\n- [bar](bar.md) - the bar memory\n";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "MEMORY.md", .data = index_body });

    const dir_path = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir_path);

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    // Steer getAutoMemPath at the tmp dir via the settings directory field
    // (absolute path, no tilde -> passes validateMemoryPath).
    allocator.free(cfg.auto_memory_directory);
    cfg.auto_memory_directory = try allocator.dupe(u8, dir_path);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(rendered);

    // The index section appears under its own header with the file content.
    try testing.expect(std.mem.indexOf(u8, rendered, "## MEMORY.md") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "- [foo](foo.md) - the foo memory") != null);
    // Small index: no truncation warning.
    try testing.expect(std.mem.indexOf(u8, rendered, "> WARNING: MEMORY.md") == null);
    // Not the empty fallback.
    try testing.expect(std.mem.indexOf(u8, rendered, "has no entries yet") == null);
}

test "renderDynamicSystemPolicy emits the empty-index fallback when MEMORY.md is absent" {
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try @import("test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(dir_path);

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    allocator.free(cfg.auto_memory_directory);
    cfg.auto_memory_directory = try allocator.dupe(u8, dir_path);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "## MEMORY.md") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "has no entries yet") != null);
}

test "renderDynamicSystemPolicy injects Language section when session override is set" {
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    // Session override wins over cfg.
    const rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "Spanish",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "# Language\n") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "Write your replies in Spanish") != null);
}

test "renderDynamicSystemPolicy falls back to cfg.preferred_language when session override is empty" {
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    // Switch the config default to Japanese.
    allocator.free(cfg.preferred_language);
    cfg.preferred_language = try allocator.dupe(u8, "Japanese");

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "", // empty override -> use cfg
        .execution,
        false,
        &.{},
    );
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "Write your replies in Japanese") != null);
}

test "renderDynamicSystemPolicy omits Language section when no preference is set" {
    const allocator = testing.allocator;

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(rendered);

    // Neither the heading nor the "Write your replies in" block should
    // appear -- zcode defaults to English unless the user opts in.
    try testing.expect(std.mem.indexOf(u8, rendered, "# Language\n") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "Write your replies in") == null);
}

test "renderDynamicSystemPolicy includes the memory taxonomy when the gate is on and omits it when off" {
    const allocator = testing.allocator;

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    // Gate ON (default): the taxonomy header and key markers appear.
    {
        var cfg = try config_mod.Config.init(allocator);
        defer cfg.deinit(allocator);

        const rendered = try renderDynamicSystemPolicy(
            allocator,
            &cfg,
            &policy,
            "/tmp/zcode-test",
            "hello",
            "default",
            "",
            "",
            .execution,
            false,
            &.{},
        );
        defer allocator.free(rendered);

        try testing.expect(std.mem.indexOf(u8, rendered, "## Memory types") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "## Saving a memory") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "## Finding older context") != null);
    }

    // Gate OFF (auto_memory_enabled = false, env unset): the taxonomy is gone.
    {
        var cfg = try config_mod.Config.init(allocator);
        defer cfg.deinit(allocator);
        cfg.auto_memory_enabled = false;

        const rendered = try renderDynamicSystemPolicy(
            allocator,
            &cfg,
            &policy,
            "/tmp/zcode-test",
            "hello",
            "default",
            "",
            "",
            .execution,
            false,
            &.{},
        );
        defer allocator.free(rendered);

        try testing.expect(std.mem.indexOf(u8, rendered, "## Memory types") == null);
        try testing.expect(std.mem.indexOf(u8, rendered, "## Saving a memory") == null);
    }
}

// commands-21: /pause-memory (src/repl_commands.zig) sets ZCODE_AUTOMEMORY_PAUSED
// via env.setOverride. Prove end-to-end that a subsequent turn's rendered
// system prompt genuinely drops the automemory section while paused, and
// that it comes back once the flag is cleared (the /pause-memory toggle-back
// path) -- not just that memory_gate.isAutoMemoryEnabled() flips in
// isolation.
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "renderDynamicSystemPolicy omits the memory taxonomy while /pause-memory is active" {
    const allocator = testing.allocator;
    defer _ = unsetenv("ZCODE_AUTOMEMORY_PAUSED");

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    // Simulate /pause-memory: set the same env override the REPL command sets.
    _ = setenv("ZCODE_AUTOMEMORY_PAUSED", "1", 1);
    {
        const rendered = try renderDynamicSystemPolicy(
            allocator,
            &cfg,
            &policy,
            "/tmp/zcode-test",
            "hello",
            "default",
            "",
            "",
            .execution,
            false,
            &.{},
        );
        defer allocator.free(rendered);

        try testing.expect(std.mem.indexOf(u8, rendered, "## Memory types") == null);
        try testing.expect(std.mem.indexOf(u8, rendered, "## Saving a memory") == null);
    }

    // Simulate /pause-memory again (toggle-back, clears the override): the
    // taxonomy is injected again on the next turn.
    _ = unsetenv("ZCODE_AUTOMEMORY_PAUSED");
    {
        const rendered = try renderDynamicSystemPolicy(
            allocator,
            &cfg,
            &policy,
            "/tmp/zcode-test",
            "hello",
            "default",
            "",
            "",
            .execution,
            false,
            &.{},
        );
        defer allocator.free(rendered);

        try testing.expect(std.mem.indexOf(u8, rendered, "## Memory types") != null);
    }
}

// The documented CLAUDE_CODE_DISABLE_CLAUDE_MDS switch covers three scopes:
// "user, project, and auto memory files". instructions.discover() handles the
// first two; this is the third. Prove at the RENDER level that none of the
// auto-memory surfaces (the taxonomy block, the always-loaded MEMORY.md index,
// and therefore the recalled entries that follow it) reach the system prompt
// while the switch is set -- a gate that only covered instruction discovery
// would leave the whole memory section in the request.
test "renderDynamicSystemPolicy omits every auto-memory surface under CLAUDE_CODE_DISABLE_CLAUDE_MDS" {
    const allocator = testing.allocator;
    defer _ = unsetenv("CLAUDE_CODE_DISABLE_CLAUDE_MDS");

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);

    // Baseline: both surfaces are present, so the assertions below are not
    // vacuous. The MEMORY.md index is rendered even when the file is missing
    // (as the "has no entries yet" placeholder), which is exactly the always-on
    // surface the switch has to remove.
    {
        const rendered = try renderDynamicSystemPolicy(
            allocator,
            &cfg,
            &policy,
            "/tmp/zcode-test",
            "hello",
            "default",
            "",
            "",
            .execution,
            false,
            &.{},
        );
        defer allocator.free(rendered);

        try testing.expect(std.mem.indexOf(u8, rendered, "## Memory types") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "## MEMORY.md") != null);
    }

    _ = setenv("CLAUDE_CODE_DISABLE_CLAUDE_MDS", "1", 1);
    {
        const rendered = try renderDynamicSystemPolicy(
            allocator,
            &cfg,
            &policy,
            "/tmp/zcode-test",
            "hello",
            "default",
            "",
            "",
            .execution,
            false,
            &.{},
        );
        defer allocator.free(rendered);

        try testing.expect(std.mem.indexOf(u8, rendered, "## Memory types") == null);
        try testing.expect(std.mem.indexOf(u8, rendered, "## Saving a memory") == null);
        try testing.expect(std.mem.indexOf(u8, rendered, "## MEMORY.md") == null);
    }
}

test "renderDynamicSystemPolicy injects planning-mode contract only when mode is planning" {
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const exec_rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(exec_rendered);
    try testing.expect(std.mem.indexOf(u8, exec_rendered, "PLAN MODE IS ACTIVE") == null);

    const plan_rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "plan my refactor",
        "default",
        "",
        "",
        .planning,
        false,
        &.{},
    );
    defer allocator.free(plan_rendered);
    // Contract header, the five required plan sections, and the
    // "do not start executing" instruction must all be present.
    try testing.expect(std.mem.indexOf(u8, plan_rendered, "PLAN MODE IS ACTIVE") != null);
    try testing.expect(std.mem.indexOf(u8, plan_rendered, "# Overview") != null);
    try testing.expect(std.mem.indexOf(u8, plan_rendered, "# Files to touch") != null);
    try testing.expect(std.mem.indexOf(u8, plan_rendered, "# Steps") != null);
    try testing.expect(std.mem.indexOf(u8, plan_rendered, "# Verification") != null);
    try testing.expect(std.mem.indexOf(u8, plan_rendered, "# Risks") != null);
    try testing.expect(std.mem.indexOf(u8, plan_rendered, "Do NOT start executing") != null);
}

test "renderDynamicSystemPolicy injects review-mode contract only when mode is review" {
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const exec_rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "review this diff",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(exec_rendered);
    try testing.expect(std.mem.indexOf(u8, exec_rendered, "REVIEW MODE IS ACTIVE") == null);

    const review_rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "review this diff",
        "default",
        "",
        "",
        .review,
        false,
        &.{},
    );
    defer allocator.free(review_rendered);
    try testing.expect(std.mem.indexOf(u8, review_rendered, "REVIEW MODE IS ACTIVE") != null);
    try testing.expect(std.mem.indexOf(u8, review_rendered, "Use read-only tools only") != null);
    try testing.expect(std.mem.indexOf(u8, review_rendered, "Findings must come first") != null);
    try testing.expect(std.mem.indexOf(u8, review_rendered, "file:line") != null);
}

test "bench-r22: the empty-workspace protocol is per-round, not part of the system prefix" {
    // It used to be written into the middle of the system prefix. Its own
    // condition goes false the moment the model writes the first file, so the
    // prefix changed mid-turn and the server's prefix cache -- which keeps a
    // prompt only up to its first changed byte -- re-prefilled every byte
    // after it. On `context-pressure-recall` that was 135 KB of unchanged
    // prompt and 20.4s of time-to-first-token on the round the first file
    // appeared.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(path);
    try testing.expect(workspaceIsEffectivelyEmpty(path));

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    var policy = try policy_mod.Policy.init(alloc);
    defer policy.deinit();

    const prefix = try renderDynamicSystemPolicy(
        alloc,
        &cfg,
        &policy,
        path,
        "build me something",
        "default",
        "",
        "",
        .execution,
        true,
        &.{},
    );
    defer alloc.free(prefix);
    try testing.expect(std.mem.indexOf(u8, prefix, "EMPTY-WORKSPACE PROTOCOL") == null);
    // The lines either side of where it used to sit are still there, so this
    // is a relocation and not a silent deletion of the surrounding policy.
    try testing.expect(std.mem.indexOf(u8, prefix, "block_destructive_shell=") != null);
    try testing.expect(std.mem.indexOf(u8, prefix, "output_style=Default") != null);

    // The advisory itself still exists, with the same text, for the round loop
    // to install in its own volatile wire slot (`WIRE_EMPTY_WORKSPACE_TAG`).
    const advisory = (try emptyWorkspaceAdvisory(alloc, path, &.{})).?;
    defer alloc.free(advisory);
    try testing.expect(std.mem.indexOf(u8, advisory, "EMPTY-WORKSPACE PROTOCOL ACTIVE.") != null);
    try testing.expect(std.mem.indexOf(u8, advisory, "  - GitStatus, GitDiff, GitLog") != null);
    try testing.expect(std.mem.indexOf(u8, advisory, "(a) BUILD: call Write") != null);
    try testing.expect(std.mem.indexOf(u8, advisory, "(b) RESEARCH: call WebFetch") != null);
    // bench-r16's arm: no AskUserQuestion in this request, so no CLARIFY.
    try testing.expect(std.mem.indexOf(u8, advisory, "(c) STATE THE BLOCKER") != null);
    try testing.expect(std.mem.indexOf(u8, advisory, "CLARIFY") == null);
}

test "bench-r22: the empty-workspace advisory keeps its AskUserQuestion arm and stops once a file exists" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try @import("test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(path);

    const with_ask = [_]types.ToolSchema{
        .{ .name = "Write", .description = "d", .json_schema = "{}" },
        .{ .name = "AskUserQuestion", .description = "d", .json_schema = "{}" },
    };
    const clarify = (try emptyWorkspaceAdvisory(alloc, path, &with_ask)).?;
    defer alloc.free(clarify);
    try testing.expect(std.mem.indexOf(u8, clarify, "(c) CLARIFY: call AskUserQuestion") != null);
    try testing.expect(std.mem.indexOf(u8, clarify, "STATE THE BLOCKER") == null);

    // The protocol ends as soon as there is source to look at -- which is why
    // it cannot live in the prefix.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "main.zig", .data = "// hi" });
    try testing.expect((try emptyWorkspaceAdvisory(alloc, path, &with_ask)) == null);
}

test "workspaceIsEffectivelyEmpty treats a fresh dir as empty" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(path);
    try testing.expect(workspaceIsEffectivelyEmpty(path));
}

test "workspaceIsEffectivelyEmpty ignores dotfiles and README" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, ".git");
    try tmp.dir.createDirPath(rt.io, ".zcode");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "README.md", .data = "# Empty project" });
    const path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(path);
    try testing.expect(workspaceIsEffectivelyEmpty(path));
}

test "workspaceIsEffectivelyEmpty ignores scratch dirs like wiki and notes" {
    // Regression: screenshot 2026-05-17 21:20 showed a workspace
    // containing just `wiki/` + `.zcode/` defeating the old
    // entry-based check. The source-aware detector ignores wiki/.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "wiki");
    try tmp.dir.createDirPath(rt.io, "notes");
    try tmp.dir.createDirPath(rt.io, "docs");
    try tmp.dir.createDirPath(rt.io, ".zcode");
    const path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(path);
    try testing.expect(workspaceIsEffectivelyEmpty(path));
}

test "workspaceIsEffectivelyEmpty returns false when source files exist" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "main.zig", .data = "// hi" });
    const path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(path);
    try testing.expect(!workspaceIsEffectivelyEmpty(path));
}

test "workspaceIsEffectivelyEmpty returns false on a manifest-only project" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "package.json", .data = "{}" });
    const path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(path);
    try testing.expect(!workspaceIsEffectivelyEmpty(path));
}

test "workspaceIsEffectivelyEmpty returns false on a src/-bearing project" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "src");
    const path = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(path);
    try testing.expect(!workspaceIsEffectivelyEmpty(path));
}

test "isBuildOrCreateRequest fires on common build verbs+nouns" {
    try testing.expect(isBuildOrCreateRequest("create a cli app for partiful events"));
    try testing.expect(isBuildOrCreateRequest("build an api server in go"));
    try testing.expect(isBuildOrCreateRequest("scaffold a new react project"));
    try testing.expect(isBuildOrCreateRequest("let's build a website"));
}

test "isBuildOrCreateRequest does not match unrelated prompts" {
    try testing.expect(!isBuildOrCreateRequest("explain how the build system works"));
    try testing.expect(!isBuildOrCreateRequest("what time is it"));
    try testing.expect(!isBuildOrCreateRequest("read the README"));
}

test "isResearchRequest catches well-known third-party services" {
    try testing.expect(isResearchRequest("how does the partiful api work"));
    try testing.expect(isResearchRequest("integrate with stripe sdk"));
    try testing.expect(isResearchRequest("use the openai endpoint"));
}

test "buildContinuationDirective with suppress includes resume-without-asking directive" {
    const allocator = testing.allocator;
    const out = try buildContinuationDirective(allocator, "Summary:\n1. did X", null, true);
    defer allocator.free(out);

    // Base wrapper is always present.
    try testing.expect(std.mem.indexOf(u8, out, "reached the context limit") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Summary:\n1. did X") != null);
    // The suppress branch contributes the resume directive.
    try testing.expect(std.mem.indexOf(u8, out, "ask the user nothing further") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Resume the last task") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Do not acknowledge the summary") != null);
    // No long dashes leaked in (project rule).
    try testing.expect(std.mem.indexOf(u8, out, "\u{2014}") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\u{2013}") == null);
}

test "buildContinuationDirective without suppress omits the resume directive" {
    const allocator = testing.allocator;
    const out = try buildContinuationDirective(allocator, "Summary:\n1. did X", null, false);
    defer allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "reached the context limit") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Summary:\n1. did X") != null);
    try testing.expect(std.mem.indexOf(u8, out, "ask the user nothing further") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Resume the last task") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Do not acknowledge the summary") == null);
}

test "buildContinuationDirective includes transcript pointer only when path supplied" {
    const allocator = testing.allocator;

    const with_path = try buildContinuationDirective(allocator, "S", "/tmp/transcript.jsonl", true);
    defer allocator.free(with_path);
    try testing.expect(std.mem.indexOf(u8, with_path, "full transcript at /tmp/transcript.jsonl") != null);

    const without_path = try buildContinuationDirective(allocator, "S", null, true);
    defer allocator.free(without_path);
    try testing.expect(std.mem.indexOf(u8, without_path, "full transcript at") == null);
}

test "historyWindowStart: a flat turn count no longer drops a conversation that fits the budget" {
    // sessions-memory-01: 40 turns of ~8 tokens each is 320 tokens. Under the
    // old flat 24-turn cap the first 16 were dropped with nothing summarising
    // them, even though a 200k-token context window was 99.8% empty.
    var turns: [40]types.HistoryTurn = undefined;
    for (&turns, 0..) |*t, i| {
        t.* = .{ .role = if (i % 2 == 0) .user else .assistant, .content = "thirty-two bytes of turn content", .timestamp = @intCast(i) };
    }

    // max_history_turns = 0 (the default) + a real budget keeps everything.
    try testing.expectEqual(@as(usize, 0), historyWindowStart(turns[0..], 0, 150_000));

    // A user who explicitly asks for a 24-turn cap still gets one.
    try testing.expectEqual(@as(usize, 16), historyWindowStart(turns[0..], 24, 150_000));
}

test "historyWindowStart: the token budget bounds the window once the history is genuinely large" {
    // estimateTokens is len/4, so each of these turns costs 10 tokens.
    var turns: [10]types.HistoryTurn = undefined;
    for (&turns, 0..) |*t, i| {
        t.* = .{ .role = .user, .content = "0123456789012345678901234567890123456789", .timestamp = @intCast(i) };
    }

    // 35 tokens of budget fits exactly three turns, newest first.
    try testing.expectEqual(@as(usize, 7), historyWindowStart(turns[0..], 0, 35));
    // 100 tokens fits all ten.
    try testing.expectEqual(@as(usize, 0), historyWindowStart(turns[0..], 0, 100));
    // A budget smaller than one turn still keeps the newest turn: a window of
    // zero turns hands the model no conversation at all.
    try testing.expectEqual(@as(usize, 9), historyWindowStart(turns[0..], 0, 1));
    // An empty history has an empty window, not an underflow.
    try testing.expectEqual(@as(usize, 0), historyWindowStart(&[_]types.HistoryTurn{}, 0, 100));
}

test "historyWindowStart: whichever of the two bounds is tighter wins" {
    var turns: [10]types.HistoryTurn = undefined;
    for (&turns, 0..) |*t, i| {
        t.* = .{ .role = .user, .content = "0123456789012345678901234567890123456789", .timestamp = @intCast(i) };
    }

    // Turn cap tighter than the budget.
    try testing.expectEqual(@as(usize, 8), historyWindowStart(turns[0..], 2, 1000));
    // Budget tighter than the turn cap.
    try testing.expectEqual(@as(usize, 8), historyWindowStart(turns[0..], 100, 25));
    // token_budget = 0 means "no token bound", for callers with no budget.
    try testing.expectEqual(@as(usize, 5), historyWindowStart(turns[0..], 5, 0));
}

test "buildCompactedHistory wraps the summary in the continuation directive" {
    const allocator = testing.allocator;
    const history = [_]types.HistoryTurn{
        .{ .role = .user, .content = "do the thing", .timestamp = 1 },
        .{ .role = .assistant, .content = "did the thing", .timestamp = 2 },
    };
    const out = try buildCompactedHistory(allocator, history[0..], "Summary:\n1. did X", 8, 0);
    defer {
        for (out) |turn| allocator.free(turn.content);
        allocator.free(out);
    }
    try testing.expectEqual(types.HistoryRole.system, out[0].role);
    // The summary turn is now a continuation directive, not the bare prefix.
    try testing.expect(std.mem.indexOf(u8, out[0].content, "reached the context limit") != null);
    try testing.expect(std.mem.indexOf(u8, out[0].content, "Resume the last task") != null);
    try testing.expect(std.mem.indexOf(u8, out[0].content, "Summary:\n1. did X") != null);
    // The tail is preserved verbatim after the directive.
    try testing.expectEqualStrings("do the thing", out[1].content);
    try testing.expectEqualStrings("did the thing", out[2].content);
}

test "renderDynamicSystemPolicy always includes the before-ending-turn and system-state-change checks (system-prompt-missed-74)" {
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "Before you end a turn") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "changes system state") != null);
    // Not headless: the autonomy paragraph must NOT be present.
    try testing.expect(std.mem.indexOf(u8, rendered, "This run is autonomous") == null);
}

test "renderDynamicSystemPolicy includes the autonomy paragraph only when is_headless is true (system-prompt-missed-74)" {
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const headless_rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        true,
        &.{},
    );
    defer allocator.free(headless_rendered);

    try testing.expect(std.mem.indexOf(u8, headless_rendered, "This run is autonomous") != null);
    try testing.expect(std.mem.indexOf(u8, headless_rendered, "Want me to") != null);
    // Still unconditional even when headless.
    try testing.expect(std.mem.indexOf(u8, headless_rendered, "Before you end a turn") != null);

    const interactive_rendered = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(interactive_rendered);

    try testing.expect(std.mem.indexOf(u8, interactive_rendered, "This run is autonomous") == null);
}

test "bench-r10: a headless turn drops the prefill a headless turn cannot act on" {
    // Measured against a loopback stand-in that records SIZES ONLY: zcode's
    // first request was 69,346 B (system 44,912 B, 20 tool schemas 25,052 B)
    // against the reference's 49,405 B on the same task, in an empty
    // workspace with no CLAUDE.md -- so the system prompt was the baseline,
    // not project context. Two of the three biggest blocks in it are things a
    // `-p` run cannot use: the slash-command catalogue (~3.2 KB; the user has
    // no prompt to type a command at) and the full auto-memory tutorial
    // (~14 KB of worked examples about noticing things across a conversation
    // a one-shot run does not have).
    //
    // What must NOT change: the capability. A headless turn still carries the
    // memory directory, the save protocol and the frontmatter template, and
    // the always-loaded MEMORY.md index is rendered either way -- which is
    // what the memory-instructions bench scenarios assert on.
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const headless = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        true,
        &.{},
    );
    defer allocator.free(headless);

    const interactive = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        "/tmp/zcode-test",
        "hello",
        "default",
        "",
        "",
        .execution,
        false,
        &.{},
    );
    defer allocator.free(interactive);

    // The slash-command catalogue: interactive only. The interactive arm is
    // what keeps the headless assertion from being vacuous.
    try testing.expect(std.mem.indexOf(u8, interactive, "**Available commands (") != null);
    try testing.expect(std.mem.indexOf(u8, headless, "**Available commands (") == null);

    // The memory tutorial's bulk: interactive only.
    try testing.expect(std.mem.indexOf(u8, interactive, "## Memory types") != null);
    try testing.expect(std.mem.indexOf(u8, headless, "## Memory types") == null);
    try testing.expect(std.mem.indexOf(u8, headless, "### `feedback`") == null);
    try testing.expect(std.mem.indexOf(u8, headless, "## Finding older context") == null);

    // ...but the memory block itself, and everything needed to write a
    // well-formed memory, is still there.
    try testing.expect(std.mem.indexOf(u8, headless, "# auto memory") != null);
    try testing.expect(std.mem.indexOf(u8, headless, "Saving is two steps") != null);
    try testing.expect(std.mem.indexOf(u8, headless, "name: ") != null);
    try testing.expect(std.mem.indexOf(u8, headless, "MEMORY.md") != null);
    try testing.expect(std.mem.indexOf(u8, headless, "type: ") != null);
    // Each of the four type names survives, as does the exclusion rule that
    // holds even against an explicit request to save.
    for ([_][]const u8{ "`user`", "`feedback`", "`project`", "`reference`" }) |name| {
        try testing.expect(std.mem.indexOf(u8, headless, name) != null);
    }
    try testing.expect(std.mem.indexOf(u8, headless, "Do NOT save") != null);

    // And the trim is worth having: the headless block is a small fraction of
    // the interactive one.
    try testing.expect(headless.len * 2 < interactive.len);

    // The autonomy paragraph is the headless-only ADDITION, so the two arms
    // differ in both directions and neither is a subset by accident.
    try testing.expect(std.mem.indexOf(u8, headless, "This run is autonomous") != null);
}

test "bench-r23: disableBundledSkills hides the built-in command catalogue from the model" {
    // settings-reference, `disableBundledSkills`
    // (https://code.claude.com/docs/en/settings-reference#disablebundledskills):
    // "Claude Code removes bundled skills and workflows entirely, while
    // built-in commands such as `/init` stay typable but are hidden from the
    // model", and under **Type**, `true`: "Claude Code removes bundled skills
    // and workflows and hides built-in commands such as `/init` from the
    // model".
    //
    // The "hidden from the model" half has exactly one home in zcode: the
    // `**Available commands (N in this build):**` section, which is the only
    // place a request tells the model what the built-in commands are. The
    // "stay typable" half is pinned on the other side, in
    // `command_inventory`'s "disableBundledSkills drops the bundled skills,
    // keeps the project skill and /doctor" test, which asserts `init` is
    // still in the published `slash_commands` under the same switch.
    //
    // The three bench scenarios for this key all run `-p`, where the
    // catalogue is already dropped for an unrelated reason (bench-r10), so
    // this test is the only thing that holds the gate itself -- and it has to
    // be. The benchmark cannot pin a "hidden from the model" clause at all:
    // `bench/asserts.py` says so in its own header ("It has no way to assert
    // on model-facing prose, which is how the benchmark stays black-box: no
    // system-prompt text ... ever becomes an expectation"), and
    // `request_body_field` explicitly refuses `system`. A scenario asserting
    // on the absence of this section's header would be asserting on zcode's
    // own prompt wording, which is exactly what that rule forbids.
    const allocator = testing.allocator;
    const skill_settings = @import("skill_settings.zig");
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const render = struct {
        fn call(
            alloc: std.mem.Allocator,
            c: *config_mod.Config,
            p: *policy_mod.Policy,
        ) ![]u8 {
            return renderDynamicSystemPolicy(
                alloc,
                c,
                p,
                "/tmp/zcode-test",
                "hello",
                "default",
                "",
                "",
                .execution,
                false, // interactive: the only arm that ever sends the catalogue
                &.{},
            );
        }
    }.call;

    // Unset (the documented default, "bundled skills load"): the catalogue is
    // sent. This arm is what keeps the assertion below from being vacuous --
    // without it a prompt that never built the section would "pass".
    {
        skill_settings.test_disable_bundled_skills = null;
        const rendered = try render(allocator, &cfg, &policy);
        defer allocator.free(rendered);
        try testing.expect(std.mem.indexOf(u8, rendered, "**Available commands (") != null);
        try testing.expect(std.mem.indexOf(u8, rendered, "/init") != null);
    }

    // `disableBundledSkills: true`: the catalogue is gone, and with it the
    // built-in command names the model would have routed on.
    {
        skill_settings.test_disable_bundled_skills = true;
        defer skill_settings.test_disable_bundled_skills = null;
        const rendered = try render(allocator, &cfg, &policy);
        defer allocator.free(rendered);
        try testing.expect(std.mem.indexOf(u8, rendered, "**Available commands (") == null);
        try testing.expect(std.mem.indexOf(u8, rendered, "/init") == null);
        // Nothing else went with it: the switch is scoped to the catalogue,
        // not to the rest of the dynamic policy.
        try testing.expect(std.mem.indexOf(u8, rendered, "# Environment") != null);
    }

    // The env arm reaches the same gate, because `bundledSkillsDisabled`
    // checks it before the settings seam ("whichever of the two turns them
    // off, the other can't turn them back on").
    {
        defer env_mod.clearOverrides();
        env_mod.clearOverrides();
        skill_settings.test_disable_bundled_skills = false;
        defer skill_settings.test_disable_bundled_skills = null;
        try env_mod.setOverride(skill_settings.DISABLE_BUNDLED_SKILLS_ENV, "1");
        const rendered = try render(allocator, &cfg, &policy);
        defer allocator.free(rendered);
        try testing.expect(std.mem.indexOf(u8, rendered, "**Available commands (") == null);
    }
}

test "DISABLE_PROMPT_CACHING empties the cache hints, which is how every provider loses its breakpoints" {
    // "Set to 1 to disable prompt caching for all models (takes precedence
    // over per-model settings)." Every adapter gates its `cache_control`
    // emission on `request.cache_hints.len > 0`, so an empty hint set here is
    // the switch -- for the Anthropic system/tools/messages breakpoints and
    // for every other provider at once.
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    // buildCacheHints' keys are arena-owned at every production call site.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // Unset: an ordinary run still gets its hints, so the assertion below is
    // about the switch and not about caching being broken outright.
    try testing.expect((try buildCacheHints(a, &cfg, cfg.default_model, "policy", &.{}, &.{}, &.{}, &.{})).len > 0);

    try env_mod.setOverride("DISABLE_PROMPT_CACHING", "1");
    try testing.expectEqual(
        @as(usize, 0),
        (try buildCacheHints(a, &cfg, cfg.default_model, "policy", &.{}, &.{}, &.{}, &.{})).len,
    );

    // It takes precedence over configuration rather than being a default that
    // configuration overrides: with caching already off in settings, a falsy
    // value does not switch it back on.
    try env_mod.setOverride("DISABLE_PROMPT_CACHING", "0");
    cfg.prompt_cache_hints_enabled = false;
    try testing.expectEqual(
        @as(usize, 0),
        (try buildCacheHints(a, &cfg, cfg.default_model, "policy", &.{}, &.{}, &.{}, &.{})).len,
    );
}

test "bench-r12: --exclude-dynamic-system-prompt-sections lifts the auto-memory region out of the system policy" {
    // "Move per-user context, such as the auto memory location, out of the
    // system prompt and into the first user message. Improves prompt-cache
    // reuse across different users and machines running the same task."
    //
    // The auto-memory region is the one part of the system prompt that spells
    // out a path under the running user's home, so it is what makes two users
    // running the same task send different -- and therefore unshareable --
    // cacheable system prefixes.
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `tmpDirPath` resolves a real path, so both directories have to exist.
    try tmp.dir.createDirPath(rt.io, "per-user-memory");
    try tmp.dir.createDirPath(rt.io, "repo");
    const mem_dir = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "per-user-memory");
    defer allocator.free(mem_dir);

    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    // Decisive tri-state so the gate does not depend on the ambient env.
    cfg.auto_memory_enabled = true;
    try cfg.setOwnedString(allocator, &cfg.auto_memory_directory, mem_dir);

    var policy = try policy_mod.Policy.init(allocator);
    defer policy.deinit();

    const cwd = try @import("test_helpers.zig").tmpDirPath(allocator, &tmp, "repo");
    defer allocator.free(cwd);

    // Without the flag the region rides in the system block, exactly as before.
    const included = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        cwd,
        "hello",
        "default",
        "",
        "",
        .execution,
        true,
        &.{},
    );
    defer allocator.free(included);
    try testing.expect(std.mem.indexOf(u8, included, "# auto memory") != null);
    try testing.expect(std.mem.indexOf(u8, included, mem_dir) != null);

    // With the flag the system block carries neither the section nor the path.
    cfg.exclude_dynamic_system_prompt_sections = true;
    const excluded = try renderDynamicSystemPolicy(
        allocator,
        &cfg,
        &policy,
        cwd,
        "hello",
        "default",
        "",
        "",
        .execution,
        true,
        &.{},
    );
    defer allocator.free(excluded);
    try testing.expect(std.mem.indexOf(u8, excluded, "# auto memory") == null);
    try testing.expect(std.mem.indexOf(u8, excluded, mem_dir) == null);
    // Everything else is untouched: the flag relocates one region, it is not
    // a switch for the rest of the session guidance.
    try testing.expect(std.mem.indexOf(u8, excluded, "Before you end a turn") != null);

    // And the region itself is still produced -- the flag moves it, it never
    // drops it, so a run with the flag still knows where to read and write
    // memory.
    const relocated = try renderPerUserMemoryContext(allocator, &cfg, cwd, "hello", true);
    defer allocator.free(relocated);
    try testing.expect(std.mem.indexOf(u8, relocated, "# auto memory") != null);
    try testing.expect(std.mem.indexOf(u8, relocated, mem_dir) != null);
    // The relocated bytes are the same bytes, so neither destination sees a
    // different memory policy from the other.
    const inline_start = std.mem.indexOf(u8, included, "# auto memory") orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, included[inline_start..], std.mem.trim(u8, relocated, "\n")) != null);
}

test "bench-r12: auto-memory off means no per-user context to relocate" {
    const allocator = testing.allocator;
    var cfg = try config_mod.Config.init(allocator);
    defer cfg.deinit(allocator);
    cfg.auto_memory_enabled = false;

    const rendered = try renderPerUserMemoryContext(allocator, &cfg, "/tmp/zcode-test", "hello", true);
    defer allocator.free(rendered);
    try testing.expectEqualStrings("", rendered);
}

test "DISABLE_PROMPT_CACHING_SONNET empties the hints on a Sonnet run only" {
    // "Set to 1 to disable prompt caching for the default Sonnet model." The
    // arm reads the same seam as the blanket switch, so a Sonnet turn loses
    // the system, messages and tools breakpoints together while an Opus turn
    // in the same environment keeps all three.
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // The pinned id is what `sonnet` resolves to, which is how an operator
    // points the alias at a deployment a gateway actually serves.
    try env_mod.setOverride("ANTHROPIC_DEFAULT_SONNET_MODEL", "claude-sonnet-4-5-20250929");
    try env_mod.setOverride("DISABLE_PROMPT_CACHING_SONNET", "1");

    try cfg.setOwnedString(testing.allocator, &cfg.default_model, "claude-sonnet-4-5-20250929");
    try testing.expectEqual(
        @as(usize, 0),
        (try buildCacheHints(a, &cfg, cfg.default_model, "policy", &.{}, &.{}, &.{}, &.{})).len,
    );

    try cfg.setOwnedString(testing.allocator, &cfg.default_model, "claude-opus-4-6");
    try testing.expect((try buildCacheHints(a, &cfg, cfg.default_model, "policy", &.{}, &.{}, &.{}, &.{})).len > 0);

    // The Opus arm is the one that covers that turn.
    try env_mod.setOverride("DISABLE_PROMPT_CACHING_OPUS", "1");
    try testing.expectEqual(
        @as(usize, 0),
        (try buildCacheHints(a, &cfg, cfg.default_model, "policy", &.{}, &.{}, &.{}, &.{})).len,
    );
}

test "the per-model caching arm is decided against the model on the wire, not the configured default" {
    // `cfg.default_model` is the model the session was CONFIGURED with and
    // nothing in a session writes back to it: `/model`, an `/agent`
    // activation, an SDK `setActiveModel`, a skill or subagent `model:`
    // override and a mid-turn fallback swap all move the runtime's
    // `active_model` alone. Judging the arms against the configured default
    // therefore consults the wrong family in both directions -- the Opus turn
    // an operator disabled keeps all three breakpoints (the upstream
    // rejection the knob exists to prevent), and an Opus turn nobody named
    // silently loses caching because the Sonnet arm is set.
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // Configured default is Sonnet; the turn in progress is going out on Opus
    // after a `/model opus`.
    try cfg.setOwnedString(testing.allocator, &cfg.default_model, "claude-sonnet-4-6");

    // The operator's gateway rejects `cache_control` on its Opus deployment.
    try env_mod.setOverride("DISABLE_PROMPT_CACHING_OPUS", "1");
    try testing.expectEqual(
        @as(usize, 0),
        (try buildCacheHints(a, &cfg, "claude-opus-4-6", "policy", &.{}, &.{}, &.{}, &.{})).len,
    );

    // And the other direction: the Sonnet arm must not reach a turn that is
    // not going out on Sonnet, however the session's default is spelled.
    env_mod.clearOverrides();
    try env_mod.setOverride("DISABLE_PROMPT_CACHING_SONNET", "1");
    try testing.expect(
        (try buildCacheHints(a, &cfg, "claude-opus-4-6", "policy", &.{}, &.{}, &.{}, &.{})).len > 0,
    );
    // The configured default still being Sonnet is what made this case look
    // disabled before; the Sonnet arm only fires on a Sonnet wire model.
    try testing.expectEqual(
        @as(usize, 0),
        (try buildCacheHints(a, &cfg, "claude-sonnet-4-6", "policy", &.{}, &.{}, &.{}, &.{})).len,
    );
}

test "the prefix cache hint is keyed by the wire model, so no prefix is claimed across two models" {
    // The prefix key names the model whose cached prefix it stands for. Keyed
    // by `cfg.default_model` it was the same string for a Sonnet turn and the
    // Opus turn after `/model opus`.
    var cfg = try config_mod.Config.init(testing.allocator);
    defer cfg.deinit(testing.allocator);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    try cfg.setOwnedString(testing.allocator, &cfg.default_model, "claude-sonnet-4-6");

    const on_sonnet = try buildCacheHints(a, &cfg, "claude-sonnet-4-6", "policy", &.{}, &.{}, &.{}, &.{});
    const on_opus = try buildCacheHints(a, &cfg, "claude-opus-4-6", "policy", &.{}, &.{}, &.{}, &.{});
    try testing.expect(on_sonnet.len > 0 and on_opus.len > 0);
    try testing.expect(!std.mem.eql(u8, on_sonnet[0].key, on_opus[0].key));
    try testing.expect(std.mem.indexOf(u8, on_opus[0].key, "claude-opus-4-6") != null);
}
