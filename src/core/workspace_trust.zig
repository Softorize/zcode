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
//!   * `permissions.allow`, `permissions.defaultMode`, `additionalDirectories`
//!     and the GRANTING half of `sandbox.*` from a repo settings file -- "Not
//!     used" -- in EVERY kind of run, `-p` included. `repoGrantsAllowed` is
//!     the one predicate for that: the store bit or the explicit `always`
//!     policy (withdrawn by `never` and by `--restricted`), never the
//!     implicit `-p` grant.
//!   * frontmatter hooks in a project subagent or `SKILL.md`, and the legacy
//!     `.zcode/hooks/*.sh` files -- "Not used" (the `workspace` scope name,
//!     which the content-fingerprint gate still owns)
//!   * a `headersHelper` on a `.mcp.json` server -- "Not run"
//!     (`Client.storeTrusted`)
//!
//! ## The product decision recorded here
//!
//! `Policy.headless_implicit` is the DEFAULT on an unmanaged machine, which
//! makes zcode match the documented reference behaviour: a `-p`/SDK run treats
//! the working tree's settings-file hooks and `.mcp.json` servers as approved,
//! and an interactive run does not (zcode has no modal trust dialog, so it
//! stays on the store).
//!
//! On a MANAGED machine -- a managed config (`managed.toml` / `managed.d`) is
//! applied, or an administrator-owned managed-settings.json is deployed -- the
//! default is `store_only` instead: a fleet that deployed policy did not ask
//! for repository authors to run commands on its CI runners, and the old
//! default made it opt out of that by a key nobody told it about. The
//! administrator pins the value explicitly with `workspace_trust` in the
//! managed TOML or `workspaceTrust` in managed-settings.json; when both are
//! set, the stricter one holds.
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
//! in a run, `warnGrant` prints one stderr line naming the directory, the file
//! and the way to switch it off.
//!
//! The same line covers the other way this module widened an existing grant: a
//! `zcode trust allow` entry recorded before it existed was recorded when
//! `isHookTrusted` ignored the store, i.e. when it did NOT authorise a project
//! `settings.json` hook. It does now, so `warnGrant` reports a store-backed
//! grant too -- see `GrantNotice.store` for why that is a diagnostic rather
//! than a store version bump.

const std = @import("std");
const env = @import("env.zig");
const settings_sources = @import("settings_sources.zig");
const std_io = @import("std_io.zig");
const trust = @import("trust.zig");
const display_safe = @import("display_safe.zig");
const restricted_mode = @import("restricted_mode.zig");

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
    memo_valid = false;
    grants_memo_valid = false;
    managed_pin = null;
    managed_present = false;
}

// ── Managed TOML pin ──────────────────────────────────────────────────────

/// `workspace_trust` from the managed TOML tier, and whether any managed TOML
/// file is applied at all. Installed by `main` from
/// `config_parse.peekManagedTrustPin` BEFORE the first settings read: trust
/// is decided before the config is loaded (the config load itself asks it).
var managed_pin: ?Policy = null;
var managed_present: bool = false;

pub fn installManagedPin(present: bool, pin: ?Policy) void {
    managed_present = present;
    managed_pin = pin;
    memo_valid = false;
    grants_memo_valid = false;
}

