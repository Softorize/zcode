const std = @import("std");
const comptime_str = @import("comptime_str.zig");
const rt = @import("zcode_runtime");

/// In-process environment override map (sdk-headless-13).
///
/// zcode reads the real environment via libc getenv (below), which cannot be
/// mutated portably (no setenv on the hot path; the parent environ block is
/// effectively read-only for our purposes). The SDK control protocol's
/// `update_environment_variables` stdin message needs to refresh values at
/// runtime (the reference use is auth-token refresh, e.g.
/// CLAUDE_CODE_SESSION_ACCESS_TOKEN) so the running process -- not just child
/// subprocesses -- sees the new value. We satisfy that by keeping an in-process
/// override map that every env lookup consults BEFORE falling back to libc
/// getenv. Setting an override shadows the real value for all callers that go
/// through env.getenv / env.getOwned; it never touches the real process
/// environment.
///
/// Mutation happens only on the single-threaded stdin dispatch path, but other
/// threads may read concurrently, so the map is guarded by an Io.Mutex
/// (std.Thread.Mutex does not exist in this std build; see the project wiki).
var override_map: std.StringHashMapUnmanaged([]u8) = .empty;
var override_mutex: std.Io.Mutex = .init;

/// Set (or replace) an in-process override for `name`. Both key and value are
/// duped into the process arena (the std heap allocator); a replaced value is
/// freed. After this returns, getenv("name") returns `value` until clearOverrides
/// runs. The allocator is the long-lived process allocator (rt.gpa); the map
/// outlives any single request.
pub fn setOverride(name: []const u8, value: []const u8) !void {
    override_mutex.lockUncancelable(rt.io);
    defer override_mutex.unlock(rt.io);

    const gpa = rt.gpa;
    const gop = try override_map.getOrPut(gpa, name);
    if (gop.found_existing) {
        // Replace the value in place; the key is already owned.
        const new_value = try gpa.dupe(u8, value);
        gpa.free(gop.value_ptr.*);
        gop.value_ptr.* = new_value;
    } else {
        // New entry: own both key and value. Dupe the key only after the value
        // succeeds so a failed value dupe does not leave a dangling key.
        const new_value = try gpa.dupe(u8, value);
        errdefer gpa.free(new_value);
        const key_dup = try gpa.dupe(u8, name);
        gop.key_ptr.* = key_dup;
        gop.value_ptr.* = new_value;
    }
}

/// Read the override for `name`, or null if none. The returned slice borrows
/// the map's storage and must not be freed or retained across a clearOverrides.
pub fn getOverride(name: []const u8) ?[]const u8 {
    override_mutex.lockUncancelable(rt.io);
    defer override_mutex.unlock(rt.io);
    return override_map.get(name);
}

/// Drop all overrides and free their storage. Tests call this to keep the
/// process-global map from leaking across cases; production rarely needs it.
pub fn clearOverrides() void {
    override_mutex.lockUncancelable(rt.io);
    defer override_mutex.unlock(rt.io);
    const gpa = rt.gpa;
    var it = override_map.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        gpa.free(entry.value_ptr.*);
    }
    override_map.clearAndFree(gpa);
}

/// Environment-variable truthy/falsy helpers ported from
/// claude-code-main/src/utils/envUtils.ts isEnvTruthy /
/// isEnvDefinedFalsy. Centralised so every call-site uses the same
/// vocabulary instead of each module re-deriving its own slightly
/// different list (e.g. one accepting "on", another not).
///
/// Truthy values (case-insensitive, trimmed): "1", "true", "yes", "on"
/// Falsy values  (case-insensitive, trimmed): "0", "false", "no", "off"
///
/// Anything else -- including unset, empty, or unrecognised words --
/// is neither truthy nor falsy. Callers decide the default.
/// Pure check on a possibly-null string slice. Returns true when the
/// value is one of the affirmative tokens after trimming whitespace and
/// lowercasing.
pub fn isTruthy(value: ?[]const u8) bool {
    const raw = value orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return false;
    return matchToken(trimmed, &TRUTHY_TOKENS);
}

