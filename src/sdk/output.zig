//! sdk-headless-02: `--output-format text|json|stream-json` selector and the
//! NDJSON serializers behind it.
//!
//! Three formats, matching Claude Code's `--output-format`:
//!   - text        : the existing human-readable rendering (the caller routes
//!                    to the `run` path; this module does not serialize text).
//!   - json        : a single SDK `result` message (one JSON object).
//!   - stream-json : realtime NDJSON of every SDK message - `system:init`
//!                    first, then the final `result` - each on its own line.
//!                    Requires `--verbose`, matching the reference.
//!
//! Reference behavior + file:line:
//!   main.tsx:976   Option('--output-format <format>').choices(['text','json','stream-json'])
//!   cli/print.ts:917  switch(options.outputFormat)
//!   cli/print.ts:787  requires --verbose for stream-json
//!
//! Design choice: the SDK `result`/`system:init` *shapes* live here (rather
//! than borrowing a not-yet-built sdk/messages.zig) so this module is
//! self-contained and unit-testable against a hand-built result struct. When
//! the dedicated message module lands (sdk-headless-07), these serializers can
//! delegate to it; the wire shape is the contract and is pinned by tests here.
//!
//! NDJSON safety: `std.json.fmt` escapes per the JSON spec but emits raw
//! U+2028 / U+2029 (legal JSON, but they break some NDJSON line readers). We
//! run every rendered line through `parse_helpers.appendNdjsonSafe`, which
//! rewrites those two code points to ` ` / ` `. The blessed JSON
//! path therefore always produces NDJSON that a strict line parser accepts.

const std = @import("std");
const std_io = @import("../core/std_io.zig");
/// The one JSON-text encoder, shared with the provider request path: every
/// string on this wire has to be valid JSON AND valid UTF-8, because
/// `sdk/stdout_guard.zig` diverts any line that is not and the host loses the
/// event. See `writeJsonString` below.
const json_text = @import("../core/json_text.zig");
const parse_helpers = @import("../core/parse_helpers.zig");

/// The three `--output-format` choices. `stream_json` is spelled with an
/// underscore in Zig but parses from / renders to the hyphenated wire token
/// `stream-json`.
pub const OutputFormat = enum {
    text,
    json,
    stream_json,

    /// Render back to the wire token (hyphenated for stream-json).
    pub fn toString(self: OutputFormat) []const u8 {
        return switch (self) {
            .text => "text",
            .json => "json",
            .stream_json => "stream-json",
        };
    }

    /// Parse a raw `--output-format` value. Accepts `text`, `json`,
    /// `stream-json`. Returns error.UnknownOutputFormat for anything else,
    /// after printing a usage line in the style of args.zig's other format
    /// flags so the caller can fail fast.
    pub fn parse(value: []const u8) error{UnknownOutputFormat}!OutputFormat {
        if (std.mem.eql(u8, value, "text")) return .text;
        if (std.mem.eql(u8, value, "json")) return .json;
        if (std.mem.eql(u8, value, "stream-json")) return .stream_json;
        std_io.stderrWriter().print(
            "error: --output-format: unknown format '{s}'. Valid formats: text, json, stream-json.\n",
            .{value},
        ) catch {};
        return error.UnknownOutputFormat;
    }
};

/// stream-json requires `--verbose`, matching the reference (print.ts:787).
/// Returns error.StreamJsonRequiresVerbose (after a usage line) when the
/// selected format is stream-json but verbose is not set. text/json never
/// require verbose.
pub fn validateVerboseGate(format: OutputFormat, verbose: bool) error{StreamJsonRequiresVerbose}!void {
    if (format == .stream_json and !verbose) {
        std_io.stderrWriter().print(
            "error: --output-format stream-json requires --verbose.\n",
            .{},
        ) catch {};
        return error.StreamJsonRequiresVerbose;
    }
}

/// headless-sdk-14: `--forward-subagent-text` is only meaningful with
/// `--print` and `--output-format=stream-json` -- without stream-json there
/// is no NDJSON channel to carry the extra `assistant`/`user` lines on, and
/// without `--print` there is no headless turn to forward from at all.
/// Message text matches the reference's own validation error verbatim
/// (cc_strings.txt: "Error: --forward-subagent-text requires --print and
/// --output-format=stream-json.").
pub fn validateForwardSubagentTextGate(print: bool, format: OutputFormat, forward_subagent_text: bool) error{ForwardSubagentTextRequiresStreamJson}!void {
    if (forward_subagent_text and !(print and format == .stream_json)) {
        std_io.stderrWriter().print(
            "Error: --forward-subagent-text requires --print and --output-format=stream-json.\n",
            .{},
        ) catch {};
        return error.ForwardSubagentTextRequiresStreamJson;
    }
}

/// headless-sdk-15: `--prompt-suggestions` is only meaningful in stream-json
/// output (a `prompt_suggestion` line inserted after `result` would break the
/// single-JSON-object contract of `--output-format json`), matching the
/// reference's own gate verbatim ("Error: --prompt-suggestions requires
/// --print and --output-format=stream-json (prompt_suggestion messages are
/// only surfaced in stream-json output).").
pub fn validatePromptSuggestionsGate(print: bool, format: OutputFormat, prompt_suggestions: bool) error{PromptSuggestionsRequiresStreamJson}!void {
    if (prompt_suggestions and !(print and format == .stream_json)) {
        std_io.stderrWriter().print(
            "Error: --prompt-suggestions requires --print and --output-format=stream-json.\n",
            .{},
        ) catch {};
        return error.PromptSuggestionsRequiresStreamJson;
    }
}

/// `--include-partial-messages` is only meaningful in stream-json output: the
/// flag's whole job is to emit extra `stream_event` lines, and a
/// `stream_event` line interleaved into `--output-format json` would break
/// that format's single-JSON-object contract.
///
/// The CLI flag table states the requirement outright ("Requires --print and
/// --output-format stream-json"), and the headless page states when it must
/// be enforced: "If you pass an invalid flag, Claude Code reports the error
/// to stderr before the run starts." zcode accepted the combination silently
/// instead -- the run made its model request, printed a normal `json`
/// envelope and exited 0, so the one thing the flag was asked for (partial
/// messages) was the one thing that did not happen, and nothing said so.
/// Refusing BEFORE any request is what makes the failure visible rather than
/// just unhelpful, and it is the same shape as the three gates above.
pub fn validatePartialMessagesGate(print: bool, format: OutputFormat, include_partial_messages: bool) error{PartialMessagesRequiresStreamJson}!void {
    if (include_partial_messages and !(print and format == .stream_json)) {
        std_io.stderrWriter().print(
            "Error: --include-partial-messages requires --print and --output-format=stream-json.\n",
            .{},
        ) catch {};
        return error.PartialMessagesRequiresStreamJson;
    }
}

/// cli-headless-03: `--permission-prompt-tool <mcp__server__tool>` names an
/// EXTERNAL authorizer that must gate every tool call. It is honored on the
/// SDK-transport headless paths (`--output-format json|stream-json`, or
/// `--input-format stream-json`), which is where the run context that installs
/// it is built. On the legacy plain-text `--print` path there is no such
/// context, and silently ignoring a permission hook is the worst possible
/// outcome -- a CI run believes an authorizer is gating tool calls when
/// nothing calls it -- so the flag is refused there instead of accepted.
pub fn validatePermissionPromptToolGate(
    format: OutputFormat,
    input_is_stream_json: bool,
    permission_prompt_tool: ?[]const u8,
) error{PermissionPromptToolRequiresSdkTransport}!void {
    if (permission_prompt_tool == null) return;
    if (format != .text or input_is_stream_json) return;
    std_io.stderrWriter().print(
        "error: --permission-prompt-tool requires an SDK transport: add --output-format json, " ++
            "--output-format stream-json, or --input-format stream-json.\n" ++
            "  - The named tool is the only thing authorizing tool calls, so the flag is refused " ++
            "rather than ignored.\n",
        .{},
    ) catch {};
    return error.PermissionPromptToolRequiresSdkTransport;
}

/// The result subtypes the SDK `result` message can carry. `success` is the
/// happy path; the `error_*` variants map to the headless limit flags
/// (sdk-headless-14). `subtype` strings match coreSchemas.ts.
pub const ResultSubtype = enum {
    success,
    error_during_execution,
    error_max_turns,
    error_max_budget_usd,
    error_max_structured_output_retries,

    pub fn toString(self: ResultSubtype) []const u8 {
        return switch (self) {
            .success => "success",
            .error_during_execution => "error_during_execution",
            .error_max_turns => "error_max_turns",
            .error_max_budget_usd => "error_max_budget_usd",
            .error_max_structured_output_retries => "error_max_structured_output_retries",
        };
    }

    pub fn isError(self: ResultSubtype) bool {
        return self != .success;
    }
};

/// The documented `SDKStartupFailureReason` value set: "why Claude Code
/// refused to start, so your application can offer the fix instead of a
/// retry. Claude Code sets it on the `error_during_execution` result it
/// writes before exiting on a known startup failure."
///
/// The whole set is spelled out, not just the refusals zcode can currently
/// reach, because the field's value is a closed vocabulary a host switches
/// on: a reason zcode learns to report later must use the documented spelling
/// rather than invent one, and a reader of this enum can see which refusals
/// are still unreported. Today exactly one has a call site --
/// `temp_dir_unusable`, from `main.refuseOnUnusableTempDir` -- so a host
/// switching on any other value sees no result for it rather than a guess.
pub const StartupFailureReason = enum {
    org_pin_api_key_conflict,
    provider_not_allowed,
    org_verify_failed,
    org_pin_mismatch,
    managed_settings_invalid,
    remote_settings_required_unavailable,
    gateway_signin_required,
    gateway_access_denied,
    proxy_invalid,
    temp_dir_unusable,
    cwd_unavailable,
    shell_tool_missing,
    session_held_by_background,
    worktree_resume_refused,
    worktree_unverified,
    cli_version_too_old,
    bypass_root,
    initialize_not_first,
    org_config_required_unavailable,
    org_config_refused,
    sandbox_required_unavailable,
    config_file_invalid,
    sideload_flags_disabled,

    /// The wire spelling, which is the enum tag name for every value --
    /// asserted by a test so a future rename cannot silently change the
    /// contract.
    pub fn toString(self: StartupFailureReason) []const u8 {
        return @tagName(self);
    }
};

/// The documented `SDKSessionStateChangedMessage.state` values: "`running`:
/// the session is working. `idle`: Claude Code is waiting for your next
/// prompt. `requires_action`: the session is blocked on an answer to a
/// request it sent your host, such as a permission prompt."
pub const SessionState = enum {
    running,
    idle,
    requires_action,

    pub fn toString(self: SessionState) []const u8 {
        return @tagName(self);
    }
};

/// Token usage carried in the `result.usage` object (the documented
/// `NonNullableUsage`, which is the Messages API's own snake_case usage block).
/// `cache_creation_input_tokens` / `cache_read_input_tokens` default to
/// 0 when zcode has not separately tracked prompt-cache accounting for the
/// active provider (headless-sdk-09) -- 0 is the reference's own default value
/// for a session that used no caching, not a fabricated number.
///
/// This is deliberately NOT the shape of a `result.modelUsage.<model>` entry:
/// see `ModelUsage` below, which is a different documented type with different
/// key spellings and two fields this one has no notion of.
pub const Usage = struct {
    input_tokens: usize = 0,
    output_tokens: usize = 0,
    cache_creation_input_tokens: usize = 0,
    cache_read_input_tokens: usize = 0,
};

/// One `result.modelUsage.<model>` entry -- the documented `ModelUsage` type,
/// which is a *different* schema from `result.usage` (`NonNullableUsage`)
/// even though both count the same tokens: camelCase keys rather than the
/// API's snake_case ones, a per-model `costUSD`, and the two budgeting numbers
/// (`contextWindow`, `maxOutputTokens`) that the usage block never carries.
///
/// Serializing both through one writer is what shipped the per-model entry
/// with `input_tokens`/`output_tokens` and the usage block's shape-stability
/// keys, which no documented reader of `modelUsage` looks for. Only the
/// non-optional fields of the documented type are emitted; the optional ones
/// (`thinkingTokens`, the two ephemeral cache-write splits, `canonicalModel`,
/// `provider`, `costBasis`) are omitted rather than zero-filled, because zcode
/// does not track them separately and a 0 there would be a claim, not a
/// default.
pub const ModelUsage = struct {
    input_tokens: usize = 0,
    output_tokens: usize = 0,
    cache_creation_input_tokens: usize = 0,
    cache_read_input_tokens: usize = 0,
    /// Server-side web-search calls billed to this model. zcode does not meter
    /// these separately yet, so this is the same 0 the `usage` block's
    /// `server_tool_use.web_search_requests` reports.
    web_search_requests: usize = 0,
    /// Estimated spend attributed to this model (core/cost.zig). With a single
    /// `modelUsage` entry this equals the envelope's `total_cost_usd`.
    cost_usd: f64 = 0,
    /// The model's context window in tokens, and the per-request output cap --
    /// the two numbers a caller budgeting off the breakdown needs. Both come
    /// from the run's own config, never from a guess about the model name.
    context_window: usize = 0,
    max_output_tokens: usize = 0,
};

/// Write the full reference usage-object shape (headless-sdk-09): the two
/// dynamic token counts plus the reference's zero-valued shape-stability
/// fields (`of` in cc_strings.txt) so a strict SDK consumer parsing
/// `result.usage` never hits a missing key.
fn writeUsageObject(w: *std.Io.Writer, usage: Usage) !void {
    try w.print("{{\"input_tokens\":{d},\"output_tokens\":{d}", .{ usage.input_tokens, usage.output_tokens });
    try w.print(",\"cache_creation_input_tokens\":{d},\"cache_read_input_tokens\":{d}", .{
        usage.cache_creation_input_tokens,
        usage.cache_read_input_tokens,
    });
    try w.writeAll(",\"output_tokens_details\":{\"thinking_tokens\":0}");
    try w.writeAll(",\"server_tool_use\":{\"web_search_requests\":0,\"web_fetch_requests\":0}");
    try w.writeAll(",\"service_tier\":\"standard\"");
    try w.writeAll(",\"cache_creation\":{\"ephemeral_1h_input_tokens\":0,\"ephemeral_5m_input_tokens\":0}");
    try w.writeAll(",\"inference_geo\":\"\",\"iterations\":[],\"speed\":\"standard\"}");
}

/// Write one `result.modelUsage.<model>` entry in the documented `ModelUsage`
/// shape. Every key here is non-optional in that type, so all eight are
/// emitted unconditionally -- a consumer reading the breakdown to decide
/// whether another turn fits in the window must never find the window absent.
fn writeModelUsageObject(w: *std.Io.Writer, usage: ModelUsage) !void {
    try w.print("{{\"inputTokens\":{d},\"outputTokens\":{d}", .{ usage.input_tokens, usage.output_tokens });
    try w.print(",\"cacheCreationInputTokens\":{d},\"cacheReadInputTokens\":{d}", .{
        usage.cache_creation_input_tokens,
        usage.cache_read_input_tokens,
    });
    try w.print(",\"webSearchRequests\":{d}", .{usage.web_search_requests});
    try w.print(",\"costUSD\":{d}", .{usage.cost_usd});
    try w.print(",\"contextWindow\":{d},\"maxOutputTokens\":{d}", .{
        usage.context_window,
        usage.max_output_tokens,
    });
    try w.writeAll("}");
}

