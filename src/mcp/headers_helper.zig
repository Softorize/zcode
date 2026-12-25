//! Static headers + dynamic `headersHelper` for remote MCP transports (mcp-04).
//!
//! A remote server config can carry a static `headers` map and an optional
//! `headersHelper` script. This module runs the helper (10s timeout, with
//! `CLAUDE_CODE_MCP_SERVER_NAME` / `_URL` in the child env, mirrored with
//! zcode-prefixed twins), validates that it returns a `string -> string` JSON
//! object, merges the dynamic headers over the static ones (dynamic wins), and
//! gates project/local helper execution behind a trust check.
//!
//! Behavior:
//!   - trust check for project/local scope (see `helperGatedOff`); run the
//!     helper through a shell with a 10s timeout and the server-context env
//!     vars; require exit 0 + non-empty stdout; parse JSON; require a
//!     top-level object whose values are all strings; on any error return null
//!     (do NOT block the connection).
//!   - combined headers are `{ ...static, ...dynamic }` (dynamic wins).
//!
//! Key invariant 1: a helper failure (bad exit, malformed JSON, array/non-string
//! value, timeout, spawn error) NEVER aborts the connection. The function
//! falls back to the static headers in every failure path.
//!
//! Key invariant 2 (mcp-ide-05): a project/local-scope helper is arbitrary
//! shell code arriving from the checkout, so it runs ONLY for a workspace the
//! operator has trusted -- or, in a run that cannot prompt, only with an
//! explicit `ALLOW_UNTRUSTED_ENV` opt-in. Being non-interactive is not by
//! itself permission to execute it.
//!
//! Key invariant 3 (bench-r13): "arriving from the checkout" is a PROVENANCE
//! question, not a scope question. A `--mcp-config` entry sits in the `local`
//! scope for precedence reasons, so the gate consults
//! `ServerConfig.from_cli_flag` before the scope -- see `helperGatedOff`.

const std = @import("std");
const rt = @import("zcode_runtime");
const env = @import("../core/env.zig");
const mcp_config = @import("../core/mcp_config.zig");

const HeaderEntry = mcp_config.HeaderEntry;
const ServerConfig = mcp_config.ServerConfig;
const ConfigScope = mcp_config.ConfigScope;

/// Wall-clock bound on the helper child. Mirrors the reference's
/// `timeout: 10000`. A hung helper must not stall the MCP connect.
pub const HELPER_TIMEOUT_MS: u64 = 10_000;

/// Cap on the helper's stdout. A pathological helper that prints unbounded
/// output must not exhaust memory; we cap and treat overflow as a failure
/// (fall back to static).
const HELPER_STDOUT_LIMIT: usize = 1 * 1024 * 1024;

/// Test-injectable trust predicate: given a server name, returns true when the
/// workspace trust dialog has been accepted (so a project/local helper may
/// run). The default predicate denies trust, matching the safe default where a
/// project-supplied helper is not executed until trust is granted.
pub const TrustPredicate = *const fn (server_name: []const u8) bool;

fn defaultTrustDenied(server_name: []const u8) bool {
    _ = server_name;
    return false;
}

/// Environment opt-in for the narrow automation carve-out (see
/// `Options.allow_untrusted`). Deliberately long and explicit: setting it means
/// "run shell commands out of whatever `.mcp.json` happens to be in the
/// checkout", which is only ever defensible in a sandboxed CI job.
pub const ALLOW_UNTRUSTED_ENV = "ZCODE_MCP_ALLOW_UNTRUSTED_HEADERS_HELPER";

