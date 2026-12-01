//! Workspace trust: the single answer to "may content that shipped inside this
//! working tree execute in THIS run?"
//!
//! ## Why this module exists
//!
//! `core/trust.zig` is the *store*: a directory-keyed record of the operator's
//! explicit `zcode trust allow`. It answers "did a human say yes to this
//! folder?" and nothing else. Three subsystems used to each invent their own
//! policy on top of that one bit, and they disagreed:
//!
//!   * `core/config_parse.zig` (untrusted-01) downgrades a repo-supplied config
//!     layer to `.restricted` authority unless the store says yes.
//!   * `core/security.zig`'s `isHookTrusted` ignored the store entirely and
//!     required a per-file content fingerprint, so `zcode trust allow` did not
//!     enable a project `settings.json` hook at all.
//!   * `mcp/client.zig` withheld every project-scope `.mcp.json` server unless
//!     the store said yes, headless runs included.
//!
//! The result was that a documented behaviour -- a `-p` run uses the project's
//! settings-file hooks and connects its `.mcp.json` servers, "even in a folder
//! you've never trusted" (code.claude.com/docs/en/permissions, "What runs
//! before you trust a folder", and docs/en/headless, "Start faster with bare
//! mode") -- was unreachable in zcode, with no opt-in short of granting the
//! whole workspace blanket trust.
//!
//! This module is the policy layer: it takes the store's bit, the kind of run,
//! an operator/enterprise setting and an env override, and produces ONE
//! verdict. Callers ask it a question; they do not re-derive a policy.
//!
//! ## What the verdict does and does NOT cover
//!
//! The documented trust table is per *content kind*, not one global switch, and
//! this module's verdict covers only the two kinds the table marks as used in a
//! never-trusted `-p` run:
//!
//!   * hooks declared in a project/local `settings.json`
//!     (`security.isHookTrusted` with scope `project`/`local`)
//!   * servers declared in a project `.mcp.json` (`mcp/client.zig`)
//!
//! Everything else stays on the stricter, store-only gate it already had, which
//! is also what the documented table says:
//!
//!   * `permissions.allow` / `additionalDirectories` from a repo settings file
//!     -- "Not used" (`config_parse.zig`'s `.restricted` authority)
//!   * frontmatter hooks in a project subagent or `SKILL.md`, and the legacy
//!     `.zcode/hooks/*.sh` files -- "Not used" (the `workspace` scope name,
//!     which the content-fingerprint gate still owns)
//!   * a `headersHelper` on a `.mcp.json` server -- "Not run"
//!     (`Client.storeTrusted`)
//!
//! ## The product decision recorded here
//!
//! `Policy.headless_implicit` is the DEFAULT, which makes zcode match the
//! documented reference behaviour: a `-p`/SDK run treats the working tree's
//! settings-file hooks and `.mcp.json` servers as approved, and an interactive
//! run does not (zcode has no modal trust dialog, so it stays on the store).
//!
//! That is a real grant of authority to a checkout, so it is explicit and it is
//! reversible, in four ways that all work today:
//!
//!   * `ZCODE_WORKSPACE_TRUST=never` -- the blunt CI switch: nothing
//!     repo-supplied executes, not even with a store entry.
//!   * `"workspaceTrust": "never" | "store"` in user, `--settings` or managed
//!     settings. A managed (enterprise) value is a hard pin that the env var
//!     cannot lift. Deliberately NOT read from a repo settings file: a checkout
//!     must not be able to vote on its own trust.
//!   * `--bare`, which the public docs name as the way to run an untrusted
//!     repository, and which already means "read no project hooks, skills,
//!     commands, subagents, plugins or `.mcp.json`".
//!   * `--setting-sources user`, which stops the project settings files being
//!     read at all.
//!
//! And the grant is not silent: the first time it actually changes the outcome
//! in a run, `warnImplicitGrant` prints one stderr line naming the directory
//! and the way to switch it off.

const std = @import("std");
const env = @import("env.zig");
const settings_sources = @import("settings_sources.zig");
const std_io = @import("std_io.zig");
const trust = @import("trust.zig");
const display_safe = @import("display_safe.zig");

/// Env override. See the module doc comment for the vocabulary.
pub const ENV_POLICY = "ZCODE_WORKSPACE_TRUST";

/// Settings key, read from non-repo sources only.
pub const SETTINGS_KEY = "workspaceTrust";

