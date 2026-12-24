//! Automatic pre-edit checkpointing (repl-slash-01 / sessions-memory-06).
//!
//! `/rewind`'s "restore code" option, and `/session restore`, can only roll the
//! working tree back to a checkpoint that exists. Until this module, the only
//! things that ever wrote one were the two explicit user commands
//! (`/session checkpoint` and `zcode session checkpoint`), so for anyone who
//! had never typed those by hand the code-restore option was dead: it reported
//! "no checkpoint found to restore code from; rewound the conversation only."
//!
//! A checkpoint is now taken automatically, at most once per turn, the first
//! time that turn is about to run a tool that can change files on disk. That
//! is the point where a restore point is worth its cost: read-only turns pay
//! nothing, and a turn that edits ten files pays for one snapshot, not ten.
//!
//! The checkpoint records the history index of the user prompt that opened the
//! turn, so `/rewind` can resolve "the prompt I picked" to "the workspace as
//! it was before that prompt" instead of silently restoring the newest
//! checkpoint (see `handleRewindToHistoryIndexWithCode`).
//!
//! Shape of the state: the arm/disarm pair is process-global rather than
//! threaded through `ToolExecContext` -> `ToolExecutionRequest` -> each tool,
//! matching the existing `core/runtime.zig` singleton convention in this tree.
//! `cwd` and `session_id` are COPIED into fixed buffers rather than borrowed,
//! because the runtime's `session_id` is reallocated by a restore and the
//! borrow would dangle.

const std = @import("std");
const rt = @import("zcode_runtime");
const bundles = @import("bundles.zig");
const store_mod = @import("store.zig");
const env = @import("../core/env.zig");
const bash_security = @import("../tools/bash_security.zig");
const arg_parse = @import("../tools/arg_parse.zig");

/// Label every automatic checkpoint carries. Also the prune key: only
/// checkpoints the agent wrote itself are pruned, never a user's manual one.
pub const auto_label = "auto";

/// How many automatic checkpoints a session keeps. Older ones are deleted
/// oldest-first so per-turn snapshots stay bounded on disk.
pub const max_auto_checkpoints: usize = 20;

const max_cwd_bytes = 1024;
const max_session_id_bytes = 128;

const Armed = struct {
    store: *store_mod.Store,
    cwd_buf: [max_cwd_bytes]u8 = undefined,
    cwd_len: usize = 0,
    session_buf: [max_session_id_bytes]u8 = undefined,
    session_len: usize = 0,
    history_index: usize = 0,
    /// repl-slash-01: the thread that armed the turn. The slot is process
    /// global but belongs to exactly one turn, and a background agent runs on
    /// its own thread with `depth >= 1` -- it never arms or disarms, yet its
    /// tool calls reach `beforeTool` too. Without this, a background agent's
    /// first Write consumed the foreground turn's single snapshot (taken at an
    /// arbitrary point in that turn, possibly after its edits) and the
    /// foreground turn's own first edit then got none.
    owner: std.Thread.Id = 0,
    /// Set before the save runs, so a failing save is not retried on every
    /// subsequent tool call in the same turn.
    attempted: bool = false,

    fn cwd(self: *const Armed) []const u8 {
        return self.cwd_buf[0..self.cwd_len];
    }

    fn sessionId(self: *const Armed) []const u8 {
        return self.session_buf[0..self.session_len];
    }
};

var armed: ?Armed = null;
/// Guards every read and write of `armed`. `beforeTool` runs on whatever
/// thread the agent dispatching a tool happens to be, so the
/// test-and-set of `attempted` cannot be a plain load/store: two threads both
/// passing the check would both snapshot the same store.
var armed_mutex: std.Io.Mutex = .init;

/// `ZCODE_AUTO_CHECKPOINT=0|false|off|no` opts out. On by default: the whole
/// point of the feature is that the safety net is there without being asked
/// for.
pub fn enabled() bool {
    const raw = env.getenv("ZCODE_AUTO_CHECKPOINT") orelse return true;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return true;
    for ([_][]const u8{ "0", "false", "off", "no" }) |off| {
        if (std.ascii.eqlIgnoreCase(trimmed, off)) return false;
    }
    return true;
}