/// The data behind an SDK `result` message. Hand-buildable for tests; the
/// dispatcher fills it from a `TurnResult` + runtime cost/usage/session data.
///
/// `total_cost_usd` is an *estimate* (from core/cost.zig:estimateCost), not a
/// billed figure. `duration_api_ms` may equal `duration_ms` when per-API-call
/// timing is not separately tracked - documented as an approximation rather
/// than fabricated.
pub const Result = struct {
    subtype: ResultSubtype = .success,
    session_id: []const u8 = "",
    /// The assistant's final text. Maps to the `result` field on success.
    result_text: []const u8 = "",
    /// Tool-call rounds. Maps to `num_turns`.
    num_turns: usize = 0,
    total_cost_usd: f64 = 0,
    /// CUMULATIVE token usage for the whole run: "the result message provides
    /// the cumulative estimate". Serialized as `result.usage` / the single
    /// `modelUsage` entry. Not the same quantity as `message_usage` below --
    /// see that field.
    usage: Usage = .{},
    /// Per-STEP usage of the final model response, for the `assistant` event
    /// this result's text is emitted on. Never serialized into the `result`
    /// line; it exists here because the dispatcher builds one struct per turn
    /// and the final assistant frame is emitted from it (the same reason
    /// `final_thinking` lives here).
    ///
    /// Null when the turn made no model request at all, in which case the
    /// assistant frame carries no `usage` key -- there is no step to
    /// attribute tokens to, and a zeroed block would claim there was one.
    message_usage: ?Usage = null,
    /// Stable id of the model response behind `result_text`, shared by every
    /// `assistant` event emitted from that one response. The documented
    /// de-duplication key: "all messages in that turn share the same ID, so
    /// deduplicate by ID to avoid double-counting". Empty -> the `id` key is
    /// omitted. Never serialized into the `result` line.
    message_id: []const u8 = "",
    /// The active model, used as the single `modelUsage` key.
    model: []const u8 = "",
    /// The active model's context window in tokens
    /// (`Config.model_context_window`) and the per-request output-token cap
    /// (`Config.reserved_output_tokens`), reported as the `contextWindow` /
    /// `maxOutputTokens` of this run's `modelUsage` entry. Both are
    /// configuration the run already made its requests with, not a lookup
    /// against the model name; 0 is only the hand-built-fixture default.
    model_context_window: usize = 0,
    max_output_tokens: usize = 0,
    /// Wall milliseconds the run took, and the part of that spent inside
    /// provider HTTP calls. Both are documented `SDKResultMessage` fields and
    /// both are measured (`core/metrics.zig DurationSpan`): leaving them at
    /// these defaults ships `"duration_ms":0,"duration_api_ms":0`, which tells
    /// a scripted caller the run was instantaneous.
    duration_ms: i64 = 0,
    duration_api_ms: i64 = 0,
    /// Why the turn stopped (e.g. "end_turn", "max_turns"). Empty -> omitted.
    stop_reason: []const u8 = "",
    /// The tool call a `PreToolUse` hook deferred, on the one result a
    /// `stop_reason: "tool_deferred"` turn writes.
    ///
    /// Documented: "The tool doesn't execute. The turn ends with a result
    /// carrying `stop_reason: "tool_deferred"`, and the pending tool call
    /// stays in the transcript. ... The `deferred_tool_use` field carries the
    /// tool's id, name, and input."
    ///
    /// Its own field beside `stop_reason` rather than a reuse of
    /// `permission_denials`, because a deferral is not a refusal: the host is
    /// expected to RESUME this call, which it can only do if it is told which
    /// call it is. `stop_reason` alone says a call is pending without naming
    /// it, which is the same amount of information a denial already gave.
    ///
    /// Null on every other result, so the key is absent exactly when no call
    /// is waiting. See `DeferredToolUse` for who owns its strings.
    deferred_tool_use: ?DeferredToolUse = null,
    /// HTTP status of the API failure that ended the run, when one did.
    /// Null -> the `api_error_status` key is omitted, which is what a run
    /// that never hit an API error should say. A documented
    /// SDKResultMessage field, and the only machine-readable answer to "is
    /// retrying worth anything?" -- a 429 or 529 says yes, a 400 or 401
    /// says no.
    api_error_status: ?u16 = null,
    /// Structured-output payload as raw JSON (from --json-schema), or empty.
    structured_output_json: []const u8 = "",
    /// A fresh UUIDv4 minted per result line (headless-sdk-05). Every reference
    /// `result` schema variant ends with a non-optional `uuid`; empty is only
    /// the zero-value default for hand-built test fixtures that don't care.
    uuid: []const u8 = "",
    /// Client uuid of the user message that triggered this turn
    /// (submitMessage options.uuid), stamped on the turn's first reply frame
    /// only. Optional in the reference; omitted when empty
    /// (headless-sdk-missed-186).
    user_message_uuid: []const u8 = "",
    /// headless-sdk-missed-184: the real extended-thinking text behind
    /// `result_text` (AgentRuntime.TurnResult.final_thinking), when the
    /// model returned one. Empty -> no `thinking` content block emitted;
    /// never fabricated, only ever the model's own captured reasoning_text.
    final_thinking: []const u8 = "",
    /// The failure messages behind an error subtype, serialized as the error
    /// arm's documented `errors: string[]`. The two arms of the result message
    /// differ in exactly two fields: the success arm has `result`, the error
    /// arm has `errors`, so a caller that branches on `subtype` and then reads
    /// `errors` found nothing to read.
    ///
    /// Borrowed, and empty on the success arm. A run that ended on one
    /// terminal failure (which is every error zcode reports today -- the
    /// round cap, the budget cap, the retry ceiling, a hard provider error)
    /// leaves this empty and the serializer falls back to the single
    /// `result_text` entry, so the array is never empty when there is a
    /// message; the field exists for a caller that genuinely accumulated
    /// several.
    errors: []const []const u8 = &.{},
    /// Why zcode refused to start, on the one result a startup refusal
    /// writes. Documented: "Claude Code sets it on the
    /// `error_during_execution` result it writes before exiting on a known
    /// startup failure. That result carries zeroed totals, and its `errors`
    /// array carries the failure message. The field is absent on every other
    /// result."
    ///
    /// Null on every ordinary turn, which is what keeps the "absent on every
    /// other result" half true: a host that reads the key at all is reading
    /// it to decide between offering a fix and retrying, so a zero-value
    /// default spelled onto a normal failure would send it down the wrong
    /// branch. Only `serializeStartupFailureResult` sets it.
    startup_failure_reason: ?StartupFailureReason = null,
};

/// `result.deferred_tool_use`: the pending tool call a `PreToolUse` hook's
/// `permissionDecision: "defer"` handed back to the host -- "the tool's id,
/// name, and input".
///
/// `input_json` is the call's arguments as a raw JSON object, written through
/// verbatim rather than re-encoded, so the host resumes the call with the
/// arguments the model actually sent. Empty -> the `input` key is omitted,
/// which is the honest answer for a call whose arguments could not be
/// rendered as JSON; an empty object would claim the call took none.
///
/// Ownership follows the builder's own free function, exactly as `result_text`
/// and `session_id` on `Result` do: `sdk/headless.runTurn` borrows from the
/// turn's `tool_events` (so `freeResult` frees nothing here), while
/// `session_mgmt`'s two builders own their copy (so `freeHeadlessResult` frees
/// it). Both free functions say so.
pub const DeferredToolUse = struct {
    id: []const u8,
    name: []const u8,
    input_json: []const u8 = "",
};

/// One entry in `result.permission_denials`. Mirrors SDKPermissionDenialSchema.
pub const PermissionDenial = struct {
    tool_name: []const u8,
    tool_use_id: []const u8 = "",
    /// Raw JSON of the denied tool input, or empty.
    tool_input_json: []const u8 = "",
};

/// Serialize an SDK `result` message to a single newline-terminated NDJSON
/// line. Caller owns the returned slice. `denials` may be empty.
pub fn serializeResult(
    allocator: std.mem.Allocator,
    result: Result,
    denials: []const PermissionDenial,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"result\",\"subtype\":");
    try writeJsonString(w, result.subtype.toString());
    try w.print(",\"is_error\":{}", .{result.subtype.isError()});
    try w.print(",\"num_turns\":{d}", .{result.num_turns});
    try w.print(",\"total_cost_usd\":{d}", .{result.total_cost_usd});
    try w.print(",\"duration_ms\":{d}", .{result.duration_ms});
    try w.print(",\"duration_api_ms\":{d}", .{result.duration_api_ms});

    try w.writeAll(",\"usage\":");
    try writeUsageObject(w, result.usage);

    // Single-entry modelUsage keyed by the active model. When the model is
    // unknown we still emit an empty object so the key is always present.
    //
    // The entry is NOT the `usage` object again: `ModelUsage` is its own
    // documented schema (camelCase, plus costUSD/contextWindow/maxOutputTokens
    // and without the usage block's shape-stability keys). Reusing
    // writeUsageObject here published the breakdown under key names no
    // documented consumer of `modelUsage` reads.
    try w.writeAll(",\"modelUsage\":{");
    if (result.model.len > 0) {
        try writeJsonString(w, result.model);
        try w.writeAll(":");
        try writeModelUsageObject(w, .{
            .input_tokens = result.usage.input_tokens,
            .output_tokens = result.usage.output_tokens,
            .cache_creation_input_tokens = result.usage.cache_creation_input_tokens,
            .cache_read_input_tokens = result.usage.cache_read_input_tokens,
            // One entry means the whole run's estimated spend belongs to it.
            .cost_usd = result.total_cost_usd,
            .context_window = result.model_context_window,
            .max_output_tokens = result.max_output_tokens,
        });
    }
    try w.writeAll("}");

    // permission_denials is always an array (often empty).
    try w.writeAll(",\"permission_denials\":[");
    for (denials, 0..) |d, idx| {
        if (idx != 0) try w.writeAll(",");
        try w.writeAll("{\"tool_name\":");
        try writeJsonString(w, d.tool_name);
        if (d.tool_use_id.len > 0) {
            try w.writeAll(",\"tool_use_id\":");
            try writeJsonString(w, d.tool_use_id);
        }
        if (d.tool_input_json.len > 0) {
            // ez schema: `tool_input`, not `tool_use_input` (headless-sdk-07).
            try w.writeAll(",\"tool_input\":");
            try w.writeAll(d.tool_input_json);
        }
        try w.writeAll("}");
    }
    try w.writeAll("]");

    if (result.stop_reason.len > 0) {
        try w.writeAll(",\"stop_reason\":");
        try writeJsonString(w, result.stop_reason);
    }

    // Emitted beside `stop_reason`, and only when a call is actually pending:
    // the two are read together ("stop_reason: tool_deferred" tells a host to
    // look here) and a `null` or empty object here would tell it a call is
    // waiting that it cannot name.
    if (result.deferred_tool_use) |d| {
        try w.writeAll(",\"deferred_tool_use\":{\"id\":");
        try writeJsonString(w, d.id);
        try w.writeAll(",\"name\":");
        try writeJsonString(w, d.name);
        if (d.input_json.len > 0) {
            try w.writeAll(",\"input\":");
            try w.writeAll(d.input_json);
        }
        try w.writeAll("}");
    }

    if (result.structured_output_json.len > 0) {
        try w.writeAll(",\"structured_output\":");
        try w.writeAll(result.structured_output_json);
    }

    if (result.api_error_status) |status| {
        try w.print(",\"api_error_status\":{d}", .{status});
    }

    // `result` is emitted on EVERY outcome, and an error subtype additionally
    // repeats the text under `error`.
    //
    // Documented (headless): "When a failure happens inside the run, such as
    // missing authentication, Claude Code prints the failure as the result on
    // stdout." Emitting only `error` on the failure arm meant the field every
    // consumer reads to find out what happened was absent exactly when
    // something had happened -- a script doing `jq -r .result` got `null` for
    // a failed run and the real message was on stderr, outside the JSON
    // contract. `error` stays because SDKResultErrorSchema names it.
    try w.writeAll(",\"result\":");
    try writeJsonString(w, result.result_text);
    if (result.subtype.isError()) {
        try w.writeAll(",\"error\":");
        try writeJsonString(w, result.result_text);
        // `errors: string[]` is the error arm's own documented field -- the
        // one the success arm does not have, and the array form a consumer
        // iterates. It is always written on this arm, even empty, so
        // `for (r.errors)` is safe on any failed run. With no accumulated
        // list, the run's single terminal message (the same text `error`
        // carries) is that list: an empty array next to a populated `error`
        // would say the run failed for no stated reason.
        try w.writeAll(",\"errors\":[");
        if (result.errors.len > 0) {
            for (result.errors, 0..) |msg, idx| {
                if (idx != 0) try w.writeAll(",");
                try writeJsonString(w, msg);
            }
        } else if (result.result_text.len > 0) {
            try writeJsonString(w, result.result_text);
        }
        try w.writeAll("]");
        // Only ever on this arm, and only when a startup refusal set it: the
        // documented field is "absent on every other result".
        if (result.startup_failure_reason) |reason| {
            try w.writeAll(",\"startup_failure_reason\":");
            try writeJsonString(w, reason.toString());
        }
    }

    if (result.session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, result.session_id);
    }
    if (result.user_message_uuid.len > 0) {
        try w.writeAll(",\"user_message_uuid\":");
        try writeJsonString(w, result.user_message_uuid);
    }
    // Every reference result schema variant ends with a non-optional `uuid`
    // (headless-sdk-05); always emit the key even when the caller left it
    // empty (hand-built test fixtures).
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, result.uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// Serialize the one `result` line a startup refusal writes before exiting:
/// the documented `error_during_execution` arm with `startup_failure_reason`
/// set, zeroed totals, and the refusal message in `errors`.
///
/// Why this exists as its own entry point rather than a hand-built `Result`
/// at each refusal site: the three things the docs pin about this line are
/// exactly the three a refusal site is likely to get wrong. The totals must
/// be ZERO (a refused session billed nothing and ran no turn, and a host
/// summing `total_cost_usd` across results must not pick up a guess), the
/// subtype must be `error_during_execution` whatever the reason is, and the
/// message must appear in `errors` and not only on stderr -- the whole point
/// of `CLAUDE_CODE_STARTUP_FAILURE_RESULTS` being that a pipeline no longer
/// has to scrape stderr text. Routing through `serializeResult` keeps the
/// line shape-identical to every other result a consumer already parses.
///
/// `session_id` is whatever id the refused session had been assigned, or
/// empty when the refusal came before one existed -- never invented.
pub fn serializeStartupFailureResult(
    allocator: std.mem.Allocator,
    reason: StartupFailureReason,
    message: []const u8,
    session_id: []const u8,
    uuid: []const u8,
) ![]u8 {
    const errors = [_][]const u8{message};
    return serializeResult(allocator, .{
        .subtype = .error_during_execution,
        .session_id = session_id,
        .result_text = message,
        .errors = errors[0..],
        .startup_failure_reason = reason,
        .uuid = uuid,
        // Everything else stays at its zero value on purpose: num_turns,
        // total_cost_usd, the two durations and the whole usage block.
    }, &.{});
}

/// Serialize a `system`/`session_state_changed` message
/// (`SDKSessionStateChangedMessage`): "Emitted when Claude Code reports the
/// session's state. ... Claude Code can report the same state more than once,
/// so read a message as the session's current state rather than as a
/// transition."
///
/// This is the signal a host uses to tell "still working" from "waiting for
/// you" without parsing partial message deltas. Caller owns the returned
/// newline-terminated slice.
pub fn serializeSessionStateChanged(
    allocator: std.mem.Allocator,
    state: SessionState,
    session_id: []const u8,
    uuid: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"system\",\"subtype\":\"session_state_changed\",\"state\":");
    try writeJsonString(w, state.toString());
    try w.writeAll(",\"session_id\":");
    try writeJsonString(w, session_id);
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// One entry in `system:init.mcp_servers` (headless-sdk-10/18). `status` is a
/// free-form string; zcode reports "connected" (a live session exists) or
/// "pending" (configured but not yet connected) -- it does not distinguish a
/// hard connection failure from "not yet attempted" the way the reference's
/// richer per-type mapping does.
pub const McpServerInfo = struct {
    name: []const u8,
    status: []const u8 = "pending",
};

/// One entry in `system:init.mcp_server_errors`: a `--mcp-config` (or scoped
/// config) entry that validation SKIPPED. Documented as "each with `name`,
/// `type`, and `message`. `type` is a skip category such as `unknown_type`,
/// `url_missing_type`, `invalid_config`, or `reserved_name` ... Affected
/// servers are absent from `mcp_servers`. The key is omitted when there are
/// no errors, so a CI gate can fail on a non-empty array".
pub const McpServerErrorInfo = struct {
    name: []const u8,
    type: []const u8,
    message: []const u8 = "",
};

/// One entry in `system:init.plugins` (headless-sdk-10). `path`/`source`/
/// `version` are omitted when empty (all optional in the reference schema
/// except `name`/`path`, which we always emit even when path is unknown).
pub const PluginInfo = struct {
    name: []const u8,
    path: []const u8 = "",
    source: []const u8 = "",
    version: []const u8 = "",
};

/// One entry in `system:init.plugin_errors`: a plugin that failed to load.
/// Documented as "plugin load-time errors, each with `plugin`, `type`, and
/// `message`. Includes unsatisfied dependency versions and `--plugin-dir`
/// load failures such as a missing path or invalid archive. The key is
/// omitted when there are no errors" -- the same "omitted when empty" rule
/// `mcp_server_errors` already follows, and for the same reason: it is what
/// lets a CI gate fail on a non-empty array.
///
/// `path` carries the resolved absolute path of the `--plugin-dir` entry that
/// failed ("Use it to tell which of several `--plugin-dir` values failed");
/// optional in the reference, so it is omitted when empty.
pub const PluginErrorInfo = struct {
    plugin: []const u8,
    type: []const u8,
    message: []const u8 = "",
    path: []const u8 = "",
};

