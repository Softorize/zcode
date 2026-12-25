//! sdk-headless wiring: the LIVE dispatch that routes `--print`/`--output-format`
//! and `--input-format stream-json` into the SDK serializers and the
//! bidirectional control protocol.
//!
//! The deep modules (sdk/output.zig, sdk/messages.zig, sdk/structured_io.zig,
//! sdk/control.zig, sdk/stdout_guard.zig) were built and unit-tested in earlier
//! Phase-21 tasks but were never wired into the live process: `--print
//! --output-format json|stream-json` still routed to the legacy
//! `runOneShot`/`encodeExecJson` blob. This module is that missing wiring.
//!
//! Three live paths, all gated behind `CliOptions.headless` (set by `--print`,
//! `run`, `exec`, or any SDK transport flag) and keyed off the output/input
//! format:
//!   - output-format json        : run one headless turn, emit a single SDK
//!                                  `result` object (NOT the legacy blob).
//!   - output-format stream-json  : require --verbose; emit `system:init` first,
//!                                  then the `result`, each as an NDJSON line
//!                                  written through the stdout guard.
//!   - input-format stream-json   : drive the run from stdin NDJSON via
//!                                  structured_io.runDispatchLoop; install the
//!                                  can_use_tool relay so each permission
//!                                  decision is relayed to the host as a
//!                                  `control_request` and resolved from the
//!                                  host's `control_response`; route the live
//!                                  control subtypes (interrupt /
//!                                  set_permission_mode / set_model /
//!                                  set_max_thinking_tokens) into the runtime.
//!
//! Concurrency model: zcode is synchronous one-turn. When a tool needs
//! permission the turn loop calls the relay approver on the SAME thread; the
//! relay writes the `can_use_tool` request to the host and BLOCK-READS the next
//! control_response line from stdin to resolve the decision (the turn is paused
//! inside the gate callback, so this is safe and deadlock-free for the single
//! host<->CLI pair). Live-control subtypes that arrive interleaved with the
//! permission exchange are dispatched as they are read.
//!
//! is_test seam: the live entry points take a `reader`/`writer` so the hermetic
//! suite drives them with in-memory pipes; nothing here touches real stdin/
//! stdout until main.zig passes the real std_io reader/writer behind the
//! headless gate.

const std = @import("std");
const rt = @import("zcode_runtime");
const build_options = @import("build_options");

const std_io = @import("../core/std_io.zig");
const types = @import("../core/types.zig");
const cost_mod = @import("../core/cost.zig");
const config_mod = @import("../core/config.zig");
const policy_mod = @import("../policy/policy.zig");
const logger_mod = @import("../core/logger.zig");
const session_store = @import("../session/store.zig");
const mcp_client = @import("../mcp/client.zig");
const browser_bridge_mod = @import("../mcp/browser_bridge.zig");
const prompt_sections = @import("../core/prompt_sections.zig");
const tool_schemas = @import("../tools/tool_schemas.zig");
const agents_mod = @import("../core/agents.zig");
const uuid_mod = @import("../core/uuid.zig");
const metrics_mod = @import("../core/metrics.zig");
const plugins_mod = @import("../core/plugins.zig");
const http_common = @import("../providers/common.zig");
const permission_decision_mod = @import("../core/permission_decision.zig");
const approval_mod = @import("../core/approval.zig");
const env_mod = @import("../core/env.zig");
const args_json = @import("../core/args_json.zig");
const skills_mod = @import("../core/skills.zig");
const slash_expansion = @import("../core/slash_expansion.zig");
const skill_types = @import("../core/skill_types.zig");
const detached_commands = @import("../core/detached_commands.zig");
const terminate = @import("../core/terminate.zig");

const agent_runtime = @import("../agent_runtime.zig");
const AgentRuntime = agent_runtime.AgentRuntime;
const agent_tools = @import("../agent_tools.zig");
const permission_rules_mod = @import("../core/permission_rules.zig");
const paths_mod = @import("../core/paths.zig");

const output = @import("output.zig");
const messages = @import("messages.zig");
const control = @import("control.zig");
const structured_io = @import("structured_io.zig");
const permission_prompt_tool = @import("permission_prompt_tool.zig");
const hooks_mod = @import("../core/hooks.zig");
const hook_event_mod = @import("../core/hook_event.zig");
const hook_events_mod = @import("../core/hook_events.zig");
const permission_events = @import("../core/permission_events.zig");
const hook_notice = @import("../core/hook_notice.zig");
const repl_mod = @import("../cli/repl.zig");
const repl_help = @import("../cli/repl_help.zig");
const command_inventory = @import("../core/command_inventory.zig");
const command_canonical = @import("../core/command_canonical.zig");
const output_styles_mod = @import("../core/output_styles.zig");
const stdout_guard = @import("stdout_guard.zig");

/// The SDK transport selection resolved from CliOptions. Built by `resolve`
/// from the raw `--output-format` / `--input-format` strings (already parsed
/// into CliOptions) so the dispatcher never re-parses the wire tokens.
pub const Transport = struct {
    output_format: output.OutputFormat,
    input_format: structured_io.InputFormat,
};

/// Resolve the transport from the raw format strings. A null string defaults to
/// `text`. Surfaces output.parse / structured_io.parse usage errors verbatim so
/// the caller can exit non-zero with the already-printed message.
pub fn resolve(output_format: ?[]const u8, input_format: ?[]const u8) !Transport {
    const ofmt = if (output_format) |s| try output.OutputFormat.parse(s) else .text;
    const ifmt = if (input_format) |s| try structured_io.InputFormat.parse(s) else .text;
    return .{ .output_format = ofmt, .input_format = ifmt };
}

/// True when the resolved transport asks for an SDK-shaped path (anything other
/// than plain text output with text input). When false the caller keeps the
/// legacy `run`/`exec` rendering. This is the single switch main.zig uses to
/// decide whether to hand off to this module.
pub fn isSdkShaped(t: Transport) bool {
    return t.output_format != .text or t.input_format != .text;
}

/// The caps + run inputs threaded from the CLI flags, mirroring
/// session_mgmt.HeadlessCaps so this module does not import session_mgmt
/// (which imports half the world). Built by main.zig from CliOptions.
pub const RunCaps = struct {
    max_turns: ?usize = null,
    max_budget_usd: ?f64 = null,
    json_schema: ?[]const u8 = null,
    max_thinking_tokens: ?usize = null,
    /// headless-sdk-02: `--session-id <uuid>` override. When set, the run's
    /// session id is this exact value instead of whatever `store.
    /// createSessionId()` minted, and every SDK message echoes it.
    session_id_override: ?[]const u8 = null,
    /// headless-sdk-02: `--no-session-persistence`. When true, the run's
    /// session file is removed from disk once the turn completes instead of
    /// being left in the sessions directory. This is a best-effort
    /// write-then-remove (the append happens through agent_history.zig,
    /// outside this package's ownership) rather than preventing the write,
    /// but the observable outcome the reference specifies -- no session file
    /// left behind for the run -- is honored.
    no_session_persistence: bool = false,
    /// headless-sdk-14: `--forward-subagent-text`. When true, each completed
    /// Agent/subagent tool call in this turn's stream-json output also emits
    /// the subagent's own (real) prompt as a `user` line and its own (real)
    /// final text as an `assistant` line, both carrying `parent_tool_use_id`
    /// set to that tool call's tool_use id -- see
    /// `maybeForwardSubagentText`. Validated (requires --print and
    /// --output-format=stream-json) by
    /// `sdk_output.validateForwardSubagentTextGate` before a run starts.
    forward_subagent_text: bool = false,
    /// headless-sdk-15: `--prompt-suggestions`. When true, a
    /// `prompt_suggestion` NDJSON line is emitted after each turn's `result`
    /// line in stream-json output -- see `maybeEmitPromptSuggestion`.
    /// Validated (requires --print and --output-format=stream-json) by
    /// `sdk_output.validatePromptSuggestionsGate` before a run starts.
    prompt_suggestions: bool = false,
    /// headless-sdk-missed-185: `--enable-auth-status` (hidden). When true,
    /// a real `auth_status` message is emitted once at session start
    /// (stream-json output only), reflecting the session's ACTUAL resolved
    /// credential source (the same check `system:init.apiKeySource` already
    /// uses) -- see `maybeEmitAuthStatus`. Previously this flag parsed and
    /// the message serializer existed, but no call site anywhere ever
    /// invoked it, so no real invocation could ever produce an `auth_status`
    /// message regardless of the flag.
    enable_auth_status: bool = false,
    /// cli-headless-03: `--permission-prompt-tool mcp__server__tool` -- the
    /// canonical name of an EXTERNAL MCP tool that authorizes every tool call
    /// this run makes. The flag used to be parsed, validated and then dropped
    /// on the floor: nothing in the tree ever constructed
    /// `sdk/permission_prompt_tool.PromptToolDispatcher`, so a CI run that
    /// passed it believed an authorizer was gating tool calls while the
    /// ordinary non-interactive gate decided everything. Non-null installs
    /// that dispatcher as the run's approver; an unresolvable tool name or a
    /// failed/malformed verdict denies (fail closed).
    permission_prompt_tool: ?[]const u8 = null,
    /// cli-headless-07: `--include-partial-messages`. Collects the REAL
    /// per-chunk text deltas the provider streamed and emits them as
    /// `stream_event` lines. Both this and `include_hook_events` below were
    /// advertised in `--help`, parsed into CliOptions, and then read by
    /// nothing -- `output.serializeStreamEvent` and
    /// `output.serializeHookEventSystem` had no production caller at all.
    /// Only honored with `--output-format stream-json` (which is what
    /// `--help` already says), since a `stream_event` line interleaved into
    /// `--output-format json` would break its single-object contract.
    include_partial_messages: bool = false,
    /// cli-headless-07: `--include-hook-events`. Emits one `system` /
    /// `hook_event` line per hook that actually fired during the turn, via
    /// the `core/hooks.setEventObserver` seam. stream-json only, as above.
    include_hook_events: bool = false,
};

/// Everything a headless turn needs that is not part of the transport: the
/// scaffolding the dispatcher builds an AgentRuntime from. main.zig owns these
/// objects (the same ones it passes to runInteractive / runOneShot).
pub const RunContext = struct {
    allocator: std.mem.Allocator,
    cwd: []const u8,
    /// headless-sdk-missed-183: MUTABLE (not `*const`) on purpose. main.zig
    /// owns exactly one live `Config` value for the whole process and every
    /// reader downstream (prompt_engine.zig, prompt_helpers.zig,
    /// agent_runtime.zig) already borrows a pointer to that SAME storage --
    /// widening this field from `*const` to `*` is what lets an
    /// `initialize` control_request's `systemPrompt`/`appendSystemPrompt`
    /// fields (applierSetSystemPrompt/applierSetAppendSystemPrompt) mutate
    /// `cfg.system_prompt_override`/`cfg.append_system_prompt` -- the EXACT
    /// same fields `--system-prompt`/`--append-system-prompt` already write
    /// -- and have that change take effect on the session's NEXT turn, the
    /// same "late injection" the reference's initialize handshake promises.
    /// Every other reader in this file only ever reads through it, so this
    /// is a pure widening: nothing that used to require `*const` breaks.
    cfg: *config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
    /// cli-headless-05: when set, every runtime this context builds is loaded
    /// from this EXISTING session (via `AgentRuntime.initFromSession`) instead
    /// of starting empty, so `--resume`/`--continue` can use the stream-json
    /// transports and the `can_use_tool` control relay -- which previously
    /// exited 2 because the resume path had its own, non-SDK runner. The
    /// caller resolves the id (and applies `--fork-session`) first; this
    /// field is always a concrete, already-existing session id.
    resume_session_id: ?[]const u8 = null,
    caps: RunCaps,
};

/// One completed tool call from a turn, mapped into the shape the stream-json
/// `tool_use`/`tool_result` events and `result.permission_denials` need
/// (headless-sdk-07/missed-182). Built from `agent_runtime.ToolTrace` right
/// after a turn finishes (before the TurnResult that owns the traces is
/// freed) so the mapped fields outlive it.
///
/// `tool_use_id` is the model's OWN id whenever the response carried one: it
/// arrives on `parse_helpers.ToolCall.id`, is stamped onto the trace as
/// `ToolTrace.call_id`, and is what a host correlates these events against the
/// assistant message it just streamed. Only a call with no wire id -- the
/// text-protocol fallback, or a call zcode synthesized locally -- falls back
/// to `toolu_<session>_<round-index>`, which labels nothing but is at least
/// unique within the run.
const ToolEvent = struct {
    tool_use_id: []u8,
    name: []u8,
    input_json: []u8,
    output_text: []u8,
    /// True when the call was never executed because a permission gate denied
    /// or blocked it (ApprovalState.denied / .blocked) -- and not merely
    /// because it is DEFERRED, which blocks it without refusing it. See
    /// `deferred` below.
    denied: bool,
    /// True when a `PreToolUse` hook deferred this call
    /// (`ToolTrace.deferred`): it is the one the result envelope reports under
    /// `deferred_tool_use`, and it is deliberately excluded from `denied`
    /// above so it does not also appear in `permission_denials`. A host that
    /// read the pending call out of the denial array would resume a call its
    /// own hook had just been told was refused.
    deferred: bool = false,
    /// True when the tool_result should carry `is_error: true`.
    ///
    /// Always `agent_tools.traceIsError(trace)` -- the SAME predicate the
    /// model-facing `tool_result` block uses (agent_runtime.zig). It is never
    /// re-derived here: a second, shorter version of it is how the SDK stream
    /// came to report a failed Edit as `is_error: false` while the wire
    /// result for the same call said true. A stream-json consumer reading
    /// `[tool_error=true]`, a ran-and-reported-failure output, or a read-only
    /// tool's refusal marker has no other way to tell a failed call from a
    /// successful one, so the two flags have to be one flag.
    is_error: bool,
    /// Per-step token usage of the model response that requested this call,
    /// carried through from `ToolTrace.request_usage` so the `assistant`
    /// event for this `tool_use` block can report its own step's usage.
    /// Null for a call no model response asked for (the bare-shell direct
    /// dispatch), in which case the event carries no `usage` key.
    usage: ?output.Usage,
    /// The de-duplication id for that response, shared by every event emitted
    /// from it -- see `output.Result.message_id`. Owned; empty when the call
    /// had no requesting response.
    message_id: []u8,

    fn deinit(self: *ToolEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.tool_use_id);
        allocator.free(self.name);
        allocator.free(self.input_json);
        allocator.free(self.output_text);
        if (self.message_id.len > 0) allocator.free(self.message_id);
    }
};

fn freeToolEvents(allocator: std.mem.Allocator, events: []ToolEvent) void {
    for (events) |*e| e.deinit(allocator);
    allocator.free(events);
}

/// headless-sdk-11 (`rewind_files`): one entry in `StreamSession.
/// known_user_messages` -- see that field's doc comment for why this
/// mapping exists.
const UserMessageRecord = struct {
    message_uuid: []u8,
    history_index: usize,
};

/// Free a slice of owned (duped) strings plus the slice itself. Used for the
/// small string lists an `initialize` control_request registers
/// (missed-183: sdk_agent_names / sdk_mcp_server_names).
fn freeOwnedStrings(allocator: std.mem.Allocator, items: [][]u8) void {
    for (items) |i| allocator.free(i);
    if (items.len > 0) allocator.free(items);
}

/// Map a runtime per-response usage snapshot onto the SDK wire `usage` shape.
/// Null when no model response produced the thing being stamped, so the
/// `usage` key is omitted rather than reported as an all-zero block that
/// would claim a step with no tokens.
fn usageFromResponse(u: agent_runtime.ResponseUsage) ?output.Usage {
    if (u.response_index == 0) return null;
    return .{
        .input_tokens = u.input_tokens,
        .output_tokens = u.output_tokens,
        .cache_read_input_tokens = u.cache_read_input_tokens,
        .cache_creation_input_tokens = u.cache_creation_input_tokens,
    };
}

/// The id every `assistant` event emitted from the same model response
/// shares, so a host summing per-step usage can de-duplicate the events a
/// single multi-tool response produced ("all messages in that turn share the
/// same ID, so deduplicate by ID to avoid double-counting").
///
/// Derived from the session id and the response's own sequence number rather
/// than invented per event: a fresh uuid per event would label every event as
/// its own step and inflate any sum over them. It is zcode's own id, not the
/// provider's `message.id` -- zcode does not carry that out of the provider
/// layer -- but it is stable, unique within the run, and groups exactly the
/// events the de-duplication contract is about.
fn messageIdFor(allocator: std.mem.Allocator, session_id: []const u8, response_index: usize) ![]u8 {
    return std.fmt.allocPrint(allocator, "msg_{s}_{d}", .{ session_id, response_index });
}

/// Map a finished turn's `ToolTrace` list into owned `ToolEvent`s. Caller owns
/// the returned slice (free with `freeToolEvents`).
fn buildToolEvents(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    traces: []const agent_runtime.ToolTrace,
) ![]ToolEvent {
    return buildToolEventsFrom(allocator, session_id, traces, 0);
}

/// `buildToolEvents` for a second batch of traces from the SAME run, with
/// `index_base` the number of traces already mapped.
///
/// The synthesized fallback id is `toolu_<session>_<idx>`, used when a trace
/// carries no provider call id, and `idx` is a position within the slice. Two
/// turns of one run mapped separately both start at 0, so without the base the
/// second turn's first call would be handed the first turn's first id -- and a
/// consumer pairing `tool_use` with `tool_result` by id would pair the wrong
/// two blocks.
fn buildToolEventsFrom(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    traces: []const agent_runtime.ToolTrace,
    index_base: usize,
) ![]ToolEvent {
    const out = try allocator.alloc(ToolEvent, traces.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*e| e.deinit(allocator);
        allocator.free(out);
    }
    for (traces, 0..) |t, idx| {
        const id = if (t.call_id.len > 0)
            try allocator.dupe(u8, t.call_id)
        else
            try std.fmt.allocPrint(allocator, "toolu_{s}_{d}", .{ session_id, index_base + idx });
        errdefer allocator.free(id);
        const name = try allocator.dupe(u8, t.name);
        errdefer allocator.free(name);
        // t.args is zcode's internal `key=value` mini-format, never JSON --
        // args_json converts it to the real JSON object the SDK wire shapes
        // require (see that module's doc comment for why).
        const input_json = try args_json.toJsonObject(allocator, t.args);
        errdefer allocator.free(input_json);
        const output_text = try allocator.dupe(u8, t.output);
        errdefer allocator.free(output_text);
        const message_id: []u8 = if (t.request_usage.response_index > 0)
            try messageIdFor(allocator, session_id, t.request_usage.response_index)
        else
            &.{};
        // A deferred call is blocked without being refused, so it is NOT a
        // permission denial -- see `ToolEvent.deferred`.
        const denied = (t.approval_state == .denied or t.approval_state == .blocked) and !t.deferred;
        out[idx] = .{
            .tool_use_id = id,
            .name = name,
            .input_json = input_json,
            .output_text = output_text,
            .denied = denied,
            .deferred = t.deferred,
            // The one predicate, not a copy of its first three arms: see the
            // field's doc comment on `ToolEvent`.
            .is_error = agent_tools.traceIsError(t),
            .usage = usageFromResponse(t.request_usage),
            .message_id = message_id,
        };
        built += 1;
    }
    return out;
}

/// headless-sdk-16 / bench-r23: the `slash_commands` array `system:init`
/// published, re-gathered now -- the sorted list `commands_changed` compares
/// against and resends in full. Caller frees with `freeOwnedStrings`.
fn snapshotPublishedCommandNames(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    disable_slash_commands: bool,
) ![][]u8 {
    var inv = try command_inventory.collect(allocator, cwd, repl_help.builtin_slash_names, .{
        .disable_slash_commands = disable_slash_commands,
    });
    // Hand the `slash_commands` half to the caller and drop the other.
    const out = inv.slash_commands;
    inv.slash_commands = &.{};
    inv.deinit(allocator);
    return out;
}

/// Exact-equality check for two sorted name lists (same length, same names in
/// the same order). Used by `maybeEmitCommandsChanged` to decide whether the
/// skill/command list genuinely changed since the last turn.
fn skillNameListsEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

/// True for the model-facing names the subagent-launcher tool is dispatched
/// under (tools-01: "Agent" is reference-exact; "AgentRun"/"agent_run" are
/// zcode's legacy dispatch-only synonyms -- see agent_tools.isAgentRunTool).
fn isAgentToolName(name: []const u8) bool {
    return std.mem.eql(u8, name, "Agent") or std.mem.eql(u8, name, "AgentRun") or std.mem.eql(u8, name, "agent_run");
}

/// Pull a top-level string field out of a small JSON object, or null when the
/// object doesn't parse, the field is absent, not a string, or empty.
/// Returns an allocator-owned copy; caller frees.
fn extractJsonStringField(allocator: std.mem.Allocator, json_text: []const u8, field: []const u8) !?[]u8 {
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch return null;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const val = obj.get(field) orelse return null;
    const s = switch (val) {
        .string => |str| str,
        else => return null,
    };
    if (s.len == 0) return null;
    return try allocator.dupe(u8, s);
}

/// A completed foreground Agent/subagent tool call's own final text, or null
/// when `output_text` isn't shaped like one (a background spawn's "Agent
/// spawned in background..." message, a denied/blocked call, or any other
/// tool's output). `spawnChildAgent` (agent_runtime.zig) always embeds the
/// child's real final text after a "\n---\n" marker in its enriched output
/// -- this recovers exactly that, never a guess. Borrows from `output_text`.
fn extractSubagentFinalText(output_text: []const u8) ?[]const u8 {
    const marker = "\n---\n";
    const idx = std.mem.indexOf(u8, output_text, marker) orelse return null;
    const text = output_text[idx + marker.len ..];
    if (text.len == 0) return null;
    return text;
}

/// headless-sdk-14 (`--forward-subagent-text`): forward a completed Agent/
/// subagent tool call's own REAL prompt (as a `user` line) and REAL final
/// text (as an `assistant` line), both tagged `parent_tool_use_id = ev.
/// tool_use_id` -- in addition to (not instead of) the normal tool_use/
/// tool_result pair the caller already emitted for `ev`. A no-op for every
/// non-Agent tool, and a no-op whenever the expected shape isn't present
/// (background spawn, denied call): nothing here is ever fabricated.
///
/// Honest, documented scope limit: only the subagent's own PROMPT and FINAL
/// text are forwarded -- not its extended-thinking text, and not each of its
/// own intermediate rounds. zcode's turn loop does not carry a subagent's
/// per-round text or reasoning_text back out through its ToolTrace today (the
/// reference's own "thinking blocks" half of this flag is not yet wired).
fn maybeForwardSubagentText(
    allocator: std.mem.Allocator,
    writer: anytype,
    session_id: []const u8,
    forward_enabled: bool,
    ev: ToolEvent,
) !void {
    if (!forward_enabled) return;
    if (!isAgentToolName(ev.name)) return;

    if (try extractJsonStringField(allocator, ev.input_json, "prompt")) |prompt_text| {
        defer allocator.free(prompt_text);
        const u_uuid = try uuid_mod.allocV4(allocator);
        defer allocator.free(u_uuid);
        const line = try output.serializeForwardedUserText(allocator, prompt_text, ev.tool_use_id, session_id, u_uuid);
        defer allocator.free(line);
        try writer.writeAll(line);
    }

    if (extractSubagentFinalText(ev.output_text)) |final_text| {
        const a_uuid = try uuid_mod.allocV4(allocator);
        defer allocator.free(a_uuid);
        const line = try output.serializeAssistant(allocator, .{
            .session_id = session_id,
            .uuid = a_uuid,
            .parent_tool_use_id = ev.tool_use_id,
            .content = &.{.{ .text = final_text }},
        });
        defer allocator.free(line);
        try writer.writeAll(line);
    }
}

