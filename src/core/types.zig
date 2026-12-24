const std = @import("std");
const common = @import("../providers/common.zig");
const wire_protocol = @import("wire_protocol.zig");
const gateway_hints = @import("gateway_hints.zig");

pub const StreamChunkCallback = common.StreamChunkCallback;

pub const RiskTier = enum {
    LOW,
    MEDIUM,
    HIGH,
    BLOCKED,
};

/// Who or what let a tool call run (or stopped it). The audit log records
/// this verbatim, so each distinct authority has its own state: a SIEM has to
/// be able to tell a person approving a HIGH-risk call from a run with every
/// prompt switched off.
pub const ApprovalState = enum {
    /// The permission mode or risk tier allowed it with nobody asked
    /// (a LOW-tier read, acceptEdits on an edit, the sandbox standing in
    /// for the prompt).
    auto_approved,
    /// A person answered the permission prompt (or the host's
    /// `--permission-prompt-tool` / SDK approver answered for one).
    user_approved,
    /// Covered by an "always allow" a person gave earlier in this session.
    session_approved,
    /// A settings / `--allowedTools` allow rule matched.
    rule_approved,
    /// A `PreToolUse` or `PermissionRequest` hook allowed it.
    hook_approved,
    /// `--auto-approve-high` (or an approved plan) allowed a call that
    /// would otherwise have prompted.
    flag_approved,
    /// Permission prompts were bypassed: `--dangerously-skip-permissions`
    /// (yolo) or `bypassPermissions` mode.
    bypass_approved,
    denied,
    blocked,
};

pub const ApprovalResponse = enum {
    approve,
    approve_always,
    deny,
};

/// Slim enum that prompt_helpers consumes to decide which
/// mode-specific system-prompt blocks to append. A thin
/// projection of cli/repl.SessionMode kept in types.zig so the
/// prompt layer doesn't have to import the REPL module.
pub const PromptMode = enum {
    execution,
    planning,
    brainstorm,
    review,
};

pub const ContextSource = enum {
    git_status,
    git_diff,
    repo_map,
    user_file,
    tool_result,
    session_memory,
    instruction,
};

pub const ContextBlock = struct {
    id: []const u8,
    source_type: ContextSource,
    priority: u8,
    token_estimate: usize,
    content: []const u8,
    freshness: i64,
};

pub const BudgetPlan = struct {
    model_ctx_window: usize,
    reserved_output: usize,
    reserved_reasoning: usize,
    input_budget: usize,
    compaction_thresholds: CompactionThresholds,

    pub const CompactionThresholds = struct {
        warn_percent: u8 = 50,
        compact_percent: u8 = 60,
        force_percent: u8 = 80,
    };

    pub fn init(model_ctx_window: usize, reserved_output: usize, reserved_reasoning: usize) BudgetPlan {
        const safe_reserved_output = @min(reserved_output, model_ctx_window);
        const remaining = model_ctx_window - safe_reserved_output;
        const safe_reserved_reasoning = @min(reserved_reasoning, remaining);
        const input_budget = model_ctx_window - safe_reserved_output - safe_reserved_reasoning;
        return .{
            .model_ctx_window = model_ctx_window,
            .reserved_output = safe_reserved_output,
            .reserved_reasoning = safe_reserved_reasoning,
            .input_budget = input_budget,
            .compaction_thresholds = .{},
        };
    }
};

/// Absolute-token buffer thresholds ported from the reference's
/// services/compact/autoCompact.ts. These coexist with
/// BudgetPlan.CompactionThresholds: the percentage bands gate the cheap
/// per-turn rule-based snapshot, while these absolute buffers gate the
/// expensive LLM summary at the compaction boundary and drive the
/// warning UI. See core/autocompact_threshold.zig for the math.
pub const MAX_OUTPUT_TOKENS_FOR_SUMMARY: usize = 20_000;
pub const AUTOCOMPACT_BUFFER_TOKENS: usize = 13_000;
pub const WARNING_THRESHOLD_BUFFER_TOKENS: usize = 20_000;
pub const ERROR_THRESHOLD_BUFFER_TOKENS: usize = 20_000;
pub const MANUAL_COMPACT_BUFFER_TOKENS: usize = 3_000;

/// Snapshot of the token-budget warning tiers for a given usage.
/// Mirrors the object returned by `calculateTokenWarningState`
/// (autoCompact.ts:93-145).
pub const TokenWarningState = struct {
    /// Percent of the active threshold still available, clamped to
    /// [0,100] and rounded to the nearest whole percent. Zero once
    /// usage meets or exceeds the threshold.
    percent_left: u8,
    is_above_warning: bool,
    is_above_error: bool,
    is_above_autocompact: bool,
    is_at_blocking_limit: bool,
};

/// What kicked off a compaction. "auto" is the in-turn auto-compaction control
/// action; "manual" is the explicit `/compact` REPL command. Mirrors the
/// reference's `trigger: 'auto' | 'manual'` carried by
/// `createCompactBoundaryMessage` (services/compact/compact.ts:598-611).
pub const CompactTrigger = enum {
    auto,
    manual,

    pub fn toString(self: CompactTrigger) []const u8 {
        return switch (self) {
            .auto => "auto",
            .manual => "manual",
        };
    }

    pub fn fromString(s: []const u8) ?CompactTrigger {
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "manual")) return .manual;
        return null;
    }
};

