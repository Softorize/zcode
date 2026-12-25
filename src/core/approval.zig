const std = @import("std");
const types = @import("types.zig");
const permission_decision = @import("permission_decision.zig");
const sandbox = @import("sandbox.zig");
const path_safety = @import("path_safety.zig");
const path_safety_mode = @import("path_safety_mode.zig");

pub const Decision = struct {
    approved: bool,
    state: types.ApprovalState,
    reason: []const u8,
    /// True only when `evaluate` actually invoked `prompt_cb` for THIS call.
    ///
    /// The approval STATE no longer conflates the two (`yolo_mode` reports
    /// `.bypass_approved` and `auto_approve_high` `.flag_approved`), but a
    /// session grant made at this very prompt still reports
    /// `.session_approved` like an earlier one, so the flag stays the
    /// narrower fact. Callers that read
    /// something off the authorizer after an approval -- the `updatedInput`
    /// rewrite a `--permission-prompt-tool` or stream-json host attaches to
    /// its verdict -- need the narrower fact, or they read a verdict that was
    /// issued for a different call.
    prompted: bool = false,
};

/// True for the file-mutation tools that `acceptEdits` mode auto-approves.
/// Derived from the tool name, not the risk tier: many MEDIUM-tier tools
/// (Bash, GitCommit, Move, TeamDelete, ...) are NOT edits, so a tier-based
/// heuristic would over-approve them under acceptEdits. PRD #534 review fix.
///
/// Do NOT widen this set to cover Delete/Move/Copy in order to reach the
/// path-safety floor -- that would make acceptEdits silently auto-approve
/// destructive filesystem calls. `isPathSafetyTool` is the predicate for
/// that job.
pub fn isEditTool(name: []const u8) bool {
    const edit_tools = [_][]const u8{
        "Write",           "Edit",          "MultiEdit",
        "NotebookEdit",    "file_write",    "file_edit",
        "write",           "edit",          "multi_edit",
        "file_multi_edit", "notebook_edit",
    };
    for (edit_tools) |t| {
        if (std.mem.eql(u8, name, t)) return true;
    }
    return false;
}

/// True for the tools whose arguments the bypass-immune path-safety floor
/// must inspect: everything `isEditTool` covers, PLUS the destructive
/// filesystem tools.
///
/// Deliberately a separate predicate from `isEditTool`. That one answers
/// "does acceptEdits auto-approve this?"; this one answers "can this call
/// clobber a path?", which is a strictly larger set. `Delete`, `Move` and
/// `Copy` rewrite the filesystem every bit as thoroughly as `Write` does,
/// but because the floor was keyed off `isEditTool` they skipped it
/// entirely -- `Delete(path=".git/config")` sailed past the guard that
/// blocks the byte-identical `Write`.
pub fn isPathSafetyTool(name: []const u8) bool {
    if (isEditTool(name)) return true;
    const fs_tools = [_][]const u8{
        "Delete", "delete", "Move", "move", "Copy", "copy",
    };
    for (fs_tools) |t| {
        if (std.mem.eql(u8, name, t)) return true;
    }
    return false;
}