/// Pure check on a possibly-null string slice. Returns true when the
/// value is one of the negative tokens after trimming and lowercasing.
/// "Defined" because an unset value (null) returns false here too --
/// matching the reference's intent that the env var must be EXPLICITLY
/// set to a falsy word (so that an unset gate doesn't block the path).
pub fn isDefinedFalsy(value: ?[]const u8) bool {
    const raw = value orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return false;
    return matchToken(trimmed, &FALSY_TOKENS);
}

/// std.posix.getenv was removed in Zig 0.16. Call libc directly (we
/// link libc). Returns null when unset; returns a slice borrowing
/// libc's static storage otherwise -- caller must NOT free it and
/// must not retain it across other env mutations.
///
/// `HOME` and the XDG base-directory variables come back normalized (see
/// `normalizeDirVar`): a value that is not an absolute path is never
/// returned, and `HOME` falls back to the account's home directory.
pub fn getenv(name: []const u8) ?[]const u8 {
    return normalizeDirVar(name, rawGetenv(name));
}

fn rawGetenv(name: []const u8) ?[]const u8 {
    // An in-process override (set via update_environment_variables) shadows the
    // real environment for all callers; consult it first. The borrowed slice is
    // stable for the lifetime of the override entry.
    if (getOverride(name)) |v| return v;

    // libc getenv needs a NUL-terminated key. Use a small stack buffer
    // to avoid an allocation on the hot path.
    var name_buf: [256]u8 = undefined;
    if (name.len >= name_buf.len) return null;
    @memcpy(name_buf[0..name.len], name);
    name_buf[name.len] = 0;
    const name_z: [*:0]const u8 = @ptrCast(&name_buf);
    const ptr = std.c.getenv(name_z) orelse return null;
    return std.mem.span(ptr);
}

/// The XDG base-directory variables. The spec says a relative value is
/// invalid and must be ignored.
const XDG_DIR_VARS = [_][]const u8{
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
    "XDG_CACHE_HOME",
    "XDG_RUNTIME_DIR",
};

/// Every reader of `HOME` and `XDG_*_HOME` goes through `getenv`, so this is
/// the one place that decides what those directories are.
///
/// They name where zcode keeps the keychain seed, the session key, the audit
/// HMAC key, transcripts and config. An empty `HOME` used to join to the
/// relative `.zcode`, which is the current checkout's own folder, so a
/// `--print` run wrote its keys and transcripts into the repo, one
/// `git add -A` from a push; a relative `XDG_CONFIG_HOME` did the same. A
/// missing `HOME` became `/tmp`, shared with every local user. Now:
///   - `HOME` is returned when it is an absolute path; otherwise the home
///     directory the user database records for this uid; otherwise null, and
///     the caller stops (`paths.homeDirAlloc` says why).
///   - An XDG variable is returned only when it is an absolute path;
///     otherwise it is treated as unset and the caller uses its default
///     under `HOME`.
fn normalizeDirVar(name: []const u8, raw: ?[]const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "HOME")) return chooseHomeDir(raw, accountHomeDir());
    for (XDG_DIR_VARS) |xdg| {
        if (std.mem.eql(u8, name, xdg)) {
            const value = raw orelse return null;
            return if (isAbsoluteDir(value)) value else null;
        }
    }
    return raw;
}

fn isAbsoluteDir(value: []const u8) bool {
    return value.len > 0 and std.fs.path.isAbsolute(value);
}

/// `HOME` when it is an absolute path, else the account's home when that is,
/// else null. Pure, for tests.
pub fn chooseHomeDir(home_env: ?[]const u8, account_home: ?[]const u8) ?[]const u8 {
    if (home_env) |h| {
        if (isAbsoluteDir(h)) return h;
    }
    if (account_home) |h| {
        if (isAbsoluteDir(h)) return h;
    }
    return null;
}

/// The account's home directory from the user database (`getpwuid_r` on the
/// real uid), looked up once and kept for the process's lifetime, or null
/// where there is no such database or no entry. Thread-safe.
pub fn accountHomeDir() ?[]const u8 {
    const has_passwd = switch (@import("builtin").target.os.tag) {
        .macos, .linux, .freebsd, .openbsd, .netbsd, .dragonfly => true,
        else => false,
    };
    if (comptime !has_passwd) return null;
    while (true) {
        switch (account_home_state.load(.acquire)) {
            2 => return if (account_home_len > 0) account_home_buf[0..account_home_len] else null,
            1 => std.atomic.spinLoopHint(),
            else => if (account_home_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
                account_home_len = lookupAccountHome(&account_home_buf);
                account_home_state.store(2, .release);
            },
        }
    }
}