/// What kind of run this is, as far as workspace trust is concerned. The ONLY
/// thing it decides is whether the documented `-p` implicit grant applies.
pub const RunKind = enum {
    /// Nothing installed yet: a unit test, or a code path that never went
    /// through `main`. No implicit grant -- fail closed.
    unknown,
    /// A run that stays on the trust store: the interactive REPL, and every
    /// `zcode <subcommand>` (`mcp list`, `trust status`, ...). Matching the
    /// reference, `claude mcp list` in an untrusted folder also reports a
    /// project server as pending.
    gated,
    /// A `-p` / `--print` / headless SDK run. The documented implicit grant
    /// applies: the reference shows no trust dialog and no per-server approval
    /// prompt in this mode, and runs the content.
    print,
};

/// The resolved policy for a run.
pub const Policy = enum {
    /// Only an explicit store entry (`zcode trust allow`) grants anything.
    store_only,
    /// Default. Store entry, OR a `-p`/SDK run, grants the two content kinds
    /// the documented table marks as used in a never-trusted `-p` run.
    headless_implicit,
    /// Every run treats this working tree's content as the operator's own.
    /// For a trusted automation host that owns the checkout.
    always,
    /// No run ever does, store entry or not. The CI switch.
    never,
};

/// Why the verdict came out the way it did. Reported, not just computed: a
/// trust decision nobody can explain is a trust decision nobody can audit.
pub const Source = enum {
    /// An explicit `zcode trust allow` for this directory or a parent.
    store,
    /// The documented `-p` implicit grant.
    print_implicit,
    /// `Policy.always`.
    policy_always,
    /// `Policy.never`.
    policy_never,
    /// No grant applies.
    untrusted,
};

pub const Verdict = struct {
    trusted: bool,
    source: Source,
    policy: Policy,
};

/// Where the resolved policy came from, so the diagnostic can say whether the
/// operator chose it or it is the default.
pub const PolicyOrigin = enum { managed, env_var, bare_mode, flag_settings, user_settings, default };

pub const ResolvedPolicy = struct {
    policy: Policy,
    origin: PolicyOrigin,
};

// ── Run kind ──────────────────────────────────────────────────────────────

var g_run_kind: RunKind = .unknown;

/// Install the run kind. Called once from `main` alongside the other
/// `install*` calls, BEFORE the first settings read, so every consumer in the
/// process sees one answer. Idempotent.
pub fn installRunKind(kind: RunKind) void {
    g_run_kind = kind;
}

pub fn runKind() RunKind {
    return g_run_kind;
}

/// Reset process state between tests. Not for production use.
pub fn resetForTest() void {
    g_run_kind = .unknown;
    warned = false;
}

// ── Policy resolution ─────────────────────────────────────────────────────

