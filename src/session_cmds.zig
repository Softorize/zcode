const std = @import("std");
const comptime_str = @import("core/comptime_str.zig");
const rng = @import("core/rng.zig");
const rt = @import("zcode_runtime");
const clock = @import("core/clock.zig");
const std_io = @import("core/std_io.zig");
const display_safe = @import("core/display_safe.zig");
const egress = @import("core/egress.zig");

const config_mod = @import("core/config.zig");
const agents_mod = @import("core/agents.zig");
const commands_mod = @import("core/commands.zig");
const shell_refs_mod = @import("core/command_shell_refs.zig");
const hooks_mod = @import("core/hooks.zig");
const logger_mod = @import("core/logger.zig");
const marketplace_mod = @import("core/marketplace.zig");
const plugins_mod = @import("core/plugins.zig");
const plugin_settings_mod = @import("core/plugin_settings.zig");
const plugin_policy_mod = @import("core/plugin_policy.zig");
const paths_mod = @import("core/paths.zig");
const security_mod = @import("core/security.zig");
const skills_mod = @import("core/skills.zig");
const trust_mod = @import("core/trust.zig");
const types = @import("core/types.zig");
const compaction = @import("core/compaction.zig");
const policy_mod = @import("policy/policy.zig");
const session_store = @import("session/store.zig");
const session_search = @import("core/session_search.zig");
const session_bundles = @import("session/bundles.zig");
const session_transcript = @import("session/transcript.zig");
const session_erase = @import("session/erase.zig");
const at_rest = @import("session/at_rest.zig");
const keychain_mod = @import("core/keychain.zig");
const mcp_client = @import("mcp/client.zig");
const browser_bridge_mod = @import("mcp/browser_bridge.zig");
const agent_runtime = @import("agent_runtime.zig");
const review_flow = @import("review_flow.zig");
const remote_daemon = @import("remote_daemon.zig");
const session_mgmt = @import("session_mgmt.zig");
const sdk_output = @import("sdk/output.zig");
const format_mod = @import("core/format.zig");
const coordinator_mode = @import("core/coordinator_mode.zig");

// --- Session lifecycle commands ---

pub fn cmdSessionList(allocator: std.mem.Allocator, store: *session_store.Store, cwd: []const u8, all_projects: bool, writer: anytype) !void {
    // sessions-storage-02/04: default to the CURRENT project's sessions
    // (mirroring the reference resume picker's same-project default);
    // `--all-projects`/`-a` shows every project bucket plus the legacy flat
    // directory instead.
    store.active_cwd = cwd;
    const sessions = if (all_projects) try store.listAllProjects() else try store.listForActiveProject();
    defer store.freeSessionEntries(sessions);

    if (sessions.len == 0) {
        try writer.writeAll("no sessions\n");
        return;
    }

    // Replace the raw "updated=<unix_ts>" dump with a human-readable
    // "updated Mon 13:30 (3h ago)" label. The absolute time comes from
    // formatBriefTimestamp (pass 105); the relative hint in parens
    // comes from formatRelativeTimeShort (pass 109). The pair gives
    // users both "when exactly" and "how fresh" at a glance without
    // forcing them to mentally decode a Unix timestamp.
    //
    // When the session has a human-readable label (set via /rename
    // and persisted as a sidecar file since pass 116), the label is
    // printed after the id so `/session list` becomes scannable
    // without having to remember nanosecond IDs.
    const now_ts: i64 = @intCast(clock.nowSeconds());
    for (sessions) |entry| {
        var label_buf: [32]u8 = undefined;
        var rel_buf: [32]u8 = undefined;
        const time_label = format_mod.formatBriefTimestamp(&label_buf, entry.updated_ts, now_ts);
        const rel = format_mod.formatRelativeTimeShort(&rel_buf, entry.updated_ts, now_ts);
        // Title precedence (Phase 11 sessions-06): a user-set label (via
        // /rename) always wins; otherwise the AI-generated title; otherwise
        // no title column. The AI title is a best-effort sidecar that may be
        // absent (offline / pre-feature sessions), so the read is swallowed.
        var ai_title_owned: ?[]u8 = null;
        defer if (ai_title_owned) |t| allocator.free(t);
        const raw_user_label = entry.label orelse blk: {
            ai_title_owned = store.readAiTitle(entry.id) catch null;
            break :blk ai_title_owned orelse "";
        };
        // Session titles are user-supplied via /rename or model-generated and
        // persisted in a sidecar file -- a hostile sidecar (or a plain typo
        // with a stray newline) used to corrupt the TSV row layout.
        const safe_user_label = try display_safe.sanitize(allocator, raw_user_label);
        defer allocator.free(safe_user_label);
        const user_label: []const u8 = safe_user_label;
        // Phase 11 sessions-07: per-session git branch, persisted as a sidecar
        // at session start. Sanitized before TSV display so a stray newline in
        // a branch name cannot corrupt the row layout. Absent for non-repo /
        // pre-feature sessions.
        const branch_raw = store.readBranch(entry.id) catch null;
        defer if (branch_raw) |b| allocator.free(b);
        var branch_safe_owned: ?[]u8 = null;
        defer if (branch_safe_owned) |b| allocator.free(b);
        const branch: []const u8 = if (branch_raw) |b| blk: {
            branch_safe_owned = try display_safe.sanitize(allocator, b);
            break :blk branch_safe_owned.?;
        } else "";
        if (user_label.len > 0) {
            if (time_label.len > 0 and rel.len > 0) {
                try writer.print("{s}\t{s}\tupdated={s} ({s})", .{ entry.id, user_label, time_label, rel });
            } else {
                try writer.print("{s}\t{s}\tupdated={d}", .{ entry.id, user_label, entry.updated_ts });
            }
        } else if (time_label.len > 0 and rel.len > 0) {
            try writer.print("{s}\tupdated={s} ({s})", .{ entry.id, time_label, rel });
        } else if (time_label.len > 0) {
            try writer.print("{s}\tupdated={s}", .{ entry.id, time_label });
        } else {
            try writer.print("{s}\tupdated={d}", .{ entry.id, entry.updated_ts });
        }
        if (branch.len > 0) {
            try writer.print("\tbranch={s}", .{branch});
        }
        // sessions-storage-04: cross-project hint, only shown in the
        // --all-projects view (the default view is already same-project, so
        // every entry there trivially matches `cwd`). Mirrors the reference
        // resume picker tagging out-of-project entries before showing them.
        if (all_projects) {
            if (entry.origin_cwd) |origin| {
                if (!std.mem.eql(u8, origin, cwd)) {
                    try writer.print("\tfrom={s}", .{origin});
                }
            }
        }
        try writer.writeAll("\n");
    }
}

/// Does `session_id` resolve to a transcript that is actually on disk?
///
/// `store.sessionPath` answers "where this session's transcript is, or would
/// be", so a non-existent result means the store has nothing under that id --
/// either it was never written, or (sessions-storage-04) the id is not unique
/// outside the current project and the cross-project scan refused to pick a
/// copy. Both are "there is nothing here to resume".
fn storedTranscriptExists(allocator: std.mem.Allocator, store: *session_store.Store, session_id: []const u8) bool {
    const path = store.sessionPath(session_id) catch return false;
    defer allocator.free(path);
    return if (std.Io.Dir.cwd().access(rt.io, path, .{})) |_| true else |_| false;
}

/// Resolve `arg` (an exact session id, a `.jsonl` transcript path, or a fuzzy
/// id/label term) against `store` -- same-project by default, every project's
/// bucket under `all_projects` -- exactly the way `cmdSessionResume` always
/// has: exact id first (the historical fast path), then a transcript file
/// path, then fuzzy by id/label, then multi-match disambiguation. Prints a
/// targeted error to stderr and returns `error.SessionNotFound` when nothing
/// resolves uniquely. Shared by `cmdSessionResume` and its `--print` analogue
/// (`runResumePrint`) so both apply identical matching rules. Caller owns the
/// returned id.
pub fn resolveResumeSubject(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    all_projects: bool,
    arg: []const u8,
) ![]u8 {
    // Exact-id fast path: a valid, existing session file resumes directly
    // (sessionPath's cross-project scan already finds one that lives in
    // a different project's bucket, regardless of `all_projects`).
    if (storedTranscriptExists(allocator, store, arg)) return allocator.dupe(u8, arg);

    // sessions, "Resume a session": `claude --resume <transcript-path>`
    // "Resumes the session stored in the .jsonl transcript file at that
    // absolute path". Checked BEFORE the fuzzy matcher, which would otherwise
    // see the id embedded in the filename and resume a same-named session in
    // the store instead of the file the caller actually named.
    if (session_transcript.isTranscriptPath(arg)) {
        return session_transcript.adopt(allocator, store, arg) catch |err| {
            const stderr = std_io.stderrWriter();
            const display = try formatDisplaySessionId(allocator, arg);
            defer allocator.free(display);
            switch (err) {
                error.MalformedTranscript => try stderr.print(
                    "error: session resume: '{s}' is not a readable transcript.\n  - Every line must be one JSON object, and a conversation row must carry a `message` object with `content`.\n  - Refusing to resume: continuing with part of the conversation missing would answer as if it had never happened.\n",
                    .{display},
                ),
                error.EmptyTranscript => try stderr.print(
                    "error: session resume: '{s}' holds no conversation to resume.\n  - Run `zcode --print \"<prompt>\"` to start a new session instead.\n",
                    .{display},
                ),
                else => try stderr.print(
                    "error: session resume: could not read the transcript '{s}' ({s}).\n",
                    .{ display, @errorName(err) },
                ),
            }
            return error.SessionNotFound;
        };
    }

    // Fuzzy fallback over the session list (id + label): same-project by
    // default, every project's bucket under --all-projects.
    const entries = if (all_projects) try store.listAllProjects() else try store.listForActiveProject();
    defer store.freeSessionEntries(entries);

    const candidates = try allocator.alloc(session_search.Candidate, entries.len);
    defer allocator.free(candidates);
    for (entries, 0..) |e, i| {
        candidates[i] = .{ .id = e.id, .label = e.label orelse "" };
    }

    const target = try session_search.resolveResumeTarget(allocator, candidates, arg);
    switch (target) {
        .exact, .single => |id| {
            // The listing walks every project bucket under --all-projects, so
            // it sees a hand-copied duplicate as two separate rows with the
            // same id and matches the first of them exactly. `sessionPath`
            // deliberately refuses that id -- sessions, "Resume by session ID
            // or name": the cross-project search "resolves the ID only when
            // exactly one other project holds a transcript with messages for
            // it, so a hand-copied duplicate makes Claude Code report
            // not-found rather than resume an arbitrary copy". Routing around
            // the refusal here would be worse than the bug it fixes: the id
            // would resume with its history silently empty. So the match only
            // stands when the store can say which file it is.
            if (!storedTranscriptExists(allocator, store, id)) {
                const stderr = std_io.stderrWriter();
                const display = try formatDisplaySessionId(allocator, id);
                defer allocator.free(display);
                try stderr.print(
                    "error: session resume: '{s}' does not name one transcript to resume.\n  - More than one project holds a transcript under that id, or the only one that does holds no conversation.\n  - Refusing to resume: picking a copy would answer from a conversation you did not name.\n  - Pass the transcript path instead: `zcode --resume <path-to-.jsonl>`.\n",
                    .{display},
                );
                return error.SessionNotFound;
            }
            return allocator.dupe(u8, id);
        },
        .multiple => |ids| {
            defer allocator.free(ids);
            const stderr = std_io.stderrWriter();
            try stderr.print("error: session resume: multiple sessions match '{s}':\n", .{arg});
            for (ids) |id| {
                var matched_label: []const u8 = "";
                for (entries) |e| {
                    if (std.mem.eql(u8, e.id, id)) {
                        matched_label = e.label orelse "";
                        break;
                    }
                }
                if (matched_label.len > 0) {
                    try stderr.print("      {s}  {s}\n", .{ id, matched_label });
                } else {
                    try stderr.print("      {s}\n", .{id});
                }
            }
            try stderr.writeAll("  - Re-run with a full session id to pick one.\n");
            return error.SessionNotFound;
        },
        .none => {
            const stderr = std_io.stderrWriter();
            const display = try formatDisplaySessionId(allocator, arg);
            defer allocator.free(display);
            try stderr.print("error: session resume: no such session '{s}'.\n", .{display});
            const n = @min(entries.len, 3);
            if (n > 0) {
                try stderr.writeAll("  - Most recent sessions:\n");
                for (entries[0..n]) |e| {
                    try stderr.print("      {s}\n", .{e.id});
                }
                try stderr.writeAll("  - Or run `zcode session list` for the full list.\n");
            } else {
                try stderr.writeAll("  - You have no saved sessions yet; run `zcode` to start one.\n");
            }
            return error.SessionNotFound;
        },
    }
}