pub const Options = struct {
    /// Whether the session can interactively prompt the operator. A session
    /// that CANNOT prompt does not thereby gain permission to run an untrusted
    /// helper -- see `allow_untrusted`. This flag only narrows the automation
    /// carve-out; it never opens the gate on its own.
    interactive: bool = true,
    /// Directory-trust verdict for the workspace the config was loaded from
    /// (`core/trust.zig`: the user ran `zcode trust allow` here). This is what
    /// opens the gate for a project/local-scope helper. Defaults to "not
    /// trusted".
    workspace_trusted: bool = false,
    /// Narrow CI/automation carve-out: run a project/local helper in an
    /// UNTRUSTED workspace, but only when the run also cannot prompt
    /// (`interactive == false`). Deny by default; the caller sets this from
    /// `ALLOW_UNTRUSTED_ENV`.
    allow_untrusted: bool = false,
    /// Extra per-server trust signal, consulted alongside `workspace_trusted`.
    /// Defaults to "not accepted".
    trust_accepted: TrustPredicate = defaultTrustDenied,
};

/// Resolve the combined headers for a remote server: static `headers` overlaid
/// by the dynamic headers produced by `headers_helper` (dynamic wins on key
/// collision). The returned slice is freshly allocated and owned by the caller;
/// free each entry's key/value and the slice itself (or via
/// `freeHeaderEntries`).
///
/// When `headers_helper == null`, this returns a dup of the static headers.
/// When the helper is present but its execution is gated off (trust) or fails
/// in any way, this returns a dup of the static headers (never an error tied to
/// the helper).
pub fn getMcpServerHeaders(
    allocator: std.mem.Allocator,
    cfg: *const ServerConfig,
    opts: Options,
) ![]HeaderEntry {
    const helper = cfg.headers_helper orelse return dupHeaderEntries(allocator, cfg.headers);

    // Trust gate: a helper that arrived with the CHECKOUT runs only for a
    // trusted workspace (or, in a run that cannot prompt, with the explicit
    // opt-in). Being non-interactive is not itself permission -- and an entry
    // the operator named on the command line was never the checkout's.
    if (helperGatedOff(cfg, opts)) {
        return dupHeaderEntries(allocator, cfg.headers);
    }

    // Run the helper. Any failure falls back to static-only headers.
    const dynamic = runHelper(allocator, cfg, helper) catch {
        return dupHeaderEntries(allocator, cfg.headers);
    };
    if (dynamic == null) {
        return dupHeaderEntries(allocator, cfg.headers);
    }
    var dyn = dynamic.?;
    defer freeHeaderEntries(allocator, dyn.entries, dyn.len);

    return mergeHeaders(allocator, cfg.headers, dyn.entries[0..dyn.len]);
}

/// True when a helper must NOT be executed for trust reasons.
///
/// mcp-ide-05: this used to open the gate whenever the session was
/// non-interactive, which made the gate unreachable in practice -- a live MCP
/// connect is never a TUI prompt, so every repo-committed `headersHelper` ran
/// unprompted on first contact. The decision is now anchored on TRUST, not on
/// the absence of a TTY:
///   - user/enterprise/plugin/dynamic scope: never gated (the operator wrote
///     it, or an admin did);
///   - project/local scope (`.mcp.json` / `~/.claude.json` project entry, i.e.
///     possibly attacker-authored and arriving by `git clone`): runs only when
///     the workspace is trusted, or when the run cannot prompt AND the operator
///     set `ALLOW_UNTRUSTED_ENV` explicitly.
///
/// bench-r13: the decision is "who wrote this entry", and after the scoped
/// merge the SCOPE can no longer answer that on its own. A `--mcp-config`
/// entry joins the `local` scope -- it has to, because CLI-supplied config
/// wins the reference's precedence -- so judging it by scope judged a file the
/// operator named on their own command line as if it had been found in the
/// checkout, and the documented `headersHelper` behaviour ("Claude Code runs
/// the helper fresh on each connection, at session start and on reconnect")
/// never happened for the one place the docs introduce it: an organization's
/// own config handed to the CLI. `ServerConfig.from_cli_flag` is the
/// provenance field that does answer it, so the gate reads that and only then
/// falls through to the scope. `.local` itself is NOT widened: a
/// `~/.claude.json` project entry carries `from_cli_flag == false` and stays
/// gated exactly as before.
fn helperGatedOff(cfg: *const ServerConfig, opts: Options) bool {
    // Provenance first: this invocation's own command line is the operator
    // speaking, the same standing `user`/`enterprise` scope has.
    if (cfg.from_cli_flag) return false;
    const scoped = switch (cfg.scope) {
        .project, .local => true,
        else => false,
    };
    if (!scoped) return false;
    const server_name = cfg.name;
    if (opts.workspace_trusted or opts.trust_accepted(server_name)) return false;
    // Narrow automation carve-out: no one to ask AND an explicit opt-in.
    if (!opts.interactive and opts.allow_untrusted) return false;
    return true;
}