/// Open a turn. `history_index` is the index of the user prompt that started
/// it, which is what the rewind picker selects on. Oversized cwd/session id
/// (impossible in practice) simply leave the turn unarmed rather than
/// truncating to a wrong path.
pub fn arm(
    store: *store_mod.Store,
    cwd: []const u8,
    session_id: []const u8,
    history_index: usize,
) void {
    armed_mutex.lockUncancelable(rt.io);
    defer armed_mutex.unlock(rt.io);
    if (cwd.len == 0 or cwd.len > max_cwd_bytes) {
        armed = null;
        return;
    }
    if (session_id.len == 0 or session_id.len > max_session_id_bytes) {
        armed = null;
        return;
    }
    var next = Armed{
        .store = store,
        .history_index = history_index,
        .owner = std.Thread.getCurrentId(),
    };
    @memcpy(next.cwd_buf[0..cwd.len], cwd);
    next.cwd_len = cwd.len;
    @memcpy(next.session_buf[0..session_id.len], session_id);
    next.session_len = session_id.len;
    armed = next;
}

/// Close a turn. Idempotent.
pub fn disarm() void {
    armed_mutex.lockUncancelable(rt.io);
    defer armed_mutex.unlock(rt.io);
    armed = null;
}

pub fn isArmed() bool {
    armed_mutex.lockUncancelable(rt.io);
    defer armed_mutex.unlock(rt.io);
    return armed != null;
}

/// Shell commands that cannot change a file in the workspace. This is an
/// ALLOWLIST and the classification below is "mutating unless every stage of
/// the command line is on it" -- the inverse of asking a cue list whether a
/// command looks dangerous. `bash_security.isMutatingCommand` answers the
/// cue-list question, and for checkpointing it answered it wrong for the most
/// ordinary mutators there are: `npm install`, `make`, `cargo build`,
/// `python3 fix_all.py`, `patch -p1 -i x.diff`, `git stash`, `dd if=a of=b`
/// and `echo hi>out.txt` are all `safe` and match no cue, so a turn that
/// changed the tree through the shell got no pre-edit snapshot at all.
///
/// Deliberately conservative: anything not named here (every interpreter,
/// build tool, package manager and `./script`) counts as mutating. The cost of
/// a false positive is one cheap snapshot; the cost of a false negative is the
/// user's work.
///
/// `find` and `yq` were on this list and are not: both write. `yq -i` /
/// `yq --inplace` rewrites its input file, and `find` has `-delete`,
/// `-exec`/`-execdir` and `-fprint`. `bash_security.bannedSegmentReason`
/// normally refuses `find` before it runs, but `ZCODE_ALLOW_BASH_BANNED=1` is
/// documented in that very file as the escape hatch "for one-off power-user
/// scripts that genuinely need `find -delete`" -- and with it set,
/// `find . -delete` was classified read-only and took no snapshot.
const read_only_commands = [_][]const u8{
    ":",        "basename",  "bat",      "cat",
    "cd",       "cksum",     "cmp",      "column",
    "comm",     "cut",       "date",     "df",
    "diff",     "dirname",   "du",       "echo",
    "false",    "file",      "fgrep",    "egrep",
    "grep",     "groups",    "head",     "hostname",
    "id",       "jq",        "ls",       "md5",
    "md5sum",   "nl",        "od",       "popd",
    "printenv", "printf",    "ps",       "pushd",
    "pwd",      "readlink",  "realpath", "rg",
    "sha1sum",  "sha256sum", "shasum",   "sleep",
    "sort",     "stat",      "strings",  "tail",
    "test",     "tr",        "tree",     "true",
    "uname",    "uniq",      "uptime",   "wc",
    "which",    "whoami",    "xxd",
};

/// `git` subcommands that only read. Everything else (`add`, `commit`,
/// `checkout`, `stash`, `clean`, `restore`, `apply`, `worktree`, `config`, ...)
/// is treated as mutating.
const read_only_git_subcommands = [_][]const u8{
    "blame",         "branch",       "cat-file",   "check-attr", "check-ignore",
    "count-objects", "describe",     "diff",       "diff-index", "diff-tree",
    "for-each-ref",  "grep",         "help",       "log",        "ls-files",
    "ls-remote",     "ls-tree",      "merge-base", "name-rev",   "reflog",
    "rev-list",      "rev-parse",    "shortlog",   "show",       "show-ref",
    "status",        "symbolic-ref", "var",        "version",    "whatchanged",
};