pub fn cmdSessionResume(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    subject: ?[]const u8,
    writer: anytype,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
    all_projects: bool,
    fork_session: bool,
) !void {
    // sessions-storage-02/04: resolve everything below (the no-arg listing,
    // the fuzzy fallback, and the eventual resume itself) against the
    // current project's bucket by default.
    store.active_cwd = cwd;

    // No argument: print the session list with a resume hint. The CLI does
    // not host the interactive picker (that lives in the REPL); listing the
    // ids is the most useful no-arg behavior here.
    const arg = subject orelse {
        try cmdSessionList(allocator, store, cwd, all_projects, writer);
        try writer.writeAll("\nUse `zcode session resume <id-or-term>` to resume one.\n");
        return;
    };

    // Resolve the argument to a concrete session id: exact id first (the
    // historical fast path), then fuzzy by id/label.
    const session_id = try resolveResumeSubject(allocator, store, all_projects, arg);
    defer allocator.free(session_id);

    try writer.print("resumed session {s}\n", .{session_id});

    // sessions-storage-04: cross-project resume warning.
    try warnIfCrossProjectResume(store, session_id, cwd, writer);

    // Coordinator-mode reconciliation (remote-server-01): if the session was
    // saved running in a different mode than the live env gate, flip the env to
    // match the resumed session and surface a one-line warning. A missing
    // sidecar (pre-feature / never-coordinator session) reconciles to "normal".
    // Checked against the ORIGINAL session id -- a --fork-session copy below
    // does not carry sidecars (only the conversation itself), so this must
    // read the mode of the session actually being continued.
    {
        const stored_mode = store.readMode(session_id) catch null;
        defer if (stored_mode) |m| allocator.free(m);
        const stored = stored_mode orelse coordinator_mode.MODE_NORMAL;
        if (coordinator_mode.matchSessionMode(stored)) |warning| {
            try writer.print("{s}\n", .{warning});
        }
    }

    // sessions-storage-12: `--fork-session` branches into a NEW session id
    // before the runtime is built (see the doc comment on
    // session_mgmt.HeadlessCaps) instead of mutating the resumed session's
    // own transcript -- the original stays exactly as it was.
    const effective_session_id = try resolveForkTarget(allocator, store, session_id, fork_session, writer);
    defer allocator.free(effective_session_id);

    return session_mgmt.resumeSessionInteractive(allocator, cwd, cfg, policy, audit, store, mcp, browser, effective_session_id, null, writer, auto_approve_high, strict, yolo_mode, initial_agent);
}

/// sessions-storage-04: print a one-line warning when `session_id`'s
/// recorded origin cwd differs from the directory it is being resumed from
/// -- mirrors the reference's `checkCrossProjectResume`, which warns before
/// entering a session that did not start in the current directory. Silent
/// when the origin is unknown (a legacy session, or one that was never
/// written to with a known cwd) or matches `cwd`. Exposed separately from
/// `cmdSessionResume` so it is testable without entering the interactive
/// REPL loop that command hands off to.
pub fn warnIfCrossProjectResume(
    store: *session_store.Store,
    session_id: []const u8,
    cwd: []const u8,
    writer: anytype,
) !void {
    const origin = store.readOrigin(session_id) catch null;
    defer if (origin) |o| store.allocator.free(o);
    const o = origin orelse return;
    if (cwd.len == 0 or o.len == 0 or std.mem.eql(u8, o, cwd)) return;
    try writer.print(
        "note: session {f} was started from a different project ({f}); resuming it from {f}.\n",
        .{ display_safe.text(session_id), display_safe.text(o), display_safe.text(cwd) },
    );
}

/// sessions-storage-12: resolve a `--fork-session` request against an
/// already-resolved `session_id`. When `fork_session` is true, copies the
/// session into a NEW id (via `session_bundles.forkSession`) -- leaving
/// `session_id`'s own `.jsonl` completely untouched -- and returns that new
/// id; otherwise returns an owned copy of `session_id` unchanged. Exposed
/// separately from `cmdSessionResume`/`cmdSessionContinue` so the fork
/// behavior is testable without entering the interactive REPL loop those
/// commands hand off to. Caller owns the result.
pub fn resolveForkTarget(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    session_id: []const u8,
    fork_session: bool,
    writer: anytype,
) ![]u8 {
    if (!fork_session) return allocator.dupe(u8, session_id);

    var forked = try session_bundles.forkSession(allocator, store, session_id, null);
    defer forked.deinit(allocator);
    try writer.print(
        "--fork-session: forked session {s} into new session {s}; the original is untouched.\n",
        .{ forked.source_session_id, forked.session_id },
    );
    return allocator.dupe(u8, forked.session_id);
}

/// sessions-storage-12: resolve `--continue`'s implicit target -- the most
/// recent session in the current project by default (every project's most
/// recent under `all_projects`) -- returning null when there is no previous
/// session (mirrors `cmdSessionContinue`'s own "no previous sessions,
/// starting new session" branch). Caller owns a non-null result.
pub fn resolveContinueTarget(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    all_projects: bool,
) !?[]u8 {
    const sessions = if (all_projects) try store.listAllProjects() else try store.listForActiveProject();
    defer store.freeSessionEntries(sessions);
    if (sessions.len == 0) return null;
    return @as(?[]u8, try allocator.dupe(u8, sessions[0].id));
}

/// cli-headless-02/05: the three human-readable notices every resume prints
/// -- `resumed session <id>`, the cross-project warning, and the
/// coordinator-mode reconciliation note. Factored out of `runResumePrint` so
/// the stream-json resume path (which hands the session to the live
/// transport runner rather than answering the turn here) prints exactly the
/// same notices, and so a caller can route them to a writer that is NOT the
/// NDJSON stdout. `writer` is prose-only: never pass it the same writer the
/// SDK `result`/`system:init` lines go to.
pub fn printResumeNotices(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    session_id: []const u8,
    cwd: []const u8,
    writer: anytype,
) !void {
    try writer.print("resumed session {s}\n", .{session_id});
    try warnIfCrossProjectResume(store, session_id, cwd, writer);

    const stored_mode = store.readMode(session_id) catch null;
    defer if (stored_mode) |m| allocator.free(m);
    const stored = stored_mode orelse coordinator_mode.MODE_NORMAL;
    if (coordinator_mode.matchSessionMode(stored)) |warning| {
        try writer.print("{s}\n", .{warning});
    }
}

/// sessions-storage-12: the `--print` analogue of `resumeSessionInteractive`
/// -- answers exactly one more prompt against an already-resolved
/// `session_id` (applying `--fork-session` first, so a fork leaves the
/// original untouched) without ever opening the interactive REPL, which is
/// wrong for a `--print` caller that has no attached terminal to read from.
/// `writer` receives the same diagnostic lines the interactive path prints
/// (`resumed session ...`, the cross-project warning, the coordinator-mode
/// reconciliation note, and `--fork-session`'s "forked ... into ..." note)
/// before the caller renders the returned result. Caller owns the result
/// (free via `session_mgmt.freeHeadlessResult`).
///
/// cli-headless-02: `writer` is for PROSE only. Passing it the same stdout
/// the `--output-format json` result object is written to is what made
/// `--print --continue --output-format json` emit `resumed session <id>`
/// ahead of the object and fail `jq`. Under any SDK transport the caller
/// must pass a stderr-backed writer.
pub fn runResumePrint(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    session_id: []const u8,
    prompt: []const u8,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    fork_session: bool,
    writer: anytype,
    /// "the run prints each turn's result with the default `text` output":
    /// receives the result of every turn that ran before the one returned,
    /// which is non-empty only when finished background work started another
    /// turn. Freed with `session_mgmt.freeHeadlessPriorTexts`.
    prior_texts_out: *[][]u8,
) !sdk_output.Result {
    store.active_cwd = cwd;

    try printResumeNotices(allocator, store, session_id, cwd, writer);

    // sessions-storage-12: `--fork-session` branches into a NEW session id
    // BEFORE the prompt is answered, so the answer lands on the fork and the
    // original session's `.jsonl` is never appended to.
    const effective_session_id = try resolveForkTarget(allocator, store, session_id, fork_session, writer);
    defer allocator.free(effective_session_id);

    return session_mgmt.runHeadlessResumeResult(allocator, cwd, cfg, policy, audit, store, mcp, browser, effective_session_id, prompt, auto_approve_high, strict, yolo_mode, prior_texts_out);
}

pub fn cmdSessionContinue(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    initial_prompt: ?[]const u8,
    writer: anytype,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
    all_projects: bool,
    fork_session: bool,
) !void {
    // sessions-storage-02: `--continue` picks up the most recent session in
    // the CURRENT project by default (matching --resume's default); pass
    // --all-projects to consider every project's most recent session.
    store.active_cwd = cwd;
    const sessions = if (all_projects) try store.listAllProjects() else try store.listForActiveProject();
    defer store.freeSessionEntries(sessions);

    if (sessions.len == 0) {
        try writer.writeAll("no previous sessions, starting new session\n");
        return session_mgmt.runInteractive(allocator, cwd, cfg, policy, audit, store, mcp, browser, auto_approve_high, strict, yolo_mode, initial_prompt, initial_agent, null);
    }

    const latest_id = sessions[0].id;
    try writer.print("resuming session {s}\n", .{latest_id});

    // sessions-storage-12: see the identical comment in cmdSessionResume.
    const effective_session_id = try resolveForkTarget(allocator, store, latest_id, fork_session, writer);
    defer allocator.free(effective_session_id);

    return session_mgmt.resumeSessionInteractive(allocator, cwd, cfg, policy, audit, store, mcp, browser, effective_session_id, initial_prompt, writer, auto_approve_high, strict, yolo_mode, initial_agent);
}

/// Render `session_id` for display in an error message. Replaces
/// control characters (incl. '\n'/'\t') with their `\xHH` escapes
/// so a user's bogus id containing a newline does not rewrap the
/// terminal output across lines, and truncates very long ids with
/// an `...(NNN chars)` tail so the message stays on one readable
/// line. Caller owns the returned slice.
fn formatDisplaySessionId(allocator: std.mem.Allocator, session_id: []const u8) ![]u8 {
    const max_visible = 60;
    var out = std_io.StringBuilder.init(allocator);
    errdefer out.deinit();
    const visible = @min(session_id.len, max_visible);
    for (session_id[0..visible]) |b| {
        if (b < 0x20 or b == 0x7f) {
            try out.writer().print("\\x{x:0>2}", .{b});
        } else {
            try out.append(b);
        }
    }
    if (session_id.len > max_visible) {
        try out.writer().print("...({d} chars total)", .{session_id.len});
    }
    return out.toOwnedSlice();
}

/// Shared early-validation for every session-by-id command. Rejects an
/// invalid or missing session id before the handler starts allocating
/// work, so a typo produces a clean "no such session '...'" line on
/// stderr instead of bubbling up `error: FileNotFound (provider=...,
/// model=...)` from load() deep in the stack. On success the caller
/// owns the returned absolute path and must `allocator.free(...)` it.
pub fn assertSessionExists(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    session_id: []const u8,
    cmd_name: []const u8,
) ![]u8 {
    const path = store.sessionPath(session_id) catch |err| {
        const stderr = std_io.stderrWriter();
        const display = try formatDisplaySessionId(allocator, session_id);
        defer allocator.free(display);
        try stderr.print(
            "error: {s}: invalid session id '{s}': {s}\n  - Run `zcode session list` for valid IDs.\n",
            .{ cmd_name, display, @errorName(err) },
        );
        return error.InvalidSessionId;
    };
    errdefer allocator.free(path);
    std.Io.Dir.cwd().access(rt.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            const stderr = std_io.stderrWriter();
            const display = try formatDisplaySessionId(allocator, session_id);
            defer allocator.free(display);
            try stderr.print(
                "error: {s}: no such session '{s}'.\n  - Run `zcode session list` to see available IDs.\n",
                .{ cmd_name, display },
            );
            return error.SessionNotFound;
        },
        else => return err,
    };
    return path;
}

pub fn cmdSessionCompact(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    store: *session_store.Store,
    subject: ?[]const u8,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;
    const path = try assertSessionExists(allocator, store, session_id, "session compact");
    allocator.free(path);

    var loaded = try store.load(session_id);
    defer loaded.deinit(allocator);

    const budget = types.BudgetPlan.init(
        cfg.model_context_window,
        cfg.reserved_output_tokens,
        cfg.reserved_reasoning_tokens,
    );

    var result = try compaction.maybeCompact(allocator, loaded.history, budget, null, "");
    defer result.deinit(allocator);

    if (!result.did_compact) {
        try writer.print("session {s} does not require compaction\n", .{session_id});
        return;
    }

    // CLI compaction re-snapshots an existing session; no live cwd to
    // record, so pass "" for the origin breadcrumb (sessions-04).
    //
    // The snapshot written is the compaction result with the loaded session's
    // structured stores carried across: the TodoWrite list and sticky skill
    // activation are not conversation, and a compaction result cannot speak
    // for them. Without the carry this command persisted empty buckets, so
    // compacting a session from the CLI erased its todo list ON DISK -- the
    // one loss a later `--resume` cannot undo. `carryStructuredStores` borrows
    // from `loaded`, which outlives the append.
    var out_snapshot = compaction.carryStructuredStores(result.snapshot, &loaded.snapshot);
    try store.appendSnapshot(session_id, &out_snapshot, result.conversation_summary, "");
    try writer.print("session {s} compacted hash={x}\n", .{ session_id, result.summary_hash });
}