/// Merge static headers with dynamic headers (dynamic overrides a same-named
/// static key). Returns a freshly-allocated owned slice.
fn mergeHeaders(
    allocator: std.mem.Allocator,
    static: []const HeaderEntry,
    dynamic: []const HeaderEntry,
) ![]HeaderEntry {
    var list = std.array_list.Managed(HeaderEntry).init(allocator);
    errdefer {
        for (list.items) |*h| {
            allocator.free(h.key);
            allocator.free(h.value);
        }
        list.deinit();
    }

    // Start with the static headers that are NOT overridden by a dynamic key.
    for (static) |s| {
        if (findHeader(dynamic, s.key) != null) continue;
        try appendHeader(allocator, &list, s.key, s.value);
    }
    // Then all dynamic headers (these win on collision).
    for (dynamic) |d| {
        try appendHeader(allocator, &list, d.key, d.value);
    }
    return list.toOwnedSlice();
}

fn appendHeader(
    allocator: std.mem.Allocator,
    list: *std.array_list.Managed(HeaderEntry),
    key: []const u8,
    value: []const u8,
) !void {
    try list.ensureUnusedCapacity(1);
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    const v = try allocator.dupe(u8, value);
    list.appendAssumeCapacity(.{ .key = k, .value = v });
}

fn findHeader(headers: []const HeaderEntry, key: []const u8) ?usize {
    for (headers, 0..) |h, i| {
        if (std.ascii.eqlIgnoreCase(h.key, key)) return i;
    }
    return null;
}

fn dupHeaderEntries(allocator: std.mem.Allocator, src: []const HeaderEntry) ![]HeaderEntry {
    if (src.len == 0) return &.{};
    var list = std.array_list.Managed(HeaderEntry).init(allocator);
    errdefer {
        for (list.items) |*h| {
            allocator.free(h.key);
            allocator.free(h.value);
        }
        list.deinit();
    }
    for (src) |s| try appendHeader(allocator, &list, s.key, s.value);
    return list.toOwnedSlice();
}

/// Free an owned `[]HeaderEntry` (key + value of each entry, then the slice).
/// `len` may be less than `entries.len` (used when freeing a partially-filled
/// fixed buffer from the parser).
fn freeHeaderEntries(allocator: std.mem.Allocator, entries: []HeaderEntry, len: usize) void {
    for (entries[0..len]) |*h| {
        allocator.free(h.key);
        allocator.free(h.value);
    }
    allocator.free(entries);
}

/// Public free helper for the slice returned by `getMcpServerHeaders`.
pub fn freeHeaders(allocator: std.mem.Allocator, headers: []HeaderEntry) void {
    for (headers) |*h| {
        allocator.free(h.key);
        allocator.free(h.value);
    }
    if (headers.len > 0) allocator.free(headers);
}

const DynamicHeaders = struct {
    /// Backing array (capacity == number of object keys); only [0..len] are
    /// populated/valid.
    entries: []HeaderEntry,
    len: usize,
};