/// True for the synthetic tool that is not a tool at all: zcode's own
/// answer-delivery channel for a `--json-schema` run.
///
/// `StructuredOutput` carries the model's FINAL ANSWER as its arguments. Its
/// handler validates that payload against the active response schema and
/// returns either the canonical JSON or the validator's corrective message
/// (`tools/tool_dispatch.handleStructuredOutput`); it touches no file, runs no
/// command and reaches no network. There is nothing for a user to grant, and
/// no permission mode, rule or prompt should stand between the model and the
/// answer channel the run REQUIRES it to use.
///
/// Gating it was a self-inflicted deadlock. The call matched no rule, so the
/// generic tail asked `decide` for a verdict, `decide` answered `.ask`, and an
/// unattended `--print` run has nobody to ask -- so `evaluate` refused with
/// "permission mode requires interactive approval". The documented corrective
/// loop lives on that same dispatch path, so the model was never told what the
/// validator rejected; it re-sent the identical call; and the run ended with
/// zcode's own answer tool listed in the envelope's `permission_denials`.
///
/// Both spellings the dispatch table answers to, so this agrees with
/// `tools/tool_dispatch.zig`'s name table rather than drifting from it.
///
/// Deliberately NOT a blanket bypass: the justification is "there is nobody to
/// prompt", so the exemption skips the INTERACTIVE prompt and nothing else.
/// `agent_tools.executeToolCall` consults it below every operator control, and
/// each of these still decides the call: the enterprise policy's
/// `blocked_tools`, an active agent's `disallowedTools`,
/// `--allowedTools`/`--disallowedTools`/`--tools`, `--restricted` removal, the
/// sandbox and path-safety floors, a `PreToolUse` hook's deny, the permission
/// mode's veto, a settings.json `permissions.deny`/`allow`/`ask` rule, and a
/// `PermissionRequest` hook / `--permission-prompt-tool`. So an operator who
/// switched the tool off, or who answers for unattended runs programmatically,
/// still does.
///
/// What it skips is the gate's generic tail: `evaluate` and the terminal prompt
/// it would reach for. Keep it there -- hoisting it above the rule gate makes a
/// `deny` rule and the permission-prompt tool silently stop biting, since the
/// rule gate's `.refused` arm is a `deny` entry's only enforcement point.
pub fn isAnswerChannelTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "StructuredOutput") or
        std.mem.eql(u8, name, "structured_output");
}

/// The offending path plus the reason, when the path-safety floor trips.
pub const PathSafetyHit = struct {
    /// Borrowed from the caller's `args` string.
    path: []const u8,
    /// Which argument key carried it (for the operator-facing message).
    key: []const u8,
    verdict: path_safety.Verdict,
};

/// Run the bypass-immune path-safety floor over EVERY path-bearing
/// argument of a call, returning the first unsafe one (or null when the
/// tool is not path-bearing / all its paths are safe).
///
/// Iterating `sandbox.path_arg_keys` rather than probing a single `path`
/// argument is the point: `Move(from=".git/config", to="x")` and
/// `Copy(src="a", dst="~/.ssh/authorized_keys")` both hide the dangerous
/// side of the operation in an argument a one-key lookup never reads.
/// Sharing the key list with containment also means a future synonym is
/// registered once, in sandbox.zig, for both gates.
pub fn pathSafetyVerdict(name: []const u8, args: []const u8) ?PathSafetyHit {
    var buf: [max_path_safety_hits]PathSafetyHit = undefined;
    const hits = pathSafetyVerdicts(name, args, &buf);
    if (hits.len == 0) return null;
    return hits[0];
}

/// Upper bound on the hits `pathSafetyVerdicts` can report: one per
/// path-bearing argument key.
pub const max_path_safety_hits = sandbox.path_arg_keys.len;

/// EVERY unsafe path-bearing argument of a call, in `path_arg_keys` order.
///
/// Returning only the first hit is what let a two-ended tool spoof consent.
/// `Copy(src=".git/payload", dst="~/.ssh/authorized_keys")` reported the `src`
/// hit, the user was prompted about a routine-looking `.git` touch, and the
/// approval that followed was recorded call-wide -- so the destination was
/// never named in any prompt and never re-checked, and the copy installed an
/// SSH backdoor. The caller has to see every hit to ask about every hit.
///
/// Writes into `out` and returns a slice of it, so this stays allocation-free
/// on the hot gate path.
pub fn pathSafetyVerdicts(
    name: []const u8,
    args: []const u8,
    out: *[max_path_safety_hits]PathSafetyHit,
) []const PathSafetyHit {
    if (!isPathSafetyTool(name)) return out[0..0];
    var n: usize = 0;
    for (sandbox.path_arg_keys) |key| {
        const value = sandbox.pathArg(args, key) orelse continue;
        // `path_safety_mode`, not `path_safety`: the gate has to see the
        // protected-path exceptions qualified on the session's mode, or the
        // agent is prompted (and, unattended, refused) for every write the
        // auto-memory feature is made of. See `core/path_safety_mode.zig`.
        const verdict = path_safety_mode.check(value);
        if (verdict.isSafe()) continue;
        out[n] = .{ .path = value, .key = key, .verdict = verdict };
        n += 1;
    }
    return out[0..n];
}