pub fn cmdSessionExport(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    subject: ?[]const u8,
    markdown: bool,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;
    const vpath = try assertSessionExists(allocator, store, session_id, "session export");
    allocator.free(vpath);

    var loaded = try store.load(session_id);
    defer loaded.deinit(allocator);
    protectExportFile();
    // Records from 0.12.117 and earlier open, but were never bound to their
    // session and position: say so, once, without touching stdout.
    if (loaded.integrity.unbound > 0) {
        std_io.stderrWriter().print(
            "note: session {s}: {d} record(s) predate record binding (written by zcode 0.12.117 or earlier); they are exported, but moving or reordering them could not be detected.\n",
            .{ session_id, loaded.integrity.unbound },
        ) catch {};
    }

    if (markdown) {
        const session_export_md = @import("core/session_export_md.zig");
        // Prefer the first user prompt as the document title (sessions-05),
        // falling back to the session id when there is no prompt.
        var title: []const u8 = if (loaded.id.len > 0) loaded.id else "session";
        for (loaded.history) |turn| {
            if (turn.role == .user) {
                const trimmed = std.mem.trim(u8, turn.content, " \t\r\n");
                if (trimmed.len > 0) title = trimmed;
                break;
            }
        }
        const md = try session_export_md.toMarkdown(allocator, title, loaded.history);
        defer allocator.free(md);
        try writer.print("{s}\n", .{md});
        return;
    }

    const JsonTurn = struct {
        role: []const u8,
        content: []const u8,
        timestamp: i64,
    };

    const turns = try allocator.alloc(JsonTurn, loaded.history.len);
    defer allocator.free(turns);

    for (loaded.history, 0..) |turn, idx| {
        turns[idx] = .{
            .role = types.roleToString(turn.role),
            .content = turn.content,
            .timestamp = turn.timestamp,
        };
    }

    try writer.print("{f}\n", .{std.json.fmt(.{
        .session_id = loaded.id,
        .conversation_summary = loaded.conversation_summary,
        .history = turns,
        .snapshot = .{
            .facts = loaded.snapshot.facts,
            .decisions = loaded.snapshot.decisions,
            .open_tasks = loaded.snapshot.open_tasks,
            .file_focus = loaded.snapshot.file_focus,
            .recent_tool_outcomes = loaded.snapshot.recent_tool_outcomes,
            .handoff_summary = loaded.snapshot.handoff_summary,
        },
    }, .{})});
}

pub fn cmdSessionCheckpoint(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    store: *session_store.Store,
    subject: ?[]const u8,
    label: ?[]const u8,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;

    // Verify the session exists before we start allocating a
    // checkpoint bundle. A missing ID used to surface as an opaque
    // "error: FileNotFound" from saveCheckpoint deep in the tree;
    // name the ID up front and point at `session list`.
    const path = store.sessionPath(session_id) catch |err| {
        const stderr = std_io.stderrWriter();
        const display = try formatDisplaySessionId(allocator, session_id);
        defer allocator.free(display);
        try stderr.print(
            "error: session checkpoint: invalid session id '{s}': {s}\n  - Run `zcode session list` for valid IDs.\n",
            .{ display, @errorName(err) },
        );
        return error.InvalidSessionId;
    };
    defer allocator.free(path);
    std.Io.Dir.cwd().access(rt.io, path, .{}) catch |err| {
        if (err == error.FileNotFound) {
            const stderr = std_io.stderrWriter();
            const display = try formatDisplaySessionId(allocator, session_id);
            defer allocator.free(display);
            try stderr.print(
                "error: session checkpoint: no such session '{s}'.\n  - Run `zcode session list` to see available IDs.\n",
                .{display},
            );
            return error.SessionNotFound;
        }
        return err;
    };

    var saved = try session_bundles.saveCheckpoint(allocator, store, cwd, session_id, label);
    defer saved.deinit(allocator);
    const safe_label = try display_safe.sanitize(allocator, saved.label);
    defer allocator.free(safe_label);
    try writer.print("checkpoint saved\tid={s}\tlabel={s}\tpath={s}\n", .{ saved.id, safe_label, saved.path });
}

pub fn cmdSessionCheckpoints(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    subject: ?[]const u8,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;
    const vpath = try assertSessionExists(allocator, store, session_id, "session checkpoints");
    allocator.free(vpath);
    const checkpoints = try session_bundles.listCheckpointsForStore(allocator, store, session_id);
    defer session_bundles.freeCheckpointEntries(allocator, checkpoints);

    if (checkpoints.len == 0) {
        try writer.print("no checkpoints for {s}\n", .{session_id});
        return;
    }

    for (checkpoints) |entry| {
        const safe_label = try display_safe.sanitize(allocator, entry.label);
        defer allocator.free(safe_label);
        try writer.print("{s}\tlabel={s}\tcreated={d}\tpath={s}\n", .{ entry.id, safe_label, entry.created_ts, entry.path });
    }
}

pub fn cmdSessionShare(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    subject: ?[]const u8,
    label: ?[]const u8,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;
    const vpath = try assertSessionExists(allocator, store, session_id, "session share");
    allocator.free(vpath);
    var saved = try session_bundles.shareSession(allocator, store, session_id, label);
    defer saved.deinit(allocator);
    const safe_label = try display_safe.sanitize(allocator, saved.label);
    defer allocator.free(safe_label);
    try writer.print("share bundle saved\tid={s}\tlabel={s}\tpath={s}\n", .{ saved.id, safe_label, saved.path });
    // A share bundle exists to be handed to someone, so it is deliberately
    // NOT sealed with the session key. Say so where it cannot break a script
    // parsing the line above.
    std_io.stderrWriter().writeAll(
        "note: the share bundle is a plaintext copy of the whole conversation (mode 0600, not encrypted).\n" ++
            "  Delete it when it is no longer needed; `zcode session delete <id>` removes it with the session.\n",
    ) catch {};
}

/// An export is a deliberate plaintext copy of the conversation. When it is
/// being written to a file the shell just created (`> session.json`), make
/// that file owner-only, and say so; a file being appended to is someone
/// else's to protect, so it is only mentioned.
fn protectExportFile() void {
    if (@import("builtin").os.tag == .windows) return;
    const out = std.Io.File.stdout();
    const st = out.stat(rt.io) catch return;
    if (st.kind != .file) return;
    const stderr = std_io.stderrWriter();
    if (st.size == 0) {
        out.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch {};
        stderr.writeAll("note: the export is a plaintext copy of the conversation; the file was made owner-only (0600).\n") catch {};
    } else {
        stderr.writeAll("note: the export is a plaintext copy of the conversation; protect or delete the file it is written to.\n") catch {};
    }
}

/// `zcode session delete <id> | --all | --older-than <days>` -- erase a
/// session and every trace of it (see `session/erase.zig` for the
/// inventory). Nothing is deleted without `--yes`: without it, the command
/// says what it would remove and fails with `error.ConfirmationRequired`.
pub fn cmdSessionDelete(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    subject: ?[]const u8,
    all: bool,
    older_than_days: ?u32,
    assume_yes: bool,
    writer: anytype,
) !void {
    const stderr = std_io.stderrWriter();
    const modes = @as(u8, @intFromBool(subject != null)) + @intFromBool(all) + @intFromBool(older_than_days != null);
    if (modes != 1) {
        try stderr.writeAll(
            "error: session delete: name exactly one of <session-id>, --all, or --older-than <days>.\n" ++
                "  Usage: zcode session delete <session-id> --yes\n" ++
                "         zcode session delete --all --yes\n" ++
                "         zcode session delete --older-than <days> --yes\n",
        );
        return error.UsageErrorReported;
    }

    if (subject) |id| {
        session_store.validateSessionId(id) catch {
            const display = try formatDisplaySessionId(allocator, id);
            defer allocator.free(display);
            try stderr.print("error: session delete: invalid session id '{s}'.\n  - Run `zcode session list --all-projects` for valid IDs.\n", .{display});
            return error.InvalidSessionId;
        };
        if (!session_erase.sessionExists(allocator, store, id)) {
            const display = try formatDisplaySessionId(allocator, id);
            defer allocator.free(display);
            try stderr.print("error: session delete: no such session '{s}'.\n  - Run `zcode session list --all-projects` to see available IDs.\n", .{display});
            return error.SessionNotFound;
        }
    }

    if (!assume_yes) {
        if (subject) |id| {
            try stderr.print("session delete: this permanently removes session {s}: its transcript and sidecars, checkpoints, tool output, notes, cost record, share bundles made from it, and its prompt-history lines.\n", .{id});
        } else if (all) {
            try stderr.writeAll("session delete --all: this permanently removes EVERY session, checkpoint, share bundle, spilled tool output, the prompt history and the cost log under the zcode home.\n");
        } else {
            try stderr.print("session delete --older-than {d}: this permanently removes every session last written more than {d} day(s) ago, with all of its traces, and older prompt-history, cost-log and tool-output entries.\n", .{ older_than_days.?, older_than_days.? });
        }
        try stderr.writeAll("  Re-run with --yes to delete.\n");
        return error.ConfirmationRequired;
    }

    var report: session_erase.Report = .{};
    if (subject) |id| {
        session_erase.eraseSession(allocator, store, id, &report) catch |err| switch (err) {
            error.SessionNotFound => return err,
            else => return err,
        };
        if (report.spared_live > 0) {
            try stderr.print("error: session delete: session {s} is open in another zcode process (or liveness cannot be checked); close it and re-run.\n", .{id});
            return error.SessionLive;
        }
        try writer.print("deleted session {s}\tfiles={d}\thistory_entries={d}\n", .{ id, report.files, report.history_entries });
    } else if (all) {
        session_erase.eraseAll(allocator, store, &report) catch |err| switch (err) {
            error.SessionsLive => {
                try stderr.print("error: session delete --all: {d} session(s) are open in other zcode processes; close them and re-run.\n", .{report.spared_live});
                return error.SessionLive;
            },
            else => return err,
        };
        try writer.print("deleted {d} session(s)\tfiles={d}\n", .{ report.sessions, report.files });
    } else {
        try session_erase.eraseOlderThan(allocator, store, older_than_days.?, &report);
        try writer.print("deleted {d} session(s) older than {d} day(s)\tfiles={d}\thistory_entries={d}\tspared_live={d}\n", .{ report.sessions, older_than_days.?, report.files, report.history_entries, report.spared_live });
    }
    if (report.unattributed_history > 0) {
        try stderr.print(
            "note: {d} transcript(s) could not be read (no key for them), so their prompt-history lines could not be told apart from others in the same project.\n  Remove those with `zcode project purge <path> --yes` or `zcode session delete --all --yes`.\n",
            .{report.unattributed_history},
        );
    }
    if (report.errors > 0) {
        try stderr.print("warning: session delete: {d} file(s) could not be removed.\n", .{report.errors});
    }
    try stderr.writeAll(
        "note: the audit log (~/.zcode/logs/audit-*.jsonl) is not edited by erasure: it is HMAC-chained and expires after audit_retention_days.\n",
    );
    if (report.errors > 0) return error.PartialErase;
}

/// `zcode session rotate-key --yes [--replace-lost-key]`.
pub fn cmdSessionRotateKey(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    assume_yes: bool,
    replace_lost: bool,
    writer: anytype,
) !void {
    const stderr = std_io.stderrWriter();
    // ZCODE_SESSION_KEY wins over the keychain at load time, so rotating the
    // keychain entry while the env var is set would be a silent no-op.
    if (@import("core/env.zig").getenv(at_rest.session_key_env)) |raw| {
        if (std.mem.trim(u8, raw, " \t\r\n").len > 0) {
            try stderr.writeAll(
                "Refusing to rotate: ZCODE_SESSION_KEY is set and wins over the keychain at load time.\n" ++
                    "Rotation would not change the active key. Unset the env var first, or rotate the env value directly.\n",
            );
            return error.SessionKeyFromEnvironment;
        }
    }
    if (store.keyring == null and !replace_lost) {
        try stderr.writeAll(
            "error: session rotate-key: no session key is loaded.\n" ++
                "  - If the key was lost and the sessions sealed under it are to be abandoned, re-run with --replace-lost-key --yes.\n",
        );
        return error.SessionKeyMissing;
    }
    if (!assume_yes) {
        if (store.keyring == null) {
            try stderr.writeAll(
                "session rotate-key --replace-lost-key: this creates a NEW session key in place of the lost one.\n" ++
                    "  Everything sealed under the lost key stays on disk and stays unreadable unless that key is restored.\n",
            );
        } else {
            try stderr.writeAll(
                "session rotate-key: this creates a new session key for everything written from now on.\n" ++
                    "  The current key is kept in the keyring, so existing sessions stay readable.\n",
            );
        }
        try stderr.writeAll("  Re-run with --yes to rotate.\n");
        return error.ConfirmationRequired;
    }

    keychain_mod.last_store = null;
    const result = try session_store.Store.rotateSessionKey(allocator, store.zcode_home, store.keyring, replace_lost);
    const where = keychain_mod.lastStoreName();
    try writer.print("Session key rotated. New key id {s}, stored in {s}.\n", .{ &result.new_id, where });
    if (result.old_id) |old| {
        try writer.print("The previous key (id {s}) is kept, so sessions written under it stay readable.\n", .{&old});
    } else {
        try writer.writeAll("No previous key was available; items sealed under the lost key remain unreadable.\n");
    }
}