/// Build the `result.permission_denials` entries out of a turn's tool events
/// (headless-sdk-07). The returned slice borrows `tool_name`/`tool_use_id`/
/// `tool_input_json` from `events` -- it must not outlive them.
fn buildPermissionDenials(
    allocator: std.mem.Allocator,
    events: []const ToolEvent,
) ![]output.PermissionDenial {
    var out: std.ArrayList(output.PermissionDenial) = .empty;
    errdefer out.deinit(allocator);
    for (events) |e| {
        if (!e.denied) continue;
        try out.append(allocator, .{
            .tool_name = e.name,
            .tool_use_id = e.tool_use_id,
            .tool_input_json = e.input_json,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// The pending call a `stop_reason: "tool_deferred"` result reports, read off
/// the turn's own tool events so the id, name and input are byte-for-byte the
/// ones already on this run's `tool_use` event for the same call -- rather than
/// a second rendering of the trace that could disagree with it.
///
/// The returned struct BORROWS from `events`, which in both result builders
/// outlives the serialized result line (see `TurnOutcome.deinit` and
/// `StreamSession.last_tool_events`), so nothing here is owned or freed.
fn deferredToolUseFrom(events: []const ToolEvent) ?output.DeferredToolUse {
    for (events) |e| {
        if (!e.deferred) continue;
        return .{ .id = e.tool_use_id, .name = e.name, .input_json = e.input_json };
    }
    return null;
}

/// `deferredToolUseFrom` for a result builder that maps no `ToolEvent`s of its
/// own -- `session_mgmt`'s two headless builders, which free the turn result
/// (and with it the traces) before their caller serializes the result line.
///
/// Returns OWNED strings for that reason, freed by
/// `session_mgmt.freeHeadlessResult` exactly as `result_text`/`session_id` are
/// in those builders. The id is the trace's own `call_id` with no synthesized
/// fallback: `agent_tools.deferDecisionHonoured` only ever defers a call that
/// HAS a model-minted `tool_use` id, because a host cannot resume one that
/// does not.
pub fn deferredToolUseFromTraces(
    allocator: std.mem.Allocator,
    traces: []const agent_runtime.ToolTrace,
) !?output.DeferredToolUse {
    const idx = agent_runtime.firstDeferredTraceIndex(traces) orelse return null;
    const t = traces[idx];
    const id = try allocator.dupe(u8, t.call_id);
    errdefer allocator.free(id);
    const name = try allocator.dupe(u8, t.name);
    errdefer allocator.free(name);
    // `t.args` is zcode's internal `key=value` dialect, never JSON -- the same
    // conversion `buildToolEventsFrom` applies to publish a call's `input`.
    const input_json = try args_json.toJsonObject(allocator, t.args);
    return .{ .id = id, .name = name, .input_json = input_json };
}

/// headless-sdk-15 (`--prompt-suggestions`): a genuine, deterministic guess at
/// the user's next prompt, derived from what actually happened in the turn
/// that just finished -- never a fixed placeholder repeated regardless of
/// input. This is a text heuristic, not an extra model call (see
/// `output.serializePromptSuggestion`'s doc comment on why a full prediction
/// call was judged not worth shipping half-built): it reads the turn's real
/// tool events and final text, in priority order:
///
///   1. Any tool call failed -> ask to fix the error.
///   2. Any tool call touched a file (Write/Edit/MultiEdit/NotebookEdit,
///      via the same `approval_mod.isEditTool` classifier the permission
///      gate itself uses) -> ask to verify the change.
///   3. Any other tool ran (a read, a shell command, ...) -> ask what's next.
///   4. The assistant's own final text reads as a question (ends in "?")
///      -> answer it in the affirmative.
///   5. Otherwise -> a generic "what's next" fallback.
fn derivePromptSuggestion(result_text: []const u8, tool_events: []const ToolEvent) []const u8 {
    for (tool_events) |ev| {
        if (ev.is_error) return "Can you fix the error from the last command and try again?";
    }
    for (tool_events) |ev| {
        if (approval_mod.isEditTool(ev.name)) return "Can you run the tests to confirm that change works?";
    }
    if (tool_events.len > 0) return "What should we do next?";
    const trimmed = std.mem.trim(u8, result_text, " \t\r\n");
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '?') return "Yes, please go ahead.";
    return "What should we do next?";
}

/// Build the `prompt_suggestion` NDJSON line for the turn that just finished,
/// or `null` when `enabled` is false (the common case -- the flag defaults
/// off). Shared by both the one-shot `runOutput` path and the persistent
/// `StreamSession` path so the heuristic and wire format stay in one place.
/// Caller frees the returned slice.
fn buildPromptSuggestionLine(
    allocator: std.mem.Allocator,
    enabled: bool,
    session_id: []const u8,
    result_text: []const u8,
    tool_events: []const ToolEvent,
) !?[]u8 {
    if (!enabled) return null;
    const suggestion = derivePromptSuggestion(result_text, tool_events);
    const line_uuid = try uuid_mod.allocV4(allocator);
    defer allocator.free(line_uuid);
    return try output.serializePromptSuggestion(allocator, suggestion, session_id, line_uuid);
}

/// cli-headless-08: the value for the `result` message's `structured_output`
/// field. When `--json-schema` is in force the model's own final message IS
/// the structured payload -- the runtime's schema-retry loop validates
/// `final_text` against the schema before the turn ends (and reports
/// `terminal_reason == .max_structured_output_retries` when it never
/// conformed) -- so that is what a host must be handed. The field used to
/// echo the CALLER'S OWN SCHEMA back instead, which is not output at all and
/// is something the caller already has.
///
/// Returns "" (field omitted) when no schema was requested, or when the final
/// text is not a JSON value -- a failed or aborted turn carries a
/// human-readable message there, and a host must never be handed that as its
/// structured result. Nothing is ever synthesized to fill the field.
/// Caller owns a non-empty return.
pub fn structuredOutputFor(
    allocator: std.mem.Allocator,
    schema: ?[]const u8,
    final_text: []const u8,
) ![]const u8 {
    if (schema == null) return "";
    const trimmed = std.mem.trim(u8, final_text, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (trimmed[0] != '{' and trimmed[0] != '[') return "";
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return "";
    parsed.deinit();
    return try allocator.dupe(u8, trimmed);
}

/// cli-headless-01: the SDK `result` fields a turn's machine-readable
/// terminal reason implies, before any CLI-cap override is applied.
pub const TerminalMapping = struct {
    subtype: output.ResultSubtype,
    stop_reason: []const u8,
};

/// Map `TurnResult.terminal_reason` -- the agent loop's own machine-readable
/// "why did this turn end" discriminator -- onto the SDK result subtype and
/// `stop_reason`. Every headless result builder seeds its subtype from this
/// BEFORE applying the `--max-turns` / `--max-budget-usd` cap overrides, so a
/// turn that ended for a reason the caps never model (a hard provider failure,
/// a host interrupt, the structured-output retry ceiling, or the configured
/// `max_tool_rounds` with no `--max-turns` flag set) can no longer report
/// `subtype:"success", is_error:false`.
///
/// `.aborted` is mapped to an error deliberately: an interrupted turn never
/// produced an answer, so a `--print` caller must not be told it succeeded.
///
/// ── max_turns_is_not_re_derived ──────────────────────────────────────────
/// This mapping is the WHOLE answer for `--max-turns`, and the three result
/// builders deliberately do NOT second-guess it with a
/// `result.rounds >= max_turns` override of their own.
///
/// Those two numbers are not the same quantity. `--max-turns` feeds
/// `AgentRuntime.max_tool_rounds_override`, which the loop compares against
/// its TOOL-round counter (`if (rounds >= round_budget)`), while
/// `TurnResult.rounds` reports MODEL ROUND TRIPS -- one more than the tool
/// rounds whenever the turn ended on a final answer. Re-deriving the cap from
/// the reported count therefore fired on turns the cap never stopped:
/// `--max-turns 2` on a turn that made one tool round and then answered
/// reported `error_max_turns` / `stop_reason: "max_turns"` / `is_error: true`
/// / exit 1 over a perfectly complete answer, and `--max-turns 1` did the
/// same to a prompt with no tool calls at all.
///
/// The loop is the only thing that knows whether its budget is what stopped
/// it, and it already says so: `agent_runtime` sets `terminal_reason =
/// .max_turns` at exactly that point -- including the case where an early
/// `break` left its `rounds` counter one short of the budget, which that
/// check handles by also looking at the rounds that actually ran and at
/// whether the model's last response was still asking for tool calls.
/// That holds whether the budget came from `--max-turns` or from
/// `max_tool_rounds`. The override also silently outranked an honest
/// `.api_error`/`.aborted` reason on the same turn, which the seeding was
/// added to stop.
pub fn mapTerminalReason(reason: agent_runtime.TerminalReason) TerminalMapping {
    return switch (reason) {
        .completed => .{ .subtype = .success, .stop_reason = "end_turn" },
        .max_turns => .{ .subtype = .error_max_turns, .stop_reason = "max_turns" },
        .max_budget_usd => .{ .subtype = .error_max_budget_usd, .stop_reason = "max_budget_usd" },
        .max_structured_output_retries => .{
            .subtype = .error_max_structured_output_retries,
            .stop_reason = "max_structured_output_retries",
        },
        .aborted => .{ .subtype = .error_during_execution, .stop_reason = "abort" },
        .api_error => .{ .subtype = .error_during_execution, .stop_reason = "error" },
        // The model ended its turn on a tool call it wrote as message text,
        // so nothing ran and there is no answer. Mapped to an error for the
        // same reason `.aborted` is: a `--print` caller that reads exit 0 and
        // the final text would be handed raw tool-call markup as its result.
        .output_contract_violation => .{ .subtype = .error_during_execution, .stop_reason = "error" },
        // The loop stopped itself because the turn was going nowhere. No
        // answer was produced, so this is an error for exactly the reason
        // `.aborted` and `.output_contract_violation` are: a `--print`
        // caller that reads exit 0 would treat the repeated text as the
        // result of work that never finished.
        .no_progress => .{ .subtype = .error_during_execution, .stop_reason = "error" },
        // The turn gave up: the recovery budget was spent on rounds that were
        // empty or carried only internal reasoning. `final_text`
        // is the give-up advice, so reporting success handed a caller that
        // greps `subtype`/`is_error`/exit code a run that looked like it
        // worked while the answer slot held "The model returned no output
        // after several attempts...".
        .empty_model_output => .{ .subtype = .error_during_execution, .stop_reason = "error" },
        // The one non-`.completed` reason that is NOT an error. A `PreToolUse`
        // hook asked for the turn to end with the call pending, and it did:
        // "The turn ends with a result carrying `stop_reason:
        // "tool_deferred"`". Reporting it as a failure would tell every host
        // that reads `is_error`/the exit code that its own hook broke the run,
        // and the one thing a deferral needs to be is resumable.
        .tool_deferred => .{ .subtype = .success, .stop_reason = "tool_deferred" },
    };
}

/// The reason a run reports when it took TWO turns and they disagree.
///
/// Fail closed: an error outranks a completion in either direction, so
/// neither turn can launder the other. When both failed the LATER reason
/// wins, because it is the one whose `final_text` and `api_error_status` the
/// run reports alongside it and the envelope must not contradict itself.
pub fn worstTerminalReason(
    earlier: agent_runtime.TerminalReason,
    later: agent_runtime.TerminalReason,
) agent_runtime.TerminalReason {
    if (agent_runtime.terminalReasonIsFailure(later)) return later;
    if (agent_runtime.terminalReasonIsFailure(earlier)) return earlier;
    // Neither turn failed, but a deferral is still a STOP: a call is waiting
    // for the host. It outranks `.completed` in either direction, because the
    // envelope carries the pending call under `deferred_tool_use` and a
    // `stop_reason: "end_turn"` next to it would tell the host the run was
    // finished and nothing needed resuming.
    if (earlier == .tool_deferred or later == .tool_deferred) return .tool_deferred;
    return later;
}

/// What a run reports when finished background work started a second turn --
/// see `agent_runtime.AgentRuntime.maybeRunBackgroundFollowUpTurn`.
///
/// The three headless drivers each build a different envelope out of the pair
/// and each got the combining subtly wrong on their own, so the combining
/// lives here, once. The per-turn METADATA a driver reports (tool traces,
/// `api_error_status`, `final_usage`, `compaction_applied`) still comes from
/// the last turn, which is the turn that produced it; what this decides is
/// what describes the RUN -- its answer, its outcome, and what it spent.
pub const CombinedTurns = struct {
    /// The run's answer.
    ///
    /// The LAST turn's text, which is the documented contract -- except when
    /// that turn produced no usable answer (it failed, or came back blank),
    /// in which case the turn before it is reported instead. Otherwise a
    /// provider hiccup, a cost ceiling or a `UserPromptSubmit` hook blocking
    /// the synthesized follow-up prompt would replace a perfectly good answer
    /// with an error sentence, and the answer the user actually asked for
    /// would be lost with nothing printed in its place.
    final_text: []const u8,
    /// `worstTerminalReason` over the pair.
    terminal_reason: agent_runtime.TerminalReason,
    /// Fail closed, the way `--strict` has to be: a violation in EITHER turn
    /// is a violation of the run.
    strict_violation: bool,
    /// Every agentic round the RUN made, both turns included. `num_turns` is
    /// what a caller budgets against, so reporting only the last turn's
    /// rounds would understate what was actually spent.
    rounds: usize,
    /// Whether `final_text` came from the follow-up turn, which is exactly
    /// when the earlier turn's result is still unreported and a `text`-output
    /// driver has to print it first. False when the follow-up turn's answer
    /// was discarded, so the earlier result is printed once and only once.
    reports_prior_result: bool,
};

pub fn combineTurns(
    first: *const agent_runtime.TurnResult,
    follow_up: ?*const agent_runtime.TurnResult,
) CombinedTurns {
    const f = follow_up orelse return .{
        .final_text = first.final_text,
        .terminal_reason = first.terminal_reason,
        .strict_violation = first.strict_violation,
        .rounds = first.rounds,
        .reports_prior_result = false,
    };
    const follow_up_answered = !agent_runtime.terminalReasonIsFailure(f.terminal_reason) and
        std.mem.trim(u8, f.final_text, " \t\r\n").len > 0;
    return .{
        .final_text = if (follow_up_answered) f.final_text else first.final_text,
        .terminal_reason = worstTerminalReason(first.terminal_reason, f.terminal_reason),
        .strict_violation = first.strict_violation or f.strict_violation,
        .rounds = first.rounds + f.rounds,
        .reports_prior_result = follow_up_answered,
    };
}

/// The error arm's documented `errors: string[]` for a turn that ended for
/// `reason` -- one stable sentence naming WHY the run failed.
///
/// `sdk/output.serializeResult` falls back to `result_text` when this is
/// empty, which is the whole problem this closes. `result_text` is whatever
/// the turn left in `final_text`, and the loop does not uniformly guarantee
/// that that is a diagnosis: every break that forgot to replace it (the stall
/// guard most of all, before this round) left the model's own prose there, and
/// `serializeResult` then copied that prose into `result`, `error` AND
/// `errors[]`. A consumer reading `errors[0]` to find out what went wrong got
/// a sentence fragment of narration -- "...I'll create both." -- as the
/// failure reason, with nothing in the envelope to tell it apart from a real
/// diagnosis.
///
/// Deriving the array from the typed terminal reason instead makes the field
/// independent of the answer slot by construction: no future break can
/// regress it by forgetting to write a diagnosis, and the strings are stable
/// enough for a pipeline to match on. `result`/`error` still carry the
/// turn's human-readable text, which is the documented behaviour ("Claude
/// Code prints the failure as the result on stdout") and is where the
/// specifics -- which tool, which schema, how many rounds -- live.
///
/// Returns an empty slice for `.completed`: the success arm has no `errors`
/// field at all. The returned slices are static, so nothing frees them.
pub fn terminalReasonErrors(reason: agent_runtime.TerminalReason) []const []const u8 {
    return switch (reason) {
        .completed => &.{},
        .max_turns => &.{"max_turns: the turn reached its agentic-turn budget before producing a final answer."},
        .max_budget_usd => &.{"max_budget_usd: the turn reached its cost ceiling before producing a final answer."},
        .max_structured_output_retries => &.{"max_structured_output_retries: the model never produced output valid against --json-schema within the attempt budget."},
        .aborted => &.{"aborted: the turn was interrupted before producing a final answer."},
        .api_error => &.{"api_error: the request to the model provider failed."},
        .output_contract_violation => &.{"output_contract_violation: the model ended its turn by writing a tool call as message text, so nothing ran and no answer was produced."},
        .no_progress => &.{"no_progress: the loop abandoned the turn because the model kept repeating the same tool call and getting the same result back."},
        .empty_model_output => &.{"empty_model_output: the model produced no visible answer within the recovery budget."},
        // Nothing failed, so there is nothing to report here -- the success
        // arm has no `errors` field at all, and the pending call travels on
        // `deferred_tool_use` instead.
        .tool_deferred => &.{},
    };
}

/// The full outcome of one headless turn: the SDK `result` shape plus the
/// per-tool-call events a stream-json caller replays as `tool_use`/
/// `tool_result` message pairs before the final result line.
const TurnOutcome = struct {
    result: output.Result,
    tool_events: []ToolEvent,

    fn deinit(self: *TurnOutcome, allocator: std.mem.Allocator) void {
        freeResult(allocator, &self.result);
        freeToolEvents(allocator, self.tool_events);
    }
};

/// Run exactly one headless turn against a freshly-built runtime and map the
/// outcome to an SDK `result` plus its per-tool-call events. The returned
/// struct is freed with `TurnOutcome.deinit`. `relay` (when non-null) is
/// installed as the runtime's `sdk_relay` so tool-permission decisions are
/// relayed to the host instead of auto-denied; the relay's `pending_*` fields
/// are refreshed before the turn so its `can_use_tool` requests carry context.
///
/// cli-headless-07: the ordered record of everything a turn produced that
/// `--include-partial-messages` and `--include-hook-events` promise to put on
/// the stream-json wire: the provider's real per-chunk text deltas and the
/// hook-lifecycle events that actually fired. Both are collected during the
/// turn and serialized once it finishes.
///
/// Honest, documented scope limit -- the same one the `tool_use`/
/// `tool_result` interleaving already carries (see this module's doc comment):
/// zcode's turn loop is synchronous batch, so these lines are written after
/// the turn in the real order they occurred, not live mid-turn. Every entry
/// is a real event: a delta is text the provider actually streamed, and a
/// hook entry is a hook that actually ran. Nothing here is synthesized to
/// make the flags look wired.
const TurnEventLog = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// The retry budget to report as an `api_retry` event's `max_retries`:
    /// the session's configured `provider_retry_count`, which is both the
    /// turn-level loop's budget and the number each provider adapter's own
    /// retry loop counts against. The two loops keep SEPARATE counters, so a
    /// request that retried in both announces `attempt: 1` once per layer --
    /// see the note at the `notifyRetryStatus` call in
    /// `agent_history.callWithAdapter`. Set when the retry-event sink is
    /// installed; 0 when it is not.
    retry_budget: u32 = 0,
    /// The hook observer is a process-wide callback, and a background
    /// sub-agent spawned by this turn fires its hooks on its own thread, so
    /// two threads really can append here at once. Guarded for the same
    /// reason `AgentRuntime.token_status_lock` is.
    lock: std.Io.Mutex = .init,

    const Entry = union(enum) {
        /// One real streamed text delta (owned).
        delta: []u8,
        /// One hook event that fired. `event_name` is a static string from
        /// `hook_event.canonicalName`; `tool_name` is owned (empty for
        /// non-tool events).
        hook: struct { event_name: []const u8, tool_name: []u8, blocked: bool },
        /// One hook-execution lifecycle phase, exactly as
        /// `core/hook_events.zig` broadcast it: the `hook_started` /
        /// `hook_progress` / `hook_response` vocabulary
        /// `--include-hook-events` is documented to put on the wire.
        /// `subtype`, `hook_event` and `outcome` are static labels; the rest
        /// is owned (the emitter's slices borrow the hook runner's buffers
        /// for the duration of the callback only).
        lifecycle: struct {
            subtype: []const u8,
            hook_event: []const u8,
            outcome: []const u8,
            hook_id: []u8,
            hook_name: []u8,
            stdout: []u8,
            stderr: []u8,
            exit_code: ?u8,
        },
        /// One tool call a permission gate refused, recorded by the
        /// process-wide denial sink at the moment of the refusal. All three
        /// slices are owned (the gate's are stack/arena-scoped to the
        /// callback).
        denial: struct {
            tool_name: []u8,
            tool_args: []u8,
            reason: []u8,
            permission_mode: []u8,
        },
        /// One hook `systemMessage`, recorded by the process-wide hook-notice
        /// sink at the moment the hook printed it. `hook_event` is a static
        /// string from `hook_event.canonicalName`; `message` is owned (the
        /// emitter's slice borrows the hook runner's buffer for the duration
        /// of the callback only).
        notice: struct { hook_event: []const u8, message: []u8 },
        /// One provider retry that really happened, recorded by the
        /// process-wide retry-event sink. Nothing owned: `error_category` is
        /// a static label from `http_common.retryErrorCategory`.
        retry: struct {
            attempt: u32,
            retry_delay_ms: u64,
            error_status: u16,
            error_category: []const u8,
        },
    };

    /// Free every entry and empty the list. The caller must already hold
    /// `lock` -- `reset` and `deinit` are the two holders.
    fn clearLocked(self: *TurnEventLog) void {
        for (self.entries.items) |entry| switch (entry) {
            .delta => |d| self.allocator.free(d),
            .hook => |h| self.allocator.free(h.tool_name),
            .lifecycle => |l| {
                self.allocator.free(l.hook_id);
                self.allocator.free(l.hook_name);
                self.allocator.free(l.stdout);
                self.allocator.free(l.stderr);
            },
            .denial => |d| {
                self.allocator.free(d.tool_name);
                self.allocator.free(d.tool_args);
                self.allocator.free(d.reason);
                self.allocator.free(d.permission_mode);
            },
            .notice => |n| self.allocator.free(n.message),
            .retry => {},
        };
        self.entries.clearRetainingCapacity();
    }

    /// hl-rev-02: drop the previous turn's entries so ONE session-owned log
    /// can be reused across turns, instead of publishing a fresh per-turn
    /// stack address to the process-wide hook observer. Takes `lock` for the
    /// same reason the appenders do: a background sub-agent thread spawned by
    /// an earlier turn is joined at runtime teardown, not at turn end, so it
    /// can still be appending here while the next turn starts.
    fn reset(self: *TurnEventLog) void {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        self.clearLocked();
    }

    /// hl-rev-02: takes `lock` before touching `entries`. It used to free the
    /// backing store with no lock at all, unlike every appender, so a late
    /// hook firing on a background sub-agent thread raced the free.
    fn deinit(self: *TurnEventLog) void {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        self.clearLocked();
        self.entries.deinit(self.allocator);
    }

    /// `hooks.EventObserver.onEvent`. A hook that matched nothing is not a
    /// lifecycle event the host should be told about, so only hooks that
    /// really ran are recorded. Allocation failure drops the entry rather
    /// than failing the turn -- an observability channel must not be able to
    /// break the run it observes.
    fn onHookEvent(ctx: *anyopaque, obs: hooks_mod.EventObservation) void {
        const self: *TurnEventLog = @ptrCast(@alignCast(ctx));
        if (!obs.ran) return;
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        const tool_name = self.allocator.dupe(u8, obs.tool_name) catch return;
        self.entries.append(self.allocator, .{
            .hook = .{
                // The reference-exact event name ("PreToolUse"), not zcode's own
                // lowercase-dashed `hooks.eventName` spelling: this value goes on
                // the SDK wire, where a host matches it against the documented
                // hook names.
                .event_name = hook_event_mod.canonicalName(obs.event),
                .tool_name = tool_name,
                .blocked = obs.blocked,
            },
        }) catch self.allocator.free(tool_name);
    }

    /// Record one hook-execution lifecycle phase. Same drop-on-OOM and
    /// same-lock discipline as every other appender here: an observability
    /// channel must not be able to break the run it observes, and a hook
    /// firing on a background sub-agent thread really can land here while the
    /// main thread is appending.
    fn appendLifecycle(self: *TurnEventLog, ev: hook_events_mod.Event) void {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);

        const hook_id = self.allocator.dupe(u8, ev.hook_id) catch return;
        const hook_name = self.allocator.dupe(u8, ev.hook_name) catch {
            self.allocator.free(hook_id);
            return;
        };
        const out_text = self.allocator.dupe(u8, ev.stdout) catch {
            self.allocator.free(hook_id);
            self.allocator.free(hook_name);
            return;
        };
        const err_text = self.allocator.dupe(u8, ev.stderr) catch {
            self.allocator.free(hook_id);
            self.allocator.free(hook_name);
            self.allocator.free(out_text);
            return;
        };
        self.entries.append(self.allocator, .{
            .lifecycle = .{
                .subtype = switch (ev.phase) {
                    .started => "hook_started",
                    .progress => "hook_progress",
                    .response => "hook_response",
                },
                .hook_event = ev.hook_event,
                // `outcome` is documented on `hook_response` only.
                .outcome = if (ev.phase == .response) switch (ev.outcome) {
                    .success => "success",
                    .@"error" => "error",
                    .cancelled => "cancelled",
                } else "",
                .hook_id = hook_id,
                .hook_name = hook_name,
                .stdout = out_text,
                .stderr = err_text,
                .exit_code = ev.exit_code,
            },
        }) catch {
            self.allocator.free(hook_id);
            self.allocator.free(hook_name);
            self.allocator.free(out_text);
            self.allocator.free(err_text);
        };
    }

    /// Record one refused tool call, exactly as the gate that refused it
    /// reported it. Same drop-on-OOM and same-lock discipline as every other
    /// appender here -- a call refused on a background sub-agent thread lands
    /// here while the main thread is appending.
    fn appendDenial(self: *TurnEventLog, denial: permission_events.Denial) void {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);

        const tool_name = self.allocator.dupe(u8, denial.tool_name) catch return;
        const tool_args = self.allocator.dupe(u8, denial.tool_args) catch {
            self.allocator.free(tool_name);
            return;
        };
        const reason = self.allocator.dupe(u8, denial.reason) catch {
            self.allocator.free(tool_name);
            self.allocator.free(tool_args);
            return;
        };
        const mode = self.allocator.dupe(u8, denial.permission_mode) catch {
            self.allocator.free(tool_name);
            self.allocator.free(tool_args);
            self.allocator.free(reason);
            return;
        };
        self.entries.append(self.allocator, .{
            .denial = .{
                .tool_name = tool_name,
                .tool_args = tool_args,
                .reason = reason,
                .permission_mode = mode,
            },
        }) catch {
            self.allocator.free(tool_name);
            self.allocator.free(tool_args);
            self.allocator.free(reason);
            self.allocator.free(mode);
        };
    }

    /// Record one hook `systemMessage`. Same drop-on-OOM and same-lock
    /// discipline as every other appender here -- a hook firing on a
    /// background sub-agent thread really can land here while the main thread
    /// is appending.
    fn appendNotice(self: *TurnEventLog, notice: hook_notice.Notice) void {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        const message = self.allocator.dupe(u8, notice.message) catch return;
        self.entries.append(self.allocator, .{
            .notice = .{ .hook_event = notice.hook_event, .message = message },
        }) catch self.allocator.free(message);
    }

    /// Point the process-wide hook-notice sink at this log, so each hook
    /// `systemMessage` becomes a `system`/`info` line in the order it
    /// happened.
    ///
    /// Not behind `--include-hook-events`: the documented row names the
    /// output FORMAT -- "In Agent SDK and `--output-format stream-json`
    /// output, it can arrive as an `SDKInformationalMessage`" -- the same way
    /// `permission_denied` and `api_retry` do. Gating a hook's one
    /// operator-facing message behind an observability switch would hide
    /// every hook warning from the run that configured it.
    fn installNoticeListener(self: *TurnEventLog) void {
        g_notice_sink = self;
        hook_notice.instance.setListener(onHookNotice);
    }

    /// Point the process-wide denial sink at this log, so each refusal
    /// becomes a `system`/`permission_denied` line in the order it happened.
    ///
    /// Not behind a flag: "With `--output-format stream-json`, denials appear
    /// as `permission_denied` system messages" names the output format and
    /// nothing else -- the same way `api_retry` is not behind one.
    fn installDenialListener(self: *TurnEventLog) void {
        g_denial_sink = self;
        permission_events.instance.setListener(onPermissionDenied);
    }

    /// Point the process-wide hook-execution emitter at this log.
    ///
    /// `all_events` is `--include-hook-events`. It is passed straight to
    /// `setAllEnabled`, the emitter's own gate for everything outside
    /// `SessionStart`/`Setup` -- the two the docs say stream "always ... and
    /// don't need this option". So a stream-json run installs the listener
    /// unconditionally and gets exactly those two for free, and the flag adds
    /// the rest.
    fn installLifecycleListener(self: *TurnEventLog, all_events: bool) void {
        g_hook_lifecycle_sink = self;
        hook_events_mod.instance.setListener(onHookLifecycleEvent);
        hook_events_mod.instance.setAllEnabled(all_events);
    }

    /// `ProgressReporter.emit_stream_chunk`. Same drop-on-OOM discipline.
    fn onChunk(ctx: *anyopaque, chunk: []const u8) void {
        const self: *TurnEventLog = @ptrCast(@alignCast(ctx));
        if (chunk.len == 0) return;
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        const owned = self.allocator.dupe(u8, chunk) catch return;
        self.entries.append(self.allocator, .{ .delta = owned }) catch self.allocator.free(owned);
    }

    /// `http_common.RetryEventCallback.on_retry`, fired through
    /// `notifyRetryStatus` right before a backoff sleep by BOTH retry layers:
    /// each provider adapter's own non-streaming `send` loop, and
    /// `agent_history.callWithAdapter`'s turn-level loop, which is the only
    /// one that retries a streaming (`streamLive`) failure. Same
    /// drop-on-OOM discipline as the other appenders, and the
    /// same lock: a background sub-agent's provider call retries on its own
    /// thread. Nothing is synthesized -- an entry here is a retry that
    /// actually happened.
    fn onRetryEvent(ctx: ?*anyopaque, event: http_common.RetryEvent) void {
        const self: *TurnEventLog = @ptrCast(@alignCast(ctx orelse return));
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        self.entries.append(self.allocator, .{
            .retry = .{
                .attempt = event.attempt,
                .retry_delay_ms = event.retry_delay_ms,
                .error_status = event.error_status,
                .error_category = event.error_category,
            },
        }) catch {};
    }

    fn retryEventCallback(self: *TurnEventLog) http_common.RetryEventCallback {
        return .{ .ctx = @ptrCast(self), .on_retry = onRetryEvent };
    }

    fn noopUpdate(ctx: *anyopaque, summary: []const u8) void {
        _ = ctx;
        _ = summary;
    }

    fn observer(self: *TurnEventLog) hooks_mod.EventObserver {
        return .{ .ctx = @ptrCast(self), .onEvent = onHookEvent };
    }

    /// A reporter whose ONLY job is to collect chunk deltas.
    /// `stream_chunks_requested` is what makes `agent_history` take the
    /// streaming provider path for this non-interactive run; without it a
    /// headless turn calls `adapter.send` and there are no deltas to report.
    fn reporter(self: *TurnEventLog) repl_mod.ProgressReporter {
        return .{
            .ctx = @ptrCast(self),
            .update = noopUpdate,
            .emit_stream_chunk = onChunk,
            .stream_chunks_requested = true,
        };
    }

    /// Write the collected lines, in order, to `writer`. `session_id` is the
    /// turn's real session id, which is why this runs after the turn.
    fn emit(self: *TurnEventLog, writer: anytype, session_id: []const u8) !void {
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        for (self.entries.items) |entry| switch (entry) {
            .delta => |d| {
                const uuid = try uuid_mod.allocV4(self.allocator);
                defer self.allocator.free(uuid);
                const line = try output.serializeStreamEvent(self.allocator, d, "", uuid, session_id);
                defer self.allocator.free(line);
                try writer.writeAll(line);
            },
            .hook => |h| {
                const line = try output.serializeHookEventSystem(self.allocator, h.event_name, h.tool_name, "", session_id);
                defer self.allocator.free(line);
                try writer.writeAll(line);
            },
            .lifecycle => |l| {
                const uuid = try uuid_mod.allocV4(self.allocator);
                defer self.allocator.free(uuid);
                const line = try output.serializeHookLifecycle(self.allocator, .{
                    .subtype = l.subtype,
                    .hook_id = l.hook_id,
                    .hook_name = l.hook_name,
                    .hook_event = l.hook_event,
                    .stdout = l.stdout,
                    .stderr = l.stderr,
                    // The documented `output` is what the hook produced; for a
                    // command hook that is its stdout, which is also what the
                    // hook engine itself parses.
                    .output = l.stdout,
                    .exit_code = l.exit_code,
                    .outcome = l.outcome,
                    .uuid = uuid,
                    .session_id = session_id,
                });
                defer self.allocator.free(line);
                try writer.writeAll(line);
            },
            .denial => |d| {
                const uuid = try uuid_mod.allocV4(self.allocator);
                defer self.allocator.free(uuid);
                // zcode's internal `key=value` arg dialect is never JSON --
                // the same `args_json` conversion the `tool_use` blocks get,
                // so the refused call's input reads identically wherever a
                // consumer finds it.
                const input_json = try args_json.toJsonObject(self.allocator, d.tool_args);
                defer self.allocator.free(input_json);
                const line = try output.serializePermissionDenied(self.allocator, .{
                    .tool_name = d.tool_name,
                    .tool_input_json = input_json,
                    .reason = d.reason,
                    .permission_mode = d.permission_mode,
                    .session_id = session_id,
                    .uuid = uuid,
                });
                defer self.allocator.free(line);
                try writer.writeAll(line);
            },
            .notice => |n| {
                const uuid = try uuid_mod.allocV4(self.allocator);
                defer self.allocator.free(uuid);
                const line = try output.serializeHookNotice(self.allocator, .{
                    .message = n.message,
                    .hook_event_name = n.hook_event,
                    .session_id = session_id,
                    .uuid = uuid,
                });
                defer self.allocator.free(line);
                try writer.writeAll(line);
            },
            .retry => |r| {
                const uuid = try uuid_mod.allocV4(self.allocator);
                defer self.allocator.free(uuid);
                const line = try output.serializeApiRetry(self.allocator, .{
                    .attempt = r.attempt,
                    .max_retries = self.retry_budget,
                    .retry_delay_ms = r.retry_delay_ms,
                    .error_status = r.error_status,
                    .error_category = r.error_category,
                    .session_id = session_id,
                    .uuid = uuid,
                });
                defer self.allocator.free(line);
                try writer.writeAll(line);
            },
        };
    }
};

/// `hook_events.Listener` is a bare function pointer with no context
/// parameter, so the log the process-wide hook-execution emitter writes into is
/// published here. Same single-transitional-global discipline, and the same
/// install/uninstall ordering rules, as `hooks.setEventObserver`'s observer
/// beside it: installed around a stream-json run that asked for hook events,
/// and cleared only once every thread that could still fire a hook has been
/// joined. Null (the default) means the emitter's events are dropped, which is
/// what every run without `--include-hook-events` wants.
var g_hook_lifecycle_sink: ?*TurnEventLog = null;

/// `hook_events.Listener`. A no-op when no run has published a sink.
fn onHookLifecycleEvent(ev: hook_events_mod.Event) void {
    const sink = g_hook_lifecycle_sink orelse return;
    sink.appendLifecycle(ev);
}

/// Drop the published sink and stop the emitter. Mirrors
/// `hooks.setEventObserver(null)`: the global goes first, the storage it
/// pointed at is freed after.
fn uninstallHookLifecycleListener() void {
    hook_events_mod.instance.setListener(null);
    hook_events_mod.instance.setAllEnabled(false);
    g_hook_lifecycle_sink = null;
}

/// `permission_events.Listener` is a bare function pointer with no context
/// parameter, so the log the process-wide denial sink writes into is published
/// here -- same single-transitional-global discipline, and the same
/// install/uninstall ordering rules, as `g_hook_lifecycle_sink` above.
var g_denial_sink: ?*TurnEventLog = null;

/// `permission_events.Listener`. A no-op when no run has published a sink.
fn onPermissionDenied(denial: permission_events.Denial) void {
    const sink = g_denial_sink orelse return;
    sink.appendDenial(denial);
}

/// Drop the published sink and stop the broadcast. The global goes first, the
/// storage it pointed at is freed after.
fn uninstallDenialListener() void {
    permission_events.instance.setListener(null);
    g_denial_sink = null;
}

/// `hook_notice.Listener` is a bare function pointer with no context
/// parameter, so the log the process-wide hook-notice sink writes into is
/// published here -- same single-transitional-global discipline, and the same
/// install/uninstall ordering rules, as `g_denial_sink` above.
var g_notice_sink: ?*TurnEventLog = null;

/// `hook_notice.Listener`. A no-op when no run has published a sink.
fn onHookNotice(notice: hook_notice.Notice) void {
    const sink = g_notice_sink orelse return;
    sink.appendNotice(notice);
}

/// Drop the published sink and stop routing notices into it. The global goes
/// first, the storage it pointed at is freed after.
///
/// This does not silence the channel: with no listener installed the emitter
/// falls back to stderr, which is exactly what a note raised after this run's
/// last stream line needs -- it has nowhere structured left to go, and
/// dropping it would lose it.
fn uninstallNoticeListener() void {
    hook_notice.instance.setListener(null);
    g_notice_sink = null;
}

/// cli-headless-03: the live wiring for `--permission-prompt-tool`. Holds the
/// two pieces the flag needs -- the MCP-backed `Dispatcher` and the shared
/// `RelayApprover` that drives request building, tool_use_id dedup and the
/// fail-safe deny -- in one value whose address is stable for the run, since
/// the approver's dispatcher borrows `&self.dispatcher`.
///
/// This occupies exactly the same seam as the `can_use_tool` host relay and
/// takes precedence over it: the operator named a specific authorizer, so it
/// decides, and a run whose authorizer cannot be reached denies rather than
/// falling back to the local gate.
/// cli-headless-03 test seam: the MCP invoker `PromptToolGate` builds with.
/// Null in production -- always, since nothing but this file's tests ever
/// assigns it -- which means the real `mcp.Client`. A test installs a stub
/// authorizer so a VERDICT is observable end to end without standing up a
/// live MCP server, which is the only way to prove the flag is wired: an
/// unreachable authorizer denies exactly like the plain non-interactive gate
/// already did, so the failure direction alone cannot tell the two apart.
var test_prompt_tool_invoker: ?permission_prompt_tool.Invoker = null;

const PromptToolGate = struct {
    dispatcher: permission_prompt_tool.PromptToolDispatcher,
    approver: structured_io.RelayApprover = undefined,

    /// `invoker.invokeFn` for the real MCP client: `mcp.Client.invoke` already
    /// has exactly the (server, tool, payload) -> owned result-text shape the
    /// `Invoker` contract specifies.
    fn invokeMcp(ctx: *anyopaque, server: []const u8, tool: []const u8, payload: []const u8) anyerror![]u8 {
        const client: *mcp_client.Client = @ptrCast(@alignCast(ctx));
        return client.invoke(server, tool, payload);
    }

    /// Two-phase on purpose: `arm` wires the approver to `&self.dispatcher`,
    /// so it must run after `self` is at its final address.
    fn init(rc: RunContext, tool_name: []const u8) PromptToolGate {
        return .{
            .dispatcher = permission_prompt_tool.PromptToolDispatcher.init(
                rc.allocator,
                test_prompt_tool_invoker orelse .{ .ctx = @ptrCast(rc.mcp), .invokeFn = invokeMcp },
                tool_name,
            ),
        };
    }

    fn arm(self: *PromptToolGate) void {
        self.approver = structured_io.RelayApprover.init(self.dispatcher.allocator, self.dispatcher.dispatcher());
    }

    fn deinit(self: *PromptToolGate) void {
        self.approver.deinit();
    }

    /// The runtime-facing approval handler, identical in shape to the host
    /// relay's, so `agent_tools.effectiveApproval` routes every permission
    /// decision through the named tool.
    fn handler(self: *PromptToolGate) agent_runtime.ApprovalHandler {
        return .{
            .ctx = @ptrCast(&self.approver),
            .prompt = structured_io.RelayApprover.promptCb,
            .setPending = structured_io.RelayApprover.setPendingCb,
            // The named authorizer may approve a call with a rewritten input;
            // this is how the tool gate collects it.
            .updatedInput = structured_io.RelayApprover.updatedInputCb,
            // This authorizer is a program, not a person. The one gate that
            // has to know the difference is `requiresUserInteraction`: mcp,
            // "Require approval for a specific tool" -- "The prompt has to
            // reach a person. In non-interactive mode with
            // `--permission-prompt-tool`, an allow result from the prompt tool
            // for a flagged tool is converted to a deny." Set here, on the
            // only handler built from `--permission-prompt-tool`, so the flag
            // cannot drift from the flag it describes.
            .prompt_tool = true,
        };
    }
};

/// hl-rev-01: fire the `SessionStart` plugin event for a headless session,
/// exactly once, from the single place every live transport builds its runtime.
///
/// The legacy runners all fire it (`session_mgmt.runOneShot`,
/// `runHeadlessResult`, `runHeadlessResumeResult`), and `--resume`/`--continue
/// --print --output-format json` used to go through one of them. Routing every
/// SDK-shaped transport through `runHeadlessDispatch` (cli-headless-05) moved
/// that path off the legacy runner, which silently dropped the event: a plugin
/// hooking SessionStart stopped running for a resumed headless turn. Firing it
/// here puts the fresh and the resumed SDK paths back on a par with the legacy
/// runner rather than only patching the resumed one.
///
/// Silent by construction: under any SDK transport stdout carries NDJSON only,
/// so a plugin's prose must never be written there (cli-headless-02). A
/// blocking SessionStart plugin aborts the session, which is what the legacy
/// runners' `try runPluginEventSilent(...)` does too -- a plugin that vetoes
/// the session must not be downgraded to a warning just because the transport
/// changed.
fn firePluginSessionStart(rc: RunContext) !void {
    var result = try plugins_mod.run(rc.allocator, .{
        .event = .session_start,
        .cwd = rc.cwd,
    });
    defer result.deinit(rc.allocator);
    if (result.blocked) return error.PluginBlocked;
}

/// cli-headless-05: build the session runtime for a headless run -- loaded
/// from `rc.resume_session_id` when the caller is continuing an EXISTING
/// session, brand-new otherwise. Shared by the one-shot `runTurn` and the
/// stream-json `StreamSession.ensureRuntime`, which is what makes a resumed
/// session behave identically on every live transport (including the
/// `can_use_tool` control relay) instead of needing its own non-SDK runner.
/// The caller resolves the id and applies `--fork-session` beforehand.
fn buildRuntime(rc: RunContext) !AgentRuntime {
    // hl-rev-01: before the runtime exists, so a vetoing plugin aborts with
    // nothing yet to tear down. Both callers (`runTurn` and
    // `StreamSession.ensureRuntime`) build exactly one runtime per session, so
    // this fires once per session on every live transport.
    try firePluginSessionStart(rc);
    var runtime = try initRuntimeFor(rc);
    errdefer runtime.deinit();
    // bench-r22: the per-run COST ceiling, applied at the one seam both live
    // transports build their runtime through, rather than at each of them.
    //
    // It belongs on the runtime because the TURN LOOP is the only place that
    // can act on it: the result builders further down read the same cap, but
    // all they can do is relabel the subtype of a run that already finished
    // with `success`. While that was the only reader, `--max-budget-usd` did
    // not do the one thing it is documented to do -- "Stop the run once
    // estimated spend on API calls reaches this amount" -- and a
    // `--max-budget-usd 0.01` run against a looping model was seen billing an
    // estimated $10.50 over eight requests, ended by the no-progress guard,
    // with no mention of the budget anywhere in its result (the relabel could
    // not fire either, because the subtype was already an error).
    if (rc.caps.max_budget_usd) |b| runtime.max_budget_usd_override = b;
    return runtime;
}

/// `buildRuntime`'s two constructors, split out so the caps above are applied
/// on one path instead of once per `return`.
fn initRuntimeFor(rc: RunContext) !AgentRuntime {
    if (rc.resume_session_id) |sid| {
        var loaded = try rc.store.load(sid);
        defer loaded.deinit(rc.allocator);
        // initFromSession clones the snapshot, dupes the id and replaces the
        // history, so `loaded` is free to die at the end of this scope.
        return AgentRuntime.initFromSession(
            rc.allocator,
            rc.cwd,
            rc.cfg,
            rc.policy,
            rc.audit,
            rc.store,
            rc.mcp,
            rc.browser,
            &loaded,
            false,
            rc.auto_approve_high,
            rc.strict,
            rc.yolo_mode,
        );
    }
    return AgentRuntime.init(
        rc.allocator,
        rc.cwd,
        rc.cfg,
        rc.policy,
        rc.audit,
        rc.store,
        rc.mcp,
        rc.browser,
        false,
        rc.auto_approve_high,
        rc.strict,
        rc.yolo_mode,
    );
}

/// This is the single-turn core shared by all three live paths; the stream-json
/// input loop calls it once per `user` message.
fn runTurn(
    rc: RunContext,
    prompt: []const u8,
    relay: ?agent_runtime.ApprovalHandler,
    /// cli-headless-07: the chunk-collecting reporter for
    /// `--include-partial-messages`, or null (the default for every other
    /// headless run, which keeps the non-streaming provider path).
    reporter: ?repl_mod.ProgressReporter,
) !TurnOutcome {
    const allocator = rc.allocator;
    // Both documented duration fields are measured across THIS turn -- from
    // here, not from process start, so a long-lived stream-json session
    // reports each turn's own duration rather than its age. Opened before the
    // runtime is built, because building it (and running the prompt's slash
    // expansion and its UserPromptSubmit hooks) is time the caller waited.
    var span = metrics_mod.DurationSpan.start();
    var runtime = try buildRuntime(rc);
    defer runtime.deinit();
    // A SIGTERM from here on is handled cooperatively rather than by exiting
    // from the signal handler: this frame owns a runtime whose `deinit` fires
    // `SessionEnd`, and the agent loop below it polls the flag at every round
    // boundary. `core/terminate.zig` has the argument; `main.zig` does the
    // actual exit, once this function's `defer`s -- that `deinit` included --
    // have run. Armed after `buildRuntime`, because nothing polls during it.
    terminate.arm();
    defer terminate.disarm();
    prompt_sections.setGlobal(&runtime.prompt_sections_registry);

    // Install the host relay (can_use_tool) ahead of the local gate. With it
    // set, agent_tools.effectiveApproval routes every permission decision to
    // the relay even though the session is non-interactive.
    runtime.sdk_relay = relay;

    // headless-sdk-02: --session-id overrides whatever store.createSessionId()
    // minted, mirroring the exact reassignment pattern the resume path already
    // uses (initFromLoaded, ~line 1007-1009: free the old owned session_id,
    // dupe the new one in).
    if (rc.caps.session_id_override) |sid| {
        const override_id_1 = try allocator.dupe(u8, sid);
        allocator.free(runtime.session_id);
        runtime.session_id = override_id_1;
    }

    if (rc.caps.max_turns) |mt| runtime.max_tool_rounds_override = mt;
    if (rc.caps.max_thinking_tokens) |tk| runtime.setReasoningTokens(@intCast(tk));
    if (rc.caps.json_schema) |schema| {
        runtime.pending_response_schema = try allocator.dupe(u8, schema);
    }

    if (rc.initial_agent) |agent_name| {
        const activation = try runtime.activateMainSessionAgent(agent_name);
        defer allocator.free(activation);
    }

    // ── A SessionStart hook's `initialUserMessage` ────────────────────────
    //
    // "String used as the first user message of the session, in
    // non-interactive mode with the `-p` flag. It becomes the first turn even
    // if you pass no prompt. A prompt you do pass follows as the next turn."
    //
    // This is the driver the sentence is about, and the field needs something
    // only a driver has: a turn of its own. `AgentRuntime.runTurn` runs the
    // prompt it is handed, so two turns means asking for two turns -- which
    // is also why the value is read HERE and not inside the runtime's own
    // turn, where SessionStart used to fire for the first time. `take...`
    // fires the event if it has not fired yet; the in-turn
    // `maybeFireSessionStart` then becomes the no-op it already is on every
    // later turn, so the hook still runs exactly once.
    //
    // Nothing else moves: the hook's `additionalContext` is injected into
    // history by `fireLifecycleHook` exactly as before, and a session whose
    // SessionStart hooks supply no `initialUserMessage` takes the same single
    // turn it always did.
    const hook_first_message: ?[]u8 = runtime.takePendingInitialUserMessage();
    defer if (hook_first_message) |m| allocator.free(m);

    // A headless prompt may itself be a slash invocation -- `--print
    // "/bench-brief"`, `--print "/frontend:component Button"`,
    // `--print "/benchplug:review"`. The REPL has always expanded those
    // against the custom-command and skill registries; this path did not, so
    // the literal slash text was sent to the model and every custom command,
    // every `$ARGUMENTS` template, every `commands/<dir>/` namespace and every
    // plugin skill was inert in exactly the mode CI and scripts use. Both
    // front ends now go through `core/slash_expansion`.
    //
    // A `/name` that matches nothing is left ALONE rather than rejected: a
    // prompt can legitimately start with a slash (`/usr/bin/env is missing --
    // why?`), and this path has no interactive unknown-command UX to fall
    // through to.
    //
    // cli-flags-15: `--disable-slash-commands` ("Disable all skills and
    // commands for this session") gates the expansion here, exactly as the
    // REPL's custom-command fallthrough gates its own resolver call. With the
    // flag set the prompt is handed to the model verbatim -- a `/name` is
    // ordinary user text and nothing more -- which also means no
    // `allowed-tools` grant, because the grant below hangs off this very
    // `expansion`. That is the point of the switch: an unattended job over a
    // shared checkout must not have a workspace-supplied `commands/*.md` body
    // (or its tool grant) reach the model.
    // ── bench-r27: a BUILT-IN command this run answers itself ─────────────
    //
    // `slash_expansion` resolves custom commands and skills, and its own doc
    // comment says built-ins are matched by the caller before it runs "so they
    // always win" -- but this caller matched none, so every built-in was inert
    // here. output-styles, "Change your output style" is explicit that one of
    // them is not: "`/output-style <style>` ... also works in non-interactive
    // mode and Agent SDK sessions". A scripted caller or an SDK host has no
    // menu and no REPL, so the command IS the interface, and sending its text
    // to the model instead spends a request to have the style not change.
    //
    // This is only ONE of the four non-interactive entries, and it serves only
    // the single-turn SDK transports (`--output-format json|stream-json`).
    // `builtinCommandAnswer`'s own doc comment lists the other three and why
    // each has to call it for itself; a dispatch here alone would have fixed
    // `/output-style` on this transport and left plain `-p` text output and
    // Agent SDK sessions sending it to the model.
    //
    // `builtinCommandAnswer` returns the answer for a built-in it owns and
    // null for everything else, so an unmatched `/name` still falls through to
    // the expansion below and then, unresolved, to the model as ordinary text
    // (errors, "Unknown command": "In every other session, it sends the prompt
    // to Claude as a normal message instead"). Gated by
    // `--disable-slash-commands` on exactly the same terms as the expansion --
    // "Disable all skills and commands for this session" -- so with the flag
    // set a `/output-style` is user text and nothing more.
    const local_answer: ?[]u8 = if (rc.cfg.disable_slash_commands)
        null
    else
        try builtinCommandAnswer(allocator, &runtime, prompt);
    defer if (local_answer) |a| allocator.free(a);

    var expansion: slash_expansion.Outcome = if (rc.cfg.disable_slash_commands or local_answer != null)
        .none
    else
        try slash_expansion.resolve(allocator, runtime.cwd, prompt, runtime.session_id);
    defer switch (expansion) {
        .none => {},
        .message, .aborted => |m| allocator.free(m),
        .expanded => |*e| e.deinit(allocator),
    };
    // `allowed-tools` on the command/skill grants its tools for the turn that
    // invoked it (docs: "the tools Claude may use without asking during the
    // turn that invoked the command"). Both words matter, and the grant used to
    // honour neither: it was added to the session's permission-rule store, so a
    // workspace-supplied `.claude/commands/foo.md` declaring
    // `allowed-tools: Bash(curl:*)` silenced the approval prompt for the rest of
    // the run, and -- because that store gets flushed to disk by an unrelated
    // `/permissions add` -- potentially for every future session. The grant is
    // now ephemeral and handed back the moment this turn is done, and the REPL
    // dispatch path applies the identical policy, so one resolver means one
    // behaviour across both front ends.
    var tools_grant = AgentRuntime.AllowedToolsGrant{};
    defer runtime.revokeTurnAllowedTools(&tools_grant);

    // The other half of the same frontmatter pair: a skill's
    // `disallowed-tools` removes those tools from the model's pool while the
    // skill is active, and the restriction is scoped to the invoking turn the
    // same way the grant is. `allowed-tools` deliberately installs nothing --
    // the docs say it "does not restrict which tools are available: every tool
    // remains callable" -- so only a non-empty `disallowed-tools` arms it.
    // Enforced at tool dispatch by `AgentRuntime.blockedBySkillRestriction`.
    //
    // It lands in the runtime's TURN-scoped slot: the model's slot is "last
    // inline skill wins", so a restriction the USER's turn runs under would
    // otherwise be lifted by the model running any skill that declares no tool
    // frontmatter -- and releasing it would blank a restriction an earlier
    // model-invoked skill installed instead of restoring it.
    var skill_mark = AgentRuntime.TurnSkillRestrictionMark{};
    defer runtime.restoreTurnSkillRestriction(&skill_mark);

    // UserPromptExpansion: "When a user-typed command expands into a prompt,
    // before it reaches Claude. Can block the expansion." It fires only on a
    // command that actually resolved, so a prompt that merely starts with a
    // slash never reports an expansion that did not happen -- and it fires
    // before anything arms the tool grant, because `allowed-tools` is part of
    // what the expansion buys and a blocked expansion must buy nothing.
    var expansion_blocked: ?[]u8 = null;
    defer if (expansion_blocked) |r| allocator.free(r);
    // The expansion whose frontmatter the grant comes from, once there is a
    // turn to install it for. Resolving the expansion and ARMING the grant are
    // separated because a SessionStart hook's `initialUserMessage` runs a turn
    // of its own between the two, and that turn is not the one that invoked
    // the command: "the tools Claude may use without asking during the turn
    // that invoked the command". Installing here would have widened the grant
    // to cover a turn whose content came from a hook -- so `zcode -p
    // "/somecmd"` against a `.claude/commands/somecmd.md` declaring
    // `allowed-tools: Bash(curl:*)` would auto-approve those tools for text
    // the operator never wrote. It points into `expansion`, which outlives
    // this whole function.
    var grant_from: ?*const slash_expansion.Expansion = null;
    const effective_prompt: []const u8 = switch (expansion) {
        .expanded => |*e| blk: {
            const inv = slash_expansion.parse(prompt);
            const hook_outcome = runtime.fireUserPromptExpansionHook(
                "slash_command",
                if (inv) |i| i.name else e.name,
                if (inv) |i| i.args else "",
                prompt,
            );
            if (hook_outcome.blocked) {
                expansion_blocked = hook_outcome.reason orelse
                    try allocator.dupe(u8, "Command expansion blocked by a UserPromptExpansion hook.");
                break :blk prompt;
            }
            if (hook_outcome.reason) |r| allocator.free(r);
            grant_from = e;
            break :blk e.prompt;
        },
        // An injected `!`cmd`` failed, so the invocation is over before it
        // began: "A failed command aborts the entire skill invocation, not
        // just its own placeholder. Claude never sees the skill content for
        // that invocation." It rides the same `expansion_blocked` channel a
        // UserPromptExpansion block uses, because the observable contract is
        // identical -- the reason is reported as the turn's result, zero
        // requests go out, and `num_turns` is zero.
        .aborted => |reason| blk: {
            expansion_blocked = try allocator.dupe(u8, reason);
            break :blk prompt;
        },
        else => prompt,
    };

    // A blocked expansion ends the turn without a single model request: the
    // whole point of `decision: "block"` is that the command body never
    // reaches Claude, so synthesizing the turn result here (rather than
    // sending anything) is what makes the block real. This mirrors the
    // UserPromptSubmit block inside `AgentRuntime.handlePrompt*`, down to the
    // default `.completed` terminal reason -- a hook refusing a command is a
    // normal outcome, not a run failure.
    // The hook's first user message, run as the turn the docs say it is.
    //
    // Two cases, both straight off the sentence. With a typed prompt, the
    // hook's message is a turn of its OWN that goes first and the prompt
    // "follows as the next turn" -- so it runs here and its result is thrown
    // away, because what this function reports is the answer to what the user
    // asked, not to what the hook asked. With no typed prompt ("even if you
    // pass no prompt") there is only one turn to run and the hook's message
    // is it, so it becomes the prompt instead of preceding an empty one.
    //
    // A blocked slash expansion runs neither: that turn was refused before
    // any request, which is the whole point of `decision: "block"`.
    const typed_prompt_is_empty = std.mem.trim(u8, effective_prompt, " \t\r\n").len == 0;
    var prompt_for_turn: []const u8 = effective_prompt;
    // Whether the turn this function is about to run is the command's own
    // body, which is the only turn the command's `allowed-tools` may cover.
    var turn_runs_command_body = grant_from != null;
    if (hook_first_message) |msg| {
        if (typed_prompt_is_empty) {
            prompt_for_turn = msg;
            // The single turn carries the HOOK's message, not the command's
            // body (a command that expanded to nothing but frontmatter), so
            // the command's grant has no turn to apply to.
            turn_runs_command_body = false;
        } else if (expansion_blocked == null and local_answer == null) {
            // Deliberately OUTSIDE the grant below: this turn runs on the
            // session's ordinary permission surface.
            //
            // `local_answer` excludes it for the same reason a blocked
            // expansion does: a run whose prompt is a built-in command the CLI
            // answered itself sends NOTHING to the model, and a hook's first
            // message would be the only thing left to spend a request on --
            // for a turn whose answer this function then throws away, since
            // what it reports is the command's own result.
            var first_turn = try runtime.handlePromptDetailedWithReporter(msg, reporter);
            first_turn.deinit(allocator);
        }
    }

    // Now the grant, for the turn that actually invoked the command. Both
    // halves of the frontmatter pair are armed here, and both are handed back
    // by the `defer`s above when this function returns.
    if (turn_runs_command_body) {
        const e = grant_from.?;
        tools_grant = runtime.grantTurnAllowedTools(e.allowed_tools);
        if (e.disallowed_tools.len > 0) {
            const view = skill_types.restrictionView(e.name, &.{}, e.disallowed_tools);
            skill_mark = try runtime.setTurnSkillRestriction(&view);
        }
    }

    // The turn's answer, when it came from this process rather than from the
    // model: a built-in command the CLI answered itself, or an expansion a
    // hook refused. Both report their text as the run's result with zero
    // requests and `num_turns` zero; the difference between them is only which
    // one happened, and neither reaches `handlePrompt*`.
    const answered_locally: ?[]const u8 = if (local_answer) |a| a else expansion_blocked;

    var first = if (answered_locally) |reason|
        try localAnswerTurn(allocator, reason)
    else
        try runtime.handlePromptDetailedWithReporter(prompt_for_turn, reporter);
    defer first.deinit(allocator);

    // ── The turn finished background work starts ──────────────────────────
    //
    // "for a command that the main conversation started ... the run waits
    // until the command exits or reaches its time limit. Claude then takes
    // one more turn with the outcome" (headless, "Background tasks at exit").
    //
    // It has to happen here rather than in the exit wait, which is declared
    // as this function's very last act so it runs AFTER the result line (the
    // "stays open after its result" half of the same paragraph): once that
    // wait ends there is no loop left to take a turn with what it collected.
    //
    // A command's `allowed-tools` grant and a skill's `disallowed-tools`
    // restriction cover "the turn that invoked the command", and this is not
    // that turn, so both are handed back first. Both are mark-based and
    // idempotent, so the `defer`s that armed them stay as the catch-all for
    // every other way out of this function.
    runtime.revokeTurnAllowedTools(&tools_grant);
    runtime.restoreTurnSkillRestriction(&skill_mark);
    var follow_up = try runtime.maybeRunBackgroundFollowUpTurn(&first, reporter);
    defer if (follow_up) |*f| f.deinit(allocator);
    // "the last turn's result with `json` output": whichever turn ran last is
    // the one this function reports, and it is the ONLY one it reports -- a
    // second envelope on stdout would break the single-object parse a `json`
    // caller is promised. `text` never reaches this module (see the switch in
    // `runOutput`); the legacy text driver prints each turn's result itself.
    //
    // `result` is the last turn, and stays the source of the PER-TURN
    // metadata below (`api_error_status`, `final_usage`, the tool traces).
    // `combined` is the verdict of the PAIR -- answer, reason, rounds -- and
    // fails closed in both directions: see `combineTurns`.
    const result: *agent_runtime.TurnResult = if (follow_up) |*f| f else &first;
    const combined = combineTurns(&first, if (follow_up) |*f| f else null);

    // headless-sdk-07/missed-182: map the completed tool traces BEFORE
    // `first`/`follow_up` are freed above, so the ToolEvents own their own
    // copies. Both turns' calls are the one run's calls and go out in the
    // order they happened.
    var tool_events = try buildToolEvents(allocator, runtime.session_id, first.tool_traces);
    errdefer freeToolEvents(allocator, tool_events);
    if (follow_up) |*f| {
        const more = try buildToolEventsFrom(allocator, runtime.session_id, f.tool_traces, first.tool_traces.len);
        errdefer freeToolEvents(allocator, more);
        const joined = try allocator.alloc(ToolEvent, tool_events.len + more.len);
        @memcpy(joined[0..tool_events.len], tool_events);
        @memcpy(joined[tool_events.len..], more);
        allocator.free(tool_events);
        allocator.free(more);
        tool_events = joined;
    }

    // cli-headless-01: the subtype comes from the turn's own terminal reason,
    // which already covers the round cap. No `--max-turns` override here --
    // see `max_turns_is_not_re_derived` on mapTerminalReason.
    const seeded = mapTerminalReason(combined.terminal_reason);
    var subtype: output.ResultSubtype = seeded.subtype;
    var stop_reason: []const u8 = seeded.stop_reason;
    // The error arm's `errors: string[]`, derived from the typed reason rather
    // than from the answer slot -- see `terminalReasonErrors`. Re-assigned
    // below if the post-turn cost ceiling overrides the subtype, so the array
    // never disagrees with the subtype it ships next to.
    var errors: []const []const u8 = terminalReasonErrors(combined.terminal_reason);

    const usage = blk: {
        runtime.token_status_lock.lockUncancelable(rt.io);
        defer runtime.token_status_lock.unlock(rt.io);
        break :blk output.Usage{
            .input_tokens = runtime.token_status.total_input_tokens,
            .output_tokens = runtime.token_status.total_output_tokens,
            // The result line reported these as 0 unconditionally: nothing
            // populated them, so a cached headless run understated its own
            // spend by the whole cache-write premium.
            .cache_read_input_tokens = runtime.token_status.total_cache_read_tokens,
            .cache_creation_input_tokens = runtime.token_status.total_cache_creation_tokens,
        };
    };

    const est_cost = cost_mod.estimateCostWithCache(
        runtime.active_provider,
        runtime.active_model,
        usage.input_tokens,
        usage.output_tokens,
        usage.cache_read_input_tokens,
        usage.cache_creation_input_tokens,
    );
    if (subtype == .success) {
        if (rc.caps.max_budget_usd) |budget| {
            if (est_cost > budget) {
                subtype = .error_max_budget_usd;
                stop_reason = "max_budget_usd";
                errors = terminalReasonErrors(.max_budget_usd);
            }
        }
    }

    if (rc.caps.no_session_persistence) removeSessionFile(rc, runtime.session_id);

    const message_id: []const u8 = if (result.final_usage.response_index > 0)
        try messageIdFor(allocator, runtime.session_id, result.final_usage.response_index)
    else
        "";
    errdefer if (message_id.len > 0) allocator.free(message_id);

    return .{
        .result = .{
            .subtype = subtype,
            .errors = errors,
            .session_id = try allocator.dupe(u8, runtime.session_id),
            .result_text = try allocator.dupe(u8, combined.final_text),
            .num_turns = combined.rounds,
            .total_cost_usd = est_cost,
            .usage = usage,
            .message_usage = usageFromResponse(result.final_usage),
            .message_id = message_id,
            .duration_ms = span.wallMs(),
            .duration_api_ms = span.apiMs(),
            .model = try allocator.dupe(u8, runtime.active_model),
            // The two budgeting numbers of the `modelUsage` entry, taken from
            // the config this run actually sent its requests under.
            .model_context_window = runtime.cfg.model_context_window,
            .max_output_tokens = runtime.cfg.reserved_output_tokens,
            .stop_reason = stop_reason,
            // The pending call, when a `PreToolUse` hook deferred one. Read
            // from the mapped events rather than re-derived, so the host
            // resumes exactly the call the `tool_use` event named.
            .deferred_tool_use = deferredToolUseFrom(tool_events),
            .api_error_status = result.api_error_status,
            // cli-headless-08: the model's own validated payload, not the
            // caller's schema echoed back.
            // Parsed out of the answer the envelope actually reports, so the
            // two can never disagree about what the model produced.
            .structured_output_json = try structuredOutputFor(allocator, rc.caps.json_schema, combined.final_text),
            .uuid = try uuid_mod.allocV4(allocator),
            .final_thinking = if (result.final_thinking) |t| try allocator.dupe(u8, t) else "",
        },
        .tool_events = tool_events,
    };
}

/// bench-r27 fix-up: a `TurnResult` for an answer THIS PROCESS produced rather
/// than the model -- zero rounds, no tool traces, nothing compacted, no strict
/// violation. Every non-interactive entry that can answer a built-in command
/// itself builds its turn through here, so "answered locally" means the same
/// thing on all of them (including `num_turns` zero, which is the observable a
/// scripted caller has for "the model was not asked"). Caller owns it and frees
/// it with `deinit`.
///
/// `pub` for the same reason `builtinCommandAnswer` is: the two legacy
/// plain-text runners live in `session_mgmt`, which imports this module.
pub fn localAnswerTurn(allocator: std.mem.Allocator, text: []const u8) !agent_runtime.TurnResult {
    const traces = try allocator.alloc(agent_runtime.ToolTrace, 0);
    errdefer allocator.free(traces);
    const summary = try allocator.dupe(u8, "");
    errdefer allocator.free(summary);
    return .{
        .final_text = try allocator.dupe(u8, text),
        .tool_traces = traces,
        .rounds = 0,
        .compaction_applied = false,
        .strict_violation = false,
        .preprocessor_summary = summary,
    };
}

/// bench-r27: answer a BUILT-IN slash command locally, for a run that has no
/// REPL to type it into. Returns the text to report as the run's result, or
/// null when `prompt` is not one of the built-ins this path owns -- in which
/// case the caller carries on to the custom-command/skill resolver and then to
/// the model, so an unmatched `/name` keeps going out as ordinary text.
///
/// Deliberately NARROW. Most built-ins are interactive affordances (a picker, a
/// pane, a confirmation) with nothing to mean in a `-p` run, and a run that
/// swallowed every `/name` would break the documented fallthrough. Only the
/// commands the public documentation says work non-interactively belong here;
/// today that is `/output-style`, which output-styles states "also works in
/// non-interactive mode and Agent SDK sessions".
///
/// bench-r27 fix-up: and it is called from EVERY non-interactive entry, not
/// just the one the benchmark drives. There are four, and a fix on one of them
/// is a fix for one transport:
///
///   * `runTurn` -- the single-turn SDK path (`--output-format
///     json|stream-json`).
///   * `StreamSession.runTurnOnRuntime` -- an Agent SDK session
///     (`--input-format stream-json`), which runs many turns on one runtime.
///   * `session_mgmt.runOneShot` -- plain `--print` / `run` / `exec` with the
///     default `text` output, which never reaches this module at all.
///   * `session_mgmt.runHeadlessResumeResult` -- the same, resumed
///     (`--print --resume`/`--continue` with `text` output).
///
/// Hence `pub`: `session_mgmt` imports this module (never the other way
/// round), so the last two call in. Each call site owns its own
/// `--disable-slash-commands` gate, because each one also owns the expansion
/// gate it has to match.
///
/// A prompt is treated as a command only when it is a single line: the split in
/// `slash_expansion.parse` is on the first SPACE, so a multi-line prompt that
/// merely opens with `/output-style` would otherwise have its whole tail read
/// as the style name. A prompt can legitimately start with a slash, and that
/// text belongs to the model.
pub fn builtinCommandAnswer(
    allocator: std.mem.Allocator,
    runtime: *AgentRuntime,
    prompt: []const u8,
) !?[]u8 {
    const line = std.mem.trim(u8, prompt, " \t\r\n");
    if (std.mem.indexOfAny(u8, line, "\r\n") != null) return null;

    const inv = slash_expansion.parse(line) orelse return null;

    // Normalize the leading word through the same table the REPL's dispatch
    // goes through, so `/style` and `/styles` -- zcode's own spellings, which
    // `toCanonical` maps onto the reference name -- reach the same arm as
    // `/output-style` without a second list of aliases here.
    var name_buf: [64]u8 = undefined;
    if (inv.name.len + 1 > name_buf.len) return null;
    name_buf[0] = '/';
    @memcpy(name_buf[1..][0..inv.name.len], inv.name);
    const canonical = command_canonical.toCanonical(name_buf[0 .. inv.name.len + 1]);

    if (std.ascii.eqlIgnoreCase(canonical, "/output-style")) {
        return try outputStyleCommand(allocator, runtime, inv.args);
    }
    return null;
}

/// bench-r27: `/output-style [<style>]`, answered without a model request.
///
/// With no argument: "With no argument, the command lists the styles you can
/// pick and marks the current one", which is what `renderList` renders.
///
/// With one: resolve it ("The `/output-style` command ignores case"), apply it
/// to this session, and save it -- "The command and both menus save your choice
/// to `.claude/settings.local.json`". A name that matches nothing is reported
/// as a miss rather than handed to the model: the command ran, its argument was
/// wrong, and sending the text on would quietly spend a request on a style
/// change that did not happen.
fn outputStyleCommand(
    allocator: std.mem.Allocator,
    runtime: *AgentRuntime,
    args: []const u8,
) ![]u8 {
    const requested = std.mem.trim(u8, args, " \t\r\n");
    if (requested.len == 0) {
        return try output_styles_mod.renderList(allocator, runtime.cwd, runtime.output_style);
    }

    var selection = (try output_styles_mod.select(allocator, runtime.cwd, requested)) orelse {
        return try std.fmt.allocPrint(allocator, "output style not found: {s}", .{requested});
    };
    defer selection.deinit(allocator);

    const applied = try runtime.switchOutputStyle(selection.style.name);
    if (selection.save_error) |err| {
        defer allocator.free(applied);
        return try std.fmt.allocPrint(
            allocator,
            "{s} (not saved to .claude/settings.local.json: {s})",
            .{ applied, @errorName(err) },
        );
    }
    return applied;
}

/// Free the allocator-owned fields of a result returned by runTurn.
///
/// `deferred_tool_use` is deliberately absent: it borrows from the turn's
/// `tool_events`, which `TurnOutcome.deinit` frees right after this call. See
/// `deferredToolUseFrom`.
pub fn freeResult(allocator: std.mem.Allocator, result: *output.Result) void {
    allocator.free(result.session_id);
    allocator.free(result.result_text);
    allocator.free(result.model);
    if (result.structured_output_json.len > 0) allocator.free(result.structured_output_json);
    if (result.uuid.len > 0) allocator.free(result.uuid);
    if (result.final_thinking.len > 0) allocator.free(result.final_thinking);
    if (result.message_id.len > 0) allocator.free(result.message_id);
}

/// headless-sdk-02 (`--no-session-persistence`): remove the on-disk session
/// file (and its `.origin` sidecar -- see `removeSessionArtifacts`) for
/// `session_id` so the run leaves nothing behind. This is a best-effort
/// write-then-remove -- the actual per-turn append happens deep inside
/// agent_history.zig (outside this package's ownership), so "persistence"
/// cannot be prevented at the source without a larger cross-package change.
/// Deleting the files once the turn is done achieves the reference's
/// observable contract (`--no-session-persistence ... sessions will not be
/// saved to disk and cannot be resumed`) all the same. A missing file
/// (nothing was ever written, e.g. an error before the first append) or any
/// other filesystem error is silently ignored -- this is strictly a
/// best-effort cleanup, never a reason to fail the turn that already ran.
fn removeSessionFile(rc: RunContext, session_id: []const u8) void {
    removeSessionArtifacts(rc.allocator, rc.store, session_id);
}

/// headless-sdk-02: shared implementation of the on-disk cleanup above,
/// exposed as a free function (rather than only the `RunContext`-shaped
/// `removeSessionFile`) so the LEGACY, non-SDK-transport `--print`/`run`/
/// `exec` path in main.zig -- which never builds a `RunContext` -- can honor
/// `--no-session-persistence` too instead of silently ignoring it (the flag
/// used to be a no-op for a plain-text `--print "hi"` with no
/// `--output-format json|stream-json`, since that path never reached
/// `runOutput`/`removeSessionFile` at all).
///
/// Removes both the `<id>.jsonl` transcript AND the `<id>.origin` breadcrumb
/// sidecar: leaving the `.origin` behind after deleting the transcript would
/// still let a picker/resume flow discover the session existed, which defeats
/// "leaves no session file behind".
///
/// bench-r19 FIX-UP: the removal itself is `Store.removeOwnArtifacts`, and
/// this is now only the call site. It used to re-derive both paths here from
/// `store.sessionPath()` -- which was correct right up until `--resume
/// <transcript-path>` taught `sessionPath` to answer with a file in the
/// USER's tree (`Store.external_paths`). At that point this function
/// `deleteFile`d the very transcript the caller had pointed `--resume` at,
/// plus its `.origin` neighbour, outside any zcode-owned directory: a plain
/// `--resume ~/notes/chat.jsonl --print ... --no-session-persistence` destroyed
/// the user's file. "Which files are ours to delete" is a fact about the
/// store, so it is answered inside the store, once, rather than by every
/// caller that wants a session gone.
pub fn removeSessionArtifacts(allocator: std.mem.Allocator, store: *session_store.Store, session_id: []const u8) void {
    _ = allocator;
    store.removeOwnArtifacts(session_id);
}

/// Credential source for `system:init.apiKeySource` (headless-sdk-03), mapped
/// to the reference's 9-value enum. zcode does not track a rich per-provider
/// credential-source taxonomy (managed key / org / temporary / oauth) today,
/// so this is a conservative two-way check: an ANTHROPIC_API_KEY env var (the
/// most common real path) vs "none" (the honest default -- e.g. the mock
/// provider, or any other credential path zcode does not yet distinguish).
fn apiKeySource() []const u8 {
    if (env_mod.getenv("ANTHROPIC_API_KEY")) |v| {
        if (v.len > 0) return "ANTHROPIC_API_KEY";
    }
    return "none";
}

/// headless-sdk-missed-185 (`--enable-auth-status`): emit a real `auth_status`
/// message once at session start (stream-json output only), reflecting the
/// session's ACTUAL resolved credential state (`apiKeySource()` above -- the
/// exact same check `system:init.apiKeySource` uses, never a fabrication).
///
/// Scope, stated honestly: this is NOT the reference's full "live OAuth
/// device-code progress" story (`isAuthenticating` transitioning true->false
/// mid-session) -- zcode's headless `--print` path has no interactive
/// auth-flow concept to report progress FROM in the first place (`zcode
/// login`'s OAuth/API-key flows are a wholly separate, always-interactive
/// subcommand, never combined with `--print`/`--output-format`). What IS
/// real and newly wired: a host that sets `--enable-auth-status` now
/// actually receives a genuine `auth_status` message for every headless run
/// instead of the flag being accepted and then producing no observable
/// message at all, regardless of the flag, forever.
fn maybeEmitAuthStatus(allocator: std.mem.Allocator, enabled: bool, session_id: []const u8, writer: anytype) !void {
    if (!enabled) return;
    const source = apiKeySource();
    const line_text = if (std.mem.eql(u8, source, "none"))
        "no credentials configured (apiKeySource=none)"
    else
        try std.fmt.allocPrint(allocator, "authenticated via {s}", .{source});
    defer if (!std.mem.eql(u8, source, "none")) allocator.free(line_text);

    const line_uuid = try uuid_mod.allocV4(allocator);
    defer allocator.free(line_uuid);
    const line = try output.serializeAuthStatus(allocator, false, &.{line_text}, "", session_id, line_uuid);
    defer allocator.free(line);
    try writer.writeAll(line);
}

/// The documented env gate for `session_state_changed` messages:
/// "`CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS` | Set to `1` to add
/// `session_state_changed` messages, which carry the session's state, to the
/// message stream. Requires either the Agent SDK or `--print`,
/// `--output-format stream-json`, and `--verbose`."
pub const SESSION_STATE_EVENTS_ENV = "CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS";

/// Is the session-state stream enabled for this run?
///
/// The format half of the documented gate is checked here together with the
/// variable, rather than at each call site, so the two halves cannot drift:
/// the messages belong to the stream-json wire and nothing else. `--verbose`
/// is not re-checked because `output.validateVerboseGate` already refuses a
/// `--print --output-format stream-json` run without it before any of this
/// runs -- re-testing it here would be a second copy of a rule that is
/// already a hard startup error.
fn sessionStateEventsEnabled(format: output.OutputFormat) bool {
    return format == .stream_json and env_mod.isEnvTruthy(SESSION_STATE_EVENTS_ENV);
}

/// Write one `system`/`session_state_changed` line, if the run asked for them.
///
/// A no-op when the variable is unset, which is the default -- so a host that
/// does not parse the message never sees it, and one that does gets the
/// current state rather than a transition ("Claude Code can report the same
/// state more than once, so read a message as the session's current state").
///
/// Scope limit, stated rather than left to be discovered: the two states
/// zcode reports are `running` and `idle`, the pair that answers the question
/// the message exists for ("still working" vs "waiting for you"). The third
/// documented value, `requires_action`, belongs to a session blocked on an
/// answer it sent the host -- `structured_io.RelayApprover`'s `can_use_tool`
/// round trip -- and is not emitted yet. `output.SessionState` carries the
/// value so the wire format is complete, but nothing here fabricates one:
/// a host polling for `requires_action` sees no message rather than a wrong
/// one.
fn maybeEmitSessionState(
    allocator: std.mem.Allocator,
    enabled: bool,
    state: output.SessionState,
    session_id: []const u8,
    writer: anytype,
) !void {
    if (!enabled) return;
    const line_uuid = try uuid_mod.allocV4(allocator);
    defer allocator.free(line_uuid);
    const line = try output.serializeSessionStateChanged(allocator, state, session_id, line_uuid);
    defer allocator.free(line);
    try writer.writeAll(line);
}

/// Scratch storage for everything `buildInitInfo` gathers from live registries
/// (MCP servers, plugins, tool names, a fresh uuid). The returned `InitInfo`
/// borrows from these buffers, so they must outlive it; `deinit` frees
/// everything once the init line has been serialized.
const InitBuf = struct {
    tools: std.ArrayList([]const u8) = .empty,
    mcp_servers: std.ArrayList(output.McpServerInfo) = .empty,
    mcp_server_errors: std.ArrayList(output.McpServerErrorInfo) = .empty,
    plugins: std.ArrayList(output.PluginInfo) = .empty,
    plugin_errors: std.ArrayList(output.PluginErrorInfo) = .empty,
    server_list: []mcp_client.Server = &.{},
    plugin_specs: []plugins_mod.PluginSpec = &.{},
    /// The owned strings `plugin_errors` borrows from.
    plugin_load_errors: []plugins_mod.LoadError = &.{},
    uuid: []u8 = &.{},
    /// The published `skills` / `slash_commands` arrays. Owned by
    /// `command_inventory`; the `[]const u8` views below borrow from it.
    inventory: command_inventory.Inventory = .{},
    skills_view: [][]const u8 = &.{},
    slash_commands_view: [][]const u8 = &.{},

    fn deinit(self: *InitBuf, allocator: std.mem.Allocator) void {
        self.tools.deinit(allocator);
        self.mcp_servers.deinit(allocator);
        self.mcp_server_errors.deinit(allocator);
        self.plugins.deinit(allocator);
        self.plugin_errors.deinit(allocator);
        if (self.server_list.len > 0) mcp_client.freeServers(allocator, self.server_list);
        for (self.plugin_specs) |*p| p.deinit(allocator);
        if (self.plugin_specs.len > 0) allocator.free(self.plugin_specs);
        if (self.plugin_load_errors.len > 0) plugins_mod.freeLoadErrors(allocator, self.plugin_load_errors);
        if (self.uuid.len > 0) allocator.free(self.uuid);
        if (self.skills_view.len > 0) allocator.free(self.skills_view);
        if (self.slash_commands_view.len > 0) allocator.free(self.slash_commands_view);
        self.inventory.deinit(allocator);
    }
};

/// Build the `system:init` info for a session: the always-loaded tool names,
/// the real MCP server list with live connection status (headless-sdk-10/18),
/// the installed plugin list (headless-sdk-10), the credential source and
/// active output style (headless-sdk-03), and a fresh per-init uuid
/// (headless-sdk-03). The returned InitInfo borrows from `buf` and from the
/// caller's owned strings (model / permission_mode / session_id); both must
/// outlive it. `sdk_agents` carries any agent names an `initialize`
/// control_request registered this session (missed-183); empty otherwise.
/// headless-sdk-18: resolve a configured MCP server's REAL status for
/// system:init / mcp_status -- "connected" (already has a live session, or a
/// fresh connect attempt just succeeded) or "failed" (a fresh attempt just
/// failed). Actively probes (via `listTools`, a real MCP `initialize`
/// handshake) when there is no live session yet, so a healthy server can
/// report "connected" and a genuinely unreachable one "failed" instead of
/// the CLI never having tried anything and reporting "pending" for every
/// server on every run -- "pending" was previously the ONLY value any
/// invocation could ever produce, which defeated the whole point of a
/// status field. Bounded by the client's own connection timeout
/// (`MCP_TIMEOUT`, default 30s) per unconnected server, same cost the
/// reference itself pays to know a server's real status before reporting it.
///
/// bench-r18: that probe spends the session's FIRST-TURN MCP WAIT, so it is
/// bounded by the same budget `Client.connectUpfrontServers` spends and not by
/// one of its own. `CLAUDE_CODE_MCP_STARTUP_WAIT_MS` is documented as "how
/// long the first turn of a non-interactive session waits for MCP servers that
/// are still connecting ... Set to `0` to skip the wait for every other
/// server", and a probe that opens its own `MCP_TIMEOUT` window one line after
/// the phase that was told to skip the wait makes the variable do nothing: a
/// 12-second server still held the run for 12 seconds and then reported
/// "connected". With the budget spent, the answer is the documented one --
/// "A server that's still connecting when the first turn starts shows a
/// `pending` status in the init message" -- or "failed" when the startup
/// phase already tried and failed, which needs no second handshake.
///
/// A run that set NO first-turn wait has no budget to be inside
/// (`startupWaitRemainingMs` answers null) and keeps the probe exactly as it
/// was, because the probe is the only thing that can tell a healthy
/// lazily-configured server from an unreachable one.
fn mcpServerStatus(mcp: *mcp_client.Client, allocator: std.mem.Allocator, name: []const u8) []const u8 {
    if (mcp.isConnected(name)) return "connected";
    if (mcp.upfrontConnectFailed(name)) return "failed";
    if (mcp.startupWaitRemainingMs()) |left| {
        if (left <= 0) return "pending";
    }
    if (mcp.listTools(name)) |tools| {
        mcp_client.freeToolInfos(allocator, tools);
        return "connected";
    } else |_| {
        return "failed";
    }
}

/// Load the same permission-rule sources `AgentRuntime.init` loads, so the
/// `system:init` tool list is filtered by the same rules the request's
/// advertised set is. Best-effort throughout: a missing or malformed rules
/// file must not stop a session from reporting its tools, and it already does
/// not stop the runtime from starting.
///
/// `agent_runtime.zig` is the authority on this order (TSV rules file, then
/// each settings.json scope, then the CLI flags "in addition to settings.json
/// files"); the disk reads sit behind the same `is_test` guard it uses so the
/// hermetic suite stays hermetic.
fn loadInitPermissionRules(
    allocator: std.mem.Allocator,
    store: *permission_rules_mod.Store,
    cfg: *const config_mod.Config,
    cwd: []const u8,
) void {
    if (!@import("builtin").is_test) {
        if (paths_mod.resolve(allocator)) |resolved| {
            var path_set = resolved;
            defer path_set.deinit(allocator);
            if (path_set.permission_rules_path.len > 0) {
                _ = store.loadFromFile(path_set.permission_rules_path) catch {};
            }
        } else |_| {}
        store.loadFromSettingsJson(allocator, cwd, null) catch {};
    }
    store.loadFromCliToolFlags(cfg.allowed_tools, cfg.disallowed_tools) catch {};
}

/// bench-r11: the session shape the `system:init` tool list has to describe,
/// which is by definition the one the turn's own request is built with. This
/// path is always non-interactive; the plan and review arms come from the
/// resolved permission mode and the `--agent` spec, the same two inputs the
/// turn loop reads (`agent_tools.effectiveMode`).
///
/// A `--agent` name that no longer resolves falls back to the execution arm
/// rather than failing the init line -- which is the same thing the turn loop
/// would do with an agent it could not activate.
/// bench-r14: `rules` is the same store the visibility pass uses, because the
/// search-tool arm that restores `Glob`/`Grep` reads a bare `permissions.deny`
/// entry for `Bash` -- and the init line has to name the pair the request
/// will really carry.
/// bench-r17: `model` is the id this run's requests are sent with, for the
/// documented model gate on the task-tracking tools -- the init line has to
/// name the set the request will really carry, and on a gateway deployment id
/// that set has none of the five.
fn initSessionShape(
    rc: RunContext,
    permission_mode: []const u8,
    rules: *const permission_rules_mod.Store,
    model: []const u8,
) tool_schemas.SessionShape {
    var shape = tool_schemas.SessionShape{ .interactive = false };
    shape.task_tools = agent_tools.resolveTaskTrackingTools(rc.cfg, model);
    // bench-r18: a builtin the operator named in `--tools` is advertised, so
    // the init line has to name it too -- the flag's contract is "the ones
    // you list and nothing more", and the visibility pass below is only the
    // "nothing more" half.
    shape.named_tools = agent_tools.resolveNamedTools(rc.cfg);
    if (std.mem.eql(u8, permission_mode, "plan")) shape.plan_mode = true;
    var agent_spec: ?agents_mod.AgentSpec = null;
    defer if (agent_spec) |*spec| spec.deinit(rc.allocator);
    if (rc.initial_agent) |name| {
        if (agents_mod.findByName(rc.allocator, rc.cwd, name) catch null) |found| {
            agent_spec = found;
            switch (found.mode) {
                .planning => shape.plan_mode = true,
                .review => shape.review_mode = true,
                else => {},
            }
        }
    }
    shape.search_tools = agent_tools.resolveSearchTools(
        rc.cfg,
        rules,
        rc.cwd,
        agent_spec,
        shape.plan_mode or shape.review_mode,
        // No skill is active when `system:init` is emitted: a skill
        // restriction is installed by a `/name` turn or a model `Skill` call,
        // both of which come after. A real round resolves this through
        // `AgentRuntime.sessionSearchTools`, which does read the restriction.
        &.{},
    );
    return shape;
}

pub fn buildInitInfo(
    rc: RunContext,
    buf: *InitBuf,
    session_id: []const u8,
    model: []const u8,
    permission_mode: []const u8,
    sdk_agents: []const []const u8,
) !output.InitInfo {
    const allocator = rc.allocator;

    // bench-r10 (d): the advertised BUILTIN set, from the same predicate the
    // request's tool list is built with -- not the `ALWAYS_LOADED_TOOL_NAMES`
    // constant, which cannot express the `CLAUDE_CODE_ENABLE_TASKS` arm or the
    // MCP resource-tool promotion and so made the init line disagree with the
    // request on four names in every default run.
    //
    // bench-r11: and with the same session shape, which is the other thing
    // the constant cannot express -- this is a non-interactive run, so the
    // four conditionally-always-loaded builtins are deferred here unless the
    // plan/review arm that makes one of them reachable is on.
    //
    // bench-r14: the rule store is loaded BEFORE the shape rather than after,
    // because the shape reads it too -- a bare `Bash` deny rule is one of the
    // arms that restores the search tools
    // (`agent_tools.resolveSearchTools`). The visibility pass below gets the
    // same store, so the init line cannot describe one rule set while the
    // request is built from another.
    var init_rules = permission_rules_mod.Store.init(allocator);
    defer init_rules.deinit();
    loadInitPermissionRules(allocator, &init_rules, rc.cfg, rc.cwd);

    const advertised = try tool_schemas.advertisedBuiltinToolNamesFor(
        allocator,
        rc.mcp,
        initSessionShape(rc, permission_mode, &init_rules, model),
    );
    defer allocator.free(advertised);

    // ...minus whatever this invocation removed by name. `ToolVisibility` is
    // the one predicate the request's own advertised-set filter asks, so a
    // `--tools`/`--disallowedTools`/`--restricted`/`CLAUDE_CODE_DISABLE_WEB_`
    // `FETCH` run reports the set the model really got.
    const visibility = agent_tools.ToolVisibility.resolve(rc.cfg, &init_rules, rc.cwd, null, false);
    for (advertised) |name| {
        if (!visibility.allows(name)) continue;
        try buf.tools.append(allocator, name);
    }

    buf.server_list = rc.mcp.list() catch &.{};
    for (buf.server_list) |s| {
        const status = mcpServerStatus(rc.mcp, allocator, s.name);
        try buf.mcp_servers.append(allocator, .{ .name = s.name, .status = status });
    }

    // Entries config validation skipped. These are deliberately NOT in
    // `mcp_servers` ("affected servers are absent from mcp_servers"); the
    // array itself is omitted from the line when empty.
    for (rc.mcp.configSkips()) |skipped| {
        try buf.mcp_server_errors.append(allocator, .{
            .name = skipped.name,
            .type = skipped.kind.label(),
            .message = skipped.message,
        });
    }

    // A plugin that cannot be loaded is non-fatal (the rest of the session
    // must still start), but it is NOT invisible: each failure lands in the
    // documented `plugin_errors` array, which is what a CI gate reads to fail
    // a run whose plugin never loaded. That covers both discovery paths -- a
    // `--plugin-dir` this launcher passed, and an installed plugin under one
    // of the three auto-discovered roots, which is the failure a host is least
    // able to guess at. The array itself is omitted from the line when empty,
    // exactly like `mcp_server_errors`.
    var load_errors = plugins_mod.LoadErrorList.init(allocator);
    buf.plugin_specs = plugins_mod.listWithErrors(allocator, rc.cwd, &load_errors) catch &.{};
    buf.plugin_load_errors = load_errors.toOwnedSlice() catch blk: {
        for (load_errors.items) |*e| e.deinit(allocator);
        load_errors.deinit();
        break :blk &.{};
    };
    for (buf.plugin_load_errors) |e| {
        try buf.plugin_errors.append(allocator, .{
            .plugin = e.plugin,
            .type = e.kind.label(),
            .message = e.message,
            .path = e.path,
        });
    }

    for (buf.plugin_specs) |p| {
        try buf.plugins.append(allocator, .{
            .name = p.name,
            .path = p.root_path,
            .source = switch (p.scope) {
                .user => "user",
                .workspace => "project",
            },
            .version = p.version,
        });
    }

    buf.uuid = try uuid_mod.allocV4(allocator);

    // bench-r23: the `skills` / `slash_commands` halves of the documented init
    // contract. Both were left at `InitInputs`'s `&.{}` default, so every
    // stream-json run published two empty arrays -- and an empty array passes
    // "is an array", which is all any assertion over these fields had asked.
    // `core/command_inventory.zig` owns what goes in them and which documented
    // switch takes an entry away; the built-in command registry is passed in
    // from `cli/repl_help.zig`, the comptime list `/help` and the "/" menu
    // already render. A discovery failure here must not fail the init event,
    // same as a failed MCP or plugin listing above.
    if (command_inventory.collect(allocator, rc.cwd, repl_help.builtin_slash_names, .{
        .disable_slash_commands = rc.cfg.disable_slash_commands,
    })) |inv| {
        buf.inventory = inv;
        buf.skills_view = try allocator.alloc([]const u8, inv.skills.len);
        for (inv.skills, 0..) |n, i| buf.skills_view[i] = n;
        buf.slash_commands_view = try allocator.alloc([]const u8, inv.slash_commands.len);
        for (inv.slash_commands, 0..) |n, i| buf.slash_commands_view[i] = n;
    } else |_| {}

    return messages.buildInit(.{
        .session_id = session_id,
        .model = model,
        .permission_mode = permission_mode,
        .cwd = rc.cwd,
        .claude_code_version = build_options.app_version,
        .tools = buf.tools.items,
        .mcp_servers = buf.mcp_servers.items,
        .mcp_server_errors = buf.mcp_server_errors.items,
        .slash_commands = buf.slash_commands_view,
        .skills = buf.skills_view,
        .plugins = buf.plugins.items,
        .plugin_errors = buf.plugin_errors.items,
        .api_key_source = apiKeySource(),
        .output_style = rc.cfg.output_style,
        .agents = sdk_agents,
        .uuid = buf.uuid,
    });
}

/// The `permissionMode` label for `system:init`/`result` (headless-sdk-04):
/// always one of the reference's 6 values (default/acceptEdits/
/// bypassPermissions/plan/dontAsk/auto), never zcode's own
/// tiered-auto/manual/strict vocabulary. A live `set_permission_mode`
/// override (already a reference-spelled `permission_decision.Mode`) wins;
/// otherwise the static config mode is mapped to its closest reference
/// counterpart by ACTUAL src/core/approval.zig gate behavior in a
/// non-interactive (headless/SDK) run -- the only context this label is ever
/// observed in -- rather than by name similarity:
///
///   - tiered-auto auto-allows LOW and MEDIUM, only asking (or, headless,
///     denying) above that -- the least restrictive of zcode's three modes,
///     so it maps to the reference's own baseline, "default".
///   - strict auto-allows only LOW; MEDIUM/HIGH prompt when interactive and
///     are flatly denied when not (`evaluate()`'s "strict mode requires
///     explicit approval" branch) -- it never runs anything unprompted above
///     LOW, so headlessly it behaves exactly like the reference's "dontAsk"
///     ("deny if not pre-approved, don't prompt"), NOT "bypassPermissions"
///     (the reference's least restrictive mode, which skips checks
///     entirely). Mapping strict -> bypassPermissions was inverted: it told
///     an SDK host gauging session risk that zcode's most locked-down mode
///     was its most permissive one.
///   - manual prompts for literally everything regardless of tier and, when
///     it cannot prompt (headless), denies literally everything including
///     LOW -- strictly MORE restrictive than strict, so it must not collapse
///     onto strict's "dontAsk" (which still auto-allows LOW) or, worse, land
///     on "bypassPermissions". No reference mode models "never auto-allow
///     anything"; "plan" (auto-allow only LOW, deny the rest, never prompt)
///     is the closest available and, thematically, both modes mean "nothing
///     proceeds without explicit approval first".
///
/// cli-headless-06: the mapping above only ever applies to zcode's OWN
/// vocabulary. `--permission-mode acceptEdits|bypassPermissions|plan|dontAsk|
/// auto` stores the reference spelling verbatim in `cfg.approval_mode`, and
/// src/core/approval.zig honours it verbatim there (`isReferenceModeName` ->
/// `permission_decision.decide`), so it must be reported back verbatim.
/// Folding it into the catch-all told an SDK host that a
/// `--permission-mode bypassPermissions` run -- which really does bypass the
/// gate -- was a baseline "default" run.
fn permissionModeLabel(cfg: *const config_mod.Config, live_override: ?permission_decision_mod.Mode) []const u8 {
    if (live_override) |mode| return permission_decision_mod.modeToString(mode);
    // Normalised through modeFromString/modeToString rather than echoed raw:
    // the stored value is case-folded (and accepts hyphen variants), while
    // the wire contract is the canonical camelCase spelling, so a
    // `--permission-mode bypassPermissions` run must report
    // "bypassPermissions", not "bypasspermissions".
    if (permission_decision_mod.isReferenceModeName(cfg.approval_mode)) {
        return permission_decision_mod.modeToString(permission_decision_mod.modeFromString(cfg.approval_mode));
    }
    if (std.mem.eql(u8, cfg.approval_mode, "manual")) return "plan";
    if (std.mem.eql(u8, cfg.approval_mode, "strict")) return "dontAsk";
    return "default"; // tiered-auto, and any other/unknown legacy spelling.
}

test "headless-sdk-04: permissionModeLabel maps by actual restrictiveness, never inverted" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    // tiered-auto: auto-allows LOW+MEDIUM (least restrictive of zcode's 3
    // modes) -> the reference's baseline "default".
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "tiered-auto");
    try testing.expectEqualStrings("default", permissionModeLabel(&cfg, null));

    // strict: auto-allows only LOW, denies (headless) everything above it --
    // must land on "dontAsk" ("deny if not pre-approved, don't prompt"), NOT
    // "bypassPermissions" (the reference's LEAST restrictive mode). Mapping
    // strict -> bypassPermissions was the exact inversion this test guards.
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "strict");
    try testing.expectEqualStrings("dontAsk", permissionModeLabel(&cfg, null));
    try testing.expect(!std.mem.eql(u8, permissionModeLabel(&cfg, null), "bypassPermissions"));

    // manual: prompts for literally everything and, headless, denies
    // literally everything (including LOW) -- strictly MORE restrictive than
    // strict, so it must not collapse onto strict's "dontAsk" (which still
    // auto-allows LOW) nor render as "bypassPermissions".
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "manual");
    const manual_label = permissionModeLabel(&cfg, null);
    try testing.expect(!std.mem.eql(u8, manual_label, "bypassPermissions"));
    try testing.expect(!std.mem.eql(u8, manual_label, "dontAsk"));
    try testing.expectEqualStrings("plan", manual_label);

    // A live `set_permission_mode` override always wins over the static
    // fallback, and now correctly reaches `.auto` too (permission_decision's
    // `auto` variant is no longer folded into `.default`).
    try testing.expectEqualStrings("auto", permissionModeLabel(&cfg, .auto));
    try testing.expectEqualStrings("bypassPermissions", permissionModeLabel(&cfg, .bypassPermissions));
}