/// The data behind a `system:init` message emitted at session start.
pub const InitInfo = struct {
    session_id: []const u8 = "",
    model: []const u8 = "",
    permission_mode: []const u8 = "",
    cwd: []const u8 = "",
    claude_code_version: []const u8 = "",
    /// Available tool names.
    tools: []const []const u8 = &.{},
    /// Connected MCP servers, each carrying its connection status
    /// (headless-sdk-10/18). An object array, not a bare string array.
    mcp_servers: []const McpServerInfo = &.{},
    /// Entries config validation skipped. Emitted ONLY when non-empty: "the
    /// key is omitted when there are no errors".
    mcp_server_errors: []const McpServerErrorInfo = &.{},
    /// Available slash-command names.
    slash_commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
    /// Installed plugins as {name, path, source?, version?} objects
    /// (headless-sdk-10). An object array, not a bare string array.
    plugins: []const PluginInfo = &.{},
    /// Plugins that failed to load. Emitted ONLY when non-empty: "the key is
    /// omitted when there are no errors".
    plugin_errors: []const PluginErrorInfo = &.{},
    /// Credential source for the active session (headless-sdk-03). One of the
    /// reference's 9 enum values: ANTHROPIC_API_KEY, apiKeyHelper,
    /// "/login managed key", none, user, project, org, temporary, oauth.
    /// "none" is the safe default (mock provider, no credential in play).
    api_key_source: []const u8 = "none",
    /// The active /output-style name (headless-sdk-03).
    output_style: []const u8 = "default",
    /// SDK-registered agent names visible to this session (headless-sdk-03).
    /// Empty unless the host's `initialize` control_request registered any
    /// (missed-183).
    agents: []const []const u8 = &.{},
    /// A fresh UUIDv4 minted per init line (headless-sdk-03). Non-optional in
    /// the reference; empty is only the zero-value default for hand-built test
    /// fixtures that don't care.
    uuid: []const u8 = "",
    /// Active API betas, if any (headless-sdk-03). zcode does not track
    /// provider beta-header state today, so this is always empty (the key is
    /// still emitted for shape stability -- optional in the reference, so an
    /// empty array is a safe, honest default, never fabricated).
    betas: []const []const u8 = &.{},
    /// The protocol behaviours this build implements, for hosts to feature-
    /// detect against. Defaults to `protocol_capabilities`, which is the
    /// answer for every real session; a test fixture may narrow it.
    capabilities: []const []const u8 = &protocol_capabilities,
};

/// The `capabilities` array of `system:init`: "strings naming the protocol
/// behaviors this Claude Code version implements [...] Check it to
/// feature-detect instead of comparing version strings, and ignore values you
/// don't recognize."
///
/// This list is a PROMISE, so an entry only goes in once the behaviour it
/// names is actually implemented -- a host that feature-detects on a
/// fabricated entry is worse off than one left comparing version strings,
/// because it stops guarding the path at all. The documented vocabulary and
/// where this build stands against each value:
///
///   - `interrupt_receipt_v1` -- IMPLEMENTED. An `interrupt` control_request
///     is answered with an `SDKControlInterruptResponse` receipt rather than
///     an empty success payload; see `control.encodeInterruptReceipt`.
///   - `interrupt_cancel_queued_v1` -- not implemented. It promises the
///     `interrupt` request honours `cancel_queued: true` and reports the
///     messages it cancelled under `cancelled`. zcode's stream-json input
///     loop runs each line's turn to completion before reading the next, so
///     there is no queue to cancel and nothing to report; advertising it
///     would be a claim about a code path that does not exist.
///   - `ask_user_question_unanswered_v1` -- not implemented (no `unanswered`
///     annotation is read off an `AskUserQuestion` answer).
///   - `sdk_mcp_manifests` -- not implemented (`initialize` does not accept
///     `sdkMcpServerManifests`).
///   - `sdk_mcp_tools_list_changed` -- not implemented (no `tools/list_changed`
///     re-listing for SDK MCP servers).
pub const protocol_capabilities = [_][]const u8{
    "interrupt_receipt_v1",
};