/// Long-form flags that make an otherwise read-only command write a file,
/// matched as a prefix of the flag body: `--output`, `--output=f`,
/// `--output-file`, `--in-place`, `--inplace`, `--inplace=.bak`, `--write`.
///
/// These used to be space-delimited substrings of the whole segment, which
/// missed two shapes outright: `sort -oout.txt in.txt` (the cue was `" -o "`,
/// with a trailing space) and `yq --inplace` (the cue was `" --in-place"`,
/// which is not a substring of `--inplace`). `tokenIsWriteFlag` matches per
/// token instead.
const write_flag_bodies = [_][]const u8{ "output", "in-place", "inplace", "write" };

/// Non-command keys the shell tools' argument payload can carry
/// (`core/parse_helpers.argsToKvText` renders the whole call as `k=v;k=v`).
/// Used only to tell a sibling argument apart from the tail of a command
/// line that contained a `;`.
const shell_arg_keys = [_][]const u8{
    "command",    "description",       "timeout",
    "timeout_ms", "run_in_background", "dangerouslyDisableSandbox",
    "cwd",        "sandbox",           "shell",
};

fn firstToken(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    return trimmed[0..end];
}

/// True when `segment` is a `key=value` pair for one of the shell tools' own
/// arguments rather than a piece of a command line.
fn isShellArgPair(segment: []const u8) bool {
    const trimmed = std.mem.trim(u8, segment, " \t\r\n");
    const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse return false;
    const key = trimmed[0..eq];
    for (shell_arg_keys) |candidate| {
        if (std.mem.eql(u8, key, candidate)) return true;
    }
    return false;
}

/// True when `text` contains an output redirection that can create or
/// overwrite a file. `>&`-style fd duplication and `>/dev/null` are not
/// writes; everything else is, including the unspaced `echo hi>out.txt` form
/// the old cue list missed because it required a space before the `>`.
fn hasOutputRedirect(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '>') continue;
        var j = i + 1;
        while (j < text.len and (text[j] == '>' or text[j] == '|')) : (j += 1) {}
        if (j < text.len and text[j] == '&') continue; // `2>&1`
        while (j < text.len and (text[j] == ' ' or text[j] == '\t')) : (j += 1) {}
        const rest = text[j..];
        const target_end = std.mem.indexOfAny(u8, rest, " \t\r\n;|&") orelse rest.len;
        const target = rest[0..target_end];
        if (std.mem.eql(u8, target, "/dev/null")) continue;
        return true;
    }
    return false;
}

/// True when `token` is a flag that redirects a command's output into a file
/// or rewrites its input in place.
///
/// `-i` counts, which the old cue list refused to do on the grounds that it
/// means "ignore case" to `grep`/`sort`. That reasoning only held while no
/// allowlisted command took `-i` as "in place" -- `yq` did. Telling the two
/// apart needs per-command flag knowledge this classifier deliberately does
/// not have, so it over-fires: `grep -i needle` is now classified mutating.
/// That is the cheap mistake. A false positive is one extra snapshot, taken
/// BEFORE a command that changes nothing (so the restore point is, if
/// anything, more faithful); a false negative is the user's work.
fn tokenIsWriteFlag(token: []const u8) bool {
    if (token.len < 2 or token[0] != '-') return false;
    if (token[1] == '-') {
        const body = token[2..];
        for (write_flag_bodies) |cue| {
            if (std.mem.startsWith(u8, body, cue)) return true;
        }
        return false;
    }
    // A short flag, a cluster, or a flag with its value glued on (`-oout.txt`,
    // `-i.bak`). Where the flag letters end and the value begins is
    // per-command knowledge, so any `o`/`i` in the token decides it.
    for (token[1..]) |c| {
        if (c == 'o' or c == 'i') return true;
    }
    return false;
}

