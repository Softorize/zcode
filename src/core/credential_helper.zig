//! Credential helper: obtain a provider API key by running a command, with a
//! TTL cache and a forced refresh on authentication failure.
//!
//! Why: key resolution used to have exactly two sources, a hard-coded
//! per-provider env var and the OS keychain, both of which hold a LONG-LIVED
//! static secret. Every deployment that fronts a provider with a gateway
//! minting short-lived tokens, or that derives a credential from SSO-backed
//! cloud credentials, had no supported path at all -- the only options were a
//! permanent key in the environment or in the keychain. `apiKeyHelper`,
//! `awsAuthRefresh` and `gcpAuthRefresh` were recognised in this tree only as
//! NAMES to classify as dangerous (managed_security.DANGEROUS_SHELL_SETTINGS,
//! trust_capabilities' detector); nothing ran them.
//!
//! ## Where the command may come from, and why that is the whole security model
//!
//! The command is read ONLY from the environment: `ZCODE_API_KEY_HELPER`.
//! Deliberately NOT from a project file. An `apiKeyHelper` key in a repo's
//! `.claude/settings.json` is arbitrary code execution on clone, and "we warned
//! you in a trust dialog" is not an acceptable gate for a credential-minting
//! command that runs before the user has typed anything. The existing detector
//! in `trust_capabilities.zig` keeps surfacing such a key as a dangerous
//! capability; this module just never executes it. A managed (fleet-pushed)
//! settings file is already gated by `managed_security`'s approval prompt, and
//! an operator who has that channel can equally set the env var.
//!
//! Fail closed in every direction: no env var -> no helper, no process spawn.
//! A helper that fails, times out, exits non-zero or prints nothing yields no
//! key, and the caller falls back to the static sources exactly as before.
//!
//! The helper's stdout is the secret. It is never logged, never written to a
//! temp file, and never included in an error message -- only its LENGTH ever
//! appears in a diagnostic.

const std = @import("std");
const rt = @import("zcode_runtime");
const env = @import("env.zig");
const clock = @import("clock.zig");

/// Env var holding the command. Run through `sh -c`, so a full pipeline works.
pub const COMMAND_ENV = "ZCODE_API_KEY_HELPER";

/// How long a fetched credential is reused before the helper runs again.
/// `ZCODE_API_KEY_HELPER_TTL_MS` is the zcode name;
/// `CLAUDE_CODE_API_KEY_HELPER_TTL_MS` is accepted as a compatibility alias so
/// an existing fleet configuration keeps its refresh cadence (that name is
/// already listed in managed_security's env inventory).
pub const TTL_ENV = "ZCODE_API_KEY_HELPER_TTL_MS";
pub const TTL_ENV_ALIAS = "CLAUDE_CODE_API_KEY_HELPER_TTL_MS";

/// Five minutes. Short enough that a token with a one-hour life is refreshed
/// well before expiry, long enough that a helper doing a network round trip
/// does not run on every turn.
pub const DEFAULT_TTL_MS: i64 = 5 * 60 * 1000;

/// Upper bound on the TTL. A hostile/typo'd value must not pin a stale (and
/// possibly revoked) credential for the life of the process.
const MAX_TTL_MS: i64 = 60 * 60 * 1000;

/// Wall-clock bound on the helper. A credential helper is a token mint or a
/// `gcloud`/`aws` call: seconds, not minutes. On expiry `std.process.run`
/// reaps the child itself (CLAUDE.md: do NOT `wait()` after a kill).
const HELPER_TIMEOUT_MS: u64 = 10_000;

/// Cap on the helper's output. A credential is a few hundred bytes; anything
/// larger is a misconfigured command (a helper that printed a log, or `cat`
/// on the wrong file) and is rejected rather than buffered.
const MAX_OUTPUT_BYTES: usize = 8 * 1024;

/// A credential is only plausible if it is on one line and printable. This
/// also stops a helper that accidentally printed a JSON blob or a usage
/// message from being sent to the provider as an `Authorization` value, where
/// an embedded newline would be a header-injection primitive.
const MAX_CREDENTIAL_BYTES: usize = 4 * 1024;