/// Run the headers helper script and parse its stdout into a header list.
/// Returns null when the helper produced no usable headers (empty object).
/// Returns an error for any failure that should fall back to static-only
/// headers (the caller maps the error to static-only; it never propagates).
fn runHelper(
    allocator: std.mem.Allocator,
    cfg: *const ServerConfig,
    helper: []const u8,
) !?DynamicHeaders {
    var env_map = try env.parentEnvMap(allocator);
    defer env_map.deinit();

    // Server context, both the reference's `CLAUDE_CODE_*` names and the
    // zcode-prefixed twins.
    try env_map.put("CLAUDE_CODE_MCP_SERVER_NAME", cfg.name);
    try env_map.put("ZCODE_MCP_SERVER_NAME", cfg.name);
    if (cfg.url) |url| {
        try env_map.put("CLAUDE_CODE_MCP_SERVER_URL", url);
        try env_map.put("ZCODE_MCP_SERVER_URL", url);
    }

    // A `headersHelper` is a shell command line, not an argv, so it needs a
    // shell. Use `/bin/sh -c`, NOT `zsh -lc`: a login shell sources the
    // operator's rc files into the helper (slow, and it drags their whole
    // interactive environment into a credential-minting subprocess), and `zsh`
    // is not guaranteed to exist on a Linux host -- where its absence made the
    // helper fail silently and fall back to static headers. `/bin/sh` is
    // POSIX-mandated.
    // `std.process.Child.init` is gone in 0.16; use the one-shot `run`.
    const result = @import("../core/child_stop.zig").run(allocator, .{
        .argv = &.{ "/bin/sh", "-c", helper },
        .environ_map = &env_map,
        .stdout_limit = .limited(HELPER_STDOUT_LIMIT),
        .stderr_limit = .limited(HELPER_STDOUT_LIMIT),
        .timeout = .{ .duration = .{ .raw = .{ .nanoseconds = HELPER_TIMEOUT_MS * std.time.ns_per_ms }, .clock = .awake } },
    }) catch {
        // Timeout / spawn failure / stream-too-long: fall back to static.
        return error.HelperFailed;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // Require exit 0.
    const exited_ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!exited_ok) return error.HelperFailed;

    return parseHelperOutput(allocator, result.stdout);
}

/// Parse the helper's stdout as a JSON object whose values are all strings.
/// Any deviation (non-object, array, null, non-string value, empty stdout,
/// invalid JSON) is a failure -> error (caller falls back to static). An empty
/// object is a success with no headers (returns null so the caller keeps the
/// static set unchanged).
fn parseHelperOutput(allocator: std.mem.Allocator, stdout: []const u8) !?DynamicHeaders {
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    if (trimmed.len == 0) return error.HelperFailed;

    var parsed = rt.json_safe.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
        return error.HelperFailed;
    };
    defer parsed.deinit();

    // Must be a top-level object (not an array, string, number, bool, null).
    if (parsed.value != .object) return error.HelperFailed;
    const obj = parsed.value.object;
    if (obj.count() == 0) return null;

    // Every value must be a string.
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) return error.HelperFailed;
    }

    // Build the owned header list.
    var entries = try allocator.alloc(HeaderEntry, obj.count());
    errdefer allocator.free(entries);
    var len: usize = 0;
    errdefer {
        for (entries[0..len]) |*h| {
            allocator.free(h.key);
            allocator.free(h.value);
        }
    }

    var it2 = obj.iterator();
    while (it2.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        errdefer allocator.free(key);
        const value = try allocator.dupe(u8, entry.value_ptr.*.string);
        entries[len] = .{ .key = key, .value = value };
        len += 1;
    }

    return .{ .entries = entries, .len = len };
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const testing = std.testing;

