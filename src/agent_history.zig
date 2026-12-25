const std = @import("std");
const std_io = @import("core/std_io.zig");
const rt = @import("zcode_runtime");
const clock = @import("core/clock.zig");
const rng = @import("core/rng.zig");
const uuid = @import("core/uuid.zig");
const retry_after = @import("core/retry_after.zig");
const backoff = @import("core/backoff.zig");
const fallback_model = @import("core/fallback_model.zig");
const wire_limits = @import("core/wire_limits.zig");
const prompt_cache_ttl = @import("core/prompt_cache_ttl.zig");
const env_budgets = @import("core/env_budgets.zig");
const reactive_compaction = @import("core/reactive_compaction.zig");
const wire_protocol = @import("core/wire_protocol.zig");
const max_tokens_overflow = @import("core/max_tokens_overflow.zig");
const thinking_probe = @import("core/thinking_probe.zig");
const env_mod = @import("core/env.zig");

const types = @import("core/types.zig");
const config_mod = @import("core/config.zig");
const logger_mod = @import("core/logger.zig");
const compaction = @import("core/compaction.zig");
const keep_window_compact = @import("core/keep_window_compact.zig");
const tokenizer = @import("core/tokenizer.zig");
const cost_mod = @import("core/cost.zig");
const providers = @import("providers/mod.zig");
const common = @import("providers/common.zig");
const session_store = @import("session/store.zig");
const repl = @import("cli/repl.zig");
const mcp_client = @import("mcp/client.zig");

const agent_runtime = @import("agent_runtime.zig");
const model_allowlist = @import("core/model_allowlist.zig");

// --- Snapshot helpers ---

pub fn allocEmptySnapshot(allocator: std.mem.Allocator) !types.SessionSnapshot {
    // Stage each field into a local with its own errdefer so a mid-sequence
    // OOM unwinds everything allocated so far. Previously a failure in any
    // slot after the first leaked every prior zero-length slice. Matches the
    // same fix that `cloneSnapshot` already uses below.
    const facts = try allocator.alloc([]const u8, 0);
    errdefer allocator.free(facts);
    const decisions = try allocator.alloc([]const u8, 0);
    errdefer allocator.free(decisions);
    const open_tasks = try allocator.alloc([]const u8, 0);
    errdefer allocator.free(open_tasks);
    const file_focus = try allocator.alloc([]const u8, 0);
    errdefer allocator.free(file_focus);
    const recent_tool_outcomes = try allocator.alloc([]const u8, 0);
    errdefer allocator.free(recent_tool_outcomes);
    const handoff_summary = try allocator.dupe(u8, "");
    errdefer allocator.free(handoff_summary);
    const pinned_facts = try allocator.alloc([]const u8, 0);
    errdefer allocator.free(pinned_facts);
    const completed_tasks = try allocator.alloc([]const u8, 0);
    errdefer allocator.free(completed_tasks);
    const activated_conditional_skills = try allocator.alloc([]const u8, 0);
    return .{
        .facts = facts,
        .decisions = decisions,
        .open_tasks = open_tasks,
        .file_focus = file_focus,
        .recent_tool_outcomes = recent_tool_outcomes,
        .handoff_summary = handoff_summary,
        .pinned_facts = pinned_facts,
        .completed_tasks = completed_tasks,
        .activated_conditional_skills = activated_conditional_skills,
    };
}

pub fn cloneSnapshot(allocator: std.mem.Allocator, src: *const types.SessionSnapshot) !types.SessionSnapshot {
    // Stage each field into a local with its own errdefer so a failure
    // partway through unwinds everything allocated so far. Previously a
    // mid-sequence OOM in, say, `decisions` would leak the already-
    // cloned `facts` slice (and every string in it). Compounded across
    // fields, a large snapshot could leak kilobytes per failed clone.
    const facts = try cloneSlice(allocator, src.facts);
    errdefer freeStringSlice(allocator, facts);
    const decisions = try cloneSlice(allocator, src.decisions);
    errdefer freeStringSlice(allocator, decisions);
    const open_tasks = try cloneSlice(allocator, src.open_tasks);
    errdefer freeStringSlice(allocator, open_tasks);
    const file_focus = try cloneSlice(allocator, src.file_focus);
    errdefer freeStringSlice(allocator, file_focus);
    const recent_tool_outcomes = try cloneSlice(allocator, src.recent_tool_outcomes);
    errdefer freeStringSlice(allocator, recent_tool_outcomes);
    const handoff_summary = try allocator.dupe(u8, src.handoff_summary);
    errdefer allocator.free(handoff_summary);
    const pinned_facts = try cloneSlice(allocator, src.pinned_facts);
    errdefer freeStringSlice(allocator, pinned_facts);
    const completed_tasks = try cloneSlice(allocator, src.completed_tasks);
    errdefer freeStringSlice(allocator, completed_tasks);
    const activated_conditional_skills = try cloneSlice(allocator, src.activated_conditional_skills);
    return .{
        .facts = facts,
        .decisions = decisions,
        .open_tasks = open_tasks,
        .file_focus = file_focus,
        .recent_tool_outcomes = recent_tool_outcomes,
        .handoff_summary = handoff_summary,
        .pinned_facts = pinned_facts,
        .completed_tasks = completed_tasks,
        .activated_conditional_skills = activated_conditional_skills,
    };
}

const freeStringSlice = @import("core/parse_helpers.zig").freeStringSlice;

const cloneSlice = @import("core/parse_helpers.zig").cloneStringSlice;

pub fn freeSnapshot(allocator: std.mem.Allocator, snapshot: types.SessionSnapshot) void {
    for (snapshot.facts) |v| allocator.free(v);
    for (snapshot.decisions) |v| allocator.free(v);
    for (snapshot.open_tasks) |v| allocator.free(v);
    for (snapshot.file_focus) |v| allocator.free(v);
    for (snapshot.recent_tool_outcomes) |v| allocator.free(v);
    for (snapshot.pinned_facts) |v| allocator.free(v);
    for (snapshot.completed_tasks) |v| allocator.free(v);
    for (snapshot.activated_conditional_skills) |v| allocator.free(v);

    allocator.free(snapshot.facts);
    allocator.free(snapshot.decisions);
    allocator.free(snapshot.open_tasks);
    allocator.free(snapshot.file_focus);
    allocator.free(snapshot.recent_tool_outcomes);
    allocator.free(snapshot.handoff_summary);
    allocator.free(snapshot.pinned_facts);
    allocator.free(snapshot.completed_tasks);
    allocator.free(snapshot.activated_conditional_skills);
}

// --- History management ---

/// The live conversation history: an ordered list of turns whose `content`
/// strings are owned by this module and freed exactly once. Callers read
/// through `view`/`at`/`len` and mutate only through the methods below, so
/// the in-memory/disk relationship and the content lifecycle live in one
/// place instead of being re-implemented at every call site.
///
/// Persistence model: the session store is append-only JSONL. `append`
/// persists each turn (disk-before-memory); the in-memory-only mutations
/// (`clearInMemory`, `truncateFrom`, `replaceWith`) deliberately leave the
/// on-disk session untouched -- reload reconciles via the snapshot. This
/// matches the documented semantics of /clear, /rewind, and /resume.
pub const History = struct {
    allocator: std.mem.Allocator,
    turns: std.array_list.Managed(types.HistoryTurn),
    store: *session_store.Store,

    pub fn init(allocator: std.mem.Allocator, store: *session_store.Store) History {
        return .{
            .allocator = allocator,
            .turns = std.array_list.Managed(types.HistoryTurn).init(allocator),
            .store = store,
        };
    }

    /// Free every owned slice on a turn. Single freeing path so the
    /// optional `thinking` slice (ui-render-04) cannot be freed in one
    /// destruction site and forgotten in another. Always matched with a
    /// dupe at the corresponding construction site.
    fn freeTurn(self: *History, turn: types.HistoryTurn) void {
        self.allocator.free(turn.content);
        self.allocator.free(@constCast(turn.uuid));
        if (turn.thinking) |t| self.allocator.free(t);
    }

    pub fn deinit(self: *History) void {
        for (self.turns.items) |turn| {
            self.freeTurn(turn);
        }
        self.turns.deinit();
    }

    pub fn len(self: *const History) usize {
        return self.turns.items.len;
    }

    pub fn at(self: *const History, index: usize) types.HistoryTurn {
        return self.turns.items[index];
    }

    /// Read-only view of every turn. The returned slice and its `content`
    /// strings are owned by the History -- callers must not free or retain
    /// them past the next mutation.
    pub fn view(self: *const History) []const types.HistoryTurn {
        return self.turns.items;
    }

    /// Append a turn. All-or-nothing: if the disk-persist step fails we must
    /// not leave the in-memory history with a turn the store doesn't know
    /// about, nor leak the duped content.
    ///
    /// Order:
    ///  1. Reserve capacity so the final commit is infallible
    ///  2. Mint a uuid + dupe the content/uuid, guarded with errdefer
    ///  3. Persist to disk (can fail), sharing the same uuid so the
    ///     in-memory turn and the on-disk record agree
    ///  4. Commit in memory via infallible appendAssumeCapacity
    pub fn append(
        self: *History,
        session_id: []const u8,
        role: types.HistoryRole,
        content: []const u8,
    ) !void {
        try self.turns.ensureUnusedCapacity(1);
        const owned_content = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(owned_content);
        // Mint the turn uuid once and share it with the on-disk record so
        // a reloaded turn carries the same id the live turn had.
        const owned_uuid = try uuid.allocV4(self.allocator);
        errdefer self.allocator.free(owned_uuid);
        try self.store.appendTurn(session_id, role, content, owned_uuid);
        self.turns.appendAssumeCapacity(.{
            .role = role,
            .content = owned_content,
            .timestamp = clock.nowSeconds(),
            .uuid = owned_uuid,
        });
    }

    /// Append a turn carrying optional extended-thinking text
    /// (ui-render-04). Identical to `append` except the `thinking`
    /// slice is duped into the History allocator and owned by the turn
    /// (freed exactly once via `freeTurn`). The thinking text is NOT
    /// persisted to the JSONL store -- it is a live-session render
    /// artifact only, so the on-disk record matches `append`'s shape.
    /// Pass `null` (or empty) to behave exactly like `append`.
    pub fn appendWithThinking(
        self: *History,
        session_id: []const u8,
        role: types.HistoryRole,
        content: []const u8,
        thinking: ?[]const u8,
    ) !void {
        try self.turns.ensureUnusedCapacity(1);
        const owned_content = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(owned_content);
        const owned_uuid = try uuid.allocV4(self.allocator);
        errdefer self.allocator.free(owned_uuid);
        // Dupe thinking only when non-empty; an empty reasoning string
        // is stored as null so the renderer's "has thinking" check is a
        // simple optional test.
        const owned_thinking: ?[]const u8 = if (thinking) |t|
            (if (t.len > 0) try self.allocator.dupe(u8, t) else null)
        else
            null;
        errdefer if (owned_thinking) |t| self.allocator.free(t);
        try self.store.appendTurn(session_id, role, content, owned_uuid);
        self.turns.appendAssumeCapacity(.{
            .role = role,
            .content = owned_content,
            .timestamp = clock.nowSeconds(),
            .uuid = owned_uuid,
            .thinking = owned_thinking,
        });
    }

    /// Drop every in-memory turn, freeing owned content. The on-disk session
    /// JSONL is left untouched -- /clear's documented "start fresh in the
    /// same session slot" semantics.
    pub fn clearInMemory(self: *History) void {
        for (self.turns.items) |turn| {
            self.freeTurn(turn);
        }
        self.turns.clearRetainingCapacity();
    }

    /// Drop in-memory turns from `index` to the end, freeing their content.
    /// No-op when `index >= len`. Disk untouched (append-only by design).
    pub fn truncateFrom(self: *History, index: usize) void {
        if (index >= self.turns.items.len) return;
        var i = index;
        while (i < self.turns.items.len) : (i += 1) {
            self.freeTurn(self.turns.items[i]);
        }
        self.turns.shrinkRetainingCapacity(index);
    }

    /// Replace the entire in-memory history with deep copies of `turns`.
    /// Atomic: every new turn is duped into scratch first (fallible); only
    /// once all copies succeed is the old history freed and swapped in, so an
    /// OOM leaves the existing history intact. Disk untouched.
    pub fn replaceWith(self: *History, turns: []const types.HistoryTurn) !void {
        var scratch = std.array_list.Managed(types.HistoryTurn).init(self.allocator);
        errdefer {
            for (scratch.items) |item| {
                self.freeTurn(item);
            }
            scratch.deinit();
        }
        try scratch.ensureTotalCapacity(turns.len);
        for (turns) |turn| {
            const dup_content = try self.allocator.dupe(u8, turn.content);
            errdefer self.allocator.free(dup_content);
            // Always dup the uuid (even "") so each scratch turn owns its
            // id and the frees below / on deinit stay unconditional.
            const dup_uuid = try self.allocator.dupe(u8, turn.uuid);
            errdefer self.allocator.free(dup_uuid);
            // Preserve any owned thinking text on the source turn so a
            // replace (resume/rewind) does not drop the persisted
            // reasoning. Source turns from JSONL load carry null, so this
            // is usually a no-op.
            const dup_thinking: ?[]const u8 = if (turn.thinking) |t|
                (if (t.len > 0) try self.allocator.dupe(u8, t) else null)
            else
                null;
            scratch.appendAssumeCapacity(.{
                .role = turn.role,
                .content = dup_content,
                .timestamp = turn.timestamp,
                .uuid = dup_uuid,
                .thinking = dup_thinking,
            });
        }
        // Commit: free old, swap in scratch. Infallible from here.
        for (self.turns.items) |turn| {
            self.freeTurn(turn);
        }
        self.turns.deinit();
        self.turns = scratch;
    }
};

pub fn pushRecentOutcome(
    allocator: std.mem.Allocator,
    snapshot: *types.SessionSnapshot,
    outcome: []const u8,
) !void {
    const old = snapshot.recent_tool_outcomes;
    const keep = @min(old.len, @as(usize, 9));
    const start = old.len - keep;

    const out = try allocator.alloc([]const u8, keep + 1);
    var filled: usize = 0;
    errdefer {
        var j: usize = 0;
        while (j < filled) : (j += 1) allocator.free(out[j]);
        allocator.free(out);
    }

    var i: usize = 0;
    while (i < keep) : (i += 1) {
        out[i] = try allocator.dupe(u8, old[start + i]);
        filled = i + 1;
    }
    out[keep] = try allocator.dupe(u8, outcome);
    filled = keep + 1;

    for (old) |v| allocator.free(v);
    allocator.free(old);

    snapshot.recent_tool_outcomes = out;
}

/// Compact `history` unconditionally (the threshold is forced to 0 below), and
/// report whether anything was actually rewritten.
///
/// `true` means the snapshot was swapped for the new summary and a
/// `compact_boundary` marker was appended. `false` means `maybeCompact` found
/// nothing to collapse and this call left both untouched -- the caller must not
/// announce a compaction that did not happen, and must not keep paying for one.
pub fn forceCompaction(
    history: *History,
    snapshot: *types.SessionSnapshot,
    session_id: []const u8,
    model_context_window: usize,
    reserved_output_tokens: usize,
    reserved_reasoning_tokens: usize,
    summarizer: ?compaction.Summarizer,
    custom_instructions: []const u8,
    // Phase 8 (compaction-14): what kicked off this compaction. "auto" is the
    // in-turn auto-compaction control action; "manual" is the explicit
    // `/compact` command. Threaded into the structured boundary marker below.
    trigger: types.CompactTrigger,
) !bool {
    const allocator = history.allocator;
    var budget = types.BudgetPlan.init(
        model_context_window,
        reserved_output_tokens,
        reserved_reasoning_tokens,
    );
    budget.compaction_thresholds.compact_percent = 0;

    // Phase 8 (compaction-14): scan the pre-compaction history for discovered
    // (deferred-loaded) tools BEFORE the snapshot swap, so the boundary marker
    // records what tooling the pre-boundary segment used. Mirrors the
    // reference's `preCompactDiscoveredTools` capture (compact.ts:598-611). A
    // scan failure (OOM) degrades to an empty list, not a failed compaction.
    const discovered_tools = compaction.extractDiscoveredToolNames(allocator, history.view()) catch &.{};
    defer compaction.freeDiscoveredTools(allocator, discovered_tools);

    // Task 1 (compaction-01): pass the optional model-summary indirection and
    // any custom instructions down so the explicit compaction path produces a
    // model-written summary, falling back to the rule-based one when null.
    var result = try compaction.maybeCompact(allocator, history.view(), budget, summarizer, custom_instructions);
    defer result.deinit(allocator);

    // `false` means "this rewrote nothing": no snapshot swap, no boundary
    // marker. The caller needs that answer -- a compaction that freed nothing
    // must not be announced as one, and must not be paid for again -- so it is
    // RETURNED rather than inferred from the absence of an error.
    if (!result.did_compact) return false;

    // Clone first, then swap: if cloneSnapshot OOMs after we've
    // already freed `snapshot.*`, we would leave dangling slice
    // headers that the next tool call or deinit dereferences. Same
    // pattern as the /resume fix in repl_commands.zig (pass 4/17).
    //
    // `carryStructuredStores` is what keeps this an install of a SUMMARY
    // rather than a reset of the session: the compaction result cannot speak
    // for the TodoWrite store or sticky skill activation (it was handed a
    // history, not the live snapshot), so those buckets come from the
    // snapshot being replaced. Without it, `/compact` -- and the auto control
    // action -- silently deleted the session's todo list. The merged value
    // borrows from `snapshot.*`, so the clone has to happen before the free,
    // which it already did.
    const merged = compaction.carryStructuredStores(result.snapshot, snapshot);
    const new_snapshot = try cloneSnapshot(allocator, &merged);
    freeSnapshot(allocator, snapshot.*);
    snapshot.* = new_snapshot;

    // "/compact [instructions] -- Free up context by summarizing the
    // conversation so far" (code.claude.com/docs/en/commands). The summary
    // REPLACES the conversation; it does not sit beside it.
    //
    // This step was missing, and its absence made the MANUAL command a no-op
    // on the wire: the snapshot was swapped and a boundary marker was
    // appended while `history` was left exactly as it was, so the next
    // request carried the summary AND every turn the summary had just
    // replaced. Nothing was freed, and a prompt the user had explicitly
    // compacted away was still on the wire. The surrounding code already
    // assumed otherwise -- `forceKeepWindowCompaction` right below says
    // "the in-memory history is replaced with the kept verbatim window",
    // and `restorePostCompactFiles` exists because "a compaction collapses
    // the conversation to a summary, so the model loses the actual content
    // of files it recently read", which can only be true if it does.
    //
    // MANUAL ONLY, because `.auto` is a different operation on a different
    // conversation. `forceCompactionWithTrigger("auto")` fires at the top of
    // a request build and on the `.compact` control action, both INSIDE the
    // round loop (agent_runtime.zig), where history already holds the
    // in-flight turn: the user's own prompt, the assistant turns that called
    // tools, and the `.tool` results. Discarding that would take the question
    // the model is mid-way through answering away from it, leaving a boundary
    // marker and a keyword-extracted summary in its place. The auto path
    // frees its context on the wire through the per-request
    // `compaction.maybeCompact` inside `prompt_engine.build` instead, which
    // is a transform of the rendered request rather than of the record.
    //
    // The summary survives in `snapshot.handoff_summary` (set by
    // `maybeCompact` to the same text as `conversation_summary`), which
    // every request renders into its WORKING_CONTEXT -- so the conversation
    // after a manual compaction is the summary, which is the whole contract.
    // Asserted rather than assumed: a `did_compact` result always carries a
    // non-empty one (an empty one belongs to `withoutCompaction`, which
    // returned above), and nothing is discarded without it.
    //
    // In-memory only. The on-disk transcript stays append-only and keeps
    // every turn: it is the record a `--resume` replays, and the boundary
    // marker appended just below is what tells the loader where the
    // compaction fell.
    if (trigger == .manual and snapshot.handoff_summary.len > 0) {
        history.truncateFrom(0);
    }

    // Phase 8 (compaction-14): append a structured compact-boundary marker
    // instead of the bare "Conversation compacted by control action." note. The
    // serialized line is human-readable, prefixed with `compact_boundary`, and
    // carries the trigger, pre-compaction token total, and discovered tools so
    // the transcript loader, `/context` telemetry, and `--resume` can relink it.
    // `history.append` persists it (disk-before-memory) and reload returns it as
    // a `.system` turn whose content starts with the prefix.
    //
    // Divergence: zcode history turns are positional, not UUID-keyed, so the
    // preserved-segment relinks would be turn indices. They stay null here
    // because the full-history compaction path preserves no verbatim segment;
    // the partial/pivot path (Task 12, deferred) is where they become non-null.
    const boundary = types.CompactBoundary{
        .trigger = trigger,
        .pre_compact_tokens = result.pre_compact_tokens,
        .discovered_tools = discovered_tools,
    };
    const marker = compaction.serializeCompactBoundary(allocator, boundary) catch
        try allocator.dupe(u8, "compact_boundary trigger=auto pre_tokens=0 tools= head= anchor= tail=");
    defer allocator.free(marker);
    try history.append(session_id, .system, marker);
    return true;
}

/// Opt-in bounded keep-window compaction (compaction-11, Task 13)
/// [experimental / deferable]. An ALTERNATIVE to `forceCompaction`'s LLM/rule
/// path: instead of summarizing the whole history with a model call, keep a
/// recent window bounded by min/max tokens and a min text-block-message count,
/// and use the already-accumulated session memory (the snapshot's
/// `handoff_summary`) as the summary for the dropped prefix. The keep boundary
/// is adjusted so it never splits a tool turn from its producing assistant turn.
///
/// GATING: this is gated behind `cfg.enabled` (default OFF). When disabled it is
/// a no-op and the caller stays on the default `forceCompaction` path, so this
/// experimental transform can never regress the default compaction. Returns
/// `true` when a keep-window compaction actually happened, `false` otherwise
/// (disabled, empty history, or the window already covers the whole history).
///
/// On success the in-memory history is replaced with the kept verbatim window
/// and a structured `compact_boundary` marker is persisted (same shape as
/// `forceCompaction`). The session memory used as the summary is left in the
/// snapshot's `handoff_summary`; this path does not run the model.
pub fn forceKeepWindowCompaction(
    history: *History,
    snapshot: *const types.SessionSnapshot,
    session_id: []const u8,
    cfg: keep_window_compact.KeepWindowConfig,
    trigger: types.CompactTrigger,
) !bool {
    if (!cfg.enabled) return false;
    const allocator = history.allocator;

    const turns = history.view();
    if (turns.len == 0) return false;

    const keep_index = keep_window_compact.calculateKeepIndex(turns, cfg);
    // Nothing to drop: the bounded window already spans the whole history, so a
    // keep-window compaction would be a no-op. Leave history untouched.
    if (keep_index == 0) return false;

    // Scan for discovered (deferred-loaded) tools BEFORE the history is rewritten
    // so the boundary marker records the pre-boundary tooling. A scan OOM
    // degrades to an empty list rather than aborting the compaction.
    const discovered_tools = compaction.extractDiscoveredToolNames(allocator, turns) catch &.{};
    defer compaction.freeDiscoveredTools(allocator, discovered_tools);

    // Build the keep-window result. `handoff_summary` is zcode's session-memory
    // string (the accumulated handoff); it stands in for the reference's
    // session-memory store. The kept window borrows content from `turns`, so we
    // must finish using it (the replaceWith below deep-copies) before the next
    // history mutation.
    var result = try keep_window_compact.createResultFromSessionMemory(
        allocator,
        turns,
        keep_index,
        snapshot.handoff_summary,
        trigger,
    );
    defer result.deinit(allocator);

    // Replace the in-memory history with deep copies of the kept window (disk is
    // left untouched, matching the in-memory-only mutation contract).
    try history.replaceWith(result.kept);

    // Persist the structured boundary marker carrying the preserved-segment
    // relink indices (head/anchor/tail) so the transcript loader and `/context`
    // telemetry can recognize and relink the boundary.
    const boundary = types.CompactBoundary{
        .trigger = result.boundary.trigger,
        .pre_compact_tokens = result.boundary.pre_compact_tokens,
        .discovered_tools = discovered_tools,
        .preserved_head = result.boundary.preserved_head,
        .preserved_anchor = result.boundary.preserved_anchor,
        .preserved_tail = result.boundary.preserved_tail,
    };
    const marker = compaction.serializeCompactBoundary(allocator, boundary) catch
        try allocator.dupe(u8, "compact_boundary trigger=auto pre_tokens=0 tools= head= anchor= tail=");
    defer allocator.free(marker);
    try history.append(session_id, .system, marker);
    return true;
}

// --- Token tracking ---

pub fn recordPromptStats(token_status: *agent_runtime.TokenStatus, lock: *std.Io.Mutex, prompt_tokens: usize, cache_hints: usize, budget_input: usize) void {
    lock.lockUncancelable(rt.io);
    defer lock.unlock(rt.io);
    token_status.last_prompt_tokens = prompt_tokens;
    token_status.last_cache_hints = cache_hints;
    token_status.last_budget_input = budget_input;
}

pub fn recordResponseUsage(
    token_status: *agent_runtime.TokenStatus,
    lock: *std.Io.Mutex,
    input_tokens: usize,
    output_tokens: usize,
    cache_read_tokens: usize,
    cache_creation_tokens: usize,
) void {
    lock.lockUncancelable(rt.io);
    defer lock.unlock(rt.io);
    token_status.last_input_tokens = input_tokens;
    token_status.last_output_tokens = output_tokens;
    // Saturating: these counts come from the provider's reply, and a
    // `"input_tokens": 18446744073709551615` must not overflow the session
    // totals (a panic in ReleaseSafe).
    token_status.total_input_tokens +|= input_tokens;
    token_status.total_output_tokens +|= output_tokens;
    // Cache counters are tracked separately: `input_tokens` excludes them, and
    // a cache read bills at 0.1x while a cache write bills at 1.25x, so folding
    // them into the input total would both double-count and mis-price.
    token_status.total_cache_read_tokens +|= cache_read_tokens;
    token_status.total_cache_creation_tokens +|= cache_creation_tokens;
    // Keep the last response's split too. `last_input_tokens` stays the
    // billable tail (pricing reads it), while the context-window surfaces add
    // these back on to see the real prompt size -- with a warm cache the tail
    // is a few hundred tokens no matter how large the conversation is.
    token_status.last_cache_read_tokens = cache_read_tokens;
    token_status.last_cache_creation_tokens = cache_creation_tokens;
    // Which response the `last_*` snapshot above describes. Bumped here, at
    // the single place a response's usage is recorded, so the sequence number
    // and the counts it labels can never disagree.
    token_status.responses += 1;
}

pub fn statusMetrics(
    token_status: *agent_runtime.TokenStatus,
    lock: *std.Io.Mutex,
    active_provider: []const u8,
    active_model: []const u8,
) repl.StatusMetrics {
    lock.lockUncancelable(rt.io);
    defer lock.unlock(rt.io);
    const session_cost_dollars = cost_mod.estimateCostWithCache(
        active_provider,
        active_model,
        token_status.total_input_tokens,
        token_status.total_output_tokens,
        token_status.total_cache_read_tokens,
        token_status.total_cache_creation_tokens,
    );
    return .{
        .last_prompt_tokens = token_status.last_prompt_tokens,
        .last_input_tokens = token_status.last_input_tokens,
        .last_output_tokens = token_status.last_output_tokens,
        .total_input_tokens = token_status.total_input_tokens,
        .total_output_tokens = token_status.total_output_tokens,
        .last_cache_hints = token_status.last_cache_hints,
        .last_budget_input = token_status.last_budget_input,
        // The cache counters travel with the token counts so every consumer can
        // pick the right one: `/cost` prices them (at 0.1x / 1.25x), and the
        // context-window surfaces add them to `last_input_tokens`. Without them
        // on the snapshot, `/cost` priced the cache at zero while this very
        // function priced the status line with it.
        .last_cache_read_tokens = token_status.last_cache_read_tokens,
        .last_cache_creation_tokens = token_status.last_cache_creation_tokens,
        .total_cache_read_tokens = token_status.total_cache_read_tokens,
        .total_cache_creation_tokens = token_status.total_cache_creation_tokens,
        .estimated_session_cost_cents = @intFromFloat(@round(session_cost_dollars * 100.0)),
    };
}

// --- Provider / model call ---