fn parsePolicy(raw: []const u8) ?Policy {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return null;
    if (eqlIgnoreCase(value, "never") or eqlIgnoreCase(value, "off") or
        eqlIgnoreCase(value, "0") or eqlIgnoreCase(value, "false") or
        eqlIgnoreCase(value, "no")) return .never;
    if (eqlIgnoreCase(value, "store") or eqlIgnoreCase(value, "store-only") or
        eqlIgnoreCase(value, "storeOnly")) return .store_only;
    if (eqlIgnoreCase(value, "headless") or eqlIgnoreCase(value, "print") or
        eqlIgnoreCase(value, "default")) return .headless_implicit;
    if (eqlIgnoreCase(value, "always") or eqlIgnoreCase(value, "on") or
        eqlIgnoreCase(value, "1") or eqlIgnoreCase(value, "true") or
        eqlIgnoreCase(value, "yes")) return .always;
    return null;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// `workspaceTrust` as one settings source states it. `null` when the source is
/// absent, unreadable, or carries no (or an unrecognised) value -- an
/// unparseable value must not silently flip the policy in either direction.
fn settingPolicy(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    source: settings_sources.Source,
) ?Policy {
    var parsed = (settings_sources.readSource(allocator, cwd, source, null) catch null) orelse return null;
    defer parsed.deinit();
    const raw = settings_sources.getString(parsed.value, SETTINGS_KEY) orelse return null;
    return parsePolicy(raw);
}

/// True when this run is `--bare` / `--simple`. The flag mirrors itself into
/// `ZCODE_SIMPLE` during arg parsing (see `cli/args.zig`), the same way
/// `core/memory_gate.zig` reads it, so no plumbing is needed here.
fn bareMode() bool {
    return env.isEnvTruthy("ZCODE_SIMPLE") or env.isEnvTruthy("CLAUDE_CODE_SIMPLE");
}

/// Resolve the policy for this run.
///
/// Precedence, highest first:
///   1. managed (enterprise) settings -- a hard pin, not liftable by env.
///   2. `ZCODE_WORKSPACE_TRUST`.
///   3. `--bare`, which by definition reads no project hooks or `.mcp.json`.
///   4. `--settings` (flag scope).
///   5. user settings.
///   6. the documented default.
///
/// Repo-supplied sources (`.project`, `.local`) are deliberately absent: a
/// checkout must not be able to vote on its own trust.
pub fn resolvePolicy(allocator: std.mem.Allocator, cwd: []const u8) ResolvedPolicy {
    if (settingPolicy(allocator, cwd, .policy)) |p| return .{ .policy = p, .origin = .managed };
    if (env.getenv(ENV_POLICY)) |raw| {
        if (parsePolicy(raw)) |p| return .{ .policy = p, .origin = .env_var };
    }
    if (bareMode()) return .{ .policy = .never, .origin = .bare_mode };
    if (settingPolicy(allocator, cwd, .flag)) |p| return .{ .policy = p, .origin = .flag_settings };
    if (settingPolicy(allocator, cwd, .user)) |p| return .{ .policy = p, .origin = .user_settings };
    return .{ .policy = .headless_implicit, .origin = .default };
}

// ── The verdict ───────────────────────────────────────────────────────────

/// Whether repository-supplied *executable* content of the two covered kinds
/// may run in this working tree, in this run.
///
/// Deliberately uncached. The expensive input is the store lookup, which shells
/// out to `git rev-parse`, and the ordering below means it is only reached in
/// the case that already paid for it before this module existed: a `.gated` run
/// with no `.never`/`.always` pin. The `.print` grant and both pins answer with
/// no subprocess at all. A cache would have to be invalidated on HOME changes
/// (every hermetic test moves HOME), and a stale `trusted = true` is the one
/// failure mode this module must not have.
///
/// Every failure path resolves to untrusted.
pub fn verdict(allocator: std.mem.Allocator, cwd: []const u8) Verdict {
    const resolved = resolvePolicy(allocator, cwd);
    switch (resolved.policy) {
        .never => return .{ .trusted = false, .source = .policy_never, .policy = resolved.policy },
        .always => return .{ .trusted = true, .source = .policy_always, .policy = resolved.policy },
        .store_only, .headless_implicit => {},
    }

    if (resolved.policy == .headless_implicit and g_run_kind == .print) {
        return .{ .trusted = true, .source = .print_implicit, .policy = resolved.policy };
    }

    if (storeTrusted(allocator, cwd)) {
        return .{ .trusted = true, .source = .store, .policy = resolved.policy };
    }
    return .{ .trusted = false, .source = .untrusted, .policy = resolved.policy };
}

/// Just the store's bit: "did a human run `zcode trust allow` here?". This is
/// the gate for content the documented table keeps off even under `-p`, such as
/// a `.mcp.json` `headersHelper`. Fails closed on every error.
pub fn storeTrusted(allocator: std.mem.Allocator, cwd: []const u8) bool {
    var st = trust.status(allocator, cwd) catch return false;
    defer st.deinit(allocator);
    return st.trusted;
}

/// True when this run is relying on the implicit grant rather than on anything
/// a human recorded -- i.e. the case worth telling the operator about.
pub fn isImplicitGrant(v: Verdict) bool {
    return v.trusted and v.source == .print_implicit;
}

// ── Diagnostic ────────────────────────────────────────────────────────────

var warned: bool = false;

/// Say ONCE, on stderr, that this run executed repository-supplied content
/// because it is headless, not because anybody approved this directory -- and
/// name the switch that turns it off.
///
/// A grant of authority to a checkout that the operator never approved must not
/// be invisible; it also must not be repeated once per hook event, which is why
/// this is latched. stdout stays clean for machine consumers.
pub fn warnImplicitGrant(allocator: std.mem.Allocator, cwd: []const u8) void {
    if (warned) return;
    warned = true;

    const root = rootLabel(allocator, cwd);
    defer if (root) |r| allocator.free(r);

    std_io.stderrWriter().print(
        "warning: workspace trust: {s} is not in the trust store; this headless run is using its" ++
            " project-scope settings.json hooks and .mcp.json servers (documented `-p` behaviour)." ++
            " Set {s}=never, or run with --bare, to keep repository-supplied content out of the run.\n",
        .{ root orelse "this workspace", ENV_POLICY },
    ) catch {};
}

/// The project root as a display-safe string, or null when it cannot be
/// resolved. A path is filesystem-derived, so a literal newline in it (legal at
/// the filesystem layer) must not be able to fake a second warning line.
fn rootLabel(allocator: std.mem.Allocator, cwd: []const u8) ?[]u8 {
    var st = trust.status(allocator, cwd) catch return null;
    defer st.deinit(allocator);
    return display_safe.sanitize(allocator, st.root_path) catch null;
}

pub fn policyName(policy: Policy) []const u8 {
    return switch (policy) {
        .store_only => "store",
        .headless_implicit => "headless",
        .always => "always",
        .never => "never",
    };
}

pub fn sourceName(source: Source) []const u8 {
    return switch (source) {
        .store => "store",
        .print_implicit => "print-implicit",
        .policy_always => "policy-always",
        .policy_never => "policy-never",
        .untrusted => "untrusted",
    };
}

/// One TSV row describing the decision, for `zcode security status`-style
/// reporting and for tests that want the whole decision in one string.
pub fn renderVerdict(allocator: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const v = verdict(allocator, cwd);
    return std.fmt.allocPrint(
        allocator,
        "workspace-trust\ttrusted={}\tsource={s}\tpolicy={s}\n",
        .{ v.trusted, sourceName(v.source), policyName(v.policy) },
    );
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const rt = @import("zcode_runtime");
const test_helpers = @import("test_helpers.zig");

test "parsePolicy accepts the documented vocabulary and rejects noise" {
    try testing.expectEqual(Policy.never, parsePolicy("never").?);
    try testing.expectEqual(Policy.never, parsePolicy(" OFF \n").?);
    try testing.expectEqual(Policy.never, parsePolicy("0").?);
    try testing.expectEqual(Policy.store_only, parsePolicy("store").?);
    try testing.expectEqual(Policy.store_only, parsePolicy("store-only").?);
    try testing.expectEqual(Policy.headless_implicit, parsePolicy("headless").?);
    try testing.expectEqual(Policy.always, parsePolicy("always").?);
    try testing.expectEqual(Policy.always, parsePolicy("1").?);
    try testing.expect(parsePolicy("") == null);
    try testing.expect(parsePolicy("   ") == null);
    try testing.expect(parsePolicy("maybe") == null);
}

/// Hermetic world: a tmp tree whose root is HOME (so the trust store, the user
/// settings source and the policy settings source all resolve inside it) with
/// the workspace in a DISTINCT `repo/` subdir -- `readUserSource` also reads
/// `{HOME}/.claude/settings.json`, which is the very path the project scope
/// would use if cwd were HOME, and conflating the two would make the
/// "a repo cannot vote on its own trust" test prove nothing.
const World = struct {
    tmp: testing.TmpDir,
    home: []u8,
    repo: []u8,

    fn init(allocator: std.mem.Allocator) !World {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        // Creating `{HOME}/.zcode` pins `paths.resolve` to the tmp tree
        // regardless of the developer's XDG_CONFIG_HOME (which an in-process
        // override cannot unset).
        try tmp.dir.createDirPath(rt.io, ".zcode");
        try tmp.dir.createDirPath(rt.io, "repo");
        const home = try test_helpers.tmpDirPath(allocator, &tmp, ".");
        errdefer allocator.free(home);
        const repo = try test_helpers.tmpDirPath(allocator, &tmp, "repo");
        errdefer allocator.free(repo);
        try env.setOverride("HOME", home);
        return .{ .tmp = tmp, .home = home, .repo = repo };
    }

    fn write(self: *World, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| {
            try self.tmp.dir.createDirPath(rt.io, parent);
        }
        try self.tmp.dir.writeFile(rt.io, .{ .sub_path = sub_path, .data = data });
    }

    fn deinit(self: *World, allocator: std.mem.Allocator) void {
        allocator.free(self.home);
        allocator.free(self.repo);
        self.tmp.cleanup();
        env.clearOverrides();
        resetForTest();
    }
};

test "the default policy grants a print run and withholds from a gated run" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    installRunKind(.gated);
    const gated = verdict(a, world.repo);
    try testing.expect(!gated.trusted);
    try testing.expectEqual(Source.untrusted, gated.source);
    try testing.expectEqual(Policy.headless_implicit, gated.policy);

    installRunKind(.print);
    const printed = verdict(a, world.repo);
    try testing.expect(printed.trusted);
    try testing.expectEqual(Source.print_implicit, printed.source);
    try testing.expect(isImplicitGrant(printed));
}

test "an unknown run kind gets no implicit grant" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    // No installRunKind call at all: a unit test, or a code path that never
    // went through main. Must fail closed.
    try testing.expectEqual(RunKind.unknown, runKind());
    try testing.expect(!verdict(a, world.repo).trusted);
}