/// Structured compact-boundary marker (compaction-14). Replaces the bare
/// "Conversation compacted by control action." note with a record carrying the
/// trigger, the pre-compaction token total, the tools discovered before the
/// boundary, and the preserved-segment relink positions. It is serialized to a
/// stable, human-readable single line (see compaction.serializeCompactBoundary)
/// and appended as a `.system` turn so the transcript loader, `/context`
/// telemetry, and `--resume` can parse it back.
///
/// Divergence from the reference: zcode history turns are positional, not
/// UUID-keyed, so the preserved-segment relinks are turn indices (into the
/// surviving tail) rather than message UUIDs.
pub const CompactBoundary = struct {
    trigger: CompactTrigger,
    pre_compact_tokens: usize,
    discovered_tools: []const []const u8 = &.{},
    preserved_head: ?usize = null,
    preserved_anchor: ?usize = null,
    preserved_tail: ?usize = null,
};

pub const InstructionEntry = struct {
    source: []const u8,
    precedence: u8,
    truncated: bool,
    content: []const u8,
    scope_distance: u16 = 0,
    import_depth: u8 = 0,
    order: u32 = 0,
    /// Frontmatter `paths:`/`globs:` patterns this entry was gated on
    /// (with any trailing `/**` stripped). Empty for the common case
    /// of an unconditional instruction file. Owned by the same
    /// allocator that owns `source`/`content`; freed in
    /// instructions.freeEntries. Recorded so a future per-edit
    /// re-evaluation can re-apply the gate, and so tests can assert
    /// what was parsed.
    globs: []const []const u8 = &.{},
};

pub const HistoryRole = enum {
    user,
    assistant,
    system,
    tool,
};

pub const HistoryTurn = struct {
    role: HistoryRole,
    content: []const u8,
    timestamp: i64,
    /// Stable per-turn id (canonical UUID-v4). Persisted in the JSONL so
    /// rewind snapshots (sessions-01) and resume-consistency checks
    /// (sessions-08) can key off a message instead of a fragile array
    /// index. Defaults to "" so the many positional constructors
    /// (compaction, bundles, export, tests) keep compiling unchanged;
    /// only the append + load paths populate it. Legacy JSONL records
    /// written before this field existed load with uuid == "".
    uuid: []const u8 = "",
    /// Optional extended-thinking / reasoning text captured for this
    /// turn (ui-render-04). When present and owned by the live History,
    /// the transcript renders a collapsed `∴ Thinking <ctrl+o to expand>`
    /// line in normal view and the full dim Markdown block in transcript
    /// view. Defaults to null so every positional/literal constructor
    /// (compaction, bundles, export, tests, JSONL load) compiles
    /// unchanged; only the live assistant-append path populates it. Not
    /// persisted to JSONL -- it is a render-only artifact of the live
    /// session, so reload reconstructs turns with thinking == null.
    thinking: ?[]const u8 = null,
};

pub const ToolSchema = struct {
    name: []const u8,
    description: []const u8,
    json_schema: []const u8,
    usage_hint: []const u8 = "",
    /// Curated 3-10-word capability phrase scored above the description
    /// when ToolSearch ranks deferred tools by a keyword query (see
    /// Tool.ts:373-378 / ToolSearchTool.ts). Distinct from usage_hint
    /// (general invocation guidance shown in the schema): search_hint
    /// is a tight summary purpose-built for the scored keyword search.
    /// Defaults to empty so existing literals compile unchanged.
    search_hint: []const u8 = "",
    is_read_only: bool = false,
    is_destructive: bool = false,
    /// When true, this tool's full schema is NOT emitted to the model
    /// every turn -- only its name is surfaced via a deferred-tools
    /// system reminder. The model fetches the full schema on demand
    /// via ToolSearch. Mirrors Claude Code's `shouldDefer` flag
    /// (~/Downloads/claude-code-main/src/Tool.ts:442). Saves the per-
    /// turn input-token cost of long-tail tools (MCP family, Task
    /// family, Cron, niche specialists) without losing access to them.
    should_defer: bool = false,
    /// Per-tool artifact-persistence threshold in chars/bytes. When a
    /// tool's result exceeds this, the runtime persists it to a session
    /// artifact and keeps only a preview in history. 0 means "use the
    /// global cfg.tool_output_artifact_threshold_bytes". maxInt(usize)
    /// means "never artifact" (e.g. Read, so a Read result is never
    /// turned into an artifact file that would then have to be Read
    /// again). Grep caps tighter than the global default. Mirrors the
    /// reference's per-tool maxResultSizeChars (Tool.ts:457-466;
    /// GrepTool 20k, FileReadTool Infinity).
    max_result_size_chars: usize = 0,
    /// Declarative JSON Schema describing the SHAPE of this tool's
    /// structured result (NOT its input). Advertised so SDK/MCP
    /// consumers know the structured-content shape a tool returns
    /// (e.g. WebFetch -> {bytes, code, result, url}). Mirrors the
    /// reference's per-tool outputSchema (Tool.ts:400;
    /// WebFetchTool.ts:32-46). Empty for tools whose result is plain
    /// text with no stable structured shape. Defaults to empty so
    /// existing literals compile unchanged. Dup'd/freed in
    /// collectSchemas/freeSchemas with the same len>0 symmetry as
    /// usage_hint and search_hint.
    output_schema: []const u8 = "",
};