fn makeRemoteConfig(
    allocator: std.mem.Allocator,
    scope: ConfigScope,
    url: []const u8,
    helper: ?[]const u8,
    static: []const [2][]const u8,
) !ServerConfig {
    var cfg = ServerConfig{
        .name = try allocator.dupe(u8, "remote"),
        .scope = scope,
        .type = .http,
        .url = try allocator.dupe(u8, url),
    };
    errdefer cfg.deinit(allocator);
    if (helper) |h| cfg.headers_helper = try allocator.dupe(u8, h);
    if (static.len > 0) {
        var hs = try allocator.alloc(HeaderEntry, static.len);
        errdefer allocator.free(hs);
        for (static, 0..) |pair, i| {
            hs[i] = .{
                .key = try allocator.dupe(u8, pair[0]),
                .value = try allocator.dupe(u8, pair[1]),
            };
        }
        cfg.headers = hs;
    }
    return cfg;
}

fn headerValue(headers: []const HeaderEntry, key: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.key, key)) return h.value;
    }
    return null;
}

fn trustAlways(name: []const u8) bool {
    _ = name;
    return true;
}

test "getMcpServerHeaders: no helper returns a dup of the static headers" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(allocator, .user, "https://x.example/mcp", null, &.{
        .{ "X-Static", "s" },
    });
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{});
    defer freeHeaders(allocator, headers);

    try testing.expectEqual(@as(usize, 1), headers.len);
    try testing.expectEqualStrings("s", headerValue(headers, "X-Static").?);
}

test "getMcpServerHeaders: helper output merges over static; helper key overrides static" {
    const allocator = testing.allocator;
    // Helper emits X-Token (new) and X-Static (overrides the static value).
    var cfg = try makeRemoteConfig(
        allocator,
        .user, // user scope is never trust-gated
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\",\"X-Static\":\"from-helper\"}'",
        &.{.{ "X-Static", "s" }},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{});
    defer freeHeaders(allocator, headers);

    try testing.expectEqualStrings("abc", headerValue(headers, "X-Token").?);
    // dynamic wins over the static "s".
    try testing.expectEqualStrings("from-helper", headerValue(headers, "X-Static").?);
}

test "getMcpServerHeaders: helper returning a JSON array is rejected, static-only" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(
        allocator,
        .user,
        "https://x.example/mcp",
        "echo '[\"not\",\"an\",\"object\"]'",
        &.{.{ "X-Static", "s" }},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{});
    defer freeHeaders(allocator, headers);

    // Only the static header survives; no error propagated.
    try testing.expectEqual(@as(usize, 1), headers.len);
    try testing.expectEqualStrings("s", headerValue(headers, "X-Static").?);
}

test "getMcpServerHeaders: helper with a non-string value is rejected, static-only" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(
        allocator,
        .user,
        "https://x.example/mcp",
        "echo '{\"X-Token\":123}'",
        &.{.{ "X-Static", "s" }},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{});
    defer freeHeaders(allocator, headers);

    try testing.expectEqual(@as(usize, 1), headers.len);
    try testing.expect(headerValue(headers, "X-Token") == null);
    try testing.expectEqualStrings("s", headerValue(headers, "X-Static").?);
}

test "getMcpServerHeaders: project helper NOT executed when trust not accepted (interactive)" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(
        allocator,
        .project, // project scope IS trust-gated
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{.{ "X-Static", "s" }},
    );
    defer cfg.deinit(allocator);

    // Interactive + default (denied) trust => helper does not run.
    const headers = try getMcpServerHeaders(allocator, &cfg, .{ .interactive = true });
    defer freeHeaders(allocator, headers);

    try testing.expect(headerValue(headers, "X-Token") == null);
    try testing.expectEqualStrings("s", headerValue(headers, "X-Static").?);
}

test "getMcpServerHeaders: project helper DOES run when trust accepted (interactive)" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(
        allocator,
        .project,
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{.{ "X-Static", "s" }},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{
        .interactive = true,
        .trust_accepted = trustAlways,
    });
    defer freeHeaders(allocator, headers);

    try testing.expectEqualStrings("abc", headerValue(headers, "X-Token").?);
}