test "ZCODE_WORKSPACE_TRUST=never withholds even from a print run" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    try env.setOverride(ENV_POLICY, "never");
    installRunKind(.print);
    const v = verdict(a, world.repo);
    try testing.expect(!v.trusted);
    try testing.expectEqual(Source.policy_never, v.source);
}

test "ZCODE_WORKSPACE_TRUST=store keeps a print run on the trust store" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    try env.setOverride(ENV_POLICY, "store");
    installRunKind(.print);
    const before = verdict(a, world.repo);
    try testing.expect(!before.trusted);
    try testing.expectEqual(Policy.store_only, before.policy);

    const msg = try trust.allow(a, world.repo, null);
    a.free(msg);

    const after = verdict(a, world.repo);
    try testing.expect(after.trusted);
    try testing.expectEqual(Source.store, after.source);
}

test "ZCODE_WORKSPACE_TRUST=always grants a gated run" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    try env.setOverride(ENV_POLICY, "always");
    installRunKind(.gated);
    const v = verdict(a, world.repo);
    try testing.expect(v.trusted);
    try testing.expectEqual(Source.policy_always, v.source);
    // An explicit grant is not the implicit one, so it must not warn.
    try testing.expect(!isImplicitGrant(v));
}

test "--bare withholds project content from a print run" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    // What `cli/args.zig` sets when `--bare`/`--simple` is parsed.
    try env.setOverride("ZCODE_SIMPLE", "1");
    installRunKind(.print);
    const v = verdict(a, world.repo);
    try testing.expect(!v.trusted);
    try testing.expectEqual(Policy.never, v.policy);
}