pub const CacheHint = struct {
    key: []const u8,
    ttl_seconds: u32,
};

/// One `modelOverrides` entry: an Anthropic model id and the provider-specific
/// id (a Bedrock inference-profile ARN, a Foundry deployment name, a Vertex
/// version) that should appear in its place on the wire. See
/// `core/model_overrides.zig` for the lookup and for why the substitution is a
/// wire-only concern. Both slices are borrowed from whoever owns the map --
/// `Config` for the configured one.
pub const ModelOverride = struct {
    model_id: []const u8,
    provider_model_id: []const u8,
};

pub const PreprocessorHints = struct {
    intent: []const u8,
    focus_directive: []const u8,
    context_scores: []const ContextScore,

    pub const ContextScore = struct {
        block_id: []const u8,
        relevance: u8,
    };
};

/// MCP server instructions attached to a prompt envelope. Populated
/// by the agent runtime from the MCP Client's handshake cache (see
/// pass 121) and surfaced to the model via the mcp-server reminder
/// block so MCP-authored guidance (e.g. "always pass a target to
/// nmap_scan") is visible during every turn.
pub const McpServerInstruction = struct {
    name: []const u8,
    text: []const u8,
};

pub const PromptEnvelope = struct {
    system_policy: []const u8,
    dynamic_policy: []const u8 = "",
    instruction_stack: []InstructionEntry,
    user_turn: []const u8,
    working_context: []const u8 = "",
    tool_schemas: []ToolSchema,
    history: []HistoryTurn,
    context_blocks: []ContextBlock,
    budget_plan: BudgetPlan,
    cache_hints: []CacheHint,
    preprocessor_intent: []const u8 = "",
    focus_directive: []const u8 = "",
    mcp_server_instructions: []const McpServerInstruction = &.{},
    /// The `mcp__<server>__<tool>` names this session keeps behind
    /// `ToolSearch`: "Tool search keeps MCP context usage low by deferring
    /// tool definitions until Claude needs them. Only tool names and server
    /// instructions load at session start." Their full schemas are NOT in
    /// `tool_schemas`; the MCP system-reminder block lists the names so the
    /// model knows what it can load, and `ToolSearch` resolves them against
    /// the live MCP client. Empty when tool search is off
    /// (`ENABLE_TOOL_SEARCH=false`) or no server has deferred tools.
    deferred_mcp_tool_names: []const []const u8 = &.{},
    /// Per-turn model-awareness skill listing (empty = none). Rendered as a
    /// <system-reminder name="zcode-skills"> section so the model discovers and
    /// invokes skills. See core/skills.renderModelListing.
    skills_listing: []const u8 = "",
    /// True when this turn is running non-interactively (`-p` / the SDK), so
    /// there is no prompt for the user to type into between turns. The
    /// sections that only make sense when there is -- the `/!` passthrough
    /// hint and the `/<skill-name>` routing rule -- are omitted from the
    /// system prompt then. `renderDynamicSystemPolicy` takes the same answer
    /// as its own `is_headless` argument; this field carries it to the
    /// sections `prompt_engine` renders directly.
    headless: bool = false,
    /// When true, omit the JSON response-contract section: the provider does
    /// native tool-calling, so telling the model to emit JSON is redundant and
    /// off-spec vs Claude Code (PRD #533). Set for native-capable providers.
    suppress_response_contract: bool = false,
    /// True when this turn's wire path puts the SAME `tool_schemas` on the
    /// request as a native tools array (`provider_caps.nativeToolsReliable`).
    ///
    /// The prose `[TOOLS]` registry in the user packet then carries tool NAMES
    /// only: the per-tool description, usage hint and `schema=` JSON are an
    /// exact, verbatim second copy of bytes the request already carries in its
    /// own `tools` field, so sending both spends roughly a quarter of every
    /// request on duplication the model gains nothing from. The names stay
    /// because the tool-protocol reminder tells the model to "use only tools
    /// listed in [TOOLS]" -- that sentence needs a list to point at.
    ///
    /// False for providers that get no native tools array (local/ollama
    /// without the override, and the unknown/mock providers), where the prose
    /// registry is the only schema the model ever sees.
    native_tools_advertised: bool = false,
    /// Per-user context relocated out of the system prompt by
    /// `--exclude-dynamic-system-prompt-sections` (empty = flag absent, so the
    /// sections render in the system block as usual).
    ///
    /// Documented: "Move per-user context, such as the auto memory location,
    /// out of the system prompt and into the first user message. Improves
    /// prompt-cache reuse across different users and machines running the same
    /// task." The auto-memory region names the running user's home directory,
    /// so leaving it in the system block makes the cacheable system prefix
    /// differ per user even when the task is identical. `prompt_engine`
    /// renders this as the packet's `[USER_CONTEXT]` block, above the user
    /// packet's static boundary so it is sent once per session rather than per
    /// round.
    per_user_context: []const u8 = "",
    /// cli-flags-10: `--system-prompt`/`--system-prompt-file`'s full-replacement
    /// text (empty = flag absent). When non-empty,
    /// `prompt_engine.renderSystemPromptPacket` returns this verbatim instead
    /// of assembling `system_policy`/`dynamic_policy`/the tool schemas/skills
    /// listing/etc -- mirroring Claude Code's own `--system-prompt`, which
    /// replaces the whole default system prompt rather than layering on top
    /// of it (contrast `--append-system-prompt`, which does layer on top and
    /// is unaffected by this field).
    system_prompt_override: []const u8 = "",
    /// The operator/session `--append-system-prompt` text (empty = none).
    ///
    /// It normally rides into the system block inside `dynamic_policy` (see
    /// `prompt_helpers.renderDynamicSystemPolicy`), which
    /// `system_prompt_override` skips wholesale -- so passing both flags
    /// silently dropped the appended text. The docs are explicit that they
    /// combine: "To replace the default prompt and still append your own
    /// text, pass --append-system-prompt ... together with --system-prompt"
    /// (code.claude.com/docs/en/cli-reference#system-prompt-flags). Carried
    /// as its own field so the replacement path can still honour it.
    system_prompt_append: []const u8 = "",
};