/// Serialize a `system:init` message to a single newline-terminated NDJSON
/// line. Caller owns the returned slice.
pub fn serializeInit(allocator: std.mem.Allocator, info: InitInfo) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"system\",\"subtype\":\"init\"");
    try w.writeAll(",\"model\":");
    try writeJsonString(w, info.model);
    try w.writeAll(",\"permissionMode\":");
    try writeJsonString(w, info.permission_mode);
    try w.writeAll(",\"cwd\":");
    try writeJsonString(w, info.cwd);
    try w.writeAll(",\"claude_code_version\":");
    try writeJsonString(w, info.claude_code_version);
    try w.writeAll(",\"apiKeySource\":");
    try writeJsonString(w, info.api_key_source);
    try w.writeAll(",\"output_style\":");
    try writeJsonString(w, info.output_style);

    try writeStringArray(w, "tools", info.tools);
    try writeMcpServerArray(w, info.mcp_servers);
    try writeMcpServerErrorArray(w, info.mcp_server_errors);
    try writeStringArray(w, "slash_commands", info.slash_commands);
    try writeStringArray(w, "skills", info.skills);
    try writePluginArray(w, info.plugins);
    try writePluginErrorArray(w, info.plugin_errors);
    try writeStringArray(w, "agents", info.agents);
    try writeStringArray(w, "betas", info.betas);
    try writeStringArray(w, "capabilities", info.capabilities);

    if (info.session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, info.session_id);
    }
    // Non-optional in the reference; always emit even when empty (hand-built
    // test fixtures that don't set it).
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, info.uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// Write `,"mcp_servers":[{"name":...,"status":...},...]`.
fn writeMcpServerArray(w: *std.Io.Writer, servers: []const McpServerInfo) !void {
    try w.writeAll(",\"mcp_servers\":[");
    for (servers, 0..) |s, idx| {
        if (idx != 0) try w.writeAll(",");
        try w.writeAll("{\"name\":");
        try writeJsonString(w, s.name);
        try w.writeAll(",\"status\":");
        try writeJsonString(w, s.status);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

/// Write `,"mcp_server_errors":[{"name":...,"type":...,"message":...},...]`,
/// or nothing at all when the list is empty (the key is documented as absent
/// in that case, which is what lets a CI gate test for its presence).
fn writeMcpServerErrorArray(w: *std.Io.Writer, errors: []const McpServerErrorInfo) !void {
    if (errors.len == 0) return;
    try w.writeAll(",\"mcp_server_errors\":[");
    for (errors, 0..) |e, idx| {
        if (idx != 0) try w.writeAll(",");
        try w.writeAll("{\"name\":");
        try writeJsonString(w, e.name);
        try w.writeAll(",\"type\":");
        try writeJsonString(w, e.type);
        try w.writeAll(",\"message\":");
        try writeJsonString(w, e.message);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

/// Write `,"plugins":[{"name":...,"path":...[,"source":...][,"version":...]},...]`.
fn writePluginArray(w: *std.Io.Writer, plugins: []const PluginInfo) !void {
    try w.writeAll(",\"plugins\":[");
    for (plugins, 0..) |p, idx| {
        if (idx != 0) try w.writeAll(",");
        try w.writeAll("{\"name\":");
        try writeJsonString(w, p.name);
        try w.writeAll(",\"path\":");
        try writeJsonString(w, p.path);
        if (p.source.len > 0) {
            try w.writeAll(",\"source\":");
            try writeJsonString(w, p.source);
        }
        if (p.version.len > 0) {
            try w.writeAll(",\"version\":");
            try writeJsonString(w, p.version);
        }
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

/// Write `,"plugin_errors":[{"plugin":...,"type":...,"message":...[,"path":
/// ...]},...]`, or nothing at all when the list is empty -- the documented
/// "omitted when there are no errors" rule, same as `mcp_server_errors`.
fn writePluginErrorArray(w: *std.Io.Writer, errors: []const PluginErrorInfo) !void {
    if (errors.len == 0) return;
    try w.writeAll(",\"plugin_errors\":[");
    for (errors, 0..) |e, idx| {
        if (idx != 0) try w.writeAll(",");
        try w.writeAll("{\"plugin\":");
        try writeJsonString(w, e.plugin);
        try w.writeAll(",\"type\":");
        try writeJsonString(w, e.type);
        try w.writeAll(",\"message\":");
        try writeJsonString(w, e.message);
        if (e.path.len > 0) {
            try w.writeAll(",\"path\":");
            try writeJsonString(w, e.path);
        }
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

/// One content block of an `assistant` message's inner `message.content`
/// array (headless-sdk-08/missed-182/missed-184). `text` and `thinking` carry
/// their text verbatim (escaped on write); `tool_use` carries a pre-built
/// `ToolUseBlock`.
pub const ContentBlock = union(enum) {
    text: []const u8,
    thinking: []const u8,
    tool_use: ToolUseBlock,
};

/// A `tool_use` content block: the real dispatched tool name/input, matching
/// the shape a stream-json host uses to observe what the agent is doing
/// mid-turn (missed-182). `input_json` is raw JSON (already a valid object);
/// empty defaults to `{}`.
pub const ToolUseBlock = struct {
    id: []const u8,
    name: []const u8,
    input_json: []const u8 = "{}",
};

/// The data behind an SDK `assistant` message. Mirrors the reference's
/// "Shaped like an Anthropic Messages API Message object" description: `id`,
/// `model`, `content` blocks, `stop_reason`, and `usage` (headless-sdk-08).
///
/// zcode's turn loop is synchronous/batch (see headless.zig's module doc): a
/// tool_use/tool_result pair is emitted for each completed `ToolTrace` once
/// the round it belongs to has run. `stop_reason` is only known on the turn's
/// FINAL assistant message, and is left absent before that -- matching the
/// reference's own behavior on in-progress messages. `usage` and `message_id`
/// are carried on EVERY event, each describing the one model response behind
/// it. This is a deliberate, documented approximation of true mid-turn
/// streaming, not a fabrication: every block still reflects a real completed
/// tool call or the real final text, and every usage block is a real recorded
/// response's own counts, never a guess.
pub const AssistantMessage = struct {
    session_id: []const u8,
    content: []const ContentBlock,
    /// A fresh UUIDv4 for this NDJSON envelope (headless-sdk-06).
    uuid: []const u8 = "",
    request_id: []const u8 = "",
    /// The active model (headless-sdk-08). Empty -> key omitted (test
    /// fixtures that don't care about this field).
    model: []const u8 = "",
    /// Per-response id (headless-sdk-08). Every event emitted from one model
    /// response carries the same one, which is the documented key for
    /// de-duplicating the per-step `usage` below. Empty -> key omitted.
    message_id: []const u8 = "",
    /// Why the turn stopped. Empty -> emitted as JSON `null` (in-progress /
    /// per-tool-call events; matches the reference leaving it unset until the
    /// turn concludes).
    stop_reason: []const u8 = "",
    /// This event's OWN step usage: "each step produces assistant messages
    /// ... with an `id` and a `usage` object with token counts". Never the
    /// run's cumulative total -- that belongs to `Result.usage` on the
    /// `result` line, and putting it here instead made the per-step figures
    /// impossible to sum. Null only when no model response stands behind the
    /// event (a locally synthesized tool call), in which case the key is
    /// omitted rather than zeroed.
    usage: ?Usage = null,
    parent_tool_use_id: []const u8 = "",
    user_message_uuid: []const u8 = "",
};

/// Serialize an SDK `assistant` message to a single newline-terminated NDJSON
/// line. Matches the reference's assistant event shape (headless-sdk-08):
/// {"type":"assistant","message":{"id":...,"model":...,"role":"assistant",
///  "content":[...],"stop_reason":...,"usage":{...}},
///  "parent_tool_use_id":null,"request_id":"...","session_id":"...","uuid":"..."}
pub fn serializeAssistant(allocator: std.mem.Allocator, msg: AssistantMessage) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"assistant\",\"message\":{");
    var wrote_field = false;
    if (msg.message_id.len > 0) {
        try w.writeAll("\"id\":");
        try writeJsonString(w, msg.message_id);
        wrote_field = true;
    }
    if (msg.model.len > 0) {
        if (wrote_field) try w.writeAll(",");
        try w.writeAll("\"model\":");
        try writeJsonString(w, msg.model);
        wrote_field = true;
    }
    if (wrote_field) try w.writeAll(",");
    try w.writeAll("\"role\":\"assistant\",\"content\":[");
    for (msg.content, 0..) |block, idx| {
        if (idx != 0) try w.writeAll(",");
        try writeContentBlock(w, allocator, block);
    }
    try w.writeAll("]");
    try w.writeAll(",\"stop_reason\":");
    if (msg.stop_reason.len > 0) {
        try writeJsonString(w, msg.stop_reason);
    } else {
        try w.writeAll("null");
    }
    if (msg.usage) |u| {
        try w.writeAll(",\"usage\":");
        try writeUsageObject(w, u);
    }
    try w.writeAll("}"); // close message

    try w.writeAll(",\"parent_tool_use_id\":");
    if (msg.parent_tool_use_id.len > 0) {
        try writeJsonString(w, msg.parent_tool_use_id);
    } else {
        try w.writeAll("null");
    }
    if (msg.request_id.len > 0) {
        try w.writeAll(",\"request_id\":");
        try writeJsonString(w, msg.request_id);
    }
    try w.writeAll(",\"session_id\":");
    try writeJsonString(w, msg.session_id);
    if (msg.user_message_uuid.len > 0) {
        try w.writeAll(",\"user_message_uuid\":");
        try writeJsonString(w, msg.user_message_uuid);
    }
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, msg.uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

fn writeContentBlock(w: *std.Io.Writer, allocator: std.mem.Allocator, block: ContentBlock) !void {
    switch (block) {
        .text => |text| {
            try w.writeAll("{\"type\":\"text\",\"text\":");
            try writeJsonString(w, text);
            try w.writeAll("}");
        },
        .thinking => |text| {
            try w.writeAll("{\"type\":\"thinking\",\"thinking\":");
            try writeJsonString(w, text);
            try w.writeAll("}");
        },
        .tool_use => |tu| {
            try w.writeAll("{\"type\":\"tool_use\",\"id\":");
            try writeJsonString(w, tu.id);
            try w.writeAll(",\"name\":");
            try writeJsonString(w, tu.name);
            try w.writeAll(",\"input\":");
            try writeToolInput(w, allocator, tu.input_json);
            try w.writeAll("}");
        },
    }
}

/// Splice a tool call's already-JSON `input` into the line -- but never at the
/// cost of the line itself.
///
/// `input_json` arrives from `core/args_json.toJsonObject`, i.e. from a
/// conversion, and a conversion can be wrong. It once was: a `"49\n"` string
/// argument came back as `49` followed by a raw newline, the NDJSON line split
/// in two, and `sdk/stdout_guard.zig` diverted BOTH halves to stderr -- so a
/// host saw the `tool_result` with no `tool_use` to pair it with, and the run
/// still exited 0. The documented contract (the headless docs' "Follow
/// subagent messages": the run's `tool_use` and `tool_result` blocks both go
/// by) was broken silently.
///
/// So this is the last line of defence, not the primary fix. It guarantees
/// exactly one thing, the thing the pairing depends on: whatever the input
/// says, it cannot end the line. Bytes that carry no line terminator are
/// spliced through -- a tool input is legitimately large (a Write's whole file
/// body) and must not pay for a reparse. Bytes that do carry one are
/// re-serialized from a parse, since a newline between tokens is legal in a
/// JSON document and fatal in a JSON line; if they will not parse, the raw
/// text goes out as a JSON string, which keeps the evidence visible while
/// leaving the envelope intact.
///
/// The splice goes through `json_text.writeRawJsonUtf8` rather than a raw
/// `writeAll`, so it carries the SAME guarantee the rest of this wire's
/// strings get from `writeJsonString`: valid JSON and valid UTF-8 (see this
/// module's header). `input_json` is assembled from the model's own
/// `input_json_delta` frames exactly the way a text block is assembled from
/// `text_delta`s, so a provider SSE frame that splits a multibyte sequence
/// leaves a half-scalar in a tool call's arguments just as readily as in its
/// prose (`core/streaming_chunks.zig`); it can also carry a byte that a
/// previous tool's output mangled, by way of `core/args_json.toJsonObject`.
/// Such a payload has no newline in it, so the splice was the one string on
/// this wire that still reached stdout unchecked -- and an invalid-UTF-8 line
/// is, per RFC 8259 §8.1, not valid JSON, so `sdk/stdout_guard.zig` diverted
/// it and the run died of "1 line(s) were not valid NDJSON ... This is a
/// zcode bug" with the `tool_use` half of the pair lost. Substituting U+FFFD
/// cannot change the document's shape, because JSON's structural characters
/// are all ASCII.
///
/// A line that is invalid for any OTHER reason is not this function's to fix,
/// and is no longer silent either: `sdk/stdout_guard.zig` counts its
/// diversions and `src/main.zig` fails the run on them.
fn writeToolInput(w: *std.Io.Writer, allocator: std.mem.Allocator, input_json: []const u8) !void {
    if (input_json.len == 0) {
        try w.writeAll("{}");
        return;
    }
    if (std.mem.indexOfAny(u8, input_json, "\n\r") == null) {
        try json_text.writeRawJsonUtf8(w, input_json);
        return;
    }
    var parsed = parse_helpers.parseJsonBounded(std.json.Value, allocator, input_json) catch {
        try writeJsonString(w, input_json);
        return;
    };
    defer parsed.deinit();
    const rendered = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(parsed.value, .{})});
    defer allocator.free(rendered);
    if (std.mem.indexOfAny(u8, rendered, "\n\r") != null) {
        try writeJsonString(w, input_json);
        return;
    }
    try w.writeAll(rendered);
}

/// Serialize an SDK `user` message carrying a `tool_result` content block
/// (missed-182) -- the reply half of a `tool_use`/`tool_result` pair a
/// stream-json host uses to observe a completed tool call mid-turn.
/// `content_text` is the tool's rendered output (escaped on write).
pub fn serializeUserToolResult(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    tool_use_id: []const u8,
    content_text: []const u8,
    is_error: bool,
    uuid: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[");
    try w.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
    try writeJsonString(w, tool_use_id);
    try w.writeAll(",\"content\":");
    try writeJsonString(w, content_text);
    try w.print(",\"is_error\":{}", .{is_error});
    try w.writeAll("}]}");
    try w.writeAll(",\"parent_tool_use_id\":null");
    try w.writeAll(",\"session_id\":");
    try writeJsonString(w, session_id);
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// stream-json: emit the `system:init` line first, then the final `result`
/// line, writing both through `writer`. (Intermediate assistant/tool messages
/// are emitted by the live dispatcher as they happen; this helper is the
/// envelope-bracketing path used when there is nothing live in between, and
/// the one the unit tests exercise.) `writer` is a `*std.Io.Writer`.
pub fn streamInitAndResult(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    info: InitInfo,
    result: Result,
    denials: []const PermissionDenial,
) !void {
    const init_line = try serializeInit(allocator, info);
    defer allocator.free(init_line);
    try writer.writeAll(init_line);

    const result_line = try serializeResult(allocator, result, denials);
    defer allocator.free(result_line);
    try writer.writeAll(result_line);
}

// ---------------------------------------------------------------------------
// sdk-headless-12: partial messages / include-partial / include-hook-events /
// replay-user-messages.
//
// Three optional stream-json message kinds, each flag-gated and only emitted
// under `--output-format stream-json`:
//   - stream_event  : a partial assistant message (token delta) emitted per
//                     streaming chunk when `--include-partial-messages` is set.
//   - system (hook) : a hook-lifecycle system event emitted when a hook fires
//                     and `--include-hook-events` is set.
//   - user (replay) : an accepted SDKUserMessage re-emitted on stdout for ack
//                     when `--replay-user-messages` is set.
//
// Reference behavior + file:line:
//   coreSchemas.ts:1496  SDKPartialAssistantMessageSchema (stream_event)
//   main.tsx:976/988     the three --include-* / --replay-* options
//   cli/print.ts:628     registerHookEventHandler (stream-json + verbose)
//
// Granularity note (per the Task N risk): zcode's streaming adapter may expose
// coarse deltas rather than per-token chunks. `serializeStreamEvent` takes the
// delta text the caller already has and wraps it; it does not synthesize a
// finer granularity than the adapter provides.
// ---------------------------------------------------------------------------

/// One `stream_event` partial-assistant-message line. `delta_text` is the
/// token/chunk text the streaming adapter produced; `parent_tool_use_id` is
/// empty when the chunk is top-level. `uuid` identifies the chunk; pass an
/// empty string to omit it. Caller owns the returned newline-terminated slice.
pub fn serializeStreamEvent(
    allocator: std.mem.Allocator,
    delta_text: []const u8,
    parent_tool_use_id: []const u8,
    uuid: []const u8,
    session_id: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    // The `event` carries a content_block_delta with a text_delta, matching the
    // Anthropic streaming event shape the reference forwards verbatim.
    try w.writeAll("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":");
    try writeJsonString(w, delta_text);
    try w.writeAll("}}");

    // parent_tool_use_id is always present (null when top-level) to match the
    // reference schema; uuid/session_id are omitted when empty.
    try w.writeAll(",\"parent_tool_use_id\":");
    if (parent_tool_use_id.len > 0) {
        try writeJsonString(w, parent_tool_use_id);
    } else {
        try w.writeAll("null");
    }
    if (uuid.len > 0) {
        try w.writeAll(",\"uuid\":");
        try writeJsonString(w, uuid);
    }
    if (session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, session_id);
    }
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// One hook-lifecycle `system` event line (subtype = the hook event name, e.g.
/// "PreToolUse"). `tool_name` and `tool_use_id` are optional context; pass
/// empty strings to omit them. Caller owns the returned newline-terminated
/// slice.
pub fn serializeHookEventSystem(
    allocator: std.mem.Allocator,
    hook_event_name: []const u8,
    tool_name: []const u8,
    tool_use_id: []const u8,
    session_id: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"system\",\"subtype\":\"hook_event\",\"hook_event_name\":");
    try writeJsonString(w, hook_event_name);
    if (tool_name.len > 0) {
        try w.writeAll(",\"tool_name\":");
        try writeJsonString(w, tool_name);
    }
    if (tool_use_id.len > 0) {
        try w.writeAll(",\"tool_use_id\":");
        try writeJsonString(w, tool_use_id);
    }
    if (session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, session_id);
    }
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// The data behind one hook-lifecycle stream event. Three subtypes share this
/// shape, which is what `--include-hook-events` promises to put on the wire:
/// `hook_started` ("Emitted when a hook begins executing"), `hook_progress`
/// ("Emitted while a hook is running, with stdout/stderr output") and
/// `hook_response` ("Emitted when a hook finishes executing"). The pair is
/// what lets a pipeline tell a hook failure from a model refusal, which a
/// single aggregate line per hook cannot.
pub const HookLifecycleInfo = struct {
    /// `hook_started` / `hook_progress` / `hook_response`.
    subtype: []const u8,
    /// Correlates one hook run's started/progress/response events.
    hook_id: []const u8,
    /// The hook's own name -- its command/url/prompt body.
    hook_name: []const u8,
    /// The canonical lifecycle event name, e.g. "PreToolUse".
    hook_event: []const u8,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    output: []const u8 = "",
    /// Present on `hook_response` when the hook was a process that exited.
    exit_code: ?u8 = null,
    /// `success` | `error` | `cancelled`. Emitted on `hook_response` only.
    outcome: []const u8 = "",
    uuid: []const u8 = "",
    session_id: []const u8 = "",
};

/// Serialize one hook-lifecycle event to a single newline-terminated NDJSON
/// line. `stdout`/`stderr`/`output` are always emitted for the two phases that
/// carry them (empty string, not omitted, so a consumer can read the fields
/// unconditionally) and omitted entirely for `hook_started`, which has no
/// output yet. Caller owns the returned slice.
pub fn serializeHookLifecycle(allocator: std.mem.Allocator, info: HookLifecycleInfo) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"system\",\"subtype\":");
    try writeJsonString(w, info.subtype);
    try w.writeAll(",\"hook_id\":");
    try writeJsonString(w, info.hook_id);
    try w.writeAll(",\"hook_name\":");
    try writeJsonString(w, info.hook_name);
    try w.writeAll(",\"hook_event\":");
    try writeJsonString(w, info.hook_event);

    const carries_output = !std.mem.eql(u8, info.subtype, "hook_started");
    if (carries_output) {
        try w.writeAll(",\"stdout\":");
        try writeJsonString(w, info.stdout);
        try w.writeAll(",\"stderr\":");
        try writeJsonString(w, info.stderr);
        try w.writeAll(",\"output\":");
        try writeJsonString(w, info.output);
    }
    if (info.exit_code) |code| try w.print(",\"exit_code\":{d}", .{code});
    if (info.outcome.len > 0) {
        try w.writeAll(",\"outcome\":");
        try writeJsonString(w, info.outcome);
    }
    if (info.uuid.len > 0) {
        try w.writeAll(",\"uuid\":");
        try writeJsonString(w, info.uuid);
    }
    if (info.session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, info.session_id);
    }
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// The data behind one `system`/`permission_denied` event: "With
/// `--output-format stream-json`, denials appear as `permission_denied` system
/// messages, and the final result message lists them in `permission_denials`."
///
/// This is the first half of that sentence. The second half is
/// `Result.permission_denials` (see `PermissionDenial`), which a consumer can
/// only read after the run ends; this line is what tells it about the refusal
/// while the run is still going. The two carry the same facts about the same
/// call and neither replaces the other.
pub const PermissionDeniedInfo = struct {
    /// The tool whose call was refused.
    tool_name: []const u8,
    /// The refused call's input as a JSON object literal, or "" to omit the
    /// key. The caller converts zcode's internal arg dialect
    /// (`core/args_json.zig`); nothing is emitted here that was not a real
    /// argument of a real call.
    tool_input_json: []const u8 = "",
    /// Why it was refused -- the same text the model was handed.
    reason: []const u8 = "",
    /// The permission mode in force at the refusal.
    permission_mode: []const u8 = "",
    session_id: []const u8 = "",
    uuid: []const u8 = "",
};

/// Serialize one `system`/`permission_denied` message to a single
/// newline-terminated NDJSON line. Caller owns the returned slice.
///
/// `tool_use_id` is deliberately absent rather than guessed. zcode's
/// permission gates fire at the point of refusal, where the only per-call id
/// in scope is the one the hook layer synthesizes, not the model's own
/// `tool_use` id (see `sdk/headless.zig`'s `ToolEvent` doc comment for the
/// same documented gap). The run's `permission_denials` entries DO carry the
/// real wire id, so a consumer that needs to correlate a refusal with the
/// `tool_use` block reads it there; emitting a synthesized id here would look
/// like that correlation while silently not being it.
pub fn serializePermissionDenied(allocator: std.mem.Allocator, info: PermissionDeniedInfo) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"system\",\"subtype\":\"permission_denied\",\"tool_name\":");
    try writeJsonString(w, info.tool_name);
    if (info.tool_input_json.len > 0) {
        try w.writeAll(",\"tool_input\":");
        // Same hardened writer the `tool_use` block uses: however an
        // `input_json` goes wrong, the envelope stays one parseable line.
        try writeToolInput(w, allocator, info.tool_input_json);
    }
    try w.writeAll(",\"reason\":");
    try writeJsonString(w, info.reason);
    if (info.permission_mode.len > 0) {
        try w.writeAll(",\"permission_mode\":");
        try writeJsonString(w, info.permission_mode);
    }
    if (info.session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, info.session_id);
    }
    if (info.uuid.len > 0) {
        try w.writeAll(",\"uuid\":");
        try writeJsonString(w, info.uuid);
    }
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// The data behind one hook `systemMessage`: "Warning message shown to the
/// user. In Agent SDK and `--output-format stream-json` output, it can arrive
/// as an `SDKInformationalMessage`."
pub const HookNoticeInfo = struct {
    /// The hook's message, verbatim (after the engine's 10,000-character cap).
    message: []const u8,
    /// The canonical hook event name the message came from ("PostToolUse"),
    /// so a consumer can say which hook is talking. Omitted when empty.
    hook_event_name: []const u8 = "",
    session_id: []const u8 = "",
    uuid: []const u8 = "",
};

/// Serialize one hook `systemMessage` to a single newline-terminated NDJSON
/// line. Caller owns the returned slice.
///
/// `subtype: "info"` and the `message` key, on the same `type: "system"`
/// envelope `init`, `permission_denied` and `api_retry` already use: the
/// documented name for this line is `SDKInformationalMessage`, and
/// informational is what it is -- a note for the operator with no decision
/// attached and nothing for the model in it.
///
/// `hook_event_name` rides along because a `systemMessage` is the only hook
/// output a human reads directly, and "a hook warned you" is not actionable
/// without knowing which. It is the same canonical spelling
/// `serializeHookEventSystem` and `serializeHookLifecycle` put on the wire, so
/// one event name means one string across every line a hook produces.
pub fn serializeHookNotice(allocator: std.mem.Allocator, info: HookNoticeInfo) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"system\",\"subtype\":\"info\",\"message\":");
    try writeJsonString(w, info.message);
    if (info.hook_event_name.len > 0) {
        try w.writeAll(",\"hook_event_name\":");
        try writeJsonString(w, info.hook_event_name);
    }
    if (info.session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, info.session_id);
    }
    if (info.uuid.len > 0) {
        try w.writeAll(",\"uuid\":");
        try writeJsonString(w, info.uuid);
    }
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// The data behind one `system`/`api_retry` event: "When an API request fails
/// with a retryable error, Claude Code emits a `system/api_retry` event before
/// retrying ... You can use the event to show retry progress in your own
/// interface."
pub const ApiRetryInfo = struct {
    /// Current attempt number, starting at 1.
    attempt: u32 = 1,
    /// Total retries permitted for this failure's cause, i.e. the provider's
    /// configured retry budget (`provider_retry_count`).
    max_retries: u32 = 0,
    /// Milliseconds until the next attempt.
    retry_delay_ms: u64 = 0,
    /// HTTP status of the failed attempt. 0 means the attempt got no HTTP
    /// response from the API, which is written as `null` -- the documented
    /// value for that case, never a made-up status.
    error_status: u16 = 0,
    /// The documented error category (`rate_limit`, `overloaded`,
    /// `server_error`, ...). `providers/common.retryErrorCategory` derives it
    /// from `error_status`.
    error_category: []const u8 = "unknown",
    session_id: []const u8 = "",
    uuid: []const u8 = "",
};

/// Serialize a `system`/`api_retry` message to a single newline-terminated
/// NDJSON line. Caller owns the returned slice.
///
/// `no_response` is deliberately absent: it is optional in the reference and
/// reports the no-response-headers-in-time case with timings zcode's
/// curl-backed transport does not separate from any other transport failure,
/// so an attempt that got no HTTP response is reported honestly as
/// `error_status: null` rather than with fabricated `waited_ms` numbers.
pub fn serializeApiRetry(allocator: std.mem.Allocator, info: ApiRetryInfo) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"system\",\"subtype\":\"api_retry\",\"attempt\":");
    try w.print("{d}", .{info.attempt});
    try w.writeAll(",\"max_retries\":");
    try w.print("{d}", .{info.max_retries});
    try w.writeAll(",\"retry_delay_ms\":");
    try w.print("{d}", .{info.retry_delay_ms});
    try w.writeAll(",\"error_status\":");
    if (info.error_status == 0) {
        try w.writeAll("null");
    } else {
        try w.print("{d}", .{info.error_status});
    }
    try w.writeAll(",\"error\":");
    try writeJsonString(w, info.error_category);
    if (info.session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, info.session_id);
    }
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, info.uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// Re-emit an accepted user message as a `user` NDJSON line (for ack). `text`
/// is the prompt text the dispatcher accepted; it is wrapped in the canonical
/// `{type:"user", message:{role:"user", content:<text>}}` shape. Caller owns
/// the returned newline-terminated slice.
pub fn serializeUserReplay(
    allocator: std.mem.Allocator,
    text: []const u8,
    session_id: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":");
    try writeJsonString(w, text);
    try w.writeAll("}");
    if (session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, session_id);
    }
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// headless-sdk-14 (`--forward-subagent-text`): a subagent's own prompt,
/// forwarded as a `user` NDJSON line tagged with `parent_tool_use_id` set to
/// the spawning Agent tool call's tool_use id. Distinct from
/// `serializeUserReplay` (a top-level accepted-message ack, always
/// `parent_tool_use_id: null`, plain-string content) -- this one is always
/// nested under a parent tool call and uses the array-of-blocks content shape
/// to match `serializeAssistant`'s forwarded counterpart. Caller owns the
/// returned newline-terminated slice.
pub fn serializeForwardedUserText(
    allocator: std.mem.Allocator,
    text: []const u8,
    parent_tool_use_id: []const u8,
    session_id: []const u8,
    uuid: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
    try writeJsonString(w, text);
    try w.writeAll("}]}");
    try w.writeAll(",\"parent_tool_use_id\":");
    if (parent_tool_use_id.len > 0) {
        try writeJsonString(w, parent_tool_use_id);
    } else {
        try w.writeAll("null");
    }
    if (session_id.len > 0) {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, session_id);
    }
    if (uuid.len > 0) {
        try w.writeAll(",\"uuid\":");
        try writeJsonString(w, uuid);
    }
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// Serialize a `prompt_suggestion` message (headless-sdk-15): "Predicted next
/// user prompt, emitted after each turn when promptSuggestions is enabled."
/// `suggestion` is the predicted prompt text (escaped on write). Caller owns
/// the returned newline-terminated slice.
///
/// Wire-format only: no zcode call site currently invokes this. Generating a
/// genuine "predicted next prompt" needs either an extra model call (cost/
/// latency the reference presumably accepts but this package has not wired)
/// or a text heuristic good enough not to mislead a host -- neither was
/// judged worth shipping half-built, so this is documented as an unwired but
/// spec-correct building block for whichever call site takes that on.
pub fn serializePromptSuggestion(
    allocator: std.mem.Allocator,
    suggestion: []const u8,
    session_id: []const u8,
    uuid: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"prompt_suggestion\",\"suggestion\":");
    try writeJsonString(w, suggestion);
    try w.writeAll(",\"session_id\":");
    try writeJsonString(w, session_id);
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// Serialize a `commands_changed` `system` message (headless-sdk-16):
/// "Fire-and-forget push of the full slash-command list after a mid-session
/// change ... Clients should REPLACE their cached command list with this
/// payload." `commands` is the new full slash-command name list (not a
/// diff). Caller owns the returned newline-terminated slice.
///
/// Wire-format only: no zcode call site currently detects "the slash-command/
/// skill list changed mid-session" as a discrete event (e.g. /reload-skills,
/// or a directory change that surfaces a new `.claude/skills`) -- that
/// detection lives in core/skills.zig and the REPL command layer, outside
/// this package's ownership.
pub fn serializeCommandsChanged(
    allocator: std.mem.Allocator,
    commands: []const []const u8,
    session_id: []const u8,
    uuid: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"system\",\"subtype\":\"commands_changed\"");
    try writeStringArray(w, "commands", commands);
    try w.writeAll(",\"session_id\":");
    try writeJsonString(w, session_id);
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// Serialize an `auth_status` message (headless-sdk-missed-185): surfaces
/// CLI auth/login flow progress (e.g. OAuth device-code prompts) to a
/// stream-json host, gated behind the reference's hidden `--enable-auth-status`
/// flag. `output_lines` is the auth flow's captured output (e.g. a device-code
/// URL); `error_message` is optional (empty -> the `error` key is omitted).
/// Caller owns the returned newline-terminated slice.
///
/// `--enable-auth-status` parses (cli/args.zig, hidden from --help per the
/// reference's `.hideHelp()`) and is threaded into `sdk_headless.RunCaps.
/// enable_auth_status`; `sdk_headless.maybeEmitAuthStatus` is the real call
/// site, firing once at session start (stream-json output only) with the
/// session's actual resolved credential source. It reports that resolved
/// state, not live OAuth device-code progress -- zcode's headless `--print`
/// path has no interactive auth flow to report progress FROM (`zcode
/// login`'s flows are a separate, always-interactive subcommand, never
/// combined with `--print`), so `isAuthenticating` is always `false` here.
pub fn serializeAuthStatus(
    allocator: std.mem.Allocator,
    is_authenticating: bool,
    output_lines: []const []const u8,
    error_message: []const u8,
    session_id: []const u8,
    uuid: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\"type\":\"auth_status\",\"isAuthenticating\":");
    try w.print("{}", .{is_authenticating});
    try writeStringArray(w, "output", output_lines);
    if (error_message.len > 0) {
        try w.writeAll(",\"error\":");
        try writeJsonString(w, error_message);
    }
    try w.writeAll(",\"session_id\":");
    try writeJsonString(w, session_id);
    try w.writeAll(",\"uuid\":");
    try writeJsonString(w, uuid);
    try w.writeAll("}");

    try out.append('\n');
    return finalizeNdjson(allocator, out.items());
}