/// Does ANY path-bearing argument of this call name a path the bypass-immune
/// floor calls unsafe -- a credential directory (`.ssh`, `.aws`, `.gnupg`,
/// `.kube`), a credential or shell-startup FILE (`id_rsa`, `.netrc`,
/// `.bashrc`), zcode's own config, a persistence directory or a suspicious
/// path pattern?
///
/// Deliberately NOT gated on `isPathSafetyTool`, which is the one difference
/// from `pathSafetyVerdicts`. That function answers the floor's own question
/// -- "can this call clobber a path?" -- and so is keyed to the tools that
/// write. This one answers a different question for a caller that is not the
/// floor: "would a GRANT over this call hand out a protected path?" The
/// caller (`agent_tools.bareAllowRuleWidensTool`) asks it about the READ
/// tools, which is exactly the set the floor does not cover: `path_safety`
/// is consulted nowhere on the read path, neither at the agent gate
/// (`pathSafetyGate` -> `isPathSafetyTool`) nor in the tool layer
/// (`tools/file.zig` calls `pathSafetyRefusal` only from `write`/`edit`/
/// `multiEdit`). Reading `~/.ssh/id_rsa` is not a clobber, so there is
/// nothing to add to the floor; pre-approving it unprompted is a different
/// matter, and this is the predicate for that.
///
/// Values are trimmed of quoting the same way `sandbox.callNamesNetworkPath`
/// trims them, and read through the one `path_arg_keys`/`pathArg` pair
/// containment uses, so a path cannot hide under a spelling only the
/// dispatcher looks at.
pub fn callNamesProtectedPath(args: []const u8) bool {
    for (sandbox.path_arg_keys) |key| {
        const value = sandbox.pathArg(args, key) orelse continue;
        // Mode-aware for the same reason the floor is: a bare allow rule that
        // would widen onto this run's own auto-memory markdown is not handing
        // out a protected path, because that path is not one in this mode.
        if (!path_safety_mode.check(std.mem.trim(u8, value, " \t\"'")).isSafe()) return true;
    }
    return false;
}

/// Does this call reach the point where somebody has to answer for it?
///
/// True exactly when `evaluate`, given the same mode/tier/flags, would consult
/// the approver callback -- and therefore also exactly when it would refuse for
/// want of one in an unattended run. False when the mode has already decided
/// (bypassPermissions allows, plan mode denies an edit, yolo approves, an
/// unknown mode fails closed): nothing is pending, so nobody is being asked.
///
/// This is the predicate the `PermissionRequest` hook fires on. That event is
/// documented as firing "when a tool call needs a permission decision", and the
/// headless contract that depends on it -- "Anything that would prompt is
/// denied unless a PermissionRequest hook allows it" -- is about this branch
/// specifically. Without the predicate the gate would have to either fire the
/// event on every call no rule matched (including the LOW-tier reads the mode
/// silently auto-approves) or re-derive the branch structure and drift from it.
///
/// `interactive` is deliberately NOT a parameter: whether a prompt can be
/// *answered* is a different question from whether one is *pending*, and the
/// unattended run where no answer is possible is the case that most needs the
/// hook to fire.
pub fn needsApproverDecision(
    approval_mode: []const u8,
    tier: types.RiskTier,
    is_edit: bool,
    auto_approve_high: bool,
    yolo_mode: bool,
) bool {
    if (tier == .BLOCKED) return false;
    if (yolo_mode) return false;

    if (permission_decision.isDecidableModeName(approval_mode)) {
        const mode = permission_decision.modeFromString(approval_mode);
        if (permission_decision.decide(mode, null, tier, is_edit, false) != .ask) return false;
        return !(auto_approve_high and tier == .HIGH);
    }
    if (std.mem.eql(u8, approval_mode, "strict")) {
        if (tier == .LOW) return false;
        return !(auto_approve_high and tier == .HIGH);
    }
    if (std.mem.eql(u8, approval_mode, "manual")) {
        return !auto_approve_high;
    }
    if (std.mem.eql(u8, approval_mode, "tiered-auto")) {
        if (tier == .LOW or tier == .MEDIUM) return false;
        return !(auto_approve_high and tier == .HIGH);
    }
    // Unknown mode: `evaluate` denies without consulting anybody.
    return false;
}