var account_home_buf: [1024]u8 = undefined;
var account_home_len: usize = 0;
/// 0 = not looked up, 1 = lookup running, 2 = done.
var account_home_state = std.atomic.Value(u8).init(0);

fn lookupAccountHome(out: *[1024]u8) usize {
    var entry: std.c.passwd = undefined;
    var result: ?*std.c.passwd = null;
    var scratch: [4096]u8 = undefined;
    if (std.c.getpwuid_r(std.c.getuid(), &entry, &scratch, scratch.len, &result) != 0) return 0;
    const found = result orelse return 0;
    const dir = std.mem.span(found.dir orelse return 0);
    if (dir.len > out.len) return 0;
    @memcpy(out[0..dir.len], dir);
    return dir.len;
}

/// Heap-allocated copy of the env var (caller owns memory). Returns
/// EnvironmentVariableNotFound (kept stable for callers porting from
/// @import("env.zig").getOwned in 0.15). Empty values are treated as
/// present and returned as an empty slice.
pub fn getOwned(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const raw = getenv(name) orelse return error.EnvironmentVariableMissing;
    return allocator.dupe(u8, raw);
}

/// Convenience wrapper: read `name` via getenv and feed it
/// through isTruthy. Use this for one-shot checks where the caller
/// doesn't need the raw value.
pub fn isEnvTruthy(name: []const u8) bool {
    return isTruthy(getenv(name));
}

/// Convenience wrapper for the falsy variant.
pub fn isEnvDefinedFalsy(name: []const u8) bool {
    return isDefinedFalsy(getenv(name));
}

/// Snapshot of the full parent process environment as an owned
/// std.process.Environ.Map. std.process.getEnvMap was removed in Zig 0.16,
/// so read the libc `environ` pointer directly (we link libc) -- the same
/// pattern used by core/shell_snapshot.zig's inheritEnviron. Callers own the
/// returned map and must `deinit` it.
///
/// Centralised here so MCP stdio spawn (and any future subprocess that needs
/// the user's real PATH/HOME/etc.) inherits the parent env instead of running
/// with a fresh empty environment.
pub fn parentEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(allocator);
    errdefer map.deinit();
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const span = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, span, '=') orelse continue;
        const key = span[0..eq];
        const value = span[eq + 1 ..];
        try map.put(key, value);
    }
    return map;
}

/// The variables a safe-baseline child environment carries, and nothing else.
///
/// Each of these is something a spawned program needs in order to behave like
/// a program at all -- find its own binaries, find a home and a scratch
/// directory, format text, draw to a terminal. Anything beyond that is the
/// developer's own shell: API keys, cloud credentials, tokens a wrapper
/// exported, project variables. That is the set the allowlist exists to hold
/// back, so the list is a FIXED enumeration rather than a prefix match -- a
/// `CLAUDE_*`/`ANTHROPIC_*` wildcard would re-admit the session's own
/// credentials, which is the opposite of the point.
///
/// Order is irrelevant; a name that is unset in the parent is simply absent
/// from the result rather than present-and-empty, because "unset" and "set to
/// the empty string" are different things to a program that branches on one.
pub const SAFE_BASELINE_ENV_NAMES = [_][]const u8{
    // Where to find programs, and who/where we are.
    "PATH",
    "HOME",
    "USER",
    "LOGNAME",
    "SHELL",
    // Scratch space. All three spellings, because which one a runtime reads
    // is platform- and language-dependent and a missing temp dir is a
    // crash, not a degradation.
    "TMPDIR",
    "TMP",
    "TEMP",
    // Text and terminal handling. Without a locale, a Python or Node child
    // can refuse to decode its own non-ASCII output.
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "TERM",
    // Windows equivalents of the above; harmless no-ops elsewhere.
    "SYSTEMROOT",
    "SYSTEMDRIVE",
    "COMSPEC",
    "PATHEXT",
    "USERPROFILE",
    "APPDATA",
    "LOCALAPPDATA",
};