pub fn callModel(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    active_provider: []const u8,
    active_model: []const u8,
    interactive: bool,
    current_reporter: ?repl.ProgressReporter,
    request: types.ModelRequest,
    // When non-null and the active model is overloaded MAX_CONSECUTIVE_529 times
    // in a row AND `fallback_model` still holds a chain entry after the active
    // model, that next entry is written here and `error.FallbackTriggered` is
    // surfaced so the caller can announce the swap and retry on it. The caller
    // re-enters with the new active model, so a multi-entry chain is walked one
    // entry per overload burst; once the active model is the chain's last entry
    // `pick` answers null and the overload surfaces normally. Borrowed from
    // cfg.fallback_model (config-owned, stable for the session): do NOT free it.
    fallback_out: ?*?[]const u8,
    // When non-null and the request succeeded only after at least one reactive
    // history reduction (Task 7.5 / agent-loop-deep-14 413 recovery), this is set
    // to true so the caller can surface `compaction_applied` on the TurnResult.
    // Left untouched (so the caller's `false` default is preserved) when no
    // reduction fired. Borrowed pointer; the value lives on the caller's stack.
    reactive_applied_out: ?*bool,
) !types.ModelResponse {
    // The cancel flag is cleared by the root agent once per user turn in
    // handlePromptDetailedWithModeAndReporter (depth == 0). Do NOT clear
    // it here: callModel runs once per tool round, and clearing between
    // rounds would discard an ESC the user pressed between rounds, and
    // clearing inside a sub-agent (depth > 0) would hide the parent's
    // cancel from the child. If cancel is already set when we enter,
    // surface it immediately so we never start a request the user has
    // already abandoned.
    try common.checkCancelled();

    // Gate the active model against the availableModels allowlist before the
    // first API call. An unset/empty allowlist allows everything (documented
    // zcode deviation), so this is a no-op for most users.
    //
    // This is a BACKSTOP, not the policy. Every place a model is selected
    // narrows it to the list already (`config_parse.constrainModelsToAllowlist`
    // for the session's own model, and `AgentRuntime.normalizeActiveModel` --
    // reached from `activateAgentByName` for an agent definition's `model:` and
    // from `applyModelOverride` for the model Claude passes with an Agent call,
    // the `CLAUDE_CODE_SUBAGENT_MODEL` default and a fallback hop), because
    // `availableModels` is documented as a constraint on selection -- "a model
    // outside it can't be selected" -- and refusing the run is not what that
    // describes. A model still arriving here outside the list means some route
    // reached the wire without passing a selection gate, and the two keys part
    // ways on what to do about it:
    //
    //   - `availableModels` alone: refuse. The docs are explicit that a bare
    //     list "doesn't touch the Default option on its own", so this gate
    //     cannot know whether the unlisted model is an escape or the one path
    //     the policy leaves open -- and silently rewriting a model the operator
    //     never listed as constrained would be a guess with a bill attached.
    //   - `enforceAvailableModels`: "pair it with enforceAvailableModels for
    //     that". With the gap closed, the answer is no longer in doubt: narrow
    //     the request to a listed model and keep the session running.
    //
    // What this gate decides is the model the request is BUILT with. One more
    // transform runs after it -- `modelOverrides`, attached below and applied
    // by the provider adapter's body writer -- and it is NOT covered here,
    // because a per-request re-check could not cover the several builders that
    // never pass through this funnel. Under `enforceAvailableModels` the map
    // is narrowed once at config load instead
    // (`config_parse.constrainModelOverridesToAllowlist`), which is what makes
    // "nothing outside the list is put on a request" true for the process.
    //
    // The substitution lives until this function returns, which is exactly as
    // long as the request it is written onto.
    var wire_model = active_model;
    var constrained_model: ?[]u8 = null;
    defer if (constrained_model) |m| allocator.free(m);
    switch (try model_allowlist.decideForWire(
        allocator,
        active_model,
        cfg.available_models,
        cfg.enforce_available_models,
    )) {
        .allow => {},
        .narrow => |picked| {
            model_allowlist.warnConstrained(active_model, picked);
            constrained_model = picked;
            wire_model = picked;
        },
        .refuse => {
            std.log.err(
                "model '{s}' is not in the availableModels allowlist; refusing API call",
                .{active_model},
            );
            return error.ModelNotAllowed;
        },
    }

    var adapter = try providers.createAdapterWithOverrides(
        allocator,
        active_provider,
        providerAdapterOverrides(cfg, active_provider, false),
    );
    defer adapter.deinit(allocator);

    // The two configuration-sourced wire knobs an adapter cannot resolve for
    // itself, applied HERE because this is the one funnel every main-loop and
    // subagent request passes through with `cfg` still in scope -- a provider
    // adapter is built from the process environment alone
    // (`providers/mod.makeProviderConfig`), so a settings key has to arrive on
    // the request or not at all.
    //
    // Unlike the body knobs in `core/wire_limits.zig`, neither can be read
    // from the environment at the writer: `promptCacheTtl` is third in a
    // precedence chain whose other three arms ARE environment variables (see
    // `core/prompt_cache_ttl.zig`), and `modelOverrides` has no environment
    // form at all.
    //
    // `modelOverrides` is set unconditionally: no caller sets it, and one that
    // did would be contradicting the merged configuration. The cache lifetime
    // has exactly one caller that legitimately overrules the conversation-wide
    // chain -- a nested request under `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL`,
    // which only `AgentRuntime.callModel` can recognise (this funnel has no
    // signal that would distinguish a subagent request from a main-loop one).
    // It announces itself with `prompt_cache_ttl_decided`; see the field's
    // doc comment for why an "only when empty" rule cannot carry it.
    var wired = request;
    if (!request.prompt_cache_ttl_decided) {
        wired.prompt_cache_ttl = prompt_cache_ttl.wireTtl(cfg.prompt_cache_ttl);
    }
    wired.model_overrides = cfg.model_overrides.items;

    // Fallback swap is gated and announced, not silent (PRD #534, Phase 7.4).
    // With default config (no `fallback_model` configured) the behavior is
    // unchanged: a failing active model surfaces its error so the user can
    // diagnose and fix it or switch manually. Only when the operator has opted
    // in by configuring a `fallback_model` chain do MAX_CONSECUTIVE_529
    // consecutive overloads trigger an announced swap (handled by callModel's
    // caller, which reads `fallback_out` and retries on the new model).
    return callWithAdapter(allocator, cfg, active_provider, wire_model, interactive, current_reporter, &adapter, wired, fallback_out, reactive_applied_out);
}

/// Ceiling on a single normal-mode retry wait, so a hostile or buggy
/// `retry-after` / reset header cannot stall a turn unboundedly. Shared by the
/// overload branch and the generic one; only the env-gated persistent /
/// unattended mode lifts it.
const NORMAL_MODE_MAX_DELAY_MS: u64 = 60 * 1000;

/// The base URL this run would actually send a provider's requests to, as an
/// override of the adapter's own default, or null when the operator set none.
///
/// Resolved in `providers/mod.makeProviderConfig`'s own precedence, because
/// that is the function that builds the adapter this run sends through: an
/// explicit `AdapterOverrides.base_url` FIRST, and only then the provider's
/// base-URL environment variable. The overrides come from
/// `providerAdapterOverrides`, the very call `callWithAdapter`'s adapter was
/// created with, so the two cannot disagree about which endpoint a request
/// goes to; reading only the environment variable made this answer about a
/// different request than the one being sent, in both directions -- inert for
/// an operator whose gateway is a `provider_base_url` / `local_base_url` /
/// `fallback_provider_base_url` settings key, and claiming "gateway" for a
/// run that a settings key had pointed back at the direct API.
///
/// The provider name is the one arm of `providerAdapterOverrides` this can
/// reach: `fallback = false` resolves the default provider and, by name, a
/// distinctly-named fallback provider too, which is every provider
/// `callWithAdapter` can be called with (it creates its adapter from exactly
/// this call). The `fallback = true` arm exists for a fallback that reuses the
/// default provider's name with a different endpoint, and no caller of this
/// funnel can tell those two apart from the name alone.
///
/// Only a *decision* about the endpoint belongs on top of this (see
/// `core/thinking_probe.directClaudeApi`, which knows that an absent override
/// means the Anthropic adapter's direct-API default). `zcode doctor` explains
/// the same resolution to the operator.
fn providerBaseUrlOverride(cfg: *const config_mod.Config, provider_name: []const u8) ?[]const u8 {
    if (providerAdapterOverrides(cfg, provider_name, false).base_url) |from_config| {
        if (from_config.len > 0) return from_config;
    }
    const env_name = providers.baseUrlEnvName(provider_name) orelse return null;
    return env_mod.getenv(env_name);
}

fn callWithAdapter(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    active_provider: []const u8,
    active_model: []const u8,
    interactive: bool,
    current_reporter: ?repl.ProgressReporter,
    adapter: *types.ProviderAdapter,
    request: types.ModelRequest,
    fallback_out: ?*?[]const u8,
    reactive_applied_out: ?*bool,
) !types.ModelResponse {
    // `active_provider` IS consulted now, by the replayed-thinking probe
    // below: whether an unrecognised 400 may be replayed at all turns on
    // whether this run talks to the Claude API directly, and only the
    // provider name plus the endpoint THIS run resolved for it -- settings
    // key ahead of environment variable, the precedence the adapter above was
    // built with -- can answer that. See `providerBaseUrlOverride`.
    //
    // Whether a turn streams
    // used to be decided here, and deciding it from `interactive` is exactly
    // what pinned headless runs to the whole-response transport and turned
    // the operator's timeout into a total-transfer cap. It is now one
    // transport decision for both modes -- see `streamingBranchSelected` --
    // and the flag stays in the signature only because every caller has it to
    // hand and the next person to read this function will look for it.
    _ = interactive;

    // This loop's retry budgets, per error class. Unpinned, each layer gets
    // `cfg.provider_retry_count` (and the overload class its escalated
    // budget) exactly as before; once an operator exports
    // CLAUDE_CODE_MAX_RETRIES, their number is ONE budget that must not be
    // spent twice over by the two nested layers -- see core/env_budgets.zig.
    // `providerAdapterOverrides` feeds the adapter's share to the adapter's
    // own `send` loop from the same module.
    //
    // Which budget this loop gets depends on whether its attempt nests that
    // adapter loop, and `callWithAdapterOnce` picks its branch from
    // `interactive` / `cfg` / `current_reporter` -- all fixed for this turn,
    // so the shape is decided once here from the same predicate it uses.
    const call_shape: env_budgets.CallShape =
        if (streamingBranchSelected(cfg, current_reporter)) .streaming else .nested;
    const turn_budget = env_budgets.turnBudget(cfg.provider_retry_count, call_shape);

    var attempt: u8 = 0;
    // Run of consecutive overload (529/503 -> ServerOverloaded) errors. Reset to
    // 0 on any non-overload error class or a success. The reference counts 529s
    // for any model and only swaps when a fallback is configured; zcode has no
    // Opus-specific gate (it supports many providers) so we mirror that loosely:
    // count overloads for any active model, but only swap when `fallback_model`
    // is configured and distinct. Documented divergence (PRD #534, Phase 7.4).
    var consecutive_529: u32 = 0;

    // Retries spent on overloads, counted separately from `attempt` because
    // this loop is now the only layer that retries them (the adapter hands the
    // first one up so `consecutive_529` can see it) and therefore owns the
    // budget both layers used to share. See backoff.overloadRetryBudget.
    var overload_retries: u32 = 0;

    // Reactive compaction state (Task 7.5). On a RequestTooLarge (HTTP 413 or a
    // 400 carrying "prompt is too long: N > M"), reduce the request's history
    // and retry instead of failing the turn. The reduction is request-scoped:
    // we mutate a local copy of the request, not the caller's durable history.
    // The durable history is NOT compacted as a side effect of this recovery,
    // and no proactive path truncates it either: `forceCompaction` records a
    // summary snapshot and a `compact_boundary` marker but leaves the turns in
    // place, and the per-turn `maybeCompact` shapes the prompt VIEW only. What
    // keeps the next turn's request inside the budget is that prompt-view
    // compaction plus the token-budget history window
    // (`prompt_helpers.historyWindowStart`). Cap reactive retries so a model
    // that always 413s cannot loop forever.
    var current_request = request;
    var reactive_retries: u8 = 0;
    const MAX_REACTIVE_RETRIES: u8 = 2;
    // The most recent reduced-history slice we own and must free. `reduce`
    // returns a fresh slice of shallow turn copies; we own the slice (not the
    // turn contents, which borrow from the caller's history), so free only the
    // slice. Tracked here so each new reduction frees the prior one and scope
    // exit frees the last.
    var owned_reduced_history: ?[]types.HistoryTurn = null;
    defer if (owned_reduced_history) |h| allocator.free(h);
    // Same ownership rule for the reduced wire conversation -- which is the one
    // the request body is actually built from on every agent turn. We own the
    // slice; the messages themselves borrow from the caller's conversation.
    var owned_reduced_wire: ?[]wire_protocol.Message = null;
    defer if (owned_reduced_wire) |w| allocator.free(w);

    // max_tokens / context-overflow auto-adjust state (Task 7.6). On a
    // MaxTokensOverflow (a 400 "input length and `max_tokens` exceed context
    // limit: A + B > C"), lower `request.max_output_tokens` to fit the remaining
    // context and retry rather than failing. Capped so a model that keeps
    // rejecting cannot loop; one adjustment is normally enough.
    var max_tokens_retries: u8 = 0;
    const MAX_OVERFLOW_RETRIES: u8 = 2;

    // Replayed-thinking probe state (`core/thinking_probe.zig`): how many of
    // the two documented probes this rejection has already cost. Same
    // ownership rule as the reductions above -- the stripped conversation's
    // two slices are ours, the strings inside them still borrow from the
    // caller's conversation.
    var probe_retries: u8 = 0;
    var owned_stripped_wire: ?thinking_probe.Stripped = null;
    defer if (owned_stripped_wire) |s| s.deinit(allocator);

    // Persistent / unattended retry mode (Task 7.8) counter. Separate from
    // `attempt` so the normal provider_retry_count cap does not gate it; this one
    // only advances while we are looping indefinitely on rate-limit / overload
    // errors with ZCODE_CODE_UNATTENDED_RETRY set. Drives the exponential backoff
    // schedule (backoff.delayMs).
    var persistent_attempt: u32 = 0;

    while (true) {
        const response = callWithAdapterOnce(allocator, cfg, current_reporter, adapter, current_request) catch |err| {
            // If the user pressed ESC during the call, curl is killed
            // and callWithAdapterOnce returns HttpTransport. Without
            // this check the retry loop would immediately spawn a new
            // curl against the same URL and the cancel would appear
            // to do nothing until the next round boundary. Surface the
            // error so the outer agent loop sees the cancellation and
            // exits cleanly.
            if (current_reporter) |r| {
                if (r.is_cancelled) |is_cancelled_fn| {
                    if (is_cancelled_fn(r.ctx)) return err;
                }
            }

            // Track the run of consecutive overloads. A 529 then a 503 both map
            // to ServerOverloaded and both count toward the run; only a
            // different error class (or a success below) resets the counter.
            if (err == error.ServerOverloaded) {
                consecutive_529 += 1;
            } else {
                consecutive_529 = 0;
            }

            // Config-gated, announced fallback swap on repeated overload. Checked
            // BEFORE the retry-budget gate so the swap fires at exactly
            // MAX_CONSECUTIVE_529 overloads even when the normal retry budget
            // (provider_retry_count) would otherwise stop the loop first. `pick`
            // returns null when the chain is empty or the active model is
            // already its last entry, so default config never swaps -- and the
            // chain's last model rides the burst out on the normal overload
            // retry budget rather than cycling back to a model that is down.
            if (consecutive_529 >= backoff.MAX_CONSECUTIVE_529) {
                const trig = fallback_model.triggerFromStatus(529);
                if (fallback_model.pick(active_model, cfg.fallback_model, trig)) |fb| {
                    if (fallback_out) |out| {
                        out.* = fb;
                        return error.FallbackTriggered;
                    }
                }
            }

            // Reactive compaction on prompt-too-long / 413 (Task 7.5). When the
            // request is rejected for being over budget, reduce history and retry
            // the same turn rather than failing it. This is intercepted BEFORE
            // the isRetriableProviderError gate because RequestTooLarge is
            // deliberately non-retriable there: retrying the identical oversized
            // request would just burn the budget. We only retry AFTER shrinking.
            if (err == error.RequestTooLarge) {
                // Cap reactive retries so a model that always 413s does not loop.
                if (reactive_retries >= MAX_REACTIVE_RETRIES) return err;

                // Size the reduction window by the parsed token gap when the body
                // carried "prompt is too long: N > M". A large overflow drops more
                // aggressively; absent/unparseable bodies use a default window.
                const body = common.lastErrorBody();
                const keep_last_n: usize = reactiveKeepWindow(reactive_compaction.promptTooLongGap(body));

                // The reduction has to act on what actually goes out. On every
                // agent turn the request carries `wire_messages`, and both the
                // Anthropic adapter and the chat-completions renderer build the
                // body from THAT and never read `history` -- so reducing only the
                // history left the retried request byte-identical, spent the
                // reactive budget re-sending the same oversized body, and
                // announced a reduction that had not happened. `history` still
                // shapes the body for the providers that render from it (gemini,
                // the `/btw` side question), so both are reduced here and either
                // one shrinking is enough to justify the retry.
                var shrank = false;

                const prev_wire = current_request.wire_messages.len;
                if (prev_wire > 1) wire_shrink: {
                    const reduced_wire = reactive_compaction.reduceWireMessages(
                        allocator,
                        current_request.wire_messages,
                        keep_last_n,
                    ) catch break :wire_shrink;
                    if (reduced_wire.len >= prev_wire) {
                        allocator.free(reduced_wire);
                        break :wire_shrink;
                    }
                    // Swap in the reduced conversation, freeing any prior one.
                    if (owned_reduced_wire) |old| allocator.free(old);
                    owned_reduced_wire = reduced_wire;
                    current_request.wire_messages = reduced_wire;
                    emitReactiveCompactionProgress(current_reporter, prev_wire, reduced_wire.len, "messages");
                    shrank = true;
                }

                const prev_len = current_request.history.len;
                if (prev_len > 0) history_shrink: {
                    const reduced = reactive_compaction.reduce(
                        allocator,
                        current_request.history,
                        keep_last_n,
                    ) catch break :history_shrink;
                    // A reduction that could not shrink the history (already at
                    // or below the window) is not a reason to retry.
                    if (reduced.len >= prev_len) {
                        allocator.free(reduced);
                        break :history_shrink;
                    }
                    // Swap in the reduced history, freeing any prior reduction.
                    if (owned_reduced_history) |old| allocator.free(old);
                    owned_reduced_history = reduced;
                    current_request.history = reduced;
                    if (!shrank) {
                        emitReactiveCompactionProgress(current_reporter, prev_len, reduced.len, "turns");
                    }
                    shrank = true;
                }

                // Nothing left to drop: surface the error rather than spinning on
                // a request that cannot get any smaller.
                if (!shrank) return err;

                reactive_retries += 1;
                // Retry immediately with the reduced request; no backoff needed
                // since this is a client-side correction, not a transient fault.
                continue;
            }

            // max_tokens / context-overflow auto-adjust (Task 7.6). The provider
            // rejected the request because input + max_tokens exceed the context
            // limit. Lower max_output_tokens to fit and retry the same turn,
            // rather than failing. Like RequestTooLarge this is intercepted BEFORE
            // the isRetriableProviderError gate (which keeps MaxTokensOverflow
            // non-retriable) so the retry only happens AFTER the correction.
            if (err == error.MaxTokensOverflow) {
                // Cap so a model that keeps over-reporting cannot loop forever.
                if (max_tokens_retries >= MAX_OVERFLOW_RETRIES) return err;

                const parsed = max_tokens_overflow.parseMaxTokensContextOverflow(common.lastErrorBody()) orelse return err;
                // zcode threads no per-request extended-thinking token budget on
                // ModelRequest (reasoning is an enum effort band, not a number),
                // so the thinking-budget floor is 0 here. Documented divergence
                // from the reference's `thinkingBudget + 1` term.
                const adjusted = max_tokens_overflow.adjustMaxTokens(parsed, 0) orelse return err;
                const new_max = std.math.cast(usize, adjusted) orelse return err;
                // If the adjustment would not actually lower the cap, retrying
                // would re-send the identical request; surface the error
                // instead. Compared as the BODY will write them, not as the
                // field holds them: an operator ceiling
                // (CLAUDE_CODE_MAX_OUTPUT_TOKENS, applied by
                // core/wire_limits.zig for the providers that honour it) can
                // swallow a correction that looks like a reduction here, and a
                // ceiling that swallows nothing must not cost any provider its
                // recovery -- which a blanket "pinned, so give up" gate did,
                // on openai / gemini / openrouter / local / ollama requests
                // whose body never carried the pin at all.
                const wire_ceiling = wire_limits.maxOutputOverrideFor(adapter.name);
                const prev_wire = wire_limits.applyMaxOutputCeiling(current_request.max_output_tokens, wire_ceiling);
                if (wire_limits.applyMaxOutputCeiling(new_max, wire_ceiling) >= prev_wire) return err;

                const prev_max = current_request.max_output_tokens;
                current_request.max_output_tokens = new_max;
                max_tokens_retries += 1;
                emitMaxTokensAdjustProgress(current_reporter, prev_max, new_max);
                // Client-side correction, no backoff needed.
                continue;
            }

            // The replayed-thinking probe (`core/thinking_probe.zig`). An
            // unrecognised 400/422 is otherwise surfaced on the first response
            // -- `isRetriableProviderError` leaves `HttpStatusCode` out on
            // purpose, because a schema rejection cannot succeed on replay --
            // and this is the one documented exception to that, for the one
            // case where the replay is not pointless: a gateway that rewrote
            // the upstream's "this thinking signature is not valid" into an
            // opaque 400. Intercepted BEFORE the retry gate for the same
            // reason the two arms above are: the retry is only correct AFTER
            // the request has been changed (on the second probe), and the
            // first probe exists to tell a transient rejection from a
            // standing one. See that module for the two gates that keep this
            // off every non-thinking request and off the direct API.
            // `lastAttemptErrorStatus`, not `lastErrorStatus`: the narrow one
            // is reset at the top of every transport attempt and set again
            // only when that attempt really saw a >= 400, so it cannot answer
            // with a status some earlier attempt of the same request got. The
            // wide one is a whole-request stash kept for the SDK result
            // envelope, and arming a replay off a stale 400 is the one
            // mistake this gate must not make.
            //
            // And an `x-should-retry: false` on the rejection waves the probe
            // off like everything else. The public retry contract says `false`
            // "is final here, with no carve-out ... which leaves no class of
            // error the server cannot wave off" (see
            // `common.retryHeaderVerdict`), and the probe is an exception to
            // THIS layer's status table, not to the server's own word. The
            // gate below is the generic one and would honour the header
            // anyway, but it is never reached once the probe `continue`s, so
            // the header has to be read here too.
            if (err == error.HttpStatusCode and
                thinking_probe.probeableStatus(common.lastAttemptErrorStatus()) and
                (common.retryHeaderVerdict(common.lastResponseHeaders()) orelse true) and
                thinking_probe.carriesEarlierThinking(current_request.wire_messages) and
                thinking_probe.enabled(active_provider, providerBaseUrlOverride(cfg, active_provider)))
            probe: {
                if (probe_retries >= thinking_probe.MAX_PROBES) break :probe;
                // Probe 1 is the unchanged replay; probe 2 drops the earlier
                // thinking blocks. A conversation with nothing to drop would
                // make probe 2 byte-identical to probe 1, which is exactly the
                // pointless replay this does not do -- so it gives up instead.
                if (probe_retries == thinking_probe.MAX_PROBES - 1) {
                    const stripped = thinking_probe.stripEarlierThinking(
                        allocator,
                        current_request.wire_messages,
                    ) catch break :probe orelse break :probe;
                    if (owned_stripped_wire) |old| old.deinit(allocator);
                    owned_stripped_wire = stripped;
                    current_request.wire_messages = stripped.messages;
                }
                probe_retries += 1;
                // Both probes are client-side decisions about one rejection,
                // not a wait for a far side to recover, so neither sleeps.
                continue;
            }

            // Persistent / unattended retry mode (Task 7.8). When
            // ZCODE_CODE_UNATTENDED_RETRY is set truthy, a rate-limit or overload
            // error is NOT subject to the normal provider_retry_count budget:
            // keep retrying indefinitely (backoff capped at 5 min, single wait
            // capped at 6 hr) so an AFK session rides out a capacity cascade
            // instead of dying. Only RateLimited / ServerOverloaded qualify;
            // every other error still terminates as usual. The fallback-swap gate
            // above (3 consecutive overloads + configured fallback) is checked
            // BEFORE this branch, so a configured fallback still wins over an
            // indefinite wait -- matching the reference precedence. This is a
            // strictly env-gated AFK feature: default behavior is unchanged.
            if (unattendedRetryEnabled() and isPersistentRetriableError(err)) {
                // Separate counter so the normal `attempt` cap is not the gate.
                const headers = common.lastResponseHeaders();
                // This branch is checked BEFORE the overload branch below, so
                // in an AFK run it is the layer that actually rides out a 529
                // -- and therefore the layer an operator's
                // CLAUDE_CODE_OVERLOADED_RETRY_BASE_DELAY_MS has to reach.
                // Unpinned, and for the rate-limit class either way, the base
                // is `BASE_DELAY_MS` and this is the schedule it always was.
                // `PERSISTENT_MAX_BACKOFF_MS` (5 min) is already far above the
                // top of the operator window, so the cap needs no raising.
                const base_ms = backoff.baseDelayMsFor(err, backoff.BASE_DELAY_MS);
                const computed_ms = backoff.delayMs(persistent_attempt, base_ms, backoff.PERSISTENT_MAX_BACKOFF_MS);
                // Prefer a provider-supplied wait (reset / retry-after header);
                // the parsers already clamp the reset header to 6 hr. An
                // unattended run riding out a capacity cascade is the case
                // jitter matters most for, since every AFK client in the fleet
                // is on the same schedule.
                const delay_ms = retryWaitMs(headers, computed_ms);
                persistent_attempt +%= 1;
                emitPersistentRetryProgress(current_reporter, persistent_attempt, delay_ms);
                // Same reason as the normal-mode branch below: this is a real
                // retryable provider failure being retried, so a stream-json
                // consumer is owed an `api_retry` event for it. The reporter
                // line above is the interactive channel and reaches a headless
                // run's no-op `update`; this is the wire channel.
                common.notifyRetryStatus(delay_ms, persistent_attempt);
                // Chunk the wait so ESC stays responsive; a cancel between chunks
                // surfaces UserCancelled and breaks the loop.
                try chunkedSleep(delay_ms, current_reporter);
                continue;
            }

            // "If the response has an `x-should-retry` header (true or false),
            // the SDK follows it." The server's word outranks this layer's own
            // status table, in both directions, and it is the only thing that
            // can stop a 500: `isRetriableProviderError` calls HttpTransport
            // retriable, so without this a response that explicitly said "do
            // not retry this one" still spent the whole retry budget.
            const retry_header = common.retryHeaderVerdict(common.lastResponseHeaders());
            const retriable = retry_header orelse
                (isRetriableProviderError(err) or rateLimitIsThisLoops(call_shape, err));
            if (!retriable) return err;

            // Overload (529 / 503) retries are this loop's alone on the
            // Anthropic path: that adapter hands the first one straight up so
            // the consecutive-overload run above can arm the configured
            // fallback swap. Arming that swap must not cost the DEFAULT
            // configuration -- which has no fallback_model at all -- the
            // resilience it had, so this layer carries the budget AND the
            // schedule the two nested layers spent between them
            // (backoff.overloadRetryBudget, and the adapter's own exponential
            // 100ms->30s). Falling through to the
            // generic path below would instead have ridden out a capacity
            // burst on `attempt * 300` linear waits bounded by
            // provider_retry_count: 3 attempts and under a second of waiting.
            // That escalation is the DEFAULT configuration's, which has no
            // operator opinion to respect; `env_budgets.turnBudget` hands the
            // class over to CLAUDE_CODE_MAX_RETRIES once one is pinned -- and
            // hands it the pin factorised, because only ANTHROPIC's adapter
            // surfaces the first overload: every other adapter's `send` loop
            // retries `error.ServerOverloaded` itself, so on the nested branch
            // this budget multiplies with the adapter's.
            if (err == error.ServerOverloaded) {
                if (overload_retries >= turn_budget.overload) return err;
                const headers = common.lastResponseHeaders();
                // The base this schedule starts from is the one knob an
                // operator has on a capacity burst
                // (CLAUDE_CODE_OVERLOADED_RETRY_BASE_DELAY_MS): raising it
                // spreads a fleet's retries over a longer window instead of
                // re-hammering an at-capacity endpoint. Unset, it is the
                // built-in base and this is the schedule it always was.
                const base_ms = backoff.overloadBaseDelayMsFromEnv();
                const computed_ms = backoff.delayMs(
                    overload_retries,
                    base_ms,
                    backoff.overloadMaxDelayMs(base_ms),
                );
                // Same precedence as every other class: the provider's own
                // `retry-after` / reset header outranks the computed wait, and
                // a hostile header is clamped. Only OUR guess is jittered --
                // see `retryWaitMs`.
                const delay_ms = @min(
                    retryWaitMs(headers, computed_ms),
                    NORMAL_MODE_MAX_DELAY_MS,
                );
                overload_retries += 1;
                common.notifyRetryStatus(delay_ms, overload_retries);
                try chunkedSleep(delay_ms, current_reporter);
                continue;
            }

            if (attempt >= turn_budget.generic) return err;

            attempt += 1;
            // Honor a provider-supplied wait when present (the `retry-after`
            // header, or `anthropic-ratelimit-unified-reset`) instead of the
            // client-computed linear backoff. The headers from the error
            // response are stashed by common.callHttp* on the >=400 path and
            // cleared per top-level call by beginNewRequest; absent timing
            // headers fall back to the computed `attempt*300` delay.
            const computed_ms: u64 = @as(u64, attempt) * 300;
            const headers = common.lastResponseHeaders();
            // Clamp the wait in normal (non-persistent) mode so a hostile
            // header cannot stall the turn unboundedly. Persistent mode (above)
            // lifts this cap in the env-gated unattended retry mode.
            const delay_ms: u64 = @min(retryWaitMs(headers, computed_ms), NORMAL_MODE_MAX_DELAY_MS);
            // Announce the retry before sleeping, the same way every adapter's
            // own `send` retry loop does. This loop wraps BOTH branches of
            // `callWithAdapterOnce`, and the streaming branch (`streamLive`)
            // has no retry loop of its own -- so without this call a
            // `--output-format stream-json --include-partial-messages` run,
            // whose `chunks_requested` reporter forces exactly that branch,
            // retried a 529 in complete silence and emitted zero of the
            // documented `system`/`api_retry` events.
            //
            // Two-level attempt numbering, deliberately not unified: `attempt`
            // here counts this loop's retries against `turn_budget.generic`,
            // while the adapter's inner loop counts its own against the
            // adapter's `retry_count` (the adapter's share of the same
            // operator budget, which is why this loop only gets a factor of
            // it on the nested branch). A request that
            // retries in both layers therefore announces `attempt: 1` once per
            // layer -- the BUDGET is one number when an operator pins it, the
            // reported attempt counters still are not. Threading a
            // single counter would mean either a new vtable parameter on
            // `send`/`stream`/`streamLive` or a process-global sequence whose
            // reset point (`beginNewRequest`, once per turn) does not line up
            // with either budget, so the honest report is each layer's own
            // number beside the budget it is spending.
            //
            // The interactive status line is unaffected: `callWithAdapterOnce`
            // installs and clears the status sink around the adapter call, so
            // it is null out here and only the retry-EVENT sink (installed for
            // the whole headless turn) hears this.
            common.notifyRetryStatus(delay_ms, attempt);
            try chunkedSleep(delay_ms, current_reporter);
            continue;
        };

        // Surface whether this request only succeeded after a reactive history
        // reduction (413 -> reduce -> retry). The caller folds this into the
        // TurnResult's `compaction_applied` so the recovery is visible in the
        // exec/CI JSON, matching the reference's reactive-compact signal.
        if (reactive_retries > 0) {
            if (reactive_applied_out) |out| out.* = true;
        }
        return response;
    }
}