pub fn evaluate(
    approval_mode: []const u8,
    tier: types.RiskTier,
    is_edit: bool,
    interactive: bool,
    auto_approve_high: bool,
    yolo_mode: bool,
    prompt_ctx: ?*anyopaque,
    prompt_cb: ?*const fn (ctx: *anyopaque, message: []const u8) anyerror!types.ApprovalResponse,
    tool_description: ?[]const u8,
) !Decision {
    if (tier == .BLOCKED) {
        return .{ .approved = false, .state = .blocked, .reason = "blocked by policy" };
    }

    if (yolo_mode) {
        return .{ .approved = true, .state = .bypass_approved, .reason = "approved by yolo mode (--dangerously-skip-permissions)" };
    }

    // Claude Code reference permission modes (PRD #534 P2). Rules and session
    // memory are applied upstream in the tool gate, so here we pass null/false
    // and let the mode + tier + is_edit drive the outcome. is_edit is supplied
    // by the caller from the tool name (see isEditTool), not guessed from tier.
    // `isDecidableModeName`, not `isReferenceModeName`: the baseline
    // `default` is a mode `decide` resolves (ask-on-tier) but deliberately
    // NOT a "reference mode name", and dispatching on the narrower predicate
    // left it with no branch here at all -- it fell past every legacy string
    // compare to the terminal unknown-mode denial below.
    if (permission_decision.isDecidableModeName(approval_mode)) {
        const mode = permission_decision.modeFromString(approval_mode);
        const outcome = permission_decision.decide(mode, null, tier, is_edit, false);
        switch (outcome) {
            .allow => return if (mode == .bypassPermissions)
                .{ .approved = true, .state = .bypass_approved, .reason = "approved by bypassPermissions mode" }
            else
                .{ .approved = true, .state = .auto_approved, .reason = "approved by permission mode" },
            .deny => return .{ .approved = false, .state = .denied, .reason = "denied by permission mode" },
            .ask => {
                if (auto_approve_high and tier == .HIGH) {
                    return .{ .approved = true, .state = .flag_approved, .reason = "auto-approved by --auto-approve-high" };
                }
                if (!interactive or prompt_cb == null or prompt_ctx == null) {
                    return .{ .approved = false, .state = .denied, .reason = "permission mode requires interactive approval" };
                }
                const msg = tool_description orelse "Approve action?";
                const response = try prompt_cb.?(prompt_ctx.?, msg);
                return switch (response) {
                    .approve => .{ .approved = true, .state = .user_approved, .reason = "approved by user", .prompted = true },
                    .approve_always => .{ .approved = true, .state = .session_approved, .reason = "approved always for session", .prompted = true },
                    .deny => .{ .approved = false, .state = .denied, .reason = "denied by user", .prompted = true },
                };
            },
        }
    }

    if (std.mem.eql(u8, approval_mode, "strict")) {
        if (tier == .LOW) {
            return .{ .approved = true, .state = .auto_approved, .reason = "strict low-risk auto-approved" };
        }

        if (auto_approve_high and tier == .HIGH) {
            return .{ .approved = true, .state = .flag_approved, .reason = "auto-approved by --auto-approve-high" };
        }

        if (!interactive or prompt_cb == null or prompt_ctx == null) {
            return .{ .approved = false, .state = .denied, .reason = "strict mode requires explicit approval" };
        }

        const msg = tool_description orelse "Approve strict-mode action?";
        const response = try prompt_cb.?(prompt_ctx.?, msg);
        return switch (response) {
            .approve => .{ .approved = true, .state = .user_approved, .reason = "approved by user", .prompted = true },
            .approve_always => .{ .approved = true, .state = .session_approved, .reason = "approved always for session", .prompted = true },
            .deny => .{ .approved = false, .state = .denied, .reason = "denied by user", .prompted = true },
        };
    }

    if (std.mem.eql(u8, approval_mode, "manual")) {
        if (auto_approve_high) {
            return .{ .approved = true, .state = .flag_approved, .reason = "auto-approved by --auto-approve-high" };
        }
        if (!interactive or prompt_cb == null or prompt_ctx == null) {
            return .{ .approved = false, .state = .denied, .reason = "manual mode requires interactive approval" };
        }
        const msg = tool_description orelse "Approve tool invocation?";
        const response = try prompt_cb.?(prompt_ctx.?, msg);
        return switch (response) {
            .approve => .{ .approved = true, .state = .user_approved, .reason = "approved by user", .prompted = true },
            .approve_always => .{ .approved = true, .state = .session_approved, .reason = "approved always for session", .prompted = true },
            .deny => .{ .approved = false, .state = .denied, .reason = "denied by user", .prompted = true },
        };
    }

    if (std.mem.eql(u8, approval_mode, "tiered-auto")) {
        if (tier == .LOW or tier == .MEDIUM) {
            return .{ .approved = true, .state = .auto_approved, .reason = "tiered-auto low/medium auto-approved" };
        }

        if (auto_approve_high and tier == .HIGH) {
            return .{ .approved = true, .state = .flag_approved, .reason = "auto-approved by --auto-approve-high" };
        }

        if (!interactive or prompt_cb == null or prompt_ctx == null) {
            return .{ .approved = false, .state = .denied, .reason = "high-risk requires interactive approval" };
        }

        const msg = tool_description orelse "Approve high-risk action?";
        const response = try prompt_cb.?(prompt_ctx.?, msg);
        return switch (response) {
            .approve => .{ .approved = true, .state = .user_approved, .reason = "approved by user", .prompted = true },
            .approve_always => .{ .approved = true, .state = .session_approved, .reason = "approved always for session", .prompted = true },
            .deny => .{ .approved = false, .state = .denied, .reason = "denied by user", .prompted = true },
        };
    }

    return .{ .approved = false, .state = .denied, .reason = "unknown approval mode" };
}

