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

/// The four events whose hook runs are documented NOT to announce themselves
/// on the SDK stream the way every other event's do.
///
/// cli-reference, `--include-hook-events`: "Some hook events, such as
/// `Notification`, `SessionEnd`, `PreCompact`, and `PostCompact`, never
/// produce a `hook_started` event, even with this flag. For those events,
/// Claude Code still emits `hook_progress` while a command hook that runs for
/// more than a second produces output, and emits `hook_response` only when a
/// hook that runs in the background finishes."
///
/// Both halves of that sentence read off this one set, which is why it is a
/// set and not two copies of four enum arms. `hook_progress` is unrestricted,
/// so it has no predicate.
const quiet_lifecycle_events = [_]Event{ .notification, .session_end, .pre_compact, .post_compact };

fn isQuietLifecycleEvent(e: Event) bool {
    for (quiet_lifecycle_events) |q| {
        if (q == e) return true;
    }
    return false;
}

/// Does a hook run for this event announce itself with a `hook_started`
/// stream event?
///
/// False for the four `quiet_lifecycle_events`. A consumer counting
/// `hook_started`/`hook_response` pairs to tell a hung hook from a finished
/// one has to be able to trust that a start it never saw is a start that was
/// never meant to arrive -- otherwise the first `SessionEnd` hook in a
/// `--include-hook-events` stream looks like a hook that started and never
/// came back.
pub fn emitsStartedEvent(e: Event) bool {
    return !isQuietLifecycleEvent(e);
}

