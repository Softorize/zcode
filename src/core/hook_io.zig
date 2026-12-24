//! P3 (PRD #534) hook JSON contract. Builds the JSON payload Claude Code passes
//! to a hook on stdin and parses the `hookSpecificOutput` a hook may print on
//! stdout. Parsing is tolerant: empty or invalid output yields defaults (hooks
//! are allowed to communicate via exit code only).

const std = @import("std");
const sb = @import("std_io.zig");
const arg_parse = @import("../tools/arg_parse.zig");

/// The four documented `hookSpecificOutput.permissionDecision` values, plus
/// `.none` for a hook that decided nothing.
///
/// `.deferred` is the wire value `"defer"` -- spelled out here because `defer`
/// is a Zig keyword, and spelled as its own value rather than folded onto
/// `.ask` or `.none` because folding it is a fail-open: an unrecognised
/// decision reads as "this hook said nothing", and the call then falls through
/// to the ordinary approval flow where an allow rule can authorise it. See
/// `hooks.HookPermission`.
pub const PermissionDecision = enum { allow, deny, ask, deferred, none };

/// Extracted, normalized view of a hook's stdout JSON. String fields borrow from
/// the owned `Parsed` value (or, for the re-serialized raw fields, from the
/// `Result.owned` storage), so keep `Result` alive while using them.
pub const Output = struct {
    permission_decision: PermissionDecision = .none,
    additional_context: ?[]const u8 = null,
    decision: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    continue_run: ?bool = null,
    suppress_output: ?bool = null,
    // hooks-04: the rest of the stdout sync contract (types/hooks.ts:50-166).
    stop_reason: ?[]const u8 = null,
    system_message: ?[]const u8 = null,
    permission_decision_reason: ?[]const u8 = null,
    // updated_input / updated_tool_output / updated_mcp_tool_output are
    // non-string JSON values, so they are re-serialized into `Result.owned`
    // (the parsed value is freed when the caller is done, but these raw slices
    // must outlive that).
    //
    // `watch_paths` is parsed but not yet acted on. FileChanged watching
    // itself is live -- `core/file_watcher.zig` watches every file a
    // `matcher` names -- but the DYNAMIC half ("return `watchPaths` from a
    // hook to update the watch list") has no feed from here to
    // `file_watcher.Watcher.setDynamicPaths` yet, so a hook that returns it
    // is still a no-op.
    updated_input: ?[]const u8 = null,
    /// `hookSpecificOutput.updatedToolOutput`: "Replaces the tool's output
    /// with the provided value before it is sent to Claude. The value must
    /// match the tool's output shape."
    ///
    /// Deliberately separate from `additional_context`, which the same
    /// section contrasts it with: `decision: "block"` "adds the `reason` next
    /// to the tool result. Claude still sees the original output; to replace
    /// it, use `updatedToolOutput`". A hook that redacts a secret out of a
    /// command's stdout is only redacting if the original is GONE, so folding
    /// this onto the append-beside carrier would be worse than not parsing it.
    ///
    /// Captured raw (any JSON value: the built-in tools take an object, an MCP
    /// tool "a string or an array of content blocks") and converted to the
    /// flat text zcode's tool-result channel carries by
    /// `hooks.flattenUpdatedToolOutput`.
    updated_tool_output: ?[]const u8 = null,
    /// `hookSpecificOutput.updatedMCPToolOutput`: "Replaces the output for MCP
    /// tools only. Prefer `updatedToolOutput`, which also works for built-in
    /// tools." Its own field because the "MCP tools only" half is a real
    /// restriction the apply site enforces -- see `agent_tools`.
    updated_mcp_tool_output: ?[]const u8 = null,
    /// `hookSpecificOutput.initialUserMessage`, SessionStart's: "String used
    /// as the first user message of the session, in non-interactive mode with
    /// the `-p` flag. It becomes the first turn even if you pass no prompt. A
    /// prompt you do pass follows as the next turn."
    ///
    /// Not `additional_context`: that one is "added to Claude's context ...
    /// before the first prompt" and rides along with the turn the user
    /// started. This one IS a turn, which is why it cannot share a carrier
    /// with anything -- the consumer has to run a model request for it.
    initial_user_message: ?[]const u8 = null,
    watch_paths: ?[]const u8 = null,
    retry: ?bool = null,
    // `hookSpecificOutput.decision`, the OBJECT spelling PermissionRequest
    // answers with (hooks#permissionrequest-decision-control):
    // `{behavior, updatedInput, updatedPermissions, message, interrupt}`.
    // Deliberately separate from the flat `permissionDecision`/`updatedInput`
    // pair above, which is PreToolUse's spelling, and from the top-level
    // `decision` STRING ("block"), so no two spellings overwrite each other.
    // Only `hooks.zig` folds these onto the shared carriers, and only for the
    // one event that documents them.
    decision_behavior: ?[]const u8 = null,
    decision_updated_input: ?[]const u8 = null,
    decision_message: ?[]const u8 = null,
    decision_interrupt: ?bool = null,
    /// `decision.updatedPermissions`, the permission update entries a
    /// PermissionRequest `allow` may ride with: "For `"allow"` only: array of
    /// permission update entries to apply, such as adding an allow rule or
    /// changing the session permission mode".
    ///
    /// An ARRAY, so it is re-serialized into `Result.owned` like
    /// `updated_input`, and parsed by `core/permission_updates.zig` at the
    /// apply site rather than here -- this module's job is to surface the
    /// field, not to decide what an entry means.
    ///
    /// The "for `allow` only" half is enforced in `hooks.zig`, which is where
    /// the behavior is resolved: it clears this field for every behavior but
    /// `allow`, and for every event but `PermissionRequest`.
    decision_updated_permissions: ?[]const u8 = null,
    /// `hookSpecificOutput.action` / `.content`, the answer spelling the
    /// Elicitation and ElicitationResult events use: "To answer, decline, or
    /// cancel, exit 0 and print a `hookSpecificOutput` object with an
    /// `action`", where the documented values are `accept` / `decline` /
    /// `cancel` and `content` carries "the form field values".
    ///
    /// Kept separate from every other carrier above because this one is a
    /// REPLY the MCP server receives, not a permission verdict: folding it
    /// onto `permission_decision` would let an `accept` here grant a tool
    /// call. `content` is an object, so it is re-serialized into
    /// `Result.owned` like `updated_input`.
    action: ?[]const u8 = null,
    content: ?[]const u8 = null,
};

pub const Result = struct {
    parsed: ?std.json.Parsed(std.json.Value) = null,
    output: Output = .{},
    // Allocator + re-serialized raw JSON slices (updated_input etc.) that must
    // outlive `parsed`. Owned here and freed in deinit.
    allocator: ?std.mem.Allocator = null,
    owned: std.ArrayList([]u8) = .empty,

    /// Did the hook's stdout parse as "a single JSON object"?
    ///
    /// That is the exact condition the docs branch on: "Stdout is parsed as
    /// JSON if it is a single JSON object. Otherwise it is plain text, which
    /// UserPromptSubmit, UserPromptExpansion, SessionStart, and PostModelSwitch
    /// add as context." A caller deciding whether it is holding structured
    /// output or a line of prose has to ask this, not re-parse the bytes.
    pub fn isJsonObject(self: *const Result) bool {
        const p = self.parsed orelse return false;
        return p.value == .object;
    }

    pub fn deinit(self: *Result) void {
        if (self.allocator) |a| {
            for (self.owned.items) |slice| a.free(slice);
            self.owned.deinit(a);
        }
        if (self.parsed) |*p| p.deinit();
        self.parsed = null;
    }
};

/// hooks-permissions-09: base fields the reference's shared `Se` zod schema
/// puts on EVERY hook invocation, tool or lifecycle alike -- `session_id`,
/// `transcript_path`, `permission_mode`, `agent_id`, `prompt_id`,
/// `agent_type`. (`effort` is still not modeled: zcode has no
/// reference-shaped effort tag to surface at the hook layer yet.) An empty
/// string means "the caller had nothing to report" and the field is omitted
/// entirely, not emitted as `""`, so a hook script's `.session_id // empty`
/// idiom sees an absent key rather than a blank one.
pub const HookBaseFields = struct {
    session_id: []const u8 = "",
    transcript_path: []const u8 = "",
    permission_mode: []const u8 = "",
    agent_id: []const u8 = "",
    prompt_id: []const u8 = "",
    /// The documented common field: "Agent name (for example, `"Explore"` or
    /// `"security-reviewer"`). Present when the session uses `--agent` or the
    /// hook fires inside a subagent. For subagents, the subagent's type takes
    /// precedence over the session's `--agent` value." It is the resolved
    /// `name` from the agent's frontmatter, not the filename -- which is also
    /// what a `SubagentStart` matcher selects on.
    agent_type: []const u8 = "",
};

fn writeBaseFields(w: anytype, base: HookBaseFields) !void {
    if (base.session_id.len > 0) try w.print(",\"session_id\":{f}", .{std.json.fmt(base.session_id, .{})});
    if (base.transcript_path.len > 0) try w.print(",\"transcript_path\":{f}", .{std.json.fmt(base.transcript_path, .{})});
    if (base.prompt_id.len > 0) try w.print(",\"prompt_id\":{f}", .{std.json.fmt(base.prompt_id, .{})});
    if (base.permission_mode.len > 0) try w.print(",\"permission_mode\":{f}", .{std.json.fmt(base.permission_mode, .{})});
    if (base.agent_id.len > 0) try w.print(",\"agent_id\":{f}", .{std.json.fmt(base.agent_id, .{})});
    if (base.agent_type.len > 0) try w.print(",\"agent_type\":{f}", .{std.json.fmt(base.agent_type, .{})});
}