/// One stage of a command line (between `|`, `&&`, `||`, `;` or a newline).
fn segmentIsReadOnly(segment: []const u8) bool {
    var rest = std.mem.trim(u8, segment, " \t\r\n&");
    if (rest.len == 0) return true;

    var flag_tokens = std.mem.tokenizeAny(u8, rest, " \t\r\n");
    while (flag_tokens.next()) |token| {
        if (tokenIsWriteFlag(token)) return false;
    }

    // Skip `FOO=bar` environment-assignment prefixes: they change shell state,
    // not files. `FOO=bar rm x` still gets classified on `rm`.
    while (true) {
        const token = firstToken(rest);
        if (token.len == 0) return true;
        const eq = std.mem.indexOfScalar(u8, token, '=') orelse break;
        if (eq == 0) break;
        var k: usize = 0;
        var looks_like_assignment = true;
        while (k < eq) : (k += 1) {
            const c = token[k];
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) {
                looks_like_assignment = false;
                break;
            }
        }
        if (!looks_like_assignment) break;
        const offset = std.mem.indexOf(u8, rest, token).? + token.len;
        rest = std.mem.trim(u8, rest[offset..], " \t\r\n");
        if (rest.len == 0) return true;
    }

    const token = firstToken(rest);
    const name = std.fs.path.basename(token);
    if (name.len == 0) return false;

    if (std.mem.eql(u8, name, "git")) {
        const after = std.mem.trim(u8, rest[std.mem.indexOf(u8, rest, token).? + token.len ..], " \t\r\n");
        const sub = firstToken(after);
        // An option before the subcommand (`git -C dir ...`, `git -c k=v ...`)
        // moves the subcommand out of reach of this one-token look-ahead;
        // classify those as mutating rather than guessing.
        if (sub.len == 0 or sub[0] == '-') return false;
        for (read_only_git_subcommands) |candidate| {
            if (std.mem.eql(u8, sub, candidate)) return true;
        }
        return false;
    }

    for (read_only_commands) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// True when nothing `command` does can change a file in the workspace.
///
/// Fails closed in every ambiguous case: command substitution, process
/// substitution, an over-long command line and any unrecognised program all
/// count as mutating.
pub fn shellCommandIsReadOnly(command: []const u8) bool {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    if (trimmed.len == 0) return true;
    if (trimmed.len > 8 * 1024) return false;
    // Defense in depth against the shapes the structural analyzer recognises
    // (destructive commands, injection, obfuscation, an unparseable command
    // line). `.redirect_tool` and `.interactive` are excluded on purpose:
    // those verdicts mean "use the dedicated tool instead" and "this would
    // hang the shell" -- `grep`/`cat`/`find` are flagged `.redirect_tool` and
    // mutate nothing.
    const verdict = bash_security.analyzeCommand(trimmed);
    if (!verdict.safe and verdict.kind != .redirect_tool and verdict.kind != .interactive) return false;
    // A substitution can hide an arbitrary command inside a read-only-looking
    // one (`echo $(rm -rf out)`), and `$VAR` can expand to anything.
    for ([_][]const u8{ "$(", "`", "<(", ">(", "${" }) |cue| {
        if (std.mem.indexOf(u8, trimmed, cue) != null) return false;
    }
    if (hasOutputRedirect(trimmed)) return false;

    var i: usize = 0;
    var start: usize = 0;
    while (i < trimmed.len) {
        const two_byte = i + 1 < trimmed.len and
            ((trimmed[i] == '&' and trimmed[i + 1] == '&') or (trimmed[i] == '|' and trimmed[i + 1] == '|'));
        // `2>&1` / `>&2`: the `&` belongs to the redirection, not to a
        // `cmd & cmd` separator, so it does not start a new stage.
        const fd_dup = trimmed[i] == '&' and i > 0 and trimmed[i - 1] == '>';
        const one_byte = !fd_dup and
            (trimmed[i] == ';' or trimmed[i] == '|' or trimmed[i] == '\n' or trimmed[i] == '&');
        if (two_byte or one_byte) {
            if (!segmentIsReadOnly(trimmed[start..i])) return false;
            i += if (two_byte) 2 else 1;
            start = i;
            continue;
        }
        i += 1;
    }
    return segmentIsReadOnly(trimmed[start..]);
}