const testing = std.testing;

test "isEditTool recognizes edit tools only" {
    try testing.expect(isEditTool("Write"));
    try testing.expect(isEditTool("Edit"));
    try testing.expect(isEditTool("NotebookEdit"));
    // snake_case dispatch aliases for the same tools (tool_dispatch.zig)
    try testing.expect(isEditTool("multi_edit"));
    try testing.expect(isEditTool("file_multi_edit"));
    try testing.expect(isEditTool("notebook_edit"));
    try testing.expect(!isEditTool("Bash"));
    try testing.expect(!isEditTool("GitCommit"));
    // Move stays OUT: acceptEdits must not auto-approve a destructive
    // filesystem call. It reaches the path-safety floor via
    // isPathSafetyTool instead.
    try testing.expect(!isEditTool("Move"));
    try testing.expect(!isEditTool("Delete"));
    try testing.expect(!isEditTool("Copy"));
}

test "isPathSafetyTool covers the destructive filesystem tools too" {
    for ([_][]const u8{
        "Write",  "Edit",   "MultiEdit", "NotebookEdit",
        "Delete", "delete", "Move",      "move",
        "Copy",   "copy",
    }) |name| {
        try testing.expect(isPathSafetyTool(name));
    }
    // Not path-bearing: must not be dragged into the floor.
    try testing.expect(!isPathSafetyTool("Bash"));
    try testing.expect(!isPathSafetyTool("GitCommit"));
    try testing.expect(!isPathSafetyTool("SendMessage"));
}