/// hooks-permissions-09: per-event extensions layered on top of the tool-event
/// base shape. `tool_use_id` is documented on PreToolUse/PostToolUse/
/// PostToolUseFailure/PermissionRequest/PermissionDenied; `duration_ms` on
/// PostToolUse/PostToolUseFailure ("Tool execution time in milliseconds");
/// `reason` on PermissionDenied (and doubles, harmlessly, for any other tool
/// event a caller chooses to attach one to -- extra JSON keys are inert to a
/// hook that does not look for them).
pub const ToolEventExtra = struct {
    tool_use_id: []const u8 = "",
    reason: []const u8 = "",
    duration_ms: ?u64 = null,
};

/// Build the stdin JSON for a tool event. `tool_input_raw` is embedded as a JSON
/// value when it is itself valid JSON, otherwise as a JSON string.
///
/// Backward-compatible 5-arg form: emits only `tool_input` (no `tool_response`,
/// no base/extra fields).
/// Use `buildToolEventPayloadFull` to also embed the PostToolUse response and
/// the reference's base/per-event fields.
pub fn buildToolEventPayload(
    allocator: std.mem.Allocator,
    event_name: []const u8,
    tool_name: []const u8,
    tool_input_raw: []const u8,
    cwd: []const u8,
) ![]u8 {
    return buildToolEventPayloadFull(allocator, event_name, tool_name, tool_input_raw, cwd, null, true, .{}, .{});
}

/// Build the stdin JSON for a tool event, optionally embedding the tool response.
/// When `tool_response` is non-null (PostToolUse / PostToolUseFailure), it is
/// embedded as `"tool_response"` - as a nested JSON value when it is itself valid
/// JSON, otherwise as a JSON string (same raw-vs-string rule as `tool_input`).
/// For PostToolUseFailure the response doubles as the `"error"` field and
/// `"is_interrupt"`/`"is_timeout"` flags are emitted (`success == false` implies
/// the call failed; interrupt/timeout are not separately tracked here so both
/// default to false).
///
/// `base` (hooks-permissions-09) carries the reference's always-present
/// session_id/transcript_path/permission_mode/agent_id/prompt_id fields; `extra`
/// carries the tool-event-specific tool_use_id/reason/duration_ms. Both are
/// emitted only when non-empty/non-null so a caller with nothing to report
/// (e.g. a test building a bare payload) produces the same JSON shape as before
/// this field set was added.
pub fn buildToolEventPayloadFull(
    allocator: std.mem.Allocator,
    event_name: []const u8,
    tool_name: []const u8,
    tool_input_raw: []const u8,
    cwd: []const u8,
    tool_response: ?[]const u8,
    success: bool,
    base: HookBaseFields,
    extra: ToolEventExtra,
) ![]u8 {
    var builder = sb.StringBuilder.init(allocator);
    defer builder.deinit();
    const w = builder.writer();

    try w.print("{{\"hook_event_name\":{f},\"tool_name\":{f},\"cwd\":{f},\"tool_input\":", .{
        std.json.fmt(event_name, .{}),
        std.json.fmt(tool_name, .{}),
        std.json.fmt(cwd, .{}),
    });
    try writeToolInput(allocator, w, tool_input_raw);

    const is_post = std.mem.eql(u8, event_name, "PostToolUse");
    const is_failure = std.mem.eql(u8, event_name, "PostToolUseFailure");
    if (tool_response) |resp| {
        if (is_post or is_failure) {
            try w.writeAll(",\"tool_response\":");
            if (isValidJson(allocator, resp)) {
                try w.writeAll(resp);
            } else {
                try w.print("{f}", .{std.json.fmt(resp, .{})});
            }
        }
        if (is_failure) {
            // PostToolUseFailure mirrors the reference: the tool response text is
            // the `error`, plus boolean interrupt/timeout flags. The runtime only
            // tracks a coarse success bit, so interrupt/timeout default to false.
            try w.print(",\"error\":{f},\"is_interrupt\":false,\"is_timeout\":false", .{std.json.fmt(resp, .{})});
        }
    }
    _ = success;

    try writeBaseFields(w, base);
    if (extra.tool_use_id.len > 0) try w.print(",\"tool_use_id\":{f}", .{std.json.fmt(extra.tool_use_id, .{})});
    if (extra.reason.len > 0) try w.print(",\"reason\":{f}", .{std.json.fmt(extra.reason, .{})});
    if (extra.duration_ms) |d| try w.print(",\"duration_ms\":{d}", .{d});

    try w.writeAll("}");
    return allocator.dupe(u8, builder.items());
}

/// Discriminating + context fields for a non-tool lifecycle event. Only the
/// fields relevant to a given event are emitted by `buildLifecycleEventPayload`;
/// the rest stay null. All strings borrow from the caller.
pub const LifecycleFields = struct {
    source: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    message: ?[]const u8 = null,
    title: ?[]const u8 = null,
    trigger: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    // TaskCreated / TaskCompleted carry the task identity so a hook can inspect
    // the task it is gating (swarm-tasks-15). Emitted as `task_id`/`task_subject`.
    task_id: ?[]const u8 = null,
    task_subject: ?[]const u8 = null,
    // hooks-permissions-10: Notification's required, separate category field
    // (reference `xoe` schema: `{hook_event_name:"Notification", message,
    // title?, notification_type}`). Distinct from the free-text `message` --
    // this is what a `"matcher":"idle"`-style Notification hook actually
    // matches against.
    notification_type: ?[]const u8 = null,
    // hooks-permissions-03: the remaining lifecycle events' discriminating
    // fields, verified against the reference's zod schemas (cc_strings.txt
    // offsets ~13291777-13292436). `source` is shared with SessionStart's
    // field of the same JSON name (ConfigChange's `source` enum --
    // user_settings/project_settings/local_settings/policy_settings/skills --
    // is a different value space, but the same wire key). `file_path` is
    // shared by ConfigChange (optional), InstructionsLoaded, and FileChanged.
    file_path: ?[]const u8 = null,
    // InstructionsLoaded: `memory_type` (User/Project/Local/Managed),
    // `load_reason` (session_start/nested_traversal/path_glob_match/include/
    // compact).
    memory_type: ?[]const u8 = null,
    load_reason: ?[]const u8 = null,
    // CwdChanged: `old_cwd`/`new_cwd`.
    old_cwd: ?[]const u8 = null,
    new_cwd: ?[]const u8 = null,
    // UserPromptExpansion: "hooks receive `expansion_type`, `command_name`,
    // `command_args`, `command_source`, and the `prompt` string. The
    // `expansion_type` field is `slash_command` for skill and custom
    // commands, or `mcp_prompt` for MCP server prompts." `prompt` reuses the
    // shared carrier above (it is the same JSON key UserPromptSubmit emits);
    // `command_source` is deliberately absent rather than guessed -- zcode's
    // resolver does not report which registry a `/name` came from, and a
    // fabricated value is worse than an omitted optional field.
    expansion_type: ?[]const u8 = null,
    command_name: ?[]const u8 = null,
    command_args: ?[]const u8 = null,
    // FileChanged: `event` (change/add/unlink). Named `change_event` on the
    // Zig side since `event` collides with nothing but reads oddly as a bare
    // field name next to the struct's own semantics; emitted under the
    // reference's literal `"event"` JSON key.
    change_event: ?[]const u8 = null,
    // TeammateIdle: `teammate_name` (required), `team_name` (reference marks
    // `@deprecated` but still documents it; zcode has a single implicit team
    // per session so this is carried for wire-compat only).
    teammate_name: ?[]const u8 = null,
    team_name: ?[]const u8 = null,
    // WorktreeCreate: `name` (the worktree's logical name, not its path --
    // emitted under the reference's literal `"name"` JSON key, so the Zig
    // field is `worktree_name` to avoid shadowing anything struct-wide).
    worktree_name: ?[]const u8 = null,
    // WorktreeRemove: `worktree_path`.
    worktree_path: ?[]const u8 = null,
    // hooks-permissions-02 (corrected semantics): StopFailure fires INSTEAD
    // OF Stop when the model/API call itself errored ending the turn
    // (reference bundle: "Fires instead of Stop when an API error (rate
    // limit, auth failure, etc.) ended the turn"), not when a Stop hook's own
    // execution fails as originally guessed -- see agent_runtime.zig's
    // `fireStopFailureHook` doc comment for the full correction. `error` is
    // required; `error_details`/`last_assistant_message` are optional.
    // `error` needs `@""`-escaping: it is a Zig keyword as a bare identifier.
    @"error": ?[]const u8 = null,
    error_details: ?[]const u8 = null,
    last_assistant_message: ?[]const u8 = null,
    /// Stop / SubagentStop: "`stop_hook_active` is `true` when Claude Code is
    /// already continuing as a result of a Stop hook. Use it to prevent Claude
    /// Code from running indefinitely." It is a JSON boolean, not a string,
    /// for the same reason `final` is (see `message_final`): the documented
    /// guard is `if .stop_hook_active`, and a hook testing the string
    /// `"false"` for truthiness would refuse to run on every first stop.
    ///
    /// Optional-typed so only the two events that document it emit the key;
    /// their payload builder arms set it unconditionally (`false` included),
    /// because a hook has to be able to tell "this is the first stop" from
    /// "this CLI does not send the field".
    stop_hook_active: ?bool = null,
    /// SubagentStop: "`agent_transcript_path` is the subagent's own
    /// transcript stored in a nested `subagents/` folder", as opposed to
    /// `transcript_path`, which on this event is the MAIN session's. Only
    /// SubagentStop has two transcripts to name, so only SubagentStop emits
    /// it.
    agent_transcript_path: ?[]const u8 = null,
    /// MessageDisplay's three batch fields. Documented as:
    ///
    ///   * `index` -- "Zero-based index of this batch within the message";
    ///   * `final` -- "`true` on the message's last batch. Each message has
    ///     exactly one final batch";
    ///   * `delta` -- "The newly completed lines since the prior batch ... In
    ///     Agent SDK and `claude -p` runs, the single call carries the entire
    ///     message".
    ///
    /// `index`/`final` are the only lifecycle fields that are NOT strings:
    /// `final` has to be the JSON literal `true`, because the documented
    /// end-of-message test is `final`, not a non-empty delta, and a hook
    /// doing `if .final` on the string `"true"` would also fire on `"false"`.
    /// They are optional-typed so the field set stays "emitted only when the
    /// caller set it", like every other field here.
    ///
    /// `delta` is separate from `message` on purpose: `message` is
    /// Notification's free-text body, and a MessageDisplay hook reads
    /// `.delta`.
    message_index: ?u32 = null,
    message_final: ?bool = null,
    message_delta: ?[]const u8 = null,
    /// MessageDisplay's `message_id`: "UUID of the assistant message being
    /// displayed. Stable across every batch of the same message. This is not
    /// the API `msg_…` id". Emitted under the reference's literal
    /// `"message_id"` key.
    ///
    /// The documented `turn_id` has no honest zcode source and is
    /// deliberately absent rather than fabricated: zcode's per-turn identity
    /// is `prompt_id`, which is already on the payload as a common field and
    /// is not a UUID.
    message_id: ?[]const u8 = null,
    /// Elicitation / ElicitationResult. Both events' documented input is the
    /// common fields plus `mcp_server_name` -- which is also the matcher
    /// target ("The matcher field matches against the MCP server name") --
    /// and then, per event:
    ///
    ///   * Elicitation: `message`, and optional `mode`, `url`,
    ///     `elicitation_id`, `requested_schema`. `message` reuses the shared
    ///     carrier above, since it is the same JSON key.
    ///   * ElicitationResult: `action`, and optional `mode`,
    ///     `elicitation_id`, `content`.
    ///
    /// `requested_schema` and `content` are JSON objects, so they are
    /// embedded as nested values rather than strings -- the documented hook
    /// scripts read them with `jq '.requested_schema.properties | keys'` and
    /// `jq '.content.username'`, which a JSON-stringified object would break.
    mcp_server_name: ?[]const u8 = null,
    elicitation_mode: ?[]const u8 = null,
    elicitation_url: ?[]const u8 = null,
    elicitation_id: ?[]const u8 = null,
    requested_schema_json: ?[]const u8 = null,
    elicitation_action: ?[]const u8 = null,
    elicitation_content_json: ?[]const u8 = null,
    /// PostCompact's second documented field: "PostCompact hooks receive
    /// `trigger` and `compact_summary`. The `compact_summary` field contains
    /// the conversation summary generated by the compact operation."
    ///
    /// `trigger` reuses the shared carrier above (PreCompact emits the same
    /// JSON key with the same two values). This one is PostCompact-only, and
    /// its firing site sets it even when the summary came back empty: the
    /// documented payload always carries the key, and a hook that logs the
    /// summary has to be able to tell "no summary" from "no such field".
    compact_summary: ?[]const u8 = null,
};