/// Errors that the persistent / unattended retry mode (Task 7.8) keeps retrying
/// past the normal retry budget. Mirrors the reference, which only loops
/// indefinitely on 429 (RateLimited) and 529/503 (ServerOverloaded); every other
/// error class still terminates the turn. Note RateLimited is normally NON
/// retriable (see isRetriableProviderError) -- persistent mode deliberately
/// overrides that, since an AFK session would rather wait out a rate limit than
/// give up.
fn isPersistentRetriableError(err: anyerror) bool {
    return err == error.RateLimited or err == error.ServerOverloaded;
}

/// Cached read of ZCODE_CODE_UNATTENDED_RETRY (zcode-namespaced analog of the
/// reference's CLAUDE_CODE_UNATTENDED_RETRY). Read once: the env var does not
/// change mid-process, and getenv on the retry path should not re-scan every
/// failure. Truthy vocabulary is the shared core/env.zig one ("1"/"true"/...).
var unattended_retry_checked: bool = false;
var unattended_retry_value: bool = false;

fn unattendedRetryEnabled() bool {
    if (unattended_retry_checked) return unattended_retry_value;
    unattended_retry_checked = true;
    unattended_retry_value = env_mod.isEnvTruthy("ZCODE_CODE_UNATTENDED_RETRY");
    return unattended_retry_value;
}

/// Test-only seam: force the unattended-retry flag without setting a process env
/// var (which the cache would only read once, and which would leak across
/// tests). Production never calls this. Pass null to reset to "re-read env on
/// next call".
fn setUnattendedRetryForTest(value: ?bool) void {
    if (value) |v| {
        unattended_retry_checked = true;
        unattended_retry_value = v;
    } else {
        unattended_retry_checked = false;
        unattended_retry_value = false;
    }
}

/// Sleep `total_ms`, chunked into HEARTBEAT_INTERVAL_MS pieces so the user can
/// cancel (ESC) during a long persistent-mode wait. Between chunks it checks both
/// the global cancel flag (common.checkCancelled) and the reporter's
/// is_cancelled hook, surfacing error.UserCancelled the moment either trips. The
/// actual sleep goes through the injectable `sleep_ms_fn` seam so tests can
/// observe the requested durations without waiting on the wall clock.
fn chunkedSleep(total_ms: u64, reporter: ?repl.ProgressReporter) error{UserCancelled}!void {
    var remaining = total_ms;
    while (remaining > 0) {
        try common.checkCancelled();
        if (reporter) |r| {
            if (r.is_cancelled) |is_cancelled_fn| {
                if (is_cancelled_fn(r.ctx)) return error.UserCancelled;
            }
        }
        const chunk = @min(remaining, backoff.HEARTBEAT_INTERVAL_MS);
        sleep_ms_fn(chunk);
        remaining -= chunk;
    }
    // Final cancellation check after the last chunk so a cancel that arrived
    // during the very last sleep still breaks before we re-issue the request.
    try common.checkCancelled();
}

/// The wait before one retry: the server's own instruction when it gave one,
/// otherwise this client's computed backoff spread by up to +25% of itself.
///
/// The split is the point. `retry-after` and
/// `anthropic-ratelimit-unified-reset` are the server saying when to come
/// back, so they are obeyed to the millisecond. A wait zcode COMPUTED is a
/// guess, and an unjittered guess means every client that failed on the same
/// provider hiccup retries on the same millisecond -- the retry storm the
/// backoff was supposed to prevent. `backoff.withJitter` only ever adds, so
/// the computed schedule stays the floor and "did it back off exponentially"
/// is still an answerable question.
fn retryWaitMs(headers: []const common.HeaderPair, computed_ms: u64) u64 {
    if (retry_after.serverRequestedDelayMs(headers, clock.nowMillis())) |asked| return asked;
    return backoff.withJitter(computed_ms, jitterSource());
}

/// Injectable randomness for `retryWaitMs`, so a test can pin the jitter to a
/// known value (or to zero) and still assert the schedule exactly.
var jitter_fn: *const fn () u64 = defaultJitter;

fn defaultJitter() u64 {
    return rng.int(u64);
}

fn jitterSource() u64 {
    return jitter_fn();
}

/// Injectable sleep seam (milliseconds). Production routes to clock.sleepNanos;
/// tests override this to record requested durations and return instantly so the
/// retry loop never actually blocks. Never call clock.sleepNanos directly in the
/// retry path -- go through here so the wait stays observable in tests.
var sleep_ms_fn: *const fn (u64) void = defaultSleepMs;

fn defaultSleepMs(ms: u64) void {
    clock.sleepNanos(ms * std.time.ns_per_ms);
}

/// Best-effort progress line announcing a persistent-mode retry wait so an AFK
/// session's host/TUI sees activity instead of a silent multi-minute stall.
fn emitPersistentRetryProgress(reporter: ?repl.ProgressReporter, attempt: u32, delay_ms: u64) void {
    const r = reporter orelse return;
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &buf,
        "unattended retry #{d}: provider unavailable, waiting {d}s before retrying",
        .{ attempt, delay_ms / 1000 },
    ) catch return;
    r.update(r.ctx, msg);
}

/// Choose how many recent non-system turns to keep when reactively reducing
/// history after a prompt-too-long rejection (Task 7.5). Defaults to a modest
/// window; when the provider reported a large token overflow we drop more
/// aggressively (smaller window) so a single retry has a real chance of fitting.
/// Pure so it is unit-testable without a live provider.
fn reactiveKeepWindow(gap: ?u64) usize {
    const DEFAULT_WINDOW: usize = 8;
    const AGGRESSIVE_WINDOW: usize = 4;
    // A "large" overflow is one where shaving a handful of recent turns is
    // unlikely to be enough; 20k tokens is roughly several long turns.
    const LARGE_GAP_TOKENS: u64 = 20_000;
    if (gap) |g| {
        if (g >= LARGE_GAP_TOKENS) return AGGRESSIVE_WINDOW;
    }
    return DEFAULT_WINDOW;
}

/// Best-effort progress line announcing a reactive reduction so the host/TUI
/// shows activity instead of a silent stall during the retry. `unit` names what
/// actually shrank -- "messages" for the wire conversation the request body is
/// built from, "turns" for the history view the remaining providers render. The
/// message is built on a small stack buffer; an overflow simply skips the line.
fn emitReactiveCompactionProgress(
    reporter: ?repl.ProgressReporter,
    before: usize,
    after: usize,
    unit: []const u8,
) void {
    const r = reporter orelse return;
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &buf,
        "request too large; reduced the conversation {d} -> {d} {s} and retrying",
        .{ before, after, unit },
    ) catch return;
    r.update(r.ctx, msg);
}

/// Best-effort progress line announcing a max_tokens lowering after a
/// context-overflow rejection (Task 7.6). Mirrors emitReactiveCompactionProgress.
fn emitMaxTokensAdjustProgress(reporter: ?repl.ProgressReporter, before: usize, after: usize) void {
    const r = reporter orelse return;
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &buf,
        "max_tokens exceeded context limit; lowering {d} -> {d} and retrying",
        .{ before, after },
    ) catch return;
    r.update(r.ctx, msg);
}

const ChunkBridge = struct {
    reporter_ctx: *anyopaque,
    emit_fn: *const fn (*anyopaque, []const u8) void,

    fn dispatch(ctx: *anyopaque, chunk: []const u8) void {
        const bridge: *ChunkBridge = @ptrCast(@alignCast(ctx));
        bridge.emit_fn(bridge.reporter_ctx, chunk);
    }
};

/// repl-ux-04: bridges `common.RetryStatusCallback`'s `(?*anyopaque,
/// []const u8)` shape onto `repl.ProgressReporter.update`'s
/// `(*anyopaque, []const u8)` shape, same idiom as `ChunkBridge` above.
/// `callWithAdapterOnce` registers one of these as the process-wide retry
/// sink for the duration of a single adapter call, so a real 503/timeout
/// retry inside the provider's own manual retry loop drives THIS turn's
/// spinner instead of only a synthetic unit test.
const RetryStatusBridge = struct {
    reporter_ctx: *anyopaque,
    update_fn: *const fn (*anyopaque, []const u8) void,

    fn dispatch(ctx: ?*anyopaque, status: []const u8) void {
        const bridge: *RetryStatusBridge = @ptrCast(@alignCast(ctx orelse return));
        bridge.update_fn(bridge.reporter_ctx, status);
    }
};

var debug_llm_log: ?std.Io.File = null;
var debug_llm_log_checked: bool = false;

/// Open (once) the file named by ZCODE_DEBUG_LLM for appending raw model
/// request/response records. Cached so getenv runs once; zero overhead when
/// unset. Mirrors the ZCODE_DEBUG_INPUT pattern in cli/repl_input.zig.
fn debugLlmFile() ?std.Io.File {
    if (debug_llm_log_checked) return debug_llm_log;
    debug_llm_log_checked = true;
    const path = @import("core/env.zig").getenv("ZCODE_DEBUG_LLM") orelse return null;
    if (path.len == 0) return null;
    debug_llm_log = std_io.openAppend(path, 0o600) catch return null;
    return debug_llm_log;
}

/// Append one model-call record when ZCODE_DEBUG_LLM is set: provider+model and
/// request fields, then the verbatim response.raw (so Anthropic's stop_reason +
/// content blocks are visible for diagnosing empty completions). Never logs HTTP
/// headers or the API key -- they are not in scope at this layer. Best-effort.
fn debugLlmLog(allocator: std.mem.Allocator, provider: []const u8, request: types.ModelRequest, response: *const types.ModelResponse) void {
    const log = debugLlmFile() orelse return;
    const record = std.fmt.allocPrint(
        allocator,
        "\n===== LLM CALL {s}/{s} effort={s} max_out={d} tool_choice={s} tools={d} sys_len={d} =====\n" ++
            "--- prompt ---\n{s}\n" ++
            "--- response (text_len={d} tools_len={d} truncated={}) raw ---\n{s}\n",
        .{
            provider,                            request.model,
            @tagName(request.reasoning_effort),  request.max_output_tokens,
            request.tool_choice orelse "(none)", request.tool_schemas.len,
            request.system_prompt.len,           request.prompt,
            response.text.len,                   response.tool_calls_json.len,
            response.truncated,                  response.raw,
        },
    ) catch return;
    defer allocator.free(record);
    _ = log.writeStreamingAll(rt.io, record) catch {};
}

/// Whether this turn's request will go out through the adapter's STREAMING
/// entrypoint (`streamLive`) rather than `send`.
///
/// Read twice, which is why it is a function: `callWithAdapterOnce` branches
/// on it, and `callWithAdapter` sizes its retry budget by it -- the two
/// branches do not have the same retry layers under them, so a budget sized by
/// a stale copy of this predicate would be the wrong number. Every input is
/// fixed for the whole turn, so both reads agree.
///
/// cli-headless-07: a headless `--include-partial-messages` run supplies a
/// reporter that explicitly asks for the provider's per-chunk deltas
/// (`stream_chunks_requested`); without honoring it the flag could never emit a
/// single real `stream_event`, because a non-interactive turn always took
/// `adapter.send`. Keyed on the explicit request, NOT on the mere presence of
/// `emit_stream_chunk`, so a session that turned streaming off still gets the
/// non-streaming path.
///
/// Why `interactive` is no longer part of the answer: a headless (`-p`) turn
/// used to be forced onto `adapter.send`, which collects the whole response in
/// one curl before returning. That made the operator's timeout a
/// TOTAL-TRANSFER cap on the request -- a non-streaming provider sends nothing
/// until generation ends, so a turn that simply took longer than
/// `provider_timeout_ms` was killed and the entire prompt re-sent from
/// scratch, turning one 36s turn into 109s of duplicated work. Streaming is
/// what makes the budget a time-to-first-byte/idle budget instead (see
/// `providers/common.transferBudget`), and it is also the only path that can
/// salvage a half-finished answer rather than throw it away. So headless runs
/// now stream exactly like interactive ones, from the same knob.
///
/// Non-streaming stays one flag away for a provider or proxy that cannot do
/// SSE: `interactive_streaming = false` in config.toml, or `--no-stream` on the
/// command line, which sets it.
fn streamingBranchSelected(
    cfg: *const config_mod.Config,
    current_reporter: ?repl.ProgressReporter,
) bool {
    const chunks_requested = if (current_reporter) |r|
        r.stream_chunks_requested and r.emit_stream_chunk != null
    else
        false;
    return cfg.interactive_streaming or chunks_requested;
}

fn callWithAdapterOnce(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    current_reporter: ?repl.ProgressReporter,
    adapter: *types.ProviderAdapter,
    request: types.ModelRequest,
) !types.ModelResponse {
    // repl-ux-04: register this turn's reporter as the process-wide
    // retry-status sink for the duration of the adapter call below (both
    // branches), so a real 503/timeout retry inside the provider's own
    // manual retry loop shows the reference's escalating retry line on
    // THIS turn's spinner. Cleared unconditionally on return so a
    // background/internal adapter call made afterward (compaction,
    // preprocessing, hook prompts, tool-use summaries) never inherits it.
    var retry_bridge: RetryStatusBridge = undefined;
    if (current_reporter) |r| {
        retry_bridge = .{ .reporter_ctx = r.ctx, .update_fn = r.update };
        common.setGlobalRetryStatusCallback(.{ .ctx = &retry_bridge, .on_retry = RetryStatusBridge.dispatch });
    }
    defer if (current_reporter != null) common.setGlobalRetryStatusCallback(null);

    if (!streamingBranchSelected(cfg, current_reporter)) {
        const response = try adapter.send(allocator, request);
        debugLlmLog(allocator, adapter.name, request, &response);
        return response;
    }

    // SSE tool_use reassembly is now implemented in parseSseToolCalls,
    // so Anthropic streaming works with native tool calls. No need to
    // fall back to non-streaming send() anymore.

    // Build chunk callback bridging reporter to provider
    var chunk_cb: ?common.StreamChunkCallback = null;
    var bridge: ChunkBridge = undefined;
    if (current_reporter) |r| {
        if (r.emit_stream_chunk) |emit| {
            bridge = .{ .reporter_ctx = r.ctx, .emit_fn = emit };
            chunk_cb = .{ .ctx = @ptrCast(&bridge), .cb = ChunkBridge.dispatch };
        }
    }

    // Drop any frames stashed by an earlier round of THIS turn before handing
    // control to the adapter. beginNewRequest only fires once per turn, and an
    // adapter whose streamLive never reaches the curl transport (a `stream`
    // vtable fallback, a mock) would otherwise leave the previous round's
    // stash in place and we would re-parse its tool calls.
    common.clearLastStreamRaw();

    const stream_text = adapter.streamLive(allocator, request, chunk_cb) catch |err| switch (err) {
        error.MissingApiKey => return err,
        // Do NOT silently fall back to a fresh non-streaming request on
        // transport errors. The fallback doubled the latency of every
        // failed streaming attempt: the user saw the first call hang,
        // then (invisibly) a SECOND call hang, with no indication that
        // anything was happening. Better to surface the streaming error
        // immediately so the agent loop can decide whether to retry.
        else => {
            if (current_reporter) |r| {
                if (r.end_stream) |end_fn| end_fn(r.ctx);
            }
            return err;
        },
    };

    // Signal end of streaming to the reporter
    if (current_reporter) |r| {
        if (r.end_stream) |end_fn| end_fn(r.ctx);
    }

    // If streaming completed but returned no visible text, return the
    // empty response rather than silently issuing a second full request
    // via adapter.send(). The silent fallback produced a user-visible
    // "stuck on thinking for minutes" symptom: the spinner would sit on
    // "thinking" while a fresh non-streaming curl ran to completion,
    // with no indication that a second call was even in progress. Real
    // user report was 6 minutes of silence. If the model legitimately
    // produced no content (all thinking tokens, or content that our
    // extractor missed), the agent loop will notice an empty reply and
    // retry via its own visible logic.

    // The bytes the adapter actually received. `streamLive` returns text that
    // has ALREADY been through parseSseText, so the SSE frames -- and with them
    // every native tool_use / delta.tool_calls block, the finish_reason and the
    // reasoning deltas -- are gone from `stream_text`. Running the frame parsers
    // over that extracted text found nothing, so on any provider with reliable
    // native tools (anthropic/openai/openrouter/groq, where the JSON response
    // contract is suppressed) EVERY interactive tool call was dropped: a
    // tool-only turn arrived as empty text and burned the empty-response retry
    // cascade, and a text+tool turn returned only the preamble while the agent
    // narrated work it never performed. The transport stashes the raw body
    // (common.lastStreamRaw) precisely so the frame parsers below run over the
    // same bytes the text came from. Empty stash = a provider that never went
    // through the streaming transport (or a `stream` vtable fallback); parsing
    // the extracted text then is exactly the old behavior.
    const raw_stream = common.lastStreamRaw();
    const frames = if (raw_stream.len > 0) raw_stream else stream_text;

    // An HTTP 200 carrying an error envelope instead of a completion. Some
    // openai-compatible endpoints (kimi/moonshot is the known one) answer an
    // overloaded upstream engine with
    //   {"error":{"message":"The engine is currently overloaded, ..."}}
    // and a 200 status, so nothing in the transport or the status mapping can
    // see it. Every adapter's `send` classifies the body for exactly this
    // reason; `streamLive` has no such step, and the body is not SSE at all,
    // so the whole envelope came back as the assistant's reply -- appended to
    // history and printed as the answer. That was invisible while streaming
    // was interactive-only; it is now the default shape of every turn.
    //
    // Raised as ServerOverloaded so this turn lands in `callWithAdapter`'s
    // transient-error arm, which is the layer that owns retry and backoff on
    // the streaming shape (`send`'s own loop is not under it). Only the
    // `.retryable` class is intercepted: a terminal envelope (bad key, unknown
    // model) is left to surface as text exactly as it does from `send`.
    if (common.classifyErrorBody(allocator, frames) == .retryable) {
        std.log.warn(
            "{s}: streamed a retryable error envelope under HTTP 200; treating the turn as an overload rather than an answer",
            .{adapter.name},
        );
        allocator.free(stream_text);
        return error.ServerOverloaded;
    }

    // Detect truncation from TWO signals so auto-continue kicks in:
    //   1. An explicit `"finish_reason":"length"` in the raw SSE body
    //      (some providers emit it, most don't)
    //   2. A text shape that looks like a mid-sentence cut-off (ends
    //      on a bare letter, unclosed code fence, etc). Moonshot Kimi
    //      is the known offender -- user reported a 44-token stream
    //      ending with "and t" with no finish_reason at all.
    // Without this the agent_runtime truncation_continuations branch
    // never fires for streaming responses and the user sees dangling
    // replies that only recover when they manually prompt "continue".
    // Signal 1 reads the frames (that is where finish_reason lives); signal 2
    // reads the visible text, since it judges the prose shape.
    // Signal 3: the transport salvaged a stalled stream (curl exit 28 under
    // --speed-time/--max-time). Neither signal above can see that -- a stall
    // emits no finish_reason at all, and it can easily end on a sentence
    // boundary the prose heuristic accepts -- so without this a half-finished
    // answer was returned as complete and written to history/session JSONL.
    // It is read into a local because the tool-call refusal below keys off the
    // same answer and the two must agree about the same turn.
    const stream_stalled = common.lastStreamStalled();
    // The prose heuristic is for streams that do not say how they ended. One
    // that carries Anthropic's explicit `"stop_reason":"end_turn"` finished on
    // purpose, however its last line reads: a reply ending on a bare word
    // (a marker, a file name) was taken for a cut-off, a "continue" request
    // went out, and its answer replaced the finished reply on screen.
    const stream_text_suspect = !common.isStreamingResponseEndTurn(frames) and
        common.looksLikeMidSentenceTruncation(stream_text);
    const stream_truncated = common.isStreamingResponseTruncated(frames) or
        stream_text_suspect or
        stream_stalled;

    // Extract tool calls from the SSE stream. Both Anthropic's
    // content_block_start/input_json_delta and OpenAI's delta.tool_calls
    // patterns are handled. Previously tool calls in SSE were dropped
    // entirely, making streaming incompatible with native tool use.
    //
    // Unless the stream stalled. A salvaged partial is a turn the model never
    // got to finish, and its frames can carry a tool call that parses
    // perfectly and still belongs to half a thought: the block after it was
    // cut off, so dispatching what arrived executes real side effects for a
    // plan that was never completed. Worse, agent_runtime only consults
    // `truncated` inside its `parsed.tool_calls.len == 0` branch, so a
    // salvaged stall carrying tool calls skipped the truncation-continuation
    // path entirely and the round was recorded as an ordinary completed one.
    // Fail closed: refuse the batch so the turn lands on that branch, where
    // the continuation asks the model to finish and re-issue the calls.
    const sse_tool_calls = if (stream_stalled)
        try allocator.dupe(u8, "")
    else
        common.parseSseToolCalls(allocator, frames);
    const extractors_mod = @import("providers/extractors.zig");
    // Anthropic streams its extended thinking as thinking_delta /
    // signature_delta frames, which `extractReasoningText` (an OpenAI
    // `reasoning_content` reader) cannot see. The streaming path needs it for
    // the same reason the non-streaming one does: a thinking block has to be
    // echoed back, signature and all, with the tool_result for the same
    // assistant turn.
    var thinking_block = extractors_mod.extractAnthropicThinking(allocator, frames) catch
        extractors_mod.ThinkingBlock{ .thinking = &.{}, .signature = &.{} };
    const reasoning_text = if (thinking_block.thinking.len > 0) blk: {
        break :blk thinking_block.thinking;
    } else blk: {
        allocator.free(thinking_block.thinking);
        thinking_block.thinking = &.{};
        break :blk extractors_mod.extractReasoningText(allocator, frames) catch try allocator.dupe(u8, "");
    };

    // Real usage, when the provider sent it. The stream's `message_start` /
    // `message_delta` frames carry the authoritative counts (input, output and
    // the cache read/creation split); the tokenizer estimate is only a fallback
    // for providers that stream no usage at all. Before this the interactive
    // path always estimated -- and passed `stream_text` where the MODEL ID
    // belongs, so even the estimate used the wrong tokenizer profile.
    const stream_usage = common.extractStreamUsage(allocator, frames);
    const est_input = tokenizer.estimateText(adapter.name, request.model, request.system_prompt) +
        tokenizer.estimateText(adapter.name, request.model, request.prompt);
    const est_output = tokenizer.estimateText(adapter.name, request.model, stream_text);

    const response = types.ModelResponse{
        // The verbatim frames, not the extracted text: ZCODE_DEBUG_LLM records
        // `raw` so stop_reason / content blocks can be inspected when a turn
        // comes back empty, and the extracted text shows neither.
        .raw = try allocator.dupe(u8, frames),
        .text = stream_text,
        .usage_input_tokens = stream_usage.input_tokens orelse est_input,
        .usage_output_tokens = stream_usage.output_tokens orelse est_output,
        .usage_cache_read_tokens = stream_usage.cache_read_input_tokens orelse 0,
        .usage_cache_creation_tokens = stream_usage.cache_creation_input_tokens orelse 0,
        .tool_calls_json = sse_tool_calls,
        .truncated = stream_truncated,
        .reasoning_text = reasoning_text,
        .reasoning_signature = thinking_block.signature,
    };
    debugLlmLog(allocator, adapter.name, request, &response);
    return response;
}

/// Number of consecutive overload (529/503) errors that triggers a configured
/// fallback swap. Exposed so callers (agent_runtime) can word the announcement
/// without importing backoff directly. PRD #534, Phase 7.4.
pub fn maxConsecutiveOverloads() u32 {
    return backoff.MAX_CONSECUTIVE_529;
}

/// Whether the 429 (`RateLimited`) class belongs to `callWithAdapter`'s own
/// retry loop on this turn.
///
/// `isRetriableProviderError` leaves RateLimited out on purpose: on the NESTED
/// shape the adapter's own `send` loop already retries it against
/// `shouldRetryApiError`, honouring `retry-after` /
/// `anthropic-ratelimit-unified-reset`, and this layer letting it through
/// afterwards is what arms provider fallback instead of waiting twice over.
///
/// The STREAMING shape has no such layer under it -- `streamLive` has no retry
/// loop at all -- so with RateLimited non-retriable here a 429 ended the turn
/// on the first response and the documented "retried no sooner than
/// `Retry-After` says" behaviour simply did not exist on that branch. That was
/// invisible while only `--include-partial-messages` reached it; once every
/// headless run streams it is the difference between riding out a rate limit
/// and failing the run. So the class moves down to whichever layer is actually
/// present, and the two shapes behave the same.
fn rateLimitIsThisLoops(shape: env_budgets.CallShape, err: anyerror) bool {
    return shape == .streaming and err == error.RateLimited;
}

pub fn isRetriableProviderError(err: anyerror) bool {
    return switch (err) {
        // ServerOverloaded (529/503) is transient capacity pressure: retry it
        // at the agent level too. It used to map to HttpTransport (retriable
        // here) before the distinct error was introduced; keep that. PRD #534.
        error.HttpTransport, error.ServerOverloaded => true,
        // `HttpStatusCode` is NOT retriable, and used to be listed above.
        //
        // `providers/common.mapHttpStatusError` reaches it only for a 4xx it
        // recognised as nothing else: every transient 4xx already has its own
        // class before the fallthrough (408 -> ConnectionTimeout, 409 ->
        // HttpTransport, 429 -> RateLimited), and a 5xx returns HttpTransport.
        // So what is left is a deterministic client-side schema rejection --
        // a 400 invalid_request, a 422 -- which cannot succeed on replay of
        // the SAME body. The recoverable 400s are also already peeled off
        // ahead of it and handled by CHANGING the request: RequestTooLarge
        // drives reactive compaction, MaxTokensOverflow lowers the output cap.
        //
        // Retrying it anyway is how a tool result containing one stray byte
        // (see `core/json_text.zig`) cost three identical 92 KiB POSTs and
        // ~0.9s of backoff before the run died of the same 400 it started
        // with, with the server's explanation of what was wrong in the body
        // the whole time. Surfacing it on the first response is both faster
        // and the only outcome that reaches the user as a diagnosis.
        error.HttpStatusCode => false,
        // RateLimited propagates immediately to trigger provider fallback
        // instead of wasting minutes retrying a rate-limited endpoint.
        // RequestTooLarge (413 / prompt-too-long) is deliberately NOT retriable
        // through this gate: retrying without first shrinking the request just
        // re-sends the identical oversized payload. Task 7.5 (reactive
        // compaction) intercepts RequestTooLarge in callWithAdapter BEFORE this
        // gate -- it reduces history and retries the reduced request directly,
        // or surfaces the error when nothing more can be dropped. So it never
        // reaches this switch, and leaving it non-retriable here is correct.
        else => false,
    };
}

pub fn providerAdapterOverrides(cfg: *const config_mod.Config, provider_name: []const u8, fallback: bool) providers.AdapterOverrides {
    var api_key: ?[]const u8 = null;
    var base_url: ?[]const u8 = null;

    // Local/Ollama always uses local_base_url when set, regardless of default provider.
    if (!fallback and (std.mem.eql(u8, provider_name, "local") or std.mem.eql(u8, provider_name, "ollama")) and cfg.local_base_url.len > 0) {
        base_url = cfg.local_base_url;
    } else if (fallback) {
        api_key = blankToNull(cfg.fallback_provider_api_key);
        base_url = blankToNull(cfg.fallback_provider_base_url);
    } else if (std.mem.eql(u8, provider_name, cfg.default_provider)) {
        api_key = blankToNull(cfg.provider_api_key);
        base_url = blankToNull(cfg.provider_base_url);
    } else if (cfg.fallback_provider.len > 0 and std.mem.eql(u8, provider_name, cfg.fallback_provider)) {
        api_key = blankToNull(cfg.fallback_provider_api_key);
        base_url = blankToNull(cfg.fallback_provider_base_url);
    }

    return .{
        .api_key = api_key,
        .base_url = base_url,
        .timeout_ms = cfg.provider_timeout_ms,
        // The inner half of the retry budget. Unpinned this is
        // `cfg.provider_retry_count`; with CLAUDE_CODE_MAX_RETRIES set it is
        // the adapter's share of the operator's single budget, so the
        // adapter's own `send` loop and `callWithAdapter`'s turn-level loop
        // cannot multiply it between them -- on either error class, including
        // the 529/503 one every adapter but Anthropic's also retries here
        // (`env_budgets.effectiveTurnBudget`). The share is shape-independent
        // because the adapter is built once per session, before any one call's
        // branch is known, and is only ever SPENT on the non-streaming branch.
        // Every adapter is created through
        // this one function, so the knob is CLI-wide rather than
        // Anthropic-only -- unlike the body knobs in core/wire_limits.zig, it
        // names a count of requests, not a parameter only one provider writes.
        .retry_count = env_budgets.retrySplit(cfg.provider_retry_count).adapter,
    };
}

// --- Audit helper ---

pub fn syncAudit(audit: *logger_mod.AuditLogger, cfg: *const config_mod.Config, allocator: std.mem.Allocator, event: []const u8, payload: []const u8) !void {
    _ = allocator;
    // The logger writes, redacts, chains and ships the entry in one call,
    // so the control-plane copy is what the local line holds.
    const remote: ?logger_mod.Remote = if (cfg.cloud_telemetry_opt_in and cfg.control_plane_url.len > 0)
        .{ .url = cfg.control_plane_url, .token = cfg.control_plane_token }
    else
        null;
    var entry = audit.logEntryVia(event, payload, remote) catch |err| {
        // The logger has already warned (once) and will record the gap at
        // its next successful write. Only `audit_fail_closed` turns a lost
        // record into a failed turn.
        if (audit.fail_closed) {
            std.log.debug("audit write failed: {s}", .{@errorName(err)});
            return error.AuditLogUnwritable;
        }
        return;
    };
    entry.deinit();
}

// --- Progress helpers ---

pub fn emitProgress(reporter: ?repl.ProgressReporter, message: []const u8) void {
    if (reporter) |r| {
        r.update(r.ctx, message);
    }
}

pub fn emitProgressFmt(reporter: ?repl.ProgressReporter, comptime fmt: []const u8, args: anytype) void {
    if (reporter == null) return;
    var buf: [192]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    emitProgress(reporter, msg);
}

// --- Strip echoed tool traces ---