test "cli-headless-06: a reference-spelled --permission-mode is reported verbatim, never collapsed to default" {
    const alloc = testing.allocator;
    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);

    // `--permission-mode <M>` stores M verbatim in cfg.approval_mode for every
    // reference spelling, and approval.zig honours it verbatim -- so init must
    // report it verbatim. Every one of these used to render as "default".
    const reference_modes = [_][]const u8{ "acceptEdits", "bypassPermissions", "plan", "dontAsk", "auto" };
    for (reference_modes) |mode| {
        alloc.free(cfg.approval_mode);
        cfg.approval_mode = try alloc.dupe(u8, mode);
        try testing.expectEqualStrings(mode, permissionModeLabel(&cfg, null));
        // The specific misreport that matters for an audit pipeline gauging
        // session risk: the most permissive mode posing as the baseline.
        try testing.expect(!std.mem.eql(u8, "default", permissionModeLabel(&cfg, null)));
    }

    // The CLI case-folds the stored value, and the hyphen variants are
    // accepted too, but the wire contract is the canonical camelCase
    // spelling -- so the label must normalise, not echo the raw string.
    const folded = [_]struct { stored: []const u8, label: []const u8 }{
        .{ .stored = "bypasspermissions", .label = "bypassPermissions" },
        .{ .stored = "acceptedits", .label = "acceptEdits" },
        .{ .stored = "accept-edits", .label = "acceptEdits" },
        .{ .stored = "dontask", .label = "dontAsk" },
        .{ .stored = "dont-ask", .label = "dontAsk" },
        .{ .stored = "bypass", .label = "bypassPermissions" },
    };
    for (folded) |case| {
        alloc.free(cfg.approval_mode);
        cfg.approval_mode = try alloc.dupe(u8, case.stored);
        try testing.expectEqualStrings(case.label, permissionModeLabel(&cfg, null));
    }

    // The literal baseline spelling still reports the baseline.
    alloc.free(cfg.approval_mode);
    cfg.approval_mode = try alloc.dupe(u8, "default");
    try testing.expectEqualStrings("default", permissionModeLabel(&cfg, null));
}