/// Build the stdin JSON for a non-tool lifecycle event (SessionStart,
/// UserPromptSubmit, Stop, SessionEnd, PreCompact, Notification, ...). Always
/// includes `hook_event_name` and `cwd`; emits only the `fields` that are set,
/// plus the reference's always-present `base` fields (hooks-permissions-09;
/// see `HookBaseFields`), also emitted only when non-empty. String values are
/// JSON-escaped via `std.json.fmt`, matching the tool builder.
///
/// Backward-compatible 4-arg call sites (every pre-existing caller/test) keep
/// compiling unchanged by passing `.{}` for `base` -- see the 4-arg forwarding
/// note is unnecessary here since Zig requires the argument explicitly; test
/// call sites were updated alongside this signature change.
pub fn buildLifecycleEventPayload(
    allocator: std.mem.Allocator,
    event_name: []const u8,
    cwd: []const u8,
    fields: LifecycleFields,
    base: HookBaseFields,
) ![]u8 {
    var builder = sb.StringBuilder.init(allocator);
    defer builder.deinit();
    const w = builder.writer();

    try w.print("{{\"hook_event_name\":{f},\"cwd\":{f}", .{
        std.json.fmt(event_name, .{}),
        std.json.fmt(cwd, .{}),
    });
    if (fields.source) |v| try w.print(",\"source\":{f}", .{std.json.fmt(v, .{})});
    if (fields.prompt) |v| try w.print(",\"prompt\":{f}", .{std.json.fmt(v, .{})});
    if (fields.message) |v| try w.print(",\"message\":{f}", .{std.json.fmt(v, .{})});
    if (fields.title) |v| try w.print(",\"title\":{f}", .{std.json.fmt(v, .{})});
    if (fields.trigger) |v| try w.print(",\"trigger\":{f}", .{std.json.fmt(v, .{})});
    if (fields.reason) |v| try w.print(",\"reason\":{f}", .{std.json.fmt(v, .{})});
    if (fields.compact_summary) |v| try w.print(",\"compact_summary\":{f}", .{std.json.fmt(v, .{})});
    if (fields.task_id) |v| try w.print(",\"task_id\":{f}", .{std.json.fmt(v, .{})});
    if (fields.task_subject) |v| try w.print(",\"task_subject\":{f}", .{std.json.fmt(v, .{})});
    if (fields.notification_type) |v| try w.print(",\"notification_type\":{f}", .{std.json.fmt(v, .{})});
    // hooks-permissions-03 / hooks-permissions-02 (corrected): the remaining
    // lifecycle events' fields (see `LifecycleFields`'s doc comment for the
    // reference schema each maps to).
    if (fields.file_path) |v| try w.print(",\"file_path\":{f}", .{std.json.fmt(v, .{})});
    if (fields.memory_type) |v| try w.print(",\"memory_type\":{f}", .{std.json.fmt(v, .{})});
    if (fields.load_reason) |v| try w.print(",\"load_reason\":{f}", .{std.json.fmt(v, .{})});
    if (fields.old_cwd) |v| try w.print(",\"old_cwd\":{f}", .{std.json.fmt(v, .{})});
    if (fields.new_cwd) |v| try w.print(",\"new_cwd\":{f}", .{std.json.fmt(v, .{})});
    if (fields.expansion_type) |v| try w.print(",\"expansion_type\":{f}", .{std.json.fmt(v, .{})});
    if (fields.command_name) |v| try w.print(",\"command_name\":{f}", .{std.json.fmt(v, .{})});
    if (fields.command_args) |v| try w.print(",\"command_args\":{f}", .{std.json.fmt(v, .{})});
    if (fields.change_event) |v| try w.print(",\"event\":{f}", .{std.json.fmt(v, .{})});
    if (fields.teammate_name) |v| try w.print(",\"teammate_name\":{f}", .{std.json.fmt(v, .{})});
    if (fields.team_name) |v| try w.print(",\"team_name\":{f}", .{std.json.fmt(v, .{})});
    if (fields.worktree_name) |v| try w.print(",\"name\":{f}", .{std.json.fmt(v, .{})});
    if (fields.worktree_path) |v| try w.print(",\"worktree_path\":{f}", .{std.json.fmt(v, .{})});
    if (fields.@"error") |v| try w.print(",\"error\":{f}", .{std.json.fmt(v, .{})});
    if (fields.error_details) |v| try w.print(",\"error_details\":{f}", .{std.json.fmt(v, .{})});
    if (fields.last_assistant_message) |v| try w.print(",\"last_assistant_message\":{f}", .{std.json.fmt(v, .{})});
    // Stop / SubagentStop. `stop_hook_active` is a JSON boolean -- see
    // `LifecycleFields`.
    if (fields.stop_hook_active) |v| try w.print(",\"stop_hook_active\":{s}", .{if (v) "true" else "false"});
    if (fields.agent_transcript_path) |v| try w.print(",\"agent_transcript_path\":{f}", .{std.json.fmt(v, .{})});
    // MessageDisplay. `index`/`final` are emitted as JSON number/boolean, not
    // as strings -- see `LifecycleFields`'s doc comment.
    if (fields.message_id) |v| try w.print(",\"message_id\":{f}", .{std.json.fmt(v, .{})});
    if (fields.message_index) |v| try w.print(",\"index\":{d}", .{v});
    if (fields.message_final) |v| try w.print(",\"final\":{s}", .{if (v) "true" else "false"});
    if (fields.message_delta) |v| try w.print(",\"delta\":{f}", .{std.json.fmt(v, .{})});
    // Elicitation / ElicitationResult. `requested_schema` and `content` are
    // nested JSON objects (see `LifecycleFields`), embedded raw when they
    // parse as JSON and otherwise as a string, the same rule the tool
    // builder applies to `tool_input`.
    if (fields.mcp_server_name) |v| try w.print(",\"mcp_server_name\":{f}", .{std.json.fmt(v, .{})});
    if (fields.elicitation_mode) |v| try w.print(",\"mode\":{f}", .{std.json.fmt(v, .{})});
    if (fields.elicitation_url) |v| try w.print(",\"url\":{f}", .{std.json.fmt(v, .{})});
    if (fields.elicitation_id) |v| try w.print(",\"elicitation_id\":{f}", .{std.json.fmt(v, .{})});
    if (fields.elicitation_action) |v| try w.print(",\"action\":{f}", .{std.json.fmt(v, .{})});
    if (fields.requested_schema_json) |v| {
        try w.writeAll(",\"requested_schema\":");
        try writeRawJsonOrString(allocator, w, v);
    }
    if (fields.elicitation_content_json) |v| {
        try w.writeAll(",\"content\":");
        try writeRawJsonOrString(allocator, w, v);
    }
    try writeBaseFields(w, base);
    try w.writeAll("}");
    return allocator.dupe(u8, builder.items());
}