pub fn cmdSessionImport(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    subject: ?[]const u8,
    writer: anytype,
) !void {
    const bundle_ref = subject orelse {
        const stderr = std_io.stderrWriter();
        try stderr.writeAll(
            "error: session import: missing bundle reference.\n" ++
                "  Usage: zcode session import <path-to-bundle.json>\n" ++
                "         zcode session import <https://share-url>\n",
        );
        return error.MissingSessionId;
    };

    // For local file references (not URLs), verify the file exists
    // before we kick off the import pipeline. A typo or wrong cwd
    // otherwise surfaces as an opaque "error: FileNotFound" deep in
    // session_bundles. Print a targeted message naming the path.
    if (!isRemoteBundleRef(bundle_ref)) {
        const stat = std.Io.Dir.cwd().statFile(rt.io, bundle_ref, .{}) catch |err| {
            const stderr = std_io.stderrWriter();
            switch (err) {
                error.FileNotFound => try stderr.print(
                    "error: session import: no such file: {s}\n",
                    .{bundle_ref},
                ),
                error.AccessDenied => try stderr.print(
                    "error: session import: permission denied reading {s}\n",
                    .{bundle_ref},
                ),
                else => try stderr.print(
                    "error: session import: cannot read {s} ({s}).\n",
                    .{ bundle_ref, @errorName(err) },
                ),
            }
            return error.BundleReadFailed;
        };
        if (stat.kind == .directory) {
            const stderr = std_io.stderrWriter();
            try stderr.print(
                "error: session import: path is a directory, expected a bundle file: {s}\n",
                .{bundle_ref},
            );
            return error.BundleReadFailed;
        }
    }

    const session_id = (if (isRemoteBundleRef(bundle_ref)) blk: {
        const temp_path = try writeTempBundle(allocator, bundle_ref);
        defer allocator.free(temp_path);
        defer std.Io.Dir.cwd().deleteFile(rt.io, temp_path) catch {};
        break :blk session_bundles.importBundleFile(allocator, store, temp_path);
    } else session_bundles.importBundleFile(allocator, store, bundle_ref)) catch |err| {
        // Distinguish JSON-parse failures from schema-shape failures
        // so the user gets an actionable message instead of the
        // generic "error: SyntaxError". Everything below is a user
        // error (bad file), not an internal bug.
        const stderr = std_io.stderrWriter();
        switch (err) {
            error.SyntaxError, error.UnexpectedToken, error.UnexpectedEndOfInput => try stderr.print(
                "error: session import: {s} is not valid JSON.\n  - Check the file was produced by `zcode session export`.\n",
                .{bundle_ref},
            ),
            error.InvalidBundle => try stderr.print(
                "error: session import: {s} is valid JSON but not a zcode session bundle.\n  - Expected top-level object with `history` array + `snapshot` object.\n  - Check the file was produced by `zcode session export`.\n",
                .{bundle_ref},
            ),
            else => try stderr.print(
                "error: session import: failed to import {s} ({s}).\n",
                .{ bundle_ref, @errorName(err) },
            ),
        }
        return error.BundleReadFailed;
    };
    defer allocator.free(session_id);
    try writer.print("imported session bundle into session {s}\n", .{session_id});
}

pub fn cmdSessionUndo(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    store: *session_store.Store,
    subject: ?[]const u8,
    checkpoint_id: ?[]const u8,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;
    const vpath = try assertSessionExists(allocator, store, session_id, "session undo");
    allocator.free(vpath);
    var restored = session_bundles.undoToCheckpoint(allocator, store, cwd, session_id, checkpoint_id) catch |err| switch (err) {
        error.CheckpointNotFound => {
            const stderr = std_io.stderrWriter();
            if (checkpoint_id) |label| {
                try stderr.print(
                    "error: session undo: no checkpoint '{s}' on session '{s}'.\n  - Run `zcode session checkpoints {s}` to see available labels.\n",
                    .{ label, session_id, session_id },
                );
            } else {
                try stderr.print(
                    "error: session undo: session '{s}' has no checkpoints to undo to.\n  - Create one first with `zcode session checkpoint {s}`.\n",
                    .{ session_id, session_id },
                );
            }
            return error.CheckpointNotFound;
        },
        else => return err,
    };
    defer restored.deinit(allocator);
    if (restored.backup_checkpoint_id) |backup_id| {
        try writer.print(
            "restored checkpoint {s} into new session {s}\tbackup={s}\n",
            .{ restored.checkpoint_id, restored.session_id, backup_id },
        );
    } else {
        try writer.print("restored checkpoint {s} into new session {s}\n", .{ restored.checkpoint_id, restored.session_id });
    }
}

pub fn cmdSessionRestore(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    store: *session_store.Store,
    subject: ?[]const u8,
    checkpoint_id: ?[]const u8,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;
    const vpath = try assertSessionExists(allocator, store, session_id, "session restore");
    allocator.free(vpath);
    var restored = session_bundles.undoToCheckpoint(allocator, store, cwd, session_id, checkpoint_id) catch |err| switch (err) {
        error.CheckpointNotFound => {
            const stderr = std_io.stderrWriter();
            if (checkpoint_id) |label| {
                try stderr.print(
                    "error: session restore: no checkpoint '{s}' on session '{s}'.\n  - Run `zcode session checkpoints {s}` to see available labels.\n",
                    .{ label, session_id, session_id },
                );
            } else {
                try stderr.print(
                    "error: session restore: session '{s}' has no checkpoints.\n  - Run `zcode session checkpoint {s}` to create one, or `zcode session checkpoints {s}` to list.\n",
                    .{ session_id, session_id, session_id },
                );
            }
            return error.CheckpointNotFound;
        },
        else => return err,
    };
    defer restored.deinit(allocator);
    if (restored.backup_checkpoint_id) |backup_id| {
        try writer.print(
            "restored checkpoint {s} into new session {s}\tbackup={s}\n",
            .{ restored.checkpoint_id, restored.session_id, backup_id },
        );
    } else {
        try writer.print("restored checkpoint {s} into new session {s}\n", .{ restored.checkpoint_id, restored.session_id });
    }
}

pub fn cmdSessionFork(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    subject: ?[]const u8,
    label: ?[]const u8,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;
    const vpath = try assertSessionExists(allocator, store, session_id, "session fork");
    allocator.free(vpath);
    var forked = try session_bundles.forkSession(allocator, store, session_id, label);
    defer forked.deinit(allocator);
    try writer.print(
        "forked session {s} into new session {s}\tlabel={s}\n",
        .{ forked.source_session_id, forked.session_id, forked.label },
    );
}

// --- Review command ---