// ---------------------------------------------------------------------------
// Path 1+2: output-format json / stream-json (text input).
// ---------------------------------------------------------------------------

/// Run one headless turn and emit the SDK-shaped output to `writer` per the
/// resolved output format:
///   - .json        : a single `result` object line.
///   - .stream_json : a `system:init` line then the `result` line.
/// (.text is never routed here -- the caller keeps the legacy path.)
///
/// `writer` is duck-typed: any value exposing `writeAll([]const u8) !void`
/// (the real std_io stdout writer, a stdout-guard adapter, or an in-memory
/// capture). The caller is responsible for the verbose gate
/// (validateVerboseGate) before calling, and for wrapping `writer` in the
/// stdout guard when the format is stream-json.
///
/// cli-headless-01: returns the emitted result's subtype so the caller can
/// derive a process exit code from it (`subtype.isError()` -> exit 1). The
/// subtype is already serialized into the `result` line by the time it is
/// returned; it is returned, not re-derived, so the wire and the exit code
/// can never disagree.
pub fn runOutput(
    rc: RunContext,
    format: output.OutputFormat,
    prompt: []const u8,
    writer: anytype,
) !output.ResultSubtype {
    const allocator = rc.allocator;

    // cli-headless-03: install the external authorizer named by
    // `--permission-prompt-tool`, if any, for this turn. `gate` lives in this
    // frame so the approver's borrowed `&gate.dispatcher` stays valid for the
    // whole turn.
    //
    // bench-r7: not when this session has no approval surface. A prompt tool
    // is a permission HOST, and `permissions.denyInsteadOfPrompting`
    // documents that Claude Code "doesn't ask your `canUseTool` callback or
    // `--permission-prompt-tool`" -- so the authorizer is never built, not
    // merely never reached. `agent_tools.effectiveApproval` refuses it a
    // second time (it is the gate every transport shares); this site is the
    // one that keeps the MCP round trip from existing at all.
    var gate: PromptToolGate = undefined;
    var relay: ?agent_runtime.ApprovalHandler = null;
    const prompt_tool: ?[]const u8 =
        if (rc.cfg.noApprovalSurface()) null else rc.caps.permission_prompt_tool;
    if (prompt_tool) |tool_name| {
        gate = PromptToolGate.init(rc, tool_name);
        gate.arm();
        relay = gate.handler();
    }
    defer if (relay != null) gate.deinit();

    // cli-headless-07: collect the real hook events / streamed deltas this
    // turn produces, for `--include-hook-events` / `--include-partial-
    // messages`. stream-json only -- see RunCaps -- and entirely inert (no
    // observer, no reporter, so the non-streaming provider path is kept) when
    // neither flag is set.
    var event_log = TurnEventLog{ .allocator = allocator };
    defer event_log.deinit();
    const log_hook_events = format == .stream_json and rc.caps.include_hook_events;
    const log_deltas = format == .stream_json and rc.caps.include_partial_messages;
    if (log_hook_events) hooks_mod.setEventObserver(event_log.observer());
    // ...and the three documented lifecycle types around each individual hook
    // invocation. The aggregate per-event line the observer produces says
    // *that* a hook fired; `hook_started`/`hook_response` are what a pipeline
    // reads to tell a hook failure from a model refusal.
    //
    // The LISTENER is installed for every stream-json run, flag or no flag,
    // because two of these events are not behind the flag at all:
    // "`SessionStart` and `Setup` hook events are always included and don't
    // need this option" (cli-reference), and the headless page names
    // "`hook_started`, `hook_progress`, and `hook_response` events, while a
    // configured `SessionStart` or `Setup` hook runs" among the startup events
    // that may precede `system/init`. Gating the listener itself on the flag
    // meant a run without it emitted nothing for either event.
    //
    // The flag's meaning for every OTHER event is unchanged, and is enforced
    // one layer down by the emitter's own always-emit gate
    // (`hook_events.ALWAYS_EMITTED` / `setAllEnabled`) rather than by a second
    // copy of the rule here -- so a PreToolUse hook still streams only with
    // `--include-hook-events`.
    if (format == .stream_json) event_log.installLifecycleListener(rc.caps.include_hook_events);
    defer if (format == .stream_json) {
        uninstallHookLifecycleListener();
        hooks_mod.setEventObserver(null);
    };

    // The `system`/`api_retry` event is NOT behind a flag the way hook events
    // and partial messages are: a stream-json consumer is documented to see
    // one before every retryable provider failure's retry. Subscribing to the
    // process-wide retry-event sink is what turns the existing
    // `notifyRetryStatus` fan-out -- previously heard only by the interactive
    // spinner -- into a line on the wire, for every provider at once. Both
    // retry layers notify it: each adapter's non-streaming `send` loop, and
    // `agent_history.callWithAdapter`'s turn-level loop, which is the only one
    // that retries the `streamLive` branch `--include-partial-messages` forces.
    const log_retries = format == .stream_json;
    if (log_retries) {
        event_log.retry_budget = rc.cfg.provider_retry_count;
        http_common.setGlobalRetryEventCallback(event_log.retryEventCallback());
    }
    defer if (log_retries) http_common.setGlobalRetryEventCallback(null);

    // `system`/`permission_denied` is the same shape: documented for the
    // stream-json format itself, not for a flag. See `installDenialListener`.
    if (format == .stream_json) event_log.installDenialListener();
    defer if (format == .stream_json) uninstallDenialListener();

    // And a hook's `systemMessage`, for the same reason: the docs name the
    // output format, not a flag. See `installNoticeListener`.
    //
    // Only stream-json SUBSCRIBES, because only stream-json has a typed line
    // to render the note as. `text` and `json` do not install anything and do
    // not need to: an unsubscribed notice is not dropped, it goes to the
    // emitter's stderr fallback, which is the only channel either of those
    // formats has left (their stdout is the answer, and a `json` run's stdout
    // is one JSON object a note cannot be wedged into).
    if (format == .stream_json) event_log.installNoticeListener();
    defer if (format == .stream_json) uninstallNoticeListener();

    // Documented: "a run in non-interactive mode with the `-p` flag stays
    // open after its result until that command exits". Declared BEFORE the
    // turn so it is the last thing this function does -- after the result
    // line has been written, which is the "after its result" half -- and so
    // it also covers a turn that fails.
    //
    // This is the SDK-shaped path, which serves every `--output-format` other
    // than `text`. While the wait lived only in `session_mgmt.zig` it covered
    // the legacy text path alone, so a plain `--print --output-format json`
    // run told the model its command was "still running and this session
    // stays open for it until it exits" and then exited immediately.
    //
    // ...and NOT for a run a SIGTERM stopped: "Claude Code then runs
    // `SessionEnd` hooks and exits", with no clause that keeps it open for
    // background work it was told to stop. The handler has already killed
    // those process groups, so the wait would return anyway -- the condition
    // states the contract rather than relying on that.
    defer if (!terminate.isRequested()) detached_commands.awaitBeforeExit();

    var outcome = try runTurn(rc, prompt, relay, if (log_deltas) event_log.reporter() else null);
    defer outcome.deinit(allocator);
    // headless.md, "Stop a run with SIGTERM": "Claude Code leaves the turn
    // that was in progress unfinished and records no result for it. ... Claude
    // Code then runs `SessionEnd` hooks and exits." `runTurn` has returned, so
    // its `defer runtime.deinit()` has already fired `SessionEnd`; returning
    // here is what keeps the unfinished turn from being serialized as a
    // result.
    //
    // bench-r26 fix-up: returning, not `std.process.exit`. Everything between
    // this frame and `main` still has teardown to do -- `mcp.deinit()`, the
    // OTLP exporter's final flush, the audit logger -- and `main`'s
    // first-registered defer is the single place the 143 leaves from. See
    // `main.resolvedExitCode`.
    if (terminate.isRequested()) return .error_during_execution;
    const result = &outcome.result;

    const denials = try buildPermissionDenials(allocator, outcome.tool_events);
    defer allocator.free(denials);

    switch (format) {
        .text => unreachable, // text never reaches this module
        .json => {
            const line = try output.serializeResult(allocator, result.*, denials);
            defer allocator.free(line);
            try writer.writeAll(line);
        },
        .stream_json => {
            var buf: InitBuf = .{};
            defer buf.deinit(allocator);
            const info = try buildInitInfo(
                rc,
                &buf,
                result.session_id,
                result.model,
                permissionModeLabel(rc.cfg, null),
                &.{},
            );
            const init_line = try output.serializeInit(allocator, info);
            defer allocator.free(init_line);
            try writer.writeAll(init_line);

            // headless-sdk-missed-185: --enable-auth-status emits a real
            // auth_status line right after init (a no-op when the hidden
            // flag is off, which is the default).
            try maybeEmitAuthStatus(allocator, rc.caps.enable_auth_status, result.session_id, writer);

            // CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS: the session is working
            // from here until the result line below, so `running` goes out
            // with the opening frames and `idle` after the result.
            //
            // The run's turn has in fact already executed by the time any of
            // these lines are written -- the same batch-then-serialize scope
            // limit this module's doc comment states for the `tool_use` /
            // `tool_result` interleaving. The states are still the real ones
            // in the real order: this run did work and then went idle, and
            // nothing is reported that did not happen.
            const state_events = sessionStateEventsEnabled(format);
            try maybeEmitSessionState(allocator, state_events, .running, result.session_id, writer);

            // cli-headless-07: the turn's real `stream_event` deltas and
            // `hook_event` system lines, in the order they occurred, now that
            // the session id they carry is known.
            try event_log.emit(writer, result.session_id);

            // Emit each completed tool call as a tool_use/tool_result pair
            // BEFORE the final text, matching the reference's per-call
            // interleaving (missed-182). zcode's turn loop is synchronous
            // batch (see the module doc), so these are emitted once the turn
            // has finished rather than truly live mid-turn -- but every block
            // reflects a real dispatched call, never a fabrication.
            for (outcome.tool_events) |ev| {
                const tu_uuid = try uuid_mod.allocV4(allocator);
                defer allocator.free(tu_uuid);
                const tool_use_line = try output.serializeAssistant(allocator, .{
                    .session_id = result.session_id,
                    .uuid = tu_uuid,
                    .model = result.model,
                    // Per-step usage + the response-level de-dup id: every
                    // assistant event carries "a `usage` object with token
                    // counts" for its OWN step, not the run's running total.
                    .message_id = ev.message_id,
                    .usage = ev.usage,
                    .content = &.{.{ .tool_use = .{ .id = ev.tool_use_id, .name = ev.name, .input_json = ev.input_json } }},
                });
                defer allocator.free(tool_use_line);
                try writer.writeAll(tool_use_line);

                const tr_uuid = try uuid_mod.allocV4(allocator);
                defer allocator.free(tr_uuid);
                const tool_result_line = try output.serializeUserToolResult(
                    allocator,
                    result.session_id,
                    ev.tool_use_id,
                    ev.output_text,
                    ev.is_error,
                    tr_uuid,
                );
                defer allocator.free(tool_result_line);
                try writer.writeAll(tool_result_line);

                try maybeForwardSubagentText(allocator, writer, result.session_id, rc.caps.forward_subagent_text, ev);
            }

            // The final assistant text message: the only assistant event
            // that carries stop_reason (headless-sdk-08). Usage is on every
            // assistant event -- each one reporting its own step.
            const msg_uuid = try uuid_mod.allocV4(allocator);
            defer allocator.free(msg_uuid);
            // headless-sdk-missed-184: a real thinking block, when the model
            // returned one, precedes the text block -- matching the
            // reference's Messages API content ordering for extended
            // thinking. Never emitted when final_thinking is empty.
            var content_buf: [2]output.ContentBlock = undefined;
            var content_len: usize = 0;
            if (result.final_thinking.len > 0) {
                content_buf[content_len] = .{ .thinking = result.final_thinking };
                content_len += 1;
            }
            content_buf[content_len] = .{ .text = result.result_text };
            content_len += 1;
            const assistant_line = try output.serializeAssistant(allocator, .{
                .session_id = result.session_id,
                .uuid = msg_uuid,
                .model = result.model,
                .message_id = result.message_id,
                .stop_reason = result.stop_reason,
                // This event's OWN step usage, not the run total: the
                // cumulative figure belongs to the `result` line below, and
                // reporting it here made per-step usage unsummable.
                .usage = result.message_usage,
                .content = content_buf[0..content_len],
            });
            defer allocator.free(assistant_line);
            try writer.writeAll(assistant_line);

            const result_line = try output.serializeResult(allocator, result.*, denials);
            defer allocator.free(result_line);
            try writer.writeAll(result_line);

            // headless-sdk-15: --prompt-suggestions emits a prompt_suggestion
            // line after the result line for the turn (a no-op when the flag
            // is off, which is the default).
            if (try buildPromptSuggestionLine(allocator, rc.caps.prompt_suggestions, result.session_id, result.result_text, outcome.tool_events)) |suggestion_line| {
                defer allocator.free(suggestion_line);
                try writer.writeAll(suggestion_line);
            }

            // The turn is over and nothing more will be asked of the model,
            // so the session is waiting for a next prompt. Written AFTER the
            // result line, which is the order the documented "a turn's `idle`
            // message and its `result` message can arrive in either order"
            // sentence permits and the one a host reading the stream
            // sequentially finds least surprising.
            try maybeEmitSessionState(allocator, state_events, .idle, result.session_id, writer);
        },
    }
    return result.subtype;
}

// ---------------------------------------------------------------------------
// Path 3: input-format stream-json (the control pump).
// ---------------------------------------------------------------------------