/// Does a SYNCHRONOUS hook run for this event announce its completion with a
/// `hook_response` stream event?
///
/// False for the four `quiet_lifecycle_events`, where the docs scope the event
/// to background hooks only ("emits `hook_response` only when a hook that runs
/// in the background finishes"). Asked of the synchronous runner alone, so a
/// background drain that grows a `hook_response` of its own is not gated by
/// this.
pub fn emitsSyncResponseEvent(e: Event) bool {
    return !isQuietLifecycleEvent(e);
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

/// Does this event's `matcher` field filter anything at all?
///
/// The documented matcher table ("Matcher patterns") gives a row per event
/// naming the field the matcher is tested against. Eleven events have the row
/// "no matcher support | always fires on every occurrence" instead -- the ten
/// listed together plus `CwdChanged`, which has its own row saying the same
/// thing -- and the table is followed by: "If you add a `matcher` field to an
/// event without matcher support, it is silently ignored."
///
/// *Silently ignored* is the whole point. These events carry no discriminating
/// field, so a concrete matcher has nothing to be compared against; filtering
/// on it anyway means comparing the operator's `Bash` to an empty string,
/// which never matches, and the hook never runs. That is the mistake a user
/// makes by copying a `PreToolUse` block and changing only the event key, and
/// the docs promise it costs them nothing. So the matcher branch has to be
/// SKIPPED for these events rather than evaluated leniently: a filter that is
/// ignored and a filter that always passes are the same thing here, but only
/// the first one is implementable without inventing a field.
///
/// Every dispatch path that filters a non-tool event by `matcher` has to ask
/// this (`hooks.processDef` and `plugin_hooks.runForEvent`), or the same hook
/// fires from one source and not the other.
pub fn hasMatcherSupport(e: Event) bool {
    return switch (e) {
        .user_prompt_submit,
        .post_tool_batch,
        .stop,
        .teammate_idle,
        .task_created,
        .task_completed,
        .worktree_create,
        .worktree_remove,
        .message_display,
        .cwd_changed,
        => false,
        else => true,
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

/// The HTTP-status evidence a failed model call leaves behind. Two fields,
/// because they answer different questions, and passing the wrong one is
/// exactly how a mislabel gets onto an operator's pager:
///
///   - `attempt` -- the status of the LAST transport attempt
///     (`providers/common.lastAttemptErrorStatus()`). `beginAttempt()` resets
///     it to 0 at the top of both production transport paths, and only a
///     >= 400 response sets it. **0 means that attempt got no HTTP response at
///     all.**
///   - `request` -- the whole-request latch
///     (`providers/common.lastErrorStatus()`). Cleared by `beginNewRequest()`,
///     whose only production call site runs once per turn and only at
///     `depth == 0`: never per round, and never for a sub-agent. So it is
///     sticky across every round of a turn and survives a round that
///     recovered.
pub const HttpStatusEvidence = struct {
    attempt: u16 = 0,
    request: u16 = 0,
};

/// Classify a failed model call as one of `StopFailureError`'s documented
/// tokens.
///
/// The error class is authoritative wherever zcode has a specific one,
/// because it already folded in body-text evidence the status alone does not
/// carry (a 400 whose body says "prompt is too long" is `RequestTooLarge`,
/// not a bare 400).
///
/// A status is read ONLY for the three classes that are deliberately
/// unspecific -- `HttpStatusCode` ("some 4xx we did not recognise"),
/// `HttpTransport` (a 5xx, or any failure that got no response) and
/// `CircuitBreakerOpen` (the retry stack gave up before trying). Every other
/// error returns without looking at either field, because an error raised
/// BEFORE any request went out -- a local allowlist refusal, a missing key, a
/// blocked base URL -- would otherwise inherit a stale code and report, say,
/// `rate_limit` for a config mistake.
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
pub fn stopFailureErrorFor(err: anyerror, status: HttpStatusEvidence) StopFailureError {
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
        // The two classes whose meaning really is "whatever the status said",
        // so the status has to be THIS attempt's and not the turn's.
        //
        // `HttpTransport` is both "a 5xx response" (`mapHttpStatusError`'s
        // `status_code >= 500` arm) and "there was no response at all": a curl
        // that failed to spawn, was killed by a signal, produced unparseable
        // output, or exited with a code `classifyCurlExit` does not recognise
        // all raise it with no status in hand. The whole-request latch is
        // sticky across rounds, so reading it here reported a turn whose round
        // 1 got a 429 and recovered, then died in curl in round 3, as
        // `rate_limit` -- a quota page for a network outage, and the exact
        // mislabel the fixed-token list exists to prevent. The per-attempt
        // value is 0 in that case, which degrades to the documented `unknown`.
        error.HttpStatusCode,
        error.HttpTransport,
        => statusToStopFailureError(status.attempt),
        // The breaker refuses at the top of the retry loop, BEFORE
        // `beginAttempt()` runs, so there is no attempt of its own to read.
        // The whole-request latch holds the statuses that opened the breaker,
        // which is the only evidence there is.
        error.CircuitBreakerOpen => statusToStopFailureError(status.request),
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

/// A real >= 400 response sets BOTH stashes in the same breath
/// (`providers/common.zig`'s `setLastErrorStatus` / `last_attempt_error_status`
/// pair on each transport path), so this is what the mapper actually sees when
/// the provider answered.
fn answered(status: u16) HttpStatusEvidence {
    return .{ .attempt = status, .request = status };
}

test "stopFailureErrorFor maps every provider error class zcode raises" {
    // A 429 is `rate_limit`. This is the exact case the parity scenario
    // pins: the hook payload must say `rate_limit`, not `RateLimited`.
    try testing.expectEqualStrings("rate_limit", stopFailureErrorFor(error.RateLimited, answered(429)).token());
    try testing.expectEqual(StopFailureError.authentication_failed, stopFailureErrorFor(error.AuthenticationFailed, answered(401)));
    try testing.expectEqual(StopFailureError.authentication_failed, stopFailureErrorFor(error.MissingApiKey, .{}));
    try testing.expectEqual(StopFailureError.billing_error, stopFailureErrorFor(error.InsufficientBalance, answered(402)));
    try testing.expectEqual(StopFailureError.model_not_found, stopFailureErrorFor(error.ModelNotFound, answered(404)));
    try testing.expectEqual(StopFailureError.max_output_tokens, stopFailureErrorFor(error.MaxTokensOverflow, answered(400)));
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.RequestTooLarge, answered(413)));
    // "For an HTTP 529 overloaded response, the value is server_error."
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.ServerOverloaded, answered(529)));
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.ServerOverloaded, answered(503)));
}