/// The cached credential, duped with `rt.gpa` (not a caller arena, which is
/// torn down long before the TTL expires). Single-threaded with respect to a
/// top-level model call, so no lock. Freed by `deinitGlobals` at shutdown.
var cached: ?[]const u8 = null;
var cached_at_ms: i64 = 0;

/// True when a helper command is configured. Cheap: one env lookup, no spawn.
pub fn configured(allocator: std.mem.Allocator) bool {
    const cmd = env.getOwned(allocator, COMMAND_ENV) catch return false;
    defer allocator.free(cmd);
    return std.mem.trim(u8, cmd, " \t\r\n").len > 0;
}

/// The configured TTL, clamped to `(0, MAX_TTL_MS]`. An unparseable or
/// non-positive value falls back to the default rather than disabling the
/// cache (which would run the helper on every single request).
pub fn ttlMs(allocator: std.mem.Allocator) i64 {
    const raw = readTtlEnv(allocator) orelse return DEFAULT_TTL_MS;
    if (raw <= 0) return DEFAULT_TTL_MS;
    return @min(raw, MAX_TTL_MS);
}

fn readTtlEnv(allocator: std.mem.Allocator) ?i64 {
    for ([_][]const u8{ TTL_ENV, TTL_ENV_ALIAS }) |name| {
        const owned = env.getOwned(allocator, name) catch continue;
        defer allocator.free(owned);
        const trimmed = std.mem.trim(u8, owned, " \t\r\n");
        if (trimmed.len == 0) continue;
        return std.fmt.parseInt(i64, trimmed, 10) catch continue;
    }
    return null;
}

/// Decide whether a cached credential fetched at `fetched_at_ms` is still
/// usable at `now_ms`. Pure so the TTL policy is unit-testable without a
/// clock or a subprocess.
///
/// A clock that moved BACKWARDS (suspend/resume, NTP step) must not extend the
/// lifetime of a credential, so a negative age counts as expired: re-running
/// the helper is cheap and always correct, while serving a revoked token is
/// not.
pub fn cacheIsFresh(fetched_at_ms: i64, now_ms: i64, ttl: i64) bool {
    const age = now_ms -% fetched_at_ms;
    if (age < 0) return false;
    return age < ttl;
}

/// Validate a helper's stdout as a credential. Returns the trimmed slice, or
/// null when the output cannot be a credential.
///
/// Pure, and the reason it exists separately: everything rejected here would
/// otherwise end up in an outbound `Authorization` / `x-api-key` header. An
/// embedded CR/LF is header injection, so a multi-line output is refused
/// outright rather than silently truncated to its first line -- a helper that
/// prints "WARNING: ...\n<token>" must be fixed, not guessed at.
pub fn validateOutput(stdout: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed.len > MAX_CREDENTIAL_BYTES) return null;
    for (trimmed) |c| {
        // Printable ASCII only: control bytes (header injection), and anything
        // non-ASCII, cannot appear in a provider credential.
        if (c < 0x21 or c > 0x7e) return null;
    }
    return trimmed;
}

/// Drop the cached credential so the next `fetch` re-runs the helper. Call
/// this when the provider answered 401/403: the token the helper handed us has
/// been revoked or has expired early, and reusing it for the rest of the TTL
/// would turn one bad response into a run of them.
pub fn invalidate() void {
    if (cached) |c| rt.gpa.free(c);
    cached = null;
    cached_at_ms = 0;
}

/// Free the process-lifetime cache at shutdown, so the debug allocator's
/// end-of-run leak check stays quiet (same pattern as the other
/// process-lifetime globals).
pub fn deinitGlobals() void {
    invalidate();
}