pub fn stripEchoedToolTraces(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    var cursor: usize = 0;
    while (cursor < text.len) {
        const search_start = cursor;
        const tool_marker = findToolTraceStart(text, search_start) orelse {
            try out.appendSlice(text[cursor..]);
            break;
        };

        if (tool_marker > cursor) {
            try out.appendSlice(text[cursor..tool_marker]);
        }

        const block_end = findToolTraceEnd(text, tool_marker);
        cursor = block_end;

        while (cursor < text.len and (text[cursor] == '\n' or text[cursor] == '\r' or text[cursor] == ' ')) {
            cursor += 1;
        }
    }

    const result = std.mem.trim(u8, out.items(), " \t\r\n");
    return allocator.dupe(u8, result);
}

fn findToolTraceStart(text: []const u8, from: usize) ?usize {
    var pos = from;
    while (pos < text.len) {
        const line_start = if (pos == 0 or text[pos - 1] == '\n') pos else blk: {
            const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse return null;
            break :blk nl + 1;
        };
        if (line_start >= text.len) return null;

        const remaining = text[line_start..];
        if (std.mem.startsWith(u8, remaining, "tool=") or
            std.mem.startsWith(u8, remaining, "tool: tool="))
        {
            const nl = std.mem.indexOfScalar(u8, remaining, '\n') orelse return null;
            if (nl + 1 < remaining.len) {
                const next_line = remaining[nl + 1 ..];
                if (std.mem.startsWith(u8, next_line, "args=")) {
                    return line_start;
                }
            }
        }
        const nl = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse return null;
        pos = nl + 1;
    }
    return null;
}

fn findToolTraceEnd(text: []const u8, start: usize) usize {
    const trace_fields = [_][]const u8{ "tool=", "tool: tool=", "args=", "state=", "risk=", "output=" };
    var pos = start;
    while (pos < text.len) {
        const line_start = pos;
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[line_start..nl];

        var is_trace_line = false;
        for (trace_fields) |field| {
            if (std.mem.startsWith(u8, line, field)) {
                is_trace_line = true;
                break;
            }
        }

        if (!is_trace_line) {
            return line_start;
        }

        pos = if (nl < text.len) nl + 1 else text.len;
    }
    return text.len;
}

// --- MCP helpers ---

pub fn getJsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

pub fn getJsonInteger(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |n| n,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

pub fn getJsonFloat(obj: std.json.ObjectMap, key: []const u8) ?f32 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |n| @as(f32, @floatFromInt(n)),
        .number_string => |text| std.fmt.parseFloat(f32, text) catch null,
        else => null,
    };
}

pub fn buildSamplingPrompt(allocator: std.mem.Allocator, params: std.json.ObjectMap) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    const include_context = getJsonString(params, "includeContext") orelse "none";
    if (!std.mem.eql(u8, include_context, "none")) {
        try out.writer().print("Context requested by MCP server: {s}\n\n", .{include_context});
    }

    const messages_val = params.get("messages") orelse return allocator.dupe(u8, "");
    if (messages_val != .array) return allocator.dupe(u8, "");

    for (messages_val.array.items, 0..) |message, idx| {
        if (message != .object) continue;
        const role = getJsonString(message.object, "role") orelse "user";
        const content_val = message.object.get("content") orelse continue;
        const content = try flattenSamplingContent(allocator, content_val);
        defer allocator.free(content);
        if (idx > 0) try out.writer().writeAll("\n\n");
        try out.writer().print("[{s}]\n{s}", .{ role, content });
    }

    return out.toOwnedSlice();
}

pub fn flattenSamplingContent(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return switch (value) {
        .string => |text| allocator.dupe(u8, text),
        .array => |items| blk: {
            var out = std_io.StringBuilder.init(allocator);
            defer out.deinit();
            for (items.items, 0..) |item, idx| {
                const part = flattenSamplingContent(allocator, item) catch continue;
                defer allocator.free(part);
                if (idx > 0 and out.items().len > 0) try out.append('\n');
                try out.appendSlice(part);
            }
            break :blk out.toOwnedSlice();
        },
        .object => |obj| blk: {
            const kind = getJsonString(obj, "type") orelse "";
            if (std.mem.eql(u8, kind, "text")) {
                if (getJsonString(obj, "text")) |text| break :blk allocator.dupe(u8, text);
            }
            if (std.mem.eql(u8, kind, "image")) {
                break :blk std.fmt.allocPrint(allocator, "<image:{s}>", .{getJsonString(obj, "mimeType") orelse "application/octet-stream"});
            }
            if (std.mem.eql(u8, kind, "audio")) {
                break :blk std.fmt.allocPrint(allocator, "<audio:{s}>", .{getJsonString(obj, "mimeType") orelse "application/octet-stream"});
            }
            var buf = std_io.StringBuilder.init(allocator);
            defer buf.deinit();
            try buf.writer().print("{f}", .{std.json.fmt(std.json.Value{ .object = obj }, .{})});
            break :blk buf.toOwnedSlice();
        },
        else => allocator.dupe(u8, ""),
    };
}

pub fn mcpBridgeListRoots(cwd: []const u8, allocator: std.mem.Allocator) ![]mcp_client.RootInfo {
    const root_path = allocator.dupe(u8, cwd) catch try allocator.dupe(u8, cwd);
    defer allocator.free(root_path);
    const uri = try pathToFileUriAlloc(allocator, root_path);
    defer allocator.free(uri);
    const roots = try allocator.alloc(mcp_client.RootInfo, 1);
    roots[0] = .{ .uri = try allocator.dupe(u8, uri), .name = try allocator.dupe(u8, "workspace") };
    return roots;
}

pub fn pathToFileUriAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const component: std.Uri.Component = .{ .raw = path };
    const encoded_path = try std.fmt.allocPrint(allocator, "{f}", .{std.fmt.alt(component, .formatPath)});
    defer allocator.free(encoded_path);
    return std.fmt.allocPrint(allocator, "file://{s}", .{encoded_path});
}

pub fn buildElicitationActionJson(allocator: std.mem.Allocator, raw_action: []const u8, maybe_content_json: ?[]const u8) ![]u8 {
    const action = blk: {
        if (std.ascii.eqlIgnoreCase(raw_action, "accept")) break :blk "accept";
        if (std.ascii.eqlIgnoreCase(raw_action, "decline")) break :blk "decline";
        break :blk "cancel";
    };

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().writeAll("{\"action\":");
    try out.writer().print("{f}", .{std.json.fmt(action, .{})});
    if (maybe_content_json) |content_json| {
        if (std.mem.eql(u8, action, "accept")) {
            try out.writer().writeAll(",\"content\":");
            try out.writer().writeAll(content_json);
        }
    }
    try out.writer().writeByte('}');
    return out.toOwnedSlice();
}

/// The documented Elicitation hook input carried by an MCP
/// `elicitation/create` request: "`mcp_server_name`, `message`, and optional
/// `mode`, `url`, `elicitation_id`, and `requested_schema`". The string fields
/// BORROW from the `std.json.Parsed` the object came out of, so keep it alive;
/// `requested_schema_json` is owned, because the schema is a nested object
/// that has to be re-serialized to travel as payload text.
pub const ElicitationRequestFields = struct {
    message: []const u8 = "",
    mode: []const u8 = "",
    url: []const u8 = "",
    elicitation_id: []const u8 = "",
    requested_schema_json: ?[]u8 = null,

    pub fn deinit(self: *ElicitationRequestFields, allocator: std.mem.Allocator) void {
        if (self.requested_schema_json) |s| allocator.free(s);
        self.requested_schema_json = null;
    }
};

/// Read an `elicitation/create` params object into the hook-visible field set.
/// `mode` defaults to `"form"`, the same default `handleMcpElicitationRequest`
/// applies, so a hook branching on `.mode` sees the mode the request will
/// actually be handled as rather than an absent key.
pub fn parseElicitationRequestFields(
    allocator: std.mem.Allocator,
    params: std.json.ObjectMap,
) !ElicitationRequestFields {
    var out: ElicitationRequestFields = .{
        .message = getJsonString(params, "message") orelse "",
        .mode = getJsonString(params, "mode") orelse "form",
        .url = getJsonString(params, "url") orelse "",
        .elicitation_id = getJsonString(params, "elicitationId") orelse "",
    };
    errdefer out.deinit(allocator);
    if (params.get("requestedSchema")) |schema| {
        if (schema == .object) {
            out.requested_schema_json = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(schema, .{})});
        }
    }
    return out;
}

/// The documented ElicitationResult hook input read back off a resolved
/// elicitation reply (`{"action": ..., "content": {...}}`): "`action`, and
/// optional `mode`, `elicitation_id`, and `content`". `action` borrows from
/// `parsed`; `content_json` is owned.
pub const ElicitationAnswerFields = struct {
    action: []const u8 = "",
    content_json: ?[]u8 = null,

    pub fn deinit(self: *ElicitationAnswerFields, allocator: std.mem.Allocator) void {
        if (self.content_json) |s| allocator.free(s);
        self.content_json = null;
    }
};

pub fn parseElicitationAnswerFields(
    allocator: std.mem.Allocator,
    result: std.json.ObjectMap,
) !ElicitationAnswerFields {
    var out: ElicitationAnswerFields = .{ .action = getJsonString(result, "action") orelse "" };
    errdefer out.deinit(allocator);
    if (result.get("content")) |content| {
        if (content == .object) {
            out.content_json = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(content, .{})});
        }
    }
    return out;
}

pub fn buildElicitationQuestion(allocator: std.mem.Allocator, message: []const u8, title: []const u8, description: []const u8, hint: []const u8) ![]u8 {
    if (description.len > 0 and hint.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}\n{s}\n{s}\n{s}", .{ message, title, description, hint });
    }
    if (description.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}\n{s}\n{s}", .{ message, title, description });
    }
    if (hint.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}\n{s}\n{s}", .{ message, title, hint });
    }
    return std.fmt.allocPrint(allocator, "{s}\n{s}", .{ message, title });
}

// --- MCP request handling ---

pub const McpContext = struct {
    allocator: std.mem.Allocator,
    interactive: bool,
    ask_user_fn: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator, question: []const u8, choices: []const []const u8) anyerror![]u8,
    ask_user_ctx: ?*anyopaque,
    active_model: []const u8,
    reserved_output_tokens: usize,
    callModelFn: *const fn (opaque_self: *anyopaque, request: @import("core/types.zig").ModelRequest) anyerror!@import("core/types.zig").ModelResponse,
    opaque_self: *anyopaque,
    /// URL-mode elicitation tracker (mcp-07). Optional so callers that do not
    /// own a tracker (tests, headless paths) can pass null.
    elicitation_tracker: ?*ElicitationTracker = null,
};

pub fn handleMcpSamplingRequest(ctx: McpContext, params_json: []const u8) ![]u8 {
    const allocator = ctx.allocator;
    const types_mod = @import("core/types.zig");

    if (ctx.interactive and ctx.ask_user_fn != null and ctx.ask_user_ctx != null) {
        const approval = try ctx.ask_user_fn.?(ctx.ask_user_ctx.?, allocator, "Allow connected MCP server to request model sampling?", &.{ "allow", "deny" });
        defer allocator.free(approval);
        if (!std.ascii.eqlIgnoreCase(approval, "allow")) return error.AccessDenied;
    }

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, params_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRequest;

    const system_prompt = getJsonString(parsed.value.object, "systemPrompt") orelse "";
    const requested_max_tokens = getJsonInteger(parsed.value.object, "maxTokens") orelse @as(i64, @intCast(ctx.reserved_output_tokens));
    const max_output_tokens: usize = std.math.cast(usize, @max(@as(i64, 1), requested_max_tokens)) orelse ctx.reserved_output_tokens;
    const temperature = getJsonFloat(parsed.value.object, "temperature") orelse 0.2;
    const prompt = try buildSamplingPrompt(allocator, parsed.value.object);
    defer allocator.free(prompt);

    const request = types_mod.ModelRequest{
        .model = ctx.active_model,
        .system_prompt = system_prompt,
        .prompt = prompt,
        .max_output_tokens = max_output_tokens,
        .temperature = temperature,
        .tool_schemas = &.{},
    };

    const response = try ctx.callModelFn(ctx.opaque_self, request);
    defer allocator.free(response.raw);
    defer allocator.free(response.text);
    defer if (response.tool_calls_json.len > 0) allocator.free(response.tool_calls_json);

    if (ctx.interactive and ctx.ask_user_fn != null and ctx.ask_user_ctx != null) {
        const preview = if (response.text.len > 400) response.text[0..400] else response.text;
        const question = try std.fmt.allocPrint(allocator, "Allow MCP server to receive this sampled response?\n{s}", .{preview});
        defer allocator.free(question);
        const approval = try ctx.ask_user_fn.?(ctx.ask_user_ctx.?, allocator, question, &.{ "allow", "deny" });
        defer allocator.free(approval);
        if (!std.ascii.eqlIgnoreCase(approval, "allow")) return error.AccessDenied;
    }

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().writeAll("{\"model\":");
    try out.writer().print("{f}", .{std.json.fmt(ctx.active_model, .{})});
    try out.writer().writeAll(",\"stopReason\":");
    try out.writer().print("{f}", .{std.json.fmt(if (response.truncated) "maxTokens" else "endTurn", .{})});
    try out.writer().writeAll(",\"role\":\"assistant\",\"content\":{\"type\":\"text\",\"text\":");
    try out.writer().print("{f}", .{std.json.fmt(response.text, .{})});
    try out.writer().writeAll("}}");
    return out.toOwnedSlice();
}

pub fn handleMcpElicitationRequest(ctx: McpContext, params_json: []const u8) ![]u8 {
    const allocator = ctx.allocator;
    // A run with no dialog to show has nobody to ask, so the only honest
    // answer is the protocol's own refusal. This used to raise
    // `error.AccessDenied` instead, and an error here left the request
    // UNANSWERED: the server kept waiting on its own stdin for a reply that
    // never came while zcode went on writing unrelated requests down the same
    // pipe, so every `-p` run against a server that elicits stalled until the
    // server's internal timeout and then reported a transport failure.
    //
    // `decline` rather than `cancel` because it is the documented refusal --
    // the Elicitation hook contract spells the same outcome "The server
    // receives the same `decline`" for every way a hook can refuse -- and it
    // is fail-closed either way: no field values are handed to the server.
    // A hook that wants to answer in a headless run does so BEFORE this,
    // through the Elicitation event (see agent_runtime's elicitation bridge);
    // this is the floor for a run that configured no such hook.
    if (!ctx.interactive or ctx.ask_user_fn == null or ctx.ask_user_ctx == null) {
        return buildElicitationActionJson(allocator, "decline", null);
    }

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, allocator, params_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRequest;

    const mode = getJsonString(parsed.value.object, "mode") orelse "form";
    const message = getJsonString(parsed.value.object, "message") orelse "This MCP server needs more information.";

    if (std.mem.eql(u8, mode, "url")) {
        const url = getJsonString(parsed.value.object, "url") orelse return error.InvalidRequest;
        // URL elicitations may complete out-of-band via a
        // `notifications/elicitation/complete`. Record the id so the
        // completion handler can match it (mcp-07).
        if (ctx.elicitation_tracker) |tracker| {
            if (getJsonString(parsed.value.object, "elicitationId")) |eid| tracker.note(eid) catch {};
        }
        const question = try std.fmt.allocPrint(allocator, "{s}\nTarget URL: {s}", .{ message, url });
        defer allocator.free(question);
        const answer = try ctx.ask_user_fn.?(ctx.ask_user_ctx.?, allocator, question, &.{ "accept", "decline", "cancel" });
        defer allocator.free(answer);
        return buildElicitationActionJson(allocator, answer, null);
    }

    const schema_val = parsed.value.object.get("requestedSchema") orelse return buildElicitationActionJson(allocator, "accept", "{}");
    if (schema_val != .object) return error.InvalidRequest;
    const content_json = try collectElicitationFormResponse(
        .{ .allocator = allocator, .ask_user_fn = ctx.ask_user_fn.?, .ask_user_ctx = ctx.ask_user_ctx.? },
        message,
        schema_val.object,
    );
    defer allocator.free(content_json);
    return buildElicitationActionJson(allocator, "accept", content_json);
}

// --- Elicitation form handling ---

pub const ElicitationContext = struct {
    allocator: std.mem.Allocator,
    ask_user_fn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, question: []const u8, choices: []const []const u8) anyerror![]u8,
    ask_user_ctx: *anyopaque,
};

pub fn collectElicitationFormResponse(ectx: ElicitationContext, message: []const u8, schema: std.json.ObjectMap) ![]u8 {
    const allocator = ectx.allocator;
    const properties_val = schema.get("properties") orelse return allocator.dupe(u8, "{}");
    if (properties_val != .object) return allocator.dupe(u8, "{}");

    var required_names = std.StringHashMap(void).init(allocator);
    defer required_names.deinit();
    if (schema.get("required")) |required_val| {
        if (required_val == .array) {
            for (required_val.array.items) |item| {
                if (item == .string) try required_names.put(item.string, {});
            }
        }
    }

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().writeByte('{');

    var iterator = properties_val.object.iterator();
    var first = true;
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const key = entry.key_ptr.*;
        const property = entry.value_ptr.object;
        const required = required_names.contains(key);
        const encoded = try promptForElicitationField(ectx, message, key, property, required);
        defer if (encoded) |value| allocator.free(value);
        if (encoded == null) continue;
        if (!first) try out.writer().writeByte(',');
        first = false;
        try out.writer().print("{f}", .{std.json.fmt(key, .{})});
        try out.writer().writeByte(':');
        try out.writer().writeAll(encoded.?);
    }

    try out.writer().writeByte('}');
    return out.toOwnedSlice();
}

pub fn promptForElicitationField(ectx: ElicitationContext, message: []const u8, key: []const u8, property: std.json.ObjectMap, required: bool) !?[]u8 {
    const allocator = ectx.allocator;
    const title = getJsonString(property, "title") orelse key;
    const description = getJsonString(property, "description") orelse "";
    const schema_type = getJsonString(property, "type") orelse "string";

    if (property.get("enum")) |enum_val| {
        if (enum_val == .array) {
            const choice = try askEnumField(ectx, message, title, description, enum_val.array.items, required);
            defer if (choice) |value| allocator.free(value);
            if (choice == null) return null;
            return @as(?[]u8, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(choice.?, .{})}));
        }
    }

    if (property.get("oneOf")) |one_of_val| {
        if (one_of_val == .array) {
            const choice = try askOneOfField(ectx, message, title, description, one_of_val.array.items, required);
            defer if (choice) |value| allocator.free(value);
            if (choice == null) return null;
            return @as(?[]u8, choice.?);
        }
    }

    if (std.mem.eql(u8, schema_type, "boolean")) {
        const default_value = if (property.get("default")) |default_val|
            switch (default_val) {
                .bool => |value| value,
                else => false,
            }
        else
            false;
        const question = try buildElicitationQuestion(allocator, message, title, description, if (default_value) "default=true" else "default=false");
        defer allocator.free(question);
        const choices = if (required) &[_][]const u8{ "true", "false" } else &[_][]const u8{ "true", "false", "skip" };
        const answer = try ectx.ask_user_fn(ectx.ask_user_ctx, allocator, question, choices);
        defer allocator.free(answer);
        if (!required and std.ascii.eqlIgnoreCase(answer, "skip")) return null;
        return @as(?[]u8, try allocator.dupe(u8, if (std.ascii.eqlIgnoreCase(answer, "true")) "true" else "false"));
    }

    if (std.mem.eql(u8, schema_type, "integer") or std.mem.eql(u8, schema_type, "number")) {
        const guidance = if (std.mem.eql(u8, schema_type, "integer")) "enter an integer" else "enter a number";
        var attempt: u8 = 0;
        while (attempt < 3) : (attempt += 1) {
            const question = try buildElicitationQuestion(allocator, message, title, description, guidance);
            defer allocator.free(question);
            const answer = try ectx.ask_user_fn(ectx.ask_user_ctx, allocator, question, &.{});
            defer allocator.free(answer);
            const trimmed = std.mem.trim(u8, answer, " \t\r\n");
            if (trimmed.len == 0) {
                if (!required) return null;
                continue;
            }
            if (std.mem.eql(u8, schema_type, "integer")) {
                _ = std.fmt.parseInt(i64, trimmed, 10) catch continue;
            } else {
                _ = std.fmt.parseFloat(f64, trimmed) catch continue;
            }
            return @as(?[]u8, try allocator.dupe(u8, trimmed));
        }
        return error.InvalidArgument;
    }

    if (std.mem.eql(u8, schema_type, "array")) {
        if (property.get("items")) |items_val| {
            if (items_val == .object) {
                // Multiselect: when the array items carry an `enum` (or
                // `anyOf` of consts), every comma-separated answer value must
                // be one of those enum members. The previous implementation
                // computed `choices_json` and then discarded it, accepting any
                // free-text -- this validates each value against the enum and
                // retries up to 3 times, matching the reference checkbox UI's
                // restrict-to-enum semantics (mcp-07).
                const enum_items: []const std.json.Value = if (items_val.object.get("enum")) |enum_values|
                    (if (enum_values == .array) enum_values.array.items else &.{})
                else if (items_val.object.get("anyOf")) |any_of|
                    (if (any_of == .array) any_of.array.items else &.{})
                else
                    &.{};

                var attempt: u8 = 0;
                while (attempt < 3) : (attempt += 1) {
                    const hint = if (enum_items.len > 0) "comma-separated subset of allowed values" else "comma-separated values";
                    const question = try buildElicitationQuestion(allocator, message, title, description, hint);
                    defer allocator.free(question);
                    const answer = try ectx.ask_user_fn(ectx.ask_user_ctx, allocator, question, &.{});
                    defer allocator.free(answer);
                    const trimmed = std.mem.trim(u8, answer, " \t\r\n");
                    if (trimmed.len == 0) {
                        if (required) {
                            if (attempt + 1 < 3) continue;
                            return error.InvalidArgument;
                        }
                        return null;
                    }

                    var arr_out = std_io.StringBuilder.init(allocator);
                    defer arr_out.deinit();
                    try arr_out.writer().writeByte('[');
                    var parts = std.mem.splitScalar(u8, trimmed, ',');
                    var arr_first = true;
                    var invalid = false;
                    while (parts.next()) |part_raw| {
                        const part = std.mem.trim(u8, part_raw, " \t\r\n");
                        if (part.len == 0) continue;
                        if (enum_items.len > 0 and !enumContainsString(enum_items, part)) {
                            invalid = true;
                            break;
                        }
                        if (!arr_first) try arr_out.writer().writeByte(',');
                        arr_first = false;
                        try arr_out.writer().print("{f}", .{std.json.fmt(part, .{})});
                    }
                    if (invalid) continue;
                    try arr_out.writer().writeByte(']');
                    return @as(?[]u8, try arr_out.toOwnedSlice());
                }
                return error.InvalidArgument;
            }
        }
    }

    // Datetime: a string field declaring `format: "date-time"` must parse as
    // ISO-8601; reject and retry up to 3 times. Mirrors the reference's
    // datetime helper (mcp-07).
    if (std.mem.eql(u8, schema_type, "string")) {
        const format = getJsonString(property, "format") orelse "";
        if (std.mem.eql(u8, format, "date-time")) {
            var attempt: u8 = 0;
            while (attempt < 3) : (attempt += 1) {
                const question = try buildElicitationQuestion(allocator, message, title, description, "ISO-8601 date-time, e.g. 2026-05-29T12:00:00Z");
                defer allocator.free(question);
                const answer = try ectx.ask_user_fn(ectx.ask_user_ctx, allocator, question, &.{});
                defer allocator.free(answer);
                const trimmed = std.mem.trim(u8, answer, " \t\r\n");
                if (trimmed.len == 0) {
                    if (!required) return null;
                    continue;
                }
                if (!isIso8601DateTime(trimmed)) continue;
                return @as(?[]u8, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(trimmed, .{})}));
            }
            return error.InvalidArgument;
        }
    }

    const default_hint = if (property.get("default")) |default_val|
        switch (default_val) {
            .string => |text| text,
            else => "",
        }
    else
        "";
    var attempt: u8 = 0;
    while (attempt < 3) : (attempt += 1) {
        const question = try buildElicitationQuestion(allocator, message, title, description, default_hint);
        defer allocator.free(question);
        const answer = try ectx.ask_user_fn(ectx.ask_user_ctx, allocator, question, &.{});
        defer allocator.free(answer);
        const trimmed = std.mem.trim(u8, answer, " \t\r\n");
        if (trimmed.len == 0) {
            if (default_hint.len > 0) return @as(?[]u8, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(default_hint, .{})}));
            if (!required) return null;
            continue;
        }
        return @as(?[]u8, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(trimmed, .{})}));
    }
    return error.InvalidArgument;
}

fn askEnumField(ectx: ElicitationContext, message: []const u8, title: []const u8, description: []const u8, items: []const std.json.Value, required: bool) !?[]u8 {
    const allocator = ectx.allocator;
    var choices = std.array_list.Managed([]const u8).init(allocator);
    defer choices.deinit();
    for (items) |item| {
        if (item == .string) try choices.append(item.string);
    }
    if (!required) try choices.append("skip");
    const question = try buildElicitationQuestion(allocator, message, title, description, "");
    defer allocator.free(question);
    const answer = try ectx.ask_user_fn(ectx.ask_user_ctx, allocator, question, choices.items);
    defer allocator.free(answer);
    if (!required and std.ascii.eqlIgnoreCase(answer, "skip")) return null;
    return @as(?[]u8, try allocator.dupe(u8, answer));
}

fn askOneOfField(ectx: ElicitationContext, message: []const u8, title: []const u8, description: []const u8, items: []const std.json.Value, required: bool) !?[]u8 {
    const allocator = ectx.allocator;
    var labels = std.array_list.Managed([]const u8).init(allocator);
    defer labels.deinit();
    var encoded_values = std.array_list.Managed([]u8).init(allocator);
    defer {
        for (encoded_values.items) |value| allocator.free(value);
        encoded_values.deinit();
    }

    for (items) |item| {
        if (item != .object) continue;
        const label = getJsonString(item.object, "title") orelse getJsonString(item.object, "const") orelse continue;
        try labels.append(label);
        const encoded = if (item.object.get("const")) |const_val|
            try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(const_val, .{})})
        else
            try allocator.dupe(u8, "null");
        try encoded_values.append(encoded);
    }
    if (!required) try labels.append("skip");

    const question = try buildElicitationQuestion(allocator, message, title, description, "");
    defer allocator.free(question);
    const answer = try ectx.ask_user_fn(ectx.ask_user_ctx, allocator, question, labels.items);
    defer allocator.free(answer);
    if (!required and std.ascii.eqlIgnoreCase(answer, "skip")) return null;

    for (labels.items, 0..) |label, idx| {
        if (std.mem.eql(u8, label, answer) and idx < encoded_values.items.len) {
            return @as(?[]u8, try allocator.dupe(u8, encoded_values.items[idx]));
        }
    }
    return error.InvalidArgument;
}

/// True when `items` (a JSON array of enum members) contains a string member
/// byte-equal to `needle`. Non-string members never match.
fn enumContainsString(items: []const std.json.Value, needle: []const u8) bool {
    for (items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, needle)) return true;
    }
    return false;
}

/// Minimal ISO-8601 date-time validator: `YYYY-MM-DDThh:mm:ss` with an
/// optional fractional second (`.sss`) and an optional zone (`Z` or
/// `+hh:mm` / `-hh:mm`). zcode has no full date parser, so this checks shape
/// and field ranges rather than constructing a calendar value. Good enough to
/// reject obvious garbage (`not-a-date`) and accept canonical timestamps like
/// `2026-05-29T12:00:00Z`.
pub fn isIso8601DateTime(value: []const u8) bool {
    // Minimum: 2026-05-29T12:00:00 = 19 chars.
    if (value.len < 19) return false;
    if (!(value[4] == '-' and value[7] == '-')) return false;
    if (!(value[10] == 'T' or value[10] == 't' or value[10] == ' ')) return false;
    if (!(value[13] == ':' and value[16] == ':')) return false;

    const year = parseFixedDigits(value[0..4]) orelse return false;
    const month = parseFixedDigits(value[5..7]) orelse return false;
    const day = parseFixedDigits(value[8..10]) orelse return false;
    const hour = parseFixedDigits(value[11..13]) orelse return false;
    const minute = parseFixedDigits(value[14..16]) orelse return false;
    const second = parseFixedDigits(value[17..19]) orelse return false;
    if (year < 1 or month < 1 or month > 12 or day < 1 or day > 31) return false;
    if (hour > 23 or minute > 59 or second > 60) return false; // 60 allows a leap second

    var idx: usize = 19;
    // Optional fractional seconds: a dot followed by 1+ digits.
    if (idx < value.len and value[idx] == '.') {
        idx += 1;
        const frac_start = idx;
        while (idx < value.len and std.ascii.isDigit(value[idx])) idx += 1;
        if (idx == frac_start) return false; // dot with no digits
    }

    // Optional timezone: end-of-string (naive), 'Z', or +/-hh:mm.
    if (idx == value.len) return true;
    if (value[idx] == 'Z' or value[idx] == 'z') return idx + 1 == value.len;
    if (value[idx] == '+' or value[idx] == '-') {
        // Need exactly "+hh:mm" or "+hhmm".
        const rest = value[idx + 1 ..];
        if (rest.len == 5 and rest[2] == ':') {
            const tz_h = parseFixedDigits(rest[0..2]) orelse return false;
            const tz_m = parseFixedDigits(rest[3..5]) orelse return false;
            return tz_h <= 23 and tz_m <= 59;
        }
        if (rest.len == 4) {
            const tz_h = parseFixedDigits(rest[0..2]) orelse return false;
            const tz_m = parseFixedDigits(rest[2..4]) orelse return false;
            return tz_h <= 23 and tz_m <= 59;
        }
        return false;
    }
    return false;
}

fn parseFixedDigits(slice: []const u8) ?u32 {
    var out: u32 = 0;
    for (slice) |c| {
        if (!std.ascii.isDigit(c)) return null;
        out = out * 10 + (c - '0');
    }
    return out;
}

// --- Elicitation completion notifications (mcp-07) ---

