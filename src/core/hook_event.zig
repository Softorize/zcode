//! P3 (PRD #534) hook lifecycle events. Encodes Claude Code's full set of
//! user-configurable hook events, their reference-exact names, which events can
//! block, and the exit-code disposition contract (0 ok / 2 blocking / other
//! user-error). Pure: no allocation, no IO.

const std = @import("std");

pub const Event = enum {
    pre_tool_use,
    post_tool_use,
    post_tool_use_failure,
    permission_request,
    permission_denied,
    session_start,
    session_end,
    user_prompt_submit,
    stop,
    stop_failure,
    pre_compact,
    post_compact,
    subagent_start,
    subagent_stop,
    /// hooks-permissions-03: parsed, dispatchable (`hooks.processDef` matches
    /// and runs a `TeammateIdle` def exactly like any other lifecycle event --
    /// see `hooks.zig`'s `.teammate_idle` branch), but DELIBERATELY DEFERRED
    /// rather than wired to a fabricated trigger: firing it requires a live
    /// in-process teammate idle/active run loop, which does not exist in
    /// production code today. `core/teammate.zig`'s `Teammate.setActive`/
    /// `setIdle` are the pure state-machine transitions such a loop would
    /// call, but nothing outside that module's own tests constructs a
    /// `Teammate` or calls them (`swarm-tasks-13`, cited in
    /// `tools/team.zig`'s `signalTeammateAbort` doc comment, is the tracked,
    /// not-yet-landed work that would add that loop -- today's teammates are
    /// mailbox-file-addressed, not live in-process threads with observable
    /// idle/active state). Wiring a real `TeammateIdle` firing point belongs
    /// with that loop, not with hook dispatch: when it lands, call
    /// `hooks.runEvent(alloc, .{.event = .teammate_idle, .cwd = ..., .teammate_name = tm.name, .team_name = tm.team})`
    /// from the point the loop calls `tm.setIdle()`.
    teammate_idle,
    task_created,
    task_completed,
    setup,
    config_change,
    instructions_loaded,
    cwd_changed,
    file_changed,
    worktree_create,
    worktree_remove,
    notification,
    elicitation,
    elicitation_result,
    // hooks-permissions-04: six more reference events that were missing from
    // the enum entirely (not merely unwired). `post_tool_batch` fires once
    // after a turn's full batch of parallel tool calls has resolved, before
    // the next model request (distinct from `post_tool_use`, which fires per
    // tool and may run concurrently). The other five round out the reference's
    // canonical `Coe` event list so a settings.json hook configured under any
    // of these keys is parsed rather than silently dropped by `fromName`.
    post_tool_batch,
    /// Fires before a shell command injected into a slash-command or skill
    /// body (the `` !`cmd` `` form) runs, and can block it -- the gate for the
    /// one place where rendering a body executes something. See
    /// `core/command_shell_refs.zig`. Carries a tool payload (`tool_name` is
    /// "Bash", `tool_input` the command string) so a matcher like `Bash(git
    /// *)` selects on the command itself.
    pre_skill_shell_command,
    user_prompt_expansion,
    pre_model_switch,
    post_model_switch,
    directory_added,
    message_display,
};