/// hooks-permissions-04: build the stdin JSON for `PostToolBatch`. Unlike
/// every other tool-shaped event, PostToolBatch has no single tool_name/
/// tool_input pair -- its payload is `tool_calls: [{tool_name, tool_input,
/// tool_use_id, tool_response?}, ...]` for the whole batch (reference `Moe`/
/// `Ioe` schemas). `tool_calls_json` is a pre-built, already-valid JSON array
/// literal (the caller assembles each element; this function only embeds it
/// verbatim, matching the tool builder's "raw JSON in, raw JSON out"
/// convention for structured sub-values) -- an empty array `"[]"` is passed
/// when the round had no tool calls (never actually reached by the one real
/// call site, which only fires after at least one call resolved).
pub fn buildPostToolBatchPayload(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    tool_calls_json: []const u8,
    base: HookBaseFields,
) ![]u8 {
    var builder = sb.StringBuilder.init(allocator);
    defer builder.deinit();
    const w = builder.writer();

    try w.print("{{\"hook_event_name\":\"PostToolBatch\",\"cwd\":{f},\"tool_calls\":", .{std.json.fmt(cwd, .{})});
    if (tool_calls_json.len > 0 and isValidJson(allocator, tool_calls_json)) {
        try w.writeAll(tool_calls_json);
    } else {
        try w.writeAll("[]");
    }
    try writeBaseFields(w, base);
    try w.writeAll("}");
    return allocator.dupe(u8, builder.items());
}

/// Write the `tool_input` value of a tool event's stdin payload.
///
/// The hooks contract documents `tool_input` as the tool's input **object**, so
/// a hook script can read `.tool_input.command` / `.tool_input.file_path`.
/// zcode, though, carries tool arguments internally as the flattened
/// `key=value;key=value` blob described in `core/parse_helpers`'s "Flattened
/// tool-arg encoding" note, and this function used to emit that blob verbatim
/// as a JSON *string* -- so every documented `.tool_input.<field>` expression
/// in every hook script evaluated to `null`, which is the quiet kind of
/// incompatibility that makes a hook look like it ran and did nothing.
///
/// The blob is therefore rebuilt into an object here, walking it with
/// `tools/arg_parse.PairIterator` -- the one decoder for the encoding, never a
/// second copy of its scanner. Three cases:
///
///   * already valid JSON (an object from a caller that kept it, or `{}`)
///     -> embedded verbatim, as before;
///   * at least one `key=value` pair decoded -> that object;
///   * nothing pair-shaped (a bare `"ls -la"`, or an empty blob)
///     -> a JSON string, as before, because there is no object to be had and
///     inventing `{}` would hide the argument text from the hook entirely.
fn writeToolInput(allocator: std.mem.Allocator, w: *std.Io.Writer, tool_input_raw: []const u8) !void {
    if (isValidJson(allocator, tool_input_raw)) {
        try w.writeAll(tool_input_raw);
        return;
    }
    if (try flatArgsToJsonObject(allocator, tool_input_raw)) |obj| {
        defer allocator.free(obj);
        try w.writeAll(obj);
        return;
    }
    try w.print("{f}", .{std.json.fmt(tool_input_raw, .{})});
}

/// The `tool_input` **object** a tool event's stdin payload carries, as JSON
/// object text, or null when the raw blob yields no object at all (a bare
/// `"ls -la"`, an empty blob, or a non-object JSON value -- the cases
/// `writeToolInput` emits as a JSON string / verbatim scalar).
///
/// Same decoding rule as `writeToolInput`, through the same
/// `flatArgsToJsonObject`, so there is one answer to "what fields does a hook
/// see under `tool_input`?". A caller that needs those fields individually --
/// `hook_exec_mcp_tool`, resolving the documented `${tool_input.file_path}`
/// substitution -- must agree with what a command hook reads from stdin, and
/// agrees by construction if it comes through here. Caller owns the result.
pub fn toolInputObject(allocator: std.mem.Allocator, tool_input_raw: []const u8) !?[]u8 {
    const trimmed = std.mem.trim(u8, tool_input_raw, " \t\r\n");
    if (trimmed.len > 0) {
        if (@import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{})) |parsed| {
            var p = parsed;
            defer p.deinit();
            // Valid JSON: the object is the answer, and a non-object scalar is
            // the "no object to be had" case `writeToolInput` emits verbatim.
            return if (p.value == .object) try allocator.dupe(u8, trimmed) else null;
        } else |_| {}
    }
    return flatArgsToJsonObject(allocator, tool_input_raw);
}

/// Rebuild a flattened tool-arg blob as a JSON object, or null when the blob
/// holds no `key=value` pair at all. Caller owns the result.
///
/// The flattening is lossy about *types* -- every value reaches here as text --
/// so a value that spells a JSON object, array, number, `true`, `false` or
/// `null` is emitted as that JSON value and everything else as a string. That
/// restores the shape a schema-typed field had when the model sent it (a
/// `timeout` of `120` reads back as the number `120`, not `"120"`), at the cost
/// of a value whose text happened to spell a literal: a hook that needs the
/// exact bytes of a free-form field should read the string form with
/// `tostring`. A length-prefixed pair -- the lossless form, used for any value
/// the scanner could not carry -- is always a string, since the encoder only
/// reaches for it on free-form text.
fn flatArgsToJsonObject(allocator: std.mem.Allocator, args: []const u8) !?[]u8 {
    var builder = sb.StringBuilder.init(allocator);
    defer builder.deinit();
    const w = builder.writer();

    try w.writeByte('{');
    var count: usize = 0;
    var it = arg_parse.PairIterator.init(args);
    while (it.next()) |pair| {
        if (pair.key.len == 0) continue;
        if (count > 0) try w.writeByte(',');
        count += 1;
        try w.print("{f}:", .{std.json.fmt(pair.key, .{})});
        if (!pair.length_prefixed and isJsonValueLiteral(allocator, pair.value)) {
            try w.writeAll(std.mem.trim(u8, pair.value, " \t\r\n"));
        } else {
            try w.print("{f}", .{std.json.fmt(pair.value, .{})});
        }
    }
    try w.writeByte('}');

    if (count == 0) return null;
    return try allocator.dupe(u8, builder.items());
}

/// True when `bytes` spells a JSON value whose type the flattening would
/// otherwise have thrown away. A bare word (`touch made.txt`) is not one.
fn isJsonValueLiteral(allocator: std.mem.Allocator, bytes: []const u8) bool {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return false;
    switch (trimmed[0]) {
        '{', '[', '-', '0'...'9' => {},
        't', 'f', 'n' => {
            if (!std.mem.eql(u8, trimmed, "true") and
                !std.mem.eql(u8, trimmed, "false") and
                !std.mem.eql(u8, trimmed, "null")) return false;
        },
        // A `"quoted"` value already lost its quotes to `trimOuterQuotes`, and
        // re-encoding it as a string is exactly right, so do not re-parse it.
        else => return false,
    }
    return isValidJson(allocator, trimmed);
}

/// Emit `raw` as a nested JSON value when it parses as JSON, and as a JSON
/// string otherwise -- the same raw-vs-string rule `writeToolInput` applies to
/// `tool_input`, so a structured sub-value a hook script reads with `jq
/// '.content.username'` arrives as an object rather than a quoted blob.
fn writeRawJsonOrString(allocator: std.mem.Allocator, w: *std.Io.Writer, raw: []const u8) !void {
    if (isValidJson(allocator, raw)) {
        try w.writeAll(raw);
        return;
    }
    try w.print("{f}", .{std.json.fmt(raw, .{})});
}

/// hooks-permissions-04: made `pub` so `agent_runtime.zig`'s PostToolBatch
/// call site can apply the same "embed as object when it already parses as
/// JSON, else as a JSON string" rule used throughout this file (`tool_input`/
/// `tool_response`) when assembling each `tool_calls[]` element -- rather than
/// duplicating this exact check there.
pub fn isValidJson(allocator: std.mem.Allocator, bytes: []const u8) bool {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return false;
    var p = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return false;
    p.deinit();
    return true;
}

fn objGet(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn asString(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn asBool(v: ?std.json.Value) ?bool {
    const val = v orelse return null;
    return switch (val) {
        .bool => |b| b,
        else => null,
    };
}

/// Re-serialize a JSON value into an owned slice stashed in `result.owned` so it
/// outlives the parsed value. Returns the borrowed slice (or null on OOM).
fn captureRaw(result: *Result, allocator: std.mem.Allocator, v: std.json.Value) ?[]const u8 {
    const out = std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(v, .{})}) catch return null;
    result.owned.append(allocator, out) catch {
        allocator.free(out);
        return null;
    };
    return out;
}