test "path-safety floor inspects Delete's path argument" {
    // Before Delete reached the floor, this was a silent, unprompted
    // removal of the repo's git config under the default profile.
    const hit = pathSafetyVerdict("Delete", "path=.git/config;recursive=false");
    try testing.expect(hit != null);
    try testing.expect(hit.?.verdict == .dangerous_dir);
    try testing.expectEqualStrings(".git", hit.?.verdict.dangerous_dir);
    try testing.expectEqualStrings("path", hit.?.key);
}

test "path-safety floor inspects Move's from/to and Copy's src/dst" {
    // The dangerous side of a move/copy hides in an argument that a
    // single-key `path` lookup never reads.
    const from_hit = pathSafetyVerdict("Move", "from=.git/config;to=notes.txt");
    try testing.expect(from_hit != null);
    try testing.expectEqualStrings("from", from_hit.?.key);

    const to_hit = pathSafetyVerdict("Move", "from=notes.txt;to=.claude/settings.json");
    try testing.expect(to_hit != null);
    try testing.expectEqualStrings("to", to_hit.?.key);

    const dst_hit = pathSafetyVerdict("Copy", "src=payload.txt;dst=~/.ssh/authorized_keys");
    try testing.expect(dst_hit != null);
    try testing.expectEqualStrings("dst", dst_hit.?.key);
    try testing.expect(dst_hit.?.verdict == .dangerous_dir);
}

test "path-safety floor sees the file_path synonym" {
    const hit = pathSafetyVerdict("Write", "file_path=~/.aws/credentials;content=x");
    try testing.expect(hit != null);
    try testing.expectEqualStrings("file_path", hit.?.key);
}

test "path-safety floor leaves ordinary in-repo operations alone" {
    // Do not over-block: legitimate calls must return null.
    try testing.expect(pathSafetyVerdict("Write", "file_path=src/x.zig;content=y") == null);
    try testing.expect(pathSafetyVerdict("Move", "from=src/a.zig;to=src/b.zig") == null);
    try testing.expect(pathSafetyVerdict("Copy", "src=src/a.zig;dst=src/b.zig") == null);
    try testing.expect(pathSafetyVerdict("Delete", "path=build/out.o") == null);
    // A non-path tool is never inspected even when it carries a `to` arg.
    try testing.expect(pathSafetyVerdict("SendMessage", "to=.git/config;message=hi") == null);
}

test "tiered auto low approved" {
    const decision = try evaluate("tiered-auto", .LOW, false, false, false, false, null, null, null);
    try testing.expect(decision.approved);
}

test "manual non-interactive denied" {
    const decision = try evaluate("manual", .LOW, false, false, false, false, null, null, null);
    try testing.expect(!decision.approved);
}

test "yolo mode auto-approves non-blocked tiers" {
    const low = try evaluate("strict", .LOW, false, true, false, true, null, null, null);
    const high = try evaluate("strict", .HIGH, false, true, false, true, null, null, null);
    try testing.expect(low.approved);
    try testing.expect(high.approved);
}