/// Reference-exact PascalCase event name as used in settings.json keys.
pub fn canonicalName(e: Event) []const u8 {
    return switch (e) {
        .pre_tool_use => "PreToolUse",
        .post_tool_use => "PostToolUse",
        .post_tool_use_failure => "PostToolUseFailure",
        .permission_request => "PermissionRequest",
        .permission_denied => "PermissionDenied",
        .session_start => "SessionStart",
        .session_end => "SessionEnd",
        .user_prompt_submit => "UserPromptSubmit",
        .stop => "Stop",
        .stop_failure => "StopFailure",
        .pre_compact => "PreCompact",
        .post_compact => "PostCompact",
        .subagent_start => "SubagentStart",
        .subagent_stop => "SubagentStop",
        .teammate_idle => "TeammateIdle",
        .task_created => "TaskCreated",
        .task_completed => "TaskCompleted",
        .setup => "Setup",
        .config_change => "ConfigChange",
        .instructions_loaded => "InstructionsLoaded",
        .cwd_changed => "CwdChanged",
        .file_changed => "FileChanged",
        .worktree_create => "WorktreeCreate",
        .worktree_remove => "WorktreeRemove",
        .notification => "Notification",
        .elicitation => "Elicitation",
        .elicitation_result => "ElicitationResult",
        .post_tool_batch => "PostToolBatch",
        .pre_skill_shell_command => "PreSkillShellCommand",
        .user_prompt_expansion => "UserPromptExpansion",
        .pre_model_switch => "PreModelSwitch",
        .post_model_switch => "PostModelSwitch",
        .directory_added => "DirectoryAdded",
        .message_display => "MessageDisplay",
    };
}

/// Parse a settings.json event key (PascalCase) into an Event. Unknown -> null.
pub fn fromName(name: []const u8) ?Event {
    inline for (@typeInfo(Event).@"enum".field_values) |v| {
        const e: Event = @fromBackingInt(@intCast(v));
        if (std.mem.eql(u8, name, canonicalName(e))) return e;
    }
    return null;
}

/// True when exit code 2 from this event blocks the operation / continues the
/// turn (the reference's "blocking error" events). Observability-only events
/// (StopFailure, InstructionsLoaded, notifications) ignore exit code 2.
///
/// `PermissionRequest` is deliberately absent: the exit-code table says exit 2
/// is "Not read as a decision" on that event, and that a hook grants or denies
/// through the `decision` object instead. Treating exit 2 as a block there also
/// swallowed `onFailure: "block"` -- the blocking path short-circuits ahead of
/// the failure path, so the documented "a failure ... denies the request" never
/// ran for the one exit code most likely to produce it.
pub fn isBlockingCapable(e: Event) bool {
    return switch (e) {
        .pre_tool_use,
        .post_tool_use,
        .pre_skill_shell_command,
        .user_prompt_submit,
        // The exit-code table's UserPromptExpansion row reads "Yes | Blocks
        // the expansion", and the event's own section adds that "A hook that
        // blocks by exiting 2 routes the same way as `reason`". Without this
        // arm `interpretExit` downgraded exit 2 to a user error, so the
        // cheapest possible gate -- `exit 2` from a two-line shell script --
        // let the command body through anyway.
        .user_prompt_expansion,
        .stop,
        .pre_compact,
        .subagent_stop,
        .teammate_idle,
        .task_created,
        .task_completed,
        .elicitation,
        .elicitation_result,
        => true,
        else => false,
    };
}

/// Does this event add a hook's PLAIN (non-JSON) stdout to the model's context?
///
/// From the exit-code table in the hooks docs: on exit 0 "Stdout is parsed as
/// JSON if it is a single JSON object. Otherwise it is plain text, which
/// UserPromptSubmit, UserPromptExpansion, SessionStart, and PostModelSwitch add
/// as context." Every other event's plain stdout is shown to the user in
/// transcript mode only and never reaches the model.
///
/// This is the cheapest possible hook to write -- `echo "the deploy window
/// closes at 16:00"` -- and the one the docs lead with, so an implementation
/// that only honours the explicit `hookSpecificOutput.additionalContext` form
/// drops the documented common case on the floor.
pub fn addsPlainStdoutAsContext(e: Event) bool {
    return switch (e) {
        .user_prompt_submit,
        .user_prompt_expansion,
        .session_start,
        .post_model_switch,
        => true,
        else => false,
    };
}