/// Is this machine managed, as far as the trust default is concerned?
pub fn managedMachine() bool {
    return managed_present or settings_sources.policySourceIsAdminOwned();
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

/// `parsePolicy` for the config parser, which validates the managed TOML key.
pub fn parsePolicyName(raw: []const u8) ?Policy {
    return parsePolicy(raw);
}

/// How much a policy grants, for picking the stricter of two pins.
fn grantRank(policy: Policy) u8 {
    return switch (policy) {
        .never => 0,
        .store_only => 1,
        .headless_implicit => 2,
        .always => 3,
    };
}

fn stricter(a: ?Policy, b: ?Policy) ?Policy {
    const x = a orelse return b;
    const y = b orelse return x;
    return if (grantRank(x) <= grantRank(y)) x else y;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// `workspaceTrust` as one settings source states it. `null` when the source is
/// absent, unreadable, or carries no (or an unrecognised) value -- an
/// unparseable value must not silently flip the policy in either direction.
///
/// Read through `readSourceIgnoringSelection`, NOT `readSource`: this key is a
/// safety pin, and `readSource` returns null for a source `--setting-sources`
/// left out before it reads anything. With the ordinary read, a user-scope
/// `{"workspaceTrust": "never"}` plus `--setting-sources project` resolved to
/// "absent" and fell through to the default implicit grant -- an operator's
/// explicit opt-out failing open in exactly the direction that executes
/// repository-supplied commands. The selection chooses which files configure
/// the session; it does not get a vote on whether the brake works.
fn settingPolicy(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    source: settings_sources.Source,
) ?Policy {
    var parsed = (settings_sources.readSourceIgnoringSelection(allocator, cwd, source, null) catch null) orelse return null;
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
    // The policy settings source and the managed TOML `workspace_trust` are
    // both the administrator's; when both pin, the stricter one holds.
    if (stricter(settingPolicy(allocator, cwd, .policy), managed_pin)) |p| return .{ .policy = p, .origin = .managed };
    if (env.getenv(ENV_POLICY)) |raw| {
        if (parsePolicy(raw)) |p| return .{ .policy = p, .origin = .env_var };
    }
    if (bareMode()) return .{ .policy = .never, .origin = .bare_mode };
    if (settingPolicy(allocator, cwd, .flag)) |p| return .{ .policy = p, .origin = .flag_settings };
    if (settingPolicy(allocator, cwd, .user)) |p| return .{ .policy = p, .origin = .user_settings };
    // The documented `-p` grant is the unmanaged default only. See the module
    // comment's product decision.
    if (managedMachine()) return .{ .policy = .store_only, .origin = .default };
    return .{ .policy = .headless_implicit, .origin = .default };
}

// ── The verdict ───────────────────────────────────────────────────────────

/// Memo for `verdict`. The verdict is asked for once per hook event PER
/// settings file (`hooks.runConfiguredFromSources`' source loop) and once per
/// scoped MCP config load, and computing it costs up to four settings-file
/// reads with a JSON parse each plus, in a `.gated` run, a `git rev-parse` fork
/// inside `trust.status`. Before this module existed the hook path did none of
/// that -- `security.isHookTrusted` never consulted the store -- so leaving it
/// uncached put a subprocess on a path that previously forked nothing.
///
/// The key is a hash of every input outside this module that can change the
/// answer, so a cached `trusted = true` cannot outlive the thing that granted
/// it:
///   * `cwd` (the workspace being judged);
///   * `HOME` / `XDG_CONFIG_HOME`, which is where `paths.resolve` finds the
///     trust store and the user and policy settings files -- every hermetic
///     test moves HOME;
///   * the `ZCODE_WORKSPACE_TRUST` raw value, the `--bare` env mirrors and the
///     test build's managed-settings relocation;
///   * the installed `--settings` value (the `flag` policy source);
///   * the run kind;
///   * `trust.mutationEpoch()`, so a `trust allow`/`revoke` in this process
///     invalidates the store bit.
///
/// What it does NOT notice is one of those settings files being edited on disk
/// mid-process. That is deliberate: a run reads its settings once, and the
/// alternative is re-reading four files per hook event.
var memo_key: u64 = 0;
var memo_valid: bool = false;
var memo_verdict: Verdict = undefined;

fn memoKey(cwd: []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    // Length-prefix every string: otherwise ("/a", "/b") and ("/a/b", "")
    // hash alike, and a cache hit across two different workspaces is exactly
    // the stale-grant failure this key exists to prevent.
    for ([_][]const u8{
        cwd,
        env.getenv("HOME") orelse "",
        env.getenv("XDG_CONFIG_HOME") orelse "",
        env.getenv(ENV_POLICY) orelse "",
        env.getenv("ZCODE_SIMPLE") orelse "",
        env.getenv("CLAUDE_CODE_SIMPLE") orelse "",
        // Relocates the managed (policy) settings file in a test build, so it
        // relocates the hard pin this module reads from it.
        env.getenv("ZCODE_MANAGED_SETTINGS_JSON") orelse "",
        settings_sources.installedFlagSource() orelse "",
    }) |s| {
        h.update(std.mem.asBytes(&@as(u64, s.len)));
        h.update(s);
    }
    h.update(&[_]u8{@backingInt(g_run_kind)});
    h.update(&[_]u8{ if (managed_present) 1 else 0, if (managed_pin) |p| @as(u8, @backingInt(p)) + 1 else 0 });
    h.update(std.mem.asBytes(&trust.mutationEpoch()));
    return h.final();
}

/// Whether repository-supplied *executable* content of the two covered kinds
/// may run in this working tree, in this run.
///
/// Every failure path resolves to untrusted.
pub fn verdict(allocator: std.mem.Allocator, cwd: []const u8) Verdict {
    const key = memoKey(cwd);
    if (memo_valid and memo_key == key) return memo_verdict;
    const computed = computeVerdict(allocator, cwd);
    memo_key = key;
    memo_valid = true;
    memo_verdict = computed;
    return computed;
}

/// How many times the full computation has run in this process. Only a test
/// can tell a memo hit from a miss by its result, so this is how the memo and
/// its invalidation are asserted on.
var computations: usize = 0;

pub fn verdictComputations() usize {
    return computations;
}

fn computeVerdict(allocator: std.mem.Allocator, cwd: []const u8) Verdict {
    computations += 1;
    return verdictForRunKind(allocator, cwd, g_run_kind);
}

/// The verdict a run of `kind` WOULD get in this working tree, without
/// touching the memo, the warning latch or the installed run kind. For the
/// inventory commands (`zcode hooks list`), which run `.gated` themselves but
/// have to tell the operator what a `-p` run would execute.
pub fn verdictForRunKind(allocator: std.mem.Allocator, cwd: []const u8, kind: RunKind) Verdict {
    const resolved = resolvePolicy(allocator, cwd);
    switch (resolved.policy) {
        .never => return .{ .trusted = false, .source = .policy_never, .policy = resolved.policy },
        .always => return .{ .trusted = true, .source = .policy_always, .policy = resolved.policy },
        .store_only, .headless_implicit => {},
    }

    if (resolved.policy == .headless_implicit and kind == .print) {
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

/// May a repository settings file (`.claude/settings.json`,
/// `.claude/settings.local.json`) GRANT authority in this run --
/// `permissions.allow`, `permissions.defaultMode`,
/// `permissions.additionalDirectories`, and the granting half of `sandbox.*`?
///
/// The documented table marks all of them "Not used" before trust in every
/// column, `-p` included, so this is an EXPLICIT operator decision and never
/// the implicit `-p` grant above, which covers hooks and `.mcp.json` only: a
/// `zcode trust allow` store entry, or the `always` policy ("every run treats
/// the working tree's content as the operator's own", which a managed pin
/// overrides). Two things withdraw it: a `never` policy ("nothing
/// repo-supplied executes, store entry or not") and `--restricted` ("loads
/// only managed settings and `--settings`"). Every error resolves to "no".
///
/// Memoised like `verdict`, on the same key: it is asked once per repository
/// scope by each of four readers at startup, and the store lookup forks git.
pub fn repoGrantsAllowed(allocator: std.mem.Allocator, cwd: []const u8) bool {
    if (restricted_mode.active()) return false;
    const key = memoKey(cwd);
    if (grants_memo_valid and grants_memo_key == key) return grants_memo_value;
    const value = blk: {
        switch (resolvePolicy(allocator, cwd).policy) {
            .never => break :blk false,
            .always => break :blk true,
            .store_only, .headless_implicit => break :blk storeTrusted(allocator, cwd),
        }
    };
    grants_memo_key = key;
    grants_memo_valid = true;
    grants_memo_value = value;
    return value;
}

var grants_memo_key: u64 = 0;
var grants_memo_valid: bool = false;
var grants_memo_value: bool = false;

/// What a trusted verdict is leaning on, when that is something the operator
/// should be told about.
pub const GrantNotice = enum {
    /// Nothing to report: untrusted, or an explicit `always`/`never` policy the
    /// operator set themselves.
    none,
    /// The documented `-p` implicit grant: nobody approved this directory.
    print_implicit,
    /// A `zcode trust allow` entry.
    ///
    /// Reported too, because the authority that entry carries is WIDER than the
    /// authority it was recorded under. Before this module, `isHookTrusted`
    /// ignored the store, so `zcode trust allow` did not enable a project
    /// `settings.json` hook at all; an entry written by an older zcode now
    /// authorises every command string in that repository's settings files on
    /// the next `git pull`, with no fresh consent. The alternative -- versioning
    /// the store so old entries grant nothing until re-approved -- would break
    /// every operator who did approve their checkout, to tell them the same
    /// thing this line tells them.
    store,
};

pub fn grantNotice(v: Verdict) GrantNotice {
    if (!v.trusted) return .none;
    return switch (v.source) {
        .print_implicit => .print_implicit,
        .store => .store,
        .policy_always, .policy_never, .untrusted => .none,
    };
}

/// True when this run is relying on the implicit grant rather than on anything
/// a human recorded.
pub fn isImplicitGrant(v: Verdict) bool {
    return grantNotice(v) == .print_implicit;
}

/// Which content kind the grant is about, so the diagnostic can name the right
/// file and the right way to withdraw it.
pub const ContentKind = enum { settings_hooks, mcp_servers };

// ── Diagnostic ────────────────────────────────────────────────────────────

var warned: bool = false;

/// Whether this run has already emitted its one workspace-trust line. Exposed
/// so a test can assert that a grant was announced without capturing the
/// process's stderr, and so a future `zcode security status` can report it.
pub fn grantWarned() bool {
    return warned;
}

/// Say ONCE, on stderr, that this run let repository-supplied content execute
/// on the strength of something other than a decision taken about this content
/// -- and name the way to withdraw it.
///
/// A grant of authority to a checkout must not be invisible, and that is true
/// of both notices: the headless grant, which nobody approved, and the store
/// entry, which was approved when it meant less than it does now. It also must
/// not be repeated once per hook event, which is why this is latched. stdout
/// stays clean for machine consumers.
pub fn warnGrant(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    v: Verdict,
    kind: ContentKind,
    subject: ?[]const u8,
) void {
    const notice = grantNotice(v);
    if (notice == .none) return;
    if (warned) return;
    warned = true;

    const root = rootLabel(allocator, cwd);
    defer if (root) |r| allocator.free(r);

    // A path is filesystem-derived, so a literal newline in it (legal at the
    // filesystem layer) must not be able to fake a second warning line.
    const safe_subject: ?[]u8 = if (subject) |s| (display_safe.sanitize(allocator, s) catch null) else null;
    defer if (safe_subject) |s| allocator.free(s);

    const what: []const u8 = switch (kind) {
        .settings_hooks => "project-scope settings.json hooks",
        .mcp_servers => "project .mcp.json servers",
    };
    const where: []const u8 = safe_subject orelse switch (kind) {
        .settings_hooks => ".claude/settings.json",
        .mcp_servers => ".mcp.json",
    };

    switch (notice) {
        .none => unreachable,
        .print_implicit => std_io.stderrWriter().print(
            "warning: workspace trust: {s} is not in the trust store; this headless run is using its" ++
                " {s} ({s}) -- documented `-p` behaviour." ++
                " Set {s}=never, or run with --bare, to keep repository-supplied content out of the run.\n",
            .{ root orelse "this workspace", what, where, ENV_POLICY },
        ) catch {},
        .store => std_io.stderrWriter().print(
            "warning: workspace trust: {s} is in the trust store (`zcode trust allow`), so this run is" ++
                " using its {s} ({s}) -- which a grant recorded by a zcode older than this one did not" ++
                " cover. {s}, or set {s}=never, to withdraw it.\n",
            .{
                root orelse "this workspace",
                what,
                where,
                switch (kind) {
                    .settings_hooks => "Run `zcode trust hook-revoke <file>` to block just that file, or `zcode trust revoke`",
                    .mcp_servers => "Run `zcode trust revoke`",
                },
                ENV_POLICY,
            },
        ) catch {},
    }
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
        // Run kind, warning latch and verdict memo are process state: clear
        // them on the way in as well as out.
        resetForTest();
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

test "the verdict is computed once per run, and a trust-store write invalidates it" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    // A `.gated` run is the expensive case: no pin and no implicit grant, so
    // the computation reads the policy, flag and user settings files and then
    // forks `git rev-parse` inside `trust.status`. `hooks.runConfiguredFromSources`
    // asks for this once per settings file per hook EVENT, so paying for it
    // every time puts a subprocess on a path that previously forked nothing.
    installRunKind(.gated);
    const before = verdictComputations();
    for (0..8) |_| try testing.expect(!verdict(a, world.repo).trusted);
    try testing.expectEqual(@as(usize, 1), verdictComputations() - before);

    // ...and the memo must not outlive what it was keyed on. `zcode trust allow`
    // in this process is the case a cached `trusted = false` would silently
    // survive.
    const msg = try trust.allow(a, world.repo, null);
    a.free(msg);
    try testing.expect(verdict(a, world.repo).trusted);
    try testing.expectEqual(@as(usize, 2), verdictComputations() - before);

    // A different working tree is a different question, so it does not read
    // the first one's answer out of the memo.
    _ = verdict(a, world.home);
    try testing.expectEqual(@as(usize, 3), verdictComputations() - before);
}

test "a user-scope never pin survives --setting-sources project" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);
    defer settings_sources.installEnabledSources(null);

    try world.write(".zcode/settings.json", "{\"workspaceTrust\": \"never\"}");
    installRunKind(.print);

    // `--setting-sources project` says which files CONFIGURE the session. It
    // must not be able to drop a safety pin: reading `workspaceTrust` through
    // `readSource` returned null for the disabled user source before opening
    // the file, so the operator's explicit `never` resolved to "absent" and
    // fell through to the default implicit grant -- failing open in exactly
    // the direction that executes repository-supplied commands.
    settings_sources.installEnabledSources(.{ .user = false, .project = true, .local = true });
    const v = verdict(a, world.repo);
    try testing.expect(!v.trusted);
    try testing.expectEqual(Policy.never, v.policy);
    try testing.expectEqual(Source.policy_never, v.source);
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

test "on a managed machine the default is store, so a print run withholds" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    installRunKind(.print);
    installManagedPin(true, null);
    const v = verdict(a, world.repo);
    try testing.expect(!v.trusted);
    try testing.expectEqual(Policy.store_only, v.policy);

    // Unmanaged again: the documented `-p` grant is back.
    installManagedPin(false, null);
    try testing.expect(verdict(a, world.repo).trusted);
}

test "a managed TOML pin outranks the env var and the stricter managed pin holds" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    installRunKind(.print);
    try env.setOverride(ENV_POLICY, "always");
    installManagedPin(true, .store_only);
    {
        const v = verdict(a, world.repo);
        try testing.expect(!v.trusted);
        try testing.expectEqual(Policy.store_only, v.policy);
    }
    // The policy settings tier says `never`: stricter than the TOML `store`.
    try world.write(".zcode/policy/settings.json", "{\"workspaceTrust\": \"never\"}");
    installManagedPin(true, .store_only);
    try testing.expectEqual(Policy.never, verdict(a, world.repo).policy);
}

test "verdictForRunKind answers for a print run from a gated one, without touching the memo" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    installRunKind(.gated);
    try testing.expect(!verdict(a, world.repo).trusted);
    const before = verdictComputations();
    try testing.expect(verdictForRunKind(a, world.repo, .print).trusted);
    try testing.expectEqual(before, verdictComputations());
    try testing.expectEqual(RunKind.gated, runKind());
}

test "repository grants need the store in a print run, and never or --restricted withdraw it" {
    const a = testing.allocator;
    var world = try World.init(a);
    defer world.deinit(a);

    installRunKind(.print);
    // The implicit -p grant covers hooks and .mcp.json, not grants.
    try testing.expect(verdict(a, world.repo).trusted);
    try testing.expect(!repoGrantsAllowed(a, world.repo));

    const msg = try trust.allow(a, world.repo, null);
    a.free(msg);
    try testing.expect(repoGrantsAllowed(a, world.repo));

    try env.setOverride(ENV_POLICY, "never");
    try testing.expect(!repoGrantsAllowed(a, world.repo));
}