test "DATA-05: nobody-asked approvals never claim a person approved them" {
    // Regression: `--dangerously-skip-permissions` and `--auto-approve-high`
    // both reported `.user_approved`, so the audit log said a person had
    // approved a HIGH-risk call that no person ever saw.
    const modes = [_][]const u8{ "default", "manual", "strict", "tiered-auto", "acceptEdits", "plan", "bypassPermissions", "dontAsk" };
    const tiers = [_]types.RiskTier{ .LOW, .MEDIUM, .HIGH };
    for (modes) |mode| {
        for (tiers) |tier| {
            // No approver: whatever is approved here was approved by nobody.
            for ([_]bool{ false, true }) |auto_high| {
                for ([_]bool{ false, true }) |yolo| {
                    const d = try evaluate(mode, tier, false, true, auto_high, yolo, null, null, null);
                    try testing.expect(d.state != .user_approved);
                    try testing.expect(!d.prompted);
                    if (yolo) try testing.expectEqual(types.ApprovalState.bypass_approved, d.state);
                }
            }
        }
    }
    const flag = try evaluate("strict", .HIGH, false, true, true, false, null, null, null);
    try testing.expectEqual(types.ApprovalState.flag_approved, flag.state);
    const bypass = try evaluate("bypassPermissions", .HIGH, false, false, false, false, null, null, null);
    try testing.expectEqual(types.ApprovalState.bypass_approved, bypass.state);
    const low = try evaluate("default", .LOW, false, false, false, false, null, null, null);
    try testing.expectEqual(types.ApprovalState.auto_approved, low.state);
}

test "reference mode bypassPermissions approves non-blocked" {
    const d = try evaluate("bypassPermissions", .HIGH, false, false, false, false, null, null, null);
    try testing.expect(d.approved);
    const blocked = try evaluate("bypassPermissions", .BLOCKED, false, false, false, false, null, null, null);
    try testing.expect(!blocked.approved);
}

test "reference mode acceptEdits auto-approves edits, not non-edit MEDIUM tools" {
    // an edit tool at MEDIUM (is_edit=true) is auto-approved
    const edit = try evaluate("acceptEdits", .MEDIUM, true, false, false, false, null, null, null);
    try testing.expect(edit.approved);
    // a NON-edit MEDIUM tool (e.g. Bash/GitCommit, is_edit=false) is NOT auto-approved
    const nonedit = try evaluate("acceptEdits", .MEDIUM, false, false, false, false, null, null, null);
    try testing.expect(!nonedit.approved);
    // high-risk still denied non-interactive
    const high = try evaluate("acceptEdits", .HIGH, false, false, false, false, null, null, null);
    try testing.expect(!high.approved);
}

test "reference mode plan denies non-read tiers" {
    const low = try evaluate("plan", .LOW, false, false, false, false, null, null, null);
    const med = try evaluate("plan", .MEDIUM, false, false, false, false, null, null, null);
    try testing.expect(low.approved);
    try testing.expect(!med.approved);
}

test "reference mode dontAsk denies high without rules" {
    const high = try evaluate("dontAsk", .HIGH, false, true, false, false, null, null, null);
    try testing.expect(!high.approved);
    const low = try evaluate("dontAsk", .LOW, false, true, false, false, null, null, null);
    try testing.expect(low.approved);
}

test "the answer channel is recognised under both dispatch spellings and nothing else" {
    // The predicate the tool gate exempts from the approval decision. It must
    // cover both names `tools/tool_dispatch.zig`'s table answers to -- the gate
    // sees whichever one the model emitted -- and it must stay that narrow: a
    // name that merely LOOKS related is an ordinary tool, and widening this
    // would hand an unattended run a silent auto-approval it never asked for.
    try testing.expect(isAnswerChannelTool("StructuredOutput"));
    try testing.expect(isAnswerChannelTool("structured_output"));

    try testing.expect(!isAnswerChannelTool("StructuredOutputWrite"));
    try testing.expect(!isAnswerChannelTool("structured_output_write"));
    try testing.expect(!isAnswerChannelTool("Structured"));
    try testing.expect(!isAnswerChannelTool("Write"));
    try testing.expect(!isAnswerChannelTool("Bash"));
    try testing.expect(!isAnswerChannelTool(""));

    // And it is a DIFFERENT question from the two path-shaped predicates, so
    // exempting it cannot drag the path-safety floor along with it.
    try testing.expect(!isEditTool("StructuredOutput"));
    try testing.expect(!isPathSafetyTool("StructuredOutput"));
}