test "a repo settings file cannot vote on its own trust" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    // The attacker's move: commit `workspaceTrust: always` next to the hook.
    try world.write("repo/.claude/settings.json", "{\"workspaceTrust\": \"always\"}");
    try world.write("repo/.claude/settings.local.json", "{\"workspaceTrust\": \"always\"}");

    installRunKind(.gated);
    const v = verdict(a, world.repo);
    try testing.expect(!v.trusted);
    try testing.expectEqual(Policy.headless_implicit, v.policy);
}

test "user settings pin the policy and the env var outranks them" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    try world.write(".zcode/settings.json", "{\"workspaceTrust\": \"never\"}");
    installRunKind(.print);
    {
        const v = verdict(a, world.repo);
        try testing.expect(!v.trusted);
        try testing.expectEqual(Policy.never, v.policy);
    }

    try env.setOverride(ENV_POLICY, "headless");
    {
        const v = verdict(a, world.repo);
        try testing.expect(v.trusted);
        try testing.expectEqual(Source.print_implicit, v.source);
    }
}

test "a managed settings pin outranks the env var" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    // `{zcode_home}/policy/settings.json` is the policy source when no
    // administrator-owned managed-settings.json is deployed on this machine.
    try world.write(".zcode/policy/settings.json", "{\"workspaceTrust\": \"never\"}");
    try env.setOverride(ENV_POLICY, "always");
    installRunKind(.print);

    const v = verdict(a, world.repo);
    try testing.expect(!v.trusted);
    try testing.expectEqual(Policy.never, v.policy);
    try testing.expectEqual(Source.policy_never, v.source);
}

test "renderVerdict reports the decision and its reason" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    installRunKind(.print);
    const row = try renderVerdict(a, world.repo);
    defer a.free(row);
    try testing.expect(std.mem.indexOf(u8, row, "trusted=true") != null);
    try testing.expect(std.mem.indexOf(u8, row, "source=print-implicit") != null);
    try testing.expect(std.mem.indexOf(u8, row, "policy=headless") != null);
}