test "stopFailureErrorFor falls back to the HTTP status for zcode's unspecific error classes" {
    // `HttpStatusCode` is "some 4xx we did not recognise" and `HttpTransport`
    // covers 5xx plus any failure with no response, so the status is the only
    // evidence left.
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.HttpStatusCode, answered(400)));
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.HttpStatusCode, answered(422)));
    try testing.expectEqual(StopFailureError.authentication_failed, stopFailureErrorFor(error.HttpStatusCode, answered(403)));
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.HttpTransport, answered(500)));
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.CircuitBreakerOpen, answered(502)));
    // No status and no recognised class: the documented catch-all, not a guess.
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.HttpStatusCode, .{}));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.ConnectionRefused, .{}));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.DnsResolutionFailed, .{}));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.SslError, .{}));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.UrlPolicyDenied, .{}));
}

test "an error raised before any request went out ignores the stale HTTP status latch" {
    // `providers/common.lastErrorStatus()` is a process-wide latch, so a turn
    // that failed BEFORE sending anything still sees whatever code the last
    // real failure left behind. Reading it there would report a config
    // mistake as `rate_limit` on any session that had previously been
    // throttled -- the worst kind of wrong, because an operator's pager rule
    // would fire on it.
    const stale = HttpStatusEvidence{ .attempt = 429, .request = 429 };
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.ModelNotAllowed, stale));
    try testing.expectEqual(StopFailureError.invalid_request, stopFailureErrorFor(error.ModelNotAllowed, .{}));
    try testing.expectEqual(StopFailureError.authentication_failed, stopFailureErrorFor(error.MissingApiKey, stale));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.UrlPolicyDenied, stale));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.ConnectionRefused, answered(500)));
}

test "a transport failure with no response ignores an earlier round's status in the same turn" {
    // The mislabel this pins. ONE turn, three rounds: round 1 got a 429, the
    // retry stack recovered, round 3's curl died before any response arrived
    // (failed spawn / killed by signal / unparseable output / an exit code
    // `classifyCurlExit` does not recognise -- every one of those raises
    // `error.HttpTransport` with nothing in hand). The whole-request latch
    // still reads 429, because `beginNewRequest` clears it once per turn at
    // `depth == 0` -- never per round, and never at all for a sub-agent. So
    // the request latch must NOT decide this: paging someone for a quota
    // problem during a network outage is worse than saying `unknown`, which
    // is the token the docs reserve for exactly this.
    const stale_429_latch = HttpStatusEvidence{ .attempt = 0, .request = 429 };
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.HttpTransport, stale_429_latch));
    // Same for the other unspecific response-dependent class, and for any
    // stale code an operator has a matcher for.
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.HttpStatusCode, stale_429_latch));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.HttpTransport, .{ .attempt = 0, .request = 401 }));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.HttpTransport, .{ .attempt = 0, .request = 402 }));
    try testing.expectEqual(StopFailureError.unknown, stopFailureErrorFor(error.HttpTransport, .{ .attempt = 0, .request = 500 }));

    // And the inverse: this attempt's own status still decides, even when an
    // earlier round of the turn latched something else. A round that really
    // got throttled is still `rate_limit`.
    try testing.expectEqual(StopFailureError.rate_limit, stopFailureErrorFor(error.HttpTransport, .{ .attempt = 429, .request = 500 }));
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.HttpTransport, .{ .attempt = 503, .request = 429 }));

    // `CircuitBreakerOpen` is the one exception: the breaker refuses at the
    // top of the retry loop, before `beginAttempt()` runs, so it has no
    // attempt of its own and the request latch -- the failures that opened the
    // breaker -- is all there is.
    try testing.expectEqual(StopFailureError.rate_limit, stopFailureErrorFor(error.CircuitBreakerOpen, .{ .attempt = 0, .request = 429 }));
    try testing.expectEqual(StopFailureError.server_error, stopFailureErrorFor(error.CircuitBreakerOpen, .{ .attempt = 0, .request = 503 }));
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