/// `StopFailure`'s `error` field is a FIXED TOKEN LIST, not free text. The
/// documented values are exactly these eleven, and the same list is what a
/// `StopFailure` matcher selects on -- which is also why the matcher grammar
/// for this one event is narrowed to letters, digits, `_` and `|`
/// (`hooks.pipeOnlyMatchEvent`).
///
/// This matters because it is the only thing an operator can branch on. A
/// hook that reads `.error` and compares it against `rate_limit` is the
/// documented way to, say, page someone only on a quota problem and stay
/// quiet on a transient 500. Emitting zcode's internal `@errorName` there
/// (`"RateLimited"`) produces a payload that validates as "a string" and
/// matches nothing anybody could have written: the hook looks like it ran and
/// did nothing, every single time.
///
/// `@tagName` IS the wire token -- the enum's field names are spelled to be
/// the documented strings, so there is no second table to drift out of sync.
pub const StopFailureError = enum {
    rate_limit,
    authentication_failed,
    oauth_org_not_allowed,
    account_on_hold,
    billing_error,
    invalid_request,
    model_not_found,
    server_error,
    max_output_tokens,
    cloud_credential_error,
    unknown,

    pub fn token(self: StopFailureError) []const u8 {
        return @tagName(self);
    }
};

/// Classify a failed model call as one of `StopFailureError`'s documented
/// tokens. `http_status` is the provider's status when one was seen
/// (`providers/common.lastErrorStatus()`), or 0 when the call never got a
/// response.
///
/// The error class is authoritative wherever zcode has a specific one,
/// because it already folded in body-text evidence the status alone does not
/// carry (a 400 whose body says "prompt is too long" is `RequestTooLarge`,
/// not a bare 400).
///
/// `http_status` is read ONLY for the three classes that are deliberately
/// unspecific about an answer the provider definitely gave --
/// `HttpStatusCode` ("some 4xx we did not recognise"), `HttpTransport` (a 5xx
/// or a socket-level failure) and `CircuitBreakerOpen` (the retry stack gave
/// up, and the stashed status is from the failures that opened the breaker).
/// Every other error returns without looking at it, because
/// `lastErrorStatus()` is a process-wide latch: an error raised BEFORE any
/// request went out -- a local allowlist refusal, a missing key, a blocked
/// base URL -- would otherwise inherit a stale code from some earlier turn
/// and report, say, `rate_limit` for a config mistake.
///
/// Three documented tokens are NOT produced, because zcode has nothing that
/// means them and a guess here would be a lie an operator's matcher acts on:
/// `oauth_org_not_allowed` and `account_on_hold` are Anthropic-account
/// states zcode never distinguishes from a plain 401/403, and
/// `cloud_credential_error` is a Bedrock/Vertex credential-chain failure with
/// no zcode counterpart. They reach a hook as `authentication_failed` or
/// `unknown` -- the same degradation the docs describe for a reference older
/// than v2.1.267, which "report[s] those failures as `server_error` or
/// `unknown`".
///
/// Transport failures (connection refused, DNS, TLS, egress policy) map to
/// `unknown`: the fixed list has no network category at all, and `unknown`
/// is its documented catch-all.
pub fn stopFailureErrorFor(err: anyerror, http_status: u16) StopFailureError {
    return switch (err) {
        error.RateLimited => .rate_limit,
        // A key the provider rejected and a key that was never configured are
        // the same thing to a hook deciding whether to alert on credentials.
        error.AuthenticationFailed, error.MissingApiKey => .authentication_failed,
        // zcode's own name for "insufficient balance / quota exceeded",
        // which is what the docs' `billing_error` covers.
        error.InsufficientBalance => .billing_error,
        error.ModelNotFound => .model_not_found,
        // "input plus max_tokens exceed the context limit" -- the one error
        // whose subject is the output-token budget.
        error.MaxTokensOverflow => .max_output_tokens,
        // A 413 / "prompt is too long" is the request being malformed for
        // this model, not an output-budget problem. `ModelNotAllowed` is
        // zcode's own pre-flight refusal when the requested model is not on
        // the configured allowlist: no request was made, and the request as
        // asked for cannot be made -- the same class, and a far more
        // actionable token for an operator than `unknown`.
        error.RequestTooLarge, error.ModelNotAllowed => .invalid_request,
        // The docs are explicit: "For an HTTP `529` overloaded response, the
        // value is `server_error`." zcode raises this for 529 and 503 alike.
        error.ServerOverloaded => .server_error,
        // The only classes whose meaning really is "whatever the status said".
        error.HttpStatusCode,
        error.HttpTransport,
        error.CircuitBreakerOpen,
        => statusToStopFailureError(http_status),
        else => .unknown,
    };
}