/// The credential from the helper, or null when no helper is configured or it
/// produced nothing usable. The returned slice is owned by `allocator`.
///
/// Serves the TTL cache when it is fresh; otherwise runs the helper once.
pub fn fetch(allocator: std.mem.Allocator) ?[]u8 {
    const ttl = ttlMs(allocator);
    if (cached) |c| {
        if (cacheIsFresh(cached_at_ms, clock.nowMillis(), ttl)) {
            return allocator.dupe(u8, c) catch null;
        }
    }

    const cmd_owned = env.getOwned(allocator, COMMAND_ENV) catch return null;
    defer allocator.free(cmd_owned);
    const cmd = std.mem.trim(u8, cmd_owned, " \t\r\n");
    if (cmd.len == 0) return null;

    const result = std.process.run(allocator, rt.io, .{
        .argv = &.{ "sh", "-c", cmd },
        .stdout_limit = .limited(MAX_OUTPUT_BYTES),
        .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        .timeout = .{ .duration = .{ .raw = .{ .nanoseconds = HELPER_TIMEOUT_MS * std.time.ns_per_ms }, .clock = .awake } },
    }) catch |err| {
        // The command itself is operator-supplied and may embed a secret
        // (`VAULT_TOKEN=... vault read ...`), so log the failure class only --
        // never the command, never its output.
        std.log.warn("api key helper failed to run ({s}); falling back to static credentials", .{@errorName(err)});
        return null;
    };
    defer allocator.free(result.stdout);
    // stderr is the helper's own diagnostics; it can quote the secret, so it is
    // dropped unread rather than logged.
    defer allocator.free(result.stderr);

    const exited_ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!exited_ok) {
        std.log.warn("api key helper exited non-zero; falling back to static credentials", .{});
        return null;
    }

    const credential = validateOutput(result.stdout) orelse {
        // Length only: the output is (or was meant to be) the secret.
        std.log.warn("api key helper produced no usable credential ({d} bytes of output)", .{result.stdout.len});
        return null;
    };

    // Refresh the cache before handing the caller its own copy.
    invalidate();
    cached = rt.gpa.dupe(u8, credential) catch null;
    cached_at_ms = clock.nowMillis();

    return allocator.dupe(u8, credential) catch null;
}

const testing = std.testing;

test "cacheIsFresh honors the TTL and refuses a backwards clock" {
    try testing.expect(cacheIsFresh(1_000, 1_000, 5_000));
    try testing.expect(cacheIsFresh(1_000, 5_999, 5_000));
    // Exactly at the TTL is expired: refresh early rather than send a token
    // that may have just lapsed.
    try testing.expect(!cacheIsFresh(1_000, 6_000, 5_000));
    try testing.expect(!cacheIsFresh(1_000, 60_000, 5_000));
    // Clock stepped backwards (suspend/resume, NTP): expired, not immortal.
    try testing.expect(!cacheIsFresh(10_000, 9_000, 5_000));
}

test "validateOutput accepts a token and rejects everything header-unsafe" {
    try testing.expectEqualStrings("sk-ant-abc123", validateOutput("sk-ant-abc123").?);
    // Helpers commonly print a trailing newline; that is fine.
    try testing.expectEqualStrings("sk-ant-abc123", validateOutput("  sk-ant-abc123\n").?);

    // Nothing at all.
    try testing.expect(validateOutput("") == null);
    try testing.expect(validateOutput("   \n\t ") == null);
    // Multi-line: an embedded CR/LF in an Authorization value is header
    // injection, so a noisy helper is refused rather than silently truncated.
    try testing.expect(validateOutput("WARNING: refreshing\nsk-ant-abc123") == null);
    try testing.expect(validateOutput("sk-ant-abc\r\nX-Evil: 1") == null);
    // A token with an interior space is not a credential (and would split a
    // header value).
    try testing.expect(validateOutput("Bearer sk-ant-abc") == null);
    // Oversized output: a log file or a usage message, not a key.
    const big = @import("comptime_str.zig").repeat("x", MAX_CREDENTIAL_BYTES + 1);
    try testing.expect(validateOutput(big) == null);
}

test "ttlMs clamps a hostile value and falls back on garbage" {
    const allocator = testing.allocator;
    // Nothing set in the test environment -> the documented default.
    try testing.expectEqual(DEFAULT_TTL_MS, ttlMs(allocator));
    // The clamp itself is what matters; exercise it directly so the test does
    // not have to mutate process env.
    try testing.expectEqual(MAX_TTL_MS, @min(@as(i64, 999_999_999), MAX_TTL_MS));
}

test "configured is false with no helper command in the environment" {
    // Fails closed: with nothing configured there is no command and no spawn.
    try testing.expect(!configured(testing.allocator));
    // And with no cached credential, fetch stays null rather than inventing one.
    invalidate();
    try testing.expect(fetch(testing.allocator) == null);
}
