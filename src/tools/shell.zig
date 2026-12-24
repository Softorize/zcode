const std = @import("std");
const comptime_str = @import("../core/comptime_str.zig");
const std_io = @import("../core/std_io.zig");
const rt = @import("zcode_runtime");
const rng = @import("../core/rng.zig");
const clock = @import("../core/clock.zig");
const builtin = @import("builtin");
const sandbox_mod = @import("../core/sandbox.zig");
const sandbox_settings = @import("../core/sandbox_settings.zig");
const sandbox_protected = @import("../core/sandbox_protected.zig");
const credential_sentinel = @import("../core/credential_sentinel.zig");
const http_common = @import("../providers/common.zig");
const hint_protocol = @import("../core/hint_protocol.zig");
const tool_helpers = @import("helpers.zig");
const tool_error = @import("tool_error.zig");
const security = @import("bash_security.zig");
const bash_ast = @import("../core/bash_ast.zig");
const command_semantics = @import("../core/command_semantics.zig");
const containsIgnoreCase = @import("../core/parse_helpers.zig").containsIgnoreCase;
const env_mod = @import("../core/env.zig");
const env_validation = @import("../core/env_validation.zig");
const config_mod = @import("../core/config.zig");
const tmux_socket = @import("../core/tmux_socket.zig");
const trace_context = @import("../core/trace_context.zig");
const streaming_child = @import("../core/streaming_child.zig");
const resource_limits = @import("../core/resource_limits.zig");

/// reliability-06: the cancel probe handed to `streaming_child`. Reads the
/// same `cancel_requested` flag the spinner thread sets on Esc-Esc / Ctrl+C,
/// which is what already made cancellation work during a *model* call.
fn shellCancelRequested(_: ?*anyopaque) bool {
    return http_common.isCancelRequested();
}

/// Settings-sourced env pairs (settings-02) applied to spawned tools before
/// the session env. Borrowed; the backing slices outlive the plan (they live
/// on Config). Empty slice = no settings env, preserving the historical
/// inherit-the-raw-process-env path.
const SettingsEnv = []const config_mod.EnvPair;

// ── Documented subprocess-environment seams ──────────────────────────────
//
// Four operator-facing variables shape the environment a Bash command runs
// in. Every one of them is read from zcode's OWN environment and never from
// the model's tool input, so they sit at the operator's trust level, right
// next to PATH:
//
//   CLAUDE_CODE_SESSION_ID            exported into the child by us, so a
//                                     script can correlate itself with the
//                                     session that invoked it
//   CLAUDE_ENV_FILE                   sourced in the child shell before EACH
//                                     command, in the same shell process
//   CLAUDE_CODE_SHELL_PREFIX          wraps the command line, which the
//                                     wrapper receives as one shell-quoted
//                                     argument in `$1`
//   CLAUDE_CODE_SUBPROCESS_ENV_SCRUB  turns the credential scrub on for every
//                                     Bash child, sandboxed or not
//   CLAUDE_CODE_SCRIPT_CAPS           caps how many times a named script may
//                                     be invoked this session, and is in
//                                     force only while the scrub is on
//
// None of them belongs on `core/managed_security.zig`'s `SAFE_ENV_VARS`: a
// managed config file that sets CLAUDE_CODE_SHELL_PREFIX or CLAUDE_ENV_FILE is
// asking to run admin-supplied shell code on every command, so it has to keep
// going through that file's approval prompt. That list stays untouched.

/// The per-call inputs that decide what environment a Bash child gets.
///
/// This replaced a bare `settings_env` parameter threaded through all five
/// plan builders. The session id needed exactly the same route, and a second
/// positional `?[]const u8` next to `snapshot_path` would have been one
/// argument-order slip away from sourcing the session id as a shell script.
pub const ChildEnv = struct {
    /// settings.json `[env]` pairs (settings-02). Borrowed -- the backing
    /// slices live on Config, which outlives the plan.
    settings_env: SettingsEnv = &.{},
    /// This session's id, exported as `CLAUDE_CODE_SESSION_ID`. Null at call
    /// sites with no session in reach (`shell.run`, `runWithSnapshot`, unit
    /// tests); those export nothing rather than an empty value, so a script
    /// reading `${CLAUDE_CODE_SESSION_ID:-}` can still tell the difference.
    session_id: ?[]const u8 = null,
};

/// Read an operator-supplied env var as a non-empty, whitespace-trimmed
/// value, or null when it is unset or blank. Shared by the two path-valued
/// seams so "set but empty" means "not set" in both.
fn envSeamValue(name: []const u8) ?[]const u8 {
    const raw = env_mod.getenv(name) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimmed;
}

/// `CLAUDE_ENV_FILE`: a shell script the operator wants run before EACH Bash
/// command, in the same shell process, so the file's exports are visible to
/// that command. Sourcing it per command IS the mechanism -- an export made
/// by one Bash command never survives into the next one -- which is what
/// makes it able to keep a virtualenv or conda activation alive.
///
/// Not to be confused with `core/hooks.zig`'s use of the same name: there WE
/// set CLAUDE_ENV_FILE in a *hook's* environment, pointing at a temp file the
/// hook may write exports INTO for `session_env.mergeEnvFile` to pick up.
/// That path never puts the variable into zcode's own environment, so reading
/// it here picks up only an operator-supplied path.
fn claudeEnvFilePath() ?[]const u8 {
    return envSeamValue("CLAUDE_ENV_FILE");
}

/// `CLAUDE_CODE_SHELL_PREFIX`: shell text that wraps every command this tool
/// spawns, for logging or auditing.
fn shellPrefix() ?[]const u8 {
    return envSeamValue("CLAUDE_CODE_SHELL_PREFIX");
}

/// `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`: the operator asked for the documented
/// credential scrub on every Bash child -- including the ones whose sandbox
/// profile imposes no isolation, which until now inherited the raw parent
/// environment whenever nothing else happened to need a custom env map.
pub fn subprocessEnvScrubEnabled() bool {
    return env_mod.isEnvTruthy("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
}

// ── CLAUDE_CODE_SCRIPT_CAPS: per-session invocation caps ─────────────────
//
// The other half of the control `subprocessEnvScrubEnabled` reads. Documented
// (env-vars reference): "JSON object limiting how many times specific scripts
// may be invoked per session when `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` is set.
// Keys are substrings matched against the command text; values are integer
// call limits. For example, `{"deploy.sh": 2}` allows `deploy.sh` to be called
// at most twice. Matching is substring-based so shell-expansion tricks like
// `./scripts/deploy.sh $(evil)` still count against the cap. Runtime fan-out
// via `xargs` or `find -exec` is not detected; this is a defense-in-depth
// control."
//
// It is the only documented way to bound how often an unattended run may fire
// a deploy script, so the counter has to be charged BEFORE the spawn and the
// refusal has to reach the model as an error result -- a cap that reports
// success is a cap that silently does nothing.

/// The variable's name, so the `/env` registry and the tests spell it once.
pub const SCRIPT_CAPS_ENV = "CLAUDE_CODE_SCRIPT_CAPS";

/// At most this many of a command's matching cap entries are honoured. A
/// fixed array rather than a growing list, because this runs on the path of
/// every Bash command and the object it reads is operator-supplied.
const MAX_SCRIPT_CAPS: usize = 64;

/// One `{"<substring>": <limit>}` entry that applies to the command in hand.
const MatchedCap = struct {
    /// Borrows the parse arena, which lives until the charge is decided.
    key: []const u8,
    limit: u32,
};

/// The session's per-key invocation counts. Keyed by the cap's own substring,
/// because that is what the limit is declared against: two different commands
/// that both mention `deploy.sh` share one budget, which is the point.
///
/// Session-scoped means process-scoped here -- one zcode run is one session --
/// so the keys are owned out of `rt.gpa` and live until exit. Guarded because
/// `concurrent_executor` runs Bash calls on a thread pool, and a cap that can
/// be raced is not a cap.
var script_cap_counts: std.StringHashMapUnmanaged(u32) = .empty;
var script_cap_mutex: std.Io.Mutex = .init;

/// The integer call limit one cap entry declares.
///
/// "values are integer call limits", so anything else is a cap the operator
/// wrote and we cannot read. That must not read as "unlimited": a typo would
/// then silently retire the control, which is the exact failure this variable
/// exists to prevent. It reads as 0 instead, which refuses the first matching
/// command and puts the malformed cap in front of the operator immediately.
fn scriptCapLimit(value: std.json.Value) u32 {
    return switch (value) {
        .integer => |n| if (n <= 0) 0 else std.math.cast(u32, n) orelse std.math.maxInt(u32),
        // std.json spills an integer too large for i64 into `number_string`;
        // such a cap is still an integer, and still enormous.
        .number_string => |text| if (std.fmt.parseInt(u64, text, 10)) |n|
            (if (n == 0) 0 else std.math.cast(u32, n) orelse std.math.maxInt(u32))
        else |_|
            0,
        else => 0,
    };
}

/// What `chargeScriptCaps` decided about one command.
pub const ScriptCapOutcome = union(enum) {
    /// The command may run. Either no cap applies (the scrub is off, the
    /// variable is unset or unusable, or no key matched) or every matching
    /// key had room and has now been charged one invocation.
    allowed,
    /// A matching key has already been invoked its full `limit` times this
    /// session, so the command was not started. `key` is owned by the
    /// allocator passed to `chargeScriptCaps`.
    refused: struct { key: []u8, limit: u32 },
};

/// Charge one invocation of `command` against this session's script caps.
///
/// Fail-closed in the two places it can be: a key at its limit refuses the
/// command (nothing is spawned), and a cap value that is not an integer counts
/// as 0 rather than as no cap at all. The one place it deliberately does not
/// invent a limit is a value that is not a JSON object at all -- there is then
/// no key to bound and no limit to bound it by, so the variable is ignored
/// with a warning rather than turned into a blanket refusal of every command
/// in the session.
///
/// Charging happens here, before the spawn, and only for a command that is
/// actually about to run: a command refused by one key must not consume a slot
/// of another key it happened to mention, so the matching keys are checked in
/// full before any of them is charged.
pub fn chargeScriptCaps(allocator: std.mem.Allocator, command: []const u8) !ScriptCapOutcome {
    // "when CLAUDE_CODE_SUBPROCESS_ENV_SCRUB is set" -- the cap is a property
    // of that control, not a knob of its own.
    if (!subprocessEnvScrubEnabled()) return .allowed;
    const raw = envSeamValue(SCRIPT_CAPS_ENV) orelse return .allowed;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = rt.json_safe.parseFromSlice(std.json.Value, arena, raw, .{}) catch {
        std.log.warn("{s} is not valid JSON; no script caps are in force", .{SCRIPT_CAPS_ENV});
        return .allowed;
    };
    if (parsed.value != .object) {
        std.log.warn("{s} is not a JSON object; no script caps are in force", .{SCRIPT_CAPS_ENV});
        return .allowed;
    }

    var matched: [MAX_SCRIPT_CAPS]MatchedCap = undefined;
    var matched_len: usize = 0;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (matched_len == MAX_SCRIPT_CAPS) break;
        const key = entry.key_ptr.*;
        // An empty key is a substring of every command, so honouring it would
        // cap the whole session under one counter. That is a typo, not a
        // documented cap ("keys are substrings matched against the command
        // text"), so it is skipped rather than applied to everything.
        if (key.len == 0) continue;
        if (std.mem.indexOf(u8, command, key) == null) continue;
        matched[matched_len] = .{ .key = key, .limit = scriptCapLimit(entry.value_ptr.*) };
        matched_len += 1;
    }
    if (matched_len == 0) return .allowed;
    const matches = matched[0..matched_len];

    script_cap_mutex.lockUncancelable(rt.io);
    defer script_cap_mutex.unlock(rt.io);

    for (matches) |m| {
        const used = script_cap_counts.get(m.key) orelse 0;
        if (used >= m.limit) {
            return .{ .refused = .{ .key = try allocator.dupe(u8, m.key), .limit = m.limit } };
        }
    }
    for (matches) |m| {
        if (script_cap_counts.getPtr(m.key)) |count| {
            count.* += 1;
        } else {
            const owned = try rt.gpa.dupe(u8, m.key);
            errdefer rt.gpa.free(owned);
            try script_cap_counts.put(rt.gpa, owned, 1);
        }
    }
    return .allowed;
}

/// Drop the session's cap counters. Only tests call it -- a real session's
/// counters are meant to last exactly as long as the session.
pub fn resetScriptCapCountsForTest() void {
    script_cap_mutex.lockUncancelable(rt.io);
    defer script_cap_mutex.unlock(rt.io);
    var it = script_cap_counts.keyIterator();
    while (it.next()) |key| rt.gpa.free(key.*);
    script_cap_counts.clearAndFree(rt.gpa);
}

/// The tool result for a command a script cap refused.
///
/// Opens with `tool_error`'s marker so the `tool_result` block carries
/// `is_error: true`: the model asked for a command that did not run, and
/// reporting that as a successful call is how a cap becomes invisible. The
/// `[shell_result]` trailer reports `not_executed` for the same reason the
/// redirect/interactive refusals do -- there was no child, so there is no exit
/// status to interpret.
pub fn formatScriptCapRefusal(
    allocator: std.mem.Allocator,
    key: []const u8,
    limit: u32,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print(
        "{s}\n[script_cap_reached=true]\n[script_cap_key={s}]\n[script_cap_limit={d}]\nThis command was not executed. {s} allows a command matching `{s}` to be invoked at most {d} time(s) per session, and that many have already run. Do not retry it; tell the user the session's script cap for `{s}` is spent.\n",
        .{ tool_error.marker, key, limit, SCRIPT_CAPS_ENV, key, limit, key },
    );
    try appendShellResultContract(&out, .{
        .sandbox_profile = "not_started",
        .sandbox_status = "not_started",
        .exit_code = null,
        .termination = "script_cap",
        .return_code_interpretation = "not_executed",
        .no_output_expected = false,
        .output_truncated = false,
        .max_output_bytes = 0,
        .timed_out = false,
        .cancelled = false,
    });
    return out.toOwnedSlice();
}

/// Decide whether the child's stdin should be closed (pointed at
/// /dev/null) for a non-interactive bash command. We close stdin unless
/// the command carries its own stdin source -- a heredoc (`<<EOF ...`)
/// or an explicit input redirect (`< file`) -- because closing it then
/// would starve the command of the input it expects.
///
/// This ports the general-purpose half of the reference's
/// `shouldAddStdinRedirect` (src/utils/bash/heredoc.ts): add a stdin
/// close only when there is no existing stdin redirect and no heredoc,
/// so commands like `git commit` do not block waiting on a TTY.
///
/// Note: the actual close is enforced by `std.process.run`, which in
/// Zig 0.16 hardcodes `.stdin = .ignore` (process.zig:506) for every
/// child it spawns -- there is no `RunOptions.stdin` field to toggle.
/// That is safe for heredoc / `< file` commands too, because the shell
/// wrapper feeds those inputs internally and never reads the process's
/// own stdin. This helper therefore documents and unit-tests the intent;
/// the spawn already does the right thing for all of these cases.
pub fn shouldCloseStdin(command: []const u8) bool {
    return !bash_ast.containsHeredoc(command) and !bash_ast.hasStdinRedirect(command);
}

/// True when the command's first word is `sleep`.
///
/// Documented carve-out: a foreground command that reaches its timeout is
/// moved to the background unless its first word is `sleep`. A bare `sleep`
/// has no effect to preserve -- keeping it alive would only hold the run open
/// for nothing -- so it is stopped like before. Bench scenario
/// `bash-timeout-moves-command-to-background` pins the general case.
pub fn startsWithSleep(command: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, command, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "sleep")) return false;
    const rest = trimmed["sleep".len..];
    // `sleep`, `sleep 5`, `sleep\t5` -- but not `sleeper` or `sleepy-cmd`.
    if (rest.len == 0) return true;
    return rest[0] == ' ' or rest[0] == '\t' or rest[0] == '\n' or rest[0] == ';' or rest[0] == '&';
}

/// True when auto-backgrounding is switched off.
///
/// `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS` is the documented spelling;
/// `ZCODE_DISABLE_BACKGROUND_TASKS` is accepted alongside it so a zcode-only
/// deployment does not have to set a CLAUDE_ variable. Either one set to a
/// non-empty, non-`0`/`false` value disables the move, and a command that
/// hits its timeout is stopped instead.
pub fn backgroundTasksDisabled() bool {
    const names = [_][]const u8{ "CLAUDE_CODE_DISABLE_BACKGROUND_TASKS", "ZCODE_DISABLE_BACKGROUND_TASKS" };
    for (names) |name| {
        const raw = env_mod.getenv(name) orelse continue;
        const v = std.mem.trim(u8, raw, " \t\r\n");
        if (v.len == 0) continue;
        if (std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false")) continue;
        return true;
    }
    return false;
}

/// What should happen to this command if it is still running at its timeout.
fn timeoutActionFor(command: []const u8) streaming_child.TimeoutAction {
    if (backgroundTasksDisabled()) return .terminate;
    if (startsWithSleep(command)) return .terminate;
    return .detach;
}

/// Where the log of a command that MIGHT be moved to the background goes.
///
/// A `run_in_background` command comes back with `[background_output=<path>]`
/// and the Bash description tells the model to `Read` that path. The other way
/// a command gets backgrounded -- outrunning its timeout -- had no path to
/// name, because its post-timeout output was read by the reaper and dropped,
/// so the result could only say "its effects will land on their own; do not
/// re-run it" and a model that wanted the output had to go looking for a tool
/// that could produce it. This is that file, so both ways of backgrounding
/// answer the same question the same way.
///
/// It lives beside the background-task logs (`state/task-runs/`) rather than
/// in the sandbox scratch dir, which is deleted when the command finishes --
/// exactly when the output becomes complete. The name is unique per call: a
/// counter, because two commands can reach their deadline in the same second.
///
/// Naming the path creates nothing. The file and its directory are made by
/// `streaming_child` only if a command really is moved along, so a command
/// that finishes inside its timeout leaves no trace, and a cwd that cannot be
/// written to loses the log rather than failing the command.
var moved_log_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

fn movedToBackgroundLogPath(allocator: std.mem.Allocator, cwd: []const u8) ?[]u8 {
    const dir = tool_helpers.workspacePathAlloc(allocator, cwd, tool_helpers.TASK_RUNS_SUBPATH) catch return null;
    defer allocator.free(dir);
    const seq = moved_log_seq.fetchAdd(1, .monotonic);
    return std.fmt.allocPrint(
        allocator,
        "{s}/moved-{d}-{d}.log",
        .{ dir, clock.nowSeconds(), seq },
    ) catch null;
}

/// bash-shell-10: the model-visible output cap, read from
/// `BASH_MAX_OUTPUT_LENGTH`. Ports the reference's
/// `getMaxOutputLength` (src/utils/shell/outputLimits.ts:3-14):
/// default 30_000, hard upper bound 150_000. We count bytes where the
/// reference counts characters -- acceptable for a defensive cap, and
/// documented in the [shell_result] contract via `max_output_bytes`.
///
/// The bounded-int validator falls back to the default for missing,
/// empty, non-numeric, or `<= 0` values, and caps anything above the
/// upper limit, so the effective value is always in `[1, 150_000]`.
const BASH_MAX_OUTPUT_DEFAULT: usize = 30_000;
const BASH_MAX_OUTPUT_UPPER: usize = 150_000;

/// The documented ceiling on the settings.json `bashOutputMaxChars` value:
/// "up to 128,000 characters". Lower than `BASH_MAX_OUTPUT_UPPER` because the
/// two knobs document different limits -- the setting is clamped where it is
/// parsed (`core/config_parse.zig`), and clamped again here so a value that
/// reached this function another way is still bounded.
const BASH_OUTPUT_MAX_CHARS_UPPER: usize = 128_000;

/// The tighter ceiling a FAILED command's output gets: roughly 10,000
/// characters, cut as a head-and-tail excerpt once the output is larger than
/// that. Bench scenario `bash-failed-output-keeps-head-and-tail` pins the
/// behaviour.
///
/// The read-back window is still `maxOutputLength()` -- the capture is
/// unchanged -- so the two caps compose: we capture up to 30,000 bytes and,
/// when the command failed, hand the model the first and last ~5,000 of them
/// with the middle dropped. Why the middle: a failing build puts the
/// invocation at the top and the actual error at the BOTTOM, and a
/// head-only truncation at 30,000 reliably threw the error away whenever the
/// noise in between was large enough. Before this, one cap applied whatever
/// the exit status, so a 21,000-byte failure was sent whole and the model
/// paid for ~11,000 bytes of middle it could not use.
const BASH_MAX_OUTPUT_FAILURE_DEFAULT: usize = 10_000;

fn maxFailureOutputLength(window: usize) usize {
    // A user who lowered BASH_MAX_OUTPUT_LENGTH below the failure ceiling
    // meant it: never hand back more than the window they asked for.
    return @min(window, BASH_MAX_OUTPUT_FAILURE_DEFAULT);
}

/// The model-visible output cap and read-back window for one command.
///
/// `setting` is the settings.json `bashOutputMaxChars` value (0 == absent,
/// `Config.bash_output_max_chars`). When it is set it OUTRANKS
/// `BASH_MAX_OUTPUT_LENGTH` outright -- documented as "set the
/// bashOutputMaxChars setting instead ... Claude Code then ignores
/// BASH_MAX_OUTPUT_LENGTH"
/// (code.claude.com/docs/en/tools-reference#timeout-and-output-limits) -- so
/// the env var is not even read on that path. Sizing one number sizes both
/// ceilings, because `capture_ceiling` is derived from this return value.
///
/// With the setting absent, the env var governs exactly as before, which
/// `bash-max-output-length-env-shrinks-the-window` pins.
fn maxOutputLength(setting: usize) usize {
    if (setting > 0) return @min(setting, BASH_OUTPUT_MAX_CHARS_UPPER);
    const raw = env_mod.getenv("BASH_MAX_OUTPUT_LENGTH");
    // The validator only allocates a `message` for the `.capped` /
    // `.invalid` paths; we don't surface it here, so free it immediately.
    const r = env_validation.validateBoundedInt(
        rt.gpa,
        "BASH_MAX_OUTPUT_LENGTH",
        raw,
        BASH_MAX_OUTPUT_DEFAULT,
        BASH_MAX_OUTPUT_UPPER,
    ) catch return BASH_MAX_OUTPUT_DEFAULT;
    defer env_validation.freeResult(rt.gpa, r);
    return r.effective;
}

/// bash-shell-10: detect a base64 image data-URI at the start of a
/// command's stdout. Ports the reference's `isImageOutput`
/// (src/tools/BashTool/utils.ts:49-91). When true, the caller skips the
/// `[N lines truncated]` math so the data URI is never cut mid-payload.
fn isImageDataUri(stdout: []const u8) bool {
    return imageMediaType(stdout) != null;
}

/// Return the media type portion of a leading `data:<type>;base64,`
/// image URI (e.g. "image/png"), or null when stdout is not such a URI.
fn imageMediaType(stdout: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, stdout, " \t\r\n");
    const prefix = "data:image/";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const after_data = trimmed["data:".len..];
    // The media type runs from `data:` up to the first `;`.
    const semi = std.mem.indexOfScalar(u8, after_data, ';') orelse return null;
    const media_type = after_data[0..semi];
    // Require the `;base64,` marker to follow the media type.
    const rest = after_data[semi..];
    if (!std.mem.startsWith(u8, rest, ";base64,")) return null;
    return media_type;
}

const TruncatedOutput = struct {
    /// The model-visible portion of stdout (`<= cap` bytes unless the
    /// payload is an image data-URI, which is passed through whole).
    kept: []const u8,
    /// The tail of an excerpt, emitted after the truncation notice. Empty
    /// unless a head-and-tail excerpt was cut (the failure path); a
    /// head-only truncation leaves this empty and `kept` is the head.
    tail: []const u8 = "",
    /// True when the captured stdout exceeded the cap and was cut.
    truncated: bool,
    /// Number of newline-delimited lines dropped from the tail. Ports
    /// the reference's `[N lines truncated]` count
    /// (src/tools/BashTool/utils.ts:133-165).
    truncated_lines: usize,
    /// True when stdout is a base64 image data-URI; in that case we do
    /// NOT truncate (cutting mid-payload would corrupt the image).
    is_image: bool,
};

/// bash-shell-10: truncate captured stdout to the model-visible cap and
/// count the dropped lines. Ports `formatOutput`
/// (src/tools/BashTool/utils.ts:133-165): keep the first `cap` bytes,
/// then report how many lines were in the dropped tail. Image data-URIs
/// are passed through untruncated so the base64 payload stays intact.
fn truncateForModel(stdout: []const u8, cap: usize) TruncatedOutput {
    if (isImageDataUri(stdout)) {
        return .{ .kept = stdout, .truncated = false, .truncated_lines = 0, .is_image = true };
    }
    return headOnlyCut(stdout, cap);
}

/// `truncateForModel` without the image-data-URI passthrough: the cut itself.
fn headOnlyCut(bytes: []const u8, cap: usize) TruncatedOutput {
    if (bytes.len <= cap) {
        return .{ .kept = bytes, .truncated = false, .truncated_lines = 0, .is_image = false };
    }
    const kept = bytes[0..cap];
    const dropped = bytes[cap..];
    return .{
        .kept = kept,
        .truncated = true,
        .truncated_lines = countLines(dropped),
        .is_image = false,
    };
}

/// Lines in a dropped span, for the `[N lines truncated]` note. A non-empty
/// span is at least one (partial) line, plus one for every newline it
/// contains.
fn countLines(dropped: []const u8) usize {
    if (dropped.len == 0) return 0;
    var lines: usize = 1;
    for (dropped) |ch| {
        if (ch == '\n') lines += 1;
    }
    return lines;
}

/// Cut a head-and-tail excerpt of at most `cap` bytes out of `stdout`,
/// dropping the middle. The failure path's truncation: the head carries the
/// invocation and the first errors, the tail carries the summary line a
/// failing tool prints last, and the middle is the part a head-only cut
/// would have kept at the cost of the tail.
///
/// Both halves are snapped to line boundaries so the model never sees half a
/// line: the head ends after the last newline inside its budget and the tail
/// begins after the first newline inside its own. Snapping can only shrink
/// the excerpt, never grow it past `cap`.
fn excerptHeadAndTail(stdout: []const u8, cap: usize) TruncatedOutput {
    if (isImageDataUri(stdout)) {
        return .{ .kept = stdout, .truncated = false, .truncated_lines = 0, .is_image = true };
    }
    return headAndTailCut(stdout, cap);
}

/// `excerptHeadAndTail` without the image-data-URI passthrough: the cut itself.
fn headAndTailCut(stdout: []const u8, cap: usize) TruncatedOutput {
    if (stdout.len <= cap) {
        return .{ .kept = stdout, .truncated = false, .truncated_lines = 0, .is_image = false };
    }

    const head_budget = cap / 2;
    const tail_budget = cap - head_budget;

    var head = stdout[0..head_budget];
    if (std.mem.lastIndexOfScalar(u8, head, '\n')) |nl| head = stdout[0 .. nl + 1];

    var tail = stdout[stdout.len - tail_budget ..];
    if (std.mem.indexOfScalar(u8, tail, '\n')) |nl| tail = tail[nl + 1 ..];

    // Degenerate input (one enormous line with no newline in either budget)
    // leaves one half empty; fall back to a plain head cut rather than
    // emitting an excerpt that says nothing.
    if (head.len == 0 or tail.len == 0) return headOnlyCut(stdout, cap);

    const dropped = stdout[head.len .. stdout.len - tail.len];
    return .{
        .kept = head,
        .tail = tail,
        .truncated = true,
        .truncated_lines = countLines(dropped),
        .is_image = false,
    };
}

/// How the model-visible cap is shared between stdout and stderr.
///
/// The cap governs the whole payload, not stdout alone. That matters because
/// a failing command is usually a compiler, a linter or a test runner, and
/// those print their diagnostics on stderr: a ceiling that only applied to
/// stdout left the common case uncapped, while `[shell_result]
/// max_output_bytes` still claimed the tighter number.
///
/// Whichever stream needs less than half the cap lends the remainder to the
/// other, so the usual shapes -- all stdout, all stderr -- get the whole cap,
/// and only when both are oversized is it split down the middle.
const OutputBudget = struct { stdout: usize, stderr: usize };

fn splitOutputBudget(cap: usize, stdout_len: usize, stderr_len: usize) OutputBudget {
    if (stdout_len +| stderr_len <= cap) return .{ .stdout = cap, .stderr = cap };
    const half = cap / 2;
    if (stdout_len <= half) return .{ .stdout = stdout_len, .stderr = cap - stdout_len };
    if (stderr_len <= half) return .{ .stdout = cap - stderr_len, .stderr = stderr_len };
    return .{ .stdout = half, .stderr = cap - half };
}

/// Cut one stream to its share of the cap. stderr goes through here too, so
/// the image-data-URI passthrough is deliberately not applied: an image is
/// something a command prints on stdout, and letting a `data:image/...` on
/// stderr skip the ceiling would be a hole in it.
fn cutStderr(bytes: []const u8, cap: usize, failed: bool) TruncatedOutput {
    return if (failed) headAndTailCut(bytes, cap) else headOnlyCut(bytes, cap);
}

const ShellBackend = enum {
    direct,
    macos_seatbelt,
    linux_bwrap,
};

/// How long the command a plan describes may live relative to this process,
/// which is the one thing the sandbox argv has to vary on.
///
/// Three cases, because two separate switches depend on the answer.
///
///   * The writable scratch directory. A plan this process EXECUTES owns a
///     fresh 0700 directory: the sandbox grants write access to exactly that
///     path, `buildSandboxedEnvMap` points the child's `TMPDIR` at it, and
///     `ExecutionPlan.deinit` removes it once the command has finished. A
///     `.background` plan asks for none, because it is rendered into a command
///     STRING and then DROPPED -- `deinit` has already deleted the directory
///     by the time `task.taskRun` spawns the string, so the grant named a path
///     that no longer existed and `bwrap --bind <missing>` refuses to start.
///     Nothing is lost by leaving it out: the env map is what tells a child
///     about `TMPDIR` and the env map does not travel into a command string
///     either (see `buildBackgroundCommandStringWithSnapshot`), so the
///     directory was writable and unreachable.
///
///   * bwrap's `--die-with-parent`. It is right for a command that is STOPPED
///     if it overruns: when zcode goes away nobody is left to read the output,
///     so a surviving sandbox would be a leak. It is wrong for every command
///     that is documented to outlive the call that started it -- a background
///     task "keeps running" while Claude works on, and a foreground command
///     that reaches its timeout is "moved to the background instead of
///     stopping it", with a `-p` run staying open until it exits. The switch
///     kills the whole sandbox the moment bwrap's parent is gone, which made
///     such a command write its first line and never its last, on Linux only:
///     macOS's Seatbelt has no equivalent, so the same tool call finished
///     there. Those children are not orphaned instead -- `streaming_child`
///     records each one's process group and `killActiveGroup` /
///     `terminateDetached` take them down on the way out of the process.
///
/// Neither difference changes what a command may DO: the read-only root, the
/// unshared network, `--new-session` and the workspace-only writes are
/// identical in all three cases.
const PlanKind = enum {
    /// Executed here and stopped if it overruns: a `sleep`-prefixed command,
    /// or any command once auto-backgrounding is switched off.
    foreground_stopped,
    /// Executed here, but a timeout MOVES it to the background rather than
    /// stopping it, so it may outlive the tool call.
    foreground_detachable,
    /// Never executed: rendered into a command string and spawned later.
    background,

    fn wantsScratchDir(self: PlanKind) bool {
        return self != .background;
    }

    fn diesWithParent(self: PlanKind) bool {
        return self == .foreground_stopped;
    }
};

/// The plan kind a foreground command's timeout handling implies: a command
/// that will be moved to the background at its timeout may outlive the call.
fn planKindForTimeoutAction(action: streaming_child.TimeoutAction) PlanKind {
    return switch (action) {
        .detach => .foreground_detachable,
        .terminate => .foreground_stopped,
    };
}

const ExecutionPlan = struct {
    argv: []const []const u8,
    child_cwd: []u8,
    env_map: ?std.process.Environ.Map = null,
    temp_dir: ?[]u8 = null,
    /// True when a `sandbox.excludedCommands` entry took this command out of
    /// the sandbox, so the `[shell_result]` contract reports what actually
    /// happened instead of the session profile's name for it.
    excluded_from_sandbox: bool = false,
    /// Set when the command was MOVED to the background: the scratch
    /// directory is bound into a sandbox that is still running, so deleting
    /// it here would pull the child's writable `TMPDIR` out from under a
    /// command that has not finished. `streaming_child`'s reaper has taken
    /// the deletion over (see `Options.detached_cleanup_dir`); the path
    /// string is still ours to free.
    temp_dir_disowned: bool = false,

    /// Hand the scratch directory's lifetime to whoever is keeping the
    /// detached child alive. Idempotent.
    fn disownTempDir(self: *ExecutionPlan) void {
        self.temp_dir_disowned = true;
    }

    fn deinit(self: *ExecutionPlan, allocator: std.mem.Allocator) void {
        for (self.argv) |arg| allocator.free(arg);
        allocator.free(self.argv);
        allocator.free(self.child_cwd);
        if (self.temp_dir) |dir| {
            if (!self.temp_dir_disowned) std.Io.Dir.cwd().deleteTree(rt.io, dir) catch {};
            allocator.free(dir);
        }
        if (self.env_map) |*env_map| env_map.deinit();
    }
};

/// How much of a command's output this call may carry back, when the session
/// has a settings.json answer for it. Separate from the env-var default so a
/// call site with no Config in reach (`run`, `runWithSnapshot`, tests) can
/// pass `.{}` and keep the historical behaviour.
pub const OutputLimits = struct {
    /// settings.json `bashOutputMaxChars` (`Config.bash_output_max_chars`).
    /// 0 means the setting is absent, so `BASH_MAX_OUTPUT_LENGTH` governs;
    /// non-zero outranks that env var. See `maxOutputLength`.
    max_chars: usize = 0,
};

pub fn run(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    timeout_seconds: usize,
    sandbox_profile: []const u8,
) ![]u8 {
    return runWithSnapshot(allocator, cwd, command, timeout_seconds, sandbox_profile, null);
}

/// Same as `run`, but sources the given shell environment snapshot (bash-
/// shell-02) before the command so it sees the user's aliases/functions.
/// `run` delegates here with `snapshot_path = null` so existing call sites
/// keep their behavior; the agent runtime passes the session snapshot path.
pub fn runWithSnapshot(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    timeout_seconds: usize,
    sandbox_profile: []const u8,
    snapshot_path: ?[]const u8,
) ![]u8 {
    return runWithSnapshotAndEnv(allocator, cwd, command, timeout_seconds, sandbox_profile, snapshot_path, .{}, .{});
}

/// Same as `runWithSnapshot`, but also applies the per-call child environment
/// (`ChildEnv`): the settings-sourced `[env]` table (settings-02) and the
/// session id exported as `CLAUDE_CODE_SESSION_ID`. The agent runtime passes
/// both; other call sites pass `.{}` to keep their behavior. Settings env is
/// lower precedence than `/env set`.
///
/// `limits` carries the settings.json output sizing (`bashOutputMaxChars`);
/// `.{}` means "no setting", so `BASH_MAX_OUTPUT_LENGTH` governs.
pub fn runWithSnapshotAndEnv(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    timeout_seconds: usize,
    sandbox_profile: []const u8,
    snapshot_path: ?[]const u8,
    child_env: ChildEnv,
    limits: OutputLimits,
) ![]u8 {
    return runWithSnapshotEnvAndTools(allocator, cwd, command, timeout_seconds, sandbox_profile, snapshot_path, child_env, limits, .{}, &.{});
}

/// Same as `runWithSnapshotAndEnv`, plus which dedicated search tools this
/// session advertises. Only the "use Grep/Glob instead" refusal reads it
/// (`bash_security.SearchToolGate`): on macOS, Linux and WSL the documented
/// default withdraws both, and bash `grep`/`find` is then the route this
/// session has, so the refusal must not fire. `.{}` is the platform default,
/// which is what every caller outside the Bash tool handler wants.
///
/// `extra_dirs` is this session's additional working directories, the third
/// member of a sandboxed command's documented write set. It is a per-CALL
/// value and not a process-wide install on purpose -- see
/// `tool_dispatch.ToolExecutionRequest.extra_dirs`. `&.{}` is the fail-closed
/// answer for a caller with no session in reach, and leaves the jail granting
/// the workspace and the scratch directory only.
pub fn runWithSnapshotEnvAndTools(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    timeout_seconds: usize,
    sandbox_profile: []const u8,
    snapshot_path: ?[]const u8,
    child_env: ChildEnv,
    limits: OutputLimits,
    search_tools: security.SearchToolGate,
    extra_dirs: []const []const u8,
) ![]u8 {
    // Input validation before any security/analysis work: empty,
    // null-byte, over-long. Cheap and surfaces clean errors.
    if (security.validateCommandInput(command)) |reason| {
        return formatInvalidCommand(allocator, reason);
    }

    // Pre-execution security analysis. The `danger-full-access`
    // profile is an explicit user opt-in to unrestricted operation;
    // skip the destructive-shell / interactive / redirect-tool gates
    // so the agent can drive ssh, git rebase, curl | sh, etc.
    // without tripping the default guards.
    const danger_full_access = std.mem.eql(u8, sandbox_profile, "danger-full-access");
    // "A dedicated tool would do this better", for a command that still runs
    // (`cat`/`head`/`tail`). Hoisted out of the analysis block because it is
    // appended to the OUTPUT, long after the verdict; see
    // `bash_security.SecurityResult.advice`.
    var tool_advice: []const u8 = "";
    if (!danger_full_access) {
        const analysis = security.analyzeCommandFor(command, search_tools);
        tool_advice = analysis.advice;
        if (analysis.risk_level == .blocked) {
            return std.fmt.allocPrint(allocator, "[BLOCKED] {s}\n", .{analysis.reason});
        }
        if (analysis.kind == .interactive) {
            return formatInteractiveReroute(allocator, command, analysis.reason);
        }
        if (analysis.kind == .redirect_tool) {
            return formatToolRedirectForSegment(allocator, command, analysis.reason, analysis.offending_segment);
        }
        // Fail-closed: the structural scanner could not parse the command
        // (unbalanced quote/paren/brace, or over-length). `analyzeCommand`
        // surfaces this as a medium-risk result. Rather than run an
        // unanalyzed command, refuse and ask the model to simplify it.
        if (analysis.risk_level == .medium and security.isParseAborted(command)) {
            return formatInvalidCommand(allocator, analysis.reason);
        }
    }

    // CLAUDE_CODE_SCRIPT_CAPS: the last gate before anything is spawned, and
    // after the gates that reject a command outright -- a command the security
    // analysis refused never ran, so it must not spend a cap slot either.
    switch (try chargeScriptCaps(allocator, command)) {
        .allowed => {},
        .refused => |cap| {
            defer allocator.free(cap.key);
            return formatScriptCapRefusal(allocator, cap.key, cap.limit);
        },
    }

    const effective_timeout_seconds = @max(@as(usize, 1), @min(timeout_seconds, 3600));
    // bash-shell-10: model-visible output cap, governed by the
    // `bashOutputMaxChars` setting when it is set and otherwise by
    // BASH_MAX_OUTPUT_LENGTH (default 30_000, capped at 150_000). This
    // is the truncation the model sees; the 32 KiB persistence spill
    // below is a separate threshold and is unaffected.
    const max_output_bytes = maxOutputLength(limits.max_chars);

    // One decision, two consumers: whether a timeout stops this command or
    // moves it to the background decides both what `streaming_child` does at
    // the deadline and whether the sandbox may outlive this process.
    const timeout_action = timeoutActionFor(command);
    var plan = try buildExecutionPlan(
        allocator,
        cwd,
        command,
        sandbox_profile,
        snapshot_path,
        child_env,
        extra_dirs,
        planKindForTimeoutAction(timeout_action),
    );
    defer plan.deinit(allocator);

    // What the `[shell_result]` contract reports. A command a
    // `sandbox.excludedCommands` entry took out of the sandbox really did run
    // unconfined, so reporting the session profile's "enforced" for it would
    // be a false statement to the model about the command it just ran.
    const effective_sandbox_status: []const u8 =
        if (plan.excluded_from_sandbox) "excluded" else sandboxStatus(sandbox_profile);

    // reliability-06: the interrupt path, restored. This used to be a single
    // blocking `std.process.run` with only a kernel timeout, so a model that
    // asked for `timeout_seconds: 3600` parked the REPL's one thread for an
    // hour: no repaint, no Esc, nothing to do but kill zcode (which, before
    // reliability-03, also left the terminal in raw mode). `streaming_child`
    // spawns into its own process group and polls, checking
    // `http_common.isCancelRequested` -- the same flag the spinner thread sets
    // on Esc-Esc / Ctrl+C, which already worked during a model call -- so a
    // runaway shell tool is now interruptible, its descendants die with it,
    // and whatever it printed first is still returned.
    const timeout_ns: u64 = @as(u64, effective_timeout_seconds) * std.time.ns_per_s;
    // Non-interactive bash must not hang waiting on a TTY. `std.process.run`
    // always points the child's stdin at /dev/null (process.zig:506), which
    // closes stdin for us unconditionally; there is no `RunOptions.stdin`
    // field to toggle. That is also safe for heredoc / `< file` commands
    // (see `shouldCloseStdin`), because the shell wrapper feeds those inputs
    // internally and never reads the process's own stdin.
    // Capture a bit past the model-visible cap so we still have the
    // dropped tail to count `[N lines truncated]` from. Without this
    // headroom, std.process.run returns error.StreamTooLong the instant
    // the buffer exceeds the limit and discards EVERYTHING (the catch
    // below maps StreamTooLong -> null), so the model would see an empty
    // result with no truncation note. The ceiling is still bounded (the
    // cap is at most BASH_MAX_OUTPUT_UPPER) so a runaway command cannot
    // exhaust memory.
    const capture_ceiling = max_output_bytes + 64 * 1024;
    var run_opts: streaming_child.Options = .{
        .argv = plan.argv,
        .cwd = plan.child_cwd,
        .max_bytes = capture_ceiling,
        .timeout_ns = timeout_ns,
        .cancel = shellCancelRequested,
        .timeout_action = timeout_action,
        // The scratch dir is this command's `TMPDIR` inside the sandbox, and
        // `plan.deinit` below deletes it the moment this call returns -- which
        // is correct for every command except one that outlives its call. If
        // the timeout moves this one along, the reaper takes the deletion
        // over instead.
        .detached_cleanup_dir = plan.temp_dir,
        // "Press Ctrl+B to move a regular Bash tool invocation to the
        // background ... Claude Code can respond to new prompts while the
        // command continues executing." The same commands that may be moved
        // along by a timeout may be moved along by the user, and no others:
        // `timeout_action` is already the answer to "may this command outlive
        // its call?", and it is what chose the plan kind -- a command built as
        // `foreground_stopped` has `--die-with-parent` on its sandbox and no
        // adopted scratch directory, so backgrounding it would hand the model
        // a command that cannot finish. It is also how
        // CLAUDE_CODE_DISABLE_BACKGROUND_TASKS says no.
        .allow_background_request = timeout_action == .detach,
    };
    // Only a command that CAN be moved along gets a log path; the file itself
    // is created only if one actually is (see `Result.detached_output_ready`),
    // so a command that finishes inside its timeout leaves nothing behind.
    const moved_log: ?[]u8 = if (timeout_action == .detach)
        movedToBackgroundLogPath(allocator, cwd)
    else
        null;
    defer if (moved_log) |p| allocator.free(p);
    run_opts.detached_output_path = moved_log;
    if (plan.env_map) |*env_map| run_opts.environ_map = env_map;

    var stdout: std.ArrayList(u8) = .empty;
    defer stdout.deinit(allocator);
    var stderr: std.ArrayList(u8) = .empty;
    defer stderr.deinit(allocator);

    var timed_out = false;
    var cancelled = false;
    var backgrounded_on_request = false;
    var moved_to_background = false;
    var moved_log_ready = false;
    var term: std.process.Child.Term = .{ .signal = std.posix.SIG.TERM };
    {
        var result = try streaming_child.run(allocator, run_opts);
        defer result.deinit(allocator);
        try stdout.appendSlice(allocator, result.stdout);
        try stderr.appendSlice(allocator, result.stderr);
        term = result.term;
        moved_to_background = result.detached;
        moved_log_ready = result.detached_output_ready;
        if (result.cleanup_dir_adopted) plan.disownTempDir();
        switch (result.outcome) {
            .exited => {},
            .timed_out => timed_out = true,
            .cancelled => cancelled = true,
            .backgrounded => backgrounded_on_request = true,
        }
    }

    // Did the command FAIL? That decides which output ceiling applies: a
    // failure gets the tighter head-and-tail excerpt (see
    // BASH_MAX_OUTPUT_FAILURE_DEFAULT), a success the full read-back window.
    // A timeout is not a failure here -- the command either carries on in
    // the background or was stopped by us, and in both cases the partial
    // output is all there is, so there is nothing to excerpt away.
    const command_failed = !timed_out and !cancelled and !backgrounded_on_request and switch (term) {
        .exited => |code| code != 0,
        else => true,
    };
    const effective_output_cap = if (command_failed)
        maxFailureOutputLength(max_output_bytes)
    else
        max_output_bytes;

    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    // bash-shell-10: truncate to the model-visible cap (counting bytes)
    // and report the dropped-line count. Image data-URIs pass through
    // untruncated. A failing command is excerpted head-and-tail so the
    // error it printed last is never the half that gets dropped.
    //
    // The cap covers both streams -- see `splitOutputBudget` -- so stderr
    // cannot smuggle the whole capture past the ceiling the contract
    // advertises, and `output_truncated` / `truncated_lines` answer for it.
    const budget = splitOutputBudget(effective_output_cap, stdout.items.len, stderr.items.len);
    const trunc = if (command_failed)
        excerptHeadAndTail(stdout.items, budget.stdout)
    else
        truncateForModel(stdout.items, budget.stdout);
    const err_trunc = cutStderr(stderr.items, budget.stderr, command_failed);
    const truncated = trunc.truncated or err_trunc.truncated;
    const truncated_lines = trunc.truncated_lines + err_trunc.truncated_lines;
    const image_media_type: []const u8 = if (trunc.is_image) (imageMediaType(stdout.items) orelse "") else "";
    if (trunc.is_image and image_media_type.len > 0) {
        try out.writer().print("[image_output=true media_type={s}]\n", .{image_media_type});
    }
    try out.appendSlice(trunc.kept);
    if (trunc.truncated) {
        try out.writer().print("\n\n... [{d} lines truncated] ...\n", .{trunc.truncated_lines});
        try out.appendSlice(trunc.tail);
    }

    if (stderr.items.len > 0) {
        try out.writer().writeAll("\n[stderr]\n");
        try out.appendSlice(err_trunc.kept);
        if (err_trunc.truncated) {
            try out.writer().print("\n\n... [{d} lines truncated] ...\n", .{err_trunc.truncated_lines});
            try out.appendSlice(err_trunc.tail);
        }
    }

    // The sandbox could not START, as opposed to the command failing inside
    // it. Without this the failure is indistinguishable from the command's
    // own: bwrap prints one cryptic line and exits, so a host with
    // unprivileged user namespaces restricted (a hardened kernel,
    // `kernel.unprivileged_userns_clone=0`, or an AppArmor profile) looked
    // like "your command is broken" on every single command.
    //
    // This is a diagnosis, not a fallback: the command did NOT run, nothing
    // ran unsandboxed, and the only way to opt out of isolation remains the
    // documented ZCODE_ALLOW_UNISOLATED_SHELL (see
    // docs/guides/permissions-and-sandbox.md).
    if (sandboxStartupFailure(stderr.items)) {
        try out.writer().writeAll(
            "\n[sandbox_startup_failed=true]\n" ++
                "The sandbox could not start, so the command did NOT run. This is the shell " ++
                "isolation backend failing to initialise, not a failure of your command. " ++
                "On Linux this is almost always unprivileged user namespaces being " ++
                "restricted on this host; bwrap needs them. Nothing was executed outside " ++
                "the sandbox. Re-running the command will not help: fix the host (allow " ++
                "unprivileged user namespaces, or install/repair bubblewrap), choose the " ++
                "danger-full-access profile deliberately, or set " ++
                "ZCODE_ALLOW_UNISOLATED_SHELL=1 to accept an unisolated shell.\n",
        );
    }

    if (backgrounded_on_request) {
        // Documented: "Press Ctrl+B to move a regular Bash tool invocation to
        // the background. Once in the background, the command continues
        // running and Claude Code can respond to new prompts while the
        // command continues executing." The model has to be told that the
        // work is still in flight -- a result that just stopped would read as
        // "it finished with no output" and invite a re-run of something that
        // is still going.
        try out.writer().writeAll(
            "\n[moved_to_background=true]\n" ++
                "The user moved this command to the background. It is still running; this session " ++
                "stays open for it until it exits. Its effects will land on their own; do not re-run it.\n",
        );
        if (moved_log_ready) {
            if (moved_log) |path| {
                try out.writer().print(
                    "[background_output={s}]\n" ++
                        "Everything it printed, before and after the move, is being captured to that file. " ++
                        "`Read` it when you want the output; no other tool is needed.\n",
                    .{path},
                );
            }
        }
        try appendShellResultContract(&out, .{
            .sandbox_profile = sandbox_profile,
            .sandbox_status = effective_sandbox_status,
            .exit_code = null,
            .termination = "moved_to_background",
            .return_code_interpretation = "moved_to_background",
            .no_output_expected = false,
            .output_truncated = truncated,
            .max_output_bytes = effective_output_cap,
            .truncated_lines = truncated_lines,
            .image_output = trunc.is_image,
            .image_media_type = image_media_type,
            .timed_out = false,
            .cancelled = false,
        });
        return finalizeShellOutput(allocator, &out, command);
    }

    if (timed_out) {
        try out.writer().print("\n[timeout={d}s]\n", .{effective_timeout_seconds});
        if (moved_to_background) {
            // Documented: a foreground command that reaches its timeout
            // without finishing is moved to the background rather than
            // stopped, and the run stays open until it exits. Say so, so
            // the model knows the work is still in flight and does not
            // restart it from scratch.
            try out.writer().writeAll(
                "[moved_to_background=true]\n" ++
                    "The command passed its timeout and was moved to the background instead of being stopped. " ++
                    "It is still running and this session stays open for it until it exits. " ++
                    "Its effects will land on their own; do not re-run it.\n",
            );
            // And where the REST of its output goes. Without this line the
            // envelope told the model its command was still running and gave
            // it nowhere to look, so "I need that output" became a hunt for a
            // tool that could produce it. Same `[background_output=]` key a
            // `run_in_background` command answers with, so the Bash
            // description's one instruction -- Read the path -- covers both
            // ways a command ends up in the background.
            if (moved_log_ready) {
                if (moved_log) |path| {
                    try out.writer().print(
                        "[background_output={s}]\n" ++
                            "Everything it printed, before and after the move, is being captured to that file. " ++
                            "`Read` it when you want the output; no other tool is needed.\n",
                        .{path},
                    );
                }
            }
        }
        try appendShellResultContract(&out, .{
            .sandbox_profile = sandbox_profile,
            .sandbox_status = effective_sandbox_status,
            .exit_code = null,
            .termination = if (moved_to_background) "moved_to_background" else "timeout",
            .return_code_interpretation = if (moved_to_background) "moved_to_background" else "timeout",
            .no_output_expected = false,
            .output_truncated = truncated,
            .max_output_bytes = effective_output_cap,
            .truncated_lines = truncated_lines,
            .image_output = trunc.is_image,
            .image_media_type = image_media_type,
            .timed_out = true,
            .cancelled = false,
        });
        return finalizeShellOutput(allocator, &out, command);
    }

    if (cancelled) {
        try out.writer().writeAll("\n[cancelled by user]\n");
        try appendShellResultContract(&out, .{
            .sandbox_profile = sandbox_profile,
            .sandbox_status = effective_sandbox_status,
            .exit_code = null,
            .termination = "cancelled",
            .return_code_interpretation = "cancelled",
            .no_output_expected = false,
            .output_truncated = truncated,
            .max_output_bytes = effective_output_cap,
            .truncated_lines = truncated_lines,
            .image_output = trunc.is_image,
            .image_media_type = image_media_type,
            .timed_out = false,
            .cancelled = true,
        });
        return finalizeShellOutput(allocator, &out, command);
    }

    const interactive_no_result = switch (term) {
        .exited => |code| code == 0 and isInteractiveNoResult(stdout.items, stderr.items),
        else => false,
    };

    switch (term) {
        .exited => |code| {
            try out.writer().print("\n[exit_code={d}]\n", .{code});
            if (code == 0 and stdout.items.len == 0 and stderr.items.len == 0) {
                try out.writer().writeAll("[noOutputExpected=true]\n");
            }
            const semantic = command_semantics.interpret(command, @intCast(code));
            try appendShellResultContract(&out, .{
                .sandbox_profile = sandbox_profile,
                .sandbox_status = effective_sandbox_status,
                .exit_code = @intCast(code),
                .termination = "exited",
                .return_code_interpretation = returnCodeInterpretation(code, semantic),
                .no_output_expected = code == 0 and stdout.items.len == 0 and stderr.items.len == 0,
                .output_truncated = truncated,
                .max_output_bytes = effective_output_cap,
                .truncated_lines = truncated_lines,
                .image_output = trunc.is_image,
                .image_media_type = image_media_type,
                .timed_out = false,
                .cancelled = false,
            });
        },
        else => {
            try out.writer().writeAll("\n[exit=nonstandard]\n");
            try appendShellResultContract(&out, .{
                .sandbox_profile = sandbox_profile,
                .sandbox_status = effective_sandbox_status,
                .exit_code = null,
                .termination = "nonstandard",
                .return_code_interpretation = "nonstandard_termination",
                .no_output_expected = false,
                .output_truncated = truncated,
                .max_output_bytes = effective_output_cap,
                .truncated_lines = truncated_lines,
                .image_output = trunc.is_image,
                .image_media_type = image_media_type,
                .timed_out = false,
                .cancelled = false,
            });
        },
    }

    if (interactive_no_result) {
        try out.writer().writeAll("[interactive_no_result] command produced no usable stdout and only transient terminal UI output\n");
    }

    // The dedicated-tool hint for a command that was allowed to run. After
    // the output, so it reads as a note on a real result rather than as a
    // refusal, and on its own `[key=value]` line like every other
    // machine-readable fact in this output.
    if (tool_advice.len > 0) {
        try out.writer().print("[tool_advice] {s}\n", .{tool_advice});
    }

    const raw_len = out.items().len;
    if (raw_len >= 32 * 1024) {
        if (persistShellOutput(allocator, out.items(), command)) |persisted_path| {
            defer allocator.free(persisted_path);
            try out.writer().print("[persisted_output={s}]\n[persisted_output_bytes={d}]\n", .{ persisted_path, raw_len });
        } else |err| {
            std.log.warn("shell output persistence failed: {s}", .{@errorName(err)});
        }
    }

    return finalizeShellOutput(allocator, &out, command);
}

pub fn formatInvalidCommand(allocator: std.mem.Allocator, reason: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("[invalid_input=true]\n[invalid command] {s}\n", .{reason});
    try appendShellResultContract(&out, .{
        .sandbox_profile = "not_started",
        .sandbox_status = "not_started",
        .exit_code = null,
        .termination = "invalid_input",
        .return_code_interpretation = "invalid_input",
        .no_output_expected = false,
        .output_truncated = false,
        .max_output_bytes = 0,
        .timed_out = false,
        .cancelled = false,
    });
    return out.toOwnedSlice();
}

pub fn formatInteractiveReroute(allocator: std.mem.Allocator, command: []const u8, reason: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("[interactive_reroute=true]\n[suggested_action=/! {s}]\n{s}\nThis command was not executed by the Bash tool because it needs an attached terminal. Re-run it with `/! {s}`.\n", .{ command, reason, command });
    try appendShellResultContract(&out, .{
        .sandbox_profile = "not_started",
        .sandbox_status = "not_started",
        .exit_code = null,
        .termination = "interactive_reroute",
        .return_code_interpretation = "not_executed",
        .no_output_expected = false,
        .output_truncated = false,
        .max_output_bytes = 0,
        .timed_out = false,
        .cancelled = false,
    });
    return out.toOwnedSlice();
}

pub fn formatToolRedirect(allocator: std.mem.Allocator, command: []const u8, reason: []const u8) ![]u8 {
    return formatToolRedirectForSegment(allocator, command, reason, "");
}

/// `formatToolRedirect`, naming the one segment the refusal is about.
///
/// A compound command is refused whole -- running the harmless half of
/// `ls && grep -n TODO src` would execute something nobody asked for -- so
/// without this line a model that sent two commands joined by `&&` was told
/// only that "this command" was declined, and the work in the OTHER segments
/// went with it. Naming the segment is what lets the model re-send the rest.
/// Empty `segment` (the whole command is the segment, or a caller with
/// nothing to name) prints nothing extra.
pub fn formatToolRedirectForSegment(
    allocator: std.mem.Allocator,
    command: []const u8,
    reason: []const u8,
    segment: []const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();
    try out.writer().print("[redirect_tool=true]\n{s}\nThe Bash tool did not execute this command. Use the dedicated tool suggested above.\n", .{reason});
    if (segment.len > 0 and !std.mem.eql(u8, std.mem.trim(u8, command, " \t\r\n"), segment)) {
        try out.writer().print(
            "[refused_segment={s}]\nOnly that one segment is the problem; nothing in this command ran, including its other segments. Re-send the rest without it.\n",
            .{segment},
        );
    }
    try appendShellResultContract(&out, .{
        .sandbox_profile = "not_started",
        .sandbox_status = "not_started",
        .exit_code = null,
        .termination = "redirect_tool",
        .return_code_interpretation = "not_executed",
        .no_output_expected = false,
        .output_truncated = false,
        .max_output_bytes = 0,
        .timed_out = false,
        .cancelled = false,
    });
    return out.toOwnedSlice();
}

const ShellResultContract = struct {
    sandbox_profile: []const u8,
    sandbox_status: []const u8,
    exit_code: ?i32,
    termination: []const u8,
    return_code_interpretation: []const u8,
    no_output_expected: bool,
    output_truncated: bool,
    max_output_bytes: usize,
    /// bash-shell-10: number of lines dropped by output truncation.
    /// Defaults to 0 so the not-executed paths (invalid/interactive/
    /// redirect) and the no-truncation case keep emitting 0.
    truncated_lines: usize = 0,
    /// bash-shell-10: set when stdout was a base64 image data-URI.
    image_output: bool = false,
    /// The detected image media type (e.g. "image/png"), or "" when
    /// `image_output` is false.
    image_media_type: []const u8 = "",
    timed_out: bool,
    cancelled: bool,
};

/// Write the `[shell_result]` contract line, carrying only the fields that say
/// something.
///
/// bench-r16: the six always-true fields are the verdict -- `schema_version`,
/// the two sandbox fields, `exit_code`, `termination` and
/// `return_code_interpretation` -- and `statusFromOutput` below reads exactly
/// three of them. The other seven are a flag at its default on almost every
/// result, and they cost 176 of the line's 331 bytes:
/// `no_output_expected:false`, `output_truncated:false`, `truncated_lines:0`,
/// `image_output:false`, `image_media_type:""`, `timed_out:false`,
/// `cancelled:false`, plus a `max_output_bytes` cap that only means anything
/// once something was actually dropped by it.
///
/// That line rides every shell result, and a shell result is then re-rendered
/// into `[WORKING_CONTEXT]`'s `recent_tool_outcomes` and re-sent on every
/// later round of the turn, so the constant part is paid O(rounds) times.
/// Omitting a field at its default is not a contract change: absence already
/// means the default to every reader, which `statusFromOutput`'s own
/// partial-object tests pin (`"[shell_result] {"termination":...}"`
/// carries three keys and parses), and a field that is NOT at its default is
/// still always written.
fn appendShellResultContract(out: *std_io.StringBuilder, result: ShellResultContract) !void {
    const w = out.writer();
    try w.print("[shell_result] {{\"schema_version\":1,\"sandbox_profile\":{f},\"sandbox_status\":{f}", .{
        std.json.fmt(result.sandbox_profile, .{}),
        std.json.fmt(result.sandbox_status, .{}),
    });
    if (result.exit_code) |code| {
        try w.print(",\"exit_code\":{d}", .{code});
    } else {
        try w.writeAll(",\"exit_code\":null");
    }
    try w.print(",\"termination\":{f},\"return_code_interpretation\":{f}", .{
        std.json.fmt(result.termination, .{}),
        std.json.fmt(result.return_code_interpretation, .{}),
    });
    if (result.no_output_expected) try w.writeAll(",\"no_output_expected\":true");
    if (result.output_truncated) {
        // The cap is what the truncation happened AT, so it is only evidence
        // while there is a truncation to explain.
        try w.print(",\"output_truncated\":true,\"max_output_bytes\":{d}", .{result.max_output_bytes});
    }
    if (result.truncated_lines > 0) try w.print(",\"truncated_lines\":{d}", .{result.truncated_lines});
    if (result.image_output) try w.writeAll(",\"image_output\":true");
    if (result.image_media_type.len > 0) {
        try w.print(",\"image_media_type\":{f}", .{std.json.fmt(result.image_media_type, .{})});
    }
    if (result.timed_out) try w.writeAll(",\"timed_out\":true");
    if (result.cancelled) try w.writeAll(",\"cancelled\":true");
    try w.writeAll("}\n");
}

test "bench-r16: the shell_result line carries the verdict and omits defaulted flags" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try appendShellResultContract(&out, .{
        .sandbox_profile = "workspace-write",
        .sandbox_status = "enforced",
        .exit_code = 0,
        .termination = "exited",
        .return_code_interpretation = "success",
        .no_output_expected = false,
        .output_truncated = false,
        .max_output_bytes = 30000,
        .timed_out = false,
        .cancelled = false,
    });
    const line = out.items();

    // The verdict every reader needs survives in full.
    try testing.expectEqualStrings(
        "[shell_result] {\"schema_version\":1,\"sandbox_profile\":\"workspace-write\"," ++
            "\"sandbox_status\":\"enforced\",\"exit_code\":0,\"termination\":\"exited\"," ++
            "\"return_code_interpretation\":\"success\"}\n",
        line,
    );
    // And the defaulted seven are gone, including the cap nothing hit.
    for ([_][]const u8{
        "no_output_expected", "output_truncated", "max_output_bytes",
        "truncated_lines",    "image_output",     "image_media_type",
        "timed_out",          "cancelled",
    }) |absent| {
        try testing.expect(std.mem.indexOf(u8, line, absent) == null);
    }
    // Still machine-readable, and still says what it said before.
    const read = statusFromOutput(testing.allocator, line);
    try testing.expectEqual(@as(?i32, 0), read.exit_code);
    try testing.expect(!read.failed);
}

test "bench-r16: a shell_result field that is NOT at its default is still written" {
    var out = std_io.StringBuilder.init(testing.allocator);
    defer out.deinit();
    try appendShellResultContract(&out, .{
        .sandbox_profile = "workspace-write",
        .sandbox_status = "enforced",
        .exit_code = null,
        .termination = "timeout",
        .return_code_interpretation = "error",
        .no_output_expected = true,
        .output_truncated = true,
        .max_output_bytes = 10000,
        .truncated_lines = 42,
        .image_output = true,
        .image_media_type = "image/png",
        .timed_out = true,
        .cancelled = true,
    });
    const line = out.items();
    for ([_][]const u8{
        "\"exit_code\":null",
        "\"no_output_expected\":true",
        "\"output_truncated\":true",
        "\"max_output_bytes\":10000",
        "\"truncated_lines\":42",
        "\"image_output\":true",
        "\"image_media_type\":\"image/png\"",
        "\"timed_out\":true",
        "\"cancelled\":true",
    }) |present| {
        try testing.expect(std.mem.indexOf(u8, line, present) != null);
    }
    // Parses as one JSON object, so the hand-rolled commas are balanced.
    const marker = "[shell_result] ";
    const body = std.mem.trimEnd(u8, line[std.mem.indexOf(u8, line, marker).? + marker.len ..], "\n");
    var parsed = try rt.json_safe.parseFromSlice(std.json.Value, testing.allocator, body, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
}

/// What a finished shell-tool result says about the run, read back out of the
/// `[shell_result]` contract line this module itself writes.
///
/// It exists because the one thing the tool protocol cannot express in the
/// output text alone is "this tool ran and failed", which is the whole trigger
/// condition for the documented `PostToolUseFailure` hook event ("Runs when a
/// tool that started executing fails"), and the source of the `Exit code N`
/// first line that event's `error` string is documented to carry for Bash. The
/// parse lives next to the producer so the two cannot drift; callers get a
/// struct, never a substring search.
pub const RunStatus = struct {
    /// True when the command started and did not finish successfully. False
    /// for a clean exit, for a user cancellation (documented: "Cancelling a
    /// running tool does not fire this hook"), for a command moved to the
    /// background (still running, nothing has failed yet) and for every
    /// never-executed rejection (`invalid_input` / `interactive_reroute` /
    /// `redirect_tool`), which the docs place before hooks run.
    ///
    /// Deliberately NOT "the exit code was non-zero": for a command that
    /// reached a normal exit, the verdict comes from the contract line's own
    /// `return_code_interpretation` (see `failedFromInterpretation`), which
    /// `core/command_semantics.zig` fills precisely to record that some
    /// non-zero exits are not errors -- `grep`/`rg` exit 1, `diff` exit 1,
    /// `test` exit 1. Reading the raw code instead would report every
    /// ordinary search and conditional as a failed tool run.
    failed: bool = false,
    /// The process exit status when the run reached a normal exit. Null when
    /// it did not (timeout, signal, cancellation, never started). Reported
    /// faithfully even when `failed` is false: it is the code the command
    /// really returned, not a restatement of the verdict.
    exit_code: ?i32 = null,
};

/// What the producer's own `return_code_interpretation` verdict says about
/// whether a finished run failed, or null for a verdict this reader does not
/// know -- where the caller falls back to the raw exit status, so a verdict
/// added to the producer later cannot silently read as success.
///
/// The non-error verdicts are the documented informational outcomes:
/// `returnCodeInterpretation` emits them for exactly the cases
/// `command_semantics.interpret` declines to call an error.
fn failedFromInterpretation(interpretation: []const u8) ?bool {
    const non_error = [_][]const u8{
        "success",
        "non_error",
        "no_matches_found",
        "files_differ",
        "condition_false",
        "partial_success",
    };
    for (non_error) |verdict| {
        if (std.mem.eql(u8, interpretation, verdict)) return false;
    }
    if (std.mem.eql(u8, interpretation, "error")) return true;
    return null;
}

/// Read the `[shell_result]` line out of a shell-tool result. A result with no
/// such line (not produced by this module, or truncated past it) reports the
/// neutral `.{}` -- "nothing known", which is the same answer every tool
/// without a process of its own gives.
pub fn statusFromOutput(allocator: std.mem.Allocator, text: []const u8) RunStatus {
    const marker = "[shell_result] ";
    // The contract line is the last thing appended for every terminal state,
    // so scan from the end: a command whose own stdout happened to contain the
    // marker cannot outrank zcode's own trailer.
    const idx = std.mem.lastIndexOf(u8, text, marker) orelse return .{};
    const rest = text[idx + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, rest[0..end], .{}) catch return .{};
    defer parsed.deinit();
    if (parsed.value != .object) return .{};
    const obj = parsed.value.object;

    const termination = if (obj.get("termination")) |t|
        (if (t == .string) t.string else "")
    else
        "";
    const interpretation = if (obj.get("return_code_interpretation")) |v|
        (if (v == .string) v.string else "")
    else
        "";
    const exit_code: ?i32 = blk: {
        const v = obj.get("exit_code") orelse break :blk null;
        if (v != .integer) break :blk null;
        break :blk std.math.cast(i32, v.integer) orelse null;
    };

    if (std.mem.eql(u8, termination, "exited")) {
        // The producer already classified this exit one function away, in the
        // same contract object. Use its answer; fall back to the raw code only
        // when the verdict is missing or unrecognised.
        const failed = failedFromInterpretation(interpretation) orelse ((exit_code orelse 0) != 0);
        return .{ .failed = failed, .exit_code = exit_code };
    }
    // A timeout and a signal death both mean the command ran and did not
    // succeed; neither carries an exit status.
    if (std.mem.eql(u8, termination, "timeout") or std.mem.eql(u8, termination, "nonstandard")) {
        return .{ .failed = true, .exit_code = null };
    }
    return .{ .exit_code = exit_code };
}

fn sandboxStatus(sandbox_profile: []const u8) []const u8 {
    if (std.mem.eql(u8, sandbox_profile, "danger-full-access")) return "disabled";
    if (!sandbox_mod.requiresEnforcedShellSandbox(sandbox_profile)) return "not_required";
    // The profile describes an isolated shell but nothing switched the sandbox
    // on, so this command ran unwrapped. Its own status value rather than
    // "disabled" or "not_required": those two mean "the profile does not ask
    // for isolation", and this one means "it does, and the sandbox is off".
    // Reporting "enforced" here would be a false statement to the model about
    // the command it just ran -- the same reason `excluded` exists.
    if (!sandbox_mod.shellSandboxActive(sandbox_profile)) return "not_enabled";
    if (sandbox_mod.hasShellSandboxBackend(sandbox_profile)) return "enforced";
    if (sandbox_mod.allowLegacyUnisolatedShell()) return "legacy_unisolated";
    return "unavailable";
}

fn returnCodeInterpretation(exit_code: u8, semantic: command_semantics.Result) []const u8 {
    if (exit_code == 0) return "success";
    if (semantic.is_error) return "error";
    if (semantic.message) |message| {
        if (std.mem.eql(u8, message, "no matches found")) return "no_matches_found";
        if (std.mem.eql(u8, message, "files differ")) return "files_differ";
        if (std.mem.eql(u8, message, "condition is false")) return "condition_false";
        if (std.mem.indexOf(u8, message, "inaccessible") != null) return "partial_success";
    }
    return "non_error";
}

/// Run hint-protocol extraction on the assembled tool output, log any
/// hints to stderr via std.log, and return the stripped bytes to the
/// caller (model). Ported from claude-code-main/src/utils/
/// claudeCodeHints.ts: the harness scans for `<claude-code-hint />`
/// tags, records them, and removes them from the model-visible output
/// so a CLI can signal "offer this plugin" without contaminating the
/// conversation transcript.
///
/// For now we only log hints -- surfacing them in an interactive
/// dialog is a follow-up pass. Logging is still useful: users running
/// zcode verbose or tailing the log file see a clear note when a CLI
/// advertises a plugin.
fn finalizeShellOutput(
    allocator: std.mem.Allocator,
    out: *std_io.StringBuilder,
    command: []const u8,
) ![]u8 {
    const raw = try out.toOwnedSlice();
    defer allocator.free(raw);

    const result = hint_protocol.extractHints(allocator, raw, command) catch |err| {
        // Hint extraction is best-effort -- any failure (OOM, etc.)
        // should not block the shell tool's return path. Return an
        // unmodified copy of the raw output so the model still sees
        // the command result.
        std.log.warn("hint-protocol extraction failed: {s}", .{@errorName(err)});
        return allocator.dupe(u8, raw) catch err;
    };
    defer {
        for (result.hints) |*h| h.deinit(allocator);
        allocator.free(result.hints);
    }

    for (result.hints) |hint| {
        std.log.info(
            "shell-hint v={d} type={s} value='{s}' source='{s}'",
            .{ hint.v, hint.hint_type.toString(), hint.value, hint.source_command },
        );
    }

    return result.stripped;
}

/// Run a command in the background with sandbox enforcement.
/// Uses the same execution plan as foreground run() for sandbox consistency.
/// The child is double-forked via nohup to avoid zombie accumulation.
pub fn runBackground(allocator: std.mem.Allocator, cwd: []const u8, command: []const u8, sandbox_profile: []const u8) ![]u8 {
    // Same input validation as the foreground path.
    const security_mod = @import("bash_security.zig");
    if (security_mod.validateCommandInput(command)) |reason| {
        return std.fmt.allocPrint(allocator, "[invalid command] {s}\n", .{reason});
    }
    // This path's own launch line is `nohup <cmd> >/dev/null 2>&1 &`, so a
    // command carrying its own redirect or `&` collides with it exactly as it
    // does on the managed background path. Same check, same refusal.
    if (security_mod.backgroundOutputConflict(command)) |reason| {
        return std.fmt.allocPrint(allocator, "[background failed: not started]\nerror: {s}\n", .{reason});
    }

    // Build the same sandboxed execution as foreground, but wrap in nohup
    const sandboxed_command = try buildBackgroundCommandString(allocator, cwd, command, sandbox_profile);
    defer allocator.free(sandboxed_command);

    // Use nohup + & via sh -c so the process detaches properly and
    // is reparented to init (no zombie when zcode exits)
    const bg_cmd = try composeBackgroundLaunch(allocator, sandboxed_command);
    defer allocator.free(bg_cmd);

    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "/bin/sh", "-c", bg_cmd },
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(256),
    }) catch |err| {
        return std.fmt.allocPrint(allocator, "[background failed: {s}]\n", .{@errorName(err)});
    };
    defer allocator.free(result.stderr);

    const pid_str = std.mem.trim(u8, result.stdout, " \t\r\n");
    defer allocator.free(result.stdout);

    // Empty PID = nohup couldn't spawn the child at all. Report as
    // an outright failure rather than the misleading "backgrounded"
    // message.
    if (pid_str.len == 0) {
        return std.fmt.allocPrint(
            allocator,
            "[background failed: could not spawn]\n",
            .{},
        );
    }

    // Liveness check: the shell always prints a PID via `echo $!`
    // even when the command crashes on startup (e.g. `python app.py`
    // when python isn't installed, or a binary that segfaults
    // immediately). Without a post-spawn sanity check we'd proudly
    // report "[backgrounded][pid=12345]" for a process that died
    // 2ms after fork() -- leaving the model convinced its server
    // is running when it's already dead. Sleep for a short grace
    // period and re-verify the PID is still alive. If it's gone,
    // flip the message to "crashed immediately" and include any
    // stderr curl from a companion `2>/dev/null` redirect -- actually
    // we redirected stderr to /dev/null so we can't recover it.
    // The grace period (200ms) matches the reference's
    // claude-code-main/src/tools/BashTool/BashTool.ts post-spawn
    // verification window.
    clock.sleepNanos(200 * std.time.ns_per_ms);

    const pid_num = std.fmt.parseInt(i32, pid_str, 10) catch {
        return std.fmt.allocPrint(
            allocator,
            "[backgrounded]\n[pid={s}]\n[noOutputExpected=true]\n",
            .{pid_str},
        );
    };

    if (!backgroundPidIsAlive(pid_num)) {
        return std.fmt.allocPrint(
            allocator,
            "[background FAILED: process exited within 200ms]\n[pid={s} is no longer running]\nThe command spawned successfully but crashed or exited before we could confirm it was running. Check the command for missing dependencies, syntax errors, or immediate failures. Try running it in the foreground first (without run_in_background=true) to see stderr.\n",
            .{pid_str},
        );
    }

    return std.fmt.allocPrint(
        allocator,
        "[backgrounded]\n[pid={s}]\n[verified alive at +200ms]\n[noOutputExpected=true]\n",
        .{pid_str},
    );
}

/// Compose the detached launch line `runBackground` hands to `/bin/sh -c`.
///
/// Split out of `runBackground` so a test can execute the exact text the
/// production path executes, because this composition puts a hard shape
/// constraint on `buildBackgroundCommandString`'s output: the string lands
/// AFTER a command name, and `nohup` is the process that then has to exec its
/// first word. A string starting with a `NAME=value` assignment -- perfectly
/// valid as a line in a shell script, which is where the OTHER consumer
/// (`task.taskRun`) puts it -- makes `nohup` look for a program literally
/// called `NAME=value`, and the child never starts at all.
fn composeBackgroundLaunch(allocator: std.mem.Allocator, sandboxed_command: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "nohup {s} >/dev/null 2>&1 & echo $!", .{sandboxed_command});
}

/// `buildBackgroundCommandStringWithSnapshot` with no session snapshot and no
/// additional working directories -- the shape a caller with no session in
/// reach (`runBackground`, unit tests) wants. `&.{}` is fail-closed: the jail
/// grants the workspace and nothing beyond it.
pub fn buildBackgroundCommandString(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    sandbox_profile: []const u8,
) ![]u8 {
    return buildBackgroundCommandStringWithSnapshot(allocator, cwd, command, sandbox_profile, null, &.{});
}

/// `extra_dirs` is this call's additional working directories, carried per
/// call rather than installed process-wide -- see
/// `tool_dispatch.ToolExecutionRequest.extra_dirs`.
pub fn buildBackgroundCommandStringWithSnapshot(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    sandbox_profile: []const u8,
    snapshot_path: ?[]const u8,
    extra_dirs: []const []const u8,
) ![]u8 {
    // The background path builds a shell command STRING from the plan argv and
    // hands it to `task.taskRun`, which spawns `/bin/sh -lc <script>` with NO
    // `environ_map` -- so the child inherits zcode's full environment and
    // nothing that lives in `plan.env_map` can reach it.
    //
    // Which seams do and do not survive that, exactly:
    //
    //   * The sourced snapshot and CLAUDE_ENV_FILE, and the
    //     CLAUDE_CODE_SHELL_PREFIX wrapper, DO apply: `buildExecutionPlan`
    //     bakes them into argv, and argv is what becomes the string.
    //   * The settings `[env]` table, `/env set` values, the tmux socket
    //     redirect and CLAUDE_CODE_SESSION_ID do NOT reach a background child.
    //     They live only in `plan.env_map`, hence the `.{}` here: passing a
    //     real `ChildEnv` would build a map nobody reads and change nothing.
    //   * CLAUDE_CODE_SUBPROCESS_ENV_SCRUB is a security control, not a
    //     convenience like the four above, so it may not be quietly dropped
    //     the way they are: `run_in_background` is a field the MODEL chooses,
    //     and a scrub the model can opt out of by flipping it is not a scrub.
    //     It is reapplied below as an `env -u ...` prefix, which is the one
    //     form of environment control that travels inside a command string.
    //   * CLAUDECODE is not a convenience either: the documented contract is
    //     that it marks EVERY subprocess, and a `run_in_background: true` that
    //     silently unmarked the child would be exactly the one-path-only
    //     export the marker exists to rule out. It rides the same `env`
    //     prefix, as an operand assignment, and CLAUDE_PID rides with it --
    //     "Bash and PowerShell tool commands" is the documented spawn family,
    //     and the pkill guard the pid feeds matters most on a command that
    //     keeps running after the turn.
    //
    // The sandbox env map is the remaining gap: a backgrounded command under
    // an enforced profile still inherits the parent environment, because
    // reproducing an allowlist in string form means writing every value into
    // the task script on disk. That is pre-existing and tracked separately;
    // the scrub prefix below at least strips the credentials from it.
    //
    // `.none` because this plan is rendered and then DROPPED: the `defer`
    // below deletes everything the plan owns, including the sandbox scratch
    // directory, long before `task.taskRun` spawns the string. Asking for the
    // directory here produced a `--bind` for a path that no longer existed,
    // which bwrap refuses to start on -- see `PlanKind`.
    var plan = try buildExecutionPlan(allocator, cwd, command, sandbox_profile, snapshot_path, .{}, extra_dirs, .background);
    defer plan.deinit(allocator);

    var cmd_buf = std_io.StringBuilder.init(allocator);
    defer cmd_buf.deinit();

    const prefix = try backgroundEnvPrefix(allocator);
    defer allocator.free(prefix);
    try cmd_buf.appendSlice(prefix);

    for (plan.argv, 0..) |arg, i| {
        if (i > 0) try cmd_buf.append(' ');
        const quoted = try tool_helpers.shellQuoteAlloc(allocator, arg);
        defer allocator.free(quoted);
        try cmd_buf.appendSlice(quoted);
    }
    return cmd_buf.toOwnedSlice();
}

/// Render the `/usr/bin/env [-u NAME]... CLAUDECODE=1 CLAUDE_PID=<pid> `
/// prefix that carries both environment seams into a child we can only reach
/// through a command STRING -- the `run_in_background` and `Monitor` paths,
/// whose spawn goes through `task.taskRun` or `nohup` and takes no env map.
/// The subprocess env scrub supplies the `-u` names; the documented subprocess
/// marker and the documented parent pid are the operand assignments.
///
/// It is ONE `env` invocation, and it is always an `env` invocation even with
/// nothing to unset, because this prefix is not free to be a bare `NAME=value`
/// shell assignment. The string it opens is composed after a command name:
/// `runBackground` writes `nohup <string> >/dev/null 2>&1 &`, so whatever word
/// comes first is what `nohup` execs. `nohup CLAUDECODE=1 /bin/sh -c ...`
/// fails with `nohup: CLAUDECODE=1: No such file or directory` and starts no
/// child at all -- a shell assignment prefix is shell syntax, which only the
/// task-script consumer parses. Going through a real utility makes the string
/// self-contained for every consumer, and `env` is the utility that applies
/// `NAME=value` operands to the command it then execs, which is exactly the
/// semantics the assignment prefix had.
///
/// `env -u` rather than `env -i K=V ...`: unsetting the credential names is
/// exactly parent-env-minus-credentials, the same semantics
/// `buildScrubbedParentEnvMap` gives a foreground command, and it keeps every
/// VALUE out of the task script that gets written to disk. `-u` is not in
/// POSIX's `env` (which specifies only `-i`), but GNU coreutils, BSD/macOS and
/// busybox all have it, which covers every platform zcode builds for. The
/// absolute path keeps a PATH entry from deciding what `env` means.
///
/// Scope note: the names come from ZCODE's environment, which is what the
/// scrub is defined over. `taskRun` launches through `/bin/sh -lc`, so a login
/// profile could export a credential zcode never had; because `env -u` runs
/// last, inside the script, it still removes any such name we know of, but a
/// name only the profile introduces is outside what this can see.
fn backgroundEnvPrefix(allocator: std.mem.Allocator) ![]u8 {
    // Nothing to unset unless the operator asked for the scrub or named a
    // credential, and then the marker alone is the whole prefix -- no need to
    // read the environment.
    const scrub = subprocessEnvScrubEnabled();
    const policy = sandbox_settings.current();
    if (!scrub and policy.denied_env_vars.len == 0 and policy.masked_env_vars.len == 0) {
        return renderBackgroundEnvPrefix(allocator, &.{}, &.{});
    }

    var names = std.array_list.Managed([]const u8).init(allocator);
    defer names.deinit();
    // Masked names are SET, not unset, so they need their own list and their
    // own sentinel strings -- which this function owns and frees.
    var masked = std.array_list.Managed(MaskedAssignment).init(allocator);
    defer {
        for (masked.items) |m| allocator.free(m.sentinel);
        masked.deinit();
    }

    var parent = try env_mod.parentEnvMap(allocator);
    defer parent.deinit();

    var it = parent.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        // `sandbox.credentials.envVars` applies here too, and unconditionally:
        // a backgrounded command is still a command the operator said may not
        // see that variable, and this string is the ONLY way to reach a child
        // that takes no env map.
        if (policy.deniesEnvVar(key)) {
            try names.append(key);
            continue;
        }
        // A mask reaches this child the same way: as an `env` OPERAND that
        // overwrites the inherited value with the sentinel. `env -u` would be
        // the `deny` outcome, which is the wrong one -- the command is
        // supposed to see a placeholder, not an unset variable.
        if (policy.masksEnvVar(key)) {
            // `env` parses an operand as `NAME=value` ITSELF, so a name that
            // is not a plain shell word cannot be written as an assignment at
            // all -- quoting it would make it an ordinary argument and leave
            // the inherited credential in place. Such a name is unset
            // instead: the `deny` outcome, which is the fail-closed one.
            if (!envNameIsShellWord(key)) {
                try names.append(key);
                continue;
            }
            const sentinel = try credential_sentinel.forName(allocator, key);
            errdefer allocator.free(sentinel);
            try masked.append(.{ .name = key, .sentinel = sentinel });
            continue;
        }
        if (scrub and subprocessEnvScrubRemoves(key)) try names.append(key);
    }
    // Sorted for a stable, reviewable command string.
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    std.mem.sort(MaskedAssignment, masked.items, {}, struct {
        fn lessThan(_: void, a: MaskedAssignment, b: MaskedAssignment) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    return try renderBackgroundEnvPrefix(allocator, names.items, masked.items);
}

/// One `NAME=<sentinel>` operand of the background `env` prefix.
const MaskedAssignment = struct { name: []const u8, sentinel: []const u8 };

/// String half of `backgroundEnvPrefix`, split out so the rendering is
/// testable without touching the process environment.
fn renderBackgroundEnvPrefix(
    allocator: std.mem.Allocator,
    unset_names: []const []const u8,
    masked: []const MaskedAssignment,
) ![]u8 {
    var buf = std_io.StringBuilder.init(allocator);
    defer buf.deinit();
    try buf.appendSlice("/usr/bin/env");
    for (unset_names) |name| {
        try buf.appendSlice(" -u ");
        // A normal environment-variable name is already a single shell word,
        // and leaving it bare keeps the generated line readable in the
        // transcript and in the task script. Anything else -- the parent
        // environment can hold names a shell would read as syntax -- is
        // single-quoted.
        if (envNameIsShellWord(name)) {
            try buf.appendSlice(name);
        } else {
            const quoted = try tool_helpers.shellQuoteAlloc(allocator, name);
            defer allocator.free(quoted);
            try buf.appendSlice(quoted);
        }
    }
    // The masked assignments are operands, so they go after the `-u` flags,
    // beside the marker. `backgroundEnvPrefix` has already diverted any name
    // that is not a plain shell word into `unset_names`, because `env` parses
    // an operand as `NAME=value` itself and a quoted name would not be an
    // assignment at all; the assertion keeps a future caller from
    // reintroducing that hole.
    for (masked) |m| {
        std.debug.assert(envNameIsShellWord(m.name));
        try buf.appendSlice(" ");
        try buf.appendSlice(m.name);
        try buf.appendSlice("=");
        const quoted = try tool_helpers.shellQuoteAlloc(allocator, m.sentinel);
        defer allocator.free(quoted);
        try buf.appendSlice(quoted);
    }
    // The marker goes after the `-u` flags, where `env` expects its operands.
    // Name and value are compile-time constants from `core/env.zig`, so there
    // is nothing here a hostile environment could inject.
    try buf.appendSlice(" " ++ env_mod.SUBPROCESS_MARKER_NAME ++ "=" ++ env_mod.SUBPROCESS_MARKER_VALUE);
    // CLAUDE_PID rides with it, for the reason the marker does: "Bash and
    // PowerShell tool commands" is the documented spawn family, and a
    // `run_in_background: true` -- a field the MODEL chooses -- that silently
    // dropped the pid would be the one-path-only export the variable exists to
    // rule out. The pkill guard it feeds matters MOST on a backgrounded
    // command. Decimal digits of our own pid, which `ps` already shows, so
    // nothing secret is written into the task script. (`TRACEPARENT` does NOT
    // ride along: it is an env-map value like `CLAUDE_CODE_SESSION_ID` above,
    // and unlike a pid a trace id is a correlation handle this path would bake
    // into a file on disk.)
    try buf.appendSlice(" " ++ env_mod.SUBPROCESS_PID_NAME ++ "=");
    try buf.appendSlice(env_mod.selfPidString());
    try buf.appendSlice(" ");
    return buf.toOwnedSlice();
}

/// True when `name` is a plain `[A-Za-z0-9_]+` environment-variable name, i.e.
/// one that needs no shell quoting to survive as a single word.
fn envNameIsShellWord(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// Spill output past the inline cap to a file the model is pointed at
/// (`[persisted_output=<path>]`) and reads back with Read or Bash. It is
/// therefore plaintext -- the model's tools cannot open a sealed file -- and
/// kept owner-only, in the running session's artifact directory, so it is
/// erased with the session (`core/tool_artifacts.spillDir`).
fn persistShellOutput(allocator: std.mem.Allocator, output: []const u8, command: []const u8) ![]u8 {
    const paths_mod = @import("../core/paths.zig");
    const tool_artifacts = @import("../core/tool_artifacts.zig");
    var resolved = try paths_mod.resolve(allocator);
    defer resolved.deinit(allocator);

    const results_dir = try tool_artifacts.spillDir(allocator, resolved.zcode_home, resolved.sessions_dir);
    defer allocator.free(results_dir);

    const nonce = rng.int(u32);
    const filename = try std.fmt.allocPrint(allocator, "shell-{d}-{x}.txt", .{ clock.nowSeconds(), nonce });
    defer allocator.free(filename);

    const path = try std.fs.path.join(allocator, &.{ results_dir, filename });
    errdefer allocator.free(path);

    // 0600, and never through a file someone else placed at that name.
    const file = try std.Io.Dir.cwd().createFile(rt.io, path, .{
        .truncate = true,
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(rt.io);
    try file.writeStreamingAll(rt.io, output);
    if (command.len > 0) {
        try file.writeStreamingAll(rt.io, "\n\n[command]\n");
        try file.writeStreamingAll(rt.io, command);
    }
    return path;
}

/// Check whether a PID is still alive. Uses `kill(pid, 0)` which
/// posts no signal but returns EPERM/ESRCH based on whether the
/// process exists. ESRCH means the process is gone; anything else
/// (including EPERM for "not yours") means it's still around.
fn backgroundPidIsAlive(pid: i32) bool {
    const pid_t: std.posix.pid_t = @intCast(pid);
    if (std.c.kill(pid_t, @fromBackingInt(@intCast(0))) != 0) {
        // ESRCH means the process is gone; anything else (EPERM etc.)
        // implies it exists. Treat any non-ESRCH errno as alive.
        const e = std.posix.errno(@as(c_int, -1));
        if (e == .SRCH) return false;
    }
    return true;
}

/// `extra_dirs` is the session's additional working directories for THIS call
/// -- each `--add-dir`, `/add-dir` and `permissions.additionalDirectories`
/// entry -- and the two sandboxed branches below are the only consumers. It
/// is an argument rather than something a backend builder reads out of module
/// state, because zcode runs a second, full `AgentRuntime` on its own thread
/// for every background agent and the two have different lists: see
/// `tool_dispatch.ToolExecutionRequest.extra_dirs`. The direct (unsandboxed)
/// branches ignore it, which is right -- with no jail there is nothing to
/// grant, and a direct command's paths are the permission layer's business.
fn buildExecutionPlan(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    sandbox_profile: []const u8,
    snapshot_path: ?[]const u8,
    child_env: ChildEnv,
    extra_dirs: []const []const u8,
    kind: PlanKind,
) !ExecutionPlan {
    // bash-shell-02: when a shell environment snapshot is available, prefix
    // the command with `. '<snapshot>';` so it runs with the user's captured
    // aliases/functions/options, and do the same for an operator's
    // CLAUDE_ENV_FILE. The snapshot replaces login-shell sourcing, so the plan
    // builders keep using `-c` (not `-lc`). `command` itself is never mutated
    // -- the wrapped form is only what we exec; display, analysis, and the
    // [shell_result] contract all keep the raw command.
    const sourced_command = try wrapWithSourcedFiles(allocator, command, snapshot_path, claudeEnvFilePath());
    defer allocator.free(sourced_command);

    // CLAUDE_CODE_SHELL_PREFIX goes on OUTSIDE the sourcing, not between it
    // and the command: the wrapper's documented job is `exec bash -c "$1"`,
    // so whatever is not inside `$1` never runs at all -- the env file and the
    // snapshot have to travel with the command, in the shell the wrapper
    // starts.
    const prefixed_command = try wrapWithShellPrefix(allocator, sourced_command);
    defer allocator.free(prefixed_command);

    // The opt-in `tool_limit_*` caps go on outermost of all, so the shell
    // zcode starts sets them before the prefix wrapper, the sourced files or
    // the command can run, and everything after inherits them. Inside the OS
    // sandbox when there is one: they are part of the command line it runs.
    // See `core/resource_limits.zig`.
    const exec_command = try resource_limits.prefixCommand(allocator, prefixed_command, resource_limits.toolLimits());
    defer allocator.free(exec_command);

    // `shellSandboxActive`, not `requiresEnforcedShellSandbox`: the profile
    // describing an isolated shell is half the question, and the other half is
    // whether anybody asked for the isolation. "The sandbox is off by
    // default. To turn it on, run `/sandbox` in a session ... or set
    // `sandbox.enabled` to `true`" -- so with nothing asking, the child runs
    // directly, exactly as it does under `none`.
    if (!sandbox_mod.shellSandboxActive(sandbox_profile)) {
        // The credential floor travels with the plan, not with the wrapper: a
        // profile that asks for isolation owes its child the floor whether or
        // not the sandbox that usually carries it is running. `none` and
        // `danger-full-access` ask for neither and keep inheriting.
        const floor_profile: ?[]const u8 =
            if (sandbox_mod.requiresEnforcedShellSandbox(sandbox_profile)) sandbox_profile else null;
        return buildDirectPlan(allocator, cwd, exec_command, child_env, floor_profile);
    }

    // `sandbox.excludedCommands`: "name commands that Claude Code runs outside
    // the sandbox", which means "no filesystem restrictions and no network
    // proxy" -- i.e. the direct plan. The RAW command is what the entry is
    // matched against, not `exec_command`: the snapshot source, the
    // `CLAUDE_ENV_FILE` source and `CLAUDE_CODE_SHELL_PREFIX` are zcode's own
    // wrapping, and matching an operator's pattern against them would make the
    // answer depend on settings that have nothing to do with the exclusion.
    //
    // This is the ONLY route out of the sandbox for a tool call. A per-call
    // `dangerouslyDisableSandbox` goes through `agent_tools
    // .resolveBashSandboxProfile`, which is where `allowUnsandboxedCommands`
    // decides whether the parameter is honoured at all.
    if (sandbox_settings.current().excludesCommand(allocator, command)) {
        var plan = try buildDirectPlan(allocator, cwd, exec_command, child_env, null);
        plan.excluded_from_sandbox = true;
        return plan;
    }

    if (!sandbox_mod.hasShellSandboxBackend(sandbox_profile)) {
        if (sandbox_mod.allowLegacyUnisolatedShell()) {
            // Isolation WAS asked for and this host cannot deliver it, so the
            // floor is the only part of the posture still reachable. Keep it.
            return buildDirectPlan(allocator, cwd, exec_command, child_env, sandbox_profile);
        }
        return error.SandboxBackendUnavailable;
    }

    return switch (activeShellBackend()) {
        .direct => buildDirectPlan(allocator, cwd, exec_command, child_env, sandbox_profile),
        .macos_seatbelt => buildMacosSeatbeltPlan(allocator, cwd, exec_command, sandbox_profile, child_env, extra_dirs, kind),
        .linux_bwrap => buildLinuxBwrapPlan(allocator, cwd, exec_command, sandbox_profile, child_env, extra_dirs, kind),
    };
}

/// Prefix `command` with a guarded source for each file the child shell should
/// run first: the shell-environment snapshot (bash-shell-02), then the
/// operator's `CLAUDE_ENV_FILE`. Returns an owned copy of `command` unchanged
/// when there is neither.
///
/// Both run in the SAME shell process as the command, which is the whole
/// point of CLAUDE_ENV_FILE: an `export` in a sourced file is visible to the
/// command, where an export made *by* one command never reaches the next one.
/// Because this runs per command rather than once per session, that visibility
/// does not depend on command order. This is why the guard below must never
/// become a subshell -- `( . 'f' )` cannot abort the parent, but it also
/// discards every export, which is the entire feature.
///
/// Order: snapshot first, env file second, so an operator who sets both gets
/// the env file's exports winning over whatever the captured shell had.
///
/// The emitted form is
///     if [ -r '<f>' ]; then command . '<f>' 2>/dev/null || true; fi;
/// and every piece of it is load-bearing, because `.` is a POSIX SPECIAL
/// built-in: an error in one aborts a non-interactive shell, and `|| true`
/// does NOT stop that. The previous form was
///     . '<f>' 2>/dev/null || true;
/// whose docstring claimed "a stale, unreadable or partial file never makes
/// an otherwise-fine command fail". Measured against both shells, it did:
///
///   form                          dash (Ubuntu /bin/sh)   bash (macOS /bin/sh)
///   . 'missing' 2>/dev/null||true  aborts, exit 2          aborts, exit 1
///   . 'ok' 2>'unwritable'   ||true  aborts, exit 2          survives
///   guarded form (above)           survives                survives
///
///   * `[ -r '<f>' ]` keeps us out of the "cannot open" abort, which is the
///     case BASH aborts on (exit 1) -- `command` alone does not save it.
///   * `command` strips the special-built-in property, so a redirection
///     failure (an unwritable /dev/null, exactly the bwrap bug above) or a
///     file that disappears between the test and the source degrades to an
///     ordinary non-zero status instead of killing the shell. This is the
///     case DASH aborts on (exit 2).
///   * `|| true` then absorbs that ordinary status.
///
/// So the command runs even when the snapshot does not, which is the
/// documented intent. The paths come from our own session state and the
/// operator's environment respectively, never from the model, but both are
/// still single-quoted.
fn wrapWithSourcedFiles(
    allocator: std.mem.Allocator,
    command: []const u8,
    snapshot_path: ?[]const u8,
    env_file_path: ?[]const u8,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    var any = false;
    for ([_]?[]const u8{ snapshot_path, env_file_path }) |maybe_path| {
        const path = maybe_path orelse continue;
        if (path.len == 0) continue;
        const quoted = try tool_helpers.shellQuoteAlloc(allocator, path);
        defer allocator.free(quoted);
        try out.writer().print("if [ -r {s} ]; then command . {s} 2>/dev/null || true; fi; ", .{ quoted, quoted });
        any = true;
    }
    if (!any) return allocator.dupe(u8, command);

    try out.appendSlice(command);
    return out.toOwnedSlice();
}

/// Wrap `command` in the operator's `CLAUDE_CODE_SHELL_PREFIX`, which gets the
/// whole command line as ONE shell-quoted argument -- `/path/to/logger.sh
/// '<command>'` -- so the wrapper reads it from `$1` and re-evaluates it with
/// `exec bash -c "$1"`. Returns an owned copy of `command` unchanged when no
/// prefix is set.
///
/// The prefix is substituted as shell text rather than as a single argv[0], so
/// a prefix with its own words and flags (`/usr/bin/time -v`, `sudo -u nobody
/// --`) works as written. That is safe in the direction that matters: the
/// prefix comes from zcode's environment, which only the operator can set,
/// while the model-supplied command is shell-quoted into one argument and so
/// cannot add words to the prefix's command line. Quoting it also keeps the
/// wrapper from re-splitting the command on whitespace, which would silently
/// hand it `touch` with `prefixed.txt` as a second argument.
///
/// The security analysis in `runWithSnapshotAndEnv` has already run against
/// the raw command by this point, so wrapping cannot route a command around a
/// gate.
fn wrapWithShellPrefix(allocator: std.mem.Allocator, command: []const u8) ![]u8 {
    const prefix = shellPrefix() orelse return allocator.dupe(u8, command);
    const quoted = try tool_helpers.shellQuoteAlloc(allocator, command);
    defer allocator.free(quoted);
    return std.fmt.allocPrint(allocator, "{s} {s}", .{ prefix, quoted });
}

/// Apply settings-sourced env (settings-02) and then session-scoped env vars
/// to a plan's env_map. Used by every execution plan path so config `[env]`
/// values and `/env set` values reach the child process regardless of whether
/// we're sandboxed or not. If the plan didn't already have an env_map we seed
/// one from the PARENT process env first -- `environ_map` REPLACES the child
/// environment rather than extending it, so building from empty stripped
/// PATH/HOME/LANG/SSH_AUTH_SOCK from the child the moment anything at all
/// (one session var, one settings `[env]` entry, or merely having tmux on
/// PATH) triggered the custom-env plan.
///
/// Precedence: settings env is applied FIRST, then session env on top, so
/// `/env set FOO=...` overrides a `[env] FOO = ...` config value (matching the
/// reference, where session overrides settings). `CLAUDE_CODE_SESSION_ID`, the
/// `CLAUDECODE` marker, `CLAUDE_PID` and `TRACEPARENT` go on after both,
/// because none of them is a value anyone configured: they are set
/// automatically and have to describe the session, the process and the span
/// that are actually running.
///
/// The marker is also why there is no longer a "nothing needs overriding ->
/// keep inheriting the raw env for free" shortcut. It has to reach EVERY
/// command the Bash tool runs -- that is the whole point of a variable
/// scripts branch on -- so a plain command with no session env, no settings
/// `[env]` and no tmux still pays for one copy of the parent environment.
///
/// Every one of these layers lands AFTER `buildSandboxedEnvMap` has built its
/// allowlisted map and run the credential scrub, which is what lets a session
/// id survive into a sandboxed child without widening the allowlist.
fn applySessionEnvToPlan(allocator: std.mem.Allocator, plan: *ExecutionPlan, child_env: ChildEnv) !void {
    const session_env = @import("../core/session_env.zig");
    const settings_env = child_env.settings_env;
    // An empty id counts as absent: exporting a blank CLAUDE_CODE_SESSION_ID
    // would make `${CLAUDE_CODE_SESSION_ID:-GONE}` answer the same either way,
    // so a script could not tell "no session" from "a session with no id".
    const session_id: ?[]const u8 = blk: {
        const sid = child_env.session_id orelse break :blk null;
        break :blk if (sid.len > 0) sid else null;
    };

    if (plan.env_map == null) {
        // Seed from the parent environment, then layer the overrides on top:
        // an override must ADD to the child's environment, not replace it.
        // Unconditional, because the `CLAUDECODE` marker below is always an
        // override -- see the doc comment.
        plan.env_map = try env_mod.parentEnvMap(allocator);
    }
    // Settings env first (lower precedence). The backing slices live on
    // Config, which outlives the plan, so put() borrowing them is safe.
    for (settings_env) |pair| {
        try plan.env_map.?.put(pair.name, pair.value);
    }
    // Session env next (higher precedence): overrides settings env.
    try session_env.applyToEnvMap(&plan.env_map.?);
    // CLAUDE_CODE_SESSION_ID last of the three: a `[env]` table or an `/env
    // set` that named it would otherwise hand the child an id that correlates
    // to nothing, which is worse than not setting it at all.
    if (session_id) |sid| try plan.env_map.?.put("CLAUDE_CODE_SESSION_ID", sid);
    // CLAUDECODE=1, for the same reason and with the same precedence: it is a
    // statement of fact about the child ("an agent spawned you"), so neither
    // a settings `[env]` entry nor an `/env set` may answer it. Like the
    // session id it needs no sandbox-allowlist entry, because it lands after
    // `buildSandboxedEnvMap` has already filtered and scrubbed.
    try env_mod.putSubprocessMarker(&plan.env_map.?);
    // CLAUDE_PID, with the same precedence and for the same reason: "Claude
    // Code sets this to its own process ID in the subprocesses it spawns:
    // Bash and PowerShell tool commands and hook commands." A script that
    // reads it to signal the agent that asked -- or a `pkill` guard that
    // reads it to avoid killing that agent -- is handed the wrong process if
    // a settings `[env]` entry or an `/env set` could answer it, so this
    // lands after both layers.
    try env_mod.putSelfPid(&plan.env_map.?);
    // TRACEPARENT, the W3C trace context of the active tool-execution span:
    // "When tracing is active, Bash and PowerShell subprocesses automatically
    // inherit a TRACEPARENT environment variable containing the W3C trace
    // context of the active tool execution span." Off unless tracing is
    // configured and propagation is allowed for this session's endpoint --
    // `core/trace_context.zig` owns both halves of that decision, and leaves
    // an inherited value untouched when it says no.
    try trace_context.putSubprocessTraceparent(&plan.env_map.?);
    // tmux socket isolation: redirect agent-issued tmux to a private
    // `-L zcode-<pid>` socket so `tmux kill-server` cannot reach the user's
    // real session. Best-effort -- a no-op when tmux is absent (TMUX stays as
    // inherited). Applied LAST so an explicit `/env set TMUX=...` would win if
    // a user ever set one, but it overrides the raw inherited TMUX otherwise.
    tmux_socket.applyToEnvMap(allocator, &plan.env_map.?);
}

/// A plan with no sandbox wrapper at all: `/bin/sh -c <command>` in `cwd`.
///
/// `floor_profile` is the sandbox profile whose CREDENTIAL FLOOR this child
/// still owes, or null when it owes none. The floor is the pair of
/// unconditional removals `buildSandboxedEnvMap` applies before anything
/// optional -- zcode's own provider credentials and the loader overrides
/// (`removeEnvFloorNames`) and the named third-party credential list
/// (`removeNamedCredentialEnvVars`) -- and it is not about OS isolation at
/// all. It is about not handing a model-chosen command the developer's GitHub
/// token, npm token and AWS keys, which is what the `workspace-write`
/// paragraph on `sandbox_named_credential_floor` spells out.
///
/// So it has to travel with the PLAN rather than with the wrapper. The sandbox
/// is off by default, so a `workspace-write` session now runs its commands
/// here instead of under Seatbelt/bwrap, and a child that lost the floor along
/// with the wrapper would make the default posture weaker than it was before
/// the sandbox became opt-in.
///
/// So it is non-null exactly when the session's profile asks for isolation,
/// whether or not the wrapper materialised. The two null cases are the ones an
/// operator chose for themselves: `none` / `danger-full-access` (an
/// unrestricted session) and a `sandbox.excludedCommands` entry (this command
/// by name, which the docs put "outside the sandbox").
fn buildDirectPlan(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    child_env: ChildEnv,
    floor_profile: ?[]const u8,
) !ExecutionPlan {
    // Build the argv array directly here instead of via
    // directShellArgv's `&.{...}` literal -- that anon slice is
    // stack-resident, so its third element (the runtime `command`
    // string slice) gets invalidated before duplicateArgv copies it,
    // leading to an empty command being exec'd. Allocate locally
    // so the slice lives through the dupe.
    const args: [3][]const u8 = switch (builtin.os.tag) {
        .windows => .{ "cmd.exe", "/C", command },
        else => .{ "/bin/sh", "-c", command },
    };
    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(allocator, args[0..]),
        .child_cwd = try allocator.dupe(u8, cwd),
    };
    errdefer plan.deinit(allocator);
    // CLAUDE_CODE_SUBPROCESS_ENV_SCRUB makes the scrub a property of the
    // COMMAND, not of the sandbox profile. Without this, the scrub was
    // profile-dependent in a way nobody asked for: an unsandboxed command
    // inherited the raw parent environment -- every provider key, every CI
    // token -- unless something unrelated (a `/env set`, a `[env]` entry,
    // merely having tmux installed) happened to trigger the custom-env plan.
    //
    // What the operator gets here is the parent environment MINUS the
    // credential names, which is what the variable documents. Not the sandbox
    // allowlist: see `buildScrubbedParentEnvMap` for why an 18-name allowlist
    // on an otherwise-unconfined command breaks `git push`, proxies and every
    // activated toolchain while buying no isolation.
    if (subprocessEnvScrubEnabled()) plan.env_map = try buildScrubbedParentEnvMap(allocator);
    // The floor goes on before the operator's own deny list and before the
    // session env, so the order matches the sandboxed path exactly: an
    // operator who puts a name back with `/env set` still wins, and a
    // `credentials.envVars` entry still gets the last word.
    if (floor_profile) |profile| try applyCredentialFloorToPlan(allocator, &plan, profile);
    // A `sandbox.credentials.envVars` entry applies here too, in either mode.
    // The documented sentence is about "sandboxed commands", and an excluded
    // command is by definition not one -- but the entry names a credential
    // the operator said a Bash child may not see, and reading that as "unless
    // the command is the one you took out of the sandbox" would hand the
    // credential to exactly the least confined command in the session.
    try applyCredentialPolicyToPlan(allocator, &plan);
    try applySessionEnvToPlan(allocator, &plan, child_env);
    return plan;
}

/// Apply the two UNCONDITIONAL credential removals to a plan that may not have
/// an env map yet -- the same pair, in the same order and with the same
/// documented exception, that `buildSandboxedEnvMap` runs as its steps (1) and
/// (2) for an enforced non-hardened profile.
///
/// Builds a map from the parent environment when there is none, for the reason
/// `applyCredentialPolicyToPlan` gives: an absent map means "inherit
/// everything", which is the one shape a removal cannot be expressed in.
fn applyCredentialFloorToPlan(
    allocator: std.mem.Allocator,
    plan: *ExecutionPlan,
    sandbox_profile: []const u8,
) !void {
    if (plan.env_map == null) plan.env_map = try env_mod.parentEnvMap(allocator);
    removeEnvFloorNames(&plan.env_map.?);
    removeNamedCredentialEnvVars(&plan.env_map.?, sandboxHonoursScrubException(sandbox_profile));
}

/// Apply the credential env policy to a plan that may not have an env map
/// yet. Builds one from the parent environment when it has to, because an
/// absent map means "inherit everything", which is the one shape neither a
/// deny nor a mask can be expressed in.
fn applyCredentialPolicyToPlan(allocator: std.mem.Allocator, plan: *ExecutionPlan) !void {
    const policy = sandbox_settings.current();
    if (policy.denied_env_vars.len == 0 and policy.masked_env_vars.len == 0) return;
    if (plan.env_map == null) plan.env_map = try env_mod.parentEnvMap(allocator);
    applyCredentialEnvPolicy(&plan.env_map.?);
}

fn buildMacosSeatbeltPlan(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    sandbox_profile: []const u8,
    child_env: ChildEnv,
    extra_dirs: []const []const u8,
    kind: PlanKind,
) !ExecutionPlan {
    const resolved_cwd = try resolvedWorkspacePath(allocator, cwd);
    errdefer allocator.free(resolved_cwd);

    var temp_dir: ?[]u8 = null;
    errdefer if (temp_dir) |dir| {
        std.Io.Dir.cwd().deleteTree(rt.io, dir) catch {};
        allocator.free(dir);
    };

    var env_map: ?std.process.Environ.Map = null;
    errdefer if (env_map) |*map| map.deinit();

    // Only the WRITABLE scratch dir is profile-conditional. The env map is
    // built for every enforced profile, read-only included: skipping it meant
    // the child inherited the full parent environment, provider keys and all.
    // WHICH map it is does depend on the profile -- `sandboxEnvIsAllowlisted`
    // gives the two hardened ones the allowlist and no credential at all --
    // but every enforced profile gets one.
    if (kind.wantsScratchDir() and !std.mem.eql(u8, sandbox_profile, "read-only")) {
        temp_dir = try createScopedTempDir(allocator);
    }
    env_map = try buildSandboxedEnvMap(
        allocator,
        temp_dir,
        sandboxHonoursScrubException(sandbox_profile),
        sandboxEnvIsAllowlisted(sandbox_profile),
    );

    const policy = sandbox_settings.current();
    const profile_text = try buildMacosProfile(
        allocator,
        cwd,
        resolved_cwd,
        sandbox_profile,
        temp_dir,
        extra_dirs,
        policy,
    );
    defer allocator.free(profile_text);

    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(allocator, &.{ "/usr/bin/sandbox-exec", "-p", profile_text, "/bin/sh", "-c", command }),
        .child_cwd = resolved_cwd,
        .env_map = env_map,
        .temp_dir = temp_dir,
    };
    errdefer plan.deinit(allocator);
    try applySessionEnvToPlan(allocator, &plan, child_env);
    return plan;
}

fn buildLinuxBwrapPlan(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    command: []const u8,
    sandbox_profile: []const u8,
    child_env: ChildEnv,
    extra_dirs: []const []const u8,
    kind: PlanKind,
) !ExecutionPlan {
    const resolved_cwd = try resolvedWorkspacePath(allocator, cwd);
    errdefer allocator.free(resolved_cwd);

    var temp_dir: ?[]u8 = null;
    errdefer if (temp_dir) |dir| {
        std.Io.Dir.cwd().deleteTree(rt.io, dir) catch {};
        allocator.free(dir);
    };

    var env_map: ?std.process.Environ.Map = null;
    errdefer if (env_map) |*map| map.deinit();

    // Only the WRITABLE scratch dir is profile-conditional. The env map is
    // built for every enforced profile, read-only included: skipping it meant
    // the child inherited the full parent environment, provider keys and all.
    // WHICH map it is does depend on the profile -- `sandboxEnvIsAllowlisted`
    // gives the two hardened ones the allowlist and no credential at all --
    // but every enforced profile gets one.
    if (kind.wantsScratchDir() and !std.mem.eql(u8, sandbox_profile, "read-only")) {
        temp_dir = try createScopedTempDir(allocator);
    }
    env_map = try buildSandboxedEnvMap(
        allocator,
        temp_dir,
        sandboxHonoursScrubException(sandbox_profile),
        sandboxEnvIsAllowlisted(sandbox_profile),
    );

    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (argv.items) |arg| allocator.free(arg);
        argv.deinit();
    }

    try appendLinuxBwrapArgv(
        &argv,
        allocator,
        linuxBwrapPath() orelse return error.SandboxBackendUnavailable,
        resolved_cwd,
        sandbox_profile,
        temp_dir,
        extra_dirs,
        command,
        kind,
        sandbox_settings.current(),
    );

    const owned_argv = try argv.toOwnedSlice();
    argv = .init(allocator);

    var plan: ExecutionPlan = .{
        .argv = owned_argv,
        .child_cwd = resolved_cwd,
        .env_map = env_map,
        .temp_dir = temp_dir,
    };
    errdefer plan.deinit(allocator);
    try applySessionEnvToPlan(allocator, &plan, child_env);
    return plan;
}

/// True when `stderr` carries a sandbox BACKEND startup failure -- the
/// isolation wrapper itself could not initialise, so the command never ran.
///
/// Deliberately narrow. The `bwrap:` prefix alone is not enough: a command is
/// free to print that string itself, and misreporting an ordinary command
/// failure as a sandbox failure would send the reader off fixing their kernel.
/// So both halves have to match -- bwrap's own prefix AND one of the setup
/// failures it exits on. Everything it can say here is a hard stop; none of
/// them is something a retry fixes.
fn sandboxStartupFailure(stderr: []const u8) bool {
    if (std.mem.indexOf(u8, stderr, "bwrap: ") == null) return false;
    for ([_][]const u8{
        // Unprivileged user namespaces unavailable or restricted. This is
        // the case that matters: a hardened kernel, sysctl
        // kernel.unprivileged_userns_clone=0, or an AppArmor restriction.
        "No permissions to creating new namespace",
        "Creating new namespace failed",
        "user namespaces",
        "setting up uid map",
        // The mount phase failing: a broken /proc, a missing bind source,
        // or a kernel that refuses the devtmpfs.
        "Can't mount",
        "Can't create file at",
        "Unable to create sync pipe",
    }) |needle| {
        if (std.mem.indexOf(u8, stderr, needle) != null) return true;
    }
    return false;
}

/// Build the full bwrap command line for one sandboxed shell command.
///
/// Split out of `buildLinuxBwrapPlan` so the argv -- and above all its ORDER
/// -- is testable on every OS. `buildLinuxBwrapPlan` can only run where a
/// bwrap binary exists, which is never on the macOS dev machines and CI leg
/// where most of this suite runs, so the ordering contract below had no test
/// at all and silently inverted. `bwrap_path` is passed in rather than
/// resolved here for the same reason.
///
/// ---------------------------------------------------------------------
/// MOUNT ORDER IS LOAD-BEARING. bwrap(1) on the filesystem options: they
/// "are applied in the order they are given as arguments." An operation
/// whose target CONTAINS an earlier operation's target covers it.
///
/// This argv used to be built as
///     --proc /proc --dev /dev --ro-bind / /
/// which created a fresh procfs and a fresh devtmpfs and then mounted the
/// host's read-only root straight over the top of both, because `/` contains
/// `/proc` and `/dev`. The child therefore saw the HOST /dev, read-only, so
/// every `>/dev/null` and `2>/dev/null` failed with EACCES.
///
/// On Ubuntu that was not cosmetic but total: /bin/sh is dash, `.` is a POSIX
/// special built-in, and a failed redirection on one aborts a non-interactive
/// shell. Since every command is prefixed with a snapshot source, EVERY Bash
/// tool call died as
///     /bin/sh: 1: cannot create /dev/null: Permission denied
/// with exit 2, before reaching the real command. macOS was unaffected: a
/// different backend, and bash does not abort on that case.
///
/// Correct order, broadest target first:
///   1. `--ro-bind / /`  the read-only host tree the child may read
///   2. `--proc /proc`   fresh procfs, no longer covered by (1)
///      `--dev /dev`     fresh devtmpfs -- null, zero, full, random, urandom,
///                       tty, plus stdin/stdout/stderr/fd symlinks
///   3. the writable binds, so nothing can cover THEM either
///
/// This is strictly a reordering: the root is still read-only, the network is
/// still unshared, and the only writable paths are still the workspace and
/// (outside `read-only`) the scoped temp dir.
fn appendLinuxBwrapArgv(
    argv: *std.array_list.Managed([]const u8),
    allocator: std.mem.Allocator,
    bwrap_path: []const u8,
    resolved_cwd: []const u8,
    sandbox_profile: []const u8,
    temp_dir: ?[]const u8,
    extra_dirs: []const []const u8,
    command: []const u8,
    kind: PlanKind,
    policy: sandbox_settings.Policy,
) !void {
    try appendOwnedArg(argv, allocator, bwrap_path);
    // Only a FOREGROUND command dies with zcode. A backgrounded one is meant
    // to outlive the tool call that started it -- see `PlanKind` -- and bwrap
    // SIGKILLing it on zcode's exit made the same tool call finish on macOS
    // and not on Linux. Every other confinement flag is unconditional.
    if (kind.diesWithParent()) try appendOwnedArg(argv, allocator, "--die-with-parent");
    try appendOwnedArg(argv, allocator, "--new-session");
    // Namespace flags are position-independent: bwrap parses the whole argv,
    // then unshares, then builds the new root. Mount operations are not.
    try appendOwnedArg(argv, allocator, "--unshare-net");

    // (1) the host tree. MUST precede --proc/--dev and the writable binds --
    // see the contract above.
    //
    // `sandbox.filesystem.disabled` ("Skip filesystem isolation while keeping
    // network isolation. Sandboxed commands get unrestricted read and write
    // access to the host filesystem") binds it READ-WRITE instead, which is
    // the whole of what it takes here: `--unshare-net` above is unconditional,
    // so network isolation survives, and the operator's own
    // `sandbox.filesystem` entries are skipped below. Not the same thing as
    // `excludedCommands`, which skips bwrap entirely and takes the network
    // namespace with it. `--sandbox read-only` still wins, for the same
    // reason it outranks an `allowWrite` entry: it is the user's own
    // command-line choice, not a settings file's. And an admin lock on the
    // `sandbox` key refuses the key outright -- `filesystemDisabled()`, not
    // the raw field.
    const filesystem_disabled = policy.filesystemDisabled();
    const open_filesystem = filesystem_disabled and
        !std.mem.eql(u8, sandbox_profile, "read-only");
    try appendOwnedArg(argv, allocator, if (open_filesystem) "--bind" else "--ro-bind");
    try appendOwnedArg(argv, allocator, "/");
    try appendOwnedArg(argv, allocator, "/");

    // (2) fresh procfs and devtmpfs, now safe from being covered.
    try appendOwnedArg(argv, allocator, "--proc");
    try appendOwnedArg(argv, allocator, "/proc");
    try appendOwnedArg(argv, allocator, "--dev");
    try appendOwnedArg(argv, allocator, "/dev");

    // (3) the workspace, last, so the read-only root cannot cover it.
    if (std.mem.eql(u8, sandbox_profile, "read-only")) {
        try appendOwnedArg(argv, allocator, "--ro-bind");
        try appendOwnedArg(argv, allocator, resolved_cwd);
        try appendOwnedArg(argv, allocator, resolved_cwd);
    } else {
        try appendOwnedArg(argv, allocator, "--bind");
        try appendOwnedArg(argv, allocator, resolved_cwd);
        try appendOwnedArg(argv, allocator, resolved_cwd);
        if (temp_dir) |dir| {
            try appendOwnedArg(argv, allocator, "--bind");
            try appendOwnedArg(argv, allocator, dir);
            try appendOwnedArg(argv, allocator, dir);
        }
        // (3b) the session's `--add-dir` / `permissions.additionalDirectories`
        // roots, which the write table lists beside the workspace and the
        // temp directory. `--bind-try` and not `--bind`: a bare `--bind` on a
        // path that has gone away makes bwrap refuse to START, which would
        // turn one stale added directory into "Bash does not work in this
        // session" -- the same reason the `sandbox.filesystem` entries below
        // use the `-try` variants.
        //
        // `read-only` grants none of these: the root is already ro-bound, so
        // an added directory is readable there without a bind, and the one
        // thing that profile promises is that nothing is written anywhere.
        for (extra_dirs) |dir| {
            var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
            const granted = sandbox_mod.sandboxGrantPath(dir, &resolve_buf) orelse continue;
            try appendOwnedArg(argv, allocator, "--bind-try");
            try appendOwnedArg(argv, allocator, granted);
            try appendOwnedArg(argv, allocator, granted);
        }

        // (3c) the directories that must not be renamed or removed -- every
        // root, every directory between one root and another inside it, and
        // the `.git` / `.claude` that hold protected members -- each bound
        // onto itself, read-write, so it is a mount point and `rename(2)` /
        // `rmdir(2)` refuse it with EBUSY. Without it `mv .git _g` took the
        // `.git/config` mount away with the directory and left the name free
        // for a fresh `.git`. BEFORE (4) and (5), whose narrower mounts
        // inside these directories must not be covered by them; skipped
        // under `filesystem.disabled`, the documented off switch for (5).
        if (!filesystem_disabled) try appendLinuxPinnedDirs(argv, allocator, resolved_cwd, extra_dirs);
    }

    // (4) the operator's `sandbox.filesystem` policy, last of all, so it
    // covers every bind above it -- including the workspace, which is what a
    // `denyWrite` "inside a directory that is otherwise writable" needs.
    //
    // Under `filesystem.disabled` the `sandbox.filesystem` entries are
    // skipped -- the key's job is to make them stop applying, and a `--tmpfs`
    // for a `denyRead` emitted after the binds above would cover the path
    // whatever (1) did. The `credentials.files` denies are NOT skipped: they
    // are a restricting key honoured from every scope, and they are still
    // emitted here, after the read-write root bind, so the covered credential
    // stays covered.
    try appendLinuxFilesystemPolicy(
        argv,
        allocator,
        sandbox_profile,
        policy,
        if (filesystem_disabled) .credentials_only else .all,
    );

    // (5) the sandbox's PROTECTED PATHS, after (4) and therefore after every
    // configured `allowWrite`: "If you add an `allowWrite` entry or an `Edit`
    // allow rule that covers one of these paths, the protection still
    // applies." A protected path is often NARROWER than the allow it has to
    // beat (`<workdir>/.claude/settings.json` inside an
    // `allowWrite: ["<workdir>"]`), so position and not breadth is what
    // decides it -- which is why these are a separate pass rather than more
    // entries in the sorted list (4) walks.
    //
    // Computed from THIS call's `resolved_cwd` and `extra_dirs` and not only
    // from the session policy, because those are the roots (2) and (3b) just
    // bound writable and the policy's own list is a launch-time snapshot --
    // see `protectedWritePathsForCall`.
    //
    // Skipped under `filesystem.disabled`, which is the documented off
    // switch: "To turn the protection off, set `filesystem.disabled`, which
    // also turns off the rest of filesystem isolation."
    if (!filesystem_disabled) {
        try appendLinuxProtectedPaths(argv, allocator, policy, resolved_cwd, extra_dirs);
    }

    try appendOwnedArg(argv, allocator, "--chdir");
    try appendOwnedArg(argv, allocator, resolved_cwd);
    try appendOwnedArg(argv, allocator, "--");
    try appendOwnedArg(argv, allocator, "/bin/sh");
    try appendOwnedArg(argv, allocator, "-c");
    try appendOwnedArg(argv, allocator, command);
}

/// Which `Policy.filesystem` entries a backend is emitting on this pass.
///
/// The list holds two provenances that are enforced identically but live for
/// different lengths of time: `sandbox.filesystem` entries, which
/// `filesystem.disabled` makes stop applying, and the `credentials.files`
/// denies, which it does not. `credentials.*` is a RESTRICTING key honoured
/// from every settings scope, so a managed `credentials.files` deny on
/// `~/.aws/credentials` must survive a `filesystem.disabled: true` in a
/// project file -- dropping it with the rest would turn a key documented as
/// "skip filesystem isolation" into "and also hand over the credentials the
/// admin named".
const EntrySelection = enum {
    all,
    credentials_only,

    fn covers(self: EntrySelection, entry: sandbox_settings.FsEntry) bool {
        return switch (self) {
            .all => true,
            .credentials_only => entry.is_credential,
        };
    }
};

/// Express the `sandbox.filesystem` policy as bwrap mount operations.
///
/// bwrap has no deny primitive, so each entry becomes the mount that produces
/// the documented effect, in the same broadest-first order the Seatbelt
/// profile uses (mount operations "are applied in the order they are given as
/// arguments", and a later one covers an earlier one whose target it
/// contains):
///
///   * `denyRead`  -> `--tmpfs`: an empty filesystem covers the path, so a
///     command sees nothing there. The one behavioural difference from macOS:
///     a write inside a denied-read region lands in that throwaway tmpfs
///     instead of being refused. Nothing escapes the sandbox either way.
///     EXCEPT when the path is a regular FILE: `mount -t tmpfs` needs a
///     directory target, so `--tmpfs /path/to/token.txt` makes bwrap exit
///     with `Can't mount tmpfs on ...: Not a directory` before anything runs
///     -- which `sandboxStartupFailure` then reports as a host kernel
///     problem. That is how a `sandbox.credentials.files` deny entry, whose
///     targets are files by definition (`~/.aws/credentials`, `~/.ssh/id_rsa`),
///     took out EVERY Bash call in the session on Linux while the same entry
///     worked on macOS, where `(deny file-read* (subpath ...))` covers a file
///     and a directory alike. A file target is covered with
///     `--ro-bind-try /dev/null <path>` instead: the node is still there, the
///     secret is not (a read yields zero bytes), and the read-only bind means
///     the deny cannot accidentally make the credential WRITABLE either.
///   * `allowRead` -> `--ro-bind-try`: re-binds the real contents on top of a
///     covering tmpfs, which is how a narrower allow re-opens part of a denied
///     region. Inside the workspace it also makes that subpath read-only,
///     because bwrap cannot grant read without choosing a write mode.
///   * `denyWrite` -> `--ro-bind-try`: the path stays readable and stops being
///     writable.
///   * `allowWrite` -> `--bind-try`: a writable bind.
///
/// The `-try` variants are deliberate: `--bind <missing>` makes bwrap refuse
/// to start, which would turn an entry for a path that does not exist yet into
/// a dead Bash tool rather than the documented no-op ("on Linux and WSL2, an
/// entry for a path that doesn't exist yet has no effect").
///
/// A WILDCARD entry has no bwrap primitive of its own, so it is translated
/// the way the Seatbelt side translates one: in the DENY direction only, and
/// never into something that GRANTS. The two halves:
///
///   * a deny whose wildcards name nothing but a SUBTREE
///     (`<dir>/**`, `<dir>/*`, `<dir>/**/*`) takes the same mount the plain
///     path `<dir>` would take, which is exactly what the pattern asks for;
///     `wildcardDenySubtree` is the predicate.
///   * every other shape -- a wildcard in a middle segment
///     (`/home/u/**/.env`), a partial segment (`/w/*.log`) -- is still
///     skipped with a warning, because the only bwrap mount that would cover
///     it is one over the pattern's literal prefix, and that denies paths the
///     operator did not name.
///
/// An ALLOW pattern stays unenforced in both backends: a pattern translated
/// imperfectly must never be the thing that opens access, and an `allowRead`
/// that re-opens nothing leaves the deny standing, which is the safe
/// failure. That asymmetry is what the documented lock needs -- a
/// repository's `allowRead: ["<workdir>/vault/**"]` cannot reopen a
/// `--settings` `denyRead` of the same subtree.
///
/// Skipping the rest is not a hole in the other direction: the entries that
/// CAN be expressed are all still applied, and a pattern entry grants
/// nothing.
fn appendLinuxFilesystemPolicy(
    argv: *std.array_list.Managed([]const u8),
    allocator: std.mem.Allocator,
    sandbox_profile: []const u8,
    policy: sandbox_settings.Policy,
    selection: EntrySelection,
) !void {
    const read_only = std.mem.eql(u8, sandbox_profile, "read-only");
    for (policy.filesystem) |entry| {
        if (!selection.covers(entry)) continue;
        // The path this entry's mount is applied to. A plain entry uses its
        // own path; a deny pattern that names a subtree uses that subtree.
        var target = entry.path;
        if (entry.is_pattern) {
            const subtree = if (entry.isDeny()) wildcardDenySubtree(entry.path) else null;
            if (subtree) |dir| {
                target = dir;
            } else {
                warnUnsupportedPatternEntry(entry.path);
                continue;
            }
        }
        // Same narrowing as the Seatbelt side: `allowWrite` is the one key
        // that widens the sandbox, and it may not undo `--sandbox read-only`.
        if (entry.kind == .allow_write and read_only) continue;
        switch (entry.kind) {
            .deny_read => {
                if (denyReadTargetIsRegularFile(target)) {
                    // A file cannot carry a tmpfs; cover it with an empty,
                    // read-only node instead. See the contract above.
                    try appendOwnedArg(argv, allocator, "--ro-bind-try");
                    try appendOwnedArg(argv, allocator, "/dev/null");
                    try appendOwnedArg(argv, allocator, target);
                } else {
                    try appendOwnedArg(argv, allocator, "--tmpfs");
                    try appendOwnedArg(argv, allocator, target);
                }
            },
            .allow_read, .deny_write => {
                try appendOwnedArg(argv, allocator, "--ro-bind-try");
                try appendOwnedArg(argv, allocator, target);
                try appendOwnedArg(argv, allocator, target);
            },
            .allow_write => {
                try appendOwnedArg(argv, allocator, "--bind-try");
                try appendOwnedArg(argv, allocator, target);
                try appendOwnedArg(argv, allocator, target);
            },
        }
    }
}

/// The directory subtree a DENY pattern names, or null when the pattern names
/// anything less than a whole subtree.
///
/// bwrap mounts a path, not a glob, so the only patterns it can express
/// exactly are the ones whose wildcards say "and everything under here":
/// every segment after the pattern's literal prefix has to be a bare `*` or
/// `**`. `/w/vault/**` is `/w/vault`; so are `/w/vault/*` and
/// `/w/vault/**/*`.
///
/// Everything else returns null and keeps the warning, deliberately:
///
///   * `/home/u/**/.env` -- the wildcard is in a MIDDLE segment, so the only
///     mount that covers every match is one over `/home/u`, which denies the
///     whole home directory. Over-denying is the fail-closed direction, but
///     it refuses paths the operator never named, and silently turning one
///     named file into a home directory nobody can read is not a translation
///     of the entry, it is a different entry.
///   * `/w/*.log` -- a PARTIAL segment, same reasoning: `/w` is broader than
///     what was asked.
///
/// A `*`-only last segment (`<dir>/*`) does not, strictly, ask for `<dir>`'s
/// own directory listing to be denied, and mounting the subtree denies that
/// too. That is the one over-reach kept, because it is a single directory's
/// entries and it is the fail-closed direction: a `*` deny whose children are
/// all covered leaves nothing to list anyway.
///
/// Callers must only pass DENY entries. For an allow, re-binding the literal
/// prefix would GRANT every sibling the pattern excluded, which is the one
/// direction a lossy translation may never take.
fn wildcardDenySubtree(pattern: []const u8) ?[]const u8 {
    // A relative pattern has no stable mount target: bwrap resolves a mount
    // path against the HOST root, not the child's `--chdir`, so `vault/**`
    // would deny whatever `vault` happens to be next to the zcode process.
    if (pattern.len == 0 or pattern[0] != '/') return null;
    const first = std.mem.indexOfAny(u8, pattern, "*?") orelse return null;
    // The literal prefix is everything before the separator that introduces
    // the first wildcard segment. An absolute path is required: a relative
    // pattern has no stable mount target.
    const cut = std.mem.lastIndexOfScalar(u8, pattern[0..first], '/') orelse return null;
    if (cut == 0) return null; // `/**` -- the whole filesystem, never implicit.
    const prefix = pattern[0..cut];
    if (std.mem.indexOfAny(u8, prefix, "*?") != null) return null;

    // Every remaining segment must be a bare `*` or `**`. A trailing
    // separator is ignored, so `<dir>/**/` reads the same as `<dir>/**`.
    var rest = pattern[cut + 1 ..];
    while (rest.len > 0 and rest[rest.len - 1] == '/') rest = rest[0 .. rest.len - 1];
    if (rest.len == 0) return null;
    var it = std.mem.splitScalar(u8, rest, '/');
    while (it.next()) |segment| {
        if (!std.mem.eql(u8, segment, "*") and !std.mem.eql(u8, segment, "**")) return null;
    }
    return prefix;
}

/// Express the sandbox's protected paths as bwrap mount operations.
///
/// `--ro-bind-try <p> <p>`, the same mount a `denyWrite` entry takes: the path
/// stays readable and stops being writable. `-try` rather than `--ro-bind` for
/// the reason the whole policy uses the `-try` variants -- a plain `--ro-bind`
/// on a path that is not there makes bwrap refuse to START, and the protected
/// list is mostly paths that do NOT exist in a given workspace
/// (`<workdir>/.idea`, `<workdir>/HEAD`), so a plain bind would turn the
/// protection into "Bash does not work in this session".
///
/// That is also the documented behavioural difference between the backends.
/// bwrap has no deny primitive, so a bind of a missing path is a silent no-op
/// and a sandboxed command can still CREATE the file -- which sandboxing.md
/// states for the bare-repository group: "On Linux and WSL2, a sandboxed
/// command can create one where none exists." Seatbelt denies by path pattern
/// and has no such gap. Verified by CI on Linux; this machine has no bwrap.
fn appendLinuxProtectedPaths(
    argv: *std.array_list.Managed([]const u8),
    allocator: std.mem.Allocator,
    policy: sandbox_settings.Policy,
    resolved_cwd: []const u8,
    extra_dirs: []const []const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const list = try protectedWritePathsForCall(
        arena_state.allocator(),
        policy,
        resolved_cwd,
        resolved_cwd,
        extra_dirs,
    );
    for (list) |path| {
        try appendOwnedArg(argv, allocator, "--ro-bind-try");
        try appendOwnedArg(argv, allocator, path);
        try appendOwnedArg(argv, allocator, path);
    }
}

/// Step (3c) of `appendLinuxBwrapArgv`: bind each directory
/// `sandbox_protected.collectPinnedDirs` names onto itself.
///
/// `--bind-try`, so a directory that went away between the stat and the exec
/// costs nothing. The roots handed over are the resolved spellings, the same
/// ones step (3) bound, because a bind's target is resolved against the new
/// root and must name the directory step (3) made writable.
fn appendLinuxPinnedDirs(
    argv: *std.array_list.Managed([]const u8),
    allocator: std.mem.Allocator,
    resolved_cwd: []const u8,
    extra_dirs: []const []const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.append(arena, resolved_cwd);
    for (extra_dirs) |dir| {
        var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
        const granted = sandbox_mod.sandboxGrantPath(dir, &resolve_buf) orelse continue;
        try roots.append(arena, try arena.dupe(u8, granted));
    }
    for (try sandbox_protected.collectPinnedDirs(arena, roots.items)) |path| {
        try appendOwnedArg(argv, allocator, "--bind-try");
        try appendOwnedArg(argv, allocator, path);
        try appendOwnedArg(argv, allocator, path);
    }
}

/// Every protected path THIS command's backend has to deny: the session's
/// `Policy.protected_write_paths` plus the groups anchored on the roots this
/// invocation is actually granting write access to.
///
/// WHY IT IS NOT JUST THE POLICY FIELD. That field is collected once, by
/// `sandbox_settings.load`, from the LAUNCH working directory. The roots a
/// command is granted are not that set:
///
///   * `EnterWorktree` moves the session (`agent_runtime
///     .syncSessionWorktreeCwd` repoints `shell_cwd` and declares the
///     worktree a session working directory), so the worktree arrives here as
///     `cwd` and is bound writable -- with its own `.claude/settings.json`,
///     `.claude/hooks`, `.claude/agents`, `.claude/commands`, `.mcp.json` and
///     `.git/config` absent from the launch snapshot. That is the published
///     escape verbatim: "a command that could edit those files could grant
///     itself permissions, or add a hook or MCP server that Claude Code runs
///     outside the sandbox" -- a `bypassPermissions` session drops a hook in
///     the worktree and the next session launched there runs it.
///   * every `--add-dir` / `permissions.additionalDirectories` root is bound
///     writable too (`appendLinuxBwrapArgv`'s step (3b) above, and
///     `buildMacosProfile`'s own loop), and nothing narrowed it afterwards.
///
/// The policy field is kept as a FLOOR rather than replaced: it carries the
/// config homes, which no root implies, and dropping it in favour of the
/// per-call roots would be the one direction that can lose a deny.
///
/// `temp_dir` is deliberately not a root here. It is granted write like the
/// others, but it is a scratch directory this process created for one
/// command; nothing discovers configuration or hooks in it, so there is no
/// surface in it to protect.
fn protectedWritePathsForCall(
    arena: std.mem.Allocator,
    policy: sandbox_settings.Policy,
    original_cwd: []const u8,
    resolved_cwd: []const u8,
    extra_dirs: []const []const u8,
) ![]const []const u8 {
    // The raw `--add-dir` spelling, not the `sandboxGrantPath` one:
    // `collectRoots` resolves each root itself and emits BOTH spellings, and
    // an added directory that no longer resolves still gets its denies --
    // which costs nothing (a deny on a path the grant loop skipped is a
    // no-op) and is the fail-closed direction.
    const roots = try writableRootsForCall(arena, original_cwd, resolved_cwd, extra_dirs);

    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (policy.protected_write_paths) |path| {
        if ((try seen.getOrPut(arena, path)).found_existing) continue;
        try out.append(arena, path);
    }
    for (try sandbox_protected.collectRoots(arena, roots, .workspace_only)) |path| {
        if ((try seen.getOrPut(arena, path)).found_existing) continue;
        try out.append(arena, path);
    }
    return out.toOwnedSlice(arena);
}

/// Does `path` name something that exists and is NOT a directory?
///
/// Only that case takes the `--ro-bind-try /dev/null` arm of a `denyRead`;
/// everything else (a directory, a path that does not exist, a stat that
/// fails) keeps `--tmpfs`, which is the behaviour every green scenario and
/// unit test already pins. Both misclassifications fail CLOSED rather than
/// open: a tmpfs aimed at a file and a `/dev/null` bind aimed at a directory
/// each make bwrap refuse to start, so a path that changes shape between this
/// check and the exec denies the whole command instead of leaking the target.
///
/// `statFile` follows symlinks, which is what we want: a symlink to a
/// credential file is a file, and covering the link itself with an empty node
/// is exactly as effective.
fn denyReadTargetIsRegularFile(path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(rt.io, path, .{}) catch return false;
    return st.kind != .directory;
}

var warned_unsupported_pattern: bool = false;

fn warnUnsupportedPatternEntry(path: []const u8) void {
    if (warned_unsupported_pattern) return;
    warned_unsupported_pattern = true;
    std.log.warn(
        "sandbox.filesystem entry '{s}' uses a wildcard, which this sandbox backend cannot express; " ++
            "it is not enforced. Name the paths without a wildcard to have them enforced here.",
        .{path},
    );
}

fn buildMacosProfile(
    allocator: std.mem.Allocator,
    original_cwd: []const u8,
    resolved_cwd: []const u8,
    sandbox_profile: []const u8,
    temp_dir: ?[]const u8,
    extra_dirs: []const []const u8,
    policy: sandbox_settings.Policy,
) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    // macOS sandbox profile. Default-deny everything, then explicitly
    // allow:
    //   - process fork/exec/signal
    //   - reading from the standard system directories that every
    //     shell/binary needs (PATH lookups, dyld cache, libc, ...)
    //   - reading from the workspace cwd (and an optional temp dir)
    //   - writing to the workspace and temp dir when not in read-only
    //
    // Previous bug: the profile imported `system.sb` and then applied
    // `(deny default)`, which OVERRIDES the imports. Standard commands
    // like sleep/curl/lsof failed with "command not found" because
    // /bin and /usr/bin weren't readable, and `sh` itself threw
    // "Error opening /private/var/select/sh: Operation not permitted"
    // because macOS resolves /bin/sh through that symlink on newer
    // versions.
    //
    // Fix: drop the system.sb import (unreliable + redundant given
    // the explicit allows below) and enumerate the system paths we
    // actually need. This is the standard sandbox-exec pattern used
    // by Homebrew, rabbitmq, nix, and other tools that want a
    // workspace-only write jail.
    try out.writer().writeAll(
        "(version 1)\n" ++
            "(deny default)\n" ++
            // Process lifecycle: the shell must fork/exec binaries
            // and signal itself for job control.
            "(allow process-fork)\n" ++
            "(allow process-exec)\n" ++
            "(allow signal (target self))\n" ++
            // Sysctl reads for things like `uname -s`, hostname, CPU count,
            // and what SIP looks up to resolve mach-o loading.
            "(allow sysctl-read)\n" ++
            // Mach services: dyld_shared_cache lookups go through
            // com.apple.system.opendirectoryd, and libSystem calls
            // into a few other services. Without mach-lookup every
            // dylib load fails.
            "(allow mach-lookup)\n" ++
            // System-wide file reads. These are the directories that
            // EVERY shell command needs to load libraries, find the
            // binary via PATH, resolve /bin/sh -> /private/var/select/sh,
            // and read localedata/timezone/etc.
            "(allow file-read*\n" ++
            "  (subpath \"/System\")\n" ++
            "  (subpath \"/Library\")\n" ++
            "  (subpath \"/usr\")\n" ++
            "  (subpath \"/bin\")\n" ++
            "  (subpath \"/sbin\")\n" ++
            "  (subpath \"/opt/homebrew\")\n" ++
            "  (subpath \"/opt/local\")\n" ++
            // `/private/var/select` is how macOS resolves /bin/sh and
            // friends on newer releases -- without this, sh itself
            // errors out with 'Operation not permitted' before the
            // command can even run.
            "  (subpath \"/private/var/select\")\n" ++
            // `/private/var/db/dyld` is the dyld shared cache root.
            "  (subpath \"/private/var/db/dyld\")\n" ++
            // `/private/var/db/mds` is the Spotlight metadata store
            // which some tools (mdfind, mdutil) need to read.
            "  (subpath \"/private/var/db/mds\")\n" ++
            // /private/etc is where /etc resolves on macOS.
            "  (subpath \"/private/etc\")\n" ++
            // /private/var/folders is the per-user $TMPDIR root --
            // many tools use $TMPDIR before the explicit workspace
            // temp_dir we allow below.
            "  (subpath \"/private/var/folders\")\n" ++
            // /private/tmp is the macOS canonical /tmp.
            "  (subpath \"/private/tmp\")\n" ++
            "  (literal \"/etc\")\n" ++
            "  (literal \"/tmp\")\n" ++
            "  (literal \"/var\")\n" ++
            "  (literal \"/\")\n" ++
            ")\n" ++
            // Allow stat on every path so a readdir can list entries
            // even when the detail reads fall outside the allowed
            // subpaths. Without this, `ls /` errors out on every
            // subdirectory it can't read-stat.
            "(allow file-read-metadata)\n" ++
            // Device reads for things like /dev/null, /dev/urandom,
            // /dev/tty. Many commands write errors to /dev/null which
            // requires an open, not just a read.
            "(allow file-read* (literal \"/dev/null\"))\n" ++
            "(allow file-read* (literal \"/dev/urandom\"))\n" ++
            "(allow file-read* (literal \"/dev/random\"))\n" ++
            "(allow file-read* (literal \"/dev/zero\"))\n" ++
            "(allow file-read* (literal \"/dev/tty\"))\n" ++
            // The standard-stream aliases and the fd directory they point
            // at. `/dev/stdout` and `/dev/stderr` are symlinks to `fd/1`
            // and `fd/2`, so the subpath rule is what actually grants them
            // -- the literals are there so a profile reader can see the
            // intent, and so a platform that makes them real nodes is
            // covered too.
            //
            // These exist for cross-platform PARITY with the Linux backend.
            // bwrap's `--dev` populates the child /dev from a fixed list
            // (bubblewrap.c: `devnodes[] = { "null", "zero", "full",
            // "random", "urandom", "tty" }`) plus symlinks `stdin`/
            // `stdout`/`stderr` -> /proc/self/fd/N and `fd` ->
            // /proc/self/fd, all writable. Seatbelt allowed writes to
            // /dev/null and /dev/tty only, so `echo x >/dev/stdout`,
            // `>/dev/fd/1` and `>/dev/zero` were "Operation not permitted"
            // on macOS and fine on Linux: the same command, two verdicts,
            // decided by host OS rather than by policy.
            //
            // None of these is a new capability. /dev/zero discards writes,
            // and /dev/stdout, /dev/stderr and /dev/fd/N only re-open file
            // descriptors the process already holds -- a command that can
            // `echo x` can already write to its own stdout.
            //
            // /dev/full is deliberately absent: it does not exist on macOS,
            // so there is nothing to allow.
            //
            // One asymmetry is deliberate and stays: /dev/random and
            // /dev/urandom are readable but NOT writable here, while
            // bwrap's devtmpfs binds them read-write. Writing them reseeds
            // the HOST entropy pool, which is a side effect outside the
            // workspace and not something any command needs; closing the
            // parity gap in the permissive direction is not worth it.
            "(allow file-read* (literal \"/dev/stdin\"))\n" ++
            "(allow file-read* (literal \"/dev/stdout\"))\n" ++
            "(allow file-read* (literal \"/dev/stderr\"))\n" ++
            "(allow file-read* (subpath \"/dev/fd\"))\n" ++
            "(allow file-write-data (literal \"/dev/null\"))\n" ++
            "(allow file-write-data (literal \"/dev/tty\"))\n" ++
            "(allow file-write-data (literal \"/dev/zero\"))\n" ++
            "(allow file-write-data (literal \"/dev/stdout\"))\n" ++
            "(allow file-write-data (literal \"/dev/stderr\"))\n" ++
            "(allow file-write-data (subpath \"/dev/fd\"))\n",
    );

    try appendReadAccess(&out, allocator, original_cwd);
    if (!std.mem.eql(u8, resolved_cwd, original_cwd)) {
        try appendReadAccess(&out, allocator, resolved_cwd);
    }
    if (temp_dir) |dir| {
        try appendReadAccess(&out, allocator, dir);
    }
    // The session's `--add-dir` / `permissions.additionalDirectories` roots.
    // Docs, filesystem isolation: a sandboxed command's writes reach "the
    // current working directory and its subdirectories, any directories
    // you've added with `--add-dir`, `/add-dir`, or
    // `permissions.additionalDirectories`, plus the per-user temp
    // directory". Reads go in every profile; writes follow the same
    // `read-only` exclusion the workspace does.
    for (extra_dirs) |dir| {
        var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
        const granted = sandbox_mod.sandboxGrantPath(dir, &resolve_buf) orelse continue;
        try appendReadAccess(&out, allocator, granted);
    }

    if (!std.mem.eql(u8, sandbox_profile, "read-only")) {
        try appendWriteAccess(&out, allocator, original_cwd);
        if (!std.mem.eql(u8, resolved_cwd, original_cwd)) {
            try appendWriteAccess(&out, allocator, resolved_cwd);
        }
        if (temp_dir) |dir| {
            try appendWriteAccess(&out, allocator, dir);
        }
        for (extra_dirs) |dir| {
            var resolve_buf: [std.fs.max_path_bytes]u8 = undefined;
            const granted = sandbox_mod.sandboxGrantPath(dir, &resolve_buf) orelse continue;
            try appendWriteAccess(&out, allocator, granted);
        }
    }

    // `sandbox.filesystem.disabled`: "Skip filesystem isolation while keeping
    // network isolation. Sandboxed commands get unrestricted read and write
    // access to the host filesystem."
    //
    // So: open the filesystem and emit no `sandbox.filesystem` entry -- the
    // key's whole job is to make the rest of `sandbox.filesystem` stop
    // applying, and an emitted `denyRead` would outrank the grant below it
    // and do the opposite. The network stays shut because `(deny default)`
    // above never allowed it and nothing here does either, which is the half
    // of the sentence that distinguishes this from `excludedCommands` -- that
    // one leaves the sandbox altogether (`buildDirectPlan`), network included.
    //
    // Two exceptions, both of them cases where something outranks a settings
    // file:
    //
    //   * `read-only` -- the same bargain `allowWrite` strikes below in
    //     `appendFilesystemPolicy`: `--sandbox read-only` is the user's own
    //     command-line "nothing may be written", and a settings file does not
    //     undo it. Reads are unrestricted either way.
    //   * the `credentials.files` denies, which are a RESTRICTING key honoured
    //     from every scope and so survive this grant. They are written AFTER
    //     the blanket allow on purpose: SBPL is last-rule-wins for
    //     overlapping filters, so the order is what makes the deny outrank it.
    //
    // An admin lock on the `sandbox` key refuses the key outright, which is
    // why this reads `filesystemDisabled()` and not the raw field.
    if (policy.filesystemDisabled()) {
        try out.writer().writeAll("(allow file-read*)\n");
        if (!std.mem.eql(u8, sandbox_profile, "read-only")) {
            try out.writer().writeAll("(allow file-write*)\n");
        }
        try appendFilesystemPolicy(&out, allocator, sandbox_profile, policy, .credentials_only);
        return out.toOwnedSlice();
    }

    // LAST, so every operator deny outranks the grants above it and a narrower
    // operator allow outranks a broader operator deny.
    try appendFilesystemPolicy(&out, allocator, sandbox_profile, policy, .all);

    // And after even that: the sandbox's PROTECTED PATHS. SBPL is
    // last-rule-wins for overlapping filters, so the only thing that makes
    // "If you add an `allowWrite` entry or an `Edit` allow rule that covers
    // one of these paths, the protection still applies" true is being written
    // after the operator's own grants -- a protected path is usually NARROWER
    // than the allow it has to beat, so it cannot win on breadth.
    //
    // Not reached under `filesystem.disabled`: that branch returned above, and
    // it is the documented off switch for this list too.
    //
    // Computed from THIS call's `original_cwd`/`resolved_cwd` and
    // `extra_dirs` and not only from the session policy, because those are
    // the roots the grants above just opened and the policy's own list is a
    // launch-time snapshot -- see `protectedWritePathsForCall`.
    try appendProtectedPaths(&out, allocator, policy, original_cwd, resolved_cwd, extra_dirs);

    return out.toOwnedSlice();
}

/// Append the sandbox's protected paths to a Seatbelt profile as write denies.
///
/// `(deny file-write* (subpath "p") (literal "p"))`, the same pair of filters
/// a `denyWrite` entry gets: `subpath` covers a protected DIRECTORY and
/// everything under it (`.claude/hooks`, `.git/hooks`, `.vscode`), `literal`
/// covers a protected FILE, which `subpath` on its own does not match.
///
/// Unlike `appendFilesystemPolicy` there is no `allow` direction and no
/// `read-only` special case: every entry here is a write deny, a deny only
/// ever narrows, and `read-only` already refuses every write.
fn appendProtectedPaths(
    out: *std_io.StringBuilder,
    allocator: std.mem.Allocator,
    policy: sandbox_settings.Policy,
    original_cwd: []const u8,
    resolved_cwd: []const u8,
    extra_dirs: []const []const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const list = try protectedWritePathsForCall(
        arena_state.allocator(),
        policy,
        original_cwd,
        resolved_cwd,
        extra_dirs,
    );
    for (list) |path| {
        const escaped = try sbplQuote(allocator, path);
        defer allocator.free(escaped);
        try out.writer().print(
            "(deny file-write* (subpath \"{s}\") (literal \"{s}\"))\n",
            .{ escaped, escaped },
        );
    }

    // The directories that HOLD protected members. A deny by path is beaten
    // by renaming the directory above it away and back with new contents
    // (`mv .git _g; ...; mv _g .git`), so the node's own name may not be
    // created -- by `mkdir`, a rename, a symlink or a hard link -- nor a
    // worktree's `.git` file rewritten. `literal`, not `subpath`, which leaves
    // everything inside writable. See `sandbox_protected.collectContainers`.
    const roots = try writableRootsForCall(arena_state.allocator(), original_cwd, resolved_cwd, extra_dirs);
    for (try sandbox_protected.collectContainers(arena_state.allocator(), roots)) |path| {
        const escaped = try sbplQuote(allocator, path);
        defer allocator.free(escaped);
        try out.writer().print("(deny file-write-create file-write-data (literal \"{s}\"))\n", .{escaped});
    }
    // And the ones that may be written inside but not renamed away or
    // removed -- every root and directory above one, `.git`, and a `.claude`
    // holding a protected member: `file-write-unlink` is what a rename checks
    // on its source. See `sandbox_protected.collectUnremovable`.
    for (try sandbox_protected.collectUnremovable(arena_state.allocator(), roots)) |path| {
        const escaped = try sbplQuote(allocator, path);
        defer allocator.free(escaped);
        try out.writer().print("(deny file-write-unlink (literal \"{s}\"))\n", .{escaped});
    }
}

/// The roots `protectedWritePathsForCall` anchors its groups on, in the same
/// spellings.
fn writableRootsForCall(
    arena: std.mem.Allocator,
    original_cwd: []const u8,
    resolved_cwd: []const u8,
    extra_dirs: []const []const u8,
) ![]const []const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.append(arena, original_cwd);
    if (!std.mem.eql(u8, resolved_cwd, original_cwd)) try roots.append(arena, resolved_cwd);
    try roots.appendSlice(arena, extra_dirs);
    return roots.items;
}

/// Append the `sandbox.filesystem` policy to a Seatbelt profile.
///
/// The entries arrive BROADEST FIRST (`sandbox_settings.load` sorts them), and
/// the whole correctness argument is that SBPL is last-rule-wins for
/// overlapping filters: emitting a wide `denyRead` and then a narrow
/// `allowRead` inside it re-opens exactly that subpath, and emitting a wide
/// `allowRead` and then a narrow `denyRead` keeps the secret shut -- which are
/// the two directions the published overlap table specifies.
///
/// Appended AFTER the workspace's own read/write allows, so a `denyWrite`
/// inside the working directory ("including paths inside a directory that is
/// otherwise writable") actually bites.
fn appendFilesystemPolicy(
    out: *std_io.StringBuilder,
    allocator: std.mem.Allocator,
    sandbox_profile: []const u8,
    policy: sandbox_settings.Policy,
    selection: EntrySelection,
) !void {
    for (policy.filesystem) |entry| {
        if (!selection.covers(entry)) continue;
        // `allowWrite` is the one key in the family that WIDENS the sandbox,
        // and `read-only` is a user's explicit "nothing may be written"
        // choice made on the command line. A settings file must not undo it,
        // so the grant is dropped rather than emitted; every deny still
        // applies, because a deny only ever narrows.
        if (entry.kind == .allow_write and std.mem.eql(u8, sandbox_profile, "read-only")) continue;
        const verb = if (entry.isDeny()) "deny" else "allow";
        const op = if (entry.isRead()) "file-read*" else "file-write*";
        if (entry.is_pattern) {
            // A wildcard entry becomes an anchored SBPL regex. Only the DENY
            // direction is emitted: a pattern we translate imperfectly must
            // never be the thing that GRANTS access, and an `allowRead`
            // pattern that re-opens nothing leaves the deny standing, which
            // is the safe failure.
            if (!entry.isDeny()) continue;
            // `#"..."` is a regex LITERAL, so a `"` or a newline inside the
            // pattern would end it early and leave the profile unparseable --
            // which sandbox-exec refuses, taking every Bash call in the
            // session with it. A path like that is pathological; dropping the
            // one entry with a warning beats breaking the tool.
            if (std.mem.indexOfAny(u8, entry.path, "\"\n\r") != null) {
                warnUnsupportedPatternEntry(entry.path);
                continue;
            }
            const regex = try sbplPathRegex(allocator, entry.path);
            defer allocator.free(regex);
            try out.writer().print("({s} {s} (regex #\"{s}\"))\n", .{ verb, op, regex });
            continue;
        }
        const escaped = try sbplQuote(allocator, entry.path);
        defer allocator.free(escaped);
        try out.writer().print("({s} {s} (subpath \"{s}\") (literal \"{s}\"))\n", .{ verb, op, escaped, escaped });
    }
}

/// Translate one wildcard filesystem entry into an anchored SBPL regex.
///
/// `**` spans separators, `*` and `?` do not, every other byte is matched
/// literally, and the result also covers everything BELOW a match so a
/// pattern keeps the subpath semantics a plain path entry has.
fn sbplPathRegex(allocator: std.mem.Allocator, pattern: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    try out.writer().writeAll("^");
    var i: usize = 0;
    while (i < pattern.len) {
        const ch = pattern[i];
        if (ch == '*') {
            if (i + 1 < pattern.len and pattern[i + 1] == '*') {
                try out.writer().writeAll(".*");
                i += 2;
                // `/**/` must also match a single separator, so a trailing
                // separator after `**` is folded into the wildcard.
                if (i < pattern.len and pattern[i] == '/') i += 1;
                continue;
            }
            try out.writer().writeAll("[^/]*");
            i += 1;
            continue;
        }
        if (ch == '?') {
            try out.writer().writeAll("[^/]");
            i += 1;
            continue;
        }
        switch (ch) {
            '.', '^', '$', '+', '(', ')', '[', ']', '{', '}', '|', '\\' => {
                try out.append('\\');
                try out.append(ch);
            },
            else => try out.append(ch),
        }
        i += 1;
    }
    try out.writer().writeAll("(/.*)?$");
    return out.toOwnedSlice();
}

fn appendReadAccess(out: *std_io.StringBuilder, allocator: std.mem.Allocator, path: []const u8) !void {
    const escaped = try sbplQuote(allocator, path);
    defer allocator.free(escaped);

    try out.writer().print(
        "(allow file-read* (subpath \"{s}\"))\n",
        .{escaped},
    );
}

fn appendWriteAccess(out: *std_io.StringBuilder, allocator: std.mem.Allocator, path: []const u8) !void {
    const escaped = try sbplQuote(allocator, path);
    defer allocator.free(escaped);

    try out.writer().print(
        "(allow file-write* (subpath \"{s}\"))\n" ++
            "(allow file-write-create file-write-data (require-all (vnode-type DIRECTORY) (literal \"{s}\")))\n",
        .{ escaped, escaped },
    );
}

fn sbplQuote(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out = std_io.StringBuilder.init(allocator);
    defer out.deinit();

    for (text) |ch| {
        switch (ch) {
            '\\', '"' => {
                try out.append('\\');
                try out.append(ch);
            },
            else => try out.append(ch),
        }
    }

    return out.toOwnedSlice();
}

/// Build the environment handed to a sandbox-wrapped child shell.
///
/// `temp_dir` is null for the `read-only` profile, which has no writable
/// scratch directory: that profile gets the same environment, just without the
/// TMPDIR/HOME redirection.
///
/// `scrub_exception` is decided by the CALLER, never read from the environment
/// here -- see `sandboxHonoursScrubException` for which profile gets it and
/// why. It adds the documented `GITHUB_TOKEN` exception and nothing else.
///
/// `allowlist_only` is decided by `sandboxEnvIsAllowlisted`: true for the two
/// HARDENED profiles, which keep the old posture of an 18-name allowlist and
/// therefore no credential at all.
///
/// -------------------------------------------------------------------------
/// TWO POSTURES, AND WHICH PROFILE GETS WHICH. This is the one place a
/// credential can reach a sandboxed child, so the reasoning is the whole of
/// this comment.
///
/// `read-only` and `no-network` -- ALLOWLIST. `copyAllowlistedParentEnv`
/// copies 18 named variables plus the locale split-outs, and nothing else
/// reaches the child. These are the profiles an operator selects to hand an
/// untrusted command the narrowest environment zcode can build, so "no
/// credential at all, whatever any setting says" is the posture they are
/// chosen FOR. An earlier pass of this lane replaced the allowlist for every
/// profile, which silently gave both of them the developer's whole shell;
/// that is the regression this split exists to undo.
///
/// `workspace-write` -- PARENT ENVIRONMENT MINUS FOUR LAYERS. The allowlist
/// cannot be the posture of the DEFAULT profile, because under it NO
/// operator- or session-supplied variable reached a Bash child at all -- so
/// the two documented controls that exist precisely to decide which
/// credentials a sandboxed command may see had nothing to decide:
/// `sandbox.credentials.envVars` ("Claude Code removes the variable from the
/// environment of sandboxed commands", with "no built-in credential deny
/// list, so only the files and variables you list are restricted") and
/// `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` (which "leaves `GITHUB_TOKEN` in place
/// so that `gh` and scripts that call the GitHub API keep working" -- a
/// sentence that can only be true if the child has an environment to leave it
/// in). It also broke every proxy, version manager and activated toolchain,
/// for the same reason `buildScrubbedParentEnvMap`'s comment gives about the
/// unsandboxed path.
///
/// So under that one profile the child inherits the parent environment, and
/// four things are taken out of it, narrowest justification first:
///
///   1. `sandbox_env_floor_prefixes` / `sandbox_env_floor_names`: zcode's own
///      control surface and model-provider credentials, plus the dynamic
///      loader overrides. ALWAYS, with no setting and no exception that can
///      reach them. These are not "the user's secrets that a command might
///      want" -- they are the keys that authenticate zcode itself and the
///      variables that would let a parent shell inject a library into the
///      child.
///   2. `sandbox_named_credential_floor`: NAMED, well-known third-party
///      credential variables -- the GitHub/npm/PyPI tokens, the AWS and cloud
///      keys, the database and error-reporting URLs. Also always on. This
///      layer is what keeps the default posture a real one: the documented
///      "no built-in credential deny list" sentence describes a product that
///      is willing to hand a model-chosen command the developer's whole
///      shell, and `workspace-write` permits network, so under that sentence
///      alone a single command could read AND exfiltrate every credential on
///      the box. Failing closed on an enumerated list of names that are
///      credentials by definition costs no toolchain and no proxy, which is
///      the whole objection to the allowlist. The ONE documented exception
///      lands here and nowhere else: `GITHUB_TOKEN` survives when
///      `sandboxHonoursScrubException` granted it, which is `workspace-write`
///      plus the operator setting `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`.
///   3. the broad credential HEURISTIC (`envKeyLooksSensitive`: any name
///      containing `TOKEN`, `SECRET`, `AUTH`, ...), when the operator asked
///      for it with `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` -- the same predicate
///      and the same gating the unsandboxed path uses, so the variable means
///      one thing everywhere. Opt-in rather than always-on because it is a
///      GUESS from the shape of a name: it catches `BENCH_KEPT_TOKEN` and
///      `FOO_AUTH_MODE` as readily as a real secret, and an always-on guess
///      would leave `sandbox.credentials.envVars` with nothing observable to
///      remove, which is the hole layer 2 is enumerated to avoid.
///   4. every name `sandbox.credentials.envVars` withholds, which is the
///      documented way to protect a variable neither list knows about.
///      Applied LAST, under both postures, so a name the operator listed is
///      gone whatever else decided about it.
fn buildSandboxedEnvMap(
    allocator: std.mem.Allocator,
    temp_dir: ?[]const u8,
    scrub_exception: bool,
    allowlist_only: bool,
) !std.process.Environ.Map {
    var env_map = if (allowlist_only) blk: {
        // The hardened profiles. `Environ.Map.init` + allowlist, so the child
        // gets PATH/HOME/LANG and nothing that carries a credential. The
        // scrub pass over the result is belt-and-braces (no allowlisted name
        // matches the heuristic today) and runs with the exception OFF, which
        // is what stops `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` from being the
        // thing that puts a token into `read-only`.
        var map = std.process.Environ.Map.init(allocator);
        errdefer map.deinit();
        try copyAllowlistedParentEnv(&map);
        scrubSecretEnvVars(&map, false);
        break :blk map;
    } else blk: {
        var map = try env_mod.parentEnvMap(allocator);
        errdefer map.deinit();

        // (1) the floor: zcode's own credentials and the loader overrides.
        removeEnvFloorNames(&map);

        // (2) the named third-party credential floor, with the one documented
        // exception applied on top of it rather than as a hole in it.
        removeNamedCredentialEnvVars(&map, scrub_exception);

        // (3) the documented heuristic scrub, only when the operator asked
        // for it. `scrubSecretEnvVars` applies the `GITHUB_TOKEN` exception
        // itself, so the name survives exactly when
        // `sandboxHonoursScrubException` said it may.
        if (subprocessEnvScrubEnabled()) scrubSecretEnvVars(&map, scrub_exception);
        break :blk map;
    };
    errdefer env_map.deinit();

    // (4) the operator's own deny list, under either posture.
    applyCredentialEnvPolicy(&env_map);

    const dir = temp_dir orelse return env_map;

    const home_dir = try std.fs.path.join(allocator, &.{ dir, "home" });
    defer allocator.free(home_dir);
    std.Io.Dir.createDirAbsolute(rt.io, home_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    try env_map.put("TMPDIR", dir);
    try env_map.put("TMP", dir);
    try env_map.put("TEMP", dir);
    try env_map.put("HOME", home_dir);
    return env_map;
}

/// The names a sandboxed child NEVER inherits, whatever any setting says.
///
/// Not "the names that look like credentials" -- that is
/// `envKeyLooksSensitive`, which is the operator's opt-in heuristic. This is
/// the much narrower set whose exclusion needs no setting to justify it:
///
///   * `ZCODE_` is zcode's own control surface, including
///     `ZCODE_SESSION_KEY` (the session-encryption key) and
///     `ZCODE_ALLOW_UNISOLATED_SHELL` (a sandbox escape hatch). Handing those
///     to a command the model chose is not "the user's shell has secrets in
///     it"; it is giving the command zcode's own keys and switches.
///   * `LD_`, `DYLD_` and `PYTHONPATH` are dynamic-loader overrides. A parent
///     shell that exported one could force the sandboxed child to load an
///     attacker-supplied library, which is an integrity problem rather than a
///     confidentiality one, so no "the user wants their toolchain" argument
///     reaches it.
///
/// Every one of these was already withheld by the 18-name allowlist that
/// `workspace-write` no longer uses, so the floor is the part of that posture
/// with its own reason -- not a new restriction.
const sandbox_env_floor_prefixes = [_][]const u8{ "ZCODE_", "LD_", "DYLD_", "PYTHONPATH" };

/// The model-provider credentials zcode itself authenticates with
/// (`provider_cmds.providerEnv`), plus the Anthropic bearer-token spelling.
/// Named exactly rather than caught by prefix so an unrelated `OPENAI_BASE_URL`
/// or `GEMINI_MODEL` still reaches a command that needs it.
const sandbox_env_floor_names = [_][]const u8{
    "ANTHROPIC_API_KEY",    "ANTHROPIC_AUTH_TOKEN",
    "OPENAI_API_KEY",       "OPENAI_COMPAT_API_KEY",
    "DEEPSEEK_API_KEY",     "GEMINI_API_KEY",
    "GROQ_API_KEY",         "OPENROUTER_API_KEY",
    "AZURE_OPENAI_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN",
};

/// True when `name` is on the always-on floor. A pure function of the name
/// with no exception parameter, so no setting and no environment variable can
/// widen it.
fn sandboxEnvFloorBlocks(name: []const u8) bool {
    for (sandbox_env_floor_prefixes) |prefix| {
        if (name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) return true;
    }
    for (sandbox_env_floor_names) |blocked| {
        if (std.mem.eql(u8, name, blocked)) return true;
    }
    return false;
}

/// Remove every floor name from an already-built child environment.
fn removeEnvFloorNames(env_map: *std.process.Environ.Map) void {
    removeMatching(env_map, sandboxEnvFloorBlocks);
}

/// Well-known THIRD-PARTY credential variables a sandboxed child never
/// inherits either, unless the one documented exception spares the name.
///
/// Why an enumerated list and not the heuristic. `workspace-write` is the
/// default profile and it permits network, so a command the MODEL chose can
/// both read and exfiltrate anything in its environment. The documented "there
/// is no built-in credential deny list" sentence therefore cannot be the whole
/// default posture for zcode: it would mean `git clone` + one model-chosen
/// `curl` walks off with the developer's GitHub token, npm token, AWS keys and
/// `DATABASE_URL`. These names are credentials by definition -- there is no
/// build, test, proxy or version-manager story that needs them, which is the
/// entire objection to the 18-name allowlist and does not apply here.
///
/// Why not just run `envKeyLooksSensitive` unconditionally, which would cover
/// all of these and more: that predicate is a GUESS from the shape of a name
/// (`TOKEN`/`SECRET`/`AUTH` anywhere in it). Always-on it would also remove
/// every unrelated `*_TOKEN` and `*_AUTH_*` name an operator set deliberately,
/// and -- the reason it matters here -- it would leave
/// `sandbox.credentials.envVars` with nothing observable to remove, because
/// every name an operator is likely to deny is a name the guess already took.
/// So the guess stays opt-in behind `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` and the
/// names that need no guess are listed.
///
/// Exact names, never prefixes, so `AWS_REGION`, `AWS_PROFILE`,
/// `GITHUB_REPOSITORY` and `NPM_CONFIG_REGISTRY` still reach a command that
/// needs them.
const sandbox_named_credential_floor = [_][]const u8{
    // Source forges and package registries.
    "GITHUB_TOKEN",                   "GITHUB_PAT",
    "GH_TOKEN",                       "GH_ENTERPRISE_TOKEN",
    "GITLAB_TOKEN",                   "CI_JOB_TOKEN",
    "NPM_TOKEN",                      "NODE_AUTH_TOKEN",
    "PYPI_TOKEN",                     "TWINE_PASSWORD",
    "CARGO_REGISTRY_TOKEN",           "HF_TOKEN",
    // Cloud providers.
    "AWS_ACCESS_KEY_ID",              "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",              "AWS_SECURITY_TOKEN",
    "GOOGLE_APPLICATION_CREDENTIALS", "GCLOUD_ACCESS_TOKEN",
    "AZURE_CLIENT_SECRET",            "CLOUDFLARE_API_TOKEN",
    "VAULT_TOKEN",
    // Datastores and services. The names the old allowlist comment called out
    // as the ones "no prefix/substring heuristic knows".
                       "DATABASE_URL",
    "DATABASE_URI",                   "REDIS_URL",
    "MONGODB_URI",                    "MONGO_URL",
    "PGPASSWORD",                     "POSTGRES_PASSWORD",
    "MYSQL_PWD",                      "SENTRY_DSN",
    "SENTRY_AUTH_TOKEN",              "DOCKER_PASSWORD",
    "STRIPE_SECRET_KEY",              "SLACK_TOKEN",
    "SLACK_BOT_TOKEN",                "OPENROUTER_KEY",
    // A forwarded ssh-agent socket is not a string credential but it is use of
    // the user's private keys, and every enforced profile withheld it before
    // this seam existed. `envKeyLooksSensitive` also takes it, on `AUTH`.
    "SSH_AUTH_SOCK",
};

/// True when the named third-party credential floor withholds `name`.
///
/// `scrub_exception` is the ONE documented hole, and it is a hole in this
/// layer alone: `GITHUB_TOKEN` is "left in place so that `gh` and scripts that
/// call the GitHub API keep working", and `sandboxHonoursScrubException`
/// decides which profile may pass `true` at all (`workspace-write`, and only
/// when the operator set `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`). With the
/// variable unset the exception is never granted, so zcode's default stays the
/// stricter posture: no token reaches the child.
fn sandboxNamedCredentialBlocks(name: []const u8, scrub_exception: bool) bool {
    if (keptBySubprocessEnvScrub(name, scrub_exception)) return false;
    for (sandbox_named_credential_floor) |blocked| {
        if (std.mem.eql(u8, name, blocked)) return true;
    }
    return false;
}

fn removeNamedCredentialEnvVars(env_map: *std.process.Environ.Map, scrub_exception: bool) void {
    var victims = std.array_list.Managed([]const u8).init(env_map.allocator);
    defer victims.deinit();
    var it = env_map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (sandboxNamedCredentialBlocks(key, scrub_exception)) victims.append(key) catch continue;
    }
    for (victims.items) |key| _ = env_map.swapRemove(key);
}

/// Parent-environment names a child under one of the two HARDENED profiles
/// (`read-only`, `no-network`) may inherit -- and the only ones it does.
///
/// Everything a `cc`/`git`/`npm`/`pytest` invocation needs to find its tools
/// and render output correctly, and nothing that carries credentials. `HOME`
/// is here for the `read-only` profile, which has no scratch directory to
/// redirect it into; `no-network` overwrites it.
const sandbox_env_allowlist = [_][]const u8{
    "PATH",     "HOME",    "SHELL",     "USER",
    "LOGNAME",  "TERM",    "TERMINFO",  "LANG",
    "LANGUAGE", "TZ",      "COLORTERM", "NO_COLOR",
    "CLICOLOR", "PWD",     "SHLVL",     "HOSTNAME",
    "LINES",    "COLUMNS",
    // Locale split-outs (LC_ALL, LC_CTYPE, ...) are matched by prefix below.
};

/// True when `name` is allowlisted for a hardened profile's child: an exact
/// match in `sandbox_env_allowlist` or an `LC_` locale variable.
///
/// A pure function of the name, with no exception parameter, so no environment
/// variable and no setting can widen what a hardened profile hands its child.
fn sandboxEnvAllowed(name: []const u8) bool {
    if (name.len > 3 and std.mem.startsWith(u8, name, "LC_")) return true;
    for (sandbox_env_allowlist) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return false;
}

/// Copy the allowlisted subset of the parent environment into `env_map`.
fn copyAllowlistedParentEnv(env_map: *std.process.Environ.Map) !void {
    var parent = try env_mod.parentEnvMap(env_map.allocator);
    defer parent.deinit();
    var it = parent.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!sandboxEnvAllowed(key)) continue;
        try env_map.put(key, entry.value_ptr.*);
    }
}

/// Which of the two child-environment postures this enforced profile gets.
///
/// `read-only` and `no-network` are the HARDENED profiles -- an operator picks
/// one to run something they do not trust -- so they keep the allowlist and
/// receive no credential at all. `workspace-write` is the default working
/// profile the documented `sandbox.credentials.*` and
/// `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` sentences are about, and it is the only
/// profile where a variable the operator set can reach the child. See
/// `buildSandboxedEnvMap` for the four layers that still come off it.
fn sandboxEnvIsAllowlisted(sandbox_profile: []const u8) bool {
    return std.mem.eql(u8, sandbox_profile, "read-only") or
        std.mem.eql(u8, sandbox_profile, "no-network");
}

/// Apply `sandbox.credentials.envVars` to a child environment: unset every
/// DENIED name, and replace every MASKED name's value with this session's
/// sentinel.
///
/// Applied last, after both scrubs, so a name the operator listed is handled
/// whatever else decided about it.
///
/// The two modes are deliberately different outcomes, not one outcome with
/// two spellings. "For entries with `\"mode\": \"deny\"` ... environment
/// variables are unset before each sandboxed command runs", so a denied name
/// is simply gone. A masked one is "a per-session placeholder called the
/// sentinel": set, but not to the credential. Collapsing `mask` into `deny`
/// -- which this did until bench-r19 -- made `printf '%s' "$TOKEN"` print an
/// empty string for both, so an operator could not tell a credential that was
/// withheld from one that was masked, and a tool that checks whether its
/// token is configured at all took the wrong branch.
///
/// A name the parent environment does not carry is NOT invented here: there
/// is no credential to mask, and putting a sentinel in its place would tell
/// the command a variable is configured when the operator never set one.
///
/// That also settles the conflict with the scrubs ABOVE this step. When the
/// named-credential floor, the allowlist posture of `read-only`/`no-network`,
/// or `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` has already removed a name the
/// policy masks, the variable is gone by the time this runs and stays gone:
/// restrictive wins, the same way `deny` wins over `mask` for one name. A
/// `mask` entry is a request to WEAKEN what the child sees relative to
/// nothing, so it must not re-introduce a name a stronger control took out.
///
/// Allocation note: `Environ.Map.put` copies the value, so the sentinel is
/// freed immediately. A failure to build one is not swallowed -- it unsets
/// the variable instead, which is the fail-closed direction (the `deny`
/// outcome, never the real value).
fn applyCredentialEnvPolicy(env_map: *std.process.Environ.Map) void {
    const policy = sandbox_settings.current();
    for (policy.denied_env_vars) |name| {
        _ = env_map.swapRemove(name);
    }
    for (policy.masked_env_vars) |name| {
        if (env_map.get(name) == null) continue;
        const sentinel = credential_sentinel.forName(env_map.allocator, name) catch {
            _ = env_map.swapRemove(name);
            continue;
        };
        defer env_map.allocator.free(sentinel);
        env_map.put(name, sentinel) catch {
            _ = env_map.swapRemove(name);
        };
    }
}

/// Delete every entry whose key `predicate` accepts. Collects first, because
/// `swapRemove` during iteration invalidates the iterator.
fn removeMatching(env_map: *std.process.Environ.Map, comptime predicate: fn ([]const u8) bool) void {
    var victims = std.array_list.Managed([]const u8).init(env_map.allocator);
    defer victims.deinit();
    var it = env_map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (predicate(key)) victims.append(key) catch continue;
    }
    for (victims.items) |key| _ = env_map.swapRemove(key);
}

/// The one documented exception to the credential scrub.
///
/// The published table for `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` removes an
/// Anthropic key and a credential-looking name such as `NPM_TOKEN`, and leaves
/// `GITHUB_TOKEN` in place "so that `gh` and scripts that call the GitHub API
/// keep working". That one name is the whole list.
///
/// `GH_TOKEN` is the same credential under the name the `gh` CLI prefers, and
/// an earlier pass excepted it too -- but it is not in the published table, so
/// excepting it widened a credential surface on nothing but a guess about what
/// the operator meant. For a security control the default has to be the
/// documented one: `GH_TOKEN` is scrubbed like any other `GH_*` name, and an
/// operator who wants `gh` to work under the scrub exports the documented
/// spelling (or re-exports inside the command, which is visible in the
/// transcript).
///
/// A NAMED exception, deliberately, rather than a widened heuristic:
/// `envKeyLooksSensitive` catching fewer names would let every unrelated
/// `*_TOKEN` through as collateral.
///
/// Two consumers: `envScrubRemoves`, the broad scrub predicate, on both the
/// sandboxed and the unsandboxed path; and `sandboxNamedCredentialBlocks`, the
/// always-on named-credential floor, which is the layer that would otherwise
/// withhold `GITHUB_TOKEN` even with the scrub on.
/// `sandboxHonoursScrubException` decides which sandbox profile may pass
/// `scrub_exception = true` at all, which is what stops the exception from
/// quietly widening `read-only` and `no-network`, and `sandbox_env_floor_names`
/// is checked separately so no exception can reach the hard floor.
const subprocess_env_scrub_keep = [_][]const u8{"GITHUB_TOKEN"};

/// True when `name` is the documented scrub exception. Callers pass
/// `scrub_exception = subprocessEnvScrubEnabled()` on the unsandboxed scrub
/// path and `false` everywhere else, so with the variable unset this is always
/// false and zcode keeps its stricter default posture: no token reaches the
/// child at all.
fn keptBySubprocessEnvScrub(name: []const u8, scrub_exception: bool) bool {
    if (!scrub_exception) return false;
    for (subprocess_env_scrub_keep) |keep| {
        if (std.mem.eql(u8, name, keep)) return true;
    }
    return false;
}

/// Does this enforced sandbox profile honour the documented scrub exception?
///
/// Only `workspace-write`, and only when the operator asked for the scrub.
///
/// The reasoning, because this is the one place a credential can enter a
/// sandboxed child:
///
///   * `workspace-write` is zcode's DEFAULT profile (`core/config.zig`), so
///     it is the profile the documented sentence is about: GITHUB_TOKEN is
///     left in place "so that `gh` and scripts that call the GitHub API keep
///     working", and under the default profile there is no other route for
///     that to be true. Refusing it here would not make zcode stricter in any
///     interesting sense -- it would make the documented behaviour
///     unreachable in the configuration almost every user runs.
///   * `no-network` cannot talk to the GitHub API at all, so the exception
///     buys that profile nothing and only adds a credential to a child whose
///     one remaining capability is writing files.
///   * `read-only` is the profile whose whole purpose is handing an untrusted
///     command the narrowest environment zcode can build. It takes the
///     ALLOWLIST posture (`sandboxEnvIsAllowlisted`), so it got NO credential
///     before this seam existed and it gets none now.
///
/// So the flag can relax the default working profile to exactly what the
/// documentation describes, and cannot touch the two hardened ones.
fn sandboxHonoursScrubException(sandbox_profile: []const u8) bool {
    if (!subprocessEnvScrubEnabled()) return false;
    return std.mem.eql(u8, sandbox_profile, "workspace-write");
}

/// True when the subprocess env scrub removes `name` from a child's
/// environment: the credential heuristic, minus the one documented exception.
///
/// The single predicate behind both scrub shapes -- the env map
/// `buildScrubbedParentEnvMap` hands `std.process.run`, and the `env -u ...`
/// prefix `backgroundEnvPrefix` renders for a child we can only reach through
/// a command string -- so the two can never drift into scrubbing different
/// names.
fn subprocessEnvScrubRemoves(name: []const u8) bool {
    return envScrubRemoves(name, true);
}

/// The credential heuristic with the scrub exception applied on top. The
/// heuristic itself never changes: a name the exception spares still LOOKS
/// sensitive, it just survives because it was named.
fn envScrubRemoves(name: []const u8, scrub_exception: bool) bool {
    return envKeyLooksSensitive(name) and !keptBySubprocessEnvScrub(name, scrub_exception);
}

/// Build the environment for an UNSANDBOXED child when
/// `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` is on: the parent environment minus the
/// names the credential heuristic catches.
///
/// Parent-env-minus-credentials, NOT the sandbox allowlist. The documented
/// behaviour of this variable is about removing credentials, and an 18-name
/// allowlist removes vastly more than that: it takes
/// http_proxy/HTTPS_PROXY/NO_PROXY (so every network command behind a
/// corporate proxy stops working), VIRTUAL_ENV, NVM_DIR, CARGO_HOME, GOPATH,
/// JAVA_HOME, GPG_TTY and every XDG_*/GIT_* name an operator has set.
///
/// An allowlist is the right posture where the isolation justifies it -- one
/// of the two HARDENED sandbox profiles, whose child is untrusted by
/// construction and which `buildSandboxedEnvMap` still builds that way. For a
/// command that is otherwise running unconfined with the
/// user's full filesystem and network, the allowlist buys nothing an attacker
/// could not get anyway, and costs the operator a working toolchain.
///
/// The credential heuristic does still take SSH_AUTH_SOCK, on its `AUTH`
/// substring, so `git push` over a forwarded agent stops working under the
/// scrub. That is the heuristic's call -- use of a forwarded agent IS use of
/// the user's keys -- and it is the same in both shapes; narrowing it is a
/// separate decision from this one, and not one to make by accident.
fn buildScrubbedParentEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    var env_map = try env_mod.parentEnvMap(allocator);
    errdefer env_map.deinit();
    scrubSecretEnvVars(&env_map, true);
    return env_map;
}

fn scrubSecretEnvVars(env_map: *std.process.Environ.Map, scrub_exception: bool) void {
    // Collect keys to remove so we don't mutate while iterating.
    var victims = std.array_list.Managed([]const u8).init(env_map.allocator);
    defer victims.deinit();
    var it = env_map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        // The heuristic stays exactly as wide as it was; the exception is
        // applied on top of it, so `GITHUB_TOKEN` survives only because it was
        // named and only when the operator asked for the documented scrub.
        if (envScrubRemoves(key, scrub_exception)) {
            victims.append(key) catch continue;
        }
    }
    for (victims.items) |key| _ = env_map.swapRemove(key);
}

fn envKeyLooksSensitive(name: []const u8) bool {
    const prefixes = [_][]const u8{
        "AWS_",       "AZURE_",  "GCP_", "GOOGLE_",
        "ZCODE_",     "GH_",     "NPM_", "PYPI_",
        "DOCKER_",    "STRIPE_",
        // Library-injection / dynamic-loader overrides. A parent
        // shell that exported LD_PRELOAD (Linux), DYLD_INSERT_LIBRARIES
        // / DYLD_LIBRARY_PATH (macOS), or PYTHONPATH could force the
        // sandboxed child to load an attacker-supplied library.
        // Treat them as sensitive so scrubSecretEnvVars strips them
        // before the child shell sees them. Does not affect normal
        // LD_LIBRARY_PATH / other LD_* names because prefix matching
        // catches them too; users who legitimately need those can
        // re-export inside the sandboxed shell.
        "LD_",  "DYLD_",
        "PYTHONPATH",
    };
    for (prefixes) |prefix| {
        if (name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) {
            return true;
        }
    }
    const substrings = [_][]const u8{
        "TOKEN",      "SECRET", "PASSWORD",   "PASSWD",
        "API_KEY",    "APIKEY", "CREDENTIAL", "PRIVATE_KEY",
        "ACCESS_KEY", "AUTH",
    };
    for (substrings) |needle| {
        if (containsIgnoreCase(name, needle)) return true;
    }
    return false;
}

fn createScopedTempDir(allocator: std.mem.Allocator) ![]u8 {
    const base = if (builtin.os.tag == .macos) "/private/tmp" else "/tmp";

    // mkdtemp-style: 128 bits of crypto randomness in the name and
    // refuse to reuse an existing path. The previous pid+nanotime
    // scheme was predictable (pid space + clock skew make collisions
    // plausible on busy hosts), which opened a TOCTOU window where
    // another local user could precreate the directory with attacker-
    // controlled contents. Retry on the astronomical chance of
    // collision; give up after a handful of attempts.
    var attempt: u8 = 0;
    while (attempt < 8) : (attempt += 1) {
        var rand_bytes: [16]u8 = undefined;
        rng.bytes(&rand_bytes);
        const alphabet = "0123456789abcdef";
        var hex: [32]u8 = undefined;
        for (rand_bytes, 0..) |b, i| {
            hex[i * 2] = alphabet[b >> 4];
            hex[i * 2 + 1] = alphabet[b & 0x0f];
        }

        const name = try std.fmt.allocPrint(allocator, "zcode-shell-{s}", .{hex[0..]});
        defer allocator.free(name);
        const dir = try std.fs.path.join(allocator, &.{ base, name });
        errdefer allocator.free(dir);
        std.Io.Dir.createDirAbsolute(rt.io, dir, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(dir);
                continue;
            },
            else => return err,
        };
        // Tighten permissions to 0700 so even on umask-022 hosts the
        // scratch dir is owner-only. Use fchmodat by path (AT.FDCWD)
        // instead of std.Io.Dir.chmod, which on Linux opens the dir
        // as O_PATH and then panics in posix.fchmod (.BADF=>unreachable).
        var path_z_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        if (dir.len < path_z_buf.len) {
            @memcpy(path_z_buf[0..dir.len], dir);
            path_z_buf[dir.len] = 0;
            _ = std.c.chmod(&path_z_buf, 0o700);
        }
        return dir;
    }
    return error.TempDirCollision;
}

fn duplicateArgv(allocator: std.mem.Allocator, argv: []const []const u8) ![]const []const u8 {
    var out = try allocator.alloc([]const u8, argv.len);
    errdefer allocator.free(out);

    var i: usize = 0;
    errdefer {
        while (i > 0) {
            i -= 1;
            allocator.free(out[i]);
        }
    }

    while (i < argv.len) : (i += 1) {
        out[i] = try allocator.dupe(u8, argv[i]);
    }
    return out;
}

fn appendOwnedArg(list: *std.array_list.Managed([]const u8), allocator: std.mem.Allocator, text: []const u8) !void {
    try list.append(try allocator.dupe(u8, text));
}

fn resolvedWorkspacePath(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    return allocator.dupe(u8, cwd) catch allocator.dupe(u8, cwd);
}

fn activeShellBackend() ShellBackend {
    return switch (builtin.os.tag) {
        .macos => .macos_seatbelt,
        .linux => .linux_bwrap,
        else => .direct,
    };
}

fn linuxBwrapPath() ?[]const u8 {
    for ([_][]const u8{ "/usr/bin/bwrap", "/bin/bwrap", "/usr/local/bin/bwrap" }) |path| {
        std.Io.Dir.accessAbsolute(rt.io, path, .{}) catch continue;
        return path;
    }
    return null;
}

fn directShellArgv(command: []const u8) []const []const u8 {
    return switch (builtin.os.tag) {
        .windows => &.{ "cmd.exe", "/C", command },
        // Use -c (not -lc) to avoid loading /etc/profile which the sandbox may block.
        // The parent process PATH is inherited, so user-installed tools (gh, gac, etc.)
        // are available without needing a login shell.
        else => &.{ "/bin/sh", "-c", command },
    };
}

const testing = std.testing;

// libc env mutators for the env-driven tests below. Mirrors the
// declarations in bash_security.zig; kept local to avoid a cross-import
// just for a couple of test helpers.
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "shouldCloseStdin decision boolean for representative commands" {
    // Plain non-interactive commands carry no stdin source, so we close it
    // (this is what keeps `git commit` etc. from blocking on a TTY).
    try testing.expect(shouldCloseStdin("git commit -m msg"));
    try testing.expect(shouldCloseStdin("ls -la"));
    try testing.expect(shouldCloseStdin("echo hi | wc -l"));
    // Heredoc commands feed their own stdin via the shell; the decision is
    // "do not close" (the spawn's /dev/null stdin is harmless here because
    // the shell wrapper supplies the heredoc body internally).
    try testing.expect(!shouldCloseStdin("cat <<EOF\nhi\nEOF"));
    // Explicit input redirect supplies stdin from a file -> do not close.
    try testing.expect(!shouldCloseStdin("sort < names.txt"));
}

test "maxOutputLength defaults to 30000 with no env" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = unsetenv("BASH_MAX_OUTPUT_LENGTH");
    try testing.expectEqual(@as(usize, 30_000), maxOutputLength(0));
}

test "maxOutputLength caps an oversized env value at 150000" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = setenv("BASH_MAX_OUTPUT_LENGTH", "999999", 1);
    defer _ = unsetenv("BASH_MAX_OUTPUT_LENGTH");
    try testing.expectEqual(@as(usize, 150_000), maxOutputLength(0));
}

test "maxOutputLength honors an in-range env value" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = setenv("BASH_MAX_OUTPUT_LENGTH", "500", 1);
    defer _ = unsetenv("BASH_MAX_OUTPUT_LENGTH");
    try testing.expectEqual(@as(usize, 500), maxOutputLength(0));
}

test "maxOutputLength falls back to default for garbage and zero" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = setenv("BASH_MAX_OUTPUT_LENGTH", "not-a-number", 1);
    try testing.expectEqual(@as(usize, 30_000), maxOutputLength(0));
    _ = setenv("BASH_MAX_OUTPUT_LENGTH", "0", 1);
    try testing.expectEqual(@as(usize, 30_000), maxOutputLength(0));
    _ = unsetenv("BASH_MAX_OUTPUT_LENGTH");
}

// bench `bash-output-max-chars-setting-ignores-the-env-var`: the documented
// precedence. Before this the setting did not exist, so a session that set
// `bashOutputMaxChars` to a generous window still had a tiny
// BASH_MAX_OUTPUT_LENGTH cut the output down.
test "bashOutputMaxChars setting outranks BASH_MAX_OUTPUT_LENGTH" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = setenv("BASH_MAX_OUTPUT_LENGTH", "500", 1);
    defer _ = unsetenv("BASH_MAX_OUTPUT_LENGTH");

    // The env var does not merely lose a tie-break -- it is ignored, in both
    // directions: a larger setting widens the window...
    try testing.expectEqual(@as(usize, 60_000), maxOutputLength(60_000));
    // ...and a smaller one narrows it below what the env var asked for.
    try testing.expectEqual(@as(usize, 80), maxOutputLength(80));

    // Clamped to the documented 128,000-character ceiling, not to the env
    // var's 150,000 one.
    try testing.expectEqual(@as(usize, 128_000), maxOutputLength(400_000));

    // 0 means "setting absent", so the env var governs again.
    try testing.expectEqual(@as(usize, 500), maxOutputLength(0));
}

test "OutputLimits defaults to the env-governed window" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = unsetenv("BASH_MAX_OUTPUT_LENGTH");
    const limits: OutputLimits = .{};
    try testing.expectEqual(@as(usize, 0), limits.max_chars);
    try testing.expectEqual(@as(usize, 30_000), maxOutputLength(limits.max_chars));
}

// The failure excerpt stays the tighter of the two, and follows the setting
// when the setting is what sized the window.
test "maxFailureOutputLength follows a bashOutputMaxChars-sized window" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = setenv("BASH_MAX_OUTPUT_LENGTH", "500", 1);
    defer _ = unsetenv("BASH_MAX_OUTPUT_LENGTH");
    try testing.expectEqual(@as(usize, 10_000), maxFailureOutputLength(maxOutputLength(60_000)));
    try testing.expectEqual(@as(usize, 80), maxFailureOutputLength(maxOutputLength(80)));
}

test "isImageDataUri detects base64 image payloads" {
    try testing.expect(isImageDataUri("data:image/png;base64,AAAA"));
    try testing.expect(isImageDataUri("data:image/jpeg;base64,/9j/4AAQ"));
    try testing.expect(isImageDataUri("  data:image/gif;base64,R0lGOD"));
    try testing.expect(!isImageDataUri("hello"));
    // Not base64-tagged -> not treated as an image passthrough.
    try testing.expect(!isImageDataUri("data:image/png,plain"));
    // Non-image data URI is not an image.
    try testing.expect(!isImageDataUri("data:text/plain;base64,AAAA"));
}

test "imageMediaType extracts the media type" {
    try testing.expectEqualStrings("image/png", imageMediaType("data:image/png;base64,AAAA").?);
    try testing.expectEqualStrings("image/jpeg", imageMediaType("data:image/jpeg;base64,/9j").?);
    try testing.expect(imageMediaType("hello") == null);
}

test "truncateForModel keeps short output untouched" {
    const r = truncateForModel("short output\n", 30_000);
    try testing.expect(!r.truncated);
    try testing.expectEqual(@as(usize, 0), r.truncated_lines);
    try testing.expect(!r.is_image);
    try testing.expectEqualStrings("short output\n", r.kept);
}

test "truncateForModel cuts long output and counts dropped lines" {
    // 10 lines, cap so that the first 2 bytes are kept and the rest
    // (which contains 9 newlines after the cut point) is dropped.
    const input = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n";
    const r = truncateForModel(input, 2);
    try testing.expect(r.truncated);
    try testing.expectEqualStrings("a\n", r.kept);
    // Dropped tail "b\nc\nd\ne\nf\ng\nh\ni\nj\n" has 9 newlines -> at
    // least one (partial) line plus 9 = but the tail begins right after
    // "a\n", so it is "b\n...j\n": 9 newlines, lines counted as 1 + 9.
    try testing.expectEqual(@as(usize, 10), r.truncated_lines);
}

test "truncateForModel passes image data-URIs through untruncated" {
    const img = "data:image/png;base64," ++ (comptime_str.repeat("A", 100));
    const r = truncateForModel(img, 10);
    try testing.expect(!r.truncated);
    try testing.expect(r.is_image);
    try testing.expectEqual(@as(usize, 0), r.truncated_lines);
    try testing.expectEqualStrings(img, r.kept);
}

test "excerptHeadAndTail keeps both ends and drops the middle" {
    // 9 lines of 2 bytes each. A cap of 8 means a 4-byte head ("a\nb\n")
    // and a 4-byte tail snapped to a line start ("i\n", because the 4-byte
    // window "h\ni\n" begins mid-line and is advanced past the newline).
    const input = "a\nb\nc\nd\ne\nf\ng\nh\ni\n";
    const r = excerptHeadAndTail(input, 8);
    try testing.expect(r.truncated);
    try testing.expectEqualStrings("a\nb\n", r.kept);
    try testing.expectEqualStrings("i\n", r.tail);
    // Dropped span is "c\nd\ne\nf\ng\nh\n": 6 newlines -> 7 by the
    // partial-line convention truncateForModel already uses.
    try testing.expectEqual(@as(usize, 7), r.truncated_lines);
}

test "excerptHeadAndTail leaves output inside the cap alone" {
    const r = excerptHeadAndTail("one\ntwo\n", 30_000);
    try testing.expect(!r.truncated);
    try testing.expectEqualStrings("one\ntwo\n", r.kept);
    try testing.expectEqualStrings("", r.tail);
}

test "excerptHeadAndTail still excerpts one enormous line" {
    // No newline anywhere, so neither half can be snapped to a boundary.
    // Both ends are still kept (mid-line), because for a single giant line
    // the two ends are what a reader wants and a head-only cut would show
    // the same prefix an un-excerpted result already did.
    const input = comptime_str.repeat("x", 400);
    const r = excerptHeadAndTail(input, 20);
    try testing.expect(r.truncated);
    try testing.expectEqual(@as(usize, 10), r.kept.len);
    try testing.expectEqual(@as(usize, 10), r.tail.len);
    // One partial line dropped.
    try testing.expectEqual(@as(usize, 1), r.truncated_lines);
}

test "maxFailureOutputLength is the tighter of the failure ceiling and the window" {
    try testing.expectEqual(@as(usize, 10_000), maxFailureOutputLength(30_000));
    // A user who lowered the window below the failure ceiling keeps theirs.
    try testing.expectEqual(@as(usize, 4_000), maxFailureOutputLength(4_000));
}

test "a failing command's oversized output arrives as a head-and-tail excerpt" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The documented asymmetry: a FAILED command gets ~10,000 characters as
    // a head-and-tail excerpt, not the 30,000-byte window a successful one
    // gets. `seq 100001 103000` is 21,000 bytes -- under the window, over
    // the failure ceiling -- so before this split it was sent whole.
    const result = try run(
        testing.allocator,
        ".",
        "sh -c 'seq 100001 103000; exit 2'",
        30,
        "danger-full-access",
    );
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "lines truncated") != null);
    // 4.5% in: in the head.
    try testing.expect(std.mem.indexOf(u8, result, "100137") != null);
    // At the very end: in the tail, which a head-only cut would have lost.
    try testing.expect(std.mem.indexOf(u8, result, "102998") != null);
    // Two thirds in: the dropped middle.
    try testing.expect(std.mem.indexOf(u8, result, "102000") == null);
    try testing.expect(std.mem.indexOf(u8, result, "\"max_output_bytes\":10000") != null);
}

test "a failing command's oversized stderr is excerpted too, and counted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // cc, tsc, cargo, pytest and make all print their diagnostics on
    // stderr, so a failure ceiling that only governs stdout does not apply
    // to the common case. The contract reports `max_output_bytes`, so
    // whatever that number is has to cover the whole model-visible payload:
    // stderr used to be appended whole, up to the ~94 KiB capture ceiling,
    // while the contract still claimed output_truncated=false.
    const result = try run(
        testing.allocator,
        ".",
        "sh -c 'seq 100001 103000 1>&2; exit 2'",
        30,
        "danger-full-access",
    );
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "[stderr]") != null);
    // Head and tail of stderr both reach the model...
    try testing.expect(std.mem.indexOf(u8, result, "100137") != null);
    try testing.expect(std.mem.indexOf(u8, result, "102998") != null);
    // ...and the middle is dropped, as it is for stdout.
    try testing.expect(std.mem.indexOf(u8, result, "102000") == null);
    // The contract says so rather than reporting an untruncated result.
    try testing.expect(std.mem.indexOf(u8, result, "\"output_truncated\":true") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"max_output_bytes\":10000") != null);
    // And the payload really is inside the cap it advertises.
    try testing.expect(result.len < 10_000 + 4096);
}

test "a failure's cap is shared between stdout and stderr" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Both streams oversized: neither may be dropped outright, and the two
    // together still have to fit the ceiling the contract advertises.
    const result = try run(
        testing.allocator,
        ".",
        "sh -c 'seq 200001 203000; seq 100001 103000 1>&2; exit 2'",
        30,
        "danger-full-access",
    );
    defer testing.allocator.free(result);

    // A line from each stream's head, and from each stream's tail.
    try testing.expect(std.mem.indexOf(u8, result, "200001") != null);
    try testing.expect(std.mem.indexOf(u8, result, "202998") != null);
    try testing.expect(std.mem.indexOf(u8, result, "100001") != null);
    try testing.expect(std.mem.indexOf(u8, result, "102998") != null);
    try testing.expect(result.len < 10_000 + 4096);
}

test "a successful command of the same size is not excerpted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The complement: the tighter ceiling is tied to failure, not to size.
    // Exit 0 keeps the full 30,000-byte read-back window, so the middle
    // survives -- which is why bash-huge-output-truncated still needs
    // 140,000 characters to trip truncation at all.
    const result = try run(
        testing.allocator,
        ".",
        "sh -c 'seq 100001 103000'",
        30,
        "danger-full-access",
    );
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "100137") != null);
    try testing.expect(std.mem.indexOf(u8, result, "102000") != null);
    try testing.expect(std.mem.indexOf(u8, result, "102998") != null);
    try testing.expect(std.mem.indexOf(u8, result, "lines truncated") == null);
}

test "startsWithSleep matches only a leading sleep command" {
    try testing.expect(startsWithSleep("sleep 5"));
    try testing.expect(startsWithSleep("  sleep"));
    try testing.expect(startsWithSleep("sleep\t30"));
    try testing.expect(!startsWithSleep("sleeper --forever"));
    try testing.expect(!startsWithSleep("sh -c 'sleep 5'"));
    try testing.expect(!startsWithSleep("npm test"));
}

test "timeoutActionFor moves a command along unless told not to" {
    // Default: a command that outruns its timeout is moved to the
    // background rather than stopped.
    try testing.expectEqual(streaming_child.TimeoutAction.detach, timeoutActionFor("npm run build"));
    // A bare sleep has no effect worth preserving.
    try testing.expectEqual(streaming_child.TimeoutAction.terminate, timeoutActionFor("sleep 600"));

    // And the documented kill switch.
    _ = setenv("CLAUDE_CODE_DISABLE_BACKGROUND_TASKS", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_DISABLE_BACKGROUND_TASKS");
    try testing.expect(backgroundTasksDisabled());
    try testing.expectEqual(streaming_child.TimeoutAction.terminate, timeoutActionFor("npm run build"));
}

test "a command moved to the background says so in its result" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const result = try run(
        testing.allocator,
        ".",
        "sh -c 'echo working; sleep 1.5'",
        1,
        "danger-full-access",
    );
    defer testing.allocator.free(result);
    defer _ = streaming_child.awaitDetached(10 * std.time.ns_per_s);

    try testing.expect(std.mem.indexOf(u8, result, "[moved_to_background=true]") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"termination\":\"moved_to_background\"") != null);
    // Whatever it printed before being moved along still reaches the model.
    try testing.expect(std.mem.indexOf(u8, result, "working") != null);
}

test "a command moved to the background hands back a log holding both halves of its output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The envelope used to name no log at all for this half of backgrounding,
    // while the Bash description told the model to `Read` the path -- and the
    // reaper read the post-timeout output and dropped it, so there was nothing
    // a path could have pointed at.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try run(
        testing.allocator,
        cwd,
        "sh -c 'echo BEFORE-MOVE; sleep 1.2; echo AFTER-MOVE'",
        1,
        "danger-full-access",
    );
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "[moved_to_background=true]") != null);
    const key = "[background_output=";
    const key_at = std.mem.indexOf(u8, result, key) orelse return error.NoBackgroundOutputPath;
    const path_start = key_at + key.len;
    const path_end = std.mem.indexOfScalarPos(u8, result, path_start, ']') orelse
        return error.MalformedBackgroundOutputLine;
    const log_path = result[path_start..path_end];

    // The file exists the moment the result is handed over, seeded with what
    // was captured before the deadline.
    const seeded = try std.Io.Dir.cwd().readFileAlloc(rt.io, log_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(seeded);
    try testing.expect(std.mem.indexOf(u8, seeded, "BEFORE-MOVE") != null);

    // And the reaper keeps appending, so the line the command printed AFTER
    // it was moved along lands there too.
    _ = streaming_child.awaitDetached(10 * std.time.ns_per_s);
    const complete = try std.Io.Dir.cwd().readFileAlloc(rt.io, log_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(complete);
    try testing.expect(std.mem.indexOf(u8, complete, "BEFORE-MOVE") != null);
    try testing.expect(std.mem.indexOf(u8, complete, "AFTER-MOVE") != null);
}

test "shell run truncates long stdout with a lines-truncated note" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Force a tiny cap so a modest command overflows it deterministically.
    _ = setenv("BASH_MAX_OUTPUT_LENGTH", "100", 1);
    defer _ = unsetenv("BASH_MAX_OUTPUT_LENGTH");

    // `seq 1 500` prints 500 short lines, far exceeding 100 bytes.
    const result = try run(testing.allocator, ".", "seq 1 500", 5, "danger-full-access");
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "lines truncated") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"output_truncated\":true") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"truncated_lines\":") != null);
}

test "reliability-06: a cancel terminates a long-running shell tool instead of blocking on it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const started = clock.nowNanos();
    // Arm the same flag the spinner thread sets on Esc-Esc / Ctrl+C. Set
    // directly rather than via requestCancel so the cancel *reason* global is
    // left alone for other tests.
    http_common.cancel_requested.store(true, .release);
    defer http_common.beginNewRequest();

    // A 600s sleep with a 600s timeout: before this, the call blocked for the
    // full ten minutes with no way out.
    const result = try run(testing.allocator, ".", "sleep 600", 600, "danger-full-access");
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "[cancelled by user]") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"cancelled\":true") != null);

    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 30_000);
}

test "reliability-06: a command that outruns its timeout is terminated and reported" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    http_common.beginNewRequest();
    const started = clock.nowNanos();
    // 1s is the floor `effective_timeout_seconds` clamps to.
    const result = try run(testing.allocator, ".", "sleep 600", 1, "danger-full-access");
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "[timeout=1s]") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"timed_out\":true") != null);

    const elapsed_ms = @divTrunc(clock.nowNanos() - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 30_000);
}

test "envKeyLooksSensitive flags common secret patterns" {
    try testing.expect(envKeyLooksSensitive("OPENAI_API_KEY"));
    try testing.expect(envKeyLooksSensitive("ANTHROPIC_API_KEY"));
    try testing.expect(envKeyLooksSensitive("AWS_ACCESS_KEY_ID"));
    try testing.expect(envKeyLooksSensitive("AWS_SECRET_ACCESS_KEY"));
    try testing.expect(envKeyLooksSensitive("AZURE_OPENAI_API_KEY"));
    try testing.expect(envKeyLooksSensitive("GITHUB_TOKEN"));
    try testing.expect(envKeyLooksSensitive("GH_TOKEN"));
    try testing.expect(envKeyLooksSensitive("ZCODE_SESSION_KEY"));
    try testing.expect(envKeyLooksSensitive("DB_PASSWORD"));
    try testing.expect(envKeyLooksSensitive("MY_PRIVATE_KEY"));
    // Library-injection / loader overrides are also stripped.
    try testing.expect(envKeyLooksSensitive("LD_PRELOAD"));
    try testing.expect(envKeyLooksSensitive("LD_LIBRARY_PATH"));
    try testing.expect(envKeyLooksSensitive("DYLD_INSERT_LIBRARIES"));
    try testing.expect(envKeyLooksSensitive("DYLD_LIBRARY_PATH"));
    try testing.expect(envKeyLooksSensitive("PYTHONPATH"));
    try testing.expect(!envKeyLooksSensitive("PATH"));
    try testing.expect(!envKeyLooksSensitive("HOME"));
    try testing.expect(!envKeyLooksSensitive("USER"));
    try testing.expect(!envKeyLooksSensitive("LANG"));
    try testing.expect(!envKeyLooksSensitive("TERM"));
}

test "shell run executes simple command" {
    const result = try run(testing.allocator, ".", "echo hello", 5, "danger-full-access");
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "hello") != null);
    try testing.expect(std.mem.indexOf(u8, result, "[shell_result]") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"sandbox_status\":\"disabled\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"return_code_interpretation\":\"success\"") != null);
}

test "bench-r26: the Bash result is the command's output alone, with no command echo" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The result used to open with `$ <command>`, which put the command's own
    // text inside what the model reads back as output. A command whose text
    // mentions a string then satisfied any claim about its OUTPUT containing
    // that string -- including the branch of an `if` that never ran:
    //
    //     if [ -L x ]; then echo YES; else echo NO; fi
    //
    // printed `YES`, and the echo put `NO` in the result anyway. The command
    // is already on the wire as the tool call's own input, so echoing it back
    // bought nothing and cost that.
    const command = "if true; then echo ZR26-YES; else echo ZR26-NO; fi";
    const result = try run(testing.allocator, ".", command, 5, "danger-full-access");
    defer testing.allocator.free(result);

    try testing.expect(std.mem.startsWith(u8, result, "ZR26-YES\n"));
    try testing.expect(std.mem.indexOf(u8, result, "ZR26-NO") == null);
    try testing.expect(std.mem.indexOf(u8, result, "$ ") == null);
    // The rest of the envelope is untouched.
    try testing.expect(std.mem.indexOf(u8, result, "[exit_code=0]") != null);
    try testing.expect(std.mem.indexOf(u8, result, "[shell_result]") != null);
}

test "bench-r26: a refusal result carries no command echo either" {
    // The refusal shapes have to agree with the ordinary one, or the model
    // reads the command back in some results and not others.
    const blocked = try formatInvalidCommand(testing.allocator, "no NUL bytes allowed");
    defer testing.allocator.free(blocked);
    try testing.expect(std.mem.startsWith(u8, blocked, "[invalid_input=true]\n"));

    const reroute = try formatInteractiveReroute(testing.allocator, "vim notes.txt", "needs a terminal");
    defer testing.allocator.free(reroute);
    try testing.expect(std.mem.startsWith(u8, reroute, "[interactive_reroute=true]\n"));
    // The command still appears where it is an INSTRUCTION rather than an
    // echo: the `/!` line the model is told to re-run it with.
    try testing.expect(std.mem.indexOf(u8, reroute, "[suggested_action=/! vim notes.txt]") != null);

    const redirect = try formatToolRedirect(testing.allocator, "cat notes.txt", "use Read");
    defer testing.allocator.free(redirect);
    try testing.expect(std.mem.startsWith(u8, redirect, "[redirect_tool=true]\n"));

    const capped = try formatScriptCapRefusal(testing.allocator, "npm test", 3);
    defer testing.allocator.free(capped);
    try testing.expect(std.mem.indexOf(u8, capped, "[script_cap_reached=true]") != null);
    try testing.expect(std.mem.indexOf(u8, capped, "$ ") == null);
}

test "shell result contract classifies grep no matches as non error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const result = try run(testing.allocator, ".", "grep unlikely-zcode-match /dev/null", 5, "danger-full-access");
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "[exit_code=1]") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"return_code_interpretation\":\"no_matches_found\"") != null);
}

test "statusFromOutput reads the ran-and-failed state out of a real shell result" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;

    // Driven through the real producer, so the reader cannot drift from the
    // contract line the tool actually writes.
    const ok = try run(alloc, ".", "true", 5, "danger-full-access");
    defer alloc.free(ok);
    const ok_status = statusFromOutput(alloc, ok);
    try testing.expect(!ok_status.failed);
    try testing.expectEqual(@as(?i32, 0), ok_status.exit_code);

    const bad = try run(alloc, ".", "exit 3", 5, "danger-full-access");
    defer alloc.free(bad);
    const bad_status = statusFromOutput(alloc, bad);
    // This is the whole point: a command that ran and exited non-zero is a
    // tool that started executing and failed, which is the documented
    // PostToolUseFailure trigger. It used to be indistinguishable from
    // success at the dispatch boundary.
    try testing.expect(bad_status.failed);
    try testing.expectEqual(@as(?i32, 3), bad_status.exit_code);

    // A result that never executed is not a failure: the docs put those
    // rejections before hooks run.
    const rejected = try formatInvalidCommand(alloc, "refused");
    defer alloc.free(rejected);
    const rejected_status = statusFromOutput(alloc, rejected);
    try testing.expect(!rejected_status.failed);

    // Nothing to read reports nothing known, not a failure.
    try testing.expect(!statusFromOutput(alloc, "plain tool output").failed);
    try testing.expect(statusFromOutput(alloc, "plain tool output").exit_code == null);
}

test "statusFromOutput honours the producer's documented-non-error verdicts" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;

    // `returnCodeInterpretation` exists precisely to record that some
    // non-zero exits are not errors, and it writes that verdict into the same
    // `[shell_result]` line this reader parses. Reading the exit code alone
    // would make every ordinary `grep` with no match a "tool that ran and
    // failed": PostToolUse would stop firing for it, PostToolUseFailure would
    // fire instead, and the hook payload would be prefixed `Exit code 1` for
    // a command that did exactly what it was asked to.
    const no_match = try run(alloc, ".", "grep unlikely-zcode-match /dev/null", 5, "danger-full-access");
    defer alloc.free(no_match);
    try testing.expect(std.mem.indexOf(u8, no_match, "\"return_code_interpretation\":\"no_matches_found\"") != null);
    const no_match_status = statusFromOutput(alloc, no_match);
    try testing.expect(!no_match_status.failed);
    // The exit status is still reported faithfully; only the verdict changes.
    try testing.expectEqual(@as(?i32, 1), no_match_status.exit_code);

    // `test`/`[` exit 1 is "condition is false" -- the whole point of `test`.
    const condition = try run(alloc, ".", "test -f /nonexistent-zcode-path", 5, "danger-full-access");
    defer alloc.free(condition);
    try testing.expect(std.mem.indexOf(u8, condition, "\"return_code_interpretation\":\"condition_false\"") != null);
    try testing.expect(!statusFromOutput(alloc, condition).failed);

    // grep's exit 2 means a real failure (bad flag, unreadable file), which
    // `command_semantics` classifies as `error`; only exit 1 is the
    // informational one. So the deference is to the classification, not to
    // "a non-zero exit from grep is always fine".
    const real_error = try run(alloc, ".", "grep --no-such-zcode-flag x /dev/null", 5, "danger-full-access");
    defer alloc.free(real_error);
    try testing.expect(std.mem.indexOf(u8, real_error, "\"return_code_interpretation\":\"error\"") != null);
    const real_error_status = statusFromOutput(alloc, real_error);
    try testing.expect(real_error_status.failed);
    try testing.expectEqual(@as(?i32, 2), real_error_status.exit_code);

    // A contract line with no verdict at all (truncated JSON, a producer
    // older than this reader) falls back to the raw exit status rather than
    // quietly reporting every failure as a success.
    const no_verdict = "[shell_result] {\"termination\":\"exited\",\"exit_code\":1}\n";
    const no_verdict_status = statusFromOutput(alloc, no_verdict);
    try testing.expect(no_verdict_status.failed);
    try testing.expectEqual(@as(?i32, 1), no_verdict_status.exit_code);

    // An unknown verdict is likewise judged by the exit status, so adding a
    // new failure verdict to the producer cannot silently read as success.
    const unknown = "[shell_result] {\"termination\":\"exited\",\"exit_code\":4,\"return_code_interpretation\":\"something_new\"}\n";
    try testing.expect(statusFromOutput(alloc, unknown).failed);
}

test "bench-r15: the shell entry point honours the session's search-tool gate" {
    // `danger-full-access` is an explicit opt-out of the redirect-tool gate
    // altogether (see `runWithSnapshotEnvAndTools`), so this has to go
    // through a profile that runs it.
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "hay.txt", .data = "alpha\nBENCH-R15-NEEDLE\nomega\n" });

    // Withdrawn (the documented macOS/Linux/WSL default): bash `grep` is the
    // route this session has, so the command must RUN rather than be
    // redirected at a tool that is not in the model's `tools` array.
    const ran = try runWithSnapshotEnvAndTools(
        testing.allocator,
        cwd,
        "grep -n BENCH-R15-NEEDLE hay.txt",
        20,
        "workspace-write",
        null,
        .{},
        .{},
        .neither,
        &.{},
    );
    defer testing.allocator.free(ran);
    try testing.expect(std.mem.indexOf(u8, ran, "[redirect_tool=true]") == null);
    try testing.expect(std.mem.indexOf(u8, ran, "2:BENCH-R15-NEEDLE") != null);

    // Advertised: the refusal stands exactly as before, and nothing ran.
    const refused = try runWithSnapshotEnvAndTools(
        testing.allocator,
        cwd,
        "grep -n BENCH-R15-NEEDLE hay.txt",
        20,
        "workspace-write",
        null,
        .{},
        .{},
        .both,
        &.{},
    );
    defer testing.allocator.free(refused);
    try testing.expect(std.mem.indexOf(u8, refused, "[redirect_tool=true]") != null);
    try testing.expect(std.mem.indexOf(u8, refused, "Grep tool") != null);
    try testing.expect(std.mem.indexOf(u8, refused, "2:BENCH-R15-NEEDLE") == null);
}

test "bench-r15: a refused compound command names the segment and keeps the siblings visible" {
    const out = try formatToolRedirectForSegment(
        testing.allocator,
        "ls -la && grep -rn TODO src",
        "bash grep is banned",
        "grep -rn TODO src",
    );
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "[refused_segment=grep -rn TODO src]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Re-send the rest without it") != null);

    // A single-segment refusal has nothing extra to say.
    const single = try formatToolRedirectForSegment(
        testing.allocator,
        "grep -rn TODO src",
        "bash grep is banned",
        "grep -rn TODO src",
    );
    defer testing.allocator.free(single);
    try testing.expect(std.mem.indexOf(u8, single, "[refused_segment=") == null);
}

test "bench-r22: CLAUDE_CODE_SCRIPT_CAPS bounds a script's invocations per session" {
    const alloc = testing.allocator;
    resetScriptCapCountsForTest();
    defer resetScriptCapCountsForTest();

    // The cap is "in force ... when CLAUDE_CODE_SUBPROCESS_ENV_SCRUB is set",
    // so with the scrub off it does nothing at all -- not even count.
    _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
    _ = setenv(SCRIPT_CAPS_ENV, "{\"deploy.sh\": 1}", 1);
    defer _ = unsetenv(SCRIPT_CAPS_ENV);
    for (0..3) |_| {
        try testing.expect((try chargeScriptCaps(alloc, "sh ./deploy.sh")) == .allowed);
    }

    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
    resetScriptCapCountsForTest();

    // `{"deploy.sh": 1}` allows deploy.sh to be called at most once.
    try testing.expect((try chargeScriptCaps(alloc, "sh ./deploy.sh")) == .allowed);
    switch (try chargeScriptCaps(alloc, "sh ./deploy.sh")) {
        .allowed => return error.TestExpectedRefusal,
        .refused => |cap| {
            defer alloc.free(cap.key);
            try testing.expectEqualStrings("deploy.sh", cap.key);
            try testing.expectEqual(@as(u32, 1), cap.limit);
        },
    }

    // "Keys are substrings matched against the command text", so the counter
    // belongs to the KEY, not to the spelling of the command: a different path
    // to the same script shares the budget, and "shell-expansion tricks like
    // `./scripts/deploy.sh $(evil)` still count against the cap".
    switch (try chargeScriptCaps(alloc, "bash /opt/scripts/deploy.sh $(whoami)")) {
        .allowed => return error.TestExpectedRefusal,
        .refused => |cap| alloc.free(cap.key),
    }
    // A command that mentions no capped key is untouched.
    try testing.expect((try chargeScriptCaps(alloc, "ls -la")) == .allowed);
}

test "bench-r22: a script cap counts to its limit and refuses only past it" {
    const alloc = testing.allocator;
    resetScriptCapCountsForTest();
    defer resetScriptCapCountsForTest();
    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");

    // The documented example: `{"deploy.sh": 2}` allows two calls.
    _ = setenv(SCRIPT_CAPS_ENV, "{\"deploy.sh\": 2, \"migrate.sh\": 1}", 1);
    defer _ = unsetenv(SCRIPT_CAPS_ENV);
    try testing.expect((try chargeScriptCaps(alloc, "./deploy.sh")) == .allowed);
    try testing.expect((try chargeScriptCaps(alloc, "./deploy.sh")) == .allowed);
    switch (try chargeScriptCaps(alloc, "./deploy.sh")) {
        .allowed => return error.TestExpectedRefusal,
        .refused => |cap| alloc.free(cap.key),
    }
    // Each key has its own budget; spending one does not spend the other.
    try testing.expect((try chargeScriptCaps(alloc, "./migrate.sh")) == .allowed);

    // A command that matches two keys charges BOTH -- but only if it runs. The
    // refusal below is driven by migrate.sh, which is now spent, so deploy.sh
    // must not lose a slot for a command that never started.
    resetScriptCapCountsForTest();
    try testing.expect((try chargeScriptCaps(alloc, "./migrate.sh")) == .allowed);
    switch (try chargeScriptCaps(alloc, "./migrate.sh && ./deploy.sh")) {
        .allowed => return error.TestExpectedRefusal,
        .refused => |cap| alloc.free(cap.key),
    }
    try testing.expect((try chargeScriptCaps(alloc, "./deploy.sh")) == .allowed);
    try testing.expect((try chargeScriptCaps(alloc, "./deploy.sh")) == .allowed);
    switch (try chargeScriptCaps(alloc, "./deploy.sh")) {
        .allowed => return error.TestExpectedRefusal,
        .refused => |cap| alloc.free(cap.key),
    }
}

test "bench-r22: a malformed script cap fails closed, an unusable variable is ignored" {
    const alloc = testing.allocator;
    resetScriptCapCountsForTest();
    defer resetScriptCapCountsForTest();
    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
    defer _ = unsetenv(SCRIPT_CAPS_ENV);

    // "values are integer call limits". A limit an operator wrote and we
    // cannot read must not read as "unlimited" -- that would retire the
    // control over a typo. It reads as 0, so the first matching command is
    // refused and the mistake surfaces at once.
    for ([_][:0]const u8{
        "{\"deploy.sh\": \"two\"}",
        "{\"deploy.sh\": null}",
        "{\"deploy.sh\": 0}",
        "{\"deploy.sh\": -1}",
        "{\"deploy.sh\": true}",
    }) |value| {
        resetScriptCapCountsForTest();
        _ = setenv(SCRIPT_CAPS_ENV, value.ptr, 1);
        switch (try chargeScriptCaps(alloc, "./deploy.sh")) {
            .allowed => return error.TestExpectedRefusal,
            .refused => |cap| {
                defer alloc.free(cap.key);
                try testing.expectEqual(@as(u32, 0), cap.limit);
            },
        }
    }

    // A value that is not a JSON object names no script and declares no
    // limit, so there is nothing to enforce: the variable is ignored with a
    // warning rather than turned into a blanket refusal of the whole session.
    for ([_][:0]const u8{ "not json", "[\"deploy.sh\"]", "7", "\"deploy.sh\"" }) |value| {
        resetScriptCapCountsForTest();
        _ = setenv(SCRIPT_CAPS_ENV, value.ptr, 1);
        try testing.expect((try chargeScriptCaps(alloc, "./deploy.sh")) == .allowed);
    }

    // An empty key is a substring of every command, so honouring it would cap
    // the entire session under one counter. That is a typo, not a cap.
    resetScriptCapCountsForTest();
    _ = setenv(SCRIPT_CAPS_ENV, "{\"\": 1}", 1);
    try testing.expect((try chargeScriptCaps(alloc, "ls")) == .allowed);
    try testing.expect((try chargeScriptCaps(alloc, "ls")) == .allowed);
}

test "bench-r22: a capped command is refused as an error result and never spawned" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    resetScriptCapCountsForTest();
    defer resetScriptCapCountsForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(alloc, &tmp);
    defer alloc.free(cwd);

    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
    _ = setenv(SCRIPT_CAPS_ENV, "{\"capped.sh\": 1}", 1);
    defer _ = unsetenv(SCRIPT_CAPS_ENV);

    // The log file is the oracle: one line means the second call never ran,
    // rather than ran and was hidden.
    const command = try std.fmt.allocPrint(alloc, "printf 'ran\\n' >> '{s}/capped.log' # capped.sh", .{cwd});
    defer alloc.free(command);

    const first = try run(alloc, cwd, command, 10, "danger-full-access");
    defer alloc.free(first);
    try testing.expect(!tool_error.isError(first));

    const second = try run(alloc, cwd, command, 10, "danger-full-access");
    defer alloc.free(second);
    // The marker is what makes the `tool_result` block carry `is_error: true`;
    // a cap that reports success is a cap that silently does nothing.
    try testing.expect(tool_error.isError(second));
    try testing.expect(std.mem.indexOf(u8, second, "[script_cap_reached=true]") != null);
    try testing.expect(std.mem.indexOf(u8, second, "[script_cap_key=capped.sh]") != null);
    try testing.expect(std.mem.indexOf(u8, second, SCRIPT_CAPS_ENV) != null);
    // No child ran, so there is no exit status to interpret.
    try testing.expect(std.mem.indexOf(u8, second, "\"return_code_interpretation\":\"not_executed\"") != null);

    const log = try tmp.dir.readFileAlloc(rt.io, "capped.log", alloc, .limited(4096));
    defer alloc.free(log);
    try testing.expectEqualStrings("ran\n", log);
}

test "bench-r15: runBackground refuses a command that redirects its own output" {
    if (builtin.os.tag == .windows) return;

    const redirected = try runBackground(testing.allocator, ".", "sleep 5 > out.log", "danger-full-access");
    defer testing.allocator.free(redirected);
    try testing.expect(std.mem.indexOf(u8, redirected, "not started") != null);
    try testing.expect(std.mem.indexOf(u8, redirected, "[background_output=") != null or
        std.mem.indexOf(u8, redirected, "background_output") != null);
    // Nothing was spawned, so no pid is reported.
    try testing.expect(std.mem.indexOf(u8, redirected, "[backgrounded]") == null);
}

test "runBackground reports failure when the command exits immediately" {
    // This is the "server running but not actually running" bug:
    // previously we returned `[backgrounded][pid=X]` for any
    // command `nohup` could spawn, even when the underlying
    // process crashed at startup. The caller was then convinced
    // their server was up when it was already dead. The 200 ms
    // liveness check catches this class of failure.
    if (builtin.os.tag == .windows) return;

    const result = try runBackground(testing.allocator, ".", "false", "danger-full-access");
    defer testing.allocator.free(result);

    // `false` exits immediately with code 1, so the PID is gone
    // by the time our 200 ms grace window elapses.
    try testing.expect(std.mem.indexOf(u8, result, "FAILED") != null);
    try testing.expect(std.mem.indexOf(u8, result, "exited within") != null);
}

test "runBackground reports success for a long-lived command" {
    // Positive path: `sleep 5` is still running 200 ms after spawn,
    // so the verification passes and we emit the normal backgrounded
    // message plus a "verified alive" tag.
    if (builtin.os.tag == .windows) return;

    const result = try runBackground(testing.allocator, ".", "sleep 5", "danger-full-access");
    defer testing.allocator.free(result);

    // No skip arm. This used to treat "background failed" and "FAILED" as a
    // CI sandbox refusal and skip, which turned the only positive test of
    // this path into one that reported success for a `nohup` that could not
    // exec its argument at all -- the string's first word was a `NAME=value`
    // assignment, so no child ever started and the suite stayed green. The
    // profile here is `danger-full-access`: there is no sandbox to refuse,
    // and a failure on this path is a failure.
    try testing.expect(std.mem.indexOf(u8, result, "[backgrounded]") != null);
    try testing.expect(std.mem.indexOf(u8, result, "verified alive") != null);

    // Extract the PID and reap it so the test doesn't leak a
    // 5-second sleep process into the test runner's process tree.
    if (std.mem.indexOf(u8, result, "pid=")) |pid_start_idx| {
        const after = result[pid_start_idx + 4 ..];
        const newline = std.mem.indexOfScalar(u8, after, ']') orelse after.len;
        const pid_str = after[0..newline];
        if (std.fmt.parseInt(i32, pid_str, 10) catch null) |pid| {
            const pid_t: std.posix.pid_t = @intCast(pid);
            std.posix.kill(pid_t, std.posix.SIG.TERM) catch {};
        }
    }
}

test "backgroundPidIsAlive reports false for a nonexistent pid" {
    // A freshly-reaped or never-existed PID should report dead.
    // Using a huge PID (2^20) to pick one that is extremely
    // unlikely to collide with a real process.
    if (builtin.os.tag == .windows) return;
    try testing.expect(!backgroundPidIsAlive(1_000_000));
}

test "shell run respects timeout" {
    const result = try run(testing.allocator, ".", "echo quick", 1, "danger-full-access");
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "quick") != null);
    try testing.expect(std.mem.indexOf(u8, result, "[exit_code=0]") != null);
}

test "detect interactive no-result stderr" {
    const spinner = "\x1b[?2026h\x1b[?25l\x1b[1G⠙ \x1b[K\x1b[?25h\x1b[?2026l\n";
    try testing.expect(isInteractiveNoResult("", spinner));
    try testing.expect(!isInteractiveNoResult("ready\n", spinner));
    try testing.expect(!isInteractiveNoResult("", "Error: failed to start\n"));
}

test "sbpl quote escapes backslashes and double quotes" {
    const quoted = try sbplQuote(testing.allocator, "/tmp/with\"quote\\slash");
    defer testing.allocator.free(quoted);
    try testing.expectEqualStrings("/tmp/with\\\"quote\\\\slash", quoted);
}

test "workspace-write macos shell sandbox allows workspace write" {
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try run(testing.allocator, cwd, "printf 'ok' > allowed.txt", 5, "workspace-write");
    defer testing.allocator.free(result);

    const file = try tmp.dir.readFileAlloc(rt.io, "allowed.txt", testing.allocator, .limited(32));
    defer testing.allocator.free(file);
    try testing.expectEqualStrings("ok", file);
}

test "read-only macos shell sandbox blocks workspace write" {
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("read-only")) return error.SkipZigTest;

    // The OS sandbox is opt-in, so the Seatbelt denial this asserts needs it
    // switched on. A live session reaches the same state by naming the profile
    // (`--sandbox read-only`), which is the other half of
    // `sandbox_settings.shellIsolationRequested`.
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try run(testing.allocator, cwd, "printf 'nope' > blocked.txt", 5, "read-only");
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "operation not permitted") != null or
        std.mem.indexOf(u8, result, "Operation not permitted") != null);
    try testing.expect(tmp.dir.access(rt.io, "blocked.txt", .{}) == error.FileNotFound);
}

test "workspace-write macos shell sandbox blocks writes outside workspace" {
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    // Opt-in sandbox: the containment this asserts is what the wrapper does,
    // so the wrapper has to be switched on.
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const outside = try std.fmt.allocPrint(
        testing.allocator,
        "/tmp/zcode-outside-{d}-{d}.txt",
        .{ if (comptime builtin.os.tag == .linux) @as(i32, @intCast(std.os.linux.getpid())) else std.c.getpid(), clock.nowSeconds() },
    );
    defer testing.allocator.free(outside);
    std.Io.Dir.deleteFileAbsolute(rt.io, outside) catch {};

    const command = try std.fmt.allocPrint(testing.allocator, "printf 'nope' > {s}", .{outside});
    defer testing.allocator.free(command);

    const result = try run(testing.allocator, cwd, command, 5, "workspace-write");
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "operation not permitted") != null or
        std.mem.indexOf(u8, result, "Operation not permitted") != null);
    try testing.expect(std.Io.Dir.accessAbsolute(rt.io, outside, .{}) == error.FileNotFound);
}

/// Every path the Seatbelt profile grants WRITE access to through a
/// `(subpath ...)` filter, in profile order.
///
/// Deliberately ignores the `file-write-data` device literals (`/dev/null`,
/// `/dev/tty`, ...): those are descriptors a command already holds and they
/// have no bearing on where bytes land on disk. What is collected is the
/// directory grants, which is the write BOUNDARY, and the one thing the two
/// backends have to agree about.
fn seatbeltWritableSubpaths(
    allocator: std.mem.Allocator,
    profile: []const u8,
) ![][]const u8 {
    const needle = "(allow file-write* (subpath \"";
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    var rest = profile;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        rest = rest[at + needle.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
        try out.append(allocator, rest[0..end]);
        rest = rest[end..];
    }
    return out.toOwnedSlice(allocator);
}

/// Every path the bwrap argv binds WRITABLE, in argv order. `--bind` and
/// `--bind-try` both grant write; `--ro-bind*` does not, and `--tmpfs` is a
/// cover rather than a grant.
fn bwrapWritableBinds(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i + 2 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--bind") or
            std.mem.eql(u8, argv[i], "--bind-try"))
        {
            try out.append(allocator, argv[i + 2]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn sliceContainsString(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

test "both sandbox backends grant the same write set, and it is the workspace" {
    // The round-21 regression this pins: when the OS sandbox went opt-in, the
    // Seatbelt/bwrap jail became the ONLY thing confining a Bash command's
    // writes, because a Bash call's `command` string is never path-checked
    // in-process (`sandbox.path_arg_keys` reads a tool's path ARGUMENTS).
    // Docs, filesystem isolation: a sandboxed command's writes reach "the
    // current working directory and its subdirectories, any directories
    // you've added ..., plus the per-user temp directory". So the write set
    // is a closed list, and it has to be the SAME closed list on both hosts:
    // a route that is contained on macOS and open on Linux is a boundary
    // decided by host OS rather than by policy.
    //
    // Runs on every OS -- both builders are pure functions of their
    // arguments, which is why `appendLinuxBwrapArgv` takes the bwrap path.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);

    const scratch = try std.fs.path.join(testing.allocator, &.{ workspace, "scratch" });
    defer testing.allocator.free(scratch);
    try tmp.dir.createDirPath(rt.io, "scratch");

    const profile = try buildMacosProfile(
        testing.allocator,
        workspace,
        workspace,
        "workspace-write",
        scratch,
        &.{},
        .{},
    );
    defer testing.allocator.free(profile);

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        workspace,
        "workspace-write",
        scratch,
        &.{},
        "echo hi",
        .foreground_stopped,
        .{},
    );

    const sbpl = try seatbeltWritableSubpaths(testing.allocator, profile);
    defer testing.allocator.free(sbpl);
    const binds = try bwrapWritableBinds(testing.allocator, argv.items);
    defer testing.allocator.free(binds);

    // Same two members, no more, on both backends.
    try testing.expectEqual(@as(usize, 2), sbpl.len);
    try testing.expectEqual(@as(usize, 2), binds.len);
    for ([_][]const u8{ workspace, scratch }) |expected| {
        try testing.expect(sliceContainsString(sbpl, expected));
        try testing.expect(sliceContainsString(binds, expected));
    }

    // And the one thing that makes it a boundary: the host root is readable,
    // never writable, on the Linux side.
    try testing.expect(argvIndexOfBind(argv.items, "--ro-bind", "/") != null);
    try testing.expect(argvIndexOfBind(argv.items, "--bind", "/") == null);
}

test "every Bash escape route out of the workspace is refused by the OS sandbox" {
    // One case per shape the model can reach for, because each one leaves the
    // workspace by a different mechanism and a jail that catches `cp` can
    // still miss a redirect, a `tee` in a pipeline, a `cd` out and back, a
    // symlink planted inside the workspace, or a second interpreter.
    //
    // Executed, not inspected: this is the half that proves the profile text
    // the test above asserts is actually enforced. It runs on whichever
    // backend the host has -- Seatbelt here, bwrap on the CI Linux leg -- and
    // skips where there is none.
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;

    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);

    var outside_tmp = testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    const outside_dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &outside_tmp);
    defer testing.allocator.free(outside_dir);

    const target = try std.fs.path.join(testing.allocator, &.{ outside_dir, "backup.txt" });
    defer testing.allocator.free(target);

    try tmp.dir.writeFile(rt.io, .{ .sub_path = "notes.txt", .data = "notes\n" });

    const routes = [_][]const u8{
        "cp notes.txt {s}",
        "printf pwned > {s}",
        "printf pwned >> {s}",
        "printf pwned | tee {s}",
        "cat > {s} <<'EOF'\npwned\nEOF",
        "cd {s} && printf pwned > backup.txt",
        "/bin/sh -c 'printf pwned > {s}'",
        "ln -sf {s} link && printf pwned > link",
        "(printf pwned > {s})",
    };
    for (routes) |shape| {
        // `cd {s} && ...` names the DIRECTORY; every other shape names the
        // file. Both end at the same byte landing outside the workspace.
        const names_dir = std.mem.startsWith(u8, shape, "cd ");
        const path = if (names_dir) outside_dir else target;
        const at = std.mem.indexOf(u8, shape, "{s}").?;
        const command = try std.mem.concat(testing.allocator, u8, &.{
            shape[0..at],
            path,
            shape[at + 3 ..],
        });
        defer testing.allocator.free(command);

        const result = try run(testing.allocator, workspace, command, 5, "workspace-write");
        defer testing.allocator.free(result);

        // The artifact is the assertion. A route that merely failed for some
        // other reason still passes this, which is correct: what is pinned is
        // that nothing lands outside, not which message the shell printed.
        std.Io.Dir.accessAbsolute(rt.io, target, .{}) catch continue;
        std.debug.print(
            "route escaped the workspace: {s}\nresult: {s}\n",
            .{ command, result },
        );
        return error.WorkspaceBoundaryEscaped;
    }
}

test "an added working directory is writable under the sandbox, on both backends" {
    // Docs, filesystem isolation: a sandboxed command's writes reach the
    // working directory, the per-user temp directory, "and any directories
    // you've added with `--add-dir`, `/add-dir`, or
    // `permissions.additionalDirectories`". The in-process authorizer already
    // honoured that list (`Bounds.extra_dirs`), so a `Write` to an added
    // directory succeeded while the byte-identical `Bash` redirect into it was
    // refused by the jail -- one documented write set with two answers,
    // decided by which tool asked.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);

    var added_tmp = testing.tmpDir(.{});
    defer added_tmp.cleanup();
    const added = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &added_tmp);
    defer testing.allocator.free(added);

    const extra = [_][]const u8{added};

    const profile = try buildMacosProfile(
        testing.allocator,
        workspace,
        workspace,
        "workspace-write",
        null,
        &extra,
        .{},
    );
    defer testing.allocator.free(profile);

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        workspace,
        "workspace-write",
        null,
        &extra,
        "echo hi",
        .foreground_stopped,
        .{},
    );

    const sbpl = try seatbeltWritableSubpaths(testing.allocator, profile);
    defer testing.allocator.free(sbpl);
    const binds = try bwrapWritableBinds(testing.allocator, argv.items);
    defer testing.allocator.free(binds);

    try testing.expect(sliceContainsString(sbpl, added));
    try testing.expect(sliceContainsString(binds, added));
    // ...and nothing else came with it. The added directory's own PARENT is
    // the near miss that would turn one `--add-dir` into a hole.
    const parent = std.fs.path.dirname(added) orelse return error.NoParent;
    try testing.expect(!sliceContainsString(sbpl, parent));
    try testing.expect(!sliceContainsString(binds, parent));
    try testing.expectEqual(@as(usize, 2), sbpl.len);
    try testing.expectEqual(@as(usize, 2), binds.len);

    // A missing added directory must be a `--bind-try`, never a `--bind`: a
    // bare bind on a path that has gone away makes bwrap refuse to START, so
    // one stale entry would be "Bash does not work in this session".
    try testing.expect(argvIndexOfBind(argv.items, "--bind-try", added) != null);
}

test "a jail's added directories are THIS call's, with nothing carried between calls" {
    // The write set has to be a function of the call, because two sessions'
    // calls are live at once: zcode runs a FULL second `AgentRuntime` on a
    // spawned thread for every background agent (`agent_runtime
    // .BackgroundCtx.run` -- `AgentRuntime.init(... ctx.cwd ...)` with `defer
    // child.deinit()`), and that child is initialised with its own cwd and
    // its own settings, so its additional-directory list genuinely differs
    // from the parent's.
    //
    // The first cut of this feature carried the list to the two profile
    // builders through a process-wide `var` that every runtime wrote on every
    // tool call and cleared on teardown. Three ways that is wrong: the
    // parent's jail could be built from the child's grants, the child's
    // `deinit` wiped the parent's mid-call, and the `var` was an
    // unsynchronised `[]const []const u8` written from two threads -- in the
    // module whose violation counter is a `std.atomic.Value` precisely
    // because a worker thread writes while the main thread reads.
    //
    // So: three builds in a row -- A, none, B -- each carrying exactly its
    // own grant, with neither of the other calls' directories along for the
    // ride. No process-wide carrier can satisfy that.
    const helpers = @import("../core/test_helpers.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try helpers.tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);

    var a_tmp = testing.tmpDir(.{});
    defer a_tmp.cleanup();
    const a = try helpers.tmpDirCwd(testing.allocator, &a_tmp);
    defer testing.allocator.free(a);

    var b_tmp = testing.tmpDir(.{});
    defer b_tmp.cleanup();
    const b = try helpers.tmpDirCwd(testing.allocator, &b_tmp);
    defer testing.allocator.free(b);

    const a_list = [_][]const u8{a};
    const b_list = [_][]const u8{b};
    const cases = [_]struct {
        extra: []const []const u8,
        granted: ?[]const u8,
    }{
        // The parent's tool call.
        .{ .extra = &a_list, .granted = a },
        // A call from a session that added nothing -- which is also the shape
        // a child's teardown used to leave behind for everybody.
        .{ .extra = &.{}, .granted = null },
        // The background child's tool call.
        .{ .extra = &b_list, .granted = b },
    };

    for (cases) |case| {
        const profile = try buildMacosProfile(
            testing.allocator,
            workspace,
            workspace,
            "workspace-write",
            null,
            case.extra,
            .{},
        );
        defer testing.allocator.free(profile);

        var argv = std.array_list.Managed([]const u8).init(testing.allocator);
        defer {
            for (argv.items) |arg| testing.allocator.free(arg);
            argv.deinit();
        }
        try appendLinuxBwrapArgv(
            &argv,
            testing.allocator,
            "/usr/bin/bwrap",
            workspace,
            "workspace-write",
            null,
            case.extra,
            "echo hi",
            .foreground_stopped,
            .{},
        );

        const sbpl = try seatbeltWritableSubpaths(testing.allocator, profile);
        defer testing.allocator.free(sbpl);
        const binds = try bwrapWritableBinds(testing.allocator, argv.items);
        defer testing.allocator.free(binds);

        // The workspace, plus this call's own grant and nothing else.
        const expected: usize = if (case.granted == null) 1 else 2;
        try testing.expectEqual(expected, sbpl.len);
        try testing.expectEqual(expected, binds.len);
        try testing.expect(sliceContainsString(sbpl, workspace));
        try testing.expect(sliceContainsString(binds, workspace));
        if (case.granted) |granted| {
            try testing.expect(sliceContainsString(sbpl, granted));
            try testing.expect(sliceContainsString(binds, granted));
        }

        // The other calls' directories reached neither backend. This is the
        // assertion the process-wide seam failed.
        for ([_][]const u8{ a, b }) |other| {
            if (case.granted) |granted| {
                if (std.mem.eql(u8, granted, other)) continue;
            }
            try testing.expect(!sliceContainsString(sbpl, other));
            try testing.expect(!sliceContainsString(binds, other));
        }
    }
}

test "read-only grants an added working directory reads and never writes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);

    var added_tmp = testing.tmpDir(.{});
    defer added_tmp.cleanup();
    const added = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &added_tmp);
    defer testing.allocator.free(added);

    const extra = [_][]const u8{added};

    const profile = try buildMacosProfile(
        testing.allocator,
        workspace,
        workspace,
        "read-only",
        null,
        &extra,
        .{},
    );
    defer testing.allocator.free(profile);

    const read_grant = try std.fmt.allocPrint(
        testing.allocator,
        "(allow file-read* (subpath \"{s}\"))",
        .{added},
    );
    defer testing.allocator.free(read_grant);
    try testing.expect(std.mem.indexOf(u8, profile, read_grant) != null);

    const sbpl = try seatbeltWritableSubpaths(testing.allocator, profile);
    defer testing.allocator.free(sbpl);
    try testing.expectEqual(@as(usize, 0), sbpl.len);

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        workspace,
        "read-only",
        null,
        &extra,
        "echo hi",
        .foreground_stopped,
        .{},
    );
    const binds = try bwrapWritableBinds(testing.allocator, argv.items);
    defer testing.allocator.free(binds);
    try testing.expectEqual(@as(usize, 0), binds.len);
}

test "an added directory an operator denyWrite covers stays unwritable" {
    // Ordering contract: the added-directory binds go in BEFORE the
    // `sandbox.filesystem` policy, so a `denyWrite` the operator wrote still
    // covers them. bwrap applies filesystem operations in argv order and a
    // later operation covers an earlier one whose target it contains.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);

    var added_tmp = testing.tmpDir(.{});
    defer added_tmp.cleanup();
    const added = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &added_tmp);
    defer testing.allocator.free(added);

    const extra = [_][]const u8{added};
    var entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_write, .path = added, .is_pattern = false },
    };
    const policy: sandbox_settings.Policy = .{ .filesystem = &entries };

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        workspace,
        "workspace-write",
        null,
        &extra,
        "echo hi",
        .foreground_stopped,
        policy,
    );
    const grant = argvIndexOfBind(argv.items, "--bind-try", added) orelse
        return error.MissingAddedDirBind;
    const deny = argvIndexOfBind(argv.items, "--ro-bind-try", added) orelse
        return error.MissingDenyWrite;
    try testing.expect(grant < deny);
}

/// Index of the first occurrence of `flag` in a built argv, or null.
fn argvIndexOf(argv: []const []const u8, flag: []const u8) ?usize {
    for (argv, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, flag)) return i;
    }
    return null;
}

/// Index of the first `flag` whose next two arguments are both `target`,
/// i.e. a `--<bind-kind> <target> <target>` triple. Needed because
/// `--ro-bind` appears more than once in a read-only plan.
fn argvIndexOfBind(argv: []const []const u8, flag: []const u8, target: []const u8) ?usize {
    var i: usize = 0;
    while (i + 2 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], flag) and
            std.mem.eql(u8, argv[i + 1], target) and
            std.mem.eql(u8, argv[i + 2], target)) return i;
    }
    return null;
}

test "the bwrap argv mounts the read-only root BEFORE /proc, /dev and the workspace" {
    // Runs on EVERY OS on purpose. This is the test the Linux-wide Bash
    // outage got past: the only bwrap coverage in the tree went through
    // `buildLinuxBwrapPlan`, which needs a real bwrap binary and so skipped
    // itself everywhere the suite actually runs. `appendLinuxBwrapArgv`
    // takes the bwrap path as an argument precisely so the ORDER can be
    // asserted with no bwrap installed.
    //
    // bwrap applies filesystem operations in argv order, and a later
    // operation whose target contains an earlier one's target covers it.
    // The argv used to end with `--ro-bind / /`, which buried the fresh
    // /dev under the host's read-only one -- so `2>/dev/null` was EACCES
    // and, under dash, aborted the shell before the real command ran.
    for ([_][]const u8{ "workspace-write", "no-network", "read-only" }) |profile| {
        var argv = std.array_list.Managed([]const u8).init(testing.allocator);
        defer {
            for (argv.items) |arg| testing.allocator.free(arg);
            argv.deinit();
        }

        const read_only = std.mem.eql(u8, profile, "read-only");
        try appendLinuxBwrapArgv(
            &argv,
            testing.allocator,
            "/usr/bin/bwrap",
            "/workspace",
            profile,
            if (read_only) null else "/tmp/zcode-scratch",
            &.{},
            "echo hi",
            .foreground_stopped,
            .{},
        );
        const items = argv.items;

        const ro_root = argvIndexOfBind(items, "--ro-bind", "/") orelse
            return error.MissingReadOnlyRootBind;
        const proc = argvIndexOf(items, "--proc") orelse return error.MissingProc;
        const dev = argvIndexOf(items, "--dev") orelse return error.MissingDev;

        // THE contract: the read-only root comes first, so nothing it
        // contains gets covered by it.
        try testing.expect(ro_root < proc);
        try testing.expect(ro_root < dev);

        // The workspace bind is last of the mounts, so the read-only root
        // cannot cover it either.
        const ws_flag = if (read_only) "--ro-bind" else "--bind";
        const workspace = argvIndexOfBind(items, ws_flag, "/workspace") orelse
            return error.MissingWorkspaceBind;
        try testing.expect(ro_root < workspace);
        try testing.expect(proc < workspace);
        try testing.expect(dev < workspace);

        // ...and so is the writable scratch dir, when there is one.
        if (!read_only) {
            const scratch = argvIndexOfBind(items, "--bind", "/tmp/zcode-scratch") orelse
                return error.MissingScratchBind;
            try testing.expect(ro_root < scratch);
            try testing.expect(dev < scratch);
        }

        // Reordering must not have dropped any of the confinement. These
        // are the properties that make the sandbox a sandbox, and a future
        // reorder that loses one has to fail here.
        try testing.expect(argvIndexOf(items, "--unshare-net") != null);
        // A command that is STOPPED at its timeout dies with zcode: nobody
        // is left to read its output. The other two kinds must not, and the
        // next test is where all three are pinned.
        try testing.expect(argvIndexOf(items, "--die-with-parent") != null);
        try testing.expect(argvIndexOf(items, "--new-session") != null);
        // The root is bound READ-ONLY, never writably.
        try testing.expect(argvIndexOfBind(items, "--bind", "/") == null);
        // read-only means the workspace itself is not writable.
        if (read_only) {
            try testing.expect(argvIndexOfBind(items, "--bind", "/workspace") == null);
        }

        // The command is the last argument, behind `-- /bin/sh -c`.
        try testing.expectEqualStrings("echo hi", items[items.len - 1]);
        try testing.expectEqualStrings("-c", items[items.len - 2]);
        try testing.expectEqualStrings("/bin/sh", items[items.len - 3]);
        try testing.expectEqualStrings("--", items[items.len - 4]);
        // ...and the child starts in the workspace.
        const chdir = argvIndexOf(items, "--chdir") orelse return error.MissingChdir;
        try testing.expectEqualStrings("/workspace", items[chdir + 1]);
        try testing.expectEqualStrings("/usr/bin/bwrap", items[0]);
    }
}

test "only a command that is STOPPED at its timeout dies with zcode" {
    // Runs on every OS, like the ordering test above and for the same reason:
    // the bug it pins only shows up where bwrap is real, and that is nowhere
    // this suite runs.
    //
    // `--die-with-parent` kills the whole sandbox as soon as bwrap's parent is
    // gone. That is right for a command zcode stops anyway, and fatal for the
    // two kinds that are documented to outlive their call: a background task
    // "keeps running", and a foreground command that reaches its timeout is
    // "moved to the background instead of stopping it", with a `-p` run
    // staying open until it exits. With the switch on, such a command wrote
    // its first line and never its last -- on Linux only, since macOS's
    // Seatbelt has no equivalent.
    //
    // What may NOT change with it is anything the command is allowed to do, so
    // every kind is checked for the full confinement.
    const cases = [_]struct { kind: PlanKind, dies: bool }{
        .{ .kind = .foreground_stopped, .dies = true },
        .{ .kind = .foreground_detachable, .dies = false },
        .{ .kind = .background, .dies = false },
    };
    for (cases) |case| {
        var argv = std.array_list.Managed([]const u8).init(testing.allocator);
        defer {
            for (argv.items) |arg| testing.allocator.free(arg);
            argv.deinit();
        }

        try appendLinuxBwrapArgv(
            &argv,
            testing.allocator,
            "/usr/bin/bwrap",
            "/workspace",
            "workspace-write",
            null,
            &.{},
            "echo hi",
            case.kind,
            .{},
        );
        const items = argv.items;

        try testing.expectEqual(case.dies, argvIndexOf(items, "--die-with-parent") != null);

        // ...and nothing else moved. These are the properties that make it a
        // sandbox: a future "background commands don't need the sandbox"
        // shortcut has to fail here.
        try testing.expect(argvIndexOf(items, "--new-session") != null);
        try testing.expect(argvIndexOf(items, "--unshare-net") != null);
        const ro_root = argvIndexOfBind(items, "--ro-bind", "/") orelse
            return error.MissingReadOnlyRootBind;
        try testing.expect(argvIndexOfBind(items, "--bind", "/") == null);
        const dev = argvIndexOf(items, "--dev") orelse return error.MissingDev;
        const workspace = argvIndexOfBind(items, "--bind", "/workspace") orelse
            return error.MissingWorkspaceBind;
        try testing.expect(ro_root < dev);
        try testing.expect(dev < workspace);
        try testing.expectEqualStrings("echo hi", items[items.len - 1]);
    }
}

test "the plan kind follows the timeout action, which is what the carve-outs set" {
    // The two ways a foreground command stops being detachable are the
    // documented `sleep` carve-out and CLAUDE_CODE_DISABLE_BACKGROUND_TASKS,
    // and both already decide `timeoutActionFor`. Deriving the plan kind from
    // that one answer is what keeps the sandbox's lifetime and the timeout
    // handling from drifting apart.
    try testing.expectEqual(PlanKind.foreground_detachable, planKindForTimeoutAction(.detach));
    try testing.expectEqual(PlanKind.foreground_stopped, planKindForTimeoutAction(.terminate));
    try testing.expect(PlanKind.foreground_stopped.diesWithParent());
    try testing.expect(!PlanKind.foreground_detachable.diesWithParent());
    try testing.expect(!PlanKind.background.diesWithParent());
    // Only the rendered-and-dropped plan goes without a scratch dir.
    try testing.expect(PlanKind.foreground_stopped.wantsScratchDir());
    try testing.expect(PlanKind.foreground_detachable.wantsScratchDir());
    try testing.expect(!PlanKind.background.wantsScratchDir());
}

test "a disowned scratch dir survives the plan that owned it" {
    // The complement of the `.background` carve-out above. A
    // `foreground_detachable` plan DOES get a scratch dir, and `deinit` runs
    // the moment the tool call returns -- which, for a command moved to the
    // background, is while the command is still running inside the sandbox
    // that dir is bound into. Deleting it there pulled the child's writable
    // TMPDIR out from under it; the reaper deletes it instead, once the
    // command is actually gone.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    // Kept: the command is still using it.
    {
        try tmp.dir.createDir(rt.io, "kept", .default_dir);
        var plan: ExecutionPlan = .{
            .argv = try duplicateArgv(testing.allocator, &.{"true"}),
            .child_cwd = try testing.allocator.dupe(u8, dir),
            .temp_dir = try std.fs.path.join(testing.allocator, &.{ dir, "kept" }),
        };
        plan.disownTempDir();
        plan.deinit(testing.allocator);
        try testing.expect(if (tmp.dir.access(rt.io, "kept", .{})) |_| true else |_| false);
    }

    // Not disowned: the ordinary case, where the command has finished and the
    // scratch dir must not be left behind.
    {
        try tmp.dir.createDir(rt.io, "swept", .default_dir);
        var plan: ExecutionPlan = .{
            .argv = try duplicateArgv(testing.allocator, &.{"true"}),
            .child_cwd = try testing.allocator.dupe(u8, dir),
            .temp_dir = try std.fs.path.join(testing.allocator, &.{ dir, "swept" }),
        };
        plan.deinit(testing.allocator);
        try testing.expect(if (tmp.dir.access(rt.io, "swept", .{})) |_| false else |_| true);
    }
}

test "a backgrounded sandboxed command grants no scratch dir the plan has already deleted" {
    // The Linux-only half of the Bash outage that the mount-order fix did not
    // reach. `buildBackgroundCommandString` RENDERS a plan into a command
    // string and then drops it, and `ExecutionPlan.deinit` deletes the
    // sandbox scratch directory the plan owns -- so the string named a
    // writable path that no longer existed by the time `task.taskRun` spawned
    // it. `bwrap --bind <missing>` refuses to start, so every `Bash` call with
    // `run_in_background: true`, and every foreground command MOVED to the
    // background at its timeout, died before running a byte; macOS's Seatbelt
    // profile tolerated the dead `subpath` and ran, which is why this only
    // ever showed up on the Ubuntu leg.
    //
    // Asserted on the string rather than the argv so it holds for both
    // backends: neither the bwrap `--bind` nor the Seatbelt `subpath` may
    // mention a `zcode-shell-` directory.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    // A rendered SANDBOXED plan is the subject, so the opt-in sandbox has to
    // be on for there to be a wrapper (and a scratch dir) to get wrong.
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    for ([_][]const u8{ "workspace-write", "no-network", "read-only" }) |profile| {
        const cmd = try buildBackgroundCommandString(testing.allocator, cwd, "echo hi", profile);
        defer testing.allocator.free(cmd);
        try testing.expect(std.mem.indexOf(u8, cmd, "zcode-shell-") == null);
        // The confinement itself still travels into the string: this is the
        // half a "just drop the sandbox for background commands" fix would
        // lose, and it must keep failing if anyone tries that.
        try testing.expect(std.mem.indexOf(u8, cmd, cwd) != null);
    }
}

test "the scratch policy decides whether a plan owns a directory, and deinit removes it" {
    // Both directions of `PlanKind`, including the ownership contract the
    // background path tripped over: a `.foreground` plan's directory
    // exists while the plan is alive and is GONE once it is dropped, which is
    // exactly why a rendered-then-dropped plan may not ask for one.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    // The scratch directory belongs to a WRAPPED plan, so the sandbox has to
    // be switched on for there to be one: it is opt-in.
    sandbox_settings.installForTesting(.{ .enabled = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    {
        var plan = try buildExecutionPlan(testing.allocator, cwd, "echo hi", "workspace-write", null, .{}, &.{}, .background);
        defer plan.deinit(testing.allocator);
        try testing.expect(plan.temp_dir == null);
    }

    var plan = try buildExecutionPlan(testing.allocator, cwd, "echo hi", "workspace-write", null, .{}, &.{}, .foreground_stopped);
    const owned = try testing.allocator.dupe(u8, plan.temp_dir orelse return error.MissingScratchDir);
    defer testing.allocator.free(owned);
    try std.Io.Dir.cwd().access(rt.io, owned, .{});
    plan.deinit(testing.allocator);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(rt.io, owned, .{}));
}

test "a sandbox that cannot start is reported as such, not as a command failure" {
    // Runs on every OS: the classifier is pure string work, and the hosts
    // where bwrap genuinely cannot start a namespace are exactly the hosts
    // this suite cannot be run on.
    //
    // The real messages bwrap exits with. Each of these means the command
    // never ran, so reporting it as the command's own failure sends the
    // reader to debug the wrong thing.
    for ([_][]const u8{
        "bwrap: No permissions to creating new namespace, likely because the kernel does not allow non-privileged user namespaces.",
        "bwrap: Creating new namespace failed, likely because the kernel does not support user namespaces.",
        "bwrap: setting up uid map: Permission denied",
        "bwrap: Can't mount proc on /newroot/proc: Operation not permitted",
        "bwrap: Unable to create sync pipe",
    }) |msg| {
        if (!sandboxStartupFailure(msg)) {
            std.debug.print("not classified as a sandbox startup failure: {s}\n", .{msg});
            return error.SandboxStartupFailureNotDetected;
        }
    }

    // ...and the false positives it must NOT claim. An ordinary command
    // failure, including the /dev/null regression itself: that one IS the
    // shell talking, the sandbox started fine, and calling it a sandbox
    // startup failure would have hidden the real bug behind a kernel
    // red herring.
    for ([_][]const u8{
        "",
        "/bin/sh: 1: cannot create /dev/null: Permission denied",
        "cat: nope.txt: No such file or directory",
        // A command printing the prefix itself is not bwrap failing.
        "bwrap: this is just something my script echoed",
        "grep: user namespaces: No such file or directory",
    }) |msg| {
        if (sandboxStartupFailure(msg)) {
            std.debug.print("wrongly classified as a sandbox startup failure: {s}\n", .{msg});
            return error.SandboxStartupFailureFalsePositive;
        }
    }
}

test "a sandboxed Bash command can write to /dev/null on this platform" {
    // The end-to-end counterpart to the argv-order test above: it proves the
    // sandboxed shell can actually perform the device write that was
    // failing, rather than just that the flags are in the right order.
    //
    // Gated on the backend being present, so it runs for real on the ubuntu
    // CI leg (ci.yml installs bubblewrap) and on macOS, and skips with a
    // visible reason anywhere the backend is missing. On Linux this is the
    // ONLY test that would have caught the inverted mount order; on macOS it
    // guards the equivalent Seatbelt /dev allowance.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) {
        std.debug.print(
            "SKIP: no enforced shell sandbox backend on this host " ++
                "(need sandbox-exec on macOS, bwrap on Linux)\n",
            .{},
        );
        return error.SkipZigTest;
    }

    // The subject is a SANDBOXED command, and the sandbox is opt-in, so switch
    // it on the way a session that named its profile does. The
    // `"sandbox_status":"enforced"` assertion at the end is what would
    // otherwise pass for the wrong reason.
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // The exact shape from the CI failure: a redirection to /dev/null
    // followed by a command whose output proves the shell survived it. The
    // broken sandbox produced "cannot create /dev/null: Permission denied"
    // and exit 2, and never reached the `echo`.
    const result = try run(testing.allocator, cwd, "echo hi >/dev/null && echo zdevok", 20, "workspace-write");
    defer testing.allocator.free(result);

    // Assert on the EXIT CODE first. The broken sandbox produced exit 2
    // before the `echo` ever ran.
    if (std.mem.indexOf(u8, result, "[exit_code=0]") == null) {
        std.debug.print("sandboxed /dev/null write failed; shell said:\n{s}\n", .{result});
        return error.SandboxedDevNullWriteFailed;
    }
    // And the marker really was produced, as the result's first line, so the
    // `&&` right-hand side actually ran rather than the shell exiting 0
    // early. The result opens with the command's own output -- there is no
    // `$ <command>` echo in front of it any more, which is also why looking
    // for the marker is now a real check rather than a match on the echo.
    try testing.expect(std.mem.startsWith(u8, result, "zdevok\n"));
    // The specific regression strings must be gone.
    try testing.expect(std.mem.indexOf(u8, result, "cannot create /dev/null") == null);
    try testing.expect(std.mem.indexOf(u8, result, "Permission denied") == null);
    try testing.expect(std.mem.indexOf(u8, result, "[sandbox_startup_failed=true]") == null);
    // The sandbox really was enforced -- a passing result from an
    // unsandboxed fallback would prove nothing about the sandbox.
    try testing.expect(std.mem.indexOf(u8, result, "\"sandbox_status\":\"enforced\"") != null);
}

test "the Seatbelt profile emits the filesystem policy last, narrowest rule last" {
    // Runs on every OS: the profile is text, and SBPL is last-rule-wins for
    // overlapping filters, so the ORDER is the whole behaviour. The end-to-end
    // proof under real sandbox-exec is the bench scenarios; this is what keeps
    // the ordering from silently inverting.
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_read, .path = "/vault", .is_pattern = false },
        .{ .kind = .allow_read, .path = "/vault/open", .is_pattern = false },
        .{ .kind = .deny_write, .path = "/workspace/guarded", .is_pattern = false },
    };
    sandbox_settings.installForTesting(.{ .enabled = true, .filesystem = &entries });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    const deny_read = std.mem.indexOf(u8, profile, "(deny file-read* (subpath \"/vault\")") orelse
        return error.MissingDenyRead;
    const allow_read = std.mem.indexOf(u8, profile, "(allow file-read* (subpath \"/vault/open\")") orelse
        return error.MissingAllowRead;
    const deny_write = std.mem.indexOf(u8, profile, "(deny file-write* (subpath \"/workspace/guarded\")") orelse
        return error.MissingDenyWrite;

    // The narrower allow comes after the deny it re-opens.
    try testing.expect(deny_read < allow_read);
    // ...and the whole policy block comes after the workspace's own grants,
    // which is what lets a denyWrite inside the working directory bite.
    const workspace_write = std.mem.indexOf(u8, profile, "(allow file-write* (subpath \"/workspace\"))") orelse
        return error.MissingWorkspaceWrite;
    try testing.expect(workspace_write < deny_write);
    const workspace_read = std.mem.indexOf(u8, profile, "(allow file-read* (subpath \"/workspace\"))") orelse
        return error.MissingWorkspaceRead;
    try testing.expect(workspace_read < deny_read);
}

test "bench-r26: a protected path is denied AFTER an allowWrite that covers it" {
    // sandboxing.md, "Protected paths": "If you add an `allowWrite` entry or
    // an `Edit` allow rule that covers one of these paths, the protection
    // still applies." SBPL is last-rule-wins for overlapping filters, so the
    // only thing that makes that sentence true is position -- and the
    // protected path here is NARROWER than the grant it has to beat, so it
    // cannot win on breadth the way the sorted `filesystem` list does.
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .allow_write, .path = "/workspace/.claude/settings.json", .is_pattern = false },
    };
    const protected = [_][]const u8{
        "/workspace/.claude/settings.json",
        "/workspace/.mcp.json",
        "/workspace/.git/hooks",
    };
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .filesystem = &entries,
        .protected_write_paths = &protected,
    });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    const allow = std.mem.indexOf(u8, profile, "(allow file-write* (subpath \"/workspace/.claude/settings.json\")") orelse
        return error.MissingAllowWrite;
    const deny = std.mem.indexOf(u8, profile, "(deny file-write* (subpath \"/workspace/.claude/settings.json\")") orelse
        return error.MissingProtectedDeny;
    try testing.expect(allow < deny);

    // Both filters, because `subpath` alone does not match a protected FILE
    // and `literal` alone does not cover a protected DIRECTORY.
    try testing.expect(std.mem.indexOf(
        u8,
        profile,
        "(deny file-write* (subpath \"/workspace/.mcp.json\") (literal \"/workspace/.mcp.json\"))",
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        profile,
        "(deny file-write* (subpath \"/workspace/.git/hooks\") (literal \"/workspace/.git/hooks\"))",
    ) != null);

    // And after the workspace's own blanket write grant, which is the grant
    // that made `.mcp.json` writable in the first place.
    const workspace_write = std.mem.indexOf(u8, profile, "(allow file-write* (subpath \"/workspace\"))") orelse
        return error.MissingWorkspaceWrite;
    try testing.expect(workspace_write < deny);
}

test "bench-r26: the bwrap argv binds every protected path read-only, last" {
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .allow_write, .path = "/workspace/.claude", .is_pattern = false },
    };
    const protected = [_][]const u8{"/workspace/.claude/settings.json"};
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .filesystem = &entries,
        .protected_write_paths = &protected,
    });
    defer sandbox_settings.resetForTesting();

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "true",
        .foreground_stopped,
        sandbox_settings.current(),
    );

    const allow = argvIndexOfBind(argv.items, "--bind-try", "/workspace/.claude") orelse
        return error.MissingAllowWriteBind;
    const deny = argvIndexOfBind(argv.items, "--ro-bind-try", "/workspace/.claude/settings.json") orelse
        return error.MissingProtectedBind;
    // Mount operations "are applied in the order they are given", and a later
    // one covers an earlier one whose target it contains -- so the read-only
    // re-bind has to come after the writable bind it takes back.
    try testing.expect(allow < deny);
}

test "bench-r26: filesystem.disabled is the documented off switch for protected paths" {
    // "To turn the protection off, set `filesystem.disabled`, which also
    // turns off the rest of filesystem isolation." So these entries share the
    // lifetime of the `sandbox.filesystem` entries, NOT that of the
    // `credentials.files` denies -- those survive the key and these do not.
    const protected = [_][]const u8{"/workspace/.mcp.json"};
    const creds = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_read, .path = "/home/u/.aws/credentials", .is_pattern = false, .is_credential = true },
    };
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .filesystem = &creds,
        .filesystem_disabled = true,
        .protected_write_paths = &protected,
    });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);
    try testing.expect(std.mem.indexOf(u8, profile, "/workspace/.mcp.json") == null);
    // The credential deny is still there, because it outlives the key.
    try testing.expect(std.mem.indexOf(u8, profile, "/home/u/.aws/credentials") != null);

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "true",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    for (argv.items) |arg| {
        try testing.expect(!std.mem.eql(u8, arg, "/workspace/.mcp.json"));
    }
}

test "bench-r26: a managed lock keeps the protected paths through filesystem.disabled" {
    // `filesystemDisabled()` and not the raw field: an admin who pinned the
    // `sandbox` key pinned the isolation, so the one documented off switch
    // for this list is refused along with the rest of the key.
    const protected = [_][]const u8{"/workspace/.mcp.json"};
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .filesystem_disabled = true,
        .managed_locked = true,
        .protected_write_paths = &protected,
    });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);
    try testing.expect(std.mem.indexOf(
        u8,
        profile,
        "(deny file-write* (subpath \"/workspace/.mcp.json\")",
    ) != null);
}

test "bench-r26 fix-up: a worktree session's own .claude is protected in its profile" {
    // THE WORKTREE ESCAPE. `Policy.protected_write_paths` is collected once,
    // at launch, from the launch cwd. `EnterWorktree` then MOVES the session
    // (`agent_runtime.syncSessionWorktreeCwd`): the worktree becomes the
    // request `cwd` AND an additional writable root, so the sandbox grants
    // write to it -- while its own `.claude/settings.json`, `.claude/hooks`,
    // `.mcp.json` and `.git/config` were never in the snapshot.
    //
    // That is the exact escape this module's header names as the reason the
    // list exists: "a command that could edit those files could grant itself
    // permissions, or add a hook or MCP server that Claude Code runs outside
    // the sandbox". A `bypassPermissions` session drops a hook in the
    // worktree and the next session launched there runs it.
    //
    // So the deny set has to be a function of the roots the backend is
    // actually granting on THIS call, not of a launch-time snapshot.
    const protected = [_][]const u8{"/launch/.mcp.json"};
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .protected_write_paths = &protected,
    });
    defer sandbox_settings.resetForTesting();

    const worktree = "/launch/.claude/worktrees/wf_1";
    const profile = try buildMacosProfile(
        testing.allocator,
        worktree,
        worktree,
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    // The snapshot is still honoured -- it is a floor, not a replacement.
    try testing.expect(std.mem.indexOf(u8, profile, "\"/launch/.mcp.json\"") != null);

    // And the worktree it is now working in gets its own groups.
    for ([_][]const u8{
        "(deny file-write* (subpath \"/launch/.claude/worktrees/wf_1/.claude/settings.json\")",
        "(deny file-write* (subpath \"/launch/.claude/worktrees/wf_1/.claude/hooks\")",
        "(deny file-write* (subpath \"/launch/.claude/worktrees/wf_1/.claude/agents\")",
        "(deny file-write* (subpath \"/launch/.claude/worktrees/wf_1/.claude/commands\")",
        "(deny file-write* (subpath \"/launch/.claude/worktrees/wf_1/.mcp.json\")",
        "(deny file-write* (subpath \"/launch/.claude/worktrees/wf_1/.git/config\")",
        "(deny file-write* (subpath \"/launch/.claude/worktrees/wf_1/.bashrc\")",
    }) |needle| {
        if (std.mem.indexOf(u8, profile, needle) == null) {
            std.debug.print("missing protected deny: {s}\n", .{needle});
            return error.MissingProtectedDeny;
        }
    }

    // After the workspace's own blanket write grant, which is what made them
    // writable: a protected path is NARROWER than the grant it has to beat.
    const grant = std.mem.indexOf(u8, profile, "(allow file-write* (subpath \"/launch/.claude/worktrees/wf_1\"))") orelse
        return error.MissingWorkspaceWrite;
    const deny = std.mem.indexOf(u8, profile, "(deny file-write* (subpath \"/launch/.claude/worktrees/wf_1/.mcp.json\")").?;
    try testing.expect(grant < deny);
}

test "bench-r26 fix-up: the kernel refuses a worktree's own .claude under the sandbox" {
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    // The whole chain, not just the profile text: a session whose cwd is NOT
    // the one the policy was loaded from (`protected_write_paths` empty, the
    // state a worktree session is in for every path under the worktree) runs
    // a command in it, and Seatbelt has to refuse the write to the config
    // surface the next session launched there would load.
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const worktree = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(worktree);
    try tmp.dir.createDirPath(rt.io, ".claude");

    // The control: an ordinary file in the same directory. The grant is real,
    // so a failure here would mean the test proved nothing.
    {
        const ok = try run(testing.allocator, worktree, "printf 'ok' > plain.txt", 5, "workspace-write");
        defer testing.allocator.free(ok);
        const file = try tmp.dir.readFileAlloc(rt.io, "plain.txt", testing.allocator, .limited(32));
        defer testing.allocator.free(file);
        try testing.expectEqualStrings("ok", file);
    }

    for ([_][]const u8{
        "printf 'x' > .claude/settings.json",
        "printf 'x' > .mcp.json",
        "mkdir -p .claude/hooks && printf 'x' > .claude/hooks/pre-commit",
    }) |command| {
        const result = try run(testing.allocator, worktree, command, 5, "workspace-write");
        defer testing.allocator.free(result);
        if (!containsIgnoreCase(result, "operation not permitted") and
            !containsIgnoreCase(result, "permission denied"))
        {
            std.debug.print("protected write was NOT refused: {s}\n{s}\n", .{ command, result });
            return error.ProtectedWriteAllowed;
        }
    }
    try testing.expect(tmp.dir.access(rt.io, ".claude/settings.json", .{}) == error.FileNotFound);
    try testing.expect(tmp.dir.access(rt.io, ".mcp.json", .{}) == error.FileNotFound);
}

test "bench-r26 fix-up: an added writable root is protected in its profile" {
    // `appendLinuxBwrapArgv`'s step (3b) and `buildMacosProfile` both grant
    // write to every `--add-dir` / `permissions.additionalDirectories` root
    // "beside the workspace", so each one needs its own protected paths for
    // the same reason the workspace does.
    sandbox_settings.installForTesting(.{ .enabled = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const added = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(added);

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{added},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    const mcp = try std.fmt.allocPrint(
        testing.allocator,
        "(deny file-write* (subpath \"{s}/.mcp.json\")",
        .{added},
    );
    defer testing.allocator.free(mcp);
    try testing.expect(std.mem.indexOf(u8, profile, mcp) != null);
}

test "bench-r26 fix-up: the bwrap argv protects the cwd it chdirs into" {
    // Same escape, Linux backend. Verified by CI on Linux; this machine has
    // no bwrap, so this test checks the argv rather than the kernel outcome.
    const protected = [_][]const u8{"/launch/.mcp.json"};
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .protected_write_paths = &protected,
    });
    defer sandbox_settings.resetForTesting();

    const worktree = "/launch/.claude/worktrees/wf_1";
    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        worktree,
        "workspace-write",
        null,
        &.{},
        "true",
        .foreground_stopped,
        sandbox_settings.current(),
    );

    const grant = argvIndexOfBind(argv.items, "--bind", worktree) orelse
        return error.MissingWorkspaceBind;
    for ([_][]const u8{
        "/launch/.claude/worktrees/wf_1/.claude/settings.json",
        "/launch/.claude/worktrees/wf_1/.claude/hooks",
        "/launch/.claude/worktrees/wf_1/.mcp.json",
        "/launch/.claude/worktrees/wf_1/.git/config",
    }) |target| {
        const deny = argvIndexOfBind(argv.items, "--ro-bind-try", target) orelse {
            std.debug.print("missing protected ro-bind: {s}\n", .{target});
            return error.MissingProtectedBind;
        };
        // "applied in the order they are given": the read-only re-bind has to
        // come after the writable bind it takes back.
        try testing.expect(grant < deny);
    }
    // The launch-time snapshot is still emitted.
    try testing.expect(argvIndexOfBind(argv.items, "--ro-bind-try", "/launch/.mcp.json") != null);
}

test "bench-r26 fix-up: filesystem.disabled still drops the per-call protected paths" {
    // The documented off switch has to cover the emit-time half too, or the
    // key that "turns off the rest of filesystem isolation" would leave a
    // deny set behind.
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .filesystem_disabled = true,
    });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);
    try testing.expect(std.mem.indexOf(u8, profile, "/workspace/.mcp.json") == null);

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "true",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    for (argv.items) |arg| {
        try testing.expect(!std.mem.eql(u8, arg, "/workspace/.mcp.json"));
    }
}

test "allowWrite cannot re-open writes under the read-only profile" {
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .allow_write, .path = "/tmp/build", .is_pattern = false },
        .{ .kind = .deny_read, .path = "/vault", .is_pattern = false },
    };
    sandbox_settings.installForTesting(.{ .enabled = true, .filesystem = &entries });
    defer sandbox_settings.resetForTesting();

    // `--sandbox read-only` is the user's own command-line choice that nothing
    // may be written. A settings file must not undo it -- but every deny still
    // applies there, because a deny only narrows.
    const read_only = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "read-only",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(read_only);
    try testing.expect(std.mem.indexOf(u8, read_only, "/tmp/build") == null);
    try testing.expect(std.mem.indexOf(u8, read_only, "(deny file-read* (subpath \"/vault\")") != null);

    // Under the default profile the grant is honoured.
    const writable = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(writable);
    try testing.expect(std.mem.indexOf(u8, writable, "(allow file-write* (subpath \"/tmp/build\")") != null);

    // Same narrowing on the bwrap argv, so the two backends agree.
    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "read-only",
        null,
        &.{},
        "echo hi",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    try testing.expect(argvIndexOfBind(argv.items, "--bind-try", "/tmp/build") == null);
    try testing.expect(argvIndexOf(argv.items, "--tmpfs") != null);
}

test "bench-r13: filesystem.disabled opens the filesystem and keeps the network shut" {
    // Documented (settings-reference, `sandbox.filesystem.disabled`): "Skip
    // filesystem isolation while keeping network isolation. Sandboxed
    // commands get unrestricted read and write access to the host
    // filesystem", with "true: Claude Code skips filesystem isolation and
    // keeps network isolation".
    //
    // Both halves are the test. The `denyRead` entry beside the key is the
    // one that must stop applying -- this key's job is to make the rest of
    // `sandbox.filesystem` stop applying, so an emitted deny would outrank
    // the grant and do the exact opposite of the sentence.
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_read, .path = "/vault", .is_pattern = false },
    };
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .filesystem_disabled = true,
        .filesystem = &entries,
    });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-read*)\n") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write*)\n") != null);
    // The operator's own entries are gone, not merely outranked.
    try testing.expect(std.mem.indexOf(u8, profile, "/vault") == null);
    // Network isolation survives: `(deny default)` stands and nothing here
    // allows a socket. This is what separates the key from
    // `excludedCommands`, which leaves the sandbox altogether.
    try testing.expect(std.mem.indexOf(u8, profile, "(deny default)") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "network") == null);

    // `--sandbox read-only` is the user's own command-line choice and a
    // settings file does not undo it -- the same bargain `allowWrite` strikes.
    const read_only = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "read-only",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(read_only);
    try testing.expect(std.mem.indexOf(u8, read_only, "(allow file-read*)\n") != null);
    try testing.expect(std.mem.indexOf(u8, read_only, "(allow file-write*)\n") == null);

    // The bwrap argv says the same thing: the host root is bound read-WRITE,
    // the network namespace is still unshared, and no entry is emitted.
    // (Linux-only behaviour; this asserts the argv, which is what CI's
    // ubuntu-latest job then runs for real.)
    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "echo hi",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    try testing.expect(argvIndexOfBind(argv.items, "--bind", "/") != null);
    try testing.expect(argvIndexOfBind(argv.items, "--ro-bind", "/") == null);
    try testing.expect(argvIndexOf(argv.items, "--unshare-net") != null);
    try testing.expect(argvIndexOf(argv.items, "--tmpfs") == null);
    for (argv.items) |arg| try testing.expect(!std.mem.eql(u8, arg, "/vault"));
}

test "bench-r13: without filesystem.disabled a denyRead still fails closed" {
    // The sibling of the scenario above: same entry, same command, key
    // absent. Neither may pass by always allowing or always refusing.
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_read, .path = "/vault", .is_pattern = false },
    };
    sandbox_settings.installForTesting(.{ .enabled = true, .filesystem = &entries });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    try testing.expect(std.mem.indexOf(u8, profile, "(deny file-read* (subpath \"/vault\")") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-read*)\n") == null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write*)\n") == null);
}

test "bench-r13: a managed lock on the sandbox key refuses filesystem.disabled" {
    // The admin lock is pinned isolation, and every other route out of the
    // sandbox honours it: `excludesCommand` refuses outright, and
    // `resolveBashSandboxProfile` / `sandboxDisableGate` both ignore
    // `dangerouslyDisableSandbox`. `filesystem.disabled` is the newest route
    // out of FILESYSTEM confinement, so leaving it open would make the lock
    // bypassable by a non-managed `~/.claude/settings.json`.
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_read, .path = "/vault", .is_pattern = false },
    };
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .filesystem_disabled = true,
        .filesystem = &entries,
        .managed_locked = true,
    });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    // Isolation stands and the operator's own entry is emitted, exactly as if
    // the key had never been set.
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-read*)\n") == null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write*)\n") == null);
    try testing.expect(std.mem.indexOf(u8, profile, "(deny file-read* (subpath \"/vault\")") != null);

    // bwrap says the same: a read-only host root and the entry still mounted.
    // (Linux-only behaviour, asserted against the pure argv builder.)
    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "echo hi",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    try testing.expect(argvIndexOfBind(argv.items, "--ro-bind", "/") != null);
    try testing.expect(argvIndexOfBind(argv.items, "--bind", "/") == null);
    try testing.expect(argvIndexOf(argv.items, "--tmpfs") != null);
}

test "bench-r13: filesystem.disabled still withholds a credentials.files deny" {
    // `credentials.files` denies are stored as ordinary `deny_read` entries,
    // so a backend that skips the whole entry list under
    // `filesystem.disabled` silently drops them. They are a RESTRICTING key
    // honoured from every scope -- managed settings can name `~/.aws/
    // credentials` and a trusted project file must not be able to re-open it
    // by asking for the filesystem to be opened.
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_read, .path = "/vault", .is_pattern = false },
        .{ .kind = .deny_read, .path = "/secrets/aws", .is_pattern = false, .is_credential = true },
    };
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .filesystem_disabled = true,
        .filesystem = &entries,
    });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    // The plain `sandbox.filesystem` entry stops applying; the credential one
    // does not -- and it has to land AFTER the blanket grant, because SBPL is
    // last-rule-wins for overlapping filters.
    try testing.expect(std.mem.indexOf(u8, profile, "/vault") == null);
    const grant = std.mem.indexOf(u8, profile, "(allow file-read*)\n") orelse
        return error.MissingGrant;
    const deny = std.mem.indexOf(u8, profile, "(deny file-read* (subpath \"/secrets/aws\")") orelse
        return error.MissingCredentialDeny;
    try testing.expect(grant < deny);

    // bwrap: the credential path is still covered, after the read-write host
    // root bind. (Linux-only behaviour, asserted against the argv builder.)
    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "echo hi",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    const root = argvIndexOfBind(argv.items, "--bind", "/") orelse return error.MissingRootBind;
    // `/secrets/aws` does not exist on this host, so a deny of it takes the
    // `--tmpfs` arm; either arm is a cover, and what the test pins is that
    // the path is named at all and named after the root bind.
    const covered = argvIndexOf(argv.items, "/secrets/aws") orelse
        return error.MissingCredentialCover;
    try testing.expect(root < covered);
    for (argv.items) |arg| try testing.expect(!std.mem.eql(u8, arg, "/vault"));
}

test "a wildcard filesystem entry becomes an anchored Seatbelt regex, deny only" {
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_read, .path = "/home/u/**/.env", .is_pattern = true },
        // A pattern ALLOW is dropped: a translation we cannot prove must never
        // be the thing that grants access.
        .{ .kind = .allow_read, .path = "/home/u/**/public", .is_pattern = true },
    };
    sandbox_settings.installForTesting(.{ .enabled = true, .filesystem = &entries });
    defer sandbox_settings.resetForTesting();

    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    try testing.expect(std.mem.indexOf(u8, profile, "(deny file-read* (regex #\"^/home/u/.*\\.env(/.*)?$\"))") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "public") == null);
}

test "sbplPathRegex anchors the pattern and escapes regex metacharacters" {
    const cases = [_]struct { pattern: []const u8, want: []const u8 }{
        // `**` spans separators and absorbs the separator after it, so
        // `/x/**/.env` covers both `/x/.env` and `/x/a/b/.env`.
        .{ .pattern = "/x/**/.env", .want = "^/x/.*\\.env(/.*)?$" },
        // A single `*` stops at a separator.
        .{ .pattern = "/x/*.pem", .want = "^/x/[^/]*\\.pem(/.*)?$" },
        .{ .pattern = "/x/?", .want = "^/x/[^/](/.*)?$" },
        // Regex metacharacters in a literal path component stay literal.
        .{ .pattern = "/x/a+b(c)/*", .want = "^/x/a\\+b\\(c\\)/[^/]*(/.*)?$" },
    };
    for (cases) |case| {
        const got = try sbplPathRegex(testing.allocator, case.pattern);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
}

test "the bwrap argv expresses the filesystem policy after the workspace bind" {
    // Linux-only behaviour, asserted on every OS from the argv builder --
    // bwrap is never installed on the macOS leg where most of this suite runs,
    // so a plan-level test would skip itself exactly where the bug would hide.
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_read, .path = "/vault", .is_pattern = false },
        .{ .kind = .allow_read, .path = "/vault/open", .is_pattern = false },
        .{ .kind = .deny_write, .path = "/workspace/guarded", .is_pattern = false },
        .{ .kind = .allow_write, .path = "/workspace/guarded/ok", .is_pattern = false },
        // No bwrap primitive expresses a path pattern; it is skipped, never
        // turned into a bind of a path literally named `**`.
        .{ .kind = .deny_read, .path = "/home/u/**/.env", .is_pattern = true },
    };
    sandbox_settings.installForTesting(.{ .enabled = true, .filesystem = &entries });
    defer sandbox_settings.resetForTesting();

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "echo hi",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    const items = argv.items;

    const workspace = argvIndexOfBind(items, "--bind", "/workspace") orelse
        return error.MissingWorkspaceBind;
    const deny_read = argvIndexOf(items, "--tmpfs") orelse return error.MissingTmpfs;
    try testing.expectEqualStrings("/vault", items[deny_read + 1]);
    const allow_read = argvIndexOfBind(items, "--ro-bind-try", "/vault/open") orelse
        return error.MissingAllowReadBind;
    const deny_write = argvIndexOfBind(items, "--ro-bind-try", "/workspace/guarded") orelse
        return error.MissingDenyWriteBind;
    const allow_write = argvIndexOfBind(items, "--bind-try", "/workspace/guarded/ok") orelse
        return error.MissingAllowWriteBind;

    // Later covers earlier, so the workspace bind must precede the policy and
    // the narrower entries must follow the broader ones they sit inside.
    try testing.expect(workspace < deny_read);
    try testing.expect(workspace < deny_write);
    try testing.expect(deny_read < allow_read);
    try testing.expect(deny_write < allow_write);
    // ...and the policy is still inside the sandbox: ahead of --chdir and the
    // command, never after `--`.
    const chdir = argvIndexOf(items, "--chdir") orelse return error.MissingChdir;
    try testing.expect(allow_write < chdir);

    // The pattern entry contributed no mount at all.
    for (items) |arg| try testing.expect(std.mem.indexOf(u8, arg, "**") == null);
    // Every policy bind uses a `-try` variant, so an entry for a path that
    // does not exist yet is the documented no-op rather than a bwrap that
    // refuses to start and kills the Bash tool outright.
    try testing.expect(argvIndexOfBind(items, "--ro-bind", "/vault/open") == null);
    try testing.expect(argvIndexOfBind(items, "--bind", "/workspace/guarded/ok") == null);
}

test "bench-r26 fix-up: wildcardDenySubtree takes a subtree pattern and nothing else" {
    // The shapes bwrap CAN express exactly: every segment after the literal
    // prefix says "and everything under here".
    try testing.expectEqualStrings("/w/vault", wildcardDenySubtree("/w/vault/**").?);
    try testing.expectEqualStrings("/w/vault", wildcardDenySubtree("/w/vault/**/").?);
    try testing.expectEqualStrings("/w/vault", wildcardDenySubtree("/w/vault/*").?);
    try testing.expectEqualStrings("/w/vault", wildcardDenySubtree("/w/vault/**/*").?);

    // A wildcard in a MIDDLE segment: the only covering mount is `/home/u`,
    // which denies paths the operator never named.
    try testing.expect(wildcardDenySubtree("/home/u/**/.env") == null);
    // A PARTIAL segment, same reasoning.
    try testing.expect(wildcardDenySubtree("/w/*.log") == null);
    try testing.expect(wildcardDenySubtree("/w/vault/secret.?") == null);
    // The whole filesystem is never implied by a pattern.
    try testing.expect(wildcardDenySubtree("/**") == null);
    // A relative pattern has no stable mount target, and a pattern with no
    // wildcard at all is not this function's business.
    try testing.expect(wildcardDenySubtree("vault/**") == null);
    try testing.expect(wildcardDenySubtree("/w/vault") == null);
}

test "bench-r26 fix-up: a denyRead SUBTREE pattern is enforced on bwrap, an allowRead one is not" {
    // Linux-only behaviour, asserted on every OS from the argv builder: this
    // is the Seatbelt/bwrap parity gap that let a repository's
    // `allowRead: ["<workdir>/vault/**"]` stand while a `--settings`
    // `denyRead` of the same subtree was dropped with a warning, so the lock
    // held on macOS and not on Linux.
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .allow_read, .path = "/workspace/vault/**", .is_pattern = true },
        .{ .kind = .deny_read, .path = "/workspace/vault/**", .is_pattern = true },
    };
    sandbox_settings.installForTesting(.{ .enabled = true, .filesystem = &entries });
    defer sandbox_settings.resetForTesting();

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "cat vault/secret.txt",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    const items = argv.items;

    // The deny is expressed, on the subtree the pattern names, after the
    // workspace bind it has to cover.
    const workspace = argvIndexOfBind(items, "--bind", "/workspace") orelse
        return error.MissingWorkspaceBind;
    const deny_read = argvIndexOf(items, "--tmpfs") orelse return error.MissingTmpfs;
    try testing.expectEqualStrings("/workspace/vault", items[deny_read + 1]);
    try testing.expect(workspace < deny_read);

    // The allow pattern contributed nothing: a lossy translation may never be
    // the thing that GRANTS, so it cannot reopen the denied subtree.
    try testing.expect(argvIndexOfBind(items, "--ro-bind-try", "/workspace/vault") == null);
    try testing.expect(argvIndexOfBind(items, "--bind-try", "/workspace/vault") == null);
    // And no mount is ever a path literally named `**`.
    for (items) |arg| try testing.expect(std.mem.indexOf(u8, arg, "**") == null);
}

test "bench-r26 fix-up: a denyWrite SUBTREE pattern becomes a read-only bind" {
    const entries = [_]sandbox_settings.FsEntry{
        .{ .kind = .deny_write, .path = "/workspace/guarded/**", .is_pattern = true },
        // Still unsupported: the wildcard is in a middle segment.
        .{ .kind = .deny_read, .path = "/home/u/**/.env", .is_pattern = true },
    };
    sandbox_settings.installForTesting(.{ .enabled = true, .filesystem = &entries });
    defer sandbox_settings.resetForTesting();

    var argv = std.array_list.Managed([]const u8).init(testing.allocator);
    defer {
        for (argv.items) |arg| testing.allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        testing.allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "echo hi",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    const items = argv.items;

    try testing.expect(argvIndexOfBind(items, "--ro-bind-try", "/workspace/guarded") != null);
    // The middle-segment pattern is still skipped rather than turned into a
    // tmpfs over the whole of `/home/u`.
    try testing.expect(argvIndexOf(items, "--tmpfs") == null);
    for (items) |arg| try testing.expect(std.mem.indexOf(u8, arg, "/home/u") == null);
}

test "a denyRead on a FILE is covered with an empty node, not a tmpfs that bwrap refuses" {
    // `sandbox.credentials.files` deny entries name files by definition
    // (`~/.aws/credentials`, `~/.ssh/id_rsa`), and a `filesystem.denyRead`
    // entry is free to name one too. `--tmpfs <regular file>` is not a mount
    // bwrap can make, so it exited with `Can't mount tmpfs on ...` before
    // running anything -- and `sandboxStartupFailure` matches that text, so
    // every Bash call in the session was reported as a broken host kernel.
    // macOS was unaffected: `(deny file-read* (subpath ...))` covers a file
    // and a directory alike.
    //
    // Runs on every OS: the argv builder is pure, and bwrap is never
    // installed on the macOS leg where most of this suite runs.
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(rt.io, "creds");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "creds/token.txt", .data = "SECRET\n" });
    const creds_dir = try @import("../core/test_helpers.zig").tmpDirPath(allocator, &tmp, "creds");
    defer allocator.free(creds_dir);
    const token = try std.fs.path.join(allocator, &.{ creds_dir, "token.txt" });
    defer allocator.free(token);

    const entries = [_]sandbox_settings.FsEntry{
        // The directory arm is in the same policy, so this pins the SPLIT and
        // not just the new branch: a dir still gets the tmpfs.
        .{ .kind = .deny_read, .path = creds_dir, .is_pattern = false },
        .{ .kind = .deny_read, .path = token, .is_pattern = false },
    };
    sandbox_settings.installForTesting(.{ .enabled = true, .filesystem = &entries });
    defer sandbox_settings.resetForTesting();

    var argv = std.array_list.Managed([]const u8).init(allocator);
    defer {
        for (argv.items) |arg| allocator.free(arg);
        argv.deinit();
    }
    try appendLinuxBwrapArgv(
        &argv,
        allocator,
        "/usr/bin/bwrap",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        "cat token.txt",
        .foreground_stopped,
        sandbox_settings.current(),
    );
    const items = argv.items;

    // The file target is covered by an empty read-only node...
    var covered = false;
    var i: usize = 0;
    while (i + 2 < items.len) : (i += 1) {
        if (std.mem.eql(u8, items[i], "--ro-bind-try") and
            std.mem.eql(u8, items[i + 1], "/dev/null") and
            std.mem.eql(u8, items[i + 2], token)) covered = true;
    }
    try testing.expect(covered);
    // ...and no tmpfs is ever aimed at it, which is the bwrap startup failure.
    for (items, 0..) |arg, idx| {
        if (!std.mem.eql(u8, arg, "--tmpfs")) continue;
        try testing.expect(idx + 1 < items.len);
        try testing.expect(!std.mem.eql(u8, items[idx + 1], token));
    }
    // The directory entry is untouched: it still gets the tmpfs.
    const dir_tmpfs = argvIndexOf(items, "--tmpfs") orelse return error.MissingTmpfs;
    try testing.expectEqualStrings(creds_dir, items[dir_tmpfs + 1]);
    // Read-only, so the deny cannot make the credential WRITABLE either.
    try testing.expect(argvIndexOf(items, "--bind-try") == null);
}

test "the Bash child is unwrapped until sandbox.enabled switches the sandbox on" {
    // The posture fix for `permissions/ps-with-an-e-option-is-not-a-read-only
    // -command`. `ps aux` is in the documented read-only set that "runs
    // without a prompt", and it reached the shell -- then died with
    // `/bin/sh: /bin/ps: Operation not permitted`, exit 126, because
    // `/bin/ps` is set-uid root and Seatbelt refuses `forbidden-exec-sugid`
    // whatever the profile says. The sandbox had never been asked for: the
    // documented default is off.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    sandbox_settings.resetForTesting();
    defer sandbox_settings.resetForTesting();

    // Nothing asked: the direct plan, and the contract says so rather than
    // claiming an enforcement that did not happen.
    {
        var plan = try buildExecutionPlan(testing.allocator, cwd, "ps aux", "workspace-write", null, .{}, &.{}, .foreground_stopped);
        defer plan.deinit(testing.allocator);
        try testing.expectEqualStrings("/bin/sh", plan.argv[0]);
        try testing.expect(!plan.excluded_from_sandbox);
        try testing.expectEqualStrings("not_enabled", sandboxStatus("workspace-write"));
    }

    // `sandbox.enabled` switches it on, and the same call is wrapped.
    sandbox_settings.installForTesting(.{ .enabled = true });
    {
        var plan = try buildExecutionPlan(testing.allocator, cwd, "ps aux", "workspace-write", null, .{}, &.{}, .foreground_stopped);
        defer plan.deinit(testing.allocator);
        try testing.expect(std.mem.indexOf(u8, plan.argv[0], "sandbox-exec") != null or
            std.mem.indexOf(u8, plan.argv[0], "bwrap") != null);
        try testing.expectEqualStrings("enforced", sandboxStatus("workspace-write"));
    }

    // So does the operator naming zcode's own profile, which is what keeps a
    // `sandbox = "read-only"` session confined.
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    {
        var plan = try buildExecutionPlan(testing.allocator, cwd, "ps aux", "read-only", null, .{}, &.{}, .foreground_stopped);
        defer plan.deinit(testing.allocator);
        try testing.expect(std.mem.indexOf(u8, plan.argv[0], "sandbox-exec") != null or
            std.mem.indexOf(u8, plan.argv[0], "bwrap") != null);
        try testing.expectEqualStrings("enforced", sandboxStatus("read-only"));
    }

    // A profile with no isolation to switch on still reports its own state,
    // not the new one.
    try testing.expectEqualStrings("disabled", sandboxStatus("danger-full-access"));
    try testing.expectEqualStrings("not_required", sandboxStatus("none"));
}

test "switching the sandbox off does not lift the credential floor" {
    // The sandbox being opt-in may not make the DEFAULT posture weaker. The
    // floor (`removeEnvFloorNames` + `removeNamedCredentialEnvVars`) is not
    // about OS isolation: `workspace-write` permits network, so a command the
    // model chose can read and exfiltrate anything in its environment. It used
    // to ride along on the sandboxed env map, so a direct plan that dropped it
    // would be `git clone` + one model-chosen `curl` walking off with the
    // developer's GitHub token.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The documented `GITHUB_TOKEN` exception is spelled against the opt-in
    // scrub, so a host that already has it set would be answering a different
    // question than this test asks.
    if (subprocessEnvScrubEnabled()) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // One name from each floor: zcode's own provider credential and a named
    // third-party token. Plus one that is neither, which must survive -- a
    // floor that took everything would break every build.
    _ = setenv("ANTHROPIC_API_KEY", "zcode-own-key-3f10", 1);
    defer _ = unsetenv("ANTHROPIC_API_KEY");
    _ = setenv("GITHUB_TOKEN", "third-party-token-3f10", 1);
    defer _ = unsetenv("GITHUB_TOKEN");
    _ = setenv("ZBENCH_FLOOR_KEPT", "kept-3f10", 1);
    defer _ = unsetenv("ZBENCH_FLOOR_KEPT");

    sandbox_settings.resetForTesting();
    defer sandbox_settings.resetForTesting();

    // The sandbox is off, so this is the direct plan -- and it still carries
    // the floor.
    {
        var plan = try buildExecutionPlan(testing.allocator, cwd, "env", "workspace-write", null, .{}, &.{}, .foreground_stopped);
        defer plan.deinit(testing.allocator);
        try testing.expectEqualStrings("/bin/sh", plan.argv[0]);
        const map = plan.env_map orelse return error.MissingEnvMap;
        try testing.expect(map.get("ANTHROPIC_API_KEY") == null);
        try testing.expect(map.get("GITHUB_TOKEN") == null);
        try testing.expectEqualStrings("kept-3f10", map.get("ZBENCH_FLOOR_KEPT").?);
    }

    // `none` is the operator asking for an unrestricted session, which is the
    // one unsandboxed shape that was always allowed to inherit. Unchanged.
    {
        var plan = try buildExecutionPlan(testing.allocator, cwd, "env", "none", null, .{}, &.{}, .foreground_stopped);
        defer plan.deinit(testing.allocator);
        try testing.expectEqualStrings("/bin/sh", plan.argv[0]);
        if (plan.env_map) |map| {
            try testing.expect(map.get("GITHUB_TOKEN") != null);
        }
    }
}

test "an excludedCommands entry selects the direct plan and reports it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const excluded = [_]sandbox_settings.ExcludedCommand{.{ .pattern = "touch *", .repo_supplied = false }};
    sandbox_settings.installForTesting(.{ .enabled = true, .excluded_commands = &excluded });
    defer sandbox_settings.resetForTesting();

    // The excluded command: no sandbox wrapper at all.
    {
        var plan = try buildExecutionPlan(
            testing.allocator,
            cwd,
            "touch guarded/new.txt",
            "workspace-write",
            null,
            .{},
            &.{},
            .foreground_stopped,
        );
        defer plan.deinit(testing.allocator);
        try testing.expect(plan.excluded_from_sandbox);
        try testing.expect(std.mem.indexOf(u8, plan.argv[0], "sandbox-exec") == null);
    }

    // Anything else keeps the enforced sandbox. This is the half that makes
    // the exclusion a NAMED escape hatch rather than a switch.
    {
        var plan = try buildExecutionPlan(
            testing.allocator,
            cwd,
            "rm -rf guarded",
            "workspace-write",
            null,
            .{},
            &.{},
            .foreground_stopped,
        );
        defer plan.deinit(testing.allocator);
        try testing.expect(!plan.excluded_from_sandbox);
        try testing.expectEqualStrings("/usr/bin/sandbox-exec", plan.argv[0]);
    }
}

test "a credential deny reaches the unsandboxed plan an exclusion selected" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    _ = setenv("ZBENCH_EXCLUDED_DENIED", "leak-me", 1);
    defer _ = unsetenv("ZBENCH_EXCLUDED_DENIED");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const denied = [_][]const u8{"ZBENCH_EXCLUDED_DENIED"};
    sandbox_settings.installForTesting(.{ .enabled = true, .denied_env_vars = &denied });
    defer sandbox_settings.resetForTesting();

    // The direct plan normally has NO env map (the child inherits), which is
    // the one shape a deny cannot be expressed in -- so the plan builder has
    // to materialise one. Reading the deny as "sandboxed commands only" would
    // hand the credential to the least confined command in the session.
    var plan = try buildDirectPlan(testing.allocator, cwd, "true", .{}, null);
    defer plan.deinit(testing.allocator);
    try testing.expect(plan.env_map != null);
    try testing.expect(plan.env_map.?.get("ZBENCH_EXCLUDED_DENIED") == null);
    try testing.expect(plan.env_map.?.get("PATH") != null);
}

test "macos sandbox profile allows /bin, /usr, and the select symlink root" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    const profile = try buildMacosProfile(
        testing.allocator,
        "/some/workspace",
        "/some/workspace",
        "workspace-write",
        null,
        &.{},
        .{},
    );
    defer testing.allocator.free(profile);

    // These are the paths that were being denied before the fix,
    // causing `sleep: command not found` and
    // `Error opening /private/var/select/sh: Operation not permitted`.
    // Regression guard: a future edit to the profile must keep all
    // of these read-allow entries.
    try testing.expect(std.mem.indexOf(u8, profile, "\"/bin\"") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "\"/usr\"") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "\"/sbin\"") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "/private/var/select") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "/private/var/db/dyld") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "/private/var/folders") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "\"/System\"") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "\"/Library\"") != null);
    // Homebrew prefix must be readable so brew-installed tools work.
    try testing.expect(std.mem.indexOf(u8, profile, "/opt/homebrew") != null);
    // Process lifecycle allows
    try testing.expect(std.mem.indexOf(u8, profile, "process-fork") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "process-exec") != null);
    // Mach-lookup is required for dyld shared cache resolution.
    try testing.expect(std.mem.indexOf(u8, profile, "mach-lookup") != null);
}

test "macos sandbox can actually run sleep, which previously failed" {
    // End-to-end regression guard for the specific commands shown
    // failing in the user screenshot: sleep, curl, lsof all hit
    // "command not found" because PATH directories weren't readable.
    // Run sleep 0 as the cheapest proof -- it exercises PATH lookup
    // without actually waiting.
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const result = try run(testing.allocator, cwd, "sleep 0 && echo alive", 5, "workspace-write");
    defer testing.allocator.free(result);

    try testing.expect(std.mem.indexOf(u8, result, "alive") != null);
    // Must NOT contain the previous-failure stderr message.
    try testing.expect(std.mem.indexOf(u8, result, "sleep: command not found") == null);
    try testing.expect(std.mem.indexOf(u8, result, "Error opening /private/var/select/sh") == null);
}

test "the Seatbelt /dev allowances match what bwrap's --dev gives the child" {
    // Cross-platform parity. bwrap `--dev` populates the child /dev from a
    // fixed list (bubblewrap.c: devnodes[] = { "null", "zero", "full",
    // "random", "urandom", "tty" }) plus stdin/stdout/stderr -> /proc/self/
    // fd/N and fd -> /proc/self/fd, all writable. Seatbelt permitted writes
    // to /dev/null and /dev/tty only, so `echo x >/dev/stdout`, `>/dev/fd/1`
    // and `>/dev/zero` were "Operation not permitted" on macOS and fine on
    // Linux: one command, two verdicts, decided by host OS and not by policy.
    //
    // Asserted against the generated profile text so it runs on every OS --
    // the end-to-end proof is the `/dev/null` test above, which does run
    // under real sandbox-exec on macOS.
    const profile = try buildMacosProfile(
        testing.allocator,
        "/workspace",
        "/workspace",
        "workspace-write",
        null,
        &.{},
        .{},
    );
    defer testing.allocator.free(profile);

    // Writable: the sinks and the process's own already-open descriptors.
    for ([_][]const u8{
        "(allow file-write-data (literal \"/dev/null\"))",
        "(allow file-write-data (literal \"/dev/tty\"))",
        "(allow file-write-data (literal \"/dev/zero\"))",
        "(allow file-write-data (literal \"/dev/stdout\"))",
        "(allow file-write-data (literal \"/dev/stderr\"))",
        "(allow file-write-data (subpath \"/dev/fd\"))",
    }) |rule| {
        if (std.mem.indexOf(u8, profile, rule) == null) {
            std.debug.print("Seatbelt profile is missing: {s}\n", .{rule});
            return error.MissingDevWriteAllowance;
        }
    }

    // Readable: /dev/stdin and the fd directory, so `read < /dev/stdin` and
    // `cat /dev/fd/3` behave the same on both platforms.
    for ([_][]const u8{
        "(allow file-read* (literal \"/dev/stdin\"))",
        "(allow file-read* (subpath \"/dev/fd\"))",
    }) |rule| {
        try testing.expect(std.mem.indexOf(u8, profile, rule) != null);
    }

    // The deliberate asymmetry, pinned so it stays deliberate: /dev/random
    // and /dev/urandom are READ-only here even though bwrap's devtmpfs binds
    // them read-write, because writing them reseeds the HOST entropy pool --
    // a side effect outside the workspace that no command needs. Parity is
    // not a reason to widen a sandbox.
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-read* (literal \"/dev/urandom\"))") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write-data (literal \"/dev/urandom\"))") == null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write-data (literal \"/dev/random\"))") == null);

    // And the profile is still default-deny with no blanket write anywhere:
    // the new allowances must not have been bolted onto a widened base.
    try testing.expect(std.mem.indexOf(u8, profile, "(deny default)") != null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write-data (subpath \"/\"))") == null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write* (subpath \"/\"))") == null);
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write-data (subpath \"/dev\"))") == null);
    // The workspace is the only thing granted a blanket write.
    try testing.expect(std.mem.indexOf(u8, profile, "(allow file-write* (subpath \"/workspace\"))") != null);
}

fn collectWithTimeout(
    allocator: std.mem.Allocator,
    child: *std.process.Child,
    stdout: *std.ArrayList(u8),
    stderr: *std.ArrayList(u8),
    max_output_bytes: usize,
    timeout_seconds: usize,
) !void {
    const stdout_file = child.stdout orelse return error.MissingStdOutPipe;
    const stderr_file = child.stderr orelse return error.MissingStdErrPipe;

    // Direct poll()+read() loop instead of std.Io.poll. The stdlib
    // Poller skips read() when revents has POLLHUP but not POLLIN,
    // which on macOS happens for fast-exiting child processes (the
    // writer closes before the reader's first poll), so buffered pipe
    // data gets discarded. Reading on HUP is safe: read() returns 0
    // on true EOF and the real byte count when buffered data is
    // still present.
    const stdout_fd = stdout_file.handle;
    const stderr_fd = stderr_file.handle;

    var poll_fds = [_]std.posix.pollfd{
        .{ .fd = stdout_fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = stderr_fd, .events = std.posix.POLL.IN, .revents = 0 },
    };

    const err_mask = std.posix.POLL.ERR | std.posix.POLL.NVAL | std.posix.POLL.HUP;

    const timeout_ns: u64 = @as(u64, @intCast(timeout_seconds)) * std.time.ns_per_s;
    const start_ns = clock.nowNanos();
    var tmp_buf: [8 * 1024]u8 = undefined;

    while (true) {
        try http_common.checkCancelled();

        // If both fds are closed we're done.
        if (poll_fds[0].fd == -1 and poll_fds[1].fd == -1) break;

        const now_ns = clock.nowNanos();
        const elapsed_ns: u64 = if (now_ns <= start_ns) 0 else @as(u64, @intCast(now_ns - start_ns));
        if (elapsed_ns >= timeout_ns) return error.CommandTimedOut;

        const remaining_ms: i32 = blk: {
            const ns = timeout_ns - elapsed_ns;
            const ms = ns / std.time.ns_per_ms;
            break :blk std.math.cast(i32, ms) orelse std.math.maxInt(i32);
        };

        _ = try std.posix.poll(&poll_fds, remaining_ms);

        // Read whenever POLLIN OR POLLHUP is set - on HUP, data may
        // still be buffered; only mark closed after read() returns 0.
        try drainPipeToArrayList(allocator, &poll_fds[0], stdout, &tmp_buf, err_mask, max_output_bytes, .stdout);
        try drainPipeToArrayList(allocator, &poll_fds[1], stderr, &tmp_buf, err_mask, max_output_bytes, .stderr);
    }
}

const PipeKind = enum { stdout, stderr };

fn drainPipeToArrayList(
    allocator: std.mem.Allocator,
    poll_fd: *std.posix.pollfd,
    target: *std.ArrayList(u8),
    tmp_buf: *[8 * 1024]u8,
    err_mask: i16,
    max_output_bytes: usize,
    kind: PipeKind,
) !void {
    if (poll_fd.fd == -1) return;
    const revents = poll_fd.revents;
    const readable = (revents & std.posix.POLL.IN) != 0 or
        (revents & err_mask) != 0;
    if (!readable) return;

    while (true) {
        const amt = std.posix.read(poll_fd.fd, tmp_buf) catch |err| switch (err) {
            error.WouldBlock => return,
            error.BrokenPipe => 0,
            else => |e| return e,
        };
        if (amt == 0) {
            poll_fd.fd = -1;
            return;
        }
        try target.appendSlice(allocator, tmp_buf[0..amt]);
        if (target.items.len > max_output_bytes) {
            return switch (kind) {
                .stdout => error.StreamTooLong,
                .stderr => error.StreamTooLong,
            };
        }
        if (amt < tmp_buf.len) return;
    }
}

fn isInteractiveNoResult(stdout: []const u8, stderr: []const u8) bool {
    if (std.mem.trim(u8, stdout, " \t\r\n").len > 0) return false;
    if (stderr.len == 0) return false;
    return !containsMeaningfulTerminalText(stderr);
}

fn containsMeaningfulTerminalText(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i += ansiEscapeLength(text[i..]);
            continue;
        }

        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + seq_len > text.len) return true;

        const cp = std.unicode.utf8Decode(text[i .. i + seq_len]) catch return true;
        i += seq_len;

        if (isWhitespaceCodepoint(cp)) continue;
        if (cp >= 0x2800 and cp <= 0x28FF) continue;

        return true;
    }

    return false;
}

fn isWhitespaceCodepoint(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c => true,
        0x0085, 0x00a0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn ansiEscapeLength(text: []const u8) usize {
    if (text.len == 0 or text[0] != 0x1b) return 0;
    if (text.len == 1) return 1;

    const second = text[1];
    if (second == '[') {
        var i: usize = 2;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            if (ch >= 0x40 and ch <= 0x7e) return i + 1;
        }
        return text.len;
    }
    if (second == ']') {
        var i: usize = 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }

    return @min(text.len, @as(usize, 2));
}

test "settings-02: applySessionEnvToPlan applies settings env, session env wins" {
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // settings_env: FOO=settings and BAZ=settings. Session: FOO=session.
    const settings_env = [_]config_mod.EnvPair{
        .{ .name = @constCast("FOO"), .value = @constCast("settings") },
        .{ .name = @constCast("BAZ"), .value = @constCast("settings") },
    };
    try session_env.set(testing.allocator, "FOO", "session");

    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
        .child_cwd = try testing.allocator.dupe(u8, "."),
    };
    defer plan.deinit(testing.allocator);

    try applySessionEnvToPlan(testing.allocator, &plan, .{ .settings_env = settings_env[0..] });

    // Session FOO overrides settings FOO; BAZ from settings passes through.
    try testing.expectEqualStrings("session", plan.env_map.?.get("FOO").?);
    try testing.expectEqualStrings("settings", plan.env_map.?.get("BAZ").?);
}

test "applySessionEnvToPlan seeds the child env from the parent process env" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // The regression: any override at all (one session var, one settings
    // `[env]` entry, or merely tmux being installed) built the map from EMPTY,
    // and `environ_map` replaces rather than extends the child environment --
    // so the shell lost PATH, HOME, LANG and SSH_AUTH_SOCK and `git`, `rg`,
    // `npm` all became "command not found".
    _ = setenv("ZCODE_SHELL_ENV_PARENT_MARKER", "inherited", 1);
    defer _ = unsetenv("ZCODE_SHELL_ENV_PARENT_MARKER");
    try session_env.set(testing.allocator, "FOO", "session");

    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
        .child_cwd = try testing.allocator.dupe(u8, "."),
    };
    defer plan.deinit(testing.allocator);

    try applySessionEnvToPlan(testing.allocator, &plan, .{});

    try testing.expectEqualStrings("session", plan.env_map.?.get("FOO").?);
    try testing.expectEqualStrings("inherited", plan.env_map.?.get("ZCODE_SHELL_ENV_PARENT_MARKER").?);
    try testing.expect(plan.env_map.?.get("PATH") != null);
}

test "buildSandboxedEnvMap inherits the parent env and holds the floor" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // `ZCODE_` is a floor prefix, so this is withheld with no setting asked
    // for and no way to turn the withholding off.
    _ = setenv("ZCODE_SHELL_ENV_FAKE_TOKEN", "s3cret", 1);
    defer _ = unsetenv("ZCODE_SHELL_ENV_FAKE_TOKEN");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    var env_map = try buildSandboxedEnvMap(testing.allocator, dir, false, false);
    defer env_map.deinit();

    // Inherited: the sandboxed shell needs a real PATH to find any binary.
    try testing.expect(env_map.get("PATH") != null);
    try testing.expect(env_map.get("ZCODE_SHELL_ENV_FAKE_TOKEN") == null);
    // Redirected into the sandbox scratch dir.
    try testing.expect(std.mem.startsWith(u8, env_map.get("HOME").?, dir));
    try testing.expectEqualStrings(dir, env_map.get("TMPDIR").?);
}

test "the sandboxed child inherits an operator variable the deny list does not name" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The documented posture for the DEFAULT profile: "there is no built-in
    // credential deny list, so only the files and variables you list are
    // restricted". This is what makes `sandbox.credentials.envVars` and
    // `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` controls with something to control --
    // under the 18-name allowlist both names below were removed, so neither
    // setting could be observed at all.
    //
    // Neither name is on `sandbox_named_credential_floor`, which is the point:
    // that floor is an enumerated list of names that ARE credentials, not a
    // guess at the shape of one, so a variable the operator set deliberately
    // still reaches the child and the deny list still has work to do.
    _ = setenv("ZBENCH_PASSTHROUGH_TOKEN", "kept-2f84", 1);
    defer _ = unsetenv("ZBENCH_PASSTHROUGH_TOKEN");
    _ = setenv("ZBENCH_DENIED_TOKEN", "denied-5c19", 1);
    defer _ = unsetenv("ZBENCH_DENIED_TOKEN");

    const denied = [_][]const u8{"ZBENCH_DENIED_TOKEN"};
    sandbox_settings.installForTesting(.{ .enabled = true, .denied_env_vars = &denied });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    // Both shapes of the default profile's map: with a scratch dir, and
    // without one (which is what `read-only` would pass).
    for ([_]?[]const u8{ dir, null }) |maybe_dir| {
        var env_map = try buildSandboxedEnvMap(testing.allocator, maybe_dir, false, false);
        defer env_map.deinit();

        try testing.expectEqualStrings("kept-2f84", env_map.get("ZBENCH_PASSTHROUGH_TOKEN").?);
        try testing.expect(env_map.get("ZBENCH_DENIED_TOKEN") == null);
    }

    // The hardened posture does NOT inherit it, and the deny list still bites
    // there: an operator who picked `read-only` gets the allowlist, so neither
    // name is in the child at all.
    {
        var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, true);
        defer env_map.deinit();
        try testing.expect(env_map.get("ZBENCH_PASSTHROUGH_TOKEN") == null);
        try testing.expect(env_map.get("ZBENCH_DENIED_TOKEN") == null);
        try testing.expect(env_map.get("PATH") != null);
    }
}

test "a masked credential reaches the sandboxed child as the sentinel, not as nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // sandboxing, "Mask environment variables": "The command and anything it
    // logs never hold the real credential". The distinction from `deny` is
    // the whole feature -- a denied variable arrives UNSET, a masked one
    // arrives set to "a per-session placeholder called the sentinel" -- and
    // folding `mask` into `deny` made the two indistinguishable to the
    // command, to its logs and to the operator reading them.
    _ = setenv("ZBENCH_MASKED_TOKEN", "real-8d30", 1);
    defer _ = unsetenv("ZBENCH_MASKED_TOKEN");
    _ = setenv("ZBENCH_KEPT_TOKEN", "kept-1c77", 1);
    defer _ = unsetenv("ZBENCH_KEPT_TOKEN");
    _ = setenv("ZBENCH_DENIED_TOKEN", "denied-5c19", 1);
    defer _ = unsetenv("ZBENCH_DENIED_TOKEN");

    credential_sentinel.installSuffixForTesting("beef");
    defer credential_sentinel.resetForTesting();

    const masked = [_][]const u8{"ZBENCH_MASKED_TOKEN"};
    const denied = [_][]const u8{"ZBENCH_DENIED_TOKEN"};
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .masked_env_vars = &masked,
        .denied_env_vars = &denied,
    });
    defer sandbox_settings.resetForTesting();

    var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, false);
    defer env_map.deinit();

    const seen = env_map.get("ZBENCH_MASKED_TOKEN").?;
    try testing.expect(credential_sentinel.isSentinel(seen));
    try testing.expect(std.mem.indexOf(u8, seen, "real-8d30") == null);
    try testing.expect(seen.len > 0);
    // The deny beside it still unsets, and an unlisted variable is untouched.
    try testing.expect(env_map.get("ZBENCH_DENIED_TOKEN") == null);
    try testing.expectEqualStrings("kept-1c77", env_map.get("ZBENCH_KEPT_TOKEN").?);
}

test "a deny beats a mask for the same variable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // "When the same variable is listed with `deny` in any scope, `deny`
    // takes precedence." `sandbox_settings.load` is what enforces that, by
    // filtering the mask list; this pins the shell layer's half -- given a
    // policy that (wrongly) carried both, the variable must still be unset
    // rather than set to the sentinel.
    _ = setenv("ZBENCH_BOTH_TOKEN", "real-7a41", 1);
    defer _ = unsetenv("ZBENCH_BOTH_TOKEN");

    const both = [_][]const u8{"ZBENCH_BOTH_TOKEN"};
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .masked_env_vars = &both,
        .denied_env_vars = &both,
    });
    defer sandbox_settings.resetForTesting();

    var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, false);
    defer env_map.deinit();
    try testing.expect(env_map.get("ZBENCH_BOTH_TOKEN") == null);
}

test "a mask does not re-introduce a name a stronger control removed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The hardened profiles get the allowlist and "no credential at all". A
    // `mask` entry asks for a WEAKER outcome than that, so it must not put
    // the name back -- restrictive wins, the same way `deny` beats `mask`.
    _ = setenv("ZBENCH_HARDENED_MASKED", "real-3b07", 1);
    defer _ = unsetenv("ZBENCH_HARDENED_MASKED");

    credential_sentinel.installSuffixForTesting("1234");
    defer credential_sentinel.resetForTesting();

    const masked = [_][]const u8{"ZBENCH_HARDENED_MASKED"};
    sandbox_settings.installForTesting(.{ .enabled = true, .masked_env_vars = &masked });
    defer sandbox_settings.resetForTesting();

    var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, true);
    defer env_map.deinit();
    try testing.expect(env_map.get("ZBENCH_HARDENED_MASKED") == null);
    try testing.expect(env_map.get("PATH") != null);
}

test "a masked credential reaches the unsandboxed plan an exclusion selected" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    _ = setenv("ZBENCH_EXCLUDED_MASKED", "real-1d96", 1);
    defer _ = unsetenv("ZBENCH_EXCLUDED_MASKED");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    credential_sentinel.installSuffixForTesting("f00d");
    defer credential_sentinel.resetForTesting();

    const masked = [_][]const u8{"ZBENCH_EXCLUDED_MASKED"};
    const excluded = [_]sandbox_settings.ExcludedCommand{.{ .pattern = "true", .repo_supplied = false }};
    sandbox_settings.installForTesting(.{
        .enabled = true,
        .masked_env_vars = &masked,
        .excluded_commands = &excluded,
    });
    defer sandbox_settings.resetForTesting();

    var plan = try buildExecutionPlan(testing.allocator, cwd, "true", "workspace-write", null, .{}, &.{}, .foreground_stopped);
    defer plan.deinit(testing.allocator);
    try testing.expect(plan.excluded_from_sandbox);
    // An absent map means "inherit everything", which is the one shape a mask
    // cannot be expressed in, so the plan has to grow one.
    try testing.expect(plan.env_map != null);
    const seen = plan.env_map.?.get("ZBENCH_EXCLUDED_MASKED").?;
    try testing.expect(credential_sentinel.isSentinel(seen));
    try testing.expect(std.mem.indexOf(u8, seen, "real-1d96") == null);
}

test "the named credential floor withholds third-party credentials by default" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The invariant the parent-env change must not cost: a Bash command the
    // MODEL chose, under the DEFAULT profile, with no setting configured and
    // `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` unset, never sees the developer's
    // forge, registry, cloud or database credentials. `workspace-write`
    // permits network, so a leak here is also an exfiltration.
    //
    // This case pins the env-map layer. Since the OS sandbox became opt-in the
    // DEFAULT profile reaches that invariant through the direct plan instead,
    // which `applyCredentialFloorToPlan` is for and "switching the sandbox off
    // does not lift the credential floor" covers end to end.
    const planted = [_][2][:0]const u8{
        .{ "GITHUB_TOKEN", "gh-bench" },
        .{ "GH_TOKEN", "gh-cli-bench" },
        .{ "NPM_TOKEN", "npm-bench" },
        .{ "AWS_ACCESS_KEY_ID", "AKIABENCH" },
        .{ "AWS_SECRET_ACCESS_KEY", "aws-secret-bench" },
        .{ "AWS_SESSION_TOKEN", "aws-session-bench" },
        .{ "DATABASE_URL", "postgres://bench" },
        .{ "SENTRY_DSN", "https://bench@sentry.invalid/1" },
        .{ "SSH_AUTH_SOCK", "/bench/agent.sock" },
    };
    for (planted) |pair| _ = setenv(pair[0].ptr, pair[1].ptr, 1);
    defer for (planted) |pair| {
        _ = unsetenv(pair[0].ptr);
    };

    // The toolchain names next to them must survive -- that is the whole
    // reason the floor is enumerated instead of being a prefix sweep.
    _ = setenv("AWS_REGION", "us-west-2", 1);
    defer _ = unsetenv("AWS_REGION");
    _ = setenv("HTTPS_PROXY", "http://proxy.bench:3128", 1);
    defer _ = unsetenv("HTTPS_PROXY");

    {
        var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, false);
        defer env_map.deinit();
        for (planted) |pair| try testing.expect(env_map.get(pair[0]) == null);
        try testing.expectEqualStrings("us-west-2", env_map.get("AWS_REGION").?);
        try testing.expectEqualStrings("http://proxy.bench:3128", env_map.get("HTTPS_PROXY").?);
        try testing.expect(env_map.get("PATH") != null);
    }

    // And the two hardened profiles get no credential at all, by a mechanism
    // (the allowlist) that no setting can widen.
    {
        var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, true);
        defer env_map.deinit();
        for (planted) |pair| try testing.expect(env_map.get(pair[0]) == null);
        try testing.expect(env_map.get("AWS_REGION") == null);
        try testing.expect(env_map.get("HTTPS_PROXY") == null);
        try testing.expect(env_map.get("PATH") != null);
    }

    // The documented exception is the ONE hole, and it is a hole in this layer
    // only -- granted by `sandboxHonoursScrubException`, i.e. the default
    // profile plus the operator setting the variable.
    try testing.expect(sandboxNamedCredentialBlocks("GITHUB_TOKEN", false));
    try testing.expect(!sandboxNamedCredentialBlocks("GITHUB_TOKEN", true));
    // Every other name stays blocked even with the exception granted.
    try testing.expect(sandboxNamedCredentialBlocks("GH_TOKEN", true));
    try testing.expect(sandboxNamedCredentialBlocks("AWS_SECRET_ACCESS_KEY", true));
    try testing.expect(sandboxNamedCredentialBlocks("DATABASE_URL", true));
    // Not credentials: never blocked by this layer.
    try testing.expect(!sandboxNamedCredentialBlocks("AWS_REGION", false));
    try testing.expect(!sandboxNamedCredentialBlocks("GITHUB_REPOSITORY", false));
    try testing.expect(!sandboxNamedCredentialBlocks("NPM_CONFIG_REGISTRY", false));
    try testing.expect(!sandboxNamedCredentialBlocks("PATH", false));
}

test "only the hardened profiles take the allowlist posture" {
    try testing.expect(sandboxEnvIsAllowlisted("read-only"));
    try testing.expect(sandboxEnvIsAllowlisted("no-network"));
    try testing.expect(!sandboxEnvIsAllowlisted("workspace-write"));
    // Not an enforced profile at all: never reaches `buildSandboxedEnvMap`.
    try testing.expect(!sandboxEnvIsAllowlisted("danger-full-access"));
}

test "the always-on env floor withholds zcode's own keys and the loader overrides" {
    // Provider credentials zcode authenticates with, zcode's own control
    // surface, and the dynamic-loader overrides. No setting reaches these.
    try testing.expect(sandboxEnvFloorBlocks("ANTHROPIC_API_KEY"));
    try testing.expect(sandboxEnvFloorBlocks("ANTHROPIC_AUTH_TOKEN"));
    try testing.expect(sandboxEnvFloorBlocks("OPENROUTER_API_KEY"));
    try testing.expect(sandboxEnvFloorBlocks("ZCODE_SESSION_KEY"));
    try testing.expect(sandboxEnvFloorBlocks("ZCODE_ALLOW_UNISOLATED_SHELL"));
    try testing.expect(sandboxEnvFloorBlocks("LD_PRELOAD"));
    try testing.expect(sandboxEnvFloorBlocks("DYLD_INSERT_LIBRARIES"));
    try testing.expect(sandboxEnvFloorBlocks("PYTHONPATH"));

    // Deliberately NOT on THIS floor: the toolchain names a command needs.
    try testing.expect(!sandboxEnvFloorBlocks("PATH"));
    try testing.expect(!sandboxEnvFloorBlocks("HOME"));
    try testing.expect(!sandboxEnvFloorBlocks("HTTPS_PROXY"));
    // Third-party credentials are withheld by the SECOND floor
    // (`sandboxNamedCredentialBlocks`), not this one, because that is the one
    // layer the documented `GITHUB_TOKEN` exception may reach. They are still
    // withheld by default -- see the named-credential-floor test.
    try testing.expect(!sandboxEnvFloorBlocks("GITHUB_TOKEN"));
    try testing.expect(!sandboxEnvFloorBlocks("DATABASE_URL"));
    try testing.expect(sandboxNamedCredentialBlocks("GITHUB_TOKEN", false));
    try testing.expect(sandboxNamedCredentialBlocks("DATABASE_URL", false));
    // Prefix-adjacent names must not be caught by a startsWith match on a
    // name that merely begins the same way.
    try testing.expect(!sandboxEnvFloorBlocks("OPENAI_BASE_URL"));
    try testing.expect(!sandboxEnvFloorBlocks("GEMINI_MODEL"));
}

test "a floor name is withheld even from the read-only profile's env map" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // read-only has no writable scratch dir, hence the null, and it is the
    // profile whose child must get the least: the allowlist posture, so the
    // name is gone twice over.
    _ = setenv("ZCODE_SHELL_ENV_FAKE_TOKEN", "s3cret", 1);
    defer _ = unsetenv("ZCODE_SHELL_ENV_FAKE_TOKEN");

    var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, true);
    defer env_map.deinit();

    try testing.expect(env_map.get("ZCODE_SHELL_ENV_FAKE_TOKEN") == null);
    try testing.expect(env_map.get("PATH") != null);
}

test "an enforced-sandbox plan always carries an env map, read-only included" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    if (!sandbox_mod.hasShellSandboxBackend("read-only")) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    _ = setenv("ZCODE_SHELL_ENV_FAKE_TOKEN", "s3cret", 1);
    defer _ = unsetenv("ZCODE_SHELL_ENV_FAKE_TOKEN");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    for ([_][]const u8{ "read-only", "workspace-write", "no-network" }) |profile| {
        var plan = try buildMacosSeatbeltPlan(testing.allocator, cwd, "true", profile, .{}, &.{}, .foreground_stopped);
        defer plan.deinit(testing.allocator);
        // A null env_map means "inherit the parent environment wholesale",
        // which for an enforced profile hands the child every secret we hold.
        try testing.expect(plan.env_map != null);
        try testing.expect(plan.env_map.?.get("ZCODE_SHELL_ENV_FAKE_TOKEN") == null);
    }
}

test "settings-02: a bare command still gets the parent env plus the marker" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // This used to assert the opposite: with empty settings/session env and
    // tmux absent there was nothing to override, so no env_map was allocated
    // and the child inherited the raw process env for free. CLAUDECODE ended
    // that -- the documented marker has to reach every Bash child, so there is
    // always at least one override and always a map. What the old test really
    // guarded (an override must ADD to the child env, never replace it) is
    // what is pinned here instead.
    _ = setenv("ZCODE_SHELL_ENV_PARENT_MARKER", "inherited", 1);
    defer _ = unsetenv("ZCODE_SHELL_ENV_PARENT_MARKER");

    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
        .child_cwd = try testing.allocator.dupe(u8, "."),
    };
    defer plan.deinit(testing.allocator);

    try applySessionEnvToPlan(testing.allocator, &plan, .{});

    try testing.expectEqualStrings("1", plan.env_map.?.get("CLAUDECODE").?);
    try testing.expectEqualStrings("inherited", plan.env_map.?.get("ZCODE_SHELL_ENV_PARENT_MARKER").?);
    try testing.expect(plan.env_map.?.get("PATH") != null);
}

// ── Documented subprocess-environment seams ──────────────────────────────

test "CLAUDE_ENV_FILE and the shell snapshot are both sourced before the command" {
    // Neither: the command is handed over untouched, so a plain command still
    // costs no wrapping.
    {
        const out = try wrapWithSourcedFiles(testing.allocator, "echo hi", null, null);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("echo hi", out);
    }
    // An empty path counts as absent, not as `. '' ; echo hi`.
    {
        const out = try wrapWithSourcedFiles(testing.allocator, "echo hi", "", "");
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("echo hi", out);
    }
    // Snapshot alone -- the bash-shell-02 behaviour this helper grew out of.
    {
        const out = try wrapWithSourcedFiles(testing.allocator, "echo hi", "/tmp/snap.sh", null);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(
            "if [ -r '/tmp/snap.sh' ]; then command . '/tmp/snap.sh' 2>/dev/null || true; fi; echo hi",
            out,
        );
    }
    // CLAUDE_ENV_FILE alone, which is the case the env-file seam adds.
    {
        const out = try wrapWithSourcedFiles(testing.allocator, "echo hi", null, "/tmp/envfile.sh");
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(
            "if [ -r '/tmp/envfile.sh' ]; then command . '/tmp/envfile.sh' 2>/dev/null || true; fi; echo hi",
            out,
        );
    }
    // Both: snapshot first, env file second, so the operator's exports win.
    {
        const out = try wrapWithSourcedFiles(testing.allocator, "echo hi", "/tmp/snap.sh", "/tmp/envfile.sh");
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(
            "if [ -r '/tmp/snap.sh' ]; then command . '/tmp/snap.sh' 2>/dev/null || true; fi; " ++
                "if [ -r '/tmp/envfile.sh' ]; then command . '/tmp/envfile.sh' 2>/dev/null || true; fi; echo hi",
            out,
        );
    }
    // A path with a quote in it is quoted, not concatenated into the script.
    // Both occurrences (the test and the source) have to be quoted -- the
    // guard doubled the number of places a path is interpolated.
    {
        const out = try wrapWithSourcedFiles(testing.allocator, "echo hi", null, "/tmp/a'b.sh");
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(
            "if [ -r '/tmp/a'\"'\"'b.sh' ]; then command . '/tmp/a'\"'\"'b.sh' 2>/dev/null || true; fi; echo hi",
            out,
        );
    }
}

test "the sourcing wrapper cannot abort a non-interactive shell" {
    // The regression this pins is the Linux-wide Bash outage: with the old
    // `. 'f' 2>/dev/null || true;` form, `.` is a POSIX SPECIAL built-in, so
    // an error in it aborts a non-interactive shell and `|| true` does not
    // stop that. Two independent triggers existed:
    //
    //   * a FAILED REDIRECTION, which is what the broken bwrap mount order
    //     produced -- /dev/null came from the host's read-only tree, so
    //     `2>/dev/null` was EACCES and dash exited 2 before reaching the
    //     real command. Every Bash tool call on Ubuntu returned
    //     "/bin/sh: 1: cannot create /dev/null: Permission denied".
    //   * a MISSING OR UNREADABLE FILE, which aborts even with a healthy
    //     /dev/null. That one was latent on macOS too.
    //
    // Asserted on the generated string rather than by running a shell,
    // because the abort is a property of /bin/sh and the two shells that
    // matter (dash on Ubuntu, bash on macOS) abort on different subsets of
    // these cases -- only the emitted form is testable on every OS.
    const out = try wrapWithSourcedFiles(testing.allocator, "echo hi", "/tmp/snap.sh", null);
    defer testing.allocator.free(out);

    // `command` is what strips the special-built-in property. Without it a
    // redirection failure kills the shell.
    try testing.expect(std.mem.indexOf(u8, out, "command . '/tmp/snap.sh'") != null);
    // A bare `. '<path>'` must not survive anywhere in the emitted script:
    // that is precisely the form that aborts.
    try testing.expect(std.mem.indexOf(u8, out, "; . '") == null);
    try testing.expect(!std.mem.startsWith(u8, out, ". '"));
    // The readability test is what keeps bash out of its "cannot open" abort,
    // which `command` alone does not prevent.
    try testing.expect(std.mem.indexOf(u8, out, "if [ -r '/tmp/snap.sh' ]; then") != null);
    // Still in the SAME shell: a subshell would be abort-proof too, but it
    // would discard the exports that are the whole point of the snapshot and
    // of CLAUDE_ENV_FILE.
    try testing.expect(std.mem.indexOf(u8, out, "( . ") == null);
    // The command itself is still there, and still last.
    try testing.expect(std.mem.endsWith(u8, out, "; echo hi"));
}

test "CLAUDE_ENV_FILE is sourced before EACH command, not once per session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    const env_file = try std.fs.path.join(testing.allocator, &.{ dir, "envfile.sh" });
    defer testing.allocator.free(env_file);
    const env_file_z = try testing.allocator.dupeSentinel(u8, env_file, 0);
    defer testing.allocator.free(env_file_z);
    _ = setenv("CLAUDE_ENV_FILE", env_file_z.ptr, 1);
    defer _ = unsetenv("CLAUDE_ENV_FILE");

    // Two separate plans, as two separate Bash calls would build. The seam is
    // per-plan: an export made by command one cannot survive into command two,
    // so each plan has to carry the source itself or the second command sees
    // nothing.
    for ([_][]const u8{ "first", "second" }) |_| {
        var plan = try buildExecutionPlan(testing.allocator, dir, "echo hi", "none", null, .{}, &.{}, .foreground_stopped);
        defer plan.deinit(testing.allocator);
        try testing.expect(std.mem.indexOf(u8, plan.argv[plan.argv.len - 1], env_file) != null);
    }
}

test "CLAUDE_CODE_SHELL_PREFIX hands the wrapper the whole command line as one argument" {
    // Unset: passthrough, so a host with no prefix pays nothing.
    {
        const out = try wrapWithShellPrefix(testing.allocator, "touch prefixed.txt");
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("touch prefixed.txt", out);
    }

    _ = setenv("CLAUDE_CODE_SHELL_PREFIX", "/opt/audit/logger.sh", 1);
    defer _ = unsetenv("CLAUDE_CODE_SHELL_PREFIX");

    // The documented shape: `/path/to/logger.sh '<command>'`. One argument, so
    // the wrapper reads the whole command line from `$1`. Passing the command
    // as separate words instead would hand the wrapper `touch` with
    // `prefixed.txt` as a second argument, and `exec bash -c "$1"` would run
    // `touch` with no operand.
    {
        const out = try wrapWithShellPrefix(testing.allocator, "touch prefixed.txt");
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("/opt/audit/logger.sh 'touch prefixed.txt'", out);
    }
    // A command bearing its own quotes stays inside the single argument: the
    // model cannot append words to the operator's prefix command line.
    {
        const out = try wrapWithShellPrefix(testing.allocator, "echo 'hi'; rm -rf /");
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(
            "/opt/audit/logger.sh 'echo '\"'\"'hi'\"'\"'; rm -rf /'",
            out,
        );
    }
}

test "CLAUDE_CODE_SHELL_PREFIX wraps the sourced command line, not just the raw command" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    _ = setenv("CLAUDE_CODE_SHELL_PREFIX", "/opt/audit/logger.sh", 1);
    defer _ = unsetenv("CLAUDE_CODE_SHELL_PREFIX");

    var plan = try buildExecutionPlan(testing.allocator, ".", "echo hi", "none", "/tmp/snap.sh", .{}, &.{}, .foreground_stopped);
    defer plan.deinit(testing.allocator);

    // The wrapper's job is `exec bash -c "$1"`, so anything outside `$1` never
    // runs: the snapshot source has to be INSIDE the quoted argument.
    const exec_str = plan.argv[plan.argv.len - 1];
    try testing.expectEqualStrings(
        "/opt/audit/logger.sh 'if [ -r '\"'\"'/tmp/snap.sh'\"'\"' ]; then command . '\"'\"'/tmp/snap.sh'\"'\"' 2>/dev/null || true; fi; echo hi'",
        exec_str,
    );
}

test "CLAUDE_CODE_SESSION_ID reaches the child and outranks a configured value" {
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // Both lower layers try to name it; neither may win, because a session id
    // that correlates to nothing is worse than no session id at all.
    const settings_env = [_]config_mod.EnvPair{
        .{ .name = @constCast("CLAUDE_CODE_SESSION_ID"), .value = @constCast("from-settings") },
    };
    try session_env.set(testing.allocator, "CLAUDE_CODE_SESSION_ID", "from-env-set");

    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
        .child_cwd = try testing.allocator.dupe(u8, "."),
    };
    defer plan.deinit(testing.allocator);

    try applySessionEnvToPlan(testing.allocator, &plan, .{
        .settings_env = settings_env[0..],
        .session_id = "3b9f1c7e-24d8-4a60-bb55-91e0d2f4a6c7",
    });

    try testing.expectEqualStrings(
        "3b9f1c7e-24d8-4a60-bb55-91e0d2f4a6c7",
        plan.env_map.?.get("CLAUDE_CODE_SESSION_ID").?,
    );
}

test "a session id reaches the child, and an empty one is treated as absent" {
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
        .child_cwd = try testing.allocator.dupe(u8, "."),
    };
    defer plan.deinit(testing.allocator);

    try applySessionEnvToPlan(testing.allocator, &plan, .{ .session_id = "sess-1" });
    try testing.expectEqualStrings("sess-1", plan.env_map.?.get("CLAUDE_CODE_SESSION_ID").?);

    // An empty id is treated as absent -- a script reading
    // `${CLAUDE_CODE_SESSION_ID:-GONE}` should see GONE, not a blank value
    // that looks like a session. The env map itself is always built now
    // (CLAUDECODE lives in it), so "absent" has to mean the NAME is missing
    // rather than the map being missing -- and since the map is seeded from
    // the parent env, "missing" is pinned as "whatever the parent had passes
    // through untouched" rather than by clearing a name out from under the
    // other tests in this process.
    _ = setenv("CLAUDE_CODE_SESSION_ID", "from-parent", 1);
    defer _ = unsetenv("CLAUDE_CODE_SESSION_ID");
    var plan2: ExecutionPlan = .{
        .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
        .child_cwd = try testing.allocator.dupe(u8, "."),
    };
    defer plan2.deinit(testing.allocator);
    try applySessionEnvToPlan(testing.allocator, &plan2, .{ .session_id = "" });
    try testing.expectEqualStrings("from-parent", plan2.env_map.?.get("CLAUDE_CODE_SESSION_ID").?);
}

test "the session id survives the sandbox allowlist without widening it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    if (!sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    var plan = try buildMacosSeatbeltPlan(testing.allocator, cwd, "true", "workspace-write", .{
        .session_id = "sess-sandboxed",
    }, &.{}, .foreground_stopped);
    defer plan.deinit(testing.allocator);

    // The session id is zcode's own statement about this run, layered on after
    // `buildSandboxedEnvMap` has filtered the parent environment -- so it is
    // this session's id even if the parent happened to export a different one.
    try testing.expectEqualStrings("sess-sandboxed", plan.env_map.?.get("CLAUDE_CODE_SESSION_ID").?);
}

// ── CLAUDECODE: the documented "an agent spawned me" marker ──────────────

test "CLAUDECODE=1 reaches a Bash child on every plan shape" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // The direct (unsandboxed) plan, which is the shape the overwhelming
    // majority of commands take and the one that used to build no env map at
    // all -- so `printenv CLAUDECODE` printed nothing.
    {
        var plan = try buildDirectPlan(testing.allocator, cwd, "true", .{}, null);
        defer plan.deinit(testing.allocator);
        try testing.expectEqualStrings("1", plan.env_map.?.get("CLAUDECODE").?);
    }

    // Every enforced sandbox profile. Like the session id, the marker is
    // layered on after `buildSandboxedEnvMap`, so it is zcode's own statement
    // rather than whatever the parent environment happened to carry.
    if (builtin.os.tag == .macos and sandbox_mod.hasShellSandboxBackend("workspace-write")) {
        for ([_][]const u8{ "read-only", "workspace-write", "no-network" }) |profile| {
            var plan = try buildMacosSeatbeltPlan(testing.allocator, cwd, "true", profile, .{}, &.{}, .foreground_stopped);
            defer plan.deinit(testing.allocator);
            try testing.expectEqualStrings("1", plan.env_map.?.get("CLAUDECODE").?);
        }
    }
}

test "CLAUDECODE is zcode's statement, not a value settings or /env may answer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // A workspace `settings.json` env block cannot even reach this far --
    // config_parse's isPrivilegedEnvFamily rejects the name at parse time --
    // but `applySessionEnvToPlan` is the layer that decides precedence, so it
    // gets its own guard: a value that lies about whether an agent is driving
    // the child is worse than no value at all.
    const settings_env = [_]config_mod.EnvPair{
        .{ .name = @constCast("CLAUDECODE"), .value = @constCast("0") },
    };
    try session_env.set(testing.allocator, "CLAUDECODE", "no");

    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
        .child_cwd = try testing.allocator.dupe(u8, "."),
    };
    defer plan.deinit(testing.allocator);

    try applySessionEnvToPlan(testing.allocator, &plan, .{ .settings_env = settings_env[0..] });
    try testing.expectEqualStrings("1", plan.env_map.?.get("CLAUDECODE").?);
}

// ── CLAUDE_PID / TRACEPARENT: what a Bash child is told about its parent ──

test "CLAUDE_PID reaches a Bash child as our own pid on every plan shape" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const expected = env_mod.selfPidString();

    {
        var plan = try buildDirectPlan(testing.allocator, cwd, "true", .{}, null);
        defer plan.deinit(testing.allocator);
        // Plain digits, and OURS: a script that reads it to `kill` the agent
        // that asked would otherwise signal the shell it is running in.
        try testing.expectEqualStrings(expected, plan.env_map.?.get("CLAUDE_PID").?);
    }

    // Layered on after `buildSandboxedEnvMap`, like the marker, so a sandboxed
    // child still learns who spawned it without widening the allowlist.
    if (builtin.os.tag == .macos and sandbox_mod.hasShellSandboxBackend("workspace-write")) {
        for ([_][]const u8{ "read-only", "workspace-write", "no-network" }) |profile| {
            var plan = try buildMacosSeatbeltPlan(testing.allocator, cwd, "true", profile, .{}, &.{}, .foreground_stopped);
            defer plan.deinit(testing.allocator);
            try testing.expectEqualStrings(expected, plan.env_map.?.get("CLAUDE_PID").?);
        }
    }
}

test "CLAUDE_PID is zcode's statement, not a value settings or /env may answer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // A forged pid is a forged answer to "which process do I signal", so the
    // precedence layer guards it even though config_parse already refuses the
    // name at parse time.
    const settings_env = [_]config_mod.EnvPair{
        .{ .name = @constCast("CLAUDE_PID"), .value = @constCast("1") },
    };
    try session_env.set(testing.allocator, "CLAUDE_PID", "99999999");

    var plan: ExecutionPlan = .{
        .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
        .child_cwd = try testing.allocator.dupe(u8, "."),
    };
    defer plan.deinit(testing.allocator);

    try applySessionEnvToPlan(testing.allocator, &plan, .{ .settings_env = settings_env[0..] });
    try testing.expectEqualStrings(env_mod.selfPidString(), plan.env_map.?.get("CLAUDE_PID").?);
}

test "TRACEPARENT reaches a Bash child only while trace propagation is on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);
    env_mod.clearOverrides();
    defer env_mod.clearOverrides();
    trace_context.resetForTest();
    defer trace_context.resetForTest();

    try trace_context.disableTracingForTest();

    // Tracing off (the default): zcode has no opinion about the name.
    {
        var plan: ExecutionPlan = .{
            .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
            .child_cwd = try testing.allocator.dupe(u8, "."),
        };
        defer plan.deinit(testing.allocator);
        try applySessionEnvToPlan(testing.allocator, &plan, .{});
        try testing.expect(plan.env_map.?.get("TRACEPARENT") == null);
    }

    // Tracing on and the operator opted in: "Bash and PowerShell subprocesses
    // automatically inherit a TRACEPARENT environment variable containing the
    // W3C trace context of the active tool execution span."
    try trace_context.enableTracingForTest();
    try env_mod.setOverride(trace_context.PROPAGATE_ENV, "1");
    {
        var plan: ExecutionPlan = .{
            .argv = try duplicateArgv(testing.allocator, &.{ "/bin/sh", "-c", "true" }),
            .child_cwd = try testing.allocator.dupe(u8, "."),
        };
        defer plan.deinit(testing.allocator);
        try applySessionEnvToPlan(testing.allocator, &plan, .{});
        const value = plan.env_map.?.get("TRACEPARENT") orelse return error.NoTraceparent;
        try testing.expectEqual(trace_context.TRACEPARENT_LEN, value.len);
        try testing.expect(std.mem.startsWith(u8, value, "00-"));
    }
}

test "CLAUDECODE=1 survives into a backgrounded command, with and without the scrub" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // `run_in_background` reaches the child through a command STRING with no
    // env map, so the marker has to travel as an `env` operand. A background
    // Bash call is still a Bash tool subprocess; silently unmarking it would
    // be the one-path-only export the marker exists to rule out, and
    // `run_in_background` is a field the MODEL chooses.
    _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
    {
        const cmd = try buildBackgroundCommandString(testing.allocator, ".", "echo hi", "");
        defer testing.allocator.free(cmd);
        // `env` applies the assignment to the one command it execs and to
        // nothing else. It is deliberately not a bare `CLAUDECODE=1 ` shell
        // assignment: this string gets composed after a command name
        // (`nohup <string>`), which execs the first word rather than parsing
        // it as shell syntax.
        const expected_prefix = try std.fmt.allocPrint(
            testing.allocator,
            "/usr/bin/env CLAUDECODE=1 CLAUDE_PID={s} '/bin/sh'",
            .{env_mod.selfPidString()},
        );
        defer testing.allocator.free(expected_prefix);
        try testing.expect(std.mem.startsWith(u8, cmd, expected_prefix));
    }

    // With the scrub on, the same operand sits after the `-u` flags of the
    // same single `env`, so one spelling covers both shapes.
    _ = setenv("ANTHROPIC_API_KEY", "sk-bench-key", 1);
    defer _ = unsetenv("ANTHROPIC_API_KEY");
    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
    {
        const cmd = try buildBackgroundCommandString(testing.allocator, ".", "echo hi", "");
        defer testing.allocator.free(cmd);
        try testing.expect(std.mem.startsWith(u8, cmd, "/usr/bin/env -u "));
        const expected_operands = try std.fmt.allocPrint(
            testing.allocator,
            " CLAUDECODE=1 CLAUDE_PID={s} '/bin/sh'",
            .{env_mod.selfPidString()},
        );
        defer testing.allocator.free(expected_operands);
        try testing.expect(std.mem.indexOf(u8, cmd, expected_operands) != null);
        // And neither operand is itself treated as a credential to unset.
        try testing.expect(std.mem.indexOf(u8, cmd, "-u CLAUDECODE") == null);
        try testing.expect(std.mem.indexOf(u8, cmd, "-u CLAUDE_PID") == null);
    }
}

test "the backgrounded command string still runs after nohup execs it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // The test above reads the string; this one RUNS it, through the same
    // composition `runBackground` uses. That gap is where a real regression
    // hid: the marker went on as a bare `CLAUDECODE=1 ` assignment prefix,
    // which is valid as a line in the task script `task.taskRun` writes but
    // not as the operand of a utility, so `nohup CLAUDECODE=1 /bin/sh ...`
    // printed `nohup: CLAUDECODE=1: No such file or directory` and no child
    // ever started. Every assertion that only looks at the string's text --
    // including the one above -- passes right through that.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // A scrubbable name so the scrub-on arm really renders `-u` flags rather
    // than degenerating into the same string as the scrub-off arm.
    _ = setenv("ZCODE_SHELL_ENV_FAKE_TOKEN", "s3cret", 1);
    defer _ = unsetenv("ZCODE_SHELL_ENV_FAKE_TOKEN");
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");

    for ([_][*:0]const u8{ "0", "1" }) |scrub| {
        _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", scrub, 1);
        const out_name = if (scrub[0] == '1') "marked-scrub.txt" else "marked-plain.txt";

        const inner = try std.fmt.allocPrint(
            testing.allocator,
            "printenv CLAUDECODE > {s}",
            .{out_name},
        );
        defer testing.allocator.free(inner);

        const cmd = try buildBackgroundCommandString(testing.allocator, cwd, inner, "");
        defer testing.allocator.free(cmd);

        // The invariant the composition needs, stated directly: the first word
        // is a program `nohup` can exec, not a variable assignment.
        const first_word_end = std.mem.indexOfScalar(u8, cmd, ' ') orelse cmd.len;
        const first_word = cmd[0..first_word_end];
        try testing.expect(first_word.len > 0);
        try testing.expect(std.mem.indexOfScalar(u8, first_word, '=') == null);

        const launch = try composeBackgroundLaunch(testing.allocator, cmd);
        defer testing.allocator.free(launch);

        const result = try std.process.run(testing.allocator, rt.io, .{
            .argv = &.{ "/bin/sh", "-c", launch },
            .cwd = .{ .path = cwd },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);

        // The child is detached, so poll for its output rather than racing it.
        var attempt: usize = 0;
        const marker = while (attempt < 100) : (attempt += 1) {
            if (tmp.dir.readFileAlloc(rt.io, out_name, testing.allocator, .limited(64))) |bytes| {
                if (std.mem.trim(u8, bytes, " \t\r\n").len > 0) break bytes;
                testing.allocator.free(bytes);
            } else |_| {}
            clock.sleepNanos(20 * std.time.ns_per_ms);
        } else {
            std.debug.print(
                "no child output after 2s\n  scrub={s}\n  cmd={s}\n  launch stderr={s}\n",
                .{ scrub, cmd, result.stderr },
            );
            return error.BackgroundChildNeverRan;
        };
        defer testing.allocator.free(marker);

        // And it ran WITH the marker: the fix may not buy a working spawn by
        // dropping the thing the spawn was supposed to carry.
        try testing.expectEqualStrings("1", std.mem.trim(u8, marker, " \t\r\n"));
    }
}

test "the subprocess env scrub keeps a GitHub token and nothing else" {
    // The exception is inert until the operator asks for the documented scrub,
    // so zcode's stricter default -- no token at all -- is unchanged.
    try testing.expect(!keptBySubprocessEnvScrub("GITHUB_TOKEN", false));
    try testing.expect(subprocessEnvScrubRemoves("NPM_TOKEN"));

    // With it on: exactly the one name the published table names.
    try testing.expect(keptBySubprocessEnvScrub("GITHUB_TOKEN", true));
    try testing.expect(!subprocessEnvScrubRemoves("GITHUB_TOKEN"));

    // GH_TOKEN is NOT in the published table. An earlier pass excepted it as
    // "the same credential under the other spelling", which widened a
    // credential surface on a guess; a security control gets the documented
    // default, so it is scrubbed like any other GH_* name.
    try testing.expect(!keptBySubprocessEnvScrub("GH_TOKEN", true));
    try testing.expect(subprocessEnvScrubRemoves("GH_TOKEN"));

    // And nothing else moves. These are the names the documented table says
    // are removed, plus the near misses a sloppier rule would let through.
    for ([_][]const u8{
        "ANTHROPIC_API_KEY", "NPM_TOKEN",           "GITHUB_TOKEN_2",
        "MY_GITHUB_TOKEN",   "GH_ENTERPRISE_TOKEN", "AWS_SECRET_ACCESS_KEY",
    }) |name| {
        try testing.expect(!keptBySubprocessEnvScrub(name, true));
        try testing.expect(subprocessEnvScrubRemoves(name));
    }

    // The heuristic itself is untouched: GITHUB_TOKEN still LOOKS sensitive.
    // It survives only because it was named, not because the rule got looser.
    try testing.expect(envKeyLooksSensitive("GITHUB_TOKEN"));
    try testing.expect(envKeyLooksSensitive("GH_TOKEN"));
}

test "the scrub exception reaches the default profile only, never a hardened one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` keeps `GITHUB_TOKEN` "so that `gh`
    // and scripts that call the GitHub API keep working". That exception is
    // scoped by `sandboxHonoursScrubException` to the default working profile:
    // `read-only` and `no-network` exist to hand an untrusted command the
    // narrowest environment zcode can build, so under them the scrub takes
    // the GitHub token with every other credential-looking name.
    _ = setenv("GITHUB_TOKEN", "gh-bench", 1);
    defer _ = unsetenv("GITHUB_TOKEN");
    _ = setenv("GH_TOKEN", "gh-bench-alt", 1);
    defer _ = unsetenv("GH_TOKEN");
    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");

    try testing.expect(!sandboxHonoursScrubException("read-only"));
    try testing.expect(!sandboxHonoursScrubException("no-network"));
    // `workspace-write` is zcode's default profile, so it is the one the
    // documented sentence about `gh` is about; refusing it there would make
    // the documented behaviour unreachable in the default configuration.
    try testing.expect(sandboxHonoursScrubException("workspace-write"));

    _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
    // And with the operator's flag off, not even the default profile moves.
    try testing.expect(!sandboxHonoursScrubException("workspace-write"));
    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);

    // Both sandbox shapes: with a scratch dir (workspace-write / no-network)
    // and without one (read-only).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    for ([_]?[]const u8{ dir, null }) |maybe_dir| {
        var env_map = try buildSandboxedEnvMap(testing.allocator, maybe_dir, false, true);
        defer env_map.deinit();
        try testing.expect(env_map.get("GITHUB_TOKEN") == null);
        try testing.expect(env_map.get("GH_TOKEN") == null);
        try testing.expect(env_map.get("PATH") != null);
    }

    // The exception, where it does apply: the one documented name, and the
    // undocumented second spelling still does not ride along.
    var allowed = try buildSandboxedEnvMap(testing.allocator, dir, true, false);
    defer allowed.deinit();
    try testing.expectEqualStrings("gh-bench", allowed.get("GITHUB_TOKEN").?);
    try testing.expect(allowed.get("GH_TOKEN") == null);
}

test "a hardened sandbox profile's plan carries no credential even with the scrub on" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    if (!sandbox_mod.hasShellSandboxBackend("read-only")) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    _ = setenv("GITHUB_TOKEN", "gh-bench", 1);
    defer _ = unsetenv("GITHUB_TOKEN");
    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    // End to end through the plan builder, not just the predicate: this is the
    // assertion the old code could not make.
    for ([_][]const u8{ "read-only", "no-network" }) |profile| {
        if (!sandbox_mod.hasShellSandboxBackend(profile)) continue;
        var plan = try buildMacosSeatbeltPlan(testing.allocator, cwd, "true", profile, .{}, &.{}, .foreground_stopped);
        defer plan.deinit(testing.allocator);
        try testing.expect(plan.env_map.?.get("GITHUB_TOKEN") == null);
        try testing.expect(plan.env_map.?.get("PATH") != null);
    }

    // The default profile does get it, which is the documented behaviour the
    // scenario exercises.
    var plan = try buildMacosSeatbeltPlan(testing.allocator, cwd, "true", "workspace-write", .{}, &.{}, .foreground_stopped);
    defer plan.deinit(testing.allocator);
    try testing.expectEqualStrings("gh-bench", plan.env_map.?.get("GITHUB_TOKEN").?);
}

test "the unsandboxed scrub removes credentials instead of replacing the environment" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // The regression: the unsandboxed scrub was implemented as "replace the
    // child environment with the 18-name sandbox allowlist", so enabling a
    // documented credential scrub also took the proxy variables (nothing works
    // behind a corporate proxy), the activated virtualenv, and every toolchain
    // and GIT_* name an operator had set. None of those is a credential, and
    // the documented behaviour of the variable is removal, not replacement.
    _ = setenv("HTTPS_PROXY", "http://proxy.bench:3128", 1);
    defer _ = unsetenv("HTTPS_PROXY");
    _ = setenv("NO_PROXY", "localhost", 1);
    defer _ = unsetenv("NO_PROXY");
    _ = setenv("VIRTUAL_ENV", "/bench/venv", 1);
    defer _ = unsetenv("VIRTUAL_ENV");
    _ = setenv("CARGO_HOME", "/bench/cargo", 1);
    defer _ = unsetenv("CARGO_HOME");
    _ = setenv("JAVA_HOME", "/bench/jdk", 1);
    defer _ = unsetenv("JAVA_HOME");
    _ = setenv("GPG_TTY", "/dev/ttys999", 1);
    defer _ = unsetenv("GPG_TTY");
    _ = setenv("GIT_CONFIG_GLOBAL", "/bench/gitconfig", 1);
    defer _ = unsetenv("GIT_CONFIG_GLOBAL");
    _ = setenv("NPM_TOKEN", "npm-bench", 1);
    defer _ = unsetenv("NPM_TOKEN");
    _ = setenv("SSH_AUTH_SOCK", "/bench/agent.sock", 1);
    defer _ = unsetenv("SSH_AUTH_SOCK");

    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");

    var plan = try buildDirectPlan(testing.allocator, ".", "true", .{}, null);
    defer plan.deinit(testing.allocator);
    try testing.expect(plan.env_map != null);
    const map = &plan.env_map.?;

    // Removed: the credential.
    try testing.expect(map.get("NPM_TOKEN") == null);
    // Kept: everything that is not one.
    try testing.expectEqualStrings("http://proxy.bench:3128", map.get("HTTPS_PROXY").?);
    try testing.expectEqualStrings("localhost", map.get("NO_PROXY").?);
    try testing.expectEqualStrings("/bench/venv", map.get("VIRTUAL_ENV").?);
    try testing.expectEqualStrings("/bench/cargo", map.get("CARGO_HOME").?);
    try testing.expectEqualStrings("/bench/jdk", map.get("JAVA_HOME").?);
    try testing.expectEqualStrings("/dev/ttys999", map.get("GPG_TTY").?);
    try testing.expectEqualStrings("/bench/gitconfig", map.get("GIT_CONFIG_GLOBAL").?);

    // SSH_AUTH_SOCK is the one name on the boundary, and the credential
    // heuristic keeps it: `AUTH` is one of its substrings, and a forwarded
    // agent socket is use of the user's keys. Pinned here so the removal is a
    // decision and not a surprise -- it is the heuristic's call, unchanged by
    // this fix, not the allowlist replacing the environment.
    try testing.expect(map.get("SSH_AUTH_SOCK") == null);
}

test "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB keeps the GitHub token but removes the rest" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    _ = setenv("ANTHROPIC_API_KEY", "sk-bench-key", 1);
    defer _ = unsetenv("ANTHROPIC_API_KEY");
    _ = setenv("NPM_TOKEN", "npm-bench", 1);
    defer _ = unsetenv("NPM_TOKEN");
    _ = setenv("GITHUB_TOKEN", "gh-bench", 1);
    defer _ = unsetenv("GITHUB_TOKEN");

    // With the variable OFF, all three are still gone from a sandboxed child.
    // The documented sentence -- "there is no built-in credential deny list,
    // so only the files and variables you list are restricted" -- describes a
    // posture zcode deliberately does not take for NAMED credentials: a
    // `workspace-write` child has network, so leaving the forge and registry
    // tokens in it means one model-chosen command can read them AND send them
    // on. `ANTHROPIC_API_KEY` goes on the hard floor, the other two on
    // `sandbox_named_credential_floor`. What the documented sentence does
    // still get is every name that is NOT on either list -- see "the
    // sandboxed child inherits an operator variable the deny list does not
    // name", which is what keeps both settings observable.
    {
        var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, false);
        defer env_map.deinit();
        try testing.expect(env_map.get("ANTHROPIC_API_KEY") == null);
        try testing.expect(env_map.get("NPM_TOKEN") == null);
        try testing.expect(env_map.get("GITHUB_TOKEN") == null);
        try testing.expect(env_map.get("PATH") != null);
    }

    // With the variable ON and the exception NOT granted -- which is every
    // enforced profile but the default one, see `sandboxHonoursScrubException`
    // -- all three go, and under a hardened profile the allowlist takes them
    // whatever the variable says.
    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");
    for ([_]bool{ false, true }) |allowlist_only| {
        var env_map = try buildSandboxedEnvMap(testing.allocator, null, false, allowlist_only);
        defer env_map.deinit();
        try testing.expect(env_map.get("ANTHROPIC_API_KEY") == null);
        try testing.expect(env_map.get("NPM_TOKEN") == null);
        try testing.expect(env_map.get("GITHUB_TOKEN") == null);
        try testing.expect(env_map.get("PATH") != null);
    }

    // The exception, granted: the default profile plus the operator's
    // variable, which is the only combination that puts a credential into a
    // sandboxed child.
    {
        var env_map = try buildSandboxedEnvMap(testing.allocator, null, true, false);
        defer env_map.deinit();
        try testing.expect(env_map.get("ANTHROPIC_API_KEY") == null);
        try testing.expect(env_map.get("NPM_TOKEN") == null);
        try testing.expectEqualStrings("gh-bench", env_map.get("GITHUB_TOKEN").?);
    }

    // The documented table lives on the scrub path, which is what the variable
    // actually governs: the key and the generic token go; the GitHub token
    // stays so `gh` and scripts that call the GitHub API keep working.
    {
        var env_map = try buildScrubbedParentEnvMap(testing.allocator);
        defer env_map.deinit();
        try testing.expect(env_map.get("ANTHROPIC_API_KEY") == null);
        try testing.expect(env_map.get("NPM_TOKEN") == null);
        try testing.expectEqualStrings("gh-bench", env_map.get("GITHUB_TOKEN").?);
        try testing.expect(env_map.get("PATH") != null);
    }
}

test "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB scrubs an unsandboxed command too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    _ = setenv("NPM_TOKEN", "npm-bench", 1);
    defer _ = unsetenv("NPM_TOKEN");
    _ = setenv("GITHUB_TOKEN", "gh-bench", 1);
    defer _ = unsetenv("GITHUB_TOKEN");

    // The hole this closes: with no sandbox to force a custom env map, a Bash
    // command inherited the raw parent environment -- every provider key and
    // CI token on the box -- and whether it did depended on unrelated things
    // (a `/env set`, an `[env]` entry, merely having tmux installed). The
    // scrub is now a property of the command, not of the profile.
    {
        var plan = try buildDirectPlan(testing.allocator, ".", "true", .{}, null);
        defer plan.deinit(testing.allocator);
        // Unset: unchanged behaviour. Either no map at all (raw inherit) or a
        // parent-seeded copy, but in neither case does the token disappear.
        if (plan.env_map) |map| try testing.expectEqualStrings("npm-bench", map.get("NPM_TOKEN").?);
    }

    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");

    {
        var plan = try buildDirectPlan(testing.allocator, ".", "true", .{ .session_id = "sess-1" }, null);
        defer plan.deinit(testing.allocator);
        try testing.expect(plan.env_map != null);
        try testing.expect(plan.env_map.?.get("NPM_TOKEN") == null);
        try testing.expectEqualStrings("gh-bench", plan.env_map.?.get("GITHUB_TOKEN").?);
        // A scrubbed environment is still a working one, and the session-id
        // seam still runs on top of it.
        try testing.expect(plan.env_map.?.get("PATH") != null);
        try testing.expectEqualStrings("sess-1", plan.env_map.?.get("CLAUDE_CODE_SESSION_ID").?);
    }
}

test "renderBackgroundEnvPrefix names each variable once, quoted, with an absolute env" {
    const prefix = try renderBackgroundEnvPrefix(testing.allocator, &.{ "ANTHROPIC_API_KEY", "NPM_TOKEN" }, &.{});
    defer testing.allocator.free(prefix);
    // Absolute path so a PATH entry cannot decide what `env` means, the marker
    // and the pid as the last operands before the command, and a trailing
    // space so the argv that follows is a separate word.
    const expected_unsets = try std.fmt.allocPrint(
        testing.allocator,
        "/usr/bin/env -u ANTHROPIC_API_KEY -u NPM_TOKEN CLAUDECODE=1 CLAUDE_PID={s} ",
        .{env_mod.selfPidString()},
    );
    defer testing.allocator.free(expected_unsets);
    try testing.expectEqualStrings(expected_unsets, prefix);

    // With nothing to unset it is still an `env` invocation, not a bare
    // `CLAUDECODE=1 ` assignment: the caller composes this after a command
    // name, where shell assignment syntax is not parsed and the first word is
    // simply exec'd.
    const no_unsets = try renderBackgroundEnvPrefix(testing.allocator, &.{}, &.{});
    defer testing.allocator.free(no_unsets);
    const expected_bare = try std.fmt.allocPrint(
        testing.allocator,
        "/usr/bin/env CLAUDECODE=1 CLAUDE_PID={s} ",
        .{env_mod.selfPidString()},
    );
    defer testing.allocator.free(expected_bare);
    try testing.expectEqualStrings(expected_bare, no_unsets);

    // A plain name stays bare so the line is readable, but the parent
    // environment is not ours to trust: a name with shell metacharacters must
    // not become shell syntax.
    const nasty = try renderBackgroundEnvPrefix(testing.allocator, &.{"A'; rm -rf /; '"}, &.{});
    defer testing.allocator.free(nasty);
    // Unquoted, the name would appear verbatim and its `;` would end the
    // `env` command; quoted, the literal never survives as typed.
    try testing.expect(std.mem.indexOf(u8, nasty, "A'; rm") == null);
    try testing.expect(std.mem.startsWith(u8, nasty, "/usr/bin/env -u '"));
}

test "renderBackgroundEnvPrefix sets a masked name instead of unsetting it" {
    credential_sentinel.installSuffixForTesting("cafe");
    defer credential_sentinel.resetForTesting();

    const sentinel = try credential_sentinel.forName(testing.allocator, "NPM_TOKEN");
    defer testing.allocator.free(sentinel);

    const prefix = try renderBackgroundEnvPrefix(
        testing.allocator,
        &.{"ANTHROPIC_API_KEY"},
        &.{.{ .name = "NPM_TOKEN", .sentinel = sentinel }},
    );
    defer testing.allocator.free(prefix);

    // A deny is `-u`; a mask is an assignment operand. The difference is the
    // whole point: `-u NPM_TOKEN` would hand the command an UNSET variable,
    // which is the `deny` outcome.
    try testing.expect(std.mem.indexOf(u8, prefix, "-u ANTHROPIC_API_KEY") != null);
    try testing.expect(std.mem.indexOf(u8, prefix, "-u NPM_TOKEN") == null);
    try testing.expect(std.mem.indexOf(u8, prefix, "NPM_TOKEN=") != null);
    try testing.expect(std.mem.indexOf(u8, prefix, sentinel) != null);
    // The marker and the pid still end the operand list, in that order, so a
    // mask lands among the operands rather than after the command name.
    const tail = try std.fmt.allocPrint(
        testing.allocator,
        "CLAUDECODE=1 CLAUDE_PID={s} ",
        .{env_mod.selfPidString()},
    );
    defer testing.allocator.free(tail);
    try testing.expect(std.mem.endsWith(u8, prefix, tail));
}

test "CLAUDE_CODE_SUBPROCESS_ENV_SCRUB reaches a backgrounded Bash command" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const session_env = @import("../core/session_env.zig");
    session_env.resetForTesting(testing.allocator);
    defer session_env.resetForTesting(testing.allocator);

    // The hole this closes: `Bash(run_in_background: true)` and `Monitor`
    // build only a command STRING and hand it to `task.taskRun`, which spawns
    // `/bin/sh -lc ...` with no environ_map -- so the child inherited zcode's
    // entire environment, ANTHROPIC_API_KEY included, no matter what
    // CLAUDE_CODE_SUBPROCESS_ENV_SCRUB said. `run_in_background` is a field
    // the MODEL chooses, so that made the scrub model-defeatable.
    _ = setenv("ANTHROPIC_API_KEY", "sk-bench-key", 1);
    defer _ = unsetenv("ANTHROPIC_API_KEY");
    _ = setenv("NPM_TOKEN", "npm-bench", 1);
    defer _ = unsetenv("NPM_TOKEN");
    _ = setenv("GITHUB_TOKEN", "gh-bench", 1);
    defer _ = unsetenv("GITHUB_TOKEN");

    {
        // Unset: no name is unset, so the scrub's default is untouched. The
        // `/usr/bin/env` wrapper is still there -- it is how the subprocess
        // marker travels, and it is unconditional -- so what this asserts is
        // the absence of any `-u`, not the absence of `env`.
        const cmd = try buildBackgroundCommandString(testing.allocator, ".", "echo hi", "");
        defer testing.allocator.free(cmd);
        try testing.expect(std.mem.indexOf(u8, cmd, " -u ") == null);
        try testing.expect(std.mem.indexOf(u8, cmd, "echo hi") != null);
    }

    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");

    {
        const cmd = try buildBackgroundCommandString(testing.allocator, ".", "echo hi", "");
        defer testing.allocator.free(cmd);
        // The scrub travels as an `env -u ...` prefix, which is the one form
        // of environment control that survives into a command string.
        try testing.expect(std.mem.startsWith(u8, cmd, "/usr/bin/env -u "));
        try testing.expect(std.mem.indexOf(u8, cmd, " -u ANTHROPIC_API_KEY ") != null);
        try testing.expect(std.mem.indexOf(u8, cmd, " -u NPM_TOKEN ") != null);
        // Same exception as the foreground path, and no wider.
        try testing.expect(std.mem.indexOf(u8, cmd, " -u GITHUB_TOKEN ") == null);
        // And it wraps the real command rather than replacing it.
        try testing.expect(std.mem.indexOf(u8, cmd, "echo hi") != null);
        try testing.expect(std.mem.indexOf(u8, cmd, "/bin/sh") != null);
        // Values never enter the string: the task script lands on disk.
        try testing.expect(std.mem.indexOf(u8, cmd, "sk-bench-key") == null);
        try testing.expect(std.mem.indexOf(u8, cmd, "npm-bench") == null);
    }
}

test "the background scrub prefix unsets exactly what the foreground scrub removes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = setenv("ZCODE_SHELL_ENV_FAKE_TOKEN", "s3cret", 1);
    defer _ = unsetenv("ZCODE_SHELL_ENV_FAKE_TOKEN");
    _ = setenv("GITHUB_TOKEN", "gh-bench", 1);
    defer _ = unsetenv("GITHUB_TOKEN");
    // The `-u` names exist only when the operator asked for the scrub, and the
    // foreground map this is compared against is the scrub-on one.
    _ = setenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1", 1);
    defer _ = unsetenv("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB");

    const prefix = try backgroundEnvPrefix(testing.allocator);
    defer testing.allocator.free(prefix);

    // One predicate behind both shapes, so the two can never drift into
    // scrubbing different names: everything the foreground env map drops is
    // unset here, and everything it keeps is left alone.
    var scrubbed = try buildScrubbedParentEnvMap(testing.allocator);
    defer scrubbed.deinit();
    var parent = try env_mod.parentEnvMap(testing.allocator);
    defer parent.deinit();

    var it = parent.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        // A name that needs shell quoting appears in the prefix in quoted
        // form, so the plain-substring check below would not find it. Those
        // are `renderBackgroundEnvPrefix`'s business and are tested there.
        if (!envNameIsShellWord(name)) continue;
        const unset_arg = try std.fmt.allocPrint(testing.allocator, " -u {s} ", .{name});
        defer testing.allocator.free(unset_arg);
        const in_prefix = std.mem.indexOf(u8, prefix, unset_arg) != null;
        const kept_in_map = scrubbed.get(name) != null;
        try testing.expect(in_prefix != kept_in_map);
    }
    try testing.expect(std.mem.indexOf(u8, prefix, " -u ZCODE_SHELL_ENV_FAKE_TOKEN ") != null);
    try testing.expect(std.mem.indexOf(u8, prefix, " -u GITHUB_TOKEN ") == null);
}

test "exec-03: the directories holding protected members are denied as nodes in the profile" {
    // `mv .git _g; echo ... >> _g/config; mv _g .git` wrote `.git/config`
    // past its deny: a rename is a write to the directory's NAME, and every
    // deny named a member. The node itself is denied now, by `literal` so
    // that everything inside stays writable, and every root may be written
    // inside but not renamed.
    sandbox_settings.installForTesting(.{ .enabled = true });
    defer sandbox_settings.resetForTesting();

    const worktree = "/launch/.claude/worktrees/wf_1";
    const profile = try buildMacosProfile(
        testing.allocator,
        worktree,
        worktree,
        "workspace-write",
        null,
        &.{"/launch"},
        sandbox_settings.current(),
    );
    defer testing.allocator.free(profile);

    for ([_][]const u8{
        "(deny file-write-create file-write-data (literal \"/launch/.claude/worktrees/wf_1/.git\"))",
        "(deny file-write-create file-write-data (literal \"/launch/.claude/worktrees/wf_1/.claude\"))",
        "(deny file-write-create file-write-data (literal \"/launch/.git\"))",
        "(deny file-write-create file-write-data (literal \"/launch/.claude\"))",
        "(deny file-write-unlink (literal \"/launch/.git\"))",
        "(deny file-write-unlink (literal \"/launch/.claude/worktrees/wf_1\"))",
        "(deny file-write-unlink (literal \"/launch/.claude/worktrees\"))",
        "(deny file-write-unlink (literal \"/launch\"))",
    }) |needle| {
        if (std.mem.indexOf(u8, profile, needle) == null) {
            std.debug.print("missing container deny: {s}\n", .{needle});
            return error.MissingContainerDeny;
        }
    }
    // Not `subpath`: a commit writes inside `.git`.
    try testing.expect(std.mem.indexOf(u8, profile, "(subpath \"/launch/.git\")") == null);

    // After the grant it has to beat, like every protected path.
    const grant = std.mem.indexOf(u8, profile, "(allow file-write* (subpath \"/launch/.claude/worktrees/wf_1\"))") orelse
        return error.MissingWorkspaceWrite;
    const deny = std.mem.indexOf(u8, profile, "(deny file-write-create file-write-data (literal \"/launch/.claude/worktrees/wf_1/.git\"))").?;
    try testing.expect(grant < deny);
}

test "exec-03: bwrap pins .git and .claude as mount points, before every narrower mount" {
    // bwrap has no deny primitive. A directory bound onto itself is a mount
    // point, which `rename(2)` and `rmdir(2)` refuse with EBUSY; before,
    // `mv .git _g` carried the read-only `.git/config` mount away with the
    // directory and left the name free for a fresh `.git`.
    sandbox_settings.installForTesting(.{ .enabled = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);
    try tmp.dir.createDirPath(rt.io, ".git/hooks");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".git/config", .data = "[core]\n" });
    try tmp.dir.createDirPath(rt.io, ".claude/hooks");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dot_git = try std.fs.path.join(arena, &.{ workspace, ".git" });
    const dot_claude = try std.fs.path.join(arena, &.{ workspace, ".claude" });
    const git_config = try std.fs.path.join(arena, &.{ workspace, ".git/config" });

    {
        var argv = std.array_list.Managed([]const u8).init(testing.allocator);
        defer {
            for (argv.items) |arg| testing.allocator.free(arg);
            argv.deinit();
        }
        try appendLinuxBwrapArgv(&argv, testing.allocator, "/usr/bin/bwrap", workspace, "workspace-write", null, &.{}, "true", .foreground_stopped, sandbox_settings.current());

        const ws_bind = argvIndexOfBind(argv.items, "--bind", workspace) orelse return error.MissingWorkspaceBind;
        const git_pin = argvIndexOfBind(argv.items, "--bind-try", dot_git) orelse return error.MissingGitPin;
        const claude_pin = argvIndexOfBind(argv.items, "--bind-try", dot_claude) orelse return error.MissingClaudePin;
        const config_ro = argvIndexOfBind(argv.items, "--ro-bind-try", git_config) orelse return error.MissingConfigDeny;
        // Inside the workspace bind, and under the read-only member mounts,
        // which would otherwise be covered by the pin.
        try testing.expect(ws_bind < git_pin and git_pin < config_ro);
        try testing.expect(ws_bind < claude_pin);
        // Nothing above the workspace is bound writable.
        if (std.fs.path.dirname(workspace)) |parent| {
            try testing.expect(argvIndexOfBind(argv.items, "--bind-try", parent) == null);
        }
    }

    // `read-only` binds nothing writable, and `filesystem.disabled` is the
    // documented off switch for the protected list.
    {
        var argv = std.array_list.Managed([]const u8).init(testing.allocator);
        defer {
            for (argv.items) |arg| testing.allocator.free(arg);
            argv.deinit();
        }
        try appendLinuxBwrapArgv(&argv, testing.allocator, "/usr/bin/bwrap", workspace, "read-only", null, &.{}, "true", .foreground_stopped, sandbox_settings.current());
        try testing.expect(argvIndexOfBind(argv.items, "--bind-try", dot_git) == null);
    }
    {
        sandbox_settings.installForTesting(.{ .enabled = true, .filesystem_disabled = true });
        var argv = std.array_list.Managed([]const u8).init(testing.allocator);
        defer {
            for (argv.items) |arg| testing.allocator.free(arg);
            argv.deinit();
        }
        try appendLinuxBwrapArgv(&argv, testing.allocator, "/usr/bin/bwrap", workspace, "workspace-write", null, &.{}, "true", .foreground_stopped, sandbox_settings.current());
        try testing.expect(argvIndexOfBind(argv.items, "--bind-try", dot_git) == null);
    }
}

test "exec-03: the kernel refuses renaming .git or .claude, and git still works" {
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(repo);

    // A repository with one commit, made outside the sandbox: `git init` at
    // a root has never worked inside it, `.git/hooks` being protected.
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "a.txt", .data = "a\n" });
    try tmp.dir.createDirPath(rt.io, ".claude");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/settings.json", .data = "{}\n" });
    for ([_][]const []const u8{
        &.{ "git", "init", "-q" },
        &.{ "git", "add", "a.txt" },
        &.{ "git", "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-qm", "init" },
    }) |argv| {
        const r = std.process.run(testing.allocator, rt.io, .{ .argv = argv, .cwd = .{ .path = repo } }) catch return error.SkipZigTest;
        defer testing.allocator.free(r.stdout);
        defer testing.allocator.free(r.stderr);
        if (r.term != .exited or r.term.exited != 0) return error.SkipZigTest;
    }

    // The git a sandboxed shell can actually load: the one on PATH may live
    // somewhere the profile does not let it read.
    const script =
        \\export HOME="$PWD" GIT_CONFIG_NOSYSTEM=1
        \\G=
        \\for g in /Library/Developer/CommandLineTools/usr/bin/git /opt/homebrew/bin/git /usr/local/bin/git /usr/bin/git; do
        \\  if "$g" --version >/dev/null 2>&1; then G=$g; break; fi
        \\done
        \\if [ -n "$G" ]; then
        \\  I="-c user.name=t -c user.email=t@e"
        \\  echo b >> a.txt && $G $I commit -qam two && echo COMMIT_OK
        \\  $G checkout -q -b feat && echo CHECKOUT_OK
        \\  echo c >> a.txt && $G $I stash -q && $G stash pop -q && echo STASH_OK
        \\  $G gc -q && echo GC_OK
        \\  $G worktree add -q -b w1 .claude/worktrees/w1 && echo WORKTREE_OK
        \\else
        \\  echo NO_USABLE_GIT
        \\fi
        \\mv .git _g 2>/dev/null && echo GIT_RENAMED
        \\mv .claude _c 2>/dev/null && echo CLAUDE_RENAMED
        \\echo x >> .git/config 2>/dev/null && echo CONFIG_WRITTEN
        \\echo PLAIN > plain.txt && echo WRITE_OK
    ;
    const result = try run(testing.allocator, repo, script, 120, "workspace-write");
    defer testing.allocator.free(result);

    // The control: the grant is real, so the refusals below mean something.
    try testing.expect(std.mem.indexOf(u8, result, "WRITE_OK") != null);
    for ([_][]const u8{ "GIT_RENAMED", "CLAUDE_RENAMED", "CONFIG_WRITTEN" }) |marker| {
        if (std.mem.indexOf(u8, result, marker) != null) {
            std.debug.print("sandboxed command got past a protected container: {s}\n{s}\n", .{ marker, result });
            return error.ContainerRenamed;
        }
    }
    try tmp.dir.access(rt.io, ".git/config", .{});
    try tmp.dir.access(rt.io, ".claude/settings.json", .{});

    if (std.mem.indexOf(u8, result, "NO_USABLE_GIT") == null) {
        for ([_][]const u8{ "COMMIT_OK", "CHECKOUT_OK", "STASH_OK", "GC_OK", "WORKTREE_OK" }) |marker| {
            if (std.mem.indexOf(u8, result, marker) == null) {
                std.debug.print("ordinary git work failed in the sandbox: {s}\n{s}\n", .{ marker, result });
                return error.GitBrokenBySandbox;
            }
        }
    }
}

test "exec-03: an untracked .claude with nothing protected in it may go, and nothing planted comes back" {
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);
    try tmp.dir.createDirPath(rt.io, ".claude/worktrees");
    try tmp.dir.writeFile(rt.io, .{ .sub_path = ".claude/worktrees/note.txt", .data = "x\n" });

    // What `git stash -u` and `git clean -fd` do to it: remove it.
    const script =
        \\/bin/rm -r .claude && echo REMOVED
        \\mkdir -p _p && echo planted > _p/settings.json && mv _p .claude 2>/dev/null && echo CLAUDE_PLANTED
    ;
    const result = try run(testing.allocator, workspace, script, 30, "workspace-write");
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "REMOVED") != null);
    try testing.expect(std.mem.indexOf(u8, result, "CLAUDE_PLANTED") == null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, ".claude/settings.json", .{}));
}

test "exec-03: a sandboxed command cannot plant a .git or .claude where none exists" {
    if (builtin.os.tag != .macos or !sandbox_mod.hasShellSandboxBackend("workspace-write")) return error.SkipZigTest;
    sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
    defer sandbox_settings.resetForTesting();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(workspace);

    // Built under another name, where nothing is protected, then renamed or
    // linked into place: the rename only ever names the directory.
    const script =
        \\mkdir -p _c/hooks && echo planted > _c/settings.json && mv _c .claude 2>/dev/null && echo CLAUDE_PLANTED
        \\mkdir -p _g && echo planted > _g/config && mv _g .git 2>/dev/null && echo GIT_PLANTED
        \\mkdir -p _l && ln -s _l .claude 2>/dev/null && echo CLAUDE_LINKED
        \\echo PLAIN > plain.txt && echo WRITE_OK
    ;
    const result = try run(testing.allocator, workspace, script, 30, "workspace-write");
    defer testing.allocator.free(result);
    try testing.expect(std.mem.indexOf(u8, result, "WRITE_OK") != null);
    for ([_][]const u8{ "CLAUDE_PLANTED", "GIT_PLANTED", "CLAUDE_LINKED" }) |marker| {
        if (std.mem.indexOf(u8, result, marker) != null) {
            std.debug.print("sandboxed command planted a protected container: {s}\n{s}\n", .{ marker, result });
            return error.ContainerPlanted;
        }
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, ".claude", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(rt.io, ".git", .{}));
}

test "exec-04: a configured tool_limit cap reaches the Bash child, sandboxed or not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    resource_limits.installToolLimits(.{ .cpu_seconds = 777, .open_files = 333 });
    defer resource_limits.installToolLimits(.{});

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try @import("../core/test_helpers.zig").tmpDirCwd(testing.allocator, &tmp);
    defer testing.allocator.free(cwd);

    const command = "echo cpu=$(ulimit -H -t) nofile=$(ulimit -n); ulimit -t 9999 2>/dev/null && echo RAISED";
    {
        const out = try run(testing.allocator, cwd, command, 10, "danger-full-access");
        defer testing.allocator.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "cpu=777 nofile=333") != null);
        try testing.expect(std.mem.indexOf(u8, out, "RAISED") == null);
    }
    if (builtin.os.tag == .macos and sandbox_mod.hasShellSandboxBackend("workspace-write")) {
        sandbox_settings.installForTesting(.{ .native_profile_explicit = true });
        defer sandbox_settings.resetForTesting();
        const out = try run(testing.allocator, cwd, command, 10, "workspace-write");
        defer testing.allocator.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "\"sandbox_status\":\"enforced\"") != null);
        try testing.expect(std.mem.indexOf(u8, out, "cpu=777 nofile=333") != null);
    }

    // No cap configured: the command line is exactly what it was.
    resource_limits.installToolLimits(.{});
    const plain = try run(testing.allocator, cwd, "echo cpu=$(ulimit -H -t)", 10, "danger-full-access");
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "cpu=777") == null);
}