/// The status-only fallback for `stopFailureErrorFor`'s unspecific error
/// classes. Mirrors `providers/common.mapHttpStatusError`'s own status rules
/// so the two never disagree about what a given code means.
fn statusToStopFailureError(http_status: u16) StopFailureError {
    return switch (http_status) {
        401, 403 => .authentication_failed,
        402 => .billing_error,
        404 => .model_not_found,
        429 => .rate_limit,
        400, 422 => .invalid_request,
        500...599 => .server_error,
        else => .unknown,
    };
}

pub const Disposition = enum { ok, block, user_error };

/// Interpret a hook process exit code for an event. 0 -> ok; 2 -> block (only
/// for blocking-capable events); anything else -> user_error (stderr to user,
/// operation continues).
pub fn interpretExit(e: Event, code: u8) Disposition {
    if (code == 0) return .ok;
    if (code == 2 and isBlockingCapable(e)) return .block;
    return .user_error;
}

const testing = std.testing;

test "every event round-trips name <-> enum" {
    inline for (@typeInfo(Event).@"enum".field_values) |v| {
        const e: Event = @fromBackingInt(@intCast(v));
        try testing.expectEqual(e, fromName(canonicalName(e)).?);
    }
}

test "canonical names match the reference spelling" {
    try testing.expectEqualStrings("PreToolUse", canonicalName(.pre_tool_use));
    try testing.expectEqualStrings("UserPromptSubmit", canonicalName(.user_prompt_submit));
    try testing.expectEqualStrings("PostToolUseFailure", canonicalName(.post_tool_use_failure));
}

test "fromName rejects unknown" {
    try testing.expect(fromName("NotAnEvent") == null);
}

test "StopFailure error tokens are the documented fixed-list spellings" {
    // The regression: the fire site used to emit `@errorName(err)`, so a 429
    // reached a hook as `"RateLimited"` -- a value no documented matcher can
    // ever equal.
    try testing.expectEqualStrings("rate_limit", StopFailureError.rate_limit.token());
    try testing.expectEqualStrings("authentication_failed", StopFailureError.authentication_failed.token());
    try testing.expectEqualStrings("oauth_org_not_allowed", StopFailureError.oauth_org_not_allowed.token());
    try testing.expectEqualStrings("account_on_hold", StopFailureError.account_on_hold.token());
    try testing.expectEqualStrings("billing_error", StopFailureError.billing_error.token());
    try testing.expectEqualStrings("invalid_request", StopFailureError.invalid_request.token());
    try testing.expectEqualStrings("model_not_found", StopFailureError.model_not_found.token());
    try testing.expectEqualStrings("server_error", StopFailureError.server_error.token());
    try testing.expectEqualStrings("max_output_tokens", StopFailureError.max_output_tokens.token());
    try testing.expectEqualStrings("cloud_credential_error", StopFailureError.cloud_credential_error.token());
    try testing.expectEqualStrings("unknown", StopFailureError.unknown.token());
}

test "stopFailureErrorFor maps every provider error class zcode raises" {
    // A 429 is `rate_limit`. This is the exact case the parity scenario
    // pins: the hook payload must say `rate_limit`, not `RateLimited`.
    try testing.expectEqualStrings("rate_limit", stopFailureErrorFor(error.RateLimited, 429).token());
    try testing.expectEqual(StopFailureError.authentication_failed, stopFailureErrorFor(error.AuthenticationFailed, 401));
    try testing.expectEqual(StopFailureError.authentication_failed, stopFailureErrorFor(error.MissingApiKey, 0));
    try testing.expectEqual(StopFailureError.billing_error, stopFailureErrorFor(error.InsufficientBalance, 402));
    try testing.expectEqual(StopFailureError.model_not_found, stopFailureErrorFor(error.ModelNotFound, 404));
    try testing.expectEqual(StopFailureError.max_output_tokens, stopFailureErrorFor(error.MaxTokensOverflow, 400));
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.RequestTooLarge, 413));
    // "For an HTTP 529 overloaded response, the value is server_error."
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.ServerOverloaded, 529));
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.ServerOverloaded, 503));
}