test "bench-r19: exactly the documented events have no matcher support" {
    // The matcher table's "no matcher support | always fires on every
    // occurrence" rows, which are the ten listed together plus `CwdChanged`.
    const no_support = [_]Event{
        .user_prompt_submit,
        .post_tool_batch,
        .stop,
        .teammate_idle,
        .task_created,
        .task_completed,
        .worktree_create,
        .worktree_remove,
        .message_display,
        .cwd_changed,
    };
    for (no_support) |e| try testing.expect(!hasMatcherSupport(e));

    // Every other event in the enum DOES filter on its matcher, so nothing
    // here may silently widen: a hook that scopes itself with
    // `{"matcher": "startup"}` or `{"matcher": "rate_limit"}` has to keep
    // being filtered.
    inline for (@typeInfo(Event).@"enum".field_values) |v| {
        const e: Event = @fromBackingInt(@intCast(v));
        const listed = blk: {
            for (no_support) |n| {
                if (n == e) break :blk true;
            }
            break :blk false;
        };
        try testing.expectEqual(!listed, hasMatcherSupport(e));
    }

    // Spot-check the rows that gained an arm in `hooks.matchFieldFor`, since
    // this predicate is what decides whether that arm is ever consulted.
    try testing.expect(hasMatcherSupport(.session_start));
    try testing.expect(hasMatcherSupport(.notification));
    try testing.expect(hasMatcherSupport(.pre_compact));
    try testing.expect(hasMatcherSupport(.post_compact));
    try testing.expect(hasMatcherSupport(.setup));
    try testing.expect(hasMatcherSupport(.session_end));
    try testing.expect(hasMatcherSupport(.config_change));
    try testing.expect(hasMatcherSupport(.instructions_loaded));
    try testing.expect(hasMatcherSupport(.file_changed));
    try testing.expect(hasMatcherSupport(.stop_failure));
    try testing.expect(hasMatcherSupport(.subagent_start));
    try testing.expect(hasMatcherSupport(.subagent_stop));
    try testing.expect(hasMatcherSupport(.elicitation));
    try testing.expect(hasMatcherSupport(.elicitation_result));
    try testing.expect(hasMatcherSupport(.user_prompt_expansion));
    try testing.expect(hasMatcherSupport(.directory_added));
    try testing.expect(hasMatcherSupport(.pre_model_switch));
    try testing.expect(hasMatcherSupport(.post_model_switch));
    try testing.expect(hasMatcherSupport(.pre_skill_shell_command));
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

test "bench-r17: only the four quiet events produce no hook_started" {
    // "Some hook events, such as Notification, SessionEnd, PreCompact, and
    // PostCompact, never produce a hook_started event, even with this flag."
    try testing.expect(!emitsStartedEvent(.notification));
    try testing.expect(!emitsStartedEvent(.session_end));
    try testing.expect(!emitsStartedEvent(.pre_compact));
    try testing.expect(!emitsStartedEvent(.post_compact));

    try testing.expect(emitsStartedEvent(.session_start));
    try testing.expect(emitsStartedEvent(.setup));
    try testing.expect(emitsStartedEvent(.pre_tool_use));
    try testing.expect(emitsStartedEvent(.post_tool_use));
    try testing.expect(emitsStartedEvent(.stop));
}

test "bench-r17: the same four events get no synchronous hook_response" {
    // "...and emits hook_response only when a hook that runs in the
    // background finishes" -- so the synchronous runner emits none.
    try testing.expect(!emitsSyncResponseEvent(.notification));
    try testing.expect(!emitsSyncResponseEvent(.session_end));
    try testing.expect(!emitsSyncResponseEvent(.pre_compact));
    try testing.expect(!emitsSyncResponseEvent(.post_compact));

    try testing.expect(emitsSyncResponseEvent(.session_start));
    try testing.expect(emitsSyncResponseEvent(.pre_tool_use));
}