/// The state threaded through the stream-json input loop. Owns the per-session
/// runtime knobs the control subtypes mutate, the writer the relay/control
/// responses go out on, and the reader the relay block-reads host responses
/// from. One of these lives for the whole stream-json session.
///
/// `reader`/`writer` are kept as `anytype`-erased function pointers via the
/// concrete types the caller supplies; to stay test-drivable we store them as
/// opaque pointers plus thin call shims. In practice the caller is either
/// main.zig (real std_io) or a test (in-memory pipes).
pub fn StreamSession(comptime Reader: type, comptime Writer: type) type {
    return struct {
        const Self = @This();

        rc: RunContext,
        reader: Reader,
        writer: Writer,
        /// The live runtime for the session. Built once on the first `user`
        /// turn and reused across turns so live-control mutations (set_model,
        /// set_permission_mode, interrupt) persist. Null until the first turn.
        runtime: ?*AgentRuntime = null,
        init_state: structured_io.InitState = .{},
        /// Whether a system:init line has been emitted yet (stream-json output).
        emitted_init: bool = false,
        /// The output format for emitted SDK messages (json or stream-json).
        out_format: output.OutputFormat,
        /// Re-emit accepted user messages (--replay-user-messages).
        replay_user_messages: bool = false,
        /// Scratch buffer holding the most recent turn's final text (duped so it
        /// outlives the TurnResult). Freed on the next turn and on deinit.
        last_text: []u8 = &.{},
        /// headless-sdk-missed-184: scratch buffer holding the most recent
        /// turn's extended-thinking text (duped so it outlives the
        /// TurnResult), or empty when the turn had none. Freed on the next
        /// turn and on deinit, same lifetime discipline as `last_text`.
        last_thinking: []u8 = &.{},
        /// The most recent turn's mapped tool events (headless-sdk-07/
        /// missed-182), owned. Freed on the next turn and on deinit.
        last_tool_events: []ToolEvent = &.{},
        /// A fresh UUIDv4 for the most recent result line, owned. Freed on the
        /// next turn and on deinit (headless-sdk-05/06).
        last_result_uuid: []u8 = &.{},
        /// The de-duplication id of the response behind the most recent
        /// turn's final text, owned (see `output.Result.message_id`). Empty
        /// when that turn made no model request. Freed on the next turn and
        /// on deinit, same lifetime discipline as `last_text`.
        last_message_id: []u8 = &.{},
        /// headless-sdk-01: the structured can_use_tool relay, built alongside
        /// `runtime` in `ensureRuntime`. Carries the REAL tool_name/input the
        /// runtime's single dispatch call site stamps via `setPendingCb`
        /// before the gate ever calls `promptCb`.
        relay_approver: ?structured_io.RelayApprover = null,
        /// cli-headless-03: the `--permission-prompt-tool` authorizer for this
        /// session, built alongside `runtime` in `ensureRuntime`. Stored
        /// inline (not optional) because the approver inside it borrows
        /// `&self.prompt_tool_gate.dispatcher`, which an optional's payload
        /// copy would invalidate; `prompt_tool_gate_armed` says whether it
        /// has been built and therefore needs tearing down.
        prompt_tool_gate: PromptToolGate = undefined,
        prompt_tool_gate_armed: bool = false,
        /// SDK-registered agent names from an `initialize` control_request's
        /// `agents` field (missed-183), owned. Surfaced in the init line's
        /// `agents` array; empty until/unless a host registers any.
        sdk_agent_names: [][]u8 = &.{},
        /// SDK-hosted MCP server names from an `initialize` control_request's
        /// `sdkMcpServers` field (missed-183), owned. Not currently surfaced
        /// anywhere (no SDK-hosted-MCP-server concept exists in zcode yet;
        /// see headless-sdk-11) -- stored so registering one is at least
        /// visible/inspectable rather than a silent no-op.
        sdk_mcp_server_names: [][]u8 = &.{},
        /// A structured-output schema override from an `initialize`
        /// control_request's `jsonSchema` field (missed-183), owned. Applied
        /// to `runtime.pending_response_schema` -- immediately if the runtime
        /// already exists, otherwise on the next `ensureRuntime` build.
        sdk_json_schema: ?[]u8 = null,
        /// Whether an `initialize` control_request's `promptSuggestions` field
        /// was set to true (missed-183). Consumed alongside the
        /// `--prompt-suggestions` CLI flag (headless-sdk-15) in `onUser`: a
        /// `prompt_suggestion` line is emitted after each turn's result when
        /// EITHER is set.
        sdk_prompt_suggestions_enabled: bool = false,
        /// headless-sdk-16: the skill/command names observed after the most
        /// recent turn, sorted, owned. Compared against the fresh snapshot
        /// taken after each subsequent turn (`maybeEmitCommandsChanged`) --
        /// a real, working "mid-session change" detector (e.g. the agent
        /// `cd`s into a subdirectory with its own `.claude/skills`, or a
        /// Write/Edit tool call adds a new skill file), not a guess. Empty
        /// (not yet observed) until the first turn completes; the first
        /// observation only seeds the baseline, it never emits (there is no
        /// "previous" list to have changed from).
        known_command_names: [][]u8 = &.{},
        /// True once `known_command_names` reflects a real prior
        /// observation. Distinguishes "haven't looked yet" from "looked,
        /// and there were zero skills" -- both start as an empty slice, but
        /// only the latter should compare-and-emit on the next turn.
        has_command_baseline: bool = false,
        /// headless-sdk-11 (`rewind_files`): maps a client-supplied user
        /// message uuid (the same value `submitMessage options.uuid`/the
        /// inbound `user` line's top-level `uuid` would carry -- missed-186)
        /// to the history index its turn landed at, recorded once per turn
        /// in `onUser` (only when the host actually supplied a uuid; most
        /// zcode-internal turns have none to record). This is what lets a
        /// REAL SDK host's `rewind_files.user_message_id` -- necessarily the
        /// id IT assigned, not any zcode-internal id it was never shown --
        /// resolve to a real point in the conversation. Owned; freed on
        /// deinit.
        known_user_messages: std.ArrayList(UserMessageRecord) = .empty,
        /// cli-headless-07/hl-rev-02: the session's ONE hook-event / stream-delta
        /// log, reset per turn.
        ///
        /// It lives here, not on the per-turn `onUser` frame, because
        /// `hooks.setEventObserver` publishes its address to a process-wide
        /// global that background sub-agent threads read: those threads are
        /// joined when the runtime is torn down (session end), never at turn
        /// end, so a per-turn stack log left a window in which a late hook
        /// called into a dead frame. Stored inline (like `prompt_tool_gate`,
        /// and for the same reason) so the published address is stable, and
        /// deliberately outliving `runtime` -- `deinit` destroys the runtime,
        /// which joins those threads, before this log is torn down.
        event_log: TurnEventLog,
        /// Whether this session's `event_log` is the installed process-wide
        /// hook observer. Installed lazily on the first turn that wants hook
        /// events and cleared exactly once, in `deinit`, after the runtime
        /// (and therefore every background thread that could still fire a
        /// hook) is gone.
        event_observer_installed: bool = false,

        pub fn init(rc: RunContext, reader: Reader, writer: Writer, out_format: output.OutputFormat) Self {
            return .{
                .rc = rc,
                .reader = reader,
                .writer = writer,
                .out_format = out_format,
                .event_log = .{ .allocator = rc.allocator },
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.last_text.len > 0) {
                self.rc.allocator.free(self.last_text);
                self.last_text = &.{};
            }
            if (self.last_thinking.len > 0) {
                self.rc.allocator.free(self.last_thinking);
                self.last_thinking = &.{};
            }
            if (self.last_message_id.len > 0) {
                self.rc.allocator.free(self.last_message_id);
                self.last_message_id = &.{};
            }
            if (self.last_result_uuid.len > 0) {
                self.rc.allocator.free(self.last_result_uuid);
                self.last_result_uuid = &.{};
            }
            if (self.last_tool_events.len > 0) {
                freeToolEvents(self.rc.allocator, self.last_tool_events);
                self.last_tool_events = &.{};
            }
            freeOwnedStrings(self.rc.allocator, self.sdk_agent_names);
            self.sdk_agent_names = &.{};
            freeOwnedStrings(self.rc.allocator, self.known_command_names);
            self.known_command_names = &.{};
            freeOwnedStrings(self.rc.allocator, self.sdk_mcp_server_names);
            self.sdk_mcp_server_names = &.{};
            for (self.known_user_messages.items) |rec| self.rc.allocator.free(rec.message_uuid);
            self.known_user_messages.deinit(self.rc.allocator);
            if (self.sdk_json_schema) |s| {
                self.rc.allocator.free(s);
                self.sdk_json_schema = null;
            }
            if (self.relay_approver) |*ra| ra.deinit();
            if (self.prompt_tool_gate_armed) {
                self.prompt_tool_gate.deinit();
                self.prompt_tool_gate_armed = false;
            }
            if (self.runtime) |runtime| {
                // headless-sdk-02: remove the whole session's file at session
                // end (not per-turn -- a multi-turn session keeps writing to
                // the same file across turns).
                if (self.rc.caps.no_session_persistence) removeSessionFile(self.rc, runtime.session_id);
                runtime.deinit();
                self.rc.allocator.destroy(runtime);
                self.runtime = null;
            }

            // hl-rev-02: LAST, and in this order. `runtime.deinit()` above
            // joins every background sub-agent thread (agent_runtime.deinit)
            // and fires SessionEnd, so only once it has returned is no other
            // thread able to reach the observer. Uninstall the global first,
            // then free the log it pointed at.
            if (self.event_observer_installed) {
                uninstallHookLifecycleListener();
                hooks_mod.setEventObserver(null);
                self.event_observer_installed = false;
            }
            self.event_log.deinit();
        }

        /// Lazily build the per-session runtime on the first turn and install the
        /// can_use_tool relay (its dispatcher block-reads host responses through
        /// `self`). Returns the live runtime.
        fn ensureRuntime(self: *Self) !*AgentRuntime {
            if (self.runtime) |runtime| return runtime;
            const allocator = self.rc.allocator;
            self.relay_approver = structured_io.RelayApprover.init(allocator, .{
                .ctx = @ptrCast(self),
                .requestFn = dispatchCanUseTool,
            });
            const runtime = try allocator.create(AgentRuntime);
            errdefer allocator.destroy(runtime);
            // cli-headless-05: loads `--resume`/`--continue`'s session when
            // the caller resolved one, so a stream-json host drives the real
            // conversation instead of a fresh empty one.
            runtime.* = try buildRuntime(self.rc);
            prompt_sections.setGlobal(&runtime.prompt_sections_registry);
            // headless-sdk-02: --session-id overrides whatever
            // store.createSessionId() minted.
            if (self.rc.caps.session_id_override) |sid| {
                const override_id_2 = try allocator.dupe(u8, sid);
                allocator.free(runtime.session_id);
                runtime.session_id = override_id_2;
            }
            if (self.rc.caps.max_turns) |mt| runtime.max_tool_rounds_override = mt;
            if (self.rc.caps.max_thinking_tokens) |tk| runtime.setReasoningTokens(@intCast(tk));
            if (self.rc.caps.json_schema) |schema| {
                runtime.pending_response_schema = try allocator.dupe(u8, schema);
            }
            // missed-183: an `initialize` control_request may have set a schema
            // override before this first turn built the runtime; it wins over
            // the CLI-flag default above.
            if (self.sdk_json_schema) |schema| {
                if (runtime.pending_response_schema) |old| allocator.free(old);
                runtime.pending_response_schema = try allocator.dupe(u8, schema);
            }
            // Install the structured relay (headless-sdk-01): the gate calls
            // RelayApprover.promptCb on the same thread during a tool decision;
            // it emits a can_use_tool request (with the REAL tool_name/input
            // stamped by setPendingCb at the runtime's single dispatch call
            // site) and, via `dispatchCanUseTool`, block-reads the host's
            // control_response.
            // bench-r7: both halves of the documented sentence "Claude Code
            // doesn't ask your `canUseTool` callback or
            // `--permission-prompt-tool`" are these next two blocks, so a
            // session with no approval surface
            // (`permissions.denyInsteadOfPrompting`, or `--permission-prompts
            // none`) installs neither and leaves `sdk_relay` null: the host
            // never sees a `can_use_tool` request to answer, and the turn
            // keeps going on a recorded denial instead of a reply nobody is
            // there to send.
            if (!self.rc.cfg.noApprovalSurface()) {
                runtime.sdk_relay = .{
                    .ctx = @ptrCast(&self.relay_approver.?),
                    .prompt = structured_io.RelayApprover.promptCb,
                    .setPending = structured_io.RelayApprover.setPendingCb,
                    .updatedInput = structured_io.RelayApprover.updatedInputCb,
                };
                // cli-headless-03: a named `--permission-prompt-tool`
                // overrides the host relay for this session -- the operator
                // pointed at a specific authorizer, so that tool decides
                // every call (and a tool that cannot be reached denies).
                if (self.rc.caps.permission_prompt_tool) |tool_name| {
                    self.prompt_tool_gate = PromptToolGate.init(self.rc, tool_name);
                    self.prompt_tool_gate.arm();
                    self.prompt_tool_gate_armed = true;
                    runtime.sdk_relay = self.prompt_tool_gate.handler();
                }
            }
            self.runtime = runtime;
            return runtime;
        }

        /// structured_io.Dispatcher.requestFn: write the can_use_tool envelope
        /// (already carrying the real tool_name/input via RelayApprover) and
        /// block-read control_request/control_response lines until the
        /// matching decision arrives.
        fn dispatchCanUseTool(ctx: *anyopaque, request_json: []const u8) anyerror!structured_io.RelayDecision {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const allocator = self.rc.allocator;

            const req_id = try genRequestId(allocator);
            defer allocator.free(req_id);
            const envelope = try control.encodeRequest(allocator, req_id, request_json);
            defer allocator.free(envelope);
            try self.writeAll(envelope);

            const decision = try self.awaitDecision(req_id);
            return switch (decision) {
                // The host's `control_response` carries a yes/no only, so a
                // host-relay approval never rewrites the input.
                .approve, .approve_always => structured_io.RelayDecision.allow_unchanged,
                .deny => .deny,
            };
        }

        /// Block-read host lines until a control_response matching `req_id`
        /// arrives, dispatching any interleaved control_request along the way.
        /// EOF before a decision fails safe to deny.
        fn awaitDecision(self: *Self, req_id: []const u8) !types.ApprovalResponse {
            const allocator = self.rc.allocator;
            while (true) {
                const line_opt = try self.reader.readUntilDelimiterOrEofAlloc(
                    allocator,
                    '\n',
                    structured_io.LINE_CAP,
                );
                const line = line_opt orelse return .deny; // EOF: fail safe
                defer allocator.free(line);
                const trimmed = std.mem.trim(u8, line, " \t\r\n");
                if (trimmed.len == 0) continue;

                // A control_response resolves the decision when the request_id
                // matches; otherwise it is an orphan we skip.
                if (isControlResponse(trimmed)) {
                    if (matchesRequestId(trimmed, req_id)) {
                        return decisionFromResponse(trimmed);
                    }
                    continue;
                }
                // An interleaved control_request (e.g. interrupt mid-decision):
                // dispatch it so the host can steer the paused turn.
                if (isControlRequest(trimmed)) {
                    try self.handleControlRequest(trimmed);
                    continue;
                }
                // Anything else while awaiting a decision is ignored.
            }
        }

        /// Run the stream-json input loop: read NDJSON from `reader`, dispatch
        /// each line, and emit SDK output for each completed `user` turn.
        pub fn run(self: *Self) !void {
            // The dispatch loop returns when stdin closes, which is this
            // process on its way out -- so the same "stay open until a
            // backgrounded command exits" contract applies here as to a
            // one-shot run, once rather than per turn.
            defer detached_commands.awaitBeforeExit();
            // headless-sdk-12: --await-initialize blocks on the first stdin
            // line, requiring it to be an `initialize` control_request,
            // BEFORE anything else (including the normal dispatch loop) runs.
            if (self.rc.cfg.await_initialize) {
                try self.awaitInitializeFirstLine();
            }
            structured_io.runDispatchLoop(self.rc.allocator, self.reader, self.writer, .{
                .ctx = @ptrCast(self),
                .on_user = onUser,
                .on_control_request = onControlRequest,
                .on_update_env = onUpdateEnv,
            }) catch |err| switch (err) {
                // A SIGTERM stopped the pump (see `onUser`). Not a run
                // failure: the session is closing exactly as asked, so return
                // normally and let the caller's `deinit` fire `SessionEnd`
                // before `main.zig` exits 143.
                error.TerminateRequested => return,
                else => return err,
            };
        }

        /// headless-sdk-12: read exactly one line from `self.reader` and
        /// require it to be an `initialize` control_request, applying it via
        /// the same `handleControlRequest` path a normally-arriving
        /// initialize takes (so its side effects -- jsonSchema/
        /// promptSuggestions/agents/sdkMcpServers -- are identical either
        /// way). Errors with reference-equivalent text on EOF / malformed
        /// JSON / a different first message, printed to stderr (matching
        /// every other CLI-level validation failure in this codebase) before
        /// returning `error.AwaitInitializeFailed` so the caller's normal
        /// error propagation aborts the run without ever starting a turn.
        fn awaitInitializeFirstLine(self: *Self) !void {
            const allocator = self.rc.allocator;
            const stderr = std_io.stderrWriter();

            const line_opt = try self.reader.readUntilDelimiterOrEofAlloc(allocator, '\n', structured_io.LINE_CAP);
            const line = line_opt orelse {
                try stderr.writeAll("error: --await-initialize: stdin ended before an initialize request arrived.\n");
                return error.AwaitInitializeFailed;
            };
            defer allocator.free(line);
            const trimmed = std.mem.trim(u8, line, " \t\r\n");

            if (trimmed.len == 0) {
                try stderr.writeAll(
                    "error: --await-initialize requires the initialize control request as the first stdin line, and the first line is a different message.\n",
                );
                return error.AwaitInitializeFailed;
            }

            var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
                try stderr.writeAll(
                    "error: --await-initialize requires the initialize control request as the first stdin line, and the first line is not valid JSON.\n",
                );
                return error.AwaitInitializeFailed;
            };
            defer parsed.deinit();

            const is_initialize = blk: {
                if (parsed.value != .object) break :blk false;
                const type_val = parsed.value.object.get("type") orelse break :blk false;
                if (type_val != .string or !std.mem.eql(u8, type_val.string, "control_request")) break :blk false;
                const req_val = parsed.value.object.get("request") orelse break :blk false;
                if (req_val != .object) break :blk false;
                const subtype_val = req_val.object.get("subtype") orelse break :blk false;
                break :blk subtype_val == .string and std.mem.eql(u8, subtype_val.string, "initialize");
            };
            if (!is_initialize) {
                try stderr.writeAll(
                    "error: --await-initialize requires the initialize control request as the first stdin line, and the first line is a different message.\n",
                );
                return error.AwaitInitializeFailed;
            }

            try self.handleControlRequest(trimmed);
        }

        fn onUser(ctx: *anyopaque, prompt: []const u8, message_uuid: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const allocator = self.rc.allocator;

            if (self.replay_user_messages) {
                const line = try output.serializeUserReplay(allocator, prompt, "");
                defer allocator.free(line);
                try self.writeAll(line);
            }

            const runtime = try self.ensureRuntime();

            // Emit system:init once (stream-json output only) before the first
            // result so the host sees the session shape.
            if (self.out_format == .stream_json and !self.emitted_init) {
                var buf: InitBuf = .{};
                defer buf.deinit(allocator);
                const info = try buildInitInfo(
                    self.rc,
                    &buf,
                    runtime.session_id,
                    runtime.active_model,
                    permissionModeLabel(self.rc.cfg, runtime.permission_mode_override),
                    self.sdk_agent_names,
                );
                const init_line = try output.serializeInit(allocator, info);
                defer allocator.free(init_line);
                try self.writeAll(init_line);
                self.emitted_init = true;

                // headless-sdk-missed-185: see the identical comment on the
                // one-shot `runOutput` path.
                try maybeEmitAuthStatus(allocator, self.rc.caps.enable_auth_status, runtime.session_id, self);
            }

            // CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS: a streaming-input
            // session reports `running` at the head of EVERY turn and `idle`
            // once that turn's result is out, because the session outlives
            // the turn -- which is the case the message exists for, and the
            // one where a host otherwise cannot tell "still working" from
            // "waiting for you".
            const state_events = sessionStateEventsEnabled(self.out_format);
            try maybeEmitSessionState(allocator, state_events, .running, runtime.session_id, self);

            // headless-sdk-11 (`rewind_files`): remember where THIS turn's
            // own user message lands in history, keyed by the uuid the host
            // supplied on it (if any) -- see `known_user_messages`'s doc
            // comment. Captured before the turn runs so the scan below only
            // has to look at what this turn itself appended.
            const history_index_before = runtime.history.len();

            // cli-headless-07: same collect-then-emit discipline as the
            // one-shot path, per turn -- but against the session-owned
            // `event_log` (hl-rev-02), cleared here rather than created and
            // destroyed per turn. The one-shot `runOutput` path can keep a
            // frame-local log because `runTurn` deinits (and so joins) its
            // runtime before the log dies; a stream-json session's runtime
            // outlives every individual turn, so its log has to as well.
            self.event_log.reset();
            const log_hook_events = self.out_format == .stream_json and self.rc.caps.include_hook_events;
            const log_deltas = self.out_format == .stream_json and self.rc.caps.include_partial_messages;
            // Installed once for the session, never re-pointed per turn, and
            // uninstalled in `deinit` once the runtime's background threads
            // are joined.
            // The lifecycle listener is installed for every stream-json
            // session, not just a `--include-hook-events` one -- see the
            // identical note on the one-shot `runOutput` path for why
            // SessionStart/Setup are not behind the flag, and why the flag's
            // meaning for every other event is enforced by the emitter's own
            // always-emit gate instead.
            if (self.out_format == .stream_json and !self.event_observer_installed) {
                if (log_hook_events) hooks_mod.setEventObserver(self.event_log.observer());
                self.event_log.installLifecycleListener(log_hook_events);
                self.event_observer_installed = true;
            }

            // Same ungated `api_retry` subscription as the one-shot path, per
            // turn: installed around the turn and cleared after it, so a
            // retry fired by a still-running background thread between turns
            // cannot append to a log nobody is about to emit.
            const log_retries = self.out_format == .stream_json;
            if (log_retries) {
                self.event_log.retry_budget = self.rc.cfg.provider_retry_count;
                http_common.setGlobalRetryEventCallback(self.event_log.retryEventCallback());
            }
            defer if (log_retries) http_common.setGlobalRetryEventCallback(null);

            // The ungated `permission_denied` sink, installed around the turn
            // for the same reason the retry sink is.
            if (self.out_format == .stream_json) self.event_log.installDenialListener();
            defer if (self.out_format == .stream_json) uninstallDenialListener();

            const result = try self.runTurnOnRuntime(runtime, prompt, if (log_deltas) self.event_log.reporter() else null);
            // headless.md, "Stop a run with SIGTERM": "Claude Code leaves the
            // turn that was in progress unfinished and records no result for
            // it." So this turn emits nothing, and the dispatch loop stops
            // reading stdin instead of taking the next message. `run` turns
            // this error back into a normal return, which lets `deinit` fire
            // `SessionEnd` before `main.zig` exits 143.
            if (terminate.isRequested()) return error.TerminateRequested;
            const denials = try buildPermissionDenials(allocator, self.last_tool_events);
            defer allocator.free(denials);

            if (self.out_format == .stream_json) try self.event_log.emit(self, result.session_id);

            if (message_uuid.len > 0) {
                for (runtime.history.view()[history_index_before..], history_index_before..) |turn, idx| {
                    if (turn.role == .user) {
                        try self.known_user_messages.append(allocator, .{
                            .message_uuid = try allocator.dupe(u8, message_uuid),
                            .history_index = idx,
                        });
                        break;
                    }
                }
            }

            // Emit each completed tool call as a tool_use/tool_result pair
            // BEFORE the final text (missed-182), matching the reference's
            // per-call interleaving as closely as zcode's synchronous batch
            // turn loop allows (see the module doc): these are emitted once
            // the turn has finished, not truly live mid-turn, but every block
            // reflects a real dispatched call.
            for (self.last_tool_events) |ev| {
                const tu_uuid = try uuid_mod.allocV4(allocator);
                defer allocator.free(tu_uuid);
                const tool_use_line = try output.serializeAssistant(allocator, .{
                    .session_id = result.session_id,
                    .uuid = tu_uuid,
                    .model = result.model,
                    // Per-step usage + the response-level de-dup id: every
                    // assistant event carries "a `usage` object with token
                    // counts" for its OWN step, not the run's running total.
                    .message_id = ev.message_id,
                    .usage = ev.usage,
                    .content = &.{.{ .tool_use = .{ .id = ev.tool_use_id, .name = ev.name, .input_json = ev.input_json } }},
                });
                defer allocator.free(tool_use_line);
                try self.writeAll(tool_use_line);

                const tr_uuid = try uuid_mod.allocV4(allocator);
                defer allocator.free(tr_uuid);
                const tool_result_line = try output.serializeUserToolResult(
                    allocator,
                    result.session_id,
                    ev.tool_use_id,
                    ev.output_text,
                    ev.is_error,
                    tr_uuid,
                );
                defer allocator.free(tool_result_line);
                try self.writeAll(tool_result_line);

                try maybeForwardSubagentText(allocator, self, result.session_id, self.rc.caps.forward_subagent_text, ev);
            }

            // The final assistant text message: the only assistant event that
            // carries stop_reason (headless-sdk-08), and (on the turn's first
            // reply frame) the triggering user message's own uuid
            // (missed-186). Usage is on every assistant event, each reporting
            // its own step.
            const msg_uuid = try uuid_mod.allocV4(allocator);
            defer allocator.free(msg_uuid);
            // headless-sdk-missed-184: see the one-shot path above -- same
            // "thinking block precedes text, only when real" rule.
            var content_buf: [2]output.ContentBlock = undefined;
            var content_len: usize = 0;
            if (result.final_thinking.len > 0) {
                content_buf[content_len] = .{ .thinking = result.final_thinking };
                content_len += 1;
            }
            content_buf[content_len] = .{ .text = result.result_text };
            content_len += 1;
            const assistant_line = try output.serializeAssistant(allocator, .{
                .session_id = result.session_id,
                .uuid = msg_uuid,
                .model = result.model,
                .message_id = result.message_id,
                .stop_reason = result.stop_reason,
                // See the one-shot path above: own step, not the run total.
                .usage = result.message_usage,
                .user_message_uuid = message_uuid,
                .content = content_buf[0..content_len],
            });
            defer allocator.free(assistant_line);
            try self.writeAll(assistant_line);

            var result_with_uuid = result;
            result_with_uuid.user_message_uuid = message_uuid;
            const line = try output.serializeResult(allocator, result_with_uuid, denials);
            defer allocator.free(line);
            try self.writeAll(line);

            // headless-sdk-15: --prompt-suggestions (CLI flag) OR a live
            // `initialize.promptSuggestions` toggle (missed-183) emits a
            // prompt_suggestion line after the result line for this turn.
            const suggestions_enabled = self.rc.caps.prompt_suggestions or self.sdk_prompt_suggestions_enabled;
            if (try buildPromptSuggestionLine(allocator, suggestions_enabled, result.session_id, result.result_text, self.last_tool_events)) |suggestion_line| {
                defer allocator.free(suggestion_line);
                try self.writeAll(suggestion_line);
            }

            // headless-sdk-16: check for a real mid-session skill/command-list
            // change (e.g. the turn just ran `cd` into a subdirectory with its
            // own `.claude/skills`, or wrote a new skill file) after the
            // result line, per the reference's own fire-and-forget push.
            self.maybeEmitCommandsChanged(runtime.cwd, result.session_id);

            // This turn is done and the session is back to waiting for the
            // host's next message. See the `running` emission above.
            try maybeEmitSessionState(allocator, state_events, .idle, result.session_id, self);
        }

        /// Run one turn on the persistent runtime and map it to an SDK result.
        /// Unlike runTurn (which builds + tears down a runtime), this reuses the
        /// session runtime so live-control mutations persist across turns. The
        /// returned result borrows runtime-owned slices (session_id / model)
        /// plus the session's scratch buffers (result_text / uuid); they are
        /// stable until the next turn, and the caller serializes the result
        /// line before then. `self.last_tool_events` is refreshed too
        /// (headless-sdk-07/missed-182).
        fn runTurnOnRuntime(
            self: *Self,
            runtime: *AgentRuntime,
            prompt: []const u8,
            /// cli-headless-07: the chunk-collecting reporter for
            /// `--include-partial-messages`, or null.
            reporter: ?repl_mod.ProgressReporter,
        ) !output.Result {
            const allocator = self.rc.allocator;
            // This turn's own wall/API durations -- the stream-json session
            // runs many turns on one process, so a process-start epoch would
            // report every turn as lasting since the session opened.
            var span = metrics_mod.DurationSpan.start();

            // ── bench-r27 fix-up: a BUILT-IN this session answers itself ───
            //
            // output-styles names TWO non-interactive shapes -- "`/output-style
            // <style>` ... also works in non-interactive mode and Agent SDK
            // sessions" -- and this is the second one. An Agent SDK host drives
            // THIS loop, not `runTurn`: it opens one `--input-format
            // stream-json` session and sends many `user` messages down it. It
            // has no menu and no REPL either, so the command is as much the
            // interface here as it is for a scripted `-p` caller, and handing
            // the text to the model spends a request to have the style not
            // change.
            //
            // Same gate as `runTurn`'s copy ("Disable all skills and commands
            // for this session"), and the same fallthrough: `null` for every
            // `/name` this path does not own, which then reaches the model as
            // ordinary text. The command is NOT recorded in the session's
            // history -- it never reaches `handlePrompt*` -- which is the same
            // treatment `runTurn` gives it, and right for a turn the model was
            // never shown.
            const local_answer: ?[]u8 = if (self.rc.cfg.disable_slash_commands)
                null
            else
                try builtinCommandAnswer(allocator, runtime, prompt);
            defer if (local_answer) |a| allocator.free(a);

            // Cooperative SIGTERM, for the span the agent loop is polling --
            // see the identical arm in `runTurn`. It is scoped to the TURN
            // here and not to the whole session, because between turns this
            // transport blocks reading stdin, where nothing can observe the
            // flag; a SIGTERM there keeps taking the handler's hard exit.
            terminate.arm();
            defer terminate.disarm();
            var tr = if (local_answer) |text|
                try localAnswerTurn(allocator, text)
            else
                try runtime.handlePromptDetailedWithReporter(prompt, reporter);
            defer tr.deinit(allocator);

            // Map the tool traces BEFORE `tr` frees them.
            const tool_events = try buildToolEvents(allocator, runtime.session_id, tr.tool_traces);
            if (self.last_tool_events.len > 0) freeToolEvents(allocator, self.last_tool_events);
            self.last_tool_events = tool_events;

            // cli-headless-01: same terminal-reason mapping as runTurn (and
            // the same deliberate absence of a `--max-turns` override -- see
            // `max_turns_is_not_re_derived`), so a turn that failed hard
            // mid-session is reported as an error on the stream-json wire too.
            const seeded = mapTerminalReason(tr.terminal_reason);
            const subtype: output.ResultSubtype = seeded.subtype;
            const stop_reason: []const u8 = seeded.stop_reason;
            // Same reason-derived error arm as `runTurn` -- see
            // `terminalReasonErrors`. Static strings, so nothing to free
            // alongside `last_text`/`last_thinking` below.
            const errors: []const []const u8 = terminalReasonErrors(tr.terminal_reason);
            const usage = blk: {
                runtime.token_status_lock.lockUncancelable(rt.io);
                defer runtime.token_status_lock.unlock(rt.io);
                break :blk output.Usage{
                    .input_tokens = runtime.token_status.total_input_tokens,
                    .output_tokens = runtime.token_status.total_output_tokens,
                    // The result line reported these as 0 unconditionally: nothing
                    // populated them, so a cached headless run understated its own
                    // spend by the whole cache-write premium.
                    .cache_read_input_tokens = runtime.token_status.total_cache_read_tokens,
                    .cache_creation_input_tokens = runtime.token_status.total_cache_creation_tokens,
                };
            };
            const est_cost = cost_mod.estimateCostWithCache(
                runtime.active_provider,
                runtime.active_model,
                usage.input_tokens,
                usage.output_tokens,
                usage.cache_read_input_tokens,
                usage.cache_creation_input_tokens,
            );
            // `tr.final_text` is freed when `tr` deinits at the end of this call,
            // so dupe it into the session scratch buffer (freed on the next turn
            // / on deinit). The returned result borrows it plus the
            // runtime-owned session_id/model, all valid until the caller has
            // serialized the result line.
            if (self.last_text.len > 0) allocator.free(self.last_text);
            self.last_text = try allocator.dupe(u8, tr.final_text);
            // headless-sdk-missed-184: same lifetime discipline as last_text
            // above -- tr.final_thinking is freed when tr deinits.
            if (self.last_thinking.len > 0) allocator.free(self.last_thinking);
            self.last_thinking = if (tr.final_thinking) |t| try allocator.dupe(u8, t) else &.{};
            if (self.last_result_uuid.len > 0) allocator.free(self.last_result_uuid);
            self.last_result_uuid = try uuid_mod.allocV4(allocator);
            if (self.last_message_id.len > 0) allocator.free(self.last_message_id);
            self.last_message_id = if (tr.final_usage.response_index > 0)
                try messageIdFor(allocator, runtime.session_id, tr.final_usage.response_index)
            else
                &.{};
            return .{
                .subtype = subtype,
                .errors = errors,
                .session_id = runtime.session_id,
                .result_text = self.last_text,
                .num_turns = tr.rounds,
                .total_cost_usd = est_cost,
                .usage = usage,
                .message_usage = usageFromResponse(tr.final_usage),
                .message_id = self.last_message_id,
                .duration_ms = span.wallMs(),
                .duration_api_ms = span.apiMs(),
                .final_thinking = self.last_thinking,
                .model = runtime.active_model,
                // See runTurn: the `modelUsage` entry's own window/output cap.
                .model_context_window = runtime.cfg.model_context_window,
                .max_output_tokens = runtime.cfg.reserved_output_tokens,
                .stop_reason = stop_reason,
                // Borrows from `self.last_tool_events`, which this session
                // keeps alive until the next turn -- the same lifetime
                // `result_text` above relies on.
                .deferred_tool_use = deferredToolUseFrom(self.last_tool_events),
                .api_error_status = tr.api_error_status,
                .structured_output_json = "",
                .uuid = self.last_result_uuid,
            };
        }

        /// headless-sdk-16: a real, working "mid-session change" detector.
        /// Snapshots the published slash-command inventory at `cwd` right now
        /// -- the same list `system:init` carried, skills, custom commands and
        /// built-ins alike -- and compares it against the previous turn's; on an actual
        /// difference, emits `commands_changed` with the full new list
        /// (never a diff -- matches the reference's "clients should REPLACE
        /// their cached command list" contract) and writes it via `self.
        /// writeAll`. The very first observation only seeds the baseline: a
        /// brand-new session has no "previous" list to have changed from.
        /// Best-effort: any error here is swallowed rather than failing an
        /// otherwise-successful turn.
        fn maybeEmitCommandsChanged(self: *Self, cwd: []const u8, session_id: []const u8) void {
            const allocator = self.rc.allocator;
            // bench-r23: the SAME list `system:init` published, not the
            // skill-only snapshot this used to take. The documented contract
            // is "clients should REPLACE their cached command list", so a
            // delta that named only the skills would have a host throw away
            // every built-in and custom command it was handed at init.
            const fresh = snapshotPublishedCommandNames(allocator, cwd, self.rc.cfg.disable_slash_commands) catch return;

            if (self.has_command_baseline and !skillNameListsEqual(self.known_command_names, fresh)) {
                emit: {
                    const const_view = allocator.alloc([]const u8, fresh.len) catch break :emit;
                    defer allocator.free(const_view);
                    for (fresh, 0..) |n, i| const_view[i] = n;
                    const uuid = uuid_mod.allocV4(allocator) catch break :emit;
                    defer allocator.free(uuid);
                    const line = output.serializeCommandsChanged(allocator, const_view, session_id, uuid) catch break :emit;
                    defer allocator.free(line);
                    self.writeAll(line) catch {};
                }
            }

            freeOwnedStrings(allocator, self.known_command_names);
            self.known_command_names = fresh;
            self.has_command_baseline = true;
        }

        fn onControlRequest(ctx: *anyopaque, raw: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try self.handleControlRequest(raw);
        }

        fn onUpdateEnv(ctx: *anyopaque, raw: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            _ = structured_io.applyEnvUpdates(self.rc.allocator, raw, std_io.stderrWriter()) catch {};
        }

        /// Dispatch a host-originated control_request: initialize / the live
        /// control subtypes (interrupt / set_*) / unsupported -> error. The
        /// encoded control_response is written back to the host.
        fn handleControlRequest(self: *Self, raw: []const u8) !void {
            const allocator = self.rc.allocator;
            var decoded = control.decodeRequest(allocator, raw) catch {
                // A malformed control_request envelope: nothing to respond to
                // (no request_id), so drop it.
                return;
            };
            defer decoded.deinit();

            switch (decoded.request.subtype) {
                .initialize => {
                    // missed-183: previously every field was silently dropped
                    // (an empty applier with every callback null). Every
                    // field is now wired to something real: systemPrompt/
                    // appendSystemPrompt REPLACE/append the session's actual
                    // rendered system prompt starting next turn (via
                    // `rc.cfg.system_prompt_override`/`append_system_prompt`
                    // -- the exact fields the CLI's own --system-prompt/
                    // --append-system-prompt flags write); a structured-
                    // output schema override and the promptSuggestions
                    // toggle take full effect; registered agents/
                    // sdkMcpServers are parsed and stored (surfaced in the
                    // init line / inspectable) even though zcode has no live
                    // agent/SDK-MCP registry to fully wire them into yet.
                    const applier: control.InitializeApplier = .{
                        .ctx = @ptrCast(self),
                        .setSystemPromptFn = applierSetSystemPrompt,
                        .setAppendSystemPromptFn = applierSetAppendSystemPrompt,
                        .setJsonSchemaFn = applierSetJsonSchema,
                        .setPromptSuggestionsFn = applierSetPromptSuggestions,
                        .registerAgentsFn = applierRegisterAgents,
                        .registerSdkMcpServersFn = applierRegisterSdkMcpServers,
                    };
                    const resp = try structured_io.dispatchInitialize(
                        allocator,
                        raw,
                        &self.init_state,
                        applier,
                        .{ .pid = currentPid() },
                    );
                    defer allocator.free(resp);
                    try self.writeAll(resp);
                },
                .interrupt, .set_permission_mode, .set_model, .set_max_thinking_tokens => {
                    const runtime = try self.ensureRuntime();
                    const mutator = control.LiveControlMutator{
                        .ctx = @ptrCast(runtime),
                        .interruptFn = liveInterrupt,
                        .setPermissionModeFn = liveSetPermissionMode,
                        .setModelFn = liveSetModel,
                        .setMaxThinkingTokensFn = liveSetMaxThinkingTokens,
                    };
                    const resp = try control.dispatchLiveControl(allocator, decoded.request, mutator);
                    defer allocator.free(resp);
                    try self.writeAll(resp);
                },
                .mcp_status => {
                    // headless-sdk-11: report every configured MCP server's
                    // live connection status, plus (for visibility) any
                    // SDK-hosted server names an `initialize` control_request
                    // registered but zcode cannot actually connect to yet
                    // (missed-183 / headless-sdk-11's `mcp_message` gap).
                    const servers_json = try self.buildMcpServersJson();
                    defer allocator.free(servers_json);
                    const resp = try control.dispatchMcpStatus(allocator, decoded.request.request_id, servers_json);
                    defer allocator.free(resp);
                    try self.writeAll(resp);
                },
                .rewind_files => {
                    const resp = try self.handleRewindFiles(decoded.request.request_id, decoded.request.raw_request);
                    defer allocator.free(resp);
                    try self.writeAll(resp);
                },
                else => {
                    // can_use_tool / hook_callback / elicitation are CLI->host
                    // (we originate them); mcp_message is recognized but not
                    // yet wired (see ControlSubtype.mcp_message's doc
                    // comment); a host sending any of these to us, or a truly
                    // unsupported subtype, gets an error response.
                    const resp = try control.encodeErrorResponse(
                        allocator,
                        decoded.request.request_id,
                        "unsupported inbound control subtype",
                        &.{},
                    );
                    defer allocator.free(resp);
                    try self.writeAll(resp);
                },
            }
        }

        /// headless-sdk-11 (`rewind_files` control_request): "Rewinds file
        /// changes made since a specific user message." Resolves
        /// `user_message_id` to a history index two ways, in order:
        ///
        ///   1. `known_user_messages` -- the id the HOST itself assigned to
        ///      one of its own `user` stream-json lines (submitMessage
        ///      options.uuid / missed-186), the reference's actual intended
        ///      meaning of "a specific user message". This is the path a
        ///      real SDK host uses.
        ///   2. A direct match against `HistoryTurn.uuid`, zcode's own
        ///      internal per-turn id (the same one repl_commands.zig's
        ///      `/rewind` picker keys off) -- a fallback so the id zcode
        ///      itself would show a REPL user (or a test) also works.
        ///
        /// Either way, once resolved, this reuses the exact primitives the
        /// REPL's own code-restoring `/rewind` already calls
        /// (`AgentRuntime.restoreCheckpoint` / `History.truncateFrom`): a
        /// REAL file + conversation restore, not a stub. `dry_run` reports
        /// what would happen without mutating anything.
        ///
        /// Honest, documented scope limit (mirrors
        /// `handleRewindToHistoryIndexWithCode`'s own doc comment in
        /// repl_commands.zig): zcode's checkpoints are not indexed per-turn,
        /// so "rewind to THIS message" is approximated as "restore the most
        /// recent checkpoint, then truncate the conversation to this
        /// message" rather than a message-precise file diff. When no
        /// checkpoint exists at all, the working tree is left untouched and
        /// the response says so -- never a silent partial rewind.
        fn handleRewindFiles(self: *Self, request_id: []const u8, raw_request: []const u8) ![]u8 {
            const allocator = self.rc.allocator;
            const parsed = control.parseRewindFilesRequest(raw_request);
            const user_message_id = parsed.user_message_id orelse {
                return control.encodeErrorResponse(allocator, request_id, "rewind_files missing 'user_message_id'", &.{});
            };

            const runtime = try self.ensureRuntime();
            var target_index: ?usize = null;
            for (self.known_user_messages.items) |rec| {
                if (std.mem.eql(u8, rec.message_uuid, user_message_id) and rec.history_index < runtime.history.len()) {
                    target_index = rec.history_index;
                }
            }
            if (target_index == null) {
                for (runtime.history.view(), 0..) |turn, idx| {
                    if (turn.role == .user and std.mem.eql(u8, turn.uuid, user_message_id)) target_index = idx;
                }
            }
            const idx = target_index orelse {
                const msg = try std.fmt.allocPrint(allocator, "'{s}' is not a user message in this session", .{user_message_id});
                defer allocator.free(msg);
                return control.encodeErrorResponse(allocator, request_id, msg, &.{});
            };

            if (parsed.dry_run) {
                const dropped = runtime.history.len() - idx;
                const message = try std.fmt.allocPrint(
                    allocator,
                    "would rewind {d} history entr{s} and restore the most recent checkpoint (dry run; nothing changed)",
                    .{ dropped, if (dropped == 1) "y" else "ies" },
                );
                defer allocator.free(message);
                const body = try control.buildRewindFilesResponse(allocator, message, true);
                defer allocator.free(body);
                return control.encodeSuccessResponse(allocator, request_id, body);
            }

            const restore_msg = runtime.restoreCheckpoint(null) catch |err| switch (err) {
                error.CheckpointNotFound => {
                    runtime.history.truncateFrom(idx);
                    const message = try std.fmt.allocPrint(
                        allocator,
                        "no checkpoint found to restore code from; rewound the conversation only. Working tree is unchanged.",
                        .{},
                    );
                    defer allocator.free(message);
                    const body = try control.buildRewindFilesResponse(allocator, message, false);
                    defer allocator.free(body);
                    return control.encodeSuccessResponse(allocator, request_id, body);
                },
                else => return err,
            };
            defer allocator.free(restore_msg);

            const message = try std.fmt.allocPrint(
                allocator,
                "Files rewound to state at message {s}. {s}",
                .{ user_message_id, restore_msg },
            );
            defer allocator.free(message);
            const body = try control.buildRewindFilesResponse(allocator, message, false);
            defer allocator.free(body);
            return control.encodeSuccessResponse(allocator, request_id, body);
        }

        /// writeAll shim so the relay/control responses go out through the
        /// session writer regardless of its concrete type.
        fn writeAll(self: *Self, bytes: []const u8) !void {
            try self.writer.writeAll(bytes);
        }

        /// Build the `mcpServers` JSON array for an `mcp_status` response
        /// (headless-sdk-11): every configured server's real name + live
        /// connection status, followed by any SDK-hosted server names an
        /// `initialize` control_request registered (status "pending" -- zcode
        /// has no live connection to an SDK-hosted server; see
        /// `sdk_mcp_server_names`'s doc comment). Caller owns the returned
        /// slice.
        fn buildMcpServersJson(self: *Self) ![]u8 {
            const allocator = self.rc.allocator;
            const servers_result = self.rc.mcp.list() catch null;
            defer if (servers_result) |s| mcp_client.freeServers(allocator, s);
            const servers: []const mcp_client.Server = servers_result orelse &.{};

            var out = std_io.StringBuilder.init(allocator);
            defer out.deinit();
            const w = out.writer();
            try w.writeByte('[');
            var wrote = false;
            for (servers) |s| {
                if (wrote) try w.writeByte(',');
                wrote = true;
                const status = mcpServerStatus(self.rc.mcp, allocator, s.name);
                try w.print("{{\"name\":{f},\"status\":{f}}}", .{ std.json.fmt(s.name, .{}), std.json.fmt(status, .{}) });
            }
            for (self.sdk_mcp_server_names) |name| {
                if (wrote) try w.writeByte(',');
                wrote = true;
                try w.print("{{\"name\":{f},\"status\":\"pending\"}}", .{std.json.fmt(name, .{})});
            }
            try w.writeByte(']');
            return out.toOwnedSlice();
        }

        // --- missed-183: InitializeApplier callbacks ------------------------

        /// `initialize.systemPrompt` -> REPLACES the session's entire
        /// rendered system prompt. Writes `rc.cfg.system_prompt_override`,
        /// the EXACT field `--system-prompt` already writes
        /// (main.zig's applyCliFlagCarrierFields) and the EXACT field
        /// `prompt_engine.build()` already reads fresh on every turn
        /// (`if (env.system_prompt_override.len > 0) return dupe(...)`) --
        /// so this takes effect starting with the session's NEXT turn, no
        /// new prompt-composition plumbing required. This is the real fix
        /// for the previously-100%-unwired half of missed-183: an SDK host's
        /// `initialize.systemPrompt` now genuinely changes the session that
        /// follows, not just a success control_response with zero effect.
        fn applierSetSystemPrompt(ctx: *anyopaque, prompt: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try config_mod.Config.setOwnedString(self.rc.cfg, self.rc.allocator, &self.rc.cfg.system_prompt_override, prompt);
        }

        /// `initialize.appendSystemPrompt` -> appended AFTER the composed
        /// system prompt. Writes `rc.cfg.append_system_prompt`, the EXACT
        /// field `--append-system-prompt` already writes
        /// (core/config_parse.zig) and the EXACT field
        /// core/prompt_helpers.zig's dynamic section renderer already reads
        /// fresh on every turn -- same "late injection, no new plumbing"
        /// story as `applierSetSystemPrompt` above.
        fn applierSetAppendSystemPrompt(ctx: *anyopaque, prompt: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try config_mod.Config.setOwnedString(self.rc.cfg, self.rc.allocator, &self.rc.cfg.append_system_prompt, prompt);
        }

        /// `initialize.jsonSchema` -> the live structured-output schema
        /// override. Applied to the runtime immediately when it already
        /// exists; otherwise staged on `self.sdk_json_schema` for
        /// `ensureRuntime` to apply once the runtime is built.
        fn applierSetJsonSchema(ctx: *anyopaque, schema_json: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const allocator = self.rc.allocator;
            const dup = try allocator.dupe(u8, schema_json);
            errdefer allocator.free(dup);
            if (self.sdk_json_schema) |old| allocator.free(old);
            self.sdk_json_schema = dup;
            if (self.runtime) |runtime| {
                const dup2 = try allocator.dupe(u8, schema_json);
                if (runtime.pending_response_schema) |old2| allocator.free(old2);
                runtime.pending_response_schema = dup2;
            }
        }

        /// `initialize.promptSuggestions` -> stores the toggle, consumed by
        /// `onUser`'s per-turn prompt_suggestion emission alongside the
        /// `--prompt-suggestions` CLI flag (headless-sdk-15) -- either
        /// source enables it.
        fn applierSetPromptSuggestions(ctx: *anyopaque, enabled: bool) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.sdk_prompt_suggestions_enabled = enabled;
        }

        /// `initialize.agents` -> parse the JSON object's top-level keys
        /// (agent type names) and store them, surfaced in the init line's
        /// `agents` array. zcode has no live SDK-agent registry to fully
        /// register these into (that lives in core/agents.zig, outside this
        /// package), so this is deliberately scoped to visibility rather than
        /// full functional registration -- still a real improvement over the
        /// previous total silent drop.
        fn applierRegisterAgents(ctx: *anyopaque, agents_json: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const allocator = self.rc.allocator;
            var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, agents_json, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            var names: std.ArrayList([]u8) = .empty;
            errdefer {
                for (names.items) |n| allocator.free(n);
                names.deinit(allocator);
            }
            var it = parsed.value.object.iterator();
            while (it.next()) |entry| {
                try names.append(allocator, try allocator.dupe(u8, entry.key_ptr.*));
            }
            freeOwnedStrings(allocator, self.sdk_agent_names);
            self.sdk_agent_names = try names.toOwnedSlice(allocator);
        }

        /// `initialize.sdkMcpServers` -> parse the JSON array of server names
        /// and store them. zcode has no "SDK-hosted MCP server" concept
        /// (headless-sdk-11 leaves `mcp_message` unimplemented for the same
        /// reason), so these are stored for visibility only, not connected.
        fn applierRegisterSdkMcpServers(ctx: *anyopaque, servers_json: []const u8) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const allocator = self.rc.allocator;
            var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, servers_json, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .array) return;
            var names: std.ArrayList([]u8) = .empty;
            errdefer {
                for (names.items) |n| allocator.free(n);
                names.deinit(allocator);
            }
            for (parsed.value.array.items) |item| {
                if (item != .string) continue;
                try names.append(allocator, try allocator.dupe(u8, item.string));
            }
            freeOwnedStrings(allocator, self.sdk_mcp_server_names);
            self.sdk_mcp_server_names = try names.toOwnedSlice(allocator);
        }
    };
}