/// Run a rendered JSON line (already valid JSON + a trailing newline) through
/// the NDJSON-safe pass so U+2028 / U+2029 cannot break a strict line reader,
/// then hand ownership to the caller. `line` is borrowed (the caller's
/// StringBuilder owns it until this returns a fresh slice).
fn finalizeNdjson(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    var safe = std_io.StringBuilder.init(allocator);
    defer safe.deinit();
    try parse_helpers.appendNdjsonSafe(&safe, line);
    return safe.toOwnedSlice();
}

/// Write `,"key":[ "a", "b" ]` for a string array. Always emits the key (an
/// empty array when there are no entries) so the init shape is stable.
fn writeStringArray(w: *std.Io.Writer, key: []const u8, items: []const []const u8) !void {
    try w.writeAll(",");
    try writeJsonString(w, key);
    try w.writeAll(":[");
    for (items, 0..) |item, idx| {
        if (idx != 0) try w.writeAll(",");
        try writeJsonString(w, item);
    }
    try w.writeAll("]");
}

/// Minimal JSON string escaper (quotes, backslash, C0 controls). Mirrors the
/// escaper in core/sdk_message.zig so this module has no cross-dependency on
/// it. U+2028 / U+2029 are handled by the finalizeNdjson pass, not here.
/// Every string on the stream-json wire goes through here -- which is why it
/// is the one place that has to guarantee valid UTF-8 as well as valid JSON.
///
/// It used to escape the JSON specials and the C0 controls and pass every byte
/// >= 0x80 through raw. A tool result is arbitrary bytes, so one stray byte
/// (`printf 'A\xe6B'`, or `cat -et` on a file with a Japanese cell, which
/// renders the multibyte sequence in BSD meta-notation and splits the
/// sequence) produced a line that is not valid UTF-8 and therefore, per RFC
/// 8259 §8.1, not valid JSON. `sdk/stdout_guard.zig` then did its job and
/// diverted that line to stderr -- so the run reported
/// "1 line(s) were not valid NDJSON ... the stream is incomplete. This is a
/// zcode bug", exited 1, and the host lost the whole `tool_result` event even
/// though the tool had succeeded.
///
/// `core/json_text.zig` replaces each such byte with a visible U+FFFD, so the
/// line is always emittable and the host always learns what the tool returned.
fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    try json_text.writeChars(w, s);
    try w.writeByte('"');
}

test "writeJsonString keeps a line emittable whatever a tool returned" {
    // The minimal live repro: one Bash call of `printf 'A\xe6B\n'`.
    const alloc = testing.allocator;
    const line = try serializeUserToolResult(alloc, "sess", "call_1", "A\xe6B\n", false, "u1");
    defer alloc.free(line);

    // Valid UTF-8, so the stdout guard has no reason to divert it...
    try testing.expect(std.unicode.utf8ValidateSlice(line));
    // ...and it parses, with the substitution visible rather than silent.
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, line, .{});
    defer parsed.deinit();
    const block = parsed.value.object.get("message").?.object.get("content").?.array.items[0];
    try testing.expectEqualStrings("A\u{FFFD}B\n", block.object.get("content").?.string);

    // And the control characters stay legal escapes rather than replacements,
    // so a NUL-delimited or ANSI-coloured tool output survives intact.
    const ctrl = try serializeUserToolResult(alloc, "sess", "call_2", "a\x00b\x1b[0m", false, "u2");
    defer alloc.free(ctrl);
    var parsed_ctrl = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, ctrl, .{});
    defer parsed_ctrl.deinit();
    const ctrl_block = parsed_ctrl.value.object.get("message").?.object.get("content").?.array.items[0];
    try testing.expectEqualStrings("a\x00b\x1b[0m", ctrl_block.object.get("content").?.string);
}

test "writeToolInput's splice path cannot emit a line that is not valid UTF-8" {
    // The sibling of the test above, on the one string on this wire that does
    // NOT go through `writeJsonString`: a `tool_use` block's `input`, which is
    // already a JSON document and is spliced in whole.
    //
    // `input_json` is assembled from the model's own `input_json_delta`
    // frames exactly the way a `text_delta` is assembled, so a provider SSE
    // frame that splits a multibyte sequence leaves a half-scalar in a tool
    // call's arguments just as it does in a text block (see
    // `core/streaming_chunks.zig`). It also comes back from
    // `core/args_json.toJsonObject`, which re-emits a tool argument whose
    // value came from a previous tool's output -- a file path with a Japanese
    // component, read through a tool that mangled it.
    //
    // Such a payload carries no newline, so the fast path spliced it byte for
    // byte and the line was invalid UTF-8 and therefore (RFC 8259 §8.1) not
    // valid JSON: `sdk/stdout_guard.zig` diverted it and `src/main.zig` failed
    // the run with "1 line(s) were not valid NDJSON ... This is a zcode bug",
    // exit 1 -- with the `tool_use` half of the documented
    // `tool_use`/`tool_result` pair lost.
    const alloc = testing.allocator;
    const bad_input = "{\"path\":\"a\xe6b\"}";
    try testing.expect(std.mem.indexOfAny(u8, bad_input, "\n\r") == null);

    const line = try serializeAssistant(alloc, .{
        .session_id = "sess",
        .content = &.{.{ .tool_use = .{ .id = "call_1", .name = "Read", .input_json = bad_input } }},
        .uuid = "u1",
    });
    defer alloc.free(line);

    try testing.expect(std.unicode.utf8ValidateSlice(line));
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, line, .{});
    defer parsed.deinit();
    const block = parsed.value.object.get("message").?.object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("tool_use", block.get("type").?.string);
    // Still a JSON OBJECT, not a stringified fallback: the substitution is
    // inside the string literal, so the document's shape is untouched.
    try testing.expectEqualStrings("a\u{FFFD}b", block.get("input").?.object.get("path").?.string);

    // The same splice reaches the wire from the permission-denied event.
    const denied = try serializePermissionDenied(alloc, .{
        .tool_name = "Read",
        .tool_input_json = bad_input,
        .reason = "not allowed",
    });
    defer alloc.free(denied);
    try testing.expect(std.unicode.utf8ValidateSlice(denied));
    var parsed_denied = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, denied, .{});
    defer parsed_denied.deinit();
    try testing.expectEqualStrings(
        "a\u{FFFD}b",
        parsed_denied.value.object.get("tool_input").?.object.get("path").?.string,
    );

    // And a valid multibyte input is still spliced through untouched -- the
    // encoder only ever touches a byte that cannot be part of a scalar.
    const good = try serializeAssistant(alloc, .{
        .session_id = "sess",
        .content = &.{.{ .tool_use = .{ .id = "call_2", .name = "Read", .input_json = "{\"path\":\"日本/ok\"}" } }},
        .uuid = "u2",
    });
    defer alloc.free(good);
    var parsed_good = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, good, .{});
    defer parsed_good.deinit();
    const good_block = parsed_good.value.object.get("message").?.object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("日本/ok", good_block.get("input").?.object.get("path").?.string);
}

const testing = std.testing;

test "OutputFormat parses the three choices and rejects unknown" {
    try testing.expectEqual(OutputFormat.text, try OutputFormat.parse("text"));
    try testing.expectEqual(OutputFormat.json, try OutputFormat.parse("json"));
    try testing.expectEqual(OutputFormat.stream_json, try OutputFormat.parse("stream-json"));
    try testing.expectError(error.UnknownOutputFormat, OutputFormat.parse("yaml"));
    try testing.expectError(error.UnknownOutputFormat, OutputFormat.parse(""));
    // The wire token round-trips (hyphenated for stream-json).
    try testing.expectEqualStrings("stream-json", OutputFormat.stream_json.toString());
}

test "validateVerboseGate: stream-json without --verbose is a usage error" {
    try testing.expectError(
        error.StreamJsonRequiresVerbose,
        validateVerboseGate(.stream_json, false),
    );
    // text / json never require verbose; stream-json with verbose is fine.
    try validateVerboseGate(.text, false);
    try validateVerboseGate(.json, false);
    try validateVerboseGate(.stream_json, true);
}

test "serializeResult: json result has type, subtype=success, num_turns" {
    const allocator = testing.allocator;
    const result = Result{
        .subtype = .success,
        .session_id = "sess-abc",
        .result_text = "all done",
        .num_turns = 3,
        .total_cost_usd = 0.0123,
        .usage = .{ .input_tokens = 120, .output_tokens = 45 },
        .model = "mock-agent",
        .duration_ms = 250,
        .duration_api_ms = 200,
        .stop_reason = "end_turn",
    };
    const line = try serializeResult(allocator, result, &.{});
    defer allocator.free(line);

    // NDJSON line is newline-terminated.
    try testing.expect(line.len > 0 and line[line.len - 1] == '\n');

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    try testing.expectEqualStrings("result", obj.get("type").?.string);
    try testing.expectEqualStrings("success", obj.get("subtype").?.string);
    try testing.expect(obj.get("num_turns") != null);
    try testing.expectEqual(@as(i64, 3), obj.get("num_turns").?.integer);
    try testing.expect(obj.get("total_cost_usd") != null);
    try testing.expect(obj.get("usage").?.object.get("input_tokens") != null);
    try testing.expect(obj.get("usage").?.object.get("output_tokens") != null);
    try testing.expect(obj.get("permission_denials") != null);
    try testing.expect(obj.get("permission_denials").? == .array);
    try testing.expectEqualStrings("sess-abc", obj.get("session_id").?.string);
    try testing.expectEqual(false, obj.get("is_error").?.bool);
    try testing.expectEqualStrings("all done", obj.get("result").?.string);
}