/// Parse a hook's stdout. Empty/whitespace/invalid -> default Result. Reads both
/// the nested `hookSpecificOutput` object and the common top-level fields, and
/// honors the full sync contract (continue/stopReason/systemMessage/decision +
/// hookSpecificOutput.{permissionDecisionReason, updatedInput,
/// updatedToolOutput, updatedMCPToolOutput, initialUserMessage,
/// additionalContext, watchPaths, retry, decision}).
pub fn parseOutput(allocator: std.mem.Allocator, stdout_bytes: []const u8) Result {
    const trimmed = std.mem.trim(u8, stdout_bytes, " \t\r\n");
    if (trimmed.len == 0) return .{};
    const parsed = @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return .{};

    var result: Result = .{ .parsed = parsed, .allocator = allocator };
    var out: Output = .{};
    const root = parsed.value;

    out.decision = asString(objGet(root, "decision"));
    out.reason = asString(objGet(root, "reason"));
    out.continue_run = asBool(objGet(root, "continue"));
    out.suppress_output = asBool(objGet(root, "suppressOutput"));
    out.additional_context = asString(objGet(root, "additionalContext"));
    out.stop_reason = asString(objGet(root, "stopReason"));
    out.system_message = asString(objGet(root, "systemMessage"));

    if (objGet(root, "hookSpecificOutput")) |hso| {
        if (asString(objGet(hso, "additionalContext"))) |ac| out.additional_context = ac;
        if (asString(objGet(hso, "permissionDecision"))) |pd| {
            if (std.ascii.eqlIgnoreCase(pd, "allow")) out.permission_decision = .allow;
            if (std.ascii.eqlIgnoreCase(pd, "deny")) out.permission_decision = .deny;
            if (std.ascii.eqlIgnoreCase(pd, "ask")) out.permission_decision = .ask;
            // The fourth documented value. Read here so an unrecognised
            // `defer` can no longer arrive as `.none`, which is the one
            // reading that lets the call reach the permission engine and be
            // approved by a rule.
            if (std.ascii.eqlIgnoreCase(pd, "defer")) out.permission_decision = .deferred;
        }
        out.permission_decision_reason = asString(objGet(hso, "permissionDecisionReason"));
        out.retry = asBool(objGet(hso, "retry"));
        // Elicitation / ElicitationResult's answer. `content` is an object,
        // so it goes through the same re-serialization as `updatedInput`.
        out.action = asString(objGet(hso, "action"));
        if (objGet(hso, "content")) |v| {
            if (v == .object) out.content = captureRaw(&result, allocator, v);
        }
        // updatedInput / updatedMCPToolOutput are objects; the parsed value is
        // freed before the consumer rewrites tool args, so re-serialize them
        // into owned storage. watchPaths is captured raw; the dynamic watch
        // list it feeds is not wired up yet (see the field's doc comment --
        // matcher-named watching is live in `core/file_watcher.zig`).
        if (objGet(hso, "updatedInput")) |v| out.updated_input = captureRaw(&result, allocator, v);
        // `updatedToolOutput` / `updatedMCPToolOutput` are captured for ANY
        // JSON type, not just objects: "For an MCP tool, return a string or
        // an array of content blocks". `null` is excluded -- a key present
        // with a null value is a hook saying nothing, not a hook asking for
        // the tool result to become the four letters `null`.
        if (objGet(hso, "updatedToolOutput")) |v| {
            if (v != .null) out.updated_tool_output = captureRaw(&result, allocator, v);
        }
        if (objGet(hso, "updatedMCPToolOutput")) |v| {
            if (v != .null) out.updated_mcp_tool_output = captureRaw(&result, allocator, v);
        }
        out.initial_user_message = asString(objGet(hso, "initialUserMessage"));
        if (objGet(hso, "watchPaths")) |v| out.watch_paths = captureRaw(&result, allocator, v);
        // The PermissionRequest decision object. A non-object `decision` here
        // is not this spelling and is ignored rather than coerced.
        if (objGet(hso, "decision")) |dec| {
            if (dec == .object) {
                out.decision_behavior = asString(objGet(dec, "behavior"));
                out.decision_message = asString(objGet(dec, "message"));
                out.decision_interrupt = asBool(objGet(dec, "interrupt"));
                if (objGet(dec, "updatedInput")) |v| out.decision_updated_input = captureRaw(&result, allocator, v);
                // The permission update entries. A non-array value is not
                // this field and is dropped rather than handed on for the
                // applier to guess at.
                if (objGet(dec, "updatedPermissions")) |v| {
                    if (v == .array) out.decision_updated_permissions = captureRaw(&result, allocator, v);
                }
            }
        }
    }

    result.output = out;
    return result;
}

/// Task 12 (hooks-06): detect the first-line async sentinel a hook may print to
/// promote itself to background execution. A *synchronous* hook whose first
/// stdout line is `{"async":true,"asyncTimeout":N}` is transferred to the
/// background registry instead of being treated as a finished sync result
/// (reference: utils/hooks.ts:1117-1163). Returns the `asyncTimeout` (ms) when
/// the line declares `async:true`; null otherwise. `asyncTimeout` is optional in
/// the sentinel, so a bare `{"async":true}` returns 0 (use the per-type default
/// upstream). Only the FIRST line is inspected; everything after it is ignored.
pub fn detectAsyncFirstLine(line: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    // The sentinel is a flat JSON object. A non-object line is never a sentinel.
    if (trimmed[0] != '{') return null;
    // Bound the work: the sentinel is tiny.
    if (trimmed.len > 512) return null;

    // Require `"async": true`. Scanning the keys directly (rather than running a
    // full JSON parser that needs an allocator) keeps this allocation-free and
    // robust: the sentinel shape is fixed (utils/hooks.ts:1117-1163).
    if (!jsonBoolKeyIsTrue(trimmed, "async")) return null;

    // `asyncTimeout` is optional; absent -> 0 (caller applies the per-type
    // default). When present, read its non-negative integer value.
    return jsonUintKey(trimmed, "asyncTimeout") orelse 0;
}

/// True when `json` contains `"<key>": true` (whitespace-tolerant). A flat-object
/// scan, not a parser; adequate for the fixed async sentinel shape.
fn jsonBoolKeyIsTrue(json: []const u8, key: []const u8) bool {
    const v = jsonValueAfterKey(json, key) orelse return false;
    return std.mem.startsWith(u8, v, "true");
}

/// Parse the non-negative integer value of `"<key>": N` in a flat JSON object,
/// or null when the key is absent / not a non-negative integer.
fn jsonUintKey(json: []const u8, key: []const u8) ?u64 {
    const v = jsonValueAfterKey(json, key) orelse return null;
    var end: usize = 0;
    while (end < v.len and v[end] >= '0' and v[end] <= '9') : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseInt(u64, v[0..end], 10) catch null;
}

/// Return the slice of `json` starting at the value that follows `"<key>":`
/// (skipping the colon and any whitespace), or null when the key is not present.
fn jsonValueAfterKey(json: []const u8, key: []const u8) ?[]const u8 {
    var needle_buf: [64]u8 = undefined;
    if (key.len + 2 > needle_buf.len) return null;
    needle_buf[0] = '"';
    @memcpy(needle_buf[1 .. 1 + key.len], key);
    needle_buf[1 + key.len] = '"';
    const needle = needle_buf[0 .. key.len + 2];

    const at = std.mem.indexOf(u8, json, needle) orelse return null;
    var idx = at + needle.len;
    // Skip whitespace, then the colon, then whitespace again.
    while (idx < json.len and (json[idx] == ' ' or json[idx] == '\t')) : (idx += 1) {}
    if (idx >= json.len or json[idx] != ':') return null;
    idx += 1;
    while (idx < json.len and (json[idx] == ' ' or json[idx] == '\t')) : (idx += 1) {}
    if (idx >= json.len) return null;
    return json[idx..];
}

const testing = std.testing;

test "buildToolEventPayload embeds object input as raw json" {
    const p = try buildToolEventPayload(testing.allocator, "PreToolUse", "Bash", "{\"command\":\"ls\"}", "/repo");
    defer testing.allocator.free(p);
    // round-trips as valid JSON with the command nested as an object
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("Bash", parsed.value.object.get("tool_name").?.string);
    try testing.expectEqualStrings("ls", parsed.value.object.get("tool_input").?.object.get("command").?.string);
}

test "buildToolEventPayload embeds non-json input as a string" {
    const p = try buildToolEventPayload(testing.allocator, "PreToolUse", "Bash", "ls -la", "/repo");
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("ls -la", parsed.value.object.get("tool_input").?.string);
}

test "toolInputObject agrees with the tool_input a command hook reads from stdin" {
    const alloc = testing.allocator;

    // The flattened blob the dispatch layer carries -> the same object the
    // stdin payload shows under `tool_input`.
    const flat = (try toolInputObject(alloc, "file_path=/a/b.txt;content=ok")).?;
    defer alloc.free(flat);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, flat, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/a/b.txt", parsed.value.object.get("file_path").?.string);
    try testing.expectEqualStrings("ok", parsed.value.object.get("content").?.string);

    // Already-JSON input comes back as itself.
    const json = (try toolInputObject(alloc, "{\"a\":1}")).?;
    defer alloc.free(json);
    try testing.expectEqualStrings("{\"a\":1}", json);

    // No object to be had: a bare non-pair blob, an empty blob, and a valid
    // JSON scalar are each the "null" case -- the same inputs `writeToolInput`
    // emits as a JSON string / verbatim scalar rather than an object.
    try testing.expect((try toolInputObject(alloc, "ls -la")) == null);
    try testing.expect((try toolInputObject(alloc, "")) == null);
    try testing.expect((try toolInputObject(alloc, "42")) == null);
}