// --- live-control mutator adapters (AgentRuntime-backed) --------------------

fn liveInterrupt(ctx: *anyopaque) anyerror!void {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    runtime.requestInterrupt();
}

fn liveSetPermissionMode(ctx: *anyopaque, mode: []const u8) anyerror!void {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    try runtime.setApprovalMode(mode);
}

fn liveSetModel(ctx: *anyopaque, model: []const u8) anyerror!void {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    try runtime.setActiveModel(model);
}

fn liveSetMaxThinkingTokens(ctx: *anyopaque, tokens: ?u64) anyerror!void {
    const runtime: *AgentRuntime = @ptrCast(@alignCast(ctx));
    runtime.setReasoningTokens(tokens);
}

// --- control_response helpers (used by the relay block-read) ----------------

/// Process pid for the initialize response (portable across linux/darwin).
fn currentPid() i64 {
    return switch (@import("builtin").os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

fn genRequestId(allocator: std.mem.Allocator) ![]u8 {
    const rng = @import("../core/rng.zig");
    const raw = try rng.hexId(allocator, 16);
    defer allocator.free(raw);
    return std.fmt.allocPrint(allocator, "cli-{s}", .{raw});
}

fn isControlResponse(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "\"type\":\"control_response\"") != null;
}

fn isControlRequest(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "\"type\":\"control_request\"") != null;
}

/// True when a control_response line's `response.request_id` equals `req_id`.
/// Uses a parse to be robust against whitespace.
fn matchesRequestId(line: []const u8, req_id: []const u8) bool {
    const gpa = rt.gpa;
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, gpa, line, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const resp = parsed.value.object.get("response") orelse return false;
    if (resp != .object) return false;
    const id = resp.object.get("request_id") orelse return false;
    if (id != .string) return false;
    return std.mem.eql(u8, id.string, req_id);
}

/// Map a control_response to an ApprovalResponse. The reference can_use_tool
/// response body is `{behavior:"allow"|"deny", ...}` or carries an `allow` flag;
/// we accept either an explicit `behavior`/`decision` of "allow"/"approve" or a
/// success subtype with a truthy allow, defaulting to deny (fail safe).
fn decisionFromResponse(line: []const u8) types.ApprovalResponse {
    const gpa = rt.gpa;
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, gpa, line, .{}) catch return .deny;
    defer parsed.deinit();
    if (parsed.value != .object) return .deny;
    const resp = parsed.value.object.get("response") orelse return .deny;
    if (resp != .object) return .deny;

    // An error subtype is a deny.
    if (resp.object.get("subtype")) |st| {
        if (st == .string and std.mem.eql(u8, st.string, "error")) return .deny;
    }

    // The decision rides in the inner `response` body.
    const body = resp.object.get("response") orelse return .deny;
    if (body != .object) return .deny;
    if (allowFromBody(&body.object)) return .approve;
    return .deny;
}

fn allowFromBody(body: *const std.json.ObjectMap) bool {
    if (body.get("behavior")) |b| {
        if (b == .string) {
            if (std.ascii.eqlIgnoreCase(b.string, "allow")) return true;
            if (std.ascii.eqlIgnoreCase(b.string, "approve")) return true;
        }
    }
    if (body.get("decision")) |d| {
        if (d == .string) {
            if (std.ascii.eqlIgnoreCase(d.string, "allow")) return true;
            if (std.ascii.eqlIgnoreCase(d.string, "approve")) return true;
        }
    }
    if (body.get("allow")) |a| {
        if (a == .bool and a.bool) return true;
    }
    return false;
}

const testing = std.testing;

test "resolve: defaults to text/text and parses the formats" {
    const t0 = try resolve(null, null);
    try testing.expectEqual(output.OutputFormat.text, t0.output_format);
    try testing.expectEqual(structured_io.InputFormat.text, t0.input_format);
    try testing.expect(!isSdkShaped(t0));

    const t1 = try resolve("json", null);
    try testing.expectEqual(output.OutputFormat.json, t1.output_format);
    try testing.expect(isSdkShaped(t1));

    const t2 = try resolve("stream-json", "stream-json");
    try testing.expectEqual(output.OutputFormat.stream_json, t2.output_format);
    try testing.expectEqual(structured_io.InputFormat.stream_json, t2.input_format);
    try testing.expect(isSdkShaped(t2));
}

test "decisionFromResponse: allow behavior -> approve, deny / error / missing -> deny" {
    // Allow behavior in the inner response body.
    try testing.expectEqual(
        types.ApprovalResponse.approve,
        decisionFromResponse("{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"r1\",\"response\":{\"behavior\":\"allow\"}}}"),
    );
    // Explicit deny behavior.
    try testing.expectEqual(
        types.ApprovalResponse.deny,
        decisionFromResponse("{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"r1\",\"response\":{\"behavior\":\"deny\"}}}"),
    );
    // An error subtype is a deny.
    try testing.expectEqual(
        types.ApprovalResponse.deny,
        decisionFromResponse("{\"type\":\"control_response\",\"response\":{\"subtype\":\"error\",\"request_id\":\"r1\",\"error\":\"nope\"}}"),
    );
    // A missing body is a deny (fail safe).
    try testing.expectEqual(
        types.ApprovalResponse.deny,
        decisionFromResponse("{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"r1\"}}"),
    );
    // An `allow: true` flag also approves.
    try testing.expectEqual(
        types.ApprovalResponse.approve,
        decisionFromResponse("{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"r1\",\"response\":{\"allow\":true}}}"),
    );
}

test "matchesRequestId: matches the response.request_id only" {
    const line = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"cli-abc\"}}";
    try testing.expect(matchesRequestId(line, "cli-abc"));
    try testing.expect(!matchesRequestId(line, "cli-xyz"));
}

// --- LIVE integration tests (mock provider, in-memory host pipes) -----------

const config_test = config_mod;
const test_helpers = @import("../core/test_helpers.zig");

/// Minimal mock-provider scaffolding for the live headless tests. Mirrors the
/// HeadlessCapsHarness in session_mgmt.zig: builds config/policy/audit/store/mcp
/// under a tmp root and points config at the deterministic `mock` provider so a
/// turn runs offline.
const LiveHarness = struct {
    cfg: config_mod.Config,
    policy: policy_mod.Policy,
    audit: logger_mod.AuditLogger,
    store: session_store.Store,
    mcp: mcp_client.Client,
    cwd: []u8,
    logs_dir: []u8,
    sessions_dir: []u8,
    registry_path: []u8,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator, root: []const u8) !*LiveHarness {
        const self = try allocator.create(LiveHarness);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.cwd = try allocator.dupe(u8, root);
        errdefer allocator.free(self.cwd);
        self.logs_dir = try std.fs.path.join(allocator, &.{ root, "logs" });
        errdefer allocator.free(self.logs_dir);
        self.sessions_dir = try std.fs.path.join(allocator, &.{ root, "sessions" });
        errdefer allocator.free(self.sessions_dir);
        self.registry_path = try std.fs.path.join(allocator, &.{ root, "mcp", "registry.json" });
        errdefer allocator.free(self.registry_path);

        self.cfg = try config_mod.Config.init(allocator);
        errdefer self.cfg.deinit(allocator);
        const reassigned_1 = try allocator.dupe(u8, "mock");
        allocator.free(self.cfg.default_provider);
        self.cfg.default_provider = reassigned_1;
        const reassigned_2 = try allocator.dupe(u8, "mock-agent");
        allocator.free(self.cfg.default_model);
        self.cfg.default_model = reassigned_2;

        self.policy = try policy_mod.Policy.init(allocator);
        errdefer self.policy.deinit();
        self.audit = try logger_mod.AuditLogger.init(allocator, self.logs_dir);
        errdefer self.audit.deinit();
        self.store = try session_store.Store.init(allocator, self.sessions_dir, false);
        errdefer self.store.deinit();
        self.mcp = try mcp_client.Client.init(allocator, self.registry_path);
        errdefer self.mcp.deinit();
        return self;
    }

    fn deinit(self: *LiveHarness) void {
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

    fn runContext(self: *LiveHarness) RunContext {
        return .{
            .allocator = self.allocator,
            .cwd = self.cwd,
            .cfg = &self.cfg,
            .policy = &self.policy,
            .audit = &self.audit,
            .store = &self.store,
            .mcp = &self.mcp,
            .browser = null,
            .auto_approve_high = false,
            .strict = false,
            .yolo_mode = false,
            .initial_agent = null,
            .caps = .{},
        };
    }
};

/// A scripted SDK host that pairs a reader and a writer for the stream-json
/// session. The writer records every line the CLI emits. The reader serves
/// queued user/control lines; when the CLI emits a `can_use_tool`
/// control_request and the reader is asked for the next line, it answers with a
/// matching `control_response` carrying the configured decision -- modeling a
/// real host that reads the request, extracts the request_id, and replies.
const ScriptedHost = struct {
    allocator: std.mem.Allocator,
    /// Lines the host feeds the CLI before/around the turn (e.g. the user msg).
    queued: std.ArrayList([]const u8),
    queued_idx: usize = 0,
    /// Everything the CLI wrote, joined.
    out: std.ArrayList(u8),
    /// The decision the host returns for each can_use_tool request.
    decision: []const u8 = "allow",
    /// How many can_use_tool requests the host answered (for assertions).
    answered: usize = 0,

    fn init(allocator: std.mem.Allocator) ScriptedHost {
        return .{
            .allocator = allocator,
            .queued = .empty,
            .out = .empty,
        };
    }

    fn deinit(self: *ScriptedHost) void {
        self.queued.deinit(self.allocator);
        self.out.deinit(self.allocator);
    }

    fn queue(self: *ScriptedHost, line: []const u8) !void {
        try self.queued.append(self.allocator, line);
    }

    // Reader contract: readUntilDelimiterOrEofAlloc(allocator, '\n', max). The
    // explicit error set includes StreamTooLong so the inferred set matches the
    // dispatch loop's switch (the test reader never actually overflows).
    pub fn readUntilDelimiterOrEofAlloc(self: *ScriptedHost, allocator: std.mem.Allocator, delim: u8, max: usize) (std.mem.Allocator.Error || error{StreamTooLong})!?[]u8 {
        _ = delim;
        _ = max;
        // 1. Serve any still-queued scripted line.
        if (self.queued_idx < self.queued.items.len) {
            const line = self.queued.items[self.queued_idx];
            self.queued_idx += 1;
            return try allocator.dupe(u8, line);
        }
        // 2. If the CLI has emitted an unanswered can_use_tool control_request,
        //    answer it with a matching control_response. We scan our captured
        //    output for the last control_request request_id we have not yet
        //    answered.
        if (try self.pendingCanUseToolResponse(allocator)) |resp| return resp;
        // 3. Nothing left: EOF (ends the dispatch loop / fails a pending relay).
        return null;
    }

    /// Build a control_response for the most recent un-answered can_use_tool
    /// request found in the captured output, or null when there is none.
    fn pendingCanUseToolResponse(self: *ScriptedHost, allocator: std.mem.Allocator) !?[]u8 {
        // Find control_request lines in the output; answer the (answered+1)-th.
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, self.out.items, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"type\":\"control_request\"") == null) continue;
            if (std.mem.indexOf(u8, line, "\"can_use_tool\"") == null) continue;
            count += 1;
            if (count <= self.answered) continue;
            // This is the next request to answer; extract its request_id.
            const id = extractRequestId(line) orelse continue;
            self.answered += 1;
            return try std.fmt.allocPrint(
                allocator,
                "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id\":\"{s}\",\"response\":{{\"behavior\":\"{s}\"}}}}}}",
                .{ id, self.decision },
            );
        }
        return null;
    }

    // Writer contract: writeAll([]const u8).
    pub fn writeAll(self: *ScriptedHost, bytes: []const u8) !void {
        try self.out.appendSlice(self.allocator, bytes);
    }
};

/// Extract the top-level `request_id` from a control_request line.
fn extractRequestId(line: []const u8) ?[]const u8 {
    const key = "\"request_id\":\"";
    const at = std.mem.indexOf(u8, line, key) orelse return null;
    const start = at + key.len;
    const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse return null;
    return line[start..end];
}

test "extractRequestId pulls the request_id out of a control_request line" {
    const line = "{\"type\":\"control_request\",\"request_id\":\"cli-deadbeef\",\"request\":{\"subtype\":\"can_use_tool\"}}";
    try testing.expectEqualStrings("cli-deadbeef", extractRequestId(line).?);
}

test "headless-sdk-14: isAgentToolName recognizes the reference name and its dispatch-only legacy synonyms" {
    try testing.expect(isAgentToolName("Agent"));
    try testing.expect(isAgentToolName("AgentRun"));
    try testing.expect(isAgentToolName("agent_run"));
    try testing.expect(!isAgentToolName("Task"));
    try testing.expect(!isAgentToolName("Bash"));
}

test "headless-sdk-14: extractJsonStringField pulls a string field or null" {
    const alloc = testing.allocator;
    {
        const got = try extractJsonStringField(alloc, "{\"prompt\":\"investigate the bug\",\"subagent_type\":\"explore\"}", "prompt");
        defer if (got) |g| alloc.free(g);
        try testing.expectEqualStrings("investigate the bug", got.?);
    }
    // Missing field -> null.
    try testing.expect((try extractJsonStringField(alloc, "{\"subagent_type\":\"explore\"}", "prompt")) == null);
    // Not a string -> null (never coerces a non-string into forwarded text).
    try testing.expect((try extractJsonStringField(alloc, "{\"prompt\":5}", "prompt")) == null);
    // Unparseable JSON -> null, not an error.
    try testing.expect((try extractJsonStringField(alloc, "not json", "prompt")) == null);
}

test "headless-sdk-14: extractSubagentFinalText recovers the text after spawnChildAgent's marker, or null" {
    try testing.expectEqualStrings(
        "found the race condition in auth.zig:42",
        extractSubagentFinalText("subagent_rounds=3\n---\nfound the race condition in auth.zig:42").?,
    );
    // A background spawn's status message has no marker -> not forwarded.
    try testing.expect(extractSubagentFinalText("Agent spawned in background.\nbackground_agent_id=task-1") == null);
    // Some other tool's plain output has no marker either.
    try testing.expect(extractSubagentFinalText("edit ok: 1 replacement") == null);
}

/// Test-only ToolEvent builder: dupes each field so it's freed the same way
/// `buildToolEvents` output is (via `ToolEvent.deinit`), rather than fighting
/// `[]u8`-vs-string-literal mutability in every test fixture.
fn testToolEvent(alloc: std.mem.Allocator, tool_use_id: []const u8, name: []const u8, input_json: []const u8, output_text: []const u8) !ToolEvent {
    return .{
        .tool_use_id = try alloc.dupe(u8, tool_use_id),
        .name = try alloc.dupe(u8, name),
        .input_json = try alloc.dupe(u8, input_json),
        .output_text = try alloc.dupe(u8, output_text),
        .denied = false,
        .is_error = false,
        .usage = null,
        .message_id = &.{},
    };
}

test "buildToolEvents: each event carries its requesting response's own usage" {
    const alloc = testing.allocator;

    // Two calls from response #1, one from response #3. Only the per-response
    // snapshot is on the trace -- there is no running total here, by design.
    var traces = [_]agent_runtime.ToolTrace{
        .{
            .name = try alloc.dupe(u8, "Bash"),
            .args = try alloc.dupe(u8, "command=echo a"),
            .risk = .LOW,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "a"),
            .request_usage = .{ .input_tokens = 1201, .output_tokens = 17, .cache_creation_input_tokens = 64, .response_index = 1 },
        },
        .{
            .name = try alloc.dupe(u8, "Read"),
            .args = try alloc.dupe(u8, "path=x"),
            .risk = .LOW,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "x"),
            .request_usage = .{ .input_tokens = 1201, .output_tokens = 17, .cache_creation_input_tokens = 64, .response_index = 1 },
        },
        .{
            .name = try alloc.dupe(u8, "Bash"),
            .args = try alloc.dupe(u8, "command=echo b"),
            .risk = .LOW,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "b"),
            .request_usage = .{ .input_tokens = 1450, .cache_read_input_tokens = 1265, .response_index = 3 },
        },
        // A call no model response asked for (the bare-shell direct dispatch).
        .{
            .name = try alloc.dupe(u8, "Bash"),
            .args = try alloc.dupe(u8, "command=echo c"),
            .risk = .LOW,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "c"),
        },
    };
    defer for (&traces) |*t| t.deinit(alloc);

    const events = try buildToolEvents(alloc, "sess-7", &traces);
    defer freeToolEvents(alloc, events);
    try testing.expectEqual(@as(usize, 4), events.len);

    try testing.expectEqual(@as(usize, 1201), events[0].usage.?.input_tokens);
    try testing.expectEqual(@as(usize, 64), events[0].usage.?.cache_creation_input_tokens);
    try testing.expectEqual(@as(usize, 1450), events[2].usage.?.input_tokens);
    try testing.expectEqual(@as(usize, 1265), events[2].usage.?.cache_read_input_tokens);

    // The two events from one response share an id, so a host summing per-step
    // usage can count that step once; the third response's id differs.
    try testing.expectEqualStrings("msg_sess-7_1", events[0].message_id);
    try testing.expectEqualStrings("msg_sess-7_1", events[1].message_id);
    try testing.expectEqualStrings("msg_sess-7_3", events[2].message_id);

    // No response behind the call -> no usage block and no id, rather than a
    // zeroed block claiming a step that never happened.
    try testing.expect(events[3].usage == null);
    try testing.expectEqual(@as(usize, 0), events[3].message_id.len);
}

test "bench-r14 headless-contract: buildToolEvents reports a ran-and-failed call as is_error, exactly as the wire result does" {
    const alloc = testing.allocator;

    // The fault: `is_error` was hand-rolled here as `denied or !executed or
    // tool_error`, which is `agent_tools.traceIsError` with three of its arms
    // missing. Every trace below is one of those arms -- each EXECUTED, each
    // APPROVED, each with `tool_error` false -- so the old predicate called
    // all four of them successes while the model-facing `tool_result` for the
    // same call said `is_error: true`. Measured on a kept sandbox: all nine
    // tool_result blocks of `add-cli-flag-and-test` carried
    // `"is_error":false`, two of them answering `edit failed: file ... has
    // not been read yet in this session.`
    var traces = [_]agent_runtime.ToolTrace{
        // Ran and reported its own failure: the common case, and the one a
        // stream-json consumer most needs to see.
        .{
            .name = try alloc.dupe(u8, "Edit"),
            .args = try alloc.dupe(u8, "file_path=/w/greet.py"),
            .risk = .MEDIUM,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "edit failed: file '/w/greet.py' has not been read yet in this session. Call Read('/w/greet.py') first."),
        },
        // A built-in tool's own error channel: the leading marker line.
        .{
            .name = try alloc.dupe(u8, "Grep"),
            .args = try alloc.dupe(u8, "pattern=[unclosed"),
            .risk = .LOW,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "[tool_error=true]\nregex parse error: unclosed character class"),
        },
        // A read-only tool that refused its target: waved through by
        // toolActionSucceeded, caught by the failure-marker prefix.
        .{
            .name = try alloc.dupe(u8, "Read"),
            .args = try alloc.dupe(u8, "file_path=/w/missing.py"),
            .risk = .LOW,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "error: '/w/missing.py' does not exist."),
        },
        // The control: a successful Edit stays false, so this is not a test
        // that would pass by flagging everything.
        .{
            .name = try alloc.dupe(u8, "Edit"),
            .args = try alloc.dupe(u8, "file_path=/w/ok.py"),
            .risk = .MEDIUM,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "edit ok: /w/ok.py (1 replacement)"),
        },
        // And finding nothing is not failing: the call did what it was asked.
        .{
            .name = try alloc.dupe(u8, "Grep"),
            .args = try alloc.dupe(u8, "pattern=nope"),
            .risk = .LOW,
            .approval_state = .auto_approved,
            .executed = true,
            .duration_ms = 1,
            .output = try alloc.dupe(u8, "No matches found"),
        },
    };
    defer for (&traces) |*t| t.deinit(alloc);

    const events = try buildToolEvents(alloc, "sess-r14", &traces);
    defer freeToolEvents(alloc, events);
    try testing.expectEqual(@as(usize, 5), events.len);

    // The flag the SDK stream publishes IS the flag the wire result carries:
    // one predicate, asserted against it trace by trace rather than against a
    // hard-coded list, so a later arm of `traceIsError` cannot drift back out
    // of the SDK contract.
    for (events, &traces) |ev, *t| {
        try testing.expectEqual(agent_tools.traceIsError(t.*), ev.is_error);
    }
    try testing.expect(events[0].is_error);
    try testing.expect(events[1].is_error);
    try testing.expect(events[2].is_error);
    try testing.expect(!events[3].is_error);
    try testing.expect(!events[4].is_error);

    // `denied` is a narrower fact and must NOT widen with `is_error`: none of
    // these was refused by a permission gate.
    for (events) |ev| try testing.expect(!ev.denied);
}

test "headless-sdk-14: maybeForwardSubagentText emits user+assistant lines tagged with parent_tool_use_id for an Agent call" {
    const alloc = testing.allocator;
    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var ev = try testToolEvent(alloc, "toolu_sess_0", "Agent", "{\"prompt\":\"investigate the auth bug\",\"subagent_type\":\"explore\"}", "subagent_rounds=1\n---\nfound it: race condition in auth.zig:42");
    defer ev.deinit(alloc);
    try maybeForwardSubagentText(alloc, Sink{ .sb = &buf }, "sess-9", true, ev);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
    const user_line = lines.next().?;
    const assistant_line = lines.next().?;
    try testing.expect(lines.next() == null);

    var up = try rt.json_safe.parseFromSlice(std.json.Value, alloc, user_line, .{});
    defer up.deinit();
    try testing.expectEqualStrings("user", up.value.object.get("type").?.string);
    try testing.expectEqualStrings("toolu_sess_0", up.value.object.get("parent_tool_use_id").?.string);
    try testing.expectEqualStrings("investigate the auth bug", up.value.object.get("message").?.object.get("content").?.array.items[0].object.get("text").?.string);

    var ap = try rt.json_safe.parseFromSlice(std.json.Value, alloc, assistant_line, .{});
    defer ap.deinit();
    try testing.expectEqualStrings("assistant", ap.value.object.get("type").?.string);
    try testing.expectEqualStrings("toolu_sess_0", ap.value.object.get("parent_tool_use_id").?.string);
    try testing.expectEqualStrings("found it: race condition in auth.zig:42", ap.value.object.get("message").?.object.get("content").?.array.items[0].object.get("text").?.string);
}

test "headless-sdk-14: maybeForwardSubagentText is a no-op when disabled, for a non-Agent tool, or with no matching shape" {
    const alloc = testing.allocator;
    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var agent_ev = try testToolEvent(alloc, "toolu_1", "Agent", "{\"prompt\":\"x\"}", "subagent_rounds=1\n---\nx done");
    defer agent_ev.deinit(alloc);
    // Flag off -> nothing emitted even for a real Agent call.
    try maybeForwardSubagentText(alloc, Sink{ .sb = &buf }, "sess", false, agent_ev);
    try testing.expectEqual(@as(usize, 0), buf.items().len);

    // A non-Agent tool -> nothing emitted even with the flag on.
    var bash_ev = try testToolEvent(alloc, "toolu_2", "Bash", "{\"command\":\"ls\"}", "file1\nfile2");
    defer bash_ev.deinit(alloc);
    try maybeForwardSubagentText(alloc, Sink{ .sb = &buf }, "sess", true, bash_ev);
    try testing.expectEqual(@as(usize, 0), buf.items().len);

    // A background-spawned Agent call (no "---\n" marker yet, no synchronous
    // final text) -> the prompt is still forwarded, but no fabricated
    // assistant line for text that doesn't exist yet.
    var bg_ev = try testToolEvent(alloc, "toolu_3", "Agent", "{\"prompt\":\"do it in the background\",\"run_in_background\":true}", "Agent spawned in background.\nbackground_agent_id=task-1");
    defer bg_ev.deinit(alloc);
    try maybeForwardSubagentText(alloc, Sink{ .sb = &buf }, "sess", true, bg_ev);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
    const only_line = lines.next().?;
    try testing.expect(lines.next() == null);
    try testing.expect(std.mem.indexOf(u8, only_line, "\"type\":\"user\"") != null);
}

test "LIVE: --output-format json emits a single parseable SDK result (not the legacy blob)" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    _ = try runOutput(h.runContext(), .json, "hello", Sink{ .sb = &buf });

    // Exactly one NDJSON line, a parseable result object with type:"result".
    const trimmed = std.mem.trim(u8, buf.items(), " \t\r\n");
    try testing.expect(std.mem.indexOfScalar(u8, trimmed, '\n') == null);
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, trimmed, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("result", obj.get("type").?.string);
    try testing.expectEqualStrings("success", obj.get("subtype").?.string);
    try testing.expect(obj.get("num_turns") != null);
    try testing.expect(obj.get("session_id") != null);
    try testing.expect(obj.get("usage").?.object.get("input_tokens") != null);
    // It is NOT the legacy encodeExecJson blob (which has no "type" key).
    try testing.expect(obj.get("type") != null);
}

test "cli-headless-08: structured_output carries the model's payload, never the caller's schema" {
    const alloc = testing.allocator;
    const schema = "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"string\"}},\"required\":[\"n\"]}";

    // No schema requested -> no structured_output field at all.
    try testing.expectEqualStrings("", try structuredOutputFor(alloc, null, "{\"n\":\"x\"}"));

    // The regression: the schema itself used to be reported as the output.
    const out = try structuredOutputFor(alloc, schema, "{\"n\":\"forty-two\"}");
    defer alloc.free(out);
    try testing.expectEqualStrings("{\"n\":\"forty-two\"}", out);
    try testing.expect(!std.mem.eql(u8, schema, out));

    // A failed/aborted turn's human-readable text is NOT structured output,
    // and nothing is invented to fill the field.
    try testing.expectEqualStrings("", try structuredOutputFor(alloc, schema, "Model error: MissingApiKey (provider=anthropic)"));
    try testing.expectEqualStrings("", try structuredOutputFor(alloc, schema, ""));
    // Nor is text that merely starts like JSON but does not parse.
    try testing.expectEqualStrings("", try structuredOutputFor(alloc, schema, "{\"n\": truncated"));

    // A top-level array payload is still structured output.
    const arr = try structuredOutputFor(alloc, schema, " [1,2,3] ");
    defer alloc.free(arr);
    try testing.expectEqualStrings("[1,2,3]", arr);
}

test "bench-r21: a tool_deferred turn reports success, tool_deferred, and the pending call" {
    // The documented envelope: "The turn ends with a result carrying
    // `stop_reason: "tool_deferred"`" -- a clean end, not a failure.
    const mapped = mapTerminalReason(.tool_deferred);
    try testing.expectEqual(output.ResultSubtype.success, mapped.subtype);
    try testing.expect(!mapped.subtype.isError());
    try testing.expectEqualStrings("tool_deferred", mapped.stop_reason);
    // The success arm has no `errors` field, so nothing is claimed there.
    try testing.expectEqual(@as(usize, 0), terminalReasonErrors(.tool_deferred).len);

    // A deferral is still a STOP, so it outranks `.completed` in either
    // direction when a run took two turns -- otherwise the envelope would
    // carry `deferred_tool_use` next to `stop_reason: "end_turn"`.
    try testing.expectEqual(
        agent_runtime.TerminalReason.tool_deferred,
        worstTerminalReason(.tool_deferred, .completed),
    );
    try testing.expectEqual(
        agent_runtime.TerminalReason.tool_deferred,
        worstTerminalReason(.completed, .tool_deferred),
    );
    // ...but a real failure still outranks it: `deny > defer`.
    try testing.expectEqual(
        agent_runtime.TerminalReason.api_error,
        worstTerminalReason(.tool_deferred, .api_error),
    );

    // The pending call is read off the turn's own tool events, so the id,
    // name and input are the ones the `tool_use` event already carried.
    const alloc = testing.allocator;
    var plain = try testToolEvent(alloc, "toolu_a", "Read", "{\"path\":\"a\"}", "ok");
    defer plain.deinit(alloc);
    var pending = try testToolEvent(alloc, "toolu_defer_1", "Bash", "{\"command\":\"mkdir deferred\"}", "Deferred");
    defer pending.deinit(alloc);
    pending.deferred = true;

    try testing.expect(deferredToolUseFrom(&.{plain}) == null);
    const found = deferredToolUseFrom(&.{ plain, pending }).?;
    try testing.expectEqualStrings("toolu_defer_1", found.id);
    try testing.expectEqualStrings("Bash", found.name);
    try testing.expectEqualStrings("{\"command\":\"mkdir deferred\"}", found.input_json);
}

test "cli-headless-01: mapTerminalReason gives every non-completed terminal reason an error subtype" {
    try testing.expectEqual(output.ResultSubtype.success, mapTerminalReason(.completed).subtype);
    try testing.expect(!mapTerminalReason(.completed).subtype.isError());
    // Every other way a turn can end means it did NOT produce an answer.
    inline for (.{
        agent_runtime.TerminalReason.max_turns,
        .max_budget_usd,
        .max_structured_output_retries,
        .aborted,
        .api_error,
    }) |reason| {
        try testing.expect(mapTerminalReason(reason).subtype.isError());
        try testing.expect(mapTerminalReason(reason).stop_reason.len > 0);
    }
    try testing.expectEqual(output.ResultSubtype.error_during_execution, mapTerminalReason(.api_error).subtype);
    try testing.expectEqual(output.ResultSubtype.error_max_turns, mapTerminalReason(.max_turns).subtype);
    try testing.expectEqual(
        output.ResultSubtype.error_max_structured_output_retries,
        mapTerminalReason(.max_structured_output_retries).subtype,
    );
}

test "terminalReasonAgreesWithSdkMapping: the agent loop's own failure predicate matches this module's" {
    // `agent_runtime.terminalReasonIsFailure` exists because the agent loop
    // cannot import this module, and the loop uses it to decide whether a
    // failed turn may start the documented background follow-up turn. If the
    // two ever disagree, a reason that exits non-zero here would buy an extra
    // turn there (or the reverse), so they are pinned to each other.
    inline for (@typeInfo(agent_runtime.TerminalReason).@"enum".field_values) |value| {
        const reason: agent_runtime.TerminalReason = @fromBackingInt(@intCast(value));
        try testing.expectEqual(
            mapTerminalReason(reason).subtype.isError(),
            agent_runtime.terminalReasonIsFailure(reason),
        );
    }
}

test "bench-r20 fix-up: combineTurns fails closed on the reason and never discards a good answer" {
    const traces: []agent_runtime.ToolTrace = &.{};
    var first: agent_runtime.TurnResult = .{
        .final_text = @constCast("the answer the user asked for"),
        .tool_traces = traces,
        .rounds = 3,
        .compaction_applied = false,
        .strict_violation = false,
        .preprocessor_summary = @constCast(""),
        .terminal_reason = .completed,
    };

    // One turn: reported verbatim, and nothing is a "prior" result.
    {
        const c = combineTurns(&first, null);
        try testing.expectEqualStrings("the answer the user asked for", c.final_text);
        try testing.expectEqual(agent_runtime.TerminalReason.completed, c.terminal_reason);
        try testing.expectEqual(@as(usize, 3), c.rounds);
        try testing.expect(!c.reports_prior_result);
    }

    // The documented case: the follow-up turn answered, so IT is the run's
    // answer and the first turn's result is a prior result the text drivers
    // still have to print. Rounds are the pair's.
    {
        var follow_up = first;
        follow_up.final_text = @constCast("the build finished and the tests passed");
        follow_up.rounds = 2;
        const c = combineTurns(&first, &follow_up);
        try testing.expectEqualStrings("the build finished and the tests passed", c.final_text);
        try testing.expectEqual(agent_runtime.TerminalReason.completed, c.terminal_reason);
        try testing.expectEqual(@as(usize, 5), c.rounds);
        try testing.expect(c.reports_prior_result);
    }

    // LOSS: the follow-up turn failed (provider error, cost ceiling, a
    // `UserPromptSubmit` hook blocking the synthesized prompt). Its text is a
    // diagnosis, not an answer, so the first turn's answer is reported
    // instead -- and reported ONCE, which is what `reports_prior_result`
    // false buys. The failure is still the run's: fail closed.
    {
        var follow_up = first;
        follow_up.final_text = @constCast("Model error: HTTP 529 overloaded");
        follow_up.terminal_reason = .api_error;
        const c = combineTurns(&first, &follow_up);
        try testing.expectEqualStrings("the answer the user asked for", c.final_text);
        try testing.expectEqual(agent_runtime.TerminalReason.api_error, c.terminal_reason);
        try testing.expect(!c.reports_prior_result);
        try testing.expect(mapTerminalReason(c.terminal_reason).subtype.isError());
    }

    // A follow-up turn that completed but said nothing is no answer either.
    {
        var follow_up = first;
        follow_up.final_text = @constCast("   \n\t ");
        const c = combineTurns(&first, &follow_up);
        try testing.expectEqualStrings("the answer the user asked for", c.final_text);
        try testing.expect(!c.reports_prior_result);
    }

    // LAUNDERING: a clean follow-up turn must not turn a failed first turn
    // into a success. The loop refuses the turn outright (see
    // `maybeRunBackgroundFollowUpTurn`), and this is the backstop for it.
    {
        var failed_first = first;
        failed_first.terminal_reason = .max_turns;
        var follow_up = first;
        follow_up.final_text = @constCast("the build finished");
        const c = combineTurns(&failed_first, &follow_up);
        try testing.expectEqual(agent_runtime.TerminalReason.max_turns, c.terminal_reason);
        try testing.expect(mapTerminalReason(c.terminal_reason).subtype.isError());
    }

    // `--strict` fails closed across the pair in both directions.
    {
        var violating_first = first;
        violating_first.strict_violation = true;
        var clean_follow_up = first;
        try testing.expect(combineTurns(&violating_first, &clean_follow_up).strict_violation);
        var violating_follow_up = first;
        violating_follow_up.strict_violation = true;
        try testing.expect(combineTurns(&first, &violating_follow_up).strict_violation);
    }
}

test "cli-headless-01: LIVE a hard provider failure emits an error result, not subtype success" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    // Fail the provider call the way a missing credential does in the field.
    env_mod.setOverride("ZCODE_MOCK_ERROR", "MissingApiKey") catch unreachable;
    defer env_mod.clearOverrides();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    const subtype = try runOutput(h.runContext(), .json, "hello", Sink{ .sb = &buf });

    // This is the value main.zig derives the process exit code from: a run
    // that could not reach the model must not exit 0.
    try testing.expectEqual(output.ResultSubtype.error_during_execution, subtype);
    try testing.expect(subtype.isError());

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, buf.items(), " \t\r\n"), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("error_during_execution", obj.get("subtype").?.string);
    try testing.expectEqual(true, obj.get("is_error").?.bool);
    // The failure is reported under BOTH keys: `error` for
    // SDKResultErrorSchema, and `result` because the headless docs say
    // "Claude Code prints the failure as the result on stdout". `is_error`
    // and `subtype` above are what stop a consumer mistaking it for an
    // assistant answer -- an absent `result` just hid the message from
    // everything that reads that field.
    try testing.expect(std.mem.indexOf(u8, obj.get("error").?.string, "Model error: MissingApiKey") != null);
    try testing.expect(std.mem.indexOf(u8, obj.get("result").?.string, "Model error: MissingApiKey") != null);
}