pub const PromptEnvelopeOwned = struct {
    envelope: PromptEnvelope,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *PromptEnvelopeOwned) void {
        self.arena.deinit();
    }
};

pub const ToolInvocationRecord = struct {
    tool_name: []const u8,
    args_hash: u64,
    risk_tier: RiskTier,
    approval_state: ApprovalState,
    start_ts: i64,
    end_ts: i64,
    exit_status: i32,
};

pub const SessionSnapshot = struct {
    facts: []const []const u8,
    decisions: []const []const u8,
    open_tasks: []const []const u8,
    file_focus: []const []const u8,
    recent_tool_outcomes: []const []const u8,
    handoff_summary: []const u8,
    pinned_facts: []const []const u8 = &.{},
    completed_tasks: []const []const u8 = &.{},
    /// Number of conversation turns present at the moment this snapshot
    /// was written (sessions-08). On resume, checkResumeConsistency
    /// compares the count of loaded turns against this reference number
    /// and warns on drift (e.g. a rewind dropped turns from memory but
    /// the on-disk JSONL still replays them). 0 means "no count was
    /// recorded" -- legacy snapshots written before this field existed,
    /// or replay snapshots that pass 0 through appendSnapshot; the
    /// consistency check treats 0 as "skip, no reference available".
    message_count_at_snapshot: usize = 0,
    /// What a touched file has activated at some point this session
    /// (skills-04 sticky activation). Once an entry is here it stays, so the
    /// thing it names keeps reaching the model even after the matching file
    /// leaves `file_focus` -- which it does quickly, that list being a 20-entry
    /// most-recent-first window. Persisted on the snapshot so activation
    /// survives compaction and resume. Defaults to empty for legacy/replay
    /// snapshots.
    ///
    /// Two kinds of entry, told apart by a trailing `:` (`core/skills.zig`
    /// `nestedRootMarker` owns the convention, and
    /// `computeActivatedConditionalSkills` is the only writer):
    ///
    ///   * the NAME of a conditional (`paths`-gated) skill whose globs matched;
    ///   * `"<dir>:"` for a nested `.claude/skills` root below the session root
    ///     that has loaded -- skills.md: "They load the first time Claude reads
    ///     or edits a file in that subdirectory and stay available for the rest
    ///     of the session."
    activated_conditional_skills: []const []const u8 = &.{},
};

pub const ModelInfo = struct {
    id: []const u8,
    provider: []const u8,
    context_window: usize,
    /// Did `context_window` come from a field the SERVER reported for
    /// this model (vLLM's `max_model_len`, llama.cpp's
    /// `context_length`), or is it the adapter's hardcoded fallback?
    ///
    /// Every adapter has to put *some* number here -- the Anthropic
    /// adapter writes 200_000 for every model it lists, the OpenAI one
    /// 128_000 -- and that guess must not be allowed to overwrite an
    /// operator's `model_context_window`, which is the one number they
    /// explicitly chose. Only a window the server actually stated is
    /// better information than the configuration, so only that one
    /// wins; see `repl_commands.appendCatalogModel`. Defaults to false,
    /// which is the safe direction: an adapter that says nothing is
    /// taken to be guessing.
    window_is_authoritative: bool = false,
};