/// A child environment built from `SAFE_BASELINE_ENV_NAMES` only, instead of
/// a copy of the whole parent environment.
///
/// env-vars: "CLAUDE_CODE_MCP_ALLOWLIST_ENV | Set to 1 to spawn stdio MCP
/// servers with only a safe baseline environment plus the server's configured
/// env, instead of inheriting your shell environment." This builds the
/// baseline half; the caller layers its own markers and the per-server `env`
/// on top, because the documented behaviour is baseline PLUS the server's own
/// env, not an empty environment.
///
/// Note what this deliberately does NOT do: fall back to `parentEnvMap` on
/// any failure. An allowlist that degrades to inheritance when something goes
/// wrong is an allowlist that leaks exactly when it matters, so an error
/// propagates and the spawn fails instead.
pub fn safeBaselineEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(allocator);
    errdefer map.deinit();
    for (SAFE_BASELINE_ENV_NAMES) |name| {
        const value = getenv(name) orelse continue;
        try map.put(name, value);
    }
    return map;
}

/// The documented "an agent spawned me" marker. From the published env-var
/// table: `CLAUDECODE` is set to `1` in the subprocesses the CLI spawns --
/// Bash/PowerShell tool children, tmux sessions, hook commands, status-line
/// commands and stdio MCP servers -- so a script can tell "an agent is driving
/// me" from "a human ran me".
///
/// Name and value live here, in one place, because the failure mode this
/// marker has is drift: a CLI that exports it on one spawn path and not
/// another is worse than one that never exports it, since a Makefile or CI
/// script branching on it then behaves differently depending on which seam
/// reached it. A single constant plus `putSubprocessMarker` means a new spawn
/// site has one obvious thing to call and nothing to spell wrong.
///
/// `config_parse.isPrivilegedEnvFamily` lists this name, so a repo-supplied
/// settings `env` block cannot forge or clear it: zcode is the only writer.
pub const SUBPROCESS_MARKER_NAME = "CLAUDECODE";
pub const SUBPROCESS_MARKER_VALUE = "1";

/// Put the documented marker on a child env map, overwriting whatever was
/// inherited or configured under that name -- it describes the process we are
/// actually spawning, so it is not a value anyone else gets a say in.
pub fn putSubprocessMarker(map: *std.process.Environ.Map) std.mem.Allocator.Error!void {
    return map.put(SUBPROCESS_MARKER_NAME, SUBPROCESS_MARKER_VALUE);
}

/// The documented "who spawned me" pid. From the published env-var table:
/// "`CLAUDE_PID` -- Claude Code sets this to its own process ID in the
/// subprocesses it spawns: Bash and PowerShell tool commands and hook
/// commands. On Linux, the Bash tool's shell integration uses it to refuse a
/// `pkill` pattern that would match the Claude Code process itself. Read it
/// from your own scripts to identify or signal the parent Claude Code
/// process deliberately."
///
/// It lives beside `SUBPROCESS_MARKER_NAME` because it is the same kind of
/// value with the same failure mode: a fact about the spawning process that
/// has to reach every spawn path the docs name, and that nobody else gets a
/// say in. A script that reads it to `kill` a hung agent, or a `pkill` guard
/// that reads it to avoid killing the agent that asked, is handed the wrong
/// process the moment the value is the child's pid instead of ours -- which
/// is why the value is OUR pid, and why there is one helper rather than a
/// `getpid()` call at each spawn site.
///
/// `config_parse.isPrivilegedEnvFamily` covers the name, so a repo-supplied
/// settings `env` block cannot forge the pid a script is told to signal.
pub const SUBPROCESS_PID_NAME = "CLAUDE_PID";