test "serializeResult: error subtype sets is_error and carries error text" {
    const allocator = testing.allocator;
    const result = Result{
        .subtype = .error_max_turns,
        .result_text = "turn budget exhausted",
        .num_turns = 1,
    };
    const line = try serializeResult(allocator, result, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("error_max_turns", obj.get("subtype").?.string);
    try testing.expectEqual(true, obj.get("is_error").?.bool);
    try testing.expectEqualStrings("turn budget exhausted", obj.get("error").?.string);
    // `result` is present on the failure arm too, and carries the same text.
    //
    // This assertion used to read `obj.get("result") == null`. That was the
    // wrong contract: the headless docs say "when a failure happens inside
    // the run ... Claude Code prints the failure as the result on stdout", so
    // omitting `result` hid the failure from the one field every consumer
    // reads -- `jq -r .result` returned `null` for a failed run and the real
    // message was only on stderr, outside the JSON contract.
    try testing.expectEqualStrings("turn budget exhausted", obj.get("result").?.string);
    // No API error here, so the status key stays absent.
    try testing.expect(obj.get("api_error_status") == null);
}

test "bench-r1 headless-contract: api_error_status rides on the result envelope" {
    const allocator = testing.allocator;
    const result = Result{
        .subtype = .error_during_execution,
        .result_text = "Model error: BadRequest\n\nAPI said: the scripted API refuses this request",
        .api_error_status = 400,
    };
    const line = try serializeResult(allocator, result, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqual(true, obj.get("is_error").?.bool);
    try testing.expectEqual(@as(i64, 400), obj.get("api_error_status").?.integer);
    // The provider's own message reaches the consumer through `result`, not
    // just stderr -- a 400 and a 429 call for different handling, and the
    // status is the only machine-readable way to tell them apart.
    try testing.expect(std.mem.indexOf(u8, obj.get("result").?.string, "refuses this request") != null);
}

test "serializeResult: permission_denials array carries entries" {
    const allocator = testing.allocator;
    const denials = [_]PermissionDenial{
        .{ .tool_name = "Bash", .tool_use_id = "tu-1", .tool_input_json = "{\"command\":\"rm -rf /\"}" },
    };
    const line = try serializeResult(allocator, .{ .subtype = .success }, &denials);
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const arr = parsed.value.object.get("permission_denials").?.array;
    try testing.expectEqual(@as(usize, 1), arr.items.len);
    try testing.expectEqualStrings("Bash", arr.items[0].object.get("tool_name").?.string);
    try testing.expectEqualStrings("tu-1", arr.items[0].object.get("tool_use_id").?.string);
}

test "bench-r21: serializeResult carries deferred_tool_use beside stop_reason" {
    const allocator = testing.allocator;
    const line = try serializeResult(allocator, .{
        .subtype = .success,
        .stop_reason = "tool_deferred",
        .deferred_tool_use = .{
            .id = "toolu_defer_1",
            .name = "Bash",
            .input_json = "{\"command\":\"mkdir deferred\"}",
        },
    }, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    // A clean end, not a failure -- that is what makes the call resumable.
    try testing.expectEqualStrings("success", obj.get("subtype").?.string);
    try testing.expectEqual(false, obj.get("is_error").?.bool);
    try testing.expectEqualStrings("tool_deferred", obj.get("stop_reason").?.string);
    const d = obj.get("deferred_tool_use").?.object;
    try testing.expectEqualStrings("toolu_defer_1", d.get("id").?.string);
    try testing.expectEqualStrings("Bash", d.get("name").?.string);
    // `input` is the raw JSON object, written through verbatim.
    try testing.expectEqualStrings("mkdir deferred", d.get("input").?.object.get("command").?.string);
    // A deferral is not a denial, so nothing lands in the denial array.
    try testing.expectEqual(@as(usize, 0), obj.get("permission_denials").?.array.items.len);
}

test "bench-r21: serializeResult omits deferred_tool_use when no call is pending" {
    const allocator = testing.allocator;
    const line = try serializeResult(allocator, .{ .subtype = .success, .stop_reason = "end_turn" }, &.{});
    defer allocator.free(line);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    // Absent, not null: a host that reads the key at all reads it to decide
    // whether something needs resuming.
    try testing.expect(parsed.value.object.get("deferred_tool_use") == null);

    // And the `input` key is omitted rather than faked when the call's
    // arguments could not be rendered as a JSON object.
    const no_input = try serializeResult(allocator, .{
        .subtype = .success,
        .stop_reason = "tool_deferred",
        .deferred_tool_use = .{ .id = "toolu_x", .name = "Bash" },
    }, &.{});
    defer allocator.free(no_input);
    var p2 = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, no_input, .{});
    defer p2.deinit();
    const d2 = p2.value.object.get("deferred_tool_use").?.object;
    try testing.expectEqualStrings("toolu_x", d2.get("id").?.string);
    try testing.expect(d2.get("input") == null);
}

test "serializeInit: system init carries tools, model, cwd, version" {
    const allocator = testing.allocator;
    const tools = [_][]const u8{ "Read", "Write", "Bash" };
    const info = InitInfo{
        .session_id = "sess-xyz",
        .model = "mock-agent",
        .permission_mode = "default",
        .cwd = "/tmp/work",
        .claude_code_version = "0.11.73+abc",
        .tools = &tools,
    };
    const line = try serializeInit(allocator, info);
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("system", obj.get("type").?.string);
    try testing.expectEqualStrings("init", obj.get("subtype").?.string);
    try testing.expect(obj.get("tools") != null);
    try testing.expectEqual(@as(usize, 3), obj.get("tools").?.array.items.len);
    try testing.expectEqualStrings("mock-agent", obj.get("model").?.string);
    try testing.expectEqualStrings("/tmp/work", obj.get("cwd").?.string);
    try testing.expectEqualStrings("0.11.73+abc", obj.get("claude_code_version").?.string);
}

test "serializeInit: apiKeySource, output_style, agents, betas, uuid are present (headless-sdk-03)" {
    const allocator = testing.allocator;
    const agents = [_][]const u8{"reviewer"};
    const info = InitInfo{
        .model = "mock-agent",
        .cwd = "/tmp",
        .claude_code_version = "v",
        .api_key_source = "user",
        .output_style = "concise",
        .agents = &agents,
        .uuid = "11111111-1111-4111-8111-111111111111",
    };
    const line = try serializeInit(allocator, info);
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("user", obj.get("apiKeySource").?.string);
    try testing.expectEqualStrings("concise", obj.get("output_style").?.string);
    try testing.expectEqual(@as(usize, 1), obj.get("agents").?.array.items.len);
    try testing.expectEqualStrings("reviewer", obj.get("agents").?.array.items[0].string);
    try testing.expect(obj.get("betas").? == .array);
    try testing.expectEqualStrings("11111111-1111-4111-8111-111111111111", obj.get("uuid").?.string);
}

test "serializeInit: capabilities names the protocol behaviours, and only implemented ones" {
    // headless, "Read session metadata": the init event "carries an optional
    // `capabilities` array of strings naming the protocol behaviors this
    // Claude Code version implements [...] Check it to feature-detect instead
    // of comparing version strings".
    const allocator = testing.allocator;
    const line = try serializeInit(allocator, .{ .model = "mock-agent", .cwd = "/tmp", .claude_code_version = "v" });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const caps = parsed.value.object.get("capabilities").?;
    try testing.expect(caps == .array);

    var saw_receipt = false;
    for (caps.array.items) |item| {
        try testing.expect(item == .string);
        if (std.mem.eql(u8, item.string, "interrupt_receipt_v1")) saw_receipt = true;
        // The array is a promise about behaviour, so nothing may appear in it
        // that `protocol_capabilities` has not vouched for.
        var known = false;
        for (protocol_capabilities) |cap| {
            if (std.mem.eql(u8, cap, item.string)) known = true;
        }
        try testing.expect(known);
    }
    // `control.dispatchLiveControl` answers an `interrupt` with the
    // `SDKControlInterruptResponse` receipt, so this one is earned.
    try testing.expect(saw_receipt);

    // The capabilities zcode does not implement must stay out of the list; a
    // host that feature-detects on a fabricated entry drops its own guard.
    for (protocol_capabilities) |cap| {
        try testing.expect(!std.mem.eql(u8, cap, "interrupt_cancel_queued_v1"));
        try testing.expect(!std.mem.eql(u8, cap, "ask_user_question_unanswered_v1"));
        try testing.expect(!std.mem.eql(u8, cap, "sdk_mcp_manifests"));
        try testing.expect(!std.mem.eql(u8, cap, "sdk_mcp_tools_list_changed"));
    }
}

test "serializeInit: mcp_servers and plugins are object arrays, not bare strings (headless-sdk-10/18)" {
    const allocator = testing.allocator;
    const servers = [_]McpServerInfo{
        .{ .name = "filesystem", .status = "connected" },
        .{ .name = "flaky", .status = "pending" },
    };
    const plugins = [_]PluginInfo{
        .{ .name = "my-plugin", .path = "/plugins/my-plugin", .version = "1.0.0" },
    };
    const info = InitInfo{
        .model = "mock-agent",
        .cwd = "/tmp",
        .claude_code_version = "v",
        .mcp_servers = &servers,
        .plugins = &plugins,
    };
    const line = try serializeInit(allocator, info);
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    const mcp = obj.get("mcp_servers").?.array.items;
    try testing.expectEqual(@as(usize, 2), mcp.len);
    try testing.expectEqualStrings("filesystem", mcp[0].object.get("name").?.string);
    try testing.expectEqualStrings("connected", mcp[0].object.get("status").?.string);
    try testing.expectEqualStrings("flaky", mcp[1].object.get("name").?.string);
    try testing.expectEqualStrings("pending", mcp[1].object.get("status").?.string);

    const plug = obj.get("plugins").?.array.items;
    try testing.expectEqual(@as(usize, 1), plug.len);
    try testing.expectEqualStrings("my-plugin", plug[0].object.get("name").?.string);
    try testing.expectEqualStrings("/plugins/my-plugin", plug[0].object.get("path").?.string);
    try testing.expectEqualStrings("1.0.0", plug[0].object.get("version").?.string);
}

test "streamInitAndResult: system:init line first, result line last, each parseable" {
    const allocator = testing.allocator;
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();

    const info = InitInfo{ .model = "mock-agent", .cwd = "/tmp", .claude_code_version = "v" };
    const result = Result{ .subtype = .success, .num_turns = 2, .result_text = "hi", .model = "mock-agent" };
    try streamInitAndResult(allocator, buf.writer(), info, result, &.{});

    // Split into NDJSON lines (trailing newline yields a final empty token).
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, buf.items(), '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        try lines.append(allocator, raw);
    }
    try testing.expectEqual(@as(usize, 2), lines.items.len);

    // First line is system:init.
    var first = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, lines.items[0], .{});
    defer first.deinit();
    try testing.expectEqualStrings("system", first.value.object.get("type").?.string);
    try testing.expectEqualStrings("init", first.value.object.get("subtype").?.string);

    // Last line is the result.
    var last = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, lines.items[1], .{});
    defer last.deinit();
    try testing.expectEqualStrings("result", last.value.object.get("type").?.string);
    try testing.expectEqualStrings("success", last.value.object.get("subtype").?.string);
    try testing.expectEqual(@as(i64, 2), last.value.object.get("num_turns").?.integer);
}

test "serializeResult: U+2028 in text is escaped so the line stays NDJSON-safe" {
    const allocator = testing.allocator;
    // result_text contains a raw U+2028 line separator (E2 80 A8).
    const result = Result{ .subtype = .success, .result_text = "a\u{2028}b" };
    const line = try serializeResult(allocator, result, &.{});
    defer allocator.free(line);

    // The raw 3-byte sequence must not survive (it is rewritten to  ).
    try testing.expect(std.mem.indexOf(u8, line, "\u{2028}") == null);
    try testing.expect(std.mem.indexOf(u8, line, "\\u2028") != null);

    // And the line still parses as JSON.
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("result", parsed.value.object.get("type").?.string);
}

test "serializeAssistant: a tool_use whose argument is a scalar-looking string stays one line" {
    const allocator = testing.allocator;
    const args_json = @import("../core/args_json.zig");

    // Walk the whole chain the real fault walked, with no hand-written kv
    // text: a model sends `{"command":"echo hi","timeout":"49\n"}`, the native
    // tool call is flattened to kv text, and the SDK converts it back for the
    // wire. `"49\n"` is not plain, so the kv encoder takes the lossless
    // length-prefixed form; the decoder then used to let JSON's tolerance of
    // trailing whitespace retype it as the number 49 and echo the original
    // bytes -- raw newline included. The NDJSON line split in two,
    // `sdk/stdout_guard.zig` diverted both halves, and the host was left with
    // a `tool_result` that paired with nothing.
    var input: std.json.ObjectMap = .empty;
    defer input.deinit(allocator);
    try input.put(allocator, "command", .{ .string = "echo hi" });
    try input.put(allocator, "timeout", .{ .string = "49\n" });

    const kv = try parse_helpers.argsToKvText(allocator, .{ .object = input });
    defer allocator.free(kv);
    const input_json = try args_json.toJsonObject(allocator, kv);
    defer allocator.free(input_json);

    const line = try serializeAssistant(allocator, .{
        .session_id = "s",
        .uuid = "u",
        .content = &.{.{ .tool_use = .{ .id = "toolu_1", .name = "Bash", .input_json = input_json } }},
    });
    defer allocator.free(line);

    // Exactly one line: the trailing newline, and nothing before it.
    try testing.expectEqual(@as(usize, line.len - 1), std.mem.indexOfScalar(u8, line, '\n').?);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const block = parsed.value.object.get("message").?.object.get("content").?.array.items[0].object;
    const got = block.get("input").?.object.get("timeout").?;
    // And the string the model sent is still a string, byte for byte.
    try testing.expect(got == .string);
    try testing.expectEqualStrings("49\n", got.string);
}

test "serializeAssistant: a newline-bearing tool_use input cannot break the line" {
    const allocator = testing.allocator;
    // Last line of defence, independent of whatever `core/args_json.zig`
    // does: however an `input_json` goes wrong, the envelope must stay
    // parseable so a host's `tool_use`/`tool_result` pairing survives.
    const cases = [_][]const u8{
        // Valid JSON that a document reader accepts and a line reader does
        // not: the newline is whitespace between tokens. Re-serializing drops
        // it and keeps the structure.
        "{\"timeout\":49,\n\"n\":1}",
        // Not valid JSON at all (a raw control byte inside a string). Kept as
        // a JSON string so the defect stays visible to whoever reads the
        // stream, rather than dropped or splicing a broken line.
        "{\"timeout\":\"49\n\"}",
        // A bare newline-terminated scalar, the exact shape the old
        // echo-the-bytes decoder produced.
        "49\n",
    };
    for (cases) |input_json| {
        const line = try serializeAssistant(allocator, .{
            .session_id = "s",
            .uuid = "u",
            .content = &.{.{ .tool_use = .{ .id = "toolu_1", .name = "Bash", .input_json = input_json } }},
        });
        defer allocator.free(line);

        try testing.expectEqual(@as(usize, line.len - 1), std.mem.indexOfScalar(u8, line, '\n').?);
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        const block = parsed.value.object.get("message").?.object.get("content").?.array.items[0].object;
        try testing.expectEqualStrings("toolu_1", block.get("id").?.string);
    }
}

// ── sdk-headless-12: stream_event / hook system / user replay serializers ──

test "serializeStreamEvent: emits a stream_event with a text_delta" {
    const allocator = testing.allocator;
    const line = try serializeStreamEvent(allocator, "hel", "", "u-1", "sess-1");
    defer allocator.free(line);

    try testing.expect(line.len > 0 and line[line.len - 1] == '\n');

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("stream_event", obj.get("type").?.string);
    const event = obj.get("event").?.object;
    try testing.expectEqualStrings("content_block_delta", event.get("type").?.string);
    const delta = event.get("delta").?.object;
    try testing.expectEqualStrings("text_delta", delta.get("type").?.string);
    try testing.expectEqualStrings("hel", delta.get("text").?.string);
    // top-level chunk -> parent_tool_use_id is JSON null
    try testing.expect(obj.get("parent_tool_use_id").? == .null);
    try testing.expectEqualStrings("u-1", obj.get("uuid").?.string);
    try testing.expectEqualStrings("sess-1", obj.get("session_id").?.string);
}

test "serializeStreamEvent: nested chunk carries parent_tool_use_id" {
    const allocator = testing.allocator;
    const line = try serializeStreamEvent(allocator, "x", "tu-9", "", "");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("tu-9", obj.get("parent_tool_use_id").?.string);
    // uuid / session_id omitted when empty
    try testing.expect(obj.get("uuid") == null);
    try testing.expect(obj.get("session_id") == null);
}

test "serializeHookEventSystem: emits a hook_event system message" {
    const allocator = testing.allocator;
    const line = try serializeHookEventSystem(allocator, "PreToolUse", "Bash", "tu-2", "sess-2");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("system", obj.get("type").?.string);
    try testing.expectEqualStrings("hook_event", obj.get("subtype").?.string);
    try testing.expectEqualStrings("PreToolUse", obj.get("hook_event_name").?.string);
    try testing.expectEqualStrings("Bash", obj.get("tool_name").?.string);
    try testing.expectEqualStrings("tu-2", obj.get("tool_use_id").?.string);
    try testing.expectEqualStrings("sess-2", obj.get("session_id").?.string);
}

test "serializeHookLifecycle: started carries no output fields, response carries all of them" {
    const allocator = testing.allocator;

    const started = try serializeHookLifecycle(allocator, .{
        .subtype = "hook_started",
        .hook_id = "h1",
        .hook_name = "/tmp/guard.sh",
        .hook_event = "PreToolUse",
        .session_id = "sess-1",
    });
    defer allocator.free(started);
    var p1 = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, started, .{});
    defer p1.deinit();
    const o1 = p1.value.object;
    try testing.expectEqualStrings("system", o1.get("type").?.string);
    try testing.expectEqualStrings("hook_started", o1.get("subtype").?.string);
    try testing.expectEqualStrings("h1", o1.get("hook_id").?.string);
    try testing.expectEqualStrings("/tmp/guard.sh", o1.get("hook_name").?.string);
    try testing.expectEqualStrings("PreToolUse", o1.get("hook_event").?.string);
    try testing.expectEqualStrings("sess-1", o1.get("session_id").?.string);
    // "Emitted when a hook begins executing" -- there is no output yet.
    try testing.expect(o1.get("stdout") == null);
    try testing.expect(o1.get("exit_code") == null);
    try testing.expect(o1.get("outcome") == null);

    const response = try serializeHookLifecycle(allocator, .{
        .subtype = "hook_response",
        .hook_id = "h1",
        .hook_name = "/tmp/guard.sh",
        .hook_event = "PreToolUse",
        .stdout = "ok\n",
        .stderr = "",
        .output = "ok",
        .exit_code = 0,
        .outcome = "success",
        .uuid = "u-1",
        .session_id = "sess-1",
    });
    defer allocator.free(response);
    var p2 = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, response, .{});
    defer p2.deinit();
    const o2 = p2.value.object;
    try testing.expectEqualStrings("hook_response", o2.get("subtype").?.string);
    try testing.expectEqualStrings("ok\n", o2.get("stdout").?.string);
    // Emitted empty rather than omitted, so a consumer reads it unconditionally.
    try testing.expectEqualStrings("", o2.get("stderr").?.string);
    try testing.expectEqualStrings("ok", o2.get("output").?.string);
    try testing.expectEqual(@as(i64, 0), o2.get("exit_code").?.integer);
    try testing.expectEqualStrings("success", o2.get("outcome").?.string);
    try testing.expectEqualStrings("u-1", o2.get("uuid").?.string);
}