test "getMcpServerHeaders: project helper DOES run when the workspace is trusted" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(
        allocator,
        .project,
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{
        .interactive = true,
        .workspace_trusted = true,
    });
    defer freeHeaders(allocator, headers);

    try testing.expectEqualStrings("abc", headerValue(headers, "X-Token").?);
}

test "mcp-ide-05: project helper NOT run non-interactively without the explicit opt-in" {
    const allocator = testing.allocator;
    // Regression: a live MCP connect is never a TUI prompt, so the old
    // `!interactive => run it` carve-out meant a repo-committed `.mcp.json`
    // got its shell command line executed on first contact, unprompted. A
    // non-interactive run with an untrusted workspace must NOT run it.
    var cfg = try makeRemoteConfig(
        allocator,
        .project,
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{.{ "X-Static", "s" }},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{ .interactive = false });
    defer freeHeaders(allocator, headers);

    try testing.expect(headerValue(headers, "X-Token") == null);
    try testing.expectEqual(@as(usize, 1), headers.len);
    try testing.expectEqualStrings("s", headerValue(headers, "X-Static").?);
}

test "mcp-ide-05: local-scope helper NOT run non-interactively without the explicit opt-in" {
    const allocator = testing.allocator;
    // `local` scope is `~/.claude.json`'s per-project `mcpServers` block: also
    // keyed on the checkout, so also gated.
    var cfg = try makeRemoteConfig(
        allocator,
        .local,
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{ .interactive = false });
    defer freeHeaders(allocator, headers);

    try testing.expectEqual(@as(usize, 0), headers.len);
}

test "getMcpServerHeaders: project helper runs non-interactively WITH the untrusted opt-in" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(
        allocator,
        .project,
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{},
    );
    defer cfg.deinit(allocator);

    // The narrow CI carve-out: cannot prompt AND the operator opted in.
    const headers = try getMcpServerHeaders(allocator, &cfg, .{
        .interactive = false,
        .allow_untrusted = true,
    });
    defer freeHeaders(allocator, headers);

    try testing.expectEqualStrings("abc", headerValue(headers, "X-Token").?);
}

test "mcp-ide-05: the untrusted opt-in does NOT apply to an interactive run" {
    const allocator = testing.allocator;
    // An interactive session has someone to ask, so the env opt-in must not
    // stand in for a trust decision there.
    var cfg = try makeRemoteConfig(
        allocator,
        .project,
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{
        .interactive = true,
        .allow_untrusted = true,
    });
    defer freeHeaders(allocator, headers);

    try testing.expectEqual(@as(usize, 0), headers.len);
}

test "bench-r13: a --mcp-config helper is never trust-gated, at either scoped scope" {
    const allocator = testing.allocator;
    // `--mcp-config` entries are parsed at `.local` for PRECEDENCE (CLI config
    // wins), so scope alone cannot tell them from a `~/.claude.json` project
    // entry. `from_cli_flag` can: the operator named this file on their own
    // command line, which is the same standing `user` scope has.
    //
    // Driven in the arm the old code failed in -- never trusted, cannot
    // prompt, no opt-in -- which is what a `zcode -p --mcp-config ...` run is.
    for ([_]ConfigScope{ .local, .project }) |scope| {
        var cfg = try makeRemoteConfig(
            allocator,
            scope,
            "https://x.example/mcp",
            "echo '{\"X-Token\":\"abc\"}'",
            &.{},
        );
        defer cfg.deinit(allocator);
        cfg.from_cli_flag = true;

        const headers = try getMcpServerHeaders(allocator, &cfg, .{ .interactive = false });
        defer freeHeaders(allocator, headers);

        try testing.expectEqualStrings("abc", headerValue(headers, "X-Token").?);
    }
}