/// The effort level a turn runs at. The documented `--effort` vocabulary is
/// `low`, `medium`, `high`, `xhigh`, `max` or `ultracode`, plus zcode's own
/// `auto` ("no opinion; the model's own default applies"), which is also what
/// the documented `CLAUDE_CODE_EFFORT_LEVEL=unset` spelling means.
///
/// Declaration order is NOT the dial: `ultracode` is the deepest-looking name
/// but asks for `xhigh` effort, so every ordering question goes through
/// `rank()` and every wire question through `wireName()`.
pub const ReasoningEffort = enum {
    auto,
    low,
    medium,
    high,
    xhigh,
    max,
    ultracode,

    pub fn fromString(value: []const u8) ?ReasoningEffort {
        if (std.ascii.eqlIgnoreCase(value, "auto") or std.ascii.eqlIgnoreCase(value, "unset")) return .auto;
        if (std.ascii.eqlIgnoreCase(value, "low")) return .low;
        if (std.ascii.eqlIgnoreCase(value, "medium") or std.ascii.eqlIgnoreCase(value, "med")) return .medium;
        if (std.ascii.eqlIgnoreCase(value, "high")) return .high;
        if (std.ascii.eqlIgnoreCase(value, "xhigh") or std.ascii.eqlIgnoreCase(value, "x-high")) return .xhigh;
        if (std.ascii.eqlIgnoreCase(value, "max") or std.ascii.eqlIgnoreCase(value, "maximum")) return .max;
        if (std.ascii.eqlIgnoreCase(value, "ultracode")) return .ultracode;
        return null;
    }

    pub fn toString(self: ReasoningEffort) []const u8 {
        return switch (self) {
            .auto => "auto",
            .low => "low",
            .medium => "medium",
            .high => "high",
            .xhigh => "xhigh",
            .max => "max",
            .ultracode => "ultracode",
        };
    }

    pub fn description(self: ReasoningEffort) []const u8 {
        return switch (self) {
            .auto => "let the provider pick the default for this model",
            .low => "fastest, cheapest; minimal reasoning",
            .medium => "balanced reasoning budget for most tasks",
            .high => "more reasoning, slower, better on hard problems",
            .xhigh => "deeper reasoning at higher token spend",
            .max => "maximum reasoning (Opus-class models only)",
            .ultracode => "xhigh reasoning with ultracode turned on",
        };
    }

    /// Where this level sits on the dial, for the `maxEffortLevel` cap and for
    /// the per-model level sets in `core/effort_level.zig`. `auto` is not a
    /// position on it -- it means "no opinion" -- so it has no rank.
    ///
    /// `ultracode` shares `xhigh`'s rank on purpose: the flag is documented as
    /// requesting "`xhigh` effort with ultracode turned on", so it spends the
    /// same reasoning and a cap at `xhigh` has nothing to lower.
    pub fn rank(self: ReasoningEffort) ?u8 {
        return switch (self) {
            .auto => null,
            .low => 1,
            .medium => 2,
            .high => 3,
            .xhigh, .ultracode => 4,
            .max => 5,
        };
    }

    /// The value this level writes to the request's `output_config.effort`, or
    /// null when the request carries no effort parameter at all. `auto` sends
    /// nothing (the model's own default stands) and `ultracode` sends `xhigh`,
    /// which is the effort it asks for -- the "ultracode" half is a local
    /// workflow switch, not a level the API knows.
    pub fn wireName(self: ReasoningEffort) ?[]const u8 {
        return switch (self) {
            .auto => null,
            .ultracode => "xhigh",
            else => self.toString(),
        };
    }

    /// Unicode circle glyph representing the effort level. Mirrors the
    /// EFFORT_LOW/MEDIUM/HIGH/MAX constants in Claude Code's
    /// src/constants/figures.ts: empty ring for low, half-fill for
    /// medium, full disc for high, bullseye for max. auto gets a
    /// dashed-circle hint so the user can tell it apart from an
    /// explicit choice at a glance. `xhigh` sits between high and max on the
    /// same dial, and `ultracode` is off it (it is `xhigh` plus a workflow
    /// switch), so those two carry glyphs of zcode's own choosing.
    pub fn glyph(self: ReasoningEffort) []const u8 {
        return switch (self) {
            .auto => "\xe2\x97\x8c", // ◌ dotted circle
            .low => "\xe2\x97\x8b", // ○ white circle
            .medium => "\xe2\x97\x90", // ◐ left half black
            .high => "\xe2\x97\x8f", // ● black circle
            .xhigh => "\xe2\x97\x8e", // ◎ bullseye
            .max => "\xe2\x97\x89", // ◉ fisheye
            .ultracode => "\xe2\x9c\xb3", // ✳ eight-spoked asterisk
        };
    }
};

/// Fallback sampling temperature for a `ModelRequest` that names none.
///
/// Kept at the historical value so the internal single-shot callers that rely
/// on the struct default are unchanged. It is deliberately NOT raised on
/// evidence this thin: the live replay that prompted bench-r20 measured 3/5
/// correct at 0.2 against 2/3 at 0.6 on the same body, which separates
/// nothing. What changed is that the agent loop no longer reaches this value
/// by omission -- see `ModelRequest.temperature`.
pub const default_temperature: f32 = 0.2;