/// Tracks URL-mode elicitations that are awaiting an out-of-band
/// `notifications/elicitation/complete`. zcode's elicitation bridge is
/// synchronous, so this is a thin id-set rather than the reference's full
/// queued-dialog state machine: `note` records an id when a URL elicitation is
/// created, and `markComplete` clears it when the matching completion
/// notification arrives. Unknown ids are ignored without error, matching
/// `elicitationHandler.ts:173-207`.
pub const ElicitationTracker = struct {
    pending: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) ElicitationTracker {
        return .{ .pending = std.StringHashMap(void).init(allocator) };
    }

    pub fn deinit(self: *ElicitationTracker) void {
        var it = self.pending.keyIterator();
        while (it.next()) |key| self.pending.allocator.free(key.*);
        self.pending.deinit();
    }

    /// Record `id` as a pending URL elicitation. Idempotent: a repeated id
    /// does not allocate a second key.
    pub fn note(self: *ElicitationTracker, id: []const u8) !void {
        if (id.len == 0) return;
        if (self.pending.contains(id)) return;
        const key = try self.pending.allocator.dupe(u8, id);
        errdefer self.pending.allocator.free(key);
        try self.pending.put(key, {});
    }

    pub fn isPending(self: *const ElicitationTracker, id: []const u8) bool {
        return self.pending.contains(id);
    }

    /// Mark the elicitation `id` complete. Returns true when `id` matched a
    /// pending elicitation (and was cleared), false when the id was unknown
    /// (ignored without error, per the reference).
    pub fn markComplete(self: *ElicitationTracker, id: []const u8) bool {
        const entry = self.pending.fetchRemove(id) orelse return false;
        self.pending.allocator.free(entry.key);
        return true;
    }
};

/// Extract the `elicitationId` from a `notifications/elicitation/complete`
/// params payload. Returns a slice into `parsed` (the caller owns `parsed`);
/// null when the field is absent or not a string. The reference schema names
/// the field `elicitationId` (elicitationHandler.ts:173-207).
pub fn parseElicitationCompleteId(params: std.json.ObjectMap) ?[]const u8 {
    return getJsonString(params, "elicitationId");
}

// --- Session management ---

const session_bundles = @import("session/bundles.zig");
const agents_mod = @import("core/agents.zig");
const permission_rules_mod = @import("core/permission_rules.zig");

pub fn forkSessionImpl(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    session_id: *[]u8,
    history: *const History,
    snapshot: *@import("core/types.zig").SessionSnapshot,
    label: ?[]const u8,
) ![]u8 {
    const conversation_summary = blk: {
        var loaded = store.load(session_id.*) catch |err| switch (err) {
            error.FileNotFound => break :blk try allocator.dupe(u8, ""),
            else => return err,
        };
        defer loaded.deinit(allocator);
        break :blk try allocator.dupe(u8, loaded.conversation_summary);
    };
    defer allocator.free(conversation_summary);

    const forked = try session_bundles.forkSessionFromState(
        allocator,
        store,
        session_id.*,
        history.view(),
        snapshot,
        conversation_summary,
        label,
    );
    errdefer allocator.free(forked.session_id);
    defer {
        allocator.free(forked.source_session_id);
        allocator.free(forked.label);
    }

    const message = try std.fmt.allocPrint(
        allocator,
        "forked session {s} -> {s} label={s}",
        .{ forked.source_session_id, forked.session_id, forked.label },
    );

    allocator.free(session_id.*);
    session_id.* = forked.session_id;
    return message;
}

/// `workspace_restored_out`, when given, reports whether the working tree was
/// actually rolled back (repl-slash-05). It is false for a checkpoint that
/// carries no workspace capture: the conversation is restored, the tree is
/// untouched, and the caller must say so rather than claim a code restore.
pub fn restoreCheckpointImpl(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    cwd: []const u8,
    session_id: *[]u8,
    history: *History,
    snapshot: *@import("core/types.zig").SessionSnapshot,
    checkpoint_id: ?[]const u8,
    workspace_restored_out: ?*bool,
) ![]u8 {
    var restored = try session_bundles.undoToCheckpoint(
        allocator,
        store,
        cwd,
        session_id.*,
        checkpoint_id,
    );
    defer restored.deinit(allocator);
    if (workspace_restored_out) |out| out.* = restored.workspace_restored;

    var loaded = try store.load(restored.session_id);
    defer loaded.deinit(allocator);

    // Same stage-then-commit pattern as /resume in repl_commands.zig:
    // build every new allocation into scratch locals so any OOM
    // during the restore leaves the runtime's snapshot / history /
    // session_id exactly as they were. Previously the function freed
    // history content and snapshot BEFORE cloning the new state,
    // leaving partial state on OOM: new id dangling, history
    // truncated, snapshot freed.

    const new_id = try allocator.dupe(u8, loaded.id);
    errdefer allocator.free(new_id);

    const new_snapshot = try cloneSnapshot(allocator, &loaded.snapshot);
    var snapshot_committed = false;
    errdefer if (!snapshot_committed) freeSnapshot(allocator, new_snapshot);

    // Stage the new history first. replaceWith is fallible but atomic:
    // on OOM the existing history is left intact and the new_id /
    // new_snapshot errdefers above unwind cleanly. The session id and
    // snapshot swaps that follow are infallible.
    try history.replaceWith(loaded.history);

    // ---- Commit: no more fallible operations from here on. ----
    allocator.free(session_id.*);
    session_id.* = new_id;

    freeSnapshot(allocator, snapshot.*);
    snapshot.* = new_snapshot;
    snapshot_committed = true;

    if (restored.backup_checkpoint_id) |backup_id| {
        return std.fmt.allocPrint(
            allocator,
            "restored checkpoint {s} -> session {s} backup={s}",
            .{ restored.checkpoint_id, restored.session_id, backup_id },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "restored checkpoint {s} -> session {s}",
        .{ restored.checkpoint_id, restored.session_id },
    );
}

pub fn activateAgentByNameImpl(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    raw_name: []const u8,
    active_agent: *?agents_mod.AgentSpec,
    active_provider: *[]u8,
    active_model: *[]u8,
    agent_previous_provider: *?[]u8,
    agent_previous_model: *?[]u8,
    permission_rules: ?*const permission_rules_mod.Store,
    /// Whether the definition's `model:` field may move this runtime's
    /// provider/model. False for a spawned subagent under
    /// `CLAUDE_CODE_SUBAGENT_MODEL_FORCE`, where "Claude Code ignores the
    /// `model` field in subagent definitions" -- and ignoring it has to mean
    /// never applying it, not applying it and overwriting it afterwards: the
    /// field takes a `provider/model` token, so the provider half would
    /// survive the overwrite and leave the child pointed at a provider the
    /// operator's forced model does not live on.
    apply_frontmatter_model: bool,
) ![]u8 {
    const requested = std.mem.trim(u8, raw_name, " \t\r\n");
    if (requested.len == 0) return allocator.dupe(u8, "usage: /agent <name>|none|current");
    if (std.mem.eql(u8, requested, "none") or std.mem.eql(u8, requested, "off") or std.mem.eql(u8, requested, "clear")) {
        return clearActiveAgentImpl(allocator, active_agent, active_provider, active_model, agent_previous_provider, agent_previous_model);
    }

    // Permission gate: a deny rule `Agent(<type>)` blocks the agent from being
    // activated or spawned (permissions-15). Exact-match on the agent type.
    if (permission_rules) |rules| {
        if (rules.isAgentDenied(cwd, requested)) {
            return std.fmt.allocPrint(allocator, "agent type '{s}' is denied by a permission rule", .{requested});
        }
    }

    var agent = (try agents_mod.findByName(allocator, cwd, requested)) orelse {
        return std.fmt.allocPrint(allocator, "agent not found: {s}", .{requested});
    };
    // Owned here until it becomes `active_agent`. The errdefer used to stay
    // armed after the explicit deinits below (freeing it twice) and after
    // the hand-off (freeing the active agent if the final message failed).
    var agent_owned = true;
    errdefer if (agent_owned) agent.deinit(allocator);

    clearActiveAgentInternalImpl(allocator, active_agent, active_provider, active_model, agent_previous_provider, agent_previous_model);
    const model_applied = agent.model.len > 0 and apply_frontmatter_model;
    if (model_applied) {
        try captureCurrentModelForAgentImpl(allocator, active_provider.*, active_model.*, agent_previous_provider, agent_previous_model);
        try applyModelTokenImpl(allocator, agent.model, active_provider, active_model);
    }

    const model_display = if (model_applied)
        agent.model
    else if (agent.model.len > 0)
        // The field is present and was deliberately not applied, so the
        // activation line says so rather than naming a model the run is not
        // on.
        "<ignored>"
    else
        "<inherit>";
    const mode_display = agents_mod.modeName(agent.mode);
    active_agent.* = agent;
    agent_owned = false;
    return std.fmt.allocPrint(allocator, "activated agent {s} mode={s} model={s}", .{ active_agent.*.?.name, mode_display, model_display });
}

pub fn clearActiveAgentImpl(
    allocator: std.mem.Allocator,
    active_agent: *?agents_mod.AgentSpec,
    active_provider: *[]u8,
    active_model: *[]u8,
    agent_previous_provider: *?[]u8,
    agent_previous_model: *?[]u8,
) ![]u8 {
    if (active_agent.* == null) return allocator.dupe(u8, "no active agent");
    const name = active_agent.*.?.name;
    const msg = try std.fmt.allocPrint(allocator, "cleared agent {s}", .{name});
    clearActiveAgentInternalImpl(allocator, active_agent, active_provider, active_model, agent_previous_provider, agent_previous_model);
    return msg;
}

pub fn clearActiveAgentInternalImpl(
    allocator: std.mem.Allocator,
    active_agent: *?agents_mod.AgentSpec,
    active_provider: *[]u8,
    active_model: *[]u8,
    agent_previous_provider: *?[]u8,
    agent_previous_model: *?[]u8,
) void {
    if (active_agent.*) |*agent| {
        agent.deinit(allocator);
        active_agent.* = null;
    }

    if (agent_previous_provider.*) |prev| {
        allocator.free(active_provider.*);
        active_provider.* = prev;
        agent_previous_provider.* = null;
    }
    if (agent_previous_model.*) |prev| {
        allocator.free(active_model.*);
        active_model.* = prev;
        agent_previous_model.* = null;
    }
}

fn captureCurrentModelForAgentImpl(
    allocator: std.mem.Allocator,
    active_provider: []const u8,
    active_model: []const u8,
    agent_previous_provider: *?[]u8,
    agent_previous_model: *?[]u8,
) !void {
    if (agent_previous_provider.* == null) {
        agent_previous_provider.* = try allocator.dupe(u8, active_provider);
    }
    if (agent_previous_model.* == null) {
        agent_previous_model.* = try allocator.dupe(u8, active_model);
    }
}

pub fn applyModelTokenImpl(
    allocator: std.mem.Allocator,
    raw: []const u8,
    active_provider: *[]u8,
    active_model: *[]u8,
) !void {
    const token = std.mem.trim(u8, raw, " \t\r\n");
    if (token.len == 0) return;

    if (std.mem.indexOfScalar(u8, token, '/')) |slash_idx| {
        const maybe_provider = std.mem.trim(u8, token[0..slash_idx], " \t");
        const maybe_model = std.mem.trim(u8, token[slash_idx + 1 ..], " \t");
        if (maybe_provider.len > 0 and maybe_model.len > 0 and isKnownProviderName(maybe_provider)) {
            const next_provider = try allocator.dupe(u8, maybe_provider);
            const next_model = try allocator.dupe(u8, maybe_model);
            allocator.free(active_provider.*);
            allocator.free(active_model.*);
            active_provider.* = next_provider;
            active_model.* = next_model;
            return;
        }
    }

    const next_model = try allocator.dupe(u8, token);
    allocator.free(active_model.*);
    active_model.* = next_model;
}

// --- Utility helpers ---

pub fn isShortFollowUp(prompt: []const u8) bool {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 80) return false;
    var lower_buf: [96]u8 = undefined;
    const len = @min(trimmed.len, lower_buf.len);
    for (0..len) |i| {
        lower_buf[i] = std.ascii.toLower(trimmed[i]);
    }
    const lower = lower_buf[0..len];
    if (std.mem.indexOf(u8, lower, "keep going") != null) return true;
    if (std.mem.indexOf(u8, lower, "go on") != null) return true;
    if (looksLikeShortOptionSelection(lower, "first one")) return true;
    if (looksLikeShortOptionSelection(lower, "1st one")) return true;
    if (looksLikeShortOptionSelection(lower, "option 1")) return true;
    if (looksLikeShortOptionSelection(lower, "second one")) return true;
    if (looksLikeShortOptionSelection(lower, "2nd one")) return true;
    if (looksLikeShortOptionSelection(lower, "option 2")) return true;
    const follow_ups = [_][]const u8{
        "yes",      "no",       "y",       "n",
        "ok",       "okay",     "sure",    "continue",
        "approve",  "deny",     "cancel",  "confirm",
        "go ahead", "do it",    "proceed", "accepted",
        "approved", "rejected", "skip",    "done",
        "next",     "stop",     "agree",   "disagree",
        "yep",      "nope",     "yeah",    "nah",
        "right",    "correct",  "1",       "2",
        "3",        "4",        "true",    "false",
    };
    for (follow_ups) |f| {
        if (std.mem.eql(u8, lower, f)) return true;
    }
    return false;
}

fn looksLikeShortOptionSelection(lower: []const u8, marker: []const u8) bool {
    if (std.mem.indexOf(u8, lower, marker) == null) return false;
    if (std.mem.eql(u8, lower, marker)) return true;
    const prefixes = [_][]const u8{
        "yes",
        "y ",
        "ok",
        "okay",
        "sure",
        "do ",
        "do the ",
        "lets do ",
        "let's do ",
        "go with ",
        "choose ",
        "pick ",
        "start ",
        "implement ",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, lower, prefix)) return true;
    }
    return false;
}

pub fn isKnownProviderName(name: []const u8) bool {
    return std.mem.eql(u8, name, "openai") or
        std.mem.eql(u8, name, "openai-compatible") or
        std.mem.eql(u8, name, "deepseek") or
        std.mem.eql(u8, name, "anthropic") or
        std.mem.eql(u8, name, "gemini") or
        std.mem.eql(u8, name, "local") or
        std.mem.eql(u8, name, "groq") or
        std.mem.eql(u8, name, "openrouter") or
        std.mem.eql(u8, name, "azure") or
        std.mem.eql(u8, name, "mock");
}

pub fn blankToNull(value: []const u8) ?[]const u8 {
    if (value.len == 0) return null;
    return value;
}

pub fn displayValueOr(value: []const u8, fallback: []const u8) []const u8 {
    if (value.len == 0) return fallback;
    return value;
}

const testing = std.testing;
test "allocEmptySnapshot zeroed" {
    const alloc = testing.allocator;
    const s = try allocEmptySnapshot(alloc);
    defer freeSnapshot(alloc, s);
    try testing.expectEqual(@as(usize, 0), s.facts.len);
}
test "blankToNull" {
    try testing.expect(blankToNull("") == null);
    try testing.expectEqualStrings("x", blankToNull("x").?);
}
test "displayValueOr" {
    try testing.expectEqualStrings("d", displayValueOr("", "d"));
}
test "isShortFollowUp recognizes option selections and keep-going prompts" {
    try testing.expect(isShortFollowUp("continue"));
    try testing.expect(isShortFollowUp("yes first one"));
    try testing.expect(isShortFollowUp("do the 1st one"));
    try testing.expect(isShortFollowUp("keep going"));
    try testing.expect(!isShortFollowUp("explain the first one in detail because I am confused"));
}

test "activateAgentByNameImpl: a denied agent type is refused without activation" {
    const alloc = testing.allocator;

    var store = permission_rules_mod.Store.init(alloc);
    defer store.deinit();
    try store.addRule(.deny, .global, "Agent", "Explore", "rules.tsv", 1, "test");

    var active_agent: ?agents_mod.AgentSpec = null;
    var active_provider: []u8 = try alloc.dupe(u8, "openai");
    defer alloc.free(active_provider);
    var active_model: []u8 = try alloc.dupe(u8, "gpt-4");
    defer alloc.free(active_model);
    var prev_provider: ?[]u8 = null;
    var prev_model: ?[]u8 = null;
    defer if (prev_provider) |p| alloc.free(p);
    defer if (prev_model) |m| alloc.free(m);

    const msg = try activateAgentByNameImpl(
        alloc,
        "/repo",
        "Explore",
        &active_agent,
        &active_provider,
        &active_model,
        &prev_provider,
        &prev_model,
        &store,
        true,
    );
    defer alloc.free(msg);

    // The gate refuses before resolving the agent: a denial message is returned
    // and no agent is activated.
    try testing.expect(std.mem.indexOf(u8, msg, "denied by a permission rule") != null);
    try testing.expect(active_agent == null);
}

// --- Elicitation field-validation tests (mcp-07) ---

/// Test double for `ask_user_fn`: replays a scripted list of answers in order
/// and counts how many times it was called so a test can assert retry
/// behavior. Each returned answer is a fresh dup the caller frees.
const ScriptedAsker = struct {
    answers: []const []const u8,
    idx: usize = 0,
    calls: usize = 0,

    fn ask(ctx: *anyopaque, allocator: std.mem.Allocator, question: []const u8, choices: []const []const u8) anyerror![]u8 {
        _ = question;
        _ = choices;
        const self: *ScriptedAsker = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const answer = if (self.idx < self.answers.len) self.answers[self.idx] else "";
        self.idx += 1;
        return allocator.dupe(u8, answer);
    }
};

fn parsePropertySchema(allocator: std.mem.Allocator, json_text: []const u8) !std.json.Parsed(std.json.Value) {
    return rt.json_safe.parseFromSlice(std.json.Value, allocator, json_text, .{});
}

test "isIso8601DateTime accepts canonical timestamps and rejects garbage" {
    try testing.expect(isIso8601DateTime("2026-05-29T12:00:00Z"));
    try testing.expect(isIso8601DateTime("2026-05-29T12:00:00"));
    try testing.expect(isIso8601DateTime("2026-05-29T12:00:00.123Z"));
    try testing.expect(isIso8601DateTime("2026-05-29T12:00:00+02:00"));
    try testing.expect(!isIso8601DateTime("not-a-date"));
    try testing.expect(!isIso8601DateTime("2026-05-29"));
    try testing.expect(!isIso8601DateTime("2026/05/29T12:00:00Z"));
    try testing.expect(!isIso8601DateTime("2026-13-29T12:00:00Z")); // month out of range
    try testing.expect(!isIso8601DateTime("2026-05-29T25:00:00Z")); // hour out of range
}

test "promptForElicitationField date-time rejects bad input and accepts ISO-8601" {
    const alloc = testing.allocator;

    var parsed = try parsePropertySchema(alloc, "{\"type\":\"string\",\"format\":\"date-time\"}");
    defer parsed.deinit();

    var asker = ScriptedAsker{ .answers = &.{ "not-a-date", "2026-05-29T12:00:00Z" } };
    const ectx = ElicitationContext{
        .allocator = alloc,
        .ask_user_fn = ScriptedAsker.ask,
        .ask_user_ctx = @ptrCast(&asker),
    };
    const result = try promptForElicitationField(ectx, "pick a time", "when", parsed.value.object, true);
    defer if (result) |r| alloc.free(r);

    try testing.expect(result != null);
    // JSON-encoded string value.
    try testing.expectEqualStrings("\"2026-05-29T12:00:00Z\"", result.?);
    // Rejected the first answer, retried, accepted the second.
    try testing.expectEqual(@as(usize, 2), asker.calls);
}

test "promptForElicitationField multiselect rejects out-of-enum and accepts valid subset" {
    const alloc = testing.allocator;

    var parsed = try parsePropertySchema(alloc, "{\"type\":\"array\",\"items\":{\"enum\":[\"red\",\"green\",\"blue\"]}}");
    defer parsed.deinit();

    var asker = ScriptedAsker{ .answers = &.{ "red, purple", "red, blue" } };
    const ectx = ElicitationContext{
        .allocator = alloc,
        .ask_user_fn = ScriptedAsker.ask,
        .ask_user_ctx = @ptrCast(&asker),
    };
    const result = try promptForElicitationField(ectx, "pick colors", "colors", parsed.value.object, true);
    defer if (result) |r| alloc.free(r);

    try testing.expect(result != null);
    try testing.expectEqualStrings("[\"red\",\"blue\"]", result.?);
    // First answer contained an out-of-enum value -> rejected; retried; accepted.
    try testing.expectEqual(@as(usize, 2), asker.calls);
}

test "ElicitationTracker notes, matches, and ignores unknown ids" {
    const alloc = testing.allocator;
    var tracker = ElicitationTracker.init(alloc);
    defer tracker.deinit();

    try tracker.note("e-1");
    try tracker.note("e-1"); // idempotent
    try testing.expect(tracker.isPending("e-1"));

    // Unknown id ignored without error.
    try testing.expect(!tracker.markComplete("nope"));
    // Known id matches and is cleared.
    try testing.expect(tracker.markComplete("e-1"));
    try testing.expect(!tracker.isPending("e-1"));
    // Double-complete is a no-op false.
    try testing.expect(!tracker.markComplete("e-1"));
}

test "parseElicitationCompleteId extracts elicitationId" {
    const alloc = testing.allocator;
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, "{\"elicitationId\":\"e-7\"}", .{});
    defer parsed.deinit();
    const id = parseElicitationCompleteId(parsed.value.object);
    try testing.expect(id != null);
    try testing.expectEqualStrings("e-7", id.?);

    var parsed2 = try rt.json_safe.parseFromSlice(std.json.Value, alloc, "{\"other\":1}", .{});
    defer parsed2.deinit();
    try testing.expect(parseElicitationCompleteId(parsed2.value.object) == null);
}

test "parseElicitationRequestFields reads the documented hook input and defaults mode to form" {
    const alloc = testing.allocator;
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc,
        \\{"message":"Please provide your username","requestedSchema":{"type":"object","properties":{"username":{"type":"string"}}}}
    , .{});
    defer parsed.deinit();

    var fields = try parseElicitationRequestFields(alloc, parsed.value.object);
    defer fields.deinit(alloc);
    try testing.expectEqualStrings("Please provide your username", fields.message);
    // Absent `mode` is form mode, the same default the handler applies, so a
    // hook branching on `.mode` never sees an empty discriminator.
    try testing.expectEqualStrings("form", fields.mode);
    try testing.expectEqualStrings("", fields.url);
    try testing.expect(std.mem.indexOf(u8, fields.requested_schema_json.?, "\"username\"") != null);
}

test "parseElicitationRequestFields carries a url-mode request's url and id" {
    const alloc = testing.allocator;
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc,
        \\{"message":"Please authenticate","mode":"url","url":"https://auth.example.com/login","elicitationId":"e-9"}
    , .{});
    defer parsed.deinit();

    var fields = try parseElicitationRequestFields(alloc, parsed.value.object);
    defer fields.deinit(alloc);
    try testing.expectEqualStrings("url", fields.mode);
    try testing.expectEqualStrings("https://auth.example.com/login", fields.url);
    try testing.expectEqualStrings("e-9", fields.elicitation_id);
    try testing.expect(fields.requested_schema_json == null);
}

test "parseElicitationAnswerFields reads a resolved reply's action and content" {
    const alloc = testing.allocator;
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc,
        \\{"action":"accept","content":{"username":"alice"}}
    , .{});
    defer parsed.deinit();

    var fields = try parseElicitationAnswerFields(alloc, parsed.value.object);
    defer fields.deinit(alloc);
    try testing.expectEqualStrings("accept", fields.action);
    try testing.expect(std.mem.indexOf(u8, fields.content_json.?, "alice") != null);

    var declined = try rt.json_safe.parseFromSlice(std.json.Value, alloc, "{\"action\":\"decline\"}", .{});
    defer declined.deinit();
    var declined_fields = try parseElicitationAnswerFields(alloc, declined.value.object);
    defer declined_fields.deinit(alloc);
    try testing.expectEqualStrings("decline", declined_fields.action);
    try testing.expect(declined_fields.content_json == null);
}

test "handleMcpElicitationRequest answers a non-interactive run with a decline, not an error" {
    // It used to raise `error.AccessDenied`, and an error on this path left
    // the server's `elicitation/create` with NO reply at all -- the deadlock
    // every headless run against an eliciting MCP server hit. A decline is
    // fail-closed (no field values are handed over) and, unlike an error, it
    // is an answer.
    const alloc = testing.allocator;
    const ctx = McpContext{
        .allocator = alloc,
        .interactive = false,
        .ask_user_fn = null,
        .ask_user_ctx = null,
        .active_model = "test-model",
        .reserved_output_tokens = 256,
        .callModelFn = elicitationTestCallModel,
        .opaque_self = undefined,
    };
    const reply = try handleMcpElicitationRequest(ctx,
        \\{"message":"need a field","requestedSchema":{"type":"object","properties":{"field":{"type":"string"}}}}
    );
    defer alloc.free(reply);
    try testing.expectEqualStrings("{\"action\":\"decline\"}", reply);
}

fn elicitationTestCallModel(
    opaque_self: *anyopaque,
    request: @import("core/types.zig").ModelRequest,
) anyerror!@import("core/types.zig").ModelResponse {
    _ = opaque_self;
    _ = request;
    return error.NotImplemented;
}

// --- Fallback-swap (Phase 7.4) callWithAdapter tests ---
//
// A scripted fake adapter whose send() returns a pre-set list of errors (one
// per call) and a success after the script is exhausted. Used to drive
// callWithAdapter through the consecutive-529 -> fallback path without a live
// provider. These tests opt out of streaming (`interactive_streaming = false`)
// so the turn takes adapter.send, so most tests here
// exercise no streaming machinery; `streamLive` is scripted from the same list
// so a test that supplies a `stream_chunks_requested` reporter can drive the
// streaming branch with identical failures.
const FallbackTestAdapter = struct {
    script: []const anyerror,
    call_count: usize = 0,

    fn make(self: *FallbackTestAdapter) types.ProviderAdapter {
        return .{ .name = "fake", .ctx = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = types.ProviderAdapter.VTable{
        .deinit = deinitImpl,
        .listModels = listModelsImpl,
        .send = sendImpl,
        .stream = streamImpl,
        .healthcheck = healthcheckImpl,
        .stream_live = streamLiveImpl,
    };

    fn deinitImpl(_: *anyopaque, _: std.mem.Allocator) void {}

    fn listModelsImpl(_: *anyopaque, _: std.mem.Allocator) anyerror![]types.ModelInfo {
        return &.{};
    }

    fn sendImpl(ctx: *anyopaque, allocator: std.mem.Allocator, _: types.ModelRequest) anyerror!types.ModelResponse {
        const self: *FallbackTestAdapter = @ptrCast(@alignCast(ctx));
        const idx = self.call_count;
        self.call_count += 1;
        if (idx < self.script.len) return self.script[idx];
        return types.ModelResponse{
            .raw = try allocator.dupe(u8, ""),
            .text = try allocator.dupe(u8, "ok"),
            .usage_input_tokens = 0,
            .usage_output_tokens = 0,
        };
    }

    fn streamImpl(_: *anyopaque, allocator: std.mem.Allocator, _: types.ModelRequest) anyerror![]const u8 {
        return allocator.dupe(u8, "");
    }

    /// The STREAMING branch of `callWithAdapterOnce`, scripted from the same
    /// list as `send` so one test can drive either branch with identical
    /// failures. No real adapter's `streamLive` has a retry loop, and this one
    /// has none either -- which is the point: whatever retries a streaming
    /// failure has to be the turn-level loop in `callWithAdapter`.
    fn streamLiveImpl(ctx: *anyopaque, allocator: std.mem.Allocator, _: types.ModelRequest, _: ?common.StreamChunkCallback) anyerror![]const u8 {
        const self: *FallbackTestAdapter = @ptrCast(@alignCast(ctx));
        const idx = self.call_count;
        self.call_count += 1;
        if (idx < self.script.len) return self.script[idx];
        return allocator.dupe(u8, "ok");
    }

    fn healthcheckImpl(_: *anyopaque, _: std.mem.Allocator) anyerror!void {}
};

/// Counting sink for the process-wide `api_retry` event seam, so a test can
/// assert what a stream-json consumer would actually have seen.
const RetryEventRecorder = struct {
    var count: usize = 0;
    var last: common.RetryEvent = .{
        .attempt = 0,
        .retry_delay_ms = 0,
        .error_status = 0,
        .error_category = "",
    };

    fn onRetry(_: ?*anyopaque, event: common.RetryEvent) void {
        count += 1;
        last = event;
    }

    fn install() void {
        count = 0;
        last = .{ .attempt = 0, .retry_delay_ms = 0, .error_status = 0, .error_category = "" };
        common.setGlobalRetryEventCallback(.{ .ctx = null, .on_retry = onRetry });
    }

    fn uninstall() void {
        common.setGlobalRetryEventCallback(null);
    }
};

/// A reporter shaped like the headless `--include-partial-messages` one: its
/// only job is to set `stream_chunks_requested`, which is what forces the
/// streaming provider branch even through the `interactive_streaming = false`
/// opt-out.
const chunk_requesting_reporter = struct {
    var ctx_slot: u8 = 0;

    fn update(_: *anyopaque, _: []const u8) void {}
    fn chunk(_: *anyopaque, _: []const u8) void {}

    fn get() repl.ProgressReporter {
        return .{
            .ctx = @ptrCast(&ctx_slot),
            .update = update,
            .emit_stream_chunk = chunk,
            .stream_chunks_requested = true,
        };
    }

    /// The same reporter WITHOUT the chunk request: a plain headless progress
    /// sink, which must not override the `interactive_streaming = false`
    /// opt-out the way the chunk-requesting one does.
    fn getWithoutChunks() repl.ProgressReporter {
        return .{ .ctx = @ptrCast(&ctx_slot), .update = update };
    }
};

fn setFallbackModel(alloc: std.mem.Allocator, cfg: *config_mod.Config, value: []const u8) !void {
    const dup = try alloc.dupe(u8, value);
    alloc.free(cfg.fallback_model);
    cfg.fallback_model = dup;
}

fn fallbackTestRequest() types.ModelRequest {
    return .{ .model = "opus", .prompt = "hi", .max_output_tokens = 64 };
}

test "callWithAdapter: 3 consecutive overloads with fallback configured triggers swap" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    try setFallbackModel(alloc, &cfg, "sonnet");
    // Give the retry budget enough room that the fallback gate (3 overloads),
    // not the retry-count gate, is what fires.
    cfg.provider_retry_count = 5;
    cfg.interactive_streaming = false;

    var fake = FallbackTestAdapter{ .script = &.{ error.ServerOverloaded, error.ServerOverloaded, error.ServerOverloaded } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.FallbackTriggered, result);
    try testing.expect(fb_out != null);
    try testing.expectEqualStrings("sonnet", fb_out.?);
}

test "callWithAdapter: a two-entry chain hands back the entry after the active model" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // "Configure one or more fallback models and Claude Code tries them in
    // order": each overload burst must hand back the NEXT entry, so the caller
    // re-entering with the swapped model walks the chain instead of being
    // offered the same hop twice.
    try setFallbackModel(alloc, &cfg, "sonnet,haiku");
    cfg.provider_retry_count = 5;
    cfg.interactive_streaming = false;

    const burst = [_]anyerror{ error.ServerOverloaded, error.ServerOverloaded, error.ServerOverloaded };

    // Hop 1: the primary is not in the chain, so the chain's first entry.
    var fake1 = FallbackTestAdapter{ .script = &burst };
    var adapter1 = fake1.make();
    var fb1: ?[]const u8 = null;
    try testing.expectError(
        error.FallbackTriggered,
        callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter1, fallbackTestRequest(), &fb1, null),
    );
    try testing.expectEqualStrings("sonnet", fb1.?);

    // Hop 2: now ON the first entry, so the second one -- the hop a hard
    // one-swap cap made unreachable.
    var fake2 = FallbackTestAdapter{ .script = &burst };
    var adapter2 = fake2.make();
    var fb2: ?[]const u8 = null;
    try testing.expectError(
        error.FallbackTriggered,
        callWithAdapter(alloc, &cfg, "anthropic", "sonnet", false, null, &adapter2, fallbackTestRequest(), &fb2, null),
    );
    try testing.expectEqualStrings("haiku", fb2.?);

    // Hop 3: the chain is spent. The overload surfaces on its own retry budget
    // rather than cycling back to a model already known to be down.
    installSleepRecorder();
    defer resetSleepRecorder();
    const long_burst: [64]anyerror = @splat(error.ServerOverloaded);
    var fake3 = FallbackTestAdapter{ .script = &long_burst };
    var adapter3 = fake3.make();
    var fb3: ?[]const u8 = null;
    try testing.expectError(
        error.ServerOverloaded,
        callWithAdapter(alloc, &cfg, "anthropic", "haiku", false, null, &adapter3, fallbackTestRequest(), &fb3, null),
    );
    try testing.expect(fb3 == null);
}