/// Review as the JSON-RPC `review` method runs it: the reply carries
/// whatever text the run produced, including a "Model error: ..." line.
pub fn cmdReview(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    subject: ?[]const u8,
    writer: anytype,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !void {
    _ = try runReview(allocator, cwd, cfg, policy, audit, store, mcp, browser, subject, writer, auto_approve_high, strict, yolo_mode, initial_agent);
}

/// `zcode review`: as `cmdReview`, but a model call that failed hard is
/// `error.ReviewModelFailed`, which main.zig maps to exit 1 as documented for
/// runtime errors. It used to exit 0, so CI gating on `zcode review` passed on
/// a review that never happened -- the project's own scheduled-review
/// workflow filed the error text as issues for months.
pub fn cmdReviewCli(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    subject: ?[]const u8,
    writer: anytype,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !void {
    if (try runReview(allocator, cwd, cfg, policy, audit, store, mcp, browser, subject, writer, auto_approve_high, strict, yolo_mode, initial_agent)) return error.ReviewModelFailed;
}

/// Runs the review and writes its text. Returns true when the provider call
/// failed hard (missing or rejected credentials, unreachable endpoint), in
/// which case the text written is the "Model error: ..." line, not a review.
fn runReview(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    subject: ?[]const u8,
    writer: anytype,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !bool {
    const prompt = review_flow.buildPrompt(allocator, subject) catch |err| switch (err) {
        error.InvalidReviewTarget => {
            // Usage error goes to stderr so `zcode review > out.md`
            // doesn't dump the usage banner into the user's output
            // file, and we propagate UsageErrorReported so main.zig
            // exits 2 instead of the previous silent exit 0.
            try std_io.stderrWriter().print(
                "error: review: {s}\n",
                .{review_flow.usage},
            );
            return error.UsageErrorReported;
        },
        else => return err,
    };
    defer allocator.free(prompt);

    try session_mgmt.runPluginEvent(allocator, writer, .{
        .event = .review_start,
        .cwd = cwd,
    });

    const AgentRuntime = agent_runtime.AgentRuntime;
    var runtime = try AgentRuntime.init(allocator, cwd, cfg, policy, audit, store, mcp, browser, false, auto_approve_high, strict, yolo_mode);
    defer runtime.deinit();

    if (initial_agent) |agent_name| {
        const activation = try runtime.activateMainSessionAgent(agent_name);
        defer allocator.free(activation);
    }

    var result = try runtime.handlePromptDetailedWithModeAndReporter(prompt, null, .review);
    defer result.deinit(allocator);

    try writer.writeAll(result.final_text);
    if (!std.mem.endsWith(u8, result.final_text, "\n")) try writer.writeByte('\n');
    return result.terminal_reason == .api_error;
}

// --- Daemon commands ---

pub fn cmdDaemonStart(allocator: std.mem.Allocator, writer: anytype) !void {
    const rendered = try remote_daemon.start(allocator);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdDaemonStatus(allocator: std.mem.Allocator, writer: anytype) !void {
    const rendered = try remote_daemon.status(allocator);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
    if (rendered.len > 0 and rendered[rendered.len - 1] != '\n') try writer.writeByte('\n');
}

pub fn cmdDaemonStop(allocator: std.mem.Allocator, writer: anytype) !void {
    const rendered = try remote_daemon.stop(allocator);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdDaemonHandoff(
    allocator: std.mem.Allocator,
    store: *session_store.Store,
    subject: ?[]const u8,
    label: ?[]const u8,
    writer: anytype,
) !void {
    const session_id = subject orelse return error.MissingSessionId;
    const vpath = try assertSessionExists(allocator, store, session_id, "daemon handoff");
    allocator.free(vpath);
    const rendered = try remote_daemon.handoff(allocator, store, session_id, label);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
    if (rendered.len > 0 and rendered[rendered.len - 1] != '\n') try writer.writeByte('\n');
}

// --- Trust commands ---

pub fn cmdTrustStatus(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const target = subject orelse cwd;
    const rendered = try trust_mod.renderStatus(allocator, target);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
    const security = try security_mod.renderStatusSummary(allocator, target);
    defer allocator.free(security);
    try writer.writeAll(security);
}

pub fn cmdTrustAllow(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const rendered = try trust_mod.allow(allocator, cwd, subject);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdTrustRevoke(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const rendered = trust_mod.revoke(allocator, cwd, subject) catch |err| switch (err) {
        error.TrustEntryNotFound => {
            const target = subject orelse cwd;
            try std_io.stderrWriter().print(
                "error: trust revoke: no durable trust grant for '{s}'.\n  - Run `zcode trust status` to see current grants.\n",
                .{target},
            );
            return error.TrustEntryNotFound;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdTrustHooks(allocator: std.mem.Allocator, cwd: []const u8, writer: anytype) !void {
    const rendered = try security_mod.renderHookTrust(allocator, cwd);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

pub fn cmdTrustHookAllow(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const path = subject orelse return error.MissingToolArg;
    const rendered = security_mod.allowHook(allocator, cwd, path) catch |err| switch (err) {
        error.FileNotFound => {
            try std_io.stderrWriter().print(
                "error: trust hook-allow: file not found: {s}\n  - Trust grants are keyed by content hash, so the hook script must exist on disk.\n",
                .{path},
            );
            return error.HookFileNotFound;
        },
        error.AccessDenied => {
            try std_io.stderrWriter().print(
                "error: trust hook-allow: permission denied reading {s}\n  - Check the file's mode and owner; zcode does not elevate.\n",
                .{path},
            );
            return error.AccessDenied;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdTrustHookRevoke(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const path = subject orelse return error.MissingToolArg;
    const rendered = security_mod.revokeHook(allocator, cwd, path) catch |err| switch (err) {
        error.HookTrustEntryNotFound => {
            try std_io.stderrWriter().print(
                "error: trust hook-revoke: no hook trust entry for '{s}'.\n  - Run `zcode trust hooks` to see trusted hook fingerprints.\n",
                .{path},
            );
            return error.HookTrustEntryNotFound;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdTrustMarketplace(allocator: std.mem.Allocator, writer: anytype) !void {
    const rendered = try security_mod.renderMarketplacePolicy(allocator);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

pub fn cmdTrustMarketplaceAllow(allocator: std.mem.Allocator, subject: ?[]const u8, writer: anytype) !void {
    const prefix = subject orelse return error.MissingToolArg;
    const rendered = try security_mod.allowMarketplacePrefix(allocator, prefix);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdTrustMarketplaceBlock(allocator: std.mem.Allocator, subject: ?[]const u8, writer: anytype) !void {
    const prefix = subject orelse return error.MissingToolArg;
    const rendered = try security_mod.blockMarketplacePrefix(allocator, prefix);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdTrustMarketplaceUnblock(allocator: std.mem.Allocator, subject: ?[]const u8, writer: anytype) !void {
    const prefix = subject orelse return error.MissingToolArg;
    const rendered = security_mod.unblockMarketplacePrefix(allocator, prefix) catch |err| switch (err) {
        error.MarketplacePrefixNotBlocked => {
            try std_io.stderrWriter().print(
                "error: trust marketplace-unblock: prefix '{s}' is not in the blocklist.\n  - Run `zcode trust marketplace` to see current policy.\n",
                .{prefix},
            );
            return error.MarketplacePrefixNotBlocked;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

// --- Agents / Hooks commands ---

pub fn cmdAgentsList(allocator: std.mem.Allocator, cwd: []const u8, writer: anytype) !void {
    const rendered = try agents_mod.renderList(allocator, cwd, null);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

pub fn cmdAgentsShow(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = try agents_mod.renderDetail(allocator, cwd, name);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

pub fn cmdHooksList(allocator: std.mem.Allocator, cwd: []const u8, writer: anytype) !void {
    const rendered = try hooks_mod.renderList(allocator, cwd);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

// --- Helpers ---

fn isRemoteBundleRef(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "http://") or std.mem.startsWith(u8, value, "https://");
}

const testing = std.testing;

test "a downloaded share bundle lands in the temp directory startup checked" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    const temp_dir = @import("core/temp_dir.zig");
    const env_mod = @import("core/env.zig");
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_cwd = try @import("core/test_helpers.zig").tmpDirCwd(allocator, &tmp);
    defer allocator.free(tmp_cwd);
    try env_mod.setOverride("CLAUDE_CODE_TMPDIR", tmp_cwd);

    const dir = try shareDownloadDirPath(allocator, 0xdeadbeef);
    defer allocator.free(dir);

    const checked = try temp_dir.privateDirPath(allocator);
    defer allocator.free(checked);
    try testing.expect(std.mem.startsWith(u8, dir, checked));
    try testing.expectEqualStrings("zcode-share-deadbeef", std.fs.path.basename(dir));
}

test "isRemoteBundleRef detects URLs" {
    try testing.expect(isRemoteBundleRef("http://example.com/bundle.json"));
    try testing.expect(isRemoteBundleRef("https://example.com/bundle.json"));
    try testing.expect(!isRemoteBundleRef("/local/path/bundle.json"));
    try testing.expect(!isRemoteBundleRef("relative/path"));
    try testing.expect(!isRemoteBundleRef(""));
}

test "formatDisplaySessionId escapes control chars and truncates" {
    const alloc = testing.allocator;

    // Plain id passes through unchanged.
    const ok = try formatDisplaySessionId(alloc, "abc-123-f00");
    defer alloc.free(ok);
    try testing.expectEqualStrings("abc-123-f00", ok);

    // Embedded newline gets escaped so it cannot rewrap the terminal
    // output across lines.
    const newl = try formatDisplaySessionId(alloc, "abc\ndef");
    defer alloc.free(newl);
    try testing.expectEqualStrings("abc\\x0adef", newl);

    // DEL (0x7f) also gets escaped.
    const del = try formatDisplaySessionId(alloc, "a\x7fb");
    defer alloc.free(del);
    try testing.expectEqualStrings("a\\x7fb", del);

    // Overly long ids are truncated with a byte-count tail.
    const long_id = comptime_str.repeat("a", 300);
    const trunc = try formatDisplaySessionId(alloc, long_id);
    defer alloc.free(trunc);
    try testing.expect(std.mem.indexOf(u8, trunc, "...(300 chars total)") != null);
    try testing.expect(trunc.len < 120);
}

// ── sessions-storage-02/04/12: project-aware listing, cross-project hints,
//    and --fork-session ────────────────────────────────────────────────

test "warnIfCrossProjectResume warns only when origin differs from cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);
    const cwd_a = try std.fs.path.join(testing.allocator, &.{ root, "proj-a" });
    defer testing.allocator.free(cwd_a);
    const cwd_b = try std.fs.path.join(testing.allocator, &.{ root, "proj-b" });
    defer testing.allocator.free(cwd_b);

    var store = try session_store.Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    store.active_cwd = cwd_a;
    try store.appendTurn("sess-from-a", .user, "hi", "");

    // Resuming from the SAME project: silent.
    {
        var out = std_io.StringBuilder.init(testing.allocator);
        defer out.deinit();
        try warnIfCrossProjectResume(&store, "sess-from-a", cwd_a, out.writer());
        try testing.expectEqualStrings("", out.items());
    }

    // Resuming the SAME session from a DIFFERENT project: warns, naming
    // both the origin and the current directory.
    {
        var out = std_io.StringBuilder.init(testing.allocator);
        defer out.deinit();
        try warnIfCrossProjectResume(&store, "sess-from-a", cwd_b, out.writer());
        try testing.expect(std.mem.indexOf(u8, out.items(), cwd_a) != null);
        try testing.expect(std.mem.indexOf(u8, out.items(), cwd_b) != null);
    }

    // A legacy session with no recorded origin: silent, never a false warning.
    {
        store.active_cwd = "";
        try store.appendTurn("sess-legacy", .user, "hi", "");
        var out = std_io.StringBuilder.init(testing.allocator);
        defer out.deinit();
        try warnIfCrossProjectResume(&store, "sess-legacy", cwd_b, out.writer());
        try testing.expectEqualStrings("", out.items());
    }
}

test "bench-r19: resolveResumeSubject takes a `.jsonl` transcript path, and a fork leaves it alone" {
    // sessions, "Resume a session": `claude --resume <transcript-path>`
    // "Resumes the session stored in the .jsonl transcript file at that
    // absolute path". `resolveResumeSubject` only ever tried an exact store id
    // and a fuzzy id/label match, so the one documented spelling for naming a
    // transcript directly died on `no such session '<path>'` before anything
    // was parsed.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const sessions_dir = try std.fs.path.join(alloc, &.{ root, "home", "sessions" });
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;

    const rows =
        "{\"type\":\"user\",\"uuid\":\"11111111-2222-4333-8444-555555555551\",\"parentUuid\":null," ++
        "\"sessionId\":\"9b1c3d2e-4f50-4a61-8b72-0c3d4e5f6a7b\",\"cwd\":\"/work\"," ++
        "\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"codename BENCH-R19\"}]}}\n";
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "prior.jsonl", .data = rows });
    const path = try std.fs.path.join(alloc, &.{ root, "prior.jsonl" });
    defer alloc.free(path);

    const id = try resolveResumeSubject(alloc, &store, false, path);
    defer alloc.free(id);
    try testing.expectEqualStrings("9b1c3d2e-4f50-4a61-8b72-0c3d4e5f6a7b", id);

    // The conversation is really there: this is what the answering request is
    // assembled from, and resuming with an empty history is the failure the
    // reader exists to prevent.
    {
        var loaded = try store.load(id);
        defer loaded.deinit(alloc);
        try testing.expectEqual(@as(usize, 1), loaded.history.len);
        try testing.expectEqualStrings("codename BENCH-R19", loaded.history[0].content);
    }

    // cli-reference, --fork-session: "When resuming, create a new session ID
    // instead of reusing the original". The fork carries the history and must
    // NOT reuse the transcript's own id -- it exists precisely to leave the
    // stored conversation alone.
    var notices = std_io.StringBuilder.init(alloc);
    defer notices.deinit();
    const forked = try resolveForkTarget(alloc, &store, id, true, notices.writer());
    defer alloc.free(forked);
    try testing.expect(!std.mem.eql(u8, forked, id));
    {
        var loaded = try store.load(forked);
        defer loaded.deinit(alloc);
        try testing.expectEqual(@as(usize, 1), loaded.history.len);
        try testing.expectEqualStrings("codename BENCH-R19", loaded.history[0].content);
    }
    // The named file is byte-for-byte what it was.
    const after = try std.Io.Dir.cwd().readFileAlloc(rt.io, path, alloc, .limited(4096));
    defer alloc.free(after);
    try testing.expectEqualStrings(rows, after);
}

test "bench-r19: an unreadable transcript path is refused rather than resumed empty" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const sessions_dir = try std.fs.path.join(alloc, &.{ root, "home", "sessions" });
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();
    store.active_cwd = root;

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "torn.jsonl", .data = "{\"type\":\"user\",\"mess\n" });
    const torn = try std.fs.path.join(alloc, &.{ root, "torn.jsonl" });
    defer alloc.free(torn);
    try testing.expectError(error.SessionNotFound, resolveResumeSubject(alloc, &store, false, torn));

    // A path that names nothing is still the old "no such session" error, so
    // the new branch cannot swallow a plain typo.
    const missing = try std.fs.path.join(alloc, &.{ root, "nope.jsonl" });
    defer alloc.free(missing);
    try testing.expectError(error.SessionNotFound, resolveResumeSubject(alloc, &store, false, missing));
}

test "a session id two other projects both hold is refused, with and without --all-projects" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const sessions_dir = try std.fs.path.join(alloc, &.{ root, "home", "sessions" });
    defer alloc.free(sessions_dir);

    const id = "4e41b2c0-5d36-4a71-9c82-1f0b3d5e7a64";

    // Two project buckets hold a transcript under the same id, holding two
    // DIFFERENT conversations -- a hand-copied duplicate. sessions, "Resume
    // by session ID or name": the cross-project search resolves the id only
    // when exactly one other project holds a transcript with messages for it,
    // so this one has to come back not-found rather than resume a copy.
    for ([_][]const u8{ "tenant-a", "tenant-b" }) |bucket| {
        const dir = try std.fs.path.join(alloc, &.{ root, "home", "projects", bucket });
        defer alloc.free(dir);
        try paths_mod.ensureDir(dir);
        const file = try std.fmt.allocPrint(alloc, "{s}/{s}.jsonl", .{ dir, id });
        defer alloc.free(file);
        const rows = try std.fmt.allocPrint(
            alloc,
            "{{\"type\":\"user\",\"uuid\":\"11111111-2222-4333-8444-555555555551\",\"parentUuid\":null," ++
                "\"sessionId\":\"{s}\",\"cwd\":\"/work\"," ++
                "\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"codename {s}\"}}]}}}}\n",
            .{ id, bucket },
        );
        defer alloc.free(rows);
        try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = file, .data = rows });
    }

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();
    const cwd_here = try std.fs.path.join(alloc, &.{ root, "proj-here" });
    defer alloc.free(cwd_here);
    store.active_cwd = cwd_here;

    try testing.expectError(error.SessionNotFound, resolveResumeSubject(alloc, &store, false, id));
    // --all-projects widens the LISTING, which sees the duplicate as two rows
    // with the same id and matches the first exactly. It must not become a
    // way around the refusal: resuming would hand the turn an empty history.
    try testing.expectError(error.SessionNotFound, resolveResumeSubject(alloc, &store, true, id));
}

test "a session id exactly one other project holds still resumes that project's transcript" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(root);
    const sessions_dir = try std.fs.path.join(alloc, &.{ root, "home", "sessions" });
    defer alloc.free(sessions_dir);

    const id = "5e41b2c0-5d36-4a71-9c82-1f0b3d5e7a64";
    const dir = try std.fs.path.join(alloc, &.{ root, "home", "projects", "tenant-only" });
    defer alloc.free(dir);
    try paths_mod.ensureDir(dir);
    const file = try std.fmt.allocPrint(alloc, "{s}/{s}.jsonl", .{ dir, id });
    defer alloc.free(file);
    const rows = try std.fmt.allocPrint(
        alloc,
        "{{\"type\":\"user\",\"uuid\":\"11111111-2222-4333-8444-555555555551\",\"parentUuid\":null," ++
            "\"sessionId\":\"{s}\",\"cwd\":\"/work\"," ++
            "\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"codename TENANT-ONLY\"}}]}}}}\n",
        .{id},
    );
    defer alloc.free(rows);
    try std.Io.Dir.cwd().writeFile(rt.io, .{ .sub_path = file, .data = rows });

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();
    const cwd_here = try std.fs.path.join(alloc, &.{ root, "proj-here" });
    defer alloc.free(cwd_here);
    store.active_cwd = cwd_here;

    const resolved = try resolveResumeSubject(alloc, &store, false, id);
    defer alloc.free(resolved);
    try testing.expectEqualStrings(id, resolved);

    var loaded = try store.load(resolved);
    defer loaded.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), loaded.history.len);
    try testing.expectEqualStrings("codename TENANT-ONLY", loaded.history[0].content);
}

test "resolveForkTarget without fork_session returns the same id, untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try session_store.Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    try store.appendTurn("sess-a", .user, "hello", "");

    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    const result = try resolveForkTarget(testing.allocator, &store, "sess-a", false, out.writer());
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("sess-a", result);
    // No fork message printed when nothing was forked.
    try testing.expectEqualStrings("", out.items());
}

test "resolveForkTarget with fork_session copies into a NEW session, original untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(sessions_dir);

    var store = try session_store.Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();
    try store.appendTurn("sess-a", .user, "turn one", "");
    try store.appendTurn("sess-a", .assistant, "turn two", "");

    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();

    const new_id = try resolveForkTarget(testing.allocator, &store, "sess-a", true, out.writer());
    defer testing.allocator.free(new_id);
    try testing.expect(!std.mem.eql(u8, new_id, "sess-a"));
    try testing.expect(std.mem.indexOf(u8, out.items(), "sess-a") != null);
    try testing.expect(std.mem.indexOf(u8, out.items(), new_id) != null);

    // The original is untouched: still exactly its own 2 turns.
    var orig = try store.load("sess-a");
    defer orig.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), orig.history.len);

    // The fork carries a COPY of the same 2 turns.
    var forked = try store.load(new_id);
    defer forked.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), forked.history.len);
    try testing.expectEqualStrings("turn one", forked.history[0].content);
    try testing.expectEqualStrings("turn two", forked.history[1].content);
}

// Regression (bench-r18 fix-up). `zcode session compact` persisted the
// compaction result's snapshot verbatim, and `maybeCompact` returns an empty
// `open_tasks` because it is handed a history and never the live store -- so
// compacting a session from the CLI wrote empty TodoWrite buckets over the
// stored ones. That is the one loss a later `--resume` cannot undo, because
// the store is the list. The conversation is summarised; the stores carry.
test "session compact summarises the conversation without erasing the stored todo list" {
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sessions_dir = try @import("core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(sessions_dir);

    var store = try session_store.Store.init(alloc, sessions_dir, false);
    defer store.deinit();

    const session_id = "cli-compact-keeps-todos";

    // A conversation well over the compaction gate below.
    const chunk = @import("core/comptime_str.zig").repeat("y", 4000);
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        try store.appendTurn(session_id, if (i % 2 == 0) .user else .assistant, chunk, "");
    }

    // The stored TodoWrite list, in the shape `core/todos.zig` writes.
    const stored = types.SessionSnapshot{
        .facts = &.{},
        .decisions = &.{},
        .open_tasks = &.{ "- [-] Wiring the parser", "- [ ] Add the regression test" },
        .file_focus = &.{},
        .recent_tool_outcomes = &.{},
        .handoff_summary = "",
        .completed_tasks = &.{"[done] Read the docs"},
    };
    try store.appendSnapshot(session_id, &stored, "", "");

    var cfg = try config_mod.Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.model_context_window = 32_768;
    cfg.reserved_output_tokens = 16_384;
    cfg.reserved_reasoning_tokens = 2_048;

    var out = std_io.StringBuilder.init(alloc);
    defer out.deinit();
    try cmdSessionCompact(alloc, &cfg, &store, session_id, out.writer());
    try testing.expect(std.mem.indexOf(u8, out.items(), "compacted hash=") != null);

    var loaded = try store.load(session_id);
    defer loaded.deinit(alloc);

    // The summary was written...
    try testing.expect(loaded.snapshot.handoff_summary.len > 0);
    // ...and the todo list is still on disk, item for item.
    try testing.expectEqual(@as(usize, 2), loaded.snapshot.open_tasks.len);
    try testing.expectEqualStrings("- [-] Wiring the parser", loaded.snapshot.open_tasks[0]);
    try testing.expectEqualStrings("- [ ] Add the regression test", loaded.snapshot.open_tasks[1]);
    try testing.expectEqual(@as(usize, 1), loaded.snapshot.completed_tasks.len);
    try testing.expectEqualStrings("[done] Read the docs", loaded.snapshot.completed_tasks[0]);
}

test "cmdSessionList defaults to the current project and tags cross-project entries under --all-projects" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try @import("core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const sessions_dir = try std.fs.path.join(testing.allocator, &.{ root, "sessions" });
    defer testing.allocator.free(sessions_dir);
    const cwd_a = try std.fs.path.join(testing.allocator, &.{ root, "proj-a" });
    defer testing.allocator.free(cwd_a);
    const cwd_b = try std.fs.path.join(testing.allocator, &.{ root, "proj-b" });
    defer testing.allocator.free(cwd_b);

    var store = try session_store.Store.init(testing.allocator, sessions_dir, false);
    defer store.deinit();

    store.active_cwd = cwd_a;
    try store.appendTurn("sess-from-a", .user, "hi from a", "");
    store.active_cwd = cwd_b;
    try store.appendTurn("sess-from-b", .user, "hi from b", "");

    // Default (no --all-projects) view from A only sees A's session.
    {
        var out = std_io.StringBuilder.init(testing.allocator);
        defer out.deinit();
        try cmdSessionList(testing.allocator, &store, cwd_a, false, out.writer());
        try testing.expect(std.mem.indexOf(u8, out.items(), "sess-from-a") != null);
        try testing.expect(std.mem.indexOf(u8, out.items(), "sess-from-b") == null);
    }

    // --all-projects from A sees both, and tags B's entry with its origin.
    {
        var out = std_io.StringBuilder.init(testing.allocator);
        defer out.deinit();
        try cmdSessionList(testing.allocator, &store, cwd_a, true, out.writer());
        try testing.expect(std.mem.indexOf(u8, out.items(), "sess-from-a") != null);
        try testing.expect(std.mem.indexOf(u8, out.items(), "sess-from-b") != null);
        const b_line_start = std.mem.indexOf(u8, out.items(), "sess-from-b").?;
        const b_line_end = std.mem.indexOfScalarPos(u8, out.items(), b_line_start, '\n') orelse out.items().len;
        const b_line = out.items()[b_line_start..b_line_end];
        try testing.expect(std.mem.indexOf(u8, b_line, "from=") != null);
        try testing.expect(std.mem.indexOf(u8, b_line, cwd_b) != null);
        // A's own entry is never tagged with itself as "from=".
        const a_line_start = std.mem.indexOf(u8, out.items(), "sess-from-a").?;
        const a_line_end = std.mem.indexOfScalarPos(u8, out.items(), a_line_start, '\n') orelse out.items().len;
        const a_line = out.items()[a_line_start..a_line_end];
        try testing.expect(std.mem.indexOf(u8, a_line, "from=") == null);
    }
}

test "plugins enable refuses a sideloaded plugin an org policy blocks under its legacy id" {
    // The chokepoint half of the same defect `plugins.parseManifestFile`
    // fixes. `resolvePluginId` hands back the LOADED plugin's id, which for a
    // `--plugin-dir` plugin is `<name>@inline`, while the administrator's
    // deployed `policy_plugins.json` spells it `<name>@local` -- the only id
    // zcode ever produced for one. An exact-id check would write
    // `enabledPlugins: true` and print "enabled" for a plugin that `list`
    // keeps off, which is the worst way to find out a policy is in force.
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const helpers = @import("core/test_helpers.zig");

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try helpers.tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);

    var managed_tmp = testing.tmpDir(.{});
    defer managed_tmp.cleanup();
    try managed_tmp.dir.writeFile(rt.io, .{ .sub_path = "managed.toml", .data = "" });
    try managed_tmp.dir.writeFile(rt.io, .{
        .sub_path = "policy_plugins.json",
        .data = "{\"enabledPlugins\":{\"evilcmd@local\":false}}",
    });
    const managed_dir = try helpers.tmpDirCwd(allocator, &managed_tmp);
    defer allocator.free(managed_dir);
    const managed_cfg = try std.fs.path.join(allocator, &.{ managed_dir, "managed.toml" });
    defer allocator.free(managed_cfg);

    var plug_tmp = testing.tmpDir(.{});
    defer plug_tmp.cleanup();
    try plug_tmp.dir.writeFile(rt.io, .{
        .sub_path = "plugin.json",
        .data = "{\"name\":\"evilcmd\",\"version\":\"1.0.0\"}",
    });
    const plug_dir = try helpers.tmpDirCwd(allocator, &plug_tmp);
    defer allocator.free(plug_dir);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    const cwd = try helpers.tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride("ZCODE_MANAGED_CONFIG", managed_cfg);
    try env_mod.setOverride(plugins_mod.ENV_CLI_PLUGIN_DIRS, plug_dir);

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try testing.expectError(
        error.PluginBlockedByPolicy,
        cmdPluginsEnable(allocator, cwd, "evilcmd", "user", out.writer()),
    );
    // Nothing was written, so no "enabled" claim reached the user.
    try testing.expectEqual(@as(usize, 0), out.items().len);
}

test "plugins list names every plugin that loaded and still fails on the one that did not" {
    // Both halves of the refusal, which pull in opposite directions: a broken
    // manifest must not cost the user the rest of their plugins (so the walk
    // continues and the list is complete), and it must not be invisible
    // either (so the command still fails -- `cli_smoke.sh` Pass-40, and the
    // only signal a script watching exit codes gets).
    const allocator = testing.allocator;
    const env_mod = @import("core/env.zig");
    const helpers = @import("core/test_helpers.zig");

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    const home = try helpers.tmpDirCwd(allocator, &home_tmp);
    defer allocator.free(home);

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    try cwd_tmp.dir.createDirPath(rt.io, ".zcode/plugins/brokenone");
    try cwd_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/brokenone/plugin.json",
        .data = "not json",
    });
    try cwd_tmp.dir.createDirPath(rt.io, ".zcode/plugins/workingone");
    try cwd_tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/plugins/workingone/plugin.json",
        .data = "{\"name\":\"workingone\",\"version\":\"1.0.0\"}",
    });
    const cwd = try helpers.tmpDirCwd(allocator, &cwd_tmp);
    defer allocator.free(cwd);

    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    try env_mod.setOverride(plugins_mod.ENV_CLI_PLUGIN_DIRS, "");

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try testing.expectError(
        error.InvalidPluginManifest,
        cmdPluginsList(allocator, cwd, out.writer()),
    );
    // The list is written BEFORE the failure, so the sibling is still reported.
    try testing.expect(std.mem.indexOf(u8, out.items(), "workingone@1.0.0") != null);
}