pub const ModelRequest = struct {
    model: []const u8,
    system_prompt: []const u8 = "",
    prompt: []const u8,
    max_output_tokens: usize,
    /// Sampling temperature. The default suits the deterministic internal
    /// callers that leave it alone -- compaction, the preprocessor, the
    /// tool-use summarizer, session titles -- and NOT the agent loop.
    ///
    /// bench-r20: the agent loop used to leave it alone too, so every main
    /// model call went out at 0.2 by accident rather than by decision, and no
    /// setting could change it. The loop now resolves it explicitly through
    /// `core/model_tuning.effectiveTemperature`, which is also where a
    /// per-model pin and the operator's `ZCODE_TEMPERATURE` are applied. A
    /// caller that wants the agent loop's temperature must go through that
    /// resolver; this field default is only the floor it falls back to.
    temperature: f32 = default_temperature,
    /// Optional context-window size to pass to the provider. Currently
    /// only the local (Ollama) adapter emits this as `num_ctx`; other
    /// providers fall back to their own defaults. 0 = omit (use the
    /// provider's default).
    context_window: usize = 0,
    cache_hints: []const CacheHint = &.{},
    tool_schemas: []const ToolSchema = &.{},
    /// Optional per-request reasoning effort override. `.auto` lets the
    /// provider adapter fall through to whatever the model's default is
    /// (or omit the field entirely). Anything else is threaded into the
    /// provider-specific request payload -- OpenAI o-series uses
    /// `reasoning_effort`, Anthropic uses extended_thinking budget bands.
    reasoning_effort: ReasoningEffort = .auto,
    /// The `maxEffortLevel` cap in force for this session, or null for no cap.
    ///
    /// It travels beside the level instead of being folded INTO it because
    /// the two are read by different knobs: "Claude Code applies the cap
    /// itself before each request", so the cap binds the effort parameter the
    /// request carries -- but `.auto` means "send no level", and lowering a
    /// level nobody asked for would turn a cap into an opt-IN to extended
    /// thinking (the band budgets 0 for `.auto` and 2048 for `.low`). So the
    /// session level stays what the user chose and the provider resolves the
    /// two together; see `core/effort_level.zig`'s `resolveWireEffort`.
    effort_cap: ?ReasoningEffort = null,
    /// Structured conversation history. Providers that support native
    /// multi-turn messages (OpenAI, Anthropic, Gemini) can use this to
    /// build proper role-alternating message arrays instead of relying
    /// on the flat text in `prompt`. The `prompt` field still contains
    /// the full conversation for providers that prefer text format.
    /// Empty by default for backwards compatibility.
    history: []const HistoryTurn = &.{},
    /// Optional tool-invocation constraint. When null (the default) the
    /// provider decides whether to call a tool. When non-null:
    ///   - "auto"  -- model may call any tool, may skip (provider default)
    ///   - "any"   -- model MUST call some tool this turn
    ///   - "none"  -- model MUST NOT call a tool this turn
    ///   - "<name>" -- model MUST call the tool named <name>
    /// Each provider adapter maps this to its own shape (OpenAI
    /// `tool_choice`, Anthropic `tool_choice`). Unsupported providers
    /// silently ignore the field.
    tool_choice: ?[]const u8 = null,
    /// Optional JSON schema the response body must conform to. When
    /// non-null, providers that support structured output constrain
    /// generation to valid JSON matching the schema. The string MUST
    /// be a valid JSON object literal (not quoted) -- it is embedded
    /// verbatim into the request body. OpenAI-style providers emit
    /// `response_format: {type:"json_schema", json_schema:{schema:<this>}}`.
    /// Providers without native support silently ignore the field;
    /// callers can still validate the returned JSON themselves.
    response_schema: ?[]const u8 = null,
    /// Optional human-readable name for the response_schema. Only used
    /// by providers that demand one (OpenAI requires a name on the
    /// json_schema object). Defaults to "zcode_response".
    response_schema_name: []const u8 = "zcode_response",
    /// Optional session correlation id. When non-empty, the provider
    /// adapter injects it as `X-Zcode-Session-Id` (zcode-namespaced analog
    /// of the reference's `X-Claude-Code-Session-Id`). Borrowed from the
    /// runtime's `session_id`; the adapter does not own it.
    session_id: []const u8 = "",
    /// Optional per-request correlation id. When non-empty, the provider
    /// adapter injects it as `x-client-request-id` (analog of the
    /// reference's per-request UUID header). Generated fresh per call.
    request_id: []const u8 = "",
    /// Optional caller-supplied custom request headers (from
    /// `ZCODE_CUSTOM_HEADERS`). Each entry is a fully-formed `Name: Value`
    /// header line. The provider adapter appends them to the curl header
    /// array verbatim. Empty by default. Borrowed; the adapter does not own.
    custom_headers: []const []const u8 = &.{},
    /// What kind of request this is, for the `x-claude-code-request-class`
    /// gateway hint header: a turn of the main conversation, a subagent's
    /// turn, the summarisation that compacts a conversation, or a side request
    /// (session titles, classifiers, summaries).
    ///
    /// It cannot be derived here. A subagent turn and a main-loop turn are the
    /// same shape on the wire, so the only layer that knows which this is is
    /// the one that owns the conversation -- which is why the field travels on
    /// the request instead of being guessed at by the adapter.
    ///
    /// `auxiliary` is the default because it is the truthful answer for the
    /// many one-shot internal callers that build a `ModelRequest` for a side
    /// errand and never think about routing; the two callers whose requests
    /// are something else -- the agent loop (`main`, or `subagent` below the
    /// root runtime) and `core/compaction.zig` -- say so. Whether the header
    /// is emitted at all is a
    /// separate, endpoint-dependent decision the provider adapter makes --
    /// see `core/gateway_hints.zig`.
    request_class: gateway_hints.RequestClass = .auxiliary,
    /// Optional native Anthropic context-management edits config. When
    /// non-null, the Anthropic adapter embeds it verbatim into the request
    /// body as the `context_management` field so the server clears old
    /// tool results / thinking blocks instead of zcode mutating history
    /// locally. The string MUST be a valid JSON object literal (not
    /// quoted) -- it is embedded verbatim, same contract as
    /// `response_schema` above. Built by `core/context_management.zig`
    /// (opt-in via env). Default null = omit the field entirely.
    /// Providers other than Anthropic ignore it. Borrowed; the adapter
    /// does not own.
    context_management: ?[]const u8 = null,
    /// The Messages-API conversation for this request: a real multi-message
    /// array whose assistant messages carry `tool_use` blocks (with the ids
    /// the model itself minted) and whose user messages carry the matching
    /// `tool_result` blocks. Built by `core/wire_turn.zig` over the rounds of
    /// one turn.
    ///
    /// When this is non-empty it REPLACES `prompt` as the message array: a
    /// provider that understands it must not also send the flattened `prompt`,
    /// or every tool call would be reported twice (once structurally, once as
    /// replayed text). `prompt` stays populated for providers that have no
    /// multi-message path and for the cache-boundary arithmetic, so leaving
    /// this field empty keeps the old single-user-message behaviour exactly.
    /// Borrowed; the adapter does not own it.
    wire_messages: []const wire_protocol.Message = &.{},
    /// The `cache_control.ttl` every prompt-cache breakpoint on this request
    /// asks for: `"1h"`, or `""` to omit the field and take the API's own
    /// five-minute default. Already resolved -- `core/prompt_cache_ttl.zig`
    /// owns the `FORCE_PROMPT_CACHING_5M` / `CLAUDE_CODE_PROMPT_CACHE_TTL` /
    /// `promptCacheTtl` / `ENABLE_PROMPT_CACHING_1H` chain, so an adapter only
    /// has to write what it is handed. Meaningless without `cache_hints`,
    /// since a request with no breakpoint has no lifetime to choose.
    prompt_cache_ttl: []const u8 = "",
    /// Set when the caller has ALREADY resolved `prompt_cache_ttl` and the
    /// shared wiring funnel in `agent_history.callModel` must leave it alone.
    ///
    /// That funnel applies the conversation-wide chain to every request that
    /// passes through it, which is right for the main loop and for a subagent
    /// the operator has no separate opinion about. It is wrong for the one
    /// caller that does have a separate opinion:
    /// `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL` ("the prompt cache TTL for
    /// requests outside the main conversation") is decided in
    /// `AgentRuntime.callModel`, where `depth` distinguishes a nested request
    /// from a main-loop one -- a distinction the funnel itself does not have.
    ///
    /// A bare "overwrite only when empty" rule cannot carry it: the empty
    /// string is how the five-minute lifetime is spelled on the wire, so an
    /// explicit subagent `5m` would be indistinguishable from "unset" and the
    /// conversation's `1h` would overwrite it.
    prompt_cache_ttl_decided: bool = false,
    /// The `modelOverrides` map: the provider-specific id to send in place of
    /// an Anthropic model id. Applied by the adapter to the `model` field only
    /// (see `core/model_overrides.zig`); `model` above keeps the Anthropic
    /// spelling the rest of the CLI reasons about. Borrowed from `Config`.
    model_overrides: []const ModelOverride = &.{},
};