test "callWithAdapter: 3 consecutive overloads with NO fallback configured surfaces overload" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // fallback_model stays "" (default). Behavior must be unchanged: surface the
    // overload error after the retry budget is exhausted, never swap.
    // provider_retry_count 1 -> backoff.overloadRetryBudget(1) == 3 retries,
    // which the 4 scripted overloads exhaust exactly.
    cfg.provider_retry_count = 1;
    cfg.interactive_streaming = false;

    installSleepRecorder();
    defer resetSleepRecorder();

    var fake = FallbackTestAdapter{ .script = &.{ error.ServerOverloaded, error.ServerOverloaded, error.ServerOverloaded, error.ServerOverloaded } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.ServerOverloaded, result);
    try testing.expect(fb_out == null);
    try testing.expectEqual(@as(usize, 4), fake.call_count);
}

test "callWithAdapter: an overload burst keeps both layers' retry budget" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // The DEFAULT configuration: no fallback_model, provider_retry_count 2.
    // The adapter now hands the first overload straight up so the
    // consecutive-overload counter can arm a configured swap -- but with no
    // swap configured, that must not turn a burst this session used to ride
    // out (the adapter's 3 attempts inside this loop's 3) into a turn that
    // fails after 3 requests and under a second of waiting.
    cfg.interactive_streaming = false;
    try testing.expectEqual(@as(u8, 2), cfg.provider_retry_count);

    installSleepRecorder();
    defer resetSleepRecorder();

    // 8 overloads: the whole budget, then the recovery.
    var fake = FallbackTestAdapter{ .script = &.{
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expect(fb_out == null); // nothing configured to swap to
    try testing.expectEqualStrings("ok", response.text);
    try testing.expectEqual(@as(usize, 9), fake.call_count); // 8 failures + success

    // And the waits were the adapter's exponential schedule, not this loop's
    // `attempt * 300` linear one: a collapsed budget must not also have been a
    // collapsed backoff. HEARTBEAT_INTERVAL_MS chunking never splits these
    // (all are well under 30s), so one chunk per retry.
    try testing.expectEqual(@as(usize, 8), test_recorded_sleeps.items.len);
    try testing.expectEqual(@as(u64, 100), test_recorded_sleeps.items[0]);
    try testing.expectEqual(@as(u64, 200), test_recorded_sleeps.items[1]);
    try testing.expectEqual(@as(u64, 400), test_recorded_sleeps.items[2]);
    try testing.expectEqual(@as(u64, 12_800), test_recorded_sleeps.items[7]);
}

test "callWithAdapter: an overload the server said not to retry is surfaced at once" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;

    installSleepRecorder();
    defer resetSleepRecorder();

    // The overload branch must not outrank `x-should-retry: false`: the
    // server's word stops a 529 the same way it stops a 500.
    common.beginNewRequest();
    defer common.beginNewRequest();
    const no_retry = [_]common.HeaderPair{.{ .name = "x-should-retry", .value = "false" }};
    common.setLastResponseHeadersForTest(&no_retry);

    var fake = FallbackTestAdapter{ .script = &.{ error.ServerOverloaded, error.ServerOverloaded } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.ServerOverloaded, result);
    try testing.expectEqual(@as(usize, 1), fake.call_count);
    try testing.expectEqual(@as(usize, 0), test_recorded_sleeps.items.len);
}

test "bench-r16: an unrecognised 4xx ends the turn on the first response, unretried" {
    // The live fault's second half. A tool result with one stray byte made the
    // request body invalid; the 400 that came back was replayed twice with a
    // byte-identical body (attempt 1 after 300ms, attempt 2 after 600ms --
    // three identical 92 KiB POSTs) before the turn died of the same 400.
    //
    // A deterministic client-side schema rejection cannot succeed on replay,
    // so the only correct number of requests is one. Asserted with a GENEROUS
    // budget, so what the test pins is a decision and not an exhausted
    // allowance -- and with the sleep recorder, so "and it waited for nothing"
    // is pinned too.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.provider_retry_count = 10;
    cfg.interactive_streaming = false;

    installSleepRecorder();
    defer resetSleepRecorder();

    var fake = FallbackTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.HttpStatusCode, result);
    try testing.expectEqual(@as(usize, 1), fake.call_count);
    try testing.expectEqual(@as(usize, 0), test_recorded_sleeps.items.len);
    // Nor does it burn a fallback swap on a client-side mistake: swapping
    // models cannot fix a body the server rejected for its shape.
    try testing.expect(fb_out == null);
}

test "bench-r16: the recoverable 400s still recover instead of being surfaced" {
    // The other side of the same decision, and the reason it is not simply
    // "never retry a 4xx": the two 400s that DO have a known recovery are
    // peeled off ahead of the retry gate and handled by CHANGING the request,
    // not by replaying it. `mapHttpStatusError` is where that happens, so the
    // classification is what this asserts -- the recovery paths themselves
    // have their own `callWithAdapter` tests above.
    //
    // Anthropic answers an over-budget prompt with a 400, not a 413, so
    // reactive compaction has to trigger on the body text.
    try testing.expect(!isRetriableProviderError(error.RequestTooLarge));
    try testing.expect(!isRetriableProviderError(error.MaxTokensOverflow));

    // And a 4xx that IS transient keeps its retries, because it never reaches
    // the unrecognised-4xx fallthrough: 409 maps to `HttpTransport`, 408 to
    // `ConnectionTimeout` (which the adapter's own loop retries), and 429 to
    // `RateLimited`, the class the documented fallback chain owns.
    try testing.expect(isRetriableProviderError(error.HttpTransport));
    try testing.expect(isRetriableProviderError(error.ServerOverloaded));
    try testing.expect(!isRetriableProviderError(error.HttpStatusCode));
}

// ---------------------------------------------------------------------------
// The replayed-thinking probe, the one documented exception to the rule above.
// ---------------------------------------------------------------------------

/// A scripted adapter that also records, per call, how many thinking blocks
/// the request it was handed carried. The count is the whole point: the
/// probe's two retries differ from each other only in that the second has none
/// left, and an adapter that discards the request cannot tell them apart.
const ProbeTestAdapter = struct {
    script: []const anyerror,
    call_count: usize = 0,
    thinking_per_call: [8]usize = @splat(0),

    fn make(self: *ProbeTestAdapter) types.ProviderAdapter {
        return .{ .name = "fake", .ctx = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = types.ProviderAdapter.VTable{
        .deinit = deinitImpl,
        .listModels = listModelsImpl,
        .send = sendImpl,
        .stream = streamImpl,
        .healthcheck = healthcheckImpl,
        .stream_live = null,
    };

    fn deinitImpl(_: *anyopaque, _: std.mem.Allocator) void {}

    fn listModelsImpl(_: *anyopaque, _: std.mem.Allocator) anyerror![]types.ModelInfo {
        return &.{};
    }

    fn countThinking(request: types.ModelRequest) usize {
        var found: usize = 0;
        for (request.wire_messages) |message| {
            for (message.content) |block| {
                if (block == .thinking) found += 1;
            }
        }
        return found;
    }

    fn sendImpl(ctx: *anyopaque, allocator: std.mem.Allocator, request: types.ModelRequest) anyerror!types.ModelResponse {
        const self: *ProbeTestAdapter = @ptrCast(@alignCast(ctx));
        const idx = self.call_count;
        self.call_count += 1;
        if (idx < self.thinking_per_call.len) self.thinking_per_call[idx] = countThinking(request);
        if (idx < self.script.len) return self.script[idx];
        return types.ModelResponse{
            .raw = try allocator.dupe(u8, ""),
            .text = try allocator.dupe(u8, "ok"),
            .usage_input_tokens = 0,
            .usage_output_tokens = 0,
        };
    }

    fn streamImpl(_: *anyopaque, allocator: std.mem.Allocator, _: types.ModelRequest) anyerror![]const u8 {
        return allocator.dupe(u8, "");
    }

    fn healthcheckImpl(_: *anyopaque, _: std.mem.Allocator) anyerror!void {}
};

/// A two-turn conversation whose assistant message carries a thinking block,
/// which is the shape the probe is documented to apply to: "a request that
/// carried `thinking` or `redacted_thinking` blocks from earlier turns".
fn probeTestWireMessages() []const wire_protocol.Message {
    const assistant_blocks = &[_]wire_protocol.ContentBlock{
        .{ .thinking = .{ .thinking = "pondering", .signature = "sig" } },
        .{ .tool_use = .{ .id = "toolu_1", .name = "Bash", .input = "{}" } },
    };
    const user_blocks = &[_]wire_protocol.ContentBlock{
        .{ .tool_result = .{ .tool_use_id = "toolu_1", .content = "ok", .is_error = false } },
    };
    const messages = &[_]wire_protocol.Message{
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "hi" } }} },
        .{ .role = "assistant", .content = assistant_blocks },
        .{ .role = "user", .content = user_blocks },
    };
    return messages;
}

fn probeTestRequest() types.ModelRequest {
    var request = fallbackTestRequest();
    request.wire_messages = probeTestWireMessages();
    return request;
}

/// A probe run needs an unrecognised 400 and a gateway to have sent it, so
/// every test below sets both and resets them afterwards.
fn probeTestConfig(alloc: std.mem.Allocator) !config_mod.Config {
    var cfg = try config_mod.Config.init(alloc);
    cfg.provider_retry_count = 10;
    cfg.interactive_streaming = false;
    return cfg;
}

test "probe: an unrecognised 400 behind a gateway is replayed once, then sent without the earlier thinking" {
    // code.claude.com/docs/en/llm-gateway-protocol, "Retry unchanged, then
    // without earlier thinking": the operator's log shows "1. The same body
    // again" and "2. The same body without those blocks". Three requests in
    // all, and the third is the only one with no thinking block left --
    // without that last clause a CLI could pass by replaying twice, which is
    // precisely the fault `bench-r16` above closed.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    // No stale headers from an earlier test's rejection: an
    // `x-should-retry: false` left in the stash waves the probe off, which is
    // correct behaviour and would make these tests pass for the wrong reason.
    common.beginNewRequest();
    defer common.beginNewRequest();
    // Both stashes, because a real >= 400 response fills both on the same
    // line; the gate reads the per-attempt one.
    common.setLastErrorStatusForTest(400);
    common.setLastAttemptErrorStatusForTest(400);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    installSleepRecorder();
    defer resetSleepRecorder();

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }

    try testing.expectEqual(@as(usize, 3), fake.call_count);
    try testing.expectEqual(@as(usize, 1), fake.thinking_per_call[0]);
    try testing.expectEqual(@as(usize, 1), fake.thinking_per_call[1]);
    try testing.expectEqual(@as(usize, 0), fake.thinking_per_call[2]);
    // Neither probe is a wait for a far side to recover, so neither sleeps.
    try testing.expectEqual(@as(usize, 0), test_recorded_sleeps.items.len);
}

test "probe: CLAUDE_CODE_DISABLE_REPLAYED_THINKING_PROBE=1 turns off both retries" {
    // env-vars: "Set to 1 to turn off both retries" -- so the rejection is
    // surfaced on the first response, exactly as for any other unrecognised
    // 4xx. Asserted with a generous retry budget, so what this pins is the
    // switch and not an exhausted allowance.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "1");
    defer env_mod.clearOverrides();
    // No stale headers from an earlier test's rejection: an
    // `x-should-retry: false` left in the stash waves the probe off, which is
    // correct behaviour and would make these tests pass for the wrong reason.
    common.beginNewRequest();
    defer common.beginNewRequest();
    // Both stashes, because a real >= 400 response fills both on the same
    // line; the gate reads the per-attempt one.
    common.setLastErrorStatusForTest(400);
    common.setLastAttemptErrorStatusForTest(400);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    try testing.expectError(
        error.HttpStatusCode,
        callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null),
    );
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "probe: a direct connection to the Claude API is never probed" {
    // env-vars: the retries happen "Except on a direct connection to the
    // Claude API". With no base-URL override the Anthropic adapter talks to
    // the real API, whose own error bodies are the ones zcode recognises --
    // there is no rewritten rejection to probe for, so the 400 stands.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    // No stale headers from an earlier test's rejection: an
    // `x-should-retry: false` left in the stash waves the probe off, which is
    // correct behaviour and would make these tests pass for the wrong reason.
    common.beginNewRequest();
    defer common.beginNewRequest();
    // Both stashes, because a real >= 400 response fills both on the same
    // line; the gate reads the per-attempt one.
    common.setLastErrorStatusForTest(400);
    common.setLastAttemptErrorStatusForTest(400);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    try testing.expectError(
        error.HttpStatusCode,
        callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null),
    );
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "probe: a gateway configured through settings, with no environment variable, still arms the probe" {
    // `provider_base_url` is a user-settable key, and the adapter this run
    // sends through is built from it (`providerAdapterOverrides` ->
    // `makeProviderConfig`, where an explicit override outranks the
    // environment). So an operator who points zcode at their gateway in
    // settings.json rather than `ANTHROPIC_BASE_URL` is just as much "not a
    // direct connection to the Claude API" as one who exports the variable,
    // and the documented two retries have to arm for them too.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);
    try cfg.setOwnedString(alloc, &cfg.provider_base_url, "http://127.0.0.1:4010");

    // Deliberately empty: the gateway is known only from the configuration.
    try env_mod.setOverride("ANTHROPIC_BASE_URL", "");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    common.beginNewRequest();
    defer common.beginNewRequest();
    common.setLastErrorStatusForTest(400);
    common.setLastAttemptErrorStatusForTest(400);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }

    try testing.expectEqual(@as(usize, 3), fake.call_count);
    try testing.expectEqual(@as(usize, 0), fake.thinking_per_call[2]);
}

test "probe: a config base URL at the direct API is never probed, whatever the environment says" {
    // The mirror of the case above, and the one that matters most: the
    // environment names a gateway but the configuration overrules it, so the
    // adapter posts to api.anthropic.com. env-vars puts the retries "Except
    // on a direct connection to the Claude API" -- a gate reading the
    // variable instead of the endpoint would spend two extra full-conversation
    // POSTs against the real API, which is the one place they must never go.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);
    try cfg.setOwnedString(alloc, &cfg.provider_base_url, "https://api.anthropic.com");

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    common.beginNewRequest();
    defer common.beginNewRequest();
    common.setLastErrorStatusForTest(400);
    common.setLastAttemptErrorStatusForTest(400);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    try testing.expectError(
        error.HttpStatusCode,
        callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null),
    );
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "providerBaseUrlOverride resolves the endpoint in makeProviderConfig's own precedence" {
    // One table, one precedence. `makeProviderConfig` reads
    // `overrides.base_url` first and only then the environment variable, so a
    // helper that answers "which URL would this run use" has to do the same or
    // it is describing a different request than the one that gets sent.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "");
    defer env_mod.clearOverrides();
    // Neither source set. An empty variable reads back as an empty slice
    // rather than null (`core/env.getenv`), which `directClaudeApi` already
    // treats the same as absent: the adapter's own default.
    try testing.expectEqualStrings("", providerBaseUrlOverride(&cfg, "anthropic").?);

    // Environment alone.
    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try testing.expectEqualStrings("http://127.0.0.1:4010", providerBaseUrlOverride(&cfg, "anthropic").?);

    // Configuration alone.
    try env_mod.setOverride("ANTHROPIC_BASE_URL", "");
    try cfg.setOwnedString(alloc, &cfg.provider_base_url, "https://gateway.example");
    try testing.expectEqualStrings("https://gateway.example", providerBaseUrlOverride(&cfg, "anthropic").?);

    // Both: the configuration wins, because that is the one the adapter is
    // built with.
    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try testing.expectEqualStrings("https://gateway.example", providerBaseUrlOverride(&cfg, "anthropic").?);

    // A provider with no override variable and no matching configuration key
    // still has no override -- the adapter's own default stands.
    try testing.expect(providerBaseUrlOverride(&cfg, "bedrock") == null);
}

test "probe: a request carrying no thinking block keeps the unretried answer" {
    // The gate that keeps the whole `bench-r16` decision intact. A body with
    // no thinking block has nothing the second probe could change, so the
    // replay would be the pointless kind -- one request, whatever the
    // endpoint.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    // No stale headers from an earlier test's rejection: an
    // `x-should-retry: false` left in the stash waves the probe off, which is
    // correct behaviour and would make these tests pass for the wrong reason.
    common.beginNewRequest();
    defer common.beginNewRequest();
    // Both stashes, because a real >= 400 response fills both on the same
    // line; the gate reads the per-attempt one.
    common.setLastErrorStatusForTest(400);
    common.setLastAttemptErrorStatusForTest(400);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    try testing.expectError(
        error.HttpStatusCode,
        callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null),
    );
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "probe: a 403 behind a gateway is not probed, however much thinking the request carries" {
    // Only the two statuses the guide names are probeable. A 403 maps to
    // `AuthenticationFailed` in the status table, so it cannot reach the
    // probe at all -- this pins the status gate itself on an error that DOES
    // arrive as `HttpStatusCode`, which is what a stale `last_error_status`
    // from an earlier request would look like.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    // No stale headers from an earlier test's rejection: an
    // `x-should-retry: false` left in the stash waves the probe off, which is
    // correct behaviour and would make these tests pass for the wrong reason.
    common.beginNewRequest();
    defer common.beginNewRequest();
    // Both stashes, because a real >= 400 response fills both on the same
    // line; the gate reads the per-attempt one.
    common.setLastErrorStatusForTest(451);
    common.setLastAttemptErrorStatusForTest(451);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    try testing.expectError(
        error.HttpStatusCode,
        callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null),
    );
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "probe: a 422 is probed exactly as a 400 is" {
    // "a `400` or `422` that it doesn't recognize" -- both, with no second
    // table row for the other one.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    // No stale headers from an earlier test's rejection: an
    // `x-should-retry: false` left in the stash waves the probe off, which is
    // correct behaviour and would make these tests pass for the wrong reason.
    common.beginNewRequest();
    defer common.beginNewRequest();
    // Both stashes, because a real >= 400 response fills both on the same
    // line; the gate reads the per-attempt one.
    common.setLastErrorStatusForTest(422);
    common.setLastAttemptErrorStatusForTest(422);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqual(@as(usize, 3), fake.call_count);
    try testing.expectEqual(@as(usize, 0), fake.thinking_per_call[2]);
}

test "probe: a gateway that rejects all three gives up rather than replaying forever" {
    // "Rejects both retries" is a terminal row in the documented table: the
    // developer sees the original error. The budget here is 10, so what this
    // pins is the probe's own cap of two.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    // No stale headers from an earlier test's rejection: an
    // `x-should-retry: false` left in the stash waves the probe off, which is
    // correct behaviour and would make these tests pass for the wrong reason.
    common.beginNewRequest();
    defer common.beginNewRequest();
    // Both stashes, because a real >= 400 response fills both on the same
    // line; the gate reads the per-attempt one.
    common.setLastErrorStatusForTest(400);
    common.setLastAttemptErrorStatusForTest(400);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }

    var fake = ProbeTestAdapter{ .script = &.{
        error.HttpStatusCode,
        error.HttpStatusCode,
        error.HttpStatusCode,
        error.HttpStatusCode,
        error.HttpStatusCode,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    try testing.expectError(
        error.HttpStatusCode,
        callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null),
    );
    try testing.expectEqual(@as(usize, 3), fake.call_count);
}

test "probe: an x-should-retry: false on the rejection waves the probe off" {
    // The public retry contract: "If the response has an `x-should-retry`
    // header (true or false), the SDK follows it", and `false` is final with
    // no carve-out for any class of error. The probe is an exception to this
    // layer's own status table, not to the server's word -- and it has to read
    // the header itself, because the generic gate that would honour it is
    // never reached once the probe retries.
    const alloc = testing.allocator;
    var cfg = try probeTestConfig(alloc);
    defer cfg.deinit(alloc);

    try env_mod.setOverride("ANTHROPIC_BASE_URL", "http://127.0.0.1:4010");
    try env_mod.setOverride(thinking_probe.DISABLE_ENV, "");
    defer env_mod.clearOverrides();
    common.beginNewRequest();
    defer common.beginNewRequest();
    common.setLastErrorStatusForTest(400);
    common.setLastAttemptErrorStatusForTest(400);
    defer {
        common.setLastErrorStatusForTest(0);
        common.setLastAttemptErrorStatusForTest(0);
    }
    const no_retry = [_]common.HeaderPair{.{ .name = "x-should-retry", .value = "false" }};
    common.setLastResponseHeadersForTest(&no_retry);

    var fake = ProbeTestAdapter{ .script = &.{ error.HttpStatusCode, error.HttpStatusCode } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    try testing.expectError(
        error.HttpStatusCode,
        callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, probeTestRequest(), &fb_out, null),
    );
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "callWithAdapter: a single overload then success does NOT trigger fallback" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    try setFallbackModel(alloc, &cfg, "sonnet");
    cfg.provider_retry_count = 5;
    cfg.interactive_streaming = false;

    var fake = FallbackTestAdapter{ .script = &.{error.ServerOverloaded} };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expect(fb_out == null);
    try testing.expectEqualStrings("ok", response.text);
}

test "callWithAdapter: interleaved non-overload error resets the consecutive counter" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    try setFallbackModel(alloc, &cfg, "sonnet");
    cfg.provider_retry_count = 10;
    cfg.interactive_streaming = false;

    // 529, 529, HttpTransport (resets), 529 -> only 1 consecutive at the end,
    // so the fallback (needs 3 in a row) must NOT trigger. After the script the
    // adapter succeeds. HttpTransport is agent-retriable, so the loop continues.
    //
    // The interleaved error used to be `HttpStatusCode`, which the retry table
    // no longer replays: an unrecognised 4xx is a deterministic schema
    // rejection (see `isRetriableProviderError`), so it ends the turn rather
    // than resetting a counter. `HttpTransport` is the retriable non-overload
    // class this test actually needs, and asserts the same thing.
    var fake = FallbackTestAdapter{ .script = &.{
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.HttpTransport,
        error.ServerOverloaded,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expect(fb_out == null);
    try testing.expectEqualStrings("ok", response.text);
}

test "callWithAdapter: fallback identical to active model does not swap" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // fallback == active model: pick() returns null, so no swap; surface overload.
    try setFallbackModel(alloc, &cfg, "opus");
    // 1 -> overloadRetryBudget(1) == 3 retries, exhausted by the 4 scripted
    // overloads below.
    cfg.provider_retry_count = 1;
    cfg.interactive_streaming = false;

    installSleepRecorder();
    defer resetSleepRecorder();

    var fake = FallbackTestAdapter{ .script = &.{ error.ServerOverloaded, error.ServerOverloaded, error.ServerOverloaded, error.ServerOverloaded } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.ServerOverloaded, result);
    try testing.expect(fb_out == null);
}

// --- Interactive streaming (native tool-call recovery) ---
//
// A fake adapter that behaves exactly like a real one on the streaming path:
// stream_live stashes the raw SSE frames where the curl transport stashes them
// (common.setLastStreamRaw, via its test seam) and returns the
// parseSseText-extracted text, which is all the vtable can carry. Its send()
// deliberately fails so a regression that routes a streaming turn back to the
// non-streaming path is loud instead of silently passing.
//
// Every other callWithAdapter test in this file sets `interactive_streaming =
// false`, which is precisely why the dropped-tool-call bug survived: the
// default path (`interactive_streaming` defaults to true, and now carries
// headless runs as well as interactive ones) was never exercised.
const StreamingTestAdapter = struct {
    sse: []const u8,
    /// Mirror the transport's `.partial` salvage branch: stash the frames AND
    /// raise the stall flag, exactly as `callHttpStreamingWithPolicy` does on
    /// curl exit 28.
    stalled: bool = false,

    fn make(self: *StreamingTestAdapter) types.ProviderAdapter {
        return .{ .name = "fake-stream", .ctx = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = types.ProviderAdapter.VTable{
        .deinit = deinitImpl,
        .listModels = listModelsImpl,
        .send = sendImpl,
        .stream = streamImpl,
        .healthcheck = healthcheckImpl,
        .stream_live = streamLiveImpl,
    };

    fn deinitImpl(_: *anyopaque, _: std.mem.Allocator) void {}

    fn listModelsImpl(_: *anyopaque, _: std.mem.Allocator) anyerror![]types.ModelInfo {
        return &.{};
    }

    fn sendImpl(_: *anyopaque, _: std.mem.Allocator, _: types.ModelRequest) anyerror!types.ModelResponse {
        return error.TestUnexpectedResult;
    }

    fn streamImpl(_: *anyopaque, _: std.mem.Allocator, _: types.ModelRequest) anyerror![]const u8 {
        return error.TestUnexpectedResult;
    }

    fn streamLiveImpl(ctx: *anyopaque, allocator: std.mem.Allocator, _: types.ModelRequest, _: ?common.StreamChunkCallback) anyerror![]const u8 {
        const self: *StreamingTestAdapter = @ptrCast(@alignCast(ctx));
        common.setLastStreamRawForTest(self.sse);
        // Order matters in production too: setLastStreamRaw clears the flag.
        if (self.stalled) common.setLastStreamStalledForTest(true);
        return common.parseSseText(allocator, self.sse);
    }

    fn healthcheckImpl(_: *anyopaque, _: std.mem.Allocator) anyerror!void {}
};

test "callWithAdapterOnce: an interactive streaming turn keeps its native tool calls" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // The shipped default, and the whole point of this test: with
    // provider_caps.nativeToolsReliable providers the JSON tool contract is
    // suppressed and the model answers with native tool_use blocks, so dropping
    // them meant the agent narrated work it never performed.
    cfg.interactive_streaming = true;
    common.beginNewRequest();
    defer common.beginNewRequest();

    const sse =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":51,\"cache_read_input_tokens\":4096,\"cache_creation_input_tokens\":128,\"output_tokens\":1}}}\n" ++
        "\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n" ++
        "\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Reading the file.\"}}\n" ++
        "\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_01\",\"name\":\"Read\",\"input\":{}}}\n" ++
        "\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"/tmp/x.zig\\\"}\"}}\n" ++
        "\n" ++
        "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":77}}\n" ++
        "\n" ++
        "event: message_stop\n" ++
        "data: {\"type\":\"message_stop\"}\n";

    var fake = StreamingTestAdapter{ .sse = sse };
    var adapter = fake.make();

    const response = try callWithAdapterOnce(alloc, &cfg, null, &adapter, fallbackTestRequest());
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
        alloc.free(response.tool_calls_json);
        response.freeReasoning(alloc);
    }

    // The preamble is still the visible text ...
    try testing.expectEqualStrings("Reading the file.", response.text);
    // ... and the tool call survives, with its accumulated input_json_delta.
    try testing.expect(response.tool_calls_json.len > 0);
    try testing.expect(std.mem.indexOf(u8, response.tool_calls_json, "\"name\":\"Read\"") != null);
    try testing.expect(std.mem.indexOf(u8, response.tool_calls_json, "/tmp/x.zig") != null);
    // `raw` carries the frames, not the extracted text, so ZCODE_DEBUG_LLM can
    // show stop_reason / content blocks when a turn looks empty.
    try testing.expect(std.mem.indexOf(u8, response.raw, "message_stop") != null);
    // The provider's own usage numbers replace the tokenizer estimate, cache
    // split included -- these drive /cost and the budget cap.
    try testing.expectEqual(@as(usize, 51), response.usage_input_tokens);
    try testing.expectEqual(@as(usize, 77), response.usage_output_tokens);
    try testing.expectEqual(@as(usize, 4096), response.usage_cache_read_tokens);
    try testing.expectEqual(@as(usize, 128), response.usage_cache_creation_tokens);
}