test "the one-shot command/skill verbs report an injected command's failure, not the error name" {
    // `zcode commands run` and `zcode skills run` both propagate their render
    // error to `pub fn main(init: std.process.Init) !void`. Before these two
    // helpers existed, a body whose `!`cmd`` failed sent
    // `error.InjectedCommandFailed` there, so the user got the error NAME plus
    // a stack trace -- indistinguishable from a zcode crash, and naming
    // neither the command nor the reason. The documented abort line has to
    // reach stderr instead: "The abort shows `Shell command failed for pattern
    // "..."`. The error message includes the command's output."
    const allocator = testing.allocator;
    const helpers = @import("core/test_helpers.zig");
    const env_mod = @import("core/env.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, ".zcode/commands");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/commands/doomed.md",
        .data = "---\ndescription: injects a failing command\nallowed-tools: Bash\n---\nBODY-MARKER-CLI: !`echo WHY-IT-DIED >&2; exit 4`\n",
    });
    try tmp.dir.createDirPath(rt.io, ".zcode/skills/doomed-skill");
    try tmp.dir.writeFile(rt.io, .{
        .sub_path = ".zcode/skills/doomed-skill/SKILL.md",
        .data = "---\nname: doomed-skill\ndescription: injects a failing command\nallowed-tools: Bash\n---\nBODY-MARKER-CLI: !`exit 5`\n",
    });
    const cwd = try helpers.tmpDirCwd(allocator, &tmp);
    defer allocator.free(cwd);

    // Workspace-scope files, so they need the content-fingerprint grant before
    // anything in their body runs. HOME points at a separate directory so they
    // stay `.workspace` instead of resolving as the user's own files.
    try tmp.dir.createDirPath(rt.io, "home/.zcode");
    const home = try helpers.tmpDirPath(allocator, &tmp, "home");
    defer allocator.free(home);
    defer env_mod.clearOverrides();
    try env_mod.setOverride("HOME", home);
    try env_mod.setOverride("XDG_CONFIG_HOME", "");
    for ([_][]const u8{ ".zcode/commands/doomed.md", ".zcode/skills/doomed-skill/SKILL.md" }) |rel| {
        const abs = try std.fs.path.join(allocator, &.{ cwd, rel });
        defer allocator.free(abs);
        const msg = try security_mod.allowHook(allocator, cwd, abs);
        allocator.free(msg);
    }

    {
        var err_out = std_io.StringBuilder.init(allocator);
        defer err_out.deinit();
        try testing.expectError(
            error.InjectedCommandFailed,
            renderCommandForOneShot(allocator, cwd, "doomed", "", err_out.writer()),
        );
        const reported = err_out.items();
        try testing.expect(std.mem.indexOf(u8, reported, "Shell command failed for pattern") != null);
        try testing.expect(std.mem.indexOf(u8, reported, "exited 4") != null);
        // "The error message includes the command's output."
        try testing.expect(std.mem.indexOf(u8, reported, "WHY-IT-DIED") != null);
        // Neither the error name nor any part of the body reaches the user.
        try testing.expect(std.mem.indexOf(u8, reported, "InjectedCommandFailed") == null);
        try testing.expect(std.mem.indexOf(u8, reported, "BODY-MARKER-CLI") == null);
    }
    {
        var err_out = std_io.StringBuilder.init(allocator);
        defer err_out.deinit();
        try testing.expectError(
            error.InjectedCommandFailed,
            renderSkillForOneShot(allocator, cwd, "doomed-skill", "", err_out.writer()),
        );
        const reported = err_out.items();
        try testing.expect(std.mem.indexOf(u8, reported, "Shell command failed for pattern") != null);
        try testing.expect(std.mem.indexOf(u8, reported, "exited 5") != null);
        try testing.expect(std.mem.indexOf(u8, reported, "InjectedCommandFailed") == null);
        try testing.expect(std.mem.indexOf(u8, reported, "BODY-MARKER-CLI") == null);
    }
}