test "buildToolEventPayloadFull PostToolUse embeds json tool_response as object" {
    const p = try buildToolEventPayloadFull(
        testing.allocator,
        "PostToolUse",
        "Write",
        "{\"file_path\":\"/a\"}",
        "/repo",
        "{\"success\":true,\"bytes\":42}",
        true,
        .{},
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("PostToolUse", parsed.value.object.get("hook_event_name").?.string);
    const resp = parsed.value.object.get("tool_response").?;
    try testing.expectEqual(true, resp.object.get("success").?.bool);
    try testing.expectEqual(@as(i64, 42), resp.object.get("bytes").?.integer);
    // tool_input survives alongside tool_response.
    try testing.expectEqualStrings("/a", parsed.value.object.get("tool_input").?.object.get("file_path").?.string);
}

test "buildToolEventPayloadFull PostToolUse embeds plain-string tool_response as a string" {
    const p = try buildToolEventPayloadFull(
        testing.allocator,
        "PostToolUse",
        "Bash",
        "ls -la",
        "/repo",
        "drwxr-xr-x  total 0",
        true,
        .{},
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("drwxr-xr-x  total 0", parsed.value.object.get("tool_response").?.string);
}

test "buildToolEventPayloadFull PostToolUseFailure embeds error and interrupt flags" {
    const p = try buildToolEventPayloadFull(
        testing.allocator,
        "PostToolUseFailure",
        "Bash",
        "false",
        "/repo",
        "command failed",
        false,
        .{},
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("PostToolUseFailure", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("command failed", parsed.value.object.get("tool_response").?.string);
    try testing.expectEqualStrings("command failed", parsed.value.object.get("error").?.string);
    try testing.expectEqual(false, parsed.value.object.get("is_interrupt").?.bool);
    try testing.expectEqual(false, parsed.value.object.get("is_timeout").?.bool);
}

test "buildToolEventPayloadFull PreToolUse with null response omits tool_response" {
    const p = try buildToolEventPayloadFull(
        testing.allocator,
        "PreToolUse",
        "Bash",
        "ls",
        "/repo",
        null,
        true,
        .{},
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("tool_response") == null);
    try testing.expect(parsed.value.object.get("error") == null);
}

test "buildToolEventPayload 5-arg form still omits tool_response" {
    // Backward-compat: the legacy 5-arg builder never emits a response field,
    // even for PostToolUse.
    const p = try buildToolEventPayload(testing.allocator, "PostToolUse", "Bash", "ls", "/repo");
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("tool_response") == null);
}

test "buildLifecycleEventPayload SessionStart includes source not tool_name" {
    const p = try buildLifecycleEventPayload(testing.allocator, "SessionStart", "/repo", .{ .source = "startup" }, .{});
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("SessionStart", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("startup", parsed.value.object.get("source").?.string);
    try testing.expectEqualStrings("/repo", parsed.value.object.get("cwd").?.string);
    // Fields not set for this event are absent (no tool_name, no prompt).
    try testing.expect(parsed.value.object.get("tool_name") == null);
    try testing.expect(parsed.value.object.get("prompt") == null);
}

test "hooks-permissions-09: buildToolEventPayloadFull emits base fields and tool_use_id/duration_ms when set" {
    const p = try buildToolEventPayloadFull(
        testing.allocator,
        "PostToolUse",
        "Bash",
        "{\"command\":\"ls\"}",
        "/repo",
        "ok",
        true,
        .{ .session_id = "sess-1", .transcript_path = "/repo/.zcode/sessions/sess-1.jsonl", .permission_mode = "acceptEdits", .agent_id = "agent-2", .prompt_id = "prompt-3" },
        .{ .tool_use_id = "tu-1", .duration_ms = 42 },
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("sess-1", parsed.value.object.get("session_id").?.string);
    try testing.expectEqualStrings("/repo/.zcode/sessions/sess-1.jsonl", parsed.value.object.get("transcript_path").?.string);
    try testing.expectEqualStrings("acceptEdits", parsed.value.object.get("permission_mode").?.string);
    try testing.expectEqualStrings("agent-2", parsed.value.object.get("agent_id").?.string);
    try testing.expectEqualStrings("prompt-3", parsed.value.object.get("prompt_id").?.string);
    try testing.expectEqualStrings("tu-1", parsed.value.object.get("tool_use_id").?.string);
    try testing.expectEqual(@as(i64, 42), parsed.value.object.get("duration_ms").?.integer);
}

test "hooks-permissions-09: empty base/extra fields are omitted, not emitted blank" {
    const p = try buildToolEventPayloadFull(testing.allocator, "PreToolUse", "Bash", "ls", "/repo", null, true, .{}, .{});
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("session_id") == null);
    try testing.expect(parsed.value.object.get("transcript_path") == null);
    try testing.expect(parsed.value.object.get("permission_mode") == null);
    try testing.expect(parsed.value.object.get("agent_id") == null);
    try testing.expect(parsed.value.object.get("prompt_id") == null);
    try testing.expect(parsed.value.object.get("tool_use_id") == null);
    try testing.expect(parsed.value.object.get("reason") == null);
    try testing.expect(parsed.value.object.get("duration_ms") == null);
}

test "hooks-permissions-09: buildLifecycleEventPayload emits base fields alongside lifecycle fields" {
    const p = try buildLifecycleEventPayload(
        testing.allocator,
        "UserPromptSubmit",
        "/repo",
        .{ .prompt = "do the thing" },
        .{ .session_id = "sess-9", .permission_mode = "plan" },
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("do the thing", parsed.value.object.get("prompt").?.string);
    try testing.expectEqualStrings("sess-9", parsed.value.object.get("session_id").?.string);
    try testing.expectEqualStrings("plan", parsed.value.object.get("permission_mode").?.string);
}

test "buildLifecycleEventPayload emits agent_type, and omits it when empty" {
    const with = try buildLifecycleEventPayload(
        testing.allocator,
        "SubagentStart",
        "/repo",
        .{},
        .{ .agent_id = "agent_1f", .agent_type = "security-reviewer" },
    );
    defer testing.allocator.free(with);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, with, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("SubagentStart", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("agent_1f", parsed.value.object.get("agent_id").?.string);
    try testing.expectEqualStrings("security-reviewer", parsed.value.object.get("agent_type").?.string);

    // No agent active: the key is absent, not blank, so a hook script's
    // `.agent_type // empty` idiom still sees an absent key.
    const without = try buildLifecycleEventPayload(
        testing.allocator,
        "SubagentStart",
        "/repo",
        .{},
        .{ .agent_id = "agent_1f" },
    );
    defer testing.allocator.free(without);
    var parsed2 = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, without, .{});
    defer parsed2.deinit();
    try testing.expect(parsed2.value.object.get("agent_type") == null);
}

test "hooks-permissions-10: buildLifecycleEventPayload emits notification_type" {
    const p = try buildLifecycleEventPayload(
        testing.allocator,
        "Notification",
        "/repo",
        .{ .message = "idle for a while", .notification_type = "idle" },
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("idle for a while", parsed.value.object.get("message").?.string);
    try testing.expectEqualStrings("idle", parsed.value.object.get("notification_type").?.string);
}

test "hooks-permissions-04: buildPostToolBatchPayload embeds the tool_calls array and base fields" {
    const p = try buildPostToolBatchPayload(
        testing.allocator,
        "/repo",
        "[{\"tool_name\":\"Read\",\"tool_input\":{\"path\":\"a.txt\"},\"tool_use_id\":\"\"},{\"tool_name\":\"Glob\",\"tool_input\":{\"pattern\":\"*.zig\"},\"tool_use_id\":\"\"}]",
        .{ .session_id = "sess-batch" },
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("PostToolBatch", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("/repo", parsed.value.object.get("cwd").?.string);
    try testing.expectEqualStrings("sess-batch", parsed.value.object.get("session_id").?.string);
    const calls = parsed.value.object.get("tool_calls").?.array;
    try testing.expectEqual(@as(usize, 2), calls.items.len);
    try testing.expectEqualStrings("Read", calls.items[0].object.get("tool_name").?.string);
    try testing.expectEqualStrings("Glob", calls.items[1].object.get("tool_name").?.string);
}

test "hooks-permissions-04: buildPostToolBatchPayload falls back to an empty array for invalid input" {
    const p = try buildPostToolBatchPayload(testing.allocator, "/repo", "not valid json", .{});
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.value.object.get("tool_calls").?.array.items.len);
}

test "buildLifecycleEventPayload UserPromptSubmit emits prompt only" {
    const p = try buildLifecycleEventPayload(testing.allocator, "UserPromptSubmit", "/repo", .{ .prompt = "do the thing" }, .{});
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("UserPromptSubmit", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("do the thing", parsed.value.object.get("prompt").?.string);
    try testing.expect(parsed.value.object.get("source") == null);
}

test "parseOutput tolerates empty and invalid" {
    var r1 = parseOutput(testing.allocator, "");
    defer r1.deinit();
    try testing.expectEqual(PermissionDecision.none, r1.output.permission_decision);

    var r2 = parseOutput(testing.allocator, "not json{");
    defer r2.deinit();
    try testing.expectEqual(PermissionDecision.none, r2.output.permission_decision);
    try testing.expect(r2.output.additional_context == null);
}

test "parseOutput reads hookSpecificOutput permissionDecision and context" {
    const json =
        \\{"hookSpecificOutput":{"permissionDecision":"deny","additionalContext":"blocked by policy"}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqual(PermissionDecision.deny, r.output.permission_decision);
    try testing.expectEqualStrings("blocked by policy", r.output.additional_context.?);
}

test "parseOutput reads top-level decision/continue" {
    const json =
        \\{"decision":"block","reason":"stop here","continue":false}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("block", r.output.decision.?);
    try testing.expectEqualStrings("stop here", r.output.reason.?);
    try testing.expectEqual(@as(?bool, false), r.output.continue_run);
}

test "parseOutput reads stopReason and systemMessage" {
    const json =
        \\{"continue":false,"stopReason":"halt now","systemMessage":"hook says hi","suppressOutput":true}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqual(@as(?bool, false), r.output.continue_run);
    try testing.expectEqualStrings("halt now", r.output.stop_reason.?);
    try testing.expectEqualStrings("hook says hi", r.output.system_message.?);
    try testing.expectEqual(@as(?bool, true), r.output.suppress_output);
}

test "bench-r17: parseOutput reads hookSpecificOutput updatedToolOutput" {
    // The docs' own worked example for PostToolUse decision control.
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"a note","updatedToolOutput":{"stdout":"[redacted]","stderr":"","interrupted":false,"isImage":false}}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("a note", r.output.additional_context.?);
    try testing.expect(r.output.updated_tool_output != null);
    try testing.expect(std.mem.indexOf(u8, r.output.updated_tool_output.?, "[redacted]") != null);
    // The MCP-only spelling is a separate carrier, not an alias.
    try testing.expect(r.output.updated_mcp_tool_output == null);
}

test "bench-r17: parseOutput reads a string and an array updatedToolOutput" {
    // "For an MCP tool, return a string or an array of content blocks".
    var r1 = parseOutput(testing.allocator,
        \\{"hookSpecificOutput":{"updatedMCPToolOutput":"[redacted]"}}
    );
    defer r1.deinit();
    try testing.expect(r1.output.updated_mcp_tool_output != null);

    var r2 = parseOutput(testing.allocator,
        \\{"hookSpecificOutput":{"updatedToolOutput":[{"type":"text","text":"[redacted]"}]}}
    );
    defer r2.deinit();
    try testing.expect(r2.output.updated_tool_output != null);

    // An explicit null is a hook saying nothing, not a hook asking for the
    // four letters `null` to become the tool result.
    var r3 = parseOutput(testing.allocator,
        \\{"hookSpecificOutput":{"updatedToolOutput":null}}
    );
    defer r3.deinit();
    try testing.expect(r3.output.updated_tool_output == null);
}

test "bench-r17: parseOutput reads hookSpecificOutput initialUserMessage" {
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"SessionStart","initialUserMessage":"review the open PRs"}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("review the open PRs", r.output.initial_user_message.?);
    // It is not `additionalContext`: the two do different things and sharing
    // a carrier would make a turn out of context, or context out of a turn.
    try testing.expect(r.output.additional_context == null);

    // A non-string value is not this field.
    var r2 = parseOutput(testing.allocator,
        \\{"hookSpecificOutput":{"initialUserMessage":{"text":"nope"}}}
    );
    defer r2.deinit();
    try testing.expect(r2.output.initial_user_message == null);
}

test "parseOutput reads hookSpecificOutput permissionDecisionReason and retry" {
    const json =
        \\{"hookSpecificOutput":{"permissionDecision":"ask","permissionDecisionReason":"needs review","retry":true}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqual(PermissionDecision.ask, r.output.permission_decision);
    try testing.expectEqualStrings("needs review", r.output.permission_decision_reason.?);
    try testing.expectEqual(@as(?bool, true), r.output.retry);
}

test "bench-r21: parseOutput reads the fourth permissionDecision, defer" {
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"defer","permissionDecisionReason":"the host decides this one"}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqual(PermissionDecision.deferred, r.output.permission_decision);
    try testing.expectEqualStrings("the host decides this one", r.output.permission_decision_reason.?);

    // Case-insensitive, like the other three.
    var upper = parseOutput(testing.allocator,
        \\{"hookSpecificOutput":{"permissionDecision":"DEFER"}}
    );
    defer upper.deinit();
    try testing.expectEqual(PermissionDecision.deferred, upper.output.permission_decision);

    // And `defer` is the ONLY new spelling read: a genuinely unrecognised
    // value still means "this hook decided nothing", which is what the
    // existing allow/deny/ask arms promise.
    var unknown = parseOutput(testing.allocator,
        \\{"hookSpecificOutput":{"permissionDecision":"postpone"}}
    );
    defer unknown.deinit();
    try testing.expectEqual(PermissionDecision.none, unknown.output.permission_decision);
}

test "parseOutput reads an Elicitation hook's action and content" {
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"Elicitation","action":"accept","content":{"username":"alice"}}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("accept", r.output.action.?);
    var content = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, r.output.content.?, .{});
    defer content.deinit();
    try testing.expectEqualStrings("alice", content.value.object.get("username").?.string);
    // The elicitation answer is a reply the MCP server receives, never a
    // permission verdict: an `accept` here must not approve a tool call.
    try testing.expectEqual(PermissionDecision.none, r.output.permission_decision);
    try testing.expect(r.output.updated_input == null);
}

test "parseOutput reads a bare Elicitation decline with no content" {
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"Elicitation","action":"decline"}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("decline", r.output.action.?);
    try testing.expect(r.output.content == null);
}

test "buildLifecycleEventPayload emits the documented Elicitation input fields" {
    const allocator = testing.allocator;
    const payload = try buildLifecycleEventPayload(allocator, "Elicitation", "/w", .{
        .mcp_server_name = "issue-tracker",
        .message = "Please provide your username",
        .elicitation_mode = "form",
        .elicitation_id = "e-1",
        .requested_schema_json = "{\"type\":\"object\",\"properties\":{\"project_key\":{\"type\":\"string\"}}}",
    }, .{});
    defer allocator.free(payload);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("Elicitation", parsed.value.object.get("hook_event_name").?.string);
    try testing.expectEqualStrings("issue-tracker", parsed.value.object.get("mcp_server_name").?.string);
    try testing.expectEqualStrings("form", parsed.value.object.get("mode").?.string);
    try testing.expectEqualStrings("e-1", parsed.value.object.get("elicitation_id").?.string);
    // The documented script reads `.requested_schema.properties | keys`, so
    // the schema has to arrive as an OBJECT, not a JSON-encoded string.
    const schema = parsed.value.object.get("requested_schema").?;
    try testing.expect(schema == .object);
    try testing.expect(schema.object.get("properties").?.object.get("project_key") != null);
}

test "buildLifecycleEventPayload emits the documented ElicitationResult input fields" {
    const allocator = testing.allocator;
    const payload = try buildLifecycleEventPayload(allocator, "ElicitationResult", "/w", .{
        .mcp_server_name = "my-mcp-server",
        .elicitation_action = "accept",
        .elicitation_mode = "form",
        .elicitation_content_json = "{\"username\":\"alice\"}",
    }, .{});
    defer allocator.free(payload);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("accept", parsed.value.object.get("action").?.string);
    try testing.expectEqualStrings("alice", parsed.value.object.get("content").?.object.get("username").?.string);
    // Elicitation-only fields stay off a result payload.
    try testing.expect(parsed.value.object.get("requested_schema") == null);
    try testing.expect(parsed.value.object.get("url") == null);
}

test "parseOutput reads the PermissionRequest decision object" {
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedInput":{"command":"npm run lint"}}}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("allow", r.output.decision_behavior.?);
    var ui = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, r.output.decision_updated_input.?, .{});
    defer ui.deinit();
    try testing.expectEqualStrings("npm run lint", ui.value.object.get("command").?.string);
    // The nested spelling must not leak into PreToolUse's flat carriers.
    try testing.expectEqual(PermissionDecision.none, r.output.permission_decision);
    try testing.expect(r.output.updated_input == null);
}

test "parseOutput reads a PermissionRequest deny decision's message and interrupt" {
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"policy forbids rm -rf","interrupt":true}}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("deny", r.output.decision_behavior.?);
    try testing.expectEqualStrings("policy forbids rm -rf", r.output.decision_message.?);
    try testing.expectEqual(@as(?bool, true), r.output.decision_interrupt);
}

test "parseOutput captures the decision's updatedPermissions array verbatim" {
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedPermissions":[{"type":"addRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"}]}}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("allow", r.output.decision_behavior.?);
    var entries = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, r.output.decision_updated_permissions.?, .{});
    defer entries.deinit();
    try testing.expectEqual(@as(usize, 1), entries.value.array.items.len);
    try testing.expectEqualStrings("addRules", entries.value.array.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("session", entries.value.array.items[0].object.get("destination").?.string);
}

test "parseOutput drops a non-array updatedPermissions" {
    const json =
        \\{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedPermissions":{"type":"setMode","mode":"bypassPermissions"}}}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expectEqualStrings("allow", r.output.decision_behavior.?);
    try testing.expect(r.output.decision_updated_permissions == null);
}

test "parseOutput ignores a non-object hookSpecificOutput decision" {
    const json =
        \\{"decision":"block","hookSpecificOutput":{"decision":"block"}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    try testing.expect(r.output.decision_behavior == null);
    // The top-level string spelling is untouched.
    try testing.expectEqualStrings("block", r.output.decision.?);
}

test "parseOutput re-serializes updatedInput and updatedMCPToolOutput objects" {
    const json =
        \\{"hookSpecificOutput":{"updatedInput":{"command":"ls -la"},"updatedMCPToolOutput":{"ok":true}}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    // The re-serialized slices stay valid after parse and round-trip as JSON.
    var ui = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, r.output.updated_input.?, .{});
    defer ui.deinit();
    try testing.expectEqualStrings("ls -la", ui.value.object.get("command").?.string);
    var mo = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, r.output.updated_mcp_tool_output.?, .{});
    defer mo.deinit();
    try testing.expectEqual(true, mo.value.object.get("ok").?.bool);
}

test "parseOutput captures watchPaths raw but it stays a no-op slice" {
    const json =
        \\{"hookSpecificOutput":{"watchPaths":["a.txt","b.txt"]}}
    ;
    var r = parseOutput(testing.allocator, json);
    defer r.deinit();
    // watch_paths is captured (deferral) but the runtime does not act on it yet.
    try testing.expect(r.output.watch_paths != null);
    try testing.expect(std.mem.indexOf(u8, r.output.watch_paths.?, "a.txt") != null);
}

test "detectAsyncFirstLine returns asyncTimeout for an async sentinel" {
    try testing.expectEqual(@as(?u64, 5000), detectAsyncFirstLine("{\"async\":true,\"asyncTimeout\":5000}"));
    // A bare async:true (no timeout) returns 0 so the caller applies its default.
    try testing.expectEqual(@as(?u64, 0), detectAsyncFirstLine("{\"async\":true}"));
    // Leading/trailing whitespace is tolerated.
    try testing.expectEqual(@as(?u64, 250), detectAsyncFirstLine("  {\"async\":true,\"asyncTimeout\":250}  \n"));
}

test "hooks-permissions-03: buildLifecycleEventPayload emits CwdChanged old_cwd/new_cwd" {
    const p = try buildLifecycleEventPayload(
        testing.allocator,
        "CwdChanged",
        "/repo/sub",
        .{ .old_cwd = "/repo" },
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/repo", parsed.value.object.get("old_cwd").?.string);
    // The "new" cwd is the event's own top-level `cwd`, not a duplicated field.
    try testing.expectEqualStrings("/repo/sub", parsed.value.object.get("cwd").?.string);
}

test "hooks-permissions-03: buildLifecycleEventPayload emits FileChanged file_path and event kind" {
    const p = try buildLifecycleEventPayload(
        testing.allocator,
        "FileChanged",
        "/repo",
        .{ .file_path = "/repo/a.zig", .change_event = "add" },
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/repo/a.zig", parsed.value.object.get("file_path").?.string);
    try testing.expectEqualStrings("add", parsed.value.object.get("event").?.string);
}

test "hooks-permissions-03: buildLifecycleEventPayload emits InstructionsLoaded fields" {
    const p = try buildLifecycleEventPayload(
        testing.allocator,
        "InstructionsLoaded",
        "/repo",
        .{ .file_path = "/repo/ZCODE.md", .memory_type = "Project", .load_reason = "session_start" },
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("/repo/ZCODE.md", parsed.value.object.get("file_path").?.string);
    try testing.expectEqualStrings("Project", parsed.value.object.get("memory_type").?.string);
    try testing.expectEqualStrings("session_start", parsed.value.object.get("load_reason").?.string);
}

test "hooks-permissions-03: buildLifecycleEventPayload emits TeammateIdle teammate_name/team_name" {
    const p = try buildLifecycleEventPayload(
        testing.allocator,
        "TeammateIdle",
        "/repo",
        .{ .teammate_name = "worker", .team_name = "alpha" },
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("worker", parsed.value.object.get("teammate_name").?.string);
    try testing.expectEqualStrings("alpha", parsed.value.object.get("team_name").?.string);
}

test "hooks-permissions-03: buildLifecycleEventPayload emits WorktreeCreate name and WorktreeRemove worktree_path" {
    const create = try buildLifecycleEventPayload(testing.allocator, "WorktreeCreate", "/repo", .{ .worktree_name = "feature-x" }, .{});
    defer testing.allocator.free(create);
    var parsed_create = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, create, .{});
    defer parsed_create.deinit();
    try testing.expectEqualStrings("feature-x", parsed_create.value.object.get("name").?.string);

    const remove = try buildLifecycleEventPayload(testing.allocator, "WorktreeRemove", "/repo", .{ .worktree_path = "/repo/../feature-x" }, .{});
    defer testing.allocator.free(remove);
    var parsed_remove = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, remove, .{});
    defer parsed_remove.deinit();
    try testing.expectEqualStrings("/repo/../feature-x", parsed_remove.value.object.get("worktree_path").?.string);
}

test "hooks-permissions-03: buildLifecycleEventPayload emits ConfigChange source and optional file_path" {
    const p = try buildLifecycleEventPayload(
        testing.allocator,
        "ConfigChange",
        "/repo",
        .{ .source = "skills" },
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("skills", parsed.value.object.get("source").?.string);
    try testing.expect(parsed.value.object.get("file_path") == null);
}

test "hooks-permissions-02 (corrected): buildLifecycleEventPayload emits StopFailure error fields" {
    const p = try buildLifecycleEventPayload(
        testing.allocator,
        "StopFailure",
        "/repo",
        // `error` is a documented fixed-list token (`hook_event
        // .StopFailureError`), NOT zcode's `@errorName` -- a hook matching on
        // `rate_limit` has to see `rate_limit`.
        .{ .@"error" = "rate_limit", .error_details = "Rate limited by the API provider.", .last_assistant_message = "Here is the plan..." },
        .{},
    );
    defer testing.allocator.free(p);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, p, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("rate_limit", parsed.value.object.get("error").?.string);
    try testing.expectEqualStrings("Rate limited by the API provider.", parsed.value.object.get("error_details").?.string);
    try testing.expectEqualStrings("Here is the plan...", parsed.value.object.get("last_assistant_message").?.string);
}

test "detectAsyncFirstLine returns null for a non-async line" {
    try testing.expectEqual(@as(?u64, null), detectAsyncFirstLine("{}"));
    try testing.expectEqual(@as(?u64, null), detectAsyncFirstLine("hello world"));
    try testing.expectEqual(@as(?u64, null), detectAsyncFirstLine(""));
    // async:false is an explicit opt-out, not a sentinel.
    try testing.expectEqual(@as(?u64, null), detectAsyncFirstLine("{\"async\":false}"));
    // A regular contract object that does not declare async is not a sentinel.
    try testing.expectEqual(@as(?u64, null), detectAsyncFirstLine("{\"decision\":\"block\"}"));
}

test "tool_input is rebuilt as a JSON object from the flattened arg blob" {
    // The hooks contract documents `tool_input` as the tool's input OBJECT, so
    // a hook script reads `.tool_input.command`. zcode carries arguments as a
    // flat `key=value;key=value` blob internally; emitting that verbatim as a
    // JSON string made every documented `.tool_input.<field>` expression null.
    const payload = try buildToolEventPayload(
        testing.allocator,
        "PreToolUse",
        "Bash",
        "command=touch made.txt;description=Create made.txt",
        "/repo",
    );
    defer testing.allocator.free(payload);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, payload, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("tool_input").?;
    try testing.expect(input == .object);
    try testing.expectEqualStrings("touch made.txt", input.object.get("command").?.string);
    try testing.expectEqualStrings("Create made.txt", input.object.get("description").?.string);
}

test "a length-prefixed flat value survives into tool_input byte-for-byte" {
    const payload = try buildToolEventPayload(
        testing.allocator,
        "PreToolUse",
        "Write",
        "file_path=/a.txt;content#15=one;\ntwo, three;",
        "/repo",
    );
    defer testing.allocator.free(payload);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, payload, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("tool_input").?;
    try testing.expectEqualStrings("/a.txt", input.object.get("file_path").?.string);
    try testing.expectEqualStrings("one;\ntwo, three", input.object.get("content").?.string);
}

test "a flat value that spells a JSON literal keeps its type in tool_input" {
    const payload = try buildToolEventPayload(
        testing.allocator,
        "PreToolUse",
        "Read",
        "file_path=/a.txt;limit=100;replace_all=true",
        "/repo",
    );
    defer testing.allocator.free(payload);

    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, payload, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("tool_input").?;
    try testing.expectEqual(@as(i64, 100), input.object.get("limit").?.integer);
    try testing.expectEqual(true, input.object.get("replace_all").?.bool);
}

test "a non-pair-shaped tool_input still comes through as a string" {
    // There is no object to be had from `ls -la`, and inventing `{}` would hide
    // the argument text from the hook entirely.
    const payload = try buildToolEventPayload(testing.allocator, "PreToolUse", "Bash", "ls -la", "/repo");
    defer testing.allocator.free(payload);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, testing.allocator, payload, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("ls -la", parsed.value.object.get("tool_input").?.string);
}

test "isJsonObject distinguishes a JSON object from plain text" {
    var obj = parseOutput(testing.allocator, "{\"additionalContext\":\"x\"}");
    defer obj.deinit();
    try testing.expect(obj.isJsonObject());

    var prose = parseOutput(testing.allocator, "the deploy window closes at 16:00");
    defer prose.deinit();
    try testing.expect(!prose.isJsonObject());

    // A bare JSON scalar is not "a single JSON object" either.
    var scalar = parseOutput(testing.allocator, "42");
    defer scalar.deinit();
    try testing.expect(!scalar.isJsonObject());
}

test "bench-r23: stop_hook_active is a JSON boolean and both transcripts coexist" {
    const alloc = testing.allocator;

    // SubagentStop's full field set: the loop guard as a literal `false`, the
    // subagent's reply, and its own transcript alongside the session's.
    const payload = try buildLifecycleEventPayload(alloc, "SubagentStop", "/repo", .{
        .stop_hook_active = false,
        .last_assistant_message = "done",
        .agent_transcript_path = "/b/subagents/child.jsonl",
    }, .{ .transcript_path = "/b/main.jsonl" });
    defer alloc.free(payload);
    // The literal matters as much as the parsed value: a hook written as
    // `jq -e .stop_hook_active` must see `false`, not the truthy string
    // `"false"`.
    try testing.expect(std.mem.indexOf(u8, payload, "\"stop_hook_active\":false") != null);
    var parsed = try @import("zcode_runtime").json_safe.parseFromSlice(std.json.Value, alloc, payload, .{});
    defer parsed.deinit();
    try testing.expectEqual(false, parsed.value.object.get("stop_hook_active").?.bool);
    try testing.expectEqualStrings("done", parsed.value.object.get("last_assistant_message").?.string);
    try testing.expectEqualStrings("/b/subagents/child.jsonl", parsed.value.object.get("agent_transcript_path").?.string);
    try testing.expectEqualStrings("/b/main.jsonl", parsed.value.object.get("transcript_path").?.string);

    // A `true` guard round-trips as the literal too.
    const resumed = try buildLifecycleEventPayload(alloc, "Stop", "/repo", .{ .stop_hook_active = true }, .{});
    defer alloc.free(resumed);
    try testing.expect(std.mem.indexOf(u8, resumed, "\"stop_hook_active\":true") != null);

    // And an event that never sets them emits neither key, so no other
    // payload grows a stray guard or a second transcript.
    const other = try buildLifecycleEventPayload(alloc, "SessionEnd", "/repo", .{ .reason = "exit" }, .{});
    defer alloc.free(other);
    try testing.expect(std.mem.indexOf(u8, other, "stop_hook_active") == null);
    try testing.expect(std.mem.indexOf(u8, other, "agent_transcript_path") == null);
}