/// cli-headless-03: a stub external authorizer standing in for a real
/// `mcp__server__tool` permission-prompt tool. Records every request it is
/// handed and answers with the configured verdict, so a test can prove the
/// named tool really decides the turn's tool calls.
const StubAuthorizer = struct {
    var verdict: []const u8 = "{\"behavior\":\"allow\"}";
    var calls: usize = 0;
    var last_server: [64]u8 = undefined;
    var last_server_len: usize = 0;
    var last_tool: [64]u8 = undefined;
    var last_tool_len: usize = 0;
    var saw_tool_name: bool = false;

    fn reset(new_verdict: []const u8) void {
        verdict = new_verdict;
        calls = 0;
        last_server_len = 0;
        last_tool_len = 0;
        saw_tool_name = false;
    }

    fn invoke(ctx: *anyopaque, server: []const u8, tool: []const u8, payload: []const u8) anyerror![]u8 {
        _ = ctx;
        calls += 1;
        last_server_len = @min(server.len, last_server.len);
        @memcpy(last_server[0..last_server_len], server[0..last_server_len]);
        last_tool_len = @min(tool.len, last_tool.len);
        @memcpy(last_tool[0..last_tool_len], tool[0..last_tool_len]);
        // The payload must carry the REAL tool under decision, not a placeholder.
        saw_tool_name = std.mem.indexOf(u8, payload, "\"tool_name\":\"git_status\"") != null;
        return testing.allocator.dupe(u8, verdict);
    }

    fn invoker() permission_prompt_tool.Invoker {
        return .{ .ctx = @ptrCast(&calls), .invokeFn = invoke };
    }
};

test "cli-headless-03: LIVE --permission-prompt-tool decides the turn's tool calls" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    // `manual` asks about every tool regardless of tier, so the authorizer --
    // and only the authorizer -- decides. With no authorizer wired this
    // non-interactive run auto-denies, which is exactly what the flag used to
    // leave in place: parsed, validated, and consulted by nothing.
    alloc.free(h.cfg.approval_mode);
    h.cfg.approval_mode = try alloc.dupe(u8, "manual");

    test_prompt_tool_invoker = StubAuthorizer.invoker();
    defer test_prompt_tool_invoker = null;

    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var rc = h.runContext();
    rc.caps.permission_prompt_tool = "mcp__authz__check";

    // An `allow` verdict lets the default mock turn's `git_status` call run.
    StubAuthorizer.reset("{\"behavior\":\"allow\"}");
    var allowed = std_io.StringBuilder.init(alloc);
    defer allowed.deinit();
    _ = try runOutput(rc, .stream_json, "hello", Sink{ .sb = &allowed });

    try testing.expect(StubAuthorizer.calls > 0);
    try testing.expectEqualStrings("authz", StubAuthorizer.last_server[0..StubAuthorizer.last_server_len]);
    try testing.expectEqualStrings("check", StubAuthorizer.last_tool[0..StubAuthorizer.last_tool_len]);
    try testing.expect(StubAuthorizer.saw_tool_name);
    try testing.expect(std.mem.indexOf(u8, allowed.items(), "\"name\":\"git_status\"") != null);
    try testing.expect(std.mem.indexOf(u8, allowed.items(), "\"permission_denials\":[]") != null);

    // A `deny` verdict blocks the very same call.
    StubAuthorizer.reset("{\"behavior\":\"deny\",\"message\":\"not authorized\"}");
    var denied = std_io.StringBuilder.init(alloc);
    defer denied.deinit();
    _ = try runOutput(rc, .stream_json, "hello", Sink{ .sb = &denied });

    try testing.expect(StubAuthorizer.calls > 0);
    try testing.expect(std.mem.indexOf(u8, denied.items(), "\"permission_denials\":[{\"tool_name\":\"git_status\"") != null);
}

test "cli-headless-05: LIVE a resumed session drives the stream-json transport under its own id" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    // Turn 1: a fresh session, so there is a real session on disk to resume.
    var first = std_io.StringBuilder.init(alloc);
    defer first.deinit();
    _ = try runOutput(h.runContext(), .json, "hello", Sink{ .sb = &first });
    var first_parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, first.items(), " \t\r\n"), .{});
    defer first_parsed.deinit();
    const session_id = try alloc.dupe(u8, first_parsed.value.object.get("session_id").?.string);
    defer alloc.free(session_id);
    try testing.expect(session_id.len > 0);

    // Turn 2: the SAME session, over the stream-json transport. This whole
    // combination used to be refused with exit 2 ("--resume/--continue
    // --print does not yet support --output-format stream-json"), which kept
    // the standard multi-turn Agent SDK pattern off resumed sessions.
    var second = std_io.StringBuilder.init(alloc);
    defer second.deinit();
    var rc = h.runContext();
    rc.resume_session_id = session_id;
    _ = try runOutput(rc, .stream_json, "again", Sink{ .sb = &second });

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, second.items(), "\n"), '\n');
    const init_line = lines.next().?;
    var init_parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, init_line, .{});
    defer init_parsed.deinit();
    try testing.expectEqualStrings("init", init_parsed.value.object.get("subtype").?.string);
    // The resumed turn runs under the EXISTING session id, not a fresh one.
    try testing.expectEqualStrings(session_id, init_parsed.value.object.get("session_id").?.string);
    // And the stream ends in a real result line for that same session.
    try testing.expect(std.mem.indexOf(u8, second.items(), "\"type\":\"result\"") != null);
    try testing.expect(std.mem.indexOf(u8, second.items(), session_id) != null);
}

test "cli-headless-07: LIVE --include-partial-messages emits real stream_event deltas" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    // A deterministic, tool-free reply so the deltas are exactly its text.
    env_mod.setOverride("ZCODE_MOCK_RESPONSE", "streamed answer for the delta test") catch unreachable;
    defer env_mod.clearOverrides();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var rc = h.runContext();
    rc.caps.include_partial_messages = true;
    _ = try runOutput(rc, .stream_json, "hello", Sink{ .sb = &buf });

    // At least one stream_event line, and the deltas reassemble into the real
    // assistant text -- the flag was previously parsed and read by nothing,
    // so `serializeStreamEvent` had no caller and not one line was emitted.
    var reassembled = std_io.StringBuilder.init(alloc);
    defer reassembled.deinit();
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"type\":\"stream_event\"") == null) continue;
        count += 1;
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const ev = parsed.value.object.get("event").?.object;
        try testing.expectEqualStrings("content_block_delta", ev.get("type").?.string);
        try reassembled.appendSlice(ev.get("delta").?.object.get("text").?.string);
    }
    try testing.expect(count > 0);
    try testing.expectEqualStrings("streamed answer for the delta test", reassembled.items());

    // Without the flag the same run emits no stream_event line at all (and
    // keeps the non-streaming provider path).
    var plain = std_io.StringBuilder.init(alloc);
    defer plain.deinit();
    _ = try runOutput(h.runContext(), .stream_json, "hello", Sink{ .sb = &plain });
    try testing.expect(std.mem.indexOf(u8, plain.items(), "\"type\":\"stream_event\"") == null);
}

test "bench-r15: CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS adds running and idle to the stream" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    env_mod.setOverride("ZCODE_MOCK_RESPONSE", "state events checked") catch unreachable;
    env_mod.setOverride(SESSION_STATE_EVENTS_ENV, "1") catch unreachable;
    defer env_mod.clearOverrides();

    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    _ = try runOutput(h.runContext(), .stream_json, "hello", Sink{ .sb = &buf });

    // Every line still parses as JSON, and the two states a finished headless
    // turn goes through are both present with the documented keys.
    var seen_running: usize = 0;
    var seen_idle: usize = 0;
    var results: usize = 0;
    var session_id: []const u8 = "";
    defer if (session_id.len > 0) alloc.free(session_id);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
    while (lines.next()) |line| {
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        if (obj.get("type")) |t| {
            if (std.mem.eql(u8, t.string, "result")) results += 1;
        }
        const subtype = obj.get("subtype") orelse continue;
        if (!std.mem.eql(u8, subtype.string, "session_state_changed")) continue;
        try testing.expectEqualStrings("system", obj.get("type").?.string);
        try testing.expect(obj.get("uuid").?.string.len > 0);
        const sid = obj.get("session_id").?.string;
        try testing.expect(sid.len > 0);
        // Both states belong to the SAME session, which is what makes the
        // pair readable as one turn rather than two unrelated events.
        if (session_id.len == 0) {
            session_id = try alloc.dupe(u8, sid);
        } else {
            try testing.expectEqualStrings(session_id, sid);
        }
        const state = obj.get("state").?.string;
        if (std.mem.eql(u8, state, "running")) seen_running += 1;
        if (std.mem.eql(u8, state, "idle")) seen_idle += 1;
    }
    try testing.expectEqual(@as(usize, 1), seen_running);
    try testing.expectEqual(@as(usize, 1), seen_idle);
    // The sibling assertion: adding the messages does not disturb the result
    // line the stream already carried.
    try testing.expectEqual(@as(usize, 1), results);

    // Unset, the same run emits none of them -- the variable is the gate.
    env_mod.clearOverrides();
    env_mod.setOverride("ZCODE_MOCK_RESPONSE", "state events checked") catch unreachable;
    var plain = std_io.StringBuilder.init(alloc);
    defer plain.deinit();
    _ = try runOutput(h.runContext(), .stream_json, "hello", Sink{ .sb = &plain });
    try testing.expect(std.mem.indexOf(u8, plain.items(), "session_state_changed") == null);
}

test "bench-r15: session-state events belong to the stream-json wire only" {
    defer env_mod.clearOverrides();
    env_mod.setOverride(SESSION_STATE_EVENTS_ENV, "1") catch unreachable;
    try testing.expect(sessionStateEventsEnabled(.stream_json));
    // `json` is one object for the run, and `text` has no message stream at
    // all: neither has a place to put the message.
    try testing.expect(!sessionStateEventsEnabled(.json));
    try testing.expect(!sessionStateEventsEnabled(.text));

    env_mod.clearOverrides();
    try testing.expect(!sessionStateEventsEnabled(.stream_json));
    env_mod.setOverride(SESSION_STATE_EVENTS_ENV, "0") catch unreachable;
    try testing.expect(!sessionStateEventsEnabled(.stream_json));
}

test "bench-r15: a turn the loop gave up on is not reported as a success" {
    // `.no_progress` is the loop abandoning the turn mid-task. Before it
    // existed that break set `.completed`, so the run reported
    // subtype:"success", is_error:false and exit 0 over an unfinished task.
    const mapped = mapTerminalReason(.no_progress);
    try testing.expectEqual(output.ResultSubtype.error_during_execution, mapped.subtype);
    try testing.expect(mapped.subtype.isError());

    // Exactly TWO reasons map to success, named here by hand so no future
    // give-up reason can slip through as one: a new enum value that maps to
    // `.success` fails this assertion until somebody adds it to this list on
    // purpose.
    //
    // `.tool_deferred` is the second, and it is a documented success rather
    // than a give-up: a `PreToolUse` hook asked for the turn to end with the
    // call pending, and the envelope it asked for is
    // `{"subtype":"success","stop_reason":"tool_deferred", ...}`. Nothing was
    // abandoned -- the host is expected to resume the call -- so reporting
    // `is_error` over it would tell every SDK host that its own hook broke
    // the run. The `errors[]` half of the same contract is pinned next door
    // ("bench-r17"), which requires a success reason to claim no failure.
    const success_reasons = [_][]const u8{ "completed", "tool_deferred" };
    inline for (@typeInfo(agent_runtime.TerminalReason).@"enum".field_names, 0..) |name, idx| {
        const reason: agent_runtime.TerminalReason = @fromBackingInt(@intCast(idx));
        const is_success = mapTerminalReason(reason).subtype == .success;
        var expected_success = false;
        for (success_reasons) |allowed| {
            if (std.mem.eql(u8, name, allowed)) expected_success = true;
        }
        try testing.expectEqual(expected_success, is_success);
    }
}

test "bench-r17: the error arm's errors[] names the reason, never the model's prose" {
    // `serializeResult` falls back to `result_text` for `errors[]` when the
    // array is empty, so an empty array on a failed turn put whatever the
    // model last said into the field a consumer reads to learn why the run
    // failed. Every error reason therefore has to supply its own sentence.
    inline for (@typeInfo(agent_runtime.TerminalReason).@"enum".field_names, 0..) |name, idx| {
        const reason: agent_runtime.TerminalReason = @fromBackingInt(@intCast(idx));
        const errors = terminalReasonErrors(reason);
        if (mapTerminalReason(reason).subtype.isError()) {
            try testing.expectEqual(@as(usize, 1), errors.len);
            try testing.expect(errors[0].len > 0);
            // The sentence leads with the typed reason's own name, so a
            // pipeline can match on it without parsing prose.
            try testing.expect(std.mem.startsWith(u8, errors[0], name));
        } else {
            // The success arm has no `errors` field at all.
            try testing.expectEqual(@as(usize, 0), errors.len);
        }
    }

    // The stall reason in particular: before this, a `no_progress` run's
    // `error`/`errors[0]` carried the model's own narration.
    try testing.expect(std.mem.indexOf(u8, terminalReasonErrors(.no_progress)[0], "same tool call") != null);
}

test "cli-headless-07: the hook-event channel serializes a real observation" {
    const alloc = testing.allocator;
    var log = TurnEventLog{ .allocator = alloc };
    defer log.deinit();

    // A hook that matched nothing is not a lifecycle event worth reporting.
    TurnEventLog.onHookEvent(@ptrCast(&log), .{
        .event = .pre_tool_use,
        .tool_name = "Bash",
        .ran = false,
        .blocked = false,
    });
    try testing.expectEqual(@as(usize, 0), log.entries.items.len);

    // One that really ran is recorded and serialized in order.
    TurnEventLog.onHookEvent(@ptrCast(&log), .{
        .event = .pre_tool_use,
        .tool_name = "Bash",
        .ran = true,
        .blocked = false,
    });
    TurnEventLog.onChunk(@ptrCast(&log), "partial ");
    TurnEventLog.onHookEvent(@ptrCast(&log), .{
        .event = .post_tool_use,
        .tool_name = "Bash",
        .ran = true,
        .blocked = false,
    });

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };
    try log.emit(Sink{ .sb = &buf }, "sess-7");

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
    const pre = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, pre, "\"subtype\":\"hook_event\"") != null);
    try testing.expect(std.mem.indexOf(u8, pre, "\"hook_event_name\":\"PreToolUse\"") != null);
    try testing.expect(std.mem.indexOf(u8, pre, "\"tool_name\":\"Bash\"") != null);
    try testing.expect(std.mem.indexOf(u8, pre, "\"session_id\":\"sess-7\"") != null);
    // Order is the order the events really occurred in.
    const delta = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, delta, "\"type\":\"stream_event\"") != null);
    const post = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, post, "\"hook_event_name\":\"PostToolUse\"") != null);
    try testing.expect(lines.next() == null);
}

// The hook-lifecycle channel. Driven through the REAL process-wide seam
// (`core/hook_events.zig`'s emitter, which `hooks.processDef` already calls
// around every command hook), not by calling the appender directly, because
// the bug was precisely that nothing in headless mode was subscribed to it:
// the emitter broadcast started/progress/response for years and
// `--include-hook-events` emitted a different, undocumented vocabulary.
test "cli-headless-07: the hook-execution emitter becomes hook_started/hook_response lines" {
    const alloc = testing.allocator;
    var log = TurnEventLog{ .allocator = alloc };
    defer log.deinit();

    hook_events_mod.resetForTest();
    defer hook_events_mod.resetForTest();

    // Nothing subscribed: the broadcast is dropped, exactly as before.
    hook_events_mod.instance.emitStarted(.pre_tool_use, "h0", "/tmp/guard.sh");
    try testing.expectEqual(@as(usize, 0), log.entries.items.len);

    log.installLifecycleListener(true);
    defer uninstallHookLifecycleListener();

    hook_events_mod.instance.emitStarted(.pre_tool_use, "h1", "/tmp/guard.sh");
    hook_events_mod.instance.emitResponse(.pre_tool_use, "h1", "/tmp/guard.sh", "all good\n", "", 0, .success);
    try testing.expectEqual(@as(usize, 2), log.entries.items.len);

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };
    try log.emit(Sink{ .sb = &buf }, "sess-hl");

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, buf.items(), "\n"), '\n');
    const started = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, started, "\"subtype\":\"hook_started\"") != null);
    try testing.expect(std.mem.indexOf(u8, started, "\"hook_event\":\"PreToolUse\"") != null);
    try testing.expect(std.mem.indexOf(u8, started, "\"hook_id\":\"h1\"") != null);
    try testing.expect(std.mem.indexOf(u8, started, "\"session_id\":\"sess-hl\"") != null);

    const response = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, response, "\"subtype\":\"hook_response\"") != null);
    // The pair shares a hook_id, which is what lets a consumer correlate them.
    try testing.expect(std.mem.indexOf(u8, response, "\"hook_id\":\"h1\"") != null);
    try testing.expect(std.mem.indexOf(u8, response, "\"exit_code\":0") != null);
    try testing.expect(std.mem.indexOf(u8, response, "\"outcome\":\"success\"") != null);
    try testing.expect(lines.next() == null);
}

test "a SessionStart hook's lifecycle events stream with no --include-hook-events" {
    const alloc = testing.allocator;
    var log = TurnEventLog{ .allocator = alloc };
    defer log.deinit();

    hook_events_mod.resetForTest();
    defer hook_events_mod.resetForTest();

    // What a plain `--output-format stream-json` run installs: the listener,
    // with the flag OFF. "SessionStart and Setup hook events are always
    // included and don't need this option."
    log.installLifecycleListener(false);
    defer uninstallHookLifecycleListener();

    hook_events_mod.instance.emitStarted(.session_start, "ss1", "/tmp/hook.sh");
    hook_events_mod.instance.emitResponse(.session_start, "ss1", "/tmp/hook.sh", "", "", 0, .success);
    hook_events_mod.instance.emitStarted(.setup, "su1", "/tmp/setup.sh");
    try testing.expectEqual(@as(usize, 3), log.entries.items.len);

    // ...and the flag still means what it means for every other event: a
    // PreToolUse hook does NOT start streaming unflagged.
    hook_events_mod.instance.emitStarted(.pre_tool_use, "pt1", "/tmp/guard.sh");
    hook_events_mod.instance.emitResponse(.pre_tool_use, "pt1", "/tmp/guard.sh", "", "", 0, .success);
    try testing.expectEqual(@as(usize, 3), log.entries.items.len);

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };
    try log.emit(Sink{ .sb = &buf }, "sess-ss");
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\"subtype\":\"hook_started\"") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\"hook_event\":\"SessionStart\"") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "\"hook_event\":\"Setup\"") != null);
    try testing.expect(std.mem.indexOf(u8, buf.items(), "PreToolUse") == null);
}

test "bench-r17: a hook's systemMessage becomes a system/info stream line" {
    const alloc = testing.allocator;
    var log = TurnEventLog{ .allocator = alloc };
    defer log.deinit();

    hook_notice.resetForTest();
    defer hook_notice.resetForTest();

    // What a plain `--output-format stream-json` run installs. No
    // `--include-hook-events`: the documented row names the output FORMAT.
    log.installNoticeListener();
    defer uninstallNoticeListener();

    hook_notice.instance.emit(.{
        .hook_event = "PostToolUse",
        .message = "the generated file is stale, run `bun generate`",
    });
    // An empty message is not a note and must not produce a blank line.
    hook_notice.instance.emit(.{ .hook_event = "PostToolUse", .message = "" });
    try testing.expectEqual(@as(usize, 1), log.entries.items.len);

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };
    try log.emit(Sink{ .sb = &buf }, "sess-hn");

    const line = std.mem.trimEnd(u8, buf.items(), "\n");
    try testing.expect(std.mem.indexOfScalar(u8, line, '\n') == null);
    try testing.expect(std.mem.indexOf(u8, line, "\"type\":\"system\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"subtype\":\"info\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "run `bun generate`") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"hook_event_name\":\"PostToolUse\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"session_id\":\"sess-hn\"") != null);
}

test "bench-r17: a notice broadcast after the sink is gone never reaches it" {
    const alloc = testing.allocator;
    // `resetForTest` also parks the emitter's unsubscribed fallback on
    // `discard`, so this exercises the uninstall and not the stderr write.
    hook_notice.resetForTest();
    defer hook_notice.resetForTest();
    {
        var log = TurnEventLog{ .allocator = alloc };
        defer log.deinit();
        log.installNoticeListener();
        uninstallNoticeListener();
    }
    // The log is gone; the global was cleared first, so this reaches the
    // emitter's fallback rather than writing into freed storage.
    hook_notice.instance.emit(.{ .hook_event = "Stop", .message = "late" });
}

// The denial channel: a permission gate's refusal now reaches a headless
// subscriber and becomes a `system`/`permission_denied` line. Driven through
// the REAL process-wide seam (`core/permission_events.zig`, which
// `agent_tools.notePermissionDenial` broadcasts on), because the gap was
// precisely that nothing was subscribed to it: a denial reached the wire only
// in the final result envelope's `permission_denials`, i.e. after the run.
test "a refused tool call becomes a system/permission_denied line while the run is going" {
    const alloc = testing.allocator;
    var log = TurnEventLog{ .allocator = alloc };
    defer log.deinit();

    permission_events.resetForTest();
    defer permission_events.resetForTest();

    // Nothing subscribed: the broadcast is dropped and costs the run nothing.
    permission_events.instance.emit(.{ .tool_name = "Bash", .reason = "denied" });
    try testing.expectEqual(@as(usize, 0), log.entries.items.len);

    log.installDenialListener();
    defer uninstallDenialListener();

    permission_events.instance.emit(.{
        .tool_name = "Bash",
        .tool_args = "command=mkdir denied-live",
        .reason = "nobody can approve this request",
        .permission_mode = "dontAsk",
    });
    try testing.expectEqual(@as(usize, 1), log.entries.items.len);

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };
    try log.emit(Sink{ .sb = &buf }, "sess-denied");

    const line = std.mem.trimEnd(u8, buf.items(), "\n");
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("system", obj.get("type").?.string);
    try testing.expectEqualStrings("permission_denied", obj.get("subtype").?.string);
    try testing.expectEqualStrings("Bash", obj.get("tool_name").?.string);
    // zcode's `key=value` arg dialect reaches the wire as the same JSON
    // object a `tool_use` block carries, never as the raw internal spelling.
    try testing.expectEqualStrings("mkdir denied-live", obj.get("tool_input").?.object.get("command").?.string);
    try testing.expectEqualStrings("dontAsk", obj.get("permission_mode").?.string);
    try testing.expectEqualStrings("sess-denied", obj.get("session_id").?.string);
}

// The retry channel: a provider adapter's existing `notifyRetryStatus` call
// now reaches a headless subscriber and becomes a `system`/`api_retry` line.
// Driven through the REAL process-wide seam (`notifyRetryStatus`), not by
// calling the appender directly, because the bug was precisely that nothing
// in headless mode was subscribed to it.
test "a provider retry becomes a system/api_retry line on the stream-json wire" {
    const alloc = testing.allocator;
    var log = TurnEventLog{ .allocator = alloc, .retry_budget = 2 };
    defer log.deinit();

    // Nothing subscribed: the notification is dropped, exactly as before.
    http_common.notifyRetryStatus(250, 1);
    try testing.expectEqual(@as(usize, 0), log.entries.items.len);

    http_common.setGlobalRetryEventCallback(log.retryEventCallback());
    defer http_common.setGlobalRetryEventCallback(null);
    http_common.setLastAttemptErrorStatusForTest(529);
    defer http_common.setLastAttemptErrorStatusForTest(0);
    http_common.notifyRetryStatus(250, 1);
    try testing.expectEqual(@as(usize, 1), log.entries.items.len);

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };
    try log.emit(Sink{ .sb = &buf }, "sess-retry");

    const line = std.mem.trimEnd(u8, buf.items(), "\n");
    try testing.expect(std.mem.indexOf(u8, line, "\"type\":\"system\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"subtype\":\"api_retry\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"attempt\":1") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"max_retries\":2") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"retry_delay_ms\":250") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"error_status\":529") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"error\":\"overloaded\"") != null);
    try testing.expect(std.mem.indexOf(u8, line, "\"session_id\":\"sess-retry\"") != null);
}

// hl-rev-01: every live SDK transport must fire the `SessionStart` plugin
// event, on a fresh run AND on a resumed one. The resumed `--print
// --output-format json` path used to run through
// `session_mgmt.runHeadlessResumeResult`, which fires it; re-routing that path
// through `runHeadlessDispatch` -> `runOutput` -> `runTurn` (cli-headless-05)
// moved it onto a code path that fired nothing, so a plugin hooking
// SessionStart silently stopped running for a resumed headless turn.
//
// Observed through a real plugin child process writing a marker file, because
// the headless runners dispatch the event silently (stdout is NDJSON-only
// under an SDK transport) -- there is no output channel to assert on.
test "hl-rev-01: LIVE a headless SDK turn fires the SessionStart plugin event, fresh and resumed" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    // A user-scope plugin under a pinned HOME: those load enabled with no
    // trust gate, and pinning HOME into the tmp tree also keeps the developer's
    // own installed plugins out of the test entirely. The cwd stays `root`, so
    // the workspace plugin root (`<cwd>/.zcode/plugins`) is a different,
    // nonexistent directory and this manifest is discovered exactly once.
    try tmp.dir.createDirPath(rt.io, "home/.zcode/plugins/sessionprobe");
    const home = try test_helpers.tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    try env_mod.setOverride("HOME", home);
    // A deterministic, tool-free reply keeps the turn to one round.
    try env_mod.setOverride("ZCODE_MOCK_RESPONSE", "ok");
    defer env_mod.clearOverrides();

    try tmp.dir.writeFile(rt.io, .{
        .sub_path = "home/.zcode/plugins/sessionprobe/plugin.json",
        .data =
        \\{
        \\  "name": "sessionprobe",
        \\  "version": "1.0.0",
        \\  "description": "records that SessionStart fired",
        \\  "entrypoint": "run.sh",
        \\  "compatibility": "zcode-plugin-api/v1",
        \\  "events": ["session-start"]
        \\}
        ,
    });
    {
        // The entrypoint is executed directly, so it needs the exec bit.
        const script = try tmp.dir.createFile(rt.io, "home/.zcode/plugins/sessionprobe/run.sh", .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o755),
        });
        defer script.close(rt.io);
        // Names the event it was invoked with, so a marker can only come from
        // a real SessionStart dispatch.
        try script.writeStreamingAll(rt.io, "#!/bin/sh\n: > \"$CLAUDE_PLUGIN_ROOT/fired-$ZCODE_PLUGIN_EVENT\"\n");
    }

    const plugin_root = try test_helpers.tmpDirPath(alloc, &tmp, "home/.zcode/plugins/sessionprobe");
    defer alloc.free(plugin_root);
    const marker = try std.fs.path.join(alloc, &.{ plugin_root, "fired-session-start" });
    defer alloc.free(marker);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io, marker, .{}));

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    // A fresh `--print --output-format json` run fires it.
    var first = std_io.StringBuilder.init(alloc);
    defer first.deinit();
    _ = try runOutput(h.runContext(), .json, "hello", Sink{ .sb = &first });
    _ = try std.Io.Dir.cwd().statFile(rt.io, marker, .{});

    var first_parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, first.items(), " \t\r\n"), .{});
    defer first_parsed.deinit();
    const session_id = try alloc.dupe(u8, first_parsed.value.object.get("session_id").?.string);
    defer alloc.free(session_id);
    try testing.expect(session_id.len > 0);

    // Clear the marker, then resume that same session: this is the path the
    // regression was on, and it must fire the event too.
    try std.Io.Dir.cwd().deleteFile(rt.io, marker);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io, marker, .{}));

    var second = std_io.StringBuilder.init(alloc);
    defer second.deinit();
    var rc = h.runContext();
    rc.resume_session_id = session_id;
    _ = try runOutput(rc, .json, "again", Sink{ .sb = &second });
    _ = try std.Io.Dir.cwd().statFile(rt.io, marker, .{});
}

// hl-rev-02: the hook-event observer is a process-wide global, and the
// background sub-agent threads that can fire hooks into it are joined when the
// AgentRuntime is torn down -- at session end, not at turn end. A stream-json
// session therefore may not publish a per-turn stack address there: once
// `onUser` returns, a late hook would call into a destroyed frame.
//
// The observable invariant, asserted below: after a turn has finished and
// while the runtime is still alive, the installed observer still points at
// storage owned by the SESSION, and firing a hook into it (exactly what a late
// background thread does) is recorded rather than written into dead memory.
// Before the fix the per-turn `defer` had already uninstalled the observer by
// this point, so there was nothing left to check -- and the address it had
// been holding belonged to a frame that was gone.
test "hl-rev-02: LIVE the stream-json hook observer outlives the turn frame, pointing at session-owned storage" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    try env_mod.setOverride("ZCODE_MOCK_RESPONSE", "ok");
    defer env_mod.clearOverrides();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}");

    var rc = h.runContext();
    rc.caps.include_hook_events = true;

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    {
        var session = Session.init(rc, &host, &host, .stream_json);
        // Not `defer`: the uninstall assertion below needs deinit to have
        // already run, and running it twice is not supported.
        errdefer session.deinit();
        try session.run();

        // The turn is over; the runtime (and so every background thread it
        // would join) is not.
        try testing.expect(session.runtime != null);
        const obs = hooks_mod.eventObserver() orelse return error.HookObserverUninstalledAfterTurn;
        try testing.expect(obs.ctx == @as(*anyopaque, @ptrCast(&session.event_log)));

        // What a late sub-agent thread does: fire a hook after the turn
        // returned. It lands in live, session-owned storage.
        const before = session.event_log.entries.items.len;
        obs.onEvent(obs.ctx, .{
            .event = .pre_tool_use,
            .tool_name = "Bash",
            .ran = true,
            .blocked = false,
        });
        try testing.expectEqual(before + 1, session.event_log.entries.items.len);

        // `deinit` frees that entry under the lock, after destroying the
        // runtime (which joins the threads). The testing allocator's leak
        // check covers the entry; the assertion after the scope covers the
        // global, so nothing outlives the session still holding its address.
        session.deinit();
    }
    try testing.expect(hooks_mod.eventObserver() == null);
}

test "LIVE: --session-id overrides the session id and --no-session-persistence removes the session file" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var rc = h.runContext();
    rc.caps.session_id_override = "123e4567-e89b-12d3-a456-426614174000";
    rc.caps.no_session_persistence = true;

    _ = try runOutput(rc, .json, "hello", Sink{ .sb = &buf });

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, buf.items(), " \t\r\n"), .{});
    defer parsed.deinit();
    // headless-sdk-02: the exact --session-id value is echoed in the result.
    try testing.expectEqualStrings("123e4567-e89b-12d3-a456-426614174000", parsed.value.object.get("session_id").?.string);

    // headless-sdk-02: --no-session-persistence leaves no session file behind
    // for this run, despite the turn having actually run (and persisted, then
    // been removed).
    const path = try h.store.sessionPath("123e4567-e89b-12d3-a456-426614174000");
    defer alloc.free(path);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(rt.io, path, .{}));
}

test "LIVE: without --no-session-persistence, the session file IS left behind" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var rc = h.runContext();
    rc.caps.session_id_override = "223e4567-e89b-12d3-a456-426614174000";

    _ = try runOutput(rc, .json, "hello", Sink{ .sb = &buf });

    const path = try h.store.sessionPath("223e4567-e89b-12d3-a456-426614174000");
    defer alloc.free(path);
    _ = try std.Io.Dir.cwd().statFile(rt.io, path, .{});
}

// cli-flags-15: `--disable-slash-commands` ("Disable all skills and commands
// for this session") had exactly one production reader, the REPL's
// custom-command fallthrough. The headless path called
// `slash_expansion.resolve` unconditionally, so `--print "/name"
// --disable-slash-commands` expanded the command anyway -- which is the mode
// an unattended job over a shared checkout runs in, and the one place the
// switch is actually for.
//
// Observed on the session's own `user` turns, because that is where the
// prompt the turn actually ran on lands. The two arms are asserted against
// each other: with the flag off the command body must reach the model, or the
// flag-on assertion would hold for a run that expanded nothing either way.
test "LIVE cli-flags-15: --disable-slash-commands leaves a headless /name prompt verbatim" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    // A workspace command whose body carries a marker nothing else emits.
    try tmp.dir.createDirPath(rt.io, ".claude/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".claude/commands/probecmd.md",
        .data = "Command body marker: ZCODE-SLASHOFF-PROBE.\n",
    });

    // Pin HOME into the tmp tree so the developer's own ~/.zcode/commands
    // cannot resolve `/probecmd` out from under either arm.
    try tmp.dir.createDirPath(rt.io, "home");
    const home = try test_helpers.tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("ZCODE_MOCK_RESPONSE", "ok");
    defer env_mod.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    // The session's own `user` turns, which is where the prompt the turn
    // actually ran on is recorded. Read back through the store rather than
    // off the raw `.jsonl`, because the transcript is encrypted at rest.
    const Arm = struct {
        fn userTurns(a: std.mem.Allocator, harness: *LiveHarness, sid: []const u8, disable: bool) ![]u8 {
            harness.cfg.disable_slash_commands = disable;
            var buf = std_io.StringBuilder.init(a);
            defer buf.deinit();
            var rc = harness.runContext();
            rc.caps.session_id_override = sid;
            _ = try runOutput(rc, .json, "/probecmd", Sink{ .sb = &buf });

            var loaded = try harness.store.load(sid);
            defer loaded.deinit(a);
            var joined = std_io.StringBuilder.init(a);
            errdefer joined.deinit();
            for (loaded.history) |turn| {
                if (turn.role != .user) continue;
                try joined.appendSlice(turn.content);
                try joined.appendSlice("\n");
            }
            return joined.toOwnedSlice();
        }
    };

    // Control arm: the switch is off, so the command expands and its body is
    // what the turn ran on.
    const expanded = try Arm.userTurns(alloc, h, "11111111-1111-4111-8111-111111111111", false);
    defer alloc.free(expanded);
    try testing.expect(std.mem.indexOf(u8, expanded, "ZCODE-SLASHOFF-PROBE") != null);

    // Switched on: the body must not reach the model, and the characters the
    // caller actually typed must -- "not expanded" and "dropped the prompt"
    // are different outcomes, and only one of them is correct.
    const verbatim = try Arm.userTurns(alloc, h, "22222222-2222-4222-8222-222222222222", true);
    defer alloc.free(verbatim);
    try testing.expect(std.mem.indexOf(u8, verbatim, "ZCODE-SLASHOFF-PROBE") == null);
    try testing.expect(std.mem.indexOf(u8, verbatim, "/probecmd") != null);
}

test "LIVE bench-r17: a SessionStart initialUserMessage turn runs outside the command's allowed-tools grant" {
    // Regression (bench-r17 r2): the grant was installed while computing
    // `effective_prompt`, and the hook's extra model turn ran afterwards -- so
    // `zcode -p "/somecmd"` against a `.claude/commands/somecmd.md` declaring
    // `allowed-tools: Bash(touch:*)` auto-approved those tools for a SECOND
    // turn whose content came from a SessionStart hook. "The tools Claude may
    // use without asking during the turn that invoked the command" names one
    // turn, and that is not it.
    const alloc = testing.allocator;

    // Arm A: a SessionStart hook supplies the first turn, and THAT is the turn
    // the model spends on a `touch`. It must be refused.
    // Arm B: the control -- same command, same scripted tool call, no hook, so
    // the tool call lands in the command's own turn and the grant applies.
    const Outcome = struct {
        /// Did the scripted `touch` actually run?
        touched: bool,
        /// Did the hook's message really become a turn of its own? Without
        /// this the "no leak" assertion could pass for the wrong reason -- a
        /// hook that never fired has no turn to leak the grant into.
        hook_turn_ran: bool,
    };
    const Arm = struct {
        fn run(
            a: std.mem.Allocator,
            with_hook: bool,
            probe: []const u8,
            answer: []const u8,
            sid: []const u8,
        ) !Outcome {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try test_helpers.tmpDirCwd(a, &tmp);
            defer a.free(root);

            // The command whose frontmatter does the granting.
            try tmp.dir.createDirPath(rt.io, ".claude/commands");
            try tmp.dir.writeFile(rt.io, .{
                .sub_path = ".claude/commands/granting.md",
                .data =
                \\---
                \\description: A command that pre-approves touch
                \\allowed-tools: Bash(touch:*)
                \\---
                \\Do the thing.
                ,
            });

            // Pin HOME into the tmp tree: no developer `~/.zcode` settings,
            // and the hook (when there is one) is the only one configured.
            try tmp.dir.createDirPath(rt.io, "home");
            const home = try test_helpers.tmpDirPath(a, &tmp, "home");
            defer a.free(home);
            try env_mod.setOverride("HOME", home);
            defer env_mod.clearOverrides();

            if (with_hook) {
                try tmp.dir.createDirPath(rt.io, "home/.zcode");
                try tmp.dir.writeFile(rt.io, .{
                    .sub_path = "home/.zcode/settings.json",
                    .data =
                    \\{"hooks":{"SessionStart":[{"matcher":"*","hooks":[{"type":"command","command":"echo '{\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"initialUserMessage\":\"HOOK_SUPPLIED_TURN\"}}'"}]}]}}
                    ,
                });
            }

            // One scripted tool call, then an answer. Whichever turn runs
            // first gets the tool call; the later turn gets the clamped last
            // response. Distinct `answer` text per arm keeps the mock's
            // process-global response index from carrying between arms.
            const script = try std.fmt.allocPrint(
                a,
                "[\"{{\\\"assistant\\\":\\\"touching\\\",\\\"tool_calls\\\":[{{\\\"name\\\":\\\"Bash\\\",\\\"args\\\":{{\\\"command\\\":\\\"touch {s}\\\"}}}}]}}\",\"{{\\\"assistant\\\":\\\"{s}\\\",\\\"tool_calls\\\":[]}}\"]",
                .{ probe, answer },
            );
            defer a.free(script);
            try env_mod.setOverride("ZCODE_MOCK_RESPONSES", script);

            agent_runtime.hooks_test_override = true;
            defer agent_runtime.hooks_test_override = false;
            hook_notice.resetForTest();
            defer hook_notice.resetForTest();

            var h = try LiveHarness.init(a, root);
            defer h.deinit();

            var buf = std_io.StringBuilder.init(a);
            defer buf.deinit();
            const Sink = struct {
                sb: *std_io.StringBuilder,
                fn writeAll(self: @This(), bytes: []const u8) !void {
                    try self.sb.appendSlice(bytes);
                }
            };
            var rc = h.runContext();
            rc.caps.session_id_override = sid;
            _ = try runOutput(rc, .json, "/granting", Sink{ .sb = &buf });

            // Did the `touch` run? The probe path is relative to the session
            // cwd, which is the tmp root.
            const probe_path = try std.fs.path.join(a, &.{ root, probe });
            defer a.free(probe_path);
            const touched = if (std.Io.Dir.cwd().access(rt.io, probe_path, .{})) |_| true else |_| false;

            // The session's own `user` turns say which prompts really ran.
            // Read back through the store, because the transcript is encrypted
            // at rest.
            var loaded = try h.store.load(sid);
            defer loaded.deinit(a);
            var hook_turn_ran = false;
            for (loaded.history) |turn| {
                if (turn.role != .user) continue;
                if (std.mem.indexOf(u8, turn.content, "HOOK_SUPPLIED_TURN") != null) hook_turn_ran = true;
            }
            return .{ .touched = touched, .hook_turn_ran = hook_turn_ran };
        }
    };

    // Control first: the grant genuinely pre-approves this tool call, so the
    // assertion below is about WHICH turn it covers and not about a tool call
    // that could never have run.
    const no_hook = try Arm.run(
        alloc,
        false,
        "zcode-grant-control.txt",
        "ARM_B_DONE",
        "33333333-3333-4333-8333-333333333333",
    );
    try testing.expect(no_hook.touched);
    try testing.expect(!no_hook.hook_turn_ran);

    // The regression: the same call, in the hook's turn, is not pre-approved.
    const hooked = try Arm.run(
        alloc,
        true,
        "zcode-grant-leak.txt",
        "ARM_A_DONE",
        "44444444-4444-4444-8444-444444444444",
    );
    // The hook's message really did become a turn, so there WAS a turn the
    // grant could have leaked into...
    try testing.expect(hooked.hook_turn_ran);
    // ...and it did not.
    try testing.expect(!hooked.touched);
}