test "callWithAdapterOnce: a salvaged stalled stream is flagged truncated" {
    // Regression (providers-auth-10 / lost-work-10): when the transport started
    // salvaging a stalled stream (curl exit 28) instead of failing the turn with
    // error.ConnectionTimeout, the half-answer came back as an ordinary success
    // with truncated = false -- presented to the user as complete and appended
    // to history / the session JSONL, with nothing for the agent loop to retry.
    //
    // Neither pre-existing truncation signal can catch it: the frames below
    // carry NO finish_reason at all (signal 1 scans for
    // `"finish_reason":"length"`) and the text ends on a clean sentence
    // boundary, which looksLikeMidSentenceTruncation (signal 2) deliberately
    // accepts as well-formed. The stall has to travel out of band.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = true;
    common.beginNewRequest();
    defer common.beginNewRequest();

    const stalled_sse =
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\"," ++
        "\"text\":\"Here is the plan. I will start with the parser.\"}}\n";

    // Control: the same frames WITHOUT a stall are a complete answer, so a
    // blanket truncated = true would be the opposite bug.
    {
        var complete = StreamingTestAdapter{ .sse = stalled_sse };
        var adapter = complete.make();
        const response = try callWithAdapterOnce(alloc, &cfg, null, &adapter, fallbackTestRequest());
        defer {
            alloc.free(response.raw);
            alloc.free(response.text);
            alloc.free(response.tool_calls_json);
            response.freeReasoning(alloc);
        }
        try testing.expect(!common.isStreamingResponseTruncated(stalled_sse));
        try testing.expect(!common.looksLikeMidSentenceTruncation(response.text));
        try testing.expect(!response.truncated);
    }

    common.beginNewRequest();

    var fake = StreamingTestAdapter{ .sse = stalled_sse, .stalled = true };
    var adapter = fake.make();

    const response = try callWithAdapterOnce(alloc, &cfg, null, &adapter, fallbackTestRequest());
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
        alloc.free(response.tool_calls_json);
        response.freeReasoning(alloc);
    }

    // The salvaged bytes are still handed back -- the user keeps what they
    // watched arrive ...
    try testing.expectEqualStrings("Here is the plan. I will start with the parser.", response.text);
    // ... but the turn is marked truncated, which is what agent_runtime's
    // truncation_continuations branch keys off to continue the answer.
    try testing.expect(response.truncated);
}

test "provider-3: a stalled stream does not dispatch the tool calls it carried" {
    // The stall flag was ORed into `truncated`, but agent_runtime only consults
    // that inside `if (parsed.tool_calls.len == 0)`. So a salvaged stall that
    // happened to carry a FINISHED tool call skipped the truncation-continuation
    // path entirely: the call executed for real, with real side effects, from a
    // turn the model never got to finish -- and the round was written to history
    // as an ordinary completed tool-use round with no record of the cut.
    //
    // The frames below are the dangerous shape: `Read` is complete and parses,
    // so the parser's own fail-closed check cannot catch it. The stall itself
    // has to be the thing that refuses the batch, which routes the turn to the
    // `tool_calls.len == 0` gate the continuation already lives behind.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = true;
    common.beginNewRequest();
    defer common.beginNewRequest();

    const sse =
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Reading the file.\"}}\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_01\",\"name\":\"Read\",\"input\":{}}}\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file_path\\\":\\\"/tmp/x.zig\\\"}\"}}\n";

    // Control: without the stall these very frames must keep their tool call,
    // or this would just be deleting the streaming tool-call feature.
    {
        var complete = StreamingTestAdapter{ .sse = sse };
        var adapter = complete.make();
        const response = try callWithAdapterOnce(alloc, &cfg, null, &adapter, fallbackTestRequest());
        defer {
            alloc.free(response.raw);
            alloc.free(response.text);
            alloc.free(response.tool_calls_json);
            response.freeReasoning(alloc);
        }
        try testing.expect(std.mem.indexOf(u8, response.tool_calls_json, "\"name\":\"Read\"") != null);
        try testing.expect(!response.truncated);
    }

    common.beginNewRequest();

    var fake = StreamingTestAdapter{ .sse = sse, .stalled = true };
    var adapter = fake.make();
    const response = try callWithAdapterOnce(alloc, &cfg, null, &adapter, fallbackTestRequest());
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
        alloc.free(response.tool_calls_json);
        response.freeReasoning(alloc);
    }

    // The text the user watched arrive is still handed back and the turn is
    // still flagged truncated ...
    try testing.expectEqualStrings("Reading the file.", response.text);
    try testing.expect(response.truncated);
    // ... but nothing is dispatched. agent_runtime's `tool_calls.len == 0` gate
    // then reaches the truncation-continuation branch and asks the model to
    // finish the turn, which is where the tool call comes back from.
    try testing.expectEqualStrings("", response.tool_calls_json);
}

test "callWithAdapterOnce: a streamed HTTP-200 error envelope is not an answer" {
    // Regression: `send` classifies the body for exactly this case (see
    // providers/openai.zig's retry on `classifyErrorBody`), and `streamLive`
    // has no such step. While streaming was interactive-only this gap was
    // invisible; now that every turn streams, an overloaded kimi/moonshot
    // engine's 200 response was handed back as the assistant's reply and
    // written to history.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = true;
    common.beginNewRequest();
    defer common.beginNewRequest();

    var fake = StreamingTestAdapter{
        .sse = "{\"error\":{\"message\":\"The engine is currently overloaded, please try again later\"}}",
    };
    var adapter = fake.make();

    const result = callWithAdapterOnce(alloc, &cfg, null, &adapter, fallbackTestRequest());
    // ServerOverloaded, so `callWithAdapter` -- the only retry layer under the
    // streaming shape -- rides it out instead of the user reading the envelope.
    try testing.expectError(error.ServerOverloaded, result);
}

test "callWithAdapterOnce: a streamed TERMINAL error envelope still surfaces as text" {
    // The other side of the line above: a permanent failure must not be
    // retried, and `send` does not convert one either -- it extracts and
    // returns it. Keeping the two branches in step is the point; only the
    // retryable class is intercepted.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = true;
    common.beginNewRequest();
    defer common.beginNewRequest();

    var fake = StreamingTestAdapter{
        .sse = "{\"error\":{\"message\":\"invalid api key\",\"code\":\"invalid_api_key\"}}",
    };
    var adapter = fake.make();

    const response = try callWithAdapterOnce(alloc, &cfg, null, &adapter, fallbackTestRequest());
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
        alloc.free(response.tool_calls_json);
        response.freeReasoning(alloc);
    }
    try testing.expect(std.mem.indexOf(u8, response.raw, "invalid api key") != null);
}

test "callWithAdapterOnce: a non-streaming turn ignores a stale stream stash" {
    // The stash is process-global, so a non-streaming turn must not inherit
    // tool calls from whatever streamed last. Reached through the documented
    // opt-out (`interactive_streaming = false` / `--no-stream`), which is now
    // the only way to this branch -- a headless turn streams like any other.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.setLastStreamRawForTest(
        "data: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"name\":\"Bash\"}}\n",
    );
    defer common.beginNewRequest();

    var fake = FallbackTestAdapter{ .script = &.{} };
    var adapter = fake.make();

    const response = try callWithAdapterOnce(alloc, &cfg, null, &adapter, fallbackTestRequest());
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    try testing.expectEqualStrings("", response.tool_calls_json);
}

test "reactiveKeepWindow drops more aggressively on a large overflow" {
    // No gap (unparseable body) -> default window.
    try testing.expectEqual(@as(usize, 8), reactiveKeepWindow(null));
    // Small overflow -> default window.
    try testing.expectEqual(@as(usize, 8), reactiveKeepWindow(2_500));
    // Large overflow -> aggressive (smaller) window.
    try testing.expectEqual(@as(usize, 4), reactiveKeepWindow(50_000));
}

// --- Reactive-compaction (Phase 7.5) callWithAdapter tests ---
//
// A scripted fake adapter that records the history length seen on each call and
// returns a pre-set list of errors (one per call), then succeeds. Used to drive
// callWithAdapter through the RequestTooLarge -> reduce -> retry path without a
// live provider.
const ReactiveTestAdapter = struct {
    script: []const anyerror,
    call_count: usize = 0,
    // history length observed on each send(), up to the buffer size.
    seen_history_lens: [8]usize = @splat(0),
    // wire-conversation length observed on each send(). This is what the
    // request body is actually built from on every agent turn, so it is what
    // a reactive reduction has to shrink.
    seen_wire_lens: [8]usize = @splat(0),

    fn make(self: *ReactiveTestAdapter) types.ProviderAdapter {
        return .{ .name = "fake", .ctx = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = types.ProviderAdapter.VTable{
        .deinit = deinitImpl,
        .listModels = listModelsImpl,
        .send = sendImpl,
        .stream = streamImpl,
        .healthcheck = healthcheckImpl,
    };

    fn deinitImpl(_: *anyopaque, _: std.mem.Allocator) void {}

    fn listModelsImpl(_: *anyopaque, _: std.mem.Allocator) anyerror![]types.ModelInfo {
        return &.{};
    }

    fn sendImpl(ctx: *anyopaque, allocator: std.mem.Allocator, request: types.ModelRequest) anyerror!types.ModelResponse {
        const self: *ReactiveTestAdapter = @ptrCast(@alignCast(ctx));
        const idx = self.call_count;
        if (idx < self.seen_history_lens.len) self.seen_history_lens[idx] = request.history.len;
        if (idx < self.seen_wire_lens.len) self.seen_wire_lens[idx] = request.wire_messages.len;
        self.call_count += 1;
        if (idx < self.script.len) return self.script[idx];
        return types.ModelResponse{
            .raw = try allocator.dupe(u8, ""),
            .text = try allocator.dupe(u8, "ok"),
            .usage_input_tokens = 0,
            .usage_output_tokens = 0,
        };
    }

    fn streamImpl(_: *anyopaque, allocator: std.mem.Allocator, _: types.ModelRequest) anyerror![]const u8 {
        return allocator.dupe(u8, "");
    }

    fn healthcheckImpl(_: *anyopaque, _: std.mem.Allocator) anyerror!void {}
};

fn reactiveTestHistory() [12]types.HistoryTurn {
    var h: [12]types.HistoryTurn = undefined;
    h[0] = .{ .role = .system, .content = "sys", .timestamp = 0 };
    var i: usize = 1;
    while (i < h.len) : (i += 1) {
        h[i] = .{
            .role = if (i % 2 == 1) .user else .assistant,
            .content = "turn",
            .timestamp = 0,
        };
    }
    return h;
}

/// One turn's wire conversation, long enough that the default reactive keep
/// window (8) leaves something to drop. Plain text blocks only: the
/// tool-pairing rule has its own test in `core/reactive_compaction.zig`.
///
/// Container scope, so the `&.{...}` content slices are comptime constants. A
/// helper that built the same array at runtime would hand back pointers into
/// its own frame.
const reactive_test_wire = blk: {
    var m: [14]wire_protocol.Message = undefined;
    for (&m, 0..) |*slot, i| {
        slot.* = .{
            .role = if (i % 2 == 0) "user" else "assistant",
            .content = &.{.{ .text = .{ .text = "turn" } }},
        };
    }
    break :blk m;
};

test "callWithAdapter: 413 shrinks the wire conversation that is actually sent" {
    // The reduction has to act on what goes out. Every agent turn sets
    // `wire_messages`, and both the Anthropic adapter and the
    // chat-completions renderer build the body from THAT, ignoring
    // `history` -- so reducing only `history` left the retried request
    // byte-identical, the reactive budget was spent re-sending the same
    // oversized body, and the turn failed after announcing a reduction that
    // had not happened.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();

    const history = reactiveTestHistory();
    const request = types.ModelRequest{
        .model = "opus",
        .prompt = "hi",
        .max_output_tokens = 64,
        .history = &history,
        .wire_messages = &reactive_test_wire,
    };

    var fake = ReactiveTestAdapter{ .script = &.{error.RequestTooLarge} };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, request, &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqual(@as(usize, 14), fake.seen_wire_lens[0]);
    try testing.expect(fake.seen_wire_lens[1] < fake.seen_wire_lens[0]);
    // The opening message -- the rendered packet carrying the instruction
    // stack and the current user turn -- is never what gets dropped.
    try testing.expect(fake.seen_wire_lens[1] >= 1);
}

test "callWithAdapter: a 413 that can shrink nothing surfaces instead of retrying" {
    // No history and a wire conversation already inside the keep window:
    // there is nothing to drop, so the error must come straight back rather
    // than spending the reactive budget on identical requests.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();

    const wire = [_]wire_protocol.Message{
        .{ .role = "user", .content = &.{.{ .text = .{ .text = "only turn" } }} },
    };
    const request = types.ModelRequest{
        .model = "opus",
        .prompt = "hi",
        .max_output_tokens = 64,
        .wire_messages = &wire,
    };

    var fake = ReactiveTestAdapter{ .script = &.{error.RequestTooLarge} };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, request, &fb_out, null);
    try testing.expectError(error.RequestTooLarge, result);
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "callWithAdapter: 413 then success reduces history and the turn succeeds" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();

    const history = reactiveTestHistory();
    const request = types.ModelRequest{
        .model = "opus",
        .prompt = "hi",
        .max_output_tokens = 64,
        .history = &history,
    };

    var fake = ReactiveTestAdapter{ .script = &.{error.RequestTooLarge} };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    var reactive_out: bool = false;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, request, &fb_out, &reactive_out);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    // Two calls: the first (full history) 413s, the second (reduced) succeeds.
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expect(fake.seen_history_lens[1] < fake.seen_history_lens[0]);
    // The recovery is surfaced so the caller can mark compaction_applied.
    try testing.expect(reactive_out);
}

test "callWithAdapter: a clean success leaves reactive_applied_out false" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();

    const history = reactiveTestHistory();
    const request = types.ModelRequest{
        .model = "opus",
        .prompt = "hi",
        .max_output_tokens = 64,
        .history = &history,
    };

    // No scripted errors: the first call succeeds, so no reactive reduction.
    var fake = ReactiveTestAdapter{ .script = &.{} };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    var reactive_out: bool = false;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, request, &fb_out, &reactive_out);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqual(@as(usize, 1), fake.call_count);
    // No 413 fired, so the flag must remain untouched (false).
    try testing.expect(!reactive_out);
}

test "callWithAdapter: an adapter that always 413s surfaces the error after the cap" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();

    const history = reactiveTestHistory();
    const request = types.ModelRequest{
        .model = "opus",
        .prompt = "hi",
        .max_output_tokens = 64,
        .history = &history,
    };

    // Always 413: must surface RequestTooLarge after the reactive-retry cap
    // rather than looping forever.
    var fake = ReactiveTestAdapter{ .script = &.{
        error.RequestTooLarge,
        error.RequestTooLarge,
        error.RequestTooLarge,
        error.RequestTooLarge,
        error.RequestTooLarge,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, request, &fb_out, null);
    try testing.expectError(error.RequestTooLarge, result);
    // Initial attempt + MAX_REACTIVE_RETRIES (2) reductions = 3 calls, then the
    // cap surfaces the error. The reduction can also stop early once the history
    // can no longer shrink, so allow up to 3.
    try testing.expect(fake.call_count >= 2 and fake.call_count <= 3);
}

// --- max_tokens / context-overflow auto-adjust (Phase 7.6) callWithAdapter tests ---
//
// A scripted fake adapter that records the max_output_tokens seen on each call
// and returns a pre-set list of errors (one per call), then succeeds. Used to
// drive callWithAdapter through the MaxTokensOverflow -> lower max_tokens ->
// retry path without a live provider.
const OverflowTestAdapter = struct {
    script: []const anyerror,
    call_count: usize = 0,
    seen_max_tokens: [8]usize = @splat(0),
    /// The adapter's `name`, which is how the loop knows whether this
    /// provider's request body honours `CLAUDE_CODE_MAX_OUTPUT_TOKENS`
    /// (`core/wire_limits.zig`). Defaults to a provider that does not.
    provider_name: []const u8 = "fake",

    fn make(self: *OverflowTestAdapter) types.ProviderAdapter {
        return .{ .name = self.provider_name, .ctx = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = types.ProviderAdapter.VTable{
        .deinit = deinitImpl,
        .listModels = listModelsImpl,
        .send = sendImpl,
        .stream = streamImpl,
        .healthcheck = healthcheckImpl,
    };

    fn deinitImpl(_: *anyopaque, _: std.mem.Allocator) void {}

    fn listModelsImpl(_: *anyopaque, _: std.mem.Allocator) anyerror![]types.ModelInfo {
        return &.{};
    }

    fn sendImpl(ctx: *anyopaque, allocator: std.mem.Allocator, request: types.ModelRequest) anyerror!types.ModelResponse {
        const self: *OverflowTestAdapter = @ptrCast(@alignCast(ctx));
        const idx = self.call_count;
        if (idx < self.seen_max_tokens.len) self.seen_max_tokens[idx] = request.max_output_tokens;
        self.call_count += 1;
        if (idx < self.script.len) return self.script[idx];
        return types.ModelResponse{
            .raw = try allocator.dupe(u8, ""),
            .text = try allocator.dupe(u8, "ok"),
            .usage_input_tokens = 0,
            .usage_output_tokens = 0,
        };
    }

    fn streamImpl(_: *anyopaque, allocator: std.mem.Allocator, _: types.ModelRequest) anyerror![]const u8 {
        return allocator.dupe(u8, "");
    }

    fn healthcheckImpl(_: *anyopaque, _: std.mem.Allocator) anyerror!void {}
};

test "callWithAdapter: max_tokens overflow lowers max_output_tokens and retries" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();
    // beginNewRequest frees the stashed error body, so run it again at scope exit
    // to release the body we set below (testing.allocator checks per-test leaks).
    defer common.beginNewRequest();
    // Stash the overflow body the way a real 400 would: available context is
    // 200000 - 188059 - 1000 = 10941, so the adjusted max_tokens is 10941.
    common.setLastErrorBodyForTest(alloc, "input length and `max_tokens` exceed context limit: 188059 + 20000 > 200000");

    const request = types.ModelRequest{
        .model = "opus",
        .prompt = "hi",
        .max_output_tokens = 20000,
    };

    var fake = OverflowTestAdapter{ .script = &.{error.MaxTokensOverflow} };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, request, &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    // Two calls: the first (20000) overflows, the second retries with the
    // adjusted, lower max_tokens (10941) and succeeds.
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqual(@as(usize, 20000), fake.seen_max_tokens[0]);
    try testing.expectEqual(@as(usize, 10941), fake.seen_max_tokens[1]);
}

test "callWithAdapter: max_tokens overflow recovery survives a pin the provider ignores" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();
    defer common.beginNewRequest();
    common.setLastErrorBodyForTest(alloc, "input length and `max_tokens` exceed context limit: 188059 + 20000 > 200000");

    // CLAUDE_CODE_MAX_OUTPUT_TOKENS is read on the wire by the Anthropic body
    // writer alone. An openai / gemini / openrouter / local / ollama user who
    // exports it used to lose this recovery outright -- the gate fired on the
    // variable being merely SET -- while their request body never carried the
    // pin: strictly worse behaviour with no compensating effect.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(wire_limits.MAX_OUTPUT_ENV, "9000");

    const request = types.ModelRequest{
        .model = "gpt-4",
        .prompt = "hi",
        .max_output_tokens = 20000,
    };

    var fake = OverflowTestAdapter{ .script = &.{error.MaxTokensOverflow} };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "openai", "gpt-4", false, null, &adapter, request, &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqual(@as(usize, 10941), fake.seen_max_tokens[1]);
}

test "callWithAdapter: max_tokens overflow stops when the ceiling swallows the correction" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();
    defer common.beginNewRequest();
    common.setLastErrorBodyForTest(alloc, "input length and `max_tokens` exceed context limit: 188059 + 20000 > 200000");

    // On Anthropic the pin IS a ceiling the body writer applies, so a
    // correction to 10941 under a 9000 pin leaves the wire's `max_tokens`
    // exactly where it was. Retrying would resend a byte-identical request, so
    // the error is surfaced instead of spending the budget proving it.
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(wire_limits.MAX_OUTPUT_ENV, "9000");

    const request = types.ModelRequest{
        .model = "opus",
        .prompt = "hi",
        .max_output_tokens = 20000,
    };

    var fake = OverflowTestAdapter{ .script = &.{error.MaxTokensOverflow}, .provider_name = "anthropic" };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, request, &fb_out, null);
    try testing.expectError(error.MaxTokensOverflow, result);
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

test "callWithAdapter: max_tokens overflow with unrecoverable input surfaces the error" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    common.beginNewRequest();
    defer common.beginNewRequest();
    // Input alone leaves less than the 3000 output floor (199000 + 1000 buffer
    // = 200000 == limit -> available 0), so adjustMaxTokens returns null and the
    // error surfaces without retry.
    common.setLastErrorBodyForTest(alloc, "input length and `max_tokens` exceed context limit: 199000 + 20000 > 200000");

    const request = types.ModelRequest{
        .model = "opus",
        .prompt = "hi",
        .max_output_tokens = 20000,
    };

    var fake = OverflowTestAdapter{ .script = &.{
        error.MaxTokensOverflow,
        error.MaxTokensOverflow,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, request, &fb_out, null);
    try testing.expectError(error.MaxTokensOverflow, result);
    // Only the first call is made; the unrecoverable adjustment surfaces the
    // error immediately rather than retrying.
    try testing.expectEqual(@as(usize, 1), fake.call_count);
}

// --- Persistent / unattended retry mode (Phase 7.8) tests ---
//
// These exercise the env-gated indefinite-retry path. The sleep is injected via
// the `sleep_ms_fn` seam so the loop never blocks on the wall clock: each test
// records the requested chunk durations and returns instantly. The unattended
// flag is forced via setUnattendedRetryForTest (never via a real env var, which
// the cache would read only once and which would leak across tests).

// Recorded chunk durations for the injected sleep, plus an optional cancel-after
// trigger so the cancel test can break the loop deterministically.
var test_recorded_sleeps: std.ArrayList(u64) = .empty;
var test_cancel_after_chunks: ?usize = null;

fn recordingSleepMs(ms: u64) void {
    // testing.allocator is fine here: appends happen inside a test scope and the
    // list is reset (capacity freed) by resetSleepRecorder in the test's defer.
    test_recorded_sleeps.append(testing.allocator, ms) catch {};
    if (test_cancel_after_chunks) |limit| {
        if (test_recorded_sleeps.items.len >= limit) {
            // Simulate the user pressing ESC mid-wait: the next chunkedSleep
            // cancellation check (common.checkCancelled) will trip.
            common.cancel_requested.store(true, .release);
        }
    }
}

/// Jitter pinned to 0 while the recorder is installed, so a test asserts the
/// computed schedule itself. `backoff.withJitter` only ever adds, so 0 is the
/// schedule's floor and every real wait is between it and +25%; the jitter
/// arithmetic has its own exhaustive test in `core/backoff.zig`.
fn zeroJitter() u64 {
    return 0;
}

fn installSleepRecorder() void {
    test_recorded_sleeps = .empty;
    test_cancel_after_chunks = null;
    sleep_ms_fn = recordingSleepMs;
    jitter_fn = zeroJitter;
}

fn resetSleepRecorder() void {
    test_recorded_sleeps.deinit(testing.allocator);
    test_recorded_sleeps = .empty;
    test_cancel_after_chunks = null;
    sleep_ms_fn = defaultSleepMs;
    jitter_fn = defaultJitter;
    setUnattendedRetryForTest(null);
    common.cancel_requested.store(false, .release);
}

test "isPersistentRetriableError: only rate-limit and overload qualify" {
    try testing.expect(isPersistentRetriableError(error.RateLimited));
    try testing.expect(isPersistentRetriableError(error.ServerOverloaded));
    try testing.expect(!isPersistentRetriableError(error.HttpStatusCode));
    try testing.expect(!isPersistentRetriableError(error.RequestTooLarge));
    try testing.expect(!isPersistentRetriableError(error.MaxTokensOverflow));
}

test "unattended flag parses env-truthy vocabulary" {
    // Forced-on / forced-off via the test seam returns deterministically.
    setUnattendedRetryForTest(true);
    try testing.expect(unattendedRetryEnabled());
    setUnattendedRetryForTest(false);
    try testing.expect(!unattendedRetryEnabled());
    // Reset back to "read env on next call" so other tests are not affected.
    setUnattendedRetryForTest(null);
    // The truthy vocabulary itself is the shared core/env.zig one.
    try testing.expect(env_mod.isTruthy("1"));
    try testing.expect(env_mod.isTruthy("true"));
    try testing.expect(!env_mod.isTruthy("0"));
    try testing.expect(!env_mod.isTruthy(null));
}

// bench-r2/headless-stream-events: the documented `system`/`api_retry` event
// has to announce a retry on the STREAMING branch too, not just inside each
// adapter's non-streaming `send` loop.
//
// A headless `--output-format stream-json --include-partial-messages` run
// hands `agent_history` a reporter with `stream_chunks_requested` set, and
// that is precisely what forces `callWithAdapterOnce` down `adapter.streamLive`
// (see the `chunks_requested` gate there). No adapter's `streamLive` has a
// retry loop, so the turn-level loop in `callWithAdapter` is the only thing
// that retries a streaming failure -- and it used to retry in silence. The
// configuration that asks for the most detailed stream therefore saw ZERO
// `api_retry` lines for a retried 529, while the plain `print-stream-json`
// configuration (which takes `send`) saw one.
test "callWithAdapter: a retried STREAMING turn announces the retry on the api_retry seam" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // Non-interactive AND `interactive_streaming` off, so the reporter's
    // `stream_chunks_requested` is the only reason the streaming branch runs.
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 2;

    installSleepRecorder();
    defer resetSleepRecorder();

    // beginNewRequest first (it clears the per-attempt status stash), then
    // plant the status a real 529 response would have left behind for
    // `error_status` to read.
    common.beginNewRequest();
    defer common.beginNewRequest();
    common.setLastAttemptErrorStatusForTest(529);

    RetryEventRecorder.install();
    defer RetryEventRecorder.uninstall();

    var fake = FallbackTestAdapter{ .script = &.{error.ServerOverloaded} };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(
        alloc,
        &cfg,
        "anthropic",
        "opus",
        false,
        chunk_requesting_reporter.get(),
        &adapter,
        fallbackTestRequest(),
        &fb_out,
        null,
    );
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
        alloc.free(response.tool_calls_json);
        response.freeReasoning(alloc);
    }

    // The streaming branch really ran: one scripted failure, then the success.
    try testing.expectEqual(@as(usize, 2), fake.call_count);
    try testing.expectEqualStrings("ok", response.text);
    // And the retry it performed reached the wire sink exactly once, carrying
    // the failed attempt's real status rather than a guessed 5xx.
    try testing.expectEqual(@as(usize, 1), RetryEventRecorder.count);
    try testing.expectEqual(@as(u32, 1), RetryEventRecorder.last.attempt);
    try testing.expectEqual(@as(u16, 529), RetryEventRecorder.last.error_status);
    try testing.expectEqualStrings("overloaded", RetryEventRecorder.last.error_category);
    try testing.expect(RetryEventRecorder.last.retry_delay_ms > 0);
}