/// True when running `tool_name` with `tool_args` can change files in the
/// workspace, i.e. when a restore point is worth taking first.
///
/// Bash is classified by `shellCommandIsReadOnly`: mutating unless every
/// stage of the command line is a known read-only program, so `git status`
/// costs nothing while `npm install` and `echo hi>out.txt` are snapshotted.
/// An unparseable Bash call is treated as mutating (fail safe: an extra
/// snapshot is cheap, a missing one is not).
pub fn isMutatingTool(tool_name: []const u8, tool_args: []const u8) bool {
    const file_mutators = [_][]const u8{
        "Write",           "write",
        "file_write",      "Edit",
        "edit",            "file_edit",
        "MultiEdit",       "multi_edit",
        "file_multi_edit", "NotebookEdit",
        "notebook_edit",   "Move",
        "move",            "Copy",
        "copy",            "Delete",
        "delete",          "GitApply",
        "git_apply",       "GitCommit",
        "git_commit",
    };
    for (file_mutators) |candidate| {
        if (std.mem.eql(u8, tool_name, candidate)) return true;
    }

    const bash_names = [_][]const u8{ "Bash", "bash", "shell" };
    for (bash_names) |candidate| {
        if (!std.mem.eql(u8, tool_name, candidate)) continue;
        // `tool_args` is the `k=v;k=v` text `core/parse_helpers.argsToKvText`
        // produces, not raw JSON.
        const command = arg_parse.getArg(tool_args, "command") orelse return true;
        if (!shellCommandIsReadOnly(command)) return true;
        // `getArg` stops at the first top-level `;`, so `cd sub; rm -rf out`
        // extracts only `cd sub`. Re-scan the rest of the payload, skipping
        // the shell tool's own `k=v` arguments, so a mutation in the dropped
        // tail cannot slip past -- over-snapshotting costs one cheap
        // checkpoint, under-snapshotting costs the user's work.
        var tail = std.mem.splitScalar(u8, tool_args, ';');
        while (tail.next()) |piece| {
            if (isShellArgPair(piece)) continue;
            if (!shellCommandIsReadOnly(piece)) return true;
        }
        return false;
    }

    return false;
}

/// What `claimTurnSnapshot` hands back: a private copy of everything the save
/// needs, so the slot's mutex is not held across the (slow, filesystem-bound)
/// capture.
const Claim = struct {
    store: *store_mod.Store,
    cwd_buf: [max_cwd_bytes]u8 = undefined,
    cwd_len: usize = 0,
    session_buf: [max_session_id_bytes]u8 = undefined,
    session_len: usize = 0,
    history_index: usize = 0,
};

/// repl-slash-01: take the turn's one snapshot slot, atomically. Returns null
/// unless a turn is armed, THIS thread armed it, and nothing has claimed it
/// yet -- so a background agent's tool call (own thread, never armed) can
/// neither consume the foreground turn's snapshot nor race another thread
/// into a second `saveCheckpointAt` on the same store.
fn claimTurnSnapshot() ?Claim {
    armed_mutex.lockUncancelable(rt.io);
    defer armed_mutex.unlock(rt.io);
    const state = &(armed orelse return null);
    if (state.owner != std.Thread.getCurrentId()) return null;
    if (state.attempted) return null;
    state.attempted = true;

    var claim = Claim{ .store = state.store, .history_index = state.history_index };
    const cwd = state.cwd();
    @memcpy(claim.cwd_buf[0..cwd.len], cwd);
    claim.cwd_len = cwd.len;
    const session_id = state.sessionId();
    @memcpy(claim.session_buf[0..session_id.len], session_id);
    claim.session_len = session_id.len;
    return claim;
}

/// Called immediately before a tool runs. A no-op unless a turn is armed, the
/// feature is enabled, the tool can change files, and this turn has not
/// already snapshotted. Never fails the tool call: a checkpoint that cannot be
/// written is a degraded safety net, not a reason to refuse the edit.
pub fn beforeTool(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    tool_args: []const u8,
) void {
    if (!enabled()) return;
    if (!isMutatingTool(tool_name, tool_args)) return;

    var claim = claimTurnSnapshot() orelse return;
    const store = claim.store;
    const session_id = claim.session_buf[0..claim.session_len];
    var saved = bundles.saveCheckpointAt(
        allocator,
        store,
        claim.cwd_buf[0..claim.cwd_len],
        session_id,
        auto_label,
        claim.history_index,
    ) catch return;
    saved.deinit(allocator);

    bundles.pruneAutoCheckpoints(allocator, store, session_id, auto_label, max_auto_checkpoints) catch {};
}

const testing = std.testing;

test "isMutatingTool: file writers are mutating, readers are not" {
    try testing.expect(isMutatingTool("Write", "file_path=a"));
    try testing.expect(isMutatingTool("Edit", ""));
    try testing.expect(isMutatingTool("MultiEdit", ""));
    try testing.expect(isMutatingTool("NotebookEdit", ""));
    try testing.expect(!isMutatingTool("Read", "file_path=a"));
    try testing.expect(!isMutatingTool("Grep", "pattern=x"));
    try testing.expect(!isMutatingTool("WebFetch", "url=http://example.com"));
    try testing.expect(!isMutatingTool("TodoWrite", "todos=[]"));
}