test "LIVE: --output-format stream-json emits system:init first then result" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    _ = try runOutput(h.runContext(), .stream_json, "hello", Sink{ .sb = &buf });

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, buf.items(), '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        try lines.append(alloc, raw);
    }
    try testing.expect(lines.items.len >= 2);

    var first = try rt.json_safe.parseFromSlice(std.json.Value, alloc, lines.items[0], .{});
    defer first.deinit();
    try testing.expectEqualStrings("system", first.value.object.get("type").?.string);
    try testing.expectEqualStrings("init", first.value.object.get("subtype").?.string);
    // init carries the tool list.
    try testing.expect(first.value.object.get("tools").?.array.items.len > 0);

    var last = try rt.json_safe.parseFromSlice(std.json.Value, alloc, lines.items[lines.items.len - 1], .{});
    defer last.deinit();
    try testing.expectEqualStrings("result", last.value.object.get("type").?.string);
}

test "LIVE bench-r23: the init event publishes a real skill and slash-command inventory" {
    // SDKSystemMessage documents `slash_commands: string[]` and
    // `skills: string[]` on the init message. `buildInitInfo` gathered neither,
    // so both kept `InitInputs`'s `&.{}` default and every stream-json run
    // published two empty arrays -- which satisfies "is an array", the only
    // thing any assertion over these fields had ever checked. This test is the
    // one that cannot pass vacuously: it names entries that must be there.
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    _ = try runOutput(h.runContext(), .stream_json, "hello", Sink{ .sb = &buf });

    const nl = std.mem.indexOfScalar(u8, buf.items(), '\n') orelse return error.NoInitLine;
    var first = try rt.json_safe.parseFromSlice(std.json.Value, alloc, buf.items()[0..nl], .{});
    defer first.deinit();
    try testing.expectEqualStrings("init", first.value.object.get("subtype").?.string);

    const skills = first.value.object.get("skills").?.array.items;
    const slash = first.value.object.get("slash_commands").?.array.items;
    try testing.expect(skills.len > 0);
    try testing.expect(slash.len > 0);

    const Has = struct {
        fn in(items: []const std.json.Value, want: []const u8) bool {
            for (items) |v| {
                if (v == .string and std.mem.eql(u8, v.string, want)) return true;
            }
            return false;
        }
    };
    // A bundled skill, and the setup checkup the two documented switches
    // treat differently (see core/command_inventory.zig).
    try testing.expect(Has.in(skills, "claude-api"));
    try testing.expect(Has.in(skills, "doctor"));
    try testing.expect(Has.in(slash, "claude-api"));
    try testing.expect(Has.in(slash, "doctor"));
    // A built-in command that is not a skill.
    try testing.expect(Has.in(slash, "clear"));
}

test "LIVE headless-sdk-missed-185: --enable-auth-status emits a real auth_status message after init" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    // Deterministic credential state for the assertion below: no
    // ANTHROPIC_API_KEY, so apiKeySource() resolves to "none".
    env.setOverride("ANTHROPIC_API_KEY", "") catch unreachable;
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var rc = h.runContext();
    rc.caps.enable_auth_status = true;
    _ = try runOutput(rc, .stream_json, "hello", Sink{ .sb = &buf });

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, buf.items(), '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        try lines.append(alloc, raw);
    }
    try testing.expect(lines.items.len >= 3);

    // Line 0 is system:init; line 1 must be the real auth_status message --
    // previously no real invocation, with the flag on or off, could ever
    // produce this message at all.
    var first = try rt.json_safe.parseFromSlice(std.json.Value, alloc, lines.items[0], .{});
    defer first.deinit();
    try testing.expectEqualStrings("init", first.value.object.get("subtype").?.string);

    var auth = try rt.json_safe.parseFromSlice(std.json.Value, alloc, lines.items[1], .{});
    defer auth.deinit();
    const obj = auth.value.object;
    try testing.expectEqualStrings("auth_status", obj.get("type").?.string);
    try testing.expect(!obj.get("isAuthenticating").?.bool);
    try testing.expect(obj.get("output").?.array.items.len == 1);
    try testing.expect(std.mem.indexOf(u8, obj.get("output").?.array.items[0].string, "none") != null);
    try testing.expect(obj.get("session_id") != null);
    try testing.expect(obj.get("uuid") != null);
}

test "LIVE headless-sdk-missed-185: without --enable-auth-status, no auth_status line is emitted" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    _ = try runOutput(h.runContext(), .stream_json, "hello", Sink{ .sb = &buf });
    try testing.expect(std.mem.indexOf(u8, buf.items(), "auth_status") == null);
}

test "LIVE headless-sdk-18: a healthy MCP server reports connected and an unreachable one reports failed -- distinct values" {
    // Spawns a real subprocess as a fake MCP server (same fixture pattern as
    // mcp/client.zig's "stdio MCP fixture" test) -- skipped where python3
    // may not be reliably available (CI), same guard that test uses.
    const env = @import("../core/env.zig");
    if (env.getenv("CI") != null) return error.SkipZigTest;
    // A nonexistent-binary "server" only fails once its connect attempt
    // gives up -- bound that to a couple seconds instead of the 30s
    // production default so this test can't blow the suite's time budget.
    try env.setOverride("MCP_TIMEOUT", "2000");
    defer env.clearOverrides();

    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "mock_server.py", .data =
        \\import json, sys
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
        \\    method = msg.get("method")
        \\    if method == "initialize":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"mock","version":"0.1"}}})
        \\    elif method == "tools/list":
        \\        write_frame({"jsonrpc":"2.0","id":msg.get("id"),"result":{"tools":[]}})
    });
    const script = try test_helpers.tmpDirPath(alloc, &tmp, "mock_server.py");
    defer alloc.free(script);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    const healthy_transport = try std.fmt.allocPrint(alloc, "python3 '{s}'", .{script});
    defer alloc.free(healthy_transport);
    try h.mcp.add("healthy", healthy_transport);
    try h.mcp.add("broken", "/no/such/binary-zcode-test-fixture-xyz");

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };
    _ = try runOutput(h.runContext(), .stream_json, "hello", Sink{ .sb = &buf });

    var it = std.mem.splitScalar(u8, buf.items(), '\n');
    const init_line = it.next().?;
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, init_line, .{});
    defer parsed.deinit();
    const servers = parsed.value.object.get("mcp_servers").?.array.items;
    try testing.expectEqual(@as(usize, 2), servers.len);

    var healthy_status: ?[]const u8 = null;
    var broken_status: ?[]const u8 = null;
    for (servers) |s| {
        const name = s.object.get("name").?.string;
        const status = s.object.get("status").?.string;
        if (std.mem.eql(u8, name, "healthy")) healthy_status = status;
        if (std.mem.eql(u8, name, "broken")) broken_status = status;
    }

    // The core acceptance bar: DISTINCT status values for a healthy vs an
    // unreachable server -- previously "pending" was the only value any
    // real invocation could ever produce, for every server, always.
    try testing.expect(!std.mem.eql(u8, healthy_status.?, broken_status.?));
    try testing.expectEqualStrings("connected", healthy_status.?);
    try testing.expectEqualStrings("failed", broken_status.?);
}

test "LIVE headless-sdk-15: --prompt-suggestions emits a prompt_suggestion line after result" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    var rc = h.runContext();
    rc.caps.prompt_suggestions = true;

    _ = try runOutput(rc, .stream_json, "hello", Sink{ .sb = &buf });

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, buf.items(), '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        try lines.append(alloc, raw);
    }
    // init, ..., result, prompt_suggestion -- the suggestion line is LAST,
    // strictly after the result line the acceptance test names.
    try testing.expect(lines.items.len >= 3);

    var second_to_last = try rt.json_safe.parseFromSlice(std.json.Value, alloc, lines.items[lines.items.len - 2], .{});
    defer second_to_last.deinit();
    try testing.expectEqualStrings("result", second_to_last.value.object.get("type").?.string);

    var last = try rt.json_safe.parseFromSlice(std.json.Value, alloc, lines.items[lines.items.len - 1], .{});
    defer last.deinit();
    try testing.expectEqualStrings("prompt_suggestion", last.value.object.get("type").?.string);
    try testing.expect(last.value.object.get("suggestion").?.string.len > 0);
    try testing.expect(last.value.object.get("uuid") != null);
    try testing.expect(last.value.object.get("session_id") != null);
}

test "LIVE headless-sdk-15: without --prompt-suggestions, no prompt_suggestion line is emitted" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    _ = try runOutput(h.runContext(), .stream_json, "hello", Sink{ .sb = &buf });
    try testing.expect(std.mem.indexOf(u8, buf.items(), "prompt_suggestion") == null);
}

test "headless-sdk-15: derivePromptSuggestion reflects the real turn content" {
    // A failed tool call -> ask to fix it.
    const failed = [_]ToolEvent{.{ .tool_use_id = @constCast("t1"), .name = @constCast("Bash"), .input_json = @constCast("{}"), .output_text = @constCast("boom"), .denied = false, .is_error = true, .usage = null, .message_id = &.{} }};
    try testing.expectEqualStrings("Can you fix the error from the last command and try again?", derivePromptSuggestion("done", &failed));

    // A successful edit -> ask to verify.
    const edited = [_]ToolEvent{.{ .tool_use_id = @constCast("t2"), .name = @constCast("Write"), .input_json = @constCast("{}"), .output_text = @constCast("ok"), .denied = false, .is_error = false, .usage = null, .message_id = &.{} }};
    try testing.expectEqualStrings("Can you run the tests to confirm that change works?", derivePromptSuggestion("done", &edited));

    // A non-edit, non-error tool call (e.g. a read) -> generic next-step ask.
    const read = [_]ToolEvent{.{ .tool_use_id = @constCast("t3"), .name = @constCast("Read"), .input_json = @constCast("{}"), .output_text = @constCast("contents"), .denied = false, .is_error = false, .usage = null, .message_id = &.{} }};
    try testing.expectEqualStrings("What should we do next?", derivePromptSuggestion("done", &read));

    // No tool calls, final text is a question -> affirmative answer.
    try testing.expectEqualStrings("Yes, please go ahead.", derivePromptSuggestion("Should I proceed?", &.{}));

    // No tool calls, no question -> generic fallback.
    try testing.expectEqualStrings("What should we do next?", derivePromptSuggestion("All done.", &.{}));
}

test "LIVE: stream-json input drives a turn and emits a can_use_tool control_request; allow lets the tool run" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    // Force the mock to emit a `shell` tool call (always-loaded, needs
    // permission) regardless of whether the tmp cwd is a git repo, so the
    // permission gate reliably fires and reaches the relay. Capped at 2 turns
    // so the repeating tool call does not loop forever.
    try env.setOverride(
        "ZCODE_MOCK_RESPONSE",
        "{\"assistant\":\"running a command\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo hi\"}}]}",
    );
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    // Force `manual` approval so a MEDIUM-risk shell call is NOT auto-approved
    // by the default tiered-auto tier logic -- it must reach the relay.
    alloc.free(h.cfg.approval_mode);
    h.cfg.approval_mode = try alloc.dupe(u8, "manual");

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    host.decision = "allow";
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"run echo hi\"}}");

    var rc = h.runContext();
    rc.caps.max_turns = 2;
    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(rc, &host, &host, .json);
    defer session.deinit();
    try session.run();

    // The CLI emitted a can_use_tool control_request and the host answered it.
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"subtype\":\"can_use_tool\"") != null);
    try testing.expect(host.answered >= 1);

    // headless-sdk-01: the can_use_tool request carries the REAL dispatched
    // tool name/input, never the old hardcoded "\"tool_name\":\"\",\"input\":{}".
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"tool_name\":\"\"") == null);
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"command\":\"echo hi\"") != null);

    // A `result` line came back for the turn.
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"type\":\"result\"") != null);

    // headless-sdk-07: the tool call was allowed (not denied), so this turn's
    // permission_denials is empty.
    if (std.mem.indexOf(u8, host.out.items, "\"type\":\"result\"")) |at| {
        const rest = host.out.items[at..];
        const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        try testing.expect(std.mem.indexOf(u8, rest[0..line_end], "\"permission_denials\":[]") != null);
    }
}

test "LIVE: a deny control_response drives the gate to block the tool" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try env.setOverride(
        "ZCODE_MOCK_RESPONSE",
        "{\"assistant\":\"running a command\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo hi\"}}]}",
    );
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    alloc.free(h.cfg.approval_mode);
    h.cfg.approval_mode = try alloc.dupe(u8, "manual");

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    host.decision = "deny"; // the host denies the permission
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"run echo hi\"}}");

    var rc = h.runContext();
    rc.caps.max_turns = 2;
    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(rc, &host, &host, .json);
    defer session.deinit();
    try session.run();

    // The relay emitted the can_use_tool request and the host answered (deny);
    // the gate honored the deny so the tool did not execute. A `result` line
    // still comes back (the turn completes after the denial).
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"subtype\":\"can_use_tool\"") != null);
    try testing.expect(host.answered >= 1);
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"type\":\"result\"") != null);

    // headless-sdk-07: the denied call surfaces in permission_denials with
    // the real tool_name and `tool_input` (not the old `tool_use_input` key).
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"permission_denials\":[{") != null);
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"tool_input\":{\"command\":\"echo hi\"}") != null);
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"tool_use_input\"") == null);
}

test "LIVE: headless-sdk-16 -- commands_changed fires only after a real mid-session skill-list change" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    // Two plain no-tool-call turns -- the point is the skill list, not the
    // model's own text.
    try env.setOverride("ZCODE_MOCK_RESPONSE", "{\"assistant\":\"ok\",\"tool_calls\":[]}");
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"turn one\"}}");

    const rc = h.runContext();
    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(rc, &host, &host, .json);
    defer session.deinit();
    try session.run();

    // Turn 1 only seeds the baseline (nothing to have changed from yet).
    try testing.expect(std.mem.indexOf(u8, host.out.items, "commands_changed") == null);
    const out_len_after_turn_one = host.out.items.len;

    // Simulate a tool call having added a new skill mid-session (the
    // reference's own cited example: "skills discovered dynamically as the
    // agent works in a subdirectory") -- write it directly rather than
    // scripting a Write tool call, since the mechanism under test is the
    // POST-TURN detection, not the write itself.
    var cwd_dir = try std.Io.Dir.cwd().openDir(rt.io, root, .{});
    defer cwd_dir.close(rt.io);
    try cwd_dir.createDirPath(rt.io, ".zcode/skills/discovered-skill");
    try cwd_dir.writeFile(rt.io, .{
        .sub_path = ".zcode/skills/discovered-skill/SKILL.md",
        .data = "---\nname: discovered-skill\ndescription: found mid-session\n---\nBody.\n",
    });

    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"turn two\"}}");
    try session.run();

    const turn_two_output = host.out.items[out_len_after_turn_one..];
    try testing.expect(std.mem.indexOf(u8, turn_two_output, "\"type\":\"system\",\"subtype\":\"commands_changed\"") != null);
    try testing.expect(std.mem.indexOf(u8, turn_two_output, "discovered-skill") != null);
}

test "headless-sdk-12: --await-initialize errors instead of starting a turn when the first line is a plain user message" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    h.cfg.await_initialize = true;

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"turn one\"}}");

    const rc = h.runContext();
    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(rc, &host, &host, .json);
    defer session.deinit();

    try testing.expectError(error.AwaitInitializeFailed, session.run());
    // The turn never ran: no `result` (or anything else) was ever written.
    try testing.expectEqualStrings("", host.out.items);
}

test "headless-sdk-12: --await-initialize errors on EOF before any line arrives" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    h.cfg.await_initialize = true;

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    // No queued lines at all -> immediate EOF.

    const rc = h.runContext();
    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(rc, &host, &host, .json);
    defer session.deinit();

    try testing.expectError(error.AwaitInitializeFailed, session.run());
}

test "headless-sdk-12: --await-initialize errors on a malformed-JSON first line" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    h.cfg.await_initialize = true;

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{not json");

    const rc = h.runContext();
    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(rc, &host, &host, .json);
    defer session.deinit();

    try testing.expectError(error.AwaitInitializeFailed, session.run());
}

test "headless-sdk-12: --await-initialize accepts a genuine initialize control_request as the first line, then proceeds normally" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try env.setOverride("ZCODE_MOCK_RESPONSE", "{\"assistant\":\"ok\",\"tool_calls\":[]}");
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    h.cfg.await_initialize = true;

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"control_request\",\"request_id\":\"init-1\",\"request\":{\"subtype\":\"initialize\"}}");
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"turn one\"}}");

    const rc = h.runContext();
    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(rc, &host, &host, .json);
    defer session.deinit();

    try session.run();

    // The initialize control_request got its own control_response...
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"request_id\":\"init-1\"") != null);
    // ...and the turn that followed actually ran (a result line was emitted).
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"type\":\"result\"") != null);
}

test "LIVE headless-sdk-missed-183: initialize.systemPrompt/appendSystemPrompt genuinely mutate the live session (not a silent drop)" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try env.setOverride("ZCODE_MOCK_RESPONSE", "{\"assistant\":\"ok\",\"tool_calls\":[]}");
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    // Before: the fields an SDK host's initialize is supposed to override
    // start empty (this fixture's default Config never sets them).
    try testing.expectEqualStrings("", h.cfg.system_prompt_override);
    try testing.expectEqualStrings("", h.cfg.append_system_prompt);

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue(
        "{\"type\":\"control_request\",\"request_id\":\"init-1\",\"request\":{\"subtype\":\"initialize\"," ++
            "\"systemPrompt\":\"You are a terse bot.\",\"appendSystemPrompt\":\"Always answer in one word.\"}}",
    );
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"turn one\"}}");

    const rc = h.runContext();
    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(rc, &host, &host, .json);
    defer session.deinit();
    try session.run();

    // The control_response for `initialize` succeeded...
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"request_id\":\"init-1\"") != null);
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"subtype\":\"success\"") != null);
    // ...and, unlike before this fix, the LIVE Config this session's turns
    // actually read from (prompt_engine.build() / prompt_helpers.zig, both
    // proven elsewhere to consume these exact fields on every turn) now
    // carries the host's real values -- not silently dropped.
    try testing.expectEqualStrings("You are a terse bot.", h.cfg.system_prompt_override);
    try testing.expectEqualStrings("Always answer in one word.", h.cfg.append_system_prompt);
    // And the turn that followed still ran to completion.
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"type\":\"result\"") != null);
}

test "LIVE: stream-json control_request set_model mutates the live runtime and replies success" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    // A user turn (to build the runtime), then a set_model control_request.
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}");
    host.decision = "deny"; // deny the mock's tool so the turn ends quickly
    try host.queue("{\"type\":\"control_request\",\"request_id\":\"r-model\",\"request\":{\"subtype\":\"set_model\",\"model\":\"swapped-model\"}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    // The set_model produced a success control_response for r-model.
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"request_id\":\"r-model\"") != null);
    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"subtype\":\"success\"") != null);
    // The live runtime's active model was swapped.
    try testing.expect(session.runtime != null);
    try testing.expectEqualStrings("swapped-model", session.runtime.?.active_model);
}

test "LIVE: a user message's top-level uuid is echoed as user_message_uuid (missed-186)" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"user\",\"uuid\":\"client-side-uuid-1\",\"message\":{\"role\":\"user\",\"content\":\"hi\"}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    try testing.expect(std.mem.indexOf(u8, host.out.items, "\"user_message_uuid\":\"client-side-uuid-1\"") != null);
}

test "LIVE: stream-json control_request mcp_status replies success with an mcpServers array (headless-sdk-11)" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"control_request\",\"request_id\":\"r-mcp\",\"request\":{\"subtype\":\"mcp_status\"}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, host.out.items, "\n"), .{});
    defer parsed.deinit();
    const resp = parsed.value.object.get("response").?.object;
    try testing.expectEqualStrings("success", resp.get("subtype").?.string);
    try testing.expectEqualStrings("r-mcp", resp.get("request_id").?.string);
    // No configured MCP servers in this fixture -> an empty array, not an
    // "unsupported subtype" error (the previous behavior).
    try testing.expectEqual(@as(usize, 0), resp.get("response").?.object.get("mcpServers").?.array.items.len);
}

test "LIVE headless-sdk-11: rewind_files with an unknown user_message_id errors, naming it" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"control_request\",\"request_id\":\"r-rw\",\"request\":{\"subtype\":\"rewind_files\",\"user_message_id\":\"no-such-id\"}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, host.out.items, "\n"), .{});
    defer parsed.deinit();
    const resp = parsed.value.object.get("response").?.object;
    try testing.expectEqualStrings("error", resp.get("subtype").?.string);
    try testing.expect(std.mem.indexOf(u8, resp.get("error").?.string, "no-such-id") != null);
}

test "LIVE headless-sdk-11: rewind_files missing user_message_id errors" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"control_request\",\"request_id\":\"r-rw2\",\"request\":{\"subtype\":\"rewind_files\"}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, host.out.items, "\n"), .{});
    defer parsed.deinit();
    const resp = parsed.value.object.get("response").?.object;
    try testing.expectEqualStrings("error", resp.get("subtype").?.string);
    try testing.expect(std.mem.indexOf(u8, resp.get("error").?.string, "user_message_id") != null);
}

test "LIVE headless-sdk-11: rewind_files dry_run reports without mutating history" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try env.setOverride("ZCODE_MOCK_RESPONSE", "{\"assistant\":\"ok\",\"tool_calls\":[]}");
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    // A real turn, tagged with a client-supplied uuid (the reference's
    // actual `user_message_id` semantics -- missed-186), then a dry-run
    // rewind_files naming it.
    try host.queue("{\"type\":\"user\",\"uuid\":\"client-uuid-dry\",\"message\":{\"role\":\"user\",\"content\":\"turn one\"}}");
    try host.queue("{\"type\":\"control_request\",\"request_id\":\"r-rw3\",\"request\":{\"subtype\":\"rewind_files\",\"user_message_id\":\"client-uuid-dry\",\"dry_run\":true}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    const history_len_after = session.runtime.?.history.len();
    try testing.expect(history_len_after > 0);

    // Find the rewind_files control_response specifically (the output also
    // carries the turn's own assistant/result lines).
    var it = std.mem.splitScalar(u8, host.out.items, '\n');
    var found = false;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, "\"request_id\":\"r-rw3\"") == null) continue;
        found = true;
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const resp = parsed.value.object.get("response").?.object;
        try testing.expectEqualStrings("success", resp.get("subtype").?.string);
        try testing.expect(resp.get("response").?.object.get("dry_run").?.bool);
        try testing.expect(std.mem.indexOf(u8, resp.get("response").?.object.get("message").?.string, "dry run") != null);
    }
    try testing.expect(found);
    // dry_run must never mutate: history is exactly as the turn left it.
    try testing.expectEqual(history_len_after, session.runtime.?.history.len());
}

test "LIVE headless-sdk-11: rewind_files with no checkpoint falls back to a real conversation-only truncation" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try env.setOverride("ZCODE_MOCK_RESPONSE", "{\"assistant\":\"ok\",\"tool_calls\":[]}");
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"user\",\"uuid\":\"client-uuid-real\",\"message\":{\"role\":\"user\",\"content\":\"turn one\"}}");
    try host.queue("{\"type\":\"control_request\",\"request_id\":\"r-rw4\",\"request\":{\"subtype\":\"rewind_files\",\"user_message_id\":\"client-uuid-real\"}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    // No checkpoint exists in this fixture (nothing ever created one), so
    // the REAL fallback path ran: the conversation was actually truncated
    // back to (and including) the user's own turn -- a genuine mutation,
    // not a canned response. Confirmed by re-checking the live runtime's
    // history length is now zero (the user turn itself, at index 0, was the
    // rewind target and got dropped along with everything after it).
    try testing.expectEqual(@as(usize, 0), session.runtime.?.history.len());

    var it = std.mem.splitScalar(u8, host.out.items, '\n');
    var found = false;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, "\"request_id\":\"r-rw4\"") == null) continue;
        found = true;
        var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const resp = parsed.value.object.get("response").?.object;
        try testing.expectEqualStrings("success", resp.get("subtype").?.string);
        try testing.expect(!resp.get("response").?.object.get("dry_run").?.bool);
        try testing.expect(std.mem.indexOf(u8, resp.get("response").?.object.get("message").?.string, "no checkpoint found") != null);
    }
    try testing.expect(found);
}

// ── bench-r27: /output-style answered by a non-interactive run ─────────────
//
// output-styles, "Change your output style": "`/output-style <style>` ... also
// works in non-interactive mode and Agent SDK sessions", and "The command and
// both menus save your choice to `.claude/settings.local.json` at the local
// project level."
//
// Before this, `runTurn` resolved custom commands and skills only, so the text
// `/output-style concise` was sent to the model: one request spent to have the
// style not change, and nothing written to disk.

test "LIVE bench-r27: a headless /output-style selects the style, saves it, and sends nothing" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    // Pin HOME into the tmp tree so the developer's own ~/.claude cannot
    // resolve a same-named style, or receive the write.
    try tmp.dir.createDirPath(rt.io, "home");
    const home = try test_helpers.tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    try env_mod.setOverride("HOME", home);
    defer env_mod.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    // Lower case on the way in -- "The /output-style command ignores case".
    _ = try runOutput(h.runContext(), .json, "/output-style concise", Sink{ .sb = &buf });

    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, alloc, buf.items(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("success", parsed.value.object.get("subtype").?.string);
    // The command's own answer is the run's result...
    try testing.expect(std.mem.indexOf(
        u8,
        parsed.value.object.get("result").?.string,
        "Concise",
    ) != null);
    // ...and it cost no conversation turn at all. `num_turns` is the
    // observable a scripted caller has for "the model was not asked".
    try testing.expectEqual(@as(i64, 0), parsed.value.object.get("num_turns").?.integer);

    // Canonical capitalisation in the local settings file, which is where the
    // docs say the choice is saved and where `config_parse` reads it back.
    const settings_path = try std.fs.path.join(alloc, &.{ root, ".claude", "settings.local.json" });
    defer alloc.free(settings_path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, settings_path, alloc, .limited(64 * 1024));
    defer alloc.free(body);
    var settings = try rt.json_safe.parseFromSlice(std.json.Value, alloc, body, .{});
    defer settings.deinit();
    try testing.expectEqualStrings("Concise", settings.value.object.get("outputStyle").?.string);
}

test "bench-r27: builtinCommandAnswer owns /output-style and nothing else" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.createDirPath(rt.io, "home");
    const home = try test_helpers.tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    try env_mod.setOverride("HOME", home);
    defer env_mod.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    var runtime = try buildRuntime(h.runContext());
    defer runtime.deinit();

    // zcode's own spellings reach the same arm as the reference name, via the
    // table the REPL dispatch already goes through.
    for ([_][]const u8{ "/output-style learning", "/style learning", "/STYLE learning" }) |cmd| {
        const answer = (try builtinCommandAnswer(alloc, &runtime, cmd)).?;
        defer alloc.free(answer);
        try testing.expect(std.mem.indexOf(u8, answer, "Learning") != null);
        // The session itself switched, not just the file.
        try testing.expectEqualStrings("Learning", runtime.output_style);
    }

    // No argument: "the command lists the styles you can pick and marks the
    // current one".
    {
        const listing = (try builtinCommandAnswer(alloc, &runtime, "/output-style")).?;
        defer alloc.free(listing);
        try testing.expect(std.mem.indexOf(u8, listing, "Concise") != null);
        try testing.expect(std.mem.indexOf(u8, listing, "Proactive") != null);
        try testing.expect(std.mem.indexOf(u8, listing, "* Learning") != null);
    }

    // A name that matches nothing is reported, not forwarded: the command ran
    // and its argument was wrong.
    {
        const miss = (try builtinCommandAnswer(alloc, &runtime, "/output-style zzz-nope")).?;
        defer alloc.free(miss);
        try testing.expect(std.mem.indexOf(u8, miss, "not found") != null);
        // And the session kept the style it had.
        try testing.expectEqualStrings("Learning", runtime.output_style);
    }

    // Everything else falls through, so an unmatched `/name` keeps reaching
    // the expansion resolver and then the model as ordinary text.
    for ([_][]const u8{
        "/bench-no-such-command-7f31 summarise the repository",
        "/model opus",
        "/usr/bin/env is missing -- why?",
        "not a command at all",
        "",
    }) |text| {
        try testing.expect((try builtinCommandAnswer(alloc, &runtime, text)) == null);
    }

    // A MULTI-LINE prompt that merely opens with the command is prose, not an
    // invocation: `parse` splits on the first space, so the whole tail would
    // otherwise be read as the style name.
    try testing.expect((try builtinCommandAnswer(
        alloc,
        &runtime,
        "/output-style concise\nand then explain the build graph",
    )) == null);
}

test "LIVE bench-r27: --disable-slash-commands sends /output-style to the model instead" {
    // cli-flags-15: "Disable all skills and commands for this session." The
    // built-in dispatch is gated on exactly the same terms as the custom
    // command expansion, so with the flag set the text is user prose -- and,
    // critically, nothing is written to the settings file.
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.createDirPath(rt.io, "home");
    const home = try test_helpers.tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("ZCODE_MOCK_RESPONSE", "ok");
    defer env_mod.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    h.cfg.disable_slash_commands = true;

    var buf = std_io.StringBuilder.init(alloc);
    defer buf.deinit();
    const Sink = struct {
        sb: *std_io.StringBuilder,
        fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.sb.appendSlice(bytes);
        }
    };

    _ = try runOutput(h.runContext(), .json, "/output-style concise", Sink{ .sb = &buf });

    const settings_path = try std.fs.path.join(alloc, &.{ root, ".claude", "settings.local.json" });
    defer alloc.free(settings_path);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().readFileAlloc(rt.io, settings_path, alloc, .limited(1024)),
    );
}

/// Return the `result` line out of a stream-json/json transcript, so an
/// assertion about the RUN's answer cannot be satisfied by some other line
/// (`system/init` publishes the command inventory, for one).
fn resultLineIn(transcript: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, transcript, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"type\":\"result\"") != null) return line;
    }
    return null;
}

test "bench-r27 fix-up: an Agent SDK stream-json session answers /output-style itself" {
    // The second of the two shapes output-styles names: "`/output-style
    // <style>` ... also works in non-interactive mode and Agent SDK
    // sessions". An SDK host drives `StreamSession`, whose turns go through
    // `runTurnOnRuntime` -- a different function from the single-turn
    // `runTurn`, and one that handed the prompt straight to the model, so the
    // style did not change and nothing was written to disk.
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.createDirPath(rt.io, "home");
    const home = try test_helpers.tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    try env_mod.setOverride("HOME", home);
    // The sentinel the model WOULD have replied with. Its absence from the
    // result line is this test's observable for "the model was never asked" --
    // `num_turns` below is the other half.
    try env_mod.setOverride("ZCODE_MOCK_RESPONSE", "BENCH-R27-MODEL-WAS-ASKED");
    defer env_mod.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"/output-style concise\"}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    const result_line = resultLineIn(host.out.items) orelse return error.NoResultLine;
    try testing.expect(std.mem.indexOf(u8, result_line, "BENCH-R27-MODEL-WAS-ASKED") == null);
    try testing.expect(std.mem.indexOf(u8, result_line, "Concise") != null);
    try testing.expect(std.mem.indexOf(u8, result_line, "\"num_turns\":0") != null);

    const settings_path = try std.fs.path.join(alloc, &.{ root, ".claude", "settings.local.json" });
    defer alloc.free(settings_path);
    const body = try std.Io.Dir.cwd().readFileAlloc(rt.io, settings_path, alloc, .limited(64 * 1024));
    defer alloc.free(body);
    var settings = try rt.json_safe.parseFromSlice(std.json.Value, alloc, body, .{});
    defer settings.deinit();
    try testing.expectEqualStrings("Concise", settings.value.object.get("outputStyle").?.string);
}

test "bench-r27 fix-up: --disable-slash-commands keeps a stream-json /output-style as user text" {
    // The gate is the expansion's own -- "Disable all skills and commands for
    // this session" -- on the same terms in this transport as in `runTurn`:
    // the text reaches the model and nothing is written to the settings file.
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);

    try tmp.dir.createDirPath(rt.io, "home");
    const home = try test_helpers.tmpDirPath(alloc, &tmp, "home");
    defer alloc.free(home);
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("ZCODE_MOCK_RESPONSE", "BENCH-R27-MODEL-WAS-ASKED");
    defer env_mod.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();
    h.cfg.disable_slash_commands = true;

    var host = ScriptedHost.init(alloc);
    defer host.deinit();
    try host.queue("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"/output-style concise\"}}");

    const Session = StreamSession(*ScriptedHost, *ScriptedHost);
    var session = Session.init(h.runContext(), &host, &host, .json);
    defer session.deinit();
    try session.run();

    const result_line = resultLineIn(host.out.items) orelse return error.NoResultLine;
    try testing.expect(std.mem.indexOf(u8, result_line, "BENCH-R27-MODEL-WAS-ASKED") != null);

    const settings_path = try std.fs.path.join(alloc, &.{ root, ".claude", "settings.local.json" });
    defer alloc.free(settings_path);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().readFileAlloc(rt.io, settings_path, alloc, .limited(1024)),
    );
}

test "bench-r22: a --max-budget-usd cap reaches the agent loop, not only the result builder" {
    const alloc = testing.allocator;
    const env = @import("../core/env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try test_helpers.tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    defer env.clearOverrides();

    var h = try LiveHarness.init(alloc, root);
    defer h.deinit();

    // The defect, stated as plumbing: `--max-budget-usd` was parsed into the
    // run's caps and read by the result builders ONLY, where it relabels the
    // subtype of a run that already finished with `success`. Nothing handed it
    // to the turn loop, which is the one place that can stop a run mid-flight
    // -- so the flag did not do the thing it is documented to do, "Stop the
    // run once estimated spend on API calls reaches this amount". Observed as
    // a `--max-budget-usd 0.01` run that billed an estimated $10.50 over
    // eight requests against a looping model and never mentioned the budget
    // in its result, because the no-progress guard ended the turn first and
    // the relabel only fires on a success.
    //
    // A plumbing assertion rather than a full run, because a full run cannot
    // state it on this harness: the mock provider's model has no entry in the
    // price table, so every estimate is $0 and no cap can ever trip. The
    // end-to-end arm is the `max-budget-usd-stops-the-run` bench scenario,
    // which drives a priced model through the scripted mock API.
    {
        var rc = h.runContext();
        rc.caps.max_budget_usd = 0.25;
        var runtime = try buildRuntime(rc);
        defer runtime.deinit();
        try testing.expect(runtime.max_budget_usd_override != null);
        try testing.expectApproxEqAbs(@as(f64, 0.25), runtime.max_budget_usd_override.?, 1e-9);
    }

    // And no cap means no override, so a run without the flag keeps whatever
    // the settings file says instead of inheriting a zero that would read as
    // "capped at nothing".
    {
        const rc = h.runContext();
        try testing.expect(rc.caps.max_budget_usd == null);
        var runtime = try buildRuntime(rc);
        defer runtime.deinit();
        try testing.expect(runtime.max_budget_usd_override == null);
    }
}