test "callWithAdapter: persistent mode retries RateLimited past the retry budget" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    // Tiny normal budget: in normal mode RateLimited is non-retriable and the
    // loop would surface it immediately. Persistent mode must override that.
    cfg.provider_retry_count = 2;

    installSleepRecorder();
    defer resetSleepRecorder();
    setUnattendedRetryForTest(true);
    RetryEventRecorder.install();
    defer RetryEventRecorder.uninstall();

    // Five RateLimited responses (well past provider_retry_count) then success.
    var fake = FallbackTestAdapter{ .script = &.{
        error.RateLimited,
        error.RateLimited,
        error.RateLimited,
        error.RateLimited,
        error.RateLimited,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    // The turn ultimately succeeds despite 5 rate-limits, which normal mode
    // (budget 2, RateLimited non-retriable) would never have done.
    try testing.expectEqualStrings("ok", response.text);
    try testing.expectEqual(@as(usize, 6), fake.call_count); // 5 failures + 1 success
    // At least one sleep chunk was recorded (the loop actually waited between
    // retries rather than busy-spinning).
    try testing.expect(test_recorded_sleeps.items.len > 0);
    // Each of those five waits was announced on the `api_retry` seam, so an
    // unattended stream-json run can see the capacity cascade it is riding
    // out instead of staring at a silent stream.
    try testing.expectEqual(@as(usize, 5), RetryEventRecorder.count);
    try testing.expectEqual(@as(u32, 5), RetryEventRecorder.last.attempt);
}

test "callWithAdapter: persistent mode keeps retrying ServerOverloaded with no fallback configured" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 1;
    // fallback_model stays "" so the fallback-swap gate never fires; persistent
    // mode must carry the retries instead of swapping.

    installSleepRecorder();
    defer resetSleepRecorder();
    setUnattendedRetryForTest(true);

    var fake = FallbackTestAdapter{ .script = &.{
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expect(fb_out == null); // no swap: none configured
    try testing.expectEqualStrings("ok", response.text);
    try testing.expectEqual(@as(usize, 5), fake.call_count); // 4 failures + 1 success
}

// CLAUDE_CODE_OVERLOADED_RETRY_BASE_DELAY_MS has to reach the branch that
// actually waits. The persistent branch is checked BEFORE the overload branch,
// so in an AFK run it is the layer that rides out a 529 -- and a pin wired
// only into the overload branch was silently ignored for exactly the runs
// (unattended fleets) the variable exists for.
test "callWithAdapter: persistent mode starts a 529 from the operator's pinned base" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 1;

    installSleepRecorder();
    defer resetSleepRecorder();
    setUnattendedRetryForTest(true);
    try env_mod.setOverride(backoff.OVERLOAD_BASE_DELAY_ENV, "10000");
    defer env_mod.clearOverrides();

    var fake = FallbackTestAdapter{ .script = &.{
        error.ServerOverloaded,
        error.ServerOverloaded,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    // The pin is the base of a schedule, not a flat wait: 10s then 20s. Both
    // are under HEARTBEAT_INTERVAL_MS (30s), so the chunker never splits
    // them and there is one recorded sleep per retry.
    try testing.expectEqual(@as(usize, 2), test_recorded_sleeps.items.len);
    try testing.expectEqual(@as(u64, 10_000), test_recorded_sleeps.items[0]);
    try testing.expectEqual(@as(u64, 20_000), test_recorded_sleeps.items[1]);
}

test "callWithAdapter: the 529 pin leaves persistent mode's rate-limit schedule alone" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 1;

    installSleepRecorder();
    defer resetSleepRecorder();
    setUnattendedRetryForTest(true);
    try env_mod.setOverride(backoff.OVERLOAD_BASE_DELAY_ENV, "10000");
    defer env_mod.clearOverrides();

    // The variable is named for the 529. A rate limit comes with its own
    // `retry-after` and is not what the operator slowed down, so this class
    // keeps the persistent schedule's own 500ms base.
    var fake = FallbackTestAdapter{ .script = &.{
        error.RateLimited,
        error.RateLimited,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    try testing.expectEqual(@as(usize, 2), test_recorded_sleeps.items.len);
    try testing.expectEqual(backoff.BASE_DELAY_MS, test_recorded_sleeps.items[0]);
    try testing.expectEqual(@as(u64, 2) * backoff.BASE_DELAY_MS, test_recorded_sleeps.items[1]);
}

test "callWithAdapter: the turn-level 529 schedule starts from the operator's pinned base" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;

    installSleepRecorder();
    defer resetSleepRecorder();
    try env_mod.setOverride(backoff.OVERLOAD_BASE_DELAY_ENV, "10000");
    defer env_mod.clearOverrides();

    var fake = FallbackTestAdapter{ .script = &.{
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    // 10s, 20s, then the schedule's own 30s cap -- not the 100ms/200ms/400ms
    // the unpinned burst above rides out.
    try testing.expectEqual(@as(usize, 3), test_recorded_sleeps.items.len);
    try testing.expectEqual(@as(u64, 10_000), test_recorded_sleeps.items[0]);
    try testing.expectEqual(@as(u64, 20_000), test_recorded_sleeps.items[1]);
    try testing.expectEqual(backoff.OVERLOAD_MAX_DELAY_MS, test_recorded_sleeps.items[2]);
}

// bench-r4/wire-env-knobs: CLAUDE_CODE_MAX_RETRIES has to be ONE effective
// budget, not one per layer. zcode retries a request in two nested places, so
// a knob read into both of them is spent twice over: against an endpoint that
// never recovers, `=1` still cost four requests (and the default cost nine
// before the adapter's circuit breaker cut it off at five).
test "callWithAdapter: CLAUDE_CODE_MAX_RETRIES bounds the turn-level retries" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    // A configured budget the pin has to override, not add to.
    cfg.provider_retry_count = 5;

    installSleepRecorder();
    defer resetSleepRecorder();
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(env_budgets.MAX_RETRIES_ENV, "1");

    // This fake has no retry loop of its own, so `call_count` is exactly the
    // turn-level layer's attempts.
    var fake = FallbackTestAdapter{ .script = &.{
        error.HttpTransport,
        error.HttpTransport,
        error.HttpTransport,
        error.HttpTransport,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.HttpTransport, result);
    // One retry means two attempts, whatever provider_retry_count says.
    try testing.expectEqual(@as(usize, 2), fake.call_count);
}

test "callWithAdapter: an unpinned run keeps the configured per-layer budget" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 2;

    installSleepRecorder();
    defer resetSleepRecorder();
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var fake = FallbackTestAdapter{ .script = &.{
        error.HttpTransport,
        error.HttpTransport,
        error.HttpTransport,
        error.HttpTransport,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.HttpTransport, result);
    // provider_retry_count 2 -> 3 attempts at this layer, as before.
    try testing.expectEqual(@as(usize, 3), fake.call_count);
}

test "providerAdapterOverrides hands the adapter its share of the pinned budget" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.provider_retry_count = 2;

    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    // Unpinned: the configured value reaches the adapter untouched.
    try testing.expectEqual(@as(u8, 2), providerAdapterOverrides(&cfg, "anthropic", false).retry_count);

    // Pinned at 1: the whole budget goes to the turn-level layer, so the
    // adapter's own loop gets none of it and the two cannot multiply.
    try env_mod.setOverride(env_budgets.MAX_RETRIES_ENV, "1");
    try testing.expectEqual(@as(u8, 0), providerAdapterOverrides(&cfg, "anthropic", false).retry_count);

    // Pinned large enough to split: both layers retry again.
    try env_mod.setOverride(env_budgets.MAX_RETRIES_ENV, "3");
    try testing.expectEqual(@as(u8, 1), providerAdapterOverrides(&cfg, "anthropic", false).retry_count);
}

test "callWithAdapter: the escalated overload budget survives an unpinned run" {
    // The 529 path has its own, deliberately larger budget
    // (backoff.overloadRetryBudget) because the turn-level loop is the only
    // layer retrying overloads. Reading CLAUDE_CODE_MAX_RETRIES must not have
    // quietly taken that away from a default configuration.
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 1;

    installSleepRecorder();
    defer resetSleepRecorder();
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    // overloadRetryBudget(1) == 3 retries, so three failures then success.
    var fake = FallbackTestAdapter{ .script = &.{
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
    }
    try testing.expectEqualStrings("ok", response.text);
    try testing.expectEqual(@as(usize, 4), fake.call_count);
}

test "callWithAdapter: a pinned budget bounds overload retries too" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 5;

    installSleepRecorder();
    defer resetSleepRecorder();
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(env_budgets.MAX_RETRIES_ENV, "1");

    var fake = FallbackTestAdapter{ .script = &.{
        error.ServerOverloaded,
        error.ServerOverloaded,
        error.ServerOverloaded,
    } };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.ServerOverloaded, result);
    try testing.expectEqual(@as(usize, 2), fake.call_count);
}

// The pin is a CEILING on the 529/503 class for every provider, not just
// Anthropic's. `providers/anthropic.zig` surfaces the first overload, but
// `providers/common.zig`'s `shouldRetryHttpError` lists
// `error.ServerOverloaded` as retriable, so openai / azure / gemini / groq /
// deepseek / local / openrouter all retry overloads inside their own `send`
// loop first. Handing this loop the whole pin while
// `providerAdapterOverrides` handed the adapter its own share let the two
// multiply again on exactly the class the knob claims to bound: pinned at 10,
// the adapter's 3 attempts inside 11 overload attempts was up to 33 requests
// for one turn -- 32 retries against a declared ceiling of 10, failing open.
test "callWithAdapter: a pin bounds the overload class the nesting layer also retries" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 5;

    installSleepRecorder();
    defer resetSleepRecorder();
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(env_budgets.MAX_RETRIES_ENV, "10");
    // Clear any header stash a previous test left behind: a lingering
    // `x-should-retry` would decide this loop's retries instead of the budget.
    common.beginNewRequest();
    defer common.beginNewRequest();

    // Ten scripted overloads: far more than the pin allows, so the budget is
    // what ends the loop rather than the script running out.
    const overloads: [10]anyerror = @splat(error.ServerOverloaded);
    var fake = FallbackTestAdapter{ .script = &overloads };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.ServerOverloaded, result);
    // This is the non-streaming branch, so the adapter's own loop nests inside
    // each of these attempts: 3 here times the 3 the adapter is given below is
    // 9 requests, inside the 11 the operator allowed.
    try testing.expectEqual(@as(usize, 3), fake.call_count);
    try testing.expectEqual(@as(u8, 2), providerAdapterOverrides(&cfg, "anthropic", false).retry_count);
}

// ...and it is a ceiling the STREAMING branch must actually reach, which is
// the branch the larger factor existed for. `streamLive` has no retry loop of
// its own (no in-tree adapter's does), so this loop is the only layer and
// nothing multiplies under it -- yet it was handed the factorised share, so a
// `--output-format stream-json --include-partial-messages` run pinned at the
// documented default of 10 got a budget of 2: byte-identical to the unpinned
// `provider_retry_count`, i.e. no change at all for the operator who raised
// the knob to survive a rough patch.
test "callWithAdapter: a pinned budget reaches the streaming branch in full" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    // Non-interactive AND `interactive_streaming` off, so the reporter's
    // `stream_chunks_requested` is the only reason the streaming branch runs.
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 2;

    installSleepRecorder();
    defer resetSleepRecorder();
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    try env_mod.setOverride(env_budgets.MAX_RETRIES_ENV, "10");
    common.beginNewRequest();
    defer common.beginNewRequest();

    // Exactly the pinned number of failures, so the eleventh attempt is the
    // one that must still be allowed to happen.
    const transport_failures: [10]anyerror = @splat(error.HttpTransport);
    var fake = FallbackTestAdapter{ .script = &transport_failures };
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const response = try callWithAdapter(
        alloc,
        &cfg,
        "anthropic",
        "opus",
        false,
        chunk_requesting_reporter.get(),
        &adapter,
        fallbackTestRequest(),
        &fb_out,
        null,
    );
    defer {
        alloc.free(response.raw);
        alloc.free(response.text);
        alloc.free(response.tool_calls_json);
        response.freeReasoning(alloc);
    }

    // Ten retries spent, the eleventh attempt succeeded: the operator's whole
    // number, not its square root.
    try testing.expectEqual(@as(usize, 11), fake.call_count);
    try testing.expectEqualStrings("ok", response.text);
}

test "streamingBranchSelected agrees with the branch callWithAdapterOnce takes" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    // Streaming is on by default, and a headless turn with NO reporter at all
    // takes the same branch an interactive one does. This is the regression
    // that mattered: while `-p` was pinned to `adapter.send`, the operator's
    // timeout acted as a total-transfer cap, so any generation longer than
    // `provider_timeout_ms` was killed and the whole prompt re-sent.
    cfg.interactive_streaming = true;
    try testing.expect(streamingBranchSelected(&cfg, null));
    try testing.expect(streamingBranchSelected(&cfg, chunk_requesting_reporter.getWithoutChunks()));

    // The documented opt-out (`interactive_streaming = false`, which
    // `--no-stream` sets) still reaches the non-streaming transport, for a
    // provider or proxy that cannot do SSE.
    cfg.interactive_streaming = false;
    try testing.expect(!streamingBranchSelected(&cfg, null));
    try testing.expect(!streamingBranchSelected(&cfg, chunk_requesting_reporter.getWithoutChunks()));

    // `--include-partial-messages` forces the streaming branch even through
    // that opt-out -- the case that makes the turn-level loop the only retry
    // layer -- because the flag's whole contract is per-chunk deltas.
    try testing.expect(streamingBranchSelected(&cfg, chunk_requesting_reporter.get()));
}

test "callWithAdapter: a cancel between chunks breaks the persistent retry loop" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.interactive_streaming = false;
    cfg.provider_retry_count = 1;

    installSleepRecorder();
    defer resetSleepRecorder();
    setUnattendedRetryForTest(true);
    // After the 1st recorded chunk, the injected sleep sets the global cancel
    // flag; the next chunkedSleep cancellation check must surface UserCancelled.
    test_cancel_after_chunks = 1;

    // An adapter that NEVER succeeds: only the cancel can break the loop.
    var fake = AlwaysRateLimitedAdapter{};
    var adapter = fake.make();

    var fb_out: ?[]const u8 = null;
    const result = callWithAdapter(alloc, &cfg, "anthropic", "opus", false, null, &adapter, fallbackTestRequest(), &fb_out, null);
    try testing.expectError(error.UserCancelled, result);
}

// An adapter that always rate-limits. Used to prove the persistent loop only
// terminates on cancellation, never on its own.
const AlwaysRateLimitedAdapter = struct {
    fn make(self: *AlwaysRateLimitedAdapter) types.ProviderAdapter {
        return .{ .name = "fake", .ctx = @ptrCast(self), .vtable = &vtable };
    }
    const vtable = types.ProviderAdapter.VTable{
        .deinit = deinitImpl,
        .listModels = listModelsImpl,
        .send = sendImpl,
        .stream = streamImpl,
        .healthcheck = healthcheckImpl,
    };
    fn deinitImpl(_: *anyopaque, _: std.mem.Allocator) void {}
    fn listModelsImpl(_: *anyopaque, _: std.mem.Allocator) anyerror![]types.ModelInfo {
        return &.{};
    }
    fn sendImpl(_: *anyopaque, _: std.mem.Allocator, _: types.ModelRequest) anyerror!types.ModelResponse {
        return error.RateLimited;
    }
    fn streamImpl(_: *anyopaque, allocator: std.mem.Allocator, _: types.ModelRequest) anyerror![]const u8 {
        return allocator.dupe(u8, "");
    }
    fn healthcheckImpl(_: *anyopaque, _: std.mem.Allocator) anyerror!void {}
};

// --- Phase 8, Task 6: structured compact-boundary marker (compaction-14) ---

test "forceCompaction appends a structured compact_boundary turn that resume can parse" {
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    const session_id = "boundary-test";

    var history = History.init(alloc, &store);
    defer history.deinit();

    // A pre-compaction history: a deferred-tool load plus a real tool result,
    // so the boundary marker has a discovered tool to record.
    try history.append(session_id, .user, "we must keep src/main.zig stable");
    try history.append(session_id, .tool, "Tool: ToolSearch\nloaded Read");
    try history.append(session_id, .assistant, "decision accepted");

    var snapshot = try allocEmptySnapshot(alloc);
    defer freeSnapshot(alloc, snapshot);

    // No summarizer: the rule-based fallback path. compact_percent is forced to
    // 0 inside forceCompaction, so this always compacts. Trigger = manual.
    //
    // The returned flag is what the runtime sets `last_forced_compaction_applied`
    // from, and it has to come from the compaction's own outcome rather than
    // from "the hooks did not veto": it is the answer to "is there a rewritten
    // conversation to rebuild the wire from?".
    const compacted = try forceCompaction(&history, &snapshot, session_id, 100, 10, 10, null, "", .manual);
    try testing.expect(compacted);

    // The last in-memory turn is the structured boundary system turn.
    const last = history.at(history.len() - 1);
    try testing.expectEqual(types.HistoryRole.system, last.role);
    try testing.expect(std.mem.startsWith(u8, last.content, compaction.COMPACT_BOUNDARY_PREFIX));
    try testing.expect(std.mem.indexOf(u8, last.content, "trigger=manual") != null);
    try testing.expect(std.mem.indexOf(u8, last.content, "ToolSearch") != null);
    // It is NOT the legacy bare note anymore.
    try testing.expect(std.mem.indexOf(u8, last.content, "Conversation compacted by control action.") == null);

    // Resume path: reload the session from disk and confirm the boundary turn
    // round-trips, exposing pre_compact_tokens for telemetry.
    var loaded = try store.load(session_id);
    defer loaded.deinit(alloc);

    var found = false;
    for (loaded.history) |turn| {
        if (turn.role != .system) continue;
        const boundary = (try compaction.parseCompactBoundary(alloc, turn.content)) orelse continue;
        defer compaction.freeDiscoveredTools(alloc, boundary.discovered_tools);
        found = true;
        try testing.expectEqual(types.CompactTrigger.manual, boundary.trigger);
        try testing.expect(boundary.pre_compact_tokens > 0);
        try testing.expectEqual(@as(usize, 1), boundary.discovered_tools.len);
        try testing.expectEqualStrings("ToolSearch", boundary.discovered_tools[0]);
    }
    try testing.expect(found);
}

// Bench tui `slash-compact-replaces-the-history-with-a-summary`. "/compact
// [instructions] -- Free up context by summarizing the conversation so far":
// the summary REPLACES the conversation. `forceCompaction` used to swap the
// snapshot and append a boundary marker while leaving `history` untouched, so
// the next request carried the summary AND every turn it summarised --
// nothing was freed and a prompt the user had compacted away was still on the
// wire. The on-disk transcript is the record a `--resume` replays, so it has
// to keep every turn either way.
test "forceCompaction replaces the in-memory conversation and keeps the transcript on disk" {
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    const session_id = "compact-frees-context";

    var history = History.init(alloc, &store);
    defer history.deinit();

    try history.append(session_id, .user, "Keep BENCHTUI-COMPACTED-AWAY-73 in mind.");
    try history.append(session_id, .assistant, "noted");
    try history.append(session_id, .user, "and this second prompt too");
    try testing.expectEqual(@as(usize, 3), history.len());

    var snapshot = try allocEmptySnapshot(alloc);
    defer freeSnapshot(alloc, snapshot);

    const compacted = try forceCompaction(&history, &snapshot, session_id, 100, 10, 10, null, "", .manual);
    try testing.expect(compacted);

    // The in-memory conversation is now the boundary marker and nothing else:
    // the turns it summarised are gone.
    try testing.expectEqual(@as(usize, 1), history.len());
    try testing.expect(std.mem.startsWith(u8, history.at(0).content, compaction.COMPACT_BOUNDARY_PREFIX));
    for (history.view()) |turn| {
        try testing.expect(std.mem.indexOf(u8, turn.content, "BENCHTUI-COMPACTED-AWAY-73") == null);
        try testing.expect(std.mem.indexOf(u8, turn.content, "second prompt") == null);
    }

    // The summary is what the conversation became, and every request renders
    // it from the snapshot.
    try testing.expect(snapshot.handoff_summary.len > 0);

    // Disk is append-only: the full transcript plus the marker survives, so a
    // resume still has the real conversation to replay.
    var loaded = try store.load(session_id);
    defer loaded.deinit(alloc);
    var saw_original = false;
    for (loaded.history) |turn| {
        if (std.mem.indexOf(u8, turn.content, "BENCHTUI-COMPACTED-AWAY-73") != null) saw_original = true;
    }
    try testing.expect(saw_original);
}

// `/compact` is a thing the user asks for between turns. An AUTO compaction
// is something else: `forceCompactionWithTrigger("auto")` fires at the top of
// a request build and on the `.compact` control action, both INSIDE the round
// loop, with the user's own prompt and the turn's tool_use/tool result turns
// already in history (agent_runtime.zig). Discarding the conversation there
// would drop the verbatim turns of the turn still being served -- the
// question the model is mid-way through answering -- and leave it the summary
// alone. The auto path has its own per-request history transform in
// `prompt_engine.build`; it does not need, and must not get, the in-memory
// replacement that the documented `/compact` contract asks for.
test "an auto compaction keeps the in-flight turn verbatim" {
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    const session_id = "auto-compact-keeps-the-turn";

    var history = History.init(alloc, &store);
    defer history.deinit();

    // The shape of a turn that trips the window at round N: the user's
    // prompt, the assistant turn that called a tool, and the tool result.
    try history.append(session_id, .user, "Find BENCHTUI-INFLIGHT-PROMPT-41 in the tree.");
    try history.append(session_id, .assistant, "calling a tool");
    try history.append(session_id, .tool, "tool=Bash\nargs=rg BENCHTUI-INFLIGHT-PROMPT-41\noutput=src/x.zig:1");

    var snapshot = try allocEmptySnapshot(alloc);
    defer freeSnapshot(alloc, snapshot);

    const compacted = try forceCompaction(&history, &snapshot, session_id, 100, 10, 10, null, "", .auto);
    try testing.expect(compacted);

    // The boundary marker is appended either way -- that is what tells a
    // resume and `/context` where the compaction fell -- but the turns the
    // round loop is still serving are all still there.
    try testing.expectEqual(@as(usize, 4), history.len());
    try testing.expect(std.mem.startsWith(u8, history.at(3).content, compaction.COMPACT_BOUNDARY_PREFIX));
    var saw_prompt = false;
    var saw_tool_result = false;
    for (history.view()) |turn| {
        if (std.mem.indexOf(u8, turn.content, "BENCHTUI-INFLIGHT-PROMPT-41") != null) {
            if (turn.role == .user) saw_prompt = true;
            if (turn.role == .tool) saw_tool_result = true;
        }
    }
    try testing.expect(saw_prompt);
    try testing.expect(saw_tool_result);
}

// Regression (bench-r18 fix-up). `snapshot.open_tasks` is NOT conversation
// prose -- it is the only store the TodoWrite tool writes to and the only
// thing `/todos`, the `open_tasks` CONTEXT block and `/snapshot` read back.
// `maybeCompact` is handed a history, never the live store, so the snapshot it
// returns carries an empty todo list; `forceCompaction` installed that
// snapshot wholesale, so compacting the conversation silently deleted the
// user's checklist. The conversation is summarised; the todo list is carried.
test "a compaction summarises the conversation without deleting the todo list" {
    const alloc = testing.allocator;
    const todos_mod = @import("core/todos.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    const session_id = "compact-keeps-todos";

    var history = History.init(alloc, &store);
    defer history.deinit();

    try history.append(session_id, .user, "Keep BENCHTUI-COMPACTED-AWAY-73 in mind.");
    try history.append(session_id, .assistant, "noted");

    var snapshot = try allocEmptySnapshot(alloc);
    defer freeSnapshot(alloc, snapshot);

    // The TodoWrite tool call: `core/todos.write` IS the only writer, and it
    // writes straight into the snapshot.
    const written = try todos_mod.write(
        alloc,
        &snapshot,
        \\[{"content":"Wire the parser","status":"in_progress","activeForm":"Wiring the parser"},
        \\ {"content":"Add the regression test","status":"pending"},
        \\ {"content":"Read the docs","status":"completed"}]
        ,
    );
    alloc.free(written);
    try testing.expectEqual(@as(usize, 2), snapshot.open_tasks.len);
    try testing.expectEqual(@as(usize, 1), snapshot.completed_tasks.len);

    const compacted = try forceCompaction(&history, &snapshot, session_id, 100, 10, 10, null, "", .manual);
    try testing.expect(compacted);

    // The conversation IS gone -- that is what the user asked for.
    for (history.view()) |turn| {
        try testing.expect(std.mem.indexOf(u8, turn.content, "BENCHTUI-COMPACTED-AWAY-73") == null);
    }

    // `/todos` still reports the list, item for item, in order.
    const listed = try todos_mod.read(alloc, &snapshot);
    defer alloc.free(listed);
    try testing.expect(std.mem.indexOf(u8, listed, "todos (2 open)") != null);
    try testing.expect(std.mem.indexOf(u8, listed, "- [-] Wiring the parser") != null);
    try testing.expect(std.mem.indexOf(u8, listed, "- [ ] Add the regression test") != null);

    // And so does the `open_tasks` CONTEXT block the next request renders.
    try testing.expectEqual(@as(usize, 2), snapshot.open_tasks.len);
    try testing.expectEqualStrings("- [-] Wiring the parser", snapshot.open_tasks[0]);
    try testing.expectEqualStrings("- [ ] Add the regression test", snapshot.open_tasks[1]);
    // The done-archive `todos.write` carries forward survives too, or the
    // next write would silently drop it.
    try testing.expectEqual(@as(usize, 1), snapshot.completed_tasks.len);
    try testing.expectEqualStrings("[done] Read the docs", snapshot.completed_tasks[0]);
}

// Same carry, the other structured store on the snapshot: sticky conditional
// skill activation, whose own declaration in `core/types.zig` says it is
// "persisted on the snapshot so activation survives compaction and resume".
test "a compaction keeps sticky conditional-skill activation" {
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    const session_id = "compact-keeps-skills";

    var history = History.init(alloc, &store);
    defer history.deinit();
    try history.append(session_id, .user, "we must keep going");

    var snapshot = try allocEmptySnapshot(alloc);
    defer freeSnapshot(alloc, snapshot);

    const activated = try alloc.alloc([]const u8, 1);
    activated[0] = try alloc.dupe(u8, "zig-review");
    freeStringSlice(alloc, snapshot.activated_conditional_skills);
    snapshot.activated_conditional_skills = activated;

    try testing.expect(try forceCompaction(&history, &snapshot, session_id, 100, 10, 10, null, "", .manual));

    try testing.expectEqual(@as(usize, 1), snapshot.activated_conditional_skills.len);
    try testing.expectEqualStrings("zig-review", snapshot.activated_conditional_skills[0]);
}

test "History.append mints distinct non-empty uuids and truncateFrom frees them" {
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    var history = History.init(alloc, &store);
    // deinit frees any surviving turns; running under the leak-checking
    // test allocator proves the uuid frees pair with the dups.
    defer history.deinit();

    try history.append("uuid-sess", .user, "first");
    try history.append("uuid-sess", .assistant, "second");

    try testing.expectEqual(@as(usize, 2), history.len());
    const a = history.at(0).uuid;
    const b = history.at(1).uuid;
    try testing.expect(a.len > 0);
    try testing.expect(b.len > 0);
    try testing.expect(!std.mem.eql(u8, a, b));

    // truncateFrom must free the dropped turn's uuid (no leak under the
    // test allocator) and leave the surviving turn intact.
    history.truncateFrom(1);
    try testing.expectEqual(@as(usize, 1), history.len());
    try testing.expectEqualStrings("first", history.at(0).content);
    try testing.expect(history.at(0).uuid.len > 0);
}

// commands-sweep-02: `/branch myfork` re-points to a conversation fork via
// runtime.forkSession -> forkSessionImpl. Drive that exact path against a
// tmp-dir store and assert a NEW session id is minted, the transcript is
// copied, and the returned message carries source-traceability (the old git
// `/branch` did none of this).
test "forkSessionImpl (the /branch fork path) mints a new id and copies the transcript" {
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    // Seed a source session with a small transcript. History.append persists
    // each turn to the source session on disk and tracks it in memory; the fork
    // copies the in-memory view into the new session.
    const source_id = try store.createSessionId();
    defer alloc.free(source_id);

    var history = History.init(alloc, &store);
    defer history.deinit();
    try history.append(source_id, .user, "what is the capital of France");
    try history.append(source_id, .assistant, "Paris");

    var snapshot = try allocEmptySnapshot(alloc);
    defer freeSnapshot(alloc, snapshot);

    // forkSessionImpl mutates session_id.* to the new id (freeing the old) and
    // returns an owned "forked session <src> -> <new> label=<name>" message.
    const source_copy = try alloc.dupe(u8, source_id);
    var active_id: []u8 = source_copy;
    defer alloc.free(active_id);

    const msg = try forkSessionImpl(alloc, &store, &active_id, &history, &snapshot, "myfork");
    defer alloc.free(msg);

    // A genuinely new session id was minted (different from the source).
    try testing.expect(!std.mem.eql(u8, active_id, source_id));

    // Source-traceability: the message names both ids and the requested label.
    try testing.expect(std.mem.indexOf(u8, msg, source_id) != null);
    try testing.expect(std.mem.indexOf(u8, msg, active_id) != null);
    try testing.expect(std.mem.indexOf(u8, msg, "label=myfork") != null);

    // The forked session on disk carries a copy of the source transcript.
    var forked = try store.load(active_id);
    defer forked.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), forked.history.len);
    try testing.expectEqualStrings("what is the capital of France", forked.history[0].content);
    try testing.expectEqualStrings("Paris", forked.history[1].content);

    // The source session is untouched (still present and intact).
    var src_loaded = try store.load(source_id);
    defer src_loaded.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), src_loaded.history.len);
}

test "History.appendWithThinking owns and frees the thinking slice (no leak)" {
    // ui-render-04: a turn carrying extended-thinking text must dupe it
    // into the History allocator and free it exactly once. Running the
    // full lifecycle (append -> truncate -> deinit) under the leak-
    // checking test allocator proves the dupe pairs with the free in
    // freeTurn and there is no double-free.
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    var history = History.init(alloc, &store);
    defer history.deinit();

    // Turn with thinking text.
    try history.appendWithThinking("think-sess", .assistant, "answer one", "step one\nstep two");
    // Turn with no thinking (null) -- exercises the optional path.
    try history.appendWithThinking("think-sess", .assistant, "answer two", null);
    // Turn with empty-string thinking -- must store null, not a 0-len dupe.
    try history.appendWithThinking("think-sess", .assistant, "answer three", "");

    try testing.expectEqual(@as(usize, 3), history.len());
    try testing.expect(history.at(0).thinking != null);
    try testing.expectEqualStrings("step one\nstep two", history.at(0).thinking.?);
    try testing.expect(history.at(1).thinking == null);
    try testing.expect(history.at(2).thinking == null);

    // truncateFrom must free the dropped turn's thinking slice.
    history.truncateFrom(1);
    try testing.expectEqual(@as(usize, 1), history.len());
    try testing.expect(history.at(0).thinking != null);

    // replaceWith must dupe the surviving thinking slice; the leak
    // checker catches a missed free on either the old or the new copy.
    const replacement = [_]types.HistoryTurn{
        .{ .role = .assistant, .content = "kept", .timestamp = 0, .uuid = "", .thinking = "carried over" },
    };
    try history.replaceWith(&replacement);
    try testing.expectEqual(@as(usize, 1), history.len());
    try testing.expectEqualStrings("carried over", history.at(0).thinking.?);

    // clearInMemory must free the thinking slice too.
    history.clearInMemory();
    try testing.expectEqual(@as(usize, 0), history.len());
}

test "recordResponseUsage: per-response snapshot and totals are separate quantities" {
    var status: agent_runtime.TokenStatus = .{};
    var lock: std.Io.Mutex = .init;

    try testing.expectEqual(@as(usize, 0), status.responses);

    recordResponseUsage(&status, &lock, 1201, 17, 0, 64);
    try testing.expectEqual(@as(usize, 1), status.responses);
    try testing.expectEqual(@as(usize, 1201), status.last_input_tokens);
    try testing.expectEqual(@as(usize, 1201), status.total_input_tokens);

    recordResponseUsage(&status, &lock, 1450, 9, 1265, 0);
    // `responses` labels WHICH response the `last_*` snapshot describes, so a
    // consumer can tell "the same step, seen twice" from "two steps".
    try testing.expectEqual(@as(usize, 2), status.responses);
    // The snapshot is the second response alone...
    try testing.expectEqual(@as(usize, 1450), status.last_input_tokens);
    try testing.expectEqual(@as(usize, 9), status.last_output_tokens);
    try testing.expectEqual(@as(usize, 1265), status.last_cache_read_tokens);
    try testing.expectEqual(@as(usize, 0), status.last_cache_creation_tokens);
    // ...while the totals are both responses. Reporting the totals as a
    // message's own usage is what made per-step figures unsummable.
    try testing.expectEqual(@as(usize, 2651), status.total_input_tokens);
    try testing.expectEqual(@as(usize, 26), status.total_output_tokens);
    try testing.expectEqual(@as(usize, 1265), status.total_cache_read_tokens);
    try testing.expectEqual(@as(usize, 64), status.total_cache_creation_tokens);
}

test "provider-reported token counts near maxInt saturate the session totals" {
    var status: agent_runtime.TokenStatus = .{};
    var lock: std.Io.Mutex = .init;
    const huge = std.math.maxInt(usize);
    recordResponseUsage(&status, &lock, huge, 1, huge, 1);
    recordResponseUsage(&status, &lock, huge, huge, 5, 5);
    try std.testing.expectEqual(huge, status.total_input_tokens);
    try std.testing.expectEqual(huge, status.total_output_tokens);
    try std.testing.expectEqual(huge, status.total_cache_read_tokens);
    _ = status.contextOccupiedTokens();
}