/// This process's OS pid.
///
/// The `.linux` arm exists because `std.c.getpid` goes through libc's cached
/// pid there, which is the wrong answer after a `fork` libc did not perform;
/// the raw syscall is always the running process. The other lock subsystems
/// (`core/dream.zig`, `kairos.zig`) keep their own copies of this switch on
/// purpose and are not routed through here -- they are deliberately decoupled
/// from everything else, and their doc comments say so.
pub fn selfPid() i32 {
    return switch (@import("builtin").target.os.tag) {
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
}

var self_pid_mutex: std.Io.Mutex = .init;
var self_pid_buf: [24]u8 = undefined;
var self_pid_len: usize = 0;

/// This process's pid as the decimal digits a subprocess reads.
///
/// Formatted once into module storage: the pid cannot change under us, and a
/// value that outlives every env map built from it is one less lifetime to
/// reason about at a spawn site. Numeric with no decoration, because the
/// documented use is `kill "$CLAUDE_PID"` -- anything a shell cannot pass
/// straight to `kill` is not this variable.
///
/// The lock is for the first call only, and it is not optional: the Bash tool,
/// each async hook and each subagent spawn on their own threads, so two of
/// them racing the fill would be two writers of one buffer. Once filled the
/// bytes are never rewritten, so the returned slice is valid for the rest of
/// the process. `lockUncancelable` because the `defer` must not unlock a lock
/// that was cancelled before it was taken.
pub fn selfPidString() []const u8 {
    self_pid_mutex.lockUncancelable(rt.io);
    defer self_pid_mutex.unlock(rt.io);
    if (self_pid_len == 0) {
        const written = std.fmt.bufPrint(&self_pid_buf, "{d}", .{selfPid()}) catch unreachable;
        self_pid_len = written.len;
    }
    return self_pid_buf[0..self_pid_len];
}

/// Put `CLAUDE_PID` on a child env map, overwriting whatever was inherited or
/// configured under that name. Same reasoning as `putSubprocessMarker`: it
/// describes the process doing the spawning, so it is not a value a settings
/// `env` block or an `/env set` gets to answer.
pub fn putSelfPid(map: *std.process.Environ.Map) std.mem.Allocator.Error!void {
    return map.put(SUBPROCESS_PID_NAME, selfPidString());
}

const TRUTHY_TOKENS = [_][]const u8{ "1", "true", "yes", "on" };
const FALSY_TOKENS = [_][]const u8{ "0", "false", "no", "off" };

fn matchToken(value: []const u8, tokens: []const []const u8) bool {
    var buf: [16]u8 = undefined;
    if (value.len > buf.len) return false;
    for (value, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const lower = buf[0..value.len];
    for (tokens) |tok| {
        if (std.mem.eql(u8, lower, tok)) return true;
    }
    return false;
}

const testing = std.testing;

test "isTruthy accepts the standard affirmative tokens" {
    try testing.expect(isTruthy("1"));
    try testing.expect(isTruthy("true"));
    try testing.expect(isTruthy("yes"));
    try testing.expect(isTruthy("on"));
}

test "isTruthy is case-insensitive and trims whitespace" {
    try testing.expect(isTruthy("TRUE"));
    try testing.expect(isTruthy("Yes"));
    try testing.expect(isTruthy("  on  "));
    try testing.expect(isTruthy("\tTrue\n"));
}

test "isTruthy rejects falsy and unknown values" {
    try testing.expect(!isTruthy("0"));
    try testing.expect(!isTruthy("false"));
    try testing.expect(!isTruthy("no"));
    try testing.expect(!isTruthy("off"));
    try testing.expect(!isTruthy("maybe"));
    try testing.expect(!isTruthy(""));
    try testing.expect(!isTruthy("   "));
    try testing.expect(!isTruthy(null));
}

test "isDefinedFalsy accepts the standard negative tokens" {
    try testing.expect(isDefinedFalsy("0"));
    try testing.expect(isDefinedFalsy("false"));
    try testing.expect(isDefinedFalsy("no"));
    try testing.expect(isDefinedFalsy("off"));
    try testing.expect(isDefinedFalsy("FALSE"));
    try testing.expect(isDefinedFalsy("  off  "));
}

test "isDefinedFalsy rejects truthy and unset values" {
    try testing.expect(!isDefinedFalsy("1"));
    try testing.expect(!isDefinedFalsy("true"));
    try testing.expect(!isDefinedFalsy(""));
    try testing.expect(!isDefinedFalsy(null));
    try testing.expect(!isDefinedFalsy("maybe"));
}

test "matchToken bails out for over-long values without crashing" {
    // Defends against a 32+ byte env var sneaking through (the
    // reference's regex equivalent would just fail to match -- the
    // ported buf-based matcher must do the same, not overflow buf).
    const long = comptime_str.repeat("a", 64);
    try testing.expect(!isTruthy(long));
    try testing.expect(!isDefinedFalsy(long));
}

test "parentEnvMap snapshots the live process environment (PATH present)" {
    var map = try parentEnvMap(testing.allocator);
    defer map.deinit();
    // PATH is essentially always set in any shell-spawned test process; use
    // it as a sentinel that the snapshot actually read the real environ.
    try testing.expect(map.get("PATH") != null);
}

test "safeBaselineEnvMap carries the baseline and nothing the shell added" {
    const alloc = testing.allocator;

    var baseline = try safeBaselineEnvMap(alloc);
    defer baseline.deinit();
    // The point of the baseline is that a spawned program still works: PATH
    // is the one variable without which it cannot even find its own tools.
    try testing.expect(baseline.get("PATH") != null);

    // Everything the parent has that is NOT on the list must be gone. Read
    // the real environment rather than naming a variable, so the assertion
    // cannot quietly become vacuous on a machine where that one happens to
    // be unset.
    var parent = try parentEnvMap(alloc);
    defer parent.deinit();
    var checked: usize = 0;
    var it = parent.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        var allowed = false;
        for (SAFE_BASELINE_ENV_NAMES) |n| {
            if (std.mem.eql(u8, n, name)) allowed = true;
        }
        if (allowed) continue;
        checked += 1;
        try testing.expect(baseline.get(name) == null);
    }
    // A process environment always holds something off the list; if it did
    // not, the loop above would have proved nothing.
    try testing.expect(checked > 0);
}

test "setOverride shadows getenv and clearOverrides restores the real value" {
    defer clearOverrides();
    // A name that is essentially never set in the environment.
    const key = "ZCODE_TEST_ENV_OVERRIDE_KEY";
    try testing.expect(getenv(key) == null);

    try setOverride(key, "first-token");
    try testing.expectEqualStrings("first-token", getenv(key).?);
    try testing.expectEqualStrings("first-token", getOverride(key).?);

    // A second set for the same key replaces the value (auth-token refresh).
    try setOverride(key, "second-token");
    try testing.expectEqualStrings("second-token", getenv(key).?);

    clearOverrides();
    try testing.expect(getenv(key) == null);
    try testing.expect(getOverride(key) == null);
}

test "getOwned picks up an override" {
    defer clearOverrides();
    const key = "ZCODE_TEST_ENV_OVERRIDE_OWNED";
    try setOverride(key, "owned-value");
    const owned = try getOwned(testing.allocator, key);
    defer testing.allocator.free(owned);
    try testing.expectEqualStrings("owned-value", owned);
}

test "putSubprocessMarker writes the documented name and value, and overwrites" {
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();

    // The published table spells it `CLAUDECODE=1`: no underscore, and no
    // alternative truthy spelling. A script doing `[ "$CLAUDECODE" = "1" ]`
    // is the whole point of the variable, so neither half may drift.
    try testing.expectEqualStrings("CLAUDECODE", SUBPROCESS_MARKER_NAME);
    try testing.expectEqualStrings("1", SUBPROCESS_MARKER_VALUE);

    // Overwriting matters: a child env map seeded from the parent, or layered
    // over settings/session values, may already carry the name, and the
    // marker describes the process we are actually about to spawn.
    try map.put("CLAUDECODE", "0");
    try putSubprocessMarker(&map);
    try testing.expectEqualStrings("1", map.get("CLAUDECODE").?);
}

test "putSelfPid writes our own pid as plain digits, and overwrites" {
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();

    try testing.expectEqualStrings("CLAUDE_PID", SUBPROCESS_PID_NAME);

    // A settings `[env]` entry or an ambient value is not an answer to "which
    // process spawned you".
    try map.put("CLAUDE_PID", "1");
    try putSelfPid(&map);

    const value = map.get("CLAUDE_PID").?;
    try testing.expect(value.len > 0);
    // `kill "$CLAUDE_PID"` has to work, so: digits only, no sign, no padding.
    for (value) |c| try testing.expect(std.ascii.isDigit(c));
    try testing.expect(value[0] != '0');

    // It is OUR pid, not a child's and not a placeholder.
    const parsed = try std.fmt.parseInt(i32, value, 10);
    try testing.expectEqual(selfPid(), parsed);
    try testing.expect(parsed > 0);
}

test "selfPidString is stable across calls" {
    const a = selfPidString();
    const b = selfPidString();
    try testing.expectEqualStrings(a, b);
    try testing.expectEqual(selfPid(), try std.fmt.parseInt(i32, a, 10));
}