test "isMutatingTool: Bash is classified by the command, not the tool name" {
    // Args arrive as the `k=v;k=v` text parse_helpers.argsToKvText produces.
    try testing.expect(!isMutatingTool("Bash", "command=git status"));
    try testing.expect(!isMutatingTool("Bash", "command=ls -la"));
    try testing.expect(isMutatingTool("Bash", "command=rm -rf build"));
    try testing.expect(isMutatingTool("Bash", "command=echo hi > out.txt"));
    // A `;` hides the mutation from the single-key extractor; the whole-payload
    // re-scan still catches it.
    try testing.expect(isMutatingTool("Bash", "command=cd sub; rm -rf out"));
    // No parseable command at all: fail safe and snapshot.
    try testing.expect(isMutatingTool("Bash", "no-key-here"));
}

test "arm/disarm toggles the armed state and rejects an empty session id" {
    disarm();
    try testing.expect(!isArmed());
    var fake_store: store_mod.Store = undefined;
    arm(&fake_store, "/tmp/x", "sess-1", 3);
    try testing.expect(isArmed());
    disarm();
    try testing.expect(!isArmed());
    arm(&fake_store, "/tmp/x", "", 3);
    try testing.expect(!isArmed());
}

test "beforeTool is a no-op when nothing is armed" {
    disarm();
    beforeTool(testing.allocator, "Write", "{}");
    try testing.expect(!isArmed());
}

// repl-slash-01 (reviewer follow-up): the cue-list classification called every
// one of these `safe`, so a turn that changed the tree through the shell got
// no pre-edit snapshot -- and a later Edit in the same turn then snapshotted
// an already-mutated tree. Classification is now an allowlist.
test "isMutatingTool: ordinary shell mutators that match no danger cue" {
    const mutating = [_][]const u8{
        "command=echo hi>out.txt",
        "command=echo hi>|out.txt",
        "command=npm install",
        "command=npm ci",
        "command=make",
        "command=make -j8 all",
        "command=python3 fix_all.py",
        "command=cargo build",
        "command=zig build",
        "command=patch -p1 -i x.diff",
        "command=git stash",
        "command=git clean -fd",
        "command=git checkout -- .",
        "command=dd if=a of=b",
        "command=tee out.txt",
        "command=./configure",
        "command=tar -xzf pkg.tgz",
        "command=sed -e s/a/b/ in.txt",
        "command=ls && npm install",
        "command=cat x | tee y",
        "command=echo $(rm -rf out)",
        "command=sort -o sorted.txt in.txt",
        "command=find . -name *.zig",
    };
    for (mutating) |args| {
        testing.expect(isMutatingTool("Bash", args)) catch |err| {
            std.debug.print("expected mutating: {s}\n", .{args});
            return err;
        };
    }

    // ...while genuine read-only shapes still cost nothing.
    const read_only = [_][]const u8{
        "command=git status",
        "command=git status --porcelain",
        "command=git diff",
        "command=git log --oneline -5",
        "command=ls -la",
        "command=cd sub",
        "command=grep -rn needle src",
        "command=cat README.md | head -20",
        // cli-repl-sessions-03: `find . -name *.zig` used to be listed here.
        // `find` left the allowlist because it writes (`-delete`, `-exec`,
        // `-fprint`), so it belongs in the mutating set above -- a tightening
        // of this classifier, not a weakening of this test.
        "command=wc -l src/main.zig 2>/dev/null",
        "command=echo hello",
        "command=git status;description=check the tree;timeout=120000",
    };
    for (read_only) |args| {
        testing.expect(!isMutatingTool("Bash", args)) catch |err| {
            std.debug.print("expected read-only: {s}\n", .{args});
            return err;
        };
    }
}