pub const ModelResponse = struct {
    raw: []const u8,
    text: []const u8,
    usage_input_tokens: usize,
    usage_output_tokens: usize,
    /// Anthropic prompt-cache accounting, straight off the response's `usage`
    /// object (`cache_read_input_tokens` / `cache_creation_input_tokens`).
    /// `usage_input_tokens` EXCLUDES both, and they bill at different rates
    /// (0.1x for a read, 1.25x for a write), so cost tracking that ignores them
    /// understates a long cached session by the entire cache-write premium.
    /// Zero for providers that report no cache usage.
    usage_cache_read_tokens: usize = 0,
    usage_cache_creation_tokens: usize = 0,
    /// JSON string of native tool_calls from the API response (OpenAI format).
    /// Empty string if the model returned no native tool calls.
    tool_calls_json: []const u8 = "",
    /// True if the response was truncated due to hitting the max_output_tokens limit
    /// (API returned finish_reason: "length").
    truncated: bool = false,
    /// Concatenated `reasoning_content` chunks/fields from the API
    /// (kimi-k2.6, DeepSeek-R1, Qwen3-thinking). Lets the agent loop
    /// distinguish "model returned literally nothing" (auto-retry safe)
    /// from "model reasoned but produced no content" (don't auto-retry,
    /// surface a clearer message). Owned by the caller; empty = "".
    reasoning_text: []const u8 = "",
    /// The provider's opaque attestation for `reasoning_text`, when the
    /// response carried one (Anthropic's thinking-block `signature`). The
    /// Messages API requires a thinking block to be echoed back "complete and
    /// unmodified" alongside the tool_result for the same assistant turn, so
    /// the signature has to survive the round trip rather than be regenerated.
    /// Owned by the caller alongside `reasoning_text`; empty = "".
    reasoning_signature: []const u8 = "",

    /// Free the reasoning pair. `reasoning_text` and `reasoning_signature` are
    /// handed over together by the provider and must be released together --
    /// freeing only the text leaks the signature, which is why this is one
    /// call rather than two the caller has to remember.
    pub fn freeReasoning(self: ModelResponse, allocator: std.mem.Allocator) void {
        if (self.reasoning_text.len > 0) allocator.free(self.reasoning_text);
        if (self.reasoning_signature.len > 0) allocator.free(self.reasoning_signature);
    }
};

/// How a credential is presented to the provider. Anthropic accepts either an
/// API key in `x-api-key` or an OAuth/gateway bearer token in `Authorization`;
/// which one is correct depends on where the credential came from, not on the
/// provider, so it travels with the credential.
pub const AuthScheme = enum {
    /// `x-api-key: <key>` (Anthropic) or whatever the adapter's native key
    /// header is. The default for every provider.
    api_key,
    /// `Authorization: Bearer <token>`. Set when the credential is a
    /// short-lived token from ANTHROPIC_AUTH_TOKEN or a gateway.
    bearer,
};