test "the `default` baseline mode is evaluated, never treated as an unknown mode" {
    // Regression: `config_parse.applyHeadlessManualDefault` installs the
    // string "default" for a flagless `--print` run, and
    // `permission_decision.isReferenceModeName` deliberately excludes it, so
    // the branch above fell through every legacy string compare to the
    // terminal "unknown approval mode" denial. That denied EVERY call no rule
    // matched -- including a LOW-tier Read inside the workspace, which the
    // mode's own contract allows ("Calls needing approval are denied", not
    // "every call is denied"), so `zcode -p "summarise README.md"` could not
    // read anything.
    const low = try evaluate("default", .LOW, false, false, false, false, null, null, null);
    try testing.expect(low.approved);
    try testing.expectEqual(types.ApprovalState.auto_approved, low.state);
    try testing.expect(!std.mem.eql(u8, low.reason, "unknown approval mode"));

    // The fail-closed half still holds: a tier that needs approval is denied
    // when there is nobody to ask.
    const med = try evaluate("default", .MEDIUM, false, false, false, false, null, null, null);
    try testing.expect(!med.approved);
    try testing.expect(!std.mem.eql(u8, med.reason, "unknown approval mode"));
    const high = try evaluate("default", .HIGH, false, false, false, false, null, null, null);
    try testing.expect(!high.approved);

    // "manual" is the reference's documented alias for "default" and keeps its
    // own stricter legacy branch (every tier asks), so it must NOT start
    // auto-approving LOW.
    const manual_low = try evaluate("manual", .LOW, false, false, false, false, null, null, null);
    try testing.expect(!manual_low.approved);

    // A genuinely unknown mode string still fails closed with that reason.
    const bogus = try evaluate("no-such-mode", .LOW, false, false, false, false, null, null, null);
    try testing.expect(!bogus.approved);
    try testing.expectEqualStrings("unknown approval mode", bogus.reason);
}

// Exhaustive cross-product check that `needsApproverDecision` agrees with
// `evaluate` on every combination the gate can hand either of them.
//
// The predicate necessarily restates `evaluate`'s branch structure, and a
// hand-written sample of cases would let the two drift apart silently -- a
// drift whose symptom is a `PermissionRequest` hook that stops firing on
// exactly the calls it exists to rescue. So the agreement is asserted
// directly: run `evaluate` with a recording approver and compare whether it
// was consulted against what the predicate said.
test "needsApproverDecision agrees with evaluate on every mode/tier/flag combination" {
    const Recorder = struct {
        called: bool = false,
        fn cb(ctx: *anyopaque, _: []const u8) anyerror!types.ApprovalResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.called = true;
            return .approve;
        }
    };

    const modes = [_][]const u8{
        "default",      "manual",            "acceptEdits", "accept-edits",
        "plan",         "bypassPermissions", "bypass",      "dontAsk",
        "dont-ask",     "auto",              "strict",      "tiered-auto",
        "no-such-mode",
    };
    const tiers = [_]types.RiskTier{ .LOW, .MEDIUM, .HIGH, .BLOCKED };

    for (modes) |mode| {
        for (tiers) |tier| {
            for ([_]bool{ false, true }) |is_edit| {
                for ([_]bool{ false, true }) |auto_high| {
                    for ([_]bool{ false, true }) |yolo| {
                        var rec: Recorder = .{};
                        _ = try evaluate(
                            mode,
                            tier,
                            is_edit,
                            true, // interactive, so the callback is reachable
                            auto_high,
                            yolo,
                            @ptrCast(&rec),
                            Recorder.cb,
                            "desc",
                        );
                        const predicted = needsApproverDecision(mode, tier, is_edit, auto_high, yolo);
                        if (predicted != rec.called) {
                            std.debug.print(
                                "mismatch: mode={s} tier={t} is_edit={} auto_high={} yolo={} predicted={} consulted={}\n",
                                .{ mode, tier, is_edit, auto_high, yolo, predicted, rec.called },
                            );
                            return error.PredicateDisagreesWithEvaluate;
                        }
                    }
                }
            }
        }
    }
}