test "cli-repl-sessions-03: an allowlisted command that writes in place is mutating" {
    // A turn that ran `yq -i ... values.yaml` and then edited a file took its
    // one snapshot at the EDIT, i.e. after the yq write -- so `/rewind` to
    // that prompt restored a tree that still contained the yq change while
    // reporting "restored code and conversation to before the selected
    // prompt". `yq` and `find` are off the allowlist: both write.
    const mutating = [_][]const u8{
        "command=yq -i '.image.tag = \"v2\"' deploy/values.yaml",
        "command=yq --inplace '.a = 1' x.yaml",
        "command=yq --in-place '.a = 1' x.yaml",
        "command=find . -delete",
        "command=find . -name *.tmp -exec rm {} ;",
        "command=find build -type f -delete",
        // The unspaced forms the space-delimited cue list walked past.
        "command=sort -oout.txt in.txt",
        "command=sort -o=out.txt in.txt",
        "command=diff --output=patch.txt a b",
        // Deliberate over-fire: `-i` is "ignore case" to grep, but telling
        // that apart from `yq -i` needs per-command flag knowledge this
        // classifier does not have, and one spare snapshot is the cheap
        // mistake. Pinned here so the tradeoff is explicit, not accidental.
        "command=grep -i needle src",
    };
    for (mutating) |args| {
        testing.expect(isMutatingTool("Bash", args)) catch |err| {
            std.debug.print("expected mutating: {s}\n", .{args});
            return err;
        };
    }

    // Flags that merely look similar still cost nothing.
    const read_only = [_][]const u8{
        "command=git log --oneline -5",
        "command=jq -r .name package.json",
        "command=head -n 20 README.md",
        "command=wc -l src/main.zig",
        "command=git status --porcelain",
    };
    for (read_only) |args| {
        testing.expect(!isMutatingTool("Bash", args)) catch |err| {
            std.debug.print("expected read-only: {s}\n", .{args});
            return err;
        };
    }
}

test "cli-repl-sessions-03: tokenIsWriteFlag matches per token, not by spacing" {
    try testing.expect(tokenIsWriteFlag("-o"));
    try testing.expect(tokenIsWriteFlag("-oout.txt"));
    try testing.expect(tokenIsWriteFlag("-o=out.txt"));
    try testing.expect(tokenIsWriteFlag("-i"));
    try testing.expect(tokenIsWriteFlag("-i.bak"));
    try testing.expect(tokenIsWriteFlag("--inplace"));
    try testing.expect(tokenIsWriteFlag("--in-place"));
    try testing.expect(tokenIsWriteFlag("--output"));
    try testing.expect(tokenIsWriteFlag("--output=x"));
    try testing.expect(tokenIsWriteFlag("--output-file"));
    try testing.expect(tokenIsWriteFlag("--write"));

    try testing.expect(!tokenIsWriteFlag("-"));
    try testing.expect(!tokenIsWriteFlag("-l"));
    try testing.expect(!tokenIsWriteFlag("-rn"));
    try testing.expect(!tokenIsWriteFlag("-n20"));
    try testing.expect(!tokenIsWriteFlag("--oneline"));
    try testing.expect(!tokenIsWriteFlag("--porcelain"));
    try testing.expect(!tokenIsWriteFlag("out.txt"));
    try testing.expect(!tokenIsWriteFlag(""));
}

test "shellCommandIsReadOnly fails closed on anything it cannot recognise" {
    try testing.expect(shellCommandIsReadOnly(""));
    try testing.expect(shellCommandIsReadOnly("  ls   "));
    try testing.expect(!shellCommandIsReadOnly("mystery-tool --do-it"));
    try testing.expect(!shellCommandIsReadOnly("`rm -rf out`"));
    try testing.expect(!shellCommandIsReadOnly("cat ${f}"));
    // `2>&1` duplicates an fd and `>/dev/null` discards: neither writes a file.
    try testing.expect(shellCommandIsReadOnly("git diff 2>&1"));
    try testing.expect(shellCommandIsReadOnly("grep x y >/dev/null"));
}

/// repl-slash-01: a background agent runs `beforeTool` on its own thread and
/// never arms. It must not be able to consume the foreground turn's single
/// snapshot slot.
fn claimFromOtherThread(out: *bool) void {
    out.* = claimTurnSnapshot() != null;
}

test "repl-slash-01: only the arming thread can claim the turn's snapshot" {
    disarm();
    var fake_store: store_mod.Store = undefined;
    arm(&fake_store, "/tmp/x", "sess-1", 7);

    var other_claimed = true;
    const thread = try std.Thread.spawn(.{}, claimFromOtherThread, .{&other_claimed});
    thread.join();
    try testing.expect(!other_claimed);

    // The owning thread still has its slot, and only once.
    try testing.expect(claimTurnSnapshot() != null);
    try testing.expect(claimTurnSnapshot() == null);
    disarm();
}