pub const ProviderConfig = struct {
    name: []const u8,
    api_key: ?[]const u8,
    base_url: ?[]const u8,
    timeout_ms: u32 = 60_000,
    /// A deadline for the MODEL LISTING alone, when the caller needs one
    /// shorter than `timeout_ms`. Null -- the normal case -- means a listing
    /// shares the generation timeout.
    ///
    /// It exists because the two self-hosted adapters floor `timeout_ms` at
    /// 600_000 ms (a local model loads weights on the first request, and
    /// generates on hardware nobody sized for latency), and that floor is
    /// wrong for a `/v1/models` GET: it loads nothing. A user-initiated
    /// listing -- `/model`, `zcode models` -- may still wait as long as a
    /// turn, so only a caller that runs BEFORE the user asks for anything
    /// sets this. Today that is the startup context-window probe
    /// (`core/context_window.zig`, `PROBE_TIMEOUT_MS`).
    list_models_timeout_ms: ?u32 = null,
    retry_count: u8 = 2,
    auth_scheme: AuthScheme = .api_key,
};

pub const ProviderAdapter = struct {
    name: []const u8,
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        deinit: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) void,
        listModels: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]ModelInfo,
        send: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ModelRequest) anyerror!ModelResponse,
        stream: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ModelRequest) anyerror![]const u8,
        healthcheck: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!void,
        stream_live: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ModelRequest, chunk_cb: ?StreamChunkCallback) anyerror![]const u8 = null,
    };

    pub fn deinit(self: *ProviderAdapter, allocator: std.mem.Allocator) void {
        self.vtable.deinit(self.ctx, allocator);
    }

    pub fn listModels(self: *ProviderAdapter, allocator: std.mem.Allocator) ![]ModelInfo {
        return self.vtable.listModels(self.ctx, allocator);
    }

    pub fn send(self: *ProviderAdapter, allocator: std.mem.Allocator, request: ModelRequest) !ModelResponse {
        return self.vtable.send(self.ctx, allocator, request);
    }

    pub fn stream(self: *ProviderAdapter, allocator: std.mem.Allocator, request: ModelRequest) ![]const u8 {
        return self.vtable.stream(self.ctx, allocator, request);
    }

    pub fn healthcheck(self: *ProviderAdapter, allocator: std.mem.Allocator) !void {
        return self.vtable.healthcheck(self.ctx, allocator);
    }

    pub fn streamLive(self: *ProviderAdapter, allocator: std.mem.Allocator, request: ModelRequest, chunk_cb: ?StreamChunkCallback) ![]const u8 {
        if (self.vtable.stream_live) |f| return f(self.ctx, allocator, request, chunk_cb);
        return self.vtable.stream(self.ctx, allocator, request);
    }
};

pub fn estimateTokens(text: []const u8) usize {
    if (text.len == 0) return 0;
    return @max(1, text.len / 4);
}

pub fn riskTierToString(tier: RiskTier) []const u8 {
    return switch (tier) {
        .LOW => "LOW",
        .MEDIUM => "MEDIUM",
        .HIGH => "HIGH",
        .BLOCKED => "BLOCKED",
    };
}

pub fn roleToString(role: HistoryRole) []const u8 {
    return switch (role) {
        .user => "user",
        .assistant => "assistant",
        .system => "system",
        .tool => "tool",
    };
}

const testing = std.testing;
test "BudgetPlan.init computes budget" {
    const plan = BudgetPlan.init(100_000, 10_000, 5_000);
    try testing.expectEqual(@as(usize, 85_000), plan.input_budget);
}
test "estimateTokens basic" {
    try testing.expectEqual(@as(usize, 0), estimateTokens(""));
    try testing.expectEqual(@as(usize, 1), estimateTokens("hi"));
}
test "riskTierToString" {
    try testing.expectEqualStrings("LOW", riskTierToString(.LOW));
}
test "roleToString" {
    try testing.expectEqualStrings("user", roleToString(.user));
}
test "ReasoningEffort.fromString parses canonical names" {
    try testing.expectEqual(@as(?ReasoningEffort, .auto), ReasoningEffort.fromString("auto"));
    try testing.expectEqual(@as(?ReasoningEffort, .auto), ReasoningEffort.fromString("unset"));
    try testing.expectEqual(@as(?ReasoningEffort, .low), ReasoningEffort.fromString("LOW"));
    try testing.expectEqual(@as(?ReasoningEffort, .medium), ReasoningEffort.fromString("medium"));
    try testing.expectEqual(@as(?ReasoningEffort, .medium), ReasoningEffort.fromString("Med"));
    try testing.expectEqual(@as(?ReasoningEffort, .high), ReasoningEffort.fromString("High"));
    try testing.expectEqual(@as(?ReasoningEffort, .max), ReasoningEffort.fromString("MAX"));
    try testing.expectEqual(@as(?ReasoningEffort, null), ReasoningEffort.fromString("bogus"));
}
test "ReasoningEffort.toString round-trips" {
    try testing.expectEqualStrings("low", ReasoningEffort.toString(.low));
    try testing.expectEqualStrings("max", ReasoningEffort.toString(.max));
}