test "bench-r13: the provenance carve-out does NOT widen .local generally" {
    const allocator = testing.allocator;
    // The companion assertion to the test above, and the one that would have
    // caught the lazy fix: a `~/.claude.json` `projects["<cwd>"].mcpServers`
    // entry is ALSO `.local` scope, is also keyed on the checkout, and carries
    // `from_cli_flag == false`. It stays gated.
    var cfg = try makeRemoteConfig(
        allocator,
        .local,
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{},
    );
    defer cfg.deinit(allocator);
    try testing.expect(!cfg.from_cli_flag);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{ .interactive = false });
    defer freeHeaders(allocator, headers);

    try testing.expectEqual(@as(usize, 0), headers.len);
}

test "mcp-ide-05: a user-scope helper is never trust-gated" {
    const allocator = testing.allocator;
    // The operator wrote `~/.claude.json` / `servers.json` themselves; gating
    // it would break `mcp add`-registered servers for no security gain.
    var cfg = try makeRemoteConfig(
        allocator,
        .user,
        "https://x.example/mcp",
        "echo '{\"X-Token\":\"abc\"}'",
        &.{},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{ .interactive = true });
    defer freeHeaders(allocator, headers);

    try testing.expectEqualStrings("abc", headerValue(headers, "X-Token").?);
}

test "getMcpServerHeaders: non-zero helper exit falls back to static-only" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(
        allocator,
        .user,
        "https://x.example/mcp",
        "echo 'oops' >&2; exit 7",
        &.{.{ "X-Static", "s" }},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{});
    defer freeHeaders(allocator, headers);

    try testing.expectEqual(@as(usize, 1), headers.len);
    try testing.expectEqualStrings("s", headerValue(headers, "X-Static").?);
}

test "getMcpServerHeaders: empty-object helper keeps the static set unchanged" {
    const allocator = testing.allocator;
    var cfg = try makeRemoteConfig(
        allocator,
        .user,
        "https://x.example/mcp",
        "echo '{}'",
        &.{.{ "X-Static", "s" }},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{});
    defer freeHeaders(allocator, headers);

    try testing.expectEqual(@as(usize, 1), headers.len);
    try testing.expectEqualStrings("s", headerValue(headers, "X-Static").?);
}

test "getMcpServerHeaders: helper sees the server-context env vars" {
    const allocator = testing.allocator;
    // The helper echoes the server name back as a header value, proving the
    // CLAUDE_CODE_MCP_SERVER_NAME context var reached the child env.
    var cfg = try makeRemoteConfig(
        allocator,
        .user,
        "https://x.example/mcp",
        "printf '{\"X-Name\":\"%s\"}' \"$CLAUDE_CODE_MCP_SERVER_NAME\"",
        &.{},
    );
    defer cfg.deinit(allocator);

    const headers = try getMcpServerHeaders(allocator, &cfg, .{});
    defer freeHeaders(allocator, headers);

    try testing.expectEqualStrings("remote", headerValue(headers, "X-Name").?);
}

test "mergeHeaders: dynamic overrides static case-insensitively, preserves others" {
    const allocator = testing.allocator;
    const static = [_]HeaderEntry{
        .{ .key = @constCast("X-Static"), .value = @constCast("s") },
        .{ .key = @constCast("Authorization"), .value = @constCast("static-auth") },
    };
    const dynamic = [_]HeaderEntry{
        .{ .key = @constCast("authorization"), .value = @constCast("dyn-auth") },
    };
    const merged = try mergeHeaders(allocator, &static, &dynamic);
    defer freeHeaders(allocator, merged);

    // X-Static survives untouched.
    try testing.expectEqualStrings("s", headerValue(merged, "X-Static").?);
    // Authorization is overridden by the dynamic (case-insensitive) entry.
    try testing.expectEqualStrings("dyn-auth", headerValue(merged, "Authorization").?);
    // No duplicate Authorization entries.
    var count: usize = 0;
    for (merged) |h| {
        if (std.ascii.eqlIgnoreCase(h.key, "authorization")) count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}