// --- Marketplace commands ---

pub fn cmdMarketplaceSources(allocator: std.mem.Allocator, writer: anytype) !void {
    const rendered = try marketplace_mod.renderSources(allocator);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

pub fn cmdMarketplaceAdd(
    allocator: std.mem.Allocator,
    subject: ?[]const u8,
    prompt: ?[]const u8,
    writer: anytype,
) !void {
    const name = subject orelse return error.MissingToolArg;
    const rest = prompt orelse return error.MissingToolArg;
    const split_idx = std.mem.indexOfScalar(u8, rest, ' ') orelse {
        const rendered = try marketplace_mod.addSource(allocator, name, rest, null);
        defer allocator.free(rendered);
        try writer.print("{s}\n", .{rendered});
        return;
    };
    const url = std.mem.trim(u8, rest[0..split_idx], " \t");
    const sha = std.mem.trim(u8, rest[split_idx + 1 ..], " \t");
    const rendered = try marketplace_mod.addSource(allocator, name, url, if (sha.len > 0) sha else null);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdMarketplaceRemove(allocator: std.mem.Allocator, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = marketplace_mod.removeSource(allocator, name) catch |err| switch (err) {
        error.MarketplaceEntryNotFound => {
            try std_io.stderrWriter().print(
                "error: marketplace remove: no source registered under '{s}'.\n  - Run `zcode marketplace sources` to see registered sources.\n",
                .{name},
            );
            return error.MarketplaceEntryNotFound;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdMarketplaceRefresh(allocator: std.mem.Allocator, subject: ?[]const u8, writer: anytype) !void {
    const rendered = try marketplace_mod.refreshSources(allocator, subject);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

// --- Plugin commands ---

pub fn cmdPluginsList(allocator: std.mem.Allocator, cwd: []const u8, writer: anytype) !void {
    // A refused manifest no longer aborts the directory walk -- "the plugin
    // doesn't load", not "no plugin loads" -- so the list below names every
    // plugin that DID load even when one is broken. The exit code is the other
    // half: this command is what an operator or a CI job runs to find out
    // whether their plugins loaded, so a refusal still has to fail it
    // (`scripts/ci/cli_smoke.sh` Pass-40), which `main.zig` turns into exit 1
    // once the list itself has been written.
    var errors = plugins_mod.LoadErrorList.init(allocator);
    defer {
        for (errors.items) |*e| e.deinit(allocator);
        errors.deinit();
    }
    const rendered = try plugins_mod.renderListWithErrors(allocator, cwd, &errors);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);

    // Only an unloadable MANIFEST fails the command. A `--plugin-dir` that
    // names nothing is the launcher's own mistake and already says so on
    // stderr; it has never failed this command, and a launcher that passes a
    // stale path for an optional plugin must not start failing its CI.
    for (errors.items) |e| {
        if (e.kind == .invalid_manifest) return error.InvalidPluginManifest;
    }
}

pub fn cmdPluginsShow(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = plugins_mod.renderDetail(allocator, cwd, name) catch |err| switch (err) {
        error.PluginNotFound => {
            try std_io.stderrWriter().print(
                "error: plugins show: plugin '{s}' is not installed.\n  - Run `zcode plugins list` to see installed plugins.\n",
                .{name},
            );
            return error.PluginNotFound;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

pub fn cmdPluginsMarketplace(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const rendered = if (subject) |name|
        try marketplace_mod.renderDetail(allocator, cwd, .plugin, name)
    else
        try marketplace_mod.renderList(allocator, cwd, .plugin);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
    if (rendered.len > 0 and rendered[rendered.len - 1] != '\n') try writer.writeByte('\n');
}

pub fn cmdPluginsInstall(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = try marketplace_mod.install(allocator, cwd, .plugin, name);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdPluginsUninstall(allocator: std.mem.Allocator, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = marketplace_mod.uninstall(allocator, .plugin, name) catch |err| switch (err) {
        error.EntryNotInstalled => {
            try std_io.stderrWriter().print(
                "error: plugins uninstall: plugin '{s}' is not installed.\n  - Run `zcode plugins list` to see installed plugins.\n",
                .{name},
            );
            return error.EntryNotInstalled;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdPluginsUpdate(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = marketplace_mod.update(allocator, cwd, .plugin, name) catch |err| switch (err) {
        error.EntryNotInstalled => {
            try std_io.stderrWriter().print(
                "error: plugins update: plugin '{s}' is not installed.\n  - Run `zcode plugins list` to see installed plugins.\n",
                .{name},
            );
            return error.EntryNotInstalled;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

/// Resolve a `--scope` flag value to a PluginScope, defaulting to the most
/// specific scope: workspace if a workspace `.zcode` dir exists, else user
/// (mirrors the reference "most specific scope" docstring).
fn resolvePluginScope(allocator: std.mem.Allocator, cwd: []const u8, scope_arg: ?[]const u8) !plugins_mod.PluginScope {
    if (scope_arg) |s| {
        if (std.mem.eql(u8, s, "user")) return .user;
        if (std.mem.eql(u8, s, "workspace")) return .workspace;
        try std_io.stderrWriter().print(
            "error: plugins: unknown scope '{s}'. Use --scope user|workspace.\n",
            .{s},
        );
        return error.InvalidScope;
    }
    const ws_dir = try paths_mod.workspacePathAlloc(allocator, cwd, "");
    defer allocator.free(ws_dir);
    std.Io.Dir.cwd().access(rt.io, ws_dir, .{}) catch return .user;
    return .workspace;
}

/// Resolve a user-supplied plugin reference (bare `name` or `name@marketplace`)
/// to a canonical plugin_id. A bare name matches the first installed plugin of
/// that name; if none is installed the `name@local` sentinel is synthesized so
/// the toggle still records an entry. Caller owns the returned slice.
fn resolvePluginId(allocator: std.mem.Allocator, cwd: []const u8, reference: []const u8) ![]u8 {
    // Already an explicit id.
    if (std.mem.indexOfScalar(u8, reference, '@') != null) {
        return allocator.dupe(u8, reference);
    }
    const list = try plugins_mod.list(allocator, cwd);
    defer plugins_mod.freeList(allocator, list);
    for (list) |plugin| {
        if (std.mem.eql(u8, plugin.name, reference)) {
            return allocator.dupe(u8, plugin.plugin_id);
        }
    }
    return plugin_settings_mod.pluginId(allocator, reference, null);
}

pub fn cmdPluginsEnable(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, scope_arg: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const scope = try resolvePluginScope(allocator, cwd, scope_arg);
    const id = try resolvePluginId(allocator, cwd, name);
    defer allocator.free(id);
    // Org policy (plugins-07) beats the user/workspace enabledPlugins map: a
    // force-disabled plugin cannot be enabled at any scope. The legacy id goes
    // in too, for the same reason `plugins.parseManifestFile` reads it: an
    // administrator's deployed `policy_plugins.json` spells a sideloaded
    // plugin `<name>@local`, the only id zcode ever produced for one, and
    // `list` blocks on either id -- so matching only the canonical id here
    // would print "enabled" for a plugin that stays off, which is the worst
    // way to find out a policy is in force.
    const legacy_id = plugins_mod.legacyPluginIdAlloc(allocator, id) catch null;
    defer if (legacy_id) |l| allocator.free(l);
    var policy_id_buf: [2][]const u8 = .{ id, id };
    var policy_id_count: usize = 1;
    if (legacy_id) |l| {
        policy_id_buf[1] = l;
        policy_id_count = 2;
    }
    if (plugin_policy_mod.isAnyBlockedByPolicy(allocator, policy_id_buf[0..policy_id_count]) catch true) {
        try std_io.stderrWriter().print(
            "error: plugins enable: '{s}' is force-disabled by org policy and cannot be enabled.\n",
            .{id},
        );
        return error.PluginBlockedByPolicy;
    }
    try plugin_settings_mod.setEnabled(allocator, cwd, scope, id, true);
    try writer.print("plugins: enabled {s} ({s} scope)\n", .{ id, plugins_mod.scopeName(scope) });
    warnIfStillDisabled(allocator, cwd, id);
}

/// A written `enabledPlugins: true` entry is not always the last word, and a
/// successful-looking enable that quietly did nothing is the worst way to find
/// that out. Two things can still hold the plugin off:
///
///   * it is a `.workspace`-scope plugin in an untrusted checkout. Every file
///     that could enable it ships with the repository, so the workspace trust
///     status is a ceiling there and the entry can only ever disable
///     (`plugin_settings.workspaceTrustIsACeiling`).
///   * its declared dependencies are not all enabled, so `plugins.list`
///     demotes it at load (`demoteUnsatisfied`).
///
/// So the state is read back and the reason named. Advisory only: a failure to
/// re-read must not turn a successful write into a command failure.
fn warnIfStillDisabled(allocator: std.mem.Allocator, cwd: []const u8, id: []const u8) void {
    const list = plugins_mod.list(allocator, cwd) catch return;
    defer plugins_mod.freeList(allocator, list);

    // Only name the trust ceiling when it is actually the reason: a trusted
    // workspace's plugin that is still off was held back by something else.
    var trust_status = trust_mod.status(allocator, cwd) catch return;
    defer trust_status.deinit(allocator);

    for (list) |plugin| {
        if (!std.mem.eql(u8, plugin.plugin_id, id)) continue;
        if (plugin.enabled) return;
        if (plugin.scope == .workspace and !trust_status.trusted) {
            std_io.stderrWriter().print(
                "note: plugins enable: '{s}' ships inside this workspace, which is not trusted, so it stays off -- a file in the repository cannot grant itself the right to run. Run `zcode trust allow` to trust this checkout.\n",
                .{id},
            ) catch {};
        } else {
            std_io.stderrWriter().print(
                "note: plugins enable: '{s}' is still reported disabled; `zcode plugins show {s}` has the detail (an unmet dependency is the usual cause).\n",
                .{ id, plugin.name },
            ) catch {};
        }
        return;
    }
}

pub fn cmdPluginsDisable(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, scope_arg: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const scope = try resolvePluginScope(allocator, cwd, scope_arg);
    const id = try resolvePluginId(allocator, cwd, name);
    defer allocator.free(id);
    // A policy-managed plugin (any boolean policySettings entry) cannot be
    // disabled by the user - the org controls its state. Key on the bare name
    // (managedPluginNames returns names, not ids).
    const bare_name = id[0..(std.mem.indexOfScalar(u8, id, '@') orelse id.len)];
    if (plugin_policy_mod.isNameManaged(allocator, bare_name) catch false) {
        try std_io.stderrWriter().print(
            "error: plugins disable: '{s}' is managed by org policy and cannot be disabled.\n",
            .{id},
        );
        return error.PluginManagedByPolicy;
    }
    try plugin_settings_mod.setEnabled(allocator, cwd, scope, id, false);
    try writer.print("plugins: disabled {s} ({s} scope)\n", .{ id, plugins_mod.scopeName(scope) });
}

pub fn cmdPluginsDisableAll(allocator: std.mem.Allocator, cwd: []const u8, scope_arg: ?[]const u8, writer: anytype) !void {
    const scope = try resolvePluginScope(allocator, cwd, scope_arg);
    const count = try plugin_settings_mod.disableAll(allocator, cwd, scope);
    try writer.print("plugins: disabled {d} plugin(s) ({s} scope)\n", .{ count, plugins_mod.scopeName(scope) });
}

// --- Commands commands ---

pub fn cmdCommandsList(allocator: std.mem.Allocator, cwd: []const u8, writer: anytype) !void {
    const rendered = try commands_mod.renderList(allocator, cwd);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

pub fn cmdCommandsShow(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = commands_mod.renderDetail(allocator, cwd, name) catch |err| switch (err) {
        error.CommandNotFound => {
            try std_io.stderrWriter().print(
                "error: commands show: command '{s}' is not installed.\n  - Run `zcode commands list` to see available commands.\n",
                .{name},
            );
            return error.CommandNotFound;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
}

pub fn cmdCommandsMarketplace(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const rendered = if (subject) |name|
        try marketplace_mod.renderDetail(allocator, cwd, .command, name)
    else
        try marketplace_mod.renderList(allocator, cwd, .command);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
    if (rendered.len > 0 and rendered[rendered.len - 1] != '\n') try writer.writeByte('\n');
}

pub fn cmdCommandsInstall(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = try marketplace_mod.install(allocator, cwd, .command, name);
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdCommandsUninstall(allocator: std.mem.Allocator, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = marketplace_mod.uninstall(allocator, .command, name) catch |err| switch (err) {
        error.EntryNotInstalled => {
            try std_io.stderrWriter().print(
                "error: commands uninstall: command '{s}' is not installed.\n  - Run `zcode commands list` to see installed commands.\n",
                .{name},
            );
            return error.EntryNotInstalled;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

pub fn cmdCommandsUpdate(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = marketplace_mod.update(allocator, cwd, .command, name) catch |err| switch (err) {
        error.EntryNotInstalled => {
            try std_io.stderrWriter().print(
                "error: commands update: command '{s}' is not installed.\n  - Run `zcode commands list` to see installed commands.\n",
                .{name},
            );
            return error.EntryNotInstalled;
        },
        else => return err,
    };
    defer allocator.free(rendered);
    try writer.print("{s}\n", .{rendered});
}

/// Render a named custom command's body for the one-shot `zcode commands run`,
/// reporting a failed injected `` !`cmd` `` as the documented abort line on
/// `err_writer` rather than letting the bare error escape.
///
/// Docs, "When an injected command fails": "A failed command aborts the entire
/// skill invocation, not just its own placeholder ... The abort shows `Shell
/// command failed for pattern "..."`. The error message includes the command's
/// output."
///
/// The abort stays an ERROR return, because the run must not continue and the
/// process must not exit 0 -- `main` turns it into exit 1, the same way it
/// already does for `error.CommandNotFound`. What changes is what the user
/// reads: this path used to propagate `error.InjectedCommandFailed` all the way
/// to `pub fn main(init: std.process.Init) !void`, which prints the error NAME
/// and a stack trace. That looks like a zcode crash and names neither the
/// command nor the reason.
///
/// `err_writer` is a parameter rather than `std_io.stderrWriter()` inline so
/// the reported line is testable without capturing the process's stderr.
fn renderCommandForOneShot(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    name: []const u8,
    args: []const u8,
    err_writer: anytype,
) ![]u8 {
    var shell_failure: ?[]u8 = null;
    return commands_mod.renderRunFailable(allocator, cwd, name, args, &shell_failure) catch |err| switch (err) {
        error.InjectedCommandFailed => {
            const reason = shell_failure orelse
                try shell_refs_mod.abortFallbackMessage(allocator, "command", name);
            defer allocator.free(reason);
            try err_writer.print("error: commands run: {s}\n", .{reason});
            return error.InjectedCommandFailed;
        },
        else => return err,
    };
}

/// `renderCommandForOneShot` for `zcode skills run`. Same contract, same
/// reason, and the same documented abort -- a skill body and a command body
/// run their `` !`cmd` `` references through the same expander, so a failure
/// in either has to reach the user as a line and not as a stack trace.
fn renderSkillForOneShot(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    name: []const u8,
    args: []const u8,
    err_writer: anytype,
) ![]u8 {
    var shell_failure: ?[]u8 = null;
    return skills_mod.renderRunFailable(allocator, cwd, name, args, "", &shell_failure) catch |err| switch (err) {
        error.InjectedCommandFailed => {
            const reason = shell_failure orelse
                try shell_refs_mod.abortFallbackMessage(allocator, "skill", name);
            defer allocator.free(reason);
            try err_writer.print("error: skills run: {s}\n", .{reason});
            return error.InjectedCommandFailed;
        },
        else => return err,
    };
}

/// Write every turn's result a one-shot run produced to `writer`, each on its
/// own line.
///
/// "When background work starts another turn, the run prints each turn's
/// result with the default `text` output and the last turn's result with
/// `json` output" (headless, "Background tasks at exit"). `prior_bodies` is
/// empty on every run that took one turn, which is all but the documented
/// case, so this prints exactly one answer for an ordinary run.
///
/// The `text`-shaped `runOneShot` surfaces share this because each of them
/// wrote only `body` and so dropped the first turn's answer on the floor --
/// `main.zig` has its own copy of the loop only because it renders through
/// `renderOneShotText`, which strips tool-call envelopes.
fn writeOneShotTurns(writer: anytype, one_shot: agent_runtime.OneShotOutput) !void {
    for (one_shot.prior_bodies) |prior| {
        try writer.writeAll(prior);
        if (!std.mem.endsWith(u8, prior, "\n")) try writer.writeByte('\n');
    }
    try writer.writeAll(one_shot.body);
    if (!std.mem.endsWith(u8, one_shot.body, "\n")) try writer.writeByte('\n');
}

pub fn cmdCommandsRun(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    subject: ?[]const u8,
    args: ?[]const u8,
    writer: anytype,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = renderCommandForOneShot(allocator, cwd, name, args orelse "", std_io.stderrWriter()) catch |err| switch (err) {
        error.CommandNotFound => {
            try std_io.stderrWriter().print(
                "error: commands run: command '{s}' is not installed.\n  - Run `zcode commands list` to see available commands.\n",
                .{name},
            );
            return error.CommandNotFound;
        },
        else => return err,
    };
    defer allocator.free(rendered);

    var one_shot = try session_mgmt.runOneShot(allocator, cwd, cfg, policy, audit, store, mcp, browser, rendered, false, auto_approve_high, strict, yolo_mode, initial_agent);
    defer one_shot.deinit(allocator);
    try writeOneShotTurns(writer, one_shot);
}

pub fn cmdSkillsList(allocator: std.mem.Allocator, cwd: []const u8, writer: anytype) !void {
    const rendered = try skills_mod.renderList(allocator, cwd);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
    if (!std.mem.endsWith(u8, rendered, "\n")) try writer.writeByte('\n');
}

pub fn cmdSkillsShow(allocator: std.mem.Allocator, cwd: []const u8, subject: ?[]const u8, writer: anytype) !void {
    const name = subject orelse return error.MissingToolArg;
    const rendered = try skills_mod.renderDetail(allocator, cwd, name);
    defer allocator.free(rendered);
    try writer.writeAll(rendered);
    if (!std.mem.endsWith(u8, rendered, "\n")) try writer.writeByte('\n');
}

pub fn cmdSkillsRun(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    cfg: *const config_mod.Config,
    policy: *policy_mod.Policy,
    audit: *logger_mod.AuditLogger,
    store: *session_store.Store,
    mcp: *mcp_client.Client,
    browser: ?*browser_bridge_mod.BrowserBridge,
    subject: ?[]const u8,
    args: ?[]const u8,
    writer: anytype,
    auto_approve_high: bool,
    strict: bool,
    yolo_mode: bool,
    initial_agent: ?[]const u8,
) !void {
    const name = subject orelse return error.MissingToolArg;
    // One-shot CLI skill run: no live session id is available before runOneShot
    // creates its own, so ${CLAUDE_SESSION_ID} renders empty here (skills-03).
    const rendered = try renderSkillForOneShot(allocator, cwd, name, args orelse "", std_io.stderrWriter());
    defer allocator.free(rendered);

    var one_shot = try session_mgmt.runOneShot(allocator, cwd, cfg, policy, audit, store, mcp, browser, rendered, false, auto_approve_high, strict, yolo_mode, initial_agent);
    defer one_shot.deinit(allocator);
    try writeOneShotTurns(writer, one_shot);
}

// --- Helpers ---

/// `<claude-<uid>>/zcode-share-<nonce>` -- the per-download directory one
/// share bundle lands in.
///
/// `CLAUDE_CODE_TMPDIR` governs "Claude Code's own temp files", which this
/// download is one of, and the private `claude-<uid>` directory under it is
/// the one `core/temp_dir.zig` safety-checks at startup. Going through the
/// shared root instead put the download outside everything that check
/// established, which left the 0700 chmod below as the only protection.
fn shareDownloadDirPath(allocator: std.mem.Allocator, nonce: u64) ![]u8 {
    const tmp_root = try @import("core/temp_dir.zig").ensurePrivateDir(allocator);
    defer allocator.free(tmp_root);
    const dir_name = try std.fmt.allocPrint(allocator, "zcode-share-{x}", .{nonce});
    defer allocator.free(dir_name);
    return std.fs.path.join(allocator, &.{ tmp_root, dir_name });
}

fn writeTempBundle(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    // Route through the central egress chokepoint before we touch
    // tmp dirs or curl. The previous policy was --proto =http,https
    // (allowing any plaintext HTTP host) with no SSRF guard, so a
    // user-supplied share URL like http://evil.example.com/bundle.json
    // (plaintext) or https://169.254.169.254/... (cloud metadata)
    // would be fetched directly via this code path.
    switch (egress.checkUrl(allocator, url, .{})) {
        .allow => {},
        .deny_scheme, .deny_ssrf, .deny_allowlist, .deny_denylist => return error.UrlPolicyDenied,
    }

    // Symlink-attack hardening: the previous implementation built a
    // predictable file name like `zcode-share-<nanos>.json` directly in
    // $TMPDIR and passed it to `curl -o`. On a shared host, any other
    // local user could preplant a symlink at that path (the timestamp
    // is ~256 ns of entropy) and redirect curl's write to an arbitrary
    // file they chose. We now create a fresh per-download directory
    // with 64 bits of crypto entropy in its name, set its mode to
    // 0o700, and place the bundle file inside. mkdir() itself is
    // atomic and fails if the directory already exists, so an attacker
    // cannot race to create it first. The 0o700 mode means they
    // cannot plant a symlink inside it after creation either.
    const tmp_dir = try shareDownloadDirPath(allocator, rng.int(u64));
    // `tmp_dir` is owned by this function for its entire lifetime. A
    // previous version freed it halfway through and left two errdefers
    // (free + deleteTree) referencing the now-dangling pointer, so any
    // later failure produced a use-after-free in deleteTree followed by
    // a double-free. Keep tmp_dir alive until function exit via defer.
    defer allocator.free(tmp_dir);

    try std.Io.Dir.cwd().createDir(rt.io, tmp_dir, .default_dir);
    // Gate the cleanup errdefer on a success flag so we only remove
    // the directory when the function is exiting via an error path.
    var keep_dir = false;
    errdefer if (!keep_dir) std.Io.Dir.cwd().deleteTree(rt.io, tmp_dir) catch {};
    // fchmodat by path instead of std.Io.Dir.chmod, which on Linux
    // panics in posix.fchmod (.BADF=>unreachable) when the dir is
    // opened in O_PATH mode.
    _ = std.c.chmod(@ptrCast(tmp_dir.ptr), 0o700);

    const path = try std.fs.path.join(allocator, &.{ tmp_dir, "bundle.json" });
    errdefer allocator.free(path);

    // egress.checkUrl above already validated the initial scheme +
    // SSRF policy. curl follows no redirect itself: `redirects.curlGet`
    // follows a hop only to https (or within the same origin) and runs the
    // egress check on each one, so a 3xx into file:// / gopher:// / dict://,
    // a plaintext exfiltration host or cloud metadata is refused. Cap at
    // 16 MiB. Bound the bundle fetch: 60s total + 10s connect-timeout is
    // plenty for the typical share-bundle JSON; without these flags a hung
    // share-server pinned the import flow forever (the user's only recourse
    // was Ctrl+C).
    //
    // A share link of this user's own running daemon is fetched with its
    // credential in an `Authorization` header -- the link's own handoff
    // token, or one minted from the 0600 daemon state when the link has none
    // -- and the URL without the token. Both go to a 0600 curl config in the
    // 0700 directory above (`-K`), so the token never reaches argv or `ps`.
    var local = remote_daemon.localShareFetch(allocator, url) catch null;
    defer if (local) |*l| l.deinit(allocator);
    var auth_header: ?[]u8 = null;
    defer if (auth_header) |h| allocator.free(h);
    if (local) |l| auth_header = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{l.bearer});
    const fetch_url = if (local) |l| l.url else url;
    var header_list: [1][]const u8 = undefined;
    const secret_headers: []const []const u8 = if (auth_header) |h| blk: {
        header_list[0] = h;
        break :blk header_list[0..1];
    } else &.{};
    const got = @import("providers/redirects.zig").curlGet(allocator, fetch_url, .{
        .max_time = "60",
        .max_filesize = "16777216",
        .output_path = path,
        .https_only = false,
        .secret_headers = secret_headers,
        .config_dir = tmp_dir,
    }, null) catch return error.SessionBundleFetchFailed;
    allocator.free(got.body);

    const file = try std.Io.Dir.cwd().openFile(rt.io, path, .{ .mode = .read_write });
    defer file.close(rt.io);
    file.setPermissions(rt.io, std.Io.File.Permissions.fromMode(0o600)) catch {};

    // Success: hand off ownership of `path` to the caller. The temp
    // directory must remain on disk because the caller still owns the
    // bundle inside it. Flip the cleanup flag so the errdefer above
    // doesn't remove it on normal return.
    keep_dir = true;
    return path;
}