test "serializePermissionDenied: the documented system/permission_denied shape" {
    const allocator = testing.allocator;
    const line = try serializePermissionDenied(allocator, .{
        .tool_name = "Bash",
        .tool_input_json = "{\"command\":\"mkdir denied-live\"}",
        .reason = "nobody can approve this request",
        .permission_mode = "dontAsk",
        .session_id = "sess-pd",
        .uuid = "u-pd",
    });
    defer allocator.free(line);

    // Exactly one line: a stream-json consumer reads it with a line reader.
    try testing.expectEqual(@as(usize, line.len - 1), std.mem.indexOfScalar(u8, line, '\n').?);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("system", obj.get("type").?.string);
    try testing.expectEqualStrings("permission_denied", obj.get("subtype").?.string);
    try testing.expectEqualStrings("Bash", obj.get("tool_name").?.string);
    // `tool_input` is the refused call's real input, as an object (not a
    // string holding JSON) -- the same spelling `permission_denials` uses.
    try testing.expectEqualStrings("mkdir denied-live", obj.get("tool_input").?.object.get("command").?.string);
    try testing.expectEqualStrings("nobody can approve this request", obj.get("reason").?.string);
    try testing.expectEqualStrings("dontAsk", obj.get("permission_mode").?.string);
    try testing.expectEqualStrings("sess-pd", obj.get("session_id").?.string);
    try testing.expectEqualStrings("u-pd", obj.get("uuid").?.string);
}

test "serializePermissionDenied: a newline-bearing input cannot break the line" {
    const allocator = testing.allocator;
    // Same last-line-of-defence property the `tool_use` block has: the
    // envelope must stay one parseable line however the input goes wrong.
    const line = try serializePermissionDenied(allocator, .{
        .tool_name = "Bash",
        .tool_input_json = "{\"command\":\"echo hi\n\"}",
        .reason = "denied\nby rule",
    });
    defer allocator.free(line);

    try testing.expectEqual(@as(usize, line.len - 1), std.mem.indexOfScalar(u8, line, '\n').?);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("permission_denied", obj.get("subtype").?.string);
    try testing.expectEqualStrings("denied\nby rule", obj.get("reason").?.string);
    // An input with no arguments at all omits the key rather than inventing
    // an empty object.
    const bare = try serializePermissionDenied(allocator, .{ .tool_name = "Write", .reason = "denied" });
    defer allocator.free(bare);
    var p2 = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, bare, .{});
    defer p2.deinit();
    try testing.expect(p2.value.object.get("tool_input") == null);
    try testing.expect(p2.value.object.get("permission_mode") == null);
    // `reason` is always present, so a consumer can read it unconditionally.
    try testing.expectEqualStrings("denied", p2.value.object.get("reason").?.string);
}

test "bench-r17: serializeHookNotice carries a hook's systemMessage" {
    const allocator = testing.allocator;
    const line = try serializeHookNotice(allocator, .{
        .message = "the deploy window closes at 16:00",
        .hook_event_name = "PostToolUse",
        .session_id = "sess-hn",
        .uuid = "u-hn",
    });
    defer allocator.free(line);

    // One line: a stream-json consumer reads it with a line reader.
    try testing.expectEqual(@as(usize, line.len - 1), std.mem.indexOfScalar(u8, line, '\n').?);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("system", obj.get("type").?.string);
    try testing.expectEqualStrings("info", obj.get("subtype").?.string);
    try testing.expectEqualStrings("the deploy window closes at 16:00", obj.get("message").?.string);
    try testing.expectEqualStrings("PostToolUse", obj.get("hook_event_name").?.string);
    try testing.expectEqualStrings("sess-hn", obj.get("session_id").?.string);
    try testing.expectEqualStrings("u-hn", obj.get("uuid").?.string);

    // A multi-line warning stays one parseable line, and the optional keys
    // are omitted rather than emitted empty.
    const bare = try serializeHookNotice(allocator, .{ .message = "two\nlines" });
    defer allocator.free(bare);
    try testing.expectEqual(@as(usize, bare.len - 1), std.mem.indexOfScalar(u8, bare, '\n').?);
    var p2 = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, bare, .{});
    defer p2.deinit();
    try testing.expectEqualStrings("two\nlines", p2.value.object.get("message").?.string);
    try testing.expect(p2.value.object.get("hook_event_name") == null);
    try testing.expect(p2.value.object.get("session_id") == null);
}

test "serializeHookEventSystem: omits optional context when empty" {
    const allocator = testing.allocator;
    const line = try serializeHookEventSystem(allocator, "Stop", "", "", "");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("Stop", obj.get("hook_event_name").?.string);
    try testing.expect(obj.get("tool_name") == null);
    try testing.expect(obj.get("tool_use_id") == null);
    try testing.expect(obj.get("session_id") == null);
}

test "serializeUserReplay: re-emits a user message in the canonical shape" {
    const allocator = testing.allocator;
    const line = try serializeUserReplay(allocator, "do the thing", "sess-3");
    defer allocator.free(line);

    try testing.expect(line.len > 0 and line[line.len - 1] == '\n');

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("user", obj.get("type").?.string);
    const message = obj.get("message").?.object;
    try testing.expectEqualStrings("user", message.get("role").?.string);
    try testing.expectEqualStrings("do the thing", message.get("content").?.string);
    try testing.expectEqualStrings("sess-3", obj.get("session_id").?.string);
}

test "headless-sdk-14: serializeForwardedUserText carries parent_tool_use_id and array content" {
    const allocator = testing.allocator;
    const line = try serializeForwardedUserText(allocator, "investigate the bug", "toolu_sess_0", "sess-4", "u-5");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("user", obj.get("type").?.string);
    try testing.expectEqualStrings("toolu_sess_0", obj.get("parent_tool_use_id").?.string);
    try testing.expectEqualStrings("sess-4", obj.get("session_id").?.string);
    try testing.expectEqualStrings("u-5", obj.get("uuid").?.string);
    const content = obj.get("message").?.object.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 1), content.len);
    try testing.expectEqualStrings("text", content[0].object.get("type").?.string);
    try testing.expectEqualStrings("investigate the bug", content[0].object.get("text").?.string);
}

test "headless-sdk-14: validateForwardSubagentTextGate requires --print and stream-json" {
    // Off entirely -> never gated, regardless of the other flags.
    try validateForwardSubagentTextGate(false, .text, false);
    // On, with both requirements met -> passes.
    try validateForwardSubagentTextGate(true, .stream_json, true);
    // On, missing --print -> rejected.
    try testing.expectError(error.ForwardSubagentTextRequiresStreamJson, validateForwardSubagentTextGate(false, .stream_json, true));
    // On, wrong output format -> rejected.
    try testing.expectError(error.ForwardSubagentTextRequiresStreamJson, validateForwardSubagentTextGate(true, .json, true));
}

test "bench-r1 headless-contract: validatePartialMessagesGate requires --print and stream-json" {
    // The flag table says --include-partial-messages "Requires --print and
    // --output-format stream-json", and the headless page says an invalid
    // flag is reported "to stderr before the run starts". zcode accepted the
    // combination silently: the run made its request, printed a normal `json`
    // envelope and exited 0, so the partial messages the caller asked for
    // were the one thing that did not happen and nothing said so.
    try validatePartialMessagesGate(true, .stream_json, true);
    // Absent flag: never a usage error, whatever the format.
    try validatePartialMessagesGate(true, .json, false);
    try validatePartialMessagesGate(false, .text, false);
    // Present but unusable: refused before any request.
    try testing.expectError(error.PartialMessagesRequiresStreamJson, validatePartialMessagesGate(true, .json, true));
    try testing.expectError(error.PartialMessagesRequiresStreamJson, validatePartialMessagesGate(true, .text, true));
    try testing.expectError(error.PartialMessagesRequiresStreamJson, validatePartialMessagesGate(false, .stream_json, true));
}

test "headless-sdk-15: validatePromptSuggestionsGate requires --print and stream-json" {
    // Off entirely -> never gated, regardless of the other flags.
    try validatePromptSuggestionsGate(false, .text, false);
    // On, with both requirements met -> passes.
    try validatePromptSuggestionsGate(true, .stream_json, true);
    // On, missing --print -> rejected.
    try testing.expectError(error.PromptSuggestionsRequiresStreamJson, validatePromptSuggestionsGate(false, .stream_json, true));
    // On, wrong output format -> rejected.
    try testing.expectError(error.PromptSuggestionsRequiresStreamJson, validatePromptSuggestionsGate(true, .json, true));
}

// ── headless-sdk-05/missed-186: result uuid / user_message_uuid ────────────