test "stopFailureErrorFor falls back to the HTTP status for zcode's unspecific error classes" {
    // `HttpStatusCode` is "some 4xx we did not recognise" and `HttpTransport`
    // covers 5xx plus socket-level failures, so the status is the only
    // evidence left.
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.HttpStatusCode, 400));
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.HttpStatusCode, 422));
    try testing.expectEqual(StopFailureError.authentication_failed, stopFailureErrorFor(error.HttpStatusCode, 403));
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.HttpTransport, 500));
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.CircuitBreakerOpen, 502));
    // No status and no recognised class: the documented catch-all, not a guess.
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.HttpStatusCode, 0));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.ConnectionRefused, 0));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.DnsResolutionFailed, 0));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.SslError, 0));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.UrlPolicyDenied, 0));
}

test "an error raised before any request went out ignores the stale HTTP status latch" {
    // `providers/common.lastErrorStatus()` is a process-wide latch, so a turn
    // that failed BEFORE sending anything still sees whatever code the last
    // real failure left behind. Reading it there would report a config
    // mistake as `rate_limit` on any session that had previously been
    // throttled -- the worst kind of wrong, because an operator's pager rule
    // would fire on it.
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.ModelNotAllowed, 429));
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.ModelNotAllowed, 0));
    try testing.expectEqual(StopFailureError.authentication_failed, stopFailureErrorFor(error.MissingApiKey, 429));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.UrlPolicyDenied, 429));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.ConnectionRefused, 500));
}

test "every StopFailure matcher token survives the event's narrowed matcher grammar" {
    // `hooks.pipeOnlyMatchEvent` narrows StopFailure matchers to letters,
    // digits, `_` and `|`. A token outside that alphabet would be
    // unmatchable, so the two contracts have to agree.
    inline for (@typeInfo(StopFailureError).@"enum".field_values) |v| {
        const e: StopFailureError = @fromBackingInt(@intCast(v));
        for (e.token()) |c| {
            try testing.expect(std.ascii.isAlphanumeric(c) or c == '_');
        }
    }
}

test "exit-code disposition honors blocking capability" {
    try testing.expectEqual(Disposition.ok, interpretExit(.pre_tool_use, 0));
    try testing.expectEqual(Disposition.block, interpretExit(.pre_tool_use, 2));
    // StopFailure is observability-only: exit 2 is not a block
    try testing.expectEqual(Disposition.user_error, interpretExit(.stop_failure, 2));
    // PermissionRequest: "Not read as a decision" -- the decision object is.
    try testing.expectEqual(Disposition.user_error, interpretExit(.permission_request, 2));
    try testing.expectEqual(Disposition.user_error, interpretExit(.pre_tool_use, 1));
}

test "only the four documented events add plain stdout as context" {
    try testing.expect(addsPlainStdoutAsContext(.user_prompt_submit));
    try testing.expect(addsPlainStdoutAsContext(.user_prompt_expansion));
    try testing.expect(addsPlainStdoutAsContext(.session_start));
    try testing.expect(addsPlainStdoutAsContext(.post_model_switch));

    try testing.expect(!addsPlainStdoutAsContext(.pre_tool_use));
    try testing.expect(!addsPlainStdoutAsContext(.post_tool_use));
    try testing.expect(!addsPlainStdoutAsContext(.session_end));
    try testing.expect(!addsPlainStdoutAsContext(.stop));
}