test "serializeResult: carries a required uuid and an optional user_message_uuid" {
    const allocator = testing.allocator;
    const result = Result{
        .subtype = .success,
        .result_text = "ok",
        .uuid = "22222222-2222-4222-8222-222222222222",
        .user_message_uuid = "client-uuid-1",
    };
    const line = try serializeResult(allocator, result, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("22222222-2222-4222-8222-222222222222", obj.get("uuid").?.string);
    try testing.expectEqualStrings("client-uuid-1", obj.get("user_message_uuid").?.string);
}

test "serializeResult: omits user_message_uuid when empty" {
    const allocator = testing.allocator;
    const line = try serializeResult(allocator, .{ .subtype = .success }, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("user_message_uuid") == null);
    // uuid is still present (possibly empty) since it is non-optional.
    try testing.expect(parsed.value.object.get("uuid") != null);
}

// ── headless-sdk-07: permission_denials use `tool_input`, not `tool_use_input` ──

test "serializeResult: permission_denials entry key is tool_input" {
    const allocator = testing.allocator;
    const denials = [_]PermissionDenial{
        .{ .tool_name = "Bash", .tool_use_id = "tu-1", .tool_input_json = "{\"command\":\"rm -rf /\"}" },
    };
    const line = try serializeResult(allocator, .{ .subtype = .success }, &denials);
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const entry = parsed.value.object.get("permission_denials").?.array.items[0].object;
    try testing.expectEqualStrings("rm -rf /", entry.get("tool_input").?.object.get("command").?.string);
    try testing.expect(entry.get("tool_use_input") == null);
}

// ── headless-sdk-09: usage/modelUsage carry the full reference shape ───────

test "serializeResult: usage and modelUsage carry cache token fields and shape-stability keys" {
    const allocator = testing.allocator;
    const result = Result{
        .subtype = .success,
        .model = "claude-sonnet-4",
        .usage = .{
            .input_tokens = 10,
            .output_tokens = 5,
            .cache_creation_input_tokens = 3,
            .cache_read_input_tokens = 7,
        },
    };
    const line = try serializeResult(allocator, result, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const usage = parsed.value.object.get("usage").?.object;
    try testing.expectEqual(@as(i64, 3), usage.get("cache_creation_input_tokens").?.integer);
    try testing.expectEqual(@as(i64, 7), usage.get("cache_read_input_tokens").?.integer);
    try testing.expectEqualStrings("standard", usage.get("service_tier").?.string);
    try testing.expect(usage.get("output_tokens_details").?.object.get("thinking_tokens") != null);

    // The per-model entry is the OTHER documented schema: it must not have
    // picked up `usage`'s snake_case keys or its shape-stability block.
    const model_usage = parsed.value.object.get("modelUsage").?.object.get("claude-sonnet-4").?.object;
    try testing.expectEqual(@as(i64, 3), model_usage.get("cacheCreationInputTokens").?.integer);
    try testing.expectEqual(@as(i64, 7), model_usage.get("cacheReadInputTokens").?.integer);
    try testing.expect(model_usage.get("cache_creation_input_tokens") == null);
    try testing.expect(model_usage.get("cache_read_input_tokens") == null);
    try testing.expect(model_usage.get("service_tier") == null);
}

test "serializeResult: the modelUsage entry carries the documented ModelUsage shape" {
    const allocator = testing.allocator;
    const result = Result{
        .subtype = .success,
        .model = "claude-sonnet-4-5-20250929",
        .total_cost_usd = 0.0042,
        .usage = .{
            .input_tokens = 643,
            .output_tokens = 11,
            .cache_creation_input_tokens = 256,
            .cache_read_input_tokens = 2048,
        },
        .model_context_window = 200_000,
        .max_output_tokens = 16_384,
    };
    const line = try serializeResult(allocator, result, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const entry = parsed.value.object.get("modelUsage").?.object
        .get("claude-sonnet-4-5-20250929").?.object;

    // Every non-optional field of the documented `ModelUsage` type, in the
    // documented spelling. A breakdown keyed by the model but written in the
    // `usage` block's schema is not the breakdown a scripted caller reads.
    try testing.expectEqual(@as(i64, 643), entry.get("inputTokens").?.integer);
    try testing.expectEqual(@as(i64, 11), entry.get("outputTokens").?.integer);
    try testing.expectEqual(@as(i64, 256), entry.get("cacheCreationInputTokens").?.integer);
    try testing.expectEqual(@as(i64, 2048), entry.get("cacheReadInputTokens").?.integer);
    try testing.expectEqual(@as(i64, 0), entry.get("webSearchRequests").?.integer);
    try testing.expectApproxEqAbs(@as(f64, 0.0042), entry.get("costUSD").?.float, 1e-9);
    try testing.expectEqual(@as(i64, 200_000), entry.get("contextWindow").?.integer);
    try testing.expectEqual(@as(i64, 16_384), entry.get("maxOutputTokens").?.integer);

    // `usage` keeps the API's own snake_case block -- the two schemas are
    // serialized by two writers and neither may drift into the other.
    const usage = parsed.value.object.get("usage").?.object;
    try testing.expectEqual(@as(i64, 643), usage.get("input_tokens").?.integer);
    try testing.expectEqual(@as(i64, 2048), usage.get("cache_read_input_tokens").?.integer);
    try testing.expect(usage.get("inputTokens") == null);
}

test "serializeResult: the error arm carries errors[] alongside the accounting fields" {
    const allocator = testing.allocator;
    const result = Result{
        .subtype = .error_max_turns,
        .session_id = "sess-err",
        .result_text = "Reached the maximum number of turns.",
        .num_turns = 4,
        .total_cost_usd = 0.0031,
        .usage = .{ .input_tokens = 2048, .output_tokens = 36 },
        .model = "claude-sonnet-4-5-20250929",
        .model_context_window = 200_000,
        .max_output_tokens = 16_384,
        .duration_ms = 4100,
        .duration_api_ms = 900,
        .uuid = "11111111-2222-4333-8444-555555555555",
    };
    const line = try serializeResult(allocator, result, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    // The error arm loses `result` in the reference and gains `errors`; zcode
    // keeps `result` (so `jq -r .result` still reports the failure) and must
    // additionally publish the array form.
    const errors = obj.get("errors").?.array.items;
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings("Reached the maximum number of turns.", errors[0].string);
    try testing.expectEqualStrings("Reached the maximum number of turns.", obj.get("error").?.string);

    // Everything the success arm accounts for is still here: a failed run
    // spent the tokens, and whoever bills from the envelope needs them.
    try testing.expectEqual(true, obj.get("is_error").?.bool);
    try testing.expectEqual(@as(i64, 4), obj.get("num_turns").?.integer);
    try testing.expectEqual(@as(i64, 4100), obj.get("duration_ms").?.integer);
    try testing.expectEqual(@as(i64, 2048), obj.get("usage").?.object.get("input_tokens").?.integer);
    try testing.expect(obj.get("total_cost_usd").?.float > 0);
    try testing.expect(obj.get("permission_denials").? == .array);
    try testing.expectEqual(
        @as(i64, 200_000),
        obj.get("modelUsage").?.object.get("claude-sonnet-4-5-20250929").?.object
            .get("contextWindow").?.integer,
    );
    try testing.expectEqualStrings("sess-err", obj.get("session_id").?.string);
    try testing.expectEqualStrings("11111111-2222-4333-8444-555555555555", obj.get("uuid").?.string);
}

test "serializeResult: a caller-supplied errors list is serialized verbatim" {
    const allocator = testing.allocator;
    const msgs = [_][]const u8{ "first failure", "second failure" };
    const line = try serializeResult(allocator, .{
        .subtype = .error_during_execution,
        .result_text = "second failure",
        .errors = &msgs,
    }, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const errors = parsed.value.object.get("errors").?.array.items;
    try testing.expectEqual(@as(usize, 2), errors.len);
    try testing.expectEqualStrings("first failure", errors[0].string);
    try testing.expectEqualStrings("second failure", errors[1].string);
}

test "serializeResult: the success arm has no errors key" {
    const allocator = testing.allocator;
    const line = try serializeResult(allocator, .{
        .subtype = .success,
        .result_text = "all good",
    }, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    // `errors` belongs to the error arm only: on a successful run its
    // presence would tell a consumer branching on it that something failed.
    try testing.expect(parsed.value.object.get("errors") == null);
    try testing.expect(parsed.value.object.get("error") == null);
    try testing.expectEqualStrings("all good", parsed.value.object.get("result").?.string);
}

// ── headless-sdk-08/missed-182/missed-184: assistant content blocks ────────

test "serializeAssistant: text-only message carries model, id, stop_reason, usage" {
    const allocator = testing.allocator;
    const line = try serializeAssistant(allocator, .{
        .session_id = "sess-1",
        .content = &.{.{ .text = "all done" }},
        .uuid = "u-1",
        .model = "mock-agent",
        .message_id = "msg-1",
        .stop_reason = "end_turn",
        .usage = .{ .input_tokens = 12, .output_tokens = 4 },
    });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("assistant", obj.get("type").?.string);
    const message = obj.get("message").?.object;
    try testing.expectEqualStrings("msg-1", message.get("id").?.string);
    try testing.expectEqualStrings("mock-agent", message.get("model").?.string);
    try testing.expectEqualStrings("assistant", message.get("role").?.string);
    try testing.expectEqualStrings("end_turn", message.get("stop_reason").?.string);
    try testing.expectEqual(@as(i64, 12), message.get("usage").?.object.get("input_tokens").?.integer);
    const content = message.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 1), content.len);
    try testing.expectEqualStrings("text", content[0].object.get("type").?.string);
    try testing.expectEqualStrings("all done", content[0].object.get("text").?.string);
}

test "serializeResult: the measured durations ride on the envelope" {
    const allocator = testing.allocator;
    const line = try serializeResult(allocator, .{
        .session_id = "sess-dur",
        .result_text = "done",
        .num_turns = 2,
        .duration_ms = 1734,
        .duration_api_ms = 421,
    }, &.{});
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    // Both documented fields are serialized unconditionally, so a builder that
    // forgets to fill them ships 0/0 -- a run that took no time and spent none
    // of it on the model. These are the values a measured span would hand over.
    try testing.expectEqual(@as(i64, 1734), obj.get("duration_ms").?.integer);
    try testing.expectEqual(@as(i64, 421), obj.get("duration_api_ms").?.integer);
}

test "serializeAssistant: a mid-turn tool_use event carries its own step's usage" {
    const allocator = testing.allocator;
    const line = try serializeAssistant(allocator, .{
        .session_id = "sess-1",
        .uuid = "u-9",
        .model = "mock-agent",
        .message_id = "msg-sess-1-1",
        // The step that REQUESTED this call, not the run total.
        .usage = .{
            .input_tokens = 1201,
            .output_tokens = 17,
            .cache_creation_input_tokens = 64,
            .cache_read_input_tokens = 0,
        },
        .content = &.{.{ .tool_use = .{ .id = "tu-7", .name = "Bash", .input_json = "{\"command\":\"ls\"}" } }},
    });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const message = parsed.value.object.get("message").?.object;
    // Per-step usage is present on an in-progress event; stop_reason still is
    // not, because the turn has not concluded.
    try testing.expect(message.get("stop_reason").? == .null);
    const usage = message.get("usage").?.object;
    try testing.expectEqual(@as(i64, 1201), usage.get("input_tokens").?.integer);
    try testing.expectEqual(@as(i64, 64), usage.get("cache_creation_input_tokens").?.integer);
    // The de-duplication key every event from one response shares.
    try testing.expectEqualStrings("msg-sess-1-1", message.get("id").?.string);
}

test "serializeAssistant: an event with no response behind it omits usage (null stop_reason)" {
    const allocator = testing.allocator;
    const line = try serializeAssistant(allocator, .{
        .session_id = "sess-1",
        .uuid = "u-2",
        .content = &.{.{ .tool_use = .{ .id = "tu-1", .name = "Bash", .input_json = "{\"command\":\"ls\"}" } }},
    });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const message = parsed.value.object.get("message").?.object;
    try testing.expect(message.get("stop_reason").? == .null);
    try testing.expect(message.get("usage") == null);
    const block = message.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("tool_use", block.get("type").?.string);
    try testing.expectEqualStrings("tu-1", block.get("id").?.string);
    try testing.expectEqualStrings("Bash", block.get("name").?.string);
    try testing.expectEqualStrings("ls", block.get("input").?.object.get("command").?.string);
}

test "serializeAssistant: a thinking block round-trips" {
    const allocator = testing.allocator;
    const line = try serializeAssistant(allocator, .{
        .session_id = "sess-1",
        .uuid = "u-3",
        .content = &.{.{ .thinking = "let me consider..." }},
    });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const block = parsed.value.object.get("message").?.object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("thinking", block.get("type").?.string);
    try testing.expectEqualStrings("let me consider...", block.get("thinking").?.string);
}

test "headless-sdk-missed-184: a thinking block precedes the final text block, in the exact order headless.zig builds them" {
    const allocator = testing.allocator;
    // Mirrors the content_buf construction in sdk/headless.zig's two
    // serializeAssistant call sites: a real thinking block (only ever from
    // TurnResult.final_thinking) goes first, the final text always last.
    const line = try serializeAssistant(allocator, .{
        .session_id = "sess-1",
        .uuid = "u-4",
        .model = "mock-agent",
        .stop_reason = "end_turn",
        .usage = .{ .input_tokens = 5, .output_tokens = 7 },
        .content = &.{
            .{ .thinking = "the user asked for X; I recalled it directly" },
            .{ .text = "here is X" },
        },
    });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("message").?.object.get("content").?.array.items;
    try testing.expectEqual(@as(usize, 2), content.len);
    try testing.expectEqualStrings("thinking", content[0].object.get("type").?.string);
    try testing.expectEqualStrings("the user asked for X; I recalled it directly", content[0].object.get("thinking").?.string);
    try testing.expectEqualStrings("text", content[1].object.get("type").?.string);
    try testing.expectEqualStrings("here is X", content[1].object.get("text").?.string);
}

test "serializeAssistant: parent_tool_use_id null when top-level, string when set" {
    const allocator = testing.allocator;
    const top = try serializeAssistant(allocator, .{
        .session_id = "s",
        .uuid = "u",
        .content = &.{.{ .text = "x" }},
    });
    defer allocator.free(top);
    var p1 = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, top, .{});
    defer p1.deinit();
    try testing.expect(p1.value.object.get("parent_tool_use_id").? == .null);

    const nested = try serializeAssistant(allocator, .{
        .session_id = "s",
        .uuid = "u",
        .content = &.{.{ .text = "x" }},
        .parent_tool_use_id = "tu-parent",
    });
    defer allocator.free(nested);
    var p2 = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, nested, .{});
    defer p2.deinit();
    try testing.expectEqualStrings("tu-parent", p2.value.object.get("parent_tool_use_id").?.string);
}

test "serializeUserToolResult: emits a tool_result content block" {
    const allocator = testing.allocator;
    const line = try serializeUserToolResult(allocator, "sess-1", "tu-1", "file written", false, "u-4");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("user", obj.get("type").?.string);
    try testing.expect(obj.get("parent_tool_use_id").? == .null);
    const block = obj.get("message").?.object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("tool_result", block.get("type").?.string);
    try testing.expectEqualStrings("tu-1", block.get("tool_use_id").?.string);
    try testing.expectEqualStrings("file written", block.get("content").?.string);
    try testing.expectEqual(false, block.get("is_error").?.bool);
    try testing.expectEqualStrings("sess-1", obj.get("session_id").?.string);
    try testing.expectEqualStrings("u-4", obj.get("uuid").?.string);
}

test "serializeUserToolResult: is_error true for a denied/failed tool call" {
    const allocator = testing.allocator;
    const line = try serializeUserToolResult(allocator, "sess-1", "tu-2", "permission denied", true, "u-5");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const block = parsed.value.object.get("message").?.object.get("content").?.array.items[0].object;
    try testing.expectEqual(true, block.get("is_error").?.bool);
}

// ── headless-sdk-15/16/missed-185: prompt_suggestion / commands_changed /
//    auth_status wire-format serializers ──────────────────────────────────

test "serializePromptSuggestion: emits the predicted prompt shape" {
    const allocator = testing.allocator;
    const line = try serializePromptSuggestion(allocator, "add a test for the edge case", "sess-1", "u-1");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("prompt_suggestion", obj.get("type").?.string);
    try testing.expectEqualStrings("add a test for the edge case", obj.get("suggestion").?.string);
    try testing.expectEqualStrings("sess-1", obj.get("session_id").?.string);
    try testing.expectEqualStrings("u-1", obj.get("uuid").?.string);
}

test "serializeCommandsChanged: pushes the full replacement command list" {
    const allocator = testing.allocator;
    const commands = [_][]const u8{ "help", "clear", "compact" };
    const line = try serializeCommandsChanged(allocator, &commands, "sess-2", "u-2");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("system", obj.get("type").?.string);
    try testing.expectEqualStrings("commands_changed", obj.get("subtype").?.string);
    try testing.expectEqual(@as(usize, 3), obj.get("commands").?.array.items.len);
    try testing.expectEqualStrings("compact", obj.get("commands").?.array.items[2].string);
}

test "serializeAuthStatus: carries isAuthenticating, output lines, and omits error when empty" {
    const allocator = testing.allocator;
    const output_lines = [_][]const u8{"visit https://example.com/device to authorize"};
    const line = try serializeAuthStatus(allocator, true, &output_lines, "", "sess-3", "u-3");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("auth_status", obj.get("type").?.string);
    try testing.expectEqual(true, obj.get("isAuthenticating").?.bool);
    try testing.expectEqual(@as(usize, 1), obj.get("output").?.array.items.len);
    try testing.expect(obj.get("error") == null);
}

test "serializeAuthStatus: carries an error message when set" {
    const allocator = testing.allocator;
    const line = try serializeAuthStatus(allocator, false, &.{}, "token exchange failed", "sess-4", "u-4");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("token exchange failed", parsed.value.object.get("error").?.string);
}

test "serializeApiRetry: the documented system/api_retry shape" {
    const allocator = testing.allocator;
    const line = try serializeApiRetry(allocator, .{
        .attempt = 2,
        .max_retries = 3,
        .retry_delay_ms = 1_500,
        .error_status = 529,
        .error_category = "overloaded",
        .session_id = "sess-r",
        .uuid = "u-r",
    });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("system", obj.get("type").?.string);
    try testing.expectEqualStrings("api_retry", obj.get("subtype").?.string);
    try testing.expectEqual(@as(i64, 2), obj.get("attempt").?.integer);
    try testing.expectEqual(@as(i64, 3), obj.get("max_retries").?.integer);
    try testing.expectEqual(@as(i64, 1_500), obj.get("retry_delay_ms").?.integer);
    try testing.expectEqual(@as(i64, 529), obj.get("error_status").?.integer);
    try testing.expectEqualStrings("overloaded", obj.get("error").?.string);
    try testing.expectEqualStrings("sess-r", obj.get("session_id").?.string);
    try testing.expectEqualStrings("u-r", obj.get("uuid").?.string);
}

test "serializeApiRetry: an attempt with no HTTP response reports error_status null" {
    const allocator = testing.allocator;
    const line = try serializeApiRetry(allocator, .{
        .attempt = 1,
        .max_retries = 2,
        .retry_delay_ms = 100,
        .error_status = 0,
        .error_category = "unknown",
        .uuid = "u-r2",
    });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expect(obj.get("error_status").? == .null);
    try testing.expectEqualStrings("unknown", obj.get("error").?.string);
    // session_id is the only optional key; absent rather than empty.
    try testing.expect(obj.get("session_id") == null);
}

test "serializeInit: plugin_errors carries plugin/type/message/path when a plugin fails to load" {
    const allocator = testing.allocator;
    const errors = [_]PluginErrorInfo{.{
        .plugin = "no-such-plugin-dir",
        .type = "missing_path",
        .message = "plugin directory does not exist",
        .path = "/tmp/no-such-plugin-dir",
    }};
    const line = try serializeInit(allocator, .{
        .session_id = "sess-p",
        .model = "m",
        .plugin_errors = &errors,
        .uuid = "u-p",
    });
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const arr = parsed.value.object.get("plugin_errors").?.array;
    try testing.expectEqual(@as(usize, 1), arr.items.len);
    const first = arr.items[0].object;
    try testing.expectEqualStrings("no-such-plugin-dir", first.get("plugin").?.string);
    try testing.expectEqualStrings("missing_path", first.get("type").?.string);
    try testing.expectEqualStrings("plugin directory does not exist", first.get("message").?.string);
    try testing.expectEqualStrings("/tmp/no-such-plugin-dir", first.get("path").?.string);
}

// "The key is omitted when there are no errors" -- a CI gate tests for the
// key's presence, so an always-emitted empty array would make it fire on
// every clean run.
test "serializeInit: plugin_errors is omitted entirely when nothing failed, and path is omitted when unknown" {
    const allocator = testing.allocator;
    const clean = try serializeInit(allocator, .{ .model = "m", .uuid = "u" });
    defer allocator.free(clean);
    try testing.expect(std.mem.indexOf(u8, clean, "plugin_errors") == null);

    const errors = [_]PluginErrorInfo{.{ .plugin = "dep", .type = "unsatisfied_dependency" }};
    const line = try serializeInit(allocator, .{ .model = "m", .uuid = "u", .plugin_errors = &errors });
    defer allocator.free(line);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const first = parsed.value.object.get("plugin_errors").?.array.items[0].object;
    try testing.expectEqualStrings("", first.get("message").?.string);
    try testing.expect(first.get("path") == null);
}

test "bench-r15 startup failure: the documented error_during_execution result" {
    const allocator = testing.allocator;
    const message = "Temp directory /tmp/claude-501 is not a directory (may be an attacker-planted symlink). Refusing to use it.";
    const line = try serializeStartupFailureResult(
        allocator,
        .temp_dir_unusable,
        message,
        "",
        "u-startup",
    );
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("result", obj.get("type").?.string);
    try testing.expectEqualStrings("error_during_execution", obj.get("subtype").?.string);
    try testing.expectEqual(true, obj.get("is_error").?.bool);
    try testing.expectEqualStrings("temp_dir_unusable", obj.get("startup_failure_reason").?.string);

    // "That result carries zeroed totals, and its `errors` array carries the
    // failure message."
    try testing.expectEqual(@as(i64, 0), obj.get("num_turns").?.integer);
    try testing.expectEqual(@as(f64, 0), switch (obj.get("total_cost_usd").?) {
        .integer => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        else => unreachable,
    });
    try testing.expectEqual(@as(i64, 0), obj.get("duration_ms").?.integer);
    try testing.expectEqual(@as(i64, 0), obj.get("usage").?.object.get("input_tokens").?.integer);
    try testing.expectEqual(@as(i64, 0), obj.get("usage").?.object.get("output_tokens").?.integer);
    const errors = obj.get("errors").?.array.items;
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings(message, errors[0].string);
}

// "The field is absent on every other result" -- a host branches on the key's
// presence to decide between offering a fix and retrying, so a normal failure
// must not carry one.
test "bench-r15 startup failure: startup_failure_reason is absent on an ordinary result" {
    const allocator = testing.allocator;

    const ok = try serializeResult(allocator, .{ .subtype = .success, .result_text = "done" }, &.{});
    defer allocator.free(ok);
    try testing.expect(std.mem.indexOf(u8, ok, "startup_failure_reason") == null);

    const failed = try serializeResult(
        allocator,
        .{ .subtype = .error_max_turns, .result_text = "out of turns" },
        &.{},
    );
    defer allocator.free(failed);
    try testing.expect(std.mem.indexOf(u8, failed, "startup_failure_reason") == null);
}

// The wire spelling of every documented SDKStartupFailureReason value is its
// tag name, so a rename cannot silently change the contract a host switches
// on.
test "bench-r15 startup failure: every reason spells itself on the wire" {
    const info = @typeInfo(StartupFailureReason).@"enum";
    inline for (info.field_names, 0..) |name, idx| {
        const value: StartupFailureReason = @fromBackingInt(@intCast(idx));
        try testing.expectEqualStrings(name, value.toString());
    }
    try testing.expectEqualStrings("temp_dir_unusable", StartupFailureReason.temp_dir_unusable.toString());
    try testing.expectEqualStrings("config_file_invalid", StartupFailureReason.config_file_invalid.toString());
}

test "bench-r15 session state: the documented SDKSessionStateChangedMessage shape" {
    const allocator = testing.allocator;
    const line = try serializeSessionStateChanged(allocator, .idle, "sess-state", "u-state");
    defer allocator.free(line);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("system", obj.get("type").?.string);
    try testing.expectEqualStrings("session_state_changed", obj.get("subtype").?.string);
    try testing.expectEqualStrings("idle", obj.get("state").?.string);
    try testing.expectEqualStrings("sess-state", obj.get("session_id").?.string);
    try testing.expectEqualStrings("u-state", obj.get("uuid").?.string);
    try testing.expect(std.mem.endsWith(u8, line, "\n"));
}

test "bench-r15 session state: the three documented state values" {
    const allocator = testing.allocator;
    for ([_]SessionState{ .running, .idle, .requires_action }) |state| {
        const line = try serializeSessionStateChanged(allocator, state, "s", "u");
        defer allocator.free(line);
        var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(state.toString(), parsed.value.object.get("state").?.string);
    }
    try testing.expectEqualStrings("requires_action", SessionState.requires_action.toString());
}
